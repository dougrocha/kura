package model

import "core:fmt"
import "core:mem/virtual"
import "core:strings"

STORED_EXTENSIONS :: [?]string{".png", ".jpg", ".jpeg", ".jpe", ".jfif", ".gif", ".webp"}

VIDEO_EXTENSIONS :: [?]string{".mp4", ".m4v", ".mov", ".qt", ".avi", ".wmv", ".asf", ".mkv", ".webm", ".mpg", ".mpeg", ".3gp", ".3g2", ".ts", ".mts", ".m2ts"}

IMAGE_LIMIT :: 50 << 20

IMAGE_TOO_LARGE :: "Kura stores images up to 50 MB"

UNSUPPORTED_FORMAT :: "Kura stores PNG, JPEG, GIF and WebP images"

has_extension :: proc(path: string, extensions: []string) -> bool {
	ext := strings.to_lower(path_ext(path), context.temp_allocator)
	for known in extensions {
		if ext == known do return true
	}
	return false
}

is_stored_file :: proc(path: string) -> bool {
	stored := STORED_EXTENSIONS
	return has_extension(path, stored[:])
}

is_video_file :: proc(path: string) -> bool {
	videos := VIDEO_EXTENSIONS
	return has_extension(path, videos[:])
}

is_stored_data :: proc(data: []u8) -> bool {
	starts :: proc(data: []u8, magic: string) -> bool {
		return len(data) >= len(magic) && string(data[:len(magic)]) == magic
	}
	png := starts(data, "\x89PNG")
	jpeg := starts(data, "\xFF\xD8\xFF")
	gif := starts(data, "GIF8")
	webp := starts(data, "RIFF") && len(data) >= 12 && string(data[8:12]) == "WEBP"
	return png || jpeg || gif || webp
}

path_base :: proc(path: string) -> string {
	trimmed := strings.trim_right(path, "/\\")
	return trimmed[strings.last_index_any(trimmed, "/\\") + 1:]
}

path_ext :: proc(path: string) -> string {
	base := path_base(path)
	dot := strings.last_index_byte(base, '.')
	if dot <= 0 do return ""
	return base[dot:]
}

file_stem :: proc(name: string) -> string {
	base := path_base(name)
	return base[:len(base) - len(path_ext(base))]
}

url_last_component :: proc(url: string) -> string {
	rest := url
	if cut := strings.index(rest, "://"); cut >= 0 do rest = rest[cut + 3:]
	if cut := strings.index_any(rest, "?#"); cut >= 0 do rest = rest[:cut]
	slash := strings.index_byte(rest, '/')
	if slash < 0 do return ""
	path := rest[slash:]
	trimmed := strings.trim_right(path, "/")
	if trimmed == "" do return ""
	return trimmed[strings.last_index_byte(trimmed, '/') + 1:]
}

url_host :: proc(url: string) -> string {
	rest := url
	if cut := strings.index(rest, "://"); cut >= 0 do rest = rest[cut + 3:]
	if cut := strings.index_any(rest, "/?#"); cut >= 0 do rest = rest[:cut]
	if at := strings.last_index_byte(rest, '@'); at >= 0 do rest = rest[at + 1:]
	return rest
}

add_item_label :: proc(item: Add_Item) -> string {
	if item.label != "" do return item.label
	switch item.source {
	case .File:
		return path_base(item.path)
	case .Web:
		if last := url_last_component(item.url); last != "" do return last
		if host := url_host(item.url); host != "" do return host
		return item.url
	case .Data:
		if item.file_name != "" do return item.file_name
		return "pasted image"
	}
	return ""
}

add_summary_message :: proc(summary: Add_Summary, allocator := context.temp_allocator) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	switch len(summary.added) {
	case 0:
	case 1:
		append(&parts, fmt.tprintf("Added %s", summary.added[0]))
	case:
		append(&parts, fmt.tprintf("Added %s images", grouped(len(summary.added))))
	}
	switch {
	case len(summary.existing) == 0:
	case len(summary.existing) == 1 && len(summary.added) == 0 && len(summary.failed) == 0:
		append(&parts, fmt.tprintf("%s is already in Kura", summary.existing[0]))
	case:
		append(&parts, fmt.tprintf("%s already in Kura", grouped(len(summary.existing))))
	}
	switch len(summary.failed) {
	case 0:
	case 1:
		append(&parts, fmt.tprintf("Couldn't add %s: %s", summary.failed[0].label, summary.failed[0].reason))
	case:
		append(&parts, fmt.tprintf("Couldn't add %s: %s", grouped(len(summary.failed)), summary.failed[0].reason))
	}
	switch {
	case summary.cancelled == 0:
	case len(parts) == 0:
		append(&parts, "Cancelled")
	case:
		append(&parts, fmt.tprintf("Cancelled %s", grouped(summary.cancelled)))
	}
	return strings.join(parts[:], " · ", allocator)
}

