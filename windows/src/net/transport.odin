package net

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "../model"
import "../sys"

CONNECT_TIMEOUT_MS :: 10_000
CHUNK :: 64 * 1024
BODY_MOST :: 256 << 20
BODY_WAIT :: 2 * time.Minute

METHOD_NAMES := [Method]string {
	.GET    = "GET",
	.POST   = "POST",
	.PUT    = "PUT",
	.PATCH  = "PATCH",
	.DELETE = "DELETE",
}

Response :: struct {
	status:       int,
	content_type: string,
	body:         []u8,
}

Exchange :: struct {
	connect: sys.winhttp_HINTERNET,
	request: ^sys.winhttp_Request,
	id:      u32,
	again:   bool,
}

REQUEST_ID :: "Kura-Request"

@(private = "file")
last_id: u32

TOO_LARGE :: model.Api_Error {
	code    = "too_large",
	status  = 413,
	message = model.IMAGE_TOO_LARGE,
}

server_name :: proc(target: Target) -> string {
	return target == .Control ? "Kura's sync server" : "Kura's server"
}

transport_error :: proc(target: Target, code: u32) -> model.Api_Error {
	who := server_name(target)
	switch code {
	case sys.WINHTTP_ERROR_CANNOT_CONNECT, sys.WINHTTP_ERROR_CONNECTION_ERROR, sys.WINHTTP_ERROR_NAME_NOT_RESOLVED:
		return {code = "unreachable", message = fmt.aprintf("%s isn't answering.", who)}
	case sys.WINHTTP_ERROR_TIMEOUT:
		return {code = "no_answer", message = fmt.aprintf("%s didn't answer in time.", who)}
	case sys.WINHTTP_ERROR_INVALID_SERVER_RESPONSE:
		return {code = "bad_response", message = fmt.aprintf("%s sent something that isn't HTTP.", who)}
	}
	return {code = "network", message = fmt.aprintf("Couldn't reach %s (WinHTTP error %d).", who, code)}
}

headers_for :: proc(r: ^Request) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "Accept: application/json\r\n")
	if r.content_type != "" do fmt.sbprintf(&b, "Content-Type: %s\r\n", r.content_type)
	if r.endpoint.bearer != "" do fmt.sbprintf(&b, "Authorization: Bearer %s\r\n", r.endpoint.bearer)
	return strings.to_string(b)
}

exchange_open :: proc(x: ^Exchange, session: sys.winhttp_HINTERNET, e: Endpoint, method: Method, path: string, receive_ms: u32, connect_ms: u32 = CONNECT_TIMEOUT_MS) -> bool {
	x.connect = sys.winhttp_connect(session, e.host, e.port)
	if x.connect == nil {
		x.request.error = sys.winhttp_last_error()
		return false
	}
	if !sys.winhttp_open_request(x.request, x.connect, METHOD_NAMES[method], path) do return false
	sys.winhttp_set_timeouts(x.request, i32(connect_ms), i32(max(receive_ms, connect_ms)), i32(receive_ms))
	sys.winhttp_no_redirects(x.request)
	x.id = sync.atomic_add(&last_id, 1) + 1
	x.again = method == .GET
	return sys.winhttp_add_header(x.request, fmt.tprintf("%s: %d\r\n", REQUEST_ID, x.id))
}

exchange_send :: proc(x: ^Exchange, headers := "", total := 0) -> bool {
	if sys.winhttp_send(x.request, headers, total) do return true
	if !x.again || x.request.error != sys.WINHTTP_ERROR_INVALID_SERVER_RESPONSE do return false
	x.again = false
	return sys.winhttp_send(x.request)
}

exchange_close :: proc(x: ^Exchange) {
	sys.winhttp_close_request(x.request)
	sys.winhttp_close(x.connect)
	x^ = {}
}

