package uitest

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

STATS_FILE :: "stats.json"
IDLE_WINDOW :: 10 * time.Second

IDLE_FRAMES_MAX :: 0
IDLE_CPU_MS_MAX :: 20.0
P99_FRAME_MS_MAX :: 4.0
VALIDATION_ERRORS_MAX :: 0

Options :: struct {
	out_dir:         string,
	idle_window:     time.Duration,
	animation_limit: time.Duration,
	loading_limit:   time.Duration,
	cpu_clock:       proc() -> time.Duration,
}

Stats :: struct {
	idle_frames:       int,
	idle_cpu_ms:       f64,
	p99_frame_ms:      f64,
	worst_frame_ms:    f64,
	gpu_bytes:         i64,
	gpu_budget_bytes:  i64,
	validation_errors: int,
}

Report :: struct {
	name:     string,
	steps:    int,
	shots:    int,
	trees:    int,
	measured: bool,
	stats:    Stats,
	failures: [dynamic]Failure,
}

run :: proc(script: string, host: Host, options: Options, allocator := context.allocator) -> Report {
	name := filepath.stem(script)
	source, err := os.read_entire_file(script, context.allocator)
	if err != nil {
		report := report_make(name, allocator)
		fail(&report, 0, "expected a script at %s, got %v", script, err)
		return report
	}
	defer delete(source)
	return run_source(name, string(source), host, options, allocator)
}

run_source :: proc(name, source: string, host: Host, options: Options, allocator := context.allocator) -> Report {
	report := report_make(name, allocator)
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	steps, problems := parse(source, host.commands, virtual.arena_allocator(&arena))
	for problem in problems do fail(&report, problem.line, "%s", problem.message)
	if len(problems) > 0 do return report
	if len(steps) == 0 {
		fail(&report, 0, "expected at least one command, got an empty script")
		return report
	}
	os.make_directory_all(options.out_dir)
	if !os.is_directory(options.out_dir) {
		fail(&report, 0, "expected an output folder, got %q", options.out_dir)
		return report
	}

	player: Player
	player_init(&player, host)
	defer player_destroy(&player)
	if options.animation_limit > 0 do player.animation_limit = options.animation_limit
	if options.loading_limit > 0 do player.loading_limit = options.loading_limit

	for step in steps {
		problem: Problem
		#partial switch a in step.action {
		case Shot_Step:
			problem = take_shot(&report, &player, step.line, a.name, options)
		case Tree_Step:
			problem = take_tree(&report, &player, step.line, a.name, options)
		case:
			problem = player_execute(&player, step.action)
		}
		if problem != nil {
			fail(&report, step.line, "%s", problem.?)
			return report
		}
		report.steps += 1
	}
	first_warm := player.warm_frames
	if problem := player_settle(&player); problem != nil {
		fail(&report, 0, "after the last line: %s", problem.?)
		return report
	}
	measure(&report, &player, player.frame_times[first_warm:], options)
	return report
}

report_passed :: proc(r: Report) -> bool {
	return len(r.failures) == 0
}

report_print :: proc(r: Report) {
	for failure in r.failures {
		if failure.line > 0 {
			fmt.printfln("FAIL  %s: line %d: %s", r.name, failure.line, failure.message)
		} else {
			fmt.printfln("FAIL  %s: %s", r.name, failure.message)
		}
	}
	if r.measured {
		s := r.stats
		fmt.printfln(
			"      %s: idle %d frames, %.1f ms CPU; p99 %.2f ms, slowest %.2f ms; GPU %d of %d bytes; %d validation errors",
			r.name,
			s.idle_frames,
			s.idle_cpu_ms,
			s.p99_frame_ms,
			s.worst_frame_ms,
			s.gpu_bytes,
			s.gpu_budget_bytes,
			s.validation_errors,
		)
	}
	verdict := "ok  " if report_passed(r) else "FAIL"
	fmt.printfln(
		"%s  %s: %d steps, %d shots, %d trees, %d failures",
		verdict,
		r.name,
		r.steps,
		r.shots,
		r.trees,
		len(r.failures),
	)
}

report_destroy :: proc(r: ^Report) {
	allocator := r.failures.allocator
	for failure in r.failures do delete(failure.message, allocator)
	delete(r.failures)
	delete(r.name, allocator)
	r^ = {}
}

percentile_ms :: proc(samples: []time.Duration, fraction: f64) -> f64 {
	if len(samples) == 0 do return 0
	sorted := slice.clone(samples, context.temp_allocator)
	slice.sort(sorted)
	rank := int(math.ceil(f64(len(sorted)) * fraction))
	return time.duration_milliseconds(sorted[clamp(rank - 1, 0, len(sorted) - 1)])
}

