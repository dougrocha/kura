#+build windows
package media

import "base:runtime"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"

import "../model"
import "../net"
import "../sys"

DECODE_WORKERS_MAX :: 4

DECODE_WORKERS_MIN :: 2

FETCH_WORKERS :: 4

AGENT :: "Kura"

Priority :: enum u8 {
	Visible,
	Nearby,
	Background,
}

Stage :: enum u8 {
	Decode,
	Fetch,
}

Refusal :: enum u8 {
	Missing,
	Failed,
	Not_Animated,
	Unplayable,
}

Picture :: union {
	Mip_Chain,
	Animation,
	Refusal,
}

Loop :: struct {
	side:   int,
	budget: int,
	cover:  bool,
}

Facts_Job :: struct {
	key:  model.Image_Key,
	path: string,
	post: net.Post,
	user: rawptr,
}

Work :: union #no_nil {
	Variant,
	Loop,
	Facts_Job,
}

Job :: struct {
	work:      Work,
	priority:  Priority,
	cancelled: bool,
	entry:     ^Entry,
	source:    Source,
	fetched:   Maybe([]u8),
	picture:   Picture,
}

Lane :: struct {
	cond:        sync.Cond,
	queues:      [Priority][dynamic]^Job,
	heavy:       int,
	heavy_limit: int,
}

Pool :: struct {
	mutex:     sync.Mutex,
	lanes:     [Stage]Lane,
	done:      [dynamic]^Job,
	running:   int,
	woken:     bool,
	stopping:  bool,
	threads:   [dynamic]^thread.Thread,
	session:   sys.winhttp_HINTERNET,
	active:    [dynamic]^net.Exchange,
	wake:      proc "contextless" (user: rawptr),
	wake_user: rawptr,
}

heap :: proc() -> mem.Allocator {
	return runtime.heap_allocator()
}

decode_workers :: proc(cores: int) -> int {
	return clamp(cores - 2, DECODE_WORKERS_MIN, DECODE_WORKERS_MAX)
}

pool_init :: proc(p: ^Pool, decoders, fetchers: int, wake: proc "contextless" (user: rawptr), wake_user: rawptr) {
	context.allocator = heap()
	p.wake, p.wake_user = wake, wake_user
	p.lanes[.Decode].heavy_limit = max(decoders / 2, 1)
	p.lanes[.Fetch].heavy_limit = max(fetchers / 2, 1)
	for &lane in p.lanes {
		for &queue in lane.queues do queue = make([dynamic]^Job)
	}
	p.done = make([dynamic]^Job)
	p.active = make([dynamic]^net.Exchange)
	p.threads = make([dynamic]^thread.Thread)
	for _ in 0 ..< decoders do append(&p.threads, thread.create_and_start_with_poly_data(p, decode_worker))
	for _ in 0 ..< fetchers do append(&p.threads, thread.create_and_start_with_poly_data(p, fetch_worker))
}

pool_destroy :: proc(p: ^Pool) {
	sync.mutex_lock(&p.mutex)
	p.stopping = true
	for x in p.active do sys.winhttp_cancel(x.request)
	for &lane in p.lanes do sync.cond_broadcast(&lane.cond)
	sync.mutex_unlock(&p.mutex)
	for t in p.threads {
		thread.join(t)
		thread.destroy(t)
	}
	for &lane in p.lanes {
		for &queue in lane.queues {
			for job in queue do job_free(job)
			delete(queue)
		}
	}
	for job in p.done do job_free(job)
	delete(p.done)
	delete(p.active)
	delete(p.threads)
	sys.winhttp_close(p.session)
	p^ = {}
}

job_free :: proc(job: ^Job) {
	source_destroy(&job.source, heap())
	delete(job.fetched.? or_else nil, heap())
	picture_destroy(&job.picture)
	if facts, is := job.work.(Facts_Job); is {
		os.remove(facts.path)
		os.remove(os.dir(facts.path))
		delete(facts.path, heap())
	}
	free(job, heap())
}

picture_destroy :: proc(picture: ^Picture) {
	switch &made in picture {
	case Mip_Chain:
		mip_chain_destroy(&made, heap())
	case Animation:
		animation_destroy(&made, heap())
	case Refusal:
	}
}

is_heavy :: proc(job: ^Job) -> bool {
	_, is_still := job.work.(Variant)
	return !is_still
}

first_stage :: proc(job: ^Job) -> Stage {
	_, is_loop := job.work.(Loop)
	return is_loop ? .Fetch : .Decode
}

pool_submit :: proc(p: ^Pool, jobs: []^Job) {
	if len(jobs) == 0 do return
	sync.mutex_lock(&p.mutex)
	#reverse for job in jobs do lane_push(p, first_stage(job), job)
	sync.mutex_unlock(&p.mutex)
}

pool_raise :: proc(p: ^Pool, job: ^Job) {
	sync.guard(&p.mutex)
	for &lane in p.lanes {
		queue := &lane.queues[job.priority]
		for queued, at in queue {
			if queued != job do continue
			ordered_remove(queue, at)
			append(&lane.queues[.Visible], job)
			break
		}
	}
	job.priority = .Visible
}

pool_sweep :: proc(p: ^Pool) {
	sync.guard(&p.mutex)
	for &lane in p.lanes {
		for &queue in lane.queues {
			kept := 0
			for job in queue {
				if sync.atomic_load(&job.cancelled) {
					job_free(job)
					continue
				}
				queue[kept] = job
				kept += 1
			}
			resize(&queue, kept)
		}
	}
}

