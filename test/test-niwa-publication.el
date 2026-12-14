;;; test-niwa-publication.el --- Reviewed draft PR publication tests -*- lexical-binding: t -*-

;;; Commentary:
;; Stage from a real checkout, decide, publish through a fake publisher.
;; No credentials and no network.

;;; Code:

(require 'niwa-publication)
(require 'niwa-connector)
(require 'niwa-workspace-inbox)
(require 'niwa-collaboration-invitation)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'niwa-publication-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-publication-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(defmacro niwa-pub-test--with (mode &rest body)
  "Run BODY with `dir' a checkout, `adapter' a fake publisher in MODE, `thread' bound.
Also binds the fixture's `workspace' and `connection'."
  (declare (indent 1) (debug t))
  `(niwa-inbox-test--with-workspace
     (niwa-pub-test--with-checkout dir
       (let ((adapter (make-niwa-pub-test-adapter :workspace workspace :mode ,mode))
             (thread "issue:1"))
         (niwa-workspace-inbox--bind workspace connection thread "sess-1")
         (niwa-workspace-outbox-register-adapter workspace connection adapter)
         ,@body))))

(defun niwa-pub-test--stage (workspace connection dir &rest extra)
  "Stage a pull request on CONNECTION in WORKSPACE from DIR.
Default wording applies, overridden by EXTRA."
  (niwa-publication-stage
   workspace connection "sess-1" "issue:1" dir
   (append extra (list :branch "niwa/feature" :title "Add version" :body "Adds VERSION."
                       :tests "python -m unittest: OK"))))

(defun niwa-pub-test--status (workspace record)
  "Return RECORD's current status in WORKSPACE."
  (plist-get (niwa-publication-find workspace (plist-get record :id)) :status))

(niwa-deftest niwa-publication-stage/captures-exact-destination-diff-and-bundle
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let* ((record (niwa-pub-test--stage workspace connection dir))
           (head (niwa-pub-test--git dir "rev-parse" "HEAD")))
      (should (equal "owner/repo" (plist-get record :repository)))
      (should (equal "main" (plist-get record :base-branch)))
      (should (equal head (plist-get record :head-sha)))
      (should (equal (niwa-pub-test--git dir "rev-parse" "main") (plist-get record :base-sha)))
      (should (string-match-p "^\\+VERSION = 1" (plist-get record :diff)))
      (should (eq 'pending (plist-get record :status)))
      (should (equal "python -m unittest: OK" (plist-get record :tests)))
      ;; The bundle is a real, verifiable snapshot of exactly that range.
      (should (string-match-p "okay\\|is okay" (niwa-pub-test--git dir "bundle" "verify" (plist-get record :bundle))))
      (should (null (niwa-pub-test-adapter-calls adapter)))
      (should (equal record (niwa-publication-find workspace (plist-get record :id)))))))

(niwa-deftest niwa-publication-reject/is-a-durable-no-op
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((record (niwa-pub-test--stage workspace connection dir)))
      (niwa-publication-reject workspace (plist-get record :id))
      (should (eq 'rejected (niwa-pub-test--status workspace record)))
      (should-error (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash))
                    :type 'user-error)
      (should-error (niwa-publication-publish workspace (plist-get record :id)) :type 'user-error)
      (should (null (niwa-pub-test-adapter-calls adapter)))
      (should (null (niwa-workspace-outbox-acks workspace connection))))))

(niwa-deftest niwa-publication-publish/needs-approval-and-sends-exact-request-once
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((record (niwa-pub-test--stage workspace connection dir)) hooked bound)
      (should-error (niwa-publication-publish workspace (plist-get record :id)) :type 'user-error)
      (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash))
      (let ((niwa-publication-published-functions (list (lambda (_w r) (push r hooked)))))
        (cl-letf (((symbol-function 'niwa-workspace-inbox-bind-publication)
                   (lambda (&rest args) (push args bound))))
          (should (eq 'published (niwa-publication-publish workspace (plist-get record :id))))))
      (let ((request (car (niwa-pub-test-adapter-calls adapter)))
            (stored (niwa-publication-find workspace (plist-get record :id))))
        (should (= 1 (length (niwa-pub-test-adapter-calls adapter))))
        (dolist (key '(:repository :base-branch :base-sha :branch :head-sha :tree-sha :title :body :bundle :bundle-sha))
          (should (equal (plist-get stored key) (plist-get request key))))
        (should (null (plist-get request :expected-remote-head)))
        (should (equal "pr:2" (plist-get (plist-get stored :receipt) :thread-id)))
        (should (plist-get stored :announced))
        (should (= 1 (length hooked)))
        (should (equal (list workspace connection "issue:1" connection "pr:2") (car bound))))
      (should-error (niwa-publication-publish workspace (plist-get record :id)) :type 'user-error))))

(niwa-deftest niwa-publication-approve/refuses-a-changed-request
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((record (niwa-pub-test--stage workspace connection dir)))
      (niwa-publication--update workspace (plist-get record :id) (lambda (r) (plist-put r :title "Other")))
      (should-error (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash))
                    :type 'user-error)
      (should-error (niwa-publication-approve workspace (plist-get record :id) "not-the-hash")
                    :type 'user-error))))

(niwa-deftest niwa-publication-publish/rechecks-authority
  (:quiet t)
  (niwa-pub-test--with 'sent
    (cl-flet ((approved ()
                (let ((record (niwa-pub-test--stage workspace connection dir)))
                  (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash))
                  record)))
      ;; Approval expired.
      (let ((record (approved)) (niwa-publication-approval-max-age -1))
        (should (eq 'expired (niwa-publication-publish workspace (plist-get record :id)))))
      ;; The exact approved target must still match when a held request resumes.
      (let ((id (plist-get (approved) :id)))
        (niwa-publication--update workspace id (lambda (r) (plist-put r :expected-remote-id "99")))
        (should (eq 'stale (niwa-publication-publish workspace id))))
      ;; The owner narrowed the connection after approval.
      (let ((record (approved)))
        (niwa-publication--update workspace (plist-get record :id)
                                  (lambda (r) (plist-put r :grant-epoch -1)))
        (should (eq 'narrowed (niwa-publication-publish workspace (plist-get record :id)))))
      ;; The thread was released or rebound.
      (let ((record (approved)))
        (niwa-workspace-inbox-release workspace connection "issue:1")
        (niwa-workspace-inbox--bind workspace connection "issue:1" "sess-1")
        (should (eq 'revoked (niwa-publication-publish workspace (plist-get record :id)))))
      ;; The bundle was swapped after approval.
      (let ((record (approved)))
        (write-region "tampered" nil (plist-get record :bundle) nil 'silent)
        (should (eq 'stale (niwa-publication-publish workspace (plist-get record :id)))))
      (should (null (niwa-pub-test-adapter-calls adapter))))))

(niwa-deftest niwa-publication-publish/held-keeps-approval-without-contact
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((record (niwa-pub-test--stage workspace connection dir)))
      (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash))
      (niwa-workspace-outbox-unregister-adapter workspace connection adapter)
      (should (eq 'held (niwa-publication-publish workspace (plist-get record :id))))
      (should (eq 'approved (niwa-pub-test--status workspace record)))
      (should (null (niwa-pub-test-adapter-calls adapter))))))

(niwa-deftest niwa-publication-stage/only-the-responsible-session
  (:quiet t)
  (niwa-pub-test--with 'sent
    (should-error (niwa-publication-stage workspace connection "sess-intruder" "issue:1" dir
                                          (list :branch "niwa/feature" :title "t" :body "b" :tests "ok"))
                  :type 'user-error)
    (should-error (niwa-pub-test--stage workspace connection dir :branch "main") :type 'user-error)
    (should (null (niwa-publication-list workspace)))))

(niwa-deftest niwa-publication-stage/follow-up-updates-the-same-branch
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let* ((first (niwa-pub-test--stage workspace connection dir)))
      (niwa-publication-approve workspace (plist-get first :id) (plist-get first :request-hash))
      (niwa-publication-publish workspace (plist-get first :id))
      (niwa-pub-test--commit dir "hello.py" "VERSION = 2\n" "review fix")
      (niwa-workspace-inbox--bind workspace connection "issue:8" "other-task")
      (should-error (niwa-publication-stage workspace connection "other-task" "issue:8" dir
                                            (list :update-of (plist-get first :id) :title "Wrong task"
                                                  :body "Not its PR" :tests "ok"))
                    :type 'user-error)
      (let ((second (niwa-pub-test--stage workspace connection dir :update-of (plist-get first :id)
                                          :branch nil)))
        (should (equal "niwa/feature" (plist-get second :branch)))
        (should (equal (plist-get first :base-sha) (plist-get second :base-sha)))
        (should (equal "2" (plist-get second :expected-remote-id)))
        (should (equal (plist-get first :head-sha) (plist-get second :expected-remote-head)))
        (should (string-match-p "^\\+VERSION = 2" (plist-get second :diff)))
        (should-not (string-match-p "VERSION = 1\n.*VERSION = 1" (plist-get second :diff)))
        (niwa-publication-approve workspace (plist-get second :id) (plist-get second :request-hash))
        (niwa-publication-publish workspace (plist-get second :id))
        (should (equal (plist-get first :head-sha)
                       (plist-get (car (niwa-pub-test-adapter-calls adapter)) :expected-remote-head))))
      ;; An unpublished record cannot be continued.
      (let ((pending (niwa-pub-test--stage workspace connection dir)))
        (should-error (niwa-pub-test--stage workspace connection dir :update-of (plist-get pending :id))
                      :type 'user-error)))))

(niwa-deftest niwa-publication-replay/never-resends-and-recovers-evidence
  (:quiet t)
  (niwa-pub-test--with 'hang
    (let ((record (niwa-pub-test--stage workspace connection dir)))
      (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash))
      (should (eq 'publishing (niwa-publication-publish workspace (plist-get record :id))))
      ;; Crash with no evidence: uncertain, never retried.
      (niwa-publication-replay workspace connection)
      (should (eq 'unknown (niwa-pub-test--status workspace record)))
      (niwa-publication-replay workspace connection)
      (should (= 1 (length (niwa-pub-test-adapter-calls adapter))))
      ;; Crash after the adapter wrote its acknowledgement.
      (let ((other (niwa-pub-test--stage workspace connection dir)))
        (niwa-publication-approve workspace (plist-get other :id) (plist-get other :request-hash))
        (niwa-publication-publish workspace (plist-get other :id))
        (niwa-workspace-outbox-write-ack
         workspace (plist-get other :id)
         (list :id (plist-get other :id) :connection connection :remote-id "9"
               :head-sha (plist-get other :head-sha)))
        (niwa-publication-replay workspace connection)
        (should (eq 'published (niwa-pub-test--status workspace other)))
        (should (= 2 (length (niwa-pub-test-adapter-calls adapter))))))))

(niwa-deftest niwa-publication-replay/rejects-mismatched-receipts
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((first (niwa-pub-test--stage workspace connection dir)))
      (niwa-publication-approve workspace (plist-get first :id) (plist-get first :request-hash))
      (niwa-publication-publish workspace (plist-get first :id))
      (niwa-pub-test--commit dir "hello.py" "VERSION = 2\n" "review fix")
      (setf (niwa-pub-test-adapter-mode adapter) 'hang)
      (dolist (bad '((:remote-id "3" :thread-id "pr:3") (:remote-id "2" :thread-id "pr:3")))
        (let* ((next (niwa-pub-test--stage workspace connection dir :update-of (plist-get first :id)))
               (id (plist-get next :id)))
          (niwa-publication-approve workspace id (plist-get next :request-hash))
          (should (eq 'publishing (niwa-publication-publish workspace id)))
          (niwa-workspace-outbox-write-ack
           workspace id (append (list :id id :connection connection :head-sha (plist-get next :head-sha)) bad))
          (niwa-publication-replay workspace connection)
          (should (eq 'unknown (niwa-pub-test--status workspace next)))
          (should-not (plist-get (niwa-publication-find workspace id) :receipt))))
      (should (= 3 (length (niwa-pub-test-adapter-calls adapter)))))))

(niwa-deftest niwa-connector--publish-result/writes-evidence-before-settling
  (:quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((pending (make-hash-table :test #'equal))
           (instance (make-niwa-connector--instance
                      :workspace workspace :connection connection :pending pending
                      :phase 'configured
                      :configuration (json-parse-string
                                      "{\"can_publish\":true,\"publish_repository\":\"owner/repo\",\"publish_base\":\"main\"}")))
           settled)
      ;; Not available without a live process, so no destination is offered.
      (should-not (niwa-publication-adapter-destination instance))
      (puthash "pub:1" (cons '(:id "pub:1") (lambda (&rest args)
                                              (setq settled (list args (niwa-workspace-outbox-acks workspace connection)))))
               pending)
      (niwa-connector--publish-result
       instance (json-parse-string "{\"send_id\":\"pub:1\",\"state\":\"sent\",\"remote_id\":2,\"url\":\"u\",\"head_sha\":\"abc\"}"))
      (should (eq 'sent (caar settled)))
      (should (equal "2" (plist-get (cadar settled) :remote-id)))
      ;; The acknowledgement already existed when the callback ran.
      (should (equal "pub:1" (plist-get (car (cadr settled)) :id)))
      (should (zerop (hash-table-count pending))))))

(niwa-deftest niwa-publication-publish/real-git-create-then-fast-forward-update
  (:quiet t)
  (niwa-pub-test--with 'git
    (let ((remote (make-temp-file "niwa-pub-remote-" t)))
      (unwind-protect
          (progn
            (niwa-pub-test--git remote "init" "-q" "--bare")
            (niwa-pub-test--git dir "push" "-q" remote "main")
            (setf (niwa-pub-test-adapter-remote adapter) remote)
            (let ((first (niwa-pub-test--stage workspace connection dir)))
              (niwa-publication-approve workspace (plist-get first :id) (plist-get first :request-hash))
              (cl-letf (((symbol-function 'niwa-workspace-inbox-bind-publication) #'ignore))
                (should (eq 'published (niwa-publication-publish workspace (plist-get first :id)))))
              (should (equal (plist-get first :head-sha)
                             (niwa-pub-test--git remote "rev-parse" "refs/heads/niwa/feature")))
              (should (equal (niwa-pub-test--git dir "rev-parse" "main") (niwa-pub-test--git remote "rev-parse" "main")))
              (niwa-pub-test--commit dir "hello.py" "VERSION = 2\n" "review fix")
              (let ((second (niwa-pub-test--stage workspace connection dir :update-of (plist-get first :id))))
                (niwa-publication-approve workspace (plist-get second :id) (plist-get second :request-hash))
                ;; Someone else moves the remote branch first: the expected-old-value push must fail.
                (let ((other (make-temp-file "niwa-pub-other-" t)))
                  (unwind-protect
                      (progn (niwa-pub-test--git other "clone" "-q" remote ".")
                             (niwa-pub-test--git other "checkout" "-q" "niwa/feature")
                             (niwa-pub-test--commit other "other.txt" "x\n" "someone else")
                             (niwa-pub-test--git other "push" "-q" "origin" "niwa/feature")
                             (should-error (niwa-publication-publish workspace (plist-get second :id)))
                             (should (eq 'unknown (niwa-pub-test--status workspace second)))
                             (should-not (equal (plist-get second :head-sha)
                                                (niwa-pub-test--git remote "rev-parse" "refs/heads/niwa/feature")))
                             (niwa-pub-test--git other "push" "-q" "--force" "origin"
                                                 (concat (plist-get first :head-sha) ":refs/heads/niwa/feature")))
                    (delete-directory other t)))
                ;; Restage the follow-up against the restored remote branch and publish it.
                (setq second (niwa-pub-test--stage workspace connection dir :update-of (plist-get first :id)))
                (niwa-publication-approve workspace (plist-get second :id) (plist-get second :request-hash))
                (cl-letf (((symbol-function 'niwa-workspace-inbox-bind-publication) #'ignore))
                  (should (eq 'published (niwa-publication-publish workspace (plist-get second :id)))))
                (should (equal (plist-get second :head-sha)
                               (niwa-pub-test--git remote "rev-parse" "refs/heads/niwa/feature")))
                (should (equal "2" (niwa-pub-test--git remote "rev-list" "--count" "main..refs/heads/niwa/feature"))))))
        (delete-directory remote t)))))

(niwa-deftest niwa-publication-announce/bind-failure-is-shown-and-retried
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((record (niwa-pub-test--stage workspace connection dir)))
      (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash))
      ;; The origin thread has no created task, so the real bind refuses.
      (should (eq 'published (niwa-publication-publish workspace (plist-get record :id))))
      (let ((stored (niwa-publication-find workspace (plist-get record :id))))
        (should-not (plist-get stored :announced))
        (should (string-search "no active task" (plist-get stored :announce-error)))
        (should (cl-find-if (lambda (n) (string-search "will not reach its task" (plist-get n :text)))
                            (niwa-workspace-outbox-notices workspace))))
      ;; Replay retries and succeeds once the binding can be made.
      (cl-letf (((symbol-function 'niwa-workspace-inbox-bind-publication) #'ignore))
        (niwa-publication-replay workspace connection))
      (should (plist-get (niwa-publication-find workspace (plist-get record :id)) :announced)))))

(niwa-deftest niwa-publication-approve/binds-approval-to-the-approvers-authority
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((record (niwa-pub-test--stage workspace connection dir)) valid asked)
      ;; An invitation approver fails closed when its validity cannot be checked.
      (should-error (niwa-publication-approve workspace (plist-get record :id)
                                              (plist-get record :request-hash) '(:invitation "inv1"))
                    :type 'user-error)
      (cl-letf (((symbol-function 'niwa-collaboration-invitation-valid-p)
                 (lambda (id tier root) (push (list id tier root) asked) valid)))
        (setq valid nil)
        (should-error (niwa-publication-approve workspace (plist-get record :id)
                                                (plist-get record :request-hash) '(:invitation "inv1"))
                      :type 'user-error)
        (setq valid t)
        (niwa-publication-approve workspace (plist-get record :id)
                                  (plist-get record :request-hash) '(:invitation "inv1"))
        (should (equal '(:invitation "inv1") (plist-get (niwa-publication-find workspace (plist-get record :id)) :approver)))
        ;; The owner's invitation is revoked between approval and publishing.
        (setq valid nil)
        (should (eq 'approver-revoked (niwa-publication-publish workspace (plist-get record :id))))
        (should (equal (list "inv1" 'owner (niwa-workspace-root workspace)) (car asked))))
      (should (null (niwa-pub-test-adapter-calls adapter)))
      ;; A still-valid invitation publishes.
      (let ((again (niwa-pub-test--stage workspace connection dir)))
        (cl-letf (((symbol-function 'niwa-collaboration-invitation-valid-p) (lambda (&rest _) t))
                  ((symbol-function 'niwa-workspace-inbox-bind-publication) #'ignore))
          (niwa-publication-approve workspace (plist-get again :id) (plist-get again :request-hash) '(:invitation "inv2"))
          (should (eq 'published (niwa-publication-publish workspace (plist-get again :id)))))))))

(defconst niwa-pub-test--connector-root
  (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                    "fixtures" "publication-connector")
  "Directory of the fake publishing connector.")

(niwa-deftest niwa-publication/through-a-staged-fake-connector-process
  (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-pub-test--with-checkout dir
      (let* ((forge (make-temp-file "niwa-pub-remote-" t))
             (remote (file-name-concat forge "owner" "repo.git"))
             (helper (expand-file-name "../../../connectors/github/connector" niwa-pub-test--connector-root))
             (log (make-temp-file "niwa-pub-log-"))
             (process-environment (append (list (concat "NIWA_FAKE_REMOTE=" remote)
                                                (concat "NIWA_TEST_PUBLISH_HELPER=" helper)
                                                (concat "NIWA_FAKE_LOG=" log))
                                          process-environment))
             (niwa-connector--instances (make-hash-table :test #'equal))
             (niwa-workspace-outbox--adapter-registry (make-hash-table :test #'equal)))
        (unwind-protect
            (progn
              (make-directory remote t)
              (niwa-pub-test--git remote "init" "-q" "--bare")
              (niwa-pub-test--git dir "push" "-q" remote "main")
              (niwa-workspace-inbox--bind workspace connection "issue:1" "sess-1")
              (let ((instance (niwa-connector-start
                               workspace connection (niwa-connector-read-package niwa-pub-test--connector-root)
                               (make-hash-table :test #'equal))))
                (unwind-protect
                    (progn
                      (niwa-test--await 5 "Connector did not configure"
                        (niwa-workspace-outbox-adapter workspace connection))
                      (should (equal '(:repository "owner/repo" :base-branch "main")
                                     (niwa-publication-adapter-destination instance)))
                      ;; Rejection: the process is never asked, nothing is pushed.
                      (let ((rejected (niwa-pub-test--stage workspace connection dir)))
                        (niwa-publication-reject workspace (plist-get rejected :id))
                        (accept-process-output nil 0.2)
                        (should (= 0 (file-attribute-size (file-attributes log))))
                        (should-error (niwa-pub-test--git remote "rev-parse" "refs/heads/niwa/feature")))
                      ;; Approval: the process verifies and pushes; evidence precedes the receipt.
                      (let ((record (niwa-pub-test--stage workspace connection dir)))
                        (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash))
                        (cl-letf (((symbol-function 'niwa-workspace-inbox-bind-publication) #'ignore))
                          (should (eq 'publishing (niwa-publication-publish workspace (plist-get record :id))))
                          (niwa-test--await 5 "Publication did not settle"
                            (eq 'published (niwa-pub-test--status workspace record))))
                        (let ((stored (niwa-publication-find workspace (plist-get record :id))))
                          (should (equal "pr:2" (plist-get (plist-get stored :receipt) :thread-id)))
                          (should (equal (plist-get record :head-sha)
                                         (niwa-pub-test--git remote "rev-parse" "refs/heads/niwa/feature")))
                          (should (cl-find (plist-get record :id) (niwa-workspace-outbox-acks workspace connection)
                                           :key (lambda (a) (plist-get a :id)) :test #'equal)))
                        ;; A follow-up on the same branch fast-forwards it.
                        (niwa-pub-test--commit dir "hello.py" "VERSION = 2\n" "review fix")
                        (let ((next (niwa-pub-test--stage workspace connection dir :update-of (plist-get record :id))))
                          (niwa-publication-approve workspace (plist-get next :id) (plist-get next :request-hash))
                          (cl-letf (((symbol-function 'niwa-workspace-inbox-bind-publication) #'ignore))
                            (niwa-publication-publish workspace (plist-get next :id))
                            (niwa-test--await 5 "Follow-up did not settle"
                              (eq 'published (niwa-pub-test--status workspace next))))
                          (should (equal (plist-get next :head-sha)
                                         (niwa-pub-test--git remote "rev-parse" "refs/heads/niwa/feature")))
                          ;; The process was asked exactly twice: the rejected request never reached it.
                          (should (= 2 (length (split-string (with-temp-buffer (insert-file-contents log)
                                                                                (buffer-string))
                                                             "\n" t)))))))
                  (niwa-connector-stop workspace connection))))
          (delete-directory forge t)
          (delete-file log))))))

(niwa-deftest niwa-publication-changed-functions/runs-on-every-write-and-survives-failure
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let* (seen (niwa-publication-changed-functions
                (list (lambda (w) (push w seen)) (lambda (_w) (error "Broken listener")))))
      (let ((record (niwa-pub-test--stage workspace connection dir)))
        (niwa-publication-reject workspace (plist-get record :id))
        (should (= 2 (length seen)))
        (should (eq workspace (car seen)))
        (should (eq 'rejected (niwa-pub-test--status workspace record)))))))

(provide 'test-niwa-publication)
;;; test-niwa-publication.el ends here
