package verify

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "../../src/server"
import "../../src/sys"

SCRIPT_TIMEOUT_MS :: 180_000
LOG_TAIL :: 2048
STATS_FILE :: "stats.json"
APP_LOG :: "app.log"

foreign import kernel32 "system:Kernel32.lib"

@(private)
@(default_calling_convention = "system")
foreign kernel32 {
	SetPriorityClass :: proc(process: win.HANDLE, class: u32) -> win.BOOL ---
	SetErrorMode     :: proc(mode: u32) -> u32 ---
}

QUIET_CRASHES :: 0x0001 | 0x0002

IDLE_FRAMES_MAX :: 0
IDLE_CPU_MS_MAX :: 20.0
P99_FRAME_MS_MAX :: 4.0
VALIDATION_ERRORS_MAX :: 0

Stats :: struct {
	idle_frames:       f64,
	idle_cpu_ms:       f64,
	p99_frame_ms:      f64,
	worst_frame_ms:    f64,
	gpu_bytes:         f64,
	gpu_budget_bytes:  f64,
	validation_errors: f64,
}

STAT_KEYS := [?]string{"idle_frames", "idle_cpu_ms", "p99_frame_ms", "worst_frame_ms", "gpu_bytes", "gpu_budget_bytes", "validation_errors"}

script_dir :: proc(screens: bool) -> string {
	return join(windows_root(), "tests", screens ? "screens" : "ui")
}

output_dir :: proc(screens: bool, name: string) -> string {
	return join(windows_root(), "build", screens ? "screens" : "verify", name)
}

find_scripts :: proc(folder, only: string, allocator := context.allocator) -> []string {
	found := make([dynamic]string, allocator)
	entries, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil do return found[:]
	for entry in entries {
		if entry.type != .Regular || filepath.ext(entry.name) != ".kscript" do continue
		stem := filepath.stem(entry.name)
		if stem == OFFLINE_SEED do continue
		if only != "" && only != stem && only != entry.name do continue
		append(&found, strings.clone(stem, allocator))
	}
	slice.sort(found[:])
	return found[:]
}

run_script :: proc(r: ^Report, b: ^Bench, c: ^Case, name, binary: string) -> bool {
	out := output_dir(b.screens, name)
	remove_folder(out)
	if os.make_directory_all(out) != nil {
		fail(r, "%s: couldn't make %s", name, out)
		return false
	}
	script := join(script_dir(b.screens), fmt.tprintf("%s.kscript", name))
	log := join(out, APP_LOG)
	code, problem := run_app(b.app, {"--harness", script, "--out", out}, case_environment(b, c, binary), log)
	if problem != "" {
		fail(r, "%s: %s", name, problem)
		print_tail(log)
		return false
	}
	slow := false
	if code != 0 {
		text, _ := os.read_entire_file_from_path(log, context.temp_allocator)
		if crash := crash_record(string(text)); crash != "" {
			fail(r, "%s: the app crashed; %s says", name, log)
			print_lines(crash)
			return false
		}
		slow = log_is_only_slow(string(text))
		if slow && b.screens do return true
		if slow do r.slow += 1
		fail(r, "%s: the app exited with %d; %s ends with", name, code, log)
		print_tail(log)
		if !slow do return false
	} else {
		pass(r, "%s: app ran the script", name)
		check_gates(r, name, join(out, STATS_FILE))
	}
	return !slow
}

log_is_only_slow :: proc(text: string) -> bool {
	return strings.contains(text, "expected a p99 frame time") && strings.contains(text, ", 1 failures")
}

