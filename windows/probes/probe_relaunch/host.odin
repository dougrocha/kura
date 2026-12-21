package probe_relaunch

import "base:runtime"
import "core:log"
import win "core:sys/windows"
import "../../src/app"
import "../../src/model"
import "veil:platform"

HOST_VARIABLE :: "KURA_PROBE_HOST"

HOST_SEARCH :: "red"

HOST_LOOKS_EVERY_MS :: 10

Host_Step :: enum u8 {
	Loading,
	Searching,
	Waiting,
	Pressed,
}

host: ^app.App

host_context: runtime.Context

host_step: Host_Step

host_main :: proc() -> int {
	host = new(app.App)
	host.options.windowed = true
	host_context = context
	host_context.logger = {
		procedure = app.write_log,
		data      = host,
	}
	win.SetTimer(nil, 0, HOST_LOOKS_EVERY_MS, host_look)
	return app.start(host)
}

host_look :: proc "system" (_: win.HWND, _: win.UINT, _: win.UINT_PTR, _: win.DWORD) {
	context = host_context
	m := &host.model
	now := platform.now()
	switch host_step {
	case .Loading:
		if !m.library.has_library || !model.is_ready(m) do return
		if m.library.search.text == "" do model.set_search(m, HOST_SEARCH, now)
		m.update_looked_at = 0
		host_step = .Searching
	case .Searching:
		visible := m.library.visible
		if !model.search_settled(m) || len(visible) == 0 do return
		last := m.library.images[visible[len(visible) - 1]]
		model.select(m, last.key)
		log.infof("host: %d images match %q, chose %s (%s)", len(visible), m.library.search.text, last.name, last.hash)
		host_step = .Waiting
	case .Waiting:
		notice, shown := model.notice(m, now).?
		if !shown || !m.update_ready || notice.action == .None do return
		log.infof("host: the notice says %q with %q, pressing it", notice.text, notice.action_title)
		model.command(m, notice.action, now)
		host_step = .Pressed
	case .Pressed:
	}
}
