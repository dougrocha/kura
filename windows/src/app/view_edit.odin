package app

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "../model"
import "veil:input"
import "veil:text"
import "veil:ui"

TAG_RULE :: "A tag can't contain a comma or a line break."

CAPTION_HINT :: "Search finds this text. Leave it empty if the image has none."

DELETE_MESSAGE :: "This removes the image and its tags from your library. This can't be undone."

TAG_MATCHES :: 5

NAME_WIDTH :: 480

NAME_HEIGHT :: 28

@(private = "file")
NAME_EDIT_WIDTH :: 200

@(private = "file")
TAG_WIDTH :: 140

@(private = "file")
MATCHES_WIDTH :: 200

@(private = "file")
POPOVER_WIDTH :: 300

@(private = "file")
POPOVER_TEXT_HEIGHT :: 160

@(private = "file")
TEXT_FADE :: 12

@(private = "file")
CAPTION_WIDTH :: 420

@(private = "file")
CAPTION_HEIGHT :: 160

@(private = "file")
BUTTON :: ui.Size {
	kind = .Fit,
	min  = 76,
}

@(private = "file")
NAME := ui.id_root(DETAIL_NAME)

@(private = "file")
TEXT := ui.id_root(DETAIL_TEXT)

@(private = "file")
CAPTION := ui.id_root("caption editor")

@(private = "file")
DELETE := ui.id_root("delete image")

Edit_Reply :: enum u8 {
	None,
	Waiting,
	Refused,
}

Name_Edit :: struct {
	field: text.Edit,
	open:  bool,
	id:    u64,
	reply: Edit_Reply,
	back:  ui.Id,
}

Tag_Edit :: struct {
	field:   text.Edit,
	open:    bool,
	id:      u64,
	reply:   Edit_Reply,
	back:    ui.Id,
	sent:    string,
	problem: string,
	lit:     int,
	grab:    bool,
}

Caption_Edit :: struct {
	field: text.Edit,
	key:   model.Image_Key,
	id:    u64,
	reply: Edit_Reply,
}

Known_Tag :: struct {
	name:  string,
	count: int,
}

Edits :: struct {
	ready:    bool,
	key:      model.Image_Key,
	name:     Name_Edit,
	tag:      Tag_Edit,
	caption:  Caption_Edit,
	shown:    text.Edit,
	known:    []Known_Tag,
	known_at: u64,
	names:    virtual.Arena,
}

edits_close :: proc(app: ^App) {
	e := &app.edits
	for field in ([?]^text.Edit{&e.name.field, &e.tag.field, &e.caption.field, &e.shown}) do text.edit_destroy(field)
	delete(e.tag.sent, runtime.heap_allocator())
	virtual.arena_destroy(&e.names)
	e^ = {}
}

edits_follow :: proc(app: ^App, c: ^ui.Context, image: ^model.Image) {
	m, e := &app.model, &app.edits
	if !e.ready {
		e.ready = true
		for field in ([?]^text.Edit{&e.name.field, &e.tag.field}) do text.edit_init(field, allocator = runtime.heap_allocator())
		for field in ([?]^text.Edit{&e.caption.field, &e.shown}) do text.edit_init(field, true, allocator = runtime.heap_allocator())
	}
	if e.key != image.key {
		edits_leave(app)
		e.key = image.key
	}
	name_settle(app, c)
	tag_settle(app)
	if model.fulfill_action(m, .Rename, image.key) && !e.name.open {
		e.name.back = focus_to_return(c, NAME)
		e.name.open = true
	}
	if model.fulfill_action(m, .Add_Tag, image.key) do tag_start(app, c, focus_to_return(c, 0))
	if model.fulfill_action(m, .Delete, image.key) do model.sheet_push(m, {kind = .Confirm_Delete, key = image.key})
}

edits_open :: proc(app: ^App) -> bool {
	return app.edits.name.open || app.edits.tag.open || app.model.library.edit.running || len(app.model.popups.sheets) > 0
}

edits_leave :: proc(app: ^App) {
	m, e := &app.model, &app.edits
	if e.key == 0 do return
	left, still_there := model.image_for(m, e.key)
	if m.library.edit.id != e.caption.id do model.edit_detach(m)
	if e.name.open && e.name.reply == .None && still_there {
		if draft := edit_words(&e.name.field); draft != "" && draft != left.name do edit_unwatched(app, model.rename(m, e.key, draft))
	}
	if e.tag.open && e.tag.reply == .None && still_there {
		if draft := edit_words(&e.tag.field); draft != "" && tag_allowed(draft) do edit_unwatched(app, model.add_tag(m, e.key, draft))
	}
	e.name.open, e.name.reply = false, .None
	e.tag.open, e.tag.reply, e.tag.problem = false, .None, ""
	e.key = 0
}

