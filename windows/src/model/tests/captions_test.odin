package model_tests

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import model ".."

Caption_Write :: struct {
	hash:   string,
	source: model.Caption_Source,
	text:   string,
	engine: string,
}

Fake_Backend :: struct {
	unreachable:  map[string]bool,
	missing:      map[string]bool,
	read:         map[string]model.Ocr_Outcome,
	failing_puts: int,
	forgetful:    bool,
	file_calls:   [dynamic]string,
	writes:       [dynamic]Caption_Write,
	progress:     [dynamic]model.Caption_Progress,
	ocr_runs:     int,
}

@(private = "file")
fake_make :: proc() -> Fake_Backend {
	return Fake_Backend {
		unreachable = make(map[string]bool, context.temp_allocator),
		missing = make(map[string]bool, context.temp_allocator),
		read = make(map[string]model.Ocr_Outcome, context.temp_allocator),
		file_calls = make([dynamic]string, context.temp_allocator),
		writes = make([dynamic]Caption_Write, context.temp_allocator),
		progress = make([dynamic]model.Caption_Progress, context.temp_allocator),
	}
}

@(private = "file")
connected_model :: proc(images: ..model.Image) -> model.Model {
	m: model.Model
	m.library.connection = model.Ready{url = "http://127.0.0.1:1"}
	m.library.images = make([]model.Image, len(images), context.temp_allocator)
	copy(m.library.images, images)
	for image, position in images {
		assert(model.intern_key(&m, image.hash) == image.key)
		m.library.index[image.key] = position
	}
	return m
}

@(private = "file")
tally :: proc(progress: Maybe(model.Caption_Progress)) -> [2]int {
	scan := progress.? or_else {done = -1}
	return {scan.done, scan.total}
}

@(private = "file")
teardown :: proc(m: ^model.Model) {
	model.captions_destroy(m)
	model.devices_destroy(m)
	model.library_destroy(m)
	delete(m.effects)
}

@(private = "file")
picture :: proc(key: model.Image_Key, hash: string, caption: Maybe(model.Caption) = nil) -> model.Image {
	return model.Image{key = key, hash = hash, name = hash, file_url = fmt.tprintf("/%s", hash), caption = caption}
}

@(private = "file")
key_of :: proc(m: ^model.Model, hash: string) -> model.Image_Key {
	for image in m.library.images {
		if image.hash == hash do return image.key
	}
	return 0
}

@(private = "file")
fresh_arena :: proc() -> ^virtual.Arena {
	arena := new(virtual.Arena)
	_ = virtual.arena_init_growing(arena)
	return arena
}

@(private = "file")
reload :: proc(m: ^model.Model, fake: ^Fake_Backend) {
	model.captions_reconcile(m)
	drain(m, fake)
}

@(private = "file")
drain :: proc(m: ^model.Model, fake: ^Fake_Backend) {
	for round := 0; len(m.effects) > 0 && round < 1000; round += 1 do step(m, fake)
}

@(private = "file")
step :: proc(m: ^model.Model, fake: ^Fake_Backend) {
	{
		if progress, ok := m.captions.progress.?; ok do append(&fake.progress, progress)
		effect := m.effects[0]
		ordered_remove(&m.effects, 0)
		#partial switch fx in effect {
		case model.Fx_Http:
			answer_http(m, fake, fx)
		case model.Fx_Ocr:
			fake.ocr_runs += 1
			path := fx.path
			outcome := fake.read[path] if path in fake.read else model.Ocr_Outcome.Text
			arena := fresh_arena()
			text := ""
			if outcome == .Text do text = strings.clone(fmt.tprintf("text of %s", path), virtual.arena_allocator(arena))
			if outcome == .No_Text do text = strings.clone(" \n", virtual.arena_allocator(arena))
			model.update(m, model.Ocr_Done{arena = arena, key = fx.key, generation = fx.generation, text = text, outcome = outcome}, 0)
		}
	}
}

