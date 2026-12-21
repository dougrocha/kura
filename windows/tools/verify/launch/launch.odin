package launch

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "../../../src/model"
import "../../../src/server"
import "../../../src/sys"

CONFIG_TOML :: "[sync]\ntailscale = false\n"

READY_TIMEOUT :: 60 * time.Second

REMOVE_ATTEMPTS :: 20

LOOPBACK_VARIABLE :: "KURA_LOOPBACK_ONLY"

LOOPBACK_ONLY :: LOOPBACK_VARIABLE + "=1"

Proof :: struct {
	mutex:   sync.Mutex,
	done:    bool,
	binary:  string,
	bytes:   []u8,
	problem: string,
}

First_Event :: struct {
	arrived: sync.Sema,
	event:   model.Msg,
}

@(private = "file")
proof: Proof

windows_root :: proc() -> string {
	here := strings.trim_right(#directory, "/\\")
	return here[:len(here) - len("/tools/verify/launch")]
}

join :: proc(parts: ..string) -> string {
	joined, _ := os.join_path(parts, context.temp_allocator)
	return joined
}

checkout_of_worktree :: proc(repo: string) -> string {
	data, err := os.read_entire_file_from_path(join(repo, ".git"), context.temp_allocator)
	if err != nil do return ""
	text := strings.trim_space(string(data))
	if !strings.has_prefix(text, "gitdir:") do return ""
	gitdir, _ := strings.replace_all(strings.trim_space(text[len("gitdir:"):]), "\\", "/", context.temp_allocator)
	cut := strings.index(gitdir, "/.git/worktrees/")
	if cut < 0 do return ""
	return gitdir[:cut]
}

remove_folder :: proc(path: string) -> bool {
	for _ in 0 ..< REMOVE_ATTEMPTS {
		remove_tree(path)
		if !os.exists(path) do return true
		time.sleep(100 * time.Millisecond)
	}
	return false
}

@(private = "file")
remove_tree :: proc(path: string) {
	entries, _ := os.read_all_directory_by_path(path, context.temp_allocator)
	for entry in entries {
		if entry.type == .Directory {
			remove_tree(entry.fullpath)
		} else {
			os.remove(entry.fullpath)
		}
	}
	os.remove(path)
}

server_start :: proc(s: ^server.Supervisor, o: server.Options, post: server.Post, user: rawptr) -> (refused: string) {
	if o.external == "" do refused = refusal(o.binary, server.serve_arguments(o, context.temp_allocator), o.env)
	if refused == "" do start_loopback_only(s, o, post, user)
	return
}

app_spawn :: proc(spawn: sys.job_Spawn, env: []string) -> (child: sys.job_Process, problem: string) {
	problem = app_refusal(spawn.application, env)
	if problem != "" do return
	all := make([dynamic]string, context.temp_allocator)
	append(&all, ..env)
	append(&all, LOOPBACK_ONLY)
	spawn := spawn
	spawn.environment = server.environment_block(all[:], context.temp_allocator)
	error: u32
	child, error = sys.job_spawn(spawn)
	if error != 0 do problem = fmt.tprintf("couldn't start %s (error %d)", spawn.application, error)
	return
}

app_refusal :: proc(app: string, env: []string) -> string {
	if problem := folder_problem("KURA_APP_STATE", setting(env, "KURA_APP_STATE")); problem != "" do return fmt.tprintf("refused to start %s: %s", app, problem)
	if setting(env, "KURA_URL") != "" do return ""
	options := server.Options {
		binary    = setting(env, "KURA_BIN"),
		library   = setting(env, "KURA_LIBRARY"),
		sync      = true,
		sync_bind = setting(env, "KURA_SYNC_BIND"),
	}
	if options.binary == "" do options.binary = join(os.dir(app), server.SERVER_EXE)
	return refusal(options.binary, server.serve_arguments(options, context.temp_allocator), env)
}

refusal :: proc(binary: string, args, env: []string) -> string {
	problem := address_problem(args)
	if problem == "" do problem = places_problem(args, env)
	if problem != "" do return fmt.tprintf("refused to start %s: %s", binary, problem)
	if !os.exists(binary) do return ""
	if problem := prove(&proof); problem != "" do return fmt.tprintf("refused to start %s: %s", binary, problem)
	if !same_bytes(binary, proof.bytes) do return fmt.tprintf("refused to start %s: it is not the same file as %s, the one checked for open ports", binary, proof.binary)
	return ""
}

address_problem :: proc(args: []string) -> string {
	if !is_loopback(value_after(args, "--bind")) do return fmt.tprintf("--bind %q is not a loopback address", value_after(args, "--bind"))
	if slice.contains(args, "--sync") && !is_loopback(value_after(args, "--sync-bind")) do return fmt.tprintf("--sync-bind %q is not a loopback address (set KURA_SYNC_BIND=127.0.0.1:0)", value_after(args, "--sync-bind"))
	return ""
}

places_problem :: proc(args, env: []string) -> string {
	state := value_after(args, "--state")
	if state == "" do state = setting(env, "KURA_STATE")
	if problem := folder_problem("--library", value_after(args, "--library")); problem != "" do return problem
	if problem := folder_problem("KURA_STATE", state); problem != "" do return problem
	return folder_problem("KURA_CONFIG", setting(env, "KURA_CONFIG"))
}

folder_problem :: proc(name, path: string) -> string {
	if path == "" do return fmt.tprintf("%s is not set, so it would use the user's own folder", name)
	temp, _ := os.temp_directory(context.temp_allocator)
	users_temp := join(os.get_env("LOCALAPPDATA", context.temp_allocator), "Temp")
	for folder in ([3]string{temp, users_temp, windows_root()}) do if is_inside(path, folder) do return ""
	return fmt.tprintf("%s is %s, which is neither in the temp folder nor in %s", name, path, windows_root())
}

port_problem :: proc(found: []Listener) -> string {
	if len(found) == 0 do return "it opened no port, so the check proves nothing"
	for l in found do if !l.loopback do return fmt.tprintf("it opens %s even on a loopback address, so Windows Firewall would ask", listener_text(l))
	return ""
}

trusted_server :: proc() -> string {
	repo := join(windows_root(), "..")
	if checkout := checkout_of_worktree(repo); checkout != "" do repo = checkout
	return join(repo, "target", "debug", server.SERVER_EXE)
}

@(private = "file")
start_loopback_only :: proc(s: ^server.Supervisor, o: server.Options, post: server.Post, user: rawptr) {
	env := make([dynamic]string, context.temp_allocator)
	append(&env, ..o.env)
	append(&env, LOOPBACK_ONLY)
	o := o
	o.env = env[:]
	server.start(s, o, post, user)
}

@(private = "file")
prove :: proc(p: ^Proof) -> string {
	sync.guard(&p.mutex)
	if p.done do return p.problem
	p.done = true
	context.allocator = runtime.heap_allocator()
	p.binary = strings.clone(trusted_server())
	bytes, err := os.read_entire_file_from_path(p.binary, context.allocator)
	p.bytes = bytes
	problem: string
	switch {
	case err != nil:
		problem = "it is missing, so nothing can be checked: run cargo build -p kura"
	case !strings.contains(string(bytes), LOOPBACK_VARIABLE):
		problem = "it is too old to obey " + LOOPBACK_VARIABLE + ", so it was not started: run cargo build -p kura"
	case:
		problem = ports_of_trusted(p)
	}
	if problem != "" do p.problem = fmt.aprintf("%s: %s", p.binary, problem)
	return p.problem
}

@(private = "file")
keep_first_event :: proc(user: rawptr, event: model.Msg) {
	first := (^First_Event)(user)
	if first.event != nil {
		server.release(event)
		return
	}
	first.event = event
	sync.sema_post(&first.arrived)
}

@(private = "file")
ports_of_trusted :: proc(p: ^Proof) -> string {
	root, err := os.make_directory_temp("", "kura-check-*", context.allocator)
	if err != nil do return "couldn't make a temp folder to check it in"
	defer delete(root)
	defer remove_folder(root)
	config := join(root, "config.toml")
	if os.write_entire_file(config, CONFIG_TOML) != nil do return "couldn't write its config.toml"
	options := server.Options {
		binary    = p.binary,
		library   = join(root, "library"),
		sync      = true,
		sync_bind = "127.0.0.1:0",
		env       = {fmt.tprintf("KURA_STATE=%s", join(root, "state")), fmt.tprintf("KURA_CONFIG=%s", config)},
	}
	first: First_Event
	s: server.Supervisor
	start_loopback_only(&s, options, keep_first_event, &first)
	defer {
		server.stop(&s)
		server.release(first.event)
	}
	if !sync.sema_wait_with_timeout(&first.arrived, READY_TIMEOUT) do return "it was not ready within a minute"
	#partial switch event in first.event {
	case model.Server_Exited:
		return fmt.tprintf("it did not start: %s", event.message)
	case model.Server_Failed:
		return fmt.tprintf("it did not start: %s", event.message)
	}
	found, read := listeners_of(s.child.pid)
	if !read do return "its open ports can't be read"
	if problem := port_problem(found[:]); problem != "" do return problem
	return same_bytes(p.binary, p.bytes) ? "" : "it was replaced while being checked: run this again"
}

