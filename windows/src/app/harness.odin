package app

import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:time"
import "../media"
import "../model"
import "../net"
import "../shell"
import "veil:draw"
import backend "veil:graphics/backend"
import "veil:input"
import "veil:platform"
import "veil:ui"
import "veil:uitest"

foreign import kernel32 "system:Kernel32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign kernel32 {
	SetErrorMode :: proc(mode: u32) -> u32 ---
}

@(private = "file")
NO_CRASH_DIALOGS :: 0x0001 | 0x0002

HARNESS_LOCALE :: "en-us"

HARNESS_VERSION :: "1.2.3"

HARNESS_CLOCK :: 1000.0

HARNESS_DATE :: 1767225600.0

HARNESS_LOOK :: input.Look {
	accent          = platform.DEFAULT_ACCENT,
	caret_blink_ms  = 530,
	double_click_ms = 500,
}

HARNESS_GPU_BUDGET :: 384 << 20

HARNESS_IDLE_WINDOW :: time.Second

HARNESS_REST_STEPS :: 625

HARNESS_STEP :: 16 * time.Millisecond

HARNESS_REPLY_LIMIT :: 30 * time.Second

HARNESS_POLL :: 8 * time.Millisecond

HARNESS_LOADING_LIMIT :: 60 * time.Second

NO_VALIDATION :: "Vulkan's validation layer isn't loaded; set VK_ADD_LAYER_PATH to its folder"

NO_SANDBOX :: "a script needs --out, and either KURA_URL or all of KURA_LIBRARY, KURA_STATE and KURA_CONFIG, so it never opens a real library"

@(private = "file")
SANDBOX_VARIABLES := [?]string{"KURA_LIBRARY", "KURA_STATE", "KURA_CONFIG"}

Harness :: struct {
	app:           ^App,
	now:           f64,
	shown:         Host_Kind,
	folder:        string,
	frame_arena:   virtual.Arena,
	posted:        sync.Sema,
	validation:    int,
	duplicate_ids: int,
	warming:       bool,
	holding:       bool,
	loading:       bool,
	skipping:      bool,
	changed:       bool,
	main_behind:   bool,
	away:          bool,
	stopping:      bool,
	writes:        int,
	feed:          int,
	change:        u64,
	quiet:         u64,
	change_feed:   int,
	outside:       net.Client,
	outside_ready: bool,
	outside_reply: Outside_Reply,
	memory:        win.SIZE_T,
}

Outside_Reply :: struct {
	mutex:  sync.Mutex,
	cond:   sync.Cond,
	msg:    model.Msg,
}

@(private = "file")
idle_cpu: time.Duration

harness_main :: proc(app: ^App) -> int {
	SetErrorMode(NO_CRASH_DIALOGS)
	win.timeBeginPeriod(1)
	h := new(Harness)
	defer free(h)
	h.app = app
	h.now = HARNESS_CLOCK
	h.folder = filepath.dir(app.options.harness)
	context.logger = {
		procedure    = harness_log,
		data         = h,
		lowest_level = .Warning,
	}
	if !harness_sandboxed(app.options) {
		fmt.println("FAIL ", NO_SANDBOX)
		return EXIT_USAGE
	}
	passed := false
	if problem := harness_open(h); problem != "" {
		fmt.println("FAIL ", problem)
	} else {
		report := uitest.run(app.options.harness, harness_host(h), {
			out_dir = app.options.out,
			idle_window = HARNESS_IDLE_WINDOW,
			loading_limit = HARNESS_LOADING_LIMIT,
			cpu_clock = proc() -> time.Duration {return idle_cpu},
		})
		uitest.report_print(report)
		passed = uitest.report_passed(report)
	}
	if h.duplicate_ids > 0 {
		fmt.printfln("FAIL  %d boxes shared an id with another box", h.duplicate_ids)
		passed = false
	}
	before := h.validation
	harness_close(h)
	if h.validation > before {
		fmt.printfln("FAIL  %d validation errors while closing", h.validation - before)
		passed = false
	}
	return passed ? 0 : 1
}

