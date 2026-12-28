package uitest

import "core:fmt"
import "core:time"
import "core:unicode/utf8"

import "veil:input"

FRAME_STEP :: 16 * time.Millisecond
ANIMATION_LIMIT :: 10 * time.Second
LOADING_LIMIT :: 30 * time.Second
LOADING_POLL :: time.Millisecond
DRAG_MOVES :: 4

Activity :: enum u8 {
	Settled,
	Animating,
	Loading,
}

Frame :: struct {
	activity: Activity,
	drawn:    bool,
	cpu:      time.Duration,
}

View :: struct {
	size:  [2]f32,
	scale: f32,
	nodes: []Node,
}

Usage :: struct {
	gpu_bytes:         i64,
	gpu_budget_bytes:  i64,
	validation_errors: int,
}

Host :: struct {
	user:     rawptr,
	commands: []Command_Spec,
	frame:    proc(user: rawptr, events: []input.Event, dt: time.Duration) -> Frame,
	resize:   proc(user: rawptr, size: [2]f32),
	rescale:  proc(user: rawptr, scale: f32),
	theme:    proc(user: rawptr, dark: bool),
	view:     proc(user: rawptr) -> View,
	capture:  proc(user: rawptr, allocator := context.allocator) -> Bitmap,
	idle:     proc(user: rawptr, window: time.Duration) -> (frames: int),
	usage:    proc(user: rawptr) -> Usage,
	command:  proc(user: rawptr, name: string, args: []string) -> (problem: Problem),
}

Player :: struct {
	host:            Host,
	animation_limit: time.Duration,
	loading_limit:   time.Duration,
	clock:           time.Duration,
	pointer:         [2]f32,
	held:            bool,
	composing:       bool,
	settled_once:    bool,
	warm_frames:     int,
	frame_times:     [dynamic]time.Duration,
}

player_init :: proc(p: ^Player, host: Host, allocator := context.allocator) {
	p^ = {
		host            = host,
		animation_limit = ANIMATION_LIMIT,
		loading_limit   = LOADING_LIMIT,
		frame_times     = make([dynamic]time.Duration, allocator),
	}
}

player_destroy :: proc(p: ^Player) {
	delete(p.frame_times)
	p^ = {}
}

player_send :: proc(p: ^Player, events: []input.Event, dt: time.Duration = 0) -> Frame {
	frame := p.host.frame(p.host.user, events, dt)
	p.clock += dt
	if frame.drawn do append(&p.frame_times, frame.cpu)
	return frame
}

player_settle :: proc(p: ^Player) -> (problem: Problem) {
	animated: time.Duration
	step: time.Duration
	loading_since: Maybe(time.Tick)
	for {
		frame := player_send(p, nil, step)
		switch frame.activity {
		case .Settled:
			if !p.settled_once {
				p.settled_once = true
				p.warm_frames = len(p.frame_times)
			}
			return nil
		case .Animating:
			if animated >= p.animation_limit {
				return fmt.tprintf("expected the UI to settle, but it still animates after %v of script time", animated)
			}
			step = FRAME_STEP
			animated += step
			loading_since = nil
		case .Loading:
			step = 0
			since, was_loading := loading_since.?
			if !was_loading {
				since = time.tick_now()
				loading_since = since
			}
			if time.tick_since(since) >= p.loading_limit {
				return fmt.tprintf("expected the UI to settle, but it still loads after %v", p.loading_limit)
			}
			time.sleep(LOADING_POLL)
		}
	}
}

player_advance :: proc(p: ^Player, duration: time.Duration) {
	left := duration
	for left > 0 {
		step := min(left, FRAME_STEP)
		player_send(p, nil, step)
		left -= step
	}
}

player_execute :: proc(p: ^Player, action: Action) -> (problem: Problem) {
	host := p.host
	switch a in action {
	case Size_Step:
		host.resize(host.user, {a.width, a.height})
		player_send(p, nil)
	case Scale_Step:
		host.rescale(host.user, a.scale)
		player_send(p, nil)
	case Theme_Step:
		host.theme(host.user, a.dark)
		player_send(p, nil)
	case Wait_Step:
		return player_settle(p)
	case Tick_Step:
		player_advance(p, a.duration)
	case Click_Step:
		pos := target_point(p, a.target) or_return
		move_to(p, pos)
		for n in 1 ..= a.count {
			mouse(p, a.button, true, n)
			mouse(p, a.button, false, n)
		}
	case Hover_Step:
		pos := target_point(p, a.target) or_return
		move_to(p, pos)
	case Leave_Step:
		player_send(p, {input.Mouse_Leave{}})
	case Press_Step:
		if p.held do return "expected release before another press"
		pos := target_point(p, a.target) or_return
		move_to(p, pos)
		mouse(p, .Left, true, 1)
		p.held = true
	case Release_Step:
		if !p.held do return "expected press before release"
		mouse(p, .Left, false, 1)
		p.held = false
	case Drag_Step:
		from := target_point(p, a.from) or_return
		to: [2]f32
		switch goal in a.goal {
		case Selector:
			to = target_point(p, goal) or_return
		case [2]f32:
			to = from + goal * host.view(host.user).scale
		}
		move_to(p, from)
		mouse(p, .Left, true, 1)
		for i in 1 ..= DRAG_MOVES do move_to(p, from + (to - from) * f32(i) / DRAG_MOVES)
		mouse(p, .Left, false, 1)
	case Wheel_Step:
		pos := target_point(p, a.target) or_return
		move_to(p, pos)
		player_send(p, {input.Wheel_Event{pos = pos, delta = a.delta}})
	case Type_Step:
		type_text(p, a.text)
	case Key_Step:
		text := ""
		bytes: [4]u8
		if r, prints := rune_of_combo(a.combo); prints {
			encoded, n := utf8.encode_rune(r)
			bytes = encoded
			text = string(bytes[:n])
		}
		press_key(p, a.combo, text)
	case Compose_Step:
		if p.composing {
			player_send(p, {input.Ime_Event{phase = .Update, text = a.text, cursor = a.cursor}})
		} else {
			player_send(
				p,
				{input.Ime_Event{phase = .Begin}, input.Ime_Event{phase = .Update, text = a.text, cursor = a.cursor}},
			)
		}
		p.composing = true
	case Commit_Step:
		if !p.composing do return "expected compose before commit"
		player_send(p, {input.Text_Event{text = a.text}, input.Ime_Event{phase = .End}})
		p.composing = false
	case Cancel_Step:
		if !p.composing do return "expected compose before cancel"
		player_send(p, {input.Ime_Event{phase = .Update}, input.Ime_Event{phase = .End}})
		p.composing = false
	case Focus_Step:
		player_send(p, {input.Focus_Event{focused = a.focused}})
	case Expect_Step:
		return expect_nodes(p, a)
	case Host_Step:
		if host.command == nil do return fmt.tprintf("expected a host that runs %s", a.name)
		host.command(host.user, a.name, a.args) or_return
		player_send(p, nil)
	case Shot_Step, Tree_Step:
		return "expected shot and tree only in a run with an output folder"
	}
	return nil
}

