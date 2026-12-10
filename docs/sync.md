# Sync: one library across every device

Every device keeps its own full copy of the library and edits it offline. Today
that's the Mac and arsene, and later the iPhone. When two devices can reach
each other over Tailscale or the same Wi-Fi, they swap what changed and end up
identical. There's no central server.

The clocks, operation logs and merge rules are built as `scuttle-sync`, a crate
in the scuttle-db repo, so they can be learned and tested on their own. Kura
uses them on top of SQLite. scuttle-db gets native replicated types later, once
it has a WAL. See [phase 6](#phase-6-native-replicated-types-in-scuttle-db).

Phases 1 to 4 are built: the core in scuttle-db's `scuttle-sync` (which Kura
fetches at a pinned commit), ops in `kura-core/src/sync/`, and pairing,
discovery and Tailscale in `kura-server`. Pokes, and phases 5 and 6, are
design only.

---

## The problem

Today the Mac has 17 images and arsene has 14. Some are on both, some on one.
Some have different names or tags on each side. To merge two copies that were
edited apart, every device has to answer three questions the same way, without
asking anyone:

1. **Is this the same thing?** Two rows describe the same image only if they
   mean the same thing on every device. Kura already gets this for free: an
   image is its SHA-256 hash, so the same bytes are the same image everywhere.
   Autoincrement IDs would not work, because row 7 on the Mac is not row 7 on
   arsene.
2. **What changed since we last talked?** That needs a record of edits that
   each peer can read from where it left off.
3. **When two edits disagree, which one wins?** That needs a way to order edits
   from different machines, plus a merge rule for each kind of data.

If every device answers these the same way, they all end up with the same
library, whatever order the edits arrive in and however often they repeat.
That property is called **convergence**, and every test of this design checks
it.

---

## Vocabulary

| Term | Meaning here |
|---|---|
| **Replica** | One device's copy of the library. Its `ReplicaId` is 32 random bytes, made the first time this version of Kura opens the library. |
| **HLC**, hybrid logical clock | A timestamp `(wall_ms, counter, replica)` that never goes backwards and is always ahead of any stamp this replica has seen. It orders edits across machines whose clocks disagree. |
| **Stamp** | The HLC of the edit that last wrote a field. A field takes an incoming value only when the incoming stamp is higher. |
| **Op** | One edit, as data: `{origin, seq, stamp, prev, body}`. `seq` counts up from 1 for each origin. `prev` is the hash of the origin's op before it, so each origin's ops form a hash chain. |
| **Op log** | Every op this replica knows about, its own and those it has received, kept per origin. |
| **Version vector** | For each origin, the highest `seq` this replica holds, such as `{mac: 41, arsene: 17}`, with that op's stamp and content hash. It says exactly which ops a peer is missing. Through the hash chain, one head stands for the origin's whole history up to it. |
| **Tombstone** | What a delete leaves behind, so an older copy of the image elsewhere can't bring it back. |
| **Floor** | Per origin, the lowest `seq` this replica still holds as an op. Below it, the replica holds only the resulting state, because those ops were trimmed or came in a snapshot. It can't pass them on as ops. |

### Why a log and not a queue

A queue hands each item to one reader, which then removes it. With three
devices, the first reader would take an edit away from the other two. A
**log** is never consumed. Each reader keeps its own position in it, and the
version vector is that set of positions, one per origin. "Send me what I'm
missing" then means "here's my vector, send every op past it."

An op from the Mac reaches the iPhone even if it goes through arsene, because
arsene keeps the Mac's ops under the Mac's origin and passes them on.

### Logs that disagree

Logs are per origin, so devices never have to agree on one global order. What
can differ is how much of each origin's log a device holds. Four rules keep
that safe:

1. **No gaps.** For each origin, a replica holds one unbroken run of ops,
   `floor..=n`. It never stores `M5` without `M4`. The sender sends each
   origin's ops in `seq` order, and the receiver refuses a batch that would
   leave a gap. A pull that drops halfway keeps what it applied and picks up
   from there. Because of this, `{origin: n}` is a complete summary of what a
   replica holds, which is what makes version vectors work.
2. **Ops are passed on.** A replica serves every origin's ops it holds, not
   only its own. The Mac's edits reach the iPhone through arsene even if the
   Mac and the iPhone never talk directly.
3. **Order between origins doesn't matter.** Every merge rule is
   last-writer-wins on a stamp, so applying `M3, A2` gives the same state as
   `A2, M3`, and applying an op twice changes nothing. Three devices that each
   received the same ops in a different order end up the same.
