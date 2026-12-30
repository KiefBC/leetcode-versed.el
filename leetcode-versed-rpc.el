;;; leetcode-versed-rpc.el --- Talk to the Versed core -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; One local subprocess speaks newline-delimited JSON-RPC.  Send no problem
;; data until the core has acknowledged our protocol version.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)

(defgroup leetcode-versed nil
  "Practice programming problems with LeetCode Versed."
  :group 'tools)

(defconst leetcode-versed-version "0.7.0"
  "Expected Versed core release version.")

(defcustom leetcode-versed-executable nil
  "Explicit path or executable name of the Versed core.
When nil, Versed looks for `leetcode-versed-core' on `exec-path'."
  :type '(choice (const :tag "Search exec-path for leetcode-versed-core" nil)
                 (file :tag "Executable path")
                 (string :tag "Executable name")))

(defcustom leetcode-versed-database-file
  (let ((root (getenv "XDG_DATA_HOME")))
    (expand-file-name "leetcode-versed/practice.sqlite3"
                      (if (and root (file-name-absolute-p root)) root "~/.local/share")))
  "Local practice history and quests file, or nil for in-memory storage.
The core never stores solution text here.  Restart it after changing this."
  :type '(choice (const :tag "In memory" nil) file))

(defcustom leetcode-versed-profile
  (let ((name (getenv "LEETCODE_VERSED_PROFILE")))
    (if (or (null name) (string-empty-p name)) "local" name))
  "Profile for local attempts, quest catalog and progress.
Use 1 to 64 ASCII letters, numbers, dots, underscores or hyphens.
After changing this, restart the core and reopen the quest board."
  :type 'string)

(defcustom leetcode-versed-rpc-timeout 15
  "Seconds to wait for a response from the Versed core."
  :type 'number)

(defcustom leetcode-versed-tracking-only nil
  "Disable local compilation and execution while keeping practice records.
Run `leetcode-versed-restart' after changing this option.  The core also
enforces the restriction for its whole lifetime."
  :type 'boolean
  :risky t)

(defcustom leetcode-versed-execution-mode 'sandbox
  "Choose where Versed compiles and runs drafts.
The default uses a new local Docker sandbox per attempt.  Build its image
once per release with `leetcode-versed-build-sandbox'.  Missing Docker or
a missing image never enables host execution.

The trusted-local option executes code with your user permissions.  Only
use it for code you trust.  Tracking only overrides both settings.
Use `leetcode-versed-restart' after changing this option."
  :type '(choice (const :tag "Isolated local Docker worker" sandbox)
                 (const :tag "Trusted local code (unsandboxed)" trusted-local))
  :risky t)

(defun leetcode-versed--execution-policy ()
  "Return the execution policy requested for this core."
  (cond (leetcode-versed-tracking-only 'tracking-only)
        ((memq leetcode-versed-execution-mode '(sandbox trusted-local))
         leetcode-versed-execution-mode)
        (t (user-error "Invalid Versed execution mode"))))

(defun leetcode-versed--runner-label ()
  "Return a short label for the selected local policy."
  (pcase (leetcode-versed--execution-policy)
    ('sandbox "Docker sandbox")
    ('trusted-local "Trusted local · unsandboxed")
    ('tracking-only "Tracking only")))

(defconst leetcode-versed-rpc--version 1)
(defconst leetcode-versed-rpc--required-methods
  '("dashboard.get" "problem.get" "attempt.start" "attempt.status" "attempt.cancel"
    "quest.get" "quest.import" "quest.reset" "quest.manual"
    "collections.get" "collections.update" "review.get"
    "sessions.get" "sessions.start" "sessions.finish" "learning.get" "learning.update")
  "Methods required by the frontend, including in same-version preview builds.")
(defconst leetcode-versed-rpc--default-executable "leetcode-versed-core")
(defvar leetcode-versed-rpc--process nil)
(defvar leetcode-versed-rpc--ready nil)
(defvar leetcode-versed-rpc--partial "")
(defvar leetcode-versed-rpc--queue nil)
(defvar leetcode-versed-rpc--pending (make-hash-table :test #'eql))
(defvar leetcode-versed-rpc--next-id 0)
(defvar leetcode-versed-rpc--error-code nil
  "RPC code during a failure callback, or `unsent' before dispatch.")
(defvar leetcode-versed-rpc-disconnected-hook nil
  "Functions called with the shutdown reason when a connection is detached.")

(cl-defstruct leetcode-versed-rpc--call success failure timer)

(defun leetcode-versed-rpc--notify (callback value)
  "Call CALLBACK with VALUE without interrupting unrelated requests."
  (condition-case err
      (funcall callback value)
    (error (message "Versed callback failed: %s" (error-message-string err)))))

(defun leetcode-versed-rpc--notify-hook (hook value)
  "Deliver VALUE to each function on HOOK, isolating failed listeners."
  (run-hook-wrapped hook (lambda (fn) (leetcode-versed-rpc--notify fn value) nil)))

(defun leetcode-versed-rpc--close (reason)
  "Detach the current core and fail all requests with REASON."
  (let ((process leetcode-versed-rpc--process)
        (pending leetcode-versed-rpc--pending)
        (queue leetcode-versed-rpc--queue))
    ;; The sentinel and callbacks may start another connection.
    (setq leetcode-versed-rpc--process nil
          leetcode-versed-rpc--ready nil
          leetcode-versed-rpc--partial ""
          leetcode-versed-rpc--pending (make-hash-table :test #'eql)
          leetcode-versed-rpc--queue nil)
    ;; Cancel scheduled work before waiting for EOF, which can run timers.
    (let ((leetcode-versed-rpc--error-code (and queue 'unsent)))
      (leetcode-versed-rpc--notify-hook 'leetcode-versed-rpc-disconnected-hook reason))
    (when (and process (process-live-p process))
      ;; EOF lets the core cancel its local jobs, reap children and close SQLite.
      ;; Bound the wait in case an incompatible executable is unresponsive.
      (when (process-command process)
        (ignore-errors (process-send-eof process))
        (let ((deadline (+ (float-time) 0.5)))
          (while (and (process-live-p process) (< (float-time) deadline))
            (accept-process-output process 0.02))))
      (when (process-live-p process) (delete-process process)))
    (maphash
     (lambda (_id call)
       (cancel-timer (leetcode-versed-rpc--call-timer call))
       (leetcode-versed-rpc--notify (leetcode-versed-rpc--call-failure call) reason))
     pending)
    (let ((leetcode-versed-rpc--error-code 'unsent))
      (dolist (request queue)
        (leetcode-versed-rpc--notify (nth 3 request) reason)))))

(defun leetcode-versed-rpc--finish (id result &optional failure)
  "Resolve request ID once with RESULT or a FAILURE message."
  (when-let* ((call (gethash id leetcode-versed-rpc--pending)))
    (remhash id leetcode-versed-rpc--pending)
    (cancel-timer (leetcode-versed-rpc--call-timer call))
    (leetcode-versed-rpc--notify
     (if failure (leetcode-versed-rpc--call-failure call)
       (leetcode-versed-rpc--call-success call))
     (or failure result))))

(defun leetcode-versed-rpc--receive (line)
  "Deliver a single JSON-RPC reply from LINE."
  (let* ((reply (json-parse-string line :object-type 'plist))
         (id (plist-get reply :id))
         (failure (plist-get reply :error)))
    (unless (and (equal (plist-get reply :jsonrpc) "2.0")
                 (integerp id)
                 (if failure
                     (and (stringp (plist-get failure :message))
                          (not (plist-member reply :result)))
                   (plist-member reply :result)))
      (error "Invalid JSON-RPC reply"))
    (let ((leetcode-versed-rpc--error-code (plist-get failure :code)))
      (leetcode-versed-rpc--finish id (plist-get reply :result)
                                   (plist-get failure :message)))))

(defun leetcode-versed-rpc--filter (process chunk)
  "Collect complete lines from CHUNK belonging to PROCESS."
  (when (eq process leetcode-versed-rpc--process)
    (setq leetcode-versed-rpc--partial (concat leetcode-versed-rpc--partial chunk))
    (while (and (eq process leetcode-versed-rpc--process)
                (string-match "\n" leetcode-versed-rpc--partial))
      (let ((line (substring leetcode-versed-rpc--partial 0 (match-beginning 0))))
        (setq leetcode-versed-rpc--partial
              (substring leetcode-versed-rpc--partial (match-end 0)))
        (condition-case nil
            (leetcode-versed-rpc--receive line)
          (error (leetcode-versed-rpc--close "Invalid response from Versed core")))))))

(defun leetcode-versed-rpc--sentinel (process event)
  "Report a terminal EVENT for the current PROCESS."
  (when (and (eq process leetcode-versed-rpc--process)
             (not (process-live-p process)))
    (leetcode-versed-rpc--close (concat "Versed core " (string-trim event)))))

(defun leetcode-versed-rpc--send (method params success failure)
  "Send METHOD with PARAMS and remember SUCCESS and FAILURE callbacks."
  (let ((id (cl-incf leetcode-versed-rpc--next-id))
        ;; Even if the caller prefers pretty JSON, one request occupies one line.
        (json-encoding-pretty-print nil))
    (puthash id (make-leetcode-versed-rpc--call
                 :success success :failure failure
                 :timer (run-at-time leetcode-versed-rpc-timeout nil
                                     #'leetcode-versed-rpc--finish id nil
                                     (format "Versed %s timed out" method)))
             leetcode-versed-rpc--pending)
    (condition-case err
        (let ((line (concat (json-encode
                             (append (list :jsonrpc "2.0" :id id :method method)
                                     (when params (list :params params))))
                            "\n")))
          (if (> (string-bytes line) (* 1024 1024))
              (let ((leetcode-versed-rpc--error-code 'unsent))
                (leetcode-versed-rpc--finish id nil "Versed request exceeds 1 MiB"))
            (process-send-string leetcode-versed-rpc--process line)))
      (error (leetcode-versed-rpc--finish id nil (error-message-string err))))))

(defun leetcode-versed-rpc--install-guidance (&optional configured)
  "Return local installation and retry guidance for the Versed core.
When CONFIGURED is non-nil, explain how to update `leetcode-versed-executable'."
  (if (and configured (not (equal configured leetcode-versed-rpc--default-executable)))
      (format "Update `leetcode-versed-executable' to bin/%s %s from the local package (or set it to nil and add bin/ to PATH/exec-path), then press g in the dashboard or run M-x leetcode-versed-restart."
              leetcode-versed-rpc--default-executable
              leetcode-versed-version)
    (format "Install bin/%s %s from the local package onto PATH/exec-path or set `leetcode-versed-executable', then press g in the dashboard or run M-x leetcode-versed-restart."
            leetcode-versed-rpc--default-executable
            leetcode-versed-version)))

(defun leetcode-versed-rpc--missing-message (configured)
  "Format an actionable error when CONFIGURED or default core is absent."
  (if (and configured (not (equal configured leetcode-versed-rpc--default-executable)))
      (format "Cannot find configured Versed core %s (expected version %s, protocol %d). %s"
              configured leetcode-versed-version leetcode-versed-rpc--version
              (leetcode-versed-rpc--install-guidance configured))
    (format "Cannot find %s on exec-path (expected version %s, protocol %d). %s"
            leetcode-versed-rpc--default-executable
            leetcode-versed-version leetcode-versed-rpc--version
            (leetcode-versed-rpc--install-guidance))))

(defun leetcode-versed-rpc--incompatible-message (path detail &optional configured)
  "Format an actionable error for an incompatible core at PATH with DETAIL.
CONFIGURED is non-nil when PATH came from `leetcode-versed-executable'."
  (format "Incompatible Versed core%s (%s, expected version %s, protocol %d). %s"
          (if path (format " at %s" path) "")
          detail
          leetcode-versed-version
          leetcode-versed-rpc--version
          (leetcode-versed-rpc--install-guidance configured)))

(defun leetcode-versed-rpc--resolve-executable ()
  "Resolve the explicit executable or the default when unset.
Return (PATH . CONFIGURED-P) or signal a `user-error'."
  (when (and leetcode-versed-executable (not (stringp leetcode-versed-executable)))
    (user-error "Set `leetcode-versed-executable' to an executable path, name, or nil"))
  (let* ((name (string-trim (or leetcode-versed-executable "")))
         (configured (unless (string-empty-p name) name))
         (target (or configured leetcode-versed-rpc--default-executable)))
    (when (file-remote-p target)
      (user-error "Versed requires a local core executable: %s" target))
    (let* ((default-directory (if (and (file-name-directory target)
                                       (not (file-remote-p default-directory)))
                                  default-directory
                                temporary-file-directory))
           (path (executable-find target)))
      (unless path
        (user-error "%s" (leetcode-versed-rpc--missing-message configured)))
      (cons path configured))))

(defun leetcode-versed-rpc--initialized (result)
  "Check the handshake RESULT before releasing queued requests."
  (let* ((process leetcode-versed-rpc--process)
         (path (and process
                    (or (process-get process 'versed-executable)
                        (car (process-command process)))))
         (configured (and process (process-get process 'versed-configured)))
         (protocol (and (listp result) (plist-get result :protocolVersion)))
         (version (and (listp result) (plist-get result :version)))
         (methods (and (listp result) (plist-get result :capabilities)))
         (tracking (and (listp result) (eq t (plist-get result :trackingOnly))))
         (policy (process-get process 'versed-execution-policy))
         (missing (cl-find-if-not
                   (lambda (method) (and (vectorp methods) (cl-find method methods :test #'equal)))
                   (if tracking
                       (remove "attempt.start" leetcode-versed-rpc--required-methods)
                     leetcode-versed-rpc--required-methods)))
         (profile (and (listp result) (or (plist-get result :profile) "local"))))
    (cond
     ((not (and (listp result)
                (eql protocol leetcode-versed-rpc--version)
                (equal version leetcode-versed-version)))
      (leetcode-versed-rpc--close
       (leetcode-versed-rpc--incompatible-message
        path
        (format "got version %s, protocol %s"
                (if (and (stringp version) (not (string-empty-p version)))
                    version
                  "unknown")
                (if (and protocol (not (eq protocol :null)))
                    (format "%s" protocol)
                  "unknown"))
        configured)))
     ((or (not (eq tracking (and leetcode-versed-tracking-only t)))
          (not (eq tracking (process-get process 'versed-tracking-only)))
          (and tracking (vectorp methods) (cl-find "attempt.start" methods :test #'equal)))
      (leetcode-versed-rpc--close "Core tracking-only setting mismatch. Use M-x leetcode-versed-restart"))
     ;; A setting edited while initialize was pending can now be invalid.
     ;; Treat that as a mismatch so every queued caller gets an error.
     ((or (not (eq policy (condition-case nil (leetcode-versed--execution-policy)
                            (user-error nil))))
          (not (equal (plist-get result :executionMode) (symbol-name policy))))
      (leetcode-versed-rpc--close "Core execution policy mismatch. Use M-x leetcode-versed-restart"))
     ((not (equal profile leetcode-versed-profile))
      (leetcode-versed-rpc--close
       (leetcode-versed-rpc--incompatible-message
        path
        (format "profile %s did not match %s" profile leetcode-versed-profile)
        configured)))
     (missing
      (leetcode-versed-rpc--close
       (leetcode-versed-rpc--incompatible-message
        path (format "missing method %s" missing) configured)))
     (t
      (setq leetcode-versed-rpc--ready t
            leetcode-versed-rpc--queue (nreverse leetcode-versed-rpc--queue))
      (message "Versed core %s ready: %s" version path)
      (while (and leetcode-versed-rpc--ready leetcode-versed-rpc--queue)
        (apply #'leetcode-versed-rpc--send (pop leetcode-versed-rpc--queue)))))))

(defun leetcode-versed-rpc--tool-directories ()
  "Use the same absolute local PATH entries for checks and child processes."
  (seq-filter (lambda (dir)
                (and dir (file-name-absolute-p dir) (not (file-remote-p dir))))
              (parse-colon-path (or (getenv "PATH") ""))))

;;;###autoload
(defun leetcode-versed-build-sandbox ()
  "Build this version's local Docker worker after confirming the download.
This runs separately from practice and never sends a draft to the builder."
  (interactive)
  (when (process-live-p (get-process "versed-sandbox-build"))
    (user-error "The Versed sandbox is already building"))
  (when (y-or-n-p "Build the local Docker sandbox? This downloads Ubuntu and toolchains. ")
    (let* ((path (car (leetcode-versed-rpc--resolve-executable)))
           (default-directory temporary-file-directory)
           (log (get-buffer-create "*Versed Sandbox Build*"))
           (tools (leetcode-versed-rpc--tool-directories))
           (process-environment
            (cons (concat "PATH=" (mapconcat #'identity tools path-separator)) process-environment)))
      (with-current-buffer log
        (let ((inhibit-read-only t)) (erase-buffer))
        (special-mode))
      (make-process
       :name "versed-sandbox-build" :command (list path "--build-sandbox")
       :connection-type 'pipe :buffer log
       :sentinel (lambda (proc _event)
                   (when (memq (process-status proc) '(exit signal))
                     (message (if (and (eq (process-status proc) 'exit)
                                       (zerop (process-exit-status proc)))
                                  "Versed sandbox built. Use C-c C-t to run a draft"
                                "Sandbox build failed. See *Versed Sandbox Build*")))))
      (display-buffer log))))

(defun leetcode-versed-rpc--start ()
  "Start the local child and negotiate a protocol version."
  (let* ((database (and leetcode-versed-database-file
                        (expand-file-name leetcode-versed-database-file)))
         (resolved (leetcode-versed-rpc--resolve-executable))
         (path (car resolved))
         (configured (cdr resolved))
         (tools (leetcode-versed-rpc--tool-directories))
         (policy (leetcode-versed--execution-policy))
         (process-environment
          (cons (concat "PATH=" (mapconcat #'identity tools path-separator)) process-environment))
         (default-directory temporary-file-directory))
    (when database
      (when (file-remote-p database)
        (user-error "Versed requires a local database path"))
      (make-directory (file-name-directory database) t))
    (add-hook 'kill-emacs-hook #'leetcode-versed-stop)
    (setq leetcode-versed-rpc--process
          (make-process :name "leetcode-versed-core"
                        :command (append (list path (concat "--" (symbol-name policy)))
                                         (when database (list "--database" database)))
                        :connection-type 'pipe :coding 'utf-8-unix :noquery t
                        :stderr (get-buffer-create " *leetcode-versed-stderr*")
                        :filter #'leetcode-versed-rpc--filter
                        :sentinel #'leetcode-versed-rpc--sentinel))
    (process-put leetcode-versed-rpc--process 'versed-profile leetcode-versed-profile)
    (process-put leetcode-versed-rpc--process 'versed-execution-policy policy)
    (process-put leetcode-versed-rpc--process 'versed-tracking-only (and leetcode-versed-tracking-only t))
    (process-put leetcode-versed-rpc--process 'versed-tools tools)
    (process-put leetcode-versed-rpc--process 'versed-executable path)
    (process-put leetcode-versed-rpc--process 'versed-configured configured)
    (leetcode-versed-rpc--send
     "initialize" (list :protocolVersion leetcode-versed-rpc--version
                        :profile leetcode-versed-profile)
     #'leetcode-versed-rpc--initialized
     (lambda (reason)
       (when (and leetcode-versed-rpc--process (not leetcode-versed-rpc--ready))
         (let ((case-fold-search t))
           (leetcode-versed-rpc--close
            (if (string-match-p "protocol\\|version\\|method" reason)
                (leetcode-versed-rpc--incompatible-message path reason configured)
              reason))))))))

(defun leetcode-versed-rpc-request (method params on-success on-error)
  "Call METHOD asynchronously with the property list PARAMS.
Invoke ON-SUCCESS with the decoded result or ON-ERROR with a message.
Objects decode to keyword property lists.  Start the core as needed."
  (cond
   ((and (equal method "attempt.start") leetcode-versed-tracking-only)
    (let ((leetcode-versed-rpc--error-code 'unsent))
      (leetcode-versed-rpc--notify on-error "Tracking only. Local execution is disabled")))
   ((and leetcode-versed-rpc--process
         (not (eq (leetcode-versed--execution-policy)
                  (process-get leetcode-versed-rpc--process 'versed-execution-policy))))
    (let ((leetcode-versed-rpc--error-code 'unsent))
      (leetcode-versed-rpc--notify on-error "Execution mode changed. Use M-x leetcode-versed-restart")))
   ((and leetcode-versed-rpc--process
         (not (equal leetcode-versed-profile
                     (process-get leetcode-versed-rpc--process 'versed-profile))))
    (let ((leetcode-versed-rpc--error-code 'unsent))
      (leetcode-versed-rpc--notify
       on-error "Profile changed. Use M-x leetcode-versed-restart and reopen the quest board")))
   (leetcode-versed-rpc--ready
    (leetcode-versed-rpc--send method params on-success on-error))
   (t
    (push (list method params on-success on-error) leetcode-versed-rpc--queue)
    (unless leetcode-versed-rpc--process
      (condition-case err
          (leetcode-versed-rpc--start)
        (error (leetcode-versed-rpc--close (error-message-string err))))))))

;;;###autoload
(defun leetcode-versed-stop ()
  "Stop the Versed core, cancelling outstanding requests."
  (interactive)
  (leetcode-versed-rpc--close "Versed core stopped"))

;;;###autoload
(defun leetcode-versed-restart ()
  "Restart the Versed core without closing solution buffers."
  (interactive)
  (leetcode-versed-stop)
  ;; An error callback from the cancelled requests may already have restarted.
  (unless leetcode-versed-rpc--process
    (leetcode-versed-rpc--start)))

(provide 'leetcode-versed-rpc)
;;; leetcode-versed-rpc.el ends here
