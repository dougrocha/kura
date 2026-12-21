package model

import "core:strconv"
import "core:strings"

VK_BACK :: 0x08
VK_TAB :: 0x09
VK_RETURN :: 0x0D
VK_SHIFT :: 0x10
VK_CONTROL :: 0x11
VK_MENU :: 0x12
VK_PAUSE :: 0x13
VK_ESCAPE :: 0x1B
VK_SPACE :: 0x20
VK_PRIOR :: 0x21
VK_NEXT :: 0x22
VK_END :: 0x23
VK_HOME :: 0x24
VK_LEFT :: 0x25
VK_UP :: 0x26
VK_RIGHT :: 0x27
VK_DOWN :: 0x28
VK_SNAPSHOT :: 0x2C
VK_INSERT :: 0x2D
VK_DELETE :: 0x2E
VK_0 :: 0x30
VK_9 :: 0x39
VK_A :: 0x41
VK_Z :: 0x5A
VK_LWIN :: 0x5B
VK_RWIN :: 0x5C
VK_F1 :: 0x70
VK_F2 :: 0x71
VK_F4 :: 0x73
VK_F12 :: 0x7B
VK_F24 :: 0x87
VK_LSHIFT :: 0xA0
VK_RMENU :: 0xA5
VK_OEM_1 :: 0xBA
VK_OEM_PLUS :: 0xBB
VK_OEM_COMMA :: 0xBC
VK_OEM_MINUS :: 0xBD
VK_OEM_PERIOD :: 0xBE
VK_OEM_2 :: 0xBF
VK_OEM_3 :: 0xC0
VK_OEM_4 :: 0xDB
VK_OEM_5 :: 0xDC
VK_OEM_6 :: 0xDD
VK_OEM_7 :: 0xDE

KEY_COMMANDS :: [6]Command{.Quick_Pick, .Add_Images, .Find, .Reload, .Rename, .Delete}

Key_Owner :: enum u8 {
	None,
	Windows,
	Kura,
}

Recorder_Input :: enum u8 {
	Record,
	Cancel,
	Clear,
	Reject,
}

Key_Assigned :: struct {}

Key_Reserved :: struct {
	combo: Key_Combo,
	owner: Key_Owner,
}

Key_Conflict :: struct {
	combo: Key_Combo,
	other: Command,
}

Key_Outcome :: union #no_nil {
	Key_Assigned,
	Key_Reserved,
	Key_Conflict,
}

key_combo :: proc(vk: u16, modifiers: Modifiers = {}) -> Key_Combo {
	return Key_Combo{vk = vk, modifiers = modifiers}
}

key_is_global :: proc(cmd: Command) -> bool {
	return cmd == .Quick_Pick
}

key_is_for_image :: proc(cmd: Command) -> bool {
	return cmd == .Rename || cmd == .Delete
}

@(private = "file")
Key_Info :: struct {
	title:   string,
	setting: string,
	combo:   Maybe(Key_Combo),
}

@(private = "file", rodata)
KEY_INFO := #partial [Command]Key_Info {
	.Quick_Pick = {"Quick Pick", "quick_pick", Key_Combo{'K', {.Ctrl, .Alt}}},
	.Add_Images = {"Add Images", "add_images", Key_Combo{'O', {.Ctrl}}},
	.Find       = {"Find", "find", Key_Combo{'F', {.Ctrl}}},
	.Reload     = {"Reload", "reload", Key_Combo{'R', {.Ctrl}}},
	.Rename     = {"Rename Image", "rename", Key_Combo{VK_F2, {}}},
	.Delete     = {"Delete Image", "delete", Key_Combo{VK_DELETE, {}}},
}

key_title :: proc(cmd: Command) -> string {
	return KEY_INFO[cmd].title
}

key_setting_name :: proc(cmd: Command) -> string {
	return KEY_INFO[cmd].setting
}

