;;; leetcode-versed-review-tests.el --- Review view tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'leetcode-versed)
(require 'leetcode-versed-review)

(defvar evil-state)
(declare-function evil-local-mode "evil-core" (&optional arg))
(declare-function evil-normal-state "evil-states" (&optional arg))
(declare-function evil-insert-state "evil-states" (&optional arg))

(defconst leetcode-versed-review-test--snapshot
  '(:profile "local" :provider "fixture" :today "2026-03-10" :refreshedAt 1773100800
    :xp 2 :solved 2 :totalProblems 5 :streak 3 :longestStreak 5
    :schedule [1 3 7 14]
    :stats (:solved 2 :totalProblems 5 :submissions 5 :acceptedSubmissions 3
            :runs 4 :acceptanceRate 60 :activeDays 3)
    :calendar [(:date "2026-03-04" :accepted 0 :submissions 0 :problems 0)
               (:date "2026-03-05" :accepted 0 :submissions 1 :problems 0)
               (:date "2026-03-06" :accepted 0 :submissions 0 :problems 0)
               (:date "2026-03-07" :accepted 0 :submissions 0 :problems 0)
               (:date "2026-03-08" :accepted 1 :submissions 1 :problems 1)
               (:date "2026-03-09" :accepted 1 :submissions 2 :problems 1)
               (:date "2026-03-10" :accepted 2 :submissions 2 :problems 2)]
    :due [(:id 1 :slug "two-sum" :title "Two Sum" :difficulty "Easy"
           :lastSolvedOn "2026-03-07" :dueOn "2026-03-08" :overdueDays 2
           :intervalDays 1 :step 1)]
    :upcoming [(:id 242 :slug "valid-anagram" :title "Valid Anagram" :difficulty "Easy"
                :lastSolvedOn "2026-03-10" :dueOn "2026-03-13" :dueInDays 3
                :intervalDays 3 :step 2)]
    :weaknesses [(:topic "Stacks" :solved 0 :total 1 :submissions 2 :accepted 0
                  :failed 2 :accuracy 0 :status "weak"
                  :recommended (:id 20 :slug "valid-parentheses"
                                :title "Valid Parentheses" :difficulty "Easy"))
                 (:topic "Arrays" :solved 1 :total 2 :submissions 1 :accepted 1
                  :failed 0 :accuracy 100 :status "improving"
                  :recommended (:id 217 :slug "contains-duplicate"
                                :title "Contains Duplicate" :difficulty "Easy"))]
    :badges [(:id "first-solve" :title "First Solve"
              :description "Earn your first accepted submission"
              :earned t :progress 1 :target 1)
             (:id "streak-7" :title "Week Warrior"
              :description "Maintain a 7-day accepted streak"
              :earned :false :progress 5 :target 7)]
    :boss (:id "boss-2026-03-09" :title "Weekly Boss Gauntlet"
           :startsOn "2026-03-09" :endsOn "2026-03-15"
           :completedStages 1 :totalStages 3 :defeated :false
           :nextSlug "valid-parentheses"
           :stages [(:stage 1 :role "Vanguard" :id 1 :slug "two-sum"
                     :title "Two Sum" :difficulty "Easy" :completed t :everSolved t)
                    (:stage 2 :role "Guardian" :id 20 :slug "valid-parentheses"
                     :title "Valid Parentheses" :difficulty "Easy"
                     :completed :false :everSolved :false)
                    (:stage 3 :role "Boss" :id 49 :slug "group-anagrams"
                     :title "Group Anagrams" :difficulty "Medium"
                     :completed :false :everSolved :false)])))

