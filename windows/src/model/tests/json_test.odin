package model_tests

import "core:strings"
import "core:testing"
import model ".."

nested :: proc(open, close: string, depth: int) -> []u8 {
	parts := []string{strings.repeat(open, depth, context.temp_allocator), strings.repeat(close, depth, context.temp_allocator)}
	return transmute([]u8)strings.concatenate(parts, context.temp_allocator)
}

@(test)
json_deeper_than_the_limit_is_refused :: proc(t: ^testing.T) {
	testing.expect(t, model.json_shallow(nested("[", "]", model.JSON_DEPTH_MAX)))
	testing.expect(t, !model.json_shallow(nested("[", "]", model.JSON_DEPTH_MAX + 1)))
	testing.expect(t, !model.json_shallow(nested(`{"a":`, "}", model.JSON_DEPTH_MAX + 1)))
	testing.expect(t, !model.json_shallow(nested("[", "", 200_000)))
}

@(test)
brackets_inside_a_string_are_not_depth :: proc(t: ^testing.T) {
	brackets := strings.repeat(`[{\"`, 500, context.temp_allocator)
	text := strings.concatenate({`{"key":"`, brackets, `"}`}, context.temp_allocator)
	read: map[string]string
	defer {
		for key, value in read {
			delete(key)
			delete(value)
		}
		delete(read)
	}
	testing.expect(t, model.json_read(transmute([]u8)text, &read))
	testing.expect_value(t, len(read["key"]), 1500)
}

@(test)
a_deeply_nested_saved_file_reads_as_nothing :: proc(t: ^testing.T) {
	deep := string(nested("[", "]", 200_000))
	library := strings.concatenate({`{"images":[],"extra":`, deep, "}"}, context.temp_allocator)
	_, has_library := model.snapshot_read(transmute([]u8)library)
	testing.expect(t, !has_library)
	_, has_usage := model.usage_read(transmute([]u8)deep)
	testing.expect(t, !has_usage)
}
