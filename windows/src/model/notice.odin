package model

import "core:fmt"
import "core:strings"

notice_seconds :: proc(kind: Notice_Kind, action_title: string) -> (seconds: f64, expires: bool) {
	switch kind {
	case .Progress:
		return 0, false
	case .Error:
		return 4, true
	case .Done:
		return action_title == "" ? 2 : 4, true
	}
	return 0, false
}

release_posted :: proc(m: ^Model) {
	if posted, ok := m.posted.?; ok do delete(posted.text)
	m.posted = nil
}

show :: proc(m: ^Model, text: string, kind: Notice_Kind, now: f64, action_title := "", action := Command.None) {
	owned := strings.clone(text)
	release_posted(m)
	m.notice_count += 1
	notice := Notice {
		text         = owned,
		kind         = kind,
		stamp        = m.notice_count,
		action_title = action_title,
		action       = action,
	}
	if seconds, expires := notice_seconds(kind, action_title); expires {
		notice.expires_at = now + seconds
		emit(m, Fx_Timer{timer = .Notice_Expiry, delay = seconds})
	} else {
		emit(m, Fx_Timer{timer = .Notice_Expiry, cancel = true})
	}
	m.posted = notice
	touch(m)
}

dismiss_notice :: proc(m: ^Model) {
	if m.posted == nil do m.update_hidden = true
	release_posted(m)
	emit(m, Fx_Timer{timer = .Notice_Expiry, cancel = true})
	touch(m)
}

notice_act :: proc(m: ^Model, notice: Notice, now: f64) {
	if notice.stamp != 0 do dismiss_notice(m)
	command(m, notice.action, now)
}

pending_adds :: proc(m: ^Model) -> int {
	count := 0
	if run, ok := add_run(m); ok && !add_reloading(run) do count += run.stopping ? 1 : len(run.items) - run.next
	for queued in m.library.add_queue do count += len(queued.items)
	return count
}

grouped :: proc(count: int) -> string {
	digits := fmt.tprintf("%d", count)
	b := strings.builder_make(context.temp_allocator)
	for digit, i in digits {
		if i > 0 && (len(digits) - i) % 3 == 0 do strings.write_byte(&b, ',')
		strings.write_rune(&b, digit)
	}
	return strings.to_string(b)
}

adding_notice :: proc(m: ^Model, adding: int) -> Notice {
	progress := Notice{text = fmt.tprintf("Adding %s…", grouped(adding)), kind = .Progress}
	run, ok := add_run(m)
	if !ok || run.stopping do return progress
	progress.action_title, progress.action = "Cancel", .Cancel_Add
	converting, _ := run.step.(Add_Converting)
	progress.fraction = converting.fraction
	if progress.fraction != nil do progress.text = fmt.tprintf("Making a GIF from %s", add_item_label(run.items[run.next]))
	return progress
}

notice :: proc(m: ^Model, now: f64) -> Maybe(Notice) {
	if adding := pending_adds(m); adding > 0 do return adding_notice(m, adding)
	if posted, ok := m.posted.?; ok && (posted.expires_at == 0 || now < posted.expires_at) do return posted
	if joined := devices_joined_notice(m); joined != "" do return Notice{text = joined, kind = .Done}
	if library_error(m) != "" && len(m.library.images) > 0 {
		return Notice{text = "Can't reach Kura", kind = .Error, action_title = "Try Again", action = .Retry}
	}
	if unsaved, failing := saves_notice(m); failing do return unsaved
	if m.update_ready && !m.update_hidden {
		return Notice{text = UPDATED, kind = .Done, action_title = "Relaunch", action = .Restart_App, dismissible = true}
	}
	return nil
}
