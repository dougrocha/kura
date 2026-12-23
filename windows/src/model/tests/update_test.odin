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
	model.command(&m, .Add_Images, 9)
	testing.expect_value(t, m.revision, 2)
	testing.expect_value(t, len(m.effects), 2)
}