add_run :: proc(m: ^Model) -> (run: ^Add_Run, ok: bool) {
	return &m.library.add.?
}

add_reloading :: proc(run: ^Add_Run) -> bool {
	_, reloading := run.step.(Add_Reloading)
	return reloading
}

add_images :: proc(m: ^Model, items: []Add_Item, now: f64) {
	arena := new_msg_arena()
	allocator := virtual.arena_allocator(arena)
	owned := make([]Add_Item, len(items), allocator)
	for item, i in items {
		owned[i] = Add_Item {
			source    = item.source,
			label     = strings.clone(item.label, allocator),
			path      = strings.clone(item.path, allocator),
			url       = strings.clone(item.url, allocator),
			data      = clone_bytes(item.data, allocator),
			fallback  = clone_bytes(item.fallback, allocator),
			file_name = strings.clone(item.file_name, allocator),
		}
	}
	on_add_requested(m, Add_Requested{arena = arena, items = owned}, now)
}

clone_bytes :: proc(data: []u8, allocator := context.allocator) -> []u8 {
	if len(data) == 0 do return nil
	owned := make([]u8, len(data), allocator)
	copy(owned, data)
	return owned
}

on_add_requested :: proc(m: ^Model, requested: Add_Requested, now: f64) {
	if len(requested.items) == 0 {
		if requested.empty != "" do show(m, requested.empty, .Error, now)
		free_msg_arena(requested.arena)
		return
	}
	if !guard_ready(m, .Add, 0, requested, now) do return
	begin_add(m, requested, now)
}

begin_add :: proc(m: ^Model, requested: Add_Requested, now: f64) {
	touch(m)
	if m.library.add != nil {
		append(&m.library.add_queue, requested)
		return
	}
	allocator := virtual.arena_allocator(requested.arena)
	m.library.add = Add_Run {
		arena = requested.arena,
		items = requested.items,
		summary = {
			added = make([dynamic]string, allocator),
			existing = make([dynamic]string, allocator),
			failed = make([dynamic]Add_Failure, allocator),
		},
	}
	send_item(m, &m.library.add.?, now)
}

send_item :: proc(m: ^Model, run: ^Add_Run, now: f64) {
	item := run.items[run.next]
	switch item.source {
	case .File:
		switch {
		case is_stored_file(item.path):
			run.step = Add_Sending{}
			library_request(m, .Add, Post_File{path = fx_string(item.path), file_name = fx_string(path_base(item.path))})
		case is_video_file(item.path):
			convert_item(m, run, item.path, .Video_To_Gif)
		case:
			convert_item(m, run, item.path, .To_Png)
		}
	case .Web:
		run.step = Add_Importing{library_request(m, .Add, Post_Import{url = fx_string(item.url)})}
	case .Data:
		send_bytes(m, run, item.data, item.file_name)
	}
}

send_bytes :: proc(m: ^Model, run: ^Add_Run, data: []u8, file_name: string) {
	if !is_stored_data(data) {
		convert_item(m, run, "", .To_Png)
		return
	}
	run.step = Add_Sending{}
	library_request(m, .Add, Post_Bytes{data = data, file_name = fx_string(file_name)})
}

convert_item :: proc(m: ^Model, run: ^Add_Run, path: string, kind: Convert_Kind) {
	m.library.conversions += 1
	run.step = Add_Converting {
		generation = m.library.conversions,
		fraction   = kind == .Video_To_Gif ? 0 : nil,
	}
	emit(m, Fx_Convert{path = fx_string(path), kind = kind, generation = m.library.conversions})
}

converting_data :: proc(m: ^Model, generation: u64) -> []u8 {
	run, _, ok := converting(m, generation)
	if !ok do return nil
	item := run.items[run.next]
	return item.source == .Web ? item.fallback : item.data
}

converting :: proc(m: ^Model, generation: u64) -> (run: ^Add_Run, step: ^Add_Converting, ok: bool) {
	run = add_run(m) or_return
	step = (&run.step.(Add_Converting)) or_return
	return run, step, step.generation == generation
}

on_convert_progress :: proc(m: ^Model, progress: Convert_Progress) {
	if _, step, ok := converting(m, progress.generation); ok do step.fraction = progress.fraction
}

