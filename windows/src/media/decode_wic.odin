#+build windows
package media

import "core:math"
import "core:mem"
import win "core:sys/windows"

import "../model"
import sys "../sys"

@(thread_local)
thread_factory: ^sys.IWICImagingFactory

@(thread_local)
thread_com: bool

Wic_Image :: struct {
	stream:  ^sys.IWICStream,
	decoder: ^sys.IWICBitmapDecoder,
}

Gif_Frame_Info :: struct {
	rect:        Rect,
	disposal:    Gif_Disposal,
	transparent: Maybe(u8),
}

Gif_Source :: struct {
	image:   Wic_Image,
	infos:   []Gif_Frame_Info,
	canvas:  Gif_Canvas,
	indices: []u8,
}

decoder_thread_begin :: proc() -> bool {
	if thread_factory != nil do return true
	thread_com = win.SUCCEEDED(win.CoInitializeEx(nil, .MULTITHREADED))
	factory, hr := sys.wic_factory_create()
	if win.FAILED(hr) {
		if thread_com do win.CoUninitialize()
		thread_com = false
		return false
	}
	thread_factory = factory
	return true
}

decoder_thread_end :: proc() {
	release(thread_factory)
	thread_factory = nil
	if thread_com do win.CoUninitialize()
	thread_com = false
}

wic_factory :: proc() -> ^sys.IWICImagingFactory {
	if thread_factory == nil do decoder_thread_begin()
	return thread_factory
}

release :: proc "contextless" (object: ^$T) {
	if object != nil do object->Release()
}

wic_open :: proc(image: ^Wic_Image, data: []u8) -> bool {
	factory := wic_factory()
	if factory == nil || len(data) == 0 || len(data) > int(max(u32)) do return false
	if win.FAILED(factory->CreateStream(&image.stream)) do return false
	if win.FAILED(image.stream->InitializeFromMemory(raw_data(data), u32(len(data)))) do return false
	return win.SUCCEEDED(factory->CreateDecoderFromStream(image.stream, nil, sys.WICDecodeMetadataCacheOnDemand, &image.decoder))
}

wic_close :: proc(image: ^Wic_Image) {
	release(image.decoder)
	release(image.stream)
	image^ = {}
}

orientation_transform :: proc(orientation: u64) -> u32 {
	switch orientation {
	case 2:
		return sys.WICBitmapTransformFlipHorizontal
	case 3:
		return sys.WICBitmapTransformRotate180
	case 4:
		return sys.WICBitmapTransformFlipVertical
	case 5:
		return sys.WICBitmapTransformRotate90 | sys.WICBitmapTransformFlipVertical
	case 6:
		return sys.WICBitmapTransformRotate90
	case 7:
		return sys.WICBitmapTransformRotate90 | sys.WICBitmapTransformFlipHorizontal
	case 8:
		return sys.WICBitmapTransformRotate270
	}
	return sys.WICBitmapTransformRotate0
}

wic_orientation :: proc(image: ^Wic_Image, frame: ^sys.IWICBitmapFrameDecode) -> u32 {
	format: win.GUID
	if win.FAILED(image.decoder->GetContainerFormat(&format)) do return sys.WICBitmapTransformRotate0
	query: win.LPCWSTR
	if format == sys.GUID_ContainerFormatJpeg {
		query = win.L("/app1/ifd/{ushort=274}")
	} else if format == sys.GUID_ContainerFormatTiff {
		query = win.L("/ifd/{ushort=274}")
	} else {
		return sys.WICBitmapTransformRotate0
	}
	reader: ^sys.IWICMetadataQueryReader
	if win.FAILED(frame->GetMetadataQueryReader(&reader)) do return sys.WICBitmapTransformRotate0
	defer release(reader)
	value, found := sys.wic_get_uint(reader, query)
	return found ? orientation_transform(value) : sys.WICBitmapTransformRotate0
}

transform_swaps_sides :: proc(transform: u32) -> bool {
	rotation := transform & 3
	return rotation == sys.WICBitmapTransformRotate90 || rotation == sys.WICBitmapTransformRotate270
}

