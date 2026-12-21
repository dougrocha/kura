package model_tests

import "base:intrinsics"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import model ".."

@(private = "file")
Rig :: struct {
	m:      model.Model,
	images: [dynamic]model.Image,
	names:  virtual.Arena,
}

@(private = "file")
rig_make :: proc(r: ^Rig, count: int) {
	r.m.settings = model.settings_default()
	rig_library(r, count)
}

@(private = "file")
rig_library :: proc(r: ^Rig, count: int) {
	clear(&r.images)
	clear(&r.m.library.index)
	clear(&r.m.keys.hashes)
	append(&r.m.keys.hashes, "")
	allocator := virtual.arena_allocator(&r.names)
	for i in 0 ..< count {
		key := model.Image_Key(i + 1)
		hash := fmt.aprintf("h%d", i, allocator = allocator)
		append(&r.images, model.Image{key = key, hash = hash, name = fmt.aprintf("Item %d", i, allocator = allocator), file_url = fmt.aprintf("/files/%s", hash, allocator = allocator)})
		r.m.library.index[key] = i
		r.m.keys.keys[hash] = key
		append(&r.m.keys.hashes, hash)
	}
	r.m.library.images = r.images[:]
}

@(private = "file")
rig_destroy :: proc(r: ^Rig) {
	model.launcher_destroy(&r.m)
	model.usage_destroy(&r.m.usage)
	model.release_posted(&r.m)
	delete(r.m.library.search.text)
	delete(r.m.library.visible)
	delete(r.m.library.index)
	delete(r.m.library.requests)
	delete(r.m.keys.keys)
	delete(r.m.keys.hashes)
	delete(r.m.effects)
	delete(r.images)
	virtual.arena_destroy(&r.names)
}

@(private = "file")
current :: proc(r: ^Rig) -> int {
	key, ok := model.launcher_current(&r.m, 0)
	return ok ? int(key) - 1 : -1
}

@(private = "file")
last_http :: proc(r: ^Rig) -> model.Fx_Http {
	#reverse for fx in r.m.effects do if http, ok := fx.(model.Fx_Http); ok do return http
	return {}
}

@(private = "file")
window_actions :: proc(r: ^Rig) -> (actions: bit_set[model.Window_Action]) {
	for fx in r.m.effects do if window, ok := fx.(model.Fx_Window); ok do actions += {window.action}
	return
}

@(private = "file")
arena :: proc() -> ^virtual.Arena {
	return new(virtual.Arena)
}

@(test)
moves_around_a_grid_and_stops_at_edges :: proc(t: ^testing.T) {
	go :: proc(move: model.Grid_Move, from: int) -> int {
		return model.grid_move(move, from, 12, 5)
	}
	testing.expect_value(t, go(.Right, 0), 1)
	testing.expect_value(t, go(.Left, 0), 0)
	testing.expect_value(t, go(.Right, 11), 11)
	testing.expect_value(t, go(.Down, 2), 7)
	testing.expect_value(t, go(.Up, 7), 2)
	testing.expect_value(t, go(.Up, 2), 2)
	testing.expect_value(t, go(.Down, 6), 11)
	testing.expect_value(t, go(.Down, 11), 11)
	testing.expect_value(t, go(.Down, 9), 11)
	testing.expect_value(t, model.grid_move(.Down, 0, 0, 5), 0)
	testing.expect_value(t, model.grid_move(.Down, 0, 3, 1), 1)
}

