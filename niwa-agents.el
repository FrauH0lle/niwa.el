;;; niwa-agents.el -- Agent definitions -*- lexical-binding: t -*-

;;; Commentary:

;; Declarative definitions for the specialised sub-agents that niwa spawns
;; through the agent-start tool: `worker' (implementation), `explorer' (read-only
;; investigation), `verifier' (adversarial read-only verification), and
;; `reviewer' (structured code review).  Uses the `niwa-define-agent' macro
;; to bundle tool groups, prompt files, turn limits, and reminders.
;;
;; Per-turn state (cloned reminders and deferred-tool lifecycle)
;; lives on `niwa-agent-invocation' structs created at dispatch time rather
;; than on the agent definition itself.

;;; Code:

(eval-when-compile
  (require 'cl-lib)
  (require 'subr-x))

(require 'niwa-tool-registry)
(require 'niwa-engine)
(require 'niwa-models)
(require 'niwa-system)

;; `cl-seq'
(declare-function cl-delete-duplicates "cl-seq" (cl-seq &rest cl-keys))
(declare-function cl-remove-if-not "cl-seq" (cl-pred cl-list &rest cl-keys))
(declare-function cl-some "cl-seq" (cl-pred cl-seq &rest cl-rest))

;; `gptel-request'
(declare-function gptel--model-name "ext:gptel-request" (model))
(declare-function gptel-backend-name "ext:gptel-request" (cl-x) t)
(declare-function gptel-backend-p "ext:gptel-request" (cl-x))
(declare-function gptel-tool-description "ext:gptel-request" (cl-x) t)
(defvar gptel-tools)

;; `niwa-hooks'
(declare-function niwa-hooks-annotate-rules-source
                  "niwa-hooks"
                  (rules source &optional source-file source-root))
(declare-function niwa-hooks-normalize-rules
                  "niwa-hooks" (rules &optional scope))
