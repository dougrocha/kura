package app

import "../model"
import "../net"
import "../server"
import "../shell"

effects_run :: proc(app: ^App) {
	effects := &app.model.effects
	for i := 0; i < len(effects); i += 1 {
		run_effect(app, effects[i])
	}
	clear(effects)
}

run_effect :: proc(app: ^App, effect: model.Effect) {
	switch fx in effect {
	case model.Fx_Http:
		if !harness_answers(app, fx) do http_effect(app, fx)
	case model.Fx_Http_Stop:
		net.stop(&app.net, fx.call, fx.generation)
	case model.Fx_Events:
		if fx.follow do net.events_follow(&app.net.events, fx.url)
		else do net.events_stop(&app.net.events)
	case model.Fx_Server:
		server_effect(app)
	case model.Fx_Timer:
		timer_set(&app.timers, fx, app.now)
	case model.Fx_Window:
		window_effect(app, fx)
	case model.Fx_Persist:
		persist_effect(app, fx)
	case model.Fx_Pick_Files:
		pick_files_effect(app)
	case model.Fx_Clipboard_Read:
		clipboard_add_effect(app)
	case model.Fx_Convert:
		convert_effect(app, fx)
	case model.Fx_Convert_Stop:
		convert_stop_effect(app)
	case model.Fx_Facts:
		facts_effect(app, fx)
	case model.Fx_Clipboard_Write:
		copy_effect(app, fx)
	case model.Fx_Drag:
		drag_effect(app, fx)
	case model.Fx_Pick_Folder:
		pick_folder_effect(app, fx)
	case model.Fx_Ocr:
		read_text_effect(app, fx)
	case model.Fx_Paste:
		paste_effect(app, fx)
	case model.Fx_Notify:
		notify_effect(app, fx)
	case model.Fx_Hotkey:
		hotkey_effect(app, fx)
	case model.Fx_Autostart:
		autostart_effect(app, fx)
	case model.Fx_Tray:
		tray_effect(app, fx)
	case model.Fx_Check_Updates:
		shell.updater_check(&app.updater, fx.online)
	case model.Fx_Open:
		open_effect(app, fx)
	}
}

server_effect :: proc(app: ^App) {
	server.stop(&app.server)
	mailbox_discard_server(&app.mailbox)
	server.start(&app.server, server.options_from_environment(context.temp_allocator), post, app)
}

window_effect :: proc(app: ^App, fx: model.Fx_Window) {
	switch fx.action {
	case .Show_Main:
		host_show(app, &app.hosts[.Main], true)
	case .Hide_Main:
		host_put_away(app, &app.hosts[.Main])
	case .Toggle_Main:
		host_toggle(app, &app.hosts[.Main])
	case .Focus_Search:
		host_show(app, &app.hosts[.Main], true)
		app.focus_search = true
	case .Show_Quick_Pick:
		quick_pick_show(app)
	case .Hide_Quick_Pick:
		quick_pick_hide(app)
	case .Quit:
		app.quit = true
	case .Relaunch:
		app.relaunch = true
		app.quit = true
	}
}
