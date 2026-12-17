;;; test-niwa-publication-review.el --- Capture, review text and tool tests -*- lexical-binding: t -*-

;;; Commentary:
;; The git capture guards, what the owner is shown, and the model tool.

;;; Code:

(require 'niwa-publication-review)
(require 'niwa-tool-outbox)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'niwa-publication-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-publication-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(niwa-deftest niwa-publication-git-capture/refuses-unreviewable-states ()
  (niwa-pub-test--with-checkout dir
    (let ((base (niwa-pub-test--git dir "rev-parse" "main"))
          (bundle (expand-file-name "b/x.bundle" dir)))
      ;; Branch names outside niwa/ never reach git.
      (dolist (bad '("main" "feature" "niwa/../x" "niwa/x.lock" "niwa/" "--upload-pack=x"))
        (should-error (niwa-publication-git-capture dir bad base bundle) :type 'user-error))
      ;; Tracked changes: the tests would not describe the commit.
      (write-region "VERSION = 3\n" nil (expand-file-name "hello.py" dir) nil 'silent)
      (should-error (niwa-publication-git-capture dir "niwa/feature" base bundle) :type 'user-error)
      (niwa-pub-test--git dir "checkout" "--" "hello.py")
      ;; HEAD on another branch.
      (niwa-pub-test--git dir "checkout" "-q" "main")
      (should-error (niwa-publication-git-capture dir "niwa/feature" base bundle) :type 'user-error)
      (niwa-pub-test--git dir "checkout" "-q" "niwa/feature")
      ;; No new commits.
      (should-error (niwa-publication-git-capture dir "niwa/feature"
                                                  (niwa-pub-test--git dir "rev-parse" "HEAD") bundle)
                    :type 'user-error)
      ;; A remote checkout cannot be bundled by this host.
      (should-error (niwa-publication-git-capture "/ssh:nobody@example.invalid:/tmp" "niwa/feature" base bundle)
                    :type 'user-error)
      (should (plist-get (niwa-publication-git-capture dir "niwa/feature" base bundle) :head-sha)))))

(niwa-deftest niwa-publication-describe/shows-everything-approved
  (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-pub-test--with-checkout dir
      (let ((adapter (make-niwa-pub-test-adapter :workspace workspace :mode 'sent)))
        (niwa-workspace-inbox--bind workspace connection "issue:1" "sess-1")
        (niwa-workspace-outbox-register-adapter workspace connection adapter)
        (let* ((record (niwa-publication-stage
                        workspace connection "sess-1" "issue:1" dir
                        (list :branch "niwa/feature" :title "Add version" :body "Adds VERSION."
                              :tests "unittest OK")))
               (text (niwa-publication-describe workspace (plist-get record :id))))
          (dolist (needle (list "DRAFT" "never merges" "owner/repo" "niwa/feature" "new branch"
                                (plist-get record :head-sha) "+VERSION = 1" "Add version" "Adds VERSION."
                                "unittest OK" "Niwa did not run or verify"))
            (should (string-search needle text)))
          (should (equal (plist-get record :request-hash)
                         (plist-get (niwa-publication-view workspace (plist-get record :id)) :hash)))
          ;; Declining the confirmation sends nothing and leaves the request pending.
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) nil)))
            (niwa-publication-review--approve workspace (niwa-publication-view workspace (plist-get record :id))))
          (should (eq 'pending (plist-get (niwa-publication-find workspace (plist-get record :id)) :status)))
          (should (null (niwa-pub-test-adapter-calls adapter))))))))

(niwa-deftest niwa-publication-review/update-needs-its-own-decision
  (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-pub-test--with-checkout dir
      (let ((adapter (make-niwa-pub-test-adapter :workspace workspace :mode 'sent))
            (args '(:branch "niwa/feature" :title "Version" :body "Release notes" :tests "ok")))
        (niwa-workspace-inbox--bind workspace connection "issue:1" "sess-1")
        (niwa-workspace-outbox-register-adapter workspace connection adapter)
        (let* ((first (niwa-publication-stage workspace connection "sess-1" "issue:1" dir args))
               (id (plist-get first :id)))
          (niwa-publication-approve workspace id (plist-get first :request-hash))
          (niwa-publication-publish workspace id)
          (niwa-pub-test--commit dir "hello.py" "VERSION = 2\n" "review fix")
          (let* ((next (niwa-publication-stage workspace connection "sess-1" "issue:1" dir
                                               (append (list :update-of id) args)))
                 (update (plist-get next :id))
                 (buffer "*niwa publication review*"))
            (save-window-excursion
              (unwind-protect
                  (progn
                    (niwa-publication-review workspace update)
                    (with-current-buffer buffer
                      (should (search-forward "DRAFT pull request #2" nil t))
                      (should (search-forward "Update notes (not posted)" nil t))
                      (should (search-forward "Approve and update draft PR" nil t))
                      (cl-letf (((symbol-function 'yes-or-no-p)
                                 (lambda (prompt) (should (string-search "existing DRAFT" prompt)) nil)))
                        (button-activate (button-at (point)))))
                    (should (= 1 (length (niwa-pub-test-adapter-calls adapter))))
                    (niwa-publication-approve workspace update (plist-get next :request-hash))
                    (niwa-publication-review workspace update)
                    (with-current-buffer buffer
                      (should-not (search-forward "[Approve" nil t))
                      (should (search-forward "[Reject]" nil t))))
                (when (get-buffer buffer) (kill-buffer buffer))))))))))

(niwa-deftest niwa-tool-outbox/stages-without-publishing
  (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-pub-test--with-checkout dir
      (niwa-connector-install (file-name-concat (file-name-directory niwa-recording-test--root)
                                                "publication-connector"))
      (niwa-workspace-inbox-commit-settings workspace connection '(:source ("publication")))
      (let ((adapter (make-niwa-pub-test-adapter :workspace workspace :mode 'sent)) result)
        (niwa-workspace-inbox--bind workspace connection "issue:1" "sess-1")
        (niwa-workspace-outbox-register-adapter workspace connection adapter)
        (with-temp-buffer
          (setq-local default-directory (file-name-as-directory dir))
          (setq-local niwa--session (niwa-session--create :workspace workspace :session-id "sess-1"
                                                   :working-directory (file-name-as-directory dir)))
          (niwa-tool-outbox--handle
           (lambda (r) (setq result r))
           (list :operation "pull_request" :thread (format "workspace://inbox/%s/threads/issue%%3A1" connection)
                 :branch "niwa/feature"
                 :title "Add version" :body "b" :tests "ok")))
        (let ((parsed (json-parse-string (plist-get result :result) :object-type 'plist)))
          (should (eq t (plist-get parsed :staged)))
          (should (eq 'pending (plist-get (niwa-publication-find workspace (plist-get parsed :publication_id))
                                          :status))))
        (should (null (niwa-pub-test-adapter-calls adapter)))))))

(provide 'test-niwa-publication-review)
;;; test-niwa-publication-review.el ends here
