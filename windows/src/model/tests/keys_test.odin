package model_tests

import "core:strings"
import "core:testing"
import model ".."

@(private = "file")
ctrl_shift_k :: model.Key_Combo{'K', {.Ctrl, .Shift}}

@(private = "file")
settings_model :: proc() -> model.Model {
	m: model.Model
	m.settings = model.settings_default()
	return m
}

@(private = "file")
relaunch :: proc(m: ^model.Model) -> model.Settings {
	b := strings.builder_make(context.temp_allocator)
	model.settings_write(&b, m.settings)
	s, problems := model.settings_parse(strings.to_string(b), context.temp_allocator)
	assert(len(problems) == 0)
	return s
}

@(private = "file")
hotkey_effects :: proc(m: ^model.Model) -> (n: int) {
	for fx in m.effects do if _, ok := fx.(model.Fx_Hotkey); ok do n += 1
	return
}

@(test)
windows_keeps_its_own_shortcuts :: proc(t: ^testing.T) {
	testing.expect_value(t, model.key_reserved({'L', {.Win}}), model.Key_Owner.Windows)
	testing.expect_value(t, model.key_reserved({model.VK_DELETE, {.Ctrl, .Alt}}), model.Key_Owner.Windows)
	testing.expect_value(t, model.key_reserved({model.VK_TAB, {.Alt}}), model.Key_Owner.Windows)
	testing.expect_value(t, model.key_reserved({model.VK_F4, {.Alt}}), model.Key_Owner.Windows)
	testing.expect_value(t, model.key_reserved({model.VK_ESCAPE, {.Ctrl, .Shift}}), model.Key_Owner.Windows)
	testing.expect_value(t, model.key_reserved({'S', {.Win, .Shift}}), model.Key_Owner.Windows)
	testing.expect_value(t, model.key_reserved({model.VK_LEFT, {.Win}}), model.Key_Owner.Windows)
	testing.expect_value(t, model.key_reserved({'3', {.Win}}), model.Key_Owner.Windows)
	testing.expect_value(t, model.key_reserved({model.VK_F12, {}}), model.Key_Owner.Windows)
	testing.expect_value(t, model.key_reserved({'C', {.Ctrl}}), model.Key_Owner.Kura)
	testing.expect_value(t, model.key_reserved({'V', {.Ctrl}}), model.Key_Owner.Kura)
	testing.expect_value(t, model.key_reserved({model.VK_OEM_COMMA, {.Ctrl}}), model.Key_Owner.Kura)
	testing.expect_value(t, model.key_reserved(ctrl_shift_k), model.Key_Owner.None)
	testing.expect_value(t, model.key_reserved({model.VK_OEM_3, {.Win}}), model.Key_Owner.None)
	testing.expect_value(t, model.key_reserved({'L', {.Ctrl, .Alt}}), model.Key_Owner.None)
	for cmd in model.KEY_COMMANDS {
		c, ok := model.key_default(cmd).?
		testing.expect(t, ok)
		testing.expect_value(t, model.key_reserved(c), model.Key_Owner.None)
		testing.expect_value(t, model.key_recorder_input(c), model.Recorder_Input.Record)
	}
}

@(test)
a_changed_shortcut_survives_a_relaunch :: proc(t: ^testing.T) {
	m := settings_model()
	defer delete(m.effects)
	model.keys_assign(&m, .Find, ctrl_shift_k)
	testing.expect_value(t, relaunch(&m).keys[.Find], ctrl_shift_k)
}

@(test)
a_cleared_shortcut_stays_cleared_after_a_relaunch :: proc(t: ^testing.T) {
	m := settings_model()
	defer delete(m.effects)
	model.keys_assign(&m, .Reload, nil)
	s := relaunch(&m)
	testing.expect(t, s.keys[.Reload] == nil)
	testing.expect(t, !model.key_is_default(s, .Reload))
}

@(test)
setting_the_default_again_counts_as_default :: proc(t: ^testing.T) {
	m := settings_model()
	defer delete(m.effects)
	model.keys_assign(&m, .Find, ctrl_shift_k)
	testing.expect(t, !model.key_is_default(m.settings, .Find))
	model.keys_assign(&m, .Find, model.key_default(.Find))
	testing.expect(t, model.key_is_default(m.settings, .Find))
}

