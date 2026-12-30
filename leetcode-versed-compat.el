;;; leetcode-versed-compat.el --- Opt-in legacy command aliases for Versed -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Optional compatibility aliases for users migrating from `leetcode.el'.
;; Installing `leetcode-versed' never defines `leetcode' commands or provides
;; the `leetcode' feature, so it can coexist with an installed `leetcode'
;; package.  Call `leetcode-versed-enable-legacy-aliases' to opt in.

;;; Code:

(require 'leetcode-versed)

(defconst leetcode-versed-compat-aliases
  '((leetcode . leetcode-versed-problems)
    (leetcode-daily . leetcode-versed-daily)
    (leetcode-try . leetcode-versed-run)
    (leetcode-submit . leetcode-versed-submit)
    (leetcode-quit . leetcode-versed-quit)
    (leetcode-show-problem . leetcode-versed-open))
  "Alist mapping legacy `leetcode' command names to Versed commands.")

(defvar leetcode-versed-compat--saved nil
  "Original bindings of commands temporarily replaced by Versed.")

(defun leetcode-versed-compat--legacy-present-p ()
  "Return non-nil when another `leetcode' library or conflicting binding exists."
  (or (featurep 'leetcode)
      (locate-library "leetcode")
      (catch 'conflict
        (dolist (entry leetcode-versed-compat-aliases)
          (let ((legacy (car entry))
                (target (cdr entry)))
            (when (and (fboundp legacy)
                       (not (eq (symbol-function legacy) target)))
              (throw 'conflict legacy))))
        nil)))

;;;###autoload
(defun leetcode-versed-enable-legacy-aliases (&optional force)
  "Define legacy `leetcode' command aliases for LeetCode Versed.
When another `leetcode' package is installed or loaded, or any legacy
command is already bound elsewhere, refuse to overwrite it unless FORCE
(a prefix argument interactively) is non-nil."
  (interactive "P")
  (when (and (not force) (leetcode-versed-compat--legacy-present-p))
    (user-error
     "Refusing to override existing `leetcode' package or bindings; pass FORCE to override"))
  (dolist (entry leetcode-versed-compat-aliases)
    (let ((name (car entry)))
      (unless (eq (symbol-function name) (cdr entry))
        (setf (alist-get name leetcode-versed-compat--saved) (symbol-function name))
        (defalias name (cdr entry)))))
  (when (called-interactively-p 'any)
    (message "Enabled LeetCode Versed legacy command aliases")))

;;;###autoload
(defun leetcode-versed-disable-legacy-aliases ()
  "Remove legacy `leetcode' aliases that point to LeetCode Versed commands."
  (interactive)
  (dolist (entry leetcode-versed-compat--saved)
    (let ((name (car entry)))
      (when (eq (symbol-function name) (alist-get name leetcode-versed-compat-aliases))
        (if (cdr entry) (fset name (cdr entry)) (fmakunbound name)))))
  (setq leetcode-versed-compat--saved nil))

(provide 'leetcode-versed-compat)
;;; leetcode-versed-compat.el ends here
