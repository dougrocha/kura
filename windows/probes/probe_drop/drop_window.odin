#+build windows
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import win "core:sys/windows"

import shell "../../src/shell"
import sys "../../src/sys"

RECEIVER_CLASS :: "KuraProbeReceiver"

@(private = "file")
inbox: string

@(private = "file")
receiver_vtbl := sys.ole_IDropTarget_Vtbl {
	iunknown = {QueryInterface = receiver_query, AddRef = receiver_count, Release = receiver_count},
	DragEnter = proc "system" (_: ^sys.ole_IDropTarget, _: ^sys.ole_IDataObject, _: u32, _: sys.ole_POINTL, effect: ^u32) -> win.HRESULT {
		effect^ = sys.ole_DROPEFFECT_COPY
		return sys.ole_S_OK
	},
	DragOver = proc "system" (_: ^sys.ole_IDropTarget, _: u32, _: sys.ole_POINTL, effect: ^u32) -> win.HRESULT {
		effect^ = sys.ole_DROPEFFECT_COPY
		return sys.ole_S_OK
	},
	DragLeave = proc "system" (_: ^sys.ole_IDropTarget) -> win.HRESULT {
		return sys.ole_S_OK
	},
	Drop = receiver_drop,
}

run_drop_window :: proc(folder: string, parent: u32) -> int {
	if !in_private_station() do return 9
	inbox = folder
	if !shell.ole_init() do return 4
	defer shell.ole_shutdown()
	window := create_quiet_window(RECEIVER_CLASS, proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	})
	target := sys.ole_IDropTarget {
		vtbl = &receiver_vtbl,
	}
	if window == nil || !sys.ole_succeeded(sys.ole_RegisterDragDrop(window, &target)) do return 5
	defer sys.ole_RevokeDragDrop(window)
	owner := win.OpenProcess(win.SYNCHRONIZE, false, parent)
	if owner == nil do return 6
	defer win.CloseHandle(owner)
	for win.MsgWaitForMultipleObjects(1, &owner, false, win.INFINITE, win.QS_ALLINPUT) != win.WAIT_OBJECT_0 {
		pump()
		if !win.IsWindow(window) do break
	}
	return 0
}

@(private = "file")
receiver_query :: proc "system" (this: ^win.IUnknown, iid: win.REFIID, out: ^rawptr) -> win.HRESULT {
	if iid^ == sys.ole_IID_IDropTarget || iid^ == win.IUnknown_UUID^ {
		out^ = this
		return sys.ole_S_OK
	}
	out^ = nil
	return sys.ole_E_NOINTERFACE
}

@(private = "file")
receiver_count :: proc "system" (_: ^win.IUnknown) -> win.ULONG {
	return 1
}

@(private = "file")
receiver_drop :: proc "system" (_: ^sys.ole_IDropTarget, data: ^sys.ole_IDataObject, _: u32, _: sys.ole_POINTL, effect: ^u32) -> win.HRESULT {
	context = main_context
	effect^ = sys.ole_DROPEFFECT_NONE
	etc := sys.ole_FORMATETC{cfFormat = win.CF_HDROP, dwAspect = sys.ole_DVASPECT_CONTENT, lindex = -1, tymed = sys.ole_TYMED_HGLOBAL}
	medium: sys.ole_STGMEDIUM
	if !sys.ole_succeeded(data->GetData(&etc, &medium)) do return sys.ole_S_OK
	defer sys.ole_ReleaseStgMedium(&medium)
	buffer: [1024]u16
	length := win.DragQueryFileW(win.HDROP(medium.hGlobal), 0, &buffer[0], len(buffer))
	path, _ := win.utf16_to_utf8(buffer[:length], context.temp_allocator)
	bytes, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return sys.ole_S_OK
	if os.write_entire_file(fmt.tprintf("%s/%s", inbox, filepath.base(path)), bytes) == nil do effect^ = sys.ole_DROPEFFECT_COPY
	return sys.ole_S_OK
}
