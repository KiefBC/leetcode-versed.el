//! Exercise the real CLI policy. All test jobs use scratch profiles.
#![cfg(unix)]
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Child, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

fn binary() -> Command {
    Command::new(env!("CARGO_BIN_EXE_leetcode-versed-core"))
}
fn script(dir: &Path, name: &str, body: &str) {
    let path = dir.join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).expect("test program");
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).expect("executable");
}

struct Client {
    child: Child,
    output: BufReader<ChildStdout>,
}
impl Client {
    fn new(command: &mut Command) -> Self {
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("start core");
        let output = BufReader::new(child.stdout.take().expect("stdout"));
        Self { child, output }
    }

    fn request(&mut self, method: &str, params: &Value) -> Value {
        let frame = json!({"id":1,"jsonrpc":"2.0","method":method,"params":params});
        writeln!(self.child.stdin.as_mut().expect("stdin"), "{frame}").expect("write request");
        let mut line = String::new();
        self.output.read_line(&mut line).expect("response");
        let reply: Value = serde_json::from_str(&line).expect("JSON response");
        assert!(reply["error"].is_null(), "{reply}");
        reply["result"].clone()
    }

    fn initialize(&mut self) -> Value {
        self.request("initialize",&json!({"protocolVersion":1,"profile":"scratch","executionMode":"trusted-local","trackingOnly":false}))
    }

    fn start(&mut self, code: &str) -> Value {
        self.request("attempt.start",&json!({"attemptId":"example","slug":"two-sum","language":"python3","code":code,"operation":"run","input":"[2,7]\n9","executionMode":"trusted-local"}))
    }

    fn result(&mut self) -> Value {
        let deadline = Instant::now() + Duration::from_secs(50);
        loop {
            let r = self.request("attempt.status", &json!({"attemptId":"example"}));
            if r["state"] == "finished" {
                return r;
            }
            assert!(
                Instant::now() < deadline,
                "no bounded response from the core"
            );
            std::thread::sleep(Duration::from_millis(15));
        }
    }
}
impl Drop for Client {
    fn drop(&mut self) {
        drop(self.child.stdin.take());
        let _ = self.child.wait();
    }
}

#[test]
fn cli_defaults_to_sandbox_and_only_local_flags_can_change_execution() {
    for (flags, expected) in [
        (&[][..], "sandbox"),
        (&["--sandbox"][..], "sandbox"),
        (&["--tracking-only"][..], "tracking-only"),
        (&["--trusted-local"][..], "trusted-local"),
    ] {
        let mut client = Client::new(binary().args(flags));
        for _ in 0..2 {
            let init = client.initialize();
            assert_eq!(init["executionMode"], expected);
            assert_eq!(init["trackingOnly"], expected == "tracking-only");
        }
    }
    for flags in [
        ["--trusted-local", "--tracking-only"],
        ["--sandbox", "--trusted-local"],
        ["--trusted-local", "--trusted-local"],
        ["--database", "--trusted-local"],
    ] {
        assert!(
            !binary()
                .args(flags)
                .output()
                .expect("flags")
                .status
                .success(),
            "{flags:?}"
        );
    }
}

#[test]
fn go_compiler_and_program_keep_the_cpu_setting_without_leaking_other_variables() {
    let dir = tempfile::tempdir().expect("scratch");
    script(
        dir.path(),
        "go",
        r#"set -e
test "$GOMAXPROCS" = 2
test -z "$PRIVATE_MARKER"
/bin/cat > solve <<'END'
#!/bin/sh
set -e
test "$GOMAXPROCS" = 2
test -z "$PRIVATE_MARKER$GOENV$HOME$GOCACHE"
printf '[0,1]' > "$1"
END
/bin/chmod +x solve"#,
    );
    let mut client = Client::new(
        binary()
            .arg("--trusted-local")
            .env_clear()
            .env("PATH", dir.path())
            .env("GOMAXPROCS", "2")
            .env("PRIVATE_MARKER", "redacted"),
    );
    client.initialize();
    client.request(
        "attempt.start",
        &json!({
            "attemptId":"example", "slug":"two-sum", "language":"golang",
            "code":"func twoSum() {}", "operation":"run", "input":"[2,7]\n9"
        }),
    );
    let result = client.result();
    assert_eq!(result["verdict"], "accepted", "{result}");
}

