//! Offline review scheduling, streaks, topic weaknesses, badges and local boss
//! challenge, all derived read-only from the profile's full attempt history.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use rusqlite::Connection;
use serde_json::{Value, json};

use crate::{Fault, PROBLEMS, brief, catalog::LANGUAGES, fixture};

const DEFAULT_SCHEDULE: &[i64] = &[1, 3, 7, 14];
const CALENDAR_DAYS: i64 = 28;
const MAX_SCHEDULE_LEN: usize = 32;
const MAX_INTERVAL_DAYS: i64 = 3650;
const VANGUARDS: &[&str] = &["two-sum", "contains-duplicate", "valid-anagram"];

#[derive(Default)]
struct ReviewTotals {
    solved_slugs: HashSet<String>,
    accepted_dates_by_slug: HashMap<String, BTreeSet<i64>>,
    active_days: BTreeSet<i64>,
    day_counts: HashMap<i64, (usize, usize, HashSet<String>)>,
    problem_counts: HashMap<String, (usize, usize)>,
    lang_counts: HashMap<String, (HashSet<String>, usize, usize)>,
    submissions: usize,
    accepted_submissions: usize,
    runs: usize,
}

struct ReviewEntry {
    slug: &'static str,
    id: i64,
    last_day: i64,
    due_day: i64,
    interval_days: i64,
    step: usize,
}

struct TopicStat {
    topic: &'static str,
    solved: usize,
    total: usize,
    submissions: usize,
    accepted: usize,
    failed: usize,
    recommended: Option<&'static str>,
}

/// Dispatch offline review RPC methods inside an active read transaction.
pub(crate) fn handle(
    db: &Connection,
    profile: &str,
    method: &str,
    params: &Value,
) -> Result<Value, Fault> {
    if method != "review.get" {
        return Err(Fault(-32601, "Method not found"));
    }
    let schedule = parse_schedule(params)?;
    let (today, now): (String, i64) =
        db.query_row("SELECT date('now', 'localtime'), unixepoch()", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })?;
    build_review(db, profile, &today, now, &schedule)
}

fn parse_schedule(params: &Value) -> Result<Vec<i64>, Fault> {
    let invalid = || Fault(-32602, "Schedule must be 1 to 32 positive day intervals");
    if params.is_null() {
        return Ok(DEFAULT_SCHEDULE.to_vec());
    }
    let obj = params
        .as_object()
        .ok_or(Fault(-32602, "Expected a review parameter object"))?;
    if obj.keys().any(|key| key != "schedule") {
        return Err(Fault(-32602, "Unknown review parameter"));
    }
    let Some(raw) = obj.get("schedule") else {
        return Ok(DEFAULT_SCHEDULE.to_vec());
    };
    if raw.is_null() {
        return Ok(DEFAULT_SCHEDULE.to_vec());
    }
    let items = raw.as_array().ok_or_else(invalid)?;
    if items.is_empty() || items.len() > MAX_SCHEDULE_LEN {
        return Err(invalid());
    }
    let mut schedule = Vec::with_capacity(items.len());
    for item in items {
        let days = item.as_i64().ok_or_else(invalid)?;
        if !(1..=MAX_INTERVAL_DAYS).contains(&days) {
            return Err(invalid());
        }
        schedule.push(days);
    }
    Ok(schedule)
}

fn build_review(
    db: &Connection,
    profile: &str,
    today: &str,
    now: i64,
    schedule: &[i64],
) -> Result<Value, Fault> {
    let today_day = parse_date(today).ok_or(Fault(-32010, "Invalid local calendar date"))?;
    let mut totals = load_totals(db, profile)?;
    // Keep lifetime XP, streaks and history even when the catalog shrinks.
    let lifetime_xp = totals.solved_slugs.len();
    totals.solved_slugs.retain(|slug| fixture(slug).is_some());

    let (streak, longest_streak) = compute_streaks(&totals.active_days, today_day);
    let (due, upcoming) = build_reviews(&totals.accepted_dates_by_slug, today_day, schedule);
    let calendar = build_calendar(&totals.day_counts, today_day);
    let weaknesses = build_weaknesses(&totals.solved_slugs, &totals.problem_counts);
    let badges = build_badges(
        &totals.solved_slugs,
        &totals.accepted_dates_by_slug,
        &totals.lang_counts,
        longest_streak,
    );
    let boss = build_boss(
        &totals.solved_slugs,
        &totals.accepted_dates_by_slug,
        today_day,
    );
    let stats = build_stats(
        &totals.solved_slugs,
        &totals.lang_counts,
        totals.submissions,
        totals.accepted_submissions,
        totals.runs,
        totals.active_days.len(),
    );

    Ok(json!({
        "profile": profile,
        "provider": "fixture",
        "today": today,
        "refreshedAt": now,
        "xp": lifetime_xp,
        "solved": totals.solved_slugs.len(),
        "totalProblems": PROBLEMS.len(),
        "streak": streak,
        "longestStreak": longest_streak,
        "schedule": schedule,
        "stats": stats,
        "calendar": calendar,
        "due": due,
        "upcoming": upcoming,
        "weaknesses": weaknesses,
        "badges": badges,
        "boss": boss,
    }))
}

fn load_totals(db: &Connection, profile: &str) -> Result<ReviewTotals, rusqlite::Error> {
    let mut totals = ReviewTotals::default();
    let mut stmt = db.prepare_cached(
        "SELECT p.slug, a.operation, a.language, a.verdict = 'accepted', a.submitted_on
         FROM attempts AS a
         JOIN problems AS p USING(provider, problem_id)
         WHERE a.profile = ?1 AND a.provider = 'fixture'
           AND a.state = 'finished'
           AND a.verdict IN ('accepted', 'wrong_answer', 'compile_error', 'runtime_error')",
    )?;
    let mut rows = stmt.query([profile])?;
    while let Some(row) = rows.next()? {
        let operation = row_str(row, 1)?;
        if operation == "run" {
            totals.runs += 1;
            continue;
        }
        if operation != "submit" {
            continue;
        }
        let slug = row_str(row, 0)?;
        let language = row_str(row, 2)?;
        let accepted: bool = row.get(3)?;
        let submitted_day = row_opt_str(row, 4)?.and_then(parse_date);

        totals.submissions += 1;
        let prob = match totals.problem_counts.get_mut(slug) {
            Some(entry) => entry,
            None => totals.problem_counts.entry(slug.to_owned()).or_default(),
        };
        prob.0 += 1;
        let lang = match totals.lang_counts.get_mut(language) {
            Some(entry) => entry,
            None => totals.lang_counts.entry(language.to_owned()).or_default(),
        };
        lang.1 += 1;

        if let Some(day) = submitted_day {
            let entry = totals.day_counts.entry(day).or_default();
            entry.1 += 1;
            if accepted {
                entry.0 += 1;
                if !entry.2.contains(slug) {
                    entry.2.insert(slug.to_owned());
                }
            }
        }
        if accepted {
            totals.accepted_submissions += 1;
            prob.1 += 1;
            lang.2 += 1;
            if !lang.0.contains(slug) {
                lang.0.insert(slug.to_owned());
            }
            if !totals.solved_slugs.contains(slug) {
                totals.solved_slugs.insert(slug.to_owned());
            }
            if let Some(day) = submitted_day {
                totals.active_days.insert(day);
                match totals.accepted_dates_by_slug.get_mut(slug) {
                    Some(dates) => {
                        dates.insert(day);
                    }
                    None => {
                        totals
                            .accepted_dates_by_slug
                            .entry(slug.to_owned())
                            .or_default()
                            .insert(day);
                    }
                }
            }
        }
    }
    Ok(totals)
}

