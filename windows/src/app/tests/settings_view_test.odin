package app_tests

import "core:strings"
import "core:testing"
import app ".."
import "../../model"
import "veil:draw"
import "veil:input"
import "veil:platform"
import text "veil:text"
import "veil:ui"

@(private = "file")
LIBRARY :: `C:\Kura\library`

@(private = "file")
Rig :: struct {
	state: ^app.App,
	c:     ui.Context,
	list:  draw.List,
	theme: ui.Theme,
	tree:  ^ui.Semantic_Tree,
	view:  proc(state: ^app.App, c: ^ui.Context, frame: app.View_In),
}

@(private = "file")
rig_open :: proc(r: ^Rig, view: proc(state: ^app.App, c: ^ui.Context, frame: app.View_In)) {
	ui.init(&r.c, nil)
	r.c.measure = {nil, measure}
	r.theme = ui.theme_make(true)
	r.view = view
	r.state = new(app.App)
	r.state.background = true
	r.state.now = 1000
	r.state.options.version = "1.2.3"
	m := &r.state.model
	m.settings = model.settings_default()
	m.config = model.Server_Config{library_folder = LIBRARY, close_after_copy = true}
	m.library.connection = model.Ready{owned = true, started_at = 1000}
	rig_frame(r)
	rig_frame(r)
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	app.main_view_close(&r.state.main)
	app.settings_effects_close(r.state)
	delete(app.mailbox_take(&r.state.mailbox))
	model.settings_destroy(&r.state.model)
	model.library_destroy(&r.state.model)
	model.devices_destroy(&r.state.model)
	delete(r.state.model.effects)
	free(r.state)
	ui.destroy(&r.c)
	draw.list_destroy(&r.list)
}

@(private = "file")
measure :: proc(data: rawptr, str: string, p: text.Params, spans: []text.Span) -> ui.Vec2 {
	line := p.line_height > 0 ? p.line_height : 16 * p.scale
	return {6 * p.scale * f32(len(str)), line}
}

@(private = "file")
rig_frame :: proc(r: ^Rig, events: ..input.Event) {
	r.state.now += 0.5
	frame := ui.Frame_In {
		events        = events,
		size          = {900, 1600},
		scale         = 1,
		now           = r.state.now,
		window_active = true,
		theme         = &r.theme,
	}
	ui.begin(&r.c, frame, &r.list)
	{
		ui.column(&r.c, ui.id(&r.c, "test"), {width = ui.fill(), height = ui.fill()})
		r.view(r.state, &r.c, {events = events, now = r.state.now})
	}
	r.tree = ui.end(&r.c).tree
}

@(private = "file")
rig_click :: proc(t: ^testing.T, r: ^Rig, role: ui.Role, name: string, loc := #caller_location) {
	node, found := ui.tree_find(r.tree, role, name)
	if !testing.expectf(t, found, "no %v named %s", role, name, loc = loc) do return
	at := [2]f32{node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2}
	rig_frame(r, input.Mouse_Move{pos = at})
	clear(&r.state.model.effects)
	rig_frame(r, input.Mouse_Event{pos = at, button = .Left, down = true, clicks = 1})
	rig_frame(r, input.Mouse_Event{pos = at, button = .Left, clicks = 1})
	rig_frame(r)
	rig_frame(r)
}

@(private = "file")
effect_of :: proc(t: ^testing.T, r: ^Rig, $V: typeid, loc := #caller_location) -> (found: V) {
	for effect in r.state.model.effects do if value, ok := effect.(V); ok do return value
	testing.expectf(t, false, "no %v among %v", typeid_of(V), r.state.model.effects, loc = loc)
	return
}

@(private = "file")
expect_saved :: proc(t: ^testing.T, r: ^Rig, loc := #caller_location) {
	testing.expect_value(t, effect_of(t, r, model.Fx_Persist, loc).target, model.Persist_Target.Settings, loc)
}

@(private = "file")
expect_patch :: proc(t: ^testing.T, r: ^Rig, key: string, value: Maybe(string), loc := #caller_location) {
	patch, ok := effect_of(t, r, model.Fx_Http, loc).args.(model.Patch_Config)
	testing.expect(t, ok, "the request does not change the config", loc = loc)
	testing.expect_value(t, patch.key, key, loc)
	testing.expect_value(t, patch.value, value, loc)
}

