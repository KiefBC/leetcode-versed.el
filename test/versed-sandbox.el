;;; versed-sandbox.el --- Exercise the installed editor and real worker -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'versed-release-smoke)
(require 'leetcode-versed-practice)

(ert-deftest versed-sandbox-installed-workflow ()
  "Compile a real draft through the installed UI with no host toolchain."
  (versed-release-smoke--with-session
    (should (eq leetcode-versed-execution-mode 'sandbox))
    (should (executable-find "docker"))
    (should-not (executable-find "rustc"))
    (let* ((file (expand-file-name "solutions/profile-local/two-sum.rs" temp-root))
           (code (concat "impl Solution {\n"
                         "    pub fn two_sum(a: Vec<i32>, target: i32) -> Vec<i32> {\n"
                         "        for i in 0..a.len() { for j in i+1..a.len() {\n"
                         "            if a[i]+a[j] == target { return vec![i as i32, j as i32]; }\n"
                         "        }}\n"
                         "        vec![]\n"
                         "    }\n}\n"))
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
        (leetcode-versed "rust" "two-sum")
        (with-current-buffer (versed-release-smoke--wait-file file)
          (should (string-search "fn two_sum" (buffer-string)))
          (erase-buffer)
          (insert code)
          (dolist (binding '("C-c C-t" "C-c C-s"))
            (let ((previous (frame-parameter nil 'leetcode-versed-attempt)))
              (call-interactively (key-binding (kbd binding)))
              (let ((attempt (frame-parameter nil 'leetcode-versed-attempt)))
                (should (and attempt (not (eq previous attempt))))
                (versed-release-smoke--wait
                 (lambda () (not (leetcode-versed--attempt-deadline attempt))) 50)))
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

(provide 'versed-sandbox)
;;; versed-sandbox.el ends here
