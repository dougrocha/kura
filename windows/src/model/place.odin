package model

Place :: struct {
	search:        string,
	selected:      string,
	settings_open: bool,
	pane:          Settings_Pane,
}

place_of :: proc(m: ^Model) -> Place {
	return {
		search = m.library.search.text,
		selected = key_hash(m, m.library.wanted.? or_else m.library.selection),
		settings_open = m.popups.settings_open,
		pane = m.popups.pane,
	}
}

place_resume :: proc(m: ^Model, place: Place, now: f64) {
	if place.selected != "" do m.library.wanted = intern_key(m, place.selected)
	set_search(m, place.search, now)
	if place.settings_open do popup_open_settings(m, place.pane)
}
