;;; niwa-roster-test-support.el --- Offline roster requests -*- lexical-binding: t -*-

;;; Commentary:
;; Observe gptel below WAIT and Claude Code at the fixture peer's MCP client.

;;; Code:

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-claude-code)
(require 'niwa-compact)
(require 'niwa-compact-target)
(require 'niwa-pipeline)
(require 'niwa-presets)
(require 'niwa-reminders)

(defconst niwa-roster-test--inspections
  '("ListSkills" "ToolSearch" "TaskList" "GetGoal" "ListAgents" "ListExecutions"
    "SubscriptionUsage" "InboxLookup" "EmacsManual"))

(defconst niwa-roster-test--retired
  (append '("Read" "Glob" "Grep") niwa-roster-test--inspections))

(defun niwa-roster-test--assert-absent ()
  "Check both registries, including lazy lookup and guessed calls."
  (dolist (name niwa-roster-test--retired)
    (should-not (niwa-tool-ensure name))
    (should-error (gptel-get-tool name))))

(defmacro niwa-roster-test--with-engines (&rest body)
  "Run BODY in a new session on each offline engine.
Start BODY with :no-presets t when it defines its own parent preset."
  (declare (indent 0))
  (let ((custom (when (eq (car body) :no-presets) (pop body) (pop body))))
    `(dolist (engine '(gptel acp))
       (ert-info ((symbol-name engine))
         (niwa-engine-test--with-claude-session
           (niwa-request-end)
           (when (eq engine 'gptel)
             (gptel-make-openai "Fixture" :key "fixture" :models '((fixture :capabilities (tool-use))))
             (niwa-model-set-session-provider session (niwa-model-resolve-provider "Fixture:fixture") buffer))
           (let ((niwa-preset--registry nil) (gptel--known-presets nil) (gptel--known-tools nil)
                 (niwa-tool--registry (make-hash-table :test #'equal))
                 (niwa-tool--resolve-cache (make-hash-table :test #'equal))
                 (niwa-skill-dirs '(".niwa/skills")) (niwa-skills-check-for-modifications nil))
             (niwa-tools-register)
             (niwa-roster-test--assert-absent)
             (unless ,custom (niwa--define-presets))
             (niwa-chat-install-request-hooks)
             (setq-local gptel-send--handlers (niwa-preset--build-handlers (copy-tree gptel-send--handlers))
                         gptel-send--transitions (niwa-preset--build-transitions (copy-tree gptel-send--transitions)))
             (add-hook 'gptel-prompt-transform-functions #'niwa-view--transform-model-input -91 t)
             (niwa-reminders-install-defaults session)
             (add-hook 'gptel-prompt-transform-functions #'niwa-reminders--transform -80 t)
             (add-hook 'gptel-prompt-transform-functions #'niwa--compact-transform-auto -70 t)
             ,@body
             (niwa-roster-test--assert-absent)))))))

(defun niwa-roster-test--turn (prompt calls &optional compact origin job child-reply outcome)
  "Send PROMPT from ORIGIN, attempt CALLS after COMPACT, then stop JOB.
ORIGIN is nil for the root, t for a wake-up, `goal' for an idle Goal
continuation, a role to spawn, an idle agent's path for a follow-up or a
function that starts a generated root turn.
CHILD-REPLY answers a nested agent request without running CALLS again.
Expect root OUTCOME, defaulting to success.
Return names, input, combined results,
schemas and individual tool replies in order."
  (let* ((buffer (current-buffer))
         (log (file-name-concat default-directory "roster.json"))
         (acp (niwa-claude-code-backend-p gptel-backend))
         (agent (or (niwa-agent-p origin) (stringp origin)))
         (niwa-coordination-test--answers '("Done"))
         (niwa-coordination-test--payloads nil)
         (pending calls) (index 0) schemas input results system caller)
    (cl-labels
        ((transport (fsm)
           (let* ((sender (plist-get (gptel-fsm-info fsm) :buffer))
                  (root (eq buffer sender)))
             (unless caller (setq caller sender))
             ;; A retained agent's result can wake the parent during settlement.
             (if (or (and agent root) (and child-reply (not (eq caller sender))))
                 (let ((niwa-coordination-test--answers (list (if root "Received" child-reply))))
                   (niwa-coordination-test--transport fsm))
               (run-calls fsm))))
         (run-calls (fsm)
           (let* ((info (gptel-fsm-info fsm)) (data (plist-get info :data))
                  (messages (or (plist-get data :messages) (plist-get data :input))))
             (unless input
               (setq schemas (mapcar (lambda (item) (or (plist-get item :function) item)) (plist-get data :tools))
                     input (copy-tree messages t)))
             (if-let* ((call (pop pending)))
                 (run-at-time 0 nil
                              (lambda ()
                                (plist-put info :tool-use (list (list :name (car call) :args (cdr call)
                                                                       :id (format "call-%d" (cl-incf index)))))
                                (gptel--fsm-transition fsm 'TOOL)))
               (setq results (cl-loop for entry across (cl-subseq messages (length input))
                                      for output = (or (plist-get entry :output)
                                                       (and (equal "tool" (plist-get entry :role))
                                                            (plist-get entry :content)))
                                      when output collect output))
               (niwa-coordination-test--transport fsm)))))
      (cl-letf (((symbol-function 'gptel-curl-get-response) #'transport)
                ((symbol-function 'gptel--url-get-response) #'transport)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (prompt &rest _)
                    (if (and child-reply system)
                        (list :meta `((responseText . ,child-reply)))
                      (setq system prompt)
                      (list :meta `((responseText . "Done") (rosterLog . ,log)
                                  (suppressResponseOnStop . t)
                                  (compactBeforeBatch . ,(when compact 0))
                                  (toolBatches . ,(vector
                                                   (vconcat (cl-loop for (name . args) in calls for n from 1
                                                                     collect `((name . ,name) (id . ,(format "id%d" n))
                                                                               (args . ,args)))))))))))))
        (when (and compact (not acp))
          (let ((target (niwa-compact-target-main-target)))
            (niwa-compact-target-call target :apply "Initial inspection complete." nil nil nil nil 0)
            (niwa-compact-target-begin-root-context-epoch target nil)
            (niwa-compact-target-call target :complete nil)))
        (goto-char (point-max))
        (cond
         (agent
          (let (outcome)
            (if (stringp origin)
                (should (eq 'started (plist-get (niwa-agent-control-send-message niwa--session origin prompt)
                                                :delivery)))
              (niwa-agent-control-spawn niwa--session (niwa-agent-name origin) prompt
                                        (lambda (value) (setq outcome value)) :agent origin))
            (should-not (plist-get outcome :error))
            (when job
              ;; Live commands hold the agent's final response.
              (niwa-test--await 10 "Missing observer replies" (or results (file-exists-p log)))
              (niwa-execution-stop-user niwa--session (funcall job)))
            (niwa-test--await 10 "Agent did not settle"
              (not (niwa-agent-control-active-turn-p niwa--session)))))
         ((eq origin 'goal)
          (should (eq 'dispatched (niwa-goal-continue-if-idle niwa--session buffer))))
         ((functionp origin) (funcall origin))
         (origin
            (let* ((now (niwa-schedule-now)) (niwa-schedule-clock (lambda () now)))
              (niwa-view--ensure buffer)
              (niwa-schedule-create niwa--session buffer "5m" prompt)
              (cl-incf now 300)
              (niwa-schedule-run-due)
              (niwa-test--await 10 "No wake-up" (or input (file-exists-p log)))))
         (t
          (with-current-buffer (niwa-view--ensure buffer)
            (niwa-view-composer-insert prompt)
            (with-current-buffer (niwa-view-composer-buffer) (niwa-view-send)))))
        (niwa-test--await 10 "Turn did not settle" (not (niwa-turn-busy-p buffer)))
        (unless agent (should (eq (or outcome 'success) (niwa-session-last-outcome niwa--session))))
        (when acp
          (pcase-let ((`[,tools ,content ,replies] (with-temp-buffer
                                            (insert-file-contents log)
                                            (json-parse-buffer :object-type 'plist))))
            (delete-file log)
            (setq schemas tools input (list system content) results replies)))
        (let ((names (mapcar (lambda (schema) (plist-get schema :name)) schemas)))
          (should-not (seq-intersection names niwa-roster-test--retired))
          (list names (format "%S" input) (format "%s" results) schemas
                (mapcar (lambda (item) (format "%s" item))
                        (if acp (seq-remove (lambda (row) (plist-member row :compactContext)) results)
                          results))))))))

(defun niwa-roster-test--probe (name args route)
  "Discover NAME and call it with ARGS via ROUTE in the current chat.
ROUTE is `native' or `eval'.  Return the native wire schema (nil for a
deferred tool), individual reply and rendered view buffer."
  (pcase-let* ((address (concat "tools://" (url-hexify-string name)))
               (short (car (last (split-string name "/"))))
               (native (eq route 'native))
               (call (if native (cons short args)
                       (list "eval" :expression (prin1-to-string `(niwa-call-tool ,name ,@args)))))
               (`(,_ ,_ ,_ ,_ (,listing ,contract))
                (niwa-roster-test--turn
                 "Check the offered operation."
                 `(("read" :file_path "tools://") ("read" :file_path ,address))))
               (`(,names ,_ ,_ ,schemas (,reply))
                (niwa-roster-test--turn "Run the operation." (list call)))
               (schema (seq-find (lambda (item) (equal short (plist-get item :name))) schemas)))
    (should (= (if native 1 0) (cl-count short names :test #'equal)))
    (should (string-search (format "%s %s [%s;" address name (if native "Native" "live eval")) listing))
    (should (string-search (if native (format "Native: call %s directly." short)
                             (format "(niwa-call-tool %S" name)) contract))
    (list (if (plist-member schema :parameters)
              (json-parse-string (gptel--json-encode schema) :object-type 'plist)
            schema)
          reply (niwa-view--ensure (current-buffer)))))

(defun niwa-roster-test--offer (call &optional origin)
  "Sample ORIGIN's offer during CALL, using bash for a turn without read.
Return native and deferred names, native and bridge inspections, and
the promoted subset of the native offer."
  (let* (observed inspections bridge promotions native deferred
         (niwa-pipeline-tool-event-hook
          (cons (lambda (event)
                  (unless observed
                    (with-current-buffer (plist-get event :data-buffer)
                      (let* ((owner (or niwa--agent-invocation niwa--session))
                             (engine (or niwa--agent-invocation (niwa-engine-owner niwa--current-request)))
                             (info (niwa-engine-info engine)))
                        (dolist (family '(tools tasks skills quotas info inbox goal executions agents))
                          (pcase (niwa-tools-inspection-allowed-p owner engine family)
                            ('native (push family inspections))
                            ('eval (push family bridge))))
                        (setq promotions (mapcar #'cdr (plist-get info :niwa-promoted-tools))
                              observed t)))))
                niwa-pipeline-tool-event-hook))
         (turn (niwa-roster-test--turn
                "Check available operations."
                (pcase call
                  ('read '(("read" :file_path "tools://")))
                  ('Eval '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")))
                  ('bash '(("bash" :command "true" :description "Check shell")))) nil origin))
         (wire (car turn)) (reply (car (nth 4 turn))) (start 0) (case-fold-search nil))
    (should observed)
    (if (eq call 'bash) (setq native wire)
      ;; The Eval receipt can repeat the child's entire result.
      (setq reply (substring reply 0 (string-search niwa-tool-render-data-open reply)))
      (while (string-match "tools://[^ ]+ \\([^ ]+\\) \\[\\(Native\\|live eval\\);" reply start)
        (if (equal (match-string 2 reply) "Native")
            (push (match-string 1 reply) native)
          (push (match-string 1 reply) deferred))
        (setq start (match-end 0)))
      (ert-info (reply)
        (should (equal (sort wire #'string<)
                       (sort (mapcar (lambda (name) (car (last (split-string name "/")))) native) #'string<)))))
    (setq native (sort native #'string<))
    (list native (sort deferred #'string<) inspections bridge
          (seq-intersection native promotions))))

(provide 'niwa-roster-test-support)
;;; niwa-roster-test-support.el ends here
