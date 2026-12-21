package verify

import "core:os"
import win "core:sys/windows"
import "core:strings"
import "core:testing"

@(test)
stats_need_every_key :: proc(t: ^testing.T) {
	_, missing := parse_stats(transmute([]u8)string(`{"idle_frames":0,"idle_cpu_ms":1.5}`))
	testing.expect_value(t, missing, "p99_frame_ms")
	stats, none := parse_stats(transmute([]u8)string(`{"idle_frames":0,"idle_cpu_ms":1.5,"p99_frame_ms":2,"worst_frame_ms":9,"gpu_bytes":10,"gpu_budget_bytes":20,"validation_errors":0}`))
	testing.expect_value(t, none, "")
	testing.expect_value(t, stats.worst_frame_ms, 9)
	testing.expect_value(t, stats.gpu_budget_bytes, 20)
	testing.expect_value(t, len(gate_failures(stats)), 0)
}

@(test)
gates_catch_each_breach :: proc(t: ^testing.T) {
	stats := Stats {
		idle_frames       = 3,
		idle_cpu_ms       = 25,
		p99_frame_ms      = 9,
		gpu_bytes         = 30,
		gpu_budget_bytes  = 20,
		validation_errors = 1,
	}
	testing.expect_value(t, len(gate_failures(stats)), 5)
}

@(test)
a_crash_is_found_among_the_other_lines :: proc(t: ^testing.T) {
	testing.expect_value(t, crash_record("kuraapp 0.1 Warning: loader\n\nKura crashed: exception 0xC0000005\n  kuraapp.exe+0x1\n"), "Kura crashed: exception 0xC0000005\n  kuraapp.exe+0x1\n")
	testing.expect_value(t, crash_record("kuraapp 0.1 Warning: loader\n"), "")
}

@(test)
fixtures_are_real_images :: proc(t: ^testing.T) {
	fixtures, problem := load_fixtures(context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(fixtures), FIXTURE_COUNT)
	kinds := map[string]int{}
	defer delete(kinds)
	files := map[string]bool{}
	defer delete(files)
	for f in fixtures {
		data, err := os.read_entire_file_from_path(join(data_dir(), f.file), context.temp_allocator)
		testing.expectf(t, err == nil, "%s is missing", f.file)
		kind := image_kind(data)
		testing.expectf(t, kind != "", "%s isn't an image", f.file)
		testing.expectf(t, mime_for(f.file) != "", "%s has no known extension", f.file)
		kinds[kind] += 1
		testing.expectf(t, !files[f.file], "%s is listed twice", f.file)
		files[f.file] = true
	}
	for kind in ([]string{"PNG", "JPEG", "GIF", "WebP"}) do testing.expectf(t, kinds[kind] > 0, "no %s fixture", kind)
}

@(test)
only_library_snapshots_are_counted :: proc(t: ^testing.T) {
	testing.expect(t, is_snapshot("library-d04f804842a6.json"))
	for name in ([?]string{"library.json", "library-d04f804842a.json", "library-D04F804842A6.json", "library-d04f804842a6.json.tmp", "settings.ini"}) {
		testing.expectf(t, !is_snapshot(name), "%s", name)
	}
}

@(test)
jobs_must_be_a_positive_count :: proc(t: ^testing.T) {
	defaults, ok := parse_options({"--only", "smoke"})
	testing.expect(t, ok && defaults.jobs >= 1 && defaults.jobs <= os.get_processor_core_count() && defaults.only == "smoke")
	two, two_ok := parse_options({"--jobs", "2"})
	testing.expect(t, two_ok && two.jobs == 2)
	for bad in ([?]string{"0", "-1", "many"}) {
		_, bad_ok := parse_options({"--jobs", bad})
		testing.expectf(t, !bad_ok, "%s", bad)
	}
}

@(test)
the_smallest_of_cores_memory_and_gpu_memory_sets_the_jobs :: proc(t: ^testing.T) {
	testing.expect_value(t, jobs_for(16, 64 * CASE_MEMORY, 48 * CASE_GPU_MEMORY), 12)
	testing.expect_value(t, jobs_for(16, 3 * CASE_MEMORY, 48 * CASE_GPU_MEMORY), 3)
	testing.expect_value(t, jobs_for(16, 64 * CASE_MEMORY, 5 * CASE_GPU_MEMORY), 5)
	testing.expect_value(t, jobs_for(16, 0, 0), 1)
}

@(test)
the_watch_follows_children_and_ignores_the_rest_of_the_machine :: proc(t: ^testing.T) {
	ours := make(map[u32]bool, context.temp_allocator)
	ours[10] = true
	ours[7] = false
	claim(&ours, {{10, 1}, {7, 10}, {12, 11}, {11, 10}, {20, 7}})
	testing.expect(t, ours[11] && ours[12], "a grandchild listed before its parent is ours")
	testing.expect(t, !ours[7] && !ours[20], "a process from before the run is not ours, nor its children")
	claim(&ours, {{10, 1}, {13, 12}})
	testing.expect(t, ours[13], "a process outlives the one that started it")
	testing.expect(t, 12 not_in ours, "a process that ended gives its id back")
}

@(test)
the_listener_table_has_udp_ports :: proc(t: ^testing.T) {
	startup: win.WSADATA
	win.WSAStartup(0x0202, &startup)
	socket := win.socket(win.AF_INET, win.SOCK_DGRAM, win.IPPROTO_UDP)
	defer win.closesocket(socket)
	address := win.sockaddr_in {
		sin_family = u16(win.AF_INET),
		sin_addr   = {s_addr = 0x0100007f},
	}
	size := i32(size_of(address))
	testing.expect_value(t, win.bind(socket, (^win.SOCKADDR_STORAGE_LH)(&address), size), 0)
	testing.expect_value(t, win.getsockname(socket, (^win.SOCKADDR_STORAGE_LH)(&address), &size), 0)
	found, ok := listeners_of(win.GetCurrentProcessId())
	testing.expect(t, ok)
	matches := 0
	for l in found do if l.udp && l.loopback && l.port == int(u16(address.sin_port)) do matches += 1
	testing.expect_value(t, matches, 1)
}

@(test)
only_a_missed_frame_time_earns_a_second_run :: proc(t: ^testing.T) {
	testing.expect(t, only_slow({passed = 5, failed = 1, slow = 1}))
	testing.expect(t, !only_slow({passed = 5, failed = 2, slow = 1}))
	testing.expect(t, !only_slow({passed = 5, failed = 1}))
	testing.expect(t, !only_slow({passed = 5}))
}

@(test)
a_log_counts_as_slow_only_when_nothing_else_failed :: proc(t: ^testing.T) {
	slow := "FAIL  settings: expected a p99 frame time of at most 4 ms, got 4.02\n"
	testing.expect(t, log_is_only_slow(strings.concatenate({slow, "FAIL  settings: 87 steps, 1 failures"}, context.temp_allocator)))
	testing.expect(t, !log_is_only_slow(strings.concatenate({slow, "FAIL  settings: 87 steps, 11 failures"}, context.temp_allocator)))
	testing.expect(t, !log_is_only_slow("FAIL  settings: 87 steps, 1 failures"))
}
