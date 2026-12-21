#+build windows
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "core:time"

import app "../../src/app"
import shell "../../src/shell"
import sys "../../src/sys"
import verify "../../tools/verify"
import "veil:ui"

APP_TIMEOUT_MS :: 20_000
APP_IDLE_WAIT_MS :: 10
POINTER_START :: win.POINT{40, 40}
POINTER_OUT :: win.POINT{900, 500}
STEP_MS :: 30
LAST_STEP :: 14
FRAMES_WANTED :: 10
DRAGDROP_E_ALREADYREGISTERED :: win.HRESULT(-2147221247)

App_Run :: struct {
	report:     verify.Report,
	said:       strings.Builder,
	session:    verify.Session,
	seeded:     []verify.Seeded,
	app:        ^app.App,
	receiver:   win.PROCESS_INFORMATION,
	receiving:  win.HWND,
	inbox:      string,
	pointer:    win.POINT,
	over:       win.HWND,
	plan:       Plan,
	step:       int,
	redraw:     bool,
	frames:     u64,
	drawn:      u64,
	started:    time.Tick,
}

Plan :: enum {
	Drop,
	Escape,
}

Dragged :: struct {
	file:    string,
	name:    string,
	picture: bool,
}

DRAGGED := [?]Dragged {
	{"checker.png", "Checkerboard.png", false},
	{"ripples.jpg", "Ripples.jpg", false},
	{"spinner.gif", "Loading spinner.gif", false},
	{"checker.png", "Checkerboard.png", true},
	{"ripples.jpg", "Ripples.jpg", true},
	{"spinner.gif", "Loading spinner.gif", true},
}

app_run: App_Run

run_app_inside :: proc(report_path: string) -> int {
	if !report_open(report_path) do return 2
	if !in_private_station() {
		check(false, "private window station", "running in ", station_name(), ", refusing to run")
		return report_close("probe_drop app")
	}
	if app_start() do app_drags()
	app_stop()
	return report_close("probe_drop app")
}

app_start :: proc() -> bool {
	r := &app_run
	r.said = strings.builder_make()
	verify.capture = &r.said
	problem := verify.session_open(&r.session, verify.server_binary())
	check(problem == "", "server", "a loopback server is running", problem)
	if problem != "" do return false
	r.seeded = verify.seed(&r.report, &r.session)
	check(r.seeded != nil, "server", "holds ", len(r.seeded), " images")

	root := r.session.root
	temp := fmt.aprintf("%s/temp", root)
	r.inbox = fmt.aprintf("%s/inbox", root)
	os.make_directory_all(temp)
	os.make_directory_all(r.inbox)
	places := [?][2]string {
		{"KURA_URL", r.session.url},
		{"KURA_LIBRARY", r.session.library},
		{"KURA_STATE", fmt.aprintf("%s/state", root)},
		{"KURA_CONFIG", fmt.aprintf("%s/config.toml", root)},
		{"KURA_APP_STATE", fmt.aprintf("%s/app-state", root)},
		{"TEMP", temp},
		{"TMP", temp},
	}
	for place in places do os.set_env(place[0], place[1])

	started: bool
	r.receiver, started = start_child(fmt.tprintf(`--drop-window "%s" %d`, r.inbox, os.get_pid()))
	check(started, "receiver", "another process, ", r.receiver.dwProcessId, ", waits for drops")

	r.app = new(app.App)
	r.app.background = true
	problem = app.app_open(r.app)
	check(problem == "", "app", "opened in the private window station", problem)
	if problem != "" do return false
	loaded := run_until(proc(a: ^app.App) -> bool {
		return len(a.model.library.images) == len(app_run.seeded) && row_named("Checkerboard") != nil
	})
	ready := run_until(proc(_: ^app.App) -> bool {
		app_run.receiving = win.FindWindowW(RECEIVER_CLASS, nil)
		return app_run.receiving != nil
	})
	check(loaded && ready, "app", "shows the library, and the receiver's window is ready")
	return loaded && ready
}

app_stop :: proc() {
	r := &app_run
	if r.app != nil do app.app_close(r.app)
	if r.receiver.hProcess != nil {
		win.PostMessageW(r.receiving, win.WM_CLOSE, 0, 0)
		if win.WaitForSingleObject(r.receiver.hProcess, 5000) != win.WAIT_OBJECT_0 do win.TerminateProcess(r.receiver.hProcess, 3)
		win.CloseHandle(r.receiver.hProcess)
		win.CloseHandle(r.receiver.hThread)
	}
	verify.session_close(&r.report, &r.session, false)
	verify.capture = nil
	check(r.report.failed == 0, "server", "stopped, and its folder is gone")
}

run_until :: proc(done: proc(a: ^app.App) -> bool, limit_ms := APP_TIMEOUT_MS) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(limit_ms) {
		app.run_once(app_run.app, APP_IDLE_WAIT_MS)
		if done(app_run.app) do return true
	}
	return false
}

