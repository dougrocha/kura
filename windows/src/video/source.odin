#+build windows
package video

import "core:path/filepath"
import win "core:sys/windows"

import sys "../sys"

Source :: struct {
	reader:   ^sys.IMFSourceReader,
	width:    int,
	height:   int,
	stride:   int,
	duration: i64,
	ended:    bool,
}

Read_Status :: enum {
	Frame,
	End,
	Failed,
}

VIDEO :: sys.MF_SOURCE_READER_FIRST_VIDEO_STREAM

source_open :: proc(source: ^Source, path: string) -> string {
	attributes: ^sys.IMFAttributes
	if win.FAILED(sys.MFCreateAttributes(&attributes, 1)) {
		return ERROR_OPEN
	}
	defer release(attributes)
	attributes->SetUINT32(&sys.MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, 1)

	absolute, absolute_err := filepath.abs(path, context.temp_allocator)
	if absolute_err != nil {
		return ERROR_OPEN
	}
	wide_path := win.utf8_to_wstring(absolute, context.temp_allocator)
	if wide_path == nil || win.FAILED(sys.MFCreateSourceReaderFromURL(wide_path, attributes, &source.reader)) {
		return ERROR_OPEN
	}
	source.reader->SetStreamSelection(sys.MF_SOURCE_READER_ALL_STREAMS, false)
	if win.FAILED(source.reader->SetStreamSelection(VIDEO, true)) {
		return ERROR_NO_PICTURE
	}

	native: ^sys.IMFMediaType
	if win.FAILED(source.reader->GetNativeMediaType(VIDEO, 0, &native)) {
		return ERROR_NO_PICTURE
	}
	defer release(native)

	duration: sys.PROPVARIANT
	if win.FAILED(source.reader->GetPresentationAttribute(sys.MF_SOURCE_READER_MEDIASOURCE, &sys.MF_PD_DURATION, &duration)) || duration.vt != sys.VT_UI8 || duration.uhVal == 0 {
		return ERROR_EMPTY
	}
	source.duration = i64(min(duration.uhVal, u64(max(i64))))

	display_width, display_height, has_size := display_size(native)
	if !has_size {
		return ERROR_NO_FRAMES
	}
	rotation: u32
	native->GetUINT32(&sys.MF_MT_VIDEO_ROTATION, &rotation)
	if rotation == sys.MFVideoRotationFormat_90 || rotation == sys.MFVideoRotationFormat_270 {
		display_width, display_height = display_height, display_width
	}

	width, height := fit_size(display_width, display_height, MAX_SIDE)
	output: ^sys.IMFMediaType
	if win.FAILED(sys.MFCreateMediaType(&output)) {
		return ERROR_NO_FRAMES
	}
	defer release(output)
	output->SetGUID(&sys.MF_MT_MAJOR_TYPE, &sys.MFMediaType_Video)
	output->SetGUID(&sys.MF_MT_SUBTYPE, &sys.MFVideoFormat_RGB32)
	output->SetUINT32(&sys.MF_MT_INTERLACE_MODE, sys.MFVideoInterlace_Progressive)
	sys.mf_set_size(output, &sys.MF_MT_FRAME_SIZE, u32(width), u32(height))
	sys.mf_set_size(output, &sys.MF_MT_PIXEL_ASPECT_RATIO, 1, 1)
	if win.FAILED(source.reader->SetCurrentMediaType(VIDEO, nil, output)) {
		subtype: win.GUID
		native->GetGUID(&sys.MF_MT_SUBTYPE, &subtype)
		if subtype == sys.MFVideoFormat_HEVC || subtype == sys.MFVideoFormat_H265 {
			return ERROR_NEEDS_HEVC
		}
		return ERROR_NO_FRAMES
	}
	if !source_refresh_format(source) || source.width != width || source.height != height {
		return ERROR_NO_FRAMES
	}
	return ""
}

