package app

import "../model"
import "veil:draw"
import "veil:input"
import "veil:ui"

SETTINGS := ui.id_root("settings")

GLYPH_BACK :: "\uE72B"

@(private = "file")
SECTIONS := ui.id_child(SETTINGS, "sections")

@(private = "file")
SETTINGS_WIDTH :: 780

@(private = "file")
SETTINGS_HEIGHT :: 600

@(private = "file")
SETTINGS_MARGIN :: 24

@(private = "file")
SETTINGS_SIDEBAR :: 196

@(private = "file")
SETTINGS_HEADER :: 48

@(private = "file")
SECTION_HEIGHT :: 32

@(private = "file")
ROUND_BUTTON :: 30

SETTINGS_INSET :: 12

SETTINGS_RADIUS :: 8

Settings_Section :: struct {
	title: string,
	view:  View,
}

@(rodata)
SETTINGS_SECTIONS := [model.Settings_Pane]Settings_Section {
	.General   = {"General", general_pane},
	.Devices   = {"Devices", devices_pane},
	.Shortcuts = {"Shortcuts", keys_pane},
}

settings_card :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	m := &app.model
	if ui.overlay_dismissed(c, SETTINGS) != .None do model.settings_close(m)
	if m.popups.settings_open != m.devices.watching do model.devices_watch(m, m.popups.settings_open)
	_, paged := device_page_row(app)
	if !m.popups.settings_open || m.popups.pane != .Devices || !paged do device_page_close(app)
	paged &&= m.popups.settings_open && m.popups.pane == .Devices
	if !m.popups.settings_open {
		ui.overlay_close(c, SETTINGS)
		return
	}
	ui.overlay_open(c, SETTINGS)
	for event in frame.events {
		if focus, is_focus := event.(input.Focus_Event); is_focus && focus.focused do model.settings_refresh_config(m)
	}

	style := ui.Overlay_Style {
		dismiss  = paged ? {.Outside} : {.Escape, .Outside},
		scrim    = c.theme.colors.scrim,
		focus_id = SECTIONS,
	}
	style.axis = .Row
	style.width, style.height = ui.fill(max = SETTINGS_WIDTH), ui.fill(max = SETTINGS_HEIGHT)
	style.pad = ui.pad_all(1)
	style.paint = ui.popup_paint(c)
	style.anchor = ui.anchor_window(margin = SETTINGS_MARGIN)
	style.enter, style.exit, style.enter_scale = ui.ANIM_ENTER, ui.ANIM_EXIT, 0.98
	card := ui.overlay_begin(c, SETTINGS, style)
	if card == nil do return
	defer ui.overlay_end(c)
	ui.box_describe(card, .Dialog, "Settings")
	pane := m.popups.pane
	settings_sidebar(app, c)
	line := ui.box(c)
	line.width, line.height = ui.hairline(c), ui.fill()
	line.paint.fill = c.theme.colors.divider
	settings_pane(app, c, frame, pane)
}

@(private = "file")
settings_sidebar :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	round := c.theme.metrics.popup_radius - 1
	if ui.column(c, {width = ui.dip(SETTINGS_SIDEBAR), height = ui.fill(), pad = {8, 0, 8, 8}}, id = "sidebar") {
		side := ui.parent_box(c)
		side.paint = {
			fill  = c.theme.colors.window,
			radii = {round, 0, 0, round},
		}
		if ui.row(c, {width = ui.fill(), height = ui.dip(SETTINGS_HEADER), pad = ui.pad_xy(10, 0)}) {
			ui.label(c, "Settings", .Title, .Strong)
		}
		items := ui.Items {
			count    = len(model.Settings_Pane),
			selected = int(m.popups.pane),
		}
		list := ui.list_begin(c, SECTIONS, "Sections", items, {width = ui.fill(), height = ui.fill(), gap = 2, row_height = SECTION_HEIGHT})
		for i in list.first ..= list.last do section_row(app, c, &list, model.Settings_Pane(i))
		result := ui.list_end(&list)
		if chosen, ok := result.select.?; ok {
			m.popups.pane = model.Settings_Pane(chosen)
			m.revision += 1
		}
	}
}

