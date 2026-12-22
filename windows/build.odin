package build

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:thread"
import win "core:sys/windows"
import "core:time"
import "src/setup"
import "src/updates"
import "tools/pe"

ROOT :: #directory

APP_NAME :: "kuraapp"

SERVER_NAME :: "kura.exe"

VEIL_COMMIT :: "4615c3559a70b6f8c2a34a69c133b5429db690e2"

VEIL_URL :: "https://github.com/dougrocha/veil"

VMA_VERSION :: "v3.3.0"

VMA_LIBRARY :: "vma_windows_x86_64.lib"

VMA_DYNAMIC_RUNTIME :: `@(extra_linker_flags="/NODEFAULTLIB:libcmt /NODEFAULTLIB:libucrt")`

MEDIA_ON_FIRST_USE :: "-extra-linker-flags:/DELAYLOAD:mfplat.dll /DELAYLOAD:mfreadwrite.dll delayimp.lib"

SYSTEM_DLLS_ONLY :: "-extra-linker-flags:/DEPENDENTLOADFLAG:0x800"

FILE_NAMES_ONLY :: "-source-code-locations:filename"

SHORT_WAITS := []string{"-define:KURA_EVENTS_RETRY_MS=50", "-define:ODIN_TEST_THREADS=64"}

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	SetPriorityClass :: proc(process: win.HANDLE, priority: win.DWORD) -> win.BOOL ---
	GetPriorityClass :: proc(process: win.HANDLE) -> win.DWORD ---
}

Verb :: enum {
	Build,
	Run,
	Test,
	Verify,
	Check,
	Release,
	Package,
	Install,
	Uninstall,
	Probe,
}

VERB_NAMES := [Verb]string {
	.Build     = "build",
	.Run       = "run",
	.Test      = "test",
	.Verify    = "verify",
	.Check     = "check",
	.Release   = "release",
	.Package   = "package",
	.Install   = "install",
	.Uninstall = "uninstall",
	.Probe     = "probe",
}

Config :: struct {
	verb:    Verb,
	veil:    string,
	console: bool,
	probe:   string,
	rest:    []string,
	build:   int,
	commit:  string,
	version: string,
	place:   [dynamic]string,
}

usage :: proc() {
	fmt.eprintln("usage: odin run build.odin -file -- <verb> [-veil:<path>] [-console] [-- args]")
	fmt.eprintln("verbs:")
	fmt.eprintln("  build            build build/kuraapp.exe and put kura.exe beside it when cargo has built one")
	fmt.eprintln("  run [-- args]    build, then run the app with args")
	fmt.eprintln("  test             run every test under src, and check the packages that have none")
	fmt.eprintln("  verify [-- args] build, then run tools/verify against the real server")
	fmt.eprintln("  check            test, then verify: the everyday check")
	fmt.eprintln("  release          optimized app, server and uninstaller in build/release")
	fmt.eprintln("  package          release, then pack it as build/Kura-Setup.exe, which installs it on any PC")
	fmt.eprintln("                   with -build:<number> -commit:<hash>, name it after the build and write")
	fmt.eprintln("                   the " + updates.MANIFEST + " that tells installed copies about it")
	fmt.eprintln("  install          package, then install it for this user")
	fmt.eprintln("  uninstall        remove the installed app; images and settings stay")
	fmt.eprintln("                   install and uninstall take -folder:<path> -start-menu:<path> -registry:<key under HKCU>")
	fmt.eprintln("  probe <name>     build and run probes/<name>")
	fmt.eprintln("veil: -veil:<path>, else KURA_VEIL, else commit", VEIL_COMMIT, "from the checkout beside kura")
}

root :: proc() -> string {
	return strings.trim_right(ROOT, "/")
}

path :: proc(parts: ..string) -> string {
	joined := strings.join(parts, "/", context.temp_allocator)
	cleaned, _ := strings.replace_all(joined, "\\", "/", context.temp_allocator)
	return cleaned
}

absolute :: proc(p: string) -> string {
	full, err := os.get_absolute_path(p, context.temp_allocator)
	if err != nil do return p
	cleaned, _ := os.clean_path(full, context.temp_allocator)
	slashed, _ := strings.replace_all(cleaned, "\\", "/", context.temp_allocator)
	return slashed
}

