package model

import "core:mem/virtual"
import "core:slice"
import "core:strings"

LIBRARY_REQUESTS :: u64(1) << 48

STARTUP_WAIT :: 5.0

RELOAD_DEBOUNCE :: 0.15

RELOAD_RETRY :: 2.0

CONFIG_REFRESH_DELAY :: 1.0

DEADLINE_SLACK :: 0.001

new_msg_arena :: proc() -> ^virtual.Arena {
	return new(virtual.Arena)
}

free_msg_arena :: proc(arena: ^virtual.Arena) {
	if arena == nil do return
	virtual.arena_destroy(arena)
	free(arena)
}

replace_string :: proc(target: ^string, value: string) {
	owned := strings.clone(value)
	delete(target^)
	target^ = owned
}

fx_string :: proc(value: string) -> string {
	return strings.clone(value, context.temp_allocator)
}

keep_string :: proc(m: ^Model, value: string) -> string {
	return strings.clone(value, virtual.arena_allocator(&m.keys.arena))
}

intern_key :: proc(m: ^Model, hash: string) -> Image_Key {
	if key, ok := m.keys.keys[hash]; ok do return key
	if len(m.keys.hashes) == 0 do append(&m.keys.hashes, "")
	owned := keep_string(m, hash)
	key := Image_Key(len(m.keys.hashes))
	append(&m.keys.hashes, owned)
	m.keys.keys[owned] = key
	return key
}

key_hash :: proc(m: ^Model, key: Image_Key) -> string {
	if key == 0 do return ""
	return m.keys.hashes[key]
}

touch :: proc(m: ^Model) {
	m.revision += 1
	m.library.revision += 1
}

image_for :: proc(m: ^Model, key: Image_Key) -> (image: ^Image, ok: bool) {
	position := m.library.index[key] or_return
	return &m.library.images[position], true
}

image_name :: proc(m: ^Model, key: Image_Key) -> string {
	if image, ok := image_for(m, key); ok do return image.name
	return "image"
}

is_ready :: proc(m: ^Model) -> bool {
	_, ok := m.library.connection.(Ready)
	return ok
}

is_starting :: proc(m: ^Model) -> bool {
	_, ok := m.library.connection.(Starting)
	return ok
}

library_error :: proc(m: ^Model) -> string {
	if failed, ok := m.library.connection.(Failed); ok do return failed.message
	return m.library.load_error
}

cant_open :: proc(m: ^Model) -> bool {
	return library_error(m) != "" && len(m.library.images) == 0
}

is_opening :: proc(m: ^Model) -> bool {
	return is_starting(m) && !m.library.has_library
}

scan_title :: proc(image: ^Image) -> string {
	caption, ok := image.caption.?
	if !ok || caption.text == "" do return "Scan for Text"
	return caption.source == .Manual ? "Replace with Scan…" : "Scan Again"
}

library_request :: proc(m: ^Model, call: Library_Call, args: Http_Args, key := Image_Key(0), generation: u64 = 0, moved_to: Maybe(Image_Key) = nil) -> u64 {
	m.library.request_seq += 1
	id := LIBRARY_REQUESTS + m.library.request_seq
	m.library.requests[id] = Library_Request {
		call       = call,
		key        = key,
		generation = generation,
		moved_to   = moved_to,
	}
	request(m, .Library, args, key, id)
	return id
}

claim :: proc(m: ^Model, tag: Request_Tag) -> Library_Request {
	assert(tag.generation in m.library.requests, "a library request is answered exactly once")
	_, found := delete_key(&m.library.requests, tag.generation)
	return found
}

error_text :: proc(error: Api_Error) -> string {
	if error.message != "" do return error.message
	if error.code != "" do return error.code
	return "Kura didn't answer"
}

