package app_tests

import "core:strings"
import "core:testing"
import app ".."
import "../../model"
import "veil:draw"
import "veil:input"
import text "veil:text"
import "veil:ui"

@(private = "file")
Rig :: struct {
	state:  ^app.App,
	c:      ui.Context,
	list:   draw.List,
	theme:  ui.Theme,
	tree:   ^ui.Semantic_Tree,
	images: [2]model.Image,
	tags:   [3]string,
}

@(private = "file")
rig_open :: proc(r: ^Rig) {
	ui.init(&r.c, nil)
	r.c.measure = {nil, measure}
	r.theme = ui.theme_make(true)
	r.tags = {"one", "two", "three"}
	r.images = {
		{key = 1, hash = "a", name = "First", mime = "image/png", tags = r.tags[:]},
		{key = 2, hash = "b", name = "Second", mime = "image/jpeg"},
	}
	r.state = new(app.App)
	r.state.now = 1000
	m := &r.state.model
	m.settings = model.settings_default()
	m.library.connection = model.Ready{owned = true, started_at = 1000}
	m.library.has_library = true
	m.library.images = r.images[:]
	for image, i in r.images {
		m.library.index[image.key] = i
		append(&m.library.visible, i)
		m.library.facts[image.key] = {
			width  = 400,
			height = 300,
		}
	}
	m.library.selection = 1
	rig_settle(r)
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	app.detail_close(r.state)
	delete(app.mailbox_take(&r.state.mailbox))
	model.captions_destroy(&r.state.model)
	model.settings_destroy(&r.state.model)
	model.library_destroy(&r.state.model)
	model.devices_destroy(&r.state.model)
	delete(r.state.model.effects)
	free(r.state)
	ui.destroy(&r.c)
	draw.list_destroy(&r.list)
}

@(private = "file")
measure :: proc(data: rawptr, str: string, p: text.Params, spans: []text.Span) -> ui.Vec2 {
	line := p.line_height > 0 ? p.line_height : 16 * p.scale
	return {6.4 * p.scale * f32(strings.rune_count(str)), line}
}

@(private = "file")
rig_frame :: proc(r: ^Rig, step: f64, events: ..input.Event) {
	r.state.now += step
	for pass in 0 ..< 2 {
		frame := ui.Frame_In {
			events        = pass == 0 ? events : nil,
			size          = {700, 600},
			scale         = 1,
			now           = r.state.now,
			window_active = true,
			theme         = &r.theme,
		}
		ui.begin(&r.c, frame, &r.list)
		app.detail_draw(r.state, &r.c, {now = r.state.now})
		r.tree = ui.end(&r.c).tree
	}
}

@(private = "file")
rig_settle :: proc(r: ^Rig) {
	for _ in 0 ..< 3 do rig_frame(r, 0.5)
}

@(private = "file")
rig_click :: proc(t: ^testing.T, r: ^Rig, role: ui.Role, name: string, loc := #caller_location) {
	node, found := ui.tree_find(r.tree, role, name)
	if !testing.expectf(t, found, "no %v named %s", role, name, loc = loc) do return
	at := [2]f32{node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2}
	rig_frame(r, 0.01, input.Mouse_Move{pos = at})
	clear(&r.state.model.effects)
	rig_frame(r, 0.01, input.Mouse_Event{pos = at, button = .Left, down = true, clicks = 1})
	rig_frame(r, 0.01, input.Mouse_Event{pos = at, button = .Left, clicks = 1})
}

@(private = "file")
shown :: proc(r: ^Rig, role: ui.Role, name: string) -> bool {
	_, found := ui.tree_find(r.tree, role, name)
	return found
}

