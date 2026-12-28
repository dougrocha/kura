package app

import "core:math"
import "../media"
import "../model"
import "veil:draw"
import "veil:input"
import "veil:text"
import "veil:ui"

@(private = "file")
WIDTH :: 720

@(private = "file")
SEARCH_BAR :: 60

@(private = "file")
SEARCH_PILL :: 40

@(private = "file")
FOOTER :: 36

@(private = "file")
EMPTY_ROOM :: 120

@(private = "file")
INSET :: 12

@(private = "file")
TOP_INSET :: 4

@(private = "file")
SPACING :: 10

@(private = "file")
NAME_GAP :: 10

@(private = "file")
NAME_HEIGHT :: 16

@(private = "file")
TILE_RADIUS :: 8

@(private = "file")
ACTIONS_WIDTH :: 232

@(private = "file")
ACTIONS_MARGIN :: 8

@(private = "file")
HANDLE :: ui.Flags{.Clickable, .Keep_Focus}

@(private = "file")
SEARCH := ui.id_root("quick pick search")

@(private = "file")
GRID := ui.id_root("quick pick images")

@(private = "file")
ACTIONS := ui.id_root("quick pick actions")

@(private = "file", rodata)
ACTION_GLYPHS := [model.Launcher_Action]string {
	.Paste        = "\uE77F",
	.Copy         = ui.ICON_COPY,
	.Show_In_Kura = "\uE8A7",
}

@(private = "file")
Tile :: struct {
	still:   media.Still,
	loop:    media.Playback,
	hover:   f32,
	down:    f32,
	current: bool,
}

quick_pick_size :: proc(count: int, scale: f32) -> [2]i32 {
	px :: proc(value, scale: f32) -> f32 {
		return math.round(value * scale)
	}
	width := px(WIDTH, scale)
	height := px(SEARCH_BAR, scale) + max(1, math.floor(scale)) + px(FOOTER, scale)
	rows := f32(model.launcher_visible_rows(count))
	if rows == 0 do return {i32(width), i32(height + px(EMPTY_ROOM, scale))}
	gap := px(SPACING, scale)
	side := math.floor((width - 2 * px(INSET, scale) - gap * (model.LAUNCHER_COLUMNS - 1)) / model.LAUNCHER_COLUMNS)
	row := side + px(NAME_GAP + NAME_HEIGHT, scale)
	return {i32(width), i32(height + px(TOP_INSET, scale) + rows * row + (rows - 1) * gap + px(INSET, scale))}
}

quick_pick_view :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	take_keys(app, c)
	if ui.column(c, {flags = {.Block, .Keep_Focus}, width = ui.fill(), height = ui.fill()}, id = ui.id_root("quick pick")) {
		panel := ui.parent_box(c)
		panel.paint.fill = c.theme.colors.popup
		ui.box_describe(panel, .Dialog, QUICK_PICK_TITLE)
		search_bar(app, c)
		items := quick_pick_items(app)
		if len(items) == 0 {
			nothing_found(app, c)
		} else {
			results(app, c, frame, items)
		}
		ui.separator(c, ui.fill())
		footer(app, c, len(items))
		actions(app, c)
		ui.focus(c, SEARCH)
		app.quick_pick.fresh = false
	}
}

@(private = "file")
take_keys :: proc(app: ^App, c: ^ui.Context) {
	if text.edit_composing(&app.quick_pick.edit) do return
	field := ui.Box {
		id = SEARCH,
	}
	keys := ui.inputs(c, &field)
	for queued in ui.input_next(&keys) {
		key, is_key := queued.event.(input.Key_Event)
		if !is_key || !key.down do continue
		command := model.launcher_command_from_key(key_combo_from(key.key, key.mods))
		#partial switch command {
		case .None:
			continue
		case .Up, .Down, .Left, .Right:
			if key.mods != {} do continue
		case:
			if key.repeat {
				queued.used = true
				continue
			}
		}
		if model.launcher_handle(&app.model, command, app.now) do queued.used = true
	}
}

@(private = "file")
handle :: proc(app: ^App, c: ^ui.Context, b: ^ui.Box) {
	if ui.signal(c, b).pressed do quick_pick_grab(app)
}

