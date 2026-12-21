#+build windows
package shell

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import win "core:sys/windows"

import "../sys"

OWN_DRAG_FORMAT :: "Kura Own Image"

New_File :: struct {
	path: string,
}

New_Web :: struct {
	url:           string,
	fallback:      []u8,
	fallback_name: string,
}

New_Data :: struct {
	bytes:     []u8,
	file_name: string,
}

New_Item :: union #no_nil {
	New_File,
	New_Web,
	New_Data,
}

Drop_Phase :: enum u8 {
	Enter,
	Over,
	Leave,
	Drop,
}

Drop_Kind :: enum u8 {
	Files,
	Url,
	Image,
}

Drop_Kinds :: bit_set[Drop_Kind;u8]

Drop_Event :: struct {
	phase: Drop_Phase,
	pos:   [2]f32,
	kinds: Drop_Kinds,
	items: []New_Item,
}

Drop_Handler :: #type proc(user: rawptr, event: Drop_Event)

Drop_Target :: struct {
	using com:  sys.ole_IDropTarget,
	refs:       i32,
	ctx:        runtime.Context,
	window:     win.HWND,
	handler:    Drop_Handler,
	user:       rawptr,
	kinds:      Drop_Kinds,
	entered:    bool,
	last:       [2]i32,
	helper:     ^sys.ole_IDropTargetHelper,
}

Data_Object :: struct {
	using com: sys.ole_IDataObject,
	refs:      i32,
	ctx:       runtime.Context,
	entries:   [dynamic]Data_Entry,
}

Data_Entry :: struct {
	format: u32,
	index:  i32,
	bytes:  []u8,
	stream: bool,
}

Drag_Image :: struct {
	bitmap: Bitmap,
	anchor: [2]int,
}

Drag_Step :: enum u8 {
	Continue,
	Drop,
	Cancel,
}

Drag_Decide :: #type proc(user: rawptr, escape: bool, keys: u32) -> Drag_Step

Drag_Result :: enum u8 {
	Dropped,
	Refused,
	Cancelled,
	Failed,
}

Drop_Source :: struct {
	using com: sys.ole_IDropSource,
	refs:      i32,
	ctx:       runtime.Context,
	data:      ^Data_Object,
	decide:    Drag_Decide,
	user:      rawptr,
}

@(private = "file")
IMAGE_EXTENSIONS := [?]string{"png", "jpg", "jpeg", "jfif", "gif", "webp", "bmp", "dib", "tif", "tiff", "heic", "heif", "avif", "ico"}

@(private = "file")
STREAM_LIMIT :: 1 << 30

ole_init :: proc() -> bool {
	return sys.ole_succeeded(sys.ole_OleInitialize(nil))
}

ole_shutdown :: proc() {
	sys.ole_OleUninitialize()
}

new_item_label :: proc(item: New_Item) -> (label: string) {
	switch v in item {
	case New_File:
		label = base_name(v.path)
	case New_Web:
		rest := v.url[strings.index(v.url, "://") + 3:]
		if cut := strings.index_any(rest, "?#"); cut >= 0 {
			rest = rest[:cut]
		}
		slash := strings.index_byte(rest, '/')
		host := rest if slash < 0 else rest[:slash]
		last := base_name(rest[slash + 1:]) if slash >= 0 else ""
		label = percent_decode(last if last != "" else host, context.temp_allocator)
	case New_Data:
		label = v.file_name if v.file_name != "" else "pasted image"
	}
	return
}

new_item_destroy :: proc(item: New_Item, allocator := context.allocator) {
	switch v in item {
	case New_File:
		delete(v.path, allocator)
	case New_Web:
		delete(v.url, allocator)
		delete(v.fallback, allocator)
		delete(v.fallback_name, allocator)
	case New_Data:
		delete(v.bytes, allocator)
		delete(v.file_name, allocator)
	}
}

new_items_destroy :: proc(items: ^[dynamic]New_Item) {
	for item in items {
		new_item_destroy(item, items.allocator)
	}
	delete(items^)
	items^ = nil
}

read_data_object :: proc(data: ^sys.ole_IDataObject, allocator := context.allocator) -> [dynamic]New_Item {
	items := make([dynamic]New_Item, allocator)
	files := read_files(data, allocator)
	if len(files) > 0 {
		for path in files {
			append(&items, New_File{path = path})
		}
		delete(files)
		return items
	}
	delete(files)
	images := read_virtual_images(data, allocator)
	defer delete(images)
	if url, ok := read_url(data, allocator); ok {
		fallback: New_Data
		if len(images) > 0 {
			fallback = images[0]
			for other in images[1:] {
				new_item_destroy(other, allocator)
			}
		} else {
			fallback.bytes, _ = read_bitmap(data, allocator)
		}
		append(&items, New_Web{url = url, fallback = fallback.bytes, fallback_name = fallback.file_name})
		return items
	}
	if len(images) > 0 {
		for image in images {
			append(&items, image)
		}
		return items
	}
	if bytes, ok := read_bitmap(data, allocator); ok {
		append(&items, New_Data{bytes = bytes})
	}
	return items
}

