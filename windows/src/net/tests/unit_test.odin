package net_tests

import "core:mem/virtual"
import "core:testing"
import net ".."
import "../../model"

@(test)
a_slash_in_a_tag_stays_one_segment :: proc(t: ^testing.T) {
	testing.expect_value(t, net.encode_path("images", "abc", "tags", "a/b c"), "/images/abc/tags/a%2Fb%20c")
	testing.expect_value(t, net.encode("snow-man_1.~"), "snow-man_1.~")
	testing.expect_value(t, net.encode("é?&="), "%C3%A9%3F%26%3D")
}

@(test)
addresses_parse_from_the_ready_line :: proc(t: ^testing.T) {
	base, ok := net.parse_base_url("http://127.0.0.1:52011")
	testing.expect(t, ok)
	testing.expect_value(t, base, net.Endpoint{host = "127.0.0.1", port = 52011})
	control, control_ok := net.parse_control("tcp://s3cret@127.0.0.1:61000")
	testing.expect(t, control_ok)
	testing.expect_value(t, control, net.Endpoint{host = "127.0.0.1", port = 61000, bearer = "s3cret"})
	bad_controls := []string {
		"/run/kura/sync.sock",
		"tcp://127.0.0.1:61000",
		"tcp://t@127.0.0.1",
		"tcp://t@127.0.0.1:0",
		"tcp://t@127.0.0.1:70000",
		"tcp://@127.0.0.1:1",
		"tcp://t@127.0.0.1:",
		"tcp://t@10.0.0.1:5",
		"tcp://t127.0.0.1:5",
	}
	for bad in bad_controls {
		_, parsed := net.parse_control(bad)
		testing.expectf(t, !parsed, "%s is not a control address", bad)
	}
	_, https := net.parse_base_url("https://127.0.0.1:1")
	testing.expect(t, !https)
}

@(test)
errors_keep_the_server_code_or_name_the_status :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	known := net.decode_error(404, transmute([]u8)string(`{"code":"not_found","message":"no image"}`))
	testing.expect_value(t, known, model.Api_Error{code = "not_found", message = "no image", status = 404})
	plain := net.decode_error(502, transmute([]u8)string("Bad Gateway"))
	testing.expect_value(t, plain.code, "http_502")
	testing.expect_value(t, plain.status, 502)
}

@(test)
file_names_are_safe_on_windows :: proc(t: ^testing.T) {
	testing.expect_value(t, net.file_name("a/b:c*?", context.temp_allocator), "a-b-c--")
	testing.expect_value(t, net.file_name("trailing. ", context.temp_allocator), "trailing")
	testing.expect_value(t, net.file_name("", context.temp_allocator), "image")
	testing.expect_value(t, net.file_name("con", context.temp_allocator), "_con")
	testing.expect_value(t, net.file_name("CON.backup", context.temp_allocator), "_CON.backup")
	long := net.file_name(string(make([]u8, 300, context.temp_allocator)), context.temp_allocator)
	testing.expect(t, len(long) <= net.MAX_FILE_NAME)
	testing.expect_value(t, net.extension_for("image/gif"), "gif")
	testing.expect_value(t, net.extension_for("image/jpeg; charset=binary"), "jpg")
	testing.expect_value(t, net.extension_for("application/octet-stream"), "img")
}

@(test)
event_lines_count_across_chunks :: proc(t: ^testing.T) {
	l: net.Line_Reader
	defer net.line_reader_destroy(&l)
	testing.expect_value(t, net.line_reader_feed(&l, transmute([]u8)string(":open\n\nid: 1\nev")), 0)
	testing.expect_value(t, net.line_reader_feed(&l, transmute([]u8)string("ent: added\r\ndata: {}\n\nevent: resync\n")), 2)
	testing.expect_value(t, l.posted, 1)
	testing.expect_value(t, net.line_reader_feed(&l, transmute([]u8)string("data: event: no\n")), 0)
	testing.expect_value(t, net.line_reader_feed(&l, transmute([]u8)string("id: 27\n")), 0)
	testing.expect_value(t, l.posted, 1)
	testing.expect_value(t, net.line_reader_feed(&l, transmute([]u8)string("event: renamed\n")), 1)
	testing.expect_value(t, l.posted, 27)
}

@(test)
pairing_twice_in_the_same_second_is_two_different_times :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	body := `{"paired":[{"name":"pi","fingerprint":"a","paired_at":"2026-12-24T08:11:20.100Z"},{"name":"pi","fingerprint":"a","paired_at":"2026-12-24T08:11:20.900Z"}],"tailnet":[]}`
	request := net.Request{reply = .Devices}
	msg, _, ok := net.decode_success(&request, {status = 200, body = transmute([]u8)body}, &arena)
	if !testing.expect(t, ok) do return
	rows := msg.(model.Devices_Loaded).rows
	testing.expect(t, rows[0].paired_at != rows[1].paired_at, "a second scan would look like no change")
}
