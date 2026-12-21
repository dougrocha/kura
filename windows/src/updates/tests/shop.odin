package updates_tests

import "core:fmt"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import updates ".."

Shop :: struct {
	socket:   win.SOCKET,
	thread:   ^thread.Thread,
	manifest: []u8,
	setup:    []u8,
	promised: int,
	asked:    int,
	closing:  bool,
}

shop_open :: proc(shop: ^Shop, manifest: updates.Manifest, setup: []u8) -> (feed: updates.Feed, ok: bool) {
	shop.manifest, shop.setup, shop.promised = updates.manifest_write(manifest) or_return, setup, len(setup)
	info: win.WSADATA
	if win.WSAStartup(0x0202, &info) != 0 do return
	shop.socket = win.socket(win.AF_INET, win.SOCK_STREAM, win.IPPROTO_TCP)
	at: win.SOCKADDR_STORAGE_LH
	loopback := (^win.sockaddr_in)(&at)
	loopback.sin_family = win.ADDRESS_FAMILY(win.AF_INET)
	loopback.sin_addr = transmute(win.in_addr)[4]u8{127, 0, 0, 1}
	size := win.c_int(size_of(win.sockaddr_in))
	if win.bind(shop.socket, &at, size) != 0 || win.listen(shop.socket, 16) != 0 || win.getsockname(shop.socket, &at, &size) != 0 do return
	shop.thread = thread.create_and_start_with_poly_data(shop, shop_serve)
	return {host = "127.0.0.1", port = u16(loopback.sin_port), folder = "/preview/"}, true
}

shop_close :: proc(shop: ^Shop) {
	sync.atomic_store(&shop.closing, true)
	win.closesocket(shop.socket)
	thread.join(shop.thread)
	thread.destroy(shop.thread)
	win.WSACleanup()
}

@(private = "file")
shop_serve :: proc(shop: ^Shop) {
	for !sync.atomic_load(&shop.closing) {
		guest := win.accept(shop.socket, nil, nil)
		if guest == win.INVALID_SOCKET do continue
		shop.asked += 1
		request: [4096]u8
		read := win.recv(guest, &request[0], len(request), 0)
		asked := string(request[:max(read, 0)])
		switch {
		case strings.has_prefix(asked, "GET /preview/" + updates.MANIFEST + " "):
			shop_answer(guest, "200 OK", shop.manifest, len(shop.manifest))
		case strings.has_prefix(asked, "GET /preview/Kura-Setup-"):
			shop_answer(guest, "200 OK", shop.setup, shop.promised)
		case:
			shop_answer(guest, "404 Not Found", nil, 0)
		}
		win.closesocket(guest)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
shop_answer :: proc(guest: win.SOCKET, status: string, body: []u8, promised: int) {
	head := fmt.tprintf("HTTP/1.1 %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n", status, promised)
	for part in ([2][]u8{transmute([]u8)head, body}) {
		for rest := part; len(rest) > 0; {
			sent := win.send(guest, raw_data(rest), win.c_int(len(rest)), 0)
			if sent <= 0 do return
			rest = rest[sent:]
		}
	}
}
