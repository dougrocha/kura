package model_tests

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"
import model ".."

Lab :: struct {
	m:   model.Model,
	now: f64,
}

Spec :: struct {
	name: string,
	tags: []string,
	hash: string,
}

lab_open :: proc() -> ^Lab {
	return new(Lab)
}

lab_close :: proc(lab: ^Lab) {
	model.destroy(&lab.m)
	free(lab)
}

send :: proc(lab: ^Lab, msg: model.Msg) {
	model.update(&lab.m, msg, lab.now)
}

run :: proc(lab: ^Lab, cmd: model.Command) {
	model.command(&lab.m, cmd, lab.now)
}

take :: proc(lab: ^Lab) -> []model.Effect {
	effects := slice.clone(lab.m.effects[:], context.temp_allocator)
	clear(&lab.m.effects)
	return effects
}

http :: proc(effects: []model.Effect, $T: typeid) -> (fx: model.Fx_Http, args: T, ok: bool) {
	for effect in effects {
		call := effect.(model.Fx_Http) or_continue
		found := call.args.(T) or_continue
		return call, found, true
	}
	return
}

http_count :: proc(effects: []model.Effect, $T: typeid) -> int {
	count := 0
	for effect in effects {
		call := effect.(model.Fx_Http) or_continue
		if _, ok := call.args.(T); ok do count += 1
	}
	return count
}

file_request :: proc(effects: []model.Effect, purpose: model.File_Purpose) -> (fx: model.Fx_Http, args: model.Get_File, ok: bool) {
	for effect in effects {
		call := effect.(model.Fx_Http) or_continue
		found := call.args.(model.Get_File) or_continue
		if found.purpose == purpose do return call, found, true
	}
	return
}

effect :: proc(effects: []model.Effect, $T: typeid) -> (found: T, ok: bool) {
	for item in effects {
		if value, is := item.(T); is do return value, true
	}
	return
}

timer :: proc(effects: []model.Effect, id: model.Timer_Id) -> (found: model.Fx_Timer, ok: bool) {
	for item in effects {
		value := item.(model.Fx_Timer) or_continue
		if value.timer == id do return value, true
	}
	return
}

hash_of :: proc(name: string) -> string {
	return fmt.tprintf("hash-%s", name)
}

make_image :: proc(spec: Spec, allocator: mem.Allocator) -> model.Image {
	tags := make([]string, len(spec.tags), allocator)
	for tag, i in spec.tags do tags[i] = strings.clone(tag, allocator)
	hash := fmt.aprintf("hash-%s", spec.hash != "" ? spec.hash : spec.name, allocator = allocator)
	return model.Image {
		hash = hash,
		name = strings.clone(spec.name, allocator),
		mime = "image/png",
		tags = tags,
		file_url = fmt.aprintf("/images/%s/file", hash, allocator = allocator),
		thumbnail_url = fmt.aprintf("/images/%s/thumbnail", hash, allocator = allocator),
	}
}

images_loaded :: proc(tag: model.Request_Tag, specs: ..Spec) -> model.Images_Loaded {
	arena := model.new_msg_arena()
	allocator := virtual.arena_allocator(arena)
	images := make([]model.Image, len(specs), allocator)
	for spec, i in specs do images[i] = make_image(spec, allocator)
	return model.Images_Loaded{tag = tag, arena = arena, images = images}
}

named :: proc(names: ..string) -> []Spec {
	specs := make([]Spec, len(names), context.temp_allocator)
	for name, i in names do specs[i] = Spec{name = name}
	return specs
}

failure :: proc(tag: model.Request_Tag, code: string, message := "") -> model.Request_Failed {
	return model.Request_Failed{tag = tag, arena = model.new_msg_arena(), error = {code = code, message = message}}
}

ready :: proc(lab: ^Lab, owned := true) {
	arena := model.new_msg_arena()
	url := strings.clone("http://127.0.0.1:7878", virtual.arena_allocator(arena))
	send(lab, model.Server_Ready{arena = arena, url = url, owned = owned})
}

serve :: proc(t: ^testing.T, lab: ^Lab, specs: ..Spec) {
	ready(lab)
	send(lab, model.Events_Open{})
	fx, _, ok := http(take(lab), model.Get_Images)
	testing.expect(t, ok)
	send(lab, images_loaded(fx.tag, ..specs))
}

key :: proc(lab: ^Lab, name: string) -> model.Image_Key {
	return model.intern_key(&lab.m, hash_of(name))
}

visible_names :: proc(lab: ^Lab) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for row in 0 ..< len(lab.m.library.visible) do append(&names, model.visible_image(&lab.m, row).name)
	return strings.join(names[:], " ", context.temp_allocator)
}

search_hits :: proc(tag: model.Request_Tag, names: ..string) -> model.Search_Done {
	arena := model.new_msg_arena()
	allocator := virtual.arena_allocator(arena)
	hits := make([]model.Search_Hit, len(names), allocator)
	for name, i in names {
		hits[i].hash = fmt.aprintf("hash-%s", name, allocator = allocator)
		segments := make([]model.Segment, 1, allocator)
		segments[0] = {text = strings.clone(name, allocator), matched = true}
		hits[i].snippet = model.Snippet{segments = segments}
	}
	return model.Search_Done{tag = tag, arena = arena, hits = hits}
}

posted_text :: proc(lab: ^Lab) -> string {
	posted, ok := lab.m.posted.?
	return ok ? posted.text : ""
}

shown :: proc(lab: ^Lab) -> (text: string, kind: model.Notice_Kind) {
	notice, ok := model.notice(&lab.m, lab.now).?
	if !ok do return "", .Done
	return notice.text, notice.kind
}

file_ready :: proc(tag: model.Request_Tag, purpose: model.File_Purpose, path: string) -> model.File_Ready {
	arena := model.new_msg_arena()
	return model.File_Ready{tag = tag, arena = arena, purpose = purpose, path = strings.clone(path, virtual.arena_allocator(arena))}
}

added :: proc(tag: model.Request_Tag, name: string, created: bool) -> model.Added {
	arena := model.new_msg_arena()
	return model.Added{tag = tag, arena = arena, image = make_image({name = name}, virtual.arena_allocator(arena)), created = created}
}

