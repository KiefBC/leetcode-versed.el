//! Offline problem collections: favorites, per-profile My Lists, local study
//! plans, and unofficial locally curated company practice sets.
//!
//! Solved counts are derived from the `completions` view (accepted submissions),
//! while `manual_completions` remains a distinct per-problem indicator.

use std::collections::{HashMap, HashSet};

use rusqlite::{Connection, OptionalExtension, params};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{Fault, fixture};

const FAVORITES_ID: &str = "favorites";
const MAX_LISTS: i64 = 64;
const MAX_TITLE_CHARS: usize = 64;
const MAX_TITLE_BYTES: usize = 128;

struct BuiltinCollection {
    id: &'static str,
    kind: &'static str,
    title: &'static str,
    problems: &'static [&'static str],
}

// Local study plans and unofficial locally curated practice sets.
// Company sets are strictly unofficial and make no claim of real company tags.
const BUILTINS: &[BuiltinCollection] = &[
    BuiltinCollection {
        id: "study-foundations",
        kind: "study",
        title: "Foundations Track",
        problems: &[
            "two-sum",
            "contains-duplicate",
            "valid-anagram",
            "valid-parentheses",
        ],
    },
    BuiltinCollection {
        id: "study-hash-grouping",
        kind: "study",
        title: "Hash Map & Grouping Drill",
        problems: &["two-sum", "valid-anagram", "group-anagrams"],
    },
    BuiltinCollection {
        id: "study-strings",
        kind: "study",
        title: "String Practice",
        problems: &["valid-anagram", "is-subsequence", "valid-parentheses"],
    },
    BuiltinCollection {
        id: "company-unofficial-screening",
        kind: "company",
        title: "Backend Screening (Unofficial)",
        problems: &["two-sum", "valid-parentheses", "group-anagrams"],
    },
    BuiltinCollection {
        id: "company-unofficial-core",
        kind: "company",
        title: "Core Interview Set (Unofficial)",
        problems: &["contains-duplicate", "valid-anagram", "two-sum"],
    },
];

