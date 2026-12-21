package app

import "core:log"
import "core:mem/virtual"
import "core:strings"
import win "core:sys/windows"
import "../model"
import "../shell"

LIBRARY_PICKER_TITLE :: "Choose a folder for your Kura library."

LIBRARY_PICKER_CHOOSE :: "Use Folder"

@(private = "file")
SHOWN_BY_WINDOWS :: 32

pick_folder_effect :: proc(app: ^App, fx: model.Fx_Pick_Folder) {
	if app.background {
		folder_picked(app, {app.fake_folder})
		return
	}
	request := shell.Pick_Request {
		owner  = win.HWND(app.hosts[.Main].window.hwnd),
		title  = LIBRARY_PICKER_TITLE,
		choose = LIBRARY_PICKER_CHOOSE,
		wanted = shell.Pick_Folder{fx.start},
	}
	shell.picker_open(&app.folder_picker, request, folder_picked, app)
}

folder_picked :: proc(user: rawptr, paths: []string) {
	path := len(paths) > 0 ? paths[0] : ""
	arena := model.new_msg_arena()
	post(user, model.Folder_Picked{arena = arena, path = strings.clone(path, virtual.arena_allocator(arena))})
}

open_effect :: proc(app: ^App, fx: model.Fx_Open) {
	if app.background {
		fake_text(&app.opened_target, fx.target)
		return
	}
	file := win.utf8_to_wstring(fx.target, context.temp_allocator)
	result := win.ShellExecuteW(nil, win.L("open"), file, nil, nil, win.SW_SHOWNORMAL)
	if uintptr(result) <= SHOWN_BY_WINDOWS do log.warnf("Windows couldn't open %s", fx.target)
}

fake_text :: proc(target: ^string, value: string) {
	next := strings.clone(value)
	delete(target^)
	target^ = next
}

settings_effects_close :: proc(app: ^App) {
	shell.picker_close(&app.folder_picker)
	fake_text(&app.fake_folder, "")
	fake_text(&app.opened_target, "")
	fake_text(&app.told, "")
}
