package model

import "core:mem/virtual"
import "core:time"

Image_Key :: distinct u32

Caption_Source :: enum u8 {
	Ocr,
	Manual,
}

Caption :: struct {
	text:   string,
	source: Caption_Source,
	engine: string,
}

Image :: struct {
	key:           Image_Key,
	hash:          string,
	name:          string,
	mime:          string,
	created_at:    string,
	tags:          []string,
	file_url:      string,
	thumbnail_url: string,
	caption:       Maybe(Caption),
	animatable:    bool,
}

Segment :: struct {
	text:    string,
	matched: bool,
}

Snippet :: struct {
	leading_cut:  bool,
	segments:     []Segment,
	trailing_cut: bool,
}

Search_Hit :: struct {
	hash:    string,
	snippet: Maybe(Snippet),
}

Facts :: struct {
	width, height: int,
	duration:      f64,
}

Sync_Control :: struct {
	address: string,
}

Sync_Off :: struct {
	why: string,
}

Sync_Status :: union #no_nil {
	Sync_Off,
	Sync_Control,
}

Starting :: struct {
	since: f64,
}

Ready :: struct {
	url:        string,
	sync:       Sync_Status,
	started_at: f64,
	owned:      bool,
}

Failed :: struct {
	message: string,
}

Connection :: union #no_nil {
	Starting,
	Ready,
	Failed,
}

Search :: struct {
	text:       string,
	generation: u64,
	settled:    u64,
	error:      string,
}

Copy_Goal :: enum u8 {
	Stay,
	Hide_Main,
	Quick_Pick,
	Quick_Pick_Left,
	Paste,
}

Copying :: struct {
	key:  Image_Key,
	goal: Copy_Goal,
	id:   u64,
}

Copy_Stamp :: struct {
	key: Image_Key,
	at:  f64,
}

Image_Action_Kind :: enum u8 {
	Rename,
	Add_Tag,
	Scan,
	Delete,
}

Image_Action :: struct {
	key:  Image_Key,
	kind: Image_Action_Kind,
	id:   u64,
}

Add_Source :: enum u8 {
	File,
	Web,
	Data,
}

Add_Item :: struct {
	source:    Add_Source,
	label:     string,
	path:      string,
	url:       string,
	data:      []u8,
	fallback:  []u8,
	file_name: string,
}

Add_Failure :: struct {
	label:  string,
	reason: string,
}

Add_Summary :: struct {
	added:     [dynamic]string,
	existing:  [dynamic]string,
	failed:    [dynamic]Add_Failure,
	cancelled: int,
}

Add_Sending :: struct {}

Add_Importing :: struct {
	request: u64,
}

Add_Converting :: struct {
	generation: u64,
	fraction:   Maybe(f32),
}

Add_Reloading :: struct {
	load: Maybe(u64),
}

Add_Step :: union #no_nil {
	Add_Sending,
	Add_Importing,
	Add_Converting,
	Add_Reloading,
}

Add_Run :: struct {
	arena:    ^virtual.Arena,
	items:    []Add_Item,
	next:     int,
	summary:  Add_Summary,
	last:     Maybe(Image_Key),
	step:     Add_Step,
	stopping: bool,
}

Library_Call :: enum u8 {
	Load,
	Search,
	Copy,
	Facts,
	Edit,
	Delete,
	Add,
	Drag,
}

Library_Request :: struct {
	call:         Library_Call,
	key:          Image_Key,
	generation:   u64,
	moved_to:     Maybe(Image_Key),
}

Edit_Failure :: enum u8 {
	None,
	Name_Taken,
	Invalid,
	Unavailable,
}

Edit_Status :: struct {
	id:      u64,
	running: bool,
	failure: Edit_Failure,
	message: string,
}

Deferred_Kind :: enum u8 {
	Copy,
	Pick,
	Delete,
	Add,
}

Deferred :: struct {
	kind:     Deferred_Kind,
	key:      Image_Key,
	add:      Add_Requested,
	deadline: f64,
}

