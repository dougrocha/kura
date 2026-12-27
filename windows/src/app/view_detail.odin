package app

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "../media"
import "../model"
import "veil:draw"
import "veil:input"
import "veil:ui"

DETAIL :: "detail"

DETAIL_PICTURE :: "detail picture"

DETAIL_NAME :: "detail name"

DETAIL_TEXT :: "detail text"

COPIED_SECONDS :: 1.4

@(private = "file")
SPINNER_DELAY :: 0.25

@(private = "file")
PAD :: ui.Edges{32, 32, 32, 32}

@(private = "file")
PICTURE_RADIUS :: 8

@(private = "file")
PICTURE_LEAST :: 64

@(private = "file")
PICTURE_GAP :: 12

@(private = "file")
INFO_HEIGHT :: 16

@(private = "file")
INFO_GAP :: 2

@(private = "file")
PILLS_GAP :: 18

@(private = "file")
PILLS_WIDTH :: 560

@(private = "file")
PILL_GAP :: 8

@(private = "file")
FAILURE_HEIGHT :: 16

@(private = "file")
GLYPH_SCAN :: "\uEE6F"

@(private = "file")
GLYPH_TEXT :: "\uE8D2"

Shown_Tag :: struct {
	name:     string,
	presence: ui.Track,
	removing: bool,
}

Detail :: struct {
	key:     model.Image_Key,
	since:   f64,
	edit:    u64,
	tags:    [dynamic]Shown_Tag,
	names:   virtual.Arena,
}

Pill_Part :: enum u8 {
	Copy,
	Tag,
	Add_Tag,
	Text,
}

Pill_Cell :: struct {
	part:     Pill_Part,
	tag:      ^Shown_Tag,
	width:    f32,
	presence: f32,
}

detail_close :: proc(app: ^App) {
	edits_close(app)
	delete(app.detail.tags)
	virtual.arena_destroy(&app.detail.names)
	app.detail = {}
}

detail_draw :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	image, selected := model.selected_image(&app.model)
	if !selected {
		app.detail.key = 0
		edits_leave(app)
		if len(app.model.library.images) > 0 do empty_state(c, ui.ICON_PICTURE, "No Image Selected")
		return
	}
	edits_follow(app, c, image)
	detail_follow(app, c, image)
	captions_follow(app, image)

	id := ui.id_root(DETAIL)
	pane, _ := ui.rect_of(c, id)
	if ui.scroll_area(c, id, {width = ui.fill(), height = ui.fill(), align = .Center, justify = .Center, pad = PAD}) {
		area := ui.parent_box(c)
		ui.box_describe(area, .Group, "Details")
		planned := ui.frame_new(c, [2]f32)
		planned^ = {pane.w, pane.h}
		area.draw_data = planned
		area.draw = plan_check
		if ui.rect_empty(pane) do return

		inner := [2]f32{pane.w - ui.px(c, PAD[0]) - ui.px(c, PAD[2]), pane.h - ui.px(c, PAD[1]) - ui.px(c, PAD[3])}
		inner = {max(inner.x, 1), max(inner.y, 1)}
		failure := detail_failure(app)
		cells := pill_cells(app, c, image)
		lines, count := pill_lines(cells, min(inner.x, ui.px(c, PILLS_WIDTH)), context.temp_allocator)
		pills := f32(count) * ui.px(c, c.theme.metrics.control_height) + f32(count - 1) * ui.px(c, PILL_GAP)
		if failure != "" do pills += ui.px(c, PILL_GAP) + ui.px(c, FAILURE_HEIGHT)
		pills = math.round(ui.anim(c, ui.id_child(id, "pills height", int(image.key)), pills, ui.ANIM_NORMAL))

		misnamed := name_failure(app)
		refusal := misnamed != "" ? ui.px(c, FAILURE_HEIGHT) + ui.px(c, INFO_GAP) : 0
		refusal = math.round(ui.anim(c, ui.id_child(id, "name failure height", int(image.key)), refusal, ui.ANIM_NORMAL))
		below := pills + refusal
		for part in ([?]f32{PICTURE_GAP, NAME_HEIGHT, INFO_GAP, INFO_HEIGHT, PILLS_GAP}) do below += ui.px(c, part)
		picture(app, c, image, {inner.x, max(inner.y - below, ui.px(c, PICTURE_LEAST))})
		ui.spacer(c, ui.dip(PICTURE_GAP))
		name_field(app, c, image)
		ui.spacer(c, ui.dip(INFO_GAP))
		if ui.column(c, {flags = {.Clip}, width = ui.fill(), height = ui.dip(ui.to_dip(c, refusal)), align = .Center}) {
			if misnamed != "" do failure_line(c, misnamed)
		}
		info := ui.label(c, detail_info(image, app.model.library.facts[image.key] or_else {}), .Body, .Muted, {trim = .Ellipsis})
		info.height = ui.dip(INFO_HEIGHT)
		ui.spacer(c, ui.dip(PILLS_GAP))

		if ui.column(c, {width = ui.fill(), height = ui.dip(ui.to_dip(c, pills)), gap = PILL_GAP, align = .Center}, id = ui.id_child(id, "pills")) {
			for line in 0 ..< count {
				if ui.row(c, {height = ui.dip(c.theme.metrics.control_height)}) {
					for &cell, i in cells do if lines[i] == line do pill_cell(app, c, image, &cell)
				}
			}
			if failure == "" do return
			failure_line(c, failure)
		}
	}
}

