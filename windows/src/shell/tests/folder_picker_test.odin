#+build windows
package shell_tests

import win "core:sys/windows"
import "core:testing"
import "core:thread"
import shell ".."

on_own_thread :: proc(t: ^testing.T, body: proc(t: ^testing.T)) {
	own := thread.create_and_start_with_poly_data(t, body, context)
	thread.join(own)
	thread.destroy(own)
}

@(test)
the_folder_dialog_is_ready_to_ask_without_being_shown :: proc(t: ^testing.T) {
	on_own_thread(t, expect_folder_dialog)
}

@(private = "file")
expect_folder_dialog :: proc(t: ^testing.T) {
	if !testing.expect(t, win.SUCCEEDED(win.CoInitializeEx(nil, .APARTMENTTHREADED))) do return
	defer win.CoUninitialize()
	dialog := shell.dialog_make({wanted = shell.Pick_Folder{`C:\Windows`}, title = "Choose a folder for your Kura library.", choose = "Use Folder"})
	if !testing.expect(t, dialog != nil) do return
	defer dialog->Release()
	options: win.FILEOPENDIALOGOPTIONS
	dialog->GetOptions(&options)
	testing.expect(t, options & win.FOS_PICKFOLDERS != 0)
	testing.expect(t, options & win.FOS_FORCEFILESYSTEM != 0)
	folder: ^win.IShellItem
	if !testing.expect(t, win.SUCCEEDED(dialog->GetFolder(&folder))) do return
	defer folder->Release()
	testing.expect_value(t, shell.item_path(folder), `C:\Windows`)
}

@(test)
a_closed_picker_never_opens :: proc(t: ^testing.T) {
	picker: shell.Picker
	shell.picker_close(&picker)
	testing.expect(t, !shell.picker_open(&picker, {}, nil, nil))
	testing.expect(t, !picker.busy)
}
