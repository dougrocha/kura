package app

import "base:runtime"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "../model"
import "../shell"
import "veil:input"

PICKER_TITLE :: "Add Images"

PICKER_CHOOSE :: "Add"

NOTHING_TO_PASTE :: "There's no image on the clipboard"

CLIPBOARD_TAKEN :: "Another app is using the clipboard. Try again."

CONVERT_FOLDER :: "Kura Add"

Convert_Hold :: struct {
	mutex:   sync.Mutex,
	cond:    sync.Cond,
	percent: int,
	reached: bool,
}

Paste :: struct {
	mutex:  sync.Mutex,
	busy:   bool,
	closed: bool,
	fake:   ^shell.Data_Object,
}

Add_Io :: struct {
	picker:      shell.Picker,
	paste:       Paste,
	converter:   shell.Converter,
	converting:  int,
	hold:        Convert_Hold,
	target:      shell.Drop_Target,
	ole:         bool,
	fake_files:  []string,
	fake_object: ^shell.Data_Object,
}

add_open :: proc(app: ^App, window: rawptr) {
	add := &app.add
	if window != nil do add.ole = shell.ole_init()
	registered := shell.drop_target_register(&add.target, window, dropped, app)
	if window == nil do shell.drop_target_revoke(&add.target)
	else if !registered do log.warn("Windows wouldn't let Kura's window take drops")
}

add_close :: proc(app: ^App) {
	add := &app.add
	shell.picker_close(&add.picker)
	sync.mutex_lock(&add.paste.mutex)
	add.paste.closed = true
	sync.mutex_unlock(&add.paste.mutex)
	convert_let_go(add)
	shell.converter_close(&add.converter)
	shell.drop_target_revoke(&add.target)
	if add.ole do shell.ole_shutdown()
	add_fake_object(app, nil)
	add_fake_files(app, nil)
}

add_settle :: proc(app: ^App) {
	if app.model.library.add == nil do shell.converter_tidy(&app.add.converter)
}

add_busy :: proc(app: ^App) -> bool {
	add := &app.add
	if sync.guard(&add.paste.mutex) do if add.paste.busy do return true
	if !shell.converter_busy(&add.converter) do return false
	sync.guard(&add.hold.mutex)
	return !add.hold.reached
}

add_items_from :: proc(items: []shell.New_Item, allocator: runtime.Allocator) -> []model.Add_Item {
	out := make([]model.Add_Item, len(items), allocator)
	for item, i in items {
		label := strings.clone(shell.new_item_label(item), allocator)
		switch v in item {
		case shell.New_File:
			out[i] = {source = .File, label = label, path = strings.clone(v.path, allocator)}
		case shell.New_Web:
			name := v.fallback_name
			if name == "" && model.url_last_component(v.url) != "" do name = label
			out[i] = {
				source    = .Web,
				label     = label,
				url       = strings.clone(v.url, allocator),
				fallback  = model.clone_bytes(v.fallback, allocator),
				file_name = strings.clone(name, allocator),
			}
		case shell.New_Data:
			out[i] = {
				source    = .Data,
				label     = label,
				data      = model.clone_bytes(v.bytes, allocator),
				file_name = strings.clone(v.file_name, allocator),
			}
		}
	}
	return out
}

add_request :: proc(items: []shell.New_Item, empty := "") -> model.Add_Requested {
	arena := model.new_msg_arena()
	return {arena = arena, items = add_items_from(items, virtual.arena_allocator(arena)), empty = empty}
}

add_files :: proc(user: rawptr, paths: []string) {
	items := make([]shell.New_Item, len(paths), context.temp_allocator)
	for path, i in paths do items[i] = shell.New_File{path}
	post(user, add_request(items))
}

pick_files_effect :: proc(app: ^App) {
	if app.background {
		add_files(app, app.add.fake_files)
		return
	}
	request := shell.Pick_Request {
		owner  = win.HWND(app.hosts[.Main].window.hwnd),
		title  = PICKER_TITLE,
		choose = PICKER_CHOOSE,
		wanted = shell.Pick_Files{picker_patterns()},
	}
	shell.picker_open(&app.add.picker, request, add_files, app)
}

picker_patterns :: proc() -> string {
	patterns := make([dynamic]string, context.temp_allocator)
	append(&patterns, shell.PICTURE_PATTERNS)
	for extension in model.VIDEO_EXTENSIONS do append(&patterns, strings.concatenate({"*", extension}, context.temp_allocator))
	return strings.join(patterns[:], ";", context.temp_allocator)
}

