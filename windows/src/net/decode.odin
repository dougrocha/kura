package net

import "core:fmt"
import "core:mem/virtual"
import "core:time"
import "../model"

@(private = "file")
Wire_Caption :: struct {
	text:   string,
	source: string,
	engine: Maybe(string),
}

@(private = "file")
Wire_Image :: struct {
	hash:          string,
	name:          string,
	mime_type:     Maybe(string),
	created_at:    string,
	tags:          []string,
	file_url:      string,
	thumbnail_url: string,
	caption:       Maybe(Wire_Caption),
}

@(private = "file")
Wire_Search :: struct {
	seq:  u64,
	hits: []model.Search_Hit,
}

@(private = "file")
Wire_Config :: struct {
	path:             string,
	library:          Maybe(string),
	library_folder:   string,
	thumbnail_folder: string,
	close_after_copy: bool,
}

@(private = "file")
Wire_Tailscale :: struct {
	enabled: bool,
	login:   Maybe(string),
	address: Maybe(string),
	off:     Maybe(string),
}

@(private = "file")
Wire_This_Device :: struct {
	name:        string,
	fingerprint: string,
	port:        int,
	tailscale:   Wire_Tailscale,
}

@(private = "file")
Wire_Row :: struct {
	name:           string,
	fingerprint:    string,
	address:        Maybe(string),
	tailscale_name: Maybe(string),
	paired_at:      Maybe(string),
	last_synced:    Maybe(string),
	last_error:     Maybe(string),
	problem:        Maybe(string),
	trust:          []string,
}

@(private = "file")
Wire_Rows :: struct {
	paired: []Wire_Row,
}

@(private = "file")
Wire_Pairing :: struct {
	link: string,
}

@(private = "file")
Wire_Paired :: struct {
	fingerprint: string,
}

@(private = "file")
Wire_Error :: struct {
	code:    string,
	message: string,
}

BAD_RESPONSE :: model.Api_Error {
	code    = "bad_response",
	message = "Kura's server sent an answer the app doesn't understand.",
}

ANIMATABLE_MIME := [?]string{"image/gif", "image/webp"}

image_from_wire :: proc(w: Wire_Image) -> model.Image {
	image := model.Image {
		hash          = w.hash,
		name          = w.name,
		mime          = w.mime_type.? or_else "",
		created_at    = w.created_at,
		tags          = w.tags,
		file_url      = w.file_url,
		thumbnail_url = w.thumbnail_url,
	}
	for mime in ANIMATABLE_MIME do image.animatable ||= image.mime == mime
	if c, has := w.caption.?; has {
		image.caption = model.Caption {
			text   = c.text,
			source = c.source == "manual" ? .Manual : .Ocr,
			engine = c.engine.? or_else "",
		}
	}
	return image
}

decode_error :: proc(status: int, body: []u8) -> model.Api_Error {
	w: Wire_Error
	if model.json_read(body, &w) && w.code != "" {
		return {code = w.code, message = w.message, status = status}
	}
	return {code = fmt.aprintf("http_%d", status), message = fmt.aprintf("Server answered %d", status), status = status}
}

problem_from_wire :: proc(problem: Maybe(string), last_error: string) -> model.Device_Problem {
	switch problem.? or_else "" {
	case "offline":
		return .Offline
	case "refused":
		return .Refused
	case "diverged":
		return .Diverged
	case "":
		return last_error == "" ? .None : .Other
	}
	return .Other
}

unix_seconds :: proc(text: string) -> Maybe(i64) {
	t, consumed := time.rfc3339_to_time_utc(text)
	if consumed == 0 do return nil
	return time.to_unix_seconds(t)
}

row_from_wire :: proc(w: Wire_Row) -> model.Device_Row {
	row := model.Device_Row {
		name           = w.name,
		fingerprint    = w.fingerprint,
		address        = w.address.? or_else "",
		tailscale_name = w.tailscale_name.? or_else "",
		last_error     = w.last_error.? or_else "",
	}
	if paired, has := w.paired_at.?; has do row.paired_at, _ = time.rfc3339_to_time_utc(paired)
	if synced, has := w.last_synced.?; has do row.last_synced = unix_seconds(synced)
	row.problem = problem_from_wire(w.problem, row.last_error)
	for trust in w.trust {
		switch trust {
		case "paired":
			row.trust += {.Paired}
		case "tailnet":
			row.trust += {.Tailnet}
		}
	}
	return row
}

