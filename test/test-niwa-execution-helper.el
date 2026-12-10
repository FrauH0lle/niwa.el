;;; test-niwa-execution-helper.el --- Tests for external child helpers -*- lexical-binding: t -*-

;;; Commentary:

;; Tests the confined external-helper interface owned by `niwa-execution'.

;;; Code:

(require 'cl-lib)
(require 'niwa-execution)
(require 'niwa-structs)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(defun test-niwa-execution-helper--workspace (root)
  "Return a minimal test workspace rooted at ROOT."
  (niwa-workspace--create
   :type 'file :id root :root root :name "execution-helper"))

(niwa-deftest niwa-execution-start-helper ()
  ,test
  (test)
  :doc "cleans its private working directory after asynchronous settlement"
  (let (result done)
    (niwa-execution-start-helper
     (lambda (child-result)
       (setq result child-result
             done t))
     "niwa-test-helper-async" '("pwd") nil nil)
    (with-timeout (5 (error "Timed out"))
      (while (not done)
        (accept-process-output nil 0.05)))
    (let ((scratch (string-trim (plist-get result :output))))
      (should (string-match-p "niwa-helper-" scratch))
      (should-not (file-exists-p scratch))))
  :doc "returns an idempotent canceller for a sessionless helper"
  (let* ((root (make-temp-file "niwa-helper-cancel-" t))
         (marker (file-name-concat root "started"))
         result (settlements 0) cancel scratch)
    (unwind-protect
        (progn
          (setq cancel
                (niwa-execution-start-helper
                 (lambda (value) (setq result value) (cl-incf settlements))
                 "niwa-test-helper-cancel"
                 (list "sh" "-c" "pwd > \"$1.tmp\"; mv \"$1.tmp\" \"$1\"; exec sleep 30"
                       "niwa-test-helper-cancel" marker)
                 nil nil))
          (should (functionp cancel))
          (with-timeout (5 (error "Helper did not start"))
            (while (not (file-exists-p marker))
              (accept-process-output nil 0.01)))
          (setq scratch
                (string-trim
                 (with-temp-buffer
                   (insert-file-contents marker)
                   (buffer-string))))
          (should (file-directory-p scratch))
          (funcall cancel)
          (funcall cancel)
          (with-timeout (5 (error "Cancelled helper did not settle"))
            (while (not result) (accept-process-output nil 0.01)))
          (should (= settlements 1))
          (should (eq 'aborted (plist-get result :termination)))
          (should-not (file-exists-p scratch))
          (funcall cancel)
          (should (= settlements 1)))
      (niwa-execution-teardown-all)
      (delete-directory root t))))

(niwa-deftest niwa-execution-run-helper ()
  ,test
  (test)
  :doc "preserves helper output and artifact writes"
  (let* ((root (make-temp-file "niwa-helper-run-" t))
         (input (file-name-concat root "input"))
         (output (file-name-concat root "output"))
         (session (niwa-session-create
                   "main" (test-niwa-execution-helper--workspace root))))
    (unwind-protect
        (progn
          (with-temp-file input (insert "helper-input"))
          (let ((result
                 (niwa-execution-run-helper
                  "niwa-test-helper"
                  (list "sh" "-c"
                        "cat \"$1\"; printf helper-output > \"$2\""
                        "niwa-test-helper" input output)
                  (list input) (list root) :session session)))
            (should (= 0 (plist-get result :exit-code)))
            (should (equal "helper-input" (plist-get result :output)))
            (should-not (processp (niwa-session-execution-state session)))
            (should-not (plist-member result :process))
            (should (equal "helper-output"
                           (with-temp-buffer
                             (insert-file-contents output)
                             (buffer-string))))))
      (delete-directory root t)))
  :doc "owner teardown settles the caller and removes helper scratch"
  (let* ((root (make-temp-file "niwa-helper-teardown-" t))
         (session (niwa-session-create
                   "main" (test-niwa-execution-helper--workspace root)
                   root))
         (temporary-file-directory (file-name-as-directory root))
         result)
    (unwind-protect
        (progn
          (run-at-time
           0.05 nil
           (lambda ()
             (niwa-execution-stop-owner session "agent-a")))
          (setq result
                (niwa-execution-run-helper
                 "niwa-test-helper-teardown"
                 '("sh" "-c" "sleep 30") nil nil
                 :session session :owner "agent-a"))
          (should (= -1 (plist-get result :exit-code)))
          (should (string-match-p
                   "owner was torn down"
                   (error-message-string (plist-get result :error))))
          (should-not
           (cl-find-if
            (lambda (name) (string-prefix-p "niwa-helper-" name))
            (directory-files root nil directory-files-no-dot-files-regexp))))
      (niwa-execution-teardown-session session)
      (delete-directory root t))))

(provide 'test-niwa-execution-helper)
;;; test-niwa-execution-helper.el ends here
