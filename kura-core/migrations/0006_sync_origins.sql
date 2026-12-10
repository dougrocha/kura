-- Every origin that has an op or a floor in the log. A pull page is checked
-- against the heads of the origins it names, and the version vector is read from
-- this list, so neither loads the log. A row for an origin the log no longer holds
-- is harmless; a missing row is not, so rows are only ever added.
CREATE TABLE sync_origins (
    origin TEXT PRIMARY KEY
) WITHOUT ROWID;

INSERT INTO sync_origins (origin)
SELECT origin FROM sync_ops
UNION
SELECT origin FROM sync_runs;
