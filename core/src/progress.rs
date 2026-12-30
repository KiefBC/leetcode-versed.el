//! Durable local practice and campaign metadata. Never store solution text,
//! inputs, compiler output or credentials here.

use std::{
    collections::{HashMap, HashSet},
    path::Path,
    time::Duration,
};

use rusqlite::{Connection, OptionalExtension, Result, Row, TransactionBehavior, params};
use serde_json::{Value, json};

use crate::{Fault, PROBLEMS, dashboard, quest};

pub(crate) struct Store {
    db: Connection,
    profile: String,
}

#[derive(Clone, Copy)]
pub(crate) enum QuestChange<'a> {
    Read,
    Replace(&'a Value),
    Manual { slug: &'a str, completed: bool },
}

const V1: &str = include_str!("../migrations/001_attempts.sql");
const V2: &str = include_str!("../migrations/002_quests.sql");
const V3: &str = include_str!("../migrations/003_dashboard.sql");
const V4: &str = include_str!("../migrations/004_collections.sql");
const V5: &str = include_str!("../migrations/005_sessions.sql");
const V6: &str = include_str!("../migrations/006_learning.sql");
pub(crate) const SCHEMA_VERSION: i64 = 6;
// Comfortably longer than the maximum lifetime of a local judge worker.
const ABANDONED_SECS: i64 = 120;

pub(crate) fn migrate(db: &Connection, version: i64) -> Result<()> {
    match version {
        0 => {
            let empty: bool = db.query_row(
                "SELECT NOT EXISTS (SELECT 1 FROM sqlite_schema)",
                [],
                |row| row.get(0),
            )?;
            if !empty {
                return Err(rusqlite::Error::InvalidQuery);
            }
            db.execute_batch(V1)?;
        }
        1..=5 => {}
        SCHEMA_VERSION => return sync_problems(db),
        _ => return Err(rusqlite::Error::InvalidQuery),
    }
    if version < 2 {
        migrate_quests(db)?;
    } else {
        sync_problems(db)?;
    }
    if version < 3 {
        db.execute_batch(V3)?;
    }
    if version < 4 {
        db.execute_batch(V4)?;
    }
    if version < 5 {
        db.execute_batch(V5)?;
    }
    db.execute_batch(V6)
}

/// Catalog membership changes independently from the database schema.
/// Never repoint a recorded solve or remove a row needed by older history.
fn sync_problems(db: &Connection) -> Result<()> {
    for problem in PROBLEMS.iter() {
        let id = problem["id"].as_i64().expect("bundled problem ID");
        let slug = problem["slug"].as_str().expect("bundled problem slug");
        let added = db.execute(
            "INSERT INTO problems(provider, problem_id, slug) VALUES ('fixture', ?1, ?2)
             ON CONFLICT(provider, problem_id) DO NOTHING",
            params![id, slug],
        )?;
        if added == 0 {
            db.query_row(
                "SELECT 1 FROM problems WHERE provider = 'fixture' AND problem_id = ?1 AND slug = ?2",
                params![id, slug],
                |_| Ok(()),
            )?;
        }
    }
    Ok(())
}

fn migrate_quests(db: &Connection) -> Result<()> {
    db.execute_batch(V2)?;
    sync_problems(db)?;
    ensure_profile(db, "local")?;
    // A missing slug must roll the entire upgrade back, never silently drop a row.
    db.execute_batch(
        "INSERT INTO attempts(seq, profile, provider, problem_id, attempt_id, operation,
                              language, updated_at, state, verdict)
         SELECT seq, 'local', 'fixture',
                (SELECT problem_id FROM problems WHERE provider = 'fixture' AND slug = old.slug),
                attempt_id, operation, language, updated_at, state, verdict
         FROM local_attempts AS old;
         DROP TABLE local_attempts;",
    )
}

fn ensure_profile(db: &Connection, name: &str) -> Result<()> {
    db.execute(
        "INSERT INTO profiles(name, catalog) VALUES (?1, ?2) ON CONFLICT(name) DO NOTHING",
        params![name, quest::default_catalog().to_string()],
    )?;
    Ok(())
}

/// A recent row may belong to another editor. Avoid taking a write lock on
/// ordinary refreshes and recheck both age and state when retiring a row.
fn retire_stale(db: &Connection, profile: &str) -> Result<()> {
    let stale: bool = db.query_row(
        "SELECT EXISTS (SELECT 1 FROM attempts WHERE profile = ?1 AND provider = 'fixture'
         AND state IN ('pending', 'started') AND updated_at < unixepoch() - ?2)",
        params![profile, ABANDONED_SECS],
        |r| r.get(0),
    )?;
    if stale {
        db.execute(
            "UPDATE attempts SET state = 'finished', verdict = 'interrupted', updated_at = unixepoch()
             WHERE profile = ?1 AND provider = 'fixture' AND state IN ('pending', 'started')
             AND updated_at < unixepoch() - ?2",
            params![profile, ABANDONED_SECS],
        )?;
    }
    Ok(())
}

