CREATE TABLE learning_items (
    seq INTEGER PRIMARY KEY,
    profile TEXT NOT NULL REFERENCES profiles(name),
    item_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('explore', 'checkpoint', 'discuss')),
    title TEXT NOT NULL CHECK (length(title) > 0),
    url TEXT NOT NULL
        CHECK (url GLOB 'https://leetcode.com/*'
            OR url GLOB 'https://www.leetcode.com/*'),
    collection TEXT NOT NULL DEFAULT '',
    note TEXT NOT NULL DEFAULT '',
    completed INTEGER NOT NULL DEFAULT 0 CHECK (completed IN (0, 1)),
    created_at INTEGER NOT NULL DEFAULT (unixepoch()),
    updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
    completed_at INTEGER,
    CHECK ((completed = 1) = (completed_at IS NOT NULL)),
    UNIQUE (profile, item_id)
) STRICT;

CREATE INDEX learning_items_by_profile ON learning_items(profile, seq);

CREATE TABLE learning_resume (
    profile TEXT PRIMARY KEY REFERENCES profiles(name),
    item_id TEXT NOT NULL,
    resumed_at INTEGER NOT NULL DEFAULT (unixepoch()),
    FOREIGN KEY (profile, item_id)
        REFERENCES learning_items(profile, item_id)
        ON DELETE CASCADE
) STRICT;

PRAGMA user_version = 6;
