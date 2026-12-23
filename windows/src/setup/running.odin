#+build windows
package setup

import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:time"
import "../shell"

CLOSE_PATIENCE_MS :: 10_000

INSTALL_PATIENCE_MS :: 120_000

@(private = "file")
STOP_CHECK_MS :: 100

@(private = "file")
SMTO_ABORTIFHUNG :: 2

@(private = "file")
ENDSESSION_CLOSEAPP :: 1

foreign import running_kernel32 "system:Kernel32.lib"
foreign import running_user32 "system:User32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign running_kernel32 {
	QueryFullProcessImageNameW :: proc(process: win.HANDLE, flags: u32, name: [^]u16, size: ^u32) -> win.BOOL ---
}

@(private = "file")
@(default_calling_convention = "system")
foreign running_user32 {
	SendMessageTimeoutW :: proc(hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM, flags, timeout: win.UINT, result: ^uintptr) -> win.LRESULT ---
}

@(private)
Running :: struct {
	pid:     u32,
	process: win.HANDLE,
}

@(private)
running_in :: proc(folder: string) -> []Running {
	found := make([dynamic]Running, context.temp_allocator)
	snapshot := win.CreateToolhelp32Snapshot(win.TH32CS_SNAPPROCESS, 0)
	if snapshot == win.INVALID_HANDLE_VALUE do return nil
	defer win.CloseHandle(snapshot)
	entry := win.PROCESSENTRY32W {
		dwSize = size_of(win.PROCESSENTRY32W),
	}
	for more := win.Process32FirstW(snapshot, &entry); more; more = win.Process32NextW(snapshot, &entry) {
		if entry.th32ProcessID == win.GetCurrentProcessId() do continue
		process := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION | win.SYNCHRONIZE | win.PROCESS_TERMINATE, false, entry.th32ProcessID)
		if process == nil do continue
		if is_kura(path_of_process(process), folder) {
			append(&found, Running{entry.th32ProcessID, process})
		} else {
			win.CloseHandle(process)
		}
	}
	return found[:]
}

@(private)
running_forget :: proc(all: []Running) {
	for r in all do win.CloseHandle(r.process)
}

@(private)
running_stop :: proc(all: []Running) {
	for r in all do ask_to_close(r.pid)
	for r in all {
		if win.WaitForSingleObject(r.process, CLOSE_PATIENCE_MS) == win.WAIT_OBJECT_0 do continue
		win.TerminateProcess(r.process, 1)
		win.WaitForSingleObject(r.process, CLOSE_PATIENCE_MS)
	}
}

run_quietly :: proc(exe: string, place: Place, stop: ^bool) -> bool {
	startup := win.STARTUPINFOW {
		cb = size_of(win.STARTUPINFOW),
	}
	created: win.PROCESS_INFORMATION
	if !win.CreateProcessW(wide(exe), wide(command(exe, place, QUIET_FLAG)), nil, nil, false, win.CREATE_NO_WINDOW, nil, nil, &startup, &created) do return false
	defer win.CloseHandle(created.hProcess)
	win.CloseHandle(created.hThread)
	code: win.DWORD
	started := time.tick_now()
	waited := win.WaitForSingleObject(created.hProcess, STOP_CHECK_MS)
	for waited == win.WAIT_TIMEOUT && !sync.atomic_load(stop) && time.tick_since(started) < INSTALL_PATIENCE_MS * time.Millisecond {
		waited = win.WaitForSingleObject(created.hProcess, STOP_CHECK_MS)
	}
	return waited == win.WAIT_OBJECT_0 && bool(win.GetExitCodeProcess(created.hProcess, &code)) && code == 0
}

@(private = "file")
path_of_process :: proc(process: win.HANDLE) -> string {
	path: [win.MAX_PATH_WIDE]u16
	length := u32(len(path))
	if !QueryFullProcessImageNameW(process, 0, &path[0], &length) do return ""
	text, _ := win.utf16_to_utf8(path[:length], context.temp_allocator)
	return text
}

is_kura :: proc(path, folder: string) -> bool {
	for file in FILES {
		ours := join(folder, file)
		if strings.equal_fold(path, ours) do return true
		for i in 1 ..= shell.DISPLACED_MAX do if strings.equal_fold(path, shell.updater_displaced(ours, i)) do return true
	}
	return false
}

@(private = "file")
ask_to_close :: proc(pid: u32) {
	win.EnumWindows(proc "system" (hwnd: win.HWND, data: win.LPARAM) -> win.BOOL {
		owner: win.DWORD
		win.GetWindowThreadProcessId(hwnd, &owner)
		result: uintptr
		if owner == u32(data) do SendMessageTimeoutW(hwnd, win.WM_ENDSESSION, 1, ENDSESSION_CLOSEAPP, SMTO_ABORTIFHUNG, CLOSE_PATIENCE_MS, &result)
		return true
	}, win.LPARAM(pid))
}
