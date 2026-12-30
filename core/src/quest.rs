//! Local practice campaigns. Unlocks are derived from the current solve sets,
//! so undoing a manual completion cannot leave a stale unlock behind.

use std::collections::{HashMap, HashSet, VecDeque};

use serde::Deserialize;
use serde_json::{Value, json};

use crate::{Fault, problem_info};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Catalog<'a> {
    version: u32,
    id: &'a str,
    title: &'a str,
    levels: Vec<Level<'a>>,
    #[serde(default)]
    source_urls: HashMap<&'a str, &'a str>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Level<'a> {
    id: &'a str,
    title: &'a str,
    requires: Vec<&'a str>,
    problems: Vec<&'a str>,
    source_url: Option<&'a str>,
}

pub(crate) fn default_catalog() -> Value {
    serde_json::from_str(include_str!("../../fixtures/campaign.json"))
        .expect("built-in campaign must be valid JSON")
}

fn valid_name(id: &str, title: &str) -> bool {
    (1..=64).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
        && !title.trim().is_empty()
        && title.len() <= 128
        && !title.chars().any(char::is_control)
}

#[derive(Clone, Copy)]
enum Source<'a> {
    Import,
    Saved(&'a HashMap<String, Value>),
}

fn valid_legacy_url(url: &str) -> bool {
    url.len() <= 2048
        && url.starts_with("https://leetcode.com/")
        && url
            .bytes()
            .all(|b| b.is_ascii_graphic() && !matches!(b, b'\\' | b'"' | b'<' | b'>'))
}

fn valid_url(url: &str) -> bool {
    url.starts_with("https://leetcode.com/") && crate::learning::valid_url(url)
}

fn unique(values: &[&str]) -> bool {
    values.iter().collect::<HashSet<_>>().len() == values.len()
}

impl<'a> Catalog<'a> {
    fn parse(raw: &'a Value, policy: Source<'_>) -> Result<Self, Fault> {
        let malformed = || Fault(-32602, "Malformed campaign or level fields");
        if raw.to_string().len() > 64 * 1024 {
            return Err(Fault(-32602, "Campaign exceeds 64 KiB"));
        }
        let levels = raw["levels"].as_array().ok_or_else(malformed)?;
        if !(1..=128).contains(&levels.len()) || !levels.iter().all(Value::is_object) {
            return Err(Fault(-32602, "Expected 1 to 128 campaign levels"));
        }
        let catalog = Self::deserialize(raw).map_err(|_| malformed())?;
        if catalog.version != 1 {
            return Err(Fault(-32602, "Unsupported campaign version"));
        }
        if !valid_name(catalog.id, catalog.title) {
            return Err(Fault(-32602, "Invalid campaign ID or title"));
        }
        for level in &catalog.levels {
            if !valid_name(level.id, level.title) || level.problems.is_empty() {
                return Err(Fault(-32602, "Each level needs an ID, title and problems"));
            }
            if !unique(&level.requires) || !unique(&level.problems) {
                return Err(Fault(-32602, "Duplicate prerequisite or problem in level"));
            }
            if level.source_url.is_some_and(|url| match policy {
                Source::Import => !valid_url(url),
                Source::Saved(_) => !valid_legacy_url(url),
            }) {
                return Err(Fault(-32602, "Invalid LeetCode level link"));
            }
        }
        Ok(catalog)
    }

