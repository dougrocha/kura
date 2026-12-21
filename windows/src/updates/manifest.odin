package updates

import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"

MANIFEST :: "Kura-Preview.json"

MANIFEST_MOST :: 4 << 10

SETUP_MOST :: 256 << 20

Manifest :: struct {
	build:  int,
	commit: string,
	file:   string,
	size:   int,
	sha256: string,
}

setup_name :: proc(build: int, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("Kura-Setup-%d.exe", build, allocator = allocator)
}

manifest_of :: proc(build: int, commit: string, setup: []u8, allocator := context.temp_allocator) -> Manifest {
	digest := hash.hash_bytes(.SHA256, setup, context.temp_allocator)
	return {build = build, commit = commit, file = setup_name(build, allocator), size = len(setup), sha256 = string(hex.encode(digest, allocator))}
}

manifest_write :: proc(m: Manifest, allocator := context.temp_allocator) -> (text: []u8, ok: bool) {
	err: json.Marshal_Error
	text, err = json.marshal(m, {pretty = true}, allocator)
	return text, err == nil
}

manifest_read :: proc(text: []u8, allocator := context.temp_allocator) -> (m: Manifest, ok: bool) {
	if json.unmarshal(text, &m, allocator = allocator) != nil do return
	named := m.build > 0 && m.file == setup_name(m.build)
	return m, named && m.size > 0 && m.size <= SETUP_MOST && len(m.sha256) == 2 * hash.DIGEST_SIZES[.SHA256]
}
