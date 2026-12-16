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
(require 'niwa-compact-target)
(require 'niwa-pipeline)
(require 'niwa-presets)

(defconst niwa-roster-test--inspections
  '("ListSkills" "ToolSearch" "TaskList" "GetGoal" "ListAgents" "ListExecutions"
    "SubscriptionUsage" "InboxLookup" "EmacsManual"))

(defun niwa-roster-test--assert-absent ()
  "Check both registries, including lazy lookup and guessed calls."
  (dolist (name niwa-roster-test--inspections)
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
             ,@body
             (niwa-roster-test--assert-absent)))))))

(defun niwa-roster-test--turn (prompt calls &optional compact origin job)
  "Send PROMPT from ORIGIN, attempt CALLS after COMPACT, then stop JOB.
ORIGIN is nil for the root, t for a wake-up, a role to spawn or an idle
agent's path for a follow-up.  Return names, input, combined results,
schemas and individual tool replies in order."
  (let* ((buffer (current-buffer))
         (log (file-name-concat default-directory "roster.json"))
         (acp (niwa-claude-code-backend-p gptel-backend))
         (agent (or (niwa-agent-p origin) (stringp origin)))
         (niwa-coordination-test--answers '("Done"))
         (niwa-coordination-test--payloads nil)
         (pending calls) (index 0) schemas input results system)
    (cl-labels
        ((transport (fsm)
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
                    (setq system prompt)
                    (list :meta `((responseText . "Done") (rosterLog . ,log)
                                  (compactBeforeBatch . ,(when compact 0))
                                  (toolBatches . ,(vector
                                                   (vconcat (cl-loop for (name . args) in calls for n from 1
                                                                     collect `((name . ,name) (id . ,(format "id%d" n))
                                                                               (args . ,args))))))))))))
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
        (unless agent (should (eq 'success (niwa-session-last-outcome niwa--session))))
        (when acp
          (pcase-let ((`[,tools ,content ,replies] (with-temp-buffer
                                            (insert-file-contents log)
                                            (json-parse-buffer :object-type 'plist))))
            (delete-file log)
            (setq schemas tools input (list system content) results replies)))
        (let ((names (mapcar (lambda (schema) (plist-get schema :name)) schemas)))
          (should-not (seq-intersection names niwa-roster-test--inspections))
          (list names (format "%S" input) (format "%s" results) schemas
                (mapcar (lambda (item) (format "%s" item))
                        (if acp (seq-remove (lambda (row) (plist-member row :compactContext)) results)
                          results))))))))

(provide 'niwa-roster-test-support)
;;; niwa-roster-test-support.el ends here