@(private = "file")
failure_line :: proc(c: ^ui.Context, words: string) {
	ui.label(c, words, .Body, .Danger, {trim = .Ellipsis}).height = ui.dip(FAILURE_HEIGHT)
}

@(private = "file")
plan_check :: proc(c: ^ui.Context, b: ^ui.Box, l: ^draw.List) {
	if (^[2]f32)(b.draw_data)^ != {b.rect.w, b.rect.h} do c.rebuild = true
}

@(private = "file")
detail_follow :: proc(app: ^App, c: ^ui.Context, image: ^model.Image) {
	d := &app.detail
	if d.key != image.key {
		d.key = image.key
		d.since = app.now
		d.edit = 0
		model.want_facts(&app.model, image.key)
		clear(&d.tags)
		virtual.arena_free_all(&d.names)
		for tag in image.tags do append(&d.tags, detail_tag(d, tag, 1))
		return
	}

	if !app.model.library.edit.running do for &tag in d.tags do tag.removing = false
	merged := make([dynamic]Shown_Tag, 0, len(d.tags) + len(image.tags), context.temp_allocator)
	at := 0
	for tag in image.tags {
		for at < len(d.tags) && !slice.contains(image.tags, d.tags[at].name) {
			append(&merged, d.tags[at])
			at += 1
		}
		found := -1
		for shown, i in d.tags do if shown.name == tag do found = i
		append(&merged, found >= 0 ? d.tags[found] : detail_tag(d, tag, 0))
		at = max(at, found + 1)
	}
	for tag in d.tags[at:] do if !slice.contains(image.tags, tag.name) do append(&merged, tag)

	clear(&d.tags)
	for &tag in merged {
		kept := slice.contains(image.tags, tag.name)
		presence := ui.track_step(c, &tag.presence, kept && !tag.removing ? 1 : 0, ui.ANIM_NORMAL)
		if kept || presence > 0 do append(&d.tags, tag)
	}
}

@(private = "file")
detail_tag :: proc(d: ^Detail, name: string, presence: f32) -> Shown_Tag {
	return {name = strings.clone(name, virtual.arena_allocator(&d.names)), presence = ui.track_at(presence)}
}

detail_failure :: proc(app: ^App) -> string {
	if app.edits.tag.problem != "" do return app.edits.tag.problem
	edit := app.model.library.edit
	if app.detail.edit == 0 || edit.id != app.detail.edit do return ""
	return model.edit_failure_message(edit)
}

shows_gif_badge :: proc(image: ^model.Image, facts: model.Facts) -> bool {
	return image.mime == "image/gif" || image.animatable && facts.duration > 0
}