@(test)
the_keys_mean_the_same_everywhere :: proc(t: ^testing.T) {
	from :: model.launcher_command_from_key
	testing.expect_value(t, from({model.VK_UP, {}}), model.Launcher_Command.Up)
	testing.expect_value(t, from({model.VK_DOWN, {}}), model.Launcher_Command.Down)
	testing.expect_value(t, from({model.VK_LEFT, {}}), model.Launcher_Command.Left)
	testing.expect_value(t, from({model.VK_RIGHT, {}}), model.Launcher_Command.Right)
	testing.expect_value(t, from({model.VK_RETURN, {}}), model.Launcher_Command.Primary)
	testing.expect_value(t, from({model.VK_RETURN, {.Shift}}), model.Launcher_Command.Primary)
	testing.expect_value(t, from({model.VK_RETURN, {.Ctrl}}), model.Launcher_Command.Secondary)
	testing.expect_value(t, from({model.VK_ESCAPE, {}}), model.Launcher_Command.Escape)
	testing.expect_value(t, from({'K', {.Ctrl}}), model.Launcher_Command.Toggle_Actions)
	testing.expect_value(t, from({'C', {.Ctrl}}), model.Launcher_Command.Copy)
	testing.expect_value(t, from({'O', {.Ctrl, .Shift}}), model.Launcher_Command.Show_In_Kura)
	testing.expect_value(t, from({'A', {}}), model.Launcher_Command.None)
	testing.expect_value(t, from({'A', {.Shift}}), model.Launcher_Command.None)
	testing.expect_value(t, from({'A', {.Ctrl}}), model.Launcher_Command.None)
	testing.expect_value(t, from({'K', {.Alt}}), model.Launcher_Command.None)
	testing.expect_value(t, from({'O', {.Ctrl}}), model.Launcher_Command.None)
	testing.expect_value(t, model.key_label(model.launcher_action_shortcut(.Show_In_Kura), context.temp_allocator), "Ctrl+Shift+O")
}

@(test)
arrows_move_the_highlight_and_enter_pastes :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 12)
	model.launcher_open(&r.m, 0)
	testing.expect(t, .Show_Quick_Pick in window_actions(&r))
	model.launcher_handle(&r.m, .Down, 0)
	model.launcher_handle(&r.m, .Right, 0)
	testing.expect_value(t, current(&r), 6)
	model.launcher_handle(&r.m, .Primary, 0)
	testing.expect(t, r.m.library.copying != nil)
	get := last_http(&r)
	file := get.args.(model.Get_File)
	testing.expect_value(t, file.purpose, model.File_Purpose.Paste)
	testing.expect_value(t, file.file_url, "/files/h6")
	testing.expect_value(t, get.tag.key, model.Image_Key(7))
	testing.expect_value(t, get.tag.owner, model.Request_Owner.Library)

	model.launcher_handle(&r.m, .Primary, 0)
	testing.expect_value(t, len(r.m.effects), 2)

	ready := arena()
	path := strings.clone(`C:\Temp\h6.gif`, virtual.arena_allocator(ready))
	model.update(&r.m, model.File_Ready{tag = get.tag, arena = ready, purpose = .Paste, path = path}, 1)
	testing.expect_value(t, len(r.m.effects), 3)
	testing.expect(t, r.m.launcher.open && r.m.library.copying != nil)
	write := r.m.effects[len(r.m.effects) - 1].(model.Fx_Clipboard_Write)
	testing.expect_value(t, write, model.Fx_Clipboard_Write{key = 7, generation = get.tag.generation, path = `C:\Temp\h6.gif`})
	model.update(&r.m, model.Clipboard_Written{generation = get.tag.generation - 1, ok = true}, 1)
	testing.expect(t, r.m.library.copying != nil)
	testing.expect(t, r.m.launcher.open)
	model.update(&r.m, model.Clipboard_Written{generation = get.tag.generation, ok = true}, 1)
	testing.expect(t, !r.m.launcher.open && r.m.library.copying == nil)
	count := len(r.m.effects)
	testing.expect_value(t, r.m.effects[count - 2].(model.Fx_Window).action, model.Window_Action.Hide_Quick_Pick)
	testing.expect_value(t, r.m.effects[count - 1].(model.Fx_Paste).key, model.Image_Key(7))
}