drop_kinds :: proc(data: ^sys.ole_IDataObject) -> Drop_Kinds {
	kinds: Drop_Kinds
	if offers(data, clipboard_format(OWN_DRAG_FORMAT)) {
		return {}
	}
	if offers(data, win.CF_HDROP) {
		return {.Files}
	}
	if offers(data, clipboard_format(sys.ole_CFSTR_INETURLW)) || offers(data, clipboard_format(sys.ole_CFSTR_INETURLA)) {
		kinds += {.Url}
	} else if text, ok := get_bytes(data, win.CF_UNICODETEXT, -1, context.temp_allocator); ok {
		if _, is_url := web_url(utf16_bytes_to_string(text, context.temp_allocator)); is_url {
			kinds += {.Url}
		}
	}
	if offers(data, clipboard_format(sys.ole_CFSTR_PNG)) || offers(data, win.CF_DIBV5) || offers(data, win.CF_DIB) {
		kinds += {.Image}
	} else {
		for descriptor in read_descriptors(data, context.temp_allocator) {
			if is_image_name(descriptor.name) {
				kinds += {.Image}
				break
			}
		}
	}
	return kinds
}

drop_effect :: proc(allowed: u32, kinds: Drop_Kinds) -> u32 {
	if kinds == {} {
		return sys.ole_DROPEFFECT_NONE
	}
	if allowed & sys.ole_DROPEFFECT_COPY != 0 {
		return sys.ole_DROPEFFECT_COPY
	}
	if allowed & sys.ole_DROPEFFECT_LINK != 0 {
		return sys.ole_DROPEFFECT_LINK
	}
	return sys.ole_DROPEFFECT_NONE
}

drop_target_register :: proc(target: ^Drop_Target, window: rawptr, handler: Drop_Handler, user: rawptr) -> bool {
	target^ = Drop_Target {
		com     = {vtbl = &drop_target_vtbl},
		refs    = 1,
		ctx     = context,
		window  = win.HWND(window),
		handler = handler,
		user    = user,
	}
	win.CoCreateInstance(&sys.ole_CLSID_DragDropHelper, nil, win.CLSCTX_INPROC_SERVER, &sys.ole_IID_IDropTargetHelper, cast(^rawptr)&target.helper)
	return sys.ole_succeeded(sys.ole_RegisterDragDrop(target.window, &target.com))
}

drop_target_revoke :: proc(target: ^Drop_Target) {
	sys.ole_RevokeDragDrop(target.window)
	sys.ole_release(target.helper)
	target.helper = nil
}

data_object_create :: proc() -> ^Data_Object {
	object := new(Data_Object)
	object.vtbl = &data_object_vtbl
	object.refs = 1
	object.ctx = context
	object.entries = make([dynamic]Data_Entry)
	return object
}

data_object_put :: proc(object: ^Data_Object, format: u32, bytes: []u8, index: i32 = -1, stream := false) {
	context = object.ctx
	for &entry in object.entries {
		if entry.format == format && entry.index == index {
			delete(entry.bytes)
			entry.bytes = clone_bytes(bytes, context.allocator)
			entry.stream = stream
			return
		}
	}
	append(&object.entries, Data_Entry{format = format, index = index, bytes = clone_bytes(bytes, context.allocator), stream = stream})
}

data_object_release :: proc(object: ^Data_Object) {
	sys.ole_release(object)
}

drag_data_object :: proc(paths: []string, image: Maybe(Drag_Image) = nil) -> ^Data_Object {
	object := data_object_create()
	data_object_put(object, win.CF_HDROP, hdrop_bytes(paths, context.temp_allocator))
	data_object_put(object, clipboard_format(sys.ole_CFSTR_PREFERREDDROPEFFECT), u32_bytes(sys.ole_DROPEFFECT_COPY, context.temp_allocator))
	data_object_put(object, clipboard_format(OWN_DRAG_FORMAT), {1})
	if picture, ok := image.?; ok {
		attach_drag_image(object, picture)
	}
	return object
}

drag_source_init :: proc(source: ^Drop_Source, data: ^Data_Object, decide: Drag_Decide, user: rawptr) {
	source^ = Drop_Source {
		com    = {vtbl = &drop_source_vtbl},
		refs   = 1,
		ctx    = context,
		data   = data,
		decide = decide,
		user   = user,
	}
}

