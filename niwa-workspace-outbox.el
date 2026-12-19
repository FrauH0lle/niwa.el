;;; niwa-workspace-outbox.el --- Workspace Outbox: stage, authorize, deliver -*- lexical-binding: t -*-

;;; Commentary:

;; Stage-and-send for plugin replies.  The responsible session's model calls
;; `niwa-workspace-outbox-stage' (through the Outbox tool); only the
;; Outbox ever calls the plugin's send.  Staging records a stable send id,
;; the exact text, and the current binding (session-id + generation); it
;; never derives authority from anything the model supplied.  Delivery
;; re-checks authority immediately against current settings and the current
;; binding, never the snapshot taken at staging time:
;;
;;  - the connection's current reply-permission ceiling must be `allow';
;;  - the current route for (connection . thread) must still name the same
;;    session *and* the same binding generation as at staging time -- a
;;    release, or a release followed by a rebind to the very same
;;    session-id, both stop a pending send, because the generation always
;;    advances on a (re)bind.
;;
;; The adapter must write file-based acceptance evidence
;; (`niwa-workspace-outbox-write-ack') before calling its callback.  A crash
;; between that write and this module's own `:sent' update leaves `:sending'
;; with evidence on disk; replay promotes it to `:sent' and never resends.
;; Without that evidence, `:sending' becomes `:unknown' -- exposed, blind
;; resend is the one call this module never makes.
;;
;; Settings widening: `niwa-workspace-inbox-write-settings' already holds a
;; draft-only -> allow widening as `:pending' until the owner accepts it, so
;; this module always sees the narrower, currently-active ceiling and never
;; needs its own widening logic.  Accepting a pending widening never resends
;; or releases a draft already staged under the old ceiling.
;;
;; A gone destination is distinct from unknown: the adapter declares it, via
;; `niwa-workspace-outbox-write-gone', KEYED BY DESTINATION (connection +
;; thread), not by one send-id -- two different staged replies can address
;; the very same destination, and once it is confirmed gone, a LATER send
;; there must never re-contact the adapter just to learn that again.  `:gone'
;; is terminal: replay never retries it, and it is never derived merely from
;; missing evidence (that stays `:unknown').
;;
;; Reviewed replies: under the explicit `reviewed' policy the owner approves
;; one exact draft with `niwa-workspace-outbox-approve' (interactively,
;; `niwa-workspace-outbox-review', which shows the destination, the exact
;; text and the disclosure caveat first).  Approval covers that send id only,
;; needs a registered sender, and is rechecked at delivery like any grant.
;; Any narrowing of the connection's settings after staging or approval
;; permanently blocks the send, even if the same permission is granted again
;; (`niwa-workspace-inbox-grant-epoch' never goes back).

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'subr-x)
(require 'niwa-structs)
(require 'niwa-workspace)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-writer)
(require 'niwa-utilities)

(declare-function niwa-coordination-workspace-chat-id "niwa-coordination" (workspace))
(declare-function niwa-coordination--session-buffer "niwa-coordination" (workspace id))
(declare-function niwa-coordination-mail-seen-p "niwa-coordination" (buffer mail-id))
(declare-function niwa-coordination-snapshot-file "niwa-coordination" (file &optional missing marker))
(autoload 'niwa-coordination-snapshot-file "niwa-coordination")
(declare-function niwa-collaboration-notify-history-changed
                  "niwa-collaboration" (data-buffer))
(declare-function niwa-agent-control-mail-committed-p "niwa-agent-control" (session id))
(declare-function niwa-agent-control-enqueue-session-mail "niwa-agent-control"
                  (session record acknowledge &optional prepare))
(declare-function niwa-session-artifacts-save "niwa-session-artifacts" (session buffer &optional settled force token))
(declare-function niwa-session-publication-defer "niwa-session-publication" (session preparation &optional failure token))
(declare-function niwa-tools--message-delivery-block "niwa-tools" (msg))
(declare-function niwa-tools--message-transcript-block "niwa-tools" (message block))
(declare-function niwa-view-rerender "niwa-view" (&optional buffer))
(defvar niwa--session)
(defvar niwa--view-buffer)

;;; Adapter registry (workspace + connection scoped)

(defvar niwa-workspace-outbox--adapter-registry (make-hash-table :test #'equal)
  "Maps (workspace-root . connection) -> adapter.
Set by connector startup or test fixtures.  Connection-scoped so one
connection's delivery or recovery can
never reach a different connection's adapter.")

(defun niwa-workspace-outbox-register-adapter (workspace connection adapter)
  "Register ADAPTER for CONNECTION in WORKSPACE."
  (puthash (cons (niwa-workspace-root workspace) connection) adapter
           niwa-workspace-outbox--adapter-registry))

(defun niwa-workspace-outbox-adapter (workspace connection)
  "Return CONNECTION's registered adapter in WORKSPACE, or nil."
  (gethash (cons (niwa-workspace-root workspace) connection)
           niwa-workspace-outbox--adapter-registry))

(defun niwa-workspace-outbox-unregister-adapter (workspace connection adapter)
  "Remove ADAPTER for CONNECTION in WORKSPACE if still registered."
  (when (eq adapter (niwa-workspace-outbox-adapter workspace connection))
    (remhash (cons (niwa-workspace-root workspace) connection)
             niwa-workspace-outbox--adapter-registry)))

;;; State helpers

(defvar niwa-workspace-outbox-changed-functions nil
  "Abnormal hook run with (WORKSPACE) after the Outbox store is written.
A failing function is reported and never stops the write.")

(defun niwa-workspace-outbox--file (workspace)
  "Return WORKSPACE's Outbox state file path."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "outbox.eld"))

(defun niwa-workspace-outbox--read (workspace)
  "Return WORKSPACE's Outbox plist, or nil when none was ever written."
  (let ((file (niwa-workspace-outbox--file workspace)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer))))))

(defun niwa-workspace-outbox--write (workspace store)
  "Replace WORKSPACE's Outbox state with STORE, atomically.
Uses `niwa--write-private-data-file', which binds `print-length' and
`print-level' to nil around its own write: an ambient small value of
either must never silently truncate a send record on disk."
  (niwa--write-private-data-file (niwa-workspace-outbox--file workspace) store)
  (dolist (fn niwa-workspace-outbox-changed-functions)
    (condition-case err (funcall fn workspace)
      (error (niwa-diagnostic-warning
              (niwa-diagnostic-scope workspace) 'niwa
              (format "Outbox change hook failed: %s" (error-message-string err)) :warning))))
  store)

(defun niwa-workspace-outbox--update (workspace send-id fn)
  "Apply FN to send SEND-ID's record in WORKSPACE and persist the result."
  ;; Claim before the read: a stale read-modify-write from a second host
  ;; could otherwise put a `:sending' record back to `:staged'.
  (niwa-workspace-writer-require workspace)
  (let* ((store (or (niwa-workspace-outbox--read workspace) '(:sends nil)))
         (sends (mapcar (lambda (s) (if (equal (plist-get s :id) send-id)
                                        (funcall fn (copy-sequence s))
                                      s))
                       (plist-get store :sends))))
    (niwa-workspace-outbox--write workspace (plist-put (copy-sequence store) :sends sends))))

(defun niwa-workspace-outbox-find-send (workspace send-id)
  "Return send SEND-ID's record in WORKSPACE, or nil."
  (cl-find send-id (plist-get (niwa-workspace-outbox--read workspace) :sends)
           :key (lambda (s) (plist-get s :id)) :test #'equal))

(defun niwa-workspace-outbox-snapshot (file key)
  "Inspect records under KEY in FILE, rejecting malformed Outbox stores."
  (let* ((store (niwa-coordination-snapshot-file file (list key nil)))
         (items (plist-get store key)))
    (unless (and (plistp store) (plist-member store key) (proper-list-p items)
                 (cl-every (lambda (item) (and (plistp item) (stringp (plist-get item :id)))) items))
      (error "Invalid Outbox store"))
    items))

(defun niwa-workspace-outbox-sends (workspace &optional strict)
  "Return WORKSPACE's send records, most recently staged first.
With STRICT, signal if an existing store cannot be read."
  (if strict (niwa-workspace-outbox-snapshot (niwa-workspace-outbox--file workspace) :sends)
    (plist-get (niwa-workspace-outbox--read workspace) :sends)))

;;; Adapter acceptance evidence (independent of the in-process callback)

(defun niwa-workspace-outbox--ack-file (workspace send-id)
  "Return the acceptance-evidence file path for SEND-ID in WORKSPACE."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "adapter-acks"
                    (concat (replace-regexp-in-string "[^a-zA-Z0-9_-]" "_" send-id) ".eld")))

(defun niwa-workspace-outbox-write-ack (workspace send-id record)
  "Durably record, in WORKSPACE, that the receiver accepted SEND-ID's RECORD.
Called before any callback.
Called by the adapter itself, strictly before invoking the send callback: it
is independent evidence the delivery happened, kept even if the callback or
this Emacs is lost right after."
  (niwa--write-private-data-file (niwa-workspace-outbox--ack-file workspace send-id) record))

(defun niwa-workspace-outbox--ack-exists-p (workspace send-id)
  "Return non-nil when acceptance evidence for SEND-ID exists in WORKSPACE."
  (file-exists-p (niwa-workspace-outbox--ack-file workspace send-id)))

(defun niwa-workspace-outbox-acks (workspace connection)
  "Return the records CONNECTION's receiver accepted in WORKSPACE."
  (let ((dir (file-name-directory (niwa-workspace-outbox--ack-file workspace "x"))))
    (cl-loop for file in (and (file-directory-p dir) (directory-files dir t "\\.eld\\'"))
             for record = (with-temp-buffer (insert-file-contents file) (read (current-buffer)))
             when (equal (plist-get record :connection) connection) collect record)))

;;; Gone-destination evidence (destination-keyed, independent of send-id)

(defun niwa-workspace-outbox--gone-file (workspace connection thread-id)
  "Return CONNECTION + THREAD-ID's gone-destination evidence path in WORKSPACE."
  ;; Preserve the pair's boundaries independently of Emacs printer settings.
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "adapter-gone"
                    (concat (secure-hash 'sha256
                                         (json-serialize (vector connection thread-id)
                                                         :null-object nil))
                            ".eld")))

(defun niwa-workspace-outbox-write-gone (workspace connection thread-id record)
  "Durably declare, in WORKSPACE, CONNECTION + THREAD-ID's destination gone.
Called by the adapter itself, strictly before invoking its send callback
with `gone' -- independent evidence kept even if the callback or this
Emacs is lost right after.  Keyed by destination, not by one send-id: a
later send to this same destination is refused without ever reaching the
adapter again (see `niwa-workspace-outbox-deliver').
Stores only RECORD's own `:id' as the refused send-id, never a second
full copy of its text: this file exists to block future delivery and to
let a replay recognize which specific uncertain `:sending' send (if any)
this gone outcome actually belongs to, not to duplicate the Outbox's own
record of what was sent."
  (niwa--write-private-data-file
   (niwa-workspace-outbox--gone-file workspace connection thread-id)
   (list :send-id (plist-get record :id))))

(defun niwa-workspace-outbox-gone-p (workspace connection thread-id)
  "Return non-nil when CONNECTION + THREAD-ID's destination is gone in WORKSPACE."
  (file-exists-p (niwa-workspace-outbox--gone-file workspace connection thread-id)))

(defun niwa-workspace-outbox--gone-send-id (workspace connection thread-id)
  "Return the send-id CONNECTION + THREAD-ID's gone evidence names in WORKSPACE.
Nil both when there is no gone evidence at all and when reading it fails."
  (plist-get (niwa--read-data-file
              (niwa-workspace-outbox--gone-file workspace connection thread-id))
             :send-id))

;;; Stage

(defun niwa-workspace-outbox-stage (workspace connection event-ref text session-id thread-id
                                            &optional keep-draft routing-reply)
  "Stage TEXT for CONNECTION in WORKSPACE and return the record.
SESSION-ID is replying to EVENT-REF on THREAD-ID.
Persists before any delivery attempt.  Captures the current binding
generation so a later release/rebind is detectable even if the session-id
happens to repeat.  Status is `staged' only when the connection's current
ceiling AND its original start rule's current override both allow it, and
KEEP-DRAFT is nil; otherwise `draft-only' (fail closed without settings, or
without that rule in current settings).  Records the rule's name for
provenance; delivery re-derives the permission from current settings by
that name, never from this record.  ROUTING-REPLY is a stable draft ID used
only for Router templates, which always require exact approval."
  (niwa-workspace-writer-require workspace)
  (let* ((send-id (or routing-reply (format "send:%s:%s" event-ref (format-time-string "%s%N"))))
         (thread-epoch (niwa-workspace-inbox-binding-epoch workspace connection thread-id))
         (rule (niwa-workspace-inbox-thread-rule workspace connection thread-id))
         (perm (niwa-workspace-inbox-effective-permission workspace connection thread-id))
         (record (list :id send-id :connection connection :event-ref event-ref
                      :thread-id thread-id :session-id session-id :thread-epoch thread-epoch
                      :rule rule :text text
                      :status (if (and (not (or keep-draft routing-reply)) (eq perm 'allow)) 'staged 'draft-only)
                       :epoch (niwa-workspace-inbox-grant-epoch workspace connection)))
         (store (or (niwa-workspace-outbox--read workspace) '(:sends nil)))
         (sends (plist-get store :sends)))
    (or (and routing-reply (cl-find send-id sends :key (lambda (send) (plist-get send :id)) :test #'equal))
        (progn
          (when routing-reply (setq record (plist-put record :routing-reply t)))
          (niwa-workspace-outbox--write workspace (plist-put (copy-sequence store) :sends (cons record sends)))
          record))))

(defun niwa-workspace-outbox--routing-reply-text (template)
  "Fill the accepted routing TEMPLATE with code-owned values only."
  (when (and (stringp template) (not (string-blank-p template)))
    (string-replace "{status}" "assigned for review" template)))

(defun niwa-workspace-outbox-stage-routing-reply (workspace thread)
  "Ensure WORKSPACE's committed routing draft for THREAD exists, never send it."
  (condition-case err
      (let* ((owner (plist-get thread :owner))
             (connection (plist-get thread :connection))
             (thread-id (plist-get thread :thread-id))
             (lead (plist-get owner :lead))
             (session (plist-get owner :session))
             (text (niwa-workspace-outbox--routing-reply-text
                    (plist-get (plist-get thread :router) :reply-template)))
             (id (concat "send:route:"
                         (secure-hash 'sha256 (json-serialize (vector connection thread-id
                                                                      (plist-get thread :epoch) lead session))))))
        (when text
          (niwa-workspace-outbox-stage workspace connection lead text session thread-id nil id)))
    (error
     (niwa-diagnostic-warning
      (niwa-diagnostic-scope workspace) 'niwa
      (format "Outbox routing draft is pending: %s" (error-message-string err)) :warning)
     nil)))

(defun niwa-workspace-outbox--permission (workspace send)
  "Return current permission for SEND in WORKSPACE.
The connection ceiling can authorize review of a Router template, not free text."
  (let ((connection (plist-get send :connection)) (thread-id (plist-get send :thread-id)))
    (if (not (plist-get send :routing-reply))
        (niwa-workspace-inbox-effective-permission workspace connection thread-id)
      (let* ((binding (niwa-workspace-inbox-thread-binding workspace connection thread-id))
             (outbox (plist-get (niwa-workspace-inbox-connection-settings workspace connection) :outbox)))
        (if (and (eq 'router (plist-get binding :kind)) (plist-get binding :created)
                 (equal (plist-get binding :epoch) (plist-get send :thread-epoch))
                 (equal (plist-get binding :session) (plist-get send :session-id))
                 (equal (plist-get binding :lead) (plist-get send :event-ref))
                 (equal (niwa-workspace-outbox--routing-reply-text (plist-get outbox :routing_reply))
                        (plist-get send :text)))
            (plist-get outbox :reply_permission)
          'draft-only)))))

(defun niwa-workspace-outbox-revoke (workspace send-id)
  "Revoke send SEND-ID in WORKSPACE; only a not-yet-in-flight send may be."
  (niwa-workspace-writer-require workspace)
  (let ((record (or (niwa-workspace-outbox-find-send workspace send-id)
                    (error "Unknown send: %s" send-id))))
    (unless (memq (plist-get record :status) '(staged draft-only approved))
      (error "Cannot revoke send %s: already %S" send-id (plist-get record :status)))
    (niwa-workspace-outbox--update workspace send-id
                                   (lambda (s) (plist-put s :status 'revoked)))))

;;; Owner notices: one durable, deduplicated message to the workspace owner

(defun niwa-workspace-outbox--notices-file (workspace)
  "Return WORKSPACE's owner-notice file path."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "owner-notices.eld"))

(defun niwa-workspace-outbox-notices (workspace)
  "Return WORKSPACE's owner notices, newest first, as (:key :text :time) plists.
Signal an error when the saved notices cannot be read: unknown is not none."
  (let ((file (niwa-workspace-outbox--notices-file workspace)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer))))))

(defun niwa-workspace-outbox-notify-owner (workspace key text)
  "Tell WORKSPACE's owner TEXT once per KEY; return non-nil when it was new.
The notice is saved before it is shown, so a restart never repeats it, and
stays listable with `niwa-workspace-outbox-show-notices'.  It wakes no
session and is copied to no chat."
  (let ((all (niwa-workspace-outbox-notices workspace)))
    (unless (cl-find key all :key (lambda (n) (plist-get n :key)) :test #'equal)
      (niwa--write-private-data-file
       (niwa-workspace-outbox--notices-file workspace)
       (cons (list :key key :text text :time (float-time)) all))
      (niwa-diagnostic-warning (niwa-diagnostic-scope workspace) 'niwa text :warning)
      t)))

;;;###autoload
(defun niwa-workspace-outbox-show-notices ()
  "List this workspace's owner notices."
  (interactive)
  (let ((notices (niwa-workspace-outbox-notices (niwa-workspace-current))))
    (with-help-window "*niwa owner notices*"
      (dolist (n notices) (princ (format "%s\n" (plist-get n :text))))
      (unless notices (princ "No notices.\n")))))

(defun niwa-workspace-outbox--publish-receipt (workspace buffer id &optional token)
  "Commit send ID's display-only receipt in BUFFER for WORKSPACE under TOKEN."
  (with-current-buffer buffer
    (unless (niwa-session-publication-defer
             niwa--session
             (lambda (gate) (niwa-workspace-outbox--publish-receipt workspace buffer id gate))
             (lambda (err) (niwa-workspace-outbox--receipt-error workspace err)) token)
      (let ((mail-id (concat "outbox-receipt:" id)))
        (unless (niwa-coordination-mail-seen-p buffer mail-id)
          (let* ((message (list :type 'REPORT :id mail-id :sender "/outbox" :recipient "/root"
                                :meta (list :outbox-id id) :payload "Public reply sent."))
                 (block (niwa-tools--message-transcript-block
                         message (niwa-tools--message-delivery-block message)))
                 (inhibit-read-only t))
            (save-restriction
              (widen)
              (atomic-change-group
                (niwa--insert-user-role-block-at-marker block)
                (unless (niwa-session-artifacts-save niwa--session buffer nil nil token)
                  (error "Outbox receipt could not be saved"))))
            (when (buffer-live-p niwa--view-buffer)
              (niwa-view-rerender niwa--view-buffer))))
        (niwa-workspace-outbox--update
         workspace id (lambda (record) (plist-put record :chat-receipt t)))
        (when (fboundp 'niwa-collaboration-notify-history-changed)
          (niwa-collaboration-notify-history-changed buffer))))))

(defun niwa-workspace-outbox--receipt-error (workspace err)
  "Report ERR without clearing WORKSPACE's pending chat receipt."
  (niwa-diagnostic-warning
   (niwa-diagnostic-scope workspace) 'niwa
   (format "Outbox chat receipt is pending: %s" (error-message-string err)) :warning))

(defun niwa-workspace-outbox--receipt (workspace send)
  "Publish SEND's one-line receipt to WORKSPACE chat without waking it."
  (when (eq 'pending (plist-get send :chat-receipt))
    (condition-case err
        (when-let* ((chat-id (niwa-coordination-workspace-chat-id workspace))
                    (buffer (niwa-coordination--session-buffer workspace chat-id)))
          (niwa-workspace-outbox--publish-receipt workspace buffer (plist-get send :id)))
      (error
       (niwa-workspace-outbox--receipt-error workspace err)))))

(defun niwa-workspace-outbox-reconcile-chat (workspace)
  "Publish receipts still pending for WORKSPACE's new or existing chat."
  (condition-case err
      (dolist (send (reverse (plist-get (niwa-workspace-outbox--read workspace) :sends)))
        (when (eq 'pending (plist-get send :chat-receipt))
          (niwa-workspace-writer-require workspace)
          (niwa-workspace-outbox--receipt workspace send)))
    (error
     (niwa-diagnostic-warning (niwa-diagnostic-scope workspace) 'niwa
                              (format "Outbox receipts are pending: %s" (error-message-string err)) :warning))))

(autoload 'niwa-resource-inbox-address "niwa-resource")

(defun niwa-workspace-outbox--observer-copy (workspace send subscription target)
  "Publish SEND for SUBSCRIPTION in WORKSPACE on TARGET, or leave it pending."
  (pcase (and target (niwa-workspace-inbox-session-status workspace (car subscription) target))
    ('(:deleted) t)
    (`(,(or :live :resumed) ,buffer)
     (let* ((session (buffer-local-value 'niwa--session buffer))
            (id (concat "outbox-context:" (plist-get send :id))))
       (unless (niwa-agent-control-mail-committed-p session id)
         (niwa-agent-control-enqueue-session-mail
          session (list :type 'MAIL :id id :sender "/outbox" :recipient "/root"
                        :timestamp (current-time)
                        :meta (list :connection (plist-get send :connection)
                                    :thread-id (plist-get send :thread-id)
                                    :epoch (plist-get send :thread-epoch)
                                    :subscription (cdr subscription))
                        :payload (format "Sent public reply on %s (read-only context):\n\n%s"
                                         (niwa-resource-inbox-address (plist-get send :connection) "threads"
                                                                      (plist-get send :thread-id))
                                         (plist-get send :text))) nil))
       t))))

(defun niwa-workspace-outbox--notify-observers (workspace send)
  "Deliver SEND's pending copies to still-subscribed sessions in WORKSPACE."
  (when-let* ((pending (plist-get send :pending-observers)))
    (condition-case err
        (let* ((binding (niwa-workspace-inbox-thread-binding
                         workspace (plist-get send :connection) (plist-get send :thread-id)))
               (eligible (and (equal (plist-get binding :epoch) (plist-get send :thread-epoch))
                              (plist-get binding :subscriptions)))
               (_ (require 'niwa-coordination))
               (chat (niwa-coordination-workspace-chat-id workspace))
               (writer (and eligible (niwa-workspace-inbox--resolve-session workspace (plist-get send :session-id))))
               (target (and writer (niwa-session-execution-target writer)))
               (left (cl-remove-if (lambda (subscription)
                                     (or (not (member subscription eligible)) (equal (car subscription) chat)
                                         ;; One broken mailbox keeps only its own copy pending.
                                         (condition-case err
                                             (niwa-workspace-outbox--observer-copy workspace send subscription target)
                                           (error
                                            (niwa-diagnostic-warning
                                             (niwa-diagnostic-scope workspace) 'niwa
                                             (format "Outbox context for %s is pending: %s"
                                                     (car subscription) (error-message-string err))
                                             :warning)
                                            nil))))
                                   pending)))
          (unless (equal left pending)
            (niwa-workspace-outbox--update
             workspace (plist-get send :id) (lambda (record) (plist-put record :pending-observers left)))))
      (error
       (niwa-diagnostic-warning
        (niwa-diagnostic-scope workspace) 'niwa
        (format "Outbox observer context is pending: %s" (error-message-string err)) :warning)))))

(defun niwa-workspace-outbox--announce (workspace send)
  "Publish notifications of a confirmed SEND in WORKSPACE, without resending."
  (niwa-workspace-outbox--receipt workspace send)
  (niwa-workspace-outbox--notify-observers workspace send))

;;; Review: one exact approval under the `reviewed' policy

(defun niwa-workspace-outbox-approve (workspace send-id hash)
  "Approve SEND-ID in WORKSPACE once, if HASH matches the current draft.
Return the sender for the reviewed connection."
  (let (adapter)
    (niwa-workspace-outbox--update
     workspace send-id
     (lambda (record)
       (unless (eq 'draft-only (plist-get record :status))
         (user-error "This reply is no longer a draft (%s)" (niwa-workspace-outbox--status-label record)))
       (unless (equal hash (niwa-workspace-outbox-review-hash record))
         (user-error "Draft %s changed since it was shown" send-id))
       (unless (niwa-workspace-inbox-permits-p (niwa-workspace-outbox--permission workspace record) 'reviewed)
         (user-error "Current policy does not allow reviewed replies"))
       (let ((connection (plist-get record :connection)))
         (unless (setq adapter (niwa-workspace-outbox-adapter workspace connection))
           (user-error "No sender is registered for %s; this draft can only be read" connection))
         (setf (plist-get record :status) 'approved
               (plist-get record :epoch) (niwa-workspace-inbox-grant-epoch workspace connection)
               (plist-get record :review-hash) hash)
         (cl-remf record :reason)
         record)))
    (or adapter (user-error "No such Outbox send"))))

(defun niwa-workspace-outbox--status-label (record)
  "Return the Outbox status label for RECORD."
  (let ((status (plist-get record :status)))
    (if (eq status 'refused) "not sent" (symbol-name status))))

(defun niwa-workspace-outbox-describe (workspace send-id &optional receipt-only)
  "Return the disclosure caveat, then SEND-ID's destination and text in WORKSPACE.
When RECEIPT-ONLY is non-nil, require a published chat receipt for SEND-ID."
  (let ((record (niwa-workspace-outbox-find-send workspace send-id)))
    (unless (and record (or (not receipt-only)
                            (and (eq 'sent (plist-get record :status))
                                 (eq t (plist-get record :chat-receipt)))))
      (user-error "No such Outbox %s" (if receipt-only "receipt" "send")))
    (niwa-workspace-outbox--description record)))

(defun niwa-workspace-outbox--description (record)
  "Describe the exact reply in RECORD for review."
  (format "%s\n\nReply on %s (connection %s), %s%s; event %s:\n\n%s"
          niwa-workspace-inbox-disclosure
          (plist-get record :thread-id) (plist-get record :connection)
          (niwa-workspace-outbox--status-label record)
          (if-let* ((reason (plist-get record :reason))) (format " (%s)" reason) "")
          (plist-get record :event-ref) (plist-get record :text)))

;;;###autoload
(defun niwa-workspace-outbox-review (workspace send-id)
  "Review SEND-ID in WORKSPACE, including revoked or uncertain sends.
Choose by status and destination.  Read the original text, or explicitly
approve a draft if a sender is registered.  The text cannot be edited here."
  (interactive
   (let* ((workspace (niwa-workspace-current))
          (choices (mapcar (lambda (s)
                             (cons (format "%s: %s / %s (%s)" (niwa-workspace-outbox--status-label s)
                                           (plist-get s :connection) (plist-get s :thread-id) (plist-get s :id))
                                   (plist-get s :id)))
                           (niwa-workspace-outbox-sends workspace))))
     (unless choices (user-error "No sends to review in this workspace"))
     (list workspace (cdr (assoc (completing-read "Review Outbox send: " choices nil t) choices)))))
  (let ((record (or (niwa-workspace-outbox-find-send workspace send-id)
                    (user-error "No such Outbox send"))))
    (with-current-buffer (get-buffer-create "*niwa reply review*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (special-mode)
        (insert (niwa-workspace-outbox--description record) "\n\n")
        (when (eq 'draft-only (plist-get record :status))
          (if (niwa-workspace-outbox-adapter workspace (plist-get record :connection))
              (let ((hash (niwa-workspace-outbox-review-hash record)))
                (insert-text-button
                 "[Approve and post exactly this reply publicly]"
                 'action (lambda (_) (niwa-workspace-outbox--review-approve workspace send-id hash))
                 'follow-link t))
            (insert "No sender is registered for this draft; it can only be read."))))
      (goto-char (point-min))
      (pop-to-buffer (current-buffer)))))

(defun niwa-workspace-outbox-review-hash (record)
  "Return the hash of what a reviewer sees of send RECORD: destination and text."
  (secure-hash 'sha256 (json-serialize (vector (plist-get record :id) (plist-get record :connection)
                                               (plist-get record :thread-id) (plist-get record :event-ref)
                                               (plist-get record :text)))))

(defun niwa-workspace-outbox-approve-reviewed (workspace send-id hash)
  "Approve and deliver draft SEND-ID in WORKSPACE if HASH still matches it.
HASH is `niwa-workspace-outbox-review-hash' of what the reviewer saw.  Signal a
`user-error' for anything else, including a draft that is no longer a draft, so
a repeated approval cannot post twice.  Approval and delivery recheck the
policy and the binding.  Return the send's status afterwards, or `held'."
  (let* ((adapter (niwa-workspace-outbox-approve workspace send-id hash))
         (outcome (niwa-workspace-outbox-deliver workspace send-id adapter)))
    (if (eq outcome 'held) 'held
      (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status))))

(defun niwa-workspace-outbox--review-approve (workspace send-id hash)
  "Ask, then approve and deliver SEND-ID in WORKSPACE if HASH still matches."
  (when (yes-or-no-p "Post exactly this reply publicly? ")
    (niwa-workspace-outbox-approve-reviewed workspace send-id hash)))

;;; Deliver

(defun niwa-workspace-outbox--owner-p (workspace)
  "Return non-nil when this Emacs may write WORKSPACE's Outbox.
Otherwise warn why and return nil: the sends stay `staged'.  Claims before
any durable state is read."
  (condition-case err (progn (niwa-workspace-writer-require workspace) t)
    (niwa-workspace-writer-held
     (niwa-diagnostic-warning (niwa-diagnostic-scope workspace) 'niwa
                              (concat (error-message-string err) "  Staged sends stay staged.")
                              :warning)
     nil)))

(defun niwa-workspace-outbox-deliver (workspace send-id adapter)
  "Attempt delivery of SEND-ID in WORKSPACE via ADAPTER, or return `held'.
Held means no attempt was made: another live host owns this workspace's
sends, and the send stays `staged'.  Otherwise see
`niwa-workspace-outbox--deliver'."
  (if (niwa-workspace-outbox--owner-p workspace)
      (niwa-workspace-outbox--deliver workspace send-id adapter)
    'held))

(defun niwa-workspace-outbox--deliver (workspace send-id adapter)
  "Attempt delivery of send SEND-ID via ADAPTER in WORKSPACE.
Only `staged' and `approved' replies qualify.  Return an approved reply
without matching proof to draft.  Recheck destination, connector limits,
grant epoch, current connection and original rule permissions, and the
session and binding generation captured at staging.  Only then mark the
reply `sending'.  ADAPTER must write acceptance or gone evidence before
reporting success or a gone destination."
  (let ((record (or (niwa-workspace-outbox-find-send workspace send-id)
                    (error "Unknown send: %s" send-id))))
    (unless (memq (plist-get record :status) '(staged approved))
      (error "Cannot deliver send %s: status %S" send-id (plist-get record :status)))
    (let* ((connection (plist-get record :connection))
           (thread-id (plist-get record :thread-id))
           (perm (niwa-workspace-outbox--permission workspace record))
           (current-binding (niwa-workspace-inbox-thread-binding workspace connection thread-id)))
      (cond
       ((and (eq 'approved (plist-get record :status))
             (not (equal (plist-get record :review-hash) (niwa-workspace-outbox-review-hash record))))
        (niwa-workspace-outbox--update
         workspace send-id
         (lambda (s)
           (cl-remf s :review-hash)
           (cl-remf s :epoch)
           (setf (plist-get s :status) 'draft-only
                 (plist-get s :reason) "Approval missing or changed; review again before posting")
           s)))
       ((niwa-workspace-outbox-gone-p workspace connection thread-id)
        (niwa-workspace-outbox--update
         workspace send-id (lambda (s) (plist-put s :status 'gone))))
       ((or (not (niwa-workspace-adapter-supports-p adapter "reply" (plist-get record :text)))
            (> (niwa-workspace-inbox-grant-epoch workspace connection)
               (or (plist-get record :epoch) 0))
            (not (niwa-workspace-inbox-permits-p
                  perm (if (eq 'approved (plist-get record :status)) 'reviewed 'allow))))
        (niwa-workspace-outbox--update
         workspace send-id (lambda (s) (plist-put s :status 'draft-only-narrowed))))
       ((not (and (equal (plist-get current-binding :session) (plist-get record :session-id))
                 (eql (plist-get current-binding :epoch) (plist-get record :thread-epoch))))
        (niwa-workspace-outbox--update
         workspace send-id (lambda (s) (plist-put s :status 'revoked))))
       ((not (niwa-workspace-adapter-available-p adapter)) 'held)
       (t
        (niwa-workspace-outbox--update
         workspace send-id
         (lambda (s) (plist-put (plist-put s :status 'sending)
                                :pending-observers (plist-get current-binding :subscriptions))))
        (condition-case err
            (niwa-workspace-adapter-send
             adapter record
             (lambda (success &optional reason)
               (niwa-workspace-outbox--settle
                workspace send-id (pcase success
                                    ((or 'gone 'refused) success)
                                    ('t 'sent)
                                    (_ 'unknown))
                reason)))
          (niwa-workspace-outbox-refused
           (niwa-workspace-outbox--settle workspace send-id 'refused (cadr err)))
          (error
           (niwa-workspace-outbox--update workspace send-id
                                          (lambda (s) (plist-put s :status 'unknown)))
           (signal (car err) (cdr err)))))))))

;;; Replay

(defun niwa-workspace-outbox-replay (workspace adapter &optional connection)
  "Reconcile WORKSPACE's Outbox state on restart via ADAPTER.
`:sending' with acceptance evidence on disk becomes `:sent'; without it,
`:unknown' -- UNLESS this exact send's own id is the one a destination's
gone evidence names, in which case it becomes `:gone' instead.
Acceptance evidence is always checked first: a destination becoming gone
afterward, from some OTHER later send, can never retroactively decide
this earlier send's own uncertain fate, since this send's own evidence
\(or lack of it) is the only thing that actually answers whether it was
accepted before the crash; the gone marker only answers which, if any,
of this destination's sends it itself was about.  None of `:sent',
`:unknown' or `:gone' is ever resent on a later replay.  `:staged'
retries delivery, which reapplies every current-settings,
current-binding and gone check itself.  CONNECTION, when given, scopes
this to that connection's own sends only: a connection's own
startup/recovery must never settle or resend another connection's
pending work."
  (dolist (send (and (niwa-workspace-outbox--owner-p workspace)
                     (plist-get (niwa-workspace-outbox--read workspace) :sends)))
    (when (or (null connection) (equal connection (plist-get send :connection)))
      (let ((status (plist-get send :status)) (id (plist-get send :id))
            (send-connection (plist-get send :connection)) (thread-id (plist-get send :thread-id)))
        (cond
         ((or (eq status 'sending)
              (and (eq status 'unknown)
                   (or (niwa-workspace-outbox--ack-exists-p workspace id)
                       (equal id (niwa-workspace-outbox--gone-send-id
                                  workspace send-connection thread-id)))))
          (niwa-workspace-outbox--settle
           workspace id
           (cond
            ((niwa-workspace-outbox--ack-exists-p workspace id) 'sent)
            ((equal id (niwa-workspace-outbox--gone-send-id workspace send-connection thread-id)) 'gone)
            (t 'unknown)) nil))
         ((eq status 'sent) (niwa-workspace-outbox--announce workspace send))
         ((memq status '(staged approved))
          ;; One failing send must not stop the others being recovered.
          (condition-case err
              (niwa-workspace-outbox-deliver workspace id adapter)
            (error (niwa-diagnostic-warning
                    (niwa-diagnostic-scope workspace) 'niwa
                    (format "Send %s is unknown after an error: %s" id
                            (error-message-string err))
                    :warning)))))))))

(defun niwa-workspace-outbox--settle (workspace send-id status reason)
  "Set SEND-ID's STATUS in WORKSPACE and record its safe refusal REASON."
  (niwa-workspace-outbox--update
   workspace send-id
   (lambda (send)
     (when (and (eq status 'sent) (not (eq 'sent (plist-get send :status))))
       (setq send (plist-put send :chat-receipt 'pending)))
     (setf (plist-get send :status) status)
     (if (and (eq 'refused status) reason) (plist-put send :reason reason) send)))
  (when (eq status 'sent)
    (niwa-workspace-outbox--announce workspace (niwa-workspace-outbox-find-send workspace send-id)))
  (when (and (eq 'refused status) reason)
    (niwa-diagnostic-warning (niwa-diagnostic-scope workspace) 'niwa
                             (format "Send %s was refused: %s" send-id reason) :warning)))

(defun niwa-workspace-outbox-reconcile-send (workspace connection send-id outcome evidence)
  "Settle an uncertain SEND-ID for CONNECTION in WORKSPACE from OUTCOME.
Store EVIDENCE for `sent' or `gone' before settling.  Never call the adapter."
  (when (niwa-workspace-outbox--owner-p workspace)
    (let ((send (niwa-workspace-outbox-find-send workspace send-id)))
      (when (and (equal connection (plist-get send :connection))
                 (memq (plist-get send :status) '(sending unknown))
                 (memq outcome '(sent gone refused)))
        (pcase outcome
          ('sent (niwa-workspace-outbox-write-ack workspace send-id (append evidence send)))
          ('gone (niwa-workspace-outbox-write-gone
                  workspace connection (plist-get send :thread-id) send)))
        (niwa-workspace-outbox--settle workspace send-id outcome (plist-get evidence :reason))))))

;;; Adapter protocol

(define-error 'niwa-workspace-outbox-refused
  "Adapter refused a send before contacting its receiver")

(cl-defgeneric niwa-workspace-adapter-supports-p (adapter operation value)
  "Whether ADAPTER imposes no further restriction on OPERATION and VALUE."
  (ignore adapter operation value)
  t)

(cl-defgeneric niwa-workspace-adapter-available-p (adapter)
  "Return non-nil if ADAPTER can begin a send now."
  (ignore adapter)
  t)

(cl-defgeneric niwa-workspace-adapter-send (adapter send-record callback)
  "Send SEND-RECORD via ADAPTER; call CALLBACK with one outcome.
CALLBACK takes t (accepted), nil (unknown -- no evidence either way),
`refused' (definitively not posted), or `gone' (confirmed deleted).
For `refused', pass a safe optional reason, never content or credentials.
ADAPTER MUST write durable evidence
before calling back: `niwa-workspace-outbox-write-ack' for t, or
`niwa-workspace-outbox-write-gone' for `gone'.")

(provide 'niwa-workspace-outbox)
;;; niwa-workspace-outbox.el ends here
