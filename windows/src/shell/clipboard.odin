#+build windows
package shell

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import win "core:sys/windows"

import "../sys"

CLIPBOARD_FOLDER :: "Kura Clipboard"

Image_Kind :: enum u8 {
	Unknown,
	Png,
	Jpeg,
	Gif,
	Webp,
}

Clipboard :: struct {
	owner:        win.HWND,
	ctx:          runtime.Context,
	folder_name:  string,
	writes:       int,
	delayed_path: string,
}

Clipboard_Offer :: struct {
	format:  u32,
	bytes:   []u8,
	delayed: bool,
}

Clipboard_Error :: enum u8 {
	None,
	File,
	Busy,
	Write,
}

Clipboard_Entry :: struct {
	format: u32,
	bytes:  []u8,
}

Clipboard_Snapshot :: struct {
	complete:     bool,
	sequence:     u32,
	writes:       int,
	entries:      [dynamic]Clipboard_Entry,
	delayed_path: string,
	allocator:    runtime.Allocator,
}

Restore_Result :: enum u8 {
	Unchanged,
	Restored,
	Kept_Newer,
	Failed,
}

@(private = "file")
OWNER_CLASS :: "KuraClipboardOwner"

@(private = "file")
OPEN_ATTEMPTS :: 20

@(private = "file")
MAX_PATH_UNITS :: 259

@(private = "file")
NAME_UNITS :: 200

@(private = "file")
STAGED_NAME :: "copying.tmp"

@(private = "file")
PLACE_ATTEMPTS :: 5

clipboard_init :: proc(c: ^Clipboard) -> bool {
	c.ctx = context
	instance := win.HINSTANCE(win.GetModuleHandleW(nil))
	class := win.WNDCLASSEXW {
		cbSize        = size_of(win.WNDCLASSEXW),
		lpfnWndProc   = owner_window_proc,
		hInstance     = instance,
		lpszClassName = win.L(OWNER_CLASS),
	}
	win.RegisterClassExW(&class)
	c.owner = win.CreateWindowExW(0, win.L(OWNER_CLASS), win.L(OWNER_CLASS), 0, 0, 0, 0, 0, win.HWND_MESSAGE, nil, instance, nil)
	if c.owner == nil {
		return false
	}
	win.SetWindowLongPtrW(c.owner, win.GWLP_USERDATA, win.LONG_PTR(uintptr(c)))
	return true
}

clipboard_shutdown :: proc(c: ^Clipboard) {
	win.DestroyWindow(c.owner)
	c.owner = nil
	forget_delayed(c)
}

