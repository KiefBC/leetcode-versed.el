;;; versed-package.el --- Check a freshly installed preview -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'package)
(require 'ert)
(declare-function leetcode-versed "leetcode-versed" (&optional language slug))
(declare-function leetcode-versed-stop "leetcode-versed-rpc")
(declare-function leetcode-versed-browse-refresh "leetcode-versed-dashboard")
(declare-function leetcode-versed-enable-legacy-aliases "leetcode-versed-compat" (&optional force))
(declare-function leetcode-versed-disable-legacy-aliases "leetcode-versed-compat" ())
(declare-function leetcode "ext:leetcode" ())
(declare-function leetcode-daily "ext:leetcode" ())
(declare-function leetcode--legacy-stub-marker "ext:leetcode" ())
(defvar leetcode-versed-executable)
(defvar leetcode-versed-rpc--process)
(defvar leetcode-versed-browse--error)
(defvar leetcode-versed-version)

(defconst versed-test--commands
  '(leetcode-versed leetcode-versed-problems leetcode-versed-daily
    leetcode-versed-quests leetcode-versed-collections leetcode-versed-review
    leetcode-versed-sessions leetcode-versed-learning leetcode-versed-track-problem
    leetcode-versed-reminder-mode leetcode-versed-note
    leetcode-versed-org-links-mode leetcode-versed-switch-profile
    leetcode-versed-backup leetcode-versed-restore
    leetcode-versed-copy-solution leetcode-versed-build-sandbox leetcode-versed-check-suite
    leetcode-versed-edit-linked-draft
    leetcode-versed-enable-legacy-aliases
    leetcode-versed-disable-legacy-aliases)
  "Commands expected to be autoloaded by the `leetcode-versed' package.")

(defconst versed-test--legacy-aliases
  '((leetcode . leetcode-versed-problems)
    (leetcode-daily . leetcode-versed-daily)
    (leetcode-try . leetcode-versed-run)
    (leetcode-submit . leetcode-versed-submit)
    (leetcode-quit . leetcode-versed-quit)
    (leetcode-show-problem . leetcode-versed-open))
  "Opt-in legacy aliases exposed only via `leetcode-versed-compat'.")

(defconst versed-test--legacy-version "20260101.1200"
  "Date-based version mimicking a MELPA-installed legacy `leetcode' package.")