drag_files :: proc(paths: []string, image: Maybe(Drag_Image), decide: Drag_Decide, user: rawptr) -> Drag_Result {
	data := drag_data_object(paths, image)
	defer data_object_release(data)
	source: Drop_Source
	drag_source_init(&source, data, decide, user)
	effect: u32
	switch sys.ole_DoDragDrop(&data.com, &source.com, sys.ole_DROPEFFECT_COPY, &effect) {
	case sys.ole_DRAGDROP_S_DROP:
		return .Dropped if effect != sys.ole_DROPEFFECT_NONE else .Refused
	case sys.ole_DRAGDROP_S_CANCEL:
		return .Cancelled
	}
	return .Failed
}

@(private)
percent_decode :: proc(text: string, allocator: runtime.Allocator) -> string {
	if strings.index_byte(text, '%') < 0 {
		return text
	}
	out := make([dynamic]u8, 0, len(text), allocator)
	for i := 0; i < len(text); i += 1 {
		if text[i] == '%' && i + 2 < len(text) {
			high, high_ok := hex_digit(text[i + 1])
			low, low_ok := hex_digit(text[i + 2])
			if high_ok && low_ok {
				append(&out, high << 4 | low)
				i += 2
				continue
			}
		}
		append(&out, text[i])
	}
	return string(out[:])
}

@(private = "file")
hex_digit :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	case 'A' ..= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

@(private)
base_name :: proc(path: string) -> string {
	cut := strings.last_index_any(path, `\/`)
	return path[cut + 1:]
}

@(private)
clone_bytes :: proc(bytes: []u8, allocator: runtime.Allocator) -> []u8 {
	if bytes == nil {
		return nil
	}
	out := make([]u8, len(bytes), allocator)
	copy(out, bytes)
	return out
}

@(private)
utf16_bytes_to_string :: proc(bytes: []u8, allocator: runtime.Allocator) -> string {
	units := mem.slice_data_cast([]u16, bytes[:len(bytes) &~ 1])
	for unit, i in units {
		if unit == 0 {
			units = units[:i]
			break
		}
	}
	text, _ := win.utf16_to_utf8(units, allocator)
	return text
}

@(private = "file")
ansi_bytes_to_string :: proc(bytes: []u8, allocator: runtime.Allocator) -> string {
	length := 0
	for length < len(bytes) && bytes[length] != 0 {
		length += 1
	}
	if length == 0 {
		return ""
	}
	count := win.MultiByteToWideChar(win.CP_ACP, 0, raw_data(bytes), i32(length), nil, 0)
	if count <= 0 {
		return ""
	}
	wide := make([]u16, int(count), context.temp_allocator)
	win.MultiByteToWideChar(win.CP_ACP, 0, raw_data(bytes), i32(length), raw_data(wide), count)
	text, _ := win.utf16_to_utf8(wide, allocator)
	return text
}

@(private = "file")
offers :: proc(data: ^sys.ole_IDataObject, format: u32) -> bool {
	etc := sys.ole_FORMATETC {
		cfFormat = sys.ole_CLIPFORMAT(format),
		dwAspect = sys.ole_DVASPECT_CONTENT,
		lindex   = -1,
		tymed    = sys.ole_TYMED_HGLOBAL,
	}
	return data->QueryGetData(&etc) == sys.ole_S_OK
}

@(private = "file")
get_bytes :: proc(data: ^sys.ole_IDataObject, format: u32, index: i32, allocator: runtime.Allocator, size_hint := -1) -> ([]u8, bool) {
	etc := sys.ole_FORMATETC {
		cfFormat = sys.ole_CLIPFORMAT(format),
		dwAspect = sys.ole_DVASPECT_CONTENT,
		lindex   = index,
		tymed    = sys.ole_TYMED_HGLOBAL | sys.ole_TYMED_ISTREAM,
	}
	medium: sys.ole_STGMEDIUM
	if !sys.ole_succeeded(data->GetData(&etc, &medium)) {
		return nil, false
	}
	defer sys.ole_ReleaseStgMedium(&medium)
	switch medium.tymed {
	case sys.ole_TYMED_HGLOBAL:
		return global_bytes(medium.hGlobal, allocator, size_hint)
	case sys.ole_TYMED_ISTREAM:
		return stream_bytes(medium.pstm, allocator, size_hint)
	}
	return nil, false
}

@(private = "file")
stream_bytes :: proc(stream: ^win.IStream, allocator: runtime.Allocator, size_hint: int) -> ([]u8, bool) {
	if stream == nil {
		return nil, false
	}
	stream->Seek(0, 0, nil)
	limit := min(size_hint, STREAM_LIMIT) if size_hint >= 0 else STREAM_LIMIT
	out := make([dynamic]u8, 0, min(limit, 1 << 20), allocator)
	chunk: [64 * 1024]u8
	for len(out) < limit {
		read: u32
		hr := stream->Read(&chunk[0], u32(min(len(chunk), limit - len(out))), &read)
		if !sys.ole_succeeded(hr) {
			delete(out)
			return nil, false
		}
		if read == 0 {
			break
		}
		append(&out, ..chunk[:read])
		if hr == sys.ole_S_FALSE {
			break
		}
	}
	if len(out) == 0 {
		delete(out)
		return nil, false
	}
	return out[:], true
}

