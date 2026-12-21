package media

import "core:math"

Mip_Chain :: struct {
	buffer: []u8,
	levels: []Bitmap,
}

Axis_Tap :: struct {
	first:  int,
	count:  int,
	offset: int,
}

fit_size :: proc(width, height, max_side: int) -> (fitted_width, fitted_height: int) {
	longest := max(width, height)
	if max_side <= 0 || longest <= max_side do return width, height
	scale := f64(max_side) / f64(longest)
	return max(1, int(math.round(f64(width) * scale))), max(1, int(math.round(f64(height) * scale)))
}

axis_taps :: proc(source, target, from, to: int, taps: ^[dynamic]Axis_Tap, weights: ^[dynamic]f32) {
	scale := f64(source) / f64(target)
	for d in from ..< to {
		start := f64(d) * scale
		end := f64(d + 1) * scale
		first := clamp(int(math.floor(start)), 0, source - 1)
		last := clamp(int(math.ceil(end)), first + 1, source)
		tap := Axis_Tap{first, 0, len(weights)}
		for s in first ..< last {
			weight := min(end, f64(s + 1)) - max(start, f64(s))
			if weight <= 0 do continue
			if tap.count == 0 do tap.first = s
			append(weights, f32(weight / scale))
			tap.count += 1
		}
		assert(tap.count > 0)
		append(taps, tap)
	}
}

resample_area :: proc(src, dst: Bitmap, region: Rect) {
	area := rect_intersect(region, {0, 0, dst.width, dst.height})
	if rect_empty(area) || src.width <= 0 || src.height <= 0 do return
	x_taps := make([dynamic]Axis_Tap, 0, area.w)
	defer delete(x_taps)
	y_taps := make([dynamic]Axis_Tap, 0, area.h)
	defer delete(y_taps)
	x_weights := make([dynamic]f32)
	defer delete(x_weights)
	y_weights := make([dynamic]f32)
	defer delete(y_weights)
	axis_taps(src.width, dst.width, area.x, area.x + area.w, &x_taps, &x_weights)
	axis_taps(src.height, dst.height, area.y, area.y + area.h, &y_taps, &y_weights)
	source := src.pixels
	target := dst.pixels
	#no_bounds_check for ty, j in y_taps {
		out := ((area.y + j) * dst.width + area.x) * 4
		for tx, i in x_taps {
			sum: [4]f32
			for row in 0 ..< ty.count {
				wy := y_weights[ty.offset + row]
				at := ((ty.first + row) * src.width + tx.first) * 4
				line: [4]f32
				for column in 0 ..< tx.count {
					p := source[at + column * 4:][:4]
					line += x_weights[tx.offset + column] * [4]f32{f32(p[0]), f32(p[1]), f32(p[2]), f32(p[3])}
				}
				sum += wy * line
			}
			o := target[out + i * 4:][:4]
			for channel in 0 ..< 4 do o[channel] = u8(clamp(sum[channel] + 0.5, 0, 255))
		}
	}
}

scaled_region :: proc(dirty: Rect, src_width, src_height, dst_width, dst_height: int) -> Rect {
	if rect_empty(dirty) do return {}
	x0 := int(math.floor(f64(dirty.x) * f64(dst_width) / f64(src_width)))
	y0 := int(math.floor(f64(dirty.y) * f64(dst_height) / f64(src_height)))
	x1 := int(math.ceil(f64(dirty.x + dirty.w) * f64(dst_width) / f64(src_width)))
	y1 := int(math.ceil(f64(dirty.y + dirty.h) * f64(dst_height) / f64(src_height)))
	return rect_intersect({x0, y0, x1 - x0, y1 - y0}, {0, 0, dst_width, dst_height})
}

downscale_to_fit :: proc(src: Bitmap, max_side: int, allocator := context.allocator) -> (bitmap: Bitmap, ok: bool) {
	bitmap = bitmap_make(fit_size(src.width, src.height, max_side), allocator) or_return
	if bitmap.width == src.width && bitmap.height == src.height {
		copy(bitmap.pixels, src.pixels)
	} else {
		resample_area(src, bitmap, {0, 0, bitmap.width, bitmap.height})
	}
	return bitmap, true
}

mip_count :: proc(width, height: int) -> int {
	longest := max(width, height, 1)
	count := 1
	for longest > 1 {
		longest >>= 1
		count += 1
	}
	return count
}

mip_chain :: proc(base: Bitmap, allocator := context.allocator) -> (chain: Mip_Chain, ok: bool) {
	count := mip_count(base.width, base.height)
	total := 0
	for level in 0 ..< count {
		total += max(1, base.width >> uint(level)) * max(1, base.height >> uint(level)) * 4
	}
	buffer, err := make([]u8, total, allocator)
	if err != nil do return
	levels := make([]Bitmap, count, allocator)
	at := 0
	for level in 0 ..< count {
		width, height := max(1, base.width >> uint(level)), max(1, base.height >> uint(level))
		levels[level] = {width, height, buffer[at:][:width * height * 4]}
		at += width * height * 4
		if level == 0 {
			copy(levels[0].pixels, base.pixels)
		} else {
			resample_area(levels[level - 1], levels[level], {0, 0, width, height})
		}
	}
	return {buffer, levels}, true
}

mip_chain_destroy :: proc(chain: ^Mip_Chain, allocator := context.allocator) {
	delete(chain.buffer, allocator)
	delete(chain.levels, allocator)
	chain^ = {}
}

swap_red_blue :: proc(pixels: []u8) {
	#no_bounds_check for i := 0; i + 3 < len(pixels); i += 4 {
		pixels[i], pixels[i + 2] = pixels[i + 2], pixels[i]
	}
}
