package app

import "core:log"
import "../model"
import "../server"
import "../shell"
import "../updates"

updater_start :: proc(app: ^App) {
	paths := [shell.UPDATER_FILES]string {
		app_path(context.temp_allocator),
		server.options_from_environment(context.temp_allocator).binary,
	}
	for path in paths do shell.updater_sweep(path)
	shell.updater_open(&app.updater, paths, post_update_checked, app)
	app.fetch.source = app.options.updates
	online := app.fetch.source.build > 0
	if online do app.updater.fetch = fetch_update
	model.updates_start(&app.model, app.now, online)
}

updater_close :: proc(app: ^App) {
	updates.fetch_stop(&app.fetch)
	shell.updater_close(&app.updater)
}

updater_settle :: proc(app: ^App) {
	if app.quit || !updater_unseen(app) do return
	log.info("relaunching into the update while Kura is out of sight")
	app.relaunch = true
	app.quit = true
}

updater_unseen :: proc(app: ^App) -> bool {
	if app.quick_pick.paste != nil || app.model.library.copying != nil || mailbox_waiting(&app.mailbox) do return false
	if edits_open(app) do return false
	for host in app.hosts {
		if host.window != nil && host.window.visible do return false
	}
	return app.hosts[.Main].window != nil && model.updates_can_install_unseen(&app.model, app.now)
}

@(private = "file")
fetch_update :: proc(user: rawptr) -> (reached: bool, problem: string) {
	return updates.fetch(&(^App)(user).fetch)
}

@(private = "file")
post_update_checked :: proc(user: rawptr, checked: shell.Updater_Checked) {
	post(user, model.Update_Checked(checked))
}
