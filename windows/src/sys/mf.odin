#+build windows
package sys

import win "core:sys/windows"

foreign import mfplat "system:mfplat.lib"
foreign import mfreadwrite "system:mfreadwrite.lib"

mf_present :: proc() -> bool {
	return win.LoadLibraryW(win.L("mfplat.dll")) != nil && win.LoadLibraryW(win.L("mfreadwrite.dll")) != nil
}

MF_VERSION :: 0x0002_0070
MFSTARTUP_LITE :: 0x1

MF_SOURCE_READER_FIRST_VIDEO_STREAM :: 0xFFFF_FFFC
MF_SOURCE_READER_ALL_STREAMS :: 0xFFFF_FFFE
MF_SOURCE_READER_MEDIASOURCE :: 0xFFFF_FFFF

MF_SOURCE_READERF_ERROR :: 0x1
MF_SOURCE_READERF_ENDOFSTREAM :: 0x2
MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED :: 0x20


MFVideoInterlace_Progressive :: 2

MFVideoRotationFormat_90 :: 90
MFVideoRotationFormat_270 :: 270

@(rodata) MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING := win.GUID{0x0f81da2c, 0xb537, 0x4672, {0xa8, 0xb2, 0xa6, 0x81, 0xb1, 0x73, 0x07, 0xa3}}
@(rodata) MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING := win.GUID{0xfb394f3d, 0xccf1, 0x42ee, {0xbb, 0xb3, 0xf9, 0xb8, 0x45, 0xd5, 0x68, 0x1d}}
@(rodata) MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS := win.GUID{0xa634a91c, 0x822b, 0x41b9, {0xa4, 0x94, 0x4d, 0xe4, 0x64, 0x36, 0x12, 0xb0}}
@(rodata) MF_SINK_WRITER_DISABLE_THROTTLING := win.GUID{0x08b845d8, 0x2b74, 0x4afe, {0x9d, 0x53, 0xbe, 0x16, 0xd2, 0xd5, 0xae, 0x4f}}
@(rodata) MF_TRANSCODE_CONTAINERTYPE := win.GUID{0x150ff23f, 0x4abc, 0x478b, {0xac, 0x4f, 0xe1, 0x91, 0x6f, 0xba, 0x1c, 0xca}}
@(rodata) MFTranscodeContainerType_MPEG4 := win.GUID{0xdc6cd05d, 0xb9d0, 0x40ef, {0xbd, 0x35, 0xfa, 0x62, 0x2c, 0x1a, 0xb2, 0x8a}}

@(rodata) MF_PD_DURATION := win.GUID{0x6c990d33, 0xbb8e, 0x477a, {0x85, 0x98, 0x0d, 0x5d, 0x96, 0xfc, 0xd8, 0x8a}}