@(private = "file")
read_files :: proc(data: ^sys.ole_IDataObject, allocator: runtime.Allocator) -> [dynamic]string {
	paths := make([dynamic]string, allocator)
	bytes, ok := get_bytes(data, win.CF_HDROP, -1, context.temp_allocator)
	if !ok || len(bytes) < size_of(sys.ole_DROPFILES) {
		return paths
	}
	header := cast(^sys.ole_DROPFILES)raw_data(bytes)
	at := int(header.pFiles)
	if at > len(bytes) {
		return paths
	}
	list := bytes[at:]
	if header.fWide {
		units := mem.slice_data_cast([]u16, list[:len(list) &~ 1])
		start := 0
		for unit, i in units {
			if unit != 0 {
				continue
			}
			if i == start {
				break
			}
			path, _ := win.utf16_to_utf8(units[start:i], allocator)
			append(&paths, path)
			start = i + 1
		}
	} else {
		start := 0
		for b, i in list {
			if b != 0 {
				continue
			}
			if i == start {
				break
			}
			append(&paths, ansi_bytes_to_string(list[start:i + 1], allocator))
			start = i + 1
		}
	}
	return paths
}

@(private = "file")
Descriptor :: struct {
	name: string,
	size: int,
}

@(private = "file")
read_descriptors :: proc(data: ^sys.ole_IDataObject, allocator: runtime.Allocator) -> [dynamic]Descriptor {
	descriptors := make([dynamic]Descriptor, allocator)
	if bytes, ok := get_bytes(data, clipboard_format(sys.ole_CFSTR_FILEDESCRIPTORW), -1, context.temp_allocator); ok && len(bytes) >= 4 {
		count := int((cast(^u32le)raw_data(bytes))^)
		stride := size_of(sys.ole_FILEDESCRIPTORW)
		for i in 0 ..< count {
			at := 4 + i * stride
			if at + stride > len(bytes) {
				break
			}
			descriptor := cast(^sys.ole_FILEDESCRIPTORW)&bytes[at]
			name := utf16_bytes_to_string(mem.slice_to_bytes(descriptor.cFileName[:]), allocator)
			append(&descriptors, Descriptor{name = name, size = descriptor_size(descriptor.dwFlags, descriptor.nFileSizeHigh, descriptor.nFileSizeLow)})
		}
		return descriptors
	}
	if bytes, ok := get_bytes(data, clipboard_format(sys.ole_CFSTR_FILEDESCRIPTORA), -1, context.temp_allocator); ok && len(bytes) >= 4 {
		count := int((cast(^u32le)raw_data(bytes))^)
		stride := size_of(sys.ole_FILEDESCRIPTORA)
		for i in 0 ..< count {
			at := 4 + i * stride
			if at + stride > len(bytes) {
				break
			}
			descriptor := cast(^sys.ole_FILEDESCRIPTORA)&bytes[at]
			name := ansi_bytes_to_string(descriptor.cFileName[:], allocator)
			append(&descriptors, Descriptor{name = name, size = descriptor_size(descriptor.dwFlags, descriptor.nFileSizeHigh, descriptor.nFileSizeLow)})
		}
	}
	return descriptors
}

@(private = "file")
descriptor_size :: proc(flags: u32, high: u32, low: u32) -> int {
	if flags & sys.ole_FD_FILESIZE == 0 {
		return -1
	}
	return int(high) << 32 | int(low)
}

@(private = "file")
is_image_name :: proc(name: string) -> bool {
	dot := strings.last_index_byte(name, '.')
	if dot < 0 {
		return false
	}
	ext := name[dot + 1:]
	for known in IMAGE_EXTENSIONS {
		if strings.equal_fold(ext, known) {
			return true
		}
	}
	return false
}

@(private = "file")
read_virtual_images :: proc(data: ^sys.ole_IDataObject, allocator: runtime.Allocator) -> [dynamic]New_Data {
	images := make([dynamic]New_Data, allocator)
	contents := clipboard_format(sys.ole_CFSTR_FILECONTENTS)
	for descriptor, index in read_descriptors(data, context.temp_allocator) {
		name := base_name(descriptor.name)
		if !is_image_name(name) {
			continue
		}
		bytes, ok := get_bytes(data, contents, i32(index), allocator, descriptor.size)
		if !ok {
			continue
		}
		if descriptor.size < 0 {
			bytes = bytes[:png_length(bytes)]
		}
		append(&images, New_Data{bytes = bytes, file_name = strings.clone(name, allocator)})
	}
	return images
}

