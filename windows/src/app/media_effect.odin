package app

import "../media"
import "../model"
import backend "veil:graphics/backend"

TRIM_AFTER :: 60.0

Media_Rest :: struct {
	since:   f64,
	trimmed: bool,
}

#assert(len(Host_Kind) == media.VIEWERS_MAX)

media_update :: proc(app: ^App) {
	if !app.media.open do return
	library := &app.model.library
	url := ""
	if ready, ok := library.connection.(model.Ready); ok do url = ready.url
	media.store_set_source(&app.media, library.thumbnail_dir, url, model.is_starting(&app.model))

	seen := false
	for &host, kind in app.hosts {
		if host_drawable(&host) {
			seen = true
		} else {
			media.viewer_away(&app.media, int(kind))
		}
	}
	if !app.mailbox.held && media.store_update(&app.media, app.now) {
		for &host in app.hosts do host.dirty = true
	}
	media_rest(app, seen)
}

media_wait :: proc(app: ^App) -> u32 {
	rest := app.media_rest
	if rest.since == 0 || rest.trimmed do return WAIT_FOREVER
	return wait_until(rest.since + TRIM_AFTER, app.now)
}

media_end :: proc(app: ^App, out: ^View_Out) {
	needs := media.frame_end(&app.media)
	out.animating |= needs.animating
	if needs.wake_at != 0 do out.wake_at = out.wake_at == 0 ? needs.wake_at : min(out.wake_at, needs.wake_at)
}

@(private = "file")
media_rest :: proc(app: ^App, seen: bool) {
	rest := &app.media_rest
	if seen {
		rest^ = {}
		return
	}
	if rest.since == 0 do rest.since = app.now
	if rest.trimmed || app.now - rest.since < TRIM_AFTER do return
	rest.trimmed = true
	media.trim(&app.media)
	backend.collect(&app.gpu)
}

facts_effect :: proc(app: ^App, fx: model.Fx_Facts) {
	if app.media.open {
		media.read_facts_later(&app.media, fx.key, fx.path, post, app)
	} else {
		post(app, model.Facts_Read{key = fx.key})
	}
}