arguments :: proc() -> []string {
	count: i32
	found := win.CommandLineToArgvW(win.GetCommandLineW(), &count)
	args := make([]string, max(count, 1), context.temp_allocator)
	for &arg, i in args do arg, _ = win.wstring_to_utf8(win.wstring(found[i]), -1, context.temp_allocator)
	return args[1:]
}

parse :: proc(args: []string) -> (cfg: Config, ok: bool) {
	if len(args) == 0 do return
	found := false
	for name, verb in VERB_NAMES {
		if name == args[0] {
			cfg.verb = verb
			found = true
		}
	}
	if !found do return
	cfg.veil = os.get_env("KURA_VEIL", context.temp_allocator)
	i := 1
	if cfg.verb == .Probe {
		if i >= len(args) || strings.has_prefix(args[i], "-") do return
		cfg.probe = args[i]
		i += 1
	}
	for ; i < len(args); i += 1 {
		arg := args[i]
		switch {
		case arg == "--":
			cfg.rest = args[i + 1:]
			i = len(args)
		case strings.has_prefix(arg, "-veil:"):
			cfg.veil = strings.trim_prefix(arg, "-veil:")
		case strings.has_prefix(arg, "-folder:"):
			append(&cfg.place, "--folder", strings.trim_prefix(arg, "-folder:"))
		case strings.has_prefix(arg, "-start-menu:"):
			append(&cfg.place, "--start-menu", strings.trim_prefix(arg, "-start-menu:"))
		case strings.has_prefix(arg, "-registry:"):
			append(&cfg.place, "--registry", strings.trim_prefix(arg, "-registry:"))
		case strings.has_prefix(arg, "-build:"):
			cfg.build = strconv.parse_int(strings.trim_prefix(arg, "-build:"), 10) or_return
		case strings.has_prefix(arg, "-commit:"):
			cfg.commit = strings.trim_prefix(arg, "-commit:")
		case arg == "-console":
			cfg.console = true
		case:
			fmt.eprintln("unknown argument:", arg)
			return
		}
	}
	cfg.version = workspace_version()
	if cfg.build > 0 do cfg.version = fmt.tprintf("%s.%d", cfg.version, cfg.build)
	return cfg, true
}

workspace_version :: proc() -> string {
	data, err := os.read_entire_file(path(root(), "..", "Cargo.toml"), context.temp_allocator)
	if err != nil do return "0.0.0"
	in_package := false
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		trimmed := strings.trim_space(line)
		if strings.has_prefix(trimmed, "[") {
			in_package = trimmed == "[workspace.package]"
			continue
		}
		if !in_package || !strings.has_prefix(trimmed, "version") do continue
		quoted := strings.trim_space(trimmed[strings.index_byte(trimmed, '=') + 1:])
		return strings.trim(quoted, "\"")
	}
	return "0.0.0"
}

git :: proc(checkout: string, args: ..string) -> bool {
	state, _, _, err := os.process_exec({command = command_line({"git", "-C", checkout}, args)}, context.temp_allocator)
	return err == nil && state.exit_code == 0
}

resolve_veil :: proc(cfg: Config) -> (veil: string, ok: bool) {
	chosen := cfg.veil != ""
	veil = absolute(chosen ? cfg.veil : path(repository(), "..", "veil"))
	if !os.is_dir(path(veil, "src")) {
		fmt.eprintfln("Kura draws with veil, and there is no checkout at %s. Get it with:\n  git clone %s %s\n  git -C %s checkout %s", veil, VEIL_URL, veil, veil, VEIL_COMMIT)
		return
	}
	if chosen {
		if !git(veil, "merge-base", "--is-ancestor", VEIL_COMMIT, "HEAD") {
			fmt.eprintfln("note: this build needs veil commit %s, and %s doesn't include it", VEIL_COMMIT, veil)
		}
		return veil, true
	}
	if !git(veil, "cat-file", "-e", VEIL_COMMIT + "^{commit}") {
		fmt.eprintfln("Kura needs veil commit %s, and %s doesn't have it. Get it with:\n  git -C %s fetch origin", VEIL_COMMIT, veil, veil)
		return
	}
	return veil_at_commit(veil)
}

repository :: proc() -> string {
	state, out, _, err := os.process_exec({command = {"git", "-C", root(), "rev-parse", "--path-format=absolute", "--git-common-dir"}}, context.temp_allocator)
	if err != nil || state.exit_code != 0 do return path(root(), "..")
	return path(strings.trim_space(string(out)), "..")
}

