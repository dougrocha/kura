package app

import "base:runtime"
import "core:sync"
import "../model"
import "../server"

post :: proc(user: rawptr, msg: model.Msg) {
	context.allocator = runtime.heap_allocator()
	mb := &(^App)(user).mailbox
	sync.mutex_lock(&mb.mutex)
	append(&mb.items, msg)
	first := !mb.pending
	mb.pending = true
	wake, wake_user := mb.wake, mb.wake_user
	sync.mutex_unlock(&mb.mutex)
	if first && wake != nil do wake(wake_user)
}

mailbox_take :: proc(mb: ^Mailbox) -> [dynamic]model.Msg {
	sync.guard(&mb.mutex)
	items := mb.items
	mb.items = {}
	mb.pending = false
	return items
}

mailbox_waiting :: proc(mb: ^Mailbox) -> bool {
	sync.guard(&mb.mutex)
	return len(mb.items) > 0
}

mailbox_drain :: proc(app: ^App) {
	if app.mailbox.held do return
	items := mailbox_take(&app.mailbox)
	for msg in items do model.update(&app.model, msg, app.now)
	delete(items)
}

mailbox_discard_server :: proc(mb: ^Mailbox) {
	sync.guard(&mb.mutex)
	kept := 0
	for msg in mb.items {
		if server.release(msg) do continue
		mb.items[kept] = msg
		kept += 1
	}
	resize(&mb.items, kept)
}
