CREATE TABLE favorites (
    seq INTEGER PRIMARY KEY,
    profile TEXT NOT NULL REFERENCES profiles(name),
    provider TEXT NOT NULL,
    problem_id INTEGER NOT NULL,
    FOREIGN KEY (provider, problem_id) REFERENCES problems(provider, problem_id),
    UNIQUE (profile, provider, problem_id)
) STRICT;
CREATE INDEX favorites_by_profile ON favorites(profile, provider, seq);

CREATE TABLE user_lists (
    seq INTEGER PRIMARY KEY,
    profile TEXT NOT NULL REFERENCES profiles(name),
    list_id TEXT NOT NULL,
    title TEXT NOT NULL CHECK (length(trim(title)) > 0),
    UNIQUE (profile, list_id)
) STRICT;
CREATE INDEX user_lists_by_profile ON user_lists(profile, seq);

CREATE TABLE user_list_problems (
    seq INTEGER PRIMARY KEY,
    profile TEXT NOT NULL,
    list_id TEXT NOT NULL,
    provider TEXT NOT NULL,
    problem_id INTEGER NOT NULL,
    FOREIGN KEY (profile, list_id) REFERENCES user_lists(profile, list_id) ON DELETE CASCADE,
    FOREIGN KEY (provider, problem_id) REFERENCES problems(provider, problem_id),
    UNIQUE (profile, list_id, provider, problem_id)
) STRICT;
CREATE INDEX user_list_problems_by_list ON user_list_problems(profile, list_id, seq);

PRAGMA user_version = 4;