@(test)
appearance_settings_change_the_look :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, app.general_pane)
	defer rig_close(&r)
	r.state.platform.look = {dark = true, accent = {1, 2, 3, 255}}
	settings := &r.state.model.settings

	rig_click(t, &r, .Button, "Light")
	expect_saved(t, &r)
	testing.expect(t, !app.app_look(r.state).dark)
	r.state.platform.look.dark = false
	rig_click(t, &r, .Button, "Dark")
	testing.expect(t, app.app_look(r.state).dark)
	rig_click(t, &r, .Button, "Auto")
	testing.expect(t, !app.app_look(r.state).dark)

	testing.expect(t, app.app_look(r.state).accent != platform.DEFAULT_ACCENT)
	rig_click(t, &r, .Toggle, "Use System Accent Color")
	expect_saved(t, &r)
	testing.expect_value(t, app.app_look(r.state).accent, platform.DEFAULT_ACCENT)

	testing.expect(t, !app.app_look(r.state).reduce_motion)
	rig_click(t, &r, .Toggle, "Disable Animations")
	expect_saved(t, &r)
	testing.expect(t, app.app_look(r.state).reduce_motion)

	rig_click(t, &r, .Combo, "Play GIFs")
	rig_click(t, &r, .Menu_Item, "Never")
	expect_saved(t, &r)
	testing.expect_value(t, settings.play_gifs, model.Play_Gifs.Never)
}

@(test)
window_settings_reach_the_tray_windows_and_the_close_button :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, app.general_pane)
	defer rig_close(&r)
	settings := &r.state.model.settings
	settings.placement = {saved = true, width = 800, height = 600}
	rig_frame(&r)

	testing.expect_value(t, model.settings_close_action(settings^), model.Window_Action.Hide_Main)
	rig_click(t, &r, .Toggle, "Minimize to Tray on Quit")
	expect_saved(t, &r)
	testing.expect_value(t, model.settings_close_action(settings^), model.Window_Action.Quit)
	rig_click(t, &r, .Toggle, "Minimize to Tray on Quit")

	rig_click(t, &r, .Toggle, "Show Tray Icon")
	expect_saved(t, &r)
	testing.expect(t, !effect_of(t, &r, model.Fx_Tray).visible)
	testing.expect_value(t, model.settings_close_action(settings^), model.Window_Action.Quit)
	rig_click(t, &r, .Toggle, "Minimize to Tray on Quit")
	testing.expect(t, settings.minimize_to_tray_on_quit)
	rig_click(t, &r, .Toggle, "Show Tray Icon")
	testing.expect(t, effect_of(t, &r, model.Fx_Tray).visible)

	rig_click(t, &r, .Toggle, "Start with Windows")
	expect_saved(t, &r)
	testing.expect(t, effect_of(t, &r, model.Fx_Autostart).enabled)
	rig_click(t, &r, .Toggle, "Start with Windows")
	testing.expect(t, !effect_of(t, &r, model.Fx_Autostart).enabled)

	testing.expect(t, model.settings_restored_placement(settings^) != nil)
	rig_click(t, &r, .Toggle, "Restore Window Position")
	expect_saved(t, &r)
	testing.expect(t, model.settings_restored_placement(settings^) == nil)
}

@(test)
update_settings_check_install_and_relaunch :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, app.general_pane)
	defer rig_close(&r)
	m := &r.state.model

	rig_click(t, &r, .Button, "Check for Updates")
	effect_of(t, &r, model.Fx_Check_Updates)

	model.update(m, model.Update_Checked{found = true}, r.state.now)
	later := r.state.now + model.UPDATE_SETTLE + 100
	testing.expect(t, model.updates_can_install_unseen(m, later))
	rig_frame(&r)
	rig_click(t, &r, .Toggle, "Install Updates Automatically")
	expect_saved(t, &r)
	testing.expect(t, !model.updates_can_install_unseen(m, later))

	rig_click(t, &r, .Button, "Relaunch")
	testing.expect_value(t, effect_of(t, &r, model.Fx_Window).action, model.Window_Action.Relaunch)
}

@(test)
library_settings_reach_the_server_and_explorer :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, app.general_pane)
	defer rig_close(&r)
	m := &r.state.model

	rig_click(t, &r, .Toggle, "Hide After Copying")
	expect_patch(t, &r, "pick.close_after_copy", "false")
	testing.expect(t, !model.settings_hides_after_copy(m))

	rig_click(t, &r, .Button, "Show in Explorer")
	opened := effect_of(t, &r, model.Fx_Open)
	testing.expect_value(t, opened.target, LIBRARY)
	app.open_effect(r.state, opened)
	testing.expect_value(t, r.state.opened_target, LIBRARY)

	app.fake_text(&r.state.fake_folder, `D:\Memes`)
	rig_click(t, &r, .Button, "Change…")
	pick := effect_of(t, &r, model.Fx_Pick_Folder)
	testing.expect_value(t, pick.start, LIBRARY)
	app.pick_folder_effect(r.state, pick)
	clear(&m.effects)
	app.mailbox_drain(r.state)
	expect_patch(t, &r, "library", `D:\Memes`)

	m.config = model.Server_Config{library = `D:\Memes`, library_folder = `D:\Memes`}
	rig_frame(&r)
	rig_frame(&r)
	rig_click(t, &r, .Button, "Use Default Folder")
	expect_patch(t, &r, "library", nil)
}

