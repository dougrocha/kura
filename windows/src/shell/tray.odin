#+build windows
package shell

import "base:runtime"
import "core:strings"
import "core:unicode/utf16"
import win "core:sys/windows"

TRAY_CLASS :: "KuraTray"
TRAY_TIP :: "Kura"
TRAY_ICON_ID :: 1
TRAY_CALLBACK :: win.WM_APP + 1
TRAY_RETRY_MS :: 1000
TRAY_RETRIES :: 30
TRAY_FRAME_MS :: 16
TRAY_TELL_MS :: 10_000
NOTIFYICON_VERSION_4 :: 4
NIN_KEYSELECT :: win.NIN_SELECT | 1

Tray_Event :: enum u8 {
	None,
	Toggle,
	Show,
	Quick_Pick,
	Add_From_Clipboard,
	Settings,
	Start_With_Windows,
	Quit,
	Frame,
	Lost,
	Told,
}

Tray_State :: struct {
	quick_pick_keys:    string,
	start_with_windows: bool,
	dark:               bool,
}

Tray_Entry :: struct {
	event:   Tray_Event,
	label:   string,
	checked: bool,
}

TRAY_ENTRIES :: 8

Tray_Shell :: struct {
	notify: proc(message: u32, data: ^win.NOTIFYICONDATAW) -> bool,
	choose: proc(owner: win.HWND, entries: []Tray_Entry, at: [2]i32, dark: bool) -> Tray_Event,
}

TRAY_SHELL :: Tray_Shell {
	notify = shell_notify,
	choose = tray_choose,
}

Tray_Desc :: struct {
	icon:     u16,
	shell:    Tray_Shell,
	user:     rawptr,
	state:    proc(user: rawptr) -> Tray_State,
	on_event: proc(user: rawptr, event: Tray_Event),
}

Tray :: struct {
	using desc:      Tray_Desc,
	hwnd:            win.HWND,
	data:            win.NOTIFYICONDATAW,
	dpi:             u32,
	taskbar_created: u32,
	added:           bool,
	choosing:        bool,
	attempts:        int,
	selected_at:     u32,
	ctx:             runtime.Context,
}

@(private = "file")
RETRY_TIMER :: 1

@(private = "file")
FRAME_TIMER :: 2

@(private = "file")
TELL_TIMER :: 3

@(private = "file")
NIIF_WARNING :: 0x02

@(private = "file")
NIIF_NOSOUND :: 0x10

@(private = "file")
MESSAGE_ALLOW :: 1

@(private = "file")
Menu_Mode :: enum i32 {
	Default,
	Allow_Dark,
	Force_Dark,
	Force_Light,
}

@(private = "file")
SET_PREFERRED_APP_MODE_ORDINAL :: 135

@(private = "file")
FLUSH_MENU_THEMES_ORDINAL :: 136

foreign import tray_user32 "system:User32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign tray_user32 {
	ChangeWindowMessageFilterEx :: proc(hwnd: win.HWND, message: win.UINT, action: win.DWORD, status: rawptr) -> win.BOOL ---
	GetDoubleClickTime :: proc() -> win.UINT ---
	GetMessageTime :: proc() -> win.LONG ---
}

tray_show :: proc(t: ^Tray, desc: Tray_Desc) -> bool {
	if t.hwnd != nil do return true
	t^ = {
		desc = desc,
		ctx  = context,
	}
	instance := win.HINSTANCE(win.GetModuleHandleW(nil))
	class := win.WNDCLASSEXW {
		cbSize        = size_of(win.WNDCLASSEXW),
		lpfnWndProc   = tray_proc,
		hInstance     = instance,
		lpszClassName = win.L(TRAY_CLASS),
	}
	win.RegisterClassExW(&class)
	t.taskbar_created = win.RegisterWindowMessageW(win.L("TaskbarCreated"))
	t.hwnd = win.CreateWindowExW(win.WS_EX_TOOLWINDOW, win.L(TRAY_CLASS), win.L(TRAY_TIP), win.WS_POPUP, 0, 0, 0, 0, nil, nil, instance, t)
	if t.hwnd == nil do return false
	ChangeWindowMessageFilterEx(t.hwnd, t.taskbar_created, MESSAGE_ALLOW, nil)
	ChangeWindowMessageFilterEx(t.hwnd, TRAY_CALLBACK, MESSAGE_ALLOW, nil)

	t.data = {
		cbSize           = size_of(win.NOTIFYICONDATAW),
		hWnd             = t.hwnd,
		uID              = TRAY_ICON_ID,
		uFlags           = win.NIF_MESSAGE | win.NIF_ICON | win.NIF_TIP | win.NIF_SHOWTIP,
		uCallbackMessage = TRAY_CALLBACK,
	}
	t.data.uVersion = NOTIFYICON_VERSION_4
	_ = win.utf8_to_utf16_buf(t.data.szTip[:len(t.data.szTip) - 1], TRAY_TIP)
	tray_load_icon(t)
	tray_add(t)
	return true
}

