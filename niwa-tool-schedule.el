;;; niwa-tool-schedule.el --- Schedule tool -*- lexical-binding: t -*-

;;; Commentary:

;; One model tool creates, lists, changes and cancels the root conversation's
;; one-shot and recurring wake-ups, and creates, changes, lists and deletes workspace
;; schedules.  It is visible to root requests only; a child agent asks the
;; root to schedule instead.  `niwa-schedule' and
;; `niwa-workspace-schedule' own timing, storage and firing.

;;; Code:

(require 'niwa-schedule)
(require 'niwa-tool-registry)
(require 'niwa-workspace-schedule)

;; `niwa-models'
(declare-function niwa-model--provider-label "niwa-models" (provider))
(declare-function niwa-model-parse-effort "niwa-models" (value))
(declare-function niwa-model-parse-selector "niwa-models" (value))
(declare-function niwa-model-resolve-workload "niwa-models"
                  (workload &optional explicit-selector explicit-effort))
(declare-function niwa-model-selection-delta "niwa-models" (model effort))

;; `niwa-turn'
(declare-function niwa-current-origin "niwa-turn" ())
(autoload 'niwa-current-origin "niwa-turn")

(defun niwa-tool-schedule--entry-json (entry)
  "Return wake-up ENTRY as a JSON-serializable plist.
Its model and effort are listed resolved, only where they differ from the
session's."
  (let ((expires (plist-get entry :expires-at)))
    (append (list :id (plist-get entry :id)
                  :target "session"
                  :time (niwa-schedule-format-time (plist-get entry :due))
                  :repeat (niwa-schedule-repeat-label (plist-get entry :timing))
                  :note (plist-get entry :note)
                  :expires (and expires (niwa-schedule-format-time expires))
                  :status (symbol-name (plist-get entry :status)))
            (and (or (plist-get entry :model) (plist-get entry :effort))
                 (niwa-model-selection-delta (plist-get entry :model)
                                                (plist-get entry :effort))))))

(defun niwa-tool-schedule--workspace-json (entry)
  "Return workspace schedule ENTRY as a JSON-serializable plist."
  (let ((policy (plist-get entry :policy))
        (due (plist-get entry :due))
        (expires (plist-get entry :expires-at)))
    (list :id (plist-get entry :id)
          :target "workspace"
          :mode (symbol-name (or (plist-get entry :mode) 'fresh))
          :session_id (plist-get entry :session-id)
          :hold (plist-get entry :hold-reason)
          :name (plist-get entry :name)
          :time (and due (niwa-schedule-format-time due))
          :repeat (niwa-schedule-repeat-label (plist-get entry :timing))
          :note (plist-get entry :prompt)
          :preset (symbol-name (plist-get entry :preset))
          :model (plist-get policy :model-provider)
          :effort (let ((effort (plist-get policy :reasoning-effort)))
                    (and effort (symbol-name effort)))
          :expires (and expires (niwa-schedule-format-time expires))
          :status (symbol-name (plist-get entry :status)))))

(defun niwa-tool-schedule--result (key value)
  "Return a tool result reporting KEY as VALUE with the current local time."
  (list :result
        (json-serialize
         (list key value
               :now (niwa-schedule-format-time (niwa-schedule-now)))
         :null-object nil)))

(defun niwa-tool-schedule--policy (args previous)
  "Return the implementation policy ARGS request for a workspace schedule.
PREVIOUS is the schedule being changed, or nil.  The model and effort
default to PREVIOUS's, else the current buffer's session selection."
  (let* ((model (plist-get args :model))
         (effort (plist-get args :effort))
         (stored (plist-get previous :policy))
         (selection
          (if (and stored (not model) (not effort))
              stored
            (let ((resolved (niwa-model-resolve-workload
                             nil
                             (niwa-model-parse-selector
                              (or model (plist-get stored :model-provider)))
                             (niwa-model-parse-effort effort))))
              (list :model-provider (niwa-model--provider-label resolved)
                    :reasoning-effort (plist-get resolved :effort))))))
    (list :model-provider (plist-get selection :model-provider)
          :reasoning-effort (plist-get selection :reasoning-effort))))

(defun niwa-tool-schedule--store (session args &optional previous)
  "Store the workspace schedule ARGS describe for SESSION.
PREVIOUS is the existing schedule when changing one."
  (let* ((workspace (niwa-session-workspace session))
         (preset (plist-get args :preset))
         (mode (plist-get args :mode))
         (entry (niwa-workspace-schedule-propose
                 (list :name (plist-get args :name) :prompt (plist-get args :note)
                       :when (plist-get args :when) :expires (plist-get args :expires)
                       :preset (and preset (intern preset))
                       :mode (and mode (intern mode)) :session-id (plist-get args :session_id)
                       :policy (niwa-tool-schedule--policy args previous))
                 previous)))
    (niwa-tool-schedule--result
     (if previous :changed :created)
     (niwa-tool-schedule--workspace-json
      (if previous
          (niwa-workspace-schedule-update
           workspace (plist-get previous :id)
           (lambda (current)
             (unless (equal current previous)
               (user-error "Schedule %s changed before update" (plist-get previous :id)))
             entry))
        (niwa-workspace-schedule-create workspace entry))))))

(defun niwa-tool-schedule--handle (callback args)
  "Create, list, change or cancel schedules as ARGS request; answer CALLBACK."
  (unless (equal (niwa-current-origin) "/root")
    (error "Schedule is available only to /root; ask the root to schedule"))
  (let* ((session (or (bound-and-true-p niwa--session)
                      (error "Schedule needs a niwa session")))
         (buffer (if (buffer-live-p (niwa-session-root-buffer session))
                     (niwa-session-root-buffer session)
                   (current-buffer)))
         (workspace (niwa-session-workspace session))
         (id (let ((id (plist-get args :id)))
               (and (stringp id) (string-match-p "\\S-" id) (string-trim id))))
         (stored (lambda ()
                   (or (and id (niwa-workspace-schedule-get workspace id))
                       (user-error "No workspace schedule with id %s" id)))))
    (when (and (or (plist-get args :mode) (plist-get args :session_id))
               (not (or (equal "workspace" (plist-get args :target))
                        (and id (string-prefix-p "s-" id)))))
      (user-error "Mode and session_id are for workspace schedules"))
    (pcase (plist-get args :action)
      ((and "create" (guard (equal "workspace" (plist-get args :target))))
       (funcall callback (niwa-tool-schedule--store session args)))
      ((and "change" (guard (and id (string-prefix-p "s-" id))))
       (funcall callback (niwa-tool-schedule--store session args (funcall stored))))
      ("change"
       (unless id
         (user-error "Schedule change requires an id"))
       (funcall callback
                (niwa-tool-schedule--result
                 :changed
                 (niwa-tool-schedule--entry-json
                  (niwa-schedule-change session buffer id (plist-get args :when)
                                           (plist-get args :note) (plist-get args :expires)
                                           (plist-get args :model) (plist-get args :effort))))))
      ("create"
       (funcall callback
                (niwa-tool-schedule--result
                 :created
                 (niwa-tool-schedule--entry-json
                  (niwa-schedule-create session buffer (plist-get args :when)
                                           (plist-get args :note) (plist-get args :expires)
                                           (plist-get args :model) (plist-get args :effort))))))
      ("list"
       (funcall callback
                (niwa-tool-schedule--result
                 :schedules
                 (vconcat (mapcar #'niwa-tool-schedule--entry-json
                                  (niwa-session-schedules session))
                          (mapcar #'niwa-tool-schedule--workspace-json
                                  (niwa-workspace-schedule-list workspace))))))
      ("cancel"
       (unless id
         (user-error "Schedule cancel requires an id"))
       (funcall callback
                (niwa-tool-schedule--result
                 :cancelled
                 (if (string-prefix-p "s-" id)
                     (let ((entry (funcall stored)))
                       (niwa-workspace-schedule-delete workspace id)
                       (niwa-tool-schedule--workspace-json entry))
                   (niwa-tool-schedule--entry-json
                    (niwa-schedule-cancel session buffer id))))))
      (action (user-error "Unknown Schedule action: %S" action)))
    nil))

(defun niwa-tool-schedule--register ()
  "Register the Schedule tool."
  (niwa-define-tool
   :name "Schedule"
   :description "Wake this conversation later, or run a workspace schedule in fresh or bound sessions; list, change or cancel schedules."
   :prompt-file "prompts/tools/schedule.md"
   :handler #'niwa-tool-schedule--handle
   :async-p t
   :args ((action string :required "What to do."
                  :enum ["create" "list" "change" "cancel"])
          (target string :optional
                  "For create: session (default) wakes this conversation; workspace creates a standing job."
                  :enum ["session" "workspace"])
          (mode string :optional
                "For workspace create: fresh (default) starts a new session each time; bound continues one saved session."
                :enum ["fresh" "bound"])
          (session_id string :optional
                      "For bound workspace create or change: saved session ID. Omit at creation to bind the session started by the first firing.")
          (when string :optional
                "For create or change: a duration such as 20m or a local time such as 2026-11-21 10:00; every 20m or a cron expression such as 0 9 * * 1-5 to repeat.")
          (note string :optional
                "For create or change: what to do when woken or when a workspace job fires.")
          (expires string :optional
                   "For create or change: optional duration or local time after which a run is dropped; never removes it.")
          (name string :optional
                "For a workspace schedule: a short name; runs are named after it.")
          (preset string :optional
                  "Base preset for new workspace runs. Omit for the configured unattended default.")
          (model string :optional
                 "For create or change: run on this model: a tier (fast, balanced, strong) or BACKEND:MODEL. Omit for the session's.")
          (effort string :optional
                  "For create or change: reasoning effort. Omit for the session's.")
          (id string :optional "For change or cancel: the schedule id."))
   ;; Wake-ups and workspace schedules register timing, not new tool access.
   :read-only-p t
   :groups (util)))

(provide 'niwa-tool-schedule)
;;; niwa-tool-schedule.el ends here
