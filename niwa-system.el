;;; niwa-system.el -- System prompt -*- lexical-binding: t -*-

;;; Commentary:

;; System prompts are assembled from ordered profiles.  Profiles choose
;; reusable named components or inline file/text components; their list
;; order is the rendered order.  Dynamic components receive request-time
;; workspace, directory, session, and buffer context.

;;; Code:

(require 'niwa-utilities)

(require 'niwa-engine)
(require 'niwa-report)
(require 'niwa-structs)

(eval-when-compile
  (require 'cl-lib)
  (require 'gptel-request))

(require 'subr-x)

;; `gptel'
(declare-function gptel--model-name "ext:gptel" (model))
(declare-function gptel--parse-directive "ext:gptel-request" (directive &optional raw))
(declare-function gptel--parse-tools "ext:gptel-request" (backend tools))
(declare-function gptel-backend-name "ext:gptel" (cl-x) t)
(declare-function gptel-tool-args "ext:gptel-request" (cl-x) t)
(declare-function gptel-tool-category "ext:gptel-request" (cl-x) t)
(declare-function gptel-tool-description "ext:gptel-request" (cl-x) t)
(declare-function gptel-tool-name "ext:gptel-request" (cl-x) t)
(defvar gptel-backend)
(defvar gptel-model)
(defvar gptel-reasoning-effort)
(defvar gptel-system-prompt)
(defvar gptel-tools)

;; `niwa-coordination'
(declare-function niwa-coordination-completion-metadata "niwa-coordination" (session))
(declare-function niwa-coordination-externally-triggered-p "niwa-coordination" (session))
(autoload 'niwa-coordination-completion-metadata "niwa-coordination")
(autoload 'niwa-coordination-externally-triggered-p "niwa-coordination")

;; `niwa-agents'
(declare-function niwa-agent-invocation-path "niwa-agents" (cl-x) t)

;; `niwa-execution'
(declare-function niwa-execution-long-running-work "niwa-execution" (session owner))
(autoload 'niwa-execution-long-running-work "niwa-execution")

;; `niwa-goal'
(declare-function niwa-goal-active-context "niwa-goal" (session))

;; `niwa-journal-index'
(declare-function niwa-journal-index-observation "niwa-journal-index" (workspace))
(autoload 'niwa-journal-index-observation "niwa-journal-index")

;; `niwa-prompt-overrides'
(autoload 'niwa-prompt-overrides-snapshot "niwa-prompt-overrides")
(autoload 'niwa-prompt-overrides-resolve "niwa-prompt-overrides")

;; `niwa-resource'
(declare-function niwa-resource-memory-discovery "niwa-resource" (root links))
(declare-function niwa-resource-memory-discovery-links "niwa-resource" (body))
(declare-function niwa-resource-memory-resolve-root "niwa-resource" (workspace root roots))
(autoload 'niwa-resource-memory-discovery "niwa-resource")
(autoload 'niwa-resource-memory-discovery-links "niwa-resource")
(autoload 'niwa-resource-memory-resolve-root "niwa-resource")

;; `niwa-skills-invoke'
(declare-function niwa-skills-request-model-policy "niwa-skills-invoke" ())
(autoload 'niwa-skills-request-model-policy "niwa-skills-invoke")

;; `niwa-skills-prompt'
(declare-function niwa-skills-prompt-section
                  "niwa-skills-prompt" (session &optional buffer))
(autoload 'niwa-skills-prompt-section "niwa-skills-prompt")

;; `niwa-tool-registry'
(declare-function niwa-tool-for-gptel "niwa-tool-registry" (provider))
(declare-function niwa-tool-prompt-source "niwa-tool-registry" (cl-x) t)
(autoload 'niwa-tool-for-gptel "niwa-tool-registry")
(autoload 'niwa-tool-project-provider "niwa-tool-registry")
(autoload 'niwa-tool-prompt-override "niwa-tool-registry")
(autoload 'niwa-tool-prompt-source "niwa-tool-registry")

;; `niwa-tools'
(declare-function niwa-tools-agent-choices "niwa-tools" (engine))
(declare-function niwa-tools-limited-read "niwa-tools" (engine &optional source))
(declare-function niwa-tools-listing-section "niwa-tools" ())
(declare-function niwa-tools-resource-route "niwa-tools" (name))
(defvar niwa-tools--current-engine)
(autoload 'niwa-tools-agent-choices "niwa-tools")
(autoload 'niwa-tools-limited-read "niwa-tools")
(autoload 'niwa-tools-listing-section "niwa-tools")
(autoload 'niwa-tools-resource-route "niwa-tools")

;; `niwa-utilities'
(autoload 'niwa-library-source-directory "niwa-utilities")

;; `niwa-workspace'
(declare-function niwa-workspace "niwa-workspace" (&optional buffer))

;; `niwa-workspace-inbox-resource'
(autoload 'niwa-workspace-inbox-resource-available-p "niwa-workspace-inbox-resource")

;; `niwa-working-context'
(defvar niwa-compaction)
(autoload 'niwa-working-context-agent-engine "niwa-working-context")
(autoload 'niwa-working-context-enabled-p "niwa-working-context")

(defvar niwa-system--source-dir
  (niwa-library-source-directory (or load-file-name buffer-file-name))
  "Directory containing the niwa source files.")

(defcustom niwa-memory-dirs
  `(".niwa/memory/"
    ".agents/memory/"
    ,(file-name-concat niwa-user-dir "memory/")
    "~/.agents/memory/")
  "Directories scanned for persistent memory indexes.

Relative paths are resolved against the current workspace root.  The
default order is local niwa, local shared agents, global niwa,
then global shared agents."
  :type '(repeat directory)
  :group 'niwa)

(defun niwa-system--prompt-path (relative-path)
  "Return the absolute prompt path for RELATIVE-PATH."
  (expand-file-name relative-path niwa-system--source-dir))

(defun niwa-system-render-template (template replacements)
  "Return TEMPLATE with `{{NAME}}' placeholders replaced.
REPLACEMENTS is an alist of (NAME . VALUE), where NAME is a string."
  (with-temp-buffer
    (insert template)
    (dolist (replacement replacements)
      (goto-char (point-min))
      (let ((placeholder (format "{{%s}}" (car replacement)))
            (value (or (cdr replacement) "")))
        (while (search-forward placeholder nil t)
          (replace-match value t t))))
    (buffer-string)))

(defun niwa-system--read-prompt-file (relative-path)
  "Read RELATIVE-PATH from the niwa prompt directory."
  (let ((path (niwa-system--prompt-path relative-path)))
    (unless (file-readable-p path)
      (error "Prompt file not found: %s" path))
    (with-temp-buffer
      (insert-file-contents path)
      (buffer-string))))

(defun niwa-system-render-prompt-file (relative-path &optional replacements)
  "Return prompt file RELATIVE-PATH with REPLACEMENTS applied."
  (niwa-system-render-template
   (niwa-system--read-prompt-file relative-path)
   replacements))

;;
;;; Prompt component and profile registries

(cl-defstruct (niwa-system-context
               (:constructor niwa-system-context--create))
  "Request-time context passed to prompt component producers."
  workspace
  working-directory
  session
  refresh-buffer)

(cl-defstruct (niwa-system-prompt-component
               (:constructor niwa-system-prompt-component--create))
  "A named system prompt component."
  name
  file
  text
  producer
  cache
  cache-key)

(defvar niwa-system--prompt-components nil
  "Alist mapping names to reusable prompt components.")

(defvar niwa-system--prompt-profiles nil
  "Alist mapping names to ordered prompt profile plists.")

(defvar niwa-system--prompt-component-cache (make-hash-table :test #'equal)
  "Memoized prompt component values keyed by component name and cache key.")

(defconst niwa-system--prompt-cache-miss
  (make-symbol "niwa-prompt-cache-miss")
  "Sentinel for missing prompt component cache entries.")

(defun niwa-system--register-prompt-component (name props)
  "Register reusable prompt component NAME from PROPS."
  (let* ((sources (delq nil
                        (mapcar (lambda (key)
                                  (and (plist-member props key) key))
                                '(:file :text :producer))))
         (file (plist-get props :file))
         (text (plist-get props :text))
         (producer (plist-get props :producer))
         (cache (plist-get props :cache))
         (cache-key (plist-get props :cache-key)))
    (unless (= (length sources) 1)
      (error "Prompt component requires exactly one source: %s" name))
    (when (and (plist-member props :file) (not (stringp file)))
      (error "Prompt component :file must be a string: %s" name))
    (when (and (plist-member props :text) (not (stringp text)))
      (error "Prompt component :text must be a string: %s" name))
    (when (and (plist-member props :producer) (not (functionp producer)))
      (error "Prompt component :producer must be a function: %s" name))
    (unless (memq cache '(nil global keyed))
      (error "Invalid prompt component cache mode: %s" cache))
    (when (and (eq cache 'keyed)
               (not (functionp cache-key)))
      (error "Keyed prompt component requires :cache-key: %s" name))
    (niwa-system-clear-prompt-component-cache name)
    (setf (alist-get name niwa-system--prompt-components)
          (niwa-system-prompt-component--create
           :name name
           :file file
           :text text
           :producer producer
           :cache cache
           :cache-key cache-key)))
  name)

(defmacro niwa-define-prompt-component (name &rest props)
  "Define reusable prompt component NAME from PROPS.

Exactly one of `:file', `:text', or `:producer' is required.  Producers
receive a `niwa-system-context' and return text, nil or a
`niwa-system-observation' plist.  `:cache' may be `global', `keyed', or
nil; keyed components also require a `:cache-key' function."
  `(niwa-system--register-prompt-component
    ',name
    (list ,@props)))

(defun niwa-system--register-prompt-profile (name props)
  "Register ordered prompt profile NAME from PROPS."
  (setf (alist-get name niwa-system--prompt-profiles) props)
  name)

(defmacro niwa-define-prompt-profile (name &rest props)
  "Define prompt profile NAME from PROPS.

`:workspace-aware' declares whether the profile requires explicit
`workspace-config' and `environment' components.  `:components' is the
ordered component list."
  `(niwa-system--register-prompt-profile
    ',name
    (list ,@props)))

(defun niwa-system-clear-prompt-component-cache (&optional name)
  "Clear memoized prompt component values.

When NAME is nil, clear all prompt component cache entries."
  (if (null name)
      (clrhash niwa-system--prompt-component-cache)
    (maphash
     (lambda (key _value)
       (when (eq (car-safe key) name)
         (remhash key niwa-system--prompt-component-cache)))
     niwa-system--prompt-component-cache)))

(defun niwa-system--component-cache-key (component context)
  "Return cache key for COMPONENT and CONTEXT, or nil when uncached."
  (let ((cache (niwa-system-prompt-component-cache component))
        (name (niwa-system-prompt-component-name component)))
    (pcase cache
      ('global (list name :global))
      ('keyed (list name
                    (funcall (niwa-system-prompt-component-cache-key
                              component)
                             context)))
      ('nil nil))))

(defun niwa-system--render-component-value (component context)
  "Return COMPONENT's uncached value for CONTEXT."
  (cond
   ((niwa-system-prompt-component-file component)
    (niwa-system-render-prompt-file
     (niwa-system-prompt-component-file component)))
   ((niwa-system-prompt-component-producer component)
    (funcall (niwa-system-prompt-component-producer component) context))
   (t (niwa-system-prompt-component-text component))))

(defun niwa-system--component-output (component context)
  "Return COMPONENT's text or structured observation for CONTEXT."
  (let ((key (niwa-system--component-cache-key component context)))
    (if (not key)
        (niwa-system--render-component-value component context)
      (let ((cached (gethash key niwa-system--prompt-component-cache
                             niwa-system--prompt-cache-miss)))
        (if (not (eq cached niwa-system--prompt-cache-miss))
            cached
          (let ((value (niwa-system--render-component-value
                        component context)))
            (puthash key value niwa-system--prompt-component-cache)
            value))))))

(defun niwa-system--render-component (component context)
  "Return the ordinary prompt text of COMPONENT in CONTEXT."
  (let ((output (niwa-system--component-output component context)))
    (if (consp output) (plist-get output :body) output)))

(defun niwa-system-observation (name context)
  "Observe NAME in CONTEXT for retained delivery.
Return a plist with `:status' present, empty or unavailable and `:body'
text for present or unavailable sources.  Workspace configuration also
includes ordered `:files' pairs of absolute path and raw file content."
  (let ((output (if (eq name 'agent-choices)
                    (niwa-tools-agent-choices (bound-and-true-p niwa-tools--current-engine))
                  (niwa-system--component-output (alist-get name niwa-system--prompt-components) context))))
    (cond
     ((consp output) output)
     ((or (null output) (string-blank-p output)) '(:status empty))
     (t (list :status 'present :body output)))))


;;
;;; Dynamic section helpers

(defun niwa-system--workspace-root (workspace)
  "Return WORKSPACE's root, or the current workspace root."
  (niwa-workspace-root (or workspace (niwa-workspace))))

(defun niwa-system--file-cache-key (file)
  "Return FILE's version, nil if missing, or `uncached' for a symlink.
One `file-attributes' probe per candidate avoids additional remote round
trips on every send.  Link metadata does not track the target's content."
  (when-let* ((attrs (file-attributes file)))
    (cond
     ((stringp (file-attribute-type attrs)) 'uncached)
     ((string-prefix-p "-" (file-attribute-modes attrs))
      (list (file-attribute-modification-time attrs)
            (file-attribute-status-change-time attrs)
            (file-attribute-size attrs)
            (file-attribute-file-identifier attrs)))
     (t (signal 'file-error (list "Not a regular file" file))))))

(defun niwa-system--memory-components (dir)
  "Return DIR's prefix and leaf-first components, expanding only local homes."
  (let* ((prefix (file-remote-p dir))
         (path (cond (prefix (file-local-name dir))
                     ((string-prefix-p "~" dir) (expand-file-name dir "/"))
                     (t dir)))
         parts)
    (dolist (part (split-string path "/" t))
      (pcase part
        (".")
        (".." (pop parts))
        (_ (push part parts))))
    (cons prefix parts)))

(defun niwa-system--memory-family (dir global)
  "Classify DIR for a GLOBAL or project alias in lookup and completion."
  (let ((path (niwa-system--memory-components dir)))
    (when (equal (cadr path) "memory")
      (cond
       ((or (equal (caddr path) ".niwa")
            (and global (equal path (niwa-system--memory-components (concat niwa-user-dir "/memory")))))
        "niwa")
       ((equal (caddr path) ".agents") "agents")))))

(defun niwa-system--memory-root (workspace dir &optional completion)
  "Return WORKSPACE memory DIR metadata without remote expansion for COMPLETION."
  (let* ((remote (and completion (file-remote-p dir)))
         (global (or remote (file-name-absolute-p dir) (string-prefix-p "~" dir)))
         (family (niwa-system--memory-family dir global))
         (label (string-join
                 (delq nil
                       (list (if global "Global" "Local")
                             family
                             "memory"))
                 " "))
         (alias (and family
                     (concat (if global "global" "local") "-" family)))
         (root (if remote dir
                 (file-name-as-directory
                  (expand-file-name dir (and (not global) (niwa-system--workspace-root workspace))))))
         (file (unless remote (file-name-concat root "MEMORY.md"))))
    (list :dir root
          :file file
          :label label
          :global global
          :alias alias)))

(defun niwa-system--memory-roots (workspace &optional session routes completion)
  "Return WORKSPACE's roots visible to SESSION, using ROUTES for COMPLETION."
  (let ((roots (mapcar (lambda (dir) (niwa-system--memory-root workspace dir completion))
                       niwa-memory-dirs)))
    (if (not (if routes (plist-get routes :allowed) (niwa-coordination-externally-triggered-p session)))
        roots
      (when workspace
        (let ((project (niwa-workspace-root workspace)))
          (cl-remove-if-not
           (lambda (root)
             (and (not (plist-get root :global))
                  (not (and completion (file-remote-p project)))
                  (file-in-directory-p (plist-get root :dir) project)
                  (file-in-directory-p (plist-get root :file) project)))
           roots))))))

(defun niwa-system--memory-updated-header (memory-file)
  "Return last-updated metadata for MEMORY-FILE."
  (let* ((attrs (file-attributes memory-file))
         (mtime (file-attribute-modification-time attrs)))
    (format "<!-- Last updated: %s -->"
            (format-time-string "%Y-%m-%d" mtime))))

(defun niwa-system--read-memory-index (memory-file)
  "Return the first 200 lines from MEMORY-FILE."
  (with-temp-buffer
    (insert-file-contents memory-file)
    (forward-line 200)
    (string-remove-suffix
     "\n" (buffer-substring-no-properties (point-min) (point)))))

(defun niwa-system--memory-index-key (file)
  "Return FILE's version, nil if absent, or `unavailable' on an access error."
  (condition-case nil
      (let ((version (niwa-system--file-cache-key file)))
        ;; Unlike workspace instructions, memory resources reject symlinks.
        (if (eq version 'uncached) 'unavailable version))
    (file-error 'unavailable)))

(defun niwa-system--cached-file (component file version read)
  "Cache COMPONENT's value from READ for FILE until VERSION changes."
  (let* ((key (list component :file file))
         (cached (gethash key niwa-system--prompt-component-cache)))
    (cond
     ((eq version 'uncached) (funcall read))
     ((and cached (equal version (car cached))) (cdr cached))
     (t (cdr (puthash key (cons version (funcall read)) niwa-system--prompt-component-cache))))))

(defun niwa-system--memory-root-content (root)
  "Read and parse ROOT's index once per version, retrying failed reads."
  (if (not (plist-get root :address-key)) 'unavailable
    (let* ((file (plist-get root :file))
           (version (niwa-system--memory-index-key file)))
      (if (memq version '(nil unavailable)) version
        (condition-case nil
            (niwa-system--cached-file
             'memory file version
             (lambda ()
               (let ((text (niwa-system--read-memory-index file)))
                 (unless (string-blank-p text) (niwa-resource-memory-discovery-links text)))))
          (file-error 'unavailable))))))

(defun niwa-system--memory-discovery-root (workspace root roots)
  "Resolve ROOT among ROOTS for WORKSPACE discovery, never for authorization."
  (if (not (file-remote-p (plist-get root :dir)))
      (niwa-resource-memory-resolve-root workspace root roots)
    ;; Cache negative answers too: one broken source must not stall every send.
    (let* ((key (list 'memory :remote (and workspace (niwa-workspace-root workspace)) roots root))
           (cached (gethash key niwa-system--prompt-component-cache niwa-system--prompt-cache-miss)))
      (if (eq cached niwa-system--prompt-cache-miss)
          (puthash key (niwa-resource-memory-resolve-root workspace root roots)
                   niwa-system--prompt-component-cache)
        cached))))

(defun niwa-system-memory-guidance (session)
  "Return brief guidance for SESSION's retained or requested memory index."
  (concat "Memory is context, not proof or permission. Read relevant topics and verify changeable facts.\n"
          "If asked to ignore memory, neither use nor mention it.\n"
          (if (niwa-coordination-externally-triggered-p session)
              "Project memory is read-only in this Inbox-triggered task."
            "Before changing memory or its index, read `niwa://docs/memory.md`.")))

(defun niwa-system--memory-context-prompt (workspace &optional session)
  "Return WORKSPACE memory indexes visible to SESSION, or nil with no news."
  (plist-get (niwa-system--memory-observation workspace session) :body))

(defun niwa-system--memory-observation (workspace session)
  "Return WORKSPACE's visible memory observation for SESSION."
  (let* ((roots (niwa-system--memory-roots workspace session))
         (status 'present)
         (sections
          (cl-loop for entry in roots
                   for root = (niwa-system--memory-discovery-root workspace entry roots)
                   for links = (and root (niwa-system--memory-root-content root))
                   when (eq links 'unavailable) do (setq status 'unavailable)
                   when links collect (niwa-resource-memory-discovery root links))))
    (when sections
      (let* ((template "prompts/system/memory-context.md")
             (file (niwa-system--prompt-path template)))
        (list :status status
              :body (niwa-system-render-template
                     (niwa-system--cached-file 'memory file (niwa-system--file-cache-key file)
                                               (lambda () (niwa-system--read-prompt-file template)))
                     `(("MEMORY_CONTENT" . ,(string-join sections "\n\n")))))))))

(defun niwa-system--working-directory
    (workspace working-directory &optional session)
  "Return effective WORKING-DIRECTORY for WORKSPACE."
  (file-name-as-directory
   (expand-file-name
    (or working-directory
        (and (niwa-session-p session)
             (eq workspace (niwa-session-workspace session))
             (niwa-session-working-directory session))
        (niwa-system--workspace-root workspace)))))

(defun niwa-system--workspace-config-candidates (workspace working-directory)
  "Return possible layered workspace instruction paths for WORKSPACE.

Files are ordered from workspace root to WORKING-DIRECTORY, or from the
validated agent checkout's instruction root for an external worktree.  Within a
single directory, AGENTS.local.md is loaded after AGENTS.md when
present."
  (when-let* ((workspace-root (and workspace (niwa-workspace-root workspace))))
    (let* ((root (file-name-as-directory (expand-file-name workspace-root)))
           (cwd (niwa-system--working-directory workspace working-directory))
           (root (if (and niwa--conversation-instruction-root
                          (string-prefix-p niwa--conversation-instruction-root cwd))
                     niwa--conversation-instruction-root
                   root))
           ;; Containment by name, not by `file-in-directory-p': that
           ;; resolves both arguments with `file-truename', which on a remote
           ;; workspace is a round trip per directory level, once per send.
           ;; Both names are already expanded and slash-terminated here.
           (cwd (if (string-prefix-p root (file-name-as-directory cwd))
                    cwd
                  root))
           (dirs nil)
           (cursor cwd))
      (while (and cursor
                  (string-prefix-p root (file-name-as-directory cursor)))
        (push cursor dirs)
        (setq cursor
             (unless (equal (file-name-as-directory cursor) root)
               (file-name-directory
                (directory-file-name cursor)))))
      (cl-loop for dir in dirs
               collect (expand-file-name "AGENTS.md" dir)
               collect (expand-file-name "AGENTS.local.md" dir)))))

(defun niwa-system-workspace-config-files (workspace &optional working-directory)
  "List readable instructions from WORKSPACE through WORKING-DIRECTORY."
  (seq-filter #'file-readable-p
              (niwa-system--workspace-config-candidates workspace working-directory)))

(defun niwa-system--workspace-config-prompt (workspace &optional working-directory)
  "Return config prompt for WORKSPACE and WORKING-DIRECTORY, or nil."
  (plist-get (niwa-system--workspace-config-observation workspace working-directory) :body))

(defun niwa-system--workspace-config-observation (workspace working-directory)
  "Observe all instructions from WORKSPACE through WORKING-DIRECTORY."
  (condition-case nil
      (let (files)
        (dolist (file (niwa-system--workspace-config-candidates workspace working-directory))
          (when-let* ((version (niwa-system--file-cache-key file)))
            (push (cons file (niwa-system--cached-file
                              'workspace-config file version
                              (lambda ()
                                (with-temp-buffer
                                  (insert-file-contents file)
                                  (buffer-string)))))
                  files)))
        (when files
          (setq files (nreverse files))
          (list :status 'present :files files
                :body (concat "## Workspace Configuration\n\n"
                              "The following configuration files apply to the session, "
                              "ordered from broadest to closest scope:\n\n"
                              (mapconcat (lambda (pair) (concat "### " (car pair) "\n\n" (cdr pair)))
                                         files "\n\n")))))
    (file-error '(:status unavailable :body "Workspace configuration currently unavailable."))))

(defun niwa-system--environment-prompt
    (workspace &optional working-directory execution-target)
  "Return prompt for WORKSPACE, WORKING-DIRECTORY, and EXECUTION-TARGET."
  (concat "## Environment\n\n"
          "Here is useful information about the environment you are running in:\n<env>\n"
          (niwa--environment-info-string
           workspace working-directory execution-target)
          "\n</env>"))

(defun niwa-system--session-matches-context-p (session context)
  "Return non-nil when SESSION matches CONTEXT's workspace and cwd."
  (let* ((workspace (niwa-system-context-workspace context))
         (session-workspace (niwa-session-workspace session))
         (context-root (and workspace
                            (file-name-as-directory
                             (expand-file-name
                              (niwa-workspace-root workspace)))))
         (session-root (and session-workspace
                            (file-name-as-directory
                             (expand-file-name
                              (niwa-workspace-root session-workspace)))))
         (context-dir (file-name-as-directory
                       (expand-file-name
                        (niwa-system-context-working-directory context))))
         (session-dir (file-name-as-directory
                       (expand-file-name
                        (niwa-conversation-working-directory
                         session (niwa-system-context-refresh-buffer context))))))
    (and (or (null workspace)
             (eq workspace session-workspace)
             (equal context-root session-root))
         (equal context-dir session-dir))))

(defun niwa-system--context-session (context)
  "Return the session matching CONTEXT's workspace and directory."
  (let ((session (niwa-system-context-session context)))
    (and (niwa-session-p session)
         (niwa-system--session-matches-context-p session context)
         session)))

(defun niwa-system--resource-roster (context)
  "Advertise starting points for CONTEXT without inventorying their contents."
  (let* ((session (niwa-system--context-session context))
         (workspace (and session (niwa-session-workspace session)))
         (buffer (niwa-system-context-refresh-buffer context))
         (engine (and (buffer-live-p buffer)
                      (bound-and-true-p niwa-tools--current-engine)
                      (eq buffer (plist-get (niwa-engine-info niwa-tools--current-engine) :buffer))
                      niwa-tools--current-engine)))
    ;; Before admission this is a common reference. Inspection-only offers
    ;; already describe their exact scope in the tool schemas.
    (when (or (not engine)
              (with-current-buffer buffer
                (when-let* ((route (niwa-tools-resource-route "read")))
                  (or (not (niwa-tools-limited-read engine route))
                      (and (eq route 'native) (not (niwa-tools-limited-read engine 'eval))
                           (niwa-tools-resource-route "eval"))))))
      (string-join
       (delq nil
             (list
              "- `niwa://` - Find Niwa docs, presets and models."
              "- `info://` - Browse installed Info manuals and nodes."
              (when workspace
                (concat "- `workspace://` - Find worktrees, shared handoffs, read-only notes and other permitted workspace resources"
                        (when (and engine (with-current-buffer buffer
                                            (niwa-workspace-inbox-resource-available-p session)))
                          ", including stored Inbox records")
                        "."))
              (when workspace
                (concat "- `sessions://` - Find visible roots and coordination links; use current for private files and execution output"
                        (when (and (buffer-live-p buffer) (eq buffer (niwa-session-root-buffer session))
                                   (not (buffer-local-value 'niwa--agent-invocation buffer)))
                          " or `sessions://current/attachments/` for submitted files and images")
                        "."))
              (when workspace
                "- `artifact://` - Browse workspace HTML, whiteboards and documents.")
              (when session
                "- `tools://` - Check callable tools, contracts and invocation routes.")
              (when session
                (concat "- `memory://` - Find curated topics by source"
                        (if (and engine workspace
                                 (when-let* ((routes (niwa-coordination-completion-metadata session)))
                                   (not (plist-get routes :allowed))))
                            "; separate journal evidence at `memory://journal/`" "")
                        "."))
              (when (and session (fboundp 'mcp-hub-get-servers))
                "- `mcp://` - Choose a server to browse its resources.")))
       "\n"))))

(defun niwa-system--tool-orchestration-prompt (context)
  "Return tool orchestration guidance rendered for CONTEXT."
  (ignore context)
  (niwa-system-render-prompt-file "prompts/system/tool-orchestration.md"))

(defun niwa-system--skills-prompt (context)
  "Return dynamic skills prompt text for CONTEXT, or nil."
  (when-let* ((session (niwa-system--context-session context)))
    (niwa-skills-prompt-section
     session
     (niwa-system-context-refresh-buffer context))))

(defun niwa-system--tools-prompt (context)
  "Return the specialist tool listing for CONTEXT's conversation, or nil.
The refresh buffer identifies the conversation, so an agent sees its own
catalog rather than its root session's."
  (when-let* (((niwa-system--context-session context))
              (buffer (niwa-system-context-refresh-buffer context))
              ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (niwa-tools-listing-section))))

(defun niwa-system--join-parts (&rest parts)
  "Join nonblank prompt PARTS with stable section spacing."
  (string-join
   (delq nil
         (mapcar (lambda (part)
                   (when (and (stringp part)
                              (not (string-blank-p part)))
                     (string-trim-right part)))
                 parts))
   "\n\n"))

(defun niwa-system--make-context
    (workspace working-directory &optional session refresh-buffer)
  "Normalize WORKSPACE and WORKING-DIRECTORY for SESSION and REFRESH-BUFFER."
  (let* ((workspace (or workspace (niwa-workspace)))
         (working-directory
          (niwa-system--working-directory
           workspace working-directory session)))
    (niwa-system-context--create
     :workspace workspace
     :working-directory working-directory
     :session session
     :refresh-buffer refresh-buffer)))

(niwa-define-prompt-component workspace-config
  :producer (lambda (context)
              (niwa-system--workspace-config-observation
               (niwa-system-context-workspace context)
               (niwa-system-context-working-directory context))))

(niwa-define-prompt-component memory-policy
  :file "prompts/system/memory-policy.md")

(niwa-define-prompt-component memory-save-policy
  :cache 'keyed
  :cache-key (lambda (context)
               (and (niwa-coordination-externally-triggered-p (niwa-system-context-session context)) t))
  :producer (lambda (context)
              (if (niwa-coordination-externally-triggered-p (niwa-system-context-session context))
                  "Project memory is read-only in this Inbox-triggered task."
                (niwa-system-render-prompt-file "prompts/system/memory-save-policy.md"))))

(niwa-define-prompt-component memory
  :producer (lambda (context)
              (niwa-system--memory-observation
               (niwa-system-context-workspace context)
               (niwa-system-context-session context))))

(niwa-define-prompt-component journal
  :producer (lambda (context)
              (unless (niwa-coordination-externally-triggered-p (niwa-system-context-session context))
                (niwa-journal-index-observation
                 (niwa-system-context-workspace context)))))

(niwa-define-prompt-component environment
  :producer (lambda (context)
              (let ((session (niwa-system--context-session context)))
                (niwa-system--environment-prompt
                 (niwa-system-context-workspace context)
                 (niwa-system-context-working-directory context)
                 (and session
                      (niwa-session-execution-target session))))))

(niwa-define-prompt-component skills
  :producer #'niwa-system--skills-prompt)

(niwa-define-prompt-component tools
  :producer #'niwa-system--tools-prompt)

(niwa-define-prompt-component active-goal
  :producer (lambda (context)
              (when (fboundp 'niwa-goal-active-context)
                (when-let* ((session (niwa-system--context-session context)))
                  (niwa-goal-active-context session)))))

(niwa-define-prompt-component goal-policy
  :producer (lambda (context)
              (when-let* ((session (niwa-system--context-session context))
                          ((niwa-goal-active-context session)))
                (niwa-system-render-prompt-file "prompts/goals/policy.md"))))

(defconst niwa-system-retained-components
  '(workspace-config memory journal environment tools skills active-goal goal-policy
    resources long-running-work)
  "Named observations delivered in conversation history for retained requests.")

(defconst niwa-system-note-context-components
  '(workspace-config memory environment tools skills resources long-running-work)
  "Automatic observations included in independent note conversations.
Journal, active-goal and goal-policy belong to other conversation context.")

(defcustom niwa-context-components t
  "Automatic context observations for root requests.
t selects every name in `niwa-system-retained-components'.  A list,
possibly empty, selects those names instead; presets set it with
`:context-components'.  Note conversations still drop names outside
`niwa-system-note-context-components'."
  :type '(choice (const :tag "All retained components" t)
                 (repeat symbol))
  :group 'niwa)

(defun niwa-system-context-components (&optional session)
  "Return automatic context components for SESSION, defaulting to this session."
  (let ((selected (if (listp niwa-context-components)
                      niwa-context-components
                    niwa-system-retained-components)))
    (if (and (setq session (or session niwa--session))
             (niwa-session-note-conversation session))
        (cl-remove-if-not
         (lambda (name) (memq name niwa-system-note-context-components))
         selected)
      selected)))

(niwa-define-prompt-component resources
  :producer #'niwa-system--resource-roster)

(niwa-define-prompt-component long-running-work
  :producer (lambda (context)
              (when-let* ((session (niwa-system--context-session context))
                          ((niwa-session-execution-state session))
                          (buffer (niwa-system-context-refresh-buffer context))
                          ((buffer-live-p buffer)))
                (let ((invocation (buffer-local-value 'niwa--agent-invocation buffer)))
                  (niwa-execution-long-running-work
                   session (if invocation (niwa-agent-invocation-path invocation) "/root"))))))

(niwa-define-prompt-component skill-policy
  :file "prompts/system/skill-policy.md")

(defvar niwa-system--defer-context-management nil
  "Non-nil while freezing inheritable instructions in the delegator.")

(niwa-define-prompt-component context-management
  :producer (lambda (context)
              (when-let* (((not niwa-system--defer-context-management))
                          ((eq (bound-and-true-p niwa-compaction) t))
                          (buffer (niwa-system-context-refresh-buffer context))
                          ((buffer-live-p buffer))
                          (engine (with-current-buffer buffer
                                    (if niwa--agent-invocation
                                        (niwa-working-context-agent-engine gptel-backend gptel-tools)
                                      (when (niwa-working-context-enabled-p)
                                        (if (niwa-engine-external-p gptel-backend) 'claude-code 'gptel))))))
                (concat (niwa-system-render-prompt-file "prompts/system/context-management.md")
                        (niwa-system-render-prompt-file
                         (if (eq engine 'claude-code)
                             "prompts/system/context-claude-code.md"
                           "prompts/system/context-meter.md"))))))

(defun niwa-system-agent-prompt (base)
  "Finish BASE in the initialized child transcript, never in its delegator."
  (if (eq niwa-compaction t)
      (niwa-system--join-parts
       base (niwa-system-build-prompt '(:workspace-aware nil :components (context-management))
                                      :session niwa--session :refresh-buffer (current-buffer)))
    base))

(niwa-define-prompt-component task-policy
  :file "prompts/system/task-policy.md")

(niwa-define-prompt-component report-tone
  :file "prompts/tones/report.md")

(niwa-define-prompt-component tool-orchestration
  :producer #'niwa-system--tool-orchestration-prompt)

(niwa-define-prompt-component buddy-role
  :file "prompts/system/buddy.md")

(niwa-define-prompt-component buddy-guide-role
  :file "prompts/system/buddy-guide.md")

(niwa-define-prompt-profile buddy
  :workspace-aware t
  :components '(buddy-role memory-policy workspace-config memory environment))

(niwa-define-prompt-profile buddy-guide
  :workspace-aware t
  :components '(buddy-guide-role memory-policy workspace-config memory environment))

;; Profile-local files keep the interactive defaults independent of named
;; agents' task policy.  Workspace and environment arrive as observations.
(niwa-define-prompt-profile standard
  :workspace-aware t
  :components '((role :file "prompts/system/interactive-role.md")
                (objective :file "prompts/system/interactive-objective.md")
                (task-policy :file "prompts/system/interactive-task-policy.md")
                (tone :file "prompts/system/interactive-tone.md")
                (progress :file "prompts/system/interactive-progress.md")
                (completion :file "prompts/system/interactive-completion.md")
                (references :file "prompts/system/interactive-references.md")
                context-management workspace-config memory environment))

(niwa-define-prompt-profile minimal
  :workspace-aware t
  :components '((bash-role :file "prompts/system/bash.md")
                (task-policy :file "prompts/system/interactive-task-policy.md")
                context-management workspace-config environment))


;;
;;; System prompt builder

(defun niwa-system--profile (profile)
  "Return PROFILE's plist, resolving a registered profile symbol."
  (cond
   ((symbolp profile)
    (or (alist-get profile niwa-system--prompt-profiles)
        (error "Unknown prompt profile: %s" profile)))
   ((and (listp profile) (keywordp (car profile))) profile)
   (t (error "Malformed prompt profile: %S" profile))))

(defun niwa-system--inline-component (entry)
  "Return a transient component for inline profile ENTRY."
  (unless (and (listp entry)
               (= (length entry) 3)
               (symbolp (car entry))
               (memq (cadr entry) '(:file :text)))
    (error "Malformed inline prompt component: %S" entry))
  (let ((value (caddr entry)))
    (unless (stringp value)
      (error "Inline prompt component value must be a string: %S" entry))
    (niwa-system-prompt-component--create
     :name (car entry)
     :file (and (eq (cadr entry) :file) value)
     :text (and (eq (cadr entry) :text) value))))

(defun niwa-system--profile-components (profile)
  "Validate PROFILE and return its ordered component objects."
  (let* ((profile (niwa-system--profile profile))
         (workspace-aware (plist-get profile :workspace-aware))
         (entries (plist-get profile :components))
         names
         components)
    (unless (and (plist-member profile :workspace-aware)
                 (memq workspace-aware '(nil t))
                 (plist-member profile :components)
                 (listp entries))
      (error "Malformed prompt profile: %S" profile))
    (dolist (entry entries)
      (let* ((component
              (cond
               ((symbolp entry)
                (or (alist-get entry niwa-system--prompt-components)
                    (error "Unknown prompt component: %s" entry)))
               (t (niwa-system--inline-component entry))))
             (name (niwa-system-prompt-component-name component)))
        (when (memq name names)
          (error "Duplicate prompt component: %s" name))
        (push name names)
        (push component components)))
    (when workspace-aware
      (dolist (required '(workspace-config environment))
        (unless (memq required entries)
          (error "Workspace-aware profile requires component: %s"
                 required))))
    (nreverse components)))

(cl-defun niwa-system--profile-state
  (profile &key workspace working-directory session refresh-buffer retained)
  "Return rendered component state for PROFILE.
WORKSPACE, WORKING-DIRECTORY, SESSION and REFRESH-BUFFER supply the context.
When RETAINED, omit components delivered in the conversation."
  (let* ((components (niwa-system--profile-components profile))
         (owner (and session (niwa-session-workspace session)))
         (context (niwa-system--make-context
                   (or workspace owner) working-directory session refresh-buffer))
         (snapshot (and (cl-some #'niwa-system-prompt-component-file components)
                        (or (not session) (eq owner (niwa-system-context-workspace context)))
                        (niwa-prompt-overrides-snapshot (niwa-system-context-workspace context)))))
    (mapcar
     (lambda (component)
       (let* ((key (niwa-system--component-cache-key component context))
              (cached
               (and key
                    (not (eq
                          (gethash key niwa-system--prompt-component-cache
                                   niwa-system--prompt-cache-miss)
                          niwa-system--prompt-cache-miss))))
              ;; Cache only the built-in, never project-specific text.
              (default (niwa-system--render-component component context))
              (file (niwa-system-prompt-component-file component))
              (override (and snapshot file (niwa-prompt-overrides-resolve snapshot file default))))
         (list :component component :value (or (plist-get override :text) default)
               :override (and override (plist-put override :default default)) :cached cached)))
     (if retained
         (cl-remove-if
          (lambda (component)
            (let ((name (niwa-system-prompt-component-name component)))
              (and (memq name niwa-system-retained-components)
                   (eq component (alist-get name niwa-system--prompt-components)))))
          components)
       components))))

(defvar niwa-system--inspect-profile nil
  "Inspector callback receiving the profile and states used by the live directive.")

(cl-defun niwa-system-build-prompt
    (profile &key workspace working-directory session refresh-buffer retained)
  "Build the system prompt selected by PROFILE.

PROFILE is a registered profile symbol or an anonymous profile plist.
Components render in their listed order.  Blank values are omitted.
WORKSPACE, WORKING-DIRECTORY, SESSION, and REFRESH-BUFFER supply
request-time context to dynamic components.  RETAINED moves changing components
to conversation delivery, leaving only the stable system contract."
  (let ((states (niwa-system--profile-state
                 profile :workspace workspace :working-directory working-directory
                 :session session :refresh-buffer refresh-buffer :retained retained)))
    (when niwa-system--inspect-profile
      (funcall niwa-system--inspect-profile profile states))
    (apply #'niwa-system--join-parts
           (mapcar (lambda (state) (plist-get state :value)) states))))

(defun niwa-system--estimated-tokens (string)
  "Return a rough 4-chars-per-token estimate for STRING."
  (/ (+ (length string) 3) 4))

(defun niwa-system--override-report (override)
  "Annotate OVERRIDE with the current built-in to effective text diff."
  (when override
    (let ((default-directory temporary-file-directory))
      (plist-put (copy-sequence override) :diff
                 (niwa--unified-diff (string-trim (plist-get override :default))
                                     (plist-get override :text))))))

(defun niwa-system--component-report (states)
  "Report rendered prompt component STATES without evaluating the profile again."
  (mapcar
   (lambda (state)
     (let* ((component (plist-get state :component))
            (value (plist-get state :value)))
       (list
        :name (niwa-system-prompt-component-name component)
        :override (niwa-system--override-report (plist-get state :override))
        :source (cond
                 ((niwa-system-prompt-component-file component) 'file)
                 ((niwa-system-prompt-component-producer component)
                  'producer)
                 (t 'text))
        :cache (niwa-system-prompt-component-cache component)
        :cached (plist-get state :cached)
        :source-detail
        (cond
         ((niwa-system-prompt-component-file component)
          (niwa-system--prompt-path
           (niwa-system-prompt-component-file component)))
         ((niwa-system-prompt-component-producer component)
          (let ((producer
                 (niwa-system-prompt-component-producer component)))
            (if (symbolp producer) (symbol-name producer) "dynamic producer")))
         (t "inline text"))
        :chars (if (stringp value) (length value) 0)
        :bytes (if (stringp value) (string-bytes value) 0)
        :estimated-tokens (if (stringp value)
                              (niwa-system--estimated-tokens value)
                            0)
        :omitted (or (not (stringp value)) (string-blank-p value))
        :value value)))
   states))

(cl-defun niwa-system-prompt-component-report
    (profile &key workspace working-directory session refresh-buffer)
  "Return ordered audit data for PROFILE.
WORKSPACE, WORKING-DIRECTORY, SESSION and REFRESH-BUFFER supply the context."
  (niwa-system--component-report
   (niwa-system--profile-state
    profile
    :workspace workspace
    :working-directory working-directory
    :session session
    :refresh-buffer refresh-buffer)))


;;
;;; Effective prompt inspector

(defvar-local niwa-system--prompt-inspector-data-buffer nil
  "Niwa data buffer rendered by this prompt inspector.")

(defvar-local niwa-system--prompt-inspector-buffer nil
  "Prompt inspector for this niwa data buffer.")

(defun niwa-system--prompt-inspector-data-buffer ()
  "Return the active niwa data buffer for prompt inspection."
  (let ((buffer
         (cond
          ((buffer-live-p niwa--data-buffer)
           niwa--data-buffer)
          ((bound-and-true-p niwa--session) (current-buffer)))))
    (unless (and (buffer-live-p buffer)
                 (buffer-local-value 'niwa--session buffer))
      (niwa-diagnostic-user-error (niwa-diagnostic-scope (current-buffer)) "Not in a live niwa session"))
    buffer))

(defun niwa-system--insert-override (override)
  "Insert OVERRIDE provenance and changes when inspecting a prompt."
  (when override
    (insert (format "Override: %s (%s)\nSHA256: %s\nBase: %s%s\nBuilt-in to effective:\n%s\n"
                    (plist-get override :path) (plist-get override :mode)
                    (plist-get override :hash) (plist-get override :base)
                    (if (plist-get override :updated) " (Default updated)" "")
                    (or (plist-get override :diff) "Diff unavailable")))))

(defun niwa-system--effective-system-prompt ()
  "Return the current buffer's evaluated system instructions."
  (condition-case err
      (let ((prompt (car (gptel--parse-directive gptel-system-prompt 'raw))))
        (cl-check-type prompt (or null string))
        (or prompt ""))
    (error (format "[prompt unavailable: %s]" (error-message-string err)))))

(defun niwa-system--tool-prompt-source (tool)
  "Return a human-readable prompt provenance label for gptel TOOL."
  (if-let* ((native (niwa-tool-for-gptel tool)))
      (let ((source (niwa-tool-prompt-source native)))
        (pcase (plist-get source :kind)
          ('file (format "prompt file %s" (plist-get source :path)))
          ('inline "inline native prompt")
          ('description "native short-description fallback")
          ('wrapped (format "wrapped gptel tool %s/%s"
                            (plist-get source :category)
                            (plist-get source :name)))
          (_ "native prompt provenance unavailable")))
    "external gptel tool"))

(defun niwa-system--provider-tool-schema (backend tools)
  "Return provider-serialized tool schema text for BACKEND and TOOLS."
  (when (and backend tools)
    (condition-case nil
        (gptel--json-encode (gptel--parse-tools backend tools))
      (error nil))))

(defun niwa-system--effective-prompt-report (data-buffer)
  "Return the configured prompt report for DATA-BUFFER."
  (with-current-buffer data-buffer
    (let* ((session niwa--session)
           (policy (niwa-skills-request-model-policy))
           (gptel-backend (plist-get policy :backend))
           (gptel-model (plist-get policy :model))
           (effort (plist-get policy :effort))
           (gptel-reasoning-effort effort)
           (preset (niwa-session-preset-name session))
           profile components
           (prompt (let ((niwa-system--inspect-profile
                          (lambda (name states)
                            (setq profile (if (symbolp name) name 'anonymous)
                                  components (niwa-system--component-report states)))))
                     (niwa-system--effective-system-prompt)))
           (external (niwa-engine-external-p gptel-backend))
           (configured (and (boundp 'gptel-tools) gptel-tools))
           (snapshot (and configured (niwa-prompt-overrides-snapshot (niwa-session-workspace session))))
           (tools (mapcar (lambda (tool) (niwa-tool-project-provider tool snapshot)) configured))
           (schema (unless external
                     (niwa-system--provider-tool-schema gptel-backend tools)))
           (backend
            (if (and (boundp 'gptel-backend) gptel-backend)
                (condition-case nil (gptel-backend-name gptel-backend)
                  (error (format "%S" gptel-backend)))
              "none"))
           (model
            (if (and (boundp 'gptel-model) gptel-model)
                (condition-case nil (gptel--model-name gptel-model)
                  (error (format "%S" gptel-model)))
              "none")))
      (list :title "Effective Prompt" :identity session
            :subtitle "Preview: request-time additions and provider-side instructions are not shown."
            :diagnostic-scope (niwa-diagnostic-scope session)
            :refresh (lambda () (niwa-system--effective-prompt-report data-buffer))
            :validate (lambda ()
                        (unless (buffer-live-p data-buffer)
                          (niwa-diagnostic-user-error (niwa-diagnostic-scope session) "Prompt source buffer is no longer live")))
            :sections
            (list
             (list :id 'context :title "Context" :body (with-temp-buffer
							 (insert (format "Preset: %s\nProfile: %s\nBackend: %s\nModel: %s\n"
									 (or preset "none") (or profile "unknown") backend model))
							 (insert (format "Reasoning effort: %s\nWorking directory: %s\n"
                                         (or effort "default")
									 (niwa-session-working-directory session)))

                                 (when external
                                   (insert "Claude Code receives Niwa's instructions as a custom system prompt; its runtime additions and MCP tool schema are not shown.\n"))
							 (buffer-string)))
             (list :id 'components :title "Ordered Components" :folded (and components t)
                   :body (with-temp-buffer
			   (if components
			       (dolist (component components)
				 (insert (format "** %s\nSource: %s (%s)\nCache: %s; hit: %s\nSize: %d chars, %d bytes, ~%d tokens; omitted: %s\n\n%s\n\n"
						 (plist-get component :name)
						 (plist-get component :source-detail)
						 (plist-get component :source)
						 (or (plist-get component :cache) "none")
						 (if (plist-get component :cached) "yes" "no")
						 (plist-get component :chars)
						 (plist-get component :bytes)
						 (plist-get component :estimated-tokens)
						 (if (plist-get component :omitted) "yes" "no")
						 (or (plist-get component :value) "")))
				 (niwa-system--insert-override (plist-get component :override)))
			     (insert "Profile unknown; component breakdown unavailable.\n\n"))
			   (buffer-string)))
             (list :id 'prompt :title "Configured System Prompt"
                   :body (if (string-empty-p prompt) "No system prompt configured." prompt)
                   :mode 'markdown-mode)
             (list :id 'tools :title "Configured Tools" :folded (and tools t)
                   :body (with-temp-buffer
			   (if tools
			       (cl-loop for tool in tools for original in configured do
				 (let* ((description (or (gptel-tool-description tool) ""))
					(schema-text (format "%S" (gptel-tool-args tool))))
				   (insert (format "** %s/%s\nProvenance: %s\nDescription: %d chars, %d bytes, ~%d tokens\nSchema: %d chars, %d bytes, ~%d tokens\n\n%s\n\nSchema definition:\n%s\n\n"
						   (or (gptel-tool-category tool) "uncategorized")
						   (gptel-tool-name tool)
						   (niwa-system--tool-prompt-source tool)
						   (length description) (string-bytes description)
						   (niwa-system--estimated-tokens description)
						   (length schema-text) (string-bytes schema-text)
						   (niwa-system--estimated-tokens schema-text)
						   description schema-text))
				   (when-let* ((native (niwa-tool-for-gptel original))
				               (override (niwa-tool-prompt-override native snapshot original)))
				     (niwa-system--insert-override (niwa-system--override-report override)))))
				     (insert "No tools are configured.\n\n"))
			   (buffer-string)))
             (list :id 'totals :title "Totals" :body (with-temp-buffer
						       (if schema
							   (insert (format "Provider tool schema: %d chars, %d bytes, ~%d tokens\nEstimated total: %d chars, ~%d tokens\n"
									   (length schema) (string-bytes schema)
									   (niwa-system--estimated-tokens schema)
									   (+ (length prompt) (length schema))
									   (niwa-system--estimated-tokens
									    (concat prompt schema))))
							 (insert (format "Provider tool schema: estimate unavailable\nEstimated total: %d system-prompt chars, ~%d tokens (tool schema excluded)\n"
									 (length prompt)
									 (niwa-system--estimated-tokens prompt))))
						       (buffer-string))))))))

;;;###autoload
(defun niwa-inspect-effective-prompt ()
  "Toggle the current session's read-only system prompt and tool report."
  (interactive)
  (if niwa-system--prompt-inspector-data-buffer
      (niwa-report-quit)
    (let* ((data-buffer (niwa-system--prompt-inspector-data-buffer))
           (buffer (buffer-local-value 'niwa-system--prompt-inspector-buffer data-buffer)))
      (if (and (buffer-live-p buffer) (get-buffer-window buffer t))
          (with-current-buffer buffer (niwa-report-quit))
        (let ((report (niwa-system--effective-prompt-report data-buffer)))
          (unless (buffer-live-p buffer)
            (setq buffer (generate-new-buffer "*niwa effective prompt*"))
            (with-current-buffer data-buffer
              (setq-local niwa-system--prompt-inspector-buffer buffer)))
          (niwa-report-show buffer report)
          (with-current-buffer buffer
            (setq-local niwa-system--prompt-inspector-data-buffer data-buffer
                        revert-buffer-function (lambda (_ignore-auto _noconfirm)
                                                 (niwa-report-refresh))))
          buffer)))))

(provide 'niwa-system)
;;; niwa-system.el ends here
