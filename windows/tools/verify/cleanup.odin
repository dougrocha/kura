package verify

import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:time"

Folder_Mark :: struct {
	path:     string,
	exists:   bool,
	modified: time.Time,
}

Machine :: struct {
	marks: [dynamic]Folder_Mark,
	watch: ^Watch,
}

children_alive :: proc(allocator := context.allocator) -> []u32 {
	found := make([dynamic]u32, allocator)
	snapshot := win.CreateToolhelp32Snapshot(win.TH32CS_SNAPPROCESS, 0)
	if snapshot == win.INVALID_HANDLE_VALUE do return found[:]
	defer win.CloseHandle(snapshot)
	me := win.GetCurrentProcessId()
	entry := win.PROCESSENTRY32W {
		dwSize = size_of(win.PROCESSENTRY32W),
	}
	for more := win.Process32FirstW(snapshot, &entry); more; more = win.Process32NextW(snapshot, &entry) {
		if entry.th32ParentProcessID == me && process_alive(entry.th32ProcessID) do append(&found, entry.th32ProcessID)
	}
	return found[:]
}

machine_folders :: proc() -> []string {
	folders := make([dynamic]string, context.temp_allocator)
	if appdata := os.get_env("APPDATA", context.temp_allocator); appdata != "" do append(&folders, join(appdata, "kura"))
	if local := os.get_env("LOCALAPPDATA", context.temp_allocator); local != "" do append(&folders, join(local, "kura"))
	if home := os.get_env("USERPROFILE", context.temp_allocator); home != "" {
		append(&folders, join(home, ".config", "kura"))
		append(&folders, join(home, "Pictures", "kura"))
	}
	return folders[:]
}

mark_folder :: proc(path: string) -> Folder_Mark {
	mark := Folder_Mark {
		path = path,
	}
	modified, err := os.modification_time_by_path(path)
	if err == nil {
		mark.exists = true
		mark.modified = modified
	}
	return mark
}

machine_snapshot :: proc() -> Machine {
	m: Machine
	for path in machine_folders() do append(&m.marks, mark_folder(strings.clone(path)))
	m.watch = watch_start()
	return m
}

machine_compare :: proc(r: ^Report, before: Machine) {
	watch_stop(r, before.watch)
	for mark in before.marks {
		now := mark_folder(mark.path)
		same := now.exists == mark.exists && (!now.exists || time.diff(mark.modified, now.modified) == 0)
		state := mark.exists ? "unchanged" : "still absent"
		expect(r, same, "machine folder %s %s", mark.path, state)
	}
}
