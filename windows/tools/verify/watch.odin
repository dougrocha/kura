package verify

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"

WATCH_EVERY :: 50 * time.Millisecond

Running :: struct {
	pid:    u32,
	parent: u32,
}

Watch :: struct {
	thread:  ^thread.Thread,
	stop:    bool,
	ours:    map[u32]bool,
	seen:    [dynamic]string,
	outside: [dynamic]string,
	missed:  int,
}

running :: proc() -> (found: [dynamic]Running, ok: bool) {
	found = make([dynamic]Running, context.temp_allocator)
	snapshot := win.CreateToolhelp32Snapshot(win.TH32CS_SNAPPROCESS, 0)
	if snapshot == win.INVALID_HANDLE_VALUE do return
	defer win.CloseHandle(snapshot)
	entry := win.PROCESSENTRY32W {
		dwSize = size_of(win.PROCESSENTRY32W),
	}
	for more := win.Process32FirstW(snapshot, &entry); more; more = win.Process32NextW(snapshot, &entry) {
		append(&found, Running{pid = entry.th32ProcessID, parent = entry.th32ParentProcessID})
	}
	return found, true
}

claim :: proc(ours: ^map[u32]bool, now: []Running) {
	fresh := make([dynamic]Running, context.temp_allocator)
	alive := make(map[u32]bool, context.temp_allocator)
	for p in now {
		alive[p.pid] = true
		if p.pid not_in ours do append(&fresh, p)
	}
	for claimed := true; claimed; {
		claimed = false
		for p in fresh {
			if ours[p.pid] || !ours[p.parent] do continue
			ours[p.pid] = true
			claimed = true
		}
	}
	for p in fresh do if p.pid not_in ours do ours[p.pid] = false
	known, _ := slice.map_keys(ours^, context.temp_allocator)
	for pid in known do if pid not_in alive do delete_key(ours, pid)
}

watch_look :: proc(w: ^Watch) {
	now, listed := running()
	found, read := listeners()
	if !listed || !read {
		w.missed += 1
		return
	}
	claim(&w.ours, now[:])
	for l in found {
		if !w.ours[l.pid] do continue
		text := fmt.tprintf("%s by process %d", listener_text(l), l.pid)
		if slice.contains(w.seen[:], text) do continue
		text = strings.clone(text)
		append(&w.seen, text)
		if !l.loopback do append(&w.outside, text)
	}
}

watch_start :: proc() -> ^Watch {
	w := new(Watch)
	now, _ := running()
	for p in now do w.ours[p.pid] = p.pid == win.GetCurrentProcessId()
	w.thread = thread.create_and_start_with_poly_data(w, proc(w: ^Watch) {
		for !sync.atomic_load(&w.stop) {
			watch_look(w)
			free_all(context.temp_allocator)
			time.sleep(WATCH_EVERY)
		}
	})
	return w
}

watch_stop :: proc(r: ^Report, w: ^Watch) {
	sync.atomic_store(&w.stop, true)
	thread.join(w.thread)
	thread.destroy(w.thread)
	expect(r, w.missed == 0, "every look at the open ports worked (%d failed)", w.missed)
	expect(r, len(w.seen) > 0 && len(w.outside) == 0, "everything this run started listens on loopback only (%d ports seen, %d outside loopback)", len(w.seen), len(w.outside))
	for text in w.outside do note("Windows Firewall would ask about %s", text)
	for text in w.seen do delete(text)
	delete(w.seen)
	delete(w.outside)
	delete(w.ours)
	free(w)
}

check_loopback_only :: proc(r: ^Report, pid: u32) {
	found, ok := listeners_of(pid)
	if !expect(r, ok, "read the listener tables") do return
	outside := 0
	for l in found {
		if !l.loopback do outside += 1
	}
	expect(r, len(found) > 0 && outside == 0, "server listens on loopback only (%d listeners, %d outside loopback)", len(found), outside)
	for l in found do note("listening on %s", listener_text(l))
}
