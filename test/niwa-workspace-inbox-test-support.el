;;; niwa-workspace-inbox-test-support.el --- Inbox/Outbox fixture -*- lexical-binding: t -*-

;;; Commentary:
;; A workspace with a real owner launch menu (reusing
;; `niwa-coordination-test-support''s gptel-cut-off-at-realized-payload
;; fixture, so Inbox-started tasks go through the real launch primitive) plus
;; isolated recording connector processes and durable connection settings.

;;; Code:

(require 'niwa-workspace-inbox)
(require 'niwa-workspace-outbox)
(require 'niwa-recording-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-recording-test-support"))
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))

(defmacro niwa-inbox-test--with-workspace (&rest body)
  "Run BODY with `workspace' and `connection' bound.
`connection' has settings written with reply-permission `allow' and one
start rule matching :author \"alice\".  Task sessions an Inbox rule starts go
through the real `niwa-coordination-launch-task' primitive and launch menu,
exactly like a Delegate-started task; the gptel transport is cut off at the
realized request, as in `niwa-coordination-test--with-workspace'."
  (declare (indent 0) (debug t))
  `(niwa-coordination-test--with-workspace
     (niwa-recording-test--with-processes
       (let* ((connection "recording-01")
              (settings (niwa-recording-test--settings
                         connection 'allow
                         (list (list :name "alice-rule"
                                     :when (list :author "alice")
                                     :reply_permission 'inherit)))))
         (niwa-workspace-inbox-write-settings workspace connection settings)
         ,@body))))

(provide 'niwa-workspace-inbox-test-support)
;;; niwa-workspace-inbox-test-support.el ends here
