//! Local practice only. The I/O thread stays responsive while the worker runs.
//! Polling reads an existing attempt and can never launch a second execution.

use std::{
    collections::{HashMap, VecDeque},
    path::Path,
    sync::{
        Arc, Mutex, MutexGuard,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use serde_json::{Value, json};

use crate::{
    Execution, Fault, fixture, fixture_problem,
    progress::{QuestChange, Store},
    runner, string,
};

const MAX_CONCURRENT: usize = 2;
const MAX_RECENT: usize = 8;
const DEADLINE: Duration = Duration::from_secs(40);
const STORAGE: Fault = Fault(-32010, "Cannot access local practice database");

impl From<rusqlite::Error> for Fault {
    fn from(_: rusqlite::Error) -> Self {
        STORAGE
    }
}

struct Records {
    store: Store,
    // Output may contain private data. Retain only a few results in memory.
    recent: VecDeque<(String, Value)>,
}

impl Records {
    fn finish(&mut self, id: &str, result: Value) -> Result<(), Fault> {
        let verdict = result["verdict"]
            .as_str()
            .ok_or(Fault(-32603, "Missing verdict"))?;
        if self.store.finish(id, verdict)? {
            if self.recent.len() == MAX_RECENT {
                self.recent.pop_front();
            }
            self.recent.push_back((id.into(), result));
        }
        Ok(())
    }
}

struct Job {
    worker: JoinHandle<()>,
    cancelled: Arc<AtomicBool>,
    started: Instant,
    delay_ms: u64,
}

pub(crate) struct Attempts {
    records: Arc<Mutex<Records>>,
    jobs: HashMap<String, Job>,
}

impl Attempts {
    pub(crate) fn open(path: Option<&Path>, profile: &str) -> Result<Self, Fault> {
        let store = Store::open(path, profile)?;
        Ok(Self {
            records: Arc::new(Mutex::new(Records {
                store,
                recent: VecDeque::new(),
            })),
            jobs: HashMap::new(),
        })
    }

    fn lock(&self) -> Result<MutexGuard<'_, Records>, Fault> {
        self.records.lock().map_err(|_| STORAGE)
    }

    pub(crate) fn profile(&self) -> Result<String, Fault> {
        Ok(self.lock()?.store.profile().to_owned())
    }

    pub(crate) fn quest(&self, change: QuestChange<'_>) -> Result<Value, Fault> {
        self.lock()?.store.quest(change)
    }

    /// A worker may have exited before recording its final verdict. Keep its
    /// handle until a durable terminal state is guaranteed, even on write errors.
    fn reconcile(&mut self) -> Result<(), Fault> {
        let completed: Vec<_> = self
            .jobs
            .iter()
            .filter(|(_, job)| job.worker.is_finished())
            .map(|(id, _)| id.clone())
            .collect();
        for id in completed {
            self.lock()?.store.finish(&id, "interrupted")?;
            if let Some(job) = self.jobs.remove(&id) {
                let _ = job.worker.join();
            }
        }
        self.lock()?.store.retire_stale()?;
        Ok(())
    }

    pub(crate) fn dashboard(&mut self) -> Result<Value, Fault> {
        self.reconcile()?;
        self.lock()?.store.dashboard()
    }

    pub(crate) fn activity(&mut self, method: &str, params: &Value) -> Result<Value, Fault> {
        if method.starts_with("sessions.") {
            self.reconcile()?;
        }
        self.lock()?.store.activity(method, params)
    }

    pub(crate) fn problem(&mut self, reference: &str, language: &str) -> Result<Value, Fault> {
        let mut problem = fixture_problem(reference, language)?;
        self.reconcile()?;
        let records = self.lock()?;
        let store = &records.store;
        problem["profile"] = store.profile().into();
        problem["progress"] = store.summary(string(&problem, "slug")?)?;
        let id = problem["id"].as_i64().expect("bundled problem ID");
        if let Some(deadline) = store.session_deadline(id)? {
            problem["sessionEndsAt"] = deadline.into();
        }
        store.remember(id, language)?;
        Ok(problem)
    }

    pub(crate) fn summary(&mut self, slug: &str) -> Result<Value, Fault> {
        if fixture(slug).is_none() {
            return Err(Fault(-32004, "Unknown fixture problem"));
        }
        self.reconcile()?;
        Ok(self.lock()?.store.summary(slug)?)
    }

    pub(crate) fn begin(&mut self, params: &Value, policy: Execution) -> Result<Value, Fault> {
        let id = string(params, "attemptId")?;
        let operation = string(params, "operation")?;
        let slug = string(params, "slug")?;
        let language = string(params, "language")?;
        let code = string(params, "code")?;
        if id.is_empty()
            || id.len() > 128
            || !id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
            || !matches!(language, "rust" | "python3" | "golang")
            || fixture(slug).is_none()
            || code.trim().is_empty()
            || code.len() > 256 * 1024
        {
            return Err(Fault(
                -32602,
                "Invalid attempt ID, problem, language or code (max 256 KiB)",
            ));
        }
        let input = match operation {
            "run" => Some(string(params, "input")?),
            "submit" => None, // Suite selection is always owned by the core.
            _ => return Err(Fault(-32602, "Choose run or submit")),
        };

        self.reconcile()?;
        let inserted = {
            let mut db = self.lock()?;
            if self.jobs.len() >= MAX_CONCURRENT && db.store.status(id)?.is_none() {
                return Err(Fault(
                    -32011,
                    "Local runner busy. Check existing attempts first.",
                ));
            }
            db.store.begin(id, operation, slug, language)?
        };
        if !inserted {
            let current = self.status(id, false)?;
            if current["operation"] != operation
                || current["slug"] != slug
                || current["language"] != language
            {
                return Err(Fault(
                    -32602,
                    "Attempt ID already used for a different operation",
                ));
            }
            return Ok(current);
        }

        let records = Arc::clone(&self.records);
        let cancelled = Arc::new(AtomicBool::new(false));
        let stop = Arc::clone(&cancelled);
        let problem = slug.to_owned();
        let (key, lang, source, cases) = (
            id.to_owned(),
            language.to_owned(),
            code.to_owned(),
            input.map(str::to_owned),
        );
        let worker = thread::Builder::new()
            .name("practice".into())
            .spawn(move || {
                // Do not hold the database lock while compiling or running.
                let started = records
                    .lock()
                    .is_ok_and(|mut db| matches!(db.store.start(&key), Ok(true)));
                if !started || stop.load(Ordering::Relaxed) {
                    return;
                }
                let result = std::panic::catch_unwind(|| {
                    runner::run_with(policy, &problem, &lang, &source, cases.as_deref(), &stop)
                })
                .unwrap_or_else(
                    |_| json!({"verdict":"interrupted","message":"Practice process interrupted"}),
                );
                if let Ok(mut db) = records.lock()
                    && db.finish(&key, result).is_err()
                {
                    eprintln!("Could not record local verdict");
                }
            });
        let Ok(worker) = worker else {
            self.lock()?.store.finish(id, "unavailable")?;
            return self.status(id, false);
        };
        self.jobs.insert(
            id.into(),
            Job {
                worker,
                cancelled,
                started: Instant::now(),
                delay_ms: 80,
            },
        );
        Ok(json!({
            "attemptId":id, "slug":slug, "operation":operation, "language":language,
            "state":"pending", "retryAfterMs":40, "provider":"local"
        }))
    }

    pub(crate) fn status(&mut self, id: &str, cancel: bool) -> Result<Value, Fault> {
        self.reconcile()?;
        let mut records = self.records.lock().map_err(|_| STORAGE)?;
        let mut status = records
            .store
            .status(id)?
            .ok_or(Fault(-32012, "Unknown attempt ID"))?;
        if status["state"] != "finished"
            && let Some(job) = self.jobs.get(id)
        {
            let terminal = if cancel {
                Some("cancelled")
            } else if job.started.elapsed() >= DEADLINE {
                Some("timeout")
            } else {
                None
            };
            if let Some(verdict) = terminal {
                job.cancelled.store(true, Ordering::Relaxed);
                records.store.finish(id, verdict)?;
                status = records.store.status(id)?.ok_or(STORAGE)?;
            }
        }
        status["provider"] = json!("local");
        if status["state"] == "finished" {
            if let Some((_, details)) = records.recent.iter().find(|(key, _)| key == id) {
                for key in ["cases", "message", "stdout"] {
                    if let Some(value) = details.get(key) {
                        status[key] = value.clone();
                    }
                }
            }
            status["progress"] = records.store.summary(string(&status, "slug")?)?;
        } else if let Some(job) = self.jobs.get_mut(id) {
            status["retryAfterMs"] = job.delay_ms.into();
            job.delay_ms = (job.delay_ms * 2).min(1000);
        } else if cancel {
            return Err(Fault(
                -32013,
                "Cannot cancel here. Check the original editor or refresh status later.",
            ));
        } else {
            // A second editor may still own this attempt. Never execute it again.
            status["retryAfterMs"] = 1000.into();
        }
        Ok(status)
    }
}

impl Drop for Attempts {
    fn drop(&mut self) {
        for job in self.jobs.values() {
            job.cancelled.store(true, Ordering::Relaxed);
        }
        for (id, job) in self.jobs.drain() {
            let _ = job.worker.join();
            if let Ok(mut db) = self.records.lock() {
                let _ = db.store.finish(&id, "interrupted");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::Connection;

    #[test]
    fn another_editor_cannot_cancel_or_replay_a_live_attempt() -> Result<(), Fault> {
        let dir = tempfile::tempdir().expect("scratch database");
        let path = dir.path().join("shared.db");
        let mut owner = Store::open(Some(&path), "me")?;
        owner.begin("live", "submit", "two-sum", "rust")?;
        owner.start("live")?;
        let mut observer = Attempts::open(Some(&path), "me")?;
        let denied = observer
            .status("live", true)
            .expect_err("only the owner may cancel");
        assert_eq!(denied.0, -32013);
        assert!(denied.1.contains("editor"));
        let replay = observer.begin(
            &json!({"attemptId":"live","operation":"submit",
            "slug":"two-sum","language":"rust","code":"no replay"}),
            Execution::Sandbox,
        )?;
        assert_eq!(replay["state"], "started");
        assert!(observer.jobs.is_empty());
        assert!(owner.finish("live", "accepted")?);
        assert_eq!(observer.status("live", true)?["verdict"], "accepted");
        Ok(())
    }

    #[test]
    fn stale_attempts_recover_across_status_cancel_and_progress_views() -> Result<(), Fault> {
        for method in [
            "attempt.status",
            "attempt.cancel",
            "sessions.get",
            "progress.get",
            "problem.get",
        ] {
            let dir = tempfile::tempdir().expect("scratch database");
            let path = dir.path().join("interrupted.db");
            {
                let mut store = Store::open(Some(&path), "me")?;
                store.activity(
                    "sessions.start",
                    &json!({"kind":"interview","problems":["two-sum"]}),
                )?;
                store.begin("lost", "submit", "two-sum", "rust")?;
                store.start("lost")?;
            }
            let mut current = Attempts::open(Some(&path), "me")?;
            assert_eq!(current.status("lost", false)?["state"], "started");
            assert_eq!(
                current.activity("sessions.get", &json!({}))?["active"]["score"]["pendingSubmissions"],
                1
            );
            let external = Connection::open(&path)?;
            external.execute(
                "UPDATE attempts SET updated_at = unixepoch() - 121 WHERE attempt_id='lost'",
                [],
            )?;
            if method == "progress.get" {
                assert_eq!(
                    current.summary("two-sum")?["latest"]["verdict"],
                    "interrupted"
                );
            } else if method == "problem.get" {
                assert_eq!(
                    current.problem("two-sum", "rust")?["progress"]["latest"]["verdict"],
                    "interrupted"
                );
            } else if method == "sessions.get" {
                let snapshot = current.activity(method, &json!({}))?;
                assert_eq!(snapshot["active"]["score"]["pendingSubmissions"], 0);
                assert_eq!(snapshot["active"]["score"]["points"], 0);
            } else {
                let r = current.status("lost", method == "attempt.cancel")?;
                assert_eq!(r["verdict"], "interrupted", "{method}");
                assert!(r.get("retryAfterMs").is_none());
            }
            let progress = current.summary("two-sum")?;
            assert_eq!(progress["latest"]["verdict"], "interrupted");
            assert_eq!(progress["submissions"], 0);
        }
        Ok(())
    }

    #[test]
    fn a_failed_verdict_write_is_reconciled_before_reusing_the_worker_slot() -> Result<(), Fault> {
        let dir = tempfile::tempdir().expect("scratch database");
        let path = dir.path().join("failed-write.db");
        let mut attempts = Attempts::open(Some(&path), "me")?;
        let external = Connection::open(&path)?;
        external.execute_batch(
            "CREATE TRIGGER reject_verdict BEFORE UPDATE ON attempts
             WHEN NEW.state = 'finished' BEGIN SELECT RAISE(ABORT, 'failed write'); END;",
        )?;
        // Invalid input finishes in the parser, without spawning a toolchain.
        let mut params = json!({"attemptId":"lost","operation":"run","language":"rust",
            "slug":"two-sum","input":"[]","code":"unused"});
        attempts.begin(&params, Execution::Sandbox)?;
        let deadline = Instant::now() + Duration::from_secs(3);
        while !attempts.jobs["lost"].worker.is_finished() {
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(5));
        }
        external.execute_batch("DROP TRIGGER reject_verdict")?;
        params["attemptId"] = "next".into();
        attempts.begin(&params, Execution::Sandbox)?;
        let saved = attempts
            .lock()?
            .store
            .status("lost")?
            .expect("saved attempt");
        assert_eq!(saved["verdict"], "interrupted");
        assert!(attempts.status("lost", false)?["cases"].is_null());
        Ok(())
    }
}
