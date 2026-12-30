;;; leetcode-versed-attempt.el --- Local practice attempts -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Only explicit, confirmed starts carry source code.  Every later operation
;; identifies the captured attempt by ID, including recovery after restart.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'leetcode-versed-rpc)

(declare-function leetcode-versed-workspace-mode "leetcode-versed" (&optional arg))
(declare-function leetcode-versed--ensure-workspace "leetcode-versed" ())
(declare-function leetcode-versed--valid-pane-p "leetcode-versed" (buffer))
(declare-function leetcode-versed-quit "leetcode-versed" ())

(defvar leetcode-versed-submission-result-hook nil
  "Functions called once with a final local practice submission plist.
Runs, progress lookups and repeat status checks never trigger this hook.")

(cl-defstruct leetcode-versed--attempt
  id frame profile slug language operation solution revision input input-revision
  notify deadline timer token method)

(defconst leetcode-versed--results-name "*Versed Results*")
(defconst leetcode-versed--poll-timeout 50
  "Allow the core's 45-second attempt deadline plus a final status poll.")
(defvar leetcode-versed--active-attempts nil
  "Attempts still being polled, including those no longer displayed.")

(defvar-local leetcode-versed--last-attempt nil
  "Last attempt from this draft, retained for recovery after disconnect.")

(defvar-local leetcode-versed--displayed-attempt nil
  "Attempt owning this results buffer, used to reject stale copy requests.")

(defvar leetcode-versed-results-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'leetcode-versed-status)
    (define-key map (kbd "q") #'leetcode-versed-quit)
    map))

(define-derived-mode leetcode-versed-results-mode special-mode "Versed Results"
  "Show results for the current local practice attempt."
  (leetcode-versed-workspace-mode 1)
  (visual-line-mode 1)
  (setq-local header-line-format "  Local practice   C-c C-k cancel   g status   q leave"))

(defun leetcode-versed--summary (progress)
  "Format the local practice totals in PROGRESS."
  (let ((submits (or (plist-get progress :submissions) 0))
        (runs (or (plist-get progress :runs) 0)))
    (format "Local · %s · %d suite check%s · %d run%s"
            (cond ((eq (plist-get progress :solved) t) "Solved")
                  ((eq (plist-get progress :manual) t) "Manually marked")
                  (t "Unsolved"))
            submits (if (= 1 submits) "" "s") runs (if (= 1 runs) "" "s"))))

(defun leetcode-versed--progress (frame progress)
  "Refresh FRAME's local PROGRESS without selecting its windows."
  (when (frame-live-p frame)
    (set-frame-parameter frame 'leetcode-versed-progress progress)
    (let ((statement (nth 2 (frame-parameter frame 'leetcode-versed-panes))))
      (when (buffer-live-p statement)
        (with-current-buffer statement
          (setq-local header-line-format
                      (concat "  " (leetcode-versed--summary progress))))))))

(defun leetcode-versed--stale-p (attempt)
  "Return non-nil if the source or example changed after starting ATTEMPT."
  (let ((source (leetcode-versed--attempt-solution attempt))
        (input (leetcode-versed--attempt-input attempt)))
    (or (not (buffer-live-p source))
        (/= (buffer-chars-modified-tick source) (leetcode-versed--attempt-revision attempt))
        (and input
             (or (not (buffer-live-p input))
                 (/= (buffer-chars-modified-tick input)
                     (leetcode-versed--attempt-input-revision attempt)))))))

(defun leetcode-versed--details (reply)
  "Insert readable diagnostics and per-case differences from REPLY."
  (dolist (text (list (plist-get reply :message) (plist-get reply :stdout)))
    (when (and (stringp text) (not (string-empty-p text)))
      (insert "\n" (string-trim-right text) "\n")))
  (cl-loop for item across (or (plist-get reply :cases) [])
           for i from 1
           do (insert (format "\nCase %d   %s\nInput     %s\nExpected  %s\nActual    %s\n"
                              i (if (eq (plist-get item :passed) t) "Pass" "Fail")
                              (string-replace "\n" "  " (or (plist-get item :input) ""))
                              (or (plist-get item :expected) "—")
                              (or (plist-get item :actual) "—")))
           when (not (string-empty-p (or (plist-get item :stdout) "")))
           do (insert "Output    " (plist-get item :stdout) "\n")))

(defun leetcode-versed--render (attempt label &optional reply)
  "Update ATTEMPT's results in place using LABEL and REPLY."
  (let* ((frame (leetcode-versed--attempt-frame attempt))
         (results (and (frame-live-p frame) (frame-parameter frame 'leetcode-versed-results)))
         (cases (plist-get reply :cases)))
    (when (and (frame-live-p frame) (buffer-live-p results)
               (eq attempt (frame-parameter frame 'leetcode-versed-attempt)))
      (with-current-buffer results
        (setq leetcode-versed--displayed-attempt attempt)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (propertize label 'face 'bold)
                  (format " · Local %s · %s"
                          (if (equal (leetcode-versed--attempt-operation attempt) "submit")
                              "suite check" "run")
                          (leetcode-versed--attempt-language attempt)))
          (when (> (length cases) 0)
            (insert (format " · %d/%d passed"
                            (cl-count-if (lambda (item) (eq (plist-get item :passed) t)) cases)
                            (length cases))))
          (insert "\n")
          (cond
           ((not (leetcode-versed--attempt-solution attempt))
            (insert "Saved attempt · draft unavailable\n"))
           ((leetcode-versed--stale-p attempt)
            (insert (propertize "Earlier draft or input · run again to check edits\n"
                                'face 'warning))))
          (insert (leetcode-versed--summary (frame-parameter frame 'leetcode-versed-progress)) "\n")
          (leetcode-versed--details reply)
          (goto-char (point-min))
          (set-buffer-modified-p nil)))
      (unless (get-buffer-window results frame)
        (message "Versed local practice · %s" label)))))

(defun leetcode-versed--show-results ()
  "Show the result pane in response to an explicit workspace command."
  (let* ((panes (frame-parameter nil 'leetcode-versed-panes))
         (statement (nth 2 panes))
         (prior (frame-parameter nil 'leetcode-versed-results))
         (results (if (buffer-live-p prior) prior
                    (generate-new-buffer leetcode-versed--results-name))))
    (set-frame-parameter nil 'leetcode-versed-results results)
    (with-current-buffer results
      (unless (derived-mode-p 'leetcode-versed-results-mode)
        (leetcode-versed-results-mode)))
    (set-frame-parameter nil 'leetcode-versed-panes (list (car panes) (cadr panes) statement results))
    (unless (get-buffer-window results)
      (if-let* ((window (and (buffer-live-p statement) (get-buffer-window statement))))
          (set-window-buffer window results)
        ;; Compact frames may only have space for one pane at a time.
        ;; Switch only on the explicit command, never in a response callback.
        (switch-to-buffer results)))))

(defun leetcode-versed--end-polling (attempt)
  "Release the background reference when ATTEMPT stops polling."
  (when-let* ((timer (leetcode-versed--attempt-timer attempt)))
    (cancel-timer timer))
  (setq leetcode-versed--active-attempts (delq attempt leetcode-versed--active-attempts))
  (setf (leetcode-versed--attempt-deadline attempt) nil
        (leetcode-versed--attempt-timer attempt) nil
        (leetcode-versed--attempt-token attempt) nil))

(defun leetcode-versed--pause (attempt reason)
  "End polling for ATTEMPT on REASON while retaining the ID for recovery."
  (leetcode-versed--end-polling attempt)
  (leetcode-versed--render attempt (concat reason " · C-c C-r to check again")))

(defun leetcode-versed--attempt-failed (attempt reason)
  "Handle REASON according to whether the core could have recorded ATTEMPT."
  (if (or (eq leetcode-versed-rpc--error-code -32012)
          (and (equal (leetcode-versed--attempt-method attempt) "attempt.start")
               (memq leetcode-versed-rpc--error-code
                     '(unsent -32600 -32601 -32602 -32002 -32011 -32014))))
      (let ((frame (leetcode-versed--attempt-frame attempt))
            (source (leetcode-versed--attempt-solution attempt)))
        (leetcode-versed--end-polling attempt)
        (leetcode-versed--render attempt (concat reason " · Check the draft and try again"))
        (when (and (buffer-live-p source)
                   (eq attempt (buffer-local-value 'leetcode-versed--last-attempt source)))
          (with-current-buffer source (setq leetcode-versed--last-attempt nil)))
        (when (and (frame-live-p frame)
                   (eq attempt (frame-parameter frame 'leetcode-versed-attempt)))
          (set-frame-parameter frame 'leetcode-versed-attempt nil)
          (let ((progress (frame-parameter frame 'leetcode-versed-progress)))
            (when (equal (leetcode-versed--attempt-id attempt)
                         (plist-get (plist-get progress :latest) :attemptId))
              (set-frame-parameter frame 'leetcode-versed-progress
                                   (plist-put progress :latest nil))))))
    (leetcode-versed--pause attempt reason)))

(defun leetcode-versed--disconnect-attempts (reason)
  "Stop scheduled and in-flight checks on disconnect with REASON."
  (dolist (attempt (copy-sequence leetcode-versed--active-attempts))
    (leetcode-versed--attempt-failed attempt reason)))

(add-hook 'leetcode-versed-rpc-disconnected-hook #'leetcode-versed--disconnect-attempts)

(defun leetcode-versed--current-attempt-p (frame attempt)
  "Whether ATTEMPT can update the exercise currently displayed in FRAME."
  (when (frame-live-p frame)
    (if-let* ((active (frame-parameter frame 'leetcode-versed-attempt)))
        (eq attempt active)
      ;; Returning from a different problem restores only the saved ID.
      (let ((progress (frame-parameter frame 'leetcode-versed-progress)))
        (and (equal (leetcode-versed--attempt-profile attempt)
                    (frame-parameter frame 'leetcode-versed-profile))
             (equal (leetcode-versed--attempt-id attempt)
                    (plist-get (plist-get progress :latest) :attemptId)))))))

(defun leetcode-versed--reply (attempt reply)
  "Handle an ATTEMPT status REPLY and schedule the next check if needed."
  (let ((frame (leetcode-versed--attempt-frame attempt))
        (remaining (- (leetcode-versed--attempt-deadline attempt) (float-time))))
    (cond
     ((not (equal (plist-get reply :attemptId) (leetcode-versed--attempt-id attempt)))
      (leetcode-versed--pause attempt "Mismatched attempt ID"))
     ((equal (plist-get reply :state) "finished")
      (leetcode-versed--end-polling attempt)
      ;; A prior exercise can finish after moving on to another problem.
      ;; Deliver its hook, but never replace the new exercise's totals.
      (when (and (plist-get reply :progress) (leetcode-versed--current-attempt-p frame attempt))
        (leetcode-versed--progress frame (plist-get reply :progress)))
      (let ((verdict (or (plist-get reply :verdict) "unknown")))
        (leetcode-versed--render
         attempt
         (if (and (equal verdict "accepted")
                  (equal (leetcode-versed--attempt-operation attempt) "run"))
             "Passed"
           (capitalize (string-replace "_" " " verdict)))
         reply))
      (when (leetcode-versed--attempt-notify attempt)
        (setf (leetcode-versed--attempt-notify attempt) nil)
        (let ((source (leetcode-versed--attempt-solution attempt)))
          (if (buffer-live-p source)
              (with-current-buffer source
                (leetcode-versed-rpc--notify-hook 'leetcode-versed-submission-result-hook reply))
            (with-temp-buffer
              (leetcode-versed-rpc--notify-hook 'leetcode-versed-submission-result-hook reply))))))
     ((not (member (plist-get reply :state) '("pending" "started")))
      (leetcode-versed--pause attempt "Unknown attempt state"))
     ((<= remaining 0) (leetcode-versed--pause attempt "Status check timed out"))
     (t
      (leetcode-versed--render attempt "Running…")
      (let ((delay (/ (max 50 (min 2000 (or (plist-get reply :retryAfterMs) 200))) 1000.0))
            (token (gensym "poll-")))
        (setf (leetcode-versed--attempt-token attempt) token
              (leetcode-versed--attempt-timer attempt)
              (run-at-time
               (min delay remaining) nil
               (lambda ()
                 (when (eq token (leetcode-versed--attempt-token attempt))
                   (leetcode-versed--request attempt "attempt.status"))))))))))

(defun leetcode-versed--request (attempt method &optional params)
  "Send METHOD for ATTEMPT, with extra PARAMS only on the initial request."
  (when-let* ((timer (leetcode-versed--attempt-timer attempt)))
    (cancel-timer timer)
    (setf (leetcode-versed--attempt-timer attempt) nil))
  ;; A cancellation or manual refresh supersedes an outstanding reply.
  (let ((token (gensym "request-")))
    (setf (leetcode-versed--attempt-token attempt) token
          (leetcode-versed--attempt-method attempt) method)
    (cond
     ((not (equal (leetcode-versed--attempt-profile attempt) leetcode-versed-profile))
      (leetcode-versed--pause attempt "Profile changed"))
     ((>= (float-time) (leetcode-versed--attempt-deadline attempt))
      (leetcode-versed--pause attempt "Status check timed out"))
     (t
      (cl-pushnew attempt leetcode-versed--active-attempts :test #'eq)
      (leetcode-versed-rpc-request
       method (append (list :attemptId (leetcode-versed--attempt-id attempt)) params)
       (lambda (reply)
         (when (eq token (leetcode-versed--attempt-token attempt))
           (setf (leetcode-versed--attempt-token attempt) nil)
           (leetcode-versed--reply attempt reply)))
       (lambda (reason)
         (when (eq token (leetcode-versed--attempt-token attempt))
           (setf (leetcode-versed--attempt-token attempt) nil)
           (leetcode-versed--attempt-failed attempt reason))))))))

(defun leetcode-versed--contents (buffer)
  "Read BUFFER's complete text including unsaved edits."
  (with-current-buffer buffer
    (save-restriction
      (widen)
      (buffer-substring-no-properties (point-min) (point-max)))))

(defun leetcode-versed--restore-attempt ()
  "Reattach the current exercise to its existing poll or saved draft attempt."
  (let* ((slug (frame-parameter nil 'leetcode-versed-slug))
         (source (car (frame-parameter nil 'leetcode-versed-panes)))
         (latest (plist-get (frame-parameter nil 'leetcode-versed-progress) :latest))
         (id (plist-get latest :attemptId))
         (saved (and (buffer-live-p source)
                     (buffer-local-value 'leetcode-versed--last-attempt source)))
         (matches (lambda (item)
                    (and item (equal slug (leetcode-versed--attempt-slug item))
                         (equal leetcode-versed-profile (leetcode-versed--attempt-profile item)))))
         (attempt
          (or (cl-find-if matches leetcode-versed--active-attempts)
              (cl-find-if (lambda (item)
                            (and (funcall matches item)
                                 (or (not id) (equal id (leetcode-versed--attempt-id item)))))
                          (list (frame-parameter nil 'leetcode-versed-attempt) saved)))))
    (when attempt (setf (leetcode-versed--attempt-frame attempt) (selected-frame)))
    (set-frame-parameter nil 'leetcode-versed-attempt attempt)))

(defun leetcode-versed--check-workspace ()
  "Validate the current buffer and recover the matching attempt."
  (leetcode-versed--ensure-workspace)
  (leetcode-versed--restore-attempt))

(defvar-local leetcode-versed--linked-draft nil
  "Owner of an editable, browser-only problem draft from the Library.")

(defun leetcode-versed--linked-slug ()
  "Return the current linked problem slug after checking the draft's owner."
  (when-let* ((owner leetcode-versed--linked-draft))
    (unless (and (eq (plist-get owner :buffer) (current-buffer))
                 (equal (plist-get owner :profile) leetcode-versed-profile)
                 (equal (plist-get owner :file) buffer-file-name))
      (user-error "Reopen this draft from the current profile's Library"))
    (plist-get owner :slug)))

(defun leetcode-versed--copy-source ()
  "Return the live solution belonging to this workspace or results pane."
  (if (derived-mode-p 'leetcode-versed-results-mode)
      (let ((attempt leetcode-versed--displayed-attempt))
        (unless (and attempt (eq attempt (frame-parameter nil 'leetcode-versed-attempt))
                     (eq (current-buffer) (frame-parameter nil 'leetcode-versed-results))
                     (eq (selected-frame) (leetcode-versed--attempt-frame attempt))
                     (equal leetcode-versed-profile (leetcode-versed--attempt-profile attempt))
                     (equal (frame-parameter nil 'leetcode-versed-slug)
                            (leetcode-versed--attempt-slug attempt))
                     (equal (frame-parameter nil 'leetcode-versed-language)
                            (leetcode-versed--attempt-language attempt))
                     (eq (car (frame-parameter nil 'leetcode-versed-panes))
                         (leetcode-versed--attempt-solution attempt)))
          (user-error "Select the current solution draft before copying")))
    (leetcode-versed--ensure-workspace))
  (let ((source (car (frame-parameter nil 'leetcode-versed-panes))))
    (unless (and (buffer-live-p source) (leetcode-versed--valid-pane-p source))
      (user-error "Open the current solution before copying"))
    source))

(defun leetcode-versed--terminal-clipboard ()
  "Find a local clipboard command for a terminal without an Emacs bridge."
  (unless (or (display-graphic-p) (getenv "SSH_CONNECTION") (getenv "SSH_TTY"))
    (cond ((and (eq system-type 'darwin) (file-executable-p "/usr/bin/pbcopy"))
           '("/usr/bin/pbcopy"))
          ((and (getenv "WAYLAND_DISPLAY") (executable-find "wl-copy"))
           (list (executable-find "wl-copy")))
          ((and (getenv "DISPLAY") (executable-find "xclip"))
           (list (executable-find "xclip") "-selection" "clipboard")))))

(defun leetcode-versed--send-clipboard (text command)
  "Write TEXT to local clipboard COMMAND on stdin, returning success."
  (with-temp-buffer
    (let ((default-directory temporary-file-directory)
          (coding-system-for-write 'utf-8-unix))
      (insert text)
      (condition-case nil
          (eq 0 (apply #'call-process-region (point-min) (point-max)
                       (car command) nil nil nil (cdr command)))
        (file-error nil)))))

;;;###autoload
(defun leetcode-versed-copy-solution ()
  "Copy the complete current draft for manual pasting on LeetCode.
Include unsaved edits and ignore narrowing, selection and text properties.
This works without a running core and never opens a URL or submits code."
  (interactive)
  (let* ((linked (leetcode-versed--linked-slug))
         (source (if linked (current-buffer) (leetcode-versed--copy-source)))
         (text (leetcode-versed--contents source))
         (bridge (and (or (display-graphic-p)
                          (not (eq interprogram-cut-function 'gui-select-text)))
                      interprogram-cut-function))
         (select-enable-clipboard t)
         (select-enable-primary nil)
         (save-interprogram-paste-before-kill nil))
    (when (string-blank-p text)
      (user-error "This solution is empty"))
    ;; Let Emacs apply the user's kill filter first. A rejected or rewritten
    ;; draft must never go to a second clipboard backend in its original form.
    (let* (approved
           (interprogram-cut-function (lambda (value) (setq approved (equal text value)))))
      (kill-new (copy-sequence text))
      (unless approved
        (user-error "Emacs filtered the draft. Clipboard unchanged")))
    (if (if bridge
            (condition-case nil (progn (funcall bridge text) t) (error nil))
          ;; A nil cut function explicitly disables interprogram transfers.
          (and (eq interprogram-cut-function 'gui-select-text)
               (when-let* ((cmd (leetcode-versed--terminal-clipboard)))
                 (leetcode-versed--send-clipboard text cmd))))
        (message "Copied %s (%s) for manual paste · C-c C-w opens the problem"
                 (or linked (frame-parameter nil 'leetcode-versed-slug))
                 (or (plist-get leetcode-versed--linked-draft :language)
                     (frame-parameter nil 'leetcode-versed-language)))
      (message "Solution in Emacs kill ring only. Enable clipboard integration for browser paste"))))

(defun leetcode-versed--runner-tool (language)
  "Return the local executable for LANGUAGE on the core's search path."
  (when (or leetcode-versed-tracking-only
            (and leetcode-versed-rpc--process
                 (process-get leetcode-versed-rpc--process 'versed-tracking-only)))
    (user-error "Tracking only. To run code, disable tracking-only and restart Versed"))
  (let* ((policy (leetcode-versed--execution-policy))
         (sandbox (eq policy 'sandbox))
         (tool (if sandbox "docker"
                 (pcase language
                   ("rust" "rustc") ("python3" "python3") ("golang" "go")
                   (_ (user-error "No local runner for %s" language)))))
         (exec-path (if leetcode-versed-rpc--process
                        (process-get leetcode-versed-rpc--process 'versed-tools)
                      (leetcode-versed-rpc--tool-directories))))
    (when (and leetcode-versed-rpc--process
               (not (eq policy (process-get leetcode-versed-rpc--process 'versed-execution-policy))))
      (user-error "Execution mode changed. Use M-x leetcode-versed-restart"))
    (or (executable-find tool)
        (and sandbox (user-error "Docker is missing. Install Docker, restart Versed and use M-x leetcode-versed-build-sandbox"))
        (user-error "%s is missing from the core's PATH. Install it and restart Versed" tool))))

(defun leetcode-versed--start-attempt (operation)
  "Confirm and start a local OPERATION on the displayed problem."
  ;; A background callback must not silently activate a different exercise.
  (unless (or (memq (current-buffer) (frame-parameter nil 'leetcode-versed-panes))
              (eq (current-buffer) (window-buffer (selected-window))))
    (user-error "Select the draft before starting practice"))
  (leetcode-versed--check-workspace)
  (let* ((panes (frame-parameter nil 'leetcode-versed-panes))
         (source (car panes))
         (run (equal operation "run"))
         (input (and run (cadr panes)))
         (slug (frame-parameter nil 'leetcode-versed-slug))
         (profile leetcode-versed-profile)
         (language (frame-parameter nil 'leetcode-versed-language))
         (previous (frame-parameter nil 'leetcode-versed-attempt))
         (policy (leetcode-versed--execution-policy))
         (tool (leetcode-versed--runner-tool language))
         (shown (window-buffer))
         (revision (and (buffer-live-p source) (buffer-chars-modified-tick source)))
         (input-revision (and input (buffer-live-p input) (buffer-chars-modified-tick input))))
    (unless (and (buffer-live-p source) (or (not run) (buffer-live-p input)))
      (user-error "Reopen the exercise with M-x leetcode-versed"))
    (when (and previous (leetcode-versed--attempt-deadline previous))
      (user-error "An attempt is running.  Cancel with C-c C-k or check with C-c C-r"))
    (when (y-or-n-p (format "%s %s (%s) %s (no upload)? "
                            (if run "Run" "Judge") slug language
                            (if (eq policy 'sandbox) "in the local Docker sandbox"
                              (format "with %s locally, unsandboxed with your permissions" tool))))
      (unless (and (equal profile leetcode-versed-profile)
                   (eq policy (leetcode-versed--execution-policy))
                   (equal slug (frame-parameter nil 'leetcode-versed-slug))
                   (equal language (frame-parameter nil 'leetcode-versed-language))
                   (eq panes (frame-parameter nil 'leetcode-versed-panes))
                   (eq shown (window-buffer))
                   (buffer-live-p source)
                   (eql revision (buffer-chars-modified-tick source))
                   (or (not run)
                       (and (buffer-live-p input)
                            (eql input-revision (buffer-chars-modified-tick input))))
                   (equal tool (leetcode-versed--runner-tool language)))
        (user-error "Exercise changed while confirming.  Try again"))
      (let ((params (append (list :operation operation :slug slug
                                  :language language :code (leetcode-versed--contents source))
                            (when input (list :input (leetcode-versed--contents input)))))
            (attempt (make-leetcode-versed--attempt
                      :id (format "%d-%s" (emacs-pid) (format-time-string "%s%N"))
                      :frame (selected-frame) :profile profile :slug slug
                      :language language :operation operation
                      :solution source :revision revision
                      :input input :input-revision input-revision
                      :notify (not run) :deadline (+ (float-time) leetcode-versed--poll-timeout))))
        (with-current-buffer source (setq leetcode-versed--last-attempt attempt))
        (set-frame-parameter nil 'leetcode-versed-attempt attempt)
        (leetcode-versed--show-results)
        (leetcode-versed--render attempt "Starting…")
        (leetcode-versed--request attempt "attempt.start" params)))))

(defun leetcode-versed-run ()
  "Run the current draft on edited example input locally without credit."
  (interactive)
  (leetcode-versed--start-attempt "run"))

;;;###autoload
(defun leetcode-versed-check-suite ()
  "Check the current draft against the full local suite without any upload."
  (interactive)
  (leetcode-versed--start-attempt "submit"))

;; Keep callers of the original local command working. The wire operation
;; and stored history use the same name as previous offline previews.
(defalias 'leetcode-versed-submit #'leetcode-versed-check-suite)

(defun leetcode-versed--recheck (method)
  "Send METHOD for the last local attempt without sending source again."
  (leetcode-versed--check-workspace)
  (let* ((progress (frame-parameter nil 'leetcode-versed-progress))
         (latest (plist-get progress :latest))
         (attempt (or (frame-parameter nil 'leetcode-versed-attempt)
                      (and (plist-get latest :attemptId)
                           (make-leetcode-versed--attempt
                            :frame (selected-frame) :profile leetcode-versed-profile
                            :slug (frame-parameter nil 'leetcode-versed-slug)
                            :id (plist-get latest :attemptId)
                            :language (plist-get latest :language)
                            :operation (plist-get latest :operation))))))
    (unless attempt (user-error "No local attempt to check yet"))
    (set-frame-parameter nil 'leetcode-versed-attempt attempt)
    (setf (leetcode-versed--attempt-deadline attempt) (+ (float-time) leetcode-versed--poll-timeout))
    (leetcode-versed--show-results)
    (leetcode-versed--render attempt "Checking…")
    (leetcode-versed--request attempt method)))

(defun leetcode-versed-status ()
  "Check the latest local attempt without replaying the submitted code."
  (interactive)
  (leetcode-versed--recheck "attempt.status"))

(defun leetcode-versed-cancel ()
  "Request cancellation of the latest local attempt."
  (interactive)
  (leetcode-versed--recheck "attempt.cancel"))

(provide 'leetcode-versed-attempt)
;;; leetcode-versed-attempt.el ends here