key_default :: proc(cmd: Command) -> Maybe(Key_Combo) {
	return KEY_INFO[cmd].combo
}

key_defaults :: proc() -> (keys: [Command]Maybe(Key_Combo)) {
	for cmd in KEY_COMMANDS do keys[cmd] = key_default(cmd)
	return
}

key_shown :: proc(s: Settings, cmd: Command) -> Maybe(Key_Combo) {
	if key_is_global(cmd) && !s.quick_pick_enabled do return nil
	return s.keys[cmd]
}

key_taken :: proc(m: ^Model, cmd: Command) -> bool {
	return key_is_global(cmd) && m.hotkey_taken
}

key_working :: proc(m: ^Model, cmd: Command) -> Maybe(Key_Combo) {
	return key_taken(m, cmd) ? nil : key_shown(m.settings, cmd)
}

key_is_default :: proc(s: Settings, cmd: Command) -> bool {
	return s.keys[cmd] == key_default(cmd)
}

key_can_restore_defaults :: proc(s: Settings) -> bool {
	for cmd in KEY_COMMANDS do if !key_is_default(s, cmd) do return true
	return !s.quick_pick_enabled
}

key_conflict :: proc(s: Settings, c: Key_Combo, excluding: Command) -> Command {
	for cmd in KEY_COMMANDS {
		if cmd != excluding && s.keys[cmd] == Maybe(Key_Combo)(c) do return cmd
	}
	return .None
}

key_match :: proc(s: Settings, c: Key_Combo) -> Command {
	for cmd in KEY_COMMANDS {
		if s.keys[cmd] != Maybe(Key_Combo)(c) do continue
		if key_is_global(cmd) && !s.quick_pick_enabled do continue
		return cmd
	}
	return .None
}

key_is_modifier :: proc(vk: u16) -> bool {
	switch vk {
	case VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN, VK_LSHIFT ..= VK_RMENU:
		return true
	}
	return false
}

key_is_function :: proc(vk: u16) -> bool {
	return vk >= VK_F1 && vk <= VK_F24
}

key_recorder_input :: proc(c: Key_Combo) -> Recorder_Input {
	if key_is_modifier(c.vk) do return .Reject
	if c.modifiers == {} {
		switch c.vk {
		case VK_ESCAPE:
			return .Cancel
		case VK_BACK:
			return .Clear
		}
	}
	if c.modifiers & {.Ctrl, .Alt, .Win} != {} do return .Record
	if key_is_function(c.vk) || c.vk == VK_DELETE || c.vk == VK_INSERT do return .Record
	return .Reject
}

key_reserved :: proc(c: Key_Combo) -> Key_Owner {
	if .Win in c.modifiers && win_key_is_taken(c.vk) do return .Windows
	for taken in WINDOWS_COMBOS do if taken == c do return .Windows
	for taken in KURA_COMBOS do if taken == c do return .Kura
	return .None
}

@(private = "file")
WINDOWS_COMBOS :: [?]Key_Combo {
	{VK_DELETE, {.Ctrl, .Alt}},
	{VK_ESCAPE, {.Ctrl, .Shift}},
	{VK_ESCAPE, {.Ctrl}},
	{VK_ESCAPE, {.Alt}},
	{VK_ESCAPE, {.Alt, .Shift}},
	{VK_TAB, {.Alt}},
	{VK_TAB, {.Alt, .Shift}},
	{VK_TAB, {.Ctrl, .Alt}},
	{VK_F4, {.Alt}},
	{VK_SPACE, {.Alt}},
	{VK_F12, {}},
	{VK_SNAPSHOT, {}},
	{VK_SNAPSHOT, {.Alt}},
}

@(private = "file")
KURA_COMBOS :: [?]Key_Combo {
	{'C', {.Ctrl}},
	{'V', {.Ctrl}},
	{'X', {.Ctrl}},
	{'A', {.Ctrl}},
	{'Z', {.Ctrl}},
	{'Y', {.Ctrl}},
	{VK_OEM_COMMA, {.Ctrl}},
}