impl Store {
    pub(crate) fn open(path: Option<&Path>, profile: &str) -> Result<Self, Fault> {
        let mut db = match path {
            Some(path) => Connection::open(path)?,
            None => Connection::open_in_memory()?,
        };
        db.busy_timeout(Duration::from_secs(2))?;
        db.execute_batch("PRAGMA foreign_keys = ON")?;
        // Serialize first-open migrations when two editors start at once.
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let version = tx.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        if version > SCHEMA_VERSION {
            return Err(Fault(
                -32010,
                "Practice database is newer than this core. Upgrade Versed or use a matching backup.",
            ));
        }
        migrate(&tx, version)?;
        ensure_profile(&tx, profile)?;
        tx.execute_batch(
            "CREATE INDEX IF NOT EXISTS attempts_in_flight ON attempts(profile, provider, updated_at)
             WHERE state IN ('pending', 'started')",
        )?;
        retire_stale(&tx, profile)?;
        tx.commit()?;
        Ok(Self {
            db,
            profile: profile.into(),
        })
    }

    pub(crate) fn profile(&self) -> &str {
        &self.profile
    }

    pub(crate) fn retire_stale(&self) -> Result<()> {
        retire_stale(&self.db, &self.profile)
    }

    pub(crate) fn remember(&self, id: i64, language: &str) -> Result<()> {
        self.db.execute(
            "INSERT INTO resume_problem(profile, provider, problem_id, language)
             VALUES (?1, 'fixture', ?2, ?3)
             ON CONFLICT(profile) DO UPDATE SET provider = excluded.provider,
                 problem_id = excluded.problem_id, language = excluded.language",
            params![self.profile, id, language],
        )?;
        Ok(())
    }

    pub(crate) fn session_deadline(&self, problem_id: i64) -> Result<Option<i64>> {
        self.db
            .query_row(
                "SELECT s.ends_at FROM practice_sessions AS s
             JOIN practice_session_problems AS p ON p.session_id = s.id
             WHERE s.profile = ?1 AND s.finished_at IS NULL AND s.ends_at > unixepoch()
               AND p.provider = 'fixture' AND p.problem_id = ?2",
                params![self.profile, problem_id],
                |row| row.get(0),
            )
            .optional()
    }

