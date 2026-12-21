package main

import "core:os"
import "app"
import "shell"
import "sys"
import "updates"

VERSION :: #config(KURA_VERSION, "0.0.0")

BUILD :: #config(KURA_BUILD, 0)

parse_options :: proc(args: []string, allocator := context.allocator) -> (options: app.Options, ok: bool) {
	options.version = VERSION
	options.links = make([dynamic]string, allocator)
	value :: proc(args: []string, i: ^int) -> (string, bool) {
		i^ += 1
		if i^ >= len(args) do return "", false
		return args[i^], true
	}
	for i := 0; i < len(args); i += 1 {
		switch arg := args[i]; arg {
		case "--harness":
			options.harness = value(args, &i) or_return
		case "--out":
			options.out = value(args, &i) or_return
		case "--windowed":
			options.windowed = true
		case "--tray":
			options.tray = true
		case "--resume":
			options.resume = true
		case shell.LINK_ARGUMENT:
			for link in args[i + 1:] {
				if shell.is_kura_link(link) do append(&options.links, link)
			}
			return options, true
		case:
			if !shell.is_kura_link(arg) do return
			append(&options.links, arg)
		}
	}
	return options, true
}

main :: proc() {
	sys.crash_log()
	options, ok := parse_options(os.args[1:])
	if !ok do os.exit(2)
	state := new(app.App)
	state.options = options
	state.options.updates = updates.preview_for(BUILD, app.app_path())
	os.exit(app.start(state))
}
