package app_tests

import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import app ".."
import "../../model"
import "../../server"
import "veil:draw"
import "veil:input"
import text "veil:text"
import "veil:ui"

@(private = "file")
IMAGES :: 200

@(private = "file")
Rig :: struct {
	state: ^app.App,
	c:     ui.Context,
	list:  draw.List,
	theme: ui.Theme,
	size:  [2]f32,
	tree:  ^ui.Semantic_Tree,
}

@(private = "file")
rig_open :: proc(r: ^Rig, prepare: proc(m: ^model.Model) = nil) {
	ui.init(&r.c, nil)
	r.c.measure = {nil, proc(data: rawptr, str: string, p: text.Params, spans: []text.Span) -> ui.Vec2 {
			return {6 * p.scale * f32(len(str)), p.line_height > 0 ? p.line_height : 16 * p.scale}
		}}
	r.theme = ui.theme_make(true)
	r.size = {1080, 720}
	r.state = new(app.App)
	r.state.background = true
	r.state.now = 1000
	m := &r.state.model
	m.settings = model.settings_default()
	m.library.connection = model.Ready{owned = true, started_at = 1000}
	if prepare != nil do prepare(m)
	fill_library(m)
	for _ in 0 ..< 4 do rig_frame(r)
}

@(private = "file")
fill_library :: proc(m: ^model.Model) {
	arena := model.new_msg_arena()
	allocator := virtual.arena_allocator(arena)
	images := make([]model.Image, IMAGES, allocator)
	for &image, i in images {
		image.hash = fmt.aprintf("hash-%d", i, allocator = allocator)
		image.name = fmt.aprintf("Picture %d", i, allocator = allocator)
		image.key = model.intern_key(m, image.hash)
	}
	m.library.arena = arena
	m.library.images = images
	m.library.has_library = true
	model.reindex(m)
	model.set_search(m, m.library.search.text, 1000)
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	app.main_view_close(&r.state.main)
	model.captions_destroy(&r.state.model)
	model.settings_destroy(&r.state.model)
	model.library_destroy(&r.state.model)
	delete(r.state.model.effects)
	free(r.state)
	ui.destroy(&r.c)
	draw.list_destroy(&r.list)
}

@(private = "file")
rig_frame :: proc(r: ^Rig, events: ..input.Event) {
	r.state.now += 0.5
	frame := ui.Frame_In {
		size          = r.size,
		scale         = 1,
		now           = r.state.now,
		window_active = true,
		theme         = &r.theme,
	}
	frame.events = events
	for _ in 0 ..< app.MAX_BUILDS {
		ui.begin(&r.c, frame, &r.list)
		app.main_view(r.state, &r.c, {events = frame.events, size = frame.size, scale = 1, now = frame.now, active = true})
		out := ui.end(&r.c)
		r.tree = out.tree
		frame.events = nil
		if !out.rebuild do break
	}
}

@(private = "file")
rig_press :: proc(r: ^Rig, at: [2]f32, button := input.Mouse_Button.Left, clicks := 1) {
	rig_frame(r, input.Mouse_Move{pos = at})
	for click in 1 ..= clicks {
		rig_frame(r, input.Mouse_Event{pos = at, button = button, down = true, clicks = u8(click)})
		rig_frame(r, input.Mouse_Event{pos = at, button = button, clicks = u8(click)})
	}
	rig_frame(r)
}

@(private = "file")
row_of :: proc(r: ^Rig, name: string) -> (row: ui.Semantic_Node, shown: bool) {
	node, found := ui.tree_find(r.tree, .List_Row, name)
	if !found do return
	list, _ := ui.tree_find(r.tree, .List, "Library")
	return node^, node.rect.y >= list.rect.y && node.rect.y + node.rect.h <= list.rect.y + list.rect.h
}

@(private = "file")
center :: proc(node: ui.Semantic_Node) -> [2]f32 {
	return {node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2}
}

@(private = "file")
sidebar_width :: proc(r: ^Rig) -> f32 {
	pane, _ := ui.rect_of(&r.c, app.DETAIL_PANE)
	return pane.x - 2 * r.theme.metrics.pane_gap
}