detail_info :: proc(image: ^model.Image, facts: model.Facts, allocator := context.temp_allocator) -> string {
	parts := make([dynamic]string, 0, 2, context.temp_allocator)
	if !shows_gif_badge(image, facts) {
		kind := image.mime[strings.last_index_byte(image.mime, '/') + 1:]
		append(&parts, kind == "" ? "Image" : strings.to_upper(kind, context.temp_allocator))
	} else if facts.duration > 0 {
		append(&parts, fmt.tprintf("%d s", max(1, int(math.round(facts.duration)))))
	}
	if facts.width > 0 do append(&parts, fmt.tprintf("%d × %d", facts.width, facts.height))
	return strings.join(parts[:], ", ", allocator)
}

picture_shape :: proc(facts: model.Facts, seen: [2]f32) -> [2]f32 {
	known := [2]f32{f32(facts.width), f32(facts.height)}
	if seen.x <= 0 || seen.y <= 0 do return known
	if known.x <= 0 || known.y <= 0 do return seen
	off := known * (max(seen.x, seen.y) / max(known.x, known.y)) - seen
	return abs(off.x) <= 1 && abs(off.y) <= 1 ? known : seen
}

picture_size :: proc(shape, room: [2]f32) -> [2]f32 {
	if shape.x <= 0 || shape.y <= 0 do return room
	k := min(room.x / shape.x, room.y / shape.y)
	return {max(math.round(shape.x * k), 1), max(math.round(shape.y * k), 1)}
}

@(private = "file")
Picture :: struct {
	under, over: media.Still,
	moving:      Moving,
}

@(private = "file")
picture :: proc(app: ^App, c: ^ui.Context, image: ^model.Image, room: [2]f32) {
	over, under: media.Still
	if app.media.open {
		over = media.still(&app.media, image, .Preview)
		if over.opacity < 1 do under, _ = media.stand_in(&app.media, image.key)
		if over.state == .Ready do prefetch_neighbors(app, image)
	}
	switch over.state {
	case .Ready, .Loading:
	case .Missing, .Failed, .No_Room, .Not_Animated:
		if ui.column(c, {width = ui.dip(ui.to_dip(c, room.x)), height = ui.dip(ui.to_dip(c, room.y))}) {
			slot := ui.parent_box(c)
			ui.within(c, slot)
			empty_state(c, ui.ICON_WARNING, "Can't Load Preview")
			return
		}
	}

	facts := app.model.library.facts[image.key] or_else {}
	seen := over.state == .Ready ? over.size : under.size
	size := picture_size(picture_shape(facts, seen), room)
	b := ui.box(c, ui.id_root(DETAIL_PICTURE), {.Drag_Source})
	grabbed := ui.signal(c, b)
	drag_watch(app, grabbed, image.key, grabbed.rect, .Its_Press)
	b.width, b.height = ui.dip(ui.to_dip(c, size.x)), ui.dip(ui.to_dip(c, size.y))
	b.align = .Center
	b.justify = .Center
	b.paint.radii = min(PICTURE_RADIUS, ui.to_dip(c, min(size.x, size.y)) / 4)
	pair := ui.frame_new(c, Picture)
	pair.under, pair.over = under, over
	b.draw_data = pair
	b.draw = picture_draw
	ui.box_describe(b, .Image, image.name, "", over.state == .Ready ? {} : {.Busy})
	if over.state == .Ready do pair.moving = detail_plays(app, c, b, image)
	copy_burst(app, c, b, image.key, b.paint.radii[0])
	if over.state == .Ready || under.state == .Ready do return

	if facts.width > 0 do b.paint.fill = ui.color_alpha(c.theme.colors.text, 0.05)
	due := app.detail.since + SPINNER_DELAY
	if app.now < due {
		ui.wake(c, due)
		return
	}
	ui.within(c, b)
	ui.spinner(c, 20)
}

