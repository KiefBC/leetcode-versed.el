//! A local dashboard reads the same database snapshot as the quest board.
//! No editor drafts, compiler output or test inputs are included.

use rusqlite::{Connection, OptionalExtension, Result, params};
use serde_json::{Value, json};

use crate::{
    PROBLEMS, brief, catalog, problem_info,
    progress::{Snapshot, status_row},
};

pub(crate) fn read(db: &Connection, profile: &str, progress: Snapshot) -> Result<Value> {
    let now: i64 = db.query_row("SELECT unixepoch()", [], |row| row.get(0))?;
    let mut problems = Vec::with_capacity(PROBLEMS.len());
    for problem in PROBLEMS.iter() {
        let slug = problem["slug"].as_str().expect("bundled problem slug");
        let mut info = brief(problem);
        info["solved"] = progress.solved.contains(slug).into();
        info["manual"] = progress.manual.contains(slug).into();
        problems.push(info);
    }
    let mut result = json!({
        "profile": profile,
        "provider": "fixture",
        "refreshedAt": now,
        "xp": progress.solved.len(),
        "problems": problems,
        "daily": daily(db, profile, now)?,
        "resume": resume(db, profile)?,
        "recent": recent(db, profile)?,
    });
    result["quest"] = progress.board;
    Ok(result)
}

fn daily(db: &Connection, profile: &str, now: i64) -> Result<Value> {
    // Rotate by calendar day, including across 23- and 25-hour days.
    let (date, day): (String, u32) = db.query_row(
        "WITH today(day) AS (SELECT date(?1, 'unixepoch', 'localtime'))
         SELECT day, CAST(julianday(day) AS INTEGER) FROM today",
        [now],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    let index =
        usize::try_from(day).expect("Julian day fits a supported platform") % PROBLEMS.len();
    let problem = &PROBLEMS[index];
    let mut info = brief(problem);
    // An overnight verdict belongs to the date of the original submission.
    let completed: bool = db.query_row(
        "SELECT EXISTS (
             SELECT 1 FROM attempts
             WHERE profile = ?1 AND provider = 'fixture' AND problem_id = ?2
               AND submitted_on = ?3 AND operation = 'submit' AND verdict = 'accepted'
         )",
        params![profile, problem["id"].as_i64(), date],
        |row| row.get(0),
    )?;
    info["date"] = date.into();
    info["completed"] = completed.into();
    Ok(info)
}

fn resume(db: &Connection, profile: &str) -> Result<Option<Value>> {
    db.query_row(
            "SELECT slug, language, problem_id FROM resume_problem JOIN problems USING(provider, problem_id)
         WHERE profile = ?1 AND provider = 'fixture'",
        [profile],
        |row| {
            let slug: String = row.get(0)?;
            let id = row.get(2)?;
            let mut info = problem_info(&slug).or_else(|| catalog::archived(id, &slug))
                .ok_or(rusqlite::Error::InvalidQuery)?;
            info["language"] = row.get::<_, String>(1)?.into();
            Ok(info)
        },
    )
    .optional()
}

fn recent(db: &Connection, profile: &str) -> Result<Vec<Value>> {
    db.prepare(
        "SELECT * FROM attempts JOIN problems USING(provider, problem_id)
         WHERE profile = ?1 AND provider = 'fixture' ORDER BY seq DESC LIMIT 30",
    )?
    .query_map([profile], |row| {
        let mut attempt = status_row(row)?;
        let id = row.get("problem_id")?;
        let slug = attempt["slug"]
            .as_str()
            .ok_or(rusqlite::Error::InvalidQuery)?;
        let problem = problem_info(slug)
            .or_else(|| catalog::archived(id, slug))
            .ok_or(rusqlite::Error::InvalidQuery)?;
        if problem["archived"] == true {
            attempt["archived"] = true.into();
        }
        attempt["title"] = problem["title"].clone();
        attempt["updatedAt"] = row.get::<_, i64>("updated_at")?.into();
        Ok(attempt)
    })?
    .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        Fault,
        progress::{QuestChange, Store},
    };

    #[test]
    fn rotation_uses_each_local_date_once_including_midnight() -> Result<(), Fault> {
        let temp = tempfile::tempdir().expect("temporary database");
        let path = temp.path().join("daily.db");
        let _store = Store::open(Some(&path), "local")?;
        let db = Connection::open(path)?;
        let mut seen = std::collections::HashSet::new();
        for day in 8..8 + PROBLEMS.len() {
            let date = format!("2025-03-{day:02}");
            let (start, end): (i64, i64) = db.query_row(
                "SELECT unixepoch(?1, 'utc'), unixepoch(?1, '+1 day', 'utc')",
                [&date],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            let morning = daily(&db, "local", start)?;
            assert_eq!(morning["date"], date);
            assert_eq!(daily(&db, "local", end - 1)?, morning);
            assert_ne!(daily(&db, "local", end)?["slug"], morning["slug"]);
            seen.insert(morning["id"].as_i64().expect("stable ID"));
        }
        assert_eq!(seen.len(), PROBLEMS.len());
        Ok(())
    }

    #[test]
    fn only_a_fresh_accepted_submission_earns_daily_credit() -> Result<(), Fault> {
        let temp = tempfile::tempdir().expect("temporary database");
        let path = temp.path().join("daily.db");
        let mut store = Store::open(Some(&path), "local")?;
        let db = Connection::open(path)?;
        let now = db.query_row("SELECT unixepoch()", [], |row| row.get(0))?;
        let initial = daily(&db, "local", now)?;
        let slug = initial["slug"].as_str().expect("daily slug");
        let today = initial["date"].as_str().expect("local date");
        store.quest(QuestChange::Manual {
            slug,
            completed: true,
        })?;
        store.begin("example", "run", slug, "rust")?;
        store.finish("example", "accepted")?;
        store.begin("old", "submit", slug, "python3")?;
        db.execute(
            "UPDATE attempts SET submitted_on = date(?1, '-1 day') WHERE attempt_id = 'old'",
            [today],
        )?;
        store.finish("old", "accepted")?;
        store.begin("failed", "submit", slug, "golang")?;
        store.finish("failed", "wrong_answer")?;
        assert_eq!(daily(&db, "local", now)?["completed"], false);
        assert_eq!(store.dashboard()?["xp"], 1);
        store.begin("fresh", "submit", slug, "rust")?;
        assert_eq!(daily(&db, "local", now)?["completed"], false);
        store.finish("fresh", "accepted")?;
        // Anchor to this test's timestamp even if midnight elapsed during the test.
        db.execute("UPDATE attempts SET submitted_on = ?1 WHERE attempt_id = 'fresh' AND submitted_on IS NOT NULL", [today])?;
        assert_eq!(daily(&db, "local", now)?["completed"], true);
        assert_eq!(daily(&db, "other", now)?["completed"], false);
        assert_eq!(store.dashboard()?["xp"], 1);
        Ok(())
    }
}
