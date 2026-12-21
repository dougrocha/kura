package model_tests

import "core:testing"
import model ".."

@(private = "file")
saving :: proc(m: ^model.Model, target: model.Persist_Target, failure: model.Save_Failure) {
	model.update(m, model.Save_Settled{target = target, failure = failure}, 0)
}

@(private = "file")
told :: proc(m: ^model.Model) -> string {
	shown, _ := model.notice(m, 1e6).?
	return shown.text
}

@(test)
a_failed_save_stays_on_screen_until_that_save_works :: proc(t: ^testing.T) {
	m: model.Model
	defer delete(m.effects)
	testing.expect_value(t, told(&m), "")
	saving(&m, .Usage, .Refused)
	testing.expect_value(t, told(&m), "Can't save Kura's data")
	saving(&m, .Settings, .Refused)
	testing.expect_value(t, told(&m), "Can't save your settings")
	saving(&m, .Settings, .Disk_Full)
	testing.expect_value(t, told(&m), "Can't save settings, the disk is full")
	m.update_ready = true
	saving(&m, .Snapshot, .None)
	testing.expect_value(t, told(&m), "Can't save settings, the disk is full")
	saving(&m, .Settings, .None)
	testing.expect_value(t, told(&m), "Can't save Kura's data")
	saving(&m, .Usage, .None)
	testing.expect_value(t, told(&m), model.UPDATED)
}

@(test)
try_again_saves_only_what_failed :: proc(t: ^testing.T) {
	m: model.Model
	defer delete(m.effects)
	saving(&m, .Settings, .Disk_Full)
	saving(&m, .Snapshot, .Disk_Full)
	model.command(&m, .Save_Again, 0)
	testing.expect_value(t, told(&m), "")
	testing.expect_value(t, len(m.effects), 2)
	testing.expect_value(t, m.effects[0].(model.Fx_Persist).target, model.Persist_Target.Settings)
	testing.expect_value(t, m.effects[1].(model.Fx_Persist).target, model.Persist_Target.Snapshot)
}

@(test)
acting_on_a_lasting_notice_keeps_the_update_notice :: proc(t: ^testing.T) {
	m: model.Model
	defer delete(m.effects)
	m.update_ready = true
	saving(&m, .Settings, .Disk_Full)
	shown, _ := model.notice(&m, 0).?
	model.notice_act(&m, shown, 0)
	testing.expect(t, !m.update_hidden)
	testing.expect_value(t, told(&m), model.UPDATED)
}

@(test)
acting_on_a_posted_notice_takes_it_down :: proc(t: ^testing.T) {
	m: model.Model
	defer delete(m.effects)
	model.show(&m, "Can't reach Kura", .Error, 0, "Try Again", .Reload)
	shown, _ := model.notice(&m, 1).?
	model.notice_act(&m, shown, 1)
	testing.expect(t, m.posted == nil)
}

@(test)
a_paired_device_is_told_in_the_notice_bar :: proc(t: ^testing.T) {
	m: model.Model
	defer delete(m.effects)
	rows := []model.Device_Row{{name = "Studio", fingerprint = "c", trust = {.Paired}}}
	m.devices.rows = rows
	m.devices.joined = "c"
	testing.expect_value(t, told(&m), "Paired with Studio")
}
