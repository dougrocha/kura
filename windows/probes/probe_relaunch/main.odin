package probe_relaunch

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "../../src/sys"
import "../../tools/verify"
import desk "../probe_app"

foreign import relaunch_kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign relaunch_kernel32 {
	QueryFullProcessImageNameW :: proc(process: win.HANDLE, flags: u32, name: [^]u16, size: ^u32) -> win.BOOL ---
}

WATCHDOG :: 60 * time.Second

MENU_BUTTON :: [2]i32{58, 20}

CHECK_FOR_UPDATES :: [2]i32{136, 265}

SERVER_GONE_MS :: 1000

EXIT_WAIT_MS :: 15_000

server_of_run: win.HANDLE

Next :: struct {
	run:     desk.Run,
	servers: []u32,
}

main :: proc() {
	if os.get_env(HOST_VARIABLE, context.temp_allocator) != "" do os.exit(host_main())
	desk.SetErrorMode(desk.NO_CRASH_DIALOGS)
	desk.SetPriorityClass(win.GetCurrentProcess(), win.BELOW_NORMAL_PRIORITY_CLASS)
	thread.create_and_start(proc() {
		time.sleep(WATCHDOG)
		fmt.println("FAIL  the probe did not finish in time")
		os.exit(3)
	})
	b: desk.Bench
	bench_run(&b)
	os.exit(verify.summary(&b.report) ? 0 : 1)
}

bench_run :: proc(b: ^desk.Bench) {
	r := &b.report
	folder := len(os.args) > 1 && os.args[1] == "release" ? verify.join("build", "release") : "build"
	built := strings.clone(verify.join(verify.windows_root(), folder, "kuraapp.exe"))
	b.server = strings.clone(verify.server_binary())
	b.out = strings.clone(verify.join(verify.windows_root(), "build", "probe_relaunch"))
	os.make_directory_all(b.out)
	if !verify.expect(r, os.exists(built) && b.server != "", "found %s and %s", built, b.server) do return
	machine := machine_before()

	s: verify.Session
	defer if s.root != "" do verify.expect(r, verify.remove_folder(s.root), "removed %s, so nothing in it still runs", s.root)
	if problem := verify.session_open(&s, b.server); problem != "" {
		verify.fail(r, "server started: %s", problem)
		return
	}
	seeded := verify.seed(r, &s)
	verify.session_close(r, &s, true)
	if seeded == nil do return
	b.root, b.library = strings.clone(s.root), strings.clone(s.library)
	defer s.root = b.root

	notice_run(b, built)
	update_run(b, built)
	verify.machine_compare(r, machine)
}

machine_before :: proc() -> verify.Machine {
	context.temp_allocator = context.allocator
	return verify.machine_snapshot()
}

install :: proc(b: ^desk.Bench, name, exe: string, keep_server := false) -> string {
	folder := verify.join(b.root, name)
	os.make_directory_all(folder)
	b.app = strings.clone(verify.join(folder, "kuraapp.exe"))
	copied := os.copy_file(b.app, exe) == nil
	if keep_server do copied &&= os.copy_file(verify.join(folder, "kura.exe"), b.server) == nil
	verify.expect(&b.report, copied, "%s: a copy of the app in %s", name, folder)
	return strings.clone(folder)
}

replace_by_rename :: proc(b: ^desk.Bench, name, path, newer: string) {
	aside := fmt.tprintf("%s.old", path)
	moved := os.rename(path, aside) == nil
	data, err := os.read_entire_file(newer, context.temp_allocator)
	padded := make([]u8, len(data) + 16, context.temp_allocator)
	copy(padded, data)
	wrote := err == nil && os.write_entire_file(path, padded) == nil
	verify.expect(&b.report, moved && wrote, "%s: renamed the running %s aside and put a newer one in its place", name, os.base(path))
}

look_at :: proc(run: ^desk.Run) {
	win.PostMessageW(run.hwnd, win.WM_ACTIVATE, win.WA_INACTIVE, 0)
	win.PostMessageW(run.hwnd, win.WM_ACTIVATE, win.WA_ACTIVE, 0)
}

press :: proc(run: ^desk.Run, in_window: [2]i32) {
	corner := desk.window_rect(run.hwnd).xy
	at := win.POINT{corner.x + in_window.x, corner.y + in_window.y}
	win.ScreenToClient(run.hwnd, &at)
	spot := win.LPARAM(int(u32(u16(i16(at.x))) | u32(u16(i16(at.y))) << 16))
	win.PostMessageW(run.hwnd, win.WM_MOUSEMOVE, 0, spot)
	win.PostMessageW(run.hwnd, win.WM_LBUTTONDOWN, 1, spot)
	win.PostMessageW(run.hwnd, win.WM_LBUTTONUP, 0, spot)
}

