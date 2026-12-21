package model

import "core:strings"

start_drag :: proc(m: ^Model, key: Image_Key, now: f64) -> bool {
	image := image_for(m, key) or_return
	switch _ in m.library.connection {
	case Ready:
	case Starting:
		show(m, "Kura is still starting", .Error, now)
		return false
	case Failed:
		show_unreachable(m, now)
		return false
	}
	m.library.drag = library_request(m, .Drag, get_file(image, .Drag), key)
	return true
}

drag_ready :: proc(m: ^Model, tag: Request_Tag, path: string) {
	if tag.generation == m.library.drag do emit(m, Fx_Drag{key = tag.key, path = fx_string(path)})
}

drag_failed :: proc(m: ^Model, tag: Request_Tag, now: f64) {
	if tag.generation != m.library.drag do return
	show(m, strings.concatenate({"Couldn't drag ", image_name(m, tag.key)}, context.temp_allocator), .Error, now)
}
