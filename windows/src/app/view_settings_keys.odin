package app

import "core:fmt"
import "../model"
import "veil:input"
import "veil:ui"

KEYS_HINT :: "Click a shortcut, then press keys."

KEYS_RECORDING :: "Esc cancels, Backspace clears."

KEYS_REFUSED :: "Hold Ctrl, Alt or Win with a key."

KEYS_OFF :: "Off. Record a shortcut to open it from any app."

KEYS_UNKNOWN :: "Kura can't use that key."

@(private = "file")
KEYS_DETAIL := #partial [model.Command]string {
	.Quick_Pick = "Works from any app, even when Kura isn't in front.",
	.Add_Images = "Choose images and videos to add.",
	.Find       = "Go to the search field.",
	.Reload     = "Load the library again.",
	.Rename     = "Rename the selected image.",
	.Delete     = "Delete the selected image.",
}

@(private = "file", rodata)
RECORDER_ANSWERS := [model.Recorder_Input]ui.Recorder_Answer {
	.Record = .Record,
	.Cancel = .Cancel,
	.Clear  = .Clear,
	.Reject = .Reject,
}

@(private = "file")
Keys_Pane :: struct {
	recording: model.Command,
	rejected:  ui.Recorder_Reject,
	asking:    model.Command,
	outcome:   model.Key_Outcome,
}

keys_pane :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	pane := ui.column(c, ui.id(c, "shortcuts"), {width = ui.fill(), gap = 20})
	state := ui.data(c, pane.id, Keys_Pane)
	recording := state.recording != .None
	{
		settings_group(c, "Global")
		keys_row(app, c, state, .Quick_Pick)
	}
	{
		settings_group(c, "App")
		for cmd in model.KEY_COMMANDS do if !model.key_is_global(cmd) do keys_row(app, c, state, cmd)
	}
	{
		ui.row(c, 0, {width = ui.fill(), gap = 12, pad = {2, 0, 0, 0}})
		ui.label(c, recording ? "" : KEYS_HINT, .Caption, .Muted, {trim = .Ellipsis}, ui.fill())
		if ui.button(c, ui.id(c, "restore"), "Restore Defaults", disabled = !model.key_can_restore_defaults(app.model.settings)).clicked {
			model.keys_reset_all(&app.model)
		}
	}
	keys_questions(app, c, state)
}

keys_judge :: proc(combo: input.Key_Combo) -> ui.Recorder_Answer {
	return RECORDER_ANSWERS[model.key_recorder_input(key_combo_from(combo.key, combo.mods))]
}

keys_judge_global :: proc(combo: input.Key_Combo) -> ui.Recorder_Answer {
	if combo.mods & {.Ctrl, .Alt, .Win} == {} {
		if combo == {key = .Delete} do return .Clear
		if combo.key == .Delete || combo.key == .Insert do return .Reject
	}
	return keys_judge(combo)
}

keys_shown_label :: proc(combo: model.Key_Combo) -> string {
	return input.key_label(key_combo_shown(combo), context.temp_allocator)
}