changed :: proc(tag: model.Request_Tag, spec: Spec) -> model.Image_Changed {
	arena := model.new_msg_arena()
	return model.Image_Changed{tag = tag, arena = arena, image = make_image(spec, virtual.arena_allocator(arena))}
}

@(test)
load_gives_each_image_a_stable_key_and_keeps_the_selection :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	testing.expect(t, model.is_opening(&lab.m))
	ready(lab)
	effects := take(lab)
	follow, following := effect(effects, model.Fx_Events)
	testing.expect(t, following && follow.follow)
	testing.expect_value(t, follow.url, "http://127.0.0.1:7878")
	testing.expect_value(t, http_count(effects, model.Get_Images), 0)
	send(lab, model.Events_Open{})
	fx, _, ok := http(take(lab), model.Get_Images)
	testing.expect(t, ok)
	send(lab, images_loaded(fx.tag, ..named("a", "b", "c")))
	effects = take(lab)
	_, persisted := effect(effects, model.Fx_Persist)
	testing.expect(t, persisted)
	testing.expect(t, lab.m.library.has_library)
	testing.expect_value(t, visible_names(lab), "a b c")
	testing.expect_value(t, lab.m.library.selection, key(lab, "a"))
	b := key(lab, "b")
	before := lab.m.revision
	model.select(&lab.m, b)
	testing.expect(t, lab.m.revision > before)
	run(lab, .Reload)
	fx, _, ok = http(take(lab), model.Get_Images)
	send(lab, images_loaded(fx.tag, ..named("c", "b")))
	testing.expect_value(t, visible_names(lab), "c b")
	testing.expect_value(t, key(lab, "b"), b)
	testing.expect_value(t, lab.m.library.selection, b)
	testing.expect_value(t, lab.m.library.images[lab.m.library.index[b]].name, "b")
}

@(test)
an_older_load_never_replaces_a_newer_one :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a"))
	run(lab, .Reload)
	older, _, _ := http(take(lab), model.Get_Images)
	run(lab, .Reload)
	newer, _, _ := http(take(lab), model.Get_Images)
	send(lab, images_loaded(newer.tag, ..named("new")))
	send(lab, images_loaded(older.tag, ..named("old")))
	testing.expect_value(t, visible_names(lab), "new")
}

@(test)
events_coalesce_into_one_reload_and_a_poke_during_a_load_reloads_again :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a"))
	take(lab)
	send(lab, model.Events_Poke{})
	send(lab, model.Events_Poke{})
	effects := take(lab)
	debounce, armed := timer(effects, .Reload_Debounce)
	testing.expect(t, armed)
	testing.expect_value(t, debounce.delay, 0.15)
	testing.expect_value(t, len(effects), 1)
	testing.expect_value(t, http_count(effects, model.Get_Images), 0)
	send(lab, model.Timer_Fired{timer = .Reload_Debounce})
	fx, _, loading := http(take(lab), model.Get_Images)
	testing.expect(t, loading)
	send(lab, model.Events_Poke{})
	_, rearmed := timer(take(lab), .Reload_Debounce)
	testing.expect(t, !rearmed)
	send(lab, images_loaded(fx.tag, ..named("a", "b")))
	_, rearmed = timer(take(lab), .Reload_Debounce)
	testing.expect(t, rearmed)
	send(lab, model.Timer_Fired{timer = .Reload_Debounce})
	testing.expect_value(t, http_count(take(lab), model.Get_Images), 1)
	send(lab, model.Timer_Fired{timer = .Reload_Debounce})
	testing.expect_value(t, http_count(take(lab), model.Get_Images), 0)
}

@(test)
search_keeps_the_last_hits_until_the_newest_answer_arrives :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, {name = "a"}, {name = "b"}, {name = "c", tags = {"dog"}})
	take(lab)
	model.set_search(&lab.m, "  cat ", lab.now)
	first, cat, asked := http(take(lab), model.Get_Search)
	testing.expect(t, asked)
	testing.expect_value(t, cat.query, "cat")
	testing.expect(t, !model.search_settled(&lab.m))
	testing.expect_value(t, visible_names(lab), "a b c")
	model.set_search(&lab.m, "dog", lab.now)
	second, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(first.tag, "a", "c"))
	testing.expect_value(t, visible_names(lab), "a b c")
	testing.expect(t, !model.search_settled(&lab.m))
	send(lab, search_hits(second.tag, "c", "b", "gone"))
	testing.expect(t, model.search_settled(&lab.m))
	testing.expect_value(t, visible_names(lab), "c b")
	testing.expect_value(t, lab.m.library.selection, key(lab, "c"))
	snippet, has := lab.m.library.snippets[key(lab, "c")]
	testing.expect(t, has && snippet.segments[0].matched)
	model.select(&lab.m, key(lab, "b"))
	model.set_search(&lab.m, "dogs", lab.now)
	third, _, _ := http(take(lab), model.Get_Search)
	testing.expect_value(t, visible_names(lab), "c b")
	send(lab, search_hits(third.tag))
	testing.expect_value(t, visible_names(lab), "")
	testing.expect_value(t, lab.m.library.selection, model.Image_Key(0))
	model.set_search(&lab.m, "", lab.now)
	testing.expect_value(t, http_count(take(lab), model.Get_Search), 0)
	testing.expect(t, model.search_settled(&lab.m))
	testing.expect_value(t, visible_names(lab), "a b c")
	testing.expect_value(t, len(lab.m.library.snippets), 0)
}

@(test)
a_failed_search_falls_back_to_names_and_tags :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, {name = "Cat nap"}, {name = "b", tags = {"CATS"}}, {name = "dog"})
	take(lab)
	model.set_search(&lab.m, "cat", lab.now)
	fx, _, _ := http(take(lab), model.Get_Search)
	send(lab, failure(fx.tag, "internal", "the index is busy"))
	testing.expect_value(t, lab.m.library.search.error, "the index is busy")
	testing.expect_value(t, visible_names(lab), "Cat nap b")
	model.retry_search(&lab.m, lab.now)
	fx, _, _ = http(take(lab), model.Get_Search)
	send(lab, failure(fx.tag, "no_route", "no route"))
	testing.expect_value(t, lab.m.library.search.error, model.SEARCH_TOO_OLD)
	model.retry_search(&lab.m, lab.now)
	fx, _, _ = http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "dog"))
	testing.expect_value(t, lab.m.library.search.error, "")
	testing.expect_value(t, visible_names(lab), "dog")
}

