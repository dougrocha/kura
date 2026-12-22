package probe_install

import "core:crypto/hash"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "../../src/app"
import "../../src/setup"
import "../../src/shell"
import "../../src/sys"
import "../../tools/verify"
import desk "../probe_app"
import again "../probe_relaunch"
import reg "../probe_tray"

RELAUNCH_BUTTON :: [2]i32{602, 20}

WATCHDOG :: 60 * time.Second

STEP_TIMEOUT_MS :: 60_000

TIDY_PATIENCE :: 15 * time.Second

Bed :: struct {
	using desk: desk.Bench,
	place:      setup.Place,
	setup:      string,
	temp:       string,
}

main :: proc() {
	desk.SetErrorMode(desk.NO_CRASH_DIALOGS)
	desk.SetPriorityClass(win.GetCurrentProcess(), win.BELOW_NORMAL_PRIORITY_CLASS)
	thread.create_and_start(proc() {
		time.sleep(WATCHDOG)
		fmt.println("FAIL  the probe did not finish in time")
		os.exit(3)
	})
	b: Bed
	bed_run(&b)
	os.exit(verify.summary(&b.report) ? 0 : 1)
}

bed_run :: proc(b: ^Bed) {
	bed_with(b, "probe_install", proc(b: ^Bed, release: string) {
		one := lay_out(b, release, "release 1", 0)
		two := lay_out(b, release, "release 2", 16)
		install_step(b, one, "first install")
		open_app_cycle(b, two)
		closed_cycle(b, one)
	})
}

bed_with :: proc(b: ^Bed, name: string, steps: proc(b: ^Bed, release: string)) {
	r := &b.report
	release := strings.clone(verify.join(verify.windows_root(), "build", "release"))
	b.server = strings.clone(verify.server_binary())
	b.out = strings.clone(verify.join(verify.windows_root(), "build", name))
	os.make_directory_all(b.out)
	if !verify.expect(r, os.exists(verify.join(release, setup.UNINSTALL_EXE)) && b.server != "", "found the release in %s and %s", release, b.server) do return
	real := real_place()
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
	b.temp = strings.clone(verify.join(b.root, "temp"))
	os.make_directory_all(b.temp)

	key := fmt.aprintf(`%s\%s-%d`, reg.TEST_ROOT, name, os.get_pid())
	place, given := setup.place_given(verify.join(b.root, "Küra 蔵 (test)", "Programs", "Kura"), verify.join(b.root, "Küra 蔵 (test)", "Start Menu"), key)
	if !verify.expect(r, given, "the test place is %s and HKCU\\%s", place.folder, key) do return
	b.place = {strings.clone(place.folder), strings.clone(place.start_menu), strings.clone(place.registry)}
	defer reg.remove_test_root(r, key)

	b.app = strings.clone(setup.join(b.place.folder, setup.APP_EXE))
	steps(b, release)
	verify.expect(r, real_place() == real, "the user's Programs folder, Start menu and registry are as they were")
	verify.machine_compare(r, machine)
}

real_place :: proc() -> string {
	place, _ := setup.place_default()
	keys := reg.real_registry(context.temp_allocator)
	return fmt.aprintf("%v %v %s %s %s %s", os.exists(place.folder), os.exists(setup.join(place.start_menu, setup.SHORTCUT)), reg.key_text(setup.INSTALLED_APPS), keys.run, keys.approved, keys.scheme)
}

lay_out :: proc(b: ^Bed, release, name: string, padding: int, app := "") -> string {
	folder := verify.join(b.root, name)
	os.make_directory_all(folder)
	data, err := os.read_entire_file(app != "" ? app : verify.join(release, setup.APP_EXE), context.temp_allocator)
	padded := make([]u8, len(data) + padding, context.temp_allocator)
	copy(padded, data)
	ok := err == nil && os.write_entire_file(verify.join(folder, setup.APP_EXE), padded) == nil
	ok &&= os.copy_file(verify.join(folder, setup.SERVER_EXE), b.server) == nil
	ok &&= os.copy_file(verify.join(folder, setup.UNINSTALL_EXE), verify.join(release, setup.UNINSTALL_EXE)) == nil
	payload, read := setup.payload_from(folder, context.temp_allocator)
	ok &&= read && setup.payload_pack(payload, verify.join(folder, setup.SETUP_EXE))
	verify.expect(&b.report, ok, "%s: one setup file with the release app and uninstaller, and the server that was checked for open ports", name)
	return strings.clone(folder)
}

