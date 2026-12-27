package app

import "base:runtime"
import "core:strings"
import "../model"
import "veil:input"
import "veil:text"
import "veil:ui"

DEVICE_BACK := ui.id_root("device back")

@(private = "file")
NAME := ui.id_root("device name")

@(private = "file")
FIELD_LABEL :: 72

@(private = "file")
FIELD_HEIGHT :: 44

device_page_row :: proc(app: ^App) -> (row: model.Device_Row, open: bool) {
	if app.device_sheets.page == "" do return
	found := model.device_row(&app.model, app.device_sheets.page) or_return
	return found^, true
}

device_page_open :: proc(app: ^App, c: ^ui.Context, fingerprint: string) {
	m, s := &app.model, &app.device_sheets
	row, found := model.device_row(m, fingerprint)
	if !found do return
	device_page_close(app)
	device_text_keep(&s.page, fingerprint)
	text.edit_init(&s.name, initial = model.device_title(m, row^), allocator = runtime.heap_allocator())
	ui.focus(c, DEVICE_BACK, c.focus_ring)
	m.revision += 1
}

device_page_close :: proc(app: ^App) {
	s := &app.device_sheets
	if s.page == "" do return
	device_text_keep(&s.page, "")
	text.edit_destroy(&s.name)
	s.name = {}
	app.model.revision += 1
}

device_page_leave :: proc(app: ^App, c: ^ui.Context) {
	ui.focus(c, device_row_id(app.device_sheets.page), c.focus_ring)
	device_page_close(app)
}

device_text_keep :: proc(kept: ^string, wanted: string) {
	next := wanted == "" ? "" : strings.clone(wanted, runtime.heap_allocator())
	delete(kept^, runtime.heap_allocator())
	kept^ = next
}

device_page :: proc(app: ^App, c: ^ui.Context, row: model.Device_Row) {
	m, s := &app.model, &app.device_sheets
	if ui.column(c, {width = ui.fill(), gap = DEVICE_GAP}, id = row.fingerprint) {
		page := ui.parent_box(c)
		page.opacity = ui.anim(c, page.id, 1, ui.ANIM_NORMAL, from = f32(0))
		ui.box_describe(page, .Group, "Device")

		icon := model.device_icon_chosen(m, row.fingerprint)
		entry, next, chosen := name_box(c, NAME, &s.name, icon, model.device_icon_for_name(row.name), row.name)
		if entry.changed || chosen {
			name := strings.trim_space(text.edit_text(&s.name))
			if name == row.name do name = ""
			model.devices_set_label(m, row.fingerprint, name, next)
			m.revision += 1
		}
		if address := model.device_address(row); address != "" {
			if field_box(c, "Address") {
				line := ui.parent_box(c)
				line.flags += {.Block}
				words := ui.label(c, address, tone = .Muted, options = {wrap = .Anywhere}, width = ui.fill())
				ui.box_describe(words, .Text, "Address", address)
				copy_on_hover(app, c, line.id, address)
			}
		}
		status_box(app, c, model.device_state(row))
		if ui.row(c, {width = ui.fill(), justify = .End, pad = {0, 4, 0, 0}}) {
			if ui.button(c, REMOVE_TITLE, .Secondary_Destructive, id = "remove").clicked do device_remove_ask(app, c, row.fingerprint)
			if entry.cancelled || ui.shortcut(c, {key = .Escape}) do device_page_leave(app, c)
		}
	}
}

@(private = "file")
status_box :: proc(app: ^App, c: ^ui.Context, state: model.Device_State) {
	if field_box(c, "Status") {
		if ui.column(c, {width = ui.fill(), gap = 2}) {
			words := device_status(app, state)
			tone := model.device_state_tone(state) == .Red ? ui.Tone.Danger : .Muted
			ui.box_describe(ui.label(c, words, tone = tone, options = {wrap = .Word}, width = ui.fill()), .Text, "Status", words)
			if advice := model.device_state_advice(state); advice != "" do ui.label(c, advice, .Caption, .Muted, {wrap = .Word}, ui.fill())
		}
		if !model.device_state_can_try_again(state) do return
		if ui.button(c, "Try Again", busy = app.model.devices.syncing).clicked do device_try_again(app)
	}
}

