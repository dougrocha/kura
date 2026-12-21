package app

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import "../model"
import "../qr"
import "veil:draw"
import "veil:text"
import "veil:ui"

SCAN_HINT :: "Scan with Kura on your other device"

ADDRESS_HINT :: "Enter your other device's Tailscale name or address, or paste its pairing link."

LINK_MESSAGE :: "A link asks to pair this PC with the device below. They will share all of their images. Pair only if you opened this link yourself."

@(private = "file")
PAIR := ui.id_root("pair")

@(private = "file")
LINK := ui.id_root("pairing link")

@(private = "file")
STAGE_SIDE :: 230

@(private = "file")
STAGE_GAP :: 14

@(private = "file")
STAGE_WORDS :: 78

@(private = "file")
QUIET_MODULES :: 4

@(private = "file")
BUTTON :: ui.Size {
	kind = .Fit,
	min  = 76,
}

@(private = "file")
Stage :: struct {
	code:   Maybe(qr.Code),
	link:   string,
	paired: string,
	detail: string,
}

pairing_follow :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	d := &m.devices
	s := &app.device_sheets
	if !model.sheet_shown(m, .Pairing) {
		if d.pairing.phase != .Idle do model.pairing_close(m)
		code_forget(s)
	}
	if !model.sheet_shown(m, .Enter_Address) {
		if s.address_open do text.edit_destroy(&s.address)
		s.address_open = false
		if !d.join.opened && d.join.phase != .Idle do model.pairing_join_dismiss(m)
	}
	if !model.sheet_shown(m, .Device_Details) && s.details_open do device_details_close(app)
	if d.pairing.phase != .Idle && !d.comparing && !d.loading && d.problem == .None do model.devices_refresh(m)
}

pairing_sheet :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	if model.sheet_shown(m, .Enter_Address) do return
	if ui.overlay_dismissed(c, PAIR) != .None {
		model.pairing_close(m)
		return
	}
	done := ui.id_child(PAIR, "done")
	ui.overlay_open(c, PAIR)
	if !ui.modal_begin(c, PAIR, "Pair a Device", {width = ui.fill(max = 340), gap = STAGE_GAP, focus_id = done, sticky = true}) do return
	defer ui.modal_end(c)
	closed := !ui.overlay_is_open(c, PAIR)

	ui.parent_box(c).align = .Center
	p := &m.devices.pairing
	tailnet := model.devices_tailnet(m)
	switch p.phase {
	case .Idle, .Requesting:
		pairing_stage(app, c, {detail = tailnet.name})
	case .Showing:
		pairing_stage(app, c, {code = code_for(app, p.link), link = p.link, paired = p.paired, detail = tailnet.name})
	case .Failed:
		if pairing_failed(c, model.SYNC_PROBLEMS[p.problem]) {
			model.pairing_start(m)
			m.revision += 1
		}
	}

	ui.modal_footer(c)
	if ui.button(c, ui.id(c, "address"), "Set Up Manually").clicked {
		model.sheet_push(m, {kind = .Enter_Address})
	}
	ui.spacer(c, ui.fill())
	if ui.button(c, done, "Done", .Primary, width = BUTTON).clicked || ui.shortcut(c, {key = .Enter}) do closed = true
	if !closed do return
	model.pairing_close(m)
	m.revision += 1
}

@(private = "file")
pairing_stage :: proc(app: ^App, c: ^ui.Context, stage: Stage) {
	card := ui.stack_box(c, ui.id(c, "stage"), .Column, {width = ui.dip(STAGE_SIDE), height = ui.dip(STAGE_SIDE), align = .Center, justify = .Center})
	card.paint.radii = 16
	{
		ui.within(c, card)
		if code, showing := stage.code.?; showing {
			card.paint.fill = draw.WHITE
			card.paint.stroke = c.theme.colors.divider
			card.paint.stroke_width = 1
			card.draw_data = ui.frame_new(c, qr.Code)
			(^qr.Code)(card.draw_data)^ = code
			card.draw = code_draw
			ui.box_describe(card, .Image, "Pairing QR code")
		} else {
			card.paint.fill = ui.color_alpha(c.theme.colors.text, 0.05)
			ui.box_describe(card, .Group, "Getting a QR code")
			ui.spinner(c, 24)
		}
	}
	ui.column(c, 0, {width = ui.fill(), height = ui.fit(min = STAGE_WORDS), gap = 2, align = .Center})
	if stage.paired == "" {
		ui.label(c, SCAN_HINT, options = {align = .Center, wrap = .Word}, width = ui.fill())
	} else {
		ui.row(c, 0, {width = ui.fill(), gap = 6, justify = .Center, align = .Center})
		ui.icon(c, ui.ICON_DONE, 16, .Success)
		ui.label(c, fmt.tprintf("Paired with %s", stage.paired), .Strong, .Text, {trim = .Ellipsis})
	}
	if stage.detail != "" {
		ui.row(c, 0, {width = ui.fill(), gap = 2, justify = .Center})
		ui.label(c, stage.detail, .Caption, .Muted, {align = .Center, wrap = .Word})
		tailscale_copy(app, c, stage.detail, COPY_SMALL)
	}
	if stage.link == "" do return
	ui.spacer(c, ui.dip(4))
	id := ui.id(c, "copy link")
	copied := copy_shown(app, c, id)
	if ui.button(c, id, copied ? "Link Copied" : "Copy Link", glyph = copied ? ui.ICON_CHECK : ui.ICON_COPY).clicked do copy_text(app, c, id, stage.link)
}