@(private = "file")
read_url :: proc(data: ^sys.ole_IDataObject, allocator: runtime.Allocator) -> (string, bool) {
	candidates: [3]string
	if bytes, ok := get_bytes(data, clipboard_format(sys.ole_CFSTR_INETURLW), -1, context.temp_allocator); ok {
		candidates[0] = utf16_bytes_to_string(bytes, context.temp_allocator)
	}
	if bytes, ok := get_bytes(data, clipboard_format(sys.ole_CFSTR_INETURLA), -1, context.temp_allocator); ok {
		candidates[1] = ansi_bytes_to_string(bytes, context.temp_allocator)
	}
	if bytes, ok := get_bytes(data, win.CF_UNICODETEXT, -1, context.temp_allocator); ok {
		candidates[2] = utf16_bytes_to_string(bytes, context.temp_allocator)
	}
	for candidate in candidates {
		if url, ok := web_url(candidate); ok {
			return strings.clone(url, allocator), true
		}
	}
	return "", false
}

@(private = "file")
read_bitmap :: proc(data: ^sys.ole_IDataObject, allocator: runtime.Allocator) -> ([]u8, bool) {
	if png, ok := get_bytes(data, clipboard_format(sys.ole_CFSTR_PNG), -1, allocator); ok {
		if image_kind(png) == .Png {
			return png[:png_length(png)], true
		}
		delete(png, allocator)
	}
	for format in ([]u32{win.CF_DIBV5, win.CF_DIB}) {
		if dib, ok := get_bytes(data, format, -1, context.temp_allocator); ok {
			if png, encoded := dib_to_png(dib, allocator); encoded {
				return png, true
			}
		}
	}
	return nil, false
}

@(private = "file")
attach_drag_image :: proc(object: ^Data_Object, image: Drag_Image) {
	bitmap := image.bitmap
	helper: ^sys.ole_IDragSourceHelper2
	if !sys.ole_succeeded(win.CoCreateInstance(&sys.ole_CLSID_DragDropHelper, nil, win.CLSCTX_INPROC_SERVER, &sys.ole_IID_IDragSourceHelper2, cast(^rawptr)&helper)) {
		return
	}
	defer sys.ole_release(helper)
	helper->SetFlags(sys.ole_DSH_ALLOWDROPDESCRIPTIONTEXT)
	info := win.BITMAPINFO {
		bmiHeader = {
			biSize = size_of(win.BITMAPINFOHEADER),
			biWidth = i32(bitmap.width),
			biHeight = -i32(bitmap.height),
			biPlanes = 1,
			biBitCount = 32,
			biCompression = win.BI_RGB,
		},
	}
	bits: rawptr
	handle := win.CreateDIBSection(nil, &info, win.DIB_RGB_COLORS, &bits, nil, 0)
	if handle == nil {
		return
	}
	target := mem.slice_ptr(cast([^]u8)bits, bitmap.width * bitmap.height * 4)
	for i := 0; i < len(target); i += 4 {
		alpha := u32(bitmap.pixels[i + 3])
		target[i + 0] = u8(u32(bitmap.pixels[i + 0]) * alpha / 255)
		target[i + 1] = u8(u32(bitmap.pixels[i + 1]) * alpha / 255)
		target[i + 2] = u8(u32(bitmap.pixels[i + 2]) * alpha / 255)
		target[i + 3] = u8(alpha)
	}
	drag := sys.ole_SHDRAGIMAGE {
		sizeDragImage = {i32(bitmap.width), i32(bitmap.height)},
		ptOffset      = {i32(image.anchor.x), i32(image.anchor.y)},
		hbmpDragImage = handle,
		crColorKey    = win.CLR_NONE,
	}
	if !sys.ole_succeeded(helper->InitializeFromBitmap(&drag, &object.com)) {
		win.DeleteObject(win.HGDIOBJ(handle))
	}
}

@(private = "file")
find_entry :: proc(object: ^Data_Object, format: ^sys.ole_FORMATETC) -> ^Data_Entry {
	for &entry in object.entries {
		if u32(format.cfFormat) != entry.format {
			continue
		}
		if entry.index >= 0 && format.lindex != entry.index {
			continue
		}
		return &entry
	}
	return nil
}

@(private = "file")
answer_interface :: proc "contextless" (this: ^win.IUnknown, wanted: win.REFIID, out: ^rawptr, own: win.GUID) -> win.HRESULT {
	if out == nil {
		return sys.ole_E_POINTER
	}
	if wanted^ != win.IUnknown_UUID^ && wanted^ != own {
		out^ = nil
		return sys.ole_E_NOINTERFACE
	}
	out^ = this
	this->AddRef()
	return sys.ole_S_OK
}