veil_at_commit :: proc(checkout: string) -> (veil: string, ok: bool) {
	veil = path(root(), "build", "veil", VEIL_COMMIT[:12])
	if os.is_dir(veil) do return veil, true
	partial := fmt.tprintf("%s.partial", veil)
	archive := fmt.tprintf("%s.tar", veil)
	os.remove_all(partial)
	if os.make_directory_all(partial) != nil do return
	defer os.remove(archive)
	run_command({"git", "-C", checkout, "archive", "--format=tar", "-o", archive, VEIL_COMMIT, "src", "shared/odin-vma"}) or_return
	run_command({windows_tar(), "-x", "-f", archive, "-C", partial}) or_return
	return veil, os.rename(partial, veil) == nil
}

windows_tar :: proc() -> string {
	return path(os.get_env("SystemRoot", context.temp_allocator), "System32", "tar.exe")
}

gather_shared :: proc(cfg: Config) -> bool {
	from := path(cfg.veil, "shared", "odin-vma")
	to := path(root(), "build", "shared", "odin-vma")
	recipe, _ := os.read_entire_file(path(from, "premake5.lua"), context.temp_allocator)
	bindings, err := os.read_entire_file(path(from, "vma.odin"), context.temp_allocator)
	if err != nil || !strings.contains(string(recipe), `VMA_VERSION = "` + VMA_VERSION + `"`) {
		fmt.eprintfln("%s isn't for Vulkan Memory Allocator %s; rebuild third_party/vma to match", from, VMA_VERSION)
		return false
	}
	if os.make_directory_all(to) != nil && !os.is_dir(to) do return false
	static_runtime, _ := strings.replace_all(string(bindings), VMA_DYNAMIC_RUNTIME, "", context.temp_allocator)
	target := path(to, "vma.odin")
	current, _ := os.read_entire_file(target, context.temp_allocator)
	if string(current) != static_runtime && os.write_entire_file(target, static_runtime) != nil do return false
	return copy_if_changed(path(root(), "third_party", "vma", VMA_LIBRARY), path(to, VMA_LIBRARY))
}

collections :: proc(cfg: Config) -> []string {
	flags := make([dynamic]string, context.temp_allocator)
	append(&flags, fmt.tprintf("-collection:veil=%s", path(cfg.veil, "src")))
	append(&flags, fmt.tprintf("-collection:shared=%s", path(root(), "build", "shared")))
	append(&flags, "-custom-attribute:shader_shared")
	append(&flags, fmt.tprintf("-define:KURA_VERSION=%s", cfg.version))
	append(&flags, fmt.tprintf("-define:KURA_BUILD=%d", cfg.build))
	append(&flags, "-ignore-unused-defineables")
	return flags[:]
}

run_command :: proc(command: []string, env: []string = nil) -> bool {
	fmt.println(">", strings.join(command, " ", context.temp_allocator))
	process, err := os.process_start({working_dir = root(), command = command, env = env, stdin = os.stdin, stdout = os.stdout, stderr = os.stderr})
	if err != nil {
		fmt.eprintln("could not start", command[0], err)
		return false
	}
	if GetPriorityClass(win.GetCurrentProcess()) == win.BELOW_NORMAL_PRIORITY_CLASS do SetPriorityClass(win.HANDLE(process.handle), win.BELOW_NORMAL_PRIORITY_CLASS)
	state, wait_err := os.process_wait(process)
	if wait_err != nil do return false
	return state.exit_code == 0
}

command_line :: proc(parts: ..[]string) -> []string {
	return slice.concatenate(parts, context.temp_allocator)
}

version_numbers :: proc(version: string) -> string {
	numbers := [4]string{"0", "0", "0", "0"}
	core := version
	if cut := strings.index_any(core, "-+"); cut >= 0 do core = core[:cut]
	for part, i in strings.split(core, ".", context.temp_allocator) {
		if i < 4 do numbers[i] = part
	}
	return strings.join(numbers[:], ",", context.temp_allocator)
}

