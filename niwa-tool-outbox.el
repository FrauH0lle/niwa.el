;;; niwa-tool-outbox.el --- Outbox tool for the responsible session -*- lexical-binding: t -*-

;;; Commentary:

;; Provides the `outbox' model tool.  Only the responsible session for an
;; event's thread may call it; workspace delivery derives permission from durable
;; settings at stage and delivery time, never from a model-supplied value.
;;
;; The reply operation takes an Inbox event and exact text.  A pull_request
;; proposes a draft from committed work; the host derives the destination,
;; captures the diff and checks publication authority separately.
;;
;; The reply handler refuses when:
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
;; one connection's pending Outbox call can never reach a different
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
(require 'niwa-selection-address)
(require 'niwa-structs)
(require 'niwa-tool-registry)
(require 'niwa-transcript-audit)
(require 'niwa-workspace)

;; `niwa-connector'
(autoload 'niwa-connector-check-outbox "niwa-connector")
(autoload 'niwa-connector-outbox-action "niwa-connector")

;; `niwa-hooks'
(defvar niwa-session-start-hook)

;; `niwa-publication'
(declare-function niwa-publication-stage "niwa-publication"
                  (workspace connection session-id thread-id directory args))

(autoload 'niwa-resource-thread-destination "niwa-resource")
(autoload 'niwa-resource-inbox-address "niwa-resource")

;; `niwa-structs'
(defvar niwa--session)

;; `niwa-workspace-inbox'
(declare-function niwa-workspace-inbox-binding-epoch "niwa-workspace-inbox"
                  (workspace connection thread-id))
(declare-function niwa-workspace-inbox-connection-settings "niwa-workspace-inbox"
                  (workspace connection))
(declare-function niwa-workspace-inbox-find-receipt-for-recipient "niwa-workspace-inbox"
                  (workspace connection event-id recipient-id))
(declare-function niwa-workspace-inbox-restore-session-tools "niwa-workspace-inbox" (session))
(declare-function niwa-workspace-inbox-route "niwa-workspace-inbox" (workspace connection thread-id))

;; `niwa-workspace-outbox'
(declare-function niwa-workspace-outbox-adapter "niwa-workspace-outbox" (workspace connection))
(declare-function niwa-workspace-outbox-deliver "niwa-workspace-outbox" (workspace send-id adapter))
(declare-function niwa-workspace-outbox-find-send "niwa-workspace-outbox" (workspace send-id))
(declare-function niwa-workspace-outbox-stage "niwa-workspace-outbox"
                  (workspace connection event-ref text session-id thread-id &optional keep-draft))

(defun niwa-tool-outbox--on-session-start ()
  "Restore Inbox tools only in workspaces with saved routing state."
  (when (and (bound-and-true-p niwa--session)
             (file-exists-p (file-name-concat
                             (niwa-workspace-state-dir (niwa-session-workspace niwa--session))
                             "state" "inbox.eld")))
    (require 'niwa-workspace-inbox)
    (niwa-workspace-inbox-restore-session-tools niwa--session)))

(add-hook 'niwa-session-start-hook #'niwa-tool-outbox--on-session-start)

;;; Public reply guidance

(defun niwa-tool-outbox--guidance-body (connection text)
  "Render approved guidance TEXT for CONNECTION, including its absence."
  (if text
      (format "Public reply guidance from the owner for %s; follow it in every Outbox text:\n%s"
              connection text)
    (format "No public reply guidance is set for %s; any earlier guidance no longer applies."
            connection)))

(defun niwa-tool-outbox-add-guidance (message connection settings)
  "Attach CONNECTION's approved guidance in SETTINGS to Inbox MESSAGE."
  (when-let* ((text (plist-get (plist-get settings :outbox) :reply_guidance))
              (body (niwa-tool-outbox--guidance-body connection text)))
    (setf (plist-get message :payload) (concat body "\n\n" (plist-get message :payload)))
    ;; The caller keeps the same mailbox record through delivery and uptake.
    (let ((audit (list :type 'reply-guidance :connection connection :version (secure-hash 'sha256 body))))
      (if (plist-member message :hook-audits)
          (push audit (plist-get message :hook-audits))
        (nconc message (list :hook-audits (list audit)))))))

(defun niwa-tool-outbox--guidance-seen (connection key)
  "Return the latest delivered guidance version for CONNECTION and KEY.
Inbox stamps its mail receipt when the engine takes the mail; queued reminder
blocks enter the transcript only at the next model input boundary."
  (save-match-data
    (or (cl-loop for span in (nreverse (niwa-transcript-audit-buffer-spans))
                 for record = (plist-get span :record)
                 thereis
                 (pcase (plist-get record :type)
                   ('reply-guidance
                    (when (equal connection (plist-get record :connection))
                      (plist-get record :version)))
                   ('injected-reminders
                    (cl-loop for entry in (reverse (plist-get record :items))
                             when (equal key (plist-get entry :type))
                             return (secure-hash 'sha256 (plist-get entry :body))))))
        (cl-loop for (kind id version) in (plist-get niwa-selection-sealed :guidance)
                 when (equal id (if (eq kind 'reply-guidance) connection key))
                 return version))))

(defun niwa-tool-outbox--check-guidance (workspace connection)
  "Return updated guidance for CONNECTION in WORKSPACE if not yet delivered."
  (let* ((settings (niwa-workspace-inbox-connection-settings workspace connection))
         (body (niwa-tool-outbox--guidance-body connection (plist-get (plist-get settings :outbox) :reply_guidance)))
         (key (cons 'reply-guidance connection)))
    (unless (equal (niwa-tool-outbox--guidance-seen connection key) (secure-hash 'sha256 body))
      (niwa-reminders-queue-turn-event (current-buffer) key body)
      body)))

;;; Tool handler

(defun niwa-tool-outbox--reply (session connection action callback args)
  "Stage ACTION from SESSION on CONNECTION with ARGS and notify CALLBACK."
  (require 'niwa-workspace-outbox)
  (let* ((keep-draft (eq (plist-get args :keep_as_draft) t))
         (workspace (niwa-session-workspace session))
         (session-id (niwa-session-session-id session))
         (event-ref (plist-get args :event_ref))
         (text (plist-get args :text))
         (receipt (niwa-workspace-inbox-find-receipt-for-recipient
                   workspace connection event-ref session-id)))
    (unless receipt
      (user-error "Outbox: no inbox event %s on connection %s for this session" event-ref connection))
    (let* ((thread-id (or (plist-get receipt :thread-id)
                          (user-error "Outbox: event %s has no reply destination" event-ref)))
           (responsible-id (niwa-workspace-inbox-route workspace connection thread-id)))
      ;; Only the responsible session may stage a reply.
      (unless (equal responsible-id session-id)
        (user-error "Outbox: session %s is not responsible for thread %s"
                    session-id thread-id))
      ;; A reused root must not let old events borrow the new rule's grant.
      (unless (and (plist-get receipt :epoch)
                   (equal (plist-get receipt :epoch)
                          (niwa-workspace-inbox-binding-epoch workspace connection thread-id)))
        (user-error "Outbox: event %s's admission has been superseded by a later binding"
                    event-ref))
      (niwa-connector-check-outbox action args)
      (if-let* ((guidance (niwa-tool-outbox--check-guidance workspace connection)))
          (funcall callback
                   (list :result
                         (json-serialize
                          (list :staged :false :status "guidance_changed"
                                :message (concat "Nothing was staged. Wait for the next model response before calling outbox again. Revise the text if needed under the current guidance:\n\n"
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
                                  :thread (niwa-resource-inbox-address connection "threads" thread-id)
                                  :send_id send-id)
                            :null-object nil)))))))
    nil))

(defun niwa-tool-outbox--pull-request (session connection callback args)
  "Stage SESSION's draft pull request on CONNECTION with ARGS and notify CALLBACK."
  (require 'niwa-publication)
  (let ((thread (niwa-resource-inbox-address connection "threads" (plist-get args :thread_id)))
        (record (niwa-publication-stage
                 (niwa-session-workspace session) connection
                 (niwa-session-session-id session) (plist-get args :thread_id)
                 (niwa-session-working-directory session)
                 (list :branch (plist-get args :branch) :update-of (plist-get args :update_of)
                       :title (plist-get args :title) :body (plist-get args :body)
                       :tests (plist-get args :tests)))))
    (funcall callback
             (list :result (json-serialize
                            (if (eq 'pending (plist-get record :status))
                                (list :staged t :thread thread :publication_id (plist-get record :id)
                                      :status "awaiting owner review"
                                      :message "Nothing is published until the owner approves this exact request.")
                              (list :staged t :thread thread :publication_id (plist-get record :id)
                                    :status (symbol-name (plist-get record :status))
                                    :message "The owner allows draft pull requests on this connection, so this exact request was approved automatically. The status shows how far it got.")))))
    nil))

(defun niwa-tool-outbox--handle (callback args)
  "Stage the connector operation in ARGS and return its result via CALLBACK."
  (let* ((session (or (bound-and-true-p niwa--session) (user-error "Outbox requires an active session")))
         (operation (plist-get args :operation))
         (thread (plist-get args :thread))
         (destination (and thread (niwa-resource-thread-destination thread)))
         (connection (or (car destination) (plist-get args :connection)))
         (workspace (niwa-session-workspace session)))
    (when (or (plist-member args :thread_id)
              (and thread (or (plist-get args :connection) (plist-get args :event_ref))))
      (user-error "Outbox: use thread for pull requests or connection and event_ref for replies"))
    (unless (and (stringp connection) (not (string-blank-p connection)))
      (user-error "Outbox: connection is required"))
    (require 'niwa-workspace-inbox)
    (let ((action (niwa-connector-outbox-action workspace connection operation)))
      (pcase (gethash "effect" action)
        ("reply" (niwa-tool-outbox--reply session connection action callback args))
        ("pull_request"
         (unless destination (user-error "Outbox: thread is required"))
         ;; Keep the connector contract and its duplicate-input check intact.
         (setq args (cl-loop for (key value) on args by #'cddr
                             append (if (eq key :thread) (list :thread_id (cdr destination))
                                      (list key value))))
         (unless (equal (niwa-session-session-id session)
                        (niwa-workspace-inbox-route workspace connection (plist-get args :thread_id)))
           (user-error "Outbox: not responsible for this thread"))
         (niwa-connector-check-outbox action args)
         (niwa-tool-outbox--pull-request session connection callback args))))))

(defun niwa-tool-outbox--render (name args result _data)
  "Show NAME's operation in ARGS and recorded RESULT, never the reply text."
  (when-let* ((record (niwa-tool-receipt result))
              (status (gethash "status" record)) ((stringp status)))
    (niwa-tool-render-receipt
     name (format "%s · %s · %s" (plist-get args :operation) status
                  (or (gethash "thread" record) (plist-get args :connection)))
     record)))

(defun niwa-tool-outbox--register ()
  "Register the Outbox tool."
  (niwa-define-tool
   :name "outbox"
   :description "Stage a reply (may post immediately) or draft pull request for your thread. Read workspace://connections/NAME for operation names and inputs. Reply: use connection and event_ref from mail. Set keep_as_draft to true to prevent posting. Follow the owner's public reply guidance; if missing or changed, nothing is staged until your next response. Only reply when the reader can review, use, decide or unblock something. Lead with the outcome and link unless guidance says otherwise. Pull request: commit and test on niwa/<name> first; supply thread, branch, title, body and tests. Owner approval of the exact diff is separate unless draft PRs are allowed. For fixes commit on the same branch and pass update_of instead of branch. Inspect uncertain sends at workspace://outbox/; do not retry them."
   :handler #'niwa-tool-outbox--handle
   :renderer '((success . niwa-tool-outbox--render))
   :async-p t
   :args ((operation string :required "Exact operation name from workspace://connections/NAME.")
          (connection string :optional "Reply: the connection shown in Inbox mail.")
          (event_ref string :optional "Reply: source event ID on that connection.")
          (text string :optional "Reply: exact text to stage.")
          (keep_as_draft boolean :optional "Reply: keep private even if posting is allowed.")
          (thread string :optional "Pull request: exact workspace://inbox/CONNECTION/threads/ID link. Omit connection and event_ref.")
          (branch string :optional "Pull request: checked-out niwa/<name> branch. Omit for updates.")
          (update_of string :optional "Update: earlier publication_id to continue on its branch.")
          (title string :optional "Pull request: one line. For updates, a review label only.")
          (body string :optional "Pull request: description. For updates, notes for the owner, not posted.")
          (tests string :optional "Pull request: test commands run on this exact commit and their results."))
   ;; Exact per-session grant only; do not advertise through preset groups.
   :groups ()))

(provide 'niwa-tool-outbox)
;;; niwa-tool-outbox.el ends here