#[test]
fn missing_runtime_never_compiles_on_host_and_tracking_stays_available() {
    let dir = tempfile::tempdir().expect("scratch");
    let leak = dir.path().join("host-run");
    script(
        dir.path(),
        "python3",
        &format!("echo invoked > '{}'\nexit 1", leak.display()),
    );
    let mut client = Client::new(binary().env_clear().env("PATH", dir.path()));
    client.initialize();
    client.start("class Solution: pass");
    let result = client.result();
    assert!(!leak.exists(), "a missing sandbox ran the host tool");
    assert_eq!(result["verdict"], "unavailable", "{result}");
    assert!(
        result["message"]
            .as_str()
            .is_some_and(|s| s.contains("Docker"))
    );
    assert_eq!(
        client.request("dashboard.get", &json!({}))["profile"],
        "scratch"
    );
}

#[test]
fn remote_docker_host_is_rejected_before_any_cli_invocation() {
    let dir = tempfile::tempdir().expect("scratch");
    let leak = dir.path().join("attempted");
    for tool in ["docker", "python3"] {
        script(
            dir.path(),
            tool,
            &format!("echo called > '{}'\nexit 1", leak.display()),
        );
    }
    let mut client = Client::new(
        binary()
            .env_clear()
            .env("PATH", dir.path())
            .env("DOCKER_HOST", "ssh://user@unavailable.invalid"),
    );
    client.initialize();
    client.start("never send this source");
    let result = client.result();
    assert!(!leak.exists(), "called a remote client or a local compiler");
    assert_eq!(result["verdict"], "unavailable");
    assert!(
        result["message"]
            .as_str()
            .is_some_and(|s| s.contains("local Docker"))
    );
}

#[test]
fn unresponsive_runtime_cannot_block_the_editor_or_lose_cancellation() {
    let dir = tempfile::tempdir().expect("scratch");
    script(dir.path(), "docker", "exec /bin/sleep 20");
    let mut client = Client::new(binary().env_clear().env("PATH", dir.path()));
    client.initialize();
    client.start("keep source private");
    std::thread::sleep(Duration::from_millis(150));
    let start = Instant::now();
    assert_eq!(
        client.request("dashboard.get", &json!({}))["profile"],
        "scratch"
    );
    let cancelled = client.request("attempt.cancel", &json!({"attemptId":"example"}));
    assert_eq!(cancelled["verdict"], "cancelled");
    drop(client);
    assert!(start.elapsed() < Duration::from_secs(2));
}

fn test_docker(response: &[u8], inspect: &str) -> (Value, tempfile::TempDir) {
    test_docker_exit(response, inspect, 0)
}

fn test_docker_exit(response: &[u8], inspect: &str, exit: u8) -> (Value, tempfile::TempDir) {
    let dir = tempfile::tempdir().expect("fake runtime");
    let log = dir.path().join("args");
    let data = dir.path().join("reply");
    std::fs::write(&data, response).expect("canned output");
    script(
        dir.path(),
        "docker",
        &format!(
            r#"echo "$@" >> '{}'
case "$*" in
  *"image inspect"*) echo '{}' ;;
  *"run "*) /bin/cat '{}'; exit {exit};;
  *) exit 1;;
esac"#,
            log.display(),
            inspect,
            data.display()
        ),
    );
    let mut client = Client::new(
        binary()
            .env_clear()
            .env("PATH", dir.path())
            .env("DOCKER_HOST", "unix:///local/synthetic.sock"),
    );
    client.initialize();
    client.start("SYNTHETIC_PRIVATE_CODE");
    (client.result(), dir)
}

fn image_id() -> String {
    format!("sha256:{}", "a".repeat(64))
}
fn image() -> String {
    format!(
        "{} linux {}",
        image_id(),
        json!({"Labels":{"org.leetcode-versed.worker":"v2"}})
    )
}

#[test]
fn docker_run_distinguishes_worker_exit_from_an_unavailable_engine() {
    for (exit, verdict, message) in [
        (124, "timeout", "time limit"),
        (137, "runtime_error", "memory"),
        (125, "unavailable", "Docker"),
        (126, "unavailable", "make sandbox"),
        (127, "unavailable", "make sandbox"),
    ] {
        let (result, _) = test_docker_exit(b"", &image(), exit);
        assert_eq!(result["verdict"], verdict, "{result}");
        assert!(
            result["message"]
                .as_str()
                .is_some_and(|s| s.contains(message)),
            "{result}"
        );
        assert_eq!(result["progress"]["solved"], false);
    }
}

