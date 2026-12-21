#+build windows
package shell

import win "core:sys/windows"

PASTE_PATIENCE :: 0.5

PASTE_RETRY_MS :: 10

@(private = "file")
KEY_UP :: 0x0002

Held_Keys :: enum u8 {
	None,
	Enter,
	Modifiers,
}

Front_Shell :: struct {
	window:      proc() -> win.HWND,
	pointer:     proc() -> [2]i32,
	focus:       proc(window: win.HWND) -> bool,
	is_elevated: proc(window: win.HWND) -> bool,
	held:        proc() -> Held_Keys,
	press_paste: proc(window: win.HWND) -> bool,
}

Paste :: struct {
	target: win.HWND,
	until:  f64,
}

Paste_Step :: enum u8 {
	Waiting,
	Pressed,
	Failed,
}

FRONT_SHELL :: Front_Shell {
	window      = front_window,
	pointer     = front_pointer,
	focus       = front_focus,
	is_elevated = front_is_elevated,
	held        = front_held,
	press_paste = front_press_paste,
}

paste_begin :: proc(target: win.HWND, now: f64) -> Paste {
	return {target = target, until = now + PASTE_PATIENCE}
}

paste_step :: proc(p: Paste, front: Front_Shell, now: f64) -> Paste_Step {
	late := now >= p.until
	if front.window() == p.target {
		held := front.held()
		if held == .None || held == .Enter && late do return front.press_paste(p.target) ? .Pressed : .Failed
	}
	return late ? .Failed : .Waiting
}

paste_keys :: proc() -> [4]win.INPUT {
	key :: proc(vk: u16, up: bool) -> win.INPUT {
		input := win.INPUT {
			type = .KEYBOARD,
		}
		input.ki = {
			wVk     = vk,
			wScan   = u16(win.MapVirtualKeyW(u32(vk), win.MAPVK_VK_TO_VSC)),
			dwFlags = up ? KEY_UP : 0,
		}
		return input
	}
	return {key(win.VK_CONTROL, false), key(win.VK_V, false), key(win.VK_V, true), key(win.VK_CONTROL, true)}
}

window_is_ours :: proc(window: win.HWND) -> bool {
	process: win.DWORD
	win.GetWindowThreadProcessId(window, &process)
	return process == win.GetCurrentProcessId()
}

process_is_elevated :: proc(process: u32) -> bool {
	handle := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, process)
	if handle == nil do return win.GetLastError() == u32(win.System_Error.ACCESS_DENIED)
	defer win.CloseHandle(handle)
	token: win.HANDLE
	if !win.OpenProcessToken(handle, win.TOKEN_QUERY, &token) do return win.GetLastError() == u32(win.System_Error.ACCESS_DENIED)
	defer win.CloseHandle(token)
	elevated, written: win.DWORD
	return bool(win.GetTokenInformation(token, .TokenElevation, &elevated, size_of(elevated), &written)) && elevated != 0
}

@(private = "file")
front_window :: proc() -> win.HWND {
	return win.GetForegroundWindow()
}

@(private = "file")
front_pointer :: proc() -> [2]i32 {
	at: win.POINT
	win.GetCursorPos(&at)
	return {at.x, at.y}
}

@(private = "file")
front_focus :: proc(window: win.HWND) -> bool {
	return bool(win.SetForegroundWindow(window))
}

@(private = "file")
front_is_elevated :: proc(window: win.HWND) -> bool {
	process: win.DWORD
	win.GetWindowThreadProcessId(window, &process)
	return process != 0 && process_is_elevated(process) && !process_is_elevated(win.GetCurrentProcessId())
}

@(private = "file")
front_held :: proc() -> Held_Keys {
	is_down :: proc(vk: i32) -> bool {
		return u16(win.GetAsyncKeyState(vk)) & 0x8000 != 0
	}
	for vk in ([?]i32{win.VK_MENU, win.VK_SHIFT, win.VK_LWIN, win.VK_RWIN}) do if is_down(vk) do return .Modifiers
	return is_down(win.VK_RETURN) ? .Enter : .None
}

@(private = "file")
front_press_paste :: proc(window: win.HWND) -> bool {
	keys := paste_keys()
	return win.SendInput(len(keys), raw_data(keys[:]), size_of(win.INPUT)) == len(keys)
}
