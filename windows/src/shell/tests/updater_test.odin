package shell_tests

import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:testing"
import shell ".."

@(private = "file")
Answer :: struct {
	arrived: sync.Sema,
	found:   bool,
}

@(private = "file")
Install :: struct {
	folder: string,
	app:    string,
	server: string,
	aside:  string,
}

@(private = "file")
answered :: proc(user: rawptr, checked: shell.Updater_Checked) {
	answer := (^Answer)(user)
	answer.found = checked.found
	sync.post(&answer.arrived)
}

@(private = "file")
install :: proc(t: ^testing.T) -> (files: Install, ok: bool) {
	folder, err := os.make_directory_temp("", "kura-updater-*", context.temp_allocator)
	if !testing.expect(t, err == nil && folder != "") do return
	files.folder = folder
	files.app = strings.concatenate({folder, "\\kuraapp.exe"}, context.temp_allocator)
	files.server = strings.concatenate({folder, "\\kura.exe"}, context.temp_allocator)
	files.aside = strings.concatenate({folder, "\\kuraapp.exe.old"}, context.temp_allocator)
	wrote := os.write_entire_file(files.app, "app one") == nil && os.write_entire_file(files.server, "server one") == nil
	return files, testing.expect(t, wrote)
}

@(private = "file")
uninstall :: proc(files: Install) {
	os.remove(files.app)
	os.remove(files.server)
	os.remove(files.aside)
	os.remove(files.folder)
}

@(test)
replacing_a_file_by_rename_is_noticed :: proc(t: ^testing.T) {
	files, installed := install(t)
	if !installed do return
	defer uninstall(files)
	answer: Answer
	u: shell.Updater
	shell.updater_open(&u, {files.app, files.server}, answered, &answer)
	defer shell.updater_close(&u)
	shell.updater_check(&u)
	sync.wait(&answer.arrived)
	testing.expect(t, !answer.found)

	testing.expect(t, os.rename(files.app, files.aside) == nil)
	testing.expect(t, !shell.updater_changed(&u))
	testing.expect(t, os.write_entire_file(files.app, "app two, longer") == nil)
	shell.updater_check(&u)
	sync.wait(&answer.arrived)
	testing.expect(t, answer.found)
}

@(test)
an_update_counts_only_once_every_file_is_whole :: proc(t: ^testing.T) {
	files, installed := install(t)
	if !installed do return
	defer uninstall(files)
	u: shell.Updater
	shell.updater_open(&u, {files.app, files.server}, nil, nil)
	defer shell.updater_close(&u)
	testing.expect(t, os.write_entire_file(files.server, "server two, longer") == nil)
	testing.expect(t, shell.updater_changed(&u))

	name := win.utf8_to_wstring(files.app, context.temp_allocator)
	writing := win.CreateFileW(name, win.GENERIC_WRITE, win.FILE_SHARE_READ, nil, win.OPEN_EXISTING, 0, nil)
	testing.expect(t, writing != win.INVALID_HANDLE_VALUE)
	testing.expect(t, !shell.updater_changed(&u))
	win.CloseHandle(writing)
	testing.expect(t, shell.updater_changed(&u))
	testing.expect(t, os.rename(files.app, files.aside) == nil)
	testing.expect(t, !shell.updater_changed(&u))
}

@(test)
a_file_missing_at_launch_is_not_watched :: proc(t: ^testing.T) {
	files, installed := install(t)
	if !installed do return
	defer uninstall(files)
	testing.expect(t, os.rename(files.server, files.aside) == nil)
	u: shell.Updater
	shell.updater_open(&u, {files.app, files.server}, nil, nil)
	defer shell.updater_close(&u)
	testing.expect(t, os.write_entire_file(files.server, "server one") == nil)
	testing.expect(t, !shell.updater_changed(&u))
	testing.expect_value(t, u.files[0].path, files.app)
	testing.expect_value(t, u.files[1].path, "")
}
