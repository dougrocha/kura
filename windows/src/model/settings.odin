package model

import "core:strconv"
import "core:strings"

SETTINGS_VERSION :: 1
SIDEBAR_WIDTH :: 260

Config_Key :: enum u8 {
	Library,
	Close_After_Copy,
}

Settings_Problem :: struct {
	line:    int,
	message: string,
}

settings_default :: proc() -> Settings {
	return Settings {
		appearance = .Auto,
		use_system_accent = true,
		disable_animations = false,
		play_gifs = .When_Selected,
		keys = key_defaults(),
		quick_pick_enabled = false,
		show_tray_icon = true,
		minimize_to_tray_on_quit = true,
		restore_window_position = true,
		start_with_windows = false,
		updates = .Automatically,
		sidebar_width = SIDEBAR_WIDTH,
	}
}

settings_hides_to_tray :: proc(s: Settings) -> bool {
	return s.show_tray_icon && s.minimize_to_tray_on_quit
}

settings_close_action :: proc(s: Settings) -> Window_Action {
	return settings_hides_to_tray(s) ? .Hide_Main : .Quit
}

settings_restored_placement :: proc(s: Settings) -> Maybe(Window_Placement) {
	if !s.restore_window_position || !s.placement.saved do return nil
	if s.placement.width <= 0 || s.placement.height <= 0 do return nil
	return s.placement
}

settings_apply :: proc(m: ^Model) {
	emit(m, Fx_Tray{visible = m.settings.show_tray_icon})
	emit(m, Fx_Autostart{enabled = m.settings.start_with_windows})
	emit(m, key_hotkey_effect(m.settings))
}

settings_update :: proc(m: ^Model, next: Settings) {
	before := m.settings
	if before == next do return
	m.settings = next
	m.revision += 1
	if before.show_tray_icon != next.show_tray_icon do emit(m, Fx_Tray{visible = next.show_tray_icon})
	if before.start_with_windows != next.start_with_windows do emit(m, Fx_Autostart{enabled = next.start_with_windows})
	if key_hotkey_effect(before) != key_hotkey_effect(next) {
		m.hotkey_taken = false
		emit(m, key_hotkey_effect(next))
	}
	emit(m, Fx_Persist{target = .Settings})
}

settings_learn_autostart :: proc(m: ^Model, enabled: bool) {
	if m.settings.start_with_windows == enabled do return
	m.settings.start_with_windows = enabled
	m.revision += 1
	emit(m, Fx_Persist{target = .Settings})
}

settings_remember_window :: proc(m: ^Model, placement: Window_Placement, sidebar_width: f32) {
	next := m.settings
	next.placement = placement
	next.placement.saved = true
	next.sidebar_width = sidebar_width
	settings_update(m, next)
}

settings_hides_after_copy :: proc(m: ^Model) -> bool {
	if wanted, waiting := m.close_after_copy_wanted.?; waiting do return wanted
	config, known := m.config.?
	return !known || config.close_after_copy
}

settings_set_close_after_copy :: proc(m: ^Model, on: bool) {
	m.close_after_copy_wanted = on
	m.revision += 1
	request(m, .Settings, Patch_Config{key = "pick.close_after_copy", value = on ? "true" : "false"}, item = int(Config_Key.Close_After_Copy))
}

settings_choose_library :: proc(m: ^Model) {
	start := ""
	if config, ok := m.config.?; ok do start = config.library_folder
	emit(m, Fx_Pick_Folder{start = fx_string(start)})
}

settings_use_default_library :: proc(m: ^Model) {
	request(m, .Settings, Patch_Config{key = "library", value = nil}, item = int(Config_Key.Library))
}

settings_refresh_config :: proc(m: ^Model) {
	request(m, .Settings, Get_Config{})
}

settings_on_config_loaded :: proc(m: ^Model, loaded: Config_Loaded, now: f64) {
	free_msg_arena(m.config_arena)
	m.config_arena = loaded.arena
	m.config = loaded.config
	if loaded.tag.call != typeid_of(Patch_Config) {
		if ready, ok := m.library.connection.(Ready); !ok || !ready.owned do return
		keep_folder(m, &m.library.folder, loaded.config.library_folder)
		keep_folder(m, &m.library.thumbnail_dir, loaded.config.thumbnail_folder)
		return
	}
	replace_string(&m.config_error, "")
	switch Config_Key(loaded.tag.item) {
	case .Library:
		restart_server(m, now)
	case .Close_After_Copy:
		if m.close_after_copy_wanted == loaded.config.close_after_copy do m.close_after_copy_wanted = nil
	}
}

settings_on_folder_picked :: proc(m: ^Model, picked: Folder_Picked) {
	if picked.path == "" do return
	request(m, .Settings, Patch_Config{key = "library", value = fx_string(picked.path)}, item = int(Config_Key.Library))
}

