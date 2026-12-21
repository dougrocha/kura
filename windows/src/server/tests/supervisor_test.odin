package server_tests

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:testing"
import "core:time"
import server ".."
import "../../model"
import "../../net"
import "../../sys"
import "../../../tools/verify/launch"

CHILD_ENV :: "KURA_SUPERVISOR_TEST_CHILD"

READY_TIMEOUT :: 60 * time.Second

Inbox :: struct {
	mutex:  sync.Mutex,
	cond:   sync.Cond,
	events: [dynamic]model.Msg,
}

collect :: proc(user: rawptr, event: model.Msg) {
	inbox := (^Inbox)(user)
	sync.guard(&inbox.mutex)
	append(&inbox.events, event)
	sync.cond_broadcast(&inbox.cond)
}

next_event :: proc(inbox: ^Inbox, timeout: time.Duration) -> (event: model.Msg, ok: bool) {
	deadline := time.tick_now()
	sync.guard(&inbox.mutex)
	for len(inbox.events) == 0 {
		remaining := timeout - time.tick_since(deadline)
		if remaining <= 0 do return nil, false
		sync.cond_wait_with_timeout(&inbox.cond, &inbox.mutex, remaining)
	}
	return pop_front(&inbox.events), true
}

inbox_destroy :: proc(inbox: ^Inbox) {
	for event in inbox.events do server.release(event)
	delete(inbox.events)
}