@(private = "file")
stage_style :: proc(gap: f32) -> ui.Stack_Style {
	return {width = ui.fill(), height = ui.fit(min = STAGE_SIDE + STAGE_GAP + STAGE_WORDS), align = .Center, justify = .Center, gap = gap}
}

@(private = "file")
pairing_failed :: proc(c: ^ui.Context, problem: model.Problem) -> bool {
	stage := ui.column(c, ui.id(c, "failed"), stage_style(6))
	ui.box_describe(stage, .Notice, problem.title, problem.detail)
	ui.icon(c, ui.ICON_WARNING, 28, problem.needs_you ? .Warning : .Muted)
	ui.spacer(c, ui.dip(2))
	ui.label(c, problem.title, .Title, .Strong, {align = .Center, wrap = .Word}, ui.fill()).role = .None
	ui.label(c, problem.detail, .Body, .Muted, {align = .Center, wrap = .Word}, ui.fill()).role = .None
	ui.spacer(c, ui.dip(4))
	return ui.button(c, ui.id(c, "again"), "Try Again").clicked
}

@(private = "file")
code_for :: proc(app: ^App, link: string) -> Maybe(qr.Code) {
	s := &app.device_sheets
	if s.code_link == link do return s.code
	code_forget(s)
	code, ok := qr.encode(link, runtime.heap_allocator())
	if !ok do return nil
	s.code = code
	s.code_link = strings.clone(link, runtime.heap_allocator())
	return code
}

@(private = "file")
code_forget :: proc(s: ^Device_Sheets) {
	if s.code_link == "" do return
	qr.destroy(s.code, runtime.heap_allocator())
	delete(s.code_link, runtime.heap_allocator())
	s.code = {}
	s.code_link = ""
}

@(private = "file")
code_draw :: proc(c: ^ui.Context, b: ^ui.Box, l: ^draw.List) {
	code := (^qr.Code)(b.draw_data)^
	module := math.floor(b.rect.w / f32(code.size + 2 * QUIET_MODULES))
	if module < 1 do return
	start := [2]f32{b.rect.x, b.rect.y} + math.floor((b.rect.w - module * f32(code.size)) / 2)
	for y in 0 ..< code.size {
		for x := 0; x < code.size; x += 1 {
			from := x
			for qr.dark(code, x, y) do x += 1
			if x == from do continue
			draw.rect(l, {start.x + f32(from) * module, start.y + f32(y) * module, f32(x - from) * module, module}, {0, 0, 0, 0xFF})
		}
	}
}

address_sheet :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	s := &app.device_sheets
	if ui.overlay_dismissed(c, PAIR) != .None {
		address_back(app)
		return
	}
	field := ui.id_child(PAIR, "field")
	if !s.address_open {
		s.address_open = true
		text.edit_init(&s.address, allocator = runtime.heap_allocator())
		ui.focus(c, field)
	}
	ui.overlay_open(c, PAIR)
	if !ui.modal_begin(c, PAIR, "Set Up Manually", {width = ui.fill(max = 340), gap = 8, focus_id = field, sticky = true}) do return
	defer ui.modal_end(c)
	if !ui.overlay_is_open(c, PAIR) {
		model.pairing_close(m)
		m.revision += 1
		return
	}

	j := &m.devices.join
	mine := !j.opened
	working := mine && j.phase == .Working
	entry := ui.text_field(c, field, &s.address, {name = "Address", placeholder = "Address or pairing link", disabled = working})
	if entry.changed && mine && j.phase == .Failed {
		model.pairing_join_dismiss(m)
		m.revision += 1
	}
	ui.label(c, ADDRESS_HINT, .Caption, .Muted, {wrap = .Word}, ui.fill())
	if mine && j.phase == .Failed {
		ui.column(c, 0, {width = ui.fill(), pad = {0, 6, 0, 0}})
		address_problem(c, model.SYNC_PROBLEMS[j.problem])
	}

	ui.modal_footer(c)
	empty := strings.trim_space(text.edit_text(&s.address)) == ""
	back := ui.button(c, ui.id(c, "back"), "Show QR Code").clicked || entry.cancelled || ui.shortcut(c, {key = .Escape})
	ui.spacer(c, ui.fill())
	pair := ui.button(c, ui.id(c, "pair"), "Pair", .Primary, disabled = empty, busy = working, width = BUTTON).clicked
	switch {
	case back:
		address_back(app)
		ui.focus(c, ui.id_child(PAIR, "done"))
	case (pair || entry.submitted) && !empty && !working:
		model.pairing_join_address(m, text.edit_text(&s.address))
		m.revision += 1
	}
}

