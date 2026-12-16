;;; capture.el --- Offline resource benchmark -*- lexical-binding: t -*-

;;; Commentary:
;; Run only inside baseline.py's private filesystem and network namespace.

;;; Code:

(unless (and noninteractive (equal load-file-name "/worker.el"))
  (error "Use the isolated benchmark driver"))

(load "/inputs.el")
(require 'gptel-openai-oauth)
(require 'niwa-engine-test-support)
(require 'niwa-auth)
(require 'niwa-mcp)
(require 'niwa-claude-code-session)

(defun niwa-baseline--acp-wire (tools)
  "Return TOOLS and only the permitted request fields from the mock peer."
  (with-temp-buffer
    (insert-file-contents (getenv "NIWA_ACP_TEST_TRACE"))
    (let (options effort input)
      (while (not (eobp))
        (let* ((message (json-parse-string (thing-at-point 'line) :object-type 'plist))
               (params (plist-get message :params)))
          (pcase (plist-get message :method)
            ("session/new" (setq options (map-nested-elt params '(:_meta :claudeCode :options))))
            ("session/set_config_option"
             (when (equal (plist-get params :configId) "effort")
               (setq effort (plist-get params :value))))
            ("session/prompt" (setq input (plist-get params :prompt)))))
        (forward-line))
      (list :model (plist-get options :model) :effort effort :tools tools :input input
            :allowedTools (plist-get options :allowedTools)
            :strictMcpConfig (plist-get options :strictMcpConfig)
            :toolsBuiltin (plist-get options :tools)
            :hooks (vconcat (mapcar (lambda (k) (substring (symbol-name k) 1))
                                    (map-keys (map-nested-elt options '(:settings :hooks)))))
            :system (map-nested-elt options '(:systemPrompt :prompt))))))

(niwa-install)
(niwa-engine-test--with-session
  (niwa-request-end)
  (setq gptel--known-backends nil)
  (let ((coding-system-for-write 'utf-8-unix)
        (claude (equal (getenv "ENGINE") "claude"))
        (niwa-claude-code-directory (file-name-concat root "claude"))
        (start (symbol-function 'niwa-mcp-start))
        sent tools routes)
    (setenv "NIWA_ACP_TEST_TRACE" (file-name-concat root "trace"))
    (if claude (niwa-claude-code-register)
      (gptel-make-openai-oauth
       "Codex" :models '((gpt-6.3-astra :capabilities (media tool-use json url responses-api)
                                        :context-window 272
                                        :reasoning-effort (member low medium high xhigh max)))))
    (niwa-preset-apply (intern (getenv "PRESET")))
    (niwa-model-set-session-provider
     session (niwa-model-resolve-provider (if claude "Claude Code:opus" "Codex:gpt-6.3-astra")))
    (niwa-model-set-session-effort session 'high)
    (niwa-benchmark-prepare session buffer workspace (getenv "TASK"))
    ;; :dry-run stops before WAIT injects reminders and filters native tools.
    (cl-letf (((symbol-function 'niwa-auth-codex-ready-p) #'always)
              ((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
              ((symbol-function 'niwa-claude-code-launch) (niwa-engine-test--claude-launch #'ignore))
              ((symbol-function 'niwa-mcp-start)
               (lambda (schemas &rest args)
                 (setq tools (funcall schemas)
                       routes (niwa-tools--eval-roster session :engine niwa--current-request))
                 (apply start schemas args)))
              ((symbol-function 'gptel-curl-get-response) (lambda (fsm) (setq sent fsm)))
              ((symbol-function 'gptel--url-get-response) (lambda (fsm) (setq sent fsm))))
      (with-current-buffer (niwa-view--ensure buffer)
        (niwa-view-composer-insert (getenv "REQUEST"))
        (with-current-buffer (niwa-view-composer-buffer) (niwa-view-send)))
      (niwa-test--await 8 "Missing native payload"
        (if claude (and tools (not (niwa-turn-busy-p buffer))) sent)))
    (princ (decode-coding-string (gptel--json-encode
            (list :wire (if claude (niwa-baseline--acp-wire tools)
                          (plist-get (gptel-fsm-info sent) :data))
                  :stage (if claude "ACP fixture session/prompt" "gptel after WAIT")
                  :backend (symbol-name (type-of gptel-backend))
                  :choices (vconcat (reverse niwa-benchmark-choices))
                  :eval (vconcat (if claude routes (niwa-tools--eval-roster session :engine sent)))
                  :emacs emacs-version
                  :libraries (vconcat (mapcar #'symbol-file
                                              '(niwa-view-send gptel-request acp-make-client)))))
                                 'utf-8))))

(provide 'capture)
;;; capture.el ends here