display_size :: proc(native: ^sys.IMFMediaType) -> (width, height: f64, ok: bool) {
	frame_width, frame_height := sys.mf_get_size(native, &sys.MF_MT_FRAME_SIZE) or_return
	width, height = f64(frame_width), f64(frame_height)
	aperture: sys.MFVideoArea
	if win.SUCCEEDED(native->GetBlob(&sys.MF_MT_MINIMUM_DISPLAY_APERTURE, cast([^]u8)&aperture, size_of(aperture), nil)) && aperture.Area.cx > 0 && aperture.Area.cy > 0 {
		width, height = f64(aperture.Area.cx), f64(aperture.Area.cy)
	}
	if numerator, denominator, has_ratio := sys.mf_get_size(native, &sys.MF_MT_PIXEL_ASPECT_RATIO); has_ratio && numerator > 0 && denominator > 0 {
		width = width * f64(numerator) / f64(denominator)
	}
	return width, height, width >= 1 && height >= 1
}

source_refresh_format :: proc(source: ^Source) -> bool {
	current: ^sys.IMFMediaType
	if win.FAILED(source.reader->GetCurrentMediaType(VIDEO, &current)) {
		return false
	}
	defer release(current)
	width, height := sys.mf_get_size(current, &sys.MF_MT_FRAME_SIZE) or_return
	source.width, source.height = int(width), int(height)
	stride: u32
	if win.SUCCEEDED(current->GetUINT32(&sys.MF_MT_DEFAULT_STRIDE, &stride)) {
		source.stride = int(i32(stride))
	} else {
		source.stride = source.width * 4
	}
	return source.width > 0 && source.height > 0
}

source_read :: proc(source: ^Source, pixels: []u8) -> (time: i64, status: Read_Status) {
	for !source.ended {
		flags: u32
		sample: ^sys.IMFSample
		hr := source.reader->ReadSample(VIDEO, 0, nil, &flags, &time, &sample)
		if win.FAILED(hr) || flags & sys.MF_SOURCE_READERF_ERROR != 0 {
			release(sample)
			return 0, .Failed
		}
		if flags & sys.MF_SOURCE_READERF_ENDOFSTREAM != 0 {
			source.ended = true
		}
		if flags & sys.MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED != 0 {
			width, height := source.width, source.height
			if !source_refresh_format(source) || source.width != width || source.height != height {
				release(sample)
				return 0, .Failed
			}
		}
		if sample == nil {
			continue
		}
		copied := copy_sample(source, sample, pixels)
		release(sample)
		return time, copied ? .Frame : .Failed
	}
	return 0, .End
}

copy_sample :: proc(source: ^Source, sample: ^sys.IMFSample, pixels: []u8) -> bool {
	buffer: ^sys.IMFMediaBuffer
	if win.FAILED(sample->ConvertToContiguousBuffer(&buffer)) {
		return false
	}
	defer release(buffer)
	row_bytes := source.width * 4

	surface: ^sys.IMF2DBuffer
	if win.SUCCEEDED(buffer->QueryInterface(&sys.IID_IMF2DBuffer, cast(^rawptr)&surface)) {
		defer release(surface)
		scanline: [^]u8
		pitch: i32
		if win.FAILED(surface->Lock2D(&scanline, &pitch)) {
			return false
		}
		defer surface->Unlock2D()
		copy_rows(pixels, scanline, int(pitch), row_bytes, source.height)
		return true
	}

	data: [^]u8
	length: u32
	if win.FAILED(buffer->Lock(&data, nil, &length)) {
		return false
	}
	defer buffer->Unlock()
	stride := source.stride
	if abs(stride) < row_bytes || int(length) < abs(stride) * source.height {
		return false
	}
	first := data
	if stride < 0 {
		first = data[-stride * (source.height - 1):]
	}
	copy_rows(pixels, first, stride, row_bytes, source.height)
	return true
}

copy_rows :: proc(pixels: []u8, first: [^]u8, pitch: int, row_bytes: int, rows: int) {
	for row in 0 ..< rows {
		line := ([^]u8)(uintptr(first) + uintptr(row * pitch))
		copy(pixels[row * row_bytes:][:row_bytes], line[:row_bytes])
	}
}

source_close :: proc(source: ^Source) {
	release(source.reader)
	source.reader = nil
}

release :: proc "contextless" (object: ^$T) {
	if object != nil {
		object->Release()
	}
}
