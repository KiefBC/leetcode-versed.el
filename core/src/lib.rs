mod attempts;
mod catalog;
mod collections;
mod dashboard;
mod learning;
mod progress;
mod quest;
mod review;
mod runner;
mod sessions;
mod snapshot;

pub use runner::sandbox_build_command;
pub use snapshot::copy_verified as copy_snapshot;

use std::path::PathBuf;

use attempts::Attempts;
use catalog::PROBLEMS;
use progress::QuestChange;
use serde_json::{Value, json};

const PROTOCOL_VERSION: u64 = 1;
const METHODS: &[&str] = &[
    "problem.get",
    "attempt.start",
    "attempt.status",
    "attempt.cancel",
    "progress.get",
    "quest.get",
    "quest.import",
    "quest.reset",
    "quest.manual",
    "dashboard.get",
    "collections.get",
    "collections.update",
    "review.get",
    "sessions.get",
    "sessions.start",
    "sessions.finish",
    "learning.get",
    "learning.update",
];

fn mutates(method: &str) -> bool {
    matches!(
        method,
        "attempt.start"
            | "attempt.cancel"
            | "quest.import"
            | "quest.reset"
            | "quest.manual"
            | "problem.get"
            | "collections.update"
            | "sessions.start"
            | "sessions.finish"
            | "learning.update"
    )
}

/// Process policy. A request cannot opt out of the sandbox or re-enable execution.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub enum Execution {
    #[default]
    Sandbox,
    TrustedLocal,
    TrackingOnly,
}

impl Execution {
    fn name(self) -> &'static str {
        match self {
            Self::Sandbox => "sandbox",
            Self::TrustedLocal => "trusted-local",
            Self::TrackingOnly => "tracking-only",
        }
    }
}

/// A single editor connection. The fixture provider has no account or network access.
#[derive(Default)]
pub struct Session {
    database: Option<PathBuf>,
    attempts: Option<Attempts>,
    initialized: bool,
    execution: Execution,
}

