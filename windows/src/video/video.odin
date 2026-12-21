#+build windows
package video

import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"

import sys "../sys"

MAX_SECONDS :: 15.0
FPS :: 12.0
MAX_SIDE :: 480

ERROR_OPEN :: "Couldn't open that video"
ERROR_NO_PICTURE :: "That video has no picture to turn into a GIF"
ERROR_EMPTY :: "That video is empty"
ERROR_NO_FRAMES :: "Couldn't read any frames from that video"
ERROR_NEEDS_HEVC :: "Windows needs the HEVC Video Extensions from the Microsoft Store to read that video"
ERROR_CREATE :: "Couldn't create a GIF"
ERROR_WRITE :: "Couldn't write the GIF"
ERROR_STOPPED :: "Making the GIF was stopped"

Watch :: struct {
	user: rawptr,
	step: proc(user: rawptr, done, total: int) -> (go_on: bool),
}

EXTENSIONS :: [?]string{"mp4", "m4v", "mov", "webm", "mkv", "avi", "wmv", "asf", "3gp", "3g2", "mpg", "mpeg", "mts", "m2ts"}

is_video :: proc(path: string) -> bool {
	extension := filepath.ext(path)
	if len(extension) < 2 {
		return false
	}
	for known in EXTENSIONS {
		if strings.equal_fold(extension[1:], known) {
			return true
		}
	}
	return false
}

to_gif :: proc(path: string, allocator := context.allocator, watch := Watch{}) -> (gif: []u8, err: string) {
	apartment := win.CoInitializeEx(nil, .MULTITHREADED)
	defer if win.SUCCEEDED(apartment) {
		win.CoUninitialize()
	}
	if !sys.mf_present() || win.FAILED(sys.MFStartup(sys.MF_VERSION, sys.MFSTARTUP_LITE)) {
		return nil, ERROR_OPEN
	}
	defer sys.MFShutdown()

	source: Source
	defer source_close(&source)
	if err = source_open(&source, path); err != "" {
		return
	}

	encoder: Gif_Encoder
	defer gif_close(&encoder)
	if !gif_open(&encoder, source.width, source.height) {
		return nil, ERROR_CREATE
	}

	frame_bytes := source.width * source.height * 4
	current := make([]u8, frame_bytes)
	defer delete(current)
	previous := make([]u8, frame_bytes)
	defer delete(previous)

	picker := Picker{count = frame_count(source.duration)}
	reading: for !picker_done(&picker) {
		time, status := source_read(&source, current)
		switch status {
		case .Frame:
		case .End:
			break reading
		case .Failed:
			if picker.previous == nil {
				return nil, ERROR_NO_FRAMES
			}
			break reading
		}
		from_previous, from_current := picker_feed(&picker, time)
		if !gif_add_repeated(&encoder, previous, from_previous) || !gif_add_repeated(&encoder, current, from_current) {
			return nil, ERROR_WRITE
		}
		previous, current = current, previous
		if watch.step != nil && !watch.step(watch.user, picker.next, picker.count) {
			return nil, ERROR_STOPPED
		}
	}
	if !gif_add_repeated(&encoder, previous, picker_rest(&picker)) {
		return nil, ERROR_WRITE
	}
	if encoder.frames == 0 {
		return nil, ERROR_NO_FRAMES
	}
	bytes, ok := gif_finish(&encoder, allocator)
	if !ok {
		return nil, ERROR_WRITE
	}
	return bytes, ""
}