@(private = "file")
expect_nodes :: proc(p: ^Player, e: Expect_Step) -> (problem: Problem) {
	nodes := p.host.view(p.host.user).nodes
	found := find_nodes(nodes, e.target, context.temp_allocator)
	wanted := selector_text(e.target, context.temp_allocator)
	if count, has := e.count.?; has {
		if len(found) == count do return nil
		if len(found) > 0 {
			return fmt.tprintf("expected %d of %s, got %d: %s", count, wanted, len(found), describe_nodes(found))
		}
		return fmt.tprintf("expected %d of %s, got %s", count, wanted, describe_nearest(nodes, e.target))
	}
	if len(found) > 0 do return nil
	return fmt.tprintf("expected %s, got %s", wanted, describe_nearest(nodes, e.target))
}

@(private = "file")
target_point :: proc(p: ^Player, target: Selector) -> (pos: [2]f32, problem: Problem) {
	view := p.host.view(p.host.user)
	found := find_nodes(view.nodes, target, context.temp_allocator)
	wanted := selector_text(target, context.temp_allocator)
	if len(found) == 0 {
		return {}, fmt.tprintf("expected one node %s, got %s", wanted, describe_nearest(view.nodes, target))
	}
	if len(found) > 1 {
		return {}, fmt.tprintf(
			"expected one node %s, got %d (add nth:N): %s",
			wanted,
			len(found),
			describe_nodes(found),
		)
	}
	r := found[0].rect
	if r.w <= 0 || r.h <= 0 {
		return {}, fmt.tprintf("expected %s to be visible, but its size is %vx%v", wanted, r.w, r.h)
	}
	pos = {r.x + r.w / 2, r.y + r.h / 2}
	if pos.x < 0 || pos.y < 0 || pos.x >= view.size.x || pos.y >= view.size.y {
		return {}, fmt.tprintf(
			"expected %s inside the %vx%v window, but its center is at %v,%v",
			wanted,
			view.size.x,
			view.size.y,
			pos.x,
			pos.y,
		)
	}
	return pos, nil
}

@(private = "file")
move_to :: proc(p: ^Player, pos: [2]f32) {
	p.pointer = pos
	player_send(p, {input.Mouse_Move{pos = pos}})
}

@(private = "file")
mouse :: proc(p: ^Player, button: input.Mouse_Button, down: bool, clicks: u8) {
	player_send(p, {input.Mouse_Event{pos = p.pointer, button = button, down = down, clicks = clicks}})
}

@(private = "file")
type_text :: proc(p: ^Player, text: string) {
	rest := text
	for len(rest) > 0 {
		r, n := utf8.decode_rune(rest)
		piece := rest[:n]
		rest = rest[n:]
		combo, has_key := combo_of_rune(r)
		if !has_key {
			player_send(p, {input.Text_Event{text = piece}})
			continue
		}
		press_key(p, combo, piece if r >= ' ' else "")
	}
}

@(private = "file")
press_key :: proc(p: ^Player, combo: input.Key_Combo, text: string) {
	events := make([dynamic]input.Event, context.temp_allocator)
	held: input.Mods
	for m in MOD_KEYS {
		if m.mod not_in combo.mods do continue
		held += {m.mod}
		append(&events, input.Key_Event{key = m.key, mods = held, down = true})
	}
	append(&events, input.Key_Event{key = combo.key, mods = held + own_mod(combo.key), down = true})
	if text != "" do append(&events, input.Text_Event{text = text})
	player_send(p, events[:])

	clear(&events)
	append(&events, input.Key_Event{key = combo.key, mods = held})
	#reverse for m in MOD_KEYS {
		if m.mod not_in combo.mods do continue
		held -= {m.mod}
		append(&events, input.Key_Event{key = m.key, mods = held})
	}
	player_send(p, events[:])
}

@(private = "file")
own_mod :: proc(key: input.Key) -> input.Mods {
	for m in MOD_KEYS do if m.key == key do return {m.mod}
	return {.Win} if key == .Right_Win else {}
}
