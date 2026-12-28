package app

import "core:strings"
import "core:unicode/utf8"
import "../media"
import "../model"
import "veil:draw"
import "veil:input"
import "veil:text"
import "veil:ui"

ROW_HEIGHT :: 52

ROW_GAP :: 2

ROW_PAD :: 6

THUMB_SIDE :: 40

THUMB_RADIUS :: 6

NEARBY_ROWS :: 8

SNIPPET_ROOM :: 30

SNIPPET_LEAD :: 14

LIBRARY_SEARCH := ui.id_root("library search")

LIBRARY_LIST := ui.id_root("library list")

Row_Menu :: struct {
	key: model.Image_Key,
	at:  [2]f32,
}

Row_Note :: struct {
	str:   string,
	spans: []text.Span,
}

@(private = "file")
Thumb :: struct {
	picture: media.Still,
	moving:  Moving,
	rest:    draw.Color,
	edge:    draw.Color,
	radius:  f32,
}

sidebar :: proc(app: ^App, c: ^ui.Context) {
	search_box(app, c)
	search_fallback(app, c)
	line := ui.box(c)
	line.width, line.height = ui.fill(), ui.hairline(c)
	line.paint.fill = ui.color_alpha(c.theme.colors.divider, clamp(ui.scroll_offset(c, LIBRARY_LIST).y / ui.px(c, 8), 0, 1))
	if ui.column(c, {width = ui.fill(), height = ui.fill()}, id = "results") {
		image_list(app, c)
		row_menu(app, c)
		if query := model.search_query(&app.model); query != "" && len(app.model.library.visible) == 0 do no_results(c, query)
	}
}

@(private = "file")
search_box :: proc(app: ^App, c: ^ui.Context) {
	main, m := &app.main, &app.model
	edit := &main.search
	if edit.allocator.procedure == nil do text.edit_init(edit)
	if text.edit_text(edit) != m.library.search.text do text.edit_set_text(edit, m.library.search.text)
	if app.focus_search || slash_typed(c) {
		app.focus_search = false
		edit.anchor, edit.cursor = 0, len(edit.buf)
		ui.focus(c, LIBRARY_SEARCH)
	}

	if ui.row(c, {width = ui.fill(), pad = ui.pad_all(6)}) {
		field := ui.search_field(c, edit, "Search", {hint = "/", disabled = !m.library.has_library}, id = LIBRARY_SEARCH)
		if field.changed {
			model.set_search(m, text.edit_text(edit), app.now)
			main.searched = true
		}
		if field.submitted do model.pick_best_match(m, app.now)
		if ui.box_key(c, field.box, {key = .Escape}) do ui.focus(c, LIBRARY_LIST)
		if ui.box_key(c, field.box, {key = .Down}) do enter_list(app, c)
	}
}

@(private = "file")
slash_typed :: proc(c: ^ui.Context) -> bool {
	if ui.parent_box(c).owner != ui.key_scope(c) do return false
	for &queued in c.queue {
		typed, is_text := queued.event.(input.Text_Event)
		if !is_text || queued.used || typed.text != "/" do continue
		if state, found := c.states[queued.focus]; found && .Text_Input in state.flags do continue
		queued.used = true
		return true
	}
	return false
}

@(private = "file")
enter_list :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	row, _ := model.visible_position(m, m.library.selection)
	if len(m.library.visible) == 0 do return
	model.select(m, model.visible_image(m, min(row + 1, len(m.library.visible) - 1)).key)
	ui.focus(c, LIBRARY_LIST, true)
}