@(test)
the_info_line_names_the_type_and_the_size :: proc(t: ^testing.T) {
	png := model.Image{mime = "image/png"}
	gif := model.Image{mime = "image/gif"}
	webp := model.Image{mime = "image/webp", animatable = true}
	testing.expect_value(t, app.detail_info(&png, {width = 640, height = 480}), "PNG, 640 × 480")
	testing.expect_value(t, app.detail_info(&png, {}), "PNG")
	testing.expect_value(t, app.detail_info(&gif, {width = 320, height = 200, duration = 2.6}), "3 s, 320 × 200")
	testing.expect_value(t, app.detail_info(&gif, {width = 320, height = 200, duration = 0.2}), "1 s, 320 × 200")
	testing.expect_value(t, app.detail_info(&webp, {width = 10, height = 10}), "WEBP, 10 × 10")
	testing.expect_value(t, app.detail_info(&webp, {width = 10, height = 10, duration = 4}), "4 s, 10 × 10")
	testing.expect_value(t, app.detail_info(&model.Image{}, {}), "Image")
}

@(test)
a_picture_fills_its_room_and_keeps_its_proportions :: proc(t: ^testing.T) {
	testing.expect_value(t, app.picture_size({1200, 240}, {600, 400}), [2]f32{600, 120})
	testing.expect_value(t, app.picture_size({240, 2400}, {600, 400}), [2]f32{40, 400})
	testing.expect_value(t, app.picture_size({16, 16}, {600, 400}), [2]f32{400, 400})
	testing.expect_value(t, app.picture_size({10000, 1}, {600, 400}), [2]f32{600, 1})
	testing.expect_value(t, app.picture_size({}, {600, 400}), [2]f32{600, 400})

	testing.expect_value(t, app.picture_shape({width = 1201, height = 799}, {1000, 665}), [2]f32{1201, 799})
	testing.expect_value(t, app.picture_shape({width = 1200, height = 800}, {800, 1200}), [2]f32{800, 1200})
	testing.expect_value(t, app.picture_shape({}, {64, 32}), [2]f32{64, 32})
	testing.expect_value(t, app.picture_shape({width = 1200, height = 800}, {}), [2]f32{1200, 800})
}

@(test)
pills_wrap_into_even_lines_that_fit :: proc(t: ^testing.T) {
	cells: [7]app.Pill_Cell
	for &cell in cells do cell = {width = 100, presence = 1}
	lines, count := app.pill_lines(cells[:], 700, context.temp_allocator)
	testing.expect_value(t, count, 1)
	lines, count = app.pill_lines(cells[:], 610, context.temp_allocator)
	testing.expect_value(t, count, 2)
	on_first := 0
	for line in lines do if line == 0 do on_first += 1
	testing.expect_value(t, on_first, 4)
	cells[2].presence = 0
	_, count = app.pill_lines(cells[:], 610, context.temp_allocator)
	testing.expect_value(t, count, 1)
	_, count = app.pill_lines(cells[:], 50, context.temp_allocator)
	testing.expect_value(t, count, 6)
}

@(test)
planned_pill_widths_match_the_pills_on_screen :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	for title in r.tags {
		node, found := ui.tree_find(r.tree, .Pill, title)
		testing.expect(t, found)
		testing.expect_value(t, node.rect.w, app.pill_width(&r.c, title, removable = true))
	}
	for title in ([?]string{"Add Tag", "Scan for Text"}) {
		node, found := ui.tree_find(r.tree, .Pill, title)
		testing.expect(t, found)
		testing.expect_value(t, node.rect.w, app.pill_width(&r.c, title, glyph = true))
	}
}

@(private = "file")
least_step :: proc(r: ^Rig, role: ui.Role, name: string, value: proc(node: ^ui.Semantic_Node) -> f32) -> (from, to, biggest: f32) {
	node, _ := ui.tree_find(r.tree, role, name)
	from = value(node)
	to = from
	for _ in 0 ..< 60 {
		rig_frame(r, 1.0 / 60)
		node, _ = ui.tree_find(r.tree, role, name)
		biggest = max(biggest, abs(value(node) - to))
		to = value(node)
	}
	return
}

