package app

import "core:log"
import "core:math"
import win "core:sys/windows"
import "../media"
import "../model"
import "veil:draw"
import backend "veil:graphics/backend"
import "veil:input"
import "veil:platform"
import "veil:ui"

MAX_BUILDS :: 2

MAX_FRAME_STEP :: 0.1

ACQUIRE_TRIES :: 2

OFFSCREEN_GAP :: 200

@(private = "file")
SESSION_HOOK :: 1

host_views := [Host_Kind]View {
	.Main       = main_view,
	.Quick_Pick = quick_pick_view,
}

host_open :: proc(app: ^App, kind: Host_Kind, desc: platform.Window_Desc) -> bool {
	host := &app.hosts[kind]
	host.kind = kind
	desc := desc
	desc.background = app.background
	desc.on_tick = tick_from_window
	desc.user = app
	if app.background do desc.position = offscreen_corner()
	host.window = platform.window_create(&app.platform, desc)
	if host.window == nil do return false
	win.SetWindowSubclass(win.HWND(host.window.hwnd), session_proc, SESSION_HOOK, uint(uintptr(app)))
	host_take_look(app, host)
	host.placement = platform.window_placement(host.window)
	return true
}

host_attach :: proc(app: ^App, host: ^Host) -> bool {
	w := host.window
	host.surface = backend.surface_create_win32(&app.gpu, w.hinstance, w.hwnd) or_return
	desc := backend.SwapchainDesc {
		width        = u32(w.client.x),
		height       = u32(w.client.y),
		format       = .Bgra8_Unorm,
		present_mode = .Fifo,
		direct       = true,
		readable     = app.background,
	}
	host.swapchain = backend.swapchain_create(&app.gpu, host.surface, desc) or_return
	host_open_ui(app, host)
	return true
}

host_open_ui :: proc(app: ^App, host: ^Host) {
	ui.init(&host.gui, &app.text)
	host.gui.clipboard = {
		data  = app,
		read  = clipboard_read,
		write = clipboard_write,
	}
}

host_is_open :: proc(host: ^Host) -> bool {
	return host.window != nil || host.canvas.open
}

host_close :: proc(app: ^App, host: ^Host) {
	ui.destroy(&host.gui)
	canvas_close(app, host)
	if host.swapchain.handle != 0 do backend.swapchain_destroy(&app.gpu, &host.swapchain)
	backend.surface_destroy(&app.gpu, host.surface)
	if host.window != nil do platform.window_destroy(host.window)
	draw.list_destroy(&host.list)
	delete(host.caption)
	host^ = {}
}

host_show :: proc(app: ^App, host: ^Host, activate: bool) {
	if host.window == nil {
		canvas_show(host, true)
		return
	}
	was_hidden := !host.window.visible
	platform.window_show(host.window, activate)
	host.dirty = true
	if !was_hidden do return
	host.hash = 0
	if host.kind == .Main do host.placement = platform.window_placement(host.window)
}

host_hide :: proc(app: ^App, host: ^Host) {
	if host.window == nil {
		canvas_show(host, false)
		return
	}
	if !host.window.visible do return
	remember_placement(app, host)
	platform.window_hide(host.window)
	host.pressed = .Client
}

host_put_away :: proc(app: ^App, host: ^Host) {
	if app.tray_visible || host.window == nil {
		host_hide(app, host)
	} else {
		platform.window_minimize(host.window)
	}
}

host_toggle :: proc(app: ^App, host: ^Host) {
	if host_on_screen(host) {
		host_put_away(app, host)
	} else {
		host_show(app, host, true)
	}
}

host_request_close :: proc(app: ^App, host: ^Host) {
	switch host.kind {
	case .Main:
		action := model.settings_close_action(app.model.settings)
		if action == .Hide_Main && !app.tray_visible do action = .Quit
		model.emit(&app.model, model.Fx_Window{action = action})
	case .Quick_Pick:
		model.launcher_close(&app.model, app.now)
	}
}

host_on_screen :: proc(host: ^Host) -> bool {
	w := host.window
	return host.canvas.visible || w != nil && w.visible && !w.minimized
}

host_drawable :: proc(host: ^Host) -> bool {
	size := host_size(host)
	return host_on_screen(host) && size.x > 0 && size.y > 0
}