@(test)
relaunch_shows_the_selected_row_and_the_saved_width :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, proc(m: ^model.Model) {
		m.settings.sidebar_width = 300
		model.place_resume(m, {selected = "hash-150"}, 1000)
	})
	defer rig_close(&r)
	row, shown := row_of(&r, "Picture 150")
	testing.expect(t, shown, "the selected row is out of view")
	testing.expect(t, .Selected in row.marks)
	testing.expect_value(t, sidebar_width(&r), 300)
}

@(test)
clearing_the_search_brings_the_selected_row_into_view :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	r.state.model.library.connection = model.Failed{}
	r.state.focus_search = true
	rig_frame(&r)
	rig_frame(&r, input.Text_Event{text = "Picture 15"})
	rig_frame(&r)
	testing.expect_value(t, len(r.state.model.library.visible), 11)
	model.select(&r.state.model, model.intern_key(&r.state.model, "hash-159"))
	rig_frame(&r)
	rig_frame(&r, input.Key_Event{key = .Escape, down = true})
	rig_frame(&r)
	testing.expect_value(t, len(r.state.model.library.visible), IMAGES)
	row, shown := row_of(&r, "Picture 159")
	testing.expect(t, shown, "the selected row is out of view")
	testing.expect(t, .Selected in row.marks)
}

@(test)
a_new_search_starts_at_the_top :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	r.state.model.library.connection = model.Failed{}
	ui.scroll_to(&r.c, app.LIBRARY_LIST, {0, 4000}, false)
	r.state.focus_search = true
	rig_frame(&r)
	rig_frame(&r)
	testing.expect_value(t, ui.scroll_offset(&r.c, app.LIBRARY_LIST).y, 4000)
	rig_frame(&r, input.Text_Event{text = "1"})
	rig_frame(&r)
	testing.expect_value(t, ui.scroll_offset(&r.c, app.LIBRARY_LIST).y, 0)
}

@(test)
a_slash_in_the_list_goes_to_the_search_field_only_once :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	testing.expect_value(t, r.c.focus, app.LIBRARY_LIST)
	rig_frame(&r, input.Text_Event{text = "/"})
	testing.expect_value(t, r.c.focus, app.LIBRARY_SEARCH)
	testing.expect_value(t, r.state.model.library.search.text, "")
	rig_frame(&r, input.Text_Event{text = "/"})
	testing.expect_value(t, r.state.model.library.search.text, "/")
}

@(test)
double_click_copies_the_row :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	row, _ := row_of(&r, "Picture 4")
	clear(&r.state.model.effects)
	rig_press(&r, center(row), clicks = 2)
	testing.expect_value(t, r.state.model.library.selection, model.intern_key(&r.state.model, "hash-4"))
	asked := 0
	for effect in r.state.model.effects {
		call := effect.(model.Fx_Http) or_continue
		file := call.args.(model.Get_File) or_continue
		testing.expect_value(t, file.name, "Picture 4")
		testing.expect_value(t, file.purpose, model.File_Purpose.Copy)
		asked += 1
	}
	testing.expect_value(t, asked, 1)
}

@(test)
right_click_selects_the_row_and_opens_its_menu :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	rig_open_row_menu(&r, "Picture 3")
	key := model.intern_key(&r.state.model, "hash-3")
	testing.expect(t, ui.overlay_is_open(&r.c, app.ROW_MENU), "no menu opened")
	testing.expect_value(t, r.state.main.menu_image, key)
	testing.expect_value(t, r.state.model.library.selection, key)
	testing.expect(t, r.state.main.row_menu == nil, "the menu is asked for again")
}

@(private = "file")
rig_open_row_menu :: proc(r: ^Rig, name: string) {
	row, _ := row_of(r, name)
	rig_press(r, center(row), .Right)
	rig_frame(r)
}

@(test)
menu_items_act_on_the_row_the_menu_was_opened_for :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	m := &r.state.model
	key := model.intern_key(m, "hash-3")
	rig_open_row_menu(&r, "Picture 3")
	model.select(m, model.intern_key(m, "hash-9"))
	rig_frame(&r)
	item, shown := ui.tree_find(r.tree, .Menu_Item, "Scan for Text")
	if !testing.expect(t, shown) do return
	rig_press(&r, center(item^))
	testing.expect(t, m.captions.requested[key], "the menu item asks for no scan of its own row")
	testing.expect_value(t, len(m.captions.requested), 1)
	testing.expect(t, m.library.pending == nil, "the request is left waiting")
	testing.expect_value(t, m.library.selection, key)
	testing.expect(t, !ui.overlay_is_open(&r.c, app.ROW_MENU), "the menu stays open")
}

