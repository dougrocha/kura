package updates

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "../setup"

RELEASE_MOST :: 1 << 20

SETUP_MOST :: 256 << 20

DIGEST_KIND :: "sha256:"

Release :: struct {
	build:  int,
	tag:    string,
	size:   int,
	sha256: string,
}

@(private = "file")
Answer :: struct {
	tag_name: string,
	assets:   []Asset,
}

@(private = "file")
Asset :: struct {
	name:   string,
	size:   int,
	digest: string,
}

release_read :: proc(text: []u8, allocator := context.temp_allocator) -> (r: Release, ok: bool) {
	answer: Answer
	if json.unmarshal(text, &answer, allocator = allocator) != nil do return
	r.tag = answer.tag_name
	r.build = build_of(r.tag) or_return
	for asset in answer.assets {
		if asset.name != setup.SETUP_EXE do continue
		r.size, r.sha256 = asset.size, strings.trim_prefix(asset.digest, DIGEST_KIND)
		return r, r.size > 0 && r.size <= SETUP_MOST && strings.has_prefix(asset.digest, DIGEST_KIND) && len(r.sha256) == 64
	}
	return {tag = r.tag}, true
}

@(private = "file")
build_of :: proc(tag: string) -> (build: int, ok: bool) {
	if !strings.has_prefix(tag, "v") do return
	numbers := strings.split(tag[1:], ".", context.temp_allocator)
	if len(numbers) != 3 do return
	for number in numbers {
		if number == "" || len(number) > 9 || strings.trim_left(number, "0123456789") != "" do return
	}
	return strconv.parse_int(numbers[2], 10)
}
