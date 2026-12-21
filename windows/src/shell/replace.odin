#+build windows
package shell

import "core:mem"
import win "core:sys/windows"
import "core:time"

REPLACE_ATTEMPTS :: 25
REPLACE_PAUSE :: 20 * time.Millisecond

@(private = "file")
Rename_Info :: struct {
	replace: win.BOOL,
	root:    win.HANDLE,
	length:  win.DWORD,
	name:    [1]u16,
}

Staged_File :: distinct win.HANDLE

staged_write :: proc(temp: string, data: []u8, flush: bool, attempts := REPLACE_ATTEMPTS) -> (staged: Staged_File, error: u32) {
	name := win.utf8_to_wstring(temp, context.temp_allocator)
	file := win.INVALID_HANDLE_VALUE
	for attempt in 1 ..= attempts {
		file = win.CreateFileW(name, win.GENERIC_WRITE | win.DELETE, 0, nil, win.CREATE_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
		if file != win.INVALID_HANDLE_VALUE do break
		error = win.GetLastError()
		if !is_passing(error) || attempt == attempts do return
		time.sleep(REPLACE_PAUSE)
	}
	staged = Staged_File(file)
	error = write_all(file, data)
	if error == 0 && flush && !win.FlushFileBuffers(file) do error = win.GetLastError()
	if error != 0 do staged_drop(staged)
	return
}

staged_place :: proc(staged: Staged_File, path: string, attempts := REPLACE_ATTEMPTS) -> (error: u32) {
	name := win.utf8_to_utf16(path, context.temp_allocator)
	size := size_of(Rename_Info) + len(name) * size_of(u16)
	bytes, _ := mem.alloc_bytes(size, align_of(Rename_Info), context.temp_allocator)
	info := (^Rename_Info)(raw_data(bytes))
	info.replace = true
	info.length = u32(len(name) * size_of(u16))
	mem.copy(&info.name[0], raw_data(name), len(name) * size_of(u16))
	for attempt in 1 ..= attempts {
		if win.SetFileInformationByHandle(win.HANDLE(staged), .FileRenameInfo, info, u32(size)) {
			win.CloseHandle(win.HANDLE(staged))
			return 0
		}
		error = win.GetLastError()
		if !is_passing(error) || attempt == attempts do break
		time.sleep(REPLACE_PAUSE)
	}
	staged_drop(staged)
	return
}

staged_drop :: proc(staged: Staged_File) {
	gone: win.BOOLEAN = true
	win.SetFileInformationByHandle(win.HANDLE(staged), .FileDispositionInfo, &gone, size_of(gone))
	win.CloseHandle(win.HANDLE(staged))
}

keep_also_as :: proc(path, other: string) -> (error: u32) {
	from, to := win.utf8_to_wstring(path, context.temp_allocator), win.utf8_to_wstring(other, context.temp_allocator)
	if win.CreateHardLinkW(to, from, nil) || win.MoveFileExW(from, to, 0) do return 0
	return win.GetLastError()
}

is_passing :: proc(error: u32) -> bool {
	return error == win.ERROR_SHARING_VIOLATION || error == win.ERROR_ACCESS_DENIED || error == win.ERROR_LOCK_VIOLATION
}

@(private = "file")
write_all :: proc(file: win.HANDLE, data: []u8) -> u32 {
	rest := data
	for len(rest) > 0 {
		written: win.DWORD
		if !win.WriteFile(file, raw_data(rest), u32(min(len(rest), 1 << 30)), &written, nil) do return win.GetLastError()
		if written == 0 do return u32(win.System_Error.WRITE_FAULT)
		rest = rest[written:]
	}
	return 0
}
