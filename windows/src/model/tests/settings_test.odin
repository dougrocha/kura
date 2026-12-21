package model_tests

import "core:mem/virtual"
import "core:strings"
import "core:testing"
import model ".."

@(private = "file")
written :: proc(s: model.Settings) -> string {
	b := strings.builder_make(context.temp_allocator)
	model.settings_write(&b, s)
	return strings.to_string(b)
}

@(test)
defaults_follow_rex :: proc(t: ^testing.T) {
	s := model.settings_default()
	testing.expect_value(t, s.appearance, model.Appearance.Auto)
	testing.expect(t, s.use_system_accent)
	testing.expect(t, !s.disable_animations)
	testing.expect(t, s.show_tray_icon)
	testing.expect(t, s.minimize_to_tray_on_quit)
	testing.expect(t, s.restore_window_position)
	testing.expect(t, !s.start_with_windows)
	testing.expect_value(t, s.updates, model.Update_Check.Automatically)
	testing.expect_value(t, s.play_gifs, model.Play_Gifs.When_Selected)
	testing.expect(t, !s.quick_pick_enabled)
	testing.expect_value(t, s.sidebar_width, 260)
	testing.expect(t, model.settings_restored_placement(s) == nil)
}

@(test)
the_file_uses_rex_names_and_groups :: proc(t: ^testing.T) {
	text := written(model.settings_default())
	expected := []string {
		"theme                    = auto # auto | dark | light\n",
		"use_system_accent_color  = true\n",
		"disable_animations       = false\n",
		"restore_window_position  = true\n",
		"[updates]\ncheck_frequency          = automatic # automatic | manual\n",
		"[win32]\nshow_tray_icon           = true\nminimize_to_tray_on_quit = true\n",
		"[quick_pick]\nenabled                  = false\n",
		"[keybinds]\nquick_pick               = ctrl+alt+k\nadd_images               = ctrl+o\nfind                     = ctrl+f\nreload                   = ctrl+r\nrename                   = f2\ndelete                   = delete\n",
	}
	for line in expected do testing.expectf(t, strings.contains(text, line), "missing %q in\n%s", line, text)
	testing.expect(t, !strings.contains(text, "\nx "))
}

@(test)
every_setting_survives_a_relaunch :: proc(t: ^testing.T) {
	s := model.settings_default()
	s.appearance = .Dark
	s.use_system_accent = false
	s.disable_animations = true
	s.play_gifs = .Never
	s.quick_pick_enabled = true
	s.show_tray_icon = false
	s.minimize_to_tray_on_quit = false
	s.restore_window_position = false
	s.start_with_windows = true
	s.updates = .Never
	s.sidebar_width = 312
	s.placement = {x = -1200, y = 40, width = 1100, height = 720, maximized = true, saved = true}
	s.keys[.Reload] = nil
	s.keys[.Find] = model.Key_Combo{model.VK_OEM_2, {.Ctrl, .Shift}}
	back, problems := model.settings_parse(written(s), context.temp_allocator)
	testing.expect_value(t, len(problems), 0)
	testing.expect(t, back == s)
}

@(test)
a_hand_edited_file_keeps_defaults_for_what_it_gets_wrong :: proc(t: ^testing.T) {
	text := "# mine\r\n" +
		"theme = dark # auto | dark | light\r\n" +
		"play_gifs = sometimes\n" +
		"colour = red\n" +
		"[win32\n" +
		"just words\n" +
		"[win32]\n" +
		"show_tray_icon = false\n" +
		"[keybinds]\n" +
		"find = ctrl+banana\n" +
		"reload =\n" +
		"rename = alt+#\n" +
		"[]\n" +
		"disable_animations = true\n" +
		"[window]\n" +
		"maximized = true\n"
	s, problems := model.settings_parse(text, context.temp_allocator)
	testing.expect_value(t, s.appearance, model.Appearance.Dark)
	testing.expect_value(t, s.play_gifs, model.Play_Gifs.When_Selected)
	testing.expect(t, !s.show_tray_icon)
	testing.expect_value(t, s.keys[.Find], model.key_default(.Find))
	testing.expect(t, s.keys[.Reload] == nil)
	testing.expect_value(t, s.keys[.Rename], model.key_default(.Rename))
	testing.expect(t, s.disable_animations)
	testing.expect(t, !s.placement.saved)
	lines := make([dynamic]int, context.temp_allocator)
	for problem in problems do append(&lines, problem.line)
	testing.expect_value(t, len(lines), 6)
	want := []int{3, 4, 5, 6, 10, 12}
	for line, i in want do if i < len(lines) do testing.expect_value(t, lines[i], line)
}

@(test)
changing_a_setting_asks_only_for_what_it_touches :: proc(t: ^testing.T) {
	m: model.Model
	defer delete(m.effects)
	m.settings = model.settings_default()
	next := m.settings
	model.settings_update(&m, next)
	testing.expect_value(t, len(m.effects), 0)
	testing.expect_value(t, m.revision, 0)

	next.show_tray_icon = false
	model.settings_update(&m, next)
	testing.expect_value(t, len(m.effects), 2)
	testing.expect_value(t, m.effects[0].(model.Fx_Tray).visible, false)
	testing.expect_value(t, m.effects[1].(model.Fx_Persist).target, model.Persist_Target.Settings)

	next.start_with_windows = true
	next.disable_animations = true
	model.settings_update(&m, next)
	testing.expect_value(t, len(m.effects), 4)
	testing.expect_value(t, m.effects[2].(model.Fx_Autostart).enabled, true)
	_, persisted := m.effects[3].(model.Fx_Persist)
	testing.expect(t, persisted)
	testing.expect_value(t, m.revision, 2)

	clear(&m.effects)
	model.settings_apply(&m)
	testing.expect_value(t, len(m.effects), 3)
	testing.expect_value(t, m.effects[0].(model.Fx_Tray).visible, false)
	testing.expect_value(t, m.effects[1].(model.Fx_Autostart).enabled, true)
	testing.expect(t, m.effects[2].(model.Fx_Hotkey).combo == nil)
}

