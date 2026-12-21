package model_tests

import "core:testing"
import model ".."

@(private = "file")
updates_open :: proc() -> ^Lab {
	lab := lab_open()
	lab.m.settings = model.settings_default()
	lab.now = 100
	model.updates_start(&lab.m, lab.now)
	return lab
}

@(private = "file")
checks :: proc(effects: []model.Effect) -> (count: int) {
	for effect in effects {
		if _, ok := effect.(model.Fx_Check_Updates); ok do count += 1
	}
	return
}

@(private = "file")
notice_now :: proc(lab: ^Lab) -> model.Notice {
	return model.notice(&lab.m, lab.now).? or_else {}
}

@(private = "file")
went_online :: proc(lab: ^Lab) -> bool {
	for effect in take(lab) {
		if check, ok := effect.(model.Fx_Check_Updates); ok do return check.online
	}
	return false
}

@(test)
an_online_build_asks_at_start_and_every_few_hours :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	lab.m.settings = model.settings_default()
	lab.now = 100
	model.updates_start(&lab.m, lab.now, online = true)
	testing.expect(t, went_online(lab))
	send(lab, model.Update_Checked{online = true, problem = "offline"})
	testing.expect_value(t, notice_now(lab).text, "")
	testing.expect_value(t, lab.m.update_checked_at, 0)

	lab.now += 900
	send(lab, model.Timer_Fired{timer = .Update_Check})
	testing.expect(t, went_online(lab), "a failed look is tried again")
	send(lab, model.Update_Checked{online = true, reached = true})
	testing.expect_value(t, lab.m.update_checked_at, lab.now)
	send(lab, model.Timer_Fired{timer = .Update_Check})
	testing.expect(t, !went_online(lab))
	lab.now += model.UPDATE_ONLINE_INTERVAL
	send(lab, model.Timer_Fired{timer = .Update_Check})
	testing.expect(t, went_online(lab))

	lab.m.settings.updates = .Never
	model.updates_start(&lab.m, lab.now, online = true)
	testing.expect(t, !went_online(lab))
}

@(test)
an_asked_check_goes_online_and_says_what_went_wrong :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	lab.m.settings = model.settings_default()
	model.updates_start(&lab.m, lab.now, online = true)
	take(lab)
	run(lab, .Check_For_Updates)
	testing.expect(t, went_online(lab))
	testing.expect_value(t, notice_now(lab).text, model.CHECKING)
	send(lab, model.Update_Checked{})
	testing.expect(t, went_online(lab), "a look at the files alone doesn't answer")
	send(lab, model.Update_Checked{online = true, problem = "no network"})
	testing.expect_value(t, notice_now(lab).text, "no network")
	run(lab, .Check_For_Updates)
	send(lab, model.Update_Checked{online = true, reached = true, found = true})
	testing.expect_value(t, notice_now(lab).text, model.UPDATED)
}

@(test)
updates_are_looked_for_every_quarter_hour_until_one_is_found :: proc(t: ^testing.T) {
	lab := updates_open()
	defer lab_close(lab)
	armed, _ := timer(take(lab), .Update_Check)
	testing.expect_value(t, armed.delay, 900)
	testing.expect_value(t, lab.m.update_checked_at, 0)

	lab.now += 900
	send(lab, model.Timer_Fired{timer = .Update_Check})
	effects := take(lab)
	again, _ := timer(effects, .Update_Check)
	testing.expect_value(t, again.delay, 900)
	testing.expect_value(t, checks(effects), 1)
	send(lab, model.Update_Checked{found = false})
	testing.expect_value(t, notice_now(lab).text, "")
	testing.expect_value(t, lab.m.update_checked_at, lab.now)

	send(lab, model.Update_Checked{found = true})
	take(lab)
	send(lab, model.Timer_Fired{timer = .Update_Check})
	_, armed_again := timer(take(lab), .Update_Check)
	testing.expect(t, !armed_again)
}

@(test)
never_leaves_the_files_alone_but_still_answers_when_asked :: proc(t: ^testing.T) {
	lab := updates_open()
	defer lab_close(lab)
	lab.m.settings.updates = .Never
	take(lab)
	lab.now += 900
	send(lab, model.Timer_Fired{timer = .Update_Check})
	model.updates_look(&lab.m, lab.now)
	testing.expect_value(t, checks(take(lab)), 0)

	run(lab, .Check_For_Updates)
	testing.expect_value(t, checks(take(lab)), 1)
	send(lab, model.Update_Checked{found = false})
	testing.expect_value(t, notice_now(lab).text, model.UP_TO_DATE)
}