@(test)
the_server_restarts_only_after_a_yes :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, app.general_pane)
	defer rig_close(&r)

	rig_click(t, &r, .Button, "Restart")
	testing.expect_value(t, len(r.state.model.effects), 0)
	rig_click(t, &r, .Button, "Cancel")
	testing.expect_value(t, len(r.state.model.effects), 0)

	rig_click(t, &r, .Button, "Restart")
	clear(&r.state.model.effects)
	rig_frame(&r, input.Key_Event{key = .Enter, down = true})
	rig_frame(&r)
	effect_of(t, &r, model.Fx_Server)
}

@(test)
a_server_another_app_runs_cannot_be_restarted :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, app.general_pane)
	defer rig_close(&r)
	r.state.model.library.connection = model.Ready{started_at = 1000}
	rig_frame(&r)
	node, found := ui.tree_find(r.tree, .Button, "Restart")
	testing.expect(t, found && .Disabled in node.marks)
}

@(test)
the_card_closes_with_escape_and_opens_on_the_pane_asked_for :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, app.settings_card)
	defer rig_close(&r)
	m := &r.state.model
	_, shown := ui.tree_find(r.tree, .Dialog, "Settings")
	testing.expect(t, !shown)
	model.popup_open_settings(m, .General)
	rig_frame(&r)
	rig_frame(&r)
	_, shown = ui.tree_find(r.tree, .Dialog, "Settings")
	testing.expect(t, shown)
	rig_frame(&r, input.Key_Event{key = .Escape, down = true})
	rig_frame(&r)
	testing.expect(t, !m.popups.settings_open)
	for pane in model.Settings_Pane {
		model.popup_open_settings(m, pane)
		rig_frame(&r)
		rig_frame(&r)
		row, listed := ui.tree_find(r.tree, .List_Row, app.SETTINGS_SECTIONS[pane].title)
		testing.expectf(t, listed && .Selected in row.marks, "the card does not show %v", pane)
	}
}

@(private = "file")
expect_shown :: proc(t: ^testing.T, r: ^Rig, role: ui.Role, name: string, loc := #caller_location) {
	rig_frame(r)
	rig_frame(r)
	_, shown := ui.tree_find(r.tree, role, name)
	testing.expectf(t, shown, "no %v named %s", role, name, loc = loc)
}

@(test)
every_device_popup_is_drawn_over_the_window :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, app.popups_draw)
	defer rig_close(&r)
	m := &r.state.model
	m.library.connection = model.Ready{owned = true, sync = model.Sync_Control{}}
	model.popup_open_settings(m, .Devices)
	expect_shown(t, &r, .Group, "This PC")
	expect_shown(t, &r, .Button, "Pair a Device")
	testing.expect(t, m.devices.watching, "the open card does not follow the devices")
	model.settings_close(m)
	rig_frame(&r)
	testing.expect(t, !m.devices.watching, "the closed card still follows the devices")

	rows := [?]model.Device_Row{{name = "Studio", fingerprint = "a1"}}
	m.devices.rows = rows[:]
	defer m.devices.rows = nil
	model.popup_open_settings(m, .Devices)
	expect_shown(t, &r, .List_Row, "Studio")
	app.device_page_open(r.state, &r.c, "a1")
	expect_shown(t, &r, .Button, "Back")
	expect_shown(t, &r, .Combo, "Icon")
	m.devices.rows = nil
	expect_shown(t, &r, .Group, "Checking…")
	testing.expect_value(t, r.state.device_sheets.page, "")
	model.settings_close(m)
	model.sheet_push(m, {kind = .Pairing})
	expect_shown(t, &r, .Dialog, "Pair a Device")
	model.sheet_push(m, {kind = .Enter_Address})
	expect_shown(t, &r, .Dialog, "Enter Address")
	clear(&m.popups.sheets)
	model.pairing_ask_link(m, "kura://pair?address=203.0.113.9:7879&key=abc")
	expect_shown(t, &r, .Dialog, "Pair with This Device?")
}

