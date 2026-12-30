;;; leetcode-versed-collections.el --- Offline lists, favorites and study plans -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keyboard-driven offline collections view covering per-profile Favorites,
;; named My Lists, local study plans and unofficial locally curated company
;; practice sets.  All state changes flow through the local core.

;;; Code:

(require 'leetcode-versed)
(require 'seq)
(require 'subr-x)
(require 'text-property-search)

(defvar-local leetcode-versed-collections--data nil)
(defvar-local leetcode-versed-collections--error nil)
(defvar-local leetcode-versed-collections--pending nil)
(defvar-local leetcode-versed-collections--applied-seq 0)
(defvar leetcode-versed-collections--seq 0)

(defun leetcode-versed-collections--next-seq ()
  "Return the next monotonic collections snapshot sequence number."
  (setq leetcode-versed-collections--seq (1+ leetcode-versed-collections--seq)))

(defvar leetcode-versed-collections-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (binding '(("n" . leetcode-versed-collections-next)
                       ("p" . leetcode-versed-collections-previous)
                       ("RET" . leetcode-versed-collections-open)
                       ("f" . leetcode-versed-toggle-favorite)
                       ("c" . leetcode-versed-collections-create-list)
                       ("r" . leetcode-versed-collections-rename-list)
                       ("x" . leetcode-versed-collections-delete-list)
                       ("a" . leetcode-versed-collections-add-problem)
                       ("d" . leetcode-versed-collections-remove-problem)
                       ("g" . leetcode-versed-collections-refresh)
                       ("D" . leetcode-versed-dashboard)
                       ("P" . leetcode-versed-problems)
                       ("Q" . leetcode-versed-quests)
                       ("q" . leetcode-versed-quit)))
      (define-key map (kbd (car binding)) (cdr binding)))
    map))

(define-derived-mode leetcode-versed-collections-mode special-mode "Versed Collections"
  "Browse Favorites, My Lists, local study plans and unofficial practice sets."
  (hl-line-mode 1)
  (visual-line-mode 1))

(defun leetcode-versed-collections--check-profile ()
  "Guard against acting on a collections buffer from another profile."
  (when (and leetcode-versed-collections--data
             (not (equal leetcode-versed-profile
                         (plist-get leetcode-versed-collections--data :profile))))
    (user-error "Profile changed.  Refresh collections with g")))

(defun leetcode-versed-collections-next ()
  "Move to the next selectable collection or problem row."
  (interactive)
  (when-let* ((match (text-property-search-forward 'versed-row-id nil nil t)))
    (goto-char (prop-match-beginning match))))

(defun leetcode-versed-collections-previous ()
  "Move to the previous selectable collection or problem row."
  (interactive)
  (beginning-of-line)
  (text-property-search-backward 'versed-row-id nil nil t))

(defun leetcode-versed-collections--all ()
  "Return the sequence of collections in the cached snapshot."
  (plist-get leetcode-versed-collections--data :collections))

(defun leetcode-versed-collections--by-kind (kind)
  "Return cached collections matching KIND."
  (seq-filter (lambda (col) (equal (plist-get col :kind) kind))
              (leetcode-versed-collections--all)))

(defun leetcode-versed-collections--favorite-slugs (data)
  "Return a list of favorited problem slugs from DATA."
  (let ((favs (seq-find (lambda (col) (equal (plist-get col :kind) "favorites"))
                        (plist-get data :collections))))
    (seq-map (lambda (problem) (plist-get problem :slug))
             (plist-get favs :problems))))

(defun leetcode-versed-collections--known-problems ()
  "Return sorted (LABEL . SLUG) pairs for every problem in the snapshot."
  (let (seen items)
    (seq-doseq (col (leetcode-versed-collections--all))
      (seq-doseq (problem (plist-get col :problems))
        (let ((slug (plist-get problem :slug)))
          (unless (member slug seen)
            (push slug seen)
            (push problem items)))))
    (setq items (sort items (lambda (a b) (< (plist-get a :id) (plist-get b :id)))))
    (mapcar (lambda (problem)
              (cons (format "%d. %s (%s)"
                            (plist-get problem :id)
                            (plist-get problem :title)
                            (plist-get problem :slug))
                    (plist-get problem :slug)))
            items)))

(defun leetcode-versed-collections--find-list (id)
  "Return the cached user list matching ID, or nil."
  (seq-find (lambda (col)
              (and (equal (plist-get col :kind) "list")
                   (equal (plist-get col :id) id)))
            (leetcode-versed-collections--all)))

(defun leetcode-versed-collections--choose-list (prompt)
  "Return the user list at point or select one via `completing-read' with PROMPT."
  (let ((at-point (get-text-property (point) 'versed-collection)))
    (if (equal (plist-get at-point :kind) "list")
        at-point
      (let ((lists (leetcode-versed-collections--by-kind "list")))
        (unless lists
          (user-error "No lists yet.  Press c to create a list"))
        (let* ((choices (mapcar (lambda (col) (cons (plist-get col :title) col))
                                lists))
               (picked (completing-read prompt choices nil t)))
          (cdr (assoc picked choices)))))))

(defun leetcode-versed-collections--insert-row (props &rest content)
  "Insert a selectable row with text PROPS and CONTENT."
  (let ((start (point)))
    (apply #'insert content)
    (insert "\n")
    (add-text-properties start (point) (append props '(mouse-face highlight)))))

(defun leetcode-versed-collections--insert-collection (col fav-slugs indent)
  "Insert COL and its problems at INDENT, marking FAV-SLUGS outside Favorites."
  (let* ((id (plist-get col :id))
         (kind (plist-get col :kind))
         (problems (plist-get col :problems))
         (show-star (not (equal kind "favorites"))))
    (leetcode-versed-collections--insert-row
     (list 'versed-row-id (list 'collection id)
           'versed-collection col)
     indent (propertize (plist-get col :title) 'face 'bold)
     (propertize (format "   (%d/%d solved)"
                         (plist-get col :solved)
                         (plist-get col :total))
                 'face 'shadow))
    (if (seq-empty-p problems)
        (insert indent "  "
                (propertize
                 (cond ((equal kind "favorites")
                        "No favorites yet — press f on a problem to add one.")
                       ((equal kind "list")
                        "Empty list — press a to add a problem.")
                       (t "No problems in this set."))
                 'face 'shadow)
                "\n")
      (seq-doseq (problem problems)
        (let* ((slug (plist-get problem :slug))
               (solved (eq (plist-get problem :solved) t))
               (manual (eq (plist-get problem :manual) t))
               (fav (and show-star (member slug fav-slugs))))
          (leetcode-versed-collections--insert-row
           (list 'versed-row-id (list 'problem id slug)
                 'versed-collection col
                 'versed-problem problem)
           indent "  "
           (cond (solved (propertize "[x]" 'face 'success))
                 (manual (propertize "[m]" 'face 'font-lock-type-face))
                 (t "[ ]"))
           (format " %4d  %s" (plist-get problem :id) (plist-get problem :title))
           (if manual (propertize "  ·  Manual" 'face 'font-lock-type-face) "")
           (if fav (propertize "  *" 'face 'warning) "")))))))

(defun leetcode-versed-collections--render ()
  "Redraw `*Versed Collections*' from cached data, preserving selection."
  (let* ((inhibit-read-only t)
         (row-id (get-text-property (point) 'versed-row-id))
         (fallback-id (when (eq (car-safe row-id) 'problem)
                        (list 'collection (nth 1 row-id))))
         (offset (- (point) (line-beginning-position)))
         (window (if (eq (window-buffer) (current-buffer))
                     (selected-window)
                   (get-buffer-window (current-buffer) t)))
         (start (and window (window-start window)))
         (data leetcode-versed-collections--data))
    (erase-buffer)
    (when leetcode-versed-collections--error
      (insert (propertize
               (replace-regexp-in-string "^" "  " leetcode-versed-collections--error)
               'face 'error)
              "\n")
      (unless (let ((case-fold-search t))
                (string-match-p "press g\\b" leetcode-versed-collections--error))
        (insert "  Press g to retry or M-x leetcode-versed-restart.\n"))
      (insert "\n"))
    (when data
      (let* ((fav-slugs (leetcode-versed-collections--favorite-slugs data))
             (favorites (leetcode-versed-collections--by-kind "favorites"))
             (lists (leetcode-versed-collections--by-kind "list"))
             (studies (leetcode-versed-collections--by-kind "study"))
             (companies (leetcode-versed-collections--by-kind "company")))
        (insert "  " (propertize "Collections" 'face 'bold) "   ·   Offline practice\n"
                (propertize (format "  %s   ·   [x] accepted   [m] manual   * favorite\n"
                                    (plist-get data :profile))
                            'face 'shadow))
        (insert "\n")
        (dolist (fav favorites)
          (leetcode-versed-collections--insert-collection fav fav-slugs "  "))
        (insert "\n  " (propertize "My Lists" 'face 'bold) "\n")
        (if lists
            (dolist (col lists)
              (leetcode-versed-collections--insert-collection col fav-slugs "    "))
          (insert "    "
                  (propertize "No lists yet.  Press c to create one." 'face 'shadow)
                  "\n"))
        (insert "\n  " (propertize "Study Plans (Local)" 'face 'bold) "\n")
        (dolist (col studies)
          (leetcode-versed-collections--insert-collection col fav-slugs "    "))
        (insert "\n  " (propertize "Company Practice Sets (Unofficial)" 'face 'bold) "\n"
                "  " (propertize "Locally curated sets — not official LeetCode tags."
                                 'face 'shadow)
                "\n")
        (dolist (col companies)
          (leetcode-versed-collections--insert-collection col fav-slugs "    "))))
    (insert (propertize
             (concat "\n  n/p Move  RET Open  f Favorite  g Refresh  q Quit\n"
                     "  Lists: c Create  r Rename  x Delete  a Add  d Remove\n"
                     "  Views: D Home  P Problems  Q Quests\n")
             'face 'shadow))
    (goto-char (point-min))
    (if-let* ((match (or (and row-id
                              (text-property-search-forward 'versed-row-id row-id #'equal t))
                         (and fallback-id
                              (progn (goto-char (point-min))
                                     (text-property-search-forward
                                      'versed-row-id fallback-id #'equal t))))))
        (progn
          (goto-char (prop-match-beginning match))
          (forward-char (min offset (- (line-end-position) (point))))
          (when (and start (<= start (point))) (set-window-start window start t)))
      (goto-char (point-min))
      (leetcode-versed-collections-next))
    (set-buffer-modified-p nil)))

(defun leetcode-versed-collections--redraw ()
  "Render at the displayed window point and width without changing focus."
  (cond
   ((eq (window-buffer) (current-buffer))
    (leetcode-versed-collections--render))
   ((when-let* ((window (get-buffer-window (current-buffer) t)))
      (with-selected-window window (leetcode-versed-collections--render))
      t))
   (t
    (leetcode-versed-collections--render))))

(defun leetcode-versed-collections--clear-pending ()
  "Cancel any in-flight background refresh for this frame's collections view."
  (when-let* ((buffer (frame-parameter nil 'leetcode-versed-collections)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq leetcode-versed-collections--pending nil))))
  (when (derived-mode-p 'leetcode-versed-collections-mode)
    (setq leetcode-versed-collections--pending nil)))

(defun leetcode-versed-collections--show (data &optional error-text)
  "Display `*Versed Collections*' with fresh DATA or ERROR-TEXT."
  (let ((buffer (leetcode-versed--frame-buffer 'leetcode-versed-collections
                                               "*Versed Collections*")))
    (leetcode-versed--list-window buffer #'leetcode-versed-collections-mode)
    (setq leetcode-versed-collections--pending nil)
    (unless (equal (plist-get leetcode-versed-collections--data :profile)
                   leetcode-versed-profile)
      (setq leetcode-versed-collections--data nil))
    (when data
      (setq leetcode-versed-collections--data data
            leetcode-versed-collections--applied-seq
            (leetcode-versed-collections--next-seq)))
    (setq leetcode-versed-collections--error error-text)
    (leetcode-versed-collections--render)))

(defun leetcode-versed-collections--update (params)
  "Send `collections.update' with PARAMS and re-render the collections view."
  (leetcode-versed-collections--clear-pending)
  (leetcode-versed--navigate
   "collections.update" params
   (lambda (snapshot) (leetcode-versed-collections--show snapshot nil))))

(defun leetcode-versed-collections-open ()
  "Open the problem at point, or step into a collection's first problem."
  (interactive)
  (leetcode-versed-collections--check-profile)
  (let ((problem (get-text-property (point) 'versed-problem))
        (col (get-text-property (point) 'versed-collection)))
    (cond
     (problem
      (leetcode-versed--open-entry problem))
     (col
      (if (> (length (plist-get col :problems)) 0)
          (leetcode-versed-collections-next)
        (if (equal (plist-get col :kind) "list")
            (user-error "Empty list.  Press a to add a problem")
          (user-error "No favorites yet.  Press f on a problem to add one"))))
     (t (user-error "Choose a row with n or p")))))

(defun leetcode-versed-collections-refresh ()
  "Refresh collections for the current profile."
  (interactive)
  (leetcode-versed-collections--clear-pending)
  (leetcode-versed--navigate
   "collections.get" nil
   (lambda (data) (leetcode-versed-collections--show data nil))
   (lambda (error-text) (leetcode-versed-collections--show nil error-text))))

(defun leetcode-versed-collections-create-list (title)
  "Create a new per-profile My List named TITLE."
  (interactive (list (read-string "New list title: ")))
  (leetcode-versed-collections--check-profile)
  (let ((trimmed (string-trim (format "%s" title))))
    (when (string-empty-p trimmed)
      (user-error "Enter a non-empty list title"))
    (leetcode-versed-collections--update
     (list :action "create_list" :title trimmed))))

(defun leetcode-versed-collections-rename-list (&optional id title)
  "Rename a My List identified by ID (or at point) to TITLE."
  (interactive)
  (leetcode-versed-collections--check-profile)
  (let* ((col (if id
                  (or (leetcode-versed-collections--find-list id)
                      (list :id id :title id :kind "list"))
                (leetcode-versed-collections--choose-list "Rename list: ")))
         (target-id (plist-get col :id))
         (current (or (plist-get col :title) ""))
         (raw (or title (read-string (format "Rename '%s' to: " current) current)))
         (trimmed (string-trim (format "%s" raw))))
    (when (string-empty-p trimmed)
      (user-error "Enter a non-empty list title"))
    (leetcode-versed-collections--update
     (list :action "rename_list" :id target-id :title trimmed))))

(defun leetcode-versed-collections-delete-list (&optional id)
  "Delete a My List identified by ID (or at point) after confirmation."
  (interactive)
  (leetcode-versed-collections--check-profile)
  (let* ((col (if id
                  (or (leetcode-versed-collections--find-list id)
                      (list :id id :title id :kind "list"))
                (leetcode-versed-collections--choose-list "Delete list: ")))
         (target-id (plist-get col :id))
         (title (or (plist-get col :title) target-id)))
    (when (y-or-n-p (format "Delete list '%s'? " title))
      (leetcode-versed-collections--update
       (list :action "delete_list" :id target-id)))))

(defun leetcode-versed-collections-add-problem (&optional id slug)
  "Add problem SLUG to My List ID using `completing-read'."
  (interactive)
  (leetcode-versed-collections--check-profile)
  (let* ((col (if id
                  (or (leetcode-versed-collections--find-list id)
                      (list :id id :title id :kind "list"))
                (leetcode-versed-collections--choose-list "Add problem to list: ")))
         (target-id (plist-get col :id))
         (title (or (plist-get col :title) target-id))
         (target-slug
          (or slug
              (let ((choices (leetcode-versed-collections--known-problems)))
                (unless choices
                  (user-error "No problems loaded.  Refresh collections with g"))
                (cdr (assoc (completing-read (format "Add problem to %s: " title)
                                             choices nil t)
                            choices))))))
    (when (or (not (stringp target-slug)) (string-empty-p (string-trim target-slug)))
      (user-error "Choose a problem to add"))
    (leetcode-versed-collections--update
     (list :action "add_problem" :id target-id :slug (string-trim target-slug)))))

(defun leetcode-versed-collections-remove-problem (&optional id slug)
  "Remove problem SLUG from My List ID (or the problem at point)."
  (interactive)
  (leetcode-versed-collections--check-profile)
  (let* ((at-col (get-text-property (point) 'versed-collection))
         (at-prob (get-text-property (point) 'versed-problem)))
    (when (and (null id) at-col (not (equal (plist-get at-col :kind) "list")))
      (if (equal (plist-get at-col :kind) "favorites")
          (user-error "Use f to toggle a favorite")
        (user-error "Built-in collections cannot be modified")))
    (let* ((col (if id
                    (or (leetcode-versed-collections--find-list id)
                        (list :id id :title id :kind "list"))
                  (leetcode-versed-collections--choose-list "Remove problem from list: ")))
           (target-id (plist-get col :id))
           (title (or (plist-get col :title) target-id))
           (target-slug
            (or slug
                (and (equal (plist-get at-col :id) target-id)
                     (plist-get at-prob :slug))
                (let* ((probs (plist-get col :problems))
                       (choices (seq-map (lambda (p)
                                           (cons (format "%d. %s (%s)"
                                                         (plist-get p :id)
                                                         (plist-get p :title)
                                                         (plist-get p :slug))
                                                 (plist-get p :slug)))
                                         probs)))
                  (when (seq-empty-p choices)
                    (user-error "List '%s' is empty" title))
                  (cdr (assoc (completing-read (format "Remove from %s: " title)
                                               choices nil t)
                              choices))))))
      (when (or (not (stringp target-slug)) (string-empty-p (string-trim target-slug)))
        (user-error "Choose a problem to remove"))
      (leetcode-versed-collections--update
       (list :action "remove_problem" :id target-id :slug (string-trim target-slug))))))

(defun leetcode-versed-collections--slug-at-point ()
  "Return the exact problem slug at point or in the active workspace, if any."
  (or (plist-get (get-text-property (point) 'versed-problem) :slug)
      (let ((action (get-text-property (point) 'versed-action)))
        (and (consp action) (plist-get action :slug)))
      (plist-get (get-text-property (point) 'leetcode-versed-problem) :slug)
      (let ((review-slug (get-text-property (point) 'versed-review-slug)))
        (and (stringp review-slug) (not (string-empty-p review-slug)) review-slug))
      (when (memq (current-buffer) (frame-parameter nil 'leetcode-versed-panes))
        (let ((profile (frame-parameter nil 'leetcode-versed-profile)))
          (when (and profile (not (equal profile leetcode-versed-profile)))
            (user-error "Profile changed.  Reopen this exercise first")))
        (frame-parameter nil 'leetcode-versed-slug))))

(defun leetcode-versed-collections--read-slug ()
  "Prompt for an exact problem slug using `completing-read' when available."
  (let ((choices (leetcode-versed-collections--known-problems)))
    (if choices
        (cdr (assoc (completing-read "Toggle favorite problem: " choices nil t) choices))
      (string-trim (read-string "Problem slug: ")))))

(defun leetcode-versed-collections--profile-matches-p (profile &optional allow-empty)
  "Return non-nil when the current collections buffer belongs to PROFILE.
When ALLOW-EMPTY is non-nil, accept an empty view whose view profile matches."
  (let ((data-profile (plist-get leetcode-versed-collections--data :profile)))
    (and (derived-mode-p 'leetcode-versed-collections-mode)
         (or (equal profile data-profile)
             (and allow-empty (null data-profile)
                  (equal profile leetcode-versed--view-profile)))
         (or (null leetcode-versed--view-profile)
             (equal profile leetcode-versed--view-profile)))))

(defun leetcode-versed-collections--visible-buffers (profile &optional allow-empty)
  "Return visible collections buffers matching PROFILE across all frames.
When ALLOW-EMPTY is non-nil, include empty views whose view profile matches."
  (let (targets)
    (dolist (frame (frame-list))
      (dolist (window (window-list frame 'no-minibuf))
        (let ((buffer (window-buffer window)))
          (when (and (not (memq buffer targets))
                     (with-current-buffer buffer
                       (leetcode-versed-collections--profile-matches-p
                        profile allow-empty)))
            (push buffer targets)))))
    (nreverse targets)))

(defun leetcode-versed-collections--apply-visible-snapshot (snapshot profile seq)
  "Apply SNAPSHOT with sequence SEQ to visible collections views for PROFILE."
  (dolist (buffer (leetcode-versed-collections--visible-buffers profile t))
    (with-current-buffer buffer
      (when (and leetcode-versed-collections--pending
                 (< (cdr leetcode-versed-collections--pending) seq))
        (setq leetcode-versed-collections--pending nil))
      (when (> seq leetcode-versed-collections--applied-seq)
        (setq leetcode-versed-collections--applied-seq seq
              leetcode-versed-collections--data snapshot
              leetcode-versed-collections--error nil)
        (leetcode-versed-collections--redraw)))))

;;;###autoload
(defun leetcode-versed-toggle-favorite (&optional slug)
  "Toggle favorite status for problem SLUG in the active profile.
When called interactively, use the problem at point (in Collections, Problems,
Dashboard, History, Quests or Review), the active workspace problem, or prompt."
  (interactive)
  (when (and leetcode-versed--view-profile
             (not (equal leetcode-versed--view-profile leetcode-versed-profile)))
    (user-error "Profile changed.  Refresh this view before changing favorites"))
  (when (derived-mode-p 'leetcode-versed-collections-mode)
    (leetcode-versed-collections--check-profile))
  (let* ((raw (or slug
                  (leetcode-versed-collections--slug-at-point)
                  (leetcode-versed-collections--read-slug)))
         (target (and (stringp raw) (string-trim raw)))
         (profile leetcode-versed-profile))
    (when (or (null target) (string-empty-p target))
      (user-error "Choose a problem to favorite"))
    ;; Marking a favorite must not invalidate a pending navigation or select
    ;; the collections window if the user has since moved away.
    (let ((seq (leetcode-versed-collections--next-seq)))
      (leetcode-versed-rpc-request
       "collections.update"
       (list :action "toggle_favorite" :slug target)
       (lambda (snapshot)
         (when (and (equal profile leetcode-versed-profile)
                    (equal profile (plist-get snapshot :profile)))
           (leetcode-versed-collections--apply-visible-snapshot snapshot profile seq)
           (let* ((favs (seq-find (lambda (col) (equal (plist-get col :kind) "favorites"))
                                  (plist-get snapshot :collections)))
                  (match (seq-find (lambda (p) (equal (plist-get p :slug) target))
                                   (plist-get favs :problems))))
             (message (if match "Added %s to Favorites" "Removed %s from Favorites")
                      (or (plist-get match :title) target)))))
       (lambda (reason)
         (when (equal profile leetcode-versed-profile)
           (message "Could not change favorite. %s" reason)))))))

;;;###autoload
(defun leetcode-versed-collections ()
  "Open or refresh the offline collections view for the current profile."
  (interactive)
  (leetcode-versed-collections-refresh))

(defun leetcode-versed-collections--eligible-buffers (profile)
  "Return visible collections buffers matching PROFILE that can refresh in place."
  (let (targets)
    (dolist (frame (frame-list))
      (let ((selected (frame-selected-window frame))
            (navigating (frame-parameter frame 'leetcode-versed-request)))
        (dolist (window (window-list frame 'no-minibuf))
          (let ((buffer (window-buffer window)))
            (when (and (not (and (eq window selected) navigating))
                       (not (memq buffer targets))
                       (with-current-buffer buffer
                         (and (not leetcode-versed-collections--pending)
                              (leetcode-versed-collections--profile-matches-p profile))))
              (push buffer targets))))))
    (nreverse targets)))

(defun leetcode-versed-collections--after-submission (_reply)
  "Refresh visible collections buffers after a judged submission finishes."
  (let* ((profile leetcode-versed-profile)
         (targets (leetcode-versed-collections--eligible-buffers profile)))
    (when targets
      (let* ((seq (leetcode-versed-collections--next-seq))
             (token (cons (gensym "collections-") seq)))
        (dolist (buffer targets)
          (with-current-buffer buffer
            (setq leetcode-versed-collections--pending token)))
        (leetcode-versed-rpc-request
         "collections.get" nil
         (lambda (snapshot)
           (let ((ok (and (equal profile leetcode-versed-profile)
                          (equal profile (plist-get snapshot :profile)))))
             (dolist (buffer targets)
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (when (eq token leetcode-versed-collections--pending)
                     (setq leetcode-versed-collections--pending nil)
                     (when (and ok
                                (> seq leetcode-versed-collections--applied-seq)
                                (get-buffer-window buffer t)
                                (leetcode-versed-collections--profile-matches-p profile))
                       (setq leetcode-versed-collections--applied-seq seq
                             leetcode-versed-collections--data snapshot
                             leetcode-versed-collections--error nil)
                       (leetcode-versed-collections--redraw))))))))
         (lambda (_reason)
           (dolist (buffer targets)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (when (eq token leetcode-versed-collections--pending)
                   (setq leetcode-versed-collections--pending nil)))))))))))

(add-hook 'leetcode-versed-submission-result-hook
          #'leetcode-versed-collections--after-submission)

(provide 'leetcode-versed-collections)
;;; leetcode-versed-collections.el ends here
