package app_tests

import "core:testing"
import app ".."
import "../../model"
import "veil:draw"
import "veil:input"
import "veil:ui"

@(private = "file")
Rig :: struct {
	state:   app.App,
	c:       ui.Context,
	list:    draw.List,
	theme:   ui.Theme,
	field:   bool,
	overlay: bool,
	now:     f64,
}

@(private = "file")
MENU :: ui.Id(77)

@(private = "file")
rig_open :: proc(r: ^Rig) {
	ui.init(&r.c, nil)
	r.theme = ui.theme_make(true)
	r.state.model.settings = model.settings_default()
	r.now = 10
	rig_frame(r, nil)
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	ui.destroy(&r.c)
	draw.list_destroy(&r.list)
	delete(r.state.model.effects)
}

@(private = "file")
rig_frame :: proc(r: ^Rig, events: []input.Event) {
	frame := ui.Frame_In {
		events        = events,
		size          = {400, 300},
		scale         = 1,
		now           = r.now,
		window_active = true,
		theme         = &r.theme,
	}
	ui.begin(&r.c, frame, &r.list)
	if r.field {
		field := ui.box(&r.c, ui.id(&r.c, "field"), {.Focusable, .Text_Input})
		field.width, field.height = ui.dip(100), ui.dip(20)
		ui.focus(&r.c, field.id)
	}
	if r.overlay {
		if ui.overlay_begin(&r.c, MENU, {dismiss = {.Outside}}) != nil do ui.overlay_end(&r.c)
	}
	app.shortcuts_route(&r.state, &r.c, events)
	ui.end(&r.c)
	r.now += 0.016
}

@(private = "file")
rig_presses :: proc(r: ^Rig, key: input.Key, mods: input.Mods, repeat := false) -> int {
	rig_frame(r, nil)
	clear(&r.state.model.effects)
	rig_frame(r, {input.Key_Event{key = key, mods = mods, down = true, repeat = repeat}})
	return len(r.state.model.effects)
}

@(test)
fixed_and_chosen_shortcuts_name_their_command :: proc(t: ^testing.T) {
	settings := model.settings_default()
	command :: proc(settings: model.Settings, key: input.Key, mods: input.Mods) -> model.Command {
		return app.shortcut_command(settings, app.key_combo_from(key, mods))
	}
	testing.expect_value(t, command(settings, .C, {.Ctrl}), model.Command.Copy)
	testing.expect_value(t, command(settings, .V, {.Ctrl}), model.Command.Add_From_Clipboard)
	testing.expect_value(t, command(settings, .Comma, {.Ctrl}), model.Command.Open_Settings)
	testing.expect_value(t, command(settings, .F, {.Ctrl}), model.Command.Find)
	testing.expect_value(t, command(settings, .F, {.Ctrl, .Shift}), model.Command.None)
	testing.expect_value(t, command(settings, .C, {}), model.Command.None)

	settings.keys[.Find] = model.key_combo(u16(input.Key.K), {.Alt, .Shift})
	testing.expect_value(t, command(settings, .F, {.Ctrl}), model.Command.None)
	testing.expect_value(t, command(settings, .K, {.Alt, .Shift}), model.Command.Find)
	testing.expect_value(t, command(settings, .K, {.Ctrl, .Win}), model.Command.None)
}

@(test)
shortcuts_run_unless_a_field_or_an_overlay_owns_the_key :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	testing.expect_value(t, rig_presses(&r, .F, {.Ctrl}), 1)
	testing.expect_value(t, r.state.model.effects[0].(model.Fx_Window).action, model.Window_Action.Focus_Search)
	testing.expect_value(t, rig_presses(&r, .F, {.Ctrl}, repeat = true), 0)

	r.state.model.settings.keys[.Find] = model.key_combo(u16(input.Key.Delete))
	testing.expect_value(t, rig_presses(&r, .Delete, {}), 1)
	r.field = true
	testing.expect_value(t, rig_presses(&r, .Delete, {}), 0)
	r.state.model.settings.keys[.Find] = model.key_combo(u16(input.Key.F), {.Ctrl})
	testing.expect_value(t, rig_presses(&r, .F, {.Ctrl}), 1)

	r.field = false
	r.overlay = true
	ui.overlay_open(&r.c, MENU)
	testing.expect_value(t, rig_presses(&r, .F, {.Ctrl}), 0)
}

@(test)
a_press_on_the_title_bar_closes_an_open_menu :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	r.overlay = true
	ui.overlay_open(&r.c, MENU)
	rig_frame(&r, nil)
	testing.expect(t, ui.overlay_is_open(&r.c, MENU))
	rig_frame(&r, {app.PRESS_OUTSIDE, input.Mouse_Leave{}})
	testing.expect(t, !ui.overlay_is_open(&r.c, MENU))
	testing.expect_value(t, len(r.c.overlays), 0)
}

@(test)
ctrl_v_asks_for_what_is_on_the_clipboard :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	testing.expect_value(t, rig_presses(&r, .V, {.Ctrl}), 1)
	_, reads := r.state.model.effects[0].(model.Fx_Clipboard_Read)
	testing.expect(t, reads)
	testing.expect_value(t, rig_presses(&r, .V, {.Ctrl}, repeat = true), 0)
	testing.expect_value(t, rig_presses(&r, .V, {.Ctrl, .Shift}), 0)
}