@(test)
with_the_server_gone_search_filters_locally_and_offers_a_retry :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, {name = "a", tags = {"Dog"}}, {name = "b"}, {name = "hotdog"})
	take(lab)
	arena := model.new_msg_arena()
	send(lab, model.Server_Exited{arena = arena, status = 3, message = strings.clone("kura.exe exited with 3", virtual.arena_allocator(arena))})
	effects := take(lab)
	stop, stopped := effect(effects, model.Fx_Events)
	testing.expect(t, stopped && !stop.follow)
	model.set_search(&lab.m, "DOG", lab.now)
	testing.expect_value(t, http_count(take(lab), model.Get_Search), 0)
	testing.expect_value(t, visible_names(lab), "a hotdog")
	text, kind := shown(lab)
	testing.expect_value(t, text, "Can't reach Kura")
	testing.expect_value(t, kind, model.Notice_Kind.Error)
	testing.expect_value(t, model.notice(&lab.m, lab.now).?.action, model.Command.Retry)
	testing.expect(t, !model.cant_open(&lab.m))
	run(lab, .Retry)
	_, restarted := effect(take(lab), model.Fx_Server)
	testing.expect(t, restarted)
	testing.expect(t, model.is_starting(&lab.m))
	testing.expect_value(t, visible_names(lab), "a hotdog")
	ready(lab)
	fx, query, searching := http(take(lab), model.Get_Search)
	testing.expect(t, searching)
	testing.expect_value(t, query.query, "DOG")
	send(lab, search_hits(fx.tag, "b"))
	testing.expect_value(t, visible_names(lab), "b")
}

@(test)
a_search_typed_after_the_server_goes_drops_the_old_hits :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("cat", "dog"))
	take(lab)
	model.set_search(&lab.m, "cat", lab.now)
	fx, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "cat"))
	send(lab, model.Server_Exited{arena = model.new_msg_arena(), status = 3})
	model.set_search(&lab.m, "dog", lab.now)
	testing.expect_value(t, visible_names(lab), "dog")
}

@(test)
a_failed_delete_leaves_a_newer_selection_alone :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b", "c"))
	take(lab)
	model.select(&lab.m, key(lab, "a"))
	model.delete_image(&lab.m, key(lab, "a"), lab.now)
	fx, _, _ := http(take(lab), model.Delete_Image)
	model.select(&lab.m, key(lab, "c"))
	send(lab, failure(fx.tag, "internal", "disk full"))
	testing.expect_value(t, lab.m.library.selection, key(lab, "c"))
}

@(test)
a_library_that_never_opened_says_so :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	send(lab, model.Server_Failed{arena = model.new_msg_arena(), message = "kura.exe is missing"})
	testing.expect(t, model.cant_open(&lab.m))
	testing.expect_value(t, model.library_error(&lab.m), "kura.exe is missing")
	text, _ := shown(lab)
	testing.expect_value(t, text, "")
}

@(test)
deleting_selects_the_neighbor_and_a_failure_puts_it_back :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b", "c"))
	take(lab)
	model.select(&lab.m, key(lab, "b"))
	model.delete_image(&lab.m, key(lab, "b"), lab.now)
	testing.expect_value(t, lab.m.library.selection, key(lab, "c"))
	fx, args, ok := http(take(lab), model.Delete_Image)
	testing.expect(t, ok)
	testing.expect_value(t, args.hash, hash_of("b"))
	send(lab, model.Request_Done{tag = fx.tag})
	testing.expect_value(t, posted_text(lab), "Deleted b")
	testing.expect_value(t, visible_names(lab), "a c")
	testing.expect_value(t, lab.m.library.selection, key(lab, "c"))
	model.delete_image(&lab.m, key(lab, "c"), lab.now)
	testing.expect_value(t, lab.m.library.selection, key(lab, "a"))
	fx, _, _ = http(take(lab), model.Delete_Image)
	send(lab, failure(fx.tag, "internal", "disk full"))
	testing.expect_value(t, lab.m.library.selection, key(lab, "c"))
	text, kind := shown(lab)
	testing.expect_value(t, text, "Couldn't delete c")
	testing.expect_value(t, kind, model.Notice_Kind.Error)
	testing.expect_value(t, visible_names(lab), "a c")
	model.delete_image(&lab.m, key(lab, "a"), lab.now)
	testing.expect_value(t, lab.m.library.selection, key(lab, "c"))
	fx, _, _ = http(take(lab), model.Delete_Image)
	send(lab, failure(fx.tag, "not_found", "no such image"))
	testing.expect_value(t, posted_text(lab), "a was already deleted")
	testing.expect_value(t, visible_names(lab), "c")
	model.delete_image(&lab.m, key(lab, "c"), lab.now)
	testing.expect_value(t, lab.m.library.selection, model.Image_Key(0))
}

