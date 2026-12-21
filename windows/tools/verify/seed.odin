package verify

import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "../../src/model"

FIXTURE_COUNT :: 12

LEFT_WITHOUT_PREVIEW :: "Loading spinner"

Fixture_Caption :: struct {
	text:   string,
	source: string,
	engine: string,
}

Fixture :: struct {
	file:    string,
	name:    string,
	tags:    []string,
	caption: Maybe(Fixture_Caption),
}

Seeded :: struct {
	fixture: Fixture,
	path:    string,
	hash:    string,
	mime:    string,
}

data_dir :: proc() -> string {
	return join(windows_root(), "tests", "data")
}

load_fixtures :: proc(allocator := context.allocator) -> (fixtures: []Fixture, problem: string) {
	data, err := os.read_entire_file_from_path(join(data_dir(), "library.json"), allocator)
	if err != nil do return nil, "couldn't read tests/data/library.json"
	if json.unmarshal(data, &fixtures, allocator = allocator) != nil do return nil, "tests/data/library.json isn't valid"
	return fixtures, ""
}

mime_for :: proc(file: string) -> string {
	switch strings.to_lower(filepath.ext(file), context.temp_allocator) {
	case ".png":
		return "image/png"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".gif":
		return "image/gif"
	case ".webp":
		return "image/webp"
	}
	return ""
}

source_of :: proc(name: string) -> model.Caption_Source {
	return name == "ocr" ? .Ocr : .Manual
}

seed :: proc(r: ^Report, s: ^Session) -> []Seeded {
	fixtures, problem := load_fixtures()
	if !expect(r, problem == "", "read tests/data/library.json%s", problem == "" ? "" : fmt.tprintf(": %s", problem)) do return nil
	if !expect(r, len(fixtures) == FIXTURE_COUNT, "library.json lists %d fixtures (want %d)", len(fixtures), FIXTURE_COUNT) do return nil

	seeded := make([dynamic]Seeded)
	for f in fixtures {
		path := join(data_dir(), f.file)
		if !os.exists(path) {
			fail(r, "fixture %s is missing", f.file)
			continue
		}
		item := Seeded {
			fixture = f,
			path    = strings.clone(path),
		}
		if seed_one(r, s, &item) do append(&seeded, item)
	}
	if !expect(r, len(seeded) == FIXTURE_COUNT, "seeded %d of %d fixtures", len(seeded), FIXTURE_COUNT) do return nil
	return seeded[:]
}

@(private = "file")
seed_one :: proc(r: ^Report, s: ^Session, item: ^Seeded) -> bool {
	f := item.fixture
	reply, problem := call(s, model.Post_File{path = item.path, file_name = f.file})
	if problem != "" {
		fail(r, "upload %s: %s", f.file, problem)
		return false
	}
	added, is_added := reply.(model.Added)
	if !is_added {
		fail(r, "upload %s: unexpected reply %v", f.file, reply)
		return false
	}
	item.hash = strings.clone(added.image.hash)
	item.mime = strings.clone(added.image.mime)
	if !added.created {
		fail(r, "upload %s: server already had %s", f.file, item.hash)
		return false
	}
	image := added.image
	if image.name != f.name {
		reply, problem = call(s, model.Patch_Name{hash = item.hash, name = f.name})
		if problem != "" {
			fail(r, "rename %s: %s", f.file, problem)
			return false
		}
		image = reply.(model.Image_Changed).image
	}
	for tag in f.tags {
		reply, problem = call(s, model.Post_Tag{hash = item.hash, tag = tag})
		if problem != "" {
			fail(r, "tag %s with %q: %s", f.file, tag, problem)
			return false
		}
		image = reply.(model.Image_Changed).image
	}
	if c, has := f.caption.?; has {
		reply, problem = call(s, model.Put_Caption{hash = item.hash, source = source_of(c.source), text = c.text, engine = c.engine})
		if problem != "" {
			fail(r, "caption %s: %s", f.file, problem)
			return false
		}
		image = reply.(model.Image_Changed).image
	}
	pass(r, "seed %-18s %s  %-10s \"%s\"", f.file, item.hash[:min(12, len(item.hash))], item.mime, image.name)
	return true
}

sorted_copy :: proc(tags: []string) -> []string {
	out := slice.clone(tags, context.temp_allocator)
	slice.sort(out)
	return out
}