clipboard_write_image :: proc(c: ^Clipboard, bytes: []u8, name: string, allocator := context.allocator) -> (path: string, problem: Clipboard_Error) {
	temp, _ := os.temp_directory(context.temp_allocator)
	folder := strings.concatenate({strings.trim_right(temp, `\/`), `\`, c.folder_name if c.folder_name != "" else CLIPBOARD_FOLDER}, context.temp_allocator)
	file := file_name_for(name, image_kind(bytes), MAX_PATH_UNITS - utf16_units(folder) - 1, context.temp_allocator)
	target := strings.concatenate({folder, `\`, file}, context.temp_allocator)
	os.make_directory_all(folder)
	staged, error := staged_write(strings.concatenate({folder, `\`, STAGED_NAME}, context.temp_allocator), bytes, flush = false)
	if error != 0 {
		return "", .File
	}
	if !open_clipboard(c.owner) {
		staged_drop(staged)
		return "", .Busy
	}
	problem = put_image(c, staged, target, clipboard_offers(target, bytes, context.temp_allocator)[:])
	win.CloseClipboard()
	if problem != .None {
		return "", problem
	}
	c.writes += 1
	wipe_others(folder, file)
	return strings.clone(target, allocator), .None
}

@(private = "file")
put_image :: proc(c: ^Clipboard, staged: Staged_File, path: string, offers: []Clipboard_Offer) -> Clipboard_Error {
	if staged_place(staged, path, PLACE_ATTEMPTS) != 0 {
		return .File
	}
	if !win.EmptyClipboard() {
		return .Write
	}
	forget_delayed(c)
	for offer in offers {
		if offer.delayed {
			win.SetClipboardData(offer.format, nil)
			c.delayed_path = strings.clone(path, c.ctx.allocator)
		} else if !put_bytes(offer.format, offer.bytes) {
			return .Write
		}
	}
	return .None
}

clipboard_offers :: proc(path: string, bytes: []u8, allocator := context.temp_allocator) -> [dynamic]Clipboard_Offer {
	offers := make([dynamic]Clipboard_Offer, allocator)
	append(&offers, Clipboard_Offer{format = win.CF_HDROP, bytes = hdrop_bytes({path}, allocator)})
	append(&offers, Clipboard_Offer{format = clipboard_format(sys.ole_CFSTR_PREFERREDDROPEFFECT), bytes = u32_bytes(sys.ole_DROPEFFECT_COPY, allocator)})
	switch image_kind(bytes) {
	case .Png:
		append(&offers, Clipboard_Offer{format = clipboard_format(sys.ole_CFSTR_PNG), bytes = bytes})
		append(&offers, Clipboard_Offer{format = win.CF_DIBV5, delayed = true})
	case .Jpeg:
		append(&offers, Clipboard_Offer{format = clipboard_format(sys.ole_CFSTR_JFIF), bytes = bytes})
		append(&offers, Clipboard_Offer{format = win.CF_DIBV5, delayed = true})
	case .Gif, .Webp, .Unknown:
	}
	return offers
}

clipboard_snapshot :: proc(c: ^Clipboard, allocator := context.allocator) -> (snapshot: Clipboard_Snapshot) {
	snapshot.allocator = allocator
	snapshot.entries = make([dynamic]Clipboard_Entry, allocator)
	snapshot.sequence = win.GetClipboardSequenceNumber()
	snapshot.writes = c.writes
	if !open_clipboard(c.owner) {
		return
	}
	defer win.CloseClipboard()
	ours := win.GetClipboardOwner() == c.owner && c.delayed_path != ""
	if ours {
		snapshot.delayed_path = strings.clone(c.delayed_path, allocator)
	}
	has_dib := false
	format: u32 = 0
	for {
		format = win.EnumClipboardFormats(format)
		if format == 0 {
			break
		}
		if !snapshot_keeps(format) {
			continue
		}
		is_dib := format == win.CF_DIBV5 || format == win.CF_DIB
		if is_dib && (ours || has_dib) {
			continue
		}
		handle := win.GetClipboardData(format)
		if handle == nil {
			continue
		}
		bytes, ok := global_bytes(win.HGLOBAL(handle), allocator)
		if !ok {
			continue
		}
		has_dib ||= is_dib
		append(&snapshot.entries, Clipboard_Entry{format = format, bytes = bytes})
	}
	snapshot.complete = true
	return
}

clipboard_snapshot_destroy :: proc(snapshot: ^Clipboard_Snapshot) {
	for entry in snapshot.entries {
		delete(entry.bytes, snapshot.allocator)
	}
	delete(snapshot.entries)
	delete(snapshot.delayed_path, snapshot.allocator)
	snapshot^ = {}
}

clipboard_restore :: proc(c: ^Clipboard, snapshot: ^Clipboard_Snapshot, force := false) -> Restore_Result {
	if !snapshot.complete {
		return .Failed
	}
	if !force {
		if win.GetClipboardSequenceNumber() == snapshot.sequence {
			return .Unchanged
		}
		if c.writes != snapshot.writes || !still_ours_or_empty(c) {
			return .Kept_Newer
		}
	}
	if !open_clipboard(c.owner) {
		return .Failed
	}
	defer win.CloseClipboard()
	if !force && !still_ours_or_empty(c) {
		return .Kept_Newer
	}
	if win.EmptyClipboard() == false {
		return .Failed
	}
	forget_delayed(c)
	restored := true
	for entry in snapshot.entries {
		restored = put_bytes(entry.format, entry.bytes) && restored
	}
	if snapshot.delayed_path != "" && os.exists(snapshot.delayed_path) {
		win.SetClipboardData(win.CF_DIBV5, nil)
		c.delayed_path = strings.clone(snapshot.delayed_path, c.ctx.allocator)
	}
	restored = put_history_exclusion() && restored
	return .Restored if restored else .Failed
}

clipboard_read :: proc(allocator := context.allocator) -> (items: [dynamic]New_Item, ok: bool) {
	data: ^sys.ole_IDataObject
	for _ in 0 ..< OPEN_ATTEMPTS {
		if sys.ole_succeeded(sys.ole_OleGetClipboard(&data)) {
			break
		}
		data = nil
		win.Sleep(5)
	}
	if data == nil {
		return nil, false
	}
	defer sys.ole_release(data)
	return read_data_object(data, allocator), true
}

@(private = "file")
handle_owner_message :: proc(c: ^Clipboard, msg: u32) -> bool {
	switch msg {
	case win.WM_RENDERFORMAT:
		render_delayed(c)
		return true
	case win.WM_RENDERALLFORMATS:
		if win.OpenClipboard(c.owner) != false {
			if win.GetClipboardOwner() == c.owner {
				render_delayed(c)
			}
			win.CloseClipboard()
		}
		return true
	case win.WM_DESTROYCLIPBOARD:
		forget_delayed(c)
		return true
	}
	return false
}

image_kind :: proc(bytes: []u8) -> Image_Kind {
	switch {
	case len(bytes) >= 8 && string(bytes[:8]) == "\x89PNG\r\n\x1a\n":
		return .Png
	case len(bytes) >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF:
		return .Jpeg
	case len(bytes) >= 6 && (string(bytes[:6]) == "GIF87a" || string(bytes[:6]) == "GIF89a"):
		return .Gif
	case len(bytes) >= 12 && string(bytes[:4]) == "RIFF" && string(bytes[8:12]) == "WEBP":
		return .Webp
	}
	return .Unknown
}

@(rodata)
IMAGE_EXTENSION := [Image_Kind]string {
	.Png     = "png",
	.Jpeg    = "jpg",
	.Gif     = "gif",
	.Webp    = "webp",
	.Unknown = "img",
}

file_name_for :: proc(name: string, kind: Image_Kind, limit_units := MAX_PATH_UNITS, allocator := context.allocator) -> string {
	ext := IMAGE_EXTENSION[kind]
	builder := strings.builder_make(context.temp_allocator)
	for r in name {
		if r < 0x20 || r == 0x7F || strings.contains_rune(`<>:"/\|?*`, r) {
			strings.write_byte(&builder, '-')
		} else {
			strings.write_rune(&builder, r)
		}
	}
	cleaned := strings.trim_space(strings.to_string(builder))
	cleaned = strings.trim_right(cleaned, ". ")
	for suffix in ([]string{ext, "jpeg"} if kind == .Jpeg else []string{ext}) {
		if len(cleaned) > len(suffix) + 1 && cleaned[len(cleaned) - len(suffix) - 1] == '.' && strings.equal_fold(cleaned[len(cleaned) - len(suffix):], suffix) {
			cleaned = strings.trim_right(cleaned[:len(cleaned) - len(suffix) - 1], ". ")
		}
	}
	if is_reserved_device_name(cleaned) {
		cleaned = strings.concatenate({"_", cleaned}, context.temp_allocator)
	}
	cleaned = strings.trim_right(truncate_utf16(cleaned, clamp(limit_units - len(ext) - 1, 1, NAME_UNITS)), ". ")
	if cleaned == "" {
		cleaned = "image"
	}
	return strings.concatenate({cleaned, ".", ext}, allocator)
}