check_for_updates :: proc(run: ^desk.Run) {
	win.PostMessageW(run.hwnd, win.WM_ACTIVATE, win.WA_ACTIVE, 0)
	press(run, MENU_BUTTON)
	time.sleep(300 * time.Millisecond)
	press(run, CHECK_FOR_UPDATES)
}

wait_for_text :: proc(run: ^desk.Run, wanted: string, count := 1, limit := 15 * time.Second) -> bool {
	started := time.tick_now()
	for time.tick_since(started) < limit {
		if strings.count(desk.log_text(run), wanted) >= count do return true
		time.sleep(20 * time.Millisecond)
	}
	return false
}

line_with :: proc(run: ^desk.Run, wanted: string, last := true) -> string {
	text := desk.log_text(run)
	at := last ? strings.last_index(text, wanted) : strings.index(text, wanted)
	if at < 0 do return "<missing>"
	from := strings.last_index_byte(text[:at], '\n') + 1
	to := strings.index_byte(text[at:], '\n')
	return strings.trim_space(to < 0 ? text[from:] : text[from:at + to])
}

expect_relaunch :: proc(b: ^desk.Bench, run: ^desk.Run, old_servers: []u32) -> (next: Next, ok: bool) {
	r := &b.report
	ended := win.WaitForSingleObject(run.child.process, EXIT_WAIT_MS) == win.WAIT_OBJECT_0
	code: win.DWORD
	win.GetExitCodeProcess(run.child.process, &code)
	verify.expect(r, ended && code == 0, "%s: the old app left with %d", run.name, code)
	for pid in old_servers do verify.expect(r, !verify.process_alive(pid, SERVER_GONE_MS), "%s: its kura.exe %d is gone", run.name, pid)
	followers := desk.children_of(run.child.pid)
	if !verify.expect(r, len(followers) == 1, "%s: one new app took over: %v", run.name, followers) do return
	verify.expect(r, wait_for_text(run, "resumed from {"), "%s: it was started with --resume: %s", run.name, line_with(run, "resumed from"))
	next.run = run^
	next.run.child = {
		pid     = followers[0],
		process = win.OpenProcess(win.SYNCHRONIZE | win.PROCESS_QUERY_LIMITED_INFORMATION, false, followers[0]),
	}
	next.run.name = fmt.aprintf("%s, relaunched", run.name)
	next.run.hwnd = nil
	resumed := strings.index(desk.log_text(run), "resumed from")
	started := time.tick_now()
	for time.tick_since(started) < desk.WINDOW_TIMEOUT && !strings.contains(desk.log_text(run)[resumed:], ": frame ") && verify.process_alive(next.run.child.pid) do time.sleep(20 * time.Millisecond)
	next.run.hwnd = desk.window_of(next.run.child.pid)
	if !verify.expect(r, next.run.hwnd != nil, "%s: its window presented a frame", next.run.name) do return
	verify.expect(r, desk.is_off_screen(next.run.hwnd), "%s: its window is off-screen at %v", next.run.name, desk.window_rect(next.run.hwnd))
	desk.quiet(b, &next.run)
	next.servers = kept_pids(desk.children_of(next.run.child.pid))
	return next, true
}

is_server :: proc(pid: u32) -> bool {
	process := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	defer win.CloseHandle(process)
	path: [win.MAX_PATH]u16
	length := u32(len(path))
	if !QueryFullProcessImageNameW(process, 0, &path[0], &length) do return false
	name, _ := win.utf16_to_utf8(path[:length], context.temp_allocator)
	return strings.has_suffix(strings.to_lower(name, context.temp_allocator), "\\kura.exe")
}

process_times :: proc(process: win.HANDLE) -> (created, exited: i64) {
	made, ended, kernel, user: win.FILETIME
	win.GetProcessTimes(process, &made, &ended, &kernel, &user)
	return i64(made.dwHighDateTime) << 32 | i64(made.dwLowDateTime), i64(ended.dwHighDateTime) << 32 | i64(ended.dwLowDateTime)
}

complaints_in :: proc(run: ^desk.Run) -> (count: int) {
	for line in strings.split_lines(desk.log_text(run), context.temp_allocator) {
		if strings.contains(line, "Warning: vulkan") && strings.contains(line, "{VALIDATION") || strings.contains(line, "Error: vulkan") do count += 1
	}
	return
}

kept_pids :: proc(pids: []u32) -> []u32 {
	kept := make([]u32, len(pids))
	copy(kept, pids)
	return kept
}

