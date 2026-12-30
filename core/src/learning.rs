//! Profile-scoped offline Explore reading lists, manual reversible course
//! checkpoints and Discuss bookmarks. Never fetches remote content or stores
//! credentials, tokens or solution text.

use rusqlite::{Connection, OptionalExtension, Row, params};
use serde_json::{Map, Value, json};

use crate::Fault;

const MAX_ITEMS_PER_PROFILE: usize = 256;
const LINKED_PROBLEMS: &str = "Linked problems";
const MAX_ID_BYTES: usize = 64;
const MAX_URL_BYTES: usize = 2048;
const MAX_TITLE_CHARS: usize = 160;
const MAX_COLLECTION_CHARS: usize = 128;
const MAX_NOTE_CHARS: usize = 512;
const MAX_RESPONSE_BYTES: usize = 512 * 1024;
// Allow resume/mark on pre-existing near-limit DBs while still staying well
// inside the 1 MiB JSON-RPC frame limit.
const MAX_EXISTING_UPDATE_BYTES: usize = 960 * 1024;
const MAX_I64_DECIMAL_BYTES: usize = 20;
const COMPLETED_AT_FIELD_MAX_BYTES: usize = r#","completedAt":"#.len() + MAX_I64_DECIMAL_BYTES;
const RESUMED_AT_FIELD_MAX_BYTES: usize = r#","resumedAt":"#.len() + MAX_I64_DECIMAL_BYTES;

const SENSITIVE_SUBSTRINGS: &[&str] = &[
    "token",
    "csrf",
    "xsrf",
    "session",
    "cookie",
    "secret",
    "password",
    "passwd",
    "apikey",
    "accesskey",
    "privatekey",
    "credential",
    "jwt",
    "bearer",
    "oauth",
    "authorization",
    "signature",
];

const SENSITIVE_TOKENS: &[&str] = &["auth", "key", "pwd", "pass", "sig", "sid", "code"];

pub(crate) fn handle(
    db: &Connection,
    profile: &str,
    method: &str,
    params: &Value,
) -> Result<Value, Fault> {
    match method {
        "learning.get" => {
            if !params.is_null() && !params.as_object().is_some_and(Map::is_empty) {
                return Err(Fault(-32602, "learning.get does not accept parameters"));
            }
            snapshot(db, profile)
        }
        "learning.update" => {
            let map = params
                .as_object()
                .ok_or(Fault(-32602, "Expected a parameter object"))?;
            let action = map
                .get("action")
                .and_then(Value::as_str)
                .ok_or(Fault(-32602, "Expected a learning action"))?;
            let mut tracked_id = None;
            match action {
                "add" => {
                    add_item(db, profile, map)?;
                }
                "track" => tracked_id = Some(track_problem(db, profile, map)?),
                "remove" => remove_item(db, profile, map)?,
                "mark" => mark_item(db, profile, map)?,
                "resume" => set_resume(db, profile, map)?,
                _ => {
                    return Err(Fault(
                        -32602,
                        "Unknown learning action. Choose add, track, remove, mark or resume",
                    ));
                }
            }
            let mut result = snapshot(db, profile)?;
            if let Some(id) = tracked_id {
                result["trackedId"] = id.into();
            }
            match action {
                "add" | "track" => {
                    if worst_case_response_bytes(&result) > MAX_RESPONSE_BYTES {
                        return Err(Fault(-32602, "Learning list exceeds display size limit"));
                    }
                }
                "mark" | "resume" => {
                    if result.to_string().len() > MAX_EXISTING_UPDATE_BYTES {
                        return Err(Fault(-32602, "Learning list exceeds display size limit"));
                    }
                }
                "remove" => {}
                _ => unreachable!(),
            }
            Ok(result)
        }
        _ => Err(Fault(-32601, "Method not found")),
    }
}

fn check_allowed_keys(map: &Map<String, Value>, allowed: &[&str]) -> Result<(), Fault> {
    if map.keys().any(|key| !allowed.contains(&key.as_str())) {
        return Err(Fault(-32602, "Unknown parameter for learning action"));
    }
    Ok(())
}

fn valid_id(id: &str) -> bool {
    (1..=MAX_ID_BYTES).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

fn is_unsafe_char(ch: char) -> bool {
    ch.is_control()
        || matches!(
            ch,
            '\u{061C}'
                | '\u{200B}'..='\u{200F}'
                | '\u{2028}'..='\u{202E}'
                | '\u{2066}'..='\u{2069}'
                | '\u{FEFF}'
        )
}

fn clean_text(raw: &str, max_chars: usize, allow_empty: bool) -> Option<&str> {
    if raw.chars().any(is_unsafe_char) {
        return None;
    }
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return allow_empty.then_some("");
    }
    if trimmed.chars().count() > max_chars {
        return None;
    }
    Some(trimmed)
}

fn optional_text<'a>(
    map: &'a Map<String, Value>,
    key: &str,
    max_chars: usize,
    error: &'static str,
) -> Result<&'a str, Fault> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(""),
        Some(Value::String(raw)) => clean_text(raw, max_chars, true).ok_or(Fault(-32602, error)),
        Some(_) => Err(Fault(-32602, error)),
    }
}

fn optional_bool(map: &Map<String, Value>, key: &str, error: &'static str) -> Result<bool, Fault> {
    match map.get(key) {
        None => Ok(false),
        Some(Value::Bool(flag)) => Ok(*flag),
        Some(_) => Err(Fault(-32602, error)),
    }
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn decode_percent(input: &str) -> Option<String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hi = hex_value(*bytes.get(i + 1)?)?;
            let lo = hex_value(*bytes.get(i + 2)?)?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    let decoded = String::from_utf8(out).ok()?;
    (!decoded.chars().any(is_unsafe_char)).then_some(decoded)
}

fn is_sensitive_param(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    let compact: String = lower.chars().filter(char::is_ascii_alphanumeric).collect();
    if SENSITIVE_SUBSTRINGS
        .iter()
        .any(|needle| compact.contains(needle))
    {
        return true;
    }
    lower
        .split(|ch: char| !ch.is_ascii_alphanumeric())
        .any(|token| SENSITIVE_TOKENS.contains(&token))
}

