package model

import "core:fmt"
import "core:strings"
import "core:time"

DEVICES_REFRESH_SECONDS :: 5.0
PAIRING_REFRESH_SECONDS :: 2.0
JOINED_NOTICE_SECONDS :: 4.0

Pair_Link :: struct {
	addresses: []string,
}

Device_Synced :: struct {
	at: i64,
}

Device_Never_Synced :: struct {}

Device_Offline :: struct {
	since: Maybe(i64),
}

Device_Unpaired :: struct {}

Device_Refused :: struct {}

Device_Diverged :: struct {}

Device_Failed :: struct {
	message: string,
}

Device_State :: union #no_nil {
	Device_Synced,
	Device_Never_Synced,
	Device_Offline,
	Device_Unpaired,
	Device_Refused,
	Device_Diverged,
	Device_Failed,
}

Device_Tone :: enum u8 {
	Green,
	Orange,
	Red,
}

Device_Icon :: enum u8 {
	Laptop,
	Desktop,
	Mac_Mini,
	Server,
	Pc,
	Phone,
	Tablet,
}

DEVICE_ICON_SYMBOLS := [Device_Icon]string {
	.Laptop   = "laptopcomputer",
	.Desktop  = "desktopcomputer",
	.Mac_Mini = "macmini",
	.Server   = "server.rack",
	.Pc       = "pc",
	.Phone    = "iphone",
	.Tablet   = "ipad",
}

DEVICE_ICON_TITLES := [Device_Icon]string {
	.Laptop   = "Laptop",
	.Desktop  = "Desktop",
	.Mac_Mini = "Mac mini",
	.Server   = "Server",
	.Pc       = "PC",
	.Phone    = "iPhone",
	.Tablet   = "iPad",
}

Problem :: struct {
	title:     string,
	detail:    string,
	needs_you: bool,
}

SYNC_PROBLEMS := [Sync_Problem]Problem {
	.None = {},
	.Unreachable = {title = "Can't Reach That Device", detail = "Open Kura on it, and keep both devices on the same Wi-Fi or on Tailscale."},
	.Closed_Link = {title = "That Link Is Closed", detail = "Open Pair in Kura on your other device again, then use the link it shows.", needs_you = true},
	.Invalid_Link = {title = "Couldn't Use That Address or Link", detail = "Copy the link from Pair in Kura on your other device, and paste all of it."},
	.Old_Link = {title = "Update Kura on Your Other Device", detail = "That link comes from an older Kura. Update it there, then pair again.", needs_you = true},
	.Pair_Failed = {title = "Couldn't Pair", detail = "Try again. If it keeps happening, open Kura again on both devices."},
	.Devices = {title = "Couldn't Update Devices", detail = "Kura keeps trying."},
	.Qr_Code = {title = "Couldn't Show a QR Code", detail = "Restart Kura Server in General, then try again."},
	.Not_On_Tailnet = {title = "Not One of Your Devices on Tailscale", detail = "Open Pair on that device and paste its link here, or scan this PC's QR code with it.", needs_you = true},
}

Tailnet_State :: enum u8 {
	Checking,
	Syncing,
	Sync_Off,
	Off,
	Not_Installed,
}

Tailnet_Status :: struct {
	state: Tailnet_State,
	login: string,
	name:  string,
}

pair_link_parse :: proc(text: string, allocator := context.temp_allocator) -> (link: Pair_Link, ok: bool) {
	scheme_end := strings.index(text, "://")
	if scheme_end < 0 || !strings.equal_fold(text[:scheme_end], "kura") do return {}, false
	rest := text[scheme_end + 3:]
	if hash := strings.index_byte(rest, '#'); hash >= 0 do rest = rest[:hash]
	authority_end := strings.index_any(rest, "/?")
	authority := rest if authority_end < 0 else rest[:authority_end]
	if !strings.equal_fold(authority, "pair") do return {}, false
	question := strings.index_byte(rest, '?')
	if question < 0 do return {}, false

	addresses := make([dynamic]string, allocator)
	query := rest[question + 1:]
	for item in strings.split_iterator(&query, "&") {
		raw_name, _, raw_value := strings.partition(item, "=")
		name := percent_decode(raw_name, allocator) or_return
		value := percent_decode(raw_value, allocator) or_return
		if name == "address" && value != "" do append(&addresses, value)
	}
	return {addresses = addresses[:]}, len(addresses) > 0
}

