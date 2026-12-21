package server_tests

import "core:strings"
import "core:testing"
import server ".."
import "../../model"

@(test)
ready_line_with_control_parses :: proc(t: ^testing.T) {
	line := `kura-server ready {"url":"http://127.0.0.1:51234","sync":{"control":"tcp://abc123@127.0.0.1:50000"}}` + "\r\n"
	ready, ok := server.parse_ready(line, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, ready.url, "http://127.0.0.1:51234")
	testing.expect(t, ready.owned)
	control, is_control := ready.sync.(model.Sync_Control)
	testing.expect(t, is_control)
	testing.expect_value(t, control.address, "tcp://abc123@127.0.0.1:50000")
}

@(test)
ready_line_with_sync_off_parses :: proc(t: ^testing.T) {
	ready, ok := server.parse_ready(`kura-server ready {"url":"http://127.0.0.1:9","sync":{"off":"port in use"}}`, context.temp_allocator)
	testing.expect(t, ok)
	off, is_off := ready.sync.(model.Sync_Off)
	testing.expect(t, is_off)
	testing.expect_value(t, off.why, "port in use")
}

@(test)
ready_line_without_sync_means_the_server_cant_sync :: proc(t: ^testing.T) {
	ready, ok := server.parse_ready(`kura-server ready {"url":"http://127.0.0.1:9"}`, context.temp_allocator)
	testing.expect(t, ok)
	off, is_off := ready.sync.(model.Sync_Off)
	testing.expect(t, is_off)
	testing.expect_value(t, off.why, server.CANT_SYNC)
}

@(test)
other_lines_are_not_ready :: proc(t: ^testing.T) {
	lines := []string {
		"kura-server listening on http://127.0.0.1:9",
		`kura-server ready {"url":`,
		`kura-server ready {"sync":{"off":"x"}}`,
		`kura-server ready {"url":"ftp://x"}`,
		`kura-server ready {"url":"http://127.0.0.1:9","sync":{}}`,
		` kura-server ready {"url":"http://127.0.0.1:9"}`,
		"",
	}
	for line in lines {
		_, ok := server.parse_ready(line, context.temp_allocator)
		testing.expectf(t, !ok, "parsed %q", line)
	}
}

@(test)
arguments_match_the_mac :: proc(t: ^testing.T) {
	plain := server.serve_arguments({}, context.temp_allocator)
	testing.expect_value(t, strings.join(plain, " ", context.temp_allocator), "serve --bind 127.0.0.1:0 --exit-with-stdin --config-api")
	full := server.serve_arguments({library = `C:\My Pictures`, sync = true, sync_bind = "127.0.0.1:0"}, context.temp_allocator)
	testing.expect_value(t, strings.join(full, "|", context.temp_allocator), `serve|--bind|127.0.0.1:0|--exit-with-stdin|--config-api|--library|C:\My Pictures|--sync|--sync-bind|127.0.0.1:0`)
	unsynced := server.serve_arguments({sync_bind = "127.0.0.1:0"}, context.temp_allocator)
	testing.expect_value(t, len(unsynced), 5)
}

@(test)
command_line_quotes_like_windows_parses :: proc(t: ^testing.T) {
	line := server.command_line(`C:\Program Files\Kura\kura.exe`, {"serve", "", `C:\a b\`, `say "hi"`, `x\\"y`, "plain"}, context.temp_allocator)
	testing.expect_value(t, line, `"C:\Program Files\Kura\kura.exe" serve "" "C:\a b\\" "say \"hi\"" "x\\\\\"y" plain`)
}

@(test)
environment_block_overrides_and_terminates :: proc(t: ^testing.T) {
	testing.expect(t, server.environment_block(nil, context.temp_allocator) == nil)
	block := server.environment_block({"KURA_TEST_ONLY=1", "path=override"}, context.temp_allocator)
	testing.expect(t, len(block) >= 2 && block[len(block) - 1] == 0 && block[len(block) - 2] == 0)
	entries := strings.split(utf16_text(block), "\x00", context.temp_allocator)
	paths := 0
	found := false
	for entry in entries {
		if strings.has_prefix(strings.to_lower(entry, context.temp_allocator), "path=") do paths += 1
		if entry == "KURA_TEST_ONLY=1" do found = true
	}
	testing.expect_value(t, paths, 1)
	testing.expect(t, found)
}

utf16_text :: proc(units: []u16) -> string {
	b := strings.builder_make(context.temp_allocator)
	for u in units do strings.write_rune(&b, rune(u))
	return strings.to_string(b)
}

@(test)
a_deeply_nested_ready_line_is_not_ready :: proc(t: ^testing.T) {
	deep := strings.repeat("[", 200_000, context.temp_allocator)
	line := strings.concatenate({`kura-server ready {"url":"http://127.0.0.1:9","sync":`, deep}, context.temp_allocator)
	_, ok := server.parse_ready(line, context.temp_allocator)
	testing.expect(t, !ok)
}
