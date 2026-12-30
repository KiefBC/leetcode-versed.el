CREATE TABLE local_attempts (
    seq INTEGER PRIMARY KEY,
    attempt_id TEXT NOT NULL UNIQUE,
    operation TEXT NOT NULL CHECK (operation IN ('run', 'submit')),
    slug TEXT NOT NULL,
    language TEXT NOT NULL,
    updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
    state TEXT NOT NULL DEFAULT 'pending'
        CHECK (state IN ('pending', 'started', 'finished')),
    verdict TEXT,
    CHECK ((state = 'finished') = (verdict IS NOT NULL))
) STRICT;
CREATE INDEX local_by_problem ON local_attempts(slug);
PRAGMA user_version = 1;
