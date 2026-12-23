#+build windows
package media

import "core:testing"

import "../model"
import "veil:draw"
import backend "veil:graphics/backend"

@(private = "file")
Lab :: struct {
	gpu:      backend.Context,
	renderer: draw.Renderer,
	store:    Store,
	images:   [40]model.Image,
	now:      f64,
}

@(private = "file")
lab_open :: proc(slots := 64) -> ^Lab {
	lab := new(Lab)
	lab.renderer.ctx = &lab.gpu
	lab.renderer.slots = make(type_of(lab.renderer.slots), slots)
	for index := slots - 1; index > 0; index -= 1 do append(&lab.renderer.free, u32(index))
	s := &lab.store
	s.renderer = &lab.renderer
	s.budgets = {.Thumbs = {1000, 8}, .Previews = {1000, 2}, .Loops = {1000, 4}}
	s.entries.allocator = heap()
	s.source_seq = 1
	s.open = true
	for &image, i in lab.images {
		image = {
			key           = model.Image_Key(i + 1),
			hash          = "ab",
			file_url      = "/images/ab/file",
			thumbnail_url = "/images/ab/thumbnail",
			animatable    = true,
		}
	}
	return lab
}

@(private = "file")
lab_close :: proc(lab: ^Lab) {
	store_destroy(&lab.store)
	for upload in lab.renderer.uploads {
		if upload.pixels.release != nil do upload.pixels.release(upload.pixels.data)
	}
	delete(lab.renderer.uploads)
	delete(lab.renderer.slots)
	delete(lab.renderer.free)
	delete(lab.renderer.pending)
	delete(lab.renderer.retiring)
	free(lab)
}

@(private = "file")
draw_frame :: proc(lab: ^Lab, shown: []int, viewer := 0, variant := Variant.Thumb_64) -> Frame_Needs {
	lab.now += 1
	frame_begin(&lab.store, viewer, lab.now, false)
	for i in shown do still(&lab.store, &lab.images[i], variant)
	return frame_end(&lab.store)
}

@(private = "file")
answer :: proc(lab: ^Lab, refusal: Picture = nil, side := 2) -> (count: int) {
	pool := &lab.store.pool
	for &lane in pool.lanes {
		for &queue in lane.queues {
			for job in queue {
				count += 1
				job.picture = refusal
				if refusal == nil {
					pixels := make([]u8, side * side * 4, heap())
					if is_heavy(job) {
						job.picture = fake_animation({side, side, pixels})
					} else {
						levels := make([]Bitmap, 1, heap())
						levels[0] = {side, side, pixels}
						job.picture = Mip_Chain{pixels, levels}
					}
				}
				append(&pool.done, job)
			}
			clear(&queue)
		}
	}
	store_update(&lab.store, lab.now)
	return
}

@(private = "file")
fake_animation :: proc(sheet: Bitmap) -> (animation: Animation) {
	animation = {
		frame_width  = 1,
		frame_height = 1,
		duration     = 0.3,
		bytes        = len(sheet.pixels),
	}
	animation.delays = make([]f64, 2, heap())
	animation.delays[0], animation.delays[1] = 0.1, 0.2
	animation.cells = make([]Cell, 2, heap())
	animation.cells[1] = {0, 1, 1}
	animation.sheets = make([]Bitmap, 1, heap())
	animation.sheets[0] = sheet
	return
}

@(private = "file")
upload_all :: proc(lab: ^Lab) {
	for index in lab.renderer.pending {
		slot := &lab.renderer.slots[index]
		if slot.state != .Pending do continue
		slot.state = .Live
		slot.queued = 0
	}
	clear(&lab.renderer.pending)
	for upload in lab.renderer.uploads {
		if upload.pixels.release != nil do upload.pixels.release(upload.pixels.data)
	}
	clear(&lab.renderer.uploads)
}

@(private = "file")
held :: proc(lab: ^Lab, i: int, variant := Variant.Thumb_64) -> bool {
	return still_key(lab.images[i].key, variant) in lab.store.entries
}

@(private = "file")
state_of :: proc(lab: ^Lab, key: Entry_Key) -> State {
	e, found := lab.store.entries[key]
	return found ? report(&lab.store, e) : .Missing
}

