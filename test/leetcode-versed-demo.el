;;; leetcode-versed-demo.el --- Disposable practice session -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'leetcode-versed)
(setq leetcode-versed-solution-directory nil)

;; Keep the same database across core restarts, never use personal progress.
(let ((file (make-temp-file "versed-demo-" nil ".sqlite3")))
  (setq leetcode-versed-database-file file)
  (add-hook 'kill-emacs-hook
            (lambda ()
              (leetcode-versed-stop)
              (when (file-exists-p file) (delete-file file)))))

;;; leetcode-versed-demo.el ends here
