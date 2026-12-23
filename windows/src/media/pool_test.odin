#+build windows
package media

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../model"
import "../net"

PATIENCE :: 10 * time.Second

@(private = "file")
CHECKER := #load("../../tests/data/checker.png")

@(private = "file")
Hash :: "abababababababababababababababababababababababababababababababab"

@(private = "file")
lane_job :: proc(work: Work, priority: Priority, id: string) -> ^Job {
	job := new(Job, heap())
	job.work = work
	job.priority = priority
	job.source.hash = strings.clone(id, heap())
	return job
}

@(private = "file")
disk_job :: proc(folder: string, hash := Hash, variant := Variant.Thumb_64) -> ^Job {
	job := lane_job(variant, .Visible, hash)
	job.source.folder = strings.clone(folder, heap())
	job.source.file = file_for(variant)
	return job
}

@(private = "file")
quiet :: proc "contextless" (user: rawptr) {}

@(private = "file")
refused :: proc(job: ^Job, why: Refusal) -> bool {
	refusal, is := job.picture.(Refusal)
	return is && refusal == why
}

@(private = "file")
gather :: proc(p: ^Pool, count: int) -> (jobs: [dynamic]^Job) {
	started := time.tick_now()
	for len(jobs) < count && time.tick_since(started) < PATIENCE {
		done := pool_take(p)
		append(&jobs, ..done[:])
		delete(done)
		time.sleep(time.Millisecond)
	}
	return
}

@(private = "file")
drop :: proc(jobs: [dynamic]^Job) {
	for job in jobs do job_free(job)
	delete(jobs)
}

@(private = "file")
folder_with :: proc(name: string, contents: []u8) -> string {
	@(static) made: int
	folder, _ := os.make_directory_temp("", fmt.tprintf("kura-pool-%d-%d-*", os.get_pid(), sync.atomic_add(&made, 1)), context.allocator)
	_ = os.write_entire_file(fmt.tprintf("%s\\%s", folder, name), contents)
	return folder
}

@(private = "file")
forget_folder :: proc(folder: string) {
	os.remove_all(folder)
	delete(folder)
}

@(test)
the_newest_picture_goes_first_and_background_work_goes_last :: proc(t: ^testing.T) {
	lane: Lane
	lane.heavy_limit = 1
	for &queue in lane.queues do queue.allocator = heap()
	defer for &queue in lane.queues {
		for job in queue do job_free(job)
		delete(queue)
	}
	append(&lane.queues[.Background], lane_job(Facts_Job{}, .Background, "facts 1"), lane_job(Facts_Job{}, .Background, "facts 2"))
	append(&lane.queues[.Nearby], lane_job(Variant.Thumb_64, .Nearby, "near"))
	append(&lane.queues[.Visible], lane_job(Variant.Thumb_64, .Visible, "old"), lane_job(PREVIEW_LOOP, .Visible, "loop 1"), lane_job(PREVIEW_LOOP, .Visible, "loop 2"), lane_job(Variant.Thumb_64, .Visible, "new"))
	expect_next :: proc(t: ^testing.T, lane: ^Lane, want: string, loc := #caller_location) {
		job := lane_next(lane)
		if job == nil {
			testing.expect_value(t, "nothing", want, loc)
			return
		}
		defer job_free(job)
		testing.expect_value(t, job.source.hash, want, loc)
	}
	expect_next(t, &lane, "new")
	expect_next(t, &lane, "loop 2")
	lane.heavy = 1
	expect_next(t, &lane, "old")
	expect_next(t, &lane, "near")
	testing.expect(t, lane_next(&lane) == nil)
	lane.heavy = 0
	expect_next(t, &lane, "loop 1")
	expect_next(t, &lane, "facts 1")
	expect_next(t, &lane, "facts 2")
	testing.expect(t, lane_next(&lane) == nil)
}

@(test)
a_finished_loop_makes_room_for_the_next :: proc(t: ^testing.T) {
	p: Pool
	pool_init(&p, 1, 2, quiet, nil)
	defer pool_destroy(&p)
	jobs: [4]^Job
	for &job in jobs do job = lane_job(PREVIEW_LOOP, .Visible, Hash)
	pool_submit(&p, jobs[:])
	done := gather(&p, len(jobs))
	defer drop(done)
	testing.expect_value(t, len(done), len(jobs))
}

@(test)
a_gif_that_cannot_be_decoded_is_refused_for_good :: proc(t: ^testing.T) {
	p: Pool
	pool_init(&p, 1, 1, quiet, nil)
	defer pool_destroy(&p)
	job := lane_job(PREVIEW_LOOP, .Visible, Hash)
	broken := "GIF89a"
	job.fetched = make([]u8, len(broken), heap())
	copy(job.fetched.?, broken)
	sync.mutex_lock(&p.mutex)
	append(&p.lanes[.Decode].queues[.Visible], job)
	sync.cond_signal(&p.lanes[.Decode].cond)
	sync.mutex_unlock(&p.mutex)
	done := gather(&p, 1)
	defer drop(done)
	testing.expect_value(t, len(done), 1)
	for finished in done do testing.expect(t, refused(finished, .Unplayable))
}

