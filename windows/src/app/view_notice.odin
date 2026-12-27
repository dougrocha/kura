package app

import "core:strings"
import "../model"
import "veil:ui"

NOTICE_HEIGHT :: 28

NOTICE_HIDE :: 24

NOTICE_GLYPH :: 14

NOTICE_PROGRESS :: 64

SEARCH_FALLBACK :: "Searching names and tags only"

Notice_Bar :: struct {
	kept: model.Notice,
}

notice_strip :: proc(app: ^App, c: ^ui.Context, back: ui.Id, width: ui.Size) -> (shown: bool) {
	bar := &app.main.notice
	notice, live := model.notice(&app.model, app.now).?
	if live {
		notice_keep(bar, notice)
	} else {
		notice = bar.kept
		if notice.text == "" do return false
	}
	id := ui.id(c, "notice")
	opacity := ui.anim(c, id, live ? 1 : 0, live ? ui.ANIM_ENTER : ui.ANIM_EXIT, from = f32(0))
	if !live && opacity == 0 {
		notice_forget(bar)
		return false
	}

	colors := &c.theme.colors
	acts := notice.action != .None
	if ui.row(c, {width = width, height = ui.dip(NOTICE_HEIGHT), gap = 8, pad = {14, 0, acts ? 2 : 16, 0}}, id = id) {
		strip := ui.parent_box(c)
		strip.region = .Client
		strip.opacity = opacity
		strip.paint = {
			fill         = colors.control,
			stroke       = colors.control_border,
			stroke_width = 1,
			radii        = NOTICE_HEIGHT / 2,
		}
		if live do ui.box_describe(strip, .Notice, "Notice", notice.text)
		fraction, measured := notice.fraction.?
		if !measured do notice_mark(c, notice.kind)
		words := ui.id(c, "words")
		if ui.row(c, {flags = {.Block}}, id = words) {
			line := ui.parent_box(c)
			text := ui.label(c, notice.text, .Body, .Text, {trim = .Ellipsis})
			if !live do text.role = .None
			reached, known := ui.rect_of(c, words)
			if live && known && reached.w < text_width(c, notice.text) do ui.tooltip(c, ui.signal(c, line), notice.text)
		}
		if measured {
			bar := ui.progress(c, "notice progress", fraction, notice.text, ui.dip(NOTICE_PROGRESS))
			if !live do bar.role = .None
		}
		if acts && notice_button(c, notice.action_title, back, live) do model.notice_act(&app.model, notice, app.now)
		if notice.dismissible && notice_hide(c, back, live) do model.command(&app.model, .Dismiss_Notice, app.now)
	}
	return true
}

notice_forget :: proc(bar: ^Notice_Bar) {
	delete(bar.kept.text)
	bar^ = {}
}

@(private = "file")
notice_keep :: proc(bar: ^Notice_Bar, notice: model.Notice) {
	text := bar.kept.text
	if text != notice.text {
		delete(text)
		text = strings.clone(notice.text)
	}
	bar.kept = notice
	bar.kept.text = text
}

@(private = "file")
notice_mark :: proc(c: ^ui.Context, kind: model.Notice_Kind) {
	switch kind {
	case .Progress:
		ui.spinner(c, NOTICE_GLYPH)
	case .Done:
		ui.icon(c, ui.ICON_DONE, NOTICE_GLYPH, .Success)
	case .Error:
		ui.icon(c, ui.ICON_WARNING, NOTICE_GLYPH, .Warning)
	}
}

@(private = "file")
notice_button :: proc(c: ^ui.Context, title: string, back: ui.Id, live: bool) -> (clicked: bool) {
	colors := &c.theme.colors
	flags := live ? ui.Flags{.Clickable, .Focusable, .Keep_Focus} : {}
	if ui.row(c, {flags = flags, height = ui.dip(NOTICE_HEIGHT - 4), pad = ui.pad_xy(10, 0)}, id = "notice action") {
		button := ui.parent_box(c)
		s := ui.signal(c, button)
		button.ring = .Outside
		button.paint = {
			fill  = ui.color_mix(ui.color_mix(ui.color_alpha(colors.text, 0.08), ui.color_alpha(colors.text, 0.14), s.hot_t), colors.down, s.down_t),
			radii = NOTICE_HEIGHT / 2 - 2,
		}
		ui.label(c, title).role = .None
		if !live do return false
		ui.box_describe(button, .Button, title)
		if s.clicked && c.focus == button.id do ui.focus(c, back)
		clicked = s.clicked
	}
	return
}

@(private = "file")
notice_hide :: proc(c: ^ui.Context, back: ui.Id, live: bool) -> (clicked: bool) {
	id := ui.id(c, "hide notice")
	s := ui.icon_button(c, ui.ICON_CLOSE, live ? "Hide" : "", size = NOTICE_HIDE, dim = true, id = id)
	s.box.paint.radii = NOTICE_HIDE / 2
	s.box.flags += {.Keep_Focus}
	if !live {
		s.box.flags -= {.Clickable, .Focusable}
		s.box.role = .None
		return false
	}
	if s.clicked && c.focus == id do ui.focus(c, back)
	return s.clicked
}

search_fallback :: proc(app: ^App, c: ^ui.Context) {
	problem := app.model.library.search.error
	if problem == "" do return
	colors := &c.theme.colors
	if ui.row(c, {flags = {.Block}, width = ui.fill(), gap = 8, pad = {12, 0, 6, 6}}, id = "search fallback") {
		line := ui.parent_box(c)
		ui.box_describe(line, .Notice, SEARCH_FALLBACK, problem)
		ui.label(c, SEARCH_FALLBACK, .Caption, .Muted, {trim = .Ellipsis}, ui.fill()).role = .None

		if ui.row(c, {flags = {.Clickable, .Focusable, .Keep_Focus}, height = ui.dip(20), pad = ui.pad_xy(8, 0)}, id = "retry search") {
			retry := ui.parent_box(c)
			s := ui.signal(c, retry)
			retry.ring = .Inside
			retry.paint = {
				fill  = ui.color_mix(ui.color_alpha(colors.hover, s.hot_t), colors.down, s.down_t),
				radii = 5,
			}
			ui.box_describe(retry, .Button, "Retry")
			ui.label(c, "Retry", .Caption, .Accent).role = .None
			if s.clicked {
				if c.focus == retry.id do ui.focus(c, LIBRARY_SEARCH)
				model.retry_search(&app.model, app.now)
			}
			ui.tooltip(c, ui.signal(c, line), problem)
		}
	}
}
