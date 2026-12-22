package model_tests

import "core:encoding/json"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import model ".."

PAIR_LINK_FIXTURE :: #load("../../../../fixtures/pair-link.json", string)

Pair_Link_Fixture :: struct {
	link:      string,
	addresses: []string,
}

@(private = "file")
synced_model :: proc() -> model.Model {
	m: model.Model
	m.library.connection = model.Ready {
		url  = "http://127.0.0.1:1",
		sync = model.Sync_Control{address = "tcp://token@127.0.0.1:2"},
	}
	return m
}

@(private = "file")
teardown :: proc(m: ^model.Model) {
	model.devices_destroy(m)
	model.captions_destroy(m)
	delete(m.effects)
	delete(m.popups.sheets)
}

@(private = "file")
fresh_arena :: proc() -> ^virtual.Arena {
	arena := new(virtual.Arena)
	_ = virtual.arena_init_growing(arena)
	return arena
}

@(private = "file")
row :: proc(name, fingerprint: string, trust: bit_set[model.Device_Trust;u8] = {.Paired}) -> model.Device_Row {
	return model.Device_Row{name = name, fingerprint = fingerprint, trust = trust}
}

@(private = "file")
rows_loaded :: proc(m: ^model.Model, rows: ..model.Device_Row) {
	load_rows(m, model.Get_Sync_Devices, 0, ..rows)
}

@(private = "file")
load_rows :: proc(m: ^model.Model, call: typeid, now: f64, rows: ..model.Device_Row) {
	arena := fresh_arena()
	copied := make([]model.Device_Row, len(rows), virtual.arena_allocator(arena))
	copy(copied, rows)
	model.update(m, model.Devices_Loaded{tag = {owner = .Devices, call = call}, arena = arena, rows = copied}, now)
}

@(private = "file")
http_calls :: proc(m: ^model.Model, allocator := context.temp_allocator) -> []model.Http_Args {
	out := make([dynamic]model.Http_Args, allocator)
	for effect in m.effects {
		if fx, ok := effect.(model.Fx_Http); ok do append(&out, fx.args)
	}
	return out[:]
}

@(private = "file")
last_http :: proc(m: ^model.Model) -> (model.Fx_Http, bool) {
	#reverse for effect in m.effects {
		if fx, ok := effect.(model.Fx_Http); ok do return fx, true
	}
	return {}, false
}

@(private = "file")
last_timer :: proc(m: ^model.Model, timer: model.Timer_Id) -> (model.Fx_Timer, bool) {
	#reverse for effect in m.effects {
		if fx, ok := effect.(model.Fx_Timer); ok && fx.timer == timer do return fx, true
	}
	return {}, false
}

@(private = "file")
has_sheet :: proc(m: ^model.Model, kind: model.Sheet_Kind) -> bool {
	for sheet in m.popups.sheets {
		if sheet.kind == kind do return true
	}
	return false
}

@(test)
the_fixture_link_gives_its_addresses_in_order :: proc(t: ^testing.T) {
	fixture: Pair_Link_Fixture
	testing.expect_value(t, json.unmarshal_string(PAIR_LINK_FIXTURE, &fixture, allocator = context.temp_allocator), nil)
	link, ok := model.pair_link_parse(fixture.link)
	testing.expect(t, ok)
	testing.expect_value(t, len(link.addresses), len(fixture.addresses))
	for address, index in fixture.addresses {
		testing.expect_value(t, link.addresses[index], address)
	}
}

@(test)
nothing_but_a_kura_pair_link_with_an_address_is_one :: proc(t: ^testing.T) {
	for other in ([]string {
			"https://pair?address=100.64.0.7:7879&key=abc",
			"kura://unpair?address=a:1&key=abc",
			"kura://pair?key=abc",
			"kura://pair?address=&key=abc",
			"kura://pair?address=a:1&key=00%2",
			"kura://pair",
			"kura:pair?address=a:1&key=abc",
			"",
		}) {
		_, ok := model.pair_link_parse(other)
		testing.expectf(t, !ok, "%q was read as a pairing link", other)
	}
}

