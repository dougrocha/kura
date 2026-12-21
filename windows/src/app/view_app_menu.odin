package app

import "../model"
import "veil:input"
import "veil:ui"

APP_MENU := ui.id_root("app menu")

app_menu :: proc(app: ^App, c: ^ui.Context, opener: ui.Signal) {
	if opener.clicked do ui.menu_open(c, APP_MENU, ui.anchor_box(opener.box.id, gap = 6))
	if !ui.menu_begin(c, APP_MENU, TITLE) do return
	defer ui.menu_end(c)
	m := &app.model
	app_menu_item(app, c, "Add Images…", ui.ICON_ADD, .Add_Images, disabled = !model.is_ready(m))
	app_menu_item(app, c, "Find", ui.ICON_SEARCH, .Find)
	app_menu_item(app, c, "Quick Pick", GLYPH_QUICK, .Quick_Pick)
	app_menu_item(app, c, "Reload", ui.ICON_REFRESH, .Reload)
	image, selected := model.selected_image(m)
	if ui.submenu_begin(c, "Image", {glyph = ui.ICON_PICTURE, disabled = !selected}) {
		image_menu_items(app, c, image)
		ui.submenu_end(c)
	}
	ui.menu_separator(c)
	app_menu_item(app, c, "Settings…", ui.ICON_SETTINGS, .Open_Settings)
	if m.update_ready {
		app_menu_item(app, c, "Relaunch to Update", ui.ICON_REFRESH, .Restart_App)
	} else {
		app_menu_item(app, c, "Check for Updates", GLYPH_DOWNLOAD, .Check_For_Updates)
	}
	ui.menu_separator(c)
	app_menu_item(app, c, "Quit Kura", "", .Quit)
}

@(private = "file")
GLYPH_QUICK :: "\uE945"

@(private = "file")
GLYPH_DOWNLOAD :: "\uE896"

@(private = "file")
app_menu_item :: proc(app: ^App, c: ^ui.Context, title, glyph: string, command: model.Command, disabled := false) {
	item := ui.Menu_Item {
		glyph    = glyph,
		combo    = command_combo(&app.model, command),
		disabled = disabled,
	}
	if ui.menu_item(c, title, item) do model.command(&app.model, command, app.now)
}

command_combo :: proc(m: ^model.Model, command: model.Command) -> input.Key_Combo {
	#partial switch command {
	case .Copy:
		return {.C, {.Ctrl}}
	case .Open_Settings:
		return {.Comma, {.Ctrl}}
	}
	combo := model.key_working(m, command).? or_else {}
	return key_combo_shown(combo)
}