wic_render :: proc(source: ^sys.IWICBitmapSource, transform: u32, max_side: int, allocator := context.allocator) -> (bitmap: Bitmap, ok: bool) {
	factory := wic_factory()
	converter: ^sys.IWICFormatConverter
	if win.FAILED(factory->CreateFormatConverter(&converter)) do return
	defer release(converter)
	if win.FAILED(converter->Initialize(source, &sys.GUID_WICPixelFormat32bppPBGRA, sys.WICBitmapDitherTypeNone, nil, 0, sys.WICBitmapPaletteTypeCustom)) do return
	current: ^sys.IWICBitmapSource = converter

	width, height: u32
	if win.FAILED(current->GetSize(&width, &height)) do return
	scaler: ^sys.IWICBitmapScaler
	defer release(scaler)
	fitted_width, fitted_height := fit_size(int(width), int(height), max_side)
	if fitted_width != int(width) || fitted_height != int(height) {
		if win.FAILED(factory->CreateBitmapScaler(&scaler)) do return
		if win.FAILED(scaler->Initialize(current, u32(fitted_width), u32(fitted_height), sys.WICBitmapInterpolationModeFant)) do return
		current = scaler
	}
	rotator: ^sys.IWICBitmapFlipRotator
	defer release(rotator)
	if transform != sys.WICBitmapTransformRotate0 {
		if win.FAILED(factory->CreateBitmapFlipRotator(&rotator)) do return
		if win.FAILED(rotator->Initialize(current, transform)) do return
		current = rotator
	}
	format: win.GUID
	if win.FAILED(current->GetPixelFormat(&format)) do return
	output: ^sys.IWICFormatConverter
	defer release(output)
	if format != sys.GUID_WICPixelFormat32bppPBGRA {
		if win.FAILED(factory->CreateFormatConverter(&output)) do return
		if win.FAILED(output->Initialize(current, &sys.GUID_WICPixelFormat32bppPBGRA, sys.WICBitmapDitherTypeNone, nil, 0, sys.WICBitmapPaletteTypeCustom)) do return
		current = output
	}
	if win.FAILED(current->GetSize(&width, &height)) do return
	target := bitmap_make(int(width), int(height), allocator) or_return
	if win.FAILED(current->CopyPixels(nil, width * 4, u32(len(target.pixels)), raw_data(target.pixels))) {
		bitmap_destroy(&target, allocator)
		return
	}
	swap_red_blue(target.pixels)
	return target, true
}

@(private = "file")
still_pixels_max :: proc(data: []u8) -> u64 {
	PNG_INTERLACE_AT :: 28
	is_interlaced := sniff(data) == .Png && data[PNG_INTERLACE_AT] != 0
	return is_interlaced || sniff(data) == .Ico ? SLOW_PIXELS_MAX : STILL_PIXELS_MAX
}

wic_decode_still :: proc(data: []u8, max_side: int, allocator := context.allocator) -> (bitmap: Bitmap, ok: bool) {
	image: Wic_Image
	defer wic_close(&image)
	frame := wic_open_still(&image, data) or_return
	defer release(frame)
	width, height: u32
	if win.FAILED(frame->GetSize(&width, &height)) || u64(width) * u64(height) > still_pixels_max(data) do return
	return wic_render(frame, wic_orientation(&image, frame), max_side, allocator)
}

@(private = "file")
wic_open_still :: proc(image: ^Wic_Image, data: []u8) -> (frame: ^sys.IWICBitmapFrameDecode, ok: bool) {
	if sniff(data) == .Ico && (len(data) < 6 || int(data[4]) | int(data[5]) << 8 > ICO_IMAGES_MAX) do return
	wic_open(image, data) or_return
	ok = win.SUCCEEDED(image.decoder->GetFrame(0, &frame))
	return
}

wic_facts :: proc(data: []u8) -> (facts: model.Facts, ok: bool) {
	image: Wic_Image
	defer wic_close(&image)
	frame := wic_open_still(&image, data) or_return
	defer release(frame)
	width, height: u32
	if win.FAILED(frame->GetSize(&width, &height)) do return
	if transform_swaps_sides(wic_orientation(&image, frame)) do width, height = height, width
	return {width = int(width), height = int(height)}, true
}

gif_open :: proc(data: []u8, allocator: mem.Allocator) -> (moving: Moving, ok: bool) {
	source: Gif_Source
	if !wic_open(&source.image, data) {
		wic_close(&source.image)
		return
	}
	screen_width, screen_height: u64
	global: ^sys.IWICMetadataQueryReader
	if win.SUCCEEDED(source.image.decoder->GetMetadataQueryReader(&global)) {
		screen_width, _ = sys.wic_get_uint(global, win.L("/logscrdesc/Width"))
		screen_height, _ = sys.wic_get_uint(global, win.L("/logscrdesc/Height"))
		release(global)
	}

	infos := make([dynamic]Gif_Frame_Info, allocator)
	delays := make([dynamic]f64, allocator)
	for index in 0 ..< u32(MOVING_FRAMES_MAX) {
		info, delay_ms := gif_frame_info(&source, index) or_break
		append(&infos, info)
		append(&delays, delay_seconds(delay_ms))
		moving.work += info.rect.w * info.rect.h
	}
	source.infos = infos[:]
	first := len(infos) > 0 ? infos[0].rect : {}
	moving.width = max(int(screen_width), first.x + first.w)
	moving.height = max(int(screen_height), first.y + first.h)
	moving.delays = delays[:]
	moving.source = source
	moving.allocator = allocator
	if len(infos) == 0 || moving.width == 0 || moving.height == 0 {
		moving_close(&moving)
		return
	}
	return moving, true
}