@(private = "file")
percent_decode :: proc(text: string, allocator := context.allocator) -> (decoded: string, ok: bool) {
	if strings.index_byte(text, '%') < 0 do return text, true
	out := make([dynamic]u8, 0, len(text), allocator)
	for i := 0; i < len(text); i += 1 {
		if text[i] != '%' {
			append(&out, text[i])
			continue
		}
		if i + 2 >= len(text) do return "", false
		high, high_ok := hex_digit(text[i + 1])
		low, low_ok := hex_digit(text[i + 2])
		if !high_ok || !low_ok do return "", false
		append(&out, high << 4 | low)
		i += 2
	}
	return string(out[:]), true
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

device_is_syncing :: proc(row: Device_Row) -> bool {
	return row.trust != {}
}

device_issue :: proc(row: Device_Row) -> Device_Problem {
	if row.problem != .None do return row.problem
	return .Other if row.last_error != "" else .None
}

device_state :: proc(row: Device_Row) -> Device_State {
	if !device_is_syncing(row) do return Device_Unpaired{}
	switch device_issue(row) {
	case .Refused:
		return Device_Refused{}
	case .Diverged:
		return Device_Diverged{}
	case .Other:
		return Device_Failed{message = row.last_error}
	case .Offline:
		return Device_Offline{since = row.last_synced}
	case .None:
	}
	if at, ok := row.last_synced.?; ok do return Device_Synced{at = at}
	return Device_Never_Synced{}
}

device_state_words :: proc(state: Device_State, now: i64, offset: i64 = 0, allocator := context.temp_allocator) -> string {
	switch s in state {
	case Device_Synced:
		return device_synced_words(s.at, now, offset, allocator)
	case Device_Never_Synced:
		return "Not synced yet"
	case Device_Offline:
		at, ok := s.since.?
		if !ok do return "Offline"
		return fmt.aprintf("Offline, synced %s", device_ago(at, now, offset, allocator), allocator = allocator)
	case Device_Unpaired:
		return "Not paired"
	case Device_Refused:
		return "Unpaired. Pair again to sync."
	case Device_Diverged, Device_Failed:
		return "Sync failed"
	}
	return ""
}

device_state_tone :: proc(state: Device_State) -> Device_Tone {
	switch _ in state {
	case Device_Synced:
		return .Green
	case Device_Diverged, Device_Failed:
		return .Red
	case Device_Never_Synced, Device_Offline, Device_Unpaired, Device_Refused:
		return .Orange
	}
	return .Orange
}

device_state_can_try_again :: proc(state: Device_State) -> bool {
	return device_state_tone(state) == .Red
}

device_state_advice :: proc(state: Device_State) -> string {
	switch _ in state {
	case Device_Synced, Device_Never_Synced, Device_Offline, Device_Unpaired, Device_Refused:
	case Device_Diverged:
		return "Both devices changed the same images. Kura paused syncing with this device. Run kura sync repair on a computer, then try again."
	case Device_Failed:
		return "Open Kura on that device. Kura keeps trying."
	}
	return ""
}

device_synced_words :: proc(then, now: i64, offset: i64 = 0, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("Synced %s", device_ago(then, now, offset, allocator), allocator = allocator)
}

@(private = "file")
MONTHS := [time.Month]string {
	.January   = "Jan",
	.February  = "Feb",
	.March     = "Mar",
	.April     = "Apr",
	.May       = "May",
	.June      = "Jun",
	.July      = "Jul",
	.August    = "Aug",
	.September = "Sep",
	.October   = "Oct",
	.November  = "Nov",
	.December  = "Dec",
}

device_ago :: proc(then, now: i64, offset: i64 = 0, allocator := context.temp_allocator) -> string {
	seconds := now - then
	switch {
	case seconds < 60:
		return "just now"
	case seconds < 3600:
		return fmt.aprintf("%d min ago", seconds / 60, allocator = allocator)
	case seconds < 86400:
		return fmt.aprintf("%d hr ago", seconds / 3600, allocator = allocator)
	}
	days := seconds / 86400
	if days == 1 do return "yesterday"
	if days < 7 do return fmt.aprintf("%d days ago", days, allocator = allocator)
	year, month, day := time.date(time.unix(then + offset, 0))
	if days >= 365 do return fmt.aprintf("%s %d, %d", MONTHS[month], day, year, allocator = allocator)
	return fmt.aprintf("%s %d", MONTHS[month], day, allocator = allocator)
}

device_title :: proc(m: ^Model, row: Device_Row) -> string {
	if label, ok := m.devices.labels[row.fingerprint]; ok && label.name != "" do return label.name
	return row.name
}

device_icon :: proc(m: ^Model, row: Device_Row) -> Device_Icon {
	if label, ok := m.devices.labels[row.fingerprint]; ok {
		if icon, known := device_icon_from_symbol(label.icon); known do return icon
	}
	return device_icon_for_name(row.name)
}

device_icon_chosen :: proc(m: ^Model, fingerprint: string) -> Maybe(Device_Icon) {
	icon, known := device_icon_from_symbol(m.devices.labels[fingerprint].icon)
	return known ? icon : nil
}

device_address :: proc(row: Device_Row) -> string {
	return row.tailscale_name != "" ? row.tailscale_name : row.address
}

device_icon_from_symbol :: proc(symbol: string) -> (Device_Icon, bool) {
	for name, icon in DEVICE_ICON_SYMBOLS {
		if name == symbol do return icon, true
	}
	return .Desktop, false
}

device_icon_for_name :: proc(name: string) -> Device_Icon {
	lower := strings.to_lower(name, context.temp_allocator)
	switch {
	case strings.contains(lower, "iphone"):
		return .Phone
	case strings.contains(lower, "ipad"):
		return .Tablet
	case strings.contains(lower, "mac"), strings.contains(lower, "laptop"):
		return .Laptop
	}
	return .Desktop
}

device_row :: proc(m: ^Model, fingerprint: string) -> (^Device_Row, bool) {
	for &row in m.devices.rows {
		if row.fingerprint == fingerprint do return &row, true
	}
	return nil, false
}

devices_joined_notice :: proc(m: ^Model, allocator := context.temp_allocator) -> string {
	if m.devices.joined == "" do return ""
	row, ok := device_row(m, m.devices.joined)
	if !ok do return ""
	if .Paired in row.trust do return fmt.aprintf("Paired with %s", device_title(m, row^), allocator = allocator)
	return fmt.aprintf("Now syncing with %s", device_title(m, row^), allocator = allocator)
}

devices_tailnet :: proc(m: ^Model) -> Tailnet_Status {
	this, ok := m.devices.this.?
	if !ok do return {state = .Checking}
	tailscale := this.tailscale
	if tailscale.signed_in {
		return {state = .Syncing if tailscale.enabled else .Sync_Off, login = tailscale.login, name = tailscale.address}
	}
	if strings.contains(tailscale.off, "isn't installed") do return {state = .Not_Installed}
	return {state = .Off}
}

devices_set_label :: proc(m: ^Model, fingerprint, name: string, icon: Maybe(Device_Icon)) {
	trimmed := strings.clone(strings.trim_space(name))
	label_forget(m, fingerprint)
	symbol := ""
	if chosen, ok := icon.?; ok do symbol = DEVICE_ICON_SYMBOLS[chosen]
	if trimmed != "" || symbol != "" {
		m.devices.labels[strings.clone(fingerprint)] = Device_Label {
			name = trimmed,
			icon = symbol,
		}
	} else {
		delete(trimmed)
	}
	emit(m, Fx_Persist{target = .Settings})
}

devices_load_labels :: proc(m: ^Model, saved: map[string]Device_Label) {
	for fingerprint, label in saved {
		trimmed := strings.trim_space(label.name)
		_, known := device_icon_from_symbol(label.icon)
		if trimmed == "" && !known do continue
		label_forget(m, fingerprint)
		m.devices.labels[strings.clone(fingerprint)] = Device_Label {
			name = strings.clone(trimmed),
			icon = label.icon if known else "",
		}
	}
}

@(private = "file")
label_forget :: proc(m: ^Model, fingerprint: string) {
	key, label := delete_key(&m.devices.labels, fingerprint)
	delete(key)
	delete(label.name)
}

devices_destroy :: proc(m: ^Model) {
	d := &m.devices
	for key, label in d.labels {
		delete(key)
		delete(label.name)
	}
	delete(d.labels)
	delete(d.known)
	free_msg_arena(d.arena)
	free_msg_arena(d.this_arena)
	delete(d.joined)
	for _, fingerprint in d.removing do delete(fingerprint)
	delete(d.removing)
	pairing_clear(&d.pairing)
	join_clear(&d.join)
	d^ = {}
}

devices_sync_endpoint :: proc(m: ^Model) -> bool {
	ready, ok := m.library.connection.(Ready)
	if !ok do return false
	_, control := ready.sync.(Sync_Control)
	return control
}

devices_refresh :: proc(m: ^Model) {
	if !devices_sync_endpoint(m) do return
	request(m, .Devices, Get_Sync_Device{})
	if m.devices.loading do return
	m.devices.loading = true
	request(m, .Devices, Get_Sync_Devices{})
}

devices_watch :: proc(m: ^Model, on: bool) {
	m.devices.watching = on
	if on || !joining(m) do m.devices.comparing = false
	if !on {
		emit(m, Fx_Timer{timer = .Devices_Refresh, cancel = true})
		return
	}
	devices_refresh(m)
	emit(m, Fx_Timer{timer = .Devices_Refresh, delay = DEVICES_REFRESH_SECONDS})
}

devices_sync_now :: proc(m: ^Model) {
	if !devices_sync_endpoint(m) || m.devices.syncing do return
	m.devices.syncing = true
	request(m, .Devices, Post_Sync_Now{})
}

devices_set_tailscale :: proc(m: ^Model, enabled: bool) {
	if !devices_sync_endpoint(m) do return
	m.devices.tailscale_pending = true
	request(m, .Devices, Put_Sync_Settings{tailscale = enabled})
}

devices_remove :: proc(m: ^Model, fingerprint: string) {
	if !devices_sync_endpoint(m) do return
	m.devices.removals += 1
	m.devices.removing[m.devices.removals] = strings.clone(fingerprint)
	request(m, .Devices, Delete_Sync_Device{fingerprint = fx_string(fingerprint)}, generation = m.devices.removals)
}

device_is_being_removed :: proc(m: ^Model, fingerprint: string) -> bool {
	for _, removing in m.devices.removing do if removing == fingerprint do return true
	return false
}

devices_dismiss_joined :: proc(m: ^Model) {
	delete(m.devices.joined)
	m.devices.joined = ""
	emit(m, Fx_Timer{timer = .Joined_Expiry, cancel = true})
}

pairing_open :: proc(m: ^Model) {
	sheet_push(m, {kind = .Pairing})
	pairing_start(m)
}

pairing_start :: proc(m: ^Model) {
	pairing_hang_up(m)
	p := &m.devices.pairing
	if !devices_sync_endpoint(m) {
		p.phase = .Failed
		p.problem = .Qr_Code
		return
	}
	p.phase = .Requesting
	request(m, .Devices, Post_Sync_Pairing{}, generation = p.attempt)
}

pairing_close :: proc(m: ^Model) {
	pairing_hang_up(m)
	sheet_drop(m, .Enter_Address)
	sheet_drop(m, .Pairing)
}

@(private = "file")
pairing_hang_up :: proc(m: ^Model) {
	p := &m.devices.pairing
	attempt := p.attempt
	if p.phase == .Requesting || p.phase == .Showing do emit(m, Fx_Http_Stop{call = Post_Sync_Pairing, generation = attempt})
	emit(m, Fx_Timer{timer = .Pairing_Refresh, cancel = true})
	pairing_clear(p)
	p.attempt = attempt + 1
}

pairing_join_address :: proc(m: ^Model, address: string, name := "", icon: Maybe(Device_Icon) = nil) {
	target := strings.trim_space(address)
	j := &m.devices.join
	if target == "" || j.phase == .Working do return
	attempt := j.attempt + 1
	join_clear(j)
	j.attempt = attempt
	j.target = strings.clone(target)
	j.name = strings.clone(strings.trim_space(name))
	j.icon = icon
	join_start(m)
}

pairing_ask_link :: proc(m: ^Model, text: string) {
	j := &m.devices.join
	attempt := j.attempt + 1
	join_clear(j)
	j.attempt = attempt
	j.target = strings.clone(text)
	j.opened = true
	if _, ok := pair_link_parse(j.target); !ok {
		j.phase = .Failed
		j.problem = .Invalid_Link
		return
	}
	j.phase = .Asking
	if !m.devices.comparing do devices_refresh(m)
}

pairing_join_link :: proc(m: ^Model) {
	if m.devices.join.phase == .Asking do join_start(m)
}

pairing_join_dismiss :: proc(m: ^Model) {
	if joining(m) do m.devices.join.phase = .Unwatched
	else do join_end(m)
}

@(private = "file")
joining :: proc(m: ^Model) -> bool {
	return m.devices.join.phase == .Working || m.devices.join.phase == .Unwatched
}

@(private = "file")
join_end :: proc(m: ^Model) {
	j := &m.devices.join
	attempt := j.attempt + 1
	join_clear(j)
	j.attempt = attempt
}

@(private = "file")
join_start :: proc(m: ^Model) {
	j := &m.devices.join
	if !devices_sync_endpoint(m) {
		j.phase = .Failed
		j.problem = .Unreachable
		return
	}
	j.phase = .Working
	request(m, .Devices, Post_Sync_Pair{address = fx_string(j.target)}, generation = j.attempt)
}

@(private = "file")
join_named :: proc(j: Join) -> string {
	if link, ok := pair_link_parse(j.target); ok do return link.addresses[0]
	return strings.contains_rune(j.target, '/') ? "that device" : j.target
}

@(private = "file")
pairing_clear :: proc(p: ^Pairing) {
	delete(p.link)
	p^ = {}
}

@(private = "file")
join_clear :: proc(j: ^Join) {
	delete(j.target)
	delete(j.name)
	j^ = {}
}

pairing_problem :: proc(error: Api_Error) -> Sync_Problem {
	switch error.code {
	case "link_needed", "tailscale_off", "not_accepted":
		return .Not_On_Tailnet
	case "unreachable":
		return .Unreachable
	case "refused":
		return .Closed_Link
	case "invalid_input":
		return .Invalid_Link
	case "old_link":
		return .Old_Link
	}
	return .Pair_Failed
}

devices_on_this_loaded :: proc(m: ^Model, v: This_Device_Loaded) {
	d := &m.devices
	free_msg_arena(d.this_arena)
	d.this_arena = v.arena
	d.this = v.device
	if v.tag.call == typeid_of(Put_Sync_Settings) {
		d.tailscale_pending = false
		d.problem = .None
		devices_refresh(m)
	}
}

devices_on_rows_loaded :: proc(m: ^Model, v: Devices_Loaded) {
	d := &m.devices
	if v.tag.call == typeid_of(Post_Sync_Now) {
		d.syncing = false
	} else {
		d.loading = false
	}
	if d.comparing {
		joined, paired := "", false
		#reverse for row in v.rows {
			if d.pairing.phase == .Showing && just_paired(m, row) {
				joined, paired = row.fingerprint, true
				break
			}
			if joined == "" && row.fingerprint not_in d.known do joined = row.fingerprint
		}
		if joined != "" {
			delete(d.joined)
			d.joined = strings.clone(joined)
			emit(m, Fx_Timer{timer = .Joined_Expiry, delay = JOINED_NOTICE_SECONDS})
		}
		if paired do pairing_close(m)
	}
	clear(&d.known)
	for row in v.rows do d.known[row.fingerprint] = true
	d.listed = true
	d.comparing = true
	old := d.arena
	d.arena = v.arena
	d.rows = v.rows
	free_msg_arena(old)
	d.problem = .None
}

