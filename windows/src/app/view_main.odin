package app

import "core:fmt"
import "core:math"
import "core:strings"
import "../model"
import "../server"
import "veil:draw"
import "veil:input"
import "veil:text"
import "veil:ui"

GLYPH_LIBRARY :: "\uE91B"

GLYPH_MINIMIZE :: "\uE921"
GLYPH_MAXIMIZE :: "\uE922"
GLYPH_RESTORE :: "\uE923"

SIDEBAR_MIN :: 220

SIDEBAR_MAX :: 320

DETAIL_MIN :: 440

OPENING_DELAY :: 0.4

TITLE_SIDE :: 216

TITLE_GAP :: 8

STATE_WIDTH :: 320

LIBRARY_SPLIT := ui.id_root("library split")

DETAIL_PANE := ui.id_root("detail pane")

Main_View :: struct {
	search:        text.Edit,
	searched:      bool,
	greeted:       bool,
	row_menu:      Maybe(Row_Menu),
	menu_image:    model.Image_Key,
	notice:        Notice_Bar,
	sidebar_width: f32,
	resizing:      bool,
	opening_since: f64,
}

main_view :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	gap := c.theme.metrics.pane_gap
	if ui.column(c, {width = ui.fill(), height = ui.fill()}) {
		title_bar(app, c, frame)
		if ui.column(c, {width = ui.fill(), height = ui.fill(), pad = {gap, 0, gap, gap}}) {
			panes(app, c, frame)
		}
	}
}

main_view_close :: proc(main: ^Main_View) {
	text.edit_destroy(&main.search)
	notice_forget(&main.notice)
	main^ = {}
}

@(private = "file")
panes :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	main := &app.main
	if !main.resizing do main.sidebar_width = app.model.settings.sidebar_width
	style := ui.Split_Style {
		width      = ui.fill(),
		height     = ui.fill(),
		min_first  = SIDEBAR_MIN,
		max_first  = SIDEBAR_MAX,
		min_second = DETAIL_MIN,
		reset      = model.SIDEBAR_WIDTH,
	}
	split := ui.split_begin(c, LIBRARY_SPLIT, &main.sidebar_width, style)
	if ui.split_first(&split) {
		pane_dress(c, ui.parent_box(c))
		sidebar(app, c)
	}
	if ui.split_second(&split) {
		if ui.column(c, {width = ui.fill(), height = ui.fill()}, id = DETAIL_PANE) {
			pane_dress(c, ui.parent_box(c))
			detail(app, c, frame)
		}
	}
	result := ui.split_end(&split)
	main.resizing = result.dragging
	if !result.changed do return
	next := app.model.settings
	next.sidebar_width = math.round(result.size)
	model.settings_update(&app.model, next)
}

@(private = "file")
pane_dress :: proc(c: ^ui.Context, pane: ^ui.Box) {
	pane.pad = ui.pad_all(1)
	pane.paint = {
		fill         = c.theme.colors.pane,
		stroke       = c.theme.colors.pane_border,
		stroke_width = 1,
		radii        = c.theme.metrics.pane_radius,
	}
}

@(private = "file")
title_bar :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	m := &app.model
	colors := &c.theme.colors
	height := ui.dip(c.theme.metrics.title_bar_height)
	if ui.row(c, {width = ui.fill(), height = height, gap = TITLE_GAP}, id = "title bar") {
		bar := ui.parent_box(c)
		bar.region = .Caption
		if ui.row(c, {width = ui.fill(), height = ui.fill(), gap = TITLE_GAP, pad = {12, 0, 0, 0}}) {
			app_tile(c)
			app_menu(app, c, ui.icon_button(c, ui.ICON_MENU, "Menu"))
			ui.separator(c, ui.dip(18))
			if ui.row(c, {width = ui.fill(), gap = 9, pad = {4, 0, 0, 0}}) {
				ui.icon(c, GLYPH_LIBRARY, 12, .Muted)
				title, counts := library_title(m), library_counts(m)
				if ui.column(c, {width = ui.fill(), pad = {0, 0, 0, 2}}, id = "library") {
					names := ui.parent_box(c)
					ui.box_describe(names, .Group, title, counts)
					title_line(c, title, .Strong, frame.active ? colors.text_strong : colors.text_muted, 15)
					ui.box_describe(title_line(c, counts, .Caption, colors.text_muted, 12), .Group, "Status", counts)
				}
			}
		}
		room := ui.to_dip(c, frame.size.x) - 2 * (TITLE_SIDE + TITLE_GAP)
		noticed := !m.popups.settings_open && notice_strip(app, c, LIBRARY_LIST, ui.fit(max = room))
		if ui.row(c, {width = noticed ? ui.fill() : ui.fit(), height = ui.fill(), gap = TITLE_GAP, justify = .End}) {
			combo: Maybe(input.Key_Combo)
			if keys, set := model.key_shown(m.settings, .Add_Images).?; set do combo = key_combo_shown(keys)
			add := ui.icon_button(c, ui.ICON_ADD, "", disabled = !model.is_ready(m), id = "Add Images")
			ui.box_describe(add.box, .Button, "Add Images")
			ui.tooltip(c, add, ADD_HINT, combo)
			if add.clicked do model.command(m, .Add_Images, app.now)
			ui.separator(c, ui.dip(18))
			if ui.row(c, {height = ui.fill()}, id = "caption buttons") {
				caption_button(c, "Minimize", GLYPH_MINIMIZE, .Minimize)
				caption_button(c, frame.maximized ? "Restore" : "Maximize", frame.maximized ? GLYPH_RESTORE : GLYPH_MAXIMIZE, .Maximize)
				caption_button(c, "Close", ui.ICON_CLOSE, .Close)
			}
		}
	}
}