@(test)
a_link_drops_empty_addresses_and_decodes_escapes :: proc(t: ^testing.T) {
	link, ok := model.pair_link_parse("kura://pair?address=&address=%5Bfd7a%3A115c%3A%3A2%5D%3A7879&address=pi.local:7879&key=abc#x")
	testing.expect(t, ok)
	testing.expect_value(t, len(link.addresses), 2)
	testing.expect_value(t, link.addresses[0], "[fd7a:115c::2]:7879")
	testing.expect_value(t, link.addresses[1], "pi.local:7879")
	upper, upper_ok := model.pair_link_parse("KURA://Pair/?key=abc&address=a:1")
	testing.expect(t, upper_ok)
	testing.expect_value(t, upper.addresses[0], "a:1")
}

@(test)
each_device_is_syncing_when_trusted_by_code_or_tailnet :: proc(t: ^testing.T) {
	pi := row("pi", "a", {.Paired})
	server := row("server", "b", {.Paired, .Tailnet})
	server.last_error = "timed out"
	old := row("old", "c", {})
	testing.expect(t, model.device_is_syncing(pi))
	testing.expect(t, model.device_is_syncing(server))
	testing.expect(t, !model.device_is_syncing(old))
	testing.expect(t, model.device_is_syncing(row("tail", "d", {.Tailnet})))
	_, unpaired := model.device_state(old).(model.Device_Unpaired)
	testing.expect(t, unpaired)
}

@(test)
an_old_server_with_an_error_is_other_and_without_one_is_fine :: proc(t: ^testing.T) {
	pi := row("pi", "a")
	pi.last_synced = 1_796_000_000
	pi.last_error = "timed out"
	failed, is_failed := model.device_state(pi).(model.Device_Failed)
	testing.expect(t, is_failed)
	testing.expect_value(t, failed.message, "timed out")
	pi.last_error = ""
	testing.expect_value(t, model.device_issue(pi), model.Device_Problem.None)
	synced, is_synced := model.device_state(pi).(model.Device_Synced)
	testing.expect(t, is_synced)
	testing.expect_value(t, synced.at, 1_796_000_000)
}

@(test)
each_state_has_its_words_tone_action_and_advice :: proc(t: ^testing.T) {
	now := i64(1_796_000_000)
	never := row("pi", "a")
	never.last_error = "x"
	never.problem = .Offline
	testing.expect_value(t, model.device_state_words(model.device_state(never), now), "Offline")
	offline := never
	offline.last_synced = now - 180
	testing.expect_value(t, model.device_state_words(model.device_state(offline), now), "Offline, synced 3 min ago")
	testing.expect_value(t, model.device_state_tone(model.device_state(offline)), model.Device_Tone.Orange)

	refused := row("Studio", "b")
	refused.problem = .Refused
	state := model.device_state(refused)
	testing.expect_value(t, model.device_state_words(state, now), "Unpaired. Pair again to sync.")
	testing.expect_value(t, model.device_state_advice(state), "")
	testing.expect_value(t, model.device_state_tone(state), model.Device_Tone.Orange)
	testing.expect(t, !model.device_state_can_try_again(state))

	diverged := row("pi", "c")
	diverged.problem = .Diverged
	diverged.last_synced = now
	state = model.device_state(diverged)
	testing.expect_value(t, model.device_state_words(state, now), "Sync failed")
	testing.expect_value(t, model.device_state_tone(state), model.Device_Tone.Red)
	testing.expect(t, strings.contains(model.device_state_advice(state), "kura sync repair"))
	testing.expect(t, model.device_state_can_try_again(state))

	fresh := row("pi", "d")
	testing.expect_value(t, model.device_state_words(model.device_state(fresh), now), "Not synced yet")
	testing.expect_value(t, model.device_state_advice(model.device_state(fresh)), "")
	fresh.last_synced = now - 3600
	testing.expect_value(t, model.device_state_words(model.device_state(fresh), now), "Synced 1 hr ago")
	testing.expect_value(t, model.device_state_tone(model.device_state(fresh)), model.Device_Tone.Green)
	testing.expect_value(t, model.device_state_words(model.device_state(row("old", "e", {})), now), "Not paired")
}

