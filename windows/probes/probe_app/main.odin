package probe_app

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import stbi "vendor:stb/image"
import "../../src/model"
import "../../src/net"
import "../../src/server"
import "../../src/sys"
import "../../tools/verify"

WATCHDOG :: 240 * time.Second

WINDOW_TIMEOUT :: 20 * time.Second

EXIT_TIMEOUT_MS :: 10_000

SETTLE :: 1500 * time.Millisecond

IDLE :: 5 * time.Second

IDLE_THREAD_MS_MAX :: 1.0

WIDER :: 120

Run :: struct {
	name:   string,
	child:  sys.job_Process,
	log:    string,
	hwnd:   win.HWND,
	thread: win.HANDLE,
}

Bench :: struct {
	report:  verify.Report,
	app:     string,
	server:  string,
	root:    string,
	library: string,
	out:     string,
}

main :: proc() {
	SetErrorMode(NO_CRASH_DIALOGS)
	SetPriorityClass(win.GetCurrentProcess(), win.BELOW_NORMAL_PRIORITY_CLASS)
	thread.create_and_start(proc() {
		time.sleep(WATCHDOG)
		fmt.println("FAIL  the probe did not finish in time")
		os.exit(3)
	})
	b: Bench
	bench_run(&b)
	os.exit(verify.summary(&b.report) ? 0 : 1)
}

bench_run :: proc(b: ^Bench) {
	r := &b.report
	release := len(os.args) > 1 && os.args[1] == "release"
	folder := release ? verify.join("build", "release") : "build"
	b.app = strings.clone(verify.join(verify.windows_root(), folder, "kuraapp.exe"))
	b.server = strings.clone(verify.server_binary())
	b.out = strings.clone(verify.join(verify.windows_root(), "build", "probe_app"))
	os.make_directory_all(b.out)
	if !verify.expect(r, os.exists(b.app) && b.server != "", "found %s and %s", b.app, b.server) do return
	machine := verify.machine_snapshot()

	s: verify.Session
	defer if s.root != "" do verify.expect(r, verify.remove_folder(s.root), "removed %s", s.root)
	if problem := verify.session_open(&s, b.server); problem != "" {
		verify.fail(r, "server started: %s", problem)
		return
	}
	seeded := verify.seed(r, &s)
	verify.session_close(r, &s, true)
	if seeded == nil do return
	b.root, b.library = strings.clone(s.root), strings.clone(s.library)
	defer s.root = b.root

	first_run(b)
	second_run(b)
	killed_run(b)
	no_server_run(b)
	if release {
		no_vulkan_run(b)
	} else {
		verify.note("the missing driver run needs a release build: veil's debug builds trap on every Vulkan error")
	}
	verify.machine_compare(r, machine)
}

