#+build windows
package shell

import win "core:sys/windows"

STANDARD_DPI :: 96

Panel_Room :: struct {
	work: [4]i32,
	dpi:  u32,
}

panel_room :: proc(at: [2]i32) -> (room: Panel_Room) {
	monitor := win.MonitorFromPoint({at.x, at.y}, .MONITOR_DEFAULTTONEAREST)
	info := win.MONITORINFO {
		cbSize = size_of(win.MONITORINFO),
	}
	win.GetMonitorInfoW(monitor, &info)
	r := info.rcWork
	room.work = {r.left, r.top, r.right - r.left, r.bottom - r.top}
	x, y: u32
	win.GetDpiForMonitor(monitor, .MDT_EFFECTIVE_DPI, &x, &y)
	room.dpi = x == 0 ? STANDARD_DPI : x
	return
}

panel_bounds :: proc(room: Panel_Room, size: [2]i32, tallest: i32) -> [4]i32 {
	work := room.work
	width, height := min(size.x, work.z), min(size.y, work.w)
	return {work.x + (work.z - width) / 2, work.y + (work.w - min(tallest, work.w)) / 2, width, height}
}

panel_bounds_at :: proc(room: Panel_Room, size, at: [2]i32) -> [4]i32 {
	low := room.work.xy
	fitted := [2]i32{min(size.x, room.work.z), min(size.y, room.work.w)}
	high := low + room.work.zw - fitted
	return {clamp(at.x, low.x, high.x), clamp(at.y, low.y, high.y), fitted.x, fitted.y}
}

panel_move :: proc(window: win.HWND, bounds: [4]i32) {
	for _ in 0 ..< 2 {
		if window_bounds(window) == bounds do return
		win.SetWindowPos(window, nil, bounds.x, bounds.y, bounds.z, bounds.w, win.SWP_NOZORDER | win.SWP_NOACTIVATE | win.SWP_NOOWNERZORDER)
	}
}

window_bounds :: proc(window: win.HWND) -> [4]i32 {
	r: win.RECT
	win.GetWindowRect(window, &r)
	return {r.left, r.top, r.right - r.left, r.bottom - r.top}
}