#[derive(Debug)]
struct Fault(i32, &'static str);

impl Fault {
    fn response(&self, id: &Value) -> Value {
        json!({"jsonrpc": "2.0", "id": id, "error": {"code": self.0, "message": self.1}})
    }
}

impl Session {
    /// Disable new executions for the lifetime of this connection.
    /// RPC clients cannot change this process-level policy.
    #[must_use]
    pub fn tracking_only(self) -> Self {
        self.with_execution(Execution::TrackingOnly)
    }

    /// Choose a policy before the first initialization. Tracking only always wins.
    #[must_use]
    pub fn with_execution(mut self, policy: Execution) -> Self {
        if policy == Execution::TrackingOnly
            || (self.attempts.is_none() && self.execution != Execution::TrackingOnly)
        {
            self.execution = policy;
        }
        self
    }

    /// Persist local practice in a database selected by the host process.
    /// The default session stores attempts in memory only.
    #[must_use]
    pub fn with_database(path: PathBuf) -> Self {
        Self {
            database: Some(path),
            ..Self::default()
        }
    }

    /// Decode one JSON-RPC frame. Notifications do not produce a response.
    pub fn handle_line(&mut self, line: &[u8]) -> Option<Value> {
        match serde_json::from_slice(line) {
            Err(_) => Some(Fault(-32700, "Parse error").response(&Value::Null)),
            Ok(Value::Array(batch)) if !batch.is_empty() => {
                let replies: Vec<_> = batch.iter().filter_map(|r| self.request(r)).collect();
                (!replies.is_empty()).then_some(Value::Array(replies))
            }
            Ok(request) => self.request(&request),
        }
    }

    fn request(&mut self, request: &Value) -> Option<Value> {
        let invalid = || Some(Fault(-32600, "Invalid request").response(&Value::Null));
        let Some(method) = request["method"].as_str() else {
            return invalid();
        };
        let id = request.get("id");
        if request["jsonrpc"] != "2.0"
            || matches!(
                id,
                Some(Value::Bool(_) | Value::Array(_) | Value::Object(_))
            )
            || request
                .get("params")
                .is_some_and(|p| !p.is_object() && !p.is_array())
        {
            return invalid();
        }

        // Execution and changes to progress must be explicitly acknowledged.
        if mutates(method) && id.is_none_or(Value::is_null) {
            return id.map(|id| Fault(-32600, "Expected a request ID").response(id));
        }
        let outcome = self.dispatch(method, &request["params"]);
        let id = id?;
        Some(match outcome {
            Ok(result) => json!({"jsonrpc": "2.0", "id": id, "result": result}),
            Err(fault) => fault.response(id),
        })
    }

    fn dispatch(&mut self, method: &str, params: &Value) -> Result<Value, Fault> {
        match method {
            "initialize" => {
                self.initialized = false;
                let version = params["protocolVersion"]
                    .as_u64()
                    .ok_or(Fault(-32602, "Expected a numeric protocolVersion"))?;
                if version != PROTOCOL_VERSION {
                    return Err(Fault(-32001, "Unsupported protocol version"));
                }
                let profile = match params.get("profile") {
                    None => "local",
                    Some(Value::String(name))
                        if !name.is_empty()
                            && name.len() <= 64
                            && name
                                .bytes()
                                .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c)) =>
                    {
                        name
                    }
                    _ => {
                        return Err(Fault(
                            -32602,
                            "Use 1-64 letters, digits, dots, underscores or hyphens for a profile",
                        ));
                    }
                };
                if let Some(practice) = &self.attempts {
                    if practice.profile()? != profile {
                        return Err(Fault(-32602, "Restart the core to change profiles"));
                    }
                } else {
                    self.attempts = Some(Attempts::open(self.database.as_deref(), profile)?);
                }
                self.initialized = true;
                Ok(json!({
                    "protocolVersion": PROTOCOL_VERSION,
                    "version": env!("CARGO_PKG_VERSION"),
                    "provider": "fixture",
                    "profile": profile,
                    "executionMode": self.execution.name(),
                    "trackingOnly": self.execution == Execution::TrackingOnly,
                    "capabilities": METHODS.iter().copied()
                        .filter(|&m| self.execution != Execution::TrackingOnly || m != "attempt.start")
                        .collect::<Vec<_>>()
                }))
            }
            _ if !self.initialized => Err(Fault(-32002, "Initialize the core first")),
            "dashboard.get" => self.practice()?.dashboard(),
            "problem.get" => self
                .practice()?
                .problem(string(params, "slug")?, string(params, "language")?),
            "progress.get" => self.practice()?.summary(string(params, "slug")?),
            "quest.get" => self.practice()?.quest(QuestChange::Read),
            "quest.import" => self
                .practice()?
                .quest(QuestChange::Replace(&params["catalog"])),
            "quest.reset" => {
                if !params.is_null() && !params.as_object().is_some_and(serde_json::Map::is_empty) {
                    return Err(Fault(-32602, "Unexpected parameters for quest.reset"));
                }
                self.practice()?
                    .quest(QuestChange::Replace(&quest::default_catalog()))
            }
            "quest.manual" => self.practice()?.quest(QuestChange::Manual {
                slug: string(params, "slug")?,
                completed: params["completed"]
                    .as_bool()
                    .ok_or(Fault(-32602, "Expected a completed boolean"))?,
            }),
            "attempt.start" if self.execution == Execution::TrackingOnly => Err(Fault(
                -32014,
                "Tracking only. Local execution is disabled for this process.",
            )),
            "attempt.start" => {
                let execution = self.execution;
                self.practice()?.begin(params, execution)
            }
            "attempt.status" | "attempt.cancel" => self
                .practice()?
                .status(string(params, "attemptId")?, method == "attempt.cancel"),
            _ => self.practice()?.activity(method, params),
        }
    }

    fn practice(&mut self) -> Result<&mut Attempts, Fault> {
        self.attempts
            .as_mut()
            .ok_or(Fault(-32002, "Initialize the core first"))
    }
}