tray_hide :: proc(t: ^Tray) {
	if t.added do t.shell.notify(win.NIM_DELETE, &t.data)
	win.SetWindowLongPtrW(t.hwnd, win.GWLP_USERDATA, 0)
	win.DestroyWindow(t.hwnd)
	win.DestroyIcon(t.data.hIcon)
	t^ = {}
}

tray_tell :: proc(t: ^Tray, title, text: string, warning: bool) -> bool {
	if !t.added do return false
	data := t.data
	data.uFlags |= win.NIF_INFO | win.NIF_REALTIME
	data.dwInfoFlags = warning ? NIIF_WARNING : NIIF_NOSOUND
	utf16.encode_string(data.szInfoTitle[:len(data.szInfoTitle) - 1], title)
	utf16.encode_string(data.szInfo[:len(data.szInfo) - 1], text)
	if !t.shell.notify(win.NIM_MODIFY, &data) do return false
	win.SetTimer(t.hwnd, TELL_TIMER, TRAY_TELL_MS, nil)
	return true
}

tray_entries :: proc(state: Tray_State) -> [TRAY_ENTRIES]Tray_Entry {
	quick_pick := "Quick Pick"
	if state.quick_pick_keys != "" do quick_pick = strings.concatenate({quick_pick, "\t", state.quick_pick_keys}, context.temp_allocator)
	return {
		{event = .Show, label = "Show Kura"},
		{event = .Quick_Pick, label = quick_pick},
		{event = .Add_From_Clipboard, label = "Add from Clipboard"},
		{},
		{event = .Settings, label = "Settings…"},
		{event = .Start_With_Windows, label = "Start with Windows", checked = state.start_with_windows},
		{},
		{event = .Quit, label = "Quit Kura"},
	}
}

shell_notify :: proc(message: u32, data: ^win.NOTIFYICONDATAW) -> bool {
	return bool(win.Shell_NotifyIconW(message, data))
}

tray_choose :: proc(owner: win.HWND, entries: []Tray_Entry, at: [2]i32, dark: bool) -> Tray_Event {
	menu_theme(dark)
	menu := win.CreatePopupMenu()
	defer win.DestroyMenu(menu)
	for entry in entries {
		if entry.event == .None {
			win.AppendMenuW(menu, win.MF_SEPARATOR, 0, nil)
			continue
		}
		flags: win.UINT = entry.checked ? win.MF_STRING | win.MF_CHECKED : win.MF_STRING
		win.AppendMenuW(menu, flags, win.UINT_PTR(entry.event), win.utf8_to_wstring(entry.label, context.temp_allocator))
	}
	win.SetMenuDefaultItem(menu, win.UINT(Tray_Event.Show), 0)
	flags: win.UINT = win.TPM_RETURNCMD | win.TPM_NONOTIFY | win.TPM_RIGHTBUTTON | win.TPM_BOTTOMALIGN
	if win.GetSystemMetrics(win.SM_MENUDROPALIGNMENT) != 0 do flags |= win.TPM_RIGHTALIGN
	win.SetForegroundWindow(owner)
	chosen := win.TrackPopupMenu(menu, flags, at.x, at.y, 0, owner, nil)
	win.PostMessageW(owner, win.WM_NULL, 0, 0)
	return Tray_Event(chosen)
}

@(private = "file")
menu_theme :: proc(dark: bool) {
	theme := win.LoadLibraryExW(win.L("uxtheme.dll"), nil, {.LOAD_LIBRARY_SEARCH_SYSTEM32})
	set_mode := cast(proc "system" (mode: Menu_Mode) -> Menu_Mode)win.GetProcAddress(theme, transmute(cstring)uintptr(SET_PREFERRED_APP_MODE_ORDINAL))
	flush := cast(proc "system" ())win.GetProcAddress(theme, transmute(cstring)uintptr(FLUSH_MENU_THEMES_ORDINAL))
	if set_mode == nil || flush == nil do return
	set_mode(dark ? .Force_Dark : .Force_Light)
	flush()
}

