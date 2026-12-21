#+build windows
package sys

import "base:runtime"
import win "core:sys/windows"

foreign import ole32 "system:Ole32.lib"

VT_BOOL :: 11
VT_UI1 :: 17
VT_UI2 :: 18
VT_UI4 :: 19
VT_UI8 :: 21
VT_VECTOR :: 0x1000

PROPVARIANT :: struct {
	vt:        u16,
	reserved1: u16,
	reserved2: u16,
	reserved3: u16,
	using value: struct #raw_union {
		bVal:    u8,
		uiVal:   u16,
		ulVal:   u32,
		uhVal:   u64,
		boolVal: i16,
		pszVal:  cstring,
		pwszVal: win.LPWSTR,
		caub:    struct {
			cElems: u32,
			pElems: [^]u8,
		},
	},
}


WINCODEC_ERR_STREAMWRITE :: win.HRESULT(0x88982F71 - 0x1_0000_0000)

WICDecodeMetadataCacheOnDemand :: 0
WICDecodeMetadataCacheOnLoad :: 1


WICBitmapEncoderNoCache :: 2

WICBitmapDitherTypeNone :: 0
WICBitmapDitherTypeErrorDiffusion :: 8

WICBitmapPaletteTypeCustom :: 0

WICBitmapInterpolationModeFant :: 3

WICBitmapTransformRotate0 :: 0
WICBitmapTransformRotate90 :: 1
WICBitmapTransformRotate180 :: 2
WICBitmapTransformRotate270 :: 3
WICBitmapTransformFlipHorizontal :: 8
WICBitmapTransformFlipVertical :: 16


WICRect :: struct {
	X, Y, Width, Height: i32,
}

@(rodata) CLSID_WICImagingFactory := win.GUID{0x317d06e8, 0x5f24, 0x433d, {0xbd, 0xf7, 0x79, 0xce, 0x68, 0xd8, 0xab, 0xc2}}
@(rodata) GUID_ContainerFormatGif := win.GUID{0x1f8a5601, 0x7d4d, 0x4cbd, {0x9c, 0x82, 0x1b, 0xc8, 0xd4, 0xee, 0xb9, 0xa5}}
@(rodata) GUID_ContainerFormatPng := win.GUID{0x1b7cfaf4, 0x713f, 0x473c, {0xbb, 0xcd, 0x61, 0x37, 0x42, 0x5f, 0xae, 0xaf}}
@(rodata) GUID_ContainerFormatJpeg := win.GUID{0x19e4a5aa, 0x5662, 0x4fc5, {0xa0, 0xc0, 0x17, 0x58, 0x02, 0x8e, 0x10, 0x57}}
@(rodata) GUID_ContainerFormatBmp := win.GUID{0x0af1d87e, 0xfcfe, 0x4188, {0xbd, 0xeb, 0xa7, 0x90, 0x64, 0x71, 0xcb, 0xe3}}
@(rodata) GUID_WICPixelFormat8bppIndexed := win.GUID{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x04}}
@(rodata) GUID_WICPixelFormat24bppBGR := win.GUID{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0c}}
@(rodata) GUID_WICPixelFormat32bppBGR := win.GUID{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0e}}
@(rodata) GUID_WICPixelFormat32bppBGRA := win.GUID{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f}}
@(rodata) GUID_WICPixelFormat32bppPBGRA := win.GUID{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x10}}
@(rodata) GUID_WICPixelFormat32bppPRGBA := win.GUID{0x3cc4a650, 0xa527, 0x4d37, {0xa9, 0x16, 0x31, 0x42, 0xc7, 0xeb, 0xed, 0xba}}
@(rodata) GUID_ContainerFormatTiff := win.GUID{0x163bcc30, 0xe2e9, 0x4f0b, {0x96, 0x1d, 0xa3, 0xe9, 0xfd, 0xb7, 0x88, 0xa3}}

