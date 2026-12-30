;;; leetcode-versed-evil.el --- Optional Evil and Doom controls -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep navigation keys local to Versed views.  Leader keys are opt-in.

;;; Code:

(require 'seq)

(defvar doom-leader-map)
(defvar doom-leader-key)
(defvar doom-leader-alt-key)
(defvar doom-leader-key-states)
(defvar doom-leader-alt-key-states)

(declare-function evil-get-auxiliary-keymap "evil-core" (map state &optional create ignore-parent))
(declare-function evil-normalize-keymaps "evil-core" (&optional state))
(declare-function evil-state-keymaps "evil-core" (state &rest excluded))

(defcustom leetcode-versed-doom-prefix "L"
  "Single key after the Doom leader for `leetcode-versed-setup-doom'."
  :type 'string
  :group 'leetcode-versed)

(defvar leetcode-versed-doom-map
  (let ((map (make-sparse-keymap "LeetCode Versed")))
    (dolist (binding '(("L" . leetcode-versed)
                       ("a" . leetcode-versed-login)
                       ("y" . leetcode-versed-copy-solution)
                       ("w" . leetcode-versed-open-on-site)
                       ("p" . leetcode-versed-problems)
                       ("q" . leetcode-versed-quests)
                       ("c" . leetcode-versed-collections)
                       ("r" . leetcode-versed-review)
                       ("t" . leetcode-versed-sessions)
                       ("b" . leetcode-versed-learning)
                       ("+" . leetcode-versed-track-problem)
                       ("s" . leetcode-versed-switch-profile)
                       ("d" . leetcode-versed-daily)
                       ("h" . leetcode-versed-history)))
      (define-key map (kbd (car binding)) (cdr binding)))
    map)
  "Commands accessible under the Versed leader prefix.")

(defun leetcode-versed-evil--occupied (leader key states)
  "Check LEADER and KEY both here and in Doom's other Evil STATES."
  (let ((sequence (vconcat (kbd leader) key)))
    (or (key-binding sequence t)
        (and (featurep 'evil)
             (seq-some
              (lambda (state)
                (seq-some
                 (lambda (entry)
                   (let* ((map (cdr entry))
                          (binding (and (keymapp map) (lookup-key map sequence))))
                     ;; An integer means the sequence stopped before KEY.
                     (and binding (not (integerp binding)))))
                 (evil-state-keymaps state)))
              states)))))

;;;###autoload
(defun leetcode-versed-setup-doom ()
  "Install the Versed prefix on the Doom leader if the key is free.
Customize `leetcode-versed-doom-prefix' before setup to choose another key."
  (interactive)
  (unless (and (boundp 'doom-leader-map) (keymapp doom-leader-map))
    (user-error "Doom's leader map is unavailable.  Use M-x leetcode-versed"))
  (let ((key (kbd leetcode-versed-doom-prefix)))
    (unless (= 1 (length key))
      (user-error "Choose one key for leetcode-versed-doom-prefix"))
    (unless (eq (lookup-key doom-leader-map key) leetcode-versed-doom-map)
      ;; A mode can shadow the active leader even when its global map is free.
      (when (or (lookup-key doom-leader-map key t)
                (leetcode-versed-evil--occupied
                 (or (bound-and-true-p doom-leader-key) "SPC") key
                 (or (bound-and-true-p doom-leader-key-states) '(normal visual motion)))
                (leetcode-versed-evil--occupied
                 (or (bound-and-true-p doom-leader-alt-key) "M-SPC") key
                 (or (bound-and-true-p doom-leader-alt-key-states) '(emacs insert))))
        (user-error "Leader %s is in use.  Customize leetcode-versed-doom-prefix"
                    leetcode-versed-doom-prefix))
      (require 'leetcode-versed)
      (define-key doom-leader-map key leetcode-versed-doom-map))
    (message "Versed enabled under the Doom leader and %s" leetcode-versed-doom-prefix)))

(defun leetcode-versed-evil--navigation ()
  "Prefer native Versed commands in the current read-only view.
Use a separate state map so Doom's special-mode defaults stay unchanged.
Keep explicit per-view Evil bindings and leave solution editing to Evil."
  (when (featurep 'evil)
    (let ((map (current-local-map)))
      (dolist (state '(normal motion))
        (let ((aux (evil-get-auxiliary-keymap map state t t)))
          (map-keymap
           (lambda (event command)
             (when (and (symbolp command)
                        (string-prefix-p "leetcode-versed-" (symbol-name command))
                        (not (lookup-key aux (vector event) t)))
               (define-key aux (vector event) command)))
           map))))
    (when (bound-and-true-p evil-local-mode)
      (evil-normalize-keymaps))))

(add-hook 'leetcode-versed-browse-mode-hook #'leetcode-versed-evil--navigation)
(add-hook 'leetcode-versed-quest-mode-hook #'leetcode-versed-evil--navigation)
(add-hook 'leetcode-versed-problem-mode-hook #'leetcode-versed-evil--navigation)
(add-hook 'leetcode-versed-results-mode-hook #'leetcode-versed-evil--navigation)
(add-hook 'leetcode-versed-collections-mode-hook #'leetcode-versed-evil--navigation)
(add-hook 'leetcode-versed-review-mode-hook #'leetcode-versed-evil--navigation)
(add-hook 'leetcode-versed-sessions-mode-hook #'leetcode-versed-evil--navigation)
(add-hook 'leetcode-versed-learning-mode-hook #'leetcode-versed-evil--navigation)

(provide 'leetcode-versed-evil)
;;; leetcode-versed-evil.el ends here
