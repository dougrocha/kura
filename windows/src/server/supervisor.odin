package server

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "../model"
import "../sys"

Post :: #type proc(user: rawptr, msg: model.Msg)

MISSING_SERVER :: "Can't find Kura's server. Reinstall Kura."

EXITED_AT_STARTUP :: "The kura server exited at startup."

EXTERNAL_SERVER :: "Kura is connected to a server it didn't start."

STOP_GRACE_MS :: 2000

DRAIN_MS :: 100

TAIL_LINES :: 5

MAX_LINE :: 64 * 1024

TAIL_LINE :: 400

READY_LIMIT_MS :: 120_000

UNREADABLE_READY :: "Kura's server gave an address the app can't read."

NEVER_READY :: "Kura's server didn't start in time."

Supervisor :: struct {
	child:      sys.job_Process,
	pipes:      Child_Pipes,
	read_event: win.HANDLE,
	stop_event: win.HANDLE,
	watcher:    ^thread.Thread,
	post:       Post,
	user:       rawptr,
	allocator:  runtime.Allocator,
	stopping:   bool,
	ready_ms:   u32,
}

start :: proc(s: ^Supervisor, o: Options, post: Post, user: rawptr = nil, ready_ms: u32 = READY_LIMIT_MS) -> bool {
	stop(s)
	s.ready_ms = ready_ms
	s.post = post
	s.user = user
	s.allocator = context.allocator
	sync.atomic_store(&s.stopping, false)

	if o.external != "" {
		arena := new_arena(s.allocator)
		allocator := virtual.arena_allocator(arena)
		why := strings.clone(EXTERNAL_SERVER, allocator)
		deliver(s, model.Server_Ready{arena = arena, url = strings.clone(o.external, allocator), sync = model.Sync_Off{why = why}})
		return true
	}
	if o.binary == "" do return fail(s, MISSING_SERVER)

	pipes, piped := open_pipes()
	if !piped do return fail(s, fmt.tprintf("Couldn't start Kura's server (error %d).", win.GetLastError()))
	spawn := sys.job_Spawn {
		application  = o.binary,
		command_line = command_line(o.binary, serve_arguments(o, context.temp_allocator), context.temp_allocator),
		environment  = environment_block(o.env, context.temp_allocator),
		stdin        = pipes.stdin_child,
		stdout       = pipes.output_child,
		stderr       = pipes.output_child,
	}
	child, error := sys.job_spawn(spawn)
	close_child_ends(&pipes)
	if error != 0 {
		close_pipes(&pipes)
		switch error {
		case win.ERROR_FILE_NOT_FOUND, win.ERROR_PATH_NOT_FOUND:
			return fail(s, MISSING_SERVER)
		}
		return fail(s, fmt.tprintf("Couldn't start Kura's server (error %d).", error))
	}

	s.child = child
	s.pipes = pipes
	s.read_event = win.CreateEventW(nil, true, false, nil)
	s.stop_event = win.CreateEventW(nil, true, false, nil)
	s.watcher = thread.create_and_start_with_poly_data(s, watch)
	return true
}

stop :: proc(s: ^Supervisor) {
	sync.atomic_store(&s.stopping, true)
	close_handle(&s.pipes.stdin)
	if s.child.process != nil && win.WaitForSingleObject(s.child.process, STOP_GRACE_MS) != win.WAIT_OBJECT_0 {
		win.TerminateProcess(s.child.process, 1)
		win.WaitForSingleObject(s.child.process, STOP_GRACE_MS)
	}
	if s.stop_event != nil do win.SetEvent(s.stop_event)
	if s.watcher != nil {
		thread.join(s.watcher)
		thread.destroy(s.watcher)
		s.watcher = nil
	}
	sys.job_release(&s.child)
	close_pipes(&s.pipes)
	close_handle(&s.read_event)
	close_handle(&s.stop_event)
}

running :: proc(s: ^Supervisor) -> bool {
	return s.child.process != nil && win.WaitForSingleObject(s.child.process, 0) == win.WAIT_TIMEOUT
}

release :: proc(msg: model.Msg, allocator := context.allocator) -> (mine: bool) {
	#partial switch m in msg {
	case model.Server_Ready:
		free_arena(m.arena, allocator)
	case model.Server_Exited:
		free_arena(m.arena, allocator)
	case model.Server_Failed:
		free_arena(m.arena, allocator)
	case:
		return false
	}
	return true
}

new_arena :: proc(allocator := context.allocator) -> ^virtual.Arena {
	arena := new(virtual.Arena, allocator)
	arena.minimum_block_size = 16 * 1024
	return arena
}

free_arena :: proc(arena: ^virtual.Arena, allocator := context.allocator) {
	if arena == nil do return
	virtual.arena_destroy(arena)
	free(arena, allocator)
}

@(private = "file")
deliver :: proc(s: ^Supervisor, msg: model.Msg) {
	if sync.atomic_load(&s.stopping) do release(msg, s.allocator)
	else do s.post(s.user, msg)
}

@(private = "file")
fail :: proc(s: ^Supervisor, message: string) -> bool {
	arena := new_arena(s.allocator)
	deliver(s, model.Server_Failed{arena = arena, message = strings.clone(message, virtual.arena_allocator(arena))})
	return false
}

@(private = "file")
Phase :: enum u8 {
	Starting,
	Ready,
	Unreadable,
}

@(private = "file")
Watch :: struct {
	line:    [dynamic]u8,
	tail:    [TAIL_LINES]string,
	count:   int,
	phase:   Phase,
	started: time.Tick,
}

