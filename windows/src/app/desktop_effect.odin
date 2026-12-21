package app

import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "../model"
import "../shell"
import "veil:platform"

REGISTRY_VARIABLE :: "KURA_APP_REGISTRY"

NOT_ANSWERING :: "Kura is already open but isn't responding.\n\nEnd Kura in Task Manager, then open it again."

TOLD_BY :: "Quick Pick"

AUTOSTART_FAILED :: "Couldn't change whether Kura starts with Windows"

Handed :: struct {
	show:  bool,
	links: [dynamic]string,
}

instance_open :: proc(app: ^App) -> shell.Claim {
	scope := persist_places(app.options, context.temp_allocator).settings_folder
	claim := shell.Claim.First
	if scope != "" && app.options.harness == "" {
		claim = shell.instance_claim(&app.instance, {
			scope = scope,
			give = {show = !app.options.tray || len(app.options.links) > 0, links = app.options.links[:]},
			replace = app.options.resume,
			quiet = app.background,
			patience = shell.INSTANCE_PATIENCE,
			user = app,
			on_handover = handover_received,
		})
	}
	if claim != .First do return claim
	handover_keep(app, {links = app.options.links[:]})
	if keys, exe, ok := startup_place(app); ok && !shell.link_scheme_register(keys, exe) do log.warn("couldn't register kura:// links")
	return claim
}

instance_close :: proc(app: ^App) {
	shell.instance_release(&app.instance)
	for link in app.handed.links do delete(link)
	delete(app.handed.links)
	app.handed = {}
}

starts_hidden :: proc(app: ^App) -> bool {
	return app.options.tray && app.tray_visible && len(app.handed.links) == 0
}

handover_received :: proc(user: rawptr, given: shell.Handover) -> bool {
	app := (^App)(user)
	if app.quit do return false
	log.infof("another launch asked: show %v, %d links", given.show, len(given.links))
	handover_keep(app, given)
	wake_loop(app)
	return true
}

handover_take :: proc(app: ^App) {
	if app.handed.show {
		app.handed.show = false
		model.command(&app.model, .Show_Main_Window, app.now)
	}
	if model.is_starting(&app.model) do return
	for link in app.handed.links {
		arena := model.new_msg_arena()
		url := strings.clone(link, virtual.arena_allocator(arena))
		model.update(&app.model, model.Link_Opened{arena = arena, url = url}, app.now)
		delete(link)
	}
	clear(&app.handed.links)
}

tray_effect :: proc(app: ^App, fx: model.Fx_Tray) {
	if !fx.visible {
		tray_close(app)
		return
	}
	app.tray_visible = tray_open(app)
}

notify_effect :: proc(app: ^App, fx: model.Fx_Notify) {
	if app.background && app.tray_shell.notify == nil {
		fake_text(&app.told, fx.text)
		return
	}
	if tray_open(app) && shell.tray_tell(&app.tray, TOLD_BY, fx.text, fx.kind == .Error) do return
	if !app.tray_visible do shell.tray_hide(&app.tray)
	model.show(&app.model, fx.text, fx.kind, app.now)
}

@(private = "file")
tray_open :: proc(app: ^App) -> bool {
	calls := app.tray_shell
	if calls.notify == nil {
		if app.background do return false
		calls = shell.TRAY_SHELL
	}
	return shell.tray_show(&app.tray, {
		icon = APP_ICON,
		shell = calls,
		user = app,
		state = tray_state,
		on_event = tray_event,
	})
}

tray_close :: proc(app: ^App) {
	shell.tray_hide(&app.tray)
	app.tray_visible = false
}

tray_state :: proc(user: rawptr) -> (state: shell.Tray_State) {
	app := (^App)(user)
	autostart_follow(app)
	state.start_with_windows = app.model.settings.start_with_windows
	state.dark = app_look(app).dark
	combo, works := model.key_working(&app.model, .Quick_Pick).?
	if works do state.quick_pick_keys = model.key_label(combo, context.temp_allocator)
	return
}

tray_event :: proc(user: rawptr, event: shell.Tray_Event) {
	app := (^App)(user)
	now := platform.now()
	switch event {
	case .Frame:
		tick(app, now)
		return
	case .Toggle:
		model.emit(&app.model, model.Fx_Window{action = .Toggle_Main})
	case .Start_With_Windows:
		next := app.model.settings
		next.start_with_windows = !next.start_with_windows
		model.settings_update(&app.model, next)
	case .Told:
		if !app.tray_visible do shell.tray_hide(&app.tray)
		return
	case .Lost:
		model.emit(&app.model, model.Fx_Tray{visible = false})
		if !app.hosts[.Main].window.visible do model.command(&app.model, .Show_Main_Window, now)
	case .Show:
		model.command(&app.model, .Show_Main_Window, now)
	case .Quick_Pick:
		model.command(&app.model, .Quick_Pick, now)
	case .Add_From_Clipboard:
		model.command(&app.model, .Show_Main_Window, now)
		model.command(&app.model, .Add_From_Clipboard, now)
	case .Settings:
		model.command(&app.model, .Open_Settings, now)
	case .Quit:
		model.command(&app.model, .Quit, now)
	case .None:
	}
	wake_loop(app)
}

autostart_effect :: proc(app: ^App, fx: model.Fx_Autostart) {
	keys, exe, ok := startup_place(app)
	if !ok || shell.autostart_set(keys, exe, fx.enabled) do return
	model.settings_learn_autostart(&app.model, shell.autostart_works(keys))
	model.show(&app.model, AUTOSTART_FAILED, .Error, app.now)
}

autostart_follow :: proc(app: ^App) {
	keys, _, ok := startup_place(app)
	if ok do model.settings_learn_autostart(&app.model, shell.autostart_works(keys))
}

autostart_start :: proc(app: ^App) {
	keys, _, ok := startup_place(app)
	if ok && shell.autostart_blocked(keys) do model.settings_learn_autostart(&app.model, false)
}

startup_place :: proc(app: ^App) -> (keys: shell.Startup_Keys, exe: string, ok: bool) {
	exe = shell.startup_exe() or_return
	root := os.get_env(REGISTRY_VARIABLE, context.temp_allocator)
	if root != "" do return shell.startup_keys_under(root, context.temp_allocator), exe, true
	return shell.STARTUP_KEYS, exe, !app.background
}

@(private = "file")
handover_keep :: proc(app: ^App, given: shell.Handover) {
	app.handed.show |= given.show
	for link in given.links do append(&app.handed.links, strings.clone(link))
}

wake_loop :: proc(app: ^App) {
	if app.platform.wake_hwnd != nil do platform.wake(&app.platform)
}
