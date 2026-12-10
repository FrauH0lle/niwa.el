;;; test-niwa-coordination-transaction.el --- Coordination store transaction -*- lexical-binding: t -*-

;;; Commentary:
;; Overlap a request transition with a report save in separate Emacsen.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'niwa-coordination)
(require 'niwa-session-control-fs)

(defun niwa-coordination-test--concurrent-report (kill-helper)
  "Keep the second writer's report even if KILL-HELPER kills the first lock owner."
  (let* ((root default-directory)
         (workspace (niwa-workspace--create :root root))
         (ready (file-name-concat root "at-write"))
         (release (file-name-concat root "release-write"))
         (log (generate-new-buffer " *coordination transaction child*"))
         (command
          (list (file-name-concat invocation-directory invocation-name) "-Q" "--batch"
                "--eval" (prin1-to-string `(setq load-path ',load-path))
                "--eval"
                (prin1-to-string
                 `(progn
                    (require 'niwa-coordination)
                    (require 'niwa-session-control-fs)
                    (defvar niwa-coordination-test--lock-pid)
                    (advice-add 'niwa-session-control-fs-call-with-locks :around
                                (lambda (original directories function)
                                  (funcall original directories
                                           (lambda (lock)
                                             (let ((niwa-coordination-test--lock-pid (process-id lock)))
                                               (funcall function lock))))))
                    (advice-add 'niwa-coordination--write :before
                                (lambda (&rest _)
                                  (write-region (number-to-string niwa-coordination-test--lock-pid)
                                                nil ,ready nil 'silent)
                                  (with-timeout (15 (error "Write barrier expired"))
                                    (while (not (file-exists-p ,release)) (sleep-for 0.02)))))
                    (condition-case err
                        (niwa-coordination--set-status (niwa-workspace--create :root ,root)
                                                       "A" 'lost :from '(awaiting))
                      (file-error
                       (if ,kill-helper (message "%s" (error-message-string err))
                         (signal (car err) (cdr err)))))))))
         child first-write)
    (cl-labels ((report ()
                  (niwa-coordination--update
                   workspace "B" (lambda (old) (append '(:report "B's report")
                                                        (plist-put (copy-sequence old) :status 'reported))))))
      (unwind-protect
          (progn
            (dolist (id '("A" "B"))
              (niwa-coordination--update workspace id (lambda (_) (list :id id :status 'awaiting))))
            (setq child (make-process :name "coordination-writer" :buffer log :noquery t
                                      :command command :sentinel #'ignore))
            (niwa-test--await 5 (with-current-buffer log (buffer-string))
              (> (or (file-attribute-size (file-attributes ready)) 0) 0))
            (if kill-helper
                (let ((pid (with-temp-buffer (insert-file-contents ready) (read (current-buffer)))))
                  (should (and (integerp pid) (> pid 0)))
                  (should (= 0 (signal-process pid 'KILL)))
                  (report))
              (let ((niwa-session-control-fs--lock-budget 1))
                (setq first-write (condition-case err (report) (file-error err)))))
            (if (eq 'file-error (car first-write))
                (should (eq 'awaiting (plist-get (niwa-coordination--get workspace "B") :status)))
              (should (equal "B's report" (plist-get (niwa-coordination--get workspace "B") :report))))
            (should (process-live-p child))
            (write-region "" nil release nil 'silent)
            (niwa-test--await 5 "Concurrent writer did not finish" (not (process-live-p child)))
            (ert-info ((with-current-buffer log (buffer-string)))
              (should (= 0 (process-exit-status child))))
            (when (eq 'file-error (car first-write))
              (should (string-match-p "Control lock wait expired" (error-message-string first-write)))
              (report))
            (should (eq 'reported (plist-get (niwa-coordination--get workspace "B") :status)))
            (should (equal "B's report" (plist-get (niwa-coordination--get workspace "B") :report)))
            (should (eq (if kill-helper 'awaiting 'lost)
                        (plist-get (niwa-coordination--get workspace "A") :status)))
            (when kill-helper
              (should (with-current-buffer log
                        (string-match-p "Control lock owner is gone" (buffer-string))))))
        (when (and child (process-live-p child)) (delete-process child))
        (kill-buffer log)))))

(niwa-deftest niwa-coordination--update/concurrent-report ()
  ,test
  (test)
  :doc "a live writer holds its lock until publication"
  (niwa-coordination-test--concurrent-report nil)
  :doc "a writer with a dead lock helper cannot erase a later report"
  (niwa-coordination-test--concurrent-report t))

(provide 'test-niwa-coordination-transaction)
;;; test-niwa-coordination-transaction.el ends here
