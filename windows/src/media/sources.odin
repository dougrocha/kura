#+build windows
package media

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"

import "../model"
import "../net"
import "../sys"

FETCH_TIMEOUT_MS :: 60_000

THUMBNAIL_EXTENSIONS :: [2]string{"jpg", "png"}

Variant :: enum u8 {
	Thumb_64,
	Thumb_128,
	Thumb_256,
	Preview,
}

Thumbnail_File :: struct {
	side: int,
	name: string,
}

GRID_FILE :: Thumbnail_File{256, "grid"}

PREVIEW_FILE :: Thumbnail_File{1000, "preview"}

THUMB_SIDES := [Variant]int {
	.Thumb_64  = 64,
	.Thumb_128 = 128,
	.Thumb_256 = 256,
	.Preview   = 1000,
}

Source :: struct {
	folder: string,
	hash:   string,
	file:   Thumbnail_File,
	path:   string,
	server: Maybe(net.Endpoint),
}

Fetch_Error :: enum u8 {
	None,
	Unreachable,
	Refused,
}

thumb_variant :: proc(box: f32) -> Variant {
	if box <= f32(THUMB_SIDES[.Thumb_64]) do return .Thumb_64
	if box <= f32(THUMB_SIDES[.Thumb_128]) do return .Thumb_128
	return .Thumb_256
}

file_for :: proc(variant: Variant) -> Thumbnail_File {
	return variant == .Preview ? PREVIEW_FILE : GRID_FILE
}

cover_side :: proc(width, height, side: int) -> int {
	shorter, longer := min(width, height), max(width, height)
	if shorter <= side do return longer
	return int(math.ceil(f64(longer) * f64(side) / f64(shorter)))
}

cover_uv :: proc(size, box: [2]f32) -> [4]f32 {
	if size.x <= 0 || size.y <= 0 || box.x <= 0 || box.y <= 0 do return {0, 0, 1, 1}
	scale := max(box.x / size.x, box.y / size.y)
	seen := box / (size * scale)
	return {(1 - seen.x) / 2, (1 - seen.y) / 2, (1 + seen.x) / 2, (1 + seen.y) / 2}
}

is_hash :: proc(hash: string) -> bool {
	if hash == "" do return false
	for c in hash {
		switch c {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	return true
}

thumbnail_path :: proc(url: string, file: Thumbnail_File, allocator := context.allocator) -> string {
	separator := strings.contains_rune(url, '?') ? "&" : "?"
	return strings.concatenate({url, separator, "size=", file.name}, allocator)
}

source_destroy :: proc(source: ^Source, allocator: mem.Allocator) {
	delete(source.folder, allocator)
	delete(source.hash, allocator)
	delete(source.path, allocator)
	if server, known := source.server.?; known do delete(server.host, allocator)
	source^ = {}
}

read_thumbnail :: proc(source: Source, allocator: mem.Allocator) -> (data: []u8, found: bool) {
	if source.folder == "" || !is_hash(source.hash) do return
	for extension in THUMBNAIL_EXTENSIONS {
		path := fmt.tprintf("%s\\%s-%d.%s", source.folder, source.hash, source.file.side, extension)
		read, err := os.read_entire_file(path, allocator)
		if err == nil do return read, true
	}
	return
}

decode_thumbnail :: proc(data: []u8, variant: Variant, allocator: mem.Allocator) -> (chain: Mip_Chain, ok: bool) {
	facts := read_facts(data) or_return
	side := min(file_for(variant).side, cover_side(facts.width, facts.height, THUMB_SIDES[variant]))
	bitmap := decode_still(data, side, allocator) or_return
	defer delete(bitmap.pixels, allocator)
	return mip_chain(bitmap, allocator)
}

read_facts_file :: proc(path: string) -> Maybe(model.Facts) {
	data, err := os.read_entire_file(path, runtime.heap_allocator())
	if err != nil do return nil
	defer delete(data, runtime.heap_allocator())
	facts, ok := read_facts(data)
	return ok ? facts : nil
}

fetch :: proc(p: ^Pool, server: net.Endpoint, path: string, allocator: mem.Allocator) -> (data: []u8, err: Fetch_Error) {
	context.allocator = context.temp_allocator
	session := pool_session(p)
	if session == nil do return nil, .Unreachable
	x := net.Exchange{request = sys.winhttp_new_request()}
	defer net.exchange_close(&x)
	if !pool_track(p, &x) do return nil, .Unreachable
	defer pool_untrack(p, &x)
	if !net.exchange_open(&x, session, server, .GET, path, FETCH_TIMEOUT_MS) do return nil, .Unreachable
	if !net.exchange_send(&x) do return nil, .Unreachable
	response, _, received := net.receive_head(&x, .Library)
	if !received do return nil, .Unreachable
	if !net.is_success(response.status) {
		net.read_body(&x, .Library)
		return nil, .Refused
	}
	body, _, read := net.read_body(&x, .Library, allocator, model.IMAGE_LIMIT)
	if !read do return nil, .Unreachable
	return body, .None
}
