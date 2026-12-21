#+build windows
package media

import "core:hash"
import "core:mem"
import "core:strings"
import "core:testing"
import win "core:sys/windows"

import sys "../sys"

@(test)
sniff_reads_magic_bytes :: proc(t: ^testing.T) {
	cases := [?]struct {
		bytes: string,
		kind:  Kind,
	} {
		{"\x89PNG\r\n\x1a\nrest", .Png},
		{"\xff\xd8\xff\xe0", .Jpeg},
		{"GIF87a", .Gif},
		{"GIF89a...", .Gif},
		{"RIFF\x00\x00\x00\x00WEBPVP8 ", .Webp},
		{"RIFF\x00\x00\x00\x00WAVE", .Unknown},
		{"BM\x00\x00", .Bmp},
		{"II*\x00", .Tiff},
		{"MM\x00*", .Tiff},
		{"\x00\x00\x01\x00", .Ico},
		{"\x00\x00\x00\x18ftypheic", .Heif},
		{"\x00\x00\x00\x18ftypisom", .Unknown},
		{"GIF", .Unknown},
		{"", .Unknown},
	}
	for c in cases do testing.expectf(t, sniff(transmute([]u8)c.bytes) == c.kind, "%q sniffed as %v", c.bytes, sniff(transmute([]u8)c.bytes))
}

@(test)
delays_under_twenty_ms_become_a_tenth_of_a_second :: proc(t: ^testing.T) {
	testing.expect_value(t, delay_seconds(0), 0.1)
	testing.expect_value(t, delay_seconds(10), 0.1)
	testing.expect_value(t, delay_seconds(19), 0.1)
	testing.expect_value(t, delay_seconds(20), 0.02)
	testing.expect_value(t, delay_seconds(30), 0.03)
	testing.expect_value(t, delay_seconds(1500), 1.5)
}

@(test)
samples_are_first_middle_and_last :: proc(t: ^testing.T) {
	indices, n := sample_indices(0)
	testing.expect_value(t, n, 0)
	indices, n = sample_indices(1)
	testing.expect_value(t, n, 1)
	indices, n = sample_indices(2)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, indices[1], 1)
	indices, n = sample_indices(6)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, indices, [3]int{0, 3, 5})
}

@(test)
rects_intersect_and_union :: proc(t: ^testing.T) {
	testing.expect_value(t, rect_intersect({0, 0, 4, 4}, {2, 2, 4, 4}), Rect{2, 2, 2, 2})
	testing.expect_value(t, rect_intersect({0, 0, 2, 2}, {2, 2, 2, 2}), Rect{})
	testing.expect_value(t, rect_union({0, 0, 1, 1}, {3, 3, 1, 1}), Rect{0, 0, 4, 4})
	testing.expect_value(t, rect_union({}, {3, 3, 1, 1}), Rect{3, 3, 1, 1})
}

@(test)
exif_orientations_turn_the_image_upright :: proc(t: ^testing.T) {
	testing.expect(t, decoder_thread_begin())
	defer decoder_thread_end()
	a, b, c, d := [4]u8{10, 0, 0, 255}, [4]u8{20, 0, 0, 255}, [4]u8{30, 0, 0, 255}, [4]u8{40, 0, 0, 255}
	source := [?][4]u8{a, b, b, c, d, d}
	bitmap: ^sys.IWICBitmap
	hr := wic_factory()->CreateBitmapFromMemory(3, 2, &sys.GUID_WICPixelFormat32bppPBGRA, 12, size_of(source), raw_data(source[0][:]), &bitmap)
	testing.expect(t, win.SUCCEEDED(hr))
	defer release(bitmap)
	cases := [?]struct {
		orientation: u64,
		width:       int,
		pixels:      [6][4]u8,
	} {
		{1, 3, {a, b, b, c, d, d}},
		{2, 3, {b, b, a, d, d, c}},
		{3, 3, {d, d, c, b, b, a}},
		{4, 3, {c, d, d, a, b, b}},
		{5, 2, {a, c, b, d, b, d}},
		{6, 2, {c, a, d, b, d, b}},
		{7, 2, {d, b, d, b, c, a}},
		{8, 2, {b, d, b, d, a, c}},
	}
	for expected in cases {
		upright, ok := wic_render(bitmap, orientation_transform(expected.orientation), 0)
		testing.expect(t, ok)
		defer delete(upright.pixels)
		testing.expectf(t, upright.width == expected.width, "orientation %d gave width %d", expected.orientation, upright.width)
		got: [6][4]u8
		for i in 0 ..< 6 {
			p := upright.pixels[i * 4:][:4]
			got[i] = {p[2], p[1], p[0], p[3]}
		}
		testing.expectf(t, got == expected.pixels, "orientation %d gave %v, expected %v", expected.orientation, got, expected.pixels)
		testing.expect_value(t, transform_swaps_sides(orientation_transform(expected.orientation)), expected.orientation >= 5)
	}
}