@(test)
a_refused_name_makes_room_for_its_reason_step_by_step :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	r.state.model.library.facts[1] = {width = 4000, height = 4000}
	rig_settle(&r)
	height :: proc(node: ^ui.Semantic_Node) -> f32 {return node.rect.h}
	name := &r.state.edits.name
	name.open = true
	rig_settle(&r)
	r.state.model.library.edit.failure = .Name_Taken
	name.reply = .Refused
	from, to, biggest := least_step(&r, .Image, "First", height)
	testing.expect(t, from - to > 10, "the reason takes no room")
	testing.expectf(t, biggest < (from - to) * 0.7, "the picture jumped %v of %v px in one frame", biggest, from - to)
	name.reply = .None
	from, to, biggest = least_step(&r, .Image, "First", height)
	testing.expect(t, to - from > 10 && biggest < (to - from) * 0.7, "the picture jumped back")
}

@(test)
the_tag_field_opens_and_closes_step_by_step :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	width :: proc(node: ^ui.Semantic_Node) -> f32 {return node.rect.w}
	pill := app.pill_width(&r.c, "Add Tag", glyph = true)
	r.state.edits.tag.open = true
	rig_frame(&r, 0)
	from, open, biggest := least_step(&r, .Text_Field, "Tag", width)
	testing.expect(t, open > pill + 20 && biggest < (open - pill) * 0.7)
	r.state.edits.tag.open = false
	rig_frame(&r, 0)
	closed: f32
	from, closed, biggest = least_step(&r, .Pill, "Add Tag", width)
	testing.expect_value(t, closed, pill)
	testing.expectf(t, from > pill + 20 && biggest < (open - pill) * 0.7, "the field closed from %v by %v px in one frame", from, biggest)
}

@(test)
a_removed_tag_closes_up_and_returns_when_the_server_refuses :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	rig_click(t, &r, .Button, "Remove “two”")
	removed: model.Delete_Tag
	for effect in r.state.model.effects do if http, ok := effect.(model.Fx_Http); ok do removed = http.args.(model.Delete_Tag) or_else {}
	testing.expect_value(t, removed.tag, "two")
	testing.expect_value(t, removed.hash, "a")
	rig_settle(&r)
	testing.expect(t, !shown(&r, .Pill, "two"))
	testing.expect(t, shown(&r, .Pill, "one"))

	edit := r.state.model.library.edit
	model.edit_failed(&r.state.model, edit.id, {code = "internal", message = "The disk is full"}, r.state.now)
	rig_settle(&r)
	testing.expect(t, shown(&r, .Pill, "two"))
	testing.expect(t, app.detail_failure(r.state) != "")
	testing.expect(t, shown(&r, .Text, app.detail_failure(r.state)))

	r.state.model.library.selection = 2
	rig_settle(&r)
	testing.expect_value(t, app.detail_failure(r.state), "")
	testing.expect(t, !shown(&r, .Pill, "one"))
}

@(test)
tags_that_change_elsewhere_come_and_go_in_order :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	changed := [?]string{"zero", "one", "three"}
	r.images[0].tags = changed[:]
	rig_frame(&r, 0.016)
	testing.expect_value(t, len(r.state.detail.tags), 4)
	rig_settle(&r)
	testing.expect_value(t, len(r.state.detail.tags), 3)
	for tag, i in r.state.detail.tags do testing.expect_value(t, tag.name, changed[i])
}

@(test)
the_copy_pill_says_copied_for_a_moment :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	testing.expect(t, shown(&r, .Pill, "Copy"))
	r.state.model.library.last_copy = {
		key = 1,
		at  = r.state.now,
	}
	rig_frame(&r, 1)
	testing.expect(t, shown(&r, .Pill, "Copied"))
	rig_frame(&r, 0.5)
	testing.expect(t, shown(&r, .Pill, "Copy"))
	r.state.model.library.last_copy = {
		key = 2,
		at  = r.state.now,
	}
	rig_frame(&r, 0.1)
	testing.expect(t, shown(&r, .Pill, "Copy"))
}

