#+build windows
package probe_tray

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "../../src/app"
import "../../src/model"
import "../../src/shell"
import "../../tools/verify"

TEST_ROOT :: `Software\Kura-Test`

foreign import registry_advapi32 "system:Advapi32.lib"

@(default_calling_convention = "system")
foreign registry_advapi32 {
	RegDeleteTreeW :: proc(key: win.HKEY, subkey: win.LPCWSTR) -> win.LSTATUS ---
	RegDeleteKeyW :: proc(key: win.HKEY, subkey: win.LPCWSTR) -> win.LSTATUS ---
}

Real_Registry :: struct {
	run:      string,
	approved: string,
	scheme:   string,
}

real_registry :: proc(allocator := context.allocator) -> Real_Registry {
	keys := shell.STARTUP_KEYS
	return {
		run = key_text(keys.run, allocator),
		approved = key_text(keys.approved, allocator),
		scheme = key_text(keys.scheme, allocator),
	}
}

key_text :: proc(path: string, allocator := context.temp_allocator) -> string {
	key: win.HKEY
	if win.RegOpenKeyExW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(path, context.temp_allocator), 0, win.KEY_READ, &key) != 0 do return "missing"
	defer win.RegCloseKey(key)
	b := strings.builder_make(allocator)
	for index: u32 = 0; ; index += 1 {
		name: [512]u16
		data: [4096]u8
		name_length, data_length := u32(len(name)), u32(len(data))
		kind: u32
		if win.RegEnumValueW(key, index, cast(win.LPWSTR)&name[0], &name_length, nil, &kind, (^win.BYTE)(&data[0]), &data_length) != 0 do break
		text, _ := win.utf16_to_utf8(name[:name_length], context.temp_allocator)
		fmt.sbprintf(&b, "%s|%d|%x\n", text, kind, data[:data_length])
	}
	return strings.to_string(b)
}

key_exists :: proc(path: string) -> bool {
	return key_text(path) != "missing"
}

test_root :: proc() -> string {
	return fmt.aprintf(`%s\probe_tray-%d`, TEST_ROOT, os.get_pid())
}

remove_test_root :: proc(r: ^verify.Report, root: string) {
	RegDeleteTreeW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(root, context.temp_allocator))
	RegDeleteKeyW(win.HKEY_CURRENT_USER, win.L(TEST_ROOT))
	verify.expect(r, !key_exists(root), `deleted HKCU\%s`, root)
	verify.note(`HKCU\%s is %s`, TEST_ROOT, key_exists(TEST_ROOT) ? "kept: another probe uses it" : "gone")
}

registry_checks :: proc(r: ^verify.Report, root: string) {
	keys := shell.startup_keys_under(root, context.temp_allocator)
	if !verify.expect(r, strings.has_prefix(keys.run, TEST_ROOT) && strings.has_prefix(keys.approved, TEST_ROOT) && strings.has_prefix(keys.scheme, TEST_ROOT), `writing only under HKCU\%s`, root) do return
	exe := `C:\Program Files\Küra\kuraapp.exe`

	verify.expect(r, shell.autostart_set(keys, exe, false), "turning autostart off when it was never on succeeds")
	verify.expect(r, shell.autostart_set(keys, exe, true), "autostart written")
	value, found := shell.registry_read(keys.run, "Kura")
	verify.expect(r, found && value == `"C:\Program Files\Küra\kuraapp.exe" --tray`, "it reads back as %s", value)
	moved := `D:\Kura\kuraapp.exe`
	verify.expect(r, shell.autostart_set(keys, moved, true), "a moved program is written again")
	value, _ = shell.registry_read(keys.run, "Kura")
	verify.expect(r, value == `"D:\Kura\kuraapp.exe" --tray`, "it reads back as %s", value)

	off := [12]u8{0 = 3}
	win.RegSetKeyValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(keys.approved, context.temp_allocator), win.L("Kura"), 3, &off, size_of(off))
	win.RegSetKeyValueW(win.HKEY_CURRENT_USER, win.utf8_to_wstring(keys.run, context.temp_allocator), win.L("Other"), win.REG_SZ, raw_data([]u16{'x', 0}), 4)
	verify.expect(r, shell.autostart_set(keys, moved, false), "autostart removed")
	_, found = shell.registry_read(keys.run, "Kura")
	_, other := shell.registry_read(keys.run, "Other")
	verify.expect(r, !found && other, "only Kura's value is gone")
	verify.expect(r, key_text(keys.approved) == "", "and so is Task Manager's off switch for it")

	verify.expect(r, shell.link_scheme_register(keys, moved), "kura:// registered")
	for part in ([][3]string{{"", "", "URL:Kura"}, {"", "URL Protocol", ""}, {`\DefaultIcon`, "", `"D:\Kura\kuraapp.exe",0`}, {`\shell\open\command`, "", `"D:\Kura\kuraapp.exe" --link "%1"`}}) {
		text, there := shell.registry_read(strings.concatenate({keys.scheme, part[0]}, context.temp_allocator), part[1])
		verify.expect(r, there && text == part[2], `kura%s %q reads back as %q`, part[0], part[1], text)
	}
	verify.expect(r, shell.link_scheme_remove(keys) && !key_exists(keys.scheme), "kura:// removed")
	verify.expect(r, shell.link_scheme_remove(keys), "removing it twice is fine")
}

refused_write_checks :: proc(r: ^verify.Report, root: string) {
	os.set_env(app.REGISTRY_VARIABLE, strings.concatenate({root, `\`, strings.repeat("x", 300, context.temp_allocator)}, context.temp_allocator))
	defer os.unset_env(app.REGISTRY_VARIABLE)
	state := new(app.App, context.temp_allocator)
	state.model.settings.start_with_windows = true
	app.autostart_effect(state, {enabled = true})
	told, shown := model.notice(&state.model, 0).?
	verify.expect(r, shown && told.text == app.AUTOSTART_FAILED, "a Run value Windows won't write is said: %s", told.text)
	verify.expect(r, !state.model.settings.start_with_windows, "and Start with Windows goes back off")
}