@(private = "file")
image_list :: proc(app: ^App, c: ^ui.Context) {
	main, m := &app.main, &app.model
	main.row_menu = nil
	settled := main.searched && model.search_settled(m)
	if settled do main.searched = false
	if settled && model.search_query(m) != "" do ui.scroll_to(c, LIBRARY_LIST, {}, false)

	items := ui.Items {
		count = len(m.library.visible),
		key   = proc(data: rawptr, index: int) -> u64 {return u64(model.visible_image((^model.Model)(data), index).key)},
		data  = m,
	}
	if row, found := model.visible_position(m, m.library.selection); found do items.selected = row
	style := ui.List_Style {
		width      = ui.fill(),
		height     = ui.fill(),
		pad        = {6, 1, 6, 6},
		gap        = ROW_GAP,
		row_height = ROW_HEIGHT,
		paint      = {radii = c.theme.metrics.pane_radius - 1},
		draggable  = true,
	}
	list := ui.list_begin(c, LIBRARY_LIST, "Library", items, style)
	for row in list.first ..= list.last do image_row(app, c, &list, row)
	for row in list.last + 1 ..< min(list.last + 1 + NEARBY_ROWS, items.count) do row_prefetch(app, c, row)
	for row in max(list.first - NEARBY_ROWS, 0) ..< list.first do row_prefetch(app, c, row)
	result := ui.list_end(&list)

	if settled && model.search_query(m) == "" do reveal_selected(app, c)
	if items.count > 0 && !main.greeted {
		main.greeted = true
		if c.focus == 0 do ui.focus(c, LIBRARY_LIST)
	}
	if row, chosen := result.select.?; chosen do model.select(m, model.visible_image(m, row).key)
	if row, chosen := result.activate.?; chosen do model.pick(m, model.visible_image(m, row).key, app.now)
	menu := result.context_menu.? or_else {}
	row, on_row := menu.index.?
	if !on_row do return
	key := model.visible_image(m, row).key
	if key != m.library.selection do model.select(m, key)
	main.row_menu = Row_Menu{key, menu.at}
}

@(private = "file")
reveal_selected :: proc(app: ^App, c: ^ui.Context) {
	row, found := model.visible_position(&app.model, app.model.library.selection)
	if !found do return
	top := f32(row) * (ui.px(c, ROW_HEIGHT) + ui.px(c, ROW_GAP))
	ui.scroll_reveal(c, LIBRARY_LIST, top, top + ui.px(c, ROW_HEIGHT), smooth = false)
}

@(private = "file")
row_prefetch :: proc(app: ^App, c: ^ui.Context, row: int) {
	if app.media.open do media.prefetch(&app.media, model.visible_image(&app.model, row), media.thumb_variant(ui.px(c, THUMB_SIDE)))
}

@(private = "file")
image_row :: proc(app: ^App, c: ^ui.Context, list: ^ui.List, row: int) {
	image := model.visible_image(&app.model, row)
	note := row_note(&app.model, image)
	if ui.list_row(list, row) {
		item := list.item
		item.box.gap = 10
		item.box.pad = {ROW_PAD, 0, 10, 0}
		ui.box_describe(item.box, .List_Row, image.name, row_words(app, image, note), item.selected ? {.Selected} : {})
		drag_watch(app, item, image.key, row_thumb(c, item.rect), .Its_Box)
		thumb := thumbnail(app, c, image, THUMB_SIDE, THUMB_RADIUS)
		(^Thumb)(thumb.draw_data).moving = row_plays(app, c, thumb, image, item.hovered && !item.dragging)
		copy_burst(app, c, thumb, image.key, THUMB_RADIUS)
		if ui.column(c, {width = ui.fill(), gap = 1}) {
			name := ui.box(c)
			name.width = ui.fill()
			ui.box_text(c, name, image.name, c.theme.text[.Body], item.selected ? c.theme.colors.text_strong : item.ink, {trim = .Ellipsis})
			if note.str == "" do return
			line := ui.box(c)
			line.width = ui.fill()
			ui.box_text(c, line, note.str, c.theme.text[.Caption], item.soft, {trim = .Ellipsis, spans = note.spans, colors = {item.soft, c.theme.colors.text_strong}})
		}
	}
}

@(private = "file")
row_thumb :: proc(c: ^ui.Context, row: ui.Rect) -> ui.Rect {
	side := ui.px(c, THUMB_SIDE)
	return {row.x + ui.px(c, ROW_PAD), row.y + (row.h - side) / 2, side, side}
}

