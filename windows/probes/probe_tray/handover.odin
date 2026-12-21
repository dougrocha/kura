#+build windows
package probe_tray

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "../../src/app"
import "../../src/model"
import "../../src/shell"
import "../../src/sys"
import "../../tools/verify"
import launch_gate "../../tools/verify/launch"

LINK :: "kura://pair?address=127.0.0.1:9&key=TxqcAr530fBLOlVmd4iZqrvM3e7_ABEiM0RVZneImaoAESIzRFVmd4iZqrvM3e7_"

EXIT_TIMEOUT_MS :: 20_000

Bench :: struct {
	r:       ^verify.Report,
	exe:     string,
	server:  string,
	root:    string,
	keys:    shell.Startup_Keys,
	key:     string,
	out:     string,
}

Run :: struct {
	name:  string,
	child: sys.job_Process,
	log:   string,
}

handover_checks :: proc(r: ^verify.Report, key: string) {
	b := Bench {
		r      = r,
		exe    = strings.clone(verify.join(verify.windows_root(), "build", "kuraapp.exe")),
		server = strings.clone(verify.server_binary()),
		key    = key,
		keys   = shell.startup_keys_under(key),
		out    = strings.clone(verify.join(verify.windows_root(), "build", "probe_tray")),
	}
	b.exe, _ = strings.replace_all(b.exe, "/", "\\")
	if !verify.expect(r, os.exists(b.exe) && b.server != "", "found %s and %s", b.exe, b.server) do return
	os.make_directory_all(b.out)
	machine := verify.machine_snapshot()
	root, err := os.make_directory_temp("", "kura-tray-*", context.allocator)
	if !verify.expect(r, err == nil, "made %s", root) do return
	b.root = root
	os.make_directory_all(verify.join(root, "app"))
	_ = os.write_entire_file(verify.join(root, "app", "settings.ini"), "version = 1\nstart_with_windows = true\n")
	_ = os.write_entire_file(verify.join(root, "config.toml"), verify.CONFIG_TOML)

	second_launch(&b)
	racing_launches(&b)
	resumed_launch(&b)
	hidden_start(&b)

	verify.expect(r, verify.remove_folder(root), "removed %s", root)
	verify.machine_compare(r, machine)
}

environment :: proc(b: ^Bench, state: string) -> []string {
	env := make([dynamic]string, context.temp_allocator)
	temp := verify.join(b.root, "temp")
	os.make_directory_all(temp)
	append(&env, fmt.tprintf("KURA_BIN=%s", b.server), fmt.tprintf("KURA_LIBRARY=%s", verify.join(b.root, "library")))
	append(&env, fmt.tprintf("KURA_STATE=%s", verify.join(b.root, "state")), fmt.tprintf("KURA_CONFIG=%s", verify.join(b.root, "config.toml")))
	append(&env, fmt.tprintf("KURA_APP_STATE=%s", verify.join(b.root, state)), fmt.tprintf("%s=%s", app.REGISTRY_VARIABLE, b.key))
	append(&env, "KURA_SYNC_BIND=127.0.0.1:0", "KURA_URL=", fmt.tprintf("TEMP=%s", temp), fmt.tprintf("TMP=%s", temp))
	return env[:]
}

launch :: proc(b: ^Bench, name: string, arguments: []string, state := "app") -> (run: Run) {
	run.name = name
	run.log = strings.clone(verify.join(b.out, fmt.tprintf("%s.log", name)))
	problem: string
	run.child, problem = spawn_app(b.exe, arguments, environment(b, state), run.log)
	verify.expect(b.r, problem == "", "%s: started kuraapp.exe %s (pid %d)%s", name, strings.join(arguments, " ", context.temp_allocator), run.child.pid, problem)
	return
}

log_of :: proc(run: ^Run) -> string {
	data, _ := os.read_entire_file(run.log, context.temp_allocator)
	return string(data)
}