@(private = "file")
same_bytes :: proc(path: string, wanted: []u8) -> bool {
	data, err := os.read_entire_file_from_path(path, runtime.heap_allocator())
	defer delete(data, runtime.heap_allocator())
	return err == nil && string(data) == string(wanted)
}

@(private = "file")
is_inside :: proc(path, folder: string) -> bool {
	plain :: proc(path: string) -> string {
		clean, _ := filepath.clean(path, context.temp_allocator)
		slashes, _ := strings.replace_all(clean, "\\", "/", context.temp_allocator)
		return strings.to_lower(strings.trim_right(slashes, "/"), context.temp_allocator)
	}
	return folder != "" && strings.has_prefix(plain(path), fmt.tprintf("%s/", plain(folder)))
}

@(private = "file")
is_loopback :: proc(address: string) -> bool {
	if strings.has_prefix(address, "[::1]:") do return true
	return strings.has_prefix(address, "127.") && strings.trim_left(address, "0123456789.:") == ""
}

@(private = "file")
value_after :: proc(args: []string, flag: string) -> string {
	at, found := slice.linear_search(args, flag)
	return found && at + 1 < len(args) ? args[at + 1] : ""
}

@(private = "file")
setting :: proc(env: []string, name: string) -> string {
	#reverse for entry in env {
		cut := strings.index_byte(entry, '=')
		if cut > 0 && strings.equal_fold(entry[:cut], name) do return entry[cut + 1:]
	}
	return os.get_env(name, context.temp_allocator)
}
