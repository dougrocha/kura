-- Sync between devices (docs/sync.md). Additive: no existing table changes.
--
-- The replicated state of each image lives in `sync_docs`; `images`, `tags` and
-- `captions` are rebuilt from it after every edit, local or remote. `sync_ops` and
-- `sync_runs` store scuttle-sync's op log; `sync_replica` is who this library is.
--
-- The rows themselves (replica ID, docs and ops for existing images) are made in
-- Rust on first open (`upgrade::bootstrap_sync`), since they need a new random ID.

-- Exactly one row once bootstrapped.
CREATE TABLE sync_replica (
    only     INTEGER PRIMARY KEY CHECK (only = 1),
    id       TEXT NOT NULL,              -- ReplicaId: 32 random bytes, 64 hex chars
    clock    TEXT NOT NULL,              -- the last Stamp issued or seen
    restored INTEGER NOT NULL DEFAULT 0  -- a peer showed this copy was restored; writes wait for rebirth
);

-- Per origin, the newest op below the floor (trimmed, or folded in from a snapshot).
-- No row: the whole log from seq 1 is in sync_ops.
CREATE TABLE sync_runs (
    origin     TEXT PRIMARY KEY,
    base_seq     INTEGER NOT NULL,
    base_stamp   TEXT NOT NULL,
    base_content TEXT NOT NULL
) WITHOUT ROWID;

-- Every op held, from every origin. `body` is the edit as JSON, kept byte for byte
-- as it arrived, so relaying it and comparing copies of it are exact.
CREATE TABLE sync_ops (
    origin TEXT NOT NULL,
    seq    INTEGER NOT NULL,
    stamp  TEXT NOT NULL,
    prev   TEXT NOT NULL,                -- the hash of the op before it from this origin
    body   TEXT NOT NULL,
    PRIMARY KEY (origin, seq)
) WITHOUT ROWID;

-- One replicated document per image ever seen, deleted ones included: a deleted
-- image's doc is its tombstone. No foreign key, since docs outlive their rows.
CREATE TABLE sync_docs (
    image_hash TEXT PRIMARY KEY,
    doc        TEXT NOT NULL
) WITHOUT ROWID;

-- Devices this library has synced with, and what each held last time (its
-- version vector, as JSON). Ops every peer holds can be trimmed.
CREATE TABLE sync_peers (
    replica   TEXT PRIMARY KEY,
    vector    TEXT NOT NULL,
    last_seen TEXT NOT NULL DEFAULT (datetime('now'))
) WITHOUT ROWID;

-- Values that ops cut from a fork wrote and that still show, kept until they're
-- re-sent as edits from this library. That happens after the pull that brings in
-- the history the fork replaced (docs/sync.md, "Repairing a fork").
CREATE TABLE sync_reassert (
    image_hash TEXT NOT NULL,
    stamp      TEXT NOT NULL,
    PRIMARY KEY (image_hash, stamp)
) WITHOUT ROWID;
