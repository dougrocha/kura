package net

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "../model"

MAX_FILE_NAME :: 200

PURPOSE_FOLDERS := [model.File_Purpose]string {
	.Copy  = "Copy",
	.Paste = "Paste",
	.Drag  = "Drag",
	.Facts = "Facts",
	.Ocr   = "Ocr",
}

LATEST_WINS :: bit_set[model.File_Purpose]{.Copy, .Paste, .Drag, .Ocr}

RESERVED_NAMES := [?]string {
	"CON", "PRN", "AUX", "NUL",
	"COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
	"LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
}

extension_for :: proc(content_type: string) -> string {
	mime := content_type
	if semi := strings.index_byte(mime, ';'); semi >= 0 do mime = mime[:semi]
	switch strings.trim_space(mime) {
	case "image/png":
		return "png"
	case "image/jpeg":
		return "jpg"
	case "image/gif":
		return "gif"
	case "image/webp":
		return "webp"
	}
	return "img"
}

file_name :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for r in name {
		switch r {
		case 0 ..< 32, '<', '>', ':', '"', '/', '\\', '|', '?', '*':
			strings.write_byte(&b, '-')
		case:
			strings.write_rune(&b, r)
		}
		if strings.builder_len(b) >= MAX_FILE_NAME do break
	}
	cleaned := strings.trim_right(strings.to_string(b), ". ")
	for len(cleaned) > MAX_FILE_NAME || !utf8.valid_string(cleaned) {
		_, size := utf8.decode_last_rune_in_string(cleaned)
		cleaned = cleaned[:len(cleaned) - max(size, 1)]
	}
	if cleaned == "" do return "image"
	stem := cleaned
	if dot := strings.index_byte(stem, '.'); dot >= 0 do stem = stem[:dot]
	for reserved in RESERVED_NAMES {
		if strings.equal_fold(stem, reserved) do return fmt.aprintf("_%s", cleaned, allocator = allocator)
	}
	return cleaned
}

default_files_dir :: proc(allocator := context.allocator) -> string {
	temp, _ := os.temp_directory(context.temp_allocator)
	return strings.concatenate({temp, "\\Kura"}, allocator)
}

file_destination :: proc(files_dir: string, purpose: model.File_Purpose, id: u64, name, content_type: string, allocator := context.allocator) -> (path: string, ok: bool) {
	folder := strings.concatenate({files_dir, "\\", PURPOSE_FOLDERS[purpose]}, context.temp_allocator)
	if purpose in LATEST_WINS do prune_older(folder, id)
	dir := fmt.tprintf("%s\\%d", folder, id)
	if os.make_directory_all(dir) != nil do return
	return fmt.aprintf("%s\\%s.%s", dir, file_name(name, context.temp_allocator), extension_for(content_type), allocator = allocator), true
}

@(private = "file")
prune_older :: proc(folder: string, id: u64) {
	entries, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil do return
	for entry in entries {
		older, parsed := strconv.parse_u64(entry.name, 10)
		if entry.type == .Directory && parsed && older < id do os.remove_all(entry.fullpath)
	}
}
