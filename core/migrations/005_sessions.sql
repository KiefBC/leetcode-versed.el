-- A legacy verdict timestamp cannot tell us when code was submitted.
ALTER TABLE attempts ADD COLUMN started_at INTEGER;

CREATE TABLE practice_sessions (
    id INTEGER PRIMARY KEY,
    profile TEXT NOT NULL REFERENCES profiles(name),
    provider TEXT NOT NULL DEFAULT 'fixture' CHECK (provider = 'fixture'),
    kind TEXT NOT NULL CHECK (kind IN ('interview', 'contest')),
    title TEXT NOT NULL,
    contest_title TEXT,
    replay_of_id INTEGER,
    duration_secs INTEGER NOT NULL CHECK (duration_secs > 0),
    started_at INTEGER NOT NULL,
    ends_at INTEGER NOT NULL CHECK (ends_at = started_at + duration_secs),
    start_attempt_seq INTEGER NOT NULL CHECK (start_attempt_seq >= 0),
    finished_at INTEGER
        CHECK (finished_at IS NULL OR (finished_at >= started_at AND finished_at <= ends_at)),
    end_attempt_seq INTEGER
        CHECK (end_attempt_seq IS NULL OR end_attempt_seq >= start_attempt_seq),
    finish_reason TEXT CHECK (finish_reason IN ('finished', 'expired')),
    UNIQUE (profile, id),
    FOREIGN KEY (profile, replay_of_id) REFERENCES practice_sessions(profile, id),
    CHECK ((finished_at IS NULL) = (finish_reason IS NULL)),
    CHECK (end_attempt_seq IS NULL OR finish_reason = 'finished')
) STRICT;

-- At most one open session per profile at a time.
CREATE UNIQUE INDEX practice_sessions_open_by_profile
    ON practice_sessions(profile)
    WHERE finished_at IS NULL;

CREATE INDEX practice_sessions_by_profile
    ON practice_sessions(profile, started_at DESC, id DESC);

CREATE TABLE practice_session_problems (
    session_id INTEGER NOT NULL REFERENCES practice_sessions(id) ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    provider TEXT NOT NULL DEFAULT 'fixture' CHECK (provider = 'fixture'),
    problem_id INTEGER NOT NULL,
    PRIMARY KEY (session_id, position),
    UNIQUE (session_id, provider, problem_id),
    FOREIGN KEY (provider, problem_id) REFERENCES problems(provider, problem_id)
) STRICT;

CREATE INDEX attempts_by_profile_started
    ON attempts(profile, provider, problem_id, started_at, seq)
    WHERE operation = 'submit' AND started_at IS NOT NULL;

PRAGMA user_version = 5;