harness_open :: proc(h: ^Harness) -> (problem: string) {
	app := h.app
	app.platform.look = HARNESS_LOOK
	app.mailbox.wake = proc "contextless" (user: rawptr) {sync.sema_post((^sync.Sema)(user))}
	app.mailbox.wake_user = &h.posted
	app.now = h.now
	app.options.version = HARNESS_VERSION

	persist_start(app, persist_paths(persist_places(app.options, context.temp_allocator), context.temp_allocator), app.now)
	app.model.usage_epoch = HARNESS_DATE - app.now
	if !net.client_init(&app.net, {post = post, user = app}) do return NO_NETWORK
	add_open(app, nil)
	if problem = gpu_open(app); problem != "" do return
	if app.gpu.debug_messenger == 0 do return NO_VALIDATION
	for kind in Host_Kind {
		size := [2]f32{f32(WINDOW_SIZE.x), f32(WINDOW_SIZE.y)}
		canvas_open(app, kind, size, 1)
	}
	model.emit(&app.model, model.Fx_Server{})
	model.settings_apply(&app.model)
	effects_run(app)
	host_show(app, &app.hosts[.Main], true)
	return ""
}

harness_close :: proc(h: ^Harness) {
	if h.outside_ready do net.client_destroy(&h.outside)
	reply_drop(h.outside_reply.msg)
	app_close(h.app)
	virtual.arena_destroy(&h.frame_arena)
}

harness_host :: proc(h: ^Harness) -> uitest.Host {
	return {
		user = h,
		commands = HARNESS_COMMANDS[:],
		frame = harness_frame,
		resize = proc(user: rawptr, size: [2]f32) {
			h := (^Harness)(user)
			harness_fit(h, size, harness_canvas(h).scale)
		},
		rescale = proc(user: rawptr, scale: f32) {
			h := (^Harness)(user)
			canvas := harness_canvas(h)
			h.warming = scale != canvas.scale
			harness_fit(h, canvas.size / canvas.scale, scale)
		},
		theme = proc(user: rawptr, dark: bool) {
			h := (^Harness)(user)
			h.app.platform.look.dark = dark
			h.changed = true
			for &host in h.app.hosts do host.dirty = true
		},
		view = proc(user: rawptr) -> uitest.View {
			h := (^Harness)(user)
			host := &h.app.hosts[h.shown]
			return {host.canvas.size, host.canvas.scale, host.canvas.visible ? harness_nodes(host.tree, context.temp_allocator) : nil}
		},
		capture = proc(user: rawptr, allocator := context.allocator) -> (bitmap: uitest.Bitmap) {
			h := (^Harness)(user)
			canvas := harness_canvas(h)
			bitmap.width, bitmap.height = int(canvas.target_size.x), int(canvas.target_size.y)
			if canvas.target != {} do bitmap.pixels = backend.image_read_rgba8(&h.app.gpu, canvas.target, allocator)
			return
		},
		idle = harness_idle,
		usage = proc(user: rawptr) -> uitest.Usage {
			h := (^Harness)(user)
			used, _ := backend.memory_budget(&h.app.gpu)
			return {gpu_bytes = i64(used), gpu_budget_bytes = HARNESS_GPU_BUDGET, validation_errors = h.validation}
		},
		command = harness_command,
	}
}

