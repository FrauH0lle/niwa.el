;;; test-niwa-dispatch.el --- Signed workflow dispatch checks -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the request boundary before a card can reach the owner device.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-tool-registry)
(require 'niwa-workspace-schedule)

(ert-deftest niwa-dispatch-refuses-unassigned-owner-thread ()
  (let ((root (make-temp-file "dispatch-workspace-" t)))
    (unwind-protect
        (with-temp-buffer
          (make-directory (file-name-concat root ".git"))
          (setq-local niwa--session
                      (niwa-session--create :workspace (niwa-workspace-schedule-workspace root)))
          (let* ((handler (niwa-tool-handler (niwa-tool-ensure "Dispatch")))
                 (err (should-error
                       (funcall handler '(:thread "github:owner/project/pull/17"
                                         :workflow "ci.yml" :ref "main" :ref-kind "branch" :inputs nil))
                       :type 'user-error)))
            (should (string-search "active signed assignment" (error-message-string err)))))
      (delete-directory root t))))

;;; test-niwa-dispatch.el ends here
