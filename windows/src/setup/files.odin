#+build windows
package setup

import "core:fmt"
import "core:os"
import win "core:sys/windows"
import "core:time"
import "../shell"

ATTEMPTS :: 150

// The uninstaller goes last, so a removal that stops partway can be run again.
FILES := [?]string{SERVER_EXE, APP_EXE, UNINSTALL_EXE}

@(private)
new_name :: proc(path: string) -> string {
	return fmt.tprintf("%s.new", path)
}

files_put :: proc(payload: Payload, folder: string) -> (problem: string) {
	lock, locked := shell.staged_write(shell.updater_lock_name(folder), nil, flush = false, attempts = ATTEMPTS)
	if locked != 0 do return fmt.tprintf("Couldn't write to %s.", folder)
	defer shell.staged_drop(lock)
	staged: [len(FILES)]shell.Staged_File
	paths, asides: [len(FILES)]string
	ready, placed := 0, 0
	defer for file in staged[placed:ready] do shell.staged_drop(file)
	for file, i in FILES {
		paths[i] = join(folder, file)
		error: u32
		if staged[i], error = shell.staged_write(new_name(paths[i]), payload[i], flush = true, attempts = ATTEMPTS); error != 0 do return fmt.tprintf("Couldn't write to %s.", folder)
		ready += 1
	}
	for path, i in paths {
		kept: bool
		asides[i], kept = keep_aside(path)
		if kept {
			placed += 1
			if shell.staged_place(staged[i], path, ATTEMPTS) == 0 do continue
		}
		whole := true
		#reverse for aside, j in asides[:placed] do if !put_back(aside, paths[j]) do whole = false
		return fmt.tprintf("Couldn't replace %s. %s", path, whole ? "The old version is still in place." : "Close Kura, then run setup again.")
	}
	for aside in asides do os.remove(aside)
	return ""
}

@(private = "file")
keep_aside :: proc(path: string) -> (aside: string, ok: bool) {
	for i in 1 ..= shell.DISPLACED_MAX {
		aside = shell.updater_displaced(path, i)
		os.remove(aside)
		switch shell.keep_also_as(path, aside) {
		case 0:
			return aside, true
		case win.ERROR_FILE_NOT_FOUND:
			return "", true
		case win.ERROR_ALREADY_EXISTS, win.ERROR_FILE_EXISTS:
			continue
		}
		break
	}
	return "", false
}

@(private = "file")
put_back :: proc(aside, path: string) -> bool {
	return aside == "" ? remove_file(path) : move(aside, path)
}

@(private)
move :: proc(from, to: string) -> bool {
	for _ in 0 ..< ATTEMPTS {
		if win.MoveFileExW(wide(from), wide(to), win.MOVEFILE_REPLACE_EXISTING | win.MOVEFILE_WRITE_THROUGH) do return true
		if !shell.is_passing(win.GetLastError()) do return false
		time.sleep(shell.REPLACE_PAUSE)
	}
	return false
}

@(private)
remove_file :: proc(path: string) -> bool {
	for _ in 0 ..< ATTEMPTS {
		if win.DeleteFileW(wide(path)) do return true
		error := win.GetLastError()
		if error == win.ERROR_FILE_NOT_FOUND || error == win.ERROR_PATH_NOT_FOUND do return true
		if !shell.is_passing(error) do return false
		time.sleep(shell.REPLACE_PAUSE)
	}
	return false
}

@(private)
files_left :: proc(folder: string, allocator := context.temp_allocator) -> []string {
	found := make([dynamic]string, allocator)
	for file in FILES {
		path := join(folder, file)
		if os.exists(path) do append(&found, path)
		if os.exists(new_name(path)) do append(&found, new_name(path))
		for i in 1 ..= shell.DISPLACED_MAX {
			aside := shell.updater_displaced(path, i, allocator)
			if os.exists(aside) do append(&found, aside)
		}
	}
	if lock := shell.updater_lock_name(folder, allocator); os.exists(lock) do append(&found, lock)
	return found[:]
}