@(test)
a_combo_another_command_uses_is_a_conflict :: proc(t: ^testing.T) {
	m := settings_model()
	defer delete(m.effects)
	find := model.key_default(.Find).?
	testing.expect_value(t, model.key_conflict(m.settings, find, .Reload), model.Command.Find)
	testing.expect_value(t, model.key_conflict(m.settings, find, .Find), model.Command.None)
	testing.expect_value(t, model.key_match(m.settings, find), model.Command.Find)
	testing.expect_value(t, model.key_match(m.settings, model.key_default(.Quick_Pick).?), model.Command.None)

	outcome := model.keys_assign(&m, .Reload, find)
	conflict, is_conflict := outcome.(model.Key_Conflict)
	testing.expect(t, is_conflict)
	testing.expect_value(t, conflict.other, model.Command.Find)
	testing.expect(t, model.key_is_default(m.settings, .Reload))
	model.keys_replace(&m, .Reload, conflict)
	testing.expect_value(t, m.settings.keys[.Reload], find)
	testing.expect(t, m.settings.keys[.Find] == nil)
}

@(test)
a_reserved_combo_is_refused_and_changes_nothing :: proc(t: ^testing.T) {
	m := settings_model()
	defer delete(m.effects)
	outcome := model.keys_assign(&m, .Quick_Pick, model.Key_Combo{'L', {.Win}})
	reserved, is_reserved := outcome.(model.Key_Reserved)
	testing.expect(t, is_reserved)
	testing.expect_value(t, reserved.owner, model.Key_Owner.Windows)
	testing.expect(t, !m.settings.quick_pick_enabled)
	testing.expect_value(t, len(m.effects), 0)
	_, kura := model.keys_assign(&m, .Find, model.Key_Combo{'V', {.Ctrl}}).(model.Key_Reserved)
	testing.expect(t, kura)
}

@(test)
changing_quick_pick_reregisters_only_for_quick_pick :: proc(t: ^testing.T) {
	m := settings_model()
	defer delete(m.effects)
	m.settings.quick_pick_enabled = true
	model.keys_assign(&m, .Quick_Pick, ctrl_shift_k)
	model.keys_assign(&m, .Quick_Pick, model.key_default(.Quick_Pick))
	model.keys_assign(&m, .Find, ctrl_shift_k)
	testing.expect_value(t, hotkey_effects(&m), 2)
	last: model.Fx_Hotkey
	for fx in m.effects do if hotkey, ok := fx.(model.Fx_Hotkey); ok do last = hotkey
	testing.expect_value(t, last.combo, model.key_default(.Quick_Pick))
}

@(test)
quick_pick_is_off_until_turned_on_and_stays_on_after_a_relaunch :: proc(t: ^testing.T) {
	m := settings_model()
	defer delete(m.effects)
	testing.expect(t, !m.settings.quick_pick_enabled)
	testing.expect(t, model.key_shown(m.settings, .Quick_Pick) == nil)
	model.keys_assign(&m, .Quick_Pick, model.key_default(.Quick_Pick))
	testing.expect(t, m.settings.quick_pick_enabled)
	testing.expect_value(t, hotkey_effects(&m), 1)
	testing.expect(t, relaunch(&m).quick_pick_enabled)

	model.keys_assign(&m, .Quick_Pick, nil)
	testing.expect(t, !m.settings.quick_pick_enabled)
	testing.expect_value(t, m.settings.keys[.Quick_Pick], model.key_default(.Quick_Pick))
	testing.expect_value(t, hotkey_effects(&m), 2)
	last := m.effects[len(m.effects) - 2].(model.Fx_Hotkey)
	testing.expect(t, last.combo == nil)
}

@(test)
restore_defaults_turns_quick_pick_back_on :: proc(t: ^testing.T) {
	m := settings_model()
	defer delete(m.effects)
	testing.expect(t, model.key_can_restore_defaults(m.settings))
	model.keys_assign(&m, .Rename, nil)
	model.keys_reset_all(&m)
	testing.expect(t, m.settings.quick_pick_enabled)
	testing.expect(t, model.key_is_default(m.settings, .Rename))
	testing.expect(t, !model.key_can_restore_defaults(m.settings))
}

