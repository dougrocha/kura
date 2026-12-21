#+build windows
package setup

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:time"
import "../shell"
import "../sys"

INCOMPLETE :: "This copy of Kura Setup isn't complete. Download it again."

Installed :: struct {
	was_open: bool,
}

install :: proc(payload: Payload, place: Place, version: string) -> (done: Installed, problem: string) {
	for data in payload do if len(data) == 0 do return done, INCOMPLETE
	if os.make_directory_all(place.folder) != nil && !os.is_dir(place.folder) do return done, fmt.tprintf("Couldn't make the folder %s.", place.folder)
	running := running_in(place.folder)
	defer running_forget(running)
	done.was_open = len(running) > 0
	if problem = files_put(payload, place.folder); problem != "" do return
	os.make_directory_all(place.start_menu)
	app := join(place.folder, APP_EXE)
	if !sys.shortcut_write(join(place.start_menu, SHORTCUT), app, NAME) do return done, "Kura is in place, but Windows refused its Start menu shortcut."
	if !list_in_installed_apps(place, version) do return done, "Kura is in place, but Windows refused its entry in Installed apps."
	return
}

@(private = "file")
list_in_installed_apps :: proc(place: Place, version: string) -> bool {
	_, key := place_keys(place)
	size: i64
	for file in FILES {
		info, err := os.stat(join(place.folder, file), context.temp_allocator)
		if err == nil do size += info.size
	}
	year, month, day := time.date(time.now())
	texts := [?][2]string {
		{"DisplayName", NAME},
		{"DisplayVersion", version},
		{"DisplayIcon", fmt.tprintf(`"%s",0`, join(place.folder, APP_EXE))},
		{"Publisher", NAME},
		{"InstallLocation", place.folder},
		{"InstallDate", fmt.tprintf("%04d%02d%02d", year, int(month), day)},
		{"UninstallString", uninstall_command(place, false)},
		{"QuietUninstallString", uninstall_command(place, true)},
	}
	for text in texts do shell.registry_write(key, text[0], text[1]) or_return
	number(key, "EstimatedSize", u32(size / 1024)) or_return
	number(key, "NoModify", 1) or_return
	return number(key, "NoRepair", 1)
}

@(private = "file")
number :: proc(key, name: string, value: u32) -> bool {
	value := value
	return win.RegSetKeyValueW(win.HKEY_CURRENT_USER, wide(key), wide(name), win.REG_DWORD, &value, size_of(value)) == 0
}

uninstall :: proc(place: Place) -> (found: bool, problem: string) {
	startup, installed_apps := place_keys(place)
	shortcut := join(place.start_menu, SHORTCUT)
	_, listed := shell.registry_read(installed_apps, "DisplayName")
	found = listed || os.exists(shortcut) || len(files_left(place.folder)) > 0

	running := running_in(place.folder)
	running_stop(running)
	running_forget(running)

	if !remove_file(shortcut) do return found, fmt.tprintf("Couldn't remove %s.", shortcut)
	if starts_this(place, startup.run, shell.STARTUP_NAME) && !shell.autostart_set(startup, "", false) do return found, "Couldn't stop Kura from starting with Windows."
	if starts_this(place, join(startup.scheme, `shell\open\command`), "") && !shell.link_scheme_remove(startup) do return found, "Couldn't remove Kura's kura:// links."
	for path in files_left(place.folder) {
		if same_file(path, own_path()) {
			if !leave_later(path) do return found, fmt.tprintf("Couldn't remove %s.", path)
		} else if !remove_file(path) {
			return found, fmt.tprintf("Couldn't remove %s. Close Kura, then try again.", path)
		}
	}
	win.RemoveDirectoryW(wide(place.folder))
	if !shell.registry_remove(installed_apps) do return found, "Couldn't remove Kura from Installed apps."
	return
}

@(private = "file")
starts_this :: proc(place: Place, key, name: string) -> bool {
	command, found := shell.registry_read(key, name)
	if !found do return true
	exe := command_exe(command)
	return same_file(exe, join(place.folder, APP_EXE)) || !os.exists(exe)
}

command_exe :: proc(command: string) -> string {
	if !strings.has_prefix(command, `"`) do return command
	rest := command[1:]
	end := strings.index_byte(rest, '"')
	return end < 0 ? rest : rest[:end]
}

@(private = "file")
same_file :: proc(a, b: string) -> bool {
	return strings.equal_fold(a, b)
}
