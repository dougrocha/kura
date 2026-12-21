package net_tests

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
requests_name_their_method_path_and_target :: proc(t: ^testing.T) {
	Case :: struct {
		args:   model.Http_Args,
		method: net.Method,
		path:   string,
		target: net.Target,
		body:   string,
	}
	cases := []Case {
		{model.Get_Images{}, .GET, "/images", .Library, ""},
		{model.Get_Search{query = "a b&c"}, .GET, "/search?q=a%20b%26c", .Library, ""},
		{model.Post_Bytes{data = {1, 2}, file_name = "x y.png"}, .POST, "/images?file_name=x%20y.png", .Library, "\x01\x02"},
		{model.Post_Import{url = "https://e.com/a.gif"}, .POST, "/imports", .Library, `{"url":"https://e.com/a.gif"}`},
		{model.Patch_Name{hash = "h", name = "n"}, .PATCH, "/images/h", .Library, `{"name":"n"}`},
		{model.Post_Tag{hash = "h", tag = "a/b"}, .POST, "/images/h/tags", .Library, `{"tag":"a/b"}`},
		{model.Delete_Tag{hash = "h", tag = "a/b"}, .DELETE, "/images/h/tags/a%2Fb", .Library, ""},
		{model.Delete_Image{hash = "h"}, .DELETE, "/images/h", .Library, ""},
		{model.Put_Caption{hash = "h", source = .Ocr, text = "t", engine = "winocr:1"}, .PUT, "/images/h/captions/ocr", .Library, `{"text":"t","engine":"winocr:1"}`},
		{model.Put_Caption{hash = "h", source = .Manual, text = "t"}, .PUT, "/images/h/captions/manual", .Library, `{"text":"t"}`},
		{model.Delete_Caption{hash = "h", source = .Manual}, .DELETE, "/images/h/captions/manual", .Library, ""},
		{model.Get_Config{}, .GET, "/config", .Library, ""},
		{model.Patch_Config{key = "library", value = nil}, .PATCH, "/config", .Library, `{"key":"library","value":null}`},
		{model.Get_Sync_Device{}, .GET, "/sync/device", .Control, ""},
		{model.Get_Sync_Devices{}, .GET, "/sync/devices", .Control, ""},
		{model.Post_Sync_Pairing{}, .POST, "/sync/pairing", .Control, ""},
		{model.Post_Sync_Pair{address = "mac"}, .POST, "/sync/pair", .Control, `{"address":"mac"}`},
		{model.Delete_Sync_Device{fingerprint = "ab"}, .DELETE, "/sync/devices/ab", .Control, ""},
		{model.Post_Sync_Now{}, .POST, "/sync/now", .Control, ""},
		{model.Put_Sync_Settings{tailscale = true}, .PUT, "/sync/settings", .Control, `{"tailscale":true}`},
	}
	for c in cases {
		r: net.Request
		net.build(&r, c.args)
		testing.expect_value(t, r.method, c.method)
		testing.expect_value(t, r.path, c.path)
		testing.expect_value(t, r.target, c.target)
		testing.expect_value(t, net.target_of(c.args), c.target)
		testing.expect_value(t, string(r.body), c.body)
		net.request_arena_destroy(&r)
	}
}

@(test)
addresses_parse_from_the_ready_line :: proc(t: ^testing.T) {
	base, ok := net.parse_base_url("http://127.0.0.1:52011")
	testing.expect(t, ok)
	testing.expect_value(t, base, net.Endpoint{host = "127.0.0.1", port = 52011})
	control, control_ok := net.parse_control("tcp://s3cret@127.0.0.1:61000")
	testing.expect(t, control_ok)
	testing.expect_value(t, control, net.Endpoint{host = "127.0.0.1", port = 61000, bearer = "s3cret"})
	for bad in ([]string{"/run/kura/sync.sock", "tcp://127.0.0.1:61000", "tcp://t@127.0.0.1", "tcp://t@127.0.0.1:0", "tcp://t@127.0.0.1:70000"}) {
		_, parsed := net.parse_control(bad)
		testing.expectf(t, !parsed, "%s is not a control address", bad)
	}
	_, https := net.parse_base_url("https://127.0.0.1:1")
	testing.expect(t, !https)
}

@(test)
control_address_gives_host_port_and_token :: proc(t: ^testing.T) {
	endpoint, ok := net.parse_control("tcp://s3cr3t@127.0.0.1:49152")
	testing.expect(t, ok)
	testing.expect_value(t, endpoint.host, "127.0.0.1")
	testing.expect_value(t, endpoint.port, 49152)
	testing.expect_value(t, endpoint.bearer, "s3cr3t")
	bad := []string {
		"/tmp/kura/sync.sock",
		"tcp://@127.0.0.1:1",
		"tcp://x@127.0.0.1:",
		"tcp://x@127.0.0.1:70000",
		"tcp://x@10.0.0.1:5",
		"tcp://x127.0.0.1:5",
	}
	for address in bad {
		_, parsed := net.parse_control(address)
		testing.expectf(t, !parsed, "parsed %q", address)
	}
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
