package app_tests

import "core:testing"
import app ".."
import "../../shell"
import "../../sys"

@(test)
a_drag_ends_as_the_buttons_and_escape_say :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	left := u32(sys.ole_MK_LBUTTON)
	testing.expect_value(t, app.drag_decide(state, false, left), shell.Drag_Step.Continue)
	testing.expect_value(t, app.drag_decide(state, false, 0), shell.Drag_Step.Drop)
	testing.expect_value(t, app.drag_decide(state, true, left), shell.Drag_Step.Cancel)
	testing.expect_value(t, app.drag_decide(state, false, left | sys.ole_MK_RBUTTON), shell.Drag_Step.Cancel)
	state.quit = true
	testing.expect_value(t, app.drag_decide(state, false, left), shell.Drag_Step.Cancel)
}

@(test)
the_pointer_keeps_its_place_on_the_drag_picture :: proc(t: ^testing.T) {
	testing.expect_value(t, app.drag_anchor({0.25, 0.5}, {96, 64}), [2]int{24, 32})
	testing.expect_value(t, app.drag_anchor({1, 1}, {96, 64}), [2]int{95, 63})
	testing.expect_value(t, app.drag_anchor({-1, 2}, {96, 64}), [2]int{0, 63})
}

@(test)
a_drag_picture_is_straight_bgra_with_round_corners :: proc(t: ^testing.T) {
	pixels: [20 * 10 * 4]u8
	for i := 0; i < len(pixels); i += 4 {
		pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3] = 100, 50, 0, 200
	}
	app.drag_round({20, 10, pixels[:]}, 4)
	middle := (5 * 20 + 10) * 4
	testing.expect_value(t, [4]u8{pixels[middle], pixels[middle + 1], pixels[middle + 2], pixels[middle + 3]}, [4]u8{0, 64, 128, 200})
	last := len(pixels) - 1
	testing.expect_value(t, pixels[3], 0)
	testing.expect_value(t, pixels[last], 0)
	testing.expect_value(t, pixels[(20 - 1) * 4 + 3], 0)
	testing.expect_value(t, pixels[10 * 4 + 3], 200)
}
