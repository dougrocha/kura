#+build windows
package sys

import win "core:sys/windows"

shortcut_CLSID := win.GUID{0x00021401, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
shortcut_IID_IShellLinkW := win.GUID{0x000214F9, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
shortcut_IID_IPersistFile := win.GUID{0x0000010B, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}

shortcut_IShellLinkW :: struct #raw_union {
	#subtype unknown: win.IUnknown,
	using vtbl:       ^shortcut_IShellLinkW_Vtbl,
}

shortcut_IShellLinkW_Vtbl :: struct {
	using iunknown:      win.IUnknown_VTable,
	GetPath:             proc "system" (this: ^shortcut_IShellLinkW, file: [^]u16, length: i32, found: rawptr, flags: u32) -> win.HRESULT,
	GetIDList:           rawptr,
	SetIDList:           rawptr,
	GetDescription:      rawptr,
	SetDescription:      proc "system" (this: ^shortcut_IShellLinkW, text: win.LPCWSTR) -> win.HRESULT,
	GetWorkingDirectory: rawptr,
	SetWorkingDirectory: rawptr,
	GetArguments:        rawptr,
	SetArguments:        rawptr,
	GetHotkey:           rawptr,
	SetHotkey:           rawptr,
	GetShowCmd:          rawptr,
	SetShowCmd:          rawptr,
	GetIconLocation:     proc "system" (this: ^shortcut_IShellLinkW, file: [^]u16, length: i32, index: ^i32) -> win.HRESULT,
	SetIconLocation:     proc "system" (this: ^shortcut_IShellLinkW, file: win.LPCWSTR, index: i32) -> win.HRESULT,
	SetRelativePath:     rawptr,
	Resolve:             rawptr,
	SetPath:             proc "system" (this: ^shortcut_IShellLinkW, file: win.LPCWSTR) -> win.HRESULT,
}

shortcut_IPersistFile :: struct #raw_union {
	#subtype unknown: win.IUnknown,
	using vtbl:       ^shortcut_IPersistFile_Vtbl,
}

shortcut_IPersistFile_Vtbl :: struct {
	using iunknown: win.IUnknown_VTable,
	GetClassID:     rawptr,
	IsDirty:        rawptr,
	Load:           proc "system" (this: ^shortcut_IPersistFile, file: win.LPCWSTR, mode: u32) -> win.HRESULT,
	Save:           proc "system" (this: ^shortcut_IPersistFile, file: win.LPCWSTR, remember: win.BOOL) -> win.HRESULT,
	SaveCompleted:  rawptr,
	GetCurFile:     rawptr,
}

shortcut_open :: proc() -> (link: ^shortcut_IShellLinkW, file: ^shortcut_IPersistFile, ok: bool) {
	if win.FAILED(win.CoCreateInstance(&shortcut_CLSID, nil, win.CLSCTX_INPROC_SERVER, &shortcut_IID_IShellLinkW, (^win.LPVOID)(&link))) do return
	if win.FAILED(link->QueryInterface(&shortcut_IID_IPersistFile, (^rawptr)(&file))) {
		link->Release()
		return nil, nil, false
	}
	return link, file, true
}

shortcut_write :: proc(path, target, description: string) -> bool {
	started := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer if win.SUCCEEDED(started) do win.CoUninitialize()
	link, file := shortcut_open() or_return
	defer link->Release()
	defer file->Release()
	exe := win.utf8_to_wstring(target, context.temp_allocator)
	if win.FAILED(link->SetPath(exe)) do return false
	if win.FAILED(link->SetIconLocation(exe, 0)) do return false
	if win.FAILED(link->SetDescription(win.utf8_to_wstring(description, context.temp_allocator))) do return false
	return win.SUCCEEDED(file->Save(win.utf8_to_wstring(path, context.temp_allocator), true))
}