@(private = "file")
edit_unwatched :: proc(app: ^App, id: u64) {
	edit := app.model.library.edit
	if edit.id == id && edit.failure != .None do model.show(&app.model, model.edit_failure_message(edit), .Error, app.now)
	model.edit_detach(&app.model)
}

@(private = "file")
edit_words :: proc(field: ^text.Edit) -> string {
	return strings.trim_space(text.edit_text(field))
}

@(private = "file")
edit_answer :: proc(m: ^model.Model, id: u64) -> Edit_Reply {
	edit := m.library.edit
	switch {
	case edit.id != id:
		return .None
	case edit.running:
		return .Waiting
	}
	return edit.failure == .None ? .None : .Refused
}

@(private = "file")
focus_to_return :: proc(c: ^ui.Context, own: ui.Id) -> ui.Id {
	return c.focus == 0 || c.focus == own ? LIBRARY_LIST : c.focus
}

@(private = "file")
name_settle :: proc(app: ^App, c: ^ui.Context) {
	name := &app.edits.name
	if name.reply != .Waiting do return
	name.reply = edit_answer(&app.model, name.id)
	if name.reply != .Waiting do c.rebuild = true
	switch name.reply {
	case .Waiting:
	case .None:
		name.open = false
		if c.focus == NAME do ui.focus(c, name.back, c.focus_ring)
	case .Refused:
		if name.open do ui.focus(c, NAME)
	}
}

@(private = "file")
command_keys :: proc(app: ^App, command: model.Command) -> Maybe(input.Key_Combo) {
	combo := command_combo(&app.model, command)
	return combo.key == .None ? nil : combo
}

name_failure :: proc(app: ^App) -> string {
	e := &app.edits
	if !e.name.open || e.name.reply != .Refused do return ""
	return model.edit_failure_message(app.model.library.edit, edit_words(&e.name.field))
}

name_field :: proc(app: ^App, c: ^ui.Context, image: ^model.Image) {
	name := &app.edits.name
	style := ui.Field_Style {
		text    = .Title,
		align   = .Center,
		width   = ui.fit(NAME_EDIT_WIDTH, NAME_WIDTH),
		height  = ui.dip(NAME_HEIGHT),
		invalid = name.reply == .Refused,
	}
	was := name.open
	s := ui.rename_field(c, NAME, &name.field, image.name, &name.open, style)
	if !was {
		ui.tooltip(c, s, "Click to rename", command_keys(app, .Rename))
		if s.clicked do name.back = s.focus_visible ? NAME : LIBRARY_LIST
		return
	}
	refused := name.reply == .Refused
	if s.changed && refused {
		name.reply = .None
		c.rebuild = true
	}
	if s.submitted && name.reply != .Waiting {
		if refused && !s.changed && s.focus_lost {
			name.open = false
			c.rebuild = true
		} else {
			name.id = model.rename(&app.model, image.key, s.name)
			name.reply = .Waiting
			name_settle(app, c)
		}
	}
	if name.open do return
	if name.reply == .Waiting do model.edit_detach(&app.model)
	name.reply = .None
	if !s.focus_lost do ui.focus(c, name.back, c.focus_ring)
}

@(private = "file")
tag_start :: proc(app: ^App, c: ^ui.Context, back: ui.Id) {
	tag := &app.edits.tag
	tag.grab = true
	if tag.open do return
	tag.open = true
	tag.back = back
	tag.lit = -1
	tag.problem = ""
	app.detail.edit = 0
	text.edit_set_text(&tag.field, "")
	c.rebuild = true
}

@(private = "file")
tag_stop :: proc(app: ^App, c: ^ui.Context) {
	tag := &app.edits.tag
	tag.open = false
	tag.problem = ""
	text.edit_set_text(&tag.field, "")
	if tag.reply == .Refused do app.detail.edit = 0
	c.rebuild = true
}

@(private = "file")
tag_settle :: proc(app: ^App) {
	tag := &app.edits.tag
	if tag.reply != .Waiting do return
	tag.reply = edit_answer(&app.model, tag.id)
	if tag.reply != .Refused do return
	if edit_words(&tag.field) == "" do text.edit_set_text(&tag.field, tag.sent)
	tag.open = true
	tag.grab = true
}