host_size :: proc(host: ^Host) -> [2]f32 {
	if host.window == nil do return host.canvas.size
	return {f32(host.window.client.x), f32(host.window.client.y)}
}

host_has_input :: proc(host: ^Host) -> bool {
	if host.window == nil do return len(host.canvas.events) > 0
	return platform.window_wants_frame(host.window)
}

host_clear_input :: proc(host: ^Host) {
	if host.window == nil {
		clear(&host.canvas.events)
	} else {
		platform.window_clear_events(host.window)
	}
}

host_take_window_events :: proc(app: ^App, host: ^Host) {
	w := host.window
	if w == nil do return
	closing := false
	for event in w.events {
		#partial switch e in event {
		case input.Close_Event:
			closing = true
		case input.Resize_Event:
			host.placement_moved = true
		case input.Focus_Event:
			if e.focused && host.kind == .Main {
				model.updates_look(&app.model, app.now)
				autostart_follow(app)
			}
		case input.Theme_Event:
			host.gamma_monitor = nil
		}
	}
	if w.modal do host.placement_moved = true
	if host.placement_moved && !w.modal {
		host.placement_moved = false
		remember_placement(app, host)
	}
	if closing {
		host_request_close(app, host)
		effects_run(app)
	}
	if !host_drawable(host) do platform.window_clear_events(w)
}

host_wants_frame :: proc(app: ^App, host: ^Host) -> bool {
	if !host_drawable(host) do return false
	if host_has_input(host) || host.dirty || host.animating || host.ambient || host.rebuild || host.stalled do return true
	if host.seen_revision != app.model.revision || host.look != app_look(app) do return true
	if host.wake_at != 0 && host.wake_at <= app.now do return true
	return draw.uploads_queued(&app.renderer)
}

host_wait :: proc(app: ^App, host: ^Host) -> u32 {
	if !host_drawable(host) do return WAIT_FOREVER
	if host.stalled do return STALLED_WAIT_MS
	if host_wants_frame(app, host) do return 0
	return host.wake_at != 0 ? wait_until(host.wake_at, app.now) : WAIT_FOREVER
}

host_build :: proc(app: ^App, host: ^Host, frame: View_In) -> (out: View_Out) {
	c := &host.gui
	frame := frame
	built: ui.Frame_Out
	for pass in 1 ..= MAX_BUILDS {
		host.seen_revision = app.model.revision
		ui.begin(
			c,
			{
				events = frame.events,
				size = frame.size,
				scale = frame.scale,
				now = frame.now,
				window_active = frame.active,
				theme = &host.theme,
				reduce_motion = frame.look.reduce_motion,
				caret_blink_ms = frame.look.caret_blink_ms,
				again = pass < MAX_BUILDS,
			},
			&host.list,
		)
		host_views[host.kind](app, c, frame)
		if host.kind == .Main {
			popups_draw(app, c, frame)
			shortcuts_route(app, c, frame.events)
		}
		c.rebuild ||= host.seen_revision != app.model.revision
		built = ui.end(c)
		built.rebuild ||= host.seen_revision != app.model.revision
		frame.events = nil
		if !built.rebuild do break
	}
	host.tree = built.tree
	if built.duplicate_ids > host.duplicate_ids do log.errorf("%d boxes share an id in the %v view", built.duplicate_ids, host.kind)
	host.duplicate_ids = built.duplicate_ids
	host_take_caption(host, built.caption)
	return {
		animating = built.animating,
		ambient = built.ambient,
		rebuild = built.rebuild,
		wake_at = built.wake_at == ui.WAKE_NEVER ? 0 : built.wake_at,
		cursor = built.cursor,
		ime_rect = host_ime_rect(built.ime_rect),
	}
}

