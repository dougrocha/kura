package app

import "core:fmt"
import "core:os"
import "core:strconv"
import win "core:sys/windows"
import "../shell"
import "../sys"
import "veil:uitest"

@(private = "file")
MANY_PADDING :: 512 << 10

@(private = "file")
MANY_BITMAP_SIDE :: 512

@(private = "file")
MANY_BITMAP_EVERY :: 10

@(private = "file")
Bitmap_File :: struct #packed {
	magic:    u16le,
	size:     u32le,
	reserved: u32le,
	offset:   u32le,
	info:     win.BITMAPINFOHEADER,
}

@(private = "file")
Drag :: enum u8 {
	Hover,
	Drop,
}

harness_add :: proc(h: ^Harness, name: string, args: []string) -> uitest.Problem {
	app := h.app
	switch name {
	case "drag-over":
		return harness_drag(h, shell.files_data_object({"held.png"}), .Hover)
	case "drag-leave":
		app.add.target.vtbl.DragLeave(&app.add.target.com)
	case "drop":
		return harness_drag(h, shell.files_data_object(harness_files(h, args) or_return), .Drop)
	case "drop-own":
		refused := harness_drag(h, shell.drag_data_object(harness_files(h, args) or_return), .Drop)
		return refused == nil ? "the window took back Kura's own picture" : nil
	case "drop-url":
		fallback: []u8
		if len(args) == 2 do fallback = harness_bytes(h, args[1]) or_return
		return harness_drag(h, shell.web_data_object(args[0], fallback), .Drop)
	case "drop-many":
		return harness_drop_many(h, args[0])
	case "expect-memory":
		return harness_memory(h, args[0])
	case "pick-files":
		if args[0] == "cancel" {
			add_fake_files(app, nil)
			return nil
		}
		add_fake_files(app, harness_files(h, args) or_return)
	case "clipboard-files":
		clipboard_fake(app, "")
		add_fake_object(app, shell.files_data_object(harness_files(h, args) or_return))
	case "clipboard-bitmap":
		object, ok := shell.bitmap_data_object(harness_bytes(h, args[0]) or_return)
		if !ok do return fmt.tprintf("expected a picture Windows can read, got %q", args[0])
		clipboard_fake(app, "")
		add_fake_object(app, object)
	case "convert":
		return harness_convert(app, args)
	}
	return nil
}

@(private = "file")
harness_files :: proc(h: ^Harness, files: []string) -> (paths: []string, problem: uitest.Problem) {
	paths = make([]string, len(files), context.temp_allocator)
	for file, i in files do paths[i] = harness_file(h, file) or_return
	return
}

@(private = "file")
harness_bytes :: proc(h: ^Harness, file: string) -> (bytes: []u8, problem: uitest.Problem) {
	path := harness_file(h, file) or_return
	read, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return nil, fmt.tprintf("couldn't read %s: %v", path, err)
	return read, nil
}

@(private = "file")
harness_drag :: proc(h: ^Harness, object: ^shell.Data_Object, drag: Drag) -> uitest.Problem {
	return harness_offer(h.app, object, drag) ? nil : "the window refused what was dragged"
}

harness_offer :: proc(app: ^App, object: ^shell.Data_Object, drag: Drag) -> (taken: bool) {
	defer shell.data_object_release(object)
	target := &app.add.target
	size := app.hosts[.Main].canvas.size
	at := sys.ole_POINTL{i32(size.x / 2), i32(size.y / 2)}
	effect := u32(sys.ole_DROPEFFECT_COPY)
	target.vtbl.DragEnter(&target.com, &object.com, sys.ole_MK_LBUTTON, at, &effect)
	at.x += 1
	target.vtbl.DragOver(&target.com, sys.ole_MK_LBUTTON, at, &effect)
	if drag == .Drop do target.vtbl.Drop(&target.com, &object.com, 0, at, &effect)
	return effect != sys.ole_DROPEFFECT_NONE
}

@(private = "file")
harness_convert :: proc(app: ^App, args: []string) -> uitest.Problem {
	if len(args) == 1 && args[0] == "release" {
		convert_let_go(&app.add)
		return nil
	}
	if len(args) != 2 || args[0] != "hold" do return "expected convert hold PERCENT, or convert release"
	percent, ok := strconv.parse_int(args[1])
	if !ok || percent < 1 || percent > 100 do return fmt.tprintf("expected a percentage, got %q", args[1])
	app.add.hold.percent = percent
	return nil
}

@(private = "file")
harness_drop_many :: proc(h: ^Harness, wanted: string) -> uitest.Problem {
	count, ok := strconv.parse_int(wanted)
	if !ok || count < 1 do return fmt.tprintf("expected a count, got %q", wanted)
	photo := harness_bytes(h, "files/photos/dusk-sea.jpg") or_return
	folder, _ := os.join_path({h.app.options.out, "many"}, context.temp_allocator)
	os.make_directory_all(folder)
	bitmap := make([]u8, size_of(Bitmap_File) + MANY_BITMAP_SIDE * MANY_BITMAP_SIDE * 4, context.temp_allocator)
	padded := make([]u8, len(photo) + MANY_PADDING, context.temp_allocator)
	copy(padded, photo)
	paths := make([]string, count, context.temp_allocator)
	for &path, i in paths {
		as_bitmap := i % MANY_BITMAP_EVERY == 0
		path, _ = os.join_path({folder, fmt.tprintf("many-%03d.%s", i, as_bitmap ? "bmp" : "jpg")}, context.temp_allocator)
		bytes := as_bitmap ? many_bitmap(bitmap, i) : padded
		if !as_bitmap do (^i32)(raw_data(bytes[len(bytes) - 4:]))^ = i32(i + 1)
		if err := os.write_entire_file(path, bytes); err != nil do return fmt.tprintf("couldn't write %s: %v", path, err)
	}
	h.memory = harness_private_bytes().PagefileUsage
	return harness_drag(h, shell.files_data_object(paths), .Drop)
}

@(private = "file")
many_bitmap :: proc(bytes: []u8, seed: int) -> []u8 {
	(^Bitmap_File)(raw_data(bytes))^ = {
		magic  = 0x4D42,
		size   = u32le(len(bytes)),
		offset = size_of(Bitmap_File),
		info   = {
			biSize     = size_of(win.BITMAPINFOHEADER),
			biWidth    = MANY_BITMAP_SIDE,
			biHeight   = MANY_BITMAP_SIDE,
			biPlanes   = 1,
			biBitCount = 32,
		},
	}
	for &value, i in bytes[size_of(Bitmap_File):] do value = u8(i * (seed + 3) >> 8)
	return bytes
}

@(private = "file")
harness_private_bytes :: proc() -> (counters: win.PROCESS_MEMORY_COUNTERS) {
	counters.cb = size_of(counters)
	win.GetProcessMemoryInfo(win.GetCurrentProcess(), &counters, counters.cb)
	return
}

@(private = "file")
harness_memory :: proc(h: ^Harness, limit: string) -> uitest.Problem {
	megabytes, ok := strconv.parse_int(limit)
	if !ok do return fmt.tprintf("expected megabytes, got %q", limit)
	if h.memory == 0 do return "expected drop-many before expect-memory"
	grown := (int(harness_private_bytes().PeakPagefileUsage) - int(h.memory)) >> 20
	if grown > megabytes do return fmt.tprintf("expected at most %d MB more than before the drop, got %d MB", megabytes, grown)
	return nil
}
