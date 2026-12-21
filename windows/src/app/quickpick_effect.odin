package app

import "core:log"
import "core:math/linalg"
import win "core:sys/windows"
import "../model"
import "../shell"
import "veil:input"
import "veil:platform"
import "veil:text"

QUICK_PICK_TITLE :: "Quick Pick"

Quick_Pick :: struct {
	edit:        text.Edit,
	edit_ready:  bool,
	items:       [dynamic]model.Image_Key,
	listed:      u64,
	fresh:       bool,
	remembered:  bool,
	opened_at:   f64,
	front:       shell.Front_Shell,
	over:        win.HWND,
	room:        shell.Panel_Room,
	grab:        Maybe([2]f32),
	moved:       Maybe([2]i32),
	paste:       Maybe(shell.Paste),
	paste_key:   model.Image_Key,
	asked:       bool,
	prepared:    bool,
	first_frame: f64,
}

@(private = "file")
PRETEND_FRONT :: shell.Front_Shell {
	window = proc() -> win.HWND {return win.HWND(uintptr(1))},
	pointer = proc() -> [2]i32 {return {}},
	focus = proc(window: win.HWND) -> bool {return true},
	is_elevated = proc(window: win.HWND) -> bool {return false},
	held = proc() -> shell.Held_Keys {return .None},
	press_paste = proc(window: win.HWND) -> bool {return true},
}

Pretend_Front :: enum u8 {
	Normal,
	Administrator,
	Stuck,
}

quick_pick_pretend :: proc(app: ^App, kind: Pretend_Front) {
	front := PRETEND_FRONT
	switch kind {
	case .Normal:
	case .Administrator:
		front.is_elevated = proc(window: win.HWND) -> bool {return true}
	case .Stuck:
		front.press_paste = proc(window: win.HWND) -> bool {return false}
	}
	app.quick_pick.front = front
}

quick_pick_open :: proc(app: ^App) -> bool {
	host := &app.hosts[.Quick_Pick]
	if host_is_open(host) do return true
	app.quick_pick.prepared = true
	size := quick_pick_size(0, 1)
	if !host_open(app, .Quick_Pick, {title = QUICK_PICK_TITLE, kind = .Panel, size = size, icon = APP_ICON}) do return false
	app.quick_pick.room = quick_pick_room(app)
	quick_pick_fit(app, host)
	if host_attach(app, host) do return true
	host_close(app, host)
	return false
}

quick_pick_show :: proc(app: ^App) {
	host := &app.hosts[.Quick_Pick]
	q := &app.quick_pick
	if !quick_pick_open(app) {
		log.error("Quick Pick has no window")
		model.launcher_closed(&app.model, app.now)
		return
	}
	q.fresh = true
	q.remembered = app.model.launcher.query != "" || app.model.launcher.highlighted != 0
	q.opened_at = app.now
	q.asked = host.window != nil
	q.grab, q.moved = nil, nil
	q.over = quick_pick_front(app).window()
	if host.window != nil do q.room = quick_pick_room(app)
	quick_pick_fit(app, host)
	host_clear_input(host)
	host_show(app, host, true)
}

quick_pick_hide :: proc(app: ^App) {
	host := &app.hosts[.Quick_Pick]
	if host.window != nil && host.window.active && app.quick_pick.over != nil do quick_pick_front(app).focus(app.quick_pick.over)
	host_hide(app, host)
	host_clear_input(host)
}

quick_pick_update :: proc(app: ^App) {
	host := &app.hosts[.Quick_Pick]
	if !host_is_open(host) {
		if quick_pick_pending(app) do quick_pick_open(app)
		return
	}
	if lost_focus(host) do model.launcher_close(&app.model, app.now)
	quick_pick_drag(app, host)
	if app.model.launcher.open && host_on_screen(host) do quick_pick_fit(app, host)
	paste_advance(app)
}

quick_pick_grab :: proc(app: ^App) {
	host := &app.hosts[.Quick_Pick]
	q := &app.quick_pick
	if host.window == nil || .Left not_in host.window.buttons_down do return
	corner := shell.window_bounds(win.HWND(host.window.hwnd)).xy
	q.grab = linalg.to_f32(quick_pick_front(app).pointer() - corner) / quick_pick_scale(q.room)
}

quick_pick_wait :: proc(app: ^App) -> u32 {
	if quick_pick_pending(app) do return 0
	return app.quick_pick.paste != nil ? shell.PASTE_RETRY_MS : WAIT_FOREVER
}

