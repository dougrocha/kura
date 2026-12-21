package app

import "../model"
import "veil:ui"

ROW_MENU := ui.id_root("row menu")

GLYPH_SCAN :: "\uEE6F"

row_menu :: proc(app: ^App, c: ^ui.Context) {
	main := &app.main
	if asked, opening := main.row_menu.?; opening {
		main.menu_image = asked.key
		ui.menu_open(c, ROW_MENU, ui.anchor_point(asked.at))
	}
	if !ui.overlay_is_open(c, ROW_MENU) do return
	position, listed := app.model.library.index[main.menu_image]
	if !listed {
		ui.overlay_close(c, ROW_MENU)
		return
	}
	if !ui.menu_begin(c, ROW_MENU, "Image") do return
	defer ui.menu_end(c)
	image_menu_items(app, c, &app.model.library.images[position])
}

image_menu_items :: proc(app: ^App, c: ^ui.Context, image: ^model.Image) {
	image_menu_item(app, c, image, "Copy", ui.ICON_COPY, .Copy)
	ui.menu_separator(c)
	image_menu_item(app, c, image, "Rename", ui.ICON_EDIT, .Rename)
	image_menu_item(app, c, image, "Add Tag", ui.ICON_TAG, .Add_Tag)
	image_menu_item(app, c, image, image != nil ? model.scan_title(image) : "Scan for Text", GLYPH_SCAN, .Scan_Text)
	ui.menu_separator(c)
	image_menu_item(app, c, image, "Delete…", ui.ICON_DELETE, .Delete)
}

@(private = "file")
image_menu_item :: proc(app: ^App, c: ^ui.Context, image: ^model.Image, title, glyph: string, command: model.Command) {
	item := ui.Menu_Item {
		glyph       = glyph,
		combo       = command_combo(&app.model, command),
		disabled    = image == nil,
		destructive = command == .Delete,
	}
	if !ui.menu_item(c, title, item) do return
	model.select(&app.model, image.key)
	model.command(&app.model, command, app.now)
}
