package app

import "core:math"
import "../model"

WAIT_FOREVER :: max(u32)

timer_set :: proc(t: ^Timers, fx: model.Fx_Timer, now: f64) {
	if fx.cancel {
		t.armed -= {fx.timer}
		return
	}
	t.armed += {fx.timer}
	t.due[fx.timer] = now + fx.delay
}

timers_pop :: proc(t: ^Timers, now: f64) -> (fired: model.Timer_Fired, ok: bool) {
	first := max(f64)
	for id in t.armed {
		if t.due[id] > now || t.due[id] >= first do continue
		first = t.due[id]
		fired.timer = id
		ok = true
	}
	if ok do t.armed -= {fired.timer}
	return
}

timers_next :: proc(t: ^Timers, now: f64) -> u32 {
	wait := WAIT_FOREVER
	for id in t.armed do wait = min(wait, wait_until(t.due[id], now))
	return wait
}

timers_fire :: proc(app: ^App) {
	effects_run(app)
	for fired in timers_pop(&app.timers, app.now) {
		model.update(&app.model, fired, app.now)
		effects_run(app)
	}
}

wait_until :: proc(at, now: f64) -> u32 {
	if at <= now do return 0
	return u32(min(math.ceil((at - now) * 1000), f64(WAIT_FOREVER - 1)))
}
