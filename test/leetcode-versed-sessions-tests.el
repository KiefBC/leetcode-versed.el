;;; leetcode-versed-sessions-tests.el --- Interview and contest view tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'json)
(require 'leetcode-versed-sessions)

(defconst leetcode-versed-sessions-test--available
  [(:id 1 :slug "two-sum" :title "Two Sum" :difficulty "Easy" :points 3)
   (:id 217 :slug "contains-duplicate" :title "Contains Duplicate" :difficulty "Easy" :points 3)
   (:id 242 :slug "valid-anagram" :title "Valid Anagram" :difficulty "Easy" :points 3)
   (:id 20 :slug "valid-parentheses" :title "Valid Parentheses" :difficulty "Easy" :points 3)
   (:id 49 :slug "group-anagrams" :title "Group Anagrams" :difficulty "Medium" :points 4)])

(defconst leetcode-versed-sessions-test--active-snapshot
  `(:profile "ui-test" :provider "fixture" :localOnly t :officialRatingAffected :false
    :contestUrl "https://leetcode.com/contest/" :refreshedAt 1767146400
    :availableProblems ,leetcode-versed-sessions-test--available
    :active (:id 7 :kind "contest" :title "Weekly Contest 400"
             :contestTitle "Weekly Contest 400" :replayOfId :null
             :provider "fixture" :localOnly t :officialRatingAffected :false
             :state "active" :startedAt 1767146000 :endsAt 1767149600
             :finishedAt :null :durationSeconds 3600 :elapsedSeconds 400
             :remainingSeconds 3200 :endedEarly :false
             :score (:localOnly t :officialRatingAffected :false
                     :solvedCount 1 :totalProblems 2 :points 3 :maxPoints 7
                     :wrongAttempts 1 :penaltySeconds 300 :finishTimeSeconds 420
                     :submissions 2 :pendingSubmissions 0)
             :problems [(:position 1 :id 1 :slug "two-sum" :title "Two Sum"
                         :difficulty "Easy" :points 3 :earnedPoints 3 :solved t
                         :solvedAt 1767146120 :solveElapsedSeconds 120
                         :wrongAttempts 1 :penaltySeconds 300 :submissions 2
                         :pendingSubmissions 0)
                        (:position 2 :id 49 :slug "group-anagrams" :title "Group Anagrams"
                         :difficulty "Medium" :points 4 :earnedPoints 0 :solved :false
                         :solvedAt :null :solveElapsedSeconds :null
                         :wrongAttempts 0 :penaltySeconds 0 :submissions 0
                         :pendingSubmissions 0)])
    :history [(:id 3 :kind "interview" :title "Warmup Mock"
               :contestTitle :null :replayOfId :null
               :provider "fixture" :localOnly t :officialRatingAffected :false
               :state "finished" :startedAt 1767140000 :endsAt 1767142700
               :finishedAt 1767141200 :durationSeconds 2700 :elapsedSeconds 1200
               :remainingSeconds 0 :endedEarly t
               :score (:localOnly t :officialRatingAffected :false
                       :solvedCount 1 :totalProblems 1 :points 3 :maxPoints 3
                       :wrongAttempts 0 :penaltySeconds 0 :finishTimeSeconds 600
                       :submissions 1 :pendingSubmissions 0)
               :problems [(:position 1 :id 20 :slug "valid-parentheses"
                           :title "Valid Parentheses" :difficulty "Easy"
                           :points 3 :earnedPoints 3 :solved t
                           :solvedAt 1767140600 :solveElapsedSeconds 600
                           :wrongAttempts 0 :penaltySeconds 0 :submissions 1
                           :pendingSubmissions 0)])]))

(defconst leetcode-versed-sessions-test--idle-snapshot
  `(:profile "ui-test" :provider "fixture" :localOnly t :officialRatingAffected :false
    :contestUrl "https://leetcode.com/contest/" :refreshedAt 1767149700
    :availableProblems ,leetcode-versed-sessions-test--available
    :active :null
    :history ,(plist-get leetcode-versed-sessions-test--active-snapshot :history)))

(defmacro leetcode-versed-sessions-test--with-view (initial-snapshot &rest body)
  "Run BODY in an isolated sessions view seeded with INITIAL-SNAPSHOT."
  (declare (indent 1))
  `(save-window-excursion
     (let ((buffers (buffer-list))
           (leetcode-versed-profile "ui-test")
           (leetcode-versed-solution-directory nil)
           (keys '(leetcode-versed-attempt leetcode-versed-progress leetcode-versed-sessions
                   leetcode-versed-statement leetcode-versed-results leetcode-versed-layout
                   leetcode-versed-language leetcode-versed-slug leetcode-versed-profile
                   leetcode-versed-request leetcode-versed-panes))
           requests prior)
       (dolist (key keys)
         (push (cons key (frame-parameter nil key)) prior)
         (set-frame-parameter nil key nil))
       (unwind-protect
           (cl-letf (((symbol-function 'leetcode-versed-rpc-request)
                      (lambda (method params ok fail)
                        (push (list method params ok fail) requests))))
             (cl-flet ((respond (data) (funcall (nth 2 (car requests)) data))
                       (fail-with (msg) (funcall (nth 3 (car requests)) msg)))
               (leetcode-versed-sessions)
               (should (equal (caar requests) "sessions.get"))
               (respond ,initial-snapshot)
               (with-current-buffer (window-buffer)
                 ,@body)))
         (dolist (param prior)
           (set-frame-parameter nil (car param) (cdr param)))
         (dolist (buffer (buffer-list))
           (when (and (not (memq buffer buffers))
                      (string-prefix-p "*Versed " (buffer-name buffer)))
             (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-sessions-renders-active-countdown-and-jumps-to-exercise ()
  (save-window-excursion
    (delete-other-windows)
    (split-window-right)
    (let ((before (mapcar #'window-edges (window-list)))
          opened-url)
      (cl-letf (((symbol-function 'browse-url) (lambda (url) (setq opened-url url))))
        (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--active-snapshot
          (should (derived-mode-p 'leetcode-versed-sessions-mode))
          (should buffer-read-only)
          ;; Never auto-opens official URLs or auto-submits.
          (should-not opened-url)
          (dolist (text '("Offline fixtures only"
                          "Local virtual scores only"
                          "Official LeetCode ratings are never affected"
                          "C-c C-s checks the local suite"
                          "C-c C-y copies code"
                          "Weekly Contest 400"
                          "Remaining 53:20"
                          "Duration 1h"
                          "Local score 3/7 pts (1/2 solved)"
                          "Two Sum"
                          "Group Anagrams"
                          "Warmup Mock"
                          "Finished early"))
            (should (string-search text (buffer-string))))
          (should-not (string-search "Manual submit" (buffer-string)))
          ;; First selectable row is Q1 Two Sum; move to Q2 Group Anagrams and open it.
          (should (eq (key-binding (kbd "RET")) #'leetcode-versed-sessions-open))
          (leetcode-versed-sessions-next)
          (leetcode-versed-sessions-open)
          (should (equal (caar requests) "problem.get"))
          (should (equal (cadar requests) '(:slug "group-anagrams" :language "rust")))
          ;; Moving to history row and pressing RET jumps to its exercise.
          (leetcode-versed-sessions-next)
          (leetcode-versed-sessions-open)
          (should (equal (caar requests) "problem.get"))
          (should (equal (cadar requests) '(:slug "valid-parentheses" :language "rust")))
          ;; Quitting restores the original frame layout.
          (leetcode-versed-quit)
          (should (equal before (mapcar #'window-edges (window-list)))))))))

(ert-deftest leetcode-versed-sessions-tracking-only-offers-copy-without-checks ()
  (let ((leetcode-versed-tracking-only t))
    (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--idle-snapshot
      (should (string-search "Tracking only" (buffer-string)))
      (should (string-search "C-c C-y copies code" (buffer-string)))
      (should-not (string-search "C-c C-s" (buffer-string)))
      (should-not (string-search "local suite checks" (buffer-string))))))

(ert-deftest leetcode-versed-sessions-archived-score-does-not-invent-points ()
  (let ((summary (leetcode-versed-sessions--score-summary
                  '(:solvedCount 1 :totalProblems 2 :points :null :maxPoints :null))))
    (should (string-search "1/2 solved" summary))
    (should (string-search "points unavailable" summary))
    (should-not (string-search "0/0 pts" summary))))

(ert-deftest leetcode-versed-sessions-start-contest-interview-replay-and-finish ()
  (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--idle-snapshot
    (should (string-search "No active session" (buffer-string)))
    (should (string-search "Only local suite checks started during the session count" (buffer-string)))
    (should-not (string-search "submissions" (buffer-string)))
    (should (eq (key-binding (kbd "w")) #'leetcode-versed-sessions-open-official-contest))
    ;; Start a timed mock interview.
    (leetcode-versed-sessions-start-interview '("two-sum" "valid-parentheses") 45 "Backend Screen")
    (should (equal (caar requests) "sessions.start"))
    (let ((params (cadar requests)))
      (should (equal (plist-get params :kind) "interview"))
      (should (equal (plist-get params :problems) ["two-sum" "valid-parentheses"]))
      (should (equal (plist-get params :durationSeconds) 2700))
      (should (equal (plist-get params :title) "Backend Screen"))
      (should (string-search "[\"two-sum\",\"valid-parentheses\"]" (json-encode params))))
    (respond leetcode-versed-sessions-test--idle-snapshot)

    ;; Start a virtual contest with a user-entered past contest title.
    (leetcode-versed-sessions-start-contest '("two-sum" "group-anagrams") 90 "Weekly Contest 400")
    (should (equal (caar requests) "sessions.start"))
    (let ((params (cadar requests)))
      (should (equal (plist-get params :kind) "contest"))
      (should (equal (plist-get params :contestTitle) "Weekly Contest 400"))
      (should (equal (plist-get params :durationSeconds) 5400))
      (should (equal (plist-get params :problems) ["two-sum" "group-anagrams"])))
    (respond leetcode-versed-sessions-test--idle-snapshot)

    ;; Replay a past local session from profile history.
    (leetcode-versed-sessions-replay 3 30)
    (should (equal (caar requests) "sessions.start"))
    (should (equal (cadar requests) '(:replaySessionId 3 :durationSeconds 1800)))
    (respond leetcode-versed-sessions-test--active-snapshot)

    ;; Early finish requires confirmation; declining sends no RPC.
    (let ((before-count (length requests)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
        (leetcode-versed-sessions-finish))
      (should (= (length requests) before-count)))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (leetcode-versed-sessions-finish))
    (should (equal (caar requests) "sessions.finish"))
    (should (equal (cadar requests) '(:sessionId 7)))
    (respond leetcode-versed-sessions-test--idle-snapshot)
    (should (string-search "No active session" (buffer-string)))
    (should-error (leetcode-versed-sessions-finish) :type 'user-error)))

(ert-deftest leetcode-versed-sessions-official-contest-link-is-explicit-only ()
  (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--idle-snapshot
    (let (opened)
      (cl-letf (((symbol-function 'browse-url) (lambda (url) (setq opened url)))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
        (leetcode-versed-sessions-open-official-contest)
        (should-not opened))
      (cl-letf (((symbol-function 'browse-url) (lambda (url) (setq opened url)))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (leetcode-versed-sessions-open-official-contest)
        (should (equal opened "https://leetcode.com/contest/"))))))

(ert-deftest leetcode-versed-sessions-profile-isolation-errors-and-submission-refresh ()
  (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--active-snapshot
    ;; Background submission result refreshes a visible sessions buffer.
    (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
    (should (equal (caar requests) "sessions.get"))
    (respond leetcode-versed-sessions-test--active-snapshot)

    ;; Refresh error shows an error notice while keeping cached data.
    (leetcode-versed-sessions-refresh)
    (fail-with "Core temporarily unavailable")
    (should (string-search "Core temporarily unavailable" (buffer-string)))
    (should (string-search "Weekly Contest 400" (buffer-string)))

    ;; Switching profiles blocks acting on stale session rows.
    (setq leetcode-versed-profile "other-profile")
    (should-error (leetcode-versed-sessions-open) :type 'user-error)
    (should-error (leetcode-versed-sessions-finish) :type 'user-error)
    (should-error (leetcode-versed-sessions-replay 3) :type 'user-error)))

(ert-deftest leetcode-versed-sessions-countdown-timer-ticks-and-cleans-up ()
  (let ((fake-now 1000.0))
    (cl-letf (((symbol-function 'float-time) (lambda (&rest _) fake-now)))
      (leetcode-versed-sessions-test--with-view
          (let ((snap (copy-tree leetcode-versed-sessions-test--active-snapshot t)))
            (setf (plist-get (plist-get snap :active) :remainingSeconds) 2)
            snap)
        (should (timerp leetcode-versed-sessions--timer))
        (should (string-search "Remaining 00:02" (buffer-string)))
        (setq fake-now 1001.0)
        (leetcode-versed-sessions--tick (current-buffer))
        (should (string-search "Remaining 00:01" (buffer-string)))
        (should (= (length requests) 1))
        ;; Hitting zero cancels timer and triggers one refresh.
        (setq fake-now 1002.0)
        (leetcode-versed-sessions--tick (current-buffer))
        (should-not leetcode-versed-sessions--timer)
        (should (= (length requests) 2))
        (should (equal (caar requests) "sessions.get"))
        (respond leetcode-versed-sessions-test--idle-snapshot)
        (should-not leetcode-versed-sessions--timer)))))

(ert-deftest leetcode-versed-sessions-expiry-after-stop-never-restarts-core ()
  (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--active-snapshot
    (should (timerp leetcode-versed-sessions--timer))
    (leetcode-versed-stop)
    (setq leetcode-versed-sessions--received-at (- (float-time) 4000))
    (leetcode-versed-sessions--tick (current-buffer))
    (should-not leetcode-versed-sessions--timer)
    (should (= 1 (length requests)))))

(ert-deftest leetcode-versed-sessions-hidden-clock-stops-at-expiry ()
  (let ((fake-now 1000.0))
    (cl-letf (((symbol-function 'float-time) (lambda (&rest _) fake-now)))
      (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--active-snapshot
        (let ((buffer (current-buffer)))
          (switch-to-buffer (get-buffer-create "*scratch*"))
          (setq fake-now 9999.0)
          (leetcode-versed-sessions--tick buffer)
          (should-not (buffer-local-value 'leetcode-versed-sessions--timer buffer))
          (should (= 1 (length requests))))))))

(ert-deftest leetcode-versed-sessions-expiry-preserves-split-and-navigation ()
  (dolist (request '(nil in-flight))
    (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--active-snapshot
      (delete-other-windows)
      (let* ((sessions (current-buffer))
             (draft (generate-new-buffer "*Versed split draft*"))
             (panes (list draft))
             (sidebar (split-window-right))
             (original (selected-window)))
        (set-window-buffer sidebar sessions)
        (switch-to-buffer draft)
        (set-frame-parameter nil 'leetcode-versed-panes panes)
        (set-frame-parameter nil 'leetcode-versed-request request)
        (with-current-buffer sessions
          (setq leetcode-versed-sessions--received-at (- (float-time) 4000)))
        (leetcode-versed-sessions--tick sessions)
        (should (= 2 (length requests)))
        (should (equal "sessions.get" (caar requests)))
        (respond leetcode-versed-sessions-test--idle-snapshot)
        (should (eq request (frame-parameter nil 'leetcode-versed-request)))
        (should (eq original (selected-window)))
        (should (eq (window-buffer) draft))
        (should (eq (window-buffer sidebar) sessions))
        (should (eq panes (frame-parameter nil 'leetcode-versed-panes)))
        (with-current-buffer sessions
          (should (string-search "No active session" (buffer-string)))
          (should-not leetcode-versed-sessions--timer))))))

(ert-deftest leetcode-versed-sessions-expiry-failure-is-recoverable ()
  (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--active-snapshot
    (setq leetcode-versed-sessions--received-at (- (float-time) 4000))
    (leetcode-versed-sessions--tick (current-buffer))
    (fail-with "Core unavailable")
    (should (string-search "Core unavailable" (buffer-string)))
    (should-not (string-search "refreshing" (buffer-string)))
    (should-not leetcode-versed-sessions--timer)
    (leetcode-versed-sessions-refresh)
    (respond leetcode-versed-sessions-test--idle-snapshot)
    (should-not (string-search "Core unavailable" (buffer-string)))))

(ert-deftest leetcode-versed-sessions-draft-survives-notes-and-stops-on-finish ()
  (leetcode-versed-sessions-test--with-view leetcode-versed-sessions-test--active-snapshot
    (let* ((draft (generate-new-buffer "*Versed hidden draft*"))
           (end (+ 600 (floor (float-time)))))
      (leetcode-versed--draft-time draft end "Rust")
      (with-current-buffer draft
        (should (timerp leetcode-versed--draft-timer))
        (should (string-search "remaining" header-line-format)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (leetcode-versed-sessions-finish))
      (respond leetcode-versed-sessions-test--idle-snapshot)
      (with-current-buffer draft
        (should-not leetcode-versed--draft-timer)
        (should (equal "Rust" header-line-format))))))

(provide 'leetcode-versed-sessions-tests)
;;; leetcode-versed-sessions-tests.el ends here
