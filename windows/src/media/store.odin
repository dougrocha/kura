#+build windows
package media

import "core:container/intrusive/list"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"

import "../model"
import "../net"
import "veil:draw"

VIEWERS_MAX :: 2

WANTED_FRAMES :: 2

FADE_SECONDS :: 0.12

MISSING_RETRY :: 2.0

FAILED_RETRY :: 30.0

TRIM_KEEPS :: 64

LARGEST_FIRST :: [?]Variant{.Preview, .Thumb_256, .Thumb_128, .Thumb_64}

CELL_BUDGET :: 6 << 20

LOOP_STEP_LEAST :: 1.0 / 60

CLOCK_SLACK :: 1e-6

PREVIEW_LOOP :: Loop{side = 1000, budget = FRAME_BUDGET}

State :: enum u8 {
	Loading,
	Ready,
	Missing,
	Failed,
	Not_Animated,
	No_Room,
}

Class :: enum u8 {
	Thumbs,
	Previews,
	Loops,
}

Budget :: struct {
	bytes:    int,
	textures: int,
}

Budgets :: [Class]Budget

DEFAULT_BUDGETS :: Budgets {
	.Thumbs   = {128 << 20, 3000},
	.Previews = {64 << 20, 16},
	.Loops    = {ANIMATIONS_BUDGET, 512},
}

Still :: struct {
	state:   State,
	texture: draw.Texture,
	size:    [2]f32,
	opacity: f32,
}

Playback :: struct {
	state:    State,
	texture:  draw.Texture,
	uv:       [4]f32,
	size:     [2]f32,
	duration: f64,
}

Frame_Needs :: struct {
	animating: bool,
	wake_at:   f64,
}

Class_Stats :: struct {
	entries:  int,
	ready:    int,
	textures: int,
	bytes:    int,
}

Entry_Key :: struct {
	image: model.Image_Key,
	shape: union #no_nil {
		Variant,
		Loop,
	},
}

Waiting :: struct {}

Uploading :: struct {}

Shown :: struct {
	since: f64,
}

Crowded_Out :: struct {}

Phase :: union #no_nil {
	Waiting,
	Uploading,
	Shown,
	Crowded_Out,
	Refusal,
}

Entry :: struct {
	node:       list.Node,
	key:        Entry_Key,
	phase:      Phase,
	job:        ^Job,
	textures:   [dynamic]draw.Texture,
	size:       [2]f32,
	animation:  Animation,
	wants:      Budget,
	stamps:     [VIEWERS_MAX]u64,
	shown:      [VIEWERS_MAX]u64,
	retry_at:   f64,
	source_seq: u64,
}

@(private)
Cache :: struct {
	order:    list.List,
	entries:  int,
	textures: int,
	bytes:    int,
}

@(private)
Viewer :: struct {
	frame: u64,
	away:  bool,
}

Store :: struct {
	open:          bool,
	renderer:      ^draw.Renderer,
	pool:          Pool,
	budgets:       Budgets,
	entries:       map[Entry_Key]^Entry,
	caches:        [Class]Cache,
	working:       [dynamic]^Entry,
	uploading:     [dynamic]^Entry,
	fresh:         [dynamic]^Job,
	arrived:       [dynamic]^Job,
	viewers:       [VIEWERS_MAX]Viewer,
	viewer:        int,
	now:           f64,
	reduce_motion: bool,
	needs:         Frame_Needs,
	folder:        string,
	url:           string,
	server:        Maybe(net.Endpoint),
	starting:      bool,
	source_seq:    u64,
}

store_init :: proc(s: ^Store, renderer: ^draw.Renderer, budgets: Budgets, wake: proc "contextless" (user: rawptr), wake_user: rawptr) {
	context.allocator = heap()
	s.renderer = renderer
	s.budgets = budgets
	s.entries = make(map[Entry_Key]^Entry)
	s.working = make([dynamic]^Entry)
	s.uploading = make([dynamic]^Entry)
	s.fresh = make([dynamic]^Job)
	s.arrived = make([dynamic]^Job)
	s.source_seq = 1
	s.open = true
	pool_init(&s.pool, decode_workers(os.get_processor_core_count()), FETCH_WORKERS, wake, wake_user)
}