@(test)
ctrl_enter_copies_through_the_library_and_closes_when_written :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 3)
	r.m.library.request_seq = 41
	model.launcher_open(&r.m, 0)
	model.launcher_handle(&r.m, .Secondary, 0)
	get := last_http(&r)
	testing.expect_value(t, get.args.(model.Get_File).purpose, model.File_Purpose.Copy)
	testing.expect_value(t, get.tag.generation, model.LIBRARY_REQUESTS + 42)
	testing.expect_value(t, r.m.library.copying, model.Copying{key = 1, goal = .Quick_Pick, id = get.tag.generation})
	ready := arena()
	path := strings.clone(`C:\Temp\h0.gif`, virtual.arena_allocator(ready))
	model.update(&r.m, model.File_Ready{tag = get.tag, arena = ready, purpose = .Copy, path = path}, 0)
	testing.expect_value(t, len(r.m.effects), 3)
	write := r.m.effects[len(r.m.effects) - 1].(model.Fx_Clipboard_Write)
	testing.expect_value(t, write, model.Fx_Clipboard_Write{key = 1, generation = get.tag.generation, path = `C:\Temp\h0.gif`})
	model.update(&r.m, model.Clipboard_Written{generation = get.tag.generation - 1, ok = true}, 0)
	testing.expect(t, r.m.posted == nil)
	testing.expect(t, r.m.launcher.open && r.m.library.copying != nil)
	model.update(&r.m, model.Clipboard_Written{generation = get.tag.generation, ok = true}, 0)
	testing.expect_value(t, r.m.posted.?.text, "Copied Item 0")
	testing.expect(t, !r.m.launcher.open && r.m.library.copying == nil)
}

@(test)
a_failed_action_says_so_and_stays :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 3)
	model.launcher_open(&r.m, 0)
	model.launcher_handle(&r.m, .Primary, 0)
	get := last_http(&r)
	failed := model.Request_Failed{tag = get.tag, arena = arena(), error = {code = "unreachable"}}
	model.update(&r.m, failed, 0)
	testing.expect(t, r.m.posted == nil)
	testing.expect_value(t, r.m.launcher.message, "Paste failed: Couldn't copy Item 0")
	testing.expect(t, r.m.launcher.open && r.m.library.copying == nil)

	model.launcher_handle(&r.m, .Copy, 0)
	copy := last_http(&r)
	testing.expect_value(t, r.m.launcher.message, "")
	model.update(&r.m, model.Clipboard_Written{generation = copy.tag.generation, ok = false}, 0)
	testing.expect_value(t, r.m.launcher.message, "Copy failed: Couldn't copy Item 0")
	testing.expect(t, r.m.launcher.open)
}

@(test)
a_copy_that_fails_stays_in_the_panel_and_is_told_once_it_has_closed :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 3)
	for closed in ([]bool{false, true}) {
		model.launcher_open(&r.m, 0)
		model.launcher_handle(&r.m, .Secondary, 0)
		get := last_http(&r)
		if closed do model.launcher_close(&r.m, 0)
		clear(&r.m.effects)
		model.update(&r.m, model.Clipboard_Written{generation = get.tag.generation}, 0)
		testing.expect(t, r.m.library.copying == nil)
		testing.expect_value(t, r.m.launcher.open, !closed)
		testing.expect_value(t, r.m.launcher.message, closed ? "" : "Copy failed: Couldn't copy Item 0")
		testing.expect_value(t, len(r.m.effects), closed ? 1 : 0)
		if closed do testing.expect_value(t, r.m.effects[0].(model.Fx_Notify), model.Fx_Notify{text = "Copy failed: Couldn't copy Item 0", kind = .Error})
	}
}

@(test)
closing_the_panel_cancels_a_paste_that_is_still_loading :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 3)
	for reopened in ([]bool{false, true}) {
		model.launcher_open(&r.m, 0)
		model.launcher_handle(&r.m, .Primary, 0)
		get := last_http(&r)
		model.launcher_close(&r.m, 0)
		testing.expect(t, r.m.library.copying == nil)
		if reopened do model.launcher_open(&r.m, 1)
		clear(&r.m.effects)
		model.update(&r.m, model.File_Ready{tag = get.tag, arena = arena(), purpose = .Paste}, 1)
		model.update(&r.m, model.Clipboard_Written{generation = get.tag.generation, ok = true}, 1)
		testing.expect_value(t, len(r.m.effects), 0)
		testing.expect_value(t, r.m.launcher.open, reopened)
	}
	model.launcher_handle(&r.m, .Primary, 1)
	testing.expect(t, r.m.library.copying != nil)
}