thumbnail :: proc(app: ^App, c: ^ui.Context, image: ^model.Image, side, radius: f32) -> ^ui.Box {
	colors := &c.theme.colors
	thumb := ui.frame_new(c, Thumb)
	thumb^ = {
		rest   = ui.color_alpha(colors.text, 0.08),
		edge   = ui.color_alpha(colors.text, 0.1),
		radius = radius,
	}
	if app.media.open do thumb.picture = media.still(&app.media, image, media.thumb_variant(ui.px(c, side)))
	b := ui.box(c)
	b.width, b.height = ui.dip(side), ui.dip(side)
	b.draw, b.draw_data = thumb_draw, thumb
	#partial switch thumb.picture.state {
	case .Missing, .Failed:
		style := c.theme.text[.Icon_Small]
		style.size = side * 0.4
		ui.box_text(c, b, ui.ICON_PICTURE, style, colors.text_faint, {align = .Center})
	}
	return b
}

@(private = "file")
thumb_draw :: proc(c: ^ui.Context, b: ^ui.Box, l: ^draw.List) {
	thumb := (^Thumb)(b.draw_data)
	picture := thumb.picture
	radius := thumb.radius * c.scale
	defer moving_draw(l, b.rect, thumb.moving, radius, thumb.edge, ui.stroke_px(c, 1))
	if thumb.moving.opacity >= 1 do return
	if picture.state != .Ready || picture.opacity < 1 do draw.rect(l, b.rect, thumb.rest, radius)
	if picture.state != .Ready do return
	draw.push_opacity(l, picture.opacity)
	draw.image(l, b.rect, picture.texture, media.cover_uv(picture.size, {b.rect.w, b.rect.h}), radius, stroke = thumb.edge, stroke_width = ui.stroke_px(c, 1))
	draw.pop_opacity(l)
}

@(private = "file")
row_words :: proc(app: ^App, image: ^model.Image, note: Row_Note) -> string {
	if !has_gif_badge(app, image) do return note.str
	return note.str == "" ? "GIF" : strings.concatenate({"GIF, ", note.str}, context.temp_allocator)
}

row_note :: proc(m: ^model.Model, image: ^model.Image, allocator := context.temp_allocator) -> (note: Row_Note) {
	snippet, found := m.library.snippets[image.key]
	if !found {
		note.str = strings.join(image.tags, ", ", allocator)
		return
	}
	b := strings.builder_make(allocator)
	spans := make([dynamic]text.Span, 0, len(snippet.segments), allocator)
	for segment, i in snippet.segments {
		part, cut := segment.text, i == 0 && snippet.leading_cut
		if i == 0 && !segment.matched && len(snippet.segments) > 1 {
			kept, shortened := snippet_lead(segment.text, snippet.segments[1].text)
			part, cut = kept, cut || shortened
		}
		if cut do strings.write_string(&b, "…")
		start := strings.builder_len(b)
		for letter in part do strings.write_rune(&b, strings.is_space(letter) ? ' ' : letter)
		if segment.matched do append(&spans, text.Span{start = start, end = strings.builder_len(b), weight = 600, color = 1})
	}
	if snippet.trailing_cut do strings.write_string(&b, "…")
	return {strings.to_string(b), spans[:]}
}

@(private = "file")
snippet_lead :: proc(lead, match: string) -> (kept: string, shortened: bool) {
	count := utf8.rune_count(lead)
	if count <= SNIPPET_LEAD || count + utf8.rune_count(match) <= SNIPPET_ROOM do return lead, false
	kept = lead[utf8.rune_offset(lead, count - SNIPPET_LEAD):]
	if space := strings.index_byte(kept, ' '); space >= 0 && space + 1 < len(kept) do kept = kept[space + 1:]
	return kept, true
}

@(private = "file")
no_results :: proc(c: ^ui.Context, query: string) {
	title := strings.concatenate({"No Results for “", query, "”"}, context.temp_allocator)
	note := "Check the spelling or try a new search."
	if ui.column(c, {flags = {.Floating}, width = ui.fill(), height = ui.fill(), align = .Center, justify = .Center, pad = {20, 0, 20, 40}}, id = "no results") {
		state := ui.parent_box(c)
		ui.box_describe(state, .Group, title, note)
		ui.icon(c, ui.ICON_SEARCH, 28, .Faint)
		ui.spacer(c, ui.dip(12))
		ui.label(c, title, .Strong, .Strong, {align = .Center, wrap = .Anywhere, trim = .Ellipsis, max_lines = 3}, ui.fill())
		ui.spacer(c, ui.dip(4))
		ui.label(c, note, .Caption, .Muted, {align = .Center, wrap = .Word}, ui.fill())
	}
}
