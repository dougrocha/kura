package uitest

import "core:reflect"
import "core:strings"

import "veil:input"

Mod_Key :: struct {
	name: string,
	mod:  input.Mod,
	key:  input.Key,
}

@(rodata)
MOD_KEYS := [?]Mod_Key {
	{"Ctrl", .Ctrl, .Ctrl},
	{"Alt", .Alt, .Alt},
	{"Shift", .Shift, .Shift},
	{"Win", .Win, .Left_Win},
}

@(private = "file")
Punctuation :: struct {
	key:            input.Key,
	plain, shifted: rune,
}

@(private = "file", rodata)
PUNCTUATION := [?]Punctuation {
	{.Space, ' ', ' '},
	{.Semicolon, ';', ':'},
	{.Equals, '=', '+'},
	{.Comma, ',', '<'},
	{.Minus, '-', '_'},
	{.Period, '.', '>'},
	{.Slash, '/', '?'},
	{.Grave, '`', '~'},
	{.Left_Bracket, '[', '{'},
	{.Backslash, '\\', '|'},
	{.Right_Bracket, ']', '}'},
	{.Quote, '\'', '"'},
}

@(private = "file")
SHIFTED_DIGITS :: ")!@#$%^&*("

parse_combo :: proc(text: string) -> (combo: input.Key_Combo, ok: bool) {
	rest := text
	prefixes: for {
		for m in MOD_KEYS {
			n := len(m.name)
			if len(rest) <= n + 1 || rest[n] != '+' || !strings.equal_fold(rest[:n], m.name) do continue
			if m.mod in combo.mods do return {}, false
			combo.mods += {m.mod}
			rest = rest[n + 1:]
			continue prefixes
		}
		break
	}
	combo.key, ok = parse_key(rest)
	return
}

write_combo :: proc(b: ^strings.Builder, combo: input.Key_Combo) {
	for m in MOD_KEYS {
		if m.mod not_in combo.mods do continue
		strings.write_string(b, m.name)
		strings.write_byte(b, '+')
	}
	if combo.key >= .N0 && combo.key <= .N9 {
		strings.write_byte(b, '0' + u8(combo.key) - u8(input.Key.N0))
		return
	}
	name, _ := reflect.enum_name_from_value(combo.key)
	strings.write_string(b, name)
}

combo_of_rune :: proc(r: rune) -> (combo: input.Key_Combo, ok: bool) {
	switch r {
	case 'a' ..= 'z':
		return {key = input.Key(r - 'a' + 'A')}, true
	case 'A' ..= 'Z':
		return {key = input.Key(r), mods = {.Shift}}, true
	case '0' ..= '9':
		return {key = input.Key(r)}, true
	case '\n', '\r':
		return {key = .Enter}, true
	case '\t':
		return {key = .Tab}, true
	}
	if digit := strings.index_rune(SHIFTED_DIGITS, r); digit >= 0 {
		return {key = input.Key(int(input.Key.N0) + digit), mods = {.Shift}}, true
	}
	for p in PUNCTUATION {
		if p.plain == r do return {key = p.key}, true
		if p.shifted == r do return {key = p.key, mods = {.Shift}}, true
	}
	return {}, false
}

rune_of_combo :: proc(combo: input.Key_Combo) -> (r: rune, ok: bool) {
	if combo.mods - {.Shift} != {} do return 0, false
	shift := .Shift in combo.mods
	if combo.key >= .A && combo.key <= .Z {
		letter := rune(combo.key)
		return letter if shift else letter - 'A' + 'a', true
	}
	if combo.key >= .N0 && combo.key <= .N9 {
		digit := int(combo.key) - int(input.Key.N0)
		shifted := SHIFTED_DIGITS
		return rune(shifted[digit]) if shift else rune('0' + digit), true
	}
	for p in PUNCTUATION {
		if p.key == combo.key do return p.shifted if shift else p.plain, true
	}
	return 0, false
}

@(private = "file")
parse_key :: proc(text: string) -> (key: input.Key, ok: bool) {
	for field in reflect.enum_fields_zipped(input.Key) {
		candidate := input.Key(field.value)
		if candidate == .None do continue
		if strings.equal_fold(field.name, text) || strings.equal_fold(input.key_name(candidate), text) {
			return candidate, true
		}
	}
	return .None, false
}
