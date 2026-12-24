package setup_tests

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"
import setup ".."
import "../../shell"

Bed :: struct {
	root:  string,
	place: setup.Place,
}

bed_make :: proc(t: ^testing.T, name: string) -> (b: Bed, ok: bool) {
	root, err := os.make_directory_temp("", "kura-setup-*", context.temp_allocator)
	if !testing.expect(t, err == nil && root != "") do return
	b.root = root
	registry := fmt.tprintf(`Software\Kura-Test\setup-%d-%s`, os.get_pid(), name)
	b.place, ok = setup.place_given(setup.join(root, "Küra 蔵", "Kura"), setup.join(root, "Küra 蔵", "Start"), registry)
	return b, testing.expect(t, ok)
}

bed_remove :: proc(b: Bed) {
	shell.registry_remove(b.place.registry)
	if strings.contains(b.root, "kura-setup-") do os.remove_all(b.root)
}

edition_of :: proc(name: string) -> (payload: setup.Payload) {
	for file, i in setup.FILES do payload[i] = transmute([]u8)strings.concatenate({file, " ", name}, context.temp_allocator)
	return
}

expect_edition :: proc(t: ^testing.T, b: Bed, edition: string) {
	wanted := edition_of(edition)
	for file, i in setup.FILES {
		data, err := os.read_entire_file(setup.join(b.place.folder, file), context.temp_allocator)
		testing.expectf(t, err == nil && string(data) == string(wanted[i]), "%s reads %q, not %q", file, string(data), string(wanted[i]))
	}
}

names_in :: proc(folder: string) -> int {
	entries, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	return len(entries)
}

