//! Shared compiler and process limits, built into the worker with rustc and std alone.
use super::terminate;
use std::io::{self, Read};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use std::{env, fs, thread};

pub(crate) const OUTPUT_LIMIT: u64 = 32 * 1024;
pub(super) const COMPILE_TRUNCATION_NOTICE: &str = "\n... (compiler output truncated to 32 KiB)";
const RUNTIME_TRUNCATION_NOTICE: &str = "\n... (runtime output truncated to 32 KiB)";
pub(super) const TIMEOUT: Duration = Duration::from_secs(10);
// A first Go build compiles the standard library. Leave room in the
// worker deadline for a full execution budget afterwards.
const GO_BUILD_TIMEOUT: Duration = Duration::from_secs(25);

pub(super) struct Failure(pub(super) &'static str, pub(super) String);

impl From<io::Error> for Failure {
    fn from(error: io::Error) -> Self {
        Self("unavailable", error.to_string())
    }
}

pub(super) struct Job<'a, D> {
    pub(super) cancel: &'a AtomicBool,
    pub(super) language: &'a str,
    pub(super) deadline: Instant,
    pub(super) remaining: u64,
    pub(super) dir: D,
}

pub(super) fn has_go_package_clause(code: &str) -> bool {
    let mut rest = code.strip_prefix('\u{FEFF}').unwrap_or(code);
    loop {
        rest = rest.trim_start();
        if let Some(after) = rest.strip_prefix("//") {
            let Some(end) = after.find('\n') else {
                return false;
            };
            rest = &after[end + 1..];
        } else if let Some(after) = rest.strip_prefix("/*") {
            let Some(end) = after.find("*/") else {
                return false;
            };
            rest = &after[end + 2..];
        } else {
            break;
        }
    }
    rest.strip_prefix("package").is_some_and(|after| {
        after
            .chars()
            .next()
            .is_none_or(|c| !(c.is_alphanumeric() || c == '_'))
    })
}

pub(super) fn format_diagnostic(
    status: ExitStatus,
    bytes: &[u8],
    truncated: bool,
    notice: &str,
) -> String {
    let limit = usize::try_from(OUTPUT_LIMIT).unwrap_or(usize::MAX);
    let prefix = format!("{status}\n");
    let output = String::from_utf8_lossy(bytes);
    if !truncated && prefix.len() + output.len() <= limit {
        return format!("{prefix}{output}");
    }
    let max_body = limit.saturating_sub(prefix.len() + notice.len());
    let end = output.floor_char_boundary(max_body.min(output.len()));
    format!("{prefix}{}{notice}", &output[..end])
}

fn output_limit() -> Failure {
    Failure("output_limit", "Local output exceeded 32 KiB".into())
}

#[derive(Clone, Copy)]
enum Capture {
    Quota,
    BoundedDiagnostics,
}

struct CapturedOutput {
    bytes: Vec<u8>,
    truncated: bool,
}

fn read_output(
    mut output: io::PipeReader,
    capture: Capture,
    quota: u64,
) -> io::Result<CapturedOutput> {
    match capture {
        Capture::Quota => {
            let mut bytes = Vec::new();
            output.take(quota + 1).read_to_end(&mut bytes)?;
            Ok(CapturedOutput {
                bytes,
                truncated: false,
            })
        }
        Capture::BoundedDiagnostics => {
            let limit = usize::try_from(OUTPUT_LIMIT).unwrap_or(usize::MAX);
            let mut bytes = Vec::new();
            let mut truncated = false;
            let mut buf = [0u8; 4096];
            loop {
                match output.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        let room = limit.saturating_sub(bytes.len());
                        let take = room.min(n);
                        bytes.extend_from_slice(&buf[..take]);
                        if take < n {
                            truncated = true;
                        }
                    }
                    Err(err) if err.kind() == io::ErrorKind::Interrupted => {}
                    Err(err) => return Err(err),
                }
            }
            Ok(CapturedOutput { bytes, truncated })
        }
    }
}

