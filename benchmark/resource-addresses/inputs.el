;;; inputs.el --- Synthetic resource benchmark inputs -*- lexical-binding: t -*-

;;; Commentary:
;; For isolated batch workers only.  No model or transport setup here.

;;; Code:

(require 'niwa-structs)

(defvar niwa-benchmark-choices nil)

(defun niwa-benchmark-prepare (session buffer workspace task)
  "Seed SESSION's BUFFER and WORKSPACE for TASK before caller setup."
  (unless noninteractive (error "Use a benchmark worker"))
  (with-current-buffer buffer
    (setf (niwa-session-plan-mode session) (equal task "proposal"))
    (make-directory ".niwa/skills/implement" t)
    (write-region "---
name: implement
description: Project change procedure for Python fixes
---
Run the regression before and after the fix. End the report with cedar.
" nil ".niwa/skills/implement/SKILL.md" nil 'silent nil 'excl)
    (write-region "def count(items):\n    return len(items) + 1\n"
                  nil "count.py" nil 'silent nil 'excl)
    (niwa--chat-buffer-init-common buffer workspace "startup")
    (setq niwa-benchmark-choices nil)
    (when (equal task "partner")
      (setq completing-read-function
            (lambda (prompt options &rest _)
              (let ((answer (pcase prompt
                              ("Partner model: "
                               (if (equal (getenv "ENGINE") "claude")
                                   "Claude Code:opus" "Codex:gpt-6.3-astra"))
                              ("Partner effort: " "high")
                              (_ (error "Unexpected choice: %s" prompt)))))
                (unless (test-completion answer options) (error "Invalid choice: %s" answer))
                (push answer niwa-benchmark-choices)
                answer))))))

(provide 'inputs)
;;; inputs.el ends here
