;;; test-niwa-workspace-snapshot.el --- Private workspace Git fixtures -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the capture boundary with real project and private Git stores.

;;; Code:

(require 'niwa-session-test-support
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-session-test-support"))
(require 'niwa-session-rewind-review)
(require 'niwa-workspace-snapshot)

(defmacro niwa-snapshot-test--with-repo (&rest body)
  "Run BODY in a Git fixture with a session in a subdirectory workspace."
  (declare (indent 0))
  `(progn
     (unless (executable-find "git") (ert-skip "Git is unavailable"))
     (pcase-let* ((`(,workspace . ,project) (test-niwa-session-persistence--make-tempdir-workspace))
                  (root (file-name-as-directory (file-name-concat project "sub")))
                  (niwa-workspace-snapshot-directory (make-temp-file "niwa-snapshot-store-" t))
                  (niwa-workspace-snapshot--deadline (+ (float-time) 10))
                  (default-directory root)
                  (session (niwa-session-create "main" workspace root)))
       (unwind-protect
           (progn
             (make-directory root)
             (setf (niwa-workspace-root workspace) root)
             (niwa-workspace-snapshot--git project nil nil "init" "-q" "--template=")
             (niwa-workspace-snapshot--git project nil nil "config" "core.excludesFile"
                                           (file-name-concat project "excludes"))
             (write-region "/sub/global.txt\n" nil "../excludes" nil 'silent)
             (write-region "/sub/ignored.txt\n" nil "../.gitignore" nil 'silent)
             ,@body)
         (delete-directory project t)
         (delete-directory niwa-workspace-snapshot-directory t)))))

(niwa-deftest niwa-workspace-snapshot--git
  (:doc "Git reentered during a snapshot write sees the caller's repository and author")
  (niwa-snapshot-test--with-repo
    (write-region "snapshot" nil "snapshot.txt" nil 'silent)
    (let ((default-directory (file-name-as-directory (file-name-concat project "caller")))
          (process-environment (cl-remove-if (lambda (entry) (string-prefix-p "GIT_" entry))
                                             process-environment))
          (send (symbol-function 'process-send-string))
          observed)
      (make-directory default-directory)
      (niwa-workspace-snapshot--git default-directory nil nil "init" "-q" "--template=")
      (write-region "tracked" nil "tracked.txt" nil 'silent)
      (niwa-workspace-snapshot--git default-directory nil nil "add" "tracked.txt")
      (setenv "GIT_AUTHOR_NAME" "Project author")
      ;; A full pipe dispatches callbacks here. Force that order even for tiny writes.
      (cl-letf (((symbol-function 'process-send-string)
                 (lambda (process text)
                   (when (and niwa-workspace-snapshot--index (not observed))
                     (setq observed (list (getenv "GIT_AUTHOR_NAME")
                                          (process-lines "git" "ls-files"))))
                   (funcall send process text))))
        (should (niwa-workspace-snapshot-capture session)))
      (should (equal observed '("Project author" ("tracked.txt")))))))

(niwa-deftest niwa-workspace-snapshot-publish
  (:doc "Never write ignored or out-of-workspace receipt bytes as private Git objects")
  (niwa-snapshot-test--with-repo
    (write-region "before\n" nil "kept.txt" nil 'silent)
    (write-region "secret before\n" nil "ignored.txt" nil 'silent)
    (let* ((before (niwa-workspace-snapshot-capture session))
           (store (niwa-workspace-snapshot--store (car before)))
           (pair (cons (list :bytes "secret before\n") (list :bytes "secret after\n")))
           (oid (string-trim (niwa-workspace-snapshot--git
                              root store "secret before\n\0secret after\n" "hash-object" "--stdin"))))
      (write-region "after\n" nil "kept.txt" nil 'silent)
      (write-region "secret after\n" nil "ignored.txt" nil 'silent)
      (should (niwa-workspace-snapshot-publish
               before (niwa-workspace-snapshot-capture session) "receipt-test"
               (list (cons (expand-file-name "ignored.txt") pair)
                     (cons (expand-file-name "../outside.txt") pair))))
      (should-error (niwa-workspace-snapshot--git root store nil "cat-file" "-e" oid))
      (should (equal '("kept.txt")
                     (mapcar (lambda (change) (file-name-nondirectory (car change)))
                             (cdr (niwa-workspace-snapshot-changes session "receipt-test"))))))))

(niwa-deftest niwa-workspace-snapshot--files
  (:doc "Use the parent repository's ignores and omit hard links, including tracked ones")
  (niwa-snapshot-test--with-repo
    (dolist (name '("keep.txt" "ignored.txt" "global.txt" "linked.txt"))
      (write-region name nil name nil 'silent))
    (niwa-workspace-snapshot--git project nil nil "add" "-f" "sub/ignored.txt" "sub/linked.txt")
    (add-name-to-file "linked.txt" "../link-target.txt")
    (let* ((capture (niwa-workspace-snapshot-capture session))
           (store (niwa-workspace-snapshot--store (car capture))))
      (should (equal "keep.txt\0" (niwa-workspace-snapshot--git
                                   root store nil "ls-tree" "--name-only" "-z" (cdr capture)))))))

(niwa-deftest niwa-session-rewind-review--candidate
  (:doc "Hold a file when a saved change already restored the recorded tool hunk")
  (niwa-snapshot-test--with-repo
    (let* ((path (expand-file-name "mixed.txt"))
           (before "tool=old\ncontext\nshell=old\n")
           (after "tool=old\ncontext\nshell=new\n"))
      (write-region after nil path nil 'silent)
      (let ((row (niwa-session-rewind-review--candidate
                  1 (list path "M" before after "100644" "100644"
                          (list before "tool=new\ncontext\nshell=old\n")))))
        (should (equal "Other changes overlap the recorded tool edit" (plist-get row :reason)))
        (should-not (plist-get row :after))))))

(niwa-deftest niwa-workspace-snapshot-available-p
  (:doc "Find packed changed refs without counting an unchanged checkpoint as reviewable")
  (niwa-snapshot-test--with-repo
    (write-region "before\n" nil "file.txt" nil 'silent)
    (let* ((before (niwa-workspace-snapshot-capture session))
           (store (niwa-workspace-snapshot--store (car before))))
      (write-region "after\n" nil "file.txt" nil 'silent)
      (let ((after (niwa-workspace-snapshot-capture session)))
        (should (niwa-workspace-snapshot-publish before after "changed"))
        (should (niwa-workspace-snapshot-publish after after "same")))
      (setf (niwa-session-prompt-index session)
            '((1 (:cum-turn 1 :fork-point-id "changed") (:cum-turn 2 :fork-point-id "same"))))
      (niwa-workspace-snapshot--git root store nil "pack-refs" "--all" "--prune")
      (should-not (file-exists-p (file-name-concat store (niwa-workspace-snapshot--ref "changed"))))
      (should (niwa-workspace-snapshot-available-p session 1))
      (should-not (niwa-workspace-snapshot-available-p session 2))
      (should (= 2 (length (niwa-workspace-snapshot-changes session "changed"))))
      (should (equal '(t) (niwa-workspace-snapshot-changes session "same"))))))

(provide 'test-niwa-workspace-snapshot)
;;; test-niwa-workspace-snapshot.el ends here