    // Process each prerequisite before its dependents, independent of file order.
    fn ordered(&self) -> Result<Vec<&Level<'a>>, Fault> {
        let mut children: HashMap<_, Vec<usize>> = self
            .levels
            .iter()
            .map(|level| (level.id, Vec::new()))
            .collect();
        if children.len() != self.levels.len() {
            return Err(Fault(-32602, "Duplicate campaign level ID"));
        }
        let mut remaining = Vec::new();
        let mut ready = VecDeque::new();
        for (index, level) in self.levels.iter().enumerate() {
            remaining.push(level.requires.len());
            if level.requires.is_empty() {
                ready.push_back(index);
            }
            for id in &level.requires {
                children
                    .get_mut(id)
                    .ok_or(Fault(-32602, "Unknown prerequisite level"))?
                    .push(index);
            }
        }
        let mut order = Vec::new();
        while let Some(index) = ready.pop_front() {
            let level = &self.levels[index];
            order.push(level);
            for &child in &children[level.id] {
                remaining[child] -= 1;
                if remaining[child] == 0 {
                    ready.push_back(child);
                }
            }
        }
        if order.len() != self.levels.len() {
            return Err(Fault(-32602, "Campaign contains a prerequisite cycle"));
        }
        Ok(order)
    }

    fn problem(
        &self,
        slug: &str,
        solved: bool,
        manual: bool,
        policy: Source<'_>,
    ) -> Result<Value, Fault> {
        let mut info = problem_info(slug)
            .or_else(|| match policy {
                Source::Import => None,
                Source::Saved(archived) => archived.get(slug).cloned(),
            })
            .ok_or(Fault(-32602, "Unknown campaign problem"))?;
        let direct = format!("https://leetcode.com/problems/{slug}/");
        let url = match self.source_urls.get(slug).copied() {
            None => direct.as_str(),
            Some(raw) => {
                let path = raw.split(['?', '#']).next().unwrap_or_default();
                let slug_ok = path.trim_end_matches('/') == direct.trim_end_matches('/');
                if valid_url(raw) && slug_ok {
                    raw
                } else if matches!(policy, Source::Saved(_)) && valid_legacy_url(raw) && slug_ok {
                    direct.as_str()
                } else if !slug_ok || !raw.starts_with("https://leetcode.com/") {
                    return Err(Fault(-32602, "LeetCode problem link must match its slug"));
                } else {
                    return Err(Fault(
                        -32602,
                        "Use a clean https://leetcode.com problem link without credentials or tokens",
                    ));
                }
            }
        };
        info["sourceUrl"] = url.into();
        info["solved"] = solved.into();
        info["manual"] = manual.into();
        Ok(info)
    }
}

pub(crate) fn validate(catalog: &Value) -> Result<(), Fault> {
    // Empty progress exercises every reference and maximizes the unmet lists.
    let empty = HashSet::new();
    render(catalog, &empty, &empty, Source::Import).map(drop)
}

pub(crate) fn snapshot(
    catalog: &Value,
    solved: &HashSet<String>,
    manual: &HashSet<String>,
    archived: &HashMap<String, Value>,
) -> Result<Value, Fault> {
    render(catalog, solved, manual, Source::Saved(archived))
}

