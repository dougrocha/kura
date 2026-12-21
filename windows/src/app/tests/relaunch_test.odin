package app_tests

import "core:strings"
import "core:testing"
import app ".."
import "../../model"
import "veil:platform"

@(private = "file")
opened :: proc(window: ^platform.Window) -> ^app.App {
	state := new(app.App)
	state.opened = true
	state.hosts[.Main].window = window
	state.model.settings = model.settings_default()
	return state
}

@(private = "file")
close :: proc(state: ^app.App) {
	model.library_destroy(&state.model)
	delete(state.model.effects)
	free(state)
}

@(test)
the_handoff_survives_the_trip_through_the_environment :: proc(t: ^testing.T) {
	sent := app.Handoff {
		place = {search = "caf\u00e9 \"q\" \\ \U0001F431", selected = "abc123", settings_open = true, pane = .Devices},
		window = .Minimized,
		lost = true,
	}
	text := app.handoff_write(sent, context.temp_allocator)
	testing.expect_value(t, app.handoff_read(text, context.temp_allocator), sent)
	testing.expect_value(t, app.handoff_read("", context.temp_allocator), app.Handoff{})
	testing.expect_value(t, app.handoff_read("{\"place\":{\"search\":", context.temp_allocator), app.Handoff{})
	testing.expect_value(t, app.handoff_read("[1]", context.temp_allocator), app.Handoff{})
	strange := app.handoff_read("{\"place\":{\"settings_open\":true,\"pane\":77}}", context.temp_allocator)
	testing.expect_value(t, strange.place, model.Place{settings_open = true})
}

@(test)
the_new_app_opens_the_way_the_old_one_was_left :: proc(t: ^testing.T) {
	window := platform.Window{visible = true, active = true}
	testing.expect_value(t, app.window_state(&window), app.Window_State.Active)
	window.active = false
	testing.expect_value(t, app.window_state(&window), app.Window_State.Shown)
	window.minimized = true
	testing.expect_value(t, app.window_state(&window), app.Window_State.Minimized)
	window.visible = false
	testing.expect_value(t, app.window_state(&window), app.Window_State.Hidden)

	state := opened(&window)
	defer close(state)
	testing.expect_value(t, app.handoff_of(state).window, app.Window_State.Hidden)
	state.opened = false
	state.resumed.window = .Shown
	testing.expect_value(t, app.handoff_of(state).window, app.Window_State.Shown)
}

@(test)
relaunching_repeats_only_what_should_be_repeated :: proc(t: ^testing.T) {
	links: [dynamic]string
	defer delete(links)
	append(&links, "kura://pair?key=1")
	plain := app.relaunch_arguments({links = links}, false, context.temp_allocator)
	testing.expect_value(t, strings.join(plain, " ", context.temp_allocator), "--resume")
	hidden := app.relaunch_arguments({windowed = true}, true, context.temp_allocator)
	testing.expect_value(t, strings.join(hidden, " ", context.temp_allocator), "--resume --windowed --tray")
}

@(test)
only_a_quick_second_loss_stops_the_relaunching :: proc(t: ^testing.T) {
	testing.expect(t, !app.lost_again({}, 5))
	testing.expect(t, !app.lost_again({lost = false, at = 100}, 101))
	testing.expect(t, app.lost_again({lost = true, at = 100}, 159))
	testing.expect(t, !app.lost_again({lost = true, at = 100}, 160))
}

@(test)
only_a_lost_device_or_surface_counts_as_a_loss :: proc(t: ^testing.T) {
	testing.expect(t, app.is_graphics_loss("[Vulkan Failure] Vulkan Error: ERROR_DEVICE_LOST"))
	testing.expect(t, app.is_graphics_loss("vkAcquireNextImageKHR failed: ERROR_SURFACE_LOST_KHR"))
	testing.expect(t, !app.is_graphics_loss("[Vulkan Failure] Vulkan Error: ERROR_OUT_OF_DEVICE_MEMORY"))
	testing.expect(t, !app.is_graphics_loss("index out of range"))
}

@(test)
an_update_relaunches_by_itself_only_while_no_window_shows :: proc(t: ^testing.T) {
	window := platform.Window{visible = true}
	panel: platform.Window
	state := opened(&window)
	defer close(state)
	state.hosts[.Quick_Pick].window = &panel
	state.model.update_ready = true
	state.now = 100
	app.updater_settle(state)
	testing.expect(t, !state.quit)
	window.visible = false
	panel.visible = true
	app.updater_settle(state)
	testing.expect(t, !state.quit)
	panel.visible = false
	app.updater_settle(state)
	testing.expect(t, state.quit && state.relaunch)
	testing.expect_value(t, app.handoff_of(state).window, app.Window_State.Hidden)
}
