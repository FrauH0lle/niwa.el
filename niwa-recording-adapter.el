;;; niwa-recording-adapter.el --- Local recording Inbox/Outbox adapter -*- lexical-binding: t -*-

;;; Commentary:

;; A local Inbox/Outbox adapter with no external service or credential.
;;
;; Implements `niwa-workspace-adapter-send' and records source ACKs.
;;
;; Before calling the callback, the adapter writes
;; a file-based acceptance receipt via `niwa-workspace-outbox-write-ack'.  If
;; Emacs is killed between that write and the outbox's `:sent' state update,
;; `niwa-workspace-outbox-replay' finds the acceptance file and marks `:sent'
;; rather than `:unknown'.
;;
;; Tests control send fate via `send-hook':
;;   nil (default) - write ack file, then call callback(t) synchronously.
;;   function      - called (adapter workspace send-record callback) instead;
;;                    can delay or skip the ack/callback to simulate crashes.
;;
;; `niwa-recording-adapter-mark-gone' marks a destination (thread-id) within
;; this adapter's own connection as definitively, permanently gone: a later
;; send addressed there is reported `gone' instead of attempted, same as a
;; real receiver's own terminal "no longer exists" reply would be -- distinct
;; from a merely missing/unknown outcome.
;;
;; `niwa-recording-connection-start' is the production entry point: it
;; registers a connection-scoped adapter and makes exactly one recovery pass
;; over that connection's own pending Inbox/Outbox state.  No polling, timer
;; or background service.

;;; Code:

(require 'niwa-workspace-outbox)
(require 'niwa-workspace-inbox)
(eval-when-compile (require 'cl-lib))

(cl-defstruct (niwa-recording-adapter
               (:constructor niwa-recording-adapter--make)
               (:copier nil))
  "In-memory recording adapter with file-based acceptance evidence.
WORKSPACE is the workspace whose ack-dir to write to.
RECEIVED is a list of acknowledged event-ids (newest first).
SENT is a list of send-records this adapter actually accepted (newest
  first) -- a `gone' outcome is never pushed here, since it was refused,
  not accepted.
GONE is a list of thread-ids this adapter treats as definitively,
  permanently gone destinations; see `niwa-recording-adapter-mark-gone'.
SEND-HOOK, when non-nil, is called (adapter workspace record callback) instead
  of the default ack-then-callback behaviour; used to simulate crash windows."
  workspace
  received
  sent
  gone
  send-hook)

(defun niwa-recording-adapter-make (workspace &optional send-hook)
  "Return a fresh recording adapter for WORKSPACE, optionally with SEND-HOOK."
  (niwa-recording-adapter--make :workspace workspace :received nil :sent nil
                                :gone nil :send-hook send-hook))

(defun niwa-recording-adapter-mark-gone (adapter thread-id)
  "Mark THREAD-ID as a definitively gone destination for ADAPTER.
A later send addressed to THREAD-ID is reported `gone' -- durable
gone-destination evidence is written when that send is actually
attempted, not here; marking alone only changes this adapter's own
simulated outcome going forward."
  (push thread-id (niwa-recording-adapter-gone adapter)))

;;; Protocol implementations

(defun niwa-recording-adapter-acknowledge (adapter event-id)
  "Record EVENT-ID as received by ADAPTER."
  (cl-pushnew event-id (niwa-recording-adapter-received adapter) :test #'equal))

(cl-defmethod niwa-workspace-adapter-send ((adapter niwa-recording-adapter)
                                           send-record callback)
  "Send SEND-RECORD via ADAPTER.
Default behaviour: when SEND-RECORD's thread-id was marked gone via
`niwa-recording-adapter-mark-gone', write durable gone-destination
evidence and call callback with `gone'.  Otherwise write file-based ack
evidence, record the send, call callback(t).
If SEND-HOOK is set, delegate to it instead."
  (let ((workspace (niwa-recording-adapter-workspace adapter))
        (send-id (plist-get send-record :id))
        (connection (plist-get send-record :connection))
        (thread-id (plist-get send-record :thread-id)))
    (cond
     ((niwa-recording-adapter-send-hook adapter)
      (funcall (niwa-recording-adapter-send-hook adapter)
               adapter workspace send-record callback))
     ((member thread-id (niwa-recording-adapter-gone adapter))
      (niwa-workspace-outbox-write-gone workspace connection thread-id send-record)
      (funcall callback 'gone))
     (t
      ;; Acceptance must survive a crash before the callback.
      (niwa-workspace-outbox-write-ack workspace send-id send-record)
      (push send-record (niwa-recording-adapter-sent adapter))
      (funcall callback t)))))

;;; Production connection startup

(defun niwa-recording-connection-start (workspace connection)
  "Start CONNECTION's recording adapter in WORKSPACE; return the adapter.
Run one recovery pass for this connection, acknowledging before any wake."
  (let ((adapter (niwa-recording-adapter-make workspace)))
    (niwa-workspace-outbox-register-adapter workspace connection adapter)
    (niwa-workspace-inbox-replay
     workspace connection
     (lambda (event-id) (niwa-recording-adapter-acknowledge adapter event-id)))
    (niwa-workspace-outbox-replay workspace adapter connection)
    adapter))

;;; Settings helpers

(defun niwa-recording-adapter-settings (connection &optional reply-permission
                                                   start-rules follow-up-when)
  "Return a settings plist for a recording CONNECTION.
REPLY-PERMISSION defaults to `allow'.  START-RULES is a list of rule plists.
FOLLOW-UP-WHEN, if given, is the matcher a later event on a bound thread
must satisfy.
The plist is suitable for `niwa-workspace-inbox-write-settings'."
  (list :connection connection
        :outbox (list :reply_permission (or reply-permission 'allow))
        :inbox (append (list :start_rules (or start-rules nil))
                       (and follow-up-when (list :follow_up_when follow-up-when)))))

(provide 'niwa-recording-adapter)
;;; niwa-recording-adapter.el ends here
