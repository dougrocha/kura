package app_tests

import "base:runtime"
import "core:mem/virtual"
import "core:sync"
import "core:testing"
import app ".."
import "../../model"

@(private = "file")
drop_app :: proc(state: ^app.App) {
	delete(state.mailbox.items)
	delete(state.model.effects)
}

@(test)
timers_fire_in_the_order_they_are_due :: proc(t: ^testing.T) {
	timers: app.Timers
	app.timer_set(&timers, {timer = .Notice_Expiry, delay = 2}, 10)
	app.timer_set(&timers, {timer = .Startup_Wait, delay = 0.5}, 10)
	testing.expect_value(t, app.timers_next(&timers, 10), 500)

	_, early := app.timers_pop(&timers, 10.4)
	testing.expect(t, !early)
	first, first_ok := app.timers_pop(&timers, 13)
	testing.expect(t, first_ok)
	testing.expect_value(t, first, model.Timer_Fired{timer = .Startup_Wait})
	second, second_ok := app.timers_pop(&timers, 13)
	testing.expect(t, second_ok)
	testing.expect_value(t, second, model.Timer_Fired{timer = .Notice_Expiry})
	_, more := app.timers_pop(&timers, 100)
	testing.expect(t, !more)
	testing.expect_value(t, app.timers_next(&timers, 100), app.WAIT_FOREVER)
}

@(test)
setting_a_timer_again_replaces_it_and_cancel_clears_it :: proc(t: ^testing.T) {
	timers: app.Timers
	app.timer_set(&timers, {timer = .Reload_Debounce, delay = 1}, 0)
	app.timer_set(&timers, {timer = .Reload_Debounce, delay = 3}, 0)
	_, early := app.timers_pop(&timers, 2)
	testing.expect(t, !early)
	fired, ok := app.timers_pop(&timers, 3)
	testing.expect(t, ok)
	testing.expect_value(t, fired.timer, model.Timer_Id.Reload_Debounce)

	app.timer_set(&timers, {timer = .Reload_Debounce, delay = 1}, 3)
	app.timer_set(&timers, {timer = .Reload_Debounce, cancel = true}, 3)
	testing.expect_value(t, app.timers_next(&timers, 3), app.WAIT_FOREVER)
}

@(test)
a_timer_replaced_or_cancelled_in_the_tick_it_is_due_never_fires :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	defer model.destroy(&state.model)
	m := &state.model
	at :: proc(state: ^app.App, now: f64) {
		state.now = now
		app.timers_fire(state)
	}
	announce :: proc(state: ^app.App, fingerprints: ..string) {
		arena := model.new_msg_arena()
		rows := make([]model.Device_Row, len(fingerprints), virtual.arena_allocator(arena))
		for fingerprint, i in fingerprints do rows[i].fingerprint = fingerprint
		model.update(&state.model, model.Devices_Loaded{tag = {owner = .Devices, call = model.Get_Sync_Devices}, arena = arena, rows = rows}, state.now)
	}

	model.show(m, "Deleted a", .Done, 0)
	at(state, 0)
	state.now = 2
	model.show(m, "Couldn't copy b", .Error, 2)
	at(state, 2)
	testing.expect(t, m.posted != nil && m.posted.?.text == "Couldn't copy b")
	at(state, 6)
	testing.expect(t, m.posted == nil)

	state.now = 10
	announce(state, "a")
	announce(state, "a", "b")
	at(state, 10)
	state.now = 14
	announce(state, "a", "b", "c")
	at(state, 14)
	testing.expect_value(t, m.devices.joined, "c")
	model.devices_dismiss_joined(m)
	at(state, 14)
	testing.expect(t, .Joined_Expiry not_in state.timers.armed)

	state.now = 20
	model.devices_watch(m, true)
	at(state, 20)
	at(state, 25)
	testing.expect(t, .Devices_Refresh in state.timers.armed)
	state.now = 30
	model.devices_watch(m, false)
	at(state, 30)
	testing.expect(t, .Devices_Refresh not_in state.timers.armed)
}

@(test)
waits_round_up_so_a_timer_is_never_early :: proc(t: ^testing.T) {
	testing.expect_value(t, app.wait_until(1.0001, 1), 1)
	testing.expect_value(t, app.wait_until(1, 1), 0)
	testing.expect_value(t, app.wait_until(0.5, 1), 0)
	testing.expect(t, app.wait_until(1e12, 0) < app.WAIT_FOREVER)
}

