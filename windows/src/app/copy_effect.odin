package app

import "core:log"
import "core:os"
import win "core:sys/windows"
import "../model"
import "../shell"

foreign import user32 "system:User32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign user32 {
	IsHungAppWindow :: proc(window: win.HWND) -> win.BOOL ---
}

Copier :: struct {
	clipboard: shell.Clipboard,
	ready:     bool,
	fake_held: bool,
}

copy_effect :: proc(app: ^App, fx: model.Fx_Clipboard_Write) {
	post(app, model.Clipboard_Written{generation = fx.generation, ok = copy_image_file(app, fx.key, fx.path)})
}

copy_image_file :: proc(app: ^App, key: model.Image_Key, path: string) -> bool {
	bytes, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		log.warnf("couldn't read %s to copy it: %v", path, err)
		return false
	}
	defer delete(bytes)
	name := model.image_name(&app.model, key)
	if app.background {
		if app.copier.fake_held do return false
		clipboard_fake(app, shell.file_name_for(name, shell.image_kind(bytes), allocator = context.temp_allocator))
		return true
	}
	if !copier_open(app) {
		log.warn("couldn't reach the clipboard")
		return false
	}
	return copy_or_put_back(&app.copier.clipboard, bytes, name)
}

@(private = "file")
copier_open :: proc(app: ^App) -> bool {
	c := &app.copier
	if !c.ready do c.ready = app.add.ole && shell.clipboard_init(&c.clipboard)
	return c.ready
}

@(private = "file")
copy_or_put_back :: proc(clipboard: ^shell.Clipboard, bytes: []u8, name: string) -> bool {
	before: shell.Clipboard_Snapshot
	if !IsHungAppWindow(win.GetClipboardOwner()) do before = shell.clipboard_snapshot(clipboard)
	defer shell.clipboard_snapshot_destroy(&before)
	_, problem := shell.clipboard_write_image(clipboard, bytes, name, context.temp_allocator)
	if problem == .None do return true
	log.warnf("couldn't copy %s: %v, and what was on the clipboard: %v", name, problem, shell.clipboard_restore(clipboard, &before))
	return false
}