write_resources :: proc(cfg: Config, dir, name, description: string) -> (rc: string, ok: bool) {
	numbers := version_numbers(cfg.version)
	res := path(root(), "res")
	text := fmt.tprintf(
		`1 ICON "%s/kura.ico"
1 24 "%s/app.manifest"
1 VERSIONINFO
FILEVERSION %s
PRODUCTVERSION %s
FILEOS 0x40004
FILETYPE 0x1
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904B0"
    BEGIN
      VALUE "CompanyName", "Kura"
      VALUE "FileDescription", "%s"
      VALUE "FileVersion", "%s"
      VALUE "ProductName", "Kura"
      VALUE "ProductVersion", "%s"
    END
  END
  BLOCK "VarFileInfo"
  BEGIN
    VALUE "Translation", 0x409, 1200
  END
END
`,
		res,
		res,
		numbers,
		numbers,
		description,
		cfg.version,
		cfg.version,
	)
	if os.make_directory_all(dir) != nil do return
	rc = path(dir, fmt.tprintf("%s.rc", name))
	return rc, os.write_entire_file(rc, text) == nil
}

copy_if_changed :: proc(src, dst: string) -> bool {
	from, from_err := os.stat(src, context.temp_allocator)
	if from_err != nil do return false
	to, to_err := os.stat(dst, context.temp_allocator)
	if to_err == nil && to.size == from.size && time.diff(from.modification_time, to.modification_time) >= 0 do return true
	fmt.println("> copy", src, dst)
	return os.copy_file(dst, src) == nil
}

compile_app :: proc(cfg: Config, exe, gen, subsystem: string, mode: []string) -> bool {
	rc := write_resources(cfg, gen, APP_NAME, "Kura") or_return
	base := []string{"odin", "build", "src", fmt.tprintf("-out:%s", exe), subsystem, fmt.tprintf("-resource:%s", rc)}
	return run_command(command_line(base, mode, collections(cfg)))
}

server_built :: proc(profile: string) -> string {
	target := os.get_env("CARGO_TARGET_DIR", context.temp_allocator)
	if target == "" do target = path(root(), "..", "target")
	return absolute(path(target, profile, SERVER_NAME))
}

build_app :: proc(cfg: Config) -> (exe: string, ok: bool) {
	out_dir := path(root(), "build")
	exe = path(out_dir, APP_NAME + ".exe")
	compile_app(cfg, exe, path(out_dir, "gen", "debug"), cfg.console ? "-subsystem:console" : "-subsystem:windows", {"-debug"}) or_return
	server := server_built("debug")
	if os.exists(server) {
		copy_if_changed(server, path(out_dir, SERVER_NAME)) or_return
	} else {
		fmt.eprintfln("note: %s is not built; run cargo build -p kura or set KURA_BIN", server)
	}
	return exe, true
}

build_uninstaller :: proc(cfg: Config, exe: string) -> bool {
	rc := write_resources(cfg, path(root(), "build", "gen", "setup"), "setup", "Kura Setup") or_return
	return run_command({"odin", "build", "tools/setup", fmt.tprintf("-out:%s", exe), "-subsystem:windows", "-o:speed", SYSTEM_DLLS_ONLY, FILE_NAMES_ONLY, fmt.tprintf("-resource:%s", rc), fmt.tprintf("-define:KURA_VERSION=%s", cfg.version)})
}

build_server :: proc(resources, server: string) -> bool {
	compiled, err := os.read_entire_file(resources, context.temp_allocator)
	if err != nil do return false
	icon_and_version := pe.resources_without_manifest(compiled) or_return
	res := path(root(), "build", "gen", "release", "server.res")
	if os.write_entire_file(res, icon_and_version) != nil do return false
	cargo := []string{"cargo", "rustc", "--release", "-p", "kura", "--bin", "kura", "--manifest-path", path(root(), "..", "Cargo.toml"), "--", "-C", fmt.tprintf("link-arg=%s", res)}
	run_command(cargo, release_environment()) or_return
	if !os.exists(server) {
		fmt.eprintln("cargo left no server at", server)
		return false
	}
	return true
}

release :: proc(cfg: Config) -> bool {
	if cfg.console {
		fmt.eprintln("a release has no console window; -console is for build and run")
		return false
	}
	out_dir := path(root(), "build", "release")
	gen := path(root(), "build", "gen", "release")
	os.remove_all(out_dir)
	if os.make_directory_all(out_dir) != nil do return false
	compile_app(cfg, path(out_dir, APP_NAME + ".exe"), gen, "-subsystem:windows", {"-o:speed", "-define:VEIL_VALIDATION=false", MEDIA_ON_FIRST_USE, FILE_NAMES_ONLY}) or_return
	build_uninstaller(cfg, path(out_dir, setup.UNINSTALL_EXE)) or_return
	server := server_built("release")
	build_server(path(gen, APP_NAME + ".res"), server) or_return
	copy_if_changed(server, path(out_dir, SERVER_NAME)) or_return
	for file in setup.FILES do check_release(path(out_dir, file), file != SERVER_NAME) or_return
	fmt.printfln("Kura %s is ready in %s", cfg.version, absolute(out_dir))
	return true
}

