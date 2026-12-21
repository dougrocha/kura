package app

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import win "core:sys/windows"
import "core:time"
import "../model"
import "../net"
import "veil:uitest"

PEER_POLL :: 50 * time.Millisecond

NO_PEER :: "no second server; verify starts one for devices.kscript only"

@(private = "file")
Answer_Kind :: enum u8 {
	Device,
	Devices,
	Pairing,
	Pair,
	Remove,
	Now,
	Settings,
	Search,
	Add,
	Caption,
}

@(private = "file")
Answer :: struct {
	given: bool,
	error: string,
	body:  []u8,
}

@(private = "file")
answers: [Answer_Kind]Answer

harness_peer :: proc(h: ^Harness, args: []string) -> uitest.Problem {
	library, found := net.parse_base_url(os.get_env("KURA_PEER_URL", context.temp_allocator))
	if !found do return NO_PEER
	control: net.Endpoint
	if control, found = net.parse_control(os.get_env("KURA_PEER_CONTROL", context.temp_allocator)); !found do return NO_PEER
	switch args[0] {
	case "stop":
		return peer_stop()
	case "add":
		if len(args) < 2 do return "expected peer add FILE"
		path := harness_file(h, args[1]) or_return
		reply_drop(harness_ask(h, model.Post_File{path = path, file_name = os.base(path)}, library) or_return)
		return nil
	case "images":
		if len(args) < 2 do return "expected peer images COUNT"
		return harness_wait_images(h, library, args[1])
	case "pair":
		link := h.app.model.devices.pairing.link
		if link == "" do return "expected the app to show a pairing link"
		reply_drop(harness_ask(h, model.Post_Sync_Pair{address = link}, control) or_return)
		return nil
	case "link":
		return peer_link(h, control, closed = len(args) > 1 && args[1] == "closed")
	case "remove":
		reply := harness_ask(h, model.Get_Sync_Devices{}, control) or_return
		defer reply_drop(reply)
		listed := reply.(model.Devices_Loaded).rows
		if len(listed) == 0 do return "expected the second server to list a device to remove"
		for row in listed do reply_drop(harness_ask(h, model.Delete_Sync_Device{fingerprint = row.fingerprint}, control) or_return)
		return nil
	}
	return fmt.tprintf("expected stop, add, images, pair, link or remove, got %q", args[0])
}

harness_images :: proc(h: ^Harness, count: string) -> uitest.Problem {
	endpoint, err, ready := net_endpoint(h.app.model.library.connection, .Library)
	if !ready do return fmt.tprintf("expected a server, but %s (use wait first)", err.message)
	feed := net.events_opened(&h.app.net.events)
	harness_wait_images(h, endpoint, count) or_return
	harness_expect_change(h, feed)
	return nil
}

harness_link :: proc(h: ^Harness, url: string) {
	arena := model.new_msg_arena()
	post(h.app, model.Link_Opened{arena = arena, url = strings.clone(url, virtual.arena_allocator(arena))})
}

harness_answer :: proc(h: ^Harness, args: []string) -> uitest.Problem {
	if len(args) == 1 && args[0] == "off" {
		for &answer in answers do answer_drop(&answer)
		return nil
	}
	if len(args) != 2 do return "expected answer CALL FILE, answer CALL done, answer CALL error:CODE, or answer off"
	kind, known := parse_name(Answer_Kind, args[0])
	if !known do return fmt.tprintf("expected device, devices, pairing, pair, remove, now, settings, search, add or caption, got %q", args[0])
	answer_drop(&answers[kind])
	answers[kind].given = true
	switch {
	case args[1] == "done":
	case strings.has_prefix(args[1], "error:"):
		answers[kind].error = strings.clone(args[1][len("error:"):])
	case:
		path := harness_file(h, args[1]) or_return
		body, err := os.read_entire_file_from_path(path, context.allocator)
		if err != nil do return fmt.tprintf("expected to read %s", path)
		answers[kind].body = body
	}
	return nil
}

