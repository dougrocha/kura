#+build windows
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import win "core:sys/windows"
import "../../tools/verify/launch"

foreign import station_user32 "system:User32.lib"

@(default_calling_convention = "system")
foreign station_user32 {
	CreateWindowStationW :: proc(name: win.LPCWSTR, flags: u32, access: u32, attributes: rawptr) -> win.HANDLE ---
	GetProcessWindowStation :: proc() -> win.HANDLE ---
	SetProcessWindowStation :: proc(station: win.HANDLE) -> win.BOOL ---
	CloseWindowStation :: proc(station: win.HANDLE) -> win.BOOL ---
	CreateDesktopW :: proc(name: win.LPCWSTR, device: win.LPCWSTR, mode: rawptr, flags: u32, access: u32, attributes: rawptr) -> win.HANDLE ---
	CloseDesktop :: proc(desktop: win.HANDLE) -> win.BOOL ---
	SetKeyboardState :: proc(state: [^]u8) -> win.BOOL ---
	GetKeyboardState :: proc(state: [^]u8) -> win.BOOL ---
}

STATION_VARIABLE :: "KURA_PROBE_STATION"
STATION_ACCESS :: 0x037F
CREATE_NO_WINDOW :: 0x08000000

station_name :: proc(station: win.HANDLE = nil) -> string {
	name: [256]u16
	needed: u32
	if !win.GetUserObjectInformationW(station if station != nil else GetProcessWindowStation(), .UOI_NAME, &name[0], size_of(name), &needed) {
		return ""
	}
	length := 0
	for length < len(name) && name[length] != 0 {
		length += 1
	}
	text, _ := win.utf16_to_utf8(name[:length], context.temp_allocator)
	return text
}

in_private_station :: proc() -> bool {
	name := station_name()
	expected := os.get_env(STATION_VARIABLE, context.temp_allocator)
	return name != "" && expected != "" && name == expected && !strings.equal_fold(name, "WinSta0")
}

