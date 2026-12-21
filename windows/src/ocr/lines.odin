package ocr

import "core:slice"
import "core:strings"

Box :: struct {
	x:      f32,
	y:      f32,
	width:  f32,
	height: f32,
}

Line :: struct {
	text: string,
	box:  Box,
}

box_union :: proc(a, b: Box) -> Box {
	left := min(a.x, b.x)
	top := min(a.y, b.y)
	right := max(a.x + a.width, b.x + b.width)
	bottom := max(a.y + a.height, b.y + b.height)
	return {left, top, right - left, bottom - top}
}

order_lines :: proc(lines: []Line, allocator := context.allocator) -> []string {
	by_middle := slice.clone(lines, allocator)
	slice.stable_sort_by(by_middle, proc(a, b: Line) -> bool {
		return middle_y(a.box) < middle_y(b.box)
	})
	ordered := make([dynamic]string, 0, len(lines), allocator)
	row_start := 0
	for index in 1 ..= len(by_middle) {
		if index < len(by_middle) && same_row(by_middle[row_start].box, by_middle[index].box) {
			continue
		}
		row := by_middle[row_start:index]
		slice.stable_sort_by(row, proc(a, b: Line) -> bool {
			return a.box.x < b.box.x
		})
		for line in row {
			append(&ordered, line.text)
		}
		row_start = index
	}
	return ordered[:]
}

unique_lines :: proc(frames: [][]string, allocator := context.allocator) -> []string {
	seen := make(map[string]struct{}, allocator = allocator)
	unique := make([dynamic]string, allocator)
	for lines in frames {
		for line in lines {
			if len(strings.trim_space(line)) == 0 {
				continue
			}
			key := strings.to_lower(line, allocator)
			if key in seen {
				continue
			}
			seen[key] = {}
			append(&unique, line)
		}
	}
	return unique[:]
}

@(private = "file")
middle_y :: proc(box: Box) -> f32 {
	return box.y + box.height / 2
}

@(private = "file")
same_row :: proc(first, line: Box) -> bool {
	return abs(middle_y(first) - middle_y(line)) < 0.5 * min(first.height, line.height)
}
