#+build windows
package shell

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"

import "../sys"
import "../video"

FOLDER_NOT_ADDED :: "Kura adds files, not folders"

FILE_NOT_OPENED :: "That file can't be opened"

PNG_NOT_WRITTEN :: "Couldn't turn that picture into a PNG"

GIF_NOT_WRITTEN :: "Couldn't write the GIF"

NEEDS_HEVC :: "Windows needs the HEVC Video Extensions from the Microsoft Store to read that picture"

NEEDS_AV1 :: "Windows needs the AV1 Video Extension from the Microsoft Store to read that picture"

CONVERT_LEFTOVER_AGE :: 24 * time.Hour

@(private = "file")
BAND_ROWS :: 512

@(private = "file")
HEAD_BYTES :: 12

Convert_Job :: struct {
	id:    u64,
	video: bool,
	path:  string,
	data:  []u8,
}

Convert_Result :: struct {
	id:    u64,
	path:  string,
	error: string,
}

Converter_Desc :: struct {
	folder:      string,
	unsupported: string,
	user:        rawptr,
	done:        proc(user: rawptr, result: Convert_Result),
	step:        proc(user: rawptr, id: u64, done, total: int) -> (go_on: bool),
}

Converter :: struct {
	desc:    Converter_Desc,
	mutex:   sync.Mutex,
	cond:    sync.Cond,
	worker:  ^thread.Thread,
	next:    Maybe(Convert_Job),
	working: bool,
	closed:  bool,
	stopped: bool,
	output:  string,
}

converter_open :: proc(c: ^Converter, desc: Converter_Desc) {
	context.allocator = runtime.heap_allocator()
	c.desc = desc
	c.desc.folder = strings.clone(desc.folder)
	c.worker = thread.create_and_start_with_poly_data(c, converter_work)
}

converter_close :: proc(c: ^Converter) {
	if c.worker == nil do return
	context.allocator = runtime.heap_allocator()
	converter_stop(c)
	sync.mutex_lock(&c.mutex)
	c.closed = true
	sync.cond_signal(&c.cond)
	sync.mutex_unlock(&c.mutex)
	thread.join(c.worker)
	thread.destroy(c.worker)
	converter_tidy(c)
	delete(c.output)
	delete(c.desc.folder)
	c^ = {}
}

converter_start :: proc(c: ^Converter, job: Convert_Job) {
	context.allocator = runtime.heap_allocator()
	job := job
	job.path = strings.clone(job.path)
	job.data = clone_bytes(job.data, context.allocator)
	sync.guard(&c.mutex)
	if waiting, has := c.next.?; has do job_destroy(waiting)
	c.next = job
	sync.cond_signal(&c.cond)
}

converter_stop :: proc(c: ^Converter) {
	context.allocator = runtime.heap_allocator()
	sync.guard(&c.mutex)
	if waiting, has := c.next.?; has do job_destroy(waiting)
	c.next = nil
	sync.atomic_store(&c.stopped, true)
}

converter_busy :: proc(c: ^Converter) -> bool {
	sync.guard(&c.mutex)
	return c.working || c.next != nil
}

converter_tidy :: proc(c: ^Converter) {
	context.allocator = runtime.heap_allocator()
	sync.guard(&c.mutex)
	if c.output == "" do return
	os.remove(c.output)
	if os.exists(c.output) do return
	delete(c.output)
	c.output = ""
}

@(private = "file")
job_destroy :: proc(job: Convert_Job) {
	delete(job.path)
	delete(job.data)
}

