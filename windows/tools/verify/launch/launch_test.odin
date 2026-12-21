package launch

import "core:os"
import "core:strings"
import "core:testing"

@(test)
only_loopback_addresses_may_start :: proc(t: ^testing.T) {
	testing.expect_value(t, address_problem({"serve", "--bind", "127.0.0.1:0", "--sync", "--sync-bind", "[::1]:0"}), "")
	testing.expect_value(t, address_problem({"serve", "--bind", "127.0.0.1:0"}), "")
	refused := [][]string {
		{"serve"},
		{"serve", "--bind", "0.0.0.0:0"},
		{"serve", "--bind", "127.0.0.1:0", "--sync"},
		{"serve", "--bind", "127.0.0.1:0", "--sync", "--sync-bind"},
		{"serve", "--bind", "127.0.0.1:0", "--sync", "--sync-bind", "0.0.0.0:0"},
		{"serve", "--bind", "127.0.0.1:0", "--sync", "--sync-bind", "192.168.0.59:7879"},
		{"serve", "--bind", "127.0.0.1:0", "--sync", "--sync-bind", "localhost:0"},
	}
	for args in refused do testing.expectf(t, address_problem(args) != "", "%v was let through", args)
}

@(test)
a_server_that_opens_the_discovery_port_is_refused :: proc(t: ^testing.T) {
	web := Listener{address = "127.0.0.1", port = 5000, loopback = true}
	mdns := Listener{address = "0.0.0.0", port = 5353, udp = true}
	testing.expect_value(t, port_problem({web}), "")
	testing.expect(t, strings.contains(port_problem({web, mdns}), "UDP 0.0.0.0:5353"))
	testing.expect(t, port_problem({}) != "", "no open port proves nothing")
}

@(test)
only_throwaway_folders_may_be_used :: proc(t: ^testing.T) {
	temp, _ := os.temp_directory(context.temp_allocator)
	home := os.get_env("USERPROFILE", context.temp_allocator)
	testing.expect_value(t, folder_problem("--library", join(temp, "kura-x", "library")), "")
	testing.expect_value(t, folder_problem("--library", join(windows_root(), "build", "library")), "")
	refused := []string {
		"",
		"library",
		temp,
		join(home, "Pictures", "kura"),
		join(home, "AppData", "Local", "kura"),
		strings.concatenate({temp, "/../kura"}, context.temp_allocator),
		strings.concatenate({temp, "-other/kura"}, context.temp_allocator),
	}
	for path in refused do testing.expectf(t, folder_problem("--library", path) != "", "%q was let through", path)
	args := []string{"serve", "--bind", "127.0.0.1:0"}
	env := []string{"KURA_LIBRARY=C:/nowhere", "KURA_STATE=C:/nowhere", "KURA_CONFIG=C:/nowhere"}
	testing.expect(t, strings.contains(places_problem(args, env), "--library is not set"), "KURA_LIBRARY is read by the app, not by kura.exe")
}

@(test)
only_the_checked_server_may_start :: proc(t: ^testing.T) {
	folder, _ := os.make_directory_temp("", "kura-refuse-*", context.temp_allocator)
	defer remove_folder(folder)
	other := join(folder, "kura.exe")
	args := []string{"serve", "--bind", "127.0.0.1:0", "--library", join(folder, "library"), "--sync", "--sync-bind", "127.0.0.1:0"}
	env := []string {
		strings.concatenate({"KURA_STATE=", join(folder, "state")}, context.temp_allocator),
		strings.concatenate({"KURA_CONFIG=", join(folder, "config.toml")}, context.temp_allocator),
	}
	testing.expect(t, os.write_entire_file(other, "an old build") == nil)
	refused := refusal(other, args, env)
	testing.expectf(t, strings.contains(refused, "not the same file"), "got %q", refused)
	testing.expect(t, os.copy_file(other, trusted_server()) == nil)
	testing.expect_value(t, refusal(other, args, env), "")
}
