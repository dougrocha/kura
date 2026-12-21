package model

UPDATE_INTERVAL :: 15 * 60.0

UPDATE_ONLINE_INTERVAL :: 4 * 60 * 60.0

UPDATE_LOOK_GAP :: 30.0

UPDATE_SETTLE :: 10.0

UPDATED :: "Kura was updated"

CHECKING :: "Checking for updates…"

UP_TO_DATE :: "Kura is up to date"

updates_start :: proc(m: ^Model, now: f64, online := false) {
	m.update_looked_at = now
	m.update_online = online
	emit(m, Fx_Timer{timer = .Update_Check, delay = UPDATE_INTERVAL})
	if online do updates_check_unasked(m, now)
}

updates_look :: proc(m: ^Model, now: f64) {
	if now - m.update_looked_at < UPDATE_LOOK_GAP do return
	updates_check_unasked(m, now)
}

updates_ask :: proc(m: ^Model, now: f64) {
	m.update_hidden = false
	if m.update_ready do return
	m.update_asked = true
	if m.update_online do show(m, CHECKING, .Progress, now)
	emit(m, Fx_Check_Updates{online = m.update_online})
}

updates_can_install_unseen :: proc(m: ^Model, now: f64) -> bool {
	if !m.update_ready || m.settings.updates != .Automatically do return false
	if now - m.update_found_at < UPDATE_SETTLE do return false
	return pending_adds(m) == 0 && m.captions.progress == nil
}

on_update_checked :: proc(m: ^Model, checked: Update_Checked, now: f64) {
	m.update_looked_at = now
	asked := m.update_asked
	if asked && m.update_online && !checked.online && !checked.found {
		emit(m, Fx_Check_Updates{online = true})
		return
	}
	m.update_asked = false
	if posted, showing := m.posted.?; showing && posted.text == CHECKING do dismiss_notice(m)
	if checked.reached do m.update_reached_at = now
	if checked.problem == "" && checked.online == m.update_online do m.update_checked_at = now
	if m.update_ready do return
	if checked.found {
		m.update_ready = true
		m.update_hidden = false
		m.update_found_at = now
		emit(m, Fx_Timer{timer = .Update_Check, delay = UPDATE_SETTLE})
	} else if asked && checked.problem != "" {
		show(m, checked.problem, .Error, now)
	} else if asked {
		show(m, UP_TO_DATE, .Done, now)
	}
}

update_check_due :: proc(m: ^Model, now: f64) {
	if m.update_ready do return
	emit(m, Fx_Timer{timer = .Update_Check, delay = UPDATE_INTERVAL})
	updates_check_unasked(m, now)
}

@(private = "file")
updates_check_unasked :: proc(m: ^Model, now: f64) {
	if m.update_ready || m.settings.updates != .Automatically do return
	due := m.update_reached_at == 0 || now - m.update_reached_at >= UPDATE_ONLINE_INTERVAL
	emit(m, Fx_Check_Updates{online = m.update_online && due})
}