@(test)
says_how_long_ago_in_the_smallest_useful_unit :: proc(t: ^testing.T) {
	now := i64(1_796_000_000)
	ago :: proc(now: i64, seconds: i64) -> string {
		return model.device_ago(now - seconds, now)
	}
	testing.expect_value(t, ago(now, 0), "just now")
	testing.expect_value(t, ago(now, 59), "just now")
	testing.expect_value(t, ago(now, -30), "just now")
	testing.expect_value(t, ago(now, 60), "1 min ago")
	testing.expect_value(t, ago(now, 12 * 60), "12 min ago")
	testing.expect_value(t, ago(now, 3599), "59 min ago")
	testing.expect_value(t, ago(now, 3600), "1 hr ago")
	testing.expect_value(t, ago(now, 3 * 3600), "3 hr ago")
	testing.expect_value(t, ago(now, 86399), "23 hr ago")
	testing.expect_value(t, ago(now, 86400), "yesterday")
	testing.expect_value(t, ago(now, 2 * 86400), "2 days ago")
	testing.expect_value(t, ago(now, 6 * 86400 + 86399), "6 days ago")
	testing.expect_value(t, ago(now, 7 * 86400), "Nov 23")
	testing.expect_value(t, ago(now, 364 * 86400), "Dec 1")
	testing.expect_value(t, ago(now, 365 * 86400), "Nov 30, 2025")
	testing.expect_value(t, model.device_ago(now - 7 * 86400, now, offset = -86400), "Nov 22")
}

@(test)
a_name_and_icon_given_here_replace_the_devices_own_until_cleared :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	studio := row("Studio Mac", "f1")
	testing.expect_value(t, model.device_title(&m, studio), "Studio Mac")
	testing.expect_value(t, model.device_icon(&m, studio), model.Device_Icon.Laptop)

	model.devices_set_label(&m, "f1", "  Render Box ", model.Device_Icon.Server)
	testing.expect_value(t, model.device_title(&m, studio), "Render Box")
	testing.expect_value(t, model.device_icon(&m, studio), model.Device_Icon.Server)
	testing.expect_value(t, m.devices.labels["f1"].icon, "server.rack")
	_, persisted := m.effects[len(m.effects) - 1].(model.Fx_Persist)
	testing.expect(t, persisted)

	model.devices_set_label(&m, "f1", m.devices.labels["f1"].name, model.Device_Icon.Phone)
	testing.expect_value(t, model.device_title(&m, studio), "Render Box")
	testing.expect_value(t, model.device_icon_chosen(&m, "f1"), model.Device_Icon.Phone)

	model.devices_set_label(&m, "f1", "   ", nil)
	testing.expect_value(t, model.device_icon_chosen(&m, "f1"), nil)
	testing.expect_value(t, model.device_title(&m, studio), "Studio Mac")
	testing.expect_value(t, model.device_icon(&m, studio), model.Device_Icon.Laptop)
	testing.expect_value(t, len(m.devices.labels), 0)

	saved := make(map[string]model.Device_Label, context.temp_allocator)
	saved["f1"] = {name = "Den", icon = "ipad"}
	saved["f2"] = {name = "  ", icon = "nonsense"}
	model.devices_load_labels(&m, saved)
	testing.expect_value(t, len(m.devices.labels), 1)
	testing.expect_value(t, model.device_title(&m, studio), "Den")
	testing.expect_value(t, model.device_icon(&m, studio), model.Device_Icon.Tablet)

	testing.expect_value(t, model.device_icon_for_name("Doug's iPhone"), model.Device_Icon.Phone)
	testing.expect_value(t, model.device_icon_for_name("iPad Pro"), model.Device_Icon.Tablet)
	testing.expect_value(t, model.device_icon_for_name("LAPTOP-7Q2"), model.Device_Icon.Laptop)
	testing.expect_value(t, model.device_icon_for_name("DESKTOP-ABC"), model.Device_Icon.Desktop)
}

