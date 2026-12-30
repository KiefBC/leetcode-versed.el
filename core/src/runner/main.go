// The runner appends a typed versedSolve function for the selected problem.
package main

import (
	"encoding/json"
	"os"
	"strconv"
)

func versedInt(s string) int {
	n, err := strconv.Atoi(s)
	if err != nil {
		// All arguments were validated as 32-bit integers by the core.
		panic(err)
	}
	return n
}

func versedInts(args []string) []int {
	nums := make([]int, len(args))
	for i, s := range args {
		nums[i] = versedInt(s)
	}
	return nums
}

func main() {
	answer, err := json.Marshal(versedSolve(os.Args[2:]))
	if err != nil {
		panic(err)
	}
	if err := os.WriteFile(os.Args[1], answer, 0o600); err != nil {
		panic(err)
	}
}
