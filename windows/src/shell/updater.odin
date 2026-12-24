#+build windows
package shell

import "core:fmt"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"

UPDATER_FILES :: 2

Updater_Stamp :: struct {
	size:    u64,
	written: u64,
}

Updater_File :: struct {
	path:  string,
	stamp: Updater_Stamp,
}

Updater_Checked :: struct {
	found:   bool,
	online:  bool,
	reached: bool,
	problem: string,
}

Updater_Fetch :: #type proc(user: rawptr) -> (reached: bool, problem: string)

Updater_Done :: #type proc(user: rawptr, checked: Updater_Checked)

Updater :: struct {
	files:   [UPDATER_FILES]Updater_File,
	worker:  ^thread.Thread,
	busy:    bool,
	online:  bool,
	fetch:   Updater_Fetch,
	done:    Updater_Done,
	user:    rawptr,
}

updater_open :: proc(u: ^Updater, paths: [UPDATER_FILES]string, done: Updater_Done, user: rawptr) {
	u.done = done
	u.user = user
	for path, i in paths {
		stamp := updater_stamp(path) or_continue
		u.files[i] = {strings.clone(path), stamp}
	}
}

DISPLACED_MAX :: 8

updater_displaced :: proc(path: string, index: int, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s.old%d", path, index, allocator = allocator)
}

// Setup holds this open while it may still need the old copies to undo a failed update.
updater_lock_name :: proc(folder: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(`%s\setup.lock`, folder, allocator = allocator)
}

@(private = "file")
updater_replacing :: proc(path: string) -> bool {
	cut := strings.last_index_any(path, `/\`)
	if cut < 0 do return false
	name := win.utf8_to_wstring(updater_lock_name(path[:cut]), context.temp_allocator)
	file := win.CreateFileW(name, win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, nil)
	if file == win.INVALID_HANDLE_VALUE do return win.GetLastError() == win.ERROR_SHARING_VIOLATION
	win.CloseHandle(file)
	return false
}

updater_sweep :: proc(path: string) {
	if path == "" || updater_replacing(path) do return
	for i in 1 ..= DISPLACED_MAX do win.DeleteFileW(win.utf8_to_wstring(updater_displaced(path, i), context.temp_allocator))
}

updater_close :: proc(u: ^Updater) {
	updater_join(u)
	for file in u.files do delete(file.path)
	u^ = {}
}

updater_check :: proc(u: ^Updater, online := false) {
	if u.done == nil || sync.atomic_load(&u.busy) do return
	updater_join(u)
	u.online = online && u.fetch != nil
	sync.atomic_store(&u.busy, true)
	u.worker = thread.create_and_start_with_poly_data(u, proc(u: ^Updater) {
		for file in u.files do updater_sweep(file.path)
		checked := Updater_Checked{found = updater_changed(u), online = u.online}
		if checked.online && !checked.found {
			checked.reached, checked.problem = u.fetch(u.user)
			checked.found = updater_changed(u)
		}
		sync.atomic_store(&u.busy, false)
		u.done(u.user, checked)
	})
}

updater_changed :: proc(u: ^Updater) -> bool {
	changed := false
	for file in u.files {
		if file.path == "" do continue
		stamp := updater_stamp(file.path) or_return
		changed ||= stamp != file.stamp
	}
	return changed
}

updater_stamp :: proc(path: string) -> (stamp: Updater_Stamp, ok: bool) {
	name := win.utf8_to_wstring(path, context.temp_allocator)
	file := win.CreateFileW(name, win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_DELETE, nil, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, nil)
	if file == win.INVALID_HANDLE_VALUE do return
	defer win.CloseHandle(file)
	info: win.BY_HANDLE_FILE_INFORMATION
	if !win.GetFileInformationByHandle(file, &info) do return
	stamp.size = u64(info.nFileSizeHigh) << 32 | u64(info.nFileSizeLow)
	stamp.written = u64(info.ftLastWriteTime.dwHighDateTime) << 32 | u64(info.ftLastWriteTime.dwLowDateTime)
	return stamp, true
}

@(private = "file")
updater_join :: proc(u: ^Updater) {
	if u.worker == nil do return
	thread.join(u.worker)
	thread.destroy(u.worker)
	u.worker = nil
}