harness_frame :: proc(user: rawptr, events: []input.Event, dt: time.Duration) -> (frame: uitest.Frame) {
	h := (^Harness)(user)
	if h.loading do sync.sema_wait_with_timeout(&h.posted, HARNESS_POLL)
	if dt > 0 && !h.holding {
		started := time.tick_now()
		for time.tick_since(started) < HARNESS_REPLY_LIMIT {
			harness_tick(h, false, &frame)
			if harness_activity(h) != .Loading do break
			sync.sema_wait_with_timeout(&h.posted, HARNESS_POLL)
		}
	}
	h.now += time.duration_seconds(dt)
	host := &h.app.hosts[h.shown]
	append(&host.canvas.events, ..events)
	for event in events do if focus, is_focus := event.(input.Focus_Event); is_focus do host.canvas.active = focus.focused
	harness_tick(h, h.holding || h.changed || len(events) > 0, &frame)
	h.changed = false
	frame.activity = harness_activity(h)
	h.loading = frame.activity == .Loading
	h.warming ||= model.is_starting(&h.app.model)
	frame.drawn &&= !h.warming
	if frame.activity == .Settled do h.warming = false
	return
}

@(private = "file")
harness_activate :: proc(host: ^Host, active: bool) {
	host.canvas.active = active
	append(&host.canvas.events, input.Focus_Event{focused = active})
}

@(private = "file")
harness_order :: proc(h: ^Harness) {
	behind := h.app.hosts[.Quick_Pick].canvas.visible
	if h.away || behind == h.main_behind do return
	h.main_behind = behind
	harness_activate(&h.app.hosts[.Main], !behind)
}

harness_tick :: proc(h: ^Harness, held: bool, frame: ^uitest.Frame) -> Step {
	context.temp_allocator = virtual.arena_allocator(&h.frame_arena)
	app := h.app
	app.mailbox.held = held
	builds := app.stats.builds
	harness_order(h)
	started := uitest.thread_cpu()
	step := tick(app, h.now)
	frame.cpu = max(frame.cpu, uitest.thread_cpu() - started)
	frame.drawn |= app.stats.builds > builds
	for &host in app.hosts {
		clear(&host.canvas.events)
		h.duplicate_ids = max(h.duplicate_ids, host.duplicate_ids)
	}
	return step
}

harness_activity :: proc(h: ^Harness) -> uitest.Activity {
	app := h.app
	drawable := false
	for &host in app.hosts do drawable |= host_drawable(&host)
	if drawable && draw.uploads_queued(&app.renderer) || !h.holding && harness_busy(h) do return .Loading
	for &host in app.hosts do if host_drawable(&host) && (host.animating || host.rebuild || host.dirty) do return .Animating
	if .Reload_Debounce in app.timers.armed do return .Animating
	return .Settled
}

harness_busy :: proc(h: ^Harness) -> bool {
	app := h.app
	if h.stopping {
		if _, ready := app.model.library.connection.(model.Ready); ready do return true
		h.stopping = false
	}
	if model.is_starting(&app.model) do return true
	if net.client_pending(&app.net) > 0 && !h.skipping || net.events_connecting(&app.net.events) do return true
	if app.net.writes != h.writes {
		h.writes = app.net.writes
		if !h.skipping do harness_expect_change(h, h.feed)
	}
	if feed := net.events_opened(&app.net.events); feed != h.feed {
		h.feed = feed
		h.quiet = harness_head(h) or_else 0
	}
	if h.feed == h.change_feed && net.events_seen(&app.net.events) < h.change do return true
	if add_busy(app) || app.model.captions.progress != nil || text_reader_busy(&app.text_reader) do return true
	return media.store_busy(&app.media) || shell.persist_report_due(app.persist) || mailbox_waiting(&app.mailbox)
}

harness_expect_change :: proc(h: ^Harness, feed: int) {
	head, ok := harness_head(h)
	if !ok || head == h.quiet do return
	h.change = head
	h.change_feed = feed
}

@(private = "file")
harness_head :: proc(h: ^Harness) -> (head: u64, ok: bool) {
	endpoint, _, ready := net_endpoint(h.app.model.library.connection, .Library)
	if !ready do return
	return net.library_head(&h.app.net, endpoint)
}