(defun versed-test--dashboard-error ()
  "Return the dashboard error, or nil if the request succeeded."
  (let ((deadline (+ (float-time) 5)))
    (while (and (frame-parameter nil 'leetcode-versed-request)
                (< (float-time) deadline))
      (accept-process-output nil 0.02)))
  (should-not (frame-parameter nil 'leetcode-versed-request))
  (with-current-buffer (window-buffer)
    (should (derived-mode-p 'leetcode-versed-dashboard-mode))
    leetcode-versed-browse--error))

(defun versed-test--retry ()
  "Verify the installed UI rejects a real incompatible process before retry."
  (let ((exec-path nil)
        (bad-core (make-temp-file "old-versed-")))
    (unwind-protect
        (progn
          (leetcode-versed)
          (should (string-search "bin/leetcode-versed-core" (versed-test--dashboard-error)))
          (should-not leetcode-versed-rpc--process)
          (setq exec-path (list (getenv "VERSED_BIN")))
          ;; This is the first request with an actual process, so initialize has ID 1.
          (with-temp-file bad-core
            (insert "#!/bin/sh\nread -r request\n"
                    "echo '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"version\":\"0.0.1\"}}'\n"
                    "read -r unexpected\n"))
          (set-file-modes bad-core #o700)
          (let ((leetcode-versed-executable bad-core))
            (with-current-buffer (window-buffer) (leetcode-versed-browse-refresh))
            (let ((error-text (versed-test--dashboard-error)))
              (should (string-search "0.0.1" error-text))
              (should (string-search leetcode-versed-version error-text))
              (should (string-search "press g" error-text)))
            (should-not leetcode-versed-rpc--process))
          (with-current-buffer (window-buffer)
            (call-interactively (key-binding (kbd "g"))))
          (should-not (versed-test--dashboard-error))
          (should (process-live-p leetcode-versed-rpc--process)))
      (leetcode-versed-stop)
      (when (file-exists-p bad-core) (delete-file bad-core)))))

(defun versed-test--make-legacy-package (dir)
  "Create an inert date-versioned legacy `leetcode' package archive in DIR."
  (let* ((pkg-name (concat "leetcode-" versed-test--legacy-version))
         (pkg-dir (expand-file-name pkg-name dir))
         (archive (expand-file-name (concat pkg-name ".tar") dir)))
    (make-directory pkg-dir t)
    (with-temp-file (expand-file-name "leetcode-pkg.el" pkg-dir)
      (insert ";;; -*- lexical-binding: t; no-byte-compile: t; -*-\n"
              (format "(define-package \"leetcode\" %S \"Inert legacy leetcode stub\" '((emacs \"28.1\")))\n"
                      versed-test--legacy-version)))
    (with-temp-file (expand-file-name "leetcode.el" pkg-dir)
      (insert ";;; leetcode.el --- Inert legacy stub -*- lexical-binding: t; -*-\n"
              ";;;###autoload\n"
              "(defun leetcode ()\n"
              "  \"Inert legacy command.\"\n"
              "  (interactive)\n"
              "  'inert-legacy-leetcode)\n"
              ";;;###autoload\n"
              "(defun leetcode-daily ()\n"
              "  \"Inert legacy daily command.\"\n"
              "  (interactive)\n"
              "  'inert-legacy-daily)\n"
              "(defun leetcode--legacy-stub-marker ()\n"
              "  'inert-legacy-marker)\n"
              "(provide 'leetcode)\n"
              ";;; leetcode.el ends here\n"))
    (let ((default-directory dir)
          (process-environment (cons "COPYFILE_DISABLE=1" process-environment)))
      (should (zerop (call-process "tar" nil nil nil "-cf" archive pkg-name))))
    archive))

(defun versed-test--assert-versed-installed ()
  "Assert `leetcode-versed' is installed with its expected files and autoloads."
  (should (package-installed-p 'leetcode-versed))
  (let ((versed-dir (package-desc-dir (cadr (assq 'leetcode-versed package-alist)))))
    (should versed-dir)
    (should (file-in-directory-p (locate-library "leetcode-versed") versed-dir))
    (should (file-in-directory-p (locate-library "leetcode-versed-compat") versed-dir))
    (should-not (file-exists-p (expand-file-name "leetcode.el" versed-dir))))
  (dolist (command versed-test--commands)
    (should (commandp command))))

(defun versed-test-cask (cask-file)
  "Verify CASK-FILE declares `leetcode-versed' without packaging `leetcode.el'."
  (let (forms)
    (with-temp-buffer
      (insert-file-contents cask-file)
      (goto-char (point-min))
      (condition-case nil
          (while t
            (push (read (current-buffer)) forms))
        (end-of-file nil)))
    (let ((package-file (cdr (assq 'package-file forms)))
          (files (cdr (assq 'files forms))))
      (should (equal package-file '("leetcode-versed.el")))
      (should (member "leetcode-versed*.el" files))
      ;; A local Doom recipe should see only the standalone package at the root.
      (let ((load-path (list (file-name-directory cask-file))))
        (should (locate-library "leetcode-versed"))
        (should (locate-library "leetcode-versed-compat"))
        (should-not (locate-library "leetcode")))
      (should-not (member "leetcode.el" files)))))

(defun versed-test-package (archive)
  "Install ARCHIVE cleanly without contacting a package registry."
  (let ((package-archives nil)
        (package-check-signature nil)
        (package-quickstart nil))
    (package-initialize)
    (should-not (locate-library "leetcode-versed"))
    (should-not (locate-library "leetcode"))
    (package-install-file archive)
    (versed-test--assert-versed-installed)
    (should-not (package-installed-p 'leetcode))
    (should-not (locate-library "leetcode"))
    (should-not (featurep 'leetcode))
    (dolist (entry versed-test--legacy-aliases)
      (should-not (fboundp (car entry))))
    ;; Requiring the compat library must not silently bind legacy commands.
    (require 'leetcode-versed-compat)
    (should-not (featurep 'leetcode))
    (dolist (entry versed-test--legacy-aliases)
      (should-not (fboundp (car entry))))
    ;; Opt-in enables legacy aliases when no real `leetcode' package exists.
    (leetcode-versed-enable-legacy-aliases)
    (should-not (featurep 'leetcode))
    (dolist (entry versed-test--legacy-aliases)
      (should (commandp (car entry)))
      (should (eq (symbol-function (car entry)) (cdr entry))))
    (leetcode-versed-disable-legacy-aliases)
    (dolist (entry versed-test--legacy-aliases)
      (should-not (fboundp (car entry))))
    (should-not (fboundp 'leetcode--install-my-cookie))
    (should-not (fboundp 'leetcode--login))
    (should-not (bound-and-true-p leetcode-versed-rpc--process))
    (versed-test--retry)
    (message "Verified offline installation and opt-in compat aliases from %s" archive)))

(defun versed-test-coexistence-install (archive)
  "Process 1: install an inert date-versioned `leetcode' alongside ARCHIVE."
  (let ((package-archives nil)
        (package-check-signature nil)
        (package-quickstart nil)
        (scratch (make-temp-file "versed-legacy-pkg-" t)))
    (unwind-protect
        (let ((legacy-archive (versed-test--make-legacy-package scratch)))
          (package-initialize)
          (package-install-file legacy-archive)
          (package-install-file archive)
          (should (package-installed-p 'leetcode (version-to-list versed-test--legacy-version)))
          (versed-test--assert-versed-installed)
          (let ((legacy-dir (package-desc-dir (cadr (assq 'leetcode package-alist))))
                (versed-dir (package-desc-dir (cadr (assq 'leetcode-versed package-alist)))))
            (should legacy-dir)
            (should-not (equal (file-truename legacy-dir) (file-truename versed-dir)))
            (should (file-in-directory-p (locate-library "leetcode") legacy-dir)))
          ;; Compat must refuse to hijack an installed `leetcode' package.
          (require 'leetcode-versed-compat)
          (should-error (leetcode-versed-enable-legacy-aliases) :type 'user-error)
          (should (eq (funcall 'leetcode) 'inert-legacy-leetcode))
          (should (eq (funcall 'leetcode-daily) 'inert-legacy-daily))
          (should (featurep 'leetcode))
          (should (eq (funcall 'leetcode--legacy-stub-marker) 'inert-legacy-marker))
          (versed-test--retry)
          (message "Verified process 1 coinstallation with legacy leetcode %s"
                   versed-test--legacy-version))
      (when (file-directory-p scratch)
        (delete-directory scratch t)))))

(defun versed-test-coexistence-reload ()
  "Process 2: cold-start with coinstalled legacy `leetcode' and `leetcode-versed'."
  (let ((package-archives nil)
        (package-check-signature nil)
        (package-quickstart nil))
    (package-initialize)
    (should (package-installed-p 'leetcode (version-to-list versed-test--legacy-version)))
    (versed-test--assert-versed-installed)
    (let ((legacy-dir (package-desc-dir (cadr (assq 'leetcode package-alist))))
          (versed-dir (package-desc-dir (cadr (assq 'leetcode-versed package-alist)))))
      (should legacy-dir)
      (should-not (equal (file-truename legacy-dir) (file-truename versed-dir)))
      (should (file-in-directory-p (locate-library "leetcode") legacy-dir)))
    (should-not (featurep 'leetcode))
    ;; Compat must refuse even before `leetcode' has been required.
    (require 'leetcode-versed-compat)
    (should-not (featurep 'leetcode))
    (should-error (leetcode-versed-enable-legacy-aliases) :type 'user-error)
    ;; Autoloading `leetcode' must still invoke the legacy package.
    (should (eq (funcall 'leetcode) 'inert-legacy-leetcode))
    (should (eq (funcall 'leetcode-daily) 'inert-legacy-daily))
    (should (featurep 'leetcode))
    (should (eq (funcall 'leetcode--legacy-stub-marker) 'inert-legacy-marker))
    (should-error (leetcode-versed-enable-legacy-aliases) :type 'user-error)
    ;; Temporarily forcing aliases must preserve the original functions.
    (leetcode-versed-enable-legacy-aliases t)
    (leetcode-versed-enable-legacy-aliases t)
    (should (eq (symbol-function 'leetcode) 'leetcode-versed-problems))
    (leetcode-versed-disable-legacy-aliases)
    (should (eq (funcall 'leetcode) 'inert-legacy-leetcode))
    (should (eq (funcall 'leetcode-daily) 'inert-legacy-daily))
    (should-not (fboundp 'leetcode-try))
    (versed-test--retry)
    (message "Verified process 2 cold-start coexistence with legacy leetcode %s"
             versed-test--legacy-version)))

(provide 'versed-package)
;;; versed-package.el ends here