@(private = "file")
answer_http :: proc(m: ^model.Model, fake: ^Fake_Backend, fx: model.Fx_Http) {
	#partial switch args in fx.args {
	case model.Get_File:
		hash := strings.trim_prefix(args.file_url, "/")
		append(&fake.file_calls, hash)
		switch {
		case fake.unreachable[hash]:
			model.update(m, model.Request_Failed{tag = fx.tag, error = {code = "unreachable", message = "can't connect", status = 0}}, 0)
		case fake.missing[hash]:
			model.update(m, model.Request_Failed{tag = fx.tag, error = {code = "not_found", status = 404}}, 0)
		case:
			arena := fresh_arena()
			path := strings.clone(hash, virtual.arena_allocator(arena))
			model.update(m, model.File_Ready{tag = fx.tag, arena = arena, purpose = args.purpose, path = path}, 0)
		}
	case model.Put_Caption:
		if fake.failing_puts > 0 {
			fake.failing_puts -= 1
			model.update(m, model.Request_Failed{tag = fx.tag, error = {code = "http_500", status = 500}}, 0)
			return
		}
		append(&fake.writes, Caption_Write{hash = args.hash, source = args.source, text = strings.clone(args.text, context.temp_allocator), engine = args.engine})
		updated: model.Image
		for &image in m.library.images {
			if image.hash != args.hash do continue
			if !fake.forgetful do image.caption = model.Caption{text = strings.clone(args.text, context.temp_allocator), source = args.source, engine = args.engine}
			updated = image
		}
		model.update(m, model.Image_Changed{tag = fx.tag, image = updated}, 0)
	case model.Delete_Caption:
		for &image in m.library.images {
			if image.hash == args.hash do image.caption = nil
		}
		model.update(m, model.Image_Changed{tag = fx.tag}, 0)
	}
}

@(test)
nothing_is_read_until_an_image_is_scanned :: proc(t: ^testing.T) {
	fake := fake_make()
	m := connected_model(picture(1, "a"), picture(2, "b", model.Caption{text = "old", source = .Ocr, engine = "vision:0"}))
	defer teardown(&m)
	reload(&m, &fake)
	testing.expect_value(t, len(fake.file_calls), 0)
	testing.expect_value(t, len(m.effects), 0)
	model.captions_scan(&m, 2)
	drain(&m, &fake)
	testing.expect_value(t, len(fake.writes), 1)
	testing.expect_value(t, fake.writes[0], Caption_Write{hash = "b", source = .Ocr, text = "text of b", engine = "winocr:1"})
	testing.expect_value(t, m.captions.progress, nil)
}

@(test)
an_image_is_read_once_per_scan :: proc(t: ^testing.T) {
	fake := fake_make()
	m := connected_model(picture(1, "a"))
	defer teardown(&m)
	reload(&m, &fake)
	model.captions_scan(&m, 1)
	drain(&m, &fake)
	reload(&m, &fake)
	testing.expect_value(t, len(fake.writes), 1)
	model.captions_scan(&m, 1)
	drain(&m, &fake)
	testing.expect_value(t, len(fake.writes), 2)
}

@(test)
an_unreachable_server_stops_the_scan_and_the_next_reload_resumes :: proc(t: ^testing.T) {
	fake := fake_make()
	fake.unreachable["a"] = true
	m := connected_model(picture(1, "a"), picture(2, "b"))
	defer teardown(&m)
	reload(&m, &fake)
	model.captions_scan(&m, 1)
	model.captions_scan(&m, 2)
	drain(&m, &fake)
	testing.expect_value(t, len(fake.writes), 0)
	testing.expect_value(t, len(fake.file_calls), 1)
	testing.expect_value(t, fake.file_calls[0], "a")
	testing.expect_value(t, m.captions.attempts[1], 0)
	testing.expect_value(t, m.captions.progress, nil)

	clear(&fake.unreachable)
	reload(&m, &fake)
	testing.expect_value(t, len(fake.writes), 2)
	testing.expect_value(t, fake.writes[0].hash, "a")
	testing.expect_value(t, fake.writes[1].hash, "b")
}

@(test)
a_server_that_forgets_what_was_written_does_not_loop_forever :: proc(t: ^testing.T) {
	fake := fake_make()
	fake.forgetful = true
	m: model.Model
	m.library.images = make([]model.Image, 1, context.temp_allocator)
	m.library.images[0] = picture(model.intern_key(&m, "a"), "a")
	m.library.index[1] = 0
	defer teardown(&m)
	model.captions_scan(&m, 1)
	testing.expect_value(t, len(m.effects), 0)
	m.library.connection = model.Ready{url = "http://127.0.0.1:1"}
	for _ in 0 ..< 6 do reload(&m, &fake)
	testing.expect_value(t, len(fake.writes), 1)
}

