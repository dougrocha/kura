#+build windows
package probe_tray

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import stbi "vendor:stb/image"
import "../../src/shell"
import "../../tools/verify"

Call :: struct {
	message: u32,
	data:    win.NOTIFYICONDATAW,
}

calls: [dynamic]Call

events: [dynamic]shell.Tray_Event

frames_seen: int

state: shell.Tray_State

taskbar_missing: bool

MENU_TIMEOUT :: 5 * time.Second

PRF_EVERYTHING :: 0x2 | 0x4 | 0x8 | 0x10 | 0x20

Menu_Turn :: struct {
	keys: []win.WPARAM,
	png:  string,
	size: [2]i32,
	dark: bool,
	drew: bool,
	seen: bool,
}

record :: proc(message: u32, data: ^win.NOTIFYICONDATAW) -> bool {
	append(&calls, Call{message, data^})
	return !taskbar_missing
}

inside_main :: proc() -> int {
	r: verify.Report
	if !verify.expect(&r, in_private_station(), "running in a private window station, not the user's desktop") do return 1
	if !verify.expect(&r, win.FindWindowW(win.L("Shell_TrayWnd"), nil) == nil, "no taskbar exists here") do return 1

	t := new(shell.Tray)
	desc := shell.Tray_Desc {
		icon = 1,
		shell = {notify = record, choose = shell.tray_choose},
		state = proc(user: rawptr) -> shell.Tray_State {return state},
		on_event = proc(user: rawptr, event: shell.Tray_Event) {
			if event == .Frame {
				frames_seen += 1
			} else {
				append(&events, event)
			}
		},
	}
	verify.expect(&r, shell.tray_show(t, desc), "tray_show made its hidden window")
	verify.expect(&r, sent(0, {win.NIM_ADD, win.NIM_SETVERSION}), "the shell was asked for NIM_ADD, then NIM_SETVERSION")
	icon := calls[0].data
	tip, _ := win.wstring_to_utf8(cstring16(&icon.szTip[0]), -1, context.temp_allocator)
	verify.expect(&r, icon.hWnd == t.hwnd && icon.uCallbackMessage == shell.TRAY_CALLBACK && calls[1].data.uVersion == 4, "it carries our window, the callback message and version 4")
	verify.expect(&r, tip == "Kura", "its tooltip reads %q", tip)
	verify.expect(&r, u32(win.GetWindowLongW(t.hwnd, win.GWL_STYLE)) & win.WS_VISIBLE == 0, "the tray's window is not visible")
	verify.expect(&r, !shell.shell_notify(win.NIM_MODIFY, &icon), "the real Shell_NotifyIconW reports failure without a taskbar")

	callback(t, win.NIN_SELECT)
	verify.expect(&r, took({.Toggle}), "a click toggles the main window")
	callback(t, win.NIN_SELECT)
	verify.expect(&r, took({}), "the second click of a double click does nothing")
	time.sleep(700 * time.Millisecond)
	callback(t, shell.NIN_KEYSELECT)
	verify.expect(&r, took({.Toggle}), "Enter on the icon toggles it too")

	out := verify.join(verify.windows_root(), "build", "probe_tray")
	os.make_directory_all(out)
	down, enter, escape := win.WPARAM(win.VK_DOWN), win.WPARAM(win.VK_RETURN), win.WPARAM(win.VK_ESCAPE)
	state = {quick_pick_keys = "Ctrl+Alt+K", start_with_windows = true, dark = true}
	menu(&r, t, {down, enter}, verify.join(out, "menu-dark.png"), .Show)
	verify.expect(&r, menu_mode() == 2, "Windows was told to draw menus dark")
	state.dark = false
	menu(&r, t, {down, down, enter}, verify.join(out, "menu-light.png"), .Quick_Pick)
	verify.expect(&r, menu_mode() == 3, "and light when the app is light")
	menu(&r, t, {down, down, down, enter}, "", .Add_From_Clipboard)
	menu(&r, t, {down, down, down, down, enter}, "", .Settings)
	menu(&r, t, {down, down, down, down, down, enter}, "", .Start_With_Windows)
	menu(&r, t, {down, down, down, down, down, down, enter}, "", .Quit)
	before := len(calls)
	menu(&r, t, {escape}, "", .None)
	verify.expect(&r, sent(before, {win.NIM_SETFOCUS}), "leaving the menu gives the notification area the focus back")
	verify.expect(&r, frames_seen > 0, "the app kept drawing while the menu was open (%d ticks)", frames_seen)

	before = len(calls)
	created := win.RegisterWindowMessageW(win.L("TaskbarCreated"))
	win.PostMessageW(win.HWND_BROADCAST, created, 0, 0)
	pump(200 * time.Millisecond)
	verify.expect(&r, sent(before, {win.NIM_ADD, win.NIM_SETVERSION}), "a TaskbarCreated broadcast puts the icon back")

	taskbar_missing = true
	before = len(calls)
	win.PostMessageW(t.hwnd, created, 0, 0)
	pump(200 * time.Millisecond)
	verify.expect(&r, sent(before, {win.NIM_ADD, win.NIM_MODIFY}) && !t.added, "a refused icon is noticed")
	taskbar_missing = false
	before = len(calls)
	pump(1300 * time.Millisecond)
	verify.expect(&r, sent(before, {win.NIM_ADD, win.NIM_SETVERSION}) && t.added, "and asked for again a second later")

	before = len(calls)
	told := shell.tray_tell(t, "Quick Pick", "Couldn't paste, but the image is copied. Press Ctrl+V.", true)
	verify.expect(&r, told && sent(before, {win.NIM_MODIFY}), "tray_tell sends one NIM_MODIFY")
	news := calls[before].data
	text, _ := win.wstring_to_utf8(cstring16(&news.szInfo[0]), -1, context.temp_allocator)
	verify.expect(&r, news.uFlags & win.NIF_INFO != 0 && news.dwInfoFlags == 2, "it is a warning notification that says %q", text)
	verify.expect(&r, news.hWnd == t.hwnd && news.uID == icon.uID && t.data.uFlags & win.NIF_INFO == 0, "for our icon, and later changes don't repeat it")
	before = len(calls)
	shell.tray_tell(t, "Quick Pick", strings.repeat("very long ", 60, context.temp_allocator), false)
	verify.expect(&r, calls[before].data.szInfo[255] == 0 && calls[before].data.dwInfoFlags == 0x10, "a long text is cut to fit, and good news makes no sound")

	before = len(calls)
	hwnd := t.hwnd
	shell.tray_hide(t)
	verify.expect(&r, sent(before, {win.NIM_DELETE}) && !win.IsWindow(hwnd), "tray_hide removes the icon and its window")
	return verify.summary(&r) ? 0 : 1
}