@(test)
a_device_that_appears_after_the_first_list_is_announced_then_forgotten :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	rows_loaded(&m, row("pi", "a"))
	testing.expect_value(t, m.devices.joined, "")
	testing.expect(t, m.devices.listed)

	rows_loaded(&m, row("pi", "a"), row("phone", "b", {.Tailnet}), row("Studio", "c", {.Paired, .Tailnet}))
	testing.expect_value(t, m.devices.joined, "c")
	testing.expect_value(t, model.devices_joined_notice(&m), "Paired with Studio")
	timer, armed := last_timer(&m, .Joined_Expiry)
	testing.expect(t, armed)
	testing.expect_value(t, timer.delay, 4.0)

	testing.expect_value(t, m.devices.joined, "c")
	model.update(&m, model.Timer_Fired{timer = .Joined_Expiry}, 0)
	testing.expect_value(t, m.devices.joined, "")

	rows_loaded(&m, row("pi", "a"), row("phone", "b", {.Tailnet}), row("Studio", "c", {.Paired, .Tailnet}), row("box", "d", {.Tailnet}))
	testing.expect_value(t, model.devices_joined_notice(&m), "Now syncing with box")
	testing.expect_value(t, m.devices.problem, model.Sync_Problem.None)
}

@(test)
a_device_that_joined_while_nobody_watched_is_not_announced_but_a_link_still_is :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	model.devices_watch(&m, true)
	rows_loaded(&m, row("pi", "a"))
	model.devices_watch(&m, false)
	model.devices_watch(&m, true)
	testing.expect(t, m.devices.listed)
	rows_loaded(&m, row("pi", "a"), row("box", "b", {.Tailnet}))
	testing.expect_value(t, m.devices.joined, "")
	rows_loaded(&m, row("pi", "a"), row("box", "b", {.Tailnet}), row("Den", "c", {.Tailnet}))
	testing.expect_value(t, m.devices.joined, "c")

	model.devices_watch(&m, false)
	clear(&m.effects)
	model.pairing_ask_link(&m, "kura://pair?address=10.0.0.2:7979&code=123456")
	_, listing := m.effects[len(m.effects) - 1].(model.Fx_Http).args.(model.Get_Sync_Devices)
	testing.expect(t, listing)
	rows_loaded(&m, row("pi", "a"))
	rows_loaded(&m, row("pi", "a"), row("Studio", "d", {.Paired}))
	testing.expect_value(t, model.devices_joined_notice(&m), "Paired with Studio")
}

@(private = "file")
pairing_started :: proc(m: ^model.Model, attempt: u64, link: string) {
	arena := fresh_arena()
	tag := model.Request_Tag{owner = .Devices, call = model.Post_Sync_Pairing, generation = attempt}
	model.update(m, model.Pairing_Started{tag = tag, arena = arena, link = strings.clone(link, virtual.arena_allocator(arena))}, 0)
}

@(private = "file")
hung_up :: proc(m: ^model.Model) -> (attempt: u64, ok: bool) {
	for effect in m.effects {
		if stop, is_stop := effect.(model.Fx_Http_Stop); is_stop && stop.call == model.Post_Sync_Pairing do return stop.generation, true
	}
	return
}

@(test)
the_qr_code_stays_for_every_device_until_the_sheet_closes :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	fixture: Pair_Link_Fixture
	json.unmarshal_string(PAIR_LINK_FIXTURE, &fixture, allocator = context.temp_allocator)
	rows_loaded(&m, row("pi", "a"))
	clear(&m.effects)

	model.pairing_open(&m)
	p := &m.devices.pairing
	testing.expect(t, has_sheet(&m, .Pairing))
	testing.expect_value(t, p.phase, model.Pairing_Phase.Requesting)
	fx, _ := last_http(&m)
	_, asked := fx.args.(model.Post_Sync_Pairing)
	testing.expect(t, asked)
	attempt := fx.tag.generation
	testing.expect_value(t, attempt, p.attempt)

	pairing_started(&m, attempt - 1, fixture.link)
	testing.expect_value(t, p.phase, model.Pairing_Phase.Requesting)
	pairing_started(&m, attempt, fixture.link)
	testing.expect_value(t, p.phase, model.Pairing_Phase.Showing)
	testing.expect_value(t, p.link, fixture.link)

	for i in 0 ..< 2 {
		clear(&m.effects)
		model.update(&m, model.Timer_Fired{timer = .Pairing_Refresh}, 1e6 * f64(i + 1))
		calls := http_calls(&m)
		testing.expect_value(t, len(calls), 2)
		_, lists := calls[1].(model.Get_Sync_Devices)
		testing.expect(t, lists)
		_, again := last_timer(&m, .Pairing_Refresh)
		testing.expect(t, again)
		rows_loaded(&m, row("pi", "a"))
		testing.expect_value(t, p.phase, model.Pairing_Phase.Showing)
		testing.expect_value(t, p.link, fixture.link)
		testing.expect_value(t, m.devices.joined, "")
	}

	clear(&m.effects)
	model.pairing_close(&m)
	stopped, stops := hung_up(&m)
	testing.expect(t, stops, "closing the sheet leaves the link open")
	testing.expect_value(t, stopped, attempt)
	testing.expect_value(t, p.phase, model.Pairing_Phase.Idle)
	testing.expect(t, !has_sheet(&m, .Pairing))
	model.update(&m, model.Request_Failed{tag = fx.tag, error = {code = "cancelled"}}, 0)
	testing.expect_value(t, p.phase, model.Pairing_Phase.Idle)
}

