//! The local problem registry and the invariants shared by every practice view.

use std::{collections::HashSet, sync::LazyLock};

use serde_json::{Value, json};

pub(super) const LANGUAGES: &[&str] = &["rust", "python3", "golang"];

pub(super) static PROBLEMS: LazyLock<Vec<Value>> = LazyLock::new(|| {
    let entries = [
        include_str!("../../fixtures/two-sum.json"),
        include_str!("../../fixtures/contains-duplicate.json"),
        include_str!("../../fixtures/valid-anagram.json"),
        include_str!("../../fixtures/valid-parentheses.json"),
        include_str!("../../fixtures/group-anagrams.json"),
        include_str!("../../fixtures/is-subsequence.json"),
    ]
    .into_iter()
    .map(|raw| serde_json::from_str(raw).expect("valid bundled JSON"))
    .collect::<Vec<_>>();
    validate(&entries).expect("invalid built-in problem catalog");
    entries
});

pub(super) fn valid_slug(slug: &str) -> bool {
    slug.len() <= 140
        && slug.bytes().any(|b| b.is_ascii_lowercase())
        && slug.split('-').all(|word| {
            !word.is_empty()
                && word
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        })
}

/// A saved registry row can outlive its runnable fixture. Keep its identity,
/// but do not fabricate a difficulty, starter, or a local judge.
pub(super) fn archived(id: i64, slug: &str) -> Option<Value> {
    (id > 0 && valid_slug(slug)).then(|| {
        json!({
            "id":id, "slug":slug, "title":format!("{slug} (archived)"),
            "difficulty":"Unavailable", "archived":true,
        })
    })
}

fn text(value: &Value) -> Result<&str, &'static str> {
    value
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .ok_or("missing catalog text")
}

fn validate(entries: &[Value]) -> Result<(), &'static str> {
    if entries.is_empty() {
        return Err("empty catalog");
    }
    let mut ids = HashSet::new();
    let mut slugs = HashSet::new();
    for entry in entries {
        let id = entry["id"].as_i64().ok_or("missing problem ID")?;
        let slug = text(&entry["slug"])?;
        if id <= 0 || !ids.insert(id) || !valid_slug(slug) || !slugs.insert(slug) {
            return Err("invalid or duplicate problem identity");
        }
        if !matches!(text(&entry["difficulty"])?, "Easy" | "Medium" | "Hard") {
            return Err("unknown difficulty");
        }
        text(&entry["title"])?;
        text(&entry["description"])?;
        for &language in LANGUAGES {
            text(&entry["starterCode"][language])?;
        }
        let topics = entry["topics"].as_array().ok_or("missing topics")?;
        let mut seen = HashSet::new();
        for topic in topics {
            if !seen.insert(text(topic)?) {
                return Err("duplicate topic");
            }
        }
        if seen.is_empty() {
            return Err("empty topics");
        }
        crate::runner::validate_cases(slug, entry)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn catalog_rejects_inconsistent_exercises_before_seeding_progress() {
        let original = &PROBLEMS[0];
        for (field, bad) in [
            ("id", json!(0)),
            ("id", PROBLEMS[1]["id"].clone()),
            ("slug", PROBLEMS[1]["slug"].clone()),
            ("slug", json!("../two-sum")),
            ("difficulty", json!("unknown")),
            ("starterCode", json!({"python3":"pass"})),
            ("description", json!("   ")),
            ("topics", json!([])),
            ("topics", json!(["Arrays", "Arrays"])),
            ("testInput", json!("not a case")),
            ("expectedOutput", json!("[0,0]")),
            ("suite", json!([])),
            ("suite", json!(["[1]\n4"])),
            ("suite", json!(["[2,7]\n9\n[4,4]\n8"])),
        ] {
            let mut broken = original.clone();
            broken[field] = bad;
            assert!(validate(&[broken, PROBLEMS[1].clone()]).is_err(), "{field}");
        }
    }
}
