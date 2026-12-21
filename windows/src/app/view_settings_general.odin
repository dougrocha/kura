package app

import "core:fmt"
import "core:strings"
import "../model"
import "veil:draw"
import "veil:ui"

GLYPH_UNDO :: "\uE7A7"

@(private = "file")
RESTART := ui.id_root("settings restart")

@(private = "file")
PATH_LIMIT :: 46

@(private = "file")
THUMB :: [2]f32{74, 46}

@(private = "file", rodata)
THEMES := [model.Appearance]struct {
	title, detail: string,
} {
	.Auto  = {"Auto", "Follows Windows."},
	.Light = {"Light", "Kura stays light."},
	.Dark  = {"Dark", "Kura stays dark."},
}

@(private = "file", rodata)
PLAYBACK := [model.Play_Gifs]struct {
	title, detail: string,
} {
	.Always        = {"Always", "Every GIF moves."},
	.When_Selected = {"When Selected", "A GIF moves when you select it."},
	.Never         = {"Never", "GIFs stay still."},
}

general_pane :: proc(app: ^App, c: ^ui.Context, frame: View_In) {
	m := &app.model
	next := m.settings
	library_group(m, c)
	appearance_group(c, &next)
	window_group(c, &next)
	updates_group(app, c, &next)
	server_group(app, c)
	model.settings_update(m, next)
}

@(private = "file")
library_group :: proc(m: ^model.Model, c: ^ui.Context) {
	config, known := m.config.?
	if !known && m.config_error == "" do return
	settings_group(c, "Library")
	if known {
		{
			row := ui.settings_row(c, ui.id(c, "location"), "Location", short_path(config.library_folder))
			row.flags += {.Block}
			if ui.signal(c, row).hovered && c.hot == 0 do ui.tooltip(c, {box = row}, config.library_folder)
			ui.row(c, 0, {gap = 8})
			if config.library != "" && ui.icon_button(c, ui.id(c, "default"), GLYPH_UNDO, "Use Default Folder").clicked {
				model.settings_use_default_library(m)
			}
			if ui.button(c, ui.id(c, "show"), "Show in Explorer").clicked do model.emit(m, model.Fx_Open{target = model.fx_string(config.library_folder)})
			if ui.button(c, ui.id(c, "change"), "Change…").clicked do model.settings_choose_library(m)
		}
		hides := model.settings_hides_after_copy(m)
		detail := hides ? "Kura hides when you copy an image." : "Kura stays open when you copy an image."
		if on, changed := settings_toggle(c, "Hide After Copying", detail, hides); changed do model.settings_set_close_after_copy(m, on)
	}
	if m.config_error != "" do settings_problem(c, "Couldn't Save That Setting", "Try again. Your other settings didn't change.")
}

@(private = "file")
appearance_group :: proc(c: ^ui.Context, next: ^model.Settings) {
	settings_group(c, "Appearance")
	theme_row(c, next)
	next.use_system_accent, _ = settings_toggle(
		c,
		"Use System Accent Color",
		next.use_system_accent ? "Buttons and selection use your Windows color." : "Buttons and selection use Kura's blue.",
		next.use_system_accent,
	)
	next.disable_animations, _ = settings_toggle(c, "Disable Animations", "Menus and switches change at once. GIFs still play.", next.disable_animations)
	settings_rule(c)
	ui.settings_row(c, ui.id(c, "play"), "Play GIFs", PLAYBACK[next.play_gifs].detail)
	id := ui.id(c, "choice")
	if ui.combo(c, id, PLAYBACK[next.play_gifs].title).open {
		ui.menu_open(c, ui.combo_menu(id), ui.anchor_box(id, align = .End))
	}
	if !ui.menu_begin(c, ui.combo_menu(id), "Play GIFs") do return
	defer ui.menu_end(c)
	for choice, mode in PLAYBACK {
		if ui.menu_item(c, choice.title, {checked = next.play_gifs == mode}) do next.play_gifs = mode
	}
}

@(private = "file")
theme_row :: proc(c: ^ui.Context, next: ^model.Settings) {
	ui.settings_row(c, ui.id(c, "theme"), "Theme", THEMES[next.appearance].detail)
	ui.row(c, ui.id(c, "tiles"), {gap = 10, pad = ui.pad_xy(0, 3)})
	for choice, appearance in THEMES {
		chosen := next.appearance == appearance
		id := theme_tile_id(c, appearance)
		tile := ui.column(c, id, {flags = {.Clickable, .Focusable}, align = .Center, gap = 4})
		if !chosen do tile.flags += {.No_Tab}
		s := ui.signal(c, tile)
		ui.box_describe(tile, .Button, choice.title, "", chosen ? {.Selected} : {})
		if s.clicked do next.appearance = appearance
		theme_thumb(c, appearance, ui.anim(c, id, chosen ? 1 : 0), s)
		ui.label(c, choice.title, .Caption, chosen ? .Text : .Muted).role = .None

		step := 0
		if ui.box_key(c, tile, {key = .Left}) do step = -1
		if ui.box_key(c, tile, {key = .Right}) do step = 1
		if step == 0 do continue
		next.appearance = model.Appearance(clamp(int(appearance) + step, 0, len(model.Appearance) - 1))
		ui.pop(tile)
		ui.focus(c, theme_tile_id(c, next.appearance), true)
		ui.push(c, tile)
	}
}

