package net_tests

import "core:bytes"
import "core:encoding/endian"
import "core:hash"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "../../../tools/verify/launch"

READY_PREFIX :: "kura-server ready "

Kura_Server :: struct {
	dir:      string,
	process:  os.Process,
	stdin:    ^os.File,
	stdout:   ^os.File,
	drain:    ^thread.Thread,
	ready:    string,
	url:      string,
	control:  string,
	running:  bool,
}

windows_root :: proc() -> string {
	here := strings.trim_right(#directory, "/\\")
	return here[:len(here) - len("/src/net/tests")]
}

checkout_of_worktree :: proc(repo: string) -> string {
	data, err := os.read_entire_file_from_path(strings.concatenate({repo, "/.git"}, context.temp_allocator), context.temp_allocator)
	if err != nil do return ""
	text := strings.trim_space(string(data))
	if !strings.has_prefix(text, "gitdir:") do return ""
	gitdir := strings.trim_space(text[len("gitdir:"):])
	cut := strings.index(gitdir, "/.git/worktrees/")
	if cut < 0 do return ""
	return gitdir[:cut]
}

find_kura :: proc() -> string {
	if bin := os.get_env("KURA_BIN", context.temp_allocator); bin != "" && os.exists(bin) do return bin
	repo := windows_root()[:len(windows_root()) - len("/windows")]
	candidates := [2]string{repo, checkout_of_worktree(repo)}
	for root in candidates {
		if root == "" do continue
		path := strings.concatenate({root, "/target/debug/kura.exe"}, context.temp_allocator)
		if os.exists(path) do return path
	}
	return ""
}

server_environment :: proc(config: string) -> []string {
	env, _ := os.environ(context.temp_allocator)
	out := make([dynamic]string, context.temp_allocator)
	for entry in env {
		upper := strings.to_upper(entry, context.temp_allocator)
		if strings.has_prefix(upper, "KURA_STATE=") || strings.has_prefix(upper, "KURA_CONFIG=") || strings.has_prefix(upper, "KURA_LIBRARY=") do continue
		append(&out, entry)
	}
	append(&out, strings.concatenate({"KURA_CONFIG=", config}, context.temp_allocator), launch.LOOPBACK_ONLY)
	return out[:]
}

field_after :: proc(text, key: string) -> string {
	start := strings.index(text, key)
	if start < 0 do return ""
	rest := text[start + len(key):]
	end := strings.index_byte(rest, '"')
	if end < 0 do return ""
	return rest[:end]
}

server_start :: proc(s: ^Kura_Server) -> (problem: string) {
	binary := find_kura()
	if binary == "" do return "no kura.exe: run cargo build -p kura or set KURA_BIN"
	dir, dir_err := os.make_directory_temp("", "kura-net-test-*", context.allocator)
	if dir_err != nil do return "couldn't make a temp folder"
	s.dir = dir
	if os.write_entire_file(config_path(s), "[sync]\ntailscale = false\n") != nil do return "couldn't write config.toml"
	return server_launch(s)
}

@(private = "file")
config_path :: proc(s: ^Kura_Server) -> string {
	return strings.concatenate({s.dir, "/config.toml"}, context.temp_allocator)
}

server_launch :: proc(s: ^Kura_Server) -> (problem: string) {
	binary := find_kura()
	stdin_r, stdin_w, _ := os.pipe()
	stdout_r, stdout_w, _ := os.pipe()
	win.SetHandleInformation(win.HANDLE(os.fd(stdin_w)), win.HANDLE_FLAG_INHERIT, 0)
	win.SetHandleInformation(win.HANDLE(os.fd(stdout_r)), win.HANDLE_FLAG_INHERIT, 0)
	command := []string {
		binary,
		"--library", strings.concatenate({s.dir, "/library"}, context.temp_allocator),
		"--state", strings.concatenate({s.dir, "/state"}, context.temp_allocator),
		"serve",
		"--bind", "127.0.0.1:0",
		"--exit-with-stdin",
		"--config-api",
		"--sync",
		"--sync-bind", "127.0.0.1:0",
	}
	env := server_environment(config_path(s))
	if refused := launch.refusal(binary, command[1:], env); refused != "" do return refused
	process, err := os.process_start({command = command, env = env, stdin = stdin_r, stdout = stdout_w, stderr = os.stderr})
	os.close(stdin_r)
	os.close(stdout_w)
	if err != nil {
		os.close(stdin_w)
		os.close(stdout_r)
		return "couldn't start kura.exe"
	}
	s.process = process
	s.stdin = stdin_w
	s.stdout = stdout_r
	s.running = true
	line := make([dynamic]u8, context.temp_allocator)
	one: [1]u8
	for {
		n, read_err := os.read(s.stdout, one[:])
		if read_err != nil || n == 0 do return "kura.exe exited before it was ready"
		if one[0] != '\n' {
			append(&line, one[0])
			continue
		}
		text := strings.trim_right(string(line[:]), "\r")
		if strings.has_prefix(text, READY_PREFIX) {
			s.ready = strings.clone(text[len(READY_PREFIX):])
			break
		}
		clear(&line)
	}
	s.url = field_after(s.ready, `"url":"`)
	s.control = field_after(s.ready, `"control":"`)
	s.drain = thread.create_and_start_with_poly_data(s.stdout, proc(f: ^os.File) {
		buffer: [1024]u8
		for {
			n, err := os.read(f, buffer[:])
			if err != nil || n == 0 do return
		}
	})
	return ""
}

server_kill :: proc(s: ^Kura_Server) {
	_ = os.process_kill(s.process)
	_, _ = os.process_wait(s.process)
	os.close(s.stdin)
	s.running = false
	server_undrain(s)
	delete(s.ready)
	s.ready = ""
}

@(private = "file")
server_undrain :: proc(s: ^Kura_Server) {
	if s.drain == nil do return
	thread.join(s.drain)
	thread.destroy(s.drain)
	os.close(s.stdout)
	s.drain = nil
}

server_stop :: proc(s: ^Kura_Server) -> (exited_cleanly: bool) {
	if s.running {
		os.close(s.stdin)
		state, wait_err := os.process_wait(s.process, 10 * time.Second)
		exited_cleanly = wait_err == nil && state.exited
		if !exited_cleanly {
			_ = os.process_kill(s.process)
			_, _ = os.process_wait(s.process)
		}
		s.running = false
	}
	server_undrain(s)
	if s.dir != "" do os.remove_all(s.dir)
	delete(s.dir)
	delete(s.ready)
	return
}

png :: proc(seed: u8, allocator := context.allocator) -> []u8 {
	SIDE :: 4
	raw: [SIDE * (1 + SIDE * 3)]u8
	for y in 0 ..< SIDE {
		row := raw[y * (1 + SIDE * 3):]
		for x in 0 ..< SIDE {
			row[1 + x * 3] = seed
			row[2 + x * 3] = u8(x * 60)
			row[3 + x * 3] = u8(y * 60)
		}
	}
	b: bytes.Buffer
	bytes.buffer_init_allocator(&b, 0, 256, allocator)
	bytes.buffer_write(&b, {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'})
	chunk :: proc(b: ^bytes.Buffer, kind: string, data: []u8) {
		length: [4]u8
		endian.put_u32(length[:], .Big, u32(len(data)))
		bytes.buffer_write(b, length[:])
		start := bytes.buffer_length(b)
		bytes.buffer_write_string(b, kind)
		bytes.buffer_write(b, data)
		crc: [4]u8
		endian.put_u32(crc[:], .Big, hash.crc32(bytes.buffer_to_bytes(b)[start:]))
		bytes.buffer_write(b, crc[:])
	}
	header: [13]u8
	endian.put_u32(header[0:4], .Big, SIDE)
	endian.put_u32(header[4:8], .Big, SIDE)
	header[8] = 8
	header[9] = 2
	chunk(&b, "IHDR", header[:])
	zlib: [2 + 5 + len(raw) + 4]u8
	zlib[0], zlib[1] = 0x78, 0x01
	zlib[2] = 1
	endian.put_u16(zlib[3:5], .Little, u16(len(raw)))
	endian.put_u16(zlib[5:7], .Little, ~u16(len(raw)))
	copy(zlib[7:], raw[:])
	endian.put_u32(zlib[7 + len(raw):], .Big, hash.adler32(raw[:]))
	chunk(&b, "IDAT", zlib[:])
	chunk(&b, "IEND", nil)
	return bytes.buffer_to_bytes(&b)
}