4. **Same ID means same op.** `(origin, seq)` names exactly one op. If an op
   arrives under an ID we already hold but with a different stamp or body,
   that's a hard error that stops sync with that peer. Kura never skips it
   silently. It means two devices issued different edits under one ID, and
   they would otherwise stay different forever.

#### A device restored from a backup

Restoring last month's `kura.db` puts this replica's counter back from `A90`
to `A60`. Its next edit would be `A61`, but peers already hold a different
`A61`, so rule 4 would break. Three checks catch it, and the first one is local:

1. **High-water mark, on open.** Kura keeps the replica ID and the highest
   seq it has issued in a small file **outside** the library, in a
   `sync-marks` folder in the user's state folder. That holds for a library
   given with `--library` or the config's `library` too. It raises the mark
   after each commit. A backup or restore of the library doesn't carry it back. On
   open, if the database's own head is below the mark, the database was
   restored. Kura then takes a **new `ReplicaId`** before writing anything,
   with `OpLog::rebirth`. Every op it still holds is genuine and stays under
   the old ID. `A61..=90` come back from peers by an ordinary pull, as another
   origin's ops.
2. **Peers, on every hello.** Each side sends its version vector with the
   head of each origin. Suppose a peer holds more of **my own** origin
   than I do, or a different op at a seq we both hold. Ops compare by seq,
   stamp and content hash, and the hash chains back through every op before
   it, so two copies that wrote different edits with identical stamps still
   differ. Then I was restored or cloned without the mark noticing, for
   example because the mark file was restored too. I stop writing, since
   `append` refuses, and fetch the peer's copy of my old log.
   `OpLog::cut_fork` keeps the ops the peer confirms and removes the ones
   written after the restore, then `OpLog::rebirth` takes a new ID. The values
   those ops wrote that still show after the pull are sent again as new edits
   under the new ID, so nothing typed since the restore is lost. A repair,
   below, does the same cut and re-send.

A cloned disk gives two machines one ID. When they sync with each other, the
one that holds less of their shared origin learns it was copied and takes a new
ID. Two copies that hold the same vector really are the same library, and Kura
says so.

3. **The serving side, on every pull.** Before a replica answers a pull, it
   checks that the puller's head for each origin is the op it holds at that
   seq, by hash (`OpLog::check_pull`). This catches a forked run that a restored
   replica passed to a third device: without the check, the third device would
   receive the real ops past its forked ones and splice the two histories
   together under one vector. With it, the pull is refused and names the
   origin.

#### Repairing a fork

A third device can take forked ops before anyone notices. Say C pulled `X61..70`
from a restored X while B holds the real `X61..90`. B and C then refuse each
other: a pull fails with `Forked`, and the error names `kura sync repair`.
Check 1 makes this rare, because it catches a restore before anything is sent.

`kura sync repair <url>` runs on the library that should give way. It takes the
peer's history of every device the two disagree about, and keeps the edits only
its own copy had:

1. **Find the forks.** An origin is suspect when the peer holds a head of it
   that this library doesn't hold exactly. Through the hash chain, holding the
   peer's head means the peer's history is a prefix of this one.
2. **Cut.** For each suspect, fetch the peer's ops of it from this library's
   floor, with the same request restore recovery makes. `OpLog::cut_fork` drops
   this library's ops from the first one that disagrees. If the peer trimmed
   them, the whole run goes and the peer's history arrives in a snapshot.
3. **Queue.** A cut op's effect stays in the docs. Each cut op's image and stamp
   go into `sync_reassert`. Without the peer's ops to compare, only cut ops past
   the peer's head, by seq or stamp, are queued.
4. **Pull,** as usual. The chain now agrees, so the peer's real ops arrive.
5. **Re-send.** For every queued image, `ImageDoc::reassert` makes an edit for
   each field whose current value still carries a queued stamp, and Kura
   records it as a local edit. This never changes a value here. A fork's
   rename that a later real rename replaced has no field left with its stamp,
   so it isn't sent. The values that are sent travel as ops of this library.

Every pull ends with step 5, so a repair cut short finishes on the next pull.
A queued value leaves the queue only when it is re-sent or when an op that
carries its stamp is held. A peer's snapshot showing the value doesn't count:
that peer may hold it only because its own repair was cut short too, and both
would then drop it. The TLA+ model of this design found that case, and
`a_value_waiting_to_be_sent_is_kept_when_a_peers_snapshot_shows_it` replays it.
A snapshot that replaces a run queues that origin's values newer than the
snapshot's head of it, the same rule as a cut.
A re-sent value carries a new stamp, so on other devices it beats an edit to
the same field made after the fork but not yet seen here. Restore recovery
makes the same trade.

The forked origin keeps writing if it's the real device. The restored device
itself still recovers through check 2 the next time it syncs.