fn prepare_go(path: &std::path::Path, slug: &str, code: &str) -> Result<Command, Failure> {
    // Compile just the selected signature, leaving imports in the user's file.
    let adapter = match slug {
        "two-sum" => "[]int { return twoSum(versedInts(args[1:]), versedInt(args[0])) }",
        "contains-duplicate" => "bool { return containsDuplicate(versedInts(args)) }",
        "valid-anagram" => "bool { return isAnagram(args[0], args[1]) }",
        "is-subsequence" => "bool { return isSubsequence(args[0], args[1]) }",
        "valid-parentheses" => "bool { return isValid(args[0]) }",
        "group-anagrams" => "[][]string { return groupAnagrams(args) }",
        _ => return Err(Failure("unavailable", "Unknown Go problem".into())),
    };
    fs::write(
        path.join("main.go"),
        format!(
            "{}\nfunc versedSolve(args []string) {adapter}\n",
            include_str!("main.go")
        ),
    )?;
    let body = code.strip_prefix('\u{FEFF}').unwrap_or(code);
    let source = if has_go_package_clause(body) {
        body.to_owned()
    } else {
        format!("package main\n//line solution.go:1\n{body}")
    };
    fs::write(path.join("solution.go"), source)?;
    let mut cmd = Command::new("go");
    cmd.args(["build", "-o", "solve", "main.go", "solution.go"]);
    Ok(cmd)
}

impl<'a, D: AsRef<std::path::Path>> Job<'a, D> {
    // Account for the UTF-8 bytes that actually cross the wire. Lossy
    // conversion can expand invalid bytes into multi-byte replacement text.
    fn take_text(&mut self, bytes: &[u8]) -> Result<String, Failure> {
        let text = String::from_utf8_lossy(bytes);
        self.remaining = self
            .remaining
            .checked_sub(text.len() as u64)
            .ok_or_else(output_limit)?;
        Ok(text.into_owned())
    }

    fn check(&self) -> Result<(), Failure> {
        if self.cancel.load(Ordering::Relaxed) {
            Err(Failure("cancelled", "Execution cancelled".into()))
        } else if Instant::now() >= self.deadline {
            Err(Failure(
                "timeout",
                "Local build or execution exceeded its time limit".into(),
            ))
        } else {
            Ok(())
        }
    }

    fn run_child(
        &mut self,
        mut cmd: Command,
        failure: &'static str,
        capture: Capture,
    ) -> Result<String, Failure> {
        self.check()?;
        // Some emulated launchers return exit 127 for a missing absolute
        // executable. A real solution can also exit 127, so never infer
        // availability from its exit status. Let spawn resolve bare names.
        let program = std::path::Path::new(cmd.get_program());
        if program.is_absolute() && !program.is_file() {
            return Err(Failure(
                "unavailable",
                format!(
                    "Cannot start {}: missing or inaccessible executable",
                    program.display()
                ),
            ));
        }
        let (output, writer) = io::pipe()?;
        cmd.current_dir(self.dir.as_ref())
            .env_clear()
            .env("PATH", env::var_os("PATH").unwrap_or_default())
            .env("TMPDIR", self.dir.as_ref())
            .stdin(Stdio::null())
            .stdout(writer.try_clone()?)
            .stderr(writer);
        // The worker sets this to its CPU quota. Go also uses it for build
        // parallelism, which matters on a cold cache under the PID limit.
        if self.language == "golang"
            && let Some(limit) = env::var_os("GOMAXPROCS")
        {
            cmd.env("GOMAXPROCS", limit);
        }
        if cmd.get_program() == "go" {
            // Only the compiler needs the Go build cache. Keep the binary's
            // environment minimal and disable module and toolchain downloads.
            cmd.env("GOENV", "off")
                .env("GOTOOLCHAIN", "local")
                .env("GO111MODULE", "off")
                .env("GOPROXY", "off")
                .env("GOWORK", "off")
                .env("CGO_ENABLED", "0")
                .env("GOPATH", self.dir.as_ref().join("gopath"))
                .env(
                    "HOME",
                    env::var_os("HOME").unwrap_or_else(|| self.dir.as_ref().into()),
                )
                .env("MISE_OFFLINE", "1")
                .env("MISE_AUTO_INSTALL", "0");
            for key in ["XDG_CACHE_HOME", "GOCACHE"] {
                if let Some(value) = env::var_os(key) {
                    cmd.env(key, value);
                }
            }
        }
        #[cfg(unix)]
        std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
        let mut child = cmd.spawn().map_err(|error| {
            Failure(
                "unavailable",
                format!(
                    "Cannot start {}: {error}",
                    cmd.get_program().to_string_lossy()
                ),
            )
        })?;
        drop(cmd); // Close the parent's copies of the write end.

        let quota = self.remaining;
        let outcome = (|| {
            let reader =
                thread::Builder::new().spawn(move || read_output(output, capture, quota))?;
            while !reader.is_finished() {
                self.check()?;
                thread::sleep(Duration::from_millis(5));
            }
            let captured = reader
                .join()
                .map_err(|_| io::Error::other("Output reader failed"))??;
            // Terminate an overflowing writer before waiting for its exit.
            if matches!(capture, Capture::Quota) && captured.bytes.len() as u64 > quota {
                return Err(output_limit());
            }
            loop {
                self.check()?;
                if let Some(status) = child.try_wait()? {
                    return Ok((status, captured));
                }
                thread::sleep(Duration::from_millis(5));
            }
        })();
        match outcome {
            Ok((status, captured)) if status.success() => match capture {
                Capture::Quota => self.take_text(&captured.bytes),
                Capture::BoundedDiagnostics => Ok(String::new()),
            },
            Ok((status, captured)) => {
                let notice = match capture {
                    Capture::Quota => RUNTIME_TRUNCATION_NOTICE,
                    Capture::BoundedDiagnostics => COMPILE_TRUNCATION_NOTICE,
                };
                let message =
                    format_diagnostic(status, &captured.bytes, captured.truncated, notice);
                Err(Failure(failure, message))
            }
            Err(err) => {
                // Only signal an unreaped child, whose PID cannot yet be reused.
                terminate(&mut child);
                Err(err)
            }
        }
    }

