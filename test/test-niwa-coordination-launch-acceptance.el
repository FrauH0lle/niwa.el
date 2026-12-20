;;; test-niwa-coordination-launch-acceptance.el --- Paired launch checks -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise destination launch choices and an ordinary task model change.
;; Observe gptel's realized request and the ACP peer's wire and MCP roster.

;;; Code:

(require 'niwa-acp)
(require 'gptel-gemini)
(require 'niwa-claude-code)
(require 'niwa-collaboration)
(require 'niwa-collaboration-recovery)
(require 'niwa-collaboration-transport)
(require 'niwa-menu)
(require 'niwa-pending-inputs)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))

(defun niwa-coordination-launch-test--wire (file method &optional all)
  "Return the latest METHOD params received by the ACP peer in FILE.
With ALL, return all matching params, newest first."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      ;; The peer may still be writing its last line; parse complete ones.
      (goto-char (point-max))
      (skip-chars-backward "^\n")
      (delete-region (point) (point-max))
      (let ((matches (cl-loop for line in (reverse (split-string (buffer-string) "\n" t))
                              for message = (json-parse-string line :object-type 'alist)
                              when (equal method (alist-get 'method message))
                              collect (alist-get 'params message))))
        (if all matches (car matches))))))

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
                      (should (member "read" tools))
                      (should-not (member "bash" tools)))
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
                          :tools ((:tool "read"))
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
                         (not (niwa-turn-busy-p task)))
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

(defun niwa-coordination-launch-test--choose-model (task &optional label)
  "Select LABEL for TASK, or edit only effort if LABEL is nil."
  (with-current-buffer (buffer-local-value 'niwa--view-buffer task)
    (let (scope)
      (cl-letf (((symbol-function 'niwa-menu--setup)
                 (lambda (_prefix options) (setq scope options)))
                ((symbol-function 'transient-scope) (lambda (&rest _) scope))
                ((symbol-function 'completing-read) (lambda (&rest _) label)))
        (niwa-menu--open-model)
        (if label (niwa-menu--model-selection-select-model)
          (niwa-menu--model-selection-cycle-effort))))))

(defun niwa-coordination-launch-test--fallback (native)
  "Check that late model recovery does not approve follow-up assignments.
With NATIVE, omit the saved model only in the ACP startup reply."
  (niwa-coordination-test--with-workspace
    (let* ((trace (file-name-concat root "fallback.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
           (acp--shutdown-grace-period 0)
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (intended (if native "Claude Code:haiku" "co-test:co-other"))
           (fallback (if native "Claude Code:sonnet" "co-test:co-main"))
           (niwa-model-fallback-provider fallback)
           (niwa-launch-menu `((niwa-standard ,intended)))
           (marker "Never disclose this test assignment")
           (offer (symbol-function 'niwa-pending-inputs-offer-root-event))
           held)
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (_system _mcp model &rest _)
                    (when (equal model "haiku")
                      (let* ((session (niwa-engine-test--session-info "fable"))
                             (row (aref (alist-get 'configOptions session) 0)))
                        (setf (alist-get 'options row)
                              (vconcat (cl-remove "haiku" (alist-get 'options row)
                                                  :key (lambda (item) (alist-get 'value item))
                                                  :test #'equal)))
                        `(:meta ((sessionInfo . ,session))))))))
                ((symbol-function 'niwa-pending-inputs-offer-root-event)
                 (lambda (session &optional buffer)
                   (if (seq-some (lambda (message) (eq 'REQUEST (plist-get message :type)))
                                 (niwa-agent-control-context-mailbox session))
                       (setq held session)
                     (funcall offer session buffer)))))
        (when native (niwa-claude-code-register))
        (let* ((chat (niwa-coordination-chat workspace))
               (requester (buffer-local-value 'niwa--session chat))
               (request (niwa-coordination-test--delegate requester marker (list :model intended)))
               (id (plist-get request :id))
               (task-id (plist-get request :recipient-id))
               (task (niwa-coordination--live-buffer task-id))
               (session (buffer-local-value 'niwa--session task))
               (guests (make-hash-table :test #'eql))
               (room (list :session session :data-buffer task :guests guests :transport 'transport))
               (frame (list :action "model" :value fallback)))
          (niwa-test--await 5 "Committed assignment wake was not intercepted" (eq held session))
          (should (equal intended (niwa-model-current-provider-label task)))
          (should-not (or payloads (file-exists-p trace)))
          (unless native
            (setf (gptel-backend-models backend) '(co-main))
            (niwa-model-apply-session-policy session task))
          (setq niwa-coordination-test--answers '("Fixture complete." "Report received."))
          (funcall offer session task)
          (niwa-test--await 10 "Fallback was not used for the turn"
            (and (equal fallback (niwa-model-current-provider-label task))
                 (if native (niwa-coordination-launch-test--wire trace "session/prompt") payloads)))
          (if native
              (should (equal "sonnet" (alist-get 'value (niwa-coordination-launch-test--wire
                                                        trace "session/set_config_option"))))
            (should (seq-some (lambda (payload) (string-search ":model \"co-main\"" payload)) payloads)))
          (niwa-test--await 10 "Task turn did not settle"
            (not (niwa-turn-busy-p task)))
          (should (zerop (cl-count-if (lambda (payload) (string-search marker (format "%S" payload)))
                                     (if native (niwa-coordination-launch-test--wire trace "session/prompt" t)
                                       payloads))))
          (niwa-test--await 10 "Requester did not receive an actionable report"
            (and (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status))
                 (seq-some (lambda (payload)
                             (and (string-search intended payload)
                                  (string-search fallback payload)
                                  (string-search "delegate again" payload)))
                           payloads)))
          (should (plist-get (niwa-coordination--get workspace id) :assignment-refused))
          (should-not (niwa-agent-control-session-mail-record session (concat "request:" id)))
          (niwa-test--await 5 "Requester did not finish reading the refusal"
            (not (buffer-local-value 'niwa--current-request chat)))
          (cl-labels ((follow-up (text &optional before-offer)
                        (setq held nil
                              niwa-coordination-test--answers '("Fixture complete." "Report received."))
                        (let* ((follow (niwa-coordination-delegate requester text nil task-id))
                               (follow-id (plist-get follow :id)))
                          (niwa-test--await 5 "Follow-up did not commit on the same task"
                            (eq held session))
                          (when before-offer (funcall before-offer))
                          (funcall offer session task)
                          (niwa-test--await 10 "Follow-up did not consume or refuse its assignment"
                            (and (not (niwa-agent-control-session-mail-record session (concat "request:" follow-id)))
                                 (not (niwa-turn-busy-p task))))
                          follow-id))
                      (wire-count (text)
                        (cl-count-if
                         (lambda (payload) (string-search text (format "%S" payload)))
                         (if native (niwa-coordination-launch-test--wire trace "session/prompt" t)
                           payloads))))
            (if native (niwa-coordination-launch-test--choose-model task)
              (puthash 1 (list :writable t :owner nil) guests)
              (should-error (niwa-collaboration-recovery-handle room 1 frame) :type 'user-error))
            (let* ((second "A second assignment before owner approval")
                   (second-id (follow-up second)))
              (should (zerop (wire-count second)))
              (niwa-test--await 10 "Second refusal did not reach the requester"
                (eq 'delivered (plist-get (niwa-coordination--get workspace second-id) :status)))
              (should (plist-get (niwa-coordination--get workspace second-id) :assignment-refused)))
            (if native (niwa-coordination-launch-test--choose-model task fallback)
              (puthash 2 (list :writable t :owner t) guests)
              (let ((niwa-collaboration--rooms (niwa-test-room-registry room)))
                (cl-letf (((symbol-function 'niwa-collaboration--transport-send) #'ignore)
                          ((symbol-function 'niwa-collaboration--publish-status) #'ignore)
                          ((symbol-function 'niwa-collaboration--publish-queue) #'ignore))
                  (niwa-collaboration-recovery-handle room 2 frame)))
              (let ((previous task) (kill-buffer-query-functions nil))
                (kill-buffer (buffer-local-value 'niwa--view-buffer task))
                (kill-buffer task)
                (should-not (buffer-live-p previous))
                (setq task (niwa-coordination--session-buffer workspace task-id)
                      session (buffer-local-value 'niwa--session task))
                (should (equal fallback (niwa-model-current-provider-label task)))))
            (let* ((third "An assignment after the owner approved the fallback")
                   (third-id (follow-up third)))
              (should (= 1 (wire-count third)))
              (should (niwa-coordination--assignment-consumed-p task third-id))
              ;; The fake model completes without calling Report.
              (should (eq 'lost (plist-get (niwa-coordination--get workspace third-id) :status)))
              (unless native
                (let* ((niwa-model-fallback-provider intended)
                       (fourth "Never send this after a different recovery")
                       (fourth-id (follow-up fourth
                                            (lambda ()
                                              (setf (gptel-backend-models backend) '(co-other))
                                              (niwa-model-apply-session-policy session task)))))
                  (should (zerop (wire-count fourth)))
                  (should (equal intended (niwa-model-current-provider-label task)))
                  (should (equal fallback (plist-get (plist-get (niwa-coordination--get workspace fourth-id)
                                                                :launch) :provider)))
                  (should (plist-get (niwa-coordination--get workspace fourth-id) :assignment-refused)))))))))))

(niwa-deftest niwa-coordination/assignment-model-boundary (:quiet t)
  ,test
  (test)
  :doc "gptel recovers an unavailable saved model after assignment commit"
  (niwa-coordination-launch-test--fallback nil)
  :doc "ACP refuses a saved model only at peer startup"
  (niwa-coordination-launch-test--fallback t))

(defun niwa-coordination-launch-test--gptel-wire-model (scenario)
  "Exercise gptel's assignment guard with SCENARIO at the wire boundary."
  (niwa-coordination-test--with-workspace
    (let* ((gemini (eq scenario 'gemini))
           (name (if gemini "wire-gemini" "wire-openai"))
           (target (if gemini (gptel-make-gemini name :key "fixture" :models '(intended))
                     (gptel-make-openai name :key "fixture" :models '(intended other))))
           (intended (concat name ":intended"))
           (niwa-launch-menu `((niwa-standard ,intended)))
           (marker "Check the model at the wire boundary")
           (offer (symbol-function 'niwa-pending-inputs-offer-root-event))
           held task packets)
      (cl-labels ((capture (fsm)
                    (let* ((info (gptel-fsm-info fsm)) (data (plist-get info :data)))
                      (when (eq task (plist-get info :buffer))
                        (should (eq 'intended (plist-get info :model)))
                        (push (list :has-model (and (plist-member data :model) t)
                                    :model (plist-get data :model)
                                    :assignment (let (print-level print-length)
                                                  (and (string-search marker (prin1-to-string data)) t)))
                              packets)))
                    (niwa-coordination-test--transport fsm))
                  (assignment-count ()
                    (cl-count-if (lambda (packet) (plist-get packet :assignment)) packets))
                  (owner-send (text)
                    (with-current-buffer (buffer-local-value 'niwa--view-buffer task)
                      (niwa-view-composer-insert text)
                      (niwa-view-send)))
                  (await-turn (count)
                    (niwa-test--await 10 "Task did not send its realized request"
                      (and (= count (length packets)) (not (buffer-local-value 'niwa--current-request task))))))
        (cl-letf (((symbol-function 'gptel-curl-get-response) #'capture)
                  ((symbol-function 'gptel--url-get-response) #'capture)
                  ((symbol-function 'niwa-pending-inputs-offer-root-event)
                   (lambda (session &optional buffer)
                     (if (seq-some (lambda (mail) (eq 'REQUEST (plist-get mail :type)))
                                   (niwa-agent-control-context-mailbox session))
                         (setq held session)
                       (funcall offer session buffer)))))
          (let* ((chat (niwa-coordination-chat workspace))
                 (requester (buffer-local-value 'niwa--session chat))
                 (request (niwa-coordination-test--delegate requester marker (list :model intended)))
                 (id (plist-get request :id))
                 (mail-id (concat "request:" id))
                 (notice-id (concat "assignment-hold:" id))
                 (session (progn (setq task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
                                 (buffer-local-value 'niwa--session task)))
                 (wire-model (if (eq scenario 'unconfirmed) "" "other"))
                 diagnostics)
            (niwa-test--await 5 "Committed assignment wake was not intercepted" (eq held session))
            (should-not packets)
            (unless gemini (setf (gptel-backend-request-params target) (list :model wire-model)))
            (setq niwa-coordination-test--answers '("Fixture complete." "Second turn." "Third turn."))
            (niwa-test--with-captured-diagnostics diagnostics
              (funcall offer session task)
              (await-turn 1)
              (if gemini
                  (should-not (plist-get (car packets) :has-model))
                (should (equal wire-model (plist-get (car packets) :model))))
              (should (= (if gemini 1 0) (assignment-count)))
              (when (eq scenario 'unconfirmed)
                (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
                (should (niwa-agent-control-session-mail-record session mail-id))
                (should-not (niwa-agent-control-wake-pending-p session))
                (niwa-test--await 5 "Requester has no hold notice"
                  (niwa-agent-control-session-mail-record requester notice-id))
                (owner-send "Retry while the model is invalid")
                (await-turn 2)
                (should (zerop (assignment-count)))
                (setf (gptel-backend-request-params target) nil)
                (owner-send "Retry on the intended model")
                (await-turn 3)
                (should (= 1 (assignment-count)))
                (should (equal "intended" (plist-get (car packets) :model)))
                (should-not (niwa-agent-control-session-mail-record session mail-id))))
            (when (eq scenario 'unconfirmed)
              (with-temp-buffer
                (insert diagnostics)
                (should (= 1 (how-many "request model is invalid (\"\"). The assignment waits for a valid turn"
                                       (point-min) (point-max)))))
              (let ((note (niwa-agent-control-session-mail-record requester notice-id)))
                (should (plist-get note :held))
                (should (string-search "The assignment waits for a valid turn" (plist-get note :payload)))))))))))

(niwa-deftest niwa-coordination/assignment-wire-model (:quiet t)
  ,test
  (test)
  :doc "An OpenAI request parameter overrides the FSM model after mailbox commit"
  (niwa-coordination-launch-test--gptel-wire-model 'override)
  :doc "An explicit invalid model holds the assignment for a later valid turn"
  (niwa-coordination-launch-test--gptel-wire-model 'unconfirmed)
  :doc "Gemini uses the realized FSM model when the body has no model field"
  (niwa-coordination-launch-test--gptel-wire-model 'gemini))

(provide 'test-niwa-coordination-launch-acceptance)
;;; test-niwa-coordination-launch-acceptance.el ends here
