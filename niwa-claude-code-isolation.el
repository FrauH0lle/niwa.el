;;; niwa-claude-code-isolation.el --- Broker-backed Claude process box -*- lexical-binding: t; -*-

;;; Commentary:
;; Build the restricted adapter's mount and environment lists.  Only the
;; adapter process sees the broker; MCP calls execute on the host as usual.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'niwa-mcp)
(require 'niwa-model-grant)
(require 'niwa-read-restriction)
(require 'niwa-sandbox)
(require 'niwa-structs)

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule-active-run "niwa-workspace-schedule" ())

(defconst niwa-claude-code-isolation--cwd "/run/niwa-acp/state")
(defconst niwa-claude-code-isolation--runtime "/run/niwa-acp/runtime")
(defconst niwa-claude-code-isolation--broker "/run/niwa-acp/model.sock")
(defconst niwa-claude-code-isolation--mcp "/run/niwa-acp/mcp")

(defun niwa-claude-code-isolation-session (session)
  "Return SESSION's durable root if its ACP launch must use the broker."
  (let ((root (niwa-session-audit-target session)))
    (and root (or (niwa-session-source-text-p root)
                  (niwa-session-acp-broker-model root))
         root)))

(defun niwa-claude-code-isolation-check-socket (socket)
  "Refuse locally unreachable broker SOCKET without making a model request."
  (condition-case nil
      (delete-process (make-network-process :name "niwa-verify-model-broker"
                                            :family 'local :service socket
                                            :noquery t :sentinel #'ignore))
    (error (user-error "Cannot connect to the gateway model broker socket; start the gateway with a shared socket"))))

(defun niwa-claude-code-isolation--system-mounts (root state modules)
  "Return box system mounts with host denials, ROOT, STATE and MODULES hidden."
  (let* ((paths '("/usr" "/bin" "/sbin" "/lib" "/lib64"
                  "/etc/ld.so.cache" "/etc/ssl/certs" "/etc/localtime"))
         (denials (sort (delete-dups (append (list root state modules)
                                            (niwa-read-restriction--host-denials)))
                        (lambda (a b) (< (length a) (length b)))))
         masks)
    (append
     (cl-loop for path in paths when (file-exists-p path)
              append (if-let* (((member path '("/bin" "/sbin" "/lib" "/lib64")))
                               (link (file-symlink-p path)))
                         (list "--symlink" link path)
                       (list "--ro-bind" path path)))
     (cl-loop for path in denials
              when (and (file-exists-p path)
                        (cl-some (lambda (system) (niwa-read-restriction--under-p path system)) paths)
                        (not (cl-some (lambda (mask) (niwa-read-restriction--under-p path mask)) masks)))
              append (progn
                       (push path masks)
                       (if (file-directory-p path)
                           (list "--tmpfs" path "--remount-ro" path)
                         (list "--ro-bind" "/dev/null" path)))))))

(defun niwa-claude-code-isolation--adapter (executable)
  "Return (MODULES . ENTRY) for the installed Node adapter EXECUTABLE."
  (let ((entry (file-truename executable)))
    (unless (and (file-readable-p entry)
                 (string-match "\\`\\(.*/node_modules\\)/\\(@agentclientprotocol/claude-agent-acp/.*\\.js\\)\\'"
                               entry))
      (user-error "Restricted ACP requires the installed Node claude-agent-acp package"))
    (cons (match-string 1 entry) (match-string 2 entry))))

(defun niwa-claude-code-isolation--adapter-mounts (modules runtime)
  "Mount only the packages in MODULES' dedicated npm lock under RUNTIME."
  (let* ((prefix (file-name-directory modules))
         (lock (condition-case nil
                   (with-temp-buffer
                     (insert-file-contents (file-name-concat prefix "package-lock.json") nil 0 (ash 1 20))
                     (json-parse-buffer))
                 (error nil)))
         (packages (and (hash-table-p lock) (gethash "packages" lock)))
         (root (and (hash-table-p packages) (gethash "" packages)))
         (deps (and (hash-table-p root) (gethash "dependencies" root)))
         (adapter "@agentclientprotocol/claude-agent-acp"))
    (unless (and (hash-table-p deps) (= (hash-table-count deps) 1) (gethash adapter deps)
                 (not (or (gethash "devDependencies" root) (gethash "optionalDependencies" root)
                          (gethash "peerDependencies" root)))
                 (gethash (concat "node_modules/" adapter) packages))
      (user-error "Restricted ACP needs the dedicated locked adapter runtime; install it with M-x niwa-claude-code-install-adapter"))
    (cl-loop for path in (sort (hash-table-keys packages) #'string<)
             unless (string-empty-p path)
             append
             (let* ((source (file-name-concat prefix path))
                    (target (file-name-concat runtime path))
                    (name "\\(?:@[[:alnum:]_.-]+/\\)?[[:alnum:]_-][[:alnum:]_.-]*")
                    (nested (file-name-concat source "node_modules")))
               (unless (string-match-p (concat "\\`\\(?:node_modules/" name "/\\)*node_modules/" name "\\'") path)
                 (error "Invalid restricted ACP dependency path"))
               (when (file-directory-p source)
                 (unless (equal (file-truename source) source)
                   (error "Linked dependency in restricted ACP runtime"))
                 (append (list "--ro-bind" source target)
                         (when (file-directory-p nested)
                           (list "--tmpfs" (file-name-concat target "node_modules")))))))))

(defun niwa-claude-code-isolation--state (session resume)
  "Return SESSION's private state directory, creating it only without RESUME."
  (let* ((state (niwa-read-restriction-acp-state session))
         (save (and state (file-name-directory state))))
    (unless (and save (not (file-remote-p save)) (file-directory-p save)
                 (equal (directory-file-name save) (niwa-read-restriction--path save))
                 (not (file-symlink-p state)))
      (user-error "Restricted ACP requires a saved local session with private CLI state"))
    (unless (file-directory-p state)
      (when resume
        (user-error "Restricted ACP CLI state is missing; restore this session's private .claude-state directory before resuming"))
      (let ((mode (default-file-modes)))
        (unwind-protect
            (progn (set-default-file-modes #o700) (make-directory state))
          (set-default-file-modes mode))))
    (unless (and (eql (file-attribute-user-id (file-attributes state)) (user-uid))
                 (zerop (logand #o077 (file-modes state))))
      (user-error "Restricted ACP CLI state must be private to the Emacs user"))
    state))

(defun niwa-claude-code-isolation-prepare (root origin model commands mcp hook-command slot route self-test resume)
  "Return the broker-backed ACP launch fields for ROOT with MODEL and COMMANDS.
Map the private MCP bridge MCP and HOOK-COMMAND into the box.  SLOT identifies
a single replaceable process owned by ORIGIN.  ROUTE is the checked broker;
SELF-TEST requests a short test grant.  RESUME requires existing private state."
  (let* ((workspace (niwa-workspace-root (niwa-session-workspace root)))
         (probe (niwa-sandbox-read-restriction-probe workspace))
         (bwrap (or (plist-get probe :executable)
                    (user-error "Restricted ACP isolation unavailable: %s; enable restricted execution on a local Linux host"
                                (plist-get probe :reason))))
         (buffer (niwa-session-root-buffer root))
         (run (when (and (buffer-live-p buffer) (fboundp 'niwa-workspace-schedule-active-run))
                (with-current-buffer buffer (niwa-workspace-schedule-active-run))))
         (run-key (if (plist-get run :assignment)
                      (vector (cdr (plist-get run :assignment)) (plist-get run :thread))
                    (and (plist-get run :timed-acp) (plist-get run :schedule-id))))
         (grant (niwa-model-grant-launch root model :slot slot :self-test self-test
                                         :session-id (niwa-session-session-id origin)
                                         :run-key run-key :checked-route route))
         (socket (plist-get grant :broker-socket)))
    (niwa-claude-code-isolation-check-socket socket)
    (pcase-let* ((`(,modules . ,entry) (niwa-claude-code-isolation--adapter (plist-get commands :adapter)))
                 (state (niwa-claude-code-isolation--state root resume))
                 (runtime niwa-claude-code-isolation--runtime)
                 (cwd niwa-claude-code-isolation--cwd)
                 (broker niwa-claude-code-isolation--broker)
                 (bridge (file-name-concat runtime "bridge.py"))
                 (cli (file-name-concat runtime "claude"))
                 (node (file-name-concat runtime "node"))
                 (python (file-name-concat runtime "python3"))
                 (sdk (file-name-concat runtime "node_modules"))
                 (mcp-path niwa-claude-code-isolation--mcp)
                 (model (plist-get grant :model))
                 (config (and (> (length mcp) 0) (aref mcp 0)))
                 (source (when config (aref (alist-get 'args config) 2)))
                 (bridge-args (vector "-I" bridge (file-name-concat mcp-path "socket"))))
      (unless (or (and (zerop (length mcp)) (not hook-command))
                  (and (= (length mcp) 1) (equal (alist-get 'name config) "niwa")
                       (stringp source) (file-name-absolute-p source) (not (file-remote-p source))
                       (equal (file-name-nondirectory source) "socket")))
        (error "Restricted ACP requires the private Niwa MCP bridge"))
      (list :command bwrap :cwd cwd :spawn-cwd state :model model
            :mcp (if config (vector `((name . "niwa") (command . ,python)
                                      (args . ,bridge-args) (env . []))) [])
            :hook-command (and hook-command
                               (string-join (append (list python) bridge-args '("--hook")) " "))
            :process-scope (plist-get grant :process-scope)
            ;; The URL selects plain HTTP framing on the Unix socket, not a TCP destination.
            :environment (append (list (concat "HOME=" cwd) (concat "CLAUDE_CONFIG_DIR=" cwd)
                                       (concat "CLAUDE_CODE_EXECUTABLE=" cli)
                                       (concat "ANTHROPIC_UNIX_SOCKET=" broker))
                                 '("PATH=/usr/bin:/bin" "LC_ALL=C.UTF-8" "TERM=dumb" "TMPDIR=/tmp"
                                   "NIWA_EXECUTION=1" "ANTHROPIC_BASE_URL=http://niwa-broker.invalid"
                                   "ANTHROPIC_AUTH_TOKEN=acp-proxy"
                                   "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1")
                                 (mapcar (lambda (name) (concat name "=" model))
                                         '("ANTHROPIC_MODEL" "ANTHROPIC_SMALL_FAST_MODEL"
                                           "ANTHROPIC_DEFAULT_HAIKU_MODEL" "ANTHROPIC_DEFAULT_SONNET_MODEL"
                                           "ANTHROPIC_DEFAULT_OPUS_MODEL")))
            :args (append niwa-sandbox--restricted-namespaces
                          (niwa-claude-code-isolation--system-mounts
                           (niwa-read-restriction--path workspace) (niwa-read-restriction--path state) modules)
                          (niwa-claude-code-isolation--adapter-mounts modules runtime)
                          (list "--ro-bind" (file-truename (plist-get commands :cli)) cli
                                "--ro-bind" (file-truename (plist-get commands :node)) node
                                "--ro-bind" (file-truename (plist-get commands :python)) python
                                "--ro-bind" socket broker
                                "--bind" state cwd)
                          (when source (list "--ro-bind" (niwa-mcp-bridge-file) bridge
                                             "--ro-bind" (directory-file-name (file-name-directory source)) mcp-path))
                          (list "--chdir" cwd "--" node (file-name-concat sdk entry)))))))

(provide 'niwa-claude-code-isolation)
;;; niwa-claude-code-isolation.el ends here
