;;; leetcode-versed-dashboard-tests.el --- Dashboard and drafts -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'leetcode-versed)
(require 'leetcode-versed-dashboard)

(defconst leetcode-versed-test--snapshot
  '(:profile "local" :provider "fixture" :refreshedAt 1767146400 :xp 1
    :resume (:slug "two-sum" :title "Two Sum" :language "golang")
    :daily (:slug "two-sum" :title "Two Sum" :date "2025-12-30" :completed :false)
    :recent [(:attemptId "sample" :operation "submit" :language "rust"
              :verdict "accepted" :state "finished" :updatedAt 1767146400
              :slug "valid-anagram" :title "Valid Anagram")]
    :problems [(:id 1 :slug "two-sum" :title "Two Sum" :difficulty "Easy" :solved :false :manual :false)
               (:id 242 :slug "valid-anagram" :title "Valid Anagram" :difficulty "Easy" :solved t :manual :false)]
    :quest (:completedProblems 0 :totalProblems 2 :completedLevels 0 :totalLevels 2
            :title "Foundations"
            :levels [(:id "start" :title "Arrays" :state "available"
                      :problems [(:id 1 :slug "two-sum" :title "Two Sum" :solved :false :manual :false)])
                     (:id "end" :title "Map" :state "locked"
                      :problems [(:id 242 :slug "valid-anagram" :title "Valid Anagram" :solved t :manual :false)])])))

