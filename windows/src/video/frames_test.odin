package video

import "core:testing"

@(test)
twenty_seconds_make_one_hundred_eighty_frames :: proc(t: ^testing.T) {
	testing.expect_value(t, frame_count(20 * HNS), 180)
	testing.expect_value(t, frame_count(15 * HNS), 180)
	testing.expect_value(t, frame_count(2 * HNS), 24)
	testing.expect_value(t, frame_count(HNS / 100), 1)
	testing.expect_value(t, frame_count(2 * HNS - HNS / 24000), 24)
	testing.expect_value(t, frame_count(2 * HNS - HNS / 20), 23)
}

@(test)
delays_add_up_to_the_clip_length :: proc(t: ^testing.T) {
	total := 0
	for index in 0 ..< 180 {
		total += int(frame_delay(index))
	}
	testing.expect_value(t, total, 1500)
}

@(test)
longer_side_is_capped_without_upscaling :: proc(t: ^testing.T) {
	w, h := fit_size(640, 360, MAX_SIDE)
	testing.expect_value(t, w, 480)
	testing.expect_value(t, h, 270)
	w, h = fit_size(1080, 1920, MAX_SIDE)
	testing.expect_value(t, w, 270)
	testing.expect_value(t, h, 480)
	w, h = fit_size(320, 240, MAX_SIDE)
	testing.expect_value(t, w, 320)
	testing.expect_value(t, h, 240)
	w, h = fit_size(4000, 2, MAX_SIDE)
	testing.expect_value(t, w, 480)
	testing.expect_value(t, h, 1)
}

@(test)
picker_keeps_the_frame_nearest_each_target :: proc(t: ^testing.T) {
	picker := Picker{count = 6}
	source_fps :: 30
	picked := make([dynamic]int, context.temp_allocator)
	for frame in 0 ..< 60 {
		time := i64(frame) * HNS / source_fps
		from_previous, from_current := picker_feed(&picker, time)
		for _ in 0 ..< from_previous {
			append(&picked, frame - 1)
		}
		for _ in 0 ..< from_current {
			append(&picked, frame)
		}
		if picker_done(&picker) {
			break
		}
	}
	testing.expect_value(t, len(picked), 6)
	expected := [6]int{0, 2, 5, 8, 10, 12}
	for want, index in expected {
		testing.expect_value(t, picked[index], want)
	}
}

@(test)
picker_repeats_frames_of_a_slow_video :: proc(t: ^testing.T) {
	picker := Picker{count = 12}
	picked := make([dynamic]int, context.temp_allocator)
	for frame in 0 ..< 4 {
		from_previous, from_current := picker_feed(&picker, i64(frame) * HNS / 4)
		for _ in 0 ..< from_previous {
			append(&picked, frame - 1)
		}
		for _ in 0 ..< from_current {
			append(&picked, frame)
		}
	}
	rest := picker_rest(&picker)
	for _ in 0 ..< rest {
		append(&picked, 3)
	}
	testing.expect_value(t, len(picked), 12)
	expected := [12]int{0, 0, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3}
	for want, index in expected {
		testing.expect_value(t, picked[index], want)
	}
}

@(test)
video_files_are_known_by_extension :: proc(t: ^testing.T) {
	testing.expect(t, is_video("C:\\clips\\Holiday.MP4"))
	testing.expect(t, is_video("a.mov"))
	testing.expect(t, is_video("a.webm"))
	testing.expect(t, !is_video("a.gif"))
	testing.expect(t, !is_video("mp4"))
	testing.expect(t, !is_video("folder.mp4\\file"))
}
