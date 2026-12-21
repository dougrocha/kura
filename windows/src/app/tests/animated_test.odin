package app_tests

import "core:testing"
import app ".."
import "../../media"
import "../../model"

MARATHON := #load("../../../tests/ui/files/marathon.gif")

COUNTER := #load("../../../tests/ui/files/counter.gif")

@(test)
a_long_large_gif_stays_within_the_preview_budget :: proc(t: ^testing.T) {
	expect_within_budget(t, media.PREVIEW_LOOP)
}

@(test)
a_long_large_gif_stays_within_the_row_budget :: proc(t: ^testing.T) {
	expect_within_budget(t, app.row_loop(80))
}

@(private = "file")
expect_within_budget :: proc(t: ^testing.T, loop: media.Loop) {
	animation, err := media.decode_animation(MARATHON, loop.side, loop.budget)
	defer media.animation_destroy(&animation)
	testing.expect_value(t, err, media.Animation_Error.None)
	testing.expect_value(t, len(animation.cells), 300)
	testing.expectf(t, animation.bytes <= loop.budget, "%d bytes of %d at %d by %d", animation.bytes, loop.budget, animation.frame_width, animation.frame_height)
}

@(test)
short_frames_keep_their_delays_and_the_shortest_become_a_tenth :: proc(t: ^testing.T) {
	animation, err := media.decode_animation(COUNTER, 1000)
	defer media.animation_destroy(&animation)
	testing.expect_value(t, err, media.Animation_Error.None)
	wanted := [?]f64{0.2, 0.2, 0.1, 0.02, 0.02, 0.02, 0.1, 0.1, 0.33}
	if !testing.expect_value(t, len(animation.delays), len(wanted)) do return
	for delay, i in wanted do testing.expect(t, abs(animation.delays[i] - delay) < 1e-9)
}

@(test)
a_copy_plays_once_through_for_at_most_three_seconds :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	facts := &state.model.library.facts
	defer delete(facts^)
	image := model.Image{key = 1, mime = "image/gif", animatable = true}
	testing.expect_value(t, app.copy_plays_for(state, &image), app.COPY_PLAYS_FOR)
	facts[1] = {width = 10, height = 10, duration = 1.2}
	testing.expect_value(t, app.copy_plays_for(state, &image), 1.2)
	facts[1] = {width = 10, height = 10, duration = 9}
	testing.expect_value(t, app.copy_plays_for(state, &image), app.COPY_PLAYS_FOR)
}

@(test)
only_pictures_with_more_than_one_frame_play :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	facts := &state.model.library.facts
	defer delete(facts^)
	gif := model.Image{key = 1, mime = "image/gif", animatable = true}
	webp := model.Image{key = 2, mime = "image/webp", animatable = true}
	photo := model.Image{key = 3, mime = "image/jpeg"}
	testing.expect(t, app.has_gif_badge(state, &gif) && !app.holds_still(state, &gif))
	testing.expect(t, !app.has_gif_badge(state, &webp) && !app.holds_still(state, &webp))
	testing.expect(t, !app.has_gif_badge(state, &photo) && app.holds_still(state, &photo))
	facts[1] = {width = 10, height = 10}
	facts[2] = {width = 10, height = 10, duration = 1}
	testing.expect(t, app.has_gif_badge(state, &gif) && app.holds_still(state, &gif))
	testing.expect(t, app.has_gif_badge(state, &webp) && !app.holds_still(state, &webp))
}
