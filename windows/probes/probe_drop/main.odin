#+build windows
package main

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:image/png"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import win "core:sys/windows"

import app "../../src/app"
import shell "../../src/shell"
import sys "../../src/sys"

GIF := #load("../probe_paste/fixtures/cat jam.gif")
PNG := #load("../probe_paste/fixtures/sticker.png")
JPG := #load("../probe_paste/fixtures/photo.jpg")

WINDOW_ORIGIN :: [2]i32{-32000, -32000}
ALL_EFFECTS :: sys.ole_DROPEFFECT_COPY | sys.ole_DROPEFFECT_MOVE | sys.ole_DROPEFFECT_LINK

IID_IShellItem := win.GUID{0x43826D1E, 0xE718, 0x42EE, {0xBC, 0x55, 0xA1, 0xE2, 0x61, 0xC3, 0x7B, 0xFE}}
BHID_SFUIObject := win.GUID{0x3981E225, 0xF559, 0x11D3, {0x8E, 0x3A, 0x00, 0xC0, 0x4F, 0x68, 0x37, 0xD5}}
BHID_DataObject := win.GUID{0xB8C0BD9F, 0xED24, 0x455C, {0x83, 0xE6, 0xD5, 0x39, 0x0C, 0x4F, 0xE8, 0xC4}}

foreign import probe_shell32 "system:Shell32.lib"
foreign import probe_ole32 "system:Ole32.lib"

@(default_calling_convention = "system")
foreign probe_shell32 {
	SHParseDisplayName :: proc(name: win.LPCWSTR, bind: rawptr, pidl: ^rawptr, attributes_in: u32, attributes_out: ^u32) -> win.HRESULT ---
	SHCreateShellItemArrayFromIDLists :: proc(count: u32, pidls: [^]rawptr, array: ^^win.IShellItemArray) -> win.HRESULT ---
	ILFree :: proc(pidl: rawptr) ---
}

@(default_calling_convention = "system")
foreign probe_ole32 {
	CoMarshalInterface :: proc(stream: ^win.IStream, riid: ^win.GUID, unknown: rawptr, context_kind: u32, context_data: rawptr, flags: u32) -> win.HRESULT ---
	CoUnmarshalInterface :: proc(stream: ^win.IStream, riid: ^win.GUID, out: ^rawptr) -> win.HRESULT ---
}

Seen :: struct {
	phase: shell.Drop_Phase,
	pos:   [2]f32,
	kinds: shell.Drop_Kinds,
	items: [dynamic]shell.New_Item,
}

Drive_Result :: struct {
	enter_effect: u32,
	over_effect:  u32,
	drop_effect:  u32,
	events:       []Seen,
}

Virtual_File :: struct {
	name: string,
	size: int,
}

seen: [dynamic]Seen
main_context: runtime.Context
target: shell.Drop_Target
window: win.HWND
work_folder: string

main :: proc() {
	main_context = context
	args := os.args
	if len(args) >= 3 && args[1] == "--inside" {
		os.exit(run_inside(args[2]))
	}
	if len(args) >= 4 && args[1] == "--receiver" {
		os.exit(run_receiver(args[2], args[3]))
	}
	if len(args) >= 3 && args[1] == "--inside-app" {
		os.exit(run_app_inside(args[2]))
	}
	if len(args) >= 4 && args[1] == "--drop-window" {
		os.exit(run_drop_window(args[2], u32(strconv.parse_int(args[3]) or_else 0)))
	}
	if len(args) >= 2 && args[1] == "app" {
		os.exit(launch_private("--inside-app", 120_000))
	}
	os.exit(launch_private("--inside", 180_000))
}

