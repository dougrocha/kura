package verify

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:time"
import "../../src/model"
import "../../src/net"
import "../../src/server"

READY_TIMEOUT :: 60 * time.Second
REPLY_TIMEOUT :: 60 * time.Second
SESSION_WORKERS :: 12

Inbox :: struct {
	mutex:   sync.Mutex,
	cond:    sync.Cond,
	events:  [dynamic]model.Msg,
	replies: [dynamic]model.Msg,
}

Session :: struct {
	root:       string,
	library:    string,
	files:      string,
	inbox:      Inbox,
	supervisor: server.Supervisor,
	client:     net.Client,
	has_client: bool,
	started:    bool,
	ready:      model.Server_Ready,
	url:        string,
	control:    string,
	endpoint:   net.Endpoint,
	server_pid: u32,
	next_item:  int,
	arenas:     [dynamic]^virtual.Arena,
}

server_binary :: proc() -> string {
	if bin := os.get_env("KURA_BIN", context.temp_allocator); bin != "" && os.exists(bin) do return bin
	repo := join(windows_root(), "..")
	candidates := [2]string{repo, checkout_of_worktree(repo)}
	for root in candidates {
		if root == "" do continue
		candidate := join(root, "target", "debug", server.SERVER_EXE)
		if os.exists(candidate) do return candidate
	}
	return ""
}

@(private = "file")
post_event :: proc(user: rawptr, event: model.Msg) {
	inbox := (^Inbox)(user)
	sync.guard(&inbox.mutex)
	append(&inbox.events, event)
	sync.cond_broadcast(&inbox.cond)
}

@(private = "file")
post_reply :: proc(user: rawptr, msg: model.Msg) {
	inbox := (^Inbox)(user)
	sync.guard(&inbox.mutex)
	append(&inbox.replies, msg)
	sync.cond_broadcast(&inbox.cond)
}

@(private = "file")
next_event :: proc(inbox: ^Inbox, timeout: time.Duration) -> (event: model.Msg, ok: bool) {
	start := time.tick_now()
	sync.guard(&inbox.mutex)
	for len(inbox.events) == 0 {
		left := timeout - time.tick_since(start)
		if left <= 0 do return nil, false
		sync.cond_wait_with_timeout(&inbox.cond, &inbox.mutex, left)
	}
	return pop_front(&inbox.events), true
}

@(private = "file")
next_reply :: proc(inbox: ^Inbox, timeout: time.Duration) -> (msg: model.Msg, ok: bool) {
	start := time.tick_now()
	sync.guard(&inbox.mutex)
	for len(inbox.replies) == 0 {
		left := timeout - time.tick_since(start)
		if left <= 0 do return nil, false
		sync.cond_wait_with_timeout(&inbox.cond, &inbox.mutex, left)
	}
	return pop_front(&inbox.replies), true
}

session_open :: proc(s: ^Session, binary: string) -> (problem: string) {
	root, err := os.make_directory_temp("", "kura-verify-*", context.allocator)
	if err != nil do return "couldn't make a temp folder"
	s.root = root
	s.library = strings.clone(join(root, "library"))
	s.files = strings.clone(join(root, "files"))
	state := join(root, "state")
	config := join(root, "config.toml")
	if os.write_entire_file(config, CONFIG_TOML) != nil do return "couldn't write config.toml"

	options := server.options_from_environment(context.temp_allocator)
	options.binary = binary
	options.library = s.library
	options.sync = true
	options.sync_bind = "127.0.0.1:0"
	options.external = ""
	options.env = {fmt.tprintf("KURA_STATE=%s", state), fmt.tprintf("KURA_CONFIG=%s", config)}
	if refused := server_start(&s.supervisor, options, post_event, &s.inbox); refused != "" do return strings.clone(refused)
	s.started = true
	s.server_pid = s.supervisor.child.pid

	event, arrived := next_event(&s.inbox, READY_TIMEOUT)
	if !arrived do return "no ready line within a minute"
	#partial switch e in event {
	case model.Server_Ready:
		s.ready = e
	case model.Server_Exited:
		defer server.release(event)
		return strings.clone(e.message)
	case model.Server_Failed:
		defer server.release(event)
		return strings.clone(e.message)
	}
	s.url = s.ready.url
	if control, has := s.ready.sync.(model.Sync_Control); has do s.control = control.address
	endpoint, parsed := net.parse_base_url(s.url)
	if !parsed do return fmt.aprintf("ready line has a URL the client can't use: %s", s.url)
	if endpoint.host != "127.0.0.1" do return fmt.aprintf("server bound %s, not loopback", endpoint.host)
	s.endpoint = endpoint
	if !net.client_init(&s.client, {workers = SESSION_WORKERS, post = post_reply, user = &s.inbox, files_dir = s.files}) do return "WinHTTP session failed"
	s.has_client = true
	return ""
}