@(private = "file")
search_bar :: proc(app: ^App, c: ^ui.Context) {
	q := &app.quick_pick
	launcher := &app.model.launcher
	if !q.edit_ready {
		text.edit_init(&q.edit)
		q.edit_ready = true
	}
	if text.edit_text(&q.edit) != launcher.query do text.edit_set_text(&q.edit, launcher.query)
	if q.fresh do text.edit_op(&q.edit, nil, .Select_All)

	if ui.row(c, {flags = HANDLE, width = ui.fill(), height = ui.dip(SEARCH_BAR), pad = {INSET, INSET, INSET, SEARCH_BAR - SEARCH_PILL - INSET}}, id = "search bar") {
		bar := ui.parent_box(c)
		handle(app, c, bar)
		if ui.row(c, {width = ui.fill(), height = ui.fill(), pad = {14, 0, 10, 0}}) {
			pill := ui.parent_box(c)
			pill.paint = {
				fill         = c.theme.colors.field,
				stroke       = c.theme.colors.field_border,
				stroke_width = 1,
				radii        = SEARCH_PILL / 2,
			}
			style := ui.Field_Style {
				height = ui.fill(),
				text   = .Title,
				weight = 400,
				look   = .Bare,
			}
			if ui.search_field(c, &q.edit, "Search Images", style, id = SEARCH).changed do search_for(app, c, text.edit_text(&q.edit))
		}
	}
}

@(private = "file")
search_for :: proc(app: ^App, c: ^ui.Context, query: string) {
	model.launcher_set_query(&app.model, query, app.now)
	ui.scroll_to(c, GRID, {}, false)
}

@(private = "file")
nothing_found :: proc(app: ^App, c: ^ui.Context) {
	if ui.column(c, {width = ui.fill(), height = ui.fill(), align = .Center, justify = .Center, gap = 12}) {
		m := &app.model
		searching := m.launcher.query != ""
		headline := searching ? "No Matches" : "No Images Yet"
		switch {
		case len(m.library.images) > 0:
		case model.cant_open(m):
			headline = "Can't Open Library"
		case model.is_opening(m) || !m.library.has_library:
			headline = "Opening library…"
		}
		title := ui.label(c, headline, .Title, .Muted)
		title.text.params.style.weight = 400
		if searching && ui.button(c, "Clear Search").clicked do search_for(app, c, "")
	}
}

@(private = "file")
results :: proc(app: ^App, c: ^ui.Context, frame: View_In, items: []model.Image_Key) {
	q := &app.quick_pick
	current := min(app.model.launcher.highlighted, len(items) - 1)
	if q.fresh && !q.remembered do ui.scroll_to(c, GRID, {}, false)

	if ui.column(c, {width = ui.fill(), height = ui.fill()}) {
		grid := ui.grid_begin(
			c,
			GRID,
			"Images",
			{count = len(items), selected = current, key = item_key, data = &q.items},
			{
				width = ui.fill(),
				height = ui.fill(),
				pad = {INSET, TOP_INSET, INSET, INSET},
				gap = SPACING,
				columns = model.LAUNCHER_COLUMNS,
				cell_aspect = 1,
				cell_height = NAME_GAP + NAME_HEIGHT,
				look = .None,
				keys_from = SEARCH,
			},
		)
		chosen := -1
		for i in grid.first ..= grid.last do if tile(app, c, &grid, i, items[i], frame) do chosen = i
		result := ui.grid_end(&grid)

		scrolled := ui.scroll_offset(c, GRID).y
		edge(c, 0, ui.hairline(c), c.theme.colors.divider, clamp(scrolled / ui.px(c, INSET), 0, 1))
		if scrolled < ui.scroll_state(c, GRID).limit.y - 1 {
			fade := edge(c, 1, ui.dip(INSET), ui.color_alpha(c.theme.colors.popup, 0), 1)
			fade.paint.fill2 = c.theme.colors.popup
		}

		if at, moved := result.select.?; moved do model.launcher_highlight(&app.model, at, app.now)
		if chosen < 0 do return
		model.launcher_highlight(&app.model, chosen, app.now)
		model.launcher_handle(&app.model, .Primary, app.now)
	}
}

@(private = "file")
item_key :: proc(data: rawptr, index: int) -> u64 {
	return u64((^[dynamic]model.Image_Key)(data)[index])
}

