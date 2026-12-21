package app

import "../model"
import "veil:ui"

@(private = "file")
REPLACE := ui.id_root("replace text")

@(private = "file")
QUESTION :: ui.Confirm {
	title       = "Replace your text?",
	message     = "Scanning replaces the text you wrote.",
	confirm     = "Replace",
	cancel      = "Cancel",
	destructive = true,
}

captions_follow :: proc(app: ^App, image: ^model.Image) {
	m := &app.model
	if !model.fulfill_action(m, .Scan, image.key) || model.captions_is_scanning(m, image.key) do return
	if caption, has := image.caption.?; has && caption.source == .Manual && caption.text != "" {
		model.sheet_push(m, {kind = .Replace_Text, key = image.key})
		return
	}
	app.detail.edit = model.captions_scan_text(m, image.key)
}

replace_sheet :: proc(app: ^App, c: ^ui.Context, key: model.Image_Key) {
	m := &app.model
	if key not_in m.library.index {
		model.sheet_drop(m, .Replace_Text)
		return
	}
	if ui.overlay_dismissed(c, REPLACE) == .None && !ui.overlay_is_open(c, REPLACE) {
		ui.overlay_open(c, REPLACE)
		ui.focus(c, ui.id_child(REPLACE, "cancel"), true)
	}
	answer := ui.confirm(c, REPLACE, QUESTION)
	if answer == .None do return
	model.sheet_drop(m, .Replace_Text)
	if answer != .Confirm do return
	app.detail.edit = model.captions_scan_text(m, key)
}
