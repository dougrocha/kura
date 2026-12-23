package updates_tests

import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import updates ".."
import "../../setup"

Shop :: struct {
	socket:   win.SOCKET,
	thread:   ^thread.Thread,
	latest:   string,
	setup:    []u8,
	promised: int,
	asked:    int,
	stalls:   bool,
	closing:  bool,
}

release_of :: proc(build: int, setup: []u8, allocator := context.temp_allocator) -> updates.Release {
	digest := hash.hash_bytes(.SHA256, setup, context.temp_allocator)
	return {build = build, tag = fmt.aprintf("v0.1.%d", build, allocator = allocator), size = len(setup), sha256 = string(hex.encode(digest, allocator))}
}

latest_text :: proc(r: updates.Release, file := setup.SETUP_EXE, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(
		`{{"tag_name":"%s","author":{{"id":1}},"draft":false,"assets":[{{"name":"kura-macos-arm64.dmg","size":5,"digest":null}},{{"name":"%s","size":%d,"digest":"sha256:%s","uploader":{{"id":1}}}}],"body":null}}`,
		r.tag, file, r.size, r.sha256, allocator = allocator,
	)
}

shop_open :: proc(shop: ^Shop, latest: string, setup: []u8) -> (feed: updates.Feed, ok: bool) {
	shop.latest, shop.setup, shop.promised = latest, setup, len(setup)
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
	return feed_at(u16(loopback.sin_port)), true
}

feed_at :: proc(port: u16) -> updates.Feed {
	return {port = port, asks = "127.0.0.1", latest = "/latest", downloads = "127.0.0.1", folder = "/download/"}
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
		sync.atomic_add(&shop.asked, 1)
		request: [4096]u8
		read := win.recv(guest, &request[0], len(request), 0)
		asked := string(request[:max(read, 0)])
		switch {
		case strings.has_prefix(asked, "GET /latest "):
			shop_answer(guest, "200 OK", transmute([]u8)shop.latest, len(shop.latest))
		case strings.has_prefix(asked, "GET /download/v0.1.") && strings.contains(asked, "/" + setup.SETUP_EXE + " "):
			shop_answer(guest, "200 OK", shop.setup, shop.promised)
			if sync.atomic_load(&shop.stalls) do wait_for_hangup(guest)
		case:
			shop_answer(guest, "404 Not Found", nil, 0)
		}
		win.closesocket(guest)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
wait_for_hangup :: proc(guest: win.SOCKET) {
	patience := win.DWORD(30_000)
	win.setsockopt(guest, win.SOL_SOCKET, win.SO_RCVTIMEO, &patience, size_of(patience))
	byte: [1]u8
	win.recv(guest, &byte[0], len(byte), 0)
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