on_server_ready :: proc(m: ^Model, ready: Server_Ready, now: f64) {
	free_msg_arena(m.library.connection_arena)
	m.library.connection_arena = ready.arena
	m.library.connection = Ready {
		url        = ready.url,
		sync       = ready.sync,
		started_at = now,
		owned      = ready.owned,
	}
	replace_string(&m.library.load_error, "")
	emit(m, Fx_Events{follow = true, url = fx_string(ready.url)})
	emit(m, Fx_Timer{timer = .Config_Refresh, delay = CONFIG_REFRESH_DELAY})
	refresh_visible(m, now)
	run_deferred(m, now)
}

lose_server :: proc(m: ^Model, arena: ^virtual.Arena, message: string, now: f64) {
	free_msg_arena(m.library.connection_arena)
	m.library.connection_arena = arena
	m.library.connection = Failed {
		message = message,
	}
	emit(m, Fx_Events{follow = false})
	rebuild_visible(m)
	fail_deferred(m, now)
}

on_server_exited :: proc(m: ^Model, exited: Server_Exited, now: f64) {
	lose_server(m, exited.arena, exited.message != "" ? exited.message : "Kura stopped", now)
}

on_server_failed :: proc(m: ^Model, failed: Server_Failed, now: f64) {
	lose_server(m, failed.arena, failed.message != "" ? failed.message : "Kura couldn't start", now)
}

retry :: proc(m: ^Model, now: f64) {
	replace_string(&m.library.load_error, "")
	switch _ in m.library.connection {
	case Failed:
		free_msg_arena(m.library.connection_arena)
		m.library.connection_arena = nil
		m.library.connection = Starting {
			since = now,
		}
		emit(m, Fx_Server{})
	case Ready:
		load(m)
	case Starting:
	}
}

restart_server :: proc(m: ^Model, now: f64) {
	ready, owned := m.library.connection.(Ready)
	if (!owned || !ready.owned) && library_error(m) == "" do return
	emit(m, Fx_Server{})
	emit(m, Fx_Events{follow = false})
	free_msg_arena(m.library.connection_arena)
	m.library.connection_arena = nil
	m.library.connection = Starting {
		since = now,
	}
	replace_string(&m.library.load_error, "")
	captions_cancel(m)
	refresh_visible(m, now)
}

show_unreachable :: proc(m: ^Model, now: f64) {
	show(m, "Can't reach Kura", .Error, now, "Try Again", .Retry)
}

guard_ready :: proc(m: ^Model, kind: Deferred_Kind, key: Image_Key, add: Add_Requested, now: f64) -> bool {
	switch _ in m.library.connection {
	case Ready:
		return true
	case Starting:
		append(&m.library.deferred, Deferred{kind = kind, key = key, add = add, deadline = now + STARTUP_WAIT})
		if len(m.library.deferred) == 1 do emit(m, Fx_Timer{timer = .Startup_Wait, delay = STARTUP_WAIT})
	case Failed:
		free_msg_arena(add.arena)
		show_unreachable(m, now)
	}
	return false
}

run_deferred :: proc(m: ^Model, now: f64) {
	if len(m.library.deferred) == 0 do return
	waiting := m.library.deferred
	m.library.deferred = {}
	emit(m, Fx_Timer{timer = .Startup_Wait, cancel = true})
	for item in waiting {
		switch item.kind {
		case .Copy:
			copy_image(m, item.key, now)
		case .Pick:
			pick(m, item.key, now)
		case .Delete:
			delete_image(m, item.key, now)
		case .Add:
			begin_add(m, item.add, now)
		}
	}
	delete(waiting)
}

drop_deferred :: proc(m: ^Model, up_to: int) {
	for item in m.library.deferred[:up_to] do free_msg_arena(item.add.arena)
	remove_range(&m.library.deferred, 0, up_to)
}

fail_deferred :: proc(m: ^Model, now: f64) {
	if len(m.library.deferred) == 0 do return
	drop_deferred(m, len(m.library.deferred))
	emit(m, Fx_Timer{timer = .Startup_Wait, cancel = true})
	show_unreachable(m, now)
}