server_binary :: proc() -> string {
	if bin := os.get_env("KURA_BIN", context.temp_allocator); bin != "" do return bin
	candidates := make([dynamic]string, context.temp_allocator)
	if target := os.get_env("CARGO_TARGET_DIR", context.temp_allocator); target != "" {
		append(&candidates, join({target, "debug", server.SERVER_EXE}, context.temp_allocator))
	}
	append(&candidates, join({#directory, "..", "..", "..", "..", "target", "debug", server.SERVER_EXE}, context.temp_allocator))
	if main := main_checkout(); main != "" {
		append(&candidates, join({main, "target", "debug", server.SERVER_EXE}, context.temp_allocator))
	}
	append(&candidates, join({#directory, "..", "..", "..", "build", server.SERVER_EXE}, context.temp_allocator))
	for candidate in candidates {
		if os.exists(candidate) do return candidate
	}
	return ""
}

main_checkout :: proc() -> string {
	data, err := os.read_entire_file(join({#directory, "..", "..", "..", "..", ".git"}), context.temp_allocator)
	if err != nil do return ""
	text := strings.trim_space(string(data))
	if !strings.has_prefix(text, "gitdir: ") do return ""
	gitdir, _ := strings.replace_all(text[len("gitdir: "):], "\\", "/", context.temp_allocator)
	cut := strings.index(gitdir, "/.git/worktrees/")
	return cut < 0 ? "" : gitdir[:cut]
}

@(private = "file")
fixture_serial: int

fixture_dir :: proc(t: ^testing.T) -> string {
	serial := sync.atomic_add(&fixture_serial, 1)
	dir := join({#directory, "..", "..", "..", "build", "test", fmt.tprintf("server-%d-%d", os.get_pid(), serial)}, context.temp_allocator)
	testing.expect(t, os.make_directory_all(dir) == nil)
	testing.expect(t, os.write_entire_file(join({dir, "config.toml"}, context.temp_allocator), "[sync]\ntailscale = false\n") == nil)
	return dir
}

fixture_options :: proc(dir: string, allocator := context.temp_allocator) -> server.Options {
	env := make([]string, 2, allocator)
	env[0] = fmt.aprintf("KURA_CONFIG=%s", join({dir, "config.toml"}, allocator), allocator = allocator)
	env[1] = fmt.aprintf("KURA_STATE=%s", join({dir, "state"}, allocator), allocator = allocator)
	return {
		binary = server_binary(),
		library = join({dir, "library"}, allocator),
		sync = true,
		sync_bind = "127.0.0.1:0",
		env = env,
	}
}

require_binary :: proc(t: ^testing.T) {
	if server_binary() == "" do testing.fail_now(t, "no kura.exe: run cargo build -p kura or set KURA_BIN")
}

expect_ready :: proc(t: ^testing.T, inbox: ^Inbox) -> (ready: model.Server_Ready, ok: bool) {
	event, arrived := next_event(inbox, READY_TIMEOUT)
	if !arrived {
		testing.expect(t, false, "no event before the timeout")
		return
	}
	ready, ok = event.(model.Server_Ready)
	if !ok {
		testing.expectf(t, false, "expected Ready, got %v", event)
		server.release(event)
	}
	return
}

health :: proc(url: string) -> bool {
	context.allocator = context.temp_allocator
	endpoint := net.parse_base_url(url) or_return
	session := sys.winhttp_open("test")
	defer sys.winhttp_close(session)
	x := net.Exchange{request = sys.winhttp_new_request()}
	defer net.exchange_close(&x)
	net.exchange_open(&x, session, endpoint, .GET, "/health", 10_000) or_return
	net.exchange_send(&x) or_return
	response, _ := net.receive_head(&x, .Library) or_return
	return response.status == 200
}

process_gone :: proc(pid: u32, timeout: time.Duration) -> bool {
	process := win.OpenProcess(win.SYNCHRONIZE, false, pid)
	if process == nil do return true
	defer win.CloseHandle(process)
	return win.WaitForSingleObject(process, u32(time.duration_milliseconds(timeout))) == win.WAIT_OBJECT_0
}

@(test)
start_reaches_ready_with_a_control_address :: proc(t: ^testing.T) {
	require_binary(t)
	inbox: Inbox
	defer inbox_destroy(&inbox)
	dir := fixture_dir(t)
	s: server.Supervisor
	testing.expect_value(t, launch.server_start(&s, fixture_options(dir), collect, &inbox), "")
	ready, ok := expect_ready(t, &inbox)
	if !ok {
		server.stop(&s)
		return
	}
	defer server.release(ready)

	log.infof("ready url=%s sync=%v pid=%d", ready.url, ready.sync, s.child.pid)
	testing.expect(t, strings.has_prefix(ready.url, "http://127.0.0.1:"))
	testing.expect(t, ready.owned)
	testing.expect(t, ready.arena != nil)
	testing.expect(t, health(ready.url), "GET /health on the ready url")
	control, is_control := ready.sync.(model.Sync_Control)
	testing.expectf(t, is_control, "sync is %v", ready.sync)
	endpoint, parsed := net.parse_control(control.address)
	testing.expectf(t, parsed, "control address %q", control.address)
	testing.expect(t, endpoint.port != 0 && endpoint.bearer != "")
	published, read_err := os.read_entire_file(join({dir, "state", "device", "sync.control"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, read_err == nil)
	testing.expect_value(t, strings.trim_space(string(published)), control.address)

	testing.expect(t, sys.job_holds(s.child.job, s.child.process), "kura.exe is in the job")
	testing.expect(t, sys.job_kills_on_close(s.child.job), "the job kills on close")
	testing.expect(t, server.running(&s))

	pid := s.child.pid
	server.stop(&s)
	testing.expect(t, process_gone(pid, 5 * time.Second), "stop ends kura.exe")
	_, more := next_event(&inbox, 0)
	testing.expect(t, !more, "stopping on purpose posts nothing")
	testing.expect(t, s.child.process == nil && s.watcher == nil)
	os.remove_all(dir)
}

@(test)
unexpected_exit_posts_exited_with_the_status :: proc(t: ^testing.T) {
	require_binary(t)
	inbox: Inbox
	defer inbox_destroy(&inbox)
	dir := fixture_dir(t)
	s: server.Supervisor
	defer server.stop(&s)
	testing.expect_value(t, launch.server_start(&s, fixture_options(dir), collect, &inbox), "")
	ready, ok := expect_ready(t, &inbox)
	if !ok do return
	server.release(ready)

	testing.expect(t, bool(win.TerminateProcess(s.child.process, 7)))
	event, arrived := next_event(&inbox, 10 * time.Second)
	testing.expect(t, arrived, "Exited arrives")
	exited, is_exited := event.(model.Server_Exited)
	testing.expectf(t, is_exited, "expected Exited, got %v", event)
	log.infof("exited status=%d message=%q", exited.status, exited.message)
	testing.expect_value(t, exited.status, 7)
	testing.expect_value(t, exited.message, "Kura's server stopped with exit status 7.")
	testing.expect(t, server.release(event), "the exit is a message the app can take as it is")
	server.stop(&s)
	os.remove_all(dir)
}

@(test)
restart_replaces_the_server_without_an_exit_notice :: proc(t: ^testing.T) {
	require_binary(t)
	inbox: Inbox
	defer inbox_destroy(&inbox)
	dir := fixture_dir(t)
	s: server.Supervisor
	defer server.stop(&s)
	testing.expect_value(t, launch.server_start(&s, fixture_options(dir), collect, &inbox), "")
	first, ok := expect_ready(t, &inbox)
	if !ok do return
	server.release(first)
	first_pid := s.child.pid

	testing.expect_value(t, launch.server_start(&s, fixture_options(dir), collect, &inbox), "")
	testing.expect(t, process_gone(first_pid, 0), "the first kura.exe is gone once start returns")
	second, again := expect_ready(t, &inbox)
	if !again do return
	log.infof("restarted: kura.exe %d replaced %d, url %s", s.child.pid, first_pid, second.url)
	testing.expect(t, s.child.pid != first_pid)
	testing.expect(t, health(second.url))
	server.release(second)
	server.stop(&s)
	_, more := next_event(&inbox, 0)
	testing.expect(t, !more, "neither the restart nor the stop posts Exited")
	os.remove_all(dir)
}

@(test)
closing_the_job_ends_the_server :: proc(t: ^testing.T) {
	require_binary(t)
	inbox: Inbox
	defer inbox_destroy(&inbox)
	dir := fixture_dir(t)
	s: server.Supervisor
	defer server.stop(&s)
	testing.expect_value(t, launch.server_start(&s, fixture_options(dir), collect, &inbox), "")
	ready, ok := expect_ready(t, &inbox)
	if !ok do return
	server.release(ready)

	testing.expect(t, bool(win.CloseHandle(s.child.job)))
	s.child.job = nil
	testing.expect(t, win.WaitForSingleObject(s.child.process, 5000) == win.WAIT_OBJECT_0, "kura.exe ends when the job closes, with stdin still open")
	event, arrived := next_event(&inbox, 10 * time.Second)
	testing.expect(t, arrived)
	_, is_exited := event.(model.Server_Exited)
	testing.expect(t, is_exited)
	server.release(event)
	server.stop(&s)
	os.remove_all(dir)
}

@(test)
bad_binary_path_fails_to_start :: proc(t: ^testing.T) {
	inbox: Inbox
	defer inbox_destroy(&inbox)
	s: server.Supervisor
	defer server.stop(&s)
	options := server.Options {
		binary = join({#directory, "no-such-dir", "kura.exe"}, context.temp_allocator),
		sync   = true,
	}
	testing.expect(t, !server.start(&s, options, collect, &inbox))
	event, arrived := next_event(&inbox, time.Second)
	testing.expect(t, arrived)
	failed, is_failed := event.(model.Server_Failed)
	testing.expectf(t, is_failed, "expected Start_Failed, got %v", event)
	testing.expect_value(t, failed.message, server.MISSING_SERVER)
	server.release(event)

	testing.expect(t, !server.start(&s, {}, collect, &inbox))
	event, arrived = next_event(&inbox, time.Second)
	testing.expect(t, arrived)
	_, is_failed = event.(model.Server_Failed)
	testing.expect(t, is_failed)
	server.release(event)
	testing.expect(t, s.watcher == nil && s.child.process == nil)
}

@(test)
server_that_dies_at_startup_fails_with_its_last_lines :: proc(t: ^testing.T) {
	require_binary(t)
	inbox: Inbox
	defer inbox_destroy(&inbox)
	dir := fixture_dir(t)
	s: server.Supervisor
	defer server.stop(&s)
	options := fixture_options(dir)
	blocker := join({dir, "library-is-a-file"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(blocker, "not a folder") == nil)
	options.library = blocker
	testing.expect_value(t, launch.server_start(&s, options, collect, &inbox), "")
	event, arrived := next_event(&inbox, READY_TIMEOUT)
	testing.expect(t, arrived)
	failed, is_failed := event.(model.Server_Failed)
	testing.expectf(t, is_failed, "expected Start_Failed, got %v", event)
	log.infof("start failed: %q", failed.message)
	testing.expectf(t, failed.message != "" && failed.message != server.EXITED_AT_STARTUP, "message %q", failed.message)
	testing.expectf(t, strings.count(failed.message, "\n") < server.TAIL_LINES, "at most five lines: %q", failed.message)
	server.release(event)
	server.stop(&s)
	os.remove_all(dir)
}

@(test)
external_url_attaches_without_starting :: proc(t: ^testing.T) {
	inbox: Inbox
	defer inbox_destroy(&inbox)
	s: server.Supervisor
	defer server.stop(&s)
	testing.expect(t, server.start(&s, {external = "http://127.0.0.1:4040"}, collect, &inbox))
	event, arrived := next_event(&inbox, time.Second)
	testing.expect(t, arrived)
	ready, is_ready := event.(model.Server_Ready)
	testing.expect(t, is_ready)
	testing.expect_value(t, ready.url, "http://127.0.0.1:4040")
	testing.expect(t, !ready.owned)
	off, is_off := ready.sync.(model.Sync_Off)
	testing.expect(t, is_off)
	testing.expect_value(t, off.why, server.EXTERNAL_SERVER)
	testing.expect(t, s.child.process == nil)
	server.release(event)
}

@(test)
killing_the_parent_kills_the_server :: proc(t: ^testing.T) {
	require_binary(t)
	dir := fixture_dir(t)
	inheritable := win.SECURITY_ATTRIBUTES {
		nLength        = size_of(win.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	stdin_read, stdin_write, out_read, out_write: win.HANDLE
	testing.expect(t, bool(win.CreatePipe(&stdin_read, &stdin_write, &inheritable, 0)))
	testing.expect(t, bool(win.CreatePipe(&out_read, &out_write, &inheritable, 0)))
	win.SetHandleInformation(stdin_write, win.HANDLE_FLAG_INHERIT, 0)
	win.SetHandleInformation(out_read, win.HANDLE_FLAG_INHERIT, 0)
	exe := own_path()
	parent, error := sys.job_spawn({
		application  = exe,
		command_line = server.command_line(exe, {}, context.temp_allocator),
		environment  = server.environment_block({fmt.tprintf("%s=%s", CHILD_ENV, dir)}, context.temp_allocator),
		stdin        = stdin_read,
		stdout       = out_write,
		stderr       = out_write,
	})
	win.CloseHandle(stdin_read)
	win.CloseHandle(out_write)
	defer win.CloseHandle(stdin_write)
	defer win.CloseHandle(out_read)
	if error != 0 {
		testing.expectf(t, false, "could not start the child test process: %d", error)
		return
	}
	defer sys.job_release(&parent)
	pid, found := read_server_pid(out_read)
	if !found {
		win.TerminateProcess(parent.process, 1)
		testing.expect(t, false, "the child never reported a ready server")
		return
	}
	log.infof("child %d reported kura.exe %d", parent.pid, pid)
	testing.expect(t, !process_gone(pid, 0), "kura.exe is running under the child")
	testing.expect(t, bool(win.TerminateProcess(parent.process, 1)))
	killed_at := time.tick_now()
	testing.expect(t, process_gone(pid, 10 * time.Second), "kura.exe ends with its parent")
	log.infof("kura.exe %d gone %v after its parent was killed", pid, time.tick_since(killed_at))
	os.remove_all(dir)
}

join :: proc(parts: []string, allocator := context.temp_allocator) -> string {
	joined, _ := os.join_path(parts, allocator)
	return joined
}

own_path :: proc() -> string {
	buffer: [win.MAX_PATH_WIDE]u16
	length := win.GetModuleFileNameW(nil, &buffer[0], u32(len(buffer)))
	path, _ := win.wstring_to_utf8(win.wstring(&buffer[0]), int(length), context.temp_allocator)
	return path
}

read_server_pid :: proc(reader: win.HANDLE) -> (pid: u32, ok: bool) {
	text := strings.builder_make(context.temp_allocator)
	buffer: [512]u8
	for {
		n: win.DWORD
		if !win.ReadFile(reader, &buffer[0], len(buffer), &n, nil) || n == 0 do return
		strings.write_bytes(&text, buffer[:n])
		all := strings.to_string(text)
		start := strings.index(all, "server-pid ")
		if start < 0 do continue
		rest := all[start + len("server-pid "):]
		end := strings.index_byte(rest, '\n')
		if end < 0 do continue
		value, parsed := strconv.parse_uint(strings.trim_space(rest[:end]), 10)
		return u32(value), parsed
	}
}

@(init)
run_as_child :: proc "contextless" () {
	context = runtime.default_context()
	dir := os.get_env(CHILD_ENV, context.temp_allocator)
	if dir == "" do return
	inbox: Inbox
	s: server.Supervisor
	if launch.server_start(&s, fixture_options(dir, context.allocator), collect, &inbox) != "" do os.exit(3)
	event, arrived := next_event(&inbox, READY_TIMEOUT)
	if _, is_ready := event.(model.Server_Ready); !arrived || !is_ready do os.exit(4)
	fmt.printf("server-pid %d\n", s.child.pid)
	os.flush(os.stdout)
	for {
		win.Sleep(win.INFINITE)
	}
}
