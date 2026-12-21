package model

import "core:fmt"
import "core:mem/virtual"
import "core:strings"

LAUNCHER_COLUMNS :: 5
LAUNCHER_VISIBLE_ROWS :: 3
LAUNCHER_LIMIT :: 60
LAUNCHER_MEMORY :: 30.0

PASTE_BY_HAND :: "Copied. That app runs as administrator, so paste it there yourself."

PASTE_BLOCKED :: "Couldn't paste, but the image is copied. Press Ctrl+V."

LAUNCHER_ACTIONS_KEY :: Key_Combo{'K', {.Ctrl}}
LAUNCHER_SECONDARY_KEY :: Key_Combo{VK_RETURN, {.Ctrl}}

Grid_Move :: enum u8 {
	Left,
	Right,
	Up,
	Down,
}

Launcher_Command :: enum u8 {
	None,
	Up,
	Down,
	Left,
	Right,
	Primary,
	Secondary,
	Toggle_Actions,
	Escape,
	Copy,
	Show_In_Kura,
}

grid_move :: proc(move: Grid_Move, from, count, columns: int) -> int {
	if count <= 0 do return 0
	index := clamp(from, 0, count - 1)
	width := max(columns, 1)
	switch move {
	case .Left:
		return max(index - 1, 0)
	case .Right:
		return min(index + 1, count - 1)
	case .Up:
		return index - width >= 0 ? index - width : index
	case .Down:
		if index + width < count do return index + width
		return index / width < (count - 1) / width ? count - 1 : index
	}
	return index
}

launcher_action_title :: proc(action: Launcher_Action) -> string {
	switch action {
	case .Paste:
		return "Paste"
	case .Copy:
		return "Copy"
	case .Show_In_Kura:
		return "Show in Kura"
	}
	return ""
}

launcher_action_shortcut :: proc(action: Launcher_Action) -> Key_Combo {
	switch action {
	case .Paste:
		return Key_Combo{VK_RETURN, {}}
	case .Copy:
		return Key_Combo{'C', {.Ctrl}}
	case .Show_In_Kura:
		return Key_Combo{'O', {.Ctrl, .Shift}}
	}
	return {}
}

launcher_command_from_key :: proc(c: Key_Combo) -> Launcher_Command {
	switch c.vk {
	case VK_UP:
		return .Up
	case VK_DOWN:
		return .Down
	case VK_LEFT:
		return .Left
	case VK_RIGHT:
		return .Right
	case VK_ESCAPE:
		return .Escape
	case VK_RETURN:
		return .Ctrl in c.modifiers ? .Secondary : .Primary
	}
	if .Ctrl not_in c.modifiers do return .None
	if c == LAUNCHER_ACTIONS_KEY do return .Toggle_Actions
	if c == launcher_action_shortcut(.Copy) do return .Copy
	if c == launcher_action_shortcut(.Show_In_Kura) do return .Show_In_Kura
	return .None
}

launcher_visible_rows :: proc(count: int) -> int {
	return min(LAUNCHER_VISIBLE_ROWS, (count + LAUNCHER_COLUMNS - 1) / LAUNCHER_COLUMNS)
}

launcher_items :: proc(m: ^Model, now: f64, out: ^[dynamic]Image_Key) {
	l := &m.launcher
	added := 0
	if hits, searched := l.hits.?; searched {
		for key in hits {
			if added == LAUNCHER_LIMIT do break
			if key not_in m.library.index do continue
			append(out, key)
			added += 1
		}
		return
	}
	order := make([dynamic]int, 0, len(m.library.images), context.temp_allocator)
	usage_rank(m.library.images, m.usage, usage_wall(m, now), &order)
	for index in order {
		if added == LAUNCHER_LIMIT do break
		append(out, m.library.images[index].key)
		added += 1
	}
}

launcher_count :: proc(m: ^Model, now: f64) -> int {
	items := make([dynamic]Image_Key, context.temp_allocator)
	launcher_items(m, now, &items)
	return len(items)
}

launcher_current :: proc(m: ^Model, now: f64) -> (key: Image_Key, ok: bool) {
	items := make([dynamic]Image_Key, context.temp_allocator)
	launcher_items(m, now, &items)
	if len(items) == 0 do return 0, false
	return items[min(m.launcher.highlighted, len(items) - 1)], true
}

