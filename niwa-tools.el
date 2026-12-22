;;; niwa-tools.el -- Tool definitions -*- lexical-binding: t -*-

;;; Commentary:

;; Tool aggregator.  Loads the complete registration catalog and exposes
;; `niwa-tools-register' as the single initializer for the complete
;; built-in tool surface.
;;
;; Also owns specialist discovery, tool-call context and unknown
;; tool recovery, and request-boundary delivery of steering, mail and rosters.

;;; Code:

(require 'niwa-engine)

(require 'cl-lib)
(eval-when-compile
  (require 'gptel-request))
(require 'niwa-tool-registry)

(require 'niwa-structs)
(require 'niwa-attachment)
(require 'niwa-selection-address)
(autoload 'niwa-selection-prompt-images "niwa-selection")
(autoload 'niwa-selection-steering "niwa-selection")
(autoload 'niwa-history-stage-media "niwa-history")
(autoload 'niwa-working-context-buffer-p "niwa-working-context")
(require 'niwa-utilities)
(require 'niwa-agents)
(require 'niwa-agent-control)
(require 'niwa-agent-conversation)
(require 'niwa-tool-ask)
(require 'niwa-tool-code)
(require 'niwa-tool-exec-registration)
(require 'niwa-tool-fs)
(require 'niwa-tool-goal)
(require 'niwa-tool-introspect)
(require 'niwa-tool-patch-registration)
(require 'niwa-tool-schedule)
(require 'niwa-coordination)
(require 'niwa-tool-delegate)
(require 'niwa-goal)
(require 'niwa-prompt-submission)
(require 'niwa-transcript-audit)
(require 'niwa-tool-skills)
(require 'niwa-tool-task)
(require 'niwa-tool-note)
(require 'niwa-tool-notify)
(require 'niwa-tool-editing)
(require 'niwa-tool-ui)
(require 'niwa-tool-web-registration)

(require 'niwa-tool-outbox)
(require 'xml)

;; `cl-extra'
(declare-function cl-some "cl-extra" (cl-pred cl-seq &rest cl-rest))

(declare-function niwa-workspace-inbox-configured-p "niwa-workspace-inbox" (workspace))

;; `gptel'
(defvar gptel-tools)

;; `gptel-request'
(declare-function gptel--copy-tool "ext:gptel-request" (tool) t)
(declare-function gptel--handle-tool-use "ext:gptel-request" (fsm))
(declare-function gptel--inject-prompt "ext:gptel-request"
                  (backend data new-prompt &optional position))
(declare-function gptel--make-tool "ext:gptel-request" (&rest spec))
(declare-function gptel--parse-list "ext:gptel-request"
                  (backend prompt-list))
(declare-function gptel--parse-tools "ext:gptel-request" (backend tools))
(declare-function gptel--process-tool-call
                  "ext:gptel-request" (fsm tool-spec tool-call result))
(declare-function gptel--trim-prefixes "ext:gptel-request" (string))
(declare-function gptel-fsm-info "ext:gptel-request" (cl-x) t)
(declare-function gptel-tool-args "ext:gptel-request" (cl-x) t)
(declare-function gptel-tool-description "ext:gptel-request" (cl-x) t)
(declare-function gptel-tool-name "ext:gptel-request" (cl-x) t)
(defvar gptel--ersatz-json-tool)

;; `niwa-compact'
(declare-function niwa--compact-defer-steering-p
                  "niwa-compact" (fsm))
(autoload 'niwa--compact-defer-steering-p "niwa-compact")

;; `niwa-mentions'
(declare-function niwa-mentions-commit-expansion
                  "niwa-mentions" (session expansion))
(declare-function niwa-mentions-expand-user-input
                  "niwa-mentions" (text session &optional fresh-p model))
(declare-function niwa-mentions-wrap-prompt-media
                  "niwa-mentions" (prompt contexts backend model request))
