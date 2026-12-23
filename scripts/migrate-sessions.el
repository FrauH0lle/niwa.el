;;; migrate-sessions.el --- Explicit stepwise persisted-state migration -*- lexical-binding: t -*-

;;; Commentary:
;; Point this script at a closed local session, project, or sessions directory,
;; or give `--user' for the user-level state.  It uses explicit adjacent format
;; steps outside the runtime loader.  The chain starts at `v0.6.0', whose data
;; files end in `.el'; the current format stores Lisp data as `.eld'.  Each
;; changed session is validated in a private staging copy before replacing its
;; original; the original stays in a hidden sibling backup directory.  Current
;; sessions are untouched.  A project directory also migrates its workspace
;; state; `--user' renames the state under `niwa-user-dir' and the XDG state
;; directory.  Keep niwa closed throughout migration.
;; Run from the repository root:
;; npx @emacs-eask/cli emacs --batch -L . -l scripts/migrate-sessions.el \
;;   -f niwa-migrate-session-main -- SESSION-OR-PROJECT-DIRECTORY
;; Pass `--user' instead of the directory for the user-level state.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'niwa-implementation-policy)
(require 'niwa-plugin-registry)
(require 'niwa-structs)
(require 'niwa-session-codec)
(require 'niwa-session-publication)
(require 'niwa-history-search)
(require 'niwa-selection)
(require 'niwa-session-artifacts)
(require 'niwa-session-output)
(require 'niwa-session-seal)
(require 'niwa-resource)
(require 'niwa-tool-render-data)
(require 'niwa-collaboration-projection)
(require 'niwa-transcript-audit)
(require 'niwa-journal-capture)
(require 'niwa-workspace-schedule)

;; `niwa-prompt-index'
(autoload 'niwa-prompt-index-seal "niwa-prompt-index")
(autoload 'niwa-session-artifacts-update-prompt-index "niwa-prompt-index")

(defvar niwa-migrate-session--progress nil
  "Non-nil for command-line progress on standard error.")

(defun niwa-migrate-session--read (file)
  "Read one literal plist from FILE, refusing circular or trailing data."
  (with-temp-buffer
    (insert-file-contents file)
    (let* ((read-circle t)
           (value (read (current-buffer)))
           (pending (list (cons nil value)))
           (visited (make-hash-table :test #'eq))
           keys)
      ;; Native sidecars share objects using #N=/#N#.  Permit sharing, but
      ;; reject actual cycles before copying or validating nested metadata.
      (while pending
        (pcase-let* ((`(,done . ,object) (pop pending)))
          (when (or (consp object) (vectorp object))
            (cond
             (done (puthash object 'done visited))
             ((eq (gethash object visited) 'visiting) (error "Cyclic metadata in %s" file))
             ((not (gethash object visited))
              (puthash object 'visiting visited)
              (push (cons t object) pending)
              (if (consp object)
                  (progn (push (cons nil (cdr object)) pending)
                         (push (cons nil (car object)) pending))
                (mapc (lambda (item) (push (cons nil item) pending)) object)))))))
      (unless (and (proper-list-p value) (cl-evenp (length value)))
        (error "Invalid metadata plist: %s" file))
      (cl-loop for (key _value) on value by #'cddr do
               (unless (and (keywordp key) (not (memq key keys)))
                 (error "Invalid or duplicate metadata key in %s" file))
               (push key keys))
      (forward-comment (point-max))
      (unless (eobp) (error "Trailing metadata in %s" file))
      value)))

(defun niwa-migrate-session--write (file value)
  "Write literal VALUE to FILE in the private destination copy."
  (let ((coding-system-for-write 'utf-8-unix)
        (print-length nil) (print-level nil) (print-circle t) (print-quoted t))
    (with-temp-file file (prin1 value (current-buffer)) (insert "\n"))))

(defun niwa-migrate-session--hash (file)
  "Return the SHA-256 of FILE's exact bytes."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

(define-error 'niwa-migrate-session-unconvertible
  "Session has nothing this converter reads")

(defun niwa-migrate-session--v0.7.0-sidecar (data)
  "Add an empty late-delivery receipt to DATA unless one is already recorded."
  (plist-put data :latest-late-delivery (plist-get data :latest-late-delivery)))

(define-error 'niwa-migrate-invalid-permission-policy
  "Cannot migrate an unknown permission policy")

(defun niwa-migrate--v0.8.0-policy (policy)
  "Remove the retired permission mode from POLICY.
Return POLICY itself when no conversion is needed."
  (if (not (and (plistp policy) (plist-member policy :permission-mode)))
      policy
    (unless (and (= 1 (cl-loop for (key _) on policy by #'cddr count (eq key :permission-mode)))
                 (memq (plist-get policy :permission-mode) '(ask edits full-auto)))
      (signal 'niwa-migrate-invalid-permission-policy nil))
    (let ((converted (copy-sequence policy)))
      (cl-remf converted :permission-mode)
      (condition-case err
          (or (niwa-implementation-policy-validate converted)
              (error "Missing implementation policy"))
        (error (signal 'niwa-migrate-invalid-permission-policy (list (error-message-string err))))))))

(defun niwa-migrate-session--v0.8.0-sidecar (data)
  "Convert the stored Goal policy in DATA to the v0.9.0 shape."
  (when-let* ((goal (plist-get data :goal))
              ((listp goal))
              (policy (plist-get goal :implementation-policy))
              (converted (niwa-migrate--v0.8.0-policy policy))
              ((not (eq policy converted))))
    (setq data (plist-put data :goal (plist-put (copy-sequence goal) :implementation-policy converted))))
  data)

(defun niwa-migrate-session--execution-metadata (data)
  "Return only queued execution metadata from root and agent mailboxes in DATA."
  (cl-loop for mailbox in (cons (plist-get data :messages)
                                (mapcar (lambda (entry) (plist-get entry :mailbox))
                                        (plist-get data :agent-registry)))
           append (cl-loop for message in mailbox
                           when (eq (plist-get message :type) 'EXECUTION)
                           collect (plist-get message :meta))))

(defconst niwa-migrate-session--v0.9.0-inspections
  '(("ListSkills" . skills) ("ToolSearch" . tools) ("TaskList" . tasks)
    ("GetGoal" . goal) ("ListAgents" . agents) ("ListExecutions" . executions)
    ("SubscriptionUsage" . quotas) ("InboxLookup" . inbox) ("EmacsManual" . info))
  "Retired Niwa tools and the inspection families they authorized.")

(defun niwa-migrate-session--v0.9.0-path (path)
  "Return the inspection family replacing an exact Niwa tool PATH, or nil."
  (pcase path
    (`("niwa" ,name) (cdr (assoc name niwa-migrate-session--v0.9.0-inspections)))))

(defun niwa-migrate-session--v0.9.0-spec (spec native)
  "Convert a frozen role SPEC using NATIVE paths to disambiguate short names."
  (pcase spec
    (`(:discoverable ,inner)
     (list :discoverable (niwa-migrate-session--v0.9.0-spec inner native)))
    (_
     (let* ((name (pcase spec
                    (`(:tool ,tool . ,_) tool)
                    ((pred symbolp) spec)))
            (short (and (or (symbolp name) (stringp name))
                        (assoc-string name niwa-migrate-session--v0.9.0-inspections)))
            (family (if short
                        (when (or (member (list "niwa" (car short)) native)
                                  (not (cl-find (car short) native :key #'cadr :test #'equal)))
                          (cdr short))
                      (niwa-migrate-session--v0.9.0-path name))))
       (if family (list :inspect family) spec)))))

(defun niwa-migrate-session--v0.9.0-sidecar (data)
  "Update frozen roles and leave unproved exchanges in DATA uncitable."
  (cl-remf data :agent-types-snapshot)
  (dolist (entry (plist-get data :agent-registry))
    (let* ((config (plist-get entry :configuration))
           (agent (plist-get config :agent))
           (recipes (plist-get agent :reminders))
           (native (assq 'gptel-tools (plist-get config :request-locals)))
           (specs (cl-loop for spec in (plist-get agent :tools)
                           collect (niwa-migrate-session--v0.9.0-spec spec (cdr native)))))
      ;; A default child can inherit native tools only in its provider snapshot.
      (when native
        (setcdr native
                (cl-loop for path in (cdr native)
                         for family = (niwa-migrate-session--v0.9.0-path path)
                         if family do (cl-pushnew (list :inspect family) specs :test #'equal)
                         else collect path)))
      (setf (plist-get agent :tools) specs)
      (when (and (proper-list-p recipes) (member '(agent-listing-delta) recipes))
        (setf (plist-get agent :reminders) (remove '(agent-listing-delta) recipes)))))
  ;; A fork point can predate Save As.  Old copies have no grant boundary.
  (when (plist-get data :history-copy-boundary)
    (error "Unexpected history copy boundary in old sidecar"))
  ;; Keep guest paths and queued text, never promote legacy file intent.
  (dolist (entry (append (plist-get data :pending-follow-ups) (plist-get data :pending-steering)))
    (when (plist-member entry :submissions) (error "Unexpected old submission proof")))
  (dolist (entry (plist-get data :prompt-index))
    (dolist (prompt (cdr entry))
      (when (plist-member prompt :attachments) (error "Unexpected old attachment proof"))
      (when (plist-member prompt :exchange-id)
        (error "Unexpected exchange identity in old sidecar"))))
  (when (plist-get data :output-bindings) (error "Unexpected old output proof"))
  (dolist (meta (niwa-migrate-session--execution-metadata data))
    (when-let* ((path (plist-get meta :output-path)))
      (setf (plist-get meta :output-path) nil)
      (nconc meta (list :unverified-output-path path))))
  (plist-put data :output-bindings nil))

(defconst niwa-migrate-session--v0.10.0-tool-identities
  '((("niwa" "Agent") . ("niwa" "agent-start"))
    (("niwa" "InterruptAgent") . ("niwa" "interrupt-turn"))
    (("niwa" "SendMessage") . ("niwa" "send-message"))
    (("niwa" "WaitAgent") . ("niwa" "wait-for-mail"))
    (("niwa-web" "WebFetch") . ("niwa" "web-fetch"))
    (("niwa-web" "WebSearch") . ("niwa" "web-search"))
    (("niwa" "Read") . ("niwa" "read"))
    (("niwa" "Glob") . ("niwa" "glob"))
    (("niwa" "Grep") . ("niwa" "grep"))
    (("niwa" "EmacsDescribe") . ("niwa" "emacs-describe"))
    (("niwa" "EmacsFind") . ("niwa" "emacs-find"))
    (("niwa" "Imenu") . ("niwa" "imenu"))
    (("niwa" "Treesitter") . ("niwa" "tree-sitter"))
    (("niwa" "XrefDefinitions") . ("niwa" "xref-definitions"))
    (("niwa" "XrefReferences") . ("niwa" "xref-references"))
    (("niwa" "SharedCreate") . ("niwa" "artifact-create"))
    (("niwa" "SharedEdit") . ("niwa" "artifact-edit"))
    (("niwa" "SharedSaveImage") . ("niwa" "artifact-save-image"))
    (("niwa" "Delegate") . ("niwa" "delegate"))
    (("niwa" "Inbox") . ("niwa" "inbox"))
    (("niwa" "Outbox") . ("niwa" "outbox"))
    (("niwa" "Eval") . ("niwa" "eval"))
    (("niwa" "ApplyPatch") . ("niwa" "apply-patch"))
    (("niwa" "Bash") . ("niwa" "bash"))
    (("niwa" "Monitor") . ("niwa" "monitor"))
    (("niwa" "WriteStdin") . ("niwa" "execution-io"))
    (("niwa" "StopExecution") . ("niwa" "execution-stop"))
    (("niwa" "Skill") . ("niwa" "skill"))
    (("niwa" "TaskWrite") . ("niwa" "task-write"))
    (("niwa" "CreateGoal") . ("niwa" "goal-create"))
    (("niwa" "UpdateGoal") . ("niwa" "goal-update"))
    (("niwa" "Ask") . ("niwa" "ask"))
    (("niwa" "Notify") . ("niwa" "notify"))
    (("niwa" "Schedule") . ("niwa" "schedule"))
    (("niwa" "NoteWrite") . ("niwa" "note-write")))
  "Exact ((OLD-CATEGORY OLD-NAME) . (NEW-CATEGORY NEW-NAME)) mappings.
Only structured references migrate, never historical calls or free text.")

(defun niwa-migrate-session--v0.10.0-path (name native &optional selector)
  "Resolve NAME against frozen NATIVE paths, protecting SELECTOR bindings."
  (let* ((table niwa-migrate-session--v0.10.0-tool-identities)
         (short (if (symbolp name) (symbol-name name) name)))
    (if (not (stringp short)) (cdr (assoc name table))
      ;; Deferred tools can lack a native path.  A saved binding wins.
      (let* ((paths (delete-dups (cl-loop for path in native when (equal short (cadr path)) collect path)))
             (old (cl-find short table :key #'cadar :test #'equal))
             ;; New built-ins take precedence over a foreign short name.
             (collision (and selector (cl-find short table :key #'caddr :test #'equal))))
        (when (or (and collision (not (length= paths 1)))
                  (and (cdr paths) (member (car old) paths)))
          (error "Ambiguous frozen tool name %s; qualify the selector before migration" short))
        (cond (collision (car paths))
              ((or (null paths) (equal (car old) (car paths))) (cdr old)))))))

(defun niwa-migrate-session--v0.10.0-spec (spec native)
  "Qualify a renamed frozen SPEC against its original NATIVE paths."
  (pcase spec
    (`(:discoverable ,inner)
     (list :discoverable (niwa-migrate-session--v0.10.0-spec inner native)))
    ((or 'read 'eval) spec)
    (_
     (let* ((name (pcase spec
                    (`(:tool ,tool . ,_) tool)
                    ((pred symbolp) spec)))
            (new (and name (niwa-migrate-session--v0.10.0-path name native t))))
       (if new (append (list :tool new) (and (consp spec) (cddr spec))) spec)))))

(defun niwa-migrate-session--v0.10.0-matcher (matcher bindings)
  "Update frozen tool MATCHER using BINDINGS, refusing lost guards."
  (cl-flet ((rename (name) (or (cadr (niwa-migrate-session--v0.10.0-path name bindings)) name)))
    (cond
     ((and matcher (symbolp matcher)) (intern (rename (symbol-name matcher))))
     ((and (stringp matcher) (string-match-p "\\`[[:alnum:]_-]+\\(?:|[[:alnum:]_-]+\\)*\\'" matcher))
      (mapconcat #'rename (split-string matcher "|") "|"))
     ((and (stringp matcher) (not (equal matcher "*")))
      ;; Old regexp matching inherited case folding.  Do not guess edits
      ;; to user patterns, or let a previously guarded call bypass them.
      (dolist (path (append bindings (mapcar #'car niwa-migrate-session--v0.10.0-tool-identities)))
        (let ((old (cadr path)) (new (cadr (or (niwa-migrate-session--v0.10.0-path path nil) path))))
          (when (and (let ((case-fold-search t)) (string-match-p matcher old))
                     (not (let ((case-fold-search nil)) (string-match-p matcher new))))
            (error "Review frozen tool regexp %S before migration: would stop protecting %s" matcher old))))
      matcher)
     (t matcher))))

(defconst niwa-migrate-session--v0.10.0-groups
  '((agents "Agent" "InterruptAgent" "SendMessage" "WaitAgent")
    (code "XrefReferences" "XrefDefinitions" "Imenu" "Treesitter")
    (edit "ApplyPatch" "SharedCreate" "SharedEdit" "SharedSaveImage")
    (reviewed-edit "ApplyPatch")
    (elisp "EmacsDescribe" "EmacsFind")
    (eval "Bash" "Monitor" "WriteStdin" "StopExecution" "Eval")
    (notes "NoteWrite") (read "Read" "Glob" "Grep") (tasks "TaskWrite")
    (util "Ask" "Delegate" "Inbox" "CreateGoal" "UpdateGoal" "Schedule" "Skill")
    (web "WebFetch" "WebSearch"))
  "Built-in group membership when the role was frozen, not today's registry.")

(defun niwa-migrate-session--v0.10.0-sidecar (data)
  "Rename structured role grants, native tools and rewind keys in DATA."
  (dolist (turn (plist-get data :untracked-effects))
    (dolist (effect (cdr turn))
      (when (member (car effect) '("Bash" "Eval"))
        (setcar effect (downcase (car effect))))))
  (dolist (entry (plist-get data :agent-registry))
    (let* ((config (plist-get entry :configuration))
           (agent (plist-get config :agent))
           (native (assq 'gptel-tools (plist-get config :request-locals)))
           (bindings (cdr native)))
      ;; Tool hooks also guard deferred children absent from the native offer.
      (dolist (spec (plist-get agent :tools))
        (pcase (if (eq (car-safe spec) :discoverable) (cadr spec) spec)
          (`(:tool (,(and category (pred stringp)) ,name) . ,_)
           (push (list category name) bindings))
          ((or `(:group ,group) (and (pred symbolp) group))
           (dolist (name (alist-get group niwa-migrate-session--v0.10.0-groups))
             (push (car (cl-find name niwa-migrate-session--v0.10.0-tool-identities
                                 :key #'cadar :test #'equal)) bindings)))))
      (dolist (rule (plist-get agent :hook-rules))
        (when (memq (car rule) '(PreToolUse PermissionDenied PostToolUse PostToolUseFailure))
          (dolist (group (cdr rule))
            (when-let* ((matcher (plist-get group :matcher)))
              (setf (plist-get group :matcher)
                    (niwa-migrate-session--v0.10.0-matcher matcher bindings))))))
      (when (plist-get agent :tools)
        (setf (plist-get agent :tools)
              (cl-loop for spec in (plist-get agent :tools)
                       collect (niwa-migrate-session--v0.10.0-spec spec (cdr native)))))
      (when native
        (setcdr native (cl-loop for path in (cdr native)
                                collect (or (cdr (assoc path niwa-migrate-session--v0.10.0-tool-identities))
                                            path))))))
  data)

(defun niwa-migrate--v0.11.0-preset (name &optional note)
  "Return the replacement for built-in NAME, or nil to keep it.
Only note settings and session metadata used the NOTE marker."
  (pcase name
    ((or 'niwa-implement 'niwa-lean) 'niwa-standard)
    ('niwa-bash 'niwa-minimal)
    ('niwa-note (and note 'niwa-standard))))

(defun niwa-migrate-session--v0.11.0-sidecar (data)
  "Migrate DATA's base preset and retire ToolCall without granting live Eval."
  (dolist (entry (plist-get data :agent-registry))
    (let* ((config (plist-get entry :configuration))
           (agent (plist-get config :agent))
           (native (assq 'gptel-tools (plist-get config :request-locals)))
           (path '("niwa" "ToolCall"))
           (builtin (member path (cdr native))))
      (when (plist-get agent :tools)
        (setf (plist-get agent :tools)
              (cl-loop for spec in (plist-get agent :tools)
                       for inner = (if (eq (car-safe spec) :discoverable) (cadr spec) spec)
                       for name = (if (eq (car-safe inner) :tool) (cadr inner) inner)
                       ;; Bare symbols may name custom groups, not individual tools.
                       unless (or (equal name path)
                                  (and builtin (eq (car-safe inner) :tool)
                                       (member name '("ToolCall" ToolCall))))
                       collect spec)))
      (when native (setcdr native (remove path (cdr native))))))
  (let ((name (plist-get data :preset-name)))
    (when (and (eq name 'niwa-note) (not (plist-get data :forked-from-session-id))
               (not (plist-get data :note-conversation)))
      (setq data (plist-put data :note-conversation t)))
    (when-let* ((new (niwa-migrate--v0.11.0-preset name t)))
      (setq data (plist-put data :preset-name new))))
  data)

(defun niwa-migrate-session--v0.12.0-sidecar (data)
  "Keep existing sessions in DATA on the user retention policy."
  (plist-put data :origin 'user))

(defun niwa-migrate-session--v0.13.0-guidance (configuration)
  "Update the exact frozen built-in Eval suffix of eligible CONFIGURATION."
  (when-let* (((eq (plist-get configuration :context-editing) t))
              (agent (plist-get configuration :agent))
              (prompt (plist-get agent :system-prompt))
              ((stringp prompt)))
    ;; The hashes pin the shipped sections including the engine-specific tail.
    (dolist (spec
             '((736 . "627967d53ba7706d0e7704c664d94e94de4d1752ece82c276ab415df4540c268")
               (690 . "7338380f446f14e8e12d92dfb811cc95d0d678ea04a64410ba9490bc85973dbb")
               (706 . "f33c078db270ba173260449218e82a21e04c2b6caea8a3694b78b8da8e189554")))
      (let ((start (- (length prompt) (car spec))))
        (when (and (or (zerop start) (and (>= start 2) (equal (substring prompt (- start 2) start) "\n\n")))
                   (equal (secure-hash 'sha256 (substring prompt start)) (cdr spec)))
          (setf (plist-get agent :system-prompt)
                (concat (substring prompt 0 start)
                        (string-replace "your completed tool exchanges."
                                        "your conversation through the last request, including the current question but not the system prompt or current state reminders."
                                        (string-replace
                                         "There are no automatic summaries; oversized requests stop before sending."
                                         "A request over the limit gets one automatic summary as a last resort and stops before sending if it still does not fit."
                                         (substring prompt start))))))))))

(defvar niwa-migrate-session--directory nil
  "Session directory being migrated, which names its execution target.")

(defun niwa-migrate-session--v0.13.0-sidecar (data)
  "Seed checkout ancestry, reset delivery bases and index DATA by publication.
Record the canonical working directory only while a local checkout exists.
Drop the retired child-process confinement and ToolCall audit fields."
  (dolist (entry (plist-get data :agent-registry))
    (niwa-migrate-session--v0.13.0-guidance (plist-get entry :configuration)))
  (dolist (entry (plist-get data :workspace-instruction-hashes)) (setcdr entry nil))
  (setf (plist-get data :ancestor-checkout-roots)
        (when-let* ((source (plist-get data :worktree-source-root)))
          (list (file-name-as-directory (or (file-remote-p source 'localname 'never) source)))))
  ;; A local session directory inside the saved root proves a local checkout;
  ;; an absolute sessions directory may hold a remote workspace's sessions.
  (when-let* ((directory niwa-migrate-session--directory)
              ((not (file-remote-p directory)))
              (root (plist-get (plist-get data :workspace) :target-native-root))
              ((string-prefix-p (file-name-as-directory (expand-file-name root))
                                (expand-file-name directory)))
              (cwd (plist-get data :working-directory))
              ((stringp cwd))
              ((file-directory-p cwd)))
    (setq data (plist-put data :canonical-working-directory
                          (file-name-as-directory (file-truename cwd)))))
  (cl-remf data :sandbox-mode)
  (cl-remf data :ptc-checkpoints)
  (plist-put data :source-index 'manifest))

(defconst niwa-migrate-session--steps
  '(("v0.6.0" "v0.7.0" identity niwa-migrate-session--v0.6.0-layout)
    ("v0.7.0" "v0.8.0" niwa-migrate-session--v0.7.0-sidecar)
    ("v0.8.0" "v0.9.0" niwa-migrate-session--v0.8.0-sidecar)
    ("v0.9.0" "v0.10.0" niwa-migrate-session--v0.9.0-sidecar nil niwa-migrate-session--v0.9.0-backfill)
    ("v0.10.0" "v0.11.0" niwa-migrate-session--v0.10.0-sidecar)
    ("v0.11.0" "v0.12.0" niwa-migrate-session--v0.11.0-sidecar)
    ("v0.12.0" "v0.13.0" niwa-migrate-session--v0.12.0-sidecar)
    ("v0.13.0" "v0.14.0" niwa-migrate-session--v0.13.0-sidecar))
  "Ordered (SOURCE TARGET FUNCTION [LAYOUT BACKFILL]) format steps.
Each FUNCTION takes one sidecar plist.  An optional LAYOUT converts a
session's file names: called with a directory it returns the planned renames,
and with APPLY non-nil it performs them in that directory, a private copy.  It
plans nothing for a later layout.  Layouts run before the sidecar is read,
because the layout decides where the sidecar is.  For published data,
BACKFILL receives the converted sidecar, directory and verified manifests
owning that exact sidecar, before validation.  Append a step when the
format changes; dropping the oldest step deletes its entry and its helpers.")

(defun niwa-migrate--eld-name (file)
  "Return FILE with its `.el', or `.el.1' rotation archive, suffix spelled `.eld'."
  (replace-regexp-in-string "\\.el\\(\\.1\\)?\\'" ".eld\\1" file))

(defun niwa-migrate--family-p (relative families)
  "Return non-nil when path RELATIVE matches one of the FAMILIES regexps."
  (cl-some (lambda (regexp) (string-match-p regexp relative)) families))

(defun niwa-migrate--moves (files base families)
  "Plan renaming those of FILES under BASE that FAMILIES name, to `.eld'.
FAMILIES are regexps over the path relative to BASE; a file no family names is
never touched.  Return (FROM . TO) pairs.  Signal when a target already exists,
so a caller can refuse before writing anything."
  (let (moves)
    (dolist (file files)
      (when (niwa-migrate--family-p (file-relative-name file base) families)
        (let ((target (niwa-migrate--eld-name file)))
          (when (file-exists-p target)
            (error "Both %s and %s exist; resolve them before migrating" file target))
          (push (cons file target) moves))))
    (nreverse moves)))

(defun niwa-migrate--apply-moves (moves)
  "Rename each (FROM . TO) of MOVES."
  (dolist (move moves)
    (rename-file (car move) (cdr move))))

(defun niwa-migrate--locked (lock)
  "Refuse migration while LOCK may protect an interrupted install."
  (error "Migration lock already exists: %s; verify the converter has stopped and restore missing sessions before removing it"
         lock))

(defun niwa-migrate--with-lock (lock function)
  "Call FUNCTION holding the migration LOCK directory, refusing a second run."
  (condition-case nil
      (make-directory lock)
    (file-already-exists (niwa-migrate--locked lock)))
  (unwind-protect (funcall function)
    (delete-directory lock)))

;;;; v0.6.0 session layout

(defconst niwa-migrate-session--v0.6.0-families
  '("\\`session\\.meta\\.el\\'"
    "\\`\\.lease/[0-9]\\{20\\}\\.el\\'"
    "\\`\\.lease/\\(?:fences/fence\\|requests/\\(?:request\\|decision\\)\\)-[0-9]\\{20\\}\\.el\\'"
    "\\`\\.publications/generation-[0-9a-f]\\{20\\}/manifest\\.el\\'"
    "\\`\\(?:hook\\|permission\\|repair\\|telemetry\\)-log\\.el\\(?:\\.1\\)?\\'"
    "\\`segment-repair-backups\\.el\\(?:\\.1\\)?\\'"
    "\\`tool-results/media/media-[0-9a-f]+\\.el\\'")
  "Session files named `.el' in v0.6.0, as paths relative to the session.
Each becomes `.eld'.  Nothing else is renamed: transcripts, plans, execution
output and published `.data' files keep their names.")

(defun niwa-migrate-session--v0.6.0-name (name)
  "Return logical artifact NAME spelled `.eld' when v0.6.0 spelled it `.el'."
  (if (string-match-p
       "\\`\\(?:session\\.meta\\|tool-results/media/media-[0-9a-f]+\\)\\.el\\'" name)
      (concat name "d")
    name))

(defun niwa-migrate-session--v0.6.0-manifest (manifest)
  "Respell logical names in MANIFEST for both preflight and layout conversion."
  (setf (plist-get manifest :sidecar)
        (niwa-migrate-session--v0.6.0-name (plist-get manifest :sidecar)))
  (dolist (entry (plist-get manifest :artifacts))
    (setcar entry (niwa-migrate-session--v0.6.0-name (car entry))))
  manifest)

(defun niwa-migrate-session--v0.6.0-layout (directory &optional apply)
  "Return the planned v0.6.0 renames of session DIRECTORY.
With APPLY, perform them in DIRECTORY, a private copy, then rewrite the
logical names in each publication manifest and the head path in each lease
record, and the heads a pending journal capture pins.  Published `.data'
files keep their names and bytes.  A session whose data already ends `.eld'
plans nothing."
  (let ((moves (niwa-migrate--moves (directory-files-recursively directory ".")
                                    directory niwa-migrate-session--v0.6.0-families))
        (pins (file-name-concat directory ".journal-pins")))
    (when (and apply moves)
      ;; A pin is named by its capture, not its bytes; the workspace pass
      ;; respells the capture's own head the same way.
      (dolist (path (and (file-directory-p pins) (directory-files pins t "\\.json\\'")))
        (niwa-migrate--replace path (string-replace "/manifest.el\"" "/manifest.eld\""
                                                    (niwa-migrate--read-text path))))
      (niwa-migrate--apply-moves moves)
      (dolist (path (and (file-directory-p (file-name-concat directory ".publications"))
                         (directory-files-recursively
                          (file-name-concat directory ".publications") "\\`manifest\\.eld\\'")))
        (niwa-migrate-session--write
         path (niwa-migrate-session--v0.6.0-manifest (niwa-migrate-session--read path))))
      (dolist (path (and (file-directory-p (file-name-concat directory ".lease"))
                         (directory-files (file-name-concat directory ".lease") t
                                          "\\`[0-9]\\{20\\}\\.eld\\'")))
        (let* ((lease (niwa-migrate-session--read path))
               (head (plist-get lease :publication-head)))
          (when head
            (setf (plist-get lease :publication-head)
                  (replace-regexp-in-string "/manifest\\.el\\'" "/manifest.eld" head t t))
            (niwa-migrate-session--write path lease)))))
    moves))

;;;; Session driver

(defun niwa-migrate-session--layouts (directory &optional apply)
  "Plan, or with APPLY perform, every step's layout change in DIRECTORY.
Return the planned renames."
  (cl-loop for step in niwa-migrate-session--steps
           when (nth 3 step) append (funcall (nth 3 step) directory apply)))

(defun niwa-migrate-session--pending-steps (data)
  "Return the format steps that sidecar DATA still needs."
  (member (assoc (plist-get data :version) niwa-migrate-session--steps)
          niwa-migrate-session--steps))

(defun niwa-migrate-session--sidecar (data &optional directory manifests)
  "Return DATA migrated step by step to the current runtime format.
For published sidecars, DIRECTORY and verified MANIFESTS prove ownership.
Source DATA is never modified.  Unsupported versions fail rather than
guessing a path."
  (unless (or (null niwa-migrate-session--steps)
              (equal (cadar (last niwa-migrate-session--steps))
                     niwa-session-codec-format-version))
    (error "Migration chain does not target the current session format"))
  (setq data (copy-tree data))
  (let* ((version (plist-get data :version))
         (steps (niwa-migrate-session--pending-steps data)))
    (unless (or steps (equal version niwa-session-codec-format-version))
      (signal 'niwa-migrate-session-unconvertible
              (list (format "unsupported version %s; minimum supported is %s"
                            version (or (caar niwa-migrate-session--steps)
                                        niwa-session-codec-format-version)))))
    (dolist (step steps)
      (unless (equal (plist-get data :version) (car step))
        (error "Disconnected migration chain at %s" (car step)))
      (setq data (let ((niwa-migrate-session--directory directory))
                   (funcall (nth 2 step) data)))
      (when (and manifests (nth 4 step))
        (funcall (nth 4 step) data directory manifests))
      (setq data (plist-put data :version (cadr step)))))
  (when-let* ((goal (plist-get data :goal)))
    (niwa-session-codec--goal-from-plist goal))
  (niwa-session-codec-validate-current-sidecar data))

(defun niwa-migrate-session--closed (directory &optional liveness-only)
  "Require closed DIRECTORY and return its exact lease snapshot.
A released lease is closed, and so is an active one whose holder stopped
renewing it: its expiry has passed, as after a crash.  Refuse recovery or
unsettled mutation rather than claiming to repair it.  With LIVENESS-ONLY,
only prove the session closed: an older layout's records need not validate,
since its private converted copy is validated in full."
  (when (file-exists-p (file-name-concat directory ".lock"))
    (error "Close the session and release its PID lock first"))
  (when-let* ((recovery (file-name-concat directory ".recovery"))
              ((file-directory-p recovery))
              ((directory-files recovery nil directory-files-no-dot-files-regexp)))
    (error "Resolve session recovery before migration"))
  (let* ((lease-dir (file-name-concat directory ".lease"))
         (files (and (file-directory-p lease-dir)
                     (directory-files lease-dir t "\\`[0-9]\\{20\\}\\.[a-z]+\\'")))
         (records (mapcar #'niwa-migrate-session--read (reverse files)))
         (latest (cl-find-if (lambda (row) (not (eq 'aborted (plist-get row :status)))) records)))
    (unless (or liveness-only (cl-every #'niwa-session-durability-valid-lease-p records))
      (error "Invalid portable lease record"))
    (when (and (file-directory-p lease-dir)
               (not (and latest
                         (not (plist-get latest :unsettled-mutation))
                         (or (eq 'released (plist-get latest :status))
                             ;; Local migration: the target clock is ours.
                             (and (eq 'active (plist-get latest :status))
                                  (numberp (plist-get latest :expires-at))
                                  (< (plist-get latest :expires-at) (float-time)))))))
      (error "Close the session and release its portable lease first"))
    ;; No head is a session closed before it ever published.
    (when-let* (((not liveness-only))
                (head (plist-get latest :publication-head)))
      (unless (and (stringp head)
                   (niwa-session-publication-valid-head-p head)
                   (file-regular-p (file-name-concat directory head)))
        (error "Missing or invalid published session head")))
    (mapcar (lambda (file) (cons (file-name-nondirectory file)
                               (niwa-migrate-session--hash file))) files)))

(defun niwa-migrate-session--head (lease source)
  "Return SOURCE's published head as a relative path, or nil.
LEASE is the snapshot `niwa-migrate-session--closed' returned."
  (when lease
    (let ((latest (cl-find-if (lambda (row) (not (eq 'aborted (plist-get row :status))))
                              (mapcar (lambda (entry)
                                        (niwa-migrate-session--read
                                         (file-name-concat source ".lease" (car entry))))
                                      (reverse lease)))))
      (plist-get latest :publication-head))))

(defun niwa-migrate-session-history-range (directory sid logical published digest)
  "Convert a recorded citation to LOGICAL in closed DIRECTORY for SID.
PUBLISHED and DIGEST must be the original relative immutable artifact and
checksum, not observations inferred from the current spelling.  Return an
exact range proof, or stop the link conversion on missing evidence."
  (when (file-remote-p directory) (error "Migration requires local directories"))
  (niwa-migrate-session--closed directory)
  (let* ((publication (niwa-session-publication-read directory))
         (data (and publication (niwa-migrate-session--read (plist-get publication :sidecar))))
         (proof (list :session-id sid :published published :sha256 digest)))
    (unless (and (stringp sid) (equal sid (plist-get data :session-id))
                 (equal logical (niwa-history-search-range-name publication sid proof)))
      (error "Cannot verify transcript citation owner or range"))
    (with-temp-buffer
      (niwa-history-search-restore-artifact publication logical)
      (when (string-empty-p (niwa-agent-conversation-project-history (current-buffer)))
        (error "Missing visible transcript evidence")))
    proof))

(defun niwa-migrate-session--observed-log-p (file text)
  "Verify the complete original observation TEXT against raw or compressed FILE."
  (let* ((compressed (string-suffix-p ".gz" file))
         (scratch (and compressed (make-temp-file "niwa-verify-log-" t)))
         (raw (if scratch (file-name-concat scratch "output.log") file)))
    (unwind-protect
        (and (or (not compressed)
                 (and (executable-find "python3")
                      (equal 0 (call-process "python3" nil nil nil niwa-execution-spool--worker
                                             "--view" file raw "read"))))
             (equal (file-attribute-size (file-attributes raw)) (string-bytes text))
             (equal (encode-coding-string text 'utf-8-unix) (niwa-session-artifacts-read-file-raw raw)))
      (when scratch (delete-directory scratch t)))))

(defvar niwa-migrate-session--transcripts nil
  "Results derived from one copy's immutable contents, or nil for none.
Keys hold a transcript's verified SHA-256 or a spool path, so every
retained generation naming the same bytes reuses one read.")

(defvar niwa-migrate-session--clean-cards nil
  "Content digests of transcripts with no unbound card in one run, or nil.")

(defun niwa-migrate-session--memo (key function)
  "Return FUNCTION's value, reused for non-nil KEY within one copy."
  (let* ((table (and key niwa-migrate-session--transcripts))
         (hit (and table (gethash key table))))
    (if hit (car hit)
      (let ((value (funcall function)))
        (when table (puthash key (list value) table))
        value))))

(defun niwa-migrate-session--output-proof (facts directory manifests)
  "Return (HANDLE SHA256 COMPRESSED) for execution FACTS in DIRECTORY and MANIFESTS.
Published bytes must agree across the owners of the original evidence.
For unpublished local spools require the complete original observation."
  (when-let* ((path (plist-get facts :output-path))
              ((stringp path))
              ((string-match "\\`artifact://\\(executions/[[:alnum:]_-]+\\.log\\)\\'" path))
              (handle (match-string 1 path))
              (logical (concat "tool-results/" handle))
              (digests (delete-dups
                        (mapcar (lambda (manifest)
                                  (plist-get (cdr (assoc logical (plist-get manifest :artifacts))) :sha256))
                                manifests)))
              ((length= digests 1)))
    (if (car digests) (list handle (car digests))
      (let ((text (plist-get facts :execution-output))
            (truncated (plist-get facts :output-preview-truncated-p))
            (bytes (plist-get facts :output-bytes))
            (spool (file-name-concat directory logical)))
        ;; Spools are not rewritten during conversion; reuse each verdict.
        ;; Fresh strings: shared ones would print as `print-circle' labels.
        (mapcar (lambda (part) (if (stringp part) (copy-sequence part) part))
                (niwa-migrate-session--memo
                 (list 'output-proof spool text truncated bytes)
                 (lambda ()
                   (let ((fixed (niwa-execution-spool-physical-path spool)))
                     (when (and (stringp text) (not truncated)
                                (file-regular-p fixed) (equal bytes (string-bytes text))
                                (<= (file-attribute-size (file-attributes fixed)) (* 64 1024 1024))
                                (niwa-migrate-session--observed-log-p fixed text))
                       (list handle (niwa-migrate-session--hash fixed)
                             (string-suffix-p ".gz" fixed)))))))))))

(defun niwa-migrate-session--from-transcript (publication logical kind function)
  "Return FUNCTION's value in a buffer restored from LOGICAL in PUBLICATION.
Within one copy, reuse the value for the same KIND and recorded bytes."
  (let ((digest (plist-get (cdr (assoc logical (plist-get publication :artifacts))) :sha256)))
    (niwa-migrate-session--memo
     (and (stringp digest) (list kind digest))
     (lambda ()
       (with-temp-buffer
         ;; Older steps precede creation of the transcript range index.
         (niwa-history-search--restore (niwa-session-artifacts--verified-bytes publication logical))
         (funcall function))))))

(defun niwa-migrate-session--output-calls ()
  "Return the (ID FACTS) execution calls in the restored current buffer, in order."
  ;; An encoded audit can be the only record of an output path.
  (let ((transcript (buffer-string)) calls)
    (cl-flet ((collect (id facts) (push (list id facts) calls) (plist-get facts :output-path)))
      (pcase-dolist (`(,start ,end ,stored) (niwa-tool-render-data-blocks transcript))
        (when (niwa-tool-render-data-call-range-p stored (1+ start) (1+ end))
          (niwa-session-output-map (plist-get stored :niwa-tool-use-id)
                                   (niwa-tool-render-data-without-owner stored) #'collect)))
      (dolist (record (niwa-transcript-audit-records transcript))
        (when (memq (plist-get record :type)
                    '(execution-archive execution-completion execution-breadcrumb))
          (niwa-session-output-map (plist-get record :tool-use-id)
                                   (or (plist-get record :render-data) (plist-get record :facts))
                                   #'collect))))
    (nreverse calls)))

(defun niwa-migrate-session--output-bindings (data directory manifests)
  "Bind trusted execution evidence from DATA in DIRECTORY to its MANIFESTS."
  (let ((sid (plist-get data :session-id))
        (publication (niwa-session-publication--capture-publication directory (car manifests)))
        (owners (make-hash-table :test #'equal))
        (locators (make-hash-table :test #'equal)) proven)
    (unless (plist-get data :forked-from-session-id)
      (dolist (entry (plist-get (car manifests) :artifacts))
        (let ((name (car entry)))
          (when (and (or (niwa-session-artifacts-segment-number name)
                         (and (string-prefix-p "agents/" name) (string-suffix-p ".chat.org" name)))
                     (cl-every (lambda (m) (equal entry (assoc name (plist-get m :artifacts)))) manifests))
            (pcase-dolist (`(,id ,facts) (niwa-migrate-session--from-transcript
                                          publication name 'output-calls
                                          #'niwa-migrate-session--output-calls))
              (let ((execution (plist-get facts :execution-id))
                    (path (plist-get facts :output-path)))
                (cl-pushnew execution (gethash path owners) :test #'equal)
                (cl-pushnew path (gethash execution locators) :test #'equal)
                (when-let* (((stringp id))
                            (proof (niwa-migrate-session--output-proof facts directory manifests)))
                  (push (list (cons execution path) :session-id sid :logical name :tool-use-id id
                              :turn (plist-get data :total-turn-count)
                              :evidence (niwa-session-output-evidence facts)
                              :handle (car proof) :sha256 (cadr proof) :compressed (nth 2 proof))
                        proven))))))))
    (setq proven (cl-loop for entry in proven
                          when (and (length= (gethash (cdar entry) owners) 1)
                                    (length= (gethash (caar entry) locators) 1))
                          collect entry))
    (dolist (meta (niwa-migrate-session--execution-metadata data))
      (when-let* ((path (plist-get meta :unverified-output-path))
                  ((assoc (cons (plist-get meta :execution-id) path) proven)))
        (setf (plist-get meta :output-path)
              (concat "sessions://" (niwa-resource-encode-component sid) "/executions/output/"
                      (string-remove-prefix "artifact://" path)))
        (cl-remf meta :unverified-output-path)))
    (setf (plist-get data :output-bindings) (delete-dups (mapcar #'cdr proven)))))

(defun niwa-migrate-session--v0.9.0-cards (directory)
  "Refuse unbound cards in DIRECTORY outside the transcript stack."
  (when (catch 'unbound-card
          (niwa-migrate-session--inspect-cards directory)
          nil)
    (error "Cannot prove original attachment of a legacy artifact card; migration blocked")))

(defun niwa-migrate-session--inspect-cards (directory)
  "Check actionable artifact cards in DIRECTORY.
A v0.9 patch recorded an alias, never which attachment it meant.  Inspect
only transcript families, including retained publications and agent calls."
  (let ((seen (make-hash-table :test #'equal)))
    (cl-labels
        ((check (start end)
           (let* ((beg (previous-single-property-change (1+ start) 'gptel nil (point-min)))
                  (parsed (niwa-view--tool-call-parse (current-buffer) beg (1+ end)))
                  (name (plist-get parsed :name))
                  (facts (plist-get parsed :render-data))
                  ;; Old guests could act on the card even without a saved literal.
                  (direct (niwa-tool-render-data-recorded-child name facts))
                  (data (if direct (plist-get direct :render-data) facts)))
             (when (and (equal (if direct (plist-get direct :tool) name) "ApplyPatch")
                        (eq (plist-get data :kind) 'patch)
                        (equal (plist-get (niwa-collaboration-tool-presentation parsed) :status) "completed"))
               (dolist (file (plist-get data :files))
                 (when (and (not (eq (plist-get file :kind) 'delete))
                            (string-prefix-p "shared://" (or (plist-get file :move-path)
                                                            (plist-get file :path) "")))
                   (throw 'unbound-card t))))))
         (inspect (logical path)
           (when (and (or (niwa-session-artifacts-segment-number logical)
                          (and (string-prefix-p "agents/" logical) (string-suffix-p ".chat.org" logical)))
                      (not (gethash path seen)) (file-regular-p path))
             (puthash path t seen)
             (with-temp-buffer
               (insert-file-contents path)
               (when-let* (((search-forward "shared://" nil t))
                           (digest (secure-hash 'sha256 (current-buffer)))
                           ((not (and niwa-migrate-session--clean-cards
                                      (gethash digest niwa-migrate-session--clean-cards)))))
                 (niwa--transcript-org-mode)
                 (niwa-transcript-restore-properties)
                 (pcase-dolist (`(,start ,end ,stored) (niwa-tool-render-data-blocks (buffer-string)))
                   (when (niwa-tool-render-data-call-range-p stored (1+ start) (1+ end))
                     (check start end)))
                 ;; Reached only without a throw: these bytes hold no unbound card.
                 (when niwa-migrate-session--clean-cards
                   (puthash digest t niwa-migrate-session--clean-cards)))))))
      (dolist (file (directory-files-recursively directory "\\.chat\\.org\\'\\|\\`manifest\\.eld?\\'"))
        (let* ((name (file-relative-name file directory))
               (legacy (niwa-migrate--family-p name niwa-migrate-session--v0.6.0-families)))
          (if (or legacy (string-match-p "\\`\\.publications/generation-[[:xdigit:]]\\{20\\}/manifest\\.eld\\'" name))
              (let* ((data (niwa-migrate-session--read file))
                     (manifest (niwa-session-publication--validate-manifest
                                (if legacy (niwa-migrate-session--v0.6.0-manifest data) data) file)))
                (dolist (entry (plist-get manifest :artifacts))
                  (inspect (car entry) (file-name-concat directory (plist-get (cdr entry) :published)))))
            (inspect name file)))))))

(defun niwa-migrate-session--v0.9.0-backfill (data directory manifests)
  "Prove completed exchanges in DATA against all owning MANIFESTS in DIRECTORY.
Unknown turns remain in the index without an ID.  Old continuations have
no exact inherited prefix, so cannot prove a whole exchange."
  (niwa-migrate-session--output-bindings data directory manifests)
  (let ((counts (make-hash-table :test #'equal)))
    (dolist (entry (plist-get data :prompt-index))
      (dolist (prompt (cdr entry))
        (cl-incf (gethash (plist-get (or (plist-get prompt :continuation) prompt) :fork-point-id)
                          counts 0))))
    (pcase-dolist (`(,number . ,prompts) (plist-get data :prompt-index))
      (let* ((name (format "segment-%04d.chat.org" number))
             (artifacts (mapcar (lambda (manifest) (assoc name (plist-get manifest :artifacts)))
                                manifests))
             (artifact (car artifacts)))
        (when (and prompts artifact (length= (delete-dups artifacts) 1))
          (pcase-let ((`(,raw ,points ,end)
                       (niwa-migrate-session--from-transcript
                        (niwa-session-publication--capture-publication directory (car manifests))
                        name 'prompts
                        (lambda ()
                          (list (vconcat (niwa-session-artifacts-collect-prompts (current-buffer)))
                                (niwa-session-artifacts-fork-point-spans (current-buffer))
                                (point-max)))))
                      (by-id (make-hash-table :test #'equal)))
            (dolist (point points)
              (push point (gethash (plist-get point :fork-point-id) by-id)))
            (dolist (prompt prompts)
              (when-let* ((id (plist-get prompt :fork-point-id))
                          ((and (niwa-session-codec-exchange-id-p id)
                                (not (plist-get prompt :continuation)) (= 1 (gethash id counts))))
                          (matches (gethash id by-id))
                          ((length= matches 1))
                          (point (car matches))
                          (n (plist-get prompt :file-turn))
                          ((and (integerp n) (<= 1 n (length raw))
                                (eql number (plist-get point :segment))
                                (eql n (plist-get point :file-turn))
                                (eql (plist-get prompt :cum-turn) (plist-get point :cum-turn))
                                (< (plist-get (aref raw (1- n)) :pos)
                                   (plist-get point :record-start)
                                   (if (< n (length raw)) (plist-get (aref raw n) :pos) end)))))
                (plist-put prompt :exchange-id id)))))))))

(defvar niwa-migrate-session--stale-selections 0
  "Number of old selections ignored by the last receipts converted so far.
A child's inherited copy and its own receipts each count.")

(defun niwa-migrate-session--sources (previous from end task)
  "Return PREVIOUS sources through FROM extended to END, for a child's TASK.
FROM is the start or a converted receipt, which no source spans.
Mark tools between a gptel batch's records as `:enclosed': v0.13.0 never
counted them as native, even after an edit made the batch unreplayable."
  (let* ((count (length previous)) (origin (niwa-session-artifacts-content-start (current-buffer)))
         (openings (mapcar (lambda (span) (cons (plist-get (plist-get span :record) :id) (plist-get span :start)))
                           (niwa-transcript-audit-buffer-spans 'provider-tool-batch-start from end)))
         (batches (cl-loop for span in (niwa-transcript-audit-buffer-spans 'provider-tool-batch from end)
                           for open = (cdr (assoc (plist-get (plist-get span :record) :id) openings))
                           when open collect (cons open (plist-get span :start)))))
    (vconcat previous
             (mapcar (lambda (source)
                       (when (cl-some (lambda (batch) (< (car batch) (+ origin (plist-get source :begin)) (cdr batch))) batches)
                         (plist-put source :enclosed t))
                       (plist-put source :id (+ count (plist-get source :id))))
                     (niwa-selection--sources (niwa-selection-groups from end) from end (or task (point-min)))))))

(defun niwa-migrate-session--selection (begin end records sources)
  "Convert old batch slots in RECORDS for the dialogue owned from BEGIN to END.
SOURCES are all dialogue sources through END.
Like v0.13.0, ignore a selection that no longer matches its transcript: its
kind of exchange then stays in full."
  (let* ((view (list :sources sources))
         (offset (- begin (niwa-session-artifacts-content-start (current-buffer))))
         (owned (cl-loop for part across sources when (eq (plist-get part :role) 'batch)
                         append (cond ((>= (plist-get part :begin) offset) (list part))
                                      ((> (plist-get part :end) offset) (error "Tool batch crosses task boundary")))))
         (slots (make-hash-table :test #'eql)))
    (setq niwa-migrate-session--stale-selections 0)
    (dolist (record records)
      (let* ((native (eq (plist-get record :type) 'native-selection))
             (keys (plist-get record :keys)) (old (plist-get record :slots))
             (batches (vconcat (cl-loop for part in owned
                                       when (if (plist-get (plist-get part :record) :messages) (not native)
                                              (and native (not (plist-get part :enclosed))))
                                       collect part)))
             seen)
        (unless (and (plist-member record :keys) (plist-member record :slots)
                     (= (length keys) (length old)))
          (error "Invalid %s slots: %d slots for %d keys" (plist-get record :type) (length old) (length keys)))
        (if (not (and (<= (length keys) (length batches))
                      (cl-loop for key in keys for part across batches for batch = (plist-get part :record)
                               always (equal key (cons (plist-get batch :id) (plist-get batch :source-hash))))))
            (cl-incf niwa-migrate-session--stale-selections)
          (cl-loop for slot in old for part across batches do
                   (puthash (plist-get part :id)
                            (cl-loop for item in slot collect
                                     (cond ((stringp item) item)
                                           ((and (natnump item) (< item (length keys)) (not (memq item seen)))
                                            (push item seen) (plist-get (aref batches item) :id))
                                           (t (error "Invalid working context selection"))))
                            slots)))))
    (let ((items (cl-loop for part across sources for id = (plist-get part :id)
                          append (gethash id slots (list id)))))
      (plist-get (niwa-selection-edit view items end) :record))))

(defun niwa-migrate-session--receipts (begin limit base)
  "Convert trusted records from BEGIN to LIMIT relative to original BASE.
Return ordered (FROM TO DELTA) edits in original body coordinates."
  (let ((stale niwa-migrate-session--stale-selections) records edits sources (from (point-min)) (shift 0))
    (setq niwa-migrate-session--stale-selections 0)
    (dolist (span (niwa-transcript-audit-buffer-spans nil begin limit #'niwa-selection-fail))
      (let* ((record (plist-get span :record)) (kind (plist-get record :type))
             (at (plist-get span :start)) (end (plist-get span :end))
             (replacement
              (pcase kind
                ((or 'working-context 'native-selection)
                 (setq records (cons record (cl-remove kind records :key (lambda (r) (plist-get r :type)))))
                 (let ((stop (niwa-transcript--audit-block-start (current-buffer) (+ at shift))))
                   (setq sources (niwa-migrate-session--sources
                                  sources from stop (and (> begin (point-min)) begin))
                         from stop)
                   (niwa-migrate-session--selection begin stop records sources)))
                ('injected-reminders
                 (when-let* ((id (plist-get record :native)))
                   (setq record (copy-sequence record))
                   (cl-remf record :native)
                   (plist-put record :historical-native id))))))
        (when replacement
          (let* ((block (niwa--format-hook-audit-record replacement))
                 (delta (- (length block) 2 (- end at))))
            (goto-char (+ shift at))
            (delete-region (point) (+ shift end))
            (insert (substring block 1 -1))
            (push (list (- at base) (- end base) delta) edits)
            (cl-incf shift delta)))))
    (cl-incf niwa-migrate-session--stale-selections stale)
    (nreverse edits)))

(defun niwa-migrate-session--offset (offset edits &optional stale)
  "Map original body OFFSET through ordered receipt EDITS.
With STALE, an OFFSET inside a rewritten receipt moves to its end."
  (let ((new offset))
    (pcase-dolist (`(,from ,to ,delta) edits)
      (cond ((>= offset to) (cl-incf new delta))
            ((<= offset from))
            (stale (cl-incf new (+ delta (- to offset))))
            (t (error "Transcript coordinate inside rewritten receipt"))))
    new))

(defun niwa-migrate-session--inherit (origin task inherited)
  "Project copied evidence from ORIGIN to TASK, preserving INHERITED proof.
Drop its current-state deliveries, which described the parent.
Return the replacement map for the old prefix, before converting owned edits."
  (save-restriction
    (narrow-to-region (point-min) task)
    (let* ((edits (niwa-migrate-session--receipts (point-min) task origin))
           (record (plist-get (car (last (niwa-transcript-audit-buffer-spans
                                          'working-context (point-min) (point-max)))) :record)))
      (let ((resolved (and record (niwa-selection-resolve (point-min) (point-max) record)))
            (offset (- task origin)))
        (cl-flet ((project (end)
                    (niwa-selection-inherit
                     (niwa-transcript-without-state
                      (if resolved (niwa-selection-project (point-min) end resolved)
                        (buffer-substring (point-min) end))))))
          (let* ((text (project (point-max)))
                 (delta (- (length text) (1- task)))
                 (split (and inherited (< 0 inherited offset)))
                 (prefix (and split (project (+ origin (niwa-migrate-session--offset inherited edits)))))
                 (shift (and prefix (- (length prefix) (1- origin) inherited))))
            (if (and (not record) (= (length text) (buffer-size))) edits
              (unless (and (string-prefix-p (buffer-substring-no-properties (point-min) origin) text)
                           (or (not prefix) (string-prefix-p prefix text)))
                (error "Cannot verify projected inherited prefix"))
              (delete-region origin (point-max))
              (goto-char origin)
              (insert (substring text (1- origin)))
              (if split
                  (list (list 0 inherited shift) (list inherited offset (- delta shift)))
                (list (list 0 offset delta))))))))))

(defun niwa-migrate-session--prefix (end)
  "Return a body-relative proof through verified position END."
  (let ((text (buffer-substring-no-properties (niwa-session-artifacts-content-start (current-buffer)) end)))
    (format "%d %s" (length text) (secure-hash 'sha256 text))))

(defun niwa-migrate-session--task-heading (position agent search)
  "Return POSITION if AGENT's own task heading starts there.
With SEARCH, return the position of AGENT's only task heading otherwise."
  (when agent
    (let ((heading (format "^\\* Agent Task: .*\n:PROPERTIES:\n:NIWA_AGENT_PATH: %s\n:END:$" (regexp-quote agent))))
      (save-excursion
        (cond ((and position (<= (point-min) position (point-max))
                    (progn (goto-char position) (looking-at-p heading)))
               position)
              (search
               (goto-char (point-min))
               (when (re-search-forward heading nil t)
                 (let ((found (match-beginning 0)))
                   (and (not (re-search-forward heading nil t)) found)))))))))

(defun niwa-migrate-session--convert-transcript (path child task proof)
  "Convert PATH's old receipts for CHILD's TASK, preserving copy PROOF.
TASK is (OFFSET AGENT), with a third non-nil element if no publication proves
OFFSET for these bytes; it then needs AGENT's task heading there, or only one.
Return the new extent, anchors and digest for all manifests sharing PATH."
  (with-temp-buffer
    (let* ((bytes (niwa-session-artifacts-read-file-raw path))
           (length (niwa-session-artifacts-source-length bytes))
           (inhibit-read-only t))
      (niwa-history-search--restore bytes)
      (let* ((origin (niwa-session-artifacts-content-start (current-buffer)))
             (agent (cadr task))
             (unproven (caddr task))
             (offset (car task))
             (task (niwa-migrate-session--task-heading (and offset (+ origin offset)) agent unproven))
             (offset (if task (- task origin) (and (not unproven) offset)))
             (fork (and proof (- (niwa-history-search--prefix-end proof) origin)))
             (inherited (and (niwa-transcript-leading-property "NIWA_INHERITED")
                             (- (niwa-history-search-inherited-end) origin)))
             (niwa-migrate-session--stale-selections 0)
             changes applied)
        (when (and child (not task)
                   (or (niwa-transcript-audit-buffer-spans 'native-selection)
                       (niwa-transcript-audit-buffer-spans 'working-context)
                       (and unproven agent
                            (cl-some (lambda (span)
                                       (cl-some #'niwa-context-delivery-state-p
                                                (plist-get (plist-get span :record) :items)))
                                     (niwa-transcript-audit-buffer-spans 'injected-reminders)))))
          (error "Cannot prove working context task boundary: %s" path))
        (let* ((prefix (and task (niwa-migrate-session--inherit origin task inherited)))
               (begin (if task (+ origin (niwa-migrate-session--offset offset prefix)) (point-min)))
               (base (if task (- begin offset) origin)))
          (setq applied (cl-some (lambda (span) (eq 'applied (plist-get (plist-get span :record) :status)))
                                 (niwa-transcript-audit-buffer-spans 'working-context-edit begin (point-max)))
                changes (append prefix (niwa-migrate-session--receipts begin (point-max) base))))
        (when changes
          (when inherited
            (niwa-session-artifacts--property-put-direct
             "NIWA_INHERITED" (niwa-migrate-session--prefix (+ origin (niwa-migrate-session--offset inherited changes)))))
          (niwa-session-artifacts-stabilize-gptel-bounds)
          (niwa-migrate--replace path (buffer-substring-no-properties (point-min) (point-max))))
        (let ((start (niwa-session-artifacts-content-start (current-buffer))))
          (list :end (if changes (- (point-max) start) length)
                :edits changes :stale niwa-migrate-session--stale-selections
                :applied applied
                :selection (when-let* (changes
                                       (span (car (last (niwa-transcript-audit-buffer-spans 'working-context)))))
                             (niwa-selection-digest (plist-get span :record)))
                :prompts (and changes (not child) (vconcat (niwa-session-artifacts-collect-prompts (current-buffer))))
                :points (and changes (not child) (niwa-session-artifacts-fork-point-spans (current-buffer)))
                :continuation (and changes (not child) (niwa-session-artifacts--continuation-start (current-buffer)))
                :task (list offset agent) :proof proof
                :new-proof (and fork (niwa-migrate-session--prefix (+ start (niwa-migrate-session--offset fork changes))))
                :digest (and changes (niwa-migrate-session--hash path))))))))

(defun niwa-migrate-session--coordinates (data)
  "Register DATA's persisted coordinate owners by canonical transcript name.
Closed records keep new coordinate fields from silently escaping conversion.
Do not descend into opaque tool, attachment, or user payloads."
  (let ((refs (make-hash-table :test #'equal)) (agents (make-hash-table :test #'equal)))
    (cl-labels ((check (record keys)
                  (cl-loop for (key _) on record by #'cddr
                           unless (memq key keys) do (error "Unclassified transcript field: %s" key)))
                (root (segment) (format "segment-%04d.chat.org" segment))
                (add (name type record &optional prompt)
                  (push (list type record prompt) (gethash name refs))))
      (check data (append niwa-session-codec--required-sidecar-keys
                          '(:history-copy-boundary :output-bindings :last-outcome :last-turn-trigger
                            :last-user-turn-at :untracked-effects :origin :note-conversation :latest-late-delivery
                            :coordination-receipts :permission-mode :permission-rules :resource-grants
                            :canonical-working-directory)))
      (when-let* ((proof (plist-get data :history-copy-boundary)))
        (add (root (cadr proof)) :history-copy-boundary proof))
      (pcase-dolist (`(,segment . ,prompts) (plist-get data :prompt-index))
        (dolist (prompt prompts)
          (check prompt '(:turn :file-turn :cum-turn :preview :timestamp :exchange-id :attachments :fork-point-id
                          :pos :transcript-cutoff :continuation))
          (add (root segment) :prompt-index prompt prompt)
          (when-let* ((continued (plist-get prompt :continuation)))
            (check continued '(:segment :start :fork-point-id :transcript-cutoff))
            (add (root (plist-get continued :segment)) :continuation continued prompt))))
      (pcase-dolist (`(,_ . ,child) (plist-get data :agent-transcripts))
        (check child '(:agent-type :agent-path :description :path :status :created-at :updated-at :parent-turn
                       :calls :elapsed :reason :verdict :activity :task-offset))
        (let ((scope (plist-get child :agent-path)) (name (plist-get child :path)))
          (when scope
            (unless (equal name (gethash scope agents name)) (error "Ambiguous agent transcript"))
            (puthash scope name agents))
          (when (plist-get child :task-offset) (add name :task-offset child))))
      (pcase-dolist (`(,scope . ,history) (plist-get data :external-conversations))
        (check history '(:engine :state :host :directory :id :start-failed :input-boundary :boundaries))
        (when-let* ((answer (car (last (plist-get history :boundaries))))
                    (name (if (equal scope "root") (root (plist-get data :current-segment)) (gethash scope agents))))
          (add name :selection answer))
        (dolist (record (cons history (plist-get history :boundaries)))
          (unless (eq record history)
            (check record '(:turn :detached :id :host :directory :message-id :input-boundary)))
          (when-let* ((input (plist-get record :input-boundary)))
            (add (if (equal scope "root") (root (car input))
                   (or (and (zerop (car input)) (gethash scope agents))
                       (error "Cannot identify native child transcript")))
                 :input-boundary record))))
      refs)))

(defun niwa-migrate-session--prompt (number layout item prompt)
  "Rebuild ITEM of PROMPT in segment NUMBER from verified LAYOUT anchors.
Old absolute offsets can already be stale after a drawer or render change."
  (let* ((raw (plist-get layout :prompts))
         (id (plist-get item :fork-point-id))
         (matches (and id (cl-remove-if-not (lambda (p) (equal (plist-get p :fork-point-id) id))
                                            (plist-get layout :points))))
         (point (car matches)))
    (when (plist-get item :transcript-cutoff)
      (unless (and (length= matches 1) (eql number (plist-get point :segment))
                   (eql (plist-get prompt :cum-turn) (plist-get point :cum-turn)))
        (error "Cannot verify migrated fork point in segment %d" number))
      (setf (plist-get item :transcript-cutoff) (plist-get point :transcript-cutoff)))
    (when (plist-get item :start)
      (setf (plist-get item :start) (plist-get layout :continuation)))
    (when (plist-get item :pos)
      (let* ((turn (plist-get prompt :file-turn))
             (actual (and (integerp turn) (<= 1 turn (length raw)) (aref raw (1- turn)))))
        (unless (and actual (or (equal (plist-get prompt :preview) (plist-get actual :preview))
                                (and (eql turn (plist-get point :file-turn))
                                     (< (plist-get actual :pos) (plist-get point :record-start)
                                        (if (< turn (length raw)) (plist-get (aref raw turn) :pos)
                                          most-positive-fixnum)))))
          (error "Cannot verify migrated prompt in segment %d" number))
        (setf (plist-get item :pos) (plist-get actual :pos))))))

(defun niwa-migrate-session--reindex (refs number layout epoch)
  "Rebase REFS through verified LAYOUT for root NUMBER or child at EPOCH."
  (pcase-dolist (`(,type ,item ,prompt) refs)
    (pcase-exhaustive type
      (:history-copy-boundary (setf (caddr item) (plist-get layout :new-proof)))
      ((or :prompt-index :continuation) (niwa-migrate-session--prompt number layout item prompt))
      (:task-offset
       (setf (plist-get item :task-offset)
             (niwa-migrate-session--offset (plist-get item :task-offset) (plist-get layout :edits))))
      (:selection
       (when-let* ((digest (plist-get layout :selection)))
         (nconc item (list :selection (list epoch digest)))))
      (:input-boundary
       ;; Only divergence checks read it: earlier edits touch submitted input.
       ;; Compaction and rewritten rows leave old turns' boundaries behind, past
       ;; the end or inside a receipt.  Rounding up never exposes submitted text.
       (let ((input (plist-get item :input-boundary)))
         (setf (plist-get item :input-boundary)
               (cons (car input)
                     (niwa-migrate-session--offset (cdr input) (plist-get layout :edits) t))))))))

(defun niwa-migrate-session--index-transcript (refs directory entry epochs tasks file)
  "Index ENTRY in DIRECTORY using EPOCHS and TASKS, updating REFS.
FILE is the sidecar published with ENTRY.
Return the entry's layout and whether a native answer has neither a receipt
nor an edit."
  (let* ((name (car entry)) (props (cdr entry))
         (path (file-name-concat directory (plist-get props :published)))
         (number (niwa-session-artifacts-segment-number name))
         (identity (niwa-selection-identity name epochs))
         (conversation (car identity))
         (proven (gethash (cons conversation (plist-get props :sha256)) tasks))
         (task (or proven (gethash (cons conversation file) tasks)))
         (proof (caddr (cadr (assq :history-copy-boundary refs))))
         (layout (niwa-migrate-session--memo
                  (list 'layout path)
                  (lambda ()
                    (when niwa-migrate-session--progress (message "Indexing %s" name))
                    (niwa-migrate-session--convert-transcript path (not number) task proof)))))
    (setf (plist-get (cdr entry) :range)
          (niwa-session-artifacts-source-range name (plist-get layout :end) (gethash name epochs)))
    (when-let* ((digest (plist-get layout :digest)))
      (unless (and (equal proof (plist-get layout :proof))
                   (or (not proven) (equal proven (plist-get layout :task))))
        (error "Ambiguous ownership of migrated transcript: %s" name))
      (setf (plist-get (cdr entry) :migrated-from-sha256) (plist-get props :sha256)
            (plist-get (cdr entry) :sha256) digest)
      (niwa-migrate-session--reindex refs number layout (cdr identity)))
    (cons layout (and (assq :selection refs)
                      (not (or (plist-get layout :selection) (plist-get layout :applied)))))))

(defun niwa-migrate-session--new-file (directory)
  "Return the first unused publication file name in DIRECTORY."
  (cl-loop for index from 1 for file = (file-name-concat directory (format "%06d.data" index))
           unless (file-exists-p file) return file))

(defun niwa-migrate-session--v0.13.0-backfill (directory legacy &optional head report)
  "Convert LEGACY publications in DIRECTORY after all earlier steps.
Count missing native and ignored stale selections in REPORT for the
authoritative HEAD.
Archives keep the canonical child's original bytes but not necessarily its
current task offset.  Prefer an offset proved for those very bytes; compaction
can also archive bytes no retained generation published as the child's."
  (let ((tasks (make-hash-table :test #'equal)))
    (pcase-dolist (`(,file . ,manifests) legacy)
      (dolist (child (plist-get (niwa-migrate-session--read file) :agent-transcripts))
        (let ((name (plist-get (cdr child) :path))
              (task (list (plist-get (cdr child) :task-offset) (plist-get (cdr child) :agent-path))))
          (puthash (cons name file) (append task '(t)) tasks)
          (dolist (manifest manifests)
            (when-let* ((entry (assoc name (plist-get manifest :artifacts)))
                        (key (cons name (plist-get (cdr entry) :sha256))))
              (unless (equal task (gethash key tasks task)) (error "Ambiguous child task: %s" name))
              (puthash key task tasks))))))
    (pcase-dolist (`(,file . ,manifests) legacy)
      (let (converted)
        (dolist (manifest manifests)
          (let* ((entries (plist-get manifest :artifacts))
                 (epochs (niwa-selection-epochs (mapcar #'car entries)))
                 (data (niwa-migrate-session--read file))
                 (refs (niwa-migrate-session--coordinates data)) (plain 0) (stale 0))
            (dolist (entry entries)
              (when (niwa-selection-identity (car entry) epochs)
                (pcase-let ((`(,layout . ,missing)
                             (niwa-migrate-session--index-transcript
                              (gethash (car entry) refs) directory entry epochs tasks file)))
                  (when missing (cl-incf plain))
                  (cl-incf stale (plist-get layout :stale)))
                (remhash (car entry) refs)))
            (unless (zerop (hash-table-count refs)) (error "Missing referenced transcript"))
            (when (and report (eq manifest head))
              (let ((missing (cl-loop for (_ . history) in (plist-get data :external-conversations)
                                      for answer = (car (last (plist-get history :boundaries)))
                                      count (and answer (not (plist-get answer :selection))))))
                (setf (plist-get report :no-selection) plain
                      (plist-get report :stale-selections) stale
                      (plist-get report :unverifiable) (- missing plain))))
            (niwa-session-publication--validate-manifest manifest file)
            (if (or (not converted) (equal data converted)) (setq converted data)
              ;; A save can reuse the sidecar after a transcript row changed;
              ;; positions then differ and each generation needs its own.
              (let ((own (niwa-migrate-session--new-file (file-name-directory file)))
                    (entry (assoc "session.meta.eld" entries)))
                (niwa-migrate-session--write own (niwa-session-codec-validate-current-sidecar data))
                (setf (plist-get (cdr entry) :published) (file-relative-name own directory)
                      (plist-get (cdr entry) :sha256) (niwa-migrate-session--hash own))))))
        (niwa-migrate-session--write file (niwa-session-codec-validate-current-sidecar converted))))))

(defun niwa-migrate-session--seal-view (record)
  "Return the current transcript's body and projections, plain and under RECORD."
  (list (niwa-session-seal-text 0 (+ (niwa-selection-base)
                                     (- (point-max) (niwa-session-artifacts-content-start (current-buffer)))))
        (niwa-session-seal--projection nil)
        (and record (niwa-session-seal--projection record))))

(defun niwa-migrate-session--seal-segment (directory path manifest number)
  "Seal root segment NUMBER of MANIFEST, stored at PATH in private DIRECTORY.
Older manifests may name the same files, so write only new ones beside PATH
and point MANIFEST at them after they read back as the uncut transcript.
Return the tail's encoded size, or a string naming why nothing was sealed."
  (let* ((artifacts (plist-get manifest :artifacts))
         (name (niwa-session-artifacts-segment-path "" number))
         (data (niwa-migrate-session--read
                (file-name-concat directory (plist-get (cdr (assoc "session.meta.eld" artifacts)) :published))))
         (session (niwa-session--create
                   :save-path (file-name-as-directory directory) :current-segment number
                   :prompt-index (plist-get data :prompt-index)
                   :publication (niwa-session-publication--capture-publication directory manifest)))
         (niwa-session-seal--cache nil) written plan record view)
    (cl-labels ((restore ()
                  (niwa-history-search--restore (niwa-session-artifacts-read-artifact session name t))
                  (setq-local niwa--session session)
                  (setq buffer-file-coding-system 'utf-8-unix))
                (store (write)
                  (let ((file (niwa-migrate-session--new-file (file-name-directory path))))
                    (push file written)
                    (funcall write file)
                    (list :published (file-relative-name file directory)
                          :sha256 (niwa-migrate-session--hash file))))
                (artifact (logical text &optional begin)
                  (cons logical
                        (append (store (lambda (file) (niwa-migrate--replace file text)))
                                (when begin
                                  (list :range (niwa-session-artifacts-source-range
                                                logical (niwa-session-artifacts-source-length text)
                                                number begin)))))))
      (with-temp-buffer
        (restore)
        ;; Stored positions can be stale; a live seal follows a save that refreshes them.
        (niwa-session-artifacts-update-prompt-index session (current-buffer))
        (setq record (niwa-working-context-record)
              view (niwa-migrate-session--seal-view record)
              plan (niwa-session-seal--cut (current-buffer)))
        (unless (stringp plan)
          (setq plan (niwa-session-seal-prepare number plan record))))
      (if (stringp plan) plan
        (condition-case err
            (let* ((entry (plist-get plan :entry)) (cut (plist-get plan :cut))
                   (new (list (artifact (niwa-sealed-part-logical entry) (plist-get plan :part)
                                        (niwa-sealed-part-begin entry))
                              (artifact (niwa-sealed-part-index entry)
                                        (niwa-session-seal--index-text entry (plist-get plan :frame)))
                              (artifact name (plist-get plan :tail) (niwa-sealed-part-end entry)))))
              (setq artifacts (append (cl-remove name artifacts :key #'car :test #'equal) new)
                    ;; Read the parts back from their files.
                    niwa-session-seal--cache nil)
              (setf (niwa-session-publication session)
                    (niwa-session-publication--capture-publication
                     directory (list :sidecar "session.meta.eld" :artifacts artifacts)))
              (niwa-prompt-index-seal session (niwa-sealed-part-logical entry) cut
                                      (- (1+ (length (plist-get plan :part))) cut))
              (with-temp-buffer
                (restore)
                (niwa-session-seal-restore session number)
                (unless (and (equal record (niwa-working-context-record))
                             (cl-every #'niwa-session-seal--same-text-p
                                       view (niwa-migrate-session--seal-view record)))
                  (error "Sealed files differ from the uncut transcript"))
                (niwa-session-artifacts-update-prompt-index session (current-buffer)))
              (setf (plist-get data :prompt-index) (niwa-session-prompt-index session))
              (niwa-session-codec-validate-current-sidecar data)
              (setq artifacts
                    (cons (cons "session.meta.eld"
                                (store (lambda (file) (niwa-migrate-session--write file data))))
                          (cl-remove "session.meta.eld" artifacts :key #'car :test #'equal)))
              (niwa-session-publication--validate-manifest
               (list :sidecar "session.meta.eld" :artifacts artifacts) path)
              (setf (plist-get manifest :artifacts) artifacts)
              (string-bytes (plist-get plan :tail)))
          (error (mapc #'delete-file (cl-remove-if-not #'file-exists-p written))
                 (error-message-string err)))))))

(defun niwa-migrate-session--v0.13.0-seal (directory path manifest)
  "Seal the oversized current root segment of authoritative MANIFEST.
PATH is its file in the private copy DIRECTORY.  Return nil at or below
`niwa-session-seal-threshold'.  Otherwise return :seal-seconds with
:unsealed and a reason, or :oversized-tail and its bytes when the turns kept
in the tail still exceed the threshold.  Retained children seal when they next
settle."
  (let* ((artifacts (plist-get manifest :artifacts))
         (published (lambda (name)
                      (when-let* ((entry (cdr (assoc name artifacts))))
                        (file-name-concat directory (plist-get entry :published)))))
         (number (or (plist-get (niwa-migrate-session--read (funcall published "session.meta.eld"))
                                :current-segment)
                     1))
         (file (funcall published (niwa-session-artifacts-segment-path "" number)))
         (start (float-time)))
    (when (and file (> (file-attribute-size (file-attributes file)) niwa-session-seal-threshold))
      (when niwa-migrate-session--progress (message "Sealing segment %d" number))
      (let ((tail (condition-case err
                      (niwa-migrate-session--seal-segment directory path manifest number)
                    (error (error-message-string err)))))
        (append (list :seal-seconds (- (float-time) start))
                (cond ((stringp tail) (list :unsealed tail))
                      ((> tail niwa-session-seal-threshold) (list :oversized-tail tail))))))))

(defun niwa-migrate-session-copy (source destination &optional report)
  "Copy closed local SOURCE to new DESTINATION and convert its metadata.
Retain session identity, transcripts, artifacts and every publication head.
When supplied, update REPORT with the active native selection counts and
the outcome of `niwa-migrate-session--v0.13.0-seal'.
Return the count of distinct converted sidecar files.  Failure removes only
the new copy.  The caller must keep SOURCE closed throughout conversion."
  (setq source (directory-file-name (expand-file-name source))
        destination (directory-file-name (expand-file-name destination)))
  (when (or (file-remote-p source) (file-remote-p destination))
    (error "Migration requires local directories"))
  (unless (file-directory-p source) (error "Session directory does not exist"))
  (when (or (file-exists-p destination) (file-symlink-p destination)
            (file-in-directory-p destination source))
    (error "Destination must be new and outside the source session"))
  (let* ((files (directory-files-recursively source "." t))
         (lease (niwa-migrate-session--closed source))
         (sidecars (make-hash-table :test #'equal))
         (hashes (make-hash-table :test #'equal))
         (niwa-migrate-session--transcripts (make-hash-table :test #'equal))
         manifests legacy success)
    (dolist (file (cons source files))
      (when (or (file-symlink-p file)
                (not (or (file-directory-p file) (file-regular-p file))))
        (error "Session contains a link or special file: %s" file)))
    (niwa-migrate-session--v0.9.0-cards source)
    (make-directory destination)
    (set-file-modes destination #o700)
    (unwind-protect
        (progn
          (copy-directory source (file-name-as-directory destination) t nil t)
          (set-file-modes destination #o700)
          (dolist (file files)
            (let ((relative (file-relative-name file source)))
              (when (string-match-p
                     "\\`\\.publications/generation-[[:xdigit:]]\\{20\\}/manifest\\.eld\\'" relative)
                (let* ((path (file-name-concat destination relative))
                       (manifest (niwa-session-publication--validate-manifest
                                  (niwa-migrate-session--read path) path))
                       (entries (plist-get manifest :artifacts)))
                  ;; Collection may leave an older manifest naming files of a
                  ;; generation it removed.  Nothing can read that manifest;
                  ;; drop it from the copy, keeping its data files, which later
                  ;; manifests may still name.  The published head must be whole.
                  (unless (cl-every (lambda (entry)
                                      (file-regular-p
                                       (file-name-concat destination
                                                         (plist-get (cdr entry) :published))))
                                    entries)
                    (when (equal relative (niwa-migrate-session--head lease source))
                      (error "The published session head is incomplete"))
                    (delete-file path)
                    (setq entries nil manifest nil))
                  (dolist (entry entries)
                    (let* ((published (plist-get (cdr entry) :published))
                           (expected (plist-get (cdr entry) :sha256)))
                      (let* ((artifact (file-name-concat destination published))
                             (digest (or (gethash artifact hashes)
                                         (puthash artifact (niwa-migrate-session--hash artifact) hashes))))
                        (unless (equal expected digest)
                          (error "Artifact checksum mismatch: %s" published))
                        (when (equal (car entry) "session.meta.eld")
                          (puthash artifact (cons path (gethash artifact sidecars))
                                   sidecars)))))
                  (when manifest (push (cons path manifest) manifests))))))
          (let ((sidecar (file-name-concat destination "session.meta.eld")))
            (when (file-regular-p sidecar) (puthash sidecar 'fixed sidecars)))
          (when (zerop (hash-table-count sidecars))
            (signal 'niwa-migrate-session-unconvertible (list "no session metadata")))
          (let ((head (when-let* ((relative (niwa-migrate-session--head lease source)))
                        (file-name-concat destination relative)))
                dropped)
            (maphash
             (lambda (file owners)
               (condition-case err
                   (let* ((old (niwa-migrate-session--read file))
                          (heads (when (listp owners)
                                   (mapcar (lambda (path) (cdr (assoc path manifests))) owners)))
                          (data (niwa-migrate-session--sidecar old destination heads)))
                     (when (and (eq 'portable (plist-get data :authority-mode)) (not lease))
                       (error "Portable session is missing its released lease"))
                     (niwa-migrate-session--write file data)
                     (when (and heads (assoc "v0.13.0" (niwa-migrate-session--pending-steps old)))
                       (push (cons file heads) legacy)))
                 (niwa-migrate-invalid-permission-policy (signal (car err) (cdr err)))
                 (error
                  ;; An old retained generation whose sidecar no reader
                  ;; accepts, or a portable session's stale fixed cache, is
                  ;; dropped; authoritative sidecars must validate.
                  (if (or (and (eq owners 'fixed) (not lease))
                          (and (listp owners) (member head owners)))
                      (signal (car err) (cdr err))
                    (if (eq owners 'fixed)
                        (delete-file file)
                      (dolist (manifest owners)
                        (when (file-exists-p manifest) (delete-file manifest))
                        (setq manifests (cl-remove manifest manifests
                                                   :key #'car :test #'equal))))
                    (push file dropped)))))
             sidecars)
            (dolist (file dropped) (remhash file sidecars))
            (let ((manifest (cdr (assoc head manifests))))
              (niwa-migrate-session--v0.13.0-backfill destination legacy manifest report)
              (when (cl-some (lambda (item) (memq manifest (cdr item))) legacy)
                (nconc report (niwa-migrate-session--v0.13.0-seal destination head manifest)))))
          (clrhash hashes)
          (dolist (row manifests)
            (dolist (entry (plist-get (cdr row) :artifacts))
              (let ((file (file-name-concat destination (plist-get (cdr entry) :published))))
                (when (gethash file sidecars)
                  (setf (plist-get (cdr entry) :sha256)
                        (or (gethash file hashes)
                            (puthash file (niwa-migrate-session--hash file) hashes))))))
            (niwa-migrate-session--write (car row) (cdr row)))
          (unless (equal lease (niwa-migrate-session--closed source))
            (error "Source lease changed during migration; keep it closed and retry"))
          (setq success t)
          (hash-table-count sidecars))
      (unless success (delete-directory destination t)))))

(defun niwa-migrate-session--snapshot (directory &optional no-hash)
  "Return a sorted content and metadata fingerprint of safe DIRECTORY.
Refuse links and special files before reading or copying their contents.
With NO-HASH, only refuse them; the fingerprint then omits file contents."
  (let (snapshot)
    (dolist (file (cons directory (directory-files-recursively directory "." t)))
      (when (or (file-symlink-p file)
                (not (or (file-directory-p file) (file-regular-p file))))
        (error "Session contains a link or special file: %s" file))
      (let ((attributes (file-attributes file 'integer)))
        (push (list (file-relative-name file directory)
                    (file-attribute-type attributes)
                    (file-attribute-modes attributes)
                    (file-attribute-modification-time attributes)
                    (unless (or no-hash (file-directory-p file))
                      (niwa-migrate-session--hash file)))
              snapshot)))
    (sort snapshot (lambda (a b) (string< (car a) (car b))))))

(defun niwa-migrate-session--children (sessions)
  "List visible directories in SESSIONS unless a migration holds the lock."
  ;; Between the two install renames, even the only session can be hidden.
  (let ((entries (directory-files sessions t "\\`\\(?:[^.]\\|\\.migration-lock\\'\\)"))
        (lock (file-name-concat sessions ".migration-lock")))
    (when (member lock entries) (niwa-migrate--locked lock))
    (cl-remove-if-not #'file-directory-p entries)))

(defun niwa-migrate-session--directories (directory)
  "Resolve local DIRECTORY to a list of session directories.
Accept one session, a project root, or its `.niwa/sessions' container."
  (when (file-remote-p directory)
    (error "Migration requires local directories"))
  (setq directory (directory-file-name (expand-file-name directory)))
  (unless (file-directory-p directory)
    (error "Migration directory does not exist: %s" directory))
  (let ((path directory))
    (while path
      (when (file-symlink-p path)
        (error "Migration directory contains a symbolic link: %s" path))
      (setq path (unless (equal path "/")
                   (directory-file-name (file-name-directory path))))))
  (cond
   ((or (directory-files directory nil "\\`session\\.meta\\.")
        (file-directory-p (file-name-concat directory ".lease"))
        (file-directory-p (file-name-concat directory ".publications")))
    (list directory))
   ((file-directory-p (file-name-concat directory ".niwa"))
    (when (file-symlink-p (file-name-concat directory ".niwa"))
      (error "Project state directory is a symbolic link"))
    (let ((sessions (file-name-concat directory ".niwa" "sessions")))
      (when (file-symlink-p sessions)
        (error "Sessions directory is a symbolic link: %s" sessions))
      (when (file-directory-p sessions)
        (niwa-migrate-session--children sessions))))
   ((and (equal (file-name-nondirectory directory) "sessions")
         (equal (file-name-nondirectory
                 (directory-file-name (file-name-directory directory))) ".niwa"))
    (niwa-migrate-session--children directory))
   (t (error "Expected a session directory or project directory: %s" directory))))

(defun niwa-migrate-session--authoritative-data (directory lease)
  "Read DIRECTORY's authoritative sidecar using captured LEASE.
Only a portable session released without ever publishing returns nil."
  (let ((sidecar
         (if (file-directory-p (file-name-concat directory ".lease"))
             (when-let* ((head (niwa-migrate-session--head lease directory)))
               (or (plist-get (niwa-session-publication-read directory head) :sidecar)
                   (error "Missing published session metadata")))
           (file-name-concat directory "session.meta.eld"))))
    (when sidecar
      (or (niwa-migrate-session--read sidecar)
          (error "Empty authoritative session metadata: %s" sidecar)))))

(defun niwa-migrate-session--install (source staged)
  "Replace SOURCE with validated STAGED and return the original's backup path.
An ordinary failed install restores SOURCE.  Never remove an original backup,
even when rollback itself fails.  A successful install removes SOURCE's
older backups: the new one is a later state of the same session."
  (let* ((parent (file-name-directory source))
         (name (file-name-nondirectory source))
         (container (make-temp-file
                     (file-name-concat parent (concat ".migration-backup-" name "-")) t))
         (backup (file-name-concat container "session"))
         (inhibit-quit t))
    (unwind-protect
        (progn
          (rename-file source backup)
          (condition-case err
              (rename-file staged source)
            (error
             (condition-case rollback
                 (rename-file backup source)
               (error
                (error "Install failed (%s); rollback failed (%s); original is at %s"
                       (error-message-string err) (error-message-string rollback) backup)))
             (signal (car err) (cdr err))))
          (niwa-migrate-session--remove-superseded-backups parent name container)
          backup)
      (unless (file-exists-p backup)
        (delete-directory container)))))

(defun niwa-migrate-session--remove-superseded-backups (parent name keep)
  "Delete NAME's migration backups in PARENT other than container KEEP."
  (dolist (old (directory-files
                parent t (concat "\\`\\.migration-backup-" (regexp-quote name)
                                 "-[[:alnum:]]+\\'")))
    (unless (or (equal (file-name-as-directory old) (file-name-as-directory keep))
                (file-symlink-p old)
                (not (file-directory-p old)))
      (delete-directory old t))))

(defun niwa-migrate-session--one (source)
  "Migrate one closed SOURCE and return its status plist.
A SOURCE in an older layout is first copied and converted by the steps'
layouts, so the rest of the conversion reads and validates the current one.
The caller owns serialization and reports ordinary failures per session."
  (when niwa-migrate-session--progress (message "Checking session %s" (file-name-nondirectory source)))
  (let* ((before (niwa-migrate-session--snapshot source))
         (lease (niwa-migrate-session--closed source t))
         (relayout (niwa-migrate-session--layouts source))
         (container (make-temp-file
                     (file-name-concat (file-name-directory source) ".migration-stage-") t))
         (staged (file-name-concat container "session"))
         (report (list :status 'migrated :no-selection 0 :unverifiable 0 :stale-selections 0))
         (work source))
    (cl-flet ((unchanged ()
                (unless (and (equal before (niwa-migrate-session--snapshot source))
                             (equal lease (niwa-migrate-session--closed source t)))
                  (error "Source changed during migration; keep it closed and retry"))))
      (unwind-protect
          (progn
            (when relayout
              (setq work (file-name-concat container "relayout"))
              (make-directory work)
              (set-file-modes work #o700)
              (copy-directory source (file-name-as-directory work) t nil t)
              (niwa-migrate-session--layouts work t))
            (let ((data (niwa-migrate-session--authoritative-data
                         work (niwa-migrate-session--closed work))))
              (unless data (niwa-migrate-session--v0.9.0-cards work))
              (cond
               ((and (null data) (not relayout)) (list :status 'empty))
               ((null data)
                ;; Never published: convert a fixed cache, or drop it like any
                ;; stale portable cache.
                (when-let* ((fixed (file-name-concat work "session.meta.eld"))
                            ((file-exists-p fixed)))
                  (condition-case nil
                      (niwa-migrate-session--write
                       fixed (niwa-migrate-session--sidecar (niwa-migrate-session--read fixed)))
                    (error (delete-file fixed))))
                (unchanged)
                (list :status 'migrated :backup (niwa-migrate-session--install source work)))
               (t
                (niwa-migrate-session--sidecar data)
                (niwa-migrate-session-copy work staged report)
                (unchanged)
                (if (and (not relayout)
                         (equal (plist-get data :version) niwa-session-codec-format-version))
                    (list :status 'current)
                  (plist-put report :backup (niwa-migrate-session--install source staged)))))))
        (when (file-directory-p container)
          (delete-directory container t))))))

(defun niwa-migrate-sessions (directory)
  "Migrate supported sessions under local DIRECTORY to the current format.
DIRECTORY is a session, project, or `.niwa/sessions' directory.  Return
rows with :status, :backup, :no-selection and :unverifiable counts or :reason.
A row whose active segment was oversized adds :seal-seconds and possibly
:unsealed or :oversized-tail, as `niwa-migrate-session--v0.13.0-seal' says.
STATUS is migrated, current, empty, or failed.  Failed sessions stay in place;
independent sessions continue.  Unsafe ownership aborts before any writes."
  (let* ((directories (niwa-migrate-session--directories directory))
         (niwa-migrate-session--clean-cards (make-hash-table :test #'equal))
         (project (not (equal (car directories)
                              (directory-file-name (expand-file-name directory))))))
    (when directories
      ;; Refuse unsafe ownership in any selected session before writing.
      (dolist (source directories)
        (when (file-symlink-p source)
          (error "Session directory is a symbolic link: %s" source))
        (niwa-migrate-session--closed source t)
        (when project (niwa-migrate-session--layouts source)))
      (niwa-migrate--with-lock
       (file-name-concat (file-name-directory (car directories)) ".migration-lock")
       (lambda ()
         (when project
           (dolist (source directories)
             (niwa-migrate-session--snapshot source t)
             (niwa-migrate-session--v0.9.0-cards source)))
         ;; Newest first: session names start with their creation time, so
         ;; recent sessions become usable before old, large ones finish.
         (mapcar (lambda (source)
                   (cons (file-name-nondirectory source)
                         (condition-case err
                             (niwa-migrate-session--one source)
                           (error (list :status 'failed :reason (error-message-string err))))))
                 (reverse directories)))))))

;;
;;; Workspace and user state

(defconst niwa-migrate-workspace--v0.6.0-families
  '("\\`\\(?:permissions\\|input-history\\|skills-state\\)\\.el\\'"
    "\\`artifacts/\\.state/[^/]+/\\(?:meta\\|versions/index\\)\\.el\\'"
    "\\`schedules/[^/]+/\\(?:schedule\\|runs/[0-9]+\\)\\.el\\'"
    "\\`leases/\\(?:artifacts/[^/]+\\|instructions\\)/\\(?:[0-9]\\{20\\}\\|\\(?:fences/fence\\|requests/\\(?:request\\|decision\\)\\)-[0-9]\\{20\\}\\)\\.el\\'"
    "\\`state/diagnostics/telemetry-log\\.el\\(?:\\.1\\)?\\'"
    "\\`state/shared-notes/\\(?:cycle\\|observation\\)\\.el\\'"
    "\\`state/journal/passes/[0-9a-f]\\{64\\}/\\(?:prepared\\|accepted\\)\\.el\\'"
    "\\`state/journal/\\(?:decision-slots\\|decisions\\|writes\\)/[^/]+\\.el\\'")
  "Workspace files named `.el' in v0.6.0, relative to the workspace `.niwa'.
Expiry records name the journal ones; they are rewritten with them.")

(defconst niwa-migrate-user--v0.6.0-families
  '("\\`\\(?:permissions\\|trusted-hooks\\|lobbies\\|plugin-update-check\\)\\.el\\'"
    "\\`\\(?:wake-ups\\|workspace-schedules\\)/[0-9a-f]\\{32\\}\\.el\\'")
  "User files named `.el' in v0.6.0, relative to `niwa-user-dir'.")

(defun niwa-migrate--files (directory &optional skip)
  "Return the `.el' and `.el.1' files below DIRECTORY, or nil when it is absent.
Do not descend into the top-level directories named in SKIP."
  (when (file-directory-p directory)
    (directory-files-recursively
     directory "\\.el\\(?:\\.1\\)?\\'" nil
     (lambda (subdirectory)
       (not (member (file-relative-name subdirectory directory) skip))))))

(defun niwa-migrate--replace (file text)
  "Atomically replace FILE with TEXT, written as UTF-8."
  (let ((temporary (make-temp-file (concat file ".migrating-")))
        (coding-system-for-write 'utf-8-unix))
    (write-region text nil temporary nil 'silent)
    (rename-file temporary file t)))

(defun niwa-migrate--read-text (file)
  "Return FILE's exact content decoded as UTF-8."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents file))
    (buffer-string)))

(defun niwa-migrate-workspace--capture-writes (journal)
  "Return the (FILE . TEXT) writes respelling v0.6.0 heads in JOURNAL's captures.
A capture descriptor's source revision hashes its publication head.  An
unsettled capture has published nothing, so its revision lives only in the
descriptor and is recomputed with the head; the session pass respells the
matching pin.  A descriptor whose revision does not match its head is refused."
  (let ((captures (file-name-concat journal "captures")) writes)
    (when (file-directory-p captures)
      (dolist (path (directory-files-recursively captures "\\`capture\\.json\\'"))
        (let* ((text (niwa-migrate--read-text path))
               (record (json-parse-string text :object-type 'plist :array-type 'list
                                          :null-object nil :false-object nil))
               (head (plist-get record :head)))
          (when (and (stringp head) (string-suffix-p "/manifest.el" head))
            (let* ((sources (plist-get record :sources))
                   (old (niwa-journal-capture--source-revision head sources))
                   (new (niwa-journal-capture--source-revision (concat head "d") sources)))
              (unless (equal old (plist-get (plist-get record :metadata) :source-revision))
                (error "Capture source revision does not match its head: %s" path))
              (push (cons path (string-replace
                                (format "\"source-revision\":\"%s\"" old)
                                (format "\"source-revision\":\"%s\"" new)
                                (string-replace (format "\"head\":\"%s\"" head)
                                                (format "\"head\":\"%sd\"" head)
                                                text)))
                    writes))))))
    (nreverse writes)))

(defun niwa-migrate-workspace--expiry-writes (journal)
  "Return the (FILE . TEXT) writes renaming private paths in JOURNAL's expiry records.
JOURNAL is the workspace's `state/journal' directory.  A private path is
renamed exactly when the workspace families rename its file.  An accepted
record is bound by hash: its claim outcome and completion receipt hold the
hash of its exact bytes, so they come first and accept either hash, letting
an interrupted run repeat.  Reads and parses every record before any write."
  (let ((expiry (file-name-concat journal "expiry")) writes)
    (when (file-directory-p expiry)
      (dolist (path (directory-files expiry t "\\`[0-9a-f]\\{64\\}\\.json\\'"))
        (let* ((text (niwa-migrate--read-text path))
               (object (json-parse-string text))
               changed)
          (seq-doseq (entry (gethash "entries" object))
            (seq-doseq (record (gethash "private" entry))
              (let ((file (gethash "file" record)))
                (when (niwa-migrate--family-p (concat "state/journal/" file)
                                              niwa-migrate-workspace--v0.6.0-families)
                  (puthash "file" (niwa-migrate--eld-name file) record)
                  (setq changed t)))))
          (when changed
            (let* ((new (decode-coding-string (json-serialize object) 'utf-8-unix))
                   (hashes (list (secure-hash 'sha256 text) (secure-hash 'sha256 new)))
                   (outcome (file-name-concat
                             journal "mutation"
                             (format "%020d.outcome" (gethash "generation" object))))
                   (done (concat path ".done")))
              (when (file-exists-p outcome)
                (let ((record (json-parse-string (niwa-migrate--read-text outcome))))
                  (when (member (gethash "payload" record) hashes)
                    (puthash "payload" (cadr hashes) record)
                    (push (cons outcome (decode-coding-string (json-serialize record) 'utf-8-unix))
                          writes))))
              (when (and (file-exists-p done) (member (niwa-migrate--read-text done) hashes))
                (push (cons done (cadr hashes)) writes))
              (push (cons path new) writes))))))
    (nreverse writes)))

(defun niwa-migrate-workspace--v0.8.0-instruction-move (state)
  "Plan the instruction store move under workspace directory STATE."
  (let* ((old (seq-filter (lambda (path) (or (file-symlink-p path) (file-exists-p path)))
                          (mapcar (lambda (name) (file-name-concat state name))
                                  '("instructions.el" "instructions.eld"))))
         (parent (file-name-concat state "state"))
         (target (file-name-concat parent "instructions.eld")))
    (when old
      (when (or (cdr old) (file-exists-p target) (file-symlink-p target))
        (error "Multiple instruction stores under %s; keep copies and reconcile them before migrating" state))
      (unless (and (file-regular-p (car old)) (file-readable-p (car old))
                   (not (file-symlink-p (car old))) (not (file-symlink-p parent))
                   (or (not (file-exists-p parent)) (file-directory-p parent)))
        (error "Not a regular instruction store move: %s to %s" (car old) target))
      (cons (car old) target))))

(defun niwa-migrate-workspace--v0.9.0-plugin-move (state)
  "Plan moving untracked activation under workspace directory STATE.
Return a move, `unknown' when Git cannot classify plugins.eld, or nil."
  (let* ((root (file-name-directory (expand-file-name state)))
         (old (file-name-concat state "plugins.el"))
         (project (file-name-concat state "plugins.eld"))
         (parent (file-name-concat state "state"))
         (target (file-name-concat parent "plugins.eld"))
         (source (if (or (file-exists-p old) (file-symlink-p old)) old project)))
    (when (or (file-exists-p source) (file-symlink-p source))
      (when (and (equal source old) (or (file-exists-p project) (file-symlink-p project)))
        (error "Both %s and %s exist; resolve them before migrating" old project))
      (pcase (niwa-plugins--tracking root (expand-file-name source))
       ('untracked
        (when (or (file-exists-p target) (file-symlink-p target))
          (error "Multiple plugin states under %s; keep copies and reconcile them before migrating" state))
        (unless (and (file-regular-p source) (not (file-symlink-p source))
                     (not (file-symlink-p parent))
                     (or (not (file-exists-p parent)) (file-directory-p parent)))
          (error "Not a regular plugin state move: %s to %s" source target))
        (niwa-plugins--parse-strict (niwa-migrate--read-text source) source)
        (cons source target))
       ((guard (equal source old))
        (error "Cannot prove %s untracked; check Git and rename shared activation to %s in Git" old project))
       ('unknown 'unknown)))))

(defun niwa-migrate-workspace--v0.9.0-drop-plugin-base (state)
  "Remove the obsolete untracked adoption baseline under STATE after activation exists."
  (let* ((parent (file-name-concat state "state"))
         (base (file-name-concat parent "plugins-legacy.eld"))
         (local (file-name-concat parent "plugins.eld")))
    (when (and (file-regular-p base) (not (file-symlink-p parent))
               (not (file-symlink-p base)) (file-regular-p local)
               (not (file-symlink-p local))
               (eq 'untracked (niwa-plugins--tracking (file-name-directory state) base)))
      (delete-file base)
      t)))

(defun niwa-migrate-workspace--v0.8.0-overlap-index (path id last)
  "Return the newest overlap candidate before LAST for schedule ID at PATH."
  (unless (integerp last) (error "Invalid schedule overlap index source: %s" path))
  (let ((runs (file-name-concat (file-name-directory path) "runs")) previous seen-last)
    (when (file-symlink-p runs) (error "Symbolic link: %s" runs))
    (dolist (file (directory-files runs t "\\`[0-9]+\\.eld?\\'"))
      (unless (and (file-regular-p file) (not (file-symlink-p file)))
        (error "Not a regular schedule run file: %s" file))
      (let* ((run (niwa-migrate-session--read file))
             (at (plist-get run :scheduled-at)))
        (unless (and (niwa-workspace-schedule-run-p run)
                     (equal id (plist-get run :schedule-id))
                     (equal (number-to-string at) (file-name-base file)))
          (error "Invalid schedule run: %s" file))
        (when (= at last) (setq seen-last t))
        (when (and (< at last) (niwa-workspace-schedule--overlap-candidate-p run))
          (setq previous (max at (or previous at))))))
    (unless seen-last (error "Missing last scheduled run for %s" path))
    previous))

(defun niwa-migrate-workspace--schedule-writes (state)
  "Plan offline schedule migrations under workspace directory STATE."
  (let ((schedules (file-name-concat state "schedules")) (indexes 0) (policies 0) (presets 0) writes)
    (when (file-symlink-p schedules) (error "Symbolic link: %s" schedules))
    (when (file-directory-p schedules)
      (dolist (directory (directory-files schedules t "\\`s-[0-9a-f]\\{6\\}\\'"))
        (when (file-symlink-p directory) (error "Symbolic link: %s" directory))
        (dolist (path (and (file-directory-p directory)
                           (directory-files directory t "\\`schedule\\.eld?\\'")))
          (unless (and (file-regular-p path) (not (file-symlink-p path)))
            (error "Not a regular schedule file: %s" path))
          (let* ((job (niwa-migrate-session--read path))
                 (last (plist-get job :last-scheduled-at))
                 (id (file-name-nondirectory directory))
                 (index (and last (not (plist-member job :last-claimed-at))))
                 (preset (niwa-migrate--v0.11.0-preset (plist-get job :preset)))
                 (policy (plist-get job :policy))
                 (converted (niwa-migrate--v0.8.0-policy policy)))
            (when (or preset index (not (eq policy converted)))
              (unless (equal (plist-get job :id) id) (error "Mismatched schedule ID: %s" path))
              (when preset
                (setf (plist-get job :preset) preset)
                (cl-incf presets))
              (when index
                (setq job (plist-put job :last-claimed-at
                                     (niwa-migrate-workspace--v0.8.0-overlap-index path id last)))
                (cl-incf indexes))
              (unless (eq policy converted)
                (setq job (plist-put job :policy converted))
                (cl-incf policies))
              (let ((print-length nil) (print-level nil) (print-circle t))
                (push (cons path (prin1-to-string job)) writes)))))))
    (list :writes (nreverse writes) :overlap indexes :policies policies :presets presets)))

(defun niwa-migrate-workspace--store-writes (file)
  "Plan report and preset changes in workspace store FILE before any move."
  (when (file-symlink-p file) (error "Symbolic link: %s" file))
  (when (file-exists-p file)
    (unless (file-regular-p file) (error "Not a regular workspace store: %s" file))
    (let ((store (niwa-migrate-session--read file)) changed)
      (cl-flet ((preset (settings &optional note)
                  (when-let* ((new (niwa-migrate--v0.11.0-preset (plist-get settings :preset) note)))
                    (setf (plist-get settings :preset) new)
                    (setq changed t))))
        (pcase (file-name-base file)
          ("instructions"
           (dolist (entry (plist-get store :files))
             (dolist (record (plist-get (cdr entry) :instructions))
               (preset (plist-get (plist-get record :properties) 'niwa-note-settings) t)))
           (when (and changed (not (eql (plist-get store :format) 2)))
             (error "Unsupported instruction store format in %s" file)))
          ("coordination"
           (dolist (request (plist-get store :requests))
             (preset (plist-get request :launch))
             ;; Before structured reports, only the report body was saved.
             (when (and (plist-get request :report) (not (plist-member request :state)))
               (nconc request (list :state (if (plist-get request :assignment-refused) 'dropped 'ready)))
               (setq changed t))))
          ("inbox"
           (dolist (thread (plist-get store :threads))
             (let ((assignment (plist-get (plist-get thread :router) :assignment)))
               (preset (plist-get assignment :launch)))))))
      (when changed
        (let ((print-length nil) (print-level nil) (print-circle nil))
          (list (cons file (prin1-to-string store))))))))

(defun niwa-migrate-workspace--plan (state)
  "Validate workspace STATE and return its pending changes without applying them."
  (let* ((dir (file-name-concat state "state"))
         (journal (file-name-concat dir "journal"))
         (instruction (niwa-migrate-workspace--v0.8.0-instruction-move state)))
    (when (file-symlink-p dir) (error "Symbolic link: %s" dir))
    (list instruction
          (niwa-migrate--moves
           (niwa-migrate--files state '("sessions" "worktrees" "shared" "memory"))
           state niwa-migrate-workspace--v0.6.0-families)
          (niwa-migrate-workspace--schedule-writes state)
          (append (niwa-migrate-workspace--capture-writes journal)
                  (niwa-migrate-workspace--expiry-writes journal)
                  (niwa-migrate-workspace--store-writes
                   (or (car instruction) (file-name-concat dir "instructions.eld")))
                  (niwa-migrate-workspace--store-writes (file-name-concat dir "coordination.eld"))
                  (niwa-migrate-workspace--store-writes (file-name-concat dir "inbox.eld")))
          ;; Check the index after the other scans, just before moving.
          (niwa-migrate-workspace--v0.9.0-plugin-move state))))

(defun niwa-migrate-workspace (root)
  "Migrate the persisted workspace state of project ROOT.
Return a plist with status `migrated' or `current' and any changed counts.
Refuse before writing anything while a session is live, when both spellings
of a file exist, or when a record is unreadable."
  (let ((state (file-name-concat (directory-file-name (expand-file-name root)) ".niwa")))
    (when (file-symlink-p state)
      (error "Project state directory is a symbolic link"))
    (unless (file-directory-p state)
      (error "No project state directory: %s" state))
    (dolist (session (niwa-migrate-session--directories root))
      (niwa-migrate-session--closed session t))
    (niwa-migrate--with-lock
     (file-name-concat state ".migration-lock")
     (lambda ()
       (pcase-let ((`(,instruction ,moves ,schedules ,writes ,plugin)
                    (niwa-migrate-workspace--plan state)))
         (when (consp plugin)
           (make-directory (file-name-directory (cdr plugin)) t)
           (rename-file (car plugin) (cdr plugin)))
         (dolist (write (append writes (plist-get schedules :writes)))
           (niwa-migrate--replace (car write) (cdr write)))
         (when instruction
           (make-directory (file-name-directory (cdr instruction)) t)
           (push instruction moves))
         (niwa-migrate--apply-moves moves)
         (when (consp plugin) (push plugin moves))
         (let ((removed (niwa-migrate-workspace--v0.9.0-drop-plugin-base state))
               (records (cl-count-if (lambda (write) (string-match-p "/expiry/[^/]+\\.json\\'" (car write)))
                                     writes)))
           (append (if (or removed moves writes (plist-get schedules :writes))
                       (list :status 'migrated :files (length moves) :expiry records
                             :overlap (plist-get schedules :overlap) :policies (plist-get schedules :policies)
                             :presets (plist-get schedules :presets))
                     (list :status 'current))
                   (when removed '(:plugin-base-removed t))
                   (when (eq plugin 'unknown) '(:plugin-tracking-unknown t)))))))))

(defun niwa-migrate-user ()
  "Rename the user-level persisted state to `.eld'.
Cover `niwa-user-dir' and the XDG state directory's `niwa' directory.  A batch
run reads neither init file nor customization, so point it at another user
directory with HOME or `--eval \\='(setq niwa-user-dir ...)'.
Return (:status migrated :files N) or (:status current)."
  (let* ((user (file-name-as-directory (expand-file-name niwa-user-dir)))
         (xdg (file-name-as-directory
               (expand-file-name "niwa" (or (getenv "XDG_STATE_HOME") "~/.local/state/"))))
         (moves (append
                 (niwa-migrate--moves
                  (append (niwa-migrate--files user '("plugins" "native" "whiteboard-libraries"
                                                      "claude-agent-logs" "skills" "memory")))
                  user niwa-migrate-user--v0.6.0-families)
                 (niwa-migrate--moves (niwa-migrate--files xdg) xdg
                                      '("\\`remote-notes\\.el\\'")))))
    (if (null moves)
        (list :status 'current)
      (niwa-migrate--with-lock
       (file-name-concat (if (file-directory-p user) user xdg) ".migration-lock")
       (lambda () (niwa-migrate--apply-moves moves)))
      (list :status 'migrated :files (length moves)))))

(defun niwa-migrate-project (directory)
  "Migrate sessions under DIRECTORY and, for a project root, its workspace state.
Return the session rows of `niwa-migrate-sessions', followed by a
\"workspace\" row when DIRECTORY is a project root."
  (let ((state (file-name-concat directory ".niwa")))
    (when (file-directory-p state)
      (when (file-symlink-p state) (error "Project state directory is a symbolic link"))
      ;; Refuse known conflicts before staging sessions.  Recheck under lock
      ;; rather than applying a plan made before the session pass.
      (let ((lock (file-name-concat state ".migration-lock")))
        (when (or (file-exists-p lock) (file-symlink-p lock)) (niwa-migrate--locked lock)))
      (niwa-migrate-workspace--plan state))
    (let ((report (niwa-migrate-sessions directory)))
      (if (file-directory-p state)
          (append report
                  (list (cons "workspace"
                              (condition-case err
                                  (niwa-migrate-workspace directory)
                                (error (list :status 'failed
                                             :reason (error-message-string err)))))))
        report))))

(defun niwa-migrate-session--seal-summary (result)
  "Return the sealing part of migrated RESULT's command-line row, or \"\"."
  (let ((seconds (plist-get result :seal-seconds)))
    (cond ((not seconds) "")
          ((plist-get result :unsealed)
           (format "; WARNING: left unsealed after %.2f s: %s" seconds (plist-get result :unsealed)))
          (t (format "; sealed in %.2f s%s" seconds
                     (if-let* ((bytes (plist-get result :oversized-tail)))
                         (format "; WARNING: %d bytes stay in the live segment" bytes) ""))))))

(defun niwa-migrate-session-main ()
  "Migrate the DIRECTORY, or with `--user' the user state, from the command line."
  (let ((args command-line-args-left)
        (niwa-migrate-session--progress t)
        (usage (concat "Usage: niwa-migrate-session-main -- DIRECTORY\n"
                       "       niwa-migrate-session-main -- --user\n"
                       "DIRECTORY is a closed session, project, or .niwa/sessions directory;"
                       " a project also migrates its workspace state.\n"
                       "--user migrates the user-level state.\n")))
    (setq command-line-args-left nil)
    (when (equal (car args) "--") (setq args (cdr args)))
    (if (equal args '("--help"))
        (princ usage)
      (unless (= (length args) 1) (error "%s" (string-trim-right usage)))
      (let* ((report (if (equal args '("--user"))
                         (list (cons "user" (niwa-migrate-user)))
                       (niwa-migrate-project (car args))))
             (failed (cl-count-if (lambda (row) (eq (plist-get (cdr row) :status) 'failed))
                                  report)))
        (dolist (row report)
          (let* ((result (cdr row))
                 (status (plist-get result :status)))
            (princ (format "%s: %s%s\n" (car row) (upcase (symbol-name status))
                           (pcase status
                             ('migrated
                              (if (plist-get result :backup)
                                  (format " (backup: %s; %d native histories with no selection%s%s%s)"
                                          (plist-get result :backup) (or (plist-get result :no-selection) 0)
                                          (if (zerop (or (plist-get result :unverifiable) 0)) ""
                                            (format "; WARNING: %d unverifiable native histories"
                                                    (plist-get result :unverifiable)))
                                          (if (zerop (or (plist-get result :stale-selections) 0)) ""
                                            (format "; WARNING: %d context selections no longer match; full history kept"
                                                    (plist-get result :stale-selections)))
                                          (niwa-migrate-session--seal-summary result))
                                (format " (%d files renamed%s%s%s%s)" (plist-get result :files)
                                        (if (plist-get result :expiry)
                                            (format ", %d expiry records rewritten"
                                                    (plist-get result :expiry))
                                          "")
                                        (if (plist-get result :overlap)
                                            (format ", %d schedule overlap indexes written"
                                                    (plist-get result :overlap))
                                          "")
                                        (if (> (or (plist-get result :policies) 0) 0)
                                            (format ", %d schedule policies migrated" (plist-get result :policies))
                                          "")
                                        (if (> (or (plist-get result :presets) 0) 0)
                                            (format ", %d schedule presets migrated" (plist-get result :presets))
                                          ""))))
                             ('failed (format " (%s)" (plist-get result :reason)))
                             (_ ""))))
            (when (plist-get result :plugin-tracking-unknown)
              (princ "Left .niwa/plugins.eld in place: Git could not determine whether it is tracked.\n"))
            (when (plist-get result :plugin-base-removed)
              (princ "Removed obsolete .niwa/state/plugins-legacy.eld.\n"))))
        (when-let* ((times (delq nil (mapcar (lambda (row) (plist-get (cdr row) :seal-seconds)) report))))
          (princ (format "Sealing took %.2f s in total.\n" (apply #'+ times))))
        (princ (format "%d items checked; %d failed; target %s.\n"
                       (length report) failed niwa-session-codec-format-version))
        (when (> failed 0)
          (error "%d items failed migration checks; see above" failed))))))

(provide 'niwa-migrate-session)
;;; migrate-sessions.el ends here