fn looks_like_jwt(value: &str) -> bool {
    let mut parts = value.split('.');
    let (Some(header), Some(payload), Some(sig), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return false;
    };
    let base64url = |part: &str| {
        part.len() >= 4
            && part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    };
    header.starts_with("eyJ") && base64url(header) && base64url(payload) && base64url(sig)
}

fn looks_like_secret_value(value: &str) -> bool {
    let lower = value.to_ascii_lowercase();
    lower.contains("leetcode_session")
        || lower.contains("csrftoken")
        || lower.starts_with("bearer ")
        || lower.starts_with("basic ")
        || looks_like_jwt(value)
}

pub(crate) fn valid_url(url: &str) -> bool {
    if url.is_empty() || url.len() > MAX_URL_BYTES {
        return false;
    }
    if !url.bytes().all(|b| {
        b.is_ascii_graphic()
            && !matches!(
                b,
                b'\\' | b'"' | b'\'' | b'<' | b'>' | b'{' | b'}' | b'|' | b'^' | b'`' | b'@'
            )
    }) {
        return false;
    }
    let Some(rest) = url.strip_prefix("https://") else {
        return false;
    };
    let Some(slash) = rest.find('/') else {
        return false;
    };
    let host = &rest[..slash];
    if !matches!(host, "leetcode.com" | "www.leetcode.com") {
        return false;
    }
    let after_host = &rest[slash..];
    let (before_frag, fragment) = match after_host.split_once('#') {
        Some((head, frag)) => (head, Some(frag)),
        None => (after_host, None),
    };
    let (path, query) = match before_frag.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (before_frag, None),
    };
    valid_path(path) && query.is_none_or(valid_query) && fragment.is_none_or(valid_fragment)
}

fn valid_path(path: &str) -> bool {
    if !path.starts_with('/') || path.contains("//") {
        return false;
    }
    let trimmed = path.trim_start_matches('/').trim_end_matches('/');
    if trimmed.is_empty() {
        return true;
    }
    for segment in trimmed.split('/') {
        let Some(decoded) = decode_percent(segment) else {
            return false;
        };
        if decoded.is_empty()
            || decoded == "."
            || decoded == ".."
            || decoded.contains(['/', '\\'])
            || looks_like_secret_value(&decoded)
        {
            return false;
        }
    }
    true
}

fn valid_query(query: &str) -> bool {
    if query.is_empty() {
        return false;
    }
    for pair in query.split(['&', ';']) {
        if pair.is_empty() {
            return false;
        }
        let (raw_key, raw_val) = match pair.split_once('=') {
            Some((k, v)) => (k, Some(v)),
            None => (pair, None),
        };
        let Some(key) = decode_percent(raw_key) else {
            return false;
        };
        if key.is_empty() || is_sensitive_param(&key) {
            return false;
        }
        if let Some(raw_val) = raw_val {
            let Some(val) = decode_percent(raw_val) else {
                return false;
            };
            if looks_like_secret_value(&val) {
                return false;
            }
        }
    }
    true
}

fn valid_fragment(fragment: &str) -> bool {
    if fragment.is_empty() || fragment.contains('#') {
        return false;
    }
    let Some(decoded) = decode_percent(fragment) else {
        return false;
    };
    if looks_like_secret_value(&decoded) {
        return false;
    }
    for pair in fragment.split(['&', ';']) {
        if let Some((raw_key, raw_val)) = pair.split_once('=') {
            let (Some(key), Some(val)) = (decode_percent(raw_key), decode_percent(raw_val)) else {
                return false;
            };
            if is_sensitive_param(&key) || looks_like_secret_value(&val) {
                return false;
            }
        }
    }
    true
}

fn resolve_item_id(
    db: &Connection,
    profile: &str,
    kind: &str,
    map: &Map<String, Value>,
) -> Result<String, Fault> {
    match map.get("id") {
        None | Some(Value::Null) => Ok(db.query_row(
            "SELECT ?1 || '-' || lower(hex(randomblob(16)))",
            [kind],
            |row| row.get(0),
        )?),
        Some(Value::String(custom)) if valid_id(custom) => {
            let exists: bool = db.query_row(
                "SELECT EXISTS (SELECT 1 FROM learning_items WHERE profile = ?1 AND item_id = ?2)",
                [profile, custom.as_str()],
                |row| row.get(0),
            )?;
            if exists {
                return Err(Fault(-32602, "Learning item ID already exists"));
            }
            Ok(custom.clone())
        }
        Some(_) => Err(Fault(
            -32602,
            "Use 1-64 ASCII letters, digits, dots, underscores or hyphens for an item ID",
        )),
    }
}

/// Extract the identity from a direct problem page without following the link.
pub(crate) fn problem_slug(url: &str) -> Option<&str> {
    let tail = url
        .strip_prefix("https://leetcode.com/problems/")
        .or_else(|| url.strip_prefix("https://www.leetcode.com/problems/"))?;
    if !valid_url(url) {
        return None;
    }
    let path = tail.split(['?', '#']).next()?;
    let path = path.strip_suffix('/').unwrap_or(path);
    let slug = path.strip_suffix("/description").unwrap_or(path);
    crate::catalog::valid_slug(slug).then_some(slug)
}

// Store a browser problem as a normal reversible checkpoint so older
// workspaces can still read it. Never insert it into the judge's registry.
fn track_problem(
    db: &Connection,
    profile: &str,
    map: &Map<String, Value>,
) -> Result<String, Fault> {
    check_allowed_keys(map, &["action", "url"])?;
    let url = map.get("url").and_then(Value::as_str).unwrap_or_default();
    let slug = problem_slug(url).ok_or(Fault(
        -32602,
        "Use a clean direct LeetCode problem link without credentials or tokens",
    ))?;
    if crate::fixture(slug).is_some() {
        return Err(Fault(
            -32602,
            "Already available offline. Use M-x leetcode-versed-open",
        ));
    }
    // Compare identities across host, description route and quest context.
    // A repeated link selects the first saved item without resetting progress.
    let mut existing = db.prepare(
        "SELECT item_id, url FROM learning_items
         WHERE profile = ?1 AND kind = 'checkpoint' AND collection = ?2 ORDER BY seq",
    )?;
    let mut rows = existing.query(params![profile, LINKED_PROBLEMS])?;
    while let Some(row) = rows.next()? {
        if problem_slug(&row.get::<_, String>(1)?) == Some(slug) {
            return Ok(row.get(0)?);
        }
    }
    let title = slug
        .split('-')
        .map(|word| {
            let mut word = word.to_owned();
            word[..1].make_ascii_uppercase();
            word
        })
        .collect::<Vec<_>>()
        .join(" ");
    let item = json!({"kind":"checkpoint","url":url,"title":title,"collection":LINKED_PROBLEMS});
    add_item(db, profile, item.as_object().expect("checkpoint object"))
}

