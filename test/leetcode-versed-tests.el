;;; leetcode-versed-tests.el --- Offline workspace integration tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'leetcode-versed)
(require 'leetcode-versed-quest)
(require 'leetcode-versed-dashboard)

(defun leetcode-versed-test--wait (predicate &optional timeout)
  "Process events until PREDICATE succeeds or the real core times out."
  (let ((deadline (+ (float-time) (or timeout 15))))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(defun leetcode-versed-test--wait-for-solution (name)
  "Wait until the selected window shows NAME and return its buffer."
  (leetcode-versed-test--wait
   (lambda () (equal (buffer-name (window-buffer)) name)))
  (window-buffer))

(ert-deftest leetcode-versed-offline-workspace ()
  "Exercise the real binary, editor buffers, restarts and layout restoration."
  (save-window-excursion
    (delete-other-windows)
    (split-window-right)
    (let ((before (mapcar #'window-buffer (window-list)))
          (leetcode-versed-database-file nil)
          (leetcode-versed-solution-directory nil)
          (edges (mapcar #'window-edges (window-list)))
          (prior-buffers (buffer-list))
          rust python input statement process)
      (unwind-protect
          (progn
            (should-not (featurep 'leetcode))
            (leetcode-versed "rust")
            (setq rust (leetcode-versed-test--wait-for-solution "*Versed two-sum.rs*")
                  process leetcode-versed-rpc--process
                  input (get-buffer "*Versed two-sum input*")
                  statement (get-buffer "*Versed Problem*"))
            (should (process-live-p process))
            (with-current-buffer statement
              (should buffer-read-only)
              (should (string-match-p "1\\. Two Sum" (buffer-string)))
              (should (string-match-p "—" (buffer-string)))
              (should (string-search "[0,1]" (buffer-string))))
            (with-current-buffer input
              (should (equal (buffer-string) "[2,7,11,15]\n9"))
              (erase-buffer)
              (insert "[3,3]\n6"))
            (with-current-buffer rust
              (should (string-prefix-p "impl Solution {\n    pub fn two_sum" (buffer-string)))
              (should (looking-at-p "todo!()"))
              (should (eq (key-binding (kbd "C-c C-l")) #'leetcode-versed-switch-language))
              (insert "// my draft\n        ")
              (leetcode-versed-switch-language))
            (setq python (leetcode-versed-test--wait-for-solution "*Versed two-sum.py*"))
            (should (eq leetcode-versed-rpc--process process))
            (with-current-buffer python
              (should (derived-mode-p 'python-mode))
              (should (looking-at-p "pass")))
            (leetcode-versed-restart)
            (should-not (process-live-p process))
            (with-current-buffer python (leetcode-versed-switch-language))
            (let ((go (leetcode-versed-test--wait-for-solution "*Versed two-sum.go*")))
              (with-current-buffer go
                (should (looking-at-p "panic(\"TODO\")"))
                (leetcode-versed-switch-language))
              (kill-buffer go))
            (should (eq rust (leetcode-versed-test--wait-for-solution "*Versed two-sum.rs*")))
            (should (string-search "// my draft" (with-current-buffer rust (buffer-string))))
            (should (equal (with-current-buffer input (buffer-string)) "[3,3]\n6"))
            (with-current-buffer rust (leetcode-versed-next-pane))
            (should (eq input (window-buffer)))
            (with-current-buffer input (leetcode-versed-next-pane))
            (should (eq statement (window-buffer)))
            (leetcode-versed-quit)
            (should (equal before (mapcar #'window-buffer (window-list))))
            (should (equal edges (mapcar #'window-edges (window-list))))
            (setq process leetcode-versed-rpc--process)
            (leetcode-versed-stop)
            (should-not (process-live-p process)))
        (leetcode-versed-quit)
        (leetcode-versed-stop)
        (set-frame-parameter nil 'leetcode-versed-language nil)
        (dolist (buffer (list rust python input statement))
          (when (and (buffer-live-p buffer) (not (memq buffer prior-buffers)))
            (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-late-replies-do-not-reopen-workspace ()
  (let (replies displayed)
    (cl-letf (((symbol-function 'leetcode-versed-rpc-request)
               (lambda (_method _params success _failure) (push success replies)))
              ((symbol-function 'leetcode-versed--show)
               (lambda (problem) (push problem displayed))))
      (leetcode-versed "rust")
      (leetcode-versed "python3")
      (funcall (car replies) 'python)
      (funcall (cadr replies) 'rust)
      (leetcode-versed "rust")
      (leetcode-versed-quit)
      (funcall (car replies) 'rust)
      (should (equal displayed '(python))))))

(defun leetcode-versed-test--rpc (method params)
  "Wait for the real core's response to METHOD with PARAMS."
  (let (reply failure)
    (leetcode-versed-rpc-request method params
                                 (lambda (result) (setq reply result))
                                 (lambda (message) (setq failure message)))
    (leetcode-versed-test--wait (lambda () (or reply failure)))
    (should-not failure)
    reply))

(defun leetcode-versed-test--practice-setup ()
  "Include Two Sum in a personal list, favorites and an interview."
  (let* ((view (leetcode-versed-test--rpc
                "collections.update" '(:action "create_list" :title "Warmup")))
         (list-id (plist-get (seq-find (lambda (c) (equal (plist-get c :title) "Warmup"))
                                       (plist-get view :collections))
                             :id)))
    (should (stringp list-id))
    (leetcode-versed-test--rpc
     "collections.update" (list :action "add_problem" :id list-id :slug "two-sum")))
  (leetcode-versed-test--rpc
   "collections.update" '(:action "set_favorite" :slug "two-sum" :favorite t))
  (leetcode-versed-test--rpc
   "sessions.start" '(:kind "interview" :problems ["two-sum"] :durationSeconds 1800)))

(defun leetcode-versed-test--check-shared-solve (count)
  "Verify COUNT accepted problems in every view of the same profile."
  (let* ((collections (plist-get (leetcode-versed-test--rpc "collections.get" nil) :collections))
         (review (leetcode-versed-test--rpc "review.get" nil))
         (board (leetcode-versed-test--rpc "quest.get" nil))
         (active (plist-get (leetcode-versed-test--rpc "sessions.get" nil) :active)))
    (dolist (kind '("favorites" "list" "study" "company"))
      (let ((entry (seq-find (lambda (c) (equal (plist-get c :kind) kind)) collections)))
        (should (= count (plist-get entry :solved)))))
    (should (= count (plist-get board :completedProblems)))
    (should (= count (plist-get board :xp)))
    (should (= count (plist-get review :xp)))
    (should (= count (plist-get review :solved)))
    (should (= count (plist-get (plist-get active :score) :solvedCount)))))

(ert-deftest leetcode-versed-replay-and-restart ()
  "One successful run and one duplicated submission must yield one solve."
  (skip-unless noninteractive)
  (save-window-excursion
    (let* ((leetcode-versed-execution-mode 'trusted-local)
           (leetcode-versed-database-file (make-temp-file "versed-test-" nil ".db"))
           (leetcode-versed-solution-directory nil)
           (before (buffer-list))
           (events nil)
           (leetcode-versed-submission-result-hook (list (lambda (event) (push event events))))
           (program "impl Solution {
    pub fn two_sum(nums: Vec<i32>, target: i32) -> Vec<i32> {
        for i in 0..nums.len() {
            for j in (i+1)..nums.len() {
                if nums[i]+nums[j] == target { return vec![i as i32,j as i32]; }
            }
        }
        vec![]
    }
}")
           rust python)
      (unwind-protect
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (leetcode-versed-stop)
            (leetcode-versed-test--practice-setup)
            (leetcode-versed "rust")
            (setq rust (leetcode-versed-test--wait-for-solution "*Versed two-sum.rs*"))
            (with-current-buffer rust
              (should (string-search "remaining" header-line-format))
              (should (eq (key-binding (kbd "C-c C-a")) #'leetcode-versed-sessions)))
            (with-current-buffer "*Versed two-sum input*"
              (erase-buffer)
              (insert "[3,2,4]\n6"))
            (with-current-buffer rust
              (erase-buffer)
              (insert program)
              (leetcode-versed-run))
            (leetcode-versed-test--wait
             (lambda () (eq 1 (plist-get (frame-parameter nil 'leetcode-versed-progress) :runs))))
            (with-current-buffer "*Versed Results*"
              (should (string-search "Passed" (buffer-string)))
              (should (string-search "[1,2]" (buffer-string))))
            (should-not events)
            (should (eq :false (plist-get (frame-parameter nil 'leetcode-versed-progress) :solved)))
            (leetcode-versed-test--check-shared-solve 0)
            (with-current-buffer rust
              (leetcode-versed-submit)
              ;; Switching buffers must not reattribute the eventual verdict.
              (leetcode-versed-switch-language))
            (setq python (leetcode-versed-test--wait-for-solution "*Versed two-sum.py*"))
            (kill-buffer rust)
            (leetcode-versed-test--wait (lambda () events))
            (should (eq (window-buffer) python))
            (let* ((result (car events))
                   (id (plist-get result :attemptId)))
              (should (equal (plist-get result :language) "rust"))
              (should (equal (plist-get result :verdict) "accepted"))
              (leetcode-versed-test--check-shared-solve 1)
              (should (= 6 (length (plist-get result :cases))))
              ;; A replay of the same ID must return the stored result without
              ;; trying to compile the deliberately invalid replacement text.
              (let ((replay (leetcode-versed-test--rpc
                             "attempt.start" (list :attemptId id :operation "submit"
                                                   :slug "two-sum" :language "rust"
                                                   :code "invalid on purpose"))))
                (should (equal (plist-get replay :verdict) "accepted")))
              (leetcode-versed-restart)
              (leetcode-versed-test--check-shared-solve 1)
              (let* ((checked (leetcode-versed-test--rpc "attempt.status" (list :attemptId id)))
                     (progress (plist-get checked :progress)))
                (should (equal (plist-get checked :verdict) "accepted"))
                (should-not (plist-get checked :cases))
                (should (eq (plist-get progress :solved) t))
                (should (= 1 (plist-get progress :runs)))
                (should (= 1 (plist-get progress :submissions)))
                (should (= 1 (plist-get progress :accepted))))
              (with-current-buffer python (leetcode-versed-status))
              (leetcode-versed-test--wait
               (lambda () (not (leetcode-versed--attempt-deadline
                                (frame-parameter nil 'leetcode-versed-attempt)))))
              (should (= 1 (length events)))))
        (leetcode-versed-quit)
        (leetcode-versed-stop)
        (dolist (parameter '(leetcode-versed-attempt leetcode-versed-progress leetcode-versed-results
                             leetcode-versed-language leetcode-versed-slug))
          (set-frame-parameter nil parameter nil))
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer before))
                     (string-prefix-p "*Versed " (buffer-name buffer)))
            (kill-buffer buffer)))
        (delete-file leetcode-versed-database-file)))))

(ert-deftest leetcode-versed-sixth-exercise-in-all-practice-views ()
  "Exercise the new starters and keep one solve across languages and restarts."
  (skip-unless noninteractive)
  (save-window-excursion
    (let* ((leetcode-versed-execution-mode 'trusted-local)
           (leetcode-versed-database-file (make-temp-file "versed-six-" nil ".db"))
           (leetcode-versed-solution-directory nil)
           (leetcode-versed-profile "local")
           (before (buffer-list))
           (events nil)
           (leetcode-versed-submission-result-hook (list (lambda (event) (push event events)))))
      (unwind-protect
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (leetcode-versed-stop)
            (leetcode-versed-test--rpc
             "quest.import"
             '(:catalog (:version 1 :id "strings" :title "Strings"
                         :levels [(:id "one" :title "Order" :requires []
                                   :problems ["is-subsequence"])])))
            (leetcode-versed-test--rpc
             "collections.update" '(:action "set_favorite" :slug "is-subsequence" :favorite t))
            (let ((data (leetcode-versed-test--rpc
                         "sessions.start" '(:kind "interview" :durationSeconds 1800
                                            :problems ["is-subsequence"]))))
              (should (seq-find (lambda (p) (= (plist-get p :id) 392))
                                (plist-get data :availableProblems))))
            (pcase-dolist
                (`(,language ,extension ,placeholder ,body)
                 '(("python3" "py" "pass" "stream = iter(t)\n        return all(c in stream for c in s)")
                   ("rust" "rs" "todo!()" "let mut it = t.bytes();\n        s.bytes().all(|c| it.any(|x| x == c))")
                   ("golang" "go" "panic(\"TODO\")"
                    "i := 0\n\tfor j := 0; j < len(t) && i < len(s); j++ { if s[i] == t[j] { i++ } }\n\treturn i == len(s)")))
              (let ((count (length events)))
                (leetcode-versed-open "392" language)
                (with-current-buffer
                    (leetcode-versed-test--wait-for-solution
                     (format "*Versed is-subsequence.%s*" extension))
                  (goto-char (point-min))
                  (should (search-forward placeholder nil t))
                  (replace-match body t t)
                  (leetcode-versed-submit))
                (leetcode-versed-test--wait (lambda () (> (length events) count)) 45)
                (should (equal (plist-get (car events) :language) language))
                (should (equal (plist-get (car events) :verdict) "accepted"))
                (should (= 9 (length (plist-get (car events) :cases))))))
            (leetcode-versed-restart)
            (let* ((collections (plist-get (leetcode-versed-test--rpc "collections.get" nil)
                                           :collections))
                   (review (leetcode-versed-test--rpc "review.get" nil))
                   (session (plist-get (leetcode-versed-test--rpc "sessions.get" nil) :active))
                   (board (leetcode-versed-test--rpc "quest.get" nil)))
              (dolist (id '("favorites" "study-strings"))
                (should (= 1 (plist-get (seq-find (lambda (c) (equal (plist-get c :id) id))
                                                   collections) :solved))))
              (should (= 1 (plist-get board :completedProblems)))
              (should (= 1 (plist-get review :xp)))
              (should (= 3 (plist-get (plist-get review :stats) :submissions)))
              (should (equal "is-subsequence" (plist-get (seq-first (plist-get review :upcoming)) :slug)))
              (should (= 1 (plist-get (plist-get session :score) :solvedCount)))
              (should (= 3 (length events)))))
        (leetcode-versed-quit)
        (leetcode-versed-stop)
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer before))
                     (string-prefix-p "*Versed " (buffer-name buffer)))
            (kill-buffer buffer)))
        (delete-file leetcode-versed-database-file)))))

(defun leetcode-versed-test--board ()
  "Refresh the actual board and wait for the core to reply."
  (leetcode-versed-quests)
  (leetcode-versed-test--wait
   (lambda () (and (not (frame-parameter nil 'leetcode-versed-request))
                   (eq (window-buffer) (frame-parameter nil 'leetcode-versed-board)))))
  (with-current-buffer (window-buffer) (buffer-string)))

(defun leetcode-versed-test--solve (slug body)
  "Open SLUG from the selected row and submit the Python starter with BODY."
  (with-current-buffer (window-buffer)
    (should (equal slug (plist-get (leetcode-versed-quest--problem) :slug)))
    (leetcode-versed-quest-open))
  (let ((source (leetcode-versed-test--wait-for-solution (format "*Versed %s.py*" slug)))
        verdict)
    (with-current-buffer source
      (should (looking-at "pass"))
      (replace-match body t t)
      (let ((leetcode-versed-submission-result-hook
             (list (lambda (reply) (setq verdict (plist-get reply :verdict))))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (leetcode-versed-submit))
        (leetcode-versed-test--wait (lambda () verdict))))
    (should (equal verdict "accepted")))
  (let ((text (leetcode-versed-test--board)))
    (with-current-buffer (window-buffer)
      (should (equal slug (plist-get (leetcode-versed-quest--problem) :slug)))
      (leetcode-versed-quest-next))
    text))

(ert-deftest leetcode-versed-play-the-campaign ()
  "Solve all five exercises from the board in a private persistent database."
  (skip-unless noninteractive)
  (save-window-excursion
    (let ((leetcode-versed-execution-mode 'trusted-local)
           (leetcode-versed-database-file (make-temp-file "versed-campaign-" nil ".db"))
          (leetcode-versed-solution-directory nil)
          (leetcode-versed-profile "local")
          (before (buffer-list)))
      (unwind-protect
          (progn
            (leetcode-versed-stop)
            (set-frame-parameter nil 'leetcode-versed-language "python3")
            (should (string-search "0/5 problems" (leetcode-versed-test--board)))
            (should (string-search "In progress"
                                   (leetcode-versed-test--solve
                                    "contains-duplicate" "return len(set(nums)) < len(nums)")))
            (let ((board (leetcode-versed-test--solve
                          "two-sum" "for i, x in enumerate(nums):
            for j in range(i):
                if x + nums[j] == target:
                    return [j, i]")))
              (should (string-search "Hash maps   0/1   Available now" board))
              (should (string-search "Stacks   0/1   Available now" board)))
            (should (string-search "Locked · Needs Stacks"
                                   (leetcode-versed-test--solve
                                    "valid-anagram" "return sorted(s) == sorted(t)")))
            (let ((board (leetcode-versed-test--solve
                          "valid-parentheses" "while '()' in s or '[]' in s or '{}' in s:
            s = s.replace('()', '').replace('[]', '').replace('{}', '')
        return not s")))
              (should (string-search "Checkpoint   0/1   Available now" board))
              (leetcode-versed-restart)
              (should (equal board (leetcode-versed-test--board)))
              (let ((leetcode-versed-profile "player-two"))
                (leetcode-versed-restart)
                (should (string-search "0/5 problems" (leetcode-versed-test--board))))
              (leetcode-versed-restart)
              (should (equal board (leetcode-versed-test--board))))
            (let ((board (leetcode-versed-test--solve
                          "group-anagrams" "groups = {}
        for word in strs:
            groups.setdefault(tuple(sorted(word)), []).append(word)
        return list(groups.values())")))
              (should (string-search "4/4 levels" board))
              (should (string-search "5/5 problems" board))
              (should (string-search "5 XP" board))))
        (leetcode-versed-quit)
        (leetcode-versed-stop)
        (dolist (parameter '(leetcode-versed-attempt leetcode-versed-progress
                             leetcode-versed-results leetcode-versed-profile
                             leetcode-versed-board leetcode-versed-statement
                             leetcode-versed-language leetcode-versed-slug))
          (set-frame-parameter nil parameter nil))
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer before))
                     (string-prefix-p "*Versed " (buffer-name buffer)))
            (kill-buffer buffer)))
        (delete-file leetcode-versed-database-file)))))

(ert-deftest leetcode-versed-dashboard-persistent-resume ()
  "Exercise direct lookup, a normal file save and Resume after a core restart."
  (skip-unless noninteractive)
  (save-window-excursion
    (let* ((root (make-temp-file "versed-resume-" t))
           (leetcode-versed-database-file (expand-file-name "practice.db" root))
           (leetcode-versed-solution-directory 'auto)
           (leetcode-versed-profile "resume")
           (file (expand-file-name "solutions/profile-resume/contains-duplicate.go" root))
           (before (buffer-list))
           (prior (mapcar (lambda (key) (cons key (frame-parameter nil key)))
                          '(leetcode-versed-attempt leetcode-versed-progress leetcode-versed-home
                            leetcode-versed-profile leetcode-versed-statement leetcode-versed-slug
                            leetcode-versed-language))))
      (unwind-protect
          (progn
            (leetcode-versed-stop)
            (leetcode-versed-open 217 "golang")
            (leetcode-versed-test--wait
             (lambda () (equal (buffer-file-name (window-buffer)) file)))
            (should-not (file-exists-p file))
            (with-current-buffer (window-buffer)
              (should (looking-at-p "panic(\"TODO\")"))
              (goto-char (point-max))
              (insert "// keep this draft\n")
              (save-buffer)
              (kill-buffer))
            (leetcode-versed-restart)
            (leetcode-versed)
            (leetcode-versed-test--wait
             (lambda () (eq (buffer-local-value 'major-mode (window-buffer))
                            'leetcode-versed-dashboard-mode)))
            (with-current-buffer (window-buffer)
              (should (string-search "Contains Duplicate  ·  Go" (buffer-string)))
              (leetcode-versed-browse-open))
            (leetcode-versed-test--wait
             (lambda () (equal (buffer-file-name (window-buffer)) file)))
            (with-current-buffer (window-buffer)
              (should (string-search "// keep this draft" (buffer-string)))
              (should (eq (key-binding (kbd "C-c C-d")) #'leetcode-versed-dashboard)))
            (let ((response (leetcode-versed-test--rpc "dashboard.get" nil)))
              (should (= 0 (length (plist-get response :recent))))
              (should (= 0 (plist-get response :xp)))
              (should (eq :false (plist-get (plist-get response :daily) :completed)))))
        (leetcode-versed-quit)
        (leetcode-versed-stop)
        (dolist (item prior) (set-frame-parameter nil (car item) (cdr item)))
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer before))
                     (or (equal (buffer-file-name buffer) file)
                         (string-prefix-p "*Versed " (buffer-name buffer))))
            (kill-buffer buffer)))
        (dolist (path (list file leetcode-versed-database-file))
          (when (file-exists-p path) (delete-file path)))
        (dolist (path (list (file-name-directory file) (expand-file-name "solutions" root) root))
          (when (file-directory-p path) (delete-directory path)))))))

(defun leetcode-versed-test--problem-plist (slug language &optional profile progress)
  "Build a local problem plist for SLUG, LANGUAGE, PROFILE and PROGRESS."
  (list :id (if (equal slug "two-sum") 1 217)
        :slug slug
        :profile (or profile leetcode-versed-profile)
        :language language
        :title slug
        :difficulty "Easy"
        :description "Offline exercise"
        :testInput "[2,7,11,15]\n9"
        :expectedOutput "[0,1]"
        :starterCode (cond ((equal language "python3") "class Solution:\n    pass\n")
                           ((equal language "golang") "func solve() { panic(\"TODO\") }\n")
                           (t "impl Solution {\n    fn solve() { todo!() }\n}\n"))
        :progress (or progress '(:solved :false :runs 0 :submissions 0))))

(ert-deftest leetcode-versed-draft-reattach-through-buffer-switching ()
  "Reattach drafts locally after Dashboard, language/exercise switch and quit."
  (skip-unless noninteractive)
  (save-window-excursion
    (let* ((root (make-temp-file "versed-reattach-" t))
           (leetcode-versed-execution-mode 'trusted-local)
           (leetcode-versed-database-file nil)
           (leetcode-versed-solution-directory root)
           (leetcode-versed-profile "local")
           (before (buffer-list))
           (keys '(leetcode-versed-attempt leetcode-versed-progress leetcode-versed-home
                   leetcode-versed-results leetcode-versed-profile leetcode-versed-statement
                   leetcode-versed-language leetcode-versed-slug leetcode-versed-panes
                   leetcode-versed-layout leetcode-versed-request))
           (prior (mapcar (lambda (key) (cons key (frame-parameter nil key))) keys))
           (rust-file (expand-file-name "profile-local/two-sum.rs" root))
           (py-file (expand-file-name "profile-local/two-sum.py" root))
           (other-file (expand-file-name "profile-local/contains-duplicate.py" root))
           rust-buf input-buf stmt-buf rust-text rust-pt input-text input-pt)
      (unwind-protect
          (progn
            (leetcode-versed-stop)
            (leetcode-versed "rust" "two-sum")
            (leetcode-versed-test--wait
             (lambda () (equal (buffer-file-name (window-buffer)) rust-file)))
            (setq rust-buf (window-buffer)
                  input-buf (get-buffer "*Versed two-sum input*")
                  stmt-buf (frame-parameter nil 'leetcode-versed-statement))
            (should (buffer-live-p input-buf))
            (should (buffer-live-p stmt-buf))
            (with-current-buffer rust-buf
              (insert "// unsaved rust edit\n        ")
              (setq rust-text (buffer-string)
                    rust-pt (point))
              (should (buffer-modified-p))
              (should-not (file-exists-p rust-file)))
            (let ((input-win (get-buffer-window input-buf)))
              (with-current-buffer input-buf
                (erase-buffer)
                (insert "[3,3]\n6")
                (goto-char 4)
                (when input-win (set-window-point input-win (point)))
                (setq input-text (buffer-string)
                      input-pt (point))))
            ;; Return after Dashboard via ordinary buffer switching.
            (leetcode-versed-dashboard)
            (leetcode-versed-test--wait
             (lambda () (eq (buffer-local-value 'major-mode (window-buffer))
                            'leetcode-versed-dashboard-mode)))
            (should-not (frame-parameter nil 'leetcode-versed-panes))
            (switch-to-buffer rust-buf)
            (let (prompt)
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (question) (setq prompt question) nil)))
                (leetcode-versed-run))
              (should (string-search "two-sum" prompt))
              (should (string-search "rustc" prompt))
              (should-not (frame-parameter nil 'leetcode-versed-attempt)))
            (should (equal (frame-parameter nil 'leetcode-versed-profile) "local"))
            (should (equal (frame-parameter nil 'leetcode-versed-slug) "two-sum"))
            (should (equal (frame-parameter nil 'leetcode-versed-language) "rust"))
            (should (equal (frame-parameter nil 'leetcode-versed-panes)
                           (list rust-buf input-buf stmt-buf)))
            (with-current-buffer rust-buf
              (should (equal (buffer-string) rust-text))
              (should (= (point) rust-pt))
              (should (buffer-modified-p))
              (should-not (file-exists-p rust-file)))
            (leetcode-versed-next-pane)
            (should (eq (window-buffer) input-buf))
            (leetcode-versed-next-pane)
            (should (eq (window-buffer) stmt-buf))
            (leetcode-versed-next-pane)
            (should (eq (window-buffer) rust-buf))
            ;; Return after switching language on the same exercise.
            (leetcode-versed-switch-language)
            (leetcode-versed-test--wait
             (lambda () (equal (buffer-file-name (window-buffer)) py-file)))
            (switch-to-buffer rust-buf)
            (leetcode-versed--ensure-workspace)
            (should (equal (frame-parameter nil 'leetcode-versed-language) "rust"))
            (should (equal (frame-parameter nil 'leetcode-versed-slug) "two-sum"))
            (should (equal (frame-parameter nil 'leetcode-versed-panes)
                           (list rust-buf input-buf stmt-buf)))
            ;; Return directly to the input buffer after quitting.
            (leetcode-versed-quit)
            (should-not (frame-parameter nil 'leetcode-versed-panes))
            (switch-to-buffer input-buf)
            (leetcode-versed--ensure-workspace)
            (should (equal (frame-parameter nil 'leetcode-versed-language) "rust"))
            (should (equal (frame-parameter nil 'leetcode-versed-slug) "two-sum"))
            (should (equal (frame-parameter nil 'leetcode-versed-panes)
                           (list rust-buf input-buf stmt-buf)))
            (with-current-buffer input-buf
              (should (equal (buffer-string) input-text))
              (should (= (point) input-pt)))
            ;; Return after switching to a different exercise: reused statement must not attach.
            (leetcode-versed "python3" "contains-duplicate")
            (leetcode-versed-test--wait
             (lambda () (equal (buffer-file-name (window-buffer)) other-file)))
            (set-frame-parameter nil 'leetcode-versed-attempt 'stale-attempt)
            (switch-to-buffer rust-buf)
            (let (submitted)
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t))
                        ((symbol-function 'leetcode-versed-rpc-request)
                         (lambda (method params _ok fail)
                           (should (equal method "attempt.start"))
                           (setq submitted params)
                           (let ((leetcode-versed-rpc--error-code 'unsent))
                             (funcall fail "Capture only")))))
                (leetcode-versed-run))
              (should (equal (plist-get submitted :slug) "two-sum"))
              (should (equal (plist-get submitted :language) "rust"))
              (should (equal (plist-get submitted :code) rust-text))
              (should (equal (plist-get submitted :input) input-text)))
            (should (equal (frame-parameter nil 'leetcode-versed-slug) "two-sum"))
            (should (equal (frame-parameter nil 'leetcode-versed-language) "rust"))
            (should (equal (frame-parameter nil 'leetcode-versed-profile) "local"))
            (should (equal (frame-parameter nil 'leetcode-versed-panes)
                           (list rust-buf input-buf nil (frame-parameter nil 'leetcode-versed-results))))
            (should-not (frame-parameter nil 'leetcode-versed-attempt))
            (should-not (frame-parameter nil 'leetcode-versed-progress))
            (with-current-buffer rust-buf
              (should (equal (buffer-string) rust-text))
              (should (= (point) rust-pt)))
            (with-current-buffer stmt-buf
              (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
            (switch-to-buffer rust-buf)
            (leetcode-versed-next-pane)
            (should (eq (window-buffer) input-buf))
            (leetcode-versed-next-pane)
            (should (eq (window-buffer) (frame-parameter nil 'leetcode-versed-results)))
            (leetcode-versed-next-pane)
            (should (eq (window-buffer) rust-buf))
            (leetcode-versed-switch-language)
            (leetcode-versed-test--wait
             (lambda () (equal (buffer-file-name (window-buffer)) py-file))))
        (leetcode-versed-quit)
        (leetcode-versed-stop)
        (dolist (item prior) (set-frame-parameter nil (car item) (cdr item)))
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer before))
                     (or (string-prefix-p "*Versed " (buffer-name buffer))
                         (and (buffer-file-name buffer)
                              (string-prefix-p (file-truename root)
                                               (file-truename (buffer-file-name buffer))))))
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (kill-buffer buffer)))
        (when (file-directory-p root) (delete-directory root t))))))

(ert-deftest leetcode-versed-workspace-rejects-invalid-buffers-and-keeps-plain-panes ()
  "Reject unrelated, stale-profile, reused statement/results and killed drafts."
  (save-window-excursion
    (let* ((leetcode-versed-solution-directory nil)
           (leetcode-versed-profile "local")
           (before (buffer-list))
           (keys '(leetcode-versed-attempt leetcode-versed-progress leetcode-versed-results
                   leetcode-versed-profile leetcode-versed-statement leetcode-versed-language
                   leetcode-versed-slug leetcode-versed-panes leetcode-versed-layout
                   leetcode-versed-request))
           (prior (mapcar (lambda (key) (cons key (frame-parameter nil key))) keys))
           (unrelated (generate-new-buffer " *unrelated*"))
           (plain-src (generate-new-buffer " *plain-draft*"))
           (plain-in (generate-new-buffer " *plain-input*"))
           (plain-stmt (generate-new-buffer " *plain-stmt*"))
           (results (generate-new-buffer " *test-results*")))
      (unwind-protect
          (progn
            ;; Plain-buffer test panes stay compatible, but unrelated or killed buffers fail.
            (dolist (key keys) (set-frame-parameter nil key nil))
            (set-frame-parameter nil 'leetcode-versed-panes (list plain-src plain-in plain-stmt))
            (set-frame-parameter nil 'leetcode-versed-language "rust")
            (set-frame-parameter nil 'leetcode-versed-slug "two-sum")
            (with-current-buffer plain-src (leetcode-versed--ensure-workspace))
            (with-current-buffer plain-in (leetcode-versed--ensure-workspace))
            (with-current-buffer plain-stmt (leetcode-versed--ensure-workspace))
            (with-current-buffer unrelated
              (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
            (kill-buffer plain-in)
            (with-current-buffer plain-src
              (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
            ;; Full owned drafts: unrelated buffer, stale profile, reused statement/results, killed drafts.
            (leetcode-versed--show (leetcode-versed-test--problem-plist "two-sum" "rust"))
            (let ((rust (car (frame-parameter nil 'leetcode-versed-panes)))
                  (input (cadr (frame-parameter nil 'leetcode-versed-panes)))
                  (stmt (nth 2 (frame-parameter nil 'leetcode-versed-panes))))
              (with-current-buffer results
                (leetcode-versed-workspace-mode 1))
              (set-frame-parameter nil 'leetcode-versed-results results)
              (set-frame-parameter nil 'leetcode-versed-panes (list rust input stmt results))
              ;; Unrelated buffer is rejected even while workspace panes are active.
              (with-current-buffer unrelated
                (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
              ;; Active results pane is accepted while live, rejected after quit.
              (with-current-buffer results (leetcode-versed--ensure-workspace))
              (leetcode-versed-quit)
              (with-current-buffer stmt
                (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
              (with-current-buffer results
                (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
              ;; Reattach works for active profile, fails for stale profile (both detached and attached).
              (with-current-buffer rust (leetcode-versed--ensure-workspace))
              (let ((leetcode-versed-profile "other"))
                (with-current-buffer rust
                  (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
                (with-current-buffer input
                  (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
                (with-current-buffer stmt
                  (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
                (set-frame-parameter nil 'leetcode-versed-panes nil)
                (with-current-buffer rust
                  (should-error (leetcode-versed--ensure-workspace) :type 'user-error)))
              ;; Opening another problem reuses statement and detaches results.
              (set-frame-parameter nil 'leetcode-versed-panes (list rust input stmt results))
              (leetcode-versed--show (leetcode-versed-test--problem-plist "contains-duplicate" "python3"))
              (with-current-buffer results
                (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
              ;; Reattaching two-sum drops the reused statement; statement is rejected.
              (with-current-buffer rust (leetcode-versed--ensure-workspace))
              (with-current-buffer stmt
                (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
              ;; Switch language to python3, then kill python3: input rejects, live rust still recovers.
              (leetcode-versed--show (leetcode-versed-test--problem-plist "two-sum" "python3"))
              (let ((py (car (frame-parameter nil 'leetcode-versed-panes))))
                (kill-buffer py)
                (with-current-buffer input
                  (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
                (with-current-buffer stmt
                  (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
                (with-current-buffer rust
                  (leetcode-versed--ensure-workspace))
                (should (equal (frame-parameter nil 'leetcode-versed-language) "rust"))
                (with-current-buffer input
                  (leetcode-versed--ensure-workspace)))
              ;; Killing input rejects solution, statement and results.
              (set-frame-parameter nil 'leetcode-versed-panes (list rust input stmt results))
              (kill-buffer input)
              (with-current-buffer rust
                (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
              (with-current-buffer stmt
                (should-error (leetcode-versed--ensure-workspace) :type 'user-error))
              (with-current-buffer results
                (should-error (leetcode-versed--ensure-workspace) :type 'user-error))))
        (leetcode-versed-quit)
        (dolist (item prior) (set-frame-parameter nil (car item) (cdr item)))
        (dolist (buffer (append (list unrelated plain-src plain-in plain-stmt results)
                                (buffer-list)))
          (when (and (buffer-live-p buffer)
                     (not (memq buffer before))
                     (or (memq buffer (list unrelated plain-src plain-in plain-stmt results))
                         (string-prefix-p "*Versed " (buffer-name buffer))))
            (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-show-and-reattach-restore-attempt-ordering ()
  "Call `leetcode-versed--restore-attempt' after updating workspace frame state."
  (save-window-excursion
    (let* ((leetcode-versed-solution-directory nil)
           (leetcode-versed-profile "local")
           (before (buffer-list))
           (keys '(leetcode-versed-attempt leetcode-versed-progress leetcode-versed-results
                   leetcode-versed-profile leetcode-versed-statement leetcode-versed-language
                   leetcode-versed-slug leetcode-versed-panes leetcode-versed-layout
                   leetcode-versed-request))
           (prior (mapcar (lambda (key) (cons key (frame-parameter nil key))) keys))
           snapshots)
      (unwind-protect
          (cl-letf (((symbol-function 'leetcode-versed--restore-attempt)
                     (lambda ()
                       (push (list :slug (frame-parameter nil 'leetcode-versed-slug)
                                   :language (frame-parameter nil 'leetcode-versed-language)
                                   :profile (frame-parameter nil 'leetcode-versed-profile)
                                   :panes (frame-parameter nil 'leetcode-versed-panes)
                                   :progress (frame-parameter nil 'leetcode-versed-progress)
                                   :attempt (frame-parameter nil 'leetcode-versed-attempt))
                             snapshots))))
            (dolist (key keys) (set-frame-parameter nil key nil))
            (leetcode-versed--show
             (leetcode-versed-test--problem-plist "two-sum" "rust" "local" '(:solved :false :runs 1)))
            (let ((rust (car (frame-parameter nil 'leetcode-versed-panes)))
                  (input (cadr (frame-parameter nil 'leetcode-versed-panes)))
                  (stmt (nth 2 (frame-parameter nil 'leetcode-versed-panes)))
                  (first (car snapshots)))
              (should (= 1 (length snapshots)))
              (should (equal (plist-get first :slug) "two-sum"))
              (should (equal (plist-get first :language) "rust"))
              (should (equal (plist-get first :profile) "local"))
              (should (equal (plist-get first :panes) (list rust input stmt)))
              (should (equal (plist-get first :progress) '(:solved :false :runs 1)))
              ;; Same exercise language switch keeps attempt prior to restore.
              (set-frame-parameter nil 'leetcode-versed-attempt 'two-sum-attempt)
              (leetcode-versed--show
               (leetcode-versed-test--problem-plist "two-sum" "python3" "local" '(:solved :false :runs 2)))
              (should (= 2 (length snapshots)))
              (should (equal (plist-get (car snapshots) :language) "python3"))
              (should (eq (plist-get (car snapshots) :attempt) 'two-sum-attempt))
              ;; Different exercise clears attempt prior to restore.
              (leetcode-versed--show
               (leetcode-versed-test--problem-plist "contains-duplicate" "rust" "local" '(:solved t :runs 3)))
              (should (= 3 (length snapshots)))
              (should (equal (plist-get (car snapshots) :slug) "contains-duplicate"))
              (should (equal (plist-get (car snapshots) :progress) '(:solved t :runs 3)))
              (should-not (plist-get (car snapshots) :attempt))
              ;; Already-attached pane check is a no-op (does not spuriously restore).
              (with-current-buffer (car (frame-parameter nil 'leetcode-versed-panes))
                (leetcode-versed--ensure-workspace))
              (should (= 3 (length snapshots)))
              ;; Reattaching a different exercise clears attempt/progress before restore.
              (set-frame-parameter nil 'leetcode-versed-attempt 'other-attempt)
              (with-current-buffer rust (leetcode-versed--ensure-workspace))
              (should (= 4 (length snapshots)))
              (should (equal (plist-get (car snapshots) :slug) "two-sum"))
              (should (equal (plist-get (car snapshots) :language) "rust"))
              (should (equal (plist-get (car snapshots) :profile) "local"))
              (should (equal (plist-get (car snapshots) :panes) (list rust input)))
              (should-not (plist-get (car snapshots) :attempt))
              (should-not (plist-get (car snapshots) :progress))
              ;; Reattaching same exercise after quit keeps attempt/progress before restore.
              (set-frame-parameter nil 'leetcode-versed-attempt 'two-sum-attempt)
              (set-frame-parameter nil 'leetcode-versed-progress '(:solved :false :runs 4))
              (leetcode-versed-quit)
              (with-current-buffer rust (leetcode-versed--ensure-workspace))
              (should (= 5 (length snapshots)))
              (should (eq (plist-get (car snapshots) :attempt) 'two-sum-attempt))
              (should (equal (plist-get (car snapshots) :progress) '(:solved :false :runs 4)))))
        (leetcode-versed-quit)
        (dolist (item prior) (set-frame-parameter nil (car item) (cdr item)))
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer before))
                     (string-prefix-p "*Versed " (buffer-name buffer)))
            (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-practice-backup-and-restore ()
  "Back up every profile's saved work and validate it before restoring."
  (let* ((root (make-temp-file "versed backup " t))
         (leetcode-versed-database-file (expand-file-name "live.sqlite3" root))
         (leetcode-versed-solution-directory (expand-file-name "my drafts" root))
         (leetcode-versed-profile "local")
         (backup (expand-file-name "copy" root))
         (restore (expand-file-name "recovered data" root))
         (draft (leetcode-versed--solution-file "local" "two-sum" "rs"))
         (note (leetcode-versed--solution-file "Ada" "valid-anagram" "org"))
         (archived (expand-file-name "solutions/profile-local/two-sum.rs" backup))
         (db (expand-file-name "practice.sqlite3" backup)))
    (unwind-protect
        (progn
          (leetcode-versed-stop)
          (leetcode-versed-test--rpc "quest.manual" '(:slug "two-sum" :completed t))
          (with-temp-file draft (insert "fn main() {}\n"))
          (with-temp-file note (insert "Notes · λ\n"))
          (with-temp-file (concat draft "~") (insert "unrelated"))
          (should (equal (leetcode-versed-backup backup) backup))
          (should (file-regular-p archived))
          (should-not (file-exists-p (concat archived "~")))
          (should-error (leetcode-versed-backup backup) :type 'user-error)
          (with-temp-file draft (insert "newer edits\n"))
          (leetcode-versed-test--rpc "quest.manual" (list :slug "two-sum" :completed json-false))
          (let ((new-db (leetcode-versed-restore backup restore)))
            (should (equal new-db (expand-file-name "practice.sqlite3" restore)))
            (should-error (leetcode-versed-restore backup restore) :type 'user-error)
            (should-not (eq t (plist-get (leetcode-versed-test--rpc
                                         "progress.get" '(:slug "two-sum")) :manual)))
            (should (equal (with-temp-buffer (insert-file-contents draft) (buffer-string))
                           "newer edits\n"))
            (leetcode-versed-stop)
            (let ((leetcode-versed-database-file new-db)
                  (leetcode-versed-solution-directory 'auto))
              (should (eq t (plist-get (leetcode-versed-test--rpc
                                        "progress.get" '(:slug "two-sum")) :manual)))
              (dolist (entry '(("local" "two-sum" "rs" "fn main() {}\n")
                               ("Ada" "valid-anagram" "org" "Notes · λ\n")))
                (let ((file (apply #'leetcode-versed--solution-file (seq-take entry 3))))
                  (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                                 (nth 3 entry))))))
            (leetcode-versed-stop))
          ;; Neither damaged contents nor symlinks can publish a restore.
          (let ((bad (expand-file-name "must not exist" root)))
            (with-temp-file archived (insert "changed"))
            (should-error (leetcode-versed-restore backup bad) :type 'user-error)
            (should-not (file-exists-p bad))
            (delete-file archived)
            (make-symbolic-link draft archived)
            (should-error (leetcode-versed-restore backup bad) :type 'user-error)
            (should-not (file-exists-p bad))
            (delete-file archived)
            (with-temp-file archived (insert "fn main() {}\n"))
            (with-temp-file db (insert "damaged"))
            (should-error (leetcode-versed-restore backup bad) :type 'user-error)
            (should-not (file-exists-p bad))))
      (leetcode-versed-stop)
      (delete-directory root t))))

(ert-deftest leetcode-versed-draft-rejects-unrelated-scratch-or-renamed-owner ()
  (let* ((occupied (generate-new-buffer "*Versed unrelated*"))
         (name (generate-new-buffer-name "*Versed original*"))
         (other (generate-new-buffer-name "*Versed other*"))
         owned)
    (unwind-protect
        (progn
          (with-current-buffer occupied (insert "private notes"))
          (should-error (leetcode-versed--draft (buffer-name occupied) "Header" "starter")
                        :type 'user-error)
          (with-current-buffer occupied
            (should-not leetcode-versed-workspace-mode)
            (should (equal (buffer-string) "private notes")))
          (setq owned (leetcode-versed--visit-draft name "first" nil nil))
          (should (eq owned (leetcode-versed--visit-draft name "second" nil nil)))
          (with-current-buffer owned (rename-buffer other))
          (should-error (leetcode-versed--visit-draft other "second" nil nil)
                        :type 'user-error)
          (with-current-buffer owned (should (equal (buffer-string) "first"))))
      (kill-buffer occupied)
      (when (buffer-live-p owned) (kill-buffer owned)))))

(ert-deftest leetcode-versed-draft-rejects-linked-profile-and-solution-paths ()
  (let* ((root (make-temp-file "versed-draft-" t))
         (leetcode-versed-solution-directory root)
         (profile (expand-file-name "profile-local" root))
         (original (expand-file-name "original" root))
         (file (expand-file-name "problem.rs" profile)))
    (unwind-protect
        (progn
          (make-directory original)
          (make-symbolic-link original profile)
          (should-error (leetcode-versed--solution-file "local" "problem" "rs")
                        :type 'user-error)
          (delete-file profile)
          (make-directory profile)
          (make-symbolic-link (expand-file-name "other.rs" original) file)
          (should-error (leetcode-versed--visit-draft "test" "starter" "rust" file)
                        :type 'user-error)
          (should-not (find-buffer-visiting file))
          (delete-file file)
          (make-directory file)
          (should-error (leetcode-versed--visit-draft "test" "starter" "rust" file)
                        :type 'user-error))
      (when-let* ((buffer (find-buffer-visiting file))) (kill-buffer buffer))
      (delete-directory root t))))

(provide 'leetcode-versed-tests)
;;; leetcode-versed-tests.el ends here