store_destroy :: proc(s: ^Store) {
	for e in s.working do sync.atomic_store(&e.job.cancelled, true)
	pool_destroy(&s.pool)
	for job in s.fresh do job_free(job)
	for job in s.arrived do job_free(job)
	for _, e in s.entries {
		for t in e.textures do draw.texture_destroy(s.renderer, t)
		entry_free(e)
	}
	delete(s.entries)
	delete(s.working)
	delete(s.uploading)
	delete(s.fresh)
	delete(s.arrived)
	delete(s.folder, heap())
	delete(s.url, heap())
	s^ = {}
}

store_set_source :: proc(s: ^Store, folder, url: string, starting: bool) {
	s.starting = starting
	if folder == s.folder && url == s.url do return
	delete(s.folder, heap())
	delete(s.url, heap())
	s.folder = strings.clone(folder, heap())
	s.url = strings.clone(url, heap())
	server, known := net.parse_base_url(s.url)
	s.server = known ? server : nil
	s.source_seq += 1
}

frame_begin :: proc(s: ^Store, viewer: int, now: f64, reduce_motion: bool) {
	s.viewer = viewer
	s.viewers[viewer].frame += 1
	s.viewers[viewer].away = false
	s.now = now
	s.reduce_motion = reduce_motion
	s.needs = {}
	settle_arrived(s)
	settle_uploads(s)
}

frame_end :: proc(s: ^Store) -> Frame_Needs {
	dropped := false
	for at := len(s.working) - 1; at >= 0; at -= 1 {
		if is_wanted(s, s.working[at]) do continue
		entry_remove(s, s.working[at])
		dropped = true
	}
	if dropped do pool_sweep(&s.pool)
	pool_submit(&s.pool, s.fresh[:])
	clear(&s.fresh)
	return s.needs
}

viewer_away :: proc(s: ^Store, viewer: int) {
	s.viewers[viewer].away = true
}

still :: proc(s: ^Store, image: ^model.Image, variant: Variant) -> Still {
	return show(s, want(s, image, still_key(image.key, variant), .Visible))
}

prefetch :: proc(s: ^Store, image: ^model.Image, variant: Variant) {
	want(s, image, still_key(image.key, variant), .Nearby)
}

stand_in :: proc(s: ^Store, key: model.Image_Key) -> (picture: Still, ok: bool) {
	for variant in LARGEST_FIRST {
		e := s.entries[still_key(key, variant)] or_continue
		if _, ready := e.phase.(Shown); !ready do continue
		stamp(s, e)
		picture, ok = show(s, e), true
		if picture.opacity == 1 do break
	}
	return
}

playback :: proc(s: ^Store, image: ^model.Image, loop: Loop, started: f64) -> Playback {
	if !image.animatable do return {state = .Not_Animated}
	e := want(s, image, {image.key, loop}, .Visible)
	if _, ready := e.phase.(Shown); !ready do return {state = report(s, e)}
	index, next := animation_frame_at(e.animation, s.now - started + CLOCK_SLACK)
	sheet, uv := frame_uv(e.animation, index)
	if next < math.INF_F64 do wake_by(s, max(started + next, s.now + LOOP_STEP_LEAST))
	return {
		state = .Ready,
		texture = e.textures[sheet],
		uv = uv,
		size = {f32(e.animation.frame_width), f32(e.animation.frame_height)},
		duration = e.animation.duration,
	}
}

loop_duration :: proc(s: ^Store, key: model.Image_Key) -> (duration: f64, ok: bool) {
	it := list.iterator_head(s.caches[.Loops].order, Entry, "node")
	for e in list.iterate_next(&it) {
		if e.key.image != key do continue
		if _, ready := e.phase.(Shown); ready do return e.animation.duration, true
	}
	return
}

read_facts_later :: proc(s: ^Store, key: model.Image_Key, path: string, post: net.Post, user: rawptr) {
	job := new(Job, heap())
	job.priority = .Background
	job.work = Facts_Job {
		key  = key,
		path = strings.clone(path, heap()),
		post = post,
		user = user,
	}
	pool_submit(&s.pool, {job})
}

