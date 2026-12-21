package app

import "core:fmt"
import "../model"
import "veil:draw"
import "veil:input"
import "veil:ui"

SETTINGS := ui.id_root("settings")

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
SECTION_HEIGHT :: 40

@(private = "file")
TILE_SIDE :: 22

Settings_Section :: struct {
	title: string,
	glyph: string,
	tile:  draw.Color,
	view:  View,
}

@(rodata)
SETTINGS_SECTIONS := [model.Settings_Pane]Settings_Section {
	.General   = {"General", ui.ICON_SETTINGS, {0x71, 0x77, 0x7D, 0xFF}, general_pane},
	.Devices   = {"Devices", ui.ICON_DEVICE, {0x2F, 0x9E, 0x5B, 0xFF}, devices_pane},
	.Shortcuts = {"Shortcuts", ui.ICON_KEYBOARD, {0x2B, 0x7D, 0xE0, 0xFF}, keys_pane},
}

settings_card :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	m := &app.model
	if ui.overlay_dismissed(c, SETTINGS) != .None do model.settings_close(m)
	if m.popups.settings_open != m.devices.watching do model.devices_watch(m, m.popups.settings_open)
	if !m.popups.settings_open {
		ui.overlay_close(c, SETTINGS)
		return
	}
	ui.overlay_open(c, SETTINGS)
	for event in frame.events {
		if focus, is_focus := event.(input.Focus_Event); is_focus && focus.focused do model.settings_refresh_config(m)
	}

	style := ui.Overlay_Style {
		dismiss  = {.Escape, .Outside},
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
	settings_sidebar(m, c)
	line := ui.box(c)
	line.width, line.height = ui.hairline(c), ui.fill()
	line.paint.fill = c.theme.colors.divider
	settings_pane(app, c, frame, pane)
}

@(private = "file")
settings_sidebar :: proc(m: ^model.Model, c: ^ui.Context) {
	round := c.theme.metrics.popup_radius - 1
	side := ui.column(c, ui.id(c, "sidebar"), {width = ui.dip(SETTINGS_SIDEBAR), height = ui.fill(), pad = {8, 0, 8, 8}})
	side.paint = {
		fill  = c.theme.colors.window,
		radii = {round, 0, 0, round},
	}
	{
		ui.row(c, 0, {width = ui.fill(), height = ui.dip(SETTINGS_HEADER), pad = ui.pad_xy(10, 0)})
		ui.label(c, "Settings", .Title, .Strong)
	}
	items := ui.Items {
		count    = len(model.Settings_Pane),
		selected = int(m.popups.pane),
	}
	list := ui.list_begin(c, SECTIONS, "Sections", items, {width = ui.fill(), height = ui.fill(), gap = 2, row_height = SECTION_HEIGHT})
	for i in list.first ..= list.last do section_row(m, c, &list, model.Settings_Pane(i))
	result := ui.list_end(&list)
	if chosen, ok := result.select.?; ok {
		m.popups.pane = model.Settings_Pane(chosen)
		m.revision += 1
	}
}

@(private = "file")
section_row :: proc(m: ^model.Model, c: ^ui.Context, list: ^ui.List, pane: model.Settings_Pane) {
	section := SETTINGS_SECTIONS[pane]
	note := section_note(m, pane)
	item := ui.list_row(list, int(pane))
	ui.box_describe(item.box, .List_Row, section.title, note, item.selected ? {.Selected} : {})
	item.box.pad = ui.pad_xy(8, 0)
	item.box.gap = 10
	tile := ui.box(c)
	tile.width, tile.height = ui.dip(TILE_SIDE), ui.dip(TILE_SIDE)
	tile.paint = {
		fill  = section.tile,
		radii = 6,
	}
	ui.box_text(c, tile, section.glyph, c.theme.text[.Icon_Small], draw.WHITE, {align = .Center})
	{
		ui.column(c, 0, {width = ui.fill()})
		plain(c, section.title, .Body, item.ink)
		if note != "" do plain(c, note, .Caption, item.soft)
	}
	if pane != .Devices do return
	if waiting := devices_needing_you(m); waiting > 0 do ui.badge(c, fmt.tprintf("%d", waiting), .Accent)
}

@(private = "file")
section_note :: proc(m: ^model.Model, pane: model.Settings_Pane) -> string {
	switch pane {
	case .General:
		return server_problem(m)
	case .Devices:
		return ""
	case .Shortcuts:
		return model.key_taken(m, .Quick_Pick) ? "In use" : ""
	}
	return ""
}

