package app

import "veil:draw"
import backend "veil:graphics/backend"
import "veil:text"

CANVAS_FORMAT :: backend.Format.Bgra8_Unorm

canvas_open :: proc(app: ^App, kind: Host_Kind, size: [2]f32, scale: f32) {
	host := &app.hosts[kind]
	host.kind = kind
	host.gamma = text.DWRITE_DEFAULT_GAMMA
	host.canvas = {
		open  = true,
		size  = size,
		scale = scale,
	}
	host_open_ui(app, host)
}

canvas_show :: proc(host: ^Host, visible: bool) {
	host.canvas.visible = visible
	host.canvas.active = visible
	host.dirty = visible
}

canvas_fit :: proc(host: ^Host, size: [2]f32, scale: f32) {
	host.canvas.size = size
	host.canvas.scale = scale
	host.dirty = true
}

canvas_render :: proc(app: ^App, host: ^Host, clear: draw.Color, content: u64) {
	extent := [2]u32{u32(host.canvas.size.x), u32(host.canvas.size.y)}
	if host.canvas.target_size != extent {
		if host.canvas.target != {} do backend.image_destroy(&app.gpu, host.canvas.target)
		usage := backend.ImageUsageFlags{.ColorAttachment, .TransferSrc}
		host.canvas.target = backend.render_target_create(&app.gpu, {extent.x, extent.y, 1}, CANVAS_FORMAT, usage)
		host.canvas.target_size = extent
	}
	cmd := backend.frame_begin_offscreen(&app.gpu)
	host.hash = draw.render(&app.renderer, cmd, host.canvas.target, &host.list, clear, host.gamma, content).hash
	backend.frame_end_offscreen(&app.gpu, cmd)
}

canvas_close :: proc(app: ^App, host: ^Host) {
	if host.canvas.target != {} do backend.image_destroy(&app.gpu, host.canvas.target)
	delete(host.canvas.events)
	host.canvas = {}
}