store_update :: proc(s: ^Store, now: f64) -> (changed: bool) {
	s.now = now
	jobs := pool_take(&s.pool)
	defer delete(jobs)
	for job in jobs {
		if !sync.atomic_load(&job.cancelled) && !is_shown(s, job.entry) {
			append(&s.arrived, job)
			continue
		}
		changed |= settle_job(s, job)
	}
	return
}

store_busy :: proc(s: ^Store) -> bool {
	return pool_busy(&s.pool)
}

trim :: proc(s: ^Store) {
	for class in Class {
		keep := class == .Thumbs ? TRIM_KEEPS : 0
		it := list.iterator_head(s.caches[class].order, Entry, "node")
		for e in list.iterate_next(&it) {
			if is_wanted(s, e) do continue
			if keep > 0 {
				keep -= 1
				continue
			}
			entry_remove(s, e)
		}
	}
	pool_sweep(&s.pool)
	settle_arrived(s)
}

store_stats :: proc(s: ^Store) -> (stats: [Class]Class_Stats) {
	for cache, class in s.caches {
		stats[class] = {
			entries  = cache.entries,
			textures = cache.textures,
			bytes    = cache.bytes,
		}
	}
	for _, e in s.entries {
		if _, ready := e.phase.(Shown); ready do stats[class_of(e.key)].ready += 1
	}
	return
}

@(private)
still_key :: proc(image: model.Image_Key, variant: Variant) -> Entry_Key {
	return {image, variant}
}

@(private)
class_of :: proc(key: Entry_Key) -> Class {
	switch shape in key.shape {
	case Variant:
		return shape == .Preview ? .Previews : .Thumbs
	case Loop:
	}
	return .Loops
}

@(private)
holds :: proc(e: ^Entry) -> Budget {
	return len(e.textures) == 0 ? {} : e.wants
}

@(private)
is_wanted :: proc(s: ^Store, e: ^Entry) -> bool {
	for viewer, i in s.viewers {
		if e.stamps[i] != 0 && !viewer.away && viewer.frame - e.stamps[i] <= WANTED_FRAMES do return true
	}
	return false
}

@(private = "file")
is_shown :: proc(s: ^Store, e: ^Entry) -> bool {
	for viewer, i in s.viewers {
		if e.shown[i] != 0 && !viewer.away && viewer.frame == e.shown[i] do return true
	}
	return false
}

@(private = "file")
stamp :: proc(s: ^Store, e: ^Entry) {
	e.stamps[s.viewer] = s.viewers[s.viewer].frame
	order := &s.caches[class_of(e.key)].order
	if order.head == &e.node do return
	list.remove(order, &e.node)
	list.push_front(order, &e.node)
}

@(private = "file")
want :: proc(s: ^Store, image: ^model.Image, key: Entry_Key, priority: Priority) -> ^Entry {
	e, known := s.entries[key]
	if !known do e = entry_create(s, key)
	stamp(s, e)
	if priority == .Visible do e.shown[s.viewer] = s.viewers[s.viewer].frame
	if e.job != nil {
		if priority < e.job.priority do pool_raise(&s.pool, e.job)
	} else if needs_job(s, e) {
		start_job(s, e, image, priority)
	}
	return e
}

@(private = "file")
needs_job :: proc(s: ^Store, e: ^Entry) -> bool {
	switch phase in e.phase {
	case Waiting:
		return true
	case Uploading, Shown:
		return false
	case Crowded_Out:
		return has_room(s, e)
	case Refusal:
		return phase != .Not_Animated && (e.source_seq != s.source_seq || (phase != .Unplayable && s.now >= e.retry_at))
	}
	return false
}