@(private = "file")
win_key_is_taken :: proc(vk: u16) -> bool {
	switch vk {
	case VK_A ..= VK_Z, VK_0 ..= VK_9, VK_LEFT ..= VK_DOWN:
		return true
	case VK_TAB, VK_SPACE, VK_RETURN, VK_ESCAPE, VK_HOME, VK_PAUSE, VK_SNAPSHOT:
		return true
	case VK_OEM_PERIOD, VK_OEM_1, VK_OEM_COMMA, VK_OEM_PLUS, VK_OEM_MINUS, VK_OEM_2:
		return true
	}
	return false
}

@(private = "file")
Key_Name :: struct {
	vk:      u16,
	setting: string,
	label:   string,
}

@(private = "file")
KEY_NAMES :: [?]Key_Name {
	{VK_BACK, "backspace", "Backspace"},
	{VK_TAB, "tab", "Tab"},
	{VK_RETURN, "enter", "Enter"},
	{VK_PAUSE, "pause", "Pause"},
	{VK_ESCAPE, "escape", "Esc"},
	{VK_SPACE, "space", "Space"},
	{VK_PRIOR, "pgup", "PgUp"},
	{VK_NEXT, "pgdn", "PgDn"},
	{VK_END, "end", "End"},
	{VK_HOME, "home", "Home"},
	{VK_LEFT, "left", "Left"},
	{VK_UP, "up", "Up"},
	{VK_RIGHT, "right", "Right"},
	{VK_DOWN, "down", "Down"},
	{VK_SNAPSHOT, "printscreen", "PrtSc"},
	{VK_INSERT, "insert", "Ins"},
	{VK_DELETE, "delete", "Del"},
	{VK_OEM_1, ";", ";"},
	{VK_OEM_PLUS, "=", "="},
	{VK_OEM_COMMA, "comma", ","},
	{VK_OEM_MINUS, "-", "-"},
	{VK_OEM_PERIOD, ".", "."},
	{VK_OEM_2, "/", "/"},
	{VK_OEM_3, "`", "`"},
	{VK_OEM_4, "[", "["},
	{VK_OEM_5, "\\", "\\"},
	{VK_OEM_6, "]", "]"},
	{VK_OEM_7, "'", "'"},
}

@(private = "file")
MODIFIER_NAMES := [Modifier][2]string {
	.Win   = {"win", "Win"},
	.Ctrl  = {"ctrl", "Ctrl"},
	.Alt   = {"alt", "Alt"},
	.Shift = {"shift", "Shift"},
}

@(private = "file")
MODIFIER_ORDER :: [4]Modifier{.Win, .Ctrl, .Alt, .Shift}

@(private = "file")
write_key :: proc(b: ^strings.Builder, vk: u16, label: bool) {
	for name in KEY_NAMES {
		if name.vk == vk {
			strings.write_string(b, label ? name.label : name.setting)
			return
		}
	}
	switch {
	case (vk >= VK_A && vk <= VK_Z) || (vk >= VK_0 && vk <= VK_9):
		strings.write_byte(b, label || vk <= VK_9 ? u8(vk) : u8(vk) + ('a' - 'A'))
	case key_is_function(vk):
		strings.write_byte(b, label ? 'F' : 'f')
		strings.write_int(b, int(vk - VK_F1) + 1)
	case:
		strings.write_string(b, "vk")
		strings.write_int(b, int(vk))
	}
}

@(private = "file")
write_combo :: proc(b: ^strings.Builder, c: Key_Combo, label: bool) {
	for mod in MODIFIER_ORDER {
		if mod not_in c.modifiers do continue
		strings.write_string(b, MODIFIER_NAMES[mod][label ? 1 : 0])
		strings.write_byte(b, '+')
	}
	write_key(b, c.vk, label)
}

