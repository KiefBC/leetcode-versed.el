use super::execution::{
    COMPILE_TRUNCATION_NOTICE, TIMEOUT, format_compile_error, has_go_package_clause,
};
use super::*;
use std::process::Command;
use std::sync::atomic::Ordering;
use std::thread;
use std::time::{Duration, Instant};

#[test]
fn validates_custom_input_before_running_code() {
    let mut valid = parse_cases("two-sum", Some(" [3, 3]\n 6\n\n[-2147483648,1,2]\n3\n"))
        .expect("two pairs")
        .into_iter();
    for pair in ["[0,1]", "[1,2]"] {
        let result = valid.next().expect("case").grade(pair.into(), "");
        assert_eq!(result["passed"], true);
    }
    for invalid in [
        "",
        "[]\n0",
        "[1,2]",
        "[1,2]\n3.0",
        "[false,1]\n1",
        "[1,2,3]\n10",
        "[1,1,2]\n3",
        "[1,2,3,4]\n5",
    ] {
        let result = run(
            "two-sum",
            "rust",
            "invalid code",
            Some(invalid),
            &AtomicBool::new(false),
        );
        assert_eq!(result["verdict"], "invalid_input");
    }
}

const RUST_TWO_SUM: &str = r#"
            impl Solution {
                pub fn two_sum(nums: Vec<i32>, target: i32) -> Vec<i32> {
                    println!("found a pair");
                    for (i, n) in nums.iter().enumerate() {
                        for j in 0..i {
                            if n + nums[j] == target {return vec![i as i32, j as i32]}
                        }
                    }
                    vec![]
                }
            }
        "#;

#[test]
fn rust_suite_accepts_reversed_indices_separately_from_debug_output() {
    let code = RUST_TWO_SUM;
    let result = run("two-sum", "rust", code, None, &AtomicBool::new(false));
    assert_eq!(result["verdict"], "accepted", "{result}");
    assert_eq!(result["cases"].as_array().expect("case results").len(), 6);
    assert_eq!(result["cases"][0]["stdout"], "found a pair\n");
}

#[test]
fn rust_rejects_bad_indices_and_reports_compiler_errors() {
    let cancel = AtomicBool::new(false);
    let input = Some("[3,3]\n6");
    let code = "impl Solution { fn two_sum(_:Vec<i32>,_:i32)->Vec<i32>{vec![0,0]} }";
    let result = run("two-sum", "rust", code, input, &cancel);
    assert_eq!(result["verdict"], "wrong_answer", "{result}");
    assert_eq!(result["cases"][0]["passed"], false);
    let result = run("two-sum", "rust", "impl Solution {", input, &cancel);
    assert_eq!(result["verdict"], "compile_error", "{result}");
    assert!(
        result["message"]
            .as_str()
            .expect("diagnostic")
            .contains("solution.rs")
    );
}

#[test]
fn handles_cancellation_and_timer_expiry() {
    let cancel = AtomicBool::new(true);
    let result = run("two-sum", "rust", "", None, &cancel);
    assert_eq!(result["verdict"], "cancelled");
    let mut job = Job {
        cancel: &AtomicBool::new(false),
        deadline: Instant::now(),
        remaining: OUTPUT_LIMIT,
        dir: tempfile::tempdir().expect("scratch directory"),
    };
    let result = job.execute(Command::new("rustc"), "compile_error");
    assert!(matches!(result, Err(Failure("timeout", _))));
}

#[test]
#[cfg(unix)]
fn stops_a_running_child_before_the_deadline() {
    let cancel = AtomicBool::new(false);
    let mut job = Job {
        cancel: &cancel,
        deadline: Instant::now() + TIMEOUT,
        remaining: OUTPUT_LIMIT,
        dir: tempfile::tempdir().expect("scratch directory"),
    };
    thread::scope(|scope| {
        let mut cmd = Command::new("/bin/sleep");
        cmd.arg("5");
        scope.spawn(|| {
            thread::sleep(Duration::from_millis(100));
            cancel.store(true, Ordering::Relaxed);
        });
        let start = Instant::now();
        assert!(matches!(
            job.execute(cmd, "runtime_error"),
            Err(Failure("cancelled", _))
        ));
        assert!(start.elapsed() < Duration::from_secs(3));
    });
}