fn string<'a>(params: &'a Value, name: &str) -> Result<&'a str, Fault> {
    params[name]
        .as_str()
        .ok_or(Fault(-32602, "Missing or invalid parameter"))
}

fn fixture(slug: &str) -> Option<&'static Value> {
    PROBLEMS.iter().find(|problem| problem["slug"] == slug)
}

fn problem_info(slug: &str) -> Option<Value> {
    fixture(slug).map(brief)
}

fn brief(problem: &Value) -> Value {
    json!({
        "id": problem["id"], "slug": problem["slug"], "title": problem["title"],
        "difficulty": problem["difficulty"],
    })
}

// Only resolve a direct reference to a local fixture. A URL is never fetched.
fn resolve_problem(reference: &str) -> Option<&'static Value> {
    if reference.len() > 2048 {
        return None;
    }
    if reference.bytes().all(|b| b.is_ascii_digit()) {
        let id: u64 = reference.parse().ok()?;
        return PROBLEMS.iter().find(|problem| problem["id"] == id);
    }
    if catalog::valid_slug(reference) {
        return fixture(reference);
    }
    fixture(learning::problem_slug(reference)?)
}

fn fixture_problem(reference: &str, language: &str) -> Result<Value, Fault> {
    let mut problem = resolve_problem(reference)
        .ok_or(Fault(
            -32004,
            "Problem unavailable offline. Use + in Problems to track a LeetCode link manually.",
        ))?
        .clone();
    let template = problem["starterCode"][language]
        .as_str()
        .filter(|text| !text.trim().is_empty())
        .ok_or(Fault(
            -32602,
            "Starter unavailable. Choose rust, python3 or golang.",
        ))?;
    problem["starterCode"] = template.into();
    problem
        .as_object_mut()
        .expect("validated problem")
        .remove("suite");
    problem["language"] = language.into();
    Ok(problem)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(session: &mut Session, method: &str, params: &Value) -> Value {
        let message = json!({"jsonrpc":"2.0", "id":4, "method":method, "params":params});
        let reply = session
            .handle_line(message.to_string().as_bytes())
            .expect("request has id");
        assert_eq!(reply["id"], 4);
        assert_eq!(reply["jsonrpc"], "2.0");
        assert_ne!(reply.get("result").is_some(), reply.get("error").is_some());
        reply
    }

    #[test]
    fn practice_views_share_a_profile_and_writes_require_a_request_id() {
        let mut session = Session::default();
        let init = call(
            &mut session,
            "initialize",
            &json!({"protocolVersion":1,"profile":"ada"}),
        );
        for method in [
            "collections.get",
            "review.get",
            "sessions.get",
            "learning.get",
        ] {
            let reply = call(&mut session, method, &json!({}));
            assert_eq!(
                reply["result"]["profile"], "ada",
                "{method} failed: {reply}"
            );
            assert!(
                init["result"]["capabilities"]
                    .as_array()
                    .expect("methods")
                    .contains(&json!(method))
            );
        }
        for method in [
            "collections.update",
            "sessions.start",
            "sessions.finish",
            "learning.update",
        ] {
            let mut msg = json!({"jsonrpc":"2.0","method":method,"id":null});
            let reply = session
                .handle_line(msg.to_string().as_bytes())
                .expect("null id");
            assert_eq!(
                reply["error"]["code"], -32600,
                "{method} needs a real request ID"
            );
            msg.as_object_mut().expect("object").remove("id");
            assert!(session.handle_line(msg.to_string().as_bytes()).is_none());
        }
    }

    #[test]
    fn version_negotiation_gates_the_connection() {
        let mut session = Session::default();
        let lookup = json!({"slug":"two-sum", "language":"rust"});
        assert_eq!(
            call(&mut session, "problem.get", &lookup)["error"]["code"],
            -32002
        );
        for (params, code) in [(json!({}), -32602), (json!({"protocolVersion":2}), -32001)] {
            assert_eq!(
                call(&mut session, "initialize", &params)["error"]["code"],
                code
            );
            assert_eq!(
                call(&mut session, "problem.get", &lookup)["error"]["code"],
                -32002
            );
        }
        let reply = call(&mut session, "initialize", &json!({"protocolVersion":1}));
        assert_eq!(
            reply["result"],
            json!({
                "protocolVersion": 1, "provider": "fixture", "profile": "local",
                "trackingOnly": false, "executionMode": "sandbox",
                "capabilities": ["problem.get", "attempt.start", "attempt.status",
                                 "attempt.cancel", "progress.get", "quest.get",
                                 "quest.import", "quest.reset", "quest.manual", "dashboard.get",
                                 "collections.get", "collections.update", "review.get",
                                 "sessions.get", "sessions.start", "sessions.finish",
                                 "learning.get", "learning.update"],
                "version": env!("CARGO_PKG_VERSION")
            })
        );
        assert_eq!(
            call(&mut session, "problem.get", &lookup)["result"]["title"],
            "Two Sum"
        );
    }

    #[test]
    fn opening_a_reference_remembers_only_the_last_successful_problem() {
        let temp = tempfile::tempdir().expect("temporary database directory");
        let path = temp.path().join("practice.db");
        let mut session = Session::with_database(path.clone());
        let init = json!({"protocolVersion": 1, "profile":"alice"});
        call(&mut session, "initialize", &init);
        let dashboard = call(&mut session, "dashboard.get", &json!({}));
        assert_eq!(dashboard["result"]["profile"], "alice");
        assert_eq!(dashboard["result"]["provider"], "fixture");
        assert!(dashboard["result"]["refreshedAt"].is_i64());
        assert!(dashboard["result"]["resume"].is_null());
        assert_eq!(dashboard["result"]["recent"], json!([]));
        for (reference, lang, slug) in [
            ("217", "rust", "contains-duplicate"),
            (
                "https://leetcode.com/problems/two-sum/?envId=abc#example",
                "python3",
                "two-sum",
            ),
            (
                "https://leetcode.com/problems/valid-anagram/description/",
                "golang",
                "valid-anagram",
            ),
        ] {
            let query = json!({"slug":reference, "language":lang});
            let problem = call(&mut session, "problem.get", &query);
            assert_eq!(problem["result"]["slug"], slug);
            assert_eq!(problem["result"]["profile"], "alice");
            assert_eq!(problem["result"]["language"], lang);
            assert!(problem["result"]["starterCode"].is_string());
        }
        let missing = json!({"slug":"two-sum", "language":"unsupported"});
        assert_eq!(
            call(&mut session, "problem.get", &missing)["error"]["code"],
            -32602
        );
        let unknown = json!({"slug":"1234567", "language":"rust"});
        assert_eq!(
            call(&mut session, "problem.get", &unknown)["error"]["code"],
            -32004
        );
        drop(session);
        let mut other = Session::with_database(path.clone());
        call(&mut other, "initialize", &json!({"protocolVersion":1}));
        assert!(call(&mut other, "dashboard.get", &json!({}))["result"]["resume"].is_null());
        let mut restarted = Session::with_database(path);
        call(&mut restarted, "initialize", &init);
        let home = call(&mut restarted, "dashboard.get", &json!({}));
        let resume = &home["result"]["resume"];
        assert_eq!(resume["slug"], "valid-anagram");
        assert_eq!(resume["title"], "Valid Anagram");
        assert_eq!(resume["language"], "golang");
        assert_eq!(home["result"]["recent"], json!([]));
    }

    #[test]
    fn sixth_exercise_has_starters_and_exposes_only_its_example() {
        for (language, signature) in [
            ("rust", "fn is_subsequence("),
            ("python3", "def isSubsequence("),
            ("golang", "func isSubsequence("),
        ] {
            let problem = fixture_problem("392", language).expect("bundled exercise");
            assert_eq!(problem["slug"], "is-subsequence");
            assert_eq!(problem["topics"], json!(["Strings", "Two Pointers"]));
            assert!(
                problem["starterCode"]
                    .as_str()
                    .expect("starter")
                    .contains(signature)
            );
            assert_eq!(problem["expectedOutput"], "true");
            assert!(problem.get("suite").is_none());
        }
    }

    #[test]
    fn direct_lookup_rejects_untrusted_or_ambiguous_references() {
        assert!(
            resolve_problem("https://www.leetcode.com/problems/two-sum/?envId=arrays").is_some()
        );
        for input in [
            "",
            "+1",
            " 1",
            "1.0",
            "1\n",
            "99",
            "two-sum/",
            "http://leetcode.com/problems/two-sum/",
            "https://leetcode.com.example.org/problems/two-sum/",
            "https://leetcode.com@other.example/problems/two-sum/",
            "https://leetcode.com/problems/../two-sum/",
            "https://leetcode.com/problems/two-sum//",
            "https://leetcode.com/problems/two-sum/submissions/",
            "https://leetcode.com/problems/two-sum/?code=demo",
            "https://leetcode.com/problems/two-sum/?tok%65n=demo",
            "https://leetcode.com/problems/two-sum/?data=bad\\input",
        ] {
            assert!(resolve_problem(input).is_none(), "{input:?}");
        }
    }

    #[test]
    fn bad_import_preserves_saved_links_membership_and_completions() {
        let temp = tempfile::tempdir().expect("temporary database");
        let path = temp.path().join("tracker.db");
        let mut session = Session::with_database(path.clone());
        let init = json!({"protocolVersion": 1, "profile": "practice"});
        call(&mut session, "initialize", &init);
        let url = "https://leetcode.com/problems/two-sum/?envId=custom&envType=problem-list-v2";
        let catalog = json!({
            "id": "custom", "version": 1, "title": "Custom practice",
            "levels": [{"id":"start","title":"Start","requires":[],"problems":["two-sum"]}],
            "sourceUrls": {"two-sum": url}
        });
        let import = json!({"catalog":catalog});
        let imported = call(&mut session, "quest.import", &import);
        assert_eq!(imported["result"]["totalProblems"], 1);
        let outside = json!({"slug": "valid-anagram", "completed": true});
        assert_eq!(
            call(&mut session, "quest.manual", &outside)["error"]["code"],
            -32602
        );
        let mark = json!({"slug":"two-sum","completed":true});
        let saved = call(&mut session, "quest.manual", &mark);
        assert_eq!(saved["result"]["completedLevels"], 1);
        let mut broken = import.clone();
        broken["catalog"]["levels"][0]["requires"] = json!(["start"]);
        assert_eq!(
            call(&mut session, "quest.import", &broken)["error"]["code"],
            -32602
        );
        let silent_reset = json!({"jsonrpc":"2.0","method":"quest.reset"});
        assert!(
            session
                .handle_line(silent_reset.to_string().as_bytes())
                .is_none()
        );
        drop(session);

        let mut session = Session::with_database(path.clone());
        call(&mut session, "initialize", &init);
        let reloaded = call(&mut session, "quest.get", &json!({}));
        assert_eq!(saved, reloaded);
        assert_eq!(
            reloaded["result"]["levels"][0]["problems"][0]["sourceUrl"],
            url
        );
        let mut local = Session::with_database(path);
        call(&mut local, "initialize", &json!({"protocolVersion":1}));
        let fresh = call(&mut local, "quest.get", &json!({}));
        assert_eq!(fresh["result"]["totalProblems"], 5);
        assert_eq!(fresh["result"]["completedProblems"], 0);
        let reset = call(&mut session, "quest.reset", &json!({}));
        assert_eq!(reset["result"]["totalProblems"], 5);
        assert_eq!(reset["result"]["completedProblems"], 1);
        assert_eq!(reset["result"]["xp"], 0);
        let undo = json!({"slug":"two-sum","completed":false});
        assert_eq!(
            call(&mut session, "quest.manual", &undo)["result"]["completedProblems"],
            0
        );
    }

    #[test]
    fn newer_database_requests_a_matching_core_without_downgrade() {
        let dir = tempfile::tempdir().expect("scratch directory");
        let path = dir.path().join("future.db");
        let db = rusqlite::Connection::open(&path).expect("create scratch database");
        db.execute_batch("PRAGMA user_version = 99")
            .expect("future version");
        let init = call(
            &mut Session::with_database(path),
            "initialize",
            &json!({"protocolVersion": 1}),
        );
        assert_eq!(init["error"]["code"], -32010);
        assert!(
            init["error"]["message"]
                .as_str()
                .is_some_and(|s| s.contains("newer"))
        );
    }

    #[test]
    fn malformed_reset_preserves_the_imported_board() {
        let mut client = Session::default();
        call(&mut client, "initialize", &json!({"protocolVersion":1}));
        let mut campaign = quest::default_catalog();
        campaign["title"] = json!("Custom campaign");
        let original = call(&mut client, "quest.import", &json!({"catalog":campaign}));
        assert_eq!(original["result"]["title"], "Custom campaign");
        for invalid in [json!(["extra"]), json!({"profile":"other"}), json!([])] {
            let res = call(&mut client, "quest.reset", &invalid);
            assert_eq!(res["error"]["code"], -32602, "{res}");
            assert_eq!(call(&mut client, "quest.get", &json!({})), original);
        }
        let reply = client
            .handle_line(br#"{"jsonrpc":"2.0","id":1,"method":"quest.reset"}"#)
            .expect("reset accepts omitted parameters");
        assert_eq!(reply["result"]["title"], quest::default_catalog()["title"]);
    }

    #[test]
    fn manual_marks_can_be_removed_after_switching_campaigns() {
        let mut client = Session::default();
        call(&mut client, "initialize", &json!({"protocolVersion":1}));
        let mark = json!({"slug":"contains-duplicate","completed":true});
        let undo = json!({"slug":"contains-duplicate","completed":false});
        let tracker = json!({"slug":"contains-duplicate"});
        call(&mut client, "quest.manual", &mark);
        let mut catalog = quest::default_catalog();
        catalog["levels"][0]["problems"] = json!(["two-sum"]);
        let imported = call(&mut client, "quest.import", &json!({"catalog":catalog}));
        assert_eq!(imported["result"]["totalProblems"], 4);
        assert_eq!(
            call(&mut client, "progress.get", &tracker)["result"]["manual"],
            true
        );
        let cleared = call(&mut client, "quest.manual", &undo);
        assert_eq!(cleared, imported);
        let progress = call(&mut client, "progress.get", &tracker);
        assert!(progress["result"].get("manual").is_none());
        assert_eq!(progress["result"]["solved"], false);
        assert_eq!(
            call(&mut client, "quest.manual", &mark)["error"]["code"],
            -32602
        );
        assert_eq!(
            call(&mut client, "quest.manual", &undo)["error"]["code"],
            -32602
        );
    }

    #[test]
    fn profile_is_bound_to_a_connection() {
        let mut session = Session::default();
        let local = json!({"protocolVersion":1, "profile":"local"});
        call(&mut session, "initialize", &local);
        for profile in [json!("other"), json!(""), json!("a\nb"), json!(false)] {
            let init = json!({"protocolVersion":1, "profile":profile});
            assert_eq!(
                call(&mut session, "initialize", &init)["error"]["code"],
                -32602
            );
            assert_eq!(
                call(&mut session, "quest.get", &json!({}))["error"]["code"],
                -32002
            );
        }
        assert_eq!(
            call(&mut session, "initialize", &local)["result"]["profile"],
            "local"
        );
    }

    #[test]
    fn unavailable_operations_return_errors_instead_of_fabricated_results() {
        let mut session = Session::default();
        call(&mut session, "initialize", &json!({"protocolVersion":1}));
        for (method, params, code) in [
            ("submit", json!({}), -32601),
            ("problem.get", json!({"slug":"two-sum"}), -32602),
            (
                "problem.get",
                json!({"slug":"missing", "language":"rust"}),
                -32004,
            ),
            (
                "problem.get",
                json!({"slug":"two-sum", "language":"go"}),
                -32602,
            ),
        ] {
            assert_eq!(call(&mut session, method, &params)["error"]["code"], code);
        }
    }

    #[test]
    fn unacknowledged_or_invalid_commands_never_start_practice() {
        let mut session = Session::default();
        call(&mut session, "initialize", &json!({"protocolVersion":1}));
        let mut params = json!({
            "operation":"submit","slug":"two-sum","language":"rust",
            "attemptId":"example","code":"deliberately invalid"
        });
        let notification = json!({"jsonrpc":"2.0","method":"attempt.start","params":params});
        assert!(
            session
                .handle_line(notification.to_string().as_bytes())
                .is_none()
        );
        params["operation"] = json!("run");
        assert_eq!(
            call(&mut session, "attempt.start", &params)["error"]["code"],
            -32602
        );
        let summary = call(&mut session, "progress.get", &json!({"slug":"two-sum"}));
        assert!(summary["result"].get("latest").is_none());
    }

    #[test]
    fn cancellation_survives_restart_and_prevents_replay() {
        let tmp = tempfile::tempdir().expect("private test directory");
        let db = tmp.path().join("practice.db");
        let attempt = json!({
            "operation":"submit","slug":"two-sum","language":"rust","attemptId":"abort-1",
            "code":"impl Solution { fn two_sum(_: Vec<i32>, _: i32) -> Vec<i32> { loop { std::thread::park(); } } }"
        });
        let lookup = json!({"attemptId":"abort-1"});
        {
            // Keep this controlled blocking fixture alive for both polls on
            // hosts without Docker. The integration suite checks real workers.
            let mut session =
                Session::with_database(db.clone()).with_execution(Execution::TrustedLocal);
            call(&mut session, "initialize", &json!({"protocolVersion":1}));
            let first = call(&mut session, "attempt.start", &attempt);
            assert_eq!(first["result"]["state"], "pending");
            let a = call(&mut session, "attempt.status", &lookup);
            let b = call(&mut session, "attempt.status", &lookup);
            assert!(b["result"]["retryAfterMs"].as_u64() > a["result"]["retryAfterMs"].as_u64());
            let cancelled = call(&mut session, "attempt.cancel", &lookup);
            assert_eq!(cancelled["result"]["verdict"], "cancelled");
        }
        let mut session = Session::with_database(db);
        call(&mut session, "initialize", &json!({"protocolVersion":1}));
        let replay = call(&mut session, "attempt.start", &attempt);
        assert_eq!(replay["result"]["verdict"], "cancelled");
        assert_eq!(replay["result"]["progress"]["submissions"], 0);
        assert_eq!(replay["result"]["progress"]["solved"], false);
    }

    #[test]
    fn rejects_invalid_envelopes() {
        let mut session = Session::default();
        for request in [
            "null",
            "[]",
            r#"{"method":"initialize"}"#,
            r#"{"jsonrpc":"2.0", "id":false, "method":"initialize"}"#,
            r#"{"jsonrpc":"2.0", "id":2, "method":33}"#,
            r#"{"jsonrpc":"2.0", "params":false, "method":"initialize"}"#,
        ] {
            let reply = session
                .handle_line(request.as_bytes())
                .expect("invalid request error");
            assert_eq!(reply["id"], Value::Null);
            assert_eq!(reply["error"]["code"], -32600);
        }
    }

    #[test]
    fn notifications_are_silent_and_null_ids_still_receive_a_reply() {
        let mut session = Session::default();
        let init = br#"{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":1}}"#;
        assert!(session.handle_line(init).is_none());
        let batch = br#"[
            {"jsonrpc":"2.0","method":"unknown"},
            {"jsonrpc":"2.0","method":"unknown","id":null}
        ]"#;
        let replies = session.handle_line(batch).expect("one reply");
        assert_eq!(replies.as_array().expect("batch reply").len(), 1);
        assert_eq!(replies[0]["id"], Value::Null);
        assert_eq!(replies[0]["error"]["code"], -32601);
    }
}