expire_deferred :: proc(m: ^Model, now: f64) {
	expired := 0
	for item in m.library.deferred {
		if item.deadline > now + DEADLINE_SLACK do break
		expired += 1
	}
	if expired == 0 do return
	drop_deferred(m, expired)
	show(m, "Kura is still starting", .Error, now)
	if len(m.library.deferred) > 0 do emit(m, Fx_Timer{timer = .Startup_Wait, delay = m.library.deferred[0].deadline - now})
}

reload_due :: proc(m: ^Model) {
	if !m.library.reload_armed do return
	m.library.reload_armed = false
	m.library.reload_dirty = false
	m.library.reload_running = load(m)
}

on_events_poke :: proc(m: ^Model) {
	m.library.reload_dirty = true
	if !m.library.reload_armed && m.library.reload_running == nil do arm_reload(m)
}

arm_reload :: proc(m: ^Model, delay := RELOAD_DEBOUNCE) {
	m.library.reload_armed = true
	emit(m, Fx_Timer{timer = .Reload_Debounce, delay = delay})
}

load :: proc(m: ^Model) -> Maybe(u64) {
	if !is_ready(m) do return nil
	m.library.load_generation += 1
	library_request(m, .Load, Get_Images{}, generation = m.library.load_generation)
	return m.library.load_generation
}

finish_load_round :: proc(m: ^Model, generation: u64, now: f64) {
	if generation == m.library.reload_running {
		m.library.reload_running = nil
		if m.library.reload_dirty && !m.library.reload_armed do arm_reload(m)
	}
	add_loaded(m, generation, now)
}

release_images :: proc(m: ^Model) {
	free_msg_arena(m.library.arena)
	m.library.arena = nil
	for arena in m.library.patches do free_msg_arena(arena)
	clear(&m.library.patches)
}

reindex :: proc(m: ^Model) {
	clear(&m.library.index)
	for image, position in m.library.images {
		if image.key not_in m.library.index do m.library.index[image.key] = position
	}
}

on_images_loaded :: proc(m: ^Model, loaded: Images_Loaded, now: f64) {
	found := claim(m, loaded.tag)
	if found.generation < m.library.loaded_generation {
		free_msg_arena(loaded.arena)
		finish_load_round(m, found.generation, now)
		return
	}
	m.library.loaded_generation = found.generation
	for &image in loaded.images do image.key = intern_key(m, image.hash)
	release_images(m)
	m.library.arena = loaded.arena
	m.library.images = loaded.images
	reindex(m)
	replace_string(&m.library.load_error, "")
	m.library.has_library = true
	refresh_visible(m, now)
	emit(m, Fx_Persist{target = .Snapshot})
	learn_facts(m)
	captions_reconcile(m)
	finish_load_round(m, found.generation, now)
}

patch_image :: proc(m: ^Model, image: Image, arena: ^virtual.Arena, search: bool, now: f64) {
	append(&m.library.patches, arena)
	key := intern_key(m, image.hash)
	position, ok := m.library.index[key]
	if !ok do return
	m.library.images[position] = image
	m.library.images[position].key = key
	if search {
		refresh_visible(m, now)
	} else {
		rebuild_visible(m)
	}
}

remove_image :: proc(m: ^Model, key: Image_Key) {
	position, ok := m.library.index[key]
	if !ok do return
	images := m.library.images
	copy(images[position:], images[position + 1:])
	m.library.images = images[:len(images) - 1]
	reindex(m)
	delete_key(&m.library.facts, key)
	rebuild_visible(m)
}

on_image_changed :: proc(m: ^Model, changed: Image_Changed, now: f64) {
	mine := changed.tag.owner == .Library
	if mine do claim(m, changed.tag)
	if mine && changed.tag.generation == m.library.edit.id {
		m.library.edit.running = false
		m.library.edit.failure = .None
		replace_string(&m.library.edit.message, "")
	}
	patch_image(m, changed.image, changed.arena, mine, now)
}

on_request_done :: proc(m: ^Model, done: Request_Done, now: f64) {
	found := claim(m, done.tag)
	show(m, strings.concatenate({"Deleted ", image_name(m, found.key)}, context.temp_allocator), .Done, now)
	remove_image(m, found.key)
}