@(test)
an_add_run_reports_one_summary_and_selects_the_last_image :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a"))
	take(lab)
	png := []u8{0x89, 'P', 'N', 'G', 0, 0}
	bmp := []u8{'B', 'M', 0, 0}
	items := []model.Add_Item {
		{source = .File, path = `C:\Users\me\x.png`},
		{source = .File, path = `C:\Users\me\clip.MP4`},
		{source = .Data, data = bmp, file_name = "pasted.bmp"},
		{source = .Web, url = "https://example.com/pics/y.png?size=2", fallback = png},
	}
	model.add_images(&lab.m, items, lab.now)
	text, kind := shown(lab)
	testing.expect_value(t, text, "Adding 4…")
	testing.expect_value(t, kind, model.Notice_Kind.Progress)
	fx, file, ok := http(take(lab), model.Post_File)
	testing.expect(t, ok)
	testing.expect_value(t, file.path, `C:\Users\me\x.png`)
	testing.expect_value(t, file.file_name, "x.png")
	testing.expect_value(t, lab.m.library.add.?.next, 0)
	send(lab, added(fx.tag, "x", true))
	convert, converting := effect(take(lab), model.Fx_Convert)
	testing.expect(t, converting)
	testing.expect_value(t, convert.kind, model.Convert_Kind.Video_To_Gif)
	text, _ = shown(lab)
	testing.expect_value(t, text, "Making a GIF from clip.MP4")
	send(lab, model.Convert_Done{arena = model.new_msg_arena(), generation = convert.generation, path = `C:\Temp\k\clip.gif`})
	fx, file, _ = http(take(lab), model.Post_File)
	testing.expect_value(t, file.path, `C:\Temp\k\clip.gif`)
	testing.expect_value(t, file.file_name, "clip.gif")
	send(lab, added(fx.tag, "clip", false))
	convert, converting = effect(take(lab), model.Fx_Convert)
	testing.expect(t, converting)
	testing.expect_value(t, convert.kind, model.Convert_Kind.To_Png)
	testing.expect_value(t, convert.path, "")
	send(lab, model.Convert_Done{arena = model.new_msg_arena(), generation = convert.generation, error = "That image can't be read"})
	importing_fx, web, importing := http(take(lab), model.Post_Import)
	testing.expect(t, importing)
	testing.expect_value(t, web.url, "https://example.com/pics/y.png?size=2")
	send(lab, failure(importing_fx.tag, "fetch_failed", "403"))
	fallback_fx, bytes, falling_back := http(take(lab), model.Post_Bytes)
	testing.expect(t, falling_back)
	testing.expect_value(t, bytes.file_name, "y.png")
	testing.expect_value(t, len(bytes.data), len(png))
	send(lab, added(fallback_fx.tag, "y", true))
	fx, _, ok = http(take(lab), model.Get_Images)
	testing.expect(t, ok)
	text, _ = shown(lab)
	testing.expect_value(t, text, "")
	send(lab, images_loaded(fx.tag, ..named("a", "x", "clip", "y")))
	testing.expect_value(t, lab.m.library.selection, key(lab, "y"))
	text, kind = shown(lab)
	testing.expect_value(t, text, "Added 2 images · 1 already in Kura · Couldn't add pasted.bmp: That image can't be read")
	testing.expect_value(t, kind, model.Notice_Kind.Error)
	testing.expect(t, lab.m.library.add == nil)
}

@(test)
an_add_that_a_search_hides_clears_the_search_once_it_settles :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("cat"))
	take(lab)
	model.set_search(&lab.m, "cat", lab.now)
	fx, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "cat"))
	png := []u8{0x89, 'P', 'N', 'G'}
	model.add_images(&lab.m, {{source = .Data, data = png, file_name = "dog.png"}}, lab.now)
	adding, bytes, _ := http(take(lab), model.Post_Bytes)
	testing.expect_value(t, bytes.file_name, "dog.png")
	send(lab, added(adding.tag, "dog", true))
	fx, _, _ = http(take(lab), model.Get_Images)
	send(lab, images_loaded(fx.tag, ..named("cat", "dog")))
	text, _ := shown(lab)
	testing.expect_value(t, text, "")
	fx, _, _ = http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "cat"))
	testing.expect_value(t, lab.m.library.search.text, "")
	testing.expect_value(t, visible_names(lab), "cat dog")
	testing.expect_value(t, lab.m.library.selection, key(lab, "dog"))
	text, _ = shown(lab)
	testing.expect_value(t, text, "Added dog")
}

@(test)
a_second_add_waits_for_the_first :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab)
	take(lab)
	png := []u8{0x89, 'P', 'N', 'G'}
	model.add_images(&lab.m, {{source = .Data, data = png}}, lab.now)
	model.add_images(&lab.m, {{source = .Data, data = png}, {source = .Data, data = png}}, lab.now)
	text, _ := shown(lab)
	testing.expect_value(t, text, "Adding 3…")
	effects := take(lab)
	testing.expect_value(t, http_count(effects, model.Post_Bytes), 1)
	fx, _, _ := http(effects, model.Post_Bytes)
	send(lab, failure(fx.tag, "unsupported_format", model.UNSUPPORTED_FORMAT))
	fx, _, _ = http(take(lab), model.Get_Images)
	send(lab, images_loaded(fx.tag))
	text, _ = shown(lab)
	testing.expect_value(t, text, "Adding 2…")
	testing.expect_value(t, posted_text(lab), "Couldn't add pasted image: Kura stores PNG, JPEG, GIF and WebP images")
}

offered :: proc(lab: ^Lab) -> model.Notice {
	notice, _ := model.notice(&lab.m, lab.now).?
	return notice
}

@(test)
making_a_gif_shows_how_far_it_is_and_ignores_old_news :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab)
	take(lab)
	model.add_images(&lab.m, {{source = .File, path = `C:\k\clip.mov`}}, lab.now)
	convert, _ := effect(take(lab), model.Fx_Convert)
	testing.expect_value(t, offered(lab).action, model.Command.Cancel_Add)
	testing.expect_value(t, offered(lab).fraction, 0)
	send(lab, model.Convert_Progress{generation = convert.generation, fraction = 0.5})
	testing.expect_value(t, offered(lab).fraction, 0.5)
	send(lab, model.Convert_Progress{generation = convert.generation + 1, fraction = 0.9})
	testing.expect_value(t, offered(lab).fraction, 0.5)
	send(lab, model.Convert_Done{arena = model.new_msg_arena(), generation = convert.generation + 1, path = `C:\k\other.gif`})
	testing.expect_value(t, http_count(take(lab), model.Post_File), 0)
	send(lab, model.Convert_Done{arena = model.new_msg_arena(), generation = convert.generation, path = `C:\k\made.gif`})
	_, file, ok := http(take(lab), model.Post_File)
	testing.expect(t, ok)
	testing.expect_value(t, file.file_name, "clip.gif")
	testing.expect_value(t, offered(lab).fraction, nil)
}

@(test)
a_picture_under_another_extension_keeps_its_own_name :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab)
	take(lab)
	model.add_images(&lab.m, {{source = .File, path = `C:\k\photo.bmp`}}, lab.now)
	convert, _ := effect(take(lab), model.Fx_Convert)
	send(lab, model.Convert_Done{arena = model.new_msg_arena(), generation = convert.generation, path = `C:\k\photo.bmp`})
	_, file, _ := http(take(lab), model.Post_File)
	testing.expect_value(t, file.path, `C:\k\photo.bmp`)
	testing.expect_value(t, file.file_name, "photo.bmp")
}

