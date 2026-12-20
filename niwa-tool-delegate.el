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
(autoload 'niwa-resource-thread-destination "niwa-resource")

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
                  (or (intern-soft preset)
                      (niwa-launch--reject 'unlisted-preset "Preset %s is not on the launch menu" preset)))
        :workload (when-let* ((workload (niwa-tool-delegate--arg args :workload)))
                    (or (intern-soft workload)
                        (niwa-launch--reject 'unknown-workload "Unknown workload %s" workload)))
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
  (let ((connection (plist-get args :connection)) (thread (plist-get args :thread))
        (ref (plist-get args :event_ref)))
    (when (plist-member args :thread_id)
      (user-error "Use thread with an exact Inbox address"))
    (when (or connection thread ref)
      (unless (and (equal (plist-get args :action) "start") (not (and thread (or connection ref))))
        (user-error "Only start accepts a destination: thread or connection with event_ref"))
      (require 'niwa-workspace-router)
      (if (not thread)
          (let ((destination (cons connection (cons 'event ref))))
            (unless (and (stringp connection) (stringp ref)
                         (niwa-workspace-router-authorized-p session destination))
              (user-error "Use connection and event_ref from a current one-off Router offer"))
            destination)
        (let ((destination (niwa-resource-thread-destination thread)))
          (unless (or (niwa-coordination-owner-chat-turn-p session)
                      (niwa-workspace-router-authorized-p session destination))
            (user-error "Only the workspace owner's chat or thread's Router can select an Inbox thread"))
          (unless (niwa-workspace-inbox-known-thread-p
                   (niwa-session-workspace session) (car destination) (cdr destination))
            (user-error "Choose a known thread from workspace://inbox/"))
          destination)))))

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
         (destination (niwa-tool-delegate--destination session args))
         (result
          (pcase (plist-get args :action)
            ("start"
             (niwa-tool-delegate--request-json
              (niwa-coordination-delegate
               session (or (funcall name :assignment)
                           (user-error "Delegate start needs an assignment"))
               (niwa-tool-delegate--launch-request args)
               (funcall name :task_session) destination)))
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
    (when (plist-get args :thread)
      (setq result (plist-put result :thread (plist-get args :thread))))
    (funcall callback (list :result (json-serialize result :null-object nil)))
    nil))

(defun niwa-tool-delegate--render (name args result _data)
  "Show NAME's action from ARGS with the recorded task and state in RESULT."
  (when-let* ((record (niwa-tool-receipt result))
              (task (gethash "task_session" record)) ((stringp task))
              (state (or (gethash "state" record) (gethash "status" record)))
              ((stringp state)))
    (niwa-tool-render-receipt
     name (format "%s · %s · %s" (plist-get args :action) state task) record)))

(defun niwa-tool-delegate--register ()
  "Register the Delegate tool."
  (niwa-define-tool
   :name "delegate"
   :description "Assign work to a new or existing workspace task session or report back to its requester."
   :prompt-file "prompts/tools/delegate.md"
   :display-arg (lambda (args)
                  (if (equal (plist-get args :action) "report")
                      (concat "report " (or (plist-get args :state) "ready"))
                    (concat "start " (string-remove-prefix "workspace://inbox/"
                                                           (or (plist-get args :thread) (plist-get args :task_session)
                                                               (plist-get args :event_ref) "")))))
   :handler #'niwa-tool-delegate--handle
   :renderer '((success . niwa-tool-delegate--render))
   :async-p t
   :max-result-size 50000
   :args ((action string :required "What to do."
                  :enum ["start" "report"])
          (assignment string :optional
                      "Required for start: the full assignment, or a short routing note for a Router offer.")
          (preset string :optional
                  "New task only: destination preset. Omit for the owner's default.")
          (workload string :optional
                    "New task only: workload name from the destination preset, such as verifier.")
          (model string :optional
                 "New task only: BACKEND:MODEL allowed by the owner's launch policy.")
          (effort string :optional "New task only: reasoning effort.")
          (task_session string :optional
                        "For a follow-up start: ID of a task this session launched, with no outstanding request.")
          (thread string :optional "New start: known workspace://inbox/CONNECTION/threads/ID link.")
          (connection string :optional "Threadless Router start only: connection from the offer.")
          (event_ref string :optional "Threadless Router start only: event reference from the same offer.")
          (state string :optional
                 "For report: defaults to ready (final)."
                 :enum ["progress" "ready" "blocked" "failed" "dropped"])
          (summary string :optional
                   "Required for report: nonblank outcome and evidence, progress or blocker.")
          (question string :optional
                    "Nonfinal reports: omit to keep the open question, replace it with text or clear it with \"\". Blocked requires an open question."))
   :groups (util)))

(provide 'niwa-tool-delegate)
;;; niwa-tool-delegate.el ends here