@(test)
progress_counts_the_images_of_one_run_and_clears_when_done :: proc(t: ^testing.T) {
	fake := fake_make()
	m := connected_model(picture(1, "a"), picture(2, "b"), picture(3, "c"))
	defer teardown(&m)
	model.captions_scan(&m, 1)
	model.captions_scan(&m, 3)
	testing.expect(t, model.captions_is_scanning(&m, 1))
	testing.expect(t, model.captions_is_scanning(&m, 3))
	testing.expect(t, !model.captions_is_scanning(&m, 2))
	testing.expect_value(t, tally(m.captions.progress), [2]int{0, 2})
	drain(&m, &fake)
	testing.expect_value(t, tally(fake.progress[0]), [2]int{0, 2})
	testing.expect_value(t, tally(fake.progress[len(fake.progress) - 1]), [2]int{1, 2})
	testing.expect_value(t, m.captions.progress, nil)
	testing.expect(t, !model.captions_is_scanning(&m, 1))
	testing.expect_value(t, len(m.captions.requested), 0)
}

@(test)
a_scan_asked_for_mid_run_joins_the_run_and_its_total :: proc(t: ^testing.T) {
	fake := fake_make()
	m := connected_model(picture(1, "a"), picture(2, "b"))
	defer teardown(&m)
	model.captions_scan(&m, 1)
	run := m.captions.run
	step(&m, &fake)
	testing.expect_value(t, tally(m.captions.progress), [2]int{0, 1})
	model.captions_scan(&m, 2)
	testing.expect_value(t, m.captions.run, run)
	testing.expect_value(t, tally(m.captions.progress), [2]int{0, 2})
	drain(&m, &fake)
	testing.expect_value(t, tally(fake.progress[len(fake.progress) - 1]), [2]int{1, 2})
	testing.expect_value(t, len(fake.writes), 2)
}

@(test)
a_failed_read_is_tried_three_times_before_it_says_so_and_a_new_scan_starts_over :: proc(t: ^testing.T) {
	fake := fake_make()
	fake.read["a"] = .Failed
	m := connected_model(picture(1, "a"))
	defer teardown(&m)
	model.captions_scan(&m, 1)
	for run in 1 ..= 3 {
		for fake.ocr_runs < run do step(&m, &fake)
		_, said := model.captions_outcome(&m, 1)
		testing.expect_value(t, said, run == 3)
		testing.expect_value(t, model.captions_is_scanning(&m, 1), run < 3)
	}
	drain(&m, &fake)
	testing.expect_value(t, m.captions.attempts[1], 3)
	outcome, gave_up := model.captions_outcome(&m, 1)
	testing.expect(t, gave_up)
	testing.expect_value(t, outcome, model.Caption_Outcome.Failed)
	testing.expect_value(t, model.caption_outcome_words(outcome), "Couldn't read text")
	reload(&m, &fake)
	testing.expect_value(t, fake.ocr_runs, 3)

	fake.read["a"] = .Text
	model.captions_scan(&m, 1)
	_, still := model.captions_outcome(&m, 1)
	testing.expect(t, !still)
	drain(&m, &fake)
	testing.expect_value(t, len(fake.writes), 1)
}

@(test)
a_failed_write_counts_as_an_attempt :: proc(t: ^testing.T) {
	fake := fake_make()
	fake.failing_puts = 4
	m := connected_model(picture(1, "a"), picture(2, "b"))
	defer teardown(&m)
	model.captions_scan(&m, 1)
	model.captions_scan(&m, 2)
	drain(&m, &fake)
	testing.expect_value(t, m.captions.attempts[1], 3)
	testing.expect_value(t, m.captions.attempts[2], 1)
	_, a_failed := model.captions_outcome(&m, 1)
	testing.expect(t, a_failed)
	testing.expect_value(t, len(fake.writes), 1)
	testing.expect_value(t, fake.writes[0].hash, "b")
	_, b_failed := model.captions_outcome(&m, 2)
	testing.expect(t, !b_failed)
}

