;;; test-niwa-find-file.el --- Find File integration tests -*- lexical-binding: t; -*-

;;; Commentary:

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-find-file)
(require 'niwa-view-markdown)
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
                          (should (test-completion completed table #'file-exists-p))
                          (should-not (test-completion (concat completed "x") table #'file-exists-p))
                          (should (equal (all-completions partial table) '("two%20words.el")))
                          (should-not (find-file-name-handler "https://example.invalid/" 'file-name-completion))
                          (should-not (find-buffer-visiting file))
                          (should (zerop (hash-table-count niwa-workspace--registry)))
                          (replace-regexp-in-string "workspace://" "WoRkSPace://" (concat completed ":2") t t)))))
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
          (narrow-to-region (point-min) (line-beginning-position 2))
          (niwa-find-file-around #'find-file "niwa://docs/manual.md:3")
          (should (looking-at-p "third"))
          (should-not buffer-read-only)
          (should (buffer-modified-p)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-directory niwa-resource--source-dir t)))
  :doc "citations from a dedicated window move only the destination point"
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "source text")
      (goto-char (point-min))
      (let ((source (selected-window)))
        (split-window-below)
        (set-window-dedicated-p source t)
        (with-temp-buffer
          (insert "first\nsecond")
          (let ((target (current-buffer)))
            (with-current-buffer (window-buffer source)
              (cl-letf (((symbol-function 'niwa-view--display-resource) (lambda (&rest _) target)))
                (niwa-find-file-around #'find-file "niwa://docs/index.md:2")))
            (should (eq target (window-buffer (selected-window))))
            (should (= (window-point source) 1))
            (should (= (window-point) 7)))))))
  :doc "ordinary buffers discover workspace resources without assuming a session"
  (let ((root (make-temp-file "niwa-find-root-" t)) shown)
    (unwind-protect
        (save-window-excursion
          (with-temp-buffer
            (setq-local niwa--workspace (niwa-workspace--create :root root))
            (should (equal (sort (mapcar #'car (niwa-resource-completions "workspace://" niwa--workspace)) #'string<)
                           '("workspace://work/" "workspace://worktrees/")))
            (cl-letf (((symbol-function 'display-buffer) (lambda (buf &rest _) (setq shown buf))))
              (niwa-find-file-around #'find-file "workspace://"))
            (with-current-buffer shown
              (should (string-search root (buffer-string)))
              (should (string-search "workspace://work/" (buffer-string)))
              (should-not (string-search "workspace://requests/" (buffer-string))))
            (should-error (niwa-find-file-around #'find-file "workspace://history/") :type 'user-error)))
      (when (buffer-live-p shown) (kill-buffer shown))
      (delete-directory root t)))
  :doc "subdirectories show the canonical listing instead of opening Dired"
  (let* ((root (make-temp-file "niwa-find-nested-" t))
         (dir (file-name-concat root ".niwa" "shared" "nested")) shown)
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--workspace (niwa-workspace--create :root root))
          (make-directory dir t)
          (with-temp-file (file-name-concat dir "a b.md") (insert "# Heading\n"))
          (cl-letf (((symbol-function 'display-buffer) (lambda (buf &rest _) (setq shown buf))))
            (niwa-find-file-around #'find-file "workspace://work/nested/"))
          (with-current-buffer shown
            (should (derived-mode-p 'special-mode))
            (should (string-search "workspace://work/nested/a%20b.md" (buffer-string)))
            (should (string-search "heading=Heading" (buffer-string)))))
      (when (buffer-live-p shown) (kill-buffer shown))
      (delete-directory root t)))
  :doc "remote completion retains static workspace choices without detecting a remote project"
  (with-temp-buffer
    (let ((default-directory "/ssh:example.invalid:/project/")
          (niwa-workspace-functions (list (lambda () (ert-fail "Probed remote workspace"))))
          (niwa-find-file--origin (current-buffer))
          (niwa-find-file--directory "")
          (niwa-find-file--workspace nil)
          (niwa-find-file--candidates nil))
      (dolist (cached (list nil (niwa-workspace--create :root default-directory)))
        (setq-local niwa--workspace cached)
        (should (equal (sort (niwa-find-file--handler 'file-name-all-completions "" "workspace://") #'string<)
                       '("work/" "worktrees/")))
        (should (eq cached niwa-find-file--workspace)))))
  :doc "non-root callers cannot open private requests through Find File"
  (with-temp-buffer
    (setq-local niwa--session (niwa-session--create :workspace (niwa-workspace--create :root default-directory))
                niwa--current-request (niwa-request--create :session niwa--session :origin "/root/worker"))
    (should (string-search "Private requests are available only to /root"
                           (error-message-string
                            (should-error (niwa-find-file-around #'find-file "workspace://requests/")
                                          :type 'user-error)))))
  :doc "recursive previews count directories against their budget without truncating Read"
  (let* ((root (make-temp-file "niwa-find-preview-" t))
         (dir (file-name-concat root "local" "nested"))
         (session (niwa-session--create :workspace (niwa-workspace--create :root root)
                                        :session-id "owner" :save-path root))
         (address "sessions://current/work/"))
    (unwind-protect
        (progn
          (make-directory dir t)
          (with-temp-file (file-name-concat dir "note.md") (insert "text"))
          (with-temp-file (file-name-concat dir "second.md") (insert "more"))
          (dolist (base (list address (concat address "nested/")))
            (should-error (niwa-resource-execute
                           (niwa-resource-prepare 'read base (list :session session :preview-limit 1)) #'cons)
                          :type 'niwa-resource-unavailable))
          (dolist (limit '(nil 3))
            (let* ((context (list :session session :preview-limit limit))
                   (result (niwa-resource-execute (niwa-resource-prepare 'read address context))))
              (should (string-search "work/nested/note.md" (plist-get result :result))))))
      (delete-directory root t)))
  :doc "nested output previews name logical logs, never spool storage"
  (let* ((root (make-temp-file "niwa-find-output-" t))
         (dir (file-name-concat root "tool-results" "logs")) shown)
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session (niwa-session--create :session-id "owner" :save-path root))
          (make-directory dir t)
          (dolist (name '("kept.log.gz" ".niwa-spool-secret"))
            (write-region "" nil (file-name-concat dir name) nil 'silent))
          (cl-letf (((symbol-function 'display-buffer) (lambda (buf &rest _) (setq shown buf))))
            (niwa-find-file-around #'find-file "sessions://current/executions/output/logs/"))
          (with-current-buffer shown
            (should (equal (buffer-string) "sessions://owner/executions/output/logs/kept.log"))
            (should (button-at (point-min)))))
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