@(private = "file")
two_frame_gif :: proc(canvas, offset: u16le) -> []u8 {
	b := make([dynamic]u8, context.temp_allocator)
	word :: proc(b: ^[dynamic]u8, value: u16le) {
		bytes := transmute([2]u8)value
		append(b, ..bytes[:])
	}
	append(&b, "GIF89a")
	word(&b, canvas)
	word(&b, canvas)
	append(&b, 0x80, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff)
	for _ in 0 ..< 2 {
		append(&b, 0x21, 0xf9, 4, 0, 10, 0, 0, 0, 0x2c)
		word(&b, offset)
		word(&b, offset)
		append(&b, 1, 0, 1, 0, 0, 2, 2, 0x44, 1, 0)
	}
	append(&b, 0x3b)
	return b[:]
}

@(test)
a_gif_that_claims_a_huge_canvas_is_refused_before_it_takes_memory :: proc(t: ^testing.T) {
	decoder_thread_begin()
	defer decoder_thread_end()
	small, read := decode_still(two_frame_gif(8, 0), 256)
	testing.expect(t, read)
	delete(small.pixels)
	for data in ([][]u8{two_frame_gif(65535, 0), two_frame_gif(10, 60000)}) {
		_, has_facts := read_facts(data)
		testing.expect(t, has_facts)
		_, has_still := decode_still(data, 256)
		testing.expect(t, !has_still)
		_, err := decode_animation(data, 256)
		testing.expect_value(t, err, Animation_Error.Undecodable)
		_, has_samples := sample_frames(data)
		testing.expect(t, !has_samples)
	}
}

@(private = "file")
Gif_Frame :: struct {
	at, size: u16le,
}

@(private = "file")
gif_with :: proc(canvas: u16le, frames: []Gif_Frame) -> []u8 {
	Header :: struct #packed {
		magic:                      [6]u8,
		width, height:              u16le,
		flags, background, aspect:  u8,
		black, white:               [3]u8,
	}
	Frame :: struct #packed {
		extension: [8]u8,
		separator: u8,
		x, y, w, h: u16le,
		data:       [6]u8,
	}
	b := make([dynamic]u8, context.temp_allocator)
	append(&b, ..mem.any_to_bytes(Header{magic = {'G', 'I', 'F', '8', '9', 'a'}, width = canvas, height = canvas, flags = 0x80, white = 255}))
	for f in frames {
		append(&b, ..mem.any_to_bytes(Frame{{0x21, 0xf9, 4, 4, 10, 0, 0, 0}, 0x2c, f.at, f.at, f.size, f.size, {0, 2, 2, 0x44, 1, 0}}))
	}
	append(&b, 0x3b)
	return b[:]
}

@(test)
a_gif_frame_far_larger_than_its_canvas_ends_the_gif_there :: proc(t: ^testing.T) {
	defer decoder_thread_end()
	data := gif_with(10, {{0, 1}, {0, 65535}, {0, 1}})
	facts, read := read_facts(data)
	testing.expect(t, read)
	testing.expect_value(t, [2]int{facts.width, facts.height}, [2]int{10, 10})
	testing.expect_value(t, facts.duration, 0)
	_, err := decode_animation(data, 256)
	testing.expect_value(t, err, Animation_Error.Not_Animated)
}

@(test)
a_gif_with_no_end_of_frames_is_read_up_to_a_limit :: proc(t: ^testing.T) {
	defer decoder_thread_end()
	frames := make([]Gif_Frame, MOVING_FRAMES_MAX + 1, context.temp_allocator)
	for &frame in frames do frame.size = 1
	facts, read := read_facts(gif_with(1, frames))
	testing.expect(t, read)
	testing.expect(t, abs(facts.duration - MOVING_FRAMES_MAX * 0.1) < 1e-6)
}

@(test)
a_gif_that_would_take_minutes_to_play_is_over_budget :: proc(t: ^testing.T) {
	defer decoder_thread_end()
	frames := make([]Gif_Frame, 300, context.temp_allocator)
	for &frame in frames do frame.size = 8192
	data := gif_with(8192, frames)
	_, err := decode_animation(data, 256)
	testing.expect_value(t, err, Animation_Error.Over_Budget)
	samples, ok := sample_frames(data, 64)
	defer bitmaps_destroy(samples)
	testing.expect(t, ok)
	testing.expect_value(t, len(samples), 1)
}

