#+build windows
package shell_tests

import "core:mem"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "core:testing"
import shell ".."
import "../../sys"

@(private = "file")
format :: proc(name: string) -> u32 {
	return win.RegisterClipboardFormatW(win.utf8_to_wstring(name, context.temp_allocator))
}

@(private = "file")
items_of :: proc(id: u32, bytes: []u8) -> [dynamic]shell.New_Item {
	object := shell.data_object_create()
	defer shell.data_object_release(object)
	shell.data_object_put(object, id, bytes)
	shell.drop_kinds(&object.com)
	return shell.read_data_object(&object.com, context.temp_allocator)
}

@(test)
a_file_list_cut_at_any_byte_gives_only_whole_paths :: proc(t: ^testing.T) {
	paths := [2]string{`C:\a\cat.png`, `D:\küra\dog.gif`}
	list := shell.hdrop_bytes(paths[:], context.temp_allocator)
	for length in 0 ..= len(list) {
		for item in items_of(win.CF_HDROP, list[:length]) {
			path := item.(shell.New_File).path
			testing.expectf(t, path == paths[0] || path == paths[1], "a list of %d bytes gave %q", length, path)
		}
	}
	testing.expect_value(t, len(items_of(win.CF_HDROP, list)), 2)
	testing.expect_value(t, len(items_of(win.CF_HDROP, list[:len(list) - 4])), 1)
	testing.expect_value(t, len(items_of(win.CF_HDROP, shell.hdrop_bytes({}, context.temp_allocator))), 0)
	header := (^sys.ole_DROPFILES)(raw_data(list))
	for past in ([3]u32{u32(len(list)), u32(len(list)) + 1, max(u32)}) {
		header.pFiles = past
		testing.expect_value(t, len(items_of(win.CF_HDROP, list)), 0)
	}
}

@(test)
a_list_of_files_that_counts_more_than_it_holds_is_read_to_its_end :: proc(t: ^testing.T) {
	list := make([]u8, size_of(u32) + size_of(sys.ole_FILEDESCRIPTORW), context.temp_allocator)
	(^u32)(raw_data(list))^ = max(u32)
	file := (^sys.ole_FILEDESCRIPTORW)(&list[size_of(u32)])
	copy(file.cFileName[:], win.utf8_to_utf16("cat.gif", context.temp_allocator))
	file.dwFlags = sys.ole_FD_FILESIZE
	for size in ([4][2]u32{{0, 3}, {0, 100}, {max(u32), max(u32)}, {max(u32) / 4, 0}}) {
		file.nFileSizeHigh, file.nFileSizeLow = size[0], size[1]
		object := shell.data_object_create()
		defer shell.data_object_release(object)
		shell.data_object_put(object, format(sys.ole_CFSTR_FILEDESCRIPTORW), list)
		shell.data_object_put(object, format(sys.ole_CFSTR_FILECONTENTS), transmute([]u8)string("GIF89a"), 0, stream = true)
		items := shell.read_data_object(&object.com, context.temp_allocator)
		if !testing.expect_value(t, len(items), 1) do continue
		testing.expect_value(t, string(items[0].(shell.New_Data).bytes), size == {0, 3} ? "GIF" : "GIF89a")
	}
}

@(test)
a_bitmap_that_claims_more_than_it_holds_is_refused :: proc(t: ^testing.T) {
	win.CoInitializeEx(nil, .MULTITHREADED)
	defer win.CoUninitialize()
	pixels: [4 * 3 * 4]u8
	dib := shell.bitmap_to_dibv5({pixels[:], 4, 3}, context.temp_allocator)
	for length in 0 ..< len(dib) {
		_, ok := shell.dib_to_png(dib[:length], context.temp_allocator)
		testing.expectf(t, !ok, "%d of %d bytes made a picture", length, len(dib))
	}
	header := (^win.BITMAPV5HEADER)(raw_data(dib))
	for depth in ([2]u16{24, 32}) {
		for side in ([4]i32{max(i32), max(i32) - 1, 1 << 30, 1 << 16}) {
			header.bV5Compression = win.BI_RGB
			header.bV5BitCount = depth
			header.bV5Width = side
			for height in ([2]i32{side, -side}) {
				header.bV5Height = height
				_, ok := shell.dib_to_png(dib, context.temp_allocator)
				testing.expectf(t, !ok, "%d by %d at %d bits made a picture", side, height, depth)
			}
		}
	}
}