(defmacro leetcode-versed-test--with-dashboard (&rest body)
  "Evaluate BODY in a fresh navigation session with controlled replies."
  (declare (indent 0))
  `(save-window-excursion
     (let ((before (buffer-list))
           (leetcode-versed-profile "local")
           (leetcode-versed-solution-directory nil)
           (snapshot leetcode-versed-test--snapshot)
           requests (error-text nil))
       (unwind-protect
           (cl-letf (((symbol-function 'leetcode-versed-rpc-request)
                      (lambda (method params ok fail)
                        (push (cons method params) requests)
                        (cond (error-text (funcall fail error-text))
                              ((equal method "dashboard.get") (funcall ok snapshot))))))
             ,@body)
         (leetcode-versed-quit)
         (dolist (buffer (buffer-list))
           (when (and (not (memq buffer before)) (string-prefix-p "*Versed " (buffer-name buffer)))
             (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-dashboard-sections-and-resume ()
  (leetcode-versed-test--with-dashboard
    (leetcode-versed)
    (should (equal (caar requests) "dashboard.get"))
    (with-current-buffer (window-buffer)
      (should (derived-mode-p 'leetcode-versed-dashboard-mode))
      (should buffer-read-only)
      (dolist (title '("Resume" "Available now" "Daily" "Problems" "Quests" "Recent attempts"
                       "Offline" "Updated" "2025-12-30" "Valid Anagram"))
        (should (string-search title (buffer-string))))
      (call-interactively (key-binding (kbd "RET")))
      (should (equal (car requests) '("problem.get" :slug "two-sum" :language "golang"))))))

(ert-deftest leetcode-versed-archived-resume-opens-catalog-and-keeps-history ()
  (leetcode-versed-test--with-dashboard
    (setq snapshot (copy-tree snapshot t))
    (let ((entry (aref (plist-get snapshot :recent) 0)))
      (setf (plist-get snapshot :resume)
            '(:id 900 :slug "old" :archived t :title "old (archived)" :language "rust")
            (aref (plist-get snapshot :recent) 0)
            (append '(:archived t :title "old (archived)" :slug "old") entry)))
    (leetcode-versed)
    (with-current-buffer (window-buffer)
      (should (string-search "archived" (buffer-string)))
      (call-interactively (key-binding (kbd "RET"))))
    (should (eq (buffer-local-value 'major-mode (window-buffer)) 'leetcode-versed-problems-mode))
    (leetcode-versed-resume)
    (should (eq (buffer-local-value 'major-mode (window-buffer)) 'leetcode-versed-problems-mode))
    (leetcode-versed-history)
    (with-current-buffer (window-buffer)
      (should (string-search "old (archived)" (buffer-string)))
      (should-error (leetcode-versed-browse-open) :type 'user-error))
    (should-not (assoc "problem.get" requests))))

(ert-deftest leetcode-versed-dashboard-browser-refresh-and-filters ()
  (leetcode-versed-test--with-dashboard
    (delete-other-windows)
    (leetcode-versed-problems)
    (with-current-buffer (window-buffer)
      (should (derived-mode-p 'leetcode-versed-problems-mode))
      (split-window-right)
      (let ((windows (window-list)))
        (leetcode-versed-browse-next)
        (should (string-search "Valid Anagram" (thing-at-point 'line t)))
        (leetcode-versed-browse-refresh)
        (should (equal windows (window-list)))
        (should (string-search "Valid Anagram" (thing-at-point 'line t)))
        (leetcode-versed-browse-search "242")
        (leetcode-versed-browse-refresh)
        (should (string-search "Valid Anagram" (buffer-string)))
        (should-not (string-search "Two Sum" (buffer-string)))
        (leetcode-versed-browse-cycle-status)
        (should (string-search "No matches" (buffer-string)))
        (leetcode-versed-browse-clear)
        (should (string-search "Two Sum" (buffer-string)))
        (leetcode-versed-problems "start")
        (should (string-search "Arrays" (buffer-string)))
        (should-not (string-search "Valid Anagram" (buffer-string)))
        (setq error-text "Core unavailable")
        (leetcode-versed-browse-refresh)
        (should (string-search "Core unavailable" (buffer-string)))
        (should (string-search "Two Sum" (buffer-string)))
        (should (equal windows (window-list)))))))

(ert-deftest leetcode-versed-dashboard-history-and-direct-lookup ()
  (leetcode-versed-test--with-dashboard
    (leetcode-versed-history)
    (with-current-buffer (window-buffer)
      (should (string-search "Accepted" (buffer-string)))
      (leetcode-versed-browse-open)
      (should (equal (car requests) '("problem.get" :slug "valid-anagram" :language "rust"))))
    (setq requests nil)
    (leetcode-versed-open "https://leetcode.com/problems/two-sum/?envId=test" "rust")
    (should (equal requests '(("problem.get" :slug "https://leetcode.com/problems/two-sum/?envId=test" :language "rust"))))
    (leetcode-versed-daily)
    (should (equal (plist-get (cdar requests) :slug) "two-sum"))))

(ert-deftest leetcode-versed-dashboard-empty-and-error-retry ()
  (leetcode-versed-test--with-dashboard
    (setq snapshot (copy-tree snapshot t))
    (setf (plist-get snapshot :recent) []
          (plist-get snapshot :resume) :null)
    (setq error-text "Core unavailable")
    (leetcode-versed)
    (with-current-buffer (window-buffer)
      (should (string-search "Core unavailable" (buffer-string)))
      (setq error-text nil)
      (leetcode-versed-browse-refresh)
      (should (string-search "No attempts" (buffer-string)))
      (should-not (string-search "Core unavailable" (buffer-string)))
      (leetcode-versed-browse-open)
      (should (eq (buffer-local-value 'major-mode (window-buffer)) 'leetcode-versed-problems-mode)))))

(ert-deftest leetcode-versed-dashboard-tracking-only-offers-manual-paste ()
  (let ((leetcode-versed-tracking-only t))
    (leetcode-versed-test--with-dashboard
      (setq snapshot (copy-tree snapshot t))
      (setf (plist-get snapshot :recent) [])
      (leetcode-versed)
      (with-current-buffer (window-buffer)
        (should (string-search "Open draft" (buffer-string)))
        (should (string-search "C-c C-y" (buffer-string)))
        (should-not (string-search "Check local suite" (buffer-string)))
        (should-not (string-search "C-c C-t" (buffer-string)))))))

(ert-deftest leetcode-versed-dashboard-solution-files ()
  (let* ((dir (make-temp-file "versed-drafts" t))
         (leetcode-versed-solution-directory dir)
         (file (expand-file-name "profile-local/two-sum.go" dir))
         (problem '(:id 1 :slug "two-sum" :profile "local" :language "golang" :title "Two Sum"
                    :difficulty "Easy" :description "Exercise" :testInput "[]" :expectedOutput "[]"
                    :starterCode "panic(\"TODO\")" :progress (:solved :false)))
         (before (buffer-list)))
    (unwind-protect
        (save-window-excursion
          (make-directory (file-name-directory file) t)
          (with-temp-file file (insert "// saved"))
          (leetcode-versed--show problem)
          (with-current-buffer (window-buffer)
            (should (equal (file-truename buffer-file-name) (file-truename file)))
            (should (equal "// saved" (buffer-string)))
            (goto-char (point-max))
            (insert " draft"))
          (leetcode-versed--show problem)
          (should (equal "// saved draft" (with-current-buffer (window-buffer) (buffer-string))))
          (should (equal "// saved" (with-temp-buffer (insert-file-contents file) (buffer-string))))
          (should-error (leetcode-versed--show (plist-put (copy-sequence problem) :starterCode nil))
                        :type 'user-error))
      (leetcode-versed-quit)
      (dolist (buffer (buffer-list))
        (when (and (not (memq buffer before))
                   (or (string-prefix-p "*Versed " (buffer-name buffer))
                       (equal (buffer-local-value 'buffer-file-name buffer) file)))
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)))
      (delete-file file)
      (delete-directory (file-name-directory file))
      (delete-directory dir))))

(ert-deftest leetcode-versed-dashboard-compact-width ()
  (leetcode-versed-test--with-dashboard
    (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 54)))
      (leetcode-versed)
      (with-current-buffer (window-buffer)
        (dolist (line (split-string (buffer-string) "\n"))
          (should (< (string-width line) 54)))))))

(ert-deftest leetcode-versed-dashboard-refresh-after-judging ()
  (leetcode-versed-test--with-dashboard
    (leetcode-versed)
    (with-current-buffer (window-buffer)
      (leetcode-versed-browse-next)
      (setq snapshot (copy-tree snapshot t))
      (setf (plist-get (plist-get snapshot :daily) :completed) t)
      (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
      (should (string-search "Completed" (thing-at-point 'line t)))
      (should (equal 2 (length requests))))))

(ert-deftest leetcode-versed-dashboard-practice-commands ()
  (leetcode-versed-test--with-dashboard
    (leetcode-versed)
    (with-current-buffer (window-buffer)
      (dolist (binding '(("L" . leetcode-versed-collections)
                         ("R" . leetcode-versed-review)
                         ("T" . leetcode-versed-sessions)
                         ("B" . leetcode-versed-learning)))
        (should (eq (key-binding (kbd (car binding))) (cdr binding)))
        (should (commandp (cdr binding)))))))

(ert-deftest leetcode-versed-daily-row-preserves-date-until-refresh ()
  (leetcode-versed-test--with-dashboard
    (leetcode-versed)
    (with-current-buffer (window-buffer)
      (leetcode-versed-browse-next)
      (setq snapshot (copy-tree snapshot t))
      (setf (plist-get snapshot :daily)
            '(:slug "valid-anagram" :title "Valid Anagram" :date "2025-12-31"))
      (leetcode-versed-browse-open)
      (should (string-search "2025-12-30" (thing-at-point 'line t)))
      (should (equal (plist-get (cdar requests) :slug) "two-sum"))
      (leetcode-versed-daily)
      (should (equal (plist-get (cdar requests) :slug) "valid-anagram")))))

(ert-deftest leetcode-versed-favorite-does-not-use-another-players-view ()
  (leetcode-versed-test--with-dashboard
    (leetcode-versed-problems)
    (with-current-buffer (window-buffer)
      (setq leetcode-versed-profile "other")
      (should-error (leetcode-versed-toggle-favorite) :type 'user-error)
      (should (= 1 (length requests))))))

(ert-deftest leetcode-versed-problems-clear-manual-outside-campaign-and-keeps-accepted ()
  (save-window-excursion
    (let* ((before (buffer-list))
           (leetcode-versed-profile "local")
           (leetcode-versed-solution-directory nil)
           (snapshot
            '(:profile "local" :provider "fixture" :refreshedAt 1767146400 :xp 1
              :resume :null
              :daily (:slug "two-sum" :title "Two Sum" :date "2025-12-30" :completed :false)
              :recent []
              :problems [(:id 1 :slug "two-sum" :title "Two Sum" :difficulty "Easy"
                          :solved :false :manual :false)
                         (:id 217 :slug "contains-duplicate" :title "Contains Duplicate"
                          :difficulty "Easy" :solved :false :manual t)
                         (:id 242 :slug "valid-anagram" :title "Valid Anagram"
                          :difficulty "Easy" :solved t :manual t)]
              :quest (:profile "local" :completedProblems 0 :totalProblems 1
                      :completedLevels 0 :totalLevels 1 :title "Foundations"
                      :levels [(:id "start" :title "Arrays" :state "available"
                                :problems [(:id 1 :slug "two-sum" :title "Two Sum"
                                            :solved :false :manual :false)])])))
           (quest-reply (plist-get snapshot :quest))
           requests (confirm t))
      (unwind-protect
          (cl-letf (((symbol-function 'leetcode-versed-rpc-request)
                     (lambda (method params ok _fail)
                       (push (list method params ok) requests)
                       (pcase method
                         ("dashboard.get" (funcall ok snapshot))
                         ("quest.manual" (funcall ok quest-reply)))))
                    ((symbol-function 'y-or-n-p) (lambda (&rest _) confirm)))
            (leetcode-versed-problems)
            (with-current-buffer (window-buffer)
              (should (eq (key-binding (kbd "m")) #'leetcode-versed-browse-clear-manual))
              (should (string-search "m Clear manual" (buffer-string)))
              ;; Row with both accepted credit and manual mark still exposes Manual.
              (should (string-match-p "\\[x\\].*Valid Anagram.*Manual" (buffer-string)))
              ;; Clear-only: refuses problem without manual mark.
              (should (equal "two-sum" (get-text-property (point) 'versed-id)))
              (should-error (leetcode-versed-browse-clear-manual) :type 'user-error)
              (should (= 1 (length requests)))
              ;; Move to outside-campaign manual-only problem.
              (leetcode-versed-browse-next)
              (should (equal "contains-duplicate" (get-text-property (point) 'versed-id)))
              ;; Declining confirmation sends no RPC.
              (setq confirm nil)
              (leetcode-versed-browse-clear-manual)
              (should (= 1 (length requests)))
              ;; Confirming clears outside-campaign manual mark and refreshes in place.
              (setq confirm t)
              (setq snapshot (copy-tree snapshot t))
              (setf (plist-get (aref (plist-get snapshot :problems) 1) :manual) :false)
              (leetcode-versed-browse-clear-manual)
              (should (equal (mapcar #'car (seq-take requests 2))
                             '("dashboard.get" "quest.manual")))
              (should (equal (cadr (nth 1 requests))
                             (list :slug "contains-duplicate" :completed json-false)))
              (should (equal (json-encode (plist-get (cadr (nth 1 requests)) :completed))
                             "false"))
              (should (equal "contains-duplicate" (get-text-property (point) 'versed-id)))
              (should (string-search "[ ]" (thing-at-point 'line t)))
              (should-not (string-search "Manual" (thing-at-point 'line t)))
              ;; Clearing manual mark on an accepted problem keeps [x] accepted credit.
              (leetcode-versed-browse-next)
              (should (equal "valid-anagram" (get-text-property (point) 'versed-id)))
              (setq snapshot (copy-tree snapshot t))
              (setf (plist-get (aref (plist-get snapshot :problems) 2) :manual) :false)
              (leetcode-versed-browse-clear-manual)
              (should (equal (cadr (nth 1 requests))
                             (list :slug "valid-anagram" :completed json-false)))
              (should (equal "valid-anagram" (get-text-property (point) 'versed-id)))
              (should (string-search "[x]" (thing-at-point 'line t)))
              (should-not (string-search "Manual" (thing-at-point 'line t)))
              ;; Now that manual mark is gone, clear-only rejects it.
              (should-error (leetcode-versed-browse-clear-manual) :type 'user-error)
              ;; Profile change blocks action before prompting or calling RPC.
              (let ((count (length requests)))
                (setq leetcode-versed-profile "other")
                (should-error (leetcode-versed-browse-clear-manual) :type 'user-error)
                (should (= count (length requests))))))
        (leetcode-versed-quit)
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer before))
                     (string-prefix-p "*Versed " (buffer-name buffer)))
            (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-problems-clear-manual-does-not-hijack-navigation ()
  (save-window-excursion
    (let* ((before (buffer-list))
           (leetcode-versed-profile "local")
           (leetcode-versed-solution-directory nil)
           (snapshot
            '(:profile "local" :provider "fixture" :refreshedAt 1767146400 :xp 0
              :resume :null
              :daily (:slug "two-sum" :title "Two Sum" :date "2025-12-30" :completed :false)
              :recent []
              :problems [(:id 217 :slug "contains-duplicate" :title "Contains Duplicate"
                          :difficulty "Easy" :solved :false :manual t)]
              :quest (:profile "local" :completedProblems 0 :totalProblems 0
                      :completedLevels 0 :totalLevels 0 :title "Foundations" :levels [])))
           requests)
      (unwind-protect
          (cl-letf (((symbol-function 'leetcode-versed-rpc-request)
                     (lambda (method params ok fail)
                       (push (list method params ok fail) requests)))
                    ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (leetcode-versed-problems)
            (funcall (nth 2 (car requests)) snapshot)
            (let ((problems-buf (window-buffer)))
              (with-current-buffer problems-buf
                (leetcode-versed-browse-clear-manual))
              (should (equal (caar requests) "quest.manual"))
              (let ((manual-ok (nth 2 (car requests)))
                    (other (get-buffer-create "*Versed Nav Target*"))
                    (nav-token (gensym "nav-")))
                (set-frame-parameter nil 'leetcode-versed-request nav-token)
                (switch-to-buffer other)
                (funcall manual-ok (plist-get snapshot :quest))
                (should (equal (caar requests) "dashboard.get"))
                (should (eq nav-token (frame-parameter nil 'leetcode-versed-request)))
                (let ((updated (copy-tree snapshot t)))
                  (setf (plist-get (aref (plist-get updated :problems) 0) :manual) :false)
                  (funcall (nth 2 (car requests)) updated))
                ;; Navigation and selected window were never hijacked.
                (should (eq (window-buffer) other))
                (should (eq nav-token (frame-parameter nil 'leetcode-versed-request)))
                (with-current-buffer problems-buf
                  (should-not (string-search "[m]" (buffer-string)))
                  (should (string-search "[ ]" (buffer-string)))))))
        (leetcode-versed-quit)
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer before))
                     (string-prefix-p "*Versed " (buffer-name buffer)))
            (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-dashboard-non-selected-pane-refresh-after-judging ()
  (save-window-excursion
    (delete-other-windows)
    (let* ((before (buffer-list))
           (leetcode-versed-profile "local")
           (leetcode-versed-solution-directory nil)
           (snapshot (copy-tree leetcode-versed-test--snapshot t))
           requests)
      (unwind-protect
          (cl-letf (((symbol-function 'leetcode-versed-rpc-request)
                     (lambda (method params ok fail)
                       (push (list method params ok fail) requests))))
            (leetcode-versed-dashboard)
            (funcall (nth 2 (car requests)) snapshot)
            (let ((dash-buf (window-buffer)))
              (with-current-buffer dash-buf
                (leetcode-versed-browse-next)
                (should (eq 'daily (get-text-property (point) 'versed-id))))
              (leetcode-versed-problems)
              (funcall (nth 2 (car requests)) snapshot)
              (let* ((prob-buf (window-buffer))
                     (draft-buf (get-buffer-create "*Versed draft*"))
                     (win-draft (selected-window))
                     (win-prob (split-window-right))
                     (win-dash (split-window win-prob nil 'below))
                     (nav-token (gensym "nav-")))
                (set-window-buffer win-draft draft-buf)
                (set-window-buffer win-prob prob-buf)
                (set-window-buffer win-dash dash-buf)
                (with-selected-window win-prob
                  (leetcode-versed-browse-next)
                  (should (equal "valid-anagram" (get-text-property (point) 'versed-id))))
                (with-selected-window win-dash
                  (should (eq 'daily (get-text-property (point) 'versed-id))))
                (select-window win-draft)
                (with-current-buffer draft-buf
                  (insert "fn solve() {}")
                  (goto-char 4))
                (set-frame-parameter nil 'leetcode-versed-request nav-token)
                (setq requests nil)
                ;; Judging finishes while draft is selected and navigating.
                (run-hook-with-args 'leetcode-versed-submission-result-hook
                                    '(:verdict "accepted"))
                ;; One shared dashboard.get for both visible non-selected panes.
                (should (= 1 (length requests)))
                (should (equal "dashboard.get" (caar requests)))
                ;; Duplicate hook while pending does not spam another request.
                (run-hook-with-args 'leetcode-versed-submission-result-hook
                                    '(:verdict "accepted"))
                (should (= 1 (length requests)))
                (let ((updated (copy-tree snapshot t)))
                  (setf (plist-get (plist-get updated :daily) :completed) t
                        (plist-get (aref (plist-get updated :problems) 0) :solved) t)
                  (funcall (nth 2 (car requests)) updated))
                ;; Focus, draft point, and active navigation token are untouched.
                (should (eq (selected-window) win-draft))
                (should (eq (window-buffer win-draft) draft-buf))
                (should (= 4 (window-point win-draft)))
                (should (eq nav-token (frame-parameter nil 'leetcode-versed-request)))
                ;; Both non-selected panes updated and kept their selected rows.
                (with-current-buffer dash-buf
                  (let* ((pt (window-point win-dash))
                         (end (or (next-single-property-change pt 'versed-id) (point-max))))
                    (should (eq 'daily (get-text-property pt 'versed-id)))
                    (should (string-search "Completed" (buffer-substring-no-properties pt end)))))
                (with-current-buffer prob-buf
                  (should (equal "valid-anagram"
                                 (get-text-property (window-point win-prob) 'versed-id)))
                  (should-not (string-search "[ ]" (buffer-string)))))))
        (leetcode-versed-quit)
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer before))
                     (string-prefix-p "*Versed " (buffer-name buffer)))
            (kill-buffer buffer)))))))

(provide 'leetcode-versed-dashboard-tests)
;;; leetcode-versed-dashboard-tests.el ends here