converted_name :: proc(item: Add_Item, kind: Convert_Kind) -> string {
	base: string
	switch item.source {
	case .File:
		base = item.path
	case .Web:
		base = item.file_name != "" ? item.file_name : url_last_component(item.url)
	case .Data:
		base = item.file_name
	}
	if base == "" do return ""
	return strings.concatenate({file_stem(base), kind == .Video_To_Gif ? ".gif" : ".png"}, context.temp_allocator)
}

on_convert_done :: proc(m: ^Model, done: Convert_Done, now: f64) {
	run, _, ok := converting(m, done.generation)
	if !ok do return
	if done.error != "" {
		fail_item(m, run, done.error, now)
		return
	}
	item := run.items[run.next]
	run.step = Add_Sending{}
	if done.path == item.path {
		library_request(m, .Add, Post_File{path = fx_string(done.path), file_name = fx_string(path_base(done.path))})
		return
	}
	kind := Convert_Kind.To_Png
	if item.source == .File && is_video_file(item.path) do kind = .Video_To_Gif
	library_request(m, .Add, Post_File{path = fx_string(done.path), file_name = converted_name(item, kind)})
}

on_added :: proc(m: ^Model, added: Added, now: f64) {
	claim(m, added.tag)
	run := &m.library.add.?
	name := strings.clone(added.image.name, virtual.arena_allocator(run.arena))
	if added.created {
		append(&run.summary.added, name)
	} else {
		append(&run.summary.existing, name)
	}
	run.last = intern_key(m, added.image.hash)
	advance_add(m, run, now)
}

add_failed :: proc(m: ^Model, error: Api_Error, now: f64) {
	run := &m.library.add.?
	current := run.items[run.next]
	if _, importing := run.step.(Add_Importing); importing {
		if run.stopping {
			run.summary.cancelled += 1
			advance_add(m, run, now)
			return
		}
		if len(current.fallback) > 0 {
			send_bytes(m, run, current.fallback, current.file_name != "" ? current.file_name : url_last_component(current.url))
			return
		}
	}
	fail_item(m, run, error.code == "too_large" ? IMAGE_TOO_LARGE : without_address(error_text(error)), now)
}

without_address :: proc(reason: string) -> string {
	rest := strings.trim_prefix(reason, "could not fetch ")
	if len(rest) == len(reason) do return reason
	end := strings.index(rest, ": ")
	return end < 0 ? reason : rest[end + 2:]
}

fail_item :: proc(m: ^Model, run: ^Add_Run, reason: string, now: f64) {
	allocator := virtual.arena_allocator(run.arena)
	label := add_item_label(run.items[run.next])
	append(&run.summary.failed, Add_Failure{label = strings.clone(label, allocator), reason = strings.clone(reason, allocator)})
	advance_add(m, run, now)
}

advance_add :: proc(m: ^Model, run: ^Add_Run, now: f64) {
	run.next += 1
	if run.next < len(run.items) && !run.stopping {
		send_item(m, run, now)
		return
	}
	run.step = Add_Reloading{load(m)}
	try_finish_add(m, now)
}

cancel_add :: proc(m: ^Model, now: f64) {
	run, ok := add_run(m)
	if !ok || run.stopping do return
	for queued in m.library.add_queue {
		run.summary.cancelled += len(queued.items)
		free_msg_arena(queued.arena)
	}
	clear(&m.library.add_queue)
	if add_reloading(run) do return
	run.stopping = true
	run.summary.cancelled += len(run.items) - run.next - 1
	switch step in run.step {
	case Add_Converting:
		run.summary.cancelled += 1
		emit(m, Fx_Convert_Stop{})
		advance_add(m, run, now)
	case Add_Importing:
		emit(m, Fx_Http_Stop{call = Post_Import, generation = step.request})
	case Add_Sending, Add_Reloading:
	}
}

add_loaded :: proc(m: ^Model, generation: u64, now: f64) {
	run, ok := add_run(m)
	if !ok do return
	reloading, waits := &run.step.(Add_Reloading)
	if !waits || generation < (reloading.load.? or_else 0) do return
	reloading.load = nil
	try_finish_add(m, now)
}

try_finish_add :: proc(m: ^Model, now: f64) {
	run, ok := add_run(m)
	if !ok || (run.step != Add_Reloading{}) || !search_settled(m) do return
	finished := run^
	m.library.add = nil
	if last, added := finished.last.?; added && last in m.library.index {
		if _, visible := visible_position(m, last); !visible do set_search(m, "", now)
		m.library.selection = last
	}
	show(m, add_summary_message(finished.summary), len(finished.summary.failed) == 0 ? .Done : .Error, now)
	free_msg_arena(finished.arena)
	if len(m.library.add_queue) > 0 do begin_add(m, pop_front(&m.library.add_queue), now)
}