launcher_open :: proc(m: ^Model, now: f64) {
	l := &m.launcher
	if closed_at, closed := l.closed_at.?; !closed || now - closed_at >= LAUNCHER_MEMORY do launcher_reset(m)
	l.actions_open = false
	l.message = ""
	if !l.open do emit(m, Fx_Window{action = .Show_Quick_Pick})
	l.open = true
	m.revision += 1
}

launcher_close :: proc(m: ^Model, now: f64) {
	if !m.launcher.open do return
	emit(m, Fx_Window{action = .Hide_Quick_Pick})
	launcher_closed(m, now)
}

launcher_closed :: proc(m: ^Model, now: f64) {
	l := &m.launcher
	if !l.open do return
	l.open = false
	l.waiting = nil
	l.closed_at = now
	l.actions_open = false
	if copying, running := &m.library.copying.?; running {
		if copying.goal == .Quick_Pick do copying.goal = .Quick_Pick_Left
		else if copying.goal == .Paste do m.library.copying = nil
	}
	m.revision += 1
}

launcher_toggle :: proc(m: ^Model, now: f64) {
	if m.launcher.open {
		launcher_close(m, now)
	} else {
		launcher_open(m, now)
	}
}

launcher_set_query :: proc(m: ^Model, text: string, now: f64) {
	l := &m.launcher
	l.query = strings.clone(text, virtual.arena_allocator(&l.texts))
	l.highlighted = 0
	l.message = ""
	l.chosen = false
	l.waiting = nil
	l.generation += 1
	m.revision += 1
	trimmed := strings.trim_space(l.query)
	if trimmed == "" {
		clear_hits(l)
		l.settled = l.generation
		return
	}
	request(m, .Launcher, Get_Search{query = fx_string(trimmed)}, generation = l.generation)
}

launcher_highlight :: proc(m: ^Model, index: int, now: f64) {
	m.launcher.highlighted = clamp(index, 0, max(launcher_count(m, now) - 1, 0))
	m.launcher.chosen = true
	m.launcher.actions_open = false
	m.revision += 1
}

launcher_handle :: proc(m: ^Model, cmd: Launcher_Command, now: f64) -> bool {
	l := &m.launcher
	if cmd == .None do return false
	l.message = ""
	m.revision += 1
	switch cmd {
	case .None:
	case .Up:
		launcher_move(m, .Up, now)
	case .Down:
		launcher_move(m, .Down, now)
	case .Left:
		launcher_move(m, .Left, now)
	case .Right:
		launcher_move(m, .Right, now)
	case .Primary:
		launcher_run(m, l.actions_open ? l.action_highlighted : .Paste, now)
	case .Secondary:
		launcher_run(m, .Copy, now)
	case .Toggle_Actions:
		_, has_current := launcher_current(m, now)
		l.actions_open = has_current && !l.actions_open
		l.action_highlighted = .Paste
	case .Escape:
		if l.actions_open {
			l.actions_open = false
		} else if l.query != "" {
			launcher_set_query(m, "", now)
		} else {
			launcher_close(m, now)
		}
	case .Copy:
		launcher_current(m, now) or_return
		launcher_run(m, .Copy, now)
	case .Show_In_Kura:
		launcher_current(m, now) or_return
		launcher_run(m, .Show_In_Kura, now)
	}
	return true
}

launcher_highlight_action :: proc(m: ^Model, action: Launcher_Action) {
	if m.launcher.action_highlighted == action do return
	m.launcher.action_highlighted = action
	m.revision += 1
}

@(private = "file")
launcher_move :: proc(m: ^Model, move: Grid_Move, now: f64) {
	l := &m.launcher
	if !l.actions_open {
		l.highlighted = grid_move(move, l.highlighted, launcher_count(m, now), LAUNCHER_COLUMNS)
		l.chosen = true
		return
	}
	step := move == .Up ? -1 : move == .Down ? 1 : 0
	l.action_highlighted = Launcher_Action(clamp(int(l.action_highlighted) + step, 0, len(Launcher_Action) - 1))
}