@(test)
an_image_without_text_is_written_blank_and_says_so :: proc(t: ^testing.T) {
	fake := fake_make()
	fake.read["a"] = .No_Text
	m := connected_model(picture(1, "a"))
	defer teardown(&m)
	model.captions_scan(&m, 1)
	drain(&m, &fake)
	testing.expect_value(t, len(fake.writes), 1)
	testing.expect_value(t, fake.writes[0].engine, "winocr:1")
	outcome, has := model.captions_outcome(&m, 1)
	testing.expect(t, has)
	testing.expect_value(t, outcome, model.Caption_Outcome.No_Text)
	testing.expect_value(t, model.caption_outcome_words(outcome), "No text found")

	fake.read["a"] = .Text
	model.captions_scan(&m, 1)
	drain(&m, &fake)
	_, still := model.captions_outcome(&m, 1)
	testing.expect(t, !still)
}

@(test)
a_deleted_image_is_dropped_without_an_attempt_and_the_run_goes_on :: proc(t: ^testing.T) {
	fake := fake_make()
	fake.missing["a"] = true
	m := connected_model(picture(1, "a"), picture(2, "b"))
	defer teardown(&m)
	model.captions_scan(&m, 1)
	model.captions_scan(&m, 2)
	drain(&m, &fake)
	testing.expect_value(t, m.captions.attempts[1], 0)
	testing.expect(t, !m.captions.requested[1])
	testing.expect_value(t, len(fake.writes), 1)
	testing.expect_value(t, fake.writes[0].hash, "b")
}

@(test)
no_ocr_language_is_said_once_and_ends_the_run :: proc(t: ^testing.T) {
	fake := fake_make()
	fake.read["a"] = .No_Language
	fake.read["b"] = .No_Language
	m := connected_model(picture(1, "a"), picture(2, "b"), picture(3, "c"))
	defer teardown(&m)
	model.captions_scan(&m, 1)
	model.captions_scan(&m, 2)
	drain(&m, &fake)
	reload(&m, &fake)
	testing.expect_value(t, fake.ocr_runs, 1)
	testing.expect_value(t, m.notice_count, 1)
	notice := m.posted.? or_else {}
	testing.expect_value(t, notice.text, model.NO_TEXT_LANGUAGE)
	testing.expect_value(t, notice.action, model.Command.Add_Text_Language)
	testing.expect_value(t, m.captions.progress, nil)
	for key in ([?]model.Image_Key{1, 2}) {
		outcome, _ := model.captions_outcome(&m, key)
		testing.expect_value(t, outcome, model.Caption_Outcome.No_Language)
	}
	_, untouched := model.captions_outcome(&m, 3)
	testing.expect(t, !untouched)

	clear(&fake.read)
	model.captions_scan(&m, 1)
	drain(&m, &fake)
	testing.expect_value(t, len(fake.writes), 1)
}

@(test)
answers_for_a_cancelled_run_are_dropped :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	context.allocator = mem.tracking_allocator(&track)

	fake := fake_make()
	m := connected_model(picture(1, "a"))
	model.captions_scan(&m, 1)
	old := m.effects[0].(model.Fx_Http)
	clear(&m.effects)
	model.update(&m, model.Server_Exited{}, 0)
	clear(&m.effects)
	testing.expect_value(t, m.captions.progress, nil)
	testing.expect(t, m.captions.requested[1])
	model.update(&m, model.Request_Failed{tag = old.tag, arena = fresh_arena(), error = {status = 500}}, 0)
	model.update(&m, model.File_Ready{tag = old.tag, arena = fresh_arena(), purpose = .Ocr, path = "a"}, 0)
	model.update(&m, model.Ocr_Done{arena = fresh_arena(), key = 1, generation = old.tag.generation, outcome = .Text}, 0)
	testing.expect_value(t, len(m.effects), 0)
	testing.expect_value(t, m.captions.progress, nil)
	testing.expect_value(t, m.captions.attempts[1], 0)

	m.library.connection = model.Failed{message = "gone"}
	reload(&m, &fake)
	testing.expect_value(t, len(fake.file_calls), 0)
	m.library.connection = model.Ready{url = "http://127.0.0.1:1"}
	model.captions_reconcile(&m)
	model.update(&m, model.File_Ready{tag = old.tag, arena = fresh_arena(), purpose = .Ocr, path = "a"}, 0)
	model.update(&m, model.Request_Failed{tag = old.tag, arena = fresh_arena(), error = {status = 500}}, 0)
	testing.expect_value(t, len(m.effects), 1)
	testing.expect_value(t, m.captions.attempts[1], 0)
	step(&m, &fake)
	model.update(&m, model.Ocr_Done{arena = fresh_arena(), key = 1, generation = old.tag.generation, outcome = .Text}, 0)
	testing.expect_value(t, len(m.effects), 1)
	drain(&m, &fake)
	testing.expect_value(t, len(fake.writes), 1)

	teardown(&m)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
