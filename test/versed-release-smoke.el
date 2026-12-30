;;; versed-release-smoke.el --- Release end-to-end smoke tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; End-to-end release smoke tests against the installed site-lisp tree and the
;; prebuilt `leetcode-versed-core' binary resolved from PATH, with no debug
;; overrides, no external language toolchains and no Emacs SQLite usage.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'subr-x)
(require 'leetcode-versed)
(require 'leetcode-versed-dashboard)
(require 'leetcode-versed-learning)
(require 'leetcode-versed-quest)
(declare-function leetcode-versed-enable-legacy-aliases "leetcode-versed-compat" (&optional force))
(declare-function leetcode-versed-disable-legacy-aliases "leetcode-versed-compat" ())

(defconst versed-release-smoke--frame-keys
  '(leetcode-versed-attempt leetcode-versed-progress leetcode-versed-results
    leetcode-versed-home leetcode-versed-browser leetcode-versed-recent
    leetcode-versed-board leetcode-versed-statement leetcode-versed-layout
    leetcode-versed-language leetcode-versed-slug leetcode-versed-profile
    leetcode-versed-request leetcode-versed-panes leetcode-versed-collections
    leetcode-versed-review leetcode-versed-sessions leetcode-versed-learning))

(defun versed-release-smoke--wait (predicate &optional timeout)
  "Process events until PREDICATE returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 15))))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(defun versed-release-smoke--wait-idle ()
  "Wait until no frame navigation request is in flight."
  (versed-release-smoke--wait
   (lambda () (not (frame-parameter nil 'leetcode-versed-request)))))

(defun versed-release-smoke--wait-mode (mode)
  "Wait until the selected window shows MODE with no pending request."
  (versed-release-smoke--wait
   (lambda ()
     (and (not (frame-parameter nil 'leetcode-versed-request))
          (eq (buffer-local-value 'major-mode (window-buffer)) mode))))
  (window-buffer))

(defun versed-release-smoke--wait-file (file)
  "Wait until the selected window visits FILE with no pending request."
  ;; Doom can canonicalize /var to /private/var before the first save.
  (let ((target (file-truename file)))
    (versed-release-smoke--wait
     (lambda ()
       (when-let* ((visited (buffer-file-name (window-buffer))))
         (and (not (frame-parameter nil 'leetcode-versed-request))
              (equal (file-truename visited) target))))))
  (window-buffer))

(defun versed-release-smoke--rpc (method &optional params)
  "Call METHOD with PARAMS on the real core and return its decoded result."
  (let (reply failure done)
    (leetcode-versed-rpc-request
     method params
     (lambda (result) (setq reply result done t))
     (lambda (reason) (setq failure reason done t)))
    (versed-release-smoke--wait (lambda () done))
    (should-not failure)
    reply))

(defun versed-release-smoke--open-board ()
  "Open or refresh the real quest board and return its rendered text."
  (leetcode-versed-quests)
  (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-quest-mode)
    (buffer-string)))

(defun versed-release-smoke--toggle-manual (slug)
  "Toggle manual completion on SLUG at point and return the updated board."
  (should (equal slug (plist-get (leetcode-versed-quest--problem) :slug)))
  (leetcode-versed-quest-toggle-manual)
  (versed-release-smoke--wait-idle)
  (buffer-string))

(defmacro versed-release-smoke--with-session (&rest body)
  "Run BODY in a clean temporary Versed session against the core on PATH."
  (declare (indent 0))
  `(save-window-excursion
     (leetcode-versed-stop)
     (let* ((temp-root (make-temp-file "versed-release-smoke-" t))
            (leetcode-versed-database-file
             (expand-file-name "practice.sqlite3" temp-root))
            (leetcode-versed-solution-directory 'auto)
            (leetcode-versed-profile "local")
            (leetcode-versed-language "rust")
            (before-buffers (buffer-list))
            (prior-params (mapcar (lambda (key) (cons key (frame-parameter nil key)))
                                  versed-release-smoke--frame-keys)))
       (should-not (featurep 'leetcode))
       (should-not (featurep 'sqlite))
       (should-not leetcode-versed-executable)
       (should (executable-find "leetcode-versed-core"))
       (dolist (key versed-release-smoke--frame-keys)
         (set-frame-parameter nil key nil))
       (unwind-protect
           (progn ,@body)
         (leetcode-versed-quit)
         (leetcode-versed-stop)
         (dolist (entry prior-params)
           (set-frame-parameter nil (car entry) (cdr entry)))
         (dolist (buffer (buffer-list))
           (when (and (buffer-live-p buffer)
                      (not (memq buffer before-buffers))
                      (or (string-prefix-p "*Versed " (buffer-name buffer))
                          (and (buffer-file-name buffer)
                               (file-in-directory-p (buffer-file-name buffer) temp-root))))
             (with-current-buffer buffer
               (set-buffer-modified-p nil))
             (kill-buffer buffer)))
         (when (file-directory-p temp-root)
           (delete-directory temp-root t))))))

(ert-deftest versed-release-smoke-clean-dashboard ()
  "Open a clean offline dashboard via PATH core and verify navigation and layout."
  (versed-release-smoke--with-session
    (delete-other-windows)
    (split-window-right)
    (let ((before-windows (mapcar #'window-buffer (window-list)))
          (before-widths (mapcar #'window-width (window-list)))
          (expected-core (executable-find "leetcode-versed-core")))
      (leetcode-versed)
      (let ((dashboard (versed-release-smoke--wait-mode 'leetcode-versed-dashboard-mode)))
        (should (process-live-p leetcode-versed-rpc--process))
        (should (equal (file-truename (car (process-command leetcode-versed-rpc--process)))
                       (file-truename expected-core)))
        (should (file-exists-p leetcode-versed-database-file))
        (with-current-buffer dashboard
          (should buffer-read-only)
          (should-not leetcode-versed-browse--error)
          (let* ((text (buffer-string))
                 (available (substring text
                                       (string-search "Available now" text)
                                       (string-search "h  Recent attempts" text))))
            (dolist (fragment '("LeetCode Versed" "Offline practice" "local" "0 XP"
                                "r  Resume" "Choose your first problem"
                                "d  Daily" "Check local suite"
                                "P  Problems" "0/6 complete"
                                "Q  Quests" "Versed Foundations  ·  0/4 levels"
                                "No attempts yet."))
              (should (string-search fragment text)))
            (should-not (string-search "Completed" text))
            ;; Check Available now separately because Daily rotates across all fixtures.
            (should (string-search "Contains Duplicate" available))
            (should (string-search "Two Sum" available))
            (dolist (locked '("Valid Anagram" "Valid Parentheses" "Group Anagrams"))
              (should-not (string-search locked available))))
          (leetcode-versed-browse-open))
        (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-problems-mode)
          (let ((text (buffer-string)))
            (should (string-search "6/6  ·  All  ·  All levels" text))
            (dolist (title '("Two Sum" "Contains Duplicate" "Valid Anagram"
                             "Valid Parentheses" "Group Anagrams" "Is Subsequence"))
              (should (string-search title text)))
            (should-not (string-search "[x]" text))
            (should-not (string-search "[m]" text))))
        (let ((snap (versed-release-smoke--rpc "dashboard.get")))
          (should (equal (plist-get snap :profile) "local"))
          (should (equal (plist-get snap :provider) "fixture"))
          (should (= 0 (plist-get snap :xp)))
          (should (eq :null (plist-get snap :resume)))
          (should (= 0 (length (plist-get snap :recent))))
          (should (= 6 (length (plist-get snap :problems)))))
        (leetcode-versed-quit)
        (should (equal before-windows (mapcar #'window-buffer (window-list))))
        (should (equal before-widths (mapcar #'window-width (window-list))))
        (should-not (featurep 'leetcode))
        (should-not (featurep 'sqlite))))))

(ert-deftest versed-release-smoke-practice-and-library ()
  "Open every practice section and resume offline after restarting the core."
  (versed-release-smoke--with-session
    (let ((leetcode-versed-submission-result-hook nil))
      (cl-letf (((symbol-function 'browse-url)
                 (lambda (&rest _) (ert-fail "Unexpected browser request"))))
        (versed-release-smoke--rpc
         "learning.update" '(:action "add" :kind "explore" :title "Reading goal"
                             :url "https://leetcode.com/explore/" :resume t))
        (versed-release-smoke--rpc
         "collections.update" '(:action "set_favorite" :slug "two-sum" :favorite t))
        (let* ((start (versed-release-smoke--rpc
                       "sessions.start"
                       '(:kind "interview" :durationSeconds 1800 :problems ["two-sum"])))
               (id (plist-get (plist-get start :active) :id)))
          (leetcode-versed-restart)
          (dolist (spec '(("L" leetcode-versed-collections-mode "Two Sum")
                          ("R" leetcode-versed-review-mode "Review")
                          ("T" leetcode-versed-sessions-mode "Two Sum")
                          ("B" leetcode-versed-learning-mode "Reading goal")))
            (leetcode-versed)
            (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-dashboard-mode)
              (call-interactively (key-binding (kbd (car spec)))))
            (with-current-buffer (versed-release-smoke--wait-mode (cadr spec))
              (should buffer-read-only)
              (should (string-search (nth 2 spec) (buffer-string)))))
          (should (equal "Reading goal"
                         (plist-get (plist-get (versed-release-smoke--rpc "learning.get") :resume)
                                    :title)))
          (let ((done (versed-release-smoke--rpc "sessions.finish" (list :sessionId id))))
            (should (eq :null (plist-get done :active)))
            (should (eq :false (plist-get done :officialRatingAffected)))
            (should (= 1 (length (plist-get done :history)))))
          (leetcode-versed-switch-profile "new")
          (versed-release-smoke--wait-mode 'leetcode-versed-dashboard-mode)
          (should (eq :null (plist-get (versed-release-smoke--rpc "learning.get") :resume)))
          (should (seq-empty-p (plist-get (versed-release-smoke--rpc "sessions.get") :history)))
          (should (seq-empty-p (plist-get (versed-release-smoke--rpc "dashboard.get") :recent))))))))

(ert-deftest versed-release-smoke-track-link-without-judge ()
  "Save a problem, restart, open deliberately and undo without earning XP."
  (versed-release-smoke--with-session
    (let ((link "https://leetcode.com/problems/binary-search/?envId=arrays")
          (leetcode-versed-tracking-only t)
          opened)
      (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (push url opened))))
        (leetcode-versed-problems)
        (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-problems-mode)
          (should (eq (key-binding (kbd "+")) #'leetcode-versed-track-problem))
          (leetcode-versed-track-problem link))
        (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-learning-mode)
          (should (string-search "Binary Search" (buffer-string)))
          (should (string-search "Manual only" (buffer-string)))
          (leetcode-versed-learning-toggle-complete))
        (versed-release-smoke--wait-idle)
        (leetcode-versed-restart)
        (leetcode-versed-track-problem "binary-search")
        (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-learning-mode)
          (let ((item (leetcode-versed-learning--item)))
            (should (eq t (plist-get item :completed)))
            (should (equal (plist-get item :url) link)))
          (should-not opened)
          (leetcode-versed-learning-open-url)
          (should (equal opened (list link)))
          (leetcode-versed-learning-toggle-complete))
        (versed-release-smoke--wait-idle)
        (let ((items (plist-get (versed-release-smoke--rpc "learning.get") :items))
              (home (versed-release-smoke--rpc "dashboard.get")))
          (should (= 1 (length items)))
          (should (eq :false (plist-get (aref items 0) :completed)))
          (should (= 0 (plist-get home :xp)))
          (should (seq-empty-p (plist-get home :recent)))
          (should (= 0 (plist-get (plist-get home :quest) :completedProblems))))))))

(ert-deftest versed-release-smoke-manual-quest-progression ()
  "Progress through the entire fixture campaign using manual marks only."
  (versed-release-smoke--with-session
    (let ((initial (versed-release-smoke--open-board)))
      (with-current-buffer (window-buffer)
        (should buffer-read-only))
      (dolist (fragment '("Versed Foundations"
                          "0/4 levels   ·   0/5 problems   ·   0 XP"
                          "Arrays   0/2   Available now"
                          "Hash maps   0/1   Locked · Needs Arrays"
                          "Stacks   0/1   Locked · Needs Arrays"
                          "Checkpoint   0/1   Locked · Needs Hash maps, Stacks"))
        (should (string-search fragment initial))))
    (with-current-buffer (window-buffer)
      ;; Mark, undo, and re-mark the first problem to verify reversibility.
      (let ((marked (versed-release-smoke--toggle-manual "contains-duplicate")))
        (should (string-search "Arrays   1/2   In progress" marked))
        (should (string-search "[m]" marked))
        (should (string-search "0/4 levels   ·   1/5 problems   ·   0 XP" marked)))
      (should (string-search "Arrays   0/2   Available now"
                             (versed-release-smoke--toggle-manual "contains-duplicate")))
      (should (string-search "Arrays   1/2   In progress"
                             (versed-release-smoke--toggle-manual "contains-duplicate")))
      ;; Completing Arrays unlocks both Hash maps and Stacks.
      (leetcode-versed-quest-next)
      (let ((after-arrays (versed-release-smoke--toggle-manual "two-sum")))
        (should (string-search "1/4 levels   ·   2/5 problems   ·   0 XP" after-arrays))
        (should (string-search "Arrays   2/2   Completed" after-arrays))
        (should (string-search "Hash maps   0/1   Available now" after-arrays))
        (should (string-search "Stacks   0/1   Available now" after-arrays))
        (should (string-search "Checkpoint   0/1   Locked · Needs Hash maps, Stacks" after-arrays)))
      ;; Completing Hash maps leaves Checkpoint waiting only on Stacks.
      (leetcode-versed-quest-next)
      (let ((after-maps (versed-release-smoke--toggle-manual "valid-anagram")))
        (should (string-search "2/4 levels   ·   3/5 problems   ·   0 XP" after-maps))
        (should (string-search "Hash maps   1/1   Completed" after-maps))
        (should (string-search "Checkpoint   0/1   Locked · Needs Stacks" after-maps)))
      ;; Completing Stacks unlocks Checkpoint.
      (leetcode-versed-quest-next)
      (let ((after-stacks (versed-release-smoke--toggle-manual "valid-parentheses")))
        (should (string-search "3/4 levels   ·   4/5 problems   ·   0 XP" after-stacks))
        (should (string-search "Stacks   1/1   Completed" after-stacks))
        (should (string-search "Checkpoint   0/1   Available now" after-stacks)))
      ;; Completing Checkpoint finishes the campaign.
      (leetcode-versed-quest-next)
      (let ((complete (versed-release-smoke--toggle-manual "group-anagrams")))
        (should (string-search "4/4 levels   ·   5/5 problems   ·   0 XP" complete))
        (should (string-search "Checkpoint   1/1   Completed" complete))))
    (leetcode-versed-dashboard)
    (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-dashboard-mode)
      (let ((text (buffer-string)))
        (should (string-search "0 XP" text))
        (should (string-search "5/6 complete" text))
        (should (string-search "Versed Foundations  ·  4/4 levels" text))
        (should (string-search "Campaign complete." text))))
    (leetcode-versed-problems)
    (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-problems-mode)
      ;; The optional sixth exercise stays open after the five-step campaign.
      (should (= 1 (count-matches "\\[ \\]" (point-min) (point-max))))
      (should (= 5 (count-matches "\\[m\\]" (point-min) (point-max))))
      (should-not (string-search "[x]" (buffer-string)))
      (leetcode-versed-browse-cycle-status)
      (should (string-search "1/6  ·  Unsolved" (buffer-string)))
      (should (string-search "Is Subsequence" (buffer-string)))
      (leetcode-versed-browse-cycle-status)
      (should (string-search "0/6  ·  Solved" (buffer-string)))
      (leetcode-versed-browse-cycle-status)
      (should (string-search "5/6  ·  Manual" (buffer-string))))
    (let ((summary (versed-release-smoke--rpc "progress.get" '(:slug "group-anagrams"))))
      (should (eq t (plist-get summary :manual)))
      (should (eq :false (plist-get summary :solved))))
    (should-not (featurep 'sqlite))
    (should-not (featurep 'leetcode))))

(ert-deftest versed-release-smoke-persistent-progress-after-restart ()
  "Persist quest progress, resume target, saved draft and profile across restarts."
  (versed-release-smoke--with-session
    (let* ((draft-file (expand-file-name
                        "solutions/profile-local/valid-parentheses.rs"
                        (file-name-directory leetcode-versed-database-file)))
           board-before old-proc old-pid)
      (versed-release-smoke--open-board)
      (with-current-buffer (window-buffer)
        (versed-release-smoke--toggle-manual "contains-duplicate")
        (leetcode-versed-quest-next)
        (versed-release-smoke--toggle-manual "two-sum")
        (leetcode-versed-quest-next)
        (versed-release-smoke--toggle-manual "valid-anagram")
        (leetcode-versed-quest-next)
        (leetcode-versed-quest-open))
      (let ((draft (versed-release-smoke--wait-file draft-file)))
        (should-not (file-exists-p draft-file))
        (with-current-buffer draft
          (insert "// saved-across-core-restart\n        ")
          (save-buffer))
        (kill-buffer draft))
      (setq board-before (versed-release-smoke--open-board)
            old-proc leetcode-versed-rpc--process
            old-pid (process-id old-proc))
      (leetcode-versed-stop)
      (should-not (process-live-p old-proc))
      (leetcode-versed-restart)
      (versed-release-smoke--wait (lambda () leetcode-versed-rpc--ready))
      (should-not (eql old-pid (process-id leetcode-versed-rpc--process)))
      (should (equal board-before (versed-release-smoke--open-board)))
      (leetcode-versed-dashboard)
      (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-dashboard-mode)
        (let ((text (buffer-string)))
          (should (string-search "3/6 complete" text))
          (should (string-search "Valid Parentheses  ·  Rust" text))))
      (leetcode-versed-resume)
      (with-current-buffer (versed-release-smoke--wait-file draft-file)
        (should (string-search "// saved-across-core-restart" (buffer-string))))
      (let ((leetcode-versed-profile "second-player"))
        (leetcode-versed-restart)
        (should (string-search "0/5 problems" (versed-release-smoke--open-board))))
      (leetcode-versed-restart)
      (should (equal board-before (versed-release-smoke--open-board))))))

(ert-deftest versed-release-smoke-backup-restore ()
  "Exercise backup and restore from installed files without touching live data."
  (versed-release-smoke--with-session
    (let* ((backup (expand-file-name "copy" temp-root))
           (restored (expand-file-name "restored" temp-root))
           (draft (leetcode-versed--solution-file "local" "two-sum" "py")))
      (with-temp-file draft (insert "class Solution: pass\n"))
      (versed-release-smoke--rpc "quest.manual" '(:slug "two-sum" :completed t))
      (leetcode-versed-backup backup)
      (let ((path (leetcode-versed-restore backup restored)))
        (should (file-regular-p path))
        (leetcode-versed-stop)
        (let ((leetcode-versed-database-file path))
          (should (eq t (plist-get (versed-release-smoke--rpc
                                    "progress.get" '(:slug "two-sum")) :manual)))
          (should (file-equal-p (expand-file-name "solutions/profile-local/two-sum.py" restored)
                                (leetcode-versed--solution-file "local" "two-sum" "py"))))))))

(ert-deftest versed-release-smoke-tracking-only-and-missing-tool ()
  "The package can track practice with no compilers installed."
  (versed-release-smoke--with-session
    (let ((leetcode-versed-tracking-only t)
          (leetcode-versed-execution-mode 'trusted-local)
          (file (expand-file-name "solutions/profile-local/two-sum.rs" temp-root)))
      (leetcode-versed-dashboard)
      (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-dashboard-mode)
        (should (string-search "Tracking only" (buffer-string))))
      (should (member "--tracking-only" (process-command leetcode-versed-rpc--process)))
      (versed-release-smoke--rpc "quest.manual" '(:slug "two-sum" :completed t))
      (leetcode-versed "rust" "two-sum")
      (with-current-buffer (versed-release-smoke--wait-file file)
        (should (string-search "C-c C-y" header-line-format))
        (should (string-search "C-c C-w" header-line-format))
        (with-current-buffer (frame-parameter nil 'leetcode-versed-statement)
          (should-not (string-search "C-c C-t" (buffer-string)))
          (should-not (string-search "C-c C-k" (buffer-string))))
        (let ((kill-ring nil) (kill-ring-yank-pointer nil)
              (interprogram-cut-function nil))
          (call-interactively (key-binding (kbd "C-c C-y")))
          (should (equal (car kill-ring) (buffer-string))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "Unexpected prompt"))))
          (should (string-search "Tracking only"
                                 (error-message-string (should-error (leetcode-versed-submit) :type 'user-error))))
          (setq leetcode-versed-tracking-only nil)
          (leetcode-versed-restart)
          (versed-release-smoke--wait (lambda () leetcode-versed-rpc--ready))
          (should (string-search "rustc"
                                 (error-message-string (should-error (leetcode-versed-run) :type 'user-error))))))
      (let ((summary (versed-release-smoke--rpc "progress.get" '(:slug "two-sum"))))
        (should (eq (plist-get summary :manual) t))
        (should (= 0 (plist-get summary :submissions)))
        (should (= 0 (plist-get summary :runs)))))))

(ert-deftest versed-release-smoke-core-death-during-polling ()
  "Core death during polling preserves the unsaved draft and never re-executes."
  (versed-release-smoke--with-session
    (let* ((leetcode-versed-execution-mode 'trusted-local)
           (data-dir (file-name-directory leetcode-versed-database-file))
           (process-environment (cons (concat "PATH=" data-dir path-separator (getenv "PATH"))
                                      process-environment))
           (compiler (expand-file-name "rustc" data-dir))
           (two-sum-file (expand-file-name "solutions/profile-local/two-sum.rs" data-dir))
           (other-file (expand-file-name "solutions/profile-local/contains-duplicate.rs" data-dir))
           (orig-run-at-time (symbol-function 'run-at-time))
           (orig-reply (symbol-function 'leetcode-versed--reply))
           (orig-rpc-send (symbol-function 'leetcode-versed-rpc--send))
           (orig-rpc-filter (symbol-function 'leetcode-versed-rpc--filter))
           (sent-rpcs nil)
           (submission-events nil)
           (scheduled-poll nil)
           (capturing-poll nil)
           (dying-proc nil)
           (leetcode-versed-submission-result-hook
            (list (lambda (reply) (push reply submission-events))))
           draft-buf draft-text draft-point attempt attempt-id old-proc old-pid)
      ;; Give the real process an inert compiler without requiring an installed toolchain.
      (with-temp-file compiler (insert "#!/bin/sh\nexit 1\n"))
      (set-file-modes compiler #o700)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                ((symbol-function 'leetcode-versed--reply)
                 (lambda (att rep)
                   (setq capturing-poll t)
                   (unwind-protect
                       (funcall orig-reply att rep)
                     (setq capturing-poll nil))))
                ((symbol-function 'leetcode-versed-rpc--send)
                 (lambda (method params success failure)
                   (push (cons method params) sent-rpcs)
                   (funcall orig-rpc-send method params success failure)))
                ((symbol-function 'leetcode-versed-rpc--filter)
                 (lambda (proc chunk)
                   (unless (eq proc dying-proc)
                     (funcall orig-rpc-filter proc chunk))))
                ((symbol-function 'run-at-time)
                 (lambda (time repeat fn &rest args)
                   (if capturing-poll
                       (progn
                         (setq scheduled-poll (lambda () (apply fn args)))
                         nil)
                     (apply orig-run-at-time time repeat fn args)))))
        (leetcode-versed "rust" "two-sum")
        (setq draft-buf (versed-release-smoke--wait-file two-sum-file))
        (should-not (file-exists-p two-sum-file))
        (with-current-buffer draft-buf
          (should (looking-at-p "todo!()"))
          (insert "// unsaved-draft-survives-core-death\n        ")
          (setq draft-text (buffer-string)
                draft-point (point))
          (leetcode-versed-submit))
        (versed-release-smoke--wait (lambda () scheduled-poll))
        (setq attempt (frame-parameter nil 'leetcode-versed-attempt)
              attempt-id (leetcode-versed--attempt-id attempt)
              old-proc leetcode-versed-rpc--process
              old-pid (process-id old-proc))
        (should (= 1 (cl-count "attempt.start" sent-rpcs :key #'car :test #'equal)))
        (with-current-buffer (frame-parameter nil 'leetcode-versed-results)
          (should (string-search "Running…" (buffer-string))))
        ;; Dispatch the scheduled poll and kill the real core before any reply is processed.
        (let ((poll scheduled-poll))
          (setq scheduled-poll nil
                dying-proc old-proc)
          (funcall poll)
          (should (= 1 (hash-table-count leetcode-versed-rpc--pending)))
          (signal-process old-proc 'KILL))
        (versed-release-smoke--wait
         (lambda ()
           (and (not (process-live-p old-proc))
                (null leetcode-versed-rpc--process)
                (null (leetcode-versed--attempt-deadline attempt)))))
        (should (eq (process-status old-proc) 'signal))
        (should (= 9 (process-exit-status old-proc)))
        (should-not submission-events)
        (with-current-buffer (frame-parameter nil 'leetcode-versed-results)
          (let ((text (buffer-string)))
            (should (string-search "Versed core killed" text))
            (should (string-search "C-c C-r to check again" text))))
        (should (buffer-live-p draft-buf))
        (with-current-buffer draft-buf
          (should (buffer-modified-p))
          (should (equal (buffer-string) draft-text))
          (should (= (point) draft-point)))
        (should-not (file-exists-p two-sum-file))
        ;; Restarting the core must never automatically re-execute the attempt.
        (let ((before-restart (length sent-rpcs)))
          (leetcode-versed-restart)
          (versed-release-smoke--wait (lambda () leetcode-versed-rpc--ready))
          (should-not (eql old-pid (process-id leetcode-versed-rpc--process)))
          (let ((since-restart (cl-subseq sent-rpcs 0 (- (length sent-rpcs) before-restart))))
            (should (equal (mapcar #'car since-restart) '("initialize")))))
        (should-not (leetcode-versed--attempt-deadline attempt))
        ;; Manual status check sends only attempt.status, never attempt.start or code.
        (let ((before-check (length sent-rpcs)))
          (with-current-buffer draft-buf
            (leetcode-versed-status))
          ;; The job may have finished before the crash or still be pending.
          ;; A pending reply replaces the in-flight token with a timer token.
          (versed-release-smoke--wait
           (lambda () (hash-table-empty-p leetcode-versed-rpc--pending)))
          (should (or scheduled-poll (null (leetcode-versed--attempt-deadline attempt))))
          (let ((since-check (cl-subseq sent-rpcs 0 (- (length sent-rpcs) before-check))))
            (should (equal since-check (list (cons "attempt.status"
                                                   (list :attemptId attempt-id)))))))
        (should (= 1 (cl-count "attempt.start" sent-rpcs :key #'car :test #'equal)))
        ;; Replaying the same attempt ID on the restarted core must not re-execute.
        (let ((replay (versed-release-smoke--rpc
                       "attempt.start"
                       (list :attemptId attempt-id :operation "submit"
                             :slug "two-sum" :language "rust"
                             :code "fn invalid_must_not_reexecute() {"))))
          (should (equal (plist-get replay :attemptId) attempt-id))
          (should-not (eql (plist-get replay :retryAfterMs) 40))
          (should-not (equal (plist-get replay :verdict) "accepted")))
        (let ((dashboard (versed-release-smoke--rpc "dashboard.get"))
              (progress (versed-release-smoke--rpc "progress.get" '(:slug "two-sum"))))
          (should (= 1 (length (plist-get dashboard :recent))))
          (should (= 0 (plist-get dashboard :xp)))
          (should (eq :false (plist-get progress :solved)))
          (should (equal attempt-id (plist-get (plist-get progress :latest) :attemptId))))
        ;; Reopening after navigation preserves the unsaved draft and recovers by ID.
        (let ((events-before (length submission-events)))
          (leetcode-versed "rust" "contains-duplicate")
          (versed-release-smoke--wait-file other-file)
          (leetcode-versed "rust" "two-sum")
          (should (eq draft-buf (versed-release-smoke--wait-file two-sum-file)))
          (with-current-buffer draft-buf
            (should (buffer-modified-p))
            (should (equal (buffer-string) draft-text))
            (should (= (point) draft-point))
            (let ((before-recover (length sent-rpcs)))
              (leetcode-versed-status)
              (let ((recovered (frame-parameter nil 'leetcode-versed-attempt)))
                (should (equal attempt-id (leetcode-versed--attempt-id recovered)))
                (should (eq attempt recovered))
                (versed-release-smoke--wait
                 (lambda () (hash-table-empty-p leetcode-versed-rpc--pending))))
              (let ((since-recover (cl-subseq sent-rpcs 0 (- (length sent-rpcs) before-recover))))
                (should (equal since-recover (list (cons "attempt.status"
                                                         (list :attemptId attempt-id))))))))
          (should (= events-before (length submission-events))))
        (should-not (featurep 'sqlite))
        (should-not (featurep 'leetcode))))))

(ert-deftest versed-release-smoke-package-isolation ()
  "Verify installed site-lisp never shadows `leetcode' and keeps compat opt-in."
  (should (locate-library "leetcode-versed"))
  (should (locate-library "leetcode-versed-compat"))
  (should-not (locate-library "leetcode"))
  (should-not (featurep 'leetcode))
  (dolist (sym '(leetcode leetcode-daily leetcode-try leetcode-submit
                 leetcode-quit leetcode-show-problem))
    (should-not (fboundp sym)))
  (unwind-protect
      (progn
        (require 'leetcode-versed-compat)
        (should-not (fboundp 'leetcode))
        (leetcode-versed-enable-legacy-aliases)
        (should (eq (symbol-function 'leetcode) 'leetcode-versed-problems))
        (should (eq (symbol-function 'leetcode-daily) 'leetcode-versed-daily))
        (should-not (featurep 'leetcode)))
    (when (fboundp 'leetcode-versed-disable-legacy-aliases)
      (leetcode-versed-disable-legacy-aliases)))
  (should-not (fboundp 'leetcode)))

(ert-deftest versed-release-smoke-default-sandbox-and-manual-paste ()
  "Copy a full unsaved draft with a missing Docker CLI and a stopped core."
  (versed-release-smoke--with-session
    (should (eq leetcode-versed-execution-mode 'sandbox))
    (let* ((file (expand-file-name "solutions/profile-local/two-sum.rs" temp-root))
           (kill-ring nil)
           (kill-ring-yank-pointer nil)
           pasted opened
           (interprogram-cut-function (lambda (text) (setq pasted text))))
      (leetcode-versed "rust" "two-sum")
      (with-current-buffer (versed-release-smoke--wait-file file)
        (should (member "--sandbox" (process-command leetcode-versed-rpc--process)))
        (should (string-search "Docker"
                               (error-message-string (should-error (leetcode-versed-run) :type 'user-error))))
        (should (eq (key-binding (kbd "C-c C-y")) #'leetcode-versed-copy-solution))
        (should (eq (key-binding (kbd "C-c C-w")) #'leetcode-versed-open-on-site))
        (goto-char (point-max))
        (insert "// unsaved λ\n")
        (let ((draft (buffer-substring-no-properties (point-min) (point-max))))
          (leetcode-versed-stop)
          (narrow-to-region 2 5)
          (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (push url opened))))
            (call-interactively (key-binding (kbd "C-c C-y")))
            (should (equal pasted draft))
            (should (equal (car kill-ring) draft))
            (should-not opened)
            (call-interactively (key-binding (kbd "C-c C-w")))
            (should (equal opened '("https://leetcode.com/problems/two-sum/"))))
          (should (buffer-narrowed-p))
          (should-not (process-live-p leetcode-versed-rpc--process))
          (set-buffer-modified-p nil))))))

(ert-deftest versed-release-smoke-linked-draft-backup ()
  "A linked problem has a private saved draft and no tests or progress."
  (versed-release-smoke--with-session
    (let* ((copy (expand-file-name "backup" temp-root))
           (restore (expand-file-name "restored" temp-root))
           (name "solutions/profile-local/linked.big-countries.sql")
           (file (expand-file-name name temp-root))
           (text "SELECT name FROM World;\n"))
      (leetcode-versed-track-problem "big-countries")
      (with-current-buffer (versed-release-smoke--wait-mode 'leetcode-versed-learning-mode)
        (leetcode-versed-edit-linked-draft "sql"))
      (with-current-buffer (versed-release-smoke--wait-file file)
        (insert text)
        (save-buffer)
        (call-interactively (key-binding (kbd "C-c C-q"))))
      (kill-buffer (find-buffer-visiting file))
      (let ((items (plist-get (versed-release-smoke--rpc "learning.get") :items)))
        (should (eq :false (plist-get (aref items 0) :completed))))
      (should (zerop (plist-get (versed-release-smoke--rpc "dashboard.get") :xp)))
      (leetcode-versed-backup copy)
      (leetcode-versed-restore copy restore)
      (with-temp-buffer
        (insert-file-contents (expand-file-name name restore))
        (should (equal (buffer-string) text))))))

(provide 'versed-release-smoke)
;;; versed-release-smoke.el ends here