#[derive(Clone, Copy, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
enum Update<'a> {
    CreateList { title: &'a str },
    RenameList { id: &'a str, title: &'a str },
    DeleteList { id: &'a str },
    AddProblem { id: &'a str, slug: &'a str },
    RemoveProblem { id: &'a str, slug: &'a str },
    ToggleFavorite { slug: &'a str },
    SetFavorite { slug: &'a str, favorite: bool },
}

/// Handle `collections.get` and `collections.update` inside the caller's
/// active SQLite transaction (deferred for reads, immediate for writes).
pub(crate) fn handle(
    db: &Connection,
    profile: &str,
    method: &str,
    params: &Value,
) -> Result<Value, Fault> {
    match method {
        "collections.get" => {
            if !matches!(params, Value::Null)
                && !params.as_object().is_some_and(serde_json::Map::is_empty)
            {
                return Err(Fault(-32602, "Unexpected parameters for collections.get"));
            }
            snapshot(db, profile)
        }
        "collections.update" => {
            let update = Update::deserialize(params)
                .map_err(|_| Fault(-32602, "Invalid collections.update parameters"))?;
            apply(db, profile, update)?;
            snapshot(db, profile)
        }
        _ => Err(Fault(-32601, "Method not found")),
    }
}

fn is_builtin_id(id: &str) -> bool {
    id == FAVORITES_ID || BUILTINS.iter().any(|entry| entry.id == id)
}

fn validate_list_id(id: &str) -> Result<(), Fault> {
    if id.is_empty()
        || id.len() > 64
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    {
        return Err(Fault(-32602, "Invalid list ID"));
    }
    if is_builtin_id(id) {
        return Err(Fault(-32602, "Built-in collections cannot be modified"));
    }
    Ok(())
}

fn validate_title(raw: &str) -> Result<&str, Fault> {
    let title = raw.trim();
    if title.is_empty()
        || title.chars().count() > MAX_TITLE_CHARS
        || title.len() > MAX_TITLE_BYTES
        || title.chars().any(char::is_control)
    {
        return Err(Fault(
            -32602,
            "List title must be 1-64 characters without control characters",
        ));
    }
    Ok(title)
}

fn require_playable(slug: &str) -> Result<(), Fault> {
    if fixture(slug).is_none() {
        return Err(Fault(-32004, "Unknown fixture problem"));
    }
    Ok(())
}

fn resolve_problem_id(db: &Connection, slug: &str) -> Result<i64, Fault> {
    if slug.is_empty()
        || slug.len() > 128
        || !slug
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return Err(Fault(-32602, "Expected an exact problem slug"));
    }
    db.query_row(
        "SELECT problem_id FROM problems WHERE provider = 'fixture' AND slug = ?1",
        [slug],
        |row| row.get(0),
    )
    .optional()?
    .ok_or(Fault(-32004, "Unknown fixture problem"))
}

fn ensure_user_list(db: &Connection, profile: &str, id: &str) -> Result<(), Fault> {
    validate_list_id(id)?;
    let exists: bool = db.query_row(
        "SELECT EXISTS (SELECT 1 FROM user_lists WHERE profile = ?1 AND list_id = ?2)",
        [profile, id],
        |row| row.get(0),
    )?;
    if !exists {
        return Err(Fault(-32004, "List not found"));
    }
    Ok(())
}

fn has_duplicate_title(
    db: &Connection,
    profile: &str,
    title: &str,
    exclude_id: Option<&str>,
) -> Result<bool, Fault> {
    let target = title.to_lowercase();
    let mut stmt = db.prepare("SELECT list_id, title FROM user_lists WHERE profile = ?1")?;
    let rows = stmt.query_map([profile], |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
    })?;
    for row in rows {
        let (id, existing) = row?;
        if exclude_id.is_some_and(|skip| skip == id) {
            continue;
        }
        if existing.to_lowercase() == target {
            return Ok(true);
        }
    }
    Ok(false)
}

fn apply(db: &Connection, profile: &str, update: Update<'_>) -> Result<(), Fault> {
    match update {
        Update::CreateList { title } => {
            let title = validate_title(title)?;
            let count: i64 = db.query_row(
                "SELECT COUNT(*) FROM user_lists WHERE profile = ?1",
                [profile],
                |row| row.get(0),
            )?;
            if count >= MAX_LISTS {
                return Err(Fault(-32602, "Maximum of 64 lists per profile reached"));
            }
            if has_duplicate_title(db, profile, title, None)? {
                return Err(Fault(-32602, "A list with that title already exists"));
            }
            // A stale view in another editor must never target a replacement list.
            db.execute(
                "INSERT INTO user_lists(profile, list_id, title)
                 VALUES (?1, 'list-' || lower(hex(randomblob(16))), ?2)",
                [profile, title],
            )?;
        }
        Update::RenameList { id, title } => {
            ensure_user_list(db, profile, id)?;
            let title = validate_title(title)?;
            if has_duplicate_title(db, profile, title, Some(id))? {
                return Err(Fault(-32602, "A list with that title already exists"));
            }
            db.execute(
                "UPDATE user_lists SET title = ?3 WHERE profile = ?1 AND list_id = ?2",
                [profile, id, title],
            )?;
        }
        Update::DeleteList { id } => {
            ensure_user_list(db, profile, id)?;
            db.execute(
                "DELETE FROM user_lists WHERE profile = ?1 AND list_id = ?2",
                [profile, id],
            )?;
        }
        Update::AddProblem { id, slug } => {
            ensure_user_list(db, profile, id)?;
            let problem_id = resolve_problem_id(db, slug)?;
            require_playable(slug)?;
            db.execute(
                "INSERT INTO user_list_problems(profile, list_id, provider, problem_id)
                 VALUES (?1, ?2, 'fixture', ?3)
                 ON CONFLICT(profile, list_id, provider, problem_id) DO NOTHING",
                params![profile, id, problem_id],
            )?;
        }
        Update::RemoveProblem { id, slug } => {
            ensure_user_list(db, profile, id)?;
            let problem_id = resolve_problem_id(db, slug)?;
            db.execute(
                "DELETE FROM user_list_problems
                 WHERE profile = ?1 AND list_id = ?2 AND provider = 'fixture' AND problem_id = ?3",
                params![profile, id, problem_id],
            )?;
        }
        Update::ToggleFavorite { slug } => {
            let problem_id = resolve_problem_id(db, slug)?;
            let deleted = db.execute(
                "DELETE FROM favorites
                 WHERE profile = ?1 AND provider = 'fixture' AND problem_id = ?2",
                params![profile, problem_id],
            )?;
            if deleted == 0 {
                require_playable(slug)?;
                db.execute(
                    "INSERT INTO favorites(profile, provider, problem_id)
                     VALUES (?1, 'fixture', ?2)",
                    params![profile, problem_id],
                )?;
            }
        }
        Update::SetFavorite { slug, favorite } => {
            let problem_id = resolve_problem_id(db, slug)?;
            if favorite {
                require_playable(slug)?;
                db.execute(
                    "INSERT INTO favorites(profile, provider, problem_id)
                     VALUES (?1, 'fixture', ?2)
                     ON CONFLICT(profile, provider, problem_id) DO NOTHING",
                    params![profile, problem_id],
                )?;
            } else {
                db.execute(
                    "DELETE FROM favorites
                     WHERE profile = ?1 AND provider = 'fixture' AND problem_id = ?2",
                    params![profile, problem_id],
                )?;
            }
        }
    }
    Ok(())
}

fn id_set(db: &Connection, profile: &str, sql: &str) -> rusqlite::Result<HashSet<i64>> {
    db.prepare(sql)?
        .query_map([profile], |row| row.get(0))?
        .collect()
}

fn problem_entry(
    slug: &str,
    solved_ids: &HashSet<i64>,
    manual_ids: &HashSet<i64>,
    archived: &HashMap<String, Value>,
) -> Result<Value, Fault> {
    let mut entry = crate::problem_info(slug)
        .or_else(|| archived.get(slug).cloned())
        .ok_or(Fault(-32010, "Unknown bundled problem"))?;
    let id = entry["id"]
        .as_i64()
        .ok_or(Fault(-32010, "Invalid problem ID"))?;
    entry["solved"] = solved_ids.contains(&id).into();
    entry["manual"] = manual_ids.contains(&id).into();
    Ok(entry)
}

fn build_collection<S: AsRef<str>>(
    id: &str,
    kind: &str,
    title: &str,
    slugs: &[S],
    solved_ids: &HashSet<i64>,
    manual_ids: &HashSet<i64>,
    archived: &HashMap<String, Value>,
) -> Result<Value, Fault> {
    let mut problems = Vec::with_capacity(slugs.len());
    let mut solved_count = 0usize;
    for slug in slugs {
        let entry = problem_entry(slug.as_ref(), solved_ids, manual_ids, archived)?;
        if entry["solved"] == Value::Bool(true) {
            solved_count += 1;
        }
        problems.push(entry);
    }
    Ok(json!({
        "id": id,
        "kind": kind,
        "title": title,
        "solved": solved_count,
        "total": problems.len(),
        "problems": problems,
    }))
}

fn snapshot(db: &Connection, profile: &str) -> Result<Value, Fault> {
    let archived = crate::progress::archived_problems(db)?;
    let solved_ids = id_set(
        db,
        profile,
        "SELECT problem_id FROM completions WHERE profile = ?1 AND provider = 'fixture'",
    )?;
    let manual_ids = id_set(
        db,
        profile,
        "SELECT problem_id FROM manual_completions WHERE profile = ?1 AND provider = 'fixture'",
    )?;

    let fav_slugs: Vec<String> = db
        .prepare(
            "SELECT p.slug FROM favorites f
             JOIN problems p USING(provider, problem_id)
             WHERE f.profile = ?1 AND f.provider = 'fixture'
             ORDER BY f.seq ASC",
        )?
        .query_map([profile], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?;

    let lists: Vec<(String, String)> = db
        .prepare("SELECT list_id, title FROM user_lists WHERE profile = ?1 ORDER BY seq ASC")?
        .query_map([profile], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;

    let mut list_members: HashMap<String, Vec<String>> = HashMap::new();
    let mut member_stmt = db.prepare(
        "SELECT ulp.list_id, p.slug FROM user_list_problems ulp
         JOIN problems p USING(provider, problem_id)
         WHERE ulp.profile = ?1 AND ulp.provider = 'fixture'
         ORDER BY ulp.seq ASC",
    )?;
    let member_rows = member_stmt.query_map([profile], |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
    })?;
    for row in member_rows {
        let (list_id, slug) = row?;
        list_members.entry(list_id).or_default().push(slug);
    }

    let mut collections = Vec::with_capacity(1 + lists.len() + BUILTINS.len());
    collections.push(build_collection(
        FAVORITES_ID,
        "favorites",
        "Favorites",
        &fav_slugs,
        &solved_ids,
        &manual_ids,
        &archived,
    )?);

    for (list_id, title) in &lists {
        let slugs = list_members.get(list_id).map_or(&[][..], Vec::as_slice);
        collections.push(build_collection(
            list_id,
            "list",
            title,
            slugs,
            &solved_ids,
            &manual_ids,
            &archived,
        )?);
    }

    for entry in BUILTINS {
        collections.push(build_collection(
            entry.id,
            entry.kind,
            entry.title,
            entry.problems,
            &solved_ids,
            &manual_ids,
            &archived,
        )?);
    }

    Ok(json!({
        "profile": profile,
        "collections": collections,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{PROBLEMS, quest};
    use rusqlite::TransactionBehavior;

    const V1: &str = include_str!("../migrations/001_attempts.sql");
    const V2: &str = include_str!("../migrations/002_quests.sql");
    const V3: &str = include_str!("../migrations/003_dashboard.sql");
    const V4: &str = include_str!("../migrations/004_collections.sql");

    fn setup_db(path: Option<&std::path::Path>, profiles: &[&str]) -> rusqlite::Result<Connection> {
        let db = match path {
            Some(p) => Connection::open(p)?,
            None => Connection::open_in_memory()?,
        };
        db.execute_batch("PRAGMA foreign_keys = ON")?;
        let version: i64 = db.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        if version == 0 {
            db.execute_batch(V1)?;
            db.execute_batch(V2)?;
            for problem in PROBLEMS.iter() {
                db.execute(
                    "INSERT INTO problems(provider, problem_id, slug) VALUES ('fixture', ?1, ?2)",
                    params![problem["id"].as_i64(), problem["slug"].as_str()],
                )?;
            }
            db.execute_batch("DROP TABLE local_attempts;")?;
            db.execute_batch(V3)?;
            db.execute_batch(V4)?;
        }
        for &profile in profiles {
            db.execute(
                "INSERT INTO profiles(name, catalog) VALUES (?1, ?2) ON CONFLICT(name) DO NOTHING",
                params![profile, quest::default_catalog().to_string()],
            )?;
        }
        Ok(db)
    }

    fn read_tx(db: &mut Connection, profile: &str, params: &Value) -> Result<Value, Fault> {
        let tx = db.transaction_with_behavior(TransactionBehavior::Deferred)?;
        let res = handle(&tx, profile, "collections.get", params)?;
        tx.commit()?;
        Ok(res)
    }

    fn write_tx(db: &mut Connection, profile: &str, params: &Value) -> Result<Value, Fault> {
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let res = handle(&tx, profile, "collections.update", params)?;
        tx.commit()?;
        Ok(res)
    }

    fn find_collection<'a>(snap: &'a Value, id: &str) -> &'a Value {
        snap["collections"]
            .as_array()
            .expect("collections array")
            .iter()
            .find(|c| c["id"] == id)
            .expect("expected collection")
    }

    #[test]
    fn migration_sets_user_version_4_and_initial_snapshot_includes_all_kinds() -> Result<(), Fault>
    {
        let mut db = setup_db(None, &["local"])?;
        let version: i64 = db.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        assert_eq!(version, 4);

        let snap = read_tx(&mut db, "local", &Value::Null)?;
        assert_eq!(snap["profile"], "local");
        let collections = snap["collections"].as_array().expect("collections");
        assert_eq!(collections[0]["id"], "favorites");
        assert_eq!(collections[0]["kind"], "favorites");
        assert_eq!(collections[0]["solved"], 0);
        assert_eq!(collections[0]["total"], 0);
        assert_eq!(collections[0]["problems"], json!([]));

        let kinds: HashSet<_> = collections
            .iter()
            .filter_map(|c| c["kind"].as_str())
            .collect();
        assert!(kinds.contains("favorites"));
        assert!(kinds.contains("study"));
        assert!(kinds.contains("company"));

        for company in collections.iter().filter(|c| c["kind"] == "company") {
            let title = company["title"].as_str().expect("company title");
            assert!(
                title.to_lowercase().contains("unofficial"),
                "company set must be labeled unofficial: {title}"
            );
        }

        // Empty object is also valid for collections.get.
        assert_eq!(snap, read_tx(&mut db, "local", &json!({}))?);
        Ok(())
    }

    #[test]
    fn my_lists_crud_idempotency_and_persistence() -> Result<(), Fault> {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("collections.db");
        let list_id: String;
        {
            let mut db = setup_db(Some(&path), &["alice"])?;
            let created = write_tx(
                &mut db,
                "alice",
                &json!({"action": "create_list", "title": "  Warmup  "}),
            )?;
            let list = created["collections"]
                .as_array()
                .expect("collections")
                .iter()
                .find(|c| c["kind"] == "list")
                .expect("created list");
            list_id = list["id"].as_str().expect("list id").to_owned();
            assert_eq!(list["title"], "Warmup");
            assert_eq!(list["total"], 0);

            // Add problems (and repeat for idempotency).
            let added1 = write_tx(
                &mut db,
                "alice",
                &json!({"action": "add_problem", "id": list_id, "slug": "two-sum"}),
            )?;
            let added2 = write_tx(
                &mut db,
                "alice",
                &json!({"action": "add_problem", "id": list_id, "slug": "two-sum"}),
            )?;
            assert_eq!(added1, added2);
            let added3 = write_tx(
                &mut db,
                "alice",
                &json!({"action": "add_problem", "id": list_id, "slug": "group-anagrams"}),
            )?;
            let entry = find_collection(&added3, &list_id);
            assert_eq!(entry["total"], 2);
            assert_eq!(entry["problems"][0]["slug"], "two-sum");
            assert_eq!(entry["problems"][0]["id"], 1);
            assert_eq!(entry["problems"][1]["slug"], "group-anagrams");
            assert_eq!(entry["problems"][1]["id"], 49);

            // Rename (including case-only rename to self).
            let renamed = write_tx(
                &mut db,
                "alice",
                &json!({"action": "rename_list", "id": list_id, "title": "warmup"}),
            )?;
            assert_eq!(find_collection(&renamed, &list_id)["title"], "warmup");
            let renamed2 = write_tx(
                &mut db,
                "alice",
                &json!({"action": "rename_list", "id": list_id, "title": "Daily Drills"}),
            )?;
            assert_eq!(
                find_collection(&renamed2, &list_id)["title"],
                "Daily Drills"
            );

            // Remove problem (and repeat for idempotency).
            let removed1 = write_tx(
                &mut db,
                "alice",
                &json!({"action": "remove_problem", "id": list_id, "slug": "group-anagrams"}),
            )?;
            let removed2 = write_tx(
                &mut db,
                "alice",
                &json!({"action": "remove_problem", "id": list_id, "slug": "group-anagrams"}),
            )?;
            assert_eq!(removed1, removed2);
            assert_eq!(find_collection(&removed2, &list_id)["total"], 1);
        }

        // Reopen database and confirm persistence, then delete and confirm cascade.
        let mut db = setup_db(Some(&path), &["alice"])?;
        let reloaded = read_tx(&mut db, "alice", &Value::Null)?;
        let entry = find_collection(&reloaded, &list_id);
        assert_eq!(entry["title"], "Daily Drills");
        assert_eq!(entry["total"], 1);

        let after_delete = write_tx(
            &mut db,
            "alice",
            &json!({"action": "delete_list", "id": list_id}),
        )?;
        assert!(
            !after_delete["collections"]
                .as_array()
                .expect("collections")
                .iter()
                .any(|c| c["id"] == list_id)
        );
        let orphan_members: i64 =
            db.query_row("SELECT COUNT(*) FROM user_list_problems", [], |r| r.get(0))?;
        assert_eq!(orphan_members, 0);
        Ok(())
    }

    #[test]
    fn favorites_toggle_and_idempotent_set() -> Result<(), Fault> {
        let mut db = setup_db(None, &["local"])?;
        let on = write_tx(
            &mut db,
            "local",
            &json!({"action": "toggle_favorite", "slug": "two-sum"}),
        )?;
        assert_eq!(find_collection(&on, "favorites")["total"], 1);
        assert_eq!(
            find_collection(&on, "favorites")["problems"][0]["slug"],
            "two-sum"
        );

        // Idempotent set_favorite true keeps single entry.
        let same = write_tx(
            &mut db,
            "local",
            &json!({"action": "set_favorite", "slug": "two-sum", "favorite": true}),
        )?;
        assert_eq!(on, same);

        // Toggle off removes it.
        let off = write_tx(
            &mut db,
            "local",
            &json!({"action": "toggle_favorite", "slug": "two-sum"}),
        )?;
        assert_eq!(find_collection(&off, "favorites")["total"], 0);

        // Idempotent set_favorite false keeps it empty.
        let still_off = write_tx(
            &mut db,
            "local",
            &json!({"action": "set_favorite", "slug": "two-sum", "favorite": false}),
        )?;
        assert_eq!(off, still_off);
        Ok(())
    }

    #[test]
    fn single_accepted_solve_contributes_to_list_plan_company_favorites_and_quest()
    -> Result<(), Fault> {
        let mut db = setup_db(None, &["local"])?;
        let created = write_tx(
            &mut db,
            "local",
            &json!({"action": "create_list", "title": "My Focus"}),
        )?;
        let list_id = created["collections"]
            .as_array()
            .expect("collections")
            .iter()
            .find(|c| c["kind"] == "list")
            .expect("list")["id"]
            .as_str()
            .expect("id")
            .to_owned();
        write_tx(
            &mut db,
            "local",
            &json!({"action": "add_problem", "id": list_id, "slug": "two-sum"}),
        )?;
        write_tx(
            &mut db,
            "local",
            &json!({"action": "add_problem", "id": list_id, "slug": "contains-duplicate"}),
        )?;
        write_tx(
            &mut db,
            "local",
            &json!({"action": "set_favorite", "slug": "two-sum", "favorite": true}),
        )?;

        // Manual completion is distinct and does NOT count as an accepted solve.
        db.execute(
            "INSERT INTO manual_completions(profile, provider, problem_id)
             VALUES ('local', 'fixture', 217)",
            [],
        )?;
        // Run attempts and wrong-answer submissions do not count as solved.
        db.execute_batch(
            "INSERT INTO attempts(profile, provider, problem_id, attempt_id, operation, language, state, verdict)
             VALUES ('local', 'fixture', 1, 'r1', 'run', 'rust', 'finished', 'accepted'),
                    ('local', 'fixture', 1, 's1', 'submit', 'rust', 'finished', 'wrong_answer');",
        )?;

        let before = read_tx(&mut db, "local", &Value::Null)?;
        let list_before = find_collection(&before, &list_id);
        assert_eq!(list_before["solved"], 0);
        assert_eq!(list_before["total"], 2);
        assert_eq!(list_before["problems"][0]["solved"], false);
        assert_eq!(list_before["problems"][0]["manual"], false);
        assert_eq!(list_before["problems"][1]["solved"], false);
        assert_eq!(list_before["problems"][1]["manual"], true);

        // One accepted submission on two-sum credits everything via `completions` view.
        db.execute(
            "INSERT INTO attempts(profile, provider, problem_id, attempt_id, operation, language, state, verdict)
             VALUES ('local', 'fixture', 1, 's2', 'submit', 'rust', 'finished', 'accepted')",
            [],
        )?;

        let after = read_tx(&mut db, "local", &Value::Null)?;
        for cid in [
            "favorites",
            list_id.as_str(),
            "study-foundations",
            "study-hash-grouping",
            "company-unofficial-screening",
            "company-unofficial-core",
        ] {
            let col = find_collection(&after, cid);
            assert_eq!(col["solved"], 1, "collection {cid} should reflect solve");
            let two_sum = col["problems"]
                .as_array()
                .expect("problems")
                .iter()
                .find(|p| p["slug"] == "two-sum")
                .expect("two-sum");
            assert_eq!(two_sum["solved"], true);
            assert_eq!(two_sum["manual"], false);
        }

        // Same `completions` view also feeds the quest board.
        let solved_slugs: HashSet<String> = db
            .prepare(
                "SELECT slug FROM completions JOIN problems USING(provider, problem_id)
                 WHERE profile = 'local' AND provider = 'fixture'",
            )?
            .query_map([], |row| row.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        let manual_slugs: HashSet<String> = db
            .prepare(
                "SELECT slug FROM manual_completions JOIN problems USING(provider, problem_id)
                 WHERE profile = 'local' AND provider = 'fixture'",
            )?
            .query_map([], |row| row.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        let board = quest::snapshot(
            &quest::default_catalog(),
            &solved_slugs,
            &manual_slugs,
            &HashMap::new(),
        )?;
        assert_eq!(board["completedLevels"], 1);
        assert_eq!(board["completedProblems"], 2);
        Ok(())
    }

    #[test]
    fn profiles_are_strictly_isolated() -> Result<(), Fault> {
        let mut db = setup_db(None, &["alice", "bob"])?;
        let alice_snap = write_tx(
            &mut db,
            "alice",
            &json!({"action": "create_list", "title": "Shared Name"}),
        )?;
        let alice_list = alice_snap["collections"]
            .as_array()
            .expect("collections")
            .iter()
            .find(|c| c["kind"] == "list")
            .expect("alice list")["id"]
            .as_str()
            .expect("id")
            .to_owned();
        write_tx(
            &mut db,
            "alice",
            &json!({"action": "add_problem", "id": alice_list, "slug": "two-sum"}),
        )?;
        write_tx(
            &mut db,
            "alice",
            &json!({"action": "set_favorite", "slug": "two-sum", "favorite": true}),
        )?;
        db.execute(
            "INSERT INTO attempts(profile, provider, problem_id, attempt_id, operation, language, state, verdict)
             VALUES ('alice', 'fixture', 1, 'a1', 'submit', 'rust', 'finished', 'accepted')",
            [],
        )?;

        // Bob sees neither Alice's list, favorites, nor solves.
        let bob_snap = read_tx(&mut db, "bob", &Value::Null)?;
        assert_eq!(find_collection(&bob_snap, "favorites")["total"], 0);
        assert_eq!(find_collection(&bob_snap, "study-foundations")["solved"], 0);
        assert!(
            !bob_snap["collections"]
                .as_array()
                .expect("collections")
                .iter()
                .any(|c| c["kind"] == "list")
        );

        // Bob cannot touch Alice's list ID.
        for bad in [
            json!({"action": "rename_list", "id": alice_list, "title": "Hijacked"}),
            json!({"action": "delete_list", "id": alice_list}),
            json!({"action": "add_problem", "id": alice_list, "slug": "valid-anagram"}),
            json!({"action": "remove_problem", "id": alice_list, "slug": "two-sum"}),
        ] {
            let err = write_tx(&mut db, "bob", &bad).expect_err("must reject cross-profile edit");
            assert_eq!(err.0, -32004);
        }

        // Bob can independently use the same title.
        let bob_created = write_tx(
            &mut db,
            "bob",
            &json!({"action": "create_list", "title": "Shared Name"}),
        )?;
        assert!(
            bob_created["collections"]
                .as_array()
                .expect("collections")
                .iter()
                .any(|c| c["kind"] == "list" && c["title"] == "Shared Name")
        );
        Ok(())
    }

    #[test]
    fn rejects_invalid_inputs_and_builtin_mutations() -> Result<(), Fault> {
        let mut db = setup_db(None, &["local"])?;
        let tx = db.transaction_with_behavior(TransactionBehavior::Deferred)?;
        assert_eq!(
            handle(&tx, "local", "collections.unknown", &Value::Null)
                .expect_err("unknown method")
                .0,
            -32601
        );
        assert_eq!(
            handle(&tx, "local", "collections.get", &json!({"extra": 1}))
                .expect_err("unexpected params")
                .0,
            -32602
        );
        tx.commit()?;

        for (params, code) in [
            (json!({}), -32602),
            (json!({"action": "bogus"}), -32602),
            (json!({"action": "create_list", "title": "   "}), -32602),
            (
                json!({"action": "create_list", "title": "bad\nline"}),
                -32602,
            ),
            (
                json!({"action": "create_list", "title": "x".repeat(65)}),
                -32602,
            ),
            (
                json!({"action": "create_list", "title": "ok", "extra": true}),
                -32602,
            ),
            (
                json!({"action": "rename_list", "id": "favorites", "title": "Favs"}),
                -32602,
            ),
            (
                json!({"action": "delete_list", "id": "study-foundations"}),
                -32602,
            ),
            (
                json!({"action": "add_problem", "id": "company-unofficial-screening", "slug": "two-sum"}),
                -32602,
            ),
            (json!({"action": "toggle_favorite", "slug": "1"}), -32004),
            (
                json!({"action": "toggle_favorite", "slug": "https://leetcode.com/problems/two-sum/"}),
                -32602,
            ),
            (
                json!({"action": "toggle_favorite", "slug": " two-sum "}),
                -32602,
            ),
            (
                json!({"action": "toggle_favorite", "slug": "no-such-problem"}),
                -32004,
            ),
            (json!({"action": "delete_list", "id": "list-999"}), -32004),
        ] {
            let err = write_tx(&mut db, "local", &params).expect_err("must reject");
            assert_eq!(err.0, code, "params={params}");
        }
        Ok(())
    }

    #[test]
    fn enforces_unique_titles_and_list_cap() -> Result<(), Fault> {
        let mut db = setup_db(None, &["local"])?;
        write_tx(
            &mut db,
            "local",
            &json!({"action": "create_list", "title": "Alpha"}),
        )?;
        let err = write_tx(
            &mut db,
            "local",
            &json!({"action": "create_list", "title": "alpha"}),
        )
        .expect_err("duplicate title");
        assert_eq!(err.0, -32602);
        let s2 = write_tx(
            &mut db,
            "local",
            &json!({"action": "create_list", "title": "Beta"}),
        )?;
        let beta_id = s2["collections"]
            .as_array()
            .expect("collections")
            .iter()
            .find(|c| c["title"] == "Beta")
            .expect("beta")["id"]
            .as_str()
            .expect("id")
            .to_owned();
        let err = write_tx(
            &mut db,
            "local",
            &json!({"action": "rename_list", "id": beta_id, "title": "ALPHA"}),
        )
        .expect_err("duplicate rename");
        assert_eq!(err.0, -32602);

        for i in 2..MAX_LISTS {
            write_tx(
                &mut db,
                "local",
                &json!({"action": "create_list", "title": format!("List {i}")}),
            )?;
        }
        let overflow = write_tx(
            &mut db,
            "local",
            &json!({"action": "create_list", "title": "One Too Many"}),
        )
        .expect_err("list cap");
        assert_eq!(overflow.0, -32602);
        Ok(())
    }
}
