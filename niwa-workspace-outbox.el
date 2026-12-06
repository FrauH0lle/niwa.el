;;; niwa-workspace-outbox.el --- Workspace Outbox: stage, authorize, deliver -*- lexical-binding: t -*-

;;; Commentary:

;; Stage-and-send for plugin replies.  The responsible session's model calls
;; `niwa-workspace-outbox-stage' (through the StageReply tool); only the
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

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'subr-x)
(require 'niwa-workspace)
(require 'niwa-workspace-inbox)
(require 'niwa-utilities)

;;; Adapter registry (workspace + connection scoped)

(defvar niwa-workspace-outbox--adapter-registry (make-hash-table :test #'equal)
  "Maps (workspace-root . connection) -> adapter.
Set by plugin initialisation, `niwa-recording-connection-start', or test
fixtures.  Connection-scoped so one connection's delivery or recovery can
never reach a different connection's adapter.")

(defun niwa-workspace-outbox-register-adapter (workspace connection adapter)
  "Register ADAPTER for CONNECTION in WORKSPACE."
  (puthash (cons (niwa-workspace-root workspace) connection) adapter
           niwa-workspace-outbox--adapter-registry))

(defun niwa-workspace-outbox-adapter (workspace connection)
  "Return CONNECTION's registered adapter in WORKSPACE, or nil."
  (gethash (cons (niwa-workspace-root workspace) connection)
           niwa-workspace-outbox--adapter-registry))

;;; State helpers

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
  store)

(defun niwa-workspace-outbox--update (workspace send-id fn)
  "Apply FN to send SEND-ID's record in WORKSPACE and persist the result."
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

(defun niwa-workspace-outbox-sends (workspace)
  "Return WORKSPACE's send records, most recently staged first."
  (plist-get (niwa-workspace-outbox--read workspace) :sends))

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

(defun niwa-workspace-outbox-stage (workspace connection event-ref text session-id thread-id)
  "Stage TEXT as SESSION-ID's reply to EVENT-REF on THREAD-ID in WORKSPACE.
Return the record.
Persists before any delivery attempt.  Captures the current binding
generation so a later release/rebind is detectable even if the session-id
happens to repeat.  Status is `staged' only when the connection's current
ceiling AND its original start rule's current override both allow it;
otherwise `draft-only' (fail closed without CONNECTION's settings, or
without that rule in current settings).  Records the rule's name for
provenance; delivery re-derives the permission from current settings by
that name, never from this record."
  (let* ((send-id (format "send:%s:%s" event-ref (format-time-string "%s%N")))
         (generation (niwa-workspace-inbox-binding-generation workspace connection thread-id))
         (rule (niwa-workspace-inbox-thread-rule workspace connection thread-id))
         (perm (niwa-workspace-inbox-effective-permission workspace connection thread-id))
         (record (list :id send-id :connection connection :event-ref event-ref
                      :thread-id thread-id :session-id session-id :generation generation
                      :rule rule :text text :status (if (eq perm 'allow) 'staged 'draft-only)))
         (store (or (niwa-workspace-outbox--read workspace) '(:sends nil))))
    (niwa-workspace-outbox--write
     workspace (plist-put (copy-sequence store) :sends (cons record (plist-get store :sends))))
    record))

(defun niwa-workspace-outbox-revoke (workspace send-id)
  "Revoke send SEND-ID in WORKSPACE; only a not-yet-in-flight send may be."
  (let ((record (or (niwa-workspace-outbox-find-send workspace send-id)
                    (error "Unknown send: %s" send-id))))
    (unless (memq (plist-get record :status) '(staged draft-only))
      (error "Cannot revoke send %s: already %S" send-id (plist-get record :status)))
    (niwa-workspace-outbox--update workspace send-id
                                   (lambda (s) (plist-put s :status 'revoked)))))

;;; Deliver

(defun niwa-workspace-outbox-deliver (workspace send-id adapter)
  "Attempt delivery of send SEND-ID via ADAPTER in WORKSPACE.
Rechecks, immediately before sending, in order: the record is `:staged'; the
connection's own destination is not already confirmed gone (else `:gone',
without ever calling ADAPTER again); the
connection's current permission ceiling AND its original start rule's
current override both still allow it, re-derived from current settings by
the rule's name, never a cached value (else
`:draft-only-narrowed');
the current route for its thread still names the same session *at the same
binding generation* captured at staging (else `:revoked').  Only then does it
mark `:sending' and call the adapter, which MUST write acceptance evidence
before its callback runs, or gone-evidence before calling back with `gone'."
  (let ((record (or (niwa-workspace-outbox-find-send workspace send-id)
                    (error "Unknown send: %s" send-id))))
    (unless (eq 'staged (plist-get record :status))
      (error "Cannot deliver send %s: status %S" send-id (plist-get record :status)))
    (let* ((connection (plist-get record :connection))
           (thread-id (plist-get record :thread-id))
           (perm (niwa-workspace-inbox-effective-permission workspace connection thread-id))
           (current-binding (niwa-workspace-inbox-thread-binding workspace connection thread-id)))
      (cond
       ((niwa-workspace-outbox-gone-p workspace connection thread-id)
        (niwa-workspace-outbox--update
         workspace send-id (lambda (s) (plist-put s :status 'gone))))
       ((not (eq perm 'allow))
        (niwa-workspace-outbox--update
         workspace send-id (lambda (s) (plist-put s :status 'draft-only-narrowed))))
       ((not (and (equal (plist-get current-binding :session-id) (plist-get record :session-id))
                 (eql (plist-get current-binding :generation) (plist-get record :generation))))
        (niwa-workspace-outbox--update
         workspace send-id (lambda (s) (plist-put s :status 'revoked))))
       (t
        (niwa-workspace-outbox--update workspace send-id
                                       (lambda (s) (plist-put s :status 'sending)))
        (condition-case err
            (niwa-workspace-adapter-send
             adapter record
             (lambda (success)
               (niwa-workspace-outbox--update
                workspace send-id
                (lambda (s) (plist-put s :status (cond ((eq success 'gone) 'gone)
                                                       (success 'sent)
                                                       (t 'unknown)))))))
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
  (dolist (send (plist-get (niwa-workspace-outbox--read workspace) :sends))
    (when (or (null connection) (equal connection (plist-get send :connection)))
      (let ((status (plist-get send :status)) (id (plist-get send :id))
            (send-connection (plist-get send :connection)) (thread-id (plist-get send :thread-id)))
        (cond
         ((eq status 'sending)
          (niwa-workspace-outbox--update
           workspace id
           (lambda (s) (plist-put
                       s :status
                       (cond
                        ((niwa-workspace-outbox--ack-exists-p workspace id) 'sent)
                        ((equal id (niwa-workspace-outbox--gone-send-id
                                   workspace send-connection thread-id))
                         'gone)
                        (t 'unknown))))))
         ((eq status 'staged) (niwa-workspace-outbox-deliver workspace id adapter)))))))

;;; Adapter protocol (implemented by plugins; the recording adapter for now)

(cl-defgeneric niwa-workspace-adapter-send (adapter send-record callback)
  "Send SEND-RECORD via ADAPTER; call CALLBACK with one outcome.
CALLBACK takes t (accepted), nil (unknown -- no evidence either way), or
the symbol `gone' (the receiver has definitively confirmed this
destination no longer exists).  ADAPTER MUST write durable evidence
before calling back: `niwa-workspace-outbox-write-ack' for t, or
`niwa-workspace-outbox-write-gone' for `gone'.")

(provide 'niwa-workspace-outbox)
;;; niwa-workspace-outbox.el ends here
