package ocr

import win "core:sys/windows"
import "core:time"

import sys "../sys"

@(private)
RECOGNIZE_TIMEOUT :: 60 * time.Second

@(private = "file")
BITMAP_PIXEL_FORMAT_BGRA8 :: i32(87)

@(private = "file")
IOcrEngineStatics_UUID := &win.IID{0x5bffa85a, 0x3384, 0x3540, {0x99, 0x40, 0x69, 0x91, 0x20, 0xd4, 0x28, 0xa8}}

@(private = "file")
ISoftwareBitmapStatics_UUID := &win.IID{0xdf0385db, 0x672f, 0x4a9d, {0x80, 0x6e, 0xc2, 0x44, 0x2f, 0x34, 0x3e, 0x86}}

@(private = "file")
ICryptographicBufferStatics_UUID := &win.IID{0x320b7e22, 0x3cb0, 0x4cdf, {0x86, 0x63, 0x1d, 0x28, 0x91, 0x00, 0x65, 0xeb}}

@(private = "file")
IOcrEngineStatics :: struct #raw_union {
	#subtype iinspectable: sys.winrt_IInspectable,
	using iocrenginestatics_vtable: ^IOcrEngineStatics_VTable,
}
@(private = "file")
IOcrEngineStatics_VTable :: struct {
	using iinspectable_vtable:         sys.winrt_IInspectable_VTable,
	get_MaxImageDimension:             proc "system" (this: ^IOcrEngineStatics, value: ^u32) -> win.HRESULT,
	get_AvailableRecognizerLanguages:  proc "system" (this: ^IOcrEngineStatics, languages: ^^sys.winrt_IObjectVectorView) -> win.HRESULT,
	IsLanguageSupported:               proc "system" (this: ^IOcrEngineStatics, language: ^ILanguage, supported: ^b8) -> win.HRESULT,
	TryCreateFromLanguage:             proc "system" (this: ^IOcrEngineStatics, language: ^ILanguage, engine: ^^IOcrEngine) -> win.HRESULT,
	TryCreateFromUserProfileLanguages: proc "system" (this: ^IOcrEngineStatics, engine: ^^IOcrEngine) -> win.HRESULT,
}

@(private = "file")
IOcrEngine :: struct #raw_union {
	#subtype iinspectable: sys.winrt_IInspectable,
	using iocrengine_vtable: ^IOcrEngine_VTable,
}
@(private = "file")
IOcrEngine_VTable :: struct {
	using iinspectable_vtable: sys.winrt_IInspectable_VTable,
	RecognizeAsync:            proc "system" (this: ^IOcrEngine, bitmap: ^sys.winrt_IInspectable, operation: ^^sys.winrt_IAsyncOperation) -> win.HRESULT,
	get_RecognizerLanguage:    proc "system" (this: ^IOcrEngine, language: ^^ILanguage) -> win.HRESULT,
}

@(private = "file")
ILanguage :: struct #raw_union {
	#subtype iinspectable: sys.winrt_IInspectable,
	using ilanguage_vtable: ^ILanguage_VTable,
}
@(private = "file")
ILanguage_VTable :: struct {
	using iinspectable_vtable: sys.winrt_IInspectable_VTable,
	get_LanguageTag:           proc "system" (this: ^ILanguage, value: ^sys.winrt_HSTRING) -> win.HRESULT,
	get_DisplayName:           proc "system" (this: ^ILanguage, value: ^sys.winrt_HSTRING) -> win.HRESULT,
	get_NativeName:            proc "system" (this: ^ILanguage, value: ^sys.winrt_HSTRING) -> win.HRESULT,
	get_Script:                proc "system" (this: ^ILanguage, value: ^sys.winrt_HSTRING) -> win.HRESULT,
}

@(private = "file")
IOcrResult :: struct #raw_union {
	#subtype iinspectable: sys.winrt_IInspectable,
	using iocrresult_vtable: ^IOcrResult_VTable,
}
@(private = "file")
IOcrResult_VTable :: struct {
	using iinspectable_vtable: sys.winrt_IInspectable_VTable,
	get_Lines:                 proc "system" (this: ^IOcrResult, lines: ^^sys.winrt_IObjectVectorView) -> win.HRESULT,
	get_TextAngle:             proc "system" (this: ^IOcrResult, angle: ^^sys.winrt_IInspectable) -> win.HRESULT,
	get_Text:                  proc "system" (this: ^IOcrResult, text: ^sys.winrt_HSTRING) -> win.HRESULT,
}