    pub(super) fn execute(
        &mut self,
        cmd: Command,
        failure: &'static str,
    ) -> Result<String, Failure> {
        self.run_child(cmd, failure, Capture::Quota)
    }

    pub(super) fn compile(&mut self, cmd: Command) -> Result<(), Failure> {
        self.run_child(cmd, "compile_error", Capture::BoundedDiagnostics)?;
        Ok(())
    }

    fn prepare(&mut self, slug: &str, code: &str) -> Result<(), Failure> {
        let path = self.dir.as_ref();
        let compiler = match self.language {
            "rust" => {
                fs::write(path.join("solution.rs"), code)?;
                fs::write(path.join("main.rs"), include_str!("main.rs"))?;
                let mut cmd = Command::new("rustc");
                cmd.args(["--edition=2024", "--cfg"])
                    .arg(format!("problem=\"{slug}\""))
                    .args(["main.rs", "-o", "solve"]);
                cmd
            }
            "python3" => {
                fs::write(path.join("solution.py"), code)?;
                fs::write(path.join("main.py"), include_str!("main.py"))?;
                let mut cmd = Command::new("python3");
                cmd.args(["-I", "-S", "-m", "py_compile", "solution.py"]);
                cmd
            }
            "golang" => prepare_go(path, slug, code)?,
            _ => {
                return Err(Failure(
                    "unavailable",
                    "Choose rust, python3 or golang".into(),
                ));
            }
        };
        self.compile(compiler)?;
        Ok(())
    }

    pub(super) fn build(
        cancel: &'a AtomicBool,
        dir: D,
        slug: &str,
        language: &'a str,
        code: &str,
    ) -> Result<Self, Failure> {
        let mut job = Self {
            cancel,
            language,
            deadline: Instant::now()
                + if language == "golang" {
                    GO_BUILD_TIMEOUT
                } else {
                    TIMEOUT
                },
            remaining: OUTPUT_LIMIT,
            dir,
        };
        job.prepare(slug, code)?;
        if language == "golang" {
            job.deadline = Instant::now() + TIMEOUT;
        }
        Ok(job)
    }

    // Always read the original handle. Never follow a path replaced by a solution.
    pub(super) fn solve(
        &mut self,
        slug: &str,
        index: usize,
        args: &[String],
    ) -> Result<(String, String), Failure> {
        let path = self.dir.as_ref().join(format!("answer-{index}"));
        let answer = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)?;
        let mut cmd = if self.language == "python3" {
            let mut python = Command::new("python3");
            python.args(["-I", "-S", "-B", "main.py"]);
            python
        } else {
            Command::new(self.dir.as_ref().join("solve"))
        };
        cmd.arg(&path);
        if self.language == "python3" {
            cmd.arg(slug);
        }
        cmd.args(args);
        let stdout = self.execute(cmd, "runtime_error")?;
        let mut actual_bytes = Vec::new();
        answer
            .take(self.remaining + 1)
            .read_to_end(&mut actual_bytes)?;
        let actual = self.take_text(&actual_bytes)?;

        Ok((actual, stdout))
    }
}
