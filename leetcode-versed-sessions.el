;;; leetcode-versed-sessions.el --- Offline interviews and virtual contests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Timed mock interviews and local virtual contests run strictly against
;; bundled offline fixtures.  Virtual scores are local only and never affect
;; official LeetCode ratings, auto-submit code or auto-open browser links.

;;; Code:

(require 'cl-lib)
(require 'leetcode-versed)
(require 'seq)
(require 'subr-x)
(require 'text-property-search)

(defconst leetcode-versed-sessions--official-contest-url
  "https://leetcode.com/contest/"
  "Official LeetCode contest page, opened only on explicit user action.")

(defconst leetcode-versed-sessions--fallback-slugs
  '("two-sum" "contains-duplicate" "valid-anagram" "valid-parentheses"
    "group-anagrams" "is-subsequence")
  "Bundled offline fixture slugs used if the snapshot has not loaded yet.")

(defvar-local leetcode-versed-sessions--data nil)
(defvar-local leetcode-versed-sessions--error nil)
(defvar-local leetcode-versed-sessions--received-at nil)
(defvar-local leetcode-versed-sessions--timer nil)
(defvar-local leetcode-versed-sessions--pending nil)

(defvar leetcode-versed-sessions-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (binding '(("n" . leetcode-versed-sessions-next)
                       ("p" . leetcode-versed-sessions-previous)
                       ("RET" . leetcode-versed-sessions-open)
                       ("i" . leetcode-versed-sessions-start-interview)
                       ("c" . leetcode-versed-sessions-start-contest)
                       ("R" . leetcode-versed-sessions-replay)
                       ("f" . leetcode-versed-sessions-finish)
                       ("g" . leetcode-versed-sessions-refresh)
                       ("o" . leetcode-versed-sessions-open-official-contest)
                       ("w" . leetcode-versed-sessions-open-official-contest)
                       ("D" . leetcode-versed-dashboard)
                       ("Q" . leetcode-versed-quests)
                       ("P" . leetcode-versed-problems)
                       ("q" . leetcode-versed-quit)))
      (define-key map (kbd (car binding)) (cdr binding)))
    map))

(define-derived-mode leetcode-versed-sessions-mode special-mode "Versed Sessions"
  "Run offline timed mock interviews and local virtual contests."
  (hl-line-mode 1)
  (visual-line-mode 1)
  (add-hook 'kill-buffer-hook #'leetcode-versed-sessions--cancel-timer nil t))

(defun leetcode-versed-sessions--cancel-timer ()
  "Stop this buffer's local countdown timer if active."
  (when (timerp leetcode-versed-sessions--timer)
    (cancel-timer leetcode-versed-sessions--timer))
  (setq leetcode-versed-sessions--timer nil))

(defun leetcode-versed-sessions--disconnect (reason)
  "Stop timers on disconnect and show REASON on cached active sessions."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'leetcode-versed-sessions--timer buffer)
      (with-current-buffer buffer
        (leetcode-versed-sessions--cancel-timer)
        (setq leetcode-versed-sessions--error (concat reason " · g to refresh"))
        (when (get-buffer-window buffer t)
          (leetcode-versed-sessions--redraw))))))

(add-hook 'leetcode-versed-rpc-disconnected-hook #'leetcode-versed-sessions--disconnect)

(defun leetcode-versed-sessions--check-profile ()
  "Guard against acting on a sessions view left open after switching profiles."
  (when (and leetcode-versed-sessions--data
             (not (equal leetcode-versed-profile
                         (plist-get leetcode-versed-sessions--data :profile))))
    (user-error "Profile changed.  Restart the core and refresh with g")))