fn add_item(db: &Connection, profile: &str, map: &Map<String, Value>) -> Result<String, Fault> {
    check_allowed_keys(
        map,
        &[
            "action",
            "id",
            "kind",
            "title",
            "url",
            "collection",
            "note",
            "completed",
            "resume",
        ],
    )?;
    let kind = map
        .get("kind")
        .and_then(Value::as_str)
        .filter(|k| matches!(*k, "explore" | "checkpoint" | "discuss"))
        .ok_or(Fault(
            -32602,
            "Invalid learning kind; choose explore, checkpoint or discuss",
        ))?;
    let title = map
        .get("title")
        .and_then(Value::as_str)
        .and_then(|raw| clean_text(raw, MAX_TITLE_CHARS, false))
        .ok_or(Fault(
            -32602,
            "Title must be 1-160 visible characters without control characters",
        ))?;
    let url = map
        .get("url")
        .and_then(Value::as_str)
        .filter(|raw| valid_url(raw))
        .ok_or(Fault(
            -32602,
            "Use a clean https://leetcode.com or https://www.leetcode.com URL without credentials or tokens",
        ))?;
    let collection = optional_text(
        map,
        "collection",
        MAX_COLLECTION_CHARS,
        "Collection must be up to 128 visible characters without control characters",
    )?;
    let note = optional_text(
        map,
        "note",
        MAX_NOTE_CHARS,
        "Note must be up to 512 visible characters without control characters",
    )?;
    let completed = optional_bool(map, "completed", "Expected a completed boolean")?;
    let resume = optional_bool(map, "resume", "Expected a resume boolean")?;

    let count: i64 = db.query_row(
        "SELECT COUNT(*) FROM learning_items WHERE profile = ?1",
        [profile],
        |row| row.get(0),
    )?;
    if usize::try_from(count).unwrap_or(MAX_ITEMS_PER_PROFILE) >= MAX_ITEMS_PER_PROFILE {
        return Err(Fault(
            -32602,
            "Learning item limit reached (max 256 per profile)",
        ));
    }

    let id = resolve_item_id(db, profile, kind, map)?;
    db.execute(
        "INSERT INTO learning_items(
             profile, item_id, kind, title, url, collection, note, completed, completed_at
         )
         VALUES (
             ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8,
             CASE WHEN ?8 = 1 THEN unixepoch() END
         )",
        params![
            profile,
            &id,
            kind,
            title,
            url,
            collection,
            note,
            i64::from(completed)
        ],
    )?;
    if resume {
        upsert_resume(db, profile, &id)?;
    }
    Ok(id)
}

fn remove_item(db: &Connection, profile: &str, map: &Map<String, Value>) -> Result<(), Fault> {
    check_allowed_keys(map, &["action", "id"])?;
    let id = required_id(map)?;
    db.execute(
        "DELETE FROM learning_resume WHERE profile = ?1 AND item_id = ?2",
        [profile, id],
    )?;
    let deleted = db.execute(
        "DELETE FROM learning_items WHERE profile = ?1 AND item_id = ?2",
        [profile, id],
    )?;
    if deleted == 0 {
        return Err(Fault(-32004, "Learning item not found"));
    }
    Ok(())
}

fn mark_item(db: &Connection, profile: &str, map: &Map<String, Value>) -> Result<(), Fault> {
    check_allowed_keys(map, &["action", "id", "completed"])?;
    let id = required_id(map)?;
    let completed = map
        .get("completed")
        .and_then(Value::as_bool)
        .ok_or(Fault(-32602, "Expected a completed boolean"))?;
    let updated = db.execute(
        "UPDATE learning_items
         SET completed = ?3,
             completed_at = CASE WHEN ?3 = 1 THEN COALESCE(completed_at, unixepoch()) END,
             updated_at = unixepoch()
         WHERE profile = ?1 AND item_id = ?2",
        params![profile, id, i64::from(completed)],
    )?;
    if updated == 0 {
        return Err(Fault(-32004, "Learning item not found"));
    }
    Ok(())
}

fn set_resume(db: &Connection, profile: &str, map: &Map<String, Value>) -> Result<(), Fault> {
    check_allowed_keys(map, &["action", "id"])?;
    match map.get("id") {
        Some(Value::Null) => {
            db.execute("DELETE FROM learning_resume WHERE profile = ?1", [profile])?;
            Ok(())
        }
        Some(Value::String(id)) if valid_id(id) => {
            let exists: bool = db.query_row(
                "SELECT EXISTS (SELECT 1 FROM learning_items WHERE profile = ?1 AND item_id = ?2)",
                [profile, id.as_str()],
                |row| row.get(0),
            )?;
            if !exists {
                return Err(Fault(-32004, "Learning item not found"));
            }
            upsert_resume(db, profile, id)
        }
        _ => Err(Fault(-32602, "Expected an item ID string or null")),
    }
}

fn upsert_resume(db: &Connection, profile: &str, id: &str) -> Result<(), Fault> {
    db.execute(
        "INSERT INTO learning_resume(profile, item_id, resumed_at)
         VALUES (?1, ?2, unixepoch())
         ON CONFLICT(profile) DO UPDATE
             SET item_id = excluded.item_id, resumed_at = excluded.resumed_at",
        [profile, id],
    )?;
    Ok(())
}

fn required_id(map: &Map<String, Value>) -> Result<&str, Fault> {
    map.get("id")
        .and_then(Value::as_str)
        .filter(|id| valid_id(id))
        .ok_or(Fault(
            -32602,
            "Expected a valid learning item ID (1-64 ASCII letters, digits, dots, underscores or hyphens)",
        ))
}