rows_from_wire :: proc(w: Wire_Rows) -> []model.Device_Row {
	rows := make([]model.Device_Row, len(w.paired))
	for row, i in w.paired do rows[i] = row_from_wire(row)
	return rows
}

@(private = "file")
read_answer :: proc(body: []u8, wire: ^$T) -> bool {
	if len(body) == 0 || body[0] != '{' && body[0] != '[' do return false
	return model.json_read(body, wire)
}

decode_success :: proc(r: ^Request, response: Response, arena: ^virtual.Arena) -> (msg: model.Msg, err: model.Api_Error, ok: bool) {
	context.allocator = virtual.arena_allocator(arena)
	body := response.body
	switch r.reply {
	case .Done, .File:
	case .Images:
		wire: []Wire_Image
		if !read_answer(body, &wire) do return nil, BAD_RESPONSE, false
		images := make([]model.Image, len(wire))
		for w, i in wire {
			if w.hash == "" do return nil, BAD_RESPONSE, false
			images[i] = image_from_wire(w)
		}
		return model.Images_Loaded{tag = r.tag, arena = arena, images = images}, {}, true
	case .Search:
		wire: Wire_Search
		if !read_answer(body, &wire) do return nil, BAD_RESPONSE, false
		return model.Search_Done{tag = r.tag, arena = arena, hits = wire.hits}, {}, true
	case .Image:
		wire: Wire_Image
		if !read_answer(body, &wire) || wire.hash == "" do return nil, BAD_RESPONSE, false
		return model.Image_Changed{tag = r.tag, arena = arena, image = image_from_wire(wire)}, {}, true
	case .Added:
		wire: Wire_Image
		if !read_answer(body, &wire) || wire.hash == "" do return nil, BAD_RESPONSE, false
		return model.Added{tag = r.tag, arena = arena, image = image_from_wire(wire), created = response.status == 201}, {}, true
	case .Config:
		wire: Wire_Config
		if !read_answer(body, &wire) do return nil, BAD_RESPONSE, false
		config := model.Server_Config {
			path             = wire.path,
			library          = wire.library.? or_else "",
			library_folder   = wire.library_folder,
			thumbnail_folder = wire.thumbnail_folder,
			close_after_copy = wire.close_after_copy,
		}
		return model.Config_Loaded{tag = r.tag, arena = arena, config = config}, {}, true
	case .This_Device:
		wire: Wire_This_Device
		if !read_answer(body, &wire) || wire.fingerprint == "" do return nil, BAD_RESPONSE, false
		login, signed_in := wire.tailscale.login.?
		device := model.This_Device {
			name = wire.name,
			fingerprint = wire.fingerprint,
			port = wire.port,
			tailscale = {
				enabled = wire.tailscale.enabled,
				signed_in = signed_in,
				login = login,
				address = wire.tailscale.address.? or_else "",
				off = wire.tailscale.off.? or_else "",
			},
		}
		return model.This_Device_Loaded{tag = r.tag, arena = arena, device = device}, {}, true
	case .Devices:
		wire: Wire_Rows
		if !read_answer(body, &wire) do return nil, BAD_RESPONSE, false
		return model.Devices_Loaded{tag = r.tag, arena = arena, rows = rows_from_wire(wire)}, {}, true
	case .Pairing:
		wire: Wire_Pairing
		if !read_answer(body, &wire) || wire.link == "" do return nil, BAD_RESPONSE, false
		return model.Pairing_Started{tag = r.tag, arena = arena, link = wire.link}, {}, true
	case .Paired:
		wire: Wire_Paired
		if !read_answer(body, &wire) || wire.fingerprint == "" do return nil, BAD_RESPONSE, false
		return model.Device_Paired{tag = r.tag, arena = arena, fingerprint = wire.fingerprint}, {}, true
	}
	return model.Request_Done{tag = r.tag}, {}, true
}
