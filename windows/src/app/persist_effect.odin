package app

import "core:os"
import "core:strings"
import win "core:sys/windows"
import "../model"
import "../shell"

PERSIST_FOLDER :: "Kura"
SETTINGS_FILE :: "settings.ini"
USAGE_FILE :: "usage.json"

STATE_VARIABLE :: "KURA_APP_STATE"

SETTINGS_DAMAGED :: "Some settings couldn't be read, so Kura is using the defaults for them"

Persist_Paths :: [model.Persist_Target]string

Persist_Places :: struct {
	settings_folder: string,
	cache_folder:    string,
	library:         string,
	external_server: string,
}

persist_paths :: proc(places: Persist_Places, allocator := context.allocator) -> (paths: Persist_Paths) {
	if places.settings_folder != "" {
		paths[.Settings] = strings.concatenate({places.settings_folder, "\\", SETTINGS_FILE}, allocator)
		paths[.Usage] = strings.concatenate({places.settings_folder, "\\", USAGE_FILE}, allocator)
	}
	if places.cache_folder != "" && places.external_server == "" {
		name := model.snapshot_file_name(places.library, context.temp_allocator)
		paths[.Snapshot] = strings.concatenate({places.cache_folder, "\\", name}, allocator)
	}
	return
}

persist_places :: proc(options: Options, allocator := context.allocator) -> (places: Persist_Places) {
	places.library = os.get_env("KURA_LIBRARY", allocator)
	places.external_server = os.get_env("KURA_URL", allocator)
	state := os.get_env(STATE_VARIABLE, allocator)
	if state == "" && options.harness != "" {
		if options.out == "" do return
		state = strings.concatenate({options.out, "\\state"}, allocator)
	}
	if state != "" {
		places.settings_folder = state
		places.cache_folder = state
		return
	}
	if roaming, err := os.user_config_dir(context.temp_allocator, roaming = true); err == nil {
		places.settings_folder = strings.concatenate({roaming, "\\" + PERSIST_FOLDER}, allocator)
	}
	if local, err := os.user_cache_dir(context.temp_allocator); err == nil {
		places.cache_folder = strings.concatenate({local, "\\" + PERSIST_FOLDER}, allocator)
	}
	return
}

persist_start :: proc(app: ^App, paths: Persist_Paths, now: f64) {
	paths := paths
	list := make([]string, len(paths), context.temp_allocator)
	for path, target in paths do list[int(target)] = path
	app.persist = shell.persist_open(list, report = post_save_settled, user = app)
	restore_settings(app, now)
	restore_usage(app)
	restore_snapshot(app)
}

@(private = "file")
post_save_settled :: proc(user: rawptr, slot: int, error: u32) {
	post(user, model.Save_Settled{target = model.Persist_Target(slot), failure = save_failure(error)})
}

save_failure :: proc(error: u32) -> model.Save_Failure {
	#partial switch win.System_Error(error) {
	case .SUCCESS:
		return .None
	case .DISK_FULL, .HANDLE_DISK_FULL, .DISK_QUOTA_EXCEEDED:
		return .Disk_Full
	}
	return .Refused
}

persist_stop :: proc(app: ^App) {
	if app.persist == nil do return
	shell.persist_flush(app.persist)
	for &failure, target in app.model.saves {
		_, error := shell.persist_status(app.persist, int(target))
		failure = save_failure(error)
	}
	shell.persist_close(app.persist)
	app.persist = nil
}

@(private = "file")
restore_settings :: proc(app: ^App, now: f64) {
	app.model.settings = model.settings_default()
	data, found := shell.persist_read(app.persist, int(model.Persist_Target.Settings), context.temp_allocator)
	damaged := found == .Unreadable
	if found == .Read {
		settings, labels, problems := model.saved_settings_read(string(data), context.temp_allocator)
		app.model.settings = settings
		model.devices_load_labels(&app.model, labels)
		damaged = len(problems) > 0
	}
	if !damaged do return
	shell.persist_keep_old(app.persist, int(model.Persist_Target.Settings))
	model.show(&app.model, SETTINGS_DAMAGED, .Error, now)
}

@(private = "file")
restore_usage :: proc(app: ^App) {
	data, found := shell.persist_read(app.persist, int(model.Persist_Target.Usage), context.temp_allocator)
	if found != .Read || len(data) == 0 do return
	usage, ok := model.usage_read(data)
	if ok {
		app.model.usage = usage
	} else {
		shell.persist_keep_old(app.persist, int(model.Persist_Target.Usage))
	}
}

@(private = "file")
restore_snapshot :: proc(app: ^App) {
	data, found := shell.persist_read(app.persist, int(model.Persist_Target.Snapshot), context.temp_allocator)
	if found != .Read || len(data) == 0 do return
	snapshot, ok := model.snapshot_read(data)
	if ok {
		model.snapshot_restore(&app.model, snapshot)
	} else {
		shell.persist_keep_old(app.persist, int(model.Persist_Target.Snapshot))
	}
}

@(private = "file")
Text_Job :: struct {
	text: strings.Builder,
}

@(private = "file")
submit_text :: proc(app: ^App, target: model.Persist_Target, text: strings.Builder) {
	kept := new(Text_Job)
	kept.text = text
	shell.persist_submit(app.persist, int(target), {
		data = kept,
		encode = proc(data: rawptr, b: ^strings.Builder) {
			strings.write_string(b, strings.to_string((^Text_Job)(data).text))
		},
		release = proc(data: rawptr) {
			kept := (^Text_Job)(data)
			strings.builder_destroy(&kept.text)
			free(kept)
		},
	})
}

@(private = "file")
submit_snapshot :: proc(app: ^App) {
	kept := new(model.Snapshot)
	kept^ = model.snapshot_capture(&app.model)
	shell.persist_submit(app.persist, int(model.Persist_Target.Snapshot), {
		data = kept,
		encode = proc(data: rawptr, b: ^strings.Builder) {
			model.snapshot_write(b, (^model.Snapshot)(data)^)
		},
		release = proc(data: rawptr) {
			kept := (^model.Snapshot)(data)
			model.snapshot_destroy(kept)
			free(kept)
		},
	})
}

persist_effect :: proc(app: ^App, fx: model.Fx_Persist) {
	if app.persist == nil do return
	switch fx.target {
	case .Settings:
		text := strings.builder_make()
		model.saved_settings_write(&text, app.model.settings, app.model.devices.labels)
		submit_text(app, .Settings, text)
	case .Usage:
		text := strings.builder_make()
		model.usage_write(&text, app.model.usage)
		submit_text(app, .Usage, text)
	case .Snapshot:
		if app.model.library.has_library do submit_snapshot(app)
	}
}
