//! Timed mock interviews and local virtual contests.
//!
//! Sessions run strictly against bundled offline fixtures and derive local
//! virtual scores from in-window judged submissions. Official `LeetCode` ratings
//! are never affected, and links or submissions are never triggered automatically.

use std::collections::{HashMap, HashSet};

use rusqlite::{Connection, OptionalExtension, params};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{Fault, PROBLEMS, brief, fixture};

const CONTEST_URL: &str = "https://leetcode.com/contest/";
const DEFAULT_INTERVIEW_SECS: i64 = 45 * 60;
const DEFAULT_CONTEST_SECS: i64 = 90 * 60;
const MIN_DURATION_SECS: i64 = 60;
const MAX_DURATION_SECS: i64 = 4 * 60 * 60;
const WRONG_PENALTY_SECS: i64 = 5 * 60;
const HISTORY_LIMIT: i64 = 50;
const MAX_TITLE_LEN: usize = 128;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct StartParams {
    kind: Option<String>,
    title: Option<String>,
    contest_title: Option<String>,
    replay_session_id: Option<i64>,
    duration_seconds: Option<i64>,
    problems: Option<Vec<String>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct FinishParams {
    session_id: Option<i64>,
}

struct SessionRow {
    id: i64,
    kind: String,
    title: String,
    contest_title: Option<String>,
    replay_of_id: Option<i64>,
    duration_secs: i64,
    started_at: i64,
    ends_at: i64,
    start_attempt_seq: i64,
    finished_at: Option<i64>,
    end_attempt_seq: Option<i64>,
    finish_reason: Option<String>,
}

struct ProblemSlot {
    position: i64,
    problem_id: i64,
    slug: String,
}

#[derive(Default)]
struct ProblemTally {
    solved_at: Option<i64>,
    wrong_before_ac: i64,
    judged_count: i64,
    pending_count: i64,
}

struct StartSpec {
    kind: String,
    title: String,
    contest_title: Option<String>,
    replay_of_id: Option<i64>,
    duration_secs: i64,
    problem_ids: Vec<i64>,
}

/// Dispatch `sessions.get` (inside a read transaction) or `sessions.start` /
/// `sessions.finish` (inside an immediate write transaction).
pub(crate) fn handle(
    db: &Connection,
    profile: &str,
    method: &str,
    params: &Value,
) -> Result<Value, Fault> {
    let now: i64 = db.query_row("SELECT unixepoch()", [], |row| row.get(0))?;
    handle_at(db, profile, method, params, now)
}

fn handle_at(
    db: &Connection,
    profile: &str,
    method: &str,
    params: &Value,
    now: i64,
) -> Result<Value, Fault> {
    match method {
        "sessions.get" => {
            validate_empty_params(params)?;
            read_snapshot(db, profile, now)
        }
        "sessions.start" => {
            start_session(db, profile, params, now)?;
            read_snapshot(db, profile, now)
        }
        "sessions.finish" => {
            finish_session(db, profile, params, now)?;
            read_snapshot(db, profile, now)
        }
        _ => Err(Fault(-32601, "Method not found")),
    }
}

fn validate_empty_params(params: &Value) -> Result<(), Fault> {
    match params {
        Value::Null => Ok(()),
        Value::Object(map) if map.is_empty() => Ok(()),
        _ => Err(Fault(-32602, "Unexpected parameters for sessions.get")),
    }
}

fn parse_text(raw: Option<String>, field: &'static str) -> Result<Option<String>, Fault> {
    let Some(text) = raw else {
        return Ok(None);
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.len() > MAX_TITLE_LEN || trimmed.chars().any(char::is_control) {
        return Err(Fault(-32602, field));
    }
    Ok(Some(trimmed.to_owned()))
}

fn problem_points(difficulty: &str) -> i64 {
    match difficulty {
        "Medium" => 4,
        "Hard" => 6,
        _ => 3,
    }
}

fn available_problems() -> Vec<Value> {
    PROBLEMS
        .iter()
        .map(|problem| {
            let mut info = brief(problem);
            let difficulty = problem["difficulty"].as_str().unwrap_or("Easy");
            info["points"] = problem_points(difficulty).into();
            info
        })
        .collect()
}

fn max_attempt_seq(db: &Connection, profile: &str) -> Result<i64, Fault> {
    let seq: i64 = db.query_row(
        "SELECT COALESCE(MAX(seq), 0) FROM attempts
         WHERE profile = ?1 AND provider = 'fixture'",
        [profile],
        |row| row.get(0),
    )?;
    Ok(seq)
}

fn finalize_expired(db: &Connection, profile: &str, now: i64) -> Result<(), Fault> {
    db.execute(
        "UPDATE practice_sessions
         SET finished_at = ends_at, finish_reason = 'expired'
         WHERE profile = ?1 AND finished_at IS NULL AND ends_at <= ?2",
        params![profile, now],
    )?;
    Ok(())
}

fn resolve_problem_ids(slugs: &[String]) -> Result<Vec<i64>, Fault> {
    if slugs.is_empty() {
        return Err(Fault(-32602, "Choose at least one fixture problem"));
    }
    let mut seen = HashSet::with_capacity(slugs.len());
    let mut ids = Vec::with_capacity(slugs.len());
    for slug in slugs {
        let Some(problem) = fixture(slug) else {
            return Err(Fault(-32004, "Unknown fixture problem"));
        };
        if !seen.insert(slug.as_str()) {
            return Err(Fault(-32602, "Duplicate problem in session set"));
        }
        let id = problem["id"]
            .as_i64()
            .ok_or(Fault(-32603, "Invalid bundled fixture ID"))?;
        ids.push(id);
    }
    Ok(ids)
}

fn load_replay_source(
    db: &Connection,
    profile: &str,
    session_id: i64,
) -> Result<(SessionRow, Vec<i64>), Fault> {
    if session_id <= 0 {
        return Err(Fault(-32602, "Invalid replaySessionId"));
    }
    let row = db
        .query_row(
            "SELECT id, kind, title, contest_title, replay_of_id, duration_secs,
                    started_at, ends_at, start_attempt_seq, finished_at,
                    end_attempt_seq, finish_reason
             FROM practice_sessions
             WHERE profile = ?1 AND id = ?2",
            params![profile, session_id],
            row_to_session,
        )
        .optional()?
        .ok_or(Fault(-32004, "Unknown session to replay"))?;
    let mut stmt = db.prepare(
        "SELECT problem_id FROM practice_session_problems
         WHERE session_id = ?1 ORDER BY position ASC",
    )?;
    let problem_ids: Vec<i64> = stmt
        .query_map([row.id], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    if problem_ids.is_empty() {
        return Err(Fault(-32010, "Stored session has no problems"));
    }
    Ok((row, problem_ids))
}

fn build_start_spec(db: &Connection, profile: &str, params: &Value) -> Result<StartSpec, Fault> {
    if !params.is_object() {
        return Err(Fault(-32602, "Expected a parameter object"));
    }
    let parsed: StartParams = serde_json::from_value(params.clone())
        .map_err(|_| Fault(-32602, "Invalid parameters for sessions.start"))?;

    let replay = match parsed.replay_session_id {
        Some(id) => Some(load_replay_source(db, profile, id)?),
        None => None,
    };

    let kind = match (parsed.kind, &replay) {
        (Some(kind), _) if matches!(kind.as_str(), "interview" | "contest") => kind,
        (None, Some((source, _))) => source.kind.clone(),
        (Some(_), _) | (None, None) => return Err(Fault(-32602, "Choose interview or contest")),
    };

    let duration_secs = match (parsed.duration_seconds, &replay) {
        (Some(secs), _) if (MIN_DURATION_SECS..=MAX_DURATION_SECS).contains(&secs) => secs,
        (Some(_), _) => {
            return Err(Fault(
                -32602,
                "Duration must be between 60 and 14400 seconds",
            ));
        }
        (None, Some((source, _))) => source.duration_secs,
        (None, None) => {
            if kind == "interview" {
                DEFAULT_INTERVIEW_SECS
            } else {
                DEFAULT_CONTEST_SECS
            }
        }
    };

    let problem_ids = match (parsed.problems, &replay) {
        (Some(slugs), _) => resolve_problem_ids(&slugs)?,
        (None, Some((_, ids))) => {
            if ids
                .iter()
                .any(|id| !PROBLEMS.iter().any(|problem| problem["id"] == *id))
            {
                return Err(Fault(
                    -32602,
                    "This session contains an archived problem. Choose a new problem set",
                ));
            }
            ids.clone()
        }
        (None, None) => return Err(Fault(-32602, "Choose at least one fixture problem")),
    };

    let explicit_title = parse_text(parsed.title, "Title must be 1 to 128 printable characters")?;
    let explicit_contest_title = parse_text(
        parsed.contest_title,
        "Contest title must be 1 to 128 printable characters",
    )?;
    if kind != "contest" && explicit_contest_title.is_some() {
        return Err(Fault(
            -32602,
            "Contest title applies only to virtual contests",
        ));
    }

    let contest_title = if kind == "contest" {
        explicit_contest_title.or_else(|| {
            replay
                .as_ref()
                .and_then(|(source, _)| source.contest_title.clone())
        })
    } else {
        None
    };

    let title = explicit_title
        .or_else(|| contest_title.clone())
        .or_else(|| replay.as_ref().map(|(source, _)| source.title.clone()))
        .unwrap_or_else(|| {
            if kind == "interview" {
                "Mock Interview".to_owned()
            } else {
                "Virtual Contest".to_owned()
            }
        });

    let replay_of_id = replay.map(|(source, _)| source.id);

    Ok(StartSpec {
        kind,
        title,
        contest_title,
        replay_of_id,
        duration_secs,
        problem_ids,
    })
}

fn start_session(db: &Connection, profile: &str, params: &Value, now: i64) -> Result<(), Fault> {
    finalize_expired(db, profile, now)?;

    let has_active: bool = db.query_row(
        "SELECT EXISTS (
             SELECT 1 FROM practice_sessions
             WHERE profile = ?1 AND finished_at IS NULL
         )",
        [profile],
        |row| row.get(0),
    )?;
    if has_active {
        return Err(Fault(
            -32011,
            "A timed session is already active. Finish it before starting another.",
        ));
    }

    let spec = build_start_spec(db, profile, params)?;
    let ends_at = now
        .checked_add(spec.duration_secs)
        .ok_or(Fault(-32602, "Session duration overflows timestamp"))?;
    let start_seq = max_attempt_seq(db, profile)?;

    db.execute(
        "INSERT INTO practice_sessions(
             profile, provider, kind, title, contest_title, replay_of_id,
             duration_secs, started_at, ends_at, start_attempt_seq
         ) VALUES (?1, 'fixture', ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        params![
            profile,
            spec.kind,
            spec.title,
            spec.contest_title,
            spec.replay_of_id,
            spec.duration_secs,
            now,
            ends_at,
            start_seq,
        ],
    )?;
    let session_id = db.last_insert_rowid();

    for (index, problem_id) in spec.problem_ids.iter().enumerate() {
        let position =
            i64::try_from(index).map_err(|_| Fault(-32603, "Invalid problem position"))?;
        db.execute(
            "INSERT INTO practice_session_problems(session_id, position, provider, problem_id)
             VALUES (?1, ?2, 'fixture', ?3)",
            params![session_id, position, problem_id],
        )?;
    }
    Ok(())
}

fn finish_session(db: &Connection, profile: &str, params: &Value, now: i64) -> Result<(), Fault> {
    let expected_id = match params {
        Value::Null => None,
        Value::Object(_) => {
            let parsed: FinishParams = serde_json::from_value(params.clone())
                .map_err(|_| Fault(-32602, "Invalid parameters for sessions.finish"))?;
            if parsed.session_id.is_some_and(|id| id <= 0) {
                return Err(Fault(-32602, "Invalid sessionId"));
            }
            parsed.session_id
        }
        _ => return Err(Fault(-32602, "Invalid parameters for sessions.finish")),
    };

    let open = db
        .query_row(
            "SELECT id, started_at, ends_at, start_attempt_seq FROM practice_sessions
             WHERE profile = ?1 AND finished_at IS NULL",
            [profile],
            |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, i64>(2)?,
                    row.get::<_, i64>(3)?,
                ))
            },
        )
        .optional()?
        .ok_or(Fault(-32004, "No active session to finish"))?;

    let (session_id, started_at, ends_at, start_attempt_seq) = open;
    if expected_id.is_some_and(|id| id != session_id) {
        return Err(Fault(-32011, "Active session ID does not match"));
    }

    if now >= ends_at {
        db.execute(
            "UPDATE practice_sessions
             SET finished_at = ends_at, finish_reason = 'expired', end_attempt_seq = NULL
             WHERE id = ?1 AND profile = ?2 AND finished_at IS NULL",
            params![session_id, profile],
        )?;
    } else {
        let finished_at = now.max(started_at);
        let end_seq = max_attempt_seq(db, profile)?.max(start_attempt_seq);
        db.execute(
            "UPDATE practice_sessions
             SET finished_at = ?3, finish_reason = 'finished', end_attempt_seq = ?4
             WHERE id = ?1 AND profile = ?2 AND finished_at IS NULL",
            params![session_id, profile, finished_at, end_seq],
        )?;
    }
    Ok(())
}

