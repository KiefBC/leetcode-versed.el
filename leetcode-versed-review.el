;;; leetcode-versed-review.el --- Offline review, streaks and challenges -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Offline review schedule, streaks, activity calendar, topic weaknesses,
;; local badges and a weekly boss challenge derived from local attempts.

;;; Code:

(require 'leetcode-versed)
(require 'seq)
(require 'subr-x)
(require 'text-property-search)

(defcustom leetcode-versed-review-schedule '(1 3 7 14)
  "Positive review intervals in days after each distinct accepted solve date.
Passed to the local core when refreshing the review view."
  :type '(repeat (integer :tag "Days"))
  :group 'leetcode-versed)

(defvar-local leetcode-versed-review--data nil)
(defvar-local leetcode-versed-review--error nil)
(defvar-local leetcode-versed-review--pending nil)

(defvar leetcode-versed-review-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (binding '(("n" . leetcode-versed-review-next)
                       ("p" . leetcode-versed-review-previous)
                       ("RET" . leetcode-versed-review-open)
                       ("r" . leetcode-versed-review-start-due)
                       ("b" . leetcode-versed-review-start-boss)
                       ("g" . leetcode-versed-review-refresh)
                       ("D" . leetcode-versed-dashboard)
                       ("P" . leetcode-versed-problems)
                       ("Q" . leetcode-versed-quests)
                       ("q" . leetcode-versed-quit)))
      (define-key map (kbd (car binding)) (cdr binding)))
    map))

(define-derived-mode leetcode-versed-review-mode special-mode "Versed Review"
  "Inspect offline review schedule, streaks, weaknesses and boss challenges."
  (hl-line-mode 1)
  (visual-line-mode 1))

(defun leetcode-versed-review--schedule-vector ()
  "Validate `leetcode-versed-review-schedule' and return a JSON array vector."
  (let ((items (if (vectorp leetcode-versed-review-schedule)
                   (append leetcode-versed-review-schedule nil)
                 leetcode-versed-review-schedule)))
    (unless (and (listp items) (<= 1 (length items) 32)
                 (seq-every-p (lambda (n) (and (integerp n) (<= 1 n 3650))) items))
      (user-error
       "Set `leetcode-versed-review-schedule' to 1-32 positive day intervals"))
    (vconcat items)))

(defun leetcode-versed-review--check-profile ()
  "Guard against acting on a previous profile's review view."
  (when (and leetcode-versed-review--data
             (not (equal leetcode-versed-profile
                         (plist-get leetcode-versed-review--data :profile))))
    (user-error "Profile changed. Restart the core and refresh with g")))

(defun leetcode-versed-review--item (id slug &rest content)
  "Insert a selectable row with stable ID, problem SLUG and styled CONTENT."
  (let ((start (point)))
    (insert "  ")
    (apply #'insert content)
    (insert "\n")
    (add-text-properties start (point)
                         (list 'versed-review-id id
                               'versed-review-slug slug
                               'mouse-face 'highlight))))

(defun leetcode-versed-review-next ()
  "Move to the next selectable problem row."
  (interactive)
  (when-let* ((match (text-property-search-forward 'versed-review-id nil nil t)))
    (goto-char (prop-match-beginning match))))

(defun leetcode-versed-review-previous ()
  "Move to the previous selectable problem row."
  (interactive)
  (beginning-of-line)
  (text-property-search-backward 'versed-review-id nil nil t))

(defun leetcode-versed-review-open ()
  "Open the selected review, topic recommendation or boss stage."
  (interactive)
  (leetcode-versed-review--check-profile)
  (let ((slug (get-text-property (point) 'versed-review-slug)))
    (unless (and (stringp slug) (not (string-empty-p slug)))
      (user-error "Choose a problem row with n or p"))
    (leetcode-versed nil slug)))

(defun leetcode-versed-review-start-due ()
  "Open the most overdue review problem."
  (interactive)
  (leetcode-versed-review--check-profile)
  (let* ((due (plist-get leetcode-versed-review--data :due))
         (first (and (sequencep due) (> (length due) 0) (elt due 0)))
         (slug (and first (plist-get first :slug))))
    (unless (stringp slug)
      (user-error "No reviews are due right now"))
    (leetcode-versed nil slug)))

(defun leetcode-versed-review-start-boss ()
  "Open the next incomplete stage of the local boss challenge."
  (interactive)
  (leetcode-versed-review--check-profile)
  (let* ((boss (plist-get leetcode-versed-review--data :boss))
         (next (plist-get boss :nextSlug))
         (stages (plist-get boss :stages))
         (fallback (and (sequencep stages) (> (length stages) 0)
                        (plist-get (elt stages 0) :slug)))
         (slug (if (stringp next) next fallback)))
    (unless (stringp slug)
      (user-error "No local boss challenge available"))
    (leetcode-versed nil slug)))

(defun leetcode-versed-review--section (title &optional detail)
  "Insert a section heading with TITLE and optional muted DETAIL."
  (let ((narrow (< (window-body-width) 60)))
    (insert "\n  " (propertize title 'face 'bold)
            (cond ((null detail) "")
                  ((and narrow (> (+ (length title) (length detail) 7) 52))
                   (concat "\n    " (propertize detail 'face 'shadow)))
                  (t (propertize (concat "   ·   " detail) 'face 'shadow)))
            "\n")))

(defun leetcode-versed-review--render-header (data)
  "Render the profile summary, XP and streak counters from DATA."
  (let* ((stats (plist-get data :stats))
         (schedule (plist-get data :schedule))
         (narrow (< (window-body-width) 60)))
    (insert "  " (propertize "Review & Progress" 'face 'bold)
            "   ·   Offline practice\n"
            (propertize
             (format "  %s  ·  %s  ·  %d XP  ·  %d/%d solved\n"
                     (plist-get data :profile)
                     (plist-get data :today)
                     (plist-get data :xp)
                     (plist-get data :solved)
                     (plist-get data :totalProblems))
             'face 'shadow)
            (format "  Streak %dd (best %dd)%sAcc %d%% (%d/%d)%sRuns %d\n"
                    (plist-get data :streak)
                    (plist-get data :longestStreak)
                    (if narrow "\n  " "  ·  ")
                    (or (plist-get stats :acceptanceRate) 0)
                    (or (plist-get stats :acceptedSubmissions) 0)
                    (or (plist-get stats :submissions) 0)
                    (if narrow "  ·  " "  ·  ")
                    (or (plist-get stats :runs) 0)))
    (when (sequencep schedule)
      (insert (propertize
               (format "  Schedule: %s days\n"
                       (mapconcat #'number-to-string schedule ", "))
               'face 'shadow)))))

(defun leetcode-versed-review--render-due (data)
  "Render due and upcoming spaced reviews from DATA."
  (let ((due (plist-get data :due))
        (upcoming (plist-get data :upcoming)))
    (leetcode-versed-review--section
     "Due reviews" (format "%d due" (length due)))
    (if (seq-empty-p due)
        (insert "    All caught up. No reviews due today.\n")
      (seq-doseq (item due)
        (let* ((overdue (plist-get item :overdueDays))
               (timing (if (> overdue 0)
                           (propertize (format "%dd overdue" overdue) 'face 'warning)
                         (propertize "Due today" 'face 'font-lock-keyword-face))))
          (leetcode-versed-review--item
           (cons 'due (plist-get item :slug))
           (plist-get item :slug)
           (format "  %s" (plist-get item :title))
           (if (< (window-body-width) 60) "\n      " "  ·  ")
           timing
           (propertize (format "  ·  step %d (%dd)"
                               (plist-get item :step)
                               (plist-get item :intervalDays))
                       'face 'shadow)))))
    (unless (seq-empty-p upcoming)
      (insert (propertize "    Upcoming:\n" 'face 'shadow))
      (seq-doseq (item (seq-take upcoming 5))
        (leetcode-versed-review--item
         (cons 'upcoming (plist-get item :slug))
         (plist-get item :slug)
         (format "  %s" (plist-get item :title))
         (propertize (format "  ·  in %dd (%s)"
                             (plist-get item :dueInDays)
                             (plist-get item :dueOn))
                     'face 'shadow))))))

(defun leetcode-versed-review--render-boss (data)
  "Render the playable weekly local boss challenge from DATA."
  (let* ((boss (plist-get data :boss))
         (defeated (eq t (plist-get boss :defeated))))
    (when boss
      (leetcode-versed-review--section
       (or (plist-get boss :title) "Boss Challenge")
       (format "%d/%d  ·  %s..%s"
               (plist-get boss :completedStages)
               (plist-get boss :totalStages)
               (plist-get boss :startsOn)
               (plist-get boss :endsOn)))
      (when defeated
        (insert "    " (propertize "Boss defeated this week!" 'face 'success) "\n"))
      (seq-doseq (stage (plist-get boss :stages))
        (let ((done (eq t (plist-get stage :completed))))
          (leetcode-versed-review--item
           (cons 'boss (plist-get stage :slug))
           (plist-get stage :slug)
           (if done (propertize "[x]" 'face 'success) "[ ]")
           (format "  %d. %-8s  %s"
                   (plist-get stage :stage)
                   (plist-get stage :role)
                   (plist-get stage :title))
           (propertize (concat "  ·  " (plist-get stage :difficulty)) 'face 'shadow)))))))

(defun leetcode-versed-review--render-calendar (data)
  "Render the recent 28-day calendar of distinct solved problems from DATA."
  (let* ((days (append (plist-get data :calendar) nil))
         (len (length days)))
    (leetcode-versed-review--section
     "Recent calendar"
     (when (> len 0)
       (format "%s to %s"
               (plist-get (car days) :date)
               (plist-get (car (last days)) :date))))
    (if (= len 0)
        (insert "    No calendar data.\n")
      (let ((index 0))
        (while (< index len)
          (let* ((chunk (seq-subseq days index (min (+ index 7) len)))
                 (start-date (substring (plist-get (car chunk) :date) 5)))
            (insert "    " (propertize start-date 'face 'shadow) "  ")
            (dolist (day chunk)
              (let ((solved (or (plist-get day :problems) 0))
                    (subs (or (plist-get day :submissions) 0)))
                (insert
                 (cond ((>= solved 2) (propertize "# " 'face 'success))
                       ((= solved 1) (propertize "o " 'face 'success))
                       ((> subs 0) (propertize "- " 'face 'error))
                       (t (propertize ". " 'face 'shadow))))))
            (insert "\n"))
          (setq index (+ index 7)))
        (insert (propertize "    . none  - failed  o 1 solve  # 2+ solves\n" 'face 'shadow))))))

(defun leetcode-versed-review--render-weaknesses (data)
  "Render topic weaknesses with selectable practice recommendations from DATA."
  (let ((weaknesses (plist-get data :weaknesses)))
    (leetcode-versed-review--section "Topic weaknesses")
    (if (seq-empty-p weaknesses)
        (insert "    No topic data yet.\n")
      (seq-doseq (entry weaknesses)
        (let* ((rec (plist-get entry :recommended))
               (slug (and (listp rec) (plist-get rec :slug)))
               (acc (plist-get entry :accuracy))
               (status (plist-get entry :status))
               (face (pcase status
                       ("weak" 'error)
                       ("strong" 'success)
                       ("improving" 'font-lock-type-face)
                       (_ 'shadow)))
               (summary (format "%d/%d solved%s"
                                (plist-get entry :solved)
                                (plist-get entry :total)
                                (if (integerp acc)
                                    (format " · %d%% acc" acc)
                                  " · untried"))))
          (if (stringp slug)
              (leetcode-versed-review--item
               (cons 'topic (plist-get entry :topic))
               slug
               (format "  %-10s  " (plist-get entry :topic))
               (propertize (capitalize status) 'face face)
               (if (< (window-body-width) 60) "\n      " "  ·  ")
               (propertize summary 'face 'shadow))
            (insert (format "    %-10s  %s\n" (plist-get entry :topic) summary))))))))

(defun leetcode-versed-review--render-badges (data)
  "Render local badges and progress from DATA."
  (let ((badges (plist-get data :badges)))
    (leetcode-versed-review--section
     "Local badges"
     (format "%d/%d earned"
             (seq-count (lambda (b) (eq t (plist-get b :earned))) badges)
             (length badges)))
    (seq-doseq (badge badges)
      (let ((earned (eq t (plist-get badge :earned))))
        (insert "    "
                (if earned (propertize "[*]" 'face 'success) "[ ]")
                " " (propertize (plist-get badge :title)
                                'face (if earned 'bold 'shadow))
                (propertize (format " (%d/%d)"
                                    (plist-get badge :progress)
                                    (plist-get badge :target))
                            'face 'shadow)
                "\n")))))

(defun leetcode-versed-review--render ()
  "Redraw the review buffer, preserving selected row and scroll position."
  (let ((inhibit-read-only t)
        (id (get-text-property (point) 'versed-review-id))
        (offset (- (point) (line-beginning-position)))
        (window (if (eq (window-buffer) (current-buffer))
                    (selected-window)
                  (get-buffer-window (current-buffer) t)))
        (data leetcode-versed-review--data))
    (let ((start (and window (window-start window))))
      (erase-buffer)
      (when leetcode-versed-review--error
        (insert (propertize
                 (replace-regexp-in-string "^" "  " leetcode-versed-review--error)
                 'face 'error)
                "\n  Press g to retry or M-x leetcode-versed-restart.\n\n"))
      (when data
        (leetcode-versed-review--render-header data)
        (leetcode-versed-review--render-due data)
        (leetcode-versed-review--render-boss data)
        (leetcode-versed-review--render-calendar data)
        (leetcode-versed-review--render-weaknesses data)
        (leetcode-versed-review--render-badges data))
      (insert (propertize
               (concat "\n  n/p Move  RET Open  r Due  b Boss  g Refresh\n"
                       "  D Home  P Problems  Q Quests  q Quit\n")
               'face 'shadow))
      (goto-char (point-min))
      (if-let* ((row (and id (text-property-search-forward
                              'versed-review-id id #'equal t))))
          (progn
            (goto-char (prop-match-beginning row))
            (forward-char (min offset (- (line-end-position) (point))))
            (when (and start (<= start (point)))
              (set-window-start window start t)))
        (goto-char (point-min))
        (leetcode-versed-review-next))
      (set-buffer-modified-p nil))))

(defun leetcode-versed-review--redraw ()
  "Render at the displayed window point and width without changing focus."
  (cond
   ((eq (window-buffer) (current-buffer))
    (leetcode-versed-review--render))
   ((when-let* ((window (get-buffer-window (current-buffer) t)))
      (with-selected-window window (leetcode-versed-review--render))
      t))
   (t
    (leetcode-versed-review--render))))

(defun leetcode-versed-review--show (data error-text)
  "Display DATA or ERROR-TEXT in this frame's review buffer."
  (let ((buffer (leetcode-versed--frame-buffer 'leetcode-versed-review "*Versed Review*")))
    (leetcode-versed--list-window buffer #'leetcode-versed-review-mode)
    (setq leetcode-versed-review--pending nil)
    (unless (equal (plist-get leetcode-versed-review--data :profile)
                   leetcode-versed-profile)
      (setq leetcode-versed-review--data nil))
    (when data (setq leetcode-versed-review--data data))
    (setq leetcode-versed-review--error error-text)
    (leetcode-versed-review--render)))

(defun leetcode-versed-review--load ()
  "Request a fresh review snapshot using `leetcode-versed-review-schedule'."
  (let ((params (list :schedule (leetcode-versed-review--schedule-vector))))
    (when-let* ((buffer (frame-parameter nil 'leetcode-versed-review)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (setq leetcode-versed-review--pending nil))))
    (when (derived-mode-p 'leetcode-versed-review-mode)
      (setq leetcode-versed-review--pending nil))
    (leetcode-versed--navigate
     "review.get" params
     (lambda (data) (leetcode-versed-review--show data nil))
     (lambda (error-text) (leetcode-versed-review--show nil error-text)))))

(defun leetcode-versed-review-refresh ()
  "Refresh the offline review snapshot."
  (interactive)
  (leetcode-versed-review--load))

;;;###autoload
(defun leetcode-versed-review ()
  "Open or refresh the offline review, streak and boss challenge view."
  (interactive)
  (leetcode-versed-review--load))

(defun leetcode-versed-review--profile-matches-p (profile)
  "Return non-nil when the current review buffer belongs to PROFILE."
  (and (derived-mode-p 'leetcode-versed-review-mode)
       (equal profile (plist-get leetcode-versed-review--data :profile))
       (or (null leetcode-versed--view-profile)
           (equal profile leetcode-versed--view-profile))))

(defun leetcode-versed-review--eligible-buffers (profile)
  "Return visible review buffers matching PROFILE that can refresh in place."
  (let (targets)
    (dolist (frame (frame-list))
      (let ((selected (frame-selected-window frame))
            (navigating (frame-parameter frame 'leetcode-versed-request)))
        (dolist (window (window-list frame 'no-minibuf))
          (let ((buffer (window-buffer window)))
            (when (and (not (and (eq window selected) navigating))
                       (not (memq buffer targets))
                       (with-current-buffer buffer
                         (and (not leetcode-versed-review--pending)
                              (leetcode-versed-review--profile-matches-p profile))))
              (push buffer targets))))))
    (nreverse targets)))

(defun leetcode-versed-review--after-submission (_reply)
  "Refresh visible review views after judging without stealing focus."
  (let* ((profile leetcode-versed-profile)
         (targets (leetcode-versed-review--eligible-buffers profile))
         (params (and targets
                      (ignore-errors
                        (list :schedule (leetcode-versed-review--schedule-vector))))))
    (when params
      (let ((token (gensym "review-")))
        (dolist (buffer targets)
          (with-current-buffer buffer
            (setq leetcode-versed-review--pending token)))
        (leetcode-versed-rpc-request
         "review.get" params
         (lambda (data)
           (let ((ok (and (equal profile leetcode-versed-profile)
                          (equal profile (plist-get data :profile)))))
             (dolist (buffer targets)
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (when (eq token leetcode-versed-review--pending)
                     (setq leetcode-versed-review--pending nil)
                     (when (and ok
                                (get-buffer-window buffer t)
                                (leetcode-versed-review--profile-matches-p profile))
                       (setq leetcode-versed-review--data data
                             leetcode-versed-review--error nil)
                       (leetcode-versed-review--redraw))))))))
         (lambda (_reason)
           (dolist (buffer targets)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (when (eq token leetcode-versed-review--pending)
                   (setq leetcode-versed-review--pending nil)))))))))))

(add-hook 'leetcode-versed-submission-result-hook #'leetcode-versed-review--after-submission)

(provide 'leetcode-versed-review)
;;; leetcode-versed-review.el ends here
