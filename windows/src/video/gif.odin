#+build windows
package video

import win "core:sys/windows"

import sys "../sys"

Gif_Encoder :: struct {
	factory: ^sys.IWICImagingFactory,
	stream:  ^win.IStream,
	encoder: ^sys.IWICBitmapEncoder,
	width:   int,
	height:  int,
	frames:  int,
}

NETSCAPE_APPLICATION := [11]u8{'N', 'E', 'T', 'S', 'C', 'A', 'P', 'E', '2', '.', '0'}
LOOP_FOREVER := [5]u8{3, 1, 0, 0, 0}

gif_open :: proc(gif: ^Gif_Encoder, width, height: int) -> bool {
	gif.width, gif.height = width, height
	hr: win.HRESULT
	if gif.factory, hr = sys.wic_factory_create(); win.FAILED(hr) {
		return false
	}
	if gif.stream, hr = sys.wic_memory_stream(); win.FAILED(hr) {
		return false
	}
	if win.FAILED(gif.factory->CreateEncoder(&sys.GUID_ContainerFormatGif, nil, &gif.encoder)) {
		return false
	}
	if win.FAILED(gif.encoder->Initialize(gif.stream, sys.WICBitmapEncoderNoCache)) {
		return false
	}
	metadata: ^sys.IWICMetadataQueryWriter
	if win.FAILED(gif.encoder->GetMetadataQueryWriter(&metadata)) {
		return false
	}
	defer release(metadata)
	return(
		win.SUCCEEDED(sys.wic_set_bytes(metadata, win.L("/appext/application"), NETSCAPE_APPLICATION[:])) &&
		win.SUCCEEDED(sys.wic_set_bytes(metadata, win.L("/appext/data"), LOOP_FOREVER[:])) &&
		win.SUCCEEDED(sys.wic_set_u16(metadata, win.L("/logscrdesc/Width"), u16(width))) &&
		win.SUCCEEDED(sys.wic_set_u16(metadata, win.L("/logscrdesc/Height"), u16(height))) \
	)
}

gif_add_repeated :: proc(gif: ^Gif_Encoder, pixels: []u8, times: int) -> bool {
	for _ in 0 ..< times {
		if !gif_add(gif, pixels) {
			return false
		}
	}
	return true
}

gif_add :: proc(gif: ^Gif_Encoder, pixels: []u8) -> bool {
	bitmap: ^sys.IWICBitmap
	if win.FAILED(gif.factory->CreateBitmapFromMemory(u32(gif.width), u32(gif.height), &sys.GUID_WICPixelFormat32bppBGR, u32(gif.width * 4), u32(len(pixels)), raw_data(pixels), &bitmap)) {
		return false
	}
	defer release(bitmap)

	palette: ^sys.IWICPalette
	if win.FAILED(gif.factory->CreatePalette(&palette)) {
		return false
	}
	defer release(palette)
	if win.FAILED(palette->InitializeFromBitmap(bitmap, 256, false)) {
		return false
	}

	indexed: ^sys.IWICFormatConverter
	if win.FAILED(gif.factory->CreateFormatConverter(&indexed)) {
		return false
	}
	defer release(indexed)
	if win.FAILED(indexed->Initialize(bitmap, &sys.GUID_WICPixelFormat8bppIndexed, sys.WICBitmapDitherTypeErrorDiffusion, palette, 0, sys.WICBitmapPaletteTypeCustom)) {
		return false
	}

	frame: ^sys.IWICBitmapFrameEncode
	options: ^win.IUnknown
	if win.FAILED(gif.encoder->CreateNewFrame(&frame, cast(^rawptr)&options)) {
		return false
	}
	defer release(frame)
	defer release(options)
	format := sys.GUID_WICPixelFormat8bppIndexed
	if win.FAILED(frame->Initialize(options)) || win.FAILED(frame->SetSize(u32(gif.width), u32(gif.height))) || win.FAILED(frame->SetPixelFormat(&format)) || win.FAILED(frame->SetPalette(palette)) {
		return false
	}

	metadata: ^sys.IWICMetadataQueryWriter
	if win.FAILED(frame->GetMetadataQueryWriter(&metadata)) {
		return false
	}
	defer release(metadata)
	if win.FAILED(sys.wic_set_u16(metadata, win.L("/grctlext/Delay"), frame_delay(gif.frames))) {
		return false
	}

	if win.FAILED(frame->WriteSource(indexed, nil)) || win.FAILED(frame->Commit()) {
		return false
	}
	gif.frames += 1
	return true
}

gif_finish :: proc(gif: ^Gif_Encoder, allocator := context.allocator) -> (bytes: []u8, ok: bool) {
	if win.FAILED(gif.encoder->Commit()) {
		return
	}
	return sys.wic_stream_bytes(gif.stream, allocator)
}

gif_close :: proc(gif: ^Gif_Encoder) {
	release(gif.encoder)
	release(gif.stream)
	release(gif.factory)
	gif^ = {}
}