fn item_row(row: &Row<'_>) -> rusqlite::Result<Value> {
    let mut item = json!({
        "id": row.get::<_, String>("item_id")?,
        "kind": row.get::<_, String>("kind")?,
        "title": row.get::<_, String>("title")?,
        "url": row.get::<_, String>("url")?,
        "collection": row.get::<_, String>("collection")?,
        "note": row.get::<_, String>("note")?,
        "completed": row.get::<_, bool>("completed")?,
        "createdAt": row.get::<_, i64>("created_at")?,
        "updatedAt": row.get::<_, i64>("updated_at")?,
    });
    if let Some(completed_at) = row.get::<_, Option<i64>>("completed_at")? {
        item["completedAt"] = completed_at.into();
    }
    if item["kind"] == "checkpoint"
        && item["collection"] == LINKED_PROBLEMS
        && let Some(slug) = item["url"].as_str().and_then(problem_slug)
    {
        item["problemSlug"] = slug.to_owned().into();
    }
    Ok(item)
}

fn item_mark_growth(item: &Value) -> usize {
    let updated_growth = MAX_I64_DECIMAL_BYTES.saturating_sub(item["updatedAt"].to_string().len());
    let completed_growth = match item.get("completedAt") {
        Some(ts) => MAX_I64_DECIMAL_BYTES.saturating_sub(ts.to_string().len()),
        None => COMPLETED_AT_FIELD_MAX_BYTES,
    };
    updated_growth + completed_growth
}

fn worst_case_response_bytes(snapshot: &Value) -> usize {
    let current = snapshot.to_string().len();
    let current_resume = snapshot["resume"].to_string().len();
    let items = snapshot["items"].as_array().map_or(&[][..], Vec::as_slice);
    let mut items_growth = 0usize;
    let mut max_resume = current_resume;
    for item in items {
        let growth = item_mark_growth(item);
        items_growth += growth;
        let max_item = item.to_string().len() + growth + RESUMED_AT_FIELD_MAX_BYTES;
        if max_item > max_resume {
            max_resume = max_item;
        }
    }
    current + items_growth + max_resume.saturating_sub(current_resume)
}