ADD_HINT :: "Add images. You can also drop or paste them."

@(private = "file")
app_tile :: proc(c: ^ui.Context) {
	tile := ui.box(c)
	tile.width, tile.height = ui.dip(16), ui.dip(16)
	tile.paint = {
		fill         = {0x20, 0x20, 0x26, 0xFF},
		stroke       = {0xFF, 0xFF, 0xFF, c.theme.dark ? 0x26 : 0x00},
		stroke_width = 1,
		radii        = 4,
	}
	style := c.theme.text[.Strong]
	style.size, style.weight = 10, 700
	ui.box_text(c, tile, "K", style, draw.WHITE, {align = .Center})
}

@(private = "file")
title_line :: proc(c: ^ui.Context, str: string, role: ui.Text_Role, color: draw.Color, height: f32) -> ^ui.Box {
	b := ui.box(c)
	b.width, b.height = ui.fill(), ui.dip(height)
	ui.box_text(c, b, str, c.theme.text[role], color, {trim = .Ellipsis})
	return b
}

@(private = "file")
caption_button :: proc(c: ^ui.Context, name, glyph: string, region: ui.Region) {
	colors := &c.theme.colors
	b := ui.box(c, ui.id(c, region == .Maximize ? "Maximize" : name), {.Clickable})
	s := ui.signal(c, b)
	hover, down, ink := colors.hover, colors.down, colors.text
	if region == .Close do hover, down, ink = colors.close_hover, colors.close_down, colors.on_close
	b.width, b.height = ui.dip(c.theme.metrics.caption_button), ui.fill()
	b.region = region
	b.paint.fill = ui.color_mix(ui.color_alpha(hover, s.hot_t), down, s.down_t)
	style := c.theme.text[.Icon_Small]
	style.size = 10
	ui.box_text(c, b, glyph, style, ui.color_mix(colors.icon, ink, s.hot_t), {align = .Center})
	ui.box_describe(b, .Button, name)
}

@(private = "file")
detail :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	m := &app.model
	opening := !model.cant_open(m) && (model.is_opening(m) || !m.library.has_library)
	if !opening do app.main.opening_since = 0
	switch {
	case opening:
		opening_state(app, c)
	case model.cant_open(m):
		cure := model.library_error(m) == server.MISSING_SERVER ? server.MISSING_SERVER : "Quit Kura and open it again."
		if empty_state(c, ui.ICON_WARNING, "Can't Open Library", cure, "Try Again") do model.command(m, .Retry, app.now)
	case len(m.library.images) == 0:
		if empty_state(c, ui.ICON_PICTURE, "No Images Yet", "Drop, paste or choose images to add them.", "Add Images…") do model.command(m, .Add_Images, app.now)
	case:
		detail_draw(app, c, frame)
	}
}

@(private = "file")
opening_state :: proc(app: ^App, c: ^ui.Context) {
	main := &app.main
	if main.opening_since == 0 do main.opening_since = app.now
	due := main.opening_since + OPENING_DELAY
	if app.now < due {
		ui.wake(c, due)
		return
	}
	if ui.row(c, {width = ui.fill(), height = ui.fill(), gap = 10, justify = .Center}, id = "opening") {
		state := ui.parent_box(c)
		state.opacity = ui.anim(c, state.id, 1, ui.ANIM_SLOW, from = f32(0))
		ui.box_describe(state, .Group, "Opening library…")
		ui.spinner(c)
		ui.label(c, "Opening library…", .Body, .Muted)
	}
}

empty_state :: proc(c: ^ui.Context, glyph, title: string, note := "", action := "") -> (acted: bool) {
	if ui.column(c, {width = ui.fill(), height = ui.fill(), align = .Center, justify = .Center, pad = {24, 0, 24, 24}}, id = title) {
		state := ui.parent_box(c)
		ui.box_describe(state, .Group, title, note)
		ui.icon(c, glyph, 36, .Faint)
		ui.spacer(c, ui.dip(14))
		ui.label(c, title, .Title, .Strong)
		if note != "" {
			ui.spacer(c, ui.dip(4))
			ui.label(c, note, .Body, .Muted, {align = .Center, wrap = .Word}, ui.fill(max = STATE_WIDTH))
		}
		if action == "" do return false
		ui.spacer(c, ui.dip(16))
		acted = ui.button(c, action, .Primary).clicked
	}
	return
}

library_title :: proc(m: ^model.Model) -> string {
	config := m.config.? or_else {library_folder = m.library.folder}
	folder := strings.trim_right(config.library_folder, "/\\")
	if cut := strings.last_index_any(folder, "/\\"); cut >= 0 do folder = folder[cut + 1:]
	return folder == "" ? "Library" : folder
}

library_counts :: proc(m: ^model.Model) -> string {
	total := len(m.library.images)
	if model.is_starting(m) do return "Starting…"
	if model.cant_open(m) do return "Not open"
	if !m.library.has_library do return "Starting…"
	if adding := model.pending_adds(m); adding > 0 do return fmt.tprintf("Adding %s…", model.grouped(adding))
	if progress, running := m.captions.progress.?; running do return fmt.tprintf("Scanning text %s of %s…", model.grouped(progress.done + 1), model.grouped(progress.total))
	if model.search_query(m) == "" do return image_count(total)
	return fmt.tprintf("%s of %s", model.grouped(len(m.library.visible)), model.grouped(total))
}

image_count :: proc(count: int, allocator := context.temp_allocator) -> string {
	if count == 1 do return "1 image"
	return strings.concatenate({model.grouped(count), " images"}, allocator)
}
