;;; leetcode-versed-learning-tests.el --- Offline learning UI tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'leetcode-versed-dashboard)
(require 'leetcode-versed-learning)

(defconst leetcode-versed-learning-test--snapshot
  '(:profile "ui-test"
    :items [(:id "explore-1" :kind "explore" :title "Binary Search Template"
             :url "https://leetcode.com/explore/learn/card/binary-search/"
             :collection "Binary Search" :note "Review template II"
             :completed :false :createdAt 1767146400 :updatedAt 1767146400)
            (:id "checkpoint-2" :kind "checkpoint" :title "Arrays 101 Checkpoint"
             :url "https://www.leetcode.com/explore/learn/card/fun-with-arrays/"
             :collection "Arrays 101" :note ""
             :completed t :createdAt 1767146401 :updatedAt 1767146401
             :completedAt 1767146450)
            (:id "discuss-3" :kind "discuss" :title "Sliding Window Guide"
             :url "https://leetcode.com/discuss/study-guide/1490172/guide?orderBy=most_votes#overview"
             :collection "Patterns" :note "Check shrink loop"
             :completed :false :createdAt 1767146402 :updatedAt 1767146402)]
    :resume (:id "checkpoint-2" :kind "checkpoint" :title "Arrays 101 Checkpoint"
             :url "https://www.leetcode.com/explore/learn/card/fun-with-arrays/"
             :collection "Arrays 101" :note ""
             :completed t :createdAt 1767146401 :updatedAt 1767146401
             :completedAt 1767146450 :resumedAt 1767146500)))