Library :: struct {
	arena:              ^virtual.Arena,
	images:             []Image,
	index:              map[Image_Key]int,
	visible:            [dynamic]int,
	hits:               Maybe([]Image_Key),
	snippets:           map[Image_Key]Snippet,
	selection:          Image_Key,
	search:             Search,
	facts:              map[Image_Key]Facts,
	folder:             string,
	thumbnail_dir:      string,
	has_library:        bool,
	connection:         Connection,
	copying:            Maybe(Copying),
	last_copy:          Copy_Stamp,
	add:                Maybe(Add_Run),
	pending:            Maybe(Image_Action),
	revision:           u64,
	load_error:         string,
	connection_arena:   ^virtual.Arena,
	search_arena:       ^virtual.Arena,
	patches:            [dynamic]^virtual.Arena,
	requests:           map[u64]Library_Request,
	request_seq:        u64,
	load_generation:    u64,
	loaded_generation:  u64,
	reload_armed:       bool,
	reload_dirty:       bool,
	reload_running:     Maybe(u64),
	deferred:           [dynamic]Deferred,
	drag:               u64,
	add_queue:          [dynamic]Add_Requested,
	edit:               Edit_Status,
	action_seq:         u64,
	best_match_waiting: bool,
	learning:           [dynamic]Image_Key,
	learning_now:       Maybe(Image_Key),
	wanted:             Maybe(Image_Key),
	conversions:        u64,
}

Notice_Kind :: enum u8 {
	Done,
	Error,
	Progress,
}

Notice :: struct {
	text:         string,
	kind:         Notice_Kind,
	stamp:        u64,
	action_title: string,
	action:       Command,
	dismissible:  bool,
	expires_at:   f64,
	fraction:     Maybe(f32),
}

Appearance :: enum u8 {
	Auto,
	Light,
	Dark,
}

Play_Gifs :: enum u8 {
	Always,
	When_Selected,
	Never,
}

Update_Check :: enum u8 {
	Automatically,
	Never,
}

Modifier :: enum u8 {
	Ctrl,
	Alt,
	Shift,
	Win,
}

Modifiers :: bit_set[Modifier;u8]

Key_Combo :: struct {
	vk:        u16,
	modifiers: Modifiers,
}

Window_Placement :: struct {
	x, y:          i32,
	width, height: i32,
	maximized:     bool,
	saved:         bool,
}

Settings :: struct {
	appearance:               Appearance,
	use_system_accent:        bool,
	disable_animations:       bool,
	play_gifs:                Play_Gifs,
	keys:                     [Command]Maybe(Key_Combo),
	quick_pick_enabled:       bool,
	show_tray_icon:           bool,
	minimize_to_tray_on_quit: bool,
	restore_window_position:  bool,
	start_with_windows:       bool,
	updates:                  Update_Check,
	sidebar_width:            f32,
	placement:                Window_Placement,
}

Server_Config :: struct {
	path:             string,
	library:          string,
	library_folder:   string,
	thumbnail_folder: string,
	close_after_copy: bool,
}

Tailscale :: struct {
	enabled:   bool,
	signed_in: bool,
	login:     string,
	address:   string,
	off:       string,
}

This_Device :: struct {
	name:        string,
	fingerprint: string,
	port:        int,
	tailscale:   Tailscale,
}

Device_Problem :: enum u8 {
	None,
	Offline,
	Refused,
	Diverged,
	Other,
}

Device_Trust :: enum u8 {
	Paired,
	Tailnet,
}

Device_Label :: struct {
	name: string,
	icon: string,
}

Device_Row :: struct {
	name:           string,
	fingerprint:    string,
	address:        string,
	tailscale_name: string,
	paired_at:      time.Time,
	last_synced:    Maybe(i64),
	last_error:     string,
	problem:        Device_Problem,
	trust:          bit_set[Device_Trust;u8],
}

Sync_Problem :: enum u8 {
	None,
	Unreachable,
	Closed_Link,
	Invalid_Link,
	Old_Link,
	Pair_Failed,
	Devices,
	Qr_Code,
	Not_On_Tailnet,
}

Pairing_Phase :: enum u8 {
	Idle,
	Requesting,
	Showing,
	Failed,
}

Pairing :: struct {
	phase:   Pairing_Phase,
	link:    string,
	problem: Sync_Problem,
	attempt: u64,
}

Join_Phase :: enum u8 {
	Idle,
	Working,
	Unwatched,
	Failed,
	Asking,
}

Join :: struct {
	phase:   Join_Phase,
	target:  string,
	opened:  bool,
	problem: Sync_Problem,
	attempt: u64,
	name:    string,
	icon:    Maybe(Device_Icon),
}

Devices :: struct {
	arena:              ^virtual.Arena,
	this:               Maybe(This_Device),
	rows:               []Device_Row,
	labels:             map[string]Device_Label,
	known:              map[string]bool,
	joined:             string,
	pairing:            Pairing,
	tailscale_pending:  bool,
	syncing:            bool,
	problem:            Sync_Problem,
	loading:            bool,
	this_arena:         ^virtual.Arena,
	join:               Join,
	listed:             bool,
	watching:           bool,
	comparing:          bool,
	removing:           map[u64]string,
	removals:           u64,
}