@(private = "file")
settings_pane :: proc(app: ^App, c: ^ui.Context, frame: View_In, pane: model.Settings_Pane) {
	ui.column(c, ui.id(c, "pane"), {width = ui.fill(), height = ui.fill()})
	{
		ui.row(c, 0, {width = ui.fill(), height = ui.dip(SETTINGS_HEADER), gap = 12, pad = {20, 0, 10, 0}})
		ui.label(c, SETTINGS_SECTIONS[pane].title, .Title, .Strong)
		{
			ui.row(c, 0, {width = ui.fill(), justify = .Center})
			notice_strip(app, c, SECTIONS, ui.fit())
		}
		if ui.icon_button(c, ui.id(c, "close"), ui.ICON_CLOSE, "Close", combo = input.Key_Combo{key = .Escape}, glyph_size = 14).clicked do model.settings_close(&app.model)
	}
	scroll := ui.id(c, "scroll", int(pane))
	line := ui.box(c)
	line.width, line.height = ui.fill(), ui.hairline(c)
	line.paint.fill = ui.color_alpha(c.theme.colors.divider, clamp(ui.scroll_offset(c, scroll).y / ui.px(c, 8), 0, 1))
	ui.scroll_area(c, scroll, {width = ui.fill(), height = ui.fill(), pad = {20, 2, 20, 20}, gap = 20})
	SETTINGS_SECTIONS[pane].view(app, c, frame)
}

devices_needing_you :: proc(m: ^model.Model) -> (count: int) {
	for row in m.devices.rows do if model.device_state_can_try_again(model.device_state(row)) do count += 1
	return
}

server_problem :: proc(m: ^model.Model) -> string {
	if model.library_error(m) != "" do return "Stopped"
	return model.is_starting(m) ? "Starting" : ""
}

@(private = "file")
Settings_Group :: struct {
	column, rows: ^ui.Box,
}

@(deferred_out = settings_group_end)
settings_group :: proc(c: ^ui.Context, title: string, heading := true) -> Settings_Group {
	group: Settings_Group
	group.column = ui.stack_box(c, ui.id(c, title), .Column, {width = ui.fill(), gap = 8})
	ui.box_describe(group.column, .Group, title)
	ui.push(c, group.column)
	if heading {
		ui.row(c, 0, {pad = ui.pad_xy(2, 0)})
		ui.label(c, title, .Strong, .Strong)
	}
	group.rows = ui.stack_box(c, ui.id(c, "rows"), .Column, {width = ui.fill()})
	group.rows.paint = {
		fill         = settings_group_fill(c),
		stroke       = c.theme.colors.divider,
		stroke_width = 1,
		radii        = c.theme.metrics.pane_radius,
	}
	ui.push(c, group.rows)
	return group
}

settings_group_fill :: proc(c: ^ui.Context) -> draw.Color {
	return ui.color_alpha(c.theme.colors.text, c.theme.dark ? 0.035 : 0.02)
}

settings_group_end :: proc(group: Settings_Group) {
	ui.pop(group.rows)
	ui.pop(group.column)
}

settings_rule :: proc(c: ^ui.Context) {
	if ui.parent_box(c).first != nil do ui.separator(c)
}

settings_toggle :: proc(c: ^ui.Context, title, detail: string, on: bool, disabled := false) -> (next: bool, changed: bool) {
	settings_rule(c)
	ui.settings_row(c, ui.id(c, title), title, detail, disabled = disabled)
	next = on
	changed = ui.toggle(c, ui.id(c, "toggle"), &next)
	return
}

problem_icon :: proc(c: ^ui.Context, tone: ui.Tone) {
	ui.row(c, 0, {height = ui.dip(c.theme.text[.Strong].line_height)})
	ui.icon(c, ui.ICON_WARNING, 14, tone)
}

settings_problem :: proc(c: ^ui.Context, title, detail: string, icon_column: f32 = 0) {
	settings_rule(c)
	note := ui.row(c, ui.id(c, title), {width = ui.fill(), gap = icon_column > 0 ? 12 : 10, pad = ui.pad_xy(12, 10), align = .Start})
	ui.box_describe(note, .Notice, title, detail)
	{
		ui.row(c, 0, {width = ui.fit(min = icon_column), justify = .Center})
		problem_icon(c, .Warning)
	}
	ui.column(c, 0, {width = ui.fill(), gap = 2})
	ui.label(c, title, .Strong, .Text)
	ui.label(c, detail, .Caption, .Muted, {wrap = .Word}, ui.fill())
}

@(private = "file")
plain :: proc(c: ^ui.Context, str: string, role: ui.Text_Role, color: draw.Color) {
	b := ui.box(c)
	ui.box_text(c, b, str, c.theme.text[role], color, {trim = .Ellipsis})
}
