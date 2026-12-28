package model

import "core:crypto/hash"
import "core:encoding/json"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"

SNAPSHOT_DIGEST_BYTES :: 6

@(private = "file")
Saved_Caption :: struct {
	text:   string,
	source: string,
	engine: string,
}

@(private = "file")
Saved_Image :: struct {
	hash:          string,
	name:          string,
	mime_type:     string,
	created_at:    string,
	tags:          []string,
	file_url:      string,
	thumbnail_url: string,
	caption:       Maybe(Saved_Caption),
	animatable:    bool,
}

@(private = "file")
Saved_Library :: struct {
	images:           Maybe([]Saved_Image),
	library_folder:   string,
	thumbnail_folder: string,
	facts:            map[string]Facts,
}

snapshot_file_name :: proc(library: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "library")
	if library != "" {
		digest: [32]u8
		hash.hash_string_to_buffer(.SHA256, library, digest[:])
		strings.write_byte(&b, '-')
		HEX := "0123456789abcdef"
		for part in digest[:SNAPSHOT_DIGEST_BYTES] {
			strings.write_byte(&b, HEX[part >> 4])
			strings.write_byte(&b, HEX[part & 15])
		}
	}
	strings.write_string(&b, ".json")
	return strings.to_string(b)
}

@(private = "file")
clone_image :: proc(image: Image, allocator: mem.Allocator) -> Image {
	kept := image
	kept.hash = strings.clone(image.hash, allocator)
	kept.name = strings.clone(image.name, allocator)
	kept.mime = strings.clone(image.mime, allocator)
	kept.created_at = strings.clone(image.created_at, allocator)
	kept.file_url = strings.clone(image.file_url, allocator)
	kept.thumbnail_url = strings.clone(image.thumbnail_url, allocator)
	kept.tags = make([]string, len(image.tags), allocator)
	for tag, i in image.tags do kept.tags[i] = strings.clone(tag, allocator)
	if caption, ok := image.caption.?; ok {
		kept.caption = Caption {
			text   = strings.clone(caption.text, allocator),
			source = caption.source,
			engine = strings.clone(caption.engine, allocator),
		}
	}
	return kept
}

snapshot_capture :: proc(m: ^Model) -> Snapshot {
	s := Snapshot {
		arena = new_msg_arena(),
	}
	allocator := virtual.arena_allocator(s.arena)
	s.images = make([]Image, len(m.library.images), allocator)
	s.facts = make(map[string]Facts, allocator)
	for image, i in m.library.images {
		s.images[i] = clone_image(image, allocator)
		if facts, ok := m.library.facts[image.key]; ok do s.facts[s.images[i].hash] = facts
	}
	s.folder = strings.clone(m.library.folder, allocator)
	s.thumbnail_dir = strings.clone(m.library.thumbnail_dir, allocator)
	return s
}

snapshot_destroy :: proc(s: ^Snapshot) {
	free_msg_arena(s.arena)
	s^ = {}
}

snapshot_write :: proc(b: ^strings.Builder, s: Snapshot) {
	images := make([]Saved_Image, len(s.images), context.temp_allocator)
	for image, i in s.images {
		images[i] = Saved_Image {
			hash          = image.hash,
			name          = image.name,
			mime_type     = image.mime,
			created_at    = image.created_at,
			tags          = image.tags,
			file_url      = image.file_url,
			thumbnail_url = image.thumbnail_url,
			animatable    = image.animatable,
		}
		if caption, ok := image.caption.?; ok {
			images[i].caption = Saved_Caption {
				text   = caption.text,
				source = caption.source == .Manual ? "manual" : "ocr",
				engine = caption.engine,
			}
		}
	}
	options := json.Marshal_Options {
		sort_maps_by_key = true,
	}
	saved := Saved_Library {
		images           = images,
		library_folder   = s.folder,
		thumbnail_folder = s.thumbnail_dir,
		facts            = s.facts,
	}
	err := json.marshal_to_builder(b, saved, options)
	assert(err == nil)
}

snapshot_read :: proc(data: []u8) -> (s: Snapshot, ok: bool) {
	kept := Snapshot {
		arena = new_msg_arena(),
	}
	if !decode_snapshot(data, &kept) {
		snapshot_destroy(&kept)
		return {}, false
	}
	return kept, true
}

@(private = "file")
decode_snapshot :: proc(data: []u8, s: ^Snapshot) -> bool {
	allocator := virtual.arena_allocator(s.arena)
	saved: Saved_Library
	json_read(data, &saved, allocator) or_return
	images := saved.images.? or_return
	s.images = make([]Image, len(images), allocator)
	for image, i in images {
		if image.hash == "" || image.file_url == "" do return false
		s.images[i] = Image {
			hash          = image.hash,
			name          = image.name,
			mime          = image.mime_type,
			created_at    = image.created_at,
			tags          = image.tags,
			file_url      = image.file_url,
			thumbnail_url = image.thumbnail_url,
			animatable    = image.animatable,
		}
		if caption, has := image.caption.?; has {
			s.images[i].caption = Caption {
				text   = caption.text,
				source = caption.source == "manual" ? .Manual : .Ocr,
				engine = caption.engine,
			}
		}
	}
	s.folder = saved.library_folder
	s.thumbnail_dir = saved.thumbnail_folder
	s.facts = saved.facts
	return true
}

