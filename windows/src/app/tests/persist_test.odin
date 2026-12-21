package app_tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import app ".."
import "../../model"
import "../../shell"

@(private = "file")
open :: proc(folder: string, library := "") -> ^app.App {
	a := new(app.App)
	places := app.Persist_Places {
		settings_folder = fmt.tprintf("%s\\roaming", folder),
		cache_folder    = fmt.tprintf("%s\\local", folder),
		library         = library,
	}
	app.persist_start(a, app.persist_paths(places, context.temp_allocator), 0)
	return a
}

@(private = "file")
close :: proc(a: ^app.App) {
	app.persist_stop(a)
	model.usage_destroy(&a.model.usage)
	model.devices_destroy(&a.model)
	model.library_destroy(&a.model)
	model.settings_destroy(&a.model)
	delete(a.model.effects)
	free(a)
}

@(private = "file")
run_effects :: proc(a: ^app.App) -> (persisted: int) {
	for effect in a.model.effects {
		if _, ok := effect.(model.Fx_Persist); !ok do continue
		app.run_effect(a, effect)
		persisted += 1
	}
	clear(&a.model.effects)
	return
}

@(private = "file")
folder_for :: proc(t: ^testing.T) -> string {
	folder, err := os.make_directory_temp("", "kura-app-persist-*", context.temp_allocator)
	testing.expect(t, err == nil)
	return folder
}

@(private = "file")
contents :: proc(parts: ..string) -> string {
	data, err := os.read_entire_file(strings.join(parts, "\\", context.temp_allocator), context.temp_allocator)
	return err == nil ? string(data) : "<missing>"
}

@(private = "file")
load_images :: proc(a: ^app.App, count: int) {
	model.update(&a.model, model.Server_Ready{url = "http://127.0.0.1:1", owned = true}, 0)
	model.update(&a.model, model.Events_Open{}, 0)
	tag: model.Request_Tag
	for effect in a.model.effects {
		call := effect.(model.Fx_Http) or_continue
		if _, ok := call.args.(model.Get_Images); ok do tag = call.tag
	}
	arena := model.new_msg_arena()
	allocator := virtual.arena_allocator(arena)
	images := make([]model.Image, count, allocator)
	for &image, i in images {
		image.hash = fmt.aprintf("%064x", i + 1, allocator = allocator)
		image.name = fmt.aprintf("cat %d", i + 1, allocator = allocator)
		image.file_url = fmt.aprintf("/images/%s/file", image.hash, allocator = allocator)
		image.thumbnail_url = fmt.aprintf("/images/%s/thumbnail", image.hash, allocator = allocator)
	}
	model.update(&a.model, model.Images_Loaded{tag = tag, arena = arena, images = images}, 0)
}

@(test)
everything_saved_comes_back_on_the_next_start :: proc(t: ^testing.T) {
	folder := folder_for(t)
	defer os.remove_all(folder)
	first := open(folder)
	testing.expect(t, first.model.settings == model.settings_default())
	testing.expect(t, model.is_opening(&first.model))
	testing.expect(t, first.model.posted == nil)

	placement := model.Window_Placement{x = -1300, y = 20, width = 1000, height = 700, maximized = true}
	model.settings_remember_window(&first.model, placement, 300)
	model.devices_set_label(&first.model, "f1", "Render Box", model.Device_Icon.Server)
	model.usage_record(&first.model, "abc", 50)
	model.usage_record(&first.model, "abc", 60)
	load_images(first, 3)
	first.model.library.thumbnail_dir = model.keep_string(&first.model, `C:\thumbs`)
	testing.expect_value(t, run_effects(first), 5)
	close(first)

	second := open(folder)
	defer close(second)
	m := &second.model
	placement.saved = true
	testing.expect_value(t, m.settings.placement, placement)
	testing.expect_value(t, model.settings_restored_placement(m.settings), placement)
	testing.expect_value(t, m.settings.sidebar_width, 300)
	testing.expect_value(t, m.devices.labels["f1"], model.Device_Label{name = "Render Box", icon = "server.rack"})
	testing.expect_value(t, m.usage["abc"], model.Usage_Entry{count = 2, last = 60})
	testing.expect(t, model.is_starting(m) && !model.is_opening(m))
	testing.expect_value(t, len(m.library.visible), 3)
	testing.expect_value(t, m.library.images[0].name, "cat 1")
	testing.expect_value(t, m.library.thumbnail_dir, `C:\thumbs`)
	testing.expect(t, m.posted == nil)
}

@(test)
each_library_keeps_its_own_snapshot :: proc(t: ^testing.T) {
	folder := folder_for(t)
	defer os.remove_all(folder)
	first := open(folder)
	load_images(first, 2)
	run_effects(first)
	close(first)
	other := open(folder, "/tmp/kura")
	testing.expect(t, model.is_opening(&other.model))
	load_images(other, 1)
	run_effects(other)
	close(other)
	testing.expect(t, contents(folder, "local", "library-28e4f6765cf1.json") != "<missing>")
	again := open(folder)
	defer close(again)
	testing.expect_value(t, len(again.model.library.images), 2)
}