@(test)
a_copy_from_before_leaves_a_reopened_panel_open :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 3)
	model.launcher_open(&r.m, 0)
	model.launcher_handle(&r.m, .Secondary, 0)
	get := last_http(&r)
	model.launcher_close(&r.m, 0)
	testing.expect(t, r.m.library.copying != nil)
	model.launcher_open(&r.m, 1)
	model.update(&r.m, model.Clipboard_Written{generation = get.tag.generation, ok = true}, 1)
	testing.expect(t, r.m.launcher.open && r.m.library.copying == nil)
}

@(test)
the_last_copy_wins_across_quick_pick_and_the_main_window :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b"))
	take(lab)
	model.launcher_open(&lab.m, 0)
	model.launcher_handle(&lab.m, .Copy, 0)
	first, _, _ := file_request(take(lab), .Copy)
	model.launcher_close(&lab.m, 0)
	model.copy_image(&lab.m, key(lab, "b"), 0)
	second, _, _ := file_request(take(lab), .Copy)
	send(lab, file_ready(second.tag, .Copy, `C:\Temp\b.png`))
	write, _ := effect(take(lab), model.Fx_Clipboard_Write)
	testing.expect_value(t, write.key, key(lab, "b"))
	send(lab, model.Clipboard_Written{generation = write.generation, ok = true})
	testing.expect_value(t, posted_text(lab), "Copied b")
	take(lab)
	send(lab, file_ready(first.tag, .Copy, `C:\Temp\a.png`))
	_, overwritten := effect(take(lab), model.Fx_Clipboard_Write)
	testing.expect(t, !overwritten, "the clipboard would hold a while the notice says b")
	testing.expect_value(t, posted_text(lab), "Copied b")
}

@(test)
a_reopened_panel_takes_enter_while_an_older_copy_loads :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b"))
	take(lab)
	model.launcher_open(&lab.m, 0)
	model.launcher_handle(&lab.m, .Copy, 0)
	older, _, _ := file_request(take(lab), .Copy)
	model.launcher_close(&lab.m, 0)
	model.launcher_open(&lab.m, 1)
	model.launcher_handle(&lab.m, .Right, 1)
	take(lab)
	model.launcher_handle(&lab.m, .Primary, 1)
	paste, file, asked := file_request(take(lab), .Paste)
	testing.expect(t, asked)
	testing.expect_value(t, file.name, "b")
	send(lab, file_ready(older.tag, .Copy, `C:\Temp\a.png`))
	testing.expect_value(t, len(take(lab)), 0)
	send(lab, file_ready(paste.tag, .Paste, `C:\Temp\b.png`))
	write, _ := effect(take(lab), model.Fx_Clipboard_Write)
	send(lab, model.Clipboard_Written{generation = write.generation, ok = true})
	pasted, pasting := effect(take(lab), model.Fx_Paste)
	testing.expect(t, pasting && pasted.key == key(lab, "b"))
	testing.expect(t, !lab.m.launcher.open)
}

@(test)
shortcuts_run_their_action_and_need_an_image :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 0)
	model.launcher_open(&r.m, 0)
	testing.expect(t, !model.launcher_handle(&r.m, .Copy, 0))
	testing.expect(t, !model.launcher_handle(&r.m, .None, 0))
	testing.expect(t, model.launcher_handle(&r.m, .Toggle_Actions, 0))
	testing.expect(t, !r.m.launcher.actions_open)

	rig_library(&r, 4)
	model.launcher_highlight(&r.m, 2, 0)
	model.set_search(&r.m, "Item 0", 0)
	testing.expect(t, model.launcher_handle(&r.m, .Show_In_Kura, 0))
	testing.expect_value(t, r.m.library.selection, model.Image_Key(3))
	testing.expect_value(t, r.m.library.search.text, "")
	actions := window_actions(&r)
	testing.expect(t, .Show_Main in actions && .Hide_Quick_Pick in actions)
	testing.expect(t, !r.m.launcher.open && r.m.library.copying == nil)
}

