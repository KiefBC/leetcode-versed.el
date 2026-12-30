;;; leetcode-versed-quest-tests.el --- Quest board tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'leetcode-versed-quest)

(defconst leetcode-versed-quest-test--snapshot
  '(:profile "ui-test" :title "Practice" :totalLevels 2 :completedLevels 0
    :totalProblems 2 :completedProblems 0 :xp 0
    :levels [(:id "a" :title "Arrays" :completedProblems 0 :totalProblems 1
              :state "available" :unmet []
              :problems [(:slug "two-sum" :title "Two Sum" :id 1 :difficulty "Easy"
                          :solved :false :manual :false)])
             (:id "b" :title "Stacks" :completedProblems 0 :totalProblems 1
              :state "locked" :unmet ["Arrays"]
              :problems [(:slug "valid-parentheses" :title "Valid Parentheses"
                          :sourceUrl "https://leetcode.com/problems/valid-parentheses/?envId=demo"
                          :id 20 :difficulty "Easy" :solved :false :manual :false)])]))

(defun leetcode-versed-quest-test--problem (slug)
  "Return a workspace response for SLUG in the current profile."
  (list :profile leetcode-versed-profile :slug slug :title slug :language "rust"
        :id 1 :difficulty "Easy" :starterCode "todo!()" :description "Exercise"
        :testInput "example" :expectedOutput "answer" :progress '(:solved :false)))

(defmacro leetcode-versed-quest-test--with-board (&rest body)
  "Run BODY with isolated frame state and manually delivered RPC replies."
  (declare (indent 0))
  `(save-window-excursion
     (let ((buffers (buffer-list))
           (leetcode-versed-profile "ui-test")
           (leetcode-versed-execution-mode 'trusted-local)
           (leetcode-versed-solution-directory nil)
           (keys '(leetcode-versed-attempt leetcode-versed-progress leetcode-versed-board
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
                        (push (list method params ok fail) requests)))
                     ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
             (cl-flet ((respond (data) (funcall (nth 2 (car requests)) data)))
               (leetcode-versed-quests)
               (should (equal (caar requests) "quest.get"))
               (respond leetcode-versed-quest-test--snapshot)
               (with-current-buffer (window-buffer)
                 ,@body)))
         (dolist (param prior)
           (set-frame-parameter nil (car param) (cdr param)))
         (dolist (buffer (buffer-list))
           (when (and (not (memq buffer buffers))
                      (string-prefix-p "*Versed " (buffer-name buffer)))
             (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-quest-source-guards-stale-or-untrusted-links ()
  (leetcode-versed-quest-test--with-board
    (let (opened)
      (dolist (link '("https://leetcode.com/problems/two-sum/?code=demo"
                      "https://leetcode.com/problems/binary-search/"
                      "https://leetcode.com/problems/two-sum/solutions/"))
        (cl-letf (((symbol-function 'browse-url) (lambda (url) (push url opened)))
                  ((symbol-function 'leetcode-versed-quest--problem)
                   (lambda () (list :slug "two-sum" :sourceUrl link))))
          (should-error (leetcode-versed-quest-source) :type 'user-error)))
      (should-not opened))))

(ert-deftest leetcode-versed-quest-navigation-and-layout ()
  (save-window-excursion
    (delete-other-windows)
    (split-window-right)
    (let ((before (mapcar #'window-edges (window-list))))
      (leetcode-versed-quest-test--with-board
        (should (derived-mode-p 'leetcode-versed-quest-mode))
        (should buffer-read-only)
        (should (string-search "Available now" (buffer-string)))
        (should (string-search "Locked · Needs Arrays" (buffer-string)))
        (should (eq (key-binding (kbd "RET")) #'leetcode-versed-quest-open))
        (leetcode-versed-quest-next)
        (let (url)
          (cl-letf (((symbol-function 'browse-url) (lambda (link) (setq url link))))
            (leetcode-versed-quest-source))
          (should (equal url "https://leetcode.com/problems/valid-parentheses/?envId=demo")))
        (leetcode-versed-quests)
        (respond leetcode-versed-quest-test--snapshot)
        (should (equal "valid-parentheses" (plist-get (leetcode-versed-quest--problem) :slug)))
        (leetcode-versed-quest-previous)
        (should (equal "two-sum" (plist-get (leetcode-versed-quest--problem) :slug)))
        (leetcode-versed-quest-next)
        (leetcode-versed-quest-open)
        (should (equal (cadar requests) '(:slug "valid-parentheses" :language "rust")))
        (respond (leetcode-versed-quest-test--problem "valid-parentheses"))
        (with-current-buffer (window-buffer)
          (should (eq (key-binding (kbd "C-c C-b")) #'leetcode-versed-quests))
          (leetcode-versed-switch-language)
          (should (equal (cadar requests) '(:slug "valid-parentheses" :language "python3")))
          (leetcode-versed-quests))
        ;; Neither a late language response nor a refresh after q can reopen it.
        (funcall (nth 2 (cadr requests)) (leetcode-versed-quest-test--problem "two-sum"))
        (should (equal (frame-parameter nil 'leetcode-versed-slug) "valid-parentheses"))
        (leetcode-versed-quit)
        (respond leetcode-versed-quest-test--snapshot)
        (should (equal before (mapcar #'window-edges (window-list))))))))

(ert-deftest leetcode-versed-quest-manual-is-reversible-and-distinct ()
  (leetcode-versed-quest-test--with-board
    (let* ((snapshot (copy-tree leetcode-versed-quest-test--snapshot t))
           (problem (aref (plist-get (aref (plist-get snapshot :levels) 0) :problems) 0)))
      (leetcode-versed-quest-toggle-manual)
      (should (equal (caar requests) "quest.manual"))
      (should (equal (cadar requests) '(:slug "two-sum" :completed t)))
      (setf (plist-get problem :manual) t)
      (respond snapshot)
      (should (string-search "[m]" (buffer-string)))
      (leetcode-versed-quest-toggle-manual)
      (should (equal (json-encode (plist-get (cadar requests) :completed)) "false"))
      (setf (plist-get problem :manual) :false
            (plist-get problem :solved) t)
      (respond snapshot)
      (should (string-search "[x]" (buffer-string)))
      (should-error (leetcode-versed-quest-toggle-manual) :type 'user-error))))

(ert-deftest leetcode-versed-quest-import-keeps-board-on-error ()
  (leetcode-versed-quest-test--with-board
    (let ((file (make-temp-file "versed-" nil ".json" "{\"levels\":[],\"sourceUrls\":{}}"))
          (before (buffer-string)))
      (unwind-protect
          (progn
            (leetcode-versed-quest-import file)
            (should (equal (caar requests) "quest.import"))
            (let ((catalog (plist-get (cadar requests) :catalog)))
              (should (equal (gethash "levels" catalog) []))
              (should (hash-table-p (gethash "sourceUrls" catalog))))
            (funcall (nth 3 (car requests)) "Invalid campaign")
            (should (string-search "Invalid campaign" (buffer-string)))
            (should (string-search "Press g to retry" (buffer-string)))
            (should (string-suffix-p before (buffer-string)))
            (leetcode-versed-quests)
            (respond leetcode-versed-quest-test--snapshot)
            (should (equal (buffer-string) before))
            (with-temp-file file (insert "[] extra"))
            (should-error (leetcode-versed-quest-import file) :type 'user-error)
            (should (= (length requests) 3))
            (leetcode-versed-quest-reset)
            (should (equal (caar requests) "quest.reset")))
        (delete-file file)))))

(ert-deftest leetcode-versed-quest-stale-verdict-and-profile ()
  (leetcode-versed-quest-test--with-board
    (let ((board (current-buffer)))
      (leetcode-versed-quest-open)
      (respond (leetcode-versed-quest-test--problem "two-sum"))
      (let ((draft (window-buffer)))
        (with-current-buffer draft
          (insert "my work")
          (leetcode-versed-submit))
        (let ((start (car requests)))
          (leetcode-versed-quests)
          (respond leetcode-versed-quest-test--snapshot)
          (with-current-buffer board
            (leetcode-versed-quest-next)
            (leetcode-versed-quest-open))
          (respond (leetcode-versed-quest-test--problem "valid-parentheses"))
          (funcall (nth 2 start) (list :attemptId (plist-get (cadr start) :attemptId)
                                      :state "finished" :verdict "accepted" :progress '(:solved t)))
          (should (eq :false (plist-get (frame-parameter nil 'leetcode-versed-progress) :solved)))
          (with-current-buffer (window-buffer)
            (should-error (leetcode-versed-status) :type 'user-error))
          (with-current-buffer draft
            (should-error (leetcode-versed-submit) :type 'user-error)))
        (setq leetcode-versed-profile "another")
        (with-current-buffer (window-buffer)
          (should-error (leetcode-versed-submit) :type 'user-error))
        (with-current-buffer board
          (should-error (leetcode-versed-quest-toggle-manual) :type 'user-error))
        (leetcode-versed "rust" "two-sum")
        (respond (leetcode-versed-quest-test--problem "two-sum"))
        (should-not (eq (window-buffer) draft))
        (should (equal "todo!()" (with-current-buffer (window-buffer) (buffer-string))))
        (should (string-search "my work" (with-current-buffer draft (buffer-string))))))))

(ert-deftest leetcode-versed-quest-poll-stays-in-originating-profile ()
  (leetcode-versed-quest-test--with-board
    (leetcode-versed-quest-open)
    (respond (leetcode-versed-quest-test--problem "two-sum"))
    (with-current-buffer (window-buffer)
      (let (poll)
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_time _repeat fn &rest args)
                     (setq poll (lambda () (apply fn args)))
                     nil)))
          (leetcode-versed-submit)
          (respond (list :attemptId (plist-get (cadar requests) :attemptId) :state "pending")))
        (setq leetcode-versed-profile "another")
        (funcall poll)
        (should (equal (mapcar #'car requests) '("attempt.start" "problem.get" "quest.get")))
        (should-not (leetcode-versed--attempt-deadline
                     (frame-parameter nil 'leetcode-versed-attempt)))))))

(ert-deftest leetcode-versed-quest-background-refresh-respects-navigation ()
  (leetcode-versed-quest-test--with-board
    (leetcode-versed-quest-next)
    (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
    (should (equal (mapcar #'car requests) '("quest.get" "quest.get")))
    (let ((refresh (nth 2 (car requests))))
      (leetcode-versed-quest-open)
      (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
      (should (equal (caar requests) "problem.get"))
      (respond (leetcode-versed-quest-test--problem "valid-parentheses"))
      (funcall refresh leetcode-versed-quest-test--snapshot)
      (should (equal (buffer-name (window-buffer)) "*Versed ui-test:valid-parentheses.rs*")))))

(ert-deftest leetcode-versed-quest-old-profile-cannot-favorite-or-refresh ()
  (leetcode-versed-quest-test--with-board
    (setq leetcode-versed-profile "second")
    (should-error (call-interactively #'leetcode-versed-toggle-favorite) :type 'user-error)
    (leetcode-versed-quest--after-submission '(:verdict "accepted"))
    (should (= 1 (length requests)))))

(ert-deftest leetcode-versed-quest-first-launch-error-and-retry-with-real-core ()
  (let* ((core (expand-file-name "core/target/debug/leetcode-versed-core"
                                 (or (getenv "LEETCODE_VERSED_ROOT") default-directory)))
         (buffers (buffer-list))
         (leetcode-versed-profile "local")
         (leetcode-versed-database-file nil)
         (leetcode-versed-solution-directory nil)
         (leetcode-versed-executable "/nonexistent/leetcode-versed-core-missing")
         (exec-path (list temporary-file-directory))
         (keys '(leetcode-versed-attempt leetcode-versed-progress leetcode-versed-board
                 leetcode-versed-statement leetcode-versed-results leetcode-versed-layout
                 leetcode-versed-language leetcode-versed-slug leetcode-versed-profile
                 leetcode-versed-request leetcode-versed-panes))
         prior)
    (skip-unless (file-executable-p core))
    (dolist (key keys)
      (push (cons key (frame-parameter nil key)) prior)
      (set-frame-parameter nil key nil))
    (save-window-excursion
      (unwind-protect
          (progn
            (leetcode-versed-stop)
            (leetcode-versed-quests)
            ;; First launch with no core opens the Quests buffer with visible error & g retry.
            (with-current-buffer (window-buffer)
              (should (derived-mode-p 'leetcode-versed-quest-mode))
              (should (string-search "Cannot find" (buffer-string)))
              (should (eq (key-binding (kbd "g")) #'leetcode-versed-quests))
              ;; Fix executable and retry with g against the real core (in-memory DB).
              (setq leetcode-versed-executable core)
              (call-interactively (key-binding (kbd "g")))
              (let ((deadline (+ (float-time) 5.0)))
                (while (and (< (float-time) deadline)
                            (not (string-search "Available now" (buffer-string))))
                  (accept-process-output nil 0.05)))
              (should-not (string-search "Cannot find" (buffer-string)))
              (should (string-search "Available now" (buffer-string)))))
        (leetcode-versed-stop)
        (leetcode-versed-quit)
        (dolist (param prior)
          (set-frame-parameter nil (car param) (cdr param)))
        (dolist (buffer (buffer-list))
          (when (and (not (memq buffer buffers))
                     (string-prefix-p "*Versed " (buffer-name buffer)))
            (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-quest-rpc-error-keeps-board-and-retries-with-g ()
  (leetcode-versed-quest-test--with-board
    (leetcode-versed-quest-next)
    (should (equal "valid-parentheses" (plist-get (leetcode-versed-quest--problem) :slug)))
    (leetcode-versed-quests)
    (funcall (nth 3 (car requests)) "Core unavailable")
    (should (string-search "Core unavailable" (buffer-string)))
    (should (string-search "Press g to retry" (buffer-string)))
    (should (string-search "Valid Parentheses" (buffer-string)))
    (should (equal "valid-parentheses" (plist-get (leetcode-versed-quest--problem) :slug)))
    ;; Retry with g clears the error and keeps selection.
    (call-interactively (key-binding (kbd "g")))
    (respond leetcode-versed-quest-test--snapshot)
    (should-not (string-search "Core unavailable" (buffer-string)))
    (should (equal "valid-parentheses" (plist-get (leetcode-versed-quest--problem) :slug)))
    ;; Failed manual/reset RPCs also surface visible errors retryable with g.
    (leetcode-versed-quest-toggle-manual)
    (funcall (nth 3 (car requests)) "Manual update failed")
    (should (string-search "Manual update failed" (buffer-string)))
    (should (string-search "Valid Parentheses" (buffer-string)))
    (call-interactively (key-binding (kbd "g")))
    (respond leetcode-versed-quest-test--snapshot)
    (should-not (string-search "Manual update failed" (buffer-string)))))

(ert-deftest leetcode-versed-quest-non-selected-pane-refresh-after-judging ()
  (save-window-excursion
    (delete-other-windows)
    (leetcode-versed-quest-test--with-board
      (let* ((board (current-buffer))
             (draft (get-buffer-create "*Versed draft*"))
             (win-draft (selected-window))
             (win-board (split-window-right))
             (nav-token (gensym "nav-")))
        (set-window-buffer win-draft draft)
        (set-window-buffer win-board board)
        (with-selected-window win-board
          (leetcode-versed-quest-next)
          (should (equal "valid-parentheses"
                         (plist-get (leetcode-versed-quest--problem) :slug))))
        (select-window win-draft)
        (with-current-buffer draft
          (insert "fn main() {}")
          (goto-char 5))
        (set-frame-parameter nil 'leetcode-versed-request nav-token)
        (setq requests nil)
        ;; Submission finishes while draft is selected and navigating.
        (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
        (should (= 1 (length requests)))
        (should (equal "quest.get" (caar requests)))
        ;; Second hook while pending does not spam duplicate requests.
        (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
        (should (= 1 (length requests)))
        (let* ((updated (copy-tree leetcode-versed-quest-test--snapshot t))
               (level0 (aref (plist-get updated :levels) 0))
               (level1 (aref (plist-get updated :levels) 1)))
          (setf (plist-get (aref (plist-get level0 :problems) 0) :solved) t
                (plist-get level0 :state) "completed"
                (plist-get level0 :completedProblems) 1
                (plist-get level1 :state) "available"
                (plist-get level1 :unmet) [])
          (respond updated))
        ;; Focus, draft point, and active navigation token are untouched.
        (should (eq (selected-window) win-draft))
        (should (eq (window-buffer win-draft) draft))
        (should (= 5 (window-point win-draft)))
        (should (eq nav-token (frame-parameter nil 'leetcode-versed-request)))
        ;; Non-selected quest board updated and kept its selected row.
        (with-current-buffer board
          (should (string-search "[x]" (buffer-string)))
          (should-not (string-search "Locked · Needs Arrays" (buffer-string)))
          (should (equal "valid-parentheses"
                         (plist-get (get-text-property (window-point win-board)
                                                       'leetcode-versed-problem)
                                    :slug))))))))

(provide 'leetcode-versed-quest-tests)
;;; leetcode-versed-quest-tests.el ends here
