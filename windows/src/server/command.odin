package server

import "core:os"
import "core:strings"
import win "core:sys/windows"

SERVER_EXE :: "kura.exe"

Options :: struct {
	binary:    string,
	library:   string,
	sync:      bool,
	sync_bind: string,
	external:  string,
	env:       []string,
}

options_from_environment :: proc(allocator := context.allocator) -> Options {
	binary := os.get_env("KURA_BIN", allocator)
	if binary == "" do binary = binary_beside_app(allocator)
	return {
		binary = binary,
		library = os.get_env("KURA_LIBRARY", allocator),
		sync = true,
		sync_bind = os.get_env("KURA_SYNC_BIND", allocator),
		external = os.get_env("KURA_URL", allocator),
	}
}

binary_beside_app :: proc(allocator := context.allocator) -> string {
	buffer: [win.MAX_PATH_WIDE]u16
	length := win.GetModuleFileNameW(nil, &buffer[0], u32(len(buffer)))
	app, _ := win.wstring_to_utf8(win.wstring(&buffer[0]), int(length), context.temp_allocator)
	joined, _ := os.join_path({os.dir(app), SERVER_EXE}, allocator)
	return joined
}

serve_arguments :: proc(o: Options, allocator := context.allocator) -> []string {
	args := make([dynamic]string, allocator)
	append(&args, "serve", "--bind", "127.0.0.1:0", "--exit-with-stdin", "--config-api")
	if o.library != "" do append(&args, "--library", o.library)
	if o.sync do append(&args, "--sync")
	if o.sync && o.sync_bind != "" do append(&args, "--sync-bind", o.sync_bind)
	return args[:]
}

command_line :: proc(binary: string, args: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '"')
	strings.write_string(&b, binary)
	strings.write_byte(&b, '"')
	for arg in args {
		strings.write_byte(&b, ' ')
		quote_argument(&b, arg)
	}
	return strings.to_string(b)
}

quote_argument :: proc(b: ^strings.Builder, arg: string) {
	if arg != "" && strings.index_any(arg, " \t\n\v\"") < 0 {
		strings.write_string(b, arg)
		return
	}
	strings.write_byte(b, '"')
	slashes := 0
	for i in 0 ..< len(arg) {
		c := arg[i]
		switch c {
		case '\\':
			slashes += 1
			continue
		case '"':
			write_repeated(b, '\\', slashes * 2 + 1)
		case:
			write_repeated(b, '\\', slashes)
		}
		strings.write_byte(b, c)
		slashes = 0
	}
	write_repeated(b, '\\', slashes * 2)
	strings.write_byte(b, '"')
}

@(private = "file")
write_repeated :: proc(b: ^strings.Builder, c: byte, count: int) {
	for _ in 0 ..< count do strings.write_byte(b, c)
}

environment_block :: proc(extra: []string, allocator := context.allocator) -> []u16 {
	if len(extra) == 0 do return nil
	inherited, _ := os.environ(context.temp_allocator)
	entries := make([dynamic]string, context.temp_allocator)
	for entry in inherited {
		if !overridden(entry, extra) do append(&entries, entry)
	}
	append(&entries, ..extra)
	block := make([dynamic]u16, allocator)
	for entry in entries {
		append(&block, ..win.utf8_to_utf16(entry, context.temp_allocator))
		append(&block, 0)
	}
	append(&block, 0)
	return block[:]
}

@(private = "file")
variable_name :: proc(entry: string) -> string {
	if len(entry) == 0 do return entry
	equals := strings.index_byte(entry[1:], '=')
	return equals < 0 ? entry : entry[:equals + 1]
}

@(private = "file")
overridden :: proc(entry: string, extra: []string) -> bool {
	name := variable_name(entry)
	for e in extra {
		if strings.equal_fold(name, variable_name(e)) do return true
	}
	return false
}