snapshot_restore :: proc(m: ^Model, s: Snapshot) {
	release_images(m)
	m.library.arena = s.arena
	m.library.images = s.images
	for &image in m.library.images do image.key = intern_key(m, image.hash)
	reindex(m)
	for hash, facts in s.facts {
		key := intern_key(m, hash)
		if key in m.library.index do m.library.facts[key] = facts
	}
	m.library.folder = keep_string(m, s.folder)
	m.library.thumbnail_dir = keep_string(m, s.thumbnail_dir)
	m.library.has_library = true
	rebuild_visible(m)
}

SETTINGS_DEVICES_SECTION :: "devices"

saved_settings_write :: proc(b: ^strings.Builder, settings: Settings, labels: map[string]Device_Label) {
	settings_write(b, settings)
	if len(labels) == 0 do return
	strings.write_string(b, "\n[" + SETTINGS_DEVICES_SECTION + "]\n")
	fingerprints, _ := slice.map_keys(labels, context.temp_allocator)
	slice.sort(fingerprints)
	for fingerprint in fingerprints {
		label := labels[fingerprint]
		if label.name != "" {
			strings.write_string(b, fingerprint)
			strings.write_string(b, ".name = ")
			write_quoted(b, label.name)
			strings.write_byte(b, '\n')
		}
		if label.icon != "" {
			strings.write_string(b, fingerprint)
			strings.write_string(b, ".icon = ")
			strings.write_string(b, label.icon)
			strings.write_byte(b, '\n')
		}
	}
}

saved_settings_read :: proc(text: string, allocator := context.allocator) -> (settings: Settings, labels: map[string]Device_Label, problems: [dynamic]Settings_Problem) {
	body := strings.trim_prefix(text, "\ufeff")
	settings, problems = settings_parse(body, allocator)
	labels = make(map[string]Device_Label, allocator)
	inside := false
	line_number := 0
	for raw in strings.split_lines_iterator(&body) {
		line_number += 1
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' do continue
		if line[0] == '[' {
			inside = section_name(line) == SETTINGS_DEVICES_SECTION
			continue
		}
		if !inside || strings.index_byte(line, '=') < 0 do continue
		if !read_label(&labels, line, allocator) {
			append(&problems, Settings_Problem{line_number, "the device label is not one Kura can read"})
		}
	}
	return
}

@(private = "file")
section_name :: proc(line: string) -> string {
	end := strings.index_byte(line, ']')
	if end < 0 do return ""
	return strings.trim_space(line[1:end])
}

@(private = "file")
read_label :: proc(labels: ^map[string]Device_Label, line: string, allocator: mem.Allocator) -> bool {
	eq := strings.index_byte(line, '=')
	name := strings.trim_space(line[:eq])
	value := strings.trim_space(line[eq + 1:])
	dot := strings.last_index_byte(name, '.')
	if dot <= 0 do return false
	fingerprint := name[:dot]
	label := labels[fingerprint]
	switch name[dot + 1:] {
	case "name":
		label.name = read_quoted(value, allocator) or_return
	case "icon":
		if note := strings.index(value, " #"); note >= 0 do value = strings.trim_space(value[:note])
		icon := device_icon_from_symbol(value) or_return
		label.icon = DEVICE_ICON_SYMBOLS[icon]
	case:
		return false
	}
	if fingerprint in labels {
		labels[fingerprint] = label
	} else {
		labels[strings.clone(fingerprint, allocator)] = label
	}
	return true
}

@(private = "file")
write_quoted :: proc(b: ^strings.Builder, text: string) {
	HEX := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		switch c := text[i]; {
		case c == '"' || c == '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case c < ' ' || c == 0x7f:
			strings.write_string(b, `\u00`)
			strings.write_byte(b, HEX[c >> 4])
			strings.write_byte(b, HEX[c & 15])
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
read_quoted :: proc(value: string, allocator: mem.Allocator) -> (text: string, ok: bool) {
	if len(value) < 2 || value[0] != '"' do return
	end := 1
	for end < len(value) && value[end] != '"' do end += value[end] == '\\' ? 2 : 1
	if end >= len(value) do return
	rest := strings.trim_space(value[end + 1:])
	if rest != "" && rest[0] != '#' do return
	plain, _, err := strconv.unquote_string(value[:end + 1], context.temp_allocator)
	if err != nil do return
	return strings.clone(plain, allocator), true
}