harness_idle :: proc(user: rawptr, window: time.Duration) -> (frames: int) {
	h := (^Harness)(user)
	app := h.app
	h.away = true
	for &host in app.hosts do harness_activate(&host, false)
	harness_frame(h, {input.Mouse_Leave{}, input.Focus_Event{focused = false}}, 0)
	for _ in 0 ..< HARNESS_REST_STEPS {
		if harness_frame(h, nil, HARNESS_STEP).activity == .Settled && harness_at_rest(app) do break
	}

	before := app.stats.builds
	started := uitest.thread_cpu()
	offset := h.now - platform.now()
	until := h.now + time.duration_seconds(window)
	unused: uitest.Frame
	for {
		step := harness_tick(h, false, &unused)
		if h.now >= until do break
		wait := min(step.wait_ms, wait_until(until, h.now))
		sync.sema_wait_with_timeout(&h.posted, time.Duration(wait) * time.Millisecond)
		h.now = platform.now() + offset
	}
	idle_cpu += uitest.thread_cpu() - started
	return int(app.stats.builds - before)
}

@(private = "file")
harness_at_rest :: proc(app: ^App) -> bool {
	if app.timers.armed != {} do return false
	for &host in app.hosts do if host_drawable(&host) && host.wake_at != 0 do return false
	return true
}

@(private = "file")
harness_canvas :: proc(h: ^Harness) -> ^Canvas {
	return &h.app.hosts[h.shown].canvas
}

@(private = "file")
harness_fit :: proc(h: ^Harness, size: [2]f32, scale: f32) {
	h.changed = true
	canvas_fit(&h.app.hosts[h.shown], {f32(i32(size.x * scale + 0.5)), f32(i32(size.y * scale + 0.5))}, scale)
}

@(private = "file")
harness_sandboxed :: proc(options: Options) -> bool {
	if options.out == "" do return false
	if os.get_env("KURA_URL", context.temp_allocator) != "" do return true
	for name in SANDBOX_VARIABLES do if os.get_env(name, context.temp_allocator) == "" do return false
	return true
}

@(private = "file")
harness_log :: proc(data: rawptr, level: log.Level, message: string, options: log.Options, location := #caller_location) {
	h := (^Harness)(data)
	if strings.has_prefix(message, "vulkan[") {
		kinds := message[:max(strings.index_byte(message, ']'), 0)]
		if strings.contains(kinds, "VALIDATION") do h.validation += 1
	}
	write_log(h.app, level, message, options, location)
}

harness_nodes :: proc(tree: ^ui.Semantic_Tree, allocator := context.allocator) -> []uitest.Node {
	if tree == nil do return nil
	nodes := make([]uitest.Node, len(tree.nodes), allocator)
	uses := make(map[string]int, context.temp_allocator)
	for n, i in tree.nodes {
		slug := harness_slug(n.name, allocator)
		uses[slug] += 1
		flags: uitest.Node_Flags
		if .Disabled in n.marks do flags += {.Disabled}
		if .Focused in n.marks do flags += {.Focused}
		if .Checked in n.marks do flags += {.Checked}
		if .Selected in n.marks do flags += {.Selected}
		if .Expanded in n.marks do flags += {.Expanded}
		nodes[i] = {
			id    = slug != "" && uses[slug] > 1 ? fmt.aprintf("%s-%d", slug, uses[slug], allocator = allocator) : slug,
			role  = strings.to_lower(fmt.tprint(n.role), allocator),
			name  = strings.clone(n.name, allocator),
			text  = strings.clone(n.value, allocator),
			rect  = {n.visible.x, n.visible.y, n.visible.w, n.visible.h},
			depth = n.depth,
			flags = flags,
		}
	}
	return nodes
}

@(private = "file")
harness_slug :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	gap := false
	for r in name {
		letter := r
		if r >= 'A' && r <= 'Z' do letter += 'a' - 'A'
		if !(letter >= 'a' && letter <= 'z' || letter >= '0' && letter <= '9' || letter >= 0x80) {
			gap = strings.builder_len(b) > 0
			continue
		}
		if gap do strings.write_byte(&b, '-')
		gap = false
		strings.write_rune(&b, letter)
	}
	return strings.to_string(b)
}