check_release :: proc(exe: string, windowed: bool) -> bool {
	data, err := os.read_entire_file(exe, context.temp_allocator)
	if err != nil {
		fmt.eprintln("missing", exe)
		return false
	}
	if names_home(data) {
		fmt.eprintfln("error: %s contains the path of your home folder", exe)
		return false
	}
	image, ok := pe.read(data)
	if !ok {
		fmt.eprintln(exe, "is not a 64-bit Windows program")
		return false
	}
	fmt.printfln("%s imports %s", exe, strings.join(image.imports, ", ", context.temp_allocator))
	if len(image.delayed) > 0 do fmt.printfln("  and on first use %s", strings.join(image.delayed, ", ", context.temp_allocator))
	if unknown := pe.strangers(image); len(unknown) > 0 {
		fmt.eprintfln("error: %s needs %s, which Windows doesn't include; it would not start on a clean PC", exe, strings.join(unknown, ", ", context.temp_allocator))
		return false
	}
	if windowed && image.subsystem != pe.SUBSYSTEM_WINDOWS {
		fmt.eprintfln("error: %s would open a console window", exe)
		return false
	}
	if !slice.contains(image.resources, pe.RESOURCE_GROUP_ICON) || !slice.contains(image.resources, pe.RESOURCE_VERSION) {
		fmt.eprintfln("error: %s has no icon or no version", exe)
		return false
	}
	return true
}

setup_path :: proc(cfg: Config) -> string {
	return path(root(), "build", cfg.build > 0 ? updates.setup_name(cfg.build) : setup.SETUP_EXE)
}

package_release :: proc(cfg: Config) -> bool {
	exe := setup_path(cfg)
	payload := setup.payload_from(path(root(), "build", "release"), context.temp_allocator) or_return
	if !setup.payload_pack(payload, exe) {
		fmt.eprintln("could not pack", exe)
		return false
	}
	check_release(exe, true) or_return
	data, err := os.read_entire_file(exe, context.temp_allocator)
	if err != nil do return false
	fmt.printfln("packed %s, %d bytes", absolute(exe), len(data))
	if cfg.build == 0 do return true
	manifest := updates.manifest_write(updates.manifest_of(cfg.build, cfg.commit, data)) or_return
	return os.write_entire_file(path(root(), "build", updates.MANIFEST), manifest) == nil
}

Net :: enum {
	Kura,
	Core,
}

NET_NAMES := [Net]string {
	.Kura = "all",
	.Core = "core_net",
}

Package :: struct {
	dir:      string,
	label:    string,
	tests:    [dynamic]string,
	marked:   int,
	net:      Net,
}

odin_packages :: proc(dir: string, out: ^[dynamic]Package) {
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	found := Package {
		dir   = dir,
		label = strings.trim_prefix(strings.trim_prefix(dir, path(root(), "src")), "/"),
		tests = make([dynamic]string, context.temp_allocator),
	}
	if found.label == "" do found.label = "main"
	has_odin := false
	for entry in entries {
		if entry.type == .Directory {
			odin_packages(path(dir, entry.name), out)
		} else if strings.has_suffix(entry.name, ".odin") {
			has_odin = true
			data, read_err := os.read_entire_file(path(dir, entry.name), context.temp_allocator)
			if read_err == nil do find_tests(&found, string(data))
		}
	}
	if has_odin do append(out, found)
}

find_tests :: proc(pkg: ^Package, source: string) {
	if strings.contains(source, `"core:net"`) do pkg.net = .Core
	pkg.marked += strings.count(source, "@(test")
	rest := source
	marked := false
	for line in strings.split_lines_iterator(&rest) {
		end := strings.index(line, " :: proc(t: ^testing.T)")
		if marked && end > 0 do append(&pkg.tests, line[:end])
		marked = line == "@(test)"
	}
}