@(rodata) MF_MT_MAJOR_TYPE := win.GUID{0x48eba18e, 0xf8c9, 0x4687, {0xbf, 0x11, 0x0a, 0x74, 0xc9, 0xf9, 0x6a, 0x8f}}
@(rodata) MF_MT_SUBTYPE := win.GUID{0xf7e34c9a, 0x42e8, 0x4714, {0xb7, 0x4b, 0xcb, 0x29, 0xd7, 0x2c, 0x35, 0xe5}}
@(rodata) MF_MT_FRAME_SIZE := win.GUID{0x1652c33d, 0xd6b2, 0x4012, {0xb8, 0x34, 0x72, 0x03, 0x08, 0x49, 0xa3, 0x7d}}
@(rodata) MF_MT_FRAME_RATE := win.GUID{0xc459a2e8, 0x3d2c, 0x4e44, {0xb1, 0x32, 0xfe, 0xe5, 0x15, 0x6c, 0x7b, 0xb0}}
@(rodata) MF_MT_PIXEL_ASPECT_RATIO := win.GUID{0xc6376a1e, 0x8d0a, 0x4027, {0xbe, 0x45, 0x6d, 0x9a, 0x0a, 0xd3, 0x9b, 0xb6}}
@(rodata) MF_MT_INTERLACE_MODE := win.GUID{0xe2724bb8, 0xe676, 0x4806, {0xb4, 0xb2, 0xa8, 0xd6, 0xef, 0xb4, 0x4c, 0xcd}}
@(rodata) MF_MT_AVG_BITRATE := win.GUID{0x20332624, 0xfb0d, 0x4d9e, {0xbd, 0x0d, 0xcb, 0xf6, 0x78, 0x6c, 0x10, 0x2e}}
@(rodata) MF_MT_DEFAULT_STRIDE := win.GUID{0x644b4e48, 0x1e02, 0x4516, {0xb0, 0xeb, 0xc0, 0x1c, 0xa9, 0xd4, 0x9a, 0xc6}}
@(rodata) MF_MT_VIDEO_ROTATION := win.GUID{0xc380465d, 0x2271, 0x428c, {0x9b, 0x83, 0xec, 0xea, 0x3b, 0x4a, 0x85, 0xc1}}
@(rodata) MF_MT_MINIMUM_DISPLAY_APERTURE := win.GUID{0xd7388766, 0x18fe, 0x48c6, {0xa1, 0x77, 0xee, 0x89, 0x48, 0x67, 0xc8, 0xc4}}
@(rodata) MF_MT_GEOMETRIC_APERTURE := win.GUID{0x66758743, 0x7e5f, 0x400d, {0x98, 0x0a, 0xaa, 0x85, 0x96, 0xc8, 0x56, 0x96}}
@(rodata) MF_MT_AUDIO_NUM_CHANNELS := win.GUID{0x37e48bf5, 0x645e, 0x4c5b, {0x89, 0xde, 0xad, 0xa9, 0xe2, 0x9b, 0x69, 0x6a}}
@(rodata) MF_MT_AUDIO_SAMPLES_PER_SECOND := win.GUID{0x5faeeae7, 0x0290, 0x4c31, {0x9e, 0x8a, 0xc5, 0x34, 0xf6, 0x8d, 0x9d, 0xba}}
@(rodata) MF_MT_AUDIO_BITS_PER_SAMPLE := win.GUID{0xf2deb57f, 0x40fa, 0x4764, {0xaa, 0x33, 0xed, 0x4f, 0x2d, 0x1f, 0xf6, 0x69}}
@(rodata) MF_MT_AUDIO_AVG_BYTES_PER_SECOND := win.GUID{0x1aab75c8, 0xcfef, 0x451c, {0xab, 0x95, 0xac, 0x03, 0x4b, 0x8e, 0x17, 0x31}}
@(rodata) MF_MT_AUDIO_BLOCK_ALIGNMENT := win.GUID{0x322de230, 0x9eeb, 0x43bd, {0xab, 0x7a, 0xff, 0x41, 0x22, 0x51, 0x54, 0x1d}}

