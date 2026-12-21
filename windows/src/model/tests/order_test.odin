package model_tests

import "core:mem"
import "core:testing"
import model ".."

@(private = "file")
Watched :: struct {
	lab:   ^Lab,
	track: mem.Tracking_Allocator,
}

@(private = "file")
watched_open :: proc(w: ^Watched) -> mem.Allocator {
	mem.tracking_allocator_init(&w.track, context.allocator)
	w.track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	return mem.tracking_allocator(&w.track)
}

@(private = "file")
watched_close :: proc(t: ^testing.T, w: ^Watched) {
	lab_close(w.lab)
	testing.expect_value(t, len(w.track.allocation_map), 0)
	testing.expect_value(t, len(w.track.bad_free_array), 0)
	mem.tracking_allocator_destroy(&w.track)
}

@(private = "file")
control :: proc(lab: ^Lab) {
	send(lab, model.Server_Ready{arena = model.new_msg_arena(), url = "http://127.0.0.1:1", sync = model.Sync_Control{address = "127.0.0.1:2"}, owned = true})
	take(lab)
}

@(test)
answers_to_a_scan_that_was_cut_short_are_let_go :: proc(t: ^testing.T) {
	w: Watched
	context.allocator = watched_open(&w)
	w.lab = lab_open()
	defer watched_close(t, &w)
	lab := w.lab
	serve(t, lab, ..named("a", "b"))
	take(lab)
	model.captions_scan(&lab.m, key(lab, "a"))
	reading, _, asked := file_request(take(lab), .Ocr)
	testing.expect(t, asked)
	send(lab, model.Server_Exited{arena = model.new_msg_arena()})
	testing.expect(t, lab.m.captions.progress == nil)
	take(lab)
	send(lab, failure(reading.tag, "no_answer"))
	send(lab, file_ready(reading.tag, .Ocr, `C:\Temp\a.png`))
	send(lab, model.Ocr_Done{arena = model.new_msg_arena(), key = reading.tag.key, generation = reading.tag.generation, outcome = .Text})
	testing.expect_value(t, len(take(lab)), 0)
	testing.expect(t, model.captions_is_scanning(&lab.m, key(lab, "a")) == false)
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
	model.pairing_join_address(&lab.m, "10.0.0.2:1")
	_, first, _ := http(take(lab), model.Post_Sync_Pair)
	testing.expect_value(t, first.address, "10.0.0.1:1")
	model.devices_remove(&lab.m, "f1")
	model.devices_remove(&lab.m, "f2")
	_, removed, _ := http(take(lab), model.Delete_Sync_Device)
	testing.expect_value(t, removed.fingerprint, "f1")
}