@(test)
a_notice_moves_into_the_open_settings_card :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, proc(state: ^app.App, c: ^ui.Context, frame: app.View_In) {
		app.main_view(state, c, {events = frame.events, size = {900, 1600}, scale = 1, now = frame.now, active = true})
		app.popups_draw(state, c, frame)
	})
	defer rig_close(&r)
	m := &r.state.model
	m.posted = model.Notice {
		text         = strings.clone("A folder didn't open"),
		kind         = .Error,
		action       = .Retry,
		action_title = "Try Again",
	}
	for open in ([?]bool{false, true, false}) {
		if open do model.popup_open_settings(m, .General)
		else do model.settings_close(m)
		for _ in 0 ..< 3 do rig_frame(&r)
		notices := 0
		for node in r.tree.nodes do if node.role == .Notice && node.name == "Notice" do notices += 1
		testing.expect_value(t, notices, 1)
		strip, _ := ui.tree_find(r.tree, .Notice, "Notice")
		if !open {
			testing.expect(t, strip.rect.y < r.theme.metrics.title_bar_height)
			continue
		}
		card, _ := ui.tree_find(r.tree, .Dialog, "Settings")
		close, _ := ui.tree_find(r.tree, .Button, "Close")
		inside := strip.rect.x > card.rect.x && strip.rect.x + strip.rect.w < card.rect.x + card.rect.w && strip.rect.y >= card.rect.y
		testing.expect(t, inside, "the notice is not in the card")
	}
}

@(test)
a_shortcut_shows_only_where_it_works :: proc(t: ^testing.T) {
	r: Rig
	rig_open(&r, proc(state: ^app.App, c: ^ui.Context, frame: app.View_In) {app.popups_draw(state, c, frame)})
	defer rig_close(&r)
	m := &r.state.model
	model.popup_open_settings(m, .Shortcuts)
	says :: proc(r: ^Rig, detail: string) -> bool {
		rig_frame(r)
		row, _ := ui.tree_find(r.tree, .Group, "Quick Pick")
		return row != nil && (detail == "" ? row.value == "" : strings.contains(row.value, detail))
	}
	note :: proc(r: ^Rig) -> string {
		row, _ := ui.tree_find(r.tree, .List_Row, "Shortcuts")
		return row == nil ? "" : row.value
	}
	tray :: proc(r: ^Rig) -> string {return app.tray_state(r.state).quick_pick_keys}
	testing.expect(t, says(&r, ""))
	testing.expect_value(t, app.command_combo(m, .Quick_Pick).key, input.Key.None)
	testing.expect_value(t, tray(&r), "")

	model.keys_assign(m, .Quick_Pick, model.key_combo('K', {.Ctrl, .Alt}))
	testing.expect(t, says(&r, ""))
	testing.expect(t, app.command_combo(m, .Quick_Pick).key != .None)
	testing.expect_value(t, tray(&r), "Ctrl+Alt+K")
	testing.expect_value(t, note(&r), "")

	m.hotkey_taken = true
	testing.expect(t, says(&r, "Ctrl+Alt+K is in use by another app. Pick another."))
	testing.expect_value(t, app.command_combo(m, .Quick_Pick).key, input.Key.None)
	testing.expect_value(t, tray(&r), "")
	testing.expect_value(t, note(&r), "In use")
}

@(test)
long_paths_lose_their_middle :: proc(t: ^testing.T) {
	testing.expect_value(t, app.short_path(`C:\Users\me\Pictures\Kura`), `C:\Users\me\Pictures\Kura`)
	testing.expect_value(t, app.short_path(`C:\Users\someone\AppData\Local\Kura\library\pictures\`), `C:\…\library\pictures`)
	testing.expect_value(t, app.short_path(`C:/Users/someone/AppData/Local/Kura/library/pictures`), `C:/…/library/pictures`)
	testing.expect_value(t, app.short_path(`\\server\share\people\someone\kura\library\pictures`), `\\server\…\library\pictures`)
	lone := strings.concatenate({`C:\`, strings.repeat("x", 60, context.temp_allocator)}, context.temp_allocator)
	testing.expect_value(t, app.short_path(lone), lone)
}

@(test)
the_server_row_says_how_long_it_has_run :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	m := &state.model
	testing.expect_value(t, app.server_words(m, 0), "Starting…")
	m.library.connection = model.Ready{started_at = 100}
	testing.expect_value(t, app.server_words(m, 159), "Just started")
	testing.expect_value(t, app.server_words(m, 160), "Running for 1 min")
	testing.expect_value(t, app.server_words(m, 100 + 3600), "Running for 1 hr")
	testing.expect_value(t, app.server_words(m, 100 + 86400), "Running for 1 day")
	testing.expect_value(t, app.server_words(m, 100 + 3 * 86400), "Running for 3 days")
}