finish :: proc(b: ^desk.Bench, run: ^desk.Run, next: ^Next) {
	win.PostMessageW(next.run.hwnd, win.WM_CLOSE, 0, 0)
	ended := win.WaitForSingleObject(next.run.child.process, EXIT_WAIT_MS) == win.WAIT_OBJECT_0
	code: win.DWORD
	win.GetExitCodeProcess(next.run.child.process, &code)
	verify.expect(&b.report, ended && code == 0, "%s: closing its window ended it with %d", next.run.name, code)
	for pid in next.servers do verify.expect(&b.report, !verify.process_alive(pid, SERVER_GONE_MS), "%s: its kura.exe %d is gone", next.run.name, pid)
	verify.expect(&b.report, complaints_in(run) == 0, "%s: %d validation messages in its log", run.name, complaints_in(run))
	win.CloseHandle(next.run.child.process)
	if run.thread != nil do win.CloseHandle(run.thread)
	sys.job_release(&run.child)
	free_all(context.temp_allocator)
}

abandon :: proc(run: ^desk.Run) {
	sys.job_release(&run.child)
	time.sleep(500 * time.Millisecond)
}

start :: proc(b: ^desk.Bench, name: string, extra: ..string) -> (run: desk.Run, servers: []u32, ok: bool) {
	run = desk.app_start(b, name, name, ..extra) or_return
	if !desk.app_window(b, &run) {
		abandon(&run)
		return
	}
	servers = kept_pids(desk.children_of(run.child.pid))
	for pid in servers {
		if is_server(pid) do server_of_run = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	}
	return run, servers, true
}

notice_run :: proc(b: ^desk.Bench, built: string) {
	r := &b.report
	folder := install(b, "notice", built, keep_server = true)
	run, servers, ok := start(b, "notice", "KURA_BIN=")
	if !ok do return
	desk.expect_words(b, &run, "Smiley sticker", "notice.png")
	look_at(&run)
	time.sleep(500 * time.Millisecond)
	verify.expect(r, !strings.contains(desk.log_text(&run), "checked Kura's files"), "notice: coming back at once does not look at the files again")
	replace_by_rename(b, "notice", verify.join(folder, "kura.exe"), b.server)
	check_for_updates(&run)
	verify.expect(r, wait_for_text(&run, "replaced: true"), "notice: Check for Updates finds the new kura.exe: %s", line_with(&run, "replaced:"))
	time.sleep(time.Second)
	verify.expect(r, verify.process_alive(run.child.pid), "notice: the app waits for Relaunch while its window is shown")
	win.PostMessageW(run.hwnd, win.WM_CLOSE, 0, 0)
	desk.expect_exit(b, &run, 0, servers)
}

update_run :: proc(b: ^desk.Bench, built: string) {
	r := &b.report
	folder := install(b, "update", os.args[0], keep_server = true)
	os.make_directory_all(verify.join(b.root, "update"))
	_ = os.write_entire_file(verify.join(b.root, "update", "settings.ini"), "restore_window_position = false\n")
	run, servers, ok := start(b, "update", "KURA_BIN=", fmt.tprintf("%s=1", HOST_VARIABLE))
	if !ok do return
	verify.expect(r, wait_for_text(&run, "host: ", 1), "update: %s", line_with(&run, "host:"))
	before := desk.window_rect(run.hwnd)
	win.SetWindowPos(run.hwnd, nil, 0, 0, before.z - desk.WIDER, before.w, win.SWP_NOMOVE | win.SWP_NOZORDER | win.SWP_NOACTIVATE)
	time.sleep(300 * time.Millisecond)
	replace_by_rename(b, "update", verify.join(folder, "kuraapp.exe"), built)
	look_at(&run)
	verify.expect(r, wait_for_text(&run, "pressing it"), "update: %s", line_with(&run, "pressing it"))
	next, relaunched := expect_relaunch(b, &run, servers)
	if !relaunched {
		abandon(&run)
		return
	}
	chosen := line_with(&run, "host:", last = false)
	open, close := strings.last_index_byte(chosen, '('), strings.last_index_byte(chosen, ')')
	hash := open >= 0 && close > open ? chosen[open + 1:close] : "?"
	resumed := line_with(&run, "resumed from")
	verify.expect(r, strings.contains(resumed, hash) && strings.contains(resumed, `"` + HOST_SEARCH + `"`), "update: the new app got the search and the chosen image")
	verify.expect(r, desk.window_rect(next.run.hwnd).z == before.z - desk.WIDER, "update: the new window kept its width of %d, though Restore Window Position is off", desk.window_rect(next.run.hwnd).z)
	verify.expect(r, len(next.servers) == 1, "update: the new app runs its own kura.exe %v", next.servers)
	created, _ := process_times(next.run.child.process)
	_, released := process_times(server_of_run)
	verify.expect(r, released != 0 && released <= created, "update: the old kura.exe had ended %.1f ms before the new app was created", f64(created - released) / 10_000)
	log := desk.log_text(&run)
	verify.expect(r, !strings.contains(log[strings.index(log, "resumed from"):], "host:"), "update: the app that came back is the one put in its place")
	desk.expect_words(b, &next.run, "4 of 12", "update.png")
	finish(b, &run, &next)
}
