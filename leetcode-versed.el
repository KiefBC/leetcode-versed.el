;;; leetcode-versed.el --- Offline LeetCode practice workspace -*- lexical-binding: t; -*-

;; Original leetcode.el Copyright (C) 2019 Wang Kai
;; https://github.com/kaiwk/leetcode.el
;; Standalone offline rewrite by KiefBC, 2026.
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Version: 0.7.0
;; Package-Requires: ((emacs "29.1"))
;; URL: https://github.com/KiefBC/leetcode-versed
;; Keywords: tools

;;; Commentary:
;; M-x leetcode-versed opens the offline dashboard.

;;; Code:

(require 'leetcode-versed-rpc)
(require 'leetcode-versed-attempt)
(require 'seq)
(require 'subr-x)

(declare-function leetcode-versed--restore-attempt "leetcode-versed-attempt" ())

(autoload 'leetcode-versed-quests "leetcode-versed-quest" nil t)
(autoload 'leetcode-versed-dashboard "leetcode-versed-dashboard" nil t)
(autoload 'leetcode-versed-problems "leetcode-versed-dashboard" nil t)
(autoload 'leetcode-versed-daily "leetcode-versed-dashboard" nil t)
(autoload 'leetcode-versed-history "leetcode-versed-dashboard" nil t)
(autoload 'leetcode-versed-resume "leetcode-versed-dashboard" nil t)
(autoload 'leetcode-versed-setup-doom "leetcode-versed-evil" nil t)
(autoload 'leetcode-versed-collections "leetcode-versed-collections" nil t)
(autoload 'leetcode-versed-review "leetcode-versed-review" nil t)
(autoload 'leetcode-versed-sessions "leetcode-versed-sessions" nil t)
(autoload 'leetcode-versed-learning "leetcode-versed-learning" nil t)
(autoload 'leetcode-versed-track-problem "leetcode-versed-learning" nil t)
(autoload 'leetcode-versed-toggle-favorite "leetcode-versed-collections" nil t)
(autoload 'leetcode-versed-note "leetcode-versed-practice" nil t)
(autoload 'leetcode-versed-backup "leetcode-versed-backup" nil t)
(autoload 'leetcode-versed-restore "leetcode-versed-backup" nil t)
(autoload 'leetcode-versed-org-links-mode "leetcode-versed-practice" nil t)
(autoload 'leetcode-versed-reminder-mode "leetcode-versed-practice" nil t)
(autoload 'leetcode-versed-open-on-site "leetcode-versed-practice" nil t)
(autoload 'leetcode-versed-switch-profile "leetcode-versed-practice" nil t)
(autoload 'leetcode-versed-whoami "leetcode-versed-practice" nil t)
(with-eval-after-load 'evil (require 'leetcode-versed-evil))

(defconst leetcode-versed--languages
  '(("rust" "Rust" "rs") ("python3" "Python 3" "py") ("golang" "Go" "go")))

(defcustom leetcode-versed-language "rust"
  "Language to open when starting the practice workspace."
  :type '(choice (const "rust") (const "python3") (const "golang"))
  :group 'leetcode-versed)

(defcustom leetcode-versed-solution-directory 'auto
  "Root for per-profile draft files, or nil for scratch buffers.
The default puts solutions beside the practice database.  Use C-x C-s to
save a draft.  Opening an exercise never saves or replaces solution text."
  :type '(choice (const :tag "Beside the practice database" auto)
                 (const :tag "Scratch buffers" nil) directory)
  :group 'leetcode-versed)

(defvar leetcode-versed-workspace-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-t") #'leetcode-versed-run)
    (define-key map (kbd "C-c C-s") #'leetcode-versed-check-suite)
    (define-key map (kbd "C-c C-k") #'leetcode-versed-cancel)
    (define-key map (kbd "C-c C-r") #'leetcode-versed-status)
    (define-key map (kbd "C-c C-l") #'leetcode-versed-switch-language)
    (define-key map (kbd "C-c C-o") #'leetcode-versed-next-pane)
    (define-key map (kbd "C-c C-b") #'leetcode-versed-quests)
    (define-key map (kbd "C-c C-d") #'leetcode-versed-dashboard)
    (define-key map (kbd "C-c C-n") #'leetcode-versed-note)
    (define-key map (kbd "C-c C-f") #'leetcode-versed-favorite)
    (define-key map (kbd "C-c C-w") #'leetcode-versed-open-on-site)
    (define-key map (kbd "C-c C-y") #'leetcode-versed-copy-solution)
    (define-key map (kbd "C-c C-a") #'leetcode-versed-sessions)
    (define-key map (kbd "C-c C-q") #'leetcode-versed-quit)
    map))

(define-minor-mode leetcode-versed-workspace-mode
  "Navigate the Versed workspace without replacing the language major mode."
  :lighter " Versed"
  :group 'leetcode-versed)

(defun leetcode-versed-favorite ()
  "Toggle the current exercise in this profile's favorites."
  (interactive)
  (leetcode-versed--check-workspace)
  (leetcode-versed-toggle-favorite (frame-parameter nil 'leetcode-versed-slug)))

(defun leetcode-versed-quit ()
  "Restore this frame's original windows, keeping all drafts available."
  (interactive)
  (let ((layout (frame-parameter nil 'leetcode-versed-layout)))
    (set-frame-parameter nil 'leetcode-versed-request nil)
    (set-frame-parameter nil 'leetcode-versed-panes nil)
    (when layout
      (set-frame-parameter nil 'leetcode-versed-layout nil)
      (set-window-configuration layout))))

(defun leetcode-versed-next-pane ()
  "Cycle through solution, example input and problem, even on small frames."
  (interactive)
  (leetcode-versed--check-workspace)
  (let* ((panes (seq-filter #'buffer-live-p
                            (frame-parameter nil 'leetcode-versed-panes)))
         (next (or (cadr (memq (current-buffer) panes)) (car panes)))
         (alternate (if (eq next (nth 2 panes)) (nth 3 panes) (nth 2 panes))))
    (unless next (user-error "Open a problem with M-x leetcode-versed"))
    (cond ((get-buffer-window next) (select-window (get-buffer-window next)))
          ((and (memq next (nthcdr 2 panes)) alternate (get-buffer-window alternate))
           (select-window (get-buffer-window alternate))
           (switch-to-buffer next))
          (t (switch-to-buffer next)))))

(defun leetcode-versed--read-language ()
  "Prompt for a local judge language."
  (completing-read "Practice language: " leetcode-versed--languages nil t))

(defun leetcode-versed-switch-language (&optional language)
  "Cycle through Rust, Python and Go.  With a prefix, choose LANGUAGE."
  (interactive (list (when current-prefix-arg (leetcode-versed--read-language))))
  (leetcode-versed--check-workspace)
  (let* ((current (frame-parameter nil 'leetcode-versed-language))
         (languages (mapcar #'car leetcode-versed--languages))
         (next (or language (cadr (member current languages)) (car languages))))
    (leetcode-versed next (frame-parameter nil 'leetcode-versed-slug))))

(defun leetcode-versed--code-mode (language)
  "Use an available editor mode for LANGUAGE without installing packages."
  (cond ((equal language "sql") (sql-mode))
        ((equal language "python3") (python-mode))
        ((and (equal language "golang") (fboundp 'go-mode)) (go-mode))
        ((and (equal language "golang") (fboundp 'go-ts-mode)
              (require 'treesit nil t) (fboundp 'treesit-ready-p)
              (treesit-ready-p 'go t))
         (go-ts-mode))
        ((and (equal language "rust") (fboundp 'rust-mode)) (rust-mode))
        ((and (equal language "rust") (fboundp 'rust-ts-mode) (require 'treesit nil t)
              (fboundp 'treesit-ready-p)
              (treesit-ready-p 'rust t))
         (rust-ts-mode))
        (t (prog-mode))))

(defun leetcode-versed--solution-root ()
  "Return the local root for all saved drafts and notes, or nil."
  (if (eq leetcode-versed-solution-directory 'auto)
      (when leetcode-versed-database-file
        (expand-file-name "solutions" (file-name-directory
                                       (expand-file-name leetcode-versed-database-file))))
    (and leetcode-versed-solution-directory
         (expand-file-name leetcode-versed-solution-directory))))

(defun leetcode-versed--solution-file (profile slug suffix)
  "Return the local draft path for PROFILE, SLUG and SUFFIX, if enabled."
  (let ((root (leetcode-versed--solution-root))
        (case-fold-search nil))
    (when root
      (unless (and (not (file-remote-p root))
                   (string-match-p "\\`[a-z0-9-]+\\'" slug)
                   (string-match-p "\\`[a-zA-Z0-9_.-]+\\'" profile))
        (user-error "Invalid local solution path or problem ID"))
      ;; Escape capitals so Alice and alice stay separate on case-folding disks.
      (let* ((key (replace-regexp-in-string "[A-Z]" (lambda (s) (concat "~" s)) profile t))
             (directory (expand-file-name (concat "profile-" key) root)))
        (when (file-symlink-p directory)
          (user-error "Refusing a symlink in the draft profile path"))
        (make-directory directory t)
        (expand-file-name (concat slug "." suffix) directory)))))

(defvar-local leetcode-versed--scratch-draft nil
  "Original buffer and name of a Versed scratch draft.")
(put 'leetcode-versed--scratch-draft 'permanent-local t)

(defun leetcode-versed--visit-draft (name text language file)
  "Visit FILE or use scratch NAME, seeding only new drafts with TEXT.
Apply LANGUAGE without resetting existing edits or point."
  (when (and file (or (file-symlink-p file)
                      (and (file-exists-p file) (not (file-regular-p file)))))
    (user-error "Draft must be a regular file, without symlinks"))
  (let* ((live (if file (find-buffer-visiting file) (get-buffer name)))
         (exists (and file (file-exists-p file)))
         (enable-local-eval nil)
         (enable-local-variables :safe)
         (buffer (or live (if file (find-file-noselect file) (get-buffer-create name)))))
    (with-current-buffer buffer
      (when (and live (not file)
                 (or buffer-file-name
                     (not (equal leetcode-versed--scratch-draft (cons buffer name)))))
        (user-error "Buffer %s already exists. Rename it before opening this draft" name))
      (unless live
        (when (and language (or (not file) (eq major-mode 'fundamental-mode)))
          (leetcode-versed--code-mode language))
        (unless file
          (setq-local leetcode-versed--scratch-draft (cons buffer name)))
        (unless (or exists (> (buffer-size) 0))
          (insert text)
          (goto-char (point-min))
          (when (and language (re-search-forward "todo!()\\|\\_<pass\\_>\\|panic(\"TODO\")" nil t))
            (goto-char (match-beginning 0)))
          (set-buffer-modified-p nil)))
      buffer)))

(defun leetcode-versed--draft (name header text &optional language file)
  "Visit local exercise FILE or scratch NAME with HEADER, TEXT and LANGUAGE."
  (with-current-buffer (leetcode-versed--visit-draft name text language file)
    (leetcode-versed-workspace-mode 1)
    (leetcode-versed--cancel-draft-timer)
    (setq-local header-line-format header)
    (current-buffer)))

(defvar-local leetcode-versed--draft-timer nil)
(defvar-local leetcode-versed--draft-clock nil
  "Originating profile and untimed header of this timed draft.")
(defvar-local leetcode-versed--draft-owner nil
  "Plist binding a draft buffer to its profile, slug, language, solution and input.")
(put 'leetcode-versed--draft-owner 'permanent-local t)
(defvar-local leetcode-versed--statement-owner nil
  "Cons cell (PROFILE . SLUG) for the statement currently shown in this buffer.")

(defun leetcode-versed--bind-draft (buffer profile slug language solution input)
  "Bind draft BUFFER to PROFILE, SLUG, LANGUAGE, SOLUTION and INPUT."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq-local leetcode-versed--draft-owner
                  (list :profile profile :slug slug :language language
                        :solution solution :input input)))))

(defun leetcode-versed--statement-for-p (buffer profile slug)
  "Return non-nil when BUFFER is a live statement for PROFILE and SLUG."
  (and (buffer-live-p buffer)
       (equal (buffer-local-value 'leetcode-versed--statement-owner buffer)
              (cons profile slug))))

(defun leetcode-versed--valid-pane-p (buffer)
  "Return non-nil when BUFFER belongs to this frame's active workspace panes."
  (let* ((profile (frame-parameter nil 'leetcode-versed-profile))
         (panes (frame-parameter nil 'leetcode-versed-panes))
         (solution (car panes))
         (input (cadr panes))
         (statement (nth 2 panes))
         (owner (buffer-local-value 'leetcode-versed--draft-owner buffer)))
    (and panes
         (or (not profile) (equal profile leetcode-versed-profile))
         (buffer-live-p solution)
         (buffer-live-p input)
         (memq buffer panes)
         (or (not owner)
             (and (equal (plist-get owner :profile) leetcode-versed-profile)
                  (equal (plist-get owner :slug) (frame-parameter nil 'leetcode-versed-slug))
                  (eq input (plist-get owner :input))
                  (or (not (eq buffer (plist-get owner :solution)))
                      (and (eq solution buffer)
                           (equal (plist-get owner :language)
                                  (frame-parameter nil 'leetcode-versed-language))))))
         (or (not (eq buffer statement))
             (not (buffer-local-value 'leetcode-versed--statement-owner buffer))
             (leetcode-versed--statement-for-p
              buffer (or profile leetcode-versed-profile)
              (frame-parameter nil 'leetcode-versed-slug))))))

(defun leetcode-versed--ensure-workspace ()
  "Ensure this frame's workspace matches the current buffer, reattaching drafts."
  (let ((buffer (current-buffer)))
    (unless (leetcode-versed--valid-pane-p buffer)
      (let* ((owner leetcode-versed--draft-owner)
             (profile (plist-get owner :profile))
             (slug (plist-get owner :slug))
             (language (plist-get owner :language))
             (solution (plist-get owner :solution))
             (input (plist-get owner :input)))
        (unless (and owner
                     (equal profile leetcode-versed-profile)
                     (stringp slug) (not (string-empty-p slug))
                     (assoc language leetcode-versed--languages)
                     (buffer-live-p solution)
                     (buffer-live-p input)
                     (or (eq buffer solution) (eq buffer input)))
          (user-error "Reopen this exercise with M-x leetcode-versed-quests"))
        (unless (and (equal slug (frame-parameter nil 'leetcode-versed-slug))
                     (equal profile (frame-parameter nil 'leetcode-versed-profile)))
          (set-frame-parameter nil 'leetcode-versed-attempt nil)
          (set-frame-parameter nil 'leetcode-versed-progress nil))
        (leetcode-versed--bind-draft solution profile slug language solution input)
        (leetcode-versed--bind-draft input profile slug language solution input)
        (let ((statement (frame-parameter nil 'leetcode-versed-statement)))
          (set-frame-parameter nil 'leetcode-versed-language language)
          (set-frame-parameter nil 'leetcode-versed-slug slug)
          (set-frame-parameter nil 'leetcode-versed-profile profile)
          (set-frame-parameter nil 'leetcode-versed-panes
                               (if (leetcode-versed--statement-for-p statement profile slug)
                                   (list solution input statement)
                                 (list solution input))))
        (leetcode-versed--restore-attempt)))))

(defun leetcode-versed--cancel-draft-timer ()
  "Stop updating this draft's session clock."
  (when leetcode-versed--draft-timer
    (cancel-timer leetcode-versed--draft-timer)
    (setq leetcode-versed--draft-timer nil))
  (when leetcode-versed--draft-clock
    (setq-local header-line-format (cdr leetcode-versed--draft-clock)
                leetcode-versed--draft-clock nil)))

(defun leetcode-versed--clear-draft-clocks (profile)
  "Restore all draft headers for PROFILE, even in other frames."
  (dolist (buffer (buffer-list))
    (when (equal profile (car (buffer-local-value 'leetcode-versed--draft-clock buffer)))
      (with-current-buffer buffer (leetcode-versed--cancel-draft-timer)))))

(defun leetcode-versed--draft-time (buffer deadline header)
  "Show time left until DEADLINE in BUFFER alongside HEADER.
The timer only changes the display.  Scoring uses the core's clock."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless leetcode-versed--draft-clock
        (setq leetcode-versed--draft-clock (cons leetcode-versed-profile header))
        (add-hook 'kill-buffer-hook #'leetcode-versed--cancel-draft-timer nil t))
      (let ((left (- deadline (floor (float-time)))))
        (cond
         ((not (equal (car leetcode-versed--draft-clock) leetcode-versed-profile))
          (leetcode-versed--cancel-draft-timer))
         ((<= left 0)
          (leetcode-versed--cancel-draft-timer)
          (setq-local header-line-format (concat "  Time up · C-c C-a scores" header)))
         (t
          (setq-local header-line-format
                      (format "  %02d:%02d remaining · C-c C-a session%s" (/ left 60) (% left 60) header))
          (unless leetcode-versed--draft-timer
            (setq leetcode-versed--draft-timer
                  (run-at-time 1 1 #'leetcode-versed--draft-time buffer deadline header)))))
        (when (get-buffer-window buffer t) (force-mode-line-update))))))

(define-derived-mode leetcode-versed-problem-mode special-mode "Problem"
  "Read an offline problem statement.")

(define-key leetcode-versed-problem-mode-map (kbd "q") #'leetcode-versed-quit)

(defun leetcode-versed--statement (problem)
  "Create a read-only statement with the original example for PROBLEM."
  (with-current-buffer (leetcode-versed--frame-buffer 'leetcode-versed-statement "*Versed Problem*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (propertize (format "%d. %s" (plist-get problem :id)
                                  (plist-get problem :title)) 'face 'bold)
              "   " (propertize (plist-get problem :difficulty) 'face 'success)
              "\n\n" (plist-get problem :description)
              "\n\n" (propertize "Example input" 'face 'bold) "\n"
              (plist-get problem :testInput)
              "\n\n" (propertize "Expected output" 'face 'bold) "\n"
              (plist-get problem :expectedOutput)
              "\n\n" (leetcode-versed--runner-label)
              (if leetcode-versed-tracking-only
                  " · Local execution disabled"
                "\nC-c C-t  Run edited input locally\nC-c C-s  Check the full local suite")
              "\nC-c C-y  Copy solution for manual paste"
              (if leetcode-versed-tracking-only "" "\nC-c C-k  Cancel\nC-c C-r  Check status")
              "\nC-c C-l  Switch language\nC-c C-o  Next pane"
              "\nC-c C-b  Quest board\nC-c C-d  Dashboard"
              "\nC-c C-f  Favorite\nC-c C-n  Notes\nC-c C-w  Open on LeetCode"
              "\nC-c C-a  Timed sessions\nC-c C-q  Leave workspace\n"))
    (goto-char (point-min))
    (set-buffer-modified-p nil)
    (leetcode-versed-problem-mode)
    (visual-line-mode 1)
    (leetcode-versed-workspace-mode 1)
    (setq-local leetcode-versed--statement-owner
                (cons (or (plist-get problem :profile) "local")
                      (plist-get problem :slug)))
    (current-buffer)))

(defun leetcode-versed--frame-buffer (key name)
  "Return this frame's buffer at KEY, creating it with NAME if necessary."
  (let ((buffer (frame-parameter nil key)))
    (if (buffer-live-p buffer) buffer
      (setq buffer (generate-new-buffer name))
      (set-frame-parameter nil key buffer)
      buffer)))

(defvar-local leetcode-versed--view-profile nil
  "Local player whose data this Versed view last displayed.")

(defun leetcode-versed--list-window (buffer mode)
  "Show BUFFER in MODE, collapsing only Versed's own solution panes."
  (unless (frame-parameter nil 'leetcode-versed-layout)
    (set-frame-parameter nil 'leetcode-versed-layout (current-window-configuration)))
  (when (frame-parameter nil 'leetcode-versed-panes)
    (delete-other-windows)
    (set-frame-parameter nil 'leetcode-versed-panes nil))
  ;; Switch first.  Otherwise Emacs may restore a previous window point
  ;; after the renderer has already selected a row.
  (switch-to-buffer buffer)
  (unless (eq major-mode mode) (funcall mode))
  (setq leetcode-versed--view-profile leetcode-versed-profile))

(defun leetcode-versed--show (problem)
  "Display PROBLEM, its draft and example input, adapting to small frames."
  (unless (and (assoc (plist-get problem :language) leetcode-versed--languages)
               (stringp (plist-get problem :starterCode))
               (not (string-empty-p (plist-get problem :starterCode))))
    (user-error "No starter for this language. Use C-u M-x leetcode-versed-open to choose another"))
  (let* ((language (plist-get problem :language))
         (slug (plist-get problem :slug))
         (profile (or (plist-get problem :profile) "local"))
         (name (if (equal profile "local") slug (concat profile ":" slug)))
         (info (assoc language leetcode-versed--languages))
         (file (leetcode-versed--solution-file profile slug (nth 2 info)))
         (solution (leetcode-versed--draft
                    (format "*Versed %s.%s*" name (nth 2 info))
                    (format "  %s   C-c C-d home   %s   C-c C-o panes"
                            (cadr info) (if leetcode-versed-tracking-only
                                            "Tracking only   C-c C-y copy   C-c C-w site"
                                          "C-c C-t run   C-c C-s local suite   C-c C-y copy"))
                    (plist-get problem :starterCode) language file))
         (input (leetcode-versed--draft
                 (format "*Versed %s input*" name)
                 "  Editable input   ·   Offline practice   ·   C-c C-l change language"
                 (plist-get problem :testInput)))
         (statement (leetcode-versed--statement problem))
         (layout (current-window-configuration)))
    (unless (frame-parameter nil 'leetcode-versed-layout)
      (set-frame-parameter nil 'leetcode-versed-layout layout))
    (condition-case err
        (let ((window-min-height 3) (window-min-width 12))
          (delete-other-windows)
          (let* ((main (selected-window))
                 (height (window-total-height main))
                 (width (window-total-width main))
                 (side (cond ((>= width 106)
                              (split-window main (- (min 54 (/ width 2))) 'left))
                             ((>= height 18)
                              (split-window main (- (min 13 (- height 12))) 'above)))))
            (set-window-buffer main solution)
            (when side (set-window-buffer side statement))
            (when (>= (window-total-height main) 12)
              (set-window-buffer (split-window main -4 'below) input))
            (select-window main)
            (when-let* ((deadline (plist-get problem :sessionEndsAt)))
              (leetcode-versed--draft-time solution deadline
                                           (buffer-local-value 'header-line-format solution)))
            ;; Reopening a different exercise must recover its own latest ID.
            (unless (and (equal slug (frame-parameter nil 'leetcode-versed-slug))
                         (equal profile (frame-parameter nil 'leetcode-versed-profile)))
              (set-frame-parameter nil 'leetcode-versed-attempt nil))
            (leetcode-versed--bind-draft solution profile slug language solution input)
            (leetcode-versed--bind-draft input profile slug language solution input)
            (set-frame-parameter nil 'leetcode-versed-language language)
            (set-frame-parameter nil 'leetcode-versed-slug slug)
            (set-frame-parameter nil 'leetcode-versed-profile profile)
            (set-frame-parameter nil 'leetcode-versed-panes
                                 (list solution input statement))
            (leetcode-versed--progress (selected-frame) (plist-get problem :progress))
            (leetcode-versed--restore-attempt)))
      (error (set-window-configuration layout)
             (signal (car err) (cdr err))))))

(defun leetcode-versed--navigate (method params display &optional failure)
  "Request METHOD with PARAMS and DISPLAY the latest reply for this frame.
Call FAILURE on an error if this view has a dedicated error display."
  (let ((frame (selected-frame))
        (profile leetcode-versed-profile)
        (request (gensym "versed-")))
    ;; A newer request or quitting the workspace invalidates a late reply.
    (set-frame-parameter frame 'leetcode-versed-request request)
    (leetcode-versed-rpc-request
     method params
     (lambda (reply)
       (when (and (frame-live-p frame)
                  (eq request (frame-parameter frame 'leetcode-versed-request)))
         (set-frame-parameter frame 'leetcode-versed-request nil)
         (when (equal profile leetcode-versed-profile)
           (with-selected-frame frame (funcall display reply)))))
     (lambda (reason)
       (when (and (frame-live-p frame)
                  (eq request (frame-parameter frame 'leetcode-versed-request)))
         (set-frame-parameter frame 'leetcode-versed-request nil)
         (if (and failure (equal profile leetcode-versed-profile))
             (with-selected-frame frame (funcall failure reason))
           (message "LeetCode Versed: %s" reason)))))))

(defun leetcode-versed--open-entry (entry)
  "Open the recorded local exercise in ENTRY if it is still available."
  (when (eq (plist-get entry :archived) t)
    (user-error "This exercise is archived. Press P to choose a current problem"))
  (leetcode-versed (plist-get entry :language) (plist-get entry :slug)))

;;;###autoload
(defun leetcode-versed-open (identifier &optional language)
  "Open a local problem by numeric ID, slug or LeetCode URL in IDENTIFIER.
With a prefix, select LANGUAGE before opening the draft."
  (interactive (list (read-string "Problem ID, slug or link: " nil t)
                     (when current-prefix-arg (leetcode-versed--read-language))))
  (leetcode-versed language (string-trim (format "%s" identifier))))

;;;###autoload
(defun leetcode-versed-login ()
  "Offer to open LeetCode sign-in in the browser.  The local core stays offline."
  (interactive)
  (when (y-or-n-p "Sign in on LeetCode in your browser? Versed stays offline. ")
    (browse-url "https://leetcode.com/accounts/login/")))

;;;###autoload
(defun leetcode-versed (&optional language slug)
  "Open the offline dashboard, or practice SLUG in LANGUAGE directly.
Passing only a language opens Two Sum for existing programmatic callers."
  (interactive)
  (if (or slug language)
      (leetcode-versed--navigate
       "problem.get" (list :slug (or slug "two-sum")
                           :language (or language
                                         (frame-parameter nil 'leetcode-versed-language)
                                         leetcode-versed-language))
       #'leetcode-versed--show)
    (leetcode-versed-dashboard)))

(provide 'leetcode-versed)
;;; leetcode-versed.el ends here
