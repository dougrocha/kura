package app

import "base:runtime"
import "core:fmt"
import "core:strings"
import win "core:sys/windows"
import "../model"
import "../qr"
import "veil:draw"
import "veil:text"
import "veil:ui"

GLYPH_QR :: "\uED14"

GLYPH_DEVICES :: "\uEA6C"

TAILSCALE_ADMIN :: "https://login.tailscale.com/admin/machines"

REMOVE_STOPS :: "It stops syncing until you pair again."

REMOVE_STOPS_TAILSCALE :: "It stops syncing until you pair again. It can still sync over Tailscale until you remove it there too."

DEVICE_ICON_SIDE :: 28

COPY_SMALL :: 18

PHONE_NOTE :: "Syncs while Kura is open on it."

@(rodata)
DEVICE_GLYPHS := [model.Device_Icon]string {
	.Laptop   = "\uE7F8",
	.Desktop  = "\uE7F4",
	.Mac_Mini = "\uEDA2",
	.Server   = "\uE968",
	.Pc       = "\uE977",
	.Phone    = "\uE8EA",
	.Tablet   = "\uE70A",
}

@(private = "file")
DETAILS := ui.id_root("device details")

@(private = "file")
REMOVE := ui.id_root("remove device")

@(private = "file")
FIELD_LABEL :: 104

Device_Sheets :: struct {
	device:       string,
	details_open: bool,
	name:         text.Edit,
	icon:         Maybe(model.Device_Icon),
	address_open: bool,
	address:      text.Edit,
	code:         qr.Code,
	code_link:    string,
	prompt:       u64,
	copied:       ui.Id,
	copied_at:    f64,
}

devices_pane :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	ui.column(c, ui.id(c, "devices"), {width = ui.fill(), gap = 20})
	ready, running := app.model.library.connection.(model.Ready)
	if !running {
		if model.library_error(&app.model) != "" do devices_absent(c, "Sync Isn't Available", "Kura's server isn't running.")
		else do devices_starting(c)
		return
	}
	switch sync in ready.sync {
	case model.Sync_Control:
		this_device(app, c)
		other_devices(app, c)
		tailscale_group(app, c)
	case model.Sync_Off:
		devices_absent(c, "Sync Is Off", sync.why)
	}
}

device_details_open :: proc(app: ^App, fingerprint: string) {
	if model.sheet_shown(&app.model, .Device_Details) do return
	context.allocator = runtime.heap_allocator()
	s := &app.device_sheets
	delete(s.device)
	s.device = strings.clone(fingerprint)
	model.sheet_push(&app.model, {kind = .Device_Details, fingerprint = s.device})
}

device_details_close :: proc(app: ^App) {
	s := &app.device_sheets
	text.edit_destroy(&s.name)
	s.details_open = false
	model.sheet_drop(&app.model, .Device_Details)
}

device_line_style :: proc() -> ui.Stack_Style {
	return {width = ui.fill(), height = ui.fit(min = 52), gap = 12, pad = ui.pad_xy(12, 8)}
}

device_line_words :: proc(c: ^ui.Context, title, detail: string, tone := ui.Tone.Muted) {
	ui.column(c, 0, {width = ui.fill(), gap = 2})
	ui.label(c, title, .Body, .Text, {wrap = .Word}, ui.fill()).role = .None
	if detail != "" do ui.label(c, detail, .Caption, tone, {wrap = .Word}, ui.fill()).role = .None
}

device_line_icon :: proc(c: ^ui.Context, glyph: string, tone := ui.Tone.Text, failed := false, behind := draw.Color{}) {
	ui.row(c, 0, {width = ui.dip(DEVICE_ICON_SIDE), justify = .Center})
	ui.within(c, ui.icon(c, glyph, 20, tone))
	if !failed do return
	dot := ui.badge_dot(c, .Danger, ui.color_over(ui.color_over(c.theme.colors.popup, settings_group_fill(c)), behind))
	dot.flags += {.Floating}
	dot.place = {
		at    = {1, 1},
		pivot = {0.5, 0.5},
	}
}