fn row_str<'a>(row: &'a rusqlite::Row<'_>, idx: usize) -> rusqlite::Result<&'a str> {
    row.get_ref(idx)?.as_str().map_err(|err| {
        rusqlite::Error::FromSqlConversionFailure(idx, rusqlite::types::Type::Text, Box::new(err))
    })
}

fn row_opt_str<'a>(row: &'a rusqlite::Row<'_>, idx: usize) -> rusqlite::Result<Option<&'a str>> {
    row.get_ref(idx)?.as_str_or_null().map_err(|err| {
        rusqlite::Error::FromSqlConversionFailure(idx, rusqlite::types::Type::Text, Box::new(err))
    })
}

fn compute_streaks(active_days: &BTreeSet<i64>, today_day: i64) -> (usize, usize) {
    let mut longest = 0usize;
    let mut run = 0usize;
    let mut previous: Option<i64> = None;
    for &day in active_days {
        if previous == Some(day - 1) {
            run += 1;
        } else {
            run = 1;
        }
        longest = longest.max(run);
        previous = Some(day);
    }

    let anchor = if active_days.contains(&today_day) {
        Some(today_day)
    } else if active_days.contains(&(today_day - 1)) {
        Some(today_day - 1)
    } else {
        None
    };

    let mut current = 0usize;
    if let Some(mut day) = anchor {
        while active_days.contains(&day) {
            current += 1;
            day -= 1;
        }
    }
    (current, longest)
}

fn build_reviews(
    accepted_dates_by_slug: &HashMap<String, BTreeSet<i64>>,
    today_day: i64,
    schedule: &[i64],
) -> (Vec<Value>, Vec<Value>) {
    let mut due_entries = Vec::new();
    let mut upcoming_entries = Vec::new();

    for problem in PROBLEMS.iter() {
        let slug = problem["slug"].as_str().expect("bundled problem slug");
        let id = problem["id"].as_i64().expect("bundled problem ID");
        let Some(dates) = accepted_dates_by_slug.get(slug) else {
            continue;
        };
        let Some(&last_day) = dates.iter().next_back() else {
            continue;
        };
        // Multiple accepted submissions on the same local date count as one step.
        let step = dates.len();
        let interval_days = schedule[(step - 1).min(schedule.len() - 1)];
        let due_day = last_day + interval_days;
        let entry = ReviewEntry {
            slug,
            id,
            last_day,
            due_day,
            interval_days,
            step,
        };
        if due_day <= today_day {
            due_entries.push(entry);
        } else {
            upcoming_entries.push(entry);
        }
    }

    due_entries.sort_by(|a, b| a.due_day.cmp(&b.due_day).then(a.id.cmp(&b.id)));
    upcoming_entries.sort_by(|a, b| a.due_day.cmp(&b.due_day).then(a.id.cmp(&b.id)));

    let due = due_entries
        .into_iter()
        .map(|entry| {
            let mut info = brief(fixture(entry.slug).expect("bundled fixture"));
            info["lastSolvedOn"] = format_date(entry.last_day).into();
            info["dueOn"] = format_date(entry.due_day).into();
            info["overdueDays"] = (today_day - entry.due_day).into();
            info["intervalDays"] = entry.interval_days.into();
            info["step"] = entry.step.into();
            info
        })
        .collect();

    let upcoming = upcoming_entries
        .into_iter()
        .map(|entry| {
            let mut info = brief(fixture(entry.slug).expect("bundled fixture"));
            info["lastSolvedOn"] = format_date(entry.last_day).into();
            info["dueOn"] = format_date(entry.due_day).into();
            info["dueInDays"] = (entry.due_day - today_day).into();
            info["intervalDays"] = entry.interval_days.into();
            info["step"] = entry.step.into();
            info
        })
        .collect();

    (due, upcoming)
}

fn build_calendar(
    day_counts: &HashMap<i64, (usize, usize, HashSet<String>)>,
    today_day: i64,
) -> Vec<Value> {
    let start = today_day - (CALENDAR_DAYS - 1);
    (start..=today_day)
        .map(|day| {
            let (accepted, submissions, problems) = day_counts
                .get(&day)
                .map_or((0, 0, 0), |(acc, sub, slugs)| (*acc, *sub, slugs.len()));
            json!({
                "date": format_date(day),
                "accepted": accepted,
                "submissions": submissions,
                "problems": problems,
            })
        })
        .collect()
}