@(test)
cancelling_a_gif_stops_it_and_everything_after_it :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab)
	take(lab)
	png := []u8{0x89, 'P', 'N', 'G'}
	model.add_images(&lab.m, {{source = .Data, data = png}, {source = .File, path = `C:\k\clip.mp4`}, {source = .Data, data = png}}, lab.now)
	model.add_images(&lab.m, {{source = .Data, data = png}}, lab.now)
	fx, _, _ := http(take(lab), model.Post_Bytes)
	send(lab, added(fx.tag, "x", true))
	convert, _ := effect(take(lab), model.Fx_Convert)
	model.cancel_add(&lab.m, lab.now)
	effects := take(lab)
	_, stopped := effect(effects, model.Fx_Convert_Stop)
	testing.expect(t, stopped)
	load, _, loading := http(effects, model.Get_Images)
	testing.expect(t, loading)
	send(lab, model.Convert_Done{arena = model.new_msg_arena(), generation = convert.generation, path = `C:\k\made.gif`})
	testing.expect_value(t, http_count(take(lab), model.Post_File), 0)
	send(lab, images_loaded(load.tag, ..named("x")))
	text, kind := shown(lab)
	testing.expect_value(t, text, "Added x · Cancelled 3")
	testing.expect_value(t, kind, model.Notice_Kind.Done)
	testing.expect_value(t, lab.m.library.selection, key(lab, "x"))
	testing.expect(t, lab.m.library.add == nil)
}

@(test)
cancelling_a_web_address_stops_the_request_but_an_upload_finishes :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab)
	take(lab)
	png := []u8{0x89, 'P', 'N', 'G'}
	model.add_images(&lab.m, {{source = .Web, url = "https://example.com/y.png", fallback = png}}, lab.now)
	fx, _, _ := http(take(lab), model.Post_Import)
	model.cancel_add(&lab.m, lab.now)
	model.cancel_add(&lab.m, lab.now)
	stop, stopped := effect(take(lab), model.Fx_Http_Stop)
	testing.expect(t, stopped)
	testing.expect_value(t, stop.generation, fx.tag.generation)
	testing.expect_value(t, offered(lab).action, model.Command.None)
	send(lab, failure(fx.tag, "cancelled", "The request was cancelled."))
	fx, _, _ = http(take(lab), model.Get_Images)
	send(lab, images_loaded(fx.tag))
	text, _ := shown(lab)
	testing.expect_value(t, text, "Cancelled")

	model.add_images(&lab.m, {{source = .Data, data = png}, {source = .Data, data = png}}, lab.now)
	fx, _, _ = http(take(lab), model.Post_Bytes)
	model.cancel_add(&lab.m, lab.now)
	_, stopped = effect(take(lab), model.Fx_Http_Stop)
	testing.expect(t, !stopped)
	send(lab, added(fx.tag, "x", true))
	fx, _, _ = http(take(lab), model.Get_Images)
	send(lab, images_loaded(fx.tag, ..named("x")))
	text, _ = shown(lab)
	testing.expect_value(t, text, "Added x · Cancelled 1")
}

@(test)
a_refused_address_says_why_without_repeating_it :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab)
	take(lab)
	refusals := [?][3]string {
		{"fetch_failed", "could not fetch https://example.com/y.png: HTTP 404", "Couldn't add y.png: HTTP 404"},
		{"too_large", "image is larger than the 52428800-byte limit", "Couldn't add y.png: Kura stores images up to 50 MB"},
		{"fetch_failed", "", "Couldn't add y.png: fetch_failed"},
	}
	for refusal in refusals {
		model.add_images(&lab.m, {{source = .Web, url = "https://example.com/y.png"}}, lab.now)
		fx, _, _ := http(take(lab), model.Post_Import)
		send(lab, failure(fx.tag, refusal[0], refusal[1]))
		fx, _, _ = http(take(lab), model.Get_Images)
		send(lab, images_loaded(fx.tag))
		text, _ := shown(lab)
		testing.expect_value(t, text, refusal[2])
	}
}

@(test)
an_empty_clipboard_says_so :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab)
	take(lab)
	send(lab, model.Add_Requested{arena = model.new_msg_arena()})
	text, _ := shown(lab)
	testing.expect_value(t, text, "")
	send(lab, model.Add_Requested{arena = model.new_msg_arena(), empty = "Nothing to paste"})
	kind: model.Notice_Kind
	text, kind = shown(lab)
	testing.expect_value(t, text, "Nothing to paste")
	testing.expect_value(t, kind, model.Notice_Kind.Error)
}

