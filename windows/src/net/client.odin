package net

import "base:runtime"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../model"
import "../sys"

DEFAULT_WORKERS :: 4
REPLY_BLOCK_SIZE :: 64 * 1024
AGENT :: "Kura"

CANCELLED :: model.Api_Error {
	code    = "cancelled",
	message = "The request was cancelled.",
}

Post :: #type proc(user: rawptr, msg: model.Msg)

Patience :: enum u8 {
	Library,
	Control,
	Other_Devices,
	Held,
}

Timeouts :: struct {
	connect_ms:  u32,
	answer_ms:   [Patience]u32,
	feed_ms:     u32,
	first_retry: time.Duration,
	retry:       time.Duration,
}

TIMEOUTS :: Timeouts {
	connect_ms = CONNECT_TIMEOUT_MS,
	answer_ms = {.Library = 60_000, .Control = 15_000, .Other_Devices = 35_000, .Held = 0},
	feed_ms = 60_000,
	first_retry = 200 * time.Millisecond,
	retry = #config(KURA_EVENTS_RETRY_MS, 2000) * time.Millisecond,
}

Client_Desc :: struct {
	workers:   int,
	post:      Post,
	user:      rawptr,
	files_dir: string,
}

Client :: struct {
	desc:      Client_Desc,
	timeouts:  Timeouts,
	allocator: runtime.Allocator,
	session:   sys.winhttp_HINTERNET,
	mutex:     sync.Mutex,
	cond:      sync.Cond,
	queue:     [dynamic]^Request,
	active:    [dynamic]^Request,
	stopping:  bool,
	threads:   [dynamic]^thread.Thread,
	next_id:   u64,
	files_dir: string,
	events:    Events,
	pending:   int,
	writes:    int,
}

client_init :: proc(c: ^Client, desc: Client_Desc, timeouts := TIMEOUTS) -> bool {
	c.desc = desc
	c.allocator = context.allocator
	c.timeouts = timeouts
	c.session = sys.winhttp_open(AGENT)
	if c.session == nil do return false
	c.files_dir = desc.files_dir != "" ? desc.files_dir : default_files_dir(c.allocator)
	c.queue = make([dynamic]^Request, c.allocator)
	c.active = make([dynamic]^Request, c.allocator)
	c.threads = make([dynamic]^thread.Thread, c.allocator)
	c.next_id = u64(time.to_unix_nanoseconds(time.now())) / 1000
	count := desc.workers > 0 ? desc.workers : DEFAULT_WORKERS
	for _ in 0 ..< count {
		t := thread.create_and_start_with_poly_data(c, worker)
		append(&c.threads, t)
	}
	events_init(&c.events, c)
	return true
}

client_destroy :: proc(c: ^Client) {
	if c.session == nil do return
	events_destroy(&c.events)
	sync.mutex_lock(&c.mutex)
	c.stopping = true
	for r in c.active do sys.winhttp_cancel(r.exchange.request)
	sync.cond_broadcast(&c.cond)
	sync.mutex_unlock(&c.mutex)
	for t in c.threads {
		thread.join(t)
		thread.destroy(t)
	}
	for r in c.queue do request_free(c, r)
	delete(c.queue)
	delete(c.active)
	delete(c.threads)
	sys.winhttp_close(c.session)
	if c.desc.files_dir == "" do delete(c.files_dir, c.allocator)
	c^ = {}
}

request_arena_destroy :: proc(r: ^Request) {
	virtual.arena_destroy(&r.arena)
}

request_free :: proc(c: ^Client, r: ^Request) {
	request_arena_destroy(r)
	free(r, c.allocator)
}

reply_arena :: proc(c: ^Client) -> ^virtual.Arena {
	arena := new(virtual.Arena, c.allocator)
	arena.minimum_block_size = REPLY_BLOCK_SIZE
	return arena
}

reply_free :: proc(arena: ^virtual.Arena, allocator := context.allocator) {
	context.allocator = allocator
	model.free_msg_arena(arena)
}

submit :: proc(c: ^Client, tag: model.Request_Tag, args: model.Http_Args, endpoint: Endpoint) -> u64 {
	r := new(Request, c.allocator)
	r.tag = tag
	build(r, args)
	allocator := virtual.arena_allocator(&r.arena)
	r.endpoint = {
		host   = strings.clone(endpoint.host, allocator),
		port   = endpoint.port,
		bearer = strings.clone(endpoint.bearer, allocator),
	}
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	c.next_id += 1
	r.id = c.next_id
	if r.method != .GET && r.target == .Library && r.reply != .Config do c.writes += 1
	sync.atomic_add(&c.pending, 1)
	append(&c.queue, r)
	sync.cond_signal(&c.cond)
	return r.id
}

HUNG_UP :: model.Api_Error {
	code    = "hung_up",
	message = "Kura's sync server hung up.",
}

