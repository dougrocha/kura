package media

import "core:math"

SHEET_MAX :: 2048
GUTTER :: 1
MIN_FRAME_SIDE :: 16
FRAME_BUDGET :: 48 << 20
ANIMATIONS_BUDGET :: 96 << 20

Cell :: struct {
	sheet: int,
	x, y:  int,
}

Sheet_Plan :: struct {
	cell_width, cell_height: int,
	columns, rows:           int,
	per_sheet:               int,
	sheet_count:             int,
	count:                   int,
}

Animation :: struct {
	frame_width, frame_height:   int,
	canvas_width, canvas_height: int,
	delays:                      []f64,
	duration:                    f64,
	cells:                       []Cell,
	sheets:                      []Bitmap,
	bytes:                       int,
}

Animation_Error :: enum u8 {
	None,
	Undecodable,
	Not_Animated,
	Over_Budget,
}

animation_side :: proc(count, max_side, budget: int) -> int {
	side := min(max_side, int(math.sqrt(f64(budget) / f64(4 * count))))
	return max(side, MIN_FRAME_SIDE)
}

sheet_plan :: proc(frame_width, frame_height, count: int) -> (plan: Sheet_Plan, ok: bool) {
	plan.cell_width = frame_width + 2 * GUTTER
	plan.cell_height = frame_height + 2 * GUTTER
	if plan.cell_width > SHEET_MAX || plan.cell_height > SHEET_MAX do return
	max_columns := SHEET_MAX / plan.cell_width
	max_rows := SHEET_MAX / plan.cell_height
	plan.count = count
	if count <= max_columns * max_rows {
		columns := clamp(int(math.ceil(math.sqrt(f64(count * plan.cell_height) / f64(plan.cell_width)))), 1, max_columns)
		rows := (count + columns - 1) / columns
		for rows > max_rows {
			columns += 1
			rows = (count + columns - 1) / columns
		}
		plan.columns, plan.rows = columns, rows
		plan.sheet_count = 1
	} else {
		plan.columns, plan.rows = max_columns, max_rows
		plan.sheet_count = (count + max_columns * max_rows - 1) / (max_columns * max_rows)
	}
	plan.per_sheet = plan.columns * plan.rows
	return plan, true
}

sheet_size :: proc(plan: Sheet_Plan, sheet: int) -> (width, height: int) {
	frames := min(plan.per_sheet, plan.count - sheet * plan.per_sheet)
	assert(frames > 0)
	columns := min(plan.columns, frames)
	rows := (frames + plan.columns - 1) / plan.columns
	assert(columns * plan.cell_width <= SHEET_MAX && rows * plan.cell_height <= SHEET_MAX)
	return columns * plan.cell_width, rows * plan.cell_height
}

sheet_bytes :: proc(plan: Sheet_Plan) -> (total: int) {
	for sheet in 0 ..< plan.sheet_count {
		width, height := sheet_size(plan, sheet)
		total += width * height * 4
	}
	return
}

cell_of :: proc(plan: Sheet_Plan, index: int) -> Cell {
	local := index % plan.per_sheet
	return {
		sheet = index / plan.per_sheet,
		x = (local % plan.columns) * plan.cell_width + GUTTER,
		y = (local / plan.columns) * plan.cell_height + GUTTER,
	}
}

fit_animation :: proc(width, height, count, max_side, budget: int) -> (frame_width, frame_height: int, plan: Sheet_Plan, ok: bool) {
	side := min(animation_side(count, max_side, budget), SHEET_MAX - 2 * GUTTER)
	for {
		frame_width, frame_height = fit_size(width, height, side)
		plan, ok = sheet_plan(frame_width, frame_height, count)
		if ok && sheet_bytes(plan) <= budget do return
		if side <= MIN_FRAME_SIDE do return frame_width, frame_height, plan, false
		side = max(MIN_FRAME_SIDE, side - max(1, side / 16))
	}
}

