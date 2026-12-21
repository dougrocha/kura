#+build windows
package launch

import win "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign kernel32 {
	CreateMutexW :: proc(attributes: ^win.SECURITY_ATTRIBUTES, owned: win.BOOL, name: win.LPCWSTR) -> win.HANDLE ---
}

@(private = "file")
WAIT_ABANDONED :: win.DWORD(0x80)

STATION_TURN_MS :: 5 * 60 * 1000

station_turn :: proc() -> bool {
	turn := CreateMutexW(nil, false, win.L("Local\\kura-private-station"))
	if turn == nil do return false
	switch win.WaitForSingleObject(turn, STATION_TURN_MS) {
	case win.WAIT_OBJECT_0, WAIT_ABANDONED:
		return true
	}
	win.CloseHandle(turn)
	return false
}