menu_mode :: proc() -> i32 {
	theme := win.GetModuleHandleW(win.L("uxtheme.dll"))
	set_mode := cast(proc "system" (mode: i32) -> i32)win.GetProcAddress(theme, transmute(cstring)uintptr(135))
	mode := set_mode(0)
	set_mode(mode)
	return mode
}

sent :: proc(from: int, wanted: []u32) -> bool {
	if len(calls) - from != len(wanted) do return false
	for message, i in wanted do if calls[from + i].message != message do return false
	return true
}

took :: proc(wanted: []shell.Tray_Event) -> bool {
	same := slice.equal(events[:], wanted)
	clear(&events)
	return same
}

callback :: proc(t: ^shell.Tray, event: u32, at: [2]i32 = {}) {
	where_ := win.WPARAM(u32(u16(i16(at.x))) | u32(u16(i16(at.y))) << 16)
	win.PostMessageW(t.hwnd, shell.TRAY_CALLBACK, where_, win.LPARAM(event | shell.TRAY_ICON_ID << 16))
	pump(50 * time.Millisecond)
}

pump :: proc(span: time.Duration) {
	started := time.tick_now()
	for {
		msg: win.MSG
		for win.PeekMessageW(&msg, nil, 0, 0, win.PM_REMOVE) {
			win.TranslateMessage(&msg)
			win.DispatchMessageW(&msg)
		}
		if time.tick_since(started) >= span do return
		time.sleep(5 * time.Millisecond)
	}
}

