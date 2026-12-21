package ocr_tests

import "core:slice"
import "core:testing"

import ocr ".."

@(test)
fit_size_caps_the_longer_side :: proc(t: ^testing.T) {
	Case :: struct {
		width, height, limit:        int,
		fitted_width, fitted_height: int,
	}
	cases := []Case {
		{1400, 760, 2560, 1400, 760},
		{2560, 100, 2560, 2560, 100},
		{10800, 1400, 2560, 2560, 332},
		{1400, 10800, 2560, 332, 2560},
		{5120, 5120, 2560, 2560, 2560},
		{20000, 3, 2560, 2560, 1},
		{3000, 2000, 1000, 1000, 667},
	}
	for c in cases {
		width, height := ocr.fit_size(c.width, c.height, c.limit)
		testing.expectf(t, width == c.fitted_width && height == c.fitted_height, "%v gave %dx%d", c, width, height)
	}
}

@(test)
fit_averages_the_area_it_covers :: proc(t: ^testing.T) {
	pixels := make([]u8, 4 * 2 * 4, context.temp_allocator)
	values := [8]u8{0, 100, 200, 255, 10, 30, 50, 70}
	for value, index in values {
		pixels[index * 4 + 0] = value
		pixels[index * 4 + 1] = 255 - value
		pixels[index * 4 + 2] = 7
		pixels[index * 4 + 3] = 255
	}
	fitted, ok := ocr.fit({width = 4, height = 2, pixels = pixels}, 2, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, fitted.width, 2)
	testing.expect_value(t, fitted.height, 1)
	blue := [2]u8{fitted.pixels[0], fitted.pixels[4]}
	testing.expect_value(t, blue, [2]u8{35, 144})
	testing.expect_value(t, fitted.pixels[1], 255 - 35)
	testing.expect_value(t, fitted.pixels[2], 7)
	testing.expect_value(t, fitted.pixels[3], 255)
}

@(test)
fit_keeps_small_images_and_rejects_bad_buffers :: proc(t: ^testing.T) {
	pixels := make([]u8, 3 * 2 * 4, context.temp_allocator)
	image := ocr.Bgra_Image{width = 3, height = 2, pixels = pixels}
	fitted, ok := ocr.fit(image, ocr.MAX_PIXELS, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect(t, raw_data(fitted.pixels) == raw_data(pixels))
	_, short_ok := ocr.fit({width = 3, height = 3, pixels = pixels}, ocr.MAX_PIXELS, context.temp_allocator)
	testing.expect(t, !short_ok)
	_, empty_ok := ocr.fit({}, ocr.MAX_PIXELS, context.temp_allocator)
	testing.expect(t, !empty_ok)
}

@(test)
fit_handles_a_ratio_that_is_not_whole :: proc(t: ^testing.T) {
	width, height := 7, 3
	pixels := make([]u8, width * height * 4, context.temp_allocator)
	for &value in pixels {
		value = 200
	}
	fitted, ok := ocr.fit({width = width, height = height, pixels = pixels}, 5, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, fitted.width, 5)
	testing.expect_value(t, fitted.height, 2)
	for value in fitted.pixels {
		testing.expect_value(t, value, 200)
	}
}

@(test)
order_lines_reads_rows_top_to_bottom_then_left_to_right :: proc(t: ^testing.T) {
	engine_order := []ocr.Line {
		{"Kura keeps every picture", {85, 70, 708, 64}},
		{"Search finds the words inside", {82, 200, 562, 34}},
		{"Left column", {83, 392, 202, 30}},
		{"Bottom of the page", {82, 560, 332, 39}},
		{"Right column", {903, 380, 230, 39}},
	}
	ordered := ocr.order_lines(engine_order, context.temp_allocator)
	expected := []string{"Kura keeps every picture", "Search finds the words inside", "Left column", "Right column", "Bottom of the page"}
	testing.expectf(t, slice.equal(ordered, expected), "got %q", ordered)
}

@(test)
order_lines_measures_drift_from_the_first_line_of_a_row :: proc(t: ^testing.T) {
	lines := []ocr.Line {
		{"c", {300, 0, 50, 20}},
		{"b", {200, 14, 50, 20}},
		{"a", {100, 7, 50, 20}},
		{"d", {0, 30, 50, 20}},
	}
	ordered := ocr.order_lines(lines, context.temp_allocator)
	testing.expectf(t, slice.equal(ordered, []string{"a", "c", "b", "d"}), "got %q", ordered)
}

@(test)
order_lines_handles_nothing :: proc(t: ^testing.T) {
	testing.expect_value(t, len(ocr.order_lines(nil, context.temp_allocator)), 0)
}

@(test)
unique_lines_drops_repeats_regardless_of_case :: proc(t: ^testing.T) {
	frames := [][]string {
		{"First frame", "Same words"},
		{"SAME WORDS", "Middle frame", "  "},
		{"Last frame", "same words", "Middle Frame", "Ünïcode"},
		{"üNÏCODE"},
	}
	unique := ocr.unique_lines(frames, context.temp_allocator)
	expected := []string{"First frame", "Same words", "Middle frame", "Last frame", "Ünïcode"}
	testing.expectf(t, slice.equal(unique, expected), "got %q", unique)
}

@(test)
box_union_covers_both :: proc(t: ^testing.T) {
	testing.expect_value(t, ocr.box_union({10, 20, 30, 40}, {0, 25, 15, 50}), ocr.Box{0, 20, 40, 55})
}
