;;; niwa-preset-resource.el --- Read-only preset catalog -*- lexical-binding: t -*-

;;; Commentary:
;; Registered Niwa presets only.  Never apply one during inspection.

;;; Code:

(require 'gptel)
(require 'niwa-presets)
(require 'niwa-launch-policy)
(require 'niwa-resource)
(require 'niwa-tool-registry)

;; `niwa-agents'
(declare-function niwa-agents-specs "niwa-agents" (&optional buffer))

;; `niwa-coordination'
(declare-function niwa-coordination-delegate-denial "niwa-coordination" (session))

;; `niwa-system'
(defvar niwa-context-components)
(defvar niwa-system-retained-components)

;; `niwa-tools'
(autoload 'niwa-tools-resource-scope "niwa-tools")

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule-default-preset "niwa-workspace-schedule" ())

(defun niwa-preset-resource-entries ()
  "Return canonical (ADDRESS NAME) rows for registered presets."
  (cl-loop for (preset . _) in niwa-preset--registry
           for name = (symbol-name preset)
           when (and (niwa-resource-opaque-component-p name) (gptel-get-preset preset))
           collect (list (concat "niwa://presets/" (niwa-resource-encode-component name)) name)))

(defun niwa-preset-resource--summary (name)
  "Describe preset NAME without rendering its settings."
  (let ((text (plist-get (gptel-get-preset (intern-soft name)) :description)))
    (concat name (when (stringp text)
                   (concat " - " (string-clean-whitespace (substring-no-properties text)))))))

(defun niwa-preset-resource--list (values)
  "List VALUES by name, marking an empty list."
  (if values (mapconcat (lambda (item) (if (symbolp item) (symbol-name item) item)) values ", ")
    "none"))

(defun niwa-preset-resource--team (preset)
  "Explain PRESET's team mappings, not the current session's values."
  (if-let* ((policy (ignore-errors (niwa-launch--projection preset))))
      (cl-loop with niwa-model-tiers = (plist-get policy :tiers)
               for (kind . entries) in `((Tier . ,niwa-model-tiers)
                                         (Workload . ,(plist-get policy :workloads)))
               concat
               (cl-loop for (name . spec) in entries
                        for provider = (plist-get spec :provider)
                        for tier = (plist-get spec :tier)
                        for effort = (plist-get spec :effort)
                        concat (format "\n%s %s: %s; effort %s" kind name
                                       (cond (tier (if-let* ((name (niwa-model-normalize-tier tier)))
                                                       (format "tier %s" name) "unknown tier"))
                                             (provider (if-let* ((p (niwa-model-resolve-provider provider t)))
                                                           (niwa-model--provider-label p) "unavailable"))
                                             (t "inherit"))
                                       (cond ((not (plist-member spec :effort)) "inherits")
                                             ((symbolp effort) (or effort "default"))
                                             (t "unknown")))))
    "\nTeam: unknown (dynamic or unavailable preset)"))

(defun niwa-preset-resource--delegate-p (context)
  "Whether CONTEXT is a root with a delegate route in this workspace."
  (and (not (plist-get context :invocation))
       (plist-get context :session)
       (not (niwa-coordination-delegate-denial (plist-get context :session)))))

(defun niwa-preset-resource-contract (name context)
  "Explain launch defaults on callable tool NAME in CONTEXT."
  (pcase name
    ("agent-start"
     (let ((roles (niwa-agents-specs)))
       (concat
        "Omit role for general-purpose delegation. Explicit model and effort override role defaults."
        " Retained agents keep their setup.\nGeneral-purpose default: "
        (plist-get (niwa-launch-workload-preview 'default 'caller) :summary)
        (if roles "\nNamed roles:" "\nNamed roles: none")
        (cl-loop for (name . spec) in roles
                 concat (format "\n- %s: %s — %s" name
                                (plist-get (niwa-launch-workload-preview (intern-soft name) 'caller) :summary)
                                (string-clean-whitespace (or (plist-get spec :description) ""))))
        (if niwa-model-tiers "\nTiers:" "\nTiers: none")
        (cl-loop for (tier . _) in niwa-model-tiers
                 for policy = (ignore-errors (niwa-model-preview-workload nil (list :tier tier)))
                 concat (format "\n- %s: %s" tier
                                (if (plist-get policy :backend)
                                    (format "%s (%s effort)" (niwa-model--provider-label policy)
                                            (or (plist-get policy :effort) "default"))
                                  "unavailable"))))))
    ("schedule"
     (if (plist-get context :invocation) "schedule restricted to roots."
       (format (concat "Fresh workspace: %s (unattended default); stores %s unless overridden."
                       " Bound: same for a new first run; an existing target keeps its own setup."
                       " Session: follows the conversation at wake unless eligible wake-ups agree on an override.")
               (niwa-workspace-schedule-default-preset)
               (plist-get (niwa-launch-workload-preview nil 'caller) :summary))))
    ("delegate"
     (if (not (niwa-preset-resource--delegate-p context)) "delegate restricted to workspace chat and task roots."
       (concat "Prospective starts only; availability checked at launch. Follow-ups keep the task's setup.\n"
               (plist-get (niwa-launch-preview 'task) :summary) "\n"
               (plist-get (niwa-launch-preview 'worker) :summary)
               "\nExplicit model skips the role, then overrides workload model; explicit effort wins."
               (cl-loop for (preset . providers) in (or niwa-launch-menu (list (niwa-launch--implicit-menu)))
                        when preset concat
                        (format "\n%s - menu: %s"
                                (or (car (cl-find (symbol-name preset) (niwa-preset-resource-entries)
                                                  :key #'cadr :test #'equal)) preset)
                                (niwa-preset-resource--list providers))))))))

(defun niwa-preset-resource--details (preset data)
  "Describe PRESET's declarations within DATA's caller scope."
  (let* ((scope (and (plist-get data :session) (niwa-tools-resource-scope (plist-get data :context))))
         (caller (plist-get data :context))
         (tools (cdr scope))
         (meta (niwa-preset--resolved-metadata preset))
         (agents (plist-member meta :agents))
         (roles (when (member "agent-start" tools)
                  (cl-loop for (name . _) in (niwa-agents-specs (car scope))
                           when (or (not agents) (memq (intern-soft name) (cadr agents))) collect name)))
         (specs (append (plist-get meta :tool-specs)
                        (alist-get preset (default-value 'niwa-preset-extra-tool-specs))))
         (native (when tools
                   (cl-loop for tool in (plist-get (niwa-tool-resolve specs) :active)
                            for name = (niwa-tool-call-name tool) when (member name tools) collect name)))
         (context (if (boundp 'niwa-context-components) (default-value 'niwa-context-components) t)))
    (dolist (setting (niwa-preset--setting-specs preset))
      (when (eq (car setting) 'niwa-context-components)
        (setq context (cdr setting))))
    (format (concat "\nRegistered configuration, not permission. Preset declarations visible to this caller (including via Eval):"
                    "\nNative: %s\nRoles: %s\nContext: %s\nConfigured actions: %s\nLaunch contracts: %s")
            (if scope (niwa-preset-resource--list native) "unknown")
            (if scope (niwa-preset-resource--list roles) "unknown")
            (cond ((eq context t) (if (boundp 'niwa-system-retained-components)
                                      (niwa-preset-resource--list niwa-system-retained-components) "all"))
                  ((and (listp context) (not (keywordp (car context))) (cl-every #'symbolp context))
                   (niwa-preset-resource--list context))
                  (t "conditional"))
            (niwa-preset-resource--list
             (cl-loop for (action . target) in niwa-action-preset-alist when (eq target preset) collect action))
            (if scope (niwa-preset-resource--list
                       (cl-loop for action in '("agent-start" "delegate" "schedule")
                                when (and (member action tools)
                                          (pcase action
                                            ("delegate" (niwa-preset-resource--delegate-p caller))
                                            ("schedule" (not (plist-get caller :invocation)))
                                            (_ t)))
                                collect (concat "tools://" action)))
              "unknown"))))

(defun niwa-preset-resource-execute (data options)
  "Read or search the preset catalog in prepared DATA with OPTIONS."
  (let* ((name (cadr (plist-get data :components)))
         (operation (plist-get data :operation))
         (entries (niwa-preset-resource-entries))
         (defaults (when (eq operation 'read)
                     (concat "\n" (niwa-launch-chat-preview 'chat)
                             "\n" (niwa-launch-chat-preview 'router)))))
    (when (and (eq operation 'grep) (or (plist-get options :glob) (plist-get options :type)))
      (signal 'niwa-resource-error '("Preset summaries have no file filters; use glob for names")))
    (cond
     ((eq operation 'glob) entries)
     (name
      (unless (cl-find name entries :key #'cadr :test #'equal)
        (signal 'niwa-resource-unavailable '("Preset unavailable; Read niwa://presets/")))
      (concat (niwa-preset-resource--summary name)
              (condition-case nil (niwa-preset-resource--details (intern-soft name) data)
                (user-error "\nDeclarations unknown (unavailable dependency)"))
              defaults
              (niwa-preset-resource--team (intern-soft name))))
     (t (let ((catalog (niwa-resource--catalog-result
                        operation "niwa://presets/"
                        (cl-loop for (address key) in entries
                                 collect (list address (niwa-preset-resource--summary key)))
                        "No registered presets")))
          (if defaults (concat catalog defaults) catalog))))))

(provide 'niwa-preset-resource)
;;; niwa-preset-resource.el ends here
