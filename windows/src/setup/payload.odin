#+build windows
package setup

import "core:os"
import win "core:sys/windows"

foreign import payload_kernel32 "system:Kernel32.lib"
foreign import payload_cabinet "system:Cabinet.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign payload_kernel32 {
	BeginUpdateResourceW :: proc(file: win.LPCWSTR, delete_existing: win.BOOL) -> win.HANDLE ---
	UpdateResourceW :: proc(update: win.HANDLE, type, name: win.LPCWSTR, language: win.WORD, data: rawptr, size: win.DWORD) -> win.BOOL ---
	EndUpdateResourceW :: proc(update: win.HANDLE, discard: win.BOOL) -> win.BOOL ---
}

@(private = "file")
@(default_calling_convention = "system")
foreign payload_cabinet {
	CreateCompressor :: proc(algorithm: win.DWORD, routines: rawptr, handle: ^win.HANDLE) -> win.BOOL ---
	Compress :: proc(handle: win.HANDLE, data: rawptr, size: uint, out: rawptr, room: uint, used: ^uint) -> win.BOOL ---
	CloseCompressor :: proc(handle: win.HANDLE) -> win.BOOL ---
	CreateDecompressor :: proc(algorithm: win.DWORD, routines: rawptr, handle: ^win.HANDLE) -> win.BOOL ---
	Decompress :: proc(handle: win.HANDLE, data: rawptr, size: uint, out: rawptr, room: uint, used: ^uint) -> win.BOOL ---
	CloseDecompressor :: proc(handle: win.HANDLE) -> win.BOOL ---
}

@(private = "file")
XPRESS_HUFFMAN :: 4

@(private = "file")
RCDATA :: 10

@(private = "file")
FIRST_RESOURCE :: 100

Payload :: [len(FILES)][]u8

payload_own :: proc(allocator := context.allocator) -> (payload: Payload, any: bool) {
	for &data, i in payload {
		found := win.FindResourceW(nil, numbered(FIRST_RESOURCE + i), numbered(RCDATA))
		if found == nil do continue
		any = true
		start := win.LockResource(win.LoadResource(nil, found))
		data = expanded(([^]u8)(start)[:win.SizeofResource(nil, found)], allocator)
	}
	return
}

payload_from :: proc(folder: string, allocator := context.allocator) -> (payload: Payload, ok: bool) {
	for file, i in FILES {
		data, err := os.read_entire_file(join(folder, file), allocator)
		if err != nil do return payload, false
		payload[i] = data
	}
	return payload, true
}

payload_pack :: proc(payload: Payload, setup: string) -> bool {
	for file, i in FILES do if file == UNINSTALL_EXE && os.write_entire_file(setup, payload[i]) != nil do return false
	update := BeginUpdateResourceW(wide(setup), false)
	if update == nil do return false
	packed := true
	for data, i in payload {
		small := squeezed(data)
		defer delete(small)
		packed &&= len(small) > 0 && bool(UpdateResourceW(update, numbered(RCDATA), numbered(FIRST_RESOURCE + i), 0, raw_data(small), u32(len(small))))
	}
	return bool(EndUpdateResourceW(update, !packed)) && packed
}

squeezed :: proc(data: []u8, allocator := context.allocator) -> []u8 {
	handle: win.HANDLE
	if !CreateCompressor(XPRESS_HUFFMAN, nil, &handle) do return nil
	defer CloseCompressor(handle)
	size: uint
	Compress(handle, raw_data(data), len(data), nil, 0, &size)
	out := make([]u8, size, allocator)
	if Compress(handle, raw_data(data), len(data), raw_data(out), len(out), &size) do return out[:size]
	delete(out, allocator)
	return nil
}

expanded :: proc(data: []u8, allocator := context.allocator) -> []u8 {
	handle: win.HANDLE
	if !CreateDecompressor(XPRESS_HUFFMAN, nil, &handle) do return nil
	defer CloseDecompressor(handle)
	size: uint
	Decompress(handle, raw_data(data), len(data), nil, 0, &size)
	out := make([]u8, size, allocator)
	if Decompress(handle, raw_data(data), len(data), raw_data(out), len(out), &size) do return out[:size]
	delete(out, allocator)
	return nil
}

@(private = "file")
numbered :: proc(id: int) -> cstring16 {
	return cstring16(win.MAKEINTRESOURCEW(id))
}
