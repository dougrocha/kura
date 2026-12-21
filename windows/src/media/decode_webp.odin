#+build windows
package media

import "core:c"
import "core:mem"

import sys "../sys"

Webp_Source :: struct {
	data:    []u8,
	dirty:   []Rect,
	decoder: ^sys.WebPAnimDecoder,
}

webp_features :: proc(data: []u8) -> (features: sys.WebPBitstreamFeatures, ok: bool) {
	status := sys.webp_get_features(data, &features)
	return features, status == .OK
}

webp_open :: proc(data: []u8, allocator: mem.Allocator) -> (moving: Moving, ok: bool) {
	demux := sys.webp_demux(data)
	if demux == nil do return
	defer sys.WebPDemuxDelete(demux)
	width := int(sys.WebPDemuxGetI(demux, .CANVAS_WIDTH))
	height := int(sys.WebPDemuxGetI(demux, .CANVAS_HEIGHT))
	count := min(int(sys.WebPDemuxGetI(demux, .FRAME_COUNT)), MOVING_FRAMES_MAX)
	dirty := make([]Rect, count, allocator)
	delays := make([]f64, count, allocator)
	cleared := Rect{0, 0, width, height}
	for index in 0 ..< count {
		iterator: sys.WebPIterator
		sys.WebPDemuxGetFrame(demux, c.int(index + 1), &iterator)
		rect := Rect{int(iterator.x_offset), int(iterator.y_offset), int(iterator.width), int(iterator.height)}
		dirty[index] = rect_union(rect, cleared)
		cleared = iterator.dispose_method == .BACKGROUND ? rect : {}
		delays[index] = delay_seconds(int(iterator.duration))
		sys.WebPDemuxReleaseIterator(&iterator)
	}
	return {
			width = width,
			height = height,
			delays = delays,
			work = width * height * count,
			source = Webp_Source{data = data, dirty = dirty},
			allocator = allocator,
		},
		true
}

webp_source_close :: proc(source: ^Webp_Source, allocator: mem.Allocator) {
	sys.WebPAnimDecoderDelete(source.decoder)
	delete(source.dirty, allocator)
}

webp_source_frame :: proc(source: ^Webp_Source, index: int, canvas: Bitmap) -> (dirty: Rect, ok: bool) {
	buffer: [^]u8
	timestamp: c.int
	if sys.WebPAnimDecoderGetNext(source.decoder, &buffer, &timestamp) == 0 do return
	copy(canvas.pixels, buffer[:len(canvas.pixels)])
	return source.dirty[index], true
}

webp_decode_still :: proc(data: []u8, max_side: int, allocator := context.allocator) -> (bitmap: Bitmap, ok: bool) {
	features := webp_features(data) or_return
	if int(features.width) * int(features.height) > STILL_PIXELS_MAX do return
	target := bitmap_make(fit_size(int(features.width), int(features.height), max_side), allocator) or_return
	config: sys.WebPDecoderConfig
	sys.webp_init_decoder_config(&config)
	if target.width != int(features.width) || target.height != int(features.height) do config.options.use_scaling = 1
	config.options.scaled_width = c.int(target.width)
	config.options.scaled_height = c.int(target.height)
	config.output.colorspace = .rgbA
	config.output.is_external_memory = 1
	config.output.u.RGBA = {
		rgba   = raw_data(target.pixels),
		stride = c.int(target.width * 4),
		size   = c.size_t(len(target.pixels)),
	}
	status := sys.WebPDecode(raw_data(data), c.size_t(len(data)), &config)
	sys.WebPFreeDecBuffer(&config.output)
	if status != .OK {
		bitmap_destroy(&target, allocator)
		return
	}
	return target, true
}
