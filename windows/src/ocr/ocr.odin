package ocr

import "core:mem/virtual"
import "core:strings"

MAX_PIXELS :: 2560

Outcome :: enum u8 {
	Text,
	No_Text,
	No_Language,
	Failed,
}

Bgra_Image :: struct {
	width:  int,
	height: int,
	pixels: []u8,
}

language :: proc(allocator := context.allocator) -> (tag: string, ok: bool) {
	session: Session
	defer session_close(&session)
	if session_open(&session) != .Ready {
		return "", false
	}
	return session_language(&session, allocator)
}

read :: proc(frames: []Bgra_Image, allocator := context.allocator, stop: ^bool = nil) -> (text: string, outcome: Outcome) {
	session: Session
	defer session_close(&session)
	switch session_open(&session) {
	case .Ready:
	case .No_Language:
		return "", .No_Language
	case .Failed:
		return "", .Failed
	}

	scratch: virtual.Arena
	defer virtual.arena_destroy(&scratch)
	scratch_allocator := virtual.arena_allocator(&scratch)

	limit := min(MAX_PIXELS, session.max_dimension)
	per_frame := make([][]string, len(frames), scratch_allocator)
	for frame, index in frames {
		fitted, fitted_ok := fit(frame, limit, scratch_allocator)
		if !fitted_ok {
			return "", .Failed
		}
		lines, recognized := session_recognize(&session, fitted, stop, scratch_allocator)
		if !recognized {
			return "", .Failed
		}
		per_frame[index] = order_lines(lines, scratch_allocator)
	}

	unique := unique_lines(per_frame, scratch_allocator)
	if len(unique) == 0 {
		return "", .No_Text
	}
	return strings.join(unique, "\n", allocator), .Text
}
