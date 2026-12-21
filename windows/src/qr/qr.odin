package qr

import "core:mem"
import "core:mem/virtual"

Ecc :: enum u8 {
	Low,
	Medium,
	Quartile,
	High,
}

Mask :: enum u8 {
	Checks,
	Rows,
	Columns,
	Diagonals,
	Bricks,
	Stars,
	Rings,
	Weave,
}

Code :: struct {
	size:    int,
	version: int,
	ecc:     Ecc,
	mask:    Mask,
	modules: []bool,
}

encode :: proc(text: string, allocator := context.allocator) -> (Code, bool) {
	return encode_bytes(transmute([]u8)text, .Medium, nil, allocator)
}

encode_bytes :: proc(data: []u8, ecc: Ecc, mask: Maybe(Mask) = nil, allocator := context.allocator) -> (code: Code, ok: bool) {
	version := smallest_version(len(data), ecc) or_return

	scratch: virtual.Arena
	defer virtual.arena_destroy(&scratch)
	context.allocator = virtual.arena_allocator(&scratch)
	codewords := data_codewords(data, version, ecc)
	interleaved := add_ecc_and_interleave(codewords, version, ecc)

	size := version * 4 + 17
	grid := Grid {
		size     = size,
		modules  = make([]bool, size * size, allocator),
		function = make([]bool, size * size),
	}
	draw_function_patterns(&grid, version, ecc)
	draw_codewords(&grid, interleaved)

	chosen, forced := mask.?
	if !forced {
		lowest := max(int)
		for candidate in Mask {
			apply_mask(&grid, candidate)
			draw_format_bits(&grid, ecc, candidate)
			score := penalty(&grid)
			if score < lowest {
				lowest = score
				chosen = candidate
			}
			apply_mask(&grid, candidate)
		}
	}
	apply_mask(&grid, chosen)
	draw_format_bits(&grid, ecc, chosen)

	return Code{size = size, version = version, ecc = ecc, mask = chosen, modules = grid.modules}, true
}

destroy :: proc(code: Code, allocator := context.allocator) {
	delete(code.modules, allocator)
}

dark :: proc(code: Code, x, y: int) -> bool {
	if x < 0 || y < 0 || x >= code.size || y >= code.size do return false
	return code.modules[y * code.size + x]
}

data_capacity :: proc(version: int, ecc: Ecc) -> int {
	return raw_data_modules(version) / 8 - int(ECC_CODEWORDS_PER_BLOCK[ecc][version]) * int(NUM_ERROR_CORRECTION_BLOCKS[ecc][version])
}

raw_data_modules :: proc(version: int) -> int {
	result := (16 * version + 128) * version + 64
	if version >= 2 {
		aligns := version / 7 + 2
		result -= (25 * aligns - 10) * aligns - 55
		if version >= 7 do result -= 36
	}
	return result
}

alignment_positions :: proc(version: int, out: ^[7]int) -> int {
	if version == 1 do return 0
	count := version / 7 + 2
	step := (version * 8 + count * 3 + 5) / (count * 4 - 4) * 2
	out[0] = 6
	position := version * 4 + 17 - 7
	for i := count - 1; i >= 1; i -= 1 {
		out[i] = position
		position -= step
	}
	return count
}

@(private)
Grid :: struct {
	size:     int,
	modules:  []bool,
	function: []bool,
}

@(private)
Bits :: struct {
	bytes: []u8,
	len:   int,
}

@(private)
char_count_bits :: proc(version: int) -> int {
	return 8 if version <= 9 else 16
}

@(private)
smallest_version :: proc(length: int, ecc: Ecc) -> (version: int, ok: bool) {
	for version in MIN_VERSION ..= MAX_VERSION {
		count_bits := char_count_bits(version)
		if length >= 1 << uint(count_bits) do continue
		if 4 + count_bits + length * 8 <= data_capacity(version, ecc) * 8 do return version, true
	}
	return
}

@(private)
append_bits :: proc(bits: ^Bits, value: u32, count: int) {
	for i := count - 1; i >= 0; i -= 1 {
		if (value >> uint(i)) & 1 != 0 do bits.bytes[bits.len >> 3] |= 0x80 >> u8(bits.len & 7)
		bits.len += 1
	}
}

@(private)
data_codewords :: proc(data: []u8, version: int, ecc: Ecc) -> []u8 {
	capacity := data_capacity(version, ecc)
	bits := Bits {
		bytes = make([]u8, capacity),
	}
	append_bits(&bits, 0x4, 4)
	append_bits(&bits, u32(len(data)), char_count_bits(version))
	for b in data do append_bits(&bits, u32(b), 8)
	append_bits(&bits, 0, min(4, capacity * 8 - bits.len))
	append_bits(&bits, 0, (8 - bits.len % 8) % 8)
	for pad := u32(0xEC); bits.len < capacity * 8; pad ~= 0xEC ~ 0x11 {
		append_bits(&bits, pad, 8)
	}
	return bits.bytes
}

