package model

import "core:encoding/json"

JSON_DEPTH_MAX :: 64

json_read :: proc(data: []u8, value: ^$T, allocator := context.allocator) -> bool {
	if !json_shallow(data) do return false
	return json.unmarshal(data, value, .JSON, allocator) == nil
}

json_shallow :: proc(data: []u8) -> bool {
	depth := 0
	quoted, escaped := false, false
	for c in data {
		if quoted {
			switch {
			case escaped:
				escaped = false
			case c == '\\':
				escaped = true
			case c == '"':
				quoted = false
			}
			continue
		}
		switch c {
		case '"':
			quoted = true
		case '[', '{':
			depth += 1
			if depth > JSON_DEPTH_MAX do return false
		case ']', '}':
			depth -= 1
		}
	}
	return true
}