on_request_failed :: proc(m: ^Model, failed: Request_Failed, now: f64) {
	found := claim(m, failed.tag)
	switch found.call {
	case .Load:
		replace_string(&m.library.load_error, error_text(failed.error))
		finish_load_round(m, found.generation, now)
		if is_ready(m) && !m.library.reload_armed do arm_reload(m, RELOAD_RETRY)
	case .Search:
		search_failed(m, found.generation, failed.error, now)
	case .Copy:
		if copying, waits := copy_awaited(m, failed.tag.generation); waits do copy_failed(m, copying, now)
	case .Facts:
		if found.key == m.library.learning_now {
			m.library.learning_now = nil
			learn_next(m)
		}
	case .Edit:
		edit_failed(m, failed.tag.generation, failed.error, now)
	case .Delete:
		name := image_name(m, found.key)
		if failed.error.code == "not_found" {
			show(m, strings.concatenate({name, " was already deleted"}, context.temp_allocator), .Done, now)
			remove_image(m, found.key)
		} else {
			if _, visible := visible_position(m, found.key); visible && found.moved_to == m.library.selection do m.library.selection = found.key
			show(m, strings.concatenate({"Couldn't delete ", name}, context.temp_allocator), .Error, now)
		}
	case .Add:
		add_failed(m, failed.error, now)
	case .Drag:
		drag_failed(m, failed.tag, now)
	}
}

copy_image :: proc(m: ^Model, key: Image_Key, now: f64) -> bool {
	return start_copy(m, key, .Stay, now)
}

pick :: proc(m: ^Model, key: Image_Key, now: f64) -> bool {
	return start_copy(m, key, .Hide_Main, now)
}

start_copy :: proc(m: ^Model, key: Image_Key, goal: Copy_Goal, now: f64) -> bool {
	image := image_for(m, key) or_return
	if !guard_ready(m, goal == .Hide_Main ? .Pick : .Copy, key, {}, now) do return false
	begin_copy(m, image, goal)
	return true
}

begin_copy :: proc(m: ^Model, image: ^Image, goal: Copy_Goal) {
	touch(m)
	id := library_request(m, .Copy, get_file(image, goal == .Paste ? .Paste : .Copy), image.key)
	m.library.copying = Copying{image.key, goal, id}
}

copy_awaited :: proc(m: ^Model, id: u64) -> (copying: Copying, ok: bool) {
	copying = m.library.copying.? or_return
	return copying, copying.id == id
}

copy_failed :: proc(m: ^Model, copying: Copying, now: f64) {
	m.library.copying = nil
	switch copying.goal {
	case .Stay, .Hide_Main:
		show(m, strings.concatenate({"Couldn't copy ", image_name(m, copying.key)}, context.temp_allocator), .Error, now)
	case .Quick_Pick, .Quick_Pick_Left, .Paste:
		launcher_copy_failed(m, copying)
	}
}

copied :: proc(m: ^Model, key: Image_Key, now: f64) {
	usage_record(m, key_hash(m, key), now)
	show(m, strings.concatenate({"Copied ", image_name(m, key)}, context.temp_allocator), .Done, now)
	m.library.last_copy = {key, now}
}

get_file :: proc(image: ^Image, purpose: File_Purpose) -> Get_File {
	return {file_url = fx_string(image.file_url), name = fx_string(image.name), purpose = purpose}
}

on_file_ready :: proc(m: ^Model, ready: File_Ready) {
	found := claim(m, ready.tag)
	#partial switch found.call {
	case .Copy:
		if _, waits := copy_awaited(m, ready.tag.generation); !waits do return
		emit(m, Fx_Clipboard_Write{key = found.key, generation = ready.tag.generation, path = fx_string(ready.path)})
	case .Facts:
		emit(m, Fx_Facts{key = found.key, path = fx_string(ready.path)})
	case .Drag:
		drag_ready(m, ready.tag, ready.path)
	}
}

