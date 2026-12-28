package app

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import vk "vendor:vulkan"
import "../model"
import "../server"
import "veil:platform"

foreign import relaunch_user32 "system:User32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign relaunch_user32 {
	AllowSetForegroundWindow :: proc(pid: u32) -> win.BOOL ---
}

RESUME_VARIABLE :: "KURA_RESUME"

LOSS_GUARD :: 60.0

EXIT_GRAPHICS_LOST :: 3

GRAPHICS_STOPPED :: "Your graphics driver stopped responding twice in a row, so Kura closed. Your images are safe.\n\nRestart your PC or update your graphics driver, then open Kura again."

NOT_RELAUNCHED :: "Kura closed to restart, but Windows couldn't open it again. Open Kura from the Start menu."

Window_State :: enum u8 {
	Active,
	Shown,
	Minimized,
	Hidden,
}

Handoff :: struct {
	place:  model.Place,
	window: Window_State,
	lost:   bool,
}

Resumed :: struct {
	window: Window_State,
	lost:   bool,
	at:     f64,
}

app_path :: proc(allocator := context.allocator) -> string {
	buffer: [win.MAX_PATH_WIDE]u16
	length := win.GetModuleFileNameW(nil, &buffer[0], u32(len(buffer)))
	if length == 0 || int(length) >= len(buffer) do return ""
	path, err := win.wstring_to_utf8(win.wstring(&buffer[0]), int(length), allocator)
	return err == nil ? path : ""
}

window_state :: proc(w: ^platform.Window) -> Window_State {
	switch {
	case w.active && w.visible && !w.minimized:
		return .Active
	case !w.visible:
		return .Hidden
	case w.minimized:
		return .Minimized
	}
	return .Shown
}

handoff_write :: proc(handoff: Handoff, allocator := context.allocator) -> string {
	data, err := json.marshal(handoff, {use_enum_names = true}, allocator)
	return err == nil ? string(data) : ""
}

handoff_read :: proc(text: string, allocator := context.allocator) -> (handoff: Handoff) {
	if !model.json_read(transmute([]u8)text, &handoff, allocator) do return {}
	if handoff.place.pane > max(model.Settings_Pane) do handoff.place.pane = {}
	return
}

handoff_of :: proc(app: ^App) -> Handoff {
	return {
		place = model.place_of(&app.model),
		window = app.opened ? window_state(app.hosts[.Main].window) : app.resumed.window,
		lost = app.gpu_lost,
	}
}

resume :: proc(app: ^App) {
	text := os.get_env(RESUME_VARIABLE, context.temp_allocator)
	os.unset_env(RESUME_VARIABLE)
	app.resumed.window = app.options.tray ? .Hidden : .Active
	if !app.options.resume do return
	handoff := handoff_read(text, context.temp_allocator)
	app.resumed = {
		window = handoff.window,
		lost   = handoff.lost,
		at     = app.now,
	}
	model.place_resume(&app.model, handoff.place, app.now)
	log.infof("resumed from %s", text)
}

show_resumed :: proc(app: ^App, host: ^Host) {
	host_show(app, host, app.resumed.window == .Active || !app.options.resume)
	if app.background || !app.options.resume do return
	if app.resumed.window == .Shown && host.window.show_maximized {
		host.window.show_maximized = false
		platform.window_toggle_maximize(host.window)
	}
	if app.resumed.window == .Minimized {
		win.ShowWindow(win.HWND(host.window.hwnd), win.SW_SHOWMINNOACTIVE)
		window_uncloak(host.window)
	}
}

@(private = "file")
window_uncloak :: proc(w: ^platform.Window) {
	cloaked := win.BOOL(false)
	win.DwmSetWindowAttribute(win.HWND(w.hwnd), u32(win.DWMWINDOWATTRIBUTE.DWMWA_CLOAK), &cloaked, size_of(cloaked))
	w.cloaked = false
}

app_finish :: proc(app: ^App) -> int {
	app.finishing = true
	handoff := ""
	hidden := false
	if app.relaunch {
		leaving := handoff_of(app)
		hidden = leaving.window == .Hidden
		handoff = handoff_write(leaving)
		app.hosts[.Main].placement = {}
	}
	defer delete(handoff)
	app_close(app)
	instance_close(app)
	if app.relaunch && !relaunch(app, handoff, hidden) {
		report_problem(app, NOT_RELAUNCHED)
		return EXIT_NO_WINDOW
	}
	if lost, failing := model.saves_notice(&app.model); failing && !app.relaunch do report_problem(app, lost.text)
	return app.exit_code
}

relaunch_arguments :: proc(options: Options, hidden: bool, allocator := context.allocator) -> []string {
	args := make([dynamic]string, allocator)
	append(&args, "--resume")
	if options.windowed do append(&args, "--windowed")
	if hidden do append(&args, "--tray")
	return args[:]
}

@(private = "file")
relaunch :: proc(app: ^App, handoff: string, hidden: bool) -> bool {
	path := app_path(context.temp_allocator)
	if path == "" do return false
	os.set_env(RESUME_VARIABLE, handoff)
	command := server.command_line(path, relaunch_arguments(app.options, hidden, context.temp_allocator), context.temp_allocator)
	startup := win.STARTUPINFOW {
		cb         = size_of(win.STARTUPINFOW),
		dwFlags    = win.STARTF_USESTDHANDLES,
		hStdInput  = win.GetStdHandle(win.STD_INPUT_HANDLE),
		hStdOutput = win.GetStdHandle(win.STD_OUTPUT_HANDLE),
		hStdError  = win.GetStdHandle(win.STD_ERROR_HANDLE),
	}
	created: win.PROCESS_INFORMATION
	application := win.utf8_to_wstring(path, context.temp_allocator)
	if !win.CreateProcessW(application, win.utf8_to_wstring(command, context.temp_allocator), nil, nil, true, win.CREATE_UNICODE_ENVIRONMENT, nil, nil, &startup, &created) {
		log.errorf("relaunching %s failed with error %d", path, win.GetLastError())
		return false
	}
	if !app.background do AllowSetForegroundWindow(created.dwProcessId)
	log.infof("relaunched %s as process %d", path, created.dwProcessId)
	win.CloseHandle(created.hThread)
	win.CloseHandle(created.hProcess)
	return true
}

is_graphics_loss :: proc(message: string) -> bool {
	losses := [?]vk.Result{.ERROR_DEVICE_LOST, .ERROR_SURFACE_LOST_KHR}
	for loss in losses {
		if strings.contains(message, fmt.tprint(loss)) do return true
	}
	return false
}

lost_again :: proc(resumed: Resumed, now: f64) -> bool {
	return resumed.lost && now - resumed.at < LOSS_GUARD
}

failure :: proc(prefix, message: string, location: runtime.Source_Code_Location) -> ! {
	app := (^App)(context.user_ptr)
	if !app.gpu_lost || app.finishing do runtime.default_assertion_failure_proc(prefix, message, location)
	graphics_lost(app)
}

@(private = "file")
graphics_lost :: proc(app: ^App) -> ! {
	app.gpu_ready = false
	for &host in app.hosts {
		host.swapchain = {}
		host.surface = {}
	}
	again := lost_again(app.resumed, platform.now())
	app.ticking = false
	app.quit = true
	app.relaunch = !again
	if again do app.exit_code = EXIT_GRAPHICS_LOST
	code := app_finish(app)
	if again do report_problem(app, GRAPHICS_STOPPED)
	os.exit(code)
}