fn build_weaknesses(
    solved_slugs: &HashSet<String>,
    problem_counts: &HashMap<String, (usize, usize)>,
) -> Vec<Value> {
    let mut grouped: BTreeMap<&'static str, Vec<&'static str>> = BTreeMap::new();
    for problem in PROBLEMS.iter() {
        let slug = problem["slug"].as_str().expect("bundled problem slug");
        for topic in problem["topics"].as_array().expect("validated topics") {
            let topic = topic.as_str().expect("validated topic");
            grouped.entry(topic).or_default().push(slug);
        }
    }

    let mut stats: Vec<TopicStat> = grouped
        .into_iter()
        .map(|(topic, slugs)| {
            let mut solved = 0usize;
            let mut submissions = 0usize;
            let mut accepted = 0usize;
            for &slug in &slugs {
                if solved_slugs.contains(slug) {
                    solved += 1;
                }
                if let Some(&(sub, acc)) = problem_counts.get(slug) {
                    submissions += sub;
                    accepted += acc;
                }
            }
            let failed = submissions.saturating_sub(accepted);
            let recommended = slugs.iter().copied().min_by_key(|&slug| {
                let is_solved = solved_slugs.contains(slug);
                let (sub, acc) = problem_counts.get(slug).copied().unwrap_or((0, 0));
                let prob_failed = sub.saturating_sub(acc);
                let id = fixture(slug)
                    .and_then(|p| p["id"].as_i64())
                    .unwrap_or(i64::MAX);
                (is_solved, std::cmp::Reverse(prob_failed), id)
            });
            TopicStat {
                topic,
                solved,
                total: slugs.len(),
                submissions,
                accepted,
                failed,
                recommended,
            }
        })
        .collect();

    // Rank weakest topics first: lower solve ratio, then higher failure ratio,
    // then more failed attempts, then topic name for determinism.
    stats.sort_by(|a, b| {
        let a_solve = a.solved * b.total;
        let b_solve = b.solved * a.total;
        let a_fail_rate = (a.failed * 1000).checked_div(a.submissions).unwrap_or(0);
        let b_fail_rate = (b.failed * 1000).checked_div(b.submissions).unwrap_or(0);
        a_solve
            .cmp(&b_solve)
            .then(b_fail_rate.cmp(&a_fail_rate))
            .then(b.failed.cmp(&a.failed))
            .then(a.topic.cmp(b.topic))
    });

    stats
        .into_iter()
        .map(|stat| {
            let accuracy = (stat.accepted * 100).checked_div(stat.submissions);
            let rating = if stat.submissions == 0 {
                "unpracticed"
            } else if stat.solved < stat.total && (stat.failed > 0 || stat.solved == 0) {
                "weak"
            } else if stat.solved == stat.total && accuracy.is_some_and(|pct| pct >= 75) {
                "strong"
            } else {
                "improving"
            };
            let recommended = stat.recommended.and_then(fixture).map(brief);
            json!({
                "topic": stat.topic,
                "solved": stat.solved,
                "total": stat.total,
                "submissions": stat.submissions,
                "accepted": stat.accepted,
                "failed": stat.failed,
                "accuracy": accuracy,
                "status": rating,
                "recommended": recommended,
            })
        })
        .collect()
}

fn build_badges(
    solved_slugs: &HashSet<String>,
    accepted_dates_by_slug: &HashMap<String, BTreeSet<i64>>,
    lang_counts: &HashMap<String, (HashSet<String>, usize, usize)>,
    longest_streak: usize,
) -> Vec<Value> {
    let solved = solved_slugs.len();
    let total = PROBLEMS.len();
    let reviewed_count = accepted_dates_by_slug
        .values()
        .filter(|dates| dates.len() >= 2)
        .count();
    let accepted_languages = lang_counts
        .values()
        .filter(|(slugs, _, _)| !slugs.is_empty())
        .count();
    let medium_solved = PROBLEMS
        .iter()
        .filter(|problem| {
            problem["difficulty"] == "Medium"
                && problem["slug"]
                    .as_str()
                    .is_some_and(|slug| solved_slugs.contains(slug))
        })
        .count();

    let specs = [
        (
            "first-solve",
            "First Solve",
            "Earn your first accepted submission",
            solved.min(1),
            1,
        ),
        (
            "streak-3",
            "Three-Day Streak",
            "Maintain a 3-day accepted streak",
            longest_streak.min(3),
            3,
        ),
        (
            "streak-7",
            "Week Warrior",
            "Maintain a 7-day accepted streak",
            longest_streak.min(7),
            7,
        ),
        (
            "reviewer",
            "Spaced Reviewer",
            "Re-solve a problem on a later day",
            reviewed_count.min(1),
            1,
        ),
        (
            "polyglot",
            "Polyglot",
            "Earn accepted submissions in 2 or more languages",
            accepted_languages.min(2),
            2,
        ),
        (
            "medium-slayer",
            "Medium Cleared",
            "Solve a Medium problem",
            medium_solved.min(1),
            1,
        ),
        (
            "catalog-complete",
            "All Clear",
            "Solve every bundled offline problem",
            solved.min(total),
            total,
        ),
    ];

    specs
        .into_iter()
        .map(|(id, title, description, progress, target)| {
            json!({
                "id": id,
                "title": title,
                "description": description,
                "earned": progress >= target,
                "progress": progress,
                "target": target,
            })
        })
        .collect()
}

fn build_boss(
    solved_slugs: &HashSet<String>,
    accepted_dates_by_slug: &HashMap<String, BTreeSet<i64>>,
    today_day: i64,
) -> Value {
    // ISO week (Monday..Sunday): 1970-01-01 was Thursday (+3 from Monday).
    let week_offset = (today_day + 3).rem_euclid(7);
    let week_start = today_day - week_offset;
    let week_end = week_start + 6;
    let week_index = (today_day + 3).div_euclid(7);
    let vanguard_idx = usize::try_from(week_index.rem_euclid(3)).expect("mod 3 fits usize");

    let stage_specs = [
        (1, "Vanguard", VANGUARDS[vanguard_idx]),
        (2, "Guardian", "valid-parentheses"),
        (3, "Boss", "group-anagrams"),
    ];

    let mut completed_stages = 0usize;
    let mut next_slug: Option<&'static str> = None;
    let mut stages = Vec::with_capacity(stage_specs.len());

    for (stage_num, role, slug) in stage_specs {
        let completed = accepted_dates_by_slug
            .get(slug)
            .is_some_and(|dates| dates.range(week_start..=week_end).next().is_some());
        if completed {
            completed_stages += 1;
        } else if next_slug.is_none() {
            next_slug = Some(slug);
        }
        let mut info = brief(fixture(slug).expect("bundled boss stage problem"));
        info["stage"] = stage_num.into();
        info["role"] = role.into();
        info["completed"] = completed.into();
        info["everSolved"] = solved_slugs.contains(slug).into();
        stages.push(info);
    }

    let starts_on = format_date(week_start);
    json!({
        "id": format!("boss-{starts_on}"),
        "title": "Weekly Boss Gauntlet",
        "startsOn": starts_on,
        "endsOn": format_date(week_end),
        "completedStages": completed_stages,
        "totalStages": stages.len(),
        "defeated": completed_stages == stages.len(),
        "nextSlug": next_slug,
        "stages": stages,
    })
}