hdrop_bytes :: proc(paths: []string, allocator := context.allocator) -> []u8 {
	wide := make([dynamic]u16, context.temp_allocator)
	for path in paths {
		append(&wide, ..win.utf8_to_utf16(path, context.temp_allocator))
		append(&wide, 0)
	}
	append(&wide, 0)
	header_size := size_of(sys.ole_DROPFILES)
	out := make([]u8, header_size + len(wide) * 2, allocator)
	header := cast(^sys.ole_DROPFILES)raw_data(out)
	header.pFiles = u32(header_size)
	header.fWide = true
	copy(out[header_size:], mem.slice_to_bytes(wide[:]))
	return out
}

png_length :: proc(bytes: []u8) -> int {
	if image_kind(bytes) != .Png {
		return len(bytes)
	}
	at := 8
	for at + 12 <= len(bytes) {
		length := int(bytes[at]) << 24 | int(bytes[at + 1]) << 16 | int(bytes[at + 2]) << 8 | int(bytes[at + 3])
		end := at + 12 + length
		if end > len(bytes) {
			break
		}
		if string(bytes[at + 4:at + 8]) == "IEND" {
			return end
		}
		at = end
	}
	return len(bytes)
}

@(private)
clipboard_format :: proc(name: string) -> u32 {
	return win.RegisterClipboardFormatW(win.utf8_to_wstring(name, context.temp_allocator))
}