run_line :: proc(b: ^Bed, line: string) -> (code: u32, output: string) {
	log := verify.join(b.out, "setup.log")
	inheritable := win.SECURITY_ATTRIBUTES {
		nLength        = size_of(win.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	file := win.CreateFileW(win.utf8_to_wstring(log, context.temp_allocator), win.GENERIC_WRITE, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE, &inheritable, win.CREATE_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
	os.set_env("TEMP", b.temp)
	os.set_env("TMP", b.temp)
	startup := win.STARTUPINFOW {
		cb         = size_of(win.STARTUPINFOW),
		dwFlags    = win.STARTF_USESTDHANDLES,
		hStdOutput = file,
		hStdError  = file,
	}
	created: win.PROCESS_INFORMATION
	started := win.CreateProcessW(nil, win.utf8_to_wstring(line, context.temp_allocator), nil, nil, true, 0, nil, nil, &startup, &created)
	win.CloseHandle(file)
	if !verify.expect(&b.report, bool(started), "ran %s", line) do return 99, ""
	win.WaitForSingleObject(created.hProcess, STEP_TIMEOUT_MS)
	win.GetExitCodeProcess(created.hProcess, &code)
	win.CloseHandle(created.hThread)
	win.CloseHandle(created.hProcess)
	data, _ := os.read_entire_file(log, context.temp_allocator)
	return code, strings.trim_space(string(data))
}

install_step :: proc(b: ^Bed, source, name: string) {
	r := &b.report
	line := fmt.tprintf(`"%s" --quiet --folder "%s" --start-menu "%s" --registry "%s"`, setup.join(source, setup.SETUP_EXE), b.place.folder, b.place.start_menu, b.place.registry)
	code, output := run_line(b, line)
	verify.expect(r, code == 0, "%s: setup left with %d: %s", name, code, output)
	for file in setup.FILES {
		same := digest_file(verify.join(source, file)) == digest_file(verify.join(b.place.folder, file))
		verify.expect(r, same, "%s: %s is the one from %s", name, file, source)
	}
	target, icon := read_shortcut(setup.join(b.place.start_menu, setup.SHORTCUT))
	app_exe := setup.join(b.place.folder, setup.APP_EXE)
	verify.expect(r, target == app_exe && icon == app_exe, "%s: the Start menu shortcut opens %s and shows its icon", name, target)
	_, key := setup.place_keys(b.place)
	for value in ([?]string{"DisplayName", "DisplayVersion", "DisplayIcon", "InstallLocation", "UninstallString", "QuietUninstallString"}) {
		text, found := shell.registry_read(key, value)
		verify.expect(r, found && text != "", "%s: Installed apps has %s = %s", name, value, text)
	}
}

read_shortcut :: proc(path: string) -> (target, icon: string) {
	win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer win.CoUninitialize()
	link, file, ok := sys.shortcut_open()
	if !ok do return
	defer link->Release()
	defer file->Release()
	if win.FAILED(file->Load(win.utf8_to_wstring(path, context.temp_allocator), 0)) do return
	name: [win.MAX_PATH]u16
	index: i32
	link->GetPath(&name[0], len(name), nil, 0)
	target, _ = win.utf16_to_utf8(name[:], context.temp_allocator)
	link->GetIconLocation(&name[0], len(name), &index)
	icon, _ = win.utf16_to_utf8(name[:], context.temp_allocator)
	return strings.trim_right(target, "\x00"), strings.trim_right(icon, "\x00")
}

digest_file :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	defer delete(data)
	if err != nil do return ""
	return fmt.tprintf("%x", hash.hash_bytes(.SHA256, data, context.temp_allocator))
}

digest_folder :: proc(folder: string) -> string {
	files := make([dynamic]string, context.temp_allocator)
	collect(folder, &files)
	slice.sort(files[:])
	b := strings.builder_make(context.temp_allocator)
	for file in files {
		fmt.sbprintln(&b, file, digest_file(file))
	}
	return strings.to_string(b)
}

collect :: proc(folder: string, out: ^[dynamic]string) {
	entries, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	for entry in entries {
		if entry.type == .Directory {
			collect(entry.fullpath, out)
		} else {
			append(out, entry.fullpath)
		}
	}
}

wait_for :: proc(run: ^desk.Run, wanted: string, limit := 30 * time.Second) -> bool {
	started := time.tick_now()
	for time.tick_since(started) < limit {
		if strings.contains(desk.log_text(run), wanted) do return true
		time.sleep(20 * time.Millisecond)
	}
	return false
}

open_app_cycle :: proc(b: ^Bed, newer: string) {
	r := &b.report
	env := []string{"KURA_BIN=", fmt.tprintf("%s=%s", app.REGISTRY_VARIABLE, b.place.registry)}
	settings := strings.clone(verify.join(b.root, "app", "settings.ini"))
	os.make_directory_all(os.dir(settings))
	_ = os.write_entire_file(settings, "restore_window_position = false\n")
	run, started := desk.app_start(&b.desk, "installed", "app", ..env)
	if !started || !desk.app_window(&b.desk, &run) do return
	desk.expect_words(&b.desk, &run, "12 images", "installed.png")
	servers := desk.the_server(&b.desk, &run)
	pictures := strings.clone(digest_folder(verify.join(b.library, "pictures")))

	install_step(b, newer, "upgrade over the open app")
	verify.expect(r, verify.process_alive(run.child.pid) && len(servers) == 1 && verify.process_alive(servers[0]), "the open app and its server went on running through the upgrade")
	aside := strings.clone(setup.join(b.place.folder, "kuraapp.exe.old1"))
	verify.expect(r, os.exists(aside), "the running exe was moved aside to %s", aside)

	again.check_for_updates(&run)
	verify.expect(r, wait_for(&run, "replaced: true"), "Check for Updates finds the new version")
	desk.expect_words(&b.desk, &run, "Kura was updated", "updated.png")
	again.press(&run, RELAUNCH_BUTTON)
	next, relaunched := again.expect_relaunch(&b.desk, &run, servers)
	if !relaunched {
		again.abandon(&run)
		return
	}
	desk.expect_words(&b.desk, &next.run, "12 images", "relaunched.png")
	again.check_for_updates(&next.run)
	verify.expect(r, gone_soon(aside), "the new app cleared away the old exe")

	startup, installed_apps := setup.place_keys(b.place)
	written := shell.autostart_set(startup, b.app, true) && shell.link_scheme_register(startup, b.app)
	verify.expect(r, written, "Start with Windows and kura:// point at the installed app")
	mine := strings.clone(setup.join(b.place.folder, "not Kura's.txt"))
	_ = os.write_entire_file(mine, "mine")

	command, _ := shell.registry_read(installed_apps, "QuietUninstallString")
	code, output := run_line(b, command)
	verify.expect(r, code == 0, "uninstall left with %d: %s", code, output)
	expect_closed(b, &run, &next)
	left, _ := os.read_all_directory_by_path(b.place.folder, context.temp_allocator)
	verify.expect(r, len(left) == 1 && os.exists(mine), "the folder holds only the file Kura didn't put there")
	os.remove(mine)
	os.remove(b.place.folder)
	expect_gone(b)
	verify.expect(r, digest_folder(verify.join(b.library, "pictures")) == pictures && strings.count(pictures, "\n") == 12, "all 12 pictures in the library are byte for byte the same")
	verify.expect(r, os.exists(settings), "%s is still there", settings)

	second := fmt.tprintf(`"%s" --uninstall --quiet --folder "%s" --start-menu "%s" --registry "%s"`, setup.join(newer, setup.SETUP_EXE), b.place.folder, b.place.start_menu, b.place.registry)
	code, output = run_line(b, second)
	verify.expect(r, code == 0 && strings.contains(output, "isn't installed"), "a second uninstall left with %d: %s", code, output)
}

gone_soon :: proc(path: string) -> bool {
	started := time.tick_now()
	for time.tick_since(started) < 5 * time.Second && os.exists(path) do time.sleep(20 * time.Millisecond)
	return !os.exists(path)
}

expect_closed :: proc(b: ^Bed, run: ^desk.Run, next: ^again.Next) {
	r := &b.report
	ended := win.WaitForSingleObject(next.run.child.process, 0) == win.WAIT_OBJECT_0
	code: win.DWORD
	win.GetExitCodeProcess(next.run.child.process, &code)
	verify.expect(r, ended && code == 0, "the open app had saved and left with %d when uninstall finished", code)
	for pid in next.servers do verify.expect(r, !verify.process_alive(pid), "its kura.exe %d is gone", pid)
	win.CloseHandle(next.run.child.process)
	sys.job_release(&run.child)
}

closed_cycle :: proc(b: ^Bed, source: string) {
	r := &b.report
	before := digest_folder(b.library)
	settings := digest_folder(verify.join(b.root, "app"))
	install_step(b, source, "install again")
	_, installed_apps := setup.place_keys(b.place)
	command, _ := shell.registry_read(installed_apps, "QuietUninstallString")
	code, output := run_line(b, command)
	verify.expect(r, code == 0, "uninstall while closed left with %d: %s", code, output)
	verify.expect(r, !os.exists(b.place.folder), "%s is gone", b.place.folder)
	expect_gone(b)
	verify.expect(r, digest_folder(b.library) == before && digest_folder(verify.join(b.root, "app")) == settings, "the library, its database and the settings are byte for byte the same")
}

expect_gone :: proc(b: ^Bed) {
	r := &b.report
	startup, installed_apps := setup.place_keys(b.place)
	verify.expect(r, !os.exists(setup.join(b.place.start_menu, setup.SHORTCUT)), "the Start menu shortcut is gone")
	verify.expect(r, !reg.key_exists(installed_apps) && !reg.key_exists(startup.scheme), "the Installed apps entry and kura:// are gone")
	_, runs := shell.registry_read(startup.run, shell.STARTUP_NAME)
	verify.expect(r, !runs, "Kura no longer starts with Windows")
	started := time.tick_now()
	for time.tick_since(started) < TIDY_PATIENCE && leftovers(b) > 0 do time.sleep(50 * time.Millisecond)
	verify.expect(r, leftovers(b) == 0, "the uninstaller left nothing in the temp folder after %.0f ms", time.duration_milliseconds(time.tick_since(started)))
}

leftovers :: proc(b: ^Bed) -> (count: int) {
	entries, _ := os.read_all_directory_by_path(b.temp, context.temp_allocator)
	for entry in entries do if strings.has_prefix(entry.name, "kura-uninstall-") do count += 1
	return
}