fn python_available() -> bool {
    Command::new("python3")
        .arg("--version")
        .output()
        .is_ok_and(|out| out.status.success())
}

#[test]
fn python_checks_types_and_limits_output_when_installed() {
    if !python_available() {
        return;
    }
    let trial = |body: &str| {
        let program = format!(
            "class Solution:\n    def twoSum(self, nums: List[int], target: int):\n        {body}\n"
        );
        run(
            "two-sum",
            "python3",
            &program,
            Some("[3,3]\n6"),
            &AtomicBool::new(false),
        )
    };
    for (body, verdict) in [
        ("return [0,1]", "accepted"),
        ("return [False,True]", "wrong_answer"),
        ("return (0,1)", "wrong_answer"),
        ("return None", "wrong_answer"),
        ("raise RuntimeError()", "runtime_error"),
        ("print('x' * 100000)", "output_limit"),
    ] {
        let result = trial(body);
        assert_eq!(result["verdict"], verdict, "{result}");
    }
}

const RUST_OTHER: &str = r#"
            impl Solution {
                fn contains_duplicate(nums: Vec<i32>) -> bool {
                    nums.iter().collect::<std::collections::HashSet<_>>().len() != nums.len()
                }
                fn is_anagram(s: String, t: String) -> bool {
                    let mut a = s.into_bytes();
                    let mut b = t.into_bytes();
                    a.sort();
                    b.sort();
                    a == b
                }
                fn is_subsequence(s: String, t: String) -> bool {
                    let mut wanted = s.bytes().peekable();
                    for b in t.bytes() {
                        if wanted.peek() == Some(&b) { wanted.next(); }
                    }
                    wanted.next().is_none()
                }
                fn is_valid(mut s: String) -> bool {
                    while !s.is_empty() {
                        let next = s.replace("()", "").replace("[]", "").replace("{}", "");
                        if next == s { return false; }
                        s = next;
                    }
                    true
                }
                fn group_anagrams(strs: Vec<String>) -> Vec<Vec<String>> {
                    let mut groups = std::collections::BTreeMap::new();
                    for word in strs {
                        let mut key = word.as_bytes().to_vec();
                        key.sort();
                        groups.entry(key).or_insert_with(Vec::new).push(word);
                    }
                    groups.into_values().rev().collect()
                }
            }
        "#;

#[test]
fn rust_accepts_the_remaining_campaign_suites() {
    let rust = RUST_OTHER;
    for slug in [
        "contains-duplicate",
        "valid-anagram",
        "is-subsequence",
        "valid-parentheses",
        "group-anagrams",
    ] {
        let result = run(slug, "rust", rust, None, &AtomicBool::new(false));
        assert_eq!(result["verdict"], "accepted", "{slug}: {result}");
    }
}

const PYTHON_ALL: &str = r"
class Solution:
    def containsDuplicate(self, nums: List[int]) -> bool:
        return len(nums) != len(set(nums))

    def isAnagram(self, s: str, t: str) -> bool:
        return sorted(s) == sorted(t)

    def isSubsequence(self, s: str, t: str) -> bool:
        remaining = iter(t)
        return all(c in remaining for c in s)

    def isValid(self, s: str) -> bool:
        while '()' in s or '[]' in s or '{}' in s:
            s = s.replace('()', '').replace('[]', '').replace('{}', '')
        return not s

    def groupAnagrams(self, strs: List[str]) -> List[List[str]]:
        groups = {}
        for word in strs:
            groups.setdefault(tuple(sorted(word)), []).append(word)
        return list(groups.values())

    def twoSum(self, nums: List[int], target: int) -> List[int]:
        seen = {}
        for i, n in enumerate(nums):
            if target - n in seen:
                return [i, seen[target - n]]
            seen[n] = i
        ";

#[test]
fn python_accepts_all_campaign_suites() {
    if !python_available() {
        return;
    }
    let python = PYTHON_ALL;
    for problem in crate::PROBLEMS.iter() {
        let slug = problem["slug"].as_str().expect("slug");
        let result = run(slug, "python3", python, None, &AtomicBool::new(false));
        assert_eq!(result["verdict"], "accepted", "{slug}: {result}");
    }
}

