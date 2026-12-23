package app_tests

import "core:os"
import "core:strings"
import "core:testing"
import app ".."
import "../../model"

@(private = "file")
KEY :: model.Image_Key(1)

@(test)
a_copy_that_fails_leaves_the_clipboard_alone :: proc(t: ^testing.T) {
	state := new(app.App)
	defer free(state)
	state.background = true
	app.clipboard_fake(state, "before")
	defer delete(state.fake_clipboard)
	testing.expect(t, !app.copy_image_file(state, KEY, "no such file"))
	testing.expect_value(t, state.fake_clipboard, "before")

	file, err := os.create_temp_file("", "kura-copy-*")
	if !testing.expect(t, err == nil) do return
	path := strings.clone(os.name(file), context.temp_allocator)
	os.write_string(file, "GIF89a")
	os.close(file)
	defer os.remove(path)
	state.copier.fake_held = true
	testing.expect(t, !app.copy_image_file(state, KEY, path))
	testing.expect_value(t, state.fake_clipboard, "before")
	state.copier.fake_held = false
	testing.expect(t, app.copy_image_file(state, KEY, path))
	testing.expect_value(t, state.fake_clipboard, "image.gif")
}
