;;; test-niwa-coordination-transaction.el --- Coordination store transaction -*- lexical-binding: t -*-

;;; Commentary:
;; Overlap a request transition with a report save in separate Emacsen.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'niwa-coordination)
(require 'niwa-session-control-fs)

(niwa-deftest niwa-coordination--update/concurrent-report
  (:doc "a concurrent status transition cannot erase an accepted report")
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
                    (advice-add 'niwa-coordination--write :before
                                (lambda (&rest _)
                                  (write-region "" nil ,ready nil 'silent)
                                  (with-timeout (15 (error "Write barrier expired"))
                                    (while (not (file-exists-p ,release)) (sleep-for 0.02)))))
                    (niwa-coordination--set-status (niwa-workspace--create :root ,root)
                                                   "A" 'lost :from '(awaiting))))))
         child first-write)
    (cl-labels ((report ()
                  (niwa-coordination--update
                   workspace "B" (lambda (old) (append '(:report "B's report")
                                                        (plist-put (copy-sequence old) :status 'reported))))))
      (unwind-protect
          (progn
            (make-directory (file-name-directory (niwa-coordination--file workspace)) t)
            (dolist (id '("A" "B"))
              (niwa-coordination--update workspace id (lambda (_) (list :id id :status 'awaiting))))
            (setq child (make-process :name "coordination-writer" :buffer log :noquery t
                                      :command command :sentinel #'ignore))
            (niwa-test--await 5 (with-current-buffer log (buffer-string)) (file-exists-p ready))
            (let ((niwa-session-control-fs--lock-budget 1))
              (setq first-write (condition-case err (report) (file-error err))))
            (if (eq 'file-error (car first-write))
                (should (eq 'awaiting (plist-get (niwa-coordination--get workspace "B") :status)))
              (should (equal "B's report" (plist-get (niwa-coordination--get workspace "B") :report))))
            (write-region "" nil release nil 'silent)
            (niwa-test--await 5 "Concurrent writer did not finish" (not (process-live-p child)))
            (ert-info ((with-current-buffer log (buffer-string)))
              (should (= 0 (process-exit-status child))))
            (should (eq 'lost (plist-get (niwa-coordination--get workspace "A") :status)))
            (when (eq 'file-error (car first-write))
              (should (string-match-p "Control lock wait expired" (error-message-string first-write)))
              (report))
            (should (eq 'reported (plist-get (niwa-coordination--get workspace "B") :status)))
            (should (equal "B's report" (plist-get (niwa-coordination--get workspace "B") :report))))
        (when (and child (process-live-p child)) (delete-process child))
        (kill-buffer log)))))

(provide 'test-niwa-coordination-transaction)
;;; test-niwa-coordination-transaction.el ends here