node_named :: proc(role: ui.Role, name: string) -> ^ui.Semantic_Node {
	for &node in app_run.app.hosts[.Main].tree.nodes do if node.role == role && node.name == name do return &node
	return nil
}

row_named :: proc(name: string) -> ^ui.Semantic_Node {
	return node_named(.List_Row, name)
}

app_drags :: proc() {
	r := &app_run
	host := &r.app.hosts[.Main]
	host.window.background = false
	host.window.tracking = .Client
	r.pointer = POINTER_START
	pointed := import_replace("GetCursorPos", rawptr(probe_cursor)) && import_replace("WindowFromPoint", rawptr(probe_window_at))
	check(pointed, "pointer", "OLE asks the probe where the pointer is; the station has none")
	if !pointed do return

	r.redraw = true
	for dragged in DRAGGED {
		name := filepath.stem(dragged.name)
		title := fmt.aprintf("%s from the %s", dragged.name, dragged.picture ? "large picture" : "list")
		inbox := fmt.aprintf("%s/%s", r.inbox, dragged.name)
		os.remove(inbox)
		if !drag_do(name, dragged.picture, .Drop, r.receiving) {
			check(false, title, "no drag started")
			continue
		}
		run_until(proc(_: ^app.App) -> bool {return false}, 100)
		got, _ := os.read_entire_file(inbox, context.temp_allocator)
		want, _ := os.read_entire_file(fmt.tprintf("%s/%s", verify.data_dir(), dragged.file), context.temp_allocator)
		check(r.app.drag.ended == .Dropped, title, "Windows says ", r.app.drag.ended)
		check(len(want) > 0 && slice.equal(got, want), title, "the other process holds ", len(got), " of ", len(want), " bytes")
		check_rest(title)
		if r.redraw do check(r.drawn >= FRAMES_WANTED, title, r.drawn, " frames drawn during the drag, for ", LAST_STEP - 1, " changes")
		r.redraw = false
	}

	check(drag_do("Ripples", false, .Escape, r.receiving) && r.app.drag.ended == .Cancelled, "Escape", "ends the drag: ", r.app.drag.ended)
	check_rest("Escape")

	images := len(r.app.model.library.images)
	target := &r.app.add.target
	check(sys.ole_RegisterDragDrop(target.window, &target.com) == DRAGDROP_E_ALREADYREGISTERED, "own drop", "Kura's window takes drops")
	real := target.vtbl
	asking := real^
	asking.DragEnter = own_enter
	own_real = real.DragEnter
	target.vtbl = &asking
	dragged := drag_do("Ripples", false, .Drop, win.HWND(host.window.hwnd))
	target.vtbl = real
	check(dragged && r.app.drag.ended == .Refused && own_asked == 1, "own drop", "Kura's window was asked ", own_asked, " time and refuses it: ", r.app.drag.ended)
	run_until(proc(_: ^app.App) -> bool {return false}, 500)
	check(len(r.app.model.library.images) == images && r.app.model.posted == nil, "own drop", "still ", images, " images, and no notice")
	check_rest("own drop")

	click(row_named("Checkerboard"))
	picked := run_until(proc(_: ^app.App) -> bool {return node_named(.Image, "Checkerboard") != nil}, 3000)
	check(picked, "after the drags", "a click still picks a row")
}

check_rest :: proc(title: string) {
	host := &app_run.app.hosts[.Main]
	check(host.gui.press == {} && host.window.buttons_down == {} && !host.window.modal && win.GetCapture() == nil, title, "nothing stays pressed, captured or modal")
}

drag_do :: proc(name: string, picture: bool, plan: Plan, over: win.HWND) -> bool {
	r := &app_run
	host := &r.app.hosts[.Main]
	hwnd := win.HWND(host.window.hwnd)
	if picture {
		click(row_named(name))
		wanted = name
		if !run_until(proc(_: ^app.App) -> bool {return node_named(.Image, wanted) != nil}, 5000) do return false
	}
	node := picture ? node_named(.Image, name) : row_named(name)
	if node == nil do return false
	at := [2]f32{node.rect.x + 30, node.rect.y + 20}
	r.plan, r.over, r.pointer, r.step = plan, over, POINTER_START, 0
	r.app.drag.ended = .Failed
	button_hold(true)
	mouse_send(hwnd, win.WM_MOUSEMOVE, 0, at)
	mouse_send(hwnd, win.WM_LBUTTONDOWN, win.MK_LBUTTON, at)
	app.run_once(r.app, 0)
	mouse_send(hwnd, win.WM_MOUSEMOVE, win.MK_LBUTTON, at + {20, 2})
	app.run_once(r.app, 0)
	mouse_send(hwnd, win.WM_MOUSEMOVE, win.MK_LBUTTON, {node.rect.x + node.rect.w + 40, at.y + 60})
	r.frames = r.app.stats.frames
	timer := win.SetTimer(nil, 0, STEP_MS, probe_step)
	defer win.KillTimer(nil, timer)
	r.started = time.tick_now()
	ended := run_until(proc(a: ^app.App) -> bool {return a.drag.ended != .Failed}, 8000)
	button_hold(false)
	return ended
}