A restored or cloned copy keeps its ID, and its edits up to the restore are
genuine. The hash chain tells its fork apart from the original. A rebirth takes
a new random ID.

The old ID is never reused. It stays in version vectors as an origin that no
longer writes. Peers' rows for it in `sync_peers` stop holding back trimming
after 30 days, like any device that stops syncing.

---

## Merge rules per data type

These are the types `scuttle-sync` provides. Each one has a `merge_from` that
doesn't depend on order or repeats. Merging `a` then `b` gives the same result
as `b` then `a`, and merging `a` twice is the same as once.

| Data | Type | Rule |
|---|---|---|
| Image exists | `Lww<bool>` | `Add` and `Delete` both stamp it, and the highest stamp wins. Adding the same bytes again after a delete brings the image back, because the new add has a higher stamp. |
| Name | `Lww<ImageName>` | Highest stamp wins. |
| Extension, `created_at` | fixed | Set when the image is added. Every copy has the same bytes, so the same extension. `created_at` keeps the earliest seen. |
| Tags | `LwwSet<Tag>` | One stamped `present: bool` per tag. When one device adds a tag while another removes it, the later stamp wins. The removed entry stays as a tombstone. |
| Caption, `ocr` and `manual` | `Lww<Option<Caption>>` per source | Highest stamp wins. Clearing writes `None`. OCR results sync, so only one device has to read each image. |
| Image file | content-addressed | Fetched by hash. Never conflicts. |
| Thumbnails, config | not synced | Thumbnails come from the image, and config belongs to one device. |

### Edits to an image that was deleted

An edit made after a delete, but before the delete arrived, stays in the doc
but has no effect while the image is deleted. Adding the same bytes again
brings the image back as a fresh add: the person adding it chooses the name and
tags, and the old tags and manual caption are cleared. The OCR caption stays,
since the bytes are the same.

### Two images given the same name

Names have to be unique, so the hard case is two *different* images ending up
with the same name. Say the Mac renames `a` to `cat` while arsene adds `b` as
`cat`. Every replica has to settle this the same way without talking to the
others:

- The image whose name has the **higher (stamp, hash)** keeps `cat`.
- Each other one shows as `cat-<hash prefix>`. The prefix is 6 characters,
  or 12 or 64 when another loser of the same clash shares the shorter one.
  A suffixed name that some image asks for outright is skipped, so a person
  can name an image `cat-6def93` and keep it.
- Only the rows change. Each image's doc keeps the name it asked for, so no
  op is written. When the winner is renamed or deleted, the others get their
  names back on every device.

The shown names depend only on the docs of the images that are visible, not on
the order edits arrived or on which rows exist. `sync::project` recomputes a
clash as a whole and moves names aside before setting them, so a watcher sees
one rename per image. `kura-core/tests/projection.rs` checks the shown names
against different pull orders, and the random histories in
`kura-core/tests/sync.rs` check that they converge.

---

#### A peer that lies

Sync runs only between the user's own devices, so Kura doesn't defend against
a peer that lies on purpose. Phase 3's check of who is calling keeps other
machines out. The checks that remain catch bugs and broken copies: an op that
doesn't chain to the op held before it is refused as `LogError::Forked`, pages
and bodies have size limits, and a history fetched for a repair must be one
unbroken chain before anything is cut.

Two images with the same bytes are the same image, since an image's ID is the
hash of its file. Two different images that ask for one name aren't duplicates,
and the name-clash rule below settles them by stamp, then hash.

## Data model in Kura

Migration `0005_sync.sql` adds new tables only. Existing readers keep working.

| Table | Holds |
|---|---|
| `sync_replica` | One row: this library's `ReplicaId`, its clock's last stamp, and a `restored` flag that stops writes until it takes a new ID |
| `sync_ops` | The op log for every origin: `(origin, seq, stamp, prev, body)`. `body` is the edit as JSON, kept byte for byte, since the hash chain covers those exact bytes |
| `sync_runs` | Per origin, the newest op below the floor, as its head: seq, stamp and content hash. With no row, the log holds every op from seq 1 |
| `sync_docs` | One `ImageDoc` per image ever seen, as JSON. A deleted image's doc is its tombstone |
| `sync_peers` | Each device synced with, and its version vector last time |
| `sync_reassert` | Image and stamp of each op cut from a fork, until the pull after the cut re-sends the values it wrote that still show |

**Kura rebuilds the rows from the doc.** An `ImageDoc` uses scuttle-sync's
types: `Option<Lww<bool>>` for present, `Option<Lww<ImageName>>` for the name,
`LwwSet<Tag>`, and `Option<Lww<Option<Caption>>>` per caption source. It also
has the add's fixed fields, the extension and the earliest `created_at`. Every
write, local or from a peer, takes the same two steps in `sync::record`:

1. Merge the edit's delta into the image's doc and save the doc.
2. Rebuild the image's `images`, `tags` and `captions` rows from the doc, in
   `sync::project`. It records a `changes` row for each difference, so the Mac
   app and the TUI refresh live as before.

So there is one set of merge rules, scuttle-sync's, and one piece of code that
writes the rows. A new image gets rows only when its doc says it exists **and**
its file is on disk. A doc whose file hasn't arrived waits, and the next sync
fetches the file. An image that already has rows keeps them if its file goes
missing, and `kura doctor` reports it as before.

A local edit is the next op of this library's own log, written in the same
transaction as its doc and rows. The checks a person expects, such as a taken
name or an edit that changes nothing, run before it, because a merge never
fails.

Kura stores the op log, and scuttle-sync decides what goes in it. A sync step
loads it into an `OpLog` with `OpLog::from_parts`, lets it decide, and writes
back the difference from `into_parts`. The CLI, the TUI and the server all work
from the same rows when they have the library open.

### Trimming the log

After each pull, Kura drops an op once every peer in `sync_peers` seen in the
last 30 days holds it. It keeps each origin's newest 1000 regardless, set by `Limits::keep_ops`. A
restored device compares its log against those to find which of its edits are
shared. Trimming raises that origin's **floor**.

A peer that asks for ops below the floor gets a **snapshot** instead. That
happens when it was away too long or was never seen. The snapshot is the full
state with every stamp, plus the sender's version vector. The receiver merges
the state with the same rules, so its own unsynced edits survive, and raises
its vector to the maximum of the two. It now has that state but not those ops.
So for each origin where the snapshot moved it forward, it sets its floor to
`sender's n + 1` and drops any held ops below it. A third device asking it for
ops below that floor gets a snapshot too.

### Libraries that already exist

On first open after the migration, Kura makes the library's `ReplicaId`. It
writes an `Add` op for every image and a `Caption` op for every caption,
stamped from each image's `created_at`, so a later edit on another device wins
over them. The two devices already have different libraries, so the first sync
is a real merge. Images on one side are copied, tags are combined, and a name
that differs takes whichever stamp is newer. **Before the first pull ever, Kura
copies the database** to `kura.db.before-first-sync` next to it, and hard-links
the picture files into `kura.db.before-first-sync.pictures`, so a sync that
removes a picture leaves its file there.

---

## Protocol