(autoload 'niwa-mentions-expand-user-input "niwa-mentions")
(autoload 'niwa-mentions-commit-expansion "niwa-mentions")

;; `niwa-models'
(autoload 'niwa-model-effective-context-window "niwa-models")

;; `niwa-pending-inputs'
(autoload 'niwa-pending-inputs-mail-eligible-p "niwa-pending-inputs")
(autoload 'niwa-pending-inputs-steering-deliverable-p "niwa-pending-inputs")

;; `niwa-prompt-overrides'
(declare-function niwa-prompt-overrides-snapshot "niwa-prompt-overrides" (workspace))
(autoload 'niwa-prompt-overrides-snapshot "niwa-prompt-overrides")

;; `niwa-reminders'
(declare-function niwa-reminders-stage-entry
                  "niwa-reminders" (fsm type body &optional commit))
(autoload 'niwa-reminders-stage-entry "niwa-reminders")

;; `niwa-skills-invoke'
(declare-function niwa-skills-commit-invoked-records
                  "niwa-skills-invoke" (session records))
(autoload 'niwa-skills-commit-invoked-records "niwa-skills-invoke")

;; `niwa-view-interaction'
(declare-function niwa-view-interaction-blocking-p
                  "niwa-view-interaction" (&optional view-buffer))
(autoload 'niwa-view-interaction-blocking-p
  "niwa-view-interaction")

;;
;;; Tool registration

;;;###autoload
(defun niwa-tools-register ()
  "Register the complete built-in tool surface with the niwa registry."
  (niwa-tool-web--register)
  (niwa-tool-fs--register)
  (niwa-tool-patch-register)
  (niwa-tool-code--register)
  (niwa-tool-exec--register)
  (niwa-tool-goal--register)
  (niwa-tool-schedule--register)
  (niwa-tool-delegate--register)
  (niwa-tool-ui--register)
  (niwa-tool-skills--register)
  (niwa-tool-task--register)
  (niwa-tool-note-register)
  (niwa-tool-notify-register)
  (niwa-tool-editing--register)
  (niwa-tool-introspect--register)
  (niwa-tool-ensure "inbox")
  (niwa-tool-outbox--register))

(defun niwa-tools-active-count (&optional buffer)
  "Return the number of active gptel tools in BUFFER."
  (let ((buffer (or buffer (current-buffer))))
    (if (buffer-live-p buffer)
        (length (buffer-local-value 'gptel-tools buffer))
      0)))

(defun niwa-tools--request-data-set-tools (info)
  "Serialize INFO's active tools with gptel's chosen cache boundary.
Use cache annotations from the realized request, not current buffer settings.
Keep them request-local across temporary removal of all callable tools."
  (let* ((data (plist-get info :data))
         (parsed (gptel--parse-tools (plist-get info :backend)
                                     (plist-get info :tools)))
         (tool-config (plist-get data :toolConfig))
         (container (if (and (listp tool-config)
                             (plist-member tool-config :tools))
                        tool-config data)))
    (unless (plist-member info :niwa-tool-cache-boundary)
      (let* ((original (plist-get container :tools))
             (last (and (vectorp original) (> (length original) 0)
                        (aref original (1- (length original)))))
             (boundary
              (cond
               ((plist-member last :cache_control)
                (cons 'inline (list :cache_control
                                    (copy-tree (plist-get last :cache_control) t))))
               ((plist-member last :cachePoint)
                (cons 'suffix (copy-tree last t))))))
        (plist-put info :niwa-tool-cache-boundary boundary)))
    (when (and (vectorp parsed) (> (length parsed) 0))
      (pcase (plist-get info :niwa-tool-cache-boundary)
        (`(inline . ,annotation)
         (let ((index (1- (length parsed))))
           (aset parsed index (append (aref parsed index)
                                      (copy-tree annotation t)))))
        (`(suffix . ,annotation)
         (setq parsed (vconcat parsed (vector (copy-tree annotation t)))))))
    (plist-put container :tools parsed)))

(defun niwa-tools-promotion-valid-p (engine name)
  "Check ENGINE's current catalog authority for promoted native NAME.
Independent native grants are not subject to bridge restrictions."
  (if-let* ((engine)
            (identity (cdr (assoc name (plist-get (niwa-engine-info engine) :niwa-promoted-tools)))))
      (let* ((owner (niwa-tools--context-for engine))
             (limit (niwa-tools--dispatch-restriction owner engine)))
        (and (member '(:inspect tools) (niwa-tools--inspection-specs owner))
             (or (eq limit :unrestricted) (member identity limit))
             (member identity (niwa-tools--catalog-tool-names owner))))
    t))

(defun niwa-tools-visibility (&optional owner)
  "Return a predicate of tool names visible to OWNER's next model sample.
OWNER is a native gptel FSM or an external turn owner.  Plan sessions and
requests carrying inherited Plan limits hide editing tools except apply-patch;
Goal tools follow availability.
monitor, notify, schedule, delegate and inbox are root-only, never for an agent
invocation.
ask is hidden from an unattended root and its agents: one whose turn was not
started by the user and whose owner has never taken it over with a turn.
Without OWNER, use the current conversation, including before admission."
  (let* ((info (and owner (niwa-engine-info owner)))
         (buffer (or (plist-get info :buffer) (current-buffer)))
         (invocation (or (and (niwa-agent-invocation-p owner) owner)
                         (plist-get info :niwa-agent-invocation)
                         (niwa-tools--buffer-local-agent-invocation buffer)))
         (session
          (or (and (niwa-agent-invocation-p invocation)
                   (niwa-agent-invocation-parent-session invocation))
              (and (buffer-live-p buffer)
                   (buffer-local-value 'niwa--session buffer))))
         (request
          (or (and (niwa-request-p owner) owner)
              (and (buffer-live-p buffer)
                   (buffer-local-value 'niwa--current-request buffer))))
         (plan-read-only-p
          (and session
               (or (niwa-session-plan-mode session)
                   (and (niwa-request-p request)
                        (niwa-request-plan-read-only request))
                   (and invocation
                        (niwa-agent-invocation-plan-read-only invocation)))))
         ;; Nobody may answer: an ask would block the turn with no timeout.
         (unattended-p
          (and session
               (or
                ;; A turn that took up Router mail answers no one, even in a
                ;; chat whose owner once took it over.
                (and info (not invocation) (plist-get info :niwa-router-mail))
                (and (null (niwa-session-last-user-turn-at session))
                     (not (memq (cond ((and info (not invocation)) (niwa-turn-trigger info))
                                      ((buffer-live-p (niwa-session-root-buffer session))
                                       (niwa-tool-ui-root-trigger session))
                                      (t (niwa-session-last-turn-trigger session)))
                                '(nil user))))))))
    (lambda (name)
      (and (or (niwa-tools-promotion-valid-p owner name)
               (and (equal name "read") (plist-get (niwa-tools-limited-read owner) :native)))
           (not (and invocation (member name '("monitor" "notify" "schedule" "delegate" "inbox"))))
           (not (and unattended-p (equal name "ask")))
           (or (not (equal name "delegate"))
               (and session (not (niwa-coordination-delegate-denial session))))
           (or (not (equal name "inbox"))
               (and session (featurep 'niwa-workspace-inbox)
                    (not plan-read-only-p) (not (niwa-session-audit-session session))
                    (niwa-workspace-inbox-configured-p (niwa-session-workspace session))))
           (or (not (equal name "notify"))
               (and session (not (niwa-goal--context-summary-request-p info))
                    (or (null request)
                        (and (equal (niwa-request-origin request) "/root")
                             (not (niwa-request-ephemeral-p request))
                             (not (niwa-request-cancelled-p request))))))
           (niwa-tool-goal-available-p name owner)
           (not (and plan-read-only-p
                     (when-let* ((registered (or (niwa-tool-for-call name)
                                                (niwa-tool-get name))))
                       (and (not (equal name "apply-patch"))
                            (or (member name '("eval" "delegate"))
                                (memq 'edit (niwa-tool-groups registered)))))))))))

(defun niwa-tools-native-roster (owner)
  "Return the registered tools for the current `gptel-tools' offered to OWNER.
An external engine fixes its roster for the whole turn, so both Goal mutators
stay offered while either is visible: creating or completing a Goal can enable
the other before the turn ends.  Calls still face current authority.  Capture
OWNER's Goal attribution first; goal-update visibility depends on it."
  (let* ((visible (niwa-tools-visibility owner))
         (mutators niwa-tool-goal-names)
         (goal-p (cl-some visible mutators))
         (providers (cl-loop for tool in (niwa-tools--native-with-catalog gptel-tools owner visible)
                             for name = (gptel-tool-name tool)
                             when (if (member name mutators) goal-p (funcall visible name))
                             collect tool)))
    ;; MCP exports these exact offers, not a reconstruction from the registry.
    (setf (plist-get (niwa-engine-info owner) :niwa-native-providers) providers)
    (cl-loop for tool in providers
             collect (or (niwa-tool-for-gptel tool)
                         (error "Tool %s is not registered with niwa" (gptel-tool-name tool))))))

(defun niwa-tools-offered-providers (tools &optional engine)
  "Return the providers offered for registered TOOLS on ENGINE.
A preset may offer a copy with its own description; schemas should show
that copy while authorization and dispatch keep using TOOLS."
  (let ((offers (append (plist-get (niwa-tools-limited-read engine) :providers)
                        (and engine (plist-get (niwa-engine-info engine) :niwa-native-providers)))))
    (mapcar (lambda (tool)
              (or (cl-find tool offers :key #'niwa-tool-for-gptel)
                  (cl-find tool gptel-tools :key #'niwa-tool-for-gptel)
                  (niwa-tool-gptel-tool tool)))
            tools)))

(defun niwa-tools--handle-plan-tool-filter (fsm)
  "Apply Plan and Goal request-time tool visibility to FSM."
  (let* ((info (gptel-fsm-info fsm))
         (tools (plist-get info :tools))
         (goal-tools
          (cl-union
           (plist-get info :niwa-goal-tools)
           (cl-remove-if-not
            (lambda (tool)
              (member (gptel-tool-name tool) niwa-tool-goal-names))
            tools)
           :key #'gptel-tool-name :test #'equal)))
    ;; Goal creation can activate goal-update within this same request.  Keep
    ;; the offered Goal schemas so a previous WAIT's filtering is reversible.
    (when goal-tools
      (plist-put info :niwa-goal-tools goal-tools)
      (setq tools (append tools (cl-set-difference
                                 goal-tools tools
                                 :key #'gptel-tool-name :test #'equal))))
    (when (or tools (niwa-tools--context-for fsm))
      (let* ((visible (niwa-tools-visibility fsm))
             (filtered (cl-remove-if-not
                        (lambda (tool) (funcall visible (gptel-tool-name tool)))
                        (niwa-tools--native-with-catalog tools fsm visible))))
        (unless (equal filtered (plist-get info :tools))
          (plist-put info :tools filtered)
          (niwa-tools--request-data-set-tools info))))))


;;
;;; Catalog ownership

(defun niwa-tools--ctx-tool-catalog (ctx)
  "Return CTX's discoverable tool catalog."
  (if (niwa-agent-invocation-p ctx)
      (niwa-agent-invocation-tool-catalog ctx)
    (niwa-session-tool-catalog ctx)))

(defun niwa-tools--prompt-snapshot (owner engine)
  "Resolve OWNER's tool overrides once across ENGINE's samples and discovery."
  (let ((info (and engine (niwa-engine-info engine))))
    (if (plist-member info :niwa-tool-prompts)
        (plist-get info :niwa-tool-prompts)
      (when-let* ((session (if (niwa-agent-invocation-p owner)
                               (niwa-agent-invocation-parent-session owner) owner))
                  (workspace (niwa-session-workspace session)))
        (let ((snapshot (niwa-prompt-overrides-snapshot workspace)))
          (when engine (setf (plist-get (niwa-engine-info engine) :niwa-tool-prompts) snapshot))
          snapshot)))))

(defun niwa-tools--ordinary-bridge-p (limit restriction)
  "Check the original ordinary read grant in LIMIT against live RESTRICTION."
  (and (plist-get limit :ordinary-bridge)
       (or (eq restriction :unrestricted) (member "read" restriction))
       (member "read" (niwa-tools--catalog-tool-names (plist-get limit :owner)))))

(defun niwa-tools-limited-read (engine &optional source)
  "Return ENGINE's inspection-only read grant unless SOURCE retains ordinary read."
  (when-let* ((engine) (limit (plist-get (niwa-engine-info engine) :niwa-limited-read)))
    (unless (if (eq source 'eval)
                (niwa-tools--ordinary-bridge-p limit (niwa-tools--dispatch-restriction (plist-get limit :owner) engine))
              (and (plist-get limit :promoted) (niwa-tools-promotion-valid-p engine "read")))
      limit)))

(defun niwa-tools--inspection-specs (owner)
  "Return OWNER's resolved inspection membership."
  (cond ((niwa-agent-invocation-p owner) (niwa-agent-invocation-tool-inspections owner))
        ((niwa-session-p owner) (niwa-session-tool-inspections owner))))

(defun niwa-tools--permitted-inspections (owner restriction)
  "Return OWNER's specs after applying RESTRICTION to deferred grants."
  (seq-filter (lambda (spec)
                (or (eq (car spec) :inspect) (eq restriction :unrestricted)
                    (member (format "inspect:%s" (cadadr spec)) restriction)))
              (niwa-tools--inspection-specs owner)))

(defun niwa-tools--inspection-routes (owner engine eval)
  "Return OWNER's inspection routes given ENGINE's visible EVAL provider."
  (let* ((grants (niwa-tools--permitted-inspections owner (niwa-tools--dispatch-restriction owner engine)))
         (promote (member '(:inspect tools) grants))
         routes)
    (dolist (spec grants routes)
      (let* ((native (eq (car spec) :inspect))
             (family (if native (cadr spec) (cadadr spec))))
        (when (and (or native eval promote)
                   (or (not (eq family 'inbox)) (niwa-session-p owner))
                   (or (not (eq family 'goal)) (niwa-tool-goal-available-p 'goal engine)))
          (setf (alist-get family routes)
                (if (or native (not eval) (eq (alist-get family routes) 'native)) 'native 'eval)))))))

(defconst niwa-tools--inspection-addresses
  '((tasks . "sessions://current/tasks/")
    (goal . "sessions://current/goal")
    (skills . "skill://")
    (info . "info://")
    (quotas . "niwa://quotas/")
    (inbox . "workspace://inbox/<connection>/{events,threads}/<id> records and their advertised views")
    (executions . "sessions://current/executions/")
    (tools . "tools://")
    (agents . "sessions:// or sessions://current/agents/"))
  "Restricted read entry points by inspection family.")

(defun niwa-tools--native-with-catalog (tools engine visible)
  "Project ENGINE's native TOOLS to callable providers under VISIBLE."
  (let* ((owner (if engine (niwa-tools--context-for engine) (niwa-tools--buffer-context)))
         (eval (and (funcall visible "eval") (cl-find (niwa-tool-get "eval" "niwa") tools :key #'niwa-tool-for-gptel)))
         (providers (if (or eval (not (member '(:inspect tools) (niwa-tools--inspection-specs owner))))
                        tools (niwa-tools--expand-catalog tools engine owner)))
         (read-tool (niwa-tool-for-call "read")))
    ;; Apply overrides before narrowing read or appending mandatory Eval limits.
    (when-let* ((engine) (snapshot (niwa-tools--prompt-snapshot owner engine)))
      (setq providers (mapcar (lambda (provider)
                                (let ((offer (niwa-tool-project-provider provider snapshot)))
                                  (when (eq provider eval) (setq eval offer))
                                  offer))
                              providers)))
    (when (and engine owner read-tool (not (cl-find read-tool tools :key #'niwa-tool-for-gptel))
               (not (plist-member (niwa-engine-info engine) :niwa-limited-read)))
      ;; Later samples may lose authority but cannot originate a grant.
      (setf (plist-get (niwa-engine-info engine) :niwa-limited-read) nil)
      (let* ((promoted (cl-find read-tool providers :key #'niwa-tool-for-gptel))
             (ordinary (and eval (member "read" (niwa-tools--eval-roster owner :engine engine :include-hidden t))))
             (routes (niwa-tools--inspection-routes owner engine eval))
             (native (cl-loop for (family . route) in routes when (eq route 'native) collect family))
             (bridge (cl-loop for (family . route) in routes when (eq route 'eval) collect family))
             (addresses (lambda (family) (alist-get family niwa-tools--inspection-addresses)))
             offers)
        (when (and bridge (not ordinary))
          (let ((offer (gptel--copy-tool eval)))
            (setf (gptel-tool-description offer)
                  (concat (gptel-tool-description eval)
                          " Use (niwa-call-tool \"read\" :file_path ADDRESS) only for "
                          (mapconcat addresses bridge ", ") "."))
            (push offer offers)
            (setq providers (cl-subst offer eval providers))))
        (when native
          (let ((offer (gptel--copy-tool (niwa-tool-gptel-tool read-tool))))
            (setf (gptel-tool-args offer)
                  (list (plist-put (copy-sequence (car (gptel-tool-args offer)))
                                   :description "Exact inspection address."))
                  (gptel-tool-description offer)
                  (concat "Read only " (mapconcat addresses native ", ") "."))
            (push offer offers)
            (unless promoted (push offer providers))))
        (when routes
          (setf (plist-get (niwa-engine-info engine) :niwa-limited-read)
                (list :owner owner :session (if (niwa-session-p owner) owner
                                              (niwa-agent-invocation-parent-session owner))
                      :providers offers :native native :bridge bridge
                      :promoted promoted :ordinary-bridge ordinary)))))
    ;; A promoted read can narrow to independent inspections between samples.
    (if-let* ((limit (niwa-tools-limited-read engine)) (promoted (plist-get limit :promoted)))
        (cl-subst (car (plist-get limit :providers)) promoted providers)
      providers)))

(defun niwa-tools--expand-catalog (tools engine owner)
  "Promote OWNER's specialists into native TOOLS for ENGINE without eval."
  (let ((restriction (niwa-tools--dispatch-restriction owner engine)))
      (append tools
              (cl-loop for (path . _) in (and owner (niwa-tools--ctx-tool-catalog owner))
                       for tool = (niwa-tool-get (cadr path) (car path))
                       for native = (and tool (niwa-tool-gptel-tool tool))
                       for name = (and tool (niwa-tool-call-name tool))
                       when (and native
                                 (not (cl-find (gptel-tool-name native) tools
                                               :key #'gptel-tool-name :test #'equal))
                                 (or (eq restriction :unrestricted)
                                     (member name restriction)))
                       do (when engine
                            (cl-pushnew (cons (gptel-tool-name native) name)
                                        (plist-get (niwa-engine-info engine) :niwa-promoted-tools)
                                        :test #'equal))
                       and collect native))))

;;
;;; Engine tracking for pipeline context dispatch

(defvar niwa-tools--current-engine nil
  "Dynamically bound to the current tool call's engine owner.

Set by native gptel dispatch or the external tool pipeline so
tool handlers can determine which context (session vs agent invocation)
owns the current tool call.  Nil outside tool dispatch.")

(defun niwa-tools-route-hint (owner engine)
  "Return a recovery hint only if OWNER can reach read on ENGINE."
  (let ((native (delq nil (mapcar #'niwa-tool-for-gptel (niwa-tools--native-tools owner engine))))
        (visible (niwa-tools-visibility engine)))
    (cond
     ((niwa-tools-limited-read engine 'eval) nil)
     ((and (not (niwa-tools-limited-read engine)) (memq (niwa-tool-for-call "read") native) (funcall visible "read"))
      " read tools:// for current routes.")
     ((and (memq (niwa-tool-get "eval" "niwa") native) (funcall visible "eval")
           (member "read" (niwa-tools--eval-roster owner :engine engine)))
      " For current routes use live eval: (niwa-call-tool \"read\" :file_path \"tools://\")."))))

(defun niwa-tools--synthetic-unknown-tool (name)
  "Return an unregistered display-only gptel tool for unknown NAME."
  (gptel--make-tool
   :name name
   :function (lambda (&rest _) "")
   :description (format "Synthetic placeholder for unknown tool %s" name)
   :args nil
   :category "niwa"))

(defun niwa-tools--unknown-tool-call-p (tool-call tools)
  "Return non-nil when TOOL-CALL names a missing tool in active TOOLS."
  (let ((name (plist-get tool-call :name)))
    (and name
         (not (plist-get tool-call :result))
         (not (cl-find-if (lambda (tool) (equal name (gptel-tool-name tool)))
                          tools))
         (not (and (boundp 'gptel--ersatz-json-tool)
                   (equal name gptel--ersatz-json-tool))))))

(defun niwa-tools--settle-unknown-tool-calls (fsm)
  "Convert unresolved unknown tool-use entries in FSM into errors."
  (when-let* ((info (gptel-fsm-info fsm)))
    (let ((tools (plist-get info :tools)))
      (dolist (tool-call (plist-get info :tool-use))
        (when (niwa-tools--unknown-tool-call-p tool-call tools)
          (let ((name (plist-get tool-call :name)))
            (gptel--process-tool-call
             fsm
             (niwa-tools--synthetic-unknown-tool name)
             tool-call
             (concat (format "Error: Unknown tool %s." name)
                     (niwa-tools-route-hint (niwa-tools--context-for fsm) fsm)))))))))

(defun niwa-tools--handle-tool-use-advice (orig-fun fsm)
  "Dyn-bind `niwa-tools--current-engine' around ORIG-FUN.
Used as an `:around' advice on `gptel--handle-tool-use' so that tool
handlers (via the pipeline) can recover the FSM that triggered them
without threading it through every call site.  Settle unknown tool calls
before ORIG-FUN so niwa can preserve specialist guidance before
gptel's generic unknown-tool fallback consumes those calls."
  (let ((niwa-tools--current-engine fsm))
    (niwa-tools--settle-unknown-tool-calls fsm)
    (funcall orig-fun fsm)))

(advice-add 'gptel--handle-tool-use :around
            #'niwa-tools--handle-tool-use-advice)

(defun niwa-tools--buffer-local-agent-invocation (buffer)
  "Return BUFFER's local agent invocation, when it has one."
  (when (and buffer (buffer-live-p buffer))
    (with-current-buffer buffer
      (and (niwa-agent-invocation-p niwa--agent-invocation)
           niwa--agent-invocation))))

(defun niwa-tools--buffer-local-session (buffer)
  "Return BUFFER's local session, when it has one."
  (when (and buffer (buffer-live-p buffer))
    (with-current-buffer buffer
      niwa--session)))

(defun niwa-tools--context-for (fsm)
  "Return the tool context (invocation or session) for FSM.

First checks FSM's info plist for an attached
`niwa-agent-invocation'.  Falls back to the request buffer's
local `niwa--agent-invocation' before its parent
`niwa--session', because agent transcript buffers intentionally
carry both."
  (when fsm
    (let* ((info (niwa-engine-info fsm))
           (inv (plist-get info :niwa-agent-invocation))
           (buffer (plist-get info :buffer)))
      (or (and (niwa-agent-invocation-p inv) inv)
          (niwa-tools--buffer-local-agent-invocation buffer)
          (niwa-tools--buffer-local-session buffer)))))

(defun niwa-tools--buffer-context ()
  "Return the current buffer's invocation or session."
  (or (and (niwa-agent-invocation-p niwa--agent-invocation)
           niwa--agent-invocation)
      niwa--session))

(defun niwa-tools--current-context ()
  "Return the tool context for the currently-executing tool call.

Prefers `niwa-tools--current-engine' (set during tool dispatch).
Falls back to the current buffer's `niwa--agent-invocation' before
`niwa--session' when no FSM is bound (e.g., direct calls from
tests or tool dispatch paths already inside an agent buffer)."
  (if niwa-tools--current-engine
      (niwa-tools--context-for niwa-tools--current-engine)
    (niwa-tools--buffer-context)))

(defun niwa-tools--owner-buffer (owner)
  "Return OWNER's live conversation buffer, including transient sessions."
  (or (let ((buffer (cond ((niwa-agent-invocation-p owner)
                           (niwa-agent-invocation-buffer owner))
                          ((niwa-session-p owner) (niwa-session-root-buffer owner)))))
        (and (buffer-live-p buffer) buffer))
      (and owner (eq owner (niwa-tools--buffer-context)) (current-buffer))))

(defun niwa-tools--native-tools (owner engine)
  "Return ENGINE's admitted tools, or OWNER's native tools before admission."
  (if engine (plist-get (niwa-engine-info engine) :tools)
    (when-let* ((buffer (niwa-tools--owner-buffer owner)))
      (buffer-local-value 'gptel-tools buffer))))

(defun niwa-tools--active-tool-names (owner engine)
  "Return canonical names of registered tools active for OWNER and ENGINE."
  (delq nil
        (mapcar (lambda (tool)
                  (when-let* ((registered (niwa-tool-for-gptel tool)))
                    (when (niwa-tool-callable-p registered)
                      (niwa-tool-call-name registered))))
                (niwa-tools--native-tools owner engine))))

(defun niwa-tools--catalog-tool-names (owner)
  "Return canonical names in OWNER's discoverable catalog."
  (when owner
    (delq nil
          (mapcar (lambda (entry)
                    (when-let* ((tool (niwa-tool-get (cadr (car entry))
                                                       (car (car entry)))))
                      (when (niwa-tool-callable-p tool)
                        (niwa-tool-call-name tool))))
                  (niwa-tools--ctx-tool-catalog owner)))))

(defun niwa-tools--restriction (request)
  "Return REQUEST's bridge restriction, or :unrestricted before admission."
  (if request (niwa-request-bridge-tools request) :unrestricted))

(cl-defun niwa-tools--eval-roster
    (owner &key include-hidden engine selected
           (restriction (if engine (niwa-tools--dispatch-restriction owner engine)
                          :unrestricted)))
  "Return OWNER's callable names for ENGINE under RESTRICTION.
When SELECTED is non-nil, check visibility only for that name.
INCLUDE-HIDDEN retains tools hidden by transient turn visibility, for role
inheritance.  Membership and skill restrictions still apply."
  (let ((available (delete-dups
                    (append (niwa-tools--active-tool-names owner engine)
                            (niwa-tools--catalog-tool-names owner))))
        (limit (niwa-tools-limited-read engine))
        (visible (if engine (niwa-tools-visibility engine)
                   (when-let* ((buffer (niwa-tools--owner-buffer owner)))
                     (with-current-buffer buffer (niwa-tools-visibility))))))
    (when (and limit (not (niwa-tools--ordinary-bridge-p limit restriction)))
      ;; The synthetic native read cannot keep a withdrawn bridge grant alive.
      (setq available (remove "read" available))
      (when (and (not include-hidden)
                 (cl-some (lambda (family) (eq 'eval (niwa-tools-inspection-allowed-p owner engine family)))
                          (plist-get limit :bridge)))
        (push "read" available)
        (unless (eq restriction :unrestricted) (push "read" restriction))))
    (seq-filter (lambda (name)
                  (and (or (null selected) (equal name selected))
                       (or include-hidden (and visible (funcall visible name)))
                       (or (eq restriction :unrestricted)
                           (member name restriction))))
                available)))

(defun niwa-tools-inspection-allowed-p (owner engine family)
  "Check OWNER's live route to FAMILY on ENGINE."
  (when (eq owner (if engine (niwa-tools--context-for engine) (niwa-tools--buffer-context)))
    (let ((eval (and (cl-find (niwa-tool-get "eval" "niwa") (niwa-tools--native-tools owner engine)
                              :key #'niwa-tool-for-gptel)
                     (funcall (niwa-tools-visibility engine) "eval"))))
      (alist-get family (niwa-tools--inspection-routes owner engine eval)))))

(defun niwa-tools--arg-type-name (type)
  "Return the compact model-facing name for argument TYPE."
  (pcase type
    ((or 'path 'path-or-resource) "string")
    ((pred symbolp) (symbol-name type))
    (_ (format "%s" type))))

(defun niwa-tools--tool-declaration (name &optional contract)
  "Return one compact eval bridge declaration for NAME using its live CONTRACT."
  (let* ((tool (niwa-tool-for-call name))
         (contract (or contract (and tool (niwa-tool-contextual-contract tool))))
         (args
          (mapcar
           (lambda (spec)
             (let ((arg (format ":%s %s"
                                (car spec)
                                (niwa-tools--arg-type-name (cadr spec)))))
               (if (eq (nth 2 spec) :required) arg (format "[%s]" arg))))
           (car contract)))
         (summary (and tool (or (cdr contract) (niwa-tool-description tool)))))
    (format "- (niwa-call-tool %S%s)%s"
            name
            (if args (concat " " (string-join args " ")) "")
            (if summary (concat " - " (string-trim summary)) ""))))

(defun niwa-tools--call-template (name args)
  "Return a single-call template for NAME with placeholders for required ARGS."
  (concat "(niwa-call-tool " (prin1-to-string name)
          (mapconcat
           (lambda (spec)
             (if (not (eq (nth 2 spec) :required)) ""
               (format " :%s %s" (car spec)
                       (pcase (cadr spec)
                         ((or 'number 'integer) "0")
                         ('boolean "t")
                         ('array "[]")
                         ('object "'()")
                         (_ (prin1-to-string (format "<%s>" (car spec))))))))
           args "")
          ")"))

(defun niwa-tools--dispatch-restriction (owner engine)
  "Return ENGINE's request restriction, falling back to OWNER's buffer."
  (let ((info (and engine (niwa-engine-info engine))))
    (niwa-tools--restriction
     (or (and (niwa-request-p engine) engine)
         (plist-get info :niwa-request)
         (when-let* ((buffer (or (niwa-tools--owner-buffer owner)
                                 (plist-get info :buffer)))
                     ((buffer-live-p buffer)))
           (with-current-buffer buffer
             (and (eq owner (niwa-tools--buffer-context))
                  niwa--current-request)))))))

(defun niwa-tools--search-catalog (catalog query)
  "Search CATALOG using case-insensitive OR terms from QUERY.
An exact name or category/name selects only those identities for that
term.  Otherwise match substrings in names, summaries and groups.
Return each (TOOL-PATH . SHORT-DESCRIPTION) once, exact identities first,
with catalog order preserved within each group."
  (let ((terms (mapcar #'downcase (split-string query nil t)))
        selected exact-identities)
    (dolist (term terms)
      (let ((exact
             (cl-remove-if-not
              (lambda (entry)
                (let ((path (car entry)))
                  (or (equal term (downcase (cadr path)))
                      (equal term (downcase (mapconcat #'identity path "/"))))))
              catalog)))
        (dolist (entry exact)
          (cl-pushnew (car entry) exact-identities :test #'equal))
        (dolist (entry
                 (or exact
                     (cl-remove-if-not
                      (lambda (entry)
                        (let* ((path (car entry))
                               (tool (niwa-tool-get (cadr path) (car path)))
                               (groups (and tool (niwa-tool-groups tool)))
                               (text (concat (mapconcat #'identity path "/") " "
                                             (cdr entry) " "
                                             (mapconcat #'symbol-name groups " "))))
                          (string-match-p (regexp-quote term) (downcase text))))
                      catalog)))
          (cl-pushnew (car entry) selected :test #'equal))))
    (let (seen)
      (cl-stable-sort
       (cl-remove-if-not
        (lambda (entry)
          (when (and (member (car entry) selected)
                     (not (member (car entry) seen)))
            (push (car entry) seen)))
        catalog)
       (lambda (a b)
         (and (member (car a) exact-identities)
              (not (member (car b) exact-identities))))))))

(defun niwa-tools--eval-contract (tool snapshot)
  "Return the complete live eval contract for TOOL under SNAPSHOT."
  (let* ((name (niwa-tool-call-name tool))
         (contract (niwa-tool-contextual-contract tool))
         (args (car contract)))
    (format "%s\n\n%s\n\nArguments (name type requirement description schema):\n%S\n\nCalling signature: %s\n\nExpression template (replace placeholders using the contract above):\n%s"
            name (or (plist-get (niwa-tool-prompt-override tool snapshot) :text)
                     (niwa-tool-prompt tool) (niwa-tool-description tool)) args
            (niwa-tools--tool-declaration name contract)
            (niwa-tools--call-template name args))))

(defun niwa-tools--resource-entry (name provider full snapshot)
  "Describe NAME via PROVIDER or eval, with details from SNAPSHOT if FULL."
  (let ((tool (if provider (niwa-tool-for-gptel provider) (niwa-tool-for-call name))))
    (cons name
          (concat
           (format "%s [%s; %s] %s" name (if provider "Native" "live eval")
                   (string-join (cons (niwa-tool-category tool)
                                      (mapcar #'symbol-name (niwa-tool-groups tool))) " ")
                   (string-clean-whitespace (or (niwa-tool-summary tool)
                                                (niwa-tool-description tool))))
           (when full
             (concat
              "\nLive contract; calls still face current permissions and hooks. If unavailable, read tools:// again.\n"
              (if provider
                  (format "Native: call %s directly.\n%s\nNative arguments (:optional t marks optional inputs):\n%S"
                          (gptel-tool-name provider) (gptel-tool-description provider)
                          (gptel-tool-args provider))
                (concat "Pass the filled template as live eval(expression).\n"
                        (niwa-tools--eval-contract tool snapshot)))))))))

(defun niwa-tools--listing-engine ()
  "Return the engine offering tools to the current conversation."
  (cl-find-if (lambda (owner)
                (and owner (eq (plist-get (niwa-engine-info owner) :buffer) (current-buffer))))
              (list niwa--agent-invocation (niwa-engine-owner niwa--current-request)
                    niwa-tools--current-engine)))

(defun niwa-tools-resource-scope (context)
  "Return (BUFFER . CALLABLE-NAMES) for CONTEXT, or nil if unknown."
  (when-let* ((owner (or (plist-get context :invocation) (plist-get context :session)))
              (buffer (or (plist-get context :buffer) (niwa-tools--owner-buffer owner)))
              ((buffer-live-p buffer)))
    (cons buffer (mapcar #'car (niwa-tools-resource-entries context)))))

(autoload 'niwa-preset-resource-contract "niwa-preset-resource")

(defun niwa-tools--resource-routes (engine &optional selected)
  "Return callable (NAME . PROVIDER) pairs for ENGINE, nil provider for eval.
For SELECTED, avoid querying visibility of unrelated tools."
  (let* ((owner (if engine (niwa-tools--context-for engine) (niwa-tools--buffer-context)))
         (visible (niwa-tools-visibility engine))
         (tools (niwa-tools--native-tools owner engine))
         (native
          (cl-loop for provider in (if engine tools
                                     (niwa-tools--native-with-catalog tools nil visible))
                   for tool = (niwa-tool-for-gptel provider)
                   for name = (and tool (niwa-tool-call-name tool))
                   when (and name (or (null selected) (equal selected name) (equal "eval" name))
                             (funcall visible (niwa-tool-name tool)))
                   collect (cons name provider)))
         (bridge (and (not (assoc selected native)) (assoc "eval" native)
                      (niwa-tools--eval-roster
                       owner :engine engine :selected selected
                       :restriction (niwa-tools--dispatch-restriction owner engine)))))
    (cl-loop for name in (delete-dups (append (mapcar #'car native) bridge))
             collect (or (assoc name native) (list name)))))

(defun niwa-tools-resource-route (name)
  "Return `native', `eval' or nil for NAME in the receiving conversation."
  (let ((engine (or niwa-tools--current-engine (niwa-tools--listing-engine))))
    (when-let* ((route (assoc name (niwa-tools--resource-routes engine name))))
      (if (cdr route) 'native 'eval))))

(defun niwa-tools-agent-choices (engine)
  "Return current launch choices only when ENGINE can call agent-start."
  (when (assoc "agent-start" (niwa-tools--resource-routes engine))
    (niwa-preset-resource-contract "agent-start" nil)))

(defun niwa-tools-resource-entries (context &optional selected)
  "Return callable names and summaries for CONTEXT, or SELECTED's contract.
Prefer the actual offered native schema to the live eval route."
  (let ((buffer (or (plist-get context :buffer)
                    (niwa-tools--owner-buffer (or (plist-get context :invocation)
                                                  (plist-get context :session))))))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let* ((engine (or (plist-get context :engine) (niwa-tools--listing-engine)))
               (snapshot (and selected (niwa-tools--prompt-snapshot
                                        (if engine (niwa-tools--context-for engine)
                                          (niwa-tools--buffer-context)) engine))))
          (cl-loop for (name . provider) in (niwa-tools--resource-routes engine)
                   when (or (null selected) (equal name selected))
                   collect (let* ((offer (if (or engine (not provider)) provider
                                           (niwa-tool-project-provider provider snapshot)))
                                  (entry (niwa-tools--resource-entry name offer selected snapshot)))
                             (when (member selected '("agent-start" "delegate" "schedule"))
                               (setcdr entry (concat (cdr entry) "\n"
                                                     (niwa-preset-resource-contract name context))))
                             entry)))))))

(defun niwa-tools-catalog-contracts (session query)
  "Return SESSION catalog contracts matching QUERY for the tools cockpit.
Inspect session membership, not the current turn's callable roster."
  (with-current-buffer (or (niwa-tools--owner-buffer session) (current-buffer))
    (let* ((catalog (cl-loop for entry in (niwa-session-tool-catalog session)
                             for tool = (niwa-tool-get (cadar entry) (caar entry))
                             when (and tool (niwa-tool-callable-p tool)) collect entry))
           (matches (niwa-tools--search-catalog catalog query))
           (count (length matches)))
      (cond
       ((null catalog) "No matching tools found.")
       ((null matches)
        (let (terms)
          (dolist (entry catalog)
            (cl-pushnew (caar entry) terms :test #'equal)
            (dolist (group (niwa-tool-groups (niwa-tool-get (cadar entry) (caar entry))))
              (cl-pushnew (symbol-name group) terms :test #'equal)))
          (format "No matching tools found. Try these categories or groups%s: %s."
                  (if (> (length terms) 20) (format " (first 20 of %d)" (length terms)) "")
                  (string-join (seq-take (sort terms #'string<) 20) ", "))))
       ((<= count 3)
        (let ((snapshot (niwa-tools--prompt-snapshot session nil)))
          (mapconcat (lambda (entry)
                       (niwa-tools--eval-contract (niwa-tool-get (cadar entry) (caar entry)) snapshot))
                     matches "\n\n---\n\n")))
       (t
        (format "Found %d tools%s:\n%s\n\nSearch one or two exact names for their full contracts."
                count (if (> count 20) "; showing the first 20" "")
                (mapconcat (lambda (entry)
                             (niwa-tools--tool-declaration
                              (niwa-tool-call-name (niwa-tool-get (cadar entry) (caar entry)))))
                           (seq-take matches 20) "\n")))))))

(defcustom niwa-tools-listing-budget 0.02
  "Fraction of the context window allotted to the specialist tool listing.
The listing names each callable specialist.  This fraction of the active
model's context window, converted to characters at four characters per
token, caps it without changing access to tools beyond the cap."
  :type 'float
  :group 'niwa)

(defun niwa-tools-listing-section ()
  "Return the current conversation's specialist tool listing, or nil.
It lists catalog tools the current role and request may call through
live eval, excluding native tools.  Without native eval there is none."
  (let* ((engine (niwa-tools--listing-engine))
         (ctx (if engine (niwa-tools--context-for engine) (niwa-tools--buffer-context)))
         (native (niwa-tools--active-tool-names ctx engine))
         (roster (niwa-tools--eval-roster ctx :engine engine
                                       :restriction (niwa-tools--dispatch-restriction ctx engine)))
         (names
          (and ctx
               (cl-some (lambda (provider)
                          (when-let* ((tool (niwa-tool-for-gptel provider)))
                            (eq tool (niwa-tool-get "eval" "niwa"))))
                        (niwa-tools--native-tools ctx engine))
               (delete-dups
                (cl-loop for (path . _) in (niwa-tools--ctx-tool-catalog ctx)
                         for tool = (niwa-tool-get (cadr path) (car path))
                         for name = (and tool (niwa-tool-call-name tool))
                         when (and name (member name roster)
                                   (not (member name native)))
                         collect name)))))
    (when names
      (let ((budget (floor (* niwa-tools-listing-budget
                              (niwa-model-effective-context-window)
                              4)))
            (used 0)
            lines)
        (dolist (name names)
          (let ((size (+ (length name) (if lines 3 2))))
            (when (<= (+ used size) budget)
              (cl-incf used size)
              (push (concat "- " name) lines))))
        (let ((omitted (- (length names) (length lines))))
          (concat
           "## Tools\n"
           "Specialists callable from live eval as "
           "`(niwa-call-tool \"NAME\" :ARG VALUE ...)`."
           (when (or (member "read" native) (member "read" roster))
             " Read `tools://` for current contracts and `niwa://docs/tools/eval.md` for the rules.")
           "\n\n"
           (string-join (nreverse lines) "\n")
           (if (> omitted 0)
               (format "\n- %d more tools are omitted."
                       omitted)
             "")))))))


;;
;;; Agent mailbox injection

(defun niwa-tools--mailbox-body-escape (body)
  "Escape mailbox delimiter-looking text in BODY."
  (let ((text (or body "")))
    (dolist (pair '(("<agent-result" . "&lt;agent-result")
                    ("</agent-result>" . "&lt;/agent-result&gt;")
                    ("<agent-message" . "&lt;agent-message")
                    ("</agent-message>" . "&lt;/agent-message&gt;")))
      (setq text
            (replace-regexp-in-string (regexp-quote (car pair))
                                      (cdr pair)
                                      text t t)))
    text))

(defun niwa-tools--meta-attributes (meta)
  "Return opening-tag attributes for mailbox record META, with a leading space.
META is a plist of structural facts; nil values are omitted."
  (mapconcat
   (lambda (entry)
     (if-let* ((value (plist-get meta (car entry))))
         (format " %s=\"%s\"" (cdr entry)
                 ;; Drop XML-invalid characters such as a command's ESC.
                 (xml-escape-string
                  (replace-regexp-in-string
                   "[\n\r\t ]+" " " (format "%s" value))
                  t))
       ""))
   '((:execution-id . "execution_id") (:description . "description")
     (:command . "command") (:event-count . "event_count")
     (:termination . "termination") (:outcome . "outcome")
     (:exit-code . "exit_code") (:omitted . "omitted")
     (:output-path . "output_path") (:output-bytes . "output_bytes")
     (:omitted-output-bytes . "omitted_output_bytes")
     (:schedule-id . "schedule_id") (:scheduled-at . "scheduled_at")
     (:fired-at . "fired_at") (:overdue-by . "overdue_by")
     (:request-id . "request_id") (:task-session . "task_session")
     (:outbox-id . "outbox_id"))
   ""))

(defun niwa-tools--message-delivery-block (msg)
  "Return the user-role delivery block for mailbox MSG."
  (pcase (plist-get msg :type)
    ('RESULT
     (format "<agent-result sender=\"%s\" recipient=\"%s\" outcome=\"%s\">\n%s\n</agent-result>"
             (plist-get msg :sender)
             (plist-get msg :recipient)
             (plist-get msg :outcome)
             (niwa-tools--mailbox-body-escape
              (or (plist-get msg :payload) ""))))
    ((or 'EXECUTION 'MAIL 'REPORT 'REQUEST 'WAKE_UP)
     (format "<agent-message type=\"%s\" sender=\"%s\" recipient=\"%s\"%s>\n%s\n</agent-message>"
             (plist-get msg :type)
             (plist-get msg :sender)
             (plist-get msg :recipient)
             (niwa-tools--meta-attributes (plist-get msg :meta))
             (niwa-tools--mailbox-body-escape
              (or (plist-get msg :payload) ""))))
    ((or 'MONITOR 'MONITOR_TERMINAL)
     (format "<agent-message type=\"%s\" sender=\"%s\" recipient=\"%s\" execution_id=\"%s\" description=\"%s\"%s>\n%s\n</agent-message>"
             (plist-get msg :type)
             (plist-get msg :sender)
             (plist-get msg :recipient)
             (xml-escape-string (or (plist-get msg :execution-id) "") t)
             (xml-escape-string
              (replace-regexp-in-string
               "[\n\r]+" " " (or (plist-get msg :description) ""))
              t)
             (niwa-tools--meta-attributes (plist-get msg :meta))
             (niwa-tools--mailbox-body-escape
              (or (plist-get msg :payload) ""))))
    ('USER
     (or (plist-get msg :payload) ""))
    (_ (error "Unknown agent mailbox record: %S" (plist-get msg :type)))))

(defun niwa-tools--message-transcript-block (message block)
  "Return MESSAGE's transcript form of model-visible BLOCK with its receipt.
Only the durable identity is retained in hidden metadata; payloads remain in
their normal user-visible communication blocks."
  (concat (or (plist-get message :transcript-payload) block)
          (mapconcat #'niwa--format-hook-audit-record
                     (plist-get message :hook-audits) "")
          (when (memq (plist-get message :type)
                      '(EXECUTION MAIL MONITOR MONITOR_TERMINAL REPORT REQUEST RESULT USER WAKE_UP))
            (niwa-agent-control-message-receipt message))))

(declare-function niwa-workspace-router-capture "niwa-workspace-router" (fsm messages))
(autoload 'niwa-workspace-router-capture "niwa-workspace-router")

(defun niwa-tools--router-mail-p (message)
  "Return non-nil if MESSAGE is owned by the Inbox Router."
  (plist-get (plist-get message :meta) :router))

(defun niwa-tools-acknowledge-turn-mail (context fsm messages)
  "Acknowledge MESSAGES delivered to CONTEXT by FSM.
Router mail stays unread until its decision is durable."
  (if (and (niwa-session-p context) (cl-some #'niwa-tools--router-mail-p messages))
      (progn
        (niwa-workspace-router-capture fsm messages)
        (niwa-agent-control-acknowledge-mail context (cl-remove-if #'niwa-tools--router-mail-p messages)))
    (niwa-agent-control-acknowledge-mail context messages)))

(declare-function niwa-workspace-inbox-claim-dispatch "niwa-workspace-inbox" (context message))
(autoload 'niwa-workspace-inbox-claim-dispatch "niwa-workspace-inbox")

(defun niwa-tools-mailbox-claim (context message &optional owner)
  "Return non-nil when MESSAGE cannot dispatch for CONTEXT on turn OWNER."
  (or (and owner (not (niwa-pending-inputs-mail-eligible-p
                       message (plist-get (niwa-engine-info owner) :context))))
      (niwa-agent-control-discard-cancelled-wake context message)
      (and (niwa-agent-control-inbox-source message)
           (niwa-workspace-inbox-claim-dispatch context message))
      (and owner (niwa-session-p context) (eq (plist-get message :type) 'REQUEST)
           (let* ((info (niwa-engine-info owner))
                  (gptel (gptel-fsm-p owner))
                  (data (and gptel (plist-get info :data)))
                  (explicit (and (listp data) (plist-member data :model)))
                  (backend (plist-get info :backend))
                  (model (if explicit (plist-get data :model)
                           (plist-get info (if gptel :model :niwa-acknowledged-model))))
                  (invalid (and explicit (not (and (stringp model) (not (string-blank-p model))))))
                  (provider (and (not invalid) backend model
                                 (format "%s:%s" (gptel-backend-name backend) (gptel--model-name model)))))
             (niwa-coordination-skip-assignment-p
              context message provider
              (when invalid
                (cond ((equal model "") "\"\"")
                      ((stringp model) "a blank string")
                      ((or (symbolp model) (numberp model)) (format "%S" model))
                      (t (format "a %s" (type-of model))))))))))

(defun niwa-tools--mailbox-new-messages (context buffer &optional unclaimed owner)
  "Return CONTEXT's FIFO mail not already represented in BUFFER.
Restored durable mail can overlap a receiving transcript that committed before
its mailbox projection.  Consume that overlap by identity, not payload text.
Pass OWNER when claiming mail for a turn.  With UNCLAIMED, skip the claim
function; the caller claims what it emits with
`niwa-tools-mailbox-claim'."
  (let ((messages (niwa-agent-control-context-mailbox context)))
    (if (not (and messages (buffer-live-p buffer)))
        (if unclaimed messages
          (cl-remove-if (lambda (message) (niwa-tools-mailbox-claim context message owner)) messages))
      (let* ((delivered (make-hash-table :test #'equal))
             (current (niwa-engine-owner (buffer-local-value 'niwa--current-request buffer)))
             (router-mail (and current (plist-get (niwa-engine-info current) :niwa-router-mail)))
             repeated fresh)
        (with-current-buffer buffer
          (dolist (id (plist-get niwa-selection-sealed :mail))
            (puthash id t delivered))
          (dolist (span (niwa-transcript-audit-buffer-spans 'mailbox-receipt))
            (when-let* ((id (plist-get (plist-get span :record) :id)))
              (puthash id t delivered))))
        (dolist (message messages)
          (cond
           ((niwa-tools--router-mail-p message)
            ;; Transcript delivery is not a decision, and a failed turn can
            ;; leave a delivery span behind. Only skip it within its own turn.
            (unless (or (member (plist-get message :id) router-mail)
                        (and (not unclaimed) (niwa-tools-mailbox-claim context message owner)))
              (push message fresh)))
           ((gethash (plist-get message :id) delivered) (push message repeated))
           ;; A buffer's own rendered receipt span is the only "already
           ;; delivered" evidence this function otherwise has, and it is not
           ;; durable: the span lands in the live buffer as the prompt is
           ;; built, before any provider request is sent and before any
           ;; save.  A crash before the next save loses it, so a fresh
           ;; resume's reloaded buffer cannot tell "never dispatched" from
           ;; "dispatched, then interrupted before its own render was
           ;; saved" -- both look identically absent here.  The Inbox claim
           ;; can settle that ambiguity from its own durable state instead.
           ((and (not unclaimed) (niwa-tools-mailbox-claim context message owner)))
           (t (push message fresh))))
        (when repeated
          (niwa-agent-control-acknowledge-mail context repeated))
        (nreverse fresh)))))

(defun niwa-tools--insert-session-injected-prompt
    (session fsm message block)
  "Insert injected MESSAGE for SESSION and FSM into the data buffer.
BLOCK is the model-visible form.  MESSAGE may provide a separate transcript
payload and hidden hook audit records.

`gptel--inject-prompt' mutates the realized request payload, but
does not write that synthetic user-role message back to the data
buffer.  This helper keeps the main transcript and view buffer in
sync with what the model actually saw.  Return non-nil on successful insertion."
  (when (and (niwa-session-p session)
             (stringp block)
             (not (string-empty-p block)))
    (when-let* ((info (and fsm (gptel-fsm-info fsm)))
                (buf (plist-get info :buffer))
                ((buffer-live-p buf))
                ((not (niwa-tools--buffer-local-agent-invocation buf)))
                ((eq session (niwa-tools--buffer-local-session buf))))
      (condition-case err
          (with-current-buffer buf
            (let* ((inhibit-read-only t)
                   (marker (niwa--active-response-marker info buf))
                   (transcript-block
                    (niwa-tools--message-transcript-block message block)))
              (niwa--split-open-reasoning-before-user-input info)
              (and (niwa--insert-user-role-block-at-marker
                    transcript-block marker)
                   t)))
        (error
         (niwa-diagnostic-message
          (niwa-diagnostic-scope session)
          "insert session injected prompt failed: %S" err)
         nil)))))

;;
;;; Steering

(defun niwa-tools-steering-entries (session request-id)
  "Return unclaimed deliverable steering in SESSION for REQUEST-ID, FIFO."
  (and session request-id (niwa-session-pending-steering session)
       (cl-remove-if-not
        (lambda (entry)
          (and (equal request-id (plist-get entry :request-id))
               (not (plist-get entry :delivering))
               (niwa-pending-inputs-steering-deliverable-p session entry)))
        (niwa-session-pending-steering session))))

(defun niwa-tools-steering-claim (session entries)
  "Reserve SESSION's steering ENTRIES before expansion or native delivery.
The whole snapshot is owned before any file read can process user input.
Ownership ends at receipt/commit or dead-turn settlement, not at native send."
  (dolist (entry entries)
    (unless (and (memq entry (niwa-session-pending-steering session))
                 (not (plist-get entry :delivering)))
      (user-error "Steering input is no longer available for dispatch")))
  (dolist (entry entries)
    (plist-put entry :delivering t)))

(defun niwa-tools--assert-steering-claim (session entry)
  "Refuse a stale delivery of SESSION's claimed steering ENTRY."
  (unless (and (memq entry (niwa-session-pending-steering session))
               (plist-get entry :delivering))
    (user-error "Steering ownership changed before delivery")))

(defun niwa-tools-steering-admit (session entry)
  "Check SESSION's claim and grant for ENTRY just before prompt assembly."
  (niwa-tools--assert-steering-claim session entry)
  (niwa-pending-inputs-steering-deliverable-p session entry))

(defun niwa-tools-steering-held-p (session buffer)
  "Return non-nil while SESSION's steering delivery is held.
The cockpit or a failure pauses delivery; an unresolved interaction in root
data BUFFER's view postpones it."
  (or (niwa-session-pending-input-delivery-paused-p session)
      (when-let* (((buffer-live-p buffer))
                  (view (buffer-local-value 'niwa--view-buffer buffer))
                  ((buffer-live-p view)))
        (niwa-view-interaction-blocking-p view))))

(defun niwa-tools-steering-expand (session entry &optional fresh model)
  "Expand steering ENTRY for SESSION from the current request buffer.
Expansion reads a dropped file through a real read check, so ENTRY's grants
are activated first; the caller restores them when delivery fails.  FRESH
excludes historical mention deduplication.  MODEL optionally supplies the
captured request's media capabilities; otherwise use the ambient model.
The caller delivers the
expansion's `:media-contexts' with the prompt text."
  (niwa-session-activate-dropped-file-grants
   session (plist-get entry :dropped-file-grants))
  (let ((claimed (plist-get entry :delivering))
        (expansion (niwa-mentions-expand-user-input
                    (or (plist-get entry :model-input) (plist-get entry :input))
                    session fresh model)))
    ;; Expansion can process an abort, whose settlement replaces the entries.
    (when claimed (niwa-tools--assert-steering-claim session entry))
    expansion))

(defun niwa-tools-steering-commit (session entry expansion &optional fresh)
  "Consume delivered steering ENTRY and commit its EXPANSION for SESSION.
FRESH skips the mention deduplication a separate conversation never saw."
  (niwa-tools--assert-steering-claim session entry)
  (niwa-session-set-pending-inputs
   session 'steering
   (cl-remove (plist-get entry :id) (niwa-session-pending-steering session)
              :key (lambda (pending) (plist-get pending :id)) :test #'equal))
  (unless fresh
    (niwa-mentions-commit-expansion session expansion))
  (niwa-skills-commit-invoked-records
   session (plist-get (plist-get entry :request-context) :invoked-skills))
  (when-let* ((submission (plist-get entry :submission)))
    (niwa-prompt-submission-commit submission)))

(defun niwa-tools--pending-steering-p (info)
  "Return non-nil when INFO's root request has pending steering."
  (when-let* ((buffer (plist-get info :buffer))
              ((buffer-live-p buffer))
              ((not (niwa-tools--buffer-local-agent-invocation buffer)))
              (session (niwa-tools--buffer-local-session buffer)))
    (niwa-tools-steering-entries session (plist-get info :niwa-request-id))))

(defun niwa-tools--handle-steering-inject
    (fsm &optional skip-compaction-gate)
  "WAIT-state handler: inject root steering for FSM's request.
SKIP-COMPACTION-GATE avoids repeating a completed automatic compaction gate."
  (let* ((info (gptel-fsm-info fsm))
         (buffer (plist-get info :buffer))
         (session
          (and (buffer-live-p buffer)
               (not (niwa-tools--buffer-local-agent-invocation buffer))
               (niwa-tools--buffer-local-session buffer)))
         (held (and session (niwa-tools-steering-held-p session buffer)))
         (matching (niwa-tools-steering-entries
                    session (plist-get info :niwa-request-id)))
         (compaction
          (and (not skip-compaction-gate)
               matching
               (niwa--compact-defer-steering-p fsm)))
         (snapshot (and (not held) (not compaction) matching)))
    (when-let* ((media (plist-get info :niwa-submitted-media)))
      (let* ((messages (niwa-attachment-prompts (plist-get info :data)))
             (slot (1- (length messages)))
             (prompt (and (>= slot 0) (elt messages slot))))
        (unless (equal (plist-get prompt :role) "user") (error "Missing submission prompt"))
        (setf (elt messages slot)
              (niwa-mentions-wrap-prompt-media prompt media (plist-get info :backend) (plist-get info :model)
                                               (buffer-local-value 'niwa--current-request buffer)))
        (niwa-history-stage-media info (elt messages slot) media)
        (niwa-attachment-bind info (plist-get info :niwa-attachments))
        (plist-put info :niwa-submitted-media nil)))
    (plist-put info :niwa-pending-input-hold (and matching held t))
    (when snapshot
      (let ((backend (plist-get info :backend))
            (data (plist-get info :data)))
        (when (eq (car (plist-get info :history)) 'TYPE)
          (when-let* ((start
                       (or (plist-get info
                                      :niwa-steering-response-start)
                           (plist-get info :position)))
                      (end (plist-get info :tracking-marker))
                      ((and (markerp start) (marker-position start)
                            (markerp end) (marker-position end)))
                      (response
                       (with-current-buffer buffer
                         (gptel--trim-prefixes
                          (buffer-substring-no-properties start end)))))
            (gptel--inject-prompt
             backend data
             (car (gptel--parse-list
                   backend (list (cons 'response response)))))))
        (niwa-tools-steering-claim session snapshot)
        (dolist (entry snapshot)
          ;; The grant is provisional until the prompt reaches the request.
          (let ((restore
                 (copy-sequence
                  (niwa-session-active-dropped-file-grants session)))
                delivered finished)
            (unwind-protect
                (let* ((expansion
                        (with-current-buffer buffer
                          (niwa-tools-steering-expand
                           session entry nil (plist-get info :model))))
                       (prompt
                        (car (gptel--parse-list
                              backend
                              (list (cons 'prompt (plist-get expansion :text))))))
                       (media (plist-get expansion :media-contexts))
                       (editable (niwa-working-context-buffer-p buffer)) images)
                  (when media
                    (setq prompt
                          (niwa-mentions-wrap-prompt-media
                           prompt media backend (plist-get info :model)
                           (buffer-local-value
                            'niwa--current-request buffer))))
                  (when (and media editable) (setq images (niwa-selection-prompt-images session prompt media)))
                  (when (niwa-tools-steering-admit session entry)
                    (gptel--inject-prompt backend data prompt)
                    (setq delivered t)
                    (when-let* ((candidates (plist-get expansion :attachments)))
                      (niwa-attachment-bind info candidates)
                      (plist-put info :niwa-attachments (append (plist-get info :niwa-attachments) candidates)))
                    ;; Mention reminders ride the reminder injector,
                    ;; which runs later in this same WAIT.
                    (dolist (item (plist-get expansion :reminder-items))
                      (niwa-reminders-stage-entry
                       fsm (or (plist-get item :key) 'mention)
                       (plist-get item :body)))
                    (niwa-tools--insert-session-injected-prompt
                     session fsm
                     (plist-put (copy-sequence entry) :transcript-payload
                                (if editable
                                    (niwa-selection-steering entry (plist-get expansion :text) images)
                                  (niwa-transcript-audit-steering-entry entry)))
                     (plist-get entry :input))
                    ;; The steering prompt is already in the payload, so
                    ;; the dedup commit may run directly.
                    (niwa-tools-steering-commit session entry expansion))
                  (setq finished t))
              ;; An exception leaves later snapshot members unattempted.
              ;; Release those claims, but never withdraw an injected prompt.
              (unless finished
                (dolist (unattempted (cdr (memq entry snapshot)))
                  (plist-put unattempted :delivering nil)))
              ;; A delivered entry keeps its grant: the model can act on the
              ;; prompt even if a later commit step fails.
              (unless delivered
                (plist-put entry :delivering nil)
                (niwa-session--set-active-dropped-file-grants
                 session restore)))))
        (when-let* ((marker
                     (niwa--active-response-marker info buffer)))
          (plist-put info :niwa-steering-response-start
                     (copy-marker marker nil)))))))

(defun niwa-tools--handle-message-inject (fsm)
  "WAIT-state handler: drain FSM's inbox into the next request.

Runs before `gptel--handle-wait' fires the HTTP request.  For the
context that owns FSM, injects each unread record as a separate user-role
communication block, and then removes it from the retained FIFO.  Each
injected block is also written to the owning transcript, preserving the
model-visible communication in conversation history."
  (when-let* ((ctx (niwa-tools--context-for fsm)))
    (let* ((agent-p (niwa-agent-invocation-p ctx))
           (info (gptel-fsm-info fsm))
           (messages (niwa-tools--mailbox-new-messages
                      ctx (plist-get info :buffer) nil fsm))
           (data (plist-get info :data)))
      (when (and messages data)
        (when agent-p
          (niwa--split-open-reasoning-before-user-input info))
        (cl-loop
         for message in messages
         for block = (niwa-tools--message-delivery-block message)
         for sender = (or (plist-get message :sender) "unknown")
         do
         (when agent-p
           (niwa-agent-conversation-record-activity
            ctx
            (list :type 'message
                  :from sender
                  :summary (format "message from %s" sender)))
           (unless (niwa-agent-conversation-insert-user-block
                    ctx (niwa-tools--message-transcript-block message block)
                    (niwa--active-response-marker
                     info (niwa-agent-invocation-buffer ctx)))
             (error "Mailbox transcript insertion failed")))
         (unless agent-p
           (unless (niwa-tools--insert-session-injected-prompt
                    ctx fsm message block)
             (error "Mailbox transcript insertion failed")))
         (gptel--inject-prompt
          (plist-get info :backend) data
          (list :role "user" :content block))))
      (when (and messages data)
        (niwa-tools-acknowledge-turn-mail ctx fsm messages)))))

(defun niwa-tools--agent-roster-state (entry)
  "Return ENTRY's roster state label, or nil while it is quietly idle."
  (let ((activity (plist-get entry :activity))
        (attention (plist-get entry :attention)))
    (cond ((niwa-agent-control-active-activity-p activity) (symbol-name activity))
          ((eq attention 'mail) "idle, mail waiting")
          ((eq attention 'result) "idle, result unread"))))

(defun niwa-tools-agent-roster (owner &optional full-p)
  "Return OWNER's active direct children as reminder body and deferred commit.
Only active children, and idle ones with waking mail or an unread result,
get a row with their state; the rest collapse into one count line.  After
the first delivery only changed rows and a changed count are sent.  The
engine commits the captured roster only after acknowledging delivery.
With FULL-P, restore the whole current roster after context loss."
  (when-let* ((ctx (niwa-tools--context-for owner))
              (session
               (if (niwa-session-p ctx)
                   ctx
                 (niwa-agent-invocation-parent-session ctx)))
              (parent-path
               (niwa-agent-control-context-path ctx)))
    (let* ((info (niwa-engine-info owner))
           (seen (and (not full-p) (plist-get info :niwa-agent-roster-seen)))
           (rows nil) (idle 0))
      (dolist (entry (niwa-agent-control-direct-children session parent-path))
        (if-let* ((state (niwa-tools--agent-roster-state entry)))
            (push (list (plist-get entry :path) (plist-get entry :role) state)
                  rows)
          (cl-incf idle)))
      (setq rows (nreverse rows))
      (let* ((changed
              (cl-remove-if
               (lambda (row)
                 (equal (nth 2 row) (cdr (assoc (car row) (car seen)))))
               rows))
             (count-changed (/= idle (or (cdr seen) 0))))
        (when (or changed count-changed)
          (list :body
                (concat
                 "<agent-roster>\n"
                 (if seen "Direct child agent changes:\n" "Direct child agents:\n")
                 (mapconcat
                  (lambda (row)
                    (format "- `%s` (`%s`, %s)"
                            (nth 0 row) (nth 1 row) (nth 2 row)))
                  changed "\n")
                 (and changed (> idle 0) "\n")
                 (and (> idle 0)
                      (format "%d idle agent%s: read sessions://current/agents/"
                              idle (if (= idle 1) "" "s")))
                 "\n</agent-roster>")
                :commit
                (let ((state (cons (mapcar (lambda (row)
                                             (cons (car row) (nth 2 row)))
                                           rows)
                                   idle)))
                  (lambda ()
                    (setf (niwa-engine-info owner)
                          (plist-put (niwa-engine-info owner)
                                     :niwa-agent-roster-seen state))))))))))

(defun niwa-tools--handle-agent-roster-inject (fsm)
  "WAIT-state handler: expose direct children to FSM exactly once."
  (when-let* (((plist-get (gptel-fsm-info fsm) :data))
              (roster (niwa-tools-agent-roster fsm)))
    (niwa-reminders-stage-entry
     fsm 'agent-roster (plist-get roster :body) (plist-get roster :commit))))


(provide 'niwa-tools)
;;; niwa-tools.el ends here
