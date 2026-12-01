;;; test-niwa-resource-restriction.el -- Restricted resource reads -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the resource prepare/execute boundary against real backing files.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-read-restriction)
(require 'niwa-resource)
(require 'niwa-structs)
(require 'niwa-system)

(niwa-deftest niwa-resource-prepare/restricted ()
  ,test
  (test)
  :doc "allows owned files and rejects denied or unmapped backing storage before execution"
  (let* ((root (file-truename (make-temp-file "niwa-resource-boundary-" t)))
         (workspace (niwa-workspace--create :root root))
         (save-path (file-name-concat root ".niwa" "sessions" "own"))
         (session (niwa-session--create :workspace workspace :save-path save-path))
         (context (list :session session))
         (local (file-name-concat save-path "local"))
         (shared (niwa-resource-work-shared-directory workspace))
         (private (file-name-concat local "private"))
         (memory (file-name-concat root ".niwa" "memory"))
         (denied-memory (file-name-concat memory "denied.md"))
         (niwa-memory-dirs '(".niwa/memory"))
         (niwa-read-restriction-workspace-roots (list (list root memory)))
         (niwa-read-restriction-host-denials (list private denied-memory))
         (niwa-resource--shared-accesses (make-hash-table :test #'equal))
         (read-file (lambda (path _address)
                      (with-temp-buffer (insert-file-contents path) (buffer-string)))))
    (unwind-protect
        (progn
          (dolist (entry `((,local "plan.txt" "own work")
                           (,private "hidden.txt" "denied own subtree")
                           (,shared "note.md" "shared work")
                           (,memory "topic.md" "allowed workspace memory")
                           (,memory "denied.md" "denied workspace memory")
                           (,(file-name-concat save-path "tool-results")
                            "result.txt" "own artifact")
                           (,(file-name-concat save-path "tool-results" "executions")
                            "result.log.gz" "compressed storage")))
            (make-directory (car entry) t)
            (with-temp-file (file-name-concat (car entry) (cadr entry))
              (insert (nth 2 entry))))
          (dolist (entry '(("work://shared/note.md" . "shared work")
                           ("memory://local-niwa/denied.md" . "denied workspace memory")))
            (should (equal (cdr entry)
                           (niwa-resource-execute
                            (niwa-resource-prepare 'read (car entry) context)
                            read-file))))
          (setf (niwa-session-source-text-p session) t)
          (dolist (entry '(("work://plan.txt" . "own work")
                           ("artifact://result.txt" . "own artifact")
                           ("memory://local-niwa/topic.md" . "allowed workspace memory")))
            (should (equal (cdr entry)
                           (niwa-resource-execute
                            (niwa-resource-prepare 'read (car entry) context)
                            read-file))))
          (dolist (address '("work://shared/note.md" "work://private/hidden.txt"
                             "history://saved/another-session" "memory://journal/"
                             "memory://local-niwa/denied.md"
                             "notes://" "shared://" "mcp://"
                             "artifact://executions" "artifact://executions/result.log"))
            (let* ((failure (should-error (niwa-resource-prepare 'read address context)))
                   (diagnostic (error-message-string failure)))
              (should (string-search "Restricted read boundary" diagnostic))
              (should (string-search address diagnostic))
              (should-not (string-search root diagnostic))))
          (should (equal "work://plan.txt"
                         (plist-get (niwa-resource-execute
                                     (niwa-resource-prepare 'read "work://" context))
                                    :result)))
          (let ((roots (plist-get (niwa-resource-execute
                                   (niwa-resource-prepare 'grep "work://" context))
                                  :resource-search-roots)))
            (should (equal (list local) (mapcar (lambda (entry) (plist-get entry :path)) roots)))))
      (delete-directory root t))))

(niwa-deftest niwa-resource-execute/restricted ()
  ,test
  (test)
  :doc "checks current path policy again before delivering an authorized resource"
  (let* ((root (file-truename (make-temp-file "niwa-resource-freshness-" t)))
         (workspace (niwa-workspace--create :root root))
         (save-path (file-name-concat root ".niwa" "sessions" "own"))
         (session (niwa-session--create :workspace workspace :save-path save-path
                                        :source-text-p t))
         (path (file-name-concat save-path "local" "plan.txt"))
         attempt)
    (unwind-protect
        (progn
          (make-directory (file-name-directory path) t)
          (with-temp-file path (insert "Previously authorized"))
          (setq attempt (niwa-resource-prepare 'read "work://plan.txt" (list :session session)))
          (let* ((niwa-read-restriction-host-denials (list path))
                 (failure (should-error
                           (niwa-resource-execute attempt (lambda (&rest _) (ert-fail "Executor ran"))))))
            (should (string-search "Restricted read boundary" (error-message-string failure)))
            (should-not (string-search root (error-message-string failure)))))
      (niwa-resource-discard-attempts (list attempt))
      (delete-directory root t))))

(provide 'test-niwa-resource-restriction)
;;; test-niwa-resource-restriction.el ends here