@(test)
a_picture_is_asked_for_once_then_fades_in_and_the_window_goes_quiet :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	s := &lab.store
	first := draw_frame(lab, {0})
	testing.expect(t, !first.animating)
	draw_frame(lab, {0})
	testing.expect_value(t, answer(lab), 1)

	uploading := draw_frame(lab, {0})
	testing.expect(t, uploading.animating)
	upload_all(lab)

	frame_begin(s, 0, 10, false)
	at_first := still(s, &lab.images[0], .Thumb_64)
	fading := frame_end(s)
	testing.expect_value(t, at_first.state, State.Ready)
	testing.expect_value(t, at_first.opacity, 0)
	testing.expect_value(t, at_first.size, [2]f32{2, 2})
	testing.expect(t, fading.animating)

	frame_begin(s, 0, 10 + FADE_SECONDS, false)
	shown := still(s, &lab.images[0], .Thumb_64)
	quiet := frame_end(s)
	testing.expect_value(t, shown.opacity, 1)
	testing.expect(t, !quiet.animating && quiet.wake_at == 0)
	testing.expect_value(t, answer(lab), 0)
}

@(test)
reduced_motion_skips_the_fade :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	draw_frame(lab, {0})
	answer(lab)
	upload_all(lab)
	frame_begin(&lab.store, 0, lab.now + 1, true)
	shown := still(&lab.store, &lab.images[0], .Thumb_64)
	testing.expect_value(t, shown.opacity, 1)
	testing.expect(t, !frame_end(&lab.store).animating)
}

@(test)
work_for_a_picture_that_scrolled_away_is_dropped :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	draw_frame(lab, {0, 1})
	draw_frame(lab, {1})
	draw_frame(lab, {1})
	testing.expect(t, held(lab, 0))
	draw_frame(lab, {1})
	testing.expect(t, !held(lab, 0) && held(lab, 1))
	testing.expect_value(t, answer(lab), 1)
}

@(test)
a_result_that_arrives_after_its_picture_left_is_thrown_away :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	draw_frame(lab, {0})
	pool := &lab.store.pool
	running := pop(&pool.lanes[.Decode].queues[.Visible])
	for _ in 0 ..< 4 do draw_frame(lab, {1})
	testing.expect(t, running.cancelled && !held(lab, 0))
	running.picture = Refusal.Failed
	append(&pool.done, running)
	testing.expect(t, !store_update(&lab.store, lab.now))
	testing.expect_value(t, len(pool.done), 0)
}

@(test)
the_least_recently_drawn_pictures_make_room_and_the_budget_holds :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	lab.store.budgets[.Thumbs] = {3 * 16, 100}
	for i in 0 ..< 3 {
		draw_frame(lab, {i})
		answer(lab)
		upload_all(lab)
	}
	draw_frame(lab, {0})
	for _ in 0 ..< 3 do draw_frame(lab, {3})
	answer(lab)
	testing.expect(t, held(lab, 0) && !held(lab, 1) && held(lab, 2) && held(lab, 3))
	stats := store_stats(&lab.store)[.Thumbs]
	testing.expect_value(t, stats.bytes, 48)
	testing.expect_value(t, draw.texture_stats(&lab.renderer).bytes, 48)
}

@(test)
pictures_on_screen_are_never_evicted_even_from_an_idle_window :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	lab.store.budgets[.Thumbs] = {2 * 16, 100}
	draw_frame(lab, {0})
	answer(lab)
	upload_all(lab)
	for i in 1 ..< 6 {
		for _ in 0 ..< 3 do draw_frame(lab, {i}, viewer = 1)
		answer(lab)
		upload_all(lab)
	}
	testing.expect(t, held(lab, 0) && held(lab, 5))
	testing.expect_value(t, store_stats(&lab.store)[.Thumbs].bytes, 32)

	viewer_away(&lab.store, 0)
	for _ in 0 ..< 3 do draw_frame(lab, {6, 7}, viewer = 1)
	answer(lab)
	testing.expect(t, !held(lab, 0) && held(lab, 6) && held(lab, 7))
}