(defun leetcode-versed-sessions--format-duration (seconds)
  "Format SECONDS as a compact human-readable duration."
  (let* ((secs (max 0 (truncate seconds)))
         (hours (/ secs 3600))
         (mins (/ (% secs 3600) 60))
         (rem (% secs 60)))
    (cond ((and (> hours 0) (= rem 0) (= mins 0)) (format "%dh" hours))
          ((and (> hours 0) (= rem 0)) (format "%dh %dm" hours mins))
          ((> hours 0) (format "%dh %02dm %02ds" hours mins rem))
          ((and (> mins 0) (= rem 0)) (format "%dm" mins))
          ((> mins 0) (format "%dm %02ds" mins rem))
          (t (format "%ds" rem)))))

(defun leetcode-versed-sessions--format-clock (seconds)
  "Format SECONDS as MM:SS or HH:MM:SS for countdowns and finish times."
  (let* ((secs (max 0 (truncate seconds)))
         (hours (/ secs 3600))
         (mins (/ (% secs 3600) 60))
         (rem (% secs 60)))
    (if (> hours 0)
        (format "%02d:%02d:%02d" hours mins rem)
      (format "%02d:%02d" mins rem))))

(defun leetcode-versed-sessions--remaining (active)
  "Compute live remaining seconds for ACTIVE since the last core snapshot."
  (let* ((base (or (plist-get active :remainingSeconds) 0))
         (since (if leetcode-versed-sessions--received-at
                    (max 0 (floor (- (float-time) leetcode-versed-sessions--received-at)))
                  0)))
    (max 0 (- base since))))

