;;; versed-sandbox.el --- Exercise the installed editor and real worker -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'versed-release-smoke)
(require 'leetcode-versed-practice)

(defun versed-sandbox--exercise (language extension marker code)
  "Open LANGUAGE draft with EXTENSION, verify MARKER and exercise CODE."
  (versed-release-smoke--with-session
    (should (eq leetcode-versed-execution-mode 'sandbox))
    (should (executable-find "docker"))
    (dolist (program '("rustc" "go" "python3"))
      (should-not (executable-find program)))
    (let* ((file (expand-file-name (concat "solutions/profile-local/two-sum." extension)
                                    temp-root))
           (kill-ring nil)
           (kill-ring-yank-pointer nil)
           copied prompts events opened
           (interprogram-cut-function (lambda (text) (push text copied)))
           (leetcode-versed-submission-result-hook
            (list (lambda (reply) (push reply events)))))
      (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (push url opened)))
                ((symbol-function 'y-or-n-p)
                 (lambda (prompt)
                   (should (string-search "Docker sandbox" prompt))
                   (push prompt prompts)
                   t)))
        (leetcode-versed language "two-sum")
        (with-current-buffer (versed-release-smoke--wait-file file)
          (should (string-search marker (buffer-string)))
          (erase-buffer)
          (insert code)
          (dolist (binding '("C-c C-t" "C-c C-s"))
            (let ((previous (frame-parameter nil 'leetcode-versed-attempt)))
              (call-interactively (key-binding (kbd binding)))
              (let ((attempt (frame-parameter nil 'leetcode-versed-attempt)))
                (should (and attempt (not (eq previous attempt))))
                (versed-release-smoke--wait
                 (lambda () (not (leetcode-versed--attempt-deadline attempt))) 55)))
            (let ((progress (versed-release-smoke--rpc "progress.get" '(:slug "two-sum"))))
              (should (= 1 (plist-get progress :runs)))
              (if (equal binding "C-c C-t")
                  (progn
                    (should (eq :false (plist-get progress :solved)))
                    (should-not events))
                (should (eq t (plist-get progress :solved)))
                (should (= 1 (plist-get progress :submissions)))))))
        (should (= 2 (length prompts)))
        (should (= 1 (length events)))
        (should (equal (plist-get (car events) :verdict) "accepted"))
        (should (= 6 (length (plist-get (car events) :cases))))
        (should-not (or copied opened))
        (with-current-buffer (frame-parameter nil 'leetcode-versed-results)
          (should (string-search "Accepted" (buffer-string)))
          (call-interactively (key-binding (kbd "C-c C-y")))
          (should (equal copied (list code)))
          (should-not opened)
          (call-interactively (key-binding (kbd "C-c C-w")))
          (should (equal opened '("https://leetcode.com/problems/two-sum/"))))
        (with-current-buffer (find-buffer-visiting file)
          (set-buffer-modified-p nil))))))

(ert-deftest versed-sandbox-installed-workflow-rust ()
  (versed-sandbox--exercise
   "rust" "rs" "fn two_sum"
   (concat "impl Solution {\n"
           "    pub fn two_sum(a: Vec<i32>, target: i32) -> Vec<i32> {\n"
           "        for i in 0..a.len() { for j in i+1..a.len() {\n"
           "            if a[i]+a[j] == target { return vec![i as i32, j as i32]; }\n"
           "        }}\n"
           "        vec![]\n"
           "    }\n}\n")))

(ert-deftest versed-sandbox-installed-workflow-python ()
  (versed-sandbox--exercise
   "python3" "py" "def twoSum"
   (concat "class Solution:\n"
           "    def twoSum(self, nums: List[int], target: int) -> List[int]:\n"
           "        seen = {}\n"
           "        for i, n in enumerate(nums):\n"
           "            if target - n in seen:\n"
           "                return [seen[target - n], i]\n"
           "            seen[n] = i\n")))

(ert-deftest versed-sandbox-installed-workflow-go ()
  (versed-sandbox--exercise
   "golang" "go" "func twoSum"
   (concat "func twoSum(nums []int, target int) []int {\n"
           "    seen := make(map[int]int)\n"
           "    for i, n := range nums {\n"
           "        if j, ok := seen[target-n]; ok { return []int{j,i} }\n"
           "        seen[n] = i\n"
           "    }\n"
           "    return nil\n}\n")))

(provide 'versed-sandbox)
;;; versed-sandbox.el ends here