@(test)
the_menu_closes_when_its_image_leaves_the_library :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	m := &r.state.model
	rig_open_row_menu(&r, "Picture 3")
	testing.expect(t, ui.overlay_is_open(&r.c, app.ROW_MENU))
	delete_key(&m.library.index, model.intern_key(m, "hash-3"))
	rig_frame(&r)
	testing.expect(t, !ui.overlay_is_open(&r.c, app.ROW_MENU))
}

@(test)
relaunch_in_the_update_notice_asks_for_a_relaunch :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	m := &r.state.model
	m.update_ready = true
	rig_frame(&r)
	rig_frame(&r)
	button, shown := ui.tree_find(r.tree, .Button, "Relaunch")
	testing.expect(t, shown)
	clear(&m.effects)
	focus := r.c.focus
	rig_press(&r, center(button^))
	testing.expect_value(t, r.c.focus, focus)
	asked := false
	for effect in m.effects do if window, ok := effect.(model.Fx_Window); ok do asked ||= window.action == .Relaunch
	testing.expect(t, asked, "nothing asked for a relaunch")
}

@(test)
a_notice_fades_out_and_can_no_longer_be_pressed :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	m := &r.state.model
	model.show(m, "Deleted Picture 3", .Done, r.state.now, "Undo", .Reload)
	rig_frame(&r)
	rig_frame(&r)
	_, shown := ui.tree_find(r.tree, .Button, "Undo")
	testing.expect(t, shown)
	model.dismiss_notice(m)
	rig_frame(&r)
	testing.expect_value(t, r.state.main.notice.kept.text, "Deleted Picture 3")
	_, shown = ui.tree_find(r.tree, .Button, "Undo")
	testing.expect(t, !shown, "a leaving notice still offers its action")
	rig_frame(&r)
	testing.expect_value(t, r.state.main.notice.kept.text, "")
}

@(test)
dragging_the_divider_saves_the_width :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	divider, _ := ui.tree_find(r.tree, .Splitter, "Divider")
	at := center(divider^)
	rig_frame(&r, input.Mouse_Move{pos = at})
	rig_frame(&r, input.Mouse_Event{pos = at, button = .Left, down = true, clicks = 1})
	rig_frame(&r, input.Mouse_Move{pos = at - {25, 0}})
	testing.expect_value(t, sidebar_width(&r), 235)
	testing.expect_value(t, r.state.model.settings.sidebar_width, model.SIDEBAR_WIDTH)
	rig_frame(&r, input.Mouse_Event{pos = at - {25, 0}, button = .Left, clicks = 1})
	rig_frame(&r)
	testing.expect_value(t, r.state.model.settings.sidebar_width, 235)
	testing.expect_value(t, sidebar_width(&r), 235)
}

@(test)
counts_follow_the_library :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	m := &r.state.model
	testing.expect_value(t, app.library_counts(m), "200 images")
	m.captions.progress = model.Caption_Progress{done = 1, total = 5}
	testing.expect_value(t, app.library_counts(m), "Scanning text 2 of 5…")
	m.captions.progress = nil
	m.library.connection = model.Failed{}
	model.set_search(m, "Picture 15", 1000)
	testing.expect_value(t, app.library_counts(m), "11 of 200")
	m.library.connection = model.Starting{}
	testing.expect_value(t, app.library_counts(m), "Starting…")
}