tag_allowed :: proc(tag: string) -> bool {
	return !strings.contains_any(tag, ",\n\r\v\f\u0085\u2028\u2029")
}

@(private = "file")
tag_send :: proc(app: ^App, c: ^ui.Context, image: ^model.Image, words: string) -> bool {
	tag := &app.edits.tag
	words := strings.trim_space(words)
	c.rebuild = true
	if !tag_allowed(words) {
		tag.problem = TAG_RULE
		return false
	}
	sent := strings.clone(words, runtime.heap_allocator())
	delete(tag.sent, runtime.heap_allocator())
	tag.sent = sent
	tag.id = model.add_tag(&app.model, image.key, sent)
	tag.reply = .Waiting
	tag.lit = -1
	app.detail.edit = tag.id
	text.edit_set_text(&tag.field, "")
	tag_settle(app)
	return true
}

add_tag_width :: proc(app: ^App, c: ^ui.Context) -> f32 {
	open := ui.anim(c, ui.id_root("tag field width"), app.edits.tag.open ? 1 : 0, ui.ANIM_NORMAL)
	return math.lerp(pill_width(c, "Add Tag", glyph = true), ui.px(c, TAG_WIDTH), open)
}

add_tag_pill :: proc(app: ^App, c: ^ui.Context, image: ^model.Image) -> ^ui.Box {
	if app.edits.tag.open do return tag_field(app, c, image)
	pill := ui.pill(c, ui.id(c, "add tag"), "Add Tag", ui.ICON_ADD)
	pill.box.width = ui.dip(ui.to_dip(c, add_tag_width(app, c)))
	ui.tooltip(c, pill, "Add a tag", command_keys(app, .Add_Tag))
	if pill.clicked do tag_start(app, c, pill.focus_visible ? pill.box.id : LIBRARY_LIST)
	return pill.box
}

@(private = "file")
tag_field :: proc(app: ^App, c: ^ui.Context, image: ^model.Image) -> ^ui.Box {
	tag := &app.edits.tag
	id := ui.id(c, "tag field")
	if tag.grab {
		tag.grab = false
		ui.focus(c, id)
	}
	style := ui.Field_Style {
		name        = "Tag",
		placeholder = "Tag",
		icon        = ui.ICON_TAG,
		width       = ui.dip(ui.to_dip(c, add_tag_width(app, c))),
		radius      = c.theme.metrics.control_height / 2,
		invalid     = tag.problem != "",
	}
	s := ui.text_field(c, id, &tag.field, style)
	if s.changed {
		tag.lit = -1
		tag.problem = ""
		if tag.reply == .Refused do tag.reply, app.detail.edit = .None, 0
	}
	draft := edit_words(&tag.field)
	matches := tag_matches(known_tags(app), image.tags, draft, context.temp_allocator)
	if ui.box_key(c, s.box, {key = .Down}) do tag.lit = (tag.lit + 1) % max(len(matches), 1)
	if ui.box_key(c, s.box, {key = .Up}) do tag.lit = (max(tag.lit, 0) + len(matches) - 1) % max(len(matches), 1)
	if tag.lit >= len(matches) do tag.lit = -1
	if ui.box_key(c, s.box, {key = .Escape}) {
		tag_stop(app, c)
		ui.focus(c, tag.back, c.focus_ring)
		return s.box
	}
	picked := ""
	if s.focused && len(matches) > 0 do picked = tag_list(app, c, id, matches)
	switch {
	case picked != "":
		tag_send(app, c, image, picked)
	case s.submitted && tag.lit >= 0:
		tag_send(app, c, image, matches[tag.lit])
	case s.submitted && draft != "":
		tag_send(app, c, image, draft)
	case s.submitted:
		tag_stop(app, c)
		ui.focus(c, tag.back, c.focus_ring)
	case !s.focus_lost:
	case draft == "" || tag.reply == .Refused:
		tag_stop(app, c)
	case tag_send(app, c, image, draft) && tag.reply != .Refused:
		tag.open = false
	}
	return s.box
}

