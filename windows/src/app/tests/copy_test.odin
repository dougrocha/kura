package app_tests

import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import app ".."
import "../../model"
import "veil:draw"
import "veil:ui"

@(private = "file")
KEY :: model.Image_Key(1)

@(private = "file")
Rig :: struct {
	state: ^app.App,
	c:     ui.Context,
	list:  draw.List,
	theme: ui.Theme,
	out:   ui.Frame_Out,
}

@(private = "file")
rig_open :: proc(r: ^Rig, motion := true) {
	ui.init(&r.c, nil)
	r.theme = ui.theme_make(true)
	r.theme.motion.disabled = !motion
	r.state = new(app.App)
	r.state.now = 1000
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	free(r.state)
	ui.destroy(&r.c)
	draw.list_destroy(&r.list)
}

@(private = "file")
rig_draw :: proc(r: ^Rig, now: f64, key := KEY) -> (prims: int) {
	r.state.now = now
	ui.begin(&r.c, {size = {800, 600}, scale = 1, now = now, window_active = true, theme = &r.theme}, &r.list)
	picture := ui.box(&r.c, 7)
	picture.width, picture.height = ui.dip(600), ui.dip(400)
	app.copy_burst(r.state, &r.c, picture, key, 8)
	r.out = ui.end(&r.c)
	return draw.list_count(&r.list)
}

@(test)
a_copy_bursts_over_its_own_image_and_ends :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r)
	defer rig_close(&r)
	testing.expect_value(t, rig_draw(&r, 1000), 0)
	testing.expect(t, !r.out.animating)

	r.state.model.library.last_copy = {
		key = KEY,
		at  = 1001,
	}
	testing.expect(t, rig_draw(&r, 1001) >= 1)
	testing.expect(t, r.out.animating)
	early := rig_draw(&r, 1001.1)
	middle := rig_draw(&r, 1001.3)
	testing.expect(t, early > 1 && middle > early)
	testing.expect_value(t, rig_draw(&r, 1001.3, key = 2), 0)
	testing.expect(t, !r.out.animating)
	testing.expect_value(t, rig_draw(&r, 1001 + app.BURST_SECONDS + 0.001), 0)
	testing.expect(t, !r.out.animating)
}

@(test)
without_animations_a_copy_only_tints_the_image :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, motion = false)
	defer rig_close(&r)
	r.state.model.library.last_copy = {
		key = KEY,
		at  = 1001,
	}
	testing.expect_value(t, rig_draw(&r, 1001.1), 1)
	testing.expect_value(t, rig_draw(&r, 1001 + app.BURST_SECONDS_STILL + 0.001), 0)
}

@(test)
burst_cells_grow_on_a_large_picture :: proc(t: ^testing.T) {
	testing.expect_value(t, app.burst_cell({w = 40, h = 40}, 12), 12)
	testing.expect_value(t, app.burst_cell({w = 600, h = 400}, 12), 12)
	large := ui.Rect{w = 3000, h = 1800}
	side := app.burst_cell(large, 12)
	testing.expect(t, side > 12 && math.ceil(large.w / side) * math.ceil(large.h / side) < 3300)
}

@(test)
a_copy_that_fails_leaves_the_clipboard_alone :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	state.background = true
	app.clipboard_fake(state, "before")
	defer delete(state.fake_clipboard)
	testing.expect(t, !app.copy_image_file(state, KEY, "no such file"))
	testing.expect_value(t, state.fake_clipboard, "before")

	file, err := os.create_temp_file("", "kura-copy-*")
	if !testing.expect(t, err == nil) do return
	path := strings.clone(os.name(file), context.temp_allocator)
	os.write_string(file, "GIF89a")
	os.close(file)
	defer os.remove(path)
	state.copier.fake_held = true
	testing.expect(t, !app.copy_image_file(state, KEY, path))
	testing.expect_value(t, state.fake_clipboard, "before")
	state.copier.fake_held = false
	testing.expect(t, app.copy_image_file(state, KEY, path))
	testing.expect_value(t, state.fake_clipboard, "image.gif")
}
