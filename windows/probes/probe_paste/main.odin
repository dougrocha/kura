#+build windows
package main

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:hash"
import "core:image/png"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import win "core:sys/windows"

import shell "../../src/shell"
import sys "../../src/sys"

GIF := #load("fixtures/cat jam.gif")
PNG := #load("fixtures/sticker.png")
JPG := #load("fixtures/photo.jpg")
WEBP := #load("fixtures/wave.webp")

PROBE_FOLDER :: "Kura Clipboard Probe"
CMIC_MASK_FLAG_NO_UI :: 0x00000400

POINTS := [3][2]int{{10, 10}, {32, 24}, {45, 24}}

IID_IContextMenu := win.GUID{0x000214E4, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
IID_IShellItem := win.GUID{0x43826D1E, 0xE718, 0x42EE, {0xBC, 0x55, 0xA1, 0xE2, 0x61, 0xC3, 0x7B, 0xFE}}
BHID_SFUIObject := win.GUID{0x3981E225, 0xF559, 0x11D3, {0x8E, 0x3A, 0x00, 0xC0, 0x4F, 0x68, 0x37, 0xD5}}

IContextMenu :: struct {
	using vtbl: ^IContextMenu_Vtbl,
}

IContextMenu_Vtbl :: struct {
	using iunknown:   win.IUnknown_VTable,
	QueryContextMenu: proc "system" (this: ^IContextMenu, menu: win.HMENU, index: u32, first: u32, last: u32, flags: u32) -> win.HRESULT,
	InvokeCommand:    proc "system" (this: ^IContextMenu, info: ^CMINVOKECOMMANDINFO) -> win.HRESULT,
	GetCommandString: rawptr,
}

CMINVOKECOMMANDINFO :: struct {
	cbSize:       u32,
	fMask:        u32,
	hwnd:         win.HWND,
	lpVerb:       cstring,
	lpParameters: cstring,
	lpDirectory:  cstring,
	nShow:        i32,
	dwHotKey:     u32,
	hIcon:        win.HANDLE,
}

GDI_BITMAP :: struct {
	bmType:       i32,
	bmWidth:      i32,
	bmHeight:     i32,
	bmWidthBytes: i32,
	bmPlanes:     u16,
	bmBitsPixel:  u16,
	bmBits:       rawptr,
}

Rgba :: struct {
	pixels: []u8,
	width:  int,
	height: int,
}

Paste_State :: struct {
	window: win.HWND,
	count:  int,
	items:  [dynamic]shell.New_Item,
	ok:     bool,
	via:    string,
}

paste: Paste_State
main_context: runtime.Context
clip: shell.Clipboard
work_folder: string

main :: proc() {
	main_context = context
	args := os.args
	if len(args) >= 3 && args[1] == "--inside" {
		os.exit(run_inside(args[2]))
	}
	if len(args) >= 4 && args[1] == "--consumer" {
		os.exit(run_consumer(args[2], args[3]))
	}
	os.exit(launch_private("--inside", 60_000))
}

run_inside :: proc(report_path: string) -> int {
	if !report_open(report_path) {
		return 2
	}
	station := station_name()
	if !in_private_station() {
		check(false, "private window station", "running in ", station, ", refusing to touch this clipboard")
		return report_close("probe_paste")
	}
	check(true, "private window station", station)
	check(shell.ole_init(), "OleInitialize on the UI thread")
	defer shell.ole_shutdown()

	temp, _ := os.temp_directory(context.temp_allocator)
	work_folder = fmt.aprintf(`%s\Kura Probe %d`, strings.trim_right(temp, `\`), os.get_pid())
	os.make_directory_all(work_folder)
	defer os.remove_all(work_folder)

	clip.folder_name = PROBE_FOLDER
	check(shell.clipboard_init(&clip), "clipboard owner window created")
	check(shell.CLIPBOARD_FOLDER == "Kura Clipboard", "copies go to %TEMP%\\", shell.CLIPBOARD_FOLDER)
	probe_folder := fmt.aprintf(`%s\%s`, strings.trim_right(temp, `\`), PROBE_FOLDER)
	defer os.remove_all(probe_folder)

	paste.window = create_quiet_window("KuraProbePasteTarget", paste_window_proc)
	check(paste.window != nil, "paste target window created without activation")

	test_names()
	test_copy_out()
	test_explorer_paste()
	test_paste_in()
	test_snapshot_restore()
	test_render_at_exit()
	test_offers_as_data_object()

	clear_clipboard()
	shell.clipboard_shutdown(&clip)
	win.DestroyWindow(paste.window)
	return report_close("probe_paste")
}

test_names :: proc() {
	Case :: struct {
		name: string,
		kind: shell.Image_Kind,
		want: string,
	}
	long := strings.repeat("a", 300, context.temp_allocator)
	emoji := strings.repeat("\U0001F408", 120, context.temp_allocator)
	cases := []Case {
		{"cat jam", .Gif, "cat jam.gif"},
		{"cat jam.gif", .Gif, "cat jam.gif"},
		{"Photo.JPEG", .Jpeg, "Photo.jpg"},
		{"photo.jpg", .Jpeg, "photo.jpg"},
		{"sticker: v2/final", .Png, "sticker- v2-final.png"},
		{"what?<is>|this*", .Webp, "what--is--this-.webp"},
		{"tab\there", .Png, "tab-here.png"},
		{"  spaced out. . ", .Png, "spaced out.png"},
		{"CON", .Png, "_CON.png"},
		{"com7", .Gif, "_com7.gif"},
		{"nul.backup", .Png, "_nul.backup.png"},
		{"console", .Png, "console.png"},
		{"", .Png, "image.png"},
		{"...", .Gif, "image.gif"},
		{"/", .Gif, "-.gif"},
		{"mystery", .Unknown, "mystery.img"},
		{long, .Png, strings.concatenate({strings.repeat("a", 200, context.temp_allocator), ".png"}, context.temp_allocator)},
		{emoji, .Gif, strings.concatenate({strings.repeat("\U0001F408", 100, context.temp_allocator), ".gif"}, context.temp_allocator)},
	}
	failures := 0
	for c in cases {
		got := shell.file_name_for(c.name, c.kind, allocator = context.temp_allocator)
		if got != c.want {
			failures += 1
			note("  file_name_for(", c.name, ", ", c.kind, ") = ", got, ", want ", c.want)
		}
	}
	check(failures == 0, "copied file names are safe and keep the image's name", len(cases) - failures, " of ", len(cases), " cases")
	tight := shell.file_name_for(long, .Png, 40, context.temp_allocator)
	check(len(tight) == 40 && strings.has_suffix(tight, ".png"), "a deep temp folder shortens the name to keep the path under MAX_PATH", len(tight), " characters")

	kinds := [4]shell.Image_Kind{shell.image_kind(GIF), shell.image_kind(PNG), shell.image_kind(JPG), shell.image_kind(WEBP)}
	check(kinds == {.Gif, .Png, .Jpeg, .Webp} && shell.image_kind(transmute([]u8)string("GIF8")) == .Unknown, "image kinds come from the bytes", kinds)
	padded := make([]u8, len(PNG) + 100, context.temp_allocator)
	copy(padded, PNG)
	check(shell.png_length(padded) == len(PNG) && shell.png_length(PNG[:len(PNG) - 4]) == len(PNG) - 4 && shell.png_length(GIF) == len(GIF), "PNG length ends at IEND", shell.png_length(padded))
}

test_copy_out :: proc() {
	Copy_Case :: struct {
		name:   string,
		data:   []u8,
		file:   string,
		kind:   shell.Image_Kind,
		width:  int,
		height: int,
	}
	cases := []Copy_Case {
		{"cat jam", GIF, "cat jam.gif", .Gif, 48, 32},
		{"sticker: v2/final", PNG, "sticker- v2-final.png", .Png, 64, 48},
		{"photo.jpeg", JPG, "photo.jpg", .Jpeg, 80, 60},
		{"wave", WEBP, "wave.webp", .Webp, 40, 40},
	}
	sticker, sticker_ok := decode_png(PNG)
	check(sticker_ok && sticker.width == 64 && sticker.height == 48, "fixture sticker.png decodes with core:image/png")
	for c in cases {
		label := fmt.tprintf("copy %s", c.file)
		path, err := shell.clipboard_write_image(&clip, c.data, c.name, context.temp_allocator)
		check(err == .None, label, "clipboard_write_image returned ", err)
		if err != .None {
			continue
		}
		folder := path[:strings.last_index_byte(path, '\\')]
		check(strings.has_suffix(folder, `\` + PROBE_FOLDER) && strings.has_suffix(path, fmt.tprintf(`\%s`, c.file)), label, "file named after the image: ", path)
		entries, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
		names := make([dynamic]string, context.temp_allocator)
		for entry in entries {
			append(&names, entry.name)
		}
		check(len(entries) == 1 && entries[0].name == c.file, label, "folder wiped to the one new file: ", names[:])
		on_disk, _ := os.read_entire_file(path, context.temp_allocator)
		check(slice.equal(on_disk, c.data), label, "file bytes equal the image (", len(on_disk), " bytes)")

		dump := consumer_dump()
		note("  another process sees formats: ", dump["formats"])
		check(dump["hdrop"] == path && dump["hdrop_count"] == "1", label, "CF_HDROP lists the file: ", dump["hdrop"])
		check(dump["effect"] == "1", label, "Preferred DropEffect is DROPEFFECT_COPY: ", dump["effect"])
		size := fmt.tprintf("%d %d", c.width, c.height)
		switch c.kind {
		case .Png:
			check(dump["png"] == fingerprint(c.data), label, "PNG format holds the exact file: ", dump["png"])
			check(dump["dibv5"] == fmt.tprintf("%s 32 3", size), label, "CF_DIBV5 rendered on demand: ", dump["dibv5"])
			check(dump["dib"] == fmt.tprintf("%s 32", size) || strings.has_prefix(dump["dib"], size), label, "CF_DIB synthesized: ", dump["dib"])
			check(dump["bitmap"] == size, label, "CF_BITMAP synthesized: ", dump["bitmap"])
			for point, i in POINTS {
				at := (point.y * sticker.width + point.x) * 4
				want := fmt.tprintf("%d,%d,%d", sticker.pixels[at + 2], sticker.pixels[at + 1], sticker.pixels[at + 0])
				key := fmt.tprintf("dib_px_%d", i)
				check(dump[key] == want, label, "synthesized CF_DIB pixel ", point, " is ", dump[key], " (want ", want, ")")
			}
			for point, i in POINTS {
				at := (point.y * sticker.width + point.x) * 4
				want := fmt.tprintf("%d,%d,%d,%d", sticker.pixels[at + 2], sticker.pixels[at + 1], sticker.pixels[at + 0], sticker.pixels[at + 3])
				key := fmt.tprintf("dibv5_px_%d", i)
				check(dump[key] == want, label, "CF_DIBV5 pixel ", point, " is ", dump[key], " (want ", want, ")")
			}
		case .Jpeg:
			check(dump["jfif"] == fingerprint(c.data), label, "JFIF format holds the exact file: ", dump["jfif"])
			check(dump["dibv5"] == fmt.tprintf("%s 32 3", size), label, "CF_DIBV5 rendered on demand: ", dump["dibv5"])
			check(dump["bitmap"] == size, label, "CF_BITMAP synthesized: ", dump["bitmap"])
		case .Gif, .Webp, .Unknown:
			check(dump["png"] == "" && dump["dibv5"] == "" && dump["dib"] == "" && dump["bitmap"] == "", label, "no bitmap formats, so pasting keeps the animation: ", dump["formats"])
		}
	}
}

test_explorer_paste :: proc() {
	path, err := shell.clipboard_write_image(&clip, PNG, "sticker for explorer", context.temp_allocator)
	if err != .None {
		check(false, "explorer paste", "copy failed: ", err)
		return
	}
	target := fmt.tprintf(`%s\explorer paste target`, work_folder)
	os.make_directory_all(target)
	invoked := explorer_paste(target)
	check(invoked, "explorer paste", "shell Paste verb invoked on a folder")
	pasted := fmt.tprintf(`%s\sticker for explorer.png`, target)
	Wait :: struct {
		path: string,
	}
	wait := Wait{pasted}
	arrived := pump_until(proc(user: rawptr) -> bool {
			w := cast(^Wait)user
			data, err := os.read_entire_file(w.path, context.temp_allocator)
			return err == nil && slice.equal(data, PNG)
		}, &wait, 15_000)
	check(arrived, "explorer paste", "Explorer's paste copied the file into the folder: ", pasted)
	check(os.exists(path), "explorer paste", "the copy left the clipboard file in place (copy, not move)")
}

explorer_paste :: proc(folder: string) -> bool {
	item: ^win.IShellItem
	if !sys.ole_succeeded(win.SHCreateItemFromParsingName(win.utf8_to_wstring(folder), nil, &IID_IShellItem, cast(^rawptr)&item)) {
		return false
	}
	defer sys.ole_release(item)
	menu: ^IContextMenu
	if !sys.ole_succeeded(item->BindToHandler(nil, BHID_SFUIObject, &IID_IContextMenu, cast(^rawptr)&menu)) {
		return false
	}
	defer sys.ole_release(menu)
	popup := win.CreatePopupMenu()
	defer win.DestroyMenu(popup)
	menu->QueryContextMenu(popup, 0, 1, 0x7FFF, 0)
	info := CMINVOKECOMMANDINFO {
		cbSize = size_of(CMINVOKECOMMANDINFO),
		fMask  = CMIC_MASK_FLAG_NO_UI,
		hwnd   = paste.window,
		lpVerb = "paste",
		nShow  = win.SW_SHOWNOACTIVATE,
	}
	return sys.ole_succeeded(menu->InvokeCommand(&info))
}

test_paste_in :: proc() {
	first := fmt.tprintf(`%s\first.gif`, work_folder)
	second := fmt.tprintf(`%s\second photo.jpg`, work_folder)
	_ = os.write_entire_file(first, GIF)
	_ = os.write_entire_file(second, JPG)
	effect := u32(1)
	put_foreign({win.CF_HDROP, shell.hdrop_bytes({first, second}, context.temp_allocator)}, {format("Preferred DropEffect"), mem.ptr_to_bytes(&effect)})
	expect_paste("paste files (CF_HDROP)", proc(items: []shell.New_Item) -> (bool, string) {
		first := fmt.tprintf(`%s\first.gif`, work_folder)
		second := fmt.tprintf(`%s\second photo.jpg`, work_folder)
		if len(items) != 2 {
			return false, fmt.tprint(items)
		}
		a, a_ok := items[0].(shell.New_File)
		b, b_ok := items[1].(shell.New_File)
		return a_ok && b_ok && a.path == first && b.path == second, fmt.tprint(items)
	})

	padded := make([]u8, len(PNG) + 37, context.temp_allocator)
	copy(padded, PNG)
	put_foreign({format("PNG"), padded})
	expect_paste("paste PNG data with trailing slack", proc(items: []shell.New_Item) -> (bool, string) {
		if len(items) != 1 {
			return false, fmt.tprint(len(items), " items")
		}
		data, ok := items[0].(shell.New_Data)
		return ok && slice.equal(data.bytes, PNG) && data.file_name == "", fmt.tprintf("%d bytes, name %q", len(data.bytes), data.file_name)
	})

	sticker, _ := decode_png(PNG)
	put_foreign({win.CF_DIBV5, shell.bitmap_to_dibv5(bgra_of(sticker), context.temp_allocator)})
	expect_paste("paste CF_DIBV5 with alpha", proc(items: []shell.New_Item) -> (bool, string) {
		return pasted_png_matches(items, true)
	})

	put_foreign({win.CF_DIB, dib24_of(sticker)})
	expect_paste("paste 24-bit CF_DIB", proc(items: []shell.New_Item) -> (bool, string) {
		return pasted_png_matches(items, false)
	})

	put_foreign_bitmap(sticker)
	expect_paste("paste CF_BITMAP only, like Print Screen", proc(items: []shell.New_Item) -> (bool, string) {
		return pasted_png_matches(items, false)
	})

	browser := shell.data_object_create()
	data_object_put_descriptors(browser, {{"cat jam.gif", len(GIF)}, {"notes.txt", -1}})
	shell.data_object_put(browser, format("FileContents"), GIF, 0, true)
	shell.data_object_put(browser, format("FileContents"), transmute([]u8)string("hello"), 1)
	shell.data_object_put(browser, format("UniformResourceLocatorW"), utf16z("https://example.com/cat-jam.gif"))
	ole_set_clipboard(browser)
	expect_paste("paste a copied web image (URL plus virtual file)", proc(items: []shell.New_Item) -> (bool, string) {
		if len(items) != 1 {
			return false, fmt.tprint(len(items), " items")
		}
		web, ok := items[0].(shell.New_Web)
		return ok && web.url == "https://example.com/cat-jam.gif" && slice.equal(web.fallback, GIF) && web.fallback_name == "cat jam.gif", fmt.tprintf("url %q, fallback %d bytes named %q", web.url, len(web.fallback), web.fallback_name)
	})
	shell.data_object_release(browser)

	outlook := shell.data_object_create()
	data_object_put_descriptors(outlook, {{"a.png", len(PNG)}, {"b.webp", -1}})
	shell.data_object_put(outlook, format("FileContents"), padded, 0)
	shell.data_object_put(outlook, format("FileContents"), WEBP, 1, true)
	ole_set_clipboard(outlook)
	expect_paste("paste two virtual files", proc(items: []shell.New_Item) -> (bool, string) {
		if len(items) != 2 {
			return false, fmt.tprint(len(items), " items")
		}
		a, a_ok := items[0].(shell.New_Data)
		b, b_ok := items[1].(shell.New_Data)
		return a_ok && b_ok && a.file_name == "a.png" && slice.equal(a.bytes, PNG) && b.file_name == "b.webp" && slice.equal(b.bytes, WEBP), fmt.tprintf("%q %d bytes, %q %d bytes", a.file_name, len(a.bytes), b.file_name, len(b.bytes))
	})
	shell.data_object_release(outlook)

	put_foreign({win.CF_UNICODETEXT, utf16z("  https://example.com/meme.webp \r\n")})
	expect_paste("paste a URL as text", proc(items: []shell.New_Item) -> (bool, string) {
		if len(items) != 1 {
			return false, fmt.tprint(len(items), " items")
		}
		web, ok := items[0].(shell.New_Web)
		return ok && web.url == "https://example.com/meme.webp" && web.fallback == nil, fmt.tprintf("%q", web.url)
	})

	put_foreign({win.CF_UNICODETEXT, utf16z("hello there")})
	expect_paste("paste plain text adds nothing", proc(items: []shell.New_Item) -> (bool, string) {
		return len(items) == 0, fmt.tprint(len(items), " items")
	})

	path, _ := shell.clipboard_write_image(&clip, GIF, "cat jam", context.temp_allocator)
	pasted_path = path
	expect_paste("paste Kura's own copy through WM_PASTE", proc(items: []shell.New_Item) -> (bool, string) {
		if len(items) != 1 {
			return false, fmt.tprint(len(items), " items")
		}
		file, ok := items[0].(shell.New_File)
		return ok && file.path == pasted_path, fmt.tprint(items)
	}, true)
}

pasted_path: string

expect_paste :: proc(name: string, verify: proc(items: []shell.New_Item) -> (bool, string), through_wm_paste := false) {
	before := paste.count
	delivered := deliver_paste(through_wm_paste)
	if !delivered || paste.count == before {
		check(false, name, "the window never received the paste")
		return
	}
	ok, detail := verify(paste.items[:])
	check(paste.ok && ok, name, "received by ", paste.via, ": ", detail)
}

deliver_paste :: proc(through_wm_paste: bool) -> bool {
	before := paste.count
	keys: [256]u8
	if through_wm_paste {
		win.PostMessageW(paste.window, win.WM_PASTE, 0, 0)
	} else {
		GetKeyboardState(&keys[0])
		keys[win.VK_CONTROL] |= 0x80
		keys[win.VK_LCONTROL] |= 0x80
		SetKeyboardState(&keys[0])
		win.PostMessageW(paste.window, win.WM_KEYDOWN, win.WPARAM(win.VK_V), 0x002F0001)
	}
	Wait :: struct {
		before: int,
	}
	wait := Wait{before}
	arrived := pump_until(proc(user: rawptr) -> bool {
			return paste.count > (cast(^Wait)user).before
		}, &wait, 10_000)
	if !through_wm_paste {
		keys[win.VK_CONTROL] &~= 0x80
		keys[win.VK_LCONTROL] &~= 0x80
		SetKeyboardState(&keys[0])
	}
	return arrived
}

paste_window_proc :: proc "system" (window: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	context = main_context
	switch msg {
	case win.WM_KEYDOWN:
		if wparam == win.WPARAM(win.VK_V) && win.GetKeyState(win.VK_CONTROL) < 0 {
			take_paste("Ctrl+V")
			return 0
		}
	case win.WM_PASTE:
		take_paste("WM_PASTE")
		return 0
	}
	return win.DefWindowProcW(window, msg, wparam, lparam)
}

take_paste :: proc(via: string) {
	shell.new_items_destroy(&paste.items)
	paste.items, paste.ok = shell.clipboard_read()
	paste.via = via
	paste.count += 1
}

test_snapshot_restore :: proc() {
	put_foreign({win.CF_UNICODETEXT, utf16z("before")})
	snapshot := shell.clipboard_snapshot(&clip)
	check(snapshot.complete, "snapshot", "taken with ", len(snapshot.entries), " formats")
	fail_mid_write()
	check(clipboard_text() == "", "snapshot", "a write that failed after emptying left the clipboard empty")
	result := shell.clipboard_restore(&clip, &snapshot)
	check(result == .Restored && clipboard_text() == "before", "restore after a failed copy", result, ", text is ", fmt.tprintf("%q", clipboard_text()))
	check(raw_u32(format("CanIncludeInClipboardHistory")) == 0, "restore after a failed copy", "marked to stay out of clipboard history")
	shell.clipboard_snapshot_destroy(&snapshot)

	snapshot = shell.clipboard_snapshot(&clip)
	put_foreign({win.CF_UNICODETEXT, utf16z("newer")})
	result = shell.clipboard_restore(&clip, &snapshot)
	check(result == .Kept_Newer && clipboard_text() == "newer", "restore keeps what another app copied since", result, ", text is ", fmt.tprintf("%q", clipboard_text()))
	shell.clipboard_snapshot_destroy(&snapshot)

	snapshot = shell.clipboard_snapshot(&clip)
	result = shell.clipboard_restore(&clip, &snapshot)
	check(result == .Unchanged && clipboard_text() == "newer", "restore with nothing changed does nothing", result)
	shell.clipboard_snapshot_destroy(&snapshot)

	snapshot = shell.clipboard_snapshot(&clip)
	path, _ := shell.clipboard_write_image(&clip, GIF, "cat jam", context.temp_allocator)
	result = shell.clipboard_restore(&clip, &snapshot)
	check(result == .Kept_Newer && first_hdrop() == path, "restore never undoes a later successful copy", result)
	shell.clipboard_snapshot_destroy(&snapshot)

	png_path, _ := shell.clipboard_write_image(&clip, PNG, "sticker", context.temp_allocator)
	snapshot = shell.clipboard_snapshot(&clip)
	fail_mid_write()
	result = shell.clipboard_restore(&clip, &snapshot)
	dump := consumer_dump()
	check(result == .Restored && dump["hdrop"] == png_path && dump["png"] == fingerprint(PNG) && dump["dibv5"] == "64 48 32 3", "restore of Kura's own earlier copy keeps CF_DIBV5 on demand", result, ", ", dump["formats"])
	shell.clipboard_snapshot_destroy(&snapshot)
}

test_render_at_exit :: proc() {
	_, err := shell.clipboard_write_image(&clip, JPG, "photo", context.temp_allocator)
	shell.clipboard_shutdown(&clip)
	dump := consumer_dump()
	check(err == .None && dump["dibv5"] == "80 60 32 3" && dump["owner"] == "0", "quitting renders the delayed bitmap first", dump["dibv5"], ", owner gone: ", dump["owner"] == "0")
	clip = {}
	clip.folder_name = PROBE_FOLDER
	shell.clipboard_init(&clip)
}

test_offers_as_data_object :: proc() {
	Offer_Case :: struct {
		data: []u8,
		name: string,
		want: []string,
	}
	cases := []Offer_Case {
		{GIF, "cat jam", {"CF_HDROP", "Preferred DropEffect"}},
		{PNG, "sticker", {"CF_HDROP", "Preferred DropEffect", "PNG", "CF_DIBV5 (on demand)"}},
		{JPG, "photo", {"CF_HDROP", "Preferred DropEffect", "JFIF", "CF_DIBV5 (on demand)"}},
		{WEBP, "wave", {"CF_HDROP", "Preferred DropEffect"}},
	}
	for c in cases {
		path := fmt.tprintf(`%s\%s.%s`, work_folder, c.name, shell.IMAGE_EXTENSION[shell.image_kind(c.data)])
		offers := shell.clipboard_offers(path, c.data)
		names := make([dynamic]string, context.temp_allocator)
		object := shell.data_object_create()
		for offer in offers {
			append(&names, fmt.tprintf("%s%s", format_name(offer.format), " (on demand)" if offer.delayed else ""))
			payload := offer.bytes
			if offer.delayed {
				payload, _ = shell.image_to_dibv5(c.data, context.temp_allocator)
			}
			shell.data_object_put(object, offer.format, payload)
		}
		items := shell.read_data_object(&object.com)
		file: shell.New_File
		is_file := false
		if len(items) == 1 {
			file, is_file = items[0].(shell.New_File)
		}
		check(slice.equal(names[:], c.want) && is_file && file.path == path, fmt.tprintf("offers for %s", c.name), names[:], " read back as ", items[:])
		shell.new_items_destroy(&items)
		shell.data_object_release(object)
	}
	copied := shell.clipboard_offers(`C:\x.gif`, GIF)
	names := make([dynamic]string, context.temp_allocator)
	for offer in copied {
		append(&names, format_name(offer.format))
	}
	check(!slice.contains(names[:], "ExcludeClipboardContentFromMonitorProcessing") && !slice.contains(names[:], "CanIncludeInClipboardHistory"), "a copy stays in clipboard history", names[:])
}

consumer_dump :: proc() -> map[string]string {
	out := fmt.tprintf(`%s\dump-%d.txt`, work_folder, paste.count)
	os.remove(out)
	run_child_pumping(fmt.tprintf(`--consumer dump "%s"`, out), 30_000)
	text, err := os.read_entire_file(out, context.temp_allocator)
	if err != nil {
		return {}
	}
	return key_lines(string(text))
}

run_consumer :: proc(mode: string, argument: string) -> int {
	if !in_private_station() {
		return 9
	}
	switch mode {
	case "dump":
		text := dump_clipboard()
		return 0 if os.write_entire_file(argument, transmute([]u8)text) == nil else 6
	}
	return 5
}

dump_clipboard :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	if !open_clipboard_retry(nil) {
		return "open=0\n"
	}
	defer win.CloseClipboard()
	fmt.sbprintf(&b, "open=1\nowner=%d\n", 1 if win.GetClipboardOwner() != nil else 0)
	names := make([dynamic]string, context.temp_allocator)
	for f := win.EnumClipboardFormats(0); f != 0; f = win.EnumClipboardFormats(f) {
		append(&names, format_name(f))
	}
	fmt.sbprintf(&b, "formats=%s\n", strings.join(names[:], ","))
	if handle := win.GetClipboardData(win.CF_HDROP); handle != nil {
		count := win.DragQueryFileW(win.HDROP(handle), 0xFFFFFFFF, nil, 0)
		buffer: [1024]u16
		length := win.DragQueryFileW(win.HDROP(handle), 0, &buffer[0], len(buffer))
		path, _ := win.utf16_to_utf8(buffer[:length], context.temp_allocator)
		fmt.sbprintf(&b, "hdrop_count=%d\nhdrop=%s\n", count, path)
	}
	if data, ok := raw_bytes(format("Preferred DropEffect")); ok && len(data) >= 4 {
		fmt.sbprintf(&b, "effect=%d\n", (cast(^u32le)raw_data(data))^)
	}
	if data, ok := raw_bytes(format("PNG")); ok {
		fmt.sbprintf(&b, "png=%s\n", fingerprint(data))
	}
	if data, ok := raw_bytes(format("JFIF")); ok {
		fmt.sbprintf(&b, "jfif=%s\n", fingerprint(data))
	}
	if data, ok := raw_bytes(win.CF_DIBV5); ok && len(data) >= 40 {
		header := cast(^win.BITMAPINFOHEADER)raw_data(data)
		fmt.sbprintf(&b, "dibv5=%d %d %d %d\n", header.biWidth, header.biHeight, header.biBitCount, header.biCompression)
		offset := int(header.biSize)
		if header.biSize == 40 && header.biCompression == win.BI_BITFIELDS {
			offset += 12
		}
		width := int(header.biWidth)
		height := int(abs(header.biHeight))
		if header.biBitCount == 32 {
			for point, i in POINTS {
				row := height - 1 - point.y if header.biHeight > 0 else point.y
				at := offset + (row * width + point.x) * 4
				if at + 4 <= len(data) {
					fmt.sbprintf(&b, "dibv5_px_%d=%d,%d,%d,%d\n", i, data[at], data[at + 1], data[at + 2], data[at + 3])
				}
			}
		}
	}
	if data, ok := raw_bytes(win.CF_DIB); ok && len(data) >= 40 {
		header := cast(^win.BITMAPINFOHEADER)raw_data(data)
		fmt.sbprintf(&b, "dib=%d %d %d\n", header.biWidth, header.biHeight, header.biBitCount)
		offset := int(header.biSize) + (12 if header.biCompression == win.BI_BITFIELDS else 0)
		width := int(header.biWidth)
		height := int(abs(header.biHeight))
		step := int(header.biBitCount) / 8
		stride := (width * int(header.biBitCount) + 31) / 32 * 4
		if step >= 3 {
			for point, i in POINTS {
				row := height - 1 - point.y if header.biHeight > 0 else point.y
				at := offset + row * stride + point.x * step
				if at + 3 <= len(data) {
					fmt.sbprintf(&b, "dib_px_%d=%d,%d,%d\n", i, data[at], data[at + 1], data[at + 2])
				}
			}
		}
	}
	if handle := win.GetClipboardData(win.CF_BITMAP); handle != nil {
		info: GDI_BITMAP
		if win.GetObjectW(handle, size_of(GDI_BITMAP), &info) != 0 {
			fmt.sbprintf(&b, "bitmap=%d %d\n", info.bmWidth, info.bmHeight)
		}
	}
	return strings.to_string(b)
}

raw_bytes :: proc(id: u32) -> ([]u8, bool) {
	handle := win.GetClipboardData(id)
	if handle == nil {
		return nil, false
	}
	size := int(win.GlobalSize(rawptr(handle)))
	source := win.GlobalLock(win.HGLOBAL(handle))
	if source == nil || size == 0 {
		return nil, false
	}
	defer win.GlobalUnlock(win.HGLOBAL(handle))
	out := make([]u8, size, context.temp_allocator)
	mem.copy(raw_data(out), source, size)
	return out, true
}

raw_u32 :: proc(id: u32) -> u32 {
	if !open_clipboard_retry(paste.window) {
		return 0xFFFFFFFF
	}
	defer win.CloseClipboard()
	data, ok := raw_bytes(id)
	if !ok || len(data) < 4 {
		return 0xFFFFFFFF
	}
	return u32((cast(^u32le)raw_data(data))^)
}

clipboard_text :: proc() -> string {
	if !open_clipboard_retry(paste.window) {
		return "<busy>"
	}
	defer win.CloseClipboard()
	data, ok := raw_bytes(win.CF_UNICODETEXT)
	if !ok {
		return ""
	}
	units := mem.slice_data_cast([]u16, data[:len(data) &~ 1])
	end := 0
	for end < len(units) && units[end] != 0 {
		end += 1
	}
	text, _ := win.utf16_to_utf8(units[:end], context.temp_allocator)
	return text
}

first_hdrop :: proc() -> string {
	if !open_clipboard_retry(paste.window) {
		return ""
	}
	defer win.CloseClipboard()
	handle := win.GetClipboardData(win.CF_HDROP)
	if handle == nil {
		return ""
	}
	buffer: [1024]u16
	length := win.DragQueryFileW(win.HDROP(handle), 0, &buffer[0], len(buffer))
	path, _ := win.utf16_to_utf8(buffer[:length], context.temp_allocator)
	return path
}

fail_mid_write :: proc() {
	if open_clipboard_retry(clip.owner) {
		win.EmptyClipboard()
		win.CloseClipboard()
	}
}

clear_clipboard :: proc() {
	if open_clipboard_retry(paste.window) {
		win.EmptyClipboard()
		win.CloseClipboard()
	}
}

open_clipboard_retry :: proc(owner: win.HWND) -> bool {
	for _ in 0 ..< 100 {
		if win.OpenClipboard(owner) {
			return true
		}
		win.Sleep(10)
	}
	return false
}

Foreign :: struct {
	format: u32,
	bytes:  []u8,
}

put_foreign :: proc(entries: ..Foreign) -> bool {
	if !open_clipboard_retry(paste.window) {
		return false
	}
	defer win.CloseClipboard()
	win.EmptyClipboard()
	for entry in entries {
		memory := win.GlobalAlloc(win.GMEM_MOVEABLE, uint(len(entry.bytes)))
		target := win.GlobalLock(win.HGLOBAL(memory))
		mem.copy(target, raw_data(entry.bytes), len(entry.bytes))
		win.GlobalUnlock(win.HGLOBAL(memory))
		if win.SetClipboardData(entry.format, win.HANDLE(memory)) == nil {
			win.GlobalFree(memory)
			return false
		}
	}
	return true
}

put_foreign_bitmap :: proc(image: Rgba) -> bool {
	info := win.BITMAPINFO {
		bmiHeader = {biSize = size_of(win.BITMAPINFOHEADER), biWidth = i32(image.width), biHeight = -i32(image.height), biPlanes = 1, biBitCount = 32, biCompression = win.BI_RGB},
	}
	pixels := make([]u8, image.width * image.height * 4, context.temp_allocator)
	for i := 0; i < len(pixels); i += 4 {
		pixels[i + 0] = image.pixels[i + 2]
		pixels[i + 1] = image.pixels[i + 1]
		pixels[i + 2] = image.pixels[i + 0]
	}
	screen := win.GetDC(nil)
	defer win.ReleaseDC(nil, screen)
	handle := win.CreateCompatibleBitmap(screen, i32(image.width), i32(image.height))
	if handle == nil || SetDIBits(screen, handle, 0, u32(image.height), raw_data(pixels), &info, win.DIB_RGB_COLORS) == 0 {
		return false
	}
	if !open_clipboard_retry(paste.window) {
		return false
	}
	defer win.CloseClipboard()
	win.EmptyClipboard()
	return win.SetClipboardData(win.CF_BITMAP, win.HANDLE(handle)) != nil
}

foreign import probe_gdi32 "system:Gdi32.lib"

@(default_calling_convention = "system")
foreign probe_gdi32 {
	SetDIBits :: proc(hdc: win.HDC, bitmap: win.HBITMAP, start: u32, lines: u32, bits: rawptr, info: ^win.BITMAPINFO, usage: u32) -> i32 ---
}

ole_set_clipboard :: proc(object: ^shell.Data_Object) {
	hr := sys.ole_OleSetClipboard(&object.com)
	if !sys.ole_succeeded(hr) {
		note("  OleSetClipboard failed: ", hr)
	}
}

Virtual_File :: struct {
	name: string,
	size: int,
}

data_object_put_descriptors :: proc(object: ^shell.Data_Object, files: []Virtual_File) {
	out := make([]u8, 4 + len(files) * size_of(sys.ole_FILEDESCRIPTORW), context.temp_allocator)
	(cast(^u32le)raw_data(out))^ = u32le(len(files))
	for file, i in files {
		descriptor := cast(^sys.ole_FILEDESCRIPTORW)&out[4 + i * size_of(sys.ole_FILEDESCRIPTORW)]
		if file.size >= 0 {
			descriptor.dwFlags = sys.ole_FD_FILESIZE
			descriptor.nFileSizeLow = u32(file.size)
		}
		name := win.utf8_to_utf16(file.name, context.temp_allocator)
		copy(descriptor.cFileName[:], name)
	}
	shell.data_object_put(object, format("FileGroupDescriptorW"), out)
}

pasted_png_matches :: proc(items: []shell.New_Item, with_alpha: bool) -> (bool, string) {
	if len(items) != 1 {
		return false, fmt.tprint(len(items), " items")
	}
	data, ok := items[0].(shell.New_Data)
	if !ok || shell.image_kind(data.bytes) != .Png {
		return false, "not PNG data"
	}
	got, decoded := decode_png(data.bytes)
	want, _ := decode_png(PNG)
	if !decoded || got.width != want.width || got.height != want.height {
		return false, fmt.tprintf("decoded %v %dx%d", decoded, got.width, got.height)
	}
	mismatches := 0
	first := ""
	for i := 0; i < len(want.pixels); i += 4 {
		alpha := want.pixels[i + 3] if with_alpha else 255
		same := got.pixels[i] == want.pixels[i] && got.pixels[i + 1] == want.pixels[i + 1] && got.pixels[i + 2] == want.pixels[i + 2] && got.pixels[i + 3] == alpha
		if !same {
			if mismatches == 0 {
				first = fmt.tprintf(", first at pixel %d: got %v want %v", i / 4, got.pixels[i:i + 4], [4]u8{want.pixels[i], want.pixels[i + 1], want.pixels[i + 2], alpha})
			}
			mismatches += 1
		}
	}
	return mismatches == 0, fmt.tprintf("PNG %d bytes, %dx%d, %d pixels differ from the fixture%s", len(data.bytes), got.width, got.height, mismatches, first)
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

dib24_of :: proc(image: Rgba) -> []u8 {
	stride := (image.width * 3 + 3) &~ 3
	out := make([]u8, 40 + stride * image.height, context.temp_allocator)
	header := cast(^win.BITMAPINFOHEADER)raw_data(out)
	header^ = {biSize = 40, biWidth = i32(image.width), biHeight = i32(image.height), biPlanes = 1, biBitCount = 24, biCompression = win.BI_RGB, biSizeImage = u32(stride * image.height)}
	for y in 0 ..< image.height {
		row := out[40 + (image.height - 1 - y) * stride:]
		for x in 0 ..< image.width {
			at := (y * image.width + x) * 4
			row[x * 3 + 0] = image.pixels[at + 2]
			row[x * 3 + 1] = image.pixels[at + 1]
			row[x * 3 + 2] = image.pixels[at + 0]
		}
	}
	return out
}

utf16z :: proc(text: string) -> []u8 {
	units := win.utf8_to_utf16(text, context.temp_allocator)
	out := make([]u8, (len(units) + 1) * 2, context.temp_allocator)
	copy(out, mem.slice_to_bytes(units))
	return out
}

fingerprint :: proc(data: []u8) -> string {
	return fmt.tprintf("%d:%x", len(data), hash.fnv64a(data))
}

format :: proc(name: string) -> u32 {
	return win.RegisterClipboardFormatW(win.utf8_to_wstring(name, context.temp_allocator))
}

format_name :: proc(id: u32) -> string {
	switch id {
	case win.CF_TEXT:
		return "CF_TEXT"
	case win.CF_BITMAP:
		return "CF_BITMAP"
	case win.CF_OEMTEXT:
		return "CF_OEMTEXT"
	case win.CF_DIB:
		return "CF_DIB"
	case win.CF_UNICODETEXT:
		return "CF_UNICODETEXT"
	case win.CF_HDROP:
		return "CF_HDROP"
	case win.CF_LOCALE:
		return "CF_LOCALE"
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
