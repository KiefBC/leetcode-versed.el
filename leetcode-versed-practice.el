;;; leetcode-versed-practice.el --- Personal practice tools -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'leetcode-versed)
(require 'leetcode-versed-dashboard)

(defvar org-link-parameters)
(declare-function org-link-set-parameters "ol" (type &rest parameters))
(declare-function org-link-make-regexps "ol" ())

;;;###autoload
(defun leetcode-versed-whoami ()
  "Identify the local player without accessing a browser or starting a core."
  (interactive)
  (message "Local profile %s · No LeetCode account connected" leetcode-versed-profile))

;;;###autoload
(defun leetcode-versed-switch-profile (name)
  "Open the dashboard for local player NAME, preserving drafts on switch."
  (interactive (list (read-string "Local profile: " nil nil leetcode-versed-profile)))
  (let ((case-fold-search nil))
    (unless (string-match-p "\\`[A-Za-z0-9_.-]\\{1,64\\}\\'" name)
      (user-error "Use 1–64 letters, digits, dots, underscores or hyphens")))
  (unless (equal name leetcode-versed-profile)
    (when leetcode-versed--active-attempts
      (user-error "Finish or cancel the current attempt before switching profiles"))
    (leetcode-versed--clear-draft-clocks leetcode-versed-profile)
    (dolist (frame (frame-list))
      (let ((results (frame-parameter frame 'leetcode-versed-results)))
        (when (buffer-live-p results)
          (with-current-buffer results
            (let ((inhibit-read-only t))
              (erase-buffer)
              (set-buffer-modified-p nil)))))
      (set-frame-parameter frame 'leetcode-versed-attempt nil)
      (set-frame-parameter frame 'leetcode-versed-progress nil))
    (setq leetcode-versed-profile name)
    (leetcode-versed-stop))
  (leetcode-versed-dashboard))

(defun leetcode-versed-practice--slug (slug)
  "Accept a local problem SLUG, never an arbitrary file name or URL."
  (let ((case-fold-search nil))
    (unless (and (stringp slug) (string-match-p "\\`[a-z0-9]+\\(?:-[a-z0-9]+\\)*\\'" slug))
      (user-error "Choose a local problem first")))
  slug)

(defun leetcode-versed-practice--current ()
  "Get the selected problem from the browser or a workspace pane."
  (leetcode-versed-practice--slug
   (or (leetcode-versed--linked-slug)
       (if (derived-mode-p 'leetcode-versed-problems-mode)
           (progn
             (leetcode-versed-browse--check-profile)
             (get-text-property (point) 'versed-id))
         (if (derived-mode-p 'leetcode-versed-results-mode)
             (leetcode-versed--copy-source)
           (leetcode-versed--check-workspace))
         (frame-parameter nil 'leetcode-versed-slug)))))

;;;###autoload
(defun leetcode-versed-open-on-site ()
  "Open the selected problem in the browser without uploading a draft."
  (interactive)
  (browse-url (concat "https://leetcode.com/problems/" (leetcode-versed-practice--current) "/")))

(defun leetcode-versed-practice--follow (slug &optional _arg)
  "Follow a Versed link to a local problem SLUG."
  (leetcode-versed-open (leetcode-versed-practice--slug slug)))

;;;###autoload
(define-minor-mode leetcode-versed-org-links-mode
  "Enable Org links such as [[versed:two-sum]] for the active local player."
  :global t
  :group 'leetcode-versed
  (when leetcode-versed-org-links-mode (require 'ol))
  (when (featurep 'ol)
    (let* ((entry (assoc "versed" org-link-parameters))
           (ours (eq (plist-get (cdr entry) :follow) #'leetcode-versed-practice--follow)))
      (cond
       ((and leetcode-versed-org-links-mode entry (not ours))
        (setq leetcode-versed-org-links-mode nil)
        (user-error "The versed Org link type is already in use"))
       (leetcode-versed-org-links-mode
        (org-link-set-parameters "versed" :follow #'leetcode-versed-practice--follow))
       (ours
        (setq org-link-parameters (delq entry org-link-parameters))
        (org-link-make-regexps))))))

;;;###autoload
(defun leetcode-versed-note (slug)
  "Visit this profile's solution notes for SLUG.  Save explicitly with C-x C-s."
  (interactive (list (leetcode-versed-practice--current)))
  (let* ((file (leetcode-versed--solution-file
                leetcode-versed-profile (leetcode-versed-practice--slug slug) "org"))
         (enable-local-eval nil)
         (enable-local-variables :safe))
    (unless file (user-error "Set leetcode-versed-solution-directory to enable notes"))
    (let ((existing (or (find-buffer-visiting file) (file-exists-p file)
                        (file-symlink-p file))))
      (find-file file)
      (unless (or existing (> (buffer-size) 0))
        (insert "#+title: " slug "\n\n")
        (when leetcode-versed-org-links-mode
          (insert "[[versed:" slug "][Open exercise]]\n\n"))
        (insert "* Approach\n\n* Complexity\n\n* Review\n")
        (goto-char (point-min))
        (search-forward "* Approach")
        (forward-line 1)
        (set-buffer-modified-p nil)))))

(defcustom leetcode-versed-reminder-hour 9
  "Earliest hour of the local day to show a daily reminder."
  :type 'integer
  :group 'leetcode-versed)

(defvar leetcode-versed-reminder--timer nil)
(defvar leetcode-versed-reminder--seen nil)
(defvar leetcode-versed-reminder-mode)

(defun leetcode-versed-reminder--check ()
  "Remind once per profile and day while the existing core is active."
  (let* ((profile leetcode-versed-profile)
         (today (format-time-string "%F"))
         (seen (alist-get profile leetcode-versed-reminder--seen nil nil #'equal)))
    (when (and leetcode-versed-reminder-mode leetcode-versed-rpc--ready
               (not (equal today seen))
               (>= (string-to-number (format-time-string "%H")) leetcode-versed-reminder-hour))
      (leetcode-versed-rpc-request
       "dashboard.get" nil
       (lambda (data)
         (let ((daily (plist-get data :daily)))
           (when (and leetcode-versed-reminder-mode
                      (equal profile leetcode-versed-profile)
                      (equal profile (plist-get data :profile))
                      (equal today (format-time-string "%F"))
                      (equal today (plist-get daily :date))
                      (not (equal today (alist-get profile leetcode-versed-reminder--seen nil nil #'equal))))
             (setf (alist-get profile leetcode-versed-reminder--seen nil nil #'equal) today)
             (unless (eq (plist-get daily :completed) t)
               (message "Daily practice · %s · M-x leetcode-versed-daily" (plist-get daily :title))))))
       #'ignore))))

;;;###autoload
(define-minor-mode leetcode-versed-reminder-mode
  "Show one daily practice reminder per profile in this Emacs session.
Checks every minute after the configured local hour while Versed runs."
  :global t
  :group 'leetcode-versed
  (when leetcode-versed-reminder--timer
    (cancel-timer leetcode-versed-reminder--timer))
  (setq leetcode-versed-reminder--timer
        (when leetcode-versed-reminder-mode
          (run-at-time 1 60 #'leetcode-versed-reminder--check))))

(provide 'leetcode-versed-practice)
;;; leetcode-versed-practice.el ends here