#[test]
fn go_starters_match_the_offline_signatures() {
    for problem in crate::PROBLEMS.iter() {
        let slug = problem["slug"].as_str().expect("slug");
        let starter = problem["starterCode"]["golang"]
            .as_str()
            .expect("Go starter");
        let (signature, _, _) = go_solution(slug);
        assert!(starter.starts_with(signature), "{slug}: {starter}");
        assert!(starter.contains(r#"panic("TODO")"#));
    }
}

fn go_solution(slug: &str) -> (&'static str, &'static str, &'static str) {
    match slug {
        "two-sum" => (
            "func twoSum(nums []int, target int) []int",
            r#"import "fmt""#,
            r#"fmt.Println("debug")
            seen := make(map[int]int)
            for i, n := range nums {
                if j, ok := seen[target-n]; ok { return []int{i, j} }
                seen[n] = i
            }
            return nil"#,
        ),
        "contains-duplicate" => (
            "func containsDuplicate(nums []int) bool",
            "",
            r"seen := make(map[int]bool)
            for _, n := range nums {
                if seen[n] { return true }
                seen[n] = true
            }
            return false",
        ),
        "valid-anagram" => (
            "func isAnagram(s string, t string) bool",
            "",
            r"var counts [26]int
            for _, c := range s { counts[c-'a']++ }
            for _, c := range t { counts[c-'a']-- }
            return counts == [26]int{}",
        ),
        "is-subsequence" => (
            "func isSubsequence(s string, t string) bool",
            "",
            r"i := 0
            for j := 0; j < len(t) && i < len(s); j++ {
                if s[i] == t[j] { i++ }
            }
            return i == len(s)",
        ),
        "valid-parentheses" => (
            "func isValid(s string) bool",
            r#"import "strings""#,
            r#"r := strings.NewReplacer("()", "", "[]", "", "{}", "")
            for len(s) > 0 {
                next := r.Replace(s)
                if next == s { return false }
                s = next
            }
            return true"#,
        ),
        "group-anagrams" => (
            "func groupAnagrams(strs []string) [][]string",
            r#"import "sort""#,
            r"groups := make(map[string][]string)
            for _, s := range strs {
                letters := []byte(s)
                sort.Slice(letters, func(i, j int) bool { return letters[i] < letters[j] })
                key := string(letters)
                groups[key] = append(groups[key], s)
            }
            var result [][]string
            for _, group := range groups { result = append(result, group) }
            return result",
        ),
        _ => panic!("Missing Go example for {slug}"),
    }
}

fn go_available() -> bool {
    Command::new("go")
        .env("GOTOOLCHAIN", "local")
        .env("MISE_OFFLINE", "1")
        .env("MISE_AUTO_INSTALL", "0")
        .arg("version")
        .output()
        .is_ok_and(|out| out.status.success())
}

#[test]
fn go_accepts_all_campaign_suites() {
    if !go_available() {
        return;
    }
    for problem in crate::PROBLEMS.iter() {
        let slug = problem["slug"].as_str().expect("slug");
        let starter = problem["starterCode"]["golang"]
            .as_str()
            .expect("Go starter");
        let (_, imports, body) = go_solution(slug);
        let code = format!("{imports}\n{}", starter.replace(r#"panic("TODO")"#, body));
        let result = run(slug, "golang", &code, None, &AtomicBool::new(false));
        assert_eq!(result["verdict"], "accepted", "{slug}: {result}");
        if slug == "two-sum" {
            assert_eq!(result["cases"][0]["stdout"], "debug\n");
        }
    }
}

#[test]
fn go_rejects_bad_answers_and_reports_the_original_source_line() {
    if !go_available() {
        return;
    }
    let run_go = |source| {
        run(
            "contains-duplicate",
            "golang",
            source,
            Some("[1,1]"),
            &AtomicBool::new(false),
        )
    };
    let wrong = run_go("package main\nfunc containsDuplicate(nums []int) bool { return false }");
    assert_eq!(wrong["verdict"], "wrong_answer", "{wrong}");
    let invalid = run_go("func containsDuplicate(nums []int) bool {\n return missing\n}");
    assert_eq!(invalid["verdict"], "compile_error", "{invalid}");
    assert!(
        invalid["message"]
            .as_str()
            .expect("diagnostic")
            .contains("solution.go:2"),
        "{invalid}"
    );
    let panic = run_go(r#"func containsDuplicate(nums []int) bool { panic("TODO") }"#);
    assert_eq!(panic["verdict"], "runtime_error", "{panic}");
}

#[test]
fn unavailable_compiler_does_not_become_a_compile_error() {
    let mut job = Job {
        cancel: &AtomicBool::new(false),
        deadline: Instant::now() + TIMEOUT,
        remaining: OUTPUT_LIMIT,
        dir: tempfile::tempdir().expect("scratch directory"),
    };
    let compiler = Command::new(job.dir.path().join("go"));
    assert!(
        matches!(job.execute(compiler, "compile_error"), Err(Failure("unavailable", msg)) if msg.contains("go"))
    );
    let missing = Command::new(job.dir.path().join("absent-compiler"));
    assert!(matches!(
        job.compile(missing),
        Err(Failure("unavailable", _))
    ));
}

#[cfg(unix)]
#[test]
fn a_real_program_can_exit_127_without_being_reported_missing() {
    let mut job = Job {
        cancel: &AtomicBool::new(false),
        deadline: Instant::now() + TIMEOUT,
        remaining: OUTPUT_LIMIT,
        dir: tempfile::tempdir().expect("scratch directory"),
    };
    let mut program = Command::new("/bin/sh");
    program.args(["-c", "exit 127"]);
    assert!(matches!(
        job.execute(program, "runtime_error"),
        Err(Failure("runtime_error", diagnostic)) if diagnostic.contains("127")
    ));
}

#[test]
fn fixture_examples_match_the_oracles() {
    for problem in crate::PROBLEMS.iter() {
        let slug = problem["slug"].as_str().expect("slug");
        let input = problem["testInput"].as_str().expect("example input");
        let mut cases = parse_cases(slug, Some(input)).expect("valid example");
        assert_eq!(cases.len(), 1);
        let output = problem["expectedOutput"].as_str().expect("example output");
        let result = cases.pop().expect("one case").grade(output.to_owned(), "");
        assert_eq!(result["passed"], true, "{slug}: {result}");
    }
}

#[test]
fn rejects_python_truthy_non_booleans_and_nested_tuples() {
    if !python_available() {
        return;
    }
    for (slug, input, method) in [
        (
            "contains-duplicate",
            "[2,2]",
            "containsDuplicate(self, nums): return 1",
        ),
        (
            "valid-parentheses",
            r#""(]""#,
            "isValid(self, s): return []",
        ),
        (
            "group-anagrams",
            r#"["ab","ba"]"#,
            "groupAnagrams(self, strs): return [tuple(strs)]",
        ),
    ] {
        let result = run(
            slug,
            "python3",
            &format!("class Solution:\n    def {method}"),
            Some(input),
            &AtomicBool::new(false),
        );
        assert_eq!(result["verdict"], "wrong_answer", "{slug}: {result}");
    }
}

#[test]
fn go_accepts_leading_comments_before_package_main_and_preserves_snippets_and_lines() {
    if !go_available() {
        return;
    }
    let run_go = |slug, source, input| run(slug, "golang", source, input, &AtomicBool::new(false));

    let (_, imports, body) = go_solution("two-sum");
    let line_commented = format!(
        "// Leading line comment\npackage main\n{imports}\nfunc twoSum(nums []int, target int) []int {{\n{body}\n}}\n"
    );
    let result = run_go("two-sum", &line_commented, Some("[2,7,11,15]\n9"));
    assert_eq!(result["verdict"], "accepted", "{result}");

    let block_commented = format!(
        "// line with /* marker\n/* block comment\n   with // marker */\npackage main\n{imports}\nfunc twoSum(nums []int, target int) []int {{\n{body}\n}}\n"
    );
    let result = run_go("two-sum", &block_commented, Some("[2,7,11,15]\n9"));
    assert_eq!(result["verdict"], "accepted", "{result}");

    let commented_error = "// header\n/* block\n   comment */\npackage main\n\nfunc containsDuplicate(nums []int) bool {\n    return missing\n}\n";
    let result = run_go("contains-duplicate", commented_error, Some("[1,1]"));
    assert_eq!(result["verdict"], "compile_error", "{result}");
    assert!(
        result["message"]
            .as_str()
            .expect("diagnostic")
            .contains("solution.go:7"),
        "{result}"
    );

    let snippet_with_commented_package = "// package main is added by the runner\n/* package main */\nimport \"fmt\"\nfunc containsDuplicate(nums []int) bool {\n    _ = fmt.Sprint(nums)\n    return true\n}\n";
    let result = run_go(
        "contains-duplicate",
        snippet_with_commented_package,
        Some("[1,1]"),
    );
    assert_eq!(result["verdict"], "accepted", "{result}");

    let snippet_error = "// package main in comment\n/* block */\nfunc containsDuplicate(nums []int) bool {\n    return missing\n}\n";
    let result = run_go("contains-duplicate", snippet_error, Some("[1,1]"));
    assert_eq!(result["verdict"], "compile_error", "{result}");
    assert!(
        result["message"]
            .as_str()
            .expect("diagnostic")
            .contains("solution.go:4"),
        "{result}"
    );
}

#[test]
fn group_anagrams_preflights_output_budget_before_executing() {
    let cancel = AtomicBool::new(false);

    // 320 words of 100 lowercase ASCII letters cannot fit in 32 KiB even as 1 compact group.
    let too_large_single = json!(vec!["a".repeat(100); 320]).to_string();
    let result = run(
        "group-anagrams",
        "rust",
        "invalid code",
        Some(&too_large_single),
        &cancel,
    );
    assert_eq!(result["verdict"], "invalid_input", "{result}");
    assert!(
        result["message"]
            .as_str()
            .expect("invalid_input message")
            .contains("32 KiB"),
        "{result}"
    );

    // Multiple cases each under 32 KiB whose combined minimum answers exceed 32 KiB.
    let one_medium_case = json!(vec!["a".repeat(100); 100]).to_string();
    let too_large_multi = vec![one_medium_case; 4].join("\n");
    let result = run(
        "group-anagrams",
        "rust",
        "invalid code",
        Some(&too_large_multi),
        &cancel,
    );
    assert_eq!(result["verdict"], "invalid_input", "{result}");

    // 1 byte over the 32,768-byte limit must be rejected before executing.
    let mut over_by_one_words = vec!["a".repeat(100); 318];
    over_by_one_words.push("b".repeat(7));
    let over_by_one_input = json!(over_by_one_words).to_string();
    let result = run(
        "group-anagrams",
        "rust",
        "invalid code",
        Some(&over_by_one_input),
        &cancel,
    );
    assert_eq!(result["verdict"], "invalid_input", "{result}");
}

fn exact_32kib_group_anagrams_input() -> String {
    // Exact 32,768-byte compact JSON boundary:
    // Group 1: 318 words of 100 'a's -> "[" + 318*102 + 317 + "]" = 32,755 bytes
    // Outer "[]" (2) + "," between groups (1) + Group 2 `["bbbbbb"]` (10) = 32,768 bytes.
    let mut exact_words = vec!["a".repeat(100); 318];
    exact_words.push("b".repeat(6));
    json!(exact_words).to_string()
}

#[test]
fn group_anagrams_matches_exact_32kib_across_languages_without_encoder_whitespace_bloat() {
    let cancel = AtomicBool::new(false);
    let exact_input = exact_32kib_group_anagrams_input();

    let rust_code = r"
        impl Solution {
            fn group_anagrams(strs: Vec<String>) -> Vec<Vec<String>> {
                let mut groups = std::collections::BTreeMap::new();
                for word in strs {
                    let mut key = word.as_bytes().to_vec();
                    key.sort_unstable();
                    groups.entry(key).or_insert_with(Vec::new).push(word);
                }
                groups.into_values().collect()
            }
        }
    ";
    let rust_result = run(
        "group-anagrams",
        "rust",
        rust_code,
        Some(&exact_input),
        &cancel,
    );
    assert_eq!(rust_result["verdict"], "accepted", "{rust_result}");

    // Strict 32 KiB cap: adding even 1 byte of stdout on the exact 32 KiB case hits output_limit.
    let rust_plus_one = rust_code.replacen("let mut groups", "print!(\"x\"); let mut groups", 1);
    let over_runtime = run(
        "group-anagrams",
        "rust",
        &rust_plus_one,
        Some(&exact_input),
        &cancel,
    );
    assert_eq!(over_runtime["verdict"], "output_limit", "{over_runtime}");

    if python_available() {
        let python_code = r"
class Solution:
    def groupAnagrams(self, strs: List[str]) -> List[List[str]]:
        groups = {}
        for word in strs:
            groups.setdefault(tuple(sorted(word)), []).append(word)
        return list(groups.values())
";
        let py_result = run(
            "group-anagrams",
            "python3",
            python_code,
            Some(&exact_input),
            &cancel,
        );
        assert_eq!(py_result["verdict"], "accepted", "{py_result}");
    }

    if go_available() {
        let (sig, imports, body) = go_solution("group-anagrams");
        let go_code = format!("{imports}\n{sig} {{\n{body}\n}}\n");
        let go_result = run(
            "group-anagrams",
            "golang",
            &go_code,
            Some(&exact_input),
            &cancel,
        );
        assert_eq!(go_result["verdict"], "accepted", "{go_result}");
    }
}

#[test]
fn compiler_errors_stay_bounded_compile_error_and_warnings_do_not_consume_quota() {
    use std::fmt::Write as _;

    let cancel = AtomicBool::new(false);

    // 1. Long rustc compile error (> 32 KiB) must remain compile_error, bounded to <= 32 KiB,
    //    with explicit truncation notice instead of becoming output_limit.
    let mut many_errors =
        String::from("impl Solution {\n    fn contains_duplicate(_nums: Vec<i32>) -> bool {\n");
    for i in 0..300 {
        let _ = writeln!(many_errors, "        let _v{i}: i32 = \"err_{i}\";");
    }
    many_errors.push_str("        false\n    }\n}\n");
    let err_result = run(
        "contains-duplicate",
        "rust",
        &many_errors,
        Some("[1,1]"),
        &cancel,
    );
    assert_eq!(err_result["verdict"], "compile_error", "{err_result}");
    let message = err_result["message"].as_str().expect("compile message");
    assert!(
        message.len() as u64 <= OUTPUT_LIMIT,
        "compile_error exceeded 32 KiB: {} bytes",
        message.len()
    );
    assert!(message.contains("solution.rs"), "{message}");
    assert!(
        message.to_ascii_lowercase().contains("truncat"),
        "missing explicit truncation notice: {message}"
    );

    // 2. Python syntax error on a long line must remain bounded compile_error.
    if python_available() {
        let long_py_error = format!(
            "class Solution:\n    def containsDuplicate(self, nums):\n        return [{} =\n",
            "1,".repeat(20_000)
        );
        let py_err = run(
            "contains-duplicate",
            "python3",
            &long_py_error,
            Some("[1,1]"),
            &cancel,
        );
        assert_eq!(py_err["verdict"], "compile_error", "{py_err}");
        let py_msg = py_err["message"].as_str().expect("python compile message");
        assert!(py_msg.len() as u64 <= OUTPUT_LIMIT);
    }

    // 3. Long Go compile error (> 32 KiB) must remain bounded compile_error with truncation.
    if go_available() {
        let huge_ident = format!("missing_{}", "a".repeat(40_000));
        let long_go_error =
            format!("func containsDuplicate(nums []int) bool {{\n    return {huge_ident}\n}}\n");
        let go_err = run(
            "contains-duplicate",
            "golang",
            &long_go_error,
            Some("[1,1]"),
            &cancel,
        );
        assert_eq!(go_err["verdict"], "compile_error", "{go_err}");
        let go_msg = go_err["message"].as_str().expect("go compile message");
        assert!(go_msg.len() as u64 <= OUTPUT_LIMIT);
        assert!(go_msg.contains("solution.go:2"), "{go_msg}");
        assert!(go_msg.to_ascii_lowercase().contains("truncat"), "{go_msg}");
    }

    // 4. Successful compiler warnings (> 32 KiB) must not fail compilation or reduce the 32 KiB
    //    runtime case output quota.
    let mut noisy_rust = String::from(
        "impl Solution {\n    fn group_anagrams(strs: Vec<String>) -> Vec<Vec<String>> {\n",
    );
    for i in 0..300 {
        let _ = writeln!(noisy_rust, "        let unused_compiler_warning_{i} = {i};");
    }
    noisy_rust.push_str(
        r"        let mut groups = std::collections::BTreeMap::new();
        for word in strs {
            let mut key = word.as_bytes().to_vec();
            key.sort_unstable();
            groups.entry(key).or_insert_with(Vec::new).push(word);
        }
        groups.into_values().collect()
    }
}
",
    );
    let exact_input = exact_32kib_group_anagrams_input();
    let warn_result = run(
        "group-anagrams",
        "rust",
        &noisy_rust,
        Some(&exact_input),
        &cancel,
    );
    assert_eq!(warn_result["verdict"], "accepted", "{warn_result}");
}

#[test]
fn detects_go_package_clauses_past_comments_and_ignores_commented_out_packages() {
    for has_clause in [
        "package main\n",
        "// comment\npackage main\n",
        "/* block */\npackage main\n",
        "/* block */package main\n",
        "/* a *//* b */package\tmain\n",
        "package/*comment*/main\n",
        "\u{FEFF}// comment\npackage main\n",
        "// /* not block\npackage main\n",
        "/* // not line */\npackage main\n",
    ] {
        assert!(
            has_go_package_clause(has_clause),
            "expected true: {has_clause:?}"
        );
    }
    for snippet in [
        "",
        "// only comment",
        "// package main\nfunc twoSum() {}",
        "/* package main */\nfunc twoSum() {}",
        "/* unterminated\npackage main",
        "package_helper := 1",
        "packaged := 1",
    ] {
        assert!(
            !has_go_package_clause(snippet),
            "expected false: {snippet:?}"
        );
    }
}

#[test]
fn format_compile_error_bounds_output_at_utf8_boundaries() {
    let limit = usize::try_from(OUTPUT_LIMIT).expect("32 KiB fits in usize");
    let status = Command::new("sh")
        .args(["-c", "exit 1"])
        .status()
        .expect("exit status");
    let small = format_compile_error(status, b"error: bad syntax\n", false);
    assert_eq!(small, format!("{status}\nerror: bad syntax\n"));

    // Multi-byte UTF-8 characters near the 32 KiB boundary must truncate cleanly without panic.
    let utf8_heavy = "é".repeat(20_000);
    let truncated = format_compile_error(status, &utf8_heavy.as_bytes()[..limit], true);
    assert!(truncated.len() <= limit);
    assert!(truncated.ends_with(COMPILE_TRUNCATION_NOTICE));

    // Even when raw output was not truncated, adding the status line must not exceed 32 KiB.
    let exact_bytes = vec![b'x'; limit - 2];
    let bounded = format_compile_error(status, &exact_bytes, false);
    assert!(bounded.len() <= limit);
    assert!(bounded.ends_with(COMPILE_TRUNCATION_NOTICE));
}

#[test]
#[ignore = "requires an explicitly built, local Docker worker. Run make test-sandbox"]
fn docker_all_local_suites_use_the_host_oracles() {
    for problem in crate::PROBLEMS.iter() {
        let slug = problem["slug"].as_str().expect("slug");
        let (_, imports, body) = go_solution(slug);
        let starter = problem["starterCode"]["golang"]
            .as_str()
            .expect("Go starter");
        let go = format!("{imports}\n{}", starter.replace(r#"panic("TODO")"#, body));
        let rust = if slug == "two-sum" {
            RUST_TWO_SUM
        } else {
            RUST_OTHER
        };
        for (language, code) in [
            ("rust", rust),
            ("python3", PYTHON_ALL),
            ("golang", go.as_str()),
        ] {
            let result = run_with(
                crate::Execution::Sandbox,
                slug,
                language,
                code,
                None,
                &AtomicBool::new(false),
            );
            assert_eq!(result["verdict"], "accepted", "{slug} {language}: {result}");
            assert_eq!(
                result["cases"].as_array().expect("results").len(),
                problem["suite"].as_array().expect("suite").len()
            );
        }
    }
}
