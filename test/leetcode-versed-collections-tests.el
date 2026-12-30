;;; leetcode-versed-collections-tests.el --- Collections view tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'leetcode-versed)
(require 'leetcode-versed-collections)
(require 'leetcode-versed-dashboard)

(defvar evil-state)
(declare-function evil-local-mode "evil-core" (&optional arg))
(declare-function evil-normal-state "evil-states" (&optional arg))
(declare-function evil-insert-state "evil-states" (&optional arg))

(defconst leetcode-versed-collections-test--snapshot
  '(:profile "ui-test"
    :collections
    [(:id "favorites" :kind "favorites" :title "Favorites" :solved 1 :total 1
      :problems [(:slug "two-sum" :id 1 :title "Two Sum" :solved t :manual :false)])
     (:id "list-1" :kind "list" :title "Warmup" :solved 1 :total 2
      :problems [(:slug "two-sum" :id 1 :title "Two Sum" :solved t :manual :false)
                 (:slug "contains-duplicate" :id 217 :title "Contains Duplicate"
                  :solved :false :manual t)])
     (:id "list-2" :kind "list" :title "Empty Set" :solved 0 :total 0
      :problems [])
     (:id "study-foundations" :kind "study" :title "Foundations Track" :solved 1 :total 4
      :problems [(:slug "two-sum" :id 1 :title "Two Sum" :solved t :manual :false)
                 (:slug "contains-duplicate" :id 217 :title "Contains Duplicate"
                  :solved :false :manual t)
                 (:slug "valid-anagram" :id 242 :title "Valid Anagram"
                  :solved :false :manual :false)
                 (:slug "valid-parentheses" :id 20 :title "Valid Parentheses"
                  :solved :false :manual :false)])
     (:id "company-unofficial-screening" :kind "company"
      :title "Backend Screening (Unofficial)" :solved 1 :total 2
      :problems [(:slug "two-sum" :id 1 :title "Two Sum" :solved t :manual :false)
                 (:slug "group-anagrams" :id 49 :title "Group Anagrams"
                  :solved :false :manual :false)])]))

(defmacro leetcode-versed-collections-test--with-view (&rest body)
  "Run BODY with isolated frame state and controlled RPC delivery."
  (declare (indent 0))
  `(save-window-excursion
     (let ((buffers (buffer-list))
           (leetcode-versed-profile "ui-test")
           (leetcode-versed-solution-directory nil)
           (keys '(leetcode-versed-attempt leetcode-versed-progress
                   leetcode-versed-collections leetcode-versed-board
                   leetcode-versed-home leetcode-versed-browser leetcode-versed-recent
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
             (cl-flet ((respond (data) (funcall (nth 2 (car requests)) data))
                       (fail-with (msg) (funcall (nth 3 (car requests)) msg)))
               (leetcode-versed-collections)
               (should (equal (caar requests) "collections.get"))
               (respond leetcode-versed-collections-test--snapshot)
               (with-current-buffer (window-buffer)
                 ,@body)))
         (dolist (param prior)
           (set-frame-parameter nil (car param) (cdr param)))
         (dolist (buffer (buffer-list))
           (when (and (not (memq buffer buffers))
                      (string-prefix-p "*Versed " (buffer-name buffer)))
             (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-collections-render-navigation-and-quit ()
  (save-window-excursion
    (delete-other-windows)
    (split-window-right)
    (let ((before (mapcar #'window-edges (window-list))))
      (leetcode-versed-collections-test--with-view
        (should (derived-mode-p 'leetcode-versed-collections-mode))
        (should buffer-read-only)
        (dolist (text '("Collections" "Favorites" "My Lists" "Warmup"
                        "Study Plans (Local)" "Foundations Track"
                        "Company Practice Sets (Unofficial)"
                        "not official LeetCode tags"
                        "Backend Screening (Unofficial)"
                        "[x]" "[m]" "Manual" "Empty list"))
          (should (string-search text (buffer-string))))
        ;; First row is Favorites heading; RET steps to its first problem, RET opens it.
        (should (equal (get-text-property (point) 'versed-row-id)
                       '(collection "favorites")))
        (leetcode-versed-collections-open)
        (should (equal (get-text-property (point) 'versed-row-id)
                       '(problem "favorites" "two-sum")))
        (leetcode-versed-collections-open)
        (should (equal (caar requests) "problem.get"))
        (should (equal (cadar requests) '(:slug "two-sum" :language "rust")))
        ;; Navigate forward/backward and verify quit restores original splits.
        (leetcode-versed-collections-next)
        (should (equal (get-text-property (point) 'versed-row-id)
                       '(collection "list-1")))
        (leetcode-versed-collections-previous)
        (should (equal (get-text-property (point) 'versed-row-id)
                       '(problem "favorites" "two-sum")))
        (leetcode-versed-quit)
        (should (equal before (mapcar #'window-edges (window-list))))))))

(ert-deftest leetcode-versed-collections-list-management-and-completing-read ()
  (leetcode-versed-collections-test--with-view
    ;; Create list trims whitespace and rejects empty input.
    (should-error (leetcode-versed-collections-create-list "   ") :type 'user-error)
    (leetcode-versed-collections-create-list "  Interview Prep  ")
    (should (equal (caar requests) "collections.update"))
    (should (equal (cadar requests) '(:action "create_list" :title "Interview Prep")))
    (respond leetcode-versed-collections-test--snapshot)

    ;; Move to list-1 header to test rename, add via completing-read, remove, delete.
    (goto-char (point-min))
    (while (not (equal (get-text-property (point) 'versed-row-id) '(collection "list-1")))
      (leetcode-versed-collections-next))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Core Drills")))
      (call-interactively #'leetcode-versed-collections-rename-list))
    (should (equal (cadar requests)
                   '(:action "rename_list" :id "list-1" :title "Core Drills")))
    (respond leetcode-versed-collections-test--snapshot)

    ;; Add problem via completing-read picks exact slug from snapshot problems.
    (let (seen-choices)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt choices &rest _)
                   (setq seen-choices choices)
                   (caar (seq-filter (lambda (pair) (equal (cdr pair) "group-anagrams"))
                                     choices)))))
        (call-interactively #'leetcode-versed-collections-add-problem))
      (should (assoc "49. Group Anagrams (group-anagrams)" seen-choices))
      (should (equal (cadar requests)
                     '(:action "add_problem" :id "list-1" :slug "group-anagrams"))))
    (respond leetcode-versed-collections-test--snapshot)

    ;; Move onto contains-duplicate inside list-1 and remove it.
    (leetcode-versed-collections-next)
    (leetcode-versed-collections-next)
    (should (equal (get-text-property (point) 'versed-row-id)
                   '(problem "list-1" "contains-duplicate")))
    (call-interactively #'leetcode-versed-collections-remove-problem)
    (should (equal (cadar requests)
                   '(:action "remove_problem" :id "list-1" :slug "contains-duplicate")))
    (respond leetcode-versed-collections-test--snapshot)

    ;; Delete list-1.
    (call-interactively #'leetcode-versed-collections-delete-list)
    (should (equal (cadar requests) '(:action "delete_list" :id "list-1")))
    (respond leetcode-versed-collections-test--snapshot)))

(ert-deftest leetcode-versed-collections-guards-builtins-empty-and-profile ()
  (leetcode-versed-collections-test--with-view
    ;; On Favorites header: d tells user to use f.
    (should-error (call-interactively #'leetcode-versed-collections-remove-problem)
                  :type 'user-error)
    ;; On empty list header: RET gives helpful message.
    (while (not (equal (get-text-property (point) 'versed-row-id) '(collection "list-2")))
      (leetcode-versed-collections-next))
    (should-error (leetcode-versed-collections-open) :type 'user-error)
    ;; On built-in study plan: d refuses modification.
    (leetcode-versed-collections-next)
    (should (equal (get-text-property (point) 'versed-row-id)
                   '(collection "study-foundations")))
    (should-error (call-interactively #'leetcode-versed-collections-remove-problem)
                  :type 'user-error)
    ;; Load error preserves cached content and shows retry guidance.
    (leetcode-versed-collections-refresh)
    (fail-with "Core unavailable")
    (should (string-search "Core unavailable" (buffer-string)))
    (should (string-search "Warmup" (buffer-string)))
    ;; Profile switch blocks stale edits until refreshed.
    (setq leetcode-versed-profile "other-profile")
    (should-error (leetcode-versed-collections-create-list "Blocked") :type 'user-error)
    (should-error (leetcode-versed-toggle-favorite "two-sum") :type 'user-error)))

(ert-deftest leetcode-versed-toggle-favorite-from-collections-problems-and-workspace ()
  (leetcode-versed-collections-test--with-view
    ;; 1. Explicit slug call from Collections view.
    (let (messages)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (leetcode-versed-toggle-favorite "valid-anagram")
        (should (equal (caar requests) "collections.update"))
        (should (equal (cadar requests)
                       '(:action "toggle_favorite" :slug "valid-anagram")))
        (let* ((updated (copy-tree leetcode-versed-collections-test--snapshot t))
               (favs (aref (plist-get updated :collections) 0)))
          (setf (plist-get favs :total) 2
                (plist-get favs :problems)
                [(:slug "two-sum" :id 1 :title "Two Sum" :solved t :manual :false)
                 (:slug "valid-anagram" :id 242 :title "Valid Anagram"
                  :solved :false :manual :false)])
          (respond updated))
        (should (string-search "Added Valid Anagram to Favorites" (car messages)))))

    ;; 2. Interactive call from a Problems buffer uses row's slug without stealing focus.
    (let ((problems-buf (generate-new-buffer "*Versed Problems Test*"))
          (collections-buf (window-buffer)))
      (unwind-protect
          (progn
            (switch-to-buffer problems-buf)
            (let ((start (point)))
              (insert "  [ ]  242  Valid Anagram\n")
              (add-text-properties start (point)
                                   '(versed-action (:slug "valid-anagram" :id 242))))
            (goto-char (point-min))
            (call-interactively #'leetcode-versed-toggle-favorite)
            (should (equal (cadar requests)
                           '(:action "toggle_favorite" :slug "valid-anagram")))
            (respond leetcode-versed-collections-test--snapshot)
            (should (eq (window-buffer) problems-buf)))
        (switch-to-buffer collections-buf)
        (kill-buffer problems-buf)))

    ;; 3. Interactive call from an active workspace buffer uses frame slug without stealing focus.
    (let ((ws-buf (generate-new-buffer "*Versed ui-test:group-anagrams.rs*")))
      (unwind-protect
          (progn
            (set-frame-parameter nil 'leetcode-versed-panes (list ws-buf))
            (set-frame-parameter nil 'leetcode-versed-slug "group-anagrams")
            (set-frame-parameter nil 'leetcode-versed-profile "ui-test")
            (switch-to-buffer ws-buf)
            (call-interactively #'leetcode-versed-toggle-favorite)
            (should (equal (cadar requests)
                           '(:action "toggle_favorite" :slug "group-anagrams")))
            (respond leetcode-versed-collections-test--snapshot)
            (should (eq (window-buffer) ws-buf)))
        (set-frame-parameter nil 'leetcode-versed-panes nil)
        (kill-buffer ws-buf)))))

(ert-deftest leetcode-versed-collections-background-refresh-after-submission ()
  (leetcode-versed-collections-test--with-view
    (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
    (should (equal (mapcar #'car requests) '("collections.get" "collections.get")))
    (respond leetcode-versed-collections-test--snapshot)
    (should (derived-mode-p 'leetcode-versed-collections-mode))))

(ert-deftest leetcode-versed-collections-compact-width ()
  (leetcode-versed-collections-test--with-view
    (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 58)))
      (leetcode-versed-collections-refresh)
      (respond leetcode-versed-collections-test--snapshot)
      (dolist (line (split-string (buffer-string) "\n"))
        (should (<= (string-width line) 58))))))

(ert-deftest leetcode-versed-collections-favorite-preserves-navigation ()
  (leetcode-versed-collections-test--with-view
    (let ((view (current-buffer)) opened)
      (cl-letf (((symbol-function 'leetcode-versed--show) (lambda (data) (setq opened data))))
        (leetcode-versed "rust" "two-sum")
        (let ((open (nth 2 (car requests))))
          (leetcode-versed-toggle-favorite "two-sum")
          (funcall open '(:slug "two-sum"))
          (should (equal opened '(:slug "two-sum")))
          (switch-to-buffer (get-buffer-create "*scratch*"))
          (respond leetcode-versed-collections-test--snapshot)
          (should-not (eq (window-buffer) view)))))))

(defun leetcode-versed-collections-test--hidden-buffer ()
  "Create a hidden live collections buffer seeded with the test snapshot."
  (let ((buf (generate-new-buffer "*Versed Collections Hidden*")))
    (with-current-buffer buf
      (leetcode-versed-collections-mode)
      (setq leetcode-versed--view-profile "ui-test"
            leetcode-versed-collections--data
            (copy-tree leetcode-versed-collections-test--snapshot t))
      (leetcode-versed-collections--render))
    buf))

(ert-deftest leetcode-versed-collections-non-selected-side-window-refresh-after-submission ()
  (save-window-excursion
    (delete-other-windows)
    (leetcode-versed-collections-test--with-view
      (let* ((col-buf (current-buffer))
             (hidden-buf (leetcode-versed-collections-test--hidden-buffer))
             (hidden-before (with-current-buffer hidden-buf (buffer-string)))
             (draft-buf (generate-new-buffer "*Versed draft*"))
             (win-draft (selected-window))
             (win-col (split-window-right))
             (nav-token (gensym "nav-")))
        (set-window-buffer win-draft draft-buf)
        (set-window-buffer win-col col-buf)
        (with-selected-window win-col
          (goto-char (point-min))
          (while (not (equal (get-text-property (point) 'versed-row-id)
                             '(problem "list-1" "contains-duplicate")))
            (leetcode-versed-collections-next))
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
          (should (equal "collections.get" (caar requests)))
          ;; Second hook while pending must not spam duplicate requests.
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 1 (length requests)))
          ;; Deliver snapshot where Favorites grew above list-1 and contains-duplicate is solved.
          (let* ((updated (copy-tree leetcode-versed-collections-test--snapshot t))
                 (cols (plist-get updated :collections))
                 (favs (aref cols 0))
                 (list1 (aref cols 1))
                 (cd (aref (plist-get list1 :problems) 1)))
            (setf (plist-get favs :total) 2
                  (plist-get favs :problems)
                  [(:slug "two-sum" :id 1 :title "Two Sum" :solved t :manual :false)
                   (:slug "valid-anagram" :id 242 :title "Valid Anagram"
                    :solved :false :manual :false)]
                  (plist-get list1 :solved) 2
                  (plist-get cd :solved) t
                  (plist-get cd :manual) :false)
            (respond updated))
          ;; Focus, draft point, Evil state, layout, and active navigation token stay intact.
          (should (eq (selected-window) win-draft))
          (should (eq (window-buffer win-draft) draft-buf))
          (should (= 5 (window-point win-draft)))
          (should (equal windows-before (window-list)))
          (should (equal edges-before (mapcar #'window-edges (window-list))))
          (should (eq nav-token (frame-parameter nil 'leetcode-versed-request)))
          (when (featurep 'evil)
            (should (eq 'insert (buffer-local-value 'evil-state draft-buf)))
            (should (eq 'normal (buffer-local-value 'evil-state col-buf))))
          ;; Non-selected side window updated and preserved row identity across line shifts.
          (with-current-buffer col-buf
            (should (string-search "(2/2 solved)" (buffer-string)))
            (should (equal '(problem "list-1" "contains-duplicate")
                           (get-text-property (window-point win-col) 'versed-row-id)))
            (let* ((pt (window-point win-col))
                   (line (save-excursion (goto-char pt) (thing-at-point 'line t))))
              (should (string-search "[x]" line))
              (should (string-search "Contains Duplicate" line))))
          ;; Hidden collections buffer was never touched.
          (with-current-buffer hidden-buf
            (should (equal hidden-before (buffer-string)))
            (should-not (string-search "(2/2 solved)" (buffer-string)))))))))

(ert-deftest leetcode-versed-collections-submission-guards-hidden-stale-and-profile ()
  (save-window-excursion
    (delete-other-windows)
    (leetcode-versed-collections-test--with-view
      (let* ((col-buf (current-buffer))
             (scratch (get-buffer-create "*scratch*"))
             (initial-text (buffer-string)))
        ;; 1. Hidden buffer is never refreshed or queried on submission.
        (switch-to-buffer scratch)
        (setq requests nil)
        (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
        (should-not requests)
        (should (equal initial-text (with-current-buffer col-buf (buffer-string))))

        ;; 2. Selected collections window with active navigation does not trigger refresh.
        (switch-to-buffer col-buf)
        (let ((nav-token (gensym "nav-")))
          (set-frame-parameter nil 'leetcode-versed-request nav-token)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should-not requests)
          (set-frame-parameter nil 'leetcode-versed-request nil))

        ;; 3. Buffer hidden before callback arrives is not mutated.
        (let* ((win-main (selected-window))
               (win-col (split-window-right)))
          (set-window-buffer win-main scratch)
          (set-window-buffer win-col col-buf)
          (select-window win-main)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 1 (length requests)))
          (let ((late-ok (nth 2 (car requests)))
                (updated (copy-tree leetcode-versed-collections-test--snapshot t)))
            (setf (plist-get (aref (plist-get updated :collections) 1) :solved) 2)
            (set-window-buffer win-col scratch)
            (funcall late-ok updated)
            (should (eq (selected-window) win-main))
            (should (equal initial-text (with-current-buffer col-buf (buffer-string)))))

          ;; 4. Stale background callback after explicit refresh is ignored.
          (set-window-buffer win-col col-buf)
          (setq requests nil)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (let ((stale-bg-ok (nth 2 (car requests))))
            (with-selected-window win-col
              (leetcode-versed-collections-refresh))
            (should (= 2 (length requests)))
            (let ((fresh (copy-tree leetcode-versed-collections-test--snapshot t))
                  (stale (copy-tree leetcode-versed-collections-test--snapshot t)))
              (setf (plist-get (aref (plist-get fresh :collections) 1) :title) "Fresh List"
                    (plist-get (aref (plist-get stale :collections) 1) :title) "Stale List")
              (funcall (nth 2 (car requests)) fresh)
              (funcall stale-bg-ok stale)
              (with-current-buffer col-buf
                (should (string-search "Fresh List" (buffer-string)))
                (should-not (string-search "Stale List" (buffer-string))))))

          ;; 5. Error clears pending so a later submission can refresh.
          (set-window-buffer win-main scratch)
          (set-window-buffer win-col col-buf)
          (select-window win-main)
          (setq requests nil)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 1 (length requests)))
          (fail-with "Transient error")
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 2 (length requests)))
          ;; Mismatched profile in reply is ignored.
          (let ((wrong-profile (copy-tree leetcode-versed-collections-test--snapshot t)))
            (setf (plist-get wrong-profile :profile) "someone-else"
                  (plist-get (aref (plist-get wrong-profile :collections) 1) :title) "Wrong Profile")
            (respond wrong-profile)
            (with-current-buffer col-buf
              (should-not (string-search "Wrong Profile" (buffer-string)))))

          ;; 6. Profile switch during in-flight refresh drops late callback.
          (setq requests nil)
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (should (= 1 (length requests)))
          (let ((late-ok (nth 2 (car requests)))
                (updated (copy-tree leetcode-versed-collections-test--snapshot t)))
            (setf (plist-get (aref (plist-get updated :collections) 1) :title) "After Switch")
            (setq leetcode-versed-profile "other-profile")
            (funcall late-ok updated)
            (with-current-buffer col-buf
              (should-not (string-search "After Switch" (buffer-string))))))))))

(ert-deftest leetcode-versed-collections-favorite-side-window-hidden-and-stale ()
  (save-window-excursion
    (delete-other-windows)
    (leetcode-versed-collections-test--with-view
      (let* ((col-buf (current-buffer))
             (hidden-buf (leetcode-versed-collections-test--hidden-buffer))
             (hidden-before (with-current-buffer hidden-buf (buffer-string)))
             (draft-buf (generate-new-buffer "*Versed ui-test:valid-anagram.rs*"))
             (win-draft (selected-window))
             (win-col (split-window-right))
             (nav-token (gensym "nav-")))
        (set-window-buffer win-draft draft-buf)
        (set-window-buffer win-col col-buf)
        (set-frame-parameter nil 'leetcode-versed-panes (list draft-buf))
        (set-frame-parameter nil 'leetcode-versed-slug "valid-anagram")
        (set-frame-parameter nil 'leetcode-versed-profile "ui-test")
        (with-selected-window win-col
          (goto-char (point-min))
          (while (not (equal (get-text-property (point) 'versed-row-id)
                             '(problem "list-1" "contains-duplicate")))
            (leetcode-versed-collections-next))
          (when (featurep 'evil)
            (evil-local-mode 1)
            (evil-normal-state)))
        (select-window win-draft)
        (with-current-buffer draft-buf
          (insert "fn anagram() {}")
          (goto-char 6)
          (when (featurep 'evil)
            (evil-local-mode 1)
            (evil-insert-state)))
        (let ((windows-before (window-list))
              (edges-before (mapcar #'window-edges (window-list))))
          (set-frame-parameter nil 'leetcode-versed-request nav-token)
          (setq requests nil)
          ;; Start a submission refresh, then toggle favorite from the draft.
          (run-hook-with-args 'leetcode-versed-submission-result-hook '(:verdict "accepted"))
          (let ((older-sub-ok (nth 2 (car requests))))
            (call-interactively #'leetcode-versed-toggle-favorite)
            (should (equal (caar requests) "collections.update"))
            (should (equal (cadar requests)
                           '(:action "toggle_favorite" :slug "valid-anagram")))
            (let* ((fav-snap (copy-tree leetcode-versed-collections-test--snapshot t))
                   (favs (aref (plist-get fav-snap :collections) 0))
                   (stale-sub (copy-tree leetcode-versed-collections-test--snapshot t)))
              (setf (plist-get favs :total) 2
                    (plist-get favs :problems)
                    [(:slug "two-sum" :id 1 :title "Two Sum" :solved t :manual :false)
                     (:slug "valid-anagram" :id 242 :title "Valid Anagram"
                      :solved :false :manual :false)]
                    (plist-get (aref (plist-get stale-sub :collections) 1) :title)
                    "Stale Pre-Favorite")
              ;; Newer favorite reply arrives first; older submission reply arrives late.
              (respond fav-snap)
              (funcall older-sub-ok stale-sub))
            ;; Focus, draft point, Evil states, layout, and nav-token preserved.
            (should (eq (selected-window) win-draft))
            (should (eq (window-buffer win-draft) draft-buf))
            (should (= 6 (window-point win-draft)))
            (should (equal windows-before (window-list)))
            (should (equal edges-before (mapcar #'window-edges (window-list))))
            (should (eq nav-token (frame-parameter nil 'leetcode-versed-request)))
            (when (featurep 'evil)
              (should (eq 'insert (buffer-local-value 'evil-state draft-buf)))
              (should (eq 'normal (buffer-local-value 'evil-state col-buf))))
            ;; Side window updated with new favorite, kept row by identity, rejected stale sub.
            (with-current-buffer col-buf
              (should (string-search "(1/2 solved)" (buffer-string)))
              (should (string-match-p "Valid Anagram  \\*" (buffer-string)))
              (should-not (string-search "Stale Pre-Favorite" (buffer-string)))
              (should (equal '(problem "list-1" "contains-duplicate")
                             (get-text-property (window-point win-col) 'versed-row-id))))
            ;; Hidden collections buffer was NOT touched by favorite update either.
            (with-current-buffer hidden-buf
              (should (equal hidden-before (buffer-string))))

            ;; Out-of-order favorite toggles: older fav1 cannot overwrite newer fav2.
            (setq requests nil)
            (leetcode-versed-toggle-favorite "two-sum")
            (let ((fav1-ok (nth 2 (car requests))))
              (leetcode-versed-toggle-favorite "group-anagrams")
              (let ((fav2-ok (nth 2 (car requests)))
                    (snap1 (copy-tree leetcode-versed-collections-test--snapshot t))
                    (snap2 (copy-tree leetcode-versed-collections-test--snapshot t)))
                (setf (plist-get (aref (plist-get snap1 :collections) 1) :title) "Older Fav"
                      (plist-get (aref (plist-get snap2 :collections) 1) :title) "Newer Fav")
                (funcall fav2-ok snap2)
                (funcall fav1-ok snap1)
                (with-current-buffer col-buf
                  (should (string-search "Newer Fav" (buffer-string)))
                  (should-not (string-search "Older Fav" (buffer-string))))))

            ;; Removing the selected favorite row in a non-selected side window falls back
            ;; cleanly to the Favorites header without stealing focus.
            (with-selected-window win-col
              (goto-char (point-min))
              (while (not (equal (get-text-property (point) 'versed-row-id)
                                 '(problem "favorites" "two-sum")))
                (leetcode-versed-collections-next)))
            (select-window win-draft)
            (setq requests nil)
            (leetcode-versed-toggle-favorite "two-sum")
            (let* ((removed (copy-tree leetcode-versed-collections-test--snapshot t))
                   (favs (aref (plist-get removed :collections) 0)))
              (setf (plist-get favs :solved) 0
                    (plist-get favs :total) 0
                    (plist-get favs :problems) [])
              (respond removed))
            (should (eq (selected-window) win-draft))
            (with-current-buffer col-buf
              (should (equal '(collection "favorites")
                             (get-text-property (window-point win-col) 'versed-row-id))))))))))

(provide 'leetcode-versed-collections-tests)
;;; leetcode-versed-collections-tests.el ends here