@(private = "file")
converter_work :: proc(c: ^Converter) {
	context.allocator = runtime.heap_allocator()
	com := win.SUCCEEDED(win.CoInitializeEx(nil, .MULTITHREADED))
	defer if com do win.CoUninitialize()
	leftovers_remove(c.desc.folder)
	for {
		job := converter_next(c) or_break
		converter_tidy(c)
		result := convert(c, job)
		sync.mutex_lock(&c.mutex)
		stopped := sync.atomic_load(&c.stopped)
		written := result.error == "" && result.path != job.path
		if written && !stopped do c.output = strings.clone(result.path)
		c.working = false
		sync.mutex_unlock(&c.mutex)
		if written && stopped do os.remove(result.path)
		if !stopped do c.desc.done(c.desc.user, result)
		job_destroy(job)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
converter_next :: proc(c: ^Converter) -> (job: Convert_Job, ok: bool) {
	sync.guard(&c.mutex)
	for c.next == nil && !c.closed do sync.cond_wait(&c.cond, &c.mutex)
	job = c.next.? or_return
	c.next = nil
	c.working = true
	sync.atomic_store(&c.stopped, false)
	return job, true
}

@(private = "file")
leftovers_remove :: proc(folder: string) {
	entries, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil do return
	for entry in entries {
		if entry.type == .Regular && time.since(entry.modification_time) > CONVERT_LEFTOVER_AGE do os.remove(entry.fullpath)
	}
}

@(private = "file")
convert :: proc(c: ^Converter, job: Convert_Job) -> (result: Convert_Result) {
	result.id = job.id
	head: [HEAD_BYTES]u8
	known := head[:copy(head[:], job.data)]
	if job.path != "" {
		if os.is_directory(job.path) {
			result.error = FOLDER_NOT_ADDED
			return
		}
		read, opened := file_head(job.path, head[:])
		if !opened {
			result.error = FILE_NOT_OPENED
			return
		}
		known = head[:read]
		if image_kind(known) != .Unknown {
			result.path = job.path
			return
		}
	}
	os.make_directory_all(c.desc.folder)
	path := fmt.tprintf("%s\\%d-%d.%s", c.desc.folder, os.get_pid(), job.id, job.video ? "gif" : "png")
	if job.video {
		result.error = video_to_gif(c, job, path)
	} else {
		result.error = picture_to_png(job, path, &c.stopped)
		if result.error == PICTURE_UNKNOWN do result.error = unreadable_reason(known, c.desc.unsupported)
	}
	if result.error == "" {
		result.path = path
	} else {
		os.remove(path)
	}
	return
}

@(private = "file")
file_head :: proc(path: string, head: []u8) -> (read: int, ok: bool) {
	file, err := os.open(path)
	if err != nil do return
	defer os.close(file)
	count, read_err := os.read(file, head)
	if read_err != nil && read_err != .EOF do return
	return count, true
}

unreadable_reason :: proc(head: []u8, unsupported: string) -> string {
	if len(head) < HEAD_BYTES || string(head[4:8]) != "ftyp" do return unsupported
	switch string(head[8:12]) {
	case "heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1":
		return NEEDS_HEVC
	case "avif", "avis":
		return NEEDS_AV1
	}
	return unsupported
}

@(private = "file")
Gif_Watch :: struct {
	converter: ^Converter,
	id:        u64,
}

@(private = "file")
video_to_gif :: proc(c: ^Converter, job: Convert_Job, path: string) -> string {
	watch := Gif_Watch{c, job.id}
	bytes, problem := video.to_gif(job.path, watch = {user = &watch, step = proc(user: rawptr, done, total: int) -> bool {
		watch := (^Gif_Watch)(user)
		desc := &watch.converter.desc
		if !desc.step(desc.user, watch.id, done, total) do return false
		return !sync.atomic_load(&watch.converter.stopped)
	}})
	if problem != "" do return problem
	defer delete(bytes)
	return os.write_entire_file(path, bytes) == nil ? "" : GIF_NOT_WRITTEN
}

@(private = "file")
PICTURE_UNKNOWN :: "not a picture"

@(private = "file")
Png_Writer :: struct {
	factory:   ^sys.IWICImagingFactory,
	input:     ^sys.IWICStream,
	decoder:   ^sys.IWICBitmapDecoder,
	picture:   ^sys.IWICBitmapFrameDecode,
	palette:   ^sys.IWICPalette,
	converter: ^sys.IWICFormatConverter,
	output:    ^sys.IWICStream,
	encoder:   ^sys.IWICBitmapEncoder,
	frame:     ^sys.IWICBitmapFrameEncode,
}

@(private = "file")
picture_to_png :: proc(job: Convert_Job, path: string, stopped: ^bool) -> string {
	w: Png_Writer
	defer writer_release(&w)
	hr: win.HRESULT
	if w.factory, hr = sys.wic_factory_create(); win.FAILED(hr) do return PNG_NOT_WRITTEN
	if !picture_open(&w, job) do return PICTURE_UNKNOWN
	width, height: u32
	if win.FAILED(w.picture->GetSize(&width, &height)) || width == 0 || height == 0 do return PICTURE_UNKNOWN
	if !png_begin(&w, path, width, height) do return PNG_NOT_WRITTEN
	source: ^sys.IWICBitmapSource = w.picture
	if w.converter != nil do source = w.converter
	for top := u32(0); top < height; top += BAND_ROWS {
		if sync.atomic_load(stopped) do return PNG_NOT_WRITTEN
		band := sys.WICRect{0, i32(top), i32(width), i32(min(height - top, BAND_ROWS))}
		if hr = w.frame->WriteSource(source, &band); win.FAILED(hr) do return hr == sys.WINCODEC_ERR_STREAMWRITE ? PNG_NOT_WRITTEN : PICTURE_UNKNOWN
	}
	if win.FAILED(w.frame->Commit()) || win.FAILED(w.encoder->Commit()) do return PNG_NOT_WRITTEN
	return ""
}

@(private = "file")
picture_open :: proc(w: ^Png_Writer, job: Convert_Job) -> bool {
	if job.path != "" {
		wide := win.utf8_to_wstring(job.path, context.temp_allocator)
		if win.FAILED(w.factory->CreateDecoderFromFilename(wide, nil, win.GENERIC_READ, sys.WICDecodeMetadataCacheOnDemand, &w.decoder)) do return false
	} else {
		if len(job.data) == 0 || win.FAILED(w.factory->CreateStream(&w.input)) do return false
		if win.FAILED(w.input->InitializeFromMemory(raw_data(job.data), u32(len(job.data)))) do return false
		if win.FAILED(w.factory->CreateDecoderFromStream(w.input, nil, sys.WICDecodeMetadataCacheOnDemand, &w.decoder)) do return false
	}
	return win.SUCCEEDED(w.decoder->GetFrame(0, &w.picture))
}

@(private = "file")
png_begin :: proc(w: ^Png_Writer, path: string, width, height: u32) -> bool {
	wide := win.utf8_to_wstring(path, context.temp_allocator)
	if win.FAILED(w.factory->CreateStream(&w.output)) || win.FAILED(w.output->InitializeFromFilename(wide, win.GENERIC_WRITE)) do return false
	if win.FAILED(w.factory->CreateEncoder(&sys.GUID_ContainerFormatPng, nil, &w.encoder)) do return false
	if win.FAILED(w.encoder->Initialize(w.output, sys.WICBitmapEncoderNoCache)) do return false
	options: rawptr
	if win.FAILED(w.encoder->CreateNewFrame(&w.frame, &options)) do return false
	initialized := w.frame->Initialize(options)
	sys.ole_release((^win.IUnknown)(options))
	if win.FAILED(initialized) || win.FAILED(w.frame->SetSize(width, height)) do return false
	profile_keep(w)
	return format_match(w)
}

@(private = "file")
format_match :: proc(w: ^Png_Writer) -> bool {
	given: win.GUID
	if win.FAILED(w.picture->GetPixelFormat(&given)) do return false
	format := given
	if win.FAILED(w.frame->SetPixelFormat(&format)) do return false
	if win.FAILED(w.factory->CreatePalette(&w.palette)) do return false
	if win.SUCCEEDED(w.picture->CopyPalette(w.palette)) do w.frame->SetPalette(w.palette)
	if format == given do return true
	if win.FAILED(w.factory->CreateFormatConverter(&w.converter)) do return false
	return win.SUCCEEDED(w.converter->Initialize(w.picture, &format, sys.WICBitmapDitherTypeNone, nil, 0, sys.WICBitmapPaletteTypeCustom))
}

@(private = "file")
profile_keep :: proc(w: ^Png_Writer) {
	profile: rawptr
	if win.FAILED(w.factory->CreateColorContext(&profile)) do return
	defer sys.ole_release((^win.IUnknown)(profile))
	count: u32
	if win.SUCCEEDED(w.picture->GetColorContexts(1, &profile, &count)) && count > 0 do w.frame->SetColorContexts(1, &profile)
}

@(private = "file")
writer_release :: proc(w: ^Png_Writer) {
	sys.ole_release(w.frame)
	sys.ole_release(w.encoder)
	sys.ole_release(w.output)
	sys.ole_release(w.converter)
	sys.ole_release(w.palette)
	sys.ole_release(w.picture)
	sys.ole_release(w.decoder)
	sys.ole_release(w.input)
	sys.ole_release(w.factory)
}

text_data_object :: proc(text: string) -> ^Data_Object {
	object := data_object_create()
	if text == "" do return object
	wide := win.utf8_to_utf16(text, context.temp_allocator)
	units := make([]u16, len(wide) + 1, context.temp_allocator)
	copy(units, wide)
	data_object_put(object, win.CF_UNICODETEXT, mem.slice_to_bytes(units))
	return object
}

files_data_object :: proc(paths: []string) -> ^Data_Object {
	object := data_object_create()
	data_object_put(object, win.CF_HDROP, hdrop_bytes(paths, context.temp_allocator))
	return object
}

bitmap_data_object :: proc(bytes: []u8) -> (object: ^Data_Object, ok: bool) {
	dib := image_to_dibv5(bytes, context.temp_allocator) or_return
	object = data_object_create()
	data_object_put(object, win.CF_DIBV5, dib)
	return object, true
}

web_data_object :: proc(url: string, fallback: []u8 = nil) -> ^Data_Object {
	object := text_data_object(url)
	if len(fallback) > 0 do data_object_put(object, clipboard_format(sys.ole_CFSTR_PNG), fallback)
	return object
}