scan_for_text_clears_a_typed_caption_first :: proc(t: ^testing.T) {
	fake := fake_make()
	m := connected_model(picture(1, "a", model.Caption{text = "typed", source = .Manual}), picture(2, "b"))
	defer teardown(&m)
	edit := model.captions_scan_text(&m, 1)
	testing.expect(t, edit != 0)
	testing.expect_value(t, edit, m.library.edit.id)
	testing.expect_value(t, m.captions.clearing[edit], 1)
	cleared, is_delete := m.effects[0].(model.Fx_Http).args.(model.Delete_Caption)
	testing.expect(t, is_delete)
	testing.expect_value(t, cleared.source, model.Caption_Source.Manual)
	drain(&m, &fake)
	testing.expect_value(t, len(m.captions.clearing), 0)
	testing.expect_value(t, len(fake.writes), 1)
	testing.expect_value(t, fake.writes[0].source, model.Caption_Source.Ocr)

	testing.expect_value(t, model.captions_scan_text(&m, 2), 0)
	_, straight := m.effects[0].(model.Fx_Http).args.(model.Get_File)
	testing.expect(t, straight)
	drain(&m, &fake)

	testing.expect_value(t, len(m.captions.requested), 0)

	model.captions_scan_text(&m, 0)
	model.captions_scan_text(&m, 99)
	testing.expect_value(t, len(m.effects), 0)
}

@(test)
a_typed_caption_that_cannot_be_cleared_is_not_scanned :: proc(t: ^testing.T) {
	fake := fake_make()
	m := connected_model(picture(1, "a", model.Caption{text = "typed", source = .Manual}))
	defer teardown(&m)
	model.captions_scan_text(&m, 1)
	refused := m.effects[0].(model.Fx_Http)
	clear(&m.effects)
	model.update(&m, model.Request_Failed{tag = refused.tag, error = {status = 500}}, 0)
	testing.expect_value(t, m.library.edit.failure, model.Edit_Failure.Unavailable)
	testing.expect_value(t, len(m.captions.clearing), 0)
	reload(&m, &fake)
	testing.expect_value(t, len(fake.file_calls), 0)

	m.library.connection = model.Failed{message = "gone"}
	testing.expect_value(t, model.captions_scan_text(&m, 1), m.library.edit.id)
	testing.expect_value(t, m.library.edit.failure, model.Edit_Failure.Unavailable)
	testing.expect_value(t, len(m.captions.clearing), 0)
}

@(test)
an_image_scanned_again_during_the_run_it_was_read_in_is_read_again :: proc(t: ^testing.T) {
	fake := fake_make()
	fake.read["a"] = .No_Text
	m := connected_model(picture(1, "a"), picture(2, "b"))
	defer teardown(&m)
	model.captions_scan(&m, 1)
	model.captions_scan(&m, 2)
	for (m.captions.progress.? or_else {}).key != 2 do step(&m, &fake)
	model.captions_scan(&m, 1)
	testing.expect(t, model.captions_is_scanning(&m, 1))
	testing.expect_value(t, tally(m.captions.progress), [2]int{1, 3})
	drain(&m, &fake)
	testing.expect_value(t, len(fake.writes), 3)
	testing.expect_value(t, len(m.captions.requested), 0)
}

@(test)
restarting_the_server_stops_the_run_and_the_next_library_resumes_it :: proc(t: ^testing.T) {
	fake := fake_make()
	m := connected_model(picture(1, "a"))
	defer teardown(&m)
	m.library.connection = model.Ready{url = "http://127.0.0.1:1", owned = true}
	model.captions_scan(&m, 1)
	model.restart_server(&m, 0)
	testing.expect_value(t, m.captions.progress, nil)
	clear(&m.effects)
	m.library.connection = model.Ready{url = "http://127.0.0.1:2", owned = true}
	reload(&m, &fake)
	testing.expect_value(t, len(fake.writes), 1)
}