device_status :: proc(app: ^App, state: model.Device_State) -> string {
	return model.device_state_words(state, i64(model.usage_wall(&app.model, app.now)), device_clock_offset(app))
}

@(private = "file")
device_clock_offset :: proc(app: ^App) -> i64 {
	if app.background do return 0
	utc, local: win.SYSTEMTIME
	from, to: win.FILETIME
	win.GetSystemTimeAsFileTime(&from)
	if !win.FileTimeToSystemTime(&from, &utc) || !win.SystemTimeToTzSpecificLocalTime(nil, &utc, &local) do return 0
	if !win.SystemTimeToFileTime(&utc, &from) || !win.SystemTimeToFileTime(&local, &to) do return 0
	return (transmute(i64)to - transmute(i64)from) / 10_000_000
}

@(private = "file")
devices_absent :: proc(c: ^ui.Context, title, detail: string) {
	body := ui.column(c, ui.id(c, "absent"), {width = ui.fill(), align = .Center, gap = 6, pad = {24, 96, 24, 24}})
	ui.box_describe(body, .Group, title, detail)
	ui.icon(c, GLYPH_DEVICES, 36, .Muted)
	ui.spacer(c, ui.dip(4))
	ui.label(c, title, .Title, .Strong, {align = .Center, wrap = .Word}, ui.fill()).role = .None
	ui.label(c, detail, .Body, .Muted, {align = .Center, wrap = .Word}, ui.fill()).role = .None
}

@(private = "file")
devices_starting :: proc(c: ^ui.Context) {
	body := ui.column(c, ui.id(c, "starting"), {width = ui.fill(), align = .Center, gap = 10, pad = {24, 96, 24, 24}})
	ui.box_describe(body, .Group, "Starting…")
	ui.spinner(c, 20)
	ui.label(c, "Starting…", .Body, .Muted).role = .None
}

@(private = "file")
this_device :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	settings_group(c, "This PC")
	line := ui.row(c, ui.id(c, "this"), device_line_style())
	name, detail := "This PC", "Checking…"
	tailscale := model.devices_tailnet(m).name
	if this, known := m.devices.this.?; known do name, detail = this.name, tailscale
	ui.box_describe(line, .Group, name, detail)
	device_line_icon(c, DEVICE_GLYPHS[model.device_icon_for_name(name)])
	device_line_words(c, name, detail)
	if tailscale != "" do tailscale_copy(app, c, tailscale)
	if ui.button(c, ui.id(c, "pair"), "Pair", .Primary, GLYPH_QR).clicked do model.command(m, .Pair_Device, app.now)
}

@(private = "file")
other_devices :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	settings_group(c, "Other Devices")
	if len(m.devices.rows) == 0 {
		line := ui.row(c, ui.id(c, "none"), device_line_style())
		title, detail := "No devices yet", "Click Pair to add another device."
		if !m.devices.listed do title, detail = "Checking…", "Looking for your paired devices."
		ui.box_describe(line, .Group, title, detail)
		device_line_icon(c, GLYPH_DEVICES, .Muted)
		device_line_words(c, title, detail)
	}
	for row in m.devices.rows {
		settings_rule(c)
		device_line(app, c, row)
	}
	problem := model.SYNC_PROBLEMS[m.devices.problem]
	if m.devices.problem != .None do settings_problem(c, problem.title, problem.detail, DEVICE_ICON_SIDE)
}