run_inside :: proc(report_path: string) -> int {
	if !report_open(report_path) {
		return 2
	}
	station := station_name()
	if !in_private_station() {
		check(false, "private window station", "running in ", station, ", refusing to run")
		return report_close("probe_drop")
	}
	check(true, "private window station", station)
	check(shell.ole_init(), "OleInitialize on the UI thread")
	defer shell.ole_shutdown()

	temp, _ := os.temp_directory(context.temp_allocator)
	work_folder = fmt.aprintf(`%s\Kura Probe Drop %d`, strings.trim_right(temp, `\`), os.get_pid())
	os.make_directory_all(work_folder)
	defer os.remove_all(work_folder)

	window = create_quiet_window("KuraProbeDropTarget", proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	})
	check(window != nil, "drop target window created without activation")
	check(shell.drop_target_register(&target, window, record_event, nil), "RegisterDragDrop accepted the Odin IDropTarget")
	check(target.helper != nil, "IDropTargetHelper is ready to draw drag images over the window")

	test_drop_in()
	test_drag_out()
	test_drop_source()

	shell.drop_target_revoke(&target)
	win.DestroyWindow(window)
	return report_close("probe_drop")
}

record_event :: proc(user: rawptr, event: shell.Drop_Event) {
	items := make([dynamic]shell.New_Item, main_context.allocator)
	for item in event.items {
		append(&items, new_item_clone(item, main_context.allocator))
	}
	append(&seen, Seen{phase = event.phase, pos = event.pos, kinds = event.kinds, items = items})
}

new_item_clone :: proc(item: shell.New_Item, allocator: runtime.Allocator) -> (copied: shell.New_Item) {
	switch v in item {
	case shell.New_File:
		copied = shell.New_File{strings.clone(v.path, allocator)}
	case shell.New_Web:
		copied = shell.New_Web{strings.clone(v.url, allocator), slice.clone(v.fallback, allocator), strings.clone(v.fallback_name, allocator)}
	case shell.New_Data:
		copied = shell.New_Data{slice.clone(v.bytes, allocator), strings.clone(v.file_name, allocator)}
	}
	return
}

forget_events :: proc() {
	for &event in seen {
		shell.new_items_destroy(&event.items)
	}
	clear(&seen)
}

screen_point :: proc(client: [2]i32) -> sys.ole_POINTL {
	return {WINDOW_ORIGIN.x + client.x, WINDOW_ORIGIN.y + client.y}
}

drive :: proc(data: ^sys.ole_IDataObject, allowed: u32, leave := false) -> Drive_Result {
	forget_events()
	result: Drive_Result
	effect := allowed
	target.vtbl.DragEnter(&target.com, data, sys.ole_MK_LBUTTON, screen_point({100, 80}), &effect)
	result.enter_effect = effect
	effect = allowed
	target.vtbl.DragOver(&target.com, sys.ole_MK_LBUTTON, screen_point({100, 80}), &effect)
	effect = allowed
	target.vtbl.DragOver(&target.com, sys.ole_MK_LBUTTON, screen_point({140, 90}), &effect)
	result.over_effect = effect
	if leave {
		target.vtbl.DragLeave(&target.com)
	} else {
		effect = allowed
		target.vtbl.Drop(&target.com, data, 0, screen_point({150, 95}), &effect)
		result.drop_effect = effect
	}
	result.events = seen[:]
	return result
}

phases :: proc(events: []Seen) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for event in events {
		append(&names, fmt.tprintf("%v@%v,%v", event.phase, event.pos.x, event.pos.y))
	}
	return strings.join(names[:], " ", context.temp_allocator)
}

dropped_items :: proc(result: Drive_Result) -> []shell.New_Item {
	if len(result.events) == 0 || result.events[len(result.events) - 1].phase != .Drop {
		return nil
	}
	return result.events[len(result.events) - 1].items[:]
}

expect_drop :: proc(name: string, result: Drive_Result, kinds: shell.Drop_Kinds, effect: u32) {
	check(len(result.events) == 3 && result.events[0].kinds == kinds, name, "Enter reports ", result.events[0].kinds if len(result.events) > 0 else shell.Drop_Kinds{}, ", events ", phases(result.events))
	check(result.enter_effect == effect && result.over_effect == effect && result.drop_effect == effect, name, "effects ", result.enter_effect, "/", result.over_effect, "/", result.drop_effect, " (want ", effect, ")")
	check(phases(result.events) == "Enter@100,80 Over@140,90 Drop@150,95", name, "positions are in client pixels and a still DragOver sends nothing: ", phases(result.events))
}

test_drop_in :: proc() {
	first := fmt.tprintf(`%s\first.gif`, work_folder)
	second := fmt.tprintf(`%s\second photo.jpg`, work_folder)
	_ = os.write_entire_file(first, GIF)
	_ = os.write_entire_file(second, JPG)
	explorer, explorer_ok := shell_data_object({first, second})
	check(explorer_ok, "Explorer's own data object for two files was created")
	if explorer_ok {
		result := drive(explorer, ALL_EFFECTS)
		expect_drop("drop files from Explorer", result, {.Files}, sys.ole_DROPEFFECT_COPY)
		items := dropped_items(result)
		ok := len(items) == 2
		if ok {
			a, a_ok := items[0].(shell.New_File)
			b, b_ok := items[1].(shell.New_File)
			ok = a_ok && b_ok && a.path == first && b.path == second
		}
		check(ok, "drop files from Explorer", "items ", items)
		sys.ole_release(explorer)
	}

	browser := shell.data_object_create()
	put_descriptors(browser, {{"cat jam.gif", -1}})
	shell.data_object_put(browser, format("FileContents"), GIF, 0, true)
	shell.data_object_put(browser, format("UniformResourceLocatorW"), utf16z("https://media.example.com/cat%20jam.gif?w=480"))
	shell.data_object_put(browser, win.CF_UNICODETEXT, utf16z("https://media.example.com/cat%20jam.gif?w=480"))
	shell.data_object_put(browser, format("HTML Format"), transmute([]u8)string("Version:0.9\r\n<img src=\"https://media.example.com/cat%20jam.gif\">"))
	{
		result := drive(&browser.com, ALL_EFFECTS)
		expect_drop("drop an image dragged from a browser", result, {.Url, .Image}, sys.ole_DROPEFFECT_COPY)
		items := dropped_items(result)
		web, ok := only(items, shell.New_Web)
		check(ok && web.url == "https://media.example.com/cat%20jam.gif?w=480" && slice.equal(web.fallback, GIF) && web.fallback_name == "cat jam.gif", "drop an image dragged from a browser", "New_Web url ", web.url, ", fallback ", len(web.fallback), " bytes named ", web.fallback_name, ", label ", shell.new_item_label(web) if ok else "")
	}
	shell.data_object_release(browser)

	padded := make([]u8, len(PNG) + 64, context.temp_allocator)
	copy(padded, PNG)
	virtual := shell.data_object_create()
	put_descriptors(virtual, {{"sticker.png", len(PNG)}, {"readme.txt", 5}})
	shell.data_object_put(virtual, format("FileContents"), padded, 0)
	shell.data_object_put(virtual, format("FileContents"), transmute([]u8)string("hello"), 1)
	{
		result := drive(&virtual.com, sys.ole_DROPEFFECT_COPY)
		expect_drop("drop a virtual image file sized by its descriptor", result, {.Image}, sys.ole_DROPEFFECT_COPY)
		items := dropped_items(result)
		data, ok := only(items, shell.New_Data)
		check(ok && slice.equal(data.bytes, PNG) && data.file_name == "sticker.png", "drop a virtual image file sized by its descriptor", len(data.bytes), " bytes named ", data.file_name, ", the text file skipped")
	}
	shell.data_object_release(virtual)

	sticker, _ := decode_png(PNG)
	dib := shell.data_object_create()
	shell.data_object_put(dib, win.CF_DIBV5, shell.bitmap_to_dibv5(bgra_of(sticker), context.temp_allocator))
	{
		result := drive(&dib.com, sys.ole_DROPEFFECT_COPY | sys.ole_DROPEFFECT_MOVE)
		expect_drop("drop a bitmap from an image editor", result, {.Image}, sys.ole_DROPEFFECT_COPY)
		items := dropped_items(result)
		data, ok := only(items, shell.New_Data)
		got, decoded := decode_png(data.bytes)
		same := decoded && got.width == sticker.width && slice.equal(got.pixels, sticker.pixels)
		check(ok && same, "drop a bitmap from an image editor", "PNG of ", len(data.bytes), " bytes, pixels equal the fixture: ", same)
	}
	shell.data_object_release(dib)

	png_only := shell.data_object_create()
	shell.data_object_put(png_only, format("PNG"), PNG)
	{
		result := drive(&png_only.com, sys.ole_DROPEFFECT_COPY)
		items := dropped_items(result)
		data, ok := only(items, shell.New_Data)
		check(ok && slice.equal(data.bytes, PNG), "drop PNG data", len(data.bytes), " bytes, label ", shell.new_item_label(data) if ok else "")
	}
	shell.data_object_release(png_only)

	link := shell.data_object_create()
	shell.data_object_put(link, win.CF_UNICODETEXT, utf16z("https://example.com/dance.webp"))
	{
		result := drive(&link.com, sys.ole_DROPEFFECT_LINK)
		expect_drop("drop a link whose source only allows linking", result, {.Url}, sys.ole_DROPEFFECT_LINK)
		items := dropped_items(result)
		web, ok := only(items, shell.New_Web)
		check(ok && web.url == "https://example.com/dance.webp" && web.fallback == nil, "drop a link whose source only allows linking", web.url, ", label ", shell.new_item_label(web) if ok else "")
	}
	shell.data_object_release(link)

	text := shell.data_object_create()
	shell.data_object_put(text, win.CF_UNICODETEXT, utf16z("just some words"))
	{
		result := drive(&text.com, ALL_EFFECTS)
		check(len(result.events) == 0 && result.enter_effect == 0 && result.drop_effect == 0, "plain text is refused with no highlight", "effects ", result.enter_effect, "/", result.drop_effect, ", events ", phases(result.events))
	}
	shell.data_object_release(text)

	if moving, ok := shell_data_object({first}); ok {
		result := drive(moving, sys.ole_DROPEFFECT_MOVE)
		check(len(result.events) == 0 && result.enter_effect == 0 && result.drop_effect == 0 && os.exists(first), "a source that only allows moving is refused, so user files are never moved", "effects ", result.enter_effect, "/", result.drop_effect)
		sys.ole_release(moving)
	}

	pass_by := shell.data_object_create()
	shell.data_object_put(pass_by, format("PNG"), PNG)
	{
		result := drive(&pass_by.com, sys.ole_DROPEFFECT_COPY, true)
		check(phases(result.events) == "Enter@100,80 Over@140,90 Leave@140,90", "dragging across and out ends with Leave", phases(result.events))
	}
	shell.data_object_release(pass_by)
	forget_events()
}

test_drag_out :: proc() {
	folder := fmt.tprintf(`%s\library`, work_folder)
	path := fmt.tprintf(`%s\cat jam.gif`, folder)
	beside := fmt.tprintf(`%s\sticker.png`, folder)
	os.make_directory_all(folder)
	check(os.write_entire_file(path, GIF) == nil && os.write_entire_file(beside, PNG) == nil, "drag out starts from the library's own files", path)
	defer {
		entries, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
		check(len(entries) == 2 && os.exists(beside), "drag out leaves the library's files where they are", len(entries), " entries")
	}

	sticker_bitmap, _ := shell.bitmap_decode(PNG, context.temp_allocator)
	data := shell.drag_data_object({path}, shell.Drag_Image{bitmap = sticker_bitmap, anchor = {32, 24}})
	defer shell.data_object_release(data)
	names := format_names(&data.com)
	check(slice.contains(names, "CF_HDROP") && slice.contains(names, "Preferred DropEffect"), "drag data object offers the file", names)
	check(slice.contains(names, "DragImageBits"), "IDragSourceHelper stored the drag image through our SetData", names)

	items := shell.read_data_object(&data.com)
	file, ok := only(items[:], shell.New_File)
	check(ok && file.path == path && shell.new_item_label(file) == "cat jam.gif", "drag data object reads back as the file", items[:])
	shell.new_items_destroy(&items)

	{
		on_disk, _ := os.read_entire_file(path, context.temp_allocator)
		check(slice.equal(on_disk, GIF), "the dragged file holds the image", path)
		result := drive(&data.com, sys.ole_DROPEFFECT_COPY)
		check(result.enter_effect == sys.ole_DROPEFFECT_NONE && result.drop_effect == sys.ole_DROPEFFECT_NONE && len(result.events) == 0, "Kura's own window refuses its own drag", "effects ", result.enter_effect, "/", result.drop_effect, ", events ", phases(result.events))
		forget_events()
	}

	receiver_out := fmt.tprintf(`%s\receiver.txt`, work_folder)
	marshal_file := fmt.tprintf(`%s\marshal.bin`, work_folder)
	if marshal_to_file(&data.com, marshal_file) {
		code, finished := run_child_pumping(fmt.tprintf(`--receiver "%s" "%s"`, marshal_file, receiver_out), 30_000)
		text, _ := os.read_entire_file(receiver_out, context.temp_allocator)
		lines := key_lines(string(text))
		check(finished && code == 0 && lines["item"] == fmt.tprintf("file %s", path) && lines["hdrop"] == path, "another process reads the drag data object through COM", "exit ", code, ", ", lines)
	} else {
		check(false, "another process reads the drag data object through COM", "CoMarshalInterface failed")
	}

	explorer_folder := fmt.tprintf(`%s\explorer drop target`, work_folder)
	os.make_directory_all(explorer_folder)
	effect, dropped := explorer_drop(&data.com, explorer_folder)
	copied := fmt.tprintf(`%s\cat jam.gif`, explorer_folder)
	Wait :: struct {
		path: string,
	}
	wait := Wait{copied}
	arrived := dropped && pump_until(proc(user: rawptr) -> bool {
			bytes, err := os.read_entire_file((cast(^Wait)user).path, context.temp_allocator)
			return err == nil && slice.equal(bytes, GIF)
		}, &wait, 15_000)
	check(arrived && os.exists(path), "Explorer's folder drop target copies the dragged file", "effect ", effect, ", ", copied)
}

test_drop_source :: proc() {
	data := shell.data_object_create()
	defer shell.data_object_release(data)
	source: shell.Drop_Source
	owner := new(app.App)
	defer free(owner)
	shell.drag_source_init(&source, data, app.drag_decide, owner)
	query :: proc(source: ^shell.Drop_Source, escape: bool, keys: u32) -> win.HRESULT {
		return source.vtbl.QueryContinueDrag(&source.com, win.BOOL(escape), keys)
	}
	check(query(&source, true, sys.ole_MK_LBUTTON) == sys.ole_DRAGDROP_S_CANCEL, "drag source: Escape cancels")
	check(query(&source, false, sys.ole_MK_LBUTTON) == sys.ole_S_OK, "drag source: holding the button keeps dragging")
	check(query(&source, false, 0) == sys.ole_DRAGDROP_S_DROP, "drag source: releasing the button drops")
	check(query(&source, false, sys.ole_MK_LBUTTON | sys.ole_MK_RBUTTON) == sys.ole_DRAGDROP_S_CANCEL, "drag source: pressing a second button cancels")
	check(source.vtbl.GiveFeedback(&source.com, sys.ole_DROPEFFECT_COPY) == sys.ole_DRAGDROP_S_USEDEFAULTCURSORS, "drag source: default cursors without a layered drag image")
	one := u32le(1)
	shell.data_object_put(data, format("IsShowingLayered"), mem.ptr_to_bytes(&one))
	check(source.vtbl.GiveFeedback(&source.com, sys.ole_DROPEFFECT_COPY) == sys.ole_S_OK, "drag source: arrow cursor while the shell shows a layered drag image")
	scripted: shell.Drop_Source
	shell.drag_source_init(&scripted, data, proc(user: rawptr, escape: bool, keys: u32) -> shell.Drag_Step {
		return .Drop
	}, nil)
	check(query(&scripted, false, sys.ole_MK_LBUTTON) == sys.ole_DRAGDROP_S_DROP, "drag source: a harness can script the drop")
}

run_receiver :: proc(marshal_file: string, out: string) -> int {
	if !in_private_station() {
		return 9
	}
	if !shell.ole_init() {
		return 4
	}
	defer shell.ole_shutdown()
	marshaled, err := os.read_entire_file(marshal_file, context.temp_allocator)
	if err != nil {
		return 5
	}
	stream := sys.ole_SHCreateMemStream(raw_data(marshaled), u32(len(marshaled)))
	defer sys.ole_release(stream)
	data: ^sys.ole_IDataObject
	if !sys.ole_succeeded(CoUnmarshalInterface(stream, &sys.ole_IID_IDataObject, cast(^rawptr)&data)) {
		return 6
	}
	defer sys.ole_release(data)
	b := strings.builder_make(context.temp_allocator)
	items := shell.read_data_object(data)
	for item in items {
		if file, ok := item.(shell.New_File); ok {
			fmt.sbprintf(&b, "item=file %s\n", file.path)
		}
	}
	etc := sys.ole_FORMATETC{cfFormat = win.CF_HDROP, dwAspect = sys.ole_DVASPECT_CONTENT, lindex = -1, tymed = sys.ole_TYMED_HGLOBAL}
	medium: sys.ole_STGMEDIUM
	if sys.ole_succeeded(data->GetData(&etc, &medium)) {
		buffer: [1024]u16
		length := win.DragQueryFileW(win.HDROP(medium.hGlobal), 0, &buffer[0], len(buffer))
		path, _ := win.utf16_to_utf8(buffer[:length], context.temp_allocator)
		fmt.sbprintf(&b, "hdrop=%s\n", path)
		sys.ole_ReleaseStgMedium(&medium)
	}
	return 0 if os.write_entire_file(out, transmute([]u8)strings.to_string(b)) == nil else 7
}

marshal_to_file :: proc(data: ^sys.ole_IDataObject, path: string) -> bool {
	stream: ^win.IStream
	if !sys.ole_succeeded(sys.ole_CreateStreamOnHGlobal(nil, true, &stream)) {
		return false
	}
	defer sys.ole_release(stream)
	if !sys.ole_succeeded(CoMarshalInterface(stream, &sys.ole_IID_IDataObject, data, 0, nil, 0)) {
		return false
	}
	stat: win.STATSTG
	stream->Stat(&stat, 1)
	memory: win.HGLOBAL
	sys.ole_GetHGlobalFromStream(stream, &memory)
	source := cast([^]u8)win.GlobalLock(memory)
	defer win.GlobalUnlock(memory)
	return os.write_entire_file(path, source[:int(stat.cbSize)]) == nil
}

explorer_drop :: proc(data: ^sys.ole_IDataObject, folder: string) -> (effect: u32, ok: bool) {
	item: ^win.IShellItem
	if !sys.ole_succeeded(win.SHCreateItemFromParsingName(win.utf8_to_wstring(folder), nil, &IID_IShellItem, cast(^rawptr)&item)) {
		return
	}
	defer sys.ole_release(item)
	drop: ^sys.ole_IDropTarget
	if !sys.ole_succeeded(item->BindToHandler(nil, BHID_SFUIObject, &sys.ole_IID_IDropTarget, cast(^rawptr)&drop)) {
		return
	}
	defer sys.ole_release(drop)
	point := screen_point({100, 80})
	effect = sys.ole_DROPEFFECT_COPY
	drop->DragEnter(data, sys.ole_MK_LBUTTON, point, &effect)
	effect = sys.ole_DROPEFFECT_COPY
	drop->DragOver(sys.ole_MK_LBUTTON, point, &effect)
	if effect == sys.ole_DROPEFFECT_NONE {
		drop->DragLeave()
		return
	}
	effect = sys.ole_DROPEFFECT_COPY
	ok = sys.ole_succeeded(drop->Drop(data, 0, point, &effect))
	return
}

shell_data_object :: proc(paths: []string) -> (^sys.ole_IDataObject, bool) {
	pidls := make([]rawptr, len(paths), context.temp_allocator)
	defer for pidl in pidls {
		if pidl != nil {
			ILFree(pidl)
		}
	}
	for path, i in paths {
		if !sys.ole_succeeded(SHParseDisplayName(win.utf8_to_wstring(path), nil, &pidls[i], 0, nil)) {
			return nil, false
		}
	}
	array: ^win.IShellItemArray
	if !sys.ole_succeeded(SHCreateShellItemArrayFromIDLists(u32(len(pidls)), raw_data(pidls), &array)) {
		return nil, false
	}
	defer sys.ole_release(array)
	data: ^sys.ole_IDataObject
	if !sys.ole_succeeded(array->BindToHandler(nil, BHID_DataObject, &sys.ole_IID_IDataObject, cast(^rawptr)&data)) {
		return nil, false
	}
	return data, true
}

format_names :: proc(data: ^sys.ole_IDataObject) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	formats: ^sys.ole_IEnumFORMATETC
	if !sys.ole_succeeded(data->EnumFormatEtc(1, &formats)) || formats == nil {
		return names[:]
	}
	defer sys.ole_release(formats)
	entry: [1]sys.ole_FORMATETC
	fetched: u32
	for formats->Next(1, &entry[0], &fetched) == sys.ole_S_OK && fetched == 1 {
		append(&names, format_name(u32(entry[0].cfFormat)))
	}
	return names[:]
}

put_descriptors :: proc(object: ^shell.Data_Object, files: []Virtual_File) {
	out := make([]u8, 4 + len(files) * size_of(sys.ole_FILEDESCRIPTORW), context.temp_allocator)
	(cast(^u32le)raw_data(out))^ = u32le(len(files))
	for file, i in files {
		descriptor := cast(^sys.ole_FILEDESCRIPTORW)&out[4 + i * size_of(sys.ole_FILEDESCRIPTORW)]
		if file.size >= 0 {
			descriptor.dwFlags = sys.ole_FD_FILESIZE
			descriptor.nFileSizeLow = u32(file.size)
		}
		copy(descriptor.cFileName[:], win.utf8_to_utf16(file.name, context.temp_allocator))
	}
	shell.data_object_put(object, format("FileGroupDescriptorW"), out)
}

only :: proc(items: []shell.New_Item, $T: typeid) -> (value: T, ok: bool) {
	if len(items) != 1 {
		return
	}
	value, ok = items[0].(T)
	return
}

Rgba :: struct {
	pixels: []u8,
	width:  int,
	height: int,
}

decode_png :: proc(data: []u8) -> (Rgba, bool) {
	image, err := png.load_from_bytes(data, {.alpha_add_if_missing}, context.temp_allocator)
	if err != nil || image.channels != 4 || image.depth != 8 {
		return {}, false
	}
	return Rgba{pixels = bytes.buffer_to_bytes(&image.pixels), width = image.width, height = image.height}, true
}

bgra_of :: proc(image: Rgba) -> shell.Bitmap {
	pixels := make([]u8, len(image.pixels), context.temp_allocator)
	for i := 0; i < len(pixels); i += 4 {
		pixels[i + 0] = image.pixels[i + 2]
		pixels[i + 1] = image.pixels[i + 1]
		pixels[i + 2] = image.pixels[i + 0]
		pixels[i + 3] = image.pixels[i + 3]
	}
	return shell.Bitmap{pixels = pixels, width = image.width, height = image.height}
}

utf16z :: proc(text: string) -> []u8 {
	units := win.utf8_to_utf16(text, context.temp_allocator)
	out := make([]u8, (len(units) + 1) * 2, context.temp_allocator)
	copy(out, mem.slice_to_bytes(units))
	return out
}

format :: proc(name: string) -> u32 {
	return win.RegisterClipboardFormatW(win.utf8_to_wstring(name, context.temp_allocator))
}

format_name :: proc(id: u32) -> string {
	switch id {
	case win.CF_UNICODETEXT:
		return "CF_UNICODETEXT"
	case win.CF_HDROP:
		return "CF_HDROP"
	case win.CF_DIB:
		return "CF_DIB"
	case win.CF_DIBV5:
		return "CF_DIBV5"
	}
	name: [256]u16
	length := win.GetClipboardFormatNameW(id, &name[0], len(name))
	if length <= 0 {
		return fmt.tprintf("#%d", id)
	}
	text, _ := win.utf16_to_utf8(name[:length], context.temp_allocator)
	return text
}
