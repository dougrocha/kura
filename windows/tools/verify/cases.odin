package verify

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

OFFLINE_SEED :: "offline-seed"

OFFLINE :: "offline"

LAYER_VARIABLE :: "VK_ADD_LAYER_PATH"

LAYER_FILE :: "VkLayer_khronos_validation.json"

SNAPSHOT_DIGITS :: 12

TOOK_FILE :: "took"

ALONE_TRIES :: 3

Case :: struct {
	name:   string,
	root:   string,
	extra:  [3]string,
	report: Report,
	output: strings.Builder,
	took:   time.Duration,
	before: time.Duration,
}

Bench :: struct {
	app:      string,
	binary:   string,
	layer:    string,
	template: string,
	screens:  bool,
	keep:     bool,
	cases:    []Case,
	next:     int,
	printing: sync.Mutex,
}

run_cases :: proc(r: ^Report, s: ^Session, o: Options, binary: string) {
	scripts := find_scripts(script_dir(o.screens), o.only, context.temp_allocator)
	if !expect(r, len(scripts) > 0, "found %d scripts in tests/%s", len(scripts), filepath.base(script_dir(o.screens))) do return
	app := os.get_env("KURA_APP", context.temp_allocator)
	if !expect(r, app != "" && os.exists(app), "found the app (KURA_APP=%s)", app) do return
	b := Bench {
		app      = app,
		binary   = binary,
		layer    = validation_layer(),
		template = s.root,
		screens  = o.screens,
		keep     = o.keep,
		cases    = make([]Case, len(scripts)),
	}
	defer delete(b.cases)
	if !expect(r, b.layer != "", "found the Vulkan validation layer (%s)", b.layer) do return
	for name, i in scripts {
		b.cases[i].name = name
		b.cases[i].root = strings.clone(join(s.root, "cases", name))
		b.cases[i].before = took_before(o.screens, name)
	}
	slice.stable_sort_by(b.cases, proc(a, b: Case) -> bool {return a.before > b.before})

	started := time.tick_now()
	workers := make([]^thread.Thread, min(o.jobs, len(b.cases)), context.temp_allocator)
	for &worker in workers do worker = thread.create_and_start_with_poly_data(&b, work)
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	for &c in b.cases {
		for _ in 0 ..< ALONE_TRIES do if only_slow(c.report) do run_again(&b, &c)
		if !only_slow(c.report) do continue
		note("%s is over the frame time limit every time, so no other script runs again", c.name)
		break
	}
	for c in b.cases {
		r.passed += c.report.passed
		r.failed += c.report.failed
		delete(c.root)
	}
	note("%d cases in %.1f s, %d at a time", len(b.cases), time.duration_seconds(time.tick_since(started)), len(workers))
}

@(private = "file")
work :: proc(b: ^Bench) {
	for {
		i := sync.atomic_add(&b.next, 1)
		if i >= len(b.cases) do return
		run_and_print(b, &b.cases[i])
		free_all(context.temp_allocator)
	}
}

@(private = "file")
run_and_print :: proc(b: ^Bench, c: ^Case) {
	run_case(b, c)
	if !b.keep do remove_folder(c.root)
	sync.guard(&b.printing)
	fmt.printf("%s", strings.to_string(c.output))
	mark := c.report.failed == 0 ? "ok  " : only_slow(c.report) ? "slow" : "FAIL"
	fmt.printfln("%s  %s took %.1f s", mark, c.name, time.duration_seconds(c.took))
	if only_slow(c.report) do note("%s missed only the frame time limit", c.name)
	strings.builder_destroy(&c.output)
}

took_before :: proc(screens: bool, name: string) -> time.Duration {
	data, err := os.read_entire_file_from_path(join(output_dir(screens, name), TOOK_FILE), context.temp_allocator)
	seconds, ok := strconv.parse_f64(string(data))
	return err == nil && ok ? time.Duration(seconds * f64(time.Second)) : max(time.Duration)
}

only_slow :: proc(r: Report) -> bool {
	return r.slow > 0 && r.failed == r.slow
}

@(private = "file")
run_again :: proc(b: ^Bench, c: ^Case) {
	first := c.root
	c^ = {
		name = c.name,
		root = strings.concatenate({first, "-again"}),
	}
	delete(first)
	run_and_print(b, c)
}

