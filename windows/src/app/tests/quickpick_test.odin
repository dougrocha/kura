package app_tests

import "core:os"
import win "core:sys/windows"
import "core:testing"
import app ".."
import "../../model"
import "../../shell"
import "veil:platform"

@(private = "file")
OTHER_APP :: uintptr(7)

@(private = "file")
Desk :: struct {
	using state: app.App,
	at:          uintptr,
	elevated:    bool,
	pressed:     int,
}

@(private = "file", thread_local)
desk: ^Desk

@(private = "file")
desk_new :: proc() -> ^Desk {
	desk = new(Desk)
	desk.background = true
	desk.model.settings = model.settings_default()
	desk.quick_pick.over = win.HWND(OTHER_APP)
	desk.quick_pick.front = {
		window = proc() -> win.HWND {return win.HWND(desk.at)},
		is_elevated = proc(window: win.HWND) -> bool {return desk.elevated},
		held = proc() -> shell.Held_Keys {return .None},
		press_paste = proc(window: win.HWND) -> bool {
			desk.pressed += 1
			return true
		},
	}
	return desk
}

@(private = "file")
desk_drop :: proc(d: ^Desk) {
	app.quick_pick_close(d)
	model.release_posted(&d.model)
	delete(d.mailbox.items)
	delete(d.model.effects)
	delete(d.fake_clipboard)
	free(d)
}

@(private = "file")
answers :: proc(d: ^Desk) -> model.Msg {
	defer clear(&d.mailbox.items)
	return len(d.mailbox.items) == 1 ? d.mailbox.items[0] : nil
}

@(private = "file")
picture :: proc(t: ^testing.T, name: string) -> string {
	folder, _ := os.temp_directory(context.temp_allocator)
	path, _ := os.join_path({folder, name}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, "GIF89a") == nil)
	return path
}

@(test)
a_paste_types_only_into_the_app_that_was_in_front :: proc(t: ^testing.T) {
	d := desk_new()
	defer desk_drop(d)
	paste := model.Fx_Paste {
		key = 3,
	}

	d.now = 10
	app.paste_effect(d, paste)
	testing.expect(t, answers(d) == nil && d.pressed == 0)
	testing.expect_value(t, app.quick_pick_wait(d), shell.PASTE_RETRY_MS)
	d.at = OTHER_APP
	d.now = 10.05
	app.paste_advance(d)
	testing.expect_value(t, answers(d).(model.Paste_Done), model.Paste_Done{key = 3, outcome = .Pasted})
	testing.expect_value(t, d.pressed, 1)
	testing.expect_value(t, app.quick_pick_wait(d), app.WAIT_FOREVER)

	d.at = 0
	app.paste_effect(d, paste)
	d.now += shell.PASTE_PATIENCE
	app.paste_advance(d)
	testing.expect_value(t, answers(d).(model.Paste_Done).outcome, model.Paste_Outcome.Failed)
	testing.expect_value(t, d.pressed, 1)
}

@(test)
a_paste_that_cannot_reach_the_app_only_copies :: proc(t: ^testing.T) {
	d := desk_new()
	defer desk_drop(d)
	paste := model.Fx_Paste {
		key = 3,
	}

	d.elevated = true
	app.paste_effect(d, paste)
	testing.expect_value(t, answers(d).(model.Paste_Done).outcome, model.Paste_Outcome.Copied_Only)

	d.quick_pick.over = nil
	app.paste_effect(d, paste)
	testing.expect_value(t, answers(d).(model.Paste_Done), model.Paste_Done{key = 3, outcome = .Copied_Here})

	testing.expect_value(t, d.pressed, 0)
}

@(test)
a_paste_copies_first_and_says_whether_it_could :: proc(t: ^testing.T) {
	d := desk_new()
	defer desk_drop(d)
	path := picture(t, "kura-quick-pick-copy.gif")
	defer os.remove(path)
	app.copy_effect(d, model.Fx_Clipboard_Write{key = 3, generation = 9, path = path})
	testing.expect_value(t, answers(d).(model.Clipboard_Written), model.Clipboard_Written{generation = 9, ok = true})
	testing.expect_value(t, d.fake_clipboard, "image.gif")
	app.copy_effect(d, model.Fx_Clipboard_Write{key = 3, generation = 9, path = `C:\no such folder\gone.gif`})
	testing.expect_value(t, answers(d).(model.Clipboard_Written), model.Clipboard_Written{generation = 9})
}

@(test)
the_panel_is_as_tall_as_its_rows :: proc(t: ^testing.T) {
	testing.expect_value(t, app.quick_pick_size(0, 1), [2]i32{720, 217})
	testing.expect_value(t, app.quick_pick_size(5, 1), [2]i32{720, 270})
	testing.expect_value(t, app.quick_pick_size(6, 1), [2]i32{720, 437})
	testing.expect_value(t, app.quick_pick_size(12, 1), [2]i32{720, 604})
	testing.expect_value(t, app.quick_pick_size(60, 1), [2]i32{720, 604})
	testing.expect_value(t, app.quick_pick_size(60, 1.5), [2]i32{1080, 904})
}

@(test)
an_update_waits_for_a_paste_to_finish :: proc(t: ^testing.T) {
	d := desk_new()
	defer desk_drop(d)
	window: platform.Window
	d.hosts[.Main].window = &window
	d.model.update_ready = true
	d.now = 100
	app.paste_effect(d, model.Fx_Paste{key = 3})
	app.updater_settle(d)
	testing.expect(t, !d.relaunch, "the paste is still waiting")
	d.at = OTHER_APP
	app.paste_advance(d)
	app.updater_settle(d)
	testing.expect(t, !d.relaunch, "the answer has not been read")
	testing.expect(t, answers(d) != nil)
	d.model.library.copying = model.Copying{}
	app.updater_settle(d)
	testing.expect(t, !d.relaunch, "a copy is still loading")
	d.model.library.copying = nil
	app.updater_settle(d)
	testing.expect(t, d.relaunch)
}