Usage_Entry :: struct {
	count: int,
	last:  i64,
}

Launcher_Action :: enum u8 {
	Paste,
	Copy,
	Show_In_Kura,
}

Launcher :: struct {
	query:              string,
	generation:         u64,
	settled:            u64,
	hits:               Maybe([]Image_Key),
	highlighted:        int,
	chosen:             bool,
	waiting:            Maybe(Launcher_Action),
	actions_open:       bool,
	action_highlighted: Launcher_Action,
	message:            string,
	open:               bool,
	closed_at:          Maybe(f64),
	hits_arena:         ^virtual.Arena,
	texts:              virtual.Arena,
}

Caption_Outcome :: enum u8 {
	No_Text,
	Failed,
	No_Language,
}

Caption_Step :: enum u8 {
	Fetching,
	Reading,
	Writing,
	Writing_Blank,
}

Caption_Progress :: struct {
	done:  int,
	total: int,
	key:   Image_Key,
	step:  Caption_Step,
}

Captions :: struct {
	requested: map[Image_Key]bool,
	attempts:  map[Image_Key]int,
	outcomes:  map[Image_Key]Caption_Outcome,
	progress:  Maybe(Caption_Progress),
	run:       u64,
	skip:      map[Image_Key]bool,
	clearing:  map[u64]Image_Key,
}

Settings_Pane :: enum u8 {
	General,
	Devices,
	Shortcuts,
}

Sheet_Kind :: enum u8 {
	Pairing,
	Enter_Address,
	Edit_Caption,
	Confirm_Delete,
	Replace_Text,
}

Sheet :: struct {
	kind: Sheet_Kind,
	key:  Image_Key,
}

Popups :: struct {
	settings_open: bool,
	pane:          Settings_Pane,
	sheets:        [dynamic]Sheet,
}

Key_Interner :: struct {
	arena:  virtual.Arena,
	keys:   map[string]Image_Key,
	hashes: [dynamic]string,
}

Snapshot :: struct {
	arena:         ^virtual.Arena,
	images:        []Image,
	folder:        string,
	thumbnail_dir: string,
	facts:         map[string]Facts,
}

Saved_State :: struct {
	settings:      Settings,
	usage:         map[string]Usage_Entry,
	device_labels: map[string]Device_Label,
	snapshot:      Maybe(Snapshot),
}

Model :: struct {
	library:      Library,
	posted:       Maybe(Notice),
	notice_count: u64,
	saves:        [Persist_Target]Save_Failure,

	settings:     Settings,
	config:       Maybe(Server_Config),
	config_error: string,
	popups:       Popups,
	config_arena: ^virtual.Arena,
	close_after_copy_wanted: Maybe(bool),

	devices:      Devices,

	usage:        map[string]Usage_Entry,
	launcher:     Launcher,
	usage_epoch:  f64,

	captions:     Captions,

	hotkey_taken: bool,
	update_online: bool,
	update_ready: bool,
	update_hidden: bool,
	update_asked: bool,
	update_checked_at: f64,
	update_looked_at:  f64,
	update_reached_at: f64,
	update_found_at: f64,

	keys:         Key_Interner,
	effects:      [dynamic]Effect,
	revision:     u64,
}

Command :: enum u8 {
	None,

	Find,
	Reload,
	Retry,
	Copy,
	Rename,
	Add_Tag,
	Scan_Text,
	Edit_Caption,
	Delete,
	Dismiss_Notice,
	Save_Again,

	Add_Images,
	Add_From_Clipboard,
	Cancel_Add,

	Open_Settings,
	Restart_Server,

	Sync_Now,
	Pair_Device,

	Quick_Pick,
	Show_Main_Window,
	Check_For_Updates,
	Restart_App,
	Quit,

	Add_Text_Language,
}

Api_Error :: struct {
	code:    string,
	message: string,
	status:  int,
}

Request_Owner :: enum u8 {
	Library,
	Launcher,
	Captions,
	Devices,
	Settings,
}

Request_Tag :: struct {
	owner:      Request_Owner,
	call:       typeid,
	key:        Image_Key,
	generation: u64,
	item:       int,
}

File_Purpose :: enum u8 {
	Copy,
	Paste,
	Drag,
	Facts,
	Ocr,
}

Get_Images :: struct {}

Get_Search :: struct {
	query: string,
}

Get_File :: struct {
	file_url: string,
	name:     string,
	purpose:  File_Purpose,
}