@(private = "file")
section_row :: proc(app: ^App, c: ^ui.Context, list: ^ui.List, pane: model.Settings_Pane) {
	section := SETTINGS_SECTIONS[pane]
	note := section_note(&app.model, pane)
	if ui.list_row(list, int(pane)) {
		item := list.item
		ui.box_describe(item.box, .List_Row, section.title, note, item.selected ? {.Selected} : {})
		item.box.pad = ui.pad_xy(10, 0)
		item.box.gap = 10
		plain(c, section.title, .Body, item.ink, ui.fill())
		if note != "" do plain(c, note, .Caption, item.soft)
		if item.clicked && item.selected do device_page_close(app)
	}
}

@(private = "file")
section_note :: proc(m: ^model.Model, pane: model.Settings_Pane) -> string {
	switch pane {
	case .General:
		return server_problem(m)
	case .Devices:
		return devices_failing(m) ? "Sync failed" : ""
	case .Shortcuts:
		return model.key_taken(m, .Quick_Pick) ? "In use" : ""
	}
	return ""
}

@(private = "file")
settings_pane :: proc(app: ^App, c: ^ui.Context, frame: View_In, pane: model.Settings_Pane) {
	if ui.column(c, {width = ui.fill(), height = ui.fill()}, id = "pane") {
		{
			row, paged := device_page_row(app)
			if ui.row(c, {width = ui.fill(), height = ui.dip(SETTINGS_HEADER), gap = 8, pad = {paged ? 14 : 20, 0, 10, 0}}) {
				if paged && ui.icon_button(c, GLYPH_BACK, "Back", combo = input.Key_Combo{key = .Escape}, glyph_size = 14, id = DEVICE_BACK).clicked do device_page_leave(app, c)
				title := paged ? model.device_title(&app.model, row) : SETTINGS_SECTIONS[pane].title
				ui.label(c, title, .Title, .Strong, {trim = .Ellipsis})
				if ui.row(c, {width = ui.fill(), justify = .Center}) {
					notice_strip(app, c, SECTIONS, ui.fit())
				}
				if pane == .Devices && !paged && devices_can_pair(&app.model) && pair_button(c) do model.command(&app.model, .Pair_Device, app.now)
				combo: Maybe(input.Key_Combo)
				if !paged do combo = input.Key_Combo{key = .Escape}
				if ui.icon_button(c, ui.ICON_CLOSE, "Close", combo = combo, glyph_size = 14).clicked do model.settings_close(&app.model)
			}
		}
		scroll := ui.id(c, "scroll", int(pane))
		line := ui.box(c)
		line.width, line.height = ui.fill(), ui.hairline(c)
		line.paint.fill = ui.color_alpha(c.theme.colors.divider, clamp(ui.scroll_offset(c, scroll).y / ui.px(c, 8), 0, 1))
		if ui.scroll_area(c, scroll, {width = ui.fill(), height = ui.fill(), pad = {20, 2, 20, 20}, gap = 20}) {
			SETTINGS_SECTIONS[pane].view(app, c, frame)
		}
	}
}

devices_failing :: proc(m: ^model.Model) -> bool {
	for row in m.devices.rows do if model.device_state_can_try_again(model.device_state(row)) do return true
	return false
}

@(private = "file")
pair_button :: proc(c: ^ui.Context) -> bool {
	s := ui.icon_button(c, GLYPH_QR, "Pair a Device", size = ROUND_BUTTON, glyph_size = 14)
	colors := &c.theme.colors
	s.box.paint = {
		fill         = ui.color_mix(ui.color_mix(colors.control, colors.control_hover, s.hot_t), colors.control_down, s.down_t),
		stroke       = colors.control_border,
		stroke_width = 1,
		radii        = ROUND_BUTTON / 2,
	}
	return s.clicked
}

