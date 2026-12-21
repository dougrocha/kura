package verify

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

Options :: struct {
	screens: bool,
	only:    string,
	keep:    bool,
	jobs:    int,
}

Report :: struct {
	passed: int,
	failed: int,
	slow:   int,
}

@(thread_local)
capture: ^strings.Builder

@(private = "file")
say :: proc(mark, format: string, args: ..any) {
	line := fmt.tprintf(format, ..args)
	if capture == nil {
		fmt.printfln("%-4s  %s", mark, line)
	} else {
		fmt.sbprintfln(capture, "%-4s  %s", mark, line)
	}
}

pass :: proc(r: ^Report, format: string, args: ..any) {
	r.passed += 1
	say("ok", format, ..args)
}

fail :: proc(r: ^Report, format: string, args: ..any) {
	r.failed += 1
	say("FAIL", format, ..args)
}

expect :: proc(r: ^Report, ok: bool, format: string, args: ..any) -> bool {
	if ok {
		pass(r, format, ..args)
	} else {
		fail(r, format, ..args)
	}
	return ok
}

note :: proc(format: string, args: ..any) {
	say("", format, ..args)
}

parse_options :: proc(args: []string) -> (o: Options, ok: bool) {
	o.jobs = default_jobs()
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--screens":
			o.screens = true
		case "--keep":
			o.keep = true
		case "--only":
			if i + 1 >= len(args) do return
			i += 1
			o.only = args[i]
		case "--jobs":
			if i + 1 >= len(args) do return
			i += 1
			o.jobs = strconv.parse_int(args[i], 10) or_return
			if o.jobs < 1 do return
		case:
			fmt.eprintln("unknown argument:", args[i])
			return
		}
	}
	return o, true
}

usage :: proc() {
	fmt.eprintln("usage: verify [--screens] [--only <script>] [--keep] [--jobs <count>]")
	fmt.eprintln("  starts kura serve in a throwaway folder, seeds tests/data and lists it back,")
	fmt.eprintln("  then runs each tests/ui/*.kscript through KURA_APP --harness, several at a time,")
	fmt.eprintln("  the ones that took longest last time first, as many as three quarters of the cores, the free memory and")
	fmt.eprintln("  the free GPU memory have room for unless --jobs says otherwise,")
	fmt.eprintln("  each with its own copy of that library and its own server, and tears down")
	fmt.eprintln("  offline.kscript runs without a server, after offline-seed.kscript ran with one")
	fmt.eprintln("  --screens runs tests/screens instead: it takes pictures of the app into build/screens, to look at")
	fmt.eprintln("  --keep leaves the folders in place and prints their path")
}

main :: proc() {
	SetErrorMode(QUIET_CRASHES)
	hide_tailscale()
	o, ok := parse_options(os.args[1:])
	if !ok {
		usage()
		os.exit(2)
	}
	os.exit(run(o) ? 0 : 1)
}

run :: proc(o: Options) -> bool {
	r: Report
	started := time.tick_now()
	machine := machine_snapshot()
	before := children_alive(context.temp_allocator)
	expect(&r, len(before) == 0, "no child process before start (%d found)", len(before))

	binary := server_binary()
	if !expect(&r, binary != "", "found kura.exe (KURA_BIN or target/debug)") {
		return summary(&r)
	}
	note("server %s", binary)

	s: Session
	if problem := session_open(&s, binary); problem != "" {
		fail(&r, "server started: %s", problem)
	} else {
		pass(&r, "server ready at %s (pid %d, sync %s)", s.url, s.server_pid, s.control != "" ? "on" : "off")
		check_loopback_only(&r, s.server_pid)
		seeded := seed(&r, &s)
		if seeded != nil {
			list_back(&r, &s, seeded)
			session_stop(&r, &s)
			run_cases(&r, &s, o, binary)
		}
	}
	if o.keep do note("kept %s", s.root)
	session_close(&r, &s, o.keep)

	after := children_alive(context.temp_allocator)
	expect(&r, len(after) == 0, "no child process left (%d found)", len(after))
	for pid in after do note("still running: pid %d", pid)
	machine_compare(&r, machine)
	note("took %.1f s", time.duration_seconds(time.tick_since(started)))
	return summary(&r)
}

summary :: proc(r: ^Report) -> bool {
	verdict := r.failed == 0 ? "PASS" : "FAIL"
	fmt.printfln("verify: %s (%d passed, %d failed)", verdict, r.passed, r.failed)
	return r.failed == 0
}
