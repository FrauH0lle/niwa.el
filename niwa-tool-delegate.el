;;; niwa-tool-delegate.el --- Delegate tool -*- lexical-binding: t -*-

;;; Commentary:

;; A root delegates work to a new or existing task session or reports
;; back to its requester.  `niwa-launch-policy' controls launch choices;
;; `niwa-coordination' checks authority and routes assignments and reports.

;;; Code:

(require 'niwa-coordination)
(require 'niwa-tool-registry)

(require 'niwa-launch-policy)

(autoload 'niwa-resource-request-address "niwa-resource")

(declare-function niwa-current-origin "niwa-tools" ())
(declare-function niwa-plan-read-only-p "niwa-agents" ())
(declare-function niwa-workspace-inbox-known-thread-p "niwa-workspace-inbox"
                  (workspace connection thread-id))
(declare-function niwa-workspace-router-authorized-p "niwa-workspace-router" (session destination))

(defun niwa-tool-delegate--arg (args key)
  "Return ARGS' non-empty value for KEY, or nil."
  (when-let* ((value (plist-get args key))
              ((not (equal value ""))))
    value))

(defun niwa-tool-delegate--launch-request (args)
  "Return the launch request ARGS name, for `niwa-launch-resolve'."
  (list :preset (when-let* ((preset (niwa-tool-delegate--arg args :preset)))
                  (intern preset))
        :workload (when-let* ((workload (niwa-tool-delegate--arg args :workload)))
                    (intern workload))
        :model (niwa-tool-delegate--arg args :model)
        :effort (niwa-tool-delegate--arg args :effort)))

(defun niwa-tool-delegate--request-json (request)
  "Return REQUEST's model-facing route and status."
  (append (list :request_id (plist-get request :id)
                :address (niwa-resource-request-address (plist-get request :id))
                :task_session (plist-get request :recipient-id)
                :requester_session (plist-get request :requester-id)
                :status (symbol-name (plist-get request :status))
                :provider (plist-get (plist-get request :launch) :provider))
          (when-let* ((destination (plist-get request :report-destination)))
            (list :report_destination (symbol-name destination)))
          (when-let* ((state (plist-get request :state)))
            (list :state (symbol-name state)))
          (when-let* ((summary (plist-get request :summary)))
            (list :summary summary))
          (when-let* ((question (plist-get request :question)))
            (list :question question))))

(defun niwa-tool-delegate--destination (session args)
  "Validate the explicit Inbox destination in ARGS for SESSION."
  (let ((connection (plist-get args :connection)) (thread (plist-get args :thread_id))
        (ref (plist-get args :event_ref)))
    (when (or connection thread ref)
      (require 'niwa-workspace-router)
      (if ref
          (let ((destination (cons connection (cons 'event ref))))
            (unless (and (equal (plist-get args :action) "start") (not thread)
                         (stringp connection) (stringp ref)
                         (niwa-workspace-router-authorized-p session destination))
              (user-error "Delegate event_ref needs a current one-off Router offer and no thread_id"))
            destination)
        (unless (and (stringp connection) (stringp thread))
          (user-error "Delegate needs both connection and thread_id"))
        (unless (or (niwa-coordination-owner-chat-turn-p session)
                    (niwa-workspace-router-authorized-p session (cons connection thread)))
          (user-error "Only the workspace owner's chat or thread's Router can select an Inbox thread"))
        (unless (niwa-workspace-inbox-known-thread-p
                 (niwa-session-workspace session) connection thread)
          (user-error "Delegate needs a known pair of connection and thread_id; Read workspace://inbox/"))
        (cons connection thread)))))

(defun niwa-tool-delegate--handle (callback args)
  "Handle coordination ARGS; answer CALLBACK."
  (unless (equal (niwa-current-origin) "/root")
    (error "Delegate is available only to /root"))
  (when-let* ((session (bound-and-true-p niwa--session))
              (reason (niwa-coordination-delegate-denial session)))
    (user-error "Delegate is unavailable: %s" reason))
  (when (niwa-plan-read-only-p)
    (error "Plan mode is read-only: Delegate cannot update workspace coordination"))
  (let* ((session (or (bound-and-true-p niwa--session)
                      (error "Delegate needs a niwa session")))
         (name (lambda (key) (niwa-tool-delegate--arg args key)))
         (result
          (pcase (plist-get args :action)
            ("start"
             (niwa-tool-delegate--request-json
              (niwa-coordination-delegate
               session (or (funcall name :assignment)
                           (user-error "Delegate start needs an assignment"))
               (niwa-tool-delegate--launch-request args)
               (funcall name :task_session)
               (niwa-tool-delegate--destination session args))))
            ("report"
             (niwa-tool-delegate--request-json
              (apply #'niwa-coordination-report session
                     (plist-get args :summary)
                     (if-let* ((state (niwa-tool-delegate--arg args :state)))
                         (intern state)
                       'ready)
                     ;; Omitted keeps the open question; "" or null clears it.
                     (when (plist-member args :question) (list (plist-get args :question))))))
            (action (user-error "Unknown Delegate action: %S" action)))))
    (funcall callback (list :result (json-serialize result :null-object nil)))
    nil))

(defun niwa-tool-delegate--register ()
  "Register the Delegate tool."
  (niwa-define-tool
   :name "Delegate"
   :description "Assign work to a new or existing workspace task session or report back to its requester."
   :prompt-file "prompts/tools/delegate.md"
   :handler #'niwa-tool-delegate--handle
   :async-p t
   :args ((action string :required "What to do."
                  :enum ["start" "report"])
          (assignment string :optional
                      "For start: everything the new session needs; it sees nothing else of this conversation.")
          (preset string :optional
                  "For start: the destination preset. Omit for the owner's default.")
          (workload string :optional
                    "For start: a workload such as verifier, to take its model tier from the preset.")
          (model string :optional
                 "For start: BACKEND:MODEL, only when the owner's launch menu allows it.")
          (effort string :optional "For start: reasoning effort.")
          (task_session string :optional
                        "For start: task to follow up with.")
          (connection string :optional "For start: Inbox connection.")
          (thread_id string :optional "For start: known thread ID on that connection.")
          (event_ref string :optional "For start: event reference from a Router offer with no thread_id.")
          (state string :optional
                 "For report: progress, ready, blocked, failed or dropped; default ready."
                 :enum ["progress" "ready" "blocked" "failed" "dropped"])
          (summary string :optional
                   "For report: outcome and evidence, or where you are.")
          (question string :optional
                    "For report: your one open question for the owner. Omit to keep it; \"\" clears it."))
   :groups (util)))

(provide 'niwa-tool-delegate)
;;; niwa-tool-delegate.el ends here