@(private)
add_ecc_and_interleave :: proc(data: []u8, version: int, ecc: Ecc) -> []u8 {
	block_count := int(NUM_ERROR_CORRECTION_BLOCKS[ecc][version])
	ecc_len := int(ECC_CODEWORDS_PER_BLOCK[ecc][version])
	raw_codewords := raw_data_modules(version) / 8
	short_blocks := block_count - raw_codewords % block_count
	short_data_len := raw_codewords / block_count - ecc_len

	divisor := reed_solomon_divisor(ecc_len)
	blocks := make([][]u8, block_count)
	remainders := make([][]u8, block_count)
	offset := 0
	for i in 0 ..< block_count {
		length := short_data_len + (0 if i < short_blocks else 1)
		blocks[i] = data[offset:offset + length]
		remainders[i] = reed_solomon_remainder(blocks[i], divisor)
		offset += length
	}

	result := make([]u8, raw_codewords)
	at := 0
	for i in 0 ..= short_data_len {
		for block in blocks {
			if i < len(block) {
				result[at] = block[i]
				at += 1
			}
		}
	}
	for i in 0 ..< ecc_len {
		for remainder in remainders {
			result[at] = remainder[i]
			at += 1
		}
	}
	return result
}

@(private)
gf_multiply :: proc(x, y: u8) -> u8 {
	z: u32
	for i := 7; i >= 0; i -= 1 {
		z = (z << 1) ~ ((z >> 7) * 0x11D)
		z ~= u32((y >> uint(i)) & 1) * u32(x)
	}
	return u8(z)
}

@(private)
reed_solomon_divisor :: proc(degree: int) -> []u8 {
	result := make([]u8, degree)
	result[degree - 1] = 1
	root := u8(1)
	for _ in 0 ..< degree {
		for j in 0 ..< degree {
			result[j] = gf_multiply(result[j], root)
			if j + 1 < degree do result[j] ~= result[j + 1]
		}
		root = gf_multiply(root, 0x02)
	}
	return result
}

@(private)
reed_solomon_remainder :: proc(data: []u8, divisor: []u8) -> []u8 {
	degree := len(divisor)
	result := make([]u8, degree)
	for b in data {
		factor := b ~ result[0]
		mem.copy(&result[0], &result[1], degree - 1)
		result[degree - 1] = 0
		for i in 0 ..< degree {
			result[i] ~= gf_multiply(divisor[i], factor)
		}
	}
	return result
}

@(private)
set_function :: proc(grid: ^Grid, x, y: int, is_dark: bool) {
	grid.modules[y * grid.size + x] = is_dark
	grid.function[y * grid.size + x] = true
}

@(private)
draw_function_patterns :: proc(grid: ^Grid, version: int, ecc: Ecc) {
	size := grid.size
	for i in 0 ..< size {
		set_function(grid, 6, i, i % 2 == 0)
		set_function(grid, i, 6, i % 2 == 0)
	}

	draw_finder(grid, 3, 3)
	draw_finder(grid, size - 4, 3)
	draw_finder(grid, 3, size - 4)

	positions: [7]int
	count := alignment_positions(version, &positions)
	for i in 0 ..< count {
		for j in 0 ..< count {
			corner := (i == 0 && j == 0) || (i == 0 && j == count - 1) || (i == count - 1 && j == 0)
			if !corner do draw_alignment(grid, positions[i], positions[j])
		}
	}

	draw_format_bits(grid, ecc, .Checks)
	draw_version(grid, version)
}

@(private)
draw_finder :: proc(grid: ^Grid, x, y: int) {
	for dy in -4 ..= 4 {
		for dx in -4 ..= 4 {
			distance := max(abs(dx), abs(dy))
			xx, yy := x + dx, y + dy
			if xx >= 0 && xx < grid.size && yy >= 0 && yy < grid.size {
				set_function(grid, xx, yy, distance != 2 && distance != 4)
			}
		}
	}
}

@(private)
draw_alignment :: proc(grid: ^Grid, x, y: int) {
	for dy in -2 ..= 2 {
		for dx in -2 ..= 2 {
			set_function(grid, x + dx, y + dy, max(abs(dx), abs(dy)) != 1)
		}
	}
}

@(private)
bit :: proc(value: u32, index: int) -> bool {
	return (value >> uint(index)) & 1 != 0
}

@(private)
draw_format_bits :: proc(grid: ^Grid, ecc: Ecc, mask: Mask) {
	data := FORMAT_ECC_BITS[ecc] << 3 | u32(mask)
	remainder := data
	for _ in 0 ..< 10 {
		remainder = (remainder << 1) ~ ((remainder >> 9) * 0x537)
	}
	bits := (data << 10 | remainder) ~ 0x5412

	size := grid.size
	for i in 0 ..= 5 do set_function(grid, 8, i, bit(bits, i))
	set_function(grid, 8, 7, bit(bits, 6))
	set_function(grid, 8, 8, bit(bits, 7))
	set_function(grid, 7, 8, bit(bits, 8))
	for i in 9 ..< 15 do set_function(grid, 14 - i, 8, bit(bits, i))

	for i in 0 ..< 8 do set_function(grid, size - 1 - i, 8, bit(bits, i))
	for i in 8 ..< 15 do set_function(grid, 8, size - 15 + i, bit(bits, i))
	set_function(grid, 8, size - 8, true)
}