(defmacro leetcode-versed-review-test--with-view (&rest body)
  "Run BODY in an isolated review session with mocked RPC replies."
  (declare (indent 0))
  `(save-window-excursion
     (let ((initial-buffers (buffer-list))
           (leetcode-versed-profile "local")
           (leetcode-versed-review-schedule '(1 3 7 14))
           (leetcode-versed-solution-directory nil)
           (snapshot (copy-tree leetcode-versed-review-test--snapshot t))
           requests (error-text nil))
       (unwind-protect
           (cl-letf (((symbol-function 'leetcode-versed-rpc-request)
                      (lambda (method params ok fail)
                        (push (cons method params) requests)
                        (cond (error-text (funcall fail error-text))
                              ((equal method "review.get") (funcall ok snapshot))))))
             ,@body)
         (leetcode-versed-quit)
         (dolist (buffer (buffer-list))
           (when (and (not (memq buffer initial-buffers))
                      (string-prefix-p "*Versed " (buffer-name buffer)))
             (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-review-renders-sections-and-passes-schedule ()
  (leetcode-versed-review-test--with-view
    (let ((leetcode-versed-review-schedule '(2 5 10)))
      (leetcode-versed-review)
      (should (equal (car requests) '("review.get" :schedule [2 5 10])))
      (with-current-buffer (window-buffer)
        (should (derived-mode-p 'leetcode-versed-review-mode))
        (should buffer-read-only)
        (dolist (text '("Review & Progress" "2 XP" "2/5 solved"
                        "Streak 3d (best 5d)" "Due reviews" "Two Sum" "2d overdue"
                        "Valid Anagram" "Weekly Boss Gauntlet" "Valid Parentheses"
                        "Group Anagrams" "Recent calendar" "Topic weaknesses"
                        "Stacks" "Local badges" "First Solve" "Week Warrior"))
          (should (string-search text (buffer-string))))))))

(ert-deftest leetcode-versed-review-navigation-jumps-and-quit-layout ()
  (save-window-excursion
    (delete-other-windows)
    (split-window-right)
    (let ((before (mapcar #'window-edges (window-list))))
      (leetcode-versed-review-test--with-view
        (leetcode-versed-review)
        (with-current-buffer (window-buffer)
          ;; Initial selection is the first due review (Two Sum).
          (call-interactively (key-binding (kbd "RET")))
          (should (equal (car requests) '("problem.get" :slug "two-sum" :language "rust")))
          ;; Jump directly to next due review and next boss stage.
          (leetcode-versed-review-start-due)
          (should (equal (car requests) '("problem.get" :slug "two-sum" :language "rust")))
          (leetcode-versed-review-start-boss)
          (should (equal (car requests)
                         '("problem.get" :slug "valid-parentheses" :language "rust")))
          ;; Move through selectable rows and preserve selection across refresh.
          (leetcode-versed-review-next)
          (should (string-search "Valid Anagram" (thing-at-point 'line t)))
          (leetcode-versed-review-refresh)
          (should (string-search "Valid Anagram" (thing-at-point 'line t)))
          (leetcode-versed-review-previous)
          (should (string-search "Two Sum" (thing-at-point 'line t)))
          ;; Jump down to topic weakness recommendation and open it.
          (dotimes (_ 5) (leetcode-versed-review-next))
          (should (string-search "Stacks" (thing-at-point 'line t)))
          (leetcode-versed-review-open)
          (should (equal (car requests)
                         '("problem.get" :slug "valid-parentheses" :language "rust")))
          (leetcode-versed-quit))
        (should (equal before (mapcar #'window-edges (window-list))))))))

(ert-deftest leetcode-versed-review-validates-schedule-and-handles-empty-states ()
  (leetcode-versed-review-test--with-view
    (dolist (bad '(nil (0 3) (-1 3) ("1") (3651)))
      (let ((leetcode-versed-review-schedule bad))
        (should-error (leetcode-versed-review) :type 'user-error)))
    (should-not requests)

    (setf (plist-get snapshot :due) []
          (plist-get (plist-get snapshot :boss) :defeated) t
          (plist-get (plist-get snapshot :boss) :nextSlug) :null)
    (leetcode-versed-review)
    (with-current-buffer (window-buffer)
      (should (string-search "All caught up" (buffer-string)))
      (should (string-search "Boss defeated" (buffer-string)))
      (should-error (leetcode-versed-review-start-due) :type 'user-error)
      ;; Defeated boss falls back to replaying stage 1.
      (leetcode-versed-review-start-boss)
      (should (equal (car requests) '("problem.get" :slug "two-sum" :language "rust"))))))

(ert-deftest leetcode-versed-review-error-retry-and-profile-guard ()
  (leetcode-versed-review-test--with-view
    (setq error-text "Core unavailable")
    (leetcode-versed-review)
    (with-current-buffer (window-buffer)
      (should (string-search "Core unavailable" (buffer-string)))
      (setq error-text nil)
      (leetcode-versed-review-refresh)
      (should-not (string-search "Core unavailable" (buffer-string)))
      (should (string-search "Two Sum" (buffer-string)))
      ;; Error during refresh preserves cached view.
      (setq error-text "Timed out")
      (leetcode-versed-review-refresh)
      (should (string-search "Timed out" (buffer-string)))
      (should (string-search "Two Sum" (buffer-string)))
      ;; Switching profiles guards actions until refreshed.
      (setq leetcode-versed-profile "other")
      (should-error (leetcode-versed-review-open) :type 'user-error)
      (should-error (leetcode-versed-review-start-due) :type 'user-error)
      (should-error (leetcode-versed-review-start-boss) :type 'user-error))))

(ert-deftest leetcode-versed-review-compact-width-and-submission-refresh ()
  (leetcode-versed-review-test--with-view
    (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 54)))
      (leetcode-versed-review)
      (with-current-buffer (window-buffer)
        (dolist (line (split-string (buffer-string) "\n"))
          (should (< (string-width line) 54)))
        (setf (plist-get snapshot :xp) 3
              (plist-get snapshot :solved) 3)
        (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
        (should (string-search "3 XP" (buffer-string)))
        (should (= 2 (length requests)))))))

(ert-deftest leetcode-versed-review-calendar-counts-distinct-problems ()
  (with-temp-buffer
    (leetcode-versed-review--render-calendar
     '(:calendar [(:date "2026-03-08" :accepted 2 :submissions 3 :problems 1)]))
    (should (string-search "03-08  o " (buffer-string)))))

(defmacro leetcode-versed-review-test--with-async-view (&rest body)
  "Run BODY with isolated frame state and manually delivered RPC replies."
  (declare (indent 0))
  `(save-window-excursion
     (let ((buffers (buffer-list))
           (leetcode-versed-profile "local")
           (leetcode-versed-review-schedule '(1 3 7 14))
           (leetcode-versed-solution-directory nil)
           (keys '(leetcode-versed-attempt leetcode-versed-progress
                   leetcode-versed-review leetcode-versed-collections
                   leetcode-versed-board leetcode-versed-home
                   leetcode-versed-browser leetcode-versed-recent
                   leetcode-versed-statement leetcode-versed-results
                   leetcode-versed-layout leetcode-versed-language
                   leetcode-versed-slug leetcode-versed-profile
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
               (leetcode-versed-review)
               (should (equal (caar requests) "review.get"))
               (respond (copy-tree leetcode-versed-review-test--snapshot t))
               (with-current-buffer (window-buffer)
                 ,@body)))
         (dolist (param prior)
           (set-frame-parameter nil (car param) (cdr param)))
         (dolist (buffer (buffer-list))
           (when (and (not (memq buffer buffers))
                      (string-prefix-p "*Versed " (buffer-name buffer)))
             (kill-buffer buffer)))))))

