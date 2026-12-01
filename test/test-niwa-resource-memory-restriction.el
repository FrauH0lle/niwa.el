;;; test-niwa-resource-memory-restriction.el -- Restricted memory union -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise aggregate admission and confined search over real memory roots.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-permission-queue)
(require 'niwa-pipeline)
(require 'niwa-read-restriction)
(require 'niwa-resource)
(require 'niwa-sandbox)
(require 'niwa-system)
(require 'niwa-tool-fs)
(require 'niwa-tools)

(defun niwa-resource-memory-restriction-test--fixture (exercise)
  "Call EXERCISE in a session with two roots and a denied nested directory."
  (let* ((root (file-truename (make-temp-file "niwa-restricted-memory-" t)))
         (first (file-name-concat root ".niwa" "memory"))
         (second (file-name-concat root ".agents" "memory"))
         (denied (file-name-concat second "private"))
         (niwa-memory-dirs '(".niwa/memory" ".agents/memory"))
         (niwa-read-restriction-workspace-roots (list (list root first second)))
         (niwa-read-restriction-host-denials (list denied))
         (workspace (niwa-workspace--create :root root :id root :type 'project))
         (session (niwa-session--create :workspace workspace :working-directory root
                                        :source-text-p t :permission-mode 'full-auto)))
    (unwind-protect
        (with-temp-buffer
          (setq default-directory (file-name-as-directory root))
          (setq-local niwa--session session)
          (dolist (entry `((,first "MEMORY.md" "Public index one")
                           (,second "MEMORY.md" "Public index two")
                           (,first "first.md" "MEMORY-SENTINEL visible one")
                           (,second "second.md" "MEMORY-SENTINEL visible two")
                           (,denied "hidden.md" "MEMORY-SENTINEL secret body")))
            (make-directory (car entry) t)
            (write-region (nth 2 entry) nil (file-name-concat (car entry) (cadr entry))
                          nil 'silent))
          (funcall exercise session second))
      (niwa-permission-queue-abort-all session)
      (delete-directory root t))))

(niwa-deftest niwa-resource-prepare/restricted-memory-union ()
  ,test
  (test)
  :doc "checks every configured root and rechecks before consuming the union"
  (niwa-resource-memory-restriction-test--fixture
   (lambda (session second)
     (let* ((address "memory://root")
            (context (list :session session))
            (read-union (lambda ()
                          (plist-get (niwa-resource-execute
                                      (niwa-resource-prepare 'read address context))
                                     :result)))
            (text (funcall read-union)))
       (should (string-search "Public index one" text))
       (should (string-search "Public index two" text))
       (should-not (string-search (directory-file-name default-directory) text))
       (let* ((index (file-name-concat second "MEMORY.md"))
              (niwa-read-restriction-host-denials
               (cons index niwa-read-restriction-host-denials))
              (text (funcall read-union)))
         (should (string-search "Public index one" text))
         (should-not (string-search "Public index two" text)))
       (let ((attempt (niwa-resource-prepare 'read address context)))
         (unwind-protect
             (let ((niwa-read-restriction-host-denials (list second)))
               (dolist (operation '(read glob grep))
                 (let ((err (should-error (niwa-resource-prepare operation address context))))
                   (should (string-search "Restricted read boundary" (error-message-string err)))
                   (should (string-search address (error-message-string err)))
                   (should-not (string-search second (error-message-string err)))))
               (let ((err (should-error (niwa-resource-execute attempt))))
                 (should (string-search "Restricted read boundary" (error-message-string err)))))
           (niwa-resource-discard-attempts (list attempt))))))))

(niwa-deftest niwa-resource-execute/restricted-memory-union-search ()
  ,test
  (test)
  :doc "confines registered aggregate Glob and Grep without disclosing denied names or bytes"
  (let ((probe (niwa-sandbox-probe)))
    (unless (and (plist-get probe :available) (plist-get probe :mount-proc))
      (ert-skip (or (plist-get probe :reason) "Bubblewrap with private proc unavailable")))
    (niwa-resource-memory-restriction-test--fixture
     (lambda (session _second)
       (niwa-tool-fs--register)
       (dolist (restricted '(nil t))
         (setf (niwa-session-source-text-p session) restricted)
         (dolist (tool '("Glob" "Grep"))
           (let ((args (append (list :path "memory://root")
                               (if (equal tool "Glob") '(:pattern "*.md")
                                 '(:pattern "MEMORY-SENTINEL" :output_mode "content"))))
                 result)
             (niwa-pipeline-run-tool (niwa-tool-get tool) (lambda (value) (setq result value)) args)
             (niwa-test--await 10 "aggregate memory search settlement" result)
             (should (string-search "memory://local-niwa/first.md" result))
             (should (string-search "memory://local-agents/second.md" result))
             (if restricted
                 (progn
                   (should-not (string-search "hidden.md" result))
                   (should-not (string-search "secret body" result)))
               (should (string-search "hidden.md" result))
               (when (equal tool "Grep")
                 (should (string-search "secret body" result)))))))))))

(provide 'test-niwa-resource-memory-restriction)
;;; test-niwa-resource-memory-restriction.el ends here