send_body :: proc(x: ^Exchange, r: ^Request) -> (err: model.Api_Error, ok: bool) {
	headers := headers_for(r)
	if r.body_file == "" {
		if r.reply == .Added && len(r.body) > model.IMAGE_LIMIT do return TOO_LARGE, false
		if !exchange_send(x, headers, len(r.body)) || !sys.winhttp_write(x.request, r.body) do return transport_error(r.target, x.request.error), false
		return {}, true
	}
	unreadable := model.Api_Error{code = "file_unreadable", message = fmt.aprintf("Couldn't read %s.", r.body_file)}
	f, open_err := os.open(r.body_file)
	if open_err != nil do return unreadable, false
	defer os.close(f)
	size, size_err := os.file_size(f)
	if size_err != nil do return unreadable, false
	if size > model.IMAGE_LIMIT do return TOO_LARGE, false
	if !exchange_send(x, headers, int(size)) do return transport_error(r.target, x.request.error), false
	buffer := make([]u8, CHUNK, context.temp_allocator)
	left := size
	for left > 0 {
		n, read_err := os.read(f, buffer)
		if read_err != nil || n <= 0 do return unreadable, false
		n = int(min(i64(n), left))
		if !sys.winhttp_write(x.request, buffer[:n]) do return transport_error(r.target, x.request.error), false
		left -= i64(n)
	}
	return {}, true
}

receive_head :: proc(x: ^Exchange, target: Target) -> (response: Response, err: model.Api_Error, ok: bool) {
	for {
		if !sys.winhttp_receive(x.request) do return {}, transport_error(target, x.request.error), false
		id, named := sys.winhttp_header_number(x.request, REQUEST_ID)
		if !named || id == int(x.id) do break
		sys.winhttp_expire_connection(x.request)
		if !x.again do return {}, transport_error(target, sys.WINHTTP_ERROR_INVALID_SERVER_RESPONSE), false
		x.again = false
		if _, err, ok = read_body(x, target, context.temp_allocator); !ok do return
		if !sys.winhttp_send(x.request) do return {}, transport_error(target, x.request.error), false
	}
	status, has_status := sys.winhttp_status(x.request)
	if !has_status do return {}, transport_error(target, x.request.error), false
	response.status = status
	response.content_type = sys.winhttp_content_type(x.request)
	return response, {}, true
}

read_body :: proc(x: ^Exchange, target: Target, allocator := context.allocator, most := BODY_MOST, within := BODY_WAIT) -> (body: []u8, err: model.Api_Error, ok: bool) {
	data := make([dynamic]u8, 0, CHUNK, allocator)
	defer if !ok do delete(data)
	started := time.tick_now()
	for {
		if len(data) > most || time.tick_since(started) > within do return nil, transport_error(target, sys.WINHTTP_ERROR_TIMEOUT), false
		part, read_ok := sys.winhttp_read(x.request)
		if !read_ok do return nil, transport_error(target, x.request.error), false
		if len(part) == 0 do break
		append(&data, ..part)
	}
	if !arrived_whole(x, len(data)) do return nil, cut_short(target), false
	return data[:], {}, true
}

read_line :: proc(x: ^Exchange, target: Target, allocator := context.allocator) -> (line: []u8, err: model.Api_Error, ok: bool) {
	data := make([dynamic]u8, allocator)
	for len(data) == 0 || data[len(data) - 1] != '\n' {
		part, read_ok := sys.winhttp_read_arrived(x.request)
		if !read_ok do return nil, transport_error(target, x.request.error), false
		if len(part) == 0 do break
		append(&data, ..part)
	}
	return data[:], {}, true
}

@(private = "file")
arrived_whole :: proc(x: ^Exchange, size: int) -> bool {
	promised, known := sys.winhttp_content_length(x.request)
	return !known || size == promised
}

@(private = "file")
cut_short :: proc(target: Target) -> model.Api_Error {
	return {code = "cut_short", message = fmt.aprintf("%s stopped partway through its answer.", server_name(target))}
}

read_to_file :: proc(x: ^Exchange, target: Target, path: string) -> (err: model.Api_Error, ok: bool) {
	unwritable := model.Api_Error{code = "file_write", message = fmt.aprintf("Couldn't write %s.", path)}
	f, create_err := os.create(path)
	if create_err != nil do return unwritable, false
	defer os.close(f)
	size := 0
	for {
		part, read_ok := sys.winhttp_read(x.request)
		if !read_ok do return transport_error(target, x.request.error), false
		if len(part) == 0 do break
		if written, write_err := os.write(f, part); write_err != nil || written != len(part) do return unwritable, false
		size += len(part)
	}
	if !arrived_whole(x, size) do return cut_short(target), false
	return {}, true
}

is_success :: proc(status: int) -> bool {
	return status >= 200 && status < 300
}