@(private = "file")
tray_load_icon :: proc(t: ^Tray) {
	dpi := max(win.GetDpiForWindow(t.hwnd), 96)
	if dpi == t.dpi do return
	edge := win.GetSystemMetricsForDpi(win.SM_CXSMICON, dpi)
	icon := win.HICON(win.LoadImageW(win.HINSTANCE(win.GetModuleHandleW(nil)), cast(win.wstring)win.MAKEINTRESOURCEW(t.icon), win.IMAGE_ICON, edge, edge, win.LR_DEFAULTCOLOR))
	if icon == nil do return
	old := t.data.hIcon
	t.data.hIcon = icon
	t.dpi = dpi
	if t.added do t.shell.notify(win.NIM_MODIFY, &t.data)
	win.DestroyIcon(old)
}

@(private = "file")
tray_add :: proc(t: ^Tray) {
	t.added = t.shell.notify(win.NIM_ADD, &t.data) || t.shell.notify(win.NIM_MODIFY, &t.data)
	if t.added {
		t.attempts = 0
		win.KillTimer(t.hwnd, RETRY_TIMER)
		t.shell.notify(win.NIM_SETVERSION, &t.data)
		return
	}
	t.attempts += 1
	if t.attempts <= TRAY_RETRIES {
		win.SetTimer(t.hwnd, RETRY_TIMER, TRAY_RETRY_MS, nil)
	} else {
		win.KillTimer(t.hwnd, RETRY_TIMER)
		t.on_event(t.user, .Lost)
	}
}

@(private = "file")
tray_select :: proc(t: ^Tray) {
	at := u32(GetMessageTime())
	again := t.selected_at != 0 && at - t.selected_at < GetDoubleClickTime()
	t.selected_at = at
	if !again do t.on_event(t.user, .Toggle)
}

@(private = "file")
tray_open_menu :: proc(t: ^Tray, at: [2]i32) {
	if t.choosing do return
	t.choosing = true
	state := t.state(t.user)
	entries := tray_entries(state)
	win.SetTimer(t.hwnd, FRAME_TIMER, TRAY_FRAME_MS, nil)
	chosen := t.shell.choose(t.hwnd, entries[:], at, state.dark)
	win.KillTimer(t.hwnd, FRAME_TIMER)
	t.choosing = false
	if chosen == .None {
		t.shell.notify(win.NIM_SETFOCUS, &t.data)
	} else {
		t.on_event(t.user, chosen)
	}
}

@(private = "file")
tray_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	if msg == win.WM_NCCREATE {
		create := (^win.CREATESTRUCTW)(rawptr(uintptr(lparam)))
		win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, win.LONG_PTR(uintptr(create.lpCreateParams)))
	}
	t := (^Tray)(rawptr(uintptr(win.GetWindowLongPtrW(hwnd, win.GWLP_USERDATA))))
	if t == nil || t.hwnd == nil do return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	context = t.ctx
	switch msg {
	case TRAY_CALLBACK:
		switch u32(win.LOWORD(u32(lparam))) {
		case win.NIN_SELECT, NIN_KEYSELECT:
			tray_select(t)
		case win.WM_CONTEXTMENU:
			tray_open_menu(t, {i32(i16(win.LOWORD(u32(wparam)))), i32(i16(win.HIWORD(u32(wparam))))})
		}
		return 0
	case win.WM_TIMER:
		if wparam == RETRY_TIMER do tray_add(t)
		if wparam == FRAME_TIMER do t.on_event(t.user, .Frame)
		if wparam == TELL_TIMER && !t.choosing {
			win.KillTimer(t.hwnd, TELL_TIMER)
			t.on_event(t.user, .Told)
		}
		return 0
	case win.WM_DPICHANGED, win.WM_DISPLAYCHANGE:
		tray_load_icon(t)
	case t.taskbar_created:
		t.added = false
		t.attempts = 0
		tray_add(t)
		return 0
	}
	return win.DefWindowProcW(hwnd, msg, wparam, lparam)
}
