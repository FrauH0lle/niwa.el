;;; test-niwa-system-overrides.el --- Project prompt delivery -*- lexical-binding: t -*-

;;; Commentary:
;; Compare the configured preview with the two offline engine offers.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-roster-test-support"))
(require 'niwa-hooks)
(require 'niwa-system)

(niwa-deftest niwa-system-overrides
  (:doc "a custom preset shows the approved system and tool changes it sends"
   :vars* ((niwa-user-dir (make-temp-file "niwa-user-prompts-" t)))
   :after-each (delete-directory niwa-user-dir t))
  (niwa-roster-test--with-engines
    (let* ((workspace (niwa-session-workspace session))
           (project (niwa-workspace-state-dir workspace))
           (relative "prompts/system/interactive-task-policy.md")
           (policy (file-name-concat project relative))
           (tool (file-name-concat project "prompts/tools/bash.md"))
           grants)
      (dolist (file (list policy tool))
        (make-directory (file-name-directory file) t)
        (with-temp-file file
          (insert "<!-- niwa: append sha256:" (make-string 64 ?0) " -->\n"
                  (if (equal file tool) "TOOL-SENTINEL" "SYSTEM-SENTINEL")))
        (push (list :workspace-id (niwa-hooks--workspace-id workspace) :prompt file
                    :hash (plist-get (niwa-hooks--config-snapshot file) :hash)) grants))
      (niwa-hooks--write-trust-db grants)
      (niwa-define-preset niwa-test-project :parents (,parent))
      (niwa-preset-apply 'niwa-test-project)
      (let* ((report (niwa-system--effective-prompt-report buffer))
             (sections (plist-get report :sections))
             (body (lambda (id) (plist-get (seq-find (lambda (row) (eq id (plist-get row :id))) sections) :body))))
        (should (string-search "SYSTEM-SENTINEL" (funcall body 'prompt)))
        (should (string-search "+SYSTEM-SENTINEL" (funcall body 'components)))
        (should (string-search "+TOOL-SENTINEL" (funcall body 'tools)))
        (dolist (section '(components tools))
          (should (string-search "Default updated" (funcall body section)))))
      (pcase-let ((`(,_ ,input ,_ ,schemas . ,_) (niwa-roster-test--turn "Hello" nil)))
        (should (string-search "SYSTEM-SENTINEL" input))
        (should (string-search "TOOL-SENTINEL" (prin1-to-string schemas))))
      (with-temp-file policy (insert "Unapproved replacement"))
      (should-not (string-match-p "Unapproved replacement\\|SYSTEM-SENTINEL"
                                  (niwa-system--effective-system-prompt)))))
  (parent) niwa-standard niwa-minimal)

(provide 'test-niwa-system-overrides)
;;; test-niwa-system-overrides.el ends here