fn build_stats(
    solved_slugs: &HashSet<String>,
    lang_counts: &HashMap<String, (HashSet<String>, usize, usize)>,
    submissions: usize,
    accepted_submissions: usize,
    runs: usize,
    active_days: usize,
) -> Value {
    let mut by_difficulty = Vec::new();
    for difficulty in ["Easy", "Medium", "Hard"] {
        let mut total = 0usize;
        let mut solved = 0usize;
        for problem in PROBLEMS.iter() {
            if problem["difficulty"] == difficulty {
                total += 1;
                if problem["slug"]
                    .as_str()
                    .is_some_and(|slug| solved_slugs.contains(slug))
                {
                    solved += 1;
                }
            }
        }
        if total > 0 {
            by_difficulty.push(json!({
                "difficulty": difficulty,
                "solved": solved,
                "total": total,
            }));
        }
    }

    let by_language: Vec<Value> = LANGUAGES
        .iter()
        .map(|&lang| {
            let (solved, sub, acc) = lang_counts
                .get(lang)
                .map_or((0, 0, 0), |(slugs, sub, acc)| (slugs.len(), *sub, *acc));
            json!({
                "language": lang,
                "solved": solved,
                "submissions": sub,
                "accepted": acc,
            })
        })
        .collect();

    let acceptance_rate = (accepted_submissions * 100)
        .checked_div(submissions)
        .unwrap_or(0);

    json!({
        "solved": solved_slugs.len(),
        "totalProblems": PROBLEMS.len(),
        "submissions": submissions,
        "acceptedSubmissions": accepted_submissions,
        "runs": runs,
        "acceptanceRate": acceptance_rate,
        "activeDays": active_days,
        "byDifficulty": by_difficulty,
        "byLanguage": by_language,
    })
}

fn days_in_month(year: i64, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

/// Parse an ISO `YYYY-MM-DD` date into days since `1970-01-01`.
fn parse_date(text: &str) -> Option<i64> {
    let bytes = text.as_bytes();
    if bytes.len() != 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return None;
    }
    let year: i64 = text[0..4].parse().ok()?;
    let month: u32 = text[5..7].parse().ok()?;
    let day: u32 = text[8..10].parse().ok()?;
    if !(1..=12).contains(&month) || day == 0 || day > days_in_month(year, month) {
        return None;
    }
    let adjusted_year = year - i64::from(month <= 2);
    let era = adjusted_year.div_euclid(400);
    let yoe = adjusted_year - era * 400;
    let shifted_month = i64::from(month) + if month > 2 { -3 } else { 9 };
    let doy = (153 * shifted_month + 2) / 5 + i64::from(day) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    Some(era * 146_097 + doe - 719_468)
}

/// Format days since `1970-01-01` back into ISO `YYYY-MM-DD`.
fn format_date(days: i64) -> String {
    let shifted = days + 719_468;
    let era = shifted.div_euclid(146_097);
    let doe = shifted - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let base_year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let month_part = (5 * doy + 2) / 153;
    let day = doy - (153 * month_part + 2) / 5 + 1;
    let month = month_part + if month_part < 10 { 3 } else { -9 };
    let year = base_year + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}")
}

#[cfg(test)]
mod tests {
    use rusqlite::{TransactionBehavior, params};

    use super::*;
    use crate::progress::{QuestChange, Store};

    fn open_test_db(profile: &str) -> Result<(tempfile::TempDir, Connection), Fault> {
        let dir = tempfile::tempdir().expect("temporary test directory");
        let path = dir.path().join("review.db");
        let _store = Store::open(Some(&path), profile)?;
        let db = Connection::open(path)?;
        db.execute_batch("PRAGMA foreign_keys = ON")?;
        Ok((dir, db))
    }