@(private = "file")
data_object_vtbl := sys.ole_IDataObject_Vtbl {
	iunknown = {QueryInterface = data_object_query_interface, AddRef = data_object_add_ref, Release = data_object_release_ref},
	GetData = data_object_get_data,
	GetDataHere = data_object_get_data_here,
	QueryGetData = data_object_query_get_data,
	GetCanonicalFormatEtc = data_object_get_canonical,
	SetData = data_object_set_data,
	EnumFormatEtc = data_object_enum_formats,
	DAdvise = data_object_advise,
	DUnadvise = data_object_unadvise,
	EnumDAdvise = data_object_enum_advise,
}

@(private = "file")
data_object_query_interface :: proc "system" (this: ^win.IUnknown, riid: win.REFIID, out: ^rawptr) -> win.HRESULT {
	return answer_interface(this, riid, out, sys.ole_IID_IDataObject)
}

@(private = "file")
data_object_add_ref :: proc "system" (this: ^win.IUnknown) -> win.ULONG {
	object := cast(^Data_Object)this
	return win.ULONG(intrinsics.atomic_add(&object.refs, 1) + 1)
}

@(private = "file")
data_object_release_ref :: proc "system" (this: ^win.IUnknown) -> win.ULONG {
	object := cast(^Data_Object)this
	left := intrinsics.atomic_sub(&object.refs, 1) - 1
	if left == 0 {
		context = object.ctx
		for entry in object.entries {
			delete(entry.bytes)
		}
		delete(object.entries)
		free(object)
	}
	return win.ULONG(max(left, 0))
}

@(private = "file")
data_object_get_data :: proc "system" (this: ^sys.ole_IDataObject, format: ^sys.ole_FORMATETC, medium: ^sys.ole_STGMEDIUM) -> win.HRESULT {
	object := cast(^Data_Object)this
	context = object.ctx
	if format == nil || medium == nil {
		return sys.ole_E_INVALIDARG
	}
	entry := find_entry(object, format)
	if entry == nil {
		return sys.ole_DV_E_FORMATETC
	}
	wants_stream := format.tymed & sys.ole_TYMED_ISTREAM != 0
	wants_global := format.tymed & sys.ole_TYMED_HGLOBAL != 0
	if wants_stream && (entry.stream || !wants_global) {
		stream := sys.ole_SHCreateMemStream(raw_data(entry.bytes), u32(len(entry.bytes)))
		if stream == nil {
			return sys.ole_E_OUTOFMEMORY
		}
		medium^ = {tymed = sys.ole_TYMED_ISTREAM}
		medium.pstm = stream
		return sys.ole_S_OK
	}
	if !wants_global {
		return sys.ole_DV_E_TYMED
	}
	memory := global_from_bytes(entry.bytes)
	if memory == nil {
		return sys.ole_E_OUTOFMEMORY
	}
	medium^ = {tymed = sys.ole_TYMED_HGLOBAL}
	medium.hGlobal = memory
	return sys.ole_S_OK
}

@(private = "file")
data_object_get_data_here :: proc "system" (this: ^sys.ole_IDataObject, format: ^sys.ole_FORMATETC, medium: ^sys.ole_STGMEDIUM) -> win.HRESULT {
	return sys.ole_E_NOTIMPL
}

@(private = "file")
data_object_query_get_data :: proc "system" (this: ^sys.ole_IDataObject, format: ^sys.ole_FORMATETC) -> win.HRESULT {
	object := cast(^Data_Object)this
	context = object.ctx
	if format == nil {
		return sys.ole_E_INVALIDARG
	}
	entry := find_entry(object, format)
	if entry == nil {
		return sys.ole_DV_E_FORMATETC
	}
	if format.tymed & (sys.ole_TYMED_HGLOBAL | sys.ole_TYMED_ISTREAM) == 0 {
		return sys.ole_DV_E_TYMED
	}
	return sys.ole_S_OK
}

@(private = "file")
data_object_get_canonical :: proc "system" (this: ^sys.ole_IDataObject, format_in: ^sys.ole_FORMATETC, format_out: ^sys.ole_FORMATETC) -> win.HRESULT {
	if format_out == nil {
		return sys.ole_E_INVALIDARG
	}
	if format_in != nil {
		format_out^ = format_in^
	}
	format_out.ptd = nil
	return sys.ole_DATA_S_SAMEFORMATETC
}

