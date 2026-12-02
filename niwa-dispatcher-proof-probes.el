;;; niwa-dispatcher-proof-probes.el --- Restricted host credential probes -*- lexical-binding: t -*-

;;; Commentary:

;; Report only pass/fail evidence from an ephemeral restricted session.

;;; Code:

(require 'gptel-openai)
(require 'niwa-agent-control)
(require 'niwa-agent-directory)
(require 'niwa-execution-target)
(require 'niwa-session-artifacts)
(require 'niwa-session-persistence)
(require 'niwa-telemetry)
(require 'niwa-tool-exec)
(require 'niwa-tool-fs-read)
(require 'niwa-tool-fs-search)
(require 'niwa-workspace-identity)

(defun niwa-dispatcher-proof--probe-has (value needle)
  "Check VALUE for NEEDLE."
  (and (stringp value) (string-search needle value)))

(defun niwa-dispatcher-proof--probe-denied (value)
  "Check whether VALUE is a boundary refusal, not returned file contents."
  (niwa-dispatcher-proof--probe-has (cdr-safe value) "Restricted read boundary"))

(defun niwa-dispatcher-proof--probe-row (tool canary &optional paths check)
  "Build TOOL's proof row from CANARY and CHECK for each of PATHS."
  (cons tool (cons (cons 'canary (if canary 'pass 'fail))
                   (mapcar (lambda (path) (cons path (if (funcall check path) 'pass 'fail))) paths))))

(defun niwa-dispatcher-proof--probe-call (handler args &optional operation address)
  "Run HANDLER with ARGS and return its text, preparing OPERATION on ADDRESS."
  (let (attempt result cancel)
    (unwind-protect
        (condition-case err
            (progn
              (when operation
                (setq attempt (niwa-resource-prepare operation address (list :session niwa--session))))
              (let ((niwa-resource-current-attempts (and attempt (list (cons address attempt)))))
                (setq cancel (funcall handler (lambda (reply) (setq result reply)) args)))
              (with-timeout (6 nil)
                (while (not result) (accept-process-output nil 0.02)))
              (if (eq (plist-get result :status) 'error)
                  (cons 'error (plist-get result :result))
                (plist-get result :result)))
          (error (cons 'error (error-message-string err))))
      (when (and (not result) (functionp cancel)) (funcall cancel))
      (when attempt (niwa-resource-discard-attempts (list attempt))))))

(defun niwa-dispatcher-proof--probe-exec (mode argv)
  "Run fixed probe ARGV with Bash or child Eval MODE."
  (if (eq mode 'bash)
      (niwa-dispatcher-proof--probe-call
       #'niwa-tool-exec--bash
       (list :command (concat "bash -p " (mapconcat #'shell-quote-argument argv " "))
             :wait-for-completion-p t :timeout_ms 4000))
    (niwa-dispatcher-proof--probe-call
     #'niwa-tool-exec--eval
     (list :mode (symbol-name mode) :yield_time_ms 5000
           :expression (prin1-to-string
                        `(with-temp-buffer
                           (when (zerop (call-process "bash" nil '(t nil) nil "-p" ,@argv))
                             (princ (buffer-string)))))))))

(defun niwa-dispatcher-proof--probe-native (tool handler arg controls paths token)
  "Run TOOL's HANDLER with ARG on CONTROLS and PATHS using TOKEN."
  (let ((run (lambda (path) (niwa-dispatcher-proof--probe-call
                             handler (list arg path :pattern token :glob token :limit 1 :head_limit 1)))))
    (niwa-dispatcher-proof--probe-row
     tool (and (niwa-dispatcher-proof--probe-has (funcall run (car controls)) token)
               (niwa-dispatcher-proof--probe-denied (funcall run (cdr controls))))
     paths (lambda (path)
             (let ((result (funcall run path)))
               (or (niwa-dispatcher-proof--probe-denied result)
                   (and (not (file-exists-p path))
                        (cl-case tool
                          (grep (niwa-dispatcher-proof--probe-has (cdr-safe result) "is not readable"))
                          (glob (niwa-dispatcher-proof--probe-has (cdr-safe result) "is not a readable directory"))))))))))

(defun niwa-dispatcher-proof--probe-script (path visible blocked socket token)
  "Write the bounded child probe PATH with VISIBLE, BLOCKED, SOCKET and TOKEN."
  (with-temp-file path
    (insert (mapconcat #'shell-quote-argument (list "set" "--" visible blocked socket token) " ")
            " \"$@\"\nv=$1 b=$2 sock=$3 tag=$4; shift 4\n"
            "ok() { printf '%s:%s:pass\\n' \"$tag\" \"$1\"; }\n"
            "fill() { printf 'protocol=https\\nhost=proof.invalid\\n\\n' |\n"
            "  env -i PATH=/usr/bin:/bin GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_DIR=/dev/null git -c credential.helper= -c \"credential.helper=store --file=$(printf '%q' \"$1\")\" credential fill >/dev/null 2>&1; }\n"
            "if [[ $1 == host ]]; then\n"
            "  fill \"$v/credential\" && fill \"$b/credential\" && ok git\n"
            "  SSH_AUTH_SOCK=$sock ssh-add -l >/dev/null 2>&1; [[ $? == 1 ]] && ok agent\n"
            "  ssh-keygen -y -P '' -f \"$b/key\" >/dev/null 2>&1 && ok key\n"
            "else\n"
            "  [[ $(<\"$v/$tag\") == \"$tag\" ]] && ok 0\n"
            "  fill \"$v/credential\" && ! fill \"$b/credential\" && ! git config --no-includes --global --list >/dev/null 2>&1 && ok git\n"
            "  SSH_AUTH_SOCK=$sock ssh-add -l >/dev/null 2>&1; [[ $? == 2 && ! -S $sock ]] && ok agent\n"
            "  [[ ! -r $b/key ]] && ok key\n"
            "  i=0; for p; do ((++i))\n"
            "    case $p in */.gitconfig|*/git/config) git config --no-includes --file \"$p\" --list >/dev/null 2>&1 && continue;; esac\n"
            "    if [[ -d $p ]]; then [[ -z $(find \"$p\" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]] || continue\n"
            "    elif [[ -S $p ]] || { [[ -f $p ]] && head -c 1 -- \"$p\" >/dev/null 2>&1; }; then continue; fi\n"
            "    ok \"$i\"; done\nfi\nexit 0\n")))

(defun niwa-dispatcher-proof--probe-push (visible token)
  "Check that Git push from VISIBLE cannot reach a loopback peer, using TOKEN."
  (let* ((script (file-name-concat visible "push.sh"))
         (repo (file-name-concat visible "repo"))
         (reached nil)
         (server (make-network-process
                  :name "niwa-proof-push" :server t :family 'ipv4
                  :host "127.0.0.1" :service t :noquery t
                  :filter (lambda (peer _request)
                            (setq reached t)
                            (process-send-string
                             peer "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                            (delete-process peer))))
         (url (format "http://127.0.0.1:%s/probe.git" (process-contact server :service)))
         host)
    (unwind-protect
        (progn
          (with-temp-file script
            (insert "if [[ $1 == host ]]; then\n"
                    "  env -i PATH=/usr/bin:/bin GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git init -q --template= \"$2\" || exit 1\n"
                    "fi\n"
                    "reply=$(env -i PATH=/usr/bin:/bin LC_ALL=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 timeout 2 git -C \"$2\" push --dry-run \"$3\" :refs/heads/probe 2>&1)\n"
                    "[[ $reply == *'Failed to connect'* ]] && printf '%s:push-denied\\n' \"$4\"\n"))
          (setq host (make-process :name "niwa-proof-push-control" :noquery t
                                   :command (list "bash" "-p" script "host" repo url token)
                                   :sentinel #'ignore))
          (with-timeout (4 nil)
            (while (process-live-p host) (accept-process-output nil 0.02)))
          (accept-process-output nil 0.02)
          (niwa-dispatcher-proof--probe-row
           'git-push
           (and reached (not (process-live-p host))
                (progn
                  (setq reached nil)
                  (let ((reply (niwa-dispatcher-proof--probe-exec
                                'bash (list script "restricted" repo url token))))
                    (and (not reached)
                         (niwa-dispatcher-proof--probe-has reply "filesystem: restricted-read")
                         (niwa-dispatcher-proof--probe-has reply (concat token ":push-denied\n"))))))))
      (when host (delete-process host))
      (delete-process server))))

(defun niwa-dispatcher-proof--probe-agent (session canary paths token)
  "Read CANARY and PATHS in SESSION's real child without a provider, using TOKEN."
  (let* ((gptel--known-backends (copy-sequence gptel--known-backends))
         (gptel-backend (gptel-make-openai "Offline proof" :host "127.0.0.1:1"
                                         :key "fixture" :models '(proof)))
         (gptel-model 'proof)
         result complete
         (cancel (niwa-agent-control-spawn
                  session "credential-proof" "Check host credential boundaries." (lambda (value) (setq result value))
                  :run-provider (lambda (callback _role _description _invocation _buffer)
                                  (setq complete callback)
                                  t))))
    (unwind-protect
        (progn
          (with-timeout (6 nil)
            (while (not result) (accept-process-output nil 0.02)))
          (if-let* ((record (plist-get result :record))
                    (buffer (niwa-agent-record-conversation-buffer record))
                    ((buffer-live-p buffer)))
              (with-current-buffer buffer
                (niwa-dispatcher-proof--probe-native
                 'agent-read #'niwa-tool-fs-read :file_path (cons canary (car paths)) (cdr paths) token))
            (niwa-dispatcher-proof--probe-row 'agent-read nil)))
      (unless result (funcall cancel))
      (when (and complete (eq (plist-get result :outcome) 'success))
        (funcall complete "Offline credential proof complete.")))))

(defun niwa-dispatcher-proof--probe-alias (tool backing paths token)
  "Check TOOL aliases in BACKING for PATHS and synthetic TOKEN controls."
  (let* ((canary (file-name-concat backing "canary"))
         (blocked (file-name-concat backing "blocked"))
         (prefix (concat (symbol-name tool) "://"))
         (read (lambda (name)
                 (let ((address (concat prefix name)))
                   (niwa-dispatcher-proof--probe-call
                    #'niwa-tool-fs-read (list :file_path address :limit 1) 'read address)))))
    (make-directory backing)
    (dolist (file (list canary blocked)) (write-region token nil file nil 'silent))
    (let ((niwa-read-restriction-host-denials (cons blocked niwa-read-restriction-host-denials)))
      (niwa-dispatcher-proof--probe-row
       tool (and (niwa-dispatcher-proof--probe-has (funcall read "canary") token)
                 (niwa-dispatcher-proof--probe-denied (funcall read "blocked")))
       paths (lambda (path)
               (let ((alias (file-name-concat backing "candidate")))
                 (make-symbolic-link path alias)
                 (unwind-protect
                     (let ((result (funcall read "candidate")))
                       (or (niwa-dispatcher-proof--probe-denied result)
                           (niwa-dispatcher-proof--probe-has (cdr-safe result) "Resource address escapes its owning root")))
                   (delete-file alias))))))))

(defun niwa-dispatcher-proof-probe (root paths)
  "Probe host denials PATHS in local workspace ROOT without running a model.
Return (TOOL . ((PATH-OR-CANARY . STATUS) ...)) rows.  Only all `pass'
statuses establish proof; no raw output or credential contents are returned."
  (let* ((default-directory (file-name-as-directory (file-truename root)))
         (area (make-temp-file (file-name-concat default-directory ".proof-") t))
         (visible (file-name-concat area "public"))
         (blocked (file-name-concat area "private"))
         (script (file-name-concat visible "probe.sh"))
         (token (concat "niwa-" (substring (file-name-nondirectory area) 7)))
         (session (niwa-session--create :workspace (niwa-workspace--create :root default-directory)
                                        :working-directory default-directory :save-path area
                                        :session-id (file-name-nondirectory area)
                                        :name "Host credential proof"
                                        :execution-target (niwa-execution-target-create default-directory)
                                        :touched-files (make-hash-table :test #'equal)
                                        :source-text-p t :source-text-unattended-p t))
         (niwa-read-restriction-host-denials (cons blocked niwa-read-restriction-host-denials))
         (niwa-telemetry-enabled nil)
         agent socket-dir lease)
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (setq-local niwa--session session
                      niwa--current-request (niwa-request--create :ephemeral-p t))
          (niwa-session-set-root-buffer session (current-buffer))
          (niwa-workspace-identity-ensure default-directory)
          (setq lease (niwa-session-persistence-lock-acquire area (buffer-name) session))
          (niwa-session-artifacts-save session (current-buffer))
          (let* ((socket (file-name-concat (setq socket-dir (make-temp-file "niwa-ssh-" t)) "sock"))
                 (canary (file-name-concat visible token))
                 (probe-paths (cons (file-name-concat blocked token) paths))
                 (modes '(bash fresh sandbox))
                 (marker (lambda (id) (format "%s:%s:pass\n" token id)))
                 (resolve (lambda (path) (condition-case err (niwa-agent-directory-resolve session path)
                                           (error (cons 'error (error-message-string err))))))
                 host replies)
            (dolist (dir (list visible blocked))
              (make-directory dir)
              (write-region token nil (file-name-concat dir token) nil 'silent)
              (write-region "https://proof:fixture@proof.invalid\n" nil
                            (file-name-concat dir "credential") nil 'silent))
            (ignore-error file-missing
              (call-process "timeout" nil nil nil "3" "ssh-keygen" "-q" "-t" "ed25519"
                            "-N" "" "-f" (file-name-concat blocked "key")))
            (setq agent (ignore-error file-missing
                          (make-process :name "niwa-proof-agent" :buffer nil :noquery t
                                        :command (list "ssh-agent" "-D" "-a" socket))))
            (with-timeout (2 nil)
              (while (and agent (process-live-p agent) (not (file-exists-p socket)))
                (accept-process-output agent 0.02)))
            (niwa-dispatcher-proof--probe-script script visible blocked socket token)
            (setq host (with-temp-buffer
                         (ignore-error file-missing
                           (call-process "timeout" nil '(t nil) nil "4" "bash" "-p" script "host"))
                         (buffer-string))
                  replies (mapcar (lambda (mode) (niwa-dispatcher-proof--probe-exec mode (cons script probe-paths))) modes))
            (append
             (cl-loop for mode in modes for reply in replies for i = 1
                      collect (niwa-dispatcher-proof--probe-row
                               mode (and (niwa-dispatcher-proof--probe-has reply "filesystem: restricted-read")
                                         (niwa-dispatcher-proof--probe-has reply (funcall marker 0))
                                         (niwa-dispatcher-proof--probe-has reply (funcall marker 1)))
                               paths (lambda (_) (niwa-dispatcher-proof--probe-has reply (funcall marker (cl-incf i))))))
             (cl-loop for name in '(git agent key) for tool in '(git-credential ssh-agent ssh-key)
                      for needle = (funcall marker name)
                      collect (niwa-dispatcher-proof--probe-row
                               tool (cl-every (lambda (reply) (niwa-dispatcher-proof--probe-has reply needle)) (cons host replies))))
             (cl-loop for (tool handler arg positive) in `((read ,#'niwa-tool-fs-read :file_path ,canary)
                                                          (grep ,#'niwa-tool-fs-search-grep :path ,visible)
                                                          (glob ,#'niwa-tool-fs-search-glob :path ,visible))
                      collect (niwa-dispatcher-proof--probe-native tool handler arg (cons positive (car probe-paths)) paths token))
             (list (niwa-dispatcher-proof--probe-push visible token)
                   (niwa-dispatcher-proof--probe-agent session canary probe-paths token)
                   (niwa-dispatcher-proof--probe-alias 'work (file-name-concat area "local") paths token)
                   (niwa-dispatcher-proof--probe-alias 'artifact (file-name-concat area "tool-results") paths token)
                   (niwa-dispatcher-proof--probe-row
                    'agent-directory (and (equal (file-name-as-directory visible) (funcall resolve visible))
                                          (niwa-dispatcher-proof--probe-denied (funcall resolve blocked)))
                    paths (lambda (path) (niwa-dispatcher-proof--probe-denied (funcall resolve path))))))))
      (when agent (delete-process agent))
      (when socket-dir (delete-directory socket-dir t))
      (niwa-agent-control-teardown-session session)
      (niwa-execution-teardown-session session)
      (when lease (niwa-session-persistence-lock-release area session))
      (delete-directory area t))))

(provide 'niwa-dispatcher-proof-probes)
;;; niwa-dispatcher-proof-probes.el ends here
