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
(declare-function niwa-permission--decision "niwa-permissions"
                  (outcome via &rest props))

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

(defun niwa-tool-delegate-collaborator-decision (args)
  "Return the decision for a collaborator's Delegate start with ARGS, or nil.
Called by the shared permission chain only where the mode alone would ask: a
full link's valid turn in the workspace chat may launch a new task from the
owner's menu without an owner card.  Explicit deny, ask and allow rules, Plan
mode and one-shot policy all decide before it.  The owner's own calls,
follow-ups, other actions and a revoked or continued turn get nil, and the
handler checks the grant again at dispatch."
  (when-let* ((session (bound-and-true-p niwa--session))
              ((equal (plist-get args :action) "start"))
              ((niwa-tool-delegate--arg args :assignment))
              ((not (niwa-tool-delegate--arg args :task_session)))
              ((not (niwa-plan-read-only-p)))
              ((eq 'collaborator (niwa-coordination-turn-kind session)))
              ((not (niwa-coordination-delegate-denial session))))
    (condition-case err
        (progn (niwa-launch-resolve (niwa-tool-delegate--launch-request args))
               (niwa-permission--decision 'allow 'collaborator-preapproval))
      (niwa-launch-rejected
       (niwa-permission--decision 'deny 'launch-menu :reason (cadr (cdr err)))))))

(defun niwa-tool-delegate--request-json (request)
  "Return REQUEST's model-facing route and status."
  (list :request_id (plist-get request :id)
        :task_session (plist-get request :recipient-id)
        :requester_session (plist-get request :requester-id)
        :status (symbol-name (plist-get request :status))
        :provider (plist-get (plist-get request :launch) :provider)))

(defun niwa-tool-delegate--handle (callback args)
  "Start, report or list delegated requests as ARGS ask; answer CALLBACK."
  (unless (equal (niwa-current-origin) "/root")
    (error "Delegate is available only to /root"))
  (when-let* ((session (bound-and-true-p niwa--session))
              (reason (niwa-coordination-delegate-denial session)))
    (user-error "Delegate is unavailable: %s" reason))
  (when (and (not (equal (plist-get args :action) "status"))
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
               (funcall name :task_session))))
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
    (funcall callback (list :result (json-serialize result :null-object nil)))
    nil))

(defun niwa-tool-delegate--register ()
  "Register the Delegate tool."
  (niwa-define-tool
   :name "Delegate"
   :description "Hand work to a new independent session and get one report back, or report your own assigned work."
   :prompt-file "prompts/tools/delegate.md"
   :handler #'niwa-tool-delegate--handle
   :async-p t
   :args ((action string :required "What to do."
                  :enum ["start" "report" "status"])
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
                        "For start: a task session you launched earlier, to send it a follow-up. It keeps its own setup.")
          (text string :optional
                "For report: what was done, the evidence and where any change is."))
   :groups (util)))

(provide 'niwa-tool-delegate)
;;; niwa-tool-delegate.el ends here
