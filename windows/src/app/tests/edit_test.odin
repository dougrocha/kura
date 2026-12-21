package app_tests

import "core:slice"
import "core:testing"
import app ".."

@(private = "file")
KNOWN := [?]app.Known_Tag{{"reaction", 5}, {"animated", 4}, {"mood", 3}, {"Réunion", 2}, {"award", 1}, {"transparent", 1}, {"warm", 1}}

@(test)
suggested_tags_start_with_the_draft_first_then_the_most_used :: proc(t: ^testing.T) {
	matches :: proc(draft: string, taken: []string = nil) -> []string {
		return app.tag_matches(KNOWN[:], taken, draft, context.temp_allocator)
	}
	expect :: proc(t: ^testing.T, got: []string, want: ..string, loc := #caller_location) {
		testing.expectf(t, slice.equal(got, want), "got %v, want %v", got, want, loc = loc)
	}
	expect(t, matches(""), "reaction", "animated", "mood", "Réunion", "award")
	expect(t, matches("", {"reaction", "mood"}), "animated", "Réunion", "award", "transparent", "warm")
	expect(t, matches("wa"), "warm", "award")
	expect(t, matches("RE"), "reaction", "transparent")
	expect(t, matches("ré"), "Réunion")
	expect(t, matches("mood"))
	expect(t, matches("Mood"), "mood")
	expect(t, matches("nothing"))
}

@(test)
a_tag_holds_no_comma_and_no_line_break :: proc(t: ^testing.T) {
	testing.expect(t, app.tag_allowed("Board games"))
	testing.expect(t, app.tag_allowed("金の星"))
	for tag in ([?]string{"a,b", "a\nb", "a\u2028b", "a\u0085b"}) do testing.expect(t, !app.tag_allowed(tag))
}