host_frame :: proc(app: ^App, host: ^Host) -> (presented: bool) {
	w := host.window
	started := platform.now()
	host_take_look(app, host)
	frame := host_view_in(app, host)
	action := host_caption_input(host, frame.events)
	host.dirty = false
	host.drawn_at = app.now
	app.stats.builds += 1
	media.frame_begin(&app.media, int(host.kind), frame.now, frame.look.reduce_motion)
	out := host_build(app, host, frame)
	media_end(app, &out)
	host_clear_input(host)
	host.animating = out.animating
	host.ambient = out.ambient
	host.rebuild = out.rebuild
	host.wake_at = out.wake_at
	if w != nil {
		platform.window_set_caption(w, 0, host.caption[:])
		platform.window_set_cursor(w, out.cursor)
		platform.window_set_ime(w, out.ime_rect)
		host_update_gamma(app, host)
	}

	shown := host_present(app, host, host.theme.colors.window)
	presented = shown == .Presented
	host.dirty = shown == .Blocked
	host.stalled = shown == .Blocked || shown == .Unchanged && (host.animating || host.ambient || host.rebuild)
	if presented {
		app.stats.frames += 1
		app.stats.last_frame_ms = (platform.now() - started) * 1000
		app.stats.worst_frame_ms = max(app.stats.worst_frame_ms, app.stats.last_frame_ms)
		if host.kind == .Quick_Pick do quick_pick_presented(app)
		log.infof("frame %d: %v, %d prims, %.2f ms", app.stats.frames, frame.size, draw.list_count(&host.list), app.stats.last_frame_ms)
	}
	host_act(app, host, action)
	return
}

@(private = "file")
host_take_look :: proc(app: ^App, host: ^Host) {
	look := app_look(app)
	if look == host.look do return
	host.look = look
	host.theme = ui.theme_make(look.dark, draw.Color(look.accent), {speed = 1, disabled = look.reduce_motion})
	if host.window != nil do platform.window_set_dark(host.window, look.dark)
}

@(private = "file")
host_view_in :: proc(app: ^App, host: ^Host) -> View_In {
	frame := View_In {
		events = host.canvas.events[:],
		size   = host_size(host),
		scale  = host.canvas.scale,
		now    = app.now,
		dt     = f32(clamp(app.now - host.drawn_at, 0, MAX_FRAME_STEP)),
		active = host.canvas.active,
		look   = host.look,
	}
	frame.maximized = host.canvas.maximized
	if w := host.window; w != nil {
		frame.events = w.events[:]
		frame.scale = w.scale
		frame.active = w.active
		frame.maximized = w.maximized
	}
	return frame
}

@(private = "file")
host_ime_rect :: proc(caret: Maybe(ui.Rect)) -> Maybe([4]f32) {
	r, wanted := caret.?
	if !wanted do return nil
	return [4]f32{r.x, r.y, r.w, r.h}
}

@(private = "file", rodata)
REGION_HITS := [ui.Region]platform.Hit {
	.None     = .Client,
	.Client   = .Client,
	.Caption  = .Caption,
	.Minimize = .Minimize,
	.Maximize = .Maximize,
	.Close    = .Close,
}

@(private = "file")
host_take_caption :: proc(host: ^Host, regions: []ui.Region_Rect) {
	clear(&host.caption)
	for r in regions {
		left, top := math.round(r.rect.x), math.round(r.rect.y)
		right, bottom := math.round(r.rect.x + r.rect.w), math.round(r.rect.y + r.rect.h)
		rect := [4]i32{i32(left), i32(top), i32(right - left), i32(bottom - top)}
		append(&host.caption, platform.Hit_Rect{rect = rect, hit = REGION_HITS[r.region]})
	}
}

host_caption_input :: proc(host: ^Host, events: []input.Event) -> (action: platform.Hit) {
	for event in events {
		#partial switch e in event {
		case input.Mouse_Leave:
			host.pressed = .Client
		case input.Mouse_Event:
			if e.button != .Left do continue
			over := platform.caption_hit(0, host.caption[:], {i32(e.pos.x), i32(e.pos.y)})
			if e.down {
				host.pressed = over
				continue
			}
			if over == host.pressed do action = over
			host.pressed = .Client
		}
	}
	return
}

@(private = "file")
Shown :: enum u8 {
	Presented,
	Unchanged,
	Blocked,
}