@(private = "file")
address_problem :: proc(c: ^ui.Context, problem: model.Problem) {
	note := ui.row(c, ui.id(c, "problem"), {width = ui.fill(), gap = 10, align = .Start})
	ui.box_describe(note, .Notice, problem.title, problem.detail)
	problem_icon(c, problem.needs_you ? .Warning : .Muted)
	ui.column(c, 0, {width = ui.fill(), gap = 2})
	ui.label(c, problem.title, .Strong, .Text, {wrap = .Word}, ui.fill()).role = .None
	ui.label(c, problem.detail, .Caption, .Muted, {wrap = .Word}, ui.fill()).role = .None
}

@(private = "file")
address_back :: proc(app: ^App) {
	if !app.model.devices.join.opened do model.pairing_join_dismiss(&app.model)
	model.sheet_drop(&app.model, .Enter_Address)
}

link_prompt :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	s := &app.device_sheets
	j := &m.devices.join
	if !j.opened || j.phase == .Unwatched do return
	if ui.overlay_dismissed(c, LINK) != .None {
		link_dismiss(m)
		return
	}
	no, yes := ui.id_child(LINK, "not now"), ui.id_child(LINK, "pair")
	ui.overlay_open(c, LINK)
	if s.prompt != j.attempt && j.phase == .Asking {
		s.prompt = j.attempt
		model.devices_refresh(m)
		ui.focus(c, no)
	}
	if !ui.modal_begin(c, LINK, "", {width = ui.fill(max = 380), pad = ui.Edges{16, 18, 16, 18}, gap = 6, focus_id = no}) do return
	defer ui.modal_end(c)
	link, _ := model.pair_link_parse(j.target)
	failed := j.phase == .Failed
	title, message := link_question(m, link)
	if failed do title, message = model.SYNC_PROBLEMS[j.problem].title, model.SYNC_PROBLEMS[j.problem].detail
	ui.box_describe(ui.parent_box(c).parent, .Dialog, title, message)
	ui.label(c, title, .Title, .Strong, {wrap = .Word}, ui.fill()).role = .None
	ui.label(c, message, .Body, .Muted, {wrap = .Word}, ui.fill()).role = .None
	if len(link.addresses) > 0 do link_addresses(c, link.addresses)

	ui.modal_footer(c)
	words := j.phase == .Asking ? "Not Now" : "Close"
	if ui.button(c, no, words, .Primary, width = BUTTON).clicked || ui.shortcut(c, {key = .Enter}) {
		link_dismiss(m)
		return
	}
	switch {
	case !failed:
		if ui.button(c, yes, "Pair", busy = j.phase == .Working, width = BUTTON).clicked {
			model.pairing_join_link(m)
			m.revision += 1
		}
	case j.problem == .Unreachable || j.problem == .Pair_Failed:
		if ui.button(c, yes, "Try Again", width = BUTTON).clicked {
			model.pairing_ask_link(m, strings.clone(j.target, context.temp_allocator))
			s.prompt = j.attempt
			model.pairing_join_link(m)
			m.revision += 1
		}
	}
}

@(private = "file")
link_dismiss :: proc(m: ^model.Model) {
	model.pairing_join_dismiss(m)
	m.revision += 1
}

link_question :: proc(m: ^model.Model, link: model.Pair_Link) -> (title, message: string) {
	name := link_device_name(m, link)
	return name != "" ? fmt.tprintf("Pair with %s?", name) : "Pair with This Device?", LINK_MESSAGE
}

link_device_name :: proc(m: ^model.Model, link: model.Pair_Link) -> string {
	if len(link.addresses) == 0 do return ""
	search: for row in m.devices.rows {
		for address in link.addresses {
			host := link_host(address)
			if host == "" || host != link_host(row.address) && !strings.equal_fold(host, row.tailscale_name) do continue search
		}
		return model.device_title(m, row)
	}
	return ""
}

link_host :: proc(address: string) -> string {
	colon := strings.last_index_byte(address, ':')
	return colon >= 0 && strings.index_byte(address, ':') == colon ? address[:colon] : address
}

@(private = "file")
link_addresses :: proc(c: ^ui.Context, addresses: []string) {
	colors := &c.theme.colors
	ui.spacer(c, ui.dip(6))
	block := ui.row(c, 0, {width = ui.fill(), gap = 10, pad = ui.pad_xy(12, 9), align = .Start})
	block.paint = {
		fill         = colors.field,
		stroke       = colors.field_border,
		stroke_width = 1,
		radii        = c.theme.metrics.control_radius,
	}
	ui.box_describe(block, .Text, "Address", strings.join(addresses, ", ", context.temp_allocator))
	ui.icon(c, ui.ICON_DEVICE, 14, .Muted)
	ui.column(c, 0, {width = ui.fill(), gap = 2})
	for address in addresses do ui.label(c, address, options = {wrap = .Anywhere}, width = ui.fill()).role = .None
}
