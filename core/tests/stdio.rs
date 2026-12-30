use std::io::Write;
use std::process::{Command, Stdio};

use serde_json::Value;

#[test]
fn snapshot_cli_creates_a_reopenable_copy_without_touching_existing_files() {
    let scratch = tempfile::tempdir().expect("scratch directory");
    let input = scratch.path().join("player's practice.sqlite3");
    let destination = scratch.path().join("copy.sqlite3");
    let mut session = leetcode_versed_core::Session::with_database(input.clone());
    let request =
        br#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}"#;
    assert_eq!(
        session.handle_line(request).expect("init")["result"]["profile"],
        "local"
    );
    let mut command = Command::new(env!("CARGO_BIN_EXE_leetcode-versed-core"));
    command.arg("--snapshot").arg(&input).arg(&destination);
    let copy = command.output().expect("copy practice data");
    assert!(
        copy.status.success(),
        "{}",
        String::from_utf8_lossy(&copy.stderr)
    );
    assert!(destination.is_file());
    let saved = std::fs::read(&destination).expect("snapshot bytes");
    assert!(
        !command
            .output()
            .expect("refuse existing file")
            .status
            .success()
    );
    assert_eq!(std::fs::read(&destination).expect("preserved"), saved);
    let mut reopened = leetcode_versed_core::Session::with_database(destination);
    assert_eq!(
        reopened.handle_line(request).expect("init")["result"]["profile"],
        "local"
    );
}

#[test]
fn tracking_only_is_enforced_by_the_process_even_after_reinitializing() {
    let root = tempfile::tempdir().expect("scratch database directory");
    let mut child = Command::new(env!("CARGO_BIN_EXE_leetcode-versed-core"))
        .args(["--tracking-only", "--database"])
        .arg(root.path().join("practice.sqlite3"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("start a tracking session");
    child.stdin.take().expect("stdin").write_all(br#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}
{"jsonrpc":"2.0","id":2,"method":"quest.manual","params":{"slug":"two-sum","completed":true}}
{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":1,"trackingOnly":false}}
{"jsonrpc":"2.0","id":4,"method":"attempt.start","params":{"attemptId":"no-execution","slug":"two-sum","language":"rust","operation":"submit","code":"// disabled"}}
{"jsonrpc":"2.0","id":5,"method":"progress.get","params":{"slug":"two-sum"}}
"#).expect("send requests");
    let output = child.wait_with_output().expect("finish");
    assert!(output.status.success());
    let replies = String::from_utf8(output.stdout)
        .expect("UTF-8")
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).expect("JSON reply"))
        .collect::<Vec<_>>();
    assert_eq!(replies.len(), 5);
    for handshake in [&replies[0], &replies[2]] {
        assert_eq!(handshake["result"]["trackingOnly"], true);
        assert!(
            handshake["result"]["capabilities"]
                .as_array()
                .expect("methods")
                .iter()
                .all(|method| method != "attempt.start")
        );
    }
    assert_eq!(replies[3]["error"]["code"], -32014);
    assert_eq!(replies[4]["result"]["manual"], true);
    assert!(replies[4]["result"]["latest"].is_null());
    assert_eq!(replies[4]["result"]["submissions"], 0);
}

#[test]
fn version_flag_matches_the_packaged_core() {
    let output = Command::new(env!("CARGO_BIN_EXE_leetcode-versed-core"))
        .arg("--version")
        .output()
        .expect("run version command");
    assert!(output.status.success());
    assert_eq!(
        output.stdout,
        concat!("leetcode-versed-core ", env!("CARGO_PKG_VERSION"), "\n").as_bytes()
    );
    assert_eq!(output.stderr, b"");
}

#[test]
fn recovers_from_bad_frames_and_serves_both_languages_until_eof() {
    let mut core = Command::new(env!("CARGO_BIN_EXE_leetcode-versed-core"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("start the core");

    {
        let mut stdin = core.stdin.take().expect("open request pipe");
        stdin
            .write_all(b"bad json\n\xff\n")
            .expect("send invalid frames");
        stdin
            .write_all(&vec![b'x'; 1_100_000])
            .expect("send long frame");
        stdin
            .write_all(
                br#"
{"jsonrpc":"2.0","method":"initialize","id":1,"params":{"protocolVersion":1}}
{"jsonrpc":"2.0","method":"problem.get","id":"r","params":{"slug":"two-sum","language":"rust"}}
{"jsonrpc":"2.0","method":"problem.get","id":3,"params":{"slug":"two-sum","language":"python3"}}
"#,
            )
            .expect("send request lines");
    }

    let output = core.wait_with_output().expect("exit on EOF");
    assert!(output.status.success());
    assert_eq!(output.stderr, b"");
    let lines = String::from_utf8(output.stdout).expect("valid UTF-8");
    let replies: Vec<Value> = lines
        .lines()
        .map(|line| serde_json::from_str(line).expect("JSON frame"))
        .collect();
    assert_eq!(replies.len(), 6);
    assert_eq!(replies[0]["error"]["code"], -32700);
    assert_eq!(replies[1]["error"]["code"], -32700);
    assert_eq!(replies[2]["error"]["code"], -32600);
    assert_eq!(replies[3]["result"]["provider"], "fixture");
    assert_eq!(replies[4]["id"], "r");
    assert_eq!(replies[5]["id"], 3);
    for (reply, lang, entry) in [
        (&replies[4], "rust", "impl Solution {\n    pub fn two_sum("),
        (&replies[5], "python3", "class Solution:\n    def twoSum("),
    ] {
        let problem = &reply["result"];
        assert_eq!(problem["language"], lang);
        assert_eq!(problem["testInput"], "[2,7,11,15]\n9");
        assert_eq!(problem["expectedOutput"], "[0,1]");
        assert!(
            problem["description"]
                .as_str()
                .expect("description")
                .contains('—')
        );
        assert!(
            problem["starterCode"]
                .as_str()
                .expect("template")
                .starts_with(entry)
        );
    }
}