@(test)
labels_use_windows_names_and_order :: proc(t: ^testing.T) {
	cases := []struct {
		c:     model.Key_Combo,
		label: string,
		text:  string,
	} {
		{model.key_default(.Quick_Pick).?, "Ctrl+Alt+K", "ctrl+alt+k"},
		{model.key_default(.Delete).?, "Del", "delete"},
		{model.key_default(.Rename).?, "F2", "f2"},
		{ctrl_shift_k, "Ctrl+Shift+K", "ctrl+shift+k"},
		{{'S', {.Shift, .Win}}, "Win+Shift+S", "win+shift+s"},
		{{model.VK_OEM_3, {.Win}}, "Win+`", "win+`"},
		{{model.VK_OEM_COMMA, {.Ctrl}}, "Ctrl+,", "ctrl+comma"},
		{{model.VK_OEM_PLUS, {.Ctrl}}, "Ctrl+=", "ctrl+="},
		{{model.VK_RETURN, {.Ctrl, .Alt, .Shift}}, "Ctrl+Alt+Shift+Enter", "ctrl+alt+shift+enter"},
		{{model.VK_NEXT, {.Ctrl}}, "Ctrl+PgDn", "ctrl+pgdn"},
		{{0x70 + 23, {.Alt}}, "Alt+F24", "alt+f24"},
		{{'7', {.Ctrl}}, "Ctrl+7", "ctrl+7"},
		{{0x6A, {.Ctrl}}, "Ctrl+vk106", "ctrl+vk106"},
	}
	for want in cases {
		testing.expect_value(t, model.key_label(want.c, context.temp_allocator), want.label)
		b := strings.builder_make(context.temp_allocator)
		model.key_write(&b, want.c)
		testing.expect_value(t, strings.to_string(b), want.text)
		back, ok := model.key_parse(want.text)
		testing.expect(t, ok)
		testing.expect_value(t, back, want.c)
	}
	parsed, ok := model.key_parse("Control+Super+DEL")
	testing.expect(t, ok)
	testing.expect_value(t, parsed, model.Key_Combo{model.VK_DELETE, {.Ctrl, .Win}})
	plus, plus_ok := model.key_parse("ctrl++")
	testing.expect(t, plus_ok)
	testing.expect_value(t, plus, model.Key_Combo{model.VK_OEM_PLUS, {.Ctrl}})
	bad_texts := []string{"", "ctrl+", "hyper+k", "ctrl+f25", "ctrl+banana", "ctrl+alt"}
	for bad in bad_texts {
		_, bad_ok := model.key_parse(bad)
		testing.expectf(t, !bad_ok, "%q should not parse", bad)
	}
}

@(test)
the_recorder_needs_a_modifier_or_a_key_that_types_nothing :: proc(t: ^testing.T) {
	testing.expect_value(t, model.key_recorder_input({model.VK_ESCAPE, {}}), model.Recorder_Input.Cancel)
	testing.expect_value(t, model.key_recorder_input({model.VK_BACK, {}}), model.Recorder_Input.Clear)
	testing.expect_value(t, model.key_recorder_input({model.VK_CONTROL, {.Ctrl}}), model.Recorder_Input.Reject)
	testing.expect_value(t, model.key_recorder_input({'A', {}}), model.Recorder_Input.Reject)
	testing.expect_value(t, model.key_recorder_input({'A', {.Shift}}), model.Recorder_Input.Reject)
	testing.expect_value(t, model.key_recorder_input({'A', {.Alt}}), model.Recorder_Input.Record)
	testing.expect_value(t, model.key_recorder_input({model.VK_ESCAPE, {.Ctrl}}), model.Recorder_Input.Record)
	testing.expect_value(t, model.key_recorder_input({0x74, {}}), model.Recorder_Input.Record)
	testing.expect_value(t, model.key_recorder_input({model.VK_DELETE, {}}), model.Recorder_Input.Record)
}

@(test)
no_two_default_shortcuts_collide :: proc(t: ^testing.T) {
	used := make([dynamic]model.Key_Combo, context.temp_allocator)
	for cmd in model.KEY_COMMANDS do append(&used, model.key_default(cmd).?)
	for action in model.Launcher_Action do append(&used, model.launcher_action_shortcut(action))
	append(&used, model.LAUNCHER_ACTIONS_KEY, model.LAUNCHER_SECONDARY_KEY)
	for a, i in used {
		for b in used[i + 1:] {
			testing.expectf(t, a != b, "used twice: %s", model.key_label(a, context.temp_allocator))
		}
	}
}

@(test)
a_taken_hotkey_is_remembered_until_quick_pick_changes :: proc(t: ^testing.T) {
	m := settings_model()
	defer delete(m.effects)
	m.settings.quick_pick_enabled = true
	before := m.revision
	model.update(&m, model.Hotkey_Registered{ok = false}, 0)
	testing.expect(t, m.revision > before)
	testing.expect(t, m.hotkey_taken)
	model.keys_assign(&m, .Quick_Pick, ctrl_shift_k)
	testing.expect(t, !m.hotkey_taken)
	model.update(&m, model.Hotkey_Registered{ok = true}, 0)
	testing.expect(t, !m.hotkey_taken)
	m.settings.quick_pick_enabled = false
	model.update(&m, model.Hotkey_Registered{ok = false}, 0)
	testing.expect(t, !m.hotkey_taken)
}
