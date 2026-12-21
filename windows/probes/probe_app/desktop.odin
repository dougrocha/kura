package probe_app

import "base:intrinsics"
import "core:fmt"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "core:time"
import stbi "vendor:stb/image"
import "../../src/ocr"
import "../../tools/verify"

foreign import kernel32 "system:Kernel32.lib"
foreign import user32 "system:User32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetErrorMode :: proc(mode: win.UINT) -> win.UINT ---
	SetPriorityClass :: proc(process: win.HANDLE, class: u32) -> win.BOOL ---
	QueryThreadCycleTime :: proc(thread: win.HANDLE, cycles: ^u64) -> win.BOOL ---
	QueryProcessCycleTime :: proc(process: win.HANDLE, cycles: ^u64) -> win.BOOL ---
}

@(default_calling_convention = "system")
foreign user32 {
	PrintWindow :: proc(hwnd: win.HWND, hdc: win.HDC, flags: win.UINT) -> win.BOOL ---
	SendMessageTimeoutW :: proc(hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, flags, timeout: win.UINT, result: ^uintptr) -> win.LRESULT ---
}

NO_CRASH_DIALOGS :: 0x0001 | 0x0002 | 0x8000

PW_RENDERFULLCONTENT :: 2

THREAD_QUERY_LIMITED_INFORMATION :: 0x0800

SMTO_ABORTIFHUNG :: 2

WINDOW_CLASS :: "veil_platform_window"

Shot :: struct {
	width:  int,
	height: int,
	bgra:   []u8,
}

@(private = "file")
Search :: struct {
	pid:   u32,
	found: win.HWND,
}

window_of :: proc(pid: u32) -> win.HWND {
	search := Search {
		pid = pid,
	}
	win.EnumWindows(proc "system" (hwnd: win.HWND, data: win.LPARAM) -> win.BOOL {
		search := (^Search)(rawptr(uintptr(data)))
		owner: win.DWORD
		win.GetWindowThreadProcessId(hwnd, &owner)
		if owner != search.pid || !win.IsWindowVisible(hwnd) do return true
		class: [64]u16
		length := win.GetClassNameW(hwnd, &class[0], len(class))
		expected := win.L(WINDOW_CLASS)
		for i in 0 ..< int(length) {
			if class[i] != ([^]u16)(expected)[i] do return true
		}
		if int(length) != len(WINDOW_CLASS) do return true
		search.found = hwnd
		return false
	}, win.LPARAM(uintptr(&search)))
	return search.found
}

window_rect :: proc(hwnd: win.HWND) -> [4]i32 {
	r: win.RECT
	win.GetWindowRect(hwnd, &r)
	return {r.left, r.top, r.right - r.left, r.bottom - r.top}
}

is_off_screen :: proc(hwnd: win.HWND) -> bool {
	return window_rect(hwnd).x >= win.GetSystemMetrics(win.SM_XVIRTUALSCREEN) + win.GetSystemMetrics(win.SM_CXVIRTUALSCREEN)
}

print_window :: proc(hwnd: win.HWND, allocator := context.allocator) -> (shot: Shot, ok: bool) {
	r := window_rect(hwnd)
	width, height := r.z, r.w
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
	if bitmap == nil do return
	defer win.DeleteObject(win.HGDIOBJ(bitmap))
	old := win.SelectObject(dc, win.HGDIOBJ(bitmap))
	printed := PrintWindow(hwnd, dc, PW_RENDERFULLCONTENT)
	win.SelectObject(dc, old)
	if !printed do return
	pixels := slice.clone(([^]u8)(bits)[:int(width) * int(height) * 4], allocator)
	for i := 3; i < len(pixels); i += 4 do pixels[i] = 0xFF
	return {int(width), int(height), pixels}, true
}

save_png :: proc(shot: Shot, path: string) -> bool {
	rgba := slice.clone(shot.bgra, context.temp_allocator)
	for i := 0; i + 3 < len(rgba); i += 4 do rgba[i], rgba[i + 2] = rgba[i + 2], rgba[i]
	return stbi.write_png(fmt.ctprintf("%s", path), i32(shot.width), i32(shot.height), 4, raw_data(rgba), 0) != 0
}

words_in :: proc(shot: Shot) -> string {
	large := doubled(shot)
	text, _ := ocr.read({{width = large.width, height = large.height, pixels = large.bgra}}, context.temp_allocator)
	flat, _ := strings.replace_all(text, "\n", " | ", context.temp_allocator)
	return flat
}

@(private = "file")
doubled :: proc(shot: Shot) -> Shot {
	large := Shot{shot.width * 2, shot.height * 2, make([]u8, len(shot.bgra) * 4, context.temp_allocator)}
	from := slice.reinterpret([]u32, shot.bgra)
	to := slice.reinterpret([]u32, large.bgra)
	for &pixel, i in to do pixel = from[i / large.width / 2 * shot.width + i % large.width / 2]
	return large
}

cycles_per_ms :: proc() -> f64 {
	start := time.tick_now()
	first := intrinsics.read_cycle_counter()
	time.sleep(100 * time.Millisecond)
	cycles := intrinsics.read_cycle_counter() - first
	return f64(cycles) / time.duration_milliseconds(time.tick_since(start))
}

children_of :: proc(parent: u32) -> []u32 {
	found := make([dynamic]u32, context.temp_allocator)
	snapshot := win.CreateToolhelp32Snapshot(win.TH32CS_SNAPPROCESS, 0)
	if snapshot == win.INVALID_HANDLE_VALUE do return nil
	defer win.CloseHandle(snapshot)
	entry := win.PROCESSENTRY32W {
		dwSize = size_of(win.PROCESSENTRY32W),
	}
	for more := win.Process32FirstW(snapshot, &entry); more; more = win.Process32NextW(snapshot, &entry) {
		if entry.th32ParentProcessID == parent && verify.process_alive(entry.th32ProcessID) do append(&found, entry.th32ProcessID)
	}
	return found[:]
}