wanted: string

own_asked: int

own_real: proc "system" (this: ^sys.ole_IDropTarget, data: ^sys.ole_IDataObject, key_state: u32, pt: sys.ole_POINTL, effect: ^u32) -> win.HRESULT

own_enter :: proc "system" (this: ^sys.ole_IDropTarget, data: ^sys.ole_IDataObject, key_state: u32, pt: sys.ole_POINTL, effect: ^u32) -> win.HRESULT {
	own_asked += 1
	return own_real(this, data, key_state, pt, effect)
}

click :: proc(node: ^ui.Semantic_Node) {
	if node == nil do return
	hwnd := win.HWND(app_run.app.hosts[.Main].window.hwnd)
	at := [2]f32{node.rect.x + 30, node.rect.y + 20}
	mouse_send(hwnd, win.WM_MOUSEMOVE, 0, at)
	mouse_send(hwnd, win.WM_LBUTTONDOWN, win.MK_LBUTTON, at)
	app.run_once(app_run.app, 0)
	mouse_send(hwnd, win.WM_LBUTTONUP, 0, at)
	app.run_once(app_run.app, 0)
}

mouse_send :: proc(hwnd: win.HWND, msg: win.UINT, keys: win.WPARAM, at: [2]f32) {
	win.SendMessageW(hwnd, msg, keys, win.LPARAM(int(u32(u16(i16(at.x))) | u32(u16(i16(at.y))) << 16)))
}

button_hold :: proc(down: bool) {
	keys: [256]u8
	GetKeyboardState(&keys[0])
	keys[win.VK_LBUTTON] = down ? 0x80 : 0
	SetKeyboardState(&keys[0])
}

probe_step :: proc "system" (_: win.HWND, _: win.UINT, _: win.UINT_PTR, _: win.DWORD) {
	context = main_context
	r := &app_run
	if !r.app.hosts[.Main].window.modal do return
	capture := win.GetCapture()
	r.step += 1
	if r.redraw do r.app.platform.look.dark = !r.app.platform.look.dark
	switch r.step {
	case 1:
		r.frames = r.app.stats.frames
		win.PostMessageW(capture, win.WM_MOUSEMOVE, win.MK_LBUTTON, pointer_at())
	case 2 ..< LAST_STEP:
		r.pointer = {POINTER_OUT.x + i32(r.step), POINTER_OUT.y}
		win.PostMessageW(capture, win.WM_MOUSEMOVE, win.MK_LBUTTON, pointer_at())
	case LAST_STEP:
		r.drawn = r.app.stats.frames - r.frames
		if r.plan == .Escape {
			win.PostMessageW(capture, win.WM_KEYDOWN, win.VK_ESCAPE, 1)
			return
		}
		button_hold(false)
		win.PostMessageW(capture, win.WM_LBUTTONUP, 0, pointer_at())
	}
}

pointer_at :: proc() -> win.LPARAM {
	return win.LPARAM(int(u32(u16(app_run.pointer.x)) | u32(u16(app_run.pointer.y)) << 16))
}

probe_cursor :: proc "system" (point: ^win.POINT) -> win.BOOL {
	point^ = app_run.pointer
	return true
}

probe_window_at :: proc "system" (point: win.POINT) -> win.HWND {
	return point.x >= POINTER_OUT.x ? app_run.over : nil
}

import_replace :: proc(name: string, with: rawptr) -> bool {
	ole := uintptr(win.GetModuleHandleW(win.L("ole32.dll")))
	dos := (^win.IMAGE_DOS_HEADER)(rawptr(ole))
	headers := (^win.IMAGE_NT_HEADERS64)(rawptr(ole + uintptr(dos.e_lfanew)))
	imports := headers.OptionalHeader.ImportTable
	Import :: struct {
		names, stamp, forwarder, dll, thunks: u32,
	}
	entries := ([^]Import)(rawptr(ole + uintptr(imports.VirtualAddress)))
	for i := 0; entries[i].thunks != 0; i += 1 {
		if !strings.equal_fold(string(cstring(rawptr(ole + uintptr(entries[i].dll)))), "user32.dll") do continue
		names := ([^]u64)(rawptr(ole + uintptr(entries[i].names)))
		thunks := ([^]rawptr)(rawptr(ole + uintptr(entries[i].thunks)))
		for n := 0; names[n] != 0; n += 1 {
			if names[n] >> 63 != 0 || string(cstring(rawptr(ole + uintptr(names[n]) + 2))) != name do continue
			before: win.DWORD
			if !win.VirtualProtect(&thunks[n], size_of(rawptr), win.PAGE_READWRITE, &before) do return false
			thunks[n] = with
			return bool(win.VirtualProtect(&thunks[n], size_of(rawptr), before, &before))
		}
	}
	return false
}