@(test)
a_picture_without_room_waits_until_there_is_some :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	lab.store.budgets[.Thumbs] = {16, 100}
	draw_frame(lab, {0, 1})
	answer(lab)
	upload_all(lab)
	testing.expect_value(t, store_stats(&lab.store)[.Thumbs].bytes, 16)
	draw_frame(lab, {0, 1})
	testing.expect_value(t, answer(lab), 0)
	refused := state_of(lab, still_key(lab.images[0].key, .Thumb_64)) == .No_Room ? 0 : 1
	for _ in 0 ..< 4 do draw_frame(lab, {refused})
	testing.expect_value(t, answer(lab), 1)
	testing.expect(t, held(lab, refused) && !held(lab, 1 - refused))
	testing.expect_value(t, store_stats(&lab.store)[.Thumbs].bytes, 16)
}

@(test)
the_texture_count_is_a_budget_too :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	for i in 0 ..< 30 {
		draw_frame(lab, {i})
		answer(lab)
		upload_all(lab)
	}
	stats := store_stats(&lab.store)[.Thumbs]
	testing.expect_value(t, stats.entries, 8)
	testing.expect_value(t, stats.textures, 8)
}

@(test)
a_missing_picture_says_so_and_asks_again_when_the_server_changes :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	s := &lab.store
	draw_frame(lab, {0})
	answer(lab, Refusal.Missing)
	look :: proc(lab: ^Lab, at: f64) -> State {
		frame_begin(&lab.store, 0, at, false)
		defer frame_end(&lab.store)
		return still(&lab.store, &lab.images[0], .Thumb_64).state
	}
	testing.expect_value(t, look(lab, lab.now + 0.1), State.Missing)
	testing.expect_value(t, answer(lab), 0)

	store_set_source(s, "C:\\thumbs", "", true)
	testing.expect_value(t, look(lab, lab.now + 0.2), State.Loading)
	testing.expect_value(t, answer(lab, Refusal.Missing), 1)

	store_set_source(s, "C:\\thumbs", "http://127.0.0.1:4000", false)
	testing.expect(t, s.server != nil)
	testing.expect_value(t, look(lab, lab.now + 0.3), State.Missing)
	testing.expect_value(t, answer(lab, Refusal.Failed), 1)
	testing.expect_value(t, look(lab, lab.now + 5), State.Failed)
	testing.expect_value(t, answer(lab), 0)
	testing.expect_value(t, look(lab, lab.now + FAILED_RETRY + 1), State.Failed)
	testing.expect_value(t, answer(lab), 1)
}

@(test)
a_picture_the_server_did_not_give_wakes_the_window_to_ask_again :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	store_set_source(&lab.store, "", "http://127.0.0.1:4000", false)
	draw_frame(lab, {0})
	answer(lab, Refusal.Missing)
	due := lab.now + MISSING_RETRY
	waiting := draw_frame(lab, {0})
	testing.expect_value(t, waiting.wake_at, due)
	testing.expect_value(t, answer(lab), 0)
	asking := draw_frame(lab, {0})
	testing.expect_value(t, asking.wake_at, 0)
	testing.expect_value(t, answer(lab), 1)
}

@(test)
a_gif_that_cannot_be_played_is_not_fetched_again_until_the_server_changes :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	play :: proc(lab: ^Lab, at: f64) -> State {
		frame_begin(&lab.store, 0, at, false)
		defer frame_end(&lab.store)
		return playback(&lab.store, &lab.images[0], PREVIEW_LOOP, 0).state
	}
	play(lab, 1)
	answer(lab, Refusal.Unplayable)
	testing.expect_value(t, play(lab, 1 + 2 * FAILED_RETRY), State.Failed)
	testing.expect_value(t, answer(lab), 0)
	store_set_source(&lab.store, "", "http://127.0.0.1:4000", false)
	play(lab, 2 + 2 * FAILED_RETRY)
	testing.expect_value(t, answer(lab), 1)
}

@(test)
a_prefetched_picture_is_raised_when_it_comes_into_view :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	s := &lab.store
	frame_begin(s, 0, 1, false)
	prefetch(s, &lab.images[0], .Thumb_64)
	frame_end(s)
	queues := &s.pool.lanes[.Decode].queues
	testing.expect_value(t, len(queues[.Nearby]), 1)
	draw_frame(lab, {0})
	testing.expect_value(t, len(queues[.Nearby]), 0)
	testing.expect_value(t, len(queues[.Visible]), 1)
	testing.expect_value(t, answer(lab), 1)
}