@(private = "file")
theme_tile_id :: proc(c: ^ui.Context, appearance: model.Appearance) -> ui.Id {
	return ui.id(c, "tile", int(appearance))
}

@(private = "file")
Theme_Thumb :: struct {
	appearance: model.Appearance,
}

@(private = "file")
theme_thumb :: proc(c: ^ui.Context, appearance: model.Appearance, chosen: f32, s: ui.Signal) {
	colors := &c.theme.colors
	frame := ui.column(c, 0, {pad = ui.pad_all(4)})
	rest := ui.color_alpha(colors.text, 0.18 * s.hot_t + 0.14 * s.down_t)
	frame.paint = {
		stroke       = ui.color_mix(rest, colors.accent, s.focus_visible ? 1 : chosen),
		stroke_width = 2,
		radii        = 9,
	}
	thumb := ui.box(c)
	thumb.width, thumb.height = ui.dip(THUMB.x), ui.dip(THUMB.y)
	thumb.draw_data = ui.frame_new(c, Theme_Thumb)
	(^Theme_Thumb)(thumb.draw_data).appearance = appearance
	thumb.draw = theme_thumb_draw
}

@(private = "file")
theme_thumb_draw :: proc(c: ^ui.Context, b: ^ui.Box, l: ^draw.List) {
	switch (^Theme_Thumb)(b.draw_data).appearance {
	case .Light:
		small_window(c, l, b.rect, false)
	case .Dark:
		small_window(c, l, b.rect, true)
	case .Auto:
		half := f32(int(b.rect.w / 2))
		draw.push_clip(l, {b.rect.x, b.rect.y, half, b.rect.h})
		small_window(c, l, b.rect, false)
		draw.pop_clip(l)
		draw.push_clip(l, {b.rect.x + half, b.rect.y, b.rect.w - half, b.rect.h})
		small_window(c, l, b.rect, true)
		draw.pop_clip(l)
	}
}

@(private = "file")
small_window :: proc(c: ^ui.Context, l: ^draw.List, r: ui.Rect, dark: bool) {
	theme := ui.theme_make(dark)
	colors := &theme.colors
	at :: proc(c: ^ui.Context, r: ui.Rect, x, y, w, h: f32) -> ui.Rect {
		return {r.x + ui.px(c, x), r.y + ui.px(c, y), ui.px(c, w), ui.px(c, h)}
	}
	edge := ui.color_alpha(c.theme.colors.text, 0.2)
	draw.box(l, r, {fill = colors.window, stroke = edge, stroke_width = ui.stroke_px(c, 1), radii = 6 * c.scale})
	bar := ui.color_alpha(colors.text, 0.45)
	line := ui.color_alpha(colors.text, 0.22)
	draw.rect(l, at(c, r, 6, 6, 12, 3), bar, 1.5 * c.scale)
	for x in ([?]f32{56, 61, 66}) do draw.rect(l, at(c, r, x, 6, 3, 3), bar, 1.5 * c.scale)
	pane := colors.pane
	draw.box(l, at(c, r, 5, 13, 24, 28), {fill = pane, stroke = colors.pane_border, stroke_width = ui.stroke_px(c, 1), radii = 3 * c.scale})
	draw.box(l, at(c, r, 32, 13, 37, 28), {fill = pane, stroke = colors.pane_border, stroke_width = ui.stroke_px(c, 1), radii = 3 * c.scale})
	draw.rect(l, at(c, r, 8, 17, 18, 5), c.theme.colors.accent, 2 * c.scale)
	draw.rect(l, at(c, r, 8, 26, 14, 3), line, 1.5 * c.scale)
	draw.rect(l, at(c, r, 8, 32, 16, 3), line, 1.5 * c.scale)
	draw.rect(l, at(c, r, 36, 17, 29, 14), line, 2 * c.scale)
	draw.rect(l, at(c, r, 36, 34, 18, 3), line, 1.5 * c.scale)
}

