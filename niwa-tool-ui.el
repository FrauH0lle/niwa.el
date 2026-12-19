;;; niwa-tool-ui.el -- User interaction tool assembly -*- lexical-binding: t -*-

;;; Commentary:

;; Assembles the user-interaction tool surface and owns the small adapters for
;; agent-start, interrupt-turn, send-message, and wait-for-mail.
;; Ask lives in a focused tool module; generic, bash, and Eval prompts live in
;; the permission-prompt module.

;;; Code:

(eval-when-compile
  (require 'niwa-tool-registry)
  (require 'subr-x))

(require 'json)
(require 'niwa-agent-control)
(require 'niwa-structs)
(require 'niwa-turn)

;; `niwa-engine'
(declare-function niwa-engine-info "niwa-engine" (owner))

;; `niwa-mcp'
(defvar niwa-mcp-client-idle-timeout)

;; `niwa-pipeline'
(declare-function niwa-pipeline-active-tool-use-id
                  "niwa-pipeline" ())
(autoload 'niwa-pipeline-active-tool-use-id "niwa-pipeline")

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-save "niwa-session-artifacts"
                  (session buffer &optional settled force token acknowledge))
(autoload 'niwa-session-artifacts-save "niwa-session-artifacts")

;; `niwa-session-catalog'
(declare-function niwa-session-persistence-mail-catalog "niwa-session-catalog" (workspace &optional observe-sidecar))
(declare-function niwa-session-persistence-parse-iso-time "niwa-session-catalog" (str))
(autoload 'niwa-session-persistence-mail-catalog "niwa-session-catalog")
(autoload 'niwa-session-persistence-parse-iso-time "niwa-session-catalog")

;; `niwa-session-durability'
(declare-function niwa-session-durability-disclose "niwa-session-durability"
                  (session &optional no-prompt))
(autoload 'niwa-session-durability-disclose "niwa-session-durability")

;; `niwa-watchdog'
(autoload 'niwa-watchdog-interrupt-session "niwa-watchdog")

;; `niwa-session-persistence'
(declare-function niwa-session-persistence-mail-incarnation-p "niwa-session-persistence" (target saved))
(declare-function niwa-session-persistence-mail-store "niwa-session-persistence" (workspace))
(declare-function niwa-session-persistence-resume-id "niwa-session-persistence"
                  (workspace session-id &optional mail-target))
(declare-function niwa-session-persistence-workspace-matches-p "niwa-session-persistence"
                  (workspace saved))
(autoload 'niwa-session-persistence-mail-incarnation-p "niwa-session-persistence")
(autoload 'niwa-session-persistence-mail-store "niwa-session-persistence")
(autoload 'niwa-session-persistence-resume-id "niwa-session-persistence")
(autoload 'niwa-session-persistence-workspace-matches-p "niwa-session-persistence")
(defvar niwa-session--read-only-mode)

;; `niwa-tool-ask'
(declare-function niwa-tool-ask-register "niwa-tool-ask" ())

;; `niwa-tools'
(defvar niwa-tools--current-engine)

;; `niwa-view-agent'
(declare-function niwa-view-agent-model-details
                  "niwa-view-agent" (metadata))
(declare-function niwa-view-agent-model-label
                  "niwa-view-agent" (metadata &optional full))
(autoload 'niwa-view-agent-model-details "niwa-view-agent")
(autoload 'niwa-view-agent-model-label "niwa-view-agent")


;;
;;; agent-start tool

(defun niwa-tool-ui--deliver-result (callback value &rest args)
  "Deliver VALUE to CALLBACK as a canonical tool result."
  (apply callback
         (if (and (proper-list-p value) (plist-member value :result))
             value
           (list :result value))
         args))

(defun niwa-tool-ui--optional-string (args key)
  "Return optional argument KEY from ARGS, treating an empty string as omitted."
  (let ((value (plist-get args key)))
    (unless (equal value "") value)))

(defun niwa-tool-ui--agent (callback args)
  "Launch the agent described by ARGS and report through CALLBACK."
  (let ((task-name (plist-get args :task_name))
        (message (plist-get args :message))
        (role (niwa-tool-ui--optional-string args :role))
        (context (niwa-tool-ui--optional-string args :context))
        (model (niwa-tool-ui--optional-string args :model))
        (effort (niwa-tool-ui--optional-string args :effort)))
    (let ((cancel
           (niwa-agent-control-spawn
            niwa--session task-name message
            (lambda (outcome)
              (pcase (plist-get outcome :outcome)
                ('success
                 (let* ((record (plist-get outcome :record))
                        (path (niwa-agent-record-path record)))
                   (niwa-tool-ui--deliver-result
                    callback
                    (list
                     :result (json-serialize
                              (append (list :path path)
                                      (when-let* ((wait (plist-get outcome :lag-wait)))
                                        (list :delayed_by_editor_lag_seconds wait))))
                     :render-data
                     (list :kind 'collaboration-event
                           :event 'started
                           :path path
                           :agent-id (niwa-agent-record-id record)
                           :transcript-relative-path
                           (niwa-agent-record-conversation-location record)
                           :summary-metadata
                           (plist-get outcome :summary-metadata)
                           :model-metadata
                           (copy-tree (plist-get outcome :model-metadata))
                           :status 'running)))))
                ('error
                 (niwa-tool-ui--deliver-result
                  callback (format "Error: %s" (plist-get outcome :error))))
                ('aborted
                 (niwa-tool-ui--deliver-result
                  callback "Error: agent-start preparation aborted"))))
            :role role
            :context context
            :model model
            :effort effort
            :working-directory (niwa-tool-ui--optional-string args :working_directory)
            :parent-tool-use-id
            (niwa-pipeline-active-tool-use-id))))
      (when niwa--current-request
        (niwa-request-push-canceller niwa--current-request cancel)))))

(defun niwa-tool-ui--workspace-roots (workspace &optional limit)
  "Return live roots in WORKSPACE, optionally inspecting only LIMIT recent buffers."
  (cl-loop for buffer in (if limit (seq-take (buffer-list) limit) (buffer-list))
           for session = (buffer-local-value 'niwa--session buffer)
           when (and (niwa-session-p session)
                     (eq buffer (niwa-session-root-buffer session))
                     (not (niwa-session-audit-session session))
                     (eq workspace (niwa-session-workspace session)))
           collect session))

(defun niwa-tool-ui-root-trigger (session)
  "Return SESSION's current root trigger, or its last settled trigger."
  (if-let* ((request (buffer-local-value 'niwa--current-request (niwa-session-root-buffer session))))
      (niwa-turn-trigger (niwa-engine-info (niwa-engine-owner request)))
    (niwa-session-last-turn-trigger session)))

(defun niwa-tool-ui-workspace-roster (workspace target &optional project observe-sidecar)
  "Return WORKSPACE's root roster for TARGET and any incomplete-read warning.
PROJECT can append fields from each admitted live session or saved entry.
OBSERVE-SIDECAR receives catalog data before admission, never proof of access."
  (let* ((roots (make-hash-table :test #'equal))
         (catalog (condition-case nil
                      (when (niwa-session-persistence-mail-store workspace)
                        (niwa-session-persistence-mail-catalog workspace observe-sidecar))
                    (file-error '(:unreadable-store t))))
         rows)
    (cl-labels ((add (id title state stamp outcome trigger user-at source)
                  (unless (gethash id roots)
                    (puthash id t roots)
                    (push (append (list :address (concat "session:" id) :title title :state state)
                                  (when-let* ((time (niwa-session-persistence-parse-iso-time stamp)))
                                    (list :age_seconds (max 0 (floor (- (float-time) (float-time time))))))
                                  (when (symbolp outcome) (and outcome (list :last_outcome (symbol-name outcome))))
                                  (when (symbolp trigger) (and trigger (list :last_origin (symbol-name trigger))))
                                  (when (numberp user-at) (list :last_user_at user-at))
                                  (when project (funcall project source)))
                          rows))))
      (dolist (session (niwa-tool-ui--workspace-roots workspace))
        (add (niwa-session-session-id session) (niwa-session-name session)
             (if (eq (niwa-session-agent-root-activity session) 'idle) "idle" "busy")
             (niwa-session-updated-at session) (niwa-session-last-outcome session)
             (niwa-tool-ui-root-trigger session) (niwa-session-last-user-turn-at session) session))
      (dolist (entry (plist-get catalog :sessions))
        (let* ((summary (plist-get entry :summary))
               (id (plist-get summary :session-id))
               (path (plist-get entry :save-path)))
          (when (and (equal id (file-name-nondirectory (directory-file-name path)))
                     (niwa-session-persistence-mail-incarnation-p
                      target (plist-get summary :target-incarnation))
                     (niwa-session-persistence-workspace-matches-p
                      workspace (plist-get summary :workspace)))
            (add id (plist-get summary :session-name) "closed"
                 (plist-get summary :updated-at) (plist-get summary :last-outcome)
                 (plist-get summary :last-turn-trigger) (plist-get summary :last-user-turn-at) entry)))))
    (let ((unreadable (or (plist-get catalog :unreadable) 0)))
      (append
       (list :sessions (vconcat (sort rows :key (lambda (row) (plist-get row :address))
                                    :lessp #'string-lessp)))
       (cond
        ((plist-get catalog :unreadable-store)
         (list :warning "Saved sessions could not be read; workspace roster is incomplete."))
        ((> unreadable 0)
         (list :warning (format "%d %s could not be read; workspace roster is incomplete."
                                unreadable (if (= unreadable 1) "session" "sessions")))))))))

(defun niwa-tool-ui--interrupt-agent (args)
  "Interrupt the retained agent or workspace root turn described by ARGS."
  (let* ((result
          (let ((target (plist-get args :target)))
            (if (and (stringp target) (string-prefix-p "session:" target))
                (niwa-watchdog-interrupt-session niwa--session target (plist-get args :reason))
              (niwa-agent-control-interrupt niwa--session target))))
         (path (plist-get result :path)))
    (list :result
          (json-serialize
           (list :previous_activity
                 (symbol-name (plist-get result :previous-activity))))
          :render-data
          (list :kind 'collaboration-event
                :event 'interrupted
                :path path))))

(defun niwa-tool-ui--send-session-mail (session address message directory)
  "Commit MESSAGE from SESSION to ADDRESS; DIRECTORY must be nil."
  (when (or niwa--agent-invocation (niwa-session-audit-session session))
    (user-error "Only root sessions can send session mail"))
  (unless (string-match "\\`session:\\([[:alnum:]_-]+\\)\\'" address)
    (user-error "Invalid session address; use a session:ID mail target from sessions://"))
  (let* ((id (match-string 1 address))
         (workspace (niwa-session-workspace session)))
    (unless (and (stringp message) (not (string-empty-p message)))
      (user-error "Tool send-message message must be non-empty plain text"))
    (when directory
      (user-error "Tool send-message working_directory needs a retained agent target"))
    (when (equal id (niwa-session-session-id session))
      (user-error "Use a retained path to message your own session tree"))
    (let* ((recipient
            (or (cl-find id (niwa-tool-ui--workspace-roots workspace)
                         :key #'niwa-session-session-id :test #'equal)
                (when-let* ((buffer (niwa-session-persistence-resume-id
                                     workspace id (niwa-session-execution-target session))))
                  (buffer-local-value 'niwa--session buffer))))
           (root (and recipient (niwa-session-root-buffer recipient))))
      (unless (and (buffer-live-p root)
                   (equal id (niwa-session-session-id recipient))
                   (eq workspace (niwa-session-workspace recipient)))
        (user-error "Session is not addressable in this workspace"))
      (when (buffer-local-value 'niwa-session--read-only-mode root)
        (user-error "Session is not writable here; retry when its lease is available"))
      ;; The mailbox commit needs a durable root even before its first turn.
      (unless (niwa-session-save-path recipient)
        (niwa-session-durability-disclose recipient t)
        (unless (niwa-session-artifacts-save recipient root nil t)
          (user-error "Recipient session could not be saved")))
      (niwa-agent-control-enqueue-session-mail
       recipient (list :type 'MAIL :sender (concat "session:" (niwa-session-session-id session))
                       :recipient "/root" :payload message :timestamp (current-time)) nil)
      (list :result (format "Queued for %s." address)))))

(defun niwa-tool-ui--send-message (args)
  "Deliver the send-message described by ARGS."
  (let ((target (niwa-tool-ui--optional-string args :target))
        (message (plist-get args :message))
        (directory (niwa-tool-ui--optional-string args :working_directory)))
    (if (and target (string-prefix-p "session:" target))
        (niwa-tool-ui--send-session-mail niwa--session target message directory)
      (let* ((outcome
              (niwa-agent-control-send-message
               niwa--session target message
               :parent-tool-use-id (niwa-pipeline-active-tool-use-id)
               :working-directory directory))
             (path (plist-get outcome :path))
             (delivery (plist-get outcome :delivery)))
        (list :result (format (pcase-exhaustive delivery
                                ('started "Delivered to %s; its turn started.")
                                ('queued "Queued for %s.")
                                ('waiting "Queued for %s; it starts when a slot frees.")
                                ('held (concat "Queued for %s; its last turn exceeded the usable context, "
                                               "so it starts only after its transcript is compacted or trimmed."))
                                ('lag "Queued for %s; it starts when editor lag eases."))
                              path)
              :render-data
              (list :kind 'collaboration-event
                    :event 'interacted
                    :path path
                    :delivery delivery))))))

(defun niwa-tool-ui--wait-summary (reason)
  "Return the model-visible wait-for-mail summary for REASON."
  (pcase reason
    ('mailbox "Mailbox activity")
    ('user "User steering received")
    ('timeout "Timeout elapsed")
    (_ "Wait finished")))

(defun niwa-tool-ui--wait-agent (callback args)
  "Suspend wait-for-mail ARGS and report the wake reason through CALLBACK.
When the owning turn's MCP client accepts no progress notifications, the wait
ends before `niwa-mcp-client-idle-timeout' so the client does not abort it."
  (let* ((requested (or (plist-get args :timeout_ms)
                        niwa-agent-control--wait-default-ms))
         (limit (and niwa-tools--current-engine
                     (plist-get (niwa-engine-info niwa-tools--current-engine)
                                :niwa-mcp-idle-bounded)
                     (floor (* 900 niwa-mcp-client-idle-timeout))))
         (cut (and limit (< limit requested))))
    (when-let* ((path
                 (niwa-agent-control-wait
                  niwa--session
                  (lambda (reason)
                    (niwa-tool-ui--deliver-result
                     callback
                     (list :result
                           (if (and cut (eq reason 'timeout))
                               "Still waiting: the MCP client's idle limit ended this call. Call wait-for-mail again to keep waiting."
                             (niwa-tool-ui--wait-summary reason))
                           :render-data
                           (list :kind 'collaboration-event
                                 :event 'finished-waiting
                                 :reason reason))))
                  (if cut limit requested))))
      (let* ((session niwa--session)
             (waiter (niwa-agent-control--waiter session path))
             (cancel (lambda ()
                       (when (eq waiter
                                 (niwa-agent-control--waiter session path))
                         (niwa-agent-control-cancel-wait session path)))))
        (when niwa--current-request
          (niwa-request-push-canceller niwa--current-request cancel))
        (list :cancel cancel)))))


;;
;;; Renderers

(defun niwa-tool-ui--render-agent (_name args result render-data)
  "Return agent-start rendering for RESULT and RENDER-DATA."
  (cond
   ((and (equal (plist-get args :context) "summary")
         (or (null result) (equal result ""))
         (null render-data))
    (list :header
          (format "Preparing summary context... %s"
                  (or (plist-get args :task_name) "agent"))
          :expandable-p nil
          :vtype 'agent-preparation))
   ((and (stringp result)
         (eq 'collaboration-event (plist-get render-data :kind))
         (eq 'started (plist-get render-data :event))
         (stringp (plist-get render-data :path)))
    (let* ((path (plist-get render-data :path))
           (metadata (plist-get render-data :model-metadata))
           (model (niwa-view-agent-model-label metadata))
           (summary (plist-get render-data :summary-metadata))
           (header
            (concat
             (format "Started %s" path)
             (when model (concat " · " model))
             (when summary
               (format " · summary %s/%s%s"
                       (plist-get summary :backend)
                       (plist-get summary :model)
                       (if-let* ((effort (plist-get summary :effort)))
                           (format " (%s)" effort)
                         ""))))))
      (list :header header
            :body (string-join
                   (delq nil (list (when-let* ((details (niwa-view-agent-model-details metadata)))
                                     (concat "At launch\n" details))
                                   result))
                   "\n\n")
            :body-mode nil
            :vtype 'agent-handle
            :agent-path path
            :agent-id (plist-get render-data :agent-id)
            :agent-status (plist-get render-data :status)
            :initially-collapsed-p t)))))

(defun niwa-tool-ui--render-agent-interaction
    (name args result render-data)
  "Render an agent interaction RESULT from RENDER-DATA."
  (cond
   ((and (stringp result) (stringp (plist-get args :target))
         (string-prefix-p "session:" (plist-get args :target)))
    (list :header (format "%s: %s (message queued)" name (plist-get args :target))
          :body result :initially-collapsed-p t))
   ((and (stringp result) (stringp (plist-get render-data :path)))
    (let ((path (plist-get render-data :path)))
      (list :header (format "%s: %s (%s)"
                            (or name "send-message") path
                            (pcase (plist-get render-data :delivery)
                              ('started "started")
                              ('waiting "waiting for a slot")
                              ('lag "waiting for editor lag")
                              (_ "message queued")))
            :body (or (plist-get args :message) "")
            :body-mode nil
            :agent-path path
            :initially-collapsed-p t)))))

(defun niwa-tool-ui--render-interrupt-agent
    (name _args result render-data)
  "Render an interrupted-agent RESULT from RENDER-DATA."
  (when (and (stringp result)
             (eq (plist-get render-data :event) 'interrupted)
             (stringp (plist-get render-data :path)))
    (list :header (format "%s: %s (interrupted)"
                          (or name "interrupt-turn")
                          (plist-get render-data :path))
          :expandable-p nil)))

(defun niwa-tool-ui--render-wait-agent
    (name _args result render-data)
  "Render completed wait-for-mail RESULT from RENDER-DATA."
  (when (and (stringp result)
             (eq (plist-get render-data :event) 'finished-waiting))
    (list :header (format "%s: agents (%s)" (or name "wait-for-mail") result)
          :expandable-p nil
          :coalesce-key "wait-for-mail")))


;;
;;; Tool assembly

(defun niwa-tool-ui--register ()
  "Register the user-interaction tool surface."
  (require 'niwa-tool-ask)
  (niwa-tool-ask-register)
  (niwa-define-tool
    :name "agent-start"
    :description "Start a retained asynchronous child agent; omit role for general-purpose delegation with inherited capabilities."
    :prompt-file "prompts/tools/agent.md"
    :handler #'niwa-tool-ui--agent
    :args ((task_name string :required
                      "Free-form task name. The harness derives a unique lowercase ASCII path segment and returns the canonical path; collisions get numeric suffixes.")
           (message string :required
                    "Complete non-empty task for the child agent.")
           (role string :optional
                 "Omit for general-purpose delegation with the delegator's effective instructions and capabilities. Select a named role for its specialization.")
           (context string :optional
                       "Defaults to none. Use summary for task-focused background, a positive count for recent dialogue, or all for the complete conversation since compaction. Copies retain model-visible roles and may include actionable instructions.")
           (model string :optional
                  "Configured tier or exact BACKEND:MODEL override.")
           (effort string :optional
                   "Reasoning-effort override validated for the model.")
           (working_directory string :optional
                              "Existing directory, absolute or relative to the parent agent's directory. Stay inside the current draft, or outside draft sessions use the workspace or a registered Git worktree of its repository on the same target. Inherited by descendants; does not grant filesystem authority."))
    :async-p t
    :max-result-size 50000
    :groups (agents)
    :get-name (lambda (args) (plist-get args :task_name))
    :read-only-p t
    :renderer #'niwa-tool-ui--render-agent)
  (niwa-define-tool
    :name "interrupt-turn"
    :description "Stop one retained turn without removing the agent. Only the watchdog can stop a watched workspace session."
    :prompt-file "prompts/tools/interruptagent.md"
    :handler #'niwa-tool-ui--interrupt-agent
    :args ((target string :required "Retained agent path, or session:ID from the watchdog only.")
           (reason string :optional "Required for watchdog session targets and sent as mail before interruption. Ignored for retained agents."))
    :groups (agents)
    :read-only-p t
    :renderer '((success . niwa-tool-ui--render-interrupt-agent)))
  (niwa-define-tool
    :name "send-message"
    :description "Send a message to a retained agent, starting its turn if idle, or to another root session in this workspace."
    :prompt-file "prompts/tools/sendmessage.md"
    :handler #'niwa-tool-ui--send-message
    :contextualize (lambda (args summary)
                     (when (equal (niwa-current-origin) "/root")
                       (setq args (copy-tree args))
                       (setf (nth 2 (assq 'target args)) :required))
                     (cons args summary))
    :args ((target string :optional
                   "A retained agent path or a session:ID mail target from `sessions://`. Omit to message your immediate parent; root must supply a target.")
           (message string :required
                    "Message body to deliver.")
           (working_directory string :optional
                              "Existing directory for a retained agent's future turns, absolute or relative to the sender's directory. Stay inside the current draft, or outside draft sessions use the workspace or a registered Git worktree of its repository on the same target. Cannot redirect a running turn, /root or a session:ID target."))
    :read-only-p t
    :groups (agents)
    :renderer '((success . niwa-tool-ui--render-agent-interaction)))
  (niwa-define-tool
    :name "wait-for-mail"
    :description "Wait for mailbox activity, user steering, or timeout, not a named child; only RESULT delivery is terminal."
    :prompt-file "prompts/tools/waitagent.md"
    :handler #'niwa-tool-ui--wait-agent
    :args ((timeout_ms integer :optional
                       "Timeout in milliseconds; omitted values default to 30000, out-of-range numeric values clamp to 10000-3600000, and unrepairable values are rejected."
                       :minimum 10000 :maximum 3600000))
    :async-p t
    :read-only-p t
    :groups (agents)
    :renderer '((success . niwa-tool-ui--render-wait-agent))))

(provide 'niwa-tool-ui)

;;; niwa-tool-ui.el ends here
