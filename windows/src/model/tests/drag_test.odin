package model_tests

import "core:testing"
import model ".."

@(private = "file")
drag_effect :: proc(effects: []model.Effect) -> (fx: model.Fx_Drag, ok: bool) {
	for effect in effects do if found, is_drag := effect.(model.Fx_Drag); is_drag do return found, true
	return
}

@(test)
a_drag_asks_for_the_file_and_hands_it_over :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b"))
	take(lab)
	testing.expect(t, model.start_drag(&lab.m, key(lab, "a"), lab.now))
	fx, file, asked := file_request(take(lab), .Drag)
	testing.expect(t, asked)
	testing.expect_value(t, file.name, "a")
	send(lab, file_ready(fx.tag, .Drag, `C:\t\a.png`))
	dragged, ok := drag_effect(take(lab))
	testing.expect(t, ok)
	testing.expect_value(t, dragged.path, `C:\t\a.png`)
	testing.expect_value(t, dragged.key, key(lab, "a"))
}

@(test)
only_the_last_drag_counts :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b"))
	take(lab)
	model.start_drag(&lab.m, key(lab, "a"), lab.now)
	first, _, _ := file_request(take(lab), .Drag)
	model.start_drag(&lab.m, key(lab, "b"), lab.now)
	second, _, _ := file_request(take(lab), .Drag)
	send(lab, failure(first.tag, "gone"))
	testing.expect_value(t, posted_text(lab), "")
	send(lab, file_ready(second.tag, .Drag, `C:\t\b.png`))
	dragged, ok := drag_effect(take(lab))
	testing.expect(t, ok)
	testing.expect_value(t, dragged.key, key(lab, "b"))
}

@(test)
a_drag_that_cannot_start_says_so :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a"))
	take(lab)
	model.start_drag(&lab.m, key(lab, "a"), lab.now)
	fx, _, _ := file_request(take(lab), .Drag)
	send(lab, failure(fx.tag, "gone"))
	testing.expect_value(t, posted_text(lab), "Couldn't drag a")
	run(lab, .Restart_Server)
	take(lab)
	testing.expect(t, !model.start_drag(&lab.m, key(lab, "a"), lab.now))
	testing.expect_value(t, posted_text(lab), "Kura is still starting")
	send(lab, model.Server_Failed{arena = model.new_msg_arena(), message = "port in use"})
	testing.expect(t, !model.start_drag(&lab.m, key(lab, "a"), lab.now))
	testing.expect_value(t, posted_text(lab), "Can't reach Kura")
	_, _, asked := file_request(take(lab), .Drag)
	testing.expect(t, !asked)
}