@(private = "file")
wipe_others :: proc(folder, keep: string) {
	entries, _ := os.read_all_directory_by_path(folder, context.temp_allocator)
	for entry in entries {
		if strings.equal_fold(entry.name, keep) {
			continue
		}
		if entry.type == .Directory {
			os.remove_all(entry.fullpath)
		} else {
			os.remove(entry.fullpath)
		}
	}
}

@(private)
global_bytes :: proc(handle: win.HGLOBAL, allocator: runtime.Allocator, size_hint := -1) -> ([]u8, bool) {
	if handle == nil {
		return nil, false
	}
	size := int(win.GlobalSize(rawptr(handle)))
	if size_hint >= 0 && size_hint < size {
		size = size_hint
	}
	if size <= 0 {
		return nil, false
	}
	source := win.GlobalLock(handle)
	if source == nil {
		return nil, false
	}
	defer win.GlobalUnlock(handle)
	out := make([]u8, size, allocator)
	mem.copy(raw_data(out), source, size)
	return out, true
}

@(private)
global_from_bytes :: proc(bytes: []u8) -> win.HGLOBAL {
	memory := win.GlobalAlloc(win.GMEM_MOVEABLE, uint(max(len(bytes), 1)))
	if memory == nil {
		return nil
	}
	mem.copy(win.GlobalLock(win.HGLOBAL(memory)), raw_data(bytes), len(bytes))
	win.GlobalUnlock(win.HGLOBAL(memory))
	return win.HGLOBAL(memory)
}

@(private)
web_url :: proc(text: string) -> (string, bool) {
	trimmed := strings.trim_space(text)
	lower := strings.to_lower(trimmed, context.temp_allocator)
	if !strings.has_prefix(lower, "http://") && !strings.has_prefix(lower, "https://") {
		return "", false
	}
	if strings.index_any(trimmed, " \t\r\n") >= 0 || len(trimmed) <= len("https://") {
		return "", false
	}
	return trimmed, true
}

@(private = "file")
owner_window_proc :: proc "system" (window: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	c := cast(^Clipboard)uintptr(win.GetWindowLongPtrW(window, win.GWLP_USERDATA))
	if c != nil {
		context = c.ctx
		if handle_owner_message(c, msg) {
			return 0
		}
	}
	return win.DefWindowProcW(window, msg, wparam, lparam)
}

@(private = "file")
render_delayed :: proc(c: ^Clipboard) {
	if c.delayed_path == "" {
		return
	}
	bytes, err := os.read_entire_file(c.delayed_path, context.allocator)
	if err != nil {
		return
	}
	defer delete(bytes)
	dib, ok := image_to_dibv5(bytes, context.allocator)
	if !ok {
		return
	}
	defer delete(dib)
	put_bytes(win.CF_DIBV5, dib)
}

@(private = "file")
forget_delayed :: proc(c: ^Clipboard) {
	delete(c.delayed_path, c.ctx.allocator)
	c.delayed_path = ""
}

@(private = "file")
open_clipboard :: proc(owner: win.HWND) -> bool {
	for _ in 0 ..< OPEN_ATTEMPTS {
		if win.OpenClipboard(owner) != false {
			return true
		}
		win.Sleep(5)
	}
	return false
}

@(private = "file")
put_bytes :: proc(format: u32, bytes: []u8) -> bool {
	memory := global_from_bytes(bytes)
	if memory == nil {
		return false
	}
	if win.SetClipboardData(format, win.HANDLE(memory)) == nil {
		win.GlobalFree(rawptr(memory))
		return false
	}
	return true
}

