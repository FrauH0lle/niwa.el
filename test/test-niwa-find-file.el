;;; test-niwa-find-file.el --- Find File integration tests -*- lexical-binding: t; -*-

;;; Commentary:

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'orderless)
(require 'niwa-find-file)
(require 'niwa-journal-store)
(require 'niwa-tool-fs-read)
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
          (write-region "" nil (file-name-concat root ".niwa" "shared" "other.el") nil 'silent)
          (unless installed (advice-add 'find-file :around #'niwa-find-file-around))
          (dolist (case '((t) (nil) (t . root) (nil . root)))
            (with-temp-buffer
              (switch-to-buffer (current-buffer))
              (setq default-directory dir)
              (let* ((insert-default-directory (car case))
                     (completing-read-function
                      (lambda (_prompt table _pred _require initial &rest _)
                        ;; From the root, like TRAMP methods; after a prefill, `//' restarts at `/'.
                        (let* ((start (if (cdr case) (concat initial "/") initial))
                               (prefix (concat start "workspace://work/"))
                               (partial (concat prefix "two"))
                               (completed (try-completion partial table)))
                          (when (cdr case)
                            (should (member "workspace://" (all-completions start table)))
                            (should (member "tmp/" (all-completions start table)))
                            (should (equal (concat start "workspace://") (try-completion (concat start "worksp") table)))
                            (let* ((completion-styles '(orderless))
                                   (input (concat start "works"))
                                   (all (completion-all-completions input table #'file-exists-p (length input))))
                              (setcdr (last all) nil)
                              (should (member "workspace://" (mapcar #'substring-no-properties all)))))
                          (should (equal completed (concat prefix "two%20words.el")))
                          (should (test-completion completed table #'file-exists-p))
                          (should-not (test-completion (concat completed "x") table #'file-exists-p))
                          (should (equal (all-completions partial table) '("two%20words.el")))
                          ;; Orderless, as under vertico, filters through `completion-regexp-list'.
                          (let* ((completion-styles '(orderless))
                                 (completion-category-overrides nil)
                                 (all (completion-all-completions partial table #'file-exists-p (length partial))))
                            (setcdr (last all) nil)
                            (should (equal (mapcar #'substring-no-properties all) '("two%20words.el"))))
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
  :doc "plan drafts visit their file in its mode, editable by their owner, reusing the buffer"
  (let* ((root (make-temp-file "niwa-find-plan-" t))
         (plan (file-name-concat root "local" "plans" "plan.org"))
         (session (niwa-session--create :workspace (niwa-workspace--create :root root)
                                        :session-id "owner" :save-path root))
         buffer)
    (unwind-protect
        (save-window-excursion
          (make-directory (file-name-directory plan) t)
          (with-temp-file plan (insert "* Plan\n"))
          (with-temp-buffer
            (setq-local niwa--session session)
            (let ((origin (current-buffer)))
              (setq buffer (niwa-find-file-around #'find-file "sessions://current/plans/plan.org"))
              (should (equal (buffer-file-name buffer) plan))
              (should (eq 'org-mode (buffer-local-value 'major-mode buffer)))
              (should-not (buffer-local-value 'buffer-read-only buffer))
              (with-current-buffer origin
                (should (eq buffer (niwa-view--visit-resource "sessions://owner/plans/plan.org")))))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-directory root t)))
  :doc "virtual previews take the first plain mode their name selects, stay read-only and reuse their buffer"
  (let* ((root (make-temp-file "niwa-find-journal-" t))
         (niwa-journal-max-age-days nil)
         ;; A polymode-style dispatcher and image-mode would replace the preview text.
         (auto-mode-alist (append '(("\\.md\\'" . niwa-test-poly-markdown-mode) ("\\.md\\'" . image-mode)
                                    ("\\.md\\'" . text-mode))
                                  auto-mode-alist))
         (file (plist-get (niwa-journal-store-publish-digest
                           root (list :capture-id (make-string 64 ?a) :session "source-session"
                                      :session-name "Source" :workspace (make-string 64 ?b)
                                      :trigger 'session-end :segment 1 :source-revision (make-string 64 ?c)
                                      :turns '(1) :turn-ids (list (make-string 64 ?d))
                                      :created "2026-09-07T12:00:00Z" :model "provider:model")
                           "## Done\n- Observed: The journal preview opened (turn 1).\n\n## Learned\n- none\n\n## Surprised\n- none\n\n## Unfinished\n- none")
                          :file))
         (address (concat "memory://journal/" (niwa-resource-encode-component file)))
         (name (format "*%s*" address))
         preview)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-test-poly-markdown-mode)
                   (lambda () (interactive) (ert-fail "Previewed through a polymode dispatcher"))))
         (save-window-excursion
          (with-temp-buffer
            (setq-local niwa--workspace (niwa-workspace--create :type 'project :id root :root root :name "journal"))
            (dotimes (_ 2) (niwa-find-file-around #'find-file address))
            (setq preview (get-buffer name))
            (should-not (get-buffer (concat name "<2>")))
            (with-current-buffer preview
              (should (eq 'text-mode major-mode))
              (should buffer-read-only)
              (should view-mode)
              (should (eq 'View-quit (key-binding "q")))
              (should (string-search "The journal preview opened" (buffer-string))))
            ;; Quitting keeps `q' for the next visit of the live buffer.
            (select-window (display-buffer preview))
            (View-quit)
            (switch-to-buffer preview)
            (should view-mode)
            (should buffer-read-only)
            (should (eq 'View-quit (key-binding "q"))))))
      (when (buffer-live-p preview) (kill-buffer preview))
      (delete-directory root t)))
  :doc "a stale load into a reused preview drops its result; the newest load wins"
  (let* ((root (make-temp-file "niwa-find-stale-" t)) loads shown)
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--workspace (niwa-workspace--create :root root))
          (make-directory (file-name-concat root ".niwa" "shared" "nested") t)
          (cl-letf (((symbol-function 'display-buffer) (lambda (buf &rest _) (setq shown buf)))
                    ((symbol-function 'niwa-tool-fs-read-resource-directory)
                     (lambda (_path _address k &optional _fail) (push k loads))))
            (dotimes (_ 2) (niwa-find-file-around #'find-file "workspace://work/nested/")))
          (funcall (car loads) "newest")
          (funcall (cadr loads) "stale")
          (with-current-buffer shown
            (should (derived-mode-p 'special-mode))
            (should (equal "newest" (buffer-string)))))
      (when (buffer-live-p shown) (kill-buffer shown))
      (delete-directory root t)))
  :doc "bare roots with descendants complete like directories and still open"
  (with-temp-buffer
    (setq-local niwa--session (niwa-session--create :session-id "owner"
                                                    :workspace (niwa-workspace--create :root default-directory)))
    (let ((niwa-find-file--origin (current-buffer))
          (niwa-find-file--workspace nil)
          (niwa-find-file--candidates nil))
      (should (equal '("current/") (niwa-find-file--handler 'file-name-all-completions "cu" "sessions://")))
      (should (equal "current/" (niwa-find-file--handler 'file-name-completion "cur" "sessions://")))
      (should (niwa-find-file--handler 'file-exists-p "sessions://current/"))
      (should (member "plans/" (niwa-find-file--handler 'file-name-all-completions "" "sessions://current/"))))
    (let (visited)
      (cl-letf (((symbol-function 'niwa-view--visit-resource) (lambda (address &rest _) (setq visited address))))
        (niwa-find-file-around #'find-file "sessions://current/"))
      (should (equal "sessions://current" visited))))
  :doc "remote completion retains static workspace choices without detecting a remote project"
  (with-temp-buffer
    (let ((default-directory "/ssh:example.invalid:/project/")
          (niwa-workspace-functions (list (lambda () (ert-fail "Probed remote workspace"))))
          (niwa-find-file--origin (current-buffer))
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