run_app :: proc(app: string, args: []string, extra_env: []string, log_path: string) -> (exit_code: u32, problem: string) {
	inheritable := win.SECURITY_ATTRIBUTES {
		nLength        = size_of(win.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE
	stdin := win.CreateFileW(win.L("NUL"), win.GENERIC_READ, share, &inheritable, win.OPEN_EXISTING, 0, nil)
	if stdin == win.INVALID_HANDLE_VALUE do return 0, "couldn't open NUL"
	defer win.CloseHandle(stdin)
	log_wide := win.utf8_to_wstring(log_path, context.temp_allocator)
	log := win.CreateFileW(log_wide, win.GENERIC_WRITE, win.FILE_SHARE_READ, &inheritable, win.CREATE_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
	if log == win.INVALID_HANDLE_VALUE do return 0, fmt.tprintf("couldn't create %s", log_path)
	defer win.CloseHandle(log)

	spawn := sys.job_Spawn {
		application  = app,
		command_line = server.command_line(app, args, context.temp_allocator),
		stdin        = stdin,
		stdout       = log,
		stderr       = log,
	}
	child, refused := app_spawn(spawn, extra_env)
	if refused != "" do return 0, refused
	defer sys.job_release(&child)
	SetPriorityClass(child.process, win.BELOW_NORMAL_PRIORITY_CLASS)
	if win.WaitForSingleObject(child.process, SCRIPT_TIMEOUT_MS) != win.WAIT_OBJECT_0 {
		win.TerminateProcess(child.process, 1)
		win.WaitForSingleObject(child.process, 5000)
		return 0, fmt.tprintf("the app didn't finish within %d s", SCRIPT_TIMEOUT_MS / 1000)
	}
	code: win.DWORD
	win.GetExitCodeProcess(child.process, &code)
	return code, ""
}

print_tail :: proc(path: string) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return
	print_lines(string(data[max(0, len(data) - LOG_TAIL):]))
}

print_lines :: proc(text: string) {
	rest := text
	for line in strings.split_lines_iterator(&rest) do note("| %s", line)
}

crash_record :: proc(text: string) -> string {
	at := strings.index(text, sys.CRASH_MARK)
	return at < 0 ? "" : text[at:]
}

parse_stats :: proc(data: []u8) -> (stats: Stats, missing: string) {
	value, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return {}, "not JSON"
	object, is_object := value.(json.Object)
	if !is_object do return {}, "not a JSON object"
	numbers: [len(STAT_KEYS)]f64
	for key, i in STAT_KEYS {
		#partial switch v in object[key] {
		case json.Integer:
			numbers[i] = f64(v)
		case json.Float:
			numbers[i] = v
		case:
			return {}, key
		}
	}
	return {
			idle_frames = numbers[0],
			idle_cpu_ms = numbers[1],
			p99_frame_ms = numbers[2],
			worst_frame_ms = numbers[3],
			gpu_bytes = numbers[4],
			gpu_budget_bytes = numbers[5],
			validation_errors = numbers[6],
		},
		""
}

gate_failures :: proc(stats: Stats, allocator := context.temp_allocator) -> []string {
	failures := make([dynamic]string, allocator)
	if stats.idle_frames > IDLE_FRAMES_MAX do append(&failures, fmt.aprintf("%v frames while idle", stats.idle_frames, allocator = allocator))
	if stats.idle_cpu_ms >= IDLE_CPU_MS_MAX do append(&failures, fmt.aprintf("%.1f ms CPU while idle (limit %.0f)", stats.idle_cpu_ms, IDLE_CPU_MS_MAX, allocator = allocator))
	if stats.p99_frame_ms > P99_FRAME_MS_MAX do append(&failures, fmt.aprintf("p99 frame %.2f ms (limit %.0f)", stats.p99_frame_ms, P99_FRAME_MS_MAX, allocator = allocator))
	if stats.gpu_bytes > stats.gpu_budget_bytes do append(&failures, fmt.aprintf("GPU bytes %.0f over budget %.0f", stats.gpu_bytes, stats.gpu_budget_bytes, allocator = allocator))
	if stats.validation_errors > VALIDATION_ERRORS_MAX do append(&failures, fmt.aprintf("%v validation errors", stats.validation_errors, allocator = allocator))
	return failures[:]
}

check_gates :: proc(r: ^Report, name, path: string) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil {
		fail(r, "%s: the app wrote no %s, so the gates can't be checked", name, STATS_FILE)
		return
	}
	stats, missing := parse_stats(data)
	if missing != "" {
		fail(r, "%s: %s has no number for %s", name, STATS_FILE, missing)
		return
	}
	failures := gate_failures(stats)
	if len(failures) > 0 {
		if len(failures) == 1 && stats.p99_frame_ms > P99_FRAME_MS_MAX do r.slow += 1
		fail(r, "%s: gates: %s", name, strings.join(failures, "; ", context.temp_allocator))
		return
	}
	pass(r, "%s: gates (idle %v frames, %.1f ms CPU; p99 %.2f ms, slowest %.2f ms; GPU %.0f of %.0f bytes; %v validation errors)", name, stats.idle_frames, stats.idle_cpu_ms, stats.p99_frame_ms, stats.worst_frame_ms, stats.gpu_bytes, stats.gpu_budget_bytes, stats.validation_errors)
}