@(private = "file")
picture_draw :: proc(c: ^ui.Context, b: ^ui.Box, l: ^draw.List) {
	pair := (^Picture)(b.draw_data)
	edge, thin := ui.color_alpha(c.theme.colors.text, 0.1), ui.stroke_px(c, 1)
	for still in ([?]media.Still{pair.under, pair.over}) {
		if pair.moving.opacity >= 1 || still.state != .Ready || still.opacity <= 0 do continue
		draw.push_opacity(l, still.opacity)
		draw.image(l, b.rect, still.texture, radii = ui.box_radii(c, b), stroke = edge, stroke_width = thin)
		draw.pop_opacity(l)
	}
	moving_draw(l, b.rect, pair.moving, ui.box_radii(c, b), edge, thin)
}

@(private = "file")
prefetch_neighbors :: proc(app: ^App, image: ^model.Image) {
	row, shown := model.visible_position(&app.model, image.key)
	if !shown do return
	for step in ([?]int{1, -1}) {
		near := row + step
		if near >= 0 && near < len(app.model.library.visible) do media.prefetch(&app.media, model.visible_image(&app.model, near), .Preview)
	}
}

Text_State :: enum u8 {
	None,
	Again,
	Scanning,
	Found,
}

@(private = "file", rodata)
TEXT_TITLES := [Text_State]string {
	.None     = "Scan for Text",
	.Again    = "Scan Again",
	.Scanning = "Scanning…",
	.Found    = "Show Text",
}

text_state :: proc(m: ^model.Model, image: ^model.Image) -> Text_State {
	if model.captions_is_scanning(m, image.key) do return .Scanning
	if caption, has := image.caption.?; has && caption.text != "" do return .Found
	_, tried := model.captions_outcome(m, image.key)
	return tried ? .Again : .None
}

@(private = "file")
pill_cells :: proc(app: ^App, c: ^ui.Context, image: ^model.Image) -> []Pill_Cell {
	cells := make([dynamic]Pill_Cell, 0, len(app.detail.tags) + 3, context.temp_allocator)
	append(&cells, Pill_Cell{part = .Copy, width = ui.px(c, c.theme.metrics.control_height), presence = 1})
	for &tag in app.detail.tags {
		presence := ui.track_value(tag.presence, c.now)
		append(&cells, Pill_Cell{part = .Tag, tag = &tag, width = pill_width(c, tag.name, removable = true), presence = presence})
	}
	append(&cells, Pill_Cell{part = .Add_Tag, width = add_tag_width(app, c), presence = 1})
	append(&cells, Pill_Cell{part = .Text, width = pill_width(c, TEXT_TITLES[text_state(&app.model, image)], glyph = true), presence = 1})
	for &cell in cells do cell.width += ui.px(c, PILL_GAP)
	return cells[:]
}

text_width :: proc(c: ^ui.Context, str: string) -> f32 {
	style := c.theme.text[.Body]
	size := c.measure.measure(
		c.measure.data,
		str,
		{
			style = {family = style.family, weight = style.weight, size_dip = style.size, italic = style.italic, tabular = style.tabular},
			scale = c.scale,
			line_height = ui.px(c, style.line_height),
		},
		nil,
	)
	return size.x
}

pill_width :: proc(c: ^ui.Context, title: string, glyph := false, removable := false) -> f32 {
	width := math.ceil(text_width(c, title)) + ui.px(c, 12)
	if glyph do width += ui.px(c, 12) + ui.px(c, 7)
	return width + (removable ? ui.px(c, 7) + ui.px(c, 18) + ui.px(c, 6) : ui.px(c, 12))
}

pill_lines :: proc(cells: []Pill_Cell, room: f32, allocator := context.allocator) -> (lines: []int, count: int) {
	wrap :: proc(cells: []Pill_Cell, room: f32, lines: []int) -> int {
		line, x := 0, f32(0)
		for cell, i in cells {
			width := math.round(cell.width * cell.presence)
			if x > 0 && x + width > room do line, x = line + 1, 0
			x += width
			if lines != nil do lines[i] = line
		}
		return line + 1
	}
	count = wrap(cells, room, nil)
	low, high := f32(0), room
	for count > 1 && high - low > 1 {
		middle := (low + high) / 2
		if wrap(cells, middle, nil) > count do low = middle
		else do high = middle
	}
	lines = make([]int, len(cells), allocator)
	wrap(cells, high, lines)
	return
}