@(private = "file")
keys_row :: proc(app: ^App, c: ^ui.Context, state: ^Keys_Pane, cmd: model.Command) {
	if ui.parent_box(c).first != nil do ui.separator(c)
	settings := app.model.settings
	title := model.key_title(cmd)
	shown, bound := model.key_shown(settings, cmd).?
	taken := model.key_taken(&app.model, cmd)
	line := ui.row(c, ui.id(c, title), {width = ui.fill(), height = ui.fit(min = 46), gap = 14, pad = ui.pad_xy(12, 7)})
	detail, tone := keys_detail(&app.model, state^, cmd)
	ui.box_describe(line, .Group, title, detail)
	{
		ui.column(c, 0, {width = ui.fill(), gap = 1})
		ui.label(c, title, options = {trim = .Ellipsis})
		ui.label(c, detail, .Caption, tone, {wrap = .Word}, ui.fill())
	}
	current: Maybe(input.Key_Combo)
	if bound do current = key_combo_shown(shown)
	style := ui.Recorder_Style {
		name      = title,
		judge     = model.key_is_global(cmd) ? keys_judge_global : keys_judge,
		can_reset = !bound || !model.key_is_default(settings, cmd),
		warning   = taken,
	}
	recorder := ui.id(c, "recorder")
	s := ui.key_recorder(c, recorder, current, style)
	if !s.recording do ui.tooltip(c, s, "Click to record a different shortcut.")
	keys_follow(app, c, state, cmd, s)
	if combo, recorded := s.recorded.?; recorded do keys_assign(app, state, cmd, key_combo_from(combo.key, combo.mods))
	if s.cleared do keys_assign(app, state, cmd, nil)
	if s.reset do keys_assign(app, state, cmd, model.key_default(cmd))

	menu := ui.id_child(recorder, "menu")
	if at, asked := s.context_at.?; asked && !s.recording do ui.menu_open(c, menu, ui.anchor_point(at))
	if !ui.menu_begin(c, menu, title) do return
	standard := model.key_default(cmd).? or_else {}
	if ui.menu_item(c, fmt.tprintf("Use Default (%s)", keys_shown_label(standard)), {disabled = !style.can_reset}) {
		keys_assign(app, state, cmd, standard)
	}
	if ui.menu_item(c, "Clear", {disabled = !bound}) do keys_assign(app, state, cmd, nil)
	ui.menu_end(c)
}

@(private = "file")
keys_detail :: proc(m: ^model.Model, state: Keys_Pane, cmd: model.Command) -> (string, ui.Tone) {
	if state.recording == cmd {
		#partial switch state.rejected {
		case .Refused:
			return KEYS_REFUSED, .Warning
		case .Unknown_Key:
			return KEYS_UNKNOWN, .Warning
		}
		return KEYS_RECORDING, .Muted
	}
	shown, bound := model.key_shown(m.settings, cmd).?
	if model.key_taken(m, cmd) do return fmt.tprintf("%s is in use by another app. Pick another.", keys_shown_label(shown)), .Warning
	if model.key_is_global(cmd) && !bound do return KEYS_OFF, .Muted
	return KEYS_DETAIL[cmd], .Muted
}

@(private = "file")
keys_follow :: proc(app: ^App, c: ^ui.Context, state: ^Keys_Pane, cmd: model.Command, s: ui.Recorder_Signal) {
	before := state^
	if s.recording {
		app.hotkey.recorder_build = c.build
		if state.recording != cmd do state.rejected = .None
		state.recording = cmd
		if s.rejected != .None do state.rejected = s.rejected
	} else if state.recording == cmd {
		state.recording = .None
	}
	if state^ != before do c.rebuild = true
}

@(private = "file")
keys_assign :: proc(app: ^App, state: ^Keys_Pane, cmd: model.Command, combo: Maybe(model.Key_Combo)) {
	state.asking = cmd
	state.outcome = model.keys_assign(&app.model, cmd, combo)
}

@(private = "file")
keys_questions :: proc(app: ^App, c: ^ui.Context, state: ^Keys_Pane) {
	question := ui.id(c, "question")
	spec: ui.Confirm
	switch outcome in state.outcome {
	case model.Key_Assigned:
		return
	case model.Key_Reserved:
		combo := keys_shown_label(outcome.combo)
		spec = {
			title   = "Shortcut Reserved",
			message = fmt.tprintf(outcome.owner == .Kura ? "Kura already uses %s." : "%s belongs to Windows.", combo),
			confirm = "OK",
		}
	case model.Key_Conflict:
		spec = {
			title   = "Shortcut in Use",
			message = fmt.tprintf("%s is already used by %s. Replace it?", keys_shown_label(outcome.combo), model.key_title(outcome.other)),
			confirm = "Replace",
			cancel  = "Cancel",
		}
	}
	if !ui.overlay_is_open(c, question) && ui.overlay_dismissed(c, question) == .None do ui.overlay_open(c, question)
	answer := ui.confirm(c, question, spec)
	if answer == .None do return
	if conflict, asked := state.outcome.(model.Key_Conflict); asked && answer == .Confirm do model.keys_replace(&app.model, state.asking, conflict)
	state.outcome = model.Key_Assigned{}
}
