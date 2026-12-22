package model

import "core:fmt"
import "core:log"
import "core:reflect"

update :: proc(m: ^Model, msg: Msg, now: f64) {
	switch v in msg {
	case Server_Ready:
		on_server_ready(m, v, now)
	case Server_Exited:
		captions_cancel(m)
		on_server_exited(m, v, now)
	case Server_Failed:
		captions_cancel(m)
		on_server_failed(m, v, now)
	case Events_Open:
		load(m)
	case Events_Poke:
		on_events_poke(m)
	case Timer_Fired:
		on_timer_fired(m, v, now)
	case Request_Done:
		if v.tag.owner == .Devices do devices_on_request_done(m, v.tag)
		else do on_request_done(m, v, now)
	case Request_Failed:
		defer free_msg_arena(v.arena)
		switch v.tag.owner {
		case .Library:
			delete_key(&m.captions.clearing, v.tag.generation)
			on_request_failed(m, v, now)
		case .Launcher:
			launcher_on_search_failed(m, v, now)
		case .Captions:
			captions_on_request_failed(m, v)
		case .Devices:
			devices_on_request_failed(m, v, now)
		case .Settings:
			settings_on_request_failed(m, v)
		}
	case Images_Loaded:
		on_images_loaded(m, v, now)
	case Search_Done:
		if v.tag.owner == .Launcher do launcher_on_search_done(m, v, now)
		else do on_search_done(m, v, now)
	case Image_Changed:
		if v.tag.owner == .Captions do captions_on_image_changed(m, v.tag)
		else do captions_on_cleared(m, v.tag.generation)
		on_image_changed(m, v, now)
	case File_Ready:
		defer free_msg_arena(v.arena)
		if v.tag.owner == .Captions do captions_on_file_ready(m, v)
		else do on_file_ready(m, v)
	case Added:
		defer free_msg_arena(v.arena)
		on_added(m, v, now)
	case Add_Requested:
		on_add_requested(m, v, now)
	case Convert_Done:
		defer free_msg_arena(v.arena)
		on_convert_done(m, v, now)
	case Convert_Progress:
		on_convert_progress(m, v)
	case Facts_Read:
		on_facts_read(m, v)
	case Config_Loaded:
		settings_on_config_loaded(m, v, now)
	case Folder_Picked:
		defer free_msg_arena(v.arena)
		settings_on_folder_picked(m, v)
	case This_Device_Loaded:
		devices_on_this_loaded(m, v)
	case Devices_Loaded:
		devices_on_rows_loaded(m, v)
	case Pairing_Started:
		defer free_msg_arena(v.arena)
		devices_on_pairing_started(m, v)
	case Device_Paired:
		defer free_msg_arena(v.arena)
		devices_on_paired(m, v)
	case Link_Opened:
		defer free_msg_arena(v.arena)
		pairing_ask_link(m, v.url)
	case Ocr_Done:
		defer free_msg_arena(v.arena)
		captions_on_ocr_done(m, v, now)
	case Clipboard_Written:
		on_clipboard_written(m, v, now)
	case Paste_Done:
		launcher_on_paste_done(m, v, now)
	case Hotkey_Registered:
		m.hotkey_taken = m.settings.quick_pick_enabled && !v.ok
	case Update_Checked:
		on_update_checked(m, v, now)
		log.infof("checked Kura's files, replaced: %v%s%s", v.found, v.online ? ", online" : "", v.problem == "" ? "" : fmt.tprintf(", %s", v.problem))
	case Save_Settled:
		m.saves[v.target] = v.failure
		log.warnf("saving %v ended in %v", v.target, v.failure)
	}
	m.revision += 1
}

on_timer_fired :: proc(m: ^Model, fired: Timer_Fired, now: f64) {
	switch fired.timer {
	case .Startup_Wait:
		expire_deferred(m, now)
	case .Config_Refresh:
		if ready, ok := m.library.connection.(Ready); ok && ready.owned do settings_refresh_config(m)
	case .Reload_Debounce:
		reload_due(m)
	case .Notice_Expiry:
		release_posted(m)
	case .Devices_Refresh:
		devices_refresh_due(m)
	case .Pairing_Refresh:
		pairing_refresh_due(m)
	case .Joined_Expiry:
		devices_dismiss_joined(m)
	case .Update_Check:
		update_check_due(m, now)
	}
}

command :: proc(m: ^Model, cmd: Command, now: f64) {
	switch cmd {
	case .None:
		return
	case .Find:
		emit(m, Fx_Window{action = .Focus_Search})
	case .Reload:
		load(m)
	case .Retry:
		retry(m, now)
	case .Copy:
		if image, ok := selected_image(m); ok do copy_image(m, image.key, now)
	case .Rename:
		request_action(m, .Rename)
	case .Add_Tag:
		request_action(m, .Add_Tag)
	case .Scan_Text:
		request_action(m, .Scan)
	case .Edit_Caption:
		edit_caption(m)
	case .Delete:
		request_action(m, .Delete)
	case .Dismiss_Notice:
		dismiss_notice(m)
	case .Save_Again:
		save_again(m)
	case .Add_Images:
		emit(m, Fx_Pick_Files{})
	case .Add_From_Clipboard:
		emit(m, Fx_Clipboard_Read{})
	case .Cancel_Add:
		cancel_add(m, now)
	case .Open_Settings:
		settings_open(m)
	case .Restart_Server:
		restart_server(m, now)
	case .Sync_Now:
		devices_sync_now(m)
	case .Pair_Device:
		pairing_open(m)
	case .Quick_Pick:
		launcher_toggle(m, now)
	case .Show_Main_Window:
		emit(m, Fx_Window{action = .Show_Main})
	case .Check_For_Updates:
		updates_ask(m, now)
	case .Restart_App:
		emit(m, Fx_Window{action = .Relaunch})
	case .Quit:
		emit(m, Fx_Window{action = .Quit})
	case .Add_Text_Language:
		emit(m, Fx_Open{target = LANGUAGE_SETTINGS})
	}
	m.revision += 1
}

destroy :: proc(m: ^Model) {
	usage_destroy(&m.usage)
	launcher_destroy(m)
	captions_destroy(m)
	devices_destroy(m)
	library_destroy(m)
	settings_destroy(m)
	delete(m.effects)
	m.effects = {}
}

emit :: proc(m: ^Model, effect: Effect) {
	append(&m.effects, effect)
}

request :: proc(m: ^Model, owner: Request_Owner, args: Http_Args, key := Image_Key(0), generation: u64 = 0, item := -1) {
	tag := Request_Tag {
		owner      = owner,
		call       = reflect.union_variant_typeid(args),
		key        = key,
		generation = generation,
		item       = item,
	}
	emit(m, Fx_Http{tag = tag, args = args})
}
