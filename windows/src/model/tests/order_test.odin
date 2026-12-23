package model_tests

import "core:testing"
import model ".."

@(private = "file")
control :: proc(lab: ^Lab) {
	send(lab, model.Server_Ready{arena = model.new_msg_arena(), url = "http://127.0.0.1:1", sync = model.Sync_Control{address = "127.0.0.1:2"}, owned = true})
	take(lab)
}

@(test)
a_delete_that_fails_leaves_the_selection_on_an_image_you_can_see :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b"))
	take(lab)
	model.select(&lab.m, key(lab, "a"))
	model.delete_image(&lab.m, key(lab, "a"), lab.now)
	doomed, _, _ := http(take(lab), model.Delete_Image)
	model.set_search(&lab.m, "b", lab.now)
	search, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(search.tag, "b"))
	send(lab, failure(doomed.tag, "internal"))
	testing.expect_value(t, lab.m.library.selection, key(lab, "b"))
	_, selected := model.selected_image(&lab.m)
	testing.expect(t, selected)
}

@(test)
an_added_image_the_list_never_showed_is_not_selected :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b"))
	take(lab)
	model.select(&lab.m, key(lab, "b"))
	model.add_images(&lab.m, []model.Add_Item{{source = .File, path = `C:\x.png`}}, lab.now)
	put, _, _ := http(take(lab), model.Post_File)
	send(lab, added(put.tag, "x", true))
	load, _, _ := http(take(lab), model.Get_Images)
	send(lab, failure(load.tag, "internal"))
	testing.expect(t, lab.m.library.add == nil)
	testing.expect_value(t, lab.m.library.selection, key(lab, "b"))
}

@(test)
two_devices_removed_at_once_each_forget_their_own_name :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	control(lab)
	model.devices_set_label(&lab.m, "f1", "Den", nil)
	model.devices_set_label(&lab.m, "f2", "Attic", nil)
	model.devices_remove(&lab.m, "f1")
	first, gone, _ := http(take(lab), model.Delete_Sync_Device)
	testing.expect_value(t, gone.fingerprint, "f1")
	model.devices_remove(&lab.m, "f2")
	second, _, _ := http(take(lab), model.Delete_Sync_Device)
	testing.expect(t, model.device_is_being_removed(&lab.m, "f1") && model.device_is_being_removed(&lab.m, "f2"))
	send(lab, model.Request_Done{tag = first.tag})
	testing.expect(t, "f1" not_in lab.m.devices.labels)
	testing.expect(t, "f2" in lab.m.devices.labels)
	testing.expect(t, !model.device_is_being_removed(&lab.m, "f1") && model.device_is_being_removed(&lab.m, "f2"))
	send(lab, model.Request_Done{tag = first.tag})
	testing.expect(t, "f2" in lab.m.devices.labels)
	send(lab, failure(second.tag, "internal"))
	testing.expect(t, "f2" in lab.m.devices.labels)
	testing.expect_value(t, len(lab.m.devices.removing), 0)
}

@(test)
what_an_effect_carries_outlives_the_message_after_it :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	ready(lab)
	send(lab, model.Server_Exited{arena = model.new_msg_arena()})
	followed, _ := effect(take(lab), model.Fx_Events)
	testing.expect(t, followed.follow)
	testing.expect_value(t, followed.url, "http://127.0.0.1:7878")

	control(lab)
	model.pairing_join_address(&lab.m, "10.0.0.1:1")
	_, joined, _ := http(take(lab), model.Post_Sync_Pair)
	(transmute([]u8)lab.m.devices.join.target)[0] = '9'
	testing.expect_value(t, joined.address, "10.0.0.1:1")
	fingerprint := [2]u8{'f', '1'}
	model.devices_remove(&lab.m, string(fingerprint[:]))
	_, removed, _ := http(take(lab), model.Delete_Sync_Device)
	fingerprint[1] = '2'
	testing.expect_value(t, removed.fingerprint, "f1")
}