Post_File :: struct {
	path:      string,
	file_name: string,
}

Post_Bytes :: struct {
	data:      []u8,
	file_name: string,
}

Post_Import :: struct {
	url: string,
}

Patch_Name :: struct {
	hash: string,
	name: string,
}

Post_Tag :: struct {
	hash: string,
	tag:  string,
}

Delete_Tag :: struct {
	hash: string,
	tag:  string,
}

Delete_Image :: struct {
	hash: string,
}

Put_Caption :: struct {
	hash:   string,
	source: Caption_Source,
	text:   string,
	engine: string,
}

Delete_Caption :: struct {
	hash:   string,
	source: Caption_Source,
}

Get_Config :: struct {}

Patch_Config :: struct {
	key:   string,
	value: Maybe(string),
}

Get_Sync_Device :: struct {}

Get_Sync_Devices :: struct {}

Post_Sync_Pairing :: struct {}

Post_Sync_Pair :: struct {
	address: string,
}

Delete_Sync_Device :: struct {
	fingerprint: string,
}

Post_Sync_Now :: struct {}

Put_Sync_Settings :: struct {
	tailscale: bool,
}

Http_Args :: union #no_nil {
	Get_Images,
	Get_Search,
	Get_File,
	Post_File,
	Post_Bytes,
	Post_Import,
	Patch_Name,
	Post_Tag,
	Delete_Tag,
	Delete_Image,
	Put_Caption,
	Delete_Caption,
	Get_Config,
	Patch_Config,

	Get_Sync_Device,
	Get_Sync_Devices,
	Post_Sync_Pairing,
	Post_Sync_Pair,
	Delete_Sync_Device,
	Post_Sync_Now,
	Put_Sync_Settings,
}

Server_Ready :: struct {
	arena: ^virtual.Arena,
	url:   string,
	sync:  Sync_Status,
	owned: bool,
}

Server_Exited :: struct {
	arena:   ^virtual.Arena,
	status:  int,
	message: string,
}

Server_Failed :: struct {
	arena:   ^virtual.Arena,
	message: string,
}

Events_Open :: struct {}

Events_Poke :: struct {}

Timer_Fired :: struct {
	timer: Timer_Id,
}

Request_Done :: struct {
	tag: Request_Tag,
}

Request_Failed :: struct {
	tag:   Request_Tag,
	arena: ^virtual.Arena,
	error: Api_Error,
}

Images_Loaded :: struct {
	tag:    Request_Tag,
	arena:  ^virtual.Arena,
	images: []Image,
}

Search_Done :: struct {
	tag:   Request_Tag,
	arena: ^virtual.Arena,
	hits:  []Search_Hit,
}

Image_Changed :: struct {
	tag:   Request_Tag,
	arena: ^virtual.Arena,
	image: Image,
}

File_Ready :: struct {
	tag:     Request_Tag,
	arena:   ^virtual.Arena,
	purpose: File_Purpose,
	path:    string,
}

Added :: struct {
	tag:     Request_Tag,
	arena:   ^virtual.Arena,
	image:   Image,
	created: bool,
}

Add_Requested :: struct {
	arena: ^virtual.Arena,
	items: []Add_Item,
	empty: string,
}

Convert_Done :: struct {
	arena:      ^virtual.Arena,
	path:       string,
	error:      string,
	generation: u64,
}

Convert_Progress :: struct {
	generation: u64,
	fraction:   f32,
}

Facts_Read :: struct {
	key:   Image_Key,
	facts: Maybe(Facts),
}

Config_Loaded :: struct {
	tag:    Request_Tag,
	arena:  ^virtual.Arena,
	config: Server_Config,
}

Folder_Picked :: struct {
	arena: ^virtual.Arena,
	path:  string,
}

This_Device_Loaded :: struct {
	tag:    Request_Tag,
	arena:  ^virtual.Arena,
	device: This_Device,
}

Devices_Loaded :: struct {
	tag:   Request_Tag,
	arena: ^virtual.Arena,
	rows:  []Device_Row,
}

Pairing_Started :: struct {
	tag:   Request_Tag,
	arena: ^virtual.Arena,
	link:  string,
}

Device_Paired :: struct {
	tag:         Request_Tag,
	arena:       ^virtual.Arena,
	fingerprint: string,
}

Link_Opened :: struct {
	arena: ^virtual.Arena,
	url:   string,
}

Ocr_Outcome :: enum u8 {
	Text,
	No_Text,
	No_Language,
	Failed,
}