@(rodata) IID_IWICImagingFactory := win.GUID{0xec5ec8a9, 0xc395, 0x4314, {0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70}}
@(rodata) IID_IWICBitmapSource := win.GUID{0x00000120, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}}
@(rodata) IID_IWICBitmap := win.GUID{0x00000121, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}}
@(rodata) IID_IWICBitmapLock := win.GUID{0x00000123, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}}
@(rodata) IID_IWICPalette := win.GUID{0x00000040, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}}
@(rodata) IID_IWICFormatConverter := win.GUID{0x00000301, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}}
@(rodata) IID_IWICBitmapScaler := win.GUID{0x00000302, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}}
@(rodata) IID_IWICBitmapFlipRotator := win.GUID{0x5009834f, 0x2d6a, 0x41ce, {0x9e, 0x1b, 0x17, 0xc5, 0xaf, 0xf7, 0xa7, 0x82}}
@(rodata) IID_IWICBitmapEncoder := win.GUID{0x00000103, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}}
@(rodata) IID_IWICBitmapFrameEncode := win.GUID{0x00000105, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}}
@(rodata) IID_IWICBitmapDecoder := win.GUID{0x9edde9e7, 0x8dee, 0x47ea, {0x99, 0xdf, 0xe6, 0xfa, 0xf2, 0xed, 0x44, 0xbf}}
@(rodata) IID_IWICBitmapFrameDecode := win.GUID{0x3b16811b, 0x6a43, 0x4ec9, {0xa8, 0x13, 0x3d, 0x93, 0x0c, 0x13, 0xb9, 0x40}}
@(rodata) IID_IWICMetadataQueryReader := win.GUID{0x30989668, 0xe1c9, 0x4597, {0xb3, 0x95, 0x45, 0x8e, 0xed, 0xb8, 0x08, 0xdf}}
@(rodata) IID_IWICMetadataQueryWriter := win.GUID{0xa721791a, 0x0def, 0x4d06, {0xbd, 0x91, 0x21, 0x18, 0xbf, 0x1d, 0xb1, 0x0b}}
@(rodata) IID_IWICStream := win.GUID{0x135ff860, 0x22b7, 0x4ddf, {0xb0, 0xf6, 0x21, 0x8f, 0x4f, 0x29, 0x9a, 0x43}}

IWICBitmapSource :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IWICBitmapSource_VTable,
}
IWICBitmapSource_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	GetSize:        proc "system" (this: ^IWICBitmapSource, width, height: ^u32) -> win.HRESULT,
	GetPixelFormat: proc "system" (this: ^IWICBitmapSource, format: ^win.GUID) -> win.HRESULT,
	GetResolution:  proc "system" (this: ^IWICBitmapSource, dpi_x, dpi_y: ^f64) -> win.HRESULT,
	CopyPalette:    proc "system" (this: ^IWICBitmapSource, palette: ^IWICPalette) -> win.HRESULT,
	CopyPixels:     proc "system" (this: ^IWICBitmapSource, rect: ^WICRect, stride: u32, buffer_size: u32, buffer: [^]u8) -> win.HRESULT,
}

IWICBitmapLock :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IWICBitmapLock_VTable,
}
IWICBitmapLock_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	GetSize:        proc "system" (this: ^IWICBitmapLock, width, height: ^u32) -> win.HRESULT,
	GetStride:      proc "system" (this: ^IWICBitmapLock, stride: ^u32) -> win.HRESULT,
	GetDataPointer: proc "system" (this: ^IWICBitmapLock, size: ^u32, data: ^[^]u8) -> win.HRESULT,
	GetPixelFormat: proc "system" (this: ^IWICBitmapLock, format: ^win.GUID) -> win.HRESULT,
}

IWICBitmap :: struct #raw_union {
	#subtype source: IWICBitmapSource,
	using vtable:    ^IWICBitmap_VTable,
}
IWICBitmap_VTable :: struct {
	using source_vtable: IWICBitmapSource_VTable,
	Lock:          proc "system" (this: ^IWICBitmap, rect: ^WICRect, flags: u32, lock: ^^IWICBitmapLock) -> win.HRESULT,
	SetPalette:    proc "system" (this: ^IWICBitmap, palette: ^IWICPalette) -> win.HRESULT,
	SetResolution: proc "system" (this: ^IWICBitmap, dpi_x, dpi_y: f64) -> win.HRESULT,
}

