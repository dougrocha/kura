package app

import "core:strings"
import "veil:platform"

clipboard_read :: proc(data: rawptr, allocator := context.temp_allocator) -> string {
	app := (^App)(data)
	if app.background do return strings.clone(app.fake_clipboard, allocator)
	text, _ := platform.clipboard_text(&app.platform, allocator)
	return text
}

clipboard_write :: proc(data: rawptr, text: string) -> bool {
	app := (^App)(data)
	if app.background {
		clipboard_fake(app, text)
		return true
	}
	return platform.clipboard_set_text(&app.platform, text)
}

clipboard_fake :: proc(app: ^App, text: string) {
	add_fake_object(app, nil)
	next := strings.clone(text)
	delete(app.fake_clipboard)
	app.fake_clipboard = next
}