on_clipboard_written :: proc(m: ^Model, written: Clipboard_Written, now: f64) {
	copying, waits := copy_awaited(m, written.generation)
	if !waits do return
	if !written.ok {
		copy_failed(m, copying, now)
		return
	}
	m.library.copying = nil
	switch copying.goal {
	case .Paste:
		launcher_close(m, now)
		emit(m, Fx_Paste{key = copying.key})
		return
	case .Quick_Pick:
		launcher_close(m, now)
	case .Hide_Main:
		if settings_hides_after_copy(m) do emit(m, Fx_Window{action = .Hide_Main})
	case .Stay, .Quick_Pick_Left:
	}
	copied(m, copying.key, now)
}

delete_image :: proc(m: ^Model, key: Image_Key, now: f64) {
	image, ok := image_for(m, key)
	if !ok || !guard_ready(m, .Delete, key, {}, now) do return
	touch(m)
	moved_to: Maybe(Image_Key)
	if m.library.selection == key {
		m.library.selection = neighbor(m, key)
		moved_to = m.library.selection
	}
	library_request(m, .Delete, Delete_Image{hash = fx_string(image.hash)}, key, moved_to = moved_to)
}

edit_caption :: proc(m: ^Model) {
	if image, ok := selected_image(m); ok do sheet_push(m, {kind = .Edit_Caption, key = image.key})
}

request_action :: proc(m: ^Model, kind: Image_Action_Kind) {
	touch(m)
	m.library.pending = nil
	image, ok := selected_image(m)
	if !ok do return
	m.library.action_seq += 1
	m.library.pending = Image_Action {
		key  = image.key,
		kind = kind,
		id   = m.library.action_seq,
	}
}

fulfill_action :: proc(m: ^Model, kind: Image_Action_Kind, key: Image_Key) -> bool {
	pending := m.library.pending.? or_return
	if pending.key != key || pending.kind != kind do return false
	touch(m)
	m.library.pending = nil
	return true
}

start_edit :: proc(m: ^Model, key: Image_Key, args: Http_Args) -> u64 {
	touch(m)
	replace_string(&m.library.edit.message, "")
	if !is_ready(m) {
		m.library.request_seq += 1
		m.library.edit.id = LIBRARY_REQUESTS + m.library.request_seq
		m.library.edit.running = false
		m.library.edit.failure = .Unavailable
		replace_string(&m.library.edit.message, "Kura isn't connected.")
		return m.library.edit.id
	}
	m.library.edit.id = library_request(m, .Edit, args, key)
	m.library.edit.running = true
	m.library.edit.failure = .None
	return m.library.edit.id
}

rename :: proc(m: ^Model, key: Image_Key, name: string) -> u64 {
	image, ok := image_for(m, key)
	if !ok do return 0
	return start_edit(m, key, Patch_Name{hash = fx_string(image.hash), name = fx_string(name)})
}

add_tag :: proc(m: ^Model, key: Image_Key, tag: string) -> u64 {
	image, ok := image_for(m, key)
	if !ok do return 0
	return start_edit(m, key, Post_Tag{hash = fx_string(image.hash), tag = fx_string(tag)})
}

remove_tag :: proc(m: ^Model, key: Image_Key, tag: string) -> u64 {
	image, ok := image_for(m, key)
	if !ok do return 0
	return start_edit(m, key, Delete_Tag{hash = fx_string(image.hash), tag = fx_string(tag)})
}

set_caption :: proc(m: ^Model, key: Image_Key, text: string) -> u64 {
	image, ok := image_for(m, key)
	if !ok do return 0
	return start_edit(m, key, Put_Caption{hash = fx_string(image.hash), source = .Manual, text = fx_string(text)})
}

clear_manual_caption :: proc(m: ^Model, key: Image_Key) -> u64 {
	image, ok := image_for(m, key)
	if !ok do return 0
	return start_edit(m, key, Delete_Caption{hash = fx_string(image.hash), source = .Manual})
}

edit_detach :: proc(m: ^Model) {
	if !m.library.edit.running do return
	m.library.edit.id = 0
	m.library.edit.running = false
}

