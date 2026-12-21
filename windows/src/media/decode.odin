#+build windows
package media

import "base:intrinsics"
import "core:mem"
import "core:slice"

import "../model"
import "../sys"

Kind :: enum u8 {
	Unknown,
	Png,
	Jpeg,
	Gif,
	Webp,
	Bmp,
	Tiff,
	Ico,
	Heif,
}

Bitmap :: struct {
	width, height: int,
	pixels:        []u8,
}

Rect :: struct {
	x, y, w, h: int,
}

MIN_DELAY_MS :: 20
DEFAULT_DELAY_MS :: 100
OCR_MAX_SIDE :: 2560
STILL_PIXELS_MAX :: 3 << 26
SLOW_PIXELS_MAX :: 1 << 24
ICO_IMAGES_MAX :: 256
MOVING_PIXELS_MAX :: 1 << 26
MOVING_FRAMES_MAX :: 1 << 14
MOVING_WORK_MAX :: 1 << 34

Moving :: struct {
	width, height: int,
	delays:        []f64,
	work:          int,
	source:        union {
		Gif_Source,
		Webp_Source,
	},
	allocator:     mem.Allocator,
}

Frames :: struct {
	using moving: Moving,
	index:        int,
	canvas:       Bitmap,
	dirty:        Rect,
}

delay_seconds :: proc(milliseconds: int) -> f64 {
	return f64(milliseconds < MIN_DELAY_MS ? DEFAULT_DELAY_MS : milliseconds) / 1000
}

sniff :: proc(data: []u8) -> Kind {
	starts :: proc(data: []u8, at: int, prefix: string) -> bool {
		return len(data) >= at + len(prefix) && string(data[at:at + len(prefix)]) == prefix
	}
	switch {
	case starts(data, 0, "\x89PNG\r\n\x1a\n"):
		return .Png
	case starts(data, 0, "\xff\xd8\xff"):
		return .Jpeg
	case starts(data, 0, "GIF87a"), starts(data, 0, "GIF89a"):
		return .Gif
	case starts(data, 0, "RIFF") && starts(data, 8, "WEBP"):
		return .Webp
	case starts(data, 0, "BM"):
		return .Bmp
	case starts(data, 0, "II*\x00"), starts(data, 0, "MM\x00*"):
		return .Tiff
	case starts(data, 0, "\x00\x00\x01\x00"):
		return .Ico
	case starts(data, 4, "ftyp"):
		for brand in ([?]string{"heic", "heix", "hevc", "hevx", "heim", "heis", "mif1", "msf1", "avif", "avis"}) {
			if starts(data, 8, brand) do return .Heif
		}
	}
	return .Unknown
}

is_moving :: proc(data: []u8) -> bool {
	switch sniff(data) {
	case .Gif:
		return true
	case .Webp:
		features, ok := webp_features(data)
		return ok && features.has_animation != 0
	case .Unknown, .Png, .Jpeg, .Bmp, .Tiff, .Ico, .Heif:
	}
	return false
}

decode_still :: proc(data: []u8, max_side: int, allocator := context.allocator) -> (bitmap: Bitmap, ok: bool) {
	if is_moving(data) do return first_frame(data, max_side, allocator)
	if sniff(data) == .Webp do return webp_decode_still(data, max_side, allocator)
	return wic_decode_still(data, max_side, allocator)
}

read_facts :: proc(data: []u8) -> (facts: model.Facts, ok: bool) {
	if is_moving(data) {
		moving := moving_open(data, context.allocator) or_return
		defer moving_close(&moving)
		facts = {
			width  = moving.width,
			height = moving.height,
		}
		if len(moving.delays) > 1 do facts.duration = total_duration(moving.delays)
		return facts, true
	}
	if sniff(data) == .Webp {
		features := webp_features(data) or_return
		return {width = int(features.width), height = int(features.height)}, true
	}
	return wic_facts(data)
}

total_duration :: proc(delays: []f64) -> (total: f64) {
	for delay in delays do total += delay
	return
}

first_frame :: proc(data: []u8, max_side: int, allocator := context.allocator) -> (bitmap: Bitmap, ok: bool) {
	frames: Frames
	frames_open(&frames, data) or_return
	defer frames_close(&frames)
	frames_next(&frames) or_return
	return downscale_to_fit(frames.canvas, max_side, allocator)
}

moving_open :: proc(data: []u8, allocator: mem.Allocator) -> (moving: Moving, ok: bool) {
	if sniff(data) == .Gif do return gif_open(data, allocator)
	return webp_open(data, allocator)
}