clipboard_add_effect :: proc(app: ^App) {
	paste := &app.add.paste
	sync.guard(&paste.mutex)
	if paste.busy || paste.closed do return
	paste.busy = true
	if app.background {
		paste.fake = app.add.fake_object
		if paste.fake == nil do paste.fake = shell.text_data_object(app.fake_clipboard)
		else do (^win.IUnknown)(paste.fake)->AddRef()
	}
	thread.create_and_start_with_poly_data(app, clipboard_work, self_cleanup = true)
}

@(private = "file")
clipboard_work :: proc(app: ^App) {
	context.allocator = runtime.heap_allocator()
	ready := shell.ole_init()
	defer if ready do shell.ole_shutdown()
	paste := &app.add.paste
	items: [dynamic]shell.New_Item
	read := true
	if paste.fake != nil {
		items = shell.read_data_object(&paste.fake.com, context.allocator)
		shell.data_object_release(paste.fake)
	} else {
		items, read = shell.clipboard_read()
	}
	defer shell.new_items_destroy(&items)
	sync.guard(&paste.mutex)
	paste.busy = false
	paste.fake = nil
	if !paste.closed do post(app, add_request(items[:], read ? NOTHING_TO_PASTE : CLIPBOARD_TAKEN))
}

convert_effect :: proc(app: ^App, fx: model.Fx_Convert) {
	converter := &app.add.converter
	if converter.worker == nil {
		temp, _ := os.temp_directory(context.temp_allocator)
		folder, _ := os.join_path({temp, CONVERT_FOLDER}, context.temp_allocator)
		shell.converter_open(converter, {folder = folder, unsupported = model.UNSUPPORTED_FORMAT, user = app, done = convert_finished, step = convert_step})
	}
	job := shell.Convert_Job {
		id    = fx.generation,
		video = fx.kind == .Video_To_Gif,
		path  = fx.path,
	}
	if fx.path == "" do job.data = model.converting_data(&app.model, fx.generation)
	shell.converter_start(converter, job)
}

convert_stop_effect :: proc(app: ^App) {
	shell.converter_stop(&app.add.converter)
	convert_let_go(&app.add)
}

convert_let_go :: proc(add: ^Add_Io) {
	sync.guard(&add.hold.mutex)
	add.hold.percent = 0
	add.hold.reached = false
	sync.cond_signal(&add.hold.cond)
}

@(private = "file")
convert_finished :: proc(user: rawptr, result: shell.Convert_Result) {
	arena := model.new_msg_arena()
	allocator := virtual.arena_allocator(arena)
	post(user, model.Convert_Done{arena = arena, path = strings.clone(result.path, allocator), error = strings.clone(result.error, allocator), generation = result.id})
}

@(private = "file")
convert_step :: proc(user: rawptr, id: u64, done, total: int) -> bool {
	add := &(^App)(user).add
	percent := done * 100 / max(total, 1)
	if percent != add.converting {
		add.converting = percent
		post(user, model.Convert_Progress{generation = id, fraction = f32(percent) / 100})
	}
	sync.guard(&add.hold.mutex)
	for add.hold.percent != 0 && percent >= add.hold.percent {
		add.hold.reached = true
		sync.cond_wait(&add.hold.cond, &add.hold.mutex)
	}
	return true
}

@(private = "file", rodata)
DROP_FORMATS := [shell.Drop_Kind]input.Drop_Format {
	.Files = .Files,
	.Url   = .Url,
	.Image = .Image,
}

@(private = "file", rodata)
DROP_PHASES := [shell.Drop_Phase]input.Drop_Phase {
	.Enter = .Enter,
	.Over  = .Over,
	.Leave = .Leave,
	.Drop  = .Drop,
}

dropped :: proc(user: rawptr, event: shell.Drop_Event) {
	app := (^App)(user)
	host := &app.hosts[.Main]
	if event.phase == .Drop {
		request := add_request(event.items)
		if app.ticking || host.window != nil {
			post(app, request)
		} else {
			model.update(&app.model, request, app.now)
		}
	}
	if app.ticking do return
	shown := input.Drop_Event {
		phase = DROP_PHASES[event.phase],
		pos   = event.pos,
	}
	for kind in event.kinds do shown.formats += {DROP_FORMATS[kind]}
	append(host.window != nil ? &host.window.events : &host.canvas.events, shown)
}

add_fake_files :: proc(app: ^App, paths: []string) {
	for path in app.add.fake_files do delete(path)
	delete(app.add.fake_files)
	app.add.fake_files = nil
	if len(paths) == 0 do return
	app.add.fake_files = make([]string, len(paths))
	for path, i in paths do app.add.fake_files[i] = strings.clone(path)
}

add_fake_object :: proc(app: ^App, object: ^shell.Data_Object) {
	if app.add.fake_object != nil do shell.data_object_release(app.add.fake_object)
	app.add.fake_object = object
}