@(test)
damaged_files_fall_back_and_are_kept :: proc(t: ^testing.T) {
	folder := folder_for(t)
	defer os.remove_all(folder)
	for part in ([]string{"roaming", "local"}) do os.make_directory_all(fmt.tprintf("%s\\%s", folder, part))
	settings := "theme = dark\nfuture_setting = 7\n"
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s\\roaming\\settings.ini", folder), settings) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s\\roaming\\usage.json", folder), `{"abc":{"count":4,`) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s\\local\\library.json", folder), "{") == nil)

	a := open(folder)
	defer close(a)
	testing.expect_value(t, a.model.settings.appearance, model.Appearance.Dark)
	testing.expect_value(t, len(a.model.usage), 0)
	testing.expect(t, model.is_opening(&a.model))
	notice, told := a.model.posted.?
	testing.expect(t, told)
	testing.expect_value(t, notice.text, app.SETTINGS_DAMAGED)
	testing.expect_value(t, contents(folder, "roaming", "settings.ini"), settings)
	testing.expect_value(t, contents(folder, "roaming", "settings.damaged.ini"), "<missing>")

	model.devices_set_label(&a.model, "f1", "Den", nil)
	model.usage_record(&a.model, "abc", 1)
	load_images(a, 1)
	run_effects(a)
	shell.persist_flush(a.persist)
	testing.expect_value(t, contents(folder, "roaming", "settings.damaged.ini"), settings)
	testing.expect_value(t, contents(folder, "roaming", "usage.damaged.json"), `{"abc":{"count":4,`)
	testing.expect_value(t, contents(folder, "local", "library.damaged.json"), "{")
	testing.expect(t, strings.contains(contents(folder, "roaming", "settings.ini"), "f1.name = \"Den\""))
	testing.expect_value(t, contents(folder, "roaming", "usage.json"), `{"abc":{"count":1,"last":1}}`)
}

@(test)
nothing_is_saved_before_the_first_load_or_before_starting :: proc(t: ^testing.T) {
	folder := folder_for(t)
	defer os.remove_all(folder)
	a := open(folder)
	defer close(a)
	model.emit(&a.model, model.Fx_Persist{target = .Snapshot})
	testing.expect_value(t, run_effects(a), 1)
	shell.persist_flush(a.persist)
	testing.expect_value(t, contents(folder, "local", "library.json"), "<missing>")

	idle: app.App
	defer delete(idle.model.effects)
	model.emit(&idle.model, model.Fx_Persist{target = .Settings})
	run_effects(&idle)
	testing.expect(t, idle.persist == nil)
}

@(test)
files_go_where_the_mac_puts_them_and_not_at_all_for_someone_elses_server :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	places := app.Persist_Places {
		settings_folder = `C:\R\Kura`,
		cache_folder    = `C:\L\Kura`,
	}
	paths := app.persist_paths(places)
	testing.expect_value(t, paths[.Settings], `C:\R\Kura\settings.ini`)
	testing.expect_value(t, paths[.Usage], `C:\R\Kura\usage.json`)
	testing.expect_value(t, paths[.Snapshot], `C:\L\Kura\library.json`)
	places.library = "/tmp/kura"
	testing.expect_value(t, app.persist_paths(places)[.Snapshot], `C:\L\Kura\library-28e4f6765cf1.json`)
	places.external_server = "http://127.0.0.1:7878"
	paths = app.persist_paths(places)
	testing.expect_value(t, paths[.Snapshot], "")
	testing.expect_value(t, paths[.Settings], `C:\R\Kura\settings.ini`)
	testing.expect_value(t, app.persist_paths({}), app.Persist_Paths{})

	if os.get_env(app.STATE_VARIABLE, context.temp_allocator) == "" {
		harness := app.persist_places({harness = "smoke.kscript", out = `C:\out`})
		testing.expect_value(t, harness.settings_folder, `C:\out\state`)
		testing.expect_value(t, harness.cache_folder, `C:\out\state`)
		testing.expect_value(t, app.persist_places({harness = "smoke.kscript"}).settings_folder, "")
	}
}

@(test)
a_full_disk_is_told_apart_from_a_folder_that_refuses :: proc(t: ^testing.T) {
	testing.expect_value(t, app.save_failure(0), model.Save_Failure.None)
	testing.expect_value(t, app.save_failure(39), model.Save_Failure.Disk_Full)
	testing.expect_value(t, app.save_failure(112), model.Save_Failure.Disk_Full)
	testing.expect_value(t, app.save_failure(1295), model.Save_Failure.Disk_Full)
	testing.expect_value(t, app.save_failure(5), model.Save_Failure.Refused)
}

@(test)
a_save_lost_while_closing_is_still_known_after_it :: proc(t: ^testing.T) {
	folder := folder_for(t)
	defer os.remove_all(folder)
	a := open(folder)
	defer close(a)
	testing.expect(t, os.make_directory_all(fmt.tprintf("%s\\roaming\\settings.ini\\held", folder)) == nil)
	model.emit(&a.model, model.Fx_Persist{target = .Settings})
	run_effects(a)
	app.persist_stop(a)
	notice, failing := model.saves_notice(&a.model)
	testing.expect(t, failing)
	testing.expect_value(t, notice.text, "Can't save your settings")
}
