CREATE TABLE resume_problem (
    profile TEXT PRIMARY KEY REFERENCES profiles(name),
    provider TEXT NOT NULL,
    problem_id INTEGER NOT NULL,
    language TEXT NOT NULL,
    FOREIGN KEY (provider, problem_id) REFERENCES problems(provider, problem_id)
) STRICT;

-- Capture the calendar date when the user submits, before judging begins.
-- Version 2 retained only the latest timestamp for each attempt.
ALTER TABLE attempts ADD COLUMN submitted_on TEXT;
UPDATE attempts SET submitted_on = date(updated_at, 'unixepoch', 'localtime')
    WHERE operation = 'submit';
CREATE INDEX attempts_by_profile ON attempts(profile, provider, seq DESC);

PRAGMA user_version = 3;