@(private = "file")
tag_list :: proc(app: ^App, c: ^ui.Context, field: ui.Id, matches: []string) -> (picked: string) {
	tag := &app.edits.tag
	style := ui.Float_Style {
		layer       = .Popup,
		anchor      = ui.anchor_box(field, gap = 6),
		enter       = ui.ANIM_ENTER,
		exit        = ui.ANIM_EXIT,
		enter_scale = 0.98,
	}
	style.flags = {.Keep_Focus}
	style.axis = .Column
	style.width = ui.dip(MATCHES_WIDTH)
	style.pad = ui.pad_all(c.theme.metrics.popup_pad)
	style.paint = ui.popup_paint(c)
	ui.box_describe(ui.float(c, ui.id_child(field, "matches"), style), .Menu, "Tags")
	colors := &c.theme.colors
	for match, i in matches {
		row := ui.row(c, ui.id(c, match), {flags = {.Clickable, .Keep_Focus}, width = ui.fill(), height = ui.dip(c.theme.metrics.row_height), gap = 10, pad = ui.pad_xy(10, 0)})
		s := ui.signal(c, row)
		if s.hovered && c.mouse_moved && tag.lit != i {
			tag.lit = i
			c.rebuild = true
		}
		lit := tag.lit == i
		row.paint.radii = c.theme.metrics.row_radius
		if lit do row.paint.fill = ui.color_mix(colors.accent, colors.accent_down, s.down_t)
		ui.box_describe(row, .Menu_Item, match, "", lit ? {.Selected} : {})
		ui.icon(c, ui.ICON_TAG, 12, lit ? .On_Accent : .Muted)
		ui.label(c, match, .Body, lit ? .On_Accent : .Text, {trim = .Ellipsis}, ui.fill()).role = .None
		if s.clicked do picked = match
	}
	return
}

known_tags :: proc(app: ^App) -> []Known_Tag {
	m, e := &app.model, &app.edits
	if e.known_at == m.library.revision && e.known != nil do return e.known
	virtual.arena_free_all(&e.names)
	allocator := virtual.arena_allocator(&e.names)
	counts := make(map[string]int, context.temp_allocator)
	for image in m.library.images do for tag in image.tags do counts[tag] += 1
	known := make([]Known_Tag, len(counts), allocator)
	at := 0
	for name, count in counts {
		known[at] = {strings.clone(name, allocator), count}
		at += 1
	}
	slice.sort_by(known, proc(a, b: Known_Tag) -> bool {return a.count != b.count ? a.count > b.count : a.name < b.name})
	e.known, e.known_at = known, m.library.revision
	return known
}

tag_matches :: proc(known: []Known_Tag, taken: []string, draft: string, allocator := context.allocator) -> []string {
	found := make([dynamic]string, 0, TAG_MATCHES, allocator)
	wanted := strings.to_lower(draft, context.temp_allocator)
	for leading in ([?]bool{true, false}) {
		for tag in known {
			if len(found) == TAG_MATCHES do return found[:]
			at := strings.index(strings.to_lower(tag.name, context.temp_allocator), wanted)
			if at < 0 || (at == 0) != leading || tag.name == draft || slice.contains(taken, tag.name) do continue
			append(&found, tag.name)
		}
	}
	return found[:]
}

text_popover :: proc(app: ^App, c: ^ui.Context, image: ^model.Image, pill: ui.Id) {
	caption := image.caption.? or_else {}
	shown := &app.edits.shown
	if text.edit_text(shown) != caption.text do text.edit_set_text(shown, caption.text)
	if !ui.popover_begin(c, TEXT, ui.anchor_box(pill, .Below, .Center, 6), "Text", {width = ui.dip(POPOVER_WIDTH), pad = ui.pad_all(14), gap = 12}) do return
	defer ui.popover_end(c)
	words := ui.id(c, "words")
	{
		ui.column(c, 0, {width = ui.fill()})
		ui.text_editor(c, words, shown, {name = "Text", look = .Bare, read_only = true, height = ui.fit(max = POPOVER_TEXT_HEIGHT)})
		area := ui.id_child(words, "area")
		above, below := ui.scroll_offset(c, area).y, ui.scroll_state(c, area).limit.y
		text_fade(c, 0, above)
		text_fade(c, 1, below - above)
	}
	ui.row(c, 0, {width = ui.fill(), gap = 8})
	if ui.button(c, ui.id(c, "copy text"), "Copy").clicked {
		c.clipboard.write(c.clipboard.data, caption.text)
		ui.overlay_close(c, TEXT)
	}
	if ui.button(c, ui.id(c, "edit text"), "Edit…").clicked {
		ui.overlay_close(c, TEXT)
		model.command(&app.model, .Edit_Caption, app.now)
	}
	ui.spacer(c, ui.fill())
	if ui.button(c, ui.id(c, "scan text"), model.scan_title(image)).clicked {
		ui.overlay_close(c, TEXT)
		model.command(&app.model, .Scan_Text, app.now)
	}
}