Job :: struct {
	name:     string,
	commands: [2][]string,
	output:   strings.Builder,
	passed:   bool,
}

run_into :: proc(log: string, command: []string) -> (code: int, ok: bool) {
	file, open_err := os.open(log, {.Write, .Create, .Trunc, .Inheritable})
	if open_err != nil do return
	defer os.close(file)
	process, err := os.process_start({working_dir = root(), command = command, stdout = file, stderr = file})
	if err != nil do return
	state, wait_err := os.process_wait(process)
	return state.exit_code, wait_err == nil
}

jobs_run :: proc(jobs: []Job) -> (failed: int) {
	os.make_directory_all(path(root(), "build", "log"))
	threads := make([]^thread.Thread, len(jobs), context.temp_allocator)
	for &job, i in jobs do threads[i] = thread.create_and_start_with_poly_data(&job, job_run)
	for t in threads do thread.join(t)
	for job in jobs do failed += int(!job.passed)
	return failed
}

job_run :: proc(job: ^Job) {
	defer free_all(context.temp_allocator)
	log := path(root(), "build", "log", fmt.tprintf("%s.txt", job.name))
	for command in job.commands do if len(command) > 0 {
		fmt.sbprintln(&job.output, ">", strings.join(command, " ", context.temp_allocator))
		code, ran := run_into(log, command)
		said, _ := os.read_entire_file(log, context.temp_allocator)
		strings.write_bytes(&job.output, said)
		if !ran do fmt.sbprintln(&job.output, "could not start", command[0])
		if !ran || code != 0 do return
	}
	job.passed = true
}

test_job :: proc(cfg: Config, name: string, packages: []Package) -> (job: Job, tests: int, ok: bool) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintln(&b, "package kura_tests\n\nimport \"core:testing\"")
	for pkg, i in packages do fmt.sbprintfln(&b, "import p%d \"%s\"", i, path("../../../..", strings.trim_prefix(pkg.dir, path(root(), ""))))
	for pkg, i in packages {
		label, _ := strings.replace_all(pkg.label, "/", "_", context.temp_allocator)
		for proc_name in pkg.tests do fmt.sbprintfln(&b, "\n@(test)\n%s__%s :: proc(t: ^testing.T) {{p%d.%s(t)}}", label, proc_name, i, proc_name)
		tests += len(pkg.tests)
	}
	dir := path(root(), "build", "gen", "tests", name)
	if os.make_directory_all(dir) != nil && !os.is_dir(dir) do return
	if os.write_entire_file(path(dir, "all.odin"), strings.to_string(b)) != nil do return
	exe := path(root(), "build", "test", fmt.tprintf("%s.exe", name))
	build := []string{"odin", "build", dir, "-build-mode:test", fmt.tprintf("-out:%s", exe), "-debug"}
	job.name = name
	job.commands = {command_line(build, SHORT_WAITS, collections(cfg)), command_line({exe})}
	return job, tests, true
}

test :: proc(cfg: Config) -> bool {
	packages := make([dynamic]Package, context.temp_allocator)
	odin_packages(path(root(), "src"), &packages)
	slice.sort_by(packages[:], proc(a, b: Package) -> bool {return a.dir < b.dir})
	os.make_directory_all(path(root(), "build", "test"))
	jobs := make([dynamic]Job, context.temp_allocator)
	groups: [Net][dynamic]Package
	for &group in groups do group = make([dynamic]Package, context.temp_allocator)
	for pkg in packages {
		if len(pkg.tests) != pkg.marked {
			fmt.eprintfln("%s marks %d tests, but only %d read as `@(test)` over `name :: proc(t: ^testing.T)`", pkg.dir, pkg.marked, len(pkg.tests))
			return false
		}
		if len(pkg.tests) > 0 {
			append(&groups[pkg.net], pkg)
		} else {
			append(&jobs, Job{name = fmt.tprintf("odin_check_%d", len(jobs)), commands = {0 = command_line({"odin", "check", pkg.dir, "-no-entry-point"}, collections(cfg))}})
		}
	}
	checked := len(jobs)
	tests := 0
	for group, net in groups do if len(group) > 0 {
		job, count, ok := test_job(cfg, NET_NAMES[net], group[:])
		if !ok do return false
		append(&jobs, job)
		tests += count
	}
	failed := jobs_run(jobs[:])
	for job in jobs do fmt.print(strings.to_string(job.output))
	fmt.printfln("%d packages: %d tests in %d, %d checked, %d of %d jobs failed", len(packages), tests, len(packages) - checked, checked, failed, len(jobs))
	return failed == 0
}

