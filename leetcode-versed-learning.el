;;; leetcode-versed-learning.el --- Offline learning lists and bookmarks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; User-curated offline Explore reading lists, manual reversible course
;; checkpoints and Discuss bookmarks.  Nothing is scraped or fetched, and
;; links open in a browser only on an explicit user command.

;;; Code:

(require 'json)
(require 'leetcode-versed)
(require 'seq)
(require 'subr-x)
(require 'text-property-search)

(defconst leetcode-versed-learning--kinds
  '(("explore" . "Explore reading list")
    ("checkpoint" . "Course checkpoints")
    ("discuss" . "Discuss bookmarks")))

(defconst leetcode-versed-learning--sections
  (append leetcode-versed-learning--kinds '(("problem" . "Linked problems")))
  "Library sections, including problem links saved as manual checkpoints.")

(defun leetcode-versed-learning--section (item)
  "Return the Library section of ITEM."
  (if (plist-get item :problemSlug) "problem" (plist-get item :kind)))

(defconst leetcode-versed-learning--sensitive-substrings
  '("token" "csrf" "xsrf" "session" "cookie" "secret" "password" "passwd"
    "apikey" "accesskey" "privatekey" "credential" "jwt" "bearer" "oauth"
    "authorization" "signature"))

(defconst leetcode-versed-learning--sensitive-tokens
  '("auth" "key" "pwd" "pass" "sig" "sid" "code"))

(defvar-local leetcode-versed-learning--data nil)
(defvar-local leetcode-versed-learning--error nil)
(defvar-local leetcode-versed-learning--kind 'all)
(defvar-local leetcode-versed-learning--query "")

(defvar leetcode-versed-learning-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (binding '(("n" . leetcode-versed-learning-next)
                       ("p" . leetcode-versed-learning-previous)
                       ("RET" . leetcode-versed-learning-set-resume)
                       ("r" . leetcode-versed-learning-jump-resume)
                       ("u" . leetcode-versed-learning-clear-resume)
                       ("a" . leetcode-versed-learning-add)
                       ("+" . leetcode-versed-track-problem)
                       ("e" . leetcode-versed-edit-linked-draft)
                       ("m" . leetcode-versed-learning-toggle-complete)
                       ("d" . leetcode-versed-learning-remove)
                       ("o" . leetcode-versed-learning-open-url)
                       ("w" . leetcode-versed-learning-open-url)
                       ("f" . leetcode-versed-learning-cycle-kind)
                       ("/" . leetcode-versed-learning-search)
                       ("c" . leetcode-versed-learning-clear-filters)
                       ("g" . leetcode-versed-learning)
                       ("D" . leetcode-versed-dashboard)
                       ("Q" . leetcode-versed-quests)
                       ("P" . leetcode-versed-problems)
                       ("q" . leetcode-versed-quit)))
      (define-key map (kbd (car binding)) (cdr binding)))
    map))

(define-derived-mode leetcode-versed-learning-mode special-mode "Versed Learning"
  "Browse offline Explore lists, course checkpoints and Discuss bookmarks."
  (hl-line-mode 1)
  (visual-line-mode 1))

(defun leetcode-versed-learning--unsafe-char-p (ch)
  "Return non-nil if CH is a control or invisible formatting character."
  (or (< ch #x20)
      (= ch #x7f)
      (<= #x80 ch #x9f)
      (= ch #x061c)
      (<= #x200b ch #x200f)
      (<= #x2028 ch #x202e)
      (<= #x2066 ch #x2069)
      (= ch #xfeff)))

(defun leetcode-versed-learning--clean-text (raw max-chars &optional allow-empty)
  "Validate RAW as bounded visible text up to MAX-CHARS, or return nil.
When ALLOW-EMPTY is non-nil, blank input returns the empty string."
  (when (and (stringp raw)
             (not (seq-some #'leetcode-versed-learning--unsafe-char-p raw)))
    (let ((trimmed (string-trim raw)))
      (cond ((string-empty-p trimmed) (when allow-empty ""))
            ((<= (length trimmed) max-chars) trimmed)))))

(defun leetcode-versed-learning--decode-percent (text)
  "Percent-decode TEXT as UTF-8 without unsafe characters, or return nil."
  (let ((i 0)
        (len (length text))
        (bytes nil)
        (valid t))
    (while (and valid (< i len))
      (let ((ch (aref text i)))
        (if (= ch ?%)
            (if (and (<= (+ i 3) len)
                     (let ((case-fold-search nil))
                       (string-match-p "\\`[0-9a-fA-F][0-9a-fA-F]\\'"
                                       (substring text (1+ i) (+ i 3)))))
                (progn
                  (push (string-to-number (substring text (1+ i) (+ i 3)) 16) bytes)
                  (setq i (+ i 3)))
              (setq valid nil))
          (push ch bytes)
          (setq i (1+ i)))))
    (when valid
      (condition-case nil
          (let ((decoded (decode-coding-string (apply #'unibyte-string (nreverse bytes))
                                               'utf-8 t)))
            (unless (seq-some #'leetcode-versed-learning--unsafe-char-p decoded)
              decoded))
        (error nil)))))

(defun leetcode-versed-learning--sensitive-key-p (key)
  "Return non-nil if query or fragment KEY looks like a credential or token."
  (let* ((lower (downcase key))
         (compact (replace-regexp-in-string "[^a-z0-9]" "" lower))
         (tokens (split-string lower "[^a-z0-9]+" t)))
    (or (seq-some (lambda (needle) (string-search needle compact))
                  leetcode-versed-learning--sensitive-substrings)
        (seq-some (lambda (tok) (member tok leetcode-versed-learning--sensitive-tokens))
                  tokens))))

(defun leetcode-versed-learning--secret-value-p (value)
  "Return non-nil if VALUE looks like a session cookie, bearer header or JWT."
  (let ((lower (downcase value))
        (case-fold-search nil))
    (or (string-search "leetcode_session" lower)
        (string-search "csrftoken" lower)
        (string-prefix-p "bearer " lower)
        (string-prefix-p "basic " lower)
        (string-match-p
         "\\`eyJ[A-Za-z0-9_-]\\{1,\\}\\.[A-Za-z0-9_-]\\{4,\\}\\.[A-Za-z0-9_-]\\{4,\\}\\'"
         value))))

(defun leetcode-versed-learning--valid-path-p (path)
  "Validate URL PATH has no empty or dot segments or encoded slashes."
  (and (string-prefix-p "/" path)
       (not (string-search "//" path))
       (let* ((trimmed (replace-regexp-in-string "\\`/\\|/\\'" "" path))
              (segments (if (string-empty-p trimmed) nil (split-string trimmed "/"))))
         (seq-every-p
          (lambda (seg)
            (let ((decoded (leetcode-versed-learning--decode-percent seg)))
              (and decoded
                   (not (string-empty-p decoded))
                   (not (member decoded '("." "..")))
                   (not (string-search "/" decoded))
                   (not (string-search "\\" decoded))
                   (not (leetcode-versed-learning--secret-value-p decoded)))))
          segments))))

(defun leetcode-versed-learning--valid-query-p (query)
  "Validate URL QUERY has no malformed or token-bearing parameters."
  (and (not (string-empty-p query))
       (seq-every-p
        (lambda (pair)
          (and (not (string-empty-p pair))
               (let* ((eq-pos (string-search "=" pair))
                      (raw-key (if eq-pos (substring pair 0 eq-pos) pair))
                      (raw-val (when eq-pos (substring pair (1+ eq-pos))))
                      (key (leetcode-versed-learning--decode-percent raw-key))
                      (val (when raw-val
                             (leetcode-versed-learning--decode-percent raw-val))))
                 (and key
                      (not (string-empty-p key))
                      (not (leetcode-versed-learning--sensitive-key-p key))
                      (or (null raw-val)
                          (and val (not (leetcode-versed-learning--secret-value-p val))))))))
        (split-string query "[&;]"))))

(defun leetcode-versed-learning--valid-fragment-p (fragment)
  "Validate URL FRAGMENT has no extra hashes, credentials or tokens."
  (and (not (string-empty-p fragment))
       (not (string-search "#" fragment))
       (let ((decoded (leetcode-versed-learning--decode-percent fragment)))
         (and decoded
              (not (leetcode-versed-learning--secret-value-p decoded))
              (seq-every-p
               (lambda (pair)
                 (let ((eq-pos (string-search "=" pair)))
                   (if (not eq-pos)
                       t
                     (let ((key (leetcode-versed-learning--decode-percent
                                 (substring pair 0 eq-pos)))
                           (val (leetcode-versed-learning--decode-percent
                                 (substring pair (1+ eq-pos)))))
                       (and key val
                            (not (leetcode-versed-learning--sensitive-key-p key))
                            (not (leetcode-versed-learning--secret-value-p val)))))))
               (split-string fragment "[&;]"))))))

(defun leetcode-versed-learning--valid-url-p (url)
  "Return non-nil when URL is a clean HTTPS leetcode.com or www.leetcode.com link."
  (let ((case-fold-search nil))
    (and (stringp url)
         (> (length url) 0)
         (<= (string-bytes url) 2048)
         (string-match-p "\\`[!-~]+\\'" url)
         (not (string-match-p "[\\\\\"'<>|{}`^@]" url))
         (or (string-prefix-p "https://leetcode.com/" url)
             (string-prefix-p "https://www.leetcode.com/" url))
         (let* ((rest (substring url (length "https://")))
                (slash (string-search "/" rest))
                (after-host (substring rest slash))
                (hash (string-search "#" after-host))
                (before-frag (if hash (substring after-host 0 hash) after-host))
                (fragment (when hash (substring after-host (1+ hash))))
                (qmark (string-search "?" before-frag))
                (path (if qmark (substring before-frag 0 qmark) before-frag))
                (query (when qmark (substring before-frag (1+ qmark)))))
           (and (leetcode-versed-learning--valid-path-p path)
                (or (null query) (leetcode-versed-learning--valid-query-p query))
                (or (null fragment) (leetcode-versed-learning--valid-fragment-p fragment)))))))

(defun leetcode-versed-learning--check-profile ()
  "Guard against acting on a learning list left open after switching profiles."
  (let ((profile (or (plist-get leetcode-versed-learning--data :profile)
                     leetcode-versed--view-profile)))
    (when (and profile (not (equal leetcode-versed-profile profile)))
      (user-error "Profile changed. Refresh with g"))))

(defun leetcode-versed-learning--item ()
  "Return the learning item at point or explain how to select one."
  (or (get-text-property (point) 'leetcode-versed-learning-item)
      (user-error "Select an item with n or p")))

(defun leetcode-versed-learning-next ()
  "Move to the next learning item."
  (interactive)
  (when-let* ((match (text-property-search-forward 'leetcode-versed-learning-id nil nil t)))
    (goto-char (prop-match-beginning match))))

(defun leetcode-versed-learning-previous ()
  "Move to the previous learning item."
  (interactive)
  (beginning-of-line)
  (text-property-search-backward 'leetcode-versed-learning-id nil nil t))

(defun leetcode-versed-learning--matches-p (item)
  "Return non-nil when ITEM matches the active local kind and text filters."
  (let ((case-fold-search t))
    (and (or (eq leetcode-versed-learning--kind 'all)
             (equal (leetcode-versed-learning--section item) leetcode-versed-learning--kind))
         (or (string-empty-p leetcode-versed-learning--query)
             (string-match-p
              (regexp-quote leetcode-versed-learning--query)
              (format "%s %s %s %s %s"
                      (or (plist-get item :title) "")
                      (or (plist-get item :collection) "")
                      (or (plist-get item :note) "")
                      (or (plist-get item :url) "")
                      (or (plist-get item :kind) "")))))))

(defun leetcode-versed-learning--insert-item (item resume-id)
  "Insert a selectable row for ITEM, highlighting it when it matches RESUME-ID."
  (let* ((start (point))
         (id (plist-get item :id))
         (done (eq t (plist-get item :completed)))
         (active (and resume-id (equal id resume-id)))
         (collection (or (plist-get item :collection) ""))
         (note (or (plist-get item :note) ""))
         (url (or (plist-get item :url) "")))
    (insert "    "
            (if done (propertize "[x]" 'face 'success) "[ ]")
            " "
            (propertize (plist-get item :title) 'face (if active 'bold 'default)))
    (unless (or (string-empty-p collection) (plist-get item :problemSlug))
      (insert (propertize (concat "  ·  " collection) 'face 'shadow)))
    (when (plist-get item :problemSlug)
      (insert (propertize "  ·  Manual only, no XP  ·  e Edit draft" 'face 'font-lock-type-face)))
    (when active
      (insert (propertize "  ·  Active" 'face 'font-lock-keyword-face)))
    (insert "\n")
    (unless (string-empty-p note)
      (insert "        " note "\n"))
    (insert "        " (propertize url 'face 'shadow) "\n")
    (add-text-properties start (point)
                         (list 'leetcode-versed-learning-id id
                               'leetcode-versed-learning-item item
                               'mouse-face 'highlight))))

(defun leetcode-versed-learning--render (&optional select-id)
  "Render the snapshot and select SELECT-ID, the prior row or the resume item."
  (let* ((inhibit-read-only t)
         (old-id (get-text-property (point) 'leetcode-versed-learning-id))
         (data leetcode-versed-learning--data)
         (items (append (plist-get data :items) nil))
         (resume (plist-get data :resume))
         (resume-id (and (consp resume) (plist-get resume :id)))
         (completed (seq-count (lambda (it) (eq t (plist-get it :completed))) items))
         (visible (seq-filter #'leetcode-versed-learning--matches-p items))
         (filter-label (if (eq leetcode-versed-learning--kind 'all)
                           "All"
                         (or (cdr (assoc leetcode-versed-learning--kind
                                         leetcode-versed-learning--sections))
                             leetcode-versed-learning--kind))))
    (erase-buffer)
    (when leetcode-versed-learning--error
      (insert (propertize
               (replace-regexp-in-string "^" "  " leetcode-versed-learning--error)
               'face 'error)
              "\n  Press g to retry or M-x leetcode-versed-restart.\n\n"))
    (when data
      (insert "  " (propertize "Learning & Community" 'face 'bold)
              "   ·   Offline reading & bookmarks   ·   "
              (or (plist-get data :profile) leetcode-versed-profile) "\n"
              (propertize
               (format "  %d items   ·   %d/%d completed   ·   Filter: %s%s\n"
                       (length items) completed (length items) filter-label
                       (if (string-empty-p leetcode-versed-learning--query) ""
                         (concat "  ·  " leetcode-versed-learning--query)))
               'face 'shadow))
      (insert "\n  " (propertize "Resume" 'face 'bold) "\n")
      (if (consp resume)
          (insert "    "
                  (if (eq t (plist-get resume :completed))
                      (propertize "[x]" 'face 'success)
                    "[ ]")
                  " " (propertize (plist-get resume :title) 'face 'bold)
                  (propertize (format "  ·  %s" (capitalize (leetcode-versed-learning--section resume)))
                              'face 'shadow)
                  (if (or (plist-get resume :problemSlug)
                          (string-empty-p (or (plist-get resume :collection) "")))
                      ""
                    (propertize (concat "  ·  " (plist-get resume :collection)) 'face 'shadow))
                  "\n        "
                  (propertize (plist-get resume :url) 'face 'shadow)
                  "\n")
        (insert (propertize
                 "    No active checkpoint yet. Press a to add an item, then RET to set resume.\n"
                 'face 'shadow)))
      (cond
       ((null items)
        (insert "\n  No saved learning items yet.\n"
                "  Press a to add an Explore reading item, course checkpoint or Discuss bookmark.\n"))
       ((null visible)
        (insert "\n  No items match the active filters. Press c to clear filters.\n"))
       (t
        (dolist (spec leetcode-versed-learning--sections)
          (let* ((kind (car spec))
                 (heading (cdr spec))
                 (group (seq-filter (lambda (it) (equal (leetcode-versed-learning--section it) kind))
                                    visible)))
            (when group
              (let ((done (seq-count (lambda (it) (eq t (plist-get it :completed))) group)))
                (insert "\n  " (propertize heading 'face 'bold)
                        (propertize (format "   %d/%d" done (length group)) 'face 'shadow)
                        "\n"))
              (dolist (item group)
                (leetcode-versed-learning--insert-item item resume-id))))))))
    (insert (propertize
             (concat "\n  Links never load automatically. Press w to open the selected page in a browser.\n"
                     "  n/p Move   RET Set resume   r Jump to resume   u Clear resume\n"
                     "  + Track problem   a Add bookmark   m Mark/undo   d Remove   w Open link\n"
                     "  f Filter kind   / Search   c Clear filters   g Refresh\n"
                     "  D Dashboard   Q Quests   P Problems   q Quit\n")
             'face 'shadow))
    (goto-char (point-min))
    (let ((target (or select-id old-id resume-id)))
      (if-let* ((row (and target
                          (text-property-search-forward
                           'leetcode-versed-learning-id target #'equal t))))
          (goto-char (prop-match-beginning row))
        (goto-char (point-min))
        (leetcode-versed-learning-next)))
    (set-buffer-modified-p nil)))

(defun leetcode-versed-learning--show (data &optional error-text)
  "Display DATA or ERROR-TEXT in this frame's learning buffer."
  (let ((buffer (leetcode-versed--frame-buffer 'leetcode-versed-learning "*Versed Learning*")))
    (leetcode-versed--list-window buffer #'leetcode-versed-learning-mode)
    (when (or (plist-get data :trackedId)
              (not (equal (plist-get leetcode-versed-learning--data :profile)
                          leetcode-versed-profile)))
      (setq leetcode-versed-learning--data nil
            leetcode-versed-learning--kind 'all
            leetcode-versed-learning--query ""))
    (when data (setq leetcode-versed-learning--data data))
    (setq leetcode-versed-learning--error error-text)
    (leetcode-versed-learning--render (plist-get data :trackedId))))

(defun leetcode-versed-learning--update (params)
  "Send a learning.update request with PARAMS and redraw the learning view."
  (leetcode-versed--navigate
   "learning.update" params
   (lambda (data) (leetcode-versed-learning--show data nil))
   (lambda (reason) (leetcode-versed-learning--show nil reason))))

;;;###autoload
(defun leetcode-versed-learning ()
  "Open or refresh offline reading lists, checkpoints and Discuss bookmarks."
  (interactive)
  (leetcode-versed--navigate
   "learning.get" nil
   (lambda (data) (leetcode-versed-learning--show data nil))
   (lambda (reason) (leetcode-versed-learning--show nil reason))))

(defun leetcode-versed-learning--problem-slug (url)
  "Return the slug in a validated direct LeetCode problem URL or nil."
  (let ((case-fold-search nil))
    (when (and (leetcode-versed-learning--valid-url-p url)
               (string-match
                (concat "\\`https://\\(?:www\\.\\)?leetcode\\.com/problems/"
                        "\\([a-z0-9]+\\(?:-[a-z0-9]+\\)*\\)"
                        "\\(?:/description\\)?/?\\(?:[?#].*\\)?\\'")
                url))
      (let ((slug (match-string 1 url)))
        (and (<= (length slug) 140) (string-match-p "[a-z]" slug) slug)))))

(defconst leetcode-versed-learning--draft-languages
  (append leetcode-versed--languages '(("sql" "SQL" "sql")))
  "Editing choices for linked problems. These have no local judge.")

(defun leetcode-versed-learning--no-judge ()
  "Explain how to test code for a linked problem."
  (interactive)
  (user-error "No local tests for linked problems. C-c C-y copies code and C-c C-w opens LeetCode"))

(defun leetcode-versed-learning--back ()
  "Return to this draft's Library without closing the draft."
  (interactive)
  (leetcode-versed--linked-slug)
  (let ((library (plist-get leetcode-versed--linked-draft :library)))
    (if (and (buffer-live-p library)
             (with-current-buffer library
               (equal leetcode-versed-profile (plist-get leetcode-versed-learning--data :profile))))
        (switch-to-buffer library)
      (leetcode-versed-learning))))

(define-minor-mode leetcode-versed-linked-mode
  "Edit a local draft for manual pasting into a linked problem."
  :lighter " Versed link" :group 'leetcode-versed
  :keymap (let ((map (make-sparse-keymap)))
            (define-key map (kbd "C-c C-y") #'leetcode-versed-copy-solution)
            (define-key map (kbd "C-c C-w") #'leetcode-versed-open-on-site)
            (define-key map (kbd "C-c C-l") #'leetcode-versed-edit-linked-draft)
            (define-key map (kbd "C-c C-q") #'leetcode-versed-learning--back)
            (define-key map (kbd "C-c C-t") #'leetcode-versed-learning--no-judge)
            (define-key map (kbd "C-c C-s") #'leetcode-versed-learning--no-judge)
            map))

(defun leetcode-versed-learning--selected-problem ()
  "Return the verified slug of the selected Library problem."
  (leetcode-versed-learning--check-profile)
  (let* ((item (leetcode-versed-learning--item))
         (slug (leetcode-versed-learning--problem-slug (plist-get item :url))))
    (unless (and (derived-mode-p 'leetcode-versed-learning-mode)
                 slug (equal slug (plist-get item :problemSlug)))
      (user-error "Select a linked problem or add one with +"))
    slug))

;;;###autoload
(defun leetcode-versed-edit-linked-draft (&optional language)
  "Edit the selected linked problem in LANGUAGE, without downloading any code.
Start empty, write or paste the site's starter and save with C-x C-s.
C-c C-y copies the full draft.  Only the website can judge this problem."
  (interactive)
  (let* ((profile leetcode-versed-profile)
         (linked (leetcode-versed--linked-slug))
         (slug (or linked (leetcode-versed-learning--selected-problem)))
         (library (if linked (plist-get leetcode-versed--linked-draft :library)
                    (current-buffer)))
         (language (or language (completing-read "Draft language: "
                                                  leetcode-versed-learning--draft-languages
                                                  nil t nil nil leetcode-versed-language)))
         (info (assoc language leetcode-versed-learning--draft-languages)))
    (unless (and info (equal profile leetcode-versed-profile)
                 (equal slug (or (leetcode-versed--linked-slug)
                                 (leetcode-versed-learning--selected-problem))))
      (user-error "Choose a valid draft language from the current Library"))
    (let* ((base (leetcode-versed--solution-file profile slug (nth 2 info)))
           ;; Avoid collisions if a linked exercise later joins the bundled catalog.
           (file (and base (expand-file-name (concat "linked." (file-name-nondirectory base))
                                            (file-name-directory base))))
           (name (format "*Versed linked %s · %s · %s*" profile slug language)))
      (when (and file (or (file-symlink-p file)
                          (file-symlink-p (directory-file-name (file-name-directory file)))))
        (user-error "Refusing a symlink in the linked draft path"))
      (let ((buffer (leetcode-versed--visit-draft name "" language file)))
        (with-current-buffer buffer
          (when (or leetcode-versed--draft-owner
                    (and (not file) buffer-file-name))
            (user-error "This buffer already belongs to a different draft"))
          (setq-local leetcode-versed--linked-draft
                      (list :profile profile :slug slug :language language
                            :library library :buffer buffer :file buffer-file-name))
          (leetcode-versed-linked-mode 1)
          (setq-local header-line-format
                      (format "  Linked · %s · %s   C-c C-y copy   C-c C-w site   C-c C-l language   C-c C-q Library"
                              slug (cadr info))))
        (switch-to-buffer buffer)))))

;;;###autoload
(defun leetcode-versed-track-problem (reference)
  "Save a problem link or slug REFERENCE for manual tracking in the Library.
For problems outside the offline catalog.  Press e to edit a draft, m to mark
or undo completion and w to open the link.  No code runs and no XP is awarded."
  (interactive (list (read-string "Track LeetCode problem link or slug: " nil t)))
  (leetcode-versed-learning--check-profile)
  (let* ((case-fold-search nil)
         (clean (and (stringp reference) (string-trim reference)))
         (url (if (and clean (string-match-p "\\`[a-z0-9-]+\\'" clean))
                  (concat "https://leetcode.com/problems/" clean "/")
                clean)))
    (unless (leetcode-versed-learning--problem-slug url)
      (user-error "Use a direct LeetCode problem link or slug without private parameters"))
    (leetcode-versed-learning--update (list :action "track" :url url))))

(defun leetcode-versed-learning-add (kind title url &optional collection note)
  "Add an offline learning item of KIND with TITLE, URL, COLLECTION and NOTE."
  (interactive
   (let* ((kind (completing-read "Kind: " (mapcar #'car leetcode-versed-learning--kinds) nil t))
          (title (read-string "Title: "))
          (url (read-string "LeetCode HTTPS URL: " nil t))
          (collection (read-string "Course or section (optional): "))
          (note (read-string "Short offline note (optional): ")))
     (list kind title url collection note)))
  (leetcode-versed-learning--check-profile)
  (unless (assoc kind leetcode-versed-learning--kinds)
    (user-error "Choose explore, checkpoint or discuss"))
  (let ((clean-title (leetcode-versed-learning--clean-text title 160))
        (clean-url (and (stringp url) (string-trim url)))
        (clean-collection (leetcode-versed-learning--clean-text (or collection "") 128 t))
        (clean-note (leetcode-versed-learning--clean-text (or note "") 512 t)))
    (unless clean-title
      (user-error "Title must be 1-160 visible characters without control characters"))
    (unless (leetcode-versed-learning--valid-url-p clean-url)
      (user-error "Use a clean https://leetcode.com or https://www.leetcode.com URL without credentials or tokens"))
    (unless clean-collection
      (user-error "Collection must be up to 128 visible characters without control characters"))
    (unless clean-note
      (user-error "Note must be up to 512 visible characters without control characters"))
    (let ((params (list :action "add" :kind kind :title clean-title :url clean-url)))
      (unless (string-empty-p clean-collection)
        (setq params (append params (list :collection clean-collection))))
      (unless (string-empty-p clean-note)
        (setq params (append params (list :note clean-note))))
      (leetcode-versed-learning--update params))))

(defun leetcode-versed-learning-toggle-complete ()
  "Toggle manual reversible completion on the selected learning item."
  (interactive)
  (leetcode-versed-learning--check-profile)
  (let* ((item (leetcode-versed-learning--item))
         (done (eq t (plist-get item :completed))))
    (leetcode-versed-learning--update
     (list :action "mark"
           :id (plist-get item :id)
           :completed (if done json-false t)))))

(defun leetcode-versed-learning-set-resume ()
  "Record the selected learning item as the offline resume checkpoint.
Never fetches remote content or opens a browser."
  (interactive)
  (leetcode-versed-learning--check-profile)
  (let ((item (leetcode-versed-learning--item)))
    (leetcode-versed-learning--update
     (list :action "resume" :id (plist-get item :id)))))

(defun leetcode-versed-learning-clear-resume ()
  "Clear the active offline resume checkpoint for this profile."
  (interactive)
  (leetcode-versed-learning--check-profile)
  (leetcode-versed-learning--update (list :action "resume" :id json-null)))

(defun leetcode-versed-learning-jump-resume ()
  "Move point to the active resumed learning item."
  (interactive)
  (let* ((resume (plist-get leetcode-versed-learning--data :resume))
         (resume-id (and (consp resume) (plist-get resume :id))))
    (unless resume-id
      (user-error "No active resume checkpoint. Select an item and press RET"))
    (let ((pos (save-excursion
                 (goto-char (point-min))
                 (when-let* ((match (text-property-search-forward
                                     'leetcode-versed-learning-id resume-id #'equal t)))
                   (prop-match-beginning match)))))
      (unless pos
        (user-error "Resumed item is hidden by active filters. Press c to clear"))
      (goto-char pos))))

(defun leetcode-versed-learning-remove ()
  "Remove the selected learning item after confirmation."
  (interactive)
  (leetcode-versed-learning--check-profile)
  (let ((item (leetcode-versed-learning--item)))
    (when (y-or-n-p (format "Remove %s? " (plist-get item :title)))
      (leetcode-versed-learning--update
       (list :action "remove" :id (plist-get item :id))))))

(defun leetcode-versed-learning-open-url ()
  "Explicitly open the selected item's validated LeetCode link in a browser."
  (interactive)
  (leetcode-versed-learning--check-profile)
  (let ((url (plist-get (leetcode-versed-learning--item) :url)))
    (unless (leetcode-versed-learning--valid-url-p url)
      (user-error "Refusing to open invalid or untrusted LeetCode link"))
    (browse-url url)))

(defun leetcode-versed-learning-cycle-kind ()
  "Cycle the local filter through Library sections."
  (interactive)
  (setq leetcode-versed-learning--kind
        (let ((kinds (mapcar #'car leetcode-versed-learning--sections)))
          (if (eq leetcode-versed-learning--kind 'all)
              (car kinds)
            (or (cadr (member leetcode-versed-learning--kind kinds)) 'all))))
  (leetcode-versed-learning--render))

(defun leetcode-versed-learning-search (query)
  "Filter displayed learning items locally by literal QUERY."
  (interactive (list (read-string "Filter learning items: " leetcode-versed-learning--query)))
  (setq leetcode-versed-learning--query (string-trim query))
  (leetcode-versed-learning--render))

(defun leetcode-versed-learning-clear-filters ()
  "Clear local kind and search filters."
  (interactive)
  (setq leetcode-versed-learning--kind 'all
        leetcode-versed-learning--query "")
  (leetcode-versed-learning--render))

(provide 'leetcode-versed-learning)
;;; leetcode-versed-learning.el ends here