(defun leetcode-versed-sessions--item (id props &rest content)
  "Insert a selectable row with stable ID, extra PROPS and styled CONTENT."
  (let ((start (point)))
    (insert "  ")
    (apply #'insert content)
    (insert "\n")
    (add-text-properties
     start (point)
     (append (list 'versed-id id 'mouse-face 'highlight) props))))

(defun leetcode-versed-sessions-next ()
  "Move to the next selectable exercise or history row."
  (interactive)
  (when-let* ((match (text-property-search-forward 'versed-id nil nil t)))
    (goto-char (prop-match-beginning match))))

(defun leetcode-versed-sessions-previous ()
  "Move to the previous selectable exercise or history row."
  (interactive)
  (beginning-of-line)
  (text-property-search-backward 'versed-id nil nil t))

(defun leetcode-versed-sessions--available-slugs ()
  "Return the available offline fixture slugs from cached data or defaults."
  (let ((problems (plist-get leetcode-versed-sessions--data :availableProblems)))
    (if (and (sequencep problems) (not (seq-empty-p problems)))
        (seq-map (lambda (problem) (plist-get problem :slug)) problems)
      leetcode-versed-sessions--fallback-slugs)))

(defun leetcode-versed-sessions--read-problems (prompt default-slugs)
  "Prompt with PROMPT for offline fixture slugs, defaulting to DEFAULT-SLUGS."
  (let* ((available (leetcode-versed-sessions--available-slugs))
         (defaults (seq-filter (lambda (slug) (member slug available)) default-slugs))
         (default-str (mapconcat #'identity (or defaults (seq-take available 2)) ","))
         (selected (completing-read-multiple
                    (format "%s (comma-separated, default %s): " prompt default-str)
                    available nil t nil nil default-str))
         (unique (delete-dups (seq-filter (lambda (s) (not (string-empty-p s)))
                                          (mapcar #'string-trim selected)))))
    (when (null unique)
      (user-error "Choose at least one offline fixture problem"))
    unique))

(defun leetcode-versed-sessions--read-duration (default-minutes)
  "Prompt for a session duration in minutes, defaulting to DEFAULT-MINUTES."
  (let ((minutes (read-number "Duration in minutes (1-240): " default-minutes)))
    (unless (and (numberp minutes) (>= minutes 1) (<= minutes 240)
                 (= minutes (truncate minutes)))
      (user-error "Choose a whole number of minutes between 1 and 240"))
    (truncate minutes)))

(defun leetcode-versed-sessions--score-summary (score)
  "Format the local virtual SCORE plist concisely."
  (let* ((solved (or (plist-get score :solvedCount) 0))
         (total (or (plist-get score :totalProblems) 0))
         (points (or (plist-get score :points) 0))
         (max-points (or (plist-get score :maxPoints) 0))
         (wrong (or (plist-get score :wrongAttempts) 0))
         (penalty (or (plist-get score :penaltySeconds) 0))
         (finish (plist-get score :finishTimeSeconds))
         (pending (or (plist-get score :pendingSubmissions) 0)))
    (concat
     (if (and (integerp points) (integerp max-points))
         (format "Local score %d/%d pts (%d/%d solved)" points max-points solved total)
       (format "Local score %d/%d solved · points unavailable (archived problem)" solved total))
     (if (integerp finish)
         (format " · Time %s" (leetcode-versed-sessions--format-clock finish))
       "")
     (if (> wrong 0)
         (format " (+%s penalty, %d wrong)"
                 (leetcode-versed-sessions--format-duration penalty) wrong)
       "")
     (if (> pending 0)
         (format " · %d judging" pending)
       ""))))

(defun leetcode-versed-sessions--render-active (active)
  "Render the ACTIVE timed session section."
  (let* ((kind (if (equal (plist-get active :kind) "contest")
                   "Virtual Contest" "Mock Interview"))
         (title (plist-get active :title))
         (contest-title (plist-get active :contestTitle))
         (replay-of (plist-get active :replayOfId))
         (duration (or (plist-get active :durationSeconds) 0))
         (remaining (leetcode-versed-sessions--remaining active))
         (score (plist-get active :score))
         (compact (< (window-body-width) 72)))
    (insert "\n  " (propertize "Active session" 'face 'bold)
            "  ·  " (propertize kind 'face 'font-lock-keyword-face)
            (if (integerp replay-of)
                (propertize (format "  ·  Local replay #%d" replay-of) 'face 'shadow)
              "")
            "\n  " (propertize title 'face 'bold))
    (when (and (stringp contest-title) (not (string-empty-p contest-title))
               (not (equal contest-title title)))
      (insert (propertize (format "  (%s)" contest-title) 'face 'shadow)))
    (insert "\n  "
            (propertize
             (if (> remaining 0)
                 (format "Remaining %s" (leetcode-versed-sessions--format-clock remaining))
               "Time elapsed · g to refresh scores")
             'face (cond ((= remaining 0) 'error)
                         ((<= remaining 300) 'warning)
                         (t 'success)))
            "  ·  Duration " (leetcode-versed-sessions--format-duration duration)
            (if compact "\n  " "  ·  ")
            (leetcode-versed-sessions--score-summary score)
            "\n\n")
    (seq-doseq (problem (plist-get active :problems))
      (let* ((solved (eq t (plist-get problem :solved)))
             (pending (or (plist-get problem :pendingSubmissions) 0))
             (wrong (or (plist-get problem :wrongAttempts) 0))
             (elapsed (plist-get problem :solveElapsedSeconds))
             (badge (cond (solved (propertize "[x]" 'face 'success))
                          ((> pending 0) (propertize "[…]" 'face 'warning))
                          (t "[ ]"))))
        (leetcode-versed-sessions--item
         (list 'problem (plist-get active :id) (plist-get problem :slug))
         (list 'versed-problem problem)
         "  " badge
         (format " Q%d  %4d  %s"
                 (or (plist-get problem :position) 0)
                 (or (plist-get problem :id) 0)
                 (plist-get problem :title))
         (propertize (if (eq t (plist-get problem :archived))
                         "  ·  Points unavailable"
                       (format "  ·  %s (%d pts)"
                               (plist-get problem :difficulty)
                               (or (plist-get problem :points) 0)))
                     'face 'shadow)
         (cond
          (solved
           (propertize
            (format "  ·  Solved +%s%s"
                    (leetcode-versed-sessions--format-clock (or elapsed 0))
                    (if (> wrong 0) (format " (%d wrong)" wrong) ""))
            'face 'success))
          ((> wrong 0)
           (propertize (format "  ·  %d wrong" wrong) 'face 'error))
          (t "")))))))

(defun leetcode-versed-sessions--render-history (history)
  "Render profile session HISTORY rows."
  (insert "\n  " (propertize "Profile history" 'face 'bold)
          (propertize "   (RET open exercise · R replay locally)" 'face 'shadow) "\n")
  (if (or (not (sequencep history)) (seq-empty-p history))
      (insert "    No completed sessions yet.  Press i for a mock interview or c for a virtual contest.\n")
    (seq-doseq (entry history)
      (let* ((id (plist-get entry :id))
             (kind (if (equal (plist-get entry :kind) "contest") "Contest" "Interview"))
             (state (plist-get entry :state))
             (ended-early (eq t (plist-get entry :endedEarly)))
             (started (plist-get entry :startedAt))
             (duration (or (plist-get entry :durationSeconds) 0))
             (replay-of (plist-get entry :replayOfId))
             (score (plist-get entry :score))
             (compact (< (window-body-width) 72)))
        (leetcode-versed-sessions--item
         (list 'history id)
         (list 'versed-session entry)
         (propertize (if (integerp started)
                         (format-time-string "%Y-%m-%d %H:%M" started)
                       "—")
                     'face 'shadow)
         "  " (propertize (plist-get entry :title) 'face 'bold)
         "  ·  " kind
         (if (integerp replay-of) (format " (replay #%d)" replay-of) "")
         (if compact "\n      " "  ·  ")
         (leetcode-versed-sessions--format-duration duration)
         "  ·  "
         (propertize (if ended-early "Finished early" (capitalize (or state "done")))
                     'face (if ended-early 'font-lock-type-face 'shadow))
         "\n      "
         (leetcode-versed-sessions--score-summary score))))))

(defun leetcode-versed-sessions--sync-timer ()
  "Run the local countdown only while there is time left."
  (leetcode-versed-sessions--cancel-timer)
  (let ((active (plist-get leetcode-versed-sessions--data :active)))
    (when (and (consp active) (> (leetcode-versed-sessions--remaining active) 0))
      (setq leetcode-versed-sessions--timer
            (run-at-time 1 1 #'leetcode-versed-sessions--tick (current-buffer))))))

(defun leetcode-versed-sessions--redraw ()
  "Render at the displayed width and window point without changing focus."
  (if-let* ((window (get-buffer-window (current-buffer) t)))
      (with-selected-window window (leetcode-versed-sessions--render))
    (leetcode-versed-sessions--render)))

(defun leetcode-versed-sessions--update (data &optional error-text)
  "Apply DATA or ERROR-TEXT to the current view without navigating."
  (setq leetcode-versed-sessions--pending nil
        leetcode-versed-sessions--error error-text)
  (when data
    (setq leetcode-versed-sessions--data data
          leetcode-versed-sessions--received-at (float-time)))
  (leetcode-versed-sessions--redraw)
  (when data (leetcode-versed-sessions--sync-timer)))

(defun leetcode-versed-sessions--in-place (&optional finish-id)
  "Refresh this view or finish FINISH-ID without interrupting navigation."
  (let ((buffer (current-buffer))
        (profile leetcode-versed-profile)
        (token (gensym "session-")))
    (setq leetcode-versed-sessions--pending token)
    (cl-labels ((apply-result (data error-text)
                  (when (and (buffer-live-p buffer)
                             (equal leetcode-versed-profile profile)
                             (eq token (buffer-local-value 'leetcode-versed-sessions--pending buffer)))
                    (with-current-buffer buffer
                      (leetcode-versed-sessions--update data error-text)))))
      (leetcode-versed-rpc-request
       (if finish-id "sessions.finish" "sessions.get")
       (when finish-id (list :sessionId finish-id))
       (lambda (data)
         (when (equal profile (plist-get data :profile))
           (when (and finish-id (equal profile leetcode-versed-profile))
             (leetcode-versed--clear-draft-clocks profile))
           (apply-result data nil)))
       (lambda (reason) (apply-result nil reason))))))

(defun leetcode-versed-sessions--tick (buffer)
  "Update the countdown in BUFFER, refreshing visible scores once on expiry."
  (when (and (buffer-live-p buffer)
             (buffer-local-value 'leetcode-versed-sessions--timer buffer))
    (with-current-buffer buffer
      (let ((active (plist-get leetcode-versed-sessions--data :active)))
        (cond
         ((or (not (consp active))
              (not (equal leetcode-versed-profile (plist-get leetcode-versed-sessions--data :profile))))
          (leetcode-versed-sessions--cancel-timer))
         ((zerop (leetcode-versed-sessions--remaining active))
          (leetcode-versed-sessions--cancel-timer)
          (leetcode-versed-sessions--redraw)
          (when (and (get-buffer-window buffer t) (not leetcode-versed-sessions--pending))
            (leetcode-versed-sessions--in-place)))
         ((get-buffer-window buffer t)
          (leetcode-versed-sessions--redraw)))))))

(defun leetcode-versed-sessions--render ()
  "Redraw the sessions buffer from cached data, preserving row selection."
  (let ((inhibit-read-only t)
        (id (get-text-property (point) 'versed-id))
        (offset (- (point) (line-beginning-position)))
        (window (get-buffer-window (current-buffer) (selected-frame)))
        (data leetcode-versed-sessions--data))
    (let ((start (and window (window-start window))))
      (erase-buffer)
      (when leetcode-versed-sessions--error
        (insert (propertize
                 (replace-regexp-in-string "^" "  " leetcode-versed-sessions--error)
                 'face 'error)
                "\n  Press g to retry or M-x leetcode-versed-restart.\n\n"))
      (when data
        (insert "  " (propertize "Interviews & Virtual Contests" 'face 'bold)
                "   ·   Offline fixtures only\n"
                (propertize
                 (format "  Profile %s   ·   Updated %s   ·   Local virtual scores only\n"
                         (plist-get data :profile)
                         (if (integerp (plist-get data :refreshedAt))
                             (format-time-string "%H:%M:%S" (plist-get data :refreshedAt))
                           "—"))
                 'face 'shadow)
                (propertize
                 (concat "  Official LeetCode ratings are never affected.\n"
                         (if leetcode-versed-tracking-only
                             "  Tracking only. In a draft, C-c C-y copies code for manual paste.\n"
                           "  In a draft, C-c C-s checks the local suite. C-c C-y copies code.\n"))
                 'face 'shadow))
        (let ((active (plist-get data :active)))
          (if (consp active)
              (leetcode-versed-sessions--render-active active)
            (insert "\n  " (propertize "No active session" 'face 'bold) "\n"
                    "    Press i to start a timed mock interview or c for a virtual/past contest.\n")
            (unless leetcode-versed-tracking-only
              (insert "    Only local suite checks started during the session count.\n"
                      "    Results still count if they arrive after time runs out.\n"))))
        (leetcode-versed-sessions--render-history (plist-get data :history)))
      (insert (propertize
               (concat "\n  i Mock interview   c Virtual/past contest   R Replay past   f Finish early\n"
                       "  n/p Move   RET Open exercise   g Refresh   w Official contests web   q Quit\n"
                       "  D Dashboard   Q Quests   P Problems\n")
               'face 'shadow))
      (goto-char (point-min))
      (if-let* ((row (and id (text-property-search-forward 'versed-id id #'equal t))))
          (progn
            (goto-char (prop-match-beginning row))
            (forward-char (min offset (- (line-end-position) (point))))
            (when (and start (<= start (point))) (set-window-start window start t)))
        (goto-char (point-min))
        (leetcode-versed-sessions-next))
      (set-buffer-modified-p nil))))

(defun leetcode-versed-sessions--show (data &optional error-text)
  "Display DATA or ERROR-TEXT in this frame's sessions buffer."
  (let ((buffer (leetcode-versed--frame-buffer 'leetcode-versed-sessions "*Versed Sessions*")))
    (leetcode-versed--list-window buffer #'leetcode-versed-sessions-mode)
    (unless (equal (plist-get leetcode-versed-sessions--data :profile) leetcode-versed-profile)
      (setq leetcode-versed-sessions--data nil))
    (leetcode-versed-sessions--update data error-text)))

;;;###autoload
(defun leetcode-versed-sessions ()
  "Open or refresh offline mock interviews and virtual contests."
  (interactive)
  (leetcode-versed--navigate
   "sessions.get" nil
   #'leetcode-versed-sessions--show
   (lambda (error-text) (leetcode-versed-sessions--show nil error-text))))

(defun leetcode-versed-sessions-refresh ()
  "Refresh the current profile's active session, countdown and local scores."
  (interactive)
  (leetcode-versed-sessions))

(defun leetcode-versed-sessions-start-interview (problems duration-minutes &optional title)
  "Start an offline mock interview with PROBLEMS for DURATION-MINUTES.
Optional TITLE labels the session in local profile history."
  (interactive
   (progn
     (leetcode-versed-sessions--check-profile)
     (list (leetcode-versed-sessions--read-problems
            "Interview fixture problems" '("two-sum" "valid-parentheses"))
           (leetcode-versed-sessions--read-duration 45)
           (read-string "Interview title (optional): "))))
  (leetcode-versed-sessions--check-profile)
  (let* ((trimmed-title (and (stringp title) (string-trim title)))
         (params (append (list :kind "interview"
                               :problems (vconcat problems)
                               :durationSeconds (* (truncate duration-minutes) 60))
                         (when (and trimmed-title (not (string-empty-p trimmed-title)))
                           (list :title trimmed-title)))))
    (leetcode-versed--navigate "sessions.start" params #'leetcode-versed-sessions--show)))

(defun leetcode-versed-sessions-start-contest (problems duration-minutes &optional contest-title)
  "Start a local virtual contest with PROBLEMS for DURATION-MINUTES.
Optional CONTEST-TITLE records a user-entered past contest title locally."
  (interactive
   (progn
     (leetcode-versed-sessions--check-profile)
     (let ((ct (read-string "Past contest title (optional, e.g. Weekly Contest 400): ")))
       (list (leetcode-versed-sessions--read-problems
              "Contest fixture problems"
              '("contains-duplicate" "two-sum" "valid-anagram" "group-anagrams"))
             (leetcode-versed-sessions--read-duration 90)
             ct))))
  (leetcode-versed-sessions--check-profile)
  (let* ((trimmed (and (stringp contest-title) (string-trim contest-title)))
         (params (append (list :kind "contest"
                               :problems (vconcat problems)
                               :durationSeconds (* (truncate duration-minutes) 60))
                         (when (and trimmed (not (string-empty-p trimmed)))
                           (list :contestTitle trimmed)))))
    (leetcode-versed--navigate "sessions.start" params #'leetcode-versed-sessions--show)))

(defun leetcode-versed-sessions--pick-history-id ()
  "Return the session ID at point or prompt from this profile's history."
  (let ((at-point (get-text-property (point) 'versed-session)))
    (if (consp at-point)
        (plist-get at-point :id)
      (let* ((history (plist-get leetcode-versed-sessions--data :history))
             (choices (seq-map
                       (lambda (entry)
                         (cons (format "#%d  %s (%s, %s)"
                                       (plist-get entry :id)
                                       (plist-get entry :title)
                                       (plist-get entry :kind)
                                       (leetcode-versed-sessions--format-duration
                                        (or (plist-get entry :durationSeconds) 0)))
                               (plist-get entry :id)))
                       history)))
        (unless choices
          (user-error "No past sessions to replay yet"))
        (cdr (assoc (completing-read "Replay local session: " choices nil t) choices))))))

(defun leetcode-versed-sessions-replay (session-id &optional duration-minutes)
  "Start a local replay of past SESSION-ID in the current profile.
With prefix argument or DURATION-MINUTES, override the original duration."
  (interactive
   (progn
     (leetcode-versed-sessions--check-profile)
     (list (leetcode-versed-sessions--pick-history-id)
           (when current-prefix-arg
             (leetcode-versed-sessions--read-duration 90)))))
  (leetcode-versed-sessions--check-profile)
  (let ((params (append (list :replaySessionId session-id)
                        (when duration-minutes
                          (list :durationSeconds (* (truncate duration-minutes) 60))))))
    (leetcode-versed--navigate "sessions.start" params #'leetcode-versed-sessions--show)))

(defun leetcode-versed-sessions-finish ()
  "Finish the active timed session early after explicit confirmation."
  (interactive)
  (leetcode-versed-sessions--check-profile)
  (let ((active (plist-get leetcode-versed-sessions--data :active)))
    (unless (consp active)
      (user-error "No active session to finish"))
    (when (y-or-n-p (format "Finish active session \"%s\" early? " (plist-get active :title)))
      (leetcode-versed-sessions--in-place (plist-get active :id)))))

(defun leetcode-versed-sessions-open ()
  "Jump to the offline fixture exercise selected at point."
  (interactive)
  (leetcode-versed-sessions--check-profile)
  (let ((problem (get-text-property (point) 'versed-problem))
        (session (get-text-property (point) 'versed-session)))
    (cond
     ((consp problem)
      (leetcode-versed--open-entry problem))
     ((consp session)
      (let* ((problems (seq-remove (lambda (p) (eq t (plist-get p :archived)))
                                   (plist-get session :problems)))
             (choices (seq-map (lambda (p)
                                 (cons (format "Q%d  %s (%s)"
                                               (or (plist-get p :position) 0)
                                               (plist-get p :title)
                                               (plist-get p :slug))
                                       (plist-get p :slug)))
                               problems)))
        (unless choices
          (user-error "No exercises in this session are currently available"))
        (let ((slug (if (= (length choices) 1)
                        (cdar choices)
                      (cdr (assoc (completing-read "Open exercise: " choices nil t) choices)))))
          (leetcode-versed nil slug))))
     (t
      (user-error "Choose a problem or past session with n or p")))))

(defun leetcode-versed-sessions-open-official-contest ()
  "Explicitly open the official LeetCode contest page in a browser.
Local Versed fixtures and virtual scores never affect official ratings."
  (interactive)
  (let ((url (or (let ((from-core (plist-get leetcode-versed-sessions--data :contestUrl)))
                   (and (equal from-core leetcode-versed-sessions--official-contest-url)
                        from-core))
                 leetcode-versed-sessions--official-contest-url)))
    (when (y-or-n-p
           (format "Open %s in your browser? Local Versed scores do not affect official ratings. "
                   url))
      (browse-url url))))

(defun leetcode-versed-sessions--after-submission (_reply)
  "Refresh visible sessions, including a side window beside a draft."
  (dolist (frame (frame-list))
    (let ((buffer (frame-parameter frame 'leetcode-versed-sessions)))
      (when (and (buffer-live-p buffer) (get-buffer-window buffer frame))
        (with-current-buffer buffer
          (when (and (not leetcode-versed-sessions--pending)
                     (equal leetcode-versed-profile (plist-get leetcode-versed-sessions--data :profile)))
            (leetcode-versed-sessions--in-place)))))))

(add-hook 'leetcode-versed-submission-result-hook #'leetcode-versed-sessions--after-submission)

(provide 'leetcode-versed-sessions)
;;; leetcode-versed-sessions.el ends here