@(private = "file")
device_line :: proc(app: ^App, c: ^ui.Context, row: model.Device_Row) {
	m := &app.model
	state := model.device_state(row)
	title, detail := model.device_title(m, row), device_status(app, state)
	tone := model.device_state_tone(state)
	if _, synced := state.(model.Device_Synced); synced && row.tailscale_name != "" do detail = row.tailscale_name

	style := device_line_style()
	style.flags = {.Clickable, .Focusable}
	line := ui.row(c, ui.id(c, row.fingerprint), style)
	s := ui.signal(c, line)
	line.ring = .Inside
	line.paint = {
		fill  = ui.color_mix(ui.color_alpha(c.theme.colors.hover, s.hot_t), c.theme.colors.down, s.down_t),
		radii = c.theme.metrics.pane_radius,
	}
	ui.box_describe(line, .List_Row, title, detail)
	device_line_icon(c, DEVICE_GLYPHS[model.device_icon(m, row)], failed = tone == .Red, behind = line.paint.fill)
	device_line_words(c, title, detail, tone == .Red ? .Danger : .Muted)
	if model.device_is_being_removed(m, row.fingerprint) do ui.spinner(c)
	if model.device_state_can_try_again(state) && ui.button(c, ui.id(c, "again"), "Try Again", busy = m.devices.syncing).clicked {
		device_try_again(app)
	}
	info := ui.icon_button(c, ui.id(c, "details"), ui.ICON_INFO, "Details")
	if s.clicked || info.clicked do device_details_open(app, row.fingerprint)
	why := model.device_state_explanation(state)
	ui.tooltip(c, s, why != "" ? why : "Click for details")
}

@(private = "file")
device_try_again :: proc(app: ^App) {
	model.command(&app.model, .Sync_Now, app.now)
}

device_details :: proc(app: ^App, c: ^ui.Context, fingerprint: string) {
	m := &app.model
	s := &app.device_sheets
	row, found := model.device_row(m, fingerprint)
	if !found || ui.overlay_dismissed(c, DETAILS) != .None {
		device_details_close(app)
		return
	}
	if !s.details_open do details_fill(app, row^)
	field, done := ui.id_child(DETAILS, "name"), ui.id_child(DETAILS, "done")
	ui.overlay_open(c, DETAILS)
	if !ui.modal_begin(c, DETAILS, "", {pad = ui.Edges{16, 18, 16, 18}, gap = 18, focus_id = done, sticky = true}) do return
	defer ui.modal_end(c)

	name := strings.trim_space(text.edit_text(&s.name))
	if name == "" do name = row.name
	icon := s.icon.? or_else model.device_icon_for_name(row.name)
	state := model.device_state(row^)
	ui.box_describe(ui.parent_box(c).parent, .Dialog, name)
	details_header(app, c, name, icon, state)
	submitted := details_fields(app, c, s, row^, field, icon)

	ui.modal_footer(c)
	if ui.button(c, ui.id(c, "remove"), "Remove…", .Secondary_Destructive, ui.ICON_DELETE).clicked do ui.overlay_open(c, REMOVE)
	ui.spacer(c, ui.fill())
	if model.device_state_can_try_again(state) && ui.button(c, ui.id(c, "again"), "Try Again", busy = m.devices.syncing).clicked {
		device_try_again(app)
		device_details_close(app)
		return
	}
	if ui.button(c, done, "Done", .Primary, width = ui.fit(min = 76)).clicked || submitted || ui.shortcut(c, {key = .Enter}) {
		model.devices_set_label(m, row.fingerprint, text.edit_text(&s.name), s.icon)
		device_details_close(app)
		return
	}

	by_tailscale := .Tailnet in row.trust
	question := ui.Confirm {
		title       = fmt.tprintf("Remove %s?", model.device_title(m, row^)),
		message     = by_tailscale ? REMOVE_STOPS_TAILSCALE : REMOVE_STOPS,
		confirm     = "Remove",
		cancel      = "Cancel",
		extra       = by_tailscale ? "Open Tailscale Admin" : "",
		destructive = true,
	}
	#partial switch ui.confirm(c, REMOVE, question) {
	case .Confirm:
		model.devices_remove(m, row.fingerprint)
		device_details_close(app)
	case .Extra:
		model.emit(m, model.Fx_Open{target = TAILSCALE_ADMIN})
	}
}

@(private = "file")
details_fill :: proc(app: ^App, row: model.Device_Row) {
	s := &app.device_sheets
	s.details_open = true
	label := app.model.devices.labels[row.fingerprint]
	text.edit_init(&s.name, initial = label.name, allocator = runtime.heap_allocator())
	s.icon = nil
	for symbol, icon in model.DEVICE_ICON_SYMBOLS do if symbol == label.icon do s.icon = icon
}

