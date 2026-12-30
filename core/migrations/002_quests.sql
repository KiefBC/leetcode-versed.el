CREATE TABLE profiles (
    name TEXT PRIMARY KEY,
    catalog TEXT NOT NULL CHECK (json_valid(catalog))
) STRICT;

CREATE TABLE problems (
    provider TEXT NOT NULL,
    problem_id INTEGER NOT NULL,
    slug TEXT NOT NULL,
    PRIMARY KEY (provider, problem_id),
    UNIQUE (provider, slug)
) STRICT;

CREATE TABLE attempts (
    seq INTEGER PRIMARY KEY,
    profile TEXT NOT NULL REFERENCES profiles(name),
    provider TEXT NOT NULL,
    problem_id INTEGER NOT NULL,
    attempt_id TEXT NOT NULL,
    operation TEXT NOT NULL CHECK (operation IN ('run', 'submit')),
    language TEXT NOT NULL,
    updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
    state TEXT NOT NULL DEFAULT 'pending'
        CHECK (state IN ('pending', 'started', 'finished')),
    verdict TEXT,
    CHECK ((state = 'finished') = (verdict IS NOT NULL)),
    FOREIGN KEY (provider, problem_id) REFERENCES problems(provider, problem_id),
    UNIQUE (profile, provider, attempt_id)
) STRICT;
CREATE INDEX attempts_by_problem ON attempts(profile, provider, problem_id);

CREATE TABLE manual_completions (
    profile TEXT NOT NULL REFERENCES profiles(name),
    provider TEXT NOT NULL,
    problem_id INTEGER NOT NULL,
    PRIMARY KEY (profile, provider, problem_id),
    FOREIGN KEY (provider, problem_id) REFERENCES problems(provider, problem_id)
) STRICT;

-- The verdict row itself is the source of truth, including after a crash.
CREATE VIEW completions AS
    SELECT DISTINCT profile, provider, problem_id FROM attempts
    WHERE operation = 'submit' AND verdict = 'accepted';

-- Keep one canonical catalog per profile. A replacement also changes every
-- membership and contextual problem link in the same write.
CREATE VIEW campaign_members AS
    SELECT profiles.name AS profile, catalog ->> 'id' AS campaign_id,
           level.value ->> 'id' AS level_id, p.provider, p.problem_id, p.slug,
           json_extract(catalog, '$.sourceUrls.' || p.slug) AS source_url
    FROM profiles, json_each(catalog, '$.levels') AS level,
         json_each(level.value, '$.problems') AS member
    JOIN problems AS p ON p.provider = 'fixture' AND p.slug = member.value;

PRAGMA user_version = 2;
