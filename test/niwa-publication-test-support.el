;;; niwa-publication-test-support.el --- Fixtures for publication tests -*- lexical-binding: t -*-

;;; Commentary:
;; A real throw-away git checkout and a fake publisher.  No network, no tokens.

;;; Code:

(require 'cl-lib)
(require 'niwa-publication)

(defun niwa-pub-test--git (dir &rest args)
  "Run git ARGS in DIR, failing the test on a non-zero exit; return stdout."
  (let ((default-directory (file-name-as-directory dir)))
    (with-temp-buffer
      (unless (eq 0 (apply #'process-file "git" nil t nil "-c" "user.name=T" "-c" "user.email=t@example.invalid"
                           "-c" "commit.gpgsign=false" args))
        (error "Git %S failed: %s" args (buffer-string)))
      (string-trim (buffer-string)))))

(defun niwa-pub-test--commit (dir file text message)
  "Write TEXT to FILE in DIR and commit it with MESSAGE."
  (write-region text nil (expand-file-name file dir) nil 'silent)
  (niwa-pub-test--git dir "add" file)
  (niwa-pub-test--git dir "commit" "-q" "-m" message))

(defmacro niwa-pub-test--with-checkout (var &rest body)
  "Run BODY with VAR a checkout on branch niwa/feature, one commit above main."
  (declare (indent 1) (debug t))
  `(let ((,var (make-temp-file "niwa-pub-" t)))
     (unwind-protect
         (progn
           (niwa-pub-test--git ,var "init" "-q" "-b" "main")
           (niwa-pub-test--commit ,var "hello.py" "VERSION = 0\n" "seed")
           (niwa-pub-test--git ,var "checkout" "-q" "-b" "niwa/feature")
           (niwa-pub-test--commit ,var "hello.py" "VERSION = 1\n" "add version")
           ,@body)
       (delete-directory ,var t))))

(cl-defstruct niwa-pub-test-adapter workspace calls mode remote destination callback)

(defun niwa-pub-test--publish-to-remote (adapter request callback)
  "Publish REQUEST for ADAPTER as a host must, then call CALLBACK.
Verify the bundle and push safely to a bare tmp remote using only REQUEST's
fields and real git: no shell, no network."
  (let ((remote (niwa-pub-test-adapter-remote adapter))
        (scratch (make-temp-file "niwa-pub-host-" t))
        (branch (plist-get request :branch)) (head (plist-get request :head-sha)))
    (unwind-protect
        (progn
          (niwa-pub-test--git scratch "init" "-q" "--bare")
          (niwa-pub-test--git scratch "fetch" "-q" remote "+refs/heads/*:refs/remote/*")
          (should (equal (plist-get request :bundle-sha)
                         (with-temp-buffer (set-buffer-multibyte nil)
                                           (insert-file-contents-literally (plist-get request :bundle))
                                           (secure-hash 'sha256 (current-buffer)))))
          (niwa-pub-test--git scratch "bundle" "verify" (plist-get request :bundle))
          (niwa-pub-test--git scratch "fetch" "-q" (plist-get request :bundle) "refs/heads/*:refs/incoming/*")
          (should (equal head (niwa-pub-test--git scratch "rev-parse" (concat "refs/incoming/" branch))))
          (should (equal (plist-get request :tree-sha) (niwa-pub-test--git scratch "rev-parse" (concat head "^{tree}"))))
          ;; The incoming commits sit directly on the base (create) or the expected remote head (update).
          (let* ((parent (or (plist-get request :expected-remote-head) (plist-get request :base-sha)))
                 (count (niwa-pub-test--git scratch "rev-list" "--count" (concat parent ".." head))))
            (should (equal parent (niwa-pub-test--git scratch "rev-parse" (format "%s~%s" head count)))))
          (niwa-pub-test--git scratch "push" "-q"
                              (format "--force-with-lease=refs/heads/%s:%s" branch (or (plist-get request :expected-remote-head) ""))
                              remote (format "%s:refs/heads/%s" head branch))
          (let ((ack (list :remote-id "2" :url "https://example.invalid/pr/2" :head-sha head)))
            (niwa-workspace-outbox-write-ack (niwa-pub-test-adapter-workspace adapter) (plist-get request :id)
                                             (append (list :id (plist-get request :id)
                                                           :connection (plist-get request :connection))
                                                     ack))
            (funcall callback 'sent ack)))
      (delete-directory scratch t))))

(cl-defmethod niwa-workspace-adapter-available-p ((_ niwa-pub-test-adapter))
  "The fake publisher is always available."
  t)

(cl-defmethod niwa-publication-adapter-destination ((adapter niwa-pub-test-adapter))
  "Return ADAPTER's destination, or the fake publisher's fixed one."
  (or (niwa-pub-test-adapter-destination adapter) (list :repository "owner/repo" :base-branch "main")))

(cl-defmethod niwa-publication-adapter-publish ((adapter niwa-pub-test-adapter) request callback)
  "Record REQUEST for ADAPTER, settle through CALLBACK as its mode says.
In mode `sent' write ack evidence first, as a real adapter must."
  (push request (niwa-pub-test-adapter-calls adapter))
  (pcase (niwa-pub-test-adapter-mode adapter)
    ('sent (let ((workspace (niwa-pub-test-adapter-workspace adapter)))
             (niwa-workspace-outbox-write-ack
              workspace (plist-get request :id)
              (list :id (plist-get request :id) :connection (plist-get request :connection)
                    :remote-id "2" :url "https://example.invalid/pr/2" :head-sha (plist-get request :head-sha)))
             (funcall callback 'sent (list :remote-id "2" :url "https://example.invalid/pr/2"
                                           :head-sha (plist-get request :head-sha)))))
    ('git (niwa-pub-test--publish-to-remote adapter request callback))
    ('unknown (funcall callback 'unknown nil))
    ('defer (setf (niwa-pub-test-adapter-callback adapter) callback))
    ('hang nil)))

(provide 'niwa-publication-test-support)
;;; niwa-publication-test-support.el ends here