server_for :: proc(exe: string) -> string {
	if bin := os.get_env("KURA_BIN", context.temp_allocator); bin != "" do return bin
	beside := path(exe[:strings.last_index_byte(exe, '/')], SERVER_NAME)
	return beside
}

verify :: proc(cfg: Config) -> bool {
	runner := path(root(), "build", "verify.exe")
	os.make_directory_all(path(root(), "build", "log"))
	compile := Job {
		name     = "build_verify",
		commands = {0 = command_line({"odin", "build", path(root(), "tools", "verify"), fmt.tprintf("-out:%s", runner), "-debug"}, collections(cfg))},
	}
	compiling := thread.create_and_start_with_poly_data(&compile, job_run)
	exe, built := build_app(cfg)
	thread.join(compiling)
	fmt.print(strings.to_string(compile.output))
	if !built || !compile.passed do return false
	env := environment(fmt.tprintf("KURA_APP=%s", absolute(exe)), fmt.tprintf("KURA_BIN=%s", absolute(server_for(exe))))
	return run_command(command_line({runner}, cfg.rest), env)
}

probe_command :: proc(cfg: Config, name: string) -> (exe: string, compile: []string) {
	exe = path(root(), "build", "probes", fmt.tprintf("%s.exe", name))
	return exe, command_line({"odin", "build", path(root(), "probes", name), fmt.tprintf("-out:%s", exe), "-debug"}, collections(cfg))
}

environment :: proc(extra: ..string) -> []string {
	env, _ := os.environ(context.temp_allocator)
	return command_line(env, extra)
}

release_environment :: proc() -> []string {
	home := os.get_env("USERPROFILE", context.temp_allocator)
	return environment(
		fmt.tprintf("CARGO_ENCODED_RUSTFLAGS=-Ctarget-feature=+crt-static\x1f--remap-path-prefix=%s=~", home),
		fmt.tprintf("CFLAGS=/d1trimfile:%s\\", home),
	)
}

names_home :: proc(data: []u8) -> bool {
	home := os.get_env("USERPROFILE", context.temp_allocator)
	if home == "" do return false
	slashed, _ := strings.replace_all(home, "\\", "/", context.temp_allocator)
	return strings.contains(string(data), home) || strings.contains(string(data), slashed)
}

main :: proc() {
	cfg, ok := parse(arguments())
	if !ok {
		usage()
		os.exit(2)
	}
	if cfg.verb != .Uninstall {
		cfg.veil, ok = resolve_veil(cfg)
		if !ok || !gather_shared(cfg) do os.exit(1)
	}
	if cfg.verb != .Build && cfg.verb != .Run && GetPriorityClass(win.GetCurrentProcess()) != win.IDLE_PRIORITY_CLASS do SetPriorityClass(win.GetCurrentProcess(), win.BELOW_NORMAL_PRIORITY_CLASS)
	done := false
	switch cfg.verb {
	case .Build:
		_, done = build_app(cfg)
	case .Release:
		done = release(cfg)
	case .Package:
		done = release(cfg) && package_release(cfg)
	case .Install:
		done = release(cfg) && package_release(cfg) && run_command(command_line({setup_path(cfg), "--quiet"}, cfg.place[:]))
	case .Uninstall:
		exe := path(root(), "build", setup.UNINSTALL_EXE)
		done = build_uninstaller(cfg, exe) && run_command(command_line({exe, "--quiet"}, cfg.place[:]))
	case .Run:
		exe, built := build_app(cfg)
		done = built && run_command(command_line({exe}, cfg.rest))
	case .Test:
		done = test(cfg)
	case .Check:
		done = test(cfg) && verify(cfg)
	case .Verify:
		done = verify(cfg)
	case .Probe:
		dir := path(root(), "probes", cfg.probe)
		if !os.is_dir(dir) {
			fmt.eprintln("no probe at", dir)
		} else {
			os.make_directory_all(path(root(), "build", "probes"))
			exe, compile := probe_command(cfg, cfg.probe)
			done = run_command(compile) && run_command(command_line({exe}, cfg.rest))
		}
	}
	os.exit(done ? 0 : 1)
}