(autoload 'niwa-hooks-annotate-rules-source "niwa-hooks")
(autoload 'niwa-hooks-normalize-rules "niwa-hooks")

;; `niwa-plan-mode'
(declare-function niwa-plan-mode-active-p "niwa-plan-mode"
                  (&optional session))
(autoload 'niwa-plan-mode-active-p "niwa-plan-mode")

;; `niwa-presets'
(declare-function niwa-preset--resolved-metadata
                  "niwa-presets" (name))

;; `niwa-reminders'
(declare-function niwa-reminders-clone-list "niwa-reminders" (reminders))
(declare-function niwa-reminders-make-max-turns-warning "niwa-reminders"
                  (&optional threshold))
(declare-function niwa-reminders-serialize-agent-templates
                  "niwa-reminders" (reminders))
(autoload 'niwa-reminders-clone-list "niwa-reminders")
(autoload 'niwa-reminders-make-max-turns-warning "niwa-reminders")
(autoload 'niwa-reminders-serialize-agent-templates "niwa-reminders")

;; `niwa-structs'
(autoload 'niwa-agent-path-p "niwa-structs")

;; `niwa-tools'
(declare-function niwa-tools--ctx-tool-catalog "niwa-tools" (ctx))
(autoload 'niwa-tools--ctx-tool-catalog "niwa-tools")
(autoload 'niwa-tools--buffer-context "niwa-tools")
(autoload 'niwa-tools--eval-roster "niwa-tools")
(autoload 'niwa-tools--listing-engine "niwa-tools")
(autoload 'niwa-tools--permitted-inspections "niwa-tools")
(autoload 'niwa-tools--restriction "niwa-tools")

;;
;;; Agent struct and registry

(cl-defstruct (niwa-agent (:constructor niwa-agent--create))
  "Agent definition for niwa sub-agents."
  (name nil :type string)
  (description nil :type string)
  (tools nil :type list)
  ;; A skill can bind tools before the model-dependent prompt freezes.
  (tools-fixed-p nil :type boolean)
  (system-prompt nil :type (or string function))
  (context-components nil :type list)
  (max-turns nil :type (or null integer))
  (reminders nil :type list)
  (hook-rules nil :type list)
  (frozen-p nil :type boolean))

(cl-defstruct
    (niwa-agent-configuration
     (:constructor niwa-agent-configuration--create))
  "Frozen identity and request state for one retained agent."
  (agent nil :type niwa-agent)
  (request-locals nil :type list)
  ;; Non-nil when the frozen prompt carries the context-management section.
  (context-editing-p nil :type boolean))

(defconst niwa-agent-request-local-symbols
  '(gptel--num-messages-to-send
    gptel--request-params
    gptel--schema
    gptel-backend
    gptel-cache
    gptel-context
    gptel-include-reasoning
    gptel-max-tokens
    gptel-mode
    gptel-model
    gptel-reasoning-effort
    gptel-stream
    gptel-system-prompt
    gptel-temperature
    gptel-tools
    gptel-track-media
    gptel-track-response
    gptel-use-context
    gptel-use-curl
    gptel-use-tools
    niwa-model-tiers
    niwa-model-workloads)
  "Closed buffer-local schema for frozen retained-agent requests.")

(defun niwa-agent-request-locals-p (locals &optional complete)
  "Return non-nil when LOCALS has unique allowed keys.
When COMPLETE is non-nil, require every request-local key exactly once."
  (and (proper-list-p locals)
       (cl-every (lambda (entry)
                   (and (consp entry)
                        (memq (car entry)
                              niwa-agent-request-local-symbols)))
                 locals)
       (= (length locals)
          (length (delete-dups (mapcar #'car locals))))
       (or (not complete)
           (= (length locals)
              (length niwa-agent-request-local-symbols)))))

(defun niwa-agent-configuration-model-metadata (configuration)
  "Return the provider, model and effort CONFIGURATION sends, or nil.
The value is (:backend NAME :model NAME :effort NAME), all strings.  A nil
effort means none was selected, so the provider's default applies.  Return
nil unless CONFIGURATION names both a backend and a model."
  (when (niwa-agent-configuration-p configuration)
    (let* ((locals (niwa-agent-configuration-request-locals configuration))
           (backend (alist-get 'gptel-backend locals))
           (model (alist-get 'gptel-model locals))
           (effort (alist-get 'gptel-reasoning-effort locals)))
      (when (and (gptel-backend-p backend) model)
        (list :backend (gptel-backend-name backend)
              :model (gptel--model-name model)
              :effort (and effort (format "%s" effort)))))))

(defun niwa-agent-model-metadata-p (value)
  "Return non-nil when VALUE has the provider metadata shape.
See `niwa-agent-configuration-model-metadata'."
  (and (proper-list-p value)
       (= (length value) 6)
       (stringp (plist-get value :backend))
       (stringp (plist-get value :model))
       (plist-member value :effort)
       (or (null (plist-get value :effort))
           (stringp (plist-get value :effort)))))

(defvar niwa-agent--registry nil
  "Alist mapping agent name strings to `niwa-agent' structs.")

(defconst niwa-agent-task-path-property "NIWA_AGENT_PATH"
  "Org property that identifies a retained agent's own task heading.")

(defvar niwa-agent--default
  (niwa-agent--create
   :name "default"
   :description "Agent inheriting its delegator's effective configuration.")
  "Default retained-agent role configuration.
Its context observations are inherited when it freezes; see
`niwa-agent--effective-context-components'.")

(defconst niwa-agent--root-only-components
  '(active-goal goal-policy journal)
  "Root context observations that no delegated agent inherits.
The Goal belongs to the root's continuation, and the journal map serves the
root's memory review rather than delegated work.")

(defun niwa-agent-default ()
  "Return the default inherited agent role."
  niwa-agent--default)

(defcustom niwa-agent-extra-tool-specs nil
  "Alist mapping agent names to extra tool specs.

Each entry is (AGENT-SYMBOL . SPEC-LIST) where SPEC-LIST uses the same
forms accepted by `niwa-define-agent''s :tools keyword (bare
symbols, (:group X), (:tool X), (:inspect X), (:discoverable X)).

Merged into the role's resolved tool list before a retained agent freezes its
configuration. Active entries flow into the sub-agent's gptel tool set and
deferred tools seed the invocation's `tool-catalog' for live eval or
native promotion.  Inspection grants are tracked separately."
  :group 'niwa
  :type '(alist :key-type symbol :value-type (repeat sexp)))

(defconst niwa-agent--communication-tool-specs
  '((:tool "send-message") (:discoverable (:inspect agents)))
  "Tools available to every named role.
send-message is native because agents routinely report to their parent.")

(defconst niwa-agent--control-tool-specs
  '((:discoverable (:tool "wait-for-mail"))
    (:discoverable (:tool "interrupt-turn")))
  "Tools added to every named role that possesses agent-start.")

(defun niwa-agent-default-native-tools (catalog tools)
  "Return inherited native TOOLS plus native communication tools in CATALOG.
A default child inherits its delegator's native tools and its permitted
specialist CATALOG.  A communication tool that named roles receive natively
becomes native here too, but only when the inherited catalog permits it."
  (cl-delete-duplicates
   (append tools
           (cl-loop for spec in niwa-agent--communication-tool-specs
                    for name = (and (eq (car spec) :tool) (cadr spec))
                    when (and name
                              (cl-some (lambda (entry)
                                         (equal (car entry) (list "niwa" name)))
                                       catalog))
                    collect (niwa-tool-gptel-tool (niwa-tool-ensure name))))
   :test #'eq :from-end t))

(defun niwa-agent--specs-contain-tool-p (specs name)
  "Return non-nil when resolved SPECS contain the exact call NAME."
  (when-let* ((resolved (ignore-errors (niwa-tool-resolve specs))))
    (cl-some (lambda (tool)
               (equal name (niwa-tool-call-name tool)))
             (append (plist-get resolved :active)
                     (plist-get resolved :discoverable)))))

(defun niwa-agent--declared-specs (agent)
  "Return AGENT's declared tool specs with user extras appended."
  (if (or (niwa-agent-frozen-p agent) (niwa-agent-tools-fixed-p agent))
      (niwa-agent-tools agent)
    (let* ((name (niwa-agent-name agent))
           (extras
            (alist-get (intern name) niwa-agent-extra-tool-specs)))
      (append (niwa-agent-tools agent) extras))))

(defun niwa-agent--inherited-specs (restriction)
  "Return the delegator's inspections and specialist specs under RESTRICTION.
Resolve the delegator from the buffer, not an unrelated dynamic engine.
Freeze membership, not transient Plan or Goal visibility."
  (let* ((owner (niwa-tools--buffer-context))
         (catalog (and owner (niwa-tools--ctx-tool-catalog owner)))
         (roster (and catalog (niwa-tools--eval-roster
                               owner :include-hidden t :restriction restriction))))
    (append
     (niwa-tools--permitted-inspections owner restriction)
     (cl-loop for (path . _summary) in catalog
              for tool = (niwa-tool-get (cadr path) (car path))
              when (and tool (member (niwa-tool-call-name tool) roster))
              collect (list :discoverable (list :tool (copy-tree path)))))))

(defun niwa-agent--effective-specs (agent)
  "Return AGENT's tool specs merged with user-declared extras.

Combines `niwa-agent-tools' with any matching entry in
`niwa-agent-extra-tool-specs'.  The agent's own specs come first so
the built-in set stays stable; user extras are appended.  An unfrozen
default role also inherits the caller's effective specialist identities.
Freezing these explicit specs preserves membership on later invocations."
  (let ((name (niwa-agent-name agent))
        (base (niwa-agent--declared-specs agent)))
    ;; Restored frozen specs still need their lazy tool groups registered.
    (niwa-tool-ensure "note-write")
    (cond
     ((or (niwa-agent-frozen-p agent) (niwa-agent-tools-fixed-p agent)) base)
     ((equal name "default")
      (append base (niwa-agent--inherited-specs
                    (niwa-tools--restriction niwa--current-request))))
     (t
      (cl-delete-duplicates
       (append base
               '((:inspect tools) (:discoverable notes))
               niwa-agent--communication-tool-specs
               (when (niwa-agent--specs-contain-tool-p base "agent-start")
                 niwa-agent--control-tool-specs))
       :test #'equal)))))

(defun niwa-agent--fork-native-tools ()
  "Return native grants from the invoking conversation's provider offer."
  (let* ((engine (niwa-tools--listing-engine))
         (info (and engine (niwa-engine-info engine)))
         (admitted (mapcar #'niwa-tool-for-gptel (plist-get info :tools))))
    ;; A composer fork owns a workflow request but no provider turn.
    (if (or (not engine) (and (niwa-request-p engine) (not (plist-get info :backend))
                              (not (plist-member info :tools))))
        gptel-tools
      ;; A projected inspection-only read is not an ordinary file grant.
      (seq-filter (lambda (provider) (memq (niwa-tool-for-gptel provider) admitted))
                  gptel-tools))))

(defun niwa-agent-for-skill (agent tools bridge named)
  "Return a copy of AGENT bounded by the caller, TOOLS and BRIDGE.
NAMED means the skill also selects a role with its own tool grants."
  (niwa-tool-ensure "send-message")
  (let* ((fork (copy-niwa-agent agent))
         (inherited (niwa-agent--inherited-specs bridge))
         (role (and named (niwa-tool-resolve (niwa-agent--effective-specs agent))))
         (permitted (and role (append (plist-get role :active)
                                      (plist-get role :discoverable))))
         specs catalog)
    (dolist (spec inherited)
      (let ((grant (if (eq (car spec) :discoverable) (cadr spec) spec)))
        (if (eq (car grant) :inspect)
            (when (and (or (not named) (member spec (plist-get role :inspections)))
                       (or (eq tools :unrestricted)
                           (member (format "inspect:%s" (cadr grant)) tools)))
              (push spec specs))
          (let* ((path (cadr grant)) (tool (niwa-tool-get (cadr path) (car path))))
            (when (or (not named) (memq tool permitted))
              (push (list path) catalog)
              (push spec specs))))))
    (dolist (provider (niwa-agent-default-native-tools catalog (niwa-agent--fork-native-tools)))
      (when-let* ((tool (niwa-tool-for-gptel provider))
                  ((or (not named) (memq tool permitted)))
                  ((or (eq tools :unrestricted) (member (niwa-tool-call-name tool) tools))))
        (push (list :tool (list (niwa-tool-category tool) (niwa-tool-name tool))
                    :description (gptel-tool-description provider)) specs)))
    (setf (niwa-agent-tools fork) (nreverse specs)
          (niwa-agent-tools-fixed-p fork) t)
    fork))

(defun niwa-agent-has-tool-p (agent name)
  "Return non-nil if AGENT's effective grants include call NAME, even deferred."
  (niwa-agent--specs-contain-tool-p (niwa-agent--effective-specs agent) name))

(defun niwa-agent-get (name)
  "Get the `niwa-agent' struct for NAME (symbol or string)."
  (alist-get (if (symbolp name) (symbol-name name) name)
             niwa-agent--registry nil nil #'equal))

(defun niwa-agent--effective-context-components (agent)
  "Return the context observations AGENT receives.
A named role selects its own.  The unfrozen default role inherits its
delegator's: a delegating agent's own selection, or the root's observations
except `niwa-agent--root-only-components'.  The default role inherits the
delegator's system prompt, whose changing parts arrive as these observations,
so without them it would lack workspace guidance and environment facts."
  (if (or (niwa-agent-frozen-p agent)
          (not (equal "default" (niwa-agent-name agent))))
      (niwa-agent-context-components agent)
    ;; Resolve the delegator from its buffer, as for inherited tool specs.
    (let ((owner (niwa-tools--buffer-context)))
      (if (niwa-agent-invocation-p owner)
          (copy-sequence
           (niwa-agent-context-components
            (niwa-agent-invocation-agent owner)))
        (cl-remove-if (lambda (name)
                        (memq name niwa-agent--root-only-components))
                      (niwa-system-context-components niwa--session))))))

(defun niwa-agent-resolve-role (role)
  "Resolve optional ROLE to an agent definition or signal a user error."
  (cond
   ((null role) (niwa-agent-default))
   ((not (and (stringp role) (not (string-empty-p role))))
    (user-error "Agent role must be a non-empty string when provided"))
   ((niwa-agent-get role))
   (t (user-error "Unknown agent role: %s" role))))

(defun niwa-agent-freeze (agent)
  "Return a frozen configuration snapshot of AGENT.

Dynamic system instructions, inherited context observations, and user tool
augmentation are materialized in the caller's current session context, so a
retained follow-up keeps them.  Reminders and hooks remain templates,
but are copied so later role redefinition cannot alter retained follow-ups.
Every reminder must have a durable recipe because retained agents survive a
cold session resume."
  (if (niwa-agent-frozen-p agent)
      agent
    (let ((frozen (copy-niwa-agent agent))
          (system-prompt (niwa-agent-system-prompt agent)))
      (niwa-reminders-serialize-agent-templates
       (niwa-agent-reminders agent))
      (setf (niwa-agent-tools frozen)
            (copy-tree (niwa-agent--effective-specs agent))
            (niwa-agent-context-components frozen)
            (niwa-agent--effective-context-components agent)
            (niwa-agent-system-prompt frozen)
            (cond
             ((stringp system-prompt) system-prompt)
             ((functionp system-prompt) (funcall system-prompt))
             ((null system-prompt) nil)
             (t (error "Agent %s has invalid system-prompt: %S"
                       (niwa-agent-name agent) system-prompt)))
            (niwa-agent-reminders frozen)
            (niwa-reminders-clone-list
             (niwa-agent-reminders agent))
            (niwa-agent-hook-rules frozen)
            (copy-tree (niwa-agent-hook-rules agent))
            (niwa-agent-frozen-p frozen) t)
      frozen)))

(defmacro niwa-define-agent (name &rest keys)
  "Define a niwa agent NAME with declarative KEYS.

KEYS is a plist with the following recognized keys:

  :description    STRING    -- agent description
  :tools          LIST      -- tool specs for `niwa-tool-resolve-gptel'
  :system-components LIST   -- ordered prompt profile components
  :max-turns      INTEGER   -- max conversation turns (nil = unlimited)
  :reminders      LIST      -- list of `niwa-reminder' structs used as
                               templates; cloned per invocation for
                               independent `last-fired' tracking
  :hooks          LIST      -- declarative hook rules scoped to this agent.
                               Local `Stop' entries are treated as
                               `SubagentStop'

Creates a `niwa-agent' struct and registers it in
`niwa-agent--registry'.  The name `default' is reserved for the
general-purpose agent, which is identified by that name."
  (declare (indent 1))
  ;; The registry key is the symbol name, so an uninterned `default' counts.
  (when (equal (symbol-name name) "default")
    (user-error "Agent role name `default' is reserved for the general-purpose agent"))
  (unless (zerop (% (length keys) 2))
    (error "Agent definition keys must form a plist: %s" name))
  (let ((remaining keys))
    (while remaining
      (unless (memq (car remaining)
                    '(:description :tools :system-components
                      :max-turns :reminders :hooks))
        (error "Unknown agent definition key: %s" (car remaining)))
      (setq remaining (cddr remaining))))
  (let* ((name-str (symbol-name name))
         (system-components (plist-get keys :system-components))
         (tool-specs (plist-get keys :tools))
         (hooks (plist-get keys :hooks))
         (system-prompt-form
          (when system-components
            `(lambda ()
               (niwa-system-build-prompt
                (list :workspace-aware t
                      :components ,system-components)
                :retained t
                :workspace (and niwa--session
                                (niwa-session-workspace niwa--session))
                :working-directory
                (niwa-conversation-working-directory niwa--session)
                :session niwa--session
                :refresh-buffer (current-buffer))))))
    `(let ((agent (niwa-agent--create
                   :name ,name-str
                   :description ,(plist-get keys :description)
                   :tools ',tool-specs
                   :system-prompt ,system-prompt-form
                   :context-components
                   (cl-intersection ,system-components
                                    niwa-system-retained-components)
                   :max-turns ,(plist-get keys :max-turns)
                   :reminders ,(plist-get keys :reminders)
                   :hook-rules
                   ,(when hooks
                      `(progn
                         (niwa-hooks-annotate-rules-source
                          (niwa-hooks-normalize-rules ',hooks 'agent)
                          'user nil user-emacs-directory))))))
       (setf (alist-get ,name-str niwa-agent--registry nil nil #'equal)
             agent)
       agent)))

(cl-defstruct (niwa-agent-invocation
               (:constructor niwa-agent-invocation--create))
  "Per-invocation state for a spawned sub-agent.

Holds the cloned reminders list and a turn counter that are private to
this particular invocation of AGENT. Created fresh each time
`niwa-agent-runtime-dispatch' starts a turn, then stored both buffer-locally
and on the provider request so transforms, tools, and terminal callbacks can
find it throughout that turn.

The `deferred-*' slots mirror the same-named slots on `niwa-session'
and give the spawned agent its own deferred-tool lifecycle, independent
of the main chat's session state. The polymorphic accessors in
`niwa-tools.el' dispatch on struct type so the WAIT handler,
pipeline, and reminders can share one code path for both contexts.

Persistence slots. AGENT-ID is the internal join key in the parent session's
`agent-transcripts' alist and in the on-disk transcript filename.  PATH is the
canonical model-visible address of this retained conversation in the session
agent tree.
PARENT-DATA-BUFFER points back at the parent chat (data) buffer;
PARENT-SESSION points at the top-level session (transcripts always live
under the top-level session's `agents/' subdirectory). PARENT-TURN is
the in-flight parent turn number at allocation time, computed as
`niwa-current-turn' so it reflects
the current turn rather than the last completed one.  BUFFER is
the agent's own gptel buffer; TRANSCRIPT-RELATIVE-PATH is the
path to its on-disk transcript file relative to the top-level
session directory.  TRANSCRIPT-STATUS tracks running / completed
/ error / aborted; SIDECAR-DIRTY signals that a sidecar write
failed and should be retried at the next save point.  The save timer
and render-data markers are runtime-only caches for cheap live updates."
  (agent nil :type niwa-agent)
  (reminders nil :type list)
  (turn-count 0 :type integer)
  (tool-catalog nil :type list)
  (tool-inspections nil :type list)
  (plan-read-only nil :type boolean)
  ;; Accepted implementation permission inherited by this invocation only.
  ;; Persistence
  (agent-id nil :type (or null string))
  (path nil :type (or null string))
  (description nil :type (or null string))
  (parent-session nil)
  (working-directory nil :type (or null string))
  (parent-data-buffer nil)
  (parent-turn nil :type (or null integer))
  ;; Root engine owner whose Goal pays for this invocation's usage, or nil.
  (goal-owner nil)
  (buffer nil)
  (transcript-relative-path nil :type (or null string))
  (transcript-status nil :type (or null symbol))
  (sidecar-dirty nil :type boolean)
  ;; Why transcript setup or its latest save failed, for error reports.
  (persistence-failure nil :type (or null string))
  ;; Rules accumulate across nested skills (additive); model/effort are
  ;; last-writer-wins.  A fork starts with only the fork skill's own rules;
  ;; the parent's request rules never propagate to a child.
  frozen-configuration
  ;; Skill-scoped selector, stored as (:tier TIER) or (:backend BACKEND :model
  ;; MODEL). The historical slot name is kept because request-scoped skill code
  ;; already uses the same terminology.
  skill-model-override
  skill-effort-override
  hook-rules
  ;; handle-state metadata for the badge. CALL-COUNT increments on each
  ;; gptel-pre-tool-call-functions firing within this invocation's buffer.
  ;; STARTED-AT is the wall-clock at allocation; the difference at completion
  ;; gives ELAPSED for the done badge. TERMINAL-REASON carries an error / abort
  ;; reason string for the error / aborted badges.
  (call-count 0 :type integer)
  (started-at nil)
  ;; Float time of the latest tool call or streamed model output; the
  ;; agent roster reports quiet time since then (or since STARTED-AT).
  (progress-at nil)
  (terminal-reason nil :type (or null string))
  (verdict nil :type (or null symbol))
  (activity nil :type list)
  ;; Runtime-only caches for live agent updates.
  (hook-audits nil :type list)
  (transcript-save-timer nil)
  (render-data-start-marker nil)
  (render-data-end-marker nil)
  (parent-tool-use-id nil :type (or null string))
  ;; Runtime-only provider-turn state.  Durable identity and unread mail live
  ;; on the root session's `niwa-agent-record'.
  ;; Nil for inspection/preparation handles that have not admitted a provider.
  (ownership-epoch nil :type (or null integer))
  runtime-fsm
  runtime-cancel
  (runtime-context nil :type list)
  ;; Non-nil from dispatch until the started invocation is published; a
  ;; terminal callback in that window cannot settle it.
  (runtime-unpublished nil :type boolean)
  ;; A string holds the interim answer of a parked provider turn.  A
  ;; plist belongs to settlement and cannot start another provider request.
  runtime-pending-response
  ;; This turn's latest response, once a seal took it from the live transcript.
  (runtime-sealed-response nil :type (or null string))
  ;; A mutable invocation cannot itself key the transport's `equal' table.
  (runtime-continuation-key (make-symbol "agent-continue") :read-only t)
  runtime-budget-timer
  runtime-release-wait
  ;; Cumulative input and output, nil once any request lacks a total.
  (runtime-prior-usage 0 :type (or null integer))
  (runtime-settled-p nil :type boolean))

(cl-defmethod niwa-engine-info ((owner niwa-agent-invocation))
  (if-let* ((fsm (niwa-agent-invocation-runtime-fsm owner)))
      (niwa-engine-info fsm)
    (niwa-agent-invocation-runtime-context owner)))

(cl-defmethod (setf niwa-engine-info)
    (value (owner niwa-agent-invocation))
  (if-let* ((fsm (niwa-agent-invocation-runtime-fsm owner)))
      (setf (niwa-engine-info fsm) value)
    (setf (niwa-agent-invocation-runtime-context owner) value)))

(defun niwa-plan-read-only-request-p ()
  "Return non-nil when the ambient request or invocation is Plan read-only."
  (or (and niwa--current-request
           (niwa-request-plan-read-only niwa--current-request))
      (and niwa--agent-invocation
           (niwa-agent-invocation-plan-read-only
            niwa--agent-invocation))))

(defun niwa-plan-read-only-p (&optional session)
  "Return non-nil when the ambient caller works under Plan read-only authority.
That is either the immutable request or invocation stamp, or the live sticky
Plan flag of SESSION.  SESSION defaults to the current buffer's session, else
the ambient agent invocation's root session."
  (or (niwa-plan-read-only-request-p)
      (niwa-plan-mode-active-p
       (or session
           niwa--session
           (and niwa--agent-invocation
                (niwa-agent-invocation-parent-session
                 niwa--agent-invocation))))))

(defun niwa-agent-invocation-require-path (invocation)
  "Return INVOCATION's canonical path, or signal an error."
  (let ((path (niwa-agent-invocation-path invocation)))
    (unless (niwa-agent-path-p path)
      (error "Agent invocation has no canonical path: %s"
             (niwa-agent-invocation-agent-id invocation)))
    path))

(defun niwa-agent-invocation-create (agent)
  "Create a fresh `niwa-agent-invocation' for AGENT.

The invocation gets an independent clone of AGENT's reminders so
`last-fired' tracking is isolated from other invocations.  When the agent
has a `max-turns' cap, a one-shot max-turns-warning reminder is
prepended automatically so the agent gets a single nudge near the turn
limit without any per-agent declaration.

The agent's `:tools' spec is resolved; the `:discoverable' portion seeds the
invocation's `tool-catalog' for live eval or native promotion.  read
exposes the resulting callable contracts at tools://."
  (niwa-tool-ensure "send-message")
  (niwa-tool-ensure "eval")
  (let* ((reminders (niwa-reminders-clone-list
                     (niwa-agent-reminders agent)))
         (resolved (niwa-tool-resolve (niwa-agent--effective-specs agent)))
         (deferred-tools (plist-get resolved :discoverable))
         (tool-catalog
          (mapcar (lambda (tool)
                    (cons (list (niwa-tool-category tool)
                                (niwa-tool-name tool))
                          (niwa-tool-summary tool)))
                  deferred-tools)))
    (when (niwa-agent-max-turns agent)
      (push (niwa-reminders-make-max-turns-warning) reminders))
    (niwa-agent-invocation--create
     :agent agent
     :reminders reminders
     :hook-rules (copy-sequence (niwa-agent-hook-rules agent))
     :turn-count 0
     :tool-catalog tool-catalog
     :tool-inspections (plist-get resolved :inspections)
     ;; stamp wall-clock at invocation creation so the completed-handle badge
     ;; can compute elapsed time.
     :started-at (current-time))))

(defun niwa-agent-to-gptel-spec (agent)
  "Convert `niwa-agent' AGENT to a gptel agent plist.

Returns a cons (NAME . PLIST) suitable for the request-local role roster."
  (let* ((tool-specs (niwa-agent--effective-specs agent))
         (sys-prompt (niwa-agent-system-prompt agent))
         (system-spec (cond
                       ((stringp sys-prompt) sys-prompt)
                       ((functionp sys-prompt)
                        (list :function
                              (lambda (_system) sys-prompt)))
                       (t (error "Agent %s has invalid system-prompt: %S"
                                 (niwa-agent-name agent) sys-prompt)))))
    (cons (niwa-agent-name agent)
          (list :description (niwa-agent-description agent)
                :tools `(:function
                         (lambda (_tools)
                           (cl-delete-duplicates
                            (plist-get
                             (niwa-tool-resolve-gptel ',tool-specs)
                             :active))))
                :system system-spec))))


;;
;;; Agent definitions

(niwa-define-agent worker
  :description "Implements repository changes and can delegate recursively."
  :tools ((:tool ("niwa" "read")) (:tool ("niwa" "glob")) (:tool ("niwa" "grep"))
          (:discoverable read)
          (:tool ("niwa" "apply-patch")) (:discoverable edit) (:tool "bash")
          (:tool ("niwa" "eval"))
          (:tool "execution-io")
          (:discoverable code)
          (:discoverable web)
          (:discoverable elisp)
          (:discoverable (:inspect executions))
          (:discoverable (:tool "execution-stop"))
          (:discoverable (:tool "ask"))
          (:tool ("niwa" "skill"))
          (:discoverable (:inspect skills))
          (:discoverable (:tool "task-write"))
          (:discoverable (:inspect tasks))
          (:discoverable (:tool "agent-start")))
  :system-components
  '((role :file "agents/worker.md")
    task-policy
    report-tone
    memory-policy
    memory-save-policy
    tool-orchestration
    resources
    workspace-config
    memory
    environment
    skill-policy
    tools
    skills
    long-running-work))

(niwa-define-agent explorer
  :description "Read-only codebase and web research; can delegate authorized implementation to a worker."
  :tools ((:tool ("niwa" "read")) (:tool ("niwa" "glob")) (:tool ("niwa" "grep"))
          (:discoverable read)
          (:discoverable code)
          (:discoverable web)
          (:discoverable elisp)
          (:discoverable (:tool "ask"))
          (:tool ("niwa" "skill"))
          (:discoverable (:inspect skills))
          (:discoverable (:tool "task-write"))
          (:discoverable (:inspect tasks))
          (:discoverable (:tool "agent-start")))
  :system-components
  '((role :file "agents/explorer.md")
    task-policy
    report-tone
    tool-orchestration
    resources
    workspace-config
    environment
    skill-policy
    tools
    skills))

(niwa-define-agent verifier
  :description "Read-only adversarial checks against requirements with a PASS, FAIL, or PARTIAL verdict."
  :tools ((:tool ("niwa" "read")) (:tool ("niwa" "glob")) (:tool ("niwa" "grep"))
          (:discoverable read) (:tool "bash") (:tool ("niwa" "eval")) (:tool "execution-io")
          (:discoverable code)
          (:discoverable elisp)
          (:discoverable (:tool "ask")))
  :system-components
  '((role :file "agents/verifier.md")
    task-policy
    report-tone
    tool-orchestration
    resources
    workspace-config
    environment
    tools
    long-running-work))

(niwa-define-agent reviewer
  :description "Read-only diff review with prioritized findings in JSON."
  :tools ((:tool ("niwa" "read")) (:tool ("niwa" "glob")) (:tool ("niwa" "grep"))
          (:discoverable read) (:tool "bash") (:tool "execution-io")
          (:discoverable code))
  :system-components
  '((role :file "agents/reviewer.md")
    task-policy
    tool-orchestration
    resources
    workspace-config
    environment
    tools
    long-running-work))


;;
;;; Request-time agent setup

(defvar-local niwa-agents--specs nil
  "Request-local alist of available agent role specifications.")

(defun niwa-agents-specs (&optional buffer)
  "Return the agent role specifications visible in BUFFER.
BUFFER defaults to the current buffer."
  (buffer-local-value 'niwa-agents--specs
                      (or buffer (current-buffer))))

(defun niwa-agents-set-specs (specs)
  "Install request-local agent role SPECS in the current buffer."
  (setq-local niwa-agents--specs specs))

(defun niwa-agents--setup-for-request (&optional preset-name)
  "Set up agents for the current request.

If PRESET-NAME is non-nil and declares an `:agents' entry in
`niwa-preset--registry', only those agents are registered -- an
explicit empty declaration registers none.  A preset with no `:agents'
key at all registers the whole registry.

Populate the request-local role roster in the chat buffer."
  (let* ((meta (and preset-name
                    (niwa-preset--resolved-metadata preset-name)))
         (declared (plist-member meta :agents))
         (allowed-names (and declared
                             (mapcar #'symbol-name (cadr declared))))
         (niwa-specs
          (mapcar (lambda (entry)
                    (niwa-agent-to-gptel-spec (cdr entry)))
                  (if declared
                      (cl-remove-if-not
                       (lambda (entry) (member (car entry) allowed-names))
                       niwa-agent--registry)
                    niwa-agent--registry))))
    (niwa-agents-set-specs niwa-specs))
  nil)

(provide 'niwa-agents)
;;; niwa-agents.el ends here
