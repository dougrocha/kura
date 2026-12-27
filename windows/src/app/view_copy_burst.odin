package app

import "core:math"
import "../model"
import "veil:draw"
import "veil:ui"

BURST_SECONDS :: 0.65

BURST_SECONDS_STILL :: 0.3

@(private = "file")
CELL :: 12

@(private = "file")
CELLS_MOST :: 3000

@(private = "file")
SPREAD :: 0.55

@(private = "file")
LIFE :: 0.45

@(private = "file")
Burst :: struct {
	progress: f32,
	still:    bool,
	color:    draw.Color,
	radius:   f32,
}

copy_burst :: proc(app: ^App, c: ^ui.Context, over: ^ui.Box, key: model.Image_Key, radius: f32) {
	last := app.model.library.last_copy
	if last.key != key do return
	still := ui.anim_off(c)
	seconds := still ? BURST_SECONDS_STILL : BURST_SECONDS
	progress := (app.now - last.at) / seconds
	if progress < 0 || progress >= 1 do return
	c.animating = true

	burst := ui.frame_new(c, Burst)
	burst^ = {f32(progress), still, c.theme.colors.text, ui.px(c, radius)}
	if ui.within(c, over) {
		b := ui.box(c, 0, {.Floating})
		b.width, b.height = ui.fill(), ui.fill()
		b.draw, b.draw_data = burst_draw, burst
	}
}

@(private = "file")
burst_draw :: proc(c: ^ui.Context, b: ^ui.Box, l: ^draw.List) {
	burst := (^Burst)(b.draw_data)
	left := 1 - burst.progress
	draw.rect(l, b.rect, ui.color_alpha(burst.color, (burst.still ? 0.25 : 0.12) * left), burst.radius)
	if burst.still do return

	draw.push_clip(l, b.rect, burst.radius)
	defer draw.pop_clip(l)
	side := burst_cell(b.rect, ui.px(c, CELL))
	columns, rows := int(math.ceil(b.rect.w / side)), int(math.ceil(b.rect.h / side))
	center := [2]f32{b.rect.x + b.rect.w / 2, b.rect.y + b.rect.h / 2}
	reach := max(math.hypot(b.rect.w / 2, b.rect.h / 2), 1)
	for row in 0 ..< rows {
		down := (f32(row) + 0.5 - f32(rows) / 2) * side
		for column in 0 ..< columns {
			across := (f32(column) + 0.5 - f32(columns) / 2) * side
			distance := min(math.sqrt(across * across + down * down) / reach, 1)
			local := (burst.progress - distance * SPREAD) / LIFE
			if local <= 0 || local >= 1 do continue
			pulse := math.sin(local * math.PI)
			edge := side * 0.8 * pulse
			cell := draw.Rect{center.x + across - edge / 2, center.y + down - edge / 2, edge, edge}
			draw.rect(l, cell, ui.color_alpha(burst.color, 0.55 * pulse), edge * 0.2)
		}
	}
}

burst_cell :: proc(over: ui.Rect, side: f32) -> f32 {
	return max(side, math.sqrt(over.w * over.h / CELLS_MOST))
}