key_label :: proc(c: Key_Combo, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write_combo(&b, c, true)
	return strings.to_string(b)
}

key_write :: proc(b: ^strings.Builder, c: Key_Combo) {
	write_combo(b, c, false)
}

key_parse :: proc(text: string) -> (c: Key_Combo, ok: bool) {
	rest := strings.trim_space(text)
	if rest == "" do return
	for {
		plus := strings.index_byte(rest, '+')
		if plus <= 0 || plus == len(rest) - 1 do break
		part := rest[:plus]
		mod := parse_modifier(part) or_return
		c.modifiers += {mod}
		rest = rest[plus + 1:]
	}
	c.vk = parse_key(rest) or_return
	return c, true
}

@(private = "file")
parse_modifier :: proc(text: string) -> (mod: Modifier, ok: bool) {
	for candidate in Modifier {
		if strings.equal_fold(text, MODIFIER_NAMES[candidate][0]) do return candidate, true
	}
	if strings.equal_fold(text, "control") do return .Ctrl, true
	if strings.equal_fold(text, "super") do return .Win, true
	return
}

@(private = "file")
parse_key :: proc(text: string) -> (vk: u16, ok: bool) {
	for name in KEY_NAMES {
		if strings.equal_fold(text, name.setting) do return name.vk, true
	}
	switch strings.to_lower(text, context.temp_allocator) {
	case "del":
		return VK_DELETE, true
	case "esc":
		return VK_ESCAPE, true
	case "return":
		return VK_RETURN, true
	case ",":
		return VK_OEM_COMMA, true
	case "+":
		return VK_OEM_PLUS, true
	}
	if len(text) == 1 {
		ch := text[0]
		switch ch {
		case 'a' ..= 'z':
			return u16(ch - 'a' + 'A'), true
		case 'A' ..= 'Z', '0' ..= '9':
			return u16(ch), true
		}
		return
	}
	if (text[0] == 'f' || text[0] == 'F') && len(text) <= 3 {
		n := strconv.parse_int(text[1:], 10) or_return
		if n < 1 || n > 24 do return
		return u16(VK_F1 + n - 1), true
	}
	if strings.has_prefix(text, "vk") {
		n := strconv.parse_int(text[2:], 10) or_return
		if n <= 0 || n > 0xFE do return
		return u16(n), true
	}
	return
}

key_hotkey_effect :: proc(s: Settings) -> Fx_Hotkey {
	if !s.quick_pick_enabled do return Fx_Hotkey{}
	return Fx_Hotkey{combo = s.keys[.Quick_Pick]}
}

keys_assign :: proc(m: ^Model, cmd: Command, c: Maybe(Key_Combo)) -> Key_Outcome {
	next := m.settings
	recorded, has := c.?
	if !has {
		if key_is_global(cmd) {
			next.quick_pick_enabled = false
		} else {
			next.keys[cmd] = nil
		}
		settings_update(m, next)
		return Key_Assigned{}
	}
	if owner := key_reserved(recorded); owner != .None do return Key_Reserved{combo = recorded, owner = owner}
	if other := key_conflict(m.settings, recorded, cmd); other != .None do return Key_Conflict{combo = recorded, other = other}
	next.keys[cmd] = recorded
	if key_is_global(cmd) do next.quick_pick_enabled = true
	settings_update(m, next)
	return Key_Assigned{}
}

keys_replace :: proc(m: ^Model, cmd: Command, conflict: Key_Conflict) {
	next := m.settings
	next.keys[conflict.other] = nil
	if key_is_global(conflict.other) do next.quick_pick_enabled = false
	next.keys[cmd] = conflict.combo
	if key_is_global(cmd) do next.quick_pick_enabled = true
	settings_update(m, next)
}

keys_reset_all :: proc(m: ^Model) {
	next := m.settings
	next.keys = key_defaults()
	next.quick_pick_enabled = true
	settings_update(m, next)
}