@(rodata) MFMediaType_Video := win.GUID{0x73646976, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
@(rodata) MFMediaType_Audio := win.GUID{0x73647561, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
@(rodata) MFVideoFormat_RGB32 := win.GUID{22, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
@(rodata) MFVideoFormat_NV12 := win.GUID{0x3231564e, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
@(rodata) MFVideoFormat_H264 := win.GUID{0x34363248, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
@(rodata) MFVideoFormat_H265 := win.GUID{0x35363248, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
@(rodata) MFVideoFormat_HEVC := win.GUID{0x43564548, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
@(rodata) MFAudioFormat_PCM := win.GUID{0x0001, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}
@(rodata) MFAudioFormat_AAC := win.GUID{0x1610, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}}

@(rodata) IID_IMFAttributes := win.GUID{0x2cd2d921, 0xc447, 0x44a7, {0xa1, 0x3c, 0x4a, 0xda, 0xbf, 0xc2, 0x47, 0xe3}}
@(rodata) IID_IMFMediaType := win.GUID{0x44ae0fa8, 0xea31, 0x4109, {0x8d, 0x2e, 0x4c, 0xae, 0x49, 0x97, 0xc5, 0x55}}
@(rodata) IID_IMFSample := win.GUID{0xc40a00f2, 0xb93a, 0x4d80, {0xae, 0x8c, 0x5a, 0x1c, 0x63, 0x4f, 0x58, 0xe4}}
@(rodata) IID_IMFMediaBuffer := win.GUID{0x045fa593, 0x8799, 0x42b8, {0xbc, 0x8d, 0x89, 0x68, 0xc6, 0x45, 0x35, 0x07}}
@(rodata) IID_IMF2DBuffer := win.GUID{0x7dc9d5f9, 0x9ed9, 0x44ec, {0x9b, 0xbf, 0x06, 0x00, 0xbb, 0x58, 0x9f, 0xbb}}
@(rodata) IID_IMFSourceReader := win.GUID{0x70ae66f2, 0xc809, 0x4e4f, {0x89, 0x15, 0xbd, 0xcb, 0x40, 0x6b, 0x79, 0x93}}
@(rodata) IID_IMFSinkWriter := win.GUID{0x3137f1cd, 0xfe5e, 0x4805, {0xa5, 0xd8, 0xfb, 0x47, 0x74, 0x48, 0xcb, 0x3d}}

MFOffset :: struct {
	fract: u16,
	value: i16,
}

MFVideoArea :: struct {
	OffsetX: MFOffset,
	OffsetY: MFOffset,
	Area:    win.SIZE,
}

IMFAttributes :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IMFAttributes_VTable,
}
IMFAttributes_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	GetItem:            proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: ^PROPVARIANT) -> win.HRESULT,
	GetItemType:        proc "system" (this: ^IMFAttributes, key: ^win.GUID, type: ^u32) -> win.HRESULT,
	CompareItem:        proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: ^PROPVARIANT, result: ^win.BOOL) -> win.HRESULT,
	Compare:            proc "system" (this: ^IMFAttributes, theirs: ^IMFAttributes, match_type: u32, result: ^win.BOOL) -> win.HRESULT,
	GetUINT32:          proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: ^u32) -> win.HRESULT,
	GetUINT64:          proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: ^u64) -> win.HRESULT,
	GetDouble:          proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: ^f64) -> win.HRESULT,
	GetGUID:            proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: ^win.GUID) -> win.HRESULT,
	GetStringLength:    proc "system" (this: ^IMFAttributes, key: ^win.GUID, length: ^u32) -> win.HRESULT,
	GetString:          proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: win.LPWSTR, capacity: u32, length: ^u32) -> win.HRESULT,
	GetAllocatedString: proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: ^win.LPWSTR, length: ^u32) -> win.HRESULT,
	GetBlobSize:        proc "system" (this: ^IMFAttributes, key: ^win.GUID, size: ^u32) -> win.HRESULT,
	GetBlob:            proc "system" (this: ^IMFAttributes, key: ^win.GUID, buffer: [^]u8, capacity: u32, size: ^u32) -> win.HRESULT,
	GetAllocatedBlob:   proc "system" (this: ^IMFAttributes, key: ^win.GUID, buffer: ^[^]u8, size: ^u32) -> win.HRESULT,
	GetUnknown:         proc "system" (this: ^IMFAttributes, key: ^win.GUID, riid: ^win.GUID, object: ^rawptr) -> win.HRESULT,
	SetItem:            proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: ^PROPVARIANT) -> win.HRESULT,
	DeleteItem:         proc "system" (this: ^IMFAttributes, key: ^win.GUID) -> win.HRESULT,
	DeleteAllItems:     proc "system" (this: ^IMFAttributes) -> win.HRESULT,
	SetUINT32:          proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: u32) -> win.HRESULT,
	SetUINT64:          proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: u64) -> win.HRESULT,
	SetDouble:          proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: f64) -> win.HRESULT,
	SetGUID:            proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: ^win.GUID) -> win.HRESULT,
	SetString:          proc "system" (this: ^IMFAttributes, key: ^win.GUID, value: win.LPCWSTR) -> win.HRESULT,
	SetBlob:            proc "system" (this: ^IMFAttributes, key: ^win.GUID, buffer: [^]u8, size: u32) -> win.HRESULT,
	SetUnknown:         proc "system" (this: ^IMFAttributes, key: ^win.GUID, unknown: ^win.IUnknown) -> win.HRESULT,
	LockStore:          proc "system" (this: ^IMFAttributes) -> win.HRESULT,
	UnlockStore:        proc "system" (this: ^IMFAttributes) -> win.HRESULT,
	GetCount:           proc "system" (this: ^IMFAttributes, count: ^u32) -> win.HRESULT,
	GetItemByIndex:     proc "system" (this: ^IMFAttributes, index: u32, key: ^win.GUID, value: ^PROPVARIANT) -> win.HRESULT,
	CopyAllItems:       proc "system" (this: ^IMFAttributes, dest: ^IMFAttributes) -> win.HRESULT,
}

IMFMediaType :: struct #raw_union {
	#subtype attributes: IMFAttributes,
	using vtable:        ^IMFMediaType_VTable,
}
IMFMediaType_VTable :: struct {
	using attributes_vtable: IMFAttributes_VTable,
	GetMajorType:       proc "system" (this: ^IMFMediaType, major: ^win.GUID) -> win.HRESULT,
	IsCompressedFormat: proc "system" (this: ^IMFMediaType, compressed: ^win.BOOL) -> win.HRESULT,
	IsEqual:            proc "system" (this: ^IMFMediaType, other: ^IMFMediaType, flags: ^u32) -> win.HRESULT,
	GetRepresentation:  proc "system" (this: ^IMFMediaType, representation: win.GUID, data: ^rawptr) -> win.HRESULT,
	FreeRepresentation: proc "system" (this: ^IMFMediaType, representation: win.GUID, data: rawptr) -> win.HRESULT,
}