@(test)
the_action_panel_takes_the_arrows_and_enter :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 12)
	model.launcher_open(&r.m, 0)
	model.launcher_handle(&r.m, .Toggle_Actions, 0)
	testing.expect(t, r.m.launcher.actions_open)
	model.launcher_handle(&r.m, .Down, 0)
	model.launcher_handle(&r.m, .Right, 0)
	model.launcher_handle(&r.m, .Down, 0)
	model.launcher_handle(&r.m, .Down, 0)
	model.launcher_handle(&r.m, .Up, 0)
	testing.expect_value(t, r.m.launcher.action_highlighted, model.Launcher_Action.Copy)
	testing.expect_value(t, current(&r), 0)
	model.launcher_highlight_action(&r.m, .Show_In_Kura)
	testing.expect_value(t, r.m.launcher.action_highlighted, model.Launcher_Action.Show_In_Kura)
	model.launcher_highlight_action(&r.m, .Copy)
	model.launcher_handle(&r.m, .Primary, 0)
	testing.expect_value(t, last_http(&r).args.(model.Get_File).purpose, model.File_Purpose.Copy)
	testing.expect(t, !r.m.launcher.actions_open)
}

@(test)
escape_steps_back_one_thing_at_a_time :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 12)
	model.launcher_open(&r.m, 0)
	model.launcher_set_query(&r.m, "cat", 0)
	model.launcher_handle(&r.m, .Toggle_Actions, 0)

	model.launcher_handle(&r.m, .Escape, 0)
	testing.expect(t, !r.m.launcher.actions_open)
	testing.expect_value(t, r.m.launcher.query, "cat")
	model.launcher_handle(&r.m, .Escape, 0)
	testing.expect_value(t, r.m.launcher.query, "")
	testing.expect(t, r.m.launcher.open)
	testing.expect(t, .Hide_Quick_Pick not_in window_actions(&r))
	model.launcher_handle(&r.m, .Escape, 0)
	testing.expect(t, !r.m.launcher.open)
	testing.expect(t, .Hide_Quick_Pick in window_actions(&r))
}

@(test)
typing_starts_again_at_the_top :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 12)
	model.launcher_open(&r.m, 0)
	model.launcher_handle(&r.m, .Down, 0)
	testing.expect_value(t, r.m.launcher.highlighted, 5)
	model.launcher_set_query(&r.m, "x", 0)
	testing.expect_value(t, r.m.launcher.highlighted, 0)
}

@(test)
reopening_soon_keeps_your_place_later_starts_fresh :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 12)
	start := 1000.0
	model.launcher_open(&r.m, start)
	model.launcher_set_query(&r.m, "cat", start)
	model.launcher_handle(&r.m, .Right, start)
	model.launcher_close(&r.m, start)

	model.launcher_open(&r.m, start + 10)
	testing.expect_value(t, r.m.launcher.query, "cat")
	testing.expect_value(t, r.m.launcher.highlighted, 1)
	model.launcher_closed(&r.m, start + 10)

	model.launcher_open(&r.m, start + 10 + model.LAUNCHER_MEMORY + 1)
	testing.expect_value(t, r.m.launcher.query, "")
	testing.expect_value(t, r.m.launcher.highlighted, 0)

	model.launcher_closed(&r.m, start + 100)
	model.launcher_open(&r.m, start + 100 + model.LAUNCHER_MEMORY)
	testing.expect_value(t, r.m.launcher.query, "")
}

@(test)
a_shrinking_library_never_highlights_past_the_end :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 12)
	model.launcher_open(&r.m, 0)
	model.launcher_highlight(&r.m, 11, 0)
	rig_library(&r, 3)
	testing.expect_value(t, current(&r), 2)
	rig_library(&r, 0)
	testing.expect_value(t, current(&r), -1)
	testing.expect(t, !model.launcher_handle(&r.m, .Copy, 0))
	testing.expect(t, !model.launcher_handle(&r.m, .None, 0))
}

