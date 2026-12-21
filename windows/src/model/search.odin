package model

import "core:mem/virtual"
import "core:strings"

SEARCH_TOO_OLD :: "This server is too old to search. Update Kura."

search_query :: proc(m: ^Model) -> string {
	return strings.trim_space(m.library.search.text)
}

search_settled :: proc(m: ^Model) -> bool {
	return m.library.search.settled == m.library.search.generation
}

set_search :: proc(m: ^Model, text: string, now: f64) {
	replace_string(&m.library.search.text, text)
	refresh_visible(m, now)
}

retry_search :: proc(m: ^Model, now: f64) {
	refresh_visible(m, now)
}

clear_hits :: proc(m: ^Model) {
	m.library.hits = nil
	clear(&m.library.snippets)
	free_msg_arena(m.library.search_arena)
	m.library.search_arena = nil
}

refresh_visible :: proc(m: ^Model, now: f64) {
	search := &m.library.search
	query := search_query(m)
	if query == "" {
		search.generation += 1
		search.settled = search.generation
		clear_hits(m)
		replace_string(&search.error, "")
	} else if is_ready(m) {
		search.generation += 1
		library_request(m, .Search, Get_Search{query = fx_string(query)}, generation = search.generation)
	} else {
		search.generation += 1
		search.settled = search.generation
		clear_hits(m)
	}
	rebuild_visible(m)
	search_progressed(m, now)
}

contains_fold :: proc(text, query: string) -> bool {
	return strings.contains(strings.to_lower(text, context.temp_allocator), strings.to_lower(query, context.temp_allocator))
}

matches_locally :: proc(image: Image, query: string) -> bool {
	if contains_fold(image.name, query) do return true
	for tag in image.tags {
		if contains_fold(tag, query) do return true
	}
	return false
}

searching_locally :: proc(m: ^Model) -> bool {
	return m.library.hits == nil && (!is_ready(m) || m.library.search.error != "") && search_query(m) != ""
}

rebuild_visible :: proc(m: ^Model) {
	lib := &m.library
	clear(&lib.visible)
	query := search_query(m)
	hits, searched := lib.hits.?
	switch {
	case searched:
		for key in hits {
			if position, ok := lib.index[key]; ok do append(&lib.visible, position)
		}
	case searching_locally(m):
		for image, position in lib.images {
			if matches_locally(image, query) do append(&lib.visible, position)
		}
	case:
		for _, position in lib.images do append(&lib.visible, position)
	}
	if wanted, waiting := lib.wanted.?; waiting && lib.has_library && (query == "" || searched) {
		lib.selection = wanted
		lib.wanted = nil
	}
	lib.selection = selection_keeping(m, lib.selection)
	touch(m)
}

visible_position :: proc(m: ^Model, key: Image_Key) -> (row: int, ok: bool) {
	for position, index in m.library.visible {
		if m.library.images[position].key == key do return index, true
	}
	return -1, false
}

selection_keeping :: proc(m: ^Model, key: Image_Key) -> Image_Key {
	if _, ok := visible_position(m, key); ok do return key
	if len(m.library.visible) == 0 do return 0
	return m.library.images[m.library.visible[0]].key
}

neighbor :: proc(m: ^Model, key: Image_Key) -> Image_Key {
	row, ok := visible_position(m, key)
	if !ok do return 0
	visible := m.library.visible
	if row + 1 < len(visible) do return m.library.images[visible[row + 1]].key
	if row > 0 do return m.library.images[visible[row - 1]].key
	return 0
}

select :: proc(m: ^Model, key: Image_Key) {
	m.library.selection = key
	m.library.wanted = nil
	touch(m)
}

visible_image :: proc(m: ^Model, row: int) -> ^Image {
	return &m.library.images[m.library.visible[row]]
}

selected_image :: proc(m: ^Model) -> (image: ^Image, ok: bool) {
	row := visible_position(m, m.library.selection) or_return
	return visible_image(m, row), true
}

on_search_done :: proc(m: ^Model, done: Search_Done, now: f64) {
	found := claim(m, done.tag)
	if found.generation != m.library.search.generation {
		free_msg_arena(done.arena)
		return
	}
	lib := &m.library
	lib.search.settled = found.generation
	clear_hits(m)
	lib.search_arena = done.arena
	hits := make([]Image_Key, len(done.hits), virtual.arena_allocator(done.arena))
	for hit, position in done.hits {
		key := intern_key(m, hit.hash)
		hits[position] = key
		if snippet, has := hit.snippet.?; has && key not_in lib.snippets do lib.snippets[key] = snippet
	}
	lib.hits = hits
	replace_string(&lib.search.error, "")
	rebuild_visible(m)
	search_progressed(m, now)
}

search_failed :: proc(m: ^Model, generation: u64, error: Api_Error, now: f64) {
	lib := &m.library
	if generation != lib.search.generation do return
	lib.search.settled = generation
	replace_string(&lib.search.error, error.code == "no_route" ? SEARCH_TOO_OLD : error_text(error))
	clear_hits(m)
	rebuild_visible(m)
	search_progressed(m, now)
}

pick_best_match :: proc(m: ^Model, now: f64) {
	touch(m)
	if !search_settled(m) {
		m.library.best_match_waiting = true
		return
	}
	m.library.best_match_waiting = false
	if len(m.library.visible) == 0 do return
	m.library.selection = visible_image(m, 0).key
	pick(m, m.library.selection, now)
}

search_progressed :: proc(m: ^Model, now: f64) {
	if !search_settled(m) do return
	if m.library.best_match_waiting do pick_best_match(m, now)
	try_finish_add(m, now)
}
