package media

import "core:testing"

gray :: proc(width, height: int, values: []u8) -> Bitmap {
	pixels := make([]u8, width * height * 4, context.temp_allocator)
	for value, i in values do pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2], pixels[i * 4 + 3] = value, value, value, 255
	return {width, height, pixels}
}

@(test)
fit_size_keeps_aspect_and_never_upscales :: proc(t: ^testing.T) {
	width, height := fit_size(1920, 1080, 480)
	testing.expect_value(t, width, 480)
	testing.expect_value(t, height, 270)
	width, height = fit_size(100, 50, 480)
	testing.expect_value(t, width, 100)
	testing.expect_value(t, height, 50)
	width, height = fit_size(3000, 2, 100)
	testing.expect_value(t, width, 100)
	testing.expect_value(t, height, 1)
	width, height = fit_size(1200, 800, 0)
	testing.expect_value(t, width, 1200)
}

@(test)
area_resampling_averages_whole_and_partial_pixels :: proc(t: ^testing.T) {
	source := gray(4, 2, {0, 40, 80, 120, 40, 80, 120, 160})
	half := Bitmap{2, 1, make([]u8, 8, context.temp_allocator)}
	resample_area(source, half, {0, 0, 2, 1})
	testing.expect_value(t, half.pixels[0], 40)
	testing.expect_value(t, half.pixels[4], 120)
	testing.expect_value(t, half.pixels[3], 255)

	row := gray(3, 1, {0, 90, 180})
	two := Bitmap{2, 1, make([]u8, 8, context.temp_allocator)}
	resample_area(row, two, {0, 0, 2, 1})
	testing.expect_value(t, two.pixels[0], 30)
	testing.expect_value(t, two.pixels[4], 150)
}

@(test)
resampling_a_region_touches_only_that_region :: proc(t: ^testing.T) {
	source := gray(4, 4, {10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10, 10})
	target := Bitmap{2, 2, make([]u8, 16, context.temp_allocator)}
	resample_area(source, target, {1, 0, 1, 1})
	testing.expect_value(t, target.pixels[0], 0)
	testing.expect_value(t, target.pixels[4], 10)
	testing.expect_value(t, target.pixels[8], 0)
}

@(test)
dirty_rects_map_to_the_destination_pixels_they_touch :: proc(t: ^testing.T) {
	testing.expect_value(t, scaled_region({10, 10, 1, 1}, 100, 100, 10, 10), Rect{1, 1, 1, 1})
	testing.expect_value(t, scaled_region({9, 0, 2, 1}, 100, 100, 10, 10), Rect{0, 0, 2, 1})
	testing.expect_value(t, scaled_region({0, 0, 100, 100}, 100, 100, 10, 10), Rect{0, 0, 10, 10})
	testing.expect_value(t, scaled_region({}, 100, 100, 10, 10), Rect{})
	testing.expect_value(t, scaled_region({3, 3, 1, 1}, 7, 7, 3, 3), Rect{1, 1, 1, 1})
}

@(test)
mip_chains_halve_down_to_one_pixel :: proc(t: ^testing.T) {
	testing.expect_value(t, mip_count(1, 1), 1)
	testing.expect_value(t, mip_count(64, 64), 7)
	testing.expect_value(t, mip_count(64, 43), 7)
	testing.expect_value(t, mip_count(5, 3), 3)
	base := gray(4, 2, {0, 40, 80, 120, 40, 80, 120, 160})
	chain, ok := mip_chain(base)
	testing.expect(t, ok)
	defer mip_chain_destroy(&chain)
	testing.expect_value(t, len(chain.levels), 3)
	testing.expect_value(t, chain.levels[1].width, 2)
	testing.expect_value(t, chain.levels[1].height, 1)
	testing.expect_value(t, chain.levels[1].pixels[0], 40)
	testing.expect_value(t, chain.levels[2].width, 1)
	testing.expect_value(t, chain.levels[2].pixels[0], 80)
	testing.expect_value(t, len(chain.buffer), (8 + 2 + 1) * 4)
}

@(test)
red_and_blue_swap_in_place :: proc(t: ^testing.T) {
	pixels := []u8{1, 2, 3, 4, 5, 6, 7, 8}
	swap_red_blue(pixels)
	testing.expect_value(t, pixels[0], 3)
	testing.expect_value(t, pixels[2], 1)
	testing.expect_value(t, pixels[4], 7)
	testing.expect_value(t, pixels[7], 8)
}
