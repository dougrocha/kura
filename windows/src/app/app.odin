package app

import "core:fmt"
import "core:log"
import "core:os"
import win "core:sys/windows"
import "core:time"
import vk "vendor:vulkan"
import "../media"
import "../model"
import "../net"
import "../server"
import "../shell"
import "veil:draw"
import backend "veil:graphics/backend"
import "veil:input"
import "veil:platform"
import "veil:text"

TITLE :: "Kura"

APP_ICON :: 1

WINDOW_SIZE :: [2]i32{1080, 720}

WINDOW_MIN_SIZE :: [2]i32{760, 480}

GPU_VARIABLE :: "KURA_GPU"

MAX_IMAGES :: draw.DEFAULT_MAX_TEXTURES + 64

EXIT_NO_WINDOW :: 1

EXIT_USAGE :: 2

NO_WINDOW :: "Windows couldn't open a window for Kura."

NO_VULKAN :: "Kura draws with Vulkan 1.3, and this PC doesn't have a graphics driver that supports it.\n\nInstall or update your graphics driver, then open Kura again."

NO_FONTS :: "Kura couldn't start Windows' text engine."

NO_NETWORK :: "Kura couldn't start Windows' web client."

start :: proc(app: ^App) -> int {
	app.background = app.options.windowed || app.options.harness != ""
	if app.options.harness != "" do return harness_main(app)
	context.logger = {
		procedure    = write_log,
		data         = app,
		lowest_level = app.background ? .Info : .Warning,
	}
	context.user_ptr = app
	context.assertion_failure_proc = failure
	defer instance_close(app)
	switch instance_open(app) {
	case .First:
	case .Handed_Over:
		return 0
	case .Unanswered:
		report_problem(app, NOT_ANSWERING)
		return EXIT_NO_WINDOW
	}
	problem := app_open(app)
	if problem == "" {
		run(app)
	} else {
		app.exit_code = EXIT_NO_WINDOW
		if problem == NO_VULKAN && app.resumed.lost do problem = GRAPHICS_STOPPED
		report_problem(app, problem)
	}
	return app_finish(app)
}

app_open :: proc(app: ^App) -> (problem: string) {
	if !platform.init(&app.platform) do return NO_WINDOW
	app.mailbox.wake = proc "contextless" (user: rawptr) {platform.wake((^platform.Platform)(user))}
	app.mailbox.wake_user = &app.platform
	app.now = platform.now()

	persist_start(app, persist_paths(persist_places(app.options, context.temp_allocator), context.temp_allocator), app.now)
	resume(app)
	updater_start(app)
	app.model.usage_epoch = f64(time.to_unix_nanoseconds(time.now())) / 1e9 - app.now
	model.emit(&app.model, model.Fx_Server{})
	effects_run(app)

	main_window := platform.Window_Desc {
		title    = TITLE,
		kind     = .Main,
		size     = WINDOW_SIZE,
		min_size = WINDOW_MIN_SIZE,
		icon     = APP_ICON,
	}
	if !host_open(app, .Main, main_window) do return NO_WINDOW
	host := &app.hosts[.Main]
	restore_placement(app, host)
	add_open(app, host.window.hwnd)
	if problem = gpu_open(app); problem != "" do return
	if !host_attach(app, host) do return NO_VULKAN

	autostart_start(app)
	model.settings_apply(&app.model)
	effects_run(app)
	if !net.client_init(&app.net, {post = post, user = app}) do return NO_NETWORK
	if !starts_hidden(app) do show_resumed(app, host)
	app.opened = true
	return ""
}

gpu_open :: proc(app: ^App) -> (problem: string) {
	loader, has_loader := backend.vulkan_loader_win32()
	if !has_loader do return NO_VULKAN
	instance := backend.InstanceDesc {
		app_name    = TITLE,
		api_version = vk.API_VERSION_1_3,
		loader      = loader,
		extensions  = backend.WIN32_INSTANCE_EXTENSIONS[:],
	}
	if !backend.instance_init(&app.gpu, instance) do return NO_VULKAN
	device := backend.DeviceDesc {
		profile    = .UI,
		prefer     = os.get_env(GPU_VARIABLE, context.temp_allocator) == "discrete" ? .High_Performance : .Low_Power,
		max_images = MAX_IMAGES,
	}
	if !backend.device_init(&app.gpu, device) do return NO_VULKAN

	cleartype := platform.look(&app.platform).cleartype
	if _, _, ok := text.dwrite_system_init(&app.text, cleartype ? .Lcd : .Grayscale, {}, app.options.harness != "" ? HARNESS_LOCALE : ""); !ok do return NO_FONTS
	renderer := draw.Renderer_Desc {
		ctx           = &app.gpu,
		text          = &app.text,
		target_format = .Bgra8_Unorm,
		max_textures  = draw.DEFAULT_MAX_TEXTURES,
		grayscale     = !cleartype,
	}
	app.gpu_ready = draw.renderer_init(&app.renderer, renderer)
	if app.gpu_ready do media.store_init(&app.media, &app.renderer, media.DEFAULT_BUDGETS, app.mailbox.wake, app.mailbox.wake_user)
	return app.gpu_ready ? "" : NO_VULKAN
}

app_save :: proc(app: ^App) {
	remember_placement(app, &app.hosts[.Main])
	if !app.ticking do effects_run(app)
	persist_stop(app)
}

session_ended :: proc(app: ^App) {
	app_save(app)
	app.model.saves = {}
	server.stop(&app.server)
	app.quit = true
}

app_close :: proc(app: ^App) {
	app.quit = true
	tray_close(app)
	settings_effects_close(app)
	hotkey_close(app)
	for &host in app.hosts do host_hide(app, &host)
	shell.clipboard_shutdown(&app.copier.clipboard)
	drag_forget(app)
	quick_pick_close(app)
	app_save(app)
	updater_close(app)
	text_reader_close(app)
	net.client_destroy(&app.net)
	add_close(app)
	media.store_destroy(&app.media)
	server.stop(&app.server)

	if app.gpu_ready do backend.device_wait_idle(&app.gpu)
	for &host in app.hosts do host_close(app, &host)
	if app.gpu_ready {
		draw.renderer_destroy(&app.renderer)
		text.system_destroy(&app.text)
		backend.context_destroy(&app.gpu)
	}
	platform.shutdown(&app.platform)
	detail_close(app)
	main_view_close(&app.main)
	model.destroy(&app.model)
	delete(app.fake_clipboard)
	app.fake_clipboard = ""
}

app_look :: proc(app: ^App) -> input.Look {
	look := platform.look(&app.platform)
	settings := app.model.settings
	switch settings.appearance {
	case .Auto:
	case .Light:
		look.dark = false
	case .Dark:
		look.dark = true
	}
	if !settings.use_system_accent do look.accent = platform.DEFAULT_ACCENT
	look.reduce_motion ||= settings.disable_animations
	return look
}

report_problem :: proc(app: ^App, problem: string) {
	log.error(problem)
	if app.background do return
	message := win.utf8_to_wstring(problem, context.temp_allocator)
	win.MessageBoxW(nil, message, win.L(TITLE), win.MB_OK | win.MB_ICONERROR)
}

write_log :: proc(data: rawptr, level: log.Level, message: string, options: log.Options, location := #caller_location) {
	if level == .Fatal && is_graphics_loss(message) do (^App)(data).gpu_lost = true
	line := fmt.tprintf("kuraapp %.3f %v: %s\n", platform.now(), level, message)
	win.OutputDebugStringW(win.utf8_to_wstring(line, context.temp_allocator))
	os.write_string(os.stderr, line)
}