    struct SeedAttempt<'a> {
        profile: &'a str,
        attempt_id: &'a str,
        operation: &'a str,
        slug: &'a str,
        language: &'a str,
        verdict: Option<&'a str>,
        submitted_on: Option<&'a str>,
        updated_at: i64,
    }

    fn insert_attempt(db: &Connection, seed: &SeedAttempt<'_>) -> Result<(), rusqlite::Error> {
        let state = if seed.verdict.is_some() {
            "finished"
        } else {
            "pending"
        };
        db.execute(
            "INSERT INTO attempts(profile, provider, problem_id, attempt_id, operation,
                                  language, updated_at, state, verdict, submitted_on)
             SELECT ?1, 'fixture', problem_id, ?2, ?3, ?4, ?5, ?6, ?7, ?8
             FROM problems WHERE provider = 'fixture' AND slug = ?9",
            params![
                seed.profile,
                seed.attempt_id,
                seed.operation,
                seed.language,
                seed.updated_at,
                state,
                seed.verdict,
                seed.submitted_on,
                seed.slug
            ],
        )?;
        Ok(())
    }

    fn insert_submit(
        db: &Connection,
        profile: &str,
        attempt_id: &str,
        slug: &str,
        verdict: &str,
        submitted_on: &str,
    ) -> Result<(), rusqlite::Error> {
        insert_attempt(
            db,
            &SeedAttempt {
                profile,
                attempt_id,
                operation: "submit",
                slug,
                language: "rust",
                verdict: Some(verdict),
                submitted_on: Some(submitted_on),
                updated_at: 1_772_323_200,
            },
        )
    }

    #[test]
    fn date_round_trip_matches_sqlite_including_leap_years() -> Result<(), rusqlite::Error> {
        let db = Connection::open_in_memory()?;
        for date in [
            "1970-01-01",
            "2000-02-29",
            "2024-02-28",
            "2024-02-29",
            "2024-03-01",
            "2025-02-28",
            "2025-03-01",
            "2026-12-31",
        ] {
            let days = parse_date(date).expect("valid date");
            assert_eq!(format_date(days), date);
            let next: String = db.query_row("SELECT date(?1, '+1 day')", [date], |r| r.get(0))?;
            assert_eq!(format_date(days + 1), next);
        }
        for bad in [
            "2025-02-29",
            "1900-02-29",
            "2025-13-01",
            "2025-00-10",
            "bad",
        ] {
            assert!(parse_date(bad).is_none(), "{bad}");
        }
        Ok(())
    }

    #[test]
    fn handle_runs_inside_read_transaction_and_validates_method_and_schedule() -> Result<(), Fault>
    {
        let (_dir, mut db) = open_test_db("local")?;
        db.execute_batch("PRAGMA query_only = ON")?;
        let tx = db.transaction_with_behavior(TransactionBehavior::Deferred)?;

        assert_eq!(
            handle(&tx, "local", "review.reset", &json!({}))
                .expect_err("unknown method")
                .0,
            -32601
        );
        for bad in [
            json!("invalid"),
            json!({"unknown": 1}),
            json!({"schedule": []}),
            json!({"schedule": [0]}),
            json!({"schedule": [-3]}),
            json!({"schedule": [1.5]}),
            json!({"schedule": ["1"]}),
            json!({"schedule": [MAX_INTERVAL_DAYS + 1]}),
            json!({"schedule": vec![1; MAX_SCHEDULE_LEN + 1]}),
        ] {
            assert_eq!(
                handle(&tx, "local", "review.get", &bad)
                    .expect_err("invalid params")
                    .0,
                -32602,
                "{bad}"
            );
        }

        let default_view = handle(&tx, "local", "review.get", &Value::Null)?;
        assert_eq!(default_view["profile"], "local");
        assert_eq!(default_view["xp"], 0);
        assert_eq!(default_view["solved"], 0);
        assert_eq!(default_view["streak"], 0);
        assert_eq!(default_view["longestStreak"], 0);
        assert_eq!(default_view["schedule"], json!([1, 3, 7, 14]));
        assert_eq!(default_view["due"], json!([]));
        assert_eq!(
            default_view["calendar"].as_array().expect("calendar").len(),
            28
        );

        let custom = handle(&tx, "local", "review.get", &json!({"schedule": [2, 5]}))?;
        assert_eq!(custom["schedule"], json!([2, 5]));
        tx.commit()?;
        Ok(())
    }

    #[test]
    fn runs_manual_and_non_judged_attempts_earn_no_review_credit() -> Result<(), Fault> {
        let dir = tempfile::tempdir().expect("temporary test directory");
        let path = dir.path().join("non_credit.db");
        let mut store = Store::open(Some(&path), "local")?;
        store.quest(QuestChange::Manual {
            slug: "valid-anagram",
            completed: true,
        })?;
        let db = Connection::open(path)?;

        for seed in [
            SeedAttempt {
                profile: "local",
                attempt_id: "run-1",
                operation: "run",
                slug: "contains-duplicate",
                language: "rust",
                verdict: Some("accepted"),
                submitted_on: None,
                updated_at: 1_772_323_200,
            },
            SeedAttempt {
                profile: "local",
                attempt_id: "fail-1",
                operation: "submit",
                slug: "valid-parentheses",
                language: "rust",
                verdict: Some("wrong_answer"),
                submitted_on: Some("2026-03-01"),
                updated_at: 1_772_323_201,
            },
            SeedAttempt {
                profile: "local",
                attempt_id: "cancel-1",
                operation: "submit",
                slug: "group-anagrams",
                language: "rust",
                verdict: Some("cancelled"),
                submitted_on: Some("2026-03-01"),
                updated_at: 1_772_323_202,
            },
            SeedAttempt {
                profile: "local",
                attempt_id: "pending-1",
                operation: "submit",
                slug: "group-anagrams",
                language: "rust",
                verdict: None,
                submitted_on: Some("2026-03-01"),
                updated_at: 1_772_323_203,
            },
        ] {
            insert_attempt(&db, &seed)?;
        }

        let view = build_review(&db, "local", "2026-03-01", 1_772_323_300, &[1, 3, 7, 14])?;
        assert_eq!(view["xp"], 0);
        assert_eq!(view["solved"], 0);
        assert_eq!(view["streak"], 0);
        assert_eq!(view["longestStreak"], 0);
        assert_eq!(view["stats"]["runs"], 1);
        assert_eq!(view["stats"]["submissions"], 1);
        assert_eq!(view["stats"]["acceptedSubmissions"], 0);
        assert_eq!(view["due"], json!([]));
        assert_eq!(view["upcoming"], json!([]));
        assert_eq!(view["boss"]["completedStages"], 0);
        Ok(())
    }

    #[test]
    fn repeat_solves_same_day_advance_only_one_review_step() -> Result<(), Fault> {
        let (_dir, db) = open_test_db("local")?;
        for i in 1..=3 {
            insert_submit(
                &db,
                "local",
                &format!("acc-{i}"),
                "two-sum",
                "accepted",
                "2026-03-01",
            )?;
        }

        let same_day = build_review(&db, "local", "2026-03-01", 1_772_323_300, &[1, 3, 7, 14])?;
        assert_eq!(same_day["xp"], 1);
        assert_eq!(same_day["solved"], 1);
        assert_eq!(same_day["streak"], 1);
        assert_eq!(same_day["longestStreak"], 1);
        assert_eq!(same_day["stats"]["acceptedSubmissions"], 3);
        assert_eq!(same_day["due"], json!([]));
        assert_eq!(same_day["upcoming"][0]["step"], 1);
        assert_eq!(same_day["upcoming"][0]["intervalDays"], 1);
        assert_eq!(same_day["upcoming"][0]["dueOn"], "2026-03-02");

        // Next day: due at interval 1 (not jumped to 3 despite 3 submits on March 1).
        let next_day = build_review(&db, "local", "2026-03-02", 1_772_409_600, &[1, 3, 7, 14])?;
        assert_eq!(next_day["due"].as_array().expect("due").len(), 1);
        assert_eq!(next_day["due"][0]["overdueDays"], 0);
        assert_eq!(next_day["due"][0]["intervalDays"], 1);
        let reviewer_before = next_day["badges"]
            .as_array()
            .expect("badges")
            .iter()
            .find(|b| b["id"] == "reviewer")
            .expect("reviewer badge");
        assert_eq!(reviewer_before["earned"], false);

        // Re-solve on March 2 in a second language advances to step 2 -> interval 3 -> due March 5.
        insert_attempt(
            &db,
            &SeedAttempt {
                profile: "local",
                attempt_id: "acc-4",
                operation: "submit",
                slug: "two-sum",
                language: "python3",
                verdict: Some("accepted"),
                submitted_on: Some("2026-03-02"),
                updated_at: 1_772_409_700,
            },
        )?;
        let reviewed = build_review(&db, "local", "2026-03-02", 1_772_409_800, &[1, 3, 7, 14])?;
        assert_eq!(reviewed["xp"], 1);
        assert_eq!(reviewed["solved"], 1);
        assert_eq!(reviewed["streak"], 2);
        assert_eq!(reviewed["due"], json!([]));
        assert_eq!(reviewed["upcoming"][0]["step"], 2);
        assert_eq!(reviewed["upcoming"][0]["intervalDays"], 3);
        assert_eq!(reviewed["upcoming"][0]["dueOn"], "2026-03-05");
        let badges = reviewed["badges"].as_array().expect("badges");
        assert_eq!(
            badges
                .iter()
                .find(|b| b["id"] == "reviewer")
                .expect("reviewer")["earned"],
            true
        );
        assert_eq!(
            badges
                .iter()
                .find(|b| b["id"] == "polyglot")
                .expect("polyglot")["earned"],
            true
        );
        Ok(())
    }

    #[test]
    fn local_midnight_rolls_reviews_and_streaks_cleanly() -> Result<(), Fault> {
        let (_dir, db) = open_test_db("local")?;
        let base_date = "2025-03-09"; // DST spring-forward date in US timezones
        let (start, next_midnight, second_midnight): (i64, i64, i64) = db.query_row(
            "SELECT unixepoch(?1, 'utc'),
                    unixepoch(?1, '+1 day', 'utc'),
                    unixepoch(?1, '+2 days', 'utc')",
            [base_date],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )?;

        let local_day = |ts: i64| -> Result<String, rusqlite::Error> {
            db.query_row("SELECT date(?1, 'unixepoch', 'localtime')", [ts], |r| {
                r.get(0)
            })
        };
        let d0 = local_day(start)?;
        let d0_before_midnight = local_day(next_midnight - 1)?;
        let d1 = local_day(next_midnight)?;
        let d2 = local_day(second_midnight)?;
        assert_eq!(d0, d0_before_midnight);
        assert_ne!(d0, d1);
        assert_ne!(d1, d2);

        insert_submit(&db, "local", "solve-d0", "two-sum", "accepted", &d0)?;

        let end_of_d0 = build_review(&db, "local", &d0_before_midnight, next_midnight - 1, &[1])?;
        assert_eq!(end_of_d0["streak"], 1);
        assert_eq!(end_of_d0["due"], json!([]));

        let start_of_d1 = build_review(&db, "local", &d1, next_midnight, &[1])?;
        assert_eq!(start_of_d1["streak"], 1);
        assert_eq!(start_of_d1["due"].as_array().expect("due").len(), 1);
        assert_eq!(start_of_d1["due"][0]["overdueDays"], 0);

        let start_of_d2 = build_review(&db, "local", &d2, second_midnight, &[1])?;
        assert_eq!(start_of_d2["streak"], 0);
        assert_eq!(start_of_d2["longestStreak"], 1);
        assert_eq!(start_of_d2["due"][0]["overdueDays"], 1);
        Ok(())
    }

    #[test]
    fn missed_days_reset_current_streak_while_preserving_longest() -> Result<(), Fault> {
        let (_dir, db) = open_test_db("local")?;
        for (idx, date) in [
            "2026-04-01",
            "2026-04-02",
            "2026-04-03",
            "2026-04-04",
            // Missed 2026-04-05
            "2026-04-06",
            "2026-04-07",
        ]
        .into_iter()
        .enumerate()
        {
            insert_submit(
                &db,
                "local",
                &format!("s-{idx}"),
                "two-sum",
                "accepted",
                date,
            )?;
        }

        let on_apr_7 = build_review(&db, "local", "2026-04-07", 1_775_520_000, &[1, 3, 7])?;
        assert_eq!(on_apr_7["streak"], 2);
        assert_eq!(on_apr_7["longestStreak"], 4);

        let on_apr_8 = build_review(&db, "local", "2026-04-08", 1_775_606_400, &[1, 3, 7])?;
        assert_eq!(on_apr_8["streak"], 2);
        assert_eq!(on_apr_8["longestStreak"], 4);

        let on_apr_9 = build_review(&db, "local", "2026-04-09", 1_775_692_800, &[1, 3, 7])?;
        assert_eq!(on_apr_9["streak"], 0);
        assert_eq!(on_apr_9["longestStreak"], 4);
        Ok(())
    }

    #[test]
    fn timezone_changes_preserve_submitted_on_without_rebucketing() -> Result<(), Fault> {
        let (_dir, db) = open_test_db("local")?;
        // Stored updated_at is 2026-03-11 08:00:00 UTC, but submitted_on was captured
        // locally as 2026-03-10 before traveling east to a timezone on 2026-03-11.
        let shifted_epoch: i64 =
            db.query_row("SELECT unixepoch('2026-03-11 08:00:00', 'utc')", [], |r| {
                r.get(0)
            })?;
        insert_attempt(
            &db,
            &SeedAttempt {
                profile: "local",
                attempt_id: "tz-east",
                operation: "submit",
                slug: "two-sum",
                language: "rust",
                verdict: Some("accepted"),
                submitted_on: Some("2026-03-10"),
                updated_at: shifted_epoch,
            },
        )?;

        let east = build_review(&db, "local", "2026-03-11", shifted_epoch + 3600, &[1, 3])?;
        assert_eq!(east["due"].as_array().expect("due").len(), 1);
        assert_eq!(east["due"][0]["lastSolvedOn"], "2026-03-10");
        assert_eq!(east["due"][0]["dueOn"], "2026-03-11");
        assert_eq!(east["due"][0]["overdueDays"], 0);
        let calendar = east["calendar"].as_array().expect("calendar");
        let mar_10 = calendar
            .iter()
            .find(|c| c["date"] == "2026-03-10")
            .expect("2026-03-10");
        let mar_11 = calendar
            .iter()
            .find(|c| c["date"] == "2026-03-11")
            .expect("2026-03-11");
        assert_eq!(mar_10["accepted"], 1);
        assert_eq!(mar_11["accepted"], 0);

        // Westward travel: submitted_on is 2026-03-12 while new local today is 2026-03-11.
        insert_attempt(
            &db,
            &SeedAttempt {
                profile: "local",
                attempt_id: "tz-west",
                operation: "submit",
                slug: "valid-anagram",
                language: "rust",
                verdict: Some("accepted"),
                submitted_on: Some("2026-03-12"),
                updated_at: shifted_epoch + 60,
            },
        )?;
        let west = build_review(&db, "local", "2026-03-11", shifted_epoch + 3600, &[1, 3])?;
        assert_eq!(west["solved"], 2);
        assert_eq!(west["xp"], 2);
        assert_eq!(west["upcoming"][0]["slug"], "valid-anagram");
        assert_eq!(west["upcoming"][0]["lastSolvedOn"], "2026-03-12");
        assert_eq!(west["upcoming"][0]["dueOn"], "2026-03-13");
        assert_eq!(west["upcoming"][0]["dueInDays"], 2);
        Ok(())
    }

    #[test]
    fn derives_from_full_history_beyond_dashboard_recent_limit_and_isolates_profiles()
    -> Result<(), Fault> {
        let dir = tempfile::tempdir().expect("temporary test directory");
        let path = dir.path().join("full.db");
        let _alice = Store::open(Some(&path), "alice")?;
        let _bob = Store::open(Some(&path), "bob")?;
        let db = Connection::open(path)?;

        // Early accepted solve well past the 30-row dashboard recent window.
        insert_submit(
            &db,
            "alice",
            "early-solve",
            "two-sum",
            "accepted",
            "2026-05-01",
        )?;
        for i in 0..35 {
            insert_submit(
                &db,
                "alice",
                &format!("noise-{i}"),
                "valid-parentheses",
                "wrong_answer",
                "2026-05-05",
            )?;
        }
        insert_submit(
            &db,
            "bob",
            "bob-solve",
            "group-anagrams",
            "accepted",
            "2026-05-05",
        )?;

        let alice = build_review(&db, "alice", "2026-05-05", 1_777_939_400, &[1, 3, 7])?;
        assert_eq!(alice["profile"], "alice");
        assert_eq!(alice["xp"], 1);
        assert_eq!(alice["solved"], 1);
        assert_eq!(alice["stats"]["submissions"], 36);
        assert_eq!(alice["due"].as_array().expect("due").len(), 1);
        assert_eq!(alice["due"][0]["slug"], "two-sum");
        assert_eq!(alice["due"][0]["overdueDays"], 3);
        // Stacks had 35 failed submissions and 0 solves -> weakest topic.
        assert_eq!(alice["weaknesses"][0]["topic"], "Stacks");
        assert_eq!(alice["weaknesses"][0]["status"], "weak");
        assert_eq!(alice["weaknesses"][0]["failed"], 35);
        assert_eq!(
            alice["weaknesses"][0]["recommended"]["slug"],
            "valid-parentheses"
        );

        let bob = build_review(&db, "bob", "2026-05-05", 1_777_939_400, &[1, 3, 7])?;
        assert_eq!(bob["profile"], "bob");
        assert_eq!(bob["xp"], 1);
        assert_eq!(bob["solved"], 1);
        assert_eq!(bob["stats"]["submissions"], 1);
        assert_eq!(bob["due"], json!([]));
        assert_eq!(bob["upcoming"][0]["slug"], "group-anagrams");
        Ok(())
    }

    #[test]
    fn boss_challenge_is_playable_weekly_and_replayable() -> Result<(), Fault> {
        let (_dir, db) = open_test_db("local")?;
        // 2026-06-03 is Wednesday; ISO week is 2026-06-01 (Mon) .. 2026-06-07 (Sun).
        let initial = build_review(&db, "local", "2026-06-03", 1_780_444_800, &[1, 3, 7])?;
        let boss = &initial["boss"];
        assert_eq!(boss["startsOn"], "2026-06-01");
        assert_eq!(boss["endsOn"], "2026-06-07");
        assert_eq!(boss["totalStages"], 3);
        assert_eq!(boss["completedStages"], 0);
        assert_eq!(boss["defeated"], false);
        let stage1 = boss["stages"][0]["slug"].as_str().expect("stage 1 slug");
        let stage2 = boss["stages"][1]["slug"].as_str().expect("stage 2 slug");
        let stage3 = boss["stages"][2]["slug"].as_str().expect("stage 3 slug");
        assert_eq!(boss["nextSlug"], stage1);

        // Previous week's solve sets everSolved but does not defeat this week's boss.
        insert_submit(&db, "local", "old-stage1", stage1, "accepted", "2026-05-25")?;
        let with_old = build_review(&db, "local", "2026-06-03", 1_780_444_800, &[1, 3, 7])?;
        assert_eq!(with_old["boss"]["completedStages"], 0);
        assert_eq!(with_old["boss"]["stages"][0]["completed"], false);
        assert_eq!(with_old["boss"]["stages"][0]["everSolved"], true);

        // Complete all 3 stages within the current week.
        for (i, slug) in [stage1, stage2, stage3].into_iter().enumerate() {
            insert_submit(
                &db,
                "local",
                &format!("boss-{i}"),
                slug,
                "accepted",
                "2026-06-03",
            )?;
        }
        let defeated = build_review(&db, "local", "2026-06-03", 1_780_445_000, &[1, 3, 7])?;
        assert_eq!(defeated["boss"]["completedStages"], 3);
        assert_eq!(defeated["boss"]["defeated"], true);
        assert!(defeated["boss"]["nextSlug"].is_null());

        // Deterministic replay produces the same totals.
        let replayed = build_review(&db, "local", "2026-06-03", 1_780_445_000, &[1, 3, 7])?;
        assert_eq!(defeated, replayed);
        Ok(())
    }

    fn calendar_day<'a>(view: &'a Value, date: &str) -> &'a Value {
        view["calendar"]
            .as_array()
            .expect("calendar")
            .iter()
            .find(|entry| entry["date"] == date)
            .expect("expected date in 28-day calendar")
    }

    #[test]
    fn future_dates_do_not_count_as_activity_today_and_stay_on_recorded_day() -> Result<(), Fault> {
        let (_dir, db) = open_test_db("local")?;
        // Recorded on 2026-03-12 before traveling west / rolling local date back to 2026-03-11.
        let epoch_mar_11: i64 =
            db.query_row("SELECT unixepoch('2026-03-11 22:00:00', 'utc')", [], |r| {
                r.get(0)
            })?;
        insert_attempt(
            &db,
            &SeedAttempt {
                profile: "local",
                attempt_id: "future-only",
                operation: "submit",
                slug: "two-sum",
                language: "rust",
                verdict: Some("accepted"),
                submitted_on: Some("2026-03-12"),
                updated_at: epoch_mar_11,
            },
        )?;

        let future_only = build_review(&db, "local", "2026-03-11", epoch_mar_11 + 60, &[1, 3])?;
        assert_eq!(future_only["streak"], 0);
        assert_eq!(future_only["due"], json!([]));
        assert_eq!(future_only["upcoming"][0]["lastSolvedOn"], "2026-03-12");
        assert_eq!(future_only["upcoming"][0]["dueOn"], "2026-03-13");
        assert_eq!(future_only["upcoming"][0]["dueInDays"], 2);
        let cal_today = calendar_day(&future_only, "2026-03-11");
        assert_eq!(cal_today["accepted"], 0);
        assert_eq!(cal_today["submissions"], 0);
        assert_eq!(cal_today["problems"], 0);
        assert!(
            future_only["calendar"]
                .as_array()
                .expect("calendar")
                .iter()
                .all(|day| day["date"] != "2026-03-12" && day["submissions"] == 0)
        );

        // Adding yesterday's solve gives streak = 1; future 2026-03-12 still adds no today activity.
        insert_submit(
            &db,
            "local",
            "yesterday",
            "contains-duplicate",
            "accepted",
            "2026-03-10",
        )?;
        let with_yesterday = build_review(&db, "local", "2026-03-11", epoch_mar_11 + 120, &[1, 3])?;
        assert_eq!(with_yesterday["streak"], 1);
        assert_eq!(calendar_day(&with_yesterday, "2026-03-10")["accepted"], 1);
        assert_eq!(calendar_day(&with_yesterday, "2026-03-11")["accepted"], 0);

        // Solving today gives streak = 2 (yesterday + today), never 3 from future 2026-03-12.
        insert_submit(
            &db,
            "local",
            "today",
            "valid-anagram",
            "accepted",
            "2026-03-11",
        )?;
        let with_today = build_review(&db, "local", "2026-03-11", epoch_mar_11 + 180, &[1, 3])?;
        assert_eq!(with_today["streak"], 2);
        assert_eq!(calendar_day(&with_today, "2026-03-11")["accepted"], 1);
        assert_eq!(calendar_day(&with_today, "2026-03-11")["problems"], 1);

        // Once local date advances to 2026-03-12, the future submission lands on 2026-03-12.
        let next_day = build_review(&db, "local", "2026-03-12", epoch_mar_11 + 86_400, &[1, 3])?;
        assert_eq!(next_day["streak"], 3);
        assert_eq!(calendar_day(&next_day, "2026-03-10")["accepted"], 1);
        assert_eq!(calendar_day(&next_day, "2026-03-11")["accepted"], 1);
        assert_eq!(calendar_day(&next_day, "2026-03-12")["accepted"], 1);
        Ok(())
    }

    #[test]
    fn travel_and_date_changes_keep_each_submission_on_recorded_local_day() -> Result<(), Fault> {
        let (_dir, db) = open_test_db("local")?;
        let (ep_mar_09, ep_mar_11, ep_mar_15): (i64, i64, i64) = db.query_row(
            "SELECT unixepoch('2026-03-09 01:00:00', 'utc'),
                    unixepoch('2026-03-11 00:05:00', 'utc'),
                    unixepoch('2026-03-15 20:00:00', 'utc')",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )?;

        // 1) Failed submit on 2026-03-08 (DST transition), verdict written on 2026-03-09 UTC.
        insert_attempt(
            &db,
            &SeedAttempt {
                profile: "local",
                attempt_id: "dst-wa",
                operation: "submit",
                slug: "two-sum",
                language: "rust",
                verdict: Some("wrong_answer"),
                submitted_on: Some("2026-03-08"),
                updated_at: ep_mar_09,
            },
        )?;
        // 2) Accepted submit on 2026-03-10, verdict written after UTC midnight on 2026-03-11.
        insert_attempt(
            &db,
            &SeedAttempt {
                profile: "local",
                attempt_id: "midnight-ac",
                operation: "submit",
                slug: "two-sum",
                language: "rust",
                verdict: Some("accepted"),
                submitted_on: Some("2026-03-10"),
                updated_at: ep_mar_11,
            },
        )?;
        // 3) Boss stage 2 solved on Monday 2026-03-16 before westward travel to Sunday 2026-03-15.
        insert_attempt(
            &db,
            &SeedAttempt {
                profile: "local",
                attempt_id: "next-week-west",
                operation: "submit",
                slug: "valid-parentheses",
                language: "python3",
                verdict: Some("accepted"),
                submitted_on: Some("2026-03-16"),
                updated_at: ep_mar_15,
            },
        )?;

        // Viewed on Sunday 2026-03-15: each submission stays on its recorded day, future
        // 2026-03-16 does not count as today's activity or complete the 2026-03-09..03-15 boss.
        let sunday = build_review(&db, "local", "2026-03-15", ep_mar_15 + 60, &[1, 3])?;
        assert_eq!(sunday["streak"], 0);
        assert_eq!(calendar_day(&sunday, "2026-03-08")["submissions"], 1);
        assert_eq!(calendar_day(&sunday, "2026-03-08")["accepted"], 0);
        assert_eq!(calendar_day(&sunday, "2026-03-09")["submissions"], 0);
        assert_eq!(calendar_day(&sunday, "2026-03-10")["submissions"], 1);
        assert_eq!(calendar_day(&sunday, "2026-03-10")["accepted"], 1);
        assert_eq!(calendar_day(&sunday, "2026-03-11")["submissions"], 0);
        assert_eq!(calendar_day(&sunday, "2026-03-15")["submissions"], 0);
        assert_eq!(sunday["boss"]["id"], "boss-2026-03-09");
        assert_eq!(sunday["boss"]["stages"][1]["completed"], false);
        assert_eq!(sunday["boss"]["stages"][1]["everSolved"], true);

        // Viewed on Monday 2026-03-16: 2026-03-16 is now today and completes the new week's boss,
        // while earlier submissions remain pinned to 2026-03-08 and 2026-03-10.
        let monday = build_review(&db, "local", "2026-03-16", ep_mar_15 + 86_400, &[1, 3])?;
        assert_eq!(monday["streak"], 1);
        assert_eq!(calendar_day(&monday, "2026-03-08")["submissions"], 1);
        assert_eq!(calendar_day(&monday, "2026-03-10")["accepted"], 1);
        assert_eq!(calendar_day(&monday, "2026-03-15")["submissions"], 0);
        assert_eq!(calendar_day(&monday, "2026-03-16")["accepted"], 1);
        assert_eq!(monday["boss"]["id"], "boss-2026-03-16");
        assert_eq!(monday["boss"]["stages"][1]["completed"], true);
        Ok(())
    }
}
