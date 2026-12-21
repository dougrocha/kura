package media

import "core:slice"

Gif_Disposal :: enum u8 {
	Keep,
	Background,
	Previous,
}

Gif_Canvas :: struct {
	using bitmap: Bitmap,
	saved:        []u8,
	pending:      Gif_Disposal,
	pending_rect: Rect,
}

gif_disposal :: proc(code: u64) -> Gif_Disposal {
	switch code {
	case 2:
		return .Background
	case 3, 4:
		return .Previous
	}
	return .Keep
}

gif_compose :: proc(c: ^Gif_Canvas, rect: Rect, disposal: Gif_Disposal, indices: []u8, palette: ^[256][4]u8, allocator := context.allocator) -> (dirty: Rect, ok: bool) {
	left := c.pending_rect
	switch c.pending {
	case .Keep:
	case .Background:
		fill_rect(c, left)
		dirty = left
	case .Previous:
		copy_rect(c.pixels, c.width, left, c.saved, left.w, {0, 0, left.w, left.h})
		dirty = left
	}

	clip := rect_intersect(rect, {0, 0, c.width, c.height})
	c.pending = disposal
	c.pending_rect = clip
	if disposal == .Previous {
		grow(&c.saved, clip.w * clip.h * 4, allocator) or_return
		copy_rect(c.saved, clip.w, {0, 0, clip.w, clip.h}, c.pixels, c.width, clip)
	}

	#no_bounds_check for y in clip.y ..< clip.y + clip.h {
		from := (y - rect.y) * rect.w + (clip.x - rect.x)
		to := (y * c.width + clip.x) * 4
		for x in 0 ..< clip.w {
			color := palette[indices[from + x]]
			if color[3] != 0 do (^[4]u8)(&c.pixels[to + x * 4])^ = color
		}
	}
	return rect_union(dirty, clip), true
}

fill_rect :: proc(c: ^Gif_Canvas, r: Rect) {
	for y in r.y ..< r.y + r.h {
		slice.zero(c.pixels[(y * c.width + r.x) * 4:][:r.w * 4])
	}
}

copy_rect :: proc(dst: []u8, dst_width: int, dst_rect: Rect, src: []u8, src_width: int, src_rect: Rect) {
	for row in 0 ..< src_rect.h {
		from := ((src_rect.y + row) * src_width + src_rect.x) * 4
		to := ((dst_rect.y + row) * dst_width + dst_rect.x) * 4
		copy(dst[to:][:src_rect.w * 4], src[from:][:src_rect.w * 4])
	}
}