@(test)
only_a_key_of_its_own_can_be_removed :: proc(t: ^testing.T) {
	for key in ([?]string{"", `\`, "Software", `Software\`, `Software\Classes`, `Software\\kura`, `Software\Classes\`, `Environment\a\b`}) {
		testing.expectf(t, !shell.registry_may_remove(key), "%q could be removed", key)
	}
	testing.expect(t, shell.registry_may_remove(shell.STARTUP_KEYS.scheme))
	testing.expect(t, shell.registry_may_remove(setup.INSTALLED_APPS))
}

@(test)
installing_twice_replaces_every_file_and_leaves_no_others :: proc(t: ^testing.T) {
	b, ok := bed_make(t, "twice")
	if !ok do return
	defer bed_remove(b)
	for edition in ([2]string{"one", "two"}) {
		_, problem := setup.install(edition_of(edition), b.place, "1.2.3")
		testing.expect_value(t, problem, "")
		expect_edition(t, b, edition)
		testing.expect_value(t, names_in(b.place.folder), len(setup.FILES))
	}
	_, key := setup.place_keys(b.place)
	version, _ := shell.registry_read(key, "DisplayVersion")
	testing.expect_value(t, version, "1.2.3")
	testing.expect(t, os.exists(setup.join(b.place.start_menu, "Kura.lnk")))
}

@(test)
a_file_that_cant_be_replaced_leaves_the_old_version :: proc(t: ^testing.T) {
	b, ok := bed_make(t, "locked")
	if !ok do return
	defer bed_remove(b)
	_, problem := setup.install(edition_of("one"), b.place, "1")
	testing.expect_value(t, problem, "")
	path := win.utf8_to_wstring(setup.join(b.place.folder, setup.APP_EXE), context.temp_allocator)
	held := win.CreateFileW(path, win.GENERIC_READ, win.FILE_SHARE_READ, nil, win.OPEN_EXISTING, 0, nil)
	_, problem = setup.install(edition_of("two"), b.place, "2")
	testing.expectf(t, strings.contains(problem, "The old version is still in place"), "got %q", problem)
	expect_edition(t, b, "one")
	win.CloseHandle(held)
	testing.expect_value(t, names_in(b.place.folder), len(setup.FILES))
}

@(test)
opening_kura_during_an_update_leaves_what_setup_needs_to_undo_it :: proc(t: ^testing.T) {
	b, ok := bed_make(t, "opened")
	if !ok do return
	defer bed_remove(b)
	_, problem := setup.install(edition_of("one"), b.place, "1")
	testing.expect_value(t, problem, "")
	path := win.utf8_to_wstring(setup.join(b.place.folder, setup.APP_EXE), context.temp_allocator)
	held := win.CreateFileW(path, win.GENERIC_READ, win.FILE_SHARE_READ, nil, win.OPEN_EXISTING, 0, nil)
	defer win.CloseHandle(held)
	Opening :: struct {
		server: string,
		old:    string,
		swept:  bool,
	}
	opening := Opening{server = setup.join(b.place.folder, setup.SERVER_EXE)}
	opening.old = shell.updater_displaced(opening.server, 1)
	opened := thread.create_and_start_with_poly_data(&opening, proc(o: ^Opening) {
		for _ in 0 ..< 2000 {
			if os.exists(o.old) {
				time.sleep(100 * time.Millisecond)
				shell.updater_sweep(o.server)
				o.swept = true
				return
			}
			time.sleep(time.Millisecond)
		}
	})
	_, problem = setup.install(edition_of("two"), b.place, "2")
	thread.join(opened)
	thread.destroy(opened)
	testing.expect(t, opening.swept)
	testing.expectf(t, strings.contains(problem, "The old version is still in place"), "got %q", problem)
	expect_edition(t, b, "one")
	testing.expect_value(t, names_in(b.place.folder), len(setup.FILES))
}

@(test)
half_a_release_changes_nothing :: proc(t: ^testing.T) {
	b, ok := bed_make(t, "half")
	if !ok do return
	defer bed_remove(b)
	half := edition_of("one")
	half[len(half) - 1] = nil
	_, problem := setup.install(half, b.place, "1")
	testing.expect_value(t, problem, setup.INCOMPLETE)
	testing.expect(t, !os.exists(b.place.folder))
}

@(test)
a_packed_file_comes_out_whole_or_not_at_all :: proc(t: ^testing.T) {
	data := transmute([]u8)strings.repeat("a file inside setup ", 5000, context.temp_allocator)
	small := setup.squeezed(data, context.temp_allocator)
	testing.expect(t, len(small) > 0 && len(small) < len(data) / 10)
	testing.expect(t, string(setup.expanded(small, context.temp_allocator)) == string(data))
	testing.expect(t, len(setup.expanded(small[:len(small) / 2], context.temp_allocator)) == 0)
}

@(test)
uninstalling_removes_what_was_installed_and_nothing_else :: proc(t: ^testing.T) {
	b, ok := bed_make(t, "remove")
	if !ok do return
	defer bed_remove(b)
	_, problem := setup.install(edition_of("one"), b.place, "1")
	testing.expect_value(t, problem, "")
	startup, key := setup.place_keys(b.place)
	app := setup.join(b.place.folder, setup.APP_EXE)
	testing.expect(t, shell.autostart_set(startup, app, true) && shell.link_scheme_register(startup, app))
	mine := setup.join(b.place.folder, "my picture.png")
	testing.expect(t, os.write_entire_file(mine, "mine") == nil)

	found: bool
	found, problem = setup.uninstall(b.place)
	testing.expect(t, found)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, names_in(b.place.folder), 1)
	testing.expect(t, os.exists(mine))
	testing.expect_value(t, names_in(b.place.start_menu), 0)
	for entry in ([3][2]string{{startup.run, shell.STARTUP_NAME}, {startup.scheme, ""}, {key, "DisplayName"}}) {
		_, there := shell.registry_read(entry[0], entry[1])
		testing.expectf(t, !there, "%s is still there", entry[0])
	}

	found, problem = setup.uninstall(b.place)
	testing.expect(t, !found)
	testing.expect_value(t, problem, "")
}

@(test)
a_removal_that_stops_partway_can_be_run_again :: proc(t: ^testing.T) {
	b, ok := bed_make(t, "stuck")
	if !ok do return
	defer bed_remove(b)
	_, problem := setup.install(edition_of("one"), b.place, "1")
	testing.expect_value(t, problem, "")
	path := win.utf8_to_wstring(setup.join(b.place.folder, setup.APP_EXE), context.temp_allocator)
	held := win.CreateFileW(path, win.GENERIC_READ, win.FILE_SHARE_READ, nil, win.OPEN_EXISTING, 0, nil)
	_, problem = setup.uninstall(b.place)
	testing.expectf(t, strings.contains(problem, setup.APP_EXE), "got %q", problem)
	testing.expect(t, os.exists(setup.join(b.place.folder, setup.UNINSTALL_EXE)), "nothing is left to try again with")
	_, key := setup.place_keys(b.place)
	_, listed := shell.registry_read(key, "UninstallString")
	testing.expect(t, listed)
	win.CloseHandle(held)
	_, problem = setup.uninstall(b.place)
	testing.expect_value(t, problem, "")
	testing.expect(t, !os.exists(b.place.folder))
}

@(test)
entries_of_another_copy_stay :: proc(t: ^testing.T) {
	b, ok := bed_make(t, "other")
	if !ok do return
	defer bed_remove(b)
	_, problem := setup.install(edition_of("one"), b.place, "1")
	testing.expect_value(t, problem, "")
	startup, _ := setup.place_keys(b.place)
	other := setup.join(b.root, setup.APP_EXE)
	testing.expect(t, os.write_entire_file(other, "another") == nil)
	testing.expect(t, shell.autostart_set(startup, other, true) && shell.link_scheme_register(startup, other))
	_, problem = setup.uninstall(b.place)
	testing.expect_value(t, problem, "")
	command, runs := shell.registry_read(startup.run, shell.STARTUP_NAME)
	testing.expect(t, runs && setup.command_exe(command) == other)
	_, links := shell.registry_read(startup.scheme, "")
	testing.expect(t, links)
}

@(test)
a_place_is_given_whole_and_only_under_a_key_of_its_own :: proc(t: ^testing.T) {
	refused := [?][3]string {
		{"", `C:\s`, `Software\Kura-Test\x`},
		{`C:\f`, "", `Software\Kura-Test\x`},
		{`C:\f`, `C:\s`, ""},
		{`C:\f`, `C:\s`, `Software`},
		{`C:\f`, `C:\s`, `Software\`},
		{`C:\f`, `C:\s`, `Software\Classes`},
		{`C:\f`, `C:\s`, `Software\Microsoft\Windows\CurrentVersion`},
		{`C:\f`, `C:\s`, `Environment`},
	}
	for r in refused {
		_, ok := setup.place_given(r[0], r[1], r[2])
		testing.expectf(t, !ok, "%v was let through", r)
	}
	place, ok := setup.place_given(`C:/a b/Kura/`, `C:\s\`, `Software\Kura-Test\x\`)
	testing.expect(t, ok)
	testing.expect_value(t, setup.uninstall_command(place, true), `"C:\a b\Kura\uninstall.exe" --uninstall --quiet --folder "C:\a b\Kura" --start-menu "C:\s" --registry "Software\Kura-Test\x"`)
}

@(test)
only_kuras_own_programs_are_closed :: proc(t: ^testing.T) {
	folder := `C:\Apps`
	testing.expect(t, setup.is_kura(`c:\apps\KURAAPP.exe`, folder))
	testing.expect(t, setup.is_kura(shell.updater_displaced(setup.join(folder, setup.APP_EXE), 1), folder))
	testing.expect(t, !setup.is_kura(`C:\Apps\other.exe`, folder))
	testing.expect(t, !setup.is_kura(`C:\Apps\sub\kuraapp.exe`, folder))
}