edge :: proc(c: ^ui.Context, side: f32, height: ui.Size, color: draw.Color, opacity: f32) -> ^ui.Box {
	line := ui.box(c, 0, {.Floating})
	line.place = {
		at    = {0, side},
		pivot = {0, side},
	}
	line.width, line.height = ui.fill(), height
	line.paint.fill = color
	line.opacity = opacity
	return line
}

@(private = "file")
tile :: proc(app: ^App, c: ^ui.Context, grid: ^ui.List, index: int, key: model.Image_Key, frame: View_In) -> (clicked: bool) {
	image := model.image_for(&app.model, key) or_return
	colors := &c.theme.colors
	if ui.grid_cell(grid, index) {
		item := grid.item
		side := grid.cell.x

		face := ui.frame_new(c, Tile)
		face.still = media.still(&app.media, image, media.thumb_variant(side))
		face.hover, face.down = item.hot_t, item.down_t
		face.current = item.selected
		if image.animatable && frame.active && !app.platform.look.reduce_motion {
			loop := media.Loop {
				side   = int(side),
				budget = media.CELL_BUDGET,
				cover  = true,
			}
			face.loop = media.playback(&app.media, image, loop, app.quick_pick.opened_at)
		}
		_, animated := media.loop_duration(&app.media, key)
		animated ||= image.mime == "image/gif"
		ui.box_describe(item.box, .Grid_Cell, image.name, animated ? "GIF" : "", {.Selected} if item.selected else {})

		{
			picture := ui.box(c)
			picture.width, picture.height = ui.fill(), ui.dip(ui.to_dip(c, side))
			picture.draw_data = face
			picture.draw = tile_draw
			if face.still.state == .Missing || face.still.state == .Failed {
				style := c.theme.text[.Icon]
				style.size, style.line_height = 24, 24
				ui.box_text(c, picture, ui.ICON_PICTURE, style, colors.text_faint, {align = .Center})
			}
			if ui.within(c, picture) {
				if animated do gif_badge(c, TILE_BADGE)
			}
		}
		name := ui.box(c)
		name.width, name.height = ui.fill(), ui.dip(NAME_HEIGHT)
		name.flags += {.Floating}
		name.place = {
			at    = {0, 1},
			pivot = {0, 1},
		}
		style := c.theme.text[.Caption]
		style.weight = 500
		ink := item.selected ? colors.accent_text : ui.color_mix(colors.text_muted, colors.text, item.hot_t)
		ui.box_text(c, name, image.name, style, ink, {align = .Center, trim = .Ellipsis})
		clicked = item.clicked
	}
	return
}

@(private = "file")
tile_draw :: proc(c: ^ui.Context, b: ^ui.Box, l: ^draw.List) {
	face := (^Tile)(b.draw_data)
	colors := &c.theme.colors
	r := b.rect
	radius := ui.px(c, TILE_RADIUS)
	if face.still.opacity < 1 do draw.rect(l, r, ui.color_alpha(colors.text, 0.07), radius)
	if face.still.state == .Ready && face.loop.state != .Ready {
		draw.push_opacity(l, face.still.opacity)
		draw.image(l, r, face.still.texture, media.cover_uv(face.still.size, {r.w, r.h}), radius)
		draw.pop_opacity(l)
	}
	if face.loop.state == .Ready {
		place, uv := ui.image_place(r, face.loop.size, face.loop.uv, .Cover)
		draw.image(l, place, face.loop.texture, uv, radius)
	}
	edge := draw.Rect_Style {
		fill         = ui.color_mix(ui.color_alpha(draw.WHITE, 0.1 * face.hover), {0, 0, 0, 0x33}, face.down),
		stroke       = ui.color_alpha(colors.text, 0.12),
		stroke_width = ui.stroke_px(c, 1),
		radii        = radius,
	}
	draw.box(l, r, edge)
	if !face.current do return
	width, gap := ui.stroke_px(c, 2), ui.px(c, 2)
	ring := draw.Rect_Style {
		stroke       = colors.accent,
		stroke_width = width,
		radii        = radius + gap + width,
	}
	draw.box(l, draw.rect_inset(r, -(gap + width)), ring)
}