IMFMediaBuffer :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IMFMediaBuffer_VTable,
}
IMFMediaBuffer_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	Lock:             proc "system" (this: ^IMFMediaBuffer, data: ^[^]u8, max_length: ^u32, current_length: ^u32) -> win.HRESULT,
	Unlock:           proc "system" (this: ^IMFMediaBuffer) -> win.HRESULT,
	GetCurrentLength: proc "system" (this: ^IMFMediaBuffer, length: ^u32) -> win.HRESULT,
	SetCurrentLength: proc "system" (this: ^IMFMediaBuffer, length: u32) -> win.HRESULT,
	GetMaxLength:     proc "system" (this: ^IMFMediaBuffer, length: ^u32) -> win.HRESULT,
}

IMF2DBuffer :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IMF2DBuffer_VTable,
}
IMF2DBuffer_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	Lock2D:               proc "system" (this: ^IMF2DBuffer, scanline0: ^[^]u8, pitch: ^i32) -> win.HRESULT,
	Unlock2D:             proc "system" (this: ^IMF2DBuffer) -> win.HRESULT,
	GetScanline0AndPitch: proc "system" (this: ^IMF2DBuffer, scanline0: ^[^]u8, pitch: ^i32) -> win.HRESULT,
	IsContiguousFormat:   proc "system" (this: ^IMF2DBuffer, contiguous: ^win.BOOL) -> win.HRESULT,
	GetContiguousLength:  proc "system" (this: ^IMF2DBuffer, length: ^u32) -> win.HRESULT,
	ContiguousCopyTo:     proc "system" (this: ^IMF2DBuffer, dest: [^]u8, dest_length: u32) -> win.HRESULT,
	ContiguousCopyFrom:   proc "system" (this: ^IMF2DBuffer, src: [^]u8, src_length: u32) -> win.HRESULT,
}

IMFSample :: struct #raw_union {
	#subtype attributes: IMFAttributes,
	using vtable:        ^IMFSample_VTable,
}
IMFSample_VTable :: struct {
	using attributes_vtable: IMFAttributes_VTable,
	GetSampleFlags:            proc "system" (this: ^IMFSample, flags: ^u32) -> win.HRESULT,
	SetSampleFlags:            proc "system" (this: ^IMFSample, flags: u32) -> win.HRESULT,
	GetSampleTime:             proc "system" (this: ^IMFSample, time: ^i64) -> win.HRESULT,
	SetSampleTime:             proc "system" (this: ^IMFSample, time: i64) -> win.HRESULT,
	GetSampleDuration:         proc "system" (this: ^IMFSample, duration: ^i64) -> win.HRESULT,
	SetSampleDuration:         proc "system" (this: ^IMFSample, duration: i64) -> win.HRESULT,
	GetBufferCount:            proc "system" (this: ^IMFSample, count: ^u32) -> win.HRESULT,
	GetBufferByIndex:          proc "system" (this: ^IMFSample, index: u32, buffer: ^^IMFMediaBuffer) -> win.HRESULT,
	ConvertToContiguousBuffer: proc "system" (this: ^IMFSample, buffer: ^^IMFMediaBuffer) -> win.HRESULT,
	AddBuffer:                 proc "system" (this: ^IMFSample, buffer: ^IMFMediaBuffer) -> win.HRESULT,
	RemoveBufferByIndex:       proc "system" (this: ^IMFSample, index: u32) -> win.HRESULT,
	RemoveAllBuffers:          proc "system" (this: ^IMFSample) -> win.HRESULT,
	GetTotalLength:            proc "system" (this: ^IMFSample, length: ^u32) -> win.HRESULT,
	CopyToBuffer:              proc "system" (this: ^IMFSample, buffer: ^IMFMediaBuffer) -> win.HRESULT,
}

