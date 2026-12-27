package app

import "core:fmt"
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

REMOVE_TITLE :: "Remove Device…"

DEVICE_ICON_SIDE :: 28

DEVICE_GAP :: 8

@(private = "file")
DOT_SIDE :: 8

@(private = "file")
DOT_RING :: 2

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

@(private = "file", rodata)
DOT_COLORS := [model.Device_Tone]draw.Color {
	.Green  = {0x2F, 0xA8, 0x5A, 0xFF},
	.Orange = {0xF0, 0x8C, 0x1A, 0xFF},
	.Red    = {0xDC, 0x3A, 0x34, 0xFF},
}

@(private = "file")
REMOVE := ui.id_root("remove device")

@(private = "file")
DEVICE_MENU := ui.id_root("device menu")

@(private = "file")
DEVICE_ROWS := ui.id_root("device rows")

Device_Sheets :: struct {
	page:         string,
	name:         text.Edit,
	asked:        string,
	address_open: bool,
	address:      text.Edit,
	new_name:     text.Edit,
	new_icon:     Maybe(model.Device_Icon),
	code:         qr.Code,
	code_link:    string,
	prompt:       u64,
	copied:       ui.Id,
	copied_at:    f64,
}

devices_pane :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	if row, open := device_page_row(app); open {
		device_page(app, c, row)
		remove_question(app, c)
		return
	}
	if ui.column(c, {width = ui.fill(), gap = 20}, id = "devices") {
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
			remove_question(app, c)
		case model.Sync_Off:
			devices_absent(c, "Sync Is Off", sync.why)
		}
	}
}

devices_can_pair :: proc(m: ^model.Model) -> bool {
	ready, running := m.library.connection.(model.Ready)
	if !running do return false
	_, control := ready.sync.(model.Sync_Control)
	return control
}

device_row_id :: proc(fingerprint: string) -> ui.Id {
	return ui.id_child(DEVICE_ROWS, fingerprint)
}

device_line_style :: proc() -> ui.Stack_Style {
	return {width = ui.fill(), height = ui.fit(min = 52), gap = 12, pad = ui.pad_xy(SETTINGS_INSET, 8)}
}

device_line_words :: proc(c: ^ui.Context, title, detail: string) {
	if ui.column(c, {width = ui.fill(), gap = 2}) {
		ui.label(c, title, .Body, .Text, {wrap = .Word}, ui.fill()).role = .None
		if detail != "" do ui.label(c, detail, .Caption, .Muted, {wrap = .Word}, ui.fill()).role = .None
	}
}

@(private = "file")
device_icon_dotted :: proc(c: ^ui.Context, glyph: string, tone: model.Device_Tone, behind: draw.Color) {
	if ui.row(c, {width = ui.dip(DEVICE_ICON_SIDE), justify = .Center}) {
		if ui.within(c, ui.icon(c, glyph, 20)) {
			side := f32(DOT_SIDE + 2 * DOT_RING)
			dot := ui.box(c, 0, {.Floating})
			dot.width, dot.height = ui.dip(side), ui.dip(side)
			dot.place = {
				at    = {1, 1},
				pivot = {0.5, 0.5},
			}
			dot.paint = {
				fill         = DOT_COLORS[tone],
				stroke       = ui.color_over(ui.color_over(c.theme.colors.popup, settings_group_fill(c)), behind),
				stroke_width = DOT_RING,
				radii        = side / 2,
			}
		}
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
	if ui.column(c, {width = ui.fill(), align = .Center, gap = 6, pad = {24, 96, 24, 24}}, id = "absent") {
		body := ui.parent_box(c)
		ui.box_describe(body, .Group, title, detail)
		ui.icon(c, GLYPH_DEVICES, 36, .Muted)
		ui.spacer(c, ui.dip(4))
		ui.label(c, title, .Title, .Strong, {align = .Center, wrap = .Word}, ui.fill()).role = .None
		ui.label(c, detail, .Body, .Muted, {align = .Center, wrap = .Word}, ui.fill()).role = .None
	}
}

@(private = "file")
devices_starting :: proc(c: ^ui.Context) {
	if ui.column(c, {width = ui.fill(), align = .Center, gap = 10, pad = {24, 96, 24, 24}}, id = "starting") {
		body := ui.parent_box(c)
		ui.box_describe(body, .Group, "Starting…")
		ui.spinner(c, 20)
		ui.label(c, "Starting…", .Body, .Muted).role = .None
	}
}

@(private = "file")
this_device :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	if settings_box(c, ui.id(c, "this"), device_line_style()) {
		line := ui.parent_box(c)
		this, known := m.devices.this.?
		address := model.devices_tailnet(m).name
		name, detail := known ? this.name : "This PC", known ? address : "Checking…"
		line.flags += {.Block}
		ui.box_describe(line, .Group, name, detail)
		device_line_words(c, name, detail)
		if address != "" do copy_on_hover(app, c, line.id, address)
		if known do ui.label(c, "This PC", tone = .Muted).role = .None
	}
}