pool_take :: proc(p: ^Pool) -> (done: [dynamic]^Job) {
	sync.guard(&p.mutex)
	if len(p.done) == 0 do return
	done = p.done
	p.done = make([dynamic]^Job, heap())
	p.woken = false
	return
}

pool_busy :: proc(p: ^Pool) -> bool {
	sync.guard(&p.mutex)
	if p.running > 0 || len(p.done) > 0 do return true
	for lane in p.lanes {
		for queue in lane.queues do if len(queue) > 0 do return true
	}
	return false
}

pool_session :: proc(p: ^Pool) -> sys.winhttp_HINTERNET {
	sync.guard(&p.mutex)
	if p.session == nil && !p.stopping do p.session = sys.winhttp_open(AGENT)
	return p.session
}

pool_track :: proc(p: ^Pool, x: ^net.Exchange) -> bool {
	sync.guard(&p.mutex)
	if p.stopping do return false
	append(&p.active, x)
	return true
}

pool_untrack :: proc(p: ^Pool, x: ^net.Exchange) {
	sync.guard(&p.mutex)
	at, tracked := slice.linear_search(p.active[:], x)
	assert(tracked)
	unordered_remove(&p.active, at)
}

lane_next :: proc(lane: ^Lane) -> ^Job {
	for &queue, priority in lane.queues {
		for step in 0 ..< len(queue) {
			at := priority == .Background ? step : len(queue) - 1 - step
			job := queue[at]
			if is_heavy(job) && lane.heavy >= lane.heavy_limit do continue
			ordered_remove(&queue, at)
			return job
		}
	}
	return nil
}

@(private = "file")
lane_push :: proc(p: ^Pool, stage: Stage, job: ^Job) {
	lane := &p.lanes[stage]
	append(&lane.queues[job.priority], job)
	sync.cond_signal(&lane.cond)
}

@(private = "file")
lane_take :: proc(p: ^Pool, stage: Stage) -> ^Job {
	sync.guard(&p.mutex)
	lane := &p.lanes[stage]
	for !p.stopping {
		if job := lane_next(lane); job != nil {
			p.running += 1
			if is_heavy(job) do lane.heavy += 1
			return job
		}
		sync.cond_wait(&lane.cond, &p.mutex)
	}
	return nil
}

@(private = "file")
lane_release :: proc(p: ^Pool, stage: Stage, heavy: bool) {
	sync.guard(&p.mutex)
	p.running -= 1
	if !heavy do return
	lane := &p.lanes[stage]
	lane.heavy -= 1
	sync.cond_signal(&lane.cond)
}

@(private = "file")
pass_on :: proc(p: ^Pool, stage: Stage, job: ^Job) {
	sync.guard(&p.mutex)
	lane_push(p, stage, job)
}

@(private = "file")
finish :: proc(p: ^Pool, job: ^Job, picture: Picture) {
	job.picture = picture
	if sync.atomic_load(&job.cancelled) {
		job_free(job)
		return
	}
	sync.mutex_lock(&p.mutex)
	append(&p.done, job)
	first := !p.woken
	p.woken = true
	sync.mutex_unlock(&p.mutex)
	if first do p.wake(p.wake_user)
}

@(private = "file")
decode_worker :: proc(p: ^Pool) {
	defer decoder_thread_end()
	for {
		job := lane_take(p, .Decode)
		if job == nil do return
		heavy := is_heavy(job)
		decode_step(p, job)
		lane_release(p, .Decode, heavy)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
fetch_worker :: proc(p: ^Pool) {
	for {
		job := lane_take(p, .Fetch)
		if job == nil do return
		heavy := is_heavy(job)
		fetch_step(p, job)
		lane_release(p, .Fetch, heavy)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
fetch_step :: proc(p: ^Pool, job: ^Job) {
	server, known := job.source.server.?
	if !known || sync.atomic_load(&job.cancelled) {
		finish(p, job, Refusal.Missing)
		return
	}
	data, err := fetch(p, server, job.source.path, heap())
	switch err {
	case .None:
		job.fetched = data
		pass_on(p, .Decode, job)
	case .Unreachable:
		finish(p, job, Refusal.Missing)
	case .Refused:
		finish(p, job, Refusal.Failed)
	}
}

@(private = "file")
decode_step :: proc(p: ^Pool, job: ^Job) {
	if sync.atomic_load(&job.cancelled) {
		job_free(job)
		return
	}
	switch work in job.work {
	case Variant:
		decode_still_job(p, job, work)
	case Loop:
		finish(p, job, decode_loop(job.fetched.?, work, &job.cancelled))
	case Facts_Job:
		facts := read_facts_file(work.path)
		job_free(job)
		work.post(work.user, model.Facts_Read{key = work.key, facts = facts})
	}
}

@(private = "file")
decode_still_job :: proc(p: ^Pool, job: ^Job, variant: Variant) {
	data, fetched := job.fetched.?
	found := fetched
	if !fetched do data, found = read_thumbnail(job.source, heap())
	defer if !fetched do delete(data, heap())
	if chain, decoded := decode_thumbnail(data, variant, heap()); decoded {
		finish(p, job, chain)
	} else if !fetched && job.source.server != nil {
		pass_on(p, .Fetch, job)
	} else {
		finish(p, job, found ? Refusal.Failed : Refusal.Missing)
	}
}

@(private = "file")
decode_loop :: proc(data: []u8, loop: Loop, cancelled: ^bool) -> Picture {
	animation, err := decode_animation(data, loop.side, loop.budget, heap(), loop.cover, cancelled)
	switch err {
	case .None:
		return animation
	case .Not_Animated:
		return Refusal.Not_Animated
	case .Undecodable, .Over_Budget:
	}
	return Refusal.Unplayable
}