@(test)
add_summaries_read_like_the_mac :: proc(t: ^testing.T) {
	failed := proc(labels: ..string) -> [dynamic]model.Add_Failure {
		out := make([dynamic]model.Add_Failure, context.temp_allocator)
		for label in labels do append(&out, model.Add_Failure{label = label, reason = fmt.tprintf("%s is broken", label)})
		return out
	}
	names := proc(values: ..string) -> [dynamic]string {
		out := make([dynamic]string, context.temp_allocator)
		append(&out, ..values)
		return out
	}
	Case :: struct {
		summary: model.Add_Summary,
		message: string,
	}
	cases := []Case {
		{{added = names("x")}, "Added x"},
		{{added = names("x", "y")}, "Added 2 images"},
		{{existing = names("x")}, "x is already in Kura"},
		{{added = names("x"), existing = names("y")}, "Added x · 1 already in Kura"},
		{{existing = names("x"), failed = failed("y")}, "1 already in Kura · Couldn't add y: y is broken"},
		{{existing = names("x", "y")}, "2 already in Kura"},
		{{failed = failed("y", "z")}, "Couldn't add 2: y is broken"},
	}
	for c in cases do testing.expect_value(t, model.add_summary_message(c.summary), c.message)
	testing.expect_value(t, model.add_item_label({source = .Web, url = "https://example.com/"}), "example.com")
	testing.expect_value(t, model.add_item_label({source = .Web, url = "https://example.com/a/b.gif#x"}), "b.gif")
	testing.expect_value(t, model.add_item_label({source = .File, path = `D:\pics\cat.webp`}), "cat.webp")
	testing.expect_value(t, model.add_item_label({source = .Data}), "pasted image")
	testing.expect(t, model.is_stored_data({'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'E', 'B', 'P'}))
	testing.expect(t, !model.is_stored_data({'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'A', 'V', 'E'}))
	testing.expect(t, model.is_stored_data({0xFF, 0xD8, 0xFF, 0xE0}))
	testing.expect(t, model.is_stored_data({'G', 'I', 'F', '8', '9', 'a'}))
}

@(test)
only_the_newest_copy_reaches_the_clipboard :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b"))
	take(lab)
	run(lab, .Copy)
	first, first_args, ok := file_request(take(lab), .Copy)
	testing.expect(t, ok)
	testing.expect_value(t, first_args.file_url, fmt.tprintf("/images/%s/file", hash_of("a")))
	model.copy_image(&lab.m, key(lab, "b"), lab.now)
	second, _, _ := file_request(take(lab), .Copy)
	send(lab, file_ready(first.tag, .Copy, `C:\Temp\a.png`))
	_, wrote := effect(take(lab), model.Fx_Clipboard_Write)
	testing.expect(t, !wrote)
	send(lab, file_ready(second.tag, .Copy, `C:\Temp\b.png`))
	write, wrote_b := effect(take(lab), model.Fx_Clipboard_Write)
	testing.expect(t, wrote_b)
	testing.expect_value(t, write.key, key(lab, "b"))
	testing.expect_value(t, write.path, `C:\Temp\b.png`)
	lab.now = 10
	send(lab, model.Clipboard_Written{generation = write.generation, ok = true})
	testing.expect_value(t, posted_text(lab), "Copied b")
	testing.expect_value(t, lab.m.library.last_copy, model.Copy_Stamp{key = key(lab, "b"), at = 10})
	testing.expect_value(t, lab.m.usage[hash_of("b")].count, 1)
	_, hid := effect(take(lab), model.Fx_Window)
	testing.expect(t, !hid)
	model.copy_image(&lab.m, key(lab, "a"), lab.now)
	stale, _, _ := file_request(take(lab), .Copy)
	model.copy_image(&lab.m, key(lab, "b"), lab.now)
	current, _, _ := file_request(take(lab), .Copy)
	send(lab, failure(stale.tag, "not_found", "gone"))
	testing.expect_value(t, posted_text(lab), "Copied b")
	send(lab, failure(current.tag, "unreachable", "connection refused"))
	testing.expect_value(t, posted_text(lab), "Couldn't copy b")
	model.copy_image(&lab.m, key(lab, "a"), lab.now)
	last, _, _ := file_request(take(lab), .Copy)
	send(lab, file_ready(last.tag, .Copy, `C:\Temp\a.png`))
	write, _ = effect(take(lab), model.Fx_Clipboard_Write)
	send(lab, model.Clipboard_Written{generation = write.generation, ok = false})
	testing.expect_value(t, posted_text(lab), "Couldn't copy a")
}

@(test)
picking_hides_kura_unless_the_config_says_to_stay :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a"))
	take(lab)
	pick_and_copy :: proc(lab: ^Lab) -> []model.Effect {
		model.pick(&lab.m, key(lab, "a"), lab.now)
		fx, _, _ := file_request(take(lab), .Copy)
		send(lab, file_ready(fx.tag, .Copy, `C:\Temp\a.png`))
		write, _ := effect(take(lab), model.Fx_Clipboard_Write)
		send(lab, model.Clipboard_Written{generation = write.generation, ok = true})
		return take(lab)
	}
	window, hid := effect(pick_and_copy(lab), model.Fx_Window)
	testing.expect(t, hid && window.action == .Hide_Main)
	send(lab, model.Timer_Fired{timer = .Config_Refresh})
	fx, _, asked := http(take(lab), model.Get_Config)
	testing.expect(t, asked)
	arena := model.new_msg_arena()
	folder := strings.clone(`C:\Users\me\AppData\Local\kura\thumbnails`, virtual.arena_allocator(arena))
	send(lab, model.Config_Loaded{tag = fx.tag, arena = arena, config = {library_folder = `D:\memes`, thumbnail_folder = folder, close_after_copy = false}})
	testing.expect_value(t, lab.m.library.thumbnail_dir, `C:\Users\me\AppData\Local\kura\thumbnails`)
	testing.expect_value(t, lab.m.library.folder, `D:\memes`)
	_, hid = effect(pick_and_copy(lab), model.Fx_Window)
	testing.expect(t, !hid)
}

@(test)
picking_stays_open_as_soon_as_hiding_is_turned_off :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a"))
	take(lab)
	model.settings_set_close_after_copy(&lab.m, false)
	take(lab)
	model.pick(&lab.m, key(lab, "a"), lab.now)
	fx, _, _ := file_request(take(lab), .Copy)
	send(lab, file_ready(fx.tag, .Copy, `C:\Temp\a.png`))
	write, _ := effect(take(lab), model.Fx_Clipboard_Write)
	send(lab, model.Clipboard_Written{generation = write.generation, ok = true})
	testing.expect_value(t, posted_text(lab), "Copied a")
	_, hid := effect(take(lab), model.Fx_Window)
	testing.expect(t, !hid)
}

@(test)
only_a_server_kura_started_names_the_folders_on_this_machine :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	for owned in ([]bool{false, true}) {
		ready(lab, owned)
		take(lab)
		model.settings_open(&lab.m)
		fx, _, asked := http(take(lab), model.Get_Config)
		testing.expect(t, asked)
		send(lab, model.Config_Loaded{tag = fx.tag, arena = model.new_msg_arena(), config = {library_folder = `D:\memes`, thumbnail_folder = `D:\thumbs`}})
		testing.expect_value(t, lab.m.config.?.library_folder, `D:\memes`)
		testing.expect_value(t, lab.m.library.folder, owned ? `D:\memes` : "")
		testing.expect_value(t, lab.m.library.thumbnail_dir, owned ? `D:\thumbs` : "")
	}
}

@(test)
enter_picks_the_best_match_once_the_search_settles :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("cat", "dog"))
	take(lab)
	model.set_search(&lab.m, "dog", lab.now)
	fx, _, _ := http(take(lab), model.Get_Search)
	model.pick_best_match(&lab.m, lab.now)
	_, _, copying := file_request(take(lab), .Copy)
	testing.expect(t, !copying)
	send(lab, search_hits(fx.tag, "dog"))
	_, args, picked := file_request(take(lab), .Copy)
	testing.expect(t, picked)
	testing.expect_value(t, args.name, "dog")
	testing.expect_value(t, lab.m.library.selection, key(lab, "dog"))
}