IWICPalette :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IWICPalette_VTable,
}
IWICPalette_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	InitializePredefined:  proc "system" (this: ^IWICPalette, palette_type: u32, add_transparent: win.BOOL) -> win.HRESULT,
	InitializeCustom:      proc "system" (this: ^IWICPalette, colors: [^]u32, count: u32) -> win.HRESULT,
	InitializeFromBitmap:  proc "system" (this: ^IWICPalette, source: ^IWICBitmapSource, count: u32, add_transparent: win.BOOL) -> win.HRESULT,
	InitializeFromPalette: proc "system" (this: ^IWICPalette, palette: ^IWICPalette) -> win.HRESULT,
	GetType:               proc "system" (this: ^IWICPalette, palette_type: ^u32) -> win.HRESULT,
	GetColorCount:         proc "system" (this: ^IWICPalette, count: ^u32) -> win.HRESULT,
	GetColors:             proc "system" (this: ^IWICPalette, capacity: u32, colors: [^]u32, count: ^u32) -> win.HRESULT,
	IsBlackWhite:          proc "system" (this: ^IWICPalette, result: ^win.BOOL) -> win.HRESULT,
	IsGrayscale:           proc "system" (this: ^IWICPalette, result: ^win.BOOL) -> win.HRESULT,
	HasAlpha:              proc "system" (this: ^IWICPalette, result: ^win.BOOL) -> win.HRESULT,
}

IWICFormatConverter :: struct #raw_union {
	#subtype source: IWICBitmapSource,
	using vtable:    ^IWICFormatConverter_VTable,
}
IWICFormatConverter_VTable :: struct {
	using source_vtable: IWICBitmapSource_VTable,
	Initialize: proc "system" (this: ^IWICFormatConverter, source: ^IWICBitmapSource, format: ^win.GUID, dither: u32, palette: ^IWICPalette, alpha_threshold: f64, palette_type: u32) -> win.HRESULT,
	CanConvert: proc "system" (this: ^IWICFormatConverter, from, to: ^win.GUID, result: ^win.BOOL) -> win.HRESULT,
}

IWICBitmapScaler :: struct #raw_union {
	#subtype source: IWICBitmapSource,
	using vtable:    ^IWICBitmapScaler_VTable,
}
IWICBitmapScaler_VTable :: struct {
	using source_vtable: IWICBitmapSource_VTable,
	Initialize: proc "system" (this: ^IWICBitmapScaler, source: ^IWICBitmapSource, width, height: u32, mode: u32) -> win.HRESULT,
}

IWICBitmapFlipRotator :: struct #raw_union {
	#subtype source: IWICBitmapSource,
	using vtable:    ^IWICBitmapFlipRotator_VTable,
}
IWICBitmapFlipRotator_VTable :: struct {
	using source_vtable: IWICBitmapSource_VTable,
	Initialize: proc "system" (this: ^IWICBitmapFlipRotator, source: ^IWICBitmapSource, options: u32) -> win.HRESULT,
}

IWICMetadataQueryReader :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IWICMetadataQueryReader_VTable,
}
IWICMetadataQueryReader_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	GetContainerFormat: proc "system" (this: ^IWICMetadataQueryReader, format: ^win.GUID) -> win.HRESULT,
	GetLocation:        proc "system" (this: ^IWICMetadataQueryReader, capacity: u32, namespace: win.LPWSTR, length: ^u32) -> win.HRESULT,
	GetMetadataByName:  proc "system" (this: ^IWICMetadataQueryReader, name: win.LPCWSTR, value: ^PROPVARIANT) -> win.HRESULT,
	GetEnumerator:      proc "system" (this: ^IWICMetadataQueryReader, enumerator: ^rawptr) -> win.HRESULT,
}