@(private = "file")
other_devices :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	if ui.column(c, {width = ui.fill(), gap = DEVICE_GAP}, id = "other devices") {
		if len(m.devices.rows) == 0 {
			if settings_box(c, ui.id(c, "none"), device_line_style()) {
				line := ui.parent_box(c)
				title := m.devices.listed ? "No devices yet" : "Checking…"
				ui.box_describe(line, .Group, title)
				ui.label(c, title, tone = .Muted, width = ui.fill()).role = .None
				if m.devices.listed && ui.button(c, "Pair").clicked do model.command(m, .Pair_Device, app.now)
			}
		}
		for row in m.devices.rows do device_line(app, c, row)
		device_menu(app, c)
		if m.devices.problem == .None do return
		problem := model.SYNC_PROBLEMS[m.devices.problem]
		if settings_box(c, ui.id(c, "problem"), {width = ui.fill()}) {
			settings_problem(c, problem.title, problem.detail)
		}
	}
}

@(private = "file")
device_line :: proc(app: ^App, c: ^ui.Context, row: model.Device_Row) {
	m := &app.model
	state := model.device_state(row)
	title, detail := model.device_title(m, row), device_status(app, state)
	style := device_line_style()
	style.flags = {.Clickable, .Focusable, .Context_Menu}
	if settings_box(c, device_row_id(row.fingerprint), style) {
		line := ui.parent_box(c)
		s := ui.signal(c, line)
		lit := ui.color_mix(ui.color_alpha(c.theme.colors.hover, s.hot_t), c.theme.colors.down, s.down_t)
		line.ring = .Outside
		line.paint.fill = ui.color_over(ui.color_over(c.theme.colors.popup, line.paint.fill), lit)
		ui.box_describe(line, .List_Row, title, detail)
		device_icon_dotted(c, DEVICE_GLYPHS[model.device_icon(m, row)], model.device_state_tone(state), lit)
		device_line_words(c, title, detail)
		if model.device_is_being_removed(m, row.fingerprint) do ui.spinner(c)
		ui.icon(c, ui.ICON_CHEVRON_RIGHT, 10, .Muted)
		if s.clicked do device_page_open(app, c, row.fingerprint)
		if at, asked := s.context_at.?; asked {
			device_ask(&app.device_sheets, row.fingerprint)
			ui.menu_open(c, DEVICE_MENU, ui.anchor_point(at))
		}
	}
}

@(private = "file")
device_menu :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	if ui.menu(c, DEVICE_MENU, "Device") {
		row, found := model.device_row(m, app.device_sheets.asked)
		if !found {
			ui.overlay_close(c, DEVICE_MENU)
			return
		}
		if model.device_state_can_try_again(model.device_state(row^)) {
			if ui.menu_item(c, "Try Again", {glyph = ui.ICON_REFRESH, disabled = m.devices.syncing}) do device_try_again(app)
			ui.menu_separator(c)
		}
		if ui.menu_item(c, REMOVE_TITLE, {glyph = ui.ICON_DELETE, destructive = true}) do ui.overlay_open(c, REMOVE)
	}
}

device_try_again :: proc(app: ^App) {
	model.command(&app.model, .Sync_Now, app.now)
}

device_remove_ask :: proc(app: ^App, c: ^ui.Context, fingerprint: string) {
	device_ask(&app.device_sheets, fingerprint)
	ui.overlay_open(c, REMOVE)
}

@(private = "file")
device_ask :: proc(s: ^Device_Sheets, fingerprint: string) {
	device_text_keep(&s.asked, fingerprint)
}

@(private = "file")
remove_question :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	row, found := model.device_row(m, app.device_sheets.asked)
	if !found {
		ui.overlay_close(c, REMOVE)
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
		device_page_close(app)
	case .Extra:
		model.emit(m, model.Fx_Open{target = TAILSCALE_ADMIN})
	}
}

copy_on_hover :: proc(app: ^App, c: ^ui.Context, line: ui.Id, name: string) {
	id := ui.id(c, "copy address")
	copied := copy_shown(app, c, id)
	shown := copied || ui.mouse_over(c, line) || c.focus == id && c.focus_ring
	button := ui.icon_button(c, copied ? ui.ICON_CHECK : ui.ICON_COPY, "Copy Address", dim = true, glyph_size = 12, id = id)
	button.box.opacity = ui.anim(c, id, shown ? 1 : 0)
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