@(test)
used_images_lead_until_a_search_answers :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 70)
	r.m.usage_epoch = 1_000_000
	model.usage_record(&r.m, "h9", 0)
	model.usage_record(&r.m, "h9", 0)
	model.usage_record(&r.m, "h4", 0)
	items := make([dynamic]model.Image_Key, context.temp_allocator)
	model.launcher_items(&r.m, 0, &items)
	testing.expect_value(t, len(items), model.LAUNCHER_LIMIT)
	testing.expect_value(t, items[0], model.Image_Key(10))
	testing.expect_value(t, items[1], model.Image_Key(5))
	testing.expect_value(t, items[2], model.Image_Key(1))

	model.launcher_open(&r.m, 0)
	model.launcher_set_query(&r.m, "  cat ", 0)
	search := last_http(&r)
	testing.expect_value(t, search.args.(model.Get_Search).query, "cat")
	testing.expect_value(t, search.tag.owner, model.Request_Owner.Launcher)
	model.launcher_set_query(&r.m, "cats", 0)
	latest := last_http(&r)

	old := arena()
	model.update(&r.m, model.Search_Done{tag = search.tag, arena = old}, 0)
	testing.expect(t, r.m.launcher.hits == nil)
	testing.expect(t, r.m.launcher.hits == nil)

	done := arena()
	allocator := virtual.arena_allocator(done)
	segments := make([]model.Segment, 1, allocator)
	segments[0] = {text = strings.clone("cats", allocator), matched = true}
	hits := make([]model.Search_Hit, 3, allocator)
	hits[0] = {hash = strings.clone("h3", allocator), snippet = model.Snippet{segments = segments}}
	hits[1] = {hash = strings.clone("gone", allocator)}
	hits[2] = {hash = strings.clone("h9", allocator)}
	model.update(&r.m, model.Search_Done{tag = latest.tag, arena = done, hits = hits}, 0)
	testing.expect(t, r.m.launcher.hits != nil)
	clear(&items)
	model.launcher_items(&r.m, 0, &items)
	testing.expect_value(t, len(items), 2)
	testing.expect_value(t, items[0], model.Image_Key(4))
	testing.expect_value(t, items[1], model.Image_Key(10))
	testing.expect(t, r.m.launcher.hits_arena == done)

	model.launcher_set_query(&r.m, "", 0)
	clear(&items)
	model.launcher_items(&r.m, 0, &items)
	testing.expect_value(t, items[0], model.Image_Key(10))
	testing.expect_value(t, len(items), model.LAUNCHER_LIMIT)

	failed := model.Request_Failed{tag = latest.tag, arena = arena()}
	failed.tag.call = typeid_of(model.Get_Search)
	model.update(&r.m, failed, 0)
	testing.expect_value(t, r.m.launcher.message, "")
}

@(test)
enter_waits_for_the_search_it_was_typed_for :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("cat", "dog"))
	take(lab)
	model.launcher_open(&lab.m, 0)
	model.launcher_set_query(&lab.m, "cat", 0)
	fx, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "cat"))
	model.launcher_set_query(&lab.m, "dog", 0)
	fx, _, _ = http(take(lab), model.Get_Search)
	model.launcher_handle(&lab.m, .Primary, 0)
	_, _, early := file_request(take(lab), .Paste)
	testing.expect(t, !early, "Enter must not paste what the last search found")
	send(lab, search_hits(fx.tag, "dog"))
	file, _, pasted := file_request(take(lab), .Paste)
	testing.expect(t, pasted && file.tag.key == key(lab, "dog"))
}

@(test)
a_failed_quick_pick_search_falls_back_to_names :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("cat", "dog"))
	take(lab)
	model.launcher_open(&lab.m, 0)
	model.launcher_set_query(&lab.m, "cat", 0)
	fx, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "cat"))
	model.launcher_set_query(&lab.m, "dog", 0)
	fx, _, _ = http(take(lab), model.Get_Search)
	send(lab, failure(fx.tag, "unreachable"))
	now, found := model.launcher_current(&lab.m, 0)
	testing.expect(t, found && now == key(lab, "dog"))
	testing.expect_value(t, model.launcher_count(&lab.m, 0), 1)
}

