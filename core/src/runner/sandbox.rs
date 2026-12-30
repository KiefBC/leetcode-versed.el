//! Docker is a local trust boundary. Drafts go through stdin only, never through
//! a mount, command line, environment, client config or remote Docker endpoint.
use super::{Case, Failure, terminate};

use std::env;
use std::fmt::Write as _;
use std::io::{self, Read, Seek, Write};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

const LOCAL_ONLY: &str = "Select a local Docker context with a Unix socket and restart Versed";
const RUNTIME: &str = "Cannot reach local Docker. Start Docker and check the sandbox installation";
const DISCOVERY: Duration = Duration::from_secs(5);
// Allow the 36 s worker timer, its 1 s kill grace, and Docker setup/teardown.
const RUN_LIMIT: Duration = Duration::from_secs(39);
pub(crate) const ATTEMPT_LIMIT: Duration =
    Duration::from_secs(DISCOVERY.as_secs() + RUN_LIMIT.as_secs() + 1);

fn unavailable(message: &str) -> Failure {
    Failure("unavailable", message.to_owned())
}

fn docker() -> Command {
    let mut command = Command::new("docker");
    command
        .env_clear()
        .env("PATH", env::var_os("PATH").unwrap_or_default());
    #[cfg(unix)]
    command.current_dir("/");
    command
}

// Bound even discovery and Docker's stdin reads. A stopped daemon must never
// hang an editor request, a cancellation, or the core's shutdown.
fn invoke(
    mut cmd: Command,
    input: Option<Vec<u8>>,
    limit: u64,
    deadline: Instant,
    cancel: &AtomicBool,
) -> Result<Vec<u8>, Failure> {
    let running = || {
        if cancel.load(Ordering::Relaxed) {
            Err(Failure("cancelled", "Execution cancelled".into()))
        } else if Instant::now() >= deadline {
            Err(Failure("timeout", "Local Docker timed out".into()))
        } else {
            Ok(())
        }
    };
    running()?;
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
    let interactive = input.is_some();
    let mut child = cmd
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| unavailable(RUNTIME))?;
    let result = (|| {
        let output = child.stdout.take().ok_or_else(|| unavailable(RUNTIME))?;
        let reader = thread::Builder::new().spawn(move || {
            let mut bytes = Vec::new();
            output.take(limit + 1).read_to_end(&mut bytes)?;
            Ok::<_, io::Error>(bytes)
        })?;
        // The writer's return value keeps the pipe open until cancellation or
        // exit. A killed core closes it too, so the worker can detect EOF.
        let _writer = if let (Some(data), Some(mut stdin)) = (input, child.stdin.take()) {
            Some(thread::Builder::new().spawn(move || {
                stdin.write_all(&data)?;
                Ok::<_, io::Error>(stdin)
            })?)
        } else {
            None
        };
        while !reader.is_finished() {
            running()?;
            thread::sleep(Duration::from_millis(10));
        }
        let bytes = reader.join().map_err(|_| unavailable(RUNTIME))??;
        if bytes.len() as u64 > limit {
            return Err(Failure("output_limit", "Oversized Docker response".into()));
        }
        loop {
            running()?;
            if let Some(status) = child.try_wait()? {
                return Ok((status, bytes));
            }
            thread::sleep(Duration::from_millis(10));
        }
    })();
    match result {
        Ok((status, bytes)) if status.success() => Ok(bytes),
        Ok((status, _)) if interactive => Err(match status.code() {
            Some(124) => Failure("timeout", "Sandbox worker exceeded its time limit".into()),
            // SIGKILL can mean an OOM kill, forced timeout, or external stop.
            Some(137) => Failure(
                "runtime_error",
                "Sandbox worker was killed (exit 137). Check memory use and execution time".into(),
            ),
            Some(126 | 127) => unavailable(SETUP),
            _ => unavailable(RUNTIME),
        }),
        Ok(_) => Err(unavailable(RUNTIME)),
        Err(failure) => {
            // Dropping the writer signals EOF. Let Docker forward it and reap
            // the container before stopping a stuck client on the host.
            if interactive {
                let until = Instant::now() + Duration::from_millis(300);
                while Instant::now() < until {
                    if let Ok(Some(_)) = child.try_wait() {
                        return Err(failure);
                    }
                    thread::sleep(Duration::from_millis(10));
                }
            }
            terminate(&mut child);
            Err(failure)
        }
    }
}

