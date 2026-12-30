;;; leetcode-versed-quest.el --- Offline quest board -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The core owns campaign validation and progression.  Every board operation
;; renders a fresh snapshot, including prerequisites for locked levels.

;;; Code:

(require 'json)
(require 'leetcode-versed)
(require 'text-property-search)

(autoload 'leetcode-versed-learning--problem-slug "leetcode-versed-learning")

(defvar-local leetcode-versed-quest--profile nil)
(defvar-local leetcode-versed-quest--data nil)
(defvar-local leetcode-versed-quest--error nil)
(defvar-local leetcode-versed-quest--pending nil)

(defvar leetcode-versed-quest-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "n") #'leetcode-versed-quest-next)
    (define-key map (kbd "p") #'leetcode-versed-quest-previous)
    (define-key map (kbd "RET") #'leetcode-versed-quest-open)
    (define-key map (kbd "D") #'leetcode-versed-dashboard)
    (define-key map (kbd "P") #'leetcode-versed-problems)
    (define-key map (kbd "l") #'leetcode-versed-quest-level-problems)
    (define-key map (kbd "g") #'leetcode-versed-quests)
    (define-key map (kbd "m") #'leetcode-versed-quest-toggle-manual)
    (define-key map (kbd "o") #'leetcode-versed-quest-source)
    (define-key map (kbd "w") #'leetcode-versed-quest-source)
    (define-key map (kbd "i") #'leetcode-versed-quest-import)
    (define-key map (kbd "r") #'leetcode-versed-quest-reset)
    (define-key map (kbd "q") #'leetcode-versed-quit)
    map))

(define-derived-mode leetcode-versed-quest-mode special-mode "Versed Quests"
  "Navigate the offline practice campaign."
  (hl-line-mode 1))

(defun leetcode-versed-quest--problem ()
  "Return the problem at point or explain how to select one."
  (or (get-text-property (point) 'leetcode-versed-problem)
      (user-error "Select a problem with n or p")))

(defun leetcode-versed-quest--check-profile ()
  "Guard against editing a board left open after switching profiles."
  (let ((profile (or leetcode-versed-quest--profile leetcode-versed--view-profile)))
    (when (and profile (not (equal profile leetcode-versed-profile)))
      (user-error "Profile changed.  Refresh the board with g"))))

(defun leetcode-versed-quest-next ()
  "Move to the next problem."
  (interactive)
  (when-let* ((match (text-property-search-forward 'leetcode-versed-problem nil nil t)))
    (goto-char (prop-match-beginning match))))

(defun leetcode-versed-quest-previous ()
  "Move to the previous problem."
  (interactive)
  (text-property-search-backward 'leetcode-versed-problem nil nil t))

(defun leetcode-versed-quest-open ()
  "Open the selected problem, including free practice in a locked level."
  (interactive)
  (leetcode-versed-quest--check-profile)
  (leetcode-versed--open-entry (leetcode-versed-quest--problem)))

(defun leetcode-versed-quest-source ()
  "Open the selected problem's original LeetCode link in a browser."
  (interactive)
  (leetcode-versed-quest--check-profile)
  (let* ((problem (leetcode-versed-quest--problem))
         (url (plist-get problem :sourceUrl))
         (slug (leetcode-versed-learning--problem-slug url)))
    (unless (and slug (equal slug (plist-get problem :slug)))
      (user-error "No LeetCode problem link available"))
    (browse-url url)))

(defun leetcode-versed-quest-level-problems ()
  "Browse the problems in the level at point."
  (interactive)
  (leetcode-versed-quest--check-profile)
  (leetcode-versed-quest--problem)
  (leetcode-versed-problems (get-text-property (point) 'leetcode-versed-level)))

(defun leetcode-versed-quest--heading (level)
  "Insert the title, state, counts and unmet prerequisites for LEVEL."
  (insert "\n  " (propertize (plist-get level :title) 'face 'bold)
          (format "   %d/%d   " (plist-get level :completedProblems)
                  (plist-get level :totalProblems))
          (pcase (plist-get level :state)
            ("available" (propertize "Available now" 'face 'font-lock-keyword-face))
            ("in_progress" (propertize "In progress" 'face 'font-lock-type-face))
            ("completed" (propertize "Completed" 'face 'success))
            ("locked" (concat (propertize "Locked" 'face 'shadow) " · Needs "
                              (mapconcat #'identity (plist-get level :unmet) ", "))))
          "\n"))

(defun leetcode-versed-quest--row (problem level-id)
  "Insert a selectable PROBLEM in LEVEL-ID with its local completion marks."
  (let ((start (point))
        (solved (eq (plist-get problem :solved) t))
        (manual (eq (plist-get problem :manual) t)))
    (insert "    " (cond (solved (propertize "[x]" 'face 'success))
                         (manual (propertize "[m]" 'face 'font-lock-type-face))
                         (t "[ ]"))
            (format " %4d  %s" (plist-get problem :id) (plist-get problem :title))
            (propertize (concat "  ·  " (plist-get problem :difficulty)) 'face 'shadow)
            (if manual (propertize "  ·  Manual" 'face 'font-lock-type-face) "")
            "\n")
    (add-text-properties start (point) (list 'leetcode-versed-problem problem
                                             'leetcode-versed-level level-id))))

(defun leetcode-versed-quest--render ()
  "Render cached quest data and any error, retaining selection and scroll."
  (let* ((inhibit-read-only t)
         (old-level (get-text-property (point) 'leetcode-versed-level))
         (old-slug (plist-get (get-text-property (point) 'leetcode-versed-problem) :slug))
         (offset (- (point) (line-beginning-position)))
         (window (if (eq (window-buffer) (current-buffer))
                     (selected-window)
                   (get-buffer-window (current-buffer) t)))
         (start (and window (window-start window)))
         (snapshot leetcode-versed-quest--data)
         selected next first)
    (erase-buffer)
    (when leetcode-versed-quest--error
      (insert (propertize
               (replace-regexp-in-string "^" "  " leetcode-versed-quest--error)
               'face 'error)
              "\n")
      (unless (let ((case-fold-search t))
                (string-match-p "press g\\b" leetcode-versed-quest--error))
        (insert "  Press g to retry or M-x leetcode-versed-restart.\n"))
      (insert "\n"))
    (when snapshot
      (setq leetcode-versed-quest--profile (plist-get snapshot :profile))
      (insert "  " (propertize (plist-get snapshot :title) 'face 'bold)
              "   ·   Offline practice   ·   " (plist-get snapshot :profile)
              (format "\n  %d/%d levels   ·   %d/%d problems   ·   %d XP\n"
                      (plist-get snapshot :completedLevels) (plist-get snapshot :totalLevels)
                      (plist-get snapshot :completedProblems) (plist-get snapshot :totalProblems)
                      (plist-get snapshot :xp)))
      (seq-doseq (level (plist-get snapshot :levels))
        (leetcode-versed-quest--heading level)
        (seq-doseq (problem (plist-get level :problems))
          (unless first (setq first (point)))
          (when (and (equal old-level (plist-get level :id))
                     (equal old-slug (plist-get problem :slug)))
            (setq selected (point)))
          (unless (or next (equal (plist-get level :state) "locked")
                      (eq (plist-get problem :solved) t) (eq (plist-get problem :manual) t))
            (setq next (point)))
          (leetcode-versed-quest--row problem (plist-get level :id)))))
    (if snapshot
        (insert "\n  Locked problems are open for free practice. Credit applies on unlock.\n"
                "  RET Practice   n/p Move   m Mark/undo   g Refresh   w Open web link\n"
                "  l Browse level   i Import   r Restore sample   P Problems   D Home   q Quit\n")
      (insert "  g Refresh   D Dashboard   q Quit\n"))
    (if selected
        (progn
          (goto-char selected)
          (forward-char (min offset (- (line-end-position) (point))))
          (when (and start (<= start (point))) (set-window-start window start t)))
      (goto-char (or next first (point-min))))
    (set-buffer-modified-p nil)))

(defun leetcode-versed-quest--redraw ()
  "Render at the displayed window point without changing focus."
  (cond
   ((eq (window-buffer) (current-buffer))
    (leetcode-versed-quest--render))
   ((when-let* ((window (get-buffer-window (current-buffer) t)))
      (with-selected-window window (leetcode-versed-quest--render))
      t))
   (t
    (leetcode-versed-quest--render))))

(defun leetcode-versed-quest--show (snapshot &optional error-text)
  "Show SNAPSHOT or ERROR-TEXT in the selected frame without losing layout."
  (let ((buffer (leetcode-versed--frame-buffer 'leetcode-versed-board "*Versed Quests*")))
    (leetcode-versed--list-window buffer #'leetcode-versed-quest-mode)
    (setq leetcode-versed-quest--pending nil)
    (unless (equal leetcode-versed-quest--profile leetcode-versed-profile)
      (setq leetcode-versed-quest--data nil
            leetcode-versed-quest--profile nil))
    (when snapshot
      (setq leetcode-versed-quest--data snapshot
            leetcode-versed-quest--profile (plist-get snapshot :profile)))
    (setq leetcode-versed-quest--error error-text)
    (leetcode-versed-quest--render)))

(defun leetcode-versed-quest--request (method &optional params)
  "Send quest RPC METHOD with PARAMS and show the board or any error."
  (when-let* ((board (frame-parameter nil 'leetcode-versed-board)))
    (when (buffer-live-p board)
      (with-current-buffer board
        (setq leetcode-versed-quest--pending nil))))
  (leetcode-versed--navigate
   method params
   (lambda (snapshot) (leetcode-versed-quest--show snapshot nil))
   (lambda (error-text) (leetcode-versed-quest--show nil error-text))))

(defun leetcode-versed-quest--update-buffers (snapshot)
  "Apply quest SNAPSHOT to live quest boards for its profile without focusing."
  (let ((profile (and (listp snapshot) (plist-get snapshot :profile))))
    (when (and (stringp profile) (equal profile leetcode-versed-profile))
      (let (seen)
        (dolist (frame (frame-list))
          (let ((board (frame-parameter frame 'leetcode-versed-board)))
            (when (and (buffer-live-p board)
                       (not (memq board seen))
                       (equal profile
                              (buffer-local-value 'leetcode-versed-quest--profile board)))
              (push board seen)
              (with-current-buffer board
                (setq leetcode-versed-quest--pending nil
                      leetcode-versed-quest--data snapshot
                      leetcode-versed-quest--error nil)
                (leetcode-versed-quest--redraw)))))))))

;;;###autoload
(defun leetcode-versed-quests ()
  "Open or refresh the offline quest board for the current profile."
  (interactive)
  (leetcode-versed-quest--request "quest.get"))

(defun leetcode-versed-quest-toggle-manual ()
  "Toggle a manual completion without modifying judged results."
  (interactive)
  (leetcode-versed-quest--check-profile)
  (let* ((problem (leetcode-versed-quest--problem))
         (manual (eq (plist-get problem :manual) t)))
    (when (and (not manual) (eq (plist-get problem :solved) t))
      (user-error "Already accepted by the practice suite"))
    (leetcode-versed-quest--request
     "quest.manual" (list :slug (plist-get problem :slug)
                          :completed (if manual json-false t)))))

(defun leetcode-versed-quest-import (file)
  "Load a JSON campaign from FILE after the core validates it."
  (interactive "fCampaign JSON file: ")
  (leetcode-versed-quest--check-profile)
  (unless (file-regular-p file)
    (user-error "Choose a JSON file"))
  (when (> (file-attribute-size (file-attributes file)) (* 1024 1024))
    (user-error "Campaign file exceeds 1 MiB"))
  (let ((catalog
         (with-temp-buffer
           (let ((coding-system-for-read 'utf-8))
             (insert-file-contents file))
           (condition-case err
               (json-parse-string (buffer-string) :false-object json-false :null-object nil)
             (json-error (user-error "Invalid campaign JSON: %s" (error-message-string err)))))))
    (leetcode-versed-quest--request "quest.import" (list :catalog catalog))))

(defun leetcode-versed-quest-reset ()
  "Restore the built-in sample campaign and keep all practice progress."
  (interactive)
  (leetcode-versed-quest--check-profile)
  (when (y-or-n-p "Restore the sample campaign and keep practice progress? ")
    (leetcode-versed-quest--request "quest.reset")))

(defun leetcode-versed-quest--eligible-buffers (profile)
  "Return visible quest board buffers matching PROFILE that can refresh."
  (let (targets)
    (dolist (frame (frame-list))
      (let ((selected (frame-selected-window frame))
            (navigating (frame-parameter frame 'leetcode-versed-request)))
        (dolist (window (window-list frame 'no-minibuf))
          (let ((buffer (window-buffer window)))
            (when (and (not (and (eq window selected) navigating))
                       (not (memq buffer targets))
                       (with-current-buffer buffer
                         (and (derived-mode-p 'leetcode-versed-quest-mode)
                              (not leetcode-versed-quest--pending)
                              (equal profile leetcode-versed-quest--profile))))
              (push buffer targets))))))
    (nreverse targets)))

(defun leetcode-versed-quest--after-submission (_reply)
  "Refresh visible boards when a submitted draft finishes in the background."
  (let* ((profile leetcode-versed-profile)
         (targets (leetcode-versed-quest--eligible-buffers profile)))
    (when targets
      (let ((token (gensym "quest-")))
        (dolist (board targets)
          (with-current-buffer board
            (setq leetcode-versed-quest--pending token)))
        (leetcode-versed-rpc-request
         "quest.get" nil
         (lambda (snapshot)
           (let ((ok (and (equal profile leetcode-versed-profile)
                          (equal profile (plist-get snapshot :profile)))))
             (dolist (board targets)
               (when (buffer-live-p board)
                 (with-current-buffer board
                   (when (eq token leetcode-versed-quest--pending)
                     (setq leetcode-versed-quest--pending nil)
                     (when (and ok (equal profile leetcode-versed-quest--profile))
                       (setq leetcode-versed-quest--data snapshot
                             leetcode-versed-quest--error nil)
                       (leetcode-versed-quest--redraw))))))))
         (lambda (_reason)
           (dolist (board targets)
             (when (buffer-live-p board)
               (with-current-buffer board
                 (when (eq token leetcode-versed-quest--pending)
                   (setq leetcode-versed-quest--pending nil)))))))))))

(add-hook 'leetcode-versed-submission-result-hook #'leetcode-versed-quest--after-submission)

(provide 'leetcode-versed-quest)
;;; leetcode-versed-quest.el ends here
