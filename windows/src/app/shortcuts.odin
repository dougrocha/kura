package app

import "../model"
import "veil:input"
import "veil:ui"

@(private = "file", rodata)
MODIFIERS := [input.Mod]model.Modifier {
	.Ctrl  = .Ctrl,
	.Shift = .Shift,
	.Alt   = .Alt,
	.Win   = .Win,
}

key_combo_from :: proc(key: input.Key, mods: input.Mods) -> model.Key_Combo {
	combo := model.Key_Combo {
		vk = u16(key),
	}
	for mod in mods do combo.modifiers += {MODIFIERS[mod]}
	return combo
}

key_combo_shown :: proc(combo: model.Key_Combo) -> input.Key_Combo {
	shown := input.Key_Combo {
		key = input.Key(combo.vk),
	}
	for modifier, mod in MODIFIERS do if modifier in combo.modifiers do shown.mods += {mod}
	return shown
}

shortcut_command :: proc(settings: model.Settings, combo: model.Key_Combo) -> model.Command {
	if combo.modifiers == {.Ctrl} {
		switch combo.vk {
		case u16(input.Key.C):
			return .Copy
		case u16(input.Key.V):
			return .Add_From_Clipboard
		case u16(input.Key.Comma):
			return .Open_Settings
		}
	}
	return model.key_match(settings, combo)
}

shortcuts_route :: proc(app: ^App, c: ^ui.Context, events: []input.Event) {
	for event in events {
		key, is_key := event.(input.Key_Event)
		if !is_key || !key.down || key.repeat do continue
		command := shortcut_command(app.model.settings, key_combo_from(key.key, key.mods))
		if command == .None || model.key_is_global(command) do continue
		if model.key_is_for_image(command) && typing(c) do continue
		if ui.shortcut(c, {key = key.key, mods = key.mods}) do model.command(&app.model, command, app.now)
	}
}

@(private = "file")
typing :: proc(c: ^ui.Context) -> bool {
	focused, found := c.states[c.focus]
	return found && .Text_Input in focused.flags
}
