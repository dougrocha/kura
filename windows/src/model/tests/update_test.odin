package model_tests

import "core:testing"
import model ".."

@(test)
every_message_and_command_changes_the_revision_but_none_does_not :: proc(t: ^testing.T) {
	m: model.Model
	defer model.destroy(&m)
	model.update(&m, model.Events_Poke{}, 7)
	testing.expect(t, m.library.reload_dirty)
	testing.expect_value(t, m.revision, 1)
	model.command(&m, .None, 8)
	testing.expect_value(t, m.revision, 1)
	testing.expect_value(t, len(m.effects), 1)
}

@(test)
the_app_commands_reach_the_window :: proc(t: ^testing.T) {
	m: model.Model
	defer model.destroy(&m)
	for wanted in ([]struct{cmd: model.Command, action: model.Window_Action}{{.Quit, .Quit}, {.Show_Main_Window, .Show_Main}, {.Restart_App, .Relaunch}, {.Find, .Focus_Search}}) {
		clear(&m.effects)
		model.command(&m, wanted.cmd, 0)
		testing.expect_value(t, len(m.effects), 1)
		testing.expect_value(t, m.effects[0].(model.Fx_Window).action, wanted.action)
	}
}

@(test)
request_tags_the_call_with_its_args_type :: proc(t: ^testing.T) {
	m: model.Model
	defer delete(m.effects)
	model.request(&m, .Devices, model.Patch_Name{hash = "abc", name = "cat"}, key = 3, generation = 4)
	fx, ok := m.effects[0].(model.Fx_Http)
	testing.expect(t, ok)
	testing.expect_value(t, fx.tag.owner, model.Request_Owner.Devices)
	testing.expect_value(t, fx.tag.call, typeid_of(model.Patch_Name))
	testing.expect_value(t, fx.tag.key, model.Image_Key(3))
	testing.expect_value(t, fx.tag.generation, 4)
	testing.expect_value(t, fx.tag.item, -1)
	testing.expect_value(t, fx.args.(model.Patch_Name).name, "cat")
}
