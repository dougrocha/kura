#+build windows
package shell

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"

PERSIST_READ_ATTEMPTS :: 5
PERSIST_KEPT_COPIES :: 1000

Persist_Job :: struct {
	data:    rawptr,
	encode:  proc(data: rawptr, b: ^strings.Builder),
	release: proc(data: rawptr),
}

Persist_Report :: #type proc(user: rawptr, slot: int, error: u32)

Persist_Slot :: struct {
	path:     string,
	keep_old: bool,
	waiting:  Maybe(Persist_Job),
	writes:   int,
	error:    u32,
}

Persist :: struct {
	slots:     []Persist_Slot,
	mutex:     sync.Mutex,
	wake:      sync.Cond,
	settled:   sync.Cond,
	busy:      bool,
	stopping:  bool,
	worker:    ^thread.Thread,
	allocator: mem.Allocator,
	report:    Persist_Report,
	user:      rawptr,
	pretended: u32,
}

Persist_Found :: enum u8 {
	Missing,
	Read,
	Unreadable,
}

persist_open :: proc(paths: []string, allocator := context.allocator, report: Persist_Report = nil, user: rawptr = nil) -> ^Persist {
	p := new(Persist, allocator)
	p.allocator = allocator
	p.report = report
	p.user = user
	p.slots = make([]Persist_Slot, len(paths), allocator)
	for path, i in paths {
		if path == "" do continue
		full, err := os.get_absolute_path(path, allocator)
		p.slots[i].path = err == nil ? full : strings.clone(path, allocator)
	}
	p.worker = thread.create_and_start_with_poly_data(p, persist_work)
	return p
}

persist_close :: proc(p: ^Persist) {
	sync.mutex_lock(&p.mutex)
	p.stopping = true
	sync.cond_signal(&p.wake)
	sync.mutex_unlock(&p.mutex)
	thread.join(p.worker)
	thread.destroy(p.worker)
	allocator := p.allocator
	for slot in p.slots do delete(slot.path, allocator)
	delete(p.slots, allocator)
	free(p, allocator)
}

persist_submit :: proc(p: ^Persist, slot: int, job: Persist_Job) {
	if p.slots[slot].path == "" {
		job.release(job.data)
		return
	}
	sync.mutex_lock(&p.mutex)
	replaced := p.slots[slot].waiting
	p.slots[slot].waiting = job
	sync.cond_signal(&p.wake)
	sync.mutex_unlock(&p.mutex)
	if old, ok := replaced.?; ok do old.release(old.data)
}

persist_flush :: proc(p: ^Persist) {
	sync.guard(&p.mutex)
	for p.busy || next_waiting(p) >= 0 do sync.cond_wait(&p.settled, &p.mutex)
}

persist_report_due :: proc(p: ^Persist) -> bool {
	sync.guard(&p.mutex)
	if !p.busy && next_waiting(p) < 0 do return false
	failing := p.pretended != 0
	for slot in p.slots do failing ||= slot.error != 0
	return failing
}

persist_pretend_error :: proc(p: ^Persist, error: u32) {
	sync.guard(&p.mutex)
	p.pretended = error
}

persist_keep_old :: proc(p: ^Persist, slot: int) {
	sync.guard(&p.mutex)
	p.slots[slot].keep_old = true
}

persist_status :: proc(p: ^Persist, slot: int) -> (writes: int, error: u32) {
	sync.guard(&p.mutex)
	return p.slots[slot].writes, p.slots[slot].error
}

persist_read :: proc(p: ^Persist, slot: int, allocator := context.allocator) -> (data: []u8, found: Persist_Found) {
	path := p.slots[slot].path
	if path == "" do return nil, .Missing
	for attempt in 1 ..= PERSIST_READ_ATTEMPTS {
		err: os.Error
		data, err = os.read_entire_file(path, allocator)
		if err == nil do return data, .Read
		if err == .Not_Exist do return nil, .Missing
		if attempt < PERSIST_READ_ATTEMPTS do time.sleep(REPLACE_PAUSE)
	}
	persist_keep_old(p, slot)
	return nil, .Unreadable
}

@(private = "file")
next_waiting :: proc(p: ^Persist) -> int {
	for slot, i in p.slots {
		if slot.waiting != nil do return i
	}
	return -1
}

@(private = "file")
persist_work :: proc(p: ^Persist) {
	context.allocator = p.allocator
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	for {
		index := next_waiting(p)
		if index < 0 {
			if p.stopping do return
			sync.cond_wait(&p.wake, &p.mutex)
			continue
		}
		slot := &p.slots[index]
		job := slot.waiting.?
		slot.waiting = nil
		keep_old, failed_before, pretended := slot.keep_old, slot.error != 0, p.pretended
		p.busy = true
		sync.mutex_unlock(&p.mutex)

		error, kept := run_job(slot.path, job, keep_old, pretended)
		if p.report != nil && (error != 0 || failed_before) do p.report(p.user, index, error)
		free_all(context.temp_allocator)

		sync.mutex_lock(&p.mutex)
		p.busy = false
		slot.error = error
		if error == 0 do slot.writes += 1
		if kept do slot.keep_old = false
		if next_waiting(p) < 0 do sync.cond_broadcast(&p.settled)
	}
}

@(private = "file")
run_job :: proc(path: string, job: Persist_Job, keep_old: bool, pretended: u32) -> (error: u32, kept: bool) {
	defer job.release(job.data)
	if pretended != 0 do return pretended, false
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	job.encode(job.data, &b)
	return persist_replace_file(path, b.buf[:], keep_old)
}

persist_replace_file :: proc(path: string, data: []u8, keep_old := false) -> (error: u32, kept: bool) {
	os.make_directory_all(os.dir(path))
	staged: Staged_File
	if staged, error = staged_write(strings.concatenate({path, ".tmp"}, context.temp_allocator), data, flush = true); error != 0 do return
	if keep_old {
		if error = keep_damaged(path); error != 0 {
			staged_drop(staged)
			return
		}
		kept = true
	}
	return staged_place(staged, path), kept
}

persist_kept_name :: proc(path: string, number: int, allocator := context.allocator) -> string {
	ext := os.ext(path)
	stem := path[:len(path) - len(ext)]
	if number <= 1 do return fmt.aprintf("%s.damaged%s", stem, ext, allocator = allocator)
	return fmt.aprintf("%s.damaged-%d%s", stem, number, ext, allocator = allocator)
}

@(private = "file")
keep_damaged :: proc(path: string) -> (error: u32) {
	for number in 1 ..= PERSIST_KEPT_COPIES {
		error = keep_also_as(path, persist_kept_name(path, number, context.temp_allocator))
		switch error {
		case win.ERROR_FILE_NOT_FOUND, win.ERROR_PATH_NOT_FOUND:
			return 0
		case win.ERROR_ALREADY_EXISTS, win.ERROR_FILE_EXISTS:
			continue
		}
		return
	}
	return
}