settings_on_request_failed :: proc(m: ^Model, failed: Request_Failed) {
	if failed.tag.call != typeid_of(Patch_Config) do return
	replace_string(&m.config_error, error_text(failed.error))
	if failed.tag.item == int(Config_Key.Close_After_Copy) do m.close_after_copy_wanted = nil
}

settings_destroy :: proc(m: ^Model) {
	free_msg_arena(m.config_arena)
	m.config_arena = nil
	m.config = nil
	m.close_after_copy_wanted = nil
	replace_string(&m.config_error, "")
	delete(m.popups.sheets)
	m.popups.sheets = nil
}

sheet_shown :: proc(m: ^Model, kind: Sheet_Kind) -> bool {
	for sheet in m.popups.sheets do if sheet.kind == kind do return true
	return false
}

sheet_push :: proc(m: ^Model, sheet: Sheet) {
	if sheet_shown(m, sheet.kind) do return
	append(&m.popups.sheets, sheet)
	m.revision += 1
}

sheet_drop :: proc(m: ^Model, kind: Sheet_Kind) {
	#reverse for sheet, i in m.popups.sheets do if sheet.kind == kind do ordered_remove(&m.popups.sheets, i)
	m.revision += 1
}

popup_open_settings :: proc(m: ^Model, pane: Settings_Pane) {
	m.popups.settings_open = true
	m.popups.pane = pane
	m.revision += 1
}

settings_close :: proc(m: ^Model) {
	m.popups.settings_open = false
	m.revision += 1
}

settings_open :: proc(m: ^Model) {
	if !m.popups.settings_open do replace_string(&m.config_error, "")
	m.popups.settings_open = true
	emit(m, Fx_Window{action = .Show_Main})
	settings_refresh_config(m)
}

@(private = "file")
APPEARANCE_NAMES := [Appearance]string {
	.Auto  = "auto",
	.Light = "light",
	.Dark  = "dark",
}

@(private = "file")
PLAY_GIFS_NAMES := [Play_Gifs]string {
	.Always        = "always",
	.When_Selected = "when_selected",
	.Never         = "never",
}

@(private = "file")
UPDATE_NAMES := [Update_Check]string {
	.Automatically = "automatic",
	.Never         = "manual",
}

@(private = "file")
NAME_COLUMN :: 25

@(private = "file")
write_line :: proc(b: ^strings.Builder, name: string, value: string, note := "") {
	strings.write_string(b, name)
	for _ in len(name) ..< NAME_COLUMN - 1 do strings.write_byte(b, ' ')
	strings.write_string(b, " = ")
	strings.write_string(b, value)
	if note != "" {
		strings.write_string(b, " # ")
		strings.write_string(b, note)
	}
	strings.write_byte(b, '\n')
}

@(private = "file")
write_bool :: proc(b: ^strings.Builder, name: string, value: bool) {
	write_line(b, name, value ? "true" : "false")
}

@(private = "file")
write_number :: proc(b: ^strings.Builder, name: string, value: int) {
	buf: [32]u8
	write_line(b, name, strconv.write_int(buf[:], i64(value), 10))
}

settings_write :: proc(b: ^strings.Builder, s: Settings) {
	strings.write_string(b, "#\n# Kura settings\n#\n\n")
	write_number(b, "version", SETTINGS_VERSION)
	strings.write_string(b, "\n\n# General\n\n")
	write_line(b, "theme", APPEARANCE_NAMES[s.appearance], "auto | dark | light")
	write_bool(b, "use_system_accent_color", s.use_system_accent)
	write_bool(b, "disable_animations", s.disable_animations)
	write_line(b, "play_gifs", PLAY_GIFS_NAMES[s.play_gifs], "always | when_selected | never")
	write_bool(b, "restore_window_position", s.restore_window_position)
	write_bool(b, "start_with_windows", s.start_with_windows)
	strings.write_string(b, "\n[quick_pick]\n")
	write_bool(b, "enabled", s.quick_pick_enabled)
	strings.write_string(b, "\n[updates]\n")
	write_line(b, "check_frequency", UPDATE_NAMES[s.updates], "automatic | manual")
	strings.write_string(b, "\n[win32]\n")
	write_bool(b, "show_tray_icon", s.show_tray_icon)
	write_bool(b, "minimize_to_tray_on_quit", s.minimize_to_tray_on_quit)
	strings.write_string(b, "\n[window]\n")
	write_number(b, "sidebar_width", int(s.sidebar_width))
	if s.placement.saved {
		write_number(b, "x", int(s.placement.x))
		write_number(b, "y", int(s.placement.y))
		write_number(b, "width", int(s.placement.width))
		write_number(b, "height", int(s.placement.height))
		write_bool(b, "maximized", s.placement.maximized)
	}
	strings.write_string(b, "\n[keybinds]\n")
	for cmd in KEY_COMMANDS {
		value := ""
		if c, ok := s.keys[cmd].?; ok {
			key_text := strings.builder_make(context.temp_allocator)
			key_write(&key_text, c)
			value = strings.to_string(key_text)
		}
		write_line(b, key_setting_name(cmd), value)
	}
}

