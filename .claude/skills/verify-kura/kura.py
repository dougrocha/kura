#!/usr/bin/env python3
"""Drives the real kura in throwaway instances and checks what it does. Works on Windows, macOS and Linux.

kura.py doctor                     is this PC and checkout ready, and is a started run healthy? changes nothing
kura.py prove FEATURE...|all       build kura, drive it, check the results, keep evidence, clean up
kura.py app [SCRIPT]               Windows: play one of windows/tests/ui, or all of them, in the real app
kura.py pictures before|after      Windows: take pictures of the app; "after" also writes what changed

To drive it by hand:
kura.py up [NAME...]               build, then start instances (default: a) with sync on; prints their addresses
kura.py cli NAME ARGS...           run kura on that instance's library
kura.py http NAME METHOD PATH [-d JSON | -f FILE] [-H 'NAME: VALUE']...
kura.py pair NAME OTHER            pair two instances, as `kura sync pair` does with a link
kura.py png FILE SEED              write a small picture; every seed gives a different one
kura.py tui NAME                   open the terminal UI in a Rex tab; then: keys NAME KEY..., type NAME TEXT, screen NAME
kura.py down                       stop everything this run started and remove it; the evidence stays

KV_RUN names the run (default: main), so two agents can each have one.
Evidence is in target/verify/<run>/<time>/<feature>/; put what you drive by hand in target/verify/ too.
`app` with a script name also plays one you just wrote; windows/tests/ui/README.md explains the steps.
"""
import hashlib, http.client, json, os, re, shutil, socket, struct, subprocess, sys, tempfile, time, zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = os.name == "nt"
EXE = ".exe" if WINDOWS else ""
TARGET = ROOT / "target/verify-build"  # not target: worktrees build there too, and cargo then takes their kura for ours
BUILT = TARGET / f"debug/kura{EXE}"
RUN = os.environ.get("KV_RUN", "main")
if not re.fullmatch(r"[a-z0-9]{1,12}", RUN):
    sys.exit("KV_RUN must be 1 to 12 small letters or digits")
SCRATCH = Path(tempfile.gettempdir()).resolve() / f"kv-{RUN}"
KURA = SCRATCH / f"bin/kura{EXE}"  # our own copy: its path tells our servers from the user's
EVIDENCE = ROOT / "target/verify" / RUN
SHOTS = ROOT / "windows/build/shots"
USERS_PORTS = (7878, 7879)
SOURCES = ("Cargo.toml", "Cargo.lock", "src", "crates/hako/src", "crates/kura-core/src", "crates/kura-core/migrations", "crates/kura-server/src")


def stop_with(message):
    sys.exit(f"kura.py: {message}")


def until(test, seconds=10.0):
    end = time.monotonic() + seconds
    while True:
        value = test()
        if value or time.monotonic() > end:
            return value
        time.sleep(0.05)


# Processes

def image_of(pid):
    """The program file a process runs, or None when it has ended."""
    if WINDOWS:
        import ctypes, ctypes.wintypes as w
        k = ctypes.WinDLL("kernel32")
        k.OpenProcess.restype = ctypes.c_void_p
        k.WaitForSingleObject.argtypes = [ctypes.c_void_p, w.DWORD]
        k.QueryFullProcessImageNameW.argtypes = [ctypes.c_void_p, w.DWORD, w.LPWSTR, ctypes.POINTER(w.DWORD)]
        k.CloseHandle.argtypes = [ctypes.c_void_p]
        handle = k.OpenProcess(0x101000, False, pid)
        if not handle:
            return None
        try:
            if k.WaitForSingleObject(handle, 0) == 0:
                return None
            buffer, size = ctypes.create_unicode_buffer(1024), w.DWORD(1024)
            return Path(buffer.value) if k.QueryFullProcessImageNameW(handle, 0, buffer, ctypes.byref(size)) else None
        finally:
            k.CloseHandle(handle)
    if sys.platform == "linux":
        try:
            if Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] == "Z":
                return None
            return Path(os.readlink(f"/proc/{pid}/exe"))
        except OSError:
            return None
    out = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return Path(out) if out else None


def is_ours(pid):
    image = image_of(pid)
    return bool(image) and image.resolve() == KURA.resolve()


def stop(pid):
    if is_ours(pid):
        os.kill(pid, 15)  # on Windows this ends it at once
        until(lambda: not is_ours(pid))
    if is_ours(pid):
        os.kill(pid, 9)
        until(lambda: not is_ours(pid))
    return not is_ours(pid)