fn local_endpoint(cancel: &AtomicBool) -> Result<String, Failure> {
    // Only the context lookup reads the user's Docker settings. Pin its result
    // for all following calls, even if the active context changes during a run.
    let endpoint = if let Some(value) = env::var_os("DOCKER_HOST").filter(|v| !v.is_empty()) {
        value.into_string().map_err(|_| unavailable(LOCAL_ONLY))?
    } else {
        let mut inspect = docker();
        for key in ["HOME", "DOCKER_CONFIG", "DOCKER_CONTEXT"] {
            if let Some(value) = env::var_os(key) {
                inspect.env(key, value);
            }
        }
        inspect.args([
            "context",
            "inspect",
            "--format",
            "{{.Endpoints.docker.Host}}",
        ]);
        let bytes = invoke(inspect, None, 4096, Instant::now() + DISCOVERY, cancel)?;
        String::from_utf8(bytes)
            .map_err(|_| unavailable(LOCAL_ONLY))?
            .trim_end()
            .to_owned()
    };
    if !endpoint.starts_with("unix:///") || endpoint.chars().any(char::is_control) {
        return Err(unavailable(LOCAL_ONLY));
    }
    Ok(endpoint)
}

use super::{OUTPUT_LIMIT, wire};
const IMAGE: &str = concat!("leetcode-versed-worker:", env!("CARGO_PKG_VERSION"));
const SETUP: &str = "Local Docker worker unavailable. Start Docker and run make sandbox or leetcode-versed-core --build-sandbox";
const INVALID: &str = "Invalid Docker worker response";

fn recipe() -> String {
    let mut spec = include_str!("Dockerfile.in").to_owned();
    for (name, source) in [
        ("worker.rs", include_str!("worker.rs")),
        ("limits.rs", include_str!("limits.rs")),
        ("execution.rs", include_str!("execution.rs")),
        ("wire.rs", include_str!("wire.rs")),
        ("main.rs", include_str!("main.rs")),
        ("main.py", include_str!("main.py")),
        ("main.go", include_str!("main.go")),
    ] {
        writeln!(
            spec,
            "COPY <<'VERSED_EOF' /opt/versed/{name}\n{source}\nVERSED_EOF"
        )
        .expect("formatting into a String cannot fail");
    }
    spec.push_str("RUN rustc --edition=2024 -D warnings -O worker.rs -o /usr/local/bin/versed-worker\n\
        USER 65534:65534\nWORKDIR /tmp\nENV HOME=/tmp GOCACHE=/tmp/go-cache GOMAXPROCS=2 TMPDIR=/tmp\n");
    spec
}

/// Prepare the version-matched build, only at the user's explicit request.
/// No local directory is submitted as Docker build context.
///
/// # Errors
/// Refuses remote, unresponsive or incompatible engines and recipe I/O errors.
pub fn sandbox_build_command() -> io::Result<Command> {
    let cancel = AtomicBool::new(false);
    let endpoint = local_endpoint(&cancel).map_err(|e| io::Error::other(e.1))?;
    let host = format!("--host={endpoint}");
    // Context inspection alone can succeed with a stale daemon socket.
    let mut probe = docker();
    probe.args([&host, "info", "--format", "{{.OSType}} {{.CgroupVersion}}"]);
    let info = invoke(probe, None, 256, Instant::now() + DISCOVERY, &cancel)
        .map_err(|e| io::Error::other(e.1))?;
    if info.trim_ascii() != b"linux 2" {
        return Err(io::Error::other(
            "The sandbox requires a local Linux Docker engine with cgroup v2",
        ));
    }
    // An anonymous file supplies stdin across exec without a writer process.
    let mut input = tempfile::tempfile()?;
    input.write_all(recipe().as_bytes())?;
    input.rewind()?;
    let mut command = docker();
    // BuildKit's CLI plugin may be installed under the user's Docker config.
    for key in ["HOME", "DOCKER_CONFIG"] {
        if let Some(value) = env::var_os(key) {
            command.env(key, value);
        }
    }
    command
        .arg(host)
        .args(["build", "--tag", IMAGE, "-"])
        .env("DOCKER_BUILDKIT", "1")
        .stdin(input);
    Ok(command)
}

fn bind_request(
    slug: &str,
    language: &str,
    code: &str,
    cases: &[Case],
) -> Result<Vec<u8>, Failure> {
    let mut frame = vec![0; 4];
    for value in [slug, language, code] {
        wire::field(&mut frame, value)?;
    }
    for case in cases {
        // Typed case arguments are numbers or validated strings without NUL.
        wire::field(&mut frame, &case.args.join("\0"))?;
    }
    let length = frame.len() - 4;
    if length > wire::MAX_REQUEST {
        return Err(Failure("invalid_input", "Worker input too large".into()));
    }
    frame[..4].copy_from_slice(
        &u32::try_from(length)
            .map_err(|_| unavailable(INVALID))?
            .to_be_bytes(),
    );
    Ok(frame)
}

