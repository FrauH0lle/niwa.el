;;; test-niwa-resource-work.el -- Working files and memory writes -*- lexical-binding: t -*-

;;; Commentary:

;; Exercises project ownership and native patch transactions with real files.

;;; Code:

(require 'niwa-change)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-resource)
(require 'niwa-resource-capf)
(require 'niwa-system)

(require 'niwa-tool-patch)
(require 'niwa-tool-permission)
(require 'niwa-journal-evidence)

(niwa-deftest niwa-resource-session-work-p ()
  ,test
  (test)
  :doc "distinguishes session files from shared, memory, roots and ordinary paths"
  (progn
    (should (niwa-resource-session-work-p "sessions://current/plans/current.md"))
    (should (niwa-resource-session-work-p "sessions://current/work/sharedness.md"))
    (dolist (address '(nil "notes.md" "sessions://current/work/" "workspace://work/"
                          "workspace://work/decision.md" "memory://local-niwa/topic.md"))
      (should-not (niwa-resource-session-work-p address)))))

(niwa-deftest niwa-resource-work-shared-directory ()
  ,test
  (test)
  :doc "is workspace-owned, lazy, and preserves a remote target prefix"
  (let* ((root (make-temp-file "niwa-work-layout-" t))
         (workspace (niwa-workspace--create :root root)))
    (unwind-protect
        (progn
          (should (equal (file-name-concat root ".niwa" "shared")
                         (niwa-resource-work-shared-directory workspace)))
          (should-not (file-exists-p (file-name-concat root ".niwa")))
          (should-not (niwa-resource-work-shared-directory nil))
          (setf (niwa-workspace-root workspace) "/ssh:example.invalid:/project")
          (should (equal "/ssh:example.invalid:/project/.niwa/shared"
                         (niwa-resource-work-shared-directory workspace))))
      (delete-directory root t))))

(niwa-deftest niwa-resource-execute/shared-work ()
  ,test
  (test)
  :doc "shared files cross session working directories and survive session deletion"
  (let* ((root (make-temp-file "niwa-work-ownership-" t))
         (workspace (niwa-workspace--create :root root))
         (save-path (file-name-concat root "session-a"))
         (first (niwa-session--create :session-id "first" :workspace workspace :save-path save-path))
         (second (niwa-session--create :session-id "second"
                  :workspace workspace
                  :working-directory (file-name-concat root ".worktrees" "feature")))
         (shared (niwa-resource-work-shared-directory workspace))
         (address "workspace://work/build-decision.md"))
    (unwind-protect
        (progn
          (make-directory (file-name-concat save-path "local" "plans") t)
          (with-temp-file (file-name-concat save-path "local" "plans" "current.md")
            (insert "# Current plan\n"))
          (make-directory shared t)
          (with-temp-file (file-name-concat shared "build-decision.md")
            (insert "User correction: never deploy this branch.\n"))
          (dolist (session (list first second))
            (should
             (equal "User correction: never deploy this branch.\n"
                    (niwa-resource-execute
                     (niwa-resource-prepare 'read address (list :session session))
                     (lambda (path _)
                       (with-temp-buffer (insert-file-contents path) (buffer-string)))))))
          (let ((listing (plist-get
                          (niwa-resource-execute
                           (niwa-resource-prepare 'read "sessions://current/work/" (list :session first)))
                          :result))
                (snapshot (niwa-journal-evidence-notes second)))
            (should-not (string-search "current.md" listing))
            (should-not (string-search address listing))
            (should (string-search "sessions://first/plans/current.md"
                                   (plist-get (niwa-resource-execute
                                               (niwa-resource-prepare 'read "sessions://current/plans/"
                                                                      (list :session first))) :result)))
            ;; Consolidation reviews shared files directly, not through capture.
            (should-not (string-search address snapshot)))
          (let ((roots (plist-get
                        (niwa-resource-execute
                         (niwa-resource-prepare 'grep "sessions://current/work/" (list :session first)))
                        :resource-search-roots)))
            (should (= 1 (length roots)))
            (should (equal '("sessions://first/work/")
                           (mapcar (lambda (entry) (or (plist-get entry :address-prefix) (plist-get entry :address))) roots))))
          (with-temp-buffer
            (setq-local niwa--session second)
            (insert "workspace://work/")
            (should (member address (nth 2 (niwa-resource-capf)))))
          (delete-directory save-path t)
          (should (file-exists-p (file-name-concat shared "build-decision.md")))
          (let* ((other (niwa-workspace--create :root (file-name-concat root "other")))
                 (context (list :workspace other)))
            (niwa-resource-execute
             (niwa-resource-prepare 'read address context)
             (lambda (path _) (should-not (file-exists-p path))))))
      (delete-directory root t)))
  :doc "shared listings encode names into addresses that read can follow"
  (let* ((root (make-temp-file "niwa-work-listing-" t))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace))
         (context (list :session session))
         (shared (niwa-resource-work-shared-directory workspace))
         (path (file-name-concat shared "notes one" "a#b%\u754c.md"))
         (address "workspace://work/notes%20one/a%23b%25%E7%95%8C.md"))
    (unwind-protect
        (progn
          (make-directory (file-name-directory path) t)
          (with-temp-file path (insert "Shared lesson\n"))
          (let ((listing (plist-get
                          (niwa-resource-execute
                           (niwa-resource-prepare 'read "workspace://work/" context))
                          :result)))
            (should (member address (mapcar (lambda (line) (car (split-string line "\t")))
                                           (split-string listing "\n"))))
            (should
             (equal "Shared lesson\n"
                    (niwa-resource-execute
                     (niwa-resource-prepare 'read address context)
                     (lambda (file _)
                       (with-temp-buffer
                         (insert-file-contents file)
                         (buffer-string))))))))
      (delete-directory root t))))

(niwa-deftest niwa-resource-attempt-write-path ()
  ,test
  (test)
  :doc "captures real write authority and rejects rebound roots and root-only targets"
  (let* ((root (make-temp-file "niwa-work-authority-" t))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace))
         (context (list :session session))
         (niwa-memory-dirs '(".niwa/memory"))
         (niwa-resource-attempts-cell (list nil)))
    (unwind-protect
        (progn
          (dolist (address '("workspace://work/" "sessions://current/work/" "memory://"
                             "memory://local-niwa/" "sessions://owner/executions/output/x" "memory://journal/"))
            (should-error (niwa-resource-prepare 'apply-patch address context)))
          (dolist (entry '(("workspace://work/note.md" ".niwa/shared/note.md")
                           ("memory://local-niwa/topic.md" ".niwa/memory/topic.md")))
            (let ((attempt (niwa-resource-prepare 'apply-patch (car entry) context)))
              (should (equal (file-name-concat root (cadr entry))
                             (niwa-resource-attempt-write-path attempt)))
              (setf (niwa-workspace-root workspace) (file-name-concat root "rebound"))
              (should-error (niwa-resource-execute attempt #'ignore))
              (setf (niwa-workspace-root workspace) root)))
          (should-not (file-exists-p (file-name-concat root ".niwa"))))
      (niwa-resource-discard-attempts (car niwa-resource-attempts-cell))
      (delete-directory root t))))

(niwa-deftest niwa-tool-patch-prepare-resources/shared-memory ()
  ,test
  (test)
  :doc "resolves shared notes through the tool call's session from any buffer"
  (let* ((root (make-temp-file "niwa-shared-session-" t))
         (session (niwa-session--create
                   :workspace (niwa-workspace--create :root root)))
         (niwa-resource-attempts-cell (list nil)))
    (unwind-protect
        (with-temp-buffer
          (should-not (bound-and-true-p niwa--session))
          (should (equal (file-name-concat root ".niwa/shared/note.md")
                         (plist-get (car (plist-get
                                          (niwa-tool-patch-prepare-resources
                                           (niwa-tool-patch-parse
                                            "*** Begin Patch\n*** Add File: workspace://work/note.md\n+Note\n*** End Patch")
                                           session)
                                          :operations))
                                    :permission-path))))
      (niwa-resource-discard-attempts (car niwa-resource-attempts-cell))
      (delete-directory root t)))
  :doc "memory is writable under the default protected paths"
  (let* ((root (make-temp-file "niwa-memory-write-" t))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace))
         (niwa-memory-dirs '(".niwa/memory"))
         (niwa-protected-paths
          (eval (car (get 'niwa-protected-paths 'standard-value)) t))
         (niwa-resource-attempts-cell (list nil)))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session default-directory (file-name-as-directory root))
          (let* ((proposal
                  (niwa-tool-patch-prepare-resources
                   (niwa-tool-patch-parse
                    "*** Begin Patch\n*** Add File: memory://local-niwa/lesson.md\n+Remember this\n*** End Patch")))
                 (physical (plist-get (car (plist-get proposal :operations)) :permission-path)))
            (should (equal (file-name-concat root ".niwa/memory/lesson.md") physical))
            (should-not (niwa-permission-rules-path-protected-p physical nil 'write))
            (niwa-tool-patch--materialize-resources proposal)
            (niwa-change-commit (niwa-tool-patch-planned-changes proposal))
            (should (equal "Remember this\n"
                           (with-temp-buffer (insert-file-contents physical)
                                             (buffer-string))))))
      (niwa-resource-discard-attempts (car niwa-resource-attempts-cell))
      (delete-directory root t)))
  :doc "creates, updates, moves and deletes memory and shared files with native patches"
  (let* ((root (make-temp-file "niwa-work-patches-" t))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace))
         (niwa-memory-dirs '(".niwa/memory"))
         (niwa-resource-attempts-cell (list nil)))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session default-directory (file-name-as-directory root))
          (dolist (address '("workspace://work/decision.md" "memory://local-niwa/lesson.md"))
            (let* ((proposal
                    (niwa-tool-patch-prepare-resources
                     (niwa-tool-patch-parse
                      (format "*** Begin Patch\n*** Add File: %s\n+original\n*** End Patch" address))))
                   (operation (car (plist-get proposal :operations)))
                   (physical (plist-get operation :permission-path)))
              (should-not (plist-get proposal :session-only-p))
              (should (equal (list physical)
                             (niwa-tool-permission-paths nil nil (list :patch-proposal proposal))))
              (should-not (file-exists-p physical))
              (let ((niwa-protected-paths (list (cons physical 'inaccessible)))
                    failure)
                (niwa-tool-permission-step
                 (list :tool (niwa-tool-ensure "apply-patch") :session session
                       :patch-proposal proposal)
                 (lambda (_) (ert-fail "Protected patch unexpectedly advanced"))
                 (lambda (reason &rest _) (setq failure reason)))
                (should (string-search "Protected state" failure)))
              (should (equal (concat "Denied: " address)
                             (niwa-tool-patch-sanitize-error
                              (concat "Denied: " physical) proposal)))
              (niwa-tool-patch--materialize-resources proposal)
              (niwa-change-commit (niwa-tool-patch-planned-changes proposal))
              (should (file-exists-p physical))
              (let* ((updated
                      (niwa-tool-patch-prepare-resources
                       (niwa-tool-patch-parse
                        (format "*** Begin Patch\n*** Update File: %s\n*** Move to: %s.moved\n@@\n-original\n+corrected\n*** End Patch"
                                address address)))))
                (niwa-tool-patch--materialize-resources updated)
                (niwa-change-commit (niwa-tool-patch-planned-changes updated))
                (should-not (file-exists-p physical))
                (should (equal "corrected\n" (with-temp-buffer
                                              (insert-file-contents (concat physical ".moved"))
                                              (buffer-string)))))
              (let ((deleted
                     (niwa-tool-patch-prepare-resources
                      (niwa-tool-patch-parse
                       (format "*** Begin Patch\n*** Delete File: %s.moved\n*** End Patch" address)))))
                (niwa-tool-patch--materialize-resources deleted)
                (niwa-change-commit (niwa-tool-patch-planned-changes deleted))
                (should-not (file-exists-p (concat physical ".moved"))))))
          (should-not (niwa-session-save-path session)))
      (niwa-resource-discard-attempts (car niwa-resource-attempts-cell))
      (delete-directory root t))))

(niwa-deftest niwa-resource-attempt-write-check ()
  ,test
  (test)
  :doc "invalidates a reviewed patch after root rebinding, including move destinations"
  (let* ((root (make-temp-file "niwa-work-review-" t))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace))
         (niwa-memory-dirs '(".niwa/memory")))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session default-directory (file-name-as-directory root))
          (dolist (address '("workspace://work/decision.md" "memory://local-niwa/lesson.md"))
            (let* ((proposal (niwa-tool-patch-prepare-resources
                              (niwa-tool-patch-parse
                               (format "*** Begin Patch\n*** Add File: %s\n+reviewed\n*** End Patch" address))))
                   (changes (niwa-tool-patch-planned-changes
                             (niwa-tool-patch--materialize-resources proposal))))
              (setf (niwa-workspace-root workspace) (file-name-concat root "retargeted"))
              (should-error (niwa-tool-patch-planned-changes proposal))
              (should-error (niwa-change-commit changes))
              (should-not (file-exists-p (plist-get (car changes) :path)))
              (setf (niwa-workspace-root workspace) root)))
          (with-temp-file (file-name-concat root "source.txt") (insert "source\n"))
          (let* ((proposal (niwa-tool-patch-prepare-resources
                            (niwa-tool-patch-parse
                             "*** Begin Patch\n*** Update File: source.txt\n*** Move to: workspace://work/moved.txt\n*** End Patch")))
                 (changes (niwa-tool-patch-planned-changes
                           (niwa-tool-patch--materialize-resources proposal))))
            (setf (niwa-workspace-root workspace) (file-name-concat root "retargeted"))
            (should-error (niwa-change-commit changes))
            (should (file-exists-p (file-name-concat root "source.txt")))))
      (delete-directory root t)))

  :doc "rejects a swapped ancestor symlink even when the configured root text is unchanged"
  (let* ((root (make-temp-file "niwa-memory-review-link-" t))
         (first (file-name-concat root "first"))
         (second (file-name-concat root "second"))
         (link (file-name-concat root "linked"))
         (workspace (niwa-workspace--create :root root))
         (niwa-memory-dirs (list (file-name-concat link "memory")))
         (niwa-resource-attempts-cell (list nil)))
    (unwind-protect
        (progn
          (make-directory first)
          (make-directory second)
          (make-symbolic-link first link)
          (let* ((memory-root (car (niwa-system--memory-roots workspace)))
                 (address (concat "memory://" (niwa-resource-memory-root-key memory-root) "/note.md"))
                 (attempt (niwa-resource-prepare 'apply-patch address (list :workspace workspace)))
                 (check (niwa-resource-attempt-write-check attempt)))
            (should (funcall check))
            (delete-file link)
            (make-symbolic-link second link)
            (should-error (funcall check))))
      (niwa-resource-discard-attempts (car niwa-resource-attempts-cell))
      (delete-directory root t))))

(niwa-deftest niwa-resource-capf/work ()
  ,test
  (test)
  :doc "reserves only the shared component and completes similarly named session files"
  (let* ((root (make-temp-file "niwa-work-capf-" t))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace :save-path root)))
    (unwind-protect
        (progn
          (make-directory (file-name-concat root "local" "shared-notes") t)
          (with-temp-file (file-name-concat root "local" "sharedness.md") (insert "local"))
          (with-temp-buffer
            (setq-local niwa--session session)
            (insert "sessions://current/work/shared")
            (let ((candidates (nth 2 (niwa-resource-capf))))
              (should-not (member "workspace://work/" candidates))
              (should (member "sessions://current/work/sharedness.md" candidates))
              (should (member "sessions://current/work/shared-notes/" candidates)))))
      (delete-directory root t))))

(provide 'test-niwa-resource-work)
;;; test-niwa-resource-work.el ends here
