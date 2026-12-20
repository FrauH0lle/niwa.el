;;; niwa-hooks.el -- Project hook execution -*- lexical-binding: t -*-

;;; Commentary:

;; Hook execution subsystem for niwa lifecycle and tool events.
;;
;; Hooks are configured as Lisp data or JSON in user / project files, skill
;; manifests, and agent definitions, plus Emacs-native abnormal hook variables
;; for package integration.
;; Command hooks receive JSON on stdin and return structured decisions
;; on stdout; Elisp hooks receive the event plist directly.

;;; Code:

(require 'niwa-report)

(require 'cl-lib)

(require 'json)
(require 'subr-x)
(require 'niwa-structs)
(require 'niwa-telemetry)
(require 'niwa-transport)
(require 'niwa-utilities)

;; `niwa-agents'
(declare-function niwa-agent-invocation-hook-rules
                  "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-p "niwa-agents" (cl-x))
(declare-function niwa-agent-invocation-path
                  "niwa-agents" (cl-x) t)

;; `niwa-execution-target'
(autoload 'niwa-execution-target-identity "niwa-execution-target")
(autoload 'niwa-execution-target-native-path "niwa-execution-target")
(autoload 'niwa-execution-target-remote-p "niwa-execution-target")
(autoload 'niwa-execution-target-same-path-domain-p "niwa-execution-target")

;; `niwa-plugin-registry'
(declare-function niwa-plugin-name "niwa-plugin-registry" (cl-x) t)
(declare-function niwa-plugin-root "niwa-plugin-registry" (cl-x) t)
(declare-function niwa-plugins-approved-hook-snapshots "niwa-plugin-registry"
                  (plugin workspace))
(declare-function niwa-plugins-enabled "niwa-plugin-registry"
                  (&optional workspace))
(declare-function niwa-plugins-plugin-data-dir "niwa-plugin-registry"
                  (plugin-name &optional workspace))
(declare-function niwa-plugins-project-hook-reviews "niwa-plugin-registry"
                  (workspace all eligible))
(declare-function niwa-plugins-approve-project-hook-reviews "niwa-plugin-registry"
                  (workspace reviews))

;; `niwa-reminders'
(declare-function niwa-reminders-queue-turn-event
                  "niwa-reminders" (buffer key body &optional commit))
(autoload 'niwa-reminders-queue-turn-event "niwa-reminders")

;; `niwa-session-diagnostics'
(declare-function niwa-session-publication-append-diagnostic
                  "niwa-session-diagnostics" (session path content))
(autoload 'niwa-session-publication-append-diagnostic
  "niwa-session-diagnostics")

;; `niwa-skills-core'
(declare-function niwa-skills-project-files
                  "niwa-skills-core" (workspace-root))

;; `niwa-session-control-fs'
(declare-function niwa-session-control-fs-call-with-locks
                  "niwa-session-control-fs" (directories function))
(autoload 'niwa-session-control-fs-call-with-locks "niwa-session-control-fs")
(declare-function niwa-skills-mark-files-dirty "niwa-skills-core" (files))
(declare-function niwa-skills--parse-frontmatter
                  "niwa-skills-core" (skill-file &optional content workspace))
(declare-function niwa-skills--normalize-hooks
                  "niwa-skills-core" (hooks &optional scope))
(declare-function niwa-skills-preparation--injections
                  "niwa-skills-preparation" (text))
(autoload 'niwa-skills-preparation--injections "niwa-skills-preparation")
(declare-function niwa-skills-preparation--script-template
                  "niwa-skills-preparation" (command skill-dir))

;; `niwa-telemetry'
(autoload 'niwa-telemetry-forwarded-audit-p "niwa-telemetry")
(autoload 'niwa-telemetry-record-audit "niwa-telemetry")

;; `niwa-tool-registry'
(declare-function niwa-tool-name "niwa-tool-registry" (cl-x) t)
(declare-function niwa-tool-category "niwa-tool-registry" (cl-x) t)

;; `niwa-turn'
(declare-function niwa-current-turn "niwa-turn" (session))
(declare-function niwa-request-push-canceller
                  "niwa-turn" (request canceller))
(autoload 'niwa-current-turn "niwa-turn")
(autoload 'niwa-request-push-canceller "niwa-turn")

;; `niwa-view-stream'
(declare-function niwa-view-stream-lease-progress
                  "niwa-view-stream" (view))
(declare-function niwa-view-stream-claim-leased-progress
                  "niwa-view-stream" (view lease status owner))
(declare-function niwa-view-stream-release-progress
                  "niwa-view-stream" (view token))
(autoload 'niwa-view-stream-lease-progress "niwa-view-stream")
(autoload 'niwa-view-stream-claim-leased-progress "niwa-view-stream")
(autoload 'niwa-view-stream-release-progress "niwa-view-stream")

;; `niwa-workspace'
(declare-function niwa-workspace-state-dir
                  "niwa-workspace" (workspace))
(declare-function niwa-workspace-current "niwa-workspace" ())
(autoload 'niwa-workspace-state-dir "niwa-workspace")
(autoload 'niwa-workspace-current "niwa-workspace")

(defvar gptel-model)
(defvar read-eval)


;;
;;; Customization

(defcustom niwa-hook-rules nil
  "User-level declarative hook rules.

Rules use the same shape as `hooks.el' files:

  ((PreToolUse
    ((:matcher \"bash\"
      :hooks ((:type command :command \"./hook.sh\"))))))

This defcustom is trusted user configuration and is always loaded."
  :type 'sexp
  :group 'niwa)

(defcustom niwa-hooks-command-timeout 30
  "Default timeout in seconds for command hooks."
  :type 'number
  :group 'niwa)

(defcustom niwa-hooks-command-timeout-max 120
  "Maximum timeout in seconds for command hooks.

Per-hook `:timeout' values are clamped to this value.  Set to nil to
disable the cap."
  :type '(choice (number :tag "Seconds")
                 (const :tag "No cap" nil))
  :group 'niwa)

(defcustom niwa-hooks-command-output-max-chars (* 64 1024)
  "Maximum stdout or stderr characters retained from one command hook."
  :type '(choice (integer :tag "Characters")
                 (const :tag "No cap" nil))
  :group 'niwa)

(defcustom niwa-hooks-require-project-trust t
  "When non-nil, require trust for project hooks and skill injections.

Project hook configs and skill manifests are trusted by file hash via
`niwa-hooks-trust-project'.  User hooks are always trusted.
Project prompt overrides always require explicit review."
  :type 'boolean
  :group 'niwa)

(defcustom niwa-hooks-log-limit 200
  "Maximum number of hook log entries kept on a session.
Nil keeps all entries."
  :type '(choice (integer :tag "Entries")
                 (const :tag "Unlimited" nil))
  :group 'niwa)

(defvar-local niwa-hooks-context-frozen-p nil
  "Non-nil when this buffer's session hook rules are the complete rule set.")

(defcustom niwa-hooks-persist-log t
  "When non-nil, append hook log entries to persisted session directories."
  :type 'boolean
  :group 'niwa)

(defcustom niwa-hooks-slow-threshold 1.5
  "Seconds before a running hook event is surfaced to the user.
Nil disables slow-hook surfacing."
  :type '(choice (number :tag "Seconds")
                 (const :tag "Disabled" nil))
  :group 'niwa)


;;
;;; Emacs API hooks

(defvar niwa-session-start-hook nil
  "Normal hook run after a niwa session starts.
Runs in the chat data buffer.")

(defvar niwa-session-end-hook nil
  "Normal hook run when a niwa session ends.
Runs in the chat data buffer, with `niwa-session-end-reason' saying
why.")

(defvar niwa-session-end-reason nil
  "Why the session is ending, while `niwa-session-end-hook' runs.
\"kill-buffer\" when its data buffer is killed, \"exit\" when Emacs
exits.  The same value is the `SessionEnd' event's `:reason'.")

(defvar niwa-user-prompt-submit-functions nil
  "Abnormal hook functions run before a user prompt is sent.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-user-prompt-expansion-functions nil
  "Abnormal hook functions run after a user slash prompt expands.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-pre-tool-use-functions nil
  "Abnormal hook functions run before a tool executes.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-permission-denied-functions nil
  "Abnormal hook functions run after a permission denial.
Each function receives one event plist and may return a hook decision
plist.  Denial hooks are observational; they cannot undo the denial.")

(defvar niwa-post-tool-use-functions nil
  "Abnormal hook functions run after a tool produces its final result.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-pre-compact-functions nil
  "Abnormal hook functions run before conversation compaction.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-post-compact-functions nil
  "Abnormal hook functions run after conversation compaction.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-subagent-start-functions nil
  "Abnormal hook functions run before a sub-agent starts.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-subagent-stop-functions nil
  "Abnormal hook functions run after a sub-agent reaches terminal state.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-stop-functions nil
  "Abnormal hook functions run after a top-level turn completes.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-stop-failure-functions nil
  "Abnormal hook functions run after a top-level turn fails.
Each function receives one event plist and may return a hook decision
plist.")

(defvar niwa-hooks--context-handler-table
  (make-hash-table :test #'eq :weakness 'key)
  "Internal handler attribution keyed by final hook decisions.")


;;
;;; Constants

(defconst niwa-hooks--events
  '(SessionStart UserPromptSubmit UserPromptExpansion
                 PreToolUse PermissionDenied
                 PostToolUse PostToolUseFailure PreCompact PostCompact
                 SubagentStart SubagentStop Stop StopFailure SessionEnd)
  "Known hook event names.")

(defconst niwa-hooks-tool-events
  '(PreToolUse PermissionDenied
               PostToolUse PostToolUseFailure)
  "Hook events fired by the tool pipeline for a single tool call.")

(defconst niwa-hooks--function-hook-alist
  '((UserPromptSubmit . niwa-user-prompt-submit-functions)
    (UserPromptExpansion . niwa-user-prompt-expansion-functions)
    (PreToolUse . niwa-pre-tool-use-functions)
    (PermissionDenied . niwa-permission-denied-functions)
    (PostToolUse . niwa-post-tool-use-functions)
    (PostToolUseFailure . niwa-post-tool-use-functions)
    (PreCompact . niwa-pre-compact-functions)
    (PostCompact . niwa-post-compact-functions)
    (SubagentStart . niwa-subagent-start-functions)
    (SubagentStop . niwa-subagent-stop-functions)
    (Stop . niwa-stop-functions)
    (StopFailure . niwa-stop-failure-functions))
  "Mapping from hook event names to Emacs abnormal hook variables.")


;;
;;; Utility helpers

(defun niwa-hooks--event-symbol (event)
  "Return canonical symbol for EVENT, or nil when unknown."
  (let ((sym (cond
              ((symbolp event) event)
              ((stringp event) (intern event))
              (t nil))))
    (and (memq sym niwa-hooks--events) sym)))

(defun niwa-hooks--scope-event (event scope)
  "Return EVENT adjusted for hook declaration SCOPE."
  (if (and (memq scope '(agent skill-fork))
           (eq event 'Stop))
      'SubagentStop
    event))

(defun niwa-hooks--alist-get-string (key alist)
  "Return string KEY's value in ALIST using `equal'."
  (or (cdr (assoc key alist))
      (cdr (assq (intern key) alist))))

(defun niwa-hooks--truthy-p (value)
  "Return non-nil when VALUE is logically true for hook config."
  (and value (not (eq value :json-false))))

(defun niwa-hooks--keyword-for-json-key (key)
  "Convert JSON object KEY to a Lisp keyword."
  (let ((key (if (symbolp key) (symbol-name key) key))
        (case-fold-search nil))
    (intern (concat ":"
                    (downcase
                     (replace-regexp-in-string
                      "\\([a-z0-9]\\)\\([A-Z]\\)" "\\1-\\2"
                      (replace-regexp-in-string "_" "-" key)))))))

(defun niwa-hooks--json-value-to-lisp-with-keys (value key-fn)
  "Convert parsed JSON VALUE into Lisp hook data using KEY-FN for object keys."
  (cond
   ((vectorp value)
    (mapcar (lambda (item)
              (niwa-hooks--json-value-to-lisp-with-keys item key-fn))
            (append value nil)))
   ((and (listp value)
         (consp (car-safe value))
         (or (stringp (caar value))
             (symbolp (caar value))))
    (let (plist)
      (dolist (entry value plist)
        (setq plist
              (plist-put plist
                         (funcall key-fn (car entry))
                         (niwa-hooks--json-value-to-lisp-with-keys
                          (cdr entry) key-fn))))))
   ((listp value)
    (mapcar (lambda (item)
              (niwa-hooks--json-value-to-lisp-with-keys item key-fn))
            value))
   ((eq value :json-false) nil)
   (t value)))

(defun niwa-hooks--json-value-to-lisp (value)
  "Convert parsed JSON VALUE into Lisp hook data."
  (niwa-hooks--json-value-to-lisp-with-keys
   value #'niwa-hooks--keyword-for-json-key))

(defun niwa-hooks--json-tool-input-to-lisp (value)
  "Convert JSON tool input VALUE while preserving arg-key underscores."
  (niwa-hooks--json-value-to-lisp-with-keys
   value
   (lambda (key)
     (intern (concat ":" (if (symbolp key) (symbol-name key) key))))))

(defun niwa-hooks--coerce-symbol (value)
  "Coerce VALUE to a symbol when possible."
  (cond
   ((symbolp value) value)
   ((stringp value) (intern value))
   (t value)))

(defun niwa-hooks--normalize-permission-decision (value)
  "Normalize VALUE to `allow', `ask', `deny', or nil."
  (let ((sym (niwa-hooks--coerce-symbol value)))
    (and (memq sym '(allow ask deny)) sym)))

(defun niwa-hooks--permission-priority (decision)
  "Return merge priority for permission DECISION."
  (pcase decision
    ('deny 3)
    ('ask 2)
    ('allow 1)
    (_ 0)))

(defun niwa-hooks--command-timeout (handler)
  "Return effective timeout for command HANDLER."
  (let ((timeout (plist-get handler :timeout)))
    (unless (numberp timeout)
      (setq timeout niwa-hooks-command-timeout))
    (when (numberp timeout)
      (if niwa-hooks-command-timeout-max
          (max 1 (min timeout niwa-hooks-command-timeout-max))
        (max 1 timeout)))))

(defun niwa-hooks--plist-put-append (plist key values)
  "Append VALUES to list at KEY in PLIST."
  (plist-put plist key (append (plist-get plist key) values)))


;;
;;; Normalization

(defun niwa-hooks--normalize-handler (handler)
  "Normalize one hook HANDLER plist.
Returns a plist or nil when HANDLER is invalid."
  (when (and (listp handler) (keywordp (car-safe handler)))
    (let* ((type (niwa-hooks--coerce-symbol (plist-get handler :type)))
           (normalized (copy-sequence handler)))
      (setq normalized (plist-put normalized :type type))
      (when (plist-member normalized :fail-closed)
        (setq normalized
              (plist-put normalized :fail-closed
                         (niwa-hooks--truthy-p
                          (plist-get normalized :fail-closed)))))
      (pcase type
        ('command
         (and (stringp (plist-get normalized :command)) normalized))
        ('elisp
         (let ((fn (plist-get normalized :function)))
           (cond
            ((symbolp fn) normalized)
            ((stringp fn) (plist-put normalized :function (intern fn)))
            (t nil))))
        (_ nil)))))

(defvar niwa-hooks--normalizing-source nil
  "Source description for the rules being normalized, when known.
Bound around normalization so an unusable matcher can be reported with
the file or layer that configured it.")

(defvar niwa-hooks--normalizing-scope 'global
  "Explicit diagnostic scope bound while normalizing a hook source.")

(defun niwa-hooks--usable-matcher-p (matcher event)
  "Return non-nil when MATCHER can be matched, reporting it for EVENT if not.
Only a regexp matcher can fail; symbols are compared literally, and every
string in the exact-name grammar is also a valid regexp.  The live
defcustom and programmatic layers are re-normalized on every lifecycle
event, so each unusable matcher is warned once per source and demoted
to a *Messages* line after that."
  (or (not (stringp matcher))
      (condition-case err
          (progn (string-match-p matcher "") t)
        (invalid-regexp
         (niwa--warn-once
          niwa-hooks--normalizing-scope
          (list 'hooks-bad-matcher
                niwa-hooks--normalizing-source event matcher)
          "Ignoring %s hook group%s: matcher %S is not a valid regexp: %s"
          event
          (if niwa-hooks--normalizing-source
              (format " from %s" niwa-hooks--normalizing-source)
            "")
          matcher (error-message-string err))
         nil))))

(defun niwa-hooks--normalize-group (group event)
  "Normalize one matcher GROUP plist.
EVENT names the lifecycle event the group was configured under, so an
unusable matcher can be reported where a reader can find it."
  (when (and (listp group) (keywordp (car-safe group)))
    (let* ((matcher (plist-get group :matcher))
           (matcher (if (or (null matcher)
                            (and (stringp matcher)
                                 (string-empty-p matcher)))
                        "*"
                      matcher))
           (hooks (plist-get group :hooks))
           (hooks-list (if (and (listp hooks)
                                (or (null hooks)
                                    (listp (car-safe hooks))))
                           hooks
                         (and hooks (list hooks))))
           (normalized-hooks
            (delq nil (mapcar #'niwa-hooks--normalize-handler
                              hooks-list))))
      (when (and normalized-hooks
                 (niwa-hooks--usable-matcher-p matcher event))
        (list :matcher matcher
              :hooks normalized-hooks)))))

(defun niwa-hooks-normalize-rules (rules &optional scope)
  "Normalize hook RULES into canonical event alist form.
SCOPE may be `agent' or `skill-fork', where local `Stop' hooks are
treated as `SubagentStop'."
  (let (normalized)
    (when (listp rules)
      (dolist (entry rules)
        (when (and (consp entry)
                   (niwa-hooks--event-symbol (car entry)))
          (let* ((event (niwa-hooks--scope-event
                         (niwa-hooks--event-symbol (car entry))
                         scope))
                 (groups (cdr entry))
                 (groups (if (and (= (length groups) 1)
                                  (listp (car groups))
                                  (not (keywordp (caar groups))))
                             (car groups)
                           groups))
                 (normalized-groups
                  (and (listp groups)
                       (delq nil
                             (mapcar (lambda (group)
                                       (niwa-hooks--normalize-group
                                        group event))
                                     groups)))))
            (when normalized-groups
              (push (cons event normalized-groups) normalized))))))
    (nreverse normalized)))

(defun niwa-hooks--json-rules-to-lisp (json)
  "Convert parsed JSON hook config JSON to Lisp rule shape."
  (let ((root (or (niwa-hooks--alist-get-string "hooks" json) json))
        rules)
    (dolist (event-entry root (nreverse rules))
      (let ((event (car event-entry))
            (groups (cdr event-entry))
            lisp-groups)
        (when (vectorp groups)
          (setq groups (append groups nil)))
        (dolist (group groups)
          (push (niwa-hooks--json-value-to-lisp group) lisp-groups))
        (push (cons event (nreverse lisp-groups)) rules)))))


;;
;;; Config file loading and trust

(defun niwa-hooks--read-lisp-file (file &optional content)
  "Read hook rules from Lisp FILE or snapshotted CONTENT."
  (when (or content (file-readable-p file))
    (with-temp-buffer
      (if content
          (insert content)
        (insert-file-contents file))
      (goto-char (point-min))
      (let ((read-eval nil))
        (read (current-buffer))))))

(defun niwa-hooks--read-json-file (file &optional content)
  "Read hook rules from JSON FILE or snapshotted CONTENT."
  (when (or content (file-readable-p file))
    (with-temp-buffer
      (if content
          (insert content)
        (insert-file-contents file))
      (goto-char (point-min))
      (niwa-hooks--json-rules-to-lisp
       (json-parse-buffer
        :object-type 'alist
        :array-type 'array
        :null-object nil
        :false-object :json-false)))))

(defun niwa-hooks-read-config-file (file &optional content scope)
  "Read hook config FILE or snapshotted CONTENT for diagnostic SCOPE.
Without SCOPE the source is user-wide configuration."
  (condition-case err
      (let ((niwa-hooks--normalizing-source file)
            (niwa-hooks--normalizing-scope (or scope 'global)))
        (pcase (file-name-extension file)
          ("el" (niwa-hooks-normalize-rules
                 (niwa-hooks--read-lisp-file file content)))
          ("json" (niwa-hooks-normalize-rules
                   (niwa-hooks--read-json-file file content)))
          (_ nil)))
    (error
     (niwa--warn-once
      (or scope 'global)
      (list 'hooks-config-unreadable file)
      "Could not read hook config %s: %s"
      file (error-message-string err))
     nil)))

(defun niwa-hooks--config-files-in-dir (dir)
  "Return existing hook config files in DIR in deterministic order."
  (let ((el (file-name-concat dir "hooks.el"))
        (json (file-name-concat dir "hooks.json"))
        files)
    (when (file-exists-p el) (push el files))
    (when (file-exists-p json) (push json files))
    (nreverse files)))

(defun niwa-hooks--trust-file ()
  "Return the user hook trust database path."
  (file-name-concat niwa-user-dir "trusted-hooks.eld"))

(defun niwa-hooks--single-file-id (file)
  "Return FILE's identity, nil if absent, or signal on links and special files."
  (let ((attrs (file-attributes file)))
    (cond
     ((and attrs (not (file-attribute-type attrs))
           (equal 1 (file-attribute-link-number attrs)) (file-regular-p file))
      (file-attribute-file-identifier attrs))
     ((or attrs (file-symlink-p file) (file-exists-p file))
      (signal 'file-error (list "Expected an unlinked regular file" file))))))

(defun niwa-hooks--read-trust-db (&optional strict)
  "Read the project trust database, granting nothing on failure.
With STRICT, signal read failures so a writer cannot replace unknown data."
  (let ((file (niwa-hooks--trust-file)))
    (condition-case err
        (with-temp-buffer
          (let ((id (niwa-hooks--single-file-id file)))
            (insert-file-contents file)
            (unless (and id (equal id (niwa-hooks--single-file-id file)))
              (error "Project trust store changed during read")))
          (let* ((read-eval nil)
                 (records (read (current-buffer))))
            (skip-chars-forward " \t\r\n")
            (unless (and (eobp) (proper-list-p records)
                         (cl-every (lambda (r) (and (proper-list-p r) (keywordp (car r)))) records))
              (error "Invalid project trust records"))
            records))
      (error
       (unless (and (eq (car err) 'file-missing) (not (file-symlink-p file)))
         (niwa--warn-once 'global (list 'trust-unreadable file)
                          "Cannot read %s; repair it to use project trust: %s"
                          file (error-message-string err))
         (when strict (signal (car err) (cdr err))))))))

(defun niwa-hooks--write-trust-db (db)
  "Write trusted hook hash database DB atomically."
  (let ((file (niwa-hooks--trust-file))
        (print-length nil)
        (print-level nil)
        (print-quoted t))
    (niwa-hooks--single-file-id file)
    (niwa--write-file-atomically file (prin1-to-string db) nil nil
                                 (unless (file-remote-p file) #'niwa-hooks--single-file-id))))

(defun niwa-hooks--update-trust-db (update)
  "Write UPDATE applied to the trust database's current contents.
The read, UPDATE and replacement run under the lock on the database's
directory, which every trust writer holds, so a concurrent client's
change is either seen by UPDATE or waits for this write."
  (niwa-session-control-fs-call-with-locks
   (list (directory-file-name
          (file-name-directory (niwa-hooks--trust-file))))
   (lambda (_lock)
     (niwa-hooks--write-trust-db (funcall update (niwa-hooks--read-trust-db t))))))

(defun niwa-hooks--config-snapshot (file)
  "Return FILE's path, SHA256 hash, and decoded content from one read."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (let ((hash (secure-hash 'sha256 (current-buffer))))
      (set-buffer-multibyte t)
      (decode-coding-inserted-region (point-min) (point-max) file)
      (list :path (expand-file-name file)
            :hash hash
            :content (buffer-string)))))

(defun niwa-hooks--workspace-id (workspace)
  "Return stable trust id for WORKSPACE."
  (when workspace
    (format "%S:%s"
            (niwa-workspace-type workspace)
            (niwa-workspace-id workspace))))

(defun niwa-hooks--project-snapshot-trusted-p (workspace snapshot)
  "Return non-nil when project hook SNAPSHOT is trusted for WORKSPACE.
When trust is required, the value is the trust key plist of the
approving record: `:workspace-id', `:path', and `:hash'."
  (or (not niwa-hooks-require-project-trust)
      (let ((workspace-id (niwa-hooks--workspace-id workspace))
            (path (plist-get snapshot :path))
            (hash (plist-get snapshot :hash)))
        (when (niwa-hooks--trust-entry workspace-id path hash)
          (list :workspace-id workspace-id :path path :hash hash)))))

(defun niwa-hooks--trust-entry (workspace-id path hash)
  "Return the trust record for WORKSPACE-ID, config PATH, and HASH."
  (cl-find-if (lambda (entry)
                (and (listp entry)
                     (keywordp (car-safe entry))
                     (equal (plist-get entry :workspace-id) workspace-id)
                     (equal (plist-get entry :path) path)
                     (equal (plist-get entry :hash) hash)))
              (niwa-hooks--read-trust-db)))

(defun niwa-hooks-project-file-snapshot (workspace file)
  "Return FILE's one-read trust snapshot for WORKSPACE.
The returned plist includes `:path', `:hash', `:content', and
`:trusted-p', the trust key from `niwa-hooks--project-snapshot-trusted-p'."
  (let ((snapshot (niwa-hooks--config-snapshot file)))
    (plist-put snapshot :trusted-p
               (niwa-hooks--project-snapshot-trusted-p
                workspace snapshot))))

(defun niwa-hooks--file-sha256 (file)
  "Return FILE's SHA256 hex digest, or nil when FILE cannot be read.
A remote target computes the digest itself, so the bytes are not
transferred; without a working `sha256sum' there, FILE is read."
  (or (and (file-remote-p file)
           (with-temp-buffer
             (let ((default-directory (file-name-directory file)))
               (and (eql 0 (ignore-errors
                             (process-file "sha256sum" nil t nil "--"
                                           (file-local-name file))))
                    (progn (goto-char (point-min))
                           (looking-at "[0-9a-f]\\{64\\}"))
                    (match-string 0)))))
      (condition-case nil
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (secure-hash 'sha256 (current-buffer)))
        (file-error nil))))

(defun niwa-hooks--dotdot-after-symlink-p (word root)
  "Return non-nil when WORD has a `..' after a symlink, seen from ROOT.
The shell resolves such a `..' physically, `expand-file-name' lexically.
An absolute WORD starts at the root of ROOT's filesystem, remote or not."
  (let ((components (split-string word "/" t)))
    (when (member ".." components)
      (let ((dir (if (string-prefix-p "/" word)
                     (concat (file-remote-p root) "/")
                   root))
            seen-link)
        (cl-loop for component in components
                 thereis (and (equal component "..") seen-link)
                 do (pcase component
                      (".." (setq dir (or (file-name-parent-directory dir)
                                          dir)))
                      ("." nil)
                      (_ (setq dir (file-name-concat dir component))
                         (when (file-symlink-p dir)
                           (setq seen-link t)))))))))

(defconst niwa-hooks--plugin-root-variable
  "\\(?:CLAUDE_\\|NIWA_\\)?PLUGIN_ROOT"
  "Environment variable names for the plugin root.")

(defconst niwa-hooks--dynamic-path-syntax
  (regexp-opt '("$" "`" "\\" "\"" "'" "*" "?" "[" "{" "~"))
  "Shell syntax that is not literal in an unquoted path word.")

(defun niwa-hooks--script-words (command plugin)
  "Find (WORD START END) script candidates in COMMAND.
An embedded reference has no span to rewrite.  A fourth element marks
recognized PLUGIN root joins whose path is already independent of cwd."
  ;; shortcut: literal shell words and recognized root joins, not a shell
  ;; parser; upgrade if hooks need dynamic shell or language expressions.
  (let ((token "\\(?:'[^']*'\\|\"\\(?:[^\"\\\\]\\|\\\\.\\)*\"\\|[^[:space:];&|<>()'\"]+\\)+")
        (pos 0) words)
    (while (string-match token command pos)
      (let* ((start (match-beginning 0))
             (end (match-end 0))
             (raw (match-string 0 command))
             (single (string-match-p "\\`'[^']*'\\'" raw))
             (double (string-match-p "\\`\"[^\"]*\"\\'" raw))
             (word (if (or single double) (substring raw 1 -1) raw)))
        (when (string-search "/" word)
          (push (list word start end (cond (single 'single) (double 'double) (t 'bare))) words))
        (when (or single double)
          (let ((inner 0)
                (quoted (if double "'\\([^']*/[^']*\\)'" "\"\\([^\"]*/[^\"]*\\)\"")))
            (while (string-match quoted word inner)
              (let ((path (match-string 1 word)))
                (setq inner (match-end 0))
                (push (list path nil nil
                            (and plugin
                                 (string-match-p
                                  (concat "\\.join(process\\.env\\." niwa-hooks--plugin-root-variable
                                          "\\(?:\\.split(String\\.fromCharCode(92))\\.join('/')\\)?"
                                          ",[ \t]*" (if double "'" "\"") (regexp-quote path)
                                          (if double "')" "\")"))
                                  word)))
                      words)))))
        (setq pos end)))
    (nreverse words)))

(defun niwa-hooks--script-references (command root trusted plugin &optional cwd)
  "Return (PAIR ALIAS START END) references for COMMAND under ROOT.
PAIR holds the physical path and digest, or the path and refusal reason.
ALIAS recognizes a missing reference from TRUSTED on later runs.  For
PLUGIN expand its root variables.  CWD is checked only to refuse a
relative reference found there but missing from the owner's ROOT."
  (when (stringp command)
    (let* ((root (file-name-as-directory (expand-file-name root)))
           (physical-root (file-name-as-directory (file-truename root)))
           (plugin-prefix (concat "\\`\\$\\(?:{" niwa-hooks--plugin-root-variable "}\\|"
                                  niwa-hooks--plugin-root-variable "\\)/")))
      (cl-loop for (literal start end syntax) in (niwa-hooks--script-words command plugin)
               for prefix = (and plugin start (not (eq syntax 'single))
                                 (string-match plugin-prefix literal) (match-end 0))
               for tail = (substring literal (or prefix 0))
               for word = (if prefix (concat (file-local-name root) tail) literal)
               for absolute = (string-prefix-p "/" word)
               for lexical = (expand-file-name (if absolute (concat (file-remote-p root) word) word) root)
               for alias = (file-relative-name lexical root)
               when (and (string-prefix-p root lexical)
                         (pcase syntax
                           ('bare (not (string-match-p niwa-hooks--dynamic-path-syntax tail)))
                           ('double (not (string-match-p "[$`\\\\]" tail)))
                           (_ t)))
               nconc (cond
                      ((niwa-hooks--dotdot-after-symlink-p word root)
                       (list (list (cons lexical 'ambiguous) alias start end)))
                      (t
                       (let* ((file (file-truename lexical))
                              (regular (file-regular-p file))
                              (inside (string-prefix-p physical-root file))
                              (digest (and regular inside (niwa-hooks--file-sha256 file)))
                              (fallback (and cwd (not absolute) (not regular)
                                             (not (equal (file-name-as-directory cwd) root))
                                             (file-regular-p (expand-file-name word cwd)))))
                         (when (or regular (assoc lexical trusted) (assoc file trusted)
                                   (assoc alias trusted) (file-symlink-p lexical) fallback)
                           (list (list (cons (if digest file lexical)
                                             (cond (fallback 'owner-root)
                                                   ((not inside) 'outside)
                                                   ((not digest) 'unavailable)
                                                   ((and cwd (not (or start absolute syntax))) 'embedded)
                                                   (t digest)))
                                       alias start end))))))))))

(defun niwa-hooks--command-script-hashes (command root &optional trusted record plugin)
  "Return the (PATH . DIGEST) pairs for scripts COMMAND names under ROOT.
TRUSTED recognizes previously approved paths that have gone missing.
With RECORD, include relative aliases; PLUGIN enables plugin root variables."
  (delete-dups (cl-loop for (pair alias) in (niwa-hooks--script-references command root trusted plugin)
                        when (and record (stringp (cdr pair))) collect (cons alias (cdr pair))
                        collect pair)))

(defun niwa-hooks-plugin-script-hashes (command root &optional trusted record)
  "Return `niwa-hooks--command-script-hashes' for plugin COMMAND at ROOT.
The plugin root variables in COMMAND name ROOT, and relative words are
read against ROOT, where a plugin keeps its scripts.  TRUSTED and RECORD
are as for `niwa-hooks--command-script-hashes'."
  (niwa-hooks--command-script-hashes command root trusted record t))

(defun niwa-hooks-rules-script-hashes (rules root &optional plugin)
  "Return the readable (FILE . DIGEST) scripts RULES' commands name.
ROOT is the workspace root, or the plugin root when PLUGIN is non-nil.
This is what trust or consent records for the commands."
  (let (scripts)
    (dolist (entry rules scripts)
      (dolist (group (cdr-safe entry))
        (dolist (handler (plist-get group :hooks))
          (dolist (script (funcall (if plugin
                                       #'niwa-hooks-plugin-script-hashes
                                     #'niwa-hooks--command-script-hashes)
                                   (plist-get handler :command) root nil t))
            ;; Refused references stay unrecorded, so launch refuses them.
            (when (stringp (cdr script))
              (cl-pushnew script scripts :test #'equal))))))))

(defun niwa-hooks-prepare-command (handler event-plist &optional directory protect-path)
  "Return HANDLER's command with reviewed script words bound to absolute paths.
On refusal return (FILE . REASON).
Its scripts must match those its approval recorded: for a project
handler, the trust record that admitted its config, named by its
`:trust-key'; for a plugin handler, its plugin's hook consent, carried
as `:consented-scripts'.  EVENT-PLIST supplies the workspace root a
project command is reviewed from.  DIRECTORY is the unchanged launch cwd.
PROTECT-PATH, when supplied, annotates each quoted path before insertion.
A failed check is a refusal."
  (let ((plugin (eq (plist-get handler :source) 'plugin))
        (command (plist-get handler :command)))
    (if (not (or plugin (and niwa-hooks-require-project-trust
                             (eq (plist-get handler :source) 'project-file))))
        command
      (condition-case err
          (let* ((key (plist-get handler :trust-key))
                 (trusted
                  (cond
                   (plugin (plist-get handler :consented-scripts))
                   ((consp key)
                    (plist-get (niwa-hooks--trust-entry
                                (plist-get key :workspace-id)
                                (plist-get key :path)
                                (plist-get key :hash))
                               :scripts))))
                 (root (or (and plugin (plist-get handler :plugin-root))
                           (plist-get event-plist :workspace-root)
                           (plist-get event-plist :cwd) default-directory))
                 (refs (niwa-hooks--script-references command root trusted plugin (or directory root)))
                 (script (car (cl-find-if-not (lambda (ref) (member (car ref) trusted)) refs))))
            (if script
              (cons (car script)
                    (pcase (cdr script)
                      ('ambiguous "`..' after a symlink")
                      ('outside (if plugin "outside the plugin"
                                  "outside the workspace"))
                      ('unavailable "not a readable file")
                      ('owner-root "not under its owner's root")
                      ('embedded "use a literal shell path or an explicit root join")
                      (_ (if plugin "changed since consent"
                           "changed since trust"))))
              (dolist (ref (reverse refs) command)
                (pcase-let ((`((,file . ,_) ,_ ,start ,end) ref))
                  (when start
                    (setq command (concat (substring command 0 start)
                                          (funcall (or protect-path #'identity)
                                                   (shell-quote-argument (file-local-name file) t))
                                          (substring command end))))))))
        (error (cons command (error-message-string err)))))))

(defun niwa-hooks--project-config-candidates (workspace)
  "Return existing project hook files for WORKSPACE in load order."
  (when workspace
    (let (files)
      (dolist (dir (list (file-name-concat
                          (niwa-workspace-root workspace) ".agents/")
                         (niwa-workspace-state-dir workspace))
                    (nreverse files))
        (dolist (file (niwa-hooks--config-files-in-dir dir))
          (push file files))))))

(defun niwa-hooks--project-config-snapshots (workspace)
  "Return trusted project hook snapshots for WORKSPACE."
  (when workspace
    (let (snapshots)
      (dolist (file (niwa-hooks--project-config-candidates workspace)
                    (nreverse snapshots))
        (let* ((snapshot (and (file-readable-p file)
                              (niwa-hooks--config-snapshot file)))
               (trusted (and snapshot
                             (niwa-hooks--project-snapshot-trusted-p
                              workspace snapshot))))
          (if trusted
              (push (plist-put snapshot :trusted-p trusted) snapshots)
            (niwa--warn-once
             (niwa-diagnostic-scope workspace)
             (list 'hooks-config-untrusted file)
             "Project hook config %s is not trusted; ignoring" file)))))))

(defun niwa-hooks--user-config-files ()
  "Return user hook config files."
  (append (niwa-hooks--config-files-in-dir
           (expand-file-name "~/.agents/"))
          (niwa-hooks--config-files-in-dir niwa-user-dir)))

(defun niwa-hooks--append-rule-layer (rules layer)
  "Append normalized hook rule LAYER to RULES."
  (append rules (niwa-hooks-normalize-rules layer)))

(defun niwa-hooks--annotate-handlers (rules properties)
  "Return a copy of RULES with PROPERTIES applied to every handler.
Copy rule containers and handler plists; retain their nested values."
  (mapcar
   (lambda (entry)
     (cons
      (car entry)
      (mapcar
       (lambda (group)
         (let ((copy (copy-sequence group)))
           (when-let* ((hooks (plist-get copy :hooks)))
             (setq copy
                   (plist-put
                    copy :hooks
                    (mapcar
                     (lambda (handler)
                       (let ((handler (copy-sequence handler))
                             (properties properties))
                         (while properties
                           (setq handler (plist-put handler
                                                    (pop properties)
                                                    (pop properties))))
                         handler))
                     hooks))))
           copy))
       (cdr entry))))
   rules))

(defun niwa-hooks-annotate-rules-source
    (rules source &optional source-file source-root trust-key)
  "Annotate RULES with SOURCE, SOURCE-FILE, and SOURCE-ROOT provenance.
TRUST-KEY, a plist from `niwa-hooks--project-snapshot-trusted-p', names
the trust record whose script hashes bind project commands."
  (niwa-hooks--annotate-handlers
   rules (append (list :source source)
                 (when source-file (list :source-file source-file))
                 (when source-root (list :source-root source-root))
                 (when (consp trust-key) (list :trust-key trust-key)))))

(defun niwa-hooks--annotate-plugin-rules (rules plugin workspace &optional scripts)
  "Return RULES with every handler annotated for PLUGIN execution.
WORKSPACE owns the runtime data; SCRIPTS were approved for this hook file."
  (niwa-hooks--annotate-handlers
   rules (list :source 'plugin
               :plugin-name (niwa-plugin-name plugin)
               :plugin-root (niwa-plugin-root plugin)
               :plugin-data (niwa-plugins-plugin-data-dir
                             (niwa-plugin-name plugin) workspace)
               :consented-scripts scripts)))

(defun niwa-hooks--plugin-config-rules (&optional workspace)
  "Return normalized hook rules from plugins with enabled hooks in WORKSPACE."
  (when (require 'niwa-plugin-registry nil t)
    (cl-loop for plugin in (niwa-plugins-enabled workspace)
             append (cl-loop for snapshot in (niwa-plugins-approved-hook-snapshots plugin workspace)
                             for file = (plist-get snapshot :path)
                             append (niwa-hooks--annotate-plugin-rules
                                     (niwa-hooks-annotate-rules-source
                                      (niwa-hooks-read-config-file file (plist-get snapshot :content)
                                                                   (niwa-diagnostic-scope workspace))
                                      'plugin file (niwa-plugin-root plugin))
                                     plugin workspace (plist-get snapshot :scripts))))))

(defvar niwa-hooks--config-rules-cache (make-hash-table :test #'equal)
  "Configured hook rules memoized per workspace root and user directory.

Resolving the user, plugin, and project layers re-reads and re-hashes
every config file, which on a remote workspace is several target round
trips -- and hook events fire many times per turn.  The answer is
remembered for the process, so edits to hook files need
`niwa-hooks-reload' (or trusting the project, which re-reads anyway)
to be picked up; the same bargain the workspace ignore-file memo makes.")

(defun niwa-hooks--config-rules (workspace)
  "Return the configured user, plugin, and project rules for WORKSPACE.

Memoized in `niwa-hooks--config-rules-cache'; the returned list is a
fresh copy, so a caller appending dynamic layers cannot corrupt the
memo."
  ;; Trust is per workspace identity, which several may share a root with.
  (let* ((key (niwa-hooks--config-cache-key workspace))
         (cached (gethash key niwa-hooks--config-rules-cache 'missing)))
    (copy-tree
     (if (not (eq cached 'missing))
         cached
       (let (rules)
         (dolist (file (niwa-hooks--user-config-files))
           (setq rules
                 (append rules
                         (niwa-hooks-annotate-rules-source
                          (niwa-hooks-read-config-file file)
                          'user-file file (file-name-directory file)))))
         (setq rules
               (append rules
                       (niwa-hooks--plugin-config-rules workspace)))
         (dolist (snapshot
                  (niwa-hooks--project-config-snapshots workspace))
           (let ((file (plist-get snapshot :path)))
             (setq rules
                   (append rules
                           (niwa-hooks-annotate-rules-source
                            (niwa-hooks-read-config-file
                             file (plist-get snapshot :content) (niwa-diagnostic-scope workspace))
                            'project-file file
                            (file-name-as-directory
                             (niwa-workspace-root workspace))
                            (plist-get snapshot :trusted-p))))))
         (puthash key rules niwa-hooks--config-rules-cache))))))

(defun niwa-hooks--config-cache-key (workspace)
  "Return the hook config cache key for WORKSPACE."
  (list (and workspace (niwa-workspace-root workspace))
        (niwa-hooks--workspace-id workspace) niwa-user-dir))

(defun niwa-hooks-invalidate-config ()
  "Forget every memoized hook configuration so the next event re-reads it."
  (clrhash niwa-hooks--config-rules-cache)
  ;; This command invalidates configuration for every workspace, unlike
  ;; recovery of one workspace's failure.
  (let (scopes)
    (maphash (lambda (key _) (cl-pushnew (car key) scopes :test #'equal))
             niwa--warn-once-table)
    (dolist (scope scopes) (niwa--warn-once-reset-site scope 'hooks-bad-matcher))))

;;;###autoload
(defun niwa-hooks-reload ()
  "Re-read hook configuration on the next event and say so."
  (interactive)
  (niwa-hooks-invalidate-config)
  (message "niwa: hook configuration will be re-read"))

(defun niwa-hooks-effective-rules
    (&optional session workspace request invocation)
  "Return effective hook rules for SESSION, WORKSPACE, REQUEST, and INVOCATION."
  (if niwa-hooks-context-frozen-p
      (copy-tree (and session (niwa-session-hook-rules session)))
    (let* ((workspace (or workspace
                          (and session (niwa-session-workspace session))))
           rules)
      ;; The defcustom layer stays live: it is pure memory, and tests as
      ;; well as users rebind it per context.
      (setq rules
            (append rules
                    (niwa-hooks-annotate-rules-source
                     (let ((niwa-hooks--normalizing-source
                            "niwa-hook-rules"))
                       (niwa-hooks-normalize-rules niwa-hook-rules))
                     'user nil user-emacs-directory)))
      (setq rules (append rules (niwa-hooks--config-rules workspace)))
      (when session
        (setq rules (niwa-hooks--append-rule-layer
                     rules (niwa-session-hook-rules session))))
      (when (niwa-request-p request)
        (setq rules (niwa-hooks--append-rule-layer
                     rules (niwa-request-hook-rules request))))
      (when (and invocation (fboundp 'niwa-agent-invocation-p)
                 (niwa-agent-invocation-p invocation))
        (setq rules (niwa-hooks--append-rule-layer
                     rules (niwa-agent-invocation-hook-rules invocation))))
      rules)))

(defun niwa-hooks--project-trust-entries (workspace skills all)
  "Snapshot WORKSPACE's hook configs and executable SKILLS for review.
With ALL, include plain skill manifests too."
  (let ((hooks (niwa-hooks--project-config-candidates workspace)))
    (cl-loop with root = (niwa-workspace-root workspace)
             for file in (append hooks skills)
             for snapshot = (and (file-regular-p file)
                                 (ignore-errors (niwa-hooks--config-snapshot file)))
             for skill = (and snapshot (member file skills)
                              (niwa-skills--parse-frontmatter
                               file (plist-get snapshot :content) workspace))
             for injections = (when-let* ((body (plist-get skill :system)))
                                (niwa-skills-preparation--injections body))
             when (and snapshot
                       (or all (member file hooks)
                           (plist-get skill :hooks) injections))
             collect (list :workspace-id (niwa-hooks--workspace-id workspace)
                           :path (plist-get snapshot :path)
                           :hash (plist-get snapshot :hash)
                           :scripts
                           (cl-delete-duplicates
                            (append (niwa-hooks-rules-script-hashes
                                     (if (member file skills)
                                         (niwa-skills--normalize-hooks (plist-get skill :hooks))
                                       (niwa-hooks-read-config-file
                                        file (plist-get snapshot :content) (niwa-diagnostic-scope workspace)))
                                     root)
                                    (cl-loop for injection in injections
                                             for command = (plist-get injection :command)
                                             when command
                                             append (cl-remove-if-not
                                                     (lambda (pair) (stringp (cdr pair)))
                                                     (niwa-hooks--command-script-hashes
                                                      (niwa-skills-preparation--script-template
                                                       command (file-name-directory file))
                                                      root nil t))))
                            :test #'equal)))))

(defun niwa-hooks--trust-delta (entry previous eligible)
  "Return ENTRY's review delta from PREVIOUS, subject to ELIGIBLE.
ELIGIBLE receives a (PATH . HASH) pair for each candidate file."
  (let* ((config (cons (plist-get entry :path) (plist-get entry :hash)))
         (changed (not (equal (cdr config) (plist-get previous :hash))))
         (scripts (plist-get entry :scripts))
         (old (plist-get previous :scripts))
         (new (cl-remove-if-not eligible (cl-set-difference scripts old :test #'equal)))
         (files (append (when changed (list config)) new)))
    (when (and files (or (not changed) (funcall eligible config)))
      (list :files files
            :entry (plist-put (copy-sequence entry) :scripts
                              (append (cl-intersection scripts old :test #'equal) new))))))

(defun niwa-hooks--trust-record-for-p (record id)
  "Return non-nil if RECORD belongs to workspace ID."
  (and (keywordp (car-safe record)) (equal (plist-get record :workspace-id) id)))

(defun niwa-hooks--prompt-snapshot (workspace file)
  "Read a regular Markdown FILE in WORKSPACE's prompt tree, excluding links."
  (let* ((root (file-name-as-directory (expand-file-name (niwa-workspace-root workspace))))
         (dir (file-name-concat root ".niwa/prompts/"))
         (coding-system-for-read 'utf-8))
    (ignore-error file-error
      (when (and (stringp file) (string-prefix-p dir file) (string-suffix-p ".md" file)
                 (equal file (expand-file-name file))
                 (cl-loop with path = root
                          for part in (split-string (substring file (length root)) "/")
                          never (file-symlink-p (setq path (file-name-concat path part))))
                 (niwa-hooks--single-file-id file))
        (niwa-hooks--config-snapshot file)))))

(defun niwa-hooks-prompt-store-eligible-p (workspace)
  "Return non-nil for local user settings independent of WORKSPACE.
With nil WORKSPACE check only the global prompt store's location."
  (ignore-error file-error
    (let ((root (and workspace (niwa-workspace-root workspace)))
          (user (directory-file-name (expand-file-name niwa-user-dir))))
      (and (file-name-absolute-p niwa-user-dir) (not (file-remote-p user))
           (equal user (file-truename user))
           (or (not workspace)
               (and root (or (file-remote-p root) (not (file-in-directory-p user root)))))))))

(defun niwa-hooks-approved-prompt-snapshots (workspace)
  "Return WORKSPACE's approved (RELATIVE . SNAPSHOT) prompt overrides.
RELATIVE is relative to .niwa/prompts/.  Use SNAPSHOT's `:content' directly:
it was decoded from the bytes that matched the reviewed `:hash' and `:path'.
Only prompt grants count, regardless of `niwa-hooks-require-project-trust'."
  (when (and workspace (niwa-hooks-prompt-store-eligible-p workspace))
    (cl-loop with id = (niwa-hooks--workspace-id workspace)
             with dir = (file-name-concat (niwa-workspace-state-dir workspace) "prompts/")
             for record in (niwa-hooks--read-trust-db)
             for file = (plist-get record :prompt)
             for snapshot = (and file (niwa-hooks--trust-record-for-p record id)
                                 (niwa-hooks--prompt-snapshot workspace file))
             when (and snapshot (equal (plist-get snapshot :hash) (plist-get record :hash)))
             collect (cons (substring file (length dir)) snapshot))))

(defun niwa-hooks--prompt-reviews (workspace previous opening eligible)
  "Snapshot WORKSPACE prompts for review against PREVIOUS grants.
When OPENING, include only new or changed prompts satisfying ELIGIBLE."
  (let* ((state (directory-file-name (niwa-workspace-state-dir workspace)))
         (dir (file-name-concat state "prompts"))
         (case-fold-search nil))
    (when (and (not (file-symlink-p state)) (not (file-symlink-p dir)) (file-directory-p dir))
      (cl-loop for file in (ignore-error file-error (directory-files-recursively dir "\\.md\\'" nil t))
               for snapshot = (niwa-hooks--prompt-snapshot workspace file)
               for hash = (plist-get snapshot :hash)
               for old = (and opening (cl-find file previous :key (lambda (r) (plist-get r :prompt))
                                               :test #'equal))
               when (and snapshot (not (equal hash (plist-get old :hash)))
                         (funcall eligible 'prompt (cons file hash)))
               collect snapshot))))

;;;###autoload
(defun niwa-hooks-trust-project (&optional workspace confirm)
  "Trust WORKSPACE's hook configs, executable skills, and enabled plugin hooks.
Only a confirmed interactive review can also approve project prompt overrides.
Interactively, use the current buffer's workspace and list all reviewed files.
With CONFIRM equal to `on-open', ask only about changed or new files, and
remember a refusal for the same content.  Other non-nil CONFIRM values ask
explicitly even after a refusal.  Trust is keyed by workspace, path and hash."
  (interactive (list nil t))
  (niwa-hooks--review-project workspace confirm (called-interactively-p 'interactive)))

(cl-defun niwa-hooks--review-project (workspace confirm user-invoked)
  "Review WORKSPACE using CONFIRM; only prompt when USER-INVOKED."
  (when (and confirm (or noninteractive (not user-invoked)))
    (cl-return-from niwa-hooks--review-project nil))
  (require 'niwa-skills-core)
  (require 'niwa-plugin-registry)
  (setq workspace (or workspace (niwa-workspace-current)))
  ;; Even a failed or declined review must discard previously cached rules.
  (remhash (niwa-hooks--config-cache-key workspace) niwa-hooks--config-rules-cache)
  (let* ((id (niwa-hooks--workspace-id workspace))
         (opening (eq confirm 'on-open))
         (skills (niwa-skills-project-files (niwa-workspace-root workspace)))
         (entries (when (or (not opening) niwa-hooks-require-project-trust)
                    (niwa-hooks--project-trust-entries workspace skills (not opening))))
         (previous (cl-remove-if-not (lambda (r) (niwa-hooks--trust-record-for-p r id))
                                     (condition-case nil (niwa-hooks--read-trust-db t)
                                       (error (cl-return-from niwa-hooks--review-project nil)))))
         (decline (lambda (scope file) (list :workspace-id id :declined (cons scope file))))
         (eligible (lambda (scope file)
                     (not (and opening (member (funcall decline scope file) previous)))))
         (prompts (when (and confirm (niwa-hooks-prompt-store-eligible-p workspace))
                    (niwa-hooks--prompt-reviews workspace previous opening eligible)))
         ;; A prompt grant has no :path, so it can never authorize a hook or skill.
         (prompt-grants (cl-loop for prompt in prompts
                                 collect (list :workspace-id id :prompt (plist-get prompt :path)
                                               :hash (plist-get prompt :hash))))
         (changes (cl-loop for entry in entries
                           for delta = (niwa-hooks--trust-delta
                                        entry (and opening
                                                   (cl-find (plist-get entry :path) previous
                                                            :key (lambda (r) (plist-get r :path))
                                                            :test #'equal))
                                        (lambda (file) (funcall eligible nil file)))
                           when delta collect delta))
         (plugins (niwa-plugins-project-hook-reviews workspace (not opening) eligible))
         (project-files (cl-loop for delta in changes append (plist-get delta :files)))
         (paths (delete-dups
                 (cl-remove-if-not
                  #'file-name-absolute-p
                  (append (mapcar #'car project-files)
                          (cl-loop for review in plugins append (mapcar #'car (caddr review)))))))
         (decisions (append (mapcar (lambda (f) (funcall decline nil f)) project-files)
                            (cl-loop for p in prompts
                                     collect (funcall decline 'prompt (cons (plist-get p :path)
                                                                           (plist-get p :hash))))
                            (cl-loop for (_ review files) in plugins
                                     append (mapcar (lambda (f) (funcall decline (plist-get review :binding) f))
                                                    files)))))
    (when (or paths prompts)
      (let ((yes (or (not confirm) (niwa-hooks--confirm-trust workspace paths user-invoked prompts))))
        (when (or yes opening)
          (when yes
            (niwa-plugins-approve-project-hook-reviews workspace plugins))
          (let* ((approved (mapcar (lambda (d) (plist-get d :entry)) changes))
                 (prompt-paths (mapcar (lambda (p) (plist-get p :path)) prompts))
                 (approved-paths (mapcar (lambda (r) (plist-get r :path)) approved)))
            (niwa-hooks--update-trust-db
             (lambda (db)
               (if yes
                   (append approved prompt-grants
                           (cl-remove-if
                            (lambda (old)
                              (or (member old decisions)
                                  (and (niwa-hooks--trust-record-for-p old id)
                                       (if-let* ((file (plist-get old :prompt)))
                                           (member file prompt-paths)
                                         (or (member (plist-get old :path) approved-paths)
                                             (and (not opening) (not (plist-member old :declined))))))))
                            db))
                 (cl-union decisions db :test #'equal)))))
          (remhash (niwa-hooks--config-cache-key workspace) niwa-hooks--config-rules-cache)
          (niwa-skills-mark-files-dirty skills))
        (unless opening
          (cond
           ((not yes) (message "niwa: project trust unchanged"))
           (plugins (message "niwa: project and plugin trust updated"))
           (t (message "niwa: trusted %d project file(s)" (+ (length entries) (length prompts))))))))))

;;;###autoload
(defun niwa-hooks-review-project-on-open (workspace)
  "Offer to review WORKSPACE's executable resources and prompt overrides."
  (when (and (not noninteractive) (called-interactively-p 'interactive))
    (niwa-hooks--review-project workspace 'on-open t)))

(defun niwa-hooks--confirm-trust (workspace paths &optional user-invoked prompts)
  "Show WORKSPACE's PATHS and PROMPTS for approval only when USER-INVOKED."
  (when (and (not noninteractive) user-invoked)
    (save-window-excursion
      (with-current-buffer (get-buffer-create "*niwa trust*")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (when paths (insert "Trusting lets its hooks run and its skills use tools.\n"))
          (when prompts
            (insert "Prompt overrides can replace system instructions and tool descriptions.\n"))
          (insert "Either way, the agent runs with your permissions: Niwa has no sandbox.\n")
          (when paths
            (insert "\nReview these files and scripts before agreeing:\n")
            (dolist (path paths)
              (insert "  " (niwa-hooks--display-name path) "\n")))
          (dolist (prompt prompts)
            (insert "\nPrompt: " (niwa-hooks--display-name (plist-get prompt :path)) "\n")
            (dolist (line (split-string (plist-get prompt :content) "\n"))
              (insert "  | " (niwa-hooks--display-name line) "\n")))
          (goto-char (point-min))
          (special-mode))
        (pop-to-buffer (current-buffer))
        (yes-or-no-p (format "Trust %s? "
                             (niwa-hooks--display-name
                              (niwa-workspace-name workspace))))))))

(defun niwa-hooks--display-name (name)
  "Return project-supplied NAME with control and bidi characters escaped.
Each becomes \\uXXXX, and a backslash is doubled, so NAME cannot forge
lines, categories, or reordered text in a listing.  For display only."
  (replace-regexp-in-string
   "[\\[:cntrl:]\u0080-\u009f؜‎‏  ‪-‮⁦-⁩]"
   (lambda (char)
     (if (equal char "\\") "\\\\"
       (format "\\u%04X" (string-to-char char))))
   name t t))


;;
;;; Matching

(defun niwa-hooks--target-key-for-event (event)
  "Return the primary matcher payload key for EVENT, or nil."
  (pcase event
    ((guard (memq event niwa-hooks-tool-events))
     :tool-name)
    ((or 'SubagentStart 'SubagentStop)
     :role)
    ((or 'PreCompact 'PostCompact)
     :trigger)
    ('SessionStart :source)
    ('SessionEnd :reason)
    (_ nil)))

(defun niwa-hooks--matcher-target (event event-plist)
  "Return matcher target for EVENT from EVENT-PLIST."
  (when-let* ((key (niwa-hooks--target-key-for-event event)))
    (plist-get event-plist key)))

(defun niwa-hooks-matcher-matches-p (matcher target &optional fold-case)
  "Return non-nil when MATCHER matches TARGET, folding regexps if FOLD-CASE."
  (let ((target (or target ""))
        (case-fold-search fold-case))
    (cond
     ((or (null matcher)
          (and (stringp matcher) (string-empty-p matcher))
          (equal matcher "*"))
      t)
     ((symbolp matcher)
      (equal (symbol-name matcher) target))
     ((stringp matcher)
      (if (string-match-p "\\`[[:alnum:]_-]+\\(?:|[[:alnum:]_-]+\\)*\\'"
                          matcher)
          (member target (split-string matcher "|" t))
        ;; A matcher that cannot compile matches nothing.  Normalization
        ;; drops and reports configured ones; a hand-built rule must not
        ;; abort the event around it.
        (condition-case nil
            (string-match-p matcher target)
          (invalid-regexp nil))))
     (t nil))))

(defun niwa-hooks--matching-handlers (event event-plist rules)
  "Return declarative handlers for EVENT and EVENT-PLIST from RULES."
  (let ((target (niwa-hooks--matcher-target event event-plist))
        handlers)
    (dolist (entry rules (nreverse handlers))
      (when (and (consp entry)
                 (eq (car entry) event))
        (when (listp (cdr entry))
          (dolist (group (cdr entry))
            (when (and (listp group)
                       (keywordp (car-safe group))
                       (niwa-hooks-matcher-matches-p
                        (plist-get group :matcher) target
                        (and (not (memq event niwa-hooks-tool-events)) case-fold-search)))
              (when-let* ((hooks (and (listp (plist-get group :hooks))
                                      (delq nil
                                            (mapcar
                                             #'niwa-hooks--normalize-handler
                                             (plist-get group :hooks))))))
                (setq handlers
                      (append (reverse hooks) handlers))))))))))

(defun niwa-hooks--native-handlers-for-event (event)
  "Return native handlers for EVENT in effective Emacs hook order."
  (when-let* ((hook-var (alist-get event niwa-hooks--function-hook-alist))
              (_ (boundp hook-var)))
    (let (handlers)
      (run-hook-wrapped
       hook-var
       (lambda (fn)
         (push (list :type 'elisp
                     :function fn
                     :source 'native)
               handlers)
         nil))
      (nreverse handlers))))

(defun niwa-hooks--handlers-for-event (event event-plist rules)
  "Return all handlers for EVENT and EVENT-PLIST from RULES."
  (append (niwa-hooks--native-handlers-for-event event)
          (niwa-hooks--matching-handlers event event-plist rules)))


;;
;;; Decision parsing and merging

(defun niwa-hooks--normalize-decision (decision)
  "Return normalized hook DECISION plist, or nil."
  (when (and (listp decision)
             (keywordp (car-safe decision)))
    (let ((out nil))
      (if (plist-member decision :suppress-output)
          '(:hook-error "Unsupported hook decision field: :suppress-output")
        (when (plist-member decision :continue)
          (setq out (plist-put out :continue
                               (niwa-hooks--truthy-p
                                (plist-get decision :continue)))))
        (dolist (key '(:stop-reason :system-message :permission-reason
				    :updated-input :updated-result))
          (when (plist-member decision key)
            (setq out (plist-put out key (plist-get decision key)))))
        (when (plist-member decision :additional-context)
          (let ((ctx (plist-get decision :additional-context)))
            (setq out
                  (plist-put out :additional-context
                             (cond
                              ((null ctx) nil)
                              ((and (listp ctx)
                                    (keywordp (car-safe ctx)))
                               nil)
                              ((listp ctx) ctx)
                              (t (list ctx)))))))
        (when-let* ((perm (niwa-hooks--normalize-permission-decision
                           (plist-get decision :permission-decision))))
          (setq out (plist-put out :permission-decision perm)))
        (when out out)))))

(defun niwa-hooks--decision-plist-p (decision)
  "Return non-nil when DECISION is nil or a plist-shaped value."
  (and (listp decision)
       (or (null decision)
           (keywordp (car-safe decision)))))

(defun niwa-hooks--safe-decision (decision)
  "Return DECISION when it is plist-shaped, otherwise nil."
  (and (niwa-hooks--decision-plist-p decision) decision))

(defun niwa-hooks-sanitize-final-decision (event decision &optional scope)
  "Return a callback-safe DECISION for EVENT, or nil with a warning.

SCOPE identifies the originating operation.  Hook runners sanitize their
own callback value, but prompt-decision consumers read hook results
synchronously and can be handed values from stubs or user code, so the
boundary stays defensive at one owner."
  (if (niwa-hooks--decision-plist-p decision)
      decision
    (niwa--warn-once
     (or scope 'unavailable)
     (list 'hooks-malformed-decision event)
     "Ignoring malformed %s hook decision: %S"
     (niwa-hooks-event-display-name event)
     decision)
    nil))

(defun niwa-hooks--decision-from-json-alist (alist)
  "Return hook decision plist from parsed JSON ALIST."
  (let* ((specific (or (niwa-hooks--alist-get-string "hookSpecificOutput"
                                                        alist)
                       (niwa-hooks--alist-get-string "hook_specific_output"
                                                        alist)))
         (merged (append specific alist))
         decision)
    (cl-labels
        ((value (&rest keys)
           (cl-loop for key in keys
                    for cell = (or (assoc key merged)
                                   (assq (intern key) merged))
                    when cell return (cdr cell))))
      (when (niwa-hooks--truthy-p
             (value "suppressOutput" "suppress_output"))
        (setq decision
              '(:hook-error
                "Unsupported hook decision field: suppressOutput")))
      (let ((continue-cell (or (assoc "continue" merged)
                               (assq 'continue merged)
                               (assoc "Continue" merged)
                               (assq 'Continue merged))))
        (when (and continue-cell
                   (not (plist-get decision :hook-error)))
          (setq decision
                (plist-put decision :continue
                           (niwa-hooks--truthy-p
                            (cdr continue-cell))))))
      (dolist (spec '(("stopReason" "stop_reason" :stop-reason)
                      ("systemMessage" "system_message" :system-message)
                      ("additionalContext" "additional_context"
                       :additional-context)
                      ("permissionReason" "permission_reason"
                       "permissionDecisionReason"
                       "permission_decision_reason" :permission-reason)
                      ("updatedResult" "updated_result" :updated-result)))
        (let ((val (apply #'value (butlast spec))))
          (when (and val
                     (not (plist-get decision :hook-error)))
            (setq decision (plist-put decision (car (last spec))
                                      (niwa-hooks--json-value-to-lisp
                                       val))))))
      (let ((updated-input (value "updatedInput" "updated_input")))
        (when (and updated-input
                   (not (plist-get decision :hook-error)))
          (setq decision
                (plist-put decision :updated-input
                           (niwa-hooks--json-tool-input-to-lisp
                            updated-input)))))
      (let ((perm (or (value "permissionDecision" "permission_decision")
                      (value "decision"))))
        (when (and perm
                   (not (plist-get decision :hook-error)))
          (setq decision (plist-put decision :permission-decision perm)))))
    (if (plist-get decision :hook-error)
        decision
      (niwa-hooks--normalize-decision decision))))

(defun niwa-hooks--parse-command-decision (stdout)
  "Parse command hook STDOUT into a decision plist."
  (let ((trimmed (string-trim stdout)))
    (unless (string-empty-p trimmed)
      (condition-case err
          (niwa-hooks--decision-from-json-alist
           (json-parse-string trimmed
                              :object-type 'alist
                              :array-type 'array
                              :null-object nil
                              :false-object :json-false))
        (error
         (list :hook-error
               (format "Could not parse hook JSON: %s"
                       (error-message-string err))))))))

(defun niwa-hooks--stop-p (decision)
  "Return non-nil if sanitized DECISION explicitly stops processing."
  (and (plist-member decision :continue)
       (not (plist-get decision :continue))))

(defun niwa-hooks-stop-reason (decision fallback)
  "Return DECISION's stop reason or FALLBACK, nil unless it stops.
FALLBACK must be a string.  A permission denial alone is not a stop."
  (let ((decision (niwa-hooks--safe-decision decision)))
    (when (niwa-hooks--stop-p decision)
      (or (plist-get decision :stop-reason) fallback))))

(defun niwa-hooks-merge-decisions (base next)
  "Merge hook decision NEXT into BASE and return the new decision."
  (let ((base (copy-sequence
               (or (niwa-hooks--safe-decision base) nil)))
        (next (niwa-hooks--normalize-decision next)))
    (when next
      ;; Any handler's stop wins, as in Claude Code: a later
      ;; `continue: true' must not cancel it.
      (when (and (plist-member next :continue)
                 (not (niwa-hooks--stop-p base)))
        (setq base (plist-put base :continue (plist-get next :continue))))
      (dolist (key '(:stop-reason :system-message :permission-reason
				  :updated-input :updated-result))
        (when (plist-member next key)
          (setq base (plist-put base key (plist-get next key)))))
      (when (plist-member next :additional-context)
        (setq base
              (niwa-hooks--plist-put-append
               base :additional-context
               (plist-get next :additional-context))))
      (when-let* ((perm (plist-get next :permission-decision)))
        (let ((existing (plist-get base :permission-decision)))
          (when (> (niwa-hooks--permission-priority perm)
                   (niwa-hooks--permission-priority existing))
            (setq base (plist-put base :permission-decision perm))))))
    base))

(defun niwa-hooks-terminal-decision-p (decision &optional event)
  "Return non-nil when DECISION should stop later hooks for EVENT."
  (let ((decision (niwa-hooks--safe-decision decision)))
    (or (and (memq event '(UserPromptSubmit UserPromptExpansion
                                            PreToolUse
                                            PreCompact SubagentStart))
             (niwa-hooks--stop-p decision))
        (and (eq event 'PreToolUse)
             (eq (plist-get decision :permission-decision) 'deny)))))

(defun niwa-hooks-event-display-name (event)
  "Return a human-readable display name for hook EVENT."
  (if (symbolp event) (symbol-name event) (format "%s" event)))

(defun niwa-hooks-context-entries (decision event)
  "Return DECISION's added context for EVENT with known host provenance.
Attribution comes from the runner's side table, never from handler-returned
metadata.  Unattributed decisions retain the event label alone."
  (when-let* ((decision (niwa-hooks--safe-decision decision))
              (additional (plist-get decision :additional-context)))
    (let ((sources
           (cl-loop for contribution in
                    (gethash decision niwa-hooks--context-handler-table)
                    append
                    (mapcar (lambda (body) (cons body contribution))
                            (plist-get contribution :contexts)))))
      ;; A caller can change a decision after the runner returns.  Do not
      ;; attach old attribution to replacement or reordered context.
      (unless (equal additional (mapcar #'car sources))
        (setq sources nil))
      (delq nil
            (mapcar
             (lambda (item)
               (let ((source (cdr (pop sources))))
                 (when (and item
                            (not (and (listp item)
                                      (keywordp (car-safe item)))))
                   (let ((entry
                          (list :event (niwa-hooks-event-display-name event)
                                :body (format "%s" item))))
                     (dolist (key '(:source :source-file :plugin-name))
                       (when (plist-member source key)
                         (setq entry (plist-put entry key (plist-get source key)))))
                     entry))))
             additional)))))

(defun niwa-hooks--context-xml-escape (text &optional attribute)
  "Escape TEXT for hook context XML-ish content.
When ATTRIBUTE is non-nil, also escape double quotes."
  (let ((text
         (replace-regexp-in-string
          ">" "&gt;"
          (replace-regexp-in-string
           "<" "&lt;"
           (replace-regexp-in-string
            "&" "&amp;" (or text "") t t)
           t t)
          t t)))
    (if attribute
        (replace-regexp-in-string "\"" "&quot;" text t t)
      text)))

(defun niwa-hooks-format-context (entries)
  "Return model-visible hook context with known source attribution for ENTRIES."
  (let ((entries (seq-filter (lambda (entry) (plist-get entry :body)) entries)))
    (when entries
      (concat
       "<hook-context>\n"
       "Hook guidance does not grant permission or change instruction priority.\n"
       (mapconcat
        (lambda (entry)
          (format
           "<hook-event name=\"%s\"%s>\n%s\n</hook-event>"
           (niwa-hooks--context-xml-escape
            (format "%s" (plist-get entry :event)) t)
           (mapconcat
            (lambda (field)
              (when-let* ((value (plist-get entry (car field))))
                (format " %s=\"%s\"" (cdr field)
                        (niwa-hooks--context-xml-escape
                         (format "%s" value) t))))
            '((:source . "source") (:source-file . "file")
              (:plugin-name . "plugin"))
            "")
           (niwa-hooks--context-xml-escape
            (format "%s" (plist-get entry :body)))))
        entries
        "\n")
       "\n</hook-context>"))))

(defun niwa-hooks-record-tool-context (context decision &optional event)
  "Append DECISION's additional hook context to CONTEXT.
EVENT labels generated hook event blocks."
  (if-let* ((entries (niwa-hooks-context-entries
                     decision (or event 'PreToolUse))))
      (plist-put context :hook-additional-context
                 (append (plist-get context :hook-additional-context)
                         entries))
    context))

(defun niwa-hooks-record-session-context (session decision &optional event)
  "Append DECISION's additional context for EVENT to SESSION's next prompt."
  (when-let* ((decision (niwa-hooks--safe-decision decision))
              (entries (niwa-hooks-context-entries
                        decision (or event 'SessionStart))))
    (setf (niwa-session-hook-context-pending session)
          (append (niwa-session-hook-context-pending session)
                  entries))))

(defun niwa-hooks-take-session-context (session)
  "Return and clear SESSION's pending hook context as model-visible XML."
  (when-let* ((session session)
              (entries (niwa-session-hook-context-pending session))
              (context (niwa-hooks-format-context entries)))
    (setf (niwa-session-hook-context-pending session) nil)
    context))

(defun niwa-hooks-consume-session-context (session entries)
  "Consume ENTRIES when they still prefix SESSION's pending context.
Context appended after ENTRIES remains pending.  A prefix mismatch leaves the
slot unchanged and returns nil."
  (let ((expected entries)
        (remaining (niwa-session-hook-context-pending session)))
    (while (and expected remaining
                (equal (car expected) (car remaining)))
      (setq expected (cdr expected)
            remaining (cdr remaining)))
    (when (null expected)
      (setf (niwa-session-hook-context-pending session) remaining)
      t)))

(defun niwa-hooks-record-session-reminder (event session decision)
  "Queue model-visible hook guidance for EVENT, SESSION, and DECISION."
  (when-let* ((session session)
              (decision (niwa-hooks--safe-decision decision)))
    (when (niwa-hooks--decision-blocking-p decision)
      (niwa-reminders-queue-turn-event
       (current-buffer) (list 'hook event)
       (format "%s hook blocked the previous operation: %s. Adapt your next action to respect this hook decision instead of retrying the same blocked operation unchanged."
               event
               (or (niwa-hooks-decision-reason decision)
                   "no reason provided"))))))


;;
;;; Event payloads and logging

(defun niwa-hooks-event-plist (event &optional session workspace &rest extra)
  "Build a generic hook plist for EVENT, SESSION, WORKSPACE, and EXTRA."
  (let* ((workspace (or workspace
                        (and session (niwa-session-workspace session))))
         (workspace-root (and workspace (niwa-workspace-root workspace)))
         (cwd (or (and session (niwa-session-working-directory session))
                  workspace-root
                  default-directory))
         (plist (list :hook-event-name event
                      :session-id (and session
                                       (niwa-session-session-id session))
                      :transcript-path (and session
                                            (niwa-session-save-path session))
                      :cwd cwd
                      :workspace-root workspace-root
                      :model (and (boundp 'gptel-model) gptel-model)
                      :turn-id (and session
                                    (niwa-current-turn session))
                      :origin "/root")))
    (while extra
      (setq plist (plist-put plist (pop extra) (pop extra))))
    plist))

(defun niwa-hooks-tool-event-plist (event context &rest extra)
  "Build tool hook plist for EVENT from pipeline CONTEXT and EXTRA."
  (let* ((tool (plist-get context :tool))
         (session (plist-get context :session))
         (workspace (plist-get context :workspace))
         (invocation (plist-get context :invocation))
         (base (niwa-hooks-event-plist
                event session workspace
                :cwd (plist-get context :default-directory)
                :origin (or (plist-get context :origin)
                            (and invocation
                                 invocation
                                 (fboundp 'niwa-agent-invocation-p)
                                 (niwa-agent-invocation-p invocation)
                                 (niwa-agent-invocation-path
                                  invocation))
                            "/root"))))
    (append
     base
     (list :tool-name (and tool (niwa-tool-name tool))
           :tool-category (and tool (niwa-tool-category tool))
           :tool-use-id (plist-get context :tool-use-id)
           :parent-tool-use-id (plist-get context :parent-tool-use-id)
           :call-source (plist-get context :call-source)
           :tool-input (plist-get context :args))
     extra)))

(defun niwa-hooks-additional-context-string (decision &optional event)
  "Return model-visible additional context from hook DECISION, or nil.
EVENT labels each generated hook event block."
  (niwa-hooks-format-context
   (niwa-hooks-context-entries decision (or event 'UserPromptSubmit))))

(defun niwa-hooks-log-path (session)
  "Return the persistent hook log path for SESSION, or nil."
  (when-let* ((save-path (and session (niwa-session-save-path session))))
    (file-name-concat save-path "hook-log.eld")))

(defun niwa-hooks--persist-log-content (session content)
  "Append serialized hook log CONTENT for SESSION."
  (when-let* ((file (and niwa-hooks-persist-log
                         (niwa-hooks-log-path session))))
    (condition-case err
        (let ((target (niwa-session-execution-target session)))
          (if (and target
                   (niwa-execution-target-remote-p target))
              (progn
                (niwa-session-publication-append-diagnostic
                 session file content))
            (let ((coding-system-for-write 'utf-8-unix))
              (condition-case nil
                  (write-region content nil file t 'silent)
                (file-missing
                 (make-directory (file-name-directory file) t)
                 (write-region content nil file t 'silent))))
            t))
      (error
       (niwa--warn-once
        (niwa-diagnostic-scope session)
        'hooks-log-persistence
        "Hook log persistence failed: %s"
        (error-message-string err))
       nil))))

(defun niwa-hooks--persist-log-entry (session entry)
  "Append sanitized hook log ENTRY to SESSION's persistent hook log."
  (niwa-hooks--persist-log-content
   session (niwa--diagnostic-entry-text entry)))

(defun niwa-hooks-flush-log (session)
  "Persist SESSION's queued hook diagnostics, retaining failures."
  (when session
    (let* ((pending (niwa-session-hook-log-pending session))
           (target (niwa-session-execution-target session))
           (remote-p
            (and target
                 (niwa-execution-target-remote-p target))))
      (if (and pending remote-p)
          (when (niwa-hooks--persist-log-content
                 session (mapconcat #'niwa--diagnostic-entry-text
                                    pending ""))
            (setf (niwa-session-hook-log-pending session) nil))
        (while (and pending
                    (niwa-hooks--persist-log-entry session (car pending)))
          (setq pending (cdr pending)))
        (setf (niwa-session-hook-log-pending session) pending)))))

(defun niwa-hooks--log (session entry)
  "Append hook log ENTRY to SESSION."
  (when session
    (let ((log (append (niwa-session-hook-log session)
                       (list entry))))
      (when (and niwa-hooks-log-limit
                 (> (length log) niwa-hooks-log-limit))
        (setq log (last log niwa-hooks-log-limit)))
      (setf (niwa-session-hook-log session) log))
    (when niwa-hooks-persist-log
      (let* ((pending (niwa-session-hook-log-pending session))
             (target (niwa-session-execution-target session))
             (remote-p
              (and target
                   (niwa-execution-target-remote-p target))))
        (when (or pending remote-p
                  (not (niwa-hooks--persist-log-entry session entry)))
          (setf (niwa-session-hook-log-pending session)
                (append pending (list entry))))))
    ;; A persisted hook log already keeps every handler run of a durable
    ;; session.  Telemetry repeats it only during a profiler run, or as the
    ;; value-free audit of a side conversation, whose own log is transient.
    (when (or (not niwa-hooks-persist-log)
              (niwa-telemetry-forwarded-audit-p session)
              (niwa-telemetry-detailed-p session))
      (let ((handler (plist-get entry :handler)))
        (niwa-telemetry-record-audit
         session 'hook-handler
         :hook-event (plist-get entry :event)
         :handler-id (and handler
                          (niwa-hooks--telemetry-handler-id handler))
         :handler-type (and (listp handler) (plist-get handler :type))
         :handler-source (and (listp handler)
                              (plist-get handler :source))
         :status (plist-get entry :status)
         :duration-ms (and (numberp (plist-get entry :elapsed))
                           (round (* 1000 (plist-get entry :elapsed))))
         :exit-status (plist-get entry :exit-status))))))

(defun niwa-hooks--telemetry-handler-id (handler)
  "Return a stable non-payload identifier for declarative HANDLER."
  (substring
   (secure-hash
    'sha256
    (prin1-to-string
     (mapcar (lambda (key)
               (let ((value (plist-get handler key)))
                 ;; A closure must not print in full for every log entry.
                 (cons key (if (or (symbolp value) (stringp value))
                               value
                             (niwa--bounded-print value)))))
             '(:type :source :plugin-name :function :command))))
   0 20))

(defun niwa-hooks--log-entry (event event-plist handler status &rest props)
  "Build a log entry for EVENT, EVENT-PLIST, HANDLER, STATUS, and PROPS."
  (append (list :event event
                :handler handler
                :status status
                :time (format-time-string "%FT%T%z"))
          (when (and (eq event 'SessionStart)
                     (plist-get event-plist :source))
            (list :event-source (plist-get event-plist :source)))
          props))

(defun niwa-hooks--surface (text)
  "Surface informational hook TEXT."
  (message "niwa: %s" text))

(defun niwa-hooks--progress-snapshot ()
  "Return the leased view progress and its buffer, or nil."
  (when-let* ((view-buffer niwa--view-buffer)
              (_ (buffer-live-p view-buffer))
              (lease (niwa-view-stream-lease-progress view-buffer)))
    (list :buffer view-buffer :status lease)))

(defun niwa-hooks--claim-progress (lease text owner)
  "Replace LEASE with hook progress TEXT owned by OWNER.
Return a release token, or nil when LEASE no longer applies."
  (when-let* ((view-buffer (plist-get lease :buffer)))
    (ignore-errors
      (niwa-view-stream-claim-leased-progress
       view-buffer (plist-get lease :status) text owner))))

(defun niwa-hooks--restore-progress (lease token)
  "Release TOKEN into LEASE's view while its owner still owns the status."
  (when-let* ((view-buffer (plist-get lease :buffer)))
    (ignore-errors
      (niwa-view-stream-release-progress view-buffer token))))

(defun niwa-hooks--decision-blocking-p (decision)
  "Return non-nil when DECISION blocks the triggering operation."
  (let ((decision (niwa-hooks--safe-decision decision)))
    (or (niwa-hooks--stop-p decision)
        (eq (plist-get decision :permission-decision) 'deny))))

(defun niwa-hooks-decision-reason (decision)
  "Return a user-facing reason string from DECISION, or nil."
  (let ((decision (niwa-hooks--safe-decision decision)))
    (or (plist-get decision :stop-reason)
        (plist-get decision :permission-reason)
        (plist-get decision :system-message))))

(defun niwa-hooks--context-contribution (handler decision)
  "Return HANDLER attribution for DECISION's added context."
  (when-let* ((decision (niwa-hooks--normalize-decision decision))
              (contexts (plist-get decision :additional-context)))
    (let ((contribution
           (list :contexts
                 (mapcar (lambda (value)
                           (if (stringp value) (copy-sequence value)
                             (copy-tree value t)))
                         contexts))))
      (dolist (key '(:source :source-file :plugin-name :description :function :command))
        (when (plist-member handler key)
          (setq contribution
                (plist-put contribution key (plist-get handler key)))))
      (when-let* ((reason (niwa-hooks-decision-reason decision)))
        (setq contribution (plist-put contribution :reason reason)))
      contribution)))

(defun niwa-hooks-record-tool-audit (context records)
  "Append hook audit RECORDS to CONTEXT."
  (let ((records (if (and (listp records)
                          (keywordp (car-safe records)))
                     (list records)
                   records)))
    (if records
        (plist-put context :hook-audit-records
                   (append (plist-get context :hook-audit-records)
                           records))
      context)))

(defun niwa-hooks-tool-permission-audit-record
    (event outcome decision &optional reason)
  "Return a permission audit record for hook EVENT and OUTCOME."
  (append
   (list :type 'tool-permission
         :event (niwa-hooks-event-display-name event)
         :outcome (format "%s" outcome))
   (when-let* ((reason (or reason
                           (niwa-hooks-decision-reason decision))))
     (list :reason reason))))

(defun niwa-hooks-context-audit-records
    (decision event type &optional omit-context)
  "Return hook audit records for DECISION context at EVENT.
TYPE is stored as the audit record type.  When OMIT-CONTEXT is non-nil,
record only that context was added, without duplicating the body."
  (when-let* ((handlers (gethash decision
                                 niwa-hooks--context-handler-table)))
      (list
       (list :type type
             :event (niwa-hooks-event-display-name event)
             :handlers
             (mapcar
              (lambda (contribution)
                (let (handler)
                  (dolist (key '(:source :source-file :plugin-name :description :function
                                :command :reason))
                    (when (plist-member contribution key)
                      (setq handler
                            (plist-put handler key
                                       (plist-get contribution key)))))
                  (unless omit-context
                    (setq handler
                          (plist-put handler :contexts
                                     (plist-get contribution :contexts))))
                  handler))
              handlers)))))

(defun niwa-hooks--surface-final-decision (event session decision)
  "Surface user-visible fields from hook DECISION for EVENT and SESSION."
  (let ((decision (niwa-hooks--safe-decision decision)))
    (niwa-hooks-record-session-reminder event session decision)
    (cond
     ((and (not (memq event '(PostToolUse PostToolUseFailure
                                          PostCompact SubagentStop
                                          Stop StopFailure SessionEnd)))
           (niwa-hooks--decision-blocking-p decision))
      (niwa-diagnostic-message
       (niwa-diagnostic-scope session)
       "%s hook blocked: %s"
               (niwa-hooks-event-display-name event)
               (or (niwa-hooks-decision-reason decision)
                   "no reason provided")))
     ((plist-get decision :system-message)
      (niwa-hooks--surface
       (format "%s hook: %s"
               (niwa-hooks-event-display-name event)
               (plist-get decision :system-message)))))))


;;
;;; Command execution

(defun niwa-hooks--keyword-to-json-key (keyword)
  "Convert Lisp KEYWORD to snake_case JSON key string."
  (replace-regexp-in-string "-" "_"
                            (substring (symbol-name keyword) 1)))

(defun niwa-hooks--json-encode-value (value)
  "Convert Lisp VALUE to a shape suitable for `json-serialize'."
  (cond
   ((eq value t) t)
   ((null value) :null)
   ((memq value '(:json-false :false)) :false)
   ((eq value :null) :null)
   ((stringp value)
    (niwa--normalize-message-text (substring-no-properties value)))
   ((numberp value)
    value)
   ((hash-table-p value)
    (let ((table (make-hash-table :test (hash-table-test value))))
      (maphash
       (lambda (key val)
         (puthash key (niwa-hooks--json-encode-value val) table))
       value)
      table))
   ((and (listp value) (keywordp (car-safe value)))
    (let ((table (make-hash-table :test #'equal)))
      (while value
        (let* ((key (pop value))
               (raw (pop value))
               (encoded (if (and (null raw)
                                  (memq key '(:background :aggressive
                                                       :read-only)))
                             :false
                           (niwa-hooks--json-encode-value raw))))
          (puthash (niwa-hooks--keyword-to-json-key key)
                   encoded
                   table)))
      table))
   ((listp value)
    (mapcar #'niwa-hooks--json-encode-value value))
   ((symbolp value)
    (symbol-name value))
   (t
    ;; A hook payload must not grow with whatever object reached the event.
    (niwa--bounded-print value))))

(defun niwa-hooks--event-json (event-plist)
  "Return JSON string for EVENT-PLIST."
  (json-serialize (niwa-hooks--json-encode-value event-plist)))

(defun niwa-hooks--failure-decision (handler reason)
  "Return failure decision for HANDLER and REASON.
REASON reaches the model and the parent agent, so it must be a message niwa
wrote, never hook output or an exception text: those stay in the hook log."
  (if (plist-get handler :fail-closed)
      (list :continue nil :stop-reason reason)
    nil))

(defun niwa-hooks--block-decision (event reason)
  "Return an event-appropriate blocking decision for EVENT and REASON."
  (let ((reason (if (and (stringp reason)
                         (not (string-empty-p reason)))
                    reason
                  "Hook blocked operation")))
    (pcase event
      ('PreToolUse
       (list :permission-decision 'deny
             :permission-reason reason))
      ((or 'UserPromptSubmit 'UserPromptExpansion
           'PreCompact 'SubagentStart)
       (list :continue nil :stop-reason reason))
      (_
       (list :system-message reason)))))

(defun niwa-hooks--apply-decision-to-event-plist
    (event event-plist decision)
  "Return EVENT-PLIST for EVENT updated with mutating fields from DECISION."
  (let ((payload (copy-sequence event-plist))
        (decision (niwa-hooks--safe-decision decision)))
    (when (plist-member decision :updated-input)
      (pcase event
        ('PreToolUse
         (setq payload
               (plist-put payload :tool-input
                          (plist-get decision :updated-input))))
        ((or 'UserPromptSubmit 'UserPromptExpansion)
         (setq payload
               (plist-put payload :prompt
                          (plist-get decision :updated-input))))))
    (when (and (plist-member decision :updated-result)
               (memq event '(PostToolUse PostToolUseFailure)))
      (setq payload
            (plist-put payload :result
                       (plist-get decision :updated-result)))
      (setq payload
            (plist-put payload :tool-response
                       (plist-get decision :updated-result))))
    payload))

(defun niwa-hooks--command-process-environment (handler session)
  "Return process environment for command HANDLER in SESSION."
  (let* ((source (plist-get handler :source))
         (root (and (eq source 'plugin)
                    (plist-get handler :plugin-root)))
         (data (and (eq source 'plugin)
                    (plist-get handler :plugin-data)))
         (target (and session
                      (niwa-session-execution-target session)))
         (target-command-p
          (and target
               (niwa-execution-target-remote-p target)
               (or (eq source 'project-file)
                   (and (eq source 'plugin)
                        (stringp root)
                        (file-remote-p root)))))
         (base-environment (unless target-command-p process-environment)))
    (if (not (eq source 'plugin))
        base-environment
      (if (and (stringp root) (stringp data))
          (let ((env-root root)
                (env-data data))
            (cond
             ((file-remote-p root)
              (unless (and target (file-remote-p data))
                (signal 'niwa-execution-target-error
                        (list "Target plugin data is not on the plugin target")))
              (setq env-root
                    (niwa-execution-target-native-path target root)
                    env-data
                    (niwa-execution-target-native-path target data)))
             ((file-remote-p data)
              ;; A client-local command cannot consume a TRAMP file name.
              ;; Structured hook input still carries the target workspace.
              (setq env-data nil)))
            (when env-data
              (make-directory data t))
            (append
             (list (concat "PLUGIN_ROOT=" env-root)
                   (concat "CLAUDE_PLUGIN_ROOT=" env-root)
                   (concat "NIWA_PLUGIN_ROOT=" env-root))
             (when env-data
               (list (concat "PLUGIN_DATA=" env-data)
                     (concat "CLAUDE_PLUGIN_DATA=" env-data)
                     (concat "NIWA_PLUGIN_DATA=" env-data)))
             base-environment))
        base-environment))))

(defun niwa-hooks--command-default-directory
    (handler event-plist session)
  "Return HANDLER's execution directory for EVENT-PLIST and SESSION."
  (let* ((source (plist-get handler :source))
         (plugin-root (and (eq source 'plugin)
                           (or (plist-get handler :plugin-root)
                               (plist-get handler :source-root))))
         (directory
          (file-name-as-directory
           (or (pcase source
                 ('project-file (plist-get event-plist :workspace-root))
                 ('user (plist-get handler :source-root))
                 ('user-file (plist-get handler :source-root))
                 ('plugin
                  (cl-find-if
                   (lambda (candidate)
                     (and candidate
                          (or (not plugin-root)
                              (niwa-execution-target-same-path-domain-p
                               plugin-root candidate))))
                   (list (plist-get event-plist :cwd)
                         (and session (niwa-session-working-directory session))
                         (plist-get event-plist :workspace-root)
                         plugin-root))))
               (plist-get event-plist :cwd)
               (plist-get event-plist :workspace-root)
               default-directory)))
         (target (and session (niwa-session-execution-target session))))
    (unless (memq source '(project-file user user-file plugin))
      (signal 'niwa-execution-target-error
              (list "Command hook has no trusted execution origin")))
    (when target
      ;; Check the code's origin even when it runs from the conversation cwd.
      (when (and plugin-root (file-remote-p plugin-root))
        (niwa-execution-target-native-path target plugin-root))
      (cond
       ((file-remote-p directory)
        (niwa-execution-target-native-path target directory))
       ((and (eq source 'project-file)
             (niwa-execution-target-remote-p target))
        (signal 'niwa-execution-target-error
                (list (format "Project hook is not on the session execution target: %s"
                              directory))))))
    directory))

(defun niwa-hooks--command-event-plist (event-plist session)
  "Return EVENT-PLIST in SESSION's target-native command-hook domain."
  (if-let* ((target (and session
                         (niwa-session-execution-target session))))
      (progn
        (cl-labels
            ((native-input (value)
               (cond
                ((and (stringp value) (file-remote-p value))
                 (niwa-execution-target-native-path target value))
                ((consp value) (mapcar #'native-input value))
                (t value))))
          (let ((payload (copy-sequence event-plist)))
            (dolist (key '(:cwd :workspace-root :transcript-path))
              (when-let* ((path (plist-get payload key)))
                (setq payload
                      (plist-put
                       payload key
                       (niwa-execution-target-native-path target path)))))
            (when (plist-member payload :tool-input)
              (setq payload
                    (plist-put payload :tool-input
                               (native-input
                                (plist-get payload :tool-input)))))
            (plist-put payload :execution-target
                       (niwa-execution-target-identity target)))))
    event-plist))

(defun niwa-hooks--command-process-command (command remote)
  "Return the shell argv for hook COMMAND, accounting for REMOTE transport."
  ;; Read the event before launching a command that may immediately close stdin.
  (list "bash" "-c"
        (concat (when remote "printf '\\000'; ")
                "IFS= read -r niwa_hook_input; "
                "printf '%s\\n' \"$niwa_hook_input\" | \"$@\"")
        "niwa-hook"
        (if remote "bash" shell-file-name)
        (if remote "-c" shell-command-switch)
        command))

(defun niwa-hooks--run-command-handler
    (event handler event-plist session request callback)
  "Run command HANDLER for EVENT and call CALLBACK with decision."
  (let* ((command (plist-get handler :command))
         (scope (or (plist-get event-plist :workspace-root) (niwa-diagnostic-scope session)))
         (timeout (niwa-hooks--command-timeout handler))
         (default-directory
          (niwa-hooks--command-default-directory
           handler event-plist session))
         (remote (file-remote-p default-directory))
         (stdout-buffer (generate-new-buffer " *niwa-hook-stdout*"))
         (stderr-buffer (generate-new-buffer " *niwa-hook-stderr*"))
         (completion-key (list 'hook-completion stdout-buffer))
         (completion-path default-directory)
         (start-time (float-time))
         (settled nil)
         (completion-requested nil)
         (stdout-truncated nil)
         (stderr-truncated nil)
         (stdin-ready (not remote))
         ;; A process error's text goes to the hook log only.
         input process stderr-cap-timer stderr-process timer detail)
    (cl-labels
        ((truncation-marker ()
           (format "\n... Hook output truncated at %d character limit."
                   niwa-hooks-command-output-max-chars))
         (append-buffer-output (buffer chunk stream)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (let ((max niwa-hooks-command-output-max-chars))
                 (cond
                  ((null max)
                   (goto-char (point-max))
                   (insert chunk))
                  ((>= (buffer-size) max)
                   (unless (if (eq stream 'stdout)
                               stdout-truncated
                             stderr-truncated)
                     (goto-char (point-max))
                     (insert (truncation-marker))
                     (if (eq stream 'stdout)
                         (setq stdout-truncated t)
                       (setq stderr-truncated t))))
                  (t
                   (let ((remaining (- max (buffer-size))))
                     (goto-char (point-max))
                     (insert (substring chunk 0 (min remaining (length chunk))))
                     (when (> (length chunk) remaining)
                       (insert (truncation-marker))
                       (if (eq stream 'stdout)
                           (setq stdout-truncated t)
                         (setq stderr-truncated t))))))))))
         (truncate-remote-stderr ()
           (setq stderr-cap-timer nil)
           (when (and (buffer-live-p stderr-buffer)
                      niwa-hooks-command-output-max-chars)
             (with-current-buffer stderr-buffer
               (when (> (buffer-size)
                        niwa-hooks-command-output-max-chars)
                 (let ((prefix
                        (buffer-substring-no-properties
                         (point-min)
                         (+ (point-min)
                            niwa-hooks-command-output-max-chars)))
                       (inhibit-modification-hooks t))
                   (erase-buffer)
                   (insert prefix (truncation-marker))
                   (setq stderr-truncated t))))))
         (cap-remote-stderr (&rest _)
           (unless (timerp stderr-cap-timer)
             (setq stderr-cap-timer
                   (run-at-time 0 nil #'truncate-remote-stderr))))
         (buffer-string-safe (buffer)
           (if (buffer-live-p buffer)
               (with-current-buffer buffer
                 (buffer-substring-no-properties (point-min) (point-max)))
             ""))
         (release-children ()
           ;; Cancel the timers and kill the child explicitly: killing its
           ;; buffer would collect it, but only while this code still owns
           ;; that buffer.
           (when (timerp timer) (cancel-timer timer))
           (when (timerp stderr-cap-timer)
             (cancel-timer stderr-cap-timer))
           (when (and process (process-live-p process))
             (delete-process process))
           (when (and stderr-process (process-live-p stderr-process))
             (delete-process stderr-process)))
         (cancel ()
           ;; A request teardown drains this while the child runs.  The
           ;; handler still owes one log entry and its settlement: without
           ;; them the event's telemetry span stays open and the slow
           ;; notice later reports a dead child as still running.
           (unless settled
             (setq settled t)
             (niwa-transport-cancel-pending completion-key)
             (condition-case-unless-debug teardown-error (release-children)
               (error (niwa-diagnostic-message scope "Hook teardown failed: %S" teardown-error)))
             (when (buffer-live-p stdout-buffer) (kill-buffer stdout-buffer))
             (when (buffer-live-p stderr-buffer) (kill-buffer stderr-buffer))
             (niwa-hooks--log
              session
              (niwa-hooks--log-entry
               event event-plist handler 'cancelled
               :elapsed (- (float-time) start-time)
               :exit-status 'cancelled))
             (funcall callback 'cancelled)))
         (complete (status reason)
           (unless settled
             (setq settled t)
             (truncate-remote-stderr)
             (let* ((stdout (buffer-string-safe stdout-buffer))
                    (stderr (buffer-string-safe stderr-buffer))
                    (elapsed (- (float-time) start-time))
                    decision log-status)
               (pcase status
                 ('ok
                  (setq decision (niwa-hooks--parse-command-decision
                                  stdout))
                  (if (plist-get (niwa-hooks--safe-decision decision)
                                 :hook-error)
                      (progn
                        (setq log-status 'parse-error)
                        (setq detail (plist-get decision :hook-error))
                        (setq decision
                              (niwa-hooks--failure-decision
                               handler "Hook output was not valid JSON")))
                    (setq log-status 'ok)))
                 ('block
                  (setq log-status 'block)
                  (setq decision
                        (niwa-hooks--block-decision
                         event
                         (string-trim
                          (if (string-empty-p stderr) stdout stderr)))))
                 ('timeout
                  (setq log-status 'timeout)
                  (setq decision
                        (niwa-hooks--failure-decision
                         handler
                         (format "Hook timed out after %s seconds"
                                 timeout))))
                 (_
                  (setq log-status 'error)
                  (setq decision
                        (niwa-hooks--failure-decision
                         handler (or reason "Hook command failed")))))
               (niwa-hooks--log
                session
                (niwa-hooks--log-entry
                 event event-plist handler log-status
                :error detail
                 :elapsed elapsed
                 :exit-status status
                 :stdout-preview (substring stdout 0 (min 1000 (length stdout)))
                 :stderr-preview (substring stderr 0 (min 1000 (length stderr)))
                 :decision decision))
               (when (buffer-live-p stdout-buffer) (kill-buffer stdout-buffer))
               (when (buffer-live-p stderr-buffer) (kill-buffer stderr-buffer))
               (funcall callback decision))))
         (send-input ()
           ;; Readiness can arrive before make-process returns.  Do not send
           ;; until the returned handle and its deadline belong to this runner.
           (when (and stdin-ready input process (or (null timeout) timer)
                      (not settled) (not completion-requested))
             (let ((payload input))
               ;; Claim the write before yielding to a filter or cancellation.
               (setq input nil)
               (condition-case err
                   (progn
                     (process-send-string process payload)
                     (unless (or remote settled completion-requested)
                       (process-send-eof process)))
                 (error
                  (if (memq (process-status process) '(exit signal))
                      (process-exited process "")
                   (setq detail (error-message-string err))
                   (finish 'error "Hook command failed")))))))
         (receive-output (_proc chunk)
           (unless (or settled completion-requested (string-empty-p chunk))
             (if stdin-ready
                 (append-buffer-output stdout-buffer chunk 'stdout)
               ;; The exec'd wrapper acknowledges with one NUL byte.  Sending
               ;; earlier lets TRAMP's preceding shell read ahead into JSON
               ;; and discard it on exec, leaving the wrapper waiting forever.
               ;; A one-byte prefix cannot split across filter deliveries.
               (if (= (aref chunk 0) 0)
                   (progn
                     (setq stdin-ready t)
                     (append-buffer-output stdout-buffer (substring chunk 1)
                                           'stdout)
                     (send-input))
                 (append-buffer-output stdout-buffer chunk 'stdout)
                 (finish 'error "Remote hook did not acknowledge stdin")))))
         (continue-startup ()
           (when (or settled completion-requested)
             (throw 'hook-startup-done nil)))
         (process-exited (proc _event)
           (when (memq (process-status proc) '(exit signal))
             ;; A local stderr pipe is independent of the main process.  Its
             ;; final bytes may still be pending when this sentinel runs.
             ;; A surviving writer must not monopolize this sentinel, even
             ;; when the user disabled output truncation.
             ;; A drain that fails, or that a quit sent to a waiting worker
             ;; thread interrupts, must not keep the exit status from
             ;; `finish'.
             (unwind-protect
                 (let ((deadline (+ (float-time) 0.05)))
                   (while (and stderr-process (not stderr-truncated)
                               (not settled) (not completion-requested)
                               (< (float-time) deadline)
                               (ignore-errors
                                 (niwa-transport-accept-process-output
                                  stderr-process 0 nil t)))))
               (let ((code (process-exit-status proc)))
                 (cond
                  ((eq (process-status proc) 'signal)
                   (finish 'error (format "Hook terminated by signal %d" code)))
                  ((= code 0) (finish 'ok nil))
                  ((= code 2) (finish 'block nil))
                  (t (finish 'error
                             (format "Hook exited with status %s" code))))))))
         (finish (status reason)
           (unless (or settled completion-requested)
             ;; Keep the first terminal result, including while deferred.
             (setq completion-requested t)
             (condition-case-unless-debug teardown-error (release-children)
               (error (niwa-diagnostic-message scope "Hook teardown failed: %S" teardown-error)))
             ;; A local child's sentinel can run inside unrelated TRAMP I/O.
             ;; The next handler may be remote; keep cancellation live until
             ;; the transport owner can safely deliver this continuation.
             (if (niwa-transport-busy-p completion-path)
                 (unless (niwa-transport-run-when-idle
                          completion-key completion-path
                          (lambda () (complete status reason)) #'cancel)
                   (cancel))
               (complete status reason)))))
      (when request
        (niwa-request-push-canceller request #'cancel))
      (unwind-protect
          (catch 'hook-startup-done
            (continue-startup)
            (condition-case err
                (let ((environment
                       (niwa-hooks--command-process-environment
                        handler session))
                      process-command)
                  (continue-startup)
                  (setq input (concat (niwa-hooks--event-json
                                       (niwa-hooks--command-event-plist
                                        event-plist session)) "\n")
                        process-command
                        (niwa-hooks--command-process-command command remote))
                  (continue-startup)
                  (if remote
                      (with-current-buffer stderr-buffer
                        (add-hook 'after-change-functions
                                  #'cap-remote-stderr nil t))
                    (setq stderr-process
                          (make-pipe-process
                           :name "niwa-hook-stderr"
                           :buffer nil
                           :filter (lambda (_proc chunk)
                                     (append-buffer-output
                                      stderr-buffer chunk 'stderr))
                           :noquery t)))
                  (continue-startup)
                  (setq process
                        (let ((process-environment environment))
                          (make-process
                           :name "niwa-hook"
                           :buffer stdout-buffer
                           :filter #'receive-output
                           :stderr (or stderr-process stderr-buffer)
                           :command process-command
                           :connection-type 'pipe
                           :file-handler t
                           :noquery t
                           :sentinel (if remote #'ignore #'process-exited))))
                  ;; Emacs locks a process to the thread that created it and
                  ;; refuses a wait on it from any other.  A timer can start
                  ;; this hook inside a worker thread's wait, such as live
                  ;; Eval's, and the sentinel runs in whichever thread waits
                  ;; next; let either one read and reap the child.
                  (dolist (child (list process stderr-process))
                    (when (processp child) (set-process-thread child nil)))
                  (when remote
                    ;; TRAMP drains stderr after the supplied sentinel.
                    (add-function :after (process-sentinel process)
                                  #'process-exited)
                    (when (memq (process-status process) '(exit signal))
                      (funcall (process-sentinel process) process "")))
                  (continue-startup)
                  ;; Bound stdin writes once the child is running.
                  (when timeout
                    (setq timer
                          (run-at-time
                           timeout nil
                           (lambda () (finish 'timeout nil)))))
                  (continue-startup)
                  ;; TRAMP sends exec before installing our filter.  A yielding
                  ;; send can leave the acknowledgment in the default buffer.
                  (when (and remote (not stdin-ready))
                    (let ((pending (buffer-string-safe stdout-buffer)))
                      (unless (string-empty-p pending)
                        (with-current-buffer stdout-buffer (erase-buffer))
                        (receive-output process pending))))
                  (send-input))
              (error
               (setq detail (error-message-string err))
               (finish 'error "Hook command failed"))))
        ;; Acquisition can yield before assigning the returned handle.  Teardown
        ;; may already have run; collect those late resources without redelivery.
        (when (or settled completion-requested)
          (condition-case-unless-debug teardown-error (release-children)
            (error (niwa-diagnostic-message scope "Hook teardown failed: %S" teardown-error))))))))


;;
;;; Handler runner

(defun niwa-hooks--elisp-event-plist (event-plist handler)
  "Return EVENT-PLIST prepared for Elisp HANDLER.
Declarative handlers receive handler metadata; native hooks retain the
stable public event payload."
  (if (eq (plist-get handler :source) 'native)
      event-plist
    (plist-put (copy-sequence event-plist) :hook-handler handler)))

(defun niwa-hooks--run-elisp-handler
    (event handler event-plist session)
  "Run Elisp HANDLER for EVENT and return its decision."
  (let ((fn (plist-get handler :function)))
    (condition-case err
        (if (functionp fn)
            (let* ((decision (funcall fn
                                      (niwa-hooks--elisp-event-plist
                                       event-plist handler)))
                   (normalized (niwa-hooks--normalize-decision
                                decision)))
              (if-let* ((reason (plist-get normalized :hook-error)))
                  (progn
                    (niwa-hooks--log
                     session
                     (niwa-hooks--log-entry
                      event event-plist handler 'error :error reason))
                    (niwa-hooks--failure-decision
                     handler "Hook returned an invalid decision"))
                (niwa-hooks--log
                 session
                 (niwa-hooks--log-entry
                  event event-plist handler 'ok :decision decision))
                normalized))
          (let ((reason (format "Unknown hook function: %s"
                                (niwa--bounded-print fn))))
            (niwa-hooks--log
             session
             (niwa-hooks--log-entry
              event event-plist handler 'error :error reason))
            (niwa-hooks--failure-decision handler "Hook function is not defined")))
      (error
       (let ((reason (error-message-string err)))
         (niwa-hooks--log
          session
          (niwa-hooks--log-entry
           event event-plist handler 'error :error reason))
         (niwa-hooks--failure-decision handler "Hook function failed"))))))

(defun niwa-hooks--run-handlers
    (event handlers event-plist session request decision callback
           &optional dispatch-buffer context-handlers)
  "Run HANDLERS for EVENT serially, then call CALLBACK."
  (if (and dispatch-buffer
           (buffer-live-p dispatch-buffer)
           (not (eq (current-buffer) dispatch-buffer)))
      (with-current-buffer dispatch-buffer
        (niwa-hooks--run-handlers
         event handlers event-plist session request decision callback
         dispatch-buffer context-handlers))
    (if (or (null handlers)
            (niwa-hooks-terminal-decision-p decision event))
        (progn
          (when (and decision context-handlers)
            (puthash decision context-handlers
                     niwa-hooks--context-handler-table))
          (funcall callback decision))
      (let* ((handler (car handlers))
             (handler-span
              (and session
                   (niwa-telemetry-detailed-p session)
                   (niwa-telemetry-start
                    session 'hook-handler-lifecycle
                    :hook-event event
                    :handler-id (niwa-hooks--telemetry-handler-id handler)
                    :handler-type (plist-get handler :type)
                    :handler-source (plist-get handler :source)))))
        (cl-labels
            ((advance (handler-decision)
               (if (eq handler-decision 'cancelled)
                   ;; The request is being torn down: settle the spans and
                   ;; the event, but run no further handler.
                   (progn
                     (when handler-span
                       (niwa-telemetry-finish
                        handler-span :outcome 'cancelled))
                     (funcall callback 'cancelled))
               (let* ((context
                       (niwa-hooks-additional-context-string
                        handler-decision event))
                      (contribution
                       (niwa-hooks--context-contribution
                        handler handler-decision))
                      (next (niwa-hooks-merge-decisions
                             decision handler-decision))
                      (next-context-handlers
                       (if contribution
                           (append context-handlers (list contribution))
                         context-handlers))
                      (next-plist
                       (niwa-hooks--apply-decision-to-event-plist
                        event event-plist next)))
                 (when handler-span
                   (niwa-telemetry-finish
                    handler-span
                    :outcome
                    (if (niwa-hooks--decision-blocking-p handler-decision)
                        'blocked
                      'continued)
                    :context-chars (and context (length context))
                    :context-deduplicated nil))
                 (niwa-hooks--run-handlers
                  event (cdr handlers) next-plist session request next callback
                  dispatch-buffer next-context-handlers)))))
          (pcase (plist-get handler :type)
            ('elisp
             (advance
              (niwa-hooks--run-elisp-handler
               event handler event-plist session)))
            ('command
             (let* ((plugin-root (plist-get handler :plugin-root))
                    (cwd (and plugin-root
                              (or (plist-get event-plist :cwd)
                                  (and session (niwa-session-working-directory session)))))
                    (prepared (niwa-hooks-prepare-command
                               handler event-plist
                               (and cwd (niwa-execution-target-same-path-domain-p plugin-root cwd) cwd))))
               (if (consp prepared)
                 ;; Ignored like an untrusted config, also when the
                 ;; memoized rules predate the script change.
                 (let ((refusal prepared))
                   (if-let* ((plugin (and (eq (plist-get handler :source)
                                              'plugin)
                                          (plist-get handler :plugin-name))))
                       (niwa--warn-once
                        (niwa-diagnostic-scope session)
                        (list 'hooks-script-untrusted refusal)
                        "Plugin %s hook script %s is not consented (%s); \
ignoring until /plugin hooks %s on"
                        plugin (car refusal) (cdr refusal) plugin)
                     (niwa--warn-once
                      (niwa-diagnostic-scope session)
                      (list 'hooks-script-untrusted refusal)
                      "Project hook script %s is not trusted (%s); \
ignoring until M-x niwa-hooks-trust-project"
                      (car refusal) (cdr refusal)))
                   (advance nil))
               (condition-case err
                   (niwa-hooks--run-command-handler
                    event (plist-put (copy-sequence handler) :command prepared)
                    event-plist session request #'advance)
                 (niwa-execution-target-error
                  (let ((reason (error-message-string err)))
                    (niwa-hooks--log
                     session
                     (niwa-hooks--log-entry
                      event event-plist handler 'error :error reason))
                    ;; Raw text names hosts and paths: log it, never show the model.
                    ;; One message covers foreign and unknown origins alike.
                    (advance (niwa-hooks--block-decision
                              event "Hook command could not be matched to this execution host"))))))))
            (_ (advance nil))))))))

(defun niwa-hooks-run-tool-event
    (event event-plist callback context session workspace request invocation)
  "Run hook EVENT with EVENT-PLIST in CONTEXT's live dispatch buffer.

CALLBACK, SESSION, WORKSPACE, REQUEST, and INVOCATION are forwarded to
the hook runner, with CONTEXT's `:skill-hook-rules', which apply to
this call only."
  (let ((buffer (plist-get context :buffer))
        (scoped (plist-get context :skill-hook-rules)))
    (if (buffer-live-p buffer)
        (with-current-buffer buffer
          (niwa-hooks-run-event
           event event-plist callback session workspace request invocation
           scoped))
      (niwa-hooks-run-event
       event event-plist callback session workspace request invocation
       scoped))))

(defun niwa-hooks-run-event
    (event event-plist callback
           &optional session workspace request invocation scoped-rules)
  "Run hooks for EVENT and call CALLBACK with merged decision.

EVENT-PLIST is the stable niwa event payload passed to Elisp hooks
and serialized to JSON for command hooks.  CALLBACK receives nil or a
decision plist.  SCOPED-RULES, a preparing skill's hooks, join this
run only, innermost."
  (let* ((event (niwa-hooks--event-symbol event))
         (session (or session
                      niwa--session))
         (workspace (or workspace
                        (and session (niwa-session-workspace session))))
         (request (or request
                      niwa--current-request))
         (invocation (or invocation
                         niwa--agent-invocation))
         (dispatch-buffer (current-buffer)))
    (if (null event)
        (funcall callback nil)
      (let* ((payload (plist-put (copy-sequence event-plist)
                                 :hook-event-name event))
             (rules (append (niwa-hooks-effective-rules
                             session workspace request invocation)
                            scoped-rules))
             (handlers (niwa-hooks--handlers-for-event
                        event payload rules))
             (telemetry-span
              (when (and session
                         (or handlers
                             (niwa-telemetry-detailed-p session)))
                (niwa-telemetry-start
                 session 'hook-event
                 :hook-event event
                 :handler-count (length handlers))))
             (settled nil)
             (slow-surfaced nil)
             (slow-echoed nil)
             (progress-lease (and handlers
                                  (niwa-hooks--progress-snapshot)))
             (progress-owner (gensym "hook-progress-"))
             slow-timer)
        (cl-labels
            ((finish (decision)
               (unless settled
                 (setq settled t)
                 (unless (eq decision 'cancelled)
                   (setq decision
                         (niwa-hooks-sanitize-final-decision
                          event decision (niwa-diagnostic-scope session))))
	         (when telemetry-span
	           (niwa-telemetry-finish
	            telemetry-span
	            :outcome
	            (cond
	             ((eq decision 'cancelled) 'cancelled)
	             ((niwa-hooks--decision-blocking-p decision)
	              'blocked)
	             (t 'continued))
	            :context-chars
	            (when-let* (((not (eq decision 'cancelled)))
	                        (context
	                         (niwa-hooks-additional-context-string
	                          decision event)))
	              (length context))))
	         (when (timerp slow-timer)
	           (cancel-timer slow-timer))
                 ;; The slow notice is a bare echo message that
                 ;; would otherwise linger indefinitely and read
                 ;; as a hang after the hook completes.
                 (when slow-echoed
                   (niwa-hooks--surface
                    (format "%s hook finished"
                            (niwa-hooks-event-display-name
                             event))))
                 (when slow-surfaced
                   (let ((restored
                          (niwa-hooks--restore-progress
                           progress-lease slow-surfaced)))
                     (when session
                       (niwa-telemetry-record
                        session 'hook-slow-status-released
                        :hook-event event
                        :handler-count (length handlers)
                        :restored (and restored t)))))
                 ;; A cancelled event belongs to a request being
                 ;; torn down: nothing to surface, and the caller's
                 ;; continuation must not run.
                 (cond
                  ((eq decision 'cancelled) nil)
                  ((buffer-live-p dispatch-buffer)
                   (with-current-buffer dispatch-buffer
	             (niwa-hooks--surface-final-decision
	              event session decision)
	             (funcall callback decision)))
                  (t
                   (niwa-hooks--surface-final-decision
                    event session decision)
                   (funcall callback decision))))))
          (when (and niwa-hooks-slow-threshold
                     handlers)
            (setq slow-timer
                  (run-at-time
                   niwa-hooks-slow-threshold nil
                   (lambda ()
                     (unless settled
                       (setq slow-echoed t)
                       (niwa-hooks--surface
                        (format "%s hook still running..."
                                (niwa-hooks-event-display-name event)))
                       (when-let* ((token
                                    (niwa-hooks--claim-progress
                                     progress-lease
                                     (format "Running %s hook..."
                                             (niwa-hooks-event-display-name
                                              event))
                                     progress-owner)))
                         (setq slow-surfaced token)
                         (when session
                           (niwa-telemetry-record
                            session 'hook-slow-status-acquired
                            :hook-event event
                            :handler-count (length handlers)
                            :threshold-ms
                            (round (* 1000 niwa-hooks-slow-threshold))))))))))
          (niwa-hooks--run-handlers
           event handlers payload session
           ;; Terminal hooks retain the request's rule layer above, but
           ;; outlive its teardown and are bounded by their own timeout.
           (unless (memq event '(Stop StopFailure SessionEnd)) request)
           nil #'finish
           dispatch-buffer))))))

;;;###autoload
(defun niwa-hooks-run-dry
    (&optional event event-plist session workspace request invocation)
  "Return a dry-run description of hooks that would run for EVENT.

EVENT-PLIST is matched exactly like `niwa-hooks-run-event', but no
native function, Elisp handler, or command handler is executed.

SESSION, WORKSPACE, REQUEST, and INVOCATION supply the context under
inspection.

Interactively, prompt for an event and optional matcher target, then
display the dry-run result."
  (interactive)
  (let* ((interactive-p (called-interactively-p 'interactive))
         (event
          (or (niwa-hooks--event-symbol event)
              (intern
               (completing-read
                "Hook event: "
                (mapcar #'symbol-name niwa-hooks--events)
                nil t))))
         (target-key (niwa-hooks--target-key-for-event event))
         (target
          (and interactive-p
               target-key
               (read-string
                (format "%s matcher target (empty for all): "
                        (substring (symbol-name target-key) 1)))))
         (event-plist
          (copy-sequence
           (or event-plist
               (and target-key
                    target
                    (not (string-empty-p target))
                    (list target-key target))
               nil)))
         (session (or session
                      niwa--session))
         (workspace (or workspace
                        (and session (niwa-session-workspace session))))
         (request (or request
                      niwa--current-request))
         (invocation (or invocation
                         niwa--agent-invocation))
         (payload (plist-put event-plist :hook-event-name event))
         (rules (niwa-hooks-effective-rules
                 session workspace request invocation))
         (handlers (niwa-hooks--handlers-for-event event payload rules))
         (result
          (list :event event
                :payload payload
                :matcher-target (niwa-hooks--matcher-target event payload)
                :handlers (niwa--diagnostic-value handlers)
                :handler-count (length handlers))))
    (when interactive-p
      (niwa-report-show
       "*niwa hook dry-run*"
       (list :title "Hook dry-run" :identity session
             :sections
             (list (list :id 'match :title "Match"
                         :body (niwa-report-fields
                                (list "Event" event)
                                (list "Matcher target" (plist-get result :matcher-target))
                                (list "Handlers" (plist-get result :handler-count))))
                   (list :id 'record :title "Exact dry-run record"
                         :body (pp-to-string result) :mode 'emacs-lisp-mode)))))
    result))

;;;###autoload
(defun niwa-hooks-list (&optional session)
  "Display effective hooks for SESSION or current buffer."
  (interactive)
  (let* ((session (or session niwa--session))
         (workspace (and session (niwa-session-workspace session)))
         (rules (niwa-hooks-effective-rules session workspace)))
    (niwa-report-show
     "*niwa hooks*"
     (list :title "Effective hooks" :identity session
           :sections (list (list :id 'rules :title "Effective rule records"
                                 :body (pp-to-string rules) :mode 'emacs-lisp-mode))))))

(provide 'niwa-hooks)
;;; niwa-hooks.el ends here