caption_matches :: proc(want: Maybe(Fixture_Caption), got: Maybe(model.Caption)) -> bool {
	w, has_want := want.?
	g, has_got := got.?
	if has_want != has_got do return false
	if !has_want do return true
	return g.text == w.text && g.source == source_of(w.source) && g.engine == w.engine
}

list_back :: proc(r: ^Report, s: ^Session, seeded: []Seeded) {
	reply, problem := call(s, model.Get_Images{})
	if problem != "" {
		fail(r, "list /images: %s", problem)
		return
	}
	images := reply.(model.Images_Loaded).images
	expect(r, len(images) == len(seeded), "GET /images lists %d images (want %d)", len(images), len(seeded))
	for item in seeded {
		f := item.fixture
		found: ^model.Image
		for &image in images {
			if image.hash == item.hash do found = &image
		}
		if found == nil {
			fail(r, "listed %s (%s)", f.file, item.hash)
			continue
		}
		problems := make([dynamic]string, context.temp_allocator)
		if found.name != f.name do append(&problems, fmt.tprintf("name %q", found.name))
		if found.mime != mime_for(f.file) do append(&problems, fmt.tprintf("mime %q", found.mime))
		if !slice.equal(sorted_copy(found.tags), sorted_copy(f.tags)) do append(&problems, fmt.tprintf("tags %v", found.tags))
		if !caption_matches(f.caption, found.caption) do append(&problems, fmt.tprintf("caption %v", found.caption))
		if len(problems) > 0 {
			fail(r, "listed %s: %s", f.file, strings.join(problems[:], ", ", context.temp_allocator))
			continue
		}
		pass(r, "listed %-18s name, mime, %d tags, caption %s", f.file, len(f.tags), f.caption == nil ? "none" : "match")
		check_bytes(r, s, f, found^)
		check_thumbnail(r, s, f, found^)
	}
	make_previews(r, s, images)
}

@(private = "file")
make_previews :: proc(r: ^Report, s: ^Session, images: []model.Image) {
	asked := make([dynamic]model.Http_Args, context.temp_allocator)
	for image in images do if image.name != LEFT_WITHOUT_PREVIEW {
		append(&asked, model.Get_File{file_url = thumbnail_url(image, "preview"), name = image.name, purpose = .Facts})
	}
	made, problem := call_all(s, asked[:])
	expect(r, made == FIXTURE_COUNT - 1, "made %d of %d previews%s", made, FIXTURE_COUNT - 1, problem)
}

@(private = "file")
thumbnail_url :: proc(image: model.Image, size: string) -> string {
	return fmt.tprintf("%s%ssize=%s", image.thumbnail_url, strings.contains(image.thumbnail_url, "?") ? "&" : "?", size)
}

@(private = "file")
check_bytes :: proc(r: ^Report, s: ^Session, f: Fixture, image: model.Image) {
	reply, problem := call(s, model.Get_File{file_url = image.file_url, name = image.name, purpose = .Facts})
	if problem != "" {
		fail(r, "download %s: %s", f.file, problem)
		return
	}
	got, got_err := os.read_entire_file_from_path(reply.(model.File_Ready).path, context.temp_allocator)
	want, want_err := os.read_entire_file_from_path(join(data_dir(), f.file), context.temp_allocator)
	same := got_err == nil && want_err == nil && bytes.equal(got, want)
	expect(r, same, "download %-18s %d bytes, identical to the fixture", f.file, len(got))
}

@(private = "file")
check_thumbnail :: proc(r: ^Report, s: ^Session, f: Fixture, image: model.Image) {
	reply, problem := call(s, model.Get_File{file_url = thumbnail_url(image, "grid"), name = image.name, purpose = .Facts})
	if problem != "" {
		fail(r, "thumbnail %s: %s", f.file, problem)
		return
	}
	data, err := os.read_entire_file_from_path(reply.(model.File_Ready).path, context.temp_allocator)
	kind := image_kind(data)
	expect(r, err == nil && kind != "", "thumbnail %-17s %d bytes of %s", f.file, len(data), kind == "" ? "unknown data" : kind)
}

image_kind :: proc(data: []u8) -> string {
	switch {
	case bytes.has_prefix(data, {0x89, 'P', 'N', 'G'}):
		return "PNG"
	case bytes.has_prefix(data, {0xff, 0xd8, 0xff}):
		return "JPEG"
	case bytes.has_prefix(data, transmute([]u8)string("GIF8")):
		return "GIF"
	case len(data) >= 12 && string(data[0:4]) == "RIFF" && string(data[8:12]) == "WEBP":
		return "WebP"
	}
	return ""
}
