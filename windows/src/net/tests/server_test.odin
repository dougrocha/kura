package net_tests

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import app "../../app"
import "../../model"
import "../../sys"
import net ".."

REPLY_WAIT :: 40 * time.Second

WAIT_STEP :: 5 * time.Millisecond

QUIET_WAIT :: 100 * time.Millisecond

UNROUTED :: "240.0.0.1:9"

Harness :: struct {
	t:       ^testing.T,
	state:   ^app.App,
	pokes:   int,
	opens:   int,
	backlog: [dynamic]model.Msg,
	posted:  sync.Sema,
}

harness_make :: proc(t: ^testing.T, connection: model.Ready, desc: net.Client_Desc) -> ^Harness {
	h := new(Harness)
	h.t = t
	h.state = new(app.App)
	h.state.model.library.connection = connection
	h.state.mailbox.wake_user = h
	h.state.mailbox.wake = proc "contextless" (user: rawptr) {sync.sema_post(&(^Harness)(user).posted)}
	desc := desc
	desc.post, desc.user = app.post, h.state
	testing.expect(t, net.client_init(&h.state.net, desc))
	return h
}

harness_free :: proc(h: ^Harness) {
	net.client_destroy(&h.state.net)
	for msg in h.backlog do net.reply_free(msg_arena(msg))
	delete(h.backlog)
	delete(h.state.mailbox.items)
	delete(h.state.model.effects)
	free(h.state)
	free(h)
}

connection_to :: proc(server: Kura_Server) -> model.Ready {
	return {url = server.url, sync = model.Sync_Control{address = server.control}}
}

follow :: proc(h: ^Harness, server: Kura_Server) {
	app.run_effect(h.state, model.Fx_Events{follow = true, url = server.url})
	testing.expect(h.t, h.state.net.events.following)
	testing.expect(h.t, wait_until(h, proc(h: ^Harness) -> bool {return h.opens > 0}, 10 * time.Second), "the change feed opens")
}

msg_arena :: proc(msg: model.Msg) -> ^virtual.Arena {
	#partial switch m in msg {
	case model.Request_Failed:
		return m.arena
	case model.Images_Loaded:
		return m.arena
	case model.Search_Done:
		return m.arena
	case model.Image_Changed:
		return m.arena
	case model.File_Ready:
		return m.arena
	case model.Added:
		return m.arena
	case model.Config_Loaded:
		return m.arena
	case model.This_Device_Loaded:
		return m.arena
	case model.Devices_Loaded:
		return m.arena
	case model.Pairing_Started:
		return m.arena
	}
	return nil
}

take :: proc(h: ^Harness) {
	mb := &h.state.mailbox
	sync.mutex_lock(&mb.mutex)
	defer sync.mutex_unlock(&mb.mutex)
	for msg in mb.items {
		#partial switch _ in msg {
		case model.Events_Poke:
			h.pokes += 1
		case model.Events_Open:
			h.opens += 1
		case:
			append(&h.backlog, msg)
		}
	}
	clear(&mb.items)
	mb.pending = false
}

next_reply :: proc(h: ^Harness) -> (msg: model.Msg, ok: bool) {
	started := time.tick_now()
	for {
		take(h)
		if len(h.backlog) > 0 do return pop_front(&h.backlog), true
		left := REPLY_WAIT - time.tick_since(started)
		if left <= 0 do return nil, false
		sync.sema_wait_with_timeout(&h.posted, left)
	}
}

wait_until :: proc(h: ^Harness, done: proc(h: ^Harness) -> bool, limit: time.Duration) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < limit {
		take(h)
		if done(h) do return true
		sync.sema_wait_with_timeout(&h.posted, WAIT_STEP)
	}
	take(h)
	return done(h)
}

send :: proc(h: ^Harness, args: model.Http_Args) {
	model.request(&h.state.model, .Library, args)
	for effect in h.state.model.effects {
		_, is_http := effect.(model.Fx_Http)
		testing.expect(h.t, is_http)
		app.run_effect(h.state, effect)
	}
	clear(&h.state.model.effects)
}

reflect_variant :: proc(args: model.Http_Args) -> typeid {
	return reflect.union_variant_typeid(args)
}