@(private = "file")
window_group :: proc(c: ^ui.Context, next: ^model.Settings) {
	settings_group(c, "Window")
	tray := next.show_tray_icon
	next.show_tray_icon, _ = settings_toggle(c, "Show Tray Icon", "Reach Kura from the corner of the taskbar.", tray)
	next.minimize_to_tray_on_quit, _ = settings_toggle(
		c,
		"Minimize to Tray on Quit",
		tray ? "Closing the window keeps Kura running in the tray." : "Needs the tray icon.",
		next.minimize_to_tray_on_quit,
		disabled = !tray,
	)
	next.restore_window_position, _ = settings_toggle(c, "Restore Window Position", "Kura opens where you left it.", next.restore_window_position)
	next.start_with_windows, _ = settings_toggle(
		c,
		"Start with Windows",
		tray ? "Kura starts in the tray when you sign in." : "Kura opens when you sign in.",
		next.start_with_windows,
	)
}

@(private = "file")
updates_group :: proc(app: ^App, c: ^ui.Context, next: ^model.Settings) {
	m := &app.model
	settings_group(c, "Updates")
	{
		title := m.update_ready ? "An Update Is Ready" : fmt.tprintf("Kura %s", app.options.version)
		row := ui.settings_row(c, ui.id(c, "version"), title, update_words(m, app.now))
		wake_each_minute(c, m.update_checked_at)
		if m.update_ready {
			if ui.button(c, ui.id(c, "relaunch"), "Relaunch", .Primary).clicked do model.command(m, .Restart_App, app.now)
		} else if ui.button(c, ui.id_child(row.id, "check"), "Check for Updates", glyph = just_checked(m) ? ui.ICON_CHECK : ui.ICON_REFRESH).clicked {
			model.command(m, .Check_For_Updates, app.now)
		}
	}
	automatic := next.updates == .Automatically
	detail := automatic ? "Waits until Kura is hidden, then relaunches." : "Kura checks only when you ask."
	on, _ := settings_toggle(c, "Install Updates Automatically", detail, automatic)
	next.updates = on ? .Automatically : .Never
}

@(private = "file")
just_checked :: proc(m: ^model.Model) -> bool {
	posted, showing := m.posted.?
	return showing && posted.text == model.UP_TO_DATE
}

update_words :: proc(m: ^model.Model, now: f64) -> string {
	if m.update_ready do return "Relaunch Kura to use it."
	if m.update_checked_at == 0 do return "Not checked yet"
	return fmt.tprintf("Up to date · checked %s", model.device_ago(i64(m.update_checked_at), i64(now)))
}

@(private = "file")
server_group :: proc(app: ^App, c: ^ui.Context) {
	m := &app.model
	settings_group(c, "Server")
	{
		ui.settings_row(c, ui.id(c, "server"), "Kura Server", server_words(m, app.now))
		ready, running := m.library.connection.(model.Ready)
		if running do wake_each_minute(c, ready.started_at)
		can_restart := running && ready.owned || model.library_error(m) != ""
		if ui.button(c, ui.id(c, "restart"), "Restart", disabled = !can_restart).clicked do ui.overlay_open(c, RESTART)
	}
	if model.library_error(m) != "" do settings_problem(c, "Kura Server Stopped", "Click Restart to start it again.")
	question := ui.Confirm {
		title   = "Restart Kura Server?",
		message = "Syncing pauses for a moment.",
		confirm = "Restart",
		cancel  = "Cancel",
	}
	if ui.confirm(c, RESTART, question) == .Confirm do model.command(m, .Restart_Server, app.now)
}

server_words :: proc(m: ^model.Model, now: f64) -> string {
	if model.library_error(m) != "" do return "Stopped"
	ready, running := m.library.connection.(model.Ready)
	if !running do return "Starting…"
	minutes := int(now - ready.started_at) / 60
	switch {
	case minutes < 1:
		return "Just started"
	case minutes < 60:
		return fmt.tprintf("Running for %d min", minutes)
	case minutes < 1440:
		return fmt.tprintf("Running for %d hr", minutes / 60)
	case minutes < 2880:
		return "Running for 1 day"
	}
	return fmt.tprintf("Running for %d days", minutes / 1440)
}

@(private = "file")
wake_each_minute :: proc(c: ^ui.Context, since: f64) {
	if since <= 0 do return
	passed := f64(int(c.now - since) / 60 + 1)
	ui.wake(c, since + passed * 60)
}

short_path :: proc(path: string, limit := PATH_LIMIT) -> string {
	SLASHES :: "/\\"
	path := strings.trim_right(path, SLASHES)
	if len(path) <= limit do return path
	start := strings.has_prefix(path, `\\`) ? 2 : 0
	root := strings.index_any(path[start:], SLASHES)
	last := strings.last_index_any(path, SLASHES)
	if root < 0 || last <= start + root do return path
	root += start
	if parent := strings.last_index_any(path[:last], SLASHES); parent > root && len(path) - parent + root + 4 <= limit do last = parent
	return strings.concatenate({path[:root + 1], "…", path[last:]}, context.temp_allocator)
}