@(test)
a_lost_link_offers_try_again_and_opening_again_hangs_up_the_old_one :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	fixture: Pair_Link_Fixture
	json.unmarshal_string(PAIR_LINK_FIXTURE, &fixture, allocator = context.temp_allocator)
	model.pairing_open(&m)
	first := m.devices.pairing.attempt
	pairing_started(&m, first, fixture.link)
	model.update(&m, model.Request_Failed{tag = {owner = .Devices, call = model.Post_Sync_Pairing, generation = first}, error = {code = "hung_up"}}, 3)
	testing.expect_value(t, m.devices.pairing.phase, model.Pairing_Phase.Failed)
	testing.expect_value(t, m.devices.pairing.problem, model.Sync_Problem.Qr_Code)

	model.pairing_start(&m)
	pairing_started(&m, first + 1, "")
	testing.expect_value(t, m.devices.pairing.phase, model.Pairing_Phase.Failed)
	testing.expect_value(t, m.devices.pairing.problem, model.Sync_Problem.Qr_Code)

	model.pairing_start(&m)
	pairing_started(&m, first + 2, fixture.link)
	clear(&m.effects)
	model.pairing_open(&m)
	stopped, stops := hung_up(&m)
	testing.expect(t, stops)
	testing.expect_value(t, stopped, first + 2)

	off: model.Model
	defer teardown(&off)
	model.pairing_open(&off)
	testing.expect_value(t, off.devices.pairing.phase, model.Pairing_Phase.Failed)
	testing.expect_value(t, len(http_calls(&off)), 0)
}

@(test)
an_opened_link_asks_first_and_then_goes_to_the_server_whole :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	m.devices.comparing = true
	LINK :: "kura://pair?address=100.64.0.7:7879&address=10.0.0.9:7879&key=abc"

	opened :: proc(url: string) -> model.Link_Opened {
		arena := fresh_arena()
		return model.Link_Opened{arena = arena, url = strings.clone(url, virtual.arena_allocator(arena))}
	}

	Case :: struct {
		code:    string,
		problem: model.Sync_Problem,
	}
	for refusal in ([]Case{{"refused", .Closed_Link}, {"unreachable", .Unreachable}, {"old_link", .Old_Link}, {"", .None}}) {
		clear(&m.effects)
		model.update(&m, opened(LINK), 0)
		testing.expect_value(t, m.devices.join.phase, model.Join_Phase.Asking)
		testing.expect_value(t, len(http_calls(&m)), 0)
		model.pairing_join_link(&m)
		fx, _ := last_http(&m)
		testing.expect_value(t, fx.args.(model.Post_Sync_Pair).address, LINK)
		if refusal.code == "" do model.update(&m, model.Request_Done{tag = fx.tag}, 0)
		else do model.update(&m, model.Request_Failed{tag = fx.tag, error = {code = refusal.code}}, 0)
		testing.expect_value(t, m.devices.join.phase, refusal.code == "" ? model.Join_Phase.Idle : model.Join_Phase.Failed)
		testing.expect_value(t, m.devices.join.problem, refusal.problem)
	}

	model.update(&m, opened("kura://pair?key=abc"), 0)
	testing.expect_value(t, m.devices.join.phase, model.Join_Phase.Failed)
	testing.expect_value(t, m.devices.join.problem, model.Sync_Problem.Invalid_Link)
}