IWICMetadataQueryWriter :: struct #raw_union {
	#subtype reader: IWICMetadataQueryReader,
	using vtable:    ^IWICMetadataQueryWriter_VTable,
}
IWICMetadataQueryWriter_VTable :: struct {
	using reader_vtable: IWICMetadataQueryReader_VTable,
	SetMetadataByName:    proc "system" (this: ^IWICMetadataQueryWriter, name: win.LPCWSTR, value: ^PROPVARIANT) -> win.HRESULT,
	RemoveMetadataByName: proc "system" (this: ^IWICMetadataQueryWriter, name: win.LPCWSTR) -> win.HRESULT,
}

IWICBitmapFrameEncode :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IWICBitmapFrameEncode_VTable,
}
IWICBitmapFrameEncode_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	Initialize:             proc "system" (this: ^IWICBitmapFrameEncode, options: rawptr) -> win.HRESULT,
	SetSize:                proc "system" (this: ^IWICBitmapFrameEncode, width, height: u32) -> win.HRESULT,
	SetResolution:          proc "system" (this: ^IWICBitmapFrameEncode, dpi_x, dpi_y: f64) -> win.HRESULT,
	SetPixelFormat:         proc "system" (this: ^IWICBitmapFrameEncode, format: ^win.GUID) -> win.HRESULT,
	SetColorContexts:       proc "system" (this: ^IWICBitmapFrameEncode, count: u32, contexts: rawptr) -> win.HRESULT,
	SetPalette:             proc "system" (this: ^IWICBitmapFrameEncode, palette: ^IWICPalette) -> win.HRESULT,
	SetThumbnail:           proc "system" (this: ^IWICBitmapFrameEncode, thumbnail: ^IWICBitmapSource) -> win.HRESULT,
	WritePixels:            proc "system" (this: ^IWICBitmapFrameEncode, lines: u32, stride: u32, buffer_size: u32, pixels: [^]u8) -> win.HRESULT,
	WriteSource:            proc "system" (this: ^IWICBitmapFrameEncode, source: ^IWICBitmapSource, rect: ^WICRect) -> win.HRESULT,
	Commit:                 proc "system" (this: ^IWICBitmapFrameEncode) -> win.HRESULT,
	GetMetadataQueryWriter: proc "system" (this: ^IWICBitmapFrameEncode, writer: ^^IWICMetadataQueryWriter) -> win.HRESULT,
}

IWICBitmapEncoder :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IWICBitmapEncoder_VTable,
}
IWICBitmapEncoder_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	Initialize:             proc "system" (this: ^IWICBitmapEncoder, stream: ^win.IStream, cache: u32) -> win.HRESULT,
	GetContainerFormat:     proc "system" (this: ^IWICBitmapEncoder, format: ^win.GUID) -> win.HRESULT,
	GetEncoderInfo:         proc "system" (this: ^IWICBitmapEncoder, info: ^rawptr) -> win.HRESULT,
	SetColorContexts:       proc "system" (this: ^IWICBitmapEncoder, count: u32, contexts: rawptr) -> win.HRESULT,
	SetPalette:             proc "system" (this: ^IWICBitmapEncoder, palette: ^IWICPalette) -> win.HRESULT,
	SetThumbnail:           proc "system" (this: ^IWICBitmapEncoder, thumbnail: ^IWICBitmapSource) -> win.HRESULT,
	SetPreview:             proc "system" (this: ^IWICBitmapEncoder, preview: ^IWICBitmapSource) -> win.HRESULT,
	CreateNewFrame:         proc "system" (this: ^IWICBitmapEncoder, frame: ^^IWICBitmapFrameEncode, options: ^rawptr) -> win.HRESULT,
	Commit:                 proc "system" (this: ^IWICBitmapEncoder) -> win.HRESULT,
	GetMetadataQueryWriter: proc "system" (this: ^IWICBitmapEncoder, writer: ^^IWICMetadataQueryWriter) -> win.HRESULT,
}