    pub(crate) fn dashboard(&mut self) -> Result<Value, Fault> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Deferred)?;
        let snapshot = Snapshot::read(&tx, &self.profile)?;
        let dashboard = dashboard::read(&tx, &self.profile, snapshot)?;
        tx.commit()?;
        Ok(dashboard)
    }

    /// Each change and its returned view share a transaction and profile.
    pub(crate) fn activity(&mut self, method: &str, params: &Value) -> Result<Value, Fault> {
        let handler = match method {
            "collections.get" | "collections.update" => crate::collections::handle,
            "review.get" => crate::review::handle,
            "sessions.get" | "sessions.start" | "sessions.finish" => crate::sessions::handle,
            "learning.get" | "learning.update" => crate::learning::handle,
            _ => return Err(Fault(-32601, "Method not found")),
        };
        let behavior = if crate::mutates(method) {
            TransactionBehavior::Immediate
        } else {
            TransactionBehavior::Deferred
        };
        let tx = self.db.transaction_with_behavior(behavior)?;
        let view = handler(&tx, &self.profile, method, params)?;
        tx.commit()?;
        Ok(view)
    }

    /// Read the catalog and both kinds of credit from the same snapshot.
    /// An invalid replacement or a failed render rolls the whole change back.
    pub(crate) fn quest(&mut self, change: QuestChange<'_>) -> Result<Value, Fault> {
        if let QuestChange::Replace(catalog) = change {
            quest::validate(catalog)?;
        }
        let behavior = match change {
            QuestChange::Read => TransactionBehavior::Deferred,
            _ => TransactionBehavior::Immediate,
        };
        let tx = self.db.transaction_with_behavior(behavior)?;
        let profile = self.profile.as_str();
        match change {
            QuestChange::Read => {}
            QuestChange::Replace(catalog) => {
                tx.execute(
                    "UPDATE profiles SET catalog = ?2 WHERE name = ?1",
                    params![profile, catalog.to_string()],
                )?;
            }
            QuestChange::Manual { slug, completed } => {
                let problem_id: i64 = tx
                    .query_row(
                        "SELECT problem_id FROM campaign_members WHERE profile = ?1 AND slug = ?2
                         UNION ALL
                         SELECT problem_id FROM manual_completions JOIN problems USING(provider, problem_id)
                         WHERE NOT ?3 AND profile = ?1 AND provider = 'fixture' AND slug = ?2
                         LIMIT 1",
                        params![profile, slug, completed],
                        |row| row.get(0),
                    )
                    .optional()?
                    .ok_or(Fault(-32602, "Problem is outside the current campaign"))?;
                let sql = if completed {
                    "INSERT INTO manual_completions(profile, provider, problem_id)
                     VALUES (?1, 'fixture', ?2) ON CONFLICT DO NOTHING"
                } else {
                    "DELETE FROM manual_completions
                     WHERE profile = ?1 AND provider = 'fixture' AND problem_id = ?2"
                };
                tx.execute(sql, params![profile, problem_id])?;
            }
        }
        let result = Snapshot::read(&tx, profile)?.board;
        tx.commit()?;
        Ok(result)
    }

    /// A duplicate id is a status lookup, never permission to execute again.
    pub(crate) fn begin(
        &mut self,
        id: &str,
        operation: &str,
        slug: &str,
        language: &str,
    ) -> Result<bool> {
        let inserted = self.db.execute(
            "INSERT INTO attempts(profile, provider, attempt_id, operation, problem_id, language,
                                  started_at, submitted_on)
             SELECT ?1, provider, ?2, ?3, problem_id, ?5, unixepoch(),
                    CASE WHEN ?3 = 'submit' THEN date('now', 'localtime') END FROM problems
             WHERE provider = 'fixture' AND slug = ?4
             ON CONFLICT(profile, provider, attempt_id) DO NOTHING",
            params![self.profile, id, operation, slug, language],
        )?;
        Ok(inserted == 1)
    }

    pub(crate) fn start(&mut self, id: &str) -> Result<bool> {
        let started = self.db.execute(
            "UPDATE attempts SET state = 'started', updated_at = unixepoch()
             WHERE profile = ?1 AND provider = 'fixture' AND attempt_id = ?2 AND state = 'pending'",
            [self.profile.as_str(), id],
        )?;
        Ok(started == 1)
    }

    /// Progress is derived from this row. A single atomic update both credits
    /// the solve and prevents later callbacks from replacing the verdict.
    pub(crate) fn finish(&mut self, id: &str, verdict: &str) -> Result<bool> {
        let updated = self.db.execute(
            "UPDATE attempts SET state = 'finished', verdict = ?3, updated_at = unixepoch()
             WHERE profile = ?1 AND provider = 'fixture' AND attempt_id = ?2
               AND state IN ('pending', 'started')",
            [self.profile.as_str(), id, verdict],
        )?;
        Ok(updated == 1)
    }

    pub(crate) fn status(&self, id: &str) -> Result<Option<Value>> {
        self.db
            .query_row(
                "SELECT * FROM attempts JOIN problems USING(provider, problem_id)
                 WHERE profile = ?1 AND provider = 'fixture' AND attempt_id = ?2",
                [self.profile.as_str(), id],
                status_row,
            )
            .optional()
    }

    pub(crate) fn summary(&self, slug: &str) -> Result<Value> {
        // One snapshot for totals and the newest attempt, including attempts
        // still pending. Infrastructure failures do not count as practice.
        self.db.query_row(
            "WITH history AS (
                 SELECT * FROM attempts JOIN problems USING(provider, problem_id)
                 WHERE profile = ?1 AND provider = 'fixture' AND slug = ?2
             ), totals AS (
                 SELECT max(seq) AS latest,
                        count(*) FILTER (WHERE judged AND operation = 'run') AS runs,
                        count(*) FILTER (WHERE judged AND operation = 'submit') AS submissions,
                        count(*) FILTER (WHERE verdict = 'accepted' AND operation = 'submit') AS accepted
                 FROM (
                     SELECT seq, operation, verdict,
                            verdict IN ('accepted','wrong_answer','compile_error','runtime_error') AS judged
                     FROM history
                 )
             )
             SELECT *, EXISTS (
                 SELECT 1 FROM manual_completions JOIN problems USING(provider, problem_id)
                 WHERE profile = ?1 AND provider = 'fixture' AND slug = ?2
             ) AS manual FROM totals LEFT JOIN history ON seq = latest",
            [self.profile.as_str(), slug],
            |row| {
                let accepted = row.get::<_, i64>("accepted")?;
                let mut summary = json!({
                    "solved": accepted > 0,
                    "accepted": accepted,
                    "submissions": row.get::<_, i64>("submissions")?,
                    "runs": row.get::<_, i64>("runs")?,
                });
                if row.get::<_, Option<i64>>("latest")?.is_some() {
                    summary["latest"] = status_row(row)?;
                }
                if row.get::<_, bool>("manual")? {
                    summary["manual"] = true.into();
                }
                Ok(summary)
            },
        )
    }
}

/// The dashboard also needs solves outside a user-imported campaign.
pub(crate) struct Snapshot {
    pub(crate) board: Value,
    pub(crate) solved: HashSet<String>,
    pub(crate) manual: HashSet<String>,
}