@(test)
closing_the_prompt_while_it_pairs_still_says_how_it_went :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	model.devices_watch(&m, true)
	rows_loaded(&m, row("pi", "a"))
	for by_link in ([?]bool{true, false}) {
		start :: proc(m: ^model.Model, by_link: bool) -> model.Fx_Http {
			if by_link {
				model.pairing_ask_link(m, "kura://pair?address=10.0.0.3:7979&address=10.0.0.4:7979&key=abc")
				model.pairing_join_link(m)
			} else {
				model.pairing_join_address(m, "10.0.0.3:7979")
			}
			model.pairing_join_dismiss(m)
			model.pairing_join_dismiss(m)
			model.devices_watch(m, false)
			fx, _ := last_http(m)
			return fx
		}
		unreachable := model.Request_Failed{error = {code = "unreachable", status = 502}}
		unreachable.tag = start(&m, by_link).tag
		testing.expect_value(t, m.devices.join.phase, model.Join_Phase.Unwatched)
		model.update(&m, unreachable, 10)
		testing.expect_value(t, m.devices.join.phase, model.Join_Phase.Idle)
		failure, _ := model.notice(&m, 10).?
		testing.expect_value(t, failure.text, "Couldn't pair with 10.0.0.3:7979")
		testing.expect_value(t, failure.kind, model.Notice_Kind.Error)
		model.dismiss_notice(&m)

		model.devices_watch(&m, true)
		rows_loaded(&m, row("pi", "a"))
		done := start(&m, by_link)
		clear(&m.effects)
		model.update(&m, model.Request_Done{tag = done.tag}, 20)
		_, listing := m.effects[len(m.effects) - 1].(model.Fx_Http).args.(model.Get_Sync_Devices)
		testing.expect(t, listing, "the list isn't read again")
		rows_loaded(&m, row("pi", "a"), row("Studio", "d", {.Paired}))
		testing.expect_value(t, model.devices_joined_notice(&m), "Paired with Studio")
		model.devices_dismiss_joined(&m)
	}
}

@(test)
the_code_closes_by_itself_when_a_device_pairs_and_says_which :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	refused := row("Den", "d", {.Paired})
	refused.problem = .Refused
	before := [?]model.Device_Row{row("pi", "a"), row("Tower", "b", {.Tailnet}), refused}
	show_code :: proc(m: ^model.Model, before: []model.Device_Row) {
		model.devices_dismiss_joined(m)
		model.pairing_open(m)
		pairing_started(m, m.devices.pairing.attempt, "kura://pair?address=10.0.0.2:7979&key=k")
		rows_loaded(m, ..before)
		clear(&m.effects)
	}
	model.devices_watch(&m, true)
	rows_loaded(&m, ..before[:])

	show_code(&m, before[:])
	rows_loaded(&m, before[0], before[1], refused, row("box", "e", {.Tailnet}))
	testing.expect(t, has_sheet(&m, .Pairing), "a device found on Tailscale didn't pair by this code")
	testing.expect_value(t, model.devices_joined_notice(&m), "Now syncing with box")

	paired := row("Tower", "b", {.Paired, .Tailnet})
	back := row("Den", "d", {.Paired})
	cases := [?]struct {
		rows:   [4]model.Device_Row,
		notice: string,
	} {
		{{row("Studio", "c", {.Paired}), before[0], before[1], refused}, "Paired with Studio"},
		{{before[0], paired, refused, row("box", "e", {.Tailnet})}, "Paired with Tower"},
		{{before[0], before[1], back, row("box", "e", {.Tailnet})}, "Paired with Den"},
	}
	for &c in cases {
		show_code(&m, before[:])
		model.sheet_push(&m, {kind = .Enter_Address})
		attempt := m.devices.pairing.attempt
		rows_loaded(&m, ..c.rows[:])
		testing.expect_value(t, model.devices_joined_notice(&m), c.notice)
		testing.expect(t, !has_sheet(&m, .Pairing) && !has_sheet(&m, .Enter_Address), c.notice)
		stopped, hung := hung_up(&m)
		testing.expect(t, hung && stopped == attempt, c.notice)
	}
}

