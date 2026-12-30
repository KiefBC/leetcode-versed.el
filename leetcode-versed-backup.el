;;; leetcode-versed-backup.el --- Local practice backups -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Preserve every profile in a consistent SQLite snapshot and copy saved
;; exercises and notes.  Paths always come from the local directory walk.
;; The manifest detects damage and is never a source of file names.

;;; Code:

(require 'leetcode-versed)
(require 'json)

(defun leetcode-versed-backup--check (path &optional directory)
  "Require a local, non-symlink PATH of the specified kind."
  (when (or (file-remote-p path) (file-symlink-p path)
            (not (if directory (file-directory-p path) (file-regular-p path))))
    (user-error "Expected a local %s without symlinks at %s"
                (if directory "directory" "file") path))
  path)

(defun leetcode-versed-backup--snapshot (source target)
  "Have the core check SOURCE and take a consistent SQLite copy at TARGET."
  (let ((core (car (leetcode-versed-rpc--resolve-executable)))
        (default-directory temporary-file-directory))
    (with-temp-buffer
      (unless (equal 0 (call-process core nil '(t t) nil "--snapshot" source target))
        (user-error "Cannot copy practice database. %s" (string-trim (buffer-string)))))
    (leetcode-versed-backup--check target)))

(defun leetcode-versed-backup--copy-saved (source stage)
  "Copy only recognized drafts and notes from SOURCE into STAGE.
Return their relative file names in deterministic order."
  (let ((case-fold-search nil)
        files)
    (when source
      (setq source (directory-file-name source))
      (when (file-remote-p source)
        (user-error "Backups require local drafts and notes"))
      (when (or (file-symlink-p source) (file-exists-p source))
        (leetcode-versed-backup--check source t)
        (dolist (profile (directory-files source nil "\\`profile-[~a-zA-Z0-9._-]+\\'"))
          (let ((dir (leetcode-versed-backup--check (expand-file-name profile source) t)))
            (dolist (name (directory-files dir nil "\\`\\(?:linked\\.\\)?[a-z0-9-]+\\.\\(?:rs\\|go\\|py\\|sql\\|org\\)\\'"))
              (let* ((path (leetcode-versed-backup--check (expand-file-name name dir)))
                     (relative (concat "solutions/" profile "/" name))
                     (target (expand-file-name relative stage)))
                (make-directory (file-name-directory target) t)
                (copy-file path target)
                (push relative files)))))))
    (nreverse files)))

(defun leetcode-versed-backup--checksums (stage files)
  "Hash the private copies of the database and FILES in STAGE."
  (vconcat
   (mapcar (lambda (name)
             (with-temp-buffer
               (set-buffer-multibyte nil)
               (insert-file-contents-literally (expand-file-name name stage))
               (vector name (secure-hash 'sha256 (current-buffer)))))
           (cons "practice.sqlite3" files))))

(defun leetcode-versed-backup--manifest (root)
  "Read the expected checksums from a backup in ROOT."
  (with-temp-buffer
    (insert-file-contents
     (leetcode-versed-backup--check (expand-file-name "manifest.json" root)))
    (let ((manifest (condition-case nil (json-parse-buffer :object-type 'plist)
                      (json-error nil))))
      (unless (and (listp manifest) (eql 1 (plist-get manifest :format))
                   (vectorp (plist-get manifest :files)))
        (user-error "Invalid or unsupported Versed backup manifest"))
      (plist-get manifest :files))))

(defun leetcode-versed-backup--stage (destination write-files)
  "Run WRITE-FILES in a private directory, then publish it at new DESTINATION."
  (let* ((target (directory-file-name (expand-file-name destination)))
         (parent (file-name-directory target)))
    (when (or (file-remote-p target) (file-exists-p target) (file-symlink-p target)
              (not (file-directory-p parent)))
      (user-error "Choose a new local directory inside an existing folder"))
    (let ((stage (make-temp-file (expand-file-name ".versed-" parent) t)))
      (unwind-protect
          (progn
            (funcall write-files stage)
            (rename-file stage target)
            (setq stage nil)
            target)
        (when stage (delete-directory stage t))))))

;;;###autoload
(defun leetcode-versed-backup (destination)
  "Back up all local profiles and saved drafts and notes to a new DESTINATION.
Unsaved changes stay in Emacs.  The backup contains private data in plain text."
  (interactive (list (read-file-name "New private backup directory: ")))
  (unless leetcode-versed-database-file
    (user-error "In-memory practice has no database to back up"))
  (let* ((source (leetcode-versed-backup--check (expand-file-name leetcode-versed-database-file)))
         (root (leetcode-versed--solution-root))
         (result
          (leetcode-versed-backup--stage
           destination
           (lambda (stage)
             (leetcode-versed-backup--snapshot source (expand-file-name "practice.sqlite3" stage))
             (let* ((files (leetcode-versed-backup--copy-saved root stage))
                    (checksums (leetcode-versed-backup--checksums stage files))
                    (coding-system-for-write 'utf-8-unix))
               (with-temp-file (expand-file-name "manifest.json" stage)
                 (insert (json-serialize (list :format 1 :version leetcode-versed-version
                                               :files checksums)) "\n")))))))
    (message "Backed up all profiles and saved files to %s" result)
    result))

;;;###autoload
(defun leetcode-versed-restore (backup destination)
  "Check a trusted local BACKUP and restore it into a new DESTINATION.
Return the new database path.  Leave the active database and open drafts alone."
  (interactive (list (read-directory-name "Versed backup directory: " nil nil t)
                     (read-file-name "New directory for restored practice: ")))
  (let* ((root (leetcode-versed-backup--check (directory-file-name (expand-file-name backup)) t))
         (source (leetcode-versed-backup--check (expand-file-name "practice.sqlite3" root)))
         (manifest (leetcode-versed-backup--manifest root))
         (result
          (leetcode-versed-backup--stage
           destination
           (lambda (stage)
             (let* ((db (expand-file-name "practice.sqlite3" stage))
                    (verified (expand-file-name ".validated.sqlite3" stage))
                    (files (leetcode-versed-backup--copy-saved
                            (expand-file-name "solutions" root) stage)))
               (copy-file source db)
               (unless (equal manifest (leetcode-versed-backup--checksums stage files))
                 (user-error "Backup checksum mismatch. A file is damaged, missing or unexpected"))
               (leetcode-versed-backup--snapshot db verified)
               (rename-file verified db t)))))
         (database (expand-file-name "practice.sqlite3" result)))
    (message "Restored to %s. Active practice data is unchanged" database)
    database))

(provide 'leetcode-versed-backup)
;;; leetcode-versed-backup.el ends here
