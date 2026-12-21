#+build windows
package shell

import "base:runtime"
import win "core:sys/windows"

HOTKEY_CLASS :: "KuraHotkey"
HOTKEY_ID :: 1

Hotkey_Modifier :: enum u32 {
	Alt,
	Ctrl,
	Shift,
	Win,
}

Hotkey_Modifiers :: bit_set[Hotkey_Modifier;u32]

Hotkey_Keys :: struct {
	vk:        u16,
	modifiers: Hotkey_Modifiers,
}

Hotkey_Shell :: struct {
	register:   proc(user: rawptr, hwnd: win.HWND, keys: Hotkey_Keys) -> win.System_Error,
	unregister: proc(user: rawptr, hwnd: win.HWND),
}

HOTKEY_SHELL :: Hotkey_Shell {
	register   = hotkey_register,
	unregister = hotkey_unregister,
}

Hotkey_Desc :: struct {
	shell:    Hotkey_Shell,
	user:     rawptr,
	on_press: proc(user: rawptr),
}

Hotkey :: struct {
	using desc: Hotkey_Desc,
	hwnd:       win.HWND,
	keys:       Maybe(Hotkey_Keys),
	ctx:        runtime.Context,
}

@(private = "file")
NO_REPEAT :: 0x4000

hotkey_open :: proc(h: ^Hotkey, desc: Hotkey_Desc) -> bool {
	if h.hwnd != nil do return true
	h^ = {
		desc = desc,
		ctx  = context,
	}
	instance := win.HINSTANCE(win.GetModuleHandleW(nil))
	class := win.WNDCLASSEXW {
		cbSize        = size_of(win.WNDCLASSEXW),
		lpfnWndProc   = hotkey_proc,
		hInstance     = instance,
		lpszClassName = win.L(HOTKEY_CLASS),
	}
	win.RegisterClassExW(&class)
	h.hwnd = win.CreateWindowExW(0, win.L(HOTKEY_CLASS), nil, 0, 0, 0, 0, 0, win.HWND_MESSAGE, nil, instance, h)
	return h.hwnd != nil
}

hotkey_set :: proc(h: ^Hotkey, keys: Maybe(Hotkey_Keys)) -> win.System_Error {
	if h.keys != nil && h.keys == keys do return .SUCCESS
	if h.keys != nil {
		h.shell.unregister(h.user, h.hwnd)
		h.keys = nil
	}
	wanted, some := keys.?
	if !some do return .SUCCESS
	error := h.shell.register(h.user, h.hwnd, wanted)
	if error == .SUCCESS do h.keys = wanted
	return error
}

hotkey_close :: proc(h: ^Hotkey) {
	hotkey_set(h, nil)
	win.SetWindowLongPtrW(h.hwnd, win.GWLP_USERDATA, 0)
	win.DestroyWindow(h.hwnd)
	h^ = {}
}

hotkey_register :: proc(user: rawptr, hwnd: win.HWND, keys: Hotkey_Keys) -> win.System_Error {
	if win.RegisterHotKey(hwnd, HOTKEY_ID, transmute(u32)keys.modifiers | NO_REPEAT, win.UINT(keys.vk)) do return .SUCCESS
	return win.System_Error(win.GetLastError())
}

hotkey_unregister :: proc(user: rawptr, hwnd: win.HWND) {
	win.UnregisterHotKey(hwnd, HOTKEY_ID)
}

@(private = "file")
hotkey_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	switch msg {
	case win.WM_NCCREATE:
		create := (^win.CREATESTRUCTW)(rawptr(uintptr(lparam)))
		win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, win.LONG_PTR(uintptr(create.lpCreateParams)))
	case win.WM_HOTKEY:
		h := (^Hotkey)(rawptr(uintptr(win.GetWindowLongPtrW(hwnd, win.GWLP_USERDATA))))
		if h.keys == nil || wparam != HOTKEY_ID do return 0
		context = h.ctx
		h.on_press(h.user)
		return 0
	}
	return win.DefWindowProcW(hwnd, msg, wparam, lparam)
}
