#+build windows
package updates

import "core:crypto/hash"
import "core:encoding/hex"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "../setup"
import "../sys"

OFFLINE :: "Couldn't reach GitHub to check for updates"

NOT_SECURE :: "Couldn't check for updates over a secure connection"

UNAVAILABLE :: "GitHub couldn't say whether there's an update"

UNREADABLE :: "GitHub's answer about updates made no sense"

CUT_OFF :: "The update stopped downloading partway"

UNWRITABLE :: "Couldn't save the update. Your disk may be full"

DAMAGED :: "The update arrived damaged, so it wasn't installed"

NOT_INSTALLED :: "Couldn't install the update"

AGENT :: "Kura"

CONNECT_MS :: 10_000

ANSWER_MS :: 60_000

OK :: 200

Feed :: struct {
	port:       u16,
	secure:     bool,
	asks:       string,
	latest:     string,
	downloads:  string,
	folder:     string,
}

GITHUB :: Feed {
	port      = 443,
	secure    = true,
	asks      = "api.github.com",
	latest    = "/repos/dougrocha/kura/releases/latest",
	downloads = "github.com",
	folder    = "/dougrocha/kura/releases/download/",
}

Source :: struct {
	build: int,
	feed:  Feed,
	place: setup.Place,
}

Fetch :: struct {
	source:   Source,
	mutex:    sync.Mutex,
	request:  ^sys.winhttp_Request,
	stopping: bool,
}

source_for :: proc(build: int, exe: string) -> Source {
	place, found := setup.place_default()
	if build <= 0 || !found || !strings.equal_fold(exe, setup.join(place.folder, setup.APP_EXE)) do return {}
	return {build, GITHUB, place}
}

fetch_stop :: proc(f: ^Fetch) {
	sync.guard(&f.mutex)
	sync.atomic_store(&f.stopping, true)
	sys.winhttp_cancel(f.request)
}

fetch :: proc(f: ^Fetch) -> (reached: bool, problem: string) {
	session := sys.winhttp_open(AGENT, f.source.feed.secure ? sys.WINHTTP_ACCESS_AUTOMATIC_PROXY : sys.WINHTTP_ACCESS_NO_PROXY)
	if session == nil do return false, OFFLINE
	defer sys.winhttp_close(session)
	text: [dynamic]u8
	defer delete(text)
	if problem = get(f, session, f.source.feed.asks, f.source.feed.latest, RELEASE_MOST, &text); problem != "" do return
	release, readable := release_read(text[:])
	if !readable do return false, UNREADABLE
	if release.build <= f.source.build do return true, ""

	folder, err := os.make_directory_temp("", "kura-update-*", context.temp_allocator)
	if err != nil do return true, UNWRITABLE
	path := setup.join(folder, setup.SETUP_EXE)
	defer {
		os.remove(path)
		// Setup can still be running from here when Kura quits during an update.
		if os.remove(folder) != nil do setup.delete_once_closed(os.dir(folder), os.base(folder), "rd /s /q")
	}
	if problem = save(f, session, release, path); problem != "" do return true, problem
	return true, install_checked(f, release, path)
}

@(private = "file")
Sink :: union {
	^[dynamic]u8,
	win.HANDLE,
}

@(private = "file")
get :: proc(f: ^Fetch, session: sys.winhttp_HINTERNET, host, path: string, most: int, sink: Sink) -> (problem: string) {
	feed := f.source.feed
	connect := sys.winhttp_connect(session, host, feed.port)
	if connect == nil do return OFFLINE
	defer sys.winhttp_close(connect)
	r := request_begin(f)
	defer request_end(f, r)
	sent := sys.winhttp_open_request(r, connect, "GET", path, feed.secure) && sys.winhttp_set_timeouts(r, CONNECT_MS, ANSWER_MS, ANSWER_MS)
	sent &&= sys.winhttp_keep_redirects_secure(r) && sys.winhttp_send(r) && sys.winhttp_receive(r)
	if !sent do return r.error == sys.WINHTTP_ERROR_SECURE_FAILURE ? NOT_SECURE : OFFLINE
	if status, _ := sys.winhttp_status(r); status != OK do return UNAVAILABLE
	promised, known := sys.winhttp_content_length(r)
	size := 0
	for {
		part, arrived := sys.winhttp_read(r)
		if !arrived do return CUT_OFF
		if len(part) == 0 do break
		size += len(part)
		if size > most do return DAMAGED
		switch to in sink {
		case ^[dynamic]u8:
			append(to, ..part)
		case win.HANDLE:
			written: win.DWORD
			if !win.WriteFile(to, raw_data(part), u32(len(part)), &written, nil) || int(written) != len(part) do return UNWRITABLE
		}
	}
	return known && size != promised ? CUT_OFF : ""
}

@(private = "file")
request_begin :: proc(f: ^Fetch) -> ^sys.winhttp_Request {
	sync.guard(&f.mutex)
	f.request = sys.winhttp_new_request()
	if f.stopping do sys.winhttp_cancel(f.request)
	return f.request
}

@(private = "file")
request_end :: proc(f: ^Fetch, r: ^sys.winhttp_Request) {
	sync.guard(&f.mutex)
	f.request = nil
	sys.winhttp_close_request(r)
}

@(private = "file")
save :: proc(f: ^Fetch, session: sys.winhttp_HINTERNET, release: Release, path: string) -> (problem: string) {
	name := win.utf8_to_wstring(path, context.temp_allocator)
	file := win.CreateFileW(name, win.GENERIC_WRITE, 0, nil, win.CREATE_NEW, win.FILE_ATTRIBUTE_NORMAL, nil)
	if file == win.INVALID_HANDLE_VALUE do return UNWRITABLE
	defer win.CloseHandle(file)
	feed := f.source.feed
	from := strings.concatenate({feed.folder, release.tag, "/", setup.SETUP_EXE}, context.temp_allocator)
	return get(f, session, feed.downloads, from, release.size, file)
}

@(private = "file")
install_checked :: proc(f: ^Fetch, release: Release, path: string) -> (problem: string) {
	name := win.utf8_to_wstring(path, context.temp_allocator)
	held := win.CreateFileW(name, win.GENERIC_READ, win.FILE_SHARE_READ, nil, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, nil)
	if held == win.INVALID_HANDLE_VALUE do return DAMAGED
	defer win.CloseHandle(held)
	if !matches(release, held) do return DAMAGED
	exe := real_path(held)
	return exe != "" && setup.run_quietly(exe, f.source.place, &f.stopping) ? "" : NOT_INSTALLED
}

@(private = "file")
matches :: proc(release: Release, held: win.HANDLE) -> bool {
	size: win.LARGE_INTEGER
	if !win.GetFileSizeEx(held, &size) || int(size) != release.size do return false
	data := make([]u8, release.size)
	defer delete(data)
	read: win.DWORD
	if !win.ReadFile(held, raw_data(data), u32(len(data)), &read, nil) || int(read) != len(data) do return false
	digest := hash.hash_bytes(.SHA256, data, context.temp_allocator)
	return string(hex.encode(digest, context.temp_allocator)) == release.sha256
}

@(private = "file")
real_path :: proc(held: win.HANDLE) -> string {
	path: [win.MAX_PATH_WIDE]u16
	length := win.GetFinalPathNameByHandleW(held, cstring16(&path[0]), len(path), 0)
	if length == 0 || int(length) >= len(path) do return ""
	text, _ := win.utf16_to_utf8(path[:length], context.temp_allocator)
	return strings.has_prefix(text, `\\?\UNC\`) ? text : strings.trim_prefix(text, `\\?\`)
}
