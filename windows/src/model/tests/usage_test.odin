package model_tests

import "core:strings"
import "core:testing"
import model ".."

@(private = "file")
WEEK :: 7 * 24 * 3600

@(private = "file")
image :: proc(hash: string, key: int) -> model.Image {
	return model.Image{key = model.Image_Key(key), hash = hash, name = hash, file_url = hash}
}

@(test)
used_memes_come_first_most_frecent_first_then_newest :: proc(t: ^testing.T) {
	now := 10_000_000.0
	entries := make(map[string]model.Usage_Entry, context.temp_allocator)
	entries["often-long-ago"] = {count = 4, last = i64(now) - 3 * WEEK}
	entries["once-today"] = {count = 1, last = i64(now)}
	entries["twice-today"] = {count = 2, last = i64(now)}
	library := []model.Image{image("new", 1), image("often-long-ago", 2), image("once-today", 3), image("older", 4), image("twice-today", 5)}
	order := make([dynamic]int, context.temp_allocator)
	model.usage_rank(library, entries, now, &order)
	ranked := make([dynamic]string, context.temp_allocator)
	for index in order do append(&ranked, library[index].hash)
	testing.expect_value(t, len(ranked), 5)
	expected := []string{"twice-today", "once-today", "often-long-ago", "new", "older"}
	for hash, i in expected do testing.expect_value(t, ranked[i], hash)
}

@(test)
a_use_counts_half_as_much_each_week :: proc(t: ^testing.T) {
	now := 50_000_000.0
	testing.expect_value(t, model.usage_score(nil, now), 0)
	testing.expect_value(t, model.usage_score(model.Usage_Entry{count = 4, last = i64(now)}, now), 4)
	testing.expect_value(t, model.usage_score(model.Usage_Entry{count = 4, last = i64(now) - WEEK}, now), 2)
	testing.expect_value(t, model.usage_score(model.Usage_Entry{count = 4, last = i64(now) - 2 * WEEK}, now), 1)
	testing.expect_value(t, model.usage_score(model.Usage_Entry{count = 4, last = i64(now) - WEEK / 2}, now), 4 * 0.7071067811865476)
	testing.expect_value(t, model.usage_score(model.Usage_Entry{count = 3, last = i64(now) + WEEK}, now), 3)
}

@(test)
recording_counts_up_and_persists :: proc(t: ^testing.T) {
	m: model.Model
	defer model.usage_destroy(&m.usage)
	defer delete(m.effects)
	m.usage_epoch = 1_700_000_000
	model.usage_record(&m, "cat", 5)
	model.usage_record(&m, "cat", 9)
	model.usage_record(&m, "", 9)
	testing.expect_value(t, len(m.usage), 1)
	testing.expect_value(t, m.usage["cat"].count, 2)
	testing.expect_value(t, m.usage["cat"].last, 1_700_000_009)
	testing.expect_value(t, len(m.effects), 2)
	persist, ok := m.effects[1].(model.Fx_Persist)
	testing.expect(t, ok)
	testing.expect_value(t, persist.target, model.Persist_Target.Usage)

	b := strings.builder_make(context.temp_allocator)
	model.usage_write(&b, m.usage)
	testing.expect_value(t, strings.to_string(b), `{"cat":{"count":2,"last":1700000009}}`)
	read, read_ok := model.usage_read(transmute([]u8)strings.to_string(b))
	defer model.usage_destroy(&read)
	testing.expect(t, read_ok)
	testing.expect_value(t, read["cat"], model.Usage_Entry{count = 2, last = 1_700_000_009})

	_, bad := model.usage_read(transmute([]u8)string("not json"))
	testing.expect(t, !bad)
}