@(private = "file")
IOcrLine :: struct #raw_union {
	#subtype iinspectable: sys.winrt_IInspectable,
	using iocrline_vtable: ^IOcrLine_VTable,
}
@(private = "file")
IOcrLine_VTable :: struct {
	using iinspectable_vtable: sys.winrt_IInspectable_VTable,
	get_Words:                 proc "system" (this: ^IOcrLine, words: ^^sys.winrt_IObjectVectorView) -> win.HRESULT,
	get_Text:                  proc "system" (this: ^IOcrLine, text: ^sys.winrt_HSTRING) -> win.HRESULT,
}

@(private = "file")
IOcrWord :: struct #raw_union {
	#subtype iinspectable: sys.winrt_IInspectable,
	using iocrword_vtable: ^IOcrWord_VTable,
}
@(private = "file")
IOcrWord_VTable :: struct {
	using iinspectable_vtable: sys.winrt_IInspectable_VTable,
	get_BoundingRect:          proc "system" (this: ^IOcrWord, rect: ^sys.winrt_Rect) -> win.HRESULT,
	get_Text:                  proc "system" (this: ^IOcrWord, text: ^sys.winrt_HSTRING) -> win.HRESULT,
}

@(private = "file")
ISoftwareBitmapStatics :: struct #raw_union {
	#subtype iinspectable: sys.winrt_IInspectable,
	using isoftwarebitmapstatics_vtable: ^ISoftwareBitmapStatics_VTable,
}
@(private = "file")
ISoftwareBitmapStatics_VTable :: struct {
	using iinspectable_vtable:     sys.winrt_IInspectable_VTable,
	Copy:                          proc "system" (this: ^ISoftwareBitmapStatics, source: ^sys.winrt_IInspectable, bitmap: ^^sys.winrt_IInspectable) -> win.HRESULT,
	Convert:                       proc "system" (this: ^ISoftwareBitmapStatics, source: ^sys.winrt_IInspectable, format: i32, bitmap: ^^sys.winrt_IInspectable) -> win.HRESULT,
	ConvertWithAlpha:              proc "system" (this: ^ISoftwareBitmapStatics, source: ^sys.winrt_IInspectable, format: i32, alpha: i32, bitmap: ^^sys.winrt_IInspectable) -> win.HRESULT,
	CreateCopyFromBuffer:          proc "system" (this: ^ISoftwareBitmapStatics, source: ^sys.winrt_IInspectable, format: i32, width: i32, height: i32, bitmap: ^^sys.winrt_IInspectable) -> win.HRESULT,
	CreateCopyWithAlphaFromBuffer: proc "system" (this: ^ISoftwareBitmapStatics, source: ^sys.winrt_IInspectable, format: i32, width: i32, height: i32, alpha: i32, bitmap: ^^sys.winrt_IInspectable) -> win.HRESULT,
}

@(private = "file")
ICryptographicBufferStatics :: struct #raw_union {
	#subtype iinspectable: sys.winrt_IInspectable,
	using icryptographicbufferstatics_vtable: ^ICryptographicBufferStatics_VTable,
}
@(private = "file")
ICryptographicBufferStatics_VTable :: struct {
	using iinspectable_vtable: sys.winrt_IInspectable_VTable,
	Compare:                   proc "system" (this: ^ICryptographicBufferStatics, first: ^sys.winrt_IInspectable, second: ^sys.winrt_IInspectable, equal: ^b8) -> win.HRESULT,
	GenerateRandom:            proc "system" (this: ^ICryptographicBufferStatics, length: u32, buffer: ^^sys.winrt_IInspectable) -> win.HRESULT,
	GenerateRandomNumber:      proc "system" (this: ^ICryptographicBufferStatics, value: ^u32) -> win.HRESULT,
	CreateFromByteArray:       proc "system" (this: ^ICryptographicBufferStatics, length: u32, bytes: [^]u8, buffer: ^^sys.winrt_IInspectable) -> win.HRESULT,
}

@(private)
Session_Status :: enum u8 {
	Ready,
	No_Language,
	Failed,
}

@(private)
Session :: struct {
	apartment:     sys.winrt_Apartment,
	statics:       ^IOcrEngineStatics,
	engine:        ^IOcrEngine,
	bitmaps:       ^ISoftwareBitmapStatics,
	buffers:       ^ICryptographicBufferStatics,
	max_dimension: int,
}

