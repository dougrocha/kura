package uitest

import "base:runtime"
import "core:c"
import "core:os"

import stbi "vendor:stb/image"

Bitmap :: struct {
	width, height: int,
	pixels:        []u8,
}

@(private = "file")
Png_Sink :: struct {
	ctx:   runtime.Context,
	bytes: [dynamic]u8,
}

bitmap_valid :: proc(b: Bitmap) -> bool {
	return b.width > 0 && b.height > 0 && len(b.pixels) == b.width * b.height * 4
}

bitmap_flat :: proc(b: Bitmap) -> bool {
	for i in 4 ..< len(b.pixels) do if b.pixels[i] != b.pixels[i % 4] do return false
	return true
}

bitmap_destroy :: proc(b: ^Bitmap, allocator := context.allocator) {
	delete(b.pixels, allocator)
	b^ = {}
}

encode_png :: proc(b: Bitmap, allocator := context.allocator) -> (data: []u8, ok: bool) {
	if !bitmap_valid(b) do return
	sink := Png_Sink {
		ctx   = context,
		bytes = make([dynamic]u8, allocator),
	}
	wrote := stbi.write_png_to_func(
		png_receive,
		&sink,
		c.int(b.width),
		c.int(b.height),
		4,
		raw_data(b.pixels),
		c.ptrdiff_t(b.width * 4),
	)
	if wrote == 0 {
		delete(sink.bytes)
		return
	}
	return sink.bytes[:], true
}

write_png :: proc(path: string, b: Bitmap) -> bool {
	data := encode_png(b) or_return
	defer delete(data)
	return os.write_entire_file(path, data) == nil
}

@(private = "file")
png_receive :: proc "c" (ctx: rawptr, data: rawptr, size: c.int) {
	sink := (^Png_Sink)(ctx)
	context = sink.ctx
	append(&sink.bytes, ..([^]u8)(data)[:size])
}