gif_frame_info :: proc(source: ^Gif_Source, index: u32) -> (info: Gif_Frame_Info, delay_ms: int, ok: bool) {
	frame: ^sys.IWICBitmapFrameDecode
	if win.FAILED(source.image.decoder->GetFrame(index, &frame)) do return
	defer release(frame)
	width, height: u32
	if win.FAILED(frame->GetSize(&width, &height)) || int(width) * int(height) > MOVING_PIXELS_MAX do return
	info.rect = {0, 0, int(width), int(height)}
	reader: ^sys.IWICMetadataQueryReader
	if win.FAILED(frame->GetMetadataQueryReader(&reader)) do return info, 0, true
	defer release(reader)
	left, _ := sys.wic_get_uint(reader, win.L("/imgdesc/Left"))
	top, _ := sys.wic_get_uint(reader, win.L("/imgdesc/Top"))
	disposal, _ := sys.wic_get_uint(reader, win.L("/grctlext/Disposal"))
	delay, _ := sys.wic_get_uint(reader, win.L("/grctlext/Delay"))
	info.rect.x, info.rect.y = int(left), int(top)
	info.disposal = gif_disposal(disposal)
	if flag, _ := sys.wic_get_uint(reader, win.L("/grctlext/TransparencyFlag")); flag != 0 {
		transparent, _ := sys.wic_get_uint(reader, win.L("/grctlext/TransparentColorIndex"))
		info.transparent = u8(transparent)
	}
	return info, int(delay) * 10, true
}

gif_source_close :: proc(source: ^Gif_Source, allocator: mem.Allocator) {
	wic_close(&source.image)
	delete(source.infos, allocator)
	delete(source.indices, allocator)
	delete(source.canvas.saved, allocator)
}

grow :: proc(buffer: ^[]u8, size: int, allocator: mem.Allocator) -> bool {
	if len(buffer^) >= size do return true
	delete(buffer^, allocator)
	fresh, err := make([]u8, size, allocator)
	buffer^ = fresh
	return err == nil
}

gif_source_frame :: proc(source: ^Gif_Source, index: int, allocator: mem.Allocator) -> (dirty: Rect, ok: bool) {
	frame: ^sys.IWICBitmapFrameDecode
	if win.FAILED(source.image.decoder->GetFrame(u32(index), &frame)) do return
	defer release(frame)
	info := source.infos[index]
	format: win.GUID
	if win.FAILED(frame->GetPixelFormat(&format)) || format != sys.GUID_WICPixelFormat8bppIndexed do return
	palette := gif_palette(frame, info) or_return
	count := info.rect.w * info.rect.h
	grow(&source.indices, count, allocator) or_return
	indices := source.indices[:count]
	if win.FAILED(frame->CopyPixels(nil, u32(info.rect.w), u32(count), raw_data(indices))) do return
	return gif_compose(&source.canvas, info.rect, info.disposal, indices, &palette, allocator)
}

gif_palette :: proc(frame: ^sys.IWICBitmapFrameDecode, info: Gif_Frame_Info) -> (table: [256][4]u8, ok: bool) {
	colors: [256]u32
	color_count: u32
	palette: ^sys.IWICPalette
	if win.FAILED(wic_factory()->CreatePalette(&palette)) do return
	defer release(palette)
	if win.SUCCEEDED(frame->CopyPalette(palette)) {
		palette->GetColors(256, raw_data(colors[:]), &color_count)
	}
	for color, i in colors[:color_count] do table[i] = premultiplied(color)
	if index, has := info.transparent.?; has do table[index] = {}
	return table, true
}

premultiplied :: proc(argb: u32) -> [4]u8 {
	a := (argb >> 24) & 0xff
	r := (argb >> 16) & 0xff
	g := (argb >> 8) & 0xff
	b := argb & 0xff
	if a == 255 do return {u8(r), u8(g), u8(b), 255}
	scale :: proc(c, a: u32) -> u8 {
		return u8(math.round(f64(c * a) / 255))
	}
	return {scale(r, a), scale(g, a), scale(b, a), u8(a)}
}