@(private = "file")
just_paired :: proc(m: ^Model, row: Device_Row) -> bool {
	if .Paired not_in row.trust do return false
	before, known := device_row(m, row.fingerprint)
	if !known do return row.fingerprint not_in m.devices.known
	if .Paired not_in before.trust || before.paired_at != row.paired_at do return true
	return device_issue(before^) == .Refused && device_issue(row) == .None
}

devices_on_pairing_started :: proc(m: ^Model, v: Pairing_Started) {
	p := &m.devices.pairing
	if v.tag.generation != p.attempt || p.phase != .Requesting do return
	if _, ok := pair_link_parse(v.link); !ok {
		p.phase = .Failed
		p.problem = .Qr_Code
		return
	}
	p.phase = .Showing
	p.link = strings.clone(v.link)
	emit(m, Fx_Timer{timer = .Pairing_Refresh, delay = PAIRING_REFRESH_SECONDS})
}

devices_refresh_due :: proc(m: ^Model) {
	devices_refresh(m)
	emit(m, Fx_Timer{timer = .Devices_Refresh, delay = DEVICES_REFRESH_SECONDS})
}

pairing_refresh_due :: proc(m: ^Model) {
	if m.devices.pairing.phase != .Showing do return
	devices_refresh(m)
	emit(m, Fx_Timer{timer = .Pairing_Refresh, delay = PAIRING_REFRESH_SECONDS})
}