@(test)
a_prefetched_picture_waits_for_the_next_frame_instead_of_asking_for_one :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	s := &lab.store
	frame_begin(s, 0, 1, false)
	still(s, &lab.images[0], .Thumb_64)
	prefetch(s, &lab.images[1], .Thumb_64)
	frame_end(s)
	queues := &s.pool.lanes[.Decode].queues
	near := pop(&queues[.Nearby])
	near.picture = Refusal.Missing
	append(&s.pool.done, near)
	testing.expect(t, !store_update(s, 1))
	testing.expect_value(t, state_of(lab, still_key(lab.images[1].key, .Thumb_64)), State.Loading)

	on_screen := pop(&queues[.Visible])
	on_screen.picture = Refusal.Missing
	append(&s.pool.done, on_screen)
	testing.expect(t, store_update(s, 1))

	draw_frame(lab, {0})
	testing.expect_value(t, state_of(lab, still_key(lab.images[1].key, .Thumb_64)), State.Missing)
	testing.expect_value(t, len(s.arrived), 0)
}

@(test)
a_ready_size_stands_in_for_one_still_loading :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	s := &lab.store
	draw_frame(lab, {0})
	answer(lab)
	upload_all(lab)
	frame_begin(s, 0, lab.now + 1, true)
	testing.expect_value(t, still(s, &lab.images[0], .Preview).state, State.Loading)
	instead, ok := stand_in(s, lab.images[0].key)
	frame_end(s)
	testing.expect(t, ok)
	testing.expect_value(t, instead.state, State.Ready)
	_, other := stand_in(s, lab.images[1].key)
	testing.expect(t, !other)
}

@(test)
a_solid_size_stands_in_until_a_new_one_has_faded_in :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	s := &lab.store
	draw_frame(lab, {0})
	answer(lab)
	upload_all(lab)
	draw_frame(lab, {0})
	frame_begin(s, 0, lab.now + 1, false)
	still(s, &lab.images[0], .Preview)
	frame_end(s)
	answer(lab)
	upload_all(lab)
	draw_frame(lab, {0})
	preview := s.entries[still_key(lab.images[0].key, .Preview)]
	frame_begin(s, 0, preview.phase.(Shown).since + FADE_SECONDS / 2, false)
	fading := still(s, &lab.images[0], .Preview)
	under, ok := stand_in(s, lab.images[0].key)
	frame_end(s)
	testing.expect_value(t, fading.state, State.Ready)
	testing.expect(t, fading.opacity > 0 && fading.opacity < 1)
	testing.expect(t, ok)
	testing.expect_value(t, under.opacity, 1)
	testing.expect(t, under.texture != fading.texture)
}

@(test)
a_loop_plays_by_its_delays_and_asks_to_be_woken_for_the_next_frame :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	s := &lab.store
	play :: proc(lab: ^Lab, i: int, at: f64) -> (Playback, Frame_Needs) {
		frame_begin(&lab.store, 0, at, false)
		shown := playback(&lab.store, &lab.images[i], PREVIEW_LOOP, 100)
		return shown, frame_end(&lab.store)
	}
	waiting, _ := play(lab, 0, 100)
	testing.expect_value(t, waiting.state, State.Loading)
	answer(lab)
	upload_all(lab)

	first, needs := play(lab, 0, 100.05)
	testing.expect_value(t, first.state, State.Ready)
	testing.expect_value(t, first.uv, [4]f32{0, 0, 0.5, 0.5})
	testing.expect_value(t, first.duration, 0.3)
	testing.expect(t, abs(needs.wake_at - 100.1) < 1e-6 && !needs.animating)
	_, late := play(lab, 0, 100.095)
	testing.expect(t, abs(late.wake_at - (100.095 + LOOP_STEP_LEAST)) < 1e-6)
	due, _ := play(lab, 0, needs.wake_at)
	testing.expect_value(t, due.uv, [4]f32{0.5, 0.5, 1, 1})
	second, _ := play(lab, 0, 100.15)
	testing.expect_value(t, second.uv, [4]f32{0.5, 0.5, 1, 1})
	again, _ := play(lab, 0, 100.35)
	testing.expect_value(t, again.uv, first.uv)
	duration, known := loop_duration(s, lab.images[0].key)
	testing.expect(t, known)
	testing.expect_value(t, duration, 0.3)

	play(lab, 1, 101)
	answer(lab, Refusal.Not_Animated)
	single, _ := play(lab, 1, 200)
	testing.expect_value(t, single.state, State.Not_Animated)
	testing.expect_value(t, answer(lab), 0)
	_, single_known := loop_duration(s, lab.images[1].key)
	testing.expect(t, !single_known)
}