@(private = "file")
details_header :: proc(app: ^App, c: ^ui.Context, name: string, icon: model.Device_Icon, state: model.Device_State) {
	ui.row(c, 0, {width = ui.fill(), gap = 14, align = .Start})
	ui.icon(c, DEVICE_GLYPHS[icon], 32)
	ui.column(c, 0, {width = ui.fill(), gap = 2})
	ui.label(c, name, .Title, .Strong, {wrap = .Word}, ui.fill()).role = .None
	words := device_status(app, state)
	status := ui.label(c, words, tone = model.device_state_tone(state) == .Red ? .Danger : .Muted)
	ui.box_describe(status, .Text, "Status", words)
	note := model.device_state_explanation(state)
	if note == "" && (icon == .Phone || icon == .Tablet) do note = PHONE_NOTE
	if note != "" do ui.label(c, note, .Caption, .Muted, {wrap = .Word}, ui.fill()).pad = {0, 4, 0, 0}
}

@(private = "file")
details_fields :: proc(
	app: ^App,
	c: ^ui.Context,
	s: ^Device_Sheets,
	row: model.Device_Row,
	field: ui.Id,
	shown: model.Device_Icon,
) -> (
	submitted: bool,
) {
	ui.column(c, 0, {width = ui.fill(), gap = 8})
	{
		details_label(c, "Name")
		submitted = ui.text_field(c, field, &s.name, {name = "Name", placeholder = row.name}).submitted
	}
	{
		details_label(c, "Icon")
		icon, chosen := s.icon.?
		id := ui.id(c, "icon")
		if ui.combo(c, id, chosen ? model.DEVICE_ICON_TITLES[icon] : "Automatic", "Icon", DEVICE_GLYPHS[shown], width = ui.fill()).open {
			ui.menu_open(c, ui.combo_menu(id), ui.anchor_box(id, match_width = true))
		}
		if ui.menu_begin(c, ui.combo_menu(id), "Choose Icon") {
			if ui.menu_item(c, "Automatic", {checked = !chosen}) do s.icon = nil
			ui.menu_separator(c)
			for title, choice in model.DEVICE_ICON_TITLES {
				if ui.menu_item(c, title, {checked = chosen && icon == choice, glyph = DEVICE_GLYPHS[choice]}) do s.icon = choice
			}
			ui.menu_end(c)
		}
	}
	if row.tailscale_name == "" do return
	details_label(c, "Tailscale Name")
	line := ui.label(c, row.tailscale_name, options = {wrap = .Word}, width = ui.fill())
	ui.box_describe(line, .Text, "Tailscale Name", row.tailscale_name)
	tailscale_copy(app, c, row.tailscale_name)
	return
}

tailscale_copy :: proc(app: ^App, c: ^ui.Context, name: string, size: f32 = 0) {
	id := ui.id(c, "copy tailscale name")
	copied := copy_shown(app, c, id)
	button := ui.icon_button(c, id, copied ? ui.ICON_CHECK : ui.ICON_COPY, "Copy Tailscale Name", size = size, dim = true, glyph_size = 12)
	if button.clicked do copy_text(app, c, id, name)
}

copy_shown :: proc(app: ^App, c: ^ui.Context, id: ui.Id) -> bool {
	s := &app.device_sheets
	if s.copied != id || app.now >= s.copied_at + COPIED_SECONDS do return false
	ui.wake(c, s.copied_at + COPIED_SECONDS)
	return true
}

copy_text :: proc(app: ^App, c: ^ui.Context, id: ui.Id, text: string) {
	c.clipboard.write(c.clipboard.data, text)
	app.device_sheets.copied, app.device_sheets.copied_at = id, app.now
}

@(private = "file")
@(deferred_out = ui.pop)
details_label :: proc(c: ^ui.Context, title: string) -> ^ui.Box {
	line := ui.stack_box(c, ui.id(c, title), .Row, {width = ui.fill(), height = ui.fit(min = c.theme.metrics.control_height)})
	ui.push(c, line)
	ui.label(c, title, tone = .Muted, width = ui.dip(FIELD_LABEL)).role = .None
	return line
}