impl Snapshot {
    fn read(db: &Connection, profile: &str) -> Result<Self, Fault> {
        let raw: String = db.query_row(
            "SELECT catalog FROM profiles WHERE name = ?1",
            [profile],
            |row| row.get(0),
        )?;
        let catalog =
            serde_json::from_str(&raw).map_err(|_| Fault(-32010, "Invalid stored catalog"))?;
        let solved = slug_set(
            db,
            profile,
            "SELECT slug FROM completions
             JOIN problems USING(provider, problem_id) WHERE profile = ?1 AND provider = 'fixture'",
        )?;
        let manual = slug_set(
            db,
            profile,
            "SELECT slug FROM manual_completions
             JOIN problems USING(provider, problem_id) WHERE profile = ?1 AND provider = 'fixture'",
        )?;
        let archived = archived_problems(db)?;
        let mut board = quest::snapshot(&catalog, &solved, &manual, &archived)?;
        board["profile"] = profile.into();
        // One XP per distinct judged solve across the profile. Manual marks earn none.
        board["xp"] = solved.len().into();
        Ok(Self {
            board,
            solved,
            manual,
        })
    }
}

/// Only saved relationships may reference archived items. Imports, new
/// practice sessions and attempts still require a bundled fixture.
pub(crate) fn archived_problems(db: &Connection) -> Result<HashMap<String, Value>> {
    let mut archived = HashMap::new();
    let mut stmt =
        db.prepare("SELECT problem_id, slug FROM problems WHERE provider = 'fixture'")?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let slug: String = row.get(1)?;
        if crate::fixture(&slug).is_none()
            && let Some(info) = crate::catalog::archived(row.get(0)?, &slug)
        {
            archived.insert(slug, info);
        }
    }
    Ok(archived)
}

fn slug_set(db: &Connection, profile: &str, sql: &str) -> Result<HashSet<String>> {
    db.prepare(sql)?
        .query_map([profile], |row| row.get(0))?
        .collect()
}

