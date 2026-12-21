package net

import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "../model"
import "../sys"

Events :: struct {
	client:     ^Client,
	mutex:      sync.Mutex,
	cond:       sync.Cond,
	thread:     ^thread.Thread,
	url:        string,
	endpoint:   Endpoint,
	generation: u64,
	following:  bool,
	quit:       bool,
	request:    ^sys.winhttp_Request,
	tried:      u64,
	opened:     int,
	seen:       u64,
}

events_init :: proc(e: ^Events, c: ^Client) {
	e.client = c
	e.thread = thread.create_and_start_with_poly_data(e, events_loop)
}

events_follow :: proc(e: ^Events, url: string) {
	sync.mutex_lock(&e.mutex)
	defer sync.mutex_unlock(&e.mutex)
	delete(e.url, e.client.allocator)
	e.url = strings.clone(url, e.client.allocator)
	e.endpoint, e.following = parse_base_url(e.url)
	e.generation += 1
	sys.winhttp_cancel(e.request)
	sync.cond_broadcast(&e.cond)
}

events_stop :: proc(e: ^Events) {
	sync.mutex_lock(&e.mutex)
	defer sync.mutex_unlock(&e.mutex)
	e.generation += 1
	e.following = false
	sys.winhttp_cancel(e.request)
	sync.cond_broadcast(&e.cond)
}

events_destroy :: proc(e: ^Events) {
	sync.mutex_lock(&e.mutex)
	e.quit = true
	e.generation += 1
	sys.winhttp_cancel(e.request)
	sync.cond_broadcast(&e.cond)
	sync.mutex_unlock(&e.mutex)
	thread.join(e.thread)
	thread.destroy(e.thread)
	delete(e.url, e.client.allocator)
	e^ = {}
}

events_connecting :: proc(e: ^Events) -> bool {
	sync.guard(&e.mutex)
	return e.following && e.tried != e.generation
}

events_opened :: proc(e: ^Events) -> int {
	return sync.atomic_load(&e.opened)
}

events_seen :: proc(e: ^Events) -> u64 {
	return sync.atomic_load(&e.seen)
}

library_head :: proc(c: ^Client, endpoint: Endpoint) -> (seq: u64, ok: bool) {
	context.allocator = context.temp_allocator
	x := Exchange{request = sys.winhttp_new_request()}
	defer exchange_close(&x)
	exchange_open(&x, c.session, endpoint, .GET, "/search?q=kura", CONNECT_TIMEOUT_MS) or_return
	exchange_send(&x, "Accept: application/json\r\n") or_return
	response, _ := receive_head(&x, .Library) or_return
	if !is_success(response.status) do return 0, false
	body, _ := read_body(&x, .Library) or_return
	answer: struct {
		seq: u64,
	}
	model.json_read(body, &answer) or_return
	return answer.seq, true
}

@(private = "file")
current :: proc(e: ^Events, generation: u64) -> bool {
	sync.mutex_lock(&e.mutex)
	defer sync.mutex_unlock(&e.mutex)
	return e.generation == generation
}

@(private = "file")
post_if_current :: proc(e: ^Events, generation: u64, msg: model.Msg) {
	if !current(e, generation) do return
	deliver(e.client, msg, nil)
}

@(private = "file")
mark_tried :: proc(e: ^Events, generation: u64) {
	sync.guard(&e.mutex)
	e.tried = generation
}

@(private = "file")
events_loop :: proc(e: ^Events) {
	opened_once: bool
	last_generation: u64
	for {
		sync.mutex_lock(&e.mutex)
		for !e.quit && !e.following do sync.cond_wait(&e.cond, &e.mutex)
		if e.quit {
			sync.mutex_unlock(&e.mutex)
			return
		}
		e.request = sys.winhttp_new_request()
		generation := e.generation
		endpoint := e.endpoint
		endpoint.host = strings.clone(endpoint.host, context.temp_allocator)
		sync.mutex_unlock(&e.mutex)
		x := Exchange{request = e.request}
		if generation != last_generation {
			opened_once = false
			last_generation = generation
		}
		opened_once |= follow_once(e, &x, endpoint, generation)
		sync.mutex_lock(&e.mutex)
		e.request = nil
		sync.mutex_unlock(&e.mutex)
		exchange_close(&x)
		mark_tried(e, generation)
		free_all(context.temp_allocator)
		delay := opened_once ? e.client.timeouts.retry : e.client.timeouts.first_retry
		sync.mutex_lock(&e.mutex)
		if e.generation == generation do sync.cond_wait_with_timeout(&e.cond, &e.mutex, delay)
		sync.mutex_unlock(&e.mutex)
	}
}

@(private = "file")
follow_once :: proc(e: ^Events, x: ^Exchange, endpoint: Endpoint, generation: u64) -> (opened: bool) {
	context.allocator = context.temp_allocator
	exchange_open(x, e.client.session, endpoint, .GET, "/events", e.client.timeouts.feed_ms, e.client.timeouts.connect_ms) or_return
	if !exchange_send(x, "Accept: text/event-stream\r\n") do return false
	response, _ := receive_head(x, .Library) or_return
	if response.status != 200 do return false
	post_if_current(e, generation, model.Events_Open{})
	sync.atomic_add(&e.opened, 1)
	mark_tried(e, generation)
	lines: Line_Reader
	for {
		data, read_ok := sys.winhttp_read_arrived(x.request)
		if !read_ok || len(data) == 0 do break
		pokes := line_reader_feed(&lines, data)
		for _ in 0 ..< pokes do post_if_current(e, generation, model.Events_Poke{})
		if pokes > 0 do sync.atomic_store(&e.seen, lines.posted)
	}
	line_reader_destroy(&lines)
	return true
}

LINE_KEPT :: 256

Line_Reader :: struct {
	partial: [dynamic]u8,
	id:      u64,
	posted:  u64,
}

line_reader_feed :: proc(l: ^Line_Reader, data: []u8) -> (events: int) {
	rest := data
	for len(rest) > 0 {
		newline := strings.index_byte(string(rest), '\n')
		if newline < 0 {
			keep(l, rest)
			break
		}
		keep(l, rest[:newline])
		line := strings.trim_right(string(l.partial[:]), "\r")
		if strings.has_prefix(line, "id:") do l.id, _ = strconv.parse_u64(strings.trim_space(line[len("id:"):]), 10)
		if strings.has_prefix(line, "event:") {
			events += 1
			l.posted = l.id
		}
		clear(&l.partial)
		rest = rest[newline + 1:]
	}
	return events
}

@(private = "file")
keep :: proc(l: ^Line_Reader, part: []u8) {
	append(&l.partial, ..part[:min(len(part), LINE_KEPT - len(l.partial))])
}

line_reader_destroy :: proc(l: ^Line_Reader) {
	delete(l.partial)
}