edit_failed :: proc(m: ^Model, id: u64, error: Api_Error, now: f64) {
	watched := id == m.library.edit.id
	if watched do m.library.edit.running = false
	failure: Edit_Failure
	switch error.code {
	case "not_found":
		if watched {
			m.library.edit.failure = .None
			replace_string(&m.library.edit.message, "")
		}
		show(m, "That image was already deleted", .Done, now)
		load(m)
		return
	case "name_taken":
		failure = .Name_Taken
	case "invalid_input", "invalid_request":
		failure = .Invalid
	case:
		failure = .Unavailable
	}
	if watched {
		m.library.edit.failure = failure
		replace_string(&m.library.edit.message, error_text(error))
	} else {
		show(m, edit_failure_message({failure = failure, message = error_text(error)}), .Error, now)
	}
}

edit_failure_message :: proc(edit: Edit_Status, name := "") -> string {
	switch edit.failure {
	case .None:
	case .Name_Taken:
		if name == "" do return "That name is already taken."
		return strings.concatenate({"Another image is already named “", name, "”."}, context.temp_allocator)
	case .Invalid, .Unavailable:
		return edit.message
	}
	return ""
}

learn_facts :: proc(m: ^Model) {
	clear(&m.library.learning)
	for image in m.library.images {
		if image.key not_in m.library.facts && image.key != m.library.learning_now do append(&m.library.learning, image.key)
	}
	if m.library.learning_now == nil do learn_next(m)
}

want_facts :: proc(m: ^Model, key: Image_Key) {
	if key in m.library.facts || key == m.library.learning_now || key not_in m.library.index do return
	if position, queued := slice.linear_search(m.library.learning[:], key); queued do ordered_remove(&m.library.learning, position)
	inject_at(&m.library.learning, 0, key)
	if m.library.learning_now == nil do learn_next(m)
}

learn_next :: proc(m: ^Model) {
	if !is_ready(m) {
		clear(&m.library.learning)
		return
	}
	for len(m.library.learning) > 0 {
		key := pop_front(&m.library.learning)
		image := image_for(m, key) or_continue
		m.library.learning_now = key
		library_request(m, .Facts, get_file(image, .Facts), key)
		return
	}
}

on_facts_read :: proc(m: ^Model, read: Facts_Read) {
	if facts, ok := read.facts.?; ok && read.key in m.library.index do m.library.facts[read.key] = facts
	if read.key != m.library.learning_now do return
	m.library.learning_now = nil
	learn_next(m)
	if m.library.learning_now == nil do emit(m, Fx_Persist{target = .Snapshot})
}

keep_folder :: proc(m: ^Model, kept: ^string, folder: string) {
	if folder == "" || folder == kept^ do return
	kept^ = keep_string(m, folder)
	emit(m, Fx_Persist{target = .Snapshot})
}

library_destroy :: proc(m: ^Model) {
	lib := &m.library
	release_images(m)
	delete(lib.patches)
	free_msg_arena(lib.search_arena)
	free_msg_arena(lib.connection_arena)
	delete(lib.index)
	delete(lib.visible)
	delete(lib.snippets)
	delete(lib.facts)
	delete(lib.requests)
	for item in lib.deferred do free_msg_arena(item.add.arena)
	delete(lib.deferred)
	if run, ok := lib.add.?; ok do free_msg_arena(run.arena)
	for queued in lib.add_queue do free_msg_arena(queued.arena)
	delete(lib.add_queue)
	delete(lib.learning)
	delete(lib.search.text)
	delete(lib.search.error)
	delete(lib.load_error)
	delete(lib.edit.message)
	delete(m.config_error)
	if posted, ok := m.posted.?; ok do delete(posted.text)
	delete(m.keys.keys)
	delete(m.keys.hashes)
	virtual.arena_destroy(&m.keys.arena)
	m.library = {}
	m.keys = {}
	m.posted = nil
	m.config = nil
	m.config_error = ""
}
