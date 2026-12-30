;;; leetcode-versed-rpc-tests.el --- Offline protocol tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'leetcode-versed-rpc)
(require 'leetcode-versed-dashboard)

(defun leetcode-versed-test--make-executable (dir name)
  "Create a dummy executable NAME in DIR and return its path."
  (let ((path (expand-file-name name dir)))
    (with-temp-file path (insert "#!/bin/sh\n"))
    (set-file-modes path #o755)
    path))

(defmacro leetcode-versed-test--with-core (&rest body)
  "Run BODY against in-memory pipes, recording outbound request packets."
  (declare (indent 0))
  `(let ((leetcode-versed-executable (expand-file-name invocation-name invocation-directory))
         (leetcode-versed-database-file nil)
         (leetcode-versed-profile "local")
         (json-encoding-pretty-print t)
         (leetcode-versed-rpc--next-id 0)
         (leetcode-versed-rpc--pending (make-hash-table :test #'eql))
         leetcode-versed-rpc--process leetcode-versed-rpc--ready
         leetcode-versed-rpc--queue (leetcode-versed-rpc--partial "")
         launched sent results failures)
     (cl-letf (((symbol-function 'make-process)
                (lambda (&rest options)
                  (push (plist-get options :command) launched)
                  (make-pipe-process :name "versed-test" :buffer nil :noquery t
                                     :sentinel (plist-get options :sentinel))))
               ((symbol-function 'process-send-string)
                (lambda (_proc line)
                  (should (equal (string-match "\n" line) (1- (length line))))
                  (push (json-parse-string line :object-type 'plist) sent))))
       (unwind-protect
           (cl-flet ((request ()
                       (leetcode-versed-rpc-request
                        "problem.get" '(:slug "two-sum" :language "rust")
                        (lambda (result) (push result results))
                        (lambda (reason) (push reason failures))))
                     (receive (chunk)
                       (leetcode-versed-rpc--filter leetcode-versed-rpc--process chunk)))
             ,@body)
         (leetcode-versed-stop)))))

(defun leetcode-versed-test--handshake (id)
  "Return an offline core's successful initialize reply with ID."
  (concat (json-serialize
           (list :jsonrpc "2.0" :id id
                 :result (list :protocolVersion 1 :version leetcode-versed-version :profile "local"
                           :executionMode "sandbox"
                           :capabilities ["problem.get" "attempt.start" "attempt.status"
                                          "attempt.cancel" "progress.get" "quest.get"
                                          "quest.import" "quest.reset" "quest.manual"
                                          "dashboard.get" "collections.get" "collections.update"
                                          "review.get" "sessions.get" "sessions.start" "sessions.finish"
                                          "learning.get" "learning.update"])))
          "\n"))

(defconst leetcode-versed-test--hello (leetcode-versed-test--handshake 1))

(ert-deftest leetcode-versed-rpc-rejects-incomplete-preview ()
  "Earlier development cores can share the version but lack the dashboard."
  (leetcode-versed-test--with-core
    (request)
    (receive (string-replace "\"dashboard.get\"" "\"old.method\"" leetcode-versed-test--hello))
    (should-not leetcode-versed-rpc--ready)
    (should-not leetcode-versed-rpc--process)
    (should (string-search "dashboard.get" (car failures)))
    (should (= 1 (length sent)))))

(ert-deftest leetcode-versed-rpc-tracking-only-fails-closed ()
  (let ((leetcode-versed-tracking-only t))
    (leetcode-versed-test--with-core
      (request)
      (should (member "--tracking-only" (car launched)))
      ;; Refuse a process which ignored the command-line restriction.
      (receive leetcode-versed-test--hello)
      (should-not leetcode-versed-rpc--ready)
      (should (string-search "tracking" (car failures)))
      (should (= (length sent) 1)))))

(ert-deftest leetcode-versed-rpc-version-constant ()
  (should (equal leetcode-versed-version "0.7.0"))
  (should (eql leetcode-versed-rpc--version 1)))

(ert-deftest leetcode-versed-rpc-framing-and-routing ()
  (leetcode-versed-test--with-core
    (request)
    (request)
    (should (equal sent '((:jsonrpc "2.0" :id 1 :method "initialize"
                           :params (:protocolVersion 1 :profile "local")))))
    (receive (substring leetcode-versed-test--hello 0 12))
    (should (= (length sent) 1))
    (receive (substring leetcode-versed-test--hello 12))
    (should (= (length sent) 3))
    (should (equal (plist-get (car sent) :params) '(:slug "two-sum" :language "rust")))
    (receive "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"starterCode\":\"x → ")
    (should-not results)
    (receive (concat "y\\nz\"}}\n"
                     "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-1,\"message\":\"bad language\"}}\n"
                     "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}\n"))
    (should (equal results '((:starterCode "x → y\nz"))))
    (should (equal failures '("bad language")))
    (should (hash-table-empty-p leetcode-versed-rpc--pending))))

(ert-deftest leetcode-versed-rpc-profile-change-needs-a-new-connection ()
  (leetcode-versed-test--with-core
    (request)
    (receive leetcode-versed-test--hello)
    (let ((leetcode-versed-profile "another"))
      (request)
      (should (string-match-p "Profile changed" (car failures)))
      (should (= (length sent) 2))
      (leetcode-versed-restart)
      (should (equal (plist-get (plist-get (car sent) :params) :profile) "another"))
      ;; Even a matching core version that ignored the profile must never receive drafts.
      (request)
      (receive (leetcode-versed-test--handshake 3))
      (should-not leetcode-versed-rpc--process)
      (should (= (length sent) 3))
      (should (= (length launched) 2))
      (should (string-match-p "profile local did not match another" (car failures))))))

(ert-deftest leetcode-versed-rpc-protocol-mismatch ()
  (let ((dir (make-temp-file "versed-proto-core-" t)))
    (unwind-protect
        (let ((on-path (leetcode-versed-test--make-executable dir "leetcode-versed-core"))
              (bad-bin (leetcode-versed-test--make-executable dir "bad-proto-core")))
          (leetcode-versed-test--with-core
            (let ((exec-path (list dir))
                  (leetcode-versed-executable bad-bin))
              (request)
              (request)
              (should (equal (caar launched) bad-bin))
              (receive "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":9,\"version\":\"0.7.0\"}}\n")
              ;; Incompatible existing executable must never fall back to exec-path.
              (should (= (length sent) 1))
              (should (= (length launched) 1))
              (should-not (equal (caar launched) on-path))
              (should (= (length failures) 2))
              (should (string-match-p "Incompatible" (car failures)))
              (should (string-match-p "protocol 9" (car failures)))
              (should (string-search leetcode-versed-version (car failures)))
              (should (string-match-p "bin/leetcode-versed-core" (car failures)))
              (should (string-match-p "press g" (car failures)))
              (should-not leetcode-versed-rpc--process)
              ;; A core that rejects initialize with a protocol error also closes without fallback.
              (request)
              (receive "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32001,\"message\":\"Unsupported protocol version\"}}\n")
              (should (= (length sent) 2))
              (should (= (length launched) 2))
              (should (equal (caar launched) bad-bin))
              (should (string-match-p "Incompatible" (car failures)))
              (should (string-match-p "Unsupported protocol version" (car failures)))
              (should (string-search leetcode-versed-version (car failures)))
              (should-not leetcode-versed-rpc--process))))
      (delete-directory dir t))))

(ert-deftest leetcode-versed-rpc-old-version-rejected ()
  (let ((dir (make-temp-file "versed-old-core-" t)))
    (unwind-protect
        (let ((on-path (leetcode-versed-test--make-executable dir "leetcode-versed-core"))
              (old-bin (leetcode-versed-test--make-executable dir "old-core")))
          (leetcode-versed-test--with-core
            (let ((exec-path (list dir))
                  (leetcode-versed-executable old-bin))
              (request)
              (request)
              (should (equal (caar launched) old-bin))
              (receive "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"version\":\"0.0.9\",\"profile\":\"local\"}}\n")
              ;; Never release queued requests or auto-run a replacement core.
              (should (= (length sent) 1))
              (should (= (length launched) 1))
              (should-not (equal (caar launched) on-path))
              (should (= (length failures) 2))
              (should (string-match-p "Incompatible" (car failures)))
              (should (string-match-p "0\\.0\\.9" (car failures)))
              (should (string-search (format "expected version %s, protocol 1" leetcode-versed-version)
                                     (car failures)))
              (should (string-match-p "bin/leetcode-versed-core" (car failures)))
              (should (string-match-p "leetcode-versed-executable" (car failures)))
              (should (string-match-p "press g" (car failures)))
              (should-not leetcode-versed-rpc--process)
              (should-not leetcode-versed-rpc--ready)
              ;; Missing version field and newer mismatched versions are also rejected.
              (request)
              (receive "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"protocolVersion\":1,\"profile\":\"local\"}}\n")
              (should (= (length sent) 2))
              (should (= (length launched) 2))
              (should (string-match-p "got version unknown" (car failures)))
              (should-not leetcode-versed-rpc--process)
              (request)
              (receive "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"protocolVersion\":1,\"version\":\"0.2.0\",\"profile\":\"local\"}}\n")
              (should (= (length sent) 3))
              (should (= (length launched) 3))
              (should (string-match-p "got version 0\\.2\\.0" (car failures)))
              (should-not leetcode-versed-rpc--process))))
      (delete-directory dir t))))

(ert-deftest leetcode-versed-rpc-restart-and-exit ()
  (leetcode-versed-test--with-core
    (request)
    (let ((old leetcode-versed-rpc--process))
      (leetcode-versed-restart)
      (should-not (process-live-p old))
      (should (equal failures '("Versed core stopped")))
      (leetcode-versed-rpc--filter old leetcode-versed-test--hello)
      (should-not leetcode-versed-rpc--ready))
    (receive (leetcode-versed-test--handshake 2))
    (request)
    (delete-process leetcode-versed-rpc--process)
    (should (= (length failures) 2))
    (should-not leetcode-versed-rpc--process)
    (should (hash-table-empty-p leetcode-versed-rpc--pending))))

(ert-deftest leetcode-versed-rpc-request-timeout ()
  (leetcode-versed-test--with-core
    (request)
    (let ((leetcode-versed-rpc-timeout 0))
      (receive leetcode-versed-test--hello))
    (accept-process-output nil 0.02)
    (should (equal failures '("Versed problem.get timed out")))
    (receive "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n")
    (should-not results)
    (should (hash-table-empty-p leetcode-versed-rpc--pending))))

(ert-deftest leetcode-versed-rpc-missing-core ()
  (let ((dir (make-temp-file "versed-missing-core-" t)))
    (unwind-protect
        (progn
          ;; Isolated from machine PATH/exec-path: default lookup fails cleanly.
          (leetcode-versed-test--with-core
            (let ((leetcode-versed-executable nil)
                  (exec-path (list dir)))
              (request))
            (should (string-match-p "leetcode-versed-core" (car failures)))
            (should (string-search leetcode-versed-version (car failures)))
            (should (string-match-p "bin/leetcode-versed-core" (car failures)))
            (should (string-match-p "leetcode-versed-executable" (car failures)))
            (should (string-match-p "press g" (car failures)))
            (should (string-match-p "leetcode-versed-restart" (car failures)))
            (should-not leetcode-versed-rpc--process)
            (should-not launched)
            (should-not sent))
          ;; Missing explicit path with nothing on exec-path must give configuration guidance.
          (leetcode-versed-test--with-core
            (let ((leetcode-versed-executable "/nonexistent/leetcode-versed-core")
                  (exec-path (list dir)))
              (request))
            (should (string-match-p "/nonexistent/leetcode-versed-core" (car failures)))
            (should (string-match-p "leetcode-versed-core" (car failures)))
            (should (string-search leetcode-versed-version (car failures)))
            (should (string-match-p "bin/leetcode-versed-core" (car failures)))
            (should (string-match-p "leetcode-versed-executable" (car failures)))
            (should (string-match-p "press g" (car failures)))
            (should-not leetcode-versed-rpc--process)
            (should-not launched)
            (should-not sent)))
      (delete-directory dir t))))

(ert-deftest leetcode-versed-rpc-executable-resolution-and-pinning ()
  (let ((dir (make-temp-file "versed-resolve-core-" t)))
    (unwind-protect
        (let ((on-path (leetcode-versed-test--make-executable dir "leetcode-versed-core"))
              (explicit (leetcode-versed-test--make-executable dir "explicit-core")))
          ;; Explicit existing configuration takes precedence over exec-path.
          (leetcode-versed-test--with-core
            (let ((exec-path (list dir))
                  (leetcode-versed-executable explicit))
              (request)
              (should (equal (caar launched) explicit))))
          ;; When unset or blank, fall back to leetcode-versed-core on exec-path.
          (dolist (value '(nil "   "))
            (leetcode-versed-test--with-core
              (let ((exec-path (list dir))
                    (leetcode-versed-executable value))
                (request)
                (should (equal (caar launched) on-path))
                (receive leetcode-versed-test--hello)
                (should (= (length sent) 2))
                (receive "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"slug\":\"two-sum\"}}\n")
                (should (equal results '((:slug "two-sum")))))))
          ;; Never launch a different binary if the configured core is absent.
          (leetcode-versed-test--with-core
            (let ((exec-path (list dir))
                  (leetcode-versed-executable "/nonexistent/leetcode-versed-core"))
              (request)
              (should (string-search leetcode-versed-executable (car failures)))
              (should-not launched)
              (should-not sent))))
      (delete-directory dir t))))

(ert-deftest leetcode-versed-rpc-recovery-and-dashboard-retry ()
  (let ((empty-dir (make-temp-file "versed-empty-bin-" t))
        (bin-dir (make-temp-file "versed-good-bin-" t))
        (before (buffer-list))
        (snapshot '(:profile "local" :provider "fixture" :refreshedAt 1767146400 :xp 0
                    :resume :null
                    :daily (:slug "two-sum" :title "Two Sum" :date "2026-12-29" :completed :false)
                    :recent []
                    :problems [(:id 1 :slug "two-sum" :title "Two Sum"
                                :difficulty "Easy" :solved :false :manual :false)]
                    :quest (:completedProblems 0 :totalProblems 1 :completedLevels 0 :totalLevels 1
                            :title "Foundations"
                            :levels [(:id "start" :title "Arrays" :state "available"
                                      :problems [(:id 1 :slug "two-sum" :title "Two Sum"
                                                  :solved :false :manual :false)])]))))
    (unwind-protect
        (let ((on-path (leetcode-versed-test--make-executable bin-dir "leetcode-versed-core")))
          (save-window-excursion
            (leetcode-versed-test--with-core
              (let ((leetcode-versed-executable nil)
                    (exec-path (list empty-dir)))
                ;; 1. Opening dashboard with core missing shows actionable guidance.
                (leetcode-versed)
                (should-not launched)
                (with-current-buffer (window-buffer)
                  (should (derived-mode-p 'leetcode-versed-dashboard-mode))
                  (should (string-search leetcode-versed-version (buffer-string)))
                  (should (string-search "bin/leetcode-versed-core" (buffer-string)))
                  (should (string-search "press g" (buffer-string)))
                  ;; 2. Fix exec-path, then retry with g -> incompatible version still fails cleanly.
                  (setq exec-path (list bin-dir))
                  (call-interactively (key-binding (kbd "g")))
                  (should (= (length launched) 1))
                  (should (equal (caar launched) on-path))
                  (receive "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"version\":\"0.0.9\",\"profile\":\"local\"}}\n")
                  (should (= (length launched) 1))
                  (should-not leetcode-versed-rpc--process)
                  (should (string-search "Incompatible" (buffer-string)))
                  (should (string-search "0.0.9" (buffer-string)))
                  ;; 3. Retry again with g once the matching core is in place -> dashboard recovers.
                  (call-interactively (key-binding (kbd "g")))
                  (should (= (length launched) 2))
                  (receive (leetcode-versed-test--handshake 2))
                  (should (equal (plist-get (car sent) :method) "dashboard.get"))
                  (receive (concat (json-serialize (list :jsonrpc "2.0"
                                                         :id (plist-get (car sent) :id)
                                                         :result snapshot))
                                   "\n"))
                  (should (string-search "Two Sum" (buffer-string)))
                  (should-not (string-search "Incompatible" (buffer-string)))
                  (should-not (string-search "Cannot find" (buffer-string)))))))
          (leetcode-versed-quit))
      (dolist (buffer (buffer-list))
        (when (and (not (memq buffer before))
                   (string-prefix-p "*Versed " (buffer-name buffer)))
          (kill-buffer buffer)))
      (delete-directory empty-dir t)
      (delete-directory bin-dir t))))

(ert-deftest leetcode-versed-rpc-stop-survives-failing-disconnect-hook ()
  (leetcode-versed-test--with-core
    (request)
    (receive leetcode-versed-test--hello)
    (let* ((core leetcode-versed-rpc--process)
           notified
           (leetcode-versed-rpc-disconnected-hook
            (list (lambda (_) (error "Broken hook"))
                  (lambda (reason) (setq notified reason)))))
      (unwind-protect
          (progn
            (leetcode-versed-stop)
            (should (equal "Versed core stopped" notified))
            (should-not (process-live-p core))
            (should (equal failures (list notified))))
        (when (process-live-p core) (delete-process core))))))

(ert-deftest leetcode-versed-rpc-malformed-reply ()
  (leetcode-versed-test--with-core
    (request)
    (receive "not json\n")
    (should (equal failures '("Invalid response from Versed core")))
    (should-not leetcode-versed-rpc--process)))

(ert-deftest leetcode-versed-rpc-sandbox-requires-a-matching-core-policy ()
  (should (eq (default-value 'leetcode-versed-execution-mode) 'sandbox))
  (dolist (mode '("trusted-local" nil))
    (leetcode-versed-test--with-core
      (request)
      (should (member "--sandbox" (car launched)))
      (receive (string-replace "\"executionMode\":\"sandbox\","
                               (if mode "\"executionMode\":\"trusted-local\"," "")
                               leetcode-versed-test--hello))
      (should-not leetcode-versed-rpc--ready)
      (should-not leetcode-versed-rpc--process)
      (should (= (length sent) 1))
      (should (string-search "execution" (car failures))))))

(ert-deftest leetcode-versed-rpc-mode-change-needs-restart ()
  (let ((leetcode-versed-execution-mode 'sandbox))
    (leetcode-versed-test--with-core
      (request)
      (receive leetcode-versed-test--hello)
      (should leetcode-versed-rpc--ready)
      (setq leetcode-versed-execution-mode 'trusted-local)
      (request)
      (should (= (length sent) 2))
      (should (string-search "restart" (car failures))))))

(ert-deftest leetcode-versed-sandbox-build-is-explicit-and-separate-from-practice ()
  (let ((leetcode-versed-executable (expand-file-name invocation-name invocation-directory))
        (leetcode-versed-rpc--process nil)
        accepted launches)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) accepted))
              ((symbol-function 'make-process)
               (lambda (&rest args) (push (plist-get args :command) launches) 'build))
              ((symbol-function 'display-buffer) #'ignore))
      (unwind-protect
          (progn
            (leetcode-versed-build-sandbox)
            (should-not launches)
            (setq accepted t)
            (leetcode-versed-build-sandbox)
            (should (equal launches (list (list leetcode-versed-executable "--build-sandbox"))))
            (should-not leetcode-versed-rpc--process))
        (when (get-buffer "*Versed Sandbox Build*")
          (kill-buffer "*Versed Sandbox Build*"))))))

(ert-deftest leetcode-versed-rpc-invalid-mode-during-initialize-fails-the-queue ()
  (let ((leetcode-versed-execution-mode 'sandbox))
    (leetcode-versed-test--with-core
      (request)
      (request)
      (let ((initial leetcode-versed-rpc--process))
        (setq leetcode-versed-execution-mode 'invalid)
        (receive leetcode-versed-test--hello)
        (should-not (process-live-p initial))
        (should-not leetcode-versed-rpc--process)
        (should-not leetcode-versed-rpc--queue)
        (should-not leetcode-versed-rpc--ready)
        (should (= (length failures) 2))
        (should (string-search "execution" (car failures)))
        (should (= (length sent) 1))
        (setq leetcode-versed-execution-mode 'sandbox)
        (request)
        (should (= (length launched) 2))
        (receive (leetcode-versed-test--handshake (plist-get (car sent) :id)))
        (should leetcode-versed-rpc--ready)
        (should (equal (plist-get (car sent) :method) "problem.get"))
        (should (= (length failures) 2))))))

(provide 'leetcode-versed-rpc-tests)
;;; leetcode-versed-rpc-tests.el ends here