@(private = "file")
text_fade :: proc(c: ^ui.Context, side, hidden: f32) {
	if hidden <= 0 do return
	popup := c.theme.colors.popup
	fade := edge(c, side, ui.dip(TEXT_FADE), popup, min(hidden / ui.px(c, TEXT_FADE), 1))
	fade.paint.fill2 = ui.color_alpha(popup, 0)
	if side > 0 do fade.paint.fill, fade.paint.fill2 = ui.color_alpha(popup, 0), popup
}

scan_menu :: proc(app: ^App, c: ^ui.Context, pill: ui.Signal) {
	pill.box.flags += {.Context_Menu}
	menu := ui.id_child(pill.box.id, "menu")
	if at, asked := pill.context_at.?; asked do ui.menu_open(c, menu, ui.anchor_point(at))
	if !ui.menu_begin(c, menu, "Text") do return
	if ui.menu_item(c, "Add Text…", {glyph = ui.ICON_EDIT}) do model.command(&app.model, .Edit_Caption, app.now)
	ui.menu_end(c)
}

@(private = "file")
caption_close :: proc(app: ^App) {
	caption := &app.edits.caption
	if caption.reply == .Waiting do model.edit_detach(&app.model)
	caption.key, caption.reply = 0, .None
	model.sheet_drop(&app.model, .Edit_Caption)
}

caption_sheet :: proc(app: ^App, c: ^ui.Context, key: model.Image_Key) {
	m, caption := &app.model, &app.edits.caption
	image, found := model.image_for(m, key)
	if !found || ui.overlay_dismissed(c, CAPTION) != .None {
		caption_close(app)
		return
	}
	field := ui.id_child(CAPTION, "text")
	if caption.key != key {
		caption.key, caption.reply = key, .None
		text.edit_set_text(&caption.field, (image.caption.? or_else {}).text)
	}
	if caption.reply == .Waiting {
		caption.reply = edit_answer(m, caption.id)
		if caption.reply == .None {
			caption_close(app)
			return
		}
	}

	ui.overlay_open(c, CAPTION)
	title := fmt.tprintf("Text in “%s”", image.name)
	if !ui.modal_begin(c, CAPTION, title, {width = ui.fill(max = CAPTION_WIDTH), gap = 10, focus_id = field, sticky = true}) do return
	defer ui.modal_end(c)
	closed := !ui.overlay_is_open(c, CAPTION)
	ui.label(c, CAPTION_HINT, .Body, .Muted, {wrap = .Word}, ui.fill())
	entry := ui.text_editor(c, field, &caption.field, {name = "Text", height = ui.dip(CAPTION_HEIGHT)})
	if entry.changed && caption.reply == .Refused do caption.reply = .None

	ui.modal_footer(c)
	if caption.reply == .Refused do ui.label(c, model.edit_failure_message(m.library.edit), .Body, .Danger, {trim = .Ellipsis}, ui.fill())
	else do ui.spacer(c, ui.fill())
	if ui.button(c, ui.id(c, "cancel"), "Cancel", width = BUTTON).clicked do closed = true
	save := ui.button(c, ui.id(c, "save"), "Save", .Primary, busy = caption.reply == .Waiting, width = BUTTON)
	ui.tooltip(c, save, "Save", input.Key_Combo{.Enter, {.Ctrl}})
	wanted := save.clicked || entry.submitted || ui.shortcut(c, {key = .Enter})
	switch {
	case closed:
		caption_close(app)
	case wanted && caption.reply != .Waiting:
		caption.id = model.set_caption(m, key, text.edit_text(&caption.field))
		caption.reply = .Waiting
		c.rebuild = true
	}
}

delete_sheet :: proc(app: ^App, c: ^ui.Context, key: model.Image_Key) {
	m := &app.model
	image, found := model.image_for(m, key)
	if !found {
		model.sheet_drop(m, .Confirm_Delete)
		return
	}
	question := ui.Confirm {
		title       = fmt.tprintf("Delete “%s”?", image.name),
		message     = DELETE_MESSAGE,
		confirm     = "Delete",
		cancel      = "Cancel",
		destructive = true,
	}
	if ui.overlay_dismissed(c, DELETE) == .None && !ui.overlay_is_open(c, DELETE) {
		ui.overlay_open(c, DELETE)
		ui.focus(c, ui.id_child(DELETE, "cancel"), true)
	}
	answer := ui.confirm(c, DELETE, question)
	if answer == .None do return
	model.sheet_drop(m, .Confirm_Delete)
	if answer == .Confirm do model.delete_image(m, key, app.now)
}
