package app

import "../media"
import "../model"
import "veil:draw"
import "veil:ui"

ROW_LOOP_BUDGET :: 2 << 20

HOVER_PLAYS_AFTER :: 0.35

COPY_PLAYS_FOR :: 3.0

COPY_STAYS_NEW :: 1.0

FLASH_SECONDS :: 0.65

@(private = "file")
FADE :: ui.Anim_Spec{media.FADE_SECONDS, .Linear}

@(private = "file")
FLASH_FADE :: ui.Anim_Spec{0.18, .Ease_Out}

@(private = "file")
FLASH_SIDE :: 48

@(private = "file")
FLASH_GLYPH :: 20

@(private = "file")
FLASH_GLYPHS := [Flash]string {
	.Play  = "\uF5B0",
	.Pause = "\uF8AE",
}

Badge_Look :: struct {
	size:   f32,
	height: f32,
	pad:    f32,
	inset:  f32,
}

@(private = "file")
DETAIL_BADGE :: Badge_Look{size = 10, height = 18, pad = 6, inset = 10}

@(private = "file")
ROW_BADGE :: Badge_Look{size = 7, height = 9, pad = 3, inset = 2}

TILE_BADGE :: Badge_Look{size = 10, height = 16, pad = 6, inset = 6}

Moving :: struct {
	texture: draw.Texture,
	uv:      [4]f32,
	size:    [2]f32,
	opacity: f32,
}

Player :: struct {
	key:      model.Image_Key,
	started:  f64,
	showing:  bool,
	presence: ui.Track,
}

Flash :: enum u8 {
	Play,
	Pause,
}

@(private = "file")
Detail_Player :: struct {
	using player: Player,
	choice:       Maybe(bool),
	flash:        Flash,
	flash_until:  f64,
	flash_shown:  ui.Track,
}

@(private = "file")
Row_Player :: struct {
	using player: Player,
	hovered_at:   Maybe(f64),
	copied_at:    f64,
	copied_until: f64,
}

detail_plays :: proc(app: ^App, c: ^ui.Context, b: ^ui.Box, image: ^model.Image) -> (moving: Moving) {
	p := ui.data(c, ui.id_child(b.id, "player"), Detail_Player)
	if p.key != image.key do p^ = {key = image.key}
	badge, moves := has_gif_badge(app, image), !holds_still(app, image)
	if badge && moves {
		b.flags += {.Clickable, .Focusable, .Keep_Focus}
		b.ring = .Outside
		if ui.signal(c, b).clicked {
			p.choice = !p.showing
			p.flash = p.showing ? .Pause : .Play
			p.flash_until = c.now + FLASH_SECONDS
		}
	}
	moving = play(app, c, p, image, media.PREVIEW_LOOP, p.choice.? or_else app.model.settings.play_gifs != .Never)
	if !badge do return

	b.value = !moves ? "GIF" : p.showing ? "GIF, playing" : "GIF, paused"
	if ui.within(c, b) {
		gif_badge(c, DETAIL_BADGE)
		flash(c, p)
	}
	return
}

row_plays :: proc(app: ^App, c: ^ui.Context, thumb: ^ui.Box, image: ^model.Image, hovered: bool) -> (moving: Moving) {
	if !image.animatable do return
	p := ui.data(c, ui.id(c, "player"), Row_Player)
	if !app.platform.look.reduce_motion {
		wanted := copy_plays(app, c, p, image)
		switch app.model.settings.play_gifs {
		case .Always:
			wanted = true
		case .When_Selected:
			wanted |= hover_plays(c, p, hovered)
		case .Never:
		}
		moving = play(app, c, p, image, row_loop(ui.px(c, THUMB_SIDE)), wanted)
	}
	if !has_gif_badge(app, image) do return
	if ui.within(c, thumb) {
		gif_badge(c, ROW_BADGE, 1 - moving.opacity)
	}
	return
}

row_loop :: proc(side: f32) -> media.Loop {
	return {side = int(side), budget = ROW_LOOP_BUDGET, cover = true}
}

has_gif_badge :: proc(app: ^App, image: ^model.Image) -> bool {
	if shows_gif_badge(image, app.model.library.facts[image.key] or_else {}) do return true
	_, moves := media.loop_duration(&app.media, image.key)
	return moves
}

holds_still :: proc(app: ^App, image: ^model.Image) -> bool {
	facts := app.model.library.facts[image.key] or_else {}
	return !image.animatable || facts.width > 0 && facts.duration <= 0
}