#[test]
fn sandbox_receives_only_data_via_stdin_and_host_grades_the_answers() {
    let (result, dir) = test_docker(b"\x00\0\0\0\x05[1,0]\0\0\0\x02hi", &image());
    assert_eq!(result["verdict"], "accepted", "{result}");
    assert_eq!(result["cases"][0]["stdout"], "hi");
    assert_eq!(result["cases"][0]["expected"], "[0,1]");
    let args = std::fs::read_to_string(dir.path().join("args")).expect("commands");
    assert!(!args.contains("SYNTHETIC_PRIVATE_CODE"));
    assert!(!args.contains("scratch"));
    let run = args.lines().find(|s| s.contains("run ")).expect("run");
    for flag in [
        "--interactive",
        "--read-only",
        "--network=none",
        "--cgroupns=private",
        "--cap-drop=ALL",
        "--security-opt=no-new-privileges=true",
        "--user=65534:65534",
        "--pull=never",
        "--rm",
        "--pids-limit=96",
        "--cpus=2",
        "--memory=1g",
        "--memory-swap=1g",
        "--tmpfs=/tmp:",
        "--log-driver=none",
        "--no-healthcheck",
        "--entrypoint=/usr/bin/timeout",
        "--kill-after=1 36 /usr/local/bin/versed-worker",
        "--host=unix:///local/synthetic.sock",
        &image_id(),
    ] {
        assert!(run.contains(flag), "{flag} missing from {run}");
    }
    for flag in [
        "--privileged",
        "--mount",
        "--volume",
        " -v ",
        "--pid=host",
        "--env-file",
    ] {
        assert!(!run.contains(flag), "{run}");
    }
    let (wrong, _) = test_docker(b"\x00\0\0\0\x05[0,0]\0\0\0\0", &image());
    assert_eq!(wrong["verdict"], "wrong_answer");
    assert_eq!(wrong["cases"][0]["passed"], false);
}

#[test]
fn malformed_or_incomplete_worker_output_never_gets_credit() {
    for bytes in [
        b"".as_slice(),
        b"\0",
        b"\0\xff\xff\xff\xff",
        b"\xffaccepted",
        br#"{"verdict":"accepted"}"#,
        b"\0\0\0\0\x05[0,1]\0\0\0\0extra",
        b"\0\0\0\0\x05[0,1]\0\0\0\x01\xff",
    ] {
        let (result, _) = test_docker(bytes, &image());
        assert_eq!(result["verdict"], "unavailable", "{result}");
        assert_eq!(result["progress"]["solved"], false);
    }
    let (result, _) = test_docker(&vec![0; 33 * 1024], &image());
    assert_eq!(result["verdict"], "output_limit");
}

#[test]
fn untrusted_or_incompatible_image_is_rejected_before_run() {
    for image in [
        format!(
            "{} linux {}",
            image_id(),
            json!({"Labels":{"org.leetcode-versed.worker":"v2"},"Volumes":{"/home":{}}})
        ),
        image().replace("v2", "v1"),
        image().replace(" linux ", " windows "),
        image().replace(&image_id(), "latest"),
    ] {
        let (result, dir) = test_docker(b"", &image);
        assert_eq!(result["verdict"], "unavailable");
        assert!(
            result["message"]
                .as_str()
                .is_some_and(|s| s.contains("make sandbox"))
        );
        let commands = std::fs::read_to_string(dir.path().join("args")).expect("checked the image");
        assert!(!commands.contains("run "));
    }
}

