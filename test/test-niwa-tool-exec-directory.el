;;; test-niwa-tool-exec-directory.el --- Execution cwd agreement -*- lexical-binding: t -*-

;;; Commentary:

;; Execution and permission adapters share the conversation directory while
;; resource roots remain independent policy facts.

;;; Code:

(require 'cl-lib)
(require 'niwa-bash-policy)
(require 'niwa-execution)

(require 'niwa-pipeline)
(require 'niwa-structs)
(require 'niwa-tools)
(require 'niwa-workspace)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(niwa-deftest niwa-conversation-working-directory/tool-exec ()
  ,test
  (test)
  :doc "projected agent cwd wins session cwd and all ordinary fallbacks remain"
  (let* ((root (file-name-as-directory (make-temp-file "niwa-exec-root-" t)))
         (child (file-name-concat root "child/"))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace
                                           :working-directory root)))
    (unwind-protect
        (with-temp-buffer
          (make-directory child)
          (setq-local niwa--session session
                      niwa--conversation-working-directory child)
          (should (equal child (niwa-conversation-working-directory)))
          (setq niwa--conversation-working-directory nil)
          (should (equal root (niwa-conversation-working-directory)))
          (setf (niwa-session-working-directory session) nil)
          (should (equal root (niwa-conversation-working-directory)))
          (setq niwa--session nil)
          (should (equal default-directory
                         (niwa-conversation-working-directory))))
      (delete-directory root t))))

(provide 'test-niwa-tool-exec-directory)
;;; test-niwa-tool-exec-directory.el ends here