@(private = "file")
put_history_exclusion :: proc() -> bool {
	no := u32(0)
	ok := put_bytes(clipboard_format(sys.ole_CFSTR_CAN_INCLUDE_IN_HISTORY), mem.ptr_to_bytes(&no))
	return put_bytes(clipboard_format(sys.ole_CFSTR_CAN_UPLOAD_TO_CLOUD), mem.ptr_to_bytes(&no)) && ok
}

@(private)
u32_bytes :: proc(value: u32, allocator: runtime.Allocator) -> []u8 {
	out := make([]u8, 4, allocator)
	(cast(^u32le)raw_data(out))^ = u32le(value)
	return out
}

@(private = "file")
still_ours_or_empty :: proc(c: ^Clipboard) -> bool {
	return win.GetClipboardOwner() == c.owner || win.CountClipboardFormats() == 0
}

@(private = "file")
snapshot_keeps :: proc(format: u32) -> bool {
	switch format {
	case win.CF_BITMAP, win.CF_METAFILEPICT, win.CF_PALETTE, win.CF_ENHMETAFILE, win.CF_OWNERDISPLAY, win.CF_DSPBITMAP, win.CF_DSPMETAFILEPICT, win.CF_DSPENHMETAFILE:
		return false
	}
	if format >= win.CF_PRIVATEFIRST && format <= win.CF_GDIOBJLAST {
		return false
	}
	return format != clipboard_format(sys.ole_CFSTR_OLE_PRIVATE_DATA) && format != clipboard_format(sys.ole_CFSTR_DATA_OBJECT)
}

@(private = "file")
is_reserved_device_name :: proc(name: string) -> bool {
	base := name
	if dot := strings.index_byte(base, '.'); dot >= 0 {
		base = base[:dot]
	}
	base = strings.to_upper(strings.trim_right(base, " "), context.temp_allocator)
	switch base {
	case "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$":
		return true
	}
	if len(base) == 4 && (strings.has_prefix(base, "COM") || strings.has_prefix(base, "LPT")) && base[3] >= '0' && base[3] <= '9' {
		return true
	}
	return false
}

@(private = "file")
utf16_units :: proc(s: string) -> int {
	units := 0
	for r in s {
		units += 2 if r >= 0x10000 else 1
	}
	return units
}

@(private = "file")
truncate_utf16 :: proc(s: string, limit: int) -> string {
	units := 0
	for r, at in s {
		units += 2 if r >= 0x10000 else 1
		if units > limit {
			return s[:at]
		}
	}
	return s
}

Bitmap :: struct {
	pixels: []u8,
	width:  int,
	height: int,
}

bitmap_decode :: proc(bytes: []u8, allocator := context.allocator) -> (bitmap: Bitmap, ok: bool) {
	factory, hr := sys.wic_factory_create()
	if win.FAILED(hr) do return
	defer sys.ole_release(factory)
	stream := sys.ole_SHCreateMemStream(raw_data(bytes), u32(len(bytes)))
	defer sys.ole_release(stream)
	decoder: ^sys.IWICBitmapDecoder
	if win.FAILED(factory->CreateDecoderFromStream(stream, nil, sys.WICDecodeMetadataCacheOnDemand, &decoder)) do return
	defer sys.ole_release(decoder)
	frame: ^sys.IWICBitmapFrameDecode
	if win.FAILED(decoder->GetFrame(0, &frame)) do return
	defer sys.ole_release(frame)
	converter: ^sys.IWICFormatConverter
	if win.FAILED(factory->CreateFormatConverter(&converter)) do return
	defer sys.ole_release(converter)
	if win.FAILED(converter->Initialize(frame, &sys.GUID_WICPixelFormat32bppBGRA, sys.WICBitmapDitherTypeNone, nil, 0, sys.WICBitmapPaletteTypeCustom)) do return
	width, height: u32
	if win.FAILED(converter->GetSize(&width, &height)) || width == 0 || height == 0 || int(height) > int(max(u32)) / 4 / int(width) do return
	stride := width * 4
	pixels := make([]u8, stride * height, allocator)
	if win.FAILED(converter->CopyPixels(nil, stride, u32(len(pixels)), raw_data(pixels))) {
		delete(pixels, allocator)
		return
	}
	return Bitmap{pixels = pixels, width = int(width), height = int(height)}, true
}

