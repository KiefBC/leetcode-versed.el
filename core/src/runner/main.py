import json
import runpy
import sys
from typing import List

path, problem, *args = sys.argv[1:]
solution = runpy.run_path("solution.py", init_globals={"List": List})["Solution"]()

if problem == "two-sum":
    result = solution.twoSum(list(map(int, args[1:])), int(args[0]))
    valid = type(result) is list and all(type(i) is int for i in result)
    expected = "a list of integers"
elif problem == "group-anagrams":
    result = solution.groupAnagrams(args)
    valid = type(result) is list and all(
        type(group) is list and all(type(word) is str for word in group)
        for group in result
    )
    expected = "a list of lists of strings"
else:
    if problem == "contains-duplicate":
        result = solution.containsDuplicate(list(map(int, args)))
    elif problem == "valid-anagram":
        result = solution.isAnagram(*args)
    elif problem == "is-subsequence":
        result = solution.isSubsequence(*args)
    elif problem == "valid-parentheses":
        result = solution.isValid(*args)
    else:
        raise ValueError("Unknown problem")
    valid = type(result) is bool
    expected = "a boolean"

with open(path, "w", encoding="utf-8") as answer:
    # Check types before JSON encoding, which otherwise converts tuples to lists.
    if valid:
        json.dump(result, answer, separators=(",", ":"))
    else:
        answer.write(f"Expected {expected}, got {result!r}")
