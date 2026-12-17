;;; niwa-publication.el --- Reviewed draft pull-request publication -*- lexical-binding: t -*-

;;; Commentary:

;; A dedicated, small path beside the reply Outbox for one outbound action:
;; opening a DRAFT pull request, then updating that same branch.  It reuses the
;; Outbox's adapter registry, writer claim, acknowledgement evidence and owner
;; notices, but not its reply text or permission ladder: publication needs the
;; owner's explicit approval of the exact request, unless the connection's
;; `outbox.publish_permission' is `allow'.  Then staging approves through the
;; same `niwa-publication-approve' as a standing grant (`:approver' is
;; (:standing allow), not a person), and publishing rechecks that the setting
;; still says `allow'.
;;
;;  stage    The responsible session's `Outbox' call.  Host code
;;           derives destination, base and head commits, diff and an immutable
;;           bundle from the checkout (`niwa-publication-git').  The model
;;           supplies only branch, title, body and a test report.
;;  review   `niwa-publication-review' shows all of it.  Rejecting records a
;;           decision and never contacts any publisher.
;;  approve  Binds to a hash of the exact request, and expires.
;;  publish  Rechecks authority, writes `:publishing', then asks the registered
;;           adapter to publish.  The adapter, never a model tool or shell,
;;           holds any write credential.  An uncertain outcome is `unknown' and
;;           is never retried.
;;
;; A confirmed publication stores a receipt and lets the Inbox bind the new pull
;; request thread to the originating task, so review feedback and a follow-up
;; (`:update-of' a published record: same branch, fast-forward only) stay in the
;; same session and checkout.  Test text is the session's own report, bound to
;; the commit and tree it ran on; Niwa does not run or verify it.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'subr-x)
(require 'niwa-structs)
(require 'niwa-workspace)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-outbox)
(require 'niwa-workspace-writer)
(require 'niwa-publication-git)
(require 'niwa-utilities)

(declare-function niwa-workspace-inbox-bind-publication "niwa-workspace-inbox"
                  (workspace origin-connection origin-thread connection thread-id))
(declare-function niwa-github-onboarding-target "niwa-github-onboarding"
                  (workspace connection &optional session-id directory))
(autoload 'niwa-github-onboarding-target "niwa-github-onboarding")

(defcustom niwa-publication-approval-max-age 3600
  "Seconds an approval stays valid before publishing needs a fresh one."
  :type 'natnum
  :group 'niwa)

(defvar niwa-publication-changed-functions nil
  "Abnormal hook run with (WORKSPACE) after any publication record is written.
A failing function is reported and never stops the write.")

(defvar niwa-publication-published-functions nil
  "Abnormal hook run with (WORKSPACE RECORD) after a confirmed publication.
It can run again after a crash, so functions must be idempotent.")

;;; Adapter protocol

(cl-defgeneric niwa-publication-adapter-destination (adapter)
  "Return ADAPTER's fixed (:repository OWNER/REPO :base-branch BRANCH), or nil.
Nil means ADAPTER cannot publish.  The destination never comes from a model."
  (ignore adapter)
  nil)

(cl-defgeneric niwa-publication-adapter-publish (adapter request callback)
  "Publish REQUEST via ADAPTER and call CALLBACK once.
CALLBACK takes an outcome, `sent', `refused' (definitively not published),
`gone' or `unknown', and a plist (:remote-id :url :head-sha :thread-id :reason).
For `sent', ADAPTER MUST first call `niwa-workspace-outbox-write-ack' with a
record holding the request's :id and :connection.")

;;; State

(defun niwa-publication--file (workspace)
  "Return WORKSPACE's publication state file."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "publications.eld"))

(defun niwa-publication-list (workspace &optional strict)
  "Return WORKSPACE's publications, newest first.
With STRICT, signal if an existing store cannot be read."
  (let ((file (niwa-publication--file workspace)))
    (if strict (niwa-workspace-outbox-snapshot file :items)
      (plist-get (niwa--read-data-file file) :items))))

(defun niwa-publication-find (workspace id)
  "Return publication ID in WORKSPACE, or nil."
  (cl-find id (niwa-publication-list workspace) :key (lambda (r) (plist-get r :id)) :test #'equal))

(defun niwa-publication--write (workspace items)
  "Persist ITEMS for WORKSPACE."
  (niwa--write-private-data-file (niwa-publication--file workspace) (list :items items))
  (dolist (fn niwa-publication-changed-functions)
    (condition-case err (funcall fn workspace)
      (error (niwa-diagnostic-warning
              (niwa-diagnostic-scope workspace) 'niwa
              (format "Publication change hook failed: %s" (error-message-string err)) :warning)))))

(defun niwa-publication--update (workspace id fn)
  "Apply FN to publication ID in WORKSPACE, persist it and return the new record."
  (niwa-workspace-writer-require workspace)
  (let (new)
    (niwa-publication--write
     workspace
     (mapcar (lambda (r) (if (equal (plist-get r :id) id) (setq new (funcall fn (copy-sequence r))) r))
             (niwa-publication-list workspace)))
    new))

(defun niwa-publication--hash (record)
  "Return the hash of everything a reviewer approves in RECORD."
  (secure-hash 'sha256
               (json-serialize
                (vconcat (mapcar (lambda (key) (or (plist-get record key) ""))
                                 '(:repository :checkout :bind-id :base-branch :base-sha :branch :head-sha :tree-sha
                                   :expected-remote-head :expected-remote-id :title :body :tests
                                   :diff-sha :bundle-sha))))))

(defun niwa-publication--target-current-p (workspace record)
  "Return non-nil if RECORD's checkout and binding in WORKSPACE are current.
A connection that was never onboarded has none, as when RECORD was staged."
  (let ((target (condition-case nil (niwa-github-onboarding-target workspace (plist-get record :connection))
                  (user-error nil))))
    (and (equal (plist-get record :checkout) (plist-get target :checkout))
         (equal (plist-get record :bind-id) (plist-get target :bind-id)))))

(defun niwa-publication--bundle-file (workspace id)
  "Return the bundle path for ID in WORKSPACE."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "publications"
                    (concat (replace-regexp-in-string "[^a-zA-Z0-9_-]" "_" id) ".bundle")))

;;; Stage

(defun niwa-publication--text (value what max &optional line)
  "Return VALUE if it is a non-blank string within MAX chars; else signal WHAT."
  (unless (and (stringp value) (string-match-p "\\S-" value) (<= (length value) max)
               (not (and line (string-match-p "[\n\r]" value))))
    (user-error "%s must be non-empty text of at most %d characters%s" what max
                (if line ", on one line" "")))
  value)

(defun niwa-publication-stage (workspace connection session-id thread-id directory args)
  "Stage a draft pull request for SESSION-ID in WORKSPACE; return its record.
Use CONNECTION and THREAD-ID, reading the checkout in DIRECTORY.  For an
onboarded connection DIRECTORY must be the task's worktree of that connection's
checkout; the checkout and its binding generation are part of the request.
SESSION-ID must be responsible for THREAD-ID on CONNECTION.  ARGS is a plist
with :title :body :tests and either :branch, or :update-of naming a published
record whose branch this continues."
  (niwa-workspace-writer-require workspace)
  (let* ((adapter (niwa-workspace-outbox-adapter workspace connection))
         (dest (or (and adapter (niwa-publication-adapter-destination adapter))
                   (user-error "%s cannot publish pull requests" connection)))
         (target (niwa-github-onboarding-target workspace connection session-id directory))
         (_ (when (and target (not (string-equal-ignore-case (plist-get dest :repository)
                                                              (plist-get target :repository))))
              (user-error "%s no longer publishes to its bound repository" connection)))
         (prior (when-let* ((id (plist-get args :update-of)))
                  (let ((p (niwa-publication-find workspace id)))
                    (unless (and p (eq 'published (plist-get p :status))
                                 (equal connection (plist-get p :connection))
                                 (equal session-id (plist-get p :session-id))
                                 (equal (plist-get target :bind-id) (plist-get p :bind-id))
                                 (equal (plist-get dest :base-branch) (plist-get p :base-branch))
                                 (equal (plist-get dest :repository) (plist-get p :repository)))
                      (user-error "%s is not this task's published pull request on this destination" id))
                    p)))
         (branch (if prior (plist-get prior :branch) (plist-get args :branch)))
         (base-branch (plist-get dest :base-branch))
         (receipt (plist-get prior :receipt))
         (base-sha (if prior (plist-get prior :base-sha)
                     (niwa-publication-git-base directory base-branch)))
         (id (format "pub:%s" (format-time-string "%s%N")))
         (bundle (niwa-publication--bundle-file workspace id))
         (title (niwa-publication--text (plist-get args :title) "Title" 256 t))
         (body (niwa-publication--text (plist-get args :body) "Body" 60000))
         (tests (niwa-publication--text (plist-get args :tests) "Test report" 8000)))
    (unless (equal session-id (niwa-workspace-inbox-route workspace connection thread-id))
      (user-error "Session %s is not responsible for thread %s" session-id thread-id))
    (when (equal branch base-branch) (user-error "Branch must differ from the base"))
    ;; An update starts at the last published head, not the target branch.
    (let* ((captured (niwa-publication-git-capture
                      directory branch (or (plist-get receipt :head-sha) base-sha) bundle))
           (record (append
                    (list :id id :connection connection :thread-id thread-id :session-id session-id
                          :thread-epoch (niwa-workspace-inbox-binding-epoch workspace connection thread-id)
                          :repository (plist-get dest :repository) :checkout (plist-get target :checkout)
                          :bind-id (plist-get target :bind-id) :base-branch base-branch
                          :base-sha base-sha :branch branch
                          :expected-remote-head (plist-get receipt :head-sha)
                          :expected-remote-id (plist-get receipt :remote-id)
                          :update-of (plist-get prior :id) :title title :body body :tests tests
                          :bundle bundle :status 'pending :staged-at (float-time))
                    captured)))
      (setq record (plist-put record :request-hash (niwa-publication--hash record)))
      (niwa-publication--write workspace (cons record (niwa-publication-list workspace)))
      (if (niwa-publication--approve-standing workspace id)
          (niwa-publication-find workspace id)
        (niwa-workspace-outbox-notify-owner
         workspace (concat "publication:" id)
         (format "Draft pull request awaiting review on %s: %s (M-x niwa-publication-review)"
                 (plist-get dest :repository) title))
        record))))

;;; Decide

(defun niwa-publication--destination-current-p (workspace record)
  "Return non-nil if RECORD's destination in WORKSPACE is still its adapter's."
  (when-let* ((adapter (niwa-workspace-outbox-adapter workspace (plist-get record :connection)))
              (dest (niwa-publication-adapter-destination adapter)))
    (and (equal (plist-get dest :repository) (plist-get record :repository))
         (equal (plist-get dest :base-branch) (plist-get record :base-branch)))))

(defun niwa-publication--approver-valid-p (workspace approver connection)
  "Return non-nil if APPROVER still holds owner authority over WORKSPACE.
APPROVER is nil for the Emacs or direct owner, whose authority is the
workspace writer claim and the connection's grant epoch.  A browser owner
reached through an invitation carries its id in `:invitation'; that must
still exist and be at least owner tier for this workspace.  Fail closed when
the invitation check is unavailable.  A standing grant, `(:standing allow)',
holds only while CONNECTION's current settings still say `allow'."
  (cond
   ((plist-get approver :standing)
    (niwa-workspace-inbox-publish-allowed-p
     (condition-case nil (niwa-workspace-inbox-connection-settings workspace connection)
       (error nil))))
   ((null (plist-get approver :invitation)) t)
   (t (and (fboundp 'niwa-collaboration-invitation-valid-p)
           (funcall 'niwa-collaboration-invitation-valid-p
                    (plist-get approver :invitation) 'owner (niwa-workspace-root workspace))
           t))))

(defun niwa-publication-approve (workspace id hash &optional approver)
  "Approve pending publication ID in WORKSPACE if HASH is its current request hash.
APPROVER identifies the approving browser owner as (:invitation ID), or is nil
for the Emacs or direct owner, or is (:standing allow) for the connection's
standing grant.  Publishing rechecks it, so revoking that invitation or
setting the connection back to `reviewed' cancels the approval."
  (let ((record (or (niwa-publication-find workspace id) (user-error "Unknown publication %s" id))))
    (unless (eq 'pending (plist-get record :status))
      (user-error "Only a pending request can be approved; %s is %s" id (plist-get record :status)))
    (unless (and (equal hash (plist-get record :request-hash))
                 (equal hash (niwa-publication--hash record)))
      (user-error "Publication %s changed since it was shown" id))
    (unless (and (niwa-publication--destination-current-p workspace record)
                 (niwa-publication--target-current-p workspace record))
      (user-error "The publisher no longer matches the destination shown"))
    (unless (niwa-publication--approver-valid-p workspace approver (plist-get record :connection))
      (user-error "The approver no longer holds owner access"))
    (niwa-publication--update
     workspace id
     (lambda (r) (plist-put (plist-put (plist-put (plist-put r :status 'approved) :approved-at (float-time))
                                       :approver (cond ((plist-get approver :invitation)
                                                        (list :invitation (plist-get approver :invitation)))
                                                       ((plist-get approver :standing) '(:standing allow))))
                            :grant-epoch (niwa-workspace-inbox-grant-epoch
                                          workspace (plist-get r :connection)))))))

(defun niwa-publication--approve-standing (workspace id)
  "Approve and publish ID in WORKSPACE under the connection's standing Allow.
Return non-nil if it was approved.  Anything that stops it leaves the request
pending for the owner.  It goes through `niwa-publication-approve' and
`niwa-publication-publish', so every check of an owner's approval applies."
  (let ((record (niwa-publication-find workspace id)))
    (when (condition-case nil
              (progn (niwa-publication-approve workspace id (plist-get record :request-hash) '(:standing allow))
                     t)
            (user-error nil))
      (let ((status (condition-case err (niwa-publication-publish workspace id)
                      (error (niwa-diagnostic-warning
                              (niwa-diagnostic-scope workspace) 'niwa
                              (format "Draft pull request %s was not confirmed: %s" id (error-message-string err))
                              :warning)
                             'unknown))))
        (unless (memq status '(published publishing))
          (niwa-publication--standing-failed workspace id status)))
      t)))

(defun niwa-publication--standing-failed (workspace id status)
  "Tell WORKSPACE's owner once that ID, approved under Allow, ended as STATUS."
  (niwa-workspace-outbox-notify-owner
   workspace (concat "publication:" id)
   (format "A draft pull request approved under Allow is %s (M-x niwa-publication-review)" status)))

(defun niwa-publication-reject (workspace id)
  "Reject publication ID in WORKSPACE.  Records the decision; sends nothing."
  (let ((record (or (niwa-publication-find workspace id) (user-error "Unknown publication %s" id))))
    (unless (memq (plist-get record :status) '(pending approved))
      (user-error "Cannot reject %s: it is %s" id (plist-get record :status)))
    (niwa-publication--update workspace id (lambda (r) (plist-put r :status 'rejected)))))

;;; Publish

(defun niwa-publication--block (workspace record adapter)
  "Return what blocks RECORD in WORKSPACE from using ADAPTER, or nil."
  (let* ((connection (plist-get record :connection))
         (binding (niwa-workspace-inbox-thread-binding workspace connection (plist-get record :thread-id))))
    (cond
     ((> (- (float-time) (or (plist-get record :approved-at) 0)) niwa-publication-approval-max-age)
      'expired)
     ((or (not (niwa-workspace-adapter-supports-p adapter "pull_request" (plist-get record :update-of)))
          (> (niwa-workspace-inbox-grant-epoch workspace connection) (or (plist-get record :grant-epoch) 0)))
      'narrowed)
     ((not (and (equal (plist-get binding :session) (plist-get record :session-id))
                (eql (plist-get binding :epoch) (plist-get record :thread-epoch))))
      'revoked)
     ((not (niwa-publication--approver-valid-p workspace (plist-get record :approver) connection))
      'approver-revoked)
     ((not (and (niwa-publication--destination-current-p workspace record)
                (niwa-publication--target-current-p workspace record)
                (equal (plist-get record :request-hash) (niwa-publication--hash record)))) 'stale)
     ((not (and (file-exists-p (plist-get record :bundle))
                (equal (plist-get record :bundle-sha)
                       (with-temp-buffer
                         (set-buffer-multibyte nil)
                         (insert-file-contents-literally (plist-get record :bundle))
                         (secure-hash 'sha256 (current-buffer))))))
      'stale)
     ((not (niwa-workspace-adapter-available-p adapter)) 'held))))

(defun niwa-publication-publish (workspace id)
  "Publish approved ID in WORKSPACE; return its resulting status.
Authority is rechecked from current state.  `held' means nothing was attempted
and the approval stays usable.  Any other blocker ends the request."
  (niwa-workspace-writer-require workspace)
  (let* ((record (or (niwa-publication-find workspace id) (user-error "Unknown publication %s" id)))
         (adapter (niwa-workspace-outbox-adapter workspace (plist-get record :connection))))
    (unless (eq 'approved (plist-get record :status))
      (user-error "Publication %s is %s, not approved" id (plist-get record :status)))
    (if-let* ((stop (if adapter (niwa-publication--block workspace record adapter) 'held)))
        (progn (unless (eq stop 'held)
                 (niwa-publication--update workspace id (lambda (r) (plist-put r :status stop))))
               stop)
      (niwa-publication--update workspace id (lambda (r) (plist-put r :status 'publishing)))
      (condition-case err
          (niwa-publication-adapter-publish
           adapter (niwa-publication--request record)
           (lambda (outcome &optional result) (niwa-publication--settle workspace id outcome result)))
        (niwa-workspace-outbox-refused
         (niwa-publication--settle workspace id 'refused (list :reason (cadr err))))
        (error (niwa-publication--update workspace id (lambda (r) (plist-put r :status 'unknown)))
               (signal (car err) (cdr err))))
      (plist-get (niwa-publication-find workspace id) :status))))

(defun niwa-publication--request (record)
  "Return the plist handed to the publisher for RECORD."
  (cl-loop for key in '(:id :connection :repository :base-branch :base-sha :branch :head-sha
                        :tree-sha :expected-remote-head :expected-remote-id :title :body :bundle :bundle-sha)
           append (list key (plist-get record key))))

(defun niwa-publication--settle (workspace id outcome result)
  "Record OUTCOME and RESULT for ID in WORKSPACE; announce a confirmed publication."
  (let* ((record (niwa-publication-find workspace id))
         (expected (plist-get record :expected-remote-id))
         (sent (and (eq outcome 'sent) (stringp (plist-get result :remote-id))
                    (or (not expected) (equal expected (plist-get result :remote-id)))
                    (or (not (plist-get result :thread-id))
                        (equal (format "pr:%s" (plist-get result :remote-id)) (plist-get result :thread-id)))
                    (equal (plist-get result :head-sha) (plist-get record :head-sha)))))
    (niwa-publication--update
     workspace id
     (lambda (r)
       (plist-put (if sent (plist-put r :receipt (list :remote-id (plist-get result :remote-id)
                                                       :url (plist-get result :url)
                                                       :head-sha (plist-get result :head-sha)
                                                       :thread-id (or (plist-get result :thread-id)
                                                                      (format "pr:%s" (plist-get result :remote-id)))))
                    (plist-put r :reason (plist-get result :reason)))
                  :status (cond (sent 'published) ((memq outcome '(refused gone)) outcome) (t 'unknown)))))
    (let ((settled (niwa-publication-find workspace id)))
      (cond (sent (niwa-publication--announce workspace settled))
            ;; Nobody is waiting on a standing grant, so a failure must reach the owner.
            ((plist-get (plist-get settled :approver) :standing)
             (niwa-publication--standing-failed workspace id (plist-get settled :status)))))))

(autoload 'niwa-resource-inbox-address "niwa-resource")

(defun niwa-publication-receipt-text (record)
  "Return a one-line receipt for published RECORD."
  (let ((receipt (plist-get record :receipt)))
    (format "Draft pull request %s on %s: branch %s at %s%s  %s"
            (or (plist-get receipt :url) (plist-get receipt :remote-id))
            (plist-get record :repository) (plist-get record :branch)
            (substring (plist-get record :head-sha) 0 12)
            (if (plist-get (plist-get record :approver) :standing) " (sent under Allow)" "")
            (niwa-resource-inbox-address (plist-get record :connection) "threads" (plist-get receipt :thread-id)))))

(defun niwa-publication--announce (workspace record)
  "Notify WORKSPACE's owner, bind the PR thread and run the hook for RECORD.
Binding is mandatory: without it review comments never reach the task.  A
failure is shown to the owner, kept on the record and retried by replay."
  (let ((id (plist-get record :id)))
    (condition-case err
        (niwa-workspace-outbox-notify-owner
         workspace (concat "published:" id) (niwa-publication-receipt-text record))
      (error (niwa-diagnostic-warning
              (niwa-diagnostic-scope workspace) 'niwa
              (format "Publication receipt is pending: %s" (error-message-string err)) :warning)))
    (condition-case err
        (progn
          (niwa-workspace-inbox-bind-publication
           workspace (plist-get record :connection) (plist-get record :thread-id)
           (plist-get record :connection) (plist-get (plist-get record :receipt) :thread-id))
          (run-hook-with-args 'niwa-publication-published-functions workspace record)
          (niwa-publication--update workspace id (lambda (r) (plist-put (plist-put r :announced t) :announce-error nil))))
      (error
       (let ((message (error-message-string err)))
         (niwa-workspace-outbox-notify-owner
          workspace (concat "publication-follow-up:" id)
          (format "Published %s, but review comments will not reach its task: %s"
                  (or (plist-get (plist-get record :receipt) :url) id) message))
         (niwa-publication--update workspace id (lambda (r) (plist-put r :announce-error message))))))))

(defun niwa-publication-replay (workspace connection)
  "Reconcile CONNECTION's publications in WORKSPACE after a restart.
`publishing' with acknowledgement evidence becomes `published', else
`unknown'; nothing is ever published again.  Confirmed ones finish any
pending follow-up."
  (when (condition-case nil (progn (niwa-workspace-writer-require workspace) t)
          (niwa-workspace-writer-held nil))
    (dolist (record (reverse (niwa-publication-list workspace)))
      (when (equal connection (plist-get record :connection))
        (let ((id (plist-get record :id)))
          (when (eq 'publishing (plist-get record :status))
            (let ((ack (cl-find id (niwa-workspace-outbox-acks workspace connection)
                                :key (lambda (a) (plist-get a :id)) :test #'equal)))
              (niwa-publication--settle
               workspace id (if ack 'sent 'unknown)
               (and ack (list :remote-id (plist-get ack :remote-id) :url (plist-get ack :url)
                              :head-sha (plist-get ack :head-sha) :thread-id (plist-get ack :thread-id))))))
          (let ((current (niwa-publication-find workspace id)))
            (when (and (eq 'published (plist-get current :status)) (not (plist-get current :announced)))
              (niwa-publication--announce workspace current))))))))

(provide 'niwa-publication)
;;; niwa-publication.el ends here
