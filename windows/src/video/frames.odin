package video

import "core:math"

HNS :: 10_000_000
MAX_DURATION :: i64(MAX_SECONDS * HNS)
CONTAINER_ROUNDING :: HNS / 1000

frame_count :: proc(duration: i64) -> int {
	capped := min(duration + CONTAINER_ROUNDING, MAX_DURATION)
	return max(1, int(capped * i64(FPS) / HNS))
}

target_time :: proc(index: int) -> i64 {
	return i64(index) * HNS / i64(FPS)
}

frame_delay :: proc(index: int) -> u16 {
	return index % 3 == 2 ? 9 : 8
}

fit_size :: proc(width, height: f64, max_side: int) -> (fitted_width, fitted_height: int) {
	longest := max(width, height)
	scale := longest > f64(max_side) ? f64(max_side) / longest : 1
	fitted_width = max(1, int(math.round(width * scale)))
	fitted_height = max(1, int(math.round(height * scale)))
	return
}

Picker :: struct {
	count:    int,
	next:     int,
	previous: Maybe(i64),
}

picker_done :: proc(picker: ^Picker) -> bool {
	return picker.next >= picker.count
}

picker_feed :: proc(picker: ^Picker, time: i64) -> (from_previous, from_current: int) {
	previous, has_previous := picker.previous.?
	for picker.next < picker.count {
		target := target_time(picker.next)
		if target > time {
			break
		}
		if from_current == 0 && has_previous && target - previous <= time - target {
			from_previous += 1
		} else {
			from_current += 1
		}
		picker.next += 1
	}
	picker.previous = time
	return
}

picker_rest :: proc(picker: ^Picker) -> int {
	if picker.previous == nil {
		return 0
	}
	rest := picker.count - picker.next
	picker.next = picker.count
	return rest
}
