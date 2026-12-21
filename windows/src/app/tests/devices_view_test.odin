package app_tests

import "core:strings"
import "core:testing"
import app ".."
import "../../model"

@(private = "file")
MAC := model.Device_Row {
	name           = "Studio Mac",
	fingerprint    = "a1",
	address        = "192.168.1.20:7879",
	tailscale_name = "studio.tail1234.ts.net",
}

@(private = "file")
IPAD := model.Device_Row {
	name        = "Pocket iPad",
	fingerprint = "b2",
	address     = "192.168.1.21:7879",
}

@(private = "file")
name_of :: proc(addresses: ..string) -> string {
	m := new(model.Model, context.temp_allocator)
	rows := make([dynamic]model.Device_Row, context.temp_allocator)
	append(&rows, MAC, IPAD)
	m.devices.rows = rows[:]
	return app.link_device_name(m, {addresses = addresses})
}

@(test)
a_link_names_a_device_only_when_every_address_is_that_device :: proc(t: ^testing.T) {
	testing.expect_value(t, name_of("192.168.1.20:7879"), "Studio Mac")
	testing.expect_value(t, name_of("192.168.1.20:9000", "STUDIO.tail1234.ts.net:7879"), "Studio Mac")
	testing.expect_value(t, name_of("192.168.1.21:7879"), "Pocket iPad")
	testing.expect_value(t, name_of("203.0.113.9:7879"), "")
	testing.expect_value(t, name_of("192.168.1.20:7879", "203.0.113.9:7879"), "")
	testing.expect_value(t, name_of("192.168.1.20:7879", "192.168.1.21:7879"), "")
	testing.expect_value(t, name_of(), "")
}

@(test)
a_link_from_an_unknown_device_is_not_named :: proc(t: ^testing.T) {
	m := new(model.Model, context.temp_allocator)
	title, message := app.link_question(m, {addresses = {"203.0.113.9:7879"}})
	testing.expect_value(t, title, "Pair with This Device?")
	testing.expect_value(t, message, app.LINK_MESSAGE)
}

@(test)
a_link_host_keeps_ipv6_whole :: proc(t: ^testing.T) {
	testing.expect_value(t, app.link_host("192.168.1.20:7879"), "192.168.1.20")
	testing.expect_value(t, app.link_host("studio"), "studio")
	testing.expect_value(t, app.link_host("fe80::1"), "fe80::1")
}

@(test)
tailscale_words_follow_the_state :: proc(t: ^testing.T) {
	Row :: struct {
		status:        model.Tailnet_Status,
		title, detail: string,
	}
	rows := []Row {
		{{state = .Checking}, "Tailscale", "Checking…"},
		{{state = .Syncing, login = "alex@example.com"}, "Tailscale", "Signed in as alex@example.com"},
		{{state = .Syncing}, "Tailscale", "Connected"},
		{{state = .Sync_Off}, "Tailscale sync is off", "Connected"},
		{{state = .Off}, "Tailscale is off", app.TAILSCALE_HINT},
		{{state = .Not_Installed}, "Tailscale isn't installed", app.TAILSCALE_INSTALL_HINT},
	}
	for row in rows {
		title, detail := app.tailscale_words(row.status)
		testing.expect_value(t, title, row.title)
		testing.expect_value(t, detail, row.detail)
	}
}

@(test)
without_the_tailscale_app_open_goes_to_its_download_page :: proc(t: ^testing.T) {
	testing.expect_value(t, app.tailscale_app(""), app.TAILSCALE_DOWNLOAD)
	testing.expect_value(t, app.tailscale_app(`C:\kura-no-such-folder\`), app.TAILSCALE_DOWNLOAD)
}

@(test)
the_link_message_names_no_mac :: proc(t: ^testing.T) {
	testing.expect(t, !strings.contains(app.LINK_MESSAGE, "Mac"))
}
