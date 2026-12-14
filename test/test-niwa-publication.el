;;; test-niwa-publication.el --- Reviewed draft PR publication tests -*- lexical-binding: t -*-

;;; Commentary:
;; Stage from a real checkout, decide, publish through a fake publisher.
;; No credentials and no network.

;;; Code:

(require 'niwa-workspace)
(require 'niwa-publication)
(require 'niwa-publication-review)
(require 'niwa-collaboration-publication)
(require 'niwa-github-onboarding)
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

(niwa-deftest niwa-publication-stage/onboarded-checkouts-with-the-same-numbers-stay-apart
  (:quiet t)
  ;; Two repositories, each with its own connection and checkout, have an issue 1 and a PR 2 and
  ;; distinct commits.  What is staged, approved and sent is bound to one of them.
  (niwa-pub-test--with 'sent
    (niwa-pub-test--with-checkout other
      (niwa-pub-test--commit other "hello.py" "VERSION = 7\n" "other change")
      (let* ((other-connection "recording-02")
             (other-adapter (make-niwa-pub-test-adapter
                             :workspace workspace :mode 'sent
                             :destination (list :repository "owner/other" :base-branch "main")))
             (targets (list (list connection dir "github-1" "gen-1" "owner/repo")
                            (list other-connection other "github-2" "gen-2" "owner/other"))))
        (niwa-workspace-inbox--bind workspace other-connection "issue:1" "sess-1")
        (niwa-workspace-outbox-register-adapter workspace other-connection other-adapter)
        (cl-letf (((symbol-function 'niwa-workspace-inbox-bind-publication) #'ignore)
                  ((symbol-function 'niwa-github-onboarding-target)
                   (lambda (_workspace name &optional _task directory)
                     (when-let* ((entry (assoc name targets)))
                       (when (and directory (not (equal (file-truename directory) (file-truename (nth 1 entry)))))
                         (user-error "Not this connection's checkout"))
                       (list :root (nth 1 entry) :checkout (nth 2 entry) :bind-id (nth 3 entry)
                             :repository (nth 4 entry))))))
          (let ((one (niwa-pub-test--stage workspace connection dir))
                (two (niwa-pub-test--stage workspace other-connection other)))
            (should (equal (list (plist-get one :checkout) (plist-get one :bind-id) (plist-get two :checkout))
                           '("github-1" "gen-1" "github-2")))
            (should-not (equal (plist-get one :head-sha) (plist-get two :head-sha)))
            (should-not (equal (plist-get one :request-hash) (plist-get two :request-hash)))
            (should (string-match-p "VERSION = 7" (plist-get two :diff)))
            ;; A crossed directory or connection stages nothing.
            (should-error (niwa-pub-test--stage workspace connection other) :type 'user-error)
            (should-error (niwa-pub-test--stage workspace other-connection dir) :type 'user-error)
            (should (= 2 (length (niwa-publication-list workspace))))
            (dolist (record (list one two))
              (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash))
              (should (eq 'published (niwa-publication-publish workspace (plist-get record :id)))))
            ;; Each publisher received only its own request, bundle and commit.
            (should (equal (list (plist-get one :id) (plist-get one :head-sha) (plist-get one :bundle))
                           (mapcar (lambda (key) (plist-get (car (niwa-pub-test-adapter-calls adapter)) key))
                                   '(:id :head-sha :bundle))))
            (should (equal (list (plist-get two :head-sha) (plist-get two :bundle-sha))
                           (mapcar (lambda (key) (plist-get (car (niwa-pub-test-adapter-calls other-adapter)) key))
                                   '(:head-sha :bundle-sha))))
            (should (= 1 (length (niwa-pub-test-adapter-calls adapter))))
            (should (= 1 (length (niwa-pub-test-adapter-calls other-adapter))))
            ;; Reconnecting the repository invalidates old approvals and updates of old requests.
            (let ((pending (niwa-pub-test--stage workspace connection dir))
                  (approved (progn (niwa-pub-test--commit dir "hello.py" "VERSION = 2\n" "more")
                                   (niwa-pub-test--stage workspace connection dir :update-of (plist-get one :id)
                                                         :branch nil))))
              (niwa-publication-approve workspace (plist-get approved :id) (plist-get approved :request-hash))
              (setf (nth 3 (car targets)) "gen-1b")
              (should-error (niwa-publication-approve workspace (plist-get pending :id) (plist-get pending :request-hash))
                            :type 'user-error)
              (should (eq 'stale (niwa-publication-publish workspace (plist-get approved :id))))
              (should-error (niwa-pub-test--stage workspace connection dir :update-of (plist-get one :id) :branch nil)
                            :type 'user-error)
              (should (= 1 (length (niwa-pub-test-adapter-calls adapter)))))))))))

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

(defun niwa-pub-test--set-publish (workspace connection value)
  "Commit VALUE (`allow' or nil) as CONNECTION's publish permission in WORKSPACE."
  (let ((settings (copy-tree (niwa-workspace-inbox-connection-settings workspace connection))))
    (setf (plist-get settings :outbox)
          (append (cl-loop for (key val) on (plist-get settings :outbox) by #'cddr
                           unless (eq key :publish_permission) append (list key val))
                  (and value (list :publish_permission value))))
    (niwa-workspace-inbox-commit-settings workspace connection settings)))

(niwa-deftest niwa-publication-stage/allow-publishes-a-draft-and-its-update
  (:quiet t)
  (niwa-pub-test--with 'sent
    (niwa-pub-test--set-publish workspace connection 'allow)
    (let* ((first (niwa-pub-test--stage workspace connection dir))
           (id (plist-get first :id)))
      (should (eq 'published (plist-get first :status)))
      (should (equal '(:standing allow) (plist-get first :approver)))
      (should (= 1 (length (niwa-pub-test-adapter-calls adapter))))
      (should (string-match-p "sent under Allow" (niwa-publication-receipt-text first)))
      (should (plist-get (niwa-publication-view workspace id) :standing))
      (should (string-match-p "under Allow" (niwa-publication-describe workspace id)))
      (niwa-pub-test--commit dir "hello.py" "VERSION = 2\n" "review fix")
      (let ((second (niwa-pub-test--stage workspace connection dir :update-of id :branch nil)))
        (should (eq 'published (plist-get second :status)))
        (should (equal '(:standing allow) (plist-get second :approver)))
        (should (= 2 (length (niwa-pub-test-adapter-calls adapter))))
        (should (equal (plist-get first :head-sha)
                       (plist-get (car (niwa-pub-test-adapter-calls adapter)) :expected-remote-head)))))))

(niwa-deftest niwa-publication-stage/allow-failure-after-sending-reaches-the-owner
  (:quiet t)
  (niwa-pub-test--with 'defer
    (niwa-pub-test--set-publish workspace connection 'allow)
    (let* ((record (niwa-pub-test--stage workspace connection dir))
           (key (concat "publication:" (plist-get record :id)))
           (notice (lambda () (cl-find key (niwa-workspace-outbox-notices workspace)
                                       :key (lambda (n) (plist-get n :key)) :test #'equal))))
      (should (eq 'publishing (plist-get record :status)))
      (should-not (funcall notice))
      ;; The publisher refuses later, with nobody watching the request.
      (funcall (niwa-pub-test-adapter-callback adapter) 'refused '(:reason "not allowed"))
      (should (eq 'refused (niwa-pub-test--status workspace record)))
      (should (string-match-p "approved under Allow is refused" (plist-get (funcall notice) :text)))
      ;; The browser list marks it as sent under Allow.
      (should (eq t (plist-get (seq-find (lambda (item) (equal (plist-get record :id) (plist-get item :id)))
                                         (plist-get (niwa-collaboration-publication--list-frame workspace) :items))
                               :standing))))))

(niwa-deftest niwa-publication-settings/first-write-of-allow-waits-for-acceptance
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((settings (copy-tree (niwa-workspace-inbox-connection-settings workspace connection))))
      (setf (plist-get settings :outbox) (plist-put (plist-get settings :outbox) :publish_permission 'allow))
      (should-not (niwa-workspace-inbox-connection-settings workspace "fresh"))
      (niwa-workspace-inbox-write-settings workspace "fresh" settings)
      (should-not (niwa-workspace-inbox-publish-allowed-p
                   (niwa-workspace-inbox-connection-settings workspace "fresh")))
      (should (niwa-workspace-inbox-publish-allowed-p
               (niwa-workspace-inbox-pending-settings workspace "fresh"))))))

(niwa-deftest niwa-publication-settings/disclosure-says-when-allow-is-turned-on
  (:quiet t)
  (let ((reviewed '(:outbox (:reply_permission allow)))
        (allowed '(:outbox (:reply_permission allow :publish_permission allow))))
    (should (string-match-p "Turns on: sessions can open and update draft pull requests"
                            (niwa-workspace-inbox-settings-disclosure allowed reviewed)))
    (should (string-match-p "Turns on:" (niwa-workspace-inbox-settings-disclosure allowed)))
    (should (string-match-p "\n\nSessions can open and update draft pull requests"
                            (niwa-workspace-inbox-settings-disclosure allowed allowed)))
    (should-not (string-match-p "draft pull requests" (niwa-workspace-inbox-settings-disclosure reviewed allowed)))))

(niwa-deftest niwa-publication-settings/acceptance-prompt-discloses-draft-pull-request-allow
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((allowed (copy-tree (niwa-workspace-inbox-connection-settings workspace connection))) prompt)
      (setf (plist-get allowed :outbox) (plist-put (plist-get allowed :outbox) :publish_permission 'allow))
      (niwa-workspace-inbox-write-settings workspace connection allowed)
      (cl-letf (((symbol-function 'niwa-workspace-current) (lambda () workspace))
                ((symbol-function 'completing-read) (lambda (&rest _) connection))
                ((symbol-function 'yes-or-no-p) (lambda (text) (setq prompt text) t)))
        (call-interactively #'niwa-workspace-inbox-accept-pending-settings))
      (should (string-match-p "Turns on: sessions can open and update draft pull requests without asking you" prompt))
      (should (string-match-p "Niwa never merges" prompt))
      (should (niwa-workspace-inbox-publish-allowed-p
               (niwa-workspace-inbox-connection-settings workspace connection)))
      (should-not (string-match-p "draft pull requests"
                                  (niwa-workspace-inbox-settings-disclosure
                                   (niwa-workspace-inbox-connection-settings workspace "other")))))))

(niwa-deftest niwa-publication-stage/reviewed-waits-for-the-owner
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((record (niwa-pub-test--stage workspace connection dir)))
      (should (eq 'pending (plist-get record :status)))
      (should-not (plist-get record :approver))
      (should (null (niwa-pub-test-adapter-calls adapter)))
      (should (cl-find (concat "publication:" (plist-get record :id)) (niwa-workspace-outbox-notices workspace)
                       :key (lambda (n) (plist-get n :key)) :test #'equal)))))

(niwa-deftest niwa-publication-publish/reviewed-again-stops-an-allow-approval
  (:quiet t)
  (niwa-pub-test--with 'sent
    (cl-flet ((held-under-allow ()
                (let ((record (niwa-pub-test--stage workspace connection dir)))
                  (niwa-pub-test--set-publish workspace connection 'allow)
                  (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash)
                                            '(:standing allow))
                  (niwa-workspace-outbox-unregister-adapter workspace connection adapter)
                  (should (eq 'held (niwa-publication-publish workspace (plist-get record :id))))
                  (plist-get record :id))))
      ;; Narrowing advances the grant epoch.
      (let ((id (held-under-allow)))
        (niwa-pub-test--set-publish workspace connection nil)
        (niwa-workspace-outbox-register-adapter workspace connection adapter)
        (should (eq 'narrowed (niwa-publication-publish workspace id))))
      ;; The setting alone also stops it, and no approval can start under `reviewed'.
      (niwa-pub-test--set-publish workspace connection nil)
      (let ((id (held-under-allow)))
        (niwa-pub-test--set-publish workspace connection nil)
        (niwa-publication--update workspace id
                                  (lambda (r) (plist-put r :grant-epoch (niwa-workspace-inbox-grant-epoch workspace connection))))
        (niwa-workspace-outbox-register-adapter workspace connection adapter)
        (should (eq 'approver-revoked (niwa-publication-publish workspace id)))
        (let ((record (niwa-publication-find workspace id)))
          (should-error (niwa-publication-approve workspace id (plist-get record :request-hash) '(:standing allow))
                        :type 'user-error)))
      (should (null (niwa-pub-test-adapter-calls adapter))))))

(niwa-deftest niwa-publication-publish/allow-still-refuses-a-rebound-checkout
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((generation "gen-1"))
      (cl-letf (((symbol-function 'niwa-github-onboarding-target)
                 (lambda (&rest _) (list :checkout "github-1" :bind-id generation :repository "owner/repo")))
                ((symbol-function 'niwa-workspace-inbox-bind-publication) #'ignore))
        ;; Rebound before the grant applies: the request stays with the owner.
        (let ((record (niwa-pub-test--stage workspace connection dir)))
          (niwa-pub-test--set-publish workspace connection 'allow)
          (setq generation "gen-2")
          (should-not (niwa-publication--approve-standing workspace (plist-get record :id)))
          (should (eq 'pending (niwa-pub-test--status workspace record))))
        ;; Rebound after the grant, before sending.
        (niwa-pub-test--set-publish workspace connection nil)
        (let ((record (niwa-pub-test--stage workspace connection dir)))
          (niwa-pub-test--set-publish workspace connection 'allow)
          (niwa-publication-approve workspace (plist-get record :id) (plist-get record :request-hash)
                                    '(:standing allow))
          (setq generation "gen-3")
          (should (eq 'stale (niwa-publication-publish workspace (plist-get record :id)))))
        (should (null (niwa-pub-test-adapter-calls adapter)))))))

(niwa-deftest niwa-publication-settings/allow-widens-only-with-acceptance
  (:quiet t)
  (niwa-pub-test--with 'sent
    (let ((epoch (niwa-workspace-inbox-grant-epoch workspace connection))
          (allowed (copy-tree (niwa-workspace-inbox-connection-settings workspace connection))))
      (setf (plist-get allowed :outbox) (plist-put (plist-get allowed :outbox) :publish_permission 'allow))
      ;; Widening waits for the owner, like a wider reply permission.
      (niwa-workspace-inbox-write-settings workspace connection allowed)
      (should-not (niwa-workspace-inbox-publish-allowed-p
                   (niwa-workspace-inbox-connection-settings workspace connection)))
      (niwa-workspace-inbox-accept-pending-settings workspace connection)
      (should (niwa-workspace-inbox-publish-allowed-p
               (niwa-workspace-inbox-connection-settings workspace connection)))
      (should (= epoch (niwa-workspace-inbox-grant-epoch workspace connection)))
      ;; Narrowing applies at once and blocks anything approved before it.
      (niwa-workspace-inbox-write-settings workspace connection (plist-put (copy-tree allowed) :outbox
                                                                           (list :reply_permission 'allow)))
      (should-not (niwa-workspace-inbox-publish-allowed-p
                   (niwa-workspace-inbox-connection-settings workspace connection)))
      (should (= (1+ epoch) (niwa-workspace-inbox-grant-epoch workspace connection))))))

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