Ocr_Done :: struct {
	arena:      ^virtual.Arena,
	key:        Image_Key,
	generation: u64,
	text:       string,
	outcome:    Ocr_Outcome,
}

Clipboard_Written :: struct {
	generation: u64,
	ok:         bool,
}

Paste_Outcome :: enum u8 {
	Pasted,
	Copied_Only,
	Copied_Here,
	Failed,
}

Paste_Done :: struct {
	key:     Image_Key,
	outcome: Paste_Outcome,
}

Hotkey_Registered :: struct {
	ok: bool,
}

Update_Checked :: struct {
	found:   bool,
	online:  bool,
	reached: bool,
	problem: string,
}

Save_Failure :: enum u8 {
	None,
	Disk_Full,
	Refused,
}

Save_Settled :: struct {
	target:  Persist_Target,
	failure: Save_Failure,
}

Msg :: union {
	Server_Ready,
	Server_Exited,
	Server_Failed,
	Events_Open,
	Events_Poke,
	Timer_Fired,
	Request_Done,
	Request_Failed,

	Images_Loaded,
	Search_Done,
	Image_Changed,
	File_Ready,
	Added,
	Add_Requested,
	Convert_Done,
	Facts_Read,
	Convert_Progress,

	Config_Loaded,
	Folder_Picked,

	This_Device_Loaded,
	Devices_Loaded,
	Pairing_Started,
	Device_Paired,
	Link_Opened,

	Ocr_Done,

	Clipboard_Written,
	Paste_Done,
	Hotkey_Registered,
	Update_Checked,

	Save_Settled,
}

Timer_Id :: enum u8 {
	Startup_Wait,
	Config_Refresh,

	Reload_Debounce,
	Notice_Expiry,

	Devices_Refresh,
	Pairing_Refresh,
	Joined_Expiry,

	Update_Check,
}

Window_Action :: enum u8 {
	Show_Main,
	Hide_Main,
	Toggle_Main,
	Focus_Search,
	Show_Quick_Pick,
	Hide_Quick_Pick,
	Quit,
	Relaunch,
}

Convert_Kind :: enum u8 {
	Video_To_Gif,
	To_Png,
}

Persist_Target :: enum u8 {
	Settings,
	Usage,
	Snapshot,
}

Fx_Http :: struct {
	tag:  Request_Tag,
	args: Http_Args,
}

Fx_Events :: struct {
	follow: bool,
	url:    string,
}

Fx_Server :: struct {}

Fx_Timer :: struct {
	timer:  Timer_Id,
	delay:  f64,
	cancel: bool,
}

Fx_Window :: struct {
	action: Window_Action,
}

Fx_Persist :: struct {
	target: Persist_Target,
}

Fx_Pick_Files :: struct {}

Fx_Clipboard_Read :: struct {}

Fx_Convert :: struct {
	path:       string,
	kind:       Convert_Kind,
	generation: u64,
}

Fx_Convert_Stop :: struct {}

Fx_Http_Stop :: struct {
	call:       typeid,
	generation: u64,
}

Fx_Facts :: struct {
	key:  Image_Key,
	path: string,
}

Fx_Clipboard_Write :: struct {
	key:        Image_Key,
	generation: u64,
	path:       string,
}

Fx_Drag :: struct {
	key:  Image_Key,
	path: string,
}

Fx_Pick_Folder :: struct {
	start: string,
}

Fx_Ocr :: struct {
	key:        Image_Key,
	generation: u64,
	path:       string,
}

Fx_Paste :: struct {
	key: Image_Key,
}

Fx_Notify :: struct {
	text: string,
	kind: Notice_Kind,
}

Fx_Hotkey :: struct {
	combo: Maybe(Key_Combo),
}

Fx_Autostart :: struct {
	enabled: bool,
}

Fx_Tray :: struct {
	visible: bool,
}

Fx_Open :: struct {
	target: string,
}

Fx_Check_Updates :: struct {
	online: bool,
}

Effect :: union {
	Fx_Http,
	Fx_Events,
	Fx_Server,
	Fx_Timer,
	Fx_Window,
	Fx_Persist,

	Fx_Pick_Files,
	Fx_Clipboard_Read,
	Fx_Convert,
	Fx_Facts,
	Fx_Clipboard_Write,
	Fx_Drag,
	Fx_Convert_Stop,
	Fx_Http_Stop,

	Fx_Pick_Folder,

	Fx_Ocr,

	Fx_Paste,
	Fx_Notify,
	Fx_Hotkey,
	Fx_Autostart,
	Fx_Tray,
	Fx_Check_Updates,
	Fx_Open,
}
