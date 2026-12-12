;;; niwa-tb-run.el --- Run one Terminal-Bench trial with niwa -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch driver started by run-niwa.sh for one Harbor trial.  It opens a
;; niwa session on the trial container through TRAMP, submits the task
;; instruction once, and waits until the session is quiet: no request, no
;; settlement, no managed execution and no child agent for a quiet period.
;; A settled turn alone is not the end, because a yielded command can wake
;; the root again.
;;
;; Environment:
;;   NIWA_TB_PROVIDER     exported provider file (test/manual/memory-quality/
;;                        export-provider.el); deleted after loading
;;   NIWA_TB_CONTAINER    container name or id reachable with `docker'
;;   NIWA_TB_WORKDIR      task working directory in the container, default /app
;;   NIWA_TB_INSTRUCTION  file holding the task instruction
;;   NIWA_TB_OUT          local output directory
;;   NIWA_TB_MODEL        model registered on the exported backend
;;   NIWA_TB_EFFORT       reasoning effort symbol, such as high
;;   NIWA_TB_PRESET       niwa preset, default niwa-implement; also the opt-in
;;                        lean presets niwa-lean or niwa-bash
;;   NIWA_TB_TIMEOUT      wall-clock seconds before the session is aborted
;;   NIWA_TB_QUIET        quiet seconds that count as finished, default 30
;;
;; Never load this file into an interactive Emacs: it changes global niwa
;; state and exits Emacs.

;;; Code:

(require 'cl-lib)
(require 'json)

(unless noninteractive
  (error "The Terminal-Bench driver requires batch Emacs"))

(defun niwa-tb--env (name &optional default)
  "Return environment variable NAME, DEFAULT, or signal when both are missing."
  (let ((value (getenv name)))
    (cond ((and value (not (string-empty-p value))) value)
          (default default)
          (t (error "Missing environment variable %s" name)))))

(defvar niwa-tb--out (file-name-as-directory (expand-file-name (niwa-tb--env "NIWA_TB_OUT"))))
(make-directory niwa-tb--out t)

(defconst niwa-tb--provider-file
  (expand-file-name (niwa-tb--env "NIWA_TB_PROVIDER")))
(unless (and (file-regular-p niwa-tb--provider-file)
             (file-readable-p niwa-tb--provider-file))
  (error "NIWA_TB_PROVIDER is missing or unreadable: %s" niwa-tb--provider-file))

;; Shared agents roots resolve through HOME independently of `niwa-user-dir'.
;; Only batch Emacs and its children change home.  Harbor and run-niwa.sh
;; keep the host Docker config; TRAMP's client wrapper supplies DOCKER_HOST.
(defconst niwa-tb--home
  (make-temp-file (file-name-concat niwa-tb--out "home-") t))