@(test)
pairing_by_address_closes_the_sheet_or_says_why_not :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	model.pairing_open(&m)
	model.sheet_push(&m, {kind = .Enter_Address})

	model.pairing_join_address(&m, "   ")
	testing.expect_value(t, m.devices.join.phase, model.Join_Phase.Idle)

	model.pairing_join_address(&m, " studio.tail1.ts.net ")
	fx, _ := last_http(&m)
	pair := fx.args.(model.Post_Sync_Pair)
	testing.expect_value(t, pair.address, "studio.tail1.ts.net")
	model.update(&m, model.Request_Failed{tag = fx.tag, error = {code = "link_needed", status = 409}}, 0)
	testing.expect_value(t, m.devices.join.problem, model.Sync_Problem.Not_On_Tailnet)
	testing.expect(t, model.SYNC_PROBLEMS[.Not_On_Tailnet].needs_you)
	testing.expect(t, has_sheet(&m, .Pairing))

	testing.expect_value(t, model.pairing_problem({code = "invalid_input"}), model.Sync_Problem.Invalid_Link)
	testing.expect_value(t, model.pairing_problem({code = "unreachable"}), model.Sync_Problem.Unreachable)
	testing.expect_value(t, model.pairing_problem({code = "http_500"}), model.Sync_Problem.Pair_Failed)

	model.pairing_join_address(&m, "studio")
	fx, _ = last_http(&m)
	clear(&m.effects)
	model.update(&m, model.Request_Done{tag = fx.tag}, 0)
	testing.expect_value(t, m.devices.join.phase, model.Join_Phase.Idle)
	testing.expect(t, !has_sheet(&m, .Pairing))
	testing.expect(t, !has_sheet(&m, .Enter_Address))
	testing.expect_value(t, len(http_calls(&m)), 2)
}

@(test)
the_name_and_icon_typed_with_an_address_go_to_the_device_that_answers :: proc(t: ^testing.T) {
	paired :: proc(m: ^model.Model, tag: model.Request_Tag, fingerprint: string) {
		model.update(m, model.Device_Paired{tag = tag, arena = fresh_arena(), fingerprint = fingerprint}, 0)
	}
	m := synced_model()
	defer teardown(&m)
	model.pairing_open(&m)
	model.sheet_push(&m, {kind = .Enter_Address})
	model.pairing_join_address(&m, "studio", "  Workshop ", model.Device_Icon.Mac_Mini)
	fx, _ := last_http(&m)
	paired(&m, fx.tag, "f1")
	testing.expect_value(t, m.devices.labels["f1"].name, "Workshop")
	testing.expect_value(t, model.device_icon_chosen(&m, "f1"), model.Device_Icon.Mac_Mini)
	testing.expect_value(t, m.devices.join.phase, model.Join_Phase.Idle)
	testing.expect(t, !has_sheet(&m, .Pairing))

	model.pairing_join_address(&m, "den", "", nil)
	fx, _ = last_http(&m)
	paired(&m, fx.tag, "f1")
	testing.expect_value(t, m.devices.labels["f1"].name, "Workshop")

	paired(&m, fx.tag, "f2")
	testing.expect(t, "f2" not_in m.devices.labels)
}

@(test)
removing_a_device_forgets_its_label_even_when_it_was_already_gone :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	model.devices_set_label(&m, "f1", "Den", nil)
	model.devices_set_label(&m, "f2", "Attic", nil)

	model.devices_remove(&m, "f1")
	fx, _ := last_http(&m)
	testing.expect_value(t, fx.args.(model.Delete_Sync_Device).fingerprint, "f1")
	model.update(&m, model.Request_Done{tag = fx.tag}, 0)
	_, kept := m.devices.labels["f1"]
	testing.expect(t, !kept)

	model.devices_remove(&m, "f2")
	fx, _ = last_http(&m)
	model.update(&m, model.Request_Failed{tag = fx.tag, error = {code = "not_found", status = 404}}, 0)
	testing.expect_value(t, len(m.devices.labels), 0)
	testing.expect_value(t, m.devices.problem, model.Sync_Problem.None)

	model.devices_set_label(&m, "f3", "Shed", nil)
	model.devices_remove(&m, "f3")
	fx, _ = last_http(&m)
	model.update(&m, model.Request_Failed{tag = fx.tag, error = {code = "http_500", status = 500}}, 0)
	testing.expect_value(t, len(m.devices.labels), 1)
	testing.expect_value(t, m.devices.problem, model.Sync_Problem.Devices)
	rows_loaded(&m, row("pi", "a"))
	testing.expect_value(t, m.devices.problem, model.Sync_Problem.None)
}