fn decode(bytes: &[u8], count: usize) -> Result<Vec<(String, String)>, Failure> {
    let (&tag, mut data) = bytes.split_first().ok_or_else(|| unavailable(INVALID))?;
    let mut remaining = OUTPUT_LIMIT;
    let mut read = || {
        let value = wire::read(&mut data).map_err(|_| unavailable(INVALID))?;
        remaining = remaining
            .checked_sub(value.len() as u64)
            .ok_or_else(|| Failure("output_limit", "Worker output exceeded 32 KiB".into()))?;
        Ok::<_, Failure>(value.to_owned())
    };
    if tag != 0 {
        let kind = match tag {
            1 => "compile_error",
            2 => "runtime_error",
            3 => "timeout",
            4 => "output_limit",
            5 => "unavailable",
            _ => return Err(unavailable(INVALID)),
        };
        let msg = read()?;
        if !data.is_empty() {
            return Err(unavailable(INVALID));
        }
        return Err(Failure(kind, msg));
    }
    let mut answers = Vec::with_capacity(count);
    for _ in 0..count {
        answers.push((read()?, read()?));
    }
    if !data.is_empty() {
        return Err(unavailable(INVALID));
    }
    Ok(answers)
}

fn valid_id(id: &str) -> bool {
    id.len() == 64 && id.bytes().all(|b| b.is_ascii_hexdigit())
}

fn image_id(bytes: &[u8]) -> Result<&str, Failure> {
    // Pin the checked ID for this invocation. Reject implicit anonymous volumes.
    let line = std::str::from_utf8(bytes).map_err(|_| unavailable(SETUP))?;
    let (id, spec) = line
        .trim_end()
        .split_once(' ')
        .ok_or_else(|| unavailable(SETUP))?;
    let raw = spec
        .strip_prefix("linux ")
        .ok_or_else(|| unavailable(SETUP))?;
    let config: serde_json::Value = serde_json::from_str(raw).map_err(|_| unavailable(SETUP))?;
    if !config["Volumes"].is_null()
        || config["Labels"]["org.leetcode-versed.worker"] != "v2"
        || !id.strip_prefix("sha256:").is_some_and(valid_id)
    {
        return Err(unavailable(SETUP));
    }
    Ok(id)
}

pub(super) fn execute(
    slug: &str,
    language: &str,
    code: &str,
    cases: &[Case],
    cancel: &AtomicBool,
) -> Result<Vec<(String, String)>, Failure> {
    let discovery_deadline = Instant::now() + DISCOVERY;
    let endpoint = local_endpoint(cancel)?;
    // The user's normal CLI config may automatically inject proxy credentials.
    // Point the CLI at a nonexistent path under a system-owned directory.
    // No draft, config directory or container ID file survives a core crash.
    let config = std::path::Path::new("/var/empty/leetcode-versed");
    if config.try_exists()? {
        return Err(unavailable(
            "Unexpected Docker configuration in /var/empty/leetcode-versed",
        ));
    }
    let local = || {
        let mut cmd = docker();
        cmd.arg(format!("--host={endpoint}"))
            .env("DOCKER_CONFIG", config);
        cmd
    };
    let mut inspect = local();
    inspect.args([
        "image",
        "inspect",
        "--format",
        "{{.Id}} {{.Os}} {{json .Config}}",
        IMAGE,
    ]);
    let image = invoke(inspect, None, 8192, discovery_deadline, cancel).map_err(|e| {
        if e.0 == "unavailable" {
            unavailable(SETUP)
        } else {
            e
        }
    })?;
    let id = image_id(&image)?;
    let mut run = local();
    run.args([
        "run",
        "--rm",
        "--interactive",
        "--pull=never",
        "--network=none",
        "--cgroupns=private",
        "--read-only",
        "--label=org.leetcode-versed.attempt=true",
        "--user=65534:65534",
        "--cap-drop=ALL",
        "--security-opt=no-new-privileges=true",
        "--pids-limit=96",
        "--cpus=2",
        "--memory=1g",
        "--memory-swap=1g",
        "--log-driver=none",
        "--no-healthcheck",
        "--tmpfs=/tmp:rw,exec,nosuid,nodev,mode=1777,size=384m",
        "--workdir=/tmp",
    ])
    .args([
        "--entrypoint=/usr/bin/timeout",
        id,
        "--kill-after=1",
        "36",
        "/usr/local/bin/versed-worker",
    ]);
    let frame = bind_request(slug, language, code, cases)?;
    let reply = invoke(
        run,
        Some(frame),
        OUTPUT_LIMIT + 1 + 16 * 8,
        Instant::now() + RUN_LIMIT,
        cancel,
    );
    decode(&reply?, cases.len())
}
