#+build windows
package shell

import "base:runtime"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"

PICTURE_PATTERNS :: "*.png;*.jpg;*.jpeg;*.jpe;*.jfif;*.gif;*.webp;*.bmp;*.dib;*.tif;*.tiff;*.ico;*.heic;*.heif;*.avif;*.jxr"

Pick_Files :: struct {
	patterns: string,
}

Pick_Folder :: struct {
	start: string,
}

Pick_Wanted :: union #no_nil {
	Pick_Files,
	Pick_Folder,
}

Pick_Request :: struct {
	owner:  win.HWND,
	title:  string,
	choose: string,
	wanted: Pick_Wanted,
}

Pick_Done :: #type proc(user: rawptr, paths: []string)

Picker :: struct {
	mutex:   sync.Mutex,
	busy:    bool,
	closed:  bool,
	request: Pick_Request,
	done:    Pick_Done,
	user:    rawptr,
}

picker_open :: proc(p: ^Picker, request: Pick_Request, done: Pick_Done, user: rawptr) -> bool {
	context.allocator = runtime.heap_allocator()
	sync.guard(&p.mutex)
	if p.busy || p.closed do return false
	p.busy = true
	p.request = request
	switch &wanted in p.request.wanted {
	case Pick_Files:
		wanted.patterns = strings.clone(wanted.patterns)
	case Pick_Folder:
		wanted.start = strings.clone(wanted.start)
	}
	p.done = done
	p.user = user
	thread.create_and_start_with_poly_data(p, picker_work, self_cleanup = true)
	return true
}

picker_close :: proc(p: ^Picker) {
	sync.guard(&p.mutex)
	p.closed = true
}

@(private = "file")
picker_work :: proc(p: ^Picker) {
	context.allocator = runtime.heap_allocator()
	paths := dialog_ask(p.request)
	sync.guard(&p.mutex)
	switch wanted in p.request.wanted {
	case Pick_Files:
		delete(wanted.patterns)
	case Pick_Folder:
		delete(wanted.start)
	}
	p.request = {}
	p.busy = false
	if !p.closed do p.done(p.user, paths)
}

@(private = "file")
dialog_ask :: proc(request: Pick_Request) -> []string {
	if win.FAILED(win.CoInitializeEx(nil, .APARTMENTTHREADED)) do return nil
	defer win.CoUninitialize()
	dialog := dialog_make(request)
	if dialog == nil do return nil
	defer dialog->Release()
	chosen: ^win.IShellItemArray
	if win.FAILED(dialog->Show(request.owner)) || win.FAILED(dialog->GetResults(&chosen)) do return nil
	defer chosen->Release()
	return chosen_paths(chosen)
}

dialog_make :: proc(request: Pick_Request) -> ^win.IFileOpenDialog {
	wide :: proc(text: string) -> cstring16 {
		return win.utf8_to_wstring(text, context.temp_allocator)
	}
	dialog: ^win.IFileOpenDialog
	if win.FAILED(win.CoCreateInstance(win.CLSID_FileOpenDialog, nil, win.CLSCTX_INPROC_SERVER, win.IID_IFileOpenDialog, cast(^rawptr)&dialog)) do return nil
	options: win.FILEOPENDIALOGOPTIONS
	dialog->GetOptions(&options)
	options |= win.FOS_FORCEFILESYSTEM | win.FOS_NOCHANGEDIR
	dialog->SetTitle(wide(request.title))
	dialog->SetOkButtonLabel(wide(request.choose))
	switch wanted in request.wanted {
	case Pick_Files:
		options |= win.FOS_ALLOWMULTISELECT | win.FOS_FILEMUSTEXIST
		filters := [?]win.COMDLG_FILTERSPEC{{wide("Images and videos"), wide(wanted.patterns)}, {wide("All files"), wide("*.*")}}
		dialog->SetFileTypes(len(filters), &filters[0])
	case Pick_Folder:
		options |= win.FOS_PICKFOLDERS | win.FOS_PATHMUSTEXIST
		start: ^win.IShellItem
		if wanted.start != "" && win.SUCCEEDED(win.SHCreateItemFromParsingName(wide(wanted.start), nil, win.IID_IShellItem, cast(^rawptr)&start)) {
			dialog->SetFolder(start)
			start->Release()
		}
	}
	dialog->SetOptions(options)
	return dialog
}

@(private = "file")
chosen_paths :: proc(chosen: ^win.IShellItemArray) -> []string {
	count: win.DWORD
	chosen->GetCount(&count)
	paths := make([dynamic]string, 0, int(count), context.temp_allocator)
	for i in 0 ..< count {
		item: ^win.IShellItem
		if win.FAILED(chosen->GetItemAt(i, &item)) do continue
		if path := item_path(item); path != "" do append(&paths, path)
		item->Release()
	}
	return paths[:]
}

item_path :: proc(item: ^win.IShellItem) -> string {
	name: win.LPWSTR
	if win.FAILED(item->GetDisplayName(.FILESYSPATH, &name)) do return ""
	defer win.CoTaskMemFree(rawptr(name))
	path, _ := win.wstring_to_utf8(win.wstring(name), -1, context.temp_allocator)
	return path
}