IWICBitmapFrameDecode :: struct #raw_union {
	#subtype source: IWICBitmapSource,
	using vtable:    ^IWICBitmapFrameDecode_VTable,
}
IWICBitmapFrameDecode_VTable :: struct {
	using source_vtable: IWICBitmapSource_VTable,
	GetMetadataQueryReader: proc "system" (this: ^IWICBitmapFrameDecode, reader: ^^IWICMetadataQueryReader) -> win.HRESULT,
	GetColorContexts:       proc "system" (this: ^IWICBitmapFrameDecode, capacity: u32, contexts: rawptr, count: ^u32) -> win.HRESULT,
	GetThumbnail:           proc "system" (this: ^IWICBitmapFrameDecode, thumbnail: ^^IWICBitmapSource) -> win.HRESULT,
}

IWICBitmapDecoder :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IWICBitmapDecoder_VTable,
}
IWICBitmapDecoder_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	QueryCapability:        proc "system" (this: ^IWICBitmapDecoder, stream: ^win.IStream, capability: ^u32) -> win.HRESULT,
	Initialize:             proc "system" (this: ^IWICBitmapDecoder, stream: ^win.IStream, options: u32) -> win.HRESULT,
	GetContainerFormat:     proc "system" (this: ^IWICBitmapDecoder, format: ^win.GUID) -> win.HRESULT,
	GetDecoderInfo:         proc "system" (this: ^IWICBitmapDecoder, info: ^rawptr) -> win.HRESULT,
	CopyPalette:            proc "system" (this: ^IWICBitmapDecoder, palette: ^IWICPalette) -> win.HRESULT,
	GetMetadataQueryReader: proc "system" (this: ^IWICBitmapDecoder, reader: ^^IWICMetadataQueryReader) -> win.HRESULT,
	GetPreview:             proc "system" (this: ^IWICBitmapDecoder, preview: ^^IWICBitmapSource) -> win.HRESULT,
	GetColorContexts:       proc "system" (this: ^IWICBitmapDecoder, capacity: u32, contexts: rawptr, count: ^u32) -> win.HRESULT,
	GetThumbnail:           proc "system" (this: ^IWICBitmapDecoder, thumbnail: ^^IWICBitmapSource) -> win.HRESULT,
	GetFrameCount:          proc "system" (this: ^IWICBitmapDecoder, count: ^u32) -> win.HRESULT,
	GetFrame:               proc "system" (this: ^IWICBitmapDecoder, index: u32, frame: ^^IWICBitmapFrameDecode) -> win.HRESULT,
}

IWICStream :: struct #raw_union {
	#subtype istream: win.IStream,
	using vtable:     ^IWICStream_VTable,
}
IWICStream_VTable :: struct {
	using istream_vtable: win.IStreamVtbl,
	InitializeFromIStream:       proc "system" (this: ^IWICStream, stream: ^win.IStream) -> win.HRESULT,
	InitializeFromFilename:      proc "system" (this: ^IWICStream, file_name: win.LPCWSTR, access: u32) -> win.HRESULT,
	InitializeFromMemory:        proc "system" (this: ^IWICStream, buffer: [^]u8, size: u32) -> win.HRESULT,
	InitializeFromIStreamRegion: proc "system" (this: ^IWICStream, stream: ^win.IStream, offset: win.ULARGE_INTEGER, max_size: win.ULARGE_INTEGER) -> win.HRESULT,
}

