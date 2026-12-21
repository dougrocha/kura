package shell_tests

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"
import shell ".."

@(test)
a_handover_reads_back_what_it_wrote :: proc(t: ^testing.T) {
	links := []string{"kura://pair?address=a:1&key=abc", "KURA://pair?address=ü:1&key=1"}
	given, ok := shell.handover_read(shell.handover_write({show = true, links = links}))
	testing.expect(t, ok && given.show)
	testing.expect_value(t, len(given.links), 2)
	for link, i in links do testing.expect_value(t, given.links[i], link)

	quiet, quiet_ok := shell.handover_read(shell.handover_write({}))
	testing.expect(t, quiet_ok && !quiet.show && len(quiet.links) == 0)
}

@(test)
a_handover_keeps_only_kura_links :: proc(t: ^testing.T) {
	mixed := transmute([]u8)string("\x01https://example.com\x00kura://pair?a\x00kura://a\nb\x00\xFFkura://\x00")
	given, ok := shell.handover_read(mixed)
	testing.expect(t, ok)
	testing.expect_value(t, len(given.links), 1)
	testing.expect_value(t, given.links[0], "kura://pair?a")

	_, empty := shell.handover_read({})
	testing.expect(t, !empty)
	_, unknown := shell.handover_read({7})
	testing.expect(t, !unknown)
	_, large := shell.handover_read(make([]u8, shell.HANDOVER_BYTES_MAX + 1, context.temp_allocator))
	testing.expect(t, !large)
	testing.expect(t, !shell.is_kura_link(strings.concatenate({"kura://", strings.repeat("a", shell.LINK_BYTES_MAX, context.temp_allocator)}, context.temp_allocator)))
}

@(test)
one_state_folder_has_one_name_however_it_is_spelled :: proc(t: ^testing.T) {
	name := shell.instance_name(`C:\Users\Sam\AppData\Roaming\Kura`)
	testing.expect_value(t, shell.instance_name(`c:/users/sam/appdata/roaming/kura/`), name)
	testing.expect(t, shell.instance_name(`C:\Users\Sam\AppData\Roaming\Kura2`) != name)
}

@(test)
startup_commands_quote_the_program :: proc(t: ^testing.T) {
	exe := `C:\Program Files\Kura\kuraapp.exe`
	testing.expect_value(t, shell.autostart_command(exe), `"C:\Program Files\Kura\kuraapp.exe" --tray`)
	testing.expect_value(t, shell.link_command(exe), `"C:\Program Files\Kura\kuraapp.exe" --link "%1"`)
}

@(test)
the_off_switch_in_task_manager_counts :: proc(t: ^testing.T) {
	root := fmt.tprintf(`Software\Kura-Test\startup-%d`, os.get_pid())
	defer shell.registry_remove(root)
	keys := shell.startup_keys_under(root, context.temp_allocator)
	switch_to :: proc(keys: shell.Startup_Keys, state: u8) {
		value := [12]u8{0 = state}
		win.RegSetKeyValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(keys.approved, context.temp_allocator), win.L("Kura"), win.REG_BINARY, &value, size_of(value))
	}
	exe := `C:\Program Files\Kura\kuraapp.exe`
	testing.expect(t, !shell.autostart_works(keys))
	testing.expect(t, shell.autostart_set(keys, exe, true) && shell.autostart_works(keys))
	switch_to(keys, 2)
	testing.expect(t, shell.autostart_works(keys))
	switch_to(keys, 3)
	testing.expect(t, shell.autostart_blocked(keys) && !shell.autostart_works(keys))
	testing.expect(t, shell.autostart_set(keys, exe, true) && shell.autostart_works(keys), "turning it on again leaves Task Manager's switch off")
	testing.expect(t, shell.autostart_set(keys, exe, false) && !shell.autostart_works(keys))
}

@(test)
the_tray_menu_shows_the_shortcut_only_when_there_is_one :: proc(t: ^testing.T) {
	bare := shell.tray_entries({})
	testing.expect_value(t, bare[1].label, "Quick Pick")
	testing.expect(t, !bare[5].checked)
	full := shell.tray_entries({quick_pick_keys = "Ctrl+Alt+K", start_with_windows = true})
	testing.expect_value(t, full[1].label, "Quick Pick\tCtrl+Alt+K")
	testing.expect(t, full[5].checked)
}
