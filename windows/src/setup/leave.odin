#+build windows
package setup

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"

DELETE_ONCE_CLOSED :: `"%s\cmd.exe" /d /c for /l %%i in (1,1,3600) do @if exist %s (ping -n 2 127.0.0.1 >nul & %s %s)`

@(private)
own_path :: proc() -> string {
	buffer: [win.MAX_PATH_WIDE]u16
	length := win.GetModuleFileNameW(nil, &buffer[0], len(buffer))
	text, _ := win.utf16_to_utf8(buffer[:length], context.temp_allocator)
	return text
}

@(private)
leave_later :: proc(exe: string) -> bool {
	folder := exe[:max(strings.last_index_byte(exe, '\\'), 0)]
	temp, _ := os.temp_directory(context.temp_allocator)
	for place in ([2]string{temp, folder[:max(strings.last_index_byte(folder, '\\'), 0)]}) do if place != "" && leave_in(exe, place) do return true
	return false
}

@(private = "file")
leave_in :: proc(exe, place: string) -> bool {
	folder := strings.trim_right(place, `\/`)
	name := fmt.tprintf("kura-uninstall-%d.exe", win.GetCurrentProcessId())
	if !move(exe, join(folder, name)) do return false
	delete_once_closed(folder, name)
	return true
}

delete_once_closed :: proc(folder, name: string, delete_with := "del /f /q") {
	buffer: [win.MAX_PATH]u16
	length := win.GetSystemDirectoryW(&buffer[0], len(buffer))
	system, _ := win.utf16_to_utf8(buffer[:length], context.temp_allocator)
	startup := win.STARTUPINFOW {
		cb = size_of(win.STARTUPINFOW),
	}
	created: win.PROCESS_INFORMATION
	command := fmt.tprintf(DELETE_ONCE_CLOSED, system, name, delete_with, name)
	if !win.CreateProcessW(wide(join(system, "cmd.exe")), wide(command), nil, nil, false, win.CREATE_NO_WINDOW, nil, wide(folder), &startup, &created) do return
	win.CloseHandle(created.hThread)
	win.CloseHandle(created.hProcess)
}