@(test)
a_tile_clicked_before_the_answer_is_the_one_pasted :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("cat", "dog"))
	take(lab)
	model.launcher_open(&lab.m, 0)
	model.launcher_set_query(&lab.m, "d", 0)
	take(lab)
	model.launcher_highlight(&lab.m, 1, 0)
	picked, _ := model.launcher_current(&lab.m, 0)
	model.launcher_handle(&lab.m, .Primary, 0)
	file, _, pasted := file_request(take(lab), .Paste)
	testing.expect(t, pasted && file.tag.key == picked)
}

@(test)
the_library_leaves_quick_picks_replies_alone :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b"))
	take(lab)
	model.launcher_open(&lab.m, 0)
	model.launcher_set_query(&lab.m, "b", 0)
	fx, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "b"))
	items := make([dynamic]model.Image_Key, context.temp_allocator)
	model.launcher_items(&lab.m, 0, &items)
	testing.expect_value(t, len(items), 1)
	testing.expect_value(t, items[0], key(lab, "b"))
	testing.expect(t, lab.m.library.hits == nil)

	model.launcher_handle(&lab.m, .Copy, 0)
	file, _, _ := file_request(take(lab), .Copy)
	send(lab, file_ready(file.tag, .Copy, `C:\Temp\b.png`))
	write, wrote := effect(take(lab), model.Fx_Clipboard_Write)
	testing.expect(t, wrote && write.key == key(lab, "b"))
	testing.expect_value(t, write.path, `C:\Temp\b.png`)

	model.launcher_set_query(&lab.m, "a", 0)
	again, _, _ := http(take(lab), model.Get_Search)
	send(lab, failure(again.tag, "unreachable"))
}

@(test)
pasting_counts_as_a_use_and_says_when_it_only_copied :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 3)
	model.update(&r.m, model.Paste_Done{key = 2, outcome = .Pasted}, 0)
	testing.expect_value(t, r.m.usage["h1"].count, 1)
	clear(&r.m.effects)
	model.update(&r.m, model.Paste_Done{key = 2, outcome = .Copied_Only}, 5)
	testing.expect_value(t, r.m.usage["h1"].count, 2)
	testing.expect_value(t, r.m.effects[len(r.m.effects) - 1].(model.Fx_Notify), model.Fx_Notify{text = model.PASTE_BY_HAND, kind = .Done})
	model.update(&r.m, model.Paste_Done{key = 3, outcome = .Failed}, 6)
	testing.expect(t, "h2" not_in r.m.usage)
	testing.expect_value(t, r.m.effects[len(r.m.effects) - 1].(model.Fx_Notify), model.Fx_Notify{text = model.PASTE_BLOCKED, kind = .Error})
	testing.expect(t, r.m.posted == nil)
	model.update(&r.m, model.Paste_Done{key = 2, outcome = .Copied_Here}, 7)
	testing.expect_value(t, r.m.usage["h1"].count, 3)
	testing.expect_value(t, r.m.posted.?.text, "Copied Item 1")
	testing.expect_value(t, r.m.library.last_copy, model.Copy_Stamp{key = 2, at = 7})
}

@(test)
the_hotkey_toggles_and_losing_focus_closes :: proc(t: ^testing.T) {
	r: Rig
	defer rig_destroy(&r)
	rig_make(&r, 3)
	model.command(&r.m, .Quick_Pick, 0)
	testing.expect(t, r.m.launcher.open)
	model.command(&r.m, .Quick_Pick, 1)
	testing.expect(t, !r.m.launcher.open)
	model.command(&r.m, .Quick_Pick, 2)
	model.launcher_close(&r.m, 3)
	testing.expect(t, !r.m.launcher.open)
	testing.expect_value(t, r.m.launcher.closed_at, 3)
	model.launcher_close(&r.m, 9)
	testing.expect_value(t, r.m.launcher.closed_at, 3)
	testing.expect_value(t, model.launcher_visible_rows(0), 0)
	testing.expect_value(t, model.launcher_visible_rows(6), 2)
	testing.expect_value(t, model.launcher_visible_rows(60), 3)
}