moving_close :: proc(m: ^Moving) {
	switch &source in m.source {
	case Gif_Source:
		gif_source_close(&source, m.allocator)
	case Webp_Source:
		webp_source_close(&source, m.allocator)
	}
	delete(m.delays, m.allocator)
	m^ = {}
}

frames_open :: proc(f: ^Frames, data: []u8, allocator := context.allocator) -> bool {
	if !is_moving(data) do return false
	f^ = {
		moving = moving_open(data, allocator) or_return,
		index  = -1,
	}
	if canvas_open(f) do return true
	frames_close(f)
	return false
}

@(private = "file")
canvas_open :: proc(f: ^Frames) -> bool {
	if f.width * f.height > MOVING_PIXELS_MAX do return false
	f.canvas = bitmap_make(f.width, f.height, f.allocator) or_return
	switch &source in f.source {
	case Gif_Source:
		source.canvas.bitmap = f.canvas
	case Webp_Source:
		source.decoder = sys.webp_anim_decoder_new(source.data, .rgbA)
		return source.decoder != nil
	}
	return true
}

frames_close :: proc(f: ^Frames) {
	bitmap_destroy(&f.canvas, f.allocator)
	moving_close(&f.moving)
	f^ = {}
}

frames_next :: proc(f: ^Frames) -> bool {
	next := f.index + 1
	if next == len(f.delays) do return false
	switch &source in f.source {
	case Gif_Source:
		f.dirty = gif_source_frame(&source, next, f.allocator) or_return
	case Webp_Source:
		f.dirty = webp_source_frame(&source, next, f.canvas) or_return
	}
	f.index = next
	return true
}

raised :: proc(stop: ^bool) -> bool {
	return stop != nil && intrinsics.atomic_load(stop)
}

sample_indices :: proc(count: int) -> (indices: [3]int, n: int) {
	if count <= 0 do return
	for index in ([3]int{0, count / 2, count - 1}) {
		if slice.contains(indices[:n], index) do continue
		indices[n] = index
		n += 1
	}
	return
}

sample_frames :: proc(data: []u8, max_side := OCR_MAX_SIDE, allocator := context.allocator, stop: ^bool = nil) -> (frames: []Bitmap, ok: bool) {
	if !is_moving(data) {
		still := decode_still(data, max_side, allocator) or_return
		frames = make([]Bitmap, 1, allocator)
		frames[0] = still
		return frames, true
	}
	source: Frames
	frames_open(&source, data) or_return
	defer frames_close(&source)
	indices, n := sample_indices(source.work > MOVING_WORK_MAX ? 1 : len(source.delays))
	picked := make([dynamic]Bitmap, 0, n, allocator)
	for index in indices[:n] {
		for source.index < index && !raised(stop) do frames_next(&source) or_break
		if source.index != index do break
		bitmap := downscale_to_fit(source.canvas, max_side, allocator) or_break
		append(&picked, bitmap)
	}
	if len(picked) == 0 {
		delete(picked)
		return nil, false
	}
	return picked[:], true
}

bitmap_make :: proc(width, height: int, allocator := context.allocator) -> (bitmap: Bitmap, ok: bool) {
	pixels, err := make([]u8, width * height * 4, allocator)
	return {width, height, pixels}, err == nil
}

bitmap_destroy :: proc(bitmap: ^Bitmap, allocator := context.allocator) {
	delete(bitmap.pixels, allocator)
	bitmap^ = {}
}

bitmaps_destroy :: proc(bitmaps: []Bitmap, allocator := context.allocator) {
	for &bitmap in bitmaps do bitmap_destroy(&bitmap, allocator)
	delete(bitmaps, allocator)
}

rect_empty :: proc(r: Rect) -> bool {
	return r.w <= 0 || r.h <= 0
}

rect_intersect :: proc(a, b: Rect) -> Rect {
	x0, y0 := max(a.x, b.x), max(a.y, b.y)
	x1, y1 := min(a.x + a.w, b.x + b.w), min(a.y + a.h, b.y + b.h)
	if x1 <= x0 || y1 <= y0 do return {}
	return {x0, y0, x1 - x0, y1 - y0}
}

rect_union :: proc(a, b: Rect) -> Rect {
	if rect_empty(a) do return b
	if rect_empty(b) do return a
	x0, y0 := min(a.x, b.x), min(a.y, b.y)
	x1, y1 := max(a.x + a.w, b.x + b.w), max(a.y + a.h, b.y + b.h)
	return {x0, y0, x1 - x0, y1 - y0}
}
