#+build windows
package shell_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:testing"
import "core:time"
import shell ".."

UNSUPPORTED :: "not one of ours"

FIXTURES :: #directory + "/../../../tests/ui/files/"

Finished :: struct {
	mutex:   sync.Mutex,
	cond:    sync.Cond,
	count:   int,
	id:      u64,
	path:    string,
	error:   string,
	steps:   int,
	stop_at: int,
}

converter_for :: proc(t: ^testing.T, name: string, converter: ^shell.Converter, finished: ^Finished) -> (folder: string) {
	folder = strings.concatenate({#directory, "/../../../build/test/", name}, context.temp_allocator)
	folder, _ = os.get_absolute_path(folder, context.temp_allocator)
	os.remove_all(folder)
	testing.expect(t, os.make_directory_all(folder) == nil)
	shell.converter_open(converter, {
		folder      = folder,
		unsupported = UNSUPPORTED,
		user        = finished,
		done        = proc(user: rawptr, result: shell.Convert_Result) {
			finished := (^Finished)(user)
			sync.guard(&finished.mutex)
			finished.count += 1
			finished.id = result.id
			delete(finished.path)
			delete(finished.error)
			finished.path = strings.clone(result.path)
			finished.error = strings.clone(result.error)
			sync.cond_signal(&finished.cond)
		},
		step        = proc(user: rawptr, id: u64, done, total: int) -> bool {
			finished := (^Finished)(user)
			sync.guard(&finished.mutex)
			finished.steps += 1
			sync.cond_signal(&finished.cond)
			return finished.stop_at == 0 || finished.steps < finished.stop_at
		},
	})
	return
}

finished_destroy :: proc(finished: ^Finished) {
	context.allocator = os.heap_allocator()
	delete(finished.path)
	delete(finished.error)
}

converted :: proc(t: ^testing.T, converter: ^shell.Converter, finished: ^Finished, job: shell.Convert_Job, loc := #caller_location) -> (path, error: string) {
	sync.guard(&finished.mutex)
	before := finished.count
	shell.converter_start(converter, job)
	for finished.count == before {
		if !sync.cond_wait_with_timeout(&finished.cond, &finished.mutex, 30 * time.Second) {
			testing.expect(t, false, "the converter never answered", loc = loc)
			return
		}
	}
	testing.expect_value(t, finished.id, job.id, loc = loc)
	return strings.clone(finished.path, context.temp_allocator), strings.clone(finished.error, context.temp_allocator)
}

head_of :: proc(path: string) -> shell.Image_Kind {
	bytes, _ := os.read_entire_file(path, context.temp_allocator)
	return shell.image_kind(bytes)
}

@(test)
pictures_become_png_files_and_kept_formats_stay_put :: proc(t: ^testing.T) {
	converter: shell.Converter
	finished: Finished
	folder := converter_for(t, "add-pictures", &converter, &finished)
	defer finished_destroy(&finished)

	for name, i in ([]string{"add/harbour.bmp", "add/pier.tif"}) {
		source := strings.concatenate({FIXTURES, name}, context.temp_allocator)
		path, error := converted(t, &converter, &finished, {id = u64(i + 1), path = source})
		testing.expectf(t, error == "", "%s: %s", name, error)
		testing.expect_value(t, head_of(path), shell.Image_Kind.Png)
		original, _ := os.read_entire_file(source, context.temp_allocator)
		made, _ := os.read_entire_file(path, context.temp_allocator)
		want, want_ok := shell.bitmap_decode(original, context.temp_allocator)
		got, got_ok := shell.bitmap_decode(made, context.temp_allocator)
		testing.expectf(t, want_ok && got_ok && want.width == got.width && want.height == got.height && string(want.pixels) == string(got.pixels), "%s keeps every pixel", name)
	}

	kept := strings.concatenate({FIXTURES, "add/lagoon.bmp"}, context.temp_allocator)
	path, error := converted(t, &converter, &finished, {id = 7, path = kept})
	testing.expect_value(t, path, kept)
	testing.expect_value(t, error, "")

	bytes, _ := os.read_entire_file(strings.concatenate({FIXTURES, "add/harbour.bmp"}, context.temp_allocator), context.temp_allocator)
	path, error = converted(t, &converter, &finished, {id = 8, data = bytes})
	testing.expect_value(t, error, "")
	testing.expect_value(t, head_of(path), shell.Image_Kind.Png)
	entries, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	testing.expect_value(t, len(entries), 1)
	shell.converter_close(&converter)
	testing.expect(t, !os.exists(path), "closing removes the last picture it made")
	testing.expect(t, os.exists(kept), "the file it was given stays")
}

@(test)
files_that_are_not_pictures_say_why :: proc(t: ^testing.T) {
	converter: shell.Converter
	finished: Finished
	folder := converter_for(t, "add-refusals", &converter, &finished)
	defer finished_destroy(&finished)
	defer shell.converter_close(&converter)
	missing := strings.concatenate({folder, `\gone.bmp`}, context.temp_allocator)
	short := strings.concatenate({folder, `\short.bmp`}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(short, "BM") == nil)
	cases := [?][2]string {
		{strings.concatenate({FIXTURES, "add/notes.txt"}, context.temp_allocator), UNSUPPORTED},
		{short, UNSUPPORTED},
		{missing, shell.FILE_NOT_OPENED},
		{folder, shell.FOLDER_NOT_ADDED},
	}
	for c, i in cases {
		path, error := converted(t, &converter, &finished, {id = u64(i + 1), path = c[0]})
		testing.expect_value(t, path, "")
		testing.expect_value(t, error, c[1])
	}
	_, error := converted(t, &converter, &finished, {id = 9, video = true, path = short})
	testing.expect(t, error != "", "a broken video fails")
}

@(test)
apple_and_av1_pictures_without_a_codec_name_the_store_extension :: proc(t: ^testing.T) {
	heic := "\x00\x00\x00\x18ftypheic"
	avif := "\x00\x00\x00\x1cftypavif"
	testing.expect_value(t, shell.unreadable_reason(transmute([]u8)heic, UNSUPPORTED), shell.NEEDS_HEVC)
	testing.expect_value(t, shell.unreadable_reason(transmute([]u8)avif, UNSUPPORTED), shell.NEEDS_AV1)
	testing.expect_value(t, shell.unreadable_reason({'B', 'M'}, UNSUPPORTED), UNSUPPORTED)
	testing.expect_value(t, shell.unreadable_reason(nil, UNSUPPORTED), UNSUPPORTED)
}

@(test)
a_stopped_video_leaves_nothing_behind_and_the_next_one_works :: proc(t: ^testing.T) {
	converter: shell.Converter
	finished: Finished
	folder := converter_for(t, "add-stop", &converter, &finished)
	defer finished_destroy(&finished)
	clip := strings.concatenate({FIXTURES, "add/harbour-lights.mp4"}, context.temp_allocator)

	sync.mutex_lock(&finished.mutex)
	shell.converter_start(&converter, {id = 1, video = true, path = clip})
	for finished.steps == 0 do sync.cond_wait(&finished.cond, &finished.mutex)
	shell.converter_stop(&converter)
	sync.mutex_unlock(&finished.mutex)
	started := time.tick_now()
	for shell.converter_busy(&converter) && time.tick_since(started) < 30 * time.Second do time.sleep(time.Millisecond)
	testing.expect(t, !shell.converter_busy(&converter))
	testing.expect_value(t, finished.count, 0)
	entries, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	testing.expect_value(t, len(entries), 0)

	path, error := converted(t, &converter, &finished, {id = 2, video = true, path = clip})
	testing.expect_value(t, error, "")
	testing.expect_value(t, head_of(path), shell.Image_Kind.Gif)
	shell.converter_close(&converter)
}

@(test)
the_file_dialog_is_ready_to_ask_without_being_shown :: proc(t: ^testing.T) {
	on_own_thread(t, expect_file_dialog)
}

@(private = "file")
expect_file_dialog :: proc(t: ^testing.T) {
	if !testing.expect(t, win.SUCCEEDED(win.CoInitializeEx(nil, .APARTMENTTHREADED))) do return
	defer win.CoUninitialize()
	dialog := shell.dialog_make({title = "Add Images", choose = "Add", wanted = shell.Pick_Files{shell.PICTURE_PATTERNS}})
	if !testing.expect(t, dialog != nil) do return
	defer dialog->Release()
	options: win.FILEOPENDIALOGOPTIONS
	dialog->GetOptions(&options)
	for wanted in ([]win.FILEOPENDIALOGOPTIONS{win.FOS_ALLOWMULTISELECT, win.FOS_FORCEFILESYSTEM, win.FOS_FILEMUSTEXIST, win.FOS_NOCHANGEDIR}) {
		testing.expect(t, options & wanted != 0, fmt.tprintf("option %x is set", wanted))
	}
	testing.expect(t, options & win.FOS_PICKFOLDERS == 0)
}

@(test)
a_closed_file_picker_never_opens :: proc(t: ^testing.T) {
	picker: shell.Picker
	shell.picker_close(&picker)
	testing.expect(t, !shell.picker_open(&picker, {}, nil, nil))
	testing.expect(t, !picker.busy)
}

@(test)
a_drag_out_of_kura_is_not_offered_back_to_it :: proc(t: ^testing.T) {
	own := shell.drag_data_object({`C:\k\cat.gif`})
	defer shell.data_object_release(own)
	testing.expect_value(t, shell.drop_kinds(&own.com), shell.Drop_Kinds{})
	other := shell.files_data_object({`C:\k\cat.gif`})
	defer shell.data_object_release(other)
	testing.expect_value(t, shell.drop_kinds(&other.com), shell.Drop_Kinds{.Files})
}

@(test)
a_picture_that_cannot_be_written_is_not_called_unreadable :: proc(t: ^testing.T) {
	converter: shell.Converter
	finished: Finished
	folder := converter_for(t, "add-unwritable", &converter, &finished)
	defer finished_destroy(&finished)
	defer shell.converter_close(&converter)
	target := fmt.tprintf(`%s\%d-1.png`, folder, os.get_pid())
	testing.expect(t, os.write_entire_file(target, "") == nil)
	held := win.CreateFileW(win.utf8_to_wstring(target, context.temp_allocator), win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE, nil, win.OPEN_EXISTING, 0, nil)
	whole: win.OVERLAPPED
	testing.expect(t, bool(win.LockFileEx(held, win.LOCKFILE_EXCLUSIVE_LOCK, 0, max(u32), 0, &whole)))
	noise := shell.Bitmap{make([]u8, 1200 * 1200 * 4, context.temp_allocator), 1200, 1200}
	seed := u32(1)
	for &sample in noise.pixels {
		seed = seed * 1664525 + 1013904223
		sample = u8(seed >> 24)
	}
	picture, _ := shell.bitmap_encode_png(noise, context.temp_allocator)
	path, error := converted(t, &converter, &finished, {id = 1, data = picture})
	win.CloseHandle(held)
	testing.expect_value(t, path, "")
	testing.expect_value(t, error, shell.PNG_NOT_WRITTEN)

	testing.expect(t, os.remove_all(folder) == nil && os.write_entire_file(folder, "in the way") == nil)
	_, error = converted(t, &converter, &finished, {id = 2, data = picture})
	testing.expect_value(t, error, shell.PNG_NOT_WRITTEN)
	testing.expect(t, os.remove(folder) == nil)
	_, error = converted(t, &converter, &finished, {id = 3, data = picture})
	testing.expect_value(t, error, "")
}