fn row_to_session(row: &rusqlite::Row<'_>) -> rusqlite::Result<SessionRow> {
    Ok(SessionRow {
        id: row.get("id")?,
        kind: row.get("kind")?,
        title: row.get("title")?,
        contest_title: row.get("contest_title")?,
        replay_of_id: row.get("replay_of_id")?,
        duration_secs: row.get("duration_secs")?,
        started_at: row.get("started_at")?,
        ends_at: row.get("ends_at")?,
        start_attempt_seq: row.get("start_attempt_seq")?,
        finished_at: row.get("finished_at")?,
        end_attempt_seq: row.get("end_attempt_seq")?,
        finish_reason: row.get("finish_reason")?,
    })
}

fn load_session_problems(db: &Connection, session_id: i64) -> Result<Vec<ProblemSlot>, Fault> {
    let mut stmt = db.prepare_cached(
        "SELECT sp.position, sp.problem_id, p.slug
         FROM practice_session_problems AS sp
         JOIN problems AS p USING(provider, problem_id)
         WHERE sp.session_id = ?1 AND sp.provider = 'fixture'
         ORDER BY sp.position ASC",
    )?;
    let rows = stmt
        .query_map([session_id], |row| {
            Ok(ProblemSlot {
                position: row.get(0)?,
                problem_id: row.get(1)?,
                slug: row.get(2)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

// CROSS JOIN drives from the small session problem list into
// `attempts_by_profile_started` instead of scanning `attempts_by_profile`
// across all later attempts for every expired session.
const SESSION_TALLIES_SQL: &str = "\
SELECT a.problem_id, a.started_at,
       CASE
           WHEN a.state IN ('pending', 'started') THEN 0
           WHEN a.verdict = 'accepted' THEN 1
           ELSE 2
       END
FROM practice_session_problems AS sp
CROSS JOIN attempts AS a
  ON a.profile = ?2
 AND a.provider = 'fixture'
 AND a.problem_id = sp.problem_id
WHERE sp.session_id = ?1
  AND sp.provider = 'fixture'
  AND a.operation = 'submit'
  AND a.started_at IS NOT NULL
  AND a.started_at >= ?3
  AND a.started_at < ?4
  AND a.seq > ?5
  AND (
      (?6 IS NOT NULL AND a.seq <= ?6)
      OR (?6 IS NULL AND (?7 IS NULL OR a.started_at <= ?7))
  )
  AND (
      a.state IN ('pending', 'started')
      OR a.verdict IN ('accepted', 'wrong_answer', 'compile_error', 'runtime_error')
  )
ORDER BY a.seq ASC";

fn load_session_tallies(
    db: &Connection,
    profile: &str,
    session: &SessionRow,
) -> Result<HashMap<i64, ProblemTally>, Fault> {
    let mut stmt = db.prepare_cached(SESSION_TALLIES_SQL)?;
    let mut tallies: HashMap<i64, ProblemTally> = HashMap::new();
    let mut rows = stmt.query(params![
        session.id,
        profile,
        session.started_at,
        session.ends_at,
        session.start_attempt_seq,
        session.end_attempt_seq,
        session.finished_at,
    ])?;
    while let Some(row) = rows.next()? {
        let problem_id: i64 = row.get(0)?;
        let started_at: i64 = row.get(1)?;
        let kind: i64 = row.get(2)?;
        let tally = tallies.entry(problem_id).or_default();
        match kind {
            0 => tally.pending_count += 1,
            1 => {
                tally.judged_count += 1;
                if tally.solved_at.is_none() {
                    tally.solved_at = Some(started_at);
                }
            }
            _ => {
                tally.judged_count += 1;
                if tally.solved_at.is_none() {
                    tally.wrong_before_ac += 1;
                }
            }
        }
    }
    Ok(tallies)
}

struct SessionTiming {
    is_active: bool,
    state: &'static str,
    finished_at: Option<i64>,
    elapsed_secs: i64,
    remaining_secs: i64,
    ended_early: bool,
}

struct ProblemOutcome {
    points: Option<i64>,
    solved: bool,
    solve_elapsed: Option<i64>,
    wrong_before_ac: i64,
    judged_count: i64,
    pending_count: i64,
    json: Value,
}

fn session_timing(session: &SessionRow, now: i64) -> SessionTiming {
    if session.finish_reason.as_deref() == Some("finished") {
        let done_at = session.finished_at.unwrap_or(session.started_at);
        let elapsed = done_at
            .saturating_sub(session.started_at)
            .clamp(0, session.duration_secs);
        SessionTiming {
            is_active: false,
            state: "finished",
            finished_at: Some(done_at),
            elapsed_secs: elapsed,
            remaining_secs: 0,
            ended_early: true,
        }
    } else if session.finish_reason.as_deref() == Some("expired") || now >= session.ends_at {
        SessionTiming {
            is_active: false,
            state: "expired",
            finished_at: Some(session.ends_at),
            elapsed_secs: session.duration_secs,
            remaining_secs: 0,
            ended_early: false,
        }
    } else {
        SessionTiming {
            is_active: true,
            state: "active",
            finished_at: None,
            elapsed_secs: now
                .saturating_sub(session.started_at)
                .clamp(0, session.duration_secs),
            remaining_secs: session
                .ends_at
                .saturating_sub(now)
                .clamp(0, session.duration_secs),
            ended_early: false,
        }
    }
}

fn score_problem(
    slot: &ProblemSlot,
    session_started_at: i64,
    tally: Option<&ProblemTally>,
) -> Result<ProblemOutcome, Fault> {
    let problem = fixture(&slot.slug);
    let mut entry = problem
        .map(brief)
        .or_else(|| crate::catalog::archived(slot.problem_id, &slot.slug))
        .ok_or(Fault(-32010, "Invalid saved exercise"))?;
    // The registry retains identity but not the old difficulty. Preserve
    // recorded solves and times without inventing a score for retired tasks.
    let points = problem
        .and_then(|p| p["difficulty"].as_str())
        .map(problem_points);

    let solved_at = tally.and_then(|t| t.solved_at);
    let wrong_before_ac = tally.map_or(0, |t| t.wrong_before_ac);
    let judged_count = tally.map_or(0, |t| t.judged_count);
    let pending_count = tally.map_or(0, |t| t.pending_count);

    let solved = solved_at.is_some();
    let earned_points = points.map(|value| if solved { value } else { 0 });
    let solve_elapsed = solved_at.map(|ts| (ts - session_started_at).max(0));
    let penalty_secs = if solved {
        wrong_before_ac * WRONG_PENALTY_SECS
    } else {
        0
    };

    entry["position"] = (slot.position + 1).into();
    entry["points"] = points.into();
    entry["earnedPoints"] = earned_points.into();
    entry["solved"] = solved.into();
    entry["solvedAt"] = solved_at.into();
    entry["solveElapsedSeconds"] = solve_elapsed.into();
    entry["wrongAttempts"] = wrong_before_ac.into();
    entry["penaltySeconds"] = penalty_secs.into();
    entry["submissions"] = judged_count.into();
    entry["pendingSubmissions"] = pending_count.into();

    Ok(ProblemOutcome {
        points,
        solved,
        solve_elapsed,
        wrong_before_ac,
        judged_count,
        pending_count,
        json: entry,
    })
}

fn render_session(
    db: &Connection,
    profile: &str,
    session: &SessionRow,
    now: i64,
) -> Result<(bool, Value), Fault> {
    let timing = session_timing(session, now);
    let slots = load_session_problems(db, session.id)?;
    let tallies = load_session_tallies(db, profile, session)?;

    let mut problems_json = Vec::with_capacity(slots.len());
    let mut solved_count: i64 = 0;
    let mut total_points: i64 = 0;
    let mut max_points = Some(0i64);
    let mut solved_wrong_attempts: i64 = 0;
    let mut max_solve_elapsed: Option<i64> = None;
    let mut total_submissions: i64 = 0;
    let mut total_pending: i64 = 0;

    for slot in &slots {
        let outcome = score_problem(slot, session.started_at, tallies.get(&slot.problem_id))?;
        max_points = max_points
            .zip(outcome.points)
            .map(|(sum, points)| sum + points);
        total_submissions += outcome.judged_count;
        total_pending += outcome.pending_count;
        if outcome.solved {
            solved_count += 1;
            total_points += outcome.points.unwrap_or_default();
            solved_wrong_attempts += outcome.wrong_before_ac;
            if let Some(elapsed) = outcome.solve_elapsed {
                max_solve_elapsed =
                    Some(max_solve_elapsed.map_or(elapsed, |prev| prev.max(elapsed)));
            }
        }
        problems_json.push(outcome.json);
    }

    let total_penalty_secs = solved_wrong_attempts * WRONG_PENALTY_SECS;
    let finish_time_secs = max_solve_elapsed.map(|elapsed| elapsed + total_penalty_secs);

    let rendered = json!({
        "id": session.id,
        "kind": session.kind,
        "title": session.title,
        "contestTitle": session.contest_title,
        "replayOfId": session.replay_of_id,
        "provider": "fixture",
        "localOnly": true,
        "officialRatingAffected": false,
        "state": timing.state,
        "startedAt": session.started_at,
        "endsAt": session.ends_at,
        "finishedAt": timing.finished_at,
        "durationSeconds": session.duration_secs,
        "elapsedSeconds": timing.elapsed_secs,
        "remainingSeconds": timing.remaining_secs,
        "endedEarly": timing.ended_early,
        "score": {
            "localOnly": true,
            "officialRatingAffected": false,
            "solvedCount": solved_count,
            "totalProblems": slots.len(),
            "points": max_points.map(|_| total_points),
            "maxPoints": max_points,
            "wrongAttempts": solved_wrong_attempts,
            "penaltySeconds": total_penalty_secs,
            "finishTimeSeconds": finish_time_secs,
            "submissions": total_submissions,
            "pendingSubmissions": total_pending,
        },
        "problems": problems_json,
    });
    Ok((timing.is_active, rendered))
}

fn load_active_session(
    db: &Connection,
    profile: &str,
    now: i64,
) -> Result<Option<SessionRow>, Fault> {
    let row = db
        .query_row(
            "SELECT id, kind, title, contest_title, replay_of_id, duration_secs,
                    started_at, ends_at, start_attempt_seq, finished_at,
                    end_attempt_seq, finish_reason
             FROM practice_sessions
             WHERE profile = ?1 AND finished_at IS NULL AND ends_at > ?2",
            params![profile, now],
            row_to_session,
        )
        .optional()?;
    Ok(row)
}

fn read_snapshot(db: &Connection, profile: &str, now: i64) -> Result<Value, Fault> {
    let active_row = load_active_session(db, profile, now)?;
    let (active_id, active) = match active_row.as_ref() {
        Some(row) => {
            let (is_active, rendered) = render_session(db, profile, row, now)?;
            debug_assert!(is_active);
            (Some(row.id), rendered)
        }
        None => (None, Value::Null),
    };

    let mut stmt = db.prepare(
        "SELECT id, kind, title, contest_title, replay_of_id, duration_secs,
                started_at, ends_at, start_attempt_seq, finished_at,
                end_attempt_seq, finish_reason
         FROM practice_sessions
         WHERE profile = ?1
           AND (?2 IS NULL OR id != ?2)
         ORDER BY started_at DESC, id DESC
         LIMIT ?3",
    )?;
    let rows = stmt
        .query_map(params![profile, active_id, HISTORY_LIMIT], row_to_session)?
        .collect::<rusqlite::Result<Vec<_>>>()?;

    let mut history = Vec::with_capacity(rows.len());
    for row in &rows {
        let (is_active, rendered) = render_session(db, profile, row, now)?;
        debug_assert!(!is_active);
        if !is_active {
            history.push(rendered);
        }
    }

    Ok(json!({
        "profile": profile,
        "provider": "fixture",
        "localOnly": true,
        "officialRatingAffected": false,
        "contestUrl": CONTEST_URL,
        "refreshedAt": now,
        "availableProblems": available_problems(),
        "active": active,
        "history": history,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    const V1: &str = include_str!("../migrations/001_attempts.sql");
    const V2: &str = include_str!("../migrations/002_quests.sql");
    const V3: &str = include_str!("../migrations/003_dashboard.sql");
    const V4: &str = include_str!("../migrations/004_collections.sql");
    const V5: &str = include_str!("../migrations/005_sessions.sql");

    fn init_db(db: &Connection) {
        db.execute_batch("PRAGMA foreign_keys = ON;")
            .expect("foreign keys");
        db.execute_batch(V1).expect("v1");
        db.execute_batch(V2).expect("v2");
        for problem in PROBLEMS.iter() {
            db.execute(
                "INSERT INTO problems(provider, problem_id, slug) VALUES ('fixture', ?1, ?2)",
                params![problem["id"].as_i64(), problem["slug"].as_str()],
            )
            .expect("seed problem");
        }
        db.execute_batch("DROP TABLE local_attempts;")
            .expect("drop legacy");
        db.execute_batch(V3).expect("v3");
        db.execute_batch(V4).expect("v4");
        db.execute_batch(V5).expect("v5");
        add_profile(db, "local");
    }

    fn add_profile(db: &Connection, profile: &str) {
        db.execute(
            "INSERT INTO profiles(name, catalog) VALUES (?1, '{}') ON CONFLICT(name) DO NOTHING",
            [profile],
        )
        .expect("profile");
    }

    struct AttemptRow<'a> {
        profile: &'a str,
        attempt_id: &'a str,
        operation: &'a str,
        slug: &'a str,
        started_at: Option<i64>,
        updated_at: i64,
        state: &'a str,
        verdict: Option<&'a str>,
    }

    fn insert_attempt(db: &Connection, row: &AttemptRow<'_>) {
        db.execute(
            "INSERT INTO attempts(
                 profile, provider, problem_id, attempt_id, operation, language,
                 started_at, updated_at, state, verdict
             )
             SELECT ?1, 'fixture', problem_id, ?2, ?3, 'rust', ?5, ?6, ?7, ?8
             FROM problems WHERE provider = 'fixture' AND slug = ?4",
            params![
                row.profile,
                row.attempt_id,
                row.operation,
                row.slug,
                row.started_at,
                row.updated_at,
                row.state,
                row.verdict,
            ],
        )
        .expect("insert attempt");
    }

    fn submit_judged(
        db: &Connection,
        profile: &str,
        id: &str,
        slug: &str,
        started_at: i64,
        verdict: &str,
    ) {
        insert_attempt(
            db,
            &AttemptRow {
                profile,
                attempt_id: id,
                operation: "submit",
                slug,
                started_at: Some(started_at),
                updated_at: started_at + 1,
                state: "finished",
                verdict: Some(verdict),
            },
        );
    }

    fn submit_pending(db: &Connection, profile: &str, id: &str, slug: &str, started_at: i64) {
        insert_attempt(
            db,
            &AttemptRow {
                profile,
                attempt_id: id,
                operation: "submit",
                slug,
                started_at: Some(started_at),
                updated_at: started_at,
                state: "pending",
                verdict: None,
            },
        );
    }

    fn finish_attempt(
        db: &Connection,
        profile: &str,
        attempt_id: &str,
        verdict: &str,
        updated_at: i64,
    ) {
        db.execute(
            "UPDATE attempts
             SET state = 'finished', verdict = ?3, updated_at = ?4
             WHERE profile = ?1 AND provider = 'fixture' AND attempt_id = ?2",
            params![profile, attempt_id, verdict, updated_at],
        )
        .expect("finish attempt");
    }

    #[test]
    fn migration_005_upgrades_v4_and_ignores_historical_null_started_at() -> Result<(), Fault> {
        let db = Connection::open_in_memory()?;
        db.execute_batch("PRAGMA foreign_keys = ON;")?;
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
        add_profile(&db, "local");
        db.execute_batch(V4)?;
        db.execute_batch(
            "INSERT INTO attempts(profile, provider, problem_id, attempt_id, operation,
                                  language, updated_at, state, verdict)
             VALUES ('local', 'fixture', 1, 'hist-1', 'submit', 'rust', 1000, 'finished', 'accepted');",
        )?;
        db.execute_batch(V5)?;

        let version: i64 = db.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        assert_eq!(version, 5);

        let started = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "interview",
                "durationSeconds": 1800,
                "problems": ["two-sum", "group-anagrams"]
            }),
            1_000,
        )?;
        assert_eq!(started["profile"], "local");
        assert_eq!(started["provider"], "fixture");
        assert_eq!(started["localOnly"], true);
        assert_eq!(started["officialRatingAffected"], false);
        assert_eq!(started["contestUrl"], CONTEST_URL);
        assert_eq!(
            started["availableProblems"].as_array().expect("list").len(),
            PROBLEMS.len()
        );
        assert_eq!(started["active"]["score"]["solvedCount"], 0);
        assert_eq!(started["active"]["score"]["points"], 0);
        assert_eq!(started["active"]["score"]["maxPoints"], 7);
        assert_eq!(started["history"], json!([]));
        Ok(())
    }

    #[test]
    fn session_persists_and_resumes_across_restarts() -> Result<(), Fault> {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("sessions.db");
        let session_id;
        {
            let db = Connection::open(&path)?;
            init_db(&db);
            let started = handle_at(
                &db,
                "local",
                "sessions.start",
                &json!({
                    "kind": "interview",
                    "title": "Evening Mock",
                    "durationSeconds": 2700,
                    "problems": ["two-sum", "valid-parentheses"]
                }),
                10_000,
            )?;
            session_id = started["active"]["id"].as_i64().expect("session id");
            submit_judged(&db, "local", "a1", "two-sum", 10_120, "accepted");
        }

        // Reopen database after simulated restart.
        {
            let db = Connection::open(&path)?;
            db.execute_batch("PRAGMA foreign_keys = ON;")?;
            let resumed = handle_at(&db, "local", "sessions.get", &Value::Null, 10_300)?;
            let active = &resumed["active"];
            assert_eq!(active["id"], session_id);
            assert_eq!(active["title"], "Evening Mock");
            assert_eq!(active["state"], "active");
            assert_eq!(active["elapsedSeconds"], 300);
            assert_eq!(active["remainingSeconds"], 2400);
            assert_eq!(active["score"]["solvedCount"], 1);
            assert_eq!(active["score"]["points"], 3);
            assert_eq!(active["score"]["finishTimeSeconds"], 120);

            let finished = handle_at(
                &db,
                "local",
                "sessions.finish",
                &json!({"sessionId": session_id}),
                10_400,
            )?;
            assert!(finished["active"].is_null());
            assert_eq!(finished["history"].as_array().expect("history").len(), 1);
            assert_eq!(finished["history"][0]["state"], "finished");
            assert_eq!(finished["history"][0]["endedEarly"], true);
            assert_eq!(finished["history"][0]["elapsedSeconds"], 400);
        }

        // Reopen again and confirm finished history survived.
        let db = Connection::open(&path)?;
        let reloaded = handle_at(&db, "local", "sessions.get", &json!({}), 15_000)?;
        assert!(reloaded["active"].is_null());
        assert_eq!(reloaded["history"][0]["id"], session_id);
        assert_eq!(reloaded["history"][0]["score"]["solvedCount"], 1);
        Ok(())
    }

    #[test]
    fn scoring_deduplicates_solves_ignores_non_judged_and_counts_late_verdicts() -> Result<(), Fault>
    {
        let db = Connection::open_in_memory()?;
        init_db(&db);
        handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "contest",
                "contestTitle": "Weekly Contest 400",
                "durationSeconds": 600,
                "problems": ["two-sum", "group-anagrams", "valid-anagram"]
            }),
            5_000,
        )?;

        // Example run, infrastructure failures, and out-of-set problems do not count.
        insert_attempt(
            &db,
            &AttemptRow {
                profile: "local",
                attempt_id: "run-1",
                operation: "run",
                slug: "two-sum",
                started_at: Some(5_010),
                updated_at: 5_011,
                state: "finished",
                verdict: Some("accepted"),
            },
        );
        for (idx, verdict) in [
            "cancelled",
            "timeout",
            "interrupted",
            "unavailable",
            "invalid_input",
        ]
        .iter()
        .enumerate()
        {
            submit_judged(
                &db,
                "local",
                &format!("infra-{idx}"),
                "two-sum",
                5_020,
                verdict,
            );
        }
        submit_judged(
            &db,
            "local",
            "outside",
            "contains-duplicate",
            5_025,
            "accepted",
        );

        // Q1: 1 wrong answer, accepted at +100s, then duplicate AC and compile_error after AC.
        submit_judged(&db, "local", "q1-wa", "two-sum", 5_050, "wrong_answer");
        submit_judged(&db, "local", "q1-ac1", "two-sum", 5_100, "accepted");
        submit_judged(&db, "local", "q1-ac2", "two-sum", 5_200, "accepted");
        submit_judged(&db, "local", "q1-after", "two-sum", 5_250, "compile_error");

        // Q3: unsolved with 2 wrong answers -> must not add to finish-time penalty.
        submit_judged(
            &db,
            "local",
            "q3-wa1",
            "valid-anagram",
            5_300,
            "wrong_answer",
        );
        submit_judged(
            &db,
            "local",
            "q3-wa2",
            "valid-anagram",
            5_320,
            "runtime_error",
        );

        // Q2: submitted inside window at +599s (ends_at - 1), verdict arrives AFTER expiry.
        submit_pending(&db, "local", "q2-late", "group-anagrams", 5_599);

        let before = handle_at(&db, "local", "sessions.get", &Value::Null, 5_605)?;
        assert!(before["active"].is_null());
        let entry = &before["history"][0];
        assert_eq!(entry["state"], "expired");
        assert_eq!(entry["score"]["solvedCount"], 1);
        assert_eq!(entry["score"]["points"], 3);
        assert_eq!(entry["score"]["pendingSubmissions"], 1);
        assert_eq!(entry["score"]["penaltySeconds"], 300);
        assert_eq!(entry["score"]["finishTimeSeconds"], 400);

        finish_attempt(&db, "local", "q2-late", "accepted", 5_640);
        let after = handle_at(&db, "local", "sessions.get", &Value::Null, 5_645)?;
        let entry = &after["history"][0];
        assert_eq!(entry["score"]["solvedCount"], 2);
        assert_eq!(entry["score"]["points"], 7);
        assert_eq!(entry["score"]["maxPoints"], 10);
        assert_eq!(entry["score"]["pendingSubmissions"], 0);
        assert_eq!(entry["score"]["wrongAttempts"], 1);
        assert_eq!(entry["score"]["penaltySeconds"], 300);
        assert_eq!(entry["score"]["finishTimeSeconds"], 599 + 300);
        assert_eq!(entry["problems"][0]["solveElapsedSeconds"], 100);
        assert_eq!(entry["problems"][1]["solveElapsedSeconds"], 599);
        assert_eq!(entry["problems"][2]["solved"], false);
        assert_eq!(entry["problems"][2]["wrongAttempts"], 2);
        assert_eq!(entry["problems"][2]["penaltySeconds"], 0);
        Ok(())
    }

    #[test]
    fn same_second_and_exact_window_boundaries_are_precise() -> Result<(), Fault> {
        let db = Connection::open_in_memory()?;
        init_db(&db);

        // Pre-session submission in the exact same second T=2000 must be excluded.
        submit_judged(&db, "local", "pre-same-sec", "two-sum", 2_000, "accepted");
        let s1 = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "interview",
                "durationSeconds": 60,
                "problems": ["two-sum", "contains-duplicate", "valid-anagram"]
            }),
            2_000,
        )?;
        assert_eq!(s1["active"]["score"]["solvedCount"], 0);

        // In-session submission in the same start second T=2000 must be included.
        submit_judged(
            &db,
            "local",
            "in-same-start",
            "contains-duplicate",
            2_000,
            "accepted",
        );
        // Submitted before early finish in the same second T=2030 (verdict later).
        submit_pending(&db, "local", "before-finish", "valid-anagram", 2_030);
        handle_at(&db, "local", "sessions.finish", &Value::Null, 2_030)?;
        // Submitted after early finish in the same second T=2030 must be excluded.
        submit_judged(&db, "local", "after-finish", "two-sum", 2_030, "accepted");
        finish_attempt(&db, "local", "before-finish", "accepted", 2_050);

        // Back-to-back session 2 starting in the same second T=2030.
        handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "interview",
                "durationSeconds": 60,
                "problems": ["two-sum", "valid-parentheses"]
            }),
            2_030,
        )?;
        submit_judged(
            &db,
            "local",
            "at-end-minus-1",
            "valid-parentheses",
            2_089,
            "accepted",
        );
        submit_judged(&db, "local", "at-exact-end", "two-sum", 2_090, "accepted");

        let snap = handle_at(&db, "local", "sessions.get", &Value::Null, 2_090)?;
        assert!(snap["active"].is_null());
        let history = snap["history"].as_array().expect("history");
        assert_eq!(history.len(), 2);

        // Session 2: only valid-parentheses at ends_at - 1 (2089) counts.
        assert_eq!(history[0]["score"]["solvedCount"], 1);
        assert_eq!(history[0]["problems"][0]["solved"], false);
        assert_eq!(history[0]["problems"][1]["solved"], true);

        // Session 1: contains-duplicate (2000) and valid-anagram (2030 pre-finish) count.
        assert_eq!(history[1]["score"]["solvedCount"], 2);
        assert_eq!(history[1]["problems"][0]["solved"], false);
        assert_eq!(history[1]["problems"][1]["solved"], true);
        assert_eq!(history[1]["problems"][2]["solved"], true);
        Ok(())
    }

    #[test]
    fn prevents_overlap_supports_read_only_get_and_allows_start_after_expiry() -> Result<(), Fault>
    {
        let db = Connection::open_in_memory()?;
        init_db(&db);

        let started = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "interview",
                "durationSeconds": 120,
                "problems": ["two-sum"]
            }),
            3_000,
        )?;
        let id = started["active"]["id"].as_i64().expect("id");

        // Overlapping start is rejected.
        let overlap = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "contest",
                "durationSeconds": 120,
                "problems": ["two-sum"]
            }),
            3_050,
        )
        .expect_err("overlap rejected");
        assert_eq!(overlap.0, -32011);

        // Mismatched sessionId on finish is rejected.
        let mismatch = handle_at(
            &db,
            "local",
            "sessions.finish",
            &json!({"sessionId": id + 99}),
            3_050,
        )
        .expect_err("mismatch rejected");
        assert_eq!(mismatch.0, -32011);

        // Read-only sessions.get works even when the session has expired (no writes!).
        db.execute_batch("PRAGMA query_only = ON;")?;
        let expired_view = handle_at(&db, "local", "sessions.get", &Value::Null, 3_120)?;
        assert!(expired_view["active"].is_null());
        assert_eq!(expired_view["history"][0]["state"], "expired");
        assert_eq!(expired_view["history"][0]["finishedAt"], 3_120);
        assert_eq!(expired_view["history"][0]["endedEarly"], false);
        db.execute_batch("PRAGMA query_only = OFF;")?;

        // Starting a new session after expiry finalizes the expired one and succeeds.
        let next = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "contest",
                "durationSeconds": 120,
                "problems": ["valid-parentheses"]
            }),
            3_120,
        )?;
        assert_eq!(next["active"]["kind"], "contest");
        assert_eq!(next["history"].as_array().expect("history").len(), 1);
        assert_eq!(next["history"][0]["id"], id);
        assert_eq!(next["history"][0]["state"], "expired");

        // Calling finish after expiry finalizes cleanly as expired.
        let expired_finish = handle_at(&db, "local", "sessions.finish", &Value::Null, 3_300)?;
        assert!(expired_finish["active"].is_null());
        assert_eq!(expired_finish["history"][0]["state"], "expired");
        assert_eq!(expired_finish["history"][0]["finishedAt"], 3_240);
        assert_eq!(expired_finish["history"][0]["endedEarly"], false);

        // Finishing when no session is open fails cleanly.
        let none = handle_at(&db, "local", "sessions.finish", &Value::Null, 3_305)
            .expect_err("no active session");
        assert_eq!(none.0, -32004);
        Ok(())
    }

    #[test]
    fn profile_isolation_and_local_replay_of_past_contest() -> Result<(), Fault> {
        let db = Connection::open_in_memory()?;
        init_db(&db);
        add_profile(&db, "alice");
        add_profile(&db, "bob");

        let started = handle_at(
            &db,
            "alice",
            "sessions.start",
            &json!({
                "kind": "contest",
                "contestTitle": "Weekly Contest 401",
                "durationSeconds": 3600,
                "problems": ["two-sum", "group-anagrams"]
            }),
            8_000,
        )?;
        let alice_id = started["active"]["id"].as_i64().expect("alice id");
        assert_eq!(started["active"]["title"], "Weekly Contest 401");
        assert_eq!(started["active"]["contestTitle"], "Weekly Contest 401");

        // Bob's accepted submission never credits Alice's session, and Bob sees no session.
        submit_judged(&db, "bob", "bob-ac", "two-sum", 8_010, "accepted");
        let bob_view = handle_at(&db, "bob", "sessions.get", &Value::Null, 8_020)?;
        assert!(bob_view["active"].is_null());
        assert_eq!(bob_view["history"], json!([]));
        assert_eq!(
            handle_at(&db, "bob", "sessions.finish", &Value::Null, 8_020)
                .expect_err("bob cannot finish alice")
                .0,
            -32004
        );
        assert_eq!(
            handle_at(
                &db,
                "bob",
                "sessions.start",
                &json!({"replaySessionId": alice_id}),
                8_020,
            )
            .expect_err("bob cannot replay alice")
            .0,
            -32004
        );

        let alice_view = handle_at(&db, "alice", "sessions.finish", &Value::Null, 8_100)?;
        assert_eq!(alice_view["history"][0]["score"]["solvedCount"], 0);

        // Alice replays her own past contest locally.
        let replay = handle_at(
            &db,
            "alice",
            "sessions.start",
            &json!({"replaySessionId": alice_id}),
            9_000,
        )?;
        let active = &replay["active"];
        assert_eq!(active["kind"], "contest");
        assert_eq!(active["title"], "Weekly Contest 401");
        assert_eq!(active["contestTitle"], "Weekly Contest 401");
        assert_eq!(active["replayOfId"], alice_id);
        assert_eq!(active["durationSeconds"], 3600);
        assert_eq!(active["problems"][0]["slug"], "two-sum");
        assert_eq!(active["problems"][1]["slug"], "group-anagrams");
        Ok(())
    }

    #[test]
    fn rejects_invalid_methods_and_parameters() {
        let db = Connection::open_in_memory().expect("db");
        init_db(&db);

        assert_eq!(
            handle_at(&db, "local", "sessions.delete", &Value::Null, 1_000)
                .expect_err("unknown method")
                .0,
            -32601
        );
        assert_eq!(
            handle_at(&db, "local", "sessions.get", &json!({"extra": 1}), 1_000)
                .expect_err("extra get param")
                .0,
            -32602
        );
        for (params, expected_code) in [
            (json!({"kind": "other", "problems": ["two-sum"]}), -32602),
            (json!({"kind": "interview", "problems": []}), -32602),
            (
                json!({"kind": "interview", "problems": ["two-sum", "two-sum"]}),
                -32602,
            ),
            (
                json!({"kind": "interview", "problems": ["missing-problem"]}),
                -32004,
            ),
            (
                json!({"kind": "interview", "durationSeconds": 30, "problems": ["two-sum"]}),
                -32602,
            ),
            (
                json!({"kind": "interview", "durationSeconds": 20000, "problems": ["two-sum"]}),
                -32602,
            ),
            (
                json!({"kind": "interview", "contestTitle": "Weekly 1", "problems": ["two-sum"]}),
                -32602,
            ),
            (
                json!({"kind": "interview", "title": "bad\nline", "problems": ["two-sum"]}),
                -32602,
            ),
            (
                json!({"kind": "interview", "problems": ["two-sum"], "unknown": true}),
                -32602,
            ),
        ] {
            let err = handle_at(&db, "local", "sessions.start", &params, 1_000)
                .expect_err("invalid start");
            assert_eq!(err.0, expected_code, "params: {params}");
        }
    }

    #[test]
    fn clock_step_backwards_before_early_finish_keeps_in_session_submissions_and_cutoffs()
    -> Result<(), Fault> {
        let db = Connection::open_in_memory()?;
        init_db(&db);

        let started = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "contest",
                "title": "Backwards Clock Contest",
                "durationSeconds": 1800,
                "problems": ["two-sum", "group-anagrams", "valid-anagram", "contains-duplicate"]
            }),
            10_000,
        )?;
        let session_id = started["active"]["id"].as_i64().expect("session id");

        // Accepted and pending submissions inside the original [10_000, 11_800) window.
        submit_judged(&db, "local", "s1-ac", "two-sum", 10_200, "accepted");
        submit_pending(&db, "local", "s1-late", "group-anagrams", 10_250);
        // Outside original window (at ends_at) must remain excluded even if seq <= end_attempt_seq.
        submit_judged(
            &db,
            "local",
            "s1-after-window",
            "contains-duplicate",
            11_800,
            "accepted",
        );

        let active_view = handle_at(&db, "local", "sessions.get", &Value::Null, 10_260)?;
        assert_eq!(active_view["active"]["score"]["solvedCount"], 1);
        assert_eq!(active_view["active"]["score"]["pendingSubmissions"], 1);

        // Clock steps backwards before early finish (10_050 < 10_200).
        let finished = handle_at(
            &db,
            "local",
            "sessions.finish",
            &json!({"sessionId": session_id}),
            10_050,
        )?;
        assert!(finished["active"].is_null());
        assert_eq!(finished["history"][0]["state"], "finished");
        assert_eq!(finished["history"][0]["endedEarly"], true);
        assert_eq!(finished["history"][0]["finishedAt"], 10_050);
        assert_eq!(finished["history"][0]["score"]["solvedCount"], 1);
        assert_eq!(finished["history"][0]["score"]["pendingSubmissions"], 1);

        // Post-finish submissions (same second as finished_at and later inside original window)
        // must be excluded by end_attempt_seq.
        submit_judged(
            &db,
            "local",
            "s1-post-same-sec",
            "valid-anagram",
            10_050,
            "accepted",
        );
        submit_judged(
            &db,
            "local",
            "s1-post-later",
            "contains-duplicate",
            10_100,
            "accepted",
        );

        // Late verdict for in-session pending attempt must still count.
        finish_attempt(&db, "local", "s1-late", "accepted", 10_300);

        let after = handle_at(&db, "local", "sessions.get", &Value::Null, 10_350)?;
        let entry = &after["history"][0];
        assert_eq!(entry["id"], session_id);
        assert_eq!(entry["score"]["solvedCount"], 2);
        assert_eq!(entry["score"]["points"], 7);
        assert_eq!(entry["score"]["pendingSubmissions"], 0);
        assert_eq!(entry["problems"][0]["solved"], true);
        assert_eq!(entry["problems"][0]["solveElapsedSeconds"], 200);
        assert_eq!(entry["problems"][1]["solved"], true);
        assert_eq!(entry["problems"][1]["solveElapsedSeconds"], 250);
        assert_eq!(entry["problems"][2]["solved"], false);
        assert_eq!(entry["problems"][3]["solved"], false);
        Ok(())
    }

    #[test]
    fn clock_step_before_start_clamps_finish_and_isolates_back_to_back_session() -> Result<(), Fault>
    {
        let db = Connection::open_in_memory()?;
        init_db(&db);

        // Clock steps backwards before started_at (19_500 < 20_000 -> finished_at clamped to 20_000).
        let first = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "interview",
                "durationSeconds": 1800,
                "problems": ["two-sum", "valid-anagram"]
            }),
            20_000,
        )?;
        let first_id = first["active"]["id"].as_i64().expect("first id");
        submit_judged(&db, "local", "s2-ac", "two-sum", 20_300, "accepted");
        handle_at(
            &db,
            "local",
            "sessions.finish",
            &json!({"sessionId": first_id}),
            19_500,
        )?;
        submit_judged(
            &db,
            "local",
            "s2-post-same-sec",
            "valid-anagram",
            20_000,
            "accepted",
        );

        // Start a back-to-back session at the same clamped timestamp 20_000 whose window
        // overlaps s2-ac (20_300): sequence cutoffs must isolate both sessions.
        let followup = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "interview",
                "durationSeconds": 1800,
                "problems": ["two-sum", "valid-anagram"]
            }),
            20_000,
        )?;
        let followup_id = followup["active"]["id"].as_i64().expect("followup id");
        submit_judged(
            &db,
            "local",
            "s3-same-sec",
            "valid-anagram",
            20_000,
            "accepted",
        );

        let snap = handle_at(&db, "local", "sessions.get", &Value::Null, 20_010)?;
        assert_eq!(snap["active"]["id"], followup_id);
        assert_eq!(snap["active"]["score"]["solvedCount"], 1);
        assert_eq!(snap["active"]["problems"][0]["solved"], false);
        assert_eq!(snap["active"]["problems"][1]["solved"], true);

        let prior = &snap["history"][0];
        assert_eq!(prior["id"], first_id);
        assert_eq!(prior["finishedAt"], 20_000);
        assert_eq!(prior["score"]["solvedCount"], 1);
        assert_eq!(prior["problems"][0]["solved"], true);
        assert_eq!(prior["problems"][1]["solved"], false);
        Ok(())
    }

    #[test]
    fn active_session_stays_visible_behind_51_later_dated_finished_sessions() -> Result<(), Fault> {
        let db = Connection::open_in_memory()?;
        init_db(&db);

        let mut finished_ids = Vec::new();
        for idx in 0..51_i64 {
            let start_ts = 50_000 + idx * 200;
            let started = handle_at(
                &db,
                "local",
                "sessions.start",
                &json!({
                    "kind": "interview",
                    "title": format!("Finished {idx}"),
                    "durationSeconds": 120,
                    "problems": ["two-sum"]
                }),
                start_ts,
            )?;
            let id = started["active"]["id"].as_i64().expect("finished id");
            handle_at(
                &db,
                "local",
                "sessions.finish",
                &json!({"sessionId": id}),
                start_ts + 50,
            )?;
            finished_ids.push(id);
        }

        // Start a still-active session with an earlier timestamp than all 51 finished rows.
        let started_active = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "contest",
                "title": "Earlier Active",
                "durationSeconds": 1800,
                "problems": ["two-sum", "group-anagrams"]
            }),
            10_000,
        )?;
        let active_id = started_active["active"]["id"].as_i64().expect("active id");
        submit_judged(&db, "local", "active-ac", "two-sum", 10_100, "accepted");

        db.execute_batch("PRAGMA query_only = ON;")?;
        let snap = handle_at(&db, "local", "sessions.get", &Value::Null, 10_200)?;
        db.execute_batch("PRAGMA query_only = OFF;")?;

        assert_eq!(snap["active"]["id"], active_id);
        assert_eq!(snap["active"]["title"], "Earlier Active");
        assert_eq!(snap["active"]["state"], "active");
        assert_eq!(snap["active"]["score"]["solvedCount"], 1);

        let history = snap["history"].as_array().expect("history");
        assert_eq!(history.len(), 50);
        // Most recent 50 finished sessions in chronological order (index 50 down to 1).
        for (pos, item) in history.iter().enumerate() {
            let expected_id = finished_ids[50 - pos];
            assert_eq!(item["id"], expected_id);
            assert_ne!(item["id"], active_id);
        }

        // Overlap rejection still applies to this active session, including replay starts.
        let overlap = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({"replaySessionId": finished_ids[0]}),
            10_250,
        )
        .expect_err("overlap rejected");
        assert_eq!(overlap.0, -32011);

        // Finishing it clears active and keeps the 50 latest chronological finished rows.
        let finished = handle_at(
            &db,
            "local",
            "sessions.finish",
            &json!({"sessionId": active_id}),
            10_300,
        )?;
        assert!(finished["active"].is_null());
        assert_eq!(finished["history"].as_array().expect("history").len(), 50);
        assert_eq!(finished["history"][0]["id"], finished_ids[50]);

        // Replaying a buried finished session beyond the 50-item history window still works.
        let replay = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({"replaySessionId": finished_ids[0]}),
            10_400,
        )?;
        assert_eq!(replay["active"]["replayOfId"], finished_ids[0]);
        assert_eq!(replay["active"]["title"], "Finished 0");
        assert_eq!(replay["history"].as_array().expect("history").len(), 50);
        Ok(())
    }

    #[test]
    fn unfinalized_expired_session_appears_in_chronological_history_within_limit()
    -> Result<(), Fault> {
        let db = Connection::open_in_memory()?;
        init_db(&db);

        let mut earlier_ids = Vec::new();
        for idx in 0..25_i64 {
            let start_ts = 1_000 + idx * 100;
            let started = handle_at(
                &db,
                "local",
                "sessions.start",
                &json!({
                    "kind": "interview",
                    "durationSeconds": 60,
                    "problems": ["two-sum"]
                }),
                start_ts,
            )?;
            let id = started["active"]["id"].as_i64().expect("earlier id");
            handle_at(
                &db,
                "local",
                "sessions.finish",
                &json!({"sessionId": id}),
                start_ts + 30,
            )?;
            earlier_ids.push(id);
        }

        let mut later_ids = Vec::new();
        for idx in 0..25_i64 {
            let start_ts = 20_000 + idx * 100;
            let started = handle_at(
                &db,
                "local",
                "sessions.start",
                &json!({
                    "kind": "interview",
                    "durationSeconds": 60,
                    "problems": ["two-sum"]
                }),
                start_ts,
            )?;
            let id = started["active"]["id"].as_i64().expect("later id");
            handle_at(
                &db,
                "local",
                "sessions.finish",
                &json!({"sessionId": id}),
                start_ts + 30,
            )?;
            later_ids.push(id);
        }

        // Open a session dated in the middle of history (started_at = 10_000, ends_at = 10_060).
        let mid_started = handle_at(
            &db,
            "local",
            "sessions.start",
            &json!({
                "kind": "interview",
                "title": "Mid Window",
                "durationSeconds": 60,
                "problems": ["two-sum"]
            }),
            10_000,
        )?;
        let mid_id = mid_started["active"]["id"].as_i64().expect("mid id");

        // While active, it is in `active` and all 50 finished rows fill `history`.
        let active_snap = handle_at(&db, "local", "sessions.get", &Value::Null, 10_030)?;
        assert_eq!(active_snap["active"]["id"], mid_id);
        assert_eq!(
            active_snap["history"].as_array().expect("history").len(),
            50
        );

        // Once expired (read-only sessions.get), it appears in chronological history at index 25.
        db.execute_batch("PRAGMA query_only = ON;")?;
        let expired_snap = handle_at(&db, "local", "sessions.get", &Value::Null, 10_100)?;
        db.execute_batch("PRAGMA query_only = OFF;")?;

        assert!(expired_snap["active"].is_null());
        let history = expired_snap["history"].as_array().expect("history");
        assert_eq!(history.len(), 50);
        for (pos, item) in history.iter().take(25).enumerate() {
            assert_eq!(item["id"], later_ids[24 - pos]);
        }
        assert_eq!(history[25]["id"], mid_id);
        assert_eq!(history[25]["state"], "expired");
        assert_eq!(history[25]["finishedAt"], 10_060);
        assert_eq!(history[25]["endedEarly"], false);
        for (pos, item) in history.iter().skip(26).enumerate() {
            assert_eq!(item["id"], earlier_ids[24 - pos]);
        }
        Ok(())
    }

    fn seed_session_batch_attempts(
        tx: &rusqlite::Transaction<'_>,
        profile: &str,
        idx: i64,
        start_ts: i64,
        attempt_counter: &mut i64,
    ) -> Result<(), rusqlite::Error> {
        let mut ins = tx.prepare_cached(
            "INSERT INTO attempts(
                 profile, provider, problem_id, attempt_id, operation, language,
                 started_at, updated_at, state, verdict
             ) VALUES (?1, 'fixture', ?2, ?3, ?4, 'rust', ?5, ?6, ?7, ?8)",
        )?;

        // 200 submits on problem 1 (two-sum): 1..=3 WAs, first AC at +120s, then post-AC traffic.
        let wrong_count = (idx % 3) + 1;
        for w in 0..wrong_count {
            *attempt_counter += 1;
            ins.execute(params![
                profile,
                1_i64,
                format!("s{idx}-p1-w{w}-{attempt_counter}"),
                "submit",
                start_ts + 10 + w * 10,
                start_ts + 11 + w * 10,
                "finished",
                "wrong_answer",
            ])?;
        }
        *attempt_counter += 1;
        ins.execute(params![
            profile,
            1_i64,
            format!("s{idx}-p1-ac-{attempt_counter}"),
            "submit",
            start_ts + 120,
            start_ts + 121,
            "finished",
            "accepted",
        ])?;
        for extra in 0..(200 - wrong_count - 1) {
            *attempt_counter += 1;
            let verdict = if extra % 2 == 0 {
                "accepted"
            } else {
                "wrong_answer"
            };
            ins.execute(params![
                profile,
                1_i64,
                format!("s{idx}-p1-x{extra}-{attempt_counter}"),
                "submit",
                start_ts + 130 + extra,
                start_ts + 131 + extra,
                "finished",
                verdict,
            ])?;
        }

        // 150 submits on problem 49 (group-anagrams): solved on even sessions at +600s after 1 CE.
        for extra in 0..150_i64 {
            *attempt_counter += 1;
            let (ts, verdict) = if idx % 2 == 0 {
                match extra {
                    0 => (start_ts + 500, "compile_error"),
                    1 => (start_ts + 600, "accepted"),
                    _ => (start_ts + 610 + extra, "accepted"),
                }
            } else {
                (start_ts + 500 + extra, "wrong_answer")
            };
            ins.execute(params![
                profile,
                49_i64,
                format!("s{idx}-p3-{extra}-{attempt_counter}"),
                "submit",
                ts,
                ts + 1,
                "finished",
                verdict,
            ])?;
        }

        // 150 non-scoring attempts: 50 runs, 50 cancelled submits, 50 outside-set submits.
        for n in 0..50_i64 {
            for (pid, op, verdict, offset, tag) in [
                (20_i64, "run", "accepted", 800, "run"),
                (20_i64, "submit", "cancelled", 900, "cancel"),
                (217_i64, "submit", "accepted", 1_000, "outside"),
            ] {
                *attempt_counter += 1;
                ins.execute(params![
                    profile,
                    pid,
                    format!("s{idx}-{tag}-{n}-{attempt_counter}"),
                    op,
                    start_ts + offset + n,
                    start_ts + offset + n + 1,
                    "finished",
                    verdict,
                ])?;
            }
        }
        Ok(())
    }

    fn seed_heavy_expired_workload(
        db: &mut Connection,
        profile: &str,
        total_sessions: i64,
    ) -> Result<Vec<i64>, rusqlite::Error> {
        let all_problem_ids = [1_i64, 20, 49, 217, 242];
        let mut session_ids = Vec::with_capacity(usize::try_from(total_sessions).expect("usize"));
        let mut attempt_counter: i64 = 0;
        let tx = db.transaction()?;

        // 1,000 pre-session attempts.
        {
            let mut ins = tx.prepare_cached(
                "INSERT INTO attempts(
                     profile, provider, problem_id, attempt_id, operation, language,
                     started_at, updated_at, state, verdict
                 ) VALUES (?1, 'fixture', ?2, ?3, 'submit', 'rust', ?4, ?5, 'finished', 'accepted')",
            )?;
            for i in 0..1_000_i64 {
                attempt_counter += 1;
                let pid = all_problem_ids[usize::try_from(i % 5).expect("mod 5")];
                ins.execute(params![
                    profile,
                    pid,
                    format!("pre-{attempt_counter}"),
                    1_000 + i,
                    1_001 + i,
                ])?;
            }
        }

        for idx in 0..total_sessions {
            let start_ts = 100_000 + idx * 10_000;
            let duration_secs = 3_600_i64;
            let ends_at = start_ts + duration_secs;
            let start_seq: i64 = tx.query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM attempts
                 WHERE profile = ?1 AND provider = 'fixture'",
                [profile],
                |row| row.get(0),
            )?;
            // Leave the newest expired session unfinalized to exercise read-only expiry too.
            let (finished_at, finish_reason) = if idx + 1 == total_sessions {
                (None, None)
            } else {
                (Some(ends_at), Some("expired"))
            };
            tx.execute(
                "INSERT INTO practice_sessions(
                     profile, provider, kind, title, contest_title, replay_of_id,
                     duration_secs, started_at, ends_at, start_attempt_seq,
                     finished_at, end_attempt_seq, finish_reason
                 ) VALUES (?1, 'fixture', 'contest', ?2, ?3, NULL, ?4, ?5, ?6, ?7, ?8, NULL, ?9)",
                params![
                    profile,
                    format!("Synthetic Contest {idx}"),
                    format!("Synthetic Contest {idx}"),
                    duration_secs,
                    start_ts,
                    ends_at,
                    start_seq,
                    finished_at,
                    finish_reason,
                ],
            )?;
            let sid = tx.last_insert_rowid();
            session_ids.push(sid);
            for (pos, pid) in [1_i64, 20, 49].into_iter().enumerate() {
                tx.execute(
                    "INSERT INTO practice_session_problems(session_id, position, provider, problem_id)
                     VALUES (?1, ?2, 'fixture', ?3)",
                    params![sid, i64::try_from(pos).expect("pos"), pid],
                )?;
            }
            seed_session_batch_attempts(&tx, profile, idx, start_ts, &mut attempt_counter)?;
        }

        // 1,500 post-expiry attempts (1,000 + 55 * 500 + 1,500 = 30,000 total).
        {
            let mut ins = tx.prepare_cached(
                "INSERT INTO attempts(
                     profile, provider, problem_id, attempt_id, operation, language,
                     started_at, updated_at, state, verdict
                 ) VALUES (?1, 'fixture', ?2, ?3, 'submit', 'rust', ?4, ?5, 'finished', 'accepted')",
            )?;
            let tail_base = 100_000 + total_sessions * 10_000 + 5_000;
            for i in 0..1_500_i64 {
                attempt_counter += 1;
                let pid = all_problem_ids[usize::try_from(i % 5).expect("mod 5")];
                ins.execute(params![
                    profile,
                    pid,
                    format!("tail-{attempt_counter}"),
                    tail_base + i,
                    tail_base + i + 1,
                ])?;
            }
        }
        tx.commit()?;
        Ok(session_ids)
    }

    #[test]
    fn synthetic_50_expired_sessions_and_30000_attempts_verifies_scores_and_bounded_history()
    -> Result<(), Fault> {
        let mut db = Connection::open_in_memory()?;
        init_db(&db);
        let profile = "disposable-heavy";
        add_profile(&db, profile);

        let total_sessions: i64 = 55;
        let session_ids = seed_heavy_expired_workload(&mut db, profile, total_sessions)?;
        let total_attempts: i64 = db.query_row(
            "SELECT COUNT(*) FROM attempts WHERE profile = ?1",
            [profile],
            |row| row.get(0),
        )?;
        assert_eq!(total_attempts, 30_000);

        // Verify the real SQLite planner uses the bounded started_at index instead of
        // scanning attempts_by_profile across all later attempts per expired session.
        let plan_sql = format!("EXPLAIN QUERY PLAN {SESSION_TALLIES_SQL}");
        let mut eqp = db.prepare(&plan_sql)?;
        let plan: Vec<String> = eqp
            .query_map(
                params![
                    session_ids[0],
                    profile,
                    100_000_i64,
                    103_600_i64,
                    1_000_i64,
                    Option::<i64>::None,
                    Some(103_600_i64),
                ],
                |row| row.get::<_, String>(3),
            )?
            .collect::<rusqlite::Result<_>>()?;
        assert!(
            plan.iter()
                .any(|step| step.contains("attempts_by_profile_started")),
            "expected attempts_by_profile_started in plan: {plan:?}"
        );
        assert!(
            !plan
                .iter()
                .any(|step| step.contains("attempts_by_profile (")),
            "unexpected full tail scan on attempts_by_profile: {plan:?}"
        );
        drop(eqp);

        let now = 100_000 + total_sessions * 10_000 + 10_000;
        db.execute_batch("PRAGMA query_only = ON;")?;
        let snap = handle_at(&db, profile, "sessions.get", &Value::Null, now)?;
        db.execute_batch("PRAGMA query_only = OFF;")?;

        assert!(snap["active"].is_null());
        let history = snap["history"].as_array().expect("history");
        assert_eq!(history.len(), 50);

        for (pos, entry) in history.iter().enumerate() {
            let idx = total_sessions - 1 - i64::try_from(pos).expect("pos");
            let expected_id = session_ids[usize::try_from(idx).expect("idx")];
            assert_eq!(entry["id"], expected_id);
            assert_eq!(entry["state"], "expired");

            let wrong_p1 = (idx % 3) + 1;
            let (solved_count, points, wrong_total, solve_elapsed) = if idx % 2 == 0 {
                (2, 7, wrong_p1 + 1, 600)
            } else {
                (1, 3, wrong_p1, 120)
            };
            let penalty = wrong_total * WRONG_PENALTY_SECS;
            assert_eq!(entry["score"]["solvedCount"], solved_count);
            assert_eq!(entry["score"]["points"], points);
            assert_eq!(entry["score"]["maxPoints"], 10);
            assert_eq!(entry["score"]["wrongAttempts"], wrong_total);
            assert_eq!(entry["score"]["penaltySeconds"], penalty);
            assert_eq!(entry["score"]["finishTimeSeconds"], solve_elapsed + penalty);
            assert_eq!(entry["score"]["submissions"], 350);
            assert_eq!(entry["score"]["pendingSubmissions"], 0);
        }
        Ok(())
    }
}
