package main

import "core:testing"

@(test)
options_read_every_flag :: proc(t: ^testing.T) {
	args := []string{"--harness", "smoke.kscript", "--out", "out", "--windowed", "--tray", "--resume", "KURA://pair?key=1"}
	options, ok := parse_options(args, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, options.harness, "smoke.kscript")
	testing.expect_value(t, options.out, "out")
	testing.expect(t, options.windowed && options.tray && options.resume)
	testing.expect_value(t, len(options.links), 1)
	testing.expect_value(t, options.links[0], "KURA://pair?key=1")
	testing.expect_value(t, options.version, VERSION)
}

@(test)
options_reject_unknown_and_incomplete :: proc(t: ^testing.T) {
	_, unknown := parse_options({"--nope"}, context.temp_allocator)
	testing.expect(t, !unknown)
	_, missing := parse_options({"--harness"}, context.temp_allocator)
	testing.expect(t, !missing)
	empty, ok := parse_options({}, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(empty.links), 0)
}

@(test)
a_link_launch_takes_only_links_after_its_flag :: proc(t: ^testing.T) {
	options, ok := parse_options({"--windowed", "--link", "kura://pair?key=1", "--harness", "x", "https://example.com"}, context.temp_allocator)
	testing.expect(t, ok && options.windowed)
	testing.expect_value(t, options.harness, "")
	testing.expect_value(t, len(options.links), 1)
}
