package app

import "core:fmt"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "../model"
import "../net"
import "../server"
import "../shell"
import "veil:uitest"

HARNESS_COMMANDS := [?]uitest.Command_Spec {
	{"command", "command NAME", 1, 1},
	{"window", "window main|quick_pick", 1, 1},
	{"drop", "drop FILE...", 1, uitest.ANY_COUNT},
	{"drag-over", "drag-over", 0, 0},
	{"drag-leave", "drag-leave", 0, 0},
	{"http", "http add FILE [NAME] | http rename NAME NEW | http tag NAME TAG | http delete NAME", 2, 3},
	{"server", "server stop|start", 1, 1},
	{"replies", "replies hold|skip|deliver", 1, 1},
	{"clipboard", "clipboard TEXT", 1, 1},
	{"clipboard-held", "clipboard-held yes|no", 1, 1},
	{"expect-clipboard", "expect-clipboard TEXT", 1, 1},
	{"pick-folder", "pick-folder PATH|cancel", 1, 1},
	{"expect-opened", "expect-opened TARGET", 1, 1},
	{"update", "update found|none", 1, 1},
	{"hotkey", "hotkey taken COMBO | hotkey free", 1, 2},
	{"link", "link URL", 1, 1},
	{"saves", "saves full|refused|work", 1, 1},
	{"answer", "answer CALL FILE|done|error:CODE | answer off", 1, 2},
	{"peer", "peer stop|pair|remove | peer add FILE | peer link [closed] | peer images COUNT", 1, 2},
	{"images", "images COUNT", 1, 1},
	{"drag-out", "drag-out drop|cancel|own FILE | drag-out none", 1, 2},
	{"drop-url", "drop-url URL [FILE]", 1, 2},
	{"drop-own", "drop-own FILE", 1, 1},
	{"drop-many", "drop-many COUNT", 1, 1},
	{"expect-memory", "expect-memory MB", 1, 1},
	{"pick-files", "pick-files FILE... | pick-files cancel", 1, uitest.ANY_COUNT},
	{"clipboard-files", "clipboard-files FILE...", 1, uitest.ANY_COUNT},
	{"clipboard-bitmap", "clipboard-bitmap FILE", 1, 1},
	{"convert", "convert hold PERCENT | convert release", 1, 2},
	{"text-language", "text-language missing|installed", 1, 1},
	{"scan-all", "scan-all", 0, 0},
	{"front-app", "front-app normal|administrator|stuck", 1, 1},
	{"expect-told", "expect-told TEXT", 1, 1},
}

