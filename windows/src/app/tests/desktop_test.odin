package app_tests

import win "core:sys/windows"
import "core:testing"
import app ".."
import "../../model"
import "../../shell"
import "veil:platform"

@(private = "file")
LINK :: "kura://pair?address=100.64.0.7:7879&key=abc"

@(private = "file")
drop_app :: proc(state: ^app.App) {
	app.instance_close(state)
	model.devices_destroy(&state.model)
	delete(state.model.effects)
	free(state)
}

@(private = "file")
window_actions :: proc(state: ^app.App) -> []model.Window_Action {
	out := make([dynamic]model.Window_Action, context.temp_allocator)
	for effect in state.model.effects {
		if fx, ok := effect.(model.Fx_Window); ok do append(&out, fx.action)
	}
	return out[:]
}

@(private = "file")
expect_actions :: proc(t: ^testing.T, state: ^app.App, want: ..model.Window_Action, loc := #caller_location) {
	got := window_actions(state)
	testing.expect_value(t, len(got), len(want), loc)
	for action, i in want do if i < len(got) do testing.expect_value(t, got[i], action, loc)
	clear(&state.model.effects)
}

@(test)
a_link_waits_for_the_server_and_then_asks_before_pairing :: proc(t: ^testing.T) {
	state := new(app.App)
	defer drop_app(state)
	testing.expect(t, app.handover_received(state, {show = true, links = {LINK}}))
	app.handover_take(state)
	expect_actions(t, state, .Show_Main)
	testing.expect_value(t, state.model.devices.join.phase, model.Join_Phase.Idle)

	state.model.library.connection = model.Ready{sync = model.Sync_Control{}}
	app.handover_take(state)
	expect_actions(t, state)
	testing.expect_value(t, state.model.devices.join.phase, model.Join_Phase.Asking)
	testing.expect_value(t, state.model.devices.join.target, LINK)
	testing.expect_value(t, len(state.handed.links), 0)
}

@(test)
a_quitting_app_turns_a_second_launch_away :: proc(t: ^testing.T) {
	state := new(app.App)
	defer drop_app(state)
	state.quit = true
	testing.expect(t, !app.handover_received(state, {show = true, links = {LINK}}))
	testing.expect(t, !state.handed.show && len(state.handed.links) == 0)
}

@(test)
a_tray_start_hides_only_behind_an_icon_and_never_with_a_link :: proc(t: ^testing.T) {
	state := new(app.App)
	defer drop_app(state)
	state.tray_visible = true
	testing.expect(t, !app.starts_hidden(state))
	state.options.tray = true
	testing.expect(t, app.starts_hidden(state))
	app.handover_received(state, {links = {LINK}})
	testing.expect(t, !app.starts_hidden(state))
	app.instance_close(state)
	state.tray_visible = false
	testing.expect(t, !app.starts_hidden(state))
}

@(test)
a_background_run_leaves_the_tray_alone :: proc(t: ^testing.T) {
	state := new(app.App)
	defer drop_app(state)
	state.background = true
	app.tray_effect(state, model.Fx_Tray{visible = true})
	testing.expect(t, !state.tray_visible && state.tray.hwnd == nil)
}

@(test)
tray_choices_become_commands :: proc(t: ^testing.T) {
	state := new(app.App)
	defer drop_app(state)
	state.model.settings = model.settings_default()
	app.tray_event(state, .Toggle)
	expect_actions(t, state, .Toggle_Main)
	app.tray_event(state, .Show)
	expect_actions(t, state, .Show_Main)
	app.tray_event(state, .Settings)
	testing.expect(t, state.model.popups.settings_open)
	expect_actions(t, state, .Show_Main)
	app.tray_event(state, .Quit)
	expect_actions(t, state, .Quit)
	app.tray_event(state, .Start_With_Windows)
	testing.expect(t, state.model.settings.start_with_windows)
	autostart, ok := state.model.effects[0].(model.Fx_Autostart)
	testing.expect(t, ok && autostart.enabled)
}

@(private = "file", thread_local)
asked: [dynamic]win.NOTIFYICONDATAW

@(test)
news_from_quick_pick_goes_to_the_notification_area_or_the_window :: proc(t: ^testing.T) {
	state := new(app.App)
	defer drop_app(state)
	defer delete(asked)
	defer model.release_posted(&state.model)
	news := model.Fx_Notify{text = model.PASTE_BLOCKED, kind = .Error}
	state.tray_shell = shell.TRAY_SHELL
	state.tray_shell.notify = proc(message: u32, data: ^win.NOTIFYICONDATAW) -> bool {
		if message == win.NIM_MODIFY do append(&asked, data^)
		return true
	}
	app.notify_effect(state, news)
	testing.expect_value(t, len(asked), 1)
	told := asked[0]
	text, _ := win.wstring_to_utf8(cstring16(&told.szInfo[0]), -1, context.temp_allocator)
	testing.expect_value(t, text, model.PASTE_BLOCKED)
	testing.expect(t, told.uFlags & win.NIF_INFO != 0 && state.tray.data.uFlags & win.NIF_INFO == 0)
	testing.expect(t, state.tray.hwnd != nil && !state.tray_visible)
	win.SendMessageW(state.tray.hwnd, win.WM_TIMER, 3, 0)
	testing.expect(t, state.tray.hwnd == nil)

	app.tray_effect(state, model.Fx_Tray{visible = true})
	app.notify_effect(state, news)
	win.SendMessageW(state.tray.hwnd, win.WM_TIMER, 3, 0)
	testing.expect(t, state.tray.hwnd != nil && state.tray_visible)
	app.tray_close(state)
	testing.expect(t, state.model.posted == nil)

	state.tray_shell.notify = proc(message: u32, data: ^win.NOTIFYICONDATAW) -> bool {return false}
	app.notify_effect(state, news)
	testing.expect_value(t, state.model.posted.?.text, model.PASTE_BLOCKED)
	testing.expect(t, state.tray.hwnd == nil)
}

@(private = "file")
refused: int

@(test)
an_icon_that_never_arrives_brings_the_window_back :: proc(t: ^testing.T) {
	state := new(app.App)
	defer drop_app(state)
	window: platform.Window
	state.hosts[.Main].window = &window
	state.tray_shell = shell.TRAY_SHELL
	state.tray_shell.notify = proc(message: u32, data: ^win.NOTIFYICONDATAW) -> bool {
		refused += 1
		return false
	}
	app.tray_effect(state, model.Fx_Tray{visible = true})
	testing.expect(t, state.tray_visible)
	for _ in 0 ..< shell.TRAY_RETRIES do win.SendMessageW(state.tray.hwnd, win.WM_TIMER, 1, 0)
	expect_actions(t, state, .Show_Main)
	testing.expect(t, refused >= shell.TRAY_RETRIES)
	app.tray_close(state)
	testing.expect(t, !state.tray_visible)
	state.hosts[.Main].window = nil
}
