package shell_tests

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:testing"
import "core:time"
import shell ".."

@(private = "file")
Tally :: struct {
	entered:  sync.Sema,
	go:       sync.Sema,
	released: int,
	encoded:  int,
	thread:   int,
}

@(private = "file")
Note :: struct {
	tally: ^Tally,
	text:  string,
	hold:  bool,
}

@(private = "file")
note :: proc(tally: ^Tally, text: string, hold := false) -> shell.Persist_Job {
	kept := new(Note)
	kept^ = {tally, text, hold}
	return {
		data = kept,
		encode = proc(data: rawptr, b: ^strings.Builder) {
			kept := (^Note)(data)
			intrinsics.atomic_add(&kept.tally.encoded, 1)
			intrinsics.atomic_store(&kept.tally.thread, sync.current_thread_id())
			if kept.hold {
				sync.post(&kept.tally.entered)
				sync.wait(&kept.tally.go)
			}
			strings.write_string(b, kept.text)
		},
		release = proc(data: rawptr) {
			kept := (^Note)(data)
			intrinsics.atomic_add(&kept.tally.released, 1)
			free(kept)
		},
	}
}

@(private = "file")
temp_folder :: proc(t: ^testing.T) -> string {
	folder, err := os.make_directory_temp("", "kura-persist-*", context.temp_allocator)
	testing.expect(t, err == nil)
	return folder
}

@(private = "file")
at :: proc(folder, name: string) -> string {
	return fmt.tprintf("%s\\%s", folder, name)
}

@(private = "file")
contents :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(data) : "<missing>"
}

@(private = "file")
names :: proc(folder: string) -> int {
	entries, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	return len(entries)
}

@(test)
writes_happen_off_the_calling_thread_and_make_their_folder :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := at(folder, "a\\b\\library.json")
	p := shell.persist_open({path})
	tally: Tally
	shell.persist_submit(p, 0, note(&tally, "one"))
	shell.persist_flush(p)
	testing.expect_value(t, contents(path), "one")
	testing.expect(t, tally.thread != sync.current_thread_id())
	writes, error := shell.persist_status(p, 0)
	testing.expect_value(t, writes, 1)
	testing.expect_value(t, error, 0)
	shell.persist_close(p)
	testing.expect_value(t, tally.released, 1)
	testing.expect_value(t, names(at(folder, "a\\b")), 1)
}

@(test)
requests_made_while_writing_become_one_write_of_the_latest :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	paths := []string{at(folder, "settings.ini"), at(folder, "usage.json")}
	p := shell.persist_open(paths)
	tally: Tally
	shell.persist_submit(p, 0, note(&tally, "first", hold = true))
	sync.wait(&tally.entered)
	started := time.tick_now()
	for i in 0 ..< 200 do shell.persist_submit(p, 0, note(&tally, fmt.tprintf("save %d", i)))
	shell.persist_submit(p, 1, note(&tally, "used"))
	testing.expect(t, time.tick_since(started) < time.Second)
	testing.expect_value(t, contents(paths[0]), "<missing>")
	sync.post(&tally.go)
	shell.persist_flush(p)
	testing.expect_value(t, contents(paths[0]), "save 199")
	testing.expect_value(t, contents(paths[1]), "used")
	writes, _ := shell.persist_status(p, 0)
	testing.expect_value(t, writes, 2)
	testing.expect_value(t, tally.encoded, 3)
	testing.expect_value(t, tally.released, 202)
	shell.persist_close(p)
}

@(test)
closing_writes_what_is_waiting :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := at(folder, "settings.ini")
	p := shell.persist_open({path})
	tally: Tally
	shell.persist_submit(p, 0, note(&tally, "old", hold = true))
	sync.wait(&tally.entered)
	shell.persist_submit(p, 0, note(&tally, "last"))
	sync.post(&tally.go)
	shell.persist_close(p)
	testing.expect_value(t, contents(path), "last")
	testing.expect_value(t, tally.released, 2)
}

@(test)
a_failed_write_leaves_the_old_file_whole :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	blocked := at(folder, "folder.ini")
	testing.expect(t, os.make_directory_all(at(blocked, "inside")) == nil)
	code, _ := shell.persist_replace_file(blocked, transmute([]u8)string("x"))
	testing.expect(t, code != 0)
	testing.expect(t, os.is_dir(at(blocked, "inside")))
	testing.expect_value(t, names(folder), 1)
}

