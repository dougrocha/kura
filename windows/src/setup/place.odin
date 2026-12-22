#+build windows
package setup

import "core:strings"
import win "core:sys/windows"
import "../shell"

NAME :: "Kura"

APP_EXE :: "kuraapp.exe"

SERVER_EXE :: "kura.exe"

SETUP_EXE :: "kura-windows-x86_64.exe"

UNINSTALL_EXE :: "uninstall.exe"

SHORTCUT :: NAME + ".lnk"

UNINSTALL_FLAG :: "--uninstall"

QUIET_FLAG :: "--quiet"

FOLDER_FLAG :: "--folder"

START_MENU_FLAG :: "--start-menu"

REGISTRY_FLAG :: "--registry"

REGISTRY_FENCE :: `Software\`

INSTALLED_APPS :: `Software\Microsoft\Windows\CurrentVersion\Uninstall\` + NAME

Place :: struct {
	folder:     string,
	start_menu: string,
	registry:   string,
}

join :: proc(parts: ..string) -> string {
	return strings.join(parts, `\`, context.temp_allocator)
}

place_default :: proc() -> (place: Place, ok: bool) {
	programs := known_folder(win.FOLDERID_UserProgramFiles) or_return
	start_menu := known_folder(win.FOLDERID_Programs) or_return
	return {folder = join(programs, NAME), start_menu = start_menu}, true
}

place_given :: proc(folder, start_menu, registry: string) -> (place: Place, ok: bool) {
	if folder == "" || start_menu == "" do return
	root := strings.trim_right(registry, `\`)
	if len(root) <= len(REGISTRY_FENCE) || !strings.equal_fold(root[:len(REGISTRY_FENCE)], REGISTRY_FENCE) do return
	if strings.equal_fold(root, `Software\Classes`) || strings.has_prefix(strings.to_lower(root, context.temp_allocator), `software\microsoft`) do return
	return {folder = plain_folder(folder), start_menu = plain_folder(start_menu), registry = root}, true
}

place_keys :: proc(place: Place) -> (startup: shell.Startup_Keys, installed_apps: string) {
	if place.registry == "" do return shell.STARTUP_KEYS, INSTALLED_APPS
	return shell.startup_keys_under(place.registry, context.temp_allocator), join(place.registry, "Uninstall", NAME)
}

uninstall_command :: proc(place: Place, quiet: bool) -> string {
	return command(join(place.folder, UNINSTALL_EXE), place, quiet ? UNINSTALL_FLAG + " " + QUIET_FLAG : UNINSTALL_FLAG)
}

command :: proc(exe: string, place: Place, flags: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	write_quoted(&b, exe)
	strings.write_byte(&b, ' ')
	strings.write_string(&b, flags)
	if place.registry != "" {
		for flag in ([3][2]string{{FOLDER_FLAG, place.folder}, {START_MENU_FLAG, place.start_menu}, {REGISTRY_FLAG, place.registry}}) {
			strings.write_byte(&b, ' ')
			strings.write_string(&b, flag[0])
			strings.write_byte(&b, ' ')
			write_quoted(&b, flag[1])
		}
	}
	return strings.to_string(b)
}

@(private)
write_quoted :: proc(b: ^strings.Builder, text: string) {
	strings.write_byte(b, '"')
	strings.write_string(b, text)
	strings.write_byte(b, '"')
}

@(private)
wide :: proc(text: string) -> win.wstring {
	return win.utf8_to_wstring(text, context.temp_allocator)
}

@(private = "file")
plain_folder :: proc(path: string) -> string {
	native, _ := strings.replace_all(path, "/", `\`, context.temp_allocator)
	full: [win.MAX_PATH_WIDE]u16
	length := win.GetFullPathNameW(wide(native), len(full), cstring16(&full[0]), nil)
	if length == 0 || int(length) >= len(full) do return strings.trim_right(native, `\`)
	text, _ := win.utf16_to_utf8(full[:length], context.temp_allocator)
	return strings.trim_right(text, `\`)
}

@(private = "file")
known_folder :: proc(id: win.GUID) -> (path: string, ok: bool) {
	id := id
	found: win.LPWSTR
	result := win.SHGetKnownFolderPath(&id, u32(win.KNOWN_FOLDER_FLAG.CREATE), nil, &found)
	defer win.CoTaskMemFree(rawptr(found))
	if win.FAILED(result) do return
	text, err := win.wstring_to_utf8(win.wstring(found), -1, context.temp_allocator)
	return text, err == nil
}
