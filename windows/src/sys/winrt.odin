package sys

import "base:intrinsics"
import win "core:sys/windows"
import "core:time"

foreign import winrt_runtimeobject "system:runtimeobject.lib"

winrt_HSTRING :: distinct rawptr

winrt_Async_Status :: enum i32 {
	Started   = 0,
	Completed = 1,
	Canceled  = 2,
	Error     = 3,
}

winrt_Rect :: struct {
	x:      f32,
	y:      f32,
	width:  f32,
	height: f32,
}

winrt_IInspectable :: struct #raw_union {
	#subtype iunknown: win.IUnknown,
	using iinspectable_vtable: ^winrt_IInspectable_VTable,
}
winrt_IInspectable_VTable :: struct {
	using iunknown_vtable: win.IUnknown_VTable,
	GetIids:             proc "system" (this: ^winrt_IInspectable, count: ^u32, iids: ^[^]win.GUID) -> win.HRESULT,
	GetRuntimeClassName: proc "system" (this: ^winrt_IInspectable, name: ^winrt_HSTRING) -> win.HRESULT,
	GetTrustLevel:       proc "system" (this: ^winrt_IInspectable, level: ^i32) -> win.HRESULT,
}

winrt_IAsyncInfo_UUID := &win.IID{0x00000036, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
winrt_IAsyncInfo :: struct #raw_union {
	#subtype iinspectable: winrt_IInspectable,
	using iasyncinfo_vtable: ^winrt_IAsyncInfo_VTable,
}
winrt_IAsyncInfo_VTable :: struct {
	using iinspectable_vtable: winrt_IInspectable_VTable,
	get_Id:        proc "system" (this: ^winrt_IAsyncInfo, id: ^u32) -> win.HRESULT,
	get_Status:    proc "system" (this: ^winrt_IAsyncInfo, status: ^winrt_Async_Status) -> win.HRESULT,
	get_ErrorCode: proc "system" (this: ^winrt_IAsyncInfo, code: ^win.HRESULT) -> win.HRESULT,
	Cancel:        proc "system" (this: ^winrt_IAsyncInfo) -> win.HRESULT,
	Close:         proc "system" (this: ^winrt_IAsyncInfo) -> win.HRESULT,
}

winrt_IAsyncOperation :: struct #raw_union {
	#subtype iinspectable: winrt_IInspectable,
	using iasyncoperation_vtable: ^winrt_IAsyncOperation_VTable,
}
winrt_IAsyncOperation_VTable :: struct {
	using iinspectable_vtable: winrt_IInspectable_VTable,
	put_Completed: proc "system" (this: ^winrt_IAsyncOperation, handler: rawptr) -> win.HRESULT,
	get_Completed: proc "system" (this: ^winrt_IAsyncOperation, handler: ^rawptr) -> win.HRESULT,
	GetResults:    proc "system" (this: ^winrt_IAsyncOperation, results: ^rawptr) -> win.HRESULT,
}

winrt_IObjectVectorView :: struct #raw_union {
	#subtype iinspectable: winrt_IInspectable,
	using iobjectvectorview_vtable: ^winrt_IObjectVectorView_VTable,
}
winrt_IObjectVectorView_VTable :: struct {
	using iinspectable_vtable: winrt_IInspectable_VTable,
	GetAt:    proc "system" (this: ^winrt_IObjectVectorView, index: u32, item: ^rawptr) -> win.HRESULT,
	get_Size: proc "system" (this: ^winrt_IObjectVectorView, size: ^u32) -> win.HRESULT,
	IndexOf:  proc "system" (this: ^winrt_IObjectVectorView, item: rawptr, index: ^u32, found: ^b8) -> win.HRESULT,
	GetMany:  proc "system" (this: ^winrt_IObjectVectorView, start: u32, capacity: u32, items: [^]rawptr, actual: ^u32) -> win.HRESULT,
}

winrt_Apartment :: enum u8 {
	Unavailable,
	Joined,
	Borrowed,
}

winrt_E_TIMEOUT :: win.HRESULT(-2147023436)
winrt_E_FAIL :: win.HRESULT(-2147467259)
winrt_E_ABORT :: win.HRESULT(-2147467260)

@(private = "file")
RO_INIT_MULTITHREADED :: i32(1)