@(test)
a_file_another_program_holds_is_replaced_once_it_lets_go :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := at(folder, "settings.ini")
	testing.expect(t, os.write_entire_file(path, "old") == nil)
	held := win.CreateFileW(win.utf8_to_wstring(path, context.temp_allocator), win.GENERIC_READ, 0, nil, win.OPEN_EXISTING, 0, nil)
	testing.expect(t, held != win.INVALID_HANDLE_VALUE)
	p := shell.persist_open({path})
	defer shell.persist_close(p)
	data, found := shell.persist_read(p, 0, context.temp_allocator)
	testing.expect_value(t, found, shell.Persist_Found.Unreadable)
	testing.expect(t, data == nil)
	tally: Tally
	shell.persist_submit(p, 0, note(&tally, "new"))
	time.sleep(60 * time.Millisecond)
	win.CloseHandle(held)
	shell.persist_flush(p)
	testing.expect_value(t, contents(path), "new")
	testing.expect_value(t, contents(at(folder, "settings.damaged.ini")), "old")
}

@(test)
a_damaged_file_is_set_aside_once_and_never_over_an_older_one :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := at(folder, "library.json")
	testing.expect(t, os.write_entire_file(path, "broken again") == nil)
	testing.expect(t, os.write_entire_file(at(folder, "library.damaged.json"), "broken before") == nil)
	p := shell.persist_open({path})
	defer shell.persist_close(p)
	shell.persist_keep_old(p, 0)
	testing.expect_value(t, contents(path), "broken again")
	tally: Tally
	shell.persist_submit(p, 0, note(&tally, "one"))
	shell.persist_flush(p)
	shell.persist_submit(p, 0, note(&tally, "two"))
	shell.persist_flush(p)
	testing.expect_value(t, contents(path), "two")
	testing.expect_value(t, contents(at(folder, "library.damaged.json")), "broken before")
	testing.expect_value(t, contents(at(folder, "library.damaged-2.json")), "broken again")
	testing.expect_value(t, names(folder), 3)
}

@(test)
a_half_written_temporary_file_is_ignored_and_replaced :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := at(folder, "library.json")
	testing.expect(t, os.write_entire_file(path, "whole") == nil)
	testing.expect(t, os.write_entire_file(at(folder, "library.json.tmp"), "a much longer half written fi") == nil)
	p := shell.persist_open({path})
	defer shell.persist_close(p)
	data, found := shell.persist_read(p, 0, context.temp_allocator)
	testing.expect_value(t, found, shell.Persist_Found.Read)
	testing.expect_value(t, string(data), "whole")
	tally: Tally
	shell.persist_submit(p, 0, note(&tally, "next"))
	shell.persist_flush(p)
	testing.expect_value(t, contents(path), "next")
	testing.expect_value(t, names(folder), 1)
}

@(test)
a_slot_without_a_path_reads_and_writes_nothing :: proc(t: ^testing.T) {
	p := shell.persist_open({""})
	defer shell.persist_close(p)
	_, found := shell.persist_read(p, 0)
	testing.expect_value(t, found, shell.Persist_Found.Missing)
	tally: Tally
	shell.persist_submit(p, 0, note(&tally, "nowhere"))
	shell.persist_flush(p)
	testing.expect_value(t, tally.released, 1)
	testing.expect_value(t, tally.encoded, 0)
}

@(test)
only_failed_and_recovered_saves_are_reported :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := at(folder, "settings.ini")
	Reports :: struct {
		errors: [dynamic]u32,
	}
	reports: Reports
	defer delete(reports.errors)
	p := shell.persist_open({path}, report = proc(user: rawptr, slot: int, error: u32) {
		append(&(^Reports)(user).errors, error)
	}, user = &reports)
	defer shell.persist_close(p)
	tally: Tally
	save :: proc(p: ^shell.Persist, tally: ^Tally, text: string) {
		shell.persist_submit(p, 0, note(tally, text))
		shell.persist_flush(p)
		assert(!shell.persist_report_due(p))
	}
	save(p, &tally, "one")
	testing.expect_value(t, len(reports.errors), 0)

	blocker := at(folder, "settings.ini.tmp")
	testing.expect(t, os.make_directory(blocker) == nil)
	save(p, &tally, "two")
	save(p, &tally, "three")
	testing.expect_value(t, contents(path), "one")
	testing.expect(t, os.remove(blocker) == nil)
	save(p, &tally, "four")
	save(p, &tally, "five")
	testing.expect_value(t, contents(path), "five")

	shell.persist_pretend_error(p, u32(win.System_Error.DISK_FULL))
	save(p, &tally, "six")
	testing.expect_value(t, contents(path), "five")
	testing.expect_value(t, len(reports.errors), 4)
	if len(reports.errors) != 4 do return
	testing.expect_value(t, reports.errors[0], u32(win.System_Error.ACCESS_DENIED))
	testing.expect_value(t, reports.errors[1], u32(win.System_Error.ACCESS_DENIED))
	testing.expect_value(t, reports.errors[2], 0)
	testing.expect_value(t, reports.errors[3], u32(win.System_Error.DISK_FULL))
	testing.expect_value(t, tally.released, 6)
}
