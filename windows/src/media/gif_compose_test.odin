package media

import "core:slice"
import "core:testing"

RED :: [4]u8{255, 0, 0, 255}
BLUE :: [4]u8{0, 0, 255, 255}
NONE :: [4]u8{}

test_canvas :: proc(width, height: int) -> Gif_Canvas {
	return {width = width, height = height, pixels = make([]u8, width * height * 4)}
}

test_canvas_destroy :: proc(c: ^Gif_Canvas) {
	delete(c.pixels)
	delete(c.saved)
}

@(private = "file")
solid :: proc(w, h: int, color: [4]u8) -> []u8 {
	indices := make([]u8, w * h, context.temp_allocator)
	slice.fill(indices, color == RED ? 1 : 2)
	return indices
}

@(private = "file")
compose :: proc(c: ^Gif_Canvas, rect: Rect, disposal: Gif_Disposal, indices: []u8) -> Rect {
	palette := [256][4]u8 {
		0        = NONE,
		1        = RED,
		2        = BLUE,
		3 ..= 255 = NONE,
	}
	dirty, _ := gif_compose(c, rect, disposal, indices, &palette)
	return dirty
}

pixel :: proc(c: Gif_Canvas, x, y: int) -> [4]u8 {
	return (^[4]u8)(&c.pixels[(y * c.width + x) * 4])^
}

@(test)
disposal_codes_follow_browsers :: proc(t: ^testing.T) {
	expected := [8]Gif_Disposal{.Keep, .Keep, .Background, .Previous, .Previous, .Keep, .Keep, .Keep}
	for disposal, code in expected do testing.expect_value(t, gif_disposal(u64(code)), disposal)
}

@(test)
keep_leaves_pixels_under_transparent_ones :: proc(t: ^testing.T) {
	c := test_canvas(4, 4)
	defer test_canvas_destroy(&c)
	compose(&c, {0, 0, 4, 4}, .Keep, solid(4, 4, RED))
	sprite := solid(2, 2, BLUE)
	sprite[0] = 0
	dirty := compose(&c, {1, 1, 2, 2}, .Keep, sprite)
	testing.expect_value(t, dirty, Rect{1, 1, 2, 2})
	testing.expect_value(t, pixel(c, 1, 1), RED)
	testing.expect_value(t, pixel(c, 2, 1), BLUE)
	testing.expect_value(t, pixel(c, 2, 2), BLUE)
	testing.expect_value(t, pixel(c, 0, 0), RED)
}

@(test)
background_clears_to_transparent_before_the_next_frame :: proc(t: ^testing.T) {
	c := test_canvas(4, 4)
	defer test_canvas_destroy(&c)
	compose(&c, {0, 0, 4, 4}, .Keep, solid(4, 4, RED))
	compose(&c, {0, 0, 2, 2}, .Background, solid(2, 2, BLUE))
	testing.expect_value(t, pixel(c, 0, 0), BLUE)
	dirty := compose(&c, {3, 3, 1, 1}, .Keep, solid(1, 1, BLUE))
	testing.expect_value(t, pixel(c, 0, 0), NONE)
	testing.expect_value(t, pixel(c, 1, 1), NONE)
	testing.expect_value(t, pixel(c, 2, 2), RED)
	testing.expect_value(t, pixel(c, 3, 3), BLUE)
	testing.expect_value(t, dirty, Rect{0, 0, 4, 4})
}

@(test)
previous_restores_what_was_under_the_frame :: proc(t: ^testing.T) {
	c := test_canvas(4, 4)
	defer test_canvas_destroy(&c)
	compose(&c, {0, 0, 4, 4}, .Keep, solid(4, 4, RED))
	compose(&c, {1, 1, 2, 2}, .Previous, solid(2, 2, BLUE))
	testing.expect_value(t, pixel(c, 1, 1), BLUE)
	compose(&c, {2, 2, 2, 2}, .Previous, solid(2, 2, BLUE))
	testing.expect_value(t, pixel(c, 1, 1), RED)
	testing.expect_value(t, pixel(c, 3, 3), BLUE)
	dirty := compose(&c, {0, 0, 1, 1}, .Keep, solid(1, 1, BLUE))
	testing.expect_value(t, pixel(c, 3, 3), RED)
	testing.expect_value(t, pixel(c, 2, 2), RED)
	testing.expect_value(t, dirty, Rect{0, 0, 4, 4})
}

@(test)
previous_on_the_first_frame_restores_transparency :: proc(t: ^testing.T) {
	c := test_canvas(4, 4)
	defer test_canvas_destroy(&c)
	compose(&c, {0, 0, 2, 2}, .Previous, solid(2, 2, RED))
	testing.expect_value(t, pixel(c, 0, 0), RED)
	compose(&c, {3, 3, 1, 1}, .Keep, solid(1, 1, BLUE))
	testing.expect_value(t, pixel(c, 0, 0), NONE)
	testing.expect_value(t, pixel(c, 3, 3), BLUE)
}

@(test)
frames_outside_the_canvas_are_clipped :: proc(t: ^testing.T) {
	c := test_canvas(4, 4)
	defer test_canvas_destroy(&c)
	dirty := compose(&c, {3, 3, 3, 3}, .Background, solid(3, 3, RED))
	testing.expect_value(t, dirty, Rect{3, 3, 1, 1})
	testing.expect_value(t, pixel(c, 3, 3), RED)
	nothing := compose(&c, {10, 10, 2, 2}, .Keep, solid(2, 2, BLUE))
	testing.expect_value(t, nothing, Rect{3, 3, 1, 1})
	testing.expect_value(t, pixel(c, 3, 3), NONE)
}
