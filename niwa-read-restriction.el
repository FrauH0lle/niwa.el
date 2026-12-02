;;; niwa-read-restriction.el --- Restricted session read policy -*- lexical-binding: t -*-

;;; Commentary:
;; Defines the host policy and its per-workspace readable roots.

;;; Code:

(require 'auth-source)
(require 'cl-lib)
(require 'json)
(require 'niwa-model-grant)
(require 'niwa-structs)
(require 'niwa-utilities)
(require 'niwa-tool-registry)

;; `niwa-dispatcher'
(defvar niwa-dispatcher-inbox-directory)

;; `niwa-propose-checkout'
(declare-function niwa-propose-checkout-alternates "niwa-propose-checkout" (source))
(autoload 'niwa-propose-checkout-session-source "niwa-propose-checkout")

;; `niwa-system'
(defvar niwa-memory-dirs)

;; `niwa-web-guard'
(declare-function niwa-web-guard-available-p "niwa-web-guard" ())
(autoload 'niwa-web-guard-available-p "niwa-web-guard")

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule-active-run "niwa-workspace-schedule" ())

(defcustom niwa-read-restriction-system-roots
  '("/usr" "/bin" "/sbin" "/lib" "/lib64" "/etc/ld.so.cache"
    "/etc/ssl/certs" "/etc/localtime")
  "Host system and toolchain paths visible to restricted sessions."
  :type '(repeat file)
  :group 'niwa)

(defcustom niwa-read-restriction-workspace-roots nil
  "Owner-approved extra read paths keyed by absolute workspace root.
Each entry is (WORKSPACE ROOT ...).  Host denials take precedence."
  :type '(alist :key-type directory :value-type (repeat file))
  :group 'niwa)

(defcustom niwa-read-restriction-host-denials nil
  "Additional host paths to hide even inside readable roots."
  :type '(repeat file)
  :group 'niwa)

(defcustom niwa-read-restriction-gateway-config-files nil
  "Additional local niwa-gateway config files used outside standard locations.
List every nonstandard config to deny its credentials and broker sockets."
  :type '(repeat file)
  :group 'niwa)

(defun niwa-read-restriction--path (path)
  "Return canonical local absolute PATH, or refuse a malformed path."
  (unless (and (stringp path) (file-name-absolute-p path)
               (not (file-remote-p path)))
    (error "Restricted read policy requires local absolute paths"))
  (directory-file-name (niwa-file-truename (expand-file-name path))))

(defun niwa-read-restriction--under-p (path root)
  "Return non-nil if canonical PATH is ROOT or a descendant."
  (or (equal path root) (string-prefix-p (file-name-as-directory root) path)))

(defun niwa-read-restriction--private-mount-p (path)
  "Return non-nil if PATH would expose a private namespace mount."
  (or (member path '("/" "/tmp"))
      (cl-some (lambda (root) (niwa-read-restriction--under-p path root))
               '("/dev" "/proc" "/sys" "/run"))))

(defun niwa-read-restriction--gateway-field (object name)
  "Return JSON field NAME in OBJECT, refusing ambiguous keys."
  ;; Go accepts case variants and merges repeated object fields.
  (let (found (case-fold-search nil))
    (dolist (entry (unless (eq object :null) object))
      (unless (string-match-p "\\`[a-z0-9_]+\\'" (symbol-name (car entry)))
        (error "Noncanonical gateway configuration key"))
      (when (eq (car entry) name)
        (when found (error "Duplicate gateway configuration key"))
        (setq found entry)))
    (if found (cdr found) :null)))

(defun niwa-read-restriction--gateway-denials (config home)
  "Return denied paths from gateway configs under CONFIG and HOME."
  (cl-loop for path in
           (delete-dups (append (default-value 'niwa-read-restriction-gateway-config-files)
                                (list (file-name-concat config "niwa-gateway/config.json")
                                      (file-name-concat home ".config/niwa-gateway/config.json"))))
           for canonical = (niwa-read-restriction--path path)
           append (cons canonical
                        (when (file-exists-p canonical)
                          (condition-case nil
                              (with-temp-buffer
                                (unless (file-regular-p canonical)
                                  (error "Gateway config is not a regular file"))
                                (insert-file-contents canonical nil 0 65537)
                                (when (> (buffer-size) 65536)
                                  (error "Gateway config exceeds the inspection limit"))
                                (let* ((data (json-parse-string (buffer-string) :object-type 'alist))
                                       (sources (niwa-read-restriction--gateway-field data 'sources))
                                       (broker (niwa-read-restriction--gateway-field data 'broker))
                                       (forge (niwa-read-restriction--gateway-field broker 'forge)))
                                  (unless (and (vectorp sources) (> (length sources) 0)
                                               (not (assq 'token_file data)))
                                    (error "Gateway config must declare polling sources"))
                                  (mapcar #'niwa-read-restriction--path
                                          (append (cl-loop for source across sources
                                                           collect (niwa-read-restriction--gateway-field
                                                                    source 'token_file))
                                                  (unless (eq broker :null)
                                                    (list (niwa-read-restriction--gateway-field broker 'socket)))
                                                  (unless (eq forge :null)
                                                    (list (file-name-directory
                                                           (niwa-read-restriction--path
                                                            (niwa-read-restriction--gateway-field forge 'socket)))))
                                                  (cl-loop for field in '(model_key_file openai_key_file)
                                                           for value = (niwa-read-restriction--gateway-field broker field)
                                                           unless (member value '(:null ""))
                                                           collect value)
                                                  (cl-loop for field in '(pat_file app_key_file)
                                                           for value = (niwa-read-restriction--gateway-field forge field)
                                                           unless (member value '(:null ""))
                                                           collect value)
                                                  ;; GitLab bot and per-project apply tokens, keyed by instance and project.
                                                  (let ((instances (niwa-read-restriction--gateway-field forge 'instances)))
                                                    (cl-loop for (_ . instance) in (unless (eq instances :null) instances)
                                                             for apply = (niwa-read-restriction--gateway-field
                                                                          instance 'apply_token_files)
                                                             append (cl-loop for value in
                                                                             (cons (niwa-read-restriction--gateway-field
                                                                                    instance 'token_file)
                                                                                   (unless (eq apply :null)
                                                                                     (mapcar #'cdr apply)))
                                                                             unless (member value '(:null ""))
                                                                             collect value)))))))
                            (error (error "Cannot determine the restricted gateway credential path or broker socket")))))))

(defun niwa-read-restriction--host-denials ()
  "Return canonical paths denied to every restricted session."
  (let* ((home (expand-file-name "~"))
         (config (or (getenv "XDG_CONFIG_HOME") (file-name-concat home ".config")))
         (state (or (getenv "XDG_STATE_HOME") (file-name-concat home ".local/state")))
         (inbox (bound-and-true-p niwa-dispatcher-inbox-directory)))
    (delete-dups
     (mapcar
      #'niwa-read-restriction--path
      (delq nil
            (append
             (default-value 'niwa-read-restriction-host-denials)
             (niwa-read-restriction--gateway-denials config home)
             (niwa-model-grant-denials)
             (list user-emacs-directory
                   (getenv "CODEX_HOME") (getenv "CLAUDE_CONFIG_DIR")
                   (getenv "GIT_CONFIG_GLOBAL") (getenv "GNUPGHOME")
                   inbox (and inbox (file-name-concat
                                     (file-name-directory (directory-file-name inbox))
                                     "dispatcher"))
                   (file-name-concat state "niwa")
                   (file-name-concat config "niwa-gateway")
                   (file-name-concat config "niwa-gateway/token")
                   (file-name-concat home ".config/niwa-gateway/token")
                   (file-name-concat config "git")
                   (file-name-concat config "gh"))
             (mapcar (lambda (path) (file-name-concat home path))
                     '(".codex" ".claude" ".claude.json" ".ssh" ".gnupg" ".netrc"
                       ".gitconfig" ".git-credentials" ".config/git"
                       ".aws" ".azure" ".config/gcloud" ".kube"
                       ".config/niwa-gateway"))
             (file-expand-wildcards (file-name-concat home ".authinfo*") t)
             (cl-loop for entry in auth-sources
                      for source = (if (listp entry) (plist-get entry :source) entry)
                      when (and (stringp source) (file-name-absolute-p source)
                                (not (file-remote-p source)))
                      collect source)))))))

(defun niwa-read-restriction--state-ancestor (path)
  "Return the outermost `.niwa' component in absolute PATH, if any."
  (when (string-match "/\\.niwa\\(?:/\\|\\'\\)" path)
    (substring path 0 (match-end 0))))

(defun niwa-read-restriction--extra-state (extras)
  "Return canonical private state directories for approved project roots EXTRAS."
  (delete-dups
   (cl-loop for extra in extras
            append (cl-loop for path in (list (expand-file-name extra)
                                             (niwa-read-restriction--path extra))
                            for state = (file-name-concat path ".niwa")
                            for ancestor = (niwa-read-restriction--state-ancestor path)
                            when (or ancestor (file-exists-p state) (file-symlink-p state)
                                     (file-exists-p (file-name-concat path ".git")))
                            collect (niwa-read-restriction--path (or ancestor state))))))

(defun niwa-read-restriction-acp-state (session)
  "Return SESSION's private CLI state path, or nil before saving."
  (when-let* ((save (niwa-session-save-path session)))
    (file-name-concat save ".claude-state")))

(defun niwa-read-restriction-paths (session)
  "Return canonical readable roots and host denials for restricted SESSION.
:opaque-roots are private state except for explicit :roots below them.
:checkout, when present, is the one writable private checkout."
  (require 'niwa-system)
  (let* ((workspace (niwa-session-workspace session))
         (root (and workspace (niwa-workspace-root workspace)))
         (root (niwa-read-restriction--path root))
         (state (file-name-concat root ".niwa"))
         (host-state (delete-dups (mapcar #'niwa-read-restriction--path
                                        (list niwa-user-dir (expand-file-name "~/.niwa")))))
         (extras (cl-loop for (workspace . paths) in
                          (default-value 'niwa-read-restriction-workspace-roots)
                          when (equal root (niwa-read-restriction--path workspace))
                          append paths))
         (extra-state (remove state (niwa-read-restriction--extra-state extras)))
         (extra-roots (cl-loop for extra in extras
                               for canonical = (niwa-read-restriction--path extra)
                               for ancestor = (niwa-read-restriction--state-ancestor (expand-file-name extra))
                               when (or (not ancestor)
                                        (niwa-read-restriction--under-p
                                         canonical (niwa-read-restriction--path ancestor)))
                               collect canonical))
         (extra-public (cl-loop for dir in (cl-set-difference extra-state host-state :test #'equal)
                                append (list (file-name-concat dir "skills")
                                             (file-name-concat dir "memory"))))
         (private-state (delete-dups (append host-state extra-state)))
         (opaque (cons state private-state))
         (denials (append (niwa-read-restriction--host-denials)
                          (when-let* ((cli-state (niwa-read-restriction-acp-state session))
                                      ((not (file-remote-p cli-state)))
                                      ((or (file-exists-p cli-state) (file-symlink-p cli-state))))
                            (list (directory-file-name cli-state)
                                  (niwa-read-restriction--path cli-state)))
                          (cl-loop for dir in private-state append
                                   (mapcar (lambda (name)
                                             (niwa-read-restriction--path (file-name-concat dir name)))
                                           '("shared" "sessions")))))
         (source (niwa-propose-checkout-session-source session))
         (checkout (plist-get source :checkout))
         roots)
    (when (or (niwa-read-restriction--private-mount-p root)
              (file-symlink-p state)
              (cl-some (lambda (deny) (niwa-read-restriction--under-p root deny))
                       (append opaque denials)))
      (error "Restricted Bash workspace overlaps denied state"))
    (dolist (path (append (default-value 'niwa-read-restriction-system-roots) extra-roots))
      (let ((canonical (niwa-read-restriction--path path)))
        (when (niwa-read-restriction--private-mount-p canonical)
          (error "Restricted read root overlaps a private mount: %s" path))
        (when (and (file-exists-p canonical)
                   (or (not (cl-some (lambda (dir) (niwa-read-restriction--under-p canonical dir))
                                     opaque))
                       (and (member path extra-roots)
                            (cl-some (lambda (dir) (niwa-read-restriction--under-p canonical dir))
                                     extra-public))))
          (push canonical roots))))
    (dolist (dir (append '(".niwa/memory" ".agents/memory") (default-value 'niwa-memory-dirs)))
      (let ((path (directory-file-name (expand-file-name dir root))))
        (when (and (not (file-remote-p path))
                   (or (file-name-absolute-p dir) (niwa-read-restriction--under-p path root))
                   (or (not (niwa-read-restriction--under-p path state))
                       (niwa-read-restriction--under-p path (file-name-concat state "memory")))
                   (not (member path opaque))
                   (not (niwa-read-restriction--private-mount-p path))
                   (file-directory-p path)
                   (equal path (niwa-read-restriction--path path)))
          (push path roots))))
    (dolist (path (append (list (file-name-concat state "skills") (niwa-session-save-path session))
                          (cl-remove-if-not
                           (lambda (path)
                             (cl-some (lambda (extra) (niwa-read-restriction--under-p path extra))
                                      extra-roots))
                           extra-public)))
      (when (and path (not (file-remote-p path)) (file-directory-p path)
                 (equal (directory-file-name path) (niwa-read-restriction--path path))
                 (not (niwa-read-restriction--private-mount-p (directory-file-name path)))
                 (not (cl-some (lambda (dir)
                                 (niwa-read-restriction--under-p (directory-file-name path) dir))
                               host-state)))
        (push (directory-file-name path) roots)))
    (when source
      (dolist (path (list checkout (plist-get source :objects)))
        (when (or (not (equal (niwa-read-restriction--path path) path))
                  (niwa-read-restriction--private-mount-p path)
                  (cl-some (lambda (deny) (niwa-read-restriction--under-p path deny)) denials))
          (error "Private checkout overlaps denied state"))
        (push path roots)))
    (list :workspace root :workspace-state state :opaque-roots opaque :denials denials
          :checkout checkout :checkout-alternates (and source (niwa-propose-checkout-alternates source))
          :roots (cl-remove-if
                  (lambda (path)
                    (cl-some (lambda (deny) (niwa-read-restriction--under-p path deny)) denials))
                  (delete-dups (cons root roots))))))

(defun niwa-read-restriction--clear (session approval-source)
  "Clear SESSION's restriction after the owner lift card settles.
APPROVAL-SOURCE comes from the trusted card handler, never tool input."
  (unless (and (eq approval-source 'owner-card)
               (niwa-session-source-text-p session)
               (not (niwa-session-source-text-unattended-p session))
               (not (niwa-session-audit-session session)))
    (error "Only the owner lift card can clear an interactive read restriction"))
  (setf (niwa-session-source-text-p session) nil))

(defun niwa-read-restriction-check-path (path policy)
  "Return canonical PATH if it is readable under POLICY, or refuse it.
POLICY is the result of `niwa-read-restriction-paths'."
  (let ((canonical (and (stringp path) (not (file-remote-p path))
                        (niwa-read-restriction--path (expand-file-name path))))
        (opaque (or (plist-get policy :opaque-roots)
                    (list (plist-get policy :workspace-state)))))
    (unless (and canonical
                 (not (cl-some (lambda (deny) (niwa-read-restriction--under-p canonical deny))
                               (plist-get policy :denials)))
                 (cl-some (lambda (root)
                            (and (niwa-read-restriction--under-p canonical root)
                                 (cl-every (lambda (state)
                                             (or (not (niwa-read-restriction--under-p canonical state))
                                                 (and (not (equal root state))
                                                      (niwa-read-restriction--under-p root state))))
                                           opaque)))
                          (plist-get policy :roots)))
      (error "Restricted read boundary: path is outside the readable scope"))
    canonical))

(defun niwa-read-restriction-web-tool-p (call-name &optional tool)
  "Return non-nil if CALL-NAME names native web TOOL, not a wrapped provider.
When TOOL is nil, check the registered tool."
  (when-let* ((handler (pcase call-name
                        ("niwa-web/WebFetch" 'niwa-tool-web--fetch)
                        ("niwa-web/WebSearch" 'niwa-tool-web--websearch)))
              (tool (or tool (niwa-tool-for-call call-name))))
    (eq handler (niwa-tool-handler tool))))

(defun niwa-read-restriction-tool-covered-p (call-name &optional session buffer tool)
  "Return non-nil if CALL-NAME is covered in a restricted session.
CALL-NAME is the unambiguous name from `niwa-tool-call-name'.
Web and Dispatch require SESSION's approved active root run in BUFFER.
Use TOOL to verify the implementation if the caller already resolved it."
  (or (member call-name '("Read" "Grep" "Glob" "Bash" "Eval" "Notify" "Propose"
                         "Agent" "ListAgents" "SendMessage" "InterruptAgent" "WaitAgent"
                         "ToolCall" "ToolSearch"))
      (and (equal call-name "Merge") session (niwa-session-source-text-unattended-p session)
           (buffer-live-p buffer) (fboundp 'niwa-workspace-schedule-active-run)
           (eq 'niwa-merge--handle (niwa-tool-handler (or tool (niwa-tool-for-call call-name))))
           (with-current-buffer buffer
             (let ((run (niwa-workspace-schedule-active-run)))
               (and (eq session niwa--session) (plist-get run :signed-merge)
                    (equal (niwa-session-session-id session) (plist-get run :session-id))))))
      (and session (niwa-session-source-text-unattended-p session)
           (or (equal call-name "Dispatch") (niwa-read-restriction-web-tool-p call-name tool))
           (buffer-live-p buffer)
           (fboundp 'niwa-workspace-schedule-active-run)
           (with-current-buffer buffer
             (when-let* ((run (niwa-workspace-schedule-active-run))
                         (id (plist-get run :session-id)))
               (and (eq session niwa--session) (plist-get run :thread)
                    (equal id (niwa-session-session-id session))
                    (if (equal call-name "Dispatch")
                        (and (plist-get run :signed-dispatch)
                             (eq (niwa-tool-handler (or tool (niwa-tool-for-call call-name)))
                                 'niwa-dispatch--handle))
                      (and (eq t (plist-get run :guarded-web))
                           (niwa-web-guard-available-p)))))))))

(provide 'niwa-read-restriction)
;;; niwa-read-restriction.el ends here