@(test)
copy_add_and_delete_before_the_server_starts_say_it_is_starting :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a"))
	run(lab, .Restart_Server)
	effects := take(lab)
	_, restarted := effect(effects, model.Fx_Server)
	testing.expect(t, restarted)
	testing.expect(t, model.is_starting(&lab.m))
	a := key(lab, "a")
	testing.expect(t, !model.copy_image(&lab.m, a, lab.now))
	wait, waiting := timer(take(lab), .Startup_Wait)
	testing.expect(t, waiting)
	testing.expect_value(t, wait.delay, model.STARTUP_WAIT)
	lab.now = 1
	model.add_images(&lab.m, {{source = .Data, data = {0x89, 'P', 'N', 'G'}}}, lab.now)
	model.delete_image(&lab.m, a, lab.now)
	testing.expect_value(t, model.pending_adds(&lab.m), 0)
	_, rearmed := timer(take(lab), .Startup_Wait)
	testing.expect(t, !rearmed)
	lab.now = 5
	send(lab, model.Timer_Fired{timer = .Startup_Wait})
	testing.expect_value(t, posted_text(lab), "Kura is still starting")
	testing.expect_value(t, len(lab.m.library.deferred), 2)
	next, armed := timer(take(lab), .Startup_Wait)
	testing.expect(t, armed)
	testing.expect_value(t, next.delay, 1.0)
	model.dismiss_notice(&lab.m)
	lab.now = 6
	send(lab, model.Timer_Fired{timer = .Startup_Wait})
	testing.expect_value(t, posted_text(lab), "Kura is still starting")
	testing.expect_value(t, len(lab.m.library.deferred), 0)
	testing.expect_value(t, len(lab.m.library.images), 1)
}

@(test)
a_server_that_arrives_while_a_copy_waits_is_used :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a"))
	run(lab, .Restart_Server)
	take(lab)
	model.copy_image(&lab.m, key(lab, "a"), lab.now)
	wait, _ := timer(take(lab), .Startup_Wait)
	ready(lab)
	effects := take(lab)
	_, _, copying := file_request(effects, .Copy)
	testing.expect(t, copying)
	cancel, cancelled := timer(effects, .Startup_Wait)
	testing.expect(t, cancelled && cancel.cancel)
	send(lab, model.Timer_Fired{timer = .Startup_Wait})
	testing.expect_value(t, posted_text(lab), "")
	run(lab, .Restart_Server)
	model.delete_image(&lab.m, key(lab, "a"), lab.now)
	send(lab, model.Server_Failed{arena = model.new_msg_arena(), message = "port in use"})
	testing.expect_value(t, posted_text(lab), "Can't reach Kura")
	testing.expect_value(t, lab.m.posted.?.action_title, "Try Again")
	testing.expect_value(t, http_count(take(lab), model.Delete_Image), 0)
	model.copy_image(&lab.m, key(lab, "a"), lab.now)
	testing.expect_value(t, len(lab.m.library.deferred), 0)
}

@(test)
notices_last_as_long_as_the_mac_shows_them :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	lab.now = 100
	model.show(&lab.m, "Copied a", .Done, lab.now)
	done, _ := timer(take(lab), .Notice_Expiry)
	testing.expect_value(t, done.delay, 2.0)
	testing.expect_value(t, lab.m.posted.?.expires_at, 102.0)
	model.show(&lab.m, "Deleted a", .Done, lab.now, "Undo", .Reload)
	with_action, _ := timer(take(lab), .Notice_Expiry)
	testing.expect_value(t, with_action.delay, 4.0)
	model.show(&lab.m, "Couldn't copy a", .Error, lab.now)
	failed, _ := timer(take(lab), .Notice_Expiry)
	testing.expect_value(t, failed.delay, 4.0)
	testing.expect(t, !failed.cancel)
	testing.expect_value(t, posted_text(lab), "Couldn't copy a")
	lab.now = 103.9
	text, _ := shown(lab)
	testing.expect_value(t, text, "Couldn't copy a")
	lab.now = 104
	text, _ = shown(lab)
	testing.expect_value(t, text, "")
	send(lab, model.Timer_Fired{timer = .Notice_Expiry})
	testing.expect(t, lab.m.posted == nil)
	model.show(&lab.m, "Working", .Progress, lab.now)
	progress, _ := timer(take(lab), .Notice_Expiry)
	testing.expect(t, progress.cancel)
	lab.now = 1000
	text, _ = shown(lab)
	testing.expect_value(t, text, "Working")
	run(lab, .Dismiss_Notice)
	dismissed, _ := timer(take(lab), .Notice_Expiry)
	testing.expect(t, dismissed.cancel)
	testing.expect(t, lab.m.posted == nil)
}

@(test)
a_menu_command_goes_to_the_selected_image_once :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("one", "two"))
	one, two := key(lab, "one"), key(lab, "two")
	model.select(&lab.m, two)
	run(lab, .Add_Tag)
	testing.expect(t, !model.fulfill_action(&lab.m, .Add_Tag, one))
	testing.expect(t, !model.fulfill_action(&lab.m, .Scan, two))
	testing.expect(t, lab.m.library.pending != nil)
	testing.expect(t, model.fulfill_action(&lab.m, .Add_Tag, two))
	testing.expect(t, !model.fulfill_action(&lab.m, .Add_Tag, two))
	testing.expect(t, lab.m.library.pending == nil)
	model.select(&lab.m, one)
	run(lab, .Add_Tag)
	model.select(&lab.m, two)
	run(lab, .Scan_Text)
	testing.expect(t, !model.fulfill_action(&lab.m, .Add_Tag, one))
	testing.expect(t, model.fulfill_action(&lab.m, .Scan, two))
	model.select(&lab.m, 0)
	run(lab, .Rename)
	testing.expect(t, lab.m.library.pending == nil)
	model.select(&lab.m, one)
	run(lab, .Delete)
	testing.expect_value(t, lab.m.library.pending.?.kind, model.Image_Action_Kind.Delete)
}

@(test)
scan_says_what_it_will_do_to_the_text :: proc(t: ^testing.T) {
	image: model.Image
	testing.expect_value(t, model.scan_title(&image), "Scan for Text")
	image.caption = model.Caption{text = "hi", source = .Ocr}
	testing.expect_value(t, model.scan_title(&image), "Scan Again")
	image.caption = model.Caption{text = "hi", source = .Manual}
	testing.expect_value(t, model.scan_title(&image), "Replace with Scan…")
}

