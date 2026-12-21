package model_tests

import "core:slice"
import "core:strings"
import "core:testing"
import model ".."

@(private = "file")
IMAGES :: [2]Spec{{name = "cat 1", tags = {"a", "книга"}}, {name = "cat \"2\" 🐈 \\ 書斎\u2028", hash = "cat-2"}}

@(private = "file")
filled :: proc(t: ^testing.T) -> ^Lab {
	lab := lab_open()
	images := IMAGES
	serve(t, lab, ..images[:])
	m := &lab.m
	m.library.images[0].caption = model.Caption{"hello\n\tthere \x01", .Manual, ""}
	m.library.images[1].caption = model.Caption{"héllo", .Ocr, "winocr:1"}
	m.library.images[1].mime = "image/gif"
	m.library.images[1].animatable = true
	m.library.images[0].created_at = "2026-01-01T00:00:00Z"
	m.library.facts[key(lab, "cat 1")] = {width = 640, height = 480}
	m.library.facts[m.library.images[1].key] = {width = 1, height = 2, duration = 1.7300000000000002}
	m.library.facts[model.intern_key(m, "gone")] = {width = 9, height = 9}
	m.library.folder = `D:\memes`
	m.library.thumbnail_dir = `C:\Users\me\AppData\Local\kura\cache\thumbnails`
	return lab
}

@(private = "file")
key :: proc(lab: ^Lab, name: string) -> model.Image_Key {
	return model.intern_key(&lab.m, hash_of(name))
}

@(private = "file")
encode :: proc(t: ^testing.T, s: model.Snapshot) -> string {
	b := strings.builder_make(context.temp_allocator)
	model.snapshot_write(&b, s)
	return strings.to_string(b)
}

@(private = "file")
same_images :: proc(t: ^testing.T, got, want: []model.Image) {
	testing.expect_value(t, len(got), len(want))
	if len(got) != len(want) do return
	for image, i in want {
		testing.expect_value(t, got[i].hash, image.hash)
		testing.expect_value(t, got[i].name, image.name)
		testing.expect_value(t, got[i].mime, image.mime)
		testing.expect_value(t, got[i].created_at, image.created_at)
		testing.expect_value(t, got[i].file_url, image.file_url)
		testing.expect_value(t, got[i].thumbnail_url, image.thumbnail_url)
		testing.expect_value(t, got[i].animatable, image.animatable)
		testing.expect_value(t, got[i].caption, image.caption)
		testing.expect(t, slice.equal(got[i].tags, image.tags))
	}
}

@(test)
each_library_has_its_own_snapshot_file :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, model.snapshot_file_name(""), "library.json")
	testing.expect_value(t, model.snapshot_file_name(`C:\Users\me\Pictures\memes`), "library-d314337dc9de.json")
	testing.expect_value(t, model.snapshot_file_name("/tmp/kura"), "library-28e4f6765cf1.json")
	testing.expect_value(t, model.snapshot_file_name(`D:\imágenes`), "library-0414e7909a8b.json")
}

@(test)
a_snapshot_reads_back_as_written_without_the_facts_of_deleted_images :: proc(t: ^testing.T) {
	lab := filled(t)
	defer lab_close(lab)
	captured := model.snapshot_capture(&lab.m)
	defer model.snapshot_destroy(&captured)
	back, ok := model.snapshot_read(transmute([]u8)encode(t, captured))
	defer model.snapshot_destroy(&back)
	testing.expect(t, ok)
	same_images(t, back.images, lab.m.library.images)
	testing.expect_value(t, back.folder, `D:\memes`)
	testing.expect_value(t, back.thumbnail_dir, lab.m.library.thumbnail_dir)
	testing.expect_value(t, len(back.facts), 2)
	testing.expect_value(t, back.facts[hash_of("cat 1")], model.Facts{width = 640, height = 480})
	testing.expect_value(t, back.facts[lab.m.library.images[1].hash], model.Facts{width = 1, height = 2, duration = 1.7300000000000002})
}

@(test)
a_captured_snapshot_outlives_the_images_it_came_from :: proc(t: ^testing.T) {
	lab := filled(t)
	captured := model.snapshot_capture(&lab.m)
	defer model.snapshot_destroy(&captured)
	before := strings.clone(encode(t, captured), context.temp_allocator)
	lab_close(lab)
	testing.expect_value(t, encode(t, captured), before)
}

@(test)
a_broken_snapshot_reads_as_nothing :: proc(t: ^testing.T) {
	broken := []string {
		"",
		"{",
		"{}",
		"null",
		"[]",
		`{"images":null}`,
		`{"images":[{"name":"no hash"}]}`,
		`{"images":[{"hash":"a","name":"no file"}]}`,
		"\x00\x00\x00\x00",
	}
	for text in broken {
		s, ok := model.snapshot_read(transmute([]u8)text)
		testing.expectf(t, !ok, "%q read as a snapshot", text)
		testing.expect(t, s.arena == nil)
	}
	lab := filled(t)
	defer lab_close(lab)
	captured := model.snapshot_capture(&lab.m)
	defer model.snapshot_destroy(&captured)
	whole := encode(t, captured)
	for cut := 0; cut < len(whole); cut += 7 {
		_, ok := model.snapshot_read(transmute([]u8)whole[:cut])
		testing.expectf(t, !ok, "%d of %d bytes read as a snapshot", cut, len(whole))
	}
	empty, ok := model.snapshot_read(transmute([]u8)string(`{"images":[]}`))
	testing.expect(t, ok)
	model.snapshot_destroy(&empty)
}