@(private = "file")
start_job :: proc(s: ^Store, e: ^Entry, image: ^model.Image, priority: Priority) {
	job := new(Job, heap())
	job.priority = priority
	job.entry = e
	job.source.hash = strings.clone(image.hash, heap())
	if server, known := s.server.?; known do job.source.server = net.Endpoint{host = strings.clone(server.host, heap()), port = server.port}
	switch shape in e.key.shape {
	case Variant:
		job.work = shape
		job.source.file = file_for(shape)
		job.source.folder = strings.clone(s.folder, heap())
		job.source.path = thumbnail_path(image.thumbnail_url, job.source.file, heap())
	case Loop:
		job.work = shape
		job.source.path = strings.clone(image.file_url, heap())
	}
	e.job = job
	e.source_seq = s.source_seq
	append(&s.working, e)
	append(&s.fresh, job)
}

@(private)
report :: proc(s: ^Store, e: ^Entry) -> State {
	switch phase in e.phase {
	case Waiting:
	case Uploading:
		s.needs.animating = true
	case Shown:
		return .Ready
	case Crowded_Out:
		return .No_Room
	case Refusal:
		if phase == .Missing && e.job == nil && s.server != nil do wake_by(s, e.retry_at)
		switch phase {
		case .Missing:
			return s.starting ? .Loading : .Missing
		case .Failed, .Unplayable:
			return .Failed
		case .Not_Animated:
			return .Not_Animated
		}
	}
	return .Loading
}

@(private = "file")
show :: proc(s: ^Store, e: ^Entry) -> (picture: Still) {
	picture.state = report(s, e)
	shown, ready := e.phase.(Shown)
	if !ready do return
	picture.texture = e.textures[0]
	picture.size = e.size
	picture.opacity = s.reduce_motion ? 1 : f32(clamp((s.now - shown.since) / FADE_SECONDS, 0, 1))
	if picture.opacity < 1 do s.needs.animating = true
	return
}

@(private = "file")
wake_by :: proc(s: ^Store, at: f64) {
	s.needs.wake_at = s.needs.wake_at == 0 ? at : min(s.needs.wake_at, at)
}

@(private = "file")
settle_uploads :: proc(s: ^Store) {
	waiting: for at := len(s.uploading) - 1; at >= 0; at -= 1 {
		e := s.uploading[at]
		for t in e.textures {
			if !draw.texture_ready(s.renderer, t) do continue waiting
		}
		e.phase = Shown{s.now}
		unordered_remove(&s.uploading, at)
	}
}

@(private = "file")
settle_arrived :: proc(s: ^Store) {
	for job in s.arrived do settle_job(s, job)
	clear(&s.arrived)
}

@(private = "file")
settle_job :: proc(s: ^Store, job: ^Job) -> (settled: bool) {
	defer job_free(job)
	if sync.atomic_load(&job.cancelled) do return false
	e := job.entry
	assert(e.job == job)
	e.job = nil
	forget(&s.working, e)
	switch &picture in job.picture {
	case Mip_Chain:
		e.wants = {len(picture.buffer), 1}
		admit(s, e, make_room(s, e) && upload_still(s, e, &picture))
	case Animation:
		e.wants = {picture.bytes, len(picture.sheets)}
		admit(s, e, make_room(s, e) && upload_loop(s, e, &picture))
	case Refusal:
		e.phase = picture
		e.retry_at = s.now + (picture == .Missing ? MISSING_RETRY : FAILED_RETRY)
	}
	return true
}

@(private = "file")
admit :: proc(s: ^Store, e: ^Entry, uploaded: bool) {
	if !uploaded {
		e.phase = Crowded_Out{}
		return
	}
	cache := &s.caches[class_of(e.key)]
	cache.textures += e.wants.textures
	cache.bytes += e.wants.bytes
	assert(!over_budget(s, class_of(e.key), {}))
	e.phase = Uploading{}
	append(&s.uploading, e)
}

@(private = "file")
release_pixels :: proc(data: []u8) {
	delete(data, heap())
}