fn render(
    catalog: &Value,
    solved: &HashSet<String>,
    manual: &HashSet<String>,
    policy: Source<'_>,
) -> Result<Value, Fault> {
    let campaign = Catalog::parse(catalog, policy)?;
    let mut titles = HashMap::new();
    let mut completed = HashSet::new();
    let mut seen = HashSet::new();
    let mut credited = HashSet::new();
    let mut levels = Vec::new();
    let mut state_headroom = 0;
    for level in campaign.ordered()? {
        titles.insert(level.id, level.title);
        let unmet: Vec<_> = level
            .requires
            .iter()
            .copied()
            .filter(|id| !completed.contains(id))
            .map(|id| titles[id])
            .collect();
        let mut count = 0;
        let mut problems = Vec::new();
        for &slug in &level.problems {
            seen.insert(slug);
            let accepted = solved.contains(slug);
            let marked = manual.contains(slug);
            problems.push(campaign.problem(slug, accepted, marked, policy)?);
            // Free practice is visible now, but only eligible levels earn credit.
            if unmet.is_empty() && (accepted || marked) {
                count += 1;
                credited.insert(slug);
            }
        }
        let state = if !unmet.is_empty() {
            "locked"
        } else if count == problems.len() {
            completed.insert(level.id);
            "completed"
        } else if count == 0 {
            "available"
        } else {
            "in_progress"
        };
        // A solve can lengthen the state label even as other fields shrink.
        state_headroom += "in_progress".len() - state.len();
        let mut row = json!({
            "id": level.id, "title": level.title, "state": state, "unmet": unmet,
            "completedProblems": count, "totalProblems": problems.len(), "problems": problems,
        });
        if let Some(url) = level.source_url.filter(|url| valid_url(url)) {
            row["sourceUrl"] = url.into();
        }
        levels.push(row);
    }
    if campaign.source_urls.keys().any(|slug| !seen.contains(slug)) {
        return Err(Fault(
            -32602,
            "Source link refers to a problem outside the campaign",
        ));
    }
    let board = json!({
        "version": campaign.version, "id": campaign.id, "title": campaign.title,
        "totalLevels": levels.len(), "completedLevels": completed.len(),
        "totalProblems": seen.len(), "completedProblems": credited.len(), "levels": levels,
    });
    // Repeated problems or prerequisites can expand a small catalog past the
    // editor's 1 MiB frame limit. Leave room for state changes and the envelope.
    if board.to_string().len() + state_headroom > 960 * 1024 {
        return Err(Fault(-32602, "Campaign is too large to display"));
    }
    Ok(board)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn snapshot(
        catalog: &Value,
        solved: &HashSet<String>,
        manual: &HashSet<String>,
    ) -> Result<Value, Fault> {
        super::snapshot(catalog, solved, manual, &HashMap::new())
    }

    #[test]
    fn eligible_solves_open_both_branches_and_join_at_checkpoint() -> Result<(), Fault> {
        let sample = default_catalog();
        let mut solved = HashSet::new();
        let manual = HashSet::new();
        let start = snapshot(&sample, &solved, &manual)?;
        assert_eq!(start["totalLevels"], 4);
        assert_eq!(start["totalProblems"], 5);
        assert_eq!(start["levels"][0]["state"], "available");
        assert_eq!(start["levels"][1]["unmet"], json!(["Arrays"]));
        assert_eq!(start["levels"][3]["unmet"], json!(["Hash maps", "Stacks"]));

        solved.insert("two-sum".into());
        assert_eq!(
            snapshot(&sample, &solved, &manual)?["levels"][0]["state"],
            "in_progress"
        );
        solved.insert("contains-duplicate".into());
        let branches = snapshot(&sample, &solved, &manual)?;
        assert_eq!(branches["levels"][0]["state"], "completed");
        assert_eq!(branches["levels"][1]["state"], "available");
        assert_eq!(branches["levels"][2]["state"], "available");
        solved.insert("valid-anagram".into());
        let half = snapshot(&sample, &solved, &manual)?;
        assert_eq!(half["levels"][3]["state"], "locked");
        assert_eq!(half["levels"][3]["unmet"], json!(["Stacks"]));
        solved.insert("valid-parentheses".into());
        let checkpoint = snapshot(&sample, &solved, &manual)?;
        assert_eq!(checkpoint["completedLevels"], 3);
        assert_eq!(checkpoint["levels"][3]["state"], "available");
        Ok(())
    }

    #[test]
    fn early_solves_cascade_only_when_eligible_even_in_reverse_order() -> Result<(), Fault> {
        let mut sample = default_catalog();
        sample["levels"]
            .as_array_mut()
            .expect("level array")
            .reverse();
        let mut solved = HashSet::from(
            [
                "valid-parentheses",
                "valid-anagram",
                "group-anagrams",
                "two-sum",
            ]
            .map(String::from),
        );
        let locked = snapshot(&sample, &solved, &HashSet::new())?;
        assert_eq!(locked["completedProblems"], 1);
        assert_eq!(locked["completedLevels"], 0);
        assert_eq!(locked["levels"][3]["completedProblems"], 0);
        assert_eq!(locked["levels"][3]["problems"][0]["solved"], true);
        let mut manual = HashSet::from(["contains-duplicate".into()]);
        let finished = snapshot(&sample, &solved, &manual)?;
        assert_eq!(finished["completedProblems"], 5);
        assert_eq!(finished["completedLevels"], 4);
        assert_eq!(finished["levels"][0]["problems"][0]["manual"], true);
        assert_eq!(finished["levels"][0]["problems"][0]["solved"], false);
        manual.clear();
        assert_eq!(snapshot(&sample, &solved, &manual)?, locked);
        solved.insert("contains-duplicate".into());
        assert_eq!(snapshot(&sample, &solved, &manual)?["completedLevels"], 4);
        Ok(())
    }

    #[test]
    fn repeated_membership_counts_once_and_preserves_link_context() -> Result<(), Fault> {
        let mut sample = default_catalog();
        let source = "https://leetcode.com/problems/two-sum/?envId=example&envType=problem-list-v2";
        sample["sourceUrls"] = json!({"two-sum": source});
        sample["levels"][0]["sourceUrl"] = json!("https://leetcode.com/quest/");
        sample["levels"][1]["problems"] = json!(["two-sum"]);
        validate(&sample)?;
        let solved = HashSet::from(["two-sum".into(), "contains-duplicate".into()]);
        let view = snapshot(&sample, &solved, &solved)?;
        assert_eq!(view["totalProblems"], 4);
        assert_eq!(view["completedProblems"], 2);
        assert_eq!(view["completedLevels"], 2);
        assert_eq!(
            view["levels"][0]["sourceUrl"],
            sample["levels"][0]["sourceUrl"]
        );
        let problem = &view["levels"][1]["problems"][0];
        assert_eq!(problem["id"], 1);
        assert_eq!(problem["sourceUrl"], source);
        assert_eq!(problem["manual"], true);
        assert_eq!(problem["solved"], true);
        assert_eq!(
            view["levels"][3]["problems"][0]["sourceUrl"],
            "https://leetcode.com/problems/group-anagrams/"
        );
        Ok(())
    }

    #[test]
    fn invalid_fields_references_duplicates_and_cycles_fail_closed() {
        for (field, replacement) in [
            ("/version", json!(2)),
            ("/id", json!("")),
            ("/title", json!("bad\nheading")),
            ("/levels", json!([])),
            ("/levels/0", json!(["arrays", "Arrays", [], ["two-sum"]])),
            ("/levels/0/id", json!("stacks")),
            ("/levels/0/requires", json!(["checkpoint"])),
            ("/levels/1/requires", json!(["arrays", "arrays"])),
            ("/levels/2/requires", json!(["unknown"])),
            ("/levels/2/requires", json!(["stacks"])),
            ("/levels/2/requires", json!(["checkpoint"])),
            ("/levels/3/problems", json!([])),
            ("/levels/3/problems", json!(["unknown"])),
            ("/levels/3/problems", json!(["two-sum", "two-sum"])),
            ("/levels/3/problems", json!([1])),
        ] {
            let mut bad = default_catalog();
            *bad.pointer_mut(field).expect("field in sample") = replacement;
            assert!(validate(&bad).is_err(), "accepted {bad}");
        }
        let mut bad = default_catalog();
        bad["levels"][0]["prerequisites"] = json!(["typo"]);
        assert!(validate(&bad).is_err());
    }

    #[test]
    fn mismatched_or_untrusted_source_links_are_rejected() {
        let mut sample = default_catalog();
        for url in [
            "https://leetcode.com/problems/another/",
            "https://leetcode.com.example.com/problems/two-sum/",
            "https://leetcode.com/problems/two-sum/?bad\nline",
            "file:///tmp/problem",
        ] {
            sample["sourceUrls"] = json!({"two-sum": url});
            assert!(validate(&sample).is_err());
        }
        sample["sourceUrls"] = json!({"missing":"https://leetcode.com/problems/missing/"});
        assert!(validate(&sample).is_err());
        sample["sourceUrls"] = json!({});
        sample["levels"][0]["sourceUrl"] = json!("javascript:invalid");
        assert!(validate(&sample).is_err());
    }

    #[test]
    fn bounded_imports_also_fit_the_editor_response_limit() {
        let mut sample = default_catalog();
        sample["title"] = json!("x".repeat(64 * 1024));
        assert_eq!(
            validate(&sample).expect_err("input limit").1,
            "Campaign exceeds 64 KiB"
        );
        sample["title"] = json!("many");
        let slugs = [
            "contains-duplicate",
            "two-sum",
            "valid-parentheses",
            "valid-anagram",
            "group-anagrams",
        ];
        let levels: Vec<_> = (0..128)
            .map(|i| {
                json!({
                    "id": i.to_string(), "title": "Test", "requires": [], "problems": slugs,
                })
            })
            .collect();
        sample["levels"] = json!(levels);
        for slug in slugs {
            sample["sourceUrls"][slug] = json!(format!(
                "https://leetcode.com/problems/{slug}/?q={}",
                "x".repeat(1700)
            ));
        }
        assert_eq!(
            validate(&sample).expect_err("output limit").1,
            "Campaign is too large to display"
        );
    }

    #[test]
    fn sensitive_campaign_urls_are_rejected_on_import_while_safe_context_is_retained()
    -> Result<(), Fault> {
        let mut sample = default_catalog();
        for bad_problem_url in [
            "https://leetcode.com/problems/two-sum/?code=demo",
            "https://leetcode.com/problems/two-sum/?envId=demo&code=demo",
            "https://leetcode.com/problems/two-sum/?token=demo",
            "https://leetcode.com/problems/two-sum/?access_token=demo",
            "https://leetcode.com/problems/two-sum/?LEETCODE_SESSION=demo",
            "https://leetcode.com/problems/two-sum/#access_token=demo",
            "https://leetcode.com/problems/two-sum/?x=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.sig1234",
            "https://www.leetcode.com/problems/two-sum/",
            "https://leetcode.com/problems/valid-anagram/?envId=demo",
        ] {
            sample["sourceUrls"] = json!({"two-sum": bad_problem_url});
            assert!(
                validate(&sample).is_err(),
                "must reject problem URL {bad_problem_url:?}"
            );
        }

        sample["sourceUrls"] = json!({});
        for bad_level_url in [
            "https://leetcode.com/quest/?code=demo",
            "https://leetcode.com/quest/?token=demo",
            "https://leetcode.com/quest/#access_token=demo",
            "https://leetcode.com/quest/../accounts/",
            "https://leetcode.com/quest/%2e%2e/accounts/",
            "https://www.leetcode.com/quest/",
        ] {
            sample["levels"][0]["sourceUrl"] = json!(bad_level_url);
            assert!(
                validate(&sample).is_err(),
                "must reject level URL {bad_level_url:?}"
            );
        }

        // Safe LeetCode quest context (envId, envType, fragment) is retained.
        let safe_problem = "https://leetcode.com/problems/two-sum/?envId=demo-plan&envType=problem-list-v2#description";
        let safe_level = "https://leetcode.com/quest/?envId=demo-plan&envType=quest-v1";
        sample["sourceUrls"] = json!({"two-sum": safe_problem});
        sample["levels"][0]["sourceUrl"] = json!(safe_level);
        validate(&sample)?;
        let view = snapshot(&sample, &HashSet::new(), &HashSet::new())?;
        assert_eq!(view["levels"][0]["sourceUrl"], safe_level);
        assert_eq!(view["levels"][0]["problems"][1]["sourceUrl"], safe_problem);

        // End-to-end restart check: quest.import rejects ?code=demo and never persists it.
        let temp = tempfile::tempdir().expect("tempdir");
        let db_path = temp.path().join("quest-privacy.db");
        let call = |session: &mut crate::Session, method: &str, params: &Value| {
            let msg = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
            session
                .handle_line(msg.to_string().as_bytes())
                .expect("rpc reply")
        };
        {
            let mut session = crate::Session::with_database(db_path.clone());
            call(&mut session, "initialize", &json!({"protocolVersion": 1}));
            let mut bad_catalog = default_catalog();
            bad_catalog["sourceUrls"] =
                json!({"two-sum": "https://leetcode.com/problems/two-sum/?code=demo"});
            let reply = call(
                &mut session,
                "quest.import",
                &json!({"catalog": bad_catalog}),
            );
            assert_eq!(reply["error"]["code"], -32602);
        }
        let mut restarted = crate::Session::with_database(db_path);
        call(&mut restarted, "initialize", &json!({"protocolVersion": 1}));
        let reloaded = call(&mut restarted, "quest.get", &json!({}));
        assert!(!reloaded.to_string().contains("code=demo"));
        assert_eq!(
            reloaded["result"]["levels"][0]["problems"][1]["sourceUrl"],
            "https://leetcode.com/problems/two-sum/"
        );
        Ok(())
    }

    #[test]
    fn existing_stored_campaign_with_sensitive_urls_recovers_without_emitting_secrets() {
        let temp = tempfile::tempdir().expect("tempdir");
        let db_path = temp.path().join("legacy-quest.db");
        let call = |session: &mut crate::Session, method: &str, params: &Value| {
            let msg = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
            session
                .handle_line(msg.to_string().as_bytes())
                .expect("rpc reply")
        };
        let safe_problem =
            "https://leetcode.com/problems/contains-duplicate/?envId=safe&envType=problem-list-v2";
        let safe_level = "https://leetcode.com/quest/?envId=safe&envType=quest-v1";
        {
            let mut session = crate::Session::with_database(db_path.clone());
            call(&mut session, "initialize", &json!({"protocolVersion": 1}));
        }
        // Seed a legacy stored catalog as an older preview could have written before validation.
        let mut legacy = default_catalog();
        legacy["sourceUrls"] = json!({
            "two-sum": "https://leetcode.com/problems/two-sum/?code=demo",
            "contains-duplicate": safe_problem,
        });
        legacy["levels"][0]["sourceUrl"] = json!("https://leetcode.com/quest/?token=demo-secret");
        legacy["levels"][1]["sourceUrl"] = json!(safe_level);
        {
            let db = rusqlite::Connection::open(&db_path).expect("open db");
            db.execute(
                "UPDATE profiles SET catalog = ?1 WHERE name = 'local'",
                [legacy.to_string()],
            )
            .expect("write legacy catalog");
        }

        let mut restarted = crate::Session::with_database(db_path);
        call(&mut restarted, "initialize", &json!({"protocolVersion": 1}));

        // quest.get and dashboard.get remain usable and never emit sensitive URLs.
        let board = call(&mut restarted, "quest.get", &json!({}));
        assert!(board.get("result").is_some(), "quest.get failed: {board}");
        let board_text = board.to_string();
        assert!(!board_text.contains("code=demo"));
        assert!(!board_text.contains("token=demo-secret"));
        assert!(board["result"]["levels"][0].get("sourceUrl").is_none());
        assert_eq!(board["result"]["levels"][1]["sourceUrl"], safe_level);
        assert_eq!(
            board["result"]["levels"][0]["problems"][0]["sourceUrl"],
            safe_problem
        );
        assert_eq!(
            board["result"]["levels"][0]["problems"][1]["sourceUrl"],
            "https://leetcode.com/problems/two-sum/"
        );

        let dash = call(&mut restarted, "dashboard.get", &json!({}));
        assert!(dash.get("result").is_some(), "dashboard.get failed: {dash}");
        assert!(!dash.to_string().contains("code=demo"));
        assert!(!dash.to_string().contains("token=demo-secret"));

        // User can still recover via quest.reset without errors.
        let reset = call(&mut restarted, "quest.reset", &json!({}));
        assert!(reset.get("result").is_some(), "quest.reset failed: {reset}");
        assert!(!reset.to_string().contains("code=demo"));
    }
}
