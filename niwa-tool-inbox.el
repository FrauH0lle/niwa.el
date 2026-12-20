;;; niwa-tool-inbox.el --- Route Inbox threads -*- lexical-binding: t -*-

;;; Commentary:
;; Decide routes locally.  Assignments stay with `delegate' and a route
;; never grants permission to reply.

;;; Code:

(require 'niwa-coordination)
(require 'niwa-tool-registry)

;; `niwa-agents'
(declare-function niwa-plan-read-only-p "niwa-agents" (&optional session))

;; `niwa-connector'
(autoload 'niwa-connector-inbox-actions "niwa-connector")

;; `niwa-resource'
(autoload 'niwa-resource-inbox-address "niwa-resource")
(autoload 'niwa-resource-thread-destination "niwa-resource")

;; `niwa-workspace-inbox'
(declare-function niwa-workspace-inbox-bind-owner-task "niwa-workspace-inbox"
                  (workspace connection thread-id task-id))
(declare-function niwa-workspace-inbox-known-thread-p "niwa-workspace-inbox"
                  (workspace connection thread-id))
(declare-function niwa-workspace-inbox-set-observer "niwa-workspace-inbox"
                  (workspace connection thread-id id subscribe))

;; `niwa-workspace-router'
(declare-function niwa-workspace-router-bind "niwa-workspace-router" (session destination task))
(declare-function niwa-workspace-router-hand-back "niwa-workspace-router"
                  (session connection thread generation reason callback))
(declare-function niwa-workspace-router-subscribe "niwa-workspace-router" (session destination id))

(defun niwa-tool-inbox--handle (callback args)
  "Apply the thread action in ARGS and answer CALLBACK."
  (let* ((session (bound-and-true-p niwa--session))
         (action (plist-get args :action))
         (destination (niwa-resource-thread-destination (plist-get args :thread)))
         (connection (car destination))
         (thread (cdr destination))
         (task (plist-get args :task_session))
         (generation (plist-get args :generation))
         (text (plist-get args :text)))
    (unless (and (cl-loop for (key _ . rest) on args by #'cddr
                          always (and (memq key '(:action :thread :task_session :generation :text))
                                      (not (plist-member rest key))))
                 (or (not task) (and (stringp task) (not (string-empty-p task))
                                     (member action '("bind" "subscribe"))))
                 (if (equal action "hand_back") (and (integerp generation) (stringp text))
                   (not (or generation text))))
      (user-error "Invalid Inbox arguments for this thread action"))
    (unless (and session (equal (niwa-current-origin) "/root")
                 (not (niwa-session-audit-session session)) (not (niwa-plan-read-only-p)))
      (user-error "Inbox needs a writable root session"))
    (when-let* (((member action '("bind" "hand_back")))
                (reason (niwa-coordination-delegate-denial session)))
      (user-error "Inbox routing unavailable: %s" reason))
    (require 'niwa-workspace-router)
    (let* ((workspace (niwa-session-workspace session))
           (limit (cdr (assoc action (niwa-connector-inbox-actions workspace connection))))
           (self (niwa-session-session-id session))
           (_ (unless limit (user-error "Unsupported Inbox action for this connection")))
           (result
            (pcase action
              ("bind"
               (unless (and (niwa-workspace-inbox-known-thread-p workspace connection thread)
                            (stringp task) (niwa-coordination-task-p workspace task))
                 (user-error "Inbox bind needs a known thread and workspace task"))
               (unless (niwa-workspace-router-bind session destination task)
                 (unless (niwa-coordination-owner-chat-turn-p session)
                   (user-error "Only the owner's chat or current Router can bind a thread"))
                 (niwa-workspace-inbox-bind-owner-task workspace connection thread task))
               (list :task_session task))
              ("hand_back"
               (unless (<= (length text) limit)
                 (user-error "Hand-back needs a reason of at most %d characters" limit))
               (niwa-workspace-router-hand-back session connection thread generation text callback)
               :async)
              ((or "subscribe" "unsubscribe")
               (when (and task (not (equal limit "router")))
                 (user-error "This action accepts only a self subscription"))
               (let* ((subscribe (equal action "subscribe"))
                      (id (or task self))
                      (responsible
                       (unless (and subscribe (niwa-workspace-router-subscribe session destination id))
                         (unless (equal id self)
                           (user-error "Only the current Router can subscribe another session"))
                         (niwa-workspace-inbox-set-observer workspace connection thread self subscribe))))
                 (list :subscribed (if subscribe t :false)
                       :responsible_session (and responsible (concat "session:" responsible)))))
              (_ (user-error "Unknown Inbox action")))))
      (unless (eq result :async)
        (funcall callback (list :result (json-serialize
                                         (plist-put result :thread (niwa-resource-inbox-address connection "threads" thread))
                                         :null-object nil)))))))

(defun niwa-tool-inbox--render (name args result _data)
  "Show NAME's routing action from ARGS and the thread recorded in RESULT."
  (if (equal (plist-get args :action) "hand_back")
      (niwa-tool-render-text name args result nil)
    (when-let* ((record (niwa-tool-receipt result))
                (thread (gethash "thread" record)) ((stringp thread)))
      (niwa-tool-render-receipt
       name (format "%s %s" (plist-get args :action)
                    (string-remove-prefix "workspace://inbox/" thread)) record))))

(defun niwa-tool-inbox--register ()
  "Register the Inbox tool."
  (niwa-define-tool
   :name "inbox"
   :description "Route an Inbox thread or change your read-only subscription."
   :prompt-file "prompts/tools/inbox.md"
   :display-arg (lambda (args)
                  (format "%s %s" (plist-get args :action)
                          (string-remove-prefix "workspace://inbox/" (or (plist-get args :thread) ""))))
   :handler #'niwa-tool-inbox--handle
   :renderer '((success . niwa-tool-inbox--render))
   :async-p t
   :max-result-size 50000
   :args ((action string :required "Thread action: bind, hand_back, subscribe or unsubscribe, subject to connection support.")
          (thread string :required "Exact thread link from mail or a stored record.")
          (task_session string :optional "Required for bind: existing task session ID. For subscribe on a Router offer: optional subscriber session ID.")
          (generation integer :optional "Required for hand_back: binding.generation from the current thread.")
          (text string :optional "Required for hand_back: nonblank reason for workspace chat, up to the connection limit (at most 240 characters)."))
   :groups (util)))

(provide 'niwa-tool-inbox)
;;; niwa-tool-inbox.el ends here
