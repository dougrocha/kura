package server_tests

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import win "core:sys/windows"
import "core:testing"
import "core:time"
import server ".."
import "../../model"

ACT_ENV :: "KURA_SUPERVISOR_TEST_ACT"

READY_LINE :: `kura-server ready {"url":"http://127.0.0.1:51234","sync":{"control":"tcp://abc123@127.0.0.1:50000"}}`

HURRIED_MS :: 150

PATIENT_MS :: 10_000

Outcome :: enum u8 {
	Silent,
	Ready,
	Ready_Then_Exited,
	Failed,
}

Act :: struct {
	name:    string,
	act:     string,
	outcome: Outcome,
	message: string,
}

ACTS := [?]Act {
	{"a ready line one byte at a time", "bytes:R\n|wait", .Ready, ""},
	{"a ready line with a carriage return", "write:R\r\n|wait", .Ready, ""},
	{"a ready line said three times", "write:R\nR\nR\n|wait", .Ready, ""},
	{"a second ready line for another address", "write:R\n|write:kura-server ready {\"url\":\"http://127.0.0.1:9\"}\n|wait", .Ready, ""},
	{"noise around the ready line", "write:\n\n~^~junk\nR\n~~|wait", .Ready, ""},
	{"output that closes after ready, then an exit", "write:R\n|close|sleep:30|exit:4", .Ready_Then_Exited, "Kura's server stopped with exit status 4."},
	{"a ready line and an exit at once", "write:R\n|exit:9", .Ready_Then_Exited, "Kura's server stopped with exit status 9."},
	{"a ready line that never ends", "write:kura-server ready {\"url\":\"http|hang", .Failed, server.NEVER_READY},
	{"no word at all", "hang", .Failed, server.NEVER_READY},
	{"output that closes before ready", "write:almost there\n|close|hang", .Failed, "almost there"},
	{"a ready line the app can't read", "write:kura-server ready {\"url\":7}\n|hang", .Failed, server.UNREADABLE_READY},
	{"an enormous ready line", "write:kura-server ready {\"url\":\"http://|fill:300000|write:\"}\n|hang", .Failed, server.UNREADABLE_READY},
	{"an exit before ready", "write:one\ntwo~\n|exit:1", .Failed, "one\ntwo?"},
	{"an exit in the middle of the ready line", "write:kura-server ready {\"url\":|exit:1", .Failed, server.EXITED_AT_STARTUP},
	{"an enormous last line", "fill:300000|write:\n|exit:1", .Failed, ""},
}

@(init)
act_as_child :: proc "contextless" () {
	context = runtime.default_context()
	act, asked := os.lookup_env(ACT_ENV, context.temp_allocator)
	if !asked do return
	for step in strings.split(act, "|", context.temp_allocator) {
		verb, _, rest := strings.partition(step, ":")
		number := strconv.parse_int(rest) or_else 0
		text, _ := strings.replace_all(rest, "R", READY_LINE, context.temp_allocator)
		text, _ = strings.replace_all(text, "~", "\xff", context.temp_allocator)
		text, _ = strings.replace_all(text, "^", "\x00", context.temp_allocator)
		switch verb {
		case "write":
			os.write_string(os.stdout, text)
		case "bytes":
			for i in 0 ..< len(text) do os.write_string(os.stdout, text[i:i + 1])
		case "fill":
			os.write_string(os.stdout, strings.repeat("x", number, context.temp_allocator))
		case "sleep":
			time.sleep(time.Duration(number) * time.Millisecond)
		case "close":
			win.CloseHandle(win.GetStdHandle(win.STD_OUTPUT_HANDLE))
			win.CloseHandle(win.GetStdHandle(win.STD_ERROR_HANDLE))
		case "deaf":
			win.CloseHandle(win.GetStdHandle(win.STD_INPUT_HANDLE))
		case "exit":
			os.exit(number)
		case "wait":
			buffer: [16]u8
			for {
				if n, err := os.read(os.stdin, buffer[:]); err != nil || n == 0 do os.exit(0)
			}
		case "hang":
			time.sleep(time.Minute)
		}
	}
	os.exit(0)
}

act_start :: proc(s: ^server.Supervisor, inbox: ^Inbox, act: string, ready_ms: u32) {
	exe := own_path()
	env := []string{fmt.tprintf("%s=%s", ACT_ENV, act)}
	server.start(s, {binary = exe, env = env}, collect, inbox, ready_ms)
}