stop :: proc(c: ^Client, call: typeid, generation: u64) {
	sync.mutex_lock(&c.mutex)
	for r in c.active do if r.tag.call == call && r.tag.generation == generation do sys.winhttp_cancel(r.exchange.request)
	waiting: ^Request
	for r, i in c.queue {
		if r.tag.call != call || r.tag.generation != generation do continue
		waiting = r
		ordered_remove(&c.queue, i)
		break
	}
	sync.mutex_unlock(&c.mutex)
	if waiting == nil do return
	fail(c, waiting.tag, CANCELLED)
	sync.atomic_sub(&c.pending, 1)
	request_free(c, waiting)
}

client_pending :: proc(c: ^Client) -> int {
	return sync.atomic_load(&c.pending)
}

fail :: proc(c: ^Client, tag: model.Request_Tag, err: model.Api_Error) {
	arena := reply_arena(c)
	allocator := virtual.arena_allocator(arena)
	failure := model.Request_Failed {
		tag = tag,
		arena = arena,
		error = {code = strings.clone(err.code, allocator), message = strings.clone(err.message, allocator), status = err.status},
	}
	deliver(c, failure, arena)
}

@(private)
deliver :: proc(c: ^Client, msg: model.Msg, arena: ^virtual.Arena) {
	sync.mutex_lock(&c.mutex)
	stopping := c.stopping
	sync.mutex_unlock(&c.mutex)
	if stopping {
		reply_free(arena, c.allocator)
		return
	}
	context.allocator = c.allocator
	c.desc.post(c.desc.user, msg)
}

@(private = "file")
next_request :: proc(c: ^Client) -> (r: ^Request, ok: bool) {
	sync.guard(&c.mutex)
	for len(c.queue) == 0 && !c.stopping do sync.cond_wait(&c.cond, &c.mutex)
	if c.stopping do return nil, false
	r = pop_front(&c.queue)
	r.exchange.request = sys.winhttp_new_request()
	append(&c.active, r)
	return r, true
}

@(private = "file")
finish :: proc(c: ^Client, r: ^Request) -> (cancelled: bool) {
	defer exchange_close(&r.exchange)
	sync.guard(&c.mutex)
	at, running := slice.linear_search(c.active[:], r)
	assert(running)
	unordered_remove(&c.active, at)
	return sys.winhttp_cancelled(r.exchange.request)
}

@(private = "file")
worker :: proc(c: ^Client) {
	for r in next_request(c) {
		run(c, r)
		sync.atomic_sub(&c.pending, 1)
		request_free(c, r)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
run :: proc(c: ^Client, r: ^Request) {
	arena := reply_arena(c)
	context.allocator = virtual.arena_allocator(arena)
	msg, err, ok := perform(c, r, arena)
	if ok && r.reply == .Pairing {
		deliver(c, msg, arena)
		arena = reply_arena(c)
		context.allocator = virtual.arena_allocator(arena)
		sync.atomic_sub(&c.pending, 1)
		_, _, _ = read_body(&r.exchange, r.target, context.temp_allocator, within = max(time.Duration))
		sync.atomic_add(&c.pending, 1)
		err, ok = HUNG_UP, false
	}
	cancelled := finish(c, r)
	if !ok {
		fail(c, r.tag, cancelled ? CANCELLED : err)
		reply_free(arena, c.allocator)
		return
	}
	if _, bare := msg.(model.Request_Done); bare {
		reply_free(arena, c.allocator)
		arena = nil
	}
	deliver(c, msg, arena)
}

@(private = "file")
perform :: proc(c: ^Client, r: ^Request, arena: ^virtual.Arena) -> (msg: model.Msg, err: model.Api_Error, ok: bool) {
	x := &r.exchange
	if !exchange_open(x, c.session, r.endpoint, r.method, r.path, c.timeouts.answer_ms[r.patience], c.timeouts.connect_ms) do return nil, transport_error(r.target, x.request.error), false
	if err, ok = send_body(x, r); !ok do return
	response: Response
	if response, err, ok = receive_head(x, r.target); !ok do return
	if !is_success(response.status) {
		if r.missing_ok && response.status == 404 do return model.Request_Done{tag = r.tag}, {}, true
		body, _, _ := read_body(x, r.target)
		return nil, decode_error(response.status, body), false
	}
	if r.reply == .File {
		path, made := file_destination(c.files_dir, r.purpose, r.id, r.file_name, response.content_type)
		if !made do return nil, {code = "file_write", message = "Couldn't make a folder for the file."}, false
		if err, ok = read_to_file(x, r.target, path); !ok do return
		return model.File_Ready{tag = r.tag, arena = arena, purpose = r.purpose, path = path}, {}, true
	}
	if r.reply == .Pairing do response.body, err, ok = read_line(x, r.target)
	else do response.body, err, ok = read_body(x, r.target)
	if !ok do return
	return decode_success(r, response, arena)
}
