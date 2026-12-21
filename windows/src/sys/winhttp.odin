package sys

import "base:runtime"
import "core:sync"
import win "core:sys/windows"

foreign import winhttp_lib "system:winhttp.lib"

winhttp_HINTERNET :: distinct rawptr

WINHTTP_BUFFER :: 64 * 1024

winhttp_Request :: struct {
	handle: winhttp_HINTERNET,
	state:  sync.Futex,
	count:  win.DWORD,
	error:  win.DWORD,
	buffer: [WINHTTP_BUFFER]u8,
}

@(private = "file")
DONE :: 1
@(private = "file")
FAILED :: 2
@(private = "file")
CANCELLED :: 4

WINHTTP_ERROR_TIMEOUT :: 12002
WINHTTP_ERROR_NAME_NOT_RESOLVED :: 12007
WINHTTP_ERROR_CANNOT_CONNECT :: 12029
WINHTTP_ERROR_CONNECTION_ERROR :: 12030
WINHTTP_ERROR_INVALID_SERVER_RESPONSE :: 12152
WINHTTP_ERROR_SECURE_FAILURE :: 12175

WINHTTP_ACCESS_NO_PROXY :: 1
WINHTTP_ACCESS_AUTOMATIC_PROXY :: 4

@(private = "file")
FLAG_ASYNC :: 0x10000000
@(private = "file")
OPTION_CONTEXT_VALUE :: 45
@(private = "file")
OPTION_DISABLE_FEATURE :: 63
@(private = "file")
DISABLE_REDIRECTS :: 2
@(private = "file")
OPTION_REDIRECT_POLICY :: 88
@(private = "file")
REDIRECT_POLICY_DISALLOW_HTTPS_TO_HTTP :: 1
@(private = "file")
FLAG_SECURE :: 0x00800000
@(private = "file")
OPTION_PROXY_DISABLE_SERVICE_CALLS :: 137
@(private = "file")
OPTION_EXPIRE_CONNECTION :: 143
@(private = "file")
OPTION_FAILED_CONNECTION_RETRIES :: 162
@(private = "file")
ADD_HEADER :: 0x20000000
@(private = "file")
QUERY_CUSTOM :: 65535
@(private = "file")
QUERY_CONTENT_TYPE :: 1
@(private = "file")
QUERY_CONTENT_LENGTH :: 5
@(private = "file")
QUERY_STATUS_CODE :: 19
@(private = "file")
QUERY_FLAG_NUMBER :: 0x20000000
@(private = "file")
STATUS_HANDLE_CLOSING :: 0x800
@(private = "file")
STATUS_DATA_AVAILABLE :: 0x40000
@(private = "file")
STATUS_READ_COMPLETE :: 0x80000
@(private = "file")
STATUS_WRITE_COMPLETE :: 0x100000
@(private = "file")
STATUS_REQUEST_ERROR :: 0x200000
@(private = "file")
NOTIFY_COMPLETIONS_AND_CLOSING :: 0x7E0800

@(private = "file")
Async_Result :: struct {
	call:  win.DWORD_PTR,
	error: win.DWORD,
}

@(private = "file")
Status_Callback :: #type proc "system" (handle: winhttp_HINTERNET, ctx: win.DWORD_PTR, status: win.DWORD, info: rawptr, length: win.DWORD)

@(private = "file", default_calling_convention = "system")
foreign winhttp_lib {
	WinHttpOpen :: proc(agent: win.LPCWSTR, access_type: win.DWORD, proxy: win.LPCWSTR, bypass: win.LPCWSTR, flags: win.DWORD) -> winhttp_HINTERNET ---
	WinHttpConnect :: proc(session: winhttp_HINTERNET, server: win.LPCWSTR, port: u16, reserved: win.DWORD) -> winhttp_HINTERNET ---
	WinHttpOpenRequest :: proc(connect: winhttp_HINTERNET, verb: win.LPCWSTR, object: win.LPCWSTR, version: win.LPCWSTR, referrer: win.LPCWSTR, accept_types: ^win.LPCWSTR, flags: win.DWORD) -> winhttp_HINTERNET ---
	WinHttpSetTimeouts :: proc(handle: winhttp_HINTERNET, resolve, connect, send, receive: i32) -> win.BOOL ---
	WinHttpSetStatusCallback :: proc(handle: winhttp_HINTERNET, callback: Status_Callback, flags: win.DWORD, reserved: win.DWORD_PTR) -> Status_Callback ---
	WinHttpSetOption :: proc(handle: winhttp_HINTERNET, option: win.DWORD, buffer: rawptr, length: win.DWORD) -> win.BOOL ---
	WinHttpAddRequestHeaders :: proc(request: winhttp_HINTERNET, headers: win.LPCWSTR, length: win.DWORD, modifiers: win.DWORD) -> win.BOOL ---
	WinHttpSendRequest :: proc(request: winhttp_HINTERNET, headers: win.LPCWSTR, headers_length: win.DWORD, optional: rawptr, optional_length: win.DWORD, total_length: win.DWORD, ctx: win.DWORD_PTR) -> win.BOOL ---
	WinHttpWriteData :: proc(request: winhttp_HINTERNET, buffer: rawptr, length: win.DWORD, written: ^win.DWORD) -> win.BOOL ---
	WinHttpReceiveResponse :: proc(request: winhttp_HINTERNET, reserved: rawptr) -> win.BOOL ---
	WinHttpQueryHeaders :: proc(request: winhttp_HINTERNET, info_level: win.DWORD, name: win.LPCWSTR, buffer: rawptr, length: ^win.DWORD, index: ^win.DWORD) -> win.BOOL ---
	WinHttpQueryDataAvailable :: proc(request: winhttp_HINTERNET, available: ^win.DWORD) -> win.BOOL ---
	WinHttpReadData :: proc(request: winhttp_HINTERNET, buffer: rawptr, length: win.DWORD, read: ^win.DWORD) -> win.BOOL ---
	WinHttpCloseHandle :: proc(handle: winhttp_HINTERNET) -> win.BOOL ---
}