bitmap_encode_png :: proc(bitmap: Bitmap, allocator := context.allocator) -> (png: []u8, ok: bool) {
	opaque := true
	for i := 3; i < len(bitmap.pixels); i += 4 {
		if bitmap.pixels[i] != 0xFF {
			opaque = false
			break
		}
	}
	rows := bitmap.pixels
	format := sys.GUID_WICPixelFormat32bppBGRA
	stride := bitmap.width * 4
	if opaque {
		format = sys.GUID_WICPixelFormat24bppBGR
		stride = bitmap.width * 3
		packed := make([]u8, stride * bitmap.height, context.temp_allocator)
		for i in 0 ..< bitmap.width * bitmap.height {
			copy(packed[i * 3:][:3], bitmap.pixels[i * 4:])
		}
		rows = packed
	}
	factory, created := sys.wic_factory_create()
	if win.FAILED(created) do return
	defer sys.ole_release(factory)
	stream, streamed := sys.wic_memory_stream()
	if win.FAILED(streamed) do return
	defer sys.ole_release(stream)
	encoder: ^sys.IWICBitmapEncoder
	if win.FAILED(factory->CreateEncoder(&sys.GUID_ContainerFormatPng, nil, &encoder)) do return
	defer sys.ole_release(encoder)
	if win.FAILED(encoder->Initialize(stream, sys.WICBitmapEncoderNoCache)) do return
	frame: ^sys.IWICBitmapFrameEncode
	options: rawptr
	if win.FAILED(encoder->CreateNewFrame(&frame, &options)) do return
	defer sys.ole_release(frame)
	defer sys.ole_release(options)
	requested := format
	if win.FAILED(frame->Initialize(options)) ||
	   win.FAILED(frame->SetSize(u32(bitmap.width), u32(bitmap.height))) ||
	   win.FAILED(frame->SetPixelFormat(&format)) ||
	   format != requested ||
	   win.FAILED(frame->WritePixels(u32(bitmap.height), u32(stride), u32(len(rows)), raw_data(rows))) ||
	   win.FAILED(frame->Commit()) ||
	   win.FAILED(encoder->Commit()) {
		return
	}
	return sys.wic_stream_bytes(stream, allocator)
}

dib_to_png :: proc(dib: []u8, allocator := context.allocator) -> (png: []u8, ok: bool) {
	bitmap, direct := dib_decode_direct(dib, context.temp_allocator)
	if !direct {
		offset := dib_bits_offset(dib) or_return
		file := make([]u8, 14 + len(dib), context.temp_allocator)
		file[0] = 'B'
		file[1] = 'M'
		(cast(^u32le)&file[2])^ = u32le(len(file))
		(cast(^u32le)&file[10])^ = u32le(14 + offset)
		copy(file[14:], dib)
		bitmap = bitmap_decode(file, context.temp_allocator) or_return
	}
	transparent := true
	for i := 3; i < len(bitmap.pixels); i += 4 {
		if bitmap.pixels[i] != 0 {
			transparent = false
			break
		}
	}
	if transparent {
		for i := 3; i < len(bitmap.pixels); i += 4 {
			bitmap.pixels[i] = 0xFF
		}
	}
	return bitmap_encode_png(bitmap, allocator)
}

