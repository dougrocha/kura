package verify

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"

ADD_WEB :: "add-web"

ADD_CANCEL :: "add-cancel"

WEB_HOST :: "240.0.0.1"

WEB_BIG_BYTES :: 60 << 20

WEB_READ_LIMIT_MS := win.DWORD(5000)

WEB_SLOW_LIMIT :: 60 * time.Second

Web :: struct {
	listener: win.SOCKET,
	thread:   ^thread.Thread,
	guests:   sync.Wait_Group,
	closing:  bool,
}

Web_Guest :: struct {
	web:    ^Web,
	socket: win.SOCKET,
}

web_open :: proc(r: ^Report, c: ^Case, web: ^Web) -> bool {
	info: win.WSADATA
	if !expect(r, win.WSAStartup(0x0202, &info) == 0, "%s: started Winsock", c.name) do return false
	port, listening := web_bind(web)
	if !expect(r, listening, "%s: the picture server listens on 127.0.0.1:%d", c.name, port) {
		win.closesocket(web.listener)
		win.WSACleanup()
		return false
	}
	web.thread = thread.create_and_start_with_poly_data(web, web_listen)
	c.extra = {fmt.tprintf("HTTP_PROXY=http://127.0.0.1:%d", port), "HTTPS_PROXY=http://127.0.0.1:9", "NO_PROXY="}
	return true
}

@(private = "file")
web_bind :: proc(web: ^Web) -> (port: int, ok: bool) {
	web.listener = win.socket(win.AF_INET, win.SOCK_STREAM, win.IPPROTO_TCP)
	if web.listener == win.INVALID_SOCKET do return
	at: win.SOCKADDR_STORAGE_LH
	loopback := (^win.sockaddr_in)(&at)
	loopback.sin_family = win.ADDRESS_FAMILY(win.AF_INET)
	loopback.sin_addr = transmute(win.in_addr)[4]u8{127, 0, 0, 1}
	size := win.c_int(size_of(win.sockaddr_in))
	if win.bind(web.listener, &at, size) != 0 || win.listen(web.listener, 16) != 0 do return
	if win.getsockname(web.listener, &at, &size) != 0 do return
	return int(loopback.sin_port), transmute([4]u8)loopback.sin_addr == {127, 0, 0, 1}
}

web_close :: proc(web: ^Web) {
	if web.thread == nil do return
	sync.atomic_store(&web.closing, true)
	win.closesocket(web.listener)
	thread.join(web.thread)
	thread.destroy(web.thread)
	sync.wait_group_wait(&web.guests)
	win.WSACleanup()
	web^ = {}
}

@(private = "file")
web_listen :: proc(web: ^Web) {
	for !sync.atomic_load(&web.closing) {
		socket := win.accept(web.listener, nil, nil)
		if socket == win.INVALID_SOCKET do continue
		sync.wait_group_add(&web.guests, 1)
		thread.create_and_start_with_poly_data(Web_Guest{web, socket}, web_serve, self_cleanup = true)
	}
}

@(private = "file")
web_serve :: proc(guest: Web_Guest) {
	defer sync.wait_group_done(&guest.web.guests)
	defer win.closesocket(guest.socket)
	limit := WEB_READ_LIMIT_MS
	win.setsockopt(guest.socket, win.SOL_SOCKET, win.SO_RCVTIMEO, &limit, size_of(limit))
	request: [4096]u8
	read := win.recv(guest.socket, &request[0], len(request), 0)
	if read <= 0 do return
	path, asked := web_path(string(request[:read]))
	if !asked do return
	switch path {
	case "/misty-pines.jpg?width=640":
		web_file(guest.socket, "image/jpeg", "photos", "misty-pines.jpg")
	case "/gallery":
		web_answer(guest.socket, "200 OK", "text/html", "<title>A gallery</title>")
	case "/moved.png":
		web_send(guest.socket, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1/secret.png\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
	case "/big.png":
		web_big(guest.socket)
	case "/slow.png":
		web_slow(guest)
	case:
		web_answer(guest.socket, "404 Not Found", "text/plain", "nothing here")
	}
}

web_path :: proc(request: string) -> (path: string, ok: bool) {
	line := request[:max(strings.index(request, "\r\n"), 0)]
	target := strings.trim_prefix(line, "GET ")
	if len(target) == len(line) do return
	target = target[:max(strings.index_byte(target, ' '), 0)]
	target = strings.trim_prefix(target, "http://")
	if !strings.has_prefix(target, WEB_HOST + "/") do return
	return target[len(WEB_HOST):], true
}

@(private = "file")
web_send :: proc(socket: win.SOCKET, text: string) -> bool {
	return web_send_bytes(socket, transmute([]u8)text)
}

@(private = "file")
web_send_bytes :: proc(socket: win.SOCKET, bytes: []u8) -> bool {
	rest := bytes
	for len(rest) > 0 {
		sent := win.send(socket, raw_data(rest), win.c_int(len(rest)), 0)
		if sent <= 0 do return false
		rest = rest[sent:]
	}
	return true
}

@(private = "file")
web_answer :: proc(socket: win.SOCKET, status, type, body: string) {
	web_send(socket, fmt.tprintf("HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n", status, type, len(body)))
	web_send(socket, body)
}

@(private = "file")
web_file :: proc(socket: win.SOCKET, type: string, parts: ..string) {
	path := join(script_dir(false), "files", join(..parts))
	bytes, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil {
		web_answer(socket, "500 Internal Server Error", "text/plain", path)
		return
	}
	web_answer(socket, "200 OK", type, string(bytes))
}

@(private = "file")
web_big :: proc(socket: win.SOCKET) {
	web_send(socket, fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: %d\r\nConnection: close\r\n\r\n\x89PNG\r\n\x1a\n", WEB_BIG_BYTES))
	chunk := make([]u8, 1 << 20, context.temp_allocator)
	for _ in 0 ..< WEB_BIG_BYTES >> 20 do web_send_bytes(socket, chunk) or_break
}

@(private = "file")
web_slow :: proc(guest: Web_Guest) {
	web_send(guest.socket, "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: 1000000\r\n\r\n\x89PNG\r\n\x1a\n")
	started := time.tick_now()
	for !sync.atomic_load(&guest.web.closing) && time.tick_since(started) < WEB_SLOW_LIMIT {
		if !web_send(guest.socket, "x") do return
		time.sleep(50 * time.Millisecond)
	}
}