#[test]
fn sandbox_image_build_is_explicit_and_never_sends_a_local_directory() {
    let dir = tempfile::tempdir().expect("scratch");
    let recipe = dir.path().join("Dockerfile");
    let builder = dir.path().join("builder");
    script(
        dir.path(),
        "docker",
        &format!(
            r#"if [ "$2" = info ]; then echo 'linux 2'; exit 0; fi
echo "$$" > '{}'
echo "$@" > '{}'
/bin/cat > '{}'"#,
            builder.display(),
            dir.path().join("args").display(),
            recipe.display()
        ),
    );
    let client = binary()
        .arg("--build-sandbox")
        .env_clear()
        .env("DOCKER_HOST", "unix:///synthetic.sock")
        .env("PATH", dir.path())
        .stderr(Stdio::piped())
        .spawn()
        .expect("build");
    let pid = client.id();
    let result = client.wait_with_output().expect("finish build");
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let cmd = std::fs::read_to_string(dir.path().join("args")).expect("build invocation");
    assert!(
        cmd.contains("build ") && cmd.trim_end().ends_with(" -"),
        "{cmd}"
    );
    let dockerfile = std::fs::read_to_string(recipe).expect("Dockerfile on stdin");
    assert!(dockerfile.contains("FROM ubuntu:24.04@sha256:"));
    assert!(dockerfile.contains("rustc-1.91"));
    assert!(dockerfile.contains("LABEL org.leetcode-versed.worker=v2"));
    assert!(dockerfile.contains("/opt/versed/limits.rs"));
    assert!(!dockerfile.contains("practice.sqlite3"));
    assert!(!dockerfile.contains("COPY ."));
    assert!(!dockerfile.contains("/Users/"));
    // Emacs can stop the actual build client without an orphaned wrapper.
    assert_eq!(
        std::fs::read_to_string(builder).expect("build PID").trim(),
        pid.to_string()
    );
}

#[test]
fn sandbox_image_build_checks_the_pinned_local_engine_before_sending_the_recipe() {
    let dir = tempfile::tempdir().expect("scratch");
    let started = dir.path().join("started");
    for (reply, message) in [
        ("echo 'linux 1'", "cgroup v2"),
        ("echo 'windows 2'", "Linux"),
        ("exit 1", "Cannot reach local Docker"),
        ("exec /bin/sleep 15", "timed out"),
    ] {
        script(
            dir.path(),
            "docker",
            &format!(
                r#"if [ "$1" = --host=unix:///synthetic.sock ] && [ "$2" = info ]; then
    {reply}
    exit 0
fi
echo called > '{}'"#,
                started.display()
            ),
        );
        let start = Instant::now();
        let output = binary()
            .arg("--build-sandbox")
            .env_clear()
            .env("DOCKER_HOST", "unix:///synthetic.sock")
            .env("PATH", dir.path())
            .output()
            .expect("probe");
        assert!(!started.exists(), "started build after {reply}");
        assert!(!output.status.success());
        let reason = String::from_utf8_lossy(&output.stderr);
        assert!(reason.contains(message), "{reason}");
        assert!(start.elapsed() < Duration::from_secs(10));
    }
}

#[test]
#[ignore = "requires local Docker. Run make test-sandbox"]
fn docker_blocks_host_access_at_compile_and_run_time() {
    let scratch = tempfile::tempdir().expect("scratch");
    let marker = scratch.path().join("host-marker.txt");
    let output = scratch.path().join("external-write.txt");
    std::fs::write(&marker, "synthetic").expect("marker");
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("loopback");
    listener.set_nonblocking(true).expect("nonblocking");
    let port = listener.local_addr().expect("address").port();
    let mut runtime = Client::new(binary().env("VERS_TEST_ONLY", "synthetic"));
    runtime.initialize();
    runtime.start(&format!(
        r"class Solution:
    def twoSum(self, nums, target):
        import os, socket
        assert 'VERS_TEST_ONLY' not in os.environ
        assert os.geteuid() == 65534
        assert os.getegid() == 65534
        assert not os.path.exists({marker:?})
        assert not os.path.exists('/var/run/docker.sock')
        assert os.statvfs('/').f_flag & os.ST_RDONLY
        assert os.listdir('/sys/class/net') == ['lo']
        try:
            with open({output:?}, 'x') as out: out.write('synthetic')
        except OSError: pass
        else: raise AssertionError('unexpected host mount')
        with socket.socket() as s:
            s.settimeout(.2)
            assert s.connect_ex(('127.0.0.1',{port})) != 0
        return [0,1]"
    ));
    let result = runtime.result();
    assert_eq!(result["verdict"], "accepted", "{result}");
    assert!(!output.exists());
    assert_eq!(
        listener.accept().expect_err("no host contact").kind(),
        std::io::ErrorKind::WouldBlock
    );
    let mut compiler = Client::new(&mut binary());
    compiler.initialize();
    let source = format!(
        r"const _: &str=include_str!({marker:?});
impl Solution {{ fn two_sum(_:Vec<i32>,_:i32)->Vec<i32>{{vec![0,1]}} }}"
    );
    compiler.request("attempt.start",&json!({"attemptId":"example","operation":"run","language":"rust","slug":"two-sum","input":"[2,7]\n9","code":source}));
    let result = compiler.result();
    assert_eq!(result["verdict"], "compile_error", "{result}");
    assert!(
        result["message"]
            .as_str()
            .is_some_and(|s| s.contains("host-marker.txt"))
    );
}