# Instances

class Instance:
    def __init__(self, name):
        if not re.fullmatch(r"[a-z0-9]{1,8}", name):
            stop_with(f"'{name}' can't name an instance: use 1 to 8 small letters or digits")
        self.name, self.dir = name, SCRATCH / name
        self.library, self.state = self.dir / "library", self.dir / "state"
        self.config, self.about = self.dir / "config.toml", self.dir / "server.json"
        self.log = self.dir / "server.log"

    def make(self):
        self.state.mkdir(parents=True)
        self.config.write_text("[sync]\ntailscale = false\n", encoding="utf-8")
        return self

    def env(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith("KURA_")}
        return env | {"KURA_CONFIG": str(self.config), "KURA_LOOPBACK_ONLY": "1"}

    def command(self, *args):
        return [str(KURA), "--library", str(self.library), "--state", str(self.state), *map(str, args)]

    def cli(self, *args):
        if not self.dir.is_dir():
            stop_with(f"there is no instance '{self.name}': run 'up {self.name}' first")
        refuse(args)
        return subprocess.run(self.command(*args), env=self.env(), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, encoding="utf-8", timeout=60)

    def serve(self):
        with open(self.log, "wb") as log:
            detach = {"creationflags": 0x08000200} if WINDOWS else {"start_new_session": True}
            child = subprocess.Popen(self.command("serve", "--bind", "127.0.0.1:0", "--sync", "--sync-bind", "127.0.0.1:0"),
                                     env=self.env(), stdin=subprocess.DEVNULL, stdout=log, stderr=log, **detach)
        self.about.write_text(json.dumps({"pid": child.pid}))

        def ready():
            text = self.log.read_text(encoding="utf-8", errors="replace")
            line = re.search(r"^kura-server ready (\{.*\})$", text, re.M)
            sync = re.search(r"^kura-server: sync on (\S+)", text, re.M)
            return line and sync and (json.loads(line[1])["url"], sync[1]) or child.poll() is not None
        found = until(ready, 20)
        if not isinstance(found, tuple):
            stop(child.pid)
            stop_with(f"{self.name}'s server didn't get ready:\n{self.log.read_text(encoding='utf-8', errors='replace')}")
        self.about.write_text(json.dumps({"pid": child.pid, "url": found[0], "sync": found[1]}))
        return self

    def server(self):
        if not self.about.exists():
            stop_with(f"'{self.name}' has no server: run 'up {self.name}' first")
        return json.loads(self.about.read_text())

    def http(self, method, path, body=None, headers=None):
        """(status, headers, body) from the instance's own server."""
        address = self.server()["url"].removeprefix("http://")
        connection = http.client.HTTPConnection(address, timeout=20)
        kind = {"Content-Type": "application/json"} if isinstance(body, str) else {}
        connection.request(method, path, body, kind | (headers or {}))
        reply = connection.getresponse()
        return reply.status, dict(reply.getheaders()), reply.read()

    def json(self, method, path, value=None):
        return json.loads(self.http(method, path, None if value is None else json.dumps(value))[2] or b"null")

    def control(self, method, path):
        """The private channel the apps and `kura sync` use to steer a running server."""
        if WINDOWS:
            token, port = (self.state / "device/sync.control").read_text().strip().removeprefix("tcp://").split("@127.0.0.1:")
            connection = http.client.HTTPConnection("127.0.0.1", int(port), timeout=40)
            headers = {"Authorization": f"Bearer {token}"}
        else:
            connection, headers = http.client.HTTPConnection("kura", timeout=40), {}
            connection.sock = socket.socket(socket.AF_UNIX)
            connection.sock.settimeout(40)
            connection.sock.connect(str(self.state / "device/sync.sock"))
        connection.request(method, path, headers=headers)
        reply = connection.getresponse()
        body = reply.read()
        if reply.status >= 300:
            stop_with(f"{method} {path} on {self.name}: {reply.status} {body.decode()}")
        return json.loads(body or b"null")

    def images(self):
        return {i["name"]: sorted(i["tags"]) for i in self.json("GET", "/images")}