reply_arena :: proc(msg: model.Msg) -> ^virtual.Arena {
	#partial switch m in msg {
	case model.Request_Failed:
		return m.arena
	case model.Images_Loaded:
		return m.arena
	case model.Search_Done:
		return m.arena
	case model.Image_Changed:
		return m.arena
	case model.File_Ready:
		return m.arena
	case model.Added:
		return m.arena
	case model.Config_Loaded:
		return m.arena
	case model.This_Device_Loaded:
		return m.arena
	case model.Devices_Loaded:
		return m.arena
	case model.Pairing_Started:
		return m.arena
	}
	return nil
}

reply_tag :: proc(msg: model.Msg) -> (tag: model.Request_Tag, ok: bool) {
	#partial switch m in msg {
	case model.Request_Done:
		return m.tag, true
	case model.Request_Failed:
		return m.tag, true
	case model.Images_Loaded:
		return m.tag, true
	case model.Search_Done:
		return m.tag, true
	case model.Image_Changed:
		return m.tag, true
	case model.File_Ready:
		return m.tag, true
	case model.Added:
		return m.tag, true
	case model.Config_Loaded:
		return m.tag, true
	case model.This_Device_Loaded:
		return m.tag, true
	case model.Devices_Loaded:
		return m.tag, true
	case model.Pairing_Started:
		return m.tag, true
	}
	return {}, false
}

call :: proc(s: ^Session, args: model.Http_Args) -> (msg: model.Msg, problem: string) {
	s.next_item += 1
	item := s.next_item
	endpoint := s.endpoint
	if net.target_of(args) == .Control {
		parsed, ok := net.parse_control(s.control)
		if !ok do return nil, "sync is off, so there is no control endpoint"
		endpoint = parsed
	}
	net.submit(&s.client, {item = item}, args, endpoint)
	for {
		reply, arrived := next_reply(&s.inbox, REPLY_TIMEOUT)
		if !arrived do return nil, "no reply within a minute"
		if arena := reply_arena(reply); arena != nil do append(&s.arenas, arena)
		tag, tagged := reply_tag(reply)
		if !tagged || tag.item != item do continue
		if failed, is_failure := reply.(model.Request_Failed); is_failure {
			return reply, fmt.tprintf("%s: %s", failed.error.code, failed.error.message)
		}
		return reply, ""
	}
}

call_all :: proc(s: ^Session, asked: []model.Http_Args) -> (answered: int, problem: string) {
	first := s.next_item + 1
	s.next_item += len(asked)
	for args, i in asked do net.submit(&s.client, {item = first + i}, args, s.endpoint)
	for _ in asked {
		reply, arrived := next_reply(&s.inbox, REPLY_TIMEOUT)
		if !arrived do return answered, ": no reply within a minute"
		if arena := reply_arena(reply); arena != nil do append(&s.arenas, arena)
		if failed, is_failure := reply.(model.Request_Failed); is_failure {
			problem = fmt.tprintf(": %s: %s", failed.error.code, failed.error.message)
		} else {
			answered += 1
		}
	}
	return
}

session_stop :: proc(r: ^Report, s: ^Session) {
	if s.has_client {
		net.client_destroy(&s.client)
		s.has_client = false
	}
	if s.started {
		server.stop(&s.supervisor)
		s.started = false
	}
	server.release(s.ready)
	s.ready = {}
	sync.guard(&s.inbox.mutex)
	for event in s.inbox.events do server.release(event)
	for reply in s.inbox.replies {
		if arena := reply_arena(reply); arena != nil do append(&s.arenas, arena)
	}
	for arena in s.arenas do net.reply_free(arena)
	clear(&s.arenas)
	clear(&s.inbox.events)
	clear(&s.inbox.replies)

	if s.server_pid != 0 {
		expect(r, !process_alive(s.server_pid), "server process %d has exited", s.server_pid)
		s.server_pid = 0
	}
}

session_close :: proc(r: ^Report, s: ^Session, keep: bool) {
	session_stop(r, s)
	if s.root == "" || keep do return
	removed := remove_folder(s.root)
	expect(r, removed, "removed %s", s.root)
}

process_alive :: proc(pid: u32, grace_ms: u32 = 0) -> bool {
	handle := win.OpenProcess(win.SYNCHRONIZE | win.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if handle == nil do return false
	defer win.CloseHandle(handle)
	return win.WaitForSingleObject(handle, grace_ms) == win.WAIT_TIMEOUT
}
