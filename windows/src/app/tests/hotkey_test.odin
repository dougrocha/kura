package app_tests

import win "core:sys/windows"
import "core:testing"
import app ".."
import "../../model"
import "../../shell"
import "veil:input"
import "veil:ui"

@(private = "file")
Fake :: struct {
	using state: app.App,
	held:        Maybe(shell.Hotkey_Keys),
	registered:  int,
	released:    int,
}

@(private = "file")
fake_new :: proc() -> ^Fake {
	f := new(Fake)
	f.model.settings = model.settings_default()
	f.hotkey.shell = {
		register = proc(user: rawptr, hwnd: win.HWND, keys: shell.Hotkey_Keys) -> win.System_Error {
			f := (^Fake)(user)
			f.registered += 1
			f.held = keys
			return .SUCCESS
		},
		unregister = proc(user: rawptr, hwnd: win.HWND) {
			f := (^Fake)(user)
			f.released += 1
			f.held = nil
		},
	}
	return f
}

@(private = "file")
fake_drop :: proc(f: ^Fake) {
	app.hotkey_close(f)
	delete(f.mailbox.items)
	delete(f.model.effects)
	free(f)
}

@(private = "file")
enable :: proc(f: ^Fake) {
	next := f.model.settings
	next.quick_pick_enabled = true
	model.settings_update(&f.model, next)
	settle(f)
}

@(private = "file")
settle :: proc(f: ^Fake) {
	for effect in f.model.effects {
		if fx, ok := effect.(model.Fx_Hotkey); ok do app.hotkey_effect(f, fx)
	}
	clear(&f.model.effects)
	app.hotkey_settle(f)
	app.mailbox_drain(f)
}

@(private = "file")
CTRL_ALT_K :: shell.Hotkey_Keys{'K', {.Ctrl, .Alt}}

@(test)
quick_pick_registers_its_shortcut_and_lets_go_when_cleared :: proc(t: ^testing.T) {
	f := fake_new()
	defer fake_drop(f)
	app.hotkey_settle(f)
	testing.expect_value(t, f.registered, 0)
	enable(f)
	testing.expect_value(t, f.held, Maybe(shell.Hotkey_Keys)(CTRL_ALT_K))
	testing.expect(t, !f.model.hotkey_taken)

	model.keys_assign(&f.model, .Quick_Pick, model.key_combo('J', {.Ctrl, .Shift}))
	settle(f)
	testing.expect_value(t, f.held, Maybe(shell.Hotkey_Keys)(shell.Hotkey_Keys{'J', {.Ctrl, .Shift}}))
	testing.expect_value(t, f.released, 1)

	model.keys_assign(&f.model, .Quick_Pick, nil)
	settle(f)
	testing.expect_value(t, f.held, nil)
}

@(test)
a_background_run_never_asks_windows_for_a_hotkey :: proc(t: ^testing.T) {
	f := fake_new()
	defer fake_drop(f)
	f.hotkey.shell = {}
	f.background = true
	app.hotkey_pretend_rival(f, model.key_combo('K', {.Ctrl, .Alt}))
	enable(f)
	testing.expect(t, f.model.hotkey_taken)
	testing.expect(t, f.hotkey.key.shell.register != shell.hotkey_register)

	app.hotkey_pretend_rival(f, nil)
	settle(f)
	testing.expect(t, !f.model.hotkey_taken)
}

@(test)
recording_lets_go_of_the_hotkey_until_the_pane_is_gone :: proc(t: ^testing.T) {
	f := fake_new()
	defer fake_drop(f)
	host := &f.hosts[.Main]
	host.canvas = {
		open    = true,
		visible = true,
		size    = {900, 600},
	}
	enable(f)
	host.gui.build = 7
	f.hotkey.recorder_build = 7
	settle(f)
	testing.expect_value(t, f.held, nil)
	settle(f)
	testing.expect_value(t, f.registered, 1)

	host.gui.build = 8
	settle(f)
	testing.expect_value(t, f.held, Maybe(shell.Hotkey_Keys)(CTRL_ALT_K))

	f.hotkey.recorder_build = 8
	settle(f)
	testing.expect_value(t, f.held, nil)
	host.canvas.visible = false
	settle(f)
	testing.expect_value(t, f.held, Maybe(shell.Hotkey_Keys)(CTRL_ALT_K))
}

@(test)
closing_the_app_releases_the_hotkey_for_good :: proc(t: ^testing.T) {
	f := fake_new()
	enable(f)
	app.app_close(f)
	testing.expect_value(t, f.held, nil)
	f.hotkey.stale = true
	app.hotkey_settle(f)
	testing.expect_value(t, f.registered, 1)
	delete(f.mailbox.items)
	free(f)
}

@(test)
the_hotkey_opens_quick_pick :: proc(t: ^testing.T) {
	f := fake_new()
	defer fake_drop(f)
	enable(f)
	win.SendMessageW(f.hotkey.key.hwnd, win.WM_HOTKEY, shell.HOTKEY_ID + 1, 0)
	testing.expect_value(t, len(f.model.effects), 0)
	win.SendMessageW(f.hotkey.key.hwnd, win.WM_HOTKEY, shell.HOTKEY_ID, 0)
	opened := false
	for effect in f.model.effects {
		if fx, ok := effect.(model.Fx_Window); ok && fx.action == .Show_Quick_Pick do opened = true
	}
	testing.expect(t, opened)
	model.launcher_destroy(&f.model)
}

@(test)
a_global_shortcut_never_takes_delete_or_insert_from_other_apps :: proc(t: ^testing.T) {
	testing.expect_value(t, app.keys_judge({key = .Delete}), ui.Recorder_Answer.Record)
	testing.expect_value(t, app.keys_judge_global({key = .Delete}), ui.Recorder_Answer.Clear)
	testing.expect_value(t, app.keys_judge_global({.Delete, {.Shift}}), ui.Recorder_Answer.Reject)
	testing.expect_value(t, app.keys_judge_global({key = .Insert}), ui.Recorder_Answer.Reject)
	testing.expect_value(t, app.keys_judge_global({.Insert, {.Ctrl}}), ui.Recorder_Answer.Record)
	testing.expect_value(t, app.keys_judge_global({key = .F9}), ui.Recorder_Answer.Record)
	testing.expect_value(t, app.keys_judge_global({key = .Escape}), ui.Recorder_Answer.Cancel)
	testing.expect_value(t, app.keys_judge_global({key = .Backspace}), ui.Recorder_Answer.Clear)
	testing.expect_value(t, app.keys_judge_global({key = .K}), ui.Recorder_Answer.Reject)
}

@(test)
shortcuts_survive_the_way_to_veil_and_back :: proc(t: ^testing.T) {
	for mods in ([?]model.Modifiers{{}, {.Ctrl}, {.Ctrl, .Alt}, {.Shift, .Win}, {.Ctrl, .Alt, .Shift, .Win}}) {
		combo := model.key_combo('K', mods)
		shown := app.key_combo_shown(combo)
		testing.expect_value(t, shown.key, input.Key.K)
		testing.expect_value(t, app.key_combo_from(shown.key, shown.mods), combo)
	}
}