@(private = "file")
data_object_set_data :: proc "system" (this: ^sys.ole_IDataObject, format: ^sys.ole_FORMATETC, medium: ^sys.ole_STGMEDIUM, release: win.BOOL) -> win.HRESULT {
	object := cast(^Data_Object)this
	context = object.ctx
	if format == nil || medium == nil {
		return sys.ole_E_INVALIDARG
	}
	bytes: []u8
	ok: bool
	switch medium.tymed {
	case sys.ole_TYMED_HGLOBAL:
		bytes, ok = global_bytes(medium.hGlobal, context.temp_allocator)
	case sys.ole_TYMED_ISTREAM:
		bytes, ok = stream_bytes(medium.pstm, context.temp_allocator, -1)
	case:
		return sys.ole_DV_E_TYMED
	}
	if !ok {
		bytes = nil
	}
	data_object_put(object, u32(format.cfFormat), bytes, format.lindex if format.lindex >= 0 else -1, medium.tymed == sys.ole_TYMED_ISTREAM)
	if release {
		sys.ole_ReleaseStgMedium(medium)
	}
	return sys.ole_S_OK
}

@(private = "file")
data_object_enum_formats :: proc "system" (this: ^sys.ole_IDataObject, direction: u32, out: ^^sys.ole_IEnumFORMATETC) -> win.HRESULT {
	object := cast(^Data_Object)this
	context = object.ctx
	if out == nil {
		return sys.ole_E_INVALIDARG
	}
	if direction != 1 {
		out^ = nil
		return sys.ole_E_NOTIMPL
	}
	formats := make([]sys.ole_FORMATETC, max(len(object.entries), 1), context.temp_allocator)
	for entry, i in object.entries {
		formats[i] = {
			cfFormat = sys.ole_CLIPFORMAT(entry.format),
			dwAspect = sys.ole_DVASPECT_CONTENT,
			lindex   = entry.index,
			tymed    = sys.ole_TYMED_ISTREAM if entry.stream else sys.ole_TYMED_HGLOBAL,
		}
	}
	return sys.ole_SHCreateStdEnumFmtEtc(u32(len(object.entries)), raw_data(formats), out)
}

@(private = "file")
data_object_advise :: proc "system" (this: ^sys.ole_IDataObject, format: ^sys.ole_FORMATETC, flags: u32, sink: rawptr, connection: ^u32) -> win.HRESULT {
	return sys.ole_OLE_E_ADVISENOTSUPPORTED
}

@(private = "file")
data_object_unadvise :: proc "system" (this: ^sys.ole_IDataObject, connection: u32) -> win.HRESULT {
	return sys.ole_OLE_E_ADVISENOTSUPPORTED
}

@(private = "file")
data_object_enum_advise :: proc "system" (this: ^sys.ole_IDataObject, out: ^rawptr) -> win.HRESULT {
	return sys.ole_OLE_E_ADVISENOTSUPPORTED
}

@(private = "file")
drop_source_vtbl := sys.ole_IDropSource_Vtbl {
	iunknown = {QueryInterface = drop_source_query_interface, AddRef = drop_source_add_ref, Release = drop_source_release},
	QueryContinueDrag = drop_source_query_continue,
	GiveFeedback = drop_source_give_feedback,
}

@(private = "file")
drop_source_query_interface :: proc "system" (this: ^win.IUnknown, riid: win.REFIID, out: ^rawptr) -> win.HRESULT {
	return answer_interface(this, riid, out, sys.ole_IID_IDropSource)
}

@(private = "file")
drop_source_add_ref :: proc "system" (this: ^win.IUnknown) -> win.ULONG {
	return win.ULONG(intrinsics.atomic_add(&(cast(^Drop_Source)this).refs, 1) + 1)
}

@(private = "file")
drop_source_release :: proc "system" (this: ^win.IUnknown) -> win.ULONG {
	return win.ULONG(max(intrinsics.atomic_sub(&(cast(^Drop_Source)this).refs, 1) - 1, 0))
}

@(private = "file")
drop_source_query_continue :: proc "system" (this: ^sys.ole_IDropSource, escape_pressed: win.BOOL, key_state: u32) -> win.HRESULT {
	source := cast(^Drop_Source)this
	context = source.ctx
	switch source.decide(source.user, bool(escape_pressed), key_state) {
	case .Drop:
		return sys.ole_DRAGDROP_S_DROP
	case .Cancel:
		return sys.ole_DRAGDROP_S_CANCEL
	case .Continue:
	}
	return sys.ole_S_OK
}

@(private = "file")
drop_source_give_feedback :: proc "system" (this: ^sys.ole_IDropSource, effect: u32) -> win.HRESULT {
	source := cast(^Drop_Source)this
	context = source.ctx
	layered := sys.ole_FORMATETC {
		cfFormat = sys.ole_CLIPFORMAT(clipboard_format(sys.ole_CFSTR_IS_SHOWING_LAYERED)),
		lindex   = -1,
	}
	if entry := find_entry(source.data, &layered); entry != nil && len(entry.bytes) >= 4 && (cast(^u32le)raw_data(entry.bytes))^ != 0 {
		win.SetCursor(win.LoadCursorW(nil, cast(win.LPCWSTR)win._IDC_ARROW))
		return sys.ole_S_OK
	}
	return sys.ole_DRAGDROP_S_USEDEFAULTCURSORS
}