pub(crate) fn status_row(row: &Row<'_>) -> Result<Value> {
    let mut status = json!({
        "attemptId": row.get::<_, String>("attempt_id")?,
        "operation": row.get::<_, String>("operation")?,
        "slug": row.get::<_, String>("slug")?,
        "language": row.get::<_, String>("language")?,
        "state": row.get::<_, String>("state")?,
    });
    if let Some(verdict) = row.get::<_, Option<String>>("verdict")? {
        status["verdict"] = verdict.into();
    }
    Ok(status)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_windows_cannot_delete_a_new_list_or_bookmark() -> Result<(), Fault> {
        let mut store = Store::open(None, "local")?;
        let create = json!({"action":"create_list","title":"Warmup"});
        let list_id = |snapshot: &Value| {
            snapshot["collections"]
                .as_array()
                .expect("collections")
                .iter()
                .find(|c| c["kind"] == "list")
                .expect("list")["id"]
                .clone()
        };
        let old = list_id(&store.activity("collections.update", &create)?);
        let delete = json!({"action":"delete_list","id":old});
        store.activity("collections.update", &delete)?;
        assert_ne!(
            old,
            list_id(&store.activity("collections.update", &create)?)
        );
        assert!(store.activity("collections.update", &delete).is_err());

        let add = json!({"action":"add","kind":"explore","title":"Practice",
                         "url":"https://leetcode.com/explore/"});
        let old = store.activity("learning.update", &add)?["items"][0]["id"].clone();
        let remove = json!({"action":"remove","id":old});
        store.activity("learning.update", &remove)?;
        assert_ne!(
            old,
            store.activity("learning.update", &add)?["items"][0]["id"]
        );
        assert!(store.activity("learning.update", &remove).is_err());
        Ok(())
    }

    #[test]
    fn upgrades_preview_history_without_fabricating_session_times() -> Result<(), Fault> {
        let dir = tempfile::tempdir().expect("temporary database directory");
        let path = dir.path().join("old.db");
        let old = Connection::open(&path)?;
        old.execute_batch(V1)?;
        migrate_quests(&old)?;
        old.execute_batch(V3)?;
        old.execute_batch(
            "INSERT INTO attempts(profile, provider, problem_id, attempt_id, operation, language,
                                  state, verdict, submitted_on)
             VALUES ('local', 'fixture', 1, 'prior', 'submit', 'rust', 'finished',
                     'accepted', '2026-03-01');",
        )?;
        let mut store = Store::open(Some(&path), "local")?;
        assert_eq!(store.dashboard()?["xp"], 1);
        assert!(store.begin("new", "submit", "two-sum", "rust")?);
        let check: (i64, bool, bool) = old.query_row(
            "SELECT user_version,
                    (SELECT started_at IS NULL FROM attempts WHERE attempt_id = 'prior'),
                    (SELECT started_at IS NOT NULL FROM attempts WHERE attempt_id = 'new')
             FROM pragma_user_version",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )?;
        assert_eq!(check, (6, true, true));
        assert!(store.finish("new", "accepted")?);
        drop(store);
        assert_eq!(Store::open(Some(&path), "local")?.dashboard()?["xp"], 1);
        Ok(())
    }

    #[test]
    fn upgrades_v2_without_losing_marks_or_counting_old_daily_submissions() -> Result<(), Fault> {
        let directory = tempfile::tempdir().expect("temporary database directory");
        let path = directory.path().join("practice.db");
        let previous = Connection::open(&path)?;
        previous.execute_batch(V1)?;
        migrate_quests(&previous)?;
        previous.execute_batch(
            "INSERT INTO attempts(profile, provider, problem_id, attempt_id, operation, language,
                                  updated_at, state, verdict)
             VALUES ('local', 'fixture', 1, 'prior', 'submit', 'rust',
                     unixepoch('2020-06-12 12:00:00','utc'), 'finished', 'accepted');
             INSERT INTO manual_completions(profile, provider, problem_id)
             VALUES ('local', 'fixture', 217);",
        )?;
        let mut db = Store::open(Some(&path), "local")?;
        let (version, day): (i64, String) = previous.query_row(
            "SELECT user_version, submitted_on FROM pragma_user_version, attempts",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )?;
        assert_eq!(version, 6);
        assert_eq!(day, "2020-06-12");
        let home = db.dashboard()?;
        assert_eq!(home["quest"], db.quest(QuestChange::Read)?);
        assert_eq!(home["quest"]["completedProblems"], 2);
        assert_eq!(home["xp"], 1);
        assert_eq!(home["daily"]["completed"], false);
        assert_eq!(home["recent"][0]["attemptId"], "prior");
        assert!(home["resume"].is_null());
        Ok(())
    }

    #[test]
    fn dashboard_lists_latest_attempts_and_problems_outside_the_campaign() -> Result<(), Fault> {
        let mut db = Store::open(None, "local")?;
        let catalog = json!({
            "id": "custom", "version": 1, "title": "Custom practice",
            "levels": [{"id":"start","title":"Start","requires":[],"problems":["two-sum"]}]
        });
        db.quest(QuestChange::Replace(&catalog))?;
        db.quest(QuestChange::Manual {
            slug: "two-sum",
            completed: true,
        })?;
        for i in 0..32 {
            let id = i.to_string();
            db.begin(&id, "submit", "group-anagrams", "golang")?;
            if i != 31 {
                db.finish(&id, "accepted")?;
            }
        }
        let home = db.dashboard()?;
        let problems = home["problems"].as_array().expect("problems");
        assert_eq!(problems.len(), PROBLEMS.len());
        assert_eq!(home["quest"]["totalProblems"], 1);
        assert_eq!(home["xp"], 1);
        let two = problems.iter().find(|p| p["id"] == 1).expect("Two Sum");
        assert_eq!(two["manual"], true);
        assert_eq!(two["solved"], false);
        let group = problems
            .iter()
            .find(|p| p["id"] == 49)
            .expect("Group Anagrams");
        assert_eq!(group["manual"], false);
        assert_eq!(group["solved"], true);
        let recent = home["recent"].as_array().expect("history");
        assert_eq!(recent.len(), 30);
        assert_eq!(recent[0]["attemptId"], "31");
        assert_eq!(recent[0]["state"], "pending");
        assert!(recent[0].get("verdict").is_none());
        assert_eq!(recent[1]["verdict"], "accepted");
        assert_eq!(recent[29]["attemptId"], "2");
        assert_eq!(recent[29]["title"], "Group Anagrams");
        assert!(recent[29]["updatedAt"].is_i64());
        assert!(recent[29].get("code").is_none());
        assert!(group.get("starterCode").is_none());
        Ok(())
    }

    #[test]
    fn upgrades_the_original_profile_even_if_a_different_player_opens_first() -> Result<(), Fault> {
        let directory = tempfile::tempdir().expect("temporary database directory");
        let path = directory.path().join("practice.db");
        let original = Connection::open(&path)?;
        original.execute_batch(V1)?;
        original.execute_batch(
            "INSERT INTO local_attempts(attempt_id, operation, slug, language, state, verdict)
             VALUES ('old', 'submit', 'two-sum', 'rust', 'finished', 'accepted'),
                    ('waiting', 'submit', 'two-sum', 'python3', 'pending', NULL);",
        )?;
        let mut other = Store::open(Some(&path), "other")?;
        assert_eq!(other.quest(QuestChange::Read)?["xp"], 0);
        assert_eq!(other.status("old")?, None);
        assert!(!other.finish("waiting", "accepted")?);
        assert!(other.begin("old", "submit", "two-sum", "python3")?);
        other.finish("old", "wrong_answer")?;
        let mut db = Store::open(Some(&path), "local")?;
        let board = db.quest(QuestChange::Read)?;
        assert_eq!(board["completedProblems"], 1);
        assert_eq!(board["levels"][0]["state"], "in_progress");
        assert_eq!(db.summary("two-sum")?["latest"]["attemptId"], "waiting");
        assert_eq!(db.status("old")?.expect("migrated")["verdict"], "accepted");
        assert!(db.finish("waiting", "accepted")?);
        assert_eq!(db.summary("two-sum")?["accepted"], 2);
        assert_eq!(db.quest(QuestChange::Read)?["xp"], 1);
        assert_eq!(other.summary("two-sum")?["accepted"], 0);
        Ok(())
    }

    #[test]
    fn unknown_legacy_slugs_roll_back_the_entire_migration() -> Result<(), Fault> {
        let directory = tempfile::tempdir().expect("temporary database directory");
        let path = directory.path().join("practice.db");
        let original = Connection::open(&path)?;
        original.execute_batch(V1)?;
        original.execute_batch(
            "INSERT INTO local_attempts(attempt_id, operation, slug, language)
             VALUES ('old', 'submit', 'unknown', 'rust');",
        )?;
        assert!(Store::open(Some(&path), "local").is_err());
        let version: i64 = original.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        assert_eq!(version, 1);
        let id: String =
            original.query_row("SELECT attempt_id FROM local_attempts", [], |r| r.get(0))?;
        assert_eq!(id, "old");
        Ok(())
    }

    #[test]
    fn undoing_a_manual_solve_never_removes_a_verdict() -> Result<(), Fault> {
        let mut db = Store::open(None, "local")?;
        let mark = |completed| QuestChange::Manual {
            slug: "two-sum",
            completed,
        };
        let board = db.quest(mark(true))?;
        assert_eq!(board["xp"], 0);
        assert_eq!(board["completedProblems"], 1);
        assert_eq!(board, db.quest(mark(true))?);
        assert_eq!(db.summary("two-sum")?["manual"], true);
        assert_eq!(db.summary("two-sum")?["solved"], false);
        db.begin("s", "submit", "two-sum", "python3")?;
        db.finish("s", "accepted")?;
        let result = db.quest(mark(false))?;
        assert_eq!(result["xp"], 1);
        assert_eq!(result["completedProblems"], 1);
        assert_eq!(result["levels"][0]["problems"][1]["manual"], false);
        assert_eq!(db.summary("two-sum")?["solved"], true);
        Ok(())
    }

    #[test]
    fn replay_and_example_run_leave_one_solve_after_restart() -> Result<(), Fault> {
        let directory = tempfile::tempdir().expect("temporary database directory");
        let path = directory.path().join("practice.db");
        {
            let mut db = Store::open(Some(&path), "local")?;
            assert_eq!(db.status("missing")?, None);
            assert!(!db.finish("missing", "accepted")?);
            assert!(db.begin("run", "run", "two-sum", "python3")?);
            assert!(db.finish("run", "accepted")?);
            assert_eq!(db.summary("two-sum")?["solved"], false);

            assert!(db.begin("s", "submit", "two-sum", "rust")?);
            db.start("s")?;
            assert!(db.finish("s", "accepted")?);
            assert!(!db.finish("s", "accepted")?);
        }

        let mut db = Store::open(Some(&path), "local")?;
        assert!(!db.begin("s", "run", "elsewhere", "python3")?);
        assert!(!db.start("s")?);
        assert!(!db.finish("s", "wrong_answer")?);
        assert_eq!(
            db.summary("two-sum")?,
            json!({
                "solved": true, "accepted": 1, "submissions": 1, "runs": 1,
                "latest": {
                    "attemptId": "s", "operation": "submit", "slug": "two-sum",
                    "language": "rust", "state": "finished", "verdict": "accepted"
                }
            })
        );
        assert_eq!(
            db.summary("elsewhere")?,
            json!({"solved": false, "accepted": 0, "submissions": 0, "runs": 0})
        );
        Ok(())
    }

    #[test]
    fn a_cancelled_queue_entry_cannot_be_started() -> Result<(), Fault> {
        let mut db = Store::open(None, "practice")?;
        db.begin("cancelled", "run", "two-sum", "rust")?;
        db.finish("cancelled", "cancelled")?;
        assert!(!db.start("cancelled")?);
        assert!(!db.start("missing")?);
        Ok(())
    }

    #[test]
    fn other_connections_do_not_interrupt_pending_work() -> Result<(), Fault> {
        let directory = tempfile::tempdir().expect("temporary database directory");
        let path = directory.path().join("practice.db");
        let mut db = Store::open(Some(&path), "local")?;
        db.begin("a", "submit", "two-sum", "rust")?;
        db.start("a")?;
        db.begin("b", "submit", "two-sum", "python3")?;
        let observer = Store::open(Some(&path), "local")?;
        let a = observer.status("a")?.expect("started");
        assert_eq!(a["state"], "started");
        assert!(a.get("verdict").is_none());
        assert_eq!(observer.status("b")?.expect("pending")["state"], "pending");
        assert_eq!(observer.summary("two-sum")?["submissions"], 0);
        db.finish("b", "wrong_answer")?;
        db.finish("a", "accepted")?;
        let totals = observer.summary("two-sum")?;
        assert_eq!(totals["submissions"], 2);
        assert_eq!(totals["accepted"], 1);
        assert_eq!(totals["latest"]["attemptId"], "b");
        Ok(())
    }

    #[test]
    fn only_judged_submissions_count() -> Result<(), Fault> {
        let mut db = Store::open(None, "local")?;
        for verdict in [
            "cancelled",
            "unavailable",
            "timeout",
            "invalid_input",
            "interrupted",
        ] {
            db.begin(verdict, "submit", "two-sum", "rust")?;
            assert!(db.finish(verdict, verdict)?);
            assert!(!db.finish(verdict, "accepted")?);
        }
        assert_eq!(db.summary("two-sum")?["submissions"], 0);
        for verdict in ["wrong_answer", "runtime_error", "compile_error"] {
            db.begin(verdict, "submit", "two-sum", "rust")?;
            db.finish(verdict, verdict)?;
        }
        let summary = db.summary("two-sum")?;
        assert_eq!(summary["submissions"], 3);
        assert_eq!(summary["solved"], false);
        Ok(())
    }

    #[test]
    fn catalog_changes_are_reconciled_on_existing_databases() -> Result<(), Fault> {
        let directory = tempfile::tempdir().expect("test directory");
        let path = directory.path().join("practice.db");
        {
            let mut db = Store::open(Some(&path), "test")?;
            db.begin("keep", "submit", "two-sum", "rust")?;
            db.finish("keep", "accepted")?;
            db.remember(1, "golang")?;
            let mut custom = quest::default_catalog();
            custom["title"] = json!("Personal");
            db.quest(QuestChange::Replace(&custom))?;
            // Simulate the registry of an earlier build, including a retired ID.
            db.db.execute_batch(
                "DELETE FROM problems WHERE slug IN ('group-anagrams', 'is-subsequence');
                 INSERT INTO problems VALUES ('fixture', 900, 'old-exercise');",
            )?;
        }
        let mut db = Store::open(Some(&path), "test")?;
        let home = db.dashboard()?;
        assert_eq!(home["resume"]["slug"], "two-sum");
        assert_eq!(home["quest"]["title"], "Personal");
        assert_eq!(home["xp"], 1);
        db.remember(392, "golang")?;
        assert!(db.begin("sixth", "run", "is-subsequence", "golang")?);
        db.finish("sixth", "accepted")?;
        assert_eq!(db.dashboard()?["resume"]["slug"], "is-subsequence");
        db.remember(49, "rust")?;
        assert!(db.begin("new", "run", "group-anagrams", "python3")?);
        assert_eq!(
            db.db.query_row(
                "SELECT count(*) FROM problems WHERE slug='old-exercise'",
                [],
                |r| r.get::<_, i64>(0)
            )?,
            1
        );
        Ok(())
    }

    #[test]
    fn archived_exercise_keeps_history_without_blocking_local_practice() -> Result<(), Fault> {
        let directory = tempfile::tempdir().expect("test directory");
        let path = directory.path().join("practice.db");
        {
            let mut store = Store::open(Some(&path), "alice")?;
            store.db.execute(
                "INSERT INTO problems VALUES ('fixture',900,'old-exercise')",
                [],
            )?;
            store.remember(900, "rust")?;
            store.begin("old", "submit", "old-exercise", "rust")?;
            store.finish("old", "accepted")?;
        }
        let mut store = Store::open(Some(&path), "alice")?;
        let home = store.dashboard()?;
        assert_eq!(home["xp"], 1);
        assert_eq!(home["recent"][0]["slug"], "old-exercise");
        assert_eq!(home["recent"][0]["archived"], true);
        assert_eq!(home["recent"][0]["verdict"], "accepted");
        assert_eq!(home["resume"]["archived"], true);
        assert_eq!(home["resume"]["id"], 900);
        let review = store.activity("review.get", &json!({}))?;
        assert_eq!(review["xp"], 1);
        assert_eq!(review["solved"], 0);
        assert_eq!(review["stats"]["solved"], 0);
        assert_eq!(review["upcoming"], json!([]));
        store.remember(392, "rust")?;
        assert_eq!(store.dashboard()?["resume"]["slug"], "is-subsequence");
        assert!(crate::resolve_problem("old-exercise").is_none());
        Ok(())
    }

    #[test]
    fn archived_campaign_and_lists_are_readable_but_never_import_unknown_problems()
    -> Result<(), Fault> {
        let mut store = Store::open(None, "alice")?;
        let saved = json!({
            "id":"old","version":1,"title":"Personal",
            "levels":[{"id":"one","title":"First","requires":[],"problems":["old-exercise","two-sum"]}]
        });
        store.db.execute_batch(
            "INSERT INTO problems VALUES ('fixture',900,'old-exercise');
             INSERT INTO favorites(profile,provider,problem_id) VALUES ('alice','fixture',900);",
        )?;
        store.db.execute(
            "UPDATE profiles SET catalog=?1 WHERE name='alice'",
            [saved.to_string()],
        )?;
        let home = store.dashboard()?;
        assert_eq!(home["quest"]["levels"][0]["problems"][0]["archived"], true);
        assert_eq!(home["quest"]["title"], "Personal");
        assert!(store.quest(QuestChange::Replace(&saved)).is_err());
        let marked = store.quest(QuestChange::Manual {
            slug: "old-exercise",
            completed: true,
        })?;
        assert_eq!(marked["completedProblems"], 1);
        let lists = store.activity("collections.get", &json!({}))?;
        let archived = &lists["collections"][0]["problems"][0];
        assert_eq!(archived["id"], 900);
        assert_eq!(archived["archived"], true);
        assert_eq!(archived["manual"], true);
        let toggle = json!({"action":"toggle_favorite", "slug":"old-exercise"});
        let after = store.activity("collections.update", &toggle)?;
        assert_eq!(after["collections"][0]["total"], 0);
        assert!(store.activity("collections.update", &toggle).is_err());
        assert_eq!(store.dashboard()?["xp"], 0);
        Ok(())
    }

    #[test]
    fn archived_session_preserves_solve_and_refuses_unavailable_replay() -> Result<(), Fault> {
        let mut store = Store::open(None, "alice")?;
        let start = store.activity(
            "sessions.start",
            &json!({"kind":"interview","problems":["two-sum"]}),
        )?;
        let id = &start["active"]["id"];
        store.db.execute_batch(
            "INSERT INTO problems VALUES ('fixture',900,'old-exercise');
             UPDATE practice_session_problems SET problem_id=900;",
        )?;
        store.begin("old", "submit", "old-exercise", "rust")?;
        store.finish("old", "accepted")?;
        let snapshot = store.activity("sessions.finish", &json!({"sessionId":id}))?;
        let past = &snapshot["history"][0];
        assert_eq!(past["problems"][0]["archived"], true);
        assert_eq!(past["score"]["solvedCount"], 1);
        assert_eq!(past["score"]["points"], Value::Null);
        assert_eq!(past["score"]["maxPoints"], Value::Null);
        assert!(
            store
                .activity("sessions.start", &json!({"replaySessionId":id}))
                .is_err()
        );
        assert!(store.activity("sessions.get", &json!({}))?["active"].is_null());
        Ok(())
    }

    #[test]
    fn catalog_id_collisions_never_reassign_credit() -> Result<(), Fault> {
        for (id, slug) in [(1, "mismatched"), (909, "two-sum")] {
            let directory = tempfile::tempdir().expect("test directory");
            let path = directory.path().join("practice.db");
            let db = Store::open(Some(&path), "test")?;
            db.db.execute(
                "UPDATE problems SET problem_id = ?1, slug = ?2 WHERE problem_id = 1",
                params![id, slug],
            )?;
            assert!(Store::open(Some(&path), "test").is_err());
            let current = db.db.query_row(
                "SELECT slug FROM problems WHERE problem_id=?1",
                [id],
                |row| row.get::<_, String>(0),
            )?;
            assert_eq!(current, slug);
        }
        Ok(())
    }

    #[test]
    fn restart_expires_only_abandoned_nonterminal_attempts() -> Result<(), Fault> {
        let directory = tempfile::tempdir().expect("temporary database directory");
        let path = directory.path().join("practice.db");
        {
            let mut db = Store::open(Some(&path), "local")?;
            for id in ["pending", "running", "done"] {
                db.begin(id, "submit", "two-sum", "rust")?;
            }
            db.start("running")?;
            db.finish("done", "accepted")?;
            db.db.execute(
                "UPDATE attempts SET updated_at = unixepoch() - ?1",
                [ABANDONED_SECS + 1],
            )?;
            db.begin("new", "run", "two-sum", "python3")?;
        }
        let mut db = Store::open(Some(&path), "local")?;
        for id in ["pending", "running"] {
            let row = db.status(id)?.expect("durable interrupted attempt");
            assert_eq!(row["state"], "finished");
            assert_eq!(row["verdict"], "interrupted");
            assert!(!db.finish(id, "accepted")?);
        }
        let summary = db.summary("two-sum")?;
        assert_eq!(summary["accepted"], 1);
        assert_eq!(summary["submissions"], 1);
        assert_eq!(summary["latest"]["state"], "pending");
        Ok(())
    }

    #[test]
    fn failed_write_cannot_award_progress() -> Result<(), Fault> {
        let mut db = Store::open(None, "local")?;
        db.begin("s", "submit", "two-sum", "rust")?;
        db.db.execute_batch("PRAGMA query_only = ON")?;
        assert!(db.finish("s", "accepted").is_err());
        let summary = db.summary("two-sum")?;
        assert_eq!(summary["solved"], false);
        assert_eq!(summary["latest"]["state"], "pending");
        Ok(())
    }

    #[test]
    fn rejects_unrelated_and_newer_databases_without_altering_them() -> Result<(), Fault> {
        let directory = tempfile::tempdir().expect("temporary database directory");
        let path = directory.path().join("other.db");
        let external = Connection::open(&path)?;
        external.execute_batch("CREATE TABLE unrelated (id INTEGER)")?;
        assert!(Store::open(Some(&path), "local").is_err());
        external.execute_batch("PRAGMA user_version=7")?;
        assert!(Store::open(Some(&path), "local").is_err());
        let version: i64 = external.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        assert_eq!(version, 7);
        assert!(external.prepare("SELECT * FROM unrelated").is_ok());
        Ok(())
    }
}
