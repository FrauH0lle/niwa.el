;;; test-niwa-coordination-launch-acceptance.el --- Paired launch checks -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise destination launch choices and an ordinary task model change.
;; Observe gptel's realized request and the ACP peer's wire and MCP roster.

;;; Code:

(require 'niwa-acp)
(require 'niwa-claude-code)
(require 'niwa-menu)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))

(defun niwa-coordination-launch-test--wire (file method)
  "Return the most recent METHOD params received by the ACP peer in FILE."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (cl-loop for line in (cdr (reverse (split-string (buffer-string) "\n")))
               for message = (json-parse-string line :object-type 'alist)
               when (equal method (alist-get 'method message))
               return (alist-get 'params message)))))

(defun niwa-coordination-launch-test--mcp-roster (servers)
  "Query the actual MCP endpoint advertised in ACP SERVERS."
  (should (and (vectorp servers) (> (length servers) 0)))
  (with-temp-buffer
    (let* ((configuration (aref servers 0))
           (socket (aref (alist-get 'args configuration) 2))
           (client (make-network-process :name "launch-test-mcp" :family 'local
                                         :service socket :buffer (current-buffer)
                                         :coding 'utf-8-unix :noquery t)))
      (unwind-protect
          (progn
            (dolist (message '((:jsonrpc "2.0" :id 1 :method "initialize")
                               (:jsonrpc "2.0" :method "notifications/initialized")
                               (:jsonrpc "2.0" :id 2 :method "tools/list")))
              (process-send-string client (concat (json-serialize message) "\n")))
            (niwa-test--await 5 "MCP did not list the advertised tools"
              (>= (count-matches "\n" (point-min) (point-max)) 2))
            (goto-char (point-min))
            (forward-line 1)
            (let ((reply (json-parse-string
                          (buffer-substring (line-beginning-position) (line-end-position))
                          :object-type 'alist)))
              (should (= (alist-get 'id reply) 2))
              (mapcar (lambda (item) (alist-get 'name item))
                      (alist-get 'tools (alist-get 'result reply)))))
        (delete-process client)))))

(defun niwa-coordination-launch-test--accept (engine)
  "Check destination choices at ENGINE's provider boundary."
  (niwa-coordination-test--with-workspace
    (let* ((native (eq engine 'acp))
           (trace (file-name-concat root "launch.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (check-backend (gptel-make-openai "launch-test" :key "fixture" :host "launch.invalid"
                                             :models '((baseline :capabilities (tool-use))
                                                       (verifier :capabilities (tool-use))
                                                       (exact :capabilities (tool-use))
                                                       (owner-only :capabilities (tool-use)))))
           (models (if native '("sonnet" "opus" "haiku") '("baseline" "verifier" "exact")))
           (prefix (if native "Claude Code:" "launch-test:"))
           (owner-model (if native "fable" "owner-only"))
           (providers (mapcar (lambda (model) (concat prefix model)) models))
           (niwa-launch-default-preset 'launch-task)
           (niwa-launch-menu (list (cons 'launch-task providers)))
           (send (symbol-function 'niwa-acp--send))
           gptel-data finish-prompt fixture-session-id)
      (cl-labels ((capture (fsm)
                    (push (plist-get (gptel-fsm-info fsm) :data) gptel-data)
                    (niwa-coordination-test--transport fsm))
                  (reset (target)
                    (setq gptel-data nil fixture-session-id (concat "fixture-" target))
                    (when (file-exists-p trace) (delete-file trace))
                    (setq niwa-coordination-test--answers '("Fixture complete.")))
                  (observe (marker model &optional resume)
                    (cl-labels ((prompt () (if native (niwa-coordination-launch-test--wire trace "session/prompt")
                                             (car gptel-data))))
                      (niwa-test--await 10 "Assignment never reached the destination engine"
                        (string-search marker (format "%S" (prompt)))))
                    (let* ((params (when native
                                     (niwa-coordination-launch-test--wire
                                      trace (if resume "session/resume" "session/new"))))
                           (options (alist-get 'options (alist-get 'claudeCode (alist-get '_meta params))))
                           (data (car gptel-data))
                           (tools (if native
                                      (niwa-coordination-launch-test--mcp-roster
                                       (alist-get 'mcpServers params))
                                    (mapcar (lambda (item) (plist-get (plist-get item :function) :name))
                                            (plist-get data :tools)))))
                      (should-not (if native gptel-data (file-exists-p trace)))
                      (when native
                        (should (equal fixture-session-id
                                       (alist-get 'sessionId
                                                  (niwa-coordination-launch-test--wire trace "session/prompt"))))
                        (when resume
                          (should (equal fixture-session-id (alist-get 'sessionId params)))))
                      (should (equal model (if native (alist-get 'model options) (plist-get data :model))))
                      (should (string-search "DESTINATION-SYSTEM"
                                             (if native (alist-get 'prompt (alist-get 'systemPrompt options))
                                               (format "%S" (plist-get data :messages)))))
                      (should (member "Read" tools))
                      (should-not (member "Bash" tools)))
                    (when native
                      (niwa-test--await 5 "ACP prompt did not finish" finish-prompt)
                      (funcall finish-prompt)
                      (setq finish-prompt nil))))
        (cl-letf (((symbol-function 'gptel-curl-get-response) #'capture)
                  ((symbol-function 'gptel--url-get-response) #'capture)
                  ((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                  ((symbol-function 'niwa-acp--send)
                   (lambda (connection request success &optional failure)
                     (funcall send connection request
                              (if (equal "session/prompt" (alist-get :method request))
                                  ;; Keep MCP live until the wire endpoint has been queried.
                                  (lambda (result)
                                    (setq finish-prompt (lambda () (funcall success result))))
                                success)
                              failure)))
                  ((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (&rest _)
                      `(:meta ((responseText . "Fixture complete.")
                               (fixtureSessionId . ,fixture-session-id)))))))
          (niwa-preset--define
           'launch-task `(:backend ,(if native (niwa-claude-code-register) check-backend)
                          :model ,(intern (car models)) :system "DESTINATION-SYSTEM"
                          :tools ((:tool "Read"))
                          :model-workloads ((verifier :provider ,(nth 1 providers)))))
          (let* ((chat (niwa-coordination-chat workspace))
                 (session (buffer-local-value 'niwa--session chat))
                 verifier-task)
            (should (equal "co-test:co-main" (niwa-model-current-provider-label chat)))
            (dolist (bad '((:model "not-found:never") (:effort "impossible")))
              (should-error (niwa-coordination-delegate session "Never send me" bad)
                            :type 'niwa-launch-rejected))
            (should-not (or gptel-data (file-exists-p trace) (niwa-coordination-requests workspace)))
            (cl-loop for marker in '("baseline marker" "verifier marker" "override marker")
                     for launch in (list nil '(:workload verifier)
                                         (list :workload 'verifier :model (nth 2 providers)))
                     for model in models do
                     (reset marker)
                     (let* ((request (niwa-coordination-test--delegate session marker launch))
                            (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
                       (observe marker model)
                       (niwa-test--await 10 "Destination turn did not settle"
                         (not (buffer-local-value 'niwa--current-request task)))
                       (when (equal marker "verifier marker") (setq verifier-task task))))
            (reset "verifier marker")
            (with-current-buffer (buffer-local-value 'niwa--view-buffer verifier-task)
              (cl-letf (((symbol-function 'niwa-menu-open-model-selection)
                         (lambda (&rest args)
                           (funcall (plist-get args :update) (concat prefix owner-model) nil))))
                (niwa-menu--open-model))
              (niwa-view-composer-insert "owner switch marker")
              (niwa-view-send))
            (observe "owner switch marker" owner-model t)))))))

(niwa-deftest niwa-coordination/launch-acceptance (:quiet t)
  ,test
  (test)
  :doc "gptel destination launch and ordinary owner switch"
  (niwa-coordination-launch-test--accept 'gptel)
  :doc "ACP destination launch and ordinary owner switch"
  (niwa-coordination-launch-test--accept 'acp))

(provide 'test-niwa-coordination-launch-acceptance)
;;; test-niwa-coordination-launch-acceptance.el ends here