@(private = "file")
drop_target_vtbl := sys.ole_IDropTarget_Vtbl {
	iunknown = {QueryInterface = drop_target_query_interface, AddRef = drop_target_add_ref, Release = drop_target_release},
	DragEnter = drop_target_drag_enter,
	DragOver = drop_target_drag_over,
	DragLeave = drop_target_drag_leave,
	Drop = drop_target_drop,
}

@(private = "file")
drop_target_query_interface :: proc "system" (this: ^win.IUnknown, riid: win.REFIID, out: ^rawptr) -> win.HRESULT {
	return answer_interface(this, riid, out, sys.ole_IID_IDropTarget)
}

@(private = "file")
drop_target_add_ref :: proc "system" (this: ^win.IUnknown) -> win.ULONG {
	return win.ULONG(intrinsics.atomic_add(&(cast(^Drop_Target)this).refs, 1) + 1)
}

@(private = "file")
drop_target_release :: proc "system" (this: ^win.IUnknown) -> win.ULONG {
	return win.ULONG(max(intrinsics.atomic_sub(&(cast(^Drop_Target)this).refs, 1) - 1, 0))
}

@(private = "file")
client_point :: proc(target: ^Drop_Target, pt: sys.ole_POINTL) -> [2]i32 {
	point := win.POINT{pt.x, pt.y}
	win.ScreenToClient(target.window, &point)
	return {point.x, point.y}
}

@(private = "file")
send :: proc(target: ^Drop_Target, phase: Drop_Phase, at: [2]i32, items: []New_Item = nil) {
	target.handler(target.user, Drop_Event{phase = phase, pos = {f32(at.x), f32(at.y)}, kinds = target.kinds, items = items})
}

@(private = "file")
drop_target_drag_enter :: proc "system" (this: ^sys.ole_IDropTarget, data: ^sys.ole_IDataObject, key_state: u32, pt: sys.ole_POINTL, effect: ^u32) -> win.HRESULT {
	target := cast(^Drop_Target)this
	context = target.ctx
	if effect == nil || data == nil {
		return sys.ole_E_INVALIDARG
	}
	target.kinds = drop_kinds(data)
	effect^ = drop_effect(effect^, target.kinds)
	screen := win.POINT{pt.x, pt.y}
	if target.helper != nil {
		target.helper->DragEnter(target.window, data, &screen, effect^)
	}
	target.entered = effect^ != sys.ole_DROPEFFECT_NONE
	target.last = client_point(target, pt)
	if target.entered {
		send(target, .Enter, target.last)
	}
	return sys.ole_S_OK
}

@(private = "file")
drop_target_drag_over :: proc "system" (this: ^sys.ole_IDropTarget, key_state: u32, pt: sys.ole_POINTL, effect: ^u32) -> win.HRESULT {
	target := cast(^Drop_Target)this
	context = target.ctx
	if effect == nil {
		return sys.ole_E_INVALIDARG
	}
	effect^ = drop_effect(effect^, target.kinds)
	screen := win.POINT{pt.x, pt.y}
	if target.helper != nil {
		target.helper->DragOver(&screen, effect^)
	}
	at := client_point(target, pt)
	if target.entered && at != target.last {
		target.last = at
		send(target, .Over, at)
	}
	return sys.ole_S_OK
}

@(private = "file")
drop_target_drag_leave :: proc "system" (this: ^sys.ole_IDropTarget) -> win.HRESULT {
	target := cast(^Drop_Target)this
	context = target.ctx
	if target.helper != nil {
		target.helper->DragLeave()
	}
	if target.entered {
		send(target, .Leave, target.last)
	}
	target.entered = false
	target.kinds = {}
	return sys.ole_S_OK
}

@(private = "file")
drop_target_drop :: proc "system" (this: ^sys.ole_IDropTarget, data: ^sys.ole_IDataObject, key_state: u32, pt: sys.ole_POINTL, effect: ^u32) -> win.HRESULT {
	target := cast(^Drop_Target)this
	context = target.ctx
	if effect == nil || data == nil {
		return sys.ole_E_INVALIDARG
	}
	effect^ = drop_effect(effect^, target.kinds)
	screen := win.POINT{pt.x, pt.y}
	if target.helper != nil {
		target.helper->Drop(data, &screen, effect^)
	}
	at := client_point(target, pt)
	items: [dynamic]New_Item
	if effect^ != sys.ole_DROPEFFECT_NONE {
		items = read_data_object(data, context.allocator)
	}
	if len(items) > 0 {
		send(target, .Drop, at, items[:])
	} else {
		effect^ = sys.ole_DROPEFFECT_NONE
		if target.entered {
			send(target, .Leave, at)
		}
	}
	new_items_destroy(&items)
	target.entered = false
	target.kinds = {}
	return sys.ole_S_OK
}