@(private = "file")
RPC_E_CHANGED_MODE :: win.HRESULT(-2147417850)

@(private = "file", default_calling_convention = "system")
foreign winrt_runtimeobject {
	RoInitialize :: proc(init_type: i32) -> win.HRESULT ---
	RoUninitialize :: proc() ---
	RoGetActivationFactory :: proc(class_id: winrt_HSTRING, iid: win.REFIID, factory: ^rawptr) -> win.HRESULT ---
	WindowsCreateString :: proc(source: [^]u16, length: u32, result: ^winrt_HSTRING) -> win.HRESULT ---
	WindowsDeleteString :: proc(value: winrt_HSTRING) -> win.HRESULT ---
	WindowsGetStringRawBuffer :: proc(value: winrt_HSTRING, length: ^u32) -> [^]u16 ---
}

winrt_enter :: proc() -> winrt_Apartment {
	hr := RoInitialize(RO_INIT_MULTITHREADED)
	switch {
	case win.SUCCEEDED(hr):
		return .Joined
	case hr == RPC_E_CHANGED_MODE:
		return .Borrowed
	}
	return .Unavailable
}

winrt_leave :: proc(apartment: winrt_Apartment) {
	if apartment == .Joined {
		RoUninitialize()
	}
}

winrt_release :: proc(object: ^$T) {
	if object != nil {
		object->Release()
	}
}

winrt_hstring :: proc(text: string) -> (value: winrt_HSTRING, hr: win.HRESULT) {
	wide := win.utf8_to_utf16(text, context.allocator)
	defer delete(wide)
	hr = WindowsCreateString(raw_data(wide), u32(len(wide)), &value)
	return
}

winrt_hstring_free :: proc(value: winrt_HSTRING) {
	if value != nil {
		WindowsDeleteString(value)
	}
}

winrt_hstring_to_string :: proc(value: winrt_HSTRING, allocator := context.allocator) -> string {
	if value == nil {
		return ""
	}
	length: u32
	buffer := WindowsGetStringRawBuffer(value, &length)
	if buffer == nil || length == 0 {
		return ""
	}
	text, _ := win.utf16_to_utf8(buffer[:length], allocator)
	return text
}

winrt_take_string :: proc(value: winrt_HSTRING, allocator := context.allocator) -> string {
	defer winrt_hstring_free(value)
	return winrt_hstring_to_string(value, allocator)
}

winrt_activation_factory :: proc(class_name: string, iid: ^win.IID, $T: typeid) -> (factory: ^T, hr: win.HRESULT) {
	name: winrt_HSTRING
	name, hr = winrt_hstring(class_name)
	if win.FAILED(hr) {
		return
	}
	defer winrt_hstring_free(name)
	raw: rawptr
	hr = RoGetActivationFactory(name, iid, &raw)
	if win.FAILED(hr) {
		return
	}
	return (^T)(raw), hr
}

winrt_await :: proc(
	operation: ^winrt_IAsyncOperation,
	timeout: time.Duration,
	poll := 5 * time.Millisecond,
	stop: ^bool = nil,
) -> (
	results: rawptr,
	hr: win.HRESULT,
) {
	raw: rawptr
	hr = operation->QueryInterface(winrt_IAsyncInfo_UUID, &raw)
	if win.FAILED(hr) {
		return
	}
	info := (^winrt_IAsyncInfo)(raw)
	defer info->Release()

	started := time.tick_now()
	status: winrt_Async_Status
	for {
		hr = info->get_Status(&status)
		if win.FAILED(hr) {
			return
		}
		if status != .Started {
			break
		}
		if time.tick_since(started) > timeout {
			info->Cancel()
			return nil, winrt_E_TIMEOUT
		}
		if stop != nil && intrinsics.atomic_load(stop) {
			info->Cancel()
			return nil, winrt_E_ABORT
		}
		time.sleep(poll)
	}

	switch status {
	case .Completed:
		hr = operation->GetResults(&results)
	case .Error:
		info->get_ErrorCode(&hr)
		if win.SUCCEEDED(hr) {
			hr = winrt_E_FAIL
		}
	case .Canceled, .Started:
		hr = winrt_E_ABORT
	}
	return
}