winhttp_open :: proc(agent: string, access: win.DWORD = WINHTTP_ACCESS_NO_PROXY) -> winhttp_HINTERNET {
	session := WinHttpOpen(win.utf8_to_wstring(agent, context.temp_allocator), access, nil, nil, FLAG_ASYNC)
	never: struct {
		retries, conditions: win.DWORD,
	}
	WinHttpSetOption(session, OPTION_FAILED_CONNECTION_RETRIES, &never, size_of(never))
	if access != WINHTTP_ACCESS_NO_PROXY do return session
	direct := win.TRUE
	WinHttpSetOption(session, OPTION_PROXY_DISABLE_SERVICE_CALLS, &direct, size_of(direct))
	return session
}

winhttp_connect :: proc(session: winhttp_HINTERNET, host: string, port: u16) -> winhttp_HINTERNET {
	return WinHttpConnect(session, win.utf8_to_wstring(host, context.temp_allocator), port, 0)
}

winhttp_new_request :: proc() -> ^winhttp_Request {
	return (^winhttp_Request)(runtime.heap_alloc(size_of(winhttp_Request)))
}

winhttp_open_request :: proc(r: ^winhttp_Request, connect: winhttp_HINTERNET, method, path: string, secure := false) -> bool {
	verb := win.utf8_to_wstring(method, context.temp_allocator)
	object := win.utf8_to_wstring(path, context.temp_allocator)
	handle := WinHttpOpenRequest(connect, verb, object, nil, nil, nil, secure ? FLAG_SECURE : 0)
	if handle == nil do return refused(r)
	ctx := win.DWORD_PTR(uintptr(r))
	if !WinHttpSetOption(handle, OPTION_CONTEXT_VALUE, &ctx, size_of(ctx)) || transmute(int)WinHttpSetStatusCallback(handle, on_status, NOTIFY_COMPLETIONS_AND_CLOSING, 0) == -1 {
		refused(r)
		WinHttpCloseHandle(handle)
		return false
	}
	r.handle = handle
	return true
}

winhttp_cancel :: proc(r: ^winhttp_Request) {
	if r != nil do mark(r, CANCELLED)
}

winhttp_cancelled :: proc(r: ^winhttp_Request) -> bool {
	return sync.atomic_load(&r.state) & CANCELLED != 0
}

winhttp_close_request :: proc(r: ^winhttp_Request) {
	if r.handle == nil do runtime.heap_free(r)
	else do WinHttpCloseHandle(r.handle)
}

@(private = "file")
on_status :: proc "system" (handle: winhttp_HINTERNET, ctx: win.DWORD_PTR, status: win.DWORD, info: rawptr, length: win.DWORD) {
	r := (^winhttp_Request)(uintptr(ctx))
	switch status {
	case STATUS_HANDLE_CLOSING:
		runtime.heap_free(r)
		return
	case STATUS_REQUEST_ERROR:
		r.error = (^Async_Result)(info).error
		mark(r, DONE | FAILED)
		return
	case STATUS_READ_COMPLETE:
		r.count = length
	case STATUS_DATA_AVAILABLE, STATUS_WRITE_COMPLETE:
		r.count = (^win.DWORD)(info)^
	}
	mark(r, DONE)
}

@(private = "file")
mark :: proc "contextless" (r: ^winhttp_Request, flags: sync.Futex) {
	sync.atomic_or(&r.state, flags)
	sync.futex_signal(&r.state)
}

@(private = "file")
refused :: proc(r: ^winhttp_Request) -> bool {
	r.error = win.GetLastError()
	return false
}