@(private = "file")
host_present :: proc(app: ^App, host: ^Host, clear: draw.Color) -> Shown {
	w := host.window
	size := host_size(host)
	width, height := u32(size.x), u32(size.y)
	content := draw.list_hash(&host.list)
	_, needed := draw.render_needed(&app.renderer, &host.list, width, height, clear, host.gamma, host.hash, content)
	if w == nil && needed {
		canvas_render(app, host, clear, content)
		return .Presented
	}
	if !needed && !host.swapchain.require_recreate {
		app.stats.skipped += 1
		return .Unchanged
	}
	host.hash = 0
	for _ in 0 ..< ACQUIRE_TRIES {
		cmd := backend.frame_begin(&app.gpu, &host.swapchain, width, height) or_continue
		result := draw.render(&app.renderer, cmd, backend.frame_backbuffer(&host.swapchain), &host.list, clear, host.gamma, content)
		backend.frame_end_direct(&app.gpu, &host.swapchain, cmd)
		host.hash = result.hash
		platform.window_presented(w)
		return .Presented
	}
	return .Blocked
}

@(private = "file")
host_update_gamma :: proc(app: ^App, host: ^Host) {
	monitor := platform.window_monitor(host.window)
	if monitor == host.gamma_monitor do return
	host.gamma_monitor = monitor
	host.gamma = app.text.raster.gamma(app.text.raster.data, monitor)
}

@(private = "file")
host_act :: proc(app: ^App, host: ^Host, action: platform.Hit) {
	switch action {
	case .Minimize:
		if host.window != nil do platform.window_minimize(host.window)
		else do canvas_show(host, false)
	case .Maximize:
		if host.window != nil do platform.window_toggle_maximize(host.window)
		else do host.canvas.maximized = !host.canvas.maximized
	case .Close:
		host_request_close(app, host)
	case .Client, .Caption:
	}
}

host_drag_finished :: proc(app: ^App) {
	for &host in app.hosts {
		ui.press_cancel(&host.gui)
		host.dirty = true
	}
}

remember_placement :: proc(app: ^App, host: ^Host) {
	if host.kind != .Main || host.window == nil do return
	placement := platform.window_placement(host.window)
	if placement == host.placement do return
	host.placement = placement
	saved := model.Window_Placement {
		x         = placement.bounds.x,
		y         = placement.bounds.y,
		width     = placement.bounds.z,
		height    = placement.bounds.w,
		maximized = placement.maximized,
	}
	model.settings_remember_window(&app.model, saved, app.model.settings.sidebar_width)
}

restore_placement :: proc(app: ^App, host: ^Host) {
	settings := app.model.settings
	settings.restore_window_position ||= app.options.resume
	saved, ok := model.settings_restored_placement(settings).?
	if !ok do return
	bounds := [4]i32{saved.x, saved.y, saved.width, saved.height}
	if app.background do bounds.xy = offscreen_corner()
	platform.window_set_placement(host.window, {bounds = bounds, maximized = saved.maximized})
	host.placement = platform.window_placement(host.window)
}

offscreen_corner :: proc() -> [2]i32 {
	right := win.GetSystemMetrics(win.SM_XVIRTUALSCREEN) + win.GetSystemMetrics(win.SM_CXVIRTUALSCREEN)
	return {right + OFFSCREEN_GAP, win.GetSystemMetrics(win.SM_YVIRTUALSCREEN)}
}

PRESS_OUTSIDE :: input.Mouse_Event {
	pos    = {-1, -1},
	button = .Left,
	down   = true,
	clicks = 1,
}

host_frame_pressed :: proc(app: ^App, host: ^Host) {
	if len(host.gui.overlays) == 0 do return
	append(&host.window.events, PRESS_OUTSIDE, input.Mouse_Leave{})
	tick_from_window(app)
}

@(private = "file")
frame_pressed :: proc(app: ^App, hwnd: win.HWND, part: win.WPARAM) {
	if part == win.HTMINBUTTON || part == win.HTMAXBUTTON || part == win.HTCLOSE do return
	for &host in app.hosts do if host.window != nil && host.window.hwnd == rawptr(hwnd) do host_frame_pressed(app, &host)
}

@(private = "file")
session_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, id: win.UINT_PTR, data: win.DWORD_PTR) -> win.LRESULT {
	app := (^App)(rawptr(uintptr(data)))
	switch msg {
	case win.WM_ENDSESSION:
		if wparam == 0 do break
		context = app.platform.ctx
		session_ended(app)
		return 0
	case win.WM_NCLBUTTONDOWN, win.WM_NCRBUTTONDOWN, win.WM_NCMBUTTONDOWN:
		context = app.platform.ctx
		frame_pressed(app, hwnd, wparam)
	}
	return win.DefSubclassProc(hwnd, msg, wparam, lparam)
}