HTTP and JSON on a **separate sync listener**, port `7879`, which speaks TLS
1.3 and answers paired devices only (see [Trust](#trust)). The library's own API,
on `127.0.0.1:7878` unless told otherwise, has no sync routes and no login.

| Method | Path | Does |
|---|---|---|
| GET | `/sync/hello` | Returns `{protocol, replica, vector}`. A restored replica learns it was restored from the vector, which carries each head's stamp |
| POST | `/sync/pull` | Takes `{have, limit?}` and returns `{"ops": {ops, complete}}`, in `seq` order per origin, at most 2000 a page. Returns `{"snapshot": {vector, docs}}` instead when a floor is above what `have` holds |
| GET | `/sync/files/{hash}` | Returns an image's bytes, by hash only, since names differ between devices |
| POST | `/sync/poke` | Later, not built. Would tell the peer "I have something new", so it pulls soon. Carries no data |

**Pull only.** A device writes its own database only from data it asked for.
Kura fetches the files for added images, once per image, and checks them
against their hash before it applies the ops. It moves them into place inside
the write transaction, and removes them again if the page fails.

**Limits on what a peer sends.** A pull refuses:

- a page with more ops than it asked for, or an op body over 64 KiB;
- a reply over 64 MiB, or a redirect;
- a page that says more is coming but moves nothing forward;
- a snapshot whose docs carry a stamp newer than its vector's head for that
  replica.

A stamp more than a day ahead of this device's clock is still merged, but the
clock doesn't follow it, so one peer with a broken clock can't push every later
edit into the far future. Serving a pull reads in a deferred transaction, so it
never holds the write lock.

**Encoding.** An op's body is the edit as JSON with a `kind` tag, one of `add`,
`delete`, `rename`, `tag` and `caption`. Kura parses names, tags and hashes
again on the way in. It stores and passes on a kind it doesn't know, or values
that don't check out, but doesn't apply them, and counts them in
`PullReport::skipped`.

---

## Finding devices

| Source | How | Gives |
|---|---|---|
| **mDNS** (built) | A device serving sync announces `_kura._tcp.local.` with the `mdns-sd` crate: its name as the instance, the sync port, and a TXT record with `fp`, the full 64-digit TLS fingerprint, and `v`, the record's version (`1`). Loopback is skipped. `kura sync devices` lists what answers, and `kura sync pair <name>` pairs with a nearby device by its name | Devices on the same Wi-Fi without Tailscale, like LocalSend, so nobody types an address |
| **Tailscale** (built) | Each round runs `tailscale status --json` once and dials every online peer signed in as the same user, on the port this device's own sync listener uses (7879 by default). The connection leaves from this device's own Tailscale address. Peers with no Kura (an iPhone) back off like any failing device. See [Tailscale trust](#tailscale-trust) | Your own devices anywhere, with no code, already encrypted by WireGuard |

`kura sync pull` and `repair` try the address kept for a paired device first. If
that doesn't answer, or none is kept, they look the device up by its `fp` for
3 s and retry at the address it answers from, which is then kept. Every
connection is pinned to that fingerprint, and mDNS is unauthenticated, so a
device that lies about itself only makes the connection fail. The TXT record
holds the certificate fingerprint and nothing else private, and pairing still
needs the code shown on the real device.

A device that shows up both ways is reached over Tailscale first, and its code
pairing is then skipped for that round.

## Trust

Sync is between **devices you trust**: ones paired with a code, which each side
keeps, and your own devices on Tailscale, which nobody keeps. Pairing with a
code is done once per pair of devices, by hand.

**Identity.** The first time a device syncs it makes a key and a self-signed
certificate, and keeps them in its device folder (`device.pem`, readable by this
user only). A device is known by its **fingerprint**, the sha256 of its
certificate, which `kura sync devices` shows in short form. The folder stays with
the machine: a library copied or restored somewhere else gets that machine's own
key, so it pairs again.

The device folder and the restore marks live in the user's state folder
(`~/.local/state/kura` on Linux, `~/Library/Preferences/com.kura` on macOS).
`--state <folder>`, or `KURA_STATE` for the Mac app, puts both in another
folder instead. With it, one machine can run a second device, as tests do.
`--library` never moves them, so a copied library can't bring a device's
identity along.

**Who is paired.** `paired.json` in the device folder lists each paired device's
fingerprint, name, the time it was paired and the address it was last reached at.
It is read on every connection, so `kura sync unpair` takes effect on a running
server at once. Key creation and every edit to the file run under an exclusive
lock on `lock` in the same folder.

**Transport.** The sync port, `7879`, speaks TLS 1.3 and both sides send their
certificate. Neither side uses a certificate authority: a certificate is trusted
when its fingerprint is in `paired.json`, or when Tailscale vouches for the
device showing it. A client checks the server's certificate during the
handshake, so it never sends a request to a device it didn't pair with, except
over Tailscale (see below). The server takes any client certificate, checks
that the client holds the key behind it, and then the `/sync/*` routes refuse
any caller that isn't trusted. A connection that goes quiet after the handshake is dropped
after 10 seconds, and the server holds at most 64 connections at once.

**Pairing.** One device shows a 6-digit code and the other types it.

1. On device S, `kura sync pair` asks the running `kura serve --sync` to open a
   window and prints the code. The window lasts two minutes, takes one code and
   allows three wrong proofs.
2. On device C, `kura sync pair <address of S>` asks for the code and connects
   to S's sync port. Neither side trusts the other's certificate yet.
3. C and S run SPAKE2 over `POST /pair/hello`, using the code as the password.
   They end up with the same key only if the codes match, and someone watching
   the exchange can't test codes against what they saw.
4. Each side sends a proof over `POST /pair/confirm`: an HMAC under that key of
   both fingerprints and both names, as that side saw them on its own TLS
   connection. The two proofs carry different labels, so one can't be sent back
   as the other. A device passing messages between C and S, with its own
   certificate on each side, fails the check.
5. S saves C when C's proof checks, C saves S when S's proof checks. Nothing is
   saved on either side otherwise.

Up to eight devices can be partway through pairing at once, and each one's
exchange is its own: another device's messages never cancel it. Only a wrong
proof costs a try.

**The control socket.** The window is opened through a Unix socket,
`sync.sock` in the device folder, not through a port. Only this user can
connect to it, and no web page can reach it, so nothing but the person at this
machine can start a pairing. `kura sync pair` says to start `kura serve --sync`
when the socket is missing. The same socket is how it reaches a server the Mac
app or the TUI started.

The socket also serves everything the Mac app's Devices pane does:
`GET /sync/device` (this device, the port its server listens on, and how it
stands with Tailscale), `GET /sync/devices` (every device with its trust, last
sync and last error), `DELETE /sync/devices/{fingerprint}` (remove: see below),
`GET /sync/nearby`, `POST /sync/pairing` (open a window and get the code),
`POST /sync/pair` (`{address, code?}`: with a code as above; without one, for a
device of yours on Tailscale, it is Sync Again, and any other device answers
409, `code_needed`), `PUT /sync/settings` (`{tailscale: bool}`), and
`POST /sync/now`, which runs a round, waits for it to finish and returns the
devices (or answers 504, `sync_round_running`, if the round is still going after
30 s). Errors use the same `{code, message}` body as the rest of the API. When it's ready, the server prints one line for the app to
read, `kura-server ready {"url": ..., "sync": {"control": <socket>}}`, or
`{"off": <why>}` in place of `control`.

**Untrusted devices** get nothing from the sync port but `/pair/hello` and
`/pair/confirm`, and those answer only while a window is open. Everything under
`/sync/*` answers 403, naming both devices.

### Tailscale trust

Your own devices find and trust each other with no code, the way Rex does.
Tailscale is asked on every connection whether the caller is you, and Kura
never stores the answer. It stores only code pairings (`paired.json`) and the
devices you removed (`blocked.json`, a missing file is empty). The code that
runs `tailscale` is `kura-server/src/tailnet.rs`, and nothing else runs it.

A caller is trusted when its fingerprint is in `paired.json`, on any route, or
when all of these hold:

1. `sync.tailscale` is on (the config key, on by default; `kura config set
   sync.tailscale false` or the Mac app's switch turns it off);
2. Tailscale is running;
3. the connection came in on one of this device's Tailscale addresses;
4. the caller's address is in 100.64.0.0/10 or fd7a:115c:a1e0::/48;
5. `tailscale whois` names a node signed in as the same user as this device
   (the numeric user ID, not the login text);
6. that node isn't tagged;
7. that node isn't this device itself (another account on this machine);
8. nothing in `blocked.json` matches the caller's certificate or that node.

`whois` runs once per connection, right after the TLS handshake and only for a
caller in the tailnet range, so a connection from the Wi-Fi never runs a
command. Conditions 1 and 8 are read again on every request, so the toggle and
Remove act at once. Conditions 2 to 7 are read per connection, so a device that
changes login, or leaves the tailnet, is refused at its next connection, with
nothing to clean up. A connection already open keeps the answer it was given,
and each pull opens its own.

The `tailscale` command is looked for at `/usr/bin`, `/usr/local/bin`,
`/opt/homebrew/bin` and the Mac app's `Tailscale.app/Contents/MacOS/Tailscale`,
then on the search path. It runs with `TAILSCALE_BE_CLI=1` (without it the Mac
app opens its window) and a 2 s limit. A command that is missing, fails or hangs
means "not over Tailscale" and never grants trust. When Tailscale isn't running,
it isn't asked again for 30 s.

**Dialing.** A round runs `status` once. Every online peer passing conditions 5
to 8 is dialed at its Tailscale address, from this device's own Tailscale
address, so if Tailscale stops, the connection fails rather than reaching
whoever answers that address on a local network. WireGuard fixes which node
answers an address, so the client takes any certificate that isn't on the block
list, and the other device checks the caller on its side. The certificate and
node seen on first contact are kept in memory, so a later Remove can block both.
`SyncEvent::Joined` fires on the first successful pull from a device that isn't
paired with a code, so none joins silently: the TUI footer says "Now syncing
with arsene (Tailscale)", and `kura serve` prints a line. When Tailscale is
installed but not running, the footer says "Tailscale isn't running: syncing
code pairs only". A device that is paired with a code and also reached over
Tailscale is pulled from once.

**Remove.** Removing a device (`DELETE /sync/devices/{fingerprint}`, the Mac
app's Remove…, or `kura sync unpair`) puts it in `blocked.json` with its
certificate and its Tailscale node, when seen, and then drops it from
`paired.json`. It is listed as removed and doesn't sync, even over Tailscale,
and a reinstalled copy (a new certificate) is kept out by its node. Pairing it
with a code, or Sync Again (`POST /sync/pair` with no code, or `kura sync pair
<name>`, for a device of yours on Tailscale), takes it off the list. A device
that only Tailscale vouches for doesn't sync while Tailscale is off or the
toggle is off. Code pairs always do.

**What is left open.** Any node signed in as you is you, including a stolen
unlocked laptop: Joined and Remove are the remedy. A code pair stays trusted over
Wi-Fi after a login change, by design. A device that backed off while it was
refused (a removed one, or one with the toggle off) retries after at most 15
minutes, or at once on Sync Now.

**Commands.**

| Command | Does |
|---|---|
| `kura sync pair` | Opens a pairing window on this device and shows the code |
| `kura sync pair <address>` | Pairs with the device at `address`, asking for its code |
| `kura sync pair <name>` | Pairs with a nearby device by the name it announces. A device of yours on Tailscale (`kura sync pair arsene`) needs no code, and a removed one is brought back |
| `kura sync devices` | Shows this device, whether it is signed in to Tailscale, every device with how it is trusted (Tailscale, code) and when it last synced, and Kura devices nearby. Devices reached over Tailscale are known only to a running server, so it asks the control socket, and without one shows only the code pairs and the removed |
| `kura sync unpair <device>` | Removes a device and keeps it out, named by its name or the start of its fingerprint (4 hex digits or more) |
| `kura sync pull <device or address>` | Pulls from a paired device. A name or fingerprint prefix connects to the address kept for that device, and only that device may answer. An address connects to any paired device |
| `kura sync repair <device>` | Gives up this library's copy of a device's history for the other device's, then pulls. For a library restored from a backup or copied |
| `kura sync status` | Shows this library's sync ID and what it holds from each device |

## Who runs sync

- **Mac.** The app's `kura serve` child gets `--sync`, so the Mac syncs while
  the app is open. Settings' **Server** pane has a Tailscale card: who this Mac
  is signed in as, the **Sync over Tailscale** switch, and the Remote Address
  with **Pair…**, which shows the code for a device that isn't on your
  Tailscale. The **Devices** pane lists this Mac and every device with when it
  last synced or why it can't and how it is trusted, with Remove… (a removed
  device stays listed as "Not syncing", with Sync Again), Sync Now and Add
  Device…. The app notices a device that starts syncing through Tailscale when
  the list refreshes, every 10 s while the pane is open. The Mac app runs the
  standalone Tailscale build's command, `TAILSCALE_BE_CLI=1`, and works from a
  bare environment.
- **Linux.** `kura tui` syncs while it's open and shows how sync is going in
  its footer. `kura pick` never syncs. `kura serve --sync` does the same
  without the TUI. Nothing runs sync in the background on Linux, by choice: no
  service and no daemon. If another Kura already holds the sync port, the TUI
  says sync is off and works as usual. `kura tui --sync-bind ADDR` listens
  elsewhere, as `kura serve --sync-bind` does.
- **The loop.** With `--sync`, the server pulls from your devices on Tailscale
  and then from every paired device it didn't reach that way, when it starts and
  then every minute, one device at a time. It reads `paired.json` and
  `blocked.json` each round, so pairing and removing take effect without a restart. A device
  that fails is tried again after 1, 2, 4 and 8 minutes, then every 15, and a
  success resets that. The server prints a line when a pull applied something,
  when a device starts failing, and when it works again. It never runs `kura sync repair`: when
  a device needs it, the line says so, and the server keeps backing off.
- **By hand.** `kura sync pull <device>` pulls once, and `kura sync status`
  shows this library's ID and what it holds from each device. `kura serve`
  without `--sync` listens on `127.0.0.1` and has no sync routes. Linux has no
  GUI for Kura and gets none for sync. It has the CLI and the server.

---

## Phases

Each phase ends in something you can test.

### Phase 1: `scuttle-sync` core, with no IO

**Done.** `Clock` for the HLC, `ReplicaId`, `Stamp`, `VersionVector`,
`Lww<T>`, `LwwSet<T>`, the `Op` envelope, `merge_from` for each, and an
in-memory `OpLog` that enforces the log rules. Those rules are no gaps, floors
and snapshots, the same-ID check and restore detection.

**Done when:** property tests run many replicas through random edit
histories, deliver the ops in random orders with duplicates, and find every
replica in the same state. That includes replicas that catch up by snapshot
after a trim and then relay to a third replica, and a replica restored from an
old copy that notices, takes a new ID and converges. The HLC stays ahead when
the system clock jumps backwards.

The crate has 21 unit tests and a simulation in `tests/converge.rs` of 2,000
random histories. Each history has 2 to 5 replicas, wandering clocks, paged
pulls, trims that force snapshots, and restores from backups. Breaking
snapshot merging, skipping the rebirth after a restore, or weakening the
last-writer-wins rule each makes it fail. Merge is `Merge::merge_from`, not
`merge`, because nightly Rust is adding an inherent `BTreeMap::merge` that
would shadow it.

### Phase 2: ops in kura-core

**Done.** It has these parts:

- migration `0005`, with docs and ops written with every edit;
- rows rebuilt from docs in `sync::project`;
- `Library::pull_from` over any `Peer`, either an in-process `Library` or
  `kura_server::HttpPeer`;
- snapshots and the name-clash rule;
- the high-water mark, restore recovery, and the backup before the first sync;
- the `/sync/*` routes, and `kura sync pull` and `kura sync status`.

**Done when:** two libraries in temp folders, each edited at random and then
synced in both directions, list the same images, names, tags and captions. A
deleted image doesn't come back.

`kura-core/tests/sync.rs` covers two-way edits, deletes, snapshots after
trimming, restores caught by a peer and by the mark, and six random histories
over three libraries that edit, rename into clashes, delete and pull in any
order. `kura-server/tests/sync.rs` checks the TLS transport, pairing and trust
over real connections. The tests found two bugs. A re-projected image counted
its own suffixed name as taken. And trimming everything a peer had acknowledged
left a restored device nothing to compare against, which is why `keep_ops`
exists.

A review by five agents found more, now fixed and tested in
`kura-core/tests/{projection,recovery,hostile}.rs` and scuttle-sync's unit
tests:

- shown names depended on arrival order;
- a forked run could be spliced onto the real history;
- restore recovery re-issued shared edits when the peer had trimmed or had a
  big backlog, and could run twice at once;
- a far-future stamp could wedge the clock;
- a peer could send unbounded pages, replies or bodies;
- a copy of a library couldn't sync with its original;
- a re-add after a delete brought back the old tags;
- a third device that took a fork couldn't sync with the real history again,
  fixed by `kura sync repair` (`kura-core/tests/repair.rs`);
- `created_at` drifted between devices.

After the review, ops became hash-chained (scuttle-sync's `hash` module), so
two copies of one replica that stamp different edits identically are caught.
Ed25519 signatures were tried and removed: among the user's own devices they
protected against nothing the model could find, and they made debug test runs
150 times slower. Two pulls that start at once no longer race to write the
backup before the first sync.

### Phase 3: Pairing, discovery and syncing by itself on one Wi-Fi

**Done.** Device keys and TLS with pinned certificates, the 6-digit pairing
flow, mDNS announcing and browsing, the pull loop with backoff, the control
socket, the Mac app's Devices pane, and the TUI syncing while it's open.

Checked between the Mac and arsene on throwaway libraries: they found each
other with Tailscale off, paired from the Devices pane's API with the code,
and each side's edits reached the other within a minute with no command run.
The real libraries haven't been paired yet; each side backs up before its first
sync.

### Phase 4: Tailscale

**Done** in the server, the CLI and the TUI footer (see
[Tailscale trust](#tailscale-trust)): devices signed in as the same user trust
each other and sync with no code. The Mac app's Tailscale card and Devices list
are built. Pokes, so a device that changed wakes its peers at once, are still to do.

### Phase 5: Send to a device, like LocalSend

"Send to..." for a device that isn't paired. The other side asks whether to
accept, and the image arrives as a normal add.

### Phase 6: Native replicated types in scuttle-db

Once scuttle has a WAL and transactions, it gets column types that merge
themselves, such as `name LWW TEXT` and `tags LWW SET<TEXT>`. The engine keeps
the stamps instead of the application, and the op log comes from the WAL. Kura
may move onto scuttle then.

---

## Open questions

- Should a device be able to opt out of syncing OCR captions? They sync by
  default.
- Known limits of repair: a repair trusts a peer that answers with a snapshot;
  a fork hidden below a trimmed base isn't detected; and a re-sent value takes
  a fresh stamp, so it beats edits made elsewhere after the fork and not yet
  seen, and can win a name clash. A repair whose peer trimmed this library's
  history re-sends values the peer already has: a duplicate, never a loss.
- The iPhone has no `tailscale` command and runs a sandboxed app. It would
  need Tailscale's `tsnet`, or Bonjour only. Left for later.

## Known gaps

Found in the December 2026 cleanup and left for later. Each needs more than a
cleanup should change.

- **Each page of a pull loads the whole log once.** A pull reads the log once
  at the start and once per page it applies (down from three per page), so it
  is still O(pages × log). The page is validated against the log and written in
  one transaction (`receive_ops` in `kura-core/src/sync/session.rs`), so
  removing the load needs the log stored in a form that can be checked and
  extended without loading all of it.
- **A failed snapshot can leave promoted files on disk.** `receive_snapshot`
  (`kura-core/src/sync/session.rs`) doesn't collect the files it promoted
  before a failure, as `receive_ops` and `fetch_waiting` now do. `kura doctor`
  reports them and `kura doctor --fix` removes them; nothing is lost. Fixing it means ending
  `receive_snapshot` through the same `settle` step.
- **A full-library snapshot must fit in 64 MiB.** `sync_pull` sends every doc
  in one snapshot, and the client refuses a reply over `MAX_REPLY`
  (`kura-server/src/peer.rs`). By a rough estimate that's around 200,000
  images. Paging snapshots changes the protocol, so it belongs with phases 5
  and 6.
