//! Parse complete cases before executing any code. The core computes expected
//! answers independently of the language adapters and the editable solution.
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

enum Answer {
    Pair([usize; 2]),
    Boolean(bool),
    Groups(Vec<Vec<String>>),
}

impl Answer {
    fn min_output_bytes(&self) -> u64 {
        match self {
            Self::Pair(pair) => json!(pair).to_string().len() as u64,
            Self::Boolean(true) => 4,
            Self::Boolean(false) => 5,
            Self::Groups(groups) => {
                let inner: u64 = groups
                    .iter()
                    .map(|group| {
                        let commas = group.len().saturating_sub(1) as u64;
                        let words: u64 = group.iter().map(|word| word.len() as u64 + 2).sum();
                        2 + commas + words
                    })
                    .sum();
                2 + groups.len().saturating_sub(1) as u64 + inner
            }
        }
    }
}

pub(super) struct Case {
    pub(super) args: Vec<String>,
    input: String,
    expected: Answer,
}

impl Case {
    pub(super) fn min_output_bytes(&self) -> u64 {
        self.expected.min_output_bytes()
    }
    pub(super) fn grade(self, mut actual: String, stdout: &str) -> Value {
        let (expected, passed) = match self.expected {
            Answer::Pair(pair) => {
                let passed = serde_json::from_str::<[usize; 2]>(&actual).is_ok_and(|indices| {
                    actual = json!(indices).to_string();
                    indices == pair || indices == [pair[1], pair[0]]
                });
                (json!(pair), passed)
            }
            Answer::Boolean(value) => (json!(value), actual == value.to_string()),
            Answer::Groups(groups) => {
                let passed =
                    serde_json::from_str::<Vec<Vec<String>>>(&actual).is_ok_and(|mut answer| {
                        actual = json!(answer).to_string();
                        canonicalize(&mut answer);
                        answer == groups
                    });
                (json!(groups), passed)
            }
        };
        json!({
            "input": self.input, "expected": expected.to_string(),
            "actual": actual, "passed": passed, "stdout": stdout,
        })
    }
}

fn number_array(line: &str) -> Result<Vec<i32>, &'static str> {
    let nums = serde_json::from_str::<Vec<i32>>(line)
        .map_err(|_| "Enter a JSON array of 32-bit integers")?;
    if !(1..=10_000).contains(&nums.len()) {
        return Err("Use 1 to 10000 numbers per case");
    }
    Ok(nums)
}

fn two_sum(line: &str, target: Option<&str>) -> Result<Case, &'static str> {
    let nums = number_array(line)?;
    let target = target
        .and_then(|s| serde_json::from_str::<i32>(s).ok())
        .ok_or("Put a 32-bit integer target on the line after each array")?;

    // Track multiplicity so duplicate values and ambiguous inputs are distinct.
    let mut seen = HashMap::new();
    let mut pair = None;
    for (i, &n) in nums.iter().enumerate() {
        if let Some(&(j, repeated)) = target.checked_sub(n).and_then(|v| seen.get(&v)) {
            if repeated || pair.is_some() {
                return Err("More than one pair sums to the target");
            }
            pair = Some([j, i]);
        }
        seen.entry(n)
            .and_modify(|(_, repeated)| *repeated = true)
            .or_insert((i, false));
    }
    let mut args = vec![target.to_string()];
    args.extend(nums.iter().map(i32::to_string));
    Ok(Case {
        args,
        input: format!("{}\n{target}", json!(nums)),
        expected: Answer::Pair(pair.ok_or("No pair sums to the target")?),
    })
}

fn contains_duplicate(line: &str) -> Result<Case, &'static str> {
    let nums = number_array(line)?;
    let mut seen = HashSet::new();
    Ok(Case {
        args: nums.iter().map(i32::to_string).collect(),
        input: json!(nums).to_string(),
        expected: Answer::Boolean(nums.iter().any(|n| !seen.insert(n))),
    })
}

fn signature(word: &str) -> Vec<u8> {
    let mut letters = word.as_bytes().to_vec();
    letters.sort_unstable();
    letters
}