;; Emacs abbreviates a startup directory under HOME to "~/...", which would
;; no longer resolve once HOME moves; later subprocesses run there.
(setq default-directory (expand-file-name default-directory))
(setenv "HOME" niwa-tb--home)
(setenv "XDG_STATE_HOME" nil)
(setq user-emacs-directory (expand-file-name "~/.emacs.d/"))
;; Journal digests would spend model calls outside the task.
(defvar niwa-journal-enabled nil)
(defvar gptel-log-level 'info)
;; The trial container is disposable, so session state may live in it.
(defvar niwa-session-durability-accept-target-storage t)

;; `tramp-container' copies this program into `tramp-methods' when it loads,
;; so it must be set first.  niwa starts remote children with an empty
;; environment, and the wrapper carries DOCKER_HOST for those clients.
(when (featurep 'tramp-container)
  (error "'tramp-container' loaded before the docker program was set"))
(defvar tramp-docker-program (niwa-tb--env "NIWA_TB_DOCKER_PROGRAM" "docker"))
(require 'tramp-container)

(when (getenv "NIWA_TB_TRAMP_DEBUG")
  (setq tramp-verbose 6)
  (add-hook 'kill-emacs-hook
            (lambda ()
              (dolist (buffer (buffer-list))
                (when (string-prefix-p "*debug tramp" (buffer-name buffer))
                  (with-current-buffer buffer
                    (write-region nil nil (file-name-concat niwa-tb--out "tramp-debug.log")
                                  t 'silent)))))))

(require 'niwa)
(require 'niwa-plugin-registry)
(require 'niwa-skills-core)
(require 'gptel-openai-oauth)
(require 'gptel-openai-extras)
(niwa-install)

(defun niwa-tb--check-isolation ()
  "Reject user configuration outside the fresh trial home."
  (when niwa-journal-enabled
    (error "Journal enabled for Terminal-Bench"))
  (let ((roots (append (list niwa-user-dir (niwa-plugins-dir))
                       niwa-plugin-extra-roots)))
    ;; Relative memory and skill roots belong to the task workspace.
    (dolist (dir (append niwa-memory-dirs niwa-skill-dirs))
      (when (file-name-absolute-p dir)
        (push (substitute-in-file-name dir) roots)))
    (dolist (dir roots)
      (unless (file-in-directory-p (expand-file-name dir) niwa-tb--home)
        (error "Terminal-Bench user root outside trial home: %s" dir)))))

(defvar niwa-tb--events nil
  "Reverse chronological (TIME . OUTCOME) settlement records.")

(defun niwa-tb--log (format-string &rest args)
  "Print FORMAT-STRING with ARGS to stderr with elapsed time."
  (message "[niwa-tb %s] %s" (format-time-string "%T") (apply #'format format-string args)))

(defun niwa-tb--record-settlement (outcome)
  "Record a root settlement OUTCOME."
  (push (cons (float-time) outcome) niwa-tb--events)
  (niwa-tb--log "turn settled: %s" outcome))

(add-hook 'niwa-turn-settled-functions #'niwa-tb--record-settlement)

(defun niwa-tb--jwt-expiry (token)
  "Return the expiry time of JWT TOKEN as a float, or 0 when unreadable."
  (condition-case nil
      (let* ((payload (nth 1 (split-string token "\\.")))
             (padded (concat payload (make-string (% (- 4 (% (length payload) 4)) 4) ?=))))
        (float (plist-get (json-parse-string
                           (base64-decode-string padded t) :object-type 'plist)
                          :exp)))
    (error 0.0)))

(defvar niwa-tb--secrets nil
  "Credential strings from the provider export, redacted from error output.")

(defun niwa-tb--remember-secrets (config)
  "Record the API key or OAuth access token in CONFIG and return CONFIG."
  (let* ((options (plist-get config :backend-options))
         (auth (cdr (assoc "Authorization" (plist-get options :header)))))
    (dolist (secret (list (plist-get options :key) auth
                          (and auth (string-remove-prefix "Bearer " auth))))
      (when (and (stringp secret) (not (string-empty-p secret)))
        (push secret niwa-tb--secrets)))
    config))

(defun niwa-tb--redact (text)
  "Return TEXT with every recorded credential replaced by [redacted]."
  (dolist (secret niwa-tb--secrets text)
    (setq text (string-replace secret "[redacted]" text))))

(defun niwa-tb--backend (config)
  "Register and return the backend described by exported CONFIG.
A DeepSeek export carries its API key among the backend options.  An
OpenAI OAuth export carries a fixed auth header and no refresh token;
rebuild the token gptel's own OAuth header function reads, so the trial
sends the headers of the configured setup, including niwa's session
routing."
  (let ((options (copy-sequence (plist-get config :backend-options)))
        (name (plist-get config :name))
        (models (plist-get config :models)))
    (pcase (plist-get config :type)
      ('gptel-deepseek
       (apply #'gptel-make-deepseek name :models models options))
      ('gptel-openai-oauth
       (let* ((fixed (plist-get options :header))
              (access (string-remove-prefix "Bearer " (cdr (assoc "Authorization" fixed))))
              (account (cdr (assoc "ChatGPT-Account-Id" fixed)))
              backend)
         (cl-remf options :header)
         (setq backend (apply #'gptel-make-openai-oauth name :models models options))
         (setf (gptel-openai-oauth-token backend)
               (list :access_token access
                     :expires_at (niwa-tb--jwt-expiry access)
                     :id_token (list :https://api.openai.com/auth
                                     (list :chatgpt_account_id account))))
         backend))
      (type (error "Unsupported backend type: %S" type)))))

(defun niwa-tb--quiet-p (session buffer)
  "Return non-nil when SESSION in BUFFER has no outstanding work."
  (and niwa-tb--events
       (not (niwa-turn-busy-p buffer))
       (not (niwa-busy-p))
       (not (niwa-execution-session-live-p session))
       (zerop (niwa-agent-control--active-count session))))

(defun niwa-tb--usage (directory)
  "Sum finished provider-call usage from telemetry logs under DIRECTORY."
  (let ((calls 0) (input 0) (cached 0) (output 0) (incomplete 0))
    (dolist (file (directory-files-recursively directory "telemetry-log\\.eld\\'"))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (condition-case nil
            (while t
              (let ((event (read (current-buffer))))
                (when (and (listp event)
                           (eq (plist-get event :event) 'provider-call)
                           (eq (plist-get event :stage) 'finish))
                  (cl-incf calls)
                  (unless (eq (plist-get event :usage-status) 'complete)
                    (cl-incf incomplete))
                  (cl-incf input (or (plist-get event :input-tokens) 0))
                  (cl-incf cached (or (plist-get event :cached-tokens) 0))
                  (cl-incf output (or (plist-get event :output-tokens) 0)))))
          (end-of-file nil))))
    (list :calls calls :input-tokens input :cached-tokens cached
          :output-tokens output :incomplete-calls incomplete)))

(defun niwa-tb--first-request ()
  "Return model and reasoning settings from the first logged request body."
  (when-let* ((log (get-buffer "*gptel-log*")))
    (with-current-buffer log
      (goto-char (point-min))
      ;; Each logged body follows its own small header object.
      (when (re-search-forward "\"gptel\": \"request body\"" nil t)
        (condition-case nil
            (progn (backward-up-list) (forward-sexp))
          (error nil))
        (condition-case nil
            (let* ((body (json-parse-buffer :object-type 'plist :null-object nil)))
              (list :model (plist-get body :model)
                    :reasoning (plist-get body :reasoning)
                    :tool-count (length (plist-get body :tools))
                    :stream (plist-get body :stream)))
          (error (list :error "Unparsable request body")))))))

(defun niwa-tb--write-json (file object)
  "Write OBJECT as JSON to FILE in the output directory."
  (with-temp-file (file-name-concat niwa-tb--out file)
    (insert (json-encode object))))

(defun niwa-tb--run ()
  "Run the trial and return the exit status."
  (let* ((config (niwa-tb--remember-secrets
                  (prog1 (with-temp-buffer
                           (insert-file-contents niwa-tb--provider-file)
                           (read (current-buffer)))
                    (delete-file niwa-tb--provider-file))))
         (backend (niwa-tb--backend config))
         (model (niwa-tb--env "NIWA_TB_MODEL"))
         (effort (intern (niwa-tb--env "NIWA_TB_EFFORT" "high")))
         (preset (intern (niwa-tb--env "NIWA_TB_PRESET" "niwa-implement")))
         (timeout (string-to-number (niwa-tb--env "NIWA_TB_TIMEOUT" "2700")))
         (quiet (string-to-number (niwa-tb--env "NIWA_TB_QUIET" "30")))
         (root (format "/docker:%s:%s" (niwa-tb--env "NIWA_TB_CONTAINER")
                       (file-name-as-directory (niwa-tb--env "NIWA_TB_WORKDIR" "/app"))))
         (instruction (with-temp-buffer
                        (insert-file-contents (niwa-tb--env "NIWA_TB_INSTRUCTION"))
                        (buffer-string)))
         (start (float-time))
         (timed-out nil)
         session buffer quiet-since)
    (niwa-tb--check-isolation)
    (setq gptel-stream (plist-get config :stream))
    (niwa-tb--log "workspace %s, %s:%s effort %s preset %s"
                  root (gptel-backend-name backend) model effort preset)
    (let* ((workspace (niwa-workspace-get-or-create 'project root root "terminal-bench"))
           (inhibit-interaction t))
      (setq buffer (niwa--chat-buffer "terminal-bench trial" t workspace root))
      (with-current-buffer buffer
        (setq session niwa--session)
        (niwa-preset-apply preset buffer)
        (niwa-model-set-session-provider
         session (niwa-model-resolve-provider (cons (gptel-backend-name backend) model))
         buffer)
        (niwa-model-set-session-effort session effort buffer)
        (niwa-session-artifacts-save session buffer nil t)
        (when (getenv "NIWA_TB_DRY_RUN")
          ;; Realize the native request through gptel's own send path, with
          ;; niwa's request advice, and the headers its transport would send,
          ;; so model, effort, tools, prompt placement and cache routing are
          ;; checked before paid calls.
          (let* ((info (gptel-fsm-info
                        (gptel-request "ping" :buffer buffer :dry-run t)))
                 (data (plist-get info :data))
                 (gptel-backend (plist-get info :backend))
                 (headers (gptel--maybe-funcall (gptel-backend-header gptel-backend) info))
                 ;; Chat Completions sends the system prompt as the first of
                 ;; its :messages; report it as instructions, like Responses.
                 (messages (plist-get data :messages))
                 (system (and (> (length messages) 0)
                              (equal (plist-get (aref messages 0) :role) "system")
                              (aref messages 0)))
                 (input (or (plist-get data :input)
                            (if system (seq-drop messages 1) messages)))
                 (first (and (> (length input) 0) (aref input 0))))
            (niwa-tb--write-json
             "dry-run.json"
             (list :backend (gptel-backend-name gptel-backend)
                   :backend-type (symbol-name (type-of gptel-backend))
                   :model (plist-get data :model)
                   :reasoning (plist-get data :reasoning)
                   ;; Chat Completions backends such as DeepSeek.
                   :thinking (plist-get data :thinking)
                   :reasoning-effort (plist-get data :reasoning_effort)
                   :stream (plist-get data :stream)
                   :tool-count (length (plist-get data :tools))
                   :tools (mapcar (lambda (tool)
                                    (or (plist-get tool :name)
                                        (plist-get (plist-get tool :function) :name)))
                                  (plist-get data :tools))
                   :instructions-chars (length (or (plist-get data :instructions)
                                                   (plist-get system :content)))
                   :first-input-role (plist-get first :role)
                   :first-input-chars (length (plist-get first :content))
                   :input-roles (mapcar (lambda (item) (plist-get item :role))
                                        input)
                   :input-chars (length (gptel--json-encode input))
                   :tools-chars (length (gptel--json-encode (plist-get data :tools)))
                   :prompt-cache-key (plist-get data :prompt_cache_key)
                   :header-names (mapcar #'car headers)
                   :routing (cl-remove-if-not
                             (lambda (h) (member (car h) '("session-id" "thread-id")))
                             headers))))
          (niwa-tb--log "dry run written")
          (kill-emacs 0))
        (niwa--submit-generated-turn instruction)))
    (niwa-tb--log "submitted")
    (while (not (or timed-out
                    (and quiet-since (>= (- (float-time) quiet-since) quiet))))
      (accept-process-output nil 0.5)
      (if (niwa-tb--quiet-p session buffer)
          (setq quiet-since (or quiet-since (float-time)))
        (setq quiet-since nil))
      (when (> (- (float-time) start) timeout)
        (setq timed-out t)
        (niwa-tb--log "timeout after %ds, aborting" timeout)
        (ignore-errors (niwa-abort buffer))
        (let ((deadline (+ (float-time) 30)))
          (while (and (niwa-turn-busy-p buffer) (< (float-time) deadline))
            (accept-process-output nil 0.5)))))
    (let ((elapsed (- (float-time) start))
          (sessions (file-name-concat niwa-tb--out "sessions/")))
      (ignore-errors
        (with-current-buffer buffer
          (niwa-session-artifacts-save session buffer t t)))
      (condition-case err
          (copy-directory (file-name-concat root ".niwa/sessions/") sessions nil t t)
        (error (niwa-tb--log "copying sessions failed: %S" err)))
      (niwa-tb--write-json
       "result.json"
       (list :model model :effort effort :preset preset
             :elapsed-seconds (round elapsed) :timed-out timed-out
             :settlements (mapcar (lambda (event) (symbol-name (cdr event)))
                                  (reverse niwa-tb--events))
             :first-request (niwa-tb--first-request)
             :usage (niwa-tb--usage sessions)
             :niwa-commit (string-trim
                           (shell-command-to-string
                            (format "git -C %s rev-parse --short HEAD"
                                    (shell-quote-argument
                                     (file-name-directory (locate-library "niwa"))))))))
      ;; Request bodies only: at `info' gptel logs no request headers.
      (when-let* ((log (get-buffer "*gptel-log*")))
        (with-current-buffer log
          (write-region nil nil (file-name-concat niwa-tb--out "gptel-log.txt") nil 'silent)))
      (niwa-tb--log "done in %ds%s" (round elapsed) (if timed-out " (timed out)" ""))
      (if timed-out 2 0))))

(kill-emacs
 (condition-case err
     (handler-bind ((error (lambda (_)
                             (with-temp-file (file-name-concat niwa-tb--out "backtrace.txt")
                               (require (quote backtrace))
                               ;; No line limit, so no credential is cut short of redaction.
                               (let ((backtrace-line-length 0))
                                 (insert (niwa-tb--redact (backtrace-to-string))))))))
       (niwa-tb--run))
   (error
    (niwa-tb--log "failed: %s" (niwa-tb--redact (error-message-string err)))
    (ignore-errors
      (niwa-tb--write-json "result.json"
                           (list :error (niwa-tb--redact (error-message-string err)))))
    1)))

(provide 'niwa-tb-run)
;;; niwa-tb-run.el ends here
