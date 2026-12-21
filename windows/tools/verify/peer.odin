package verify

import "core:fmt"
import "core:os"
import "core:strings"

DEVICES :: "devices"

peer_open :: proc(r: ^Report, b: ^Bench, c: ^Case, s: ^Session) -> bool {
	if problem := session_open(s, b.binary); problem != "" {
		fail(r, "%s: the second server didn't start: %s", c.name, problem)
		return false
	}
	pass(r, "%s: second server ready at %s (pid %d)", c.name, s.url, s.server_pid)
	check_loopback_only(r, s.server_pid)
	c.extra = {
		fmt.tprintf("KURA_PEER_URL=%s", s.url),
		fmt.tprintf("KURA_PEER_CONTROL=%s", s.control),
		fmt.tprintf("KURA_PEER_PID=%d", s.server_pid),
	}
	return true
}

hide_tailscale :: proc() {
	kept := make([dynamic]string, context.temp_allocator)
	path := os.get_env("PATH", context.temp_allocator)
	for folder in strings.split_iterator(&path, ";") {
		if !strings.contains(strings.to_lower(folder, context.temp_allocator), "tailscale") do append(&kept, folder)
	}
	os.set_env("PATH", strings.join(kept[:], ";", context.temp_allocator))
}