logged :: proc(run: ^Run, wanted: string, timeout := 20 * time.Second) -> bool {
	started := time.tick_now()
	for time.tick_since(started) < timeout {
		if strings.contains(log_of(run), wanted) do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

exited :: proc(run: ^Run, timeout: u32 = EXIT_TIMEOUT_MS) -> (code: u32, ok: bool) {
	ok = win.WaitForSingleObject(run.child.process, timeout) == win.WAIT_OBJECT_0
	win.GetExitCodeProcess(run.child.process, &code)
	return
}

close_window :: proc(b: ^Bench, run: ^Run) {
	hwnd := window_of(run.child.pid, "veil_platform_window", app.TITLE)
	win.PostMessageW(hwnd, win.WM_CLOSE, 0, 0)
	code, ok := exited(run)
	verify.expect(b.r, ok && code == 0, "%s: closed with %d", run.name, code)
	sys.job_release(&run.child)
}

Search :: struct {
	pid:   u32,
	class: string,
	title: string,
	found: win.HWND,
}

window_of :: proc(pid: u32, class: string, title := "") -> win.HWND {
	search := Search {
		pid   = pid,
		class = class,
		title = title,
	}
	win.EnumWindows(proc "system" (hwnd: win.HWND, data: win.LPARAM) -> win.BOOL {
		search := (^Search)(rawptr(uintptr(data)))
		owner: win.DWORD
		win.GetWindowThreadProcessId(hwnd, &owner)
		if owner != search.pid do return true
		class: [64]u16
		length := int(win.GetClassNameW(hwnd, &class[0], len(class)))
		if length != len(search.class) do return true
		for i in 0 ..< length do if class[i] != u16(search.class[i]) do return true
		title: [64]u16
		titled := int(win.GetWindowTextW(hwnd, &title[0], len(title)))
		if search.title != "" && titled != len(search.title) do return true
		for letter, i in search.title do if title[i] != u16(letter) do return true
		search.found = hwnd
		return false
	}, win.LPARAM(uintptr(&search)))
	return search.found
}

expect_quiet :: proc(b: ^Bench, name: string, pid: u32) {
	foreground: win.DWORD
	win.GetWindowThreadProcessId(win.GetForegroundWindow(), &foreground)
	verify.expect(b.r, foreground != pid, "%s: never took the foreground", name)
}

second_launch :: proc(b: ^Bench) {
	first := launch(b, "first", {"--windowed"})
	verify.expect(b.r, logged(&first, ": frame 1:"), "first: drew its first frame")
	verify.expect(b.r, window_of(first.child.pid, shell.TRAY_CLASS) == nil, "first: a --windowed run makes no tray icon")
	run_value, _ := shell.registry_read(b.keys.run, "Kura")
	verify.expect(b.r, run_value == shell.autostart_command(b.exe), "first: start_with_windows = true wrote %s", run_value)
	command, _ := shell.registry_read(strings.concatenate({b.keys.scheme, `\shell\open\command`}, context.temp_allocator), "")
	verify.expect(b.r, command == shell.link_command(b.exe), "first: kura:// opens %s", command)

	started := time.tick_now()
	second := launch(b, "second", {"--windowed", "--link", LINK, "--harness", "ignored"})
	code, ended := exited(&second)
	verify.expect(b.r, ended && code == 0, "second: handed over and exited with %d after %.0f ms", code, time.duration_milliseconds(time.tick_since(started)))
	verify.expect(b.r, !strings.contains(log_of(&second), "frame"), "second: never drew")
	verify.expect(b.r, logged(&first, "another launch asked: show true, 1 links"), "first: was asked to show itself and given the link")

	quiet := launch(b, "quiet", {"--windowed", "--tray"})
	code, ended = exited(&quiet)
	verify.expect(b.r, ended && code == 0 && logged(&first, "another launch asked: show false, 0 links"), "quiet: a second --tray launch leaves the first where it is")

	apart := launch(b, "apart", {"--windowed"}, "other")
	verify.expect(b.r, logged(&apart, ": frame 1:"), "apart: another state folder runs its own app")
	expect_quiet(b, "first", first.child.pid)
	close_window(b, &apart)
	close_window(b, &first)
	sys.job_release(&second.child)
	sys.job_release(&quiet.child)
}

racing_launches :: proc(b: ^Bench) {
	runs: [4]Run
	names := [4]string{"race-1", "race-2", "race-3", "race-4"}
	for &run, i in runs do run = launch(b, names[i], {"--windowed"})
	time.sleep(4 * time.Second)
	alive, winner := 0, -1
	for &run, i in runs {
		if verify.process_alive(run.child.pid) {
			alive += 1
			winner = i
			continue
		}
		code, _ := exited(&run, 0)
		verify.expect(b.r, code == 0, "%s: gave way with %d", run.name, code)
		sys.job_release(&run.child)
	}
	if !verify.expect(b.r, alive == 1, "%d of 4 simultaneous launches stayed", alive) do return
	verify.expect(b.r, logged(&runs[winner], ": frame 1:"), "%s: runs", runs[winner].name)
	win.TerminateProcess(runs[winner].child.process, 9)
	exited(&runs[winner])
	after := launch(b, "after", {"--windowed"})
	verify.expect(b.r, logged(&after, ": frame 1:"), "after: a killed app does not lock the next one out")
	close_window(b, &after)
	sys.job_release(&runs[winner].child)
}

resumed_launch :: proc(b: ^Bench) {
	old := launch(b, "old", {"--windowed"})
	verify.expect(b.r, logged(&old, ": frame 1:"), "old: runs")
	resumed := launch(b, "resumed", {"--windowed", "--resume"})
	time.sleep(700 * time.Millisecond)
	verify.expect(b.r, verify.process_alive(resumed.child.pid) && !strings.contains(log_of(&resumed), "frame"), "resumed: waits for the app it replaces")
	close_window(b, &old)
	verify.expect(b.r, logged(&resumed, ": frame 1:"), "resumed: takes over once the old one is gone")
	close_window(b, &resumed)
}

Inner :: struct {
	bench:   ^Bench,
	state:   ^app.App,
	done:    sync.Sema,
	menus:   int,
	calls:   [win.NIM_SETVERSION + 1]int,
	pick:    shell.Tray_Event,
}

inner: Inner

hidden_start :: proc(b: ^Bench) {
	env := environment(b, "app")
	refused := verify.app_refusal(b.exe, env)
	if !verify.expect(b.r, refused == "", "hidden: its server may start%s", refused) do return
	os.set_env(launch_gate.LOOPBACK_VARIABLE, "1")
	for entry in env {
		cut := strings.index_byte(entry, '=')
		os.set_env(entry[:cut], entry[cut + 1:])
	}
	inner.bench = b
	inner.state = new(app.App)
	inner.state.options = {
		windowed = true,
		tray     = true,
	}
	inner.state.tray_shell = {
		notify = proc(message: u32, data: ^win.NOTIFYICONDATAW) -> bool {
			sync.atomic_add(&inner.calls[message], 1)
			return true
		},
		choose = proc(owner: win.HWND, entries: []shell.Tray_Entry, at: [2]i32, dark: bool) -> shell.Tray_Event {
			return inner.pick
		},
	}
	hand := thread.create_and_start(hidden_script)
	defer thread.destroy(hand)
	log, _ := os.create(verify.join(b.out, "hidden.log"))
	console := os.stderr
	os.stderr = log
	code := app.start(inner.state)
	os.stderr = console
	os.close(log)
	thread.join(hand)
	verify.expect(b.r, code == 0, "hidden: Quit in the tray menu ended the app with %d", code)
	verify.expect(b.r, inner.calls[win.NIM_ADD] == 1 && inner.calls[win.NIM_DELETE] == 1, "hidden: one icon was added and removed")
	verify.expect(b.r, inner.state.instance.mutex == nil, "hidden: the next launch can start")
}

wait_for :: proc(done: proc(state: ^app.App) -> bool, timeout := 20 * time.Second) -> bool {
	started := time.tick_now()
	for time.tick_since(started) < timeout {
		if done(inner.state) do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

hidden_script :: proc() {
	b, state := inner.bench, inner.state
	shown :: proc(state: ^app.App) -> bool {
		w := state.hosts[.Main].window
		return w != nil && sync.atomic_load(&w.visible) && win.IsWindowVisible(win.HWND(w.hwnd))
	}
	hidden :: proc(state: ^app.App) -> bool {return !shown(state)}

	verify.expect(b.r, wait_for(proc(state: ^app.App) -> bool {_, ready := state.model.library.connection.(model.Ready); return ready}), "hidden: --tray started and reached its server")
	time.sleep(300 * time.Millisecond)
	verify.expect(b.r, state.tray_visible && !shown(state) && state.stats.frames == 0, "hidden: its window stayed hidden behind the tray icon, %d frames", state.stats.frames)

	second := launch(b, "opened", {"--windowed", "--link", LINK})
	code, ended := exited(&second)
	verify.expect(b.r, ended && code == 0, "opened: a real second launch handed over and exited with %d", code)
	verify.expect(b.r, wait_for(shown), "hidden: the second launch brought the window out")
	verify.expect(b.r, wait_for(proc(state: ^app.App) -> bool {return state.model.devices.join.phase == .Asking}), "hidden: its kura:// link asks before pairing")
	verify.expect(b.r, state.model.devices.join.target == LINK, "hidden: with the link %s", state.model.devices.join.target)

	tray := state.tray.hwnd
	win.PostMessageW(tray, shell.TRAY_CALLBACK, 0, win.NIN_SELECT)
	verify.expect(b.r, wait_for(hidden), "hidden: a click on the icon hides the window")
	time.sleep(700 * time.Millisecond)
	win.PostMessageW(tray, shell.TRAY_CALLBACK, 0, win.NIN_SELECT)
	verify.expect(b.r, wait_for(shown), "hidden: another click shows it")
	win.PostMessageW(win.HWND(state.hosts[.Main].window.hwnd), win.WM_CLOSE, 0, 0)
	verify.expect(b.r, wait_for(hidden) && !state.quit, "hidden: closing the window minimizes to the tray")

	inner.pick = .Start_With_Windows
	win.PostMessageW(tray, shell.TRAY_CALLBACK, 0, win.WM_CONTEXTMENU)
	verify.expect(b.r, wait_for(proc(state: ^app.App) -> bool {_, found := shell.registry_read(inner.bench.keys.run, "Kura"); return !found}, 5 * time.Second), "hidden: unticking Start with Windows removed the Run value")
	win.PostMessageW(tray, shell.TRAY_CALLBACK, 0, win.WM_CONTEXTMENU)
	verify.expect(b.r, wait_for(proc(state: ^app.App) -> bool {_, found := shell.registry_read(inner.bench.keys.run, "Kura"); return found}, 5 * time.Second), "hidden: ticking it wrote the value back")
	off := [12]u8{0 = 3}
	win.RegSetKeyValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(b.keys.approved, context.temp_allocator), win.L("Kura"), win.REG_BINARY, &off, size_of(off))
	verify.expect(b.r, !app.tray_state(state).start_with_windows && !state.model.settings.start_with_windows, "hidden: Task Manager's off switch turns Start with Windows off")
	win.PostMessageW(tray, shell.TRAY_CALLBACK, 0, win.WM_CONTEXTMENU)
	verify.expect(b.r, wait_for(proc(state: ^app.App) -> bool {return shell.autostart_works(inner.bench.keys)}, 5 * time.Second), "hidden: ticking it again wins over Task Manager's switch")
	expect_quiet(b, "hidden", win.GetCurrentProcessId())
	inner.pick = .Quit
	win.PostMessageW(tray, shell.TRAY_CALLBACK, 0, win.WM_CONTEXTMENU)
	sys.job_release(&second.child)
}