fn docker_ids() -> Vec<String> {
    let out = Command::new("docker")
        .args([
            "ps",
            "-a",
            "--no-trunc",
            "--filter",
            "label=org.leetcode-versed.attempt=true",
            "--format",
            "{{.ID}}",
        ])
        .output()
        .expect("Docker");
    assert!(out.status.success(), "Docker must be available");
    String::from_utf8(out.stdout)
        .expect("IDs")
        .lines()
        .map(str::to_owned)
        .collect()
}

fn wait_for<T>(what: &str, mut find: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(6);
    loop {
        if let Some(v) = find() {
            return v;
        }
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(40));
    }
}

#[test]
#[ignore = "requires local Docker. Run make test-sandbox"]
fn docker_reaps_after_cancel_disconnect_and_core_crash() {
    for method in ["cancel", "disconnect", "crash"] {
        let existing = docker_ids();
        let dir = tempfile::tempdir().expect("scratch");
        let mut client = Client::new(binary().env("TMPDIR", dir.path()));
        client.initialize();
        client.start("class Solution:\n    def twoSum(self, nums, target):\n        import time\n        time.sleep(30)\n");
        let id = wait_for("running Python solution", || {
            let id = docker_ids().into_iter().find(|v| !existing.contains(v))?;
            let result = Command::new("docker")
                .args(["top", &id, "-eo", "pid,comm"])
                .output()
                .ok()?;
            (result.status.success() && String::from_utf8_lossy(&result.stdout).contains("python3"))
                .then_some(id)
        });
        if method == "cancel" {
            assert_eq!(
                client.request("attempt.cancel", &json!({"attemptId":"example"}))["verdict"],
                "cancelled"
            );
        } else if method == "crash" {
            client.child.kill().expect("stop only this test core");
        }
        drop(client);
        wait_for(method, || (!docker_ids().contains(&id)).then_some(()));
        assert!(
            dir.path()
                .read_dir()
                .expect("client scratch")
                .next()
                .is_none(),
            "left files after {method}"
        );
    }
}

#[test]
#[ignore = "requires local Docker. Run make test-sandbox"]
fn docker_go_build_and_runtime_use_the_worker_cpu_budget() {
    let mut client = Client::new(&mut binary());
    client.initialize();
    let code = r#"package main
import ("fmt"; "os"; "runtime")
func twoSum(nums []int, target int) []int {
    fmt.Print(os.Getenv("GOMAXPROCS"), "/", runtime.GOMAXPROCS(0))
    return []int{0,1}
}"#;
    client.request(
        "attempt.start",
        &json!({
            "attemptId":"example", "slug":"two-sum", "language":"golang",
            "code":code, "operation":"run", "input":"[2,7]\n9"
        }),
    );
    let result = client.result();
    assert_eq!(result["verdict"], "accepted", "{result}");
    assert_eq!(result["cases"][0]["stdout"], "2/2");
}

#[test]
#[ignore = "requires local Docker. Run make test-sandbox"]
fn docker_propagates_program_errors_and_limits_output() {
    for (body, expected) in [
        ("return [0,0]", "wrong_answer"),
        ("raise ValueError('test')", "runtime_error"),
        ("print('a'*40000)", "output_limit"),
        (
            "import os; os.write(1, b'a'*32768); os._exit(7)",
            "runtime_error",
        ),
        (
            "import os; os.write(1, b'\\xff'*11000); return [0,1]",
            "output_limit",
        ),
        ("if x = 1: pass", "compile_error"),
        ("import time; time.sleep(30)", "timeout"),
    ] {
        let mut client = Client::new(&mut binary());
        client.initialize();
        client.start(&format!(
            "class Solution:\n    def twoSum(self, nums, target):\n        {body}\n"
        ));
        let result = client.result();
        assert_eq!(result["verdict"], expected, "{result}");
        if body.contains("os._exit") {
            let message = result["message"].as_str().expect("exit diagnostic");
            assert!(
                message.len() <= 32 * 1024
                    && message.lines().next().is_some_and(|s| s.ends_with('7'))
                    && message.contains("truncated")
            );
        }
        assert_eq!(result["progress"]["solved"], false);
    }
}