@(private = "file")
answer_drop :: proc(answer: ^Answer) {
	delete(answer.error)
	delete(answer.body)
	answer^ = {}
}

@(private = "file")
answer_kind :: proc(args: model.Http_Args) -> (kind: Answer_Kind, ok: bool) {
	#partial switch _ in args {
	case model.Get_Sync_Device:
		return .Device, true
	case model.Get_Sync_Devices:
		return .Devices, true
	case model.Post_Sync_Pairing:
		return .Pairing, true
	case model.Post_Sync_Pair:
		return .Pair, true
	case model.Delete_Sync_Device:
		return .Remove, true
	case model.Post_Sync_Now:
		return .Now, true
	case model.Put_Sync_Settings:
		return .Settings, true
	case model.Get_Search:
		return .Search, true
	case model.Post_File, model.Post_Bytes, model.Post_Import:
		return .Add, true
	case model.Put_Caption, model.Delete_Caption:
		return .Caption, true
	}
	return
}

harness_answers :: proc(app: ^App, fx: model.Fx_Http) -> bool {
	kind := answer_kind(fx.args) or_return
	if !answers[kind].given do return false
	answer := answers[kind]
	arena := model.new_msg_arena()
	failure := model.Request_Failed {
		tag   = fx.tag,
		arena = arena,
		error = {status = 400, code = strings.clone(answer.error, virtual.arena_allocator(arena))},
	}
	if answer.error != "" {
		post(app, failure)
		return true
	}
	request := net.Request {
		tag = fx.tag,
	}
	if virtual.arena_init_growing(&request.arena) != nil do return true
	defer virtual.arena_destroy(&request.arena)
	net.build(&request, fx.args)
	decoded, _, ok := net.decode_success(&request, {status = 200, body = answer.body}, arena)
	if !ok {
		failure.error.code = "bad_response"
		post(app, failure)
		return true
	}
	if _, bare := decoded.(model.Request_Done); bare do model.free_msg_arena(arena)
	post(app, decoded)
	return true
}

@(private = "file")
peer_stop :: proc() -> uitest.Problem {
	pid, _ := strconv.parse_uint(os.get_env("KURA_PEER_PID", context.temp_allocator), 10)
	process := win.OpenProcess(win.PROCESS_TERMINATE | win.SYNCHRONIZE, false, win.DWORD(pid))
	if process == nil do return NO_PEER
	defer win.CloseHandle(process)
	win.TerminateProcess(process, 1)
	if win.WaitForSingleObject(process, 5000) != win.WAIT_OBJECT_0 do return "the second server didn't stop"
	return nil
}

@(private = "file")
peer_link :: proc(h: ^Harness, control: net.Endpoint, closed: bool) -> uitest.Problem {
	if h.outside_ready do net.stop(&h.outside, model.Post_Sync_Pairing, 0)
	started := harness_ask(h, model.Post_Sync_Pairing{}, control) or_return
	defer reply_drop(started)
	if closed do net.stop(&h.outside, model.Post_Sync_Pairing, 0)
	harness_link(h, started.(model.Pairing_Started).link)
	return nil
}

@(private = "file")
harness_wait_images :: proc(h: ^Harness, endpoint: net.Endpoint, wanted: string) -> uitest.Problem {
	count, is_number := strconv.parse_int(wanted, 10)
	if !is_number do return fmt.tprintf("expected a number of images, got %q", wanted)
	seen := 0
	started := time.tick_now()
	for time.tick_since(started) < HARNESS_REPLY_LIMIT {
		reply := harness_ask(h, model.Get_Images{}, endpoint) or_return
		seen = len(reply.(model.Images_Loaded).images)
		reply_drop(reply)
		if seen == count do return nil
		time.sleep(PEER_POLL)
	}
	return fmt.tprintf("expected %d images within %v, got %d", count, HARNESS_REPLY_LIMIT, seen)
}