blit_cell :: proc(sheet: Bitmap, cell: Cell, frame: Bitmap) {
	row_bytes := frame.width * 4
	for y in -GUTTER ..< frame.height + GUTTER {
		source_y := clamp(y, 0, frame.height - 1)
		from := frame.pixels[source_y * row_bytes:][:row_bytes]
		to := ((cell.y + y) * sheet.width + cell.x) * 4
		copy(sheet.pixels[to:][:row_bytes], from)
		for g in 1 ..= GUTTER {
			copy(sheet.pixels[to - g * 4:][:4], from[:4])
			copy(sheet.pixels[to + row_bytes + (g - 1) * 4:][:4], from[row_bytes - 4:])
		}
	}
}

decode_animation :: proc(data: []u8, max_side: int, budget := FRAME_BUDGET, allocator := context.allocator, cover := false, stop: ^bool = nil) -> (animation: Animation, err: Animation_Error) {
	if !is_moving(data) {
		_, is_still := read_facts(data)
		return {}, is_still ? .Not_Animated : .Undecodable
	}
	frames: Frames
	if !frames_open(&frames, data) do return {}, .Undecodable
	defer frames_close(&frames)
	count := len(frames.delays)
	if count < 2 do return {}, .Not_Animated

	side := cover ? cover_side(frames.width, frames.height, max_side) : max_side
	frame_width, frame_height, plan, fits := fit_animation(frames.width, frames.height, count, side, budget)
	if !fits || frames.work > MOVING_WORK_MAX do return {}, .Over_Budget

	animation = {
		frame_width   = frame_width,
		frame_height  = frame_height,
		canvas_width  = frames.width,
		canvas_height = frames.height,
		delays        = make([]f64, count, allocator),
		cells         = make([]Cell, count, allocator),
		sheets        = make([]Bitmap, plan.sheet_count, allocator),
	}
	for &sheet, index in animation.sheets {
		made: bool
		if sheet, made = bitmap_make(sheet_size(plan, index), allocator); !made {
			animation_destroy(&animation, allocator)
			return {}, .Over_Budget
		}
		animation.bytes += len(sheet.pixels)
	}

	identity := frame_width == frames.width && frame_height == frames.height
	scaled := frames.canvas
	if !identity do scaled = {frame_width, frame_height, make([]u8, frame_width * frame_height * 4)}
	defer if !identity do delete(scaled.pixels)

	decoded := 0
	for !raised(stop) && frames_next(&frames) {
		if !identity {
			resample_area(frames.canvas, scaled, scaled_region(frames.dirty, frames.width, frames.height, frame_width, frame_height))
		}
		cell := cell_of(plan, decoded)
		blit_cell(animation.sheets[cell.sheet], cell, scaled)
		animation.cells[decoded] = cell
		animation.delays[decoded] = frames.delays[decoded]
		decoded += 1
	}
	if decoded < 2 {
		animation_destroy(&animation, allocator)
		return {}, decoded == 0 ? .Undecodable : .Not_Animated
	}
	animation.cells = animation.cells[:decoded]
	animation.delays = animation.delays[:decoded]
	animation.duration = total_duration(animation.delays)
	return animation, .None
}

animation_destroy :: proc(animation: ^Animation, allocator := context.allocator) {
	for sheet in animation.sheets do delete(sheet.pixels, allocator)
	delete(animation.sheets, allocator)
	delete(animation.cells, allocator)
	delete(animation.delays, allocator)
	animation^ = {}
}

animation_frame_at :: proc(animation: Animation, seconds: f64) -> (index: int, next_change: f64) {
	assert(animation.duration > 0)
	elapsed := max(seconds, 0)
	cycle := math.floor(elapsed / animation.duration)
	into := elapsed - cycle * animation.duration
	start := cycle * animation.duration
	for delay, i in animation.delays {
		if into < delay do return i, start + delay
		into -= delay
		start += delay
	}
	return len(animation.delays) - 1, (cycle + 1) * animation.duration
}

frame_uv :: proc(animation: Animation, index: int) -> (sheet: int, uv: [4]f32) {
	cell := animation.cells[index]
	page := animation.sheets[cell.sheet]
	width, height := f32(page.width), f32(page.height)
	return cell.sheet, {
		f32(cell.x) / width,
		f32(cell.y) / height,
		f32(cell.x + animation.frame_width) / width,
		f32(cell.y + animation.frame_height) / height,
	}
}