fn string_pair(
    line: &str,
    other: Option<&str>,
    matches: fn(&str, &str) -> bool,
) -> Result<Case, &'static str> {
    let parse = |s| {
        serde_json::from_str::<String>(s)
            .ok()
            .filter(|w| w.len() <= 10_000 && w.bytes().all(|c| c.is_ascii_lowercase()))
            .ok_or("Enter two quoted lowercase ASCII strings per case, at most 10000 letters each")
    };
    let left = parse(line)?;
    let right = parse(other.ok_or("Put the second quoted string on the next line")?)?;
    Ok(Case {
        input: format!("{}\n{}", json!(left), json!(right)),
        expected: Answer::Boolean(matches(&left, &right)),
        args: vec![left, right],
    })
}

fn valid_parentheses(line: &str) -> Result<Case, &'static str> {
    let text = serde_json::from_str::<String>(line)
        .map_err(|_| "Enter a quoted string of brackets per case")?;
    if text.len() > 10_000 || !text.bytes().all(|c| b"()[]{}".contains(&c)) {
        return Err("Use at most 10000 characters from ()[]{}");
    }
    let mut stack = Vec::new();
    let valid = text.bytes().all(|c| {
        match c {
            b'(' => stack.push(b')'),
            b'[' => stack.push(b']'),
            b'{' => stack.push(b'}'),
            _ => return stack.pop() == Some(c),
        }
        true
    }) && stack.is_empty();
    Ok(Case {
        input: json!(text).to_string(),
        expected: Answer::Boolean(valid),
        args: vec![text],
    })
}

// Ignore order inside and between groups, preserving duplicate words and groups.
fn canonicalize(groups: &mut [Vec<String>]) {
    for group in groups.iter_mut() {
        group.sort_unstable();
    }
    groups.sort_unstable();
}

fn group_anagrams(line: &str) -> Result<Case, &'static str> {
    let words = serde_json::from_str::<Vec<String>>(line)
        .map_err(|_| "Enter a JSON array of lowercase ASCII strings")?;
    if !(1..=1000).contains(&words.len()) {
        return Err("Use 1 to 1000 words per case");
    }
    let mut map = HashMap::new();
    for word in &words {
        if word.len() > 100 || !word.bytes().all(|c| c.is_ascii_lowercase()) {
            return Err("Use up to 100 lowercase ASCII letters per word");
        }
        map.entry(signature(word))
            .or_insert_with(Vec::new)
            .push(word.clone());
    }
    let mut groups: Vec<_> = map.into_values().collect();
    canonicalize(&mut groups);
    Ok(Case {
        input: json!(words).to_string(),
        expected: Answer::Groups(groups),
        args: words,
    })
}

fn suite(problem: &Value) -> Result<Vec<&str>, &'static str> {
    problem["suite"]
        .as_array()
        .ok_or("missing suite")?
        .iter()
        .map(|value| value.as_str().ok_or("invalid test input"))
        .collect()
}

// Validate explicit input only. The catalog is still being initialized here.
pub(crate) fn validate_cases(slug: &str, problem: &Value) -> Result<(), &'static str> {
    let single = |input: &str| {
        let mut cases = parse_input(slug, input)?;
        if cases.len() != 1 {
            return Err("each entry must describe exactly one case");
        }
        Ok(cases.remove(0))
    };
    let example = single(problem["testInput"].as_str().ok_or("missing example")?)?;
    let expected = problem["expectedOutput"]
        .as_str()
        .ok_or("missing example answer")?;
    if example.grade(expected.to_owned(), "")["passed"] != true {
        return Err("incorrect example answer");
    }
    let inputs = suite(problem)?;
    for input in &inputs {
        single(input)?;
    }
    // The whole suite must also fit the judge's cumulative limits.
    parse_input(slug, &inputs.join("\n"))?;
    Ok(())
}

pub(super) fn parse_cases(slug: &str, input: Option<&str>) -> Result<Vec<Case>, &'static str> {
    if let Some(source) = input {
        return parse_input(slug, source);
    }
    let problem = crate::fixture(slug).ok_or("Unsupported local problem")?;
    parse_input(slug, &suite(problem)?.join("\n"))
}