@(test)
sync_now_refresh_and_tailscale_track_their_requests :: proc(t: ^testing.T) {
	m := synced_model()
	defer teardown(&m)
	model.devices_sync_now(&m)
	model.devices_sync_now(&m)
	testing.expect(t, m.devices.syncing)
	testing.expect_value(t, len(http_calls(&m)), 1)
	load_rows(&m, model.Post_Sync_Now, 0, row("pi", "a"))
	testing.expect(t, !m.devices.syncing)

	clear(&m.effects)
	model.devices_watch(&m, true)
	testing.expect(t, m.devices.loading)
	testing.expect_value(t, len(http_calls(&m)), 2)
	model.update(&m, model.Timer_Fired{timer = .Devices_Refresh}, 5)
	testing.expect_value(t, len(http_calls(&m)), 3)
	model.update(&m, model.Request_Failed{tag = {owner = .Devices, call = model.Get_Sync_Devices}, error = {code = "no_answer"}}, 5)
	testing.expect(t, !m.devices.loading)
	testing.expect_value(t, m.devices.problem, model.Sync_Problem.Devices)
	clear(&m.effects)
	model.devices_watch(&m, false)
	testing.expect_value(t, len(m.effects), 1)
	testing.expect_value(t, m.effects[0].(model.Fx_Timer), model.Fx_Timer{timer = .Devices_Refresh, cancel = true})

	testing.expect_value(t, model.devices_tailnet(&m).state, model.Tailnet_State.Checking)
	model.devices_set_tailscale(&m, true)
	testing.expect(t, m.devices.tailscale_pending)
	arena := fresh_arena()
	device := model.This_Device {
		name = "pc",
		tailscale = {enabled = true, signed_in = true, login = "doug@example.com", address = "pc.tail1.ts.net"},
	}
	model.update(&m, model.This_Device_Loaded{tag = {owner = .Devices, call = model.Put_Sync_Settings}, arena = arena, device = device}, 0)
	testing.expect(t, !m.devices.tailscale_pending)
	status := model.devices_tailnet(&m)
	testing.expect_value(t, status.state, model.Tailnet_State.Syncing)
	testing.expect_value(t, status.login, "doug@example.com")
	testing.expect_value(t, status.name, "pc.tail1.ts.net")

	device.tailscale = {off = "Tailscale isn't installed"}
	model.update(&m, model.This_Device_Loaded{tag = {owner = .Devices, call = model.Get_Sync_Device}, arena = fresh_arena(), device = device}, 0)
	testing.expect_value(t, model.devices_tailnet(&m).state, model.Tailnet_State.Not_Installed)
	device.tailscale = {signed_in = true, login = "doug@example.com"}
	model.update(&m, model.This_Device_Loaded{tag = {owner = .Devices, call = model.Get_Sync_Device}, arena = fresh_arena(), device = device}, 0)
	testing.expect_value(t, model.devices_tailnet(&m).state, model.Tailnet_State.Sync_Off)
}

@(test)
devices_and_captions_take_their_own_messages_and_commands :: proc(t: ^testing.T) {
	m: model.Model
	defer model.destroy(&m)
	for kind in ([]model.Msg{model.This_Device_Loaded{}, model.Devices_Loaded{}, model.Pairing_Started{}, model.Link_Opened{}, model.Ocr_Done{}}) {
		before := m.revision
		model.update(&m, kind, 0)
		testing.expect(t, m.revision > before)
	}
	for cmd in ([]model.Command{.Sync_Now, .Pair_Device, .Scan_Text}) {
		before := m.revision
		model.command(&m, cmd, 0)
		testing.expect(t, m.revision > before)
	}
}