IWICImagingFactory :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IWICImagingFactory_VTable,
}
IWICImagingFactory_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	CreateDecoderFromFilename:                proc "system" (this: ^IWICImagingFactory, file_name: win.LPCWSTR, vendor: ^win.GUID, access: u32, options: u32, decoder: ^^IWICBitmapDecoder) -> win.HRESULT,
	CreateDecoderFromStream:                  proc "system" (this: ^IWICImagingFactory, stream: ^win.IStream, vendor: ^win.GUID, options: u32, decoder: ^^IWICBitmapDecoder) -> win.HRESULT,
	CreateDecoderFromFileHandle:              proc "system" (this: ^IWICImagingFactory, file: uintptr, vendor: ^win.GUID, options: u32, decoder: ^^IWICBitmapDecoder) -> win.HRESULT,
	CreateComponentInfo:                      proc "system" (this: ^IWICImagingFactory, clsid: ^win.GUID, info: ^rawptr) -> win.HRESULT,
	CreateDecoder:                            proc "system" (this: ^IWICImagingFactory, container: ^win.GUID, vendor: ^win.GUID, decoder: ^^IWICBitmapDecoder) -> win.HRESULT,
	CreateEncoder:                            proc "system" (this: ^IWICImagingFactory, container: ^win.GUID, vendor: ^win.GUID, encoder: ^^IWICBitmapEncoder) -> win.HRESULT,
	CreatePalette:                            proc "system" (this: ^IWICImagingFactory, palette: ^^IWICPalette) -> win.HRESULT,
	CreateFormatConverter:                    proc "system" (this: ^IWICImagingFactory, converter: ^^IWICFormatConverter) -> win.HRESULT,
	CreateBitmapScaler:                       proc "system" (this: ^IWICImagingFactory, scaler: ^^IWICBitmapScaler) -> win.HRESULT,
	CreateBitmapClipper:                      proc "system" (this: ^IWICImagingFactory, clipper: ^rawptr) -> win.HRESULT,
	CreateBitmapFlipRotator:                  proc "system" (this: ^IWICImagingFactory, rotator: ^^IWICBitmapFlipRotator) -> win.HRESULT,
	CreateStream:                             proc "system" (this: ^IWICImagingFactory, stream: ^^IWICStream) -> win.HRESULT,
	CreateColorContext:                       proc "system" (this: ^IWICImagingFactory, color_context: ^rawptr) -> win.HRESULT,
	CreateColorTransformer:                   proc "system" (this: ^IWICImagingFactory, transformer: ^rawptr) -> win.HRESULT,
	CreateBitmap:                             proc "system" (this: ^IWICImagingFactory, width, height: u32, format: ^win.GUID, cache: u32, bitmap: ^^IWICBitmap) -> win.HRESULT,
	CreateBitmapFromSource:                   proc "system" (this: ^IWICImagingFactory, source: ^IWICBitmapSource, cache: u32, bitmap: ^^IWICBitmap) -> win.HRESULT,
	CreateBitmapFromSourceRect:               proc "system" (this: ^IWICImagingFactory, source: ^IWICBitmapSource, x, y, width, height: u32, bitmap: ^^IWICBitmap) -> win.HRESULT,
	CreateBitmapFromMemory:                   proc "system" (this: ^IWICImagingFactory, width, height: u32, format: ^win.GUID, stride: u32, buffer_size: u32, buffer: [^]u8, bitmap: ^^IWICBitmap) -> win.HRESULT,
	CreateBitmapFromHBITMAP:                  proc "system" (this: ^IWICImagingFactory, hbitmap: win.HBITMAP, hpalette: win.HANDLE, alpha: u32, bitmap: ^^IWICBitmap) -> win.HRESULT,
	CreateBitmapFromHICON:                    proc "system" (this: ^IWICImagingFactory, hicon: win.HICON, bitmap: ^^IWICBitmap) -> win.HRESULT,
	CreateComponentEnumerator:                proc "system" (this: ^IWICImagingFactory, types: u32, options: u32, enumerator: ^rawptr) -> win.HRESULT,
	CreateFastMetadataEncoderFromDecoder:     proc "system" (this: ^IWICImagingFactory, decoder: ^IWICBitmapDecoder, encoder: ^rawptr) -> win.HRESULT,
	CreateFastMetadataEncoderFromFrameDecode: proc "system" (this: ^IWICImagingFactory, frame: ^IWICBitmapFrameDecode, encoder: ^rawptr) -> win.HRESULT,
	CreateQueryWriter:                        proc "system" (this: ^IWICImagingFactory, format: ^win.GUID, vendor: ^win.GUID, writer: ^^IWICMetadataQueryWriter) -> win.HRESULT,
	CreateQueryWriterFromReader:              proc "system" (this: ^IWICImagingFactory, reader: ^IWICMetadataQueryReader, vendor: ^win.GUID, writer: ^^IWICMetadataQueryWriter) -> win.HRESULT,
}

