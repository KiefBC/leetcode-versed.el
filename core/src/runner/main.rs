// The editable snippet stays in its own file for accurate compiler diagnostics.
struct Solution;
include!("solution.rs");

fn main() {
    trait Encode {
        fn encode(&self, out: &mut String);
    }

    impl Encode for bool {
        fn encode(&self, out: &mut String) {
            out.push_str(if *self { "true" } else { "false" });
        }
    }

    impl Encode for i32 {
        fn encode(&self, out: &mut String) {
            use std::fmt::Write;
            let _ = write!(out, "{self}");
        }
    }

    impl Encode for String {
        fn encode(&self, out: &mut String) {
            use std::fmt::Write;
            out.push('"');
            for ch in self.chars() {
                match ch {
                    '"' => out.push_str("\\\""),
                    '\\' => out.push_str("\\\\"),
                    '\x08' => out.push_str("\\b"),
                    '\x0c' => out.push_str("\\f"),
                    '\n' => out.push_str("\\n"),
                    '\r' => out.push_str("\\r"),
                    '\t' => out.push_str("\\t"),
                    c if (c as u32) < 0x20 => {
                        let _ = write!(out, "\\u{:04x}", c as u32);
                    }
                    c => out.push(c),
                }
            }
            out.push('"');
        }
    }

    impl<T: Encode> Encode for Vec<T> {
        fn encode(&self, out: &mut String) {
            out.push('[');
            for (i, item) in self.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                Encode::encode(item, out);
            }
            out.push(']');
        }
    }

    let mut args = std::env::args().skip(1);
    let path = args.next().unwrap();

    #[cfg(problem = "two-sum")]
    let result: Vec<i32> = {
        let target = args.next().unwrap().parse().unwrap();
        let nums = args.map(|s| s.parse().unwrap()).collect();
        Solution::two_sum(nums, target)
    };
    #[cfg(problem = "contains-duplicate")]
    let result: bool = Solution::contains_duplicate(args.map(|s| s.parse().unwrap()).collect());
    #[cfg(problem = "valid-anagram")]
    let result: bool = Solution::is_anagram(args.next().unwrap(), args.next().unwrap());
    #[cfg(problem = "is-subsequence")]
    let result: bool = Solution::is_subsequence(args.next().unwrap(), args.next().unwrap());
    #[cfg(problem = "valid-parentheses")]
    let result: bool = Solution::is_valid(args.next().unwrap());
    #[cfg(problem = "group-anagrams")]
    let result: Vec<Vec<String>> = Solution::group_anagrams(args.collect());

    // Emit compact JSON matching Python and Go so formatting whitespace never eats the budget.
    let mut encoded = String::new();
    Encode::encode(&result, &mut encoded);
    std::fs::write(path, encoded).unwrap();
}
