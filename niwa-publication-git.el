;;; niwa-publication-git.el --- Host-side capture of a reviewed change -*- lexical-binding: t -*-

;;; Commentary:

;; Reads a local checkout with fixed `git' argument lists, never through a
;; shell and never with model-supplied options.  `niwa-publication-git-capture'
;; resolves the exact base and head commits, computes the diff the owner will
;; review, and writes an immutable `git bundle' of that range.  The host
;; publisher reads only the bundle; a later edit of the live checkout cannot
;; change what was approved.  Only local checkouts are supported.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defconst niwa-publication-git-max-diff (* 256 1024)
  "Largest diff, in bytes, that can be put in front of a reviewer.")

(defconst niwa-publication-git-max-commits 50
  "Most commits one publication may carry.")

(defun niwa-publication-git--run (directory &rest args)
  "Run git ARGS in DIRECTORY and return stdout; signal `user-error' on failure."
  (let ((default-directory (file-name-as-directory directory))
        (process-environment (append '("GIT_TERMINAL_PROMPT=0" "GIT_OPTIONAL_LOCKS=0"
                                       "GIT_PAGER=cat" "LC_ALL=C")
                                     process-environment)))
    (with-temp-buffer
      (let ((status (apply #'process-file "git" nil (list (current-buffer) nil) nil
                           "--no-pager" args)))
        (unless (eq status 0)
          (user-error "Git %s failed (exit %s)" (car args) status))
        (buffer-string)))))

(defun niwa-publication-git--rev (directory rev)
  "Return the commit id of REV in DIRECTORY, or nil."
  (condition-case nil
      (string-trim (niwa-publication-git--run directory "rev-parse" "--verify" "--quiet"
                                              (concat rev "^{commit}")))
    (user-error nil)))

(defun niwa-publication-git-valid-branch-p (branch)
  "Return non-nil if BRANCH is an acceptable `niwa/...' publication branch."
  (and (stringp branch)
       (string-match-p "\\`niwa/[A-Za-z0-9][A-Za-z0-9._-]*\\(/[A-Za-z0-9][A-Za-z0-9._-]*\\)*\\'" branch)
       (not (string-match-p "\\.\\.\\|\\.lock\\'\\|\\.\\'" branch))))

(defun niwa-publication-git-base (directory base-branch)
  "Return the commit id of BASE-BRANCH in DIRECTORY, preferring its `origin' tip."
  (or (niwa-publication-git--rev directory (concat "refs/remotes/origin/" base-branch))
      (niwa-publication-git--rev directory (concat "refs/heads/" base-branch))
      (user-error "Base branch %s is not present in this checkout" base-branch)))

(defun niwa-publication-git-capture (directory branch base-sha bundle-file)
  "Capture BRANCH's commits after BASE-SHA in DIRECTORY; write BUNDLE-FILE.
Return a plist with :head-sha :tree-sha :commits :stat :diff :diff-sha
:bundle-sha.  The checkout must be local, on BRANCH, with no tracked changes, so
that tests run there describe exactly the captured commit."
  (when (file-remote-p directory)
    (user-error "Publication needs a local checkout"))
  (unless (niwa-publication-git-valid-branch-p branch)
    (user-error "Branch must look like niwa/<name>"))
  (let* ((head (or (niwa-publication-git--rev directory (concat "refs/heads/" branch))
                   (user-error "No local branch %s" branch)))
         (run (apply-partially #'niwa-publication-git--run directory)))
    (unless (equal head (niwa-publication-git--rev directory "HEAD"))
      (user-error "Check out %s before staging; HEAD is elsewhere" branch))
    (unless (string-empty-p (funcall run "status" "--porcelain" "--untracked-files=no"))
      (user-error "Commit or discard tracked changes before staging"))
    (unless (and (not (equal base-sha head))
                 (zerop (let ((default-directory (file-name-as-directory directory)))
                          (process-file "git" nil nil nil "merge-base" "--is-ancestor" base-sha head))))
      (user-error "%s has no new commits on top of the base" branch))
    (let* ((commits (split-string (funcall run "rev-list" "--reverse" "--format=%h %s" "--no-commit-header"
                                           (format "%s..%s" base-sha head))
                                  "\n" t))
           (diff (funcall run "diff" "--no-color" "--no-ext-diff" "--no-textconv" "--binary"
                          base-sha head)))
      (when (> (length commits) niwa-publication-git-max-commits)
        (user-error "Too many commits to review (%d)" (length commits)))
      (when (> (string-bytes diff) niwa-publication-git-max-diff)
        (user-error "Diff is too large to review (%d bytes)" (string-bytes diff)))
      (make-directory (file-name-directory bundle-file) t)
      (set-file-modes (file-name-directory bundle-file) #o700)
      (funcall run "bundle" "create" (expand-file-name bundle-file)
               (format "%s..refs/heads/%s" base-sha branch))
      (set-file-modes bundle-file #o600)
      (list :head-sha head
            :tree-sha (string-trim (funcall run "rev-parse" (concat head "^{tree}")))
            :commits commits
            :stat (funcall run "diff" "--no-color" "--no-ext-diff" "--stat" base-sha head)
            :diff diff
            :diff-sha (secure-hash 'sha256 (encode-coding-string diff 'utf-8 t))
            :bundle-sha (with-temp-buffer
                          (set-buffer-multibyte nil)
                          (insert-file-contents-literally bundle-file)
                          (secure-hash 'sha256 (current-buffer)))))))

(provide 'niwa-publication-git)
;;; niwa-publication-git.el ends here
