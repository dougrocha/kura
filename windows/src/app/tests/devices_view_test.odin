package app_tests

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

	title, message := app.link_question(new(model.Model, context.temp_allocator), {addresses = {"203.0.113.9:7879"}})
	testing.expect_value(t, title, "Pair with This Device?")
	testing.expect_value(t, message, app.LINK_MESSAGE)
}

@(test)
a_link_host_keeps_ipv6_whole :: proc(t: ^testing.T) {
	testing.expect_value(t, app.link_host("192.168.1.20:7879"), "192.168.1.20")
	testing.expect_value(t, app.link_host("studio"), "studio")
	testing.expect_value(t, app.link_host("fe80::1"), "fe80::1")
}
