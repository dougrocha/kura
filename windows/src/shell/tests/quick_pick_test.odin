package shell_tests

import win "core:sys/windows"
import "core:testing"
import shell ".."

@(private = "file")
TARGET :: uintptr(7)

@(private = "file")
Front :: struct {
	window:  uintptr,
	held:    shell.Held_Keys,
	refuses: bool,
	pressed: int,
}

@(private = "file", thread_local)
front: Front

@(private = "file")
FAKE :: shell.Front_Shell {
	window = proc() -> win.HWND {return win.HWND(front.window)},
	held = proc() -> shell.Held_Keys {return front.held},
	press_paste = proc(window: win.HWND) -> bool {
		front.pressed += 1
		return !front.refuses && uintptr(window) == TARGET
	},
}

@(test)
the_paste_waits_for_the_target_and_for_free_keys :: proc(t: ^testing.T) {
	Case :: struct {
		front: Front,
		late:  bool,
		want:  shell.Paste_Step,
	}
	cases := [?]Case {
		{{window = TARGET}, false, .Pressed},
		{{window = TARGET}, true, .Pressed},
		{{window = 0}, false, .Waiting},
		{{window = 3}, false, .Waiting},
		{{window = 3}, true, .Failed},
		{{window = TARGET, held = .Enter}, false, .Waiting},
		{{window = TARGET, held = .Enter}, true, .Pressed},
		{{window = TARGET, held = .Modifiers}, false, .Waiting},
		{{window = TARGET, held = .Modifiers}, true, .Failed},
		{{window = TARGET, refuses = true}, false, .Failed},
	}
	paste := shell.paste_begin(win.HWND(TARGET), 100)
	for c in cases {
		front = c.front
		step := shell.paste_step(paste, FAKE, c.late ? 100 + shell.PASTE_PATIENCE : 100.1)
		testing.expectf(t, step == c.want, "%v gave %v", c, step)
		testing.expectf(t, front.pressed == (step == .Pressed || c.front.refuses ? 1 : 0), "%v pressed %d times", c, front.pressed)
	}
}

@(test)
the_paste_keys_are_ctrl_v_and_nothing_stays_down :: proc(t: ^testing.T) {
	keys := shell.paste_keys()
	want := [4]struct {
		vk: u16,
		up: bool,
	}{{win.VK_CONTROL, false}, {win.VK_V, false}, {win.VK_V, true}, {win.VK_CONTROL, true}}
	for key, i in keys {
		testing.expect_value(t, key.type, win.INPUT_TYPE.KEYBOARD)
		testing.expect_value(t, key.ki.wVk, want[i].vk)
		testing.expect_value(t, key.ki.dwFlags & 2 != 0, want[i].up)
		testing.expect(t, key.ki.wScan != 0)
	}
}

@(test)
the_panel_is_centred_and_its_top_stays_put :: proc(t: ^testing.T) {
	room := shell.Panel_Room {
		work = {-1920, 40, 1920, 1040},
		dpi  = 96,
	}
	testing.expect_value(t, shell.panel_bounds(room, {720, 604}, 604), [4]i32{-1320, 258, 720, 604})
	testing.expect_value(t, shell.panel_bounds(room, {720, 217}, 604), [4]i32{-1320, 258, 720, 217})
	small := shell.Panel_Room {
		work = {0, 0, 640, 480},
	}
	testing.expect_value(t, shell.panel_bounds(small, {720, 604}, 604), [4]i32{0, 0, 640, 480})
}

@(test)
a_moved_panel_keeps_its_corner_and_stays_in_the_work_area :: proc(t: ^testing.T) {
	room := shell.Panel_Room {
		work = {-1920, 40, 1920, 1040},
		dpi  = 96,
	}
	Case :: struct {
		at, want: [2]i32,
		height:   i32,
	}
	cases := [?]Case {
		{{-1800, 100}, {-1800, 100}, 604},
		{{-1800, 900}, {-1800, 476}, 604},
		{{-1800, 900}, {-1800, 863}, 217},
		{{-3000, -20}, {-1920, 40}, 604},
		{{500, 2000}, {-720, 476}, 604},
	}
	for c in cases do testing.expect_value(t, shell.panel_bounds_at(room, {720, c.height}, c.at), [4]i32{c.want.x, c.want.y, 720, c.height})
	small := shell.Panel_Room {
		work = {0, 0, 640, 480},
	}
	testing.expect_value(t, shell.panel_bounds_at(small, {720, 604}, {30, 30}), [4]i32{0, 0, 640, 480})
}
