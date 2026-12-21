package ocr

import "core:math"
import "core:slice"

fit_size :: proc(width, height, limit: int) -> (fitted_width, fitted_height: int) {
	longest := max(width, height)
	if longest <= limit {
		return width, height
	}
	scale := f64(limit) / f64(longest)
	fitted_width = max(1, int(math.round(f64(width) * scale)))
	fitted_height = max(1, int(math.round(f64(height) * scale)))
	return
}

fit :: proc(image: Bgra_Image, limit: int, allocator := context.allocator) -> (fitted: Bgra_Image, ok: bool) {
	if image.width <= 0 || image.height <= 0 || len(image.pixels) != image.width * image.height * 4 {
		return {}, false
	}
	width, height := fit_size(image.width, image.height, limit)
	if width == image.width && height == image.height {
		return image, true
	}
	return downscale(image, width, height, allocator), true
}

@(private = "file")
Coverage :: struct {
	first:   int,
	weights: []f32,
}

@(private = "file")
coverage :: proc(source_size, target_size: int, allocator := context.allocator) -> []Coverage {
	ratio := f64(source_size) / f64(target_size)
	spans := make([]Coverage, target_size, allocator)
	for &span, target in spans {
		start := f64(target) * ratio
		end := f64(target + 1) * ratio
		first := int(start)
		last := min(int(math.ceil(end)), source_size)
		span.first = first
		span.weights = make([]f32, last - first, allocator)
		for &weight, offset in span.weights {
			source := f64(first + offset)
			weight = f32((min(end, source + 1) - max(start, source)) / ratio)
		}
	}
	return spans
}

@(private = "file")
downscale :: proc(image: Bgra_Image, width, height: int, allocator := context.allocator) -> Bgra_Image {
	columns := coverage(image.width, width, allocator)
	rows := coverage(image.height, height, allocator)
	sums := make([]f32, width * 4, allocator)
	pixels := make([]u8, width * height * 4, allocator)
	source_stride := image.width * 4
	for row, y in rows {
		slice.zero(sums)
		for row_weight, row_offset in row.weights {
			source := image.pixels[(row.first + row_offset) * source_stride:][:source_stride]
			for column, x in columns {
				pixel: [4]f32
				for column_weight, column_offset in column.weights {
					at := (column.first + column_offset) * 4
					pixel += column_weight * [4]f32{f32(source[at]), f32(source[at + 1]), f32(source[at + 2]), f32(source[at + 3])}
				}
				sum := (^[4]f32)(&sums[x * 4])
				sum^ += row_weight * pixel
			}
		}
		target := pixels[y * width * 4:][:width * 4]
		for value, index in sums {
			target[index] = u8(clamp(value + 0.5, 0, 255))
		}
	}
	return {width = width, height = height, pixels = pixels}
}