@(test)
edits_patch_the_image_and_explain_failures :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	a_key: model.Image_Key
	testing.expect_value(t, model.rename(&lab.m, a_key, "x"), u64(0))
	serve(t, lab, ..named("a", "b"))
	take(lab)
	a := key(lab, "a")
	model.set_search(&lab.m, "a", lab.now)
	fx, _, _ := http(take(lab), model.Get_Search)
	send(lab, search_hits(fx.tag, "a", "b"))
	id := model.rename(&lab.m, a, "b")
	renaming, args, _ := http(take(lab), model.Patch_Name)
	testing.expect_value(t, args.name, "b")
	testing.expect(t, lab.m.library.edit.running)
	send(lab, failure(renaming.tag, "name_taken", "taken"))
	testing.expect_value(t, lab.m.library.edit.id, id)
	testing.expect_value(t, lab.m.library.edit.failure, model.Edit_Failure.Name_Taken)
	testing.expect_value(t, model.edit_failure_message(lab.m.library.edit, "b"), "Another image is already named “b”.")
	model.add_tag(&lab.m, a, "x/y")
	tagging, tag_args, _ := http(take(lab), model.Post_Tag)
	testing.expect_value(t, tag_args.tag, "x/y")
	send(lab, failure(tagging.tag, "invalid_input", "Tags can't be empty"))
	testing.expect_value(t, model.edit_failure_message(lab.m.library.edit), "Tags can't be empty")
	model.rename(&lab.m, a, "cat")
	fx, _, _ = http(take(lab), model.Patch_Name)
	send(lab, changed(fx.tag, {name = "cat", hash = "a"}))
	testing.expect(t, !lab.m.library.edit.running)
	testing.expect_value(t, lab.m.library.edit.failure, model.Edit_Failure.None)
	testing.expect_value(t, lab.m.library.images[lab.m.library.index[a]].name, "cat")
	testing.expect_value(t, http_count(take(lab), model.Get_Search), 1)
	send(lab, changed({owner = .Captions, call = typeid_of(model.Put_Caption), key = a, generation = 1}, {name = "cat", tags = {"ocr"}, hash = "a"}))
	testing.expect_value(t, http_count(take(lab), model.Get_Search), 0)
	testing.expect_value(t, lab.m.library.images[lab.m.library.index[a]].tags[0], "ocr")
	model.remove_tag(&lab.m, a, "ocr")
	fx, _, _ = http(take(lab), model.Delete_Tag)
	send(lab, failure(fx.tag, "not_found", "no image"))
	testing.expect_value(t, posted_text(lab), "That image was already deleted")
	testing.expect_value(t, lab.m.library.edit.failure, model.Edit_Failure.None)
	testing.expect_value(t, http_count(take(lab), model.Get_Images), 1)
	model.set_caption(&lab.m, a, "")
	_, caption, cleared := http(take(lab), model.Put_Caption)
	testing.expect(t, cleared && caption.source == .Manual && caption.text == "")
	send(lab, model.Server_Exited{arena = model.new_msg_arena(), status = 1})
	model.set_caption(&lab.m, a, "hello")
	testing.expect_value(t, http_count(take(lab), model.Put_Caption), 0)
	testing.expect_value(t, lab.m.library.edit.failure, model.Edit_Failure.Unavailable)
	testing.expect_value(t, model.edit_failure_message(lab.m.library.edit), "Kura isn't connected.")
}

@(test)
an_edit_nobody_watches_any_more_reports_its_failure :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	serve(t, lab, ..named("a", "b"))
	take(lab)
	a := key(lab, "a")
	model.rename(&lab.m, a, "b")
	renaming, _, _ := http(take(lab), model.Patch_Name)
	model.add_tag(&lab.m, a, "x")
	tagging, _, _ := http(take(lab), model.Post_Tag)
	send(lab, failure(renaming.tag, "name_taken", "taken"))
	testing.expect_value(t, posted_text(lab), "That name is already taken.")
	testing.expect(t, lab.m.library.edit.running)
	testing.expect_value(t, lab.m.library.edit.failure, model.Edit_Failure.None)
	model.edit_detach(&lab.m)
	testing.expect(t, !lab.m.library.edit.running)
	send(lab, failure(tagging.tag, "internal", "The disk is full"))
	testing.expect_value(t, posted_text(lab), "The disk is full")
	testing.expect_value(t, lab.m.library.edit.failure, model.Edit_Failure.None)
}

@(test)
facts_are_learned_one_image_at_a_time :: proc(t: ^testing.T) {
	lab := lab_open()
	defer lab_close(lab)
	ready(lab)
	send(lab, model.Events_Open{})
	fx, _, _ := http(take(lab), model.Get_Images)
	send(lab, images_loaded(fx.tag, ..named("a", "b", "c")))
	effects := take(lab)
	testing.expect_value(t, http_count(effects, model.Get_File), 1)
	first, args, _ := file_request(effects, .Facts)
	testing.expect_value(t, args.name, "a")
	model.want_facts(&lab.m, key(lab, "c"))
	testing.expect_value(t, http_count(take(lab), model.Get_File), 0)
	send(lab, file_ready(first.tag, .Facts, `C:\Temp\a.png`))
	read, reading := effect(take(lab), model.Fx_Facts)
	testing.expect(t, reading && read.key == key(lab, "a"))
	send(lab, model.Facts_Read{key = read.key, facts = model.Facts{width = 640, height = 480}})
	second, second_args, _ := file_request(take(lab), .Facts)
	testing.expect_value(t, second_args.name, "c")
	testing.expect_value(t, lab.m.library.facts[key(lab, "a")].width, 640)
	send(lab, failure(second.tag, "not_found", "gone"))
	third, _, _ := file_request(take(lab), .Facts)
	send(lab, file_ready(third.tag, .Facts, `C:\Temp\b.png`))
	read, _ = effect(take(lab), model.Fx_Facts)
	send(lab, model.Facts_Read{key = read.key})
	_, persisted := effect(take(lab), model.Fx_Persist)
	testing.expect(t, persisted)
	testing.expect_value(t, len(lab.m.library.facts), 1)
}