devices_on_paired :: proc(m: ^Model, v: Device_Paired) {
	j := &m.devices.join
	if v.tag.generation == j.attempt && joining(m) && (j.name != "" || j.icon != nil) do devices_set_label(m, v.fingerprint, j.name, j.icon)
	devices_on_request_done(m, v.tag)
}

devices_on_request_done :: proc(m: ^Model, tag: Request_Tag) {
	switch tag.call {
	case Delete_Sync_Device:
		removed(m, tag.generation)
	case Post_Sync_Pair:
		j := &m.devices.join
		devices_refresh(m)
		if tag.generation != j.attempt || !joining(m) do return
		on_sheet := !j.opened && j.phase == .Working
		join_end(m)
		if on_sheet do pairing_close(m)
	}
}

@(private = "file")
removed :: proc(m: ^Model, generation: u64) {
	_, fingerprint := delete_key(&m.devices.removing, generation)
	label_forget(m, fingerprint)
	delete(fingerprint)
	emit(m, Fx_Persist{target = .Settings})
	devices_refresh(m)
}

devices_on_request_failed :: proc(m: ^Model, v: Request_Failed, now: f64) {
	d := &m.devices
	switch v.tag.call {
	case Get_Sync_Device:
		d.problem = .Devices
	case Get_Sync_Devices:
		d.loading = false
		d.problem = .Devices
	case Post_Sync_Now:
		d.syncing = false
		d.problem = .Devices
	case Put_Sync_Settings:
		d.tailscale_pending = false
		d.problem = .Devices
		devices_refresh(m)
	case Delete_Sync_Device:
		if v.error.status == 404 {
			removed(m, v.tag.generation)
			return
		}
		_, fingerprint := delete_key(&d.removing, v.tag.generation)
		delete(fingerprint)
		d.problem = .Devices
		devices_refresh(m)
	case Post_Sync_Pairing:
		p := &d.pairing
		if v.tag.generation == p.attempt && (p.phase == .Requesting || p.phase == .Showing) {
			p.phase = .Failed
			p.problem = .Qr_Code
		}
	case Post_Sync_Pair:
		j := &d.join
		if v.tag.generation != j.attempt || !joining(m) do return
		if j.phase == .Unwatched {
			show(m, fmt.tprintf("Couldn't pair with %s", join_named(j^)), .Error, now)
			join_end(m)
			return
		}
		j.phase = .Failed
		j.problem = pairing_problem(v.error)
	}
}