launch_private :: proc(mode: string, timeout_ms: u32) -> int {
	if !launch.station_turn() {
		fmt.eprintln("FAIL private window station: another probe kept it for five minutes")
		return 2
	}
	original := GetProcessWindowStation()
	station := CreateWindowStationW(nil, 0, STATION_ACCESS, nil)
	if station == nil {
		fmt.eprintfln("FAIL private window station: CreateWindowStationW failed with %d", win.GetLastError())
		return 2
	}
	defer CloseWindowStation(station)
	name := station_name(station)
	if name == "" || strings.equal_fold(name, station_name(original)) {
		fmt.eprintfln("FAIL private window station: got %q, the same as this process's", name)
		return 2
	}
	os.set_env(STATION_VARIABLE, name)
	if !SetProcessWindowStation(station) {
		fmt.eprintfln("FAIL private window station: SetProcessWindowStation failed with %d", win.GetLastError())
		return 2
	}
	desktop := CreateDesktopW(win.L("Default"), nil, nil, 0, STATION_ACCESS, nil)
	desktop_error := win.GetLastError()
	SetProcessWindowStation(original)
	if desktop == nil {
		fmt.eprintfln("FAIL private desktop: CreateDesktopW failed with %d", desktop_error)
		return 2
	}
	defer CloseDesktop(desktop)
	exe, _ := os.get_executable_path(context.temp_allocator)
	temp, _ := os.temp_directory(context.temp_allocator)
	report := fmt.tprintf(`%s\%s-%s-%d.txt`, strings.trim_right(temp, `\`), "kura-probe", strings.trim_left(mode, "-"), os.get_pid())
	os.remove(report)
	command := fmt.tprintf(`"%s" %s "%s"`, exe, mode, report)
	startup := win.STARTUPINFOW {
		cb        = size_of(win.STARTUPINFOW),
		lpDesktop = cast(win.LPWSTR)win.utf8_to_wstring(fmt.tprintf(`%s\Default`, name)),
	}
	info: win.PROCESS_INFORMATION
	if !win.CreateProcessW(nil, win.utf8_to_wstring(command), nil, nil, false, CREATE_NO_WINDOW, nil, nil, &startup, &info) {
		fmt.eprintfln("FAIL launch: CreateProcessW failed with %d", win.GetLastError())
		return 2
	}
	defer win.CloseHandle(info.hProcess)
	defer win.CloseHandle(info.hThread)
	fmt.printfln("running %s inside private window station %s (pid %d)", mode, name, info.dwProcessId)
	if win.WaitForSingleObject(info.hProcess, timeout_ms) != win.WAIT_OBJECT_0 {
		win.TerminateProcess(info.hProcess, 3)
		win.WaitForSingleObject(info.hProcess, 5000)
		fmt.eprintfln("FAIL timeout: the inside process ran past %d ms and was ended", timeout_ms)
	}
	code: u32
	win.GetExitCodeProcess(info.hProcess, &code)
	if text, err := os.read_entire_file(report, context.temp_allocator); err == nil {
		fmt.print(string(text))
		os.remove(report)
	} else {
		fmt.eprintfln("FAIL report: the inside process wrote no report (exit %d)", code)
		return 2
	}
	return int(code)
}

Report :: struct {
	file:     ^os.File,
	passed:   int,
	failed:   int,
}

report: Report

report_open :: proc(path: string) -> bool {
	file, err := os.create(path)
	if err != nil {
		return false
	}
	report.file = file
	return true
}

report_line :: proc(line: string) {
	os.write_string(report.file, line)
	os.write_string(report.file, "\n")
	os.flush(report.file)
}

check :: proc(ok: bool, name: string, args: ..any) {
	detail := fmt.tprint(..args, sep = "") if len(args) > 0 else ""
	if ok {
		report.passed += 1
	} else {
		report.failed += 1
	}
	report_line(fmt.tprintf("%s %s%s%s", "PASS" if ok else "FAIL", name, ": " if detail != "" else "", detail))
}

note :: proc(args: ..any) {
	report_line(fmt.tprint(..args, sep = ""))
}

report_close :: proc(title: string) -> int {
	report_line(fmt.tprintf("%s: %d passed, %d failed", title, report.passed, report.failed))
	os.close(report.file)
	return 0 if report.failed == 0 else 1
}

pump :: proc() {
	msg: win.MSG
	for win.PeekMessageW(&msg, nil, 0, 0, win.PM_REMOVE) {
		win.TranslateMessage(&msg)
		win.DispatchMessageW(&msg)
	}
}

pump_until :: proc(done: proc(user: rawptr) -> bool, user: rawptr, timeout_ms: u32) -> bool {
	start := time.tick_now()
	for {
		pump()
		if done(user) {
			return true
		}
		if time.duration_milliseconds(time.tick_since(start)) > f64(timeout_ms) {
			return false
		}
		win.MsgWaitForMultipleObjects(0, nil, false, 10, win.QS_ALLINPUT)
	}
}

run_child_pumping :: proc(arguments: string, timeout_ms: u32) -> (code: u32, ok: bool) {
	exe, _ := os.get_executable_path(context.temp_allocator)
	command := fmt.tprintf(`"%s" %s`, exe, arguments)
	startup := win.STARTUPINFOW {
		cb = size_of(win.STARTUPINFOW),
	}
	info: win.PROCESS_INFORMATION
	if !win.CreateProcessW(nil, win.utf8_to_wstring(command), nil, nil, false, CREATE_NO_WINDOW, nil, nil, &startup, &info) {
		return 0, false
	}
	defer win.CloseHandle(info.hProcess)
	defer win.CloseHandle(info.hThread)
	start := time.tick_now()
	handle := info.hProcess
	for {
		wait := win.MsgWaitForMultipleObjects(1, &handle, false, 50, win.QS_ALLINPUT)
		if wait == win.WAIT_OBJECT_0 {
			break
		}
		pump()
		if time.duration_milliseconds(time.tick_since(start)) > f64(timeout_ms) {
			win.TerminateProcess(handle, 3)
			return 3, false
		}
	}
	win.GetExitCodeProcess(handle, &code)
	return code, true
}

start_child :: proc(arguments: string) -> (win.PROCESS_INFORMATION, bool) {
	exe, _ := os.get_executable_path(context.temp_allocator)
	command := fmt.tprintf(`"%s" %s`, exe, arguments)
	startup := win.STARTUPINFOW {
		cb = size_of(win.STARTUPINFOW),
	}
	info: win.PROCESS_INFORMATION
	ok := bool(win.CreateProcessW(nil, win.utf8_to_wstring(command), nil, nil, false, CREATE_NO_WINDOW, nil, nil, &startup, &info))
	return info, ok
}

create_quiet_window :: proc(class_name: string, procedure: win.WNDPROC) -> win.HWND {
	instance := win.HINSTANCE(win.GetModuleHandleW(nil))
	wide := win.utf8_to_wstring(class_name, context.allocator)
	class := win.WNDCLASSEXW {
		cbSize        = size_of(win.WNDCLASSEXW),
		lpfnWndProc   = procedure,
		hInstance     = instance,
		lpszClassName = wide,
	}
	win.RegisterClassExW(&class)
	window := win.CreateWindowExW(win.WS_EX_NOACTIVATE | win.WS_EX_TOOLWINDOW, wide, wide, win.WS_POPUP, -32000, -32000, 400, 300, nil, nil, instance, nil)
	if window != nil {
		win.ShowWindow(window, win.SW_SHOWNOACTIVATE)
	}
	return window
}

key_lines :: proc(text: string) -> map[string]string {
	out := make(map[string]string, context.temp_allocator)
	for line in strings.split_lines(text, context.temp_allocator) {
		if eq := strings.index_byte(line, '='); eq > 0 {
			out[line[:eq]] = line[eq + 1:]
		}
	}
	return out
}
