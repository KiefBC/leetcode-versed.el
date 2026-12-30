;;; leetcode-versed-evil-tests.el --- Optional Doom controls -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'leetcode-versed-quest)
(require 'leetcode-versed-evil)

(defvar doom-leader-map)
(defvar doom-leader-key)
(defvar doom-leader-alt-key)

(declare-function evil-local-mode "evil-core" (&optional arg))
(declare-function evil-normal-state "evil-states" (&optional arg))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))

(ert-deftest leetcode-versed-doom-opt-in ()
  (let ((doom-leader-map (make-sparse-keymap))
        (doom-leader-key "SPC")
        (doom-leader-alt-key "M-SPC")
        (leetcode-versed-doom-prefix "L"))
    (with-temp-buffer
      (should-not (lookup-key doom-leader-map (kbd "L")))
      (leetcode-versed-setup-doom)
      (leetcode-versed-setup-doom)
      (dolist (binding '(("L L" . leetcode-versed)
                         ("L a" . leetcode-versed-login)
                         ("L y" . leetcode-versed-copy-solution)
                         ("L w" . leetcode-versed-open-on-site)
                         ("L p" . leetcode-versed-problems)
                         ("L +" . leetcode-versed-track-problem)
                         ("L q" . leetcode-versed-quests)
                         ("L d" . leetcode-versed-daily)
                         ("L h" . leetcode-versed-history)))
        (should (eq (lookup-key doom-leader-map (kbd (car binding))) (cdr binding)))
        (should (commandp (cdr binding)))))))

(ert-deftest leetcode-versed-doom-respects-existing-prefixes ()
  (let ((doom-leader-map (make-sparse-keymap))
        (parent (make-sparse-keymap))
        (leetcode-versed-doom-prefix "L"))
    (set-keymap-parent doom-leader-map parent)
    (define-key parent (kbd "L z") #'ignore)
    (let ((prior (lookup-key doom-leader-map (kbd "L"))))
      (should-error (leetcode-versed-setup-doom) :type 'user-error)
      (should (eq (lookup-key doom-leader-map (kbd "L")) prior))
      (should (eq (lookup-key doom-leader-map (kbd "L z")) #'ignore))
      (should-not (lookup-key doom-leader-map (kbd "L L"))))
    (let ((leetcode-versed-doom-prefix "Z"))
      (leetcode-versed-setup-doom)
      (should (eq (lookup-key doom-leader-map (kbd "Z q")) #'leetcode-versed-quests)))))

(ert-deftest leetcode-versed-doom-checks-active-bindings ()
  (let ((doom-leader-map (make-sparse-keymap))
        (doom-leader-key "SPC")
        (doom-leader-alt-key "M-SPC")
        (leetcode-versed-doom-prefix "L"))
    (dolist (key '("SPC L" "M-SPC L"))
      (let ((overriding-local-map (make-sparse-keymap)))
        (define-key overriding-local-map (kbd key) #'ignore)
        (should-error (leetcode-versed-setup-doom) :type 'user-error)
        (should-not (lookup-key doom-leader-map (kbd "L")))
        (should (eq (key-binding (kbd key)) #'ignore))))
    (when (featurep 'evil)
      (with-temp-buffer
        (use-local-map (make-sparse-keymap))
        (evil-local-mode 1)
        (evil-normal-state)
        (evil-define-key* 'visual (current-local-map) (kbd "SPC L") #'ignore)
        (should-error (leetcode-versed-setup-doom) :type 'user-error)
        (should-not (lookup-key doom-leader-map (kbd "L")))))))

(ert-deftest leetcode-versed-doom-optional ()
  (let ((doom-leader-map nil))
    (should-error (leetcode-versed-setup-doom) :type 'user-error))
  (let ((doom-leader-map (make-sparse-keymap))
        (leetcode-versed-doom-prefix "L L"))
    (should-error (leetcode-versed-setup-doom) :type 'user-error)
    (should-not (lookup-key doom-leader-map (kbd "L"))))
  ;; Run unchanged under clean Emacs and under Evil.
  (with-temp-buffer
    (leetcode-versed-quest-mode)
    (when (featurep 'evil)
      (evil-local-mode 1)
      (evil-normal-state))
    (dolist (binding '(("RET" . leetcode-versed-quest-open)
                       ("n" . leetcode-versed-quest-next)
                       ("p" . leetcode-versed-quest-previous)
                       ("P" . leetcode-versed-problems)
                       ("w" . leetcode-versed-quest-source)
                       ("g" . leetcode-versed-quests)
                       ("q" . leetcode-versed-quit)))
      (should (eq (key-binding (kbd (car binding))) (cdr binding))))))

(ert-deftest leetcode-versed-problem-quit-restores-workspace ()
  "Quitting the statement should leave the whole workspace, even under Evil."
  (with-temp-buffer
    (leetcode-versed-problem-mode)
    (when (featurep 'evil)
      (evil-local-mode 1)
      (evil-normal-state))
    (should (eq (key-binding (kbd "q")) #'leetcode-versed-quit))))

(provide 'leetcode-versed-evil-tests)
;;; leetcode-versed-evil-tests.el ends here
