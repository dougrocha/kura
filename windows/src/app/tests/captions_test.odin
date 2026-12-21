package app_tests

import "base:runtime"
import "core:testing"
import "core:time"
import app ".."
import "../../model"

@(private = "file")
answers :: proc(state: ^app.App, count: int) -> [dynamic]model.Ocr_Done {
	found := make([dynamic]model.Ocr_Done, context.temp_allocator)
	started := time.tick_now()
	for len(found) < count && time.tick_since(started) < 20 * time.Second {
		items := app.mailbox_take(&state.mailbox)
		for msg in items do append(&found, msg.(model.Ocr_Done))
		delete(items)
		time.sleep(time.Millisecond)
	}
	return found
}

@(test)
see_through_pictures_are_read_on_paper_that_shows_their_words :: proc(t: ^testing.T) {
	dark := [?]u8{0, 0, 0, 255, 0, 0, 0, 0, 64, 64, 64, 128}
	app.lay_on_paper(dark[:])
	testing.expect_value(t, dark, [12]u8{0, 0, 0, 255, 255, 255, 255, 255, 191, 191, 191, 255})
	light := [?]u8{255, 255, 255, 255, 0, 0, 0, 0, 128, 128, 128, 128}
	app.lay_on_paper(light[:])
	testing.expect_value(t, light, [12]u8{255, 255, 255, 255, 0, 0, 0, 255, 128, 128, 128, 255})
	solid := [?]u8{1, 2, 3, 255, 4, 5, 6, 255}
	app.lay_on_paper(solid[:])
	testing.expect_value(t, solid, [8]u8{1, 2, 3, 255, 4, 5, 6, 255})
}

@(test)
the_reader_answers_each_page_and_closes_with_one_unread :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	state := new(app.App)
	defer free(state)
	state.text_reader.no_language = true
	testing.expect(t, !app.text_reader_busy(&state.text_reader))
	app.run_effect(state, model.Fx_Ocr{key = 7, generation = 3, path = "C:\\no such folder\\1.png"})
	testing.expect(t, app.text_reader_busy(&state.text_reader))
	first := answers(state, 1)
	testing.expect_value(t, len(first), 1)
	for answer in first {
		testing.expect_value(t, answer.key, 7)
		testing.expect_value(t, answer.generation, 3)
		testing.expect_value(t, answer.outcome, model.Ocr_Outcome.No_Language)
		model.free_msg_arena(answer.arena)
	}

	state.text_reader.no_language = false
	app.run_effect(state, model.Fx_Ocr{key = 8, path = "C:\\no such folder\\2.png"})
	second := answers(state, 1)
	for answer in second {
		testing.expect_value(t, answer.outcome, model.Ocr_Outcome.Failed)
		model.free_msg_arena(answer.arena)
	}
	app.run_effect(state, model.Fx_Ocr{key = 9, path = "C:\\no such folder\\3.png"})
	app.text_reader_close(state)
	testing.expect(t, !app.text_reader_busy(&state.text_reader))
	left := app.mailbox_take(&state.mailbox)
	for msg in left do model.free_msg_arena(msg.(model.Ocr_Done).arena)
	delete(left)
}