IMFSourceReader :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IMFSourceReader_VTable,
}
IMFSourceReader_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	GetStreamSelection:       proc "system" (this: ^IMFSourceReader, stream: u32, selected: ^win.BOOL) -> win.HRESULT,
	SetStreamSelection:       proc "system" (this: ^IMFSourceReader, stream: u32, selected: win.BOOL) -> win.HRESULT,
	GetNativeMediaType:       proc "system" (this: ^IMFSourceReader, stream: u32, type_index: u32, type: ^^IMFMediaType) -> win.HRESULT,
	GetCurrentMediaType:      proc "system" (this: ^IMFSourceReader, stream: u32, type: ^^IMFMediaType) -> win.HRESULT,
	SetCurrentMediaType:      proc "system" (this: ^IMFSourceReader, stream: u32, reserved: ^u32, type: ^IMFMediaType) -> win.HRESULT,
	SetCurrentPosition:       proc "system" (this: ^IMFSourceReader, time_format: ^win.GUID, position: ^PROPVARIANT) -> win.HRESULT,
	ReadSample:               proc "system" (this: ^IMFSourceReader, stream: u32, control_flags: u32, actual_stream: ^u32, stream_flags: ^u32, timestamp: ^i64, sample: ^^IMFSample) -> win.HRESULT,
	Flush:                    proc "system" (this: ^IMFSourceReader, stream: u32) -> win.HRESULT,
	GetServiceForStream:      proc "system" (this: ^IMFSourceReader, stream: u32, service: ^win.GUID, riid: ^win.GUID, object: ^rawptr) -> win.HRESULT,
	GetPresentationAttribute: proc "system" (this: ^IMFSourceReader, stream: u32, attribute: ^win.GUID, value: ^PROPVARIANT) -> win.HRESULT,
}

IMFSinkWriter :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using vtable:      ^IMFSinkWriter_VTable,
}
IMFSinkWriter_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	AddStream:           proc "system" (this: ^IMFSinkWriter, target_type: ^IMFMediaType, stream: ^u32) -> win.HRESULT,
	SetInputMediaType:   proc "system" (this: ^IMFSinkWriter, stream: u32, input_type: ^IMFMediaType, encoding_parameters: ^IMFAttributes) -> win.HRESULT,
	BeginWriting:        proc "system" (this: ^IMFSinkWriter) -> win.HRESULT,
	WriteSample:         proc "system" (this: ^IMFSinkWriter, stream: u32, sample: ^IMFSample) -> win.HRESULT,
	SendStreamTick:      proc "system" (this: ^IMFSinkWriter, stream: u32, timestamp: i64) -> win.HRESULT,
	PlaceMarker:         proc "system" (this: ^IMFSinkWriter, stream: u32, ctx: rawptr) -> win.HRESULT,
	NotifyEndOfSegment:  proc "system" (this: ^IMFSinkWriter, stream: u32) -> win.HRESULT,
	Flush:               proc "system" (this: ^IMFSinkWriter, stream: u32) -> win.HRESULT,
	Finalize:            proc "system" (this: ^IMFSinkWriter) -> win.HRESULT,
	GetServiceForStream: proc "system" (this: ^IMFSinkWriter, stream: u32, service: ^win.GUID, riid: ^win.GUID, object: ^rawptr) -> win.HRESULT,
	GetStatistics:       proc "system" (this: ^IMFSinkWriter, stream: u32, stats: rawptr) -> win.HRESULT,
}

@(default_calling_convention = "system")
foreign mfplat {
	MFStartup :: proc(version: u32, flags: u32) -> win.HRESULT ---
	MFShutdown :: proc() -> win.HRESULT ---
	MFCreateAttributes :: proc(attributes: ^^IMFAttributes, initial_size: u32) -> win.HRESULT ---
	MFCreateMediaType :: proc(type: ^^IMFMediaType) -> win.HRESULT ---
	MFCreateSample :: proc(sample: ^^IMFSample) -> win.HRESULT ---
	MFCreateMemoryBuffer :: proc(max_length: u32, buffer: ^^IMFMediaBuffer) -> win.HRESULT ---
}

@(default_calling_convention = "system")
foreign mfreadwrite {
	MFCreateSourceReaderFromURL :: proc(url: win.LPCWSTR, attributes: ^IMFAttributes, reader: ^^IMFSourceReader) -> win.HRESULT ---
	MFCreateSinkWriterFromURL :: proc(url: win.LPCWSTR, byte_stream: rawptr, attributes: ^IMFAttributes, writer: ^^IMFSinkWriter) -> win.HRESULT ---
}

mf_pack :: proc "contextless" (high, low: u32) -> u64 {
	return u64(high) << 32 | u64(low)
}

mf_unpack :: proc "contextless" (value: u64) -> (high, low: u32) {
	return u32(value >> 32), u32(value)
}

mf_get_size :: proc "contextless" (attributes: ^IMFAttributes, key: ^win.GUID) -> (width, height: u32, ok: bool) {
	packed: u64
	if win.FAILED(attributes->GetUINT64(key, &packed)) {
		return
	}
	width, height = mf_unpack(packed)
	return width, height, true
}

mf_set_size :: proc "contextless" (attributes: ^IMFAttributes, key: ^win.GUID, width, height: u32) -> win.HRESULT {
	return attributes->SetUINT64(key, mf_pack(width, height))
}