@(deferred_in = field_box_end, require_results)
field_box :: proc(c: ^ui.Context, title: string, field := ui.Id(0)) -> bool {
	style := ui.Stack_Style {
		width  = ui.fill(),
		height = ui.fit(min = FIELD_HEIGHT),
		gap    = 12,
		pad    = {SETTINGS_INSET, 8, 8, 8},
	}
	if field != 0 do style.flags = {.Clickable}
	line := settings_box_open(c, ui.id(c, title), style)
	if field != 0 {
		if ui.signal(c, line).clicked do ui.focus(c, field)
		lit := ui.anim(c, line.id, c.focus == field && c.frame.window_active ? 1 : 0)
		line.paint.stroke = ui.color_mix(line.paint.stroke, c.theme.colors.focus_ring, lit)
	}
	ui.label(c, title, width = ui.dip(FIELD_LABEL)).role = .None
	return true
}

@(private = "file")
field_box_end :: proc(c: ^ui.Context, _: string, _: ui.Id) {
	ui.pop(ui.parent_box(c))
}

name_box :: proc(
	c: ^ui.Context,
	field: ui.Id,
	edit: ^text.Edit,
	icon: Maybe(model.Device_Icon),
	automatic: model.Device_Icon,
	placeholder: string,
	disabled := false,
) -> (
	entry: ui.Field_Signal,
	next: Maybe(model.Device_Icon),
	chosen: bool,
) {
	if field_box(c, "Name", field) {
		entry = ui.text_field(c, edit, {name = "Name", placeholder = placeholder, look = .Bare, disabled = disabled}, id = field)
		next, chosen = icon_menu(c, ui.id_child(field, "icon"), icon, automatic, disabled)
	}
	return
}

@(private = "file")
icon_menu :: proc(
	c: ^ui.Context,
	id: ui.Id,
	icon: Maybe(model.Device_Icon),
	automatic: model.Device_Icon,
	disabled: bool,
) -> (
	next: Maybe(model.Device_Icon),
	chosen: bool,
) {
	next = icon
	shown, picked := icon.?
	if !picked do shown = automatic
	menu := ui.combo_menu(id)
	open := ui.overlay_is_open(c, menu)
	if ui.row(c, {flags = {.Clickable, .Focusable}, height = ui.dip(c.theme.metrics.control_height), gap = 6, pad = ui.pad_xy(8, 0)}, id = id) {
		button := ui.parent_box(c)
		button.disabled ||= disabled
		button.ring = .Inside
		s := ui.signal(c, button)
		colors := &c.theme.colors
		button.paint = {
			fill  = ui.color_mix(ui.color_alpha(colors.hover, open ? 1 : s.hot_t), colors.down, s.down_t),
			radii = c.theme.metrics.control_radius,
		}
		wanted := s.clicked
		for want in ([?]input.Key_Combo{{key = .Down}, {.Down, {.Alt}}, {key = .F4}}) do if ui.box_key(c, button, want, false) do wanted = true
		if wanted && !open do ui.menu_open(c, menu, ui.anchor_box(id, align = .End))
		ui.box_describe(button, .Combo, "Icon", picked ? model.DEVICE_ICON_TITLES[shown] : "Automatic", open ? {.Expanded} : {})
		ui.icon(c, DEVICE_GLYPHS[shown], 16)
		ui.icon(c, ui.ICON_CHEVRON_DOWN, 8, .Muted)
		ui.tooltip(c, s, open ? "" : "Icon")
	}
	if ui.menu(c, menu, "Icon") {
		if ui.menu_item(c, "Automatic", {checked = !picked}) do next, chosen = nil, true
		ui.menu_separator(c)
		for title, choice in model.DEVICE_ICON_TITLES {
			if ui.menu_item(c, title, {checked = picked && shown == choice, glyph = DEVICE_GLYPHS[choice]}) do next, chosen = choice, true
		}
	}
	return
}