@(private = "file")
finished :: proc(r: ^winhttp_Request, started: win.BOOL) -> bool {
	if !started do return refused(r)
	state := sync.atomic_load(&r.state)
	for state & (DONE | CANCELLED) == 0 {
		sync.futex_wait(&r.state, u32(state))
		state = sync.atomic_load(&r.state)
	}
	if state & CANCELLED != 0 do return false
	sync.atomic_and(&r.state, ~sync.Futex(DONE | FAILED))
	return state & FAILED == 0
}

winhttp_set_timeouts :: proc(r: ^winhttp_Request, connect_ms, send_ms, receive_ms: i32) -> bool {
	return bool(WinHttpSetTimeouts(r.handle, connect_ms, connect_ms, send_ms, receive_ms))
}

winhttp_no_redirects :: proc(r: ^winhttp_Request) -> bool {
	features: win.DWORD = DISABLE_REDIRECTS
	return bool(WinHttpSetOption(r.handle, OPTION_DISABLE_FEATURE, &features, size_of(features)))
}

winhttp_keep_redirects_secure :: proc(r: ^winhttp_Request) -> bool {
	policy: win.DWORD = REDIRECT_POLICY_DISALLOW_HTTPS_TO_HTTP
	return bool(WinHttpSetOption(r.handle, OPTION_REDIRECT_POLICY, &policy, size_of(policy))) || refused(r)
}

winhttp_add_header :: proc(r: ^winhttp_Request, header: string) -> bool {
	return bool(WinHttpAddRequestHeaders(r.handle, win.utf8_to_wstring(header, context.temp_allocator), ~win.DWORD(0), ADD_HEADER)) || refused(r)
}

winhttp_expire_connection :: proc(r: ^winhttp_Request) {
	WinHttpSetOption(r.handle, OPTION_EXPIRE_CONNECTION, nil, 0)
}

winhttp_send :: proc(r: ^winhttp_Request, headers := "", total := 0) -> bool {
	wide: win.LPCWSTR
	length: win.DWORD
	if headers != "" {
		wide = win.utf8_to_wstring(headers, context.temp_allocator)
		length = ~win.DWORD(0)
	}
	return finished(r, WinHttpSendRequest(r.handle, wide, length, nil, 0, win.DWORD(total), win.DWORD_PTR(uintptr(r))))
}

winhttp_write :: proc(r: ^winhttp_Request, data: []u8) -> bool {
	rest := data
	for len(rest) > 0 {
		n := copy(r.buffer[:], rest)
		finished(r, WinHttpWriteData(r.handle, &r.buffer, win.DWORD(n), nil)) or_return
		if r.count == 0 do return false
		rest = rest[r.count:]
	}
	return true
}

winhttp_receive :: proc(r: ^winhttp_Request) -> bool {
	return finished(r, WinHttpReceiveResponse(r.handle, nil))
}

winhttp_status :: proc(r: ^winhttp_Request) -> (status: int, ok: bool) {
	return query_number(r, QUERY_STATUS_CODE)
}

winhttp_content_length :: proc(r: ^winhttp_Request) -> (length: int, ok: bool) {
	return query_number(r, QUERY_CONTENT_LENGTH)
}

winhttp_header_number :: proc(r: ^winhttp_Request, name: string) -> (number: int, ok: bool) {
	return query_number(r, QUERY_CUSTOM, win.utf8_to_wstring(name, context.temp_allocator))
}

@(private = "file")
query_number :: proc(r: ^winhttp_Request, header: win.DWORD, name: win.LPCWSTR = nil) -> (number: int, ok: bool) {
	value: win.DWORD
	size := win.DWORD(size_of(value))
	if !WinHttpQueryHeaders(r.handle, header | QUERY_FLAG_NUMBER, name, &value, &size, nil) do return 0, refused(r)
	return int(value), true
}

winhttp_content_type :: proc(r: ^winhttp_Request, allocator := context.allocator) -> string {
	buffer: [256]u16
	size := win.DWORD(size_of(buffer))
	if !WinHttpQueryHeaders(r.handle, QUERY_CONTENT_TYPE, nil, &buffer[0], &size, nil) do return ""
	text, _ := win.utf16_to_utf8(buffer[:size / 2], allocator)
	return text
}

winhttp_read :: proc(r: ^winhttp_Request, most := WINHTTP_BUFFER) -> (data: []u8, ok: bool) {
	finished(r, WinHttpReadData(r.handle, &r.buffer, win.DWORD(min(most, WINHTTP_BUFFER)), nil)) or_return
	return r.buffer[:r.count], true
}

winhttp_read_arrived :: proc(r: ^winhttp_Request) -> (data: []u8, ok: bool) {
	finished(r, WinHttpQueryDataAvailable(r.handle, nil)) or_return
	if r.count == 0 do return nil, true
	return winhttp_read(r, int(r.count))
}

winhttp_close :: proc(handle: winhttp_HINTERNET) {
	if handle != nil do WinHttpCloseHandle(handle)
}

winhttp_last_error :: proc() -> u32 {
	return u32(win.GetLastError())
}
