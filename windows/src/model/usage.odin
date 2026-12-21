package model

import "core:encoding/json"
import "core:math"
import "core:slice"
import "core:strings"

USAGE_HALF_LIFE :: 7 * 24 * 3600

usage_wall :: proc(m: ^Model, now: f64) -> f64 {
	return m.usage_epoch + now
}

usage_score :: proc(entry: Maybe(Usage_Entry), wall: f64) -> f64 {
	used, ok := entry.?
	if !ok do return 0
	weeks := max(wall - f64(used.last), 0) / USAGE_HALF_LIFE
	return f64(used.count) * math.pow(0.5, weeks)
}

usage_rank :: proc(images: []Image, usage: map[string]Usage_Entry, wall: f64, out: ^[dynamic]int) {
	Ranked :: struct {
		offset: int,
		score:  f64,
	}
	ranked := make([]Ranked, len(images), context.temp_allocator)
	for image, offset in images {
		entry, used := usage[image.hash]
		ranked[offset] = Ranked{offset, used ? usage_score(entry, wall) : 0}
	}
	slice.sort_by(ranked, proc(a, b: Ranked) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.offset < b.offset
	})
	for r in ranked do append(out, r.offset)
}

usage_record :: proc(m: ^Model, hash: string, now: f64) {
	if hash == "" do return
	stamp := i64(usage_wall(m, now))
	if entry, ok := &m.usage[hash]; ok {
		entry.count += 1
		entry.last = stamp
	} else {
		m.usage[strings.clone(hash)] = Usage_Entry{count = 1, last = stamp}
	}
	m.revision += 1
	emit(m, Fx_Persist{target = .Usage})
}

usage_destroy :: proc(usage: ^map[string]Usage_Entry) {
	for hash in usage do delete(hash)
	delete(usage^)
	usage^ = nil
}

usage_write :: proc(b: ^strings.Builder, usage: map[string]Usage_Entry) {
	options := json.Marshal_Options {
		sort_maps_by_key = true,
	}
	err := json.marshal_to_builder(b, usage, &options)
	assert(err == nil)
}

usage_read :: proc(data: []u8, allocator := context.allocator) -> (usage: map[string]Usage_Entry, ok: bool) {
	usage = make(map[string]Usage_Entry, allocator)
	if !json_read(data, &usage, allocator) {
		usage_destroy(&usage)
		return nil, false
	}
	return usage, true
}