settings_parse :: proc(text: string, allocator := context.allocator) -> (s: Settings, problems: [dynamic]Settings_Problem) {
	s = settings_default()
	problems = make([dynamic]Settings_Problem, allocator)
	section := ""
	line_number := 0
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		line_number += 1
		line := strip_comment(raw)
		if line == "" do continue
		if line[0] == '[' {
			if line[len(line) - 1] != ']' {
				append(&problems, Settings_Problem{line_number, "a section needs a closing ]"})
				continue
			}
			section = strings.trim_space(line[1:len(line) - 1])
			if section == "*" do section = ""
			continue
		}
		eq := strings.index_byte(line, '=')
		if eq < 0 {
			append(&problems, Settings_Problem{line_number, "expected name = value"})
			continue
		}
		name := strings.trim_space(line[:eq])
		value := strings.trim_space(line[eq + 1:])
		if message := apply_setting(&s, section, name, value); message != "" {
			append(&problems, Settings_Problem{line_number, message})
		}
	}
	if !s.placement.saved do s.placement = {}
	return
}

@(private = "file")
strip_comment :: proc(raw: string) -> string {
	line := raw
	for i in 0 ..< len(line) {
		if line[i] != '#' do continue
		if i == 0 || line[i - 1] == ' ' || line[i - 1] == '\t' {
			line = line[:i]
			break
		}
	}
	return strings.trim_space(line)
}

@(private = "file")
BAD_VALUE :: "the value is not one this setting takes"

@(private = "file")
apply_setting :: proc(s: ^Settings, section, name, value: string) -> string {
	switch section {
	case "":
		switch name {
		case "version":
			_, ok := strconv.parse_int(value, 10)
			return ok ? "" : BAD_VALUE
		case "theme":
			return parse_enum(&s.appearance, APPEARANCE_NAMES, value)
		case "use_system_accent_color":
			return parse_bool(&s.use_system_accent, value)
		case "disable_animations":
			return parse_bool(&s.disable_animations, value)
		case "play_gifs":
			return parse_enum(&s.play_gifs, PLAY_GIFS_NAMES, value)
		case "restore_window_position":
			return parse_bool(&s.restore_window_position, value)
		case "start_with_windows":
			return parse_bool(&s.start_with_windows, value)
		}
	case "quick_pick":
		if name == "enabled" do return parse_bool(&s.quick_pick_enabled, value)
	case "updates":
		if name == "check_frequency" do return parse_enum(&s.updates, UPDATE_NAMES, value)
	case "win32":
		switch name {
		case "show_tray_icon":
			return parse_bool(&s.show_tray_icon, value)
		case "minimize_to_tray_on_quit":
			return parse_bool(&s.minimize_to_tray_on_quit, value)
		}
	case "window":
		return apply_window(s, name, value)
	case SETTINGS_DEVICES_SECTION:
		return ""
	case "keybinds":
		for cmd in KEY_COMMANDS {
			if name != key_setting_name(cmd) do continue
			if value == "" {
				s.keys[cmd] = nil
				return ""
			}
			c, ok := key_parse(value)
			if !ok do return "the shortcut is not one Kura can read"
			s.keys[cmd] = c
			return ""
		}
	}
	return "Kura has no such setting"
}

@(private = "file")
apply_window :: proc(s: ^Settings, name, value: string) -> string {
	if name == "maximized" do return parse_bool(&s.placement.maximized, value)
	n, ok := strconv.parse_int(value, 10)
	if !ok || n < int(min(i32)) || n > int(max(i32)) do return BAD_VALUE
	switch name {
	case "sidebar_width":
		if n <= 0 do return BAD_VALUE
		s.sidebar_width = f32(n)
		return ""
	case "x":
		s.placement.x = i32(n)
	case "y":
		s.placement.y = i32(n)
	case "width":
		s.placement.width = i32(n)
	case "height":
		s.placement.height = i32(n)
	case:
		return "Kura has no such setting"
	}
	s.placement.saved = true
	return ""
}

@(private = "file")
parse_bool :: proc(out: ^bool, value: string) -> string {
	switch value {
	case "true":
		out^ = true
	case "false":
		out^ = false
	case:
		return BAD_VALUE
	}
	return ""
}

@(private = "file")
parse_enum :: proc(out: ^$E, names: [E]string, value: string) -> string {
	for name, e in names {
		if name == value {
			out^ = e
			return ""
		}
	}
	return BAD_VALUE
}
