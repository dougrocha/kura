package app

import "core:fmt"
import "core:os"
import "core:strings"
import "../model"
import "veil:draw"
import "veil:ui"

TAILSCALE_DOWNLOAD :: "https://tailscale.com/download"

TAILSCALE_HINT :: "Turn it on to sync with devices away from home."

TAILSCALE_INSTALL_HINT :: "Install it to sync with devices away from home."

TAILSCALE_APP :: "Tailscale\\tailscale-ipn.exe"

tailscale_group :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	if settings_group(c, "Tailscale", heading = false) {
		if ui.row(c, device_line_style(), id = "state") {
			line := ui.parent_box(c)
			tailnet := model.devices_tailnet(m)
			title, detail := tailscale_words(tailnet)
			ui.box_describe(line, .Group, title, detail)
			tailscale_icon(c)
			device_line_words(c, title, detail)
			switch tailnet.state {
			case .Checking, .Syncing:
			case .Sync_Off:
				if ui.button(c, "Turn On", busy = m.devices.tailscale_pending).clicked {
					model.devices_set_tailscale(m, true)
					m.revision += 1
				}
			case .Off:
				if ui.button(c, "Open").clicked {
					target := tailscale_app(os.get_env("ProgramFiles", context.temp_allocator))
					model.emit(m, model.Fx_Open{target = model.fx_string(target)})
				}
			case .Not_Installed:
				if ui.button(c, "Get").clicked do model.emit(m, model.Fx_Open{target = TAILSCALE_DOWNLOAD})
			}
		}
	}
}

tailscale_words :: proc(tailnet: model.Tailnet_Status) -> (title, detail: string) {
	signed_in := tailnet.login != "" ? fmt.tprintf("Signed in as %s", tailnet.login) : "Connected"
	switch tailnet.state {
	case .Checking:
		return "Tailscale", "Checking…"
	case .Syncing:
		return "Tailscale", signed_in
	case .Sync_Off:
		return "Tailscale sync is off", signed_in
	case .Off:
		return "Tailscale is off", TAILSCALE_HINT
	case .Not_Installed:
		return "Tailscale isn't installed", TAILSCALE_INSTALL_HINT
	}
	return "", ""
}

tailscale_app :: proc(program_files: string) -> string {
	if program_files == "" do return TAILSCALE_DOWNLOAD
	path := strings.concatenate({strings.trim_right(program_files, "/\\"), "\\", TAILSCALE_APP}, context.temp_allocator)
	return os.exists(path) ? path : TAILSCALE_DOWNLOAD
}

@(private = "file")
tailscale_icon :: proc(c: ^ui.Context) {
	b := ui.box(c)
	b.width, b.height = ui.dip(DEVICE_ICON_SIDE), ui.dip(DEVICE_ICON_SIDE)
	b.paint = {
		fill         = {0x3C, 0x3C, 0x3C, 0xFF},
		fill2        = draw.Color{0x2A, 0x2A, 0x2A, 0xFF},
		stroke       = {0xFF, 0xFF, 0xFF, 0x26},
		stroke_width = 1,
		radii        = 7.5,
	}
	b.draw = tailscale_dots
}

@(private = "file")
tailscale_dots :: proc(c: ^ui.Context, b: ^ui.Box, l: ^draw.List) {
	side := ui.px(c, 0.15 * DEVICE_ICON_SIDE)
	step := side + ui.px(c, 0.08 * DEVICE_ICON_SIDE)
	start := [2]f32{b.rect.x, b.rect.y} + (b.rect.w - 2 * step - side) / 2
	for y in 0 ..< 3 {
		for x in 0 ..< 3 {
			lit := y == 2 || y == 1 && x == 1
			dot := ui.Rect{start.x + f32(x) * step, start.y + f32(y) * step, side, side}
			draw.rect(l, dot, {0xFF, 0xFF, 0xFF, lit ? 0xFF : 0x4D}, side / 2)
		}
	}
}
