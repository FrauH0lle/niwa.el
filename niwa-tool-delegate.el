;;; niwa-tool-delegate.el --- Delegate tool -*- lexical-binding: t -*-

;;; Commentary:

;; One root-only model tool hands an assignment to a new independent root
;; session, reports the task's result back to its requester, and lists the
;; requests.  The launch menu (`niwa-launch-policy') and the session route
;; (`niwa-coordination') decide who may do what: a model names a preset,
;; workload, model and effort, never a recipient, sender or session id.

;;; Code:

(require 'niwa-coordination)
(require 'niwa-tool-registry)

(require 'niwa-launch-policy)

(declare-function niwa-current-origin "niwa-tools" ())
(declare-function niwa-plan-read-only-p "niwa-agents" ())
(declare-function niwa-workspace-inbox-known-thread-p "niwa-workspace-inbox"
                  (workspace connection thread-id))
(declare-function niwa-workspace-inbox-recent-threads "niwa-workspace-inbox"
                  (workspace &optional connection))
(declare-function niwa-workspace-inbox-bind-owner-task "niwa-workspace-inbox"
                  (workspace connection thread-id task-id))
(declare-function niwa-workspace-router-authorized-p "niwa-workspace-router" (session destination))
(declare-function niwa-workspace-router-bound "niwa-workspace-router" (workspace connection thread))
(declare-function niwa-workspace-router-hand-back "niwa-workspace-router"
                  (session connection thread reason callback))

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
                :task_session (plist-get request :recipient-id)
                :requester_session (plist-get request :requester-id)
                :status (symbol-name (plist-get request :status))
                :provider (plist-get (plist-get request :launch) :provider))
          (when-let* ((destination (plist-get request :report-destination)))
            (list :report_destination (symbol-name destination)))))

(defun niwa-tool-delegate--inbox-workspace (session)
  "Return SESSION's workspace for a local owner chat turn, or refuse."
  (unless (niwa-coordination-owner-chat-turn-p session)
    (user-error "Only the workspace owner's chat can select an Inbox thread"))
  (require 'niwa-workspace-inbox)
  (niwa-session-workspace session))

(defun niwa-tool-delegate--destination (session args)
  "Validate the explicit Inbox destination in ARGS for SESSION."
  (let ((connection (plist-get args :connection)) (thread (plist-get args :thread_id)))
    (when (or connection thread)
      (require 'niwa-workspace-router)
      (unless (or (niwa-coordination-owner-chat-turn-p session)
                  (niwa-workspace-router-authorized-p session (cons connection thread)))
        (user-error "Only the workspace owner's chat or thread's Router can select an Inbox thread"))
      (unless (niwa-workspace-inbox-known-thread-p
               (niwa-session-workspace session) connection thread)
        (user-error "Delegate needs a known pair of connection and thread_id; list threads first"))
      (cons connection thread))))

(defun niwa-tool-delegate--bind (session args)
  "Bind a known Inbox thread from ARGS to an existing task for SESSION."
  (let ((destination (niwa-tool-delegate--destination session args))
        (task (plist-get args :task_session))
        (workspace (niwa-session-workspace session)))
    (unless (and destination (stringp task) (niwa-coordination-task-p workspace task))
      (user-error "Delegate bind needs a known thread and workspace task"))
    (niwa-workspace-inbox-bind-owner-task workspace (car destination) (cdr destination) task)
    (niwa-workspace-router-bound workspace (car destination) (cdr destination))
    (list :task_session task :connection (car destination) :thread_id (cdr destination))))

(defun niwa-tool-delegate--threads (session)
  "List recent Inbox destinations for owner chat SESSION, without bodies."
  (list :threads
        (vconcat (mapcar (lambda (receipt)
                          (list :connection (plist-get receipt :connection)
                                :thread_id (plist-get receipt :thread-id)
                                :title (plist-get receipt :title) :url (plist-get receipt :url)
                                :bound (if (plist-get receipt :bound-p) t :false)))
                        (niwa-workspace-inbox-recent-threads
                         (niwa-tool-delegate--inbox-workspace session))))))

(defun niwa-tool-delegate--handle (callback args)
  "Start, report or list delegated requests as ARGS ask; answer CALLBACK."
  (unless (equal (niwa-current-origin) "/root")
    (error "Delegate is available only to /root"))
  (when-let* ((session (bound-and-true-p niwa--session))
              (reason (niwa-coordination-delegate-denial session)))
    (user-error "Delegate is unavailable: %s" reason))
  (when (and (not (member (plist-get args :action) '("status" "threads")))
             (niwa-plan-read-only-p))
    (error "Plan mode is read-only: Delegate cannot start or report work"))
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
            ("threads" (niwa-tool-delegate--threads session))
            ("bind" (niwa-tool-delegate--bind session args))
            ("hand_back"
             (require 'niwa-workspace-router)
             (niwa-workspace-router-hand-back session (funcall name :connection) (funcall name :thread_id)
                                              (funcall name :text) callback)
             :async)
            ("report"
             (niwa-tool-delegate--request-json
              (niwa-coordination-report session (plist-get args :text))))
            ("status"
             (list :requests
                   (vconcat
                    (mapcar #'niwa-tool-delegate--request-json
                            (cl-remove-if-not
                             (lambda (r)
                               (member (niwa-session-session-id session)
                                       (list (plist-get r :requester-id)
                                             (plist-get r :recipient-id))))
                             (niwa-coordination-requests
                              (niwa-session-workspace session)))))))
            (action (user-error "Unknown Delegate action: %S" action)))))
    (unless (eq result :async)
      (funcall callback (list :result (json-serialize result :null-object nil))))
    nil))

(defun niwa-tool-delegate--register ()
  "Register the Delegate tool."
  (niwa-define-tool
   :name "Delegate"
   :description "Hand work to an independent task, optionally bound to a known Inbox thread, or report assigned work."
   :prompt-file "prompts/tools/delegate.md"
   :handler #'niwa-tool-delegate--handle
   :async-p t
   :args ((action string :required "What to do."
                  :enum ["start" "report" "status" "threads" "bind" "hand_back"])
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
                        "For start: task to follow up with. For bind: existing workspace task to attach.")
          (connection string :optional "For thread start, bind or hand_back: Inbox connection.")
          (thread_id string :optional "For thread start, bind or hand_back: known thread ID on that connection.")
          (text string :optional
                "For report: outcome and evidence. For hand_back: a short reason."))
   :groups (util)))

(provide 'niwa-tool-delegate)
;;; niwa-tool-delegate.el ends here