fn parse_input(slug: &str, source: &str) -> Result<Vec<Case>, &'static str> {
    let mut lines = source
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty());
    let mut cases = Vec::new();
    while let Some(line) = lines.next() {
        if cases.len() == 16 {
            return Err("Use at most 16 cases");
        }
        cases.push(match slug {
            "two-sum" => two_sum(line, lines.next())?,
            "contains-duplicate" => contains_duplicate(line)?,
            "valid-anagram" => {
                string_pair(line, lines.next(), |s, t| signature(s) == signature(t))?
            }
            "is-subsequence" => string_pair(line, lines.next(), |s, t| {
                let mut remaining = t.bytes();
                s.bytes().all(|wanted| remaining.any(|b| b == wanted))
            })?,
            "valid-parentheses" => valid_parentheses(line)?,
            "group-anagrams" => group_anagrams(line)?,
            _ => return Err("Unsupported local problem"),
        });
    }
    if cases.is_empty() {
        return Err("Enter at least one test case");
    }
    let min_output = cases.iter().try_fold(0u64, |total, case| {
        total.checked_add(case.min_output_bytes())
    });
    if min_output.is_none_or(|total| total > super::OUTPUT_LIMIT) {
        return Err("Expected answers across all cases exceed the 32 KiB local output limit");
    }
    Ok(cases)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_all_lines_before_execution() {
        for (slug, input) in [
            ("contains-duplicate", "[1,2]\n[]"),
            ("contains-duplicate", "[false,0]"),
            ("valid-anagram", "\"abc\"\n\"cab\"\n\"abc\""),
            ("valid-anagram", "\"Ü\"\n\"a\""),
            ("valid-parentheses", "()"),
            ("valid-parentheses", r#""(a)""#),
            ("group-anagrams", r#"["a",false]"#),
            ("group-anagrams", r#"["a","A"]"#),
            ("group-anagrams", "[]"),
            ("unrecognized", "[1,2]"),
        ] {
            assert!(parse_cases(slug, Some(input)).is_err(), "{slug}: {input}");
        }
        assert!(parse_cases("contains-duplicate", Some(&"[1]\n".repeat(17))).is_err());
    }

    #[test]
    fn group_multiplicity_matters_but_order_does_not() {
        let grade = |answer: &str| {
            group_anagrams(r#"["ba","ab","ab",""]"#)
                .expect("valid words")
                .grade(answer.into(), "")["passed"]
                == true
        };
        assert!(grade(r#"[["ba","ab","ab"],[""]]"#));
        assert!(!grade(r#"[["ba","ab"],[""]]"#));
        assert!(!grade(r#"[["ba"],["ab","ab"],[""]]"#));
        assert!(!grade(r#"[["ba","ab","ab"],[""],[]]"#));
    }

    #[test]
    fn subsequence_respects_order_multiplicity_and_empty_strings() {
        let input = "\"ace\"\n\"abcde\"\n\"ca\"\n\"abc\"\n\"aa\"\n\"ab\"\n\"\"\n\"\"\n\"a\"\n\"\"";
        let cases = parse_cases("is-subsequence", Some(input)).expect("string pairs");
        assert_eq!(cases.len(), 5);
        for (case, expected) in cases.into_iter().zip([true, false, false, true, false]) {
            assert_eq!(case.grade(expected.to_string(), "")["passed"], true);
        }
        assert!(parse_cases("is-subsequence", Some("\"a\"")).is_err());
        assert!(parse_cases("is-subsequence", Some("\"ab\"\n\"ABC\"")).is_err());
        assert!(parse_cases("is-subsequence", None).expect("suite").len() >= 6);
    }

    #[test]
    fn min_output_bytes_matches_compact_json_encoding() {
        for (slug, input) in [
            ("two-sum", Some("[2,7,11,15]\n9")),
            ("contains-duplicate", Some("[1,2,3,1]\n[1,2,3,4]")),
            ("valid-anagram", None),
            ("is-subsequence", None),
            ("valid-parentheses", None),
            ("group-anagrams", None),
        ] {
            for case in parse_cases(slug, input).expect("valid cases") {
                let min_bytes = case.min_output_bytes();
                let graded = case.grade(String::new(), "");
                let expected = graded["expected"].as_str().expect("expected json");
                assert_eq!(min_bytes, expected.len() as u64, "{slug}: {expected}");
            }
        }
    }
}
