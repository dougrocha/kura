package app

import "veil:platform"

STALLED_WAIT_MS :: 16

run :: proc(app: ^App) {
	for !app.quit do run_once(app)
}

run_once :: proc(app: ^App, longest_wait: u32 = WAIT_FOREVER) {
	if platform.pump(&app.platform) do app.quit = true
	step := tick(app, platform.now())
	if app.quit || drag_run(app) do return
	platform.wait(&app.platform, min(step.wait_ms, longest_wait))
}

tick_from_window :: proc(user: rawptr) {
	tick((^App)(user), platform.now())
}

tick :: proc(app: ^App, now: f64) -> (step: Step) {
	if app.ticking do return {wait_ms = WAIT_FOREVER}
	app.ticking = true
	defer app.ticking = false
	app.now = now
	app.stats.ticks += 1

	mailbox_drain(app)
	handover_take(app)
	quick_pick_update(app)
	timers_fire(app)
	media_update(app)
	for &host in app.hosts {
		if !host_is_open(&host) do continue
		host_take_window_events(app, &host)
		if app.quit do break
		if !host_wants_frame(app, &host) do continue
		step.presented |= host_frame(app, &host)
		step.animating |= host.animating
	}
	effects_run(app)
	hotkey_settle(app)
	updater_settle(app)
	add_settle(app)

	step.wait_ms = min(timers_next(&app.timers, now), media_wait(app), quick_pick_wait(app))
	for &host in app.hosts do step.wait_ms = min(step.wait_ms, host_wait(app, &host))
	free_all(context.temp_allocator)
	return
}
