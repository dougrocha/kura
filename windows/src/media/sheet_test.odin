#+build windows
package media

import "core:math"
import "core:testing"

@(test)
side_follows_the_mac_formula :: proc(t: ^testing.T) {
	testing.expect_value(t, animation_side(300, 1000, FRAME_BUDGET), 204)
	testing.expect_value(t, animation_side(2, 480, FRAME_BUDGET), 480)
	testing.expect_value(t, animation_side(100_000, 480, FRAME_BUDGET), MIN_FRAME_SIDE)
	testing.expect_value(t, animation_side(10, 8, FRAME_BUDGET), MIN_FRAME_SIDE)
}

@(test)
one_sheet_is_close_to_square :: proc(t: ^testing.T) {
	plan, ok := sheet_plan(100, 50, 10)
	testing.expect(t, ok)
	testing.expect_value(t, plan.sheet_count, 1)
	testing.expect_value(t, plan.columns, 3)
	testing.expect_value(t, plan.rows, 4)
	width, height := sheet_size(plan, 0)
	testing.expect_value(t, width, 3 * 102)
	testing.expect_value(t, height, 4 * 52)
	testing.expect_value(t, cell_of(plan, 0), Cell{0, 1, 1})
	testing.expect_value(t, cell_of(plan, 4), Cell{0, 102 + 1, 52 + 1})
	testing.expect_value(t, cell_of(plan, 9), Cell{0, 1, 3 * 52 + 1})
}

@(test)
many_frames_spill_onto_trimmed_sheets :: proc(t: ^testing.T) {
	plan, ok := sheet_plan(204, 115, 300)
	testing.expect(t, ok)
	testing.expect_value(t, plan.columns, 9)
	testing.expect_value(t, plan.rows, 17)
	testing.expect_value(t, plan.sheet_count, 2)
	last := cell_of(plan, 299)
	testing.expect_value(t, last.sheet, 1)
	width, height := sheet_size(plan, 1)
	testing.expect(t, width <= SHEET_MAX && height <= SHEET_MAX)
	testing.expect(t, last.x + 204 + GUTTER <= width && last.y + 115 + GUTTER <= height)
	small, _ := sheet_plan(204, 115, 154)
	trimmed_width, trimmed_height := sheet_size(small, 1)
	testing.expect_value(t, trimmed_width, 206)
	testing.expect_value(t, trimmed_height, 117)
}

@(test)
frames_too_big_for_a_sheet_are_refused :: proc(t: ^testing.T) {
	_, ok := sheet_plan(SHEET_MAX - 1, 10, 2)
	testing.expect(t, !ok)
	_, fits := sheet_plan(SHEET_MAX - 2, 10, 2)
	testing.expect(t, fits)
}

@(test)
fitting_keeps_sheets_under_budget :: proc(t: ^testing.T) {
	cases := [?][4]int{{1920, 1080, 300, 1920}, {480, 480, 2, 480}, {4000, 100, 50, 4000}, {300, 300, 1000, 1000}, {64, 64, 5000, 256}}
	for c in cases {
		width, height, plan, ok := fit_animation(c[0], c[1], c[2], c[3], FRAME_BUDGET)
		testing.expectf(t, ok, "case %v did not fit", c)
		testing.expectf(t, sheet_bytes(plan) <= FRAME_BUDGET, "case %v uses %d bytes", c, sheet_bytes(plan))
		testing.expect(t, max(width, height) <= c[3])
	}
	_, _, _, over := fit_animation(1920, 1080, 300, 1920, 100_000)
	testing.expect(t, !over)
}

@(test)
frame_times_wrap_and_report_the_next_change :: proc(t: ^testing.T) {
	animation := Animation {
		delays   = {0.1, 0.02, 0.05},
		duration = 0.17,
	}
	index, next := animation_frame_at(animation, 0)
	testing.expect_value(t, index, 0)
	testing.expect(t, math.abs(next - 0.1) < 1e-9)
	index, next = animation_frame_at(animation, 0.11)
	testing.expect_value(t, index, 1)
	testing.expect(t, math.abs(next - 0.12) < 1e-9)
	index, next = animation_frame_at(animation, 0.15)
	testing.expect_value(t, index, 2)
	testing.expect(t, math.abs(next - 0.17) < 1e-9)
	index, next = animation_frame_at(animation, 1.0)
	testing.expect_value(t, index, 2)
	testing.expect(t, math.abs(next - 1.02) < 1e-9)
}

@(test)
uv_covers_the_frame_inside_its_gutter :: proc(t: ^testing.T) {
	sheets := []Bitmap{{width = 20, height = 10}}
	cells := []Cell{{0, 11, 1}}
	animation := Animation {
		frame_width  = 8,
		frame_height = 8,
		cells        = cells,
		sheets       = sheets,
	}
	sheet, uv := frame_uv(animation, 0)
	testing.expect_value(t, sheet, 0)
	testing.expect_value(t, uv, [4]f32{11.0 / 20, 1.0 / 10, 19.0 / 20, 9.0 / 10})
}

@(test)
blit_repeats_edges_into_the_gutter :: proc(t: ^testing.T) {
	frame := Bitmap{2, 2, {1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4}}
	sheet := Bitmap{4, 4, make([]u8, 64)}
	defer delete(sheet.pixels)
	blit_cell(sheet, {0, 1, 1}, frame)
	expected := [16]u8{1, 1, 2, 2, 1, 1, 2, 2, 3, 3, 4, 4, 3, 3, 4, 4}
	for value, i in expected do testing.expectf(t, sheet.pixels[i * 4] == value, "pixel %d is %d, expected %d", i, sheet.pixels[i * 4], value)
}