@(private = "file")
act_check :: proc(t: ^testing.T, a: Act) {
	tracked: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracked, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&tracked)
	inbox: Inbox
	{
		context.allocator = mem.tracking_allocator(&tracked)
		defer inbox_destroy(&inbox)
		s: server.Supervisor
		act_start(&s, &inbox, a.act, a.message == server.NEVER_READY ? HURRIED_MS : PATIENT_MS)
		pid := s.child.pid
		if a.outcome == .Ready || a.outcome == .Ready_Then_Exited {
			event, arrived := next_event(&inbox, 10 * time.Second)
			ready, is_ready := event.(model.Server_Ready)
			testing.expectf(t, arrived && is_ready && ready.url == "http://127.0.0.1:51234", "%s: %v", a.name, event)
			server.release(event)
		}
		if a.outcome == .Ready_Then_Exited || a.outcome == .Failed {
			event, arrived := next_event(&inbox, 10 * time.Second)
			message: string
			#partial switch e in event {
			case model.Server_Exited:
				testing.expectf(t, a.outcome == .Ready_Then_Exited, "%s: %v", a.name, event)
				message = e.message
				testing.expectf(t, message == fmt.tprintf("Kura's server stopped with exit status %d.", e.status), "%s: status %d", a.name, e.status)
			case model.Server_Failed:
				testing.expectf(t, a.outcome == .Failed, "%s: %v", a.name, event)
				message = e.message
			}
			testing.expectf(t, arrived && message != "" && (a.message == "" || message == a.message), "%s: got %q, wanted %q", a.name, message, a.message)
			testing.expectf(t, len(message) <= server.TAIL_LINES * (server.TAIL_LINE + 1), "%s: a message of %d bytes", a.name, len(message))
			testing.expectf(t, server.release(event), "%s: %v isn't a message the app can take as it is", a.name, event)
		}
		server.stop(&s)
		server.stop(&s)
		testing.expectf(t, len(inbox.events) == 0, "%s: %v came as well", a.name, inbox.events)
		testing.expectf(t, process_gone(pid, 0), "%s: the child is still running", a.name)
	}
	for _, entry in tracked.allocation_map do testing.expectf(t, false, "%s: leaked %d bytes from %v", a.name, entry.size, entry.location)
}

@(test)
a_child_that_misbehaves_ends_in_one_answer :: proc(t: ^testing.T) {
	for a in ACTS do act_check(t, a)
}

@(test)
a_start_during_a_start_leaves_one_server :: proc(t: ^testing.T) {
	inbox: Inbox
	defer inbox_destroy(&inbox)
	s: server.Supervisor
	act_start(&s, &inbox, "write:R\n|wait", PATIENT_MS)
	first, arrived := next_event(&inbox, 10 * time.Second)
	_, was_ready := first.(model.Server_Ready)
	testing.expectf(t, arrived && was_ready, "%v", first)
	server.release(first)
	replaced := s.child.pid
	pids: [6]u32
	for &pid, i in pids {
		act_start(&s, &inbox, i % 2 == 0 ? "sleep:20|write:R\n|wait" : "write:R\n|wait", PATIENT_MS)
		pid = s.child.pid
	}
	testing.expect(t, process_gone(replaced, 0), "the child that was ready is still running")
	for pid in pids[:5] do testing.expect(t, process_gone(pid, 0), "an earlier child is still running")
	answers := 0
	for {
		event := next_event(&inbox, answers == 0 ? 10 * time.Second : 100 * time.Millisecond) or_break
		_, is_ready := event.(model.Server_Ready)
		testing.expectf(t, is_ready, "%v", event)
		answers += 1
		server.release(event)
	}
	testing.expect(t, answers >= 1 && server.running(&s))
	server.stop(&s)
	testing.expect(t, process_gone(pids[5], 0))
	for event in inbox.events {
		_, exited := event.(model.Server_Exited)
		testing.expectf(t, !exited, "replacing or stopping a server posted %v", event)
	}
}

@(private = "file")
random_act :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	line := READY_LINE
	for _ in 0 ..< 1 + rand.int_max(6) {
		switch rand.int_max(10) {
		case 0, 1:
			strings.write_string(&b, "write:R\n|")
		case 2:
			fmt.sbprintf(&b, "write:%s|", line[:rand.int_max(len(line))])
		case 3:
			strings.write_string(&b, "bytes:~\nR\r\n|")
		case 4:
			fmt.sbprintf(&b, "fill:%d|", rand.int_max(200_000))
		case 5:
			strings.write_string(&b, "write:\n|")
		case 6:
			fmt.sbprintf(&b, "sleep:%d|", rand.int_max(40))
		case 7:
			strings.write_string(&b, "close|")
		case 8:
			fmt.sbprintf(&b, "exit:%d|", rand.int_max(200))
		case 9:
			strings.write_string(&b, "deaf|")
		}
	}
	strings.write_string(&b, rand.int_max(2) == 0 ? "wait" : "hang")
	return strings.to_string(b)
}

@(test)
random_children_for_as_long_as_asked :: proc(t: ^testing.T) {
	seconds := strconv.parse_int(os.get_env("KURA_STORM_SECONDS", context.temp_allocator)) or_else 1
	started := time.tick_now()
	runs := 0
	for ; time.tick_since(started) < time.Duration(seconds) * time.Second; runs += 1 {
		act := random_act()
		inbox: Inbox
		s: server.Supervisor
		act_start(&s, &inbox, act, u32(50 + rand.int_max(400)))
		pid := s.child.pid
		time.sleep(time.Duration(rand.int_max(500)) * time.Millisecond)
		stopping := time.tick_now()
		server.stop(&s)
		testing.expectf(t, time.tick_since(stopping) < 3 * time.Second, "%q: stopping took %v", act, time.tick_since(stopping))
		testing.expectf(t, process_gone(pid, 0), "%q: the child is still running", act)
		kinds: string
		for event in inbox.events {
			#partial switch _ in event {
			case model.Server_Ready:
				kinds = fmt.tprintf("%sR", kinds)
			case model.Server_Exited:
				kinds = fmt.tprintf("%sX", kinds)
			case model.Server_Failed:
				kinds = fmt.tprintf("%sF", kinds)
			}
		}
		testing.expectf(t, kinds == "" || kinds == "R" || kinds == "RX" || kinds == "F", "%q posted %s", act, kinds)
		inbox_destroy(&inbox)
		free_all(context.temp_allocator)
	}
	if runs > 0 do fmt.eprintln(runs, "children")
}