@(test)
coming_back_to_the_window_looks_again_but_not_every_time :: proc(t: ^testing.T) {
	lab := updates_open()
	defer lab_close(lab)
	take(lab)
	model.updates_look(&lab.m, lab.now + 29)
	testing.expect_value(t, checks(take(lab)), 0)
	model.updates_look(&lab.m, lab.now + 30)
	testing.expect_value(t, checks(take(lab)), 1)
}

@(test)
the_update_notice_stays_until_it_is_dismissed_or_relaunches :: proc(t: ^testing.T) {
	lab := updates_open()
	defer lab_close(lab)
	send(lab, model.Update_Checked{found = true})
	lab.now += 3600
	shown := notice_now(lab)
	testing.expect_value(t, shown.text, model.UPDATED)
	testing.expect_value(t, shown.action_title, "Relaunch")

	model.show(&lab.m, "Copied cat", .Done, lab.now)
	testing.expect_value(t, notice_now(lab).text, "Copied cat")
	run(lab, .Dismiss_Notice)
	testing.expect_value(t, notice_now(lab).text, model.UPDATED)

	take(lab)
	run(lab, shown.action)
	effects := take(lab)
	testing.expect_value(t, len(effects), 1)
	testing.expect_value(t, effects[0].(model.Fx_Window).action, model.Window_Action.Relaunch)

	run(lab, .Dismiss_Notice)
	testing.expect_value(t, notice_now(lab).text, "")
	run(lab, .Check_For_Updates)
	testing.expect_value(t, notice_now(lab).text, model.UPDATED)
}

@(test)
an_update_goes_in_unseen_only_when_nothing_is_lost_by_it :: proc(t: ^testing.T) {
	lab := updates_open()
	defer lab_close(lab)
	testing.expect(t, !model.updates_can_install_unseen(&lab.m, lab.now + 3600))
	send(lab, model.Update_Checked{found = true})
	settle, _ := timer(take(lab), .Update_Check)
	testing.expect(t, !model.updates_can_install_unseen(&lab.m, lab.now))
	later := lab.now + settle.delay
	testing.expect(t, model.updates_can_install_unseen(&lab.m, later))

	lab.m.captions.progress = model.Caption_Progress{total = 2}
	testing.expect(t, !model.updates_can_install_unseen(&lab.m, later))
	lab.m.captions.progress = nil
	lab.m.settings.updates = .Never
	testing.expect(t, !model.updates_can_install_unseen(&lab.m, later))
}

@(test)
a_resumed_app_selects_the_same_image_once_the_library_arrives :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	model.place_resume(&lab.m, {selected = hash_of("two")}, 0)
	serve(t, lab, ..named("one", "two", "three"))
	testing.expect_value(t, lab.m.library.selection, key(lab, "two"))
	testing.expect_value(t, model.place_of(&lab.m).selected, hash_of("two"))

	model.select(&lab.m, key(lab, "three"))
	model.rebuild_visible(&lab.m)
	testing.expect_value(t, lab.m.library.selection, key(lab, "three"))
}

@(test)
a_resumed_search_waits_for_the_server_before_it_gives_up_on_the_image :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	model.place_resume(&lab.m, {search = "words inside", selected = hash_of("two"), settings_open = true, pane = .Shortcuts}, 0)
	serve(t, lab, ..named("one", "two", "three"))
	testing.expect(t, lab.m.popups.settings_open)
	testing.expect_value(t, lab.m.popups.pane, model.Settings_Pane.Shortcuts)
	testing.expect_value(t, model.place_of(&lab.m).selected, hash_of("two"))
	fx, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "one", "two"))
	testing.expect_value(t, len(lab.m.library.visible), 2)
	testing.expect_value(t, lab.m.library.selection, key(lab, "two"))
}

@(test)
picking_another_image_beats_the_resumed_one :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	model.place_resume(&lab.m, {search = "words", selected = hash_of("two")}, 0)
	serve(t, lab, ..named("one", "two", "three"))
	model.select(&lab.m, key(lab, "one"))
	fx, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "one", "two"))
	testing.expect_value(t, lab.m.library.selection, key(lab, "one"))
}