harness_command :: proc(user: rawptr, name: string, args: []string) -> uitest.Problem {
	h := (^Harness)(user)
	app := h.app
	h.changed = true
	switch name {
	case "command":
		command, known := parse_name(model.Command, args[0])
		if !known || command == .None do return fmt.tprintf("expected a command name such as add_images, got %q", args[0])
		model.command(&app.model, command, h.now)
	case "window":
		kind, known := parse_name(Host_Kind, args[0])
		if !known do return fmt.tprintf("expected a window with a view, got %q", args[0])
		h.shown = kind
	case "drop", "drop-own", "drag-over", "drag-leave", "drop-url", "drop-many", "expect-memory", "pick-files", "clipboard-files", "clipboard-bitmap", "convert":
		return harness_add(h, name, args)
	case "http":
		return harness_http(h, args)
	case "server":
		return harness_server(h, args[0])
	case "replies":
		if args[0] != "hold" && args[0] != "skip" && args[0] != "deliver" do return fmt.tprintf("expected hold, skip or deliver, got %q", args[0])
		h.holding = args[0] == "hold"
		h.skipping = args[0] == "skip"
	case "clipboard":
		clipboard_fake(app, args[0])
	case "clipboard-held":
		if args[0] != "yes" && args[0] != "no" do return fmt.tprintf("expected yes or no, got %q", args[0])
		app.copier.fake_held = args[0] == "yes"
	case "expect-clipboard":
		if app.fake_clipboard != args[0] do return fmt.tprintf("expected the clipboard to hold %q, got %q", args[0], app.fake_clipboard)
	case "pick-folder":
		fake_text(&app.fake_folder, args[0] == "cancel" ? "" : args[0])
	case "expect-opened":
		if !strings.has_suffix(app.opened_target, args[0]) do return fmt.tprintf("expected Windows to be asked for a target ending in %q, got %q", args[0], app.opened_target)
	case "update":
		if args[0] != "found" && args[0] != "none" do return fmt.tprintf("expected found or none, got %q", args[0])
		post(app, model.Update_Checked{found = args[0] == "found"})
	case "hotkey":
		return harness_hotkey(app, args)
	case "link":
		harness_link(h, args[0])
	case "saves":
		error := win.System_Error.SUCCESS
		switch args[0] {
		case "full":
			error = .DISK_FULL
		case "refused":
			error = .WRITE_PROTECT
		case "work":
		case:
			return fmt.tprintf("expected full, refused or work, got %q", args[0])
		}
		shell.persist_pretend_error(app.persist, u32(error))
	case "answer":
		return harness_answer(h, args)
	case "peer":
		return harness_peer(h, args)
	case "images":
		return harness_images(h, args[0])
	case "drag-out":
		return harness_drag_out(h, args)
	case "text-language":
		if args[0] != "missing" && args[0] != "installed" do return fmt.tprintf("expected missing or installed, got %q", args[0])
		app.text_reader.no_language = args[0] == "missing"
	case "front-app":
		front, known := parse_name(Pretend_Front, args[0])
		if !known do return fmt.tprintf("expected normal, administrator or stuck, got %q", args[0])
		quick_pick_pretend(app, front)
	case "expect-told":
		if app.told != args[0] do return fmt.tprintf("expected a notification that says %q, got %q", args[0], app.told)
	case "scan-all":
		for image in app.model.library.images do model.captions_scan(&app.model, image.key)
	}
	return nil
}

@(private = "file")
harness_hotkey :: proc(app: ^App, args: []string) -> uitest.Problem {
	if len(args) == 1 && args[0] == "free" {
		hotkey_pretend_rival(app, nil)
		return nil
	}
	if len(args) != 2 || args[0] != "taken" do return "expected hotkey taken COMBO, or hotkey free"
	combo, ok := model.key_parse(args[1])
	if !ok do return fmt.tprintf("expected a shortcut such as Ctrl+Alt+K, got %q", args[1])
	hotkey_pretend_rival(app, combo)
	return nil
}

harness_file :: proc(h: ^Harness, file: string) -> (path: string, problem: uitest.Problem) {
	joined, _ := os.join_path({h.folder, file}, context.temp_allocator)
	full, err := os.get_absolute_path(joined, context.temp_allocator)
	if err != nil || !os.exists(full) do return "", fmt.tprintf("expected a file at %s", joined)
	return full, nil
}

@(private = "file")
harness_server :: proc(h: ^Harness, action: string) -> uitest.Problem {
	app := h.app
	switch action {
	case "stop":
		if !server.running(&app.server) do return "expected the app to run its own server; KURA_URL points it at another one"
		win.TerminateProcess(app.server.child.process, 1)
		h.stopping = true
	case "start":
		if _, failed := app.model.library.connection.(model.Failed); !failed do return "expected a stopped server; use server stop, then wait"
		model.command(&app.model, .Retry, h.now)
	case:
		return fmt.tprintf("expected stop or start, got %q", action)
	}
	return nil
}