@(private = "file")
Read_State :: enum u8 {
	More,
	Exited,
	Closed,
	Quiet,
	Stopped,
}

@(private = "file")
watch :: proc(s: ^Supervisor) {
	w := Watch{started = time.tick_now()}
	defer forget(&w)
	buffer: [4096]u8
	exited := false
	for {
		n, state := read_some(s, buffer[:], exited, exited ? DRAIN_MS : patience(s, &w))
		feed(s, &w, buffer[:n])
		free_all(context.temp_allocator)
		if w.phase == .Unreadable {
			give_up(s, UNREADABLE_READY)
			return
		}
		switch state {
		case .More:
		case .Exited:
			exited = true
		case .Quiet:
			if exited do finish(s, &w)
			else do give_up(s, NEVER_READY)
			return
		case .Closed:
			if w.phase == .Starting do give_up(s, tail_message(&w, context.temp_allocator))
			else if wait_for_exit(s) do finish(s, &w)
			return
		case .Stopped:
			return
		}
	}
}

@(private = "file")
patience :: proc(s: ^Supervisor, w: ^Watch) -> u32 {
	if w.phase == .Ready do return win.INFINITE
	waited := time.duration_milliseconds(time.tick_since(w.started))
	return u32(max(f64(s.ready_ms) - waited, 0))
}

@(private = "file")
give_up :: proc(s: ^Supervisor, message: string) {
	win.TerminateProcess(s.child.process, 1)
	fail(s, message)
}

@(private = "file")
read_some :: proc(s: ^Supervisor, buffer: []u8, exited: bool, timeout: u32) -> (int, Read_State) {
	output := s.pipes.output
	overlapped := win.OVERLAPPED {
		hEvent = s.read_event,
	}
	n: win.DWORD
	if win.ReadFile(output, raw_data(buffer), u32(len(buffer)), nil, &overlapped) {
		win.GetOverlappedResult(output, &overlapped, &n, false)
		return int(n), .More
	}
	if win.GetLastError() != win.ERROR_IO_PENDING do return 0, .Closed
	waits := [3]win.HANDLE{s.read_event, s.stop_event, s.child.process}
	woke := win.WaitForMultipleObjects(exited ? 2 : 3, &waits[0], false, timeout)
	if woke == win.WAIT_OBJECT_0 {
		if !win.GetOverlappedResult(output, &overlapped, &n, false) do return 0, .Closed
		return int(n), .More
	}
	win.CancelIoEx(output, &overlapped)
	if !win.GetOverlappedResult(output, &overlapped, &n, true) do n = 0
	switch woke {
	case win.WAIT_OBJECT_0 + 1:
		return 0, .Stopped
	case win.WAIT_OBJECT_0 + 2:
		return int(n), .Exited
	}
	return int(n), .Quiet
}

@(private = "file")
wait_for_exit :: proc(s: ^Supervisor) -> bool {
	waits := [2]win.HANDLE{s.child.process, s.stop_event}
	return win.WaitForMultipleObjects(2, &waits[0], false, win.INFINITE) == win.WAIT_OBJECT_0
}

@(private = "file")
feed :: proc(s: ^Supervisor, w: ^Watch, bytes: []u8) {
	for b in bytes {
		if b == '\n' {
			take_line(s, w, strings.trim_right(string(w.line[:]), "\r"))
			clear(&w.line)
		} else if len(w.line) < MAX_LINE {
			append(&w.line, b)
		}
	}
}

@(private = "file")
take_line :: proc(s: ^Supervisor, w: ^Watch, line: string) {
	win.OutputDebugStringW(win.utf8_to_wstring(fmt.tprintf("[kura] %s\n", line), context.temp_allocator))
	if w.phase != .Starting do return
	if strings.has_prefix(line, READY_PREFIX) {
		arena := new_arena(s.allocator)
		ready, ok := parse_ready(line, virtual.arena_allocator(arena))
		if !ok {
			free_arena(arena, s.allocator)
			w.phase = .Unreadable
			return
		}
		w.phase = .Ready
		ready.arena = arena
		deliver(s, ready)
		return
	}
	slot := &w.tail[w.count % TAIL_LINES]
	delete(slot^)
	slot^ = strings.to_valid_utf8(line[:min(len(line), TAIL_LINE)], "?")
	w.count += 1
}

@(private = "file")
finish :: proc(s: ^Supervisor, w: ^Watch) {
	arena := new_arena(s.allocator)
	allocator := virtual.arena_allocator(arena)
	if w.phase != .Ready {
		deliver(s, model.Server_Failed{arena = arena, message = tail_message(w, allocator)})
		return
	}
	code: win.DWORD
	win.GetExitCodeProcess(s.child.process, &code)
	message := fmt.aprintf("Kura's server stopped with exit status %d.", code, allocator = allocator)
	deliver(s, model.Server_Exited{arena = arena, status = int(code), message = message})
}

@(private = "file")
tail_message :: proc(w: ^Watch, allocator := context.allocator) -> string {
	first := max(w.count - TAIL_LINES, 0)
	lines := make([dynamic]string, context.temp_allocator)
	for i in first ..< w.count do append(&lines, w.tail[i % TAIL_LINES])
	joined := strings.join(lines[:], "\n", context.temp_allocator)
	return strings.clone(joined == "" ? EXITED_AT_STARTUP : joined, allocator)
}

@(private = "file")
forget :: proc(w: ^Watch) {
	delete(w.line)
	for line in w.tail do delete(line)
}
