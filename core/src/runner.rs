//! Local practice. Only explicitly trusted drafts can run directly on the host.
use serde_json::{Value, json};
use std::process::Child;
use std::sync::atomic::AtomicBool;

mod cases;
mod execution;
// The standalone worker is compiled by rustc. Exercise its procfs checks in
// the host test suite as well, including states Docker normally prevents.
#[cfg(test)]
mod limits;
mod sandbox;
mod wire;
pub(crate) use cases::validate_cases;
use cases::{Case, parse_cases};
use execution::{Failure, Job, OUTPUT_LIMIT};
pub(crate) use sandbox::ATTEMPT_LIMIT;
pub use sandbox::sandbox_build_command;

fn terminate(child: &mut Child) {
    #[cfg(unix)]
    if let Ok(group) = i32::try_from(child.id())
        && group > 1
    {
        // SAFETY: process_group(0) created a distinct process group for this job.
        unsafe {
            libc::killpg(group, libc::SIGKILL);
        }
    }
    let _ = child.kill();
    let _ = child.wait();
}

fn grade(cases: Vec<Case>, answers: Vec<(String, String)>) -> Result<Value, Failure> {
    if cases.len() != answers.len() || answers.is_empty() {
        return Err(Failure("unavailable", "Missing worker results".into()));
    }
    let results: Vec<_> = cases
        .into_iter()
        .zip(answers)
        .map(|(case, (actual, stdout))| case.grade(actual, &stdout))
        .collect();
    let passed = results.iter().all(|r| r["passed"] == true);
    Ok(json!({"verdict":if passed {"accepted"}else{"wrong_answer"},"cases":results}))
}

#[cfg(test)]
fn run(slug: &str, language: &str, code: &str, input: Option<&str>, cancel: &AtomicBool) -> Value {
    run_with(
        crate::Execution::TrustedLocal,
        slug,
        language,
        code,
        input,
        cancel,
    )
}

pub(crate) fn run_with(
    policy: crate::Execution,
    slug: &str,
    language: &str,
    code: &str,
    input: Option<&str>,
    cancel: &AtomicBool,
) -> Value {
    let attempt = || {
        let cases =
            parse_cases(slug, input).map_err(|message| Failure("invalid_input", message.into()))?;

        let answers = match policy {
            crate::Execution::TrackingOnly => {
                return Err(Failure("unavailable", "Tracking only".into()));
            }
            crate::Execution::Sandbox => sandbox::execute(slug, language, code, &cases, cancel)?,
            crate::Execution::TrustedLocal => {
                let mut job = Job::build(cancel, tempfile::tempdir()?, slug, language, code)?;
                cases
                    .iter()
                    .enumerate()
                    .map(|(i, case)| job.solve(slug, i, &case.args))
                    .collect::<Result<Vec<_>, _>>()?
            }
        };
        grade(cases, answers)
    };
    attempt().unwrap_or_else(
        |Failure(verdict, message)| json!({"verdict":verdict,"message":message,"cases":[]}),
    )
}

#[cfg(test)]
mod tests;