menu :: proc(r: ^verify.Report, t: ^shell.Tray, keys: []win.WPARAM, png: string, wanted: shell.Tray_Event) {
	turn := Menu_Turn {
		keys = keys,
		png  = png,
		dark = state.dark,
	}
	owner := t.hwnd
	Shared :: struct {
		turn:  ^Menu_Turn,
		owner: win.HWND,
	}
	shared := Shared{&turn, owner}
	hand := thread.create_and_start_with_poly_data(&shared, proc(shared: ^Shared) {drive_menu(shared.turn, shared.owner)})
	defer thread.destroy(hand)
	callback(t, win.WM_CONTEXTMENU, {400, 400})
	thread.join(hand)
	got := len(events) > 0 ? events[0] : shell.Tray_Event.None
	count := len(events)
	clear(&events)
	verify.expect(r, turn.seen && got == wanted && count == (wanted == .None ? 0 : 1), "the menu opened and answered %v", got)
	if png != "" do verify.expect(r, turn.drew, "menu %v drawn to %s", turn.size, png)
}

drive_menu :: proc(turn: ^Menu_Turn, owner: win.HWND) {
	started := time.tick_now()
	hwnd: win.HWND
	for time.tick_since(started) < MENU_TIMEOUT {
		hwnd = win.FindWindowW(win.L("#32768"), nil)
		if hwnd != nil && u32(win.GetWindowLongW(hwnd, win.GWL_STYLE)) & win.WS_VISIBLE != 0 do break
		time.sleep(5 * time.Millisecond)
	}
	turn.seen = hwnd != nil
	time.sleep(150 * time.Millisecond)
	if turn.png != "" && hwnd != nil do turn.drew = save_window(hwnd, turn.png, &turn.size)
	for key in turn.keys {
		win.PostMessageW(owner, win.WM_KEYDOWN, key, 1)
		win.PostMessageW(owner, win.WM_KEYUP, key, 1)
	}
}

save_window :: proc(hwnd: win.HWND, path: string, size: ^[2]i32) -> bool {
	r: win.RECT
	win.GetWindowRect(hwnd, &r)
	width, height := r.right - r.left, r.bottom - r.top
	size^ = {width, height}
	if width <= 0 || height <= 0 do return false
	dc := win.CreateCompatibleDC(nil)
	defer win.DeleteDC(dc)
	info := win.BITMAPINFO {
		bmiHeader = {
			biSize = size_of(win.BITMAPINFOHEADER),
			biWidth = width,
			biHeight = -height,
			biPlanes = 1,
			biBitCount = 32,
			biCompression = win.BI_RGB,
		},
	}
	bits: rawptr
	bitmap := win.CreateDIBSection(dc, &info, win.DIB_RGB_COLORS, &bits, nil, 0)
	if bitmap == nil do return false
	defer win.DeleteObject(win.HGDIOBJ(bitmap))
	old := win.SelectObject(dc, win.HGDIOBJ(bitmap))
	result: win.DWORD_PTR
	printed := win.SendMessageTimeoutW(hwnd, win.WM_PRINT, win.WPARAM(uintptr(dc)), PRF_EVERYTHING, 0, 2000, &result) != 0
	win.SelectObject(dc, old)
	if !printed do return false
	pixels := slice.clone(([^]u8)(bits)[:int(width) * int(height) * 4], context.temp_allocator)
	for i := 0; i + 3 < len(pixels); i += 4 {
		pixels[i], pixels[i + 2] = pixels[i + 2], pixels[i]
		pixels[i + 3] = 0xFF
	}
	return stbi.write_png(fmt.ctprintf("%s", path), i32(width), i32(height), 4, raw_data(pixels), 0) != 0
}

usage :: proc() {
	fmt.eprintln("probe_tray runs its tray part in a private window station; start it without arguments")
}
