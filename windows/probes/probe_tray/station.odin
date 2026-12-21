#+build windows
package probe_tray

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "../../src/server"
import "../../src/sys"
import "../../tools/verify"
import "../../tools/verify/launch"

foreign import station_user32 "system:User32.lib"
foreign import station_kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign station_user32 {
	CreateWindowStationW :: proc(name: win.LPCWSTR, flags: u32, access: u32, attributes: rawptr) -> win.HANDLE ---
	GetProcessWindowStation :: proc() -> win.HANDLE ---
	SetProcessWindowStation :: proc(station: win.HANDLE) -> win.BOOL ---
	CloseWindowStation :: proc(station: win.HANDLE) -> win.BOOL ---
	CreateDesktopW :: proc(name: win.LPCWSTR, device: win.LPCWSTR, mode: rawptr, flags: u32, access: u32, attributes: rawptr) -> win.HANDLE ---
	CloseDesktop :: proc(desktop: win.HANDLE) -> win.BOOL ---
}

@(default_calling_convention = "system")
foreign station_kernel32 {
	SetErrorMode :: proc(mode: win.UINT) -> win.UINT ---
	SetPriorityClass :: proc(process: win.HANDLE, class: u32) -> win.BOOL ---
}

NO_CRASH_DIALOGS :: 0x0001 | 0x0002 | 0x8000

STATION_VARIABLE :: "KURA_PROBE_STATION"

STATION_ACCESS :: 0x037F

INSIDE_TIMEOUT_MS :: 60_000

station_name :: proc(station: win.HANDLE) -> string {
	name: [256]u16
	needed: u32
	if !win.GetUserObjectInformationW(station, .UOI_NAME, &name[0], size_of(name), &needed) do return ""
	text, _ := win.wstring_to_utf8(cstring16(&name[0]), -1, context.temp_allocator)
	return text
}

in_private_station :: proc() -> bool {
	name := station_name(GetProcessWindowStation())
	return name != "" && name == os.get_env(STATION_VARIABLE, context.temp_allocator) && !strings.equal_fold(name, "WinSta0")
}

run_inside :: proc() -> (code: int, problem: string) {
	if !launch.station_turn() do return 0, "another probe kept the private window station for five minutes"
	original := GetProcessWindowStation()
	station := CreateWindowStationW(nil, 0, STATION_ACCESS, nil)
	if station == nil do return 0, "CreateWindowStationW failed"
	defer CloseWindowStation(station)
	name := station_name(station)
	if name == "" || strings.equal_fold(name, station_name(original)) do return 0, "the new window station has this one's name"
	if !SetProcessWindowStation(station) do return 0, "SetProcessWindowStation failed"
	desktop := CreateDesktopW(win.L("Default"), nil, nil, 0, STATION_ACCESS, nil)
	SetProcessWindowStation(original)
	if desktop == nil do return 0, "CreateDesktopW failed"
	defer CloseDesktop(desktop)

	exe, _ := os.get_executable_path(context.temp_allocator)
	inheritable := win.SECURITY_ATTRIBUTES {
		nLength        = size_of(win.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	report := fmt.tprintf("%s.inside.txt", exe)
	output := win.CreateFileW(win.utf8_to_wstring(report, context.temp_allocator), win.GENERIC_WRITE, win.FILE_SHARE_READ, &inheritable, win.CREATE_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
	os.set_env(STATION_VARIABLE, name)
	defer os.unset_env(STATION_VARIABLE)
	startup := win.STARTUPINFOW {
		cb         = size_of(win.STARTUPINFOW),
		lpDesktop  = cast(win.LPWSTR)win.utf8_to_wstring(fmt.tprintf(`%s\Default`, name), context.temp_allocator),
		dwFlags    = win.STARTF_USESTDHANDLES,
		hStdOutput = output,
		hStdError  = output,
	}
	info: win.PROCESS_INFORMATION
	started := win.CreateProcessW(nil, win.utf8_to_wstring(server.command_line(exe, {"--inside"}, context.temp_allocator), context.temp_allocator), nil, nil, true, win.CREATE_NO_WINDOW, nil, nil, &startup, &info)
	win.CloseHandle(output)
	if !started do return 0, "CreateProcessW failed"
	defer win.CloseHandle(info.hProcess)
	defer win.CloseHandle(info.hThread)
	finished := win.WaitForSingleObject(info.hProcess, INSIDE_TIMEOUT_MS) == win.WAIT_OBJECT_0
	if !finished {
		win.TerminateProcess(info.hProcess, 3)
		win.WaitForSingleObject(info.hProcess, 5000)
	}
	result: win.DWORD
	win.GetExitCodeProcess(info.hProcess, &result)
	text, _ := os.read_entire_file(report, context.temp_allocator)
	fmt.printfln("inside private window station %s:", name)
	fmt.print(string(text))
	os.remove(report)
	return int(result), finished ? "" : "the inside process ran out of time"
}

spawn_app :: proc(exe: string, arguments: []string, environment: []string, log: string) -> (child: sys.job_Process, problem: string) {
	inheritable := win.SECURITY_ATTRIBUTES {
		nLength        = size_of(win.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE
	stdin := win.CreateFileW(win.L("NUL"), win.GENERIC_READ, share, &inheritable, win.OPEN_EXISTING, 0, nil)
	output := win.CreateFileW(win.utf8_to_wstring(log, context.temp_allocator), win.GENERIC_WRITE, share, &inheritable, win.CREATE_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
	defer win.CloseHandle(stdin)
	defer win.CloseHandle(output)
	child, problem = verify.app_spawn({
		application = exe,
		command_line = server.command_line(exe, arguments, context.temp_allocator),
		stdin = stdin,
		stdout = output,
		stderr = output,
	}, environment)
	if problem == "" do SetPriorityClass(child.process, win.BELOW_NORMAL_PRIORITY_CLASS)
	return
}