@(private = "file")
harness_http :: proc(h: ^Harness, args: []string) -> uitest.Problem {
	switch args[0] {
	case "add":
		path := harness_file(h, args[1]) or_return
		return harness_send(h, model.Post_File{path = path, file_name = len(args) > 2 ? args[2] : os.base(path)})
	case "rename":
		if len(args) < 3 do return "expected http rename NAME NEW"
		hash := harness_hash(h, args[1]) or_return
		return harness_send(h, model.Patch_Name{hash = hash, name = args[2]})
	case "tag":
		if len(args) < 3 do return "expected http tag NAME TAG"
		hash := harness_hash(h, args[1]) or_return
		return harness_send(h, model.Post_Tag{hash = hash, tag = args[2]})
	case "delete":
		hash := harness_hash(h, args[1]) or_return
		return harness_send(h, model.Delete_Image{hash = hash})
	}
	return fmt.tprintf("expected add, rename, tag or delete, got %q", args[0])
}

@(private = "file")
harness_hash :: proc(h: ^Harness, name: string) -> (hash: string, problem: uitest.Problem) {
	names := make([dynamic]string, context.temp_allocator)
	for image in h.app.model.library.images {
		if image.name == name do return image.hash, nil
		append(&names, image.name)
	}
	return "", fmt.tprintf("expected the library to list %q, got %q", name, names[:])
}

@(private = "file")
harness_send :: proc(h: ^Harness, args: model.Http_Args) -> uitest.Problem {
	endpoint, err, ready := net_endpoint(h.app.model.library.connection, .Library)
	if !ready do return fmt.tprintf("expected a server, but %s (use wait first)", err.message)
	feed := net.events_opened(&h.app.net.events)
	reply_drop(harness_ask(h, args, endpoint) or_return)
	harness_expect_change(h, feed)
	return nil
}

harness_ask :: proc(h: ^Harness, args: model.Http_Args, endpoint: net.Endpoint) -> (msg: model.Msg, problem: uitest.Problem) {
	if !h.outside_ready {
		if !net.client_init(&h.outside, {workers = 2, post = outside_post, user = &h.outside_reply}) do return nil, "couldn't start WinHTTP"
		h.outside_ready = true
	}
	net.submit(&h.outside, {call = reflect.union_variant_typeid(args)}, args, endpoint)

	reply := &h.outside_reply
	sync.guard(&reply.mutex)
	for reply.msg == nil {
		if !sync.cond_wait_with_timeout(&reply.cond, &reply.mutex, HARNESS_REPLY_LIMIT) do return nil, fmt.tprintf("expected a reply within %v", HARNESS_REPLY_LIMIT)
	}
	msg = reply.msg
	reply.msg = nil
	if failed, is_failure := msg.(model.Request_Failed); is_failure {
		defer reply_drop(msg)
		return nil, fmt.tprintf("the server refused: %s", failed.error.message)
	}
	return msg, nil
}

@(private = "file")
outside_post :: proc(user: rawptr, msg: model.Msg) {
	if failed, is_failure := msg.(model.Request_Failed); is_failure && (failed.error == net.CANCELLED || failed.error == net.HUNG_UP) {
		reply_drop(msg)
		return
	}
	reply := (^Outside_Reply)(user)
	sync.guard(&reply.mutex)
	reply.msg = msg
	sync.cond_signal(&reply.cond)
}

reply_drop :: proc(msg: model.Msg) {
	#partial switch m in msg {
	case model.Request_Failed:
		model.free_msg_arena(m.arena)
	case model.Added:
		model.free_msg_arena(m.arena)
	case model.Image_Changed:
		model.free_msg_arena(m.arena)
	case model.Images_Loaded:
		model.free_msg_arena(m.arena)
	case model.This_Device_Loaded:
		model.free_msg_arena(m.arena)
	case model.Devices_Loaded:
		model.free_msg_arena(m.arena)
	case model.Pairing_Started:
		model.free_msg_arena(m.arena)
	case model.Device_Paired:
		model.free_msg_arena(m.arena)
	}
}

parse_name :: proc($E: typeid, name: string) -> (value: E, ok: bool) {
	spelled, _ := strings.replace_all(name, "-", "_", context.temp_allocator)
	for field in reflect.enum_fields_zipped(E) do if strings.equal_fold(field.name, spelled) do return E(field.value), true
	return
}