app_start :: proc(b: ^Bench, name: string, state := "app", extra: ..string) -> (run: Run, ok: bool) {
	run.name = name
	run.log = strings.clone(verify.join(b.out, fmt.tprintf("%s.log", name)))
	inheritable := win.SECURITY_ATTRIBUTES {
		nLength        = size_of(win.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE
	stdin := win.CreateFileW(win.L("NUL"), win.GENERIC_READ, share, &inheritable, win.OPEN_EXISTING, 0, nil)
	output := win.CreateFileW(win.utf8_to_wstring(run.log, context.temp_allocator), win.GENERIC_WRITE, share, &inheritable, win.CREATE_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
	defer win.CloseHandle(stdin)
	defer win.CloseHandle(output)
	temp := verify.join(b.root, "temp")
	os.make_directory_all(temp)
	env := make([dynamic]string, context.temp_allocator)
	append(&env, fmt.tprintf("KURA_BIN=%s", b.server), fmt.tprintf("KURA_LIBRARY=%s", b.library))
	append(&env, fmt.tprintf("KURA_STATE=%s", verify.join(b.root, "state")), fmt.tprintf("KURA_CONFIG=%s", verify.join(b.root, "config.toml")))
	append(&env, fmt.tprintf("KURA_APP_STATE=%s", verify.join(b.root, state)))
	append(&env, "KURA_SYNC_BIND=127.0.0.1:0", "KURA_URL=", fmt.tprintf("TEMP=%s", temp), fmt.tprintf("TMP=%s", temp))
	block := make([dynamic]string, context.temp_allocator)
	for entry in env {
		if !overridden(entry, extra) do append(&block, entry)
	}
	append(&block, ..extra)
	spawn := sys.job_Spawn {
		application  = b.app,
		command_line = server.command_line(b.app, {"--windowed"}, context.temp_allocator),
		stdin        = stdin,
		stdout       = output,
		stderr       = output,
	}
	problem: string
	run.child, problem = verify.app_spawn(spawn, block[:])
	if !verify.expect(&b.report, problem == "", "%s: started the app (pid %d)%s", name, run.child.pid, problem) do return
	SetPriorityClass(run.child.process, win.BELOW_NORMAL_PRIORITY_CLASS)
	return run, true
}

overridden :: proc(entry: string, extra: []string) -> bool {
	name := entry[:strings.index_byte(entry, '=') + 1]
	for e in extra {
		if strings.has_prefix(e, name) do return true
	}
	return false
}

app_window :: proc(b: ^Bench, run: ^Run) -> bool {
	started := time.tick_now()
	for time.tick_since(started) < WINDOW_TIMEOUT && frames(run) == 0 && verify.process_alive(run.child.pid) do time.sleep(10 * time.Millisecond)
	run.hwnd = window_of(run.child.pid)
	if !verify.expect(&b.report, run.hwnd != nil, "%s: the window presented its first frame after %.0f ms", run.name, time.duration_milliseconds(time.tick_since(started))) do return false
	run.thread = win.OpenThread(THREAD_QUERY_LIMITED_INFORMATION, false, win.GetWindowThreadProcessId(run.hwnd, nil))
	verify.expect(&b.report, is_off_screen(run.hwnd), "%s: the window is off-screen at %v", run.name, window_rect(run.hwnd))
	quiet(b, run)
	return true
}

quiet :: proc(b: ^Bench, run: ^Run) {
	foreground: win.DWORD
	win.GetWindowThreadProcessId(win.GetForegroundWindow(), &foreground)
	ex := u32(win.GetWindowLongW(run.hwnd, win.GWL_EXSTYLE))
	verify.expect(&b.report, foreground != run.child.pid && ex & win.WS_EX_NOACTIVATE != 0, "%s: the window never took the foreground", run.name)
}

log_text :: proc(run: ^Run) -> string {
	data, _ := os.read_entire_file(run.log, context.temp_allocator)
	return string(data)
}

frames :: proc(run: ^Run) -> int {
	text := log_text(run)
	at := strings.last_index(text, ": frame ")
	if at < 0 do return 0
	digits := text[at + len(": frame "):]
	count, _ := strconv.parse_int(digits[:max(strings.index_byte(digits, ':'), 0)], 10)
	return count
}

expect_words :: proc(b: ^Bench, run: ^Run, wanted, file: string) {
	started := time.tick_now()
	words: string
	for {
		shot, ok := print_window(run.hwnd, context.temp_allocator)
		if ok {
			words = words_in(shot)
			save_png(shot, verify.join(b.out, file))
		}
		if strings.contains(words, wanted) || time.tick_since(started) > WINDOW_TIMEOUT do break
		time.sleep(100 * time.Millisecond)
	}
	verify.expect(&b.report, strings.contains(words, wanted), "%s: the window reads %q; see build/probe_app/%s", run.name, wanted, file)
	verify.note("Windows OCR of the window: %s", words)
}

expect_idle :: proc(b: ^Bench, run: ^Run) {
	per_ms := cycles_per_ms()
	time.sleep(SETTLE)
	frames_before := frames(run)
	thread_before, thread_after, process_before, process_after: u64
	QueryThreadCycleTime(run.thread, &thread_before)
	QueryProcessCycleTime(run.child.process, &process_before)
	time.sleep(IDLE)
	QueryThreadCycleTime(run.thread, &thread_after)
	QueryProcessCycleTime(run.child.process, &process_after)
	drawn := frames(run) - frames_before
	thread_ms := f64(thread_after - thread_before) / per_ms
	process_ms := f64(process_after - process_before) / per_ms
	verify.expect(&b.report, drawn == 0, "%s: %d frames in %.0f idle seconds", run.name, drawn, time.duration_seconds(IDLE))
	verify.expect(&b.report, f64(thread_before) / per_ms > 1, "%s: the UI thread used %.1f ms of CPU before them", run.name, f64(thread_before) / per_ms)
	verify.expect(&b.report, thread_ms < IDLE_THREAD_MS_MAX, "%s: the UI thread used %.3f ms of CPU over them (whole process %.2f ms)", run.name, thread_ms, process_ms)
}

expect_exit :: proc(b: ^Bench, run: ^Run, wanted: u32, servers: []u32) {
	started := time.tick_now()
	ended := win.WaitForSingleObject(run.child.process, EXIT_TIMEOUT_MS) == win.WAIT_OBJECT_0
	took := time.duration_milliseconds(time.tick_since(started))
	code: win.DWORD
	win.GetExitCodeProcess(run.child.process, &code)
	verify.expect(&b.report, ended && code == wanted, "%s: the app exited with %d (want %d) after %.0f ms", run.name, code, wanted, took)
	time.sleep(100 * time.Millisecond)
	for pid in servers do verify.expect(&b.report, !verify.process_alive(pid), "%s: kura.exe %d is gone", run.name, pid)
	complaints := 0
	for line in strings.split_lines(log_text(run), context.temp_allocator) {
		serious := strings.contains(line, "Warning: vulkan") || strings.contains(line, "Error: vulkan")
		about_us := strings.contains(line, "{VALIDATION") || strings.contains(line, "PERFORMANCE")
		if serious && about_us || strings.contains(line, "leak") do complaints += 1
	}
	verify.expect(&b.report, complaints == 0, "%s: %d validation messages in %s.log", run.name, complaints, run.name)
	if run.thread != nil do win.CloseHandle(run.thread)
	sys.job_release(&run.child)
	free_all(context.temp_allocator)
}

the_server :: proc(b: ^Bench, run: ^Run) -> []u32 {
	servers := children_of(run.child.pid)
	if verify.expect(&b.report, len(servers) == 1, "%s: the app runs one child, kura.exe %v", run.name, servers) do verify.check_loopback_only(&b.report, servers[0])
	return servers
}

first_run :: proc(b: ^Bench) {
	run := app_start(b, "first") or_else Run{}
	if run.child.process == nil || !app_window(b, &run) do return
	expect_words(b, &run, "12 images", "first.png")
	servers := the_server(b, &run)
	expect_idle(b, &run)

	if len(servers) == 1 do add_image(b, servers[0])
	expect_words(b, &run, "13 images", "added.png")

	before := window_rect(run.hwnd)
	drawn := frames(&run)
	win.SetWindowPos(run.hwnd, nil, 0, 0, before.z + WIDER, before.w, win.SWP_NOMOVE | win.SWP_NOZORDER | win.SWP_NOACTIVATE)
	time.sleep(300 * time.Millisecond)
	verify.expect(&b.report, frames(&run) > drawn, "first: a resize drew %d frame", frames(&run) - drawn)
	expect_words(b, &run, "13 images", "resized.png")
	expect_idle(b, &run)
	quiet(b, &run)

	win.PostMessageW(run.hwnd, win.WM_CLOSE, 0, 0)
	expect_exit(b, &run, 0, servers)
	verify.expect(&b.report, strings.contains(settings(b, "app"), fmt.tprintf("width                    = %d\n", before.z + WIDER)), "first: settings.ini remembers the new width %d", before.z + WIDER)
}

second_run :: proc(b: ^Bench) {
	run := app_start(b, "second") or_else Run{}
	if run.child.process == nil || !app_window(b, &run) do return
	expect_words(b, &run, "13 images", "second.png")
	servers := the_server(b, &run)
	size := window_rect(run.hwnd)
	verify.expect(&b.report, strings.contains(settings(b, "app"), fmt.tprintf("width                    = %d\n", size.z)), "second: the window opened at the saved width %d", size.z)
	win.SetWindowPos(run.hwnd, nil, 0, 0, size.z - WIDER, size.w, win.SWP_NOMOVE | win.SWP_NOZORDER | win.SWP_NOACTIVATE)
	result: uintptr
	answered := SendMessageTimeoutW(run.hwnd, win.WM_ENDSESSION, 1, 0, SMTO_ABORTIFHUNG, 5000, &result) != 0
	saved := strings.contains(settings(b, "app"), fmt.tprintf("width                    = %d\n", size.z - WIDER))
	gone := len(servers) == 1 && !verify.process_alive(servers[0])
	verify.expect(&b.report, answered && saved && gone, "second: before WM_ENDSESSION returned, settings were on disk (%v) and kura.exe had stopped (%v)", saved, gone)
	expect_exit(b, &run, 0, servers)
}

killed_run :: proc(b: ^Bench) {
	run := app_start(b, "killed") or_else Run{}
	if run.child.process == nil || !app_window(b, &run) do return
	servers := the_server(b, &run)
	win.TerminateProcess(run.child.process, 9)
	expect_exit(b, &run, 9, servers)
}

no_server_run :: proc(b: ^Bench) {
	run := app_start(b, "no-server", "empty", "KURA_BIN=C:\\no\\kura.exe") or_else Run{}
	if run.child.process == nil || !app_window(b, &run) do return
	expect_words(b, &run, "find Kura's server.", "no-server.png")
	click_close(run.hwnd)
	expect_exit(b, &run, 0, nil)
}

no_vulkan_run :: proc(b: ^Bench) {
	run := app_start(b, "no-vulkan", "empty", "VK_LOADER_DRIVERS_DISABLE=*") or_else Run{}
	if run.child.process == nil do return
	win.WaitForSingleObject(run.child.process, EXIT_TIMEOUT_MS)
	verify.expect(&b.report, strings.contains(log_text(&run), "Kura draws with Vulkan 1.3"), "no-vulkan: the app says why it can't start")
	expect_exit(b, &run, 1, children_of(run.child.pid))
}

click_close :: proc(hwnd: win.HWND) {
	client: win.RECT
	win.GetClientRect(hwnd, &client)
	at := win.POINT{client.right - 23, 20}
	win.ClientToScreen(hwnd, &at)
	spot := win.LPARAM(int(u32(u16(i16(at.x))) | u32(u16(i16(at.y))) << 16))
	win.PostMessageW(hwnd, win.WM_NCLBUTTONDOWN, win.HTCLOSE, spot)
	win.PostMessageW(hwnd, win.WM_NCLBUTTONUP, win.HTCLOSE, spot)
}

settings :: proc(b: ^Bench, state: string) -> string {
	data, _ := os.read_entire_file(verify.join(b.root, state, "settings.ini"), context.temp_allocator)
	return string(data)
}

add_image :: proc(b: ^Bench, server_pid: u32) {
	pixels := make([]u8, 64 * 64 * 4, context.temp_allocator)
	for &value, i in pixels do value = i % 4 == 3 ? 255 : u8(rand.int_max(256))
	path := verify.join(b.root, "noise.png")
	stbi.write_png(fmt.ctprintf("%s", path), 64, 64, 4, raw_data(pixels), 0)

	listeners, _ := verify.listeners_of(server_pid)
	s: verify.Session
	s.files = b.root
	net.client_init(&s.client, {workers = 1, user = &s.inbox, post = proc(user: rawptr, msg: model.Msg) {
		context.allocator = runtime.heap_allocator()
		inbox := (^verify.Inbox)(user)
		sync.guard(&inbox.mutex)
		append(&inbox.replies, msg)
		sync.cond_broadcast(&inbox.cond)
	}})
	defer net.client_destroy(&s.client)
	for listener in listeners {
		if listener.udp do continue
		s.endpoint = {host = "127.0.0.1", port = u16(listener.port)}
		if _, problem := verify.call(&s, model.Get_Images{}); problem != "" do continue
		_, problem := verify.call(&s, model.Post_File{path = path, file_name = "noise.png"})
		verify.expect(&b.report, problem == "", "first: another client added an image over HTTP%s", problem)
		return
	}
	verify.fail(&b.report, "first: no listener of kura.exe answers GET /images")
}
