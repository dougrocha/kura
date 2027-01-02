package app

import "core:log"
import "core:math"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "../media"
import "../model"
import "../shell"
import "../sys"
import "veil:platform"
import "veil:ui"

DRAG_PICTURE :: 96

DRAG_PICTURE_RADIUS :: 6

@(private = "file")
DRAG_TICK_MS :: 10

@(private = "file")
DESKTOP_IS_VISIBLE :: win.DWORD(0x0001)

Drag_Leaves :: enum u8 {
	Its_Press,
	Its_Box,
}

Drag_Files :: #type proc(app: ^App, path: string, picture: Maybe(shell.Drag_Image)) -> shell.Drag_Result

Drag_Out :: struct {
	from:  ui.Id,
	grip:  [2]f32,
	key:   model.Image_Key,
	path:  string,
	files: Drag_Files,
	ended: shell.Drag_Result,
}

drag_watch :: proc(app: ^App, s: ui.Signal, key: model.Image_Key, picture: ui.Rect, leaves: Drag_Leaves) {
	d := &app.drag
	if s.pressed do d.from = 0
	if !s.dragging || d.from == s.box.id do return
	if leaves == .Its_Box && ui.rect_contains(s.rect, s.mouse) do return
	d.from, d.key, d.grip = s.box.id, key, 0.5
	if ui.rect_contains(picture, s.press_at) do d.grip = (s.press_at - {picture.x, picture.y}) / {picture.w, picture.h}
	model.start_drag(&app.model, key, app.now)
}

drag_effect :: proc(app: ^App, fx: model.Fx_Drag) {
	if fx.key != app.drag.key || !drag_is_held(app) do return
	drag_forget(app)
	app.drag.path = strings.clone(fx.path)
}

drag_run :: proc(app: ^App) -> (ran: bool) {
	if app.drag.path == "" do return
	defer drag_forget(app)
	if !drag_is_held(app) do return
	bitmap, drawn := drag_picture(app, app.drag.key, app.drag.path)
	defer delete(bitmap.pixels)
	picture: Maybe(shell.Drag_Image)
	if drawn do picture = shell.Drag_Image{bitmap, drag_anchor(app.drag.grip, {bitmap.width, bitmap.height})}
	files := app.drag.files
	if files == nil do files = drag_with_windows
	app.drag.ended = files(app, app.drag.path, picture)
	if app.drag.ended == .Failed do log.warnf("Windows couldn't drag %s", app.drag.path)
	host_drag_finished(app)
	return true
}

drag_decide :: proc(user: rawptr, escape: bool, keys: u32) -> shell.Drag_Step {
	switch {
	case (^App)(user).quit, escape, keys & (sys.ole_MK_RBUTTON | sys.ole_MK_MBUTTON) != 0:
		return .Cancel
	case keys & sys.ole_MK_LBUTTON == 0:
		return .Drop
	}
	return .Continue
}

drag_picture :: proc(app: ^App, key: model.Image_Key, path: string) -> (bitmap: shell.Bitmap, ok: bool) {
	defer media.decoder_thread_end()
	scale := app.hosts[.Main].gui.scale
	side := int(math.round(DRAG_PICTURE * scale))
	source := media.Source {
		folder = app.model.library.thumbnail_dir,
		hash   = model.key_hash(&app.model, key),
		file   = media.GRID_FILE,
	}
	data, found := media.read_thumbnail(source, context.allocator)
	if !found {
		err: os.Error
		data, err = os.read_entire_file(path, context.allocator)
		if err != nil do return
	}
	defer delete(data)
	still := media.decode_still(data, side) or_return
	drag_round(still, DRAG_PICTURE_RADIUS * scale)
	return {still.pixels, still.width, still.height}, true
}

drag_round :: proc(picture: media.Bitmap, radius: f32) {
	half := [2]f32{f32(picture.width), f32(picture.height)} / 2
	radius := min(radius, half.x, half.y)
	for y in 0 ..< picture.height {
		for x in 0 ..< picture.width {
			p := picture.pixels[(y * picture.width + x) * 4:][:4]
			alpha := f32(p[3])
			out := [2]f32{abs(f32(x) + 0.5 - half.x), abs(f32(y) + 0.5 - half.y)} - half + radius
			corner := [2]f32{max(out.x, 0), max(out.y, 0)}
			cover := clamp(radius - math.sqrt(corner.x * corner.x + corner.y * corner.y) + 0.5, 0, 1)
			red, blue := p[0], p[2]
			if alpha > 0 {
				p[0] = u8(min(f32(blue) * 255 / alpha + 0.5, 255))
				p[1] = u8(min(f32(p[1]) * 255 / alpha + 0.5, 255))
				p[2] = u8(min(f32(red) * 255 / alpha + 0.5, 255))
			}
			p[3] = u8(alpha * cover + 0.5)
		}
	}
}

drag_anchor :: proc(grip: [2]f32, size: [2]int) -> [2]int {
	at := grip * {f32(size.x), f32(size.y)}
	return {clamp(int(at.x), 0, max(size.x - 1, 0)), clamp(int(at.y), 0, max(size.y - 1, 0))}
}

@(private = "file")
drag_is_held :: proc(app: ^App) -> bool {
	gui := &app.hosts[.Main].gui
	return app.drag.from != 0 && ui.press_id(gui) == app.drag.from && ui.press_dragging(gui)
}

drag_forget :: proc(app: ^App) {
	delete(app.drag.path)
	app.drag.path = ""
}

drag_with_windows :: proc(app: ^App, path: string, picture: Maybe(shell.Drag_Image)) -> shell.Drag_Result {
	window := app.hosts[.Main].window
	if !app.add.ole || app.background && desktop_is_the_users() do return .Failed
	hwnd := win.HWND(window.hwnd)
	window.modal = true
	timer := win.SetTimer(hwnd, uintptr(app), DRAG_TICK_MS, drag_tick)
	defer {
		if timer != 0 do win.KillTimer(hwnd, timer)
		window.modal = false
	}
	pointer: win.POINT
	win.GetCursorPos(&pointer)
	win.PostMessageW(hwnd, win.WM_MOUSEMOVE, win.MK_LBUTTON, win.LPARAM(int(u32(u16(pointer.x)) | u32(u16(pointer.y)) << 16)))
	return shell.drag_files({path}, picture, drag_decide, app)
}

@(private = "file")
drag_tick :: proc "system" (hwnd: win.HWND, msg: win.UINT, id: win.UINT_PTR, time: win.DWORD) {
	app := (^App)(rawptr(uintptr(id)))
	context = app.platform.ctx
	tick(app, platform.now())
}

@(private = "file")
desktop_is_the_users :: proc() -> bool {
	flags: win.USEROBJECTFLAGS
	read := win.GetUserObjectInformationW(win.HANDLE(win.GetProcessWindowStation()), .UOI_FLAGS, &flags, size_of(flags), nil)
	return !read || flags.dwFlags & DESKTOP_IS_VISIBLE != 0
}
