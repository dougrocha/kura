#+build windows
package shell

import "core:os"
import "core:strings"
import win "core:sys/windows"

STARTUP_NAME :: "Kura"
STARTUP_ARGUMENT :: "--tray"

LINK_ARGUMENT :: "--link"

Startup_Keys :: struct {
	run:      string,
	approved: string,
	scheme:   string,
}

STARTUP_KEYS :: Startup_Keys {
	run      = `Software\Microsoft\Windows\CurrentVersion\Run`,
	approved = `Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run`,
	scheme   = `Software\Classes\kura`,
}

foreign import startup_advapi32 "system:Advapi32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign startup_advapi32 {
	RegDeleteKeyValueW :: proc(key: win.HKEY, subkey: win.LPCWSTR, name: win.LPCWSTR) -> win.LSTATUS ---
	RegDeleteTreeW :: proc(key: win.HKEY, subkey: win.LPCWSTR) -> win.LSTATUS ---
}

startup_keys_under :: proc(root: string, allocator := context.allocator) -> Startup_Keys {
	return {
		run = strings.concatenate({root, `\Run`}, allocator),
		approved = strings.concatenate({root, `\StartupApproved\Run`}, allocator),
		scheme = strings.concatenate({root, `\Classes\kura`}, allocator),
	}
}

autostart_command :: proc(exe: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({`"`, exe, `" `, STARTUP_ARGUMENT}, allocator)
}

autostart_set :: proc(keys: Startup_Keys, exe: string, enabled: bool) -> bool {
	done := enabled ? registry_write(keys.run, STARTUP_NAME, autostart_command(exe)) : registry_forget(keys.run, STARTUP_NAME)
	return done && registry_forget(keys.approved, STARTUP_NAME)
}

autostart_works :: proc(keys: Startup_Keys) -> bool {
	_, written := registry_read(keys.run, STARTUP_NAME)
	return written && !autostart_blocked(keys)
}

autostart_blocked :: proc(keys: Startup_Keys) -> bool {
	state: [12]u8
	size := u32(size_of(state))
	found := win.RegGetValueW(win.HKEY_CURRENT_USER, wide(keys.approved), wide(STARTUP_NAME), win.RRF_RT_REG_BINARY, nil, &state, &size) == 0
	return found && state[0] & 1 == 1
}

link_command :: proc(exe: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({`"`, exe, `" `, LINK_ARGUMENT, ` "%1"`}, allocator)
}

link_scheme_register :: proc(keys: Startup_Keys, exe: string) -> bool {
	icon := strings.concatenate({`"`, exe, `",0`}, context.temp_allocator)
	open := strings.concatenate({keys.scheme, `\shell\open\command`}, context.temp_allocator)
	registry_write(keys.scheme, "", "URL:Kura") or_return
	registry_write(keys.scheme, "URL Protocol", "") or_return
	registry_write(strings.concatenate({keys.scheme, `\DefaultIcon`}, context.temp_allocator), "", icon) or_return
	return registry_write(open, "", link_command(exe))
}

link_scheme_remove :: proc(keys: Startup_Keys) -> bool {
	return registry_remove(keys.scheme)
}

startup_exe :: proc(allocator := context.temp_allocator) -> (exe: string, ok: bool) {
	path, err := os.get_executable_path(allocator)
	if err != nil do return "", false
	native, _ := strings.replace_all(path, "/", "\\", allocator)
	return native, true
}

registry_read :: proc(key, name: string, allocator := context.temp_allocator) -> (value: string, found: bool) {
	size: u32
	if win.RegGetValueW(win.HKEY_CURRENT_USER, wide(key), wide(name), win.RRF_RT_REG_SZ, nil, nil, &size) != 0 do return
	buffer := make([]u16, size / 2 + 1, context.temp_allocator)
	size = u32(len(buffer) * 2)
	if win.RegGetValueW(win.HKEY_CURRENT_USER, wide(key), wide(name), win.RRF_RT_REG_SZ, nil, raw_data(buffer), &size) != 0 do return
	text, err := win.wstring_to_utf8(cstring16(raw_data(buffer)), -1, allocator)
	return text, err == nil
}

registry_write :: proc(key, name, value: string) -> bool {
	if current, found := registry_read(key, name); found && current == value do return true
	text := win.utf8_to_utf16(value, context.temp_allocator)
	data := make([]u16, len(text) + 1, context.temp_allocator)
	copy(data, text)
	return win.RegSetKeyValueW(win.HKEY_CURRENT_USER, wide(key), wide(name), win.REG_SZ, raw_data(data), u32(len(data) * 2)) == 0
}

registry_may_remove :: proc(key: string) -> bool {
	parts := strings.split(key, `\`, context.temp_allocator)
	if len(parts) < 3 || !strings.equal_fold(parts[0], "Software") do return false
	for part in parts do if strings.trim_space(part) == "" do return false
	return true
}

registry_remove :: proc(key: string) -> bool {
	if !registry_may_remove(key) do return false
	status := RegDeleteTreeW(win.HKEY_CURRENT_USER, wide(key))
	return status == 0 || status == win.LSTATUS(win.ERROR_FILE_NOT_FOUND)
}

@(private = "file")
registry_forget :: proc(key, name: string) -> bool {
	status := RegDeleteKeyValueW(win.HKEY_CURRENT_USER, wide(key), wide(name))
	return status == 0 || status == win.LSTATUS(win.ERROR_FILE_NOT_FOUND)
}

@(private = "file")
wide :: proc(text: string) -> win.wstring {
	return win.utf8_to_wstring(text, context.temp_allocator)
}