(defun leetcode-versed-review-test--hidden-buffer ()
  "Create a hidden live review buffer seeded with the test snapshot."
  (let ((buf (generate-new-buffer "*Versed Review Hidden*")))
    (with-current-buffer buf
      (leetcode-versed-review-mode)
      (setq leetcode-versed--view-profile "local"
            leetcode-versed-review--data
            (copy-tree leetcode-versed-review-test--snapshot t))
      (leetcode-versed-review--render))
    buf))

(ert-deftest leetcode-versed-review-non-selected-side-window-refresh-after-submission ()
  (save-window-excursion
    (delete-other-windows)
    (leetcode-versed-review-test--with-async-view
      (let* ((review-buf (current-buffer))
             (hidden-buf (leetcode-versed-review-test--hidden-buffer))
             (hidden-before (with-current-buffer hidden-buf (buffer-string)))
             (draft-buf (generate-new-buffer "*Versed draft*"))
             (win-draft (selected-window))
             (win-review (split-window-right))
             (nav-token (gensym "nav-")))
        (set-window-buffer win-draft draft-buf)
        (set-window-buffer win-review review-buf)
        (with-selected-window win-review
          (goto-char (point-min))
          (while (not (equal (get-text-property (point) 'versed-review-id)
                             '(boss . "valid-parentheses")))
            (leetcode-versed-review-next))
          (when (featurep 'evil)
            (evil-local-mode 1)
            (evil-normal-state)))
        (select-window win-draft)
        (with-current-buffer draft-buf
          (insert "fn solve() {}")
          (goto-char 5)
          (when (featurep 'evil)
            (evil-local-mode 1)
            (evil-insert-state)))
        (let ((windows-before (window-list))
              (edges-before (mapcar #'window-edges (window-list))))
          (set-frame-parameter nil 'leetcode-versed-request nav-token)
          (setq requests nil)
          ;; Submission finishes while draft is selected and navigating.
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 1 (length requests)))
          (should (equal "review.get" (caar requests)))
          (should (equal '(:schedule [1 3 7 14]) (cadar requests)))
          ;; Second hook while pending must not spam duplicate requests.
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 1 (length requests)))
          ;; Deliver updated snapshot where Due reviews cleared (shifting lines above Boss).
          (let* ((updated (copy-tree leetcode-versed-review-test--snapshot t))
                 (boss (plist-get updated :boss))
                 (stage2 (aref (plist-get boss :stages) 1)))
            (setf (plist-get updated :xp) 3
                  (plist-get updated :solved) 3
                  (plist-get updated :due) []
                  (plist-get boss :completedStages) 2
                  (plist-get boss :nextSlug) "group-anagrams"
                  (plist-get stage2 :completed) t)
            (respond updated))
          ;; Focus, draft point, Evil states, layout, and active nav-token stay intact.
          (should (eq (selected-window) win-draft))
          (should (eq (window-buffer win-draft) draft-buf))
          (should (= 5 (window-point win-draft)))
          (should (equal windows-before (window-list)))
          (should (equal edges-before (mapcar #'window-edges (window-list))))
          (should (eq nav-token (frame-parameter nil 'leetcode-versed-request)))
          (when (featurep 'evil)
            (should (eq 'insert (buffer-local-value 'evil-state draft-buf)))
            (should (eq 'normal (buffer-local-value 'evil-state review-buf))))
          ;; Non-selected side window updated and preserved row identity across line shifts.
          (with-current-buffer review-buf
            (should (string-search "3 XP" (buffer-string)))
            (should (string-search "All caught up" (buffer-string)))
            (should (equal '(boss . "valid-parentheses")
                           (get-text-property (window-point win-review) 'versed-review-id)))
            (let* ((pt (window-point win-review))
                   (line (save-excursion (goto-char pt) (thing-at-point 'line t))))
              (should (string-search "[x]" line))
              (should (string-search "Valid Parentheses" line))))
          ;; Hidden review buffer was never touched.
          (with-current-buffer hidden-buf
            (should (equal hidden-before (buffer-string)))
            (should-not (string-search "3 XP" (buffer-string)))))))))

(ert-deftest leetcode-versed-review-submission-guards-hidden-stale-and-profile ()
  (save-window-excursion
    (delete-other-windows)
    (leetcode-versed-review-test--with-async-view
      (let* ((review-buf (current-buffer))
             (scratch (get-buffer-create "*scratch*"))
             (initial-text (buffer-string)))
        ;; 1. Hidden buffer is never refreshed or queried on submission.
        (switch-to-buffer scratch)
        (setq requests nil)
        (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
        (should-not requests)
        (should (equal initial-text (with-current-buffer review-buf (buffer-string))))

        ;; 2. Selected review window with active navigation does not trigger refresh.
        (switch-to-buffer review-buf)
        (let ((nav-token (gensym "nav-")))
          (set-frame-parameter nil 'leetcode-versed-request nav-token)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should-not requests)
          (set-frame-parameter nil 'leetcode-versed-request nil))

        ;; 3. Buffer hidden before callback arrives is not mutated.
        (let* ((win-main (selected-window))
               (win-review (split-window-right)))
          (set-window-buffer win-main scratch)
          (set-window-buffer win-review review-buf)
          (select-window win-main)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 1 (length requests)))
          (let ((late-ok (nth 2 (car requests)))
                (updated (copy-tree leetcode-versed-review-test--snapshot t)))
            (setf (plist-get updated :xp) 9)
            (set-window-buffer win-review scratch)
            (funcall late-ok updated)
            (should (eq (selected-window) win-main))
            (should (equal initial-text (with-current-buffer review-buf (buffer-string)))))

          ;; 4. Stale background callback after explicit refresh is ignored.
          (set-window-buffer win-review review-buf)
          (setq requests nil)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (let ((stale-bg-ok (nth 2 (car requests))))
            (with-selected-window win-review
              (leetcode-versed-review-refresh))
            (should (= 2 (length requests)))
            (let ((fresh (copy-tree leetcode-versed-review-test--snapshot t))
                  (stale (copy-tree leetcode-versed-review-test--snapshot t)))
              (setf (plist-get fresh :xp) 10
                    (plist-get stale :xp) 4)
              (funcall (nth 2 (car requests)) fresh)
              (funcall stale-bg-ok stale)
              (with-current-buffer review-buf
                (should (string-search "10 XP" (buffer-string)))
                (should-not (string-search "4 XP" (buffer-string))))))

          ;; 5. Error clears pending so a later submission can refresh.
          (set-window-buffer win-main scratch)
          (set-window-buffer win-review review-buf)
          (select-window win-main)
          (setq requests nil)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 1 (length requests)))
          (fail-with "Transient error")
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 2 (length requests)))
          ;; Mismatched profile in reply is ignored.
          (let ((wrong-profile (copy-tree leetcode-versed-review-test--snapshot t)))
            (setf (plist-get wrong-profile :profile) "someone-else"
                  (plist-get wrong-profile :xp) 77)
            (respond wrong-profile)
            (with-current-buffer review-buf
              (should-not (string-search "77 XP" (buffer-string)))))

          ;; 6. Profile switch during in-flight refresh drops late callback.
          (setq requests nil)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 1 (length requests)))
          (let ((late-ok (nth 2 (car requests)))
                (updated (copy-tree leetcode-versed-review-test--snapshot t)))
            (setf (plist-get updated :xp) 88)
            (setq leetcode-versed-profile "other-profile")
            (funcall late-ok updated)
            (with-current-buffer review-buf
              (should-not (string-search "88 XP" (buffer-string))))))))))

(ert-deftest leetcode-versed-review-toggle-favorite-uses-row-and-profile-guard ()
  (save-window-excursion
    (delete-other-windows)
    (leetcode-versed-review-test--with-async-view
      (require 'leetcode-versed-collections)
      ;; Move to Boss stage 2 ("valid-parentheses") and toggle favorite interactively.
      (goto-char (point-min))
      (while (not (equal (get-text-property (point) 'versed-review-id)
                         '(boss . "valid-parentheses")))
        (leetcode-versed-review-next))
      (let ((review-buf (current-buffer)))
        (setq requests nil)
        (cl-letf (((symbol-function 'read-string)
                   (lambda (&rest _) (ert-fail "Unexpected slug prompt in Review view"))))
          (call-interactively #'leetcode-versed-toggle-favorite))
        (should (= 1 (length requests)))
        (should (equal (caar requests) "collections.update"))
        (should (equal (cadar requests)
                       '(:action "toggle_favorite" :slug "valid-parentheses")))
        (should (eq (window-buffer) review-buf))
        (should (equal '(boss . "valid-parentheses")
                       (get-text-property (point) 'versed-review-id)))
        ;; Switching profile blocks toggling favorite from a stale Review view.
        (setq leetcode-versed-profile "other-profile")
        (should-error (call-interactively #'leetcode-versed-toggle-favorite)
                      :type 'user-error)
        (should (= 1 (length requests)))))))

(provide 'leetcode-versed-review-tests)
;;; leetcode-versed-review-tests.el ends here