@(test)
closing_hides_to_the_tray_only_with_a_tray_icon :: proc(t: ^testing.T) {
	s := model.settings_default()
	testing.expect_value(t, model.settings_close_action(s), model.Window_Action.Hide_Main)
	s.show_tray_icon = false
	testing.expect_value(t, model.settings_close_action(s), model.Window_Action.Quit)
	s.show_tray_icon = true
	s.minimize_to_tray_on_quit = false
	testing.expect_value(t, model.settings_close_action(s), model.Window_Action.Quit)
}

@(test)
the_window_comes_back_where_it_was_only_when_asked :: proc(t: ^testing.T) {
	m: model.Model
	defer delete(m.effects)
	m.settings = model.settings_default()
	placement := model.Window_Placement{x = 10, y = 20, width = 900, height = 600}
	model.settings_remember_window(&m, placement, 280)
	restored, ok := model.settings_restored_placement(m.settings).?
	testing.expect(t, ok)
	testing.expect_value(t, restored.width, 900)
	testing.expect_value(t, m.settings.sidebar_width, 280)
	m.settings.restore_window_position = false
	testing.expect(t, model.settings_restored_placement(m.settings) == nil)
}

@(private = "file")
msg_arena :: proc() -> ^virtual.Arena {
	return new(virtual.Arena)
}

@(test)
picking_a_library_folder_patches_the_server_and_restarts_it :: proc(t: ^testing.T) {
	m: model.Model
	defer model.library_destroy(&m)
	defer model.settings_destroy(&m)
	defer delete(m.effects)
	m.library.connection = model.Ready{owned = true}

	picked := msg_arena()
	path := strings.clone(`D:\Memes`, virtual.arena_allocator(picked))
	model.update(&m, model.Folder_Picked{arena = picked, path = path}, 0)
	http := m.effects[0].(model.Fx_Http)
	patch := http.args.(model.Patch_Config)
	testing.expect_value(t, patch.key, "library")
	testing.expect_value(t, patch.value.?, `D:\Memes`)

	failed := msg_arena()
	failed_tag := http.tag
	model.update(&m, model.Request_Failed{tag = failed_tag, arena = failed, error = {code = "bad_library", message = "That folder can't hold a library."}}, 0)
	testing.expect(t, m.revision > 0)
	testing.expect_value(t, m.config_error, "That folder can't hold a library.")
	model.update(&m, model.Request_Failed{tag = {owner = .Settings, call = typeid_of(model.Get_Images)}}, 0)
	testing.expect_value(t, m.config_error, "That folder can't hold a library.")

	loaded := msg_arena()
	config := model.Server_Config{library = strings.clone(`D:\Memes`, virtual.arena_allocator(loaded))}
	model.update(&m, model.Config_Loaded{tag = failed_tag, arena = loaded, config = config}, 0)
	testing.expect_value(t, m.config_error, "")
	testing.expect_value(t, m.config.?.library, `D:\Memes`)
	_, restarted := m.effects[1].(model.Fx_Server)
	testing.expect(t, restarted)
	testing.expect(t, model.is_starting(&m))

	count := len(m.effects)
	model.update(&m, model.Config_Loaded{tag = {owner = .Settings, call = typeid_of(model.Get_Config)}, arena = msg_arena()}, 0)
	testing.expect_value(t, len(m.effects), count)

	testing.expect(t, !model.settings_hides_after_copy(&m))
	model.settings_set_close_after_copy(&m, true)
	testing.expect(t, model.settings_hides_after_copy(&m))
	close_tag := m.effects[len(m.effects) - 1].(model.Fx_Http).tag
	refused := model.Request_Failed{tag = close_tag, arena = msg_arena(), error = {code = "invalid_config"}}
	model.update(&m, refused, 0)
	testing.expect(t, m.close_after_copy_wanted == nil)
	testing.expect_value(t, m.config_error, "invalid_config")
	testing.expect(t, !model.settings_hides_after_copy(&m))
	model.update(&m, model.Config_Loaded{tag = close_tag, arena = msg_arena(), config = {close_after_copy = true}}, 0)
	testing.expect_value(t, m.config_error, "")
	testing.expect(t, model.settings_hides_after_copy(&m))

	model.settings_set_close_after_copy(&m, false)
	close_patch := m.effects[len(m.effects) - 1].(model.Fx_Http).args.(model.Patch_Config)
	testing.expect_value(t, close_patch.key, "pick.close_after_copy")
	testing.expect_value(t, close_patch.value.?, "false")
	model.settings_use_default_library(&m)
	default_patch := m.effects[len(m.effects) - 1].(model.Fx_Http).args.(model.Patch_Config)
	testing.expect(t, default_patch.value == nil)
}

@(test)
a_sheet_opens_once_and_dropping_it_leaves_the_others :: proc(t: ^testing.T) {
	m: model.Model
	defer model.settings_destroy(&m)
	model.sheet_push(&m, {kind = .Pairing})
	model.sheet_push(&m, {kind = .Confirm_Delete, key = 1})
	model.sheet_push(&m, {kind = .Confirm_Delete, key = 2})
	testing.expect_value(t, len(m.popups.sheets), 2)
	testing.expect_value(t, m.popups.sheets[1].key, model.Image_Key(1))
	model.sheet_drop(&m, .Pairing)
	testing.expect(t, !model.sheet_shown(&m, .Pairing) && model.sheet_shown(&m, .Confirm_Delete))
}