fn snapshot(db: &Connection, profile: &str) -> Result<Value, Fault> {
    let items: Vec<Value> = db
        .prepare(
            "SELECT item_id, kind, title, url, collection, note, completed,
                    created_at, updated_at, completed_at
             FROM learning_items
             WHERE profile = ?1
             ORDER BY seq ASC",
        )?
        .query_map([profile], item_row)?
        .collect::<rusqlite::Result<_>>()?;
    let resume: Option<Value> = db
        .query_row(
            "SELECT i.item_id, i.kind, i.title, i.url, i.collection, i.note, i.completed,
                    i.created_at, i.updated_at, i.completed_at, r.resumed_at
             FROM learning_resume AS r
             JOIN learning_items AS i
               ON i.profile = r.profile AND i.item_id = r.item_id
             WHERE r.profile = ?1",
            [profile],
            |row| {
                let mut item = item_row(row)?;
                item["resumedAt"] = row.get::<_, i64>("resumed_at")?.into();
                Ok(item)
            },
        )
        .optional()?;
    Ok(json!({
        "profile": profile,
        "items": items,
        "resume": resume,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::TransactionBehavior;

    const V1: &str = include_str!("../migrations/001_attempts.sql");
    const V2: &str = include_str!("../migrations/002_quests.sql");
    const V3: &str = include_str!("../migrations/003_dashboard.sql");
    const V6: &str = include_str!("../migrations/006_learning.sql");

    fn open_db(path: Option<&std::path::Path>) -> Connection {
        let db = match path {
            Some(path) => Connection::open(path).expect("open sqlite file"),
            None => Connection::open_in_memory().expect("open memory sqlite"),
        };
        db.execute_batch("PRAGMA foreign_keys = ON;")
            .expect("enable foreign keys");
        let version: i64 = db
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .expect("read user_version");
        if version == 0 {
            db.execute_batch(V1).expect("apply v1");
            db.execute_batch(V2).expect("apply v2");
            db.execute_batch(V3).expect("apply v3");
            db.execute_batch(V6).expect("apply v6");
            for profile in ["local", "alice", "bob"] {
                db.execute(
                    "INSERT INTO profiles(name, catalog) VALUES (?1, '{}')",
                    [profile],
                )
                .expect("seed profile");
            }
        }
        db
    }

    fn read_tx(db: &mut Connection, profile: &str, params: &Value) -> Result<Value, Fault> {
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Deferred)
            .expect("read tx");
        let result = handle(&tx, profile, "learning.get", params);
        if result.is_ok() {
            tx.commit().expect("commit read tx");
        }
        result
    }

    fn write_tx(db: &mut Connection, profile: &str, params: &Value) -> Result<Value, Fault> {
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .expect("write tx");
        let result = handle(&tx, profile, "learning.update", params);
        if result.is_ok() {
            tx.commit().expect("commit write tx");
        }
        result
    }

    #[test]
    fn migration_sets_user_version_6_and_starts_empty() -> Result<(), Fault> {
        let mut db = open_db(None);
        let version: i64 = db
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .expect("version");
        assert_eq!(version, 6);
        let empty = read_tx(&mut db, "local", &Value::Null)?;
        assert_eq!(
            empty,
            json!({"profile": "local", "items": [], "resume": null})
        );
        assert_eq!(read_tx(&mut db, "local", &json!({}))?, empty);
        assert_eq!(
            read_tx(&mut db, "local", &json!({"unexpected": true}))
                .expect_err("reject params on get")
                .0,
            -32602
        );
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Deferred)
            .expect("tx");
        assert_eq!(
            handle(&tx, "local", "learning.unknown", &Value::Null)
                .expect_err("unknown method")
                .0,
            -32601
        );
        Ok(())
    }

    #[test]
    fn tracked_problem_keeps_context_and_manual_progress_across_restarts() -> Result<(), Fault> {
        let temp = tempfile::tempdir().expect("temporary directory");
        let path = temp.path().join("learning.db");
        let url = "https://leetcode.com/problems/binary-search/?envType=study-plan-v2&envId=arrays";
        let params = json!({"action":"track", "url":url});
        let id = {
            let mut db = open_db(Some(&path));
            let first = write_tx(&mut db, "alice", &params)?;
            let item = &first["items"][0];
            assert_eq!(item["title"], "Binary Search");
            assert_eq!(item["collection"], "Linked problems");
            assert_eq!(item["kind"], "checkpoint");
            assert_eq!(item["url"], url);
            assert_eq!(item["completed"], false);
            assert_eq!(first["trackedId"], item["id"]);
            assert!(first["resume"].is_null());
            let id = item["id"].clone();
            write_tx(
                &mut db,
                "alice",
                &json!({"action":"mark", "id":id, "completed":true}),
            )?;
            write_tx(&mut db, "alice", &json!({"action":"resume", "id":id}))?;
            id
        };
        let mut db = open_db(Some(&path));
        let again = write_tx(
            &mut db,
            "alice",
            &json!({
                "action":"track", "url":"https://www.leetcode.com/problems/binary-search/description/#hint"
            }),
        )?;
        assert_eq!(again["trackedId"], id);
        assert_eq!(again["items"].as_array().expect("list").len(), 1);
        assert_eq!(again["items"][0]["url"], url);
        assert_eq!(again["items"][0]["completed"], true);
        assert_eq!(again["resume"]["id"], id);
        let other = write_tx(&mut db, "bob", &params)?;
        assert_ne!(other["trackedId"], id);
        assert_eq!(other["items"][0]["completed"], false);
        let undone = write_tx(
            &mut db,
            "alice",
            &json!({"action":"mark", "id":id, "completed":false}),
        )?;
        assert_eq!(undone["items"][0]["completed"], false);
        let deleted = write_tx(&mut db, "alice", &json!({"action":"remove","id":id}))?;
        assert_eq!(deleted["items"], json!([]));
        assert!(deleted["resume"].is_null());
        Ok(())
    }

    #[test]
    fn tracking_accepts_only_clean_unbundled_direct_links() -> Result<(), Fault> {
        let mut db = open_db(None);
        for url in [
            "https://invalid.example/problems/binary-search/",
            "https://leetcode.com/problems/binary-search/?code=demo",
            "https://leetcode.com/problems/binary-search/?%74oken=demo",
            "https://leetcode.com/problems/binary-search/solutions/",
            "https://leetcode.com/problems/binary--search/",
            "https://leetcode.com/problems/%2e%2e/",
            "https://leetcode.com/problems/392/",
            "https://leetcode.com/problems/is-subsequence/description/",
            "https://www.leetcode.com/problems/two-sum/",
            "https://leetcode.com/quest/",
        ] {
            assert!(
                write_tx(&mut db, "alice", &json!({"action":"track","url":url})).is_err(),
                "{url}"
            );
        }
        assert!(write_tx(&mut db, "alice", &json!({
            "action":"track","url":"https://leetcode.com/problems/binary-search/","completed":true
        })).is_err());
        assert_eq!(read_tx(&mut db, "alice", &Value::Null)?["items"], json!([]));
        Ok(())
    }

    #[test]
    fn add_mark_reverse_resume_and_persist_after_restart() -> Result<(), Fault> {
        let temp = tempfile::tempdir().expect("tempdir");
        let path = temp.path().join("learning.db");
        {
            let mut db = open_db(Some(&path));
            let added = write_tx(
                &mut db,
                "alice",
                &json!({
                    "action": "add",
                    "kind": "explore",
                    "title": "  Binary Search Template  ",
                    "url": "https://leetcode.com/explore/learn/card/binary-search/",
                    "collection": "Binary Search",
                    "note": "Review template II",
                    "resume": true
                }),
            )?;
            assert_eq!(added["profile"], "alice");
            assert_eq!(added["items"].as_array().expect("items").len(), 1);
            let first_id = added["items"][0]["id"].as_str().expect("id").to_owned();
            assert_eq!(added["items"][0]["title"], "Binary Search Template");
            assert_eq!(added["items"][0]["completed"], false);
            assert!(added["items"][0].get("completedAt").is_none());
            assert_eq!(added["resume"]["id"], first_id);
            assert!(added["resume"]["resumedAt"].is_i64());

            let with_cp = write_tx(
                &mut db,
                "alice",
                &json!({
                    "action": "add",
                    "id": "cp-arrays-1",
                    "kind": "checkpoint",
                    "title": "Arrays 101 Checkpoint",
                    "url": "https://www.leetcode.com/explore/learn/card/fun-with-arrays/",
                    "collection": "Arrays 101"
                }),
            )?;
            assert_eq!(with_cp["items"].as_array().expect("items").len(), 2);

            let with_discuss = write_tx(
                &mut db,
                "alice",
                &json!({
                    "action": "add",
                    "id": "disc-sliding",
                    "kind": "discuss",
                    "title": "Sliding Window Study Guide",
                    "url": "https://leetcode.com/discuss/study-guide/1490172/guide?orderBy=most_votes#overview",
                    "note": "Revisit shrink invariant"
                }),
            )?;
            assert_eq!(with_discuss["items"].as_array().expect("items").len(), 3);

            // Manual checkpoint completion is reversible.
            let marked = write_tx(
                &mut db,
                "alice",
                &json!({"action": "mark", "id": "cp-arrays-1", "completed": true}),
            )?;
            assert_eq!(marked["items"][1]["completed"], true);
            assert!(marked["items"][1]["completedAt"].is_i64());
            let unmarked = write_tx(
                &mut db,
                "alice",
                &json!({"action": "mark", "id": "cp-arrays-1", "completed": false}),
            )?;
            assert_eq!(unmarked["items"][1]["completed"], false);
            assert!(unmarked["items"][1].get("completedAt").is_none());

            // Set resume to checkpoint and mark completed again before restart.
            write_tx(
                &mut db,
                "alice",
                &json!({"action": "mark", "id": "cp-arrays-1", "completed": true}),
            )?;
            let resumed = write_tx(
                &mut db,
                "alice",
                &json!({"action": "resume", "id": "cp-arrays-1"}),
            )?;
            assert_eq!(resumed["resume"]["id"], "cp-arrays-1");
            assert_eq!(resumed["resume"]["completed"], true);
        }

        // Reopen from disk to confirm offline persistence and resume after restart.
        let mut reopened = open_db(Some(&path));
        let restored = read_tx(&mut reopened, "alice", &Value::Null)?;
        assert_eq!(restored["profile"], "alice");
        assert_eq!(restored["items"].as_array().expect("items").len(), 3);
        assert_eq!(restored["resume"]["id"], "cp-arrays-1");
        assert_eq!(restored["resume"]["completed"], true);
        Ok(())
    }

    #[test]
    fn removing_resumed_item_or_setting_null_clears_resume() -> Result<(), Fault> {
        let mut db = open_db(None);
        write_tx(
            &mut db,
            "alice",
            &json!({
                "action": "add",
                "id": "cp-1",
                "kind": "checkpoint",
                "title": "Arrays Checkpoint",
                "url": "https://www.leetcode.com/explore/learn/card/fun-with-arrays/",
                "resume": true
            }),
        )?;
        write_tx(
            &mut db,
            "alice",
            &json!({
                "action": "add",
                "id": "disc-1",
                "kind": "discuss",
                "title": "Sliding Window Guide",
                "url": "https://leetcode.com/discuss/study-guide/1490172/guide"
            }),
        )?;
        let after_remove = write_tx(&mut db, "alice", &json!({"action": "remove", "id": "cp-1"}))?;
        assert_eq!(after_remove["items"].as_array().expect("items").len(), 1);
        assert!(after_remove["resume"].is_null());

        let set_again = write_tx(
            &mut db,
            "alice",
            &json!({"action": "resume", "id": "disc-1"}),
        )?;
        assert_eq!(set_again["resume"]["id"], "disc-1");
        let cleared = write_tx(&mut db, "alice", &json!({"action": "resume", "id": null}))?;
        assert!(cleared["resume"].is_null());
        Ok(())
    }

    #[test]
    fn profiles_are_strictly_isolated() -> Result<(), Fault> {
        let mut db = open_db(None);
        write_tx(
            &mut db,
            "alice",
            &json!({
                "action": "add",
                "id": "shared-id",
                "kind": "checkpoint",
                "title": "Alice Checkpoint",
                "url": "https://leetcode.com/explore/learn/card/graph/",
                "resume": true
            }),
        )?;
        let bob_empty = read_tx(&mut db, "bob", &Value::Null)?;
        assert_eq!(bob_empty["items"], json!([]));
        assert!(bob_empty["resume"].is_null());

        // Bob cannot mark, resume, or remove Alice's item.
        for payload in [
            json!({"action": "mark", "id": "shared-id", "completed": true}),
            json!({"action": "resume", "id": "shared-id"}),
            json!({"action": "remove", "id": "shared-id"}),
        ] {
            assert_eq!(
                write_tx(&mut db, "bob", &payload)
                    .expect_err("cross-profile access denied")
                    .0,
                -32004
            );
        }

        // Bob can reuse the same item ID independently without colliding with Alice.
        let bob_added = write_tx(
            &mut db,
            "bob",
            &json!({
                "action": "add",
                "id": "shared-id",
                "kind": "discuss",
                "title": "Bob Bookmark",
                "url": "https://www.leetcode.com/discuss/general-discussion/1/hello"
            }),
        )?;
        assert_eq!(bob_added["items"][0]["title"], "Bob Bookmark");
        assert!(bob_added["resume"].is_null());

        let alice = read_tx(&mut db, "alice", &Value::Null)?;
        assert_eq!(alice["items"][0]["title"], "Alice Checkpoint");
        assert_eq!(alice["resume"]["id"], "shared-id");
        Ok(())
    }

    #[test]
    fn rejects_untrusted_malformed_and_tokenized_urls() {
        let mut db = open_db(None);
        let long_url = format!("https://leetcode.com/explore/{}", "a".repeat(2040));
        for bad in [
            "",
            "http://leetcode.com/explore/",
            "http://www.leetcode.com/explore/",
            "HTTPS://leetcode.com/explore/",
            "https://LeetCode.com/explore/",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "https://evil.example/explore/",
            "https://leetcode.com.evil.example/explore/",
            "https://sub.leetcode.com/explore/",
            "https://leetcode.com:443/explore/",
            "https://leetcode.com:8443/explore/",
            "https://user@leetcode.com/explore/",
            "https://user:pass@leetcode.com/explore/",
            "https://leetcode.com@evil.example/explore/",
            "https://leetcode.com\\@evil.example/explore/",
            "https://leetcode.com",
            "https://leetcode.com?tab=1",
            "https://leetcode.com/explore/../accounts/",
            "https://leetcode.com/explore/%2e%2e/accounts/",
            "https://leetcode.com/explore/./card",
            "https://leetcode.com/explore//card",
            "https://leetcode.com/explore/card%2fother",
            "https://leetcode.com/explore/card%5cother",
            "https://leetcode.com/explore/card%ZZ",
            "https://leetcode.com/explore/card%00",
            "https://leetcode.com/explore/card with space",
            "https://leetcode.com/explore/card\n",
            "https://leetcode.com/explore/card?",
            "https://leetcode.com/explore/card#",
            "https://leetcode.com/explore/card?a=1&&b=2",
            "https://leetcode.com/explore/card#a#b",
            "https://leetcode.com/explore/card?token=abc",
            "https://leetcode.com/explore/card?access_token=abc",
            "https://leetcode.com/explore/card?id_token=abc",
            "https://leetcode.com/explore/card?LEETCODE_SESSION=xyz",
            "https://leetcode.com/explore/card?csrftoken=xyz",
            "https://leetcode.com/explore/card?auth=xyz",
            "https://leetcode.com/explore/card?api_key=xyz",
            "https://leetcode.com/explore/card?secret=xyz",
            "https://leetcode.com/explore/card?password=xyz",
            "https://leetcode.com/explore/card?code=oauth123",
            "https://leetcode.com/explore/card#access_token=abc",
            "https://leetcode.com/explore/card#token=abc",
            "https://leetcode.com/explore/card?x=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.sig1234",
            long_url.as_str(),
        ] {
            let err = write_tx(
                &mut db,
                "local",
                &json!({
                    "action": "add",
                    "kind": "explore",
                    "title": "Test",
                    "url": bad
                }),
            )
            .expect_err(&format!("must reject URL {bad:?}"));
            assert_eq!(err.0, -32602, "wrong error code for {bad:?}");
        }
        let state = read_tx(&mut db, "local", &Value::Null).expect("read empty");
        assert_eq!(state["items"], json!([]));
    }

    #[test]
    fn rejects_unsafe_text_invalid_fields_duplicates_and_overflow() -> Result<(), Fault> {
        let mut db = open_db(None);
        let url = "https://leetcode.com/explore/learn/card/heap/";
        let too_long_title = "x".repeat(MAX_TITLE_CHARS + 1);
        let too_long_note = "y".repeat(MAX_NOTE_CHARS + 1);
        let too_long_collection = "z".repeat(MAX_COLLECTION_CHARS + 1);
        for bad in [
            json!({"action": "add", "kind": "unknown", "title": "Ok", "url": url}),
            json!({"action": "add", "kind": "explore", "title": "   ", "url": url}),
            json!({"action": "add", "kind": "explore", "title": "bad\nline", "url": url}),
            json!({"action": "add", "kind": "explore", "title": "bad\x1b[31m", "url": url}),
            json!({"action": "add", "kind": "explore", "title": "bidi\u{202E}txt", "url": url}),
            json!({"action": "add", "kind": "explore", "title": too_long_title, "url": url}),
            json!({"action": "add", "kind": "explore", "title": "Ok", "url": url, "collection": too_long_collection}),
            json!({"action": "add", "kind": "explore", "title": "Ok", "url": url, "note": too_long_note}),
            json!({"action": "add", "kind": "explore", "title": "Ok", "url": url, "note": "line1\nline2"}),
            json!({"action": "add", "kind": "explore", "title": "Ok", "url": url, "id": "bad id!"}),
            json!({"action": "add", "kind": "explore", "title": "Ok", "url": url, "extra": 1}),
            json!({"action": "mark", "id": "x", "completed": "true"}),
            json!({"action": "resume"}),
            json!({"action": "unknown"}),
        ] {
            assert_eq!(
                write_tx(&mut db, "local", &bad)
                    .expect_err(&format!("must reject {bad}"))
                    .0,
                -32602
            );
        }

        // Duplicate ID rejected without mutating existing item.
        write_tx(
            &mut db,
            "local",
            &json!({"action": "add", "id": "dup", "kind": "explore", "title": "First", "url": url}),
        )?;
        assert_eq!(
            write_tx(
                &mut db,
                "local",
                &json!({"action": "add", "id": "dup", "kind": "explore", "title": "Second", "url": url}),
            )
            .expect_err("duplicate id")
            .0,
            -32602
        );
        assert_eq!(
            read_tx(&mut db, "local", &Value::Null)?["items"][0]["title"],
            "First"
        );

        // Enforce per-profile item cap.
        for i in 1..MAX_ITEMS_PER_PROFILE {
            write_tx(
                &mut db,
                "local",
                &json!({
                    "action": "add",
                    "id": format!("item-{i}"),
                    "kind": "checkpoint",
                    "title": format!("Item {i}"),
                    "url": url
                }),
            )?;
        }
        assert_eq!(
            write_tx(
                &mut db,
                "local",
                &json!({"action": "add", "id": "over-cap", "kind": "checkpoint", "title": "Over", "url": url}),
            )
            .expect_err("cap exceeded")
            .0,
            -32602
        );
        Ok(())
    }

    #[test]
    fn schema_checks_and_auto_id_avoid_collisions() -> Result<(), Fault> {
        let mut db = open_db(None);
        // Database CHECK rejects untrusted URLs even on direct SQL writes.
        assert!(
            db.execute(
                "INSERT INTO learning_items(profile, item_id, kind, title, url)
                 VALUES ('local', 'bad', 'explore', 'Bad', 'https://evil.example/explore/')",
                [],
            )
            .is_err()
        );
        // Pre-occupy explore-1, then verify auto-generated ID skips past it.
        let url = "https://leetcode.com/explore/learn/card/binary-search/";
        write_tx(
            &mut db,
            "local",
            &json!({"action": "add", "id": "explore-1", "kind": "explore", "title": "Manual", "url": url}),
        )?;
        let auto = write_tx(
            &mut db,
            "local",
            &json!({"action": "add", "kind": "explore", "title": "Auto", "url": url}),
        )?;
        assert_eq!(auto["items"].as_array().expect("items").len(), 2);
        assert_ne!(auto["items"][1]["id"], "explore-1");
        Ok(())
    }

    #[test]
    fn near_limit_additions_reserve_room_for_resume_and_mark() -> Result<(), Fault> {
        let temp = tempfile::tempdir().expect("tempdir");
        let path = temp.path().join("near-limit.db");
        let last_id;
        {
            let mut db = open_db(Some(&path));
            let long_note = "n".repeat(MAX_NOTE_CHARS);
            let long_collection = "c".repeat(MAX_COLLECTION_CHARS);
            let long_title = "t".repeat(MAX_TITLE_CHARS);
            let mut accepted = 0usize;
            let mut rejected = false;
            for i in 0..MAX_ITEMS_PER_PROFILE {
                let id = format!("big-{i:03}");
                let url = format!(
                    "https://leetcode.com/explore/learn/card/placeholder-{i:03}/?context={}",
                    "p".repeat(1900)
                );
                match write_tx(
                    &mut db,
                    "local",
                    &json!({
                        "action": "add",
                        "id": id,
                        "kind": "checkpoint",
                        "title": long_title,
                        "url": url,
                        "collection": long_collection,
                        "note": long_note
                    }),
                ) {
                    Ok(snapshot) => {
                        assert!(snapshot.to_string().len() <= MAX_RESPONSE_BYTES);
                        accepted += 1;
                    }
                    Err(err) => {
                        assert_eq!(err.0, -32602);
                        rejected = true;
                        break;
                    }
                }
            }
            assert!(accepted > 100, "expected many large items before cap");
            assert!(rejected, "expected addition near 512 KiB to hit size limit");
            last_id = format!("big-{:03}", accepted - 1);

            // Resuming the largest accepted entry must succeed and fit inside 512 KiB.
            let resumed = write_tx(
                &mut db,
                "local",
                &json!({"action": "resume", "id": last_id}),
            )?;
            assert!(resumed.to_string().len() <= MAX_RESPONSE_BYTES);
            assert_eq!(resumed["resume"]["id"], last_id);
            assert_eq!(resumed["resume"]["title"], long_title);
            assert!(resumed["resume"]["resumedAt"].is_i64());

            // Marking every accepted entry completed must also succeed within 512 KiB.
            for i in 0..accepted {
                let marked = write_tx(
                    &mut db,
                    "local",
                    &json!({
                        "action": "mark",
                        "id": format!("big-{i:03}"),
                        "completed": true
                    }),
                )?;
                assert!(marked.to_string().len() <= MAX_RESPONSE_BYTES);
            }
        }

        let mut reopened = open_db(Some(&path));
        let restored = read_tx(&mut reopened, "local", &Value::Null)?;
        assert!(restored.to_string().len() <= MAX_RESPONSE_BYTES);
        assert_eq!(restored["resume"]["id"], last_id);
        assert_eq!(restored["resume"]["completed"], true);
        Ok(())
    }

    fn seed_legacy_near_limit(
        db: &mut Connection,
        big_title: &str,
        big_url: &str,
    ) -> Result<(), Fault> {
        let long_note = "n".repeat(MAX_NOTE_CHARS);
        let long_collection = "c".repeat(MAX_COLLECTION_CHARS);
        // Seed rows directly as a pre-fix DB could have accepted right up to 512 KiB
        // with resume = null.
        let mut count = 0usize;
        loop {
            let id = format!("legacy-big-{count:03}");
            let url = if count == 0 {
                big_url.to_owned()
            } else {
                format!(
                    "https://leetcode.com/explore/learn/card/legacy-{count:03}/?context={}",
                    "u".repeat(1900)
                )
            };
            db.execute(
                "INSERT INTO learning_items(
                     profile, item_id, kind, title, url, collection, note, completed
                 ) VALUES ('local', ?1, 'checkpoint', ?2, ?3, ?4, ?5, 0)",
                params![id, big_title, url, long_collection, long_note],
            )?;
            let len = read_tx(db, "local", &Value::Null)?.to_string().len();
            if len > MAX_RESPONSE_BYTES {
                db.execute(
                    "DELETE FROM learning_items WHERE profile = 'local' AND item_id = ?1",
                    [&id],
                )?;
                break;
            }
            count += 1;
        }
        // Pad the legacy snapshot within 1 KiB of 512 KiB so repeating big-000 exceeds 512 KiB.
        let current_len = read_tx(db, "local", &Value::Null)?.to_string().len();
        let gap = MAX_RESPONSE_BYTES.saturating_sub(current_len);
        if gap > 512 {
            let pad_url = format!(
                "https://leetcode.com/explore/?pad={}",
                "p".repeat((gap - 300).min(1900))
            );
            db.execute(
                "INSERT INTO learning_items(
                     profile, item_id, kind, title, url, collection, note, completed
                 ) VALUES ('local', 'legacy-pad', 'explore', 'Pad', ?1, '', '', 0)",
                [pad_url],
            )?;
        }
        Ok(())
    }

    #[test]
    fn existing_near_limit_db_can_resume_mark_and_remove_without_breaking_api() -> Result<(), Fault>
    {
        let temp = tempfile::tempdir().expect("tempdir");
        let path = temp.path().join("legacy-near-limit.db");
        let big_id = "legacy-big-000";
        let big_title = "T".repeat(MAX_TITLE_CHARS);
        let big_url = format!(
            "https://leetcode.com/explore/learn/card/legacy-000/?context={}",
            "u".repeat(1900)
        );
        {
            let mut db = open_db(Some(&path));
            seed_legacy_near_limit(&mut db, &big_title, &big_url)?;
            let before_len = read_tx(&mut db, "local", &Value::Null)?.to_string().len();
            assert!(before_len <= MAX_RESPONSE_BYTES);
            assert!(
                MAX_RESPONSE_BYTES - before_len < 1024,
                "expected legacy DB within 1 KiB of limit, gap was {}",
                MAX_RESPONSE_BYTES - before_len
            );

            // Adding a new entry is still blocked until headroom is available.
            assert_eq!(
                write_tx(
                    &mut db,
                    "local",
                    &json!({
                        "action": "add",
                        "id": "too-tight",
                        "kind": "explore",
                        "title": "New",
                        "url": "https://leetcode.com/explore/"
                    }),
                )
                .expect_err("add must require headroom")
                .0,
                -32602
            );

            // Resuming an already-accepted large entry must succeed and keep the full resume API.
            let resumed = write_tx(&mut db, "local", &json!({"action": "resume", "id": big_id}))?;
            assert_eq!(resumed["resume"]["id"], big_id);
            assert_eq!(resumed["resume"]["title"], big_title);
            assert_eq!(resumed["resume"]["url"], big_url);
            assert_eq!(resumed["resume"]["kind"], "checkpoint");
            assert_eq!(resumed["resume"]["completed"], false);
            assert!(resumed["resume"]["resumedAt"].is_i64());

            // Marking the resumed entry completed also succeeds.
            let marked = write_tx(
                &mut db,
                "local",
                &json!({"action": "mark", "id": big_id, "completed": true}),
            )?;
            assert_eq!(marked["resume"]["completed"], true);
            assert!(marked["resume"]["completedAt"].is_i64());
        }

        // Persisted resume survives restart and removing the entry succeeds cleanly.
        let mut reopened = open_db(Some(&path));
        let restored = read_tx(&mut reopened, "local", &Value::Null)?;
        assert_eq!(restored["resume"]["id"], big_id);
        assert_eq!(restored["resume"]["completed"], true);

        let removed = write_tx(
            &mut reopened,
            "local",
            &json!({"action": "remove", "id": big_id}),
        )?;
        assert!(removed["resume"].is_null());
        Ok(())
    }
}