@(test)
a_long_notice_leaves_room_for_the_title_and_buttons :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	long := strings.repeat("a long name ", 20, context.temp_allocator)
	for width in ([?]f32{760, 1080, 1600}) {
		r.size = {width, 480}
		model.dismiss_notice(&r.state.model)
		rig_frame(&r)
		rig_frame(&r)
		quiet, _ := ui.tree_find(r.tree, .Button, "Add Images")
		add_at := quiet.rect
		for action in ([?]model.Command{.None, .Retry}) {
			model.dismiss_notice(&r.state.model)
			r.state.model.posted = model.Notice {
				text         = strings.clone(long),
				kind         = .Error,
				action       = action,
				action_title = action == .None ? "" : "Try Again",
			}
			rig_frame(&r)
			rig_frame(&r)
			strip, shown := ui.tree_find(r.tree, .Notice, "Notice")
			if !testing.expect(t, shown) do continue
			add, _ := ui.tree_find(r.tree, .Button, "Add Images")
			title, _ := ui.tree_find(r.tree, .Group, "Library")
			testing.expect(t, strip.rect.x + strip.rect.w <= add.rect.x, "the notice covers the Add Images button")
			testing.expect(t, title.rect.x + title.rect.w <= strip.rect.x && title.rect.w >= 70, "the notice squeezes the title")
			testing.expect(t, strip.rect.w > width / 3, "the notice is cut too short")
			testing.expect_value(t, add.rect, add_at)
			testing.expectf(t, abs(strip.rect.x + strip.rect.w / 2 - width / 2) <= 1, "the notice is centred on %v in a window %v wide", strip.rect.x + strip.rect.w / 2, width)
		}
	}
}

@(test)
the_title_is_the_saved_folder_until_the_server_answers :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	named :: proc(r: ^Rig, name: string) -> bool {
		rig_frame(r)
		_, found := ui.tree_find(r.tree, .Group, name)
		return found
	}
	m := &r.state.model
	testing.expect(t, named(&r, "Library"))
	m.library.folder = `D:\memes\`
	testing.expect(t, named(&r, "memes"))
	m.config = model.Server_Config{library_folder = `D:\cats`}
	testing.expect(t, named(&r, "cats"))
}

@(test)
one_count_is_written_the_same_way_everywhere :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	m := &r.state.model
	items := make([]model.Add_Item, 1234, context.temp_allocator)
	append(&m.library.add_queue, model.Add_Requested{items = items})
	defer clear(&m.library.add_queue)
	rig_frame(&r)
	_, title := ui.tree_find(r.tree, .Group, "Status")
	status, _ := ui.tree_find(r.tree, .Group, "Status")
	notice, _ := ui.tree_find(r.tree, .Notice, "Notice")
	testing.expect(t, title)
	testing.expect_value(t, status.value, "Adding 1,234…")
	testing.expect_value(t, notice.value, "Adding 1,234…")
}

@(test)
a_missing_server_says_to_reinstall :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	m := &r.state.model
	m.library.images = nil
	model.reindex(m)
	model.set_search(m, "", 1000)
	for reason in ([2][2]string{{server.MISSING_SERVER, server.MISSING_SERVER}, {"Error: disk", "Quit Kura and open it again."}}) {
		m.library.connection = model.Failed{message = reason[0]}
		rig_frame(&r)
		state, shown := ui.tree_find(r.tree, .Group, "Can't Open Library")
		if testing.expect(t, shown) do testing.expect_value(t, state.value, reason[1])
	}
}

@(private = "file")
note_of :: proc(snippet: model.Snippet) -> app.Row_Note {
	m: model.Model
	m.library.snippets = make(map[model.Image_Key]model.Snippet, context.temp_allocator)
	m.library.snippets[1] = snippet
	image := model.Image{key = 1, tags = {"one", "two"}}
	return app.row_note(&m, &image)
}

@(test)
row_notes_show_the_match :: proc(t: ^testing.T) {
	image := model.Image{key = 1, tags = {"one", "two"}}
	empty: model.Model
	testing.expect_value(t, app.row_note(&empty, &image).str, "one, two")

	short := note_of({segments = {{text = "a red\nball on "}, {text = "grass", matched = true}, {text = " today"}}, trailing_cut = true})
	testing.expect_value(t, short.str, "a red ball on grass today…")
	testing.expect_value(t, len(short.spans), 1)
	testing.expect_value(t, short.str[short.spans[0].start:short.spans[0].end], "grass")

	long := note_of({leading_cut = true, segments = {{text = "über the river and into the "}, {text = "trees", matched = true}}})
	testing.expect_value(t, long.str, "…and into the trees")
	testing.expect_value(t, long.str[long.spans[0].start:long.spans[0].end], "trees")

	first := note_of({leading_cut = true, segments = {{text = "trees", matched = true}, {text = " and more"}}})
	testing.expect(t, strings.has_prefix(first.str, "…trees"))
}