@(test)
the_pills_ask_for_their_actions :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	rig_click(t, &r, .Pill, "Add Tag")
	rig_settle(&r)
	testing.expect(t, shown(&r, .Text_Field, "Tag"))
	testing.expect(t, !shown(&r, .Pill, "Add Tag"))
	rig_click(t, &r, .Pill, "Scan for Text")
	testing.expect(t, model.captions_is_scanning(&r.state.model, 1))
	rig_settle(&r)
	testing.expect(t, shown(&r, .Button, "Scanning…"))
}

@(test)
a_scan_asks_before_it_replaces_words_the_user_wrote :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	m := &r.state.model
	r.images[0].caption = model.Caption{text = "mine", source = .Manual}
	model.command(m, .Scan_Text, r.state.now)
	rig_settle(&r)
	testing.expect_value(t, len(m.popups.sheets), 1)
	testing.expect_value(t, m.popups.sheets[0].kind, model.Sheet_Kind.Replace_Text)
	testing.expect_value(t, m.library.edit.id, 0)

	clear(&m.popups.sheets)
	r.images[0].caption = model.Caption{source = .Manual}
	model.command(m, .Scan_Text, r.state.now)
	rig_settle(&r)
	testing.expect_value(t, len(m.popups.sheets), 0)
	testing.expect_value(t, r.state.detail.edit, m.library.edit.id)
	testing.expect_value(t, m.captions.clearing[m.library.edit.id], 1)
}

@(test)
a_scan_that_could_not_clear_the_text_says_so_under_the_pills :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	r.state.model.library.connection = model.Failed{}
	r.images[0].caption = model.Caption{source = .Manual}
	model.command(&r.state.model, .Scan_Text, r.state.now)
	rig_settle(&r)
	testing.expect_value(t, app.detail_failure(r.state), "Kura isn't connected.")
}

@(test)
the_text_pill_follows_the_caption :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	m := &r.state.model
	testing.expect_value(t, app.text_state(m, &r.images[0]), app.Text_State.None)
	m.captions.outcomes[1] = {}
	testing.expect_value(t, app.text_state(m, &r.images[0]), app.Text_State.Again)
	r.images[0].caption = model.Caption{text = "hello"}
	testing.expect_value(t, app.text_state(m, &r.images[0]), app.Text_State.Found)
	rig_settle(&r)
	testing.expect(t, shown(&r, .Pill, "Show Text"))
	r.images[0].caption = model.Caption{}
	testing.expect_value(t, app.text_state(m, &r.images[0]), app.Text_State.Again)
	m.captions.requested[1] = true
	m.captions.progress = model.Caption_Progress{}
	testing.expect_value(t, app.text_state(m, &r.images[0]), app.Text_State.Scanning)
	rig_settle(&r)
	testing.expect(t, shown(&r, .Button, "Scanning…"))
}

@(test)
a_spinner_waits_a_moment_before_it_shows :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	busy :: proc(r: ^Rig) -> bool {
		for node in r.tree.nodes do if node.role == .Progress do return true
		return false
	}
	testing.expect(t, busy(&r))
	r.state.model.library.selection = 2
	rig_frame(&r, 0.1)
	testing.expect(t, !busy(&r))
	rig_frame(&r, 0.2)
	testing.expect(t, !busy(&r))
	rig_frame(&r, 0.1)
	testing.expect(t, busy(&r))
}

@(test)
nothing_selected_is_said_only_when_there_are_images :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	r.state.model.library.selection = 0
	rig_settle(&r)
	testing.expect(t, shown(&r, .Text, "No Image Selected"))
	r.state.model.library.images = nil
	clear(&r.state.model.library.visible)
	rig_settle(&r)
	testing.expect(t, !shown(&r, .Text, "No Image Selected"))
}