@(test)
many_posts_wake_the_loop_once :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	defer {
		context.allocator = runtime.heap_allocator()
		drop_app(state)
	}
	wakes: int
	state.mailbox.wake = proc "contextless" (user: rawptr) {sync.atomic_add((^int)(user), 1)}
	state.mailbox.wake_user = &wakes
	for _ in 0 ..< 5 do app.post(state, model.Events_Poke{})
	testing.expect_value(t, wakes, 1)

	items := app.mailbox_take(&state.mailbox)
	testing.expect_value(t, len(items), 5)
	delete(items)
	app.post(state, model.Events_Poke{})
	testing.expect_value(t, wakes, 2)
}

@(test)
stopping_the_server_drops_only_what_it_still_had_to_say :: proc(t: ^testing.T) {
	mailbox: app.Mailbox
	defer delete(mailbox.items)
	append(&mailbox.items, model.Msg(model.Server_Ready{arena = model.new_msg_arena()}))
	append(&mailbox.items, model.Msg(model.Events_Open{}))
	append(&mailbox.items, model.Msg(model.Server_Exited{arena = model.new_msg_arena()}))
	append(&mailbox.items, model.Msg(model.Server_Failed{arena = model.new_msg_arena()}))
	append(&mailbox.items, model.Msg(model.Events_Poke{}))
	app.mailbox_discard_server(&mailbox)
	testing.expect_value(t, len(mailbox.items), 2)
	_, opened := mailbox.items[0].(model.Events_Open)
	_, poked := mailbox.items[1].(model.Events_Poke)
	testing.expect(t, opened && poked)
}

@(test)
a_tick_arms_a_timer_sleeps_until_it_and_fires_it :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	defer drop_app(state)
	model.emit(&state.model, model.Fx_Timer{timer = .Notice_Expiry, delay = 4})
	armed := app.tick(state, 100)
	testing.expect_value(t, armed.wait_ms, 4000)
	testing.expect_value(t, len(state.model.effects), 0)
	testing.expect(t, !armed.presented)

	revision := state.model.revision
	fired := app.tick(state, 104)
	testing.expect_value(t, fired.wait_ms, app.WAIT_FOREVER)
	testing.expect(t, state.model.revision > revision)
}

@(test)
a_tick_inside_a_tick_does_nothing :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	state.ticking = true
	step := app.tick(state, 5)
	testing.expect_value(t, step.wait_ms, app.WAIT_FOREVER)
	testing.expect_value(t, state.stats.ticks, 0)
	testing.expect_value(t, state.now, 0)
}

@(test)
closing_the_window_quits_unless_the_tray_can_bring_it_back :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	defer drop_app(state)
	state.model.settings = model.settings_default()
	expect_close(t, state, .Quit)
	state.tray_visible = true
	expect_close(t, state, .Hide_Main)
	state.model.settings.minimize_to_tray_on_quit = false
	expect_close(t, state, .Quit)
}

@(private = "file")
expect_close :: proc(t: ^testing.T, state: ^app.App, want: model.Window_Action, loc := #caller_location) {
	app.host_request_close(state, &state.hosts[.Main])
	testing.expect_value(t, len(state.model.effects), 1, loc)
	testing.expect_value(t, state.model.effects[0].(model.Fx_Window).action, want, loc)
	clear(&state.model.effects)
}

@(test)
quit_and_relaunch_end_the_loop :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	defer drop_app(state)
	model.command(&state.model, .Quit, 0)
	app.effects_run(state)
	testing.expect(t, state.quit && !state.relaunch)
	state.quit = false
	model.emit(&state.model, model.Fx_Window{action = .Relaunch})
	app.effects_run(state)
	testing.expect(t, state.quit && state.relaunch)
}

@(test)
image_counts_read_like_the_mac_app :: proc(t: ^testing.T) {
	testing.expect_value(t, app.image_count(0), "0 images")
	testing.expect_value(t, app.image_count(1), "1 image")
	testing.expect_value(t, app.image_count(999), "999 images")
	testing.expect_value(t, app.image_count(1000), "1,000 images")
	testing.expect_value(t, app.image_count(1234567), "1,234,567 images")
}

@(test)
the_sidebar_counts_images_only_once_they_have_loaded :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	defer model.destroy(&state.model)
	m := &state.model
	testing.expect_value(t, app.library_counts(m), "Starting…")
	m.library.connection = model.Ready{}
	testing.expect_value(t, app.library_counts(m), "Starting…")
	m.library.has_library = true
	testing.expect_value(t, app.library_counts(m), "0 images")
}
