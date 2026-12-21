package app

import "core:sync"
import "../media"
import "../model"
import "../net"
import "../server"
import "../shell"
import "../updates"
import "veil:draw"
import backend "veil:graphics/backend"
import "veil:input"
import "veil:platform"
import "veil:text"
import "veil:ui"

Options :: struct {
	version:  string,
	harness:  string,
	out:      string,
	windowed: bool,
	tray:     bool,
	resume:   bool,
	links:    [dynamic]string,
	updates:  updates.Source,
}

Host_Kind :: enum u8 {
	Main,
	Quick_Pick,
}

Canvas :: struct {
	open:        bool,
	visible:     bool,
	active:      bool,
	maximized:   bool,
	size:        [2]f32,
	scale:       f32,
	events:      [dynamic]input.Event,
	target:      backend.Image,
	target_size: [2]u32,
}

Host :: struct {
	kind:            Host_Kind,
	window:          ^platform.Window,
	canvas:          Canvas,
	surface:         backend.Surface,
	swapchain:       backend.Swapchain,
	list:            draw.List,
	gamma:           text.Gamma,
	gamma_monitor:   rawptr,
	hash:            u64,
	seen_revision:   u64,
	drawn_at:        f64,
	wake_at:         f64,
	dirty:           bool,
	animating:       bool,
	ambient:         bool,
	rebuild:         bool,
	stalled:         bool,
	look:            input.Look,
	gui:             ui.Context,
	theme:           ui.Theme,
	tree:            ^ui.Semantic_Tree,
	duplicate_ids:   int,
	caption:         [dynamic]platform.Hit_Rect,
	pressed:         platform.Hit,
	placement:       platform.Placement,
	placement_moved: bool,
}

View_In :: struct {
	events:    []input.Event,
	size:      [2]f32,
	scale:     f32,
	now:       f64,
	dt:        f32,
	active:    bool,
	maximized: bool,
	look:      input.Look,
}

View_Out :: struct {
	animating: bool,
	ambient:   bool,
	rebuild:   bool,
	wake_at:   f64,
	cursor:    input.Cursor,
	ime_rect:  Maybe([4]f32),
}

View :: #type proc(app: ^App, c: ^ui.Context, frame: View_In)

Mailbox :: struct {
	mutex:     sync.Mutex,
	items:     [dynamic]model.Msg,
	pending:   bool,
	held:      bool,
	wake:      proc "contextless" (user: rawptr),
	wake_user: rawptr,
}

Timers :: struct {
	armed: bit_set[model.Timer_Id],
	due:   [model.Timer_Id]f64,
}

Step :: struct {
	wait_ms:   u32,
	presented: bool,
	animating: bool,
}

Stats :: struct {
	ticks:         u64,
	builds:        u64,
	frames:        u64,
	skipped:       u64,
	last_frame_ms: f64,
	worst_frame_ms: f64,
}

App :: struct {
	options:      Options,
	model:        model.Model,
	mailbox:      Mailbox,
	timers:       Timers,
	hosts:        [Host_Kind]Host,
	now:          f64,
	quit:         bool,
	exit_code:    int,
	net:          net.Client,
	persist:      ^shell.Persist,

	background:   bool,
	ticking:      bool,
	tray_visible: bool,
	relaunch:     bool,
	focus_search: bool,
	opened:       bool,
	finishing:    bool,
	gpu_lost:     bool,
	resumed:      Resumed,
	updater:      shell.Updater,
	fetch:        updates.Fetch,
	platform:     platform.Platform,
	gpu:          backend.Context,
	gpu_ready:    bool,
	renderer:     draw.Renderer,
	text:         text.System,
	server:       server.Supervisor,
	stats:        Stats,
	media:        media.Store,
	media_rest:   Media_Rest,
	fake_clipboard: string,
	copier:       Copier,
	tray:         shell.Tray,
	tray_shell:   shell.Tray_Shell,
	instance:     shell.Instance,
	handed:       Handed,

	folder_picker: shell.Picker,
	fake_folder:   string,
	opened_target: string,
	told:          string,
	hotkey:       Hotkey_State,
	quick_pick:   Quick_Pick,
	detail:       Detail,
	edits:        Edits,
	device_sheets: Device_Sheets,
	text_reader:  Text_Reader,

	main:          Main_View,

	drag:          Drag_Out,

	add:           Add_Io,
}