(defmacro leetcode-versed-learning-test--with-view (initial &rest body)
  "Run BODY in an isolated learning buffer seeded with INITIAL snapshot."
  (declare (indent 1))
  `(save-window-excursion
     (let ((buffers (buffer-list))
           (leetcode-versed-profile "ui-test")
           (keys '(leetcode-versed-learning leetcode-versed-layout
                   leetcode-versed-request leetcode-versed-panes))
           requests opened prior)
       (dolist (key keys)
         (push (cons key (frame-parameter nil key)) prior)
         (set-frame-parameter nil key nil))
       (unwind-protect
           (cl-letf (((symbol-function 'leetcode-versed-rpc-request)
                      (lambda (method params ok fail)
                        (push (list method params ok fail) requests)))
                     ((symbol-function 'browse-url)
                      (lambda (url) (push url opened)))
                     ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
             (cl-flet ((respond (data) (funcall (nth 2 (car requests)) data))
                       (fail-with (msg) (funcall (nth 3 (car requests)) msg)))
               (leetcode-versed-learning)
               (should (equal (caar requests) "learning.get"))
               (respond ,initial)
               (with-current-buffer (window-buffer)
                 ,@body)))
         (dolist (param prior)
           (set-frame-parameter nil (car param) (cdr param)))
         (dolist (buffer (buffer-list))
           (when (and (not (memq buffer buffers))
                      (string-prefix-p "*Versed " (buffer-name buffer)))
             (kill-buffer buffer)))))))

(ert-deftest leetcode-versed-learning-offline-resume-navigation-and-quit ()
  (save-window-excursion
    (delete-other-windows)
    (split-window-right)
    (let ((before (mapcar #'window-edges (window-list))))
      (leetcode-versed-learning-test--with-view leetcode-versed-learning-test--snapshot
        (should (derived-mode-p 'leetcode-versed-learning-mode))
        (should buffer-read-only)
        ;; Opening offline lands directly on the persisted resume item and never opens a browser.
        (should (null opened))
        (should (equal (plist-get (leetcode-versed-learning--item) :id) "checkpoint-2"))
        (dolist (heading '("Learning & Community" "Resume" "Explore reading list"
                           "Course checkpoints" "Discuss bookmarks" "Arrays 101 Checkpoint"))
          (should (string-search heading (buffer-string))))
        (leetcode-versed-learning-next)
        (should (equal (plist-get (leetcode-versed-learning--item) :id) "discuss-3"))
        ;; RET sets offline resume target and never opens a browser.
        (leetcode-versed-learning-set-resume)
        (should (equal (caar requests) "learning.update"))
        (should (equal (cadar requests) '(:action "resume" :id "discuss-3")))
        (should (null opened))
        (leetcode-versed-learning-previous)
        (leetcode-versed-learning-previous)
        (should (equal (plist-get (leetcode-versed-learning--item) :id) "explore-1"))
        (leetcode-versed-learning-jump-resume)
        (should (equal (plist-get (leetcode-versed-learning--item) :id) "checkpoint-2"))
        ;; Explicit command opens validated URL in browser.
        (leetcode-versed-learning-open-url)
        (should (equal opened '("https://www.leetcode.com/explore/learn/card/fun-with-arrays/")))
        ;; Clear resume sends explicit JSON null.
        (leetcode-versed-learning-clear-resume)
        (should (equal (caar requests) "learning.update"))
        (should (equal (json-encode (cadar requests)) "{\"action\":\"resume\",\"id\":null}"))
        ;; Quit restores the original window layout and ignores late replies.
        (leetcode-versed-learning)
        (leetcode-versed-quit)
        (respond leetcode-versed-learning-test--snapshot)
        (should (equal before (mapcar #'window-edges (window-list))))))))

(ert-deftest leetcode-versed-learning-add-mark-remove-and-filters ()
  (leetcode-versed-learning-test--with-view
      '(:profile "ui-test" :items [] :resume :null)
    (should (string-search "No saved learning items yet" (buffer-string)))
    (should-error (leetcode-versed-learning-jump-resume) :type 'user-error)
    (leetcode-versed-learning-add
     "explore" "  Binary Search Template  "
     "https://leetcode.com/explore/learn/card/binary-search/"
     "Binary Search" "Review template II")
    (should (equal (caar requests) "learning.update"))
    (should (equal (cadar requests)
                   '(:action "add" :kind "explore" :title "Binary Search Template"
                     :url "https://leetcode.com/explore/learn/card/binary-search/"
                     :collection "Binary Search" :note "Review template II")))
    (should (null opened))
    (respond leetcode-versed-learning-test--snapshot)
    ;; Reversible mark/unmark sends boolean true/false.
    (should (equal (plist-get (leetcode-versed-learning--item) :id) "checkpoint-2"))
    (leetcode-versed-learning-toggle-complete)
    (should (equal (json-encode (cadar requests))
                   "{\"action\":\"mark\",\"id\":\"checkpoint-2\",\"completed\":false}"))
    (let ((unmarked (copy-tree leetcode-versed-learning-test--snapshot t)))
      (setf (plist-get (aref (plist-get unmarked :items) 1) :completed) :false)
      (respond unmarked)
      (should (equal (plist-get (leetcode-versed-learning--item) :id) "checkpoint-2"))
      (leetcode-versed-learning-toggle-complete)
      (should (equal (json-encode (cadar requests))
                     "{\"action\":\"mark\",\"id\":\"checkpoint-2\",\"completed\":true}")))
    ;; Local filters restrict visible rows without RPC calls.
    (let ((count-before (length requests)))
      (leetcode-versed-learning-cycle-kind)
      (should (string-search "Binary Search Template" (buffer-string)))
      (should-not (string-search "Sliding Window Guide" (buffer-string)))
      (leetcode-versed-learning-clear-filters)
      (leetcode-versed-learning-search "Sliding Window")
      (should (string-search "Sliding Window Guide" (buffer-string)))
      (should-not (string-search "Binary Search Template" (buffer-string)))
      (should-error (leetcode-versed-learning-jump-resume) :type 'user-error)
      (leetcode-versed-learning-clear-filters)
      (should (= (length requests) count-before)))
    ;; Remove sends remove action after confirmation.
    (leetcode-versed-learning-remove)
    (should (equal (caar requests) "learning.update"))
    (should (equal (cadar requests) '(:action "remove" :id "discuss-3")))
    (should (null opened))))

(ert-deftest leetcode-versed-learning-rejects-bad-urls-and-text ()
  (leetcode-versed-learning-test--with-view
      '(:profile "ui-test" :items [] :resume :null)
    (dolist (bad '("http://leetcode.com/explore/"
                   "https://evil.example/explore/"
                   "https://leetcode.com.evil.example/explore/"
                   "https://sub.leetcode.com/explore/"
                   "https://user@leetcode.com/explore/"
                   "https://leetcode.com@evil.example/explore/"
                   "https://leetcode.com:8443/explore/"
                   "https://leetcode.com/../accounts/"
                   "https://leetcode.com/explore/%2e%2e/accounts/"
                   "https://leetcode.com/explore/card?token=abc"
                   "https://leetcode.com/explore/card?access_token=abc"
                   "https://leetcode.com/explore/card?LEETCODE_SESSION=xyz"
                   "https://leetcode.com/explore/card#access_token=abc"
                   "https://leetcode.com/explore/card?x=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.sig1234"
                   "javascript:alert(1)"
                   "file:///etc/passwd"))
      (should-error (leetcode-versed-learning-add "explore" "Title" bad)
                    :type 'user-error))
    (should-error (leetcode-versed-learning-add "explore" "   " "https://leetcode.com/explore/")
                  :type 'user-error)
    (should-error (leetcode-versed-learning-add "explore" "bad\nline" "https://leetcode.com/explore/")
                  :type 'user-error)
    (should-error (leetcode-versed-learning-add "explore" (make-string 161 ?x) "https://leetcode.com/explore/")
                  :type 'user-error)
    (should (= (length requests) 1))
    ;; Even if an untrusted URL appeared in a snapshot, explicit open refuses it.
    (leetcode-versed-learning)
    (respond '(:profile "ui-test"
               :items [(:id "bad-1" :kind "discuss" :title "Injected"
                        :url "https://evil.example/phish?token=1"
                        :collection "" :note "" :completed :false)]
               :resume :null))
    (should (string-search "Injected" (buffer-string)))
    (let ((err (should-error (leetcode-versed-learning-open-url) :type 'user-error)))
      (should (string-search "invalid or untrusted" (cadr err))))
    (should (null opened))))

(ert-deftest leetcode-versed-learning-track-problem-selects-manual-row ()
  (leetcode-versed-learning-test--with-view leetcode-versed-learning-test--snapshot
    (should (eq (key-binding (kbd "+")) #'leetcode-versed-track-problem))
    (should (eq (lookup-key leetcode-versed-problems-mode-map (kbd "+"))
                #'leetcode-versed-track-problem))
    (leetcode-versed-learning-search "no matching rows")
    (leetcode-versed-track-problem "binary-search")
    (should (equal (caar requests) "learning.update"))
    (should (equal (cadar requests)
                   '(:action "track" :url "https://leetcode.com/problems/binary-search/")))
    (respond '(:profile "ui-test" :trackedId "b"
               :resume (:id "a" :kind "explore" :title "Arrays" :url "https://leetcode.com/explore/")
               :items [(:id "a" :kind "explore" :title "Arrays" :url "https://leetcode.com/explore/")
                       (:id "b" :kind "checkpoint" :title "Binary Search" :problemSlug "binary-search"
                        :collection "Linked problems" :url "https://leetcode.com/problems/binary-search/")]))
    (should (equal (plist-get (leetcode-versed-learning--item) :id) "b"))
    (should (string-search "Manual only" (buffer-string)))
    (should (string-search "Linked problems   0/1" (buffer-string)))
    (should-not (string-search "Course checkpoints" (buffer-string)))
    (should-not opened)
    (should (eq (key-binding (kbd "w")) #'leetcode-versed-learning-open-url))
    (call-interactively (key-binding (kbd "w")))
    (should (equal opened '("https://leetcode.com/problems/binary-search/")))
    (dotimes (_ 4) (leetcode-versed-learning-cycle-kind))
    (should (string-search "Filter: Linked problems" (buffer-string)))
    (should (equal (plist-get (leetcode-versed-learning--item) :id) "b"))
    (leetcode-versed-learning-clear-filters)
    (leetcode-versed-learning-jump-resume)
    (should (equal (plist-get (leetcode-versed-learning--item) :id) "a"))
    (leetcode-versed-learning-clear-filters)
    (should (equal (plist-get (leetcode-versed-learning--item) :id) "a"))))

(ert-deftest leetcode-versed-learning-track-problem-checks-route-profile-and-privacy ()
  (leetcode-versed-learning-test--with-view leetcode-versed-learning-test--snapshot
    (dolist (input '("" "392" "https://leetcode.com/problems/392/" "two--sum" "a/b"
                     "https://other.example/problems/binary-search/"
                     "https://leetcode.com/problems/binary-search/?code=demo"
                     "https://leetcode.com/problems/binary-search/discuss/"
                     "https://leetcode.com/explore/"))
      (should-error (leetcode-versed-track-problem input) :type 'user-error))
    (should (= 1 (length requests)))
    (let ((link "https://www.leetcode.com/problems/binary-search/description/?envId=arrays"))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (_prompt &optional _initial history &rest _)
                   (should (eq history t))
                   link)))
        (call-interactively #'leetcode-versed-track-problem))
      (should (equal (plist-get (cadar requests) :url) link)))
    (setq leetcode-versed-profile "other-profile")
    (should-error (leetcode-versed-track-problem "binary-search") :type 'user-error)
    (should (= 2 (length requests)))
    (should-not opened)))

(ert-deftest leetcode-versed-learning-profile-isolation-and-errors ()
  (leetcode-versed-learning-test--with-view leetcode-versed-learning-test--snapshot
    (leetcode-versed-learning)
    (fail-with "Core unavailable")
    (should (string-search "Core unavailable" (buffer-string)))
    (should (string-search "Binary Search Template" (buffer-string)))
    (setq leetcode-versed-profile "other-profile")
    (should-error (leetcode-versed-learning-toggle-complete) :type 'user-error)
    (should-error (leetcode-versed-learning-set-resume) :type 'user-error)
    (should-error (leetcode-versed-learning-remove) :type 'user-error)
    (should-error (leetcode-versed-learning-open-url) :type 'user-error)
    (should-error (leetcode-versed-learning-add
                   "explore" "Card" "https://leetcode.com/explore/")
                  :type 'user-error)
    (should (null opened))
    ;; Refreshing under the new profile resets stale data from the previous profile.
    (leetcode-versed-learning)
    (respond '(:profile "other-profile" :items [] :resume :null))
    (should (string-search "other-profile" (buffer-string)))
    (should-not (string-search "Binary Search Template" (buffer-string)))))

(defconst leetcode-versed-learning-test--linked
  '(:profile "ui-test"
    :items [(:id "b" :kind "checkpoint" :title "Binary Search" :problemSlug "binary-search"
             :url "https://leetcode.com/problems/binary-search/" :collection "Linked problems")]
    :resume :null))

(ert-deftest leetcode-versed-learning-linked-draft-is-manual-and-profile-bound ()
  (let* ((leetcode-versed-solution-directory nil)
         (kill-ring nil) (kill-ring-yank-pointer nil)
         (payload "class Solution:\n    # café\n    pass\n")
         pasted
         (interprogram-cut-function (lambda (text) (push text pasted))))
    (leetcode-versed-learning-test--with-view leetcode-versed-learning-test--linked
      (let ((library (current-buffer)) (initial requests))
        (should (eq (key-binding (kbd "e")) #'leetcode-versed-edit-linked-draft))
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "python3")))
          (call-interactively (key-binding (kbd "e"))))
        (with-current-buffer (window-buffer)
          (should (derived-mode-p 'python-mode))
          (should (zerop (buffer-size)))
          (should-not leetcode-versed-workspace-mode)
          (insert payload)
          (save-restriction
            (narrow-to-region 3 4)
            (call-interactively (key-binding (kbd "C-c C-y"))))
          (should (equal pasted (list payload)))
          (should-not opened)
          (dolist (key '("C-c C-s" "C-c C-t"))
            (should-error (call-interactively (key-binding (kbd key))) :type 'user-error))
          (let ((leetcode-versed-profile "different"))
            (should-error (leetcode-versed-copy-solution) :type 'user-error)
            (should-error (leetcode-versed-open-on-site) :type 'user-error)
            (should-error (leetcode-versed-edit-linked-draft "golang") :type 'user-error))
          (should-not opened)
          (call-interactively (key-binding (kbd "C-c C-w")))
          (should (equal opened '("https://leetcode.com/problems/binary-search/")))
          (leetcode-versed-edit-linked-draft "sql"))
        (with-current-buffer (window-buffer)
          (should (derived-mode-p 'sql-mode))
          (should (zerop (buffer-size)))
          (insert "select 1")
          (leetcode-versed-edit-linked-draft "python3"))
        (with-current-buffer (window-buffer)
          (should (equal (buffer-string) payload))
          (should (buffer-modified-p))
          (call-interactively (key-binding (kbd "C-c C-q"))))
        (should (eq library (window-buffer)))
        (should (eq initial requests))
        (should (= 1 (length pasted)))))))

(ert-deftest leetcode-versed-learning-draft-rejects-nonproblems-and-mismatched-links ()
  (leetcode-versed-learning-test--with-view leetcode-versed-learning-test--snapshot
    (should-error (leetcode-versed-edit-linked-draft "rust") :type 'user-error)
    (should-not opened))
  (leetcode-versed-learning-test--with-view leetcode-versed-learning-test--linked
    (should-error (leetcode-versed-edit-linked-draft "../outside") :type 'user-error)
    (let ((inhibit-read-only t))
      (put-text-property (point) (1+ (point)) 'leetcode-versed-learning-item
                         '(:problemSlug "safe" :url "https://leetcode.com/problems/other/")))
    (should-error (leetcode-versed-edit-linked-draft "rust") :type 'user-error)
    (should-not opened)))

(provide 'leetcode-versed-learning-tests)
;;; leetcode-versed-learning-tests.el ends here