@(private)
session_open :: proc(session: ^Session) -> Session_Status {
	session.apartment = sys.winrt_enter()
	if session.apartment == .Unavailable {
		return .Failed
	}
	hr: win.HRESULT
	session.statics, hr = sys.winrt_activation_factory("Windows.Media.Ocr.OcrEngine", IOcrEngineStatics_UUID, IOcrEngineStatics)
	if win.FAILED(hr) {
		return .Failed
	}
	dimension: u32
	if win.SUCCEEDED(session.statics->get_MaxImageDimension(&dimension)) && dimension > 0 {
		session.max_dimension = int(dimension)
	} else {
		session.max_dimension = MAX_PIXELS
	}
	if win.FAILED(session.statics->TryCreateFromUserProfileLanguages(&session.engine)) {
		return .Failed
	}
	if session.engine == nil {
		return .No_Language
	}
	session.bitmaps, hr = sys.winrt_activation_factory("Windows.Graphics.Imaging.SoftwareBitmap", ISoftwareBitmapStatics_UUID, ISoftwareBitmapStatics)
	if win.FAILED(hr) {
		return .Failed
	}
	session.buffers, hr = sys.winrt_activation_factory("Windows.Security.Cryptography.CryptographicBuffer", ICryptographicBufferStatics_UUID, ICryptographicBufferStatics)
	if win.FAILED(hr) {
		return .Failed
	}
	return .Ready
}

@(private)
session_close :: proc(session: ^Session) {
	sys.winrt_release(session.buffers)
	sys.winrt_release(session.bitmaps)
	sys.winrt_release(session.engine)
	sys.winrt_release(session.statics)
	sys.winrt_leave(session.apartment)
	session^ = {}
}

@(private)
session_language :: proc(session: ^Session, allocator := context.allocator) -> (tag: string, ok: bool) {
	language: ^ILanguage
	if win.FAILED(session.engine->get_RecognizerLanguage(&language)) || language == nil {
		return "", false
	}
	defer language->Release()
	value: sys.winrt_HSTRING
	if win.FAILED(language->get_LanguageTag(&value)) {
		return "", false
	}
	return sys.winrt_take_string(value, allocator), true
}

@(private)
session_recognize :: proc(session: ^Session, image: Bgra_Image, stop: ^bool, allocator := context.allocator) -> (lines: []Line, ok: bool) {
	buffer: ^sys.winrt_IInspectable
	if win.FAILED(session.buffers->CreateFromByteArray(u32(len(image.pixels)), raw_data(image.pixels), &buffer)) {
		return nil, false
	}
	bitmap: ^sys.winrt_IInspectable
	created := session.bitmaps->CreateCopyFromBuffer(buffer, BITMAP_PIXEL_FORMAT_BGRA8, i32(image.width), i32(image.height), &bitmap)
	buffer->Release()
	if win.FAILED(created) {
		return nil, false
	}
	defer bitmap->Release()

	operation: ^sys.winrt_IAsyncOperation
	if win.FAILED(session.engine->RecognizeAsync(bitmap, &operation)) {
		return nil, false
	}
	results, hr := sys.winrt_await(operation, RECOGNIZE_TIMEOUT, stop = stop)
	operation->Release()
	if win.FAILED(hr) || results == nil {
		return nil, false
	}
	result := (^IOcrResult)(results)
	defer result->Release()

	return result_lines(result, allocator)
}

@(private = "file")
result_lines :: proc(result: ^IOcrResult, allocator := context.allocator) -> (lines: []Line, ok: bool) {
	vector: ^sys.winrt_IObjectVectorView
	if win.FAILED(result->get_Lines(&vector)) || vector == nil {
		return nil, false
	}
	defer vector->Release()
	count: u32
	if win.FAILED(vector->get_Size(&count)) {
		return nil, false
	}
	collected := make([dynamic]Line, 0, int(count), allocator)
	for index in 0 ..< count {
		raw: rawptr
		if win.FAILED(vector->GetAt(index, &raw)) || raw == nil {
			return nil, false
		}
		line := (^IOcrLine)(raw)
		text: sys.winrt_HSTRING
		hr := line->get_Text(&text)
		box, boxed := line_box(line)
		line->Release()
		if win.FAILED(hr) || !boxed {
			sys.winrt_hstring_free(text)
			return nil, false
		}
		append(&collected, Line{text = sys.winrt_take_string(text, allocator), box = box})
	}
	return collected[:], true
}

@(private = "file")
line_box :: proc(line: ^IOcrLine) -> (box: Box, ok: bool) {
	vector: ^sys.winrt_IObjectVectorView
	if win.FAILED(line->get_Words(&vector)) || vector == nil {
		return {}, false
	}
	defer vector->Release()
	count: u32
	if win.FAILED(vector->get_Size(&count)) {
		return {}, false
	}
	for index in 0 ..< count {
		raw: rawptr
		if win.FAILED(vector->GetAt(index, &raw)) || raw == nil {
			return {}, false
		}
		word := (^IOcrWord)(raw)
		rect: sys.winrt_Rect
		hr := word->get_BoundingRect(&rect)
		word->Release()
		if win.FAILED(hr) {
			return {}, false
		}
		word_box := Box{rect.x, rect.y, rect.width, rect.height}
		box = word_box if index == 0 else box_union(box, word_box)
	}
	return box, true
}