@(private = "file")
upload_still :: proc(s: ^Store, e: ^Entry, chain: ^Mip_Chain) -> bool {
	base := chain.levels[0]
	texture := draw.texture_create(s.renderer, {u32(base.width), u32(base.height), u32(len(chain.levels))}) or_return
	append(&e.textures, texture)
	e.size = {f32(base.width), f32(base.height)}
	#reverse for level, mip in chain.levels {
		pixels := draw.Pixels {
			data   = level.pixels,
			width  = u32(level.width),
			height = u32(level.height),
			mip    = u32(mip),
		}
		if mip == 0 do pixels.release = release_pixels
		draw.texture_write(s.renderer, texture, pixels)
	}
	chain.buffer = nil
	return true
}

@(private = "file")
upload_loop :: proc(s: ^Store, e: ^Entry, animation: ^Animation) -> bool {
	for sheet in animation.sheets {
		texture, ok := draw.texture_create(s.renderer, {u32(sheet.width), u32(sheet.height), 1})
		if !ok {
			for t in e.textures do draw.texture_destroy(s.renderer, t)
			clear(&e.textures)
			return false
		}
		append(&e.textures, texture)
	}
	for &sheet, i in animation.sheets {
		pixels := draw.Pixels {
			data    = sheet.pixels,
			width   = u32(sheet.width),
			height  = u32(sheet.height),
			release = release_pixels,
		}
		draw.texture_write(s.renderer, e.textures[i], pixels)
		sheet.pixels = nil
	}
	e.animation = animation^
	animation^ = {}
	return true
}

@(private = "file")
over_budget :: proc(s: ^Store, class: Class, more: Budget) -> bool {
	cache, budget := &s.caches[class], s.budgets[class]
	return cache.bytes + more.bytes > budget.bytes || cache.textures + more.textures > budget.textures
}

@(private = "file")
make_room :: proc(s: ^Store, keep: ^Entry) -> bool {
	class := class_of(keep.key)
	it := list.iterator_tail(s.caches[class].order, Entry, "node")
	for over_budget(s, class, keep.wants) {
		e := list.iterate_prev(&it) or_return
		if e == keep || len(e.textures) == 0 || is_wanted(s, e) do continue
		entry_remove(s, e)
	}
	return true
}

@(private = "file")
has_room :: proc(s: ^Store, keep: ^Entry) -> bool {
	class := class_of(keep.key)
	held := keep.wants
	it := list.iterator_head(s.caches[class].order, Entry, "node")
	for e in list.iterate_next(&it) {
		if e == keep || !is_wanted(s, e) do continue
		held.bytes += holds(e).bytes
		held.textures += holds(e).textures
	}
	return held.bytes <= s.budgets[class].bytes && held.textures <= s.budgets[class].textures
}

@(private = "file")
entry_create :: proc(s: ^Store, key: Entry_Key) -> ^Entry {
	class := class_of(key)
	cache := &s.caches[class]
	if cache.entries >= s.budgets[class].textures {
		it := list.iterator_tail(cache.order, Entry, "node")
		for e in list.iterate_prev(&it) {
			if is_wanted(s, e) do continue
			entry_remove(s, e)
			break
		}
	}
	e := new(Entry, heap())
	e.key = key
	e.textures = make([dynamic]draw.Texture, heap())
	s.entries[key] = e
	list.push_front(&cache.order, &e.node)
	cache.entries += 1
	return e
}

@(private = "file")
entry_remove :: proc(s: ^Store, e: ^Entry) {
	if e.job != nil {
		sync.atomic_store(&e.job.cancelled, true)
		forget(&s.working, e)
	}
	if _, uploading := e.phase.(Uploading); uploading do forget(&s.uploading, e)
	cache := &s.caches[class_of(e.key)]
	for t in e.textures do draw.texture_destroy(s.renderer, t)
	cache.textures -= holds(e).textures
	cache.bytes -= holds(e).bytes
	cache.entries -= 1
	list.remove(&cache.order, &e.node)
	delete_key(&s.entries, e.key)
	entry_free(e)
}

@(private = "file")
entry_free :: proc(e: ^Entry) {
	animation_destroy(&e.animation, heap())
	delete(e.textures)
	free(e, heap())
}

@(private = "file")
forget :: proc(entries: ^[dynamic]^Entry, e: ^Entry) {
	at, listed := slice.linear_search(entries[:], e)
	assert(listed)
	unordered_remove(entries, at)
}
