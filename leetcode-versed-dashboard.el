;;; leetcode-versed-dashboard.el --- Offline home and problem browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The Rust core provides one consistent snapshot.  Searching, filtering and
;; moving between rows are local.  Only opening an exercise requests its code.

;;; Code:

(require 'json)
(require 'leetcode-versed)
(require 'text-property-search)

(declare-function leetcode-versed-quest--update-buffers "leetcode-versed-quest" (snapshot))

(defvar-local leetcode-versed-browse--data nil)
(defvar-local leetcode-versed-browse--error nil)
(defvar-local leetcode-versed-browse--pending nil)
(defvar-local leetcode-versed-browse--query "")
(defvar-local leetcode-versed-browse--status 'all)
(defvar-local leetcode-versed-browse--level nil)

(defvar leetcode-versed-browse-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (binding '(("n" . leetcode-versed-browse-next)
                       ("p" . leetcode-versed-browse-previous)
                       ("RET" . leetcode-versed-browse-open)
                       ("g" . leetcode-versed-browse-refresh)
                       ("D" . leetcode-versed-dashboard)
                       ("P" . leetcode-versed-problems)
                       ("Q" . leetcode-versed-quests)
                       ("L" . leetcode-versed-collections)
                       ("R" . leetcode-versed-review)
                       ("T" . leetcode-versed-sessions)
                       ("B" . leetcode-versed-learning)
                       ("S" . leetcode-versed-switch-profile)
                       ("d" . leetcode-versed-daily)
                       ("r" . leetcode-versed-resume)
                       ("h" . leetcode-versed-history)
                       ("o" . leetcode-versed-open)
                       ("q" . leetcode-versed-quit)))
      (define-key map (kbd (car binding)) (cdr binding)))
    map))

(define-derived-mode leetcode-versed-browse-mode special-mode "Versed"
  "Browse local practice without sending source code."
  (hl-line-mode 1)
  (visual-line-mode 1))

(define-derived-mode leetcode-versed-dashboard-mode leetcode-versed-browse-mode "Versed Home"
  "Resume a solution or choose an offline activity.")

(define-derived-mode leetcode-versed-problems-mode leetcode-versed-browse-mode "Versed Problems"
  "Filter the local catalog by name, ID, difficulty, status or quest level.")

(define-derived-mode leetcode-versed-history-mode leetcode-versed-browse-mode "Versed History"
  "Reopen drafts from this profile's recently started attempts.")

(define-key leetcode-versed-problems-mode-map (kbd "/") #'leetcode-versed-browse-search)
(define-key leetcode-versed-problems-mode-map (kbd "f") #'leetcode-versed-browse-cycle-status)
(define-key leetcode-versed-problems-mode-map (kbd "c") #'leetcode-versed-browse-clear)
(define-key leetcode-versed-problems-mode-map (kbd "l") #'leetcode-versed-browse-level)
(define-key leetcode-versed-problems-mode-map (kbd "*") #'leetcode-versed-browse-favorite)
(define-key leetcode-versed-problems-mode-map (kbd "+") #'leetcode-versed-track-problem)
(define-key leetcode-versed-problems-mode-map (kbd "m") #'leetcode-versed-browse-clear-manual)
(define-key leetcode-versed-problems-mode-map (kbd "N") #'leetcode-versed-note)
(define-key leetcode-versed-problems-mode-map (kbd "w") #'leetcode-versed-open-on-site)

(defun leetcode-versed-browse-favorite ()
  "Toggle the favorite status of the exercise at point."
  (interactive)
  (leetcode-versed-browse--check-profile)
  (let ((slug (get-text-property (point) 'versed-id)))
    (unless (stringp slug) (user-error "Select a problem with n or p"))
    (leetcode-versed-toggle-favorite slug)))

(defun leetcode-versed-browse-clear-manual ()
  "Clear an existing manual completion on the problem at point.
Accepted practice credit is kept.  Works even when the problem is outside
the active quest campaign, and refreshes without hijacking navigation."
  (interactive)
  (unless (derived-mode-p 'leetcode-versed-problems-mode)
    (user-error "Open the Problems list to clear a manual mark"))
  (leetcode-versed-browse--check-profile)
  (let* ((slug (get-text-property (point) 'versed-id))
         (problem (get-text-property (point) 'versed-action))
         (title (or (and (consp problem) (plist-get problem :title)) slug))
         (solved (and (consp problem) (eq t (plist-get problem :solved))))
         (manual (and (consp problem) (eq t (plist-get problem :manual))))
         (profile leetcode-versed-profile)
         (origin (current-buffer)))
    (unless (and (stringp slug) (consp problem) (equal (plist-get problem :slug) slug))
      (user-error "Select a problem with n or p"))
    (unless manual
      (user-error "No manual mark to clear on %s" title))
    (when (y-or-n-p
           (if solved
               (format "Clear manual mark for %s (accepted credit will be kept)? " title)
             (format "Clear manual mark for %s? " title)))
      (leetcode-versed-rpc-request
       "quest.manual" (list :slug slug :completed json-false)
       (lambda (quest-snapshot)
         (when (and (equal profile leetcode-versed-profile)
                    (or (not (listp quest-snapshot))
                        (not (plist-member quest-snapshot :profile))
                        (equal profile (plist-get quest-snapshot :profile))))
           (when (fboundp 'leetcode-versed-quest--update-buffers)
             (leetcode-versed-quest--update-buffers quest-snapshot))
           (let ((targets (leetcode-versed-browse--eligible-buffers profile t)))
             (when (and (buffer-live-p origin)
                        (not (memq origin targets))
                        (with-current-buffer origin
                          (and (derived-mode-p 'leetcode-versed-browse-mode)
                               (equal profile (plist-get leetcode-versed-browse--data :profile)))))
               (push origin targets))
             (leetcode-versed-browse--refresh-buffers targets profile t))
           (message (if solved
                        "Cleared manual mark for %s (accepted credit kept)"
                      "Cleared manual mark for %s")
                    title)))
       (lambda (reason)
         (when (equal profile leetcode-versed-profile)
           (message "Could not clear manual mark: %s" reason)))))))

(defun leetcode-versed-browse--item (id action &rest content)
  "Insert a selectable row with stable ID, ACTION and styled CONTENT."
  (let ((start (point)))
    (insert "  ")
    (apply #'insert content)
    (insert "\n")
    (add-text-properties start (point)
                         (list 'versed-id id 'versed-action action 'mouse-face 'highlight))))

(defun leetcode-versed-browse-next ()
  "Move to the next selectable row."
  (interactive)
  (when-let* ((match (text-property-search-forward 'versed-id nil nil t)))
    (goto-char (prop-match-beginning match))))

(defun leetcode-versed-browse-previous ()
  "Move to the previous selectable row."
  (interactive)
  (beginning-of-line)
  (text-property-search-backward 'versed-id nil nil t))

(defun leetcode-versed-browse--check-profile ()
  "Guard against acting on a previous profile's view."
  (let ((profile (or (plist-get leetcode-versed-browse--data :profile)
                     leetcode-versed--view-profile)))
    (when (and profile (not (equal leetcode-versed-profile profile)))
      (user-error "Profile changed. Restart the core and refresh with g"))))

(defun leetcode-versed-browse-open ()
  "Follow the selected row, using its recorded language if present."
  (interactive)
  (leetcode-versed-browse--check-profile)
  (let ((action (get-text-property (point) 'versed-action)))
    (cond ((null action) (user-error "Choose a row with n or p"))
          ((symbolp action) (funcall action))
          (t (leetcode-versed--open-entry action)))))

(defun leetcode-versed-browse--done (problem)
  "Return non-nil for a judged or manually completed PROBLEM."
  (or (eq t (plist-get problem :solved)) (eq t (plist-get problem :manual))))

(defun leetcode-versed-browse--header (title data)
  "Write TITLE, source and last refresh time from DATA."
  (insert "  " (propertize title 'face 'bold) "   ·   Offline practice"
          "\n  " (leetcode-versed--runner-label) "\n"
          (propertize (format "  %s   ·   Updated %s   ·   %d XP\n"
                              (plist-get data :profile)
                              (format-time-string "%H:%M:%S" (plist-get data :refreshedAt))
                              (plist-get data :xp))
                      'face 'shadow)))

(defun leetcode-versed-browse--available (quest)
  "Show available exercises in QUEST, skipping duplicates and locked levels."
  (insert "\n  " (propertize "Available now" 'face 'bold) "\n")
  (let (seen)
    (seq-doseq (level (plist-get quest :levels))
      (when (member (plist-get level :state) '("available" "in_progress"))
        (seq-doseq (problem (plist-get level :problems))
          (let ((slug (plist-get problem :slug)))
            (unless (or (member slug seen) (leetcode-versed-browse--done problem))
              (push slug seen)
              (leetcode-versed-browse--item
               slug (if (eq t (plist-get problem :archived)) #'leetcode-versed-quests problem)
               "    " (plist-get problem :title)
               (propertize (concat "   ·   " (plist-get level :title)) 'face 'shadow)))))))
    (unless seen
      (insert "      Campaign complete. Open Problems to practice again.\n"))))

(defun leetcode-versed-browse--recent (attempts)
  "Show ATTEMPTS with their language, operation and most recent status."
  (if (seq-empty-p attempts)
      (insert (if leetcode-versed-tracking-only
                  "      No attempts yet. In a draft, C-c C-y copies code for manual paste.\n"
                "      No attempts yet. Try C-c C-t in a draft.\n"))
    (seq-doseq (item attempts)
      (let* ((status (or (plist-get item :verdict) (plist-get item :state)))
             (face (pcase status
                     ("accepted" 'success)
                     ((or "wrong_answer" "runtime_error" "compile_error") 'error)
                     (_ 'shadow))))
        (leetcode-versed-browse--item
         (plist-get item :attemptId) item
         (propertize (format-time-string "%m-%d %H:%M" (plist-get item :updatedAt)) 'face 'shadow)
         "  " (plist-get item :title) (if (< (window-body-width) 70) "\n      " "  ")
         (cadr (assoc (plist-get item :language) leetcode-versed--languages)) "  "
         (if (equal (plist-get item :operation) "submit") "Local suite" "Run") " · "
         (propertize (capitalize (string-replace "_" " " status)) 'face face))))))

(defun leetcode-versed-browse--home (data)
  "Render the home view of DATA."
  (let* ((resume (plist-get data :resume))
         (archived (and (consp resume) (eq t (plist-get resume :archived))))
         (quest (plist-get data :quest))
         (daily (plist-get data :daily))
         (all (plist-get data :problems)))
    (leetcode-versed-browse--header "LeetCode Versed" data)
    (insert "\n")
    (leetcode-versed-browse--item
     'resume (if (and (consp resume) (not archived)) resume #'leetcode-versed-problems)
     (propertize "r  Resume" 'face 'bold)
     (cond (archived "     Last problem archived. Choose another.")
           ((consp resume)
            (format "     %s  ·  %s" (plist-get resume :title)
                    (cadr (assoc (plist-get resume :language) leetcode-versed--languages))))
           (t "     Choose your first problem")))
    (leetcode-versed-browse--item
     'daily daily (propertize "d  Daily" 'face 'bold)
     (format "      %s  ·  %s" (plist-get daily :title) (plist-get daily :date))
     (if (< (window-body-width) 70) "\n                " "  ·  ")
     (cond ((eq t (plist-get daily :completed)) (propertize "Completed" 'face 'success))
           (leetcode-versed-tracking-only "Open draft")
           (t "Check local suite")))
    (leetcode-versed-browse--item
     'problems #'leetcode-versed-problems (propertize "P  Problems" 'face 'bold)
     (format "   %d/%d complete" (seq-count #'leetcode-versed-browse--done all) (length all)))
    (leetcode-versed-browse--item
     'quests #'leetcode-versed-quests (propertize "Q  Quests" 'face 'bold)
     (format "     %s  ·  %d/%d levels" (plist-get quest :title)
             (plist-get quest :completedLevels) (plist-get quest :totalLevels)))
    (leetcode-versed-browse--item
     'collections #'leetcode-versed-collections (propertize "L  Lists" 'face 'bold)
     "      Favorites, plans and company sets")
    (leetcode-versed-browse--item
     'review #'leetcode-versed-review (propertize "R  Review" 'face 'bold)
     "     Due problems, streak and badges")
    (leetcode-versed-browse--item
     'sessions #'leetcode-versed-sessions (propertize "T  Timed" 'face 'bold)
     "      Mock interviews and virtual contests")
    (leetcode-versed-browse--item
     'learning #'leetcode-versed-learning (propertize "B  Library" 'face 'bold)
     "    Linked problems and bookmarks")
    (leetcode-versed-browse--available quest)
    (insert "\n")
    (leetcode-versed-browse--item 'history #'leetcode-versed-history
                                  (propertize "h  Recent attempts" 'face 'bold))
    (leetcode-versed-browse--recent (seq-take (plist-get data :recent) 3))))

(defun leetcode-versed-browse--levels ()
  "Return the active quest's levels."
  (plist-get (plist-get leetcode-versed-browse--data :quest) :levels))

(defun leetcode-versed-browse--matches (problem level)
  "Match PROBLEM against LEVEL and the current text and completion filters."
  (let ((case-fold-search t))
    (and (or (null leetcode-versed-browse--level)
             (seq-some (lambda (p) (equal (plist-get p :slug) (plist-get problem :slug)))
                       (plist-get level :problems)))
         (pcase leetcode-versed-browse--status
           ('unsolved (not (leetcode-versed-browse--done problem)))
           ('solved (eq (plist-get problem :solved) t))
           ('manual (eq (plist-get problem :manual) t))
           (_ t))
         (string-match-p
          (regexp-quote leetcode-versed-browse--query)
          (format "%d %s %s %s" (plist-get problem :id) (plist-get problem :title)
                  (plist-get problem :slug) (plist-get problem :difficulty))))))

(defun leetcode-versed-browse--problems (data)
  "List problems from DATA matching the active filters."
  (let* ((all (plist-get data :problems))
         (level (seq-find (lambda (entry) (equal (plist-get entry :id) leetcode-versed-browse--level))
                          (leetcode-versed-browse--levels)))
         (rows (seq-filter (lambda (p) (leetcode-versed-browse--matches p level)) all)))
    (leetcode-versed-browse--header "Problems" data)
    (insert (format "\n  %d/%d  ·  %s  ·  %s%s\n\n" (length rows) (length all)
                    (capitalize (symbol-name leetcode-versed-browse--status))
                    (or (plist-get level :title)
                        (if leetcode-versed-browse--level "Level unavailable" "All levels"))
                    (if (string-empty-p leetcode-versed-browse--query) ""
                      (concat "  ·  " leetcode-versed-browse--query))))
    (when (equal (plist-get level :state) "locked")
      (insert "  Free practice · Needs " (mapconcat #'identity (plist-get level :unmet) ", ") "\n"))
    (if (seq-empty-p rows)
        (insert "  No matches. Press c to clear filters or o to open by ID.\n")
      (seq-doseq (problem rows)
        (leetcode-versed-browse--item
         (plist-get problem :slug) problem
         (cond ((eq t (plist-get problem :solved)) (propertize "[x]" 'face 'success))
               ((eq t (plist-get problem :manual)) (propertize "[m]" 'face 'font-lock-type-face))
               (t "[ ]"))
         (format "  %4d  %-23s  %s" (plist-get problem :id)
                 (plist-get problem :title) (plist-get problem :difficulty))
         (if (eq t (plist-get problem :manual))
             (propertize "  ·  Manual" 'face 'font-lock-type-face)
           ""))))
    (insert "\n  / Search   f Status   l Level   c Clear filters"
            "\n  * Favorite   N Notes   w Open on LeetCode   m Clear manual"
            "\n  + Track a problem link in the Library (manual only)\n")))

(defun leetcode-versed-browse--render ()
  "Redraw from the cached response, retaining point, selected row and scroll."
  (let ((inhibit-read-only t)
        (id (get-text-property (point) 'versed-id))
        (offset (- (point) (line-beginning-position)))
        (window (if (eq (window-buffer) (current-buffer))
                    (selected-window)
                  (get-buffer-window (current-buffer) t)))
        (data leetcode-versed-browse--data))
    (let ((start (and window (window-start window))))
      (erase-buffer)
      (when leetcode-versed-browse--error
        (insert (propertize
                 (replace-regexp-in-string "^" "  " leetcode-versed-browse--error)
                 'face 'error)
                "\n")
        (unless (let ((case-fold-search t))
                  (string-match-p "press g\\b" leetcode-versed-browse--error))
          (insert "  Press g to retry or M-x leetcode-versed-restart.\n"))
        (insert "\n"))
      (when data
        (cond ((eq major-mode 'leetcode-versed-problems-mode)
               (leetcode-versed-browse--problems data))
              ((eq major-mode 'leetcode-versed-history-mode)
               (leetcode-versed-browse--header "Recent attempts" data)
               (insert "\n")
               (leetcode-versed-browse--recent (plist-get data :recent)))
              (t (leetcode-versed-browse--home data))))
      (insert (propertize
               (concat "\n  n/p Move  RET Open  o ID/link  g Refresh  q Quit\n"
                       (if (eq major-mode 'leetcode-versed-dashboard-mode)
                           "  S Switch profile   d Today's challenge\n  M-x leetcode-versed-reminder-mode\n"
                         "  D Home  P Problems  Q Quests  d Daily  h History\n"))
               'face 'shadow))
      (goto-char (point-min))
      (if-let* ((row (and id (text-property-search-forward 'versed-id id #'equal t))))
          (progn
            (goto-char (prop-match-beginning row))
            (forward-char (min offset (- (line-end-position) (point))))
            (when (and start (<= start (point))) (set-window-start window start t)))
        (goto-char (point-min))
        (leetcode-versed-browse-next))
      (set-buffer-modified-p nil))))

(defun leetcode-versed-browse-search (query)
  "Filter problems by literal QUERY."
  (interactive (list (read-string "Title, ID, slug or difficulty: " leetcode-versed-browse--query)))
  (setq leetcode-versed-browse--query (string-trim query))
  (leetcode-versed-browse--render))

(defun leetcode-versed-browse-cycle-status ()
  "Cycle between all, unsolved, accepted and manually marked problems."
  (interactive)
  (setq leetcode-versed-browse--status
        (pcase leetcode-versed-browse--status
          ('all 'unsolved) ('unsolved 'solved) ('solved 'manual) (_ 'all)))
  (leetcode-versed-browse--render))

(defun leetcode-versed-browse-level ()
  "Restrict the problem browser to one level in the current campaign."
  (interactive)
  (let ((choices (cons '("All levels")
                       (seq-map (lambda (level)
                                  (cons (format "%s (%s)" (plist-get level :title)
                                                (plist-get level :id))
                                        (plist-get level :id)))
                                (leetcode-versed-browse--levels)))))
    (setq leetcode-versed-browse--level
          (cdr (assoc (completing-read "Level: " choices nil t) choices)))
    (leetcode-versed-browse--render)))

(defun leetcode-versed-browse-clear ()
  "Remove all search and level filters."
  (interactive)
  (setq leetcode-versed-browse--status 'all
        leetcode-versed-browse--level nil
        leetcode-versed-browse--query "")
  (leetcode-versed-browse--render))

(defconst leetcode-versed-browse--views
  '((leetcode-versed-dashboard-mode leetcode-versed-home "*Versed Dashboard*")
    (leetcode-versed-problems-mode leetcode-versed-browser "*Versed Problems*")
    (leetcode-versed-history-mode leetcode-versed-recent "*Versed History*")))

(defun leetcode-versed-browse--show (mode data error-text level)
  "Display MODE with fresh DATA or ERROR-TEXT, optionally selecting LEVEL."
  (let* ((spec (assq mode leetcode-versed-browse--views))
         (buffer (leetcode-versed--frame-buffer (nth 1 spec) (nth 2 spec))))
    (leetcode-versed--list-window buffer mode)
    (setq leetcode-versed-browse--pending nil)
    (unless (equal (plist-get leetcode-versed-browse--data :profile) leetcode-versed-profile)
      (setq leetcode-versed-browse--data nil
            leetcode-versed-browse--status 'all
            leetcode-versed-browse--query ""
            leetcode-versed-browse--level nil))
    (when level
      (setq leetcode-versed-browse--level level
            leetcode-versed-browse--status 'all
            leetcode-versed-browse--query ""))
    (when data (setq leetcode-versed-browse--data data))
    (setq leetcode-versed-browse--error error-text)
    (leetcode-versed-browse--render)))

(defun leetcode-versed-browse--load (mode &optional level)
  "Request a fresh snapshot for MODE, optionally selecting LEVEL."
  (when-let* ((spec (assq mode leetcode-versed-browse--views))
              (buffer (frame-parameter nil (nth 1 spec))))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq leetcode-versed-browse--pending nil))))
  (leetcode-versed--navigate
   "dashboard.get" nil
   (lambda (data) (leetcode-versed-browse--show mode data nil level))
   (lambda (error-text) (leetcode-versed-browse--show mode nil error-text level))))

(defun leetcode-versed-browse-refresh ()
  "Refresh the selected list without losing its filters."
  (interactive)
  (leetcode-versed-browse--load major-mode))

(defun leetcode-versed-browse--redraw ()
  "Render at the displayed window point and width without changing focus."
  (cond
   ((eq (window-buffer) (current-buffer))
    (leetcode-versed-browse--render))
   ((when-let* ((window (get-buffer-window (current-buffer) t)))
      (with-selected-window window (leetcode-versed-browse--render))
      t))
   (t
    (leetcode-versed-browse--render))))

(defun leetcode-versed-browse--eligible-buffers (profile &optional include-pending)
  "Return visible browse buffers matching PROFILE that can refresh in place.
When INCLUDE-PENDING is non-nil, include buffers with an earlier refresh."
  (let (targets)
    (dolist (frame (frame-list))
      (let ((selected (frame-selected-window frame))
            (navigating (frame-parameter frame 'leetcode-versed-request)))
        (dolist (window (window-list frame 'no-minibuf))
          (let ((buffer (window-buffer window)))
            (when (and (or include-pending
                           (not (and (eq window selected) navigating)))
                       (not (memq buffer targets))
                       (with-current-buffer buffer
                         (and (derived-mode-p 'leetcode-versed-browse-mode)
                              (or include-pending (not leetcode-versed-browse--pending))
                              (equal profile
                                     (plist-get leetcode-versed-browse--data :profile)))))
              (push buffer targets))))))
    (nreverse targets)))

(defun leetcode-versed-browse--refresh-buffers (buffers profile &optional show-error)
  "Refresh browse BUFFERS for PROFILE with `dashboard.get' without navigating.
When SHOW-ERROR is non-nil, record RPC errors on BUFFERS."
  (when buffers
    (let ((token (gensym "browse-")))
      (dolist (buffer buffers)
        (with-current-buffer buffer
          (setq leetcode-versed-browse--pending token)))
      (leetcode-versed-rpc-request
       "dashboard.get" nil
       (lambda (data)
         (let ((ok (and (equal profile leetcode-versed-profile)
                        (equal profile (plist-get data :profile)))))
           (dolist (buffer buffers)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (when (eq token leetcode-versed-browse--pending)
                   (setq leetcode-versed-browse--pending nil)
                   (when (and ok
                              (derived-mode-p 'leetcode-versed-browse-mode)
                              (equal profile
                                     (plist-get leetcode-versed-browse--data :profile)))
                     (setq leetcode-versed-browse--data data
                           leetcode-versed-browse--error nil)
                     (leetcode-versed-browse--redraw))))))))
       (lambda (reason)
         (dolist (buffer buffers)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (when (eq token leetcode-versed-browse--pending)
                 (setq leetcode-versed-browse--pending nil)
                 (when (and show-error
                            (equal profile leetcode-versed-profile)
                            (derived-mode-p 'leetcode-versed-browse-mode)
                            (equal profile
                                   (plist-get leetcode-versed-browse--data :profile)))
                   (setq leetcode-versed-browse--error reason)
                   (leetcode-versed-browse--redraw)))))))))))

(defun leetcode-versed-browse--after-submission (_reply)
  "Update visible lists after judging, without stealing focus or reopening one."
  (leetcode-versed-browse--refresh-buffers
   (leetcode-versed-browse--eligible-buffers leetcode-versed-profile)
   leetcode-versed-profile))

(add-hook 'leetcode-versed-submission-result-hook #'leetcode-versed-browse--after-submission)

;;;###autoload
(defun leetcode-versed-dashboard ()
  "Show this profile's local progress, daily practice and recent attempts."
  (interactive)
  (leetcode-versed-browse--load #'leetcode-versed-dashboard-mode))

;;;###autoload
(defun leetcode-versed-problems (&optional level)
  "Browse the problem catalog, optionally restricted to quest LEVEL."
  (interactive)
  (leetcode-versed-browse--load #'leetcode-versed-problems-mode level))

;;;###autoload
(defun leetcode-versed-history ()
  "Open this profile's thirty most recent attempts."
  (interactive)
  (leetcode-versed-browse--load #'leetcode-versed-history-mode))

;;;###autoload
(defun leetcode-versed-resume ()
  "Reopen the most recently visited solution or offer the catalog."
  (interactive)
  (leetcode-versed--navigate
   "dashboard.get" nil
   (lambda (data)
     (let ((resume (plist-get data :resume)))
       (if (and (consp resume) (not (eq t (plist-get resume :archived))))
           (leetcode-versed--open-entry resume)
         (leetcode-versed-browse--show #'leetcode-versed-problems-mode data nil nil))))))

;;;###autoload
(defun leetcode-versed-daily ()
  "Open today's offline challenge, even if a displayed board is from yesterday."
  (interactive)
  (leetcode-versed--navigate
   "dashboard.get" nil
   (lambda (data)
     (leetcode-versed nil (plist-get (plist-get data :daily) :slug)))))

(provide 'leetcode-versed-dashboard)
;;; leetcode-versed-dashboard.el ends here