launcher_run :: proc(m: ^Model, action: Launcher_Action, now: f64) {
	l := &m.launcher
	if launcher_copying(m) do return
	if l.settled != l.generation && !l.chosen {
		l.waiting = action
		return
	}
	key, has_current := launcher_current(m, now)
	if !has_current do return
	image := &m.library.images[m.library.index[key]]
	l.actions_open = false
	switch action {
	case .Paste:
		begin_copy(m, image, .Paste)
	case .Copy:
		begin_copy(m, image, .Quick_Pick)
	case .Show_In_Kura:
		set_search(m, "", now)
		m.library.selection = key
		emit(m, Fx_Window{action = .Show_Main})
		launcher_close(m, now)
	}
}

launcher_on_search_failed :: proc(m: ^Model, failed: Request_Failed, now: f64) {
	l := &m.launcher
	query := strings.trim_space(l.query)
	if failed.tag.generation != l.generation || query == "" do return
	clear_hits(l)
	hits := make([dynamic]Image_Key, virtual.arena_allocator(&l.texts))
	for image in m.library.images do if matches_locally(image, query) do append(&hits, image.key)
	l.hits = hits[:]
	launcher_settle(m, now)
}

@(private = "file")
launcher_settle :: proc(m: ^Model, now: f64) {
	l := &m.launcher
	l.settled = l.generation
	action, waiting := l.waiting.?
	l.waiting = nil
	if waiting do launcher_run(m, action, now)
}

launcher_on_search_done :: proc(m: ^Model, done: Search_Done, now: f64) {
	if done.tag.generation == m.launcher.generation && strings.trim_space(m.launcher.query) != "" {
		adopt_hits(m, done)
		launcher_settle(m, now)
	} else {
		free_msg_arena(done.arena)
	}
}

launcher_destroy :: proc(m: ^Model) {
	l := &m.launcher
	clear_hits(l)
	virtual.arena_destroy(&l.texts)
	l.query = ""
	l.message = ""
}

launcher_copying :: proc(m: ^Model) -> bool {
	copying := m.library.copying.? or_return
	return copying.goal == .Quick_Pick || copying.goal == .Paste
}

launcher_copy_failed :: proc(m: ^Model, copying: Copying) {
	image, known := image_for(m, copying.key)
	message := fmt.tprintf("%s failed: Couldn't copy %s", launcher_action_title(copying.goal == .Paste ? .Paste : .Copy), known ? image.name : "the image")
	if m.launcher.open {
		m.launcher.message = strings.clone(message, virtual.arena_allocator(&m.launcher.texts))
	} else {
		emit(m, Fx_Notify{text = message, kind = .Error})
	}
}

@(private = "file")
adopt_hits :: proc(m: ^Model, done: Search_Done) {
	l := &m.launcher
	clear_hits(l)
	l.hits_arena = done.arena
	hits := make([dynamic]Image_Key, 0, len(done.hits), virtual.arena_allocator(done.arena))
	for hit in done.hits {
		key, known := m.keys.keys[hit.hash]
		if !known do continue
		append(&hits, key)
	}
	l.hits = hits[:]
}

@(private = "file")
clear_hits :: proc(l: ^Launcher) {
	free_msg_arena(l.hits_arena)
	l.hits_arena = nil
	l.hits = nil
}

@(private = "file")
launcher_reset :: proc(m: ^Model) {
	l := &m.launcher
	clear_hits(l)
	virtual.arena_free_all(&l.texts)
	l.query = ""
	l.message = ""
	l.highlighted = 0
	l.action_highlighted = .Paste
	l.chosen = false
	l.waiting = nil
	l.generation += 1
	l.settled = l.generation
}

launcher_on_paste_done :: proc(m: ^Model, done: Paste_Done, now: f64) {
	switch done.outcome {
	case .Pasted:
		usage_record(m, key_hash(m, done.key), now)
	case .Copied_Here:
		copied(m, done.key, now)
	case .Copied_Only:
		usage_record(m, key_hash(m, done.key), now)
		emit(m, Fx_Notify{text = PASTE_BY_HAND, kind = .Done})
	case .Failed:
		emit(m, Fx_Notify{text = PASTE_BLOCKED, kind = .Error})
	}
}