@(private = "file")
pill_cell :: proc(app: ^App, c: ^ui.Context, image: ^model.Image, cell: ^Pill_Cell) {
	if cell.presence <= 0 do return
	b := ui.stack_box(c, 0, .Row, {height = ui.dip(c.theme.metrics.control_height), pad = ui.pad_xy(PILL_GAP / 2, 0)})
	whole := cell.presence >= 1
	if !whole {
		b.flags += {.Clip}
		b.width = ui.dip(ui.to_dip(c, math.round(cell.width * cell.presence)))
		b.opacity = cell.presence
	}
	ui.within(c, b)
	pill: ^ui.Box
	switch cell.part {
	case .Copy:
		pill = copy_pill(app, c, image)
	case .Tag:
		pill = tag_pill(app, c, image, cell.tag)
	case .Add_Tag:
		pill = add_tag_pill(app, c, image)
	case .Text:
		pill = text_pill(app, c, image)
	}
	if !whole do pill.width = ui.dip(ui.to_dip(c, cell.width - ui.px(c, PILL_GAP)))
}

@(private = "file")
copy_pill :: proc(app: ^App, c: ^ui.Context, image: ^model.Image) -> ^ui.Box {
	last := app.model.library.last_copy
	copied := last.key == image.key && app.now < last.at + COPIED_SECONDS
	if copied do ui.wake(c, last.at + COPIED_SECONDS)
	pill := ui.pill(c, copied ? "Copied" : "Copy", copied ? ui.ICON_CHECK : ui.ICON_COPY, .Primary, icon_only = true, id = "copy")
	ui.tooltip(c, pill, "Copy the image", input.Key_Combo{key = .C, mods = {.Ctrl}})
	if pill.clicked do model.command(&app.model, .Copy, app.now)
	return pill.box
}

@(private = "file")
tag_pill :: proc(app: ^App, c: ^ui.Context, image: ^model.Image, tag: ^Shown_Tag) -> ^ui.Box {
	tags := ui.id(c, "tags")
	pill := ui.pill(c, tag.name, kind = .Tag, removable = true, id = ui.id_child(tags, tag.name))
	if !pill.remove || tag.removing || !slice.contains(image.tags, tag.name) do return pill.box
	app.detail.edit = model.remove_tag(&app.model, image.key, tag.name)
	tag.removing = true
	if !pill.focused do return pill.box
	next := ui.id(c, "add tag")
	for shown, i in app.detail.tags do if shown.name == tag.name && i + 1 < len(app.detail.tags) do next = ui.id_child(tags, app.detail.tags[i + 1].name)
	ui.focus(c, next, pill.focus_visible)
	return pill.box
}

@(private = "file")
text_pill :: proc(app: ^App, c: ^ui.Context, image: ^model.Image) -> ^ui.Box {
	id := ui.id(c, "text")
	state := text_state(&app.model, image)
	title := TEXT_TITLES[state]
	switch state {
	case .Scanning:
		busy := ui.button(c, title, glyph = GLYPH_SCAN, busy = true, id = id)
		busy.box.paint.radii = c.theme.metrics.control_height / 2
		return busy.box
	case .Found:
		pill := ui.pill(c, title, GLYPH_TEXT, id = id)
		ui.tooltip(c, pill, "The words in this image")
		if pill.clicked do ui.overlay_open(c, ui.id_root(DETAIL_TEXT))
		text_popover(app, c, image, pill.box.id)
		return pill.box
	case .None, .Again:
	}
	pill := ui.pill(c, title, GLYPH_SCAN, id = id)
	tip := "Read the words in this image, so search finds them"
	if outcome, tried := model.captions_outcome(&app.model, image.key); tried do tip = model.caption_outcome_words(outcome)
	ui.tooltip(c, pill, tip)
	if pill.clicked do model.command(&app.model, .Scan_Text, app.now)
	scan_menu(app, c, pill)
	return pill.box
}
