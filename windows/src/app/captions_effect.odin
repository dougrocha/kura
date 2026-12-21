package app

import "base:intrinsics"
import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "../media"
import "../model"
import "../ocr"
import "../sys"

READER_REST :: 5 * time.Second

Page :: struct {
	key:        model.Image_Key,
	generation: u64,
	path:       string,
}

Text_Reader :: struct {
	mutex:       sync.Mutex,
	cond:        sync.Cond,
	thread:      ^thread.Thread,
	next:        Maybe(Page),
	reading:     bool,
	stop:        bool,
	closing:     bool,
	no_language: bool,
}

text_reader_busy :: proc(r: ^Text_Reader) -> bool {
	sync.guard(&r.mutex)
	return r.reading || r.next != nil
}

text_reader_close :: proc(app: ^App) {
	r := &app.text_reader
	if r.thread != nil {
		sync.mutex_lock(&r.mutex)
		r.closing = true
		intrinsics.atomic_store(&r.stop, true)
		sync.cond_signal(&r.cond)
		sync.mutex_unlock(&r.mutex)
		thread.join(r.thread)
		thread.destroy(r.thread)
	}
	if page, waiting := r.next.?; waiting do page_drop(page)
	r^ = {}
}

read_page :: proc(path: string, stop: ^bool, allocator := context.allocator) -> (text: string, outcome: model.Ocr_Outcome) {
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return "", .Failed
	defer virtual.arena_destroy(&scratch)
	scratch_allocator := virtual.arena_allocator(&scratch)
	data, err := os.read_entire_file_from_path(path, scratch_allocator)
	if err != nil do return "", .Failed
	bitmaps, decoded := media.sample_frames(data, allocator = runtime.heap_allocator(), stop = stop)
	if !decoded do return "", .Failed
	defer media.bitmaps_destroy(bitmaps, runtime.heap_allocator())
	frames := make([]ocr.Bgra_Image, len(bitmaps), scratch_allocator)
	for bitmap, i in bitmaps {
		lay_on_paper(bitmap.pixels)
		frames[i] = {bitmap.width, bitmap.height, bitmap.pixels}
	}
	found: ocr.Outcome
	text, found = ocr.read(frames, allocator, stop)
	switch found {
	case .Text:
		outcome = .Text
	case .No_Text:
		outcome = .No_Text
	case .No_Language:
		outcome = .No_Language
	case .Failed:
		outcome = .Failed
	}
	return
}

lay_on_paper :: proc(pixels: []u8) {
	light, covered: u64
	for at := 0; at + 3 < len(pixels); at += 4 {
		light += u64(pixels[at]) + 2 * u64(pixels[at + 1]) + u64(pixels[at + 2])
		covered += u64(pixels[at + 3])
	}
	if covered == u64(len(pixels) / 4) * 255 do return
	paper := light < covered * 2 ? u8(255) : 0
	for at := 0; at + 3 < len(pixels); at += 4 {
		shows := u8(u16(255 - pixels[at + 3]) * u16(paper) / 255)
		for &channel in pixels[at:at + 3] do channel = u8(min(u16(channel) + u16(shows), 255))
		pixels[at + 3] = 255
	}
}

read_text_effect :: proc(app: ^App, fx: model.Fx_Ocr) {
	r := &app.text_reader
	heap := runtime.heap_allocator()
	page := Page{fx.key, fx.generation, strings.clone(fx.path, heap)}
	sync.guard(&r.mutex)
	if late, waiting := r.next.?; waiting do page_drop(late)
	r.next = page
	if r.reading do intrinsics.atomic_store(&r.stop, true)
	if r.thread == nil do r.thread = thread.create_and_start_with_poly_data(app, read_pages)
	sync.cond_signal(&r.cond)
}

@(private = "file")
read_pages :: proc(app: ^App) {
	r := &app.text_reader
	context.allocator = runtime.heap_allocator()
	win.SetThreadPriority(win.GetCurrentThread(), win.THREAD_PRIORITY_BELOW_NORMAL)
	apartment := sys.winrt_Apartment.Unavailable
	defer reader_rest(&apartment)
	for {
		page, asked := page_take(r, apartment != .Unavailable)
		if !asked {
			if intrinsics.atomic_load(&r.closing) do return
			reader_rest(&apartment)
			continue
		}
		if apartment == .Unavailable do apartment = sys.winrt_enter()
		answer := model.Ocr_Done {
			arena      = model.new_msg_arena(),
			key        = page.key,
			generation = page.generation,
			outcome    = .No_Language,
		}
		if !r.no_language do answer.text, answer.outcome = read_page(page.path, &r.stop, virtual.arena_allocator(answer.arena))
		page_drop(page)
		if intrinsics.atomic_load(&r.closing) {
			model.free_msg_arena(answer.arena)
		} else {
			post(app, answer)
		}
		sync.mutex_lock(&r.mutex)
		r.reading = false
		sync.mutex_unlock(&r.mutex)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
page_take :: proc(r: ^Text_Reader, awake: bool) -> (page: Page, asked: bool) {
	sync.guard(&r.mutex)
	for !r.closing {
		if page, asked = r.next.?; asked {
			r.next = nil
			r.reading = true
			intrinsics.atomic_store(&r.stop, false)
			return
		}
		if !awake {
			sync.cond_wait(&r.cond, &r.mutex)
		} else if !sync.cond_wait_with_timeout(&r.cond, &r.mutex, READER_REST) {
			return
		}
	}
	return
}

@(private = "file")
reader_rest :: proc(apartment: ^sys.winrt_Apartment) {
	media.decoder_thread_end()
	sys.winrt_leave(apartment^)
	apartment^ = .Unavailable
}

@(private = "file")
page_drop :: proc(page: Page) {
	os.remove(page.path)
	os.remove(os.dir(page.path))
	delete(page.path, runtime.heap_allocator())
}