moving_draw :: proc(l: ^draw.List, r: ui.Rect, moving: Moving, radii: draw.Radii, stroke: draw.Color = {}, stroke_width: f32 = 0) {
	if moving.opacity <= 0 do return
	place, uv := ui.image_place(r, moving.size, moving.uv, .Cover)
	draw.push_opacity(l, moving.opacity)
	draw.image(l, place, moving.texture, uv, radii, stroke = stroke, stroke_width = stroke_width)
	draw.pop_opacity(l)
}

@(private = "file")
play :: proc(app: ^App, c: ^ui.Context, p: ^Player, image: ^model.Image, loop: media.Loop, wanted: bool) -> (moving: Moving) {
	if p.key != image.key do p^ = {key = image.key}
	asked := wanted && !holds_still(app, image) && app.media.open && c.frame.window_active
	if !asked {
		p.showing = false
		moving.opacity = ui.track_step(c, &p.presence, 0, FADE)
		if moving.opacity <= 0 do return {}
	} else if !p.showing {
		p.started = c.now
	}
	playback := media.playback(&app.media, image, loop, p.started)
	if asked {
		p.showing = playback.state == .Ready
		moving.opacity = ui.track_step(c, &p.presence, p.showing ? 1 : 0, FADE)
	}
	if playback.state != .Ready do return {}
	moving.texture, moving.uv, moving.size = playback.texture, playback.uv, playback.size
	return
}

@(private = "file")
hover_plays :: proc(c: ^ui.Context, p: ^Row_Player, hovered: bool) -> bool {
	if !hovered {
		p.hovered_at = nil
		return false
	}
	if p.hovered_at == nil do p.hovered_at = c.now
	due := p.hovered_at.? + HOVER_PLAYS_AFTER
	if c.now >= due do return true
	ui.wake(c, due)
	return false
}

@(private = "file")
copy_plays :: proc(app: ^App, c: ^ui.Context, p: ^Row_Player, image: ^model.Image) -> bool {
	copy := app.model.library.last_copy
	if copy.key != image.key do return false
	if p.copied_at != copy.at {
		p.copied_at = copy.at
		p.copied_until = c.now - copy.at < COPY_STAYS_NEW ? c.now + copy_plays_for(app, image) : 0
	}
	if c.now >= p.copied_until do return false
	ui.wake(c, p.copied_until)
	return true
}

copy_plays_for :: proc(app: ^App, image: ^model.Image) -> f64 {
	duration, known := media.loop_duration(&app.media, image.key)
	if !known do duration = (app.model.library.facts[image.key] or_else {}).duration
	return duration > 0 ? min(duration, COPY_PLAYS_FOR) : COPY_PLAYS_FOR
}

gif_badge :: proc(c: ^ui.Context, look: Badge_Look, opacity: f32 = 1) {
	if opacity <= 0 do return
	b := ui.box(c, 0, {.Floating})
	b.place = {
		at     = {0, 1},
		pivot  = {0, 1},
		offset = {look.inset, -look.inset},
	}
	b.height = ui.dip(look.height)
	b.pad = ui.pad_xy(look.pad, 0)
	b.opacity = opacity
	b.paint = {
		fill  = {0, 0, 0, 0x8C},
		radii = look.height / 2,
	}
	style := c.theme.text[.Strong]
	style.size, style.line_height = look.size, look.height
	if look == ROW_BADGE do style.weight = 700
	ui.box_text(c, b, "GIF", style, draw.WHITE, {align = .Center})
}

@(private = "file")
flash :: proc(c: ^ui.Context, p: ^Detail_Player) {
	shown := c.now < p.flash_until
	if shown do ui.wake(c, p.flash_until)
	presence := ui.track_step(c, &p.flash_shown, shown ? 1 : 0, FLASH_FADE)
	if presence <= 0 do return
	colors := &c.theme.colors
	disc := ui.box(c, 0, {.Floating})
	disc.place = {
		at    = 0.5,
		pivot = 0.5,
	}
	disc.width, disc.height = ui.dip(FLASH_SIDE), ui.dip(FLASH_SIDE)
	disc.opacity = presence
	disc.scale = 0.85 + 0.15 * presence
	disc.paint = {
		fill         = ui.color_alpha(colors.popup, 0.9),
		stroke       = colors.popup_border,
		stroke_width = 1,
		radii        = FLASH_SIDE / 2,
		shadows      = {{color = colors.shadow_near, blur = 12, offset = {0, 3}}, {}},
	}
	style := c.theme.text[.Icon]
	style.size, style.line_height = FLASH_GLYPH, FLASH_GLYPH
	ui.box_text(c, disc, FLASH_GLYPHS[p.flash], style, colors.text_strong, {align = .Center})
}