@(test)
a_bitmap_comes_out_the_right_way_up :: proc(t: ^testing.T) {
	win.CoInitializeEx(nil, .MULTITHREADED)
	defer win.CoUninitialize()
	ROW :: 3 * 3
	STRIDE :: ROW + 3
	top := [ROW]u8{1, 2, 3, 4, 5, 6, 7, 8, 9}
	bottom := [ROW]u8{11, 12, 13, 14, 15, 16, 17, 18, 19}
	wanted := [3 * 2 * 4]u8{1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 11, 12, 13, 255, 14, 15, 16, 255, 17, 18, 19, 255}
	for top_down in ([2]bool{false, true}) {
		dib := make([]u8, size_of(win.BITMAPINFOHEADER) + 2 * STRIDE, context.temp_allocator)
		header := (^win.BITMAPINFOHEADER)(raw_data(dib))
		header^ = {biSize = size_of(win.BITMAPINFOHEADER), biWidth = 3, biHeight = top_down ? -2 : 2, biPlanes = 1, biBitCount = 24, biCompression = win.BI_RGB}
		rows := dib[size_of(win.BITMAPINFOHEADER):]
		copy(rows, top_down ? top[:] : bottom[:])
		copy(rows[STRIDE:], top_down ? bottom[:] : top[:])
		png, made := shell.dib_to_png(dib, context.temp_allocator)
		if !testing.expect(t, made) do continue
		got, read := shell.bitmap_decode(png, context.temp_allocator)
		testing.expectf(t, read && got.width == 3 && got.height == 2 && slice.equal(got.pixels, wanted[:]), "top down %v gave %v", top_down, got.pixels)
	}
}

@(test)
data_that_vanishes_between_asking_and_reading_drops_nothing :: proc(t: ^testing.T) {
	Answer :: enum {
		Refused,
		Nothing,
		Other_Medium,
	}
	@(static) answer: Answer
	for wanted in Answer {
		answer = wanted
		object := shell.files_data_object({`C:\a\cat.png`})
		defer shell.data_object_release(object)
		broken := object.vtbl^
		broken.GetData = proc "system" (this: ^sys.ole_IDataObject, format: ^sys.ole_FORMATETC, medium: ^sys.ole_STGMEDIUM) -> win.HRESULT {
			switch answer {
			case .Refused:
				return sys.ole_DV_E_FORMATETC
			case .Nothing:
				medium^ = {tymed = sys.ole_TYMED_HGLOBAL}
			case .Other_Medium:
				medium^ = {}
			}
			return sys.ole_S_OK
		}
		object.vtbl = &broken

		phases := make([dynamic]shell.Drop_Phase, context.temp_allocator)
		target: shell.Drop_Target
		shell.drop_target_register(&target, nil, proc(user: rawptr, event: shell.Drop_Event) {
			append((^[dynamic]shell.Drop_Phase)(user), event.phase)
		}, &phases)
		defer shell.drop_target_revoke(&target)
		effect: u32 = sys.ole_DROPEFFECT_COPY
		target.vtbl.DragEnter(&target.com, &object.com, 0, {}, &effect)
		testing.expect_value(t, effect, sys.ole_DROPEFFECT_COPY)
		target.vtbl.Drop(&target.com, &object.com, 0, {}, &effect)
		testing.expect_value(t, effect, sys.ole_DROPEFFECT_NONE)
		testing.expect_value(t, len(phases), 2)
		testing.expect_value(t, phases[len(phases) - 1], shell.Drop_Phase.Leave)
	}
}

@(test)
text_without_an_end_is_read_to_the_last_whole_letter :: proc(t: ^testing.T) {
	link := "https://a.b/cat.gif"
	wide := mem.slice_to_bytes(win.utf8_to_utf16(link, context.temp_allocator))
	odd := strings.concatenate({string(wide), "x"}, context.temp_allocator)
	for text in ([2]string{string(wide), odd}) {
		items := items_of(win.CF_UNICODETEXT, transmute([]u8)text)
		if !testing.expect_value(t, len(items), 1) do continue
		testing.expect_value(t, items[0].(shell.New_Web).url, link)
	}
	testing.expect_value(t, len(items_of(win.CF_UNICODETEXT, {'h'})), 0)
}
