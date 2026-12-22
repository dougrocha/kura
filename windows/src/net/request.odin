package net

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "../model"

Method :: enum u8 {
	GET,
	POST,
	PUT,
	PATCH,
	DELETE,
}

Reply :: enum u8 {
	Done,
	Images,
	Search,
	Image,
	Added,
	File,
	Config,
	This_Device,
	Devices,
	Pairing,
	Paired,
}

Request :: struct {
	id:           u64,
	tag:          model.Request_Tag,
	target:       Target,
	endpoint:     Endpoint,
	method:       Method,
	path:         string,
	body:         []u8,
	body_file:    string,
	content_type: string,
	patience:     Patience,
	reply:        Reply,
	purpose:      model.File_Purpose,
	file_name:    string,
	missing_ok:   bool,
	exchange:     Exchange,
	arena:        virtual.Arena,
}

@(private = "file")
Name_Body :: struct {
	name: string,
}

@(private = "file")
Tag_Body :: struct {
	tag: string,
}

@(private = "file")
Url_Body :: struct {
	url: string,
}

@(private = "file")
Manual_Caption_Body :: struct {
	text: string,
}

@(private = "file")
Ocr_Caption_Body :: struct {
	text:   string,
	engine: string,
}

@(private = "file")
Config_Body :: struct {
	key:   string,
	value: Maybe(string),
}

@(private = "file")
Pair_Body :: struct {
	address: string,
}

@(private = "file")
Settings_Body :: struct {
	tailscale: bool,
}

CAPTION_SOURCE_NAMES := [model.Caption_Source]string {
	.Ocr    = "ocr",
	.Manual = "manual",
}

@(private = "file")
json_body :: proc(r: ^Request, value: any) {
	allocator := virtual.arena_allocator(&r.arena)
	err: json.Marshal_Error
	r.body, err = json.marshal(value, allocator = allocator)
	assert(err == nil)
	r.content_type = "application/json"
}

@(private = "file")
upload_path :: proc(file_name: string) -> string {
	if file_name == "" do return "/images"
	return fmt.aprintf("/images?file_name=%s", encode(file_name))
}

target_of :: proc(args: model.Http_Args) -> Target {
	switch _ in args {
	case model.Get_Images, model.Get_Search, model.Get_File, model.Post_File, model.Post_Bytes, model.Post_Import, model.Patch_Name, model.Post_Tag, model.Delete_Tag, model.Delete_Image, model.Put_Caption, model.Delete_Caption, model.Get_Config, model.Patch_Config:
	case model.Get_Sync_Device, model.Get_Sync_Devices, model.Post_Sync_Pairing, model.Post_Sync_Pair, model.Delete_Sync_Device, model.Post_Sync_Now, model.Put_Sync_Settings:
		return .Control
	}
	return .Library
}

build :: proc(r: ^Request, args: model.Http_Args) {
	allocator := virtual.arena_allocator(&r.arena)
	context.allocator = allocator
	r.target = target_of(args)
	r.patience = r.target == .Control ? .Control : .Library
	switch a in args {
	case model.Get_Images:
		r.method, r.path, r.reply = .GET, "/images", .Images
	case model.Get_Search:
		r.method, r.reply = .GET, .Search
		r.path = fmt.aprintf("/search?q=%s", encode(a.query))
	case model.Get_File:
		r.method, r.reply = .GET, .File
		r.path = strings.clone(a.file_url)
		r.purpose = a.purpose
		r.file_name = strings.clone(a.name)
	case model.Post_File:
		r.method, r.reply = .POST, .Added
		r.path = upload_path(a.file_name)
		r.body_file = strings.clone(a.path)
		r.content_type = "application/octet-stream"
	case model.Post_Bytes:
		r.method, r.reply = .POST, .Added
		r.path = upload_path(a.file_name)
		body, _ := make([]u8, len(a.data))
		copy(body, a.data)
		r.body = body
		r.content_type = "application/octet-stream"
	case model.Post_Import:
		r.method, r.path, r.reply = .POST, "/imports", .Added
		json_body(r, Url_Body{a.url})
	case model.Patch_Name:
		r.method, r.reply = .PATCH, .Image
		r.path = encode_path("images", a.hash, allocator = allocator)
		json_body(r, Name_Body{a.name})
	case model.Post_Tag:
		r.method, r.reply = .POST, .Image
		r.path = encode_path("images", a.hash, "tags", allocator = allocator)
		json_body(r, Tag_Body{a.tag})
	case model.Delete_Tag:
		r.method, r.reply = .DELETE, .Image
		r.path = encode_path("images", a.hash, "tags", a.tag, allocator = allocator)
	case model.Delete_Image:
		r.method, r.reply = .DELETE, .Done
		r.path = encode_path("images", a.hash, allocator = allocator)
	case model.Put_Caption:
		r.method, r.reply = .PUT, .Image
		r.path = encode_path("images", a.hash, "captions", CAPTION_SOURCE_NAMES[a.source], allocator = allocator)
		if a.source == .Ocr {
			json_body(r, Ocr_Caption_Body{a.text, a.engine})
		} else {
			json_body(r, Manual_Caption_Body{a.text})
		}
	case model.Delete_Caption:
		r.method, r.reply = .DELETE, .Image
		r.path = encode_path("images", a.hash, "captions", CAPTION_SOURCE_NAMES[a.source], allocator = allocator)
	case model.Get_Config:
		r.method, r.path, r.reply = .GET, "/config", .Config
	case model.Patch_Config:
		r.method, r.path, r.reply = .PATCH, "/config", .Config
		json_body(r, Config_Body{a.key, a.value})
	case model.Get_Sync_Device:
		r.method, r.path, r.reply = .GET, "/sync/device", .This_Device
	case model.Get_Sync_Devices:
		r.method, r.path, r.reply = .GET, "/sync/devices", .Devices
	case model.Post_Sync_Pairing:
		r.patience = .Held
		r.method, r.path, r.reply = .POST, "/sync/pairing", .Pairing
	case model.Post_Sync_Pair:
		r.patience = .Other_Devices
		r.method, r.path, r.reply = .POST, "/sync/pair", .Paired
		json_body(r, Pair_Body{a.address})
	case model.Delete_Sync_Device:
		r.method, r.reply = .DELETE, .Done
		r.path = encode_path("sync", "devices", a.fingerprint, allocator = allocator)
		r.missing_ok = true
	case model.Post_Sync_Now:
		r.patience = .Other_Devices
		r.method, r.path, r.reply = .POST, "/sync/now", .Devices
	case model.Put_Sync_Settings:
		r.method, r.path, r.reply = .PUT, "/sync/settings", .This_Device
		json_body(r, Settings_Body{a.tailscale})
	}
}