@(private = "file")
run_case :: proc(b: ^Bench, c: ^Case) {
	started := time.tick_now()
	defer {
		c.took = time.tick_since(started)
		seconds := fmt.tprintf("%.1f", time.duration_seconds(c.took))
		_ = os.write_entire_file(join(output_dir(b.screens, c.name), TOOK_FILE), seconds)
	}
	capture = &c.output
	defer capture = nil
	r := &c.report
	if !lay_out(b, c) {
		fail(r, "%s: couldn't copy the seeded library to %s", c.name, c.root)
		return
	}
	if c.name == DEVICES {
		second: Session
		if peer_open(r, b, c, &second) do run_script(r, b, c, c.name, b.binary)
		session_close(r, &second, false)
		return
	}
	if c.name == ADD_WEB || c.name == ADD_CANCEL {
		web: Web
		if web_open(r, c, &web) do run_script(r, b, c, c.name, b.binary)
		web_close(&web)
		return
	}
	if c.name != OFFLINE {
		run_script(r, b, c, c.name, b.binary)
		return
	}
	if !run_script(r, b, c, OFFLINE_SEED, b.binary) do return
	check_snapshot(r, join(c.root, "app-state"))
	run_script(r, b, c, OFFLINE, join(c.root, "missing.exe"))
}

@(private = "file")
lay_out :: proc(b: ^Bench, c: ^Case) -> bool {
	if os.make_directory_all(join(c.root, "temp")) != nil do return false
	if os.copy_directory_all(join(c.root, "library"), join(b.template, "library")) != nil do return false
	if os.copy_directory_all(join(c.root, "state"), join(b.template, "state")) != nil do return false
	return os.copy_file(join(c.root, "config.toml"), join(b.template, "config.toml")) == nil
}

case_environment :: proc(b: ^Bench, c: ^Case, binary: string) -> []string {
	at :: proc(c: ^Case, variable, name: string) -> string {
		path := strings.trim_right(join(c.root, name), "/\\")
		return fmt.tprintf("%s=%s", variable, path)
	}
	env := make([dynamic]string, context.temp_allocator)
	append(&env, "KURA_URL=", "KURA_SYNC_BIND=127.0.0.1:0")
	append(&env, fmt.tprintf("KURA_BIN=%s", binary), fmt.tprintf("%s=%s", LAYER_VARIABLE, b.layer))
	append(&env, at(c, "KURA_LIBRARY", "library"), at(c, "KURA_STATE", "state"), at(c, "KURA_CONFIG", "config.toml"))
	append(&env, at(c, "KURA_APP_STATE", "app-state"), at(c, "TEMP", "temp"), at(c, "TMP", "temp"))
	for entry in c.extra do if entry != "" do append(&env, entry)
	return env[:]
}

@(private = "file")
check_snapshot :: proc(r: ^Report, folder: string) {
	files := snapshot_files(folder)
	if !expect(r, len(files) == 1, "%s: %d library snapshots in the app's state (want 1)", OFFLINE_SEED, len(files)) do return
	images, thumbnails, problem := read_snapshot(files[0])
	if problem != "" {
		fail(r, "%s: %s %s", OFFLINE_SEED, files[0], problem)
		return
	}
	name := filepath.base(files[0])
	expect(r, images == FIXTURE_COUNT, "%s: %s keeps %d images (want %d)", OFFLINE_SEED, name, images, FIXTURE_COUNT)
	expect(r, thumbnails != "", "%s: %s keeps the thumbnail folder %q", OFFLINE_SEED, name, thumbnails)
}

snapshot_files :: proc(folder: string) -> []string {
	found := make([dynamic]string, context.temp_allocator)
	entries, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil do return nil
	for entry in entries do if is_snapshot(entry.name) do append(&found, join(folder, entry.name))
	return found[:]
}

is_snapshot :: proc(name: string) -> bool {
	if !strings.has_prefix(name, "library-") || !strings.has_suffix(name, ".json") do return false
	digits := name[len("library-"):len(name) - len(".json")]
	if len(digits) != SNAPSHOT_DIGITS do return false
	for d in digits do if !(d >= '0' && d <= '9' || d >= 'a' && d <= 'f') do return false
	return true
}

read_snapshot :: proc(path: string) -> (images: int, thumbnails, problem: string) {
	data, read_err := os.read_entire_file_from_path(path, context.temp_allocator)
	if read_err != nil do return 0, "", "can't be read"
	saved: struct {
		images:           []json.Value,
		thumbnail_folder: string,
	}
	if json.unmarshal(data, &saved, allocator = context.temp_allocator) != nil do return 0, "", "isn't a snapshot"
	return len(saved.images), saved.thumbnail_folder, ""
}

@(private = "file")
validation_layer :: proc() -> string {
	if given := os.get_env(LAYER_VARIABLE, context.temp_allocator); given != "" do return given
	home := os.get_env("USERPROFILE", context.temp_allocator)
	if home == "" do return ""
	tools := join(home, "tools", "vulkan-validation-layers")
	entries, err := os.read_all_directory_by_path(tools, context.temp_allocator)
	if err != nil do return ""
	names := make([dynamic]string, context.temp_allocator)
	for entry in entries do if os.exists(join(tools, entry.name, "layer", LAYER_FILE)) do append(&names, entry.name)
	if len(names) == 0 do return ""
	return join(tools, slice.max(names[:]), "layer")
}
