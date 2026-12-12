;;; niwa-tool-stage-reply.el --- StageReply tool for the responsible session -*- lexical-binding: t -*-

;;; Commentary:

;; Provides the `StageReply' model tool.  Only the responsible session for an
;; event's thread may call it; workspace delivery derives permission from durable
;; settings at stage and delivery time, never from a model-supplied value.
;;
;; The tool takes three required arguments:
;;   :connection -- the source connection named in the Inbox mail
;;   :event_ref  -- the source event-id the reply addresses
;;   :text       -- the exact reply text
;;
;; The handler refuses when:
;;   - called outside a session
;;   - no Inbox record exists for the connection and event ID in this workspace
;;   - the current session is not the responsible session for that thread
;;   - a later release/rebind has superseded the event's own admission
;;     generation (an old or missing generation never borrows the thread's
;;     current rule/authority)
;;   - the text is empty
;;
;; The workspace adapter for delivery is looked up via
;; `niwa-workspace-outbox-adapter', scoped to the event's own connection so
;; one connection's pending StageReply call can never reach a different
;; connection's adapter.  When no adapter is registered for that connection,
;; only staging (no delivery) occurs.
;;
;; The owner's public reply guidance comes from the connection's accepted
;; Outbox settings.  Inbox mail and restored sessions carry it before any tool
;; use.  Only guidance delivered before a model response authorizes staging
;; from that response; all calls in the same batch share that boundary.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'subr-x)
(require 'niwa-reminders)
(require 'niwa-structs)
(require 'niwa-tool-registry)
(require 'niwa-transcript-audit)
(require 'niwa-workspace)

;; `niwa-hooks'
(defvar niwa-session-start-hook)

;; `niwa-structs'
(defvar niwa--session)

;; `niwa-workspace-inbox'
(declare-function niwa-workspace-inbox-restore-session-tools "niwa-workspace-inbox" (session))
(declare-function niwa-workspace-inbox-find-receipt-for-recipient "niwa-workspace-inbox"
                  (workspace connection event-id recipient-id))
(declare-function niwa-workspace-inbox-route "niwa-workspace-inbox" (workspace connection thread-id))
(declare-function niwa-workspace-inbox-binding-epoch "niwa-workspace-inbox"
                  (workspace connection thread-id))
(declare-function niwa-workspace-inbox-connection-settings "niwa-workspace-inbox"
                  (workspace connection))

;; `niwa-workspace-outbox'
(declare-function niwa-workspace-outbox-stage "niwa-workspace-outbox"
                  (workspace connection event-ref text session-id thread-id &optional keep-draft))
(declare-function niwa-workspace-outbox-adapter "niwa-workspace-outbox" (workspace connection))
(declare-function niwa-workspace-outbox-deliver "niwa-workspace-outbox" (workspace send-id adapter))
(declare-function niwa-workspace-outbox-find-send "niwa-workspace-outbox" (workspace send-id))

(defun niwa-tool-stage-reply--on-session-start ()
  "Restore Inbox tools only in workspaces with saved routing state."
  (when (and (bound-and-true-p niwa--session)
             (file-exists-p (file-name-concat
                             (niwa-workspace-state-dir (niwa-session-workspace niwa--session))
                             "state" "inbox.eld")))
    (require 'niwa-workspace-inbox)
    (niwa-workspace-inbox-restore-session-tools niwa--session)))

(add-hook 'niwa-session-start-hook #'niwa-tool-stage-reply--on-session-start)

;;; Public reply guidance

(defun niwa-tool-stage-reply--guidance-body (connection text)
  "Render approved guidance TEXT for CONNECTION, including its absence."
  (if text
      (format "Public reply guidance from the owner for %s; follow it in every StageReply text:\n%s"
              connection text)
    (format "No public reply guidance is set for %s; any earlier guidance no longer applies."
            connection)))

(defun niwa-tool-stage-reply-add-guidance (message connection settings)
  "Attach CONNECTION's approved guidance in SETTINGS to Inbox MESSAGE."
  (when-let* ((text (plist-get (plist-get settings :outbox) :reply_guidance))
              (body (niwa-tool-stage-reply--guidance-body connection text)))
    (setf (plist-get message :payload) (concat body "\n\n" (plist-get message :payload)))
    ;; The caller keeps the same mailbox record through delivery and uptake.
    (let ((audit (list :type 'reply-guidance :connection connection :version (secure-hash 'sha256 body))))
      (if (plist-member message :hook-audits)
          (push audit (plist-get message :hook-audits))
        (nconc message (list :hook-audits (list audit)))))))

(defun niwa-tool-stage-reply--guidance-seen (connection key)
  "Return the latest delivered guidance version for CONNECTION and KEY.
Inbox stamps its mail receipt when the engine takes the mail; queued reminder
blocks enter the transcript only at the next model input boundary."
  (save-match-data
    (cl-loop for span in (nreverse (niwa-transcript-audit-buffer-spans))
             for record = (plist-get span :record)
             thereis
             (pcase (plist-get record :type)
               ('reply-guidance
                (when (equal connection (plist-get record :connection))
                  (plist-get record :version)))
               ('injected-reminders
                (cl-loop for entry in (reverse (plist-get record :items))
                         when (equal key (plist-get entry :type))
                         return (secure-hash 'sha256 (plist-get entry :body))))))))

(defun niwa-tool-stage-reply--check-guidance (workspace connection)
  "Return updated guidance for CONNECTION in WORKSPACE if not yet delivered."
  (let* ((settings (niwa-workspace-inbox-connection-settings workspace connection))
         (body (niwa-tool-stage-reply--guidance-body connection (plist-get (plist-get settings :outbox) :reply_guidance)))
         (key (cons 'reply-guidance connection)))
    (unless (equal (niwa-tool-stage-reply--guidance-seen connection key) (secure-hash 'sha256 body))
      (niwa-reminders-queue-turn-event (current-buffer) key body)
      body)))

;;; Tool handler

(defun niwa-tool-stage-reply--handle (callback args)
  "Handle a StageReply tool call with ARGS; call CALLBACK with result."
  (require 'niwa-workspace-outbox)
  (let* ((session (or (bound-and-true-p niwa--session)
                      (user-error "StageReply requires an active session")))
         (keep-draft (pcase (plist-get args :keep_as_draft)
                       ((or 'nil :false :json-false) nil)
                       ('t t)
                       (_ (user-error "StageReply: keep_as_draft must be a boolean"))))
         (workspace (niwa-session-workspace session))
         (session-id (niwa-session-session-id session))
         (connection (let ((v (plist-get args :connection)))
                       (if (and (stringp v) (not (string-blank-p v))) v
                         (user-error "StageReply: connection is required"))))
         (event-ref (let ((v (plist-get args :event_ref)))
                      (if (and (stringp v) (not (string-empty-p v))) v
                        (user-error "StageReply: event_ref is required"))))
         (text (let ((v (plist-get args :text)))
                 (if (and (stringp v) (string-match-p "\\S-" v)) v
                   (user-error "StageReply: text must not be empty"))))
         (receipt (niwa-workspace-inbox-find-receipt-for-recipient
                   workspace connection event-ref session-id)))
    (unless receipt
      (user-error "StageReply: no inbox event %s on connection %s for this session" event-ref connection))
    (let* ((thread-id (or (plist-get receipt :thread-id)
                          (user-error "StageReply: event %s has no reply destination" event-ref)))
           (responsible-id (niwa-workspace-inbox-route workspace connection thread-id)))
      ;; Only the responsible session may stage a reply.
      (unless (equal responsible-id session-id)
        (user-error "StageReply: session %s is not responsible for thread %s"
                    session-id thread-id))
      ;; A reused root must not let old events borrow the new rule's grant.
      (unless (and (plist-get receipt :epoch)
                   (equal (plist-get receipt :epoch)
                          (niwa-workspace-inbox-binding-epoch workspace connection thread-id)))
        (user-error "StageReply: event %s's admission has been superseded by a later binding"
                    event-ref))
      (if-let* ((guidance (niwa-tool-stage-reply--check-guidance workspace connection)))
          (funcall callback
                   (list :result
                         (json-serialize
                          (list :staged :false :status "guidance_changed"
                                :message (concat "Nothing was staged. Wait for the next model response before calling StageReply again. Revise the text if needed under the current guidance:\n\n"
                                                 guidance)))))
        ;; Stage the send: permission derived from durable settings at stage time.
        (let* ((record (niwa-workspace-outbox-stage
                        workspace connection event-ref text session-id thread-id keep-draft))
               (send-id (plist-get record :id))
               (status (plist-get record :status))
               ;; Attempt immediate delivery for :staged records if this exact
               ;; connection has a registered adapter -- never another
               ;; connection's, even within the same workspace.
               (adapter (niwa-workspace-outbox-adapter workspace connection)))
          (when (and (eq status 'staged) adapter)
            (niwa-workspace-outbox-deliver workspace send-id adapter))
          ;; Return the final status after any delivery attempt.
          (let ((final-record (niwa-workspace-outbox-find-send workspace send-id)))
            (funcall callback
                     (list :result
                           (json-serialize
                            (list :staged t
                                  :status (symbol-name (plist-get final-record :status))
                                  :send_id send-id)
                            :null-object nil)))))))
    nil))

(defun niwa-tool-stage-reply--register ()
  "Register the StageReply tool."
  (niwa-define-tool
   :name "StageReply"
   :description "Stage an exact reply to an Inbox event. A reply can post immediately if policy allows it, unless you explicitly keep it as a draft. Follow the owner's public reply guidance; if you have not been given its current state, nothing is staged and the call returns it. Before staging, name what the reader can now review, use, decide or unblock; if nothing, stage nothing. By default lead with the outcome and a link when there is one, and keep engineering detail in the PR or report; the owner's reply guidance overrides this style."
   :handler #'niwa-tool-stage-reply--handle
   :async-p t
   :args ((connection string :required "The connection shown with event_ref in Inbox mail.")
          (event_ref string :required "The source event-id on that connection.")
          (text string :required "Exact reply text to stage.")
          (keep_as_draft boolean :optional "Keep this reply private as a draft, even if posting is allowed."))
   ;; No group membership: an ordinary chat's baseline preset sweeps whole
   ;; groups like `util' into its ToolSearch catalog, which would advertise
   ;; this tool even where it can never succeed.  It is reachable only by
   ;; exact name, through the per-buffer grant
   ;; `niwa-workspace-inbox--grant-stage-reply' adds for a dispatched task --
   ;; `niwa-tool-registry.el''s `(:tool NAME)' resolution does not consult
   ;; `:groups' at all, so this does not affect that grant.
   :groups ()))

(provide 'niwa-tool-stage-reply)
;;; niwa-tool-stage-reply.el ends here