def refuse(args):
    words = [str(a) for a in args if not str(a).startswith("-")]
    first = " ".join(words[:2])
    if any(str(a).split("=")[0] in ("--library", "--state") for a in args):
        stop_with("the instance already sets --library and --state")
    if first.startswith("add http"):
        stop_with("adding a link downloads from the internet: add a file made by 'png' instead")
    if first.startswith("pick"):
        stop_with("kura pick copies to the user's real clipboard, so it can't be driven here")
    if first.startswith("tui") or first.startswith("serve"):
        stop_with("use 'up NAME' for a server and 'tui NAME' for the terminal UI")
    if first == "sync pair" and len(words) == 2:
        stop_with("'kura sync pair' shows a link until it is stopped, so it would hang: use 'pair NAME OTHER'")
    for word in words[2:]:
        if words[0] == "sync" and re.search(rf":({'|'.join(map(str, USERS_PORTS))})\b", word):
            stop_with(f"{word} is the user's own Kura")


def refuse_http(method, path):
    if not path.startswith("/"):
        stop_with(f"'{path}' isn't a path. Git Bash turns /search into a Windows path: put MSYS_NO_PATHCONV=1 before the command")
    if path.startswith("/events"):
        stop_with("GET /events never ends: use events() in a prove_ function")
    if method == "POST" and path.startswith("/imports"):
        stop_with("POST /imports downloads from the internet")
    return path.replace("#", "%23")  # or the server never sees what follows


def pair(one, other):
    """Shows `other`'s link with the real command, and pairs `one` through it."""
    shown = subprocess.Popen(other.command("sync", "pair"), env=other.env(), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, encoding="utf-8")
    try:
        link = next((m[0] for line in shown.stdout if (m := re.search(r"kura://pair\?[^'\s]+", line))), None)
        if not link:
            stop_with(f"{other.name} showed no pairing link")
        return one.cli("sync", "pair", link)
    finally:
        shown.kill()
        shown.wait()


