package server

import "core:encoding/json"
import "core:strings"
import "../model"

READY_PREFIX :: "kura-server ready "

CANT_SYNC :: "This Kura server can't sync."

parse_ready :: proc(line: string, allocator := context.allocator) -> (ready: model.Server_Ready, ok: bool) {
	text := strings.trim_right(line, "\r\n")
	if !strings.has_prefix(text, READY_PREFIX) do return
	text = text[len(READY_PREFIX):]
	if !model.json_shallow(transmute([]u8)text) do return
	value, err := json.parse_string(text, .JSON, allocator = context.temp_allocator)
	if err != nil do return
	object := value.(json.Object) or_return
	url := object["url"].(json.String) or_return
	if !strings.has_prefix(url, "http://") && !strings.has_prefix(url, "https://") do return

	ready.url = strings.clone(url, allocator)
	ready.owned = true
	ready.sync = model.Sync_Off{why = strings.clone(CANT_SYNC, allocator)}
	sync, has_sync := object["sync"].(json.Object)
	if !has_sync do return ready, true
	if control, is_control := sync["control"].(json.String); is_control {
		ready.sync = model.Sync_Control{address = strings.clone(control, allocator)}
	} else if why, is_off := sync["off"].(json.String); is_off {
		ready.sync = model.Sync_Off{why = strings.clone(why, allocator)}
	} else {
		return {}, false
	}
	return ready, true
}
