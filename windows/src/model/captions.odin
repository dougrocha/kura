package model

import "core:strings"

CAPTION_ENGINE :: "winocr:1"
CAPTION_MAX_ATTEMPTS :: 3

NO_TEXT_LANGUAGE :: "Windows can't read text on this PC yet"

LANGUAGE_SETTINGS :: "ms-settings:regionlanguage"

caption_outcome_words :: proc(outcome: Caption_Outcome) -> string {
	switch outcome {
	case .No_Text:
		return "No text found"
	case .Failed:
		return "Couldn't read text"
	case .No_Language:
		return "Add a language with text recognition in Windows Settings"
	}
	return ""
}

captions_is_scanning :: proc(m: ^Model, key: Image_Key) -> bool {
	return m.captions.requested[key] && m.captions.progress != nil
}

captions_outcome :: proc(m: ^Model, key: Image_Key) -> (Caption_Outcome, bool) {
	return m.captions.outcomes[key]
}

captions_scan :: proc(m: ^Model, key: Image_Key) {
	c := &m.captions
	c.requested[key] = true
	delete_key(&c.attempts, key)
	delete_key(&c.outcomes, key)
	progress, running := &c.progress.?
	if !running {
		captions_reconcile(m)
		return
	}
	if key != progress.key do delete_key(&c.skip, key)
	progress.total = progress.done + 1 + candidate_count(m)
}

captions_scan_text :: proc(m: ^Model, key: Image_Key) -> (edit: u64) {
	image, found := image_for(m, key)
	if !found do return
	if caption, has := image.caption.?; has && caption.source == .Manual {
		edit = clear_manual_caption(m, key)
		if m.library.edit.running do m.captions.clearing[edit] = key
		return
	}
	captions_scan(m, key)
	return
}

captions_reconcile :: proc(m: ^Model) {
	if m.captions.progress != nil || !is_ready(m) do return
	m.captions.run += 1
	next(m)
}

captions_cancel :: proc(m: ^Model) {
	m.captions.progress = nil
	clear(&m.captions.skip)
}

captions_destroy :: proc(m: ^Model) {
	c := &m.captions
	delete(c.requested)
	delete(c.attempts)
	delete(c.outcomes)
	delete(c.skip)
	delete(c.clearing)
	c^ = {}
}

captions_on_file_ready :: proc(m: ^Model, v: File_Ready) {
	progress, waits := awaited(&m.captions, v.tag.key, v.tag.generation, {.Fetching})
	if !waits do return
	progress.step = .Reading
	emit(m, Fx_Ocr{key = progress.key, generation = m.captions.run, path = fx_string(v.path)})
}

captions_on_ocr_done :: proc(m: ^Model, v: Ocr_Done, now: f64) {
	c := &m.captions
	progress, waits := awaited(c, v.key, v.generation, {.Reading})
	if !waits do return
	switch v.outcome {
	case .Text, .No_Text:
		image, found := image_for(m, v.key)
		if !found {
			delete_key(&c.requested, v.key)
			next(m)
			return
		}
		progress.step = strings.trim_space(v.text) == "" ? .Writing_Blank : .Writing
		request(m, .Captions, Put_Caption{hash = fx_string(image.hash), source = .Ocr, text = fx_string(v.text), engine = CAPTION_ENGINE}, v.key, c.run)
	case .No_Language:
		give_up(m)
		show(m, NO_TEXT_LANGUAGE, .Error, now, "Add a Language", .Add_Text_Language)
	case .Failed:
		count_failure(m, v.key)
		next(m)
	}
}

captions_on_image_changed :: proc(m: ^Model, tag: Request_Tag) {
	c := &m.captions
	progress, waits := awaited(c, tag.key, tag.generation, {.Writing, .Writing_Blank})
	if !waits do return
	delete_key(&c.requested, tag.key)
	if progress.step == .Writing_Blank {
		c.outcomes[tag.key] = .No_Text
	} else {
		delete_key(&c.outcomes, tag.key)
	}
	next(m)
}

captions_on_cleared :: proc(m: ^Model, edit: u64) {
	key, cleared := m.captions.clearing[edit]
	if !cleared do return
	delete_key(&m.captions.clearing, edit)
	captions_scan(m, key)
}

captions_on_request_failed :: proc(m: ^Model, v: Request_Failed) {
	c := &m.captions
	if _, waits := awaited(c, v.tag.key, v.tag.generation, v.tag.call == Get_File ? {.Fetching} : {.Writing, .Writing_Blank}); !waits do return
	switch {
	case v.error.code == "not_found":
		delete_key(&c.requested, v.tag.key)
		next(m)
	case v.error.status == 0:
		captions_cancel(m)
	case:
		count_failure(m, v.tag.key)
		next(m)
	}
}

@(private = "file")
awaited :: proc(c: ^Captions, key: Image_Key, generation: u64, steps: bit_set[Caption_Step]) -> (progress: ^Caption_Progress, ok: bool) {
	progress = (&c.progress.?) or_return
	return progress, progress.key == key && generation == c.run && progress.step in steps
}

@(private = "file")
count_failure :: proc(m: ^Model, key: Image_Key) {
	c := &m.captions
	c.attempts[key] += 1
	if c.attempts[key] < CAPTION_MAX_ATTEMPTS {
		delete_key(&c.skip, key)
	} else {
		c.outcomes[key] = .Failed
	}
}

@(private = "file")
give_up :: proc(m: ^Model) {
	c := &m.captions
	for image in m.library.images {
		if !c.requested[image.key] || c.attempts[image.key] >= CAPTION_MAX_ATTEMPTS do continue
		c.attempts[image.key] = CAPTION_MAX_ATTEMPTS
		c.outcomes[image.key] = .No_Language
	}
	captions_cancel(m)
}

@(private = "file")
is_candidate :: proc(c: ^Captions, key: Image_Key) -> bool {
	return c.requested[key] && c.attempts[key] < CAPTION_MAX_ATTEMPTS && !c.skip[key]
}

@(private = "file")
candidate_count :: proc(m: ^Model) -> int {
	count := 0
	for image in m.library.images {
		if is_candidate(&m.captions, image.key) do count += 1
	}
	return count
}

@(private = "file")
next :: proc(m: ^Model) {
	c := &m.captions
	first: Maybe(^Image)
	count := 0
	for &image in m.library.images {
		if !is_candidate(c, image.key) do continue
		if first == nil do first = &image
		count += 1
	}
	image, found := first.?
	if !found {
		captions_cancel(m)
		return
	}
	finished, running := c.progress.?
	done := running ? finished.done + 1 : 0
	c.progress = Caption_Progress {
		done  = done,
		total = done + count,
		key   = image.key,
	}
	c.skip[image.key] = true
	request(m, .Captions, get_file(image, .Ocr), image.key, c.run)
}