def png(path, seed):
    h = hashlib.sha256(str(seed).encode()).digest()
    side = 32
    rows = b"".join(b"\0" + bytes(h[(x // 4 + y // 4 + c) % 32] for x in range(side) for c in range(3)) for y in range(side))
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    Path(path).write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0))
                           + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
    return path


# A run

def build():
    if not BUILT.exists():
        print("building kura for the first time here, which takes a minute or two", flush=True)
    env = os.environ | {"SQLX_OFFLINE": "true", "CARGO_TARGET_DIR": str(TARGET)}
    if subprocess.run(["cargo", "build", "-q", "-p", "kura"], cwd=ROOT, env=env).returncode:
        stop_with("kura didn't build")


def begin():
    if SCRATCH.exists():
        stop_with(f"the run '{RUN}' is already up in {SCRATCH}: use it, stop it with 'down', or set KV_RUN to start another")
    build()
    KURA.parent.mkdir(parents=True)
    shutil.copy2(BUILT, KURA)


def instances():
    return [Instance(d.name) for d in sorted(SCRATCH.iterdir()) if d.is_dir() and d.name != "bin"] if SCRATCH.exists() else []


def down():
    if not SCRATCH.exists():
        print(f"the run '{RUN}' isn't up")
        return 0
    left = []
    for i in instances():
        tab = i.dir / "rex-block"
        if tab.exists():
            subprocess.run(["rex", "block", "close", tab.read_text()], capture_output=True)
        if i.about.exists() and not stop(i.server()["pid"]):
            left.append(i.server()["pid"])
    if left:
        stop_with(f"still running: {left}; {SCRATCH} was kept")
    until(lambda: shutil.rmtree(SCRATCH, ignore_errors=True) or not SCRATCH.exists())
    if SCRATCH.exists():
        stop_with(f"couldn't remove all of {SCRATCH}")
    print(f"stopped the run '{RUN}' and removed {SCRATCH}")
    return 0


class Evidence:
    def __init__(self, feature):
        self.dir = EVIDENCE / time.strftime("%Y%m%d-%H%M%S") / feature
        self.dir.mkdir(parents=True)
        self.failed = 0

    def note(self, text):
        with open(self.dir / "transcript.txt", "a", encoding="utf-8") as f:
            f.write(text.rstrip() + "\n")

    def check(self, ok, what, got=None):
        line = f"{'ok  ' if ok else 'FAIL'}  {what}" + ("" if ok or got is None else f"\n      got: {got}")
        print(line, flush=True)
        self.note(line)
        self.failed += not ok
        return bool(ok)

    def cli(self, instance, *args):
        done = instance.cli(*args)
        self.note(f"{instance.name}$ kura {' '.join(map(str, args))}\n{done.stdout}exit code {done.returncode}")
        return done.stdout.strip() if done.returncode == 0 else f"exit code {done.returncode}: {done.stdout.strip()}"

    def http(self, instance, method, path, body=None, headers=None):
        status, head, data = instance.http(method, path, body, headers)
        text = data.decode() if head.get("content-type", "").startswith(("application/json", "text/")) else f"{len(data)} bytes of {head.get('content-type')}"
        self.note(f"{instance.name}$ {method} {path} {headers or ''}\n{status} {text}")
        return status, head, data


def two_pictures(ev, a):
    one, two = png(a.dir / "one.png", 1), png(a.dir / "two.png", 2)
    ev.cli(a, "add", one, "-n", "alpha", "-t", "cat")
    ev.cli(a, "add", two, "-n", "beta", "-t", "dog")
    return one


def prove_library(ev):
    a = Instance("a").make()
    one = two_pictures(ev, a)
    stored = a.library / "pictures"
    ev.check(ev.cli(a, "list") == "beta  [dog]\nalpha  [cat]", "added pictures are listed, newest first")
    ev.check("Already stored as 'alpha'" in ev.cli(a, "add", one, "-n", "other"), "the same picture isn't stored twice")
    ev.check(len(list(stored.glob("*.png"))) == 2, "two files are in the library folder")
    ev.cli(a, "tag", "alpha", "bird"), ev.cli(a, "rename", "alpha", "gamma")
    ev.check(ev.cli(a, "list", "-t", "bird") == "gamma  [bird, cat]", "a tag and a new name stick, and list filters by tag")
    ev.cli(a, "untag", "gamma", "cat")
    ev.check(ev.cli(a, "tags") == "bird (1)\ndog (1)", "a removed tag is gone")
    ev.cli(a, "remove", "gamma")
    ev.check(ev.cli(a, "list") == "beta  [dog]" and len(list(stored.glob("*.png"))) == 1, "a removed picture is gone, and so is its file")
    ev.check(ev.cli(a, "doctor") == "Library is healthy.", "kura doctor finds nothing wrong")


def prove_search(ev):
    a = Instance("a").make().serve()
    two_pictures(ev, a)
    names = {i["hash"]: i["name"] for i in a.json("GET", "/images")}

    def find(query):
        return json.loads(ev.http(a, "GET", f"/search?q={query}")[2])
    hits = lambda query: [names[h["hash"]] for h in find(query)["hits"]]
    ev.check(hits("alph") == ["alpha"], "part of a name finds it")
    ev.check(hits("%23dog") == ["beta"], "#dog finds the tag")
    ev.check(hits("volcano") == [], "a word that is nowhere finds nothing")
    ev.cli(a, "caption", "alpha", "a volcano at night")
    found = find("volcano")
    ev.check([names[h["hash"]] for h in found["hits"]] == ["alpha"], "a word in the caption finds it")
    ev.check(any(s["matched"] and "volcano" in s["text"] for h in found["hits"] for s in h["snippet"]["segments"]), "and the answer marks the word")
    ev.check(found["unread"] == 1, "one picture still has no text read", found["unread"])


def prove_http_api(ev):
    a = Instance("a").make().serve()
    data = Path(png(a.dir / "one.png", 1)).read_bytes()
    ev.check(ev.http(a, "GET", "/health")[2] == b"ok", "/health answers ok")
    status, _, body = ev.http(a, "POST", "/images?name=alpha&tags=cat&file_name=one.png", data)
    image = json.loads(body)
    file = f"/images/{image.get('hash')}/file"
    ev.check(status == 201 and ev.http(a, "POST", "/images?name=alpha&file_name=one.png", data)[0] == 200, "an upload is created once")
    status, head, got = ev.http(a, "GET", file)
    ev.check(got == data and "immutable" in head.get("cache-control", ""), "the file comes back byte for byte, cacheable")
    ev.check(ev.http(a, "GET", file, headers={"Range": "bytes=0-7"})[::2] == (206, data[:8]), "and in parts")
    ev.check(ev.http(a, "GET", f"/images/{image['hash']}/thumbnail")[0] == 200, "it has a thumbnail")
    ev.http(a, "PATCH", f"/images/{image['hash']}", json.dumps({"name": "gamma"}))
    ev.http(a, "POST", f"/images/{image['hash']}/tags", json.dumps({"tag": "bird"}))
    ev.check(ev.cli(a, "list") == "gamma  [bird, cat]", "a rename and a tag over HTTP show in the command line")
    feed = events(a, 3)
    ev.check(feed == ["added", "renamed", "tagged"], "the change feed replays them in order", feed)
    status, _, body = ev.http(a, "POST", "/images", data, {"Origin": "https://evil.example"})
    ev.check(status == 403 and json.loads(body)["code"] == "cross_site", "a website can't add a picture")
    for name in ("evil.example", "evil.local", "kurabox", "evil.example.ts.net"):
        status, _, body = ev.http(a, "GET", "/images", headers={"Host": name})
        ev.check(status == 403 and json.loads(body)["code"] == "unknown_host", f"a website that points {name} here can't read")
    ev.check(ev.http(a, "DELETE", f"/images/{image['hash']}")[0] == 204 and a.images() == {}, "a delete empties the library")


def events(instance, count):
    """The kinds of the first `count` changes in the feed."""
    connection = http.client.HTTPConnection(instance.server()["url"].removeprefix("http://"), timeout=10)
    connection.request("GET", "/events", headers={"Last-Event-ID": "0"})
    reply, kinds = connection.getresponse(), []
    try:
        while len(kinds) < count:
            line = reply.readline().decode()
            if not line:
                break
            if line.startswith("event: "):
                kinds.append(line[7:].strip())
    except TimeoutError:
        pass
    connection.close()
    return kinds


def prove_sync(ev):
    a, b = Instance("a").make(), Instance("b").make()
    ev.cli(a, "add", png(a.dir / "one.png", 1), "-n", "alpha", "-t", "cat")
    ev.cli(b, "add", png(b.dir / "two.png", 2), "-n", "beta", "-t", "dog")
    a.serve(), b.serve()
    refused = ev.cli(a, "sync", "pull", b.server()["sync"])
    ev.check(refused.startswith("exit code") and a.images() == {"alpha": ["cat"]}, "a device that isn't paired gets nothing", refused)
    done = pair(a, b)
    ev.check(done.returncode == 0 and "Paired with" in done.stdout, "a pairs with b through its link", done.stdout)
    for i in (a, b):
        i.control("POST", "/sync/now")
    both = {"alpha": ["cat"], "beta": ["dog"]}
    ev.check(until(lambda: a.images() == b.images() == both, 20), "both hold both pictures", (a.images(), b.images()))
    files = [sorted(p.name for p in (i.library / "pictures").glob("*.png")) for i in (a, b)]
    ev.check(files[0] == files[1] and len(files[0]) == 2, "and both files", files)
    ev.cli(b, "tag", "alpha", "bird")
    ev.check(until(lambda: a.images().get("alpha") == ["bird", "cat"], 20), "an edit on b reaches a by itself", a.images())
    ev.check(stop(b.server()["pid"]), "b's server is stopped")
    ev.cli(a, "rename", "beta", "delta"), ev.cli(b, "tag", "beta", "moon")
    ev.cli(a, "remove", "alpha"), ev.cli(b, "tag", "alpha", "sun")
    b.serve()
    ev.check(b.control("GET", "/sync/devices")["paired"] != [], "b still knows a after a restart")
    ev.cli(b, "sync", "pull", a.server()["sync"])
    ev.check(b.images().get("delta") == ["dog", "moon"], "edits made on both sides while apart are both kept", b.images())
    ev.cli(a, "sync", "pull", b.server()["sync"])
    kept = lambda: [i.images().get("alpha") for i in (a, b)] == [["bird", "cat", "sun"]] * 2
    ev.check(until(kept, 20), "a picture edited after the other side deleted it comes back", (a.images(), b.images()))
    files = [sorted(p.name for p in (i.library / "pictures").glob("*.png")) for i in (a, b)]
    ev.check(files[0] == files[1] and len(files[0]) == 2, "with its file on both", files)
    spec_reminder(ev)


def spec_reminder(ev):
    """The merge rules also have a TLA+ model, which no test here runs."""
    rules = ["crates/kura-core/src/sync/session.rs", "crates/kura-core/src/sync/doc.rs"]
    if subprocess.run(["git", "diff", "--quiet", "origin/main", "--", *rules], cwd=ROOT, capture_output=True).returncode == 1:
        line = "      the merge rules changed: also run `just spec`, and update crates/kura-core/spec/CopySync.tla if sync now works differently"
        print(line), ev.note(line)


def rex(*args):
    done = subprocess.run(["rex", *map(str, args)], capture_output=True, text=True, encoding="utf-8")
    if done.returncode:
        stop_with(f"rex {args[0]} failed: {done.stderr.strip()}")
    return done.stdout


def tab(instance):
    file = instance.dir / "rex-block"
    if not file.exists():
        stop_with(f"'{instance.name}' has no terminal UI open: run 'tui {instance.name}'")
    return file.read_text()


def screen(instance):
    return rex("capture", "-b", tab(instance), "--trim")


def tui(instance):
    if not shutil.which("rex"):
        stop_with("the terminal UI is driven through Rex, which isn't installed")
    os.environ.update(KURA_CONFIG=str(instance.config), KURA_LOOPBACK_ONLY="1")
    block = rex("run", "--focus=false", "--shell=none", "--env", "KURA_CONFIG", "--env", "KURA_LOOPBACK_ONLY", "--label", "verify-kura",
                "--", *instance.command("tui", "--sync-bind", "127.0.0.1:0")).strip()
    (instance.dir / "rex-block").write_text(block)
    if not until(lambda: "Images" in screen(instance), 15):
        stop_with(f"the terminal UI didn't draw its list:\n{screen(instance)}")
    return block


def box_open(instance):
    return re.search(r"┌(Search|Rename|Add tag|Remove tag)", screen(instance))


def keys(instance, *names):
    for name in names:
        if name.lower() in ("enter", "return", "ctrl+m", "ctrl+j") and not box_open(instance):
            stop_with("on the list, Enter copies to the user's real clipboard")
        if name == "o" and not box_open(instance):
            stop_with("on the list, o opens the picture on the user's screen")
        rex("send-key", "-b", tab(instance), name)
        time.sleep(0.3)


def type_text(instance, text):
    if not until(lambda: box_open(instance), 3):
        stop_with("no text box is open, and on the list letters are commands: press / (search), r, t or u first")
    rex("send", "-b", tab(instance), text)
    time.sleep(0.3)


def prove_tui(ev):
    a = Instance("a").make()
    two_pictures(ev, a)
    tui(a)

    def see(name, test, what):
        ok = until(lambda: test(screen(a)), 5)
        (ev.dir / f"{name}.txt").write_text(screen(a), encoding="utf-8")
        ev.check(ok, what)
    see("1-list", lambda s: s.find("beta") < s.find("alpha") and "beta" in s, "the list shows both pictures, newest first")
    keys(a, "/"), type_text(a, "alph")
    see("2-search", lambda s: "1/2" in s and "beta" not in s, "a search leaves only what matches")
    keys(a, "esc")
    see("3-cleared", lambda s: "alpha" in s and "beta" in s, "Esc clears the search")
    keys(a, "t"), type_text(a, "moon"), keys(a, "enter")
    ev.check(until(lambda: "moon" in ev.cli(a, "list"), 5), "a tag typed there is stored in the library")
    see("4-tagged", lambda s: "moon" in s, "and shown on the screen")
    keys(a, "q")
    ev.check(until(lambda: subprocess.run(["rex", "capture", "-b", tab(a)], capture_output=True).returncode != 0, 5), "q closes it")


def wait_for_checks():
    """`just check` measures frame times too, and holds this lock while it runs."""
    lock = Path(os.environ.get("TMPDIR") or (tempfile.gettempdir() if WINDOWS else "/tmp")) / "just-check.lock"
    if lock.exists():
        print("waiting for `just check` to finish", flush=True)
    end = time.monotonic() + 300
    while lock.exists():
        if time.monotonic() > end:
            sys.exit(f"{lock} has been there for five minutes: see whether a check still runs")
        time.sleep(2)


def hand_over():
    """The runner starts only the main checkout's target/debug/kura.exe, after checking its ports, so put ours there."""
    git = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=ROOT, capture_output=True, text=True, check=True)
    trusted = Path(git.stdout.strip()).parent / "target/debug" / BUILT.name
    trusted.parent.mkdir(parents=True, exist_ok=True)
    trusted.unlink(missing_ok=True)  # cargo hard-links it, so writing over it would change cargo's own copy too
    shutil.copy2(BUILT, trusted)
    return trusted


def play_app(script=None, screens=False):
    if not WINDOWS:
        stop_with("the Windows app runs only on Windows")
    build()
    wait_for_checks()
    only = (["--only", script] if script else []) + (["--screens"] if screens else [])
    env = os.environ | {"KURA_BIN": str(hand_over())}
    return subprocess.run(["odin", "run", "build.odin", "-file", "--", "verify", "--", *only], cwd=ROOT / "windows", env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding="utf-8", errors="replace")


def prove_windows_app(ev):
    done = play_app()
    (ev.dir / "output.txt").write_text(done.stdout, encoding="utf-8")
    if done.returncode:
        print("\n".join(line for line in done.stdout.splitlines() if line.startswith("FAIL")) or done.stdout[-1500:])
    slow = re.findall(r"^\s*(\S+) missed only the frame time limit", done.stdout, re.M)
    if slow:
        line = f"      drew a frame too slowly and was played again: {', '.join(dict.fromkeys(slow))}. Tell the user"
        print(line), ev.note(line)
    result = re.search(r"^verify: .*$", done.stdout, re.M)
    ev.check(done.returncode == 0 and result, f"every script in windows/tests/ui plays through the real app and server: {result[0] if result else 'no result'}")


FEATURES = {"library": prove_library, "search": prove_search, "http-api": prove_http_api, "sync": prove_sync, "tui": prove_tui,
            "windows-app": prove_windows_app}


def prove(names):
    here = [f for f in FEATURES if (WINDOWS or f != "windows-app") and (shutil.which("rex") or f != "tui")]
    names = here if names == ["all"] else names
    if not names or any(n not in FEATURES for n in names):
        stop_with(f"features: {', '.join(FEATURES)}, all")
    failed = []
    for name in names:
        print(f"\n{name}")
        ev = Evidence(name)
        if name != "windows-app":
            begin()
        try:
            FEATURES[name](ev)
        except (SystemExit, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as e:
            ev.check(False, f"the drive stopped: {type(e).__name__} {e}")
        finally:
            for i in instances():
                if i.log.exists():
                    shutil.copy2(i.log, ev.dir / f"server-{i.name}.log")
            if name != "windows-app":
                down()
        print(f"evidence: {ev.dir.relative_to(ROOT).as_posix()}")
        if ev.failed:
            failed.append(name)
    skipped = [f for f in FEATURES if f not in names]
    print(f"\nFAILED: {', '.join(failed)}" if failed else f"\nproven: {', '.join(names)}")
    if skipped:
        print(f"not driven: {', '.join(skipped)}")
    return len(failed)


def doctor():
    bad = 0

    def line(ok, good, problem):
        nonlocal bad
        bad += not ok
        print("ok   " if ok else "FAIL ", good if ok else problem)
    line(shutil.which("cargo"), "cargo is on PATH", "cargo isn't on PATH")
    if WINDOWS:
        line(shutil.which("odin"), "odin is on PATH", "odin isn't on PATH: the Windows app can't be built")
        line((ROOT / "../veil/src").is_dir() or os.environ.get("KURA_VEIL"), "veil is here to build the app with", "no veil checkout beside kura (README, Windows app)")
    print("ok    rex drives the terminal UI" if shutil.which("rex") else "ok    no rex here, so the terminal UI can't be driven")
    if not SCRATCH.exists():
        print(f"ok    the run '{RUN}' isn't up, so 'prove' and 'up' can start it")
        return bad
    files = (f for s in SOURCES for f in ([ROOT / s] if (ROOT / s).is_file() else (ROOT / s).rglob("*.*")))
    newest = max(files, key=lambda f: f.stat().st_mtime)
    line(KURA.stat().st_mtime >= newest.stat().st_mtime, "it runs the current code", f"it is older than {newest.relative_to(ROOT)}: run 'down', then 'up'")
    for i in instances():
        if not i.about.exists():
            print(f"ok    {i.name}: no server started")
            continue
        s = i.server()
        line(is_ours(s["pid"]), f"{i.name}: pid {s['pid']} is this run's own kura", f"{i.name}: pid {s['pid']} has ended or isn't ours")
        if not is_ours(s["pid"]) or "url" not in s:
            continue
        ports = [int(s[k].rsplit(":", 1)[1]) for k in ("url", "sync")]
        line("127.0.0.1" in s["url"] and s["sync"].startswith("127.0.0.1:") and not set(ports) & set(USERS_PORTS),
             f"{i.name}: only on this PC, at ports {ports}, not the user's", f"{i.name}: wrong address {s['url']} or {s['sync']}")
        try:
            line(i.http("GET", "/health")[2] == b"ok", f"{i.name}: answers at {s['url']}", f"{i.name}: /health doesn't say ok")
            line(i.control("GET", "/sync/device")["tailscale"]["enabled"] is False, f"{i.name}: Tailscale is off", f"{i.name}: Tailscale is on")
        except (OSError, KeyError, ValueError) as e:
            line(False, "", f"{i.name}: {e}")
        found = i.cli("doctor").stdout.strip()
        line(found == "Library is healthy.", f"{i.name}: library and files agree", f"{i.name}: {found}")
    return bad


def compare(before, after, out):
    from PIL import Image, ImageChops
    old, new = ({p.relative_to(d) for p in d.rglob("*.png")} for d in (before, after))
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)
    changed = 0
    for name in sorted(old | new):
        two = [Image.open(d / name).convert("RGB") for d, names in ((before, old), (after, new)) if name in names]
        if len(two) == 2 and two[0].size == two[1].size and max(hi for _, hi in ImageChops.difference(*two).getextrema()) <= 2:
            continue
        sheet = Image.new("RGB", (sum(i.width for i in two) + 16 * (len(two) - 1), max(i.height for i in two)), "magenta")
        x = 0
        for i in two:
            sheet.paste(i, (x, 0))
            x += i.width + 16
        target = out / "-".join(name.parts)
        sheet.save(target)
        changed += 1
        print("changed" if len(two) == 2 else "added" if name in new else "removed", target.relative_to(ROOT).as_posix())
    print(f"{changed} of {len(old | new)} pictures changed")


def pictures(which):
    if which == "after" and not any((SHOTS / "before").rglob("*.png")):
        stop_with("no pictures from before: take them on the unchanged code first (pictures before)")
    screens = ROOT / "windows/build/screens"
    shutil.rmtree(screens, ignore_errors=True)
    done = play_app(screens=True)
    if done.returncode:
        print(done.stdout)
        return 1
    shutil.rmtree(SHOTS / which, ignore_errors=True)
    shutil.copytree(screens, SHOTS / which)
    print(f"{len(list((SHOTS / which).rglob('*.png')))} pictures in {(SHOTS / which).relative_to(ROOT).as_posix()}")
    if which == "after":
        compare(SHOTS / "before", SHOTS / "after", SHOTS / "changed")
    return 0


def main(args):
    match args:
        case ["doctor"]: return doctor()
        case ["prove", *names]: return prove(names)
        case ["app", *script] if len(script) < 2:
            done = play_app(*script)
            print(done.stdout, end="")
            return done.returncode
        case ["pictures", ("before" | "after") as which]: return pictures(which)
        case ["up", *names]:
            chosen = [Instance(n) for n in names or ["a"]]
            if not SCRATCH.exists():
                begin()
            for i in chosen:
                if i.dir.exists():
                    stop_with(f"the instance '{i.name}' is already up")
                s = i.make().serve().server()
                print(f"{i.name}: {s['url']}  sync {s['sync']}  library {i.library}")
            return 0
        case ["cli", name, *rest] if rest:
            done = Instance(name).cli(*rest)
            print(done.stdout, end="")
            return done.returncode
        case ["http", name, method, path, *rest]:
            body, headers = None, {}
            for flag, value in zip(rest[::2], rest[1::2]):
                if flag == "-d": body = value
                elif flag == "-f": body = Path(value).read_bytes()
                elif flag == "-H": headers.update([re.split(r":\s*", value, maxsplit=1)])
                else: stop_with(f"unknown option {flag}")
            status, head, data = Instance(name).http(method, refuse_http(method, path), body, headers)
            text = head.get("content-type", "").startswith(("application/json", "text/"))
            print(status, data.decode() if text else f"{len(data)} bytes of {head.get('content-type')}")
            return 0
        case ["pair", one, other]:
            done = pair(Instance(one), Instance(other))
            print(done.stdout, end="")
            return done.returncode
        case ["png", file, seed]: print(png(file, seed)); return 0
        case ["tui", name]: print(tui(Instance(name))); return 0
        case ["keys", name, *names] if names: return keys(Instance(name), *names)
        case ["type", name, text]: return type_text(Instance(name), text)
        case ["screen", name]: print(screen(Instance(name))); return 0
        case ["down"]: return down()
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    sys.exit(min(main(sys.argv[1:]) or 0, 125))