@(test)
a_model_with_a_snapshot_has_images_before_the_server_starts :: proc(t: ^testing.T) {
	source := filled(t)
	defer lab_close(source)
	lab := lab_open()
	defer lab_close(lab)
	testing.expect(t, model.is_opening(&lab.m))
	model.snapshot_restore(&lab.m, model.snapshot_capture(&source.m))
	m := &lab.m
	testing.expect(t, model.is_starting(m))
	testing.expect(t, !model.is_opening(m))
	testing.expect(t, !model.cant_open(m))
	testing.expect_value(t, len(m.library.visible), 2)
	testing.expect_value(t, m.library.selection, m.library.images[0].key)
	testing.expect_value(t, m.library.folder, source.m.library.folder)
	testing.expect_value(t, m.library.thumbnail_dir, source.m.library.thumbnail_dir)
	testing.expect_value(t, len(m.library.facts), 2)
	testing.expect(t, key(lab, "cat 1") in m.library.index)

	model.set_search(m, "cat 1", 0)
	testing.expect_value(t, len(m.library.visible), 1)
	model.set_search(m, "", 0)

	send(lab, model.Server_Failed{message = "kura.exe is missing"})
	testing.expect_value(t, len(m.library.visible), 2)
	testing.expect(t, !model.cant_open(m))
	testing.expect_value(t, model.library_error(m), "kura.exe is missing")
}

@(test)
the_first_load_replaces_the_snapshot_and_keeps_the_selection_and_facts :: proc(t: ^testing.T) {
	source := filled(t)
	defer lab_close(source)
	lab := lab_open()
	defer lab_close(lab)
	model.snapshot_restore(&lab.m, model.snapshot_capture(&source.m))
	kept := lab.m.library.images[1]
	model.select(&lab.m, kept.key)
	name := strings.clone(kept.name, context.temp_allocator)
	serve(t, lab, Spec{name = "new"}, Spec{name = name, hash = "cat-2"})
	testing.expect_value(t, len(lab.m.library.images), 2)
	testing.expect_value(t, lab.m.library.selection, kept.key)
	testing.expect_value(t, lab.m.library.facts[kept.key].duration, 1.7300000000000002)
}

@(test)
device_labels_are_saved_with_the_settings :: proc(t: ^testing.T) {
	settings := model.settings_default()
	settings.play_gifs = .Never
	settings.placement = {x = -1200, y = 40, width = 1100, height = 720, maximized = true, saved = true}
	labels := make(map[string]model.Device_Label, context.temp_allocator)
	labels["9d3e51a0c4b8"] = {name = "Den # 2 = \"best\" \\ 書斎 🐈\n\x01", icon = "server.rack"}
	labels["aa11"] = {name = "Desk"}
	labels["bb22"] = {icon = "ipad"}
	b := strings.builder_make(context.temp_allocator)
	model.saved_settings_write(&b, settings, labels)
	back, read, problems := model.saved_settings_read(strings.to_string(b), context.temp_allocator)
	testing.expect_value(t, len(problems), 0)
	testing.expect(t, back == settings)
	testing.expect_value(t, len(read), 3)
	for fingerprint, label in labels do testing.expect_value(t, read[fingerprint], label)

	plain := strings.builder_make(context.temp_allocator)
	model.saved_settings_write(&plain, settings, nil)
	testing.expect(t, !strings.contains(strings.to_string(plain), "[devices]"))
}

@(test)
device_labels_edited_by_hand_keep_what_can_be_read :: proc(t: ^testing.T) {
	text := "\ufefftheme = dark\r\n" +
		"[devices]\r\n" +
		"# mine\r\n" +
		"aa.name = \"Den\" # the big one\r\n" +
		"aa.icon = ipad # tablet\r\n" +
		"bb.name = Den\n" +
		"bb.icon = spaceship\n" +
		"cc = \"x\"\n" +
		"dd.name = \"open\n" +
		"ee.colour = \"red\"\n" +
		"[win32]\n" +
		"show_tray_icon = false\n"
	settings, labels, problems := model.saved_settings_read(text, context.temp_allocator)
	testing.expect_value(t, settings.appearance, model.Appearance.Dark)
	testing.expect(t, !settings.show_tray_icon)
	testing.expect_value(t, len(labels), 1)
	testing.expect_value(t, labels["aa"], model.Device_Label{name = "Den", icon = "ipad"})
	testing.expect_value(t, len(problems), 5)
	for problem, i in problems do testing.expect_value(t, problem.line, 6 + i)
}