expect_reply :: proc(h: ^Harness, args: model.Http_Args, $T: typeid, loc := #caller_location) -> (reply: T, ok: bool) where intrinsics.type_is_variant_of(model.Msg, T) {
	send(h, args)
	msg, got := next_reply(h)
	if !got {
		testing.expectf(h.t, false, "%v: no reply within %v", reflect_variant(args), REPLY_WAIT, loc = loc)
		return
	}
	if failed, is_failure := msg.(model.Request_Failed); is_failure {
		testing.expectf(h.t, false, "%v failed: %s %d %s", reflect_variant(args), failed.error.code, failed.error.status, failed.error.message, loc = loc)
		net.reply_free(failed.arena)
		return
	}
	reply, ok = msg.(T)
	testing.expectf(h.t, ok, "%v: wanted %v, got %v", reflect_variant(args), typeid_of(T), msg, loc = loc)
	if ok {
		tag := reply_tag(msg)
		testing.expectf(h.t, tag.call == reflect_variant(args), "the reply's tag names %v", tag.call, loc = loc)
	}
	return
}

expect_failure :: proc(h: ^Harness, args: model.Http_Args, loc := #caller_location) -> (failed: model.Request_Failed, ok: bool) {
	send(h, args)
	msg, got := next_reply(h)
	if !got {
		testing.expectf(h.t, false, "%v: no reply within %v", reflect_variant(args), REPLY_WAIT, loc = loc)
		return
	}
	failed, ok = msg.(model.Request_Failed)
	testing.expectf(h.t, ok, "%v: wanted a failure, got %v", reflect_variant(args), msg, loc = loc)
	if !ok do net.reply_free(msg_arena(msg))
	return
}

reply_tag :: proc(msg: model.Msg) -> model.Request_Tag {
	#partial switch m in msg {
	case model.Request_Done:
		return m.tag
	case model.Request_Failed:
		return m.tag
	case model.Images_Loaded:
		return m.tag
	case model.Search_Done:
		return m.tag
	case model.Image_Changed:
		return m.tag
	case model.File_Ready:
		return m.tag
	case model.Added:
		return m.tag
	case model.Config_Loaded:
		return m.tag
	case model.This_Device_Loaded:
		return m.tag
	case model.Devices_Loaded:
		return m.tag
	case model.Pairing_Started:
		return m.tag
	}
	return {}
}

drop_feed :: proc(client: ^net.Client) {
	sync.guard(&client.events.mutex)
	sys.winhttp_cancel(client.events.request)
}

