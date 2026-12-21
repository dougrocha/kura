package app_tests

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import app ".."
import "../../model"
import "../../net"
import "../../server"
import "../../shell"
import "../../../tools/verify/launch"

@(private = "file")
WAIT :: 60 * time.Second

@(private = "file")
windows_root :: proc() -> string {
	here := strings.trim_right(#directory, "/\\")
	return here[:len(here) - len("/src/app/tests")]
}

@(private = "file")
find_kura :: proc() -> string {
	if bin := os.get_env("KURA_BIN", context.temp_allocator); bin != "" do return bin
	repo := windows_root()[:len(windows_root()) - len("/windows")]
	beside := fmt.tprintf("%s/target/debug/kura.exe", repo)
	if os.exists(beside) do return beside
	data, err := os.read_entire_file(fmt.tprintf("%s/.git", repo), context.temp_allocator)
	if err != nil do return beside
	gitdir := strings.trim_space(strings.trim_prefix(string(data), "gitdir:"))
	cut := strings.index(gitdir, "/.git/worktrees/")
	if cut < 0 do return beside
	return fmt.tprintf("%s/target/debug/kura.exe", gitdir[:cut])
}

@(private = "file")
THUMBNAIL_ASKED :: u64(77)

@(private = "file")
Desk :: struct {
	app:        ^app.App,
	files:      string,
	thumbnails: int,
	supervisor: server.Supervisor,
	posted:     sync.Sema,
}

@(private = "file")
desk_open :: proc(d: ^Desk, folder, binary: string) {
	d.app = new(app.App)
	d.app.mailbox.wake_user = &d.posted
	d.app.mailbox.wake = proc "contextless" (user: rawptr) {sync.sema_post((^sync.Sema)(user))}
	d.files = fmt.aprintf("%s\\files", folder)
	net.client_init(&d.app.net, {post = app.post, user = d.app, files_dir = d.files})
	library := fmt.tprintf("%s\\library", folder)
	places := app.Persist_Places {
		settings_folder = fmt.tprintf("%s\\app", folder),
		cache_folder    = fmt.tprintf("%s\\app", folder),
		library         = library,
	}
	app.persist_start(d.app, app.persist_paths(places, context.temp_allocator), 0)
	options := server.Options {
		binary    = binary,
		library   = library,
		sync      = true,
		sync_bind = "127.0.0.1:0",
		env       = {fmt.tprintf("KURA_STATE=%s\\state", folder), fmt.tprintf("KURA_CONFIG=%s\\config.toml", folder)},
	}
	refused := launch.server_start(&d.supervisor, options, app.post, d.app)
	if refused != "" do panic(refused)
}

@(private = "file")
desk_close :: proc(d: ^Desk) {
	app.persist_stop(d.app)
	net.client_destroy(&d.app.net)
	server.stop(&d.supervisor)
	pump(d)
	m := &d.app.model
	model.usage_destroy(&m.usage)
	model.devices_destroy(m)
	model.captions_destroy(m)
	model.library_destroy(m)
	model.settings_destroy(m)
	delete(m.effects)
	delete(d.app.mailbox.items)
	delete(d.files)
	free(d.app)
}

@(private = "file")
pump :: proc(d: ^Desk) {
	mailbox := &d.app.mailbox
	sync.mutex_lock(&mailbox.mutex)
	items := mailbox.items
	mailbox.items = {}
	mailbox.pending = false
	sync.mutex_unlock(&mailbox.mutex)
	for msg in items {
		if file, ok := msg.(model.File_Ready); ok && file.tag.generation == THUMBNAIL_ASKED {
			d.thumbnails += 1
			model.free_msg_arena(file.arena)
			continue
		}
		model.update(&d.app.model, msg, 0)
	}
	delete(items)
	effects := d.app.model.effects
	d.app.model.effects = {}
	for effect in effects do app.run_effect(d.app, effect)
	delete(effects)
}

@(private = "file")
wait_for :: proc(d: ^Desk, done: proc(d: ^Desk) -> bool) -> bool {
	started := time.tick_now()
	for time.tick_since(started) < WAIT {
		pump(d)
		if done(d) do return true
		sync.sema_wait_with_timeout(&d.posted, 5 * time.Millisecond)
	}
	return false
}

@(test)
the_library_shows_from_disk_when_the_server_cannot_start :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	folder, err := os.make_directory_temp("", "kura-app-offline-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(folder)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s\\config.toml", folder), "[sync]\ntailscale = false\n") == nil)

	online: Desk
	desk_open(&online, folder, find_kura())
	if !testing.expect(t, wait_for(&online, proc(d: ^Desk) -> bool {return d.app.model.library.has_library}), model.library_error(&online.app.model)) {
		desk_close(&online)
		return
	}
	arena := model.new_msg_arena()
	allocator := virtual.arena_allocator(arena)
	items := make([]model.Add_Item, 3, allocator)
	for name, i in ([]string{"sunset.png", "star.gif", "smile.webp"}) {
		items[i] = {
			source    = .File,
			label     = name,
			path      = fmt.aprintf("%s/tests/data/%s", windows_root(), name, allocator = allocator),
			file_name = name,
		}
	}
	app.post(online.app, model.Add_Requested{arena = arena, items = items})
	testing.expect(t, wait_for(&online, proc(d: ^Desk) -> bool {return len(d.app.model.library.images) == 3}))
	app.post(online.app, model.Timer_Fired{timer = .Config_Refresh})
	testing.expect(t, wait_for(&online, proc(d: ^Desk) -> bool {return d.app.model.library.thumbnail_dir != ""}))
	for image in online.app.model.library.images {
		url := strings.concatenate({image.thumbnail_url, "?size=grid"}, context.temp_allocator)
		model.request(&online.app.model, .Library, model.Get_File{file_url = url, name = image.name, purpose = .Facts}, image.key, THUMBNAIL_ASKED)
	}
	testing.expect(t, wait_for(&online, proc(d: ^Desk) -> bool {return d.thumbnails == 3}))
	names: [3]string
	for image, i in online.app.model.library.images do names[i] = strings.clone(image.name, context.temp_allocator)
	desk_close(&online)

	offline: Desk
	desk_open(&offline, folder, fmt.tprintf("%s\\no-kura.exe", folder))
	defer desk_close(&offline)
	m := &offline.app.model
	testing.expect_value(t, len(m.library.visible), 3)
	testing.expect(t, wait_for(&offline, proc(d: ^Desk) -> bool {return model.library_error(&d.app.model) != ""}))
	testing.expect_value(t, model.library_error(m), server.MISSING_SERVER)
	testing.expect(t, !model.cant_open(m))
	testing.expect_value(t, len(m.library.visible), 3)
	for image, i in m.library.images {
		testing.expect_value(t, image.name, names[i])
		found := false
		for ext in ([]string{"png", "jpg"}) {
			found ||= os.exists(fmt.tprintf("%s\\%s-256.%s", m.library.thumbnail_dir, image.hash, ext))
		}
		testing.expectf(t, found, "no thumbnail on disk for %s in %s", image.name, m.library.thumbnail_dir)
	}
	writes, error := shell.persist_status(offline.app.persist, int(model.Persist_Target.Snapshot))
	testing.expect_value(t, writes, 0)
	testing.expect_value(t, error, 0)
}
