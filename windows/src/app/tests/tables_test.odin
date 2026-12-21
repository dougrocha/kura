package app_tests

import "core:testing"
import app ".."
import "../../model"
import "../../net"

@(test)
effects_reach_their_handlers :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	defer app.settings_effects_close(state)
	state.background = true
	state.now = 10
	testing.expect(t, net.client_init(&state.net, {post = app.post, user = state, workers = 1}))
	defer net.client_destroy(&state.net)
	app.run_effect(state, model.Fx_Http{args = model.Get_Images{}})
	replies := app.mailbox_take(&state.mailbox)
	defer delete(replies)
	failed := replies[0].(model.Request_Failed)
	testing.expect_value(t, failed.error.code, "unreachable")
	net.reply_free(failed.arena)
	app.run_effect(state, model.Fx_Window{action = .Quit})
	testing.expect(t, state.quit)
	testing.expect(t, !state.relaunch)
	app.run_effect(state, model.Fx_Timer{timer = .Notice_Expiry, delay = 2})
	testing.expect_value(t, app.timers_next(&state.timers, 10), 2000)
	app.run_effect(state, model.Fx_Tray{visible = true})
	testing.expect(t, !state.tray_visible)
	app.run_effect(state, model.Fx_Events{follow = false})
	testing.expect(t, !state.net.events.following)
	app.run_effect(state, model.Fx_Open{target = "C:\\Kura"})
	testing.expect_value(t, state.opened_target, "C:\\Kura")
	app.run_effect(state, model.Fx_Hotkey{combo = model.key_combo('K', {.Ctrl})})
	testing.expect_value(t, state.hotkey.wanted, Maybe(model.Key_Combo)(model.key_combo('K', {.Ctrl})))
}

@(test)
a_script_without_a_sandbox_never_opens :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	state.options.harness = "smoke.kscript"
	testing.expect_value(t, app.start(state), app.EXIT_USAGE)
}