@(private)
draw_version :: proc(grid: ^Grid, version: int) {
	if version < 7 do return
	remainder := u32(version)
	for _ in 0 ..< 12 {
		remainder = (remainder << 1) ~ ((remainder >> 11) * 0x1F25)
	}
	bits := u32(version) << 12 | remainder
	for i in 0 ..< 18 {
		a := grid.size - 11 + i % 3
		b := i / 3
		set_function(grid, a, b, bit(bits, i))
		set_function(grid, b, a, bit(bits, i))
	}
}

@(private)
draw_codewords :: proc(grid: ^Grid, data: []u8) {
	size := grid.size
	i := 0
	for right := size - 1; right >= 1; right -= 2 {
		if right == 6 do right = 5
		upward := (right + 1) & 2 == 0
		for vertical in 0 ..< size {
			for j in 0 ..< 2 {
				x := right - j
				y := size - 1 - vertical if upward else vertical
				index := y * size + x
				if !grid.function[index] && i < len(data) * 8 {
					grid.modules[index] = (data[i >> 3] >> uint(7 - (i & 7))) & 1 != 0
					i += 1
				}
			}
		}
	}
}

@(private)
apply_mask :: proc(grid: ^Grid, mask: Mask) {
	size := grid.size
	for y in 0 ..< size {
		for x in 0 ..< size {
			index := y * size + x
			if grid.function[index] do continue
			invert: bool
			switch mask {
			case .Checks:
				invert = (x + y) % 2 == 0
			case .Rows:
				invert = y % 2 == 0
			case .Columns:
				invert = x % 3 == 0
			case .Diagonals:
				invert = (x + y) % 3 == 0
			case .Bricks:
				invert = (x / 3 + y / 2) % 2 == 0
			case .Stars:
				invert = x * y % 2 + x * y % 3 == 0
			case .Rings:
				invert = (x * y % 2 + x * y % 3) % 2 == 0
			case .Weave:
				invert = ((x + y) % 2 + x * y % 3) % 2 == 0
			}
			if invert do grid.modules[index] = !grid.modules[index]
		}
	}
}

@(private)
Run_History :: [7]int

@(private)
penalty :: proc(grid: ^Grid) -> int {
	size := grid.size
	result := 0

	for line_is_row in ([2]bool{true, false}) {
		for a in 0 ..< size {
			run_dark := false
			run_length := 0
			history: Run_History
			for b in 0 ..< size {
				index := a * size + b if line_is_row else b * size + a
				module := grid.modules[index]
				if module == run_dark {
					run_length += 1
					if run_length == 5 {
						result += PENALTY_N1
					} else if run_length > 5 {
						result += 1
					}
				} else {
					add_history(&history, run_length, size)
					if !run_dark do result += count_finder_patterns(history) * PENALTY_N3
					run_dark = module
					run_length = 1
				}
			}
			result += terminate_and_count(&history, run_dark, run_length, size) * PENALTY_N3
		}
	}

	for y in 0 ..< size - 1 {
		for x in 0 ..< size - 1 {
			color := grid.modules[y * size + x]
			if color == grid.modules[y * size + x + 1] && color == grid.modules[(y + 1) * size + x] && color == grid.modules[(y + 1) * size + x + 1] {
				result += PENALTY_N2
			}
		}
	}

	dark_count := 0
	for module in grid.modules {
		if module do dark_count += 1
	}
	total := size * size
	k := (abs(dark_count * 20 - total * 10) + total - 1) / total - 1
	result += k * PENALTY_N4
	return result
}

@(private)
add_history :: proc(history: ^Run_History, run_length, size: int) {
	length := run_length
	if history[0] == 0 do length += size
	for i := len(history) - 1; i > 0; i -= 1 {
		history[i] = history[i - 1]
	}
	history[0] = length
}

@(private)
count_finder_patterns :: proc(history: Run_History) -> int {
	n := history[1]
	core := n > 0 && history[2] == n && history[3] == n * 3 && history[4] == n && history[5] == n
	result := 0
	if core && history[0] >= n * 4 && history[6] >= n do result += 1
	if core && history[6] >= n * 4 && history[0] >= n do result += 1
	return result
}

@(private)
terminate_and_count :: proc(history: ^Run_History, run_dark: bool, run_length, size: int) -> int {
	length := run_length
	if run_dark {
		add_history(history, length, size)
		length = 0
	}
	length += size
	add_history(history, length, size)
	return count_finder_patterns(history^)
}