@(test)
a_real_server_answers_every_endpoint :: proc(t: ^testing.T) {
	server: Kura_Server
	defer testing.expect(t, server_stop(&server), "kura serve exits when its stdin closes")
	if problem := server_start(&server); problem != "" {
		testing.fail_now(t, problem)
	}
	testing.expectf(t, server.url != "" && strings.has_prefix(server.control, "tcp://"), "ready line: %s", server.ready)

	files_dir := strings.concatenate({server.dir, "\\files"}, context.temp_allocator)
	h := harness_make(t, connection_to(server), {files_dir = files_dir})
	defer harness_free(h)
	state := h.state
	follow(h, server)

	if loaded, ok := expect_reply(h, model.Get_Images{}, model.Images_Loaded); ok {
		testing.expect_value(t, len(loaded.images), 0)
		net.reply_free(loaded.arena)
	}

	if config, ok := expect_reply(h, model.Get_Config{}, model.Config_Loaded); ok {
		testing.expect(t, config.config.library_folder != "" && config.config.thumbnail_folder != "")
		testing.expect(t, strings.has_suffix(config.config.path, "config.toml"))
		testing.expect(t, config.config.close_after_copy, "hide after copy is on by default")
		net.reply_free(config.arena)
	}

	first_png := png(10, context.temp_allocator)
	pokes_before := h.pokes
	first_hash: string
	if added, ok := expect_reply(h, model.Post_Bytes{data = first_png, file_name = "first frog.png"}, model.Added); ok {
		testing.expect(t, added.created, "a new image answers 201")
		testing.expect_value(t, added.image.name, "first-frog")
		testing.expect_value(t, added.image.mime, "image/png")
		testing.expect(t, !added.image.animatable)
		testing.expect(t, strings.has_suffix(added.image.file_url, "/file"))
		first_hash = strings.clone(added.image.hash, context.temp_allocator)
		net.reply_free(added.arena)
	}
	@(static) poke_floor: int
	poke_floor = pokes_before
	testing.expect(t, wait_until(h, proc(h: ^Harness) -> bool {return h.pokes > poke_floor}, 10 * time.Second), "the change feed pokes after an add")

	if again, ok := expect_reply(h, model.Post_Bytes{data = first_png, file_name = "again.png"}, model.Added); ok {
		testing.expect(t, !again.created, "the same bytes answer 200")
		testing.expect_value(t, again.image.hash, first_hash)
		net.reply_free(again.arena)
	}

	second_path := strings.concatenate({server.dir, "\\second toad.png"}, context.temp_allocator)
	second_png := png(200, context.temp_allocator)
	testing.expect(t, os.write_entire_file(second_path, second_png) == nil)
	second_hash: string
	if added, ok := expect_reply(h, model.Post_File{path = second_path, file_name = "second toad.png"}, model.Added); ok {
		testing.expect(t, added.created)
		testing.expect_value(t, added.image.name, "second-toad")
		second_hash = strings.clone(added.image.hash, context.temp_allocator)
		net.reply_free(added.arena)
	}

	if loaded, ok := expect_reply(h, model.Get_Images{}, model.Images_Loaded); ok {
		testing.expect_value(t, len(loaded.images), 2)
		net.reply_free(loaded.arena)
	}

	huge_path := strings.concatenate({server.dir, "\\huge.png"}, context.temp_allocator)
	huge := make([]u8, 60 << 20)
	copy(huge, first_png)
	testing.expect(t, os.write_entire_file(huge_path, huge) == nil)
	delete(huge)
	if failed, ok := expect_failure(h, model.Post_File{path = huge_path, file_name = "huge.png"}); ok {
		testing.expect_value(t, failed.error.message, model.IMAGE_TOO_LARGE)
		net.reply_free(failed.arena)
	}

	if renamed, ok := expect_reply(h, model.Patch_Name{hash = first_hash, name = "prince frog"}, model.Image_Changed); ok {
		testing.expect_value(t, renamed.image.name, "prince frog")
		net.reply_free(renamed.arena)
	}

	if failed, ok := expect_failure(h, model.Patch_Name{hash = second_hash, name = "prince frog"}); ok {
		testing.expect_value(t, failed.error.code, "name_taken")
		testing.expect_value(t, failed.error.status, 409)
		net.reply_free(failed.arena)
	}

	if tagged, ok := expect_reply(h, model.Post_Tag{hash = first_hash, tag = "a/b"}, model.Image_Changed); ok {
		testing.expectf(t, slice.contains(tagged.image.tags, "a/b"), "tags: %v", tagged.image.tags)
		net.reply_free(tagged.arena)
	}

	if hits, ok := expect_reply(h, model.Get_Search{query = "prince"}, model.Search_Done); ok {
		testing.expect_value(t, len(hits.hits), 1)
		if len(hits.hits) == 1 do testing.expect_value(t, hits.hits[0].hash, first_hash)
		net.reply_free(hits.arena)
	}

	if untagged, ok := expect_reply(h, model.Delete_Tag{hash = first_hash, tag = "a/b"}, model.Image_Changed); ok {
		testing.expectf(t, len(untagged.image.tags) == 0, "tags after removing a/b: %v", untagged.image.tags)
		net.reply_free(untagged.arena)
	}

	if captioned, ok := expect_reply(h, model.Put_Caption{hash = second_hash, source = .Ocr, text = "pickled walnut", engine = "winocr:1"}, model.Image_Changed); ok {
		caption, has := captioned.image.caption.?
		testing.expect(t, has && caption.source == .Ocr && caption.engine == "winocr:1" && caption.text == "pickled walnut")
		net.reply_free(captioned.arena)
	}

	if captioned, ok := expect_reply(h, model.Put_Caption{hash = second_hash, source = .Manual, text = "a toad"}, model.Image_Changed); ok {
		caption, has := captioned.image.caption.?
		testing.expect(t, has && caption.source == .Manual && caption.text == "a toad" && caption.engine == "")
		net.reply_free(captioned.arena)
	}

	if cleared, ok := expect_reply(h, model.Delete_Caption{hash = second_hash, source = .Manual}, model.Image_Changed); ok {
		caption, has := cleared.image.caption.?
		testing.expect(t, has && caption.source == .Ocr && caption.text == "pickled walnut")
		net.reply_free(cleared.arena)
	}

	if hits, ok := expect_reply(h, model.Get_Search{query = "walnut"}, model.Search_Done); ok {
		testing.expect_value(t, len(hits.hits), 1)
		if len(hits.hits) == 1 {
			snippet, has := hits.hits[0].snippet.?
			matched := false
			if has do for segment in snippet.segments do matched ||= segment.matched && strings.contains(segment.text, "walnut")
			testing.expect(t, matched, "the snippet marks the match")
		}
		net.reply_free(hits.arena)
	}

	if file, ok := expect_reply(h, model.Get_File{file_url = fmt.tprintf("/images/%s/file", second_hash), name = "second: toad", purpose = .Copy}, model.File_Ready); ok {
		testing.expect_value(t, file.purpose, model.File_Purpose.Copy)
		testing.expectf(t, strings.has_prefix(file.path, files_dir) && strings.has_suffix(file.path, "second- toad.png"), "file path %s", file.path)
		data, err := os.read_entire_file_from_path(file.path, context.temp_allocator)
		testing.expect(t, err == nil && slice.equal(data, second_png), "the file holds the image's bytes")
		net.reply_free(file.arena)
	}

	if config, ok := expect_reply(h, model.Patch_Config{key = "pick.close_after_copy", value = "false"}, model.Config_Loaded); ok {
		testing.expect(t, !config.config.close_after_copy)
		net.reply_free(config.arena)
	}
	if config, ok := expect_reply(h, model.Patch_Config{key = "pick.close_after_copy", value = nil}, model.Config_Loaded); ok {
		testing.expect(t, config.config.close_after_copy)
		net.reply_free(config.arena)
	}
	if failed, ok := expect_failure(h, model.Patch_Config{key = "no.such.key", value = "1"}); ok {
		testing.expect_value(t, failed.error.code, "invalid_config")
		net.reply_free(failed.arena)
	}

	if failed, ok := expect_failure(h, model.Post_Import{url = "http://127.0.0.1:9/frog.png"}); ok {
		testing.expectf(t, failed.error.status >= 400 && failed.error.status < 500 && failed.error.code != "", "import of a private address: %v", failed.error)
		net.reply_free(failed.arena)
	}

	_, _ = expect_reply(h, model.Delete_Image{hash = first_hash}, model.Request_Done)
	if failed, ok := expect_failure(h, model.Delete_Image{hash = first_hash}); ok {
		testing.expect_value(t, failed.error.code, "not_found")
		testing.expect_value(t, failed.error.status, 404)
		net.reply_free(failed.arena)
	}
	if failed, ok := expect_failure(h, model.Get_File{file_url = fmt.tprintf("/images/%s/file", first_hash), name = "gone", purpose = .Facts}); ok {
		testing.expect_value(t, failed.error.code, "not_found")
		net.reply_free(failed.arena)
	}

	fingerprint: string
	if device, ok := expect_reply(h, model.Get_Sync_Device{}, model.This_Device_Loaded); ok {
		testing.expect(t, len(device.device.fingerprint) == 64 && device.device.port > 0)
		testing.expect(t, !device.device.tailscale.enabled)
		fingerprint = strings.clone(device.device.fingerprint, context.temp_allocator)
		net.reply_free(device.arena)
	}
	if devices, ok := expect_reply(h, model.Get_Sync_Devices{}, model.Devices_Loaded); ok {
		testing.expect_value(t, len(devices.rows), 0)
		net.reply_free(devices.arena)
	}
	if pairing, ok := expect_reply(h, model.Post_Sync_Pairing{}, model.Pairing_Started); ok {
		testing.expectf(t, strings.has_prefix(pairing.link, "kura://pair?"), "link %s", pairing.link)
		net.reply_free(pairing.arena)
		net.stop(&h.state.net, model.Post_Sync_Pairing, 0)
		ended, _ := next_reply(h)
		_, stopped := ended.(model.Request_Failed)
		testing.expectf(t, stopped, "the link never ended: %v", ended)
		net.reply_free(msg_arena(ended))
	}
	if failed, ok := expect_failure(h, model.Post_Sync_Pair{address = UNROUTED}); ok {
		testing.expectf(t, failed.error.status >= 400, "pairing with nobody: %v", failed.error)
		net.reply_free(failed.arena)
	}
	_, _ = expect_reply(h, model.Delete_Sync_Device{fingerprint = strings.repeat("ab", 32, context.temp_allocator)}, model.Request_Done)
	if failed, ok := expect_failure(h, model.Delete_Sync_Device{fingerprint = "not-hex"}); ok {
		testing.expect_value(t, failed.error.status, 400)
		net.reply_free(failed.arena)
	}
	if devices, ok := expect_reply(h, model.Post_Sync_Now{}, model.Devices_Loaded); ok {
		testing.expect_value(t, len(devices.rows), 0)
		net.reply_free(devices.arena)
	}
	if device, ok := expect_reply(h, model.Put_Sync_Settings{tailscale = false}, model.This_Device_Loaded); ok {
		testing.expect_value(t, device.device.fingerprint, fingerprint)
		testing.expect(t, !device.device.tailscale.enabled)
		net.reply_free(device.arena)
	}

	ready := state.model.library.connection.(model.Ready)
	ready.sync = model.Sync_Control{address = strings.concatenate({"tcp://wrong@", server.control[strings.last_index_byte(server.control, '@') + 1:]}, context.temp_allocator)}
	state.model.library.connection = ready
	if failed, ok := expect_failure(h, model.Get_Sync_Device{}); ok {
		testing.expectf(t, failed.error.status == 401 || failed.error.status == 403, "a wrong token: %v", failed.error)
		net.reply_free(failed.arena)
	}
	ready.sync = model.Sync_Off{why = "sync is off for the test"}
	state.model.library.connection = ready
	if failed, ok := expect_failure(h, model.Get_Sync_Devices{}); ok {
		testing.expect_value(t, failed.error.code, "sync_not_running")
		testing.expect_value(t, failed.error.message, "sync is off for the test")
		net.reply_free(failed.arena)
	}

	endpoint, _, _ := app.net_endpoint(state.model.library.connection, .Library)
	@(static) head: u64
	@(static) opens_floor: int
	has_head: bool
	head, has_head = net.library_head(&state.net, endpoint)
	testing.expect(t, has_head && head > 0)
	testing.expect(t, wait_until(h, proc(h: ^Harness) -> bool {return net.events_seen(&h.state.net.events) == head}, 10 * time.Second), "the feed reaches the newest change")
	opens_floor = h.opens
	drop_feed(&state.net)
	testing.expect(t, wait_until(h, proc(h: ^Harness) -> bool {return h.opens > opens_floor}, 10 * time.Second), "the change feed opens again after it drops")

	witness := harness_make(t, {url = server.url}, {workers = 1})
	defer harness_free(witness)
	follow(witness, server)
	app.run_effect(state, model.Fx_Events{follow = false})
	testing.expect(t, !state.net.events.following)
	take(h)
	poke_floor = h.pokes
	if added, ok := expect_reply(h, model.Post_Bytes{data = png(77, context.temp_allocator), file_name = "quiet.png"}, model.Added); ok {
		net.reply_free(added.arena)
	}
	testing.expect(t, wait_until(witness, proc(h: ^Harness) -> bool {return h.pokes > 0}, 10 * time.Second), "another feed hears of the change")
	testing.expect(t, !wait_until(h, proc(h: ^Harness) -> bool {return h.pokes > poke_floor}, QUIET_WAIT), "no pokes after the feed stops")

	state.model.library.connection = model.Starting{}
	if failed, ok := expect_failure(h, model.Get_Images{}); ok {
		testing.expect_value(t, failed.error.code, "unreachable")
		net.reply_free(failed.arena)
	}
}

@(test)
a_closed_port_is_unreachable :: proc(t: ^testing.T) {
	h := harness_make(t, {url = "http://127.0.0.1:9"}, {workers = 1})
	defer harness_free(h)
	if failed, ok := expect_failure(h, model.Get_Images{}); ok {
		testing.expect_value(t, failed.error.code, "unreachable")
		net.reply_free(failed.arena)
	}
}