stats_json :: proc(s: Stats, allocator := context.allocator) -> string {
	return fmt.aprintf(
		`{{"idle_frames":%d,"idle_cpu_ms":%.3f,"p99_frame_ms":%.3f,"worst_frame_ms":%.3f,` +
		`"gpu_bytes":%d,"gpu_budget_bytes":%d,"validation_errors":%d}}` +
		"\n",
		s.idle_frames,
		s.idle_cpu_ms,
		s.p99_frame_ms,
		s.worst_frame_ms,
		s.gpu_bytes,
		s.gpu_budget_bytes,
		s.validation_errors,
		allocator = allocator,
	)
}

check_gates :: proc(r: ^Report, s: Stats) {
	if s.idle_frames > IDLE_FRAMES_MAX {
		fail(r, 0, "expected %d frames while idle, got %d", IDLE_FRAMES_MAX, s.idle_frames)
	}
	if s.idle_cpu_ms >= IDLE_CPU_MS_MAX {
		fail(r, 0, "expected under %.0f ms CPU while idle, got %.1f", IDLE_CPU_MS_MAX, s.idle_cpu_ms)
	}
	if s.p99_frame_ms > P99_FRAME_MS_MAX {
		fail(r, 0, "expected a p99 frame time of at most %.0f ms, got %.2f", P99_FRAME_MS_MAX, s.p99_frame_ms)
	}
	if s.gpu_bytes > s.gpu_budget_bytes {
		fail(r, 0, "expected at most %d GPU bytes, got %d", s.gpu_budget_bytes, s.gpu_bytes)
	}
	if s.validation_errors > VALIDATION_ERRORS_MAX {
		fail(r, 0, "expected %d validation errors, got %d", VALIDATION_ERRORS_MAX, s.validation_errors)
	}
}

@(private = "file")
report_make :: proc(name: string, allocator := context.allocator) -> Report {
	return {name = strings.clone(name, allocator), failures = make([dynamic]Failure, allocator)}
}

@(private = "file")
fail :: proc(r: ^Report, line: int, message: string, args: ..any) {
	append(&r.failures, Failure{line, fmt.aprintf(message, ..args, allocator = r.failures.allocator)})
}

@(private = "file")
take_shot :: proc(r: ^Report, p: ^Player, line: int, name: string, options: Options) -> (problem: Problem) {
	got := p.host.capture(p.host.user, context.allocator)
	defer bitmap_destroy(&got)
	if !bitmap_valid(got) {
		return fmt.tprintf(
			"expected an RGBA capture, got %dx%d with %d bytes",
			got.width,
			got.height,
			len(got.pixels),
		)
	}
	if bitmap_flat(got) do return "expected something on screen, got one flat color"
	file := fmt.tprintf("%s.png", name)
	path := join(options.out_dir, file)
	if !write_png(path, got) do return fmt.tprintf("expected to write %s", path)
	r.shots += 1
	return nil
}

@(private = "file")
take_tree :: proc(r: ^Report, p: ^Player, line: int, name: string, options: Options) -> (problem: Problem) {
	got := dump_tree(p.host.view(p.host.user).nodes, context.temp_allocator)
	file := fmt.tprintf("%s.txt", name)
	path := join(options.out_dir, file)
	if os.write_entire_file(path, got) != nil do return fmt.tprintf("expected to write %s", path)
	r.trees += 1
	return nil
}

@(private = "file")
measure :: proc(r: ^Report, p: ^Player, frame_times: []time.Duration, options: Options) {
	window := options.idle_window if options.idle_window > 0 else IDLE_WINDOW
	cpu_clock := options.cpu_clock if options.cpu_clock != nil else thread_cpu
	cpu := cpu_clock()
	frames := p.host.idle(p.host.user, window)
	idle_cpu := cpu_clock() - cpu
	usage := p.host.usage(p.host.user)
	r.stats = {
		idle_frames       = frames,
		idle_cpu_ms       = time.duration_milliseconds(idle_cpu),
		p99_frame_ms      = percentile_ms(frame_times, 0.99),
		worst_frame_ms    = percentile_ms(frame_times, 1),
		gpu_bytes         = usage.gpu_bytes,
		gpu_budget_bytes  = usage.gpu_budget_bytes,
		validation_errors = usage.validation_errors,
	}
	r.measured = true
	path := join(options.out_dir, STATS_FILE)
	if os.write_entire_file(path, stats_json(r.stats, context.temp_allocator)) != nil {
		fail(r, 0, "expected to write %s", path)
	}
	check_gates(r, r.stats)
}

@(private = "file")
join :: proc(dir, file: string) -> string {
	return filepath.join({dir, file}, context.temp_allocator) or_else ""
}