server_problem :: proc(m: ^model.Model) -> string {
	if model.library_error(m) != "" do return "Stopped"
	return model.is_starting(m) ? "Starting" : ""
}

@(deferred_in = settings_group_end, require_results)
settings_group :: proc(c: ^ui.Context, title: string, heading := true) -> bool {
	column := ui.stack_box(c, ui.id(c, title), .Column, {width = ui.fill(), gap = 8})
	ui.box_describe(column, .Group, title)
	ui.push(c, column)
	if heading {
		if ui.row(c, {pad = ui.pad_xy(2, 0)}) {
			ui.label(c, title, .Strong, .Strong)
		}
	}
	rows := ui.stack_box(c, ui.id(c, "rows"), .Column, {width = ui.fill()})
	rows.paint = settings_box_paint(c)
	ui.push(c, rows)
	return true
}

settings_box_open :: proc(c: ^ui.Context, id: ui.Id, style: ui.Stack_Style) -> ^ui.Box {
	line := ui.stack_box(c, id, .Row, style)
	line.paint = settings_box_paint(c)
	ui.push(c, line)
	return line
}

@(deferred_in = settings_box_end, require_results)
settings_box :: proc(c: ^ui.Context, id: ui.Id, style: ui.Stack_Style) -> bool {
	settings_box_open(c, id, style)
	return true
}

@(private = "file")
settings_box_end :: proc(c: ^ui.Context, _: ui.Id, _: ui.Stack_Style) {
	ui.pop(ui.parent_box(c))
}

@(private = "file")
settings_box_paint :: proc(c: ^ui.Context) -> ui.Paint {
	return {
		fill         = settings_group_fill(c),
		stroke       = c.theme.colors.divider,
		stroke_width = 1,
		radii        = SETTINGS_RADIUS,
	}
}

settings_group_fill :: proc(c: ^ui.Context) -> draw.Color {
	return ui.color_alpha(c.theme.colors.text, c.theme.dark ? 0.035 : 0.02)
}

settings_group_end :: proc(c: ^ui.Context, _: string, _: bool) {
	ui.pop(ui.parent_box(c))
	ui.pop(ui.parent_box(c))
}

settings_rule :: proc(c: ^ui.Context) {
	if ui.parent_box(c).first != nil do ui.separator(c)
}

settings_toggle :: proc(c: ^ui.Context, title: string, on: bool, disabled := false) -> (next: bool, changed: bool) {
	settings_rule(c)
	if ui.settings_row(c, title, disabled = disabled) {
		next = on
		changed = ui.toggle(c, &next, id = "toggle")
	}
	return
}

problem_icon :: proc(c: ^ui.Context, tone: ui.Tone) {
	if ui.row(c, {height = ui.dip(c.theme.text[.Strong].line_height)}) {
		ui.icon(c, ui.ICON_WARNING, 14, tone)
	}
}

settings_problem :: proc(c: ^ui.Context, title, detail: string) {
	settings_rule(c)
	if ui.row(c, {width = ui.fill(), gap = 10, pad = ui.pad_xy(SETTINGS_INSET, 10), align = .Start}, id = title) {
		note := ui.parent_box(c)
		ui.box_describe(note, .Notice, title, detail)
		problem_icon(c, .Warning)
		if ui.column(c, {width = ui.fill(), gap = 2}) {
			ui.label(c, title, .Strong, .Text)
			ui.label(c, detail, .Caption, .Muted, {wrap = .Word}, ui.fill())
		}
	}
}

@(private = "file")
plain :: proc(c: ^ui.Context, str: string, role: ui.Text_Role, color: draw.Color, width := ui.Size{}) {
	b := ui.box(c)
	b.width = width
	ui.box_text(c, b, str, c.theme.text[role], color, {trim = .Ellipsis})
}