@(test)
a_stopped_animation_ends_before_its_first_frame :: proc(t: ^testing.T) {
	defer decoder_thread_end()
	stop := true
	_, err := decode_animation(gif_with(4, {{0, 4}, {0, 4}}), 256, stop = &stop)
	testing.expect_value(t, err, Animation_Error.Undecodable)
}

@(private = "file")
packbits_tiff :: proc(side: u32le) -> []u8 {
	Entry :: struct #packed {
		tag, type: u16le,
		count:     u32le,
		value:     u32le,
	}
	Tiff :: struct #packed {
		magic:     [4]u8,
		directory: u32le,
		data:      [8]u8,
		count:     u16le,
		entries:   [9]Entry,
		next:      u32le,
	}
	picture := new_clone(
		Tiff {
			magic = {'I', 'I', '*', 0},
			directory = 16,
			data = {0x81, 0, 0x81, 0, 0x81, 0, 0x81, 0},
			count = 9,
			entries = {{256, 4, 1, side}, {257, 4, 1, side}, {258, 3, 1, 8}, {259, 3, 1, 32773}, {262, 3, 1, 1}, {273, 4, 1, 8}, {277, 3, 1, 1}, {278, 4, 1, side}, {279, 4, 1, 8}},
		},
		context.temp_allocator,
	)
	return mem.ptr_to_bytes(picture)
}

@(private = "file")
interlaced_png :: proc(side: u32be) -> []u8 {
	b := make([dynamic]u8, context.temp_allocator)
	chunk :: proc(b: ^[dynamic]u8, body: string) {
		append(b, ..mem.any_to_bytes(u32be(len(body) - 4)))
		append(b, body)
		append(b, ..mem.any_to_bytes(u32be(hash.crc32(transmute([]u8)body))))
	}
	size := transmute([4]u8)side
	append(&b, "\x89PNG\r\n\x1a\n")
	chunk(&b, strings.concatenate({"IHDR", string(size[:]), string(size[:]), "\x08\x00\x00\x00\x01"}, context.temp_allocator))
	chunk(&b, "IDAT\x78\x9c\x63\x60\x00\x00\x00\x02\x00\x01")
	chunk(&b, "IEND")
	return b[:]
}

@(test)
a_still_that_claims_too_many_pixels_is_refused :: proc(t: ^testing.T) {
	defer decoder_thread_end()
	small, small_ok := decode_still(packbits_tiff(100), 64)
	testing.expect(t, small_ok)
	bitmap_destroy(&small)
	for data in ([][]u8{packbits_tiff(20_000), packbits_tiff(max(u32le)), interlaced_png(5000)}) {
		_, ok := decode_still(data, 64)
		testing.expect(t, !ok)
		_, sampled := sample_frames(data)
		testing.expect(t, !sampled)
		_, err := decode_animation(data, 64)
		testing.expect(t, err == .Not_Animated || err == .Undecodable)
	}
	facts, known := read_facts(interlaced_png(5000))
	testing.expect(t, known)
	testing.expect_value(t, facts.width, 5000)
}

@(test)
an_icon_with_thousands_of_pictures_is_refused :: proc(t: ^testing.T) {
	defer decoder_thread_end()
	crowded := make([]u8, 6 + 16 * 60_000, context.temp_allocator)
	copy(crowded, []u8{0, 0, 1, 0, 0x60, 0xea})
	for data in ([][]u8{crowded, crowded[:4]}) {
		_, ok := decode_still(data, 64)
		testing.expect(t, !ok)
		_, known := read_facts(data)
		testing.expect(t, !known)
	}
}

@(test)
one_animated_webp_frame_on_a_huge_canvas_is_refused :: proc(t: ^testing.T) {
	PIXEL :: "\x56\x50\x38\x4c\x14\x00\x00\x00\x2f\x00\x00\x00\x00\x07\x50\x81\x54\x08\x20\x00\x0a\x9a\xfe\xc7\x88\x88\xfe\x07"
	data := "RIFF\x58\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x12\x00\x00\x00\xfe\x3f\x00\xfe\x3f\x00ANIM\x06\x00\x00\x00\x00\x00\x00\x00\x00\x00ANMF\x2c\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x32\x00\x00\x00" + PIXEL
	bytes := transmute([]u8)data
	facts, known := read_facts(bytes)
	testing.expect(t, known)
	testing.expect_value(t, facts.width, 16383)
	_, ok := decode_still(bytes, 64)
	testing.expect(t, !ok)
	_, err := decode_animation(bytes, 64)
	testing.expect_value(t, err, Animation_Error.Undecodable)
}
