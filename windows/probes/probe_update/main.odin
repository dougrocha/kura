package probe_update

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "../../src/app"
import "../../src/setup"
import "../../src/shell"
import "../../src/updates"
import shop "../../src/updates/tests"
import "../../tools/verify"
import desk "../probe_app"
import installs "../probe_install"
import again "../probe_relaunch"

HOST_VARIABLE :: "KURA_PROBE_UPDATE"

OLD_BUILD :: 1

NEW_BUILD :: 2

WATCHDOG :: 60 * time.Second

main :: proc() {
	if given := os.get_env(HOST_VARIABLE, context.temp_allocator); given != "" do os.exit(host_main(given))
	desk.SetErrorMode(desk.NO_CRASH_DIALOGS)
	desk.SetPriorityClass(win.GetCurrentProcess(), win.BELOW_NORMAL_PRIORITY_CLASS)
	thread.create_and_start(proc() {
		time.sleep(WATCHDOG)
		fmt.println("FAIL  the probe did not finish in time")
		os.exit(3)
	})
	b: installs.Bed
	installs.bed_with(&b, "probe_update", update_run)
	os.exit(verify.summary(&b.report) ? 0 : 1)
}

host_main :: proc(given: string) -> int {
	parts := strings.split(given, "|")
	port, _ := strconv.parse_int(parts[0], 10)
	place, _ := setup.place_given(parts[1], parts[2], parts[3])
	host := new(app.App)
	host.options.windowed = true
	host.options.updates = {
		build = OLD_BUILD,
		feed = {host = "127.0.0.1", port = u16(port), folder = "/preview/"},
		place = {strings.clone(place.folder), strings.clone(place.start_menu), strings.clone(place.registry)},
	}
	return app.start(host)
}

update_run :: proc(b: ^installs.Bed, release: string) {
	r := &b.report
	old := installs.lay_out(b, release, "old", 0, app = os.args[0])
	new := installs.lay_out(b, release, "new", 0)
	installs.install_step(b, old, "old build")

	download, err := os.read_entire_file(verify.join(new, setup.SETUP_EXE), context.allocator)
	server: shop.Shop
	feed, opened := shop.shop_open(&server, updates.manifest_of(NEW_BUILD, "abc123", download, context.allocator), download)
	if !verify.expect(r, err == nil && opened, "build %d is offered on 127.0.0.1:%d", NEW_BUILD, feed.port) do return
	defer shop.shop_close(&server)

	env := []string {
		"KURA_BIN=",
		fmt.tprintf("%s=%s", app.REGISTRY_VARIABLE, b.place.registry),
		fmt.tprintf("%s=%d|%s|%s|%s", HOST_VARIABLE, feed.port, b.place.folder, b.place.start_menu, b.place.registry),
	}
	run, started := desk.app_start(&b.desk, "updating", "app", ..env)
	if !started || !desk.app_window(&b.desk, &run) do return
	verify.expect(r, again.wait_for_text(&run, "replaced: true, online"), "the app found and installed the new build by itself: %s", again.line_with(&run, "replaced:"))
	servers := make([dynamic]u32)
	for pid in desk.children_of(run.child.pid) do if again.is_server(pid) do append(&servers, pid)
	if verify.expect(r, len(servers) == 1, "the app runs one server: %v", servers) do verify.check_loopback_only(r, servers[0])
	for file in setup.FILES {
		same := installs.digest_file(verify.join(new, file)) == installs.digest_file(verify.join(b.place.folder, file))
		verify.expect(r, same, "%s is the one from the new build", file)
	}
	verify.expect(r, downloads_left(b) == 0, "the download was cleared away")

	desk.expect_words(&b.desk, &run, "Kura was updated", "updated.png")
	again.press(&run, installs.RELAUNCH_BUTTON)
	next, relaunched := again.expect_relaunch(&b.desk, &run, servers[:])
	if !relaunched {
		again.abandon(&run)
		return
	}
	desk.expect_words(&b.desk, &next.run, "12 images", "relaunched.png")

	_, installed_apps := setup.place_keys(b.place)
	command, _ := shell.registry_read(installed_apps, "QuietUninstallString")
	code, output := installs.run_line(b, command)
	verify.expect(r, code == 0, "uninstall left with %d: %s", code, output)
	installs.expect_closed(b, &run, &next)
	installs.expect_gone(b)
}

downloads_left :: proc(b: ^installs.Bed) -> (count: int) {
	entries, _ := os.read_all_directory_by_path(b.temp, context.temp_allocator)
	for entry in entries do if strings.has_prefix(entry.name, "kura-update-") do count += 1
	return
}