quick_pick_presented :: proc(app: ^App) {
	q := &app.quick_pick
	if !q.asked do return
	q.asked = false
	q.first_frame = platform.now() - q.opened_at
	log.infof("quick pick: first frame %.2f ms after the command", q.first_frame * 1000)
}

quick_pick_close :: proc(app: ^App) {
	q := &app.quick_pick
	text.edit_destroy(&q.edit)
	delete(q.items)
	q^ = {}
}

quick_pick_items :: proc(app: ^App) -> []model.Image_Key {
	q := &app.quick_pick
	if q.items == nil || q.listed != app.model.revision {
		clear(&q.items)
		model.launcher_items(&app.model, app.now, &q.items)
		q.listed = app.model.revision
	}
	return q.items[:]
}

paste_effect :: proc(app: ^App, fx: model.Fx_Paste) {
	q := &app.quick_pick
	front := quick_pick_front(app)
	switch {
	case q.over == nil || shell.window_is_ours(q.over):
		post(app, model.Paste_Done{key = fx.key, outcome = .Copied_Here})
	case front.is_elevated(q.over):
		post(app, model.Paste_Done{key = fx.key, outcome = .Copied_Only})
	case:
		q.paste_key = fx.key
		q.paste = shell.paste_begin(q.over, app.now)
		paste_advance(app)
	}
}

paste_advance :: proc(app: ^App) {
	q := &app.quick_pick
	paste, pasting := q.paste.?
	if !pasting do return
	step := shell.paste_step(paste, quick_pick_front(app), app.now)
	if step == .Waiting do return
	q.paste = nil
	post(app, model.Paste_Done{key = q.paste_key, outcome = step == .Pressed ? .Pasted : .Failed})
}

@(private = "file")
quick_pick_front :: proc(app: ^App) -> shell.Front_Shell {
	if app.quick_pick.front.window != nil do return app.quick_pick.front
	return app.background ? PRETEND_FRONT : shell.FRONT_SHELL
}

@(private = "file")
quick_pick_pending :: proc(app: ^App) -> bool {
	main := &app.hosts[.Main]
	if !app.opened || app.quick_pick.prepared do return false
	if host_drawable(main) && (main.hash == 0 || host_wants_frame(app, main)) do return false
	return app.model.library.has_library || model.library_error(&app.model) != ""
}

@(private = "file")
quick_pick_room :: proc(app: ^App) -> shell.Panel_Room {
	room := shell.panel_room(quick_pick_front(app).pointer())
	if app.background do room.work.xy = offscreen_corner()
	return room
}

@(private = "file")
quick_pick_fit :: proc(app: ^App, host: ^Host) {
	count := len(quick_pick_items(app))
	if host.window == nil {
		size := quick_pick_size(count, host.canvas.scale)
		fitted := [2]f32{f32(size.x), f32(size.y)}
		if host.canvas.size != fitted do canvas_fit(host, fitted, host.canvas.scale)
		return
	}
	room := app.quick_pick.room
	scale := quick_pick_scale(room)
	size := quick_pick_size(count, scale)
	bounds := shell.panel_bounds(room, size, quick_pick_size(model.LAUNCHER_LIMIT, scale).y)
	if at, moved := app.quick_pick.moved.?; moved do bounds = shell.panel_bounds_at(room, size, at)
	shell.panel_move(win.HWND(host.window.hwnd), bounds)
}

@(private = "file")
quick_pick_drag :: proc(app: ^App, host: ^Host) {
	q := &app.quick_pick
	grab, dragging := q.grab.?
	if !dragging do return
	pointer := quick_pick_front(app).pointer()
	if !app.background do q.room = shell.panel_room(pointer)
	q.moved = pointer - linalg.to_i32(linalg.round(grab * quick_pick_scale(q.room)))
	if .Left not_in host.window.buttons_down do q.grab = nil
}

@(private = "file")
quick_pick_scale :: proc(room: shell.Panel_Room) -> f32 {
	return f32(room.dpi) / shell.STANDARD_DPI
}

@(private = "file")
lost_focus :: proc(host: ^Host) -> (lost: bool) {
	events := host.window != nil ? host.window.events[:] : host.canvas.events[:]
	for event in events do if focus, is_focus := event.(input.Focus_Event); is_focus do lost = !focus.focused
	return
}