@(private = "file")
dib_decode_direct :: proc(dib: []u8, allocator: runtime.Allocator) -> (bitmap: Bitmap, ok: bool) {
	if len(dib) < 40 {
		return
	}
	header_size := int((cast(^u32le)&dib[0])^)
	width := int((cast(^i32le)&dib[4])^)
	signed_height := int((cast(^i32le)&dib[8])^)
	bit_count := int((cast(^u16le)&dib[14])^)
	compression := u32((cast(^u32le)&dib[16])^)
	if header_size < 40 || width <= 0 || signed_height == 0 || (bit_count != 24 && bit_count != 32) {
		return
	}
	switch compression {
	case win.BI_RGB:
	case win.BI_BITFIELDS:
		masks_at := 40
		if bit_count != 32 || len(dib) < masks_at + 12 {
			return
		}
		red := u32((cast(^u32le)&dib[masks_at])^)
		green := u32((cast(^u32le)&dib[masks_at + 4])^)
		blue := u32((cast(^u32le)&dib[masks_at + 8])^)
		if red != 0x00FF0000 || green != 0x0000FF00 || blue != 0x000000FF {
			return
		}
	case:
		return
	}
	offset := dib_bits_offset(dib) or_return
	height := abs(signed_height)
	stride := (width * bit_count + 31) / 32 * 4
	if height > (len(dib) - offset) / stride {
		return
	}
	pixels := make([]u8, width * height * 4, allocator)
	step := bit_count / 8
	for y in 0 ..< height {
		source_row := height - 1 - y if signed_height > 0 else y
		source := dib[offset + source_row * stride:]
		target := pixels[y * width * 4:]
		for x in 0 ..< width {
			target[x * 4 + 0] = source[x * step + 0]
			target[x * 4 + 1] = source[x * step + 1]
			target[x * 4 + 2] = source[x * step + 2]
			target[x * 4 + 3] = source[x * step + 3] if step == 4 else 0xFF
		}
	}
	return Bitmap{pixels = pixels, width = width, height = height}, true
}

image_to_dibv5 :: proc(bytes: []u8, allocator := context.allocator) -> (dib: []u8, ok: bool) {
	bitmap := bitmap_decode(bytes, context.allocator) or_return
	defer delete(bitmap.pixels)
	return bitmap_to_dibv5(bitmap, allocator), true
}

bitmap_to_dibv5 :: proc(bitmap: Bitmap, allocator := context.allocator) -> []u8 {
	header_size := size_of(win.BITMAPV5HEADER)
	stride := bitmap.width * 4
	out := make([]u8, header_size + stride * bitmap.height, allocator)
	header := cast(^win.BITMAPV5HEADER)raw_data(out)
	header^ = {
		bV5Size        = u32(header_size),
		bV5Width       = i32(bitmap.width),
		bV5Height      = i32(bitmap.height),
		bV5Planes      = 1,
		bV5BitCount    = 32,
		bV5Compression = win.BI_BITFIELDS,
		bV5SizeImage   = u32(stride * bitmap.height),
		bV5RedMask     = 0x00FF0000,
		bV5GreenMask   = 0x0000FF00,
		bV5BlueMask    = 0x000000FF,
		bV5AlphaMask   = 0xFF000000,
		bV5CSType      = DIB_COLOR_SPACE_SRGB,
		bV5Intent      = DIB_INTENT_IMAGES,
	}
	for row in 0 ..< bitmap.height {
		source := bitmap.pixels[row * stride:][:stride]
		target := out[header_size + (bitmap.height - 1 - row) * stride:][:stride]
		copy(target, source)
	}
	return out
}

@(private = "file")
DIB_COLOR_SPACE_SRGB :: 0x73524742

@(private = "file")
DIB_INTENT_IMAGES :: 4

@(private = "file")
dib_bits_offset :: proc(dib: []u8) -> (offset: int, ok: bool) {
	if len(dib) < 12 {
		return
	}
	header_size := int((cast(^u32le)&dib[0])^)
	if header_size == 12 {
		bit_count := int((cast(^u16le)&dib[10])^)
		entries := 1 << uint(bit_count) if bit_count <= 8 else 0
		return 12 + entries * 3, true
	}
	if header_size < 40 || len(dib) < header_size {
		return
	}
	bit_count := int((cast(^u16le)&dib[14])^)
	compression := u32((cast(^u32le)&dib[16])^)
	entries := int((cast(^u32le)&dib[32])^)
	if entries == 0 && bit_count <= 8 {
		entries = 1 << uint(bit_count)
	}
	masks := 0
	switch compression {
	case win.BI_BITFIELDS:
		masks = 12
	case DIB_ALPHA_BITFIELDS:
		masks = 16
	}
	offset = header_size + entries * 4
	if header_size == 40 {
		offset += masks
	} else if masks > 0 {
		width := int((cast(^i32le)&dib[4])^)
		height := abs(int((cast(^i32le)&dib[8])^))
		image := (width * bit_count + 31) / 32 * 4 * height
		if len(dib) - offset - image == masks {
			offset += masks
		}
	}
	return offset, offset <= len(dib)
}

@(private = "file")
DIB_ALPHA_BITFIELDS :: 6