@(test)
a_burst_of_finished_work_wakes_the_loop_once :: proc(t: ^testing.T) {
	folder := folder_with(Hash + "-256.png", CHECKER)
	defer forget_folder(folder)
	wakes: int
	p: Pool
	pool_init(&p, 2, 1, proc "contextless" (user: rawptr) {sync.atomic_add((^int)(user), 1)}, &wakes)
	defer pool_destroy(&p)
	jobs: [20]^Job
	for &job in jobs do job = disk_job(folder)
	pool_submit(&p, jobs[:])

	started := time.tick_now()
	for time.tick_since(started) < PATIENCE {
		sync.mutex_lock(&p.mutex)
		finished := len(p.done)
		sync.mutex_unlock(&p.mutex)
		if finished == len(jobs) do break
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, sync.atomic_load(&wakes), 1)
	done := gather(&p, len(jobs))
	defer drop(done)
	testing.expect_value(t, len(done), len(jobs))
	for job in done {
		chain, ready := job.picture.(Mip_Chain)
		testing.expect(t, ready)
		testing.expect(t, len(chain.levels) > 1)
	}

	pool_submit(&p, {disk_job(folder)})
	more := gather(&p, 1)
	defer drop(more)
	testing.expect_value(t, sync.atomic_load(&wakes), 2)
}

@(test)
the_pool_is_busy_until_its_results_are_taken :: proc(t: ^testing.T) {
	folder := folder_with(Hash + "-256.png", CHECKER)
	defer forget_folder(folder)
	p: Pool
	pool_init(&p, 1, 1, quiet, nil)
	defer pool_destroy(&p)
	testing.expect(t, !pool_busy(&p))
	jobs := [3]^Job{disk_job(folder), disk_job(folder), disk_job("C:\\no-such-folder")}
	pool_submit(&p, jobs[:])
	taken := 0
	started := time.tick_now()
	for taken < len(jobs) && time.tick_since(started) < PATIENCE {
		testing.expect(t, pool_busy(&p))
		done := pool_take(&p)
		taken += len(done)
		drop(done)
	}
	testing.expect_value(t, taken, len(jobs))
	for pool_busy(&p) && time.tick_since(started) < PATIENCE do time.sleep(time.Millisecond)
	testing.expect(t, !pool_busy(&p))
}

@(test)
without_a_file_or_a_server_a_picture_is_missing_and_a_broken_file_fails :: proc(t: ^testing.T) {
	folder := folder_with(Hash + "-1000.jpg", transmute([]u8)string("not a picture"))
	defer forget_folder(folder)
	p: Pool
	pool_init(&p, 1, 1, quiet, nil)
	defer pool_destroy(&p)
	pool_submit(&p, {disk_job(folder), disk_job(folder, variant = .Preview), disk_job(folder, hash = "../" + Hash)})
	done := gather(&p, 3)
	defer drop(done)
	missing, failed := 0, 0
	for job in done {
		missing += int(refused(job, .Missing))
		failed += int(refused(job, .Failed))
	}
	testing.expect_value(t, missing, 2)
	testing.expect_value(t, failed, 1)
}

@(test)
a_server_that_does_not_answer_leaves_the_picture_missing :: proc(t: ^testing.T) {
	p: Pool
	pool_init(&p, 1, 1, quiet, nil)
	defer pool_destroy(&p)
	job := disk_job("C:\\no-such-folder")
	job.source.server = net.Endpoint{host = strings.clone("127.0.0.1", heap()), port = 1}
	job.source.path = strings.clone("/images/ab/thumbnail?size=grid", heap())
	pool_submit(&p, {job})
	done := gather(&p, 1)
	defer drop(done)
	testing.expect_value(t, len(done), 1)
	for finished in done do testing.expect(t, refused(finished, .Missing))
}

@(test)
facts_are_read_and_the_download_is_removed :: proc(t: ^testing.T) {
	folder := folder_with("cat.png", CHECKER)
	defer forget_folder(folder)
	path := fmt.tprintf("%s\\cat.png", folder)
	Seen :: struct {
		read: model.Facts_Read,
		done: sync.Sema,
	}
	seen: Seen
	p: Pool
	pool_init(&p, 1, 1, quiet, nil)
	defer pool_destroy(&p)
	job := new(Job, heap())
	job.priority = .Background
	job.work = Facts_Job {
		key  = 9,
		path = strings.clone(path, heap()),
		user = &seen,
		post = proc(user: rawptr, msg: model.Msg) {
			seen := (^Seen)(user)
			seen.read = msg.(model.Facts_Read)
			sync.sema_post(&seen.done)
		},
	}
	pool_submit(&p, {job})
	testing.expect(t, sync.sema_wait_with_timeout(&seen.done, PATIENCE))
	testing.expect_value(t, seen.read.key, model.Image_Key(9))
	facts, ok := seen.read.facts.?
	testing.expect(t, ok)
	testing.expect_value(t, [2]int{facts.width, facts.height}, [2]int{256, 256})
	testing.expect(t, !os.exists(path) && !os.exists(folder))
}

@(test)
closing_removes_a_download_whose_facts_were_never_read :: proc(t: ^testing.T) {
	folder := folder_with("cat.png", CHECKER)
	defer forget_folder(folder)
	path := fmt.tprintf("%s\\cat.png", folder)
	p: Pool
	pool_init(&p, 0, 0, quiet, nil)
	job := new(Job, heap())
	job.work = Facts_Job{path = strings.clone(path, heap())}
	pool_submit(&p, {job})
	testing.expect(t, os.exists(path))
	pool_destroy(&p)
	testing.expect(t, !os.exists(path) && !os.exists(folder))
}

