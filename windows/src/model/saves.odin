package model

save_again :: proc(m: ^Model) {
	for &failure, target in m.saves {
		if failure == .None do continue
		failure = .None
		emit(m, Fx_Persist{target = target})
	}
}

saves_notice :: proc(m: ^Model) -> (notice: Notice, failing: bool) {
	disk_full := false
	for failure in m.saves {
		failing ||= failure != .None
		disk_full ||= failure == .Disk_Full
	}
	if !failing do return
	settings := m.saves[.Settings] != .None
	text := settings ? "Can't save your settings" : "Can't save Kura's data"
	if disk_full do text = settings ? "Can't save settings, the disk is full" : "Can't save, the disk is full"
	return Notice{text = text, kind = .Error, action_title = "Try Again", action = .Save_Again}, true
}
