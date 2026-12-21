package app

import "core:log"
import win "core:sys/windows"
import "../model"
import "../shell"
import "veil:platform"

Hotkey_State :: struct {
	key:            shell.Hotkey,
	shell:          shell.Hotkey_Shell,
	wanted:         Maybe(model.Key_Combo),
	asked:          Maybe(model.Key_Combo),
	stale:          bool,
	recorder_build: u64,
	rival:          Maybe(model.Key_Combo),
}

@(private = "file")
PRETEND_SHELL :: shell.Hotkey_Shell {
	register   = pretend_register,
	unregister = pretend_unregister,
}

@(private = "file", rodata)
HOTKEY_MODIFIERS := [model.Modifier]shell.Hotkey_Modifier {
	.Ctrl  = .Ctrl,
	.Alt   = .Alt,
	.Shift = .Shift,
	.Win   = .Win,
}

hotkey_keys :: proc(combo: model.Key_Combo) -> shell.Hotkey_Keys {
	keys := shell.Hotkey_Keys {
		vk = combo.vk,
	}
	for modifier in combo.modifiers do keys.modifiers += {HOTKEY_MODIFIERS[modifier]}
	return keys
}

hotkey_effect :: proc(app: ^App, fx: model.Fx_Hotkey) {
	app.hotkey.wanted = fx.combo
	app.hotkey.stale = true
}

hotkey_settle :: proc(app: ^App) {
	s := &app.hotkey
	if app.quit do return
	target := hotkey_recording(app) ? nil : s.wanted
	if !s.stale && target == s.asked do return
	s.stale = false
	s.asked = target
	combo, some := target.?
	if !some {
		shell.hotkey_set(&s.key, nil)
		return
	}
	if !hotkey_ready(app) do return
	error := shell.hotkey_set(&s.key, hotkey_keys(combo))
	if error != .SUCCESS do log.infof("%s can't open Quick Pick: %v", model.key_label(combo, context.temp_allocator), error)
	post(app, model.Hotkey_Registered{ok = error == .SUCCESS})
}

hotkey_recording :: proc(app: ^App) -> bool {
	host := &app.hosts[.Main]
	return app.hotkey.recorder_build != 0 && app.hotkey.recorder_build == host.gui.build && host_drawable(host)
}

hotkey_close :: proc(app: ^App) {
	shell.hotkey_close(&app.hotkey.key)
	app.hotkey.asked = nil
}

hotkey_pretend_rival :: proc(app: ^App, rival: Maybe(model.Key_Combo)) {
	app.hotkey.rival = rival
	app.hotkey.stale = true
	shell.hotkey_set(&app.hotkey.key, nil)
}

@(private = "file")
hotkey_ready :: proc(app: ^App) -> bool {
	calls := app.hotkey.shell
	if calls.register == nil do calls = app.background ? PRETEND_SHELL : shell.HOTKEY_SHELL
	return shell.hotkey_open(&app.hotkey.key, {shell = calls, user = app, on_press = hotkey_pressed})
}

@(private = "file")
hotkey_pressed :: proc(user: rawptr) {
	app := (^App)(user)
	model.command(&app.model, .Quick_Pick, platform.now())
	wake_loop(app)
}

@(private = "file")
pretend_register :: proc(user: rawptr, hwnd: win.HWND, keys: shell.Hotkey_Keys) -> win.System_Error {
	rival, held := (^App)(user).hotkey.rival.?
	return held && hotkey_keys(rival) == keys ? .HOTKEY_ALREADY_REGISTERED : .SUCCESS
}

@(private = "file")
pretend_unregister :: proc(user: rawptr, hwnd: win.HWND) {}
