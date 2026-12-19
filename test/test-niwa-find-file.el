;;; test-niwa-find-file.el --- Find File integration tests -*- lexical-binding: t; -*-

;;; Commentary:

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-find-file)
(require 'niwa-workspace)

(niwa-deftest niwa-find-file-around ()
  ,test
  (test)
  :doc "stock Find File completes from the invoking workspace, with and without its prefill"
  (let* ((root (make-temp-file "niwa-find-" t))
         (dir (file-name-as-directory root))
         (file (file-name-concat root ".niwa" "shared" "two words.el"))
         (niwa-workspace-functions '(niwa-workspace--directory-workspace))
         (niwa-workspace--registry (make-hash-table :test #'equal))
         (file-name-history nil)
         (installed (advice-member-p #'niwa-find-file-around 'find-file))
         (handlers file-name-handler-alist)
         buffer)
    (unwind-protect
        (save-window-excursion
          (make-directory (file-name-directory file) t)
          (with-temp-file file (insert ";; first\n;; second\n"))
          (unless installed (advice-add 'find-file :around #'niwa-find-file-around))
          (dolist (prefill '(t nil))
            (with-temp-buffer
              (switch-to-buffer (current-buffer))
              (setq default-directory dir)
              (let* ((insert-default-directory prefill)
                     (completing-read-function
                      (lambda (_prompt table _pred _require initial &rest _)
                        (let* ((prefix (concat initial "workspace://work/"))
                               (partial (concat prefix "two"))
                               (completed (try-completion partial table)))
                          (should (equal completed (concat prefix "two%20words.el")))
                          (should (equal (all-completions partial table) '("two%20words.el")))
                          (should-not (find-file-name-handler "https://example.invalid/" 'file-name-completion))
                          (should-not (find-buffer-visiting file))
                          (should (zerop (hash-table-count niwa-workspace--registry)))
                          (concat completed ":2")))))
                (setq buffer (call-interactively #'find-file))
                (should (eq (current-buffer) buffer))
                (should (equal buffer-file-name file))
                (should (= (line-number-at-pos) 2))
                (should (derived-mode-p 'emacs-lisp-mode))
                (should-not buffer-read-only)
                (should (eq handlers file-name-handler-alist))
                (kill-buffer buffer)
                (clrhash niwa-workspace--registry)))))
      (unless installed (advice-remove 'find-file #'niwa-find-file-around))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-directory root t)))
  :doc "manuals are real, initially read-only files; revisiting preserves existing edits and access"
  (let* ((niwa-resource--source-dir (make-temp-file "niwa-find-docs-" t))
         (file (file-name-concat niwa-resource--source-dir "docs" "manual.md"))
         buffer)
    (unwind-protect
        (save-window-excursion
          (make-directory (file-name-directory file))
          (with-temp-file file (insert "first\nsecond\nthird\n"))
          (setq buffer (niwa-find-file-around #'find-file "niwa://docs/manual.md"))
          (should (equal buffer-file-name file))
          (should buffer-read-only)
          (read-only-mode -1)
          (insert "edit")
          (forward-line 1)
          (narrow-to-region (point) (point-max))
          (should (eq buffer (niwa-find-file-around #'find-file "niwa://docs/manual.md#L2-L3")))
          (should (looking-at-p "second"))
          (should (buffer-narrowed-p))
          (niwa-find-file-around #'find-file "niwa://docs/manual.md:1-2,3")
          (should-not (buffer-narrowed-p))
          (should (= 1 (line-number-at-pos)))
          (niwa-find-file-around #'find-file "niwa://docs/manual.md:2")
          (should (= 2 (line-number-at-pos)))
          (should-not buffer-read-only)
          (should (buffer-modified-p)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-directory niwa-resource--source-dir t)))
  :doc "ordinary buffers discover workspace resources without assuming a session"
  (let ((root (make-temp-file "niwa-find-root-" t)) shown)
    (unwind-protect
        (save-window-excursion
          (with-temp-buffer
            (setq-local niwa--workspace (niwa-workspace--create :root root))
            (should (equal (sort (mapcar #'car (niwa-resource-completions "workspace://" niwa--workspace)) #'string<)
                           '("workspace://work/" "workspace://worktrees/")))
            (niwa-find-file-around #'find-file "workspace://")
            (setq shown (get-buffer "*workspace://*"))
            (with-current-buffer shown
              (should (string-search root (buffer-string)))
              (should (string-search "workspace://work/" (buffer-string)))
              (should-not (string-search "workspace://requests/" (buffer-string))))
            (should-error (niwa-find-file-around #'find-file "workspace://history/") :type 'user-error)))
      (when (buffer-live-p shown) (kill-buffer shown))
      (delete-directory root t)))
  :doc "ordinary paths and foreign schemes pass through, rejected resources never fall back"
  (with-temp-buffer
    (dolist (name '("ordinary.txt" "ssh://host/path" "/ssh:host:/path" "*.el"))
      (should (equal (niwa-find-file-around #'list name t) (list name t))))
    (dolist (address '("niwa://docs/../other.md" "niwa://docs/missing-resource-987.md"
                       "sessions://current/work/private.md" "mcp://host/item"))
      (should-error (niwa-find-file-around #'list address) :type 'user-error))))

(provide 'test-niwa-find-file)
;;; test-niwa-find-file.el ends here