@(private = "file")
@(default_calling_convention = "system")
foreign ole32 {
	@(link_name = "CreateStreamOnHGlobal")
	create_stream_on_hglobal :: proc(hglobal: win.HGLOBAL, delete_on_release: win.BOOL, stream: ^^win.IStream) -> win.HRESULT ---
}

wic_factory_create :: proc "system" () -> (factory: ^IWICImagingFactory, hr: win.HRESULT) {
	hr = win.CoCreateInstance(&CLSID_WICImagingFactory, nil, win.CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, cast(^win.LPVOID)&factory)
	return
}

wic_memory_stream :: proc "system" () -> (stream: ^win.IStream, hr: win.HRESULT) {
	hr = create_stream_on_hglobal(nil, true, &stream)
	return
}

wic_stream_bytes :: proc(stream: ^win.IStream, allocator := context.allocator) -> (bytes: []u8, ok: bool) {
	STREAM_SEEK_SET :: 0
	STREAM_SEEK_END :: 2
	end: win.ULARGE_INTEGER
	if win.FAILED(stream->Seek(0, STREAM_SEEK_END, &end)) || win.FAILED(stream->Seek(0, STREAM_SEEK_SET, nil)) {
		return
	}
	out, err := make([]u8, int(end), allocator)
	if err != nil {
		return
	}
	total := 0
	for total < len(out) {
		got: u32
		hr := stream->Read(raw_data(out[total:]), u32(min(len(out) - total, 1 << 30)), &got)
		if win.FAILED(hr) || got == 0 {
			delete(out, allocator)
			return
		}
		total += int(got)
	}
	return out, true
}

wic_set_u16 :: proc "system" (writer: ^IWICMetadataQueryWriter, name: win.LPCWSTR, value: u16) -> win.HRESULT {
	variant := PROPVARIANT{vt = VT_UI2}
	variant.uiVal = value
	return writer->SetMetadataByName(name, &variant)
}

wic_set_bytes :: proc "system" (writer: ^IWICMetadataQueryWriter, name: win.LPCWSTR, bytes: []u8) -> win.HRESULT {
	variant := PROPVARIANT{vt = VT_UI1 | VT_VECTOR}
	variant.caub.cElems = u32(len(bytes))
	variant.caub.pElems = raw_data(bytes)
	return writer->SetMetadataByName(name, &variant)
}

wic_get_uint :: proc "system" (reader: ^IWICMetadataQueryReader, name: win.LPCWSTR) -> (value: u64, ok: bool) {
	variant: PROPVARIANT
	if win.FAILED(reader->GetMetadataByName(name, &variant)) {
		return
	}
	defer win.PropVariantClear(cast(^win.PROPVARIANT)&variant)
	switch variant.vt {
	case VT_UI1:
		return u64(variant.bVal), true
	case VT_UI2:
		return u64(variant.uiVal), true
	case VT_UI4:
		return u64(variant.ulVal), true
	case VT_UI8:
		return variant.uhVal, true
	case VT_BOOL:
		return variant.boolVal != 0 ? 1 : 0, true
	}
	return
}

wic_get_bytes :: proc(reader: ^IWICMetadataQueryReader, name: win.LPCWSTR, allocator := context.allocator) -> (bytes: []u8, ok: bool) {
	variant: PROPVARIANT
	if win.FAILED(reader->GetMetadataByName(name, &variant)) {
		return
	}
	defer win.PropVariantClear(cast(^win.PROPVARIANT)&variant)
	if variant.vt != VT_UI1 | VT_VECTOR {
		return
	}
	out, err := make([]u8, int(variant.caub.cElems), allocator)
	if err != nil {
		return
	}
	runtime.mem_copy_non_overlapping(raw_data(out), variant.caub.pElems, len(out))
	return out, true
}