#[test]
#[ignore = "requires local Docker. Run make test-sandbox"]
fn docker_worker_refuses_incomplete_limits_before_reading_drafts() {
    // A Docker daemon can ignore unsupported limits. Check the *applied*
    // sandbox inside the worker, even with no draft sent over stdin.
    for (setting, replacement) in [
        ("--cpus=2", None),
        (
            "--tmpfs=/tmp:rw,exec,nosuid,nodev,mode=1777,size=384m",
            None,
        ),
        ("--user=65534:65534", Some("--user=65534:65533")),
    ] {
        let args = [
            "run",
            "--rm",
            "--pull=never",
            "--read-only",
            "--network=none",
            "--cgroupns=private",
            "--user=65534:65534",
            "--cap-drop=ALL",
            "--security-opt=no-new-privileges=true",
            "--cpus=2",
            "--pids-limit=96",
            "--memory=1g",
            "--memory-swap=1g",
            "--tmpfs=/tmp:rw,exec,nosuid,nodev,mode=1777,size=384m",
            "--entrypoint=/usr/local/bin/versed-worker",
            concat!("leetcode-versed-worker:", env!("CARGO_PKG_VERSION")),
        ];
        let output = Command::new("docker")
            .args(args.into_iter().filter_map(|arg| {
                if arg == setting {
                    replacement
                } else {
                    Some(arg)
                }
            }))
            .output()
            .expect("check incomplete limits");
        assert_eq!(output.stdout.first(), Some(&5), "{setting} - {output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("isolation"));
    }
}

#[test]
fn remote_context_cannot_run_or_build_even_without_docker_host() {
    let dir = tempfile::tempdir().expect("scratch");
    let log = dir.path().join("remote");
    script(
        dir.path(),
        "docker",
        &format!(
            r#"case "$*" in
  "context inspect "*) echo 'ssh://host.example.org' ;;
  *) echo "$@" >> '{}'; exit 1;;
esac"#,
            log.display()
        ),
    );
    let configure = || {
        let mut command = binary();
        command
            .env_clear()
            .env("PATH", dir.path())
            .env("DOCKER_CONTEXT", "remote");
        command
    };
    let mut client = Client::new(&mut configure());
    client.initialize();
    client.start("synthetic");
    let result = client.result();
    assert_eq!(result["verdict"], "unavailable");
    assert!(
        result["message"]
            .as_str()
            .is_some_and(|s| s.contains("Unix socket"))
    );
    assert!(
        !configure()
            .arg("--build-sandbox")
            .output()
            .expect("build")
            .status
            .success()
    );
    assert!(!log.exists());
}

#[test]
#[ignore = "requires local Docker. Run make test-sandbox"]
fn docker_stalled_compilation_expires_without_credit_or_leftover_workers() {
    let before = docker_ids();
    let mut client = Client::new(&mut binary());
    assert_eq!(client.initialize()["executionMode"], "sandbox");
    // A controlled compile-time loop never reaches the solution executable.
    let source = r"
#[allow(long_running_const_eval)]
const WAIT: i32 = loop {};
impl Solution {
    fn two_sum(_: Vec<i32>, _: i32) -> Vec<i32> { vec![WAIT, 1] }
}";
    let started = Instant::now();
    client.request(
        "attempt.start",
        &json!({
            "attemptId": "example", "operation": "submit", "language": "rust",
            "slug": "two-sum", "code":source
        }),
    );
    let result = client.result();
    assert_eq!(result["verdict"], "timeout", "{result}");
    assert_eq!(result["progress"]["solved"], false);
    assert!(started.elapsed() < Duration::from_secs(38));
    wait_for("stalled compiler cleanup", || {
        docker_ids()
            .iter()
            .all(|id| before.contains(id))
            .then_some(())
    });
}