@(private = "file")
footer :: proc(app: ^App, c: ^ui.Context, count: int) {
	launcher := &app.model.launcher
	if ui.row(c, {flags = HANDLE, width = ui.fill(), height = ui.dip(FOOTER), gap = 16, pad = ui.pad_xy(16, 0)}, id = "footer") {
		line := ui.parent_box(c)
		handle(app, c, line)
		said := launcher.message
		if said == "" && launcher.query != "" && count > 0 do said = image_count(count)
		ui.label(c, said, .Caption, launcher.message != "" ? .Danger : .Muted, {trim = .Ellipsis}, ui.fill())
		if count > 0 {
			hint(c, model.launcher_action_title(.Paste), model.launcher_action_shortcut(.Paste))
			hint(c, "Actions", model.LAUNCHER_ACTIONS_KEY)
		}
		hint(c, "Close", {vk = model.VK_ESCAPE})
	}
}

@(private = "file")
hint :: proc(c: ^ui.Context, title: string, combo: model.Key_Combo) {
	if ui.row(c, {gap = 6}) {
		ui.label(c, title, .Caption, .Muted)
		ui.keycap(c, key_combo_shown(combo))
	}
}

@(private = "file")
actions :: proc(app: ^App, c: ^ui.Context) {
	launcher := &app.model.launcher
	if ui.overlay_dismissed(c, ACTIONS) != .None && launcher.actions_open do model.launcher_handle(&app.model, .Toggle_Actions, app.now)
	if !launcher.actions_open {
		ui.overlay_close(c, ACTIONS)
		return
	}
	ui.overlay_open(c, ACTIONS)

	style := ui.Overlay_Style {
		dismiss = {.Outside, .Blur},
		keys    = .Pass,
	}
	style.width = ui.dip(ACTIONS_WIDTH)
	style.pad = ui.pad_all(c.theme.metrics.popup_pad)
	style.paint = ui.popup_paint(c)
	style.anchor = ui.anchor_window({1, 1}, {0, -FOOTER}, ACTIONS_MARGIN)
	style.enter, style.exit, style.enter_scale = ui.ANIM_ENTER, ui.ANIM_EXIT, 0.98
	menu := ui.overlay_begin(c, ACTIONS, style)
	if menu == nil do return
	defer ui.overlay_end(c)
	menu.flags += {.Keep_Focus}
	ui.box_describe(menu, .Menu, "Actions")
	for action in model.Launcher_Action do if action_row(app, c, action) {
		model.launcher_run(&app.model, action, app.now)
		return
	}
}

@(private = "file")
action_row :: proc(app: ^App, c: ^ui.Context, action: model.Launcher_Action) -> (clicked: bool) {
	colors := &c.theme.colors
	metrics := &c.theme.metrics
	title := model.launcher_action_title(action)
	if ui.row(c, {flags = {.Clickable, .Keep_Focus}, width = ui.fill(), height = ui.dip(metrics.row_height), gap = 10, pad = ui.pad_xy(10, 0)}, id = title) {
		row := ui.parent_box(c)
		s := ui.signal(c, row)
		if s.hovered && c.mouse_moved do model.launcher_highlight_action(&app.model, action)
		lit := app.model.launcher.action_highlighted == action
		ink, soft := colors.text, colors.text_muted
		if lit {
			ink, soft = colors.on_accent, ui.color_alpha(colors.on_accent, 0.75)
			row.paint.fill = ui.color_mix(colors.accent, colors.accent_down, s.down_t)
		}
		row.paint.radii = metrics.row_radius
		keys := input.key_label(key_combo_shown(action == .Copy ? model.LAUNCHER_SECONDARY_KEY : model.launcher_action_shortcut(action)), c.allocator)
		ui.box_describe(row, .Menu_Item, title, keys, {.Selected} if lit else {})

		glyph := ui.box(c)
		glyph.width = ui.dip(16)
		ui.box_text(c, glyph, ACTION_GLYPHS[action], c.theme.text[.Icon_Small], ink, {align = .Center})
		name := ui.box(c)
		name.width = ui.fill()
		ui.box_text(c, name, title, c.theme.text[.Body], ink)
		shortcut := ui.box(c)
		ui.box_text(c, shortcut, keys, c.theme.text[.Caption], soft)
		clicked = s.clicked
	}
	return
}