@(test)
loops_share_one_budget_and_the_newest_stay :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	s := &lab.store
	s.budgets[.Loops] = {2 * 16, 100}
	show :: proc(lab: ^Lab, i: int) {
		lab.now += 1
		frame_begin(&lab.store, 0, lab.now, false)
		playback(&lab.store, &lab.images[i], PREVIEW_LOOP, 0)
		frame_end(&lab.store)
	}
	for i in ([4]int{0, 1, 0, 2}) {
		for _ in 0 ..< 3 do show(lab, i)
		answer(lab)
		upload_all(lab)
	}
	loops := store_stats(s)[.Loops]
	testing.expect_value(t, loops.bytes, 32)
	_, kept := loop_duration(s, lab.images[0].key)
	_, dropped := loop_duration(s, lab.images[1].key)
	testing.expect(t, kept && !dropped)
	testing.expect(t, Entry_Key{lab.images[2].key, PREVIEW_LOOP} in s.entries)

	s.budgets[.Loops] = {15, 100}
	for _ in 0 ..< 3 do show(lab, 3)
	answer(lab)
	testing.expect_value(t, state_of(lab, Entry_Key{lab.images[3].key, PREVIEW_LOOP}), State.No_Room)
	testing.expect_value(t, store_stats(s)[.Loops].bytes, 0)
}

@(test)
trimming_keeps_only_the_latest_thumbnails :: proc(t: ^testing.T) {
	lab := lab_open(200)
	defer lab_close(lab)
	s := &lab.store
	s.budgets = {.Thumbs = {1 << 20, 100}, .Previews = {1 << 20, 100}, .Loops = {1 << 20, 100}}
	shown: [40]int
	for &i, at in shown do i = at
	draw_frame(lab, shown[:])
	draw_frame(lab, shown[:], variant = .Thumb_128)
	draw_frame(lab, shown[:3], variant = .Preview)
	answer(lab)
	upload_all(lab)
	trim(s)
	testing.expect_value(t, store_stats(s)[.Thumbs].entries, 80)
	viewer_away(s, 0)
	trim(s)
	testing.expect_value(t, store_stats(s)[.Previews].entries, 0)
	testing.expect_value(t, store_stats(s)[.Thumbs].entries, TRIM_KEEPS)
	testing.expect(t, held(lab, 0, .Thumb_128))
}

@(test)
sources_ask_for_the_right_file_and_size :: proc(t: ^testing.T) {
	testing.expect_value(t, thumb_variant(40), Variant.Thumb_64)
	testing.expect_value(t, thumb_variant(80), Variant.Thumb_128)
	testing.expect_value(t, thumb_variant(130), Variant.Thumb_256)
	testing.expect_value(t, cover_side(256, 144, 64), 114)
	testing.expect_value(t, cover_side(144, 256, 64), 114)
	testing.expect_value(t, cover_side(40, 256, 64), 256)
	testing.expect_value(t, thumbnail_path("/images/ab/thumbnail", GRID_FILE, context.temp_allocator), "/images/ab/thumbnail?size=grid")
	testing.expect_value(t, thumbnail_path("/t?v=1", PREVIEW_FILE, context.temp_allocator), "/t?v=1&size=preview")
	testing.expect(t, is_hash("00ffAB") && !is_hash("") && !is_hash("../x"))
	testing.expect_value(t, cover_uv({200, 100}, {40, 40}), [4]f32{0.25, 0, 0.75, 1})
	testing.expect_value(t, cover_uv({100, 100}, {40, 40}), [4]f32{0, 0, 1, 1})
}
