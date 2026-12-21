package qr_tests

import "core:encoding/json"
import "core:strings"
import "core:testing"

import qr ".."

PAIR_LINK_JSON :: #load("../../../../fixtures/pair-link.json", string)

REFERENCE :: #load("reference/pair-link.txt", string)

MASK_REFERENCES := [8]string {
	#load("reference/pair-link-mask0.txt", string),
	#load("reference/pair-link-mask1.txt", string),
	#load("reference/pair-link-mask2.txt", string),
	#load("reference/pair-link-mask3.txt", string),
	#load("reference/pair-link-mask4.txt", string),
	#load("reference/pair-link-mask5.txt", string),
	#load("reference/pair-link-mask6.txt", string),
	#load("reference/pair-link-mask7.txt", string),
}

pair_link :: proc() -> string {
	Pair_Link :: struct {
		link: string,
	}
	parsed: Pair_Link
	if json.unmarshal_string(PAIR_LINK_JSON, &parsed, allocator = context.temp_allocator) != nil do return ""
	return parsed.link
}

rows :: proc(code: qr.Code) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for y in 0 ..< code.size {
		for x in 0 ..< code.size {
			strings.write_byte(&builder, '1' if qr.dark(code, x, y) else '0')
		}
		strings.write_byte(&builder, '\n')
	}
	return strings.to_string(builder)
}

normalized :: proc(reference: string) -> string {
	unix, _ := strings.remove_all(reference, "\r", context.temp_allocator)
	return unix
}

first_difference :: proc(got, want: string) -> (row, column: int) {
	got_lines := strings.split_lines(got, context.temp_allocator)
	want_lines := strings.split_lines(want, context.temp_allocator)
	for line, y in want_lines {
		if y >= len(got_lines) do return y, 0
		for x in 0 ..< len(line) {
			if x >= len(got_lines[y]) || got_lines[y][x] != line[x] do return y, x
		}
	}
	return -1, -1
}

@(test)
fixture_link_matches_the_independent_reference :: proc(t: ^testing.T) {
	link := pair_link()
	testing.expect(t, strings.has_prefix(link, "kura://pair?"))
	code, ok := qr.encode(link)
	defer qr.destroy(code)
	testing.expect(t, ok)
	testing.expect_value(t, code.version, 8)
	testing.expect_value(t, code.size, 49)
	testing.expect_value(t, code.ecc, qr.Ecc.Medium)
	testing.expect_value(t, code.mask, qr.Mask.Rings)
	got := rows(code)
	want := normalized(REFERENCE)
	row, column := first_difference(got, want)
	testing.expectf(t, got == want, "first different module at row %d column %d", row, column)
}

@(test)
every_forced_mask_matches_the_independent_reference :: proc(t: ^testing.T) {
	link := pair_link()
	for reference, mask in MASK_REFERENCES {
		code, ok := qr.encode_bytes(transmute([]u8)link, .Medium, qr.Mask(mask))
		testing.expect(t, ok)
		testing.expect_value(t, code.mask, qr.Mask(mask))
		got := rows(code)
		want := normalized(reference)
		row, column := first_difference(got, want)
		testing.expectf(t, got == want, "mask %d: first different module at row %d column %d", mask, row, column)
		qr.destroy(code)
	}
}

@(test)
data_capacity_matches_the_standard :: proc(t: ^testing.T) {
	Case :: struct {
		version:  int,
		ecc:      qr.Ecc,
		capacity: int,
	}
	cases := []Case {
		{1, .Low, 19},
		{1, .Medium, 16},
		{1, .Quartile, 13},
		{1, .High, 9},
		{5, .Medium, 86},
		{10, .Medium, 216},
		{40, .Low, 2956},
		{40, .Medium, 2334},
		{40, .Quartile, 1666},
		{40, .High, 1276},
	}
	for c in cases {
		testing.expectf(t, qr.data_capacity(c.version, c.ecc) == c.capacity, "%v gave %d", c, qr.data_capacity(c.version, c.ecc))
	}
}

@(test)
alignment_positions_match_the_standard :: proc(t: ^testing.T) {
	Case :: struct {
		version:   int,
		positions: []int,
	}
	cases := []Case {
		{1, {}},
		{2, {6, 18}},
		{7, {6, 22, 38}},
		{32, {6, 34, 60, 86, 112, 138}},
		{36, {6, 24, 50, 76, 102, 128, 154}},
		{40, {6, 30, 58, 86, 114, 142, 170}},
	}
	for c in cases {
		positions: [7]int
		count := qr.alignment_positions(c.version, &positions)
		testing.expectf(t, count == len(c.positions), "version %d gave %v", c.version, positions[:count])
		for want, i in c.positions {
			if i < count do testing.expectf(t, positions[i] == want, "version %d gave %v", c.version, positions[:count])
		}
	}
}

@(test)
byte_capacity_limits_the_version :: proc(t: ^testing.T) {
	Case :: struct {
		length:  int,
		version: int,
	}
	cases := []Case{{0, 1}, {14, 1}, {15, 2}, {84, 5}, {85, 6}, {213, 10}, {214, 11}, {2331, 40}}
	for c in cases {
		data := make([]u8, c.length, context.temp_allocator)
		for &b, i in data do b = u8('a' + i % 26)
		code, ok := qr.encode_bytes(data, .Medium)
		testing.expectf(t, ok && code.version == c.version, "%d bytes gave version %d", c.length, code.version)
		qr.destroy(code)
	}
	too_long := make([]u8, 2332, context.temp_allocator)
	_, ok := qr.encode_bytes(too_long, .Medium)
	testing.expect(t, !ok)
}

@(test)
a_chosen_mask_is_always_the_one_used :: proc(t: ^testing.T) {
	for mask in qr.Mask {
		code, ok := qr.encode_bytes(transmute([]u8)string("kura"), .Medium, mask)
		testing.expect(t, ok)
		testing.expect_value(t, code.mask, mask)
		qr.destroy(code)
	}
}

@(test)
dark_is_light_outside_the_symbol :: proc(t: ^testing.T) {
	code, ok := qr.encode("kura")
	defer qr.destroy(code)
	testing.expect(t, ok)
	testing.expect(t, qr.dark(code, 0, 0))
	testing.expect(t, !qr.dark(code, -1, 0))
	testing.expect(t, !qr.dark(code, code.size, 0))
	testing.expect(t, qr.dark(code, 8, code.size - 8))
}
