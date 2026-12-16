;;; test-niwa-presets-roster.el --- Delivered tool routes -*- lexical-binding: t -*-

;;; Commentary:
;; Observe gptel below WAIT and Claude Code at the fixture peer's MCP client.

;;; Code:

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-agent-exec)
(require 'niwa-claude-code)
(require 'niwa-compact-target)
(require 'niwa-goal)
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))
(require 'niwa-pipeline)
(require 'niwa-presets)
(require 'niwa-recording-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "niwa-recording-test-support"))
(require 'niwa-skills-invoke)
(require 'niwa-subscription-usage-provider)
(require 'niwa-workspace-inbox)

(defconst niwa-roster-test--inspections
  '("ListSkills" "ToolSearch" "TaskList" "GetGoal" "ListAgents" "ListExecutions"
    "SubscriptionUsage" "InboxLookup" "EmacsManual"))

(defun niwa-roster-test--reduce ()
  "Keep capability declarations but remove listing implementations in this fixture."
  (dolist (name niwa-roster-test--inspections)
    (let ((tool (niwa-tool-ensure name)))
      (setf (niwa-tool-inspection-only-p tool) t (niwa-tool-handler tool) nil)))
  (dolist (name '("Bash" "WriteStdin" "StopExecution" "Monitor" "SendMessage" "WaitAgent"))
    (let* ((tool (niwa-tool-ensure name)) (provider (niwa-tool-gptel-tool tool)))
      (cl-labels ((update (s)
                    (if (stringp s)
                        (string-replace "ListAgents" "Read sessions://current/agents/"
                                        (string-replace "ListExecutions" "Read sessions://current/executions/" s))
                      s)))
        (setf (gptel-tool-description provider) (update (gptel-tool-description provider))
              (niwa-tool-prompt tool) (gptel-tool-description provider))
        (dolist (arg (gptel-tool-args provider))
          (setf (plist-get arg :description) (update (plist-get arg :description)))))))
  (pcase-dolist (`(,name ,actions ,description)
                 '(("Schedule" ["create" "change" "cancel"] "Create, change or cancel a schedule.")
                   ("Delegate" ["start" "report"] "Delegate or report assigned work.")))
    (let* ((tool (niwa-tool-ensure name)) (provider (niwa-tool-gptel-tool tool))
           (allowed actions))
      (setf (niwa-tool-args tool) (copy-tree (niwa-tool-args tool) t)
            (plist-get (nthcdr 4 (car (niwa-tool-args tool))) :enum) allowed
            (plist-get (car (gptel-tool-args provider)) :enum) allowed
            (niwa-tool-summary tool) description (niwa-tool-prompt tool) description
            (gptel-tool-description provider) description))))

(defmacro niwa-roster-test--with-engines (&rest body)
  "Run BODY in a new session on each offline engine."
  (declare (indent 0))
  `(dolist (engine '(gptel acp))
     (ert-info ((symbol-name engine))
       (niwa-engine-test--with-claude-session
         (niwa-request-end)
         (when (eq engine 'gptel)
           (gptel-make-openai "Fixture" :key "fixture" :models '((fixture :capabilities (tool-use))))
           (niwa-model-set-session-provider session (niwa-model-resolve-provider "Fixture:fixture") buffer))
         (let ((niwa-preset--registry nil) (gptel--known-presets nil)
               (niwa-tool--registry (make-hash-table :test #'equal))
               (niwa-tool--resolve-cache (make-hash-table :test #'equal))
               (niwa-skill-dirs '(".niwa/skills")) (niwa-skills-check-for-modifications nil))
           (niwa-tools-register)
           (niwa--define-presets)
           (niwa-chat-install-request-hooks)
           (setq-local gptel-send--handlers (niwa-preset--build-handlers (copy-tree gptel-send--handlers))
                       gptel-send--transitions (niwa-preset--build-transitions (copy-tree gptel-send--transitions)))
           (add-hook 'gptel-prompt-transform-functions #'niwa-view--transform-model-input -91 t)
           ,@body)))))

(defun niwa-roster-test--turn (prompt calls &optional compact origin job)
  "Send PROMPT from ORIGIN, attempt CALLS after COMPACT, then stop JOB."
  (let* ((buffer (current-buffer))
         (log (file-name-concat default-directory "roster.json"))
         (acp (niwa-claude-code-backend-p gptel-backend))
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
         ((niwa-agent-p origin)
          (let (outcome)
            (niwa-agent-control-spawn niwa--session (niwa-agent-name origin) prompt
                                      (lambda (value) (setq outcome value)) :agent origin)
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
        (unless (niwa-agent-p origin) (should (eq 'success (niwa-session-last-outcome niwa--session))))
        (when acp
          (pcase-let ((`[,tools ,content ,replies] (with-temp-buffer
                                            (insert-file-contents log)
                                            (json-parse-buffer :object-type 'plist))))
            (delete-file log)
            (setq schemas tools input (list system content) results replies)))
        (list (mapcar (lambda (schema) (plist-get schema :name)) schemas)
              (format "%S" input) (format "%s" results) schemas)))))

(niwa-deftest niwa-presets-roster-native (:quiet t)
  (dolist (preset '(niwa-bash niwa-lean niwa-implement))
    (niwa-roster-test--with-engines
      (niwa-roster-test--reduce)
      (niwa-preset-apply preset)
      (let* ((edit (not (eq preset 'niwa-bash))) (full (eq preset 'niwa-implement))
             (calls `(("Bash" :command "printf native-proof" :description "Check fixture output")
                      ,@(when edit '(("ApplyPatch" :patch "*** Begin Patch\n*** Add File: proof.txt\n+written\n*** End Patch")
                                     ("Read" :file_path "proof.txt")))
                      ,@(when full '(("Glob" :pattern "*.txt") ("Grep" :pattern "written" :output_mode "content")
                                     ("Monitor" :command "true" :description "Watch local completion" :timeout_ms 1000)
                                     ("Notify" :text " ")))))
             (result (nth 2 (niwa-roster-test--turn "Check a local change." calls))))
        (should (string-search "native-proof" result))
        (when edit (should (string-search "1\twritten" result)))
        (when full
          (should (string-search "proof.txt\n1:written" result))
          (should (>= (length (split-string result "/proof.txt")) 3))
          (should (string-search "<monitor-execution" result))
          (should (string-search "Notify needs one nonblank line" result)))))))

(niwa-deftest niwa-presets-roster-discovery (:quiet t)
  (dolist (preset '(niwa-lean niwa-bash))
    (niwa-roster-test--with-engines
      (niwa-preset-apply preset)
      (let ((bash (eq preset 'niwa-bash)))
        (pcase-let ((`(,names ,_ ,result ,schemas)
                     (niwa-roster-test--turn
                      "Which commands are running?"
                      (if bash '(("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"tools://\")"))
                        '(("Read" :file_path "tools://"))))))
          (should (equal (sort names #'string<)
                         (if bash '("Bash" "Eval") '("ApplyPatch" "Bash" "Eval" "Read"))))
          (should (string-search "tools://WriteStdin WriteStdin [live Eval" result))
          (should-not (string-search "tools://Skill" result))
          (let ((description (plist-get (cl-find "Eval" schemas :key (lambda (s) (plist-get s :name))
                                                  :test #'equal) :description)))
            (should (string-search "(niwa-call-tool \"Read\" :file_path \"tools://\")" description))
            (should (string-search "skill://" description))))))))

(niwa-deftest niwa-presets-roster-plan (:quiet t)
  (pcase-dolist (`(,preset ,reduced) '((niwa-lean nil) (niwa-bash nil) (niwa-implement nil)
                                      (niwa-lean t) (niwa-bash t) (niwa-implement t)))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-preset-apply preset)
      (niwa-plan-mode-enter session)
      (niwa-skills-test--write-skill
       (file-name-concat root ".niwa/skills") "limited"
       "name: limited\ndescription: Inspect only\nbridge-tools: [Imenu]" "Outline $ARGUMENTS here")
      (niwa-skills-install session buffer)
      (should (niwa-session-get-skill session "limited"))
      (should (equal (niwa-skill-bridge-tools (niwa-session-get-skill session "limited")) '("Imenu")))
      (pcase-let ((`(,names ,input ,result ,_)
                   (niwa-roster-test--turn "$limited this file"
                                          '(("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"tools://\")")))))
        (should (string-search "Outline this file here" input))
        (should-not (member "Eval" names))
        (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool Eval") result))
        (when (eq preset 'niwa-bash) (should-not (string-search "tools://" result)))
        (pcase preset
          ('niwa-bash (should (equal names '("Bash"))))
          ('niwa-lean (should (equal (sort names #'string<) '("ApplyPatch" "Bash" "Read"))))
          (_ (should (member "Skill" names))
             (should (member "Imenu" names))
             (should-not (member "Agent" names))))))))

(defun niwa-roster-test--closed (root session buffer)
  "Install a hook and bridge restriction in ROOT for SESSION and BUFFER."
  (niwa-skills-test--write-skill
   (file-name-concat root ".niwa/skills") "closed"
   "name: closed\ndescription: No bridge\nbridge-tools: []
hooks:
  PreToolUse:
    - matcher: Eval
      hooks:
        - type: elisp
          function: niwa-roster-test--observe" "Inspect $ARGUMENTS here")
  (niwa-skills-install session buffer))

(niwa-deftest niwa-presets-roster-admission (:quiet t)
  (niwa-roster-test--with-engines
    (when ,reduced (niwa-roster-test--reduce))
    (niwa-preset-apply 'niwa-bash)
    (niwa-roster-test--closed root session buffer)
    (let ((niwa-hooks-require-project-trust nil) (attempts 0) events
          (replacement (and ,replace (eq engine 'acp))))
      (cl-letf (((symbol-function 'niwa-roster-test--observe)
                 (lambda (event) (push (plist-get event :tool-name) events) nil)))
        (cl-letf (((symbol-function 'niwa-goal-capture-request)
                   (lambda (&rest _)
                     (cl-incf attempts)
                     (when replacement
                       (niwa-skills-clear-pending-context)
                       (niwa-skills-activate-context 'user :bridge-tools nil))
                     (error "Fixture capture failed")))
                  ((symbol-function 'niwa-claude-code-launch) (lambda (&rest _) (ert-fail "Launched")))
                  ((symbol-function 'gptel-curl-get-response) (lambda (&rest _) (ert-fail "Sent")))
                  ((symbol-function 'gptel--url-get-response) (lambda (&rest _) (ert-fail "Sent"))))
          (with-current-buffer (niwa-view--ensure buffer)
            (niwa-view-composer-insert "$closed first")
            (with-current-buffer (niwa-view-composer-buffer) (ignore-errors (niwa-view-send))))
          (niwa-test--await 5 "Capture failure did not settle" (not (niwa-turn-busy-p buffer)))
          (should (= attempts 1)))
        (pcase-let ((`(,_ ,input ,result ,_)
                     (niwa-roster-test--turn
                      "Check current work." '(("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"tools://\")")))))
          (should-not events)
          (should-not (string-search "Inspect first here" input))
          (should (string-search (if replacement "Read is not available" "tools://WriteStdin") result))
          (should-not (niwa-session-invoked-skills session))))))
  (reduced replace) nil nil t nil t t)

(niwa-deftest niwa-presets-roster-preparation (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-roster-test--reduce)
    (niwa-preset-apply 'niwa-bash)
    (niwa-roster-test--closed root session buffer)
    (when (eq engine 'acp)
      (let ((attempts 0))
        (cl-letf (((symbol-function 'niwa-claude-code-launch)
                   (lambda (&rest _) (ert-fail "Launched after preparation failure")))
                  ((symbol-function 'niwa-skills-commit-invoked-records)
                   (lambda (&rest _) (cl-incf attempts) (error "Fixture preparation failed"))))
          (with-current-buffer (niwa-view--ensure buffer)
            (niwa-view-composer-insert "$closed first")
            (with-current-buffer (niwa-view-composer-buffer) (ignore-errors (niwa-view-send))))
          (niwa-test--await 5 "Preparation failed to settle" (not (niwa-turn-busy-p buffer)))
          (should (= attempts 1))
          (should (eq 'error (niwa-session-last-outcome session)))
          (should-not niwa-skills--pending-request-context)
          (should-not (niwa-session-external-conversations session)))))
    (let ((calls '(("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"tools://\")"))))
      (should (string-search "tools://WriteStdin" (nth 2 (niwa-roster-test--turn "Check current work." calls))))
      (let ((niwa-hooks-require-project-trust nil) events)
        (cl-letf (((symbol-function 'niwa-roster-test--observe)
                   (lambda (event) (push (plist-get event :tool-name) events) nil)))
          (pcase-let ((`(,names ,input ,result ,_)
                       (niwa-roster-test--turn "$closed again" calls)))
            (should (string-search "Inspect again here" input))
            (should (equal events '("Eval")))
            (pcase-let ((`(,record) (niwa-session-invoked-skills session)))
              (should (eq 'user (niwa-skill-invocation-record-origin record)))
              (should (equal (file-name-concat root ".niwa/skills/closed/SKILL.md")
                             (niwa-skill-invocation-record-source-path record)))
              (should (string-search "Inspect again here" (niwa-skill-invocation-record-prepared-body record))))
            (should-not (member "Skill" names))
            (should (string-search "Read is not available" result))
            (should-not (string-search "Read tools://" result))))))))

(defun niwa-roster-test--narrow ()
  "Register a fixture that narrows the active bridge between calls."
  (niwa-define-tool
   :name "Narrow" :description "Activate an internal skill restriction."
   :args ((label string :required "Label")) :read-only-p t
   :handler (lambda (args)
              (let ((jobs (equal (plist-get args :label) "jobs")))
                (niwa-skills-activate-context 'internal :bridge-tools (when jobs '("ListExecutions")))
                (list :result (if jobs "Jobs only" "Closed"))))))

(niwa-deftest niwa-presets-roster-narrow (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-roster-test--reduce)
    (niwa-roster-test--narrow)
    (setq-local niwa-preset-extra-tool-specs '((niwa-implement (:tool "Narrow"))))
    (niwa-preset-apply 'niwa-implement)
    (niwa-plan-mode-enter session)
    (with-temp-file (file-name-concat root "demo.el") (insert "(defun local-proof () nil)\n"))
    (niwa-skills-test--write-skill
     (file-name-concat root ".niwa/skills") "closed"
     "name: closed\ndescription: Inspect only\nbridge-tools: []" "Inspect $ARGUMENTS now")
    (niwa-skills-install session buffer)
    (should (null (niwa-skill-bridge-tools (niwa-session-get-skill session "closed"))))
    (pcase-let ((`(,names ,_ ,result ,_)
                 (niwa-roster-test--turn
                  "Explain the demo."
                  '(("Skill" :name "closed" :arguments "demo.el")
                    ("Imenu" :file_path "demo.el") ("Read" :file_path "niwa://") ("Narrow" :label "close")
                    ("Imenu" :file_path "demo.el") ("Read" :file_path "demo.el")
                    ("Read" :file_path "niwa://") ("Read" :file_path "tools://")))))
      (should (member "Imenu" names))
      (should (string-search "Inspect demo.el now" result))
      (should (string-search "defun local-proof" result))
      (should (string-search "demo.el:1: local-proof" result))
      (should (= 2 (length (split-string result "niwa://quotas/"))))
      (should (string-search (if (eq engine 'acp) "Imenu is no longer available"
                               "Unknown tool Imenu. Read tools://") result))
      (should-not (string-search "tools://Imenu" result)))))

(niwa-deftest niwa-presets-roster-implement (:quiet t)
  (dolist (reduced '(nil t))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-preset-apply 'niwa-implement)
      (pcase-let ((`(,names ,input ,result ,schemas)
                   (niwa-roster-test--turn
                    "Outline this session's work."
                    '(("Read" :file_path "tools://")
                      ("Eval" :expression "(niwa-call-tool \"TaskList\")")
                      ("Read" :file_path "sessions://current/tasks/")
                      ("Read" :file_path "sessions://current/goal")
                      ("Schedule" :action "list")))))
        (should (equal (sort names #'string<)
                       (append '("ApplyPatch" "Bash" "Eval" "Glob" "Grep" "Monitor" "Notify"
                                 "Read" "Schedule" "Skill")
                               (unless reduced '("ToolSearch")) '("WriteStdin"))))
        (should (string-search "tools://Agent Agent [live Eval" result))
        (if reduced
            (progn
              (should (string-search "TaskList is not available" result))
              (should (string-search "Schedule input is invalid" result))
              (dolist (name niwa-roster-test--inspections)
                (should-not (string-search (concat "tools://" name) result))
                (should-not (string-search name (format "%s %s" input schemas)))))
          (should (string-search "tools://TaskList" result))
          (should (string-search "schedules" result)))
        (should (= 3 (length (split-string result "live observed"))))))))

(niwa-deftest niwa-presets-roster-pair (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-roster-test--reduce)
    (niwa-preset-apply 'niwa-implement)
    (niwa-skills-install session buffer)
    (should (niwa-session-get-skill session "pair"))
    (let (questions)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt &rest _)
                   (push prompt questions)
                   (pcase prompt ("Partner model: " "Claude Code:sonnet") ("Partner effort: " "high")
                          (_ (error "Unexpected selector: %s" prompt))))))
        (pcase-let ((`(,_ ,input ,result ,_)
                     (niwa-roster-test--turn
                      "$pair review count.py with a partner."
                      '(("Read" :file_path "tools://Agent") ("Skill" :name "pair")
                        ("Eval" :expression "(niwa-call-tool \"Skill\" :name \"pair\")")))))
          (should (equal questions '("Partner effort: " "Partner model: ")))
          (dolist (marker '("Partner selection" "Claude Code:sonnet" ":effort high" "review count.py"))
            (should (string-search marker input)))
          (should (string-search "Agent [live Eval" result))
          (should (string-search "already attached" result))
          (should (string-search "Skill is not available" result)))))))

(niwa-deftest niwa-presets-roster-unattended (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-roster-test--reduce)
    (niwa-preset-apply 'niwa-implement)
    (niwa-skills-install session buffer)
    (let (questions)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt &rest _) (push prompt questions) (user-error "Unattended selector attempted"))))
        (pcase-let ((`(,_ ,input ,result ,_)
                     (niwa-roster-test--turn "$pair review count.py with a partner."
                                            '(("Read" :file_path "tools://") ("Skill" :name "pair")) nil t)))
          (should (string-search "$pair review" input))
          (should-not (string-search "Partner selection" input))
          (should-not (string-search "tools://Ask" result))
          (should (string-search "not model-invocable" result))
          (should-not questions))))))

(niwa-deftest niwa-presets-roster-recover (:quiet t)
  (pcase-dolist (`(,preset ,reduced) '((niwa-lean nil) (niwa-bash nil) (niwa-implement nil)
                                      (niwa-lean t) (niwa-bash t) (niwa-implement t)))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-preset-apply preset)
      (let* ((bash (eq preset 'niwa-bash))
             (calls `(("ListExecutions")
                      ,(if bash '("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"tools://WriteStdin\")")
                         '("Read" :file_path "tools://WriteStdin"))
                      ,(if (eq preset 'niwa-implement) '("WriteStdin" :execution_id "absent")
                         '("Eval" :expression "(niwa-call-tool \"WriteStdin\" :execution_id \"absent\")"))
                      ("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"sessions://current/executions/\")"))))
        (dolist (compact '(nil t))
          (pcase-let ((`(,names ,input ,result ,_)
                       (niwa-roster-test--turn "Check my running commands." calls compact)))
            (should-not (member "ListExecutions" names))
            (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool ListExecutions") result))
            (when compact
              (if (eq engine 'acp) (should (string-search "compactContext" result))
                (should (string-search "Initial inspection complete." input))))
            (should (string-search "WriteStdin [" result))
            (should (string-search "No yielded execution with that id" result))
            (should (string-search "No yielded executions." result))))))))

(niwa-deftest niwa-presets-roster-roles (:quiet t)
  (dolist (role '("worker" "explorer"))
    (dolist (reduced '(nil t))
      (niwa-roster-test--with-engines
        (when reduced (niwa-roster-test--reduce))
        (niwa-preset-apply 'niwa-implement)
        (niwa-skills-install session buffer)
        (pcase-let ((`(,names ,input ,result ,_)
                     (niwa-roster-test--turn
                      "$pair review local code."
                      '(("Read" :file_path "tools://") ("Skill" :name "pair")
                        ("Eval" :expression "(niwa-call-tool \"Skill\" :name \"pair\")")
                        ("Read" :file_path "workspace://inbox/")) nil (niwa-agent-get role))))
          (should (string-search "$pair review local code." input))
          (should-not (string-search "Partner selection" input))
          (should (member "Skill" names))
          (should (string-search "not model-invocable" result))
          (should (eq (not (member "ToolSearch" names)) reduced))
          (should-not (string-search "tools://Inbox" result))
          (if (equal role "worker")
              (progn (should (string-search "Skill is not available" result))
                     (should (string-search "tools://Imenu Imenu [live Eval" result)))
            (should-not (member "Eval" names))
            (should (string-search "tools://Imenu Imenu [Native" result))))))))

(niwa-deftest niwa-presets-roster-inheritance (:quiet t)
  (dolist (reduced '(nil t))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-preset-apply 'niwa-implement)
      (ert-info ((format "Reduced: %s" reduced))
        (let ((result (nth 2 (niwa-roster-test--turn
                              "Check the task list." '(("Read" :file_path "sessions://current/tasks/"))
                              nil (niwa-agent-default)))))
          (should (string-search "live observed" result)))))))

(niwa-deftest niwa-presets-roster-status-bridge (:quiet t)
  (dolist (reduced '(nil t))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-preset-apply 'niwa-bash)
      (niwa-skills-test--write-skill
       (file-name-concat root ".niwa/skills") "jobs"
       "name: jobs\ndescription: Check status\nbridge-tools: [ListExecutions]" "Status only: $ARGUMENTS")
      (niwa-skills-install session buffer)
      (pcase-let ((`(,names ,input ,result ,schemas)
                   (niwa-roster-test--turn
                    "$jobs now"
                    `(("Eval" :expression ,(if reduced "(niwa-call-tool \"Read\" :file_path \"sessions://current/executions/\")"
                                             "(niwa-call-tool \"ListExecutions\")"))
                      ("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"tools://\")")
                      ("Eval" :expression "(niwa-call-tool \"WriteStdin\" :execution_id \"absent\")")))))
        (should (equal names '("Bash" "Eval")))
        (should (string-search "Status only: now" input))
        (should (string-search "No yielded executions." result))
        (should (string-search "WriteStdin is not available" result))
        (should (string-search (if reduced "Outside this inspection" "Read is not available") result))
        (when reduced
          (should (string-search "sessions://current/executions/" (plist-get (elt schemas 1) :description)))
          (should-not (string-search "Read `tools://` for current contracts" input))
          (should-not (string-search "Retained:" result)))))))

(niwa-deftest niwa-presets-roster-status-only (:quiet t)
  ;; A retained status-only observer cannot silently acquire a general reader.
  (dolist (reduced '(nil t))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-preset-apply 'niwa-implement)
      (let* ((role (niwa-agent--create :name "observer" :description "Report command status"
                                       :frozen-p t :system-prompt "You are a read-only observer."
                                       :tools '((:tool "ListExecutions"))))
             (origin "/root/observer")
             (niwa-execution-mailbox-delivery-function #'niwa-tool-exec-handle-execution-event)
             (run (symbol-function 'niwa-agent-exec-run)) id)
        (unwind-protect
            (cl-letf (((symbol-function 'niwa-agent-exec-run)
                       (lambda (callback type description invocation conversation)
                         (let ((job (test-niwa-execution--start-managed
                                     session root '("sh" "-c" "printf 'private-%s' marker; exec sleep 60")
                                     :owner origin :owner-context invocation :data-buffer conversation)))
                           (setq id (plist-get (plist-get job :facts) :execution-id)))
                         (funcall run callback type description invocation conversation))))
              (pcase-let ((`(,names ,input ,result ,schemas)
                           (niwa-roster-test--turn
                            "Check my running commands."
                            '(("ListExecutions") ("Read" :file_path "sessions://current/executions/")
                              ("Read" :file_path "sessions://current/executions/output/")
                              ("Read" :file_path "tools://") ("Read" :file_path "file.txt"))
                            nil role (lambda () (should (stringp id)) id))))
                (should (string-search "Check my running commands." input))
                (should (equal names (if reduced '("Read") '("ListExecutions"))))
                (should (string-search id result))
                (should-not (string-search "private-marker" result))
                (when reduced
                  (should (string-search "sessions://current/executions/" (plist-get (elt schemas 0) :description)))
                  (should-not (string-search "relative path" (format "%S" schemas)))
                  (should-not (string-match-p "Retained:\\|output_path=\\|Read tools://" result))
                  (should (= 3 (1- (length (split-string result "Outside this inspection"))))))
                (if (eq engine 'gptel)
                    (should (string-search (if reduced "Unknown tool ListExecutions" "Unknown tool Read") result))
                  (should (= (if reduced 1 4) (1- (length (split-string result "lacks its admitted tool"))))))))
          (when id (test-niwa-execution--stop-all session origin (list id))))))))

(niwa-deftest niwa-presets-roster-evidence (:quiet t)
  (niwa-roster-test--with-engines
    (when ,reduced (niwa-roster-test--reduce))
    (unless ,native
      (setq-local niwa-preset-extra-tool-specs
                  '((niwa-lean (:discoverable (:tool "TaskList")) (:discoverable (:tool "GetGoal"))
                               (:discoverable (:tool "SubscriptionUsage")) (:discoverable (:tool "InboxLookup"))))))
    (niwa-preset-apply 'niwa-lean)
    (niwa-plan-mode-enter session)
    (niwa-roster-test--closed root session buffer)
    (niwa-coordination--with-store
     workspace (lambda (store) (niwa-coordination--write
                                workspace (plist-put store :chat-id (niwa-session-session-id session)))))
    (niwa-workspace-inbox--tx
     workspace "route" "issue:2" nil
     (lambda (thread)
       (plist-put thread :events '((:event-id "note:1" :epoch 1 :phase claimed :title "Stored proof")))))
    (setf (niwa-session-tasks session) (list (niwa-task--create :id 1 :subject "Task proof" :status 'pending))
          (niwa-session-goal session) (niwa-goal--create :id "g" :objective "Goal proof" :status 'complete
                                                        :tokens-used 7 :time-used-seconds 9 :turns-run 1))
    (let ((calls '(("TaskList") ("GetGoal") ("SubscriptionUsage")
                   ("InboxLookup" :connection "route" :event_id "note:1")))
          (reads '(("Read" :file_path "sessions://current/tasks/") ("Read" :file_path "sessions://current/goal")
                   ("Read" :file_path "niwa://quotas/") ("Read" :file_path "workspace://inbox/route/events/note%3A1"))))
      (when ,native (dolist (call calls) (niwa-preset-add-session-tool (car call))))
      (cl-letf (((symbol-function 'niwa-subscription-usage-provider-backends)
                 (lambda () (list (cons gptel-backend t))))
                ((symbol-function 'niwa-subscription-usage-provider-readings)
                 (lambda (_ callback) (funcall callback '((:quota "Quota proof")) nil) #'ignore)))
        (dolist (batch (list calls reads))
          (pcase-let ((`(,names ,input ,result ,_)
                       (niwa-roster-test--turn (if ,native "$closed progress" "Check progress.") batch)))
            (when ,native (should (string-search "Inspect progress here" input)))
            (should (member "Read" names))
            (should-not (member "Eval" names))
            (should-not (member "ToolSearch" names))
            (dolist (call calls) (should (eq (and ,native (not ,reduced)) (and (member (car call) names) t))))
            (let ((proofs '("Task proof" "Goal proof" "Quota proof" "Stored proof")))
              (should (equal (and ,native (or (eq batch reads) (not ,reduced)) proofs)
                             (seq-filter (lambda (proof) (string-search proof result)) proofs)))))))))
  (reduced native) nil t t t nil nil t nil)

(defun niwa-roster-test--restore-inbox (workspace session buffer)
  "Restore SESSION's own receipt in WORKSPACE alongside a peer's in BUFFER."
  (niwa-session-control-transfer-register-root-buffer session buffer)
  (dolist (own '(nil t))
    (niwa-workspace-inbox--tx
     workspace "route" (if own "issue:2" "issue:3") nil
     (lambda (thread)
       (plist-put (plist-put thread :owner (list :session (if own (niwa-session-session-id session) "other")))
                  :events (list (list :event-id (if own "note:1" "note:2") :epoch 1 :phase 'claimed
                                      :title (if own "Stored proof" "Other proof")))))))
  (niwa-workspace-inbox-restore-session-tools session))

(niwa-deftest niwa-presets-roster-mixed (:quiet t)
  (pcase-dolist (`(,reduced ,bridge) '((nil "") (t "") (nil "ListExecutions") (t "ListExecutions") (nil "Read") (t "Read")))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-roster-test--narrow)
      (setq-local niwa-preset-extra-tool-specs '((niwa-bash (:tool "Narrow"))))
      (niwa-preset-apply 'niwa-bash)
      (niwa-roster-test--restore-inbox workspace session buffer)
      (with-temp-file (file-name-concat root "demo.txt") (insert "Ordinary proof"))
      (niwa-skills-test--write-skill
       (file-name-concat root ".niwa/skills") "check"
       (format "name: check\ndescription: Check receipts\nbridge-tools: [%s]" bridge)
       "Inspect: $ARGUMENTS")
      (niwa-skills-install session buffer)
      (pcase-let* ((ordinary (equal bridge "Read")) (jobs (equal bridge "ListExecutions"))
                   (attempt (cond (ordinary "(niwa-call-tool \"Read\" :file_path \"demo.txt\")")
                                  (reduced "(niwa-call-tool \"Read\" :file_path \"sessions://current/executions/\")")
                                  (t "(niwa-call-tool \"ListExecutions\")")))
                   (`(,names ,input ,result ,schemas)
                    (niwa-roster-test--turn
                     "$check receipt"
                     `(("Read" :file_path "sessions://current/executions/")
                       ,(if ordinary '("Read" :file_path "demo.txt")
                          '("Eval" :expression "(condition-case nil (niwa-call-tool \"Read\" :file_path \"workspace://inbox/route/events/note%3A1\") (niwa-tool-error \"Receipt denied\"))"))
                       ,@(when ordinary '(("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"workspace://inbox/route/events/note%3A1\")")))
                       ("Eval" :expression ,attempt)
                       ("Narrow" :label "close") ("Eval" :expression ,attempt)
                       ,(if reduced '("Read" :file_path "workspace://inbox/route/events/note%3A1")
                          '("InboxLookup" :connection "route" :event_id "note:1"))))))
        (should (string-search "Inspect: receipt" input))
        (should (member "Eval" names))
        (should (member (if reduced "Read" "InboxLookup") names))
        (pcase-let ((`(,before ,after) (split-string result "Closed")))
          (should (string-search "Stored proof" after))
          (should-not (string-search "Stored Inbox (revision" after))
          (if ordinary
              (progn (should (string-search "Ordinary proof" before))
                     (should (string-search "Stored Inbox (revision" before)))
            (should-not (string-search "Stored proof" before))
            (should (string-search "Receipt denied" before)))
          (should (string-search (if (or ordinary reduced) "Read is not available" "ListExecutions is not available") after)))
        (should (eq jobs (and (string-search "No yielded executions" result) t)))
        (when reduced
          (should (string-search "Outside this inspection (sessions://current/executions/)" result))
          (when ordinary (should (= 2 (1- (length (split-string result "Outside this inspection"))))))
          (when jobs
            (should (string-search "sessions://current/executions/"
                                   (plist-get (seq-find (lambda (item) (equal (plist-get item :name) "Eval")) schemas)
                                              :description)))))))))

(niwa-deftest niwa-presets-roster-fallback (:quiet t)
  (pcase-dolist (`(,reduced ,inbox) '((nil nil) (nil t) (t nil) (t t)))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-roster-test--narrow)
      (setq-local niwa-preset-extra-tool-specs '((niwa-bash (:tool "Narrow"))))
      (niwa-preset-apply 'niwa-bash)
      (when inbox (niwa-roster-test--restore-inbox workspace session buffer))
      (with-temp-file (file-name-concat root "demo.txt") (insert "Ordinary proof"))
      (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "check"
                                    "name: check\ndescription: Check jobs\nbridge-tools: [Read, ListExecutions]" "Inspect now")
      (niwa-skills-install session buffer)
      (pcase-let* ((file '("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"demo.txt\")"))
                   (status (if reduced '("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"sessions://current/executions/\")")
                             '("Eval" :expression "(niwa-call-tool \"ListExecutions\")")))
                   (`(,names ,input ,result ,_)
                    (niwa-roster-test--turn
                     "$check" `(,file ("Narrow" :label "jobs") ,status
                               ("Eval" :expression "(mapcar (lambda (path)
  (condition-case err (niwa-call-tool \"Read\" :file_path path)
    (niwa-tool-error (concat path \" denied: \" (cadr err)))))
  '(\"demo.txt\" \"sessions://current/executions/output/\" \"workspace://inbox/route/events/note%3A1\"))")
                               ("Narrow" :label "close") ,status)))
                   (`(,before ,jobs ,after) (split-string result "Jobs only\\|Closed")))
        (should (string-search "Inspect now" input))
        (should (eq (and reduced inbox) (and (member "Read" names) t)))
        (should (string-search "Ordinary proof" before))
        (should (string-search "No yielded executions." jobs))
        (should-not (string-match-p "Ordinary proof\\|Stored proof" jobs))
        (dolist (path '("demo.txt" "sessions://current/executions/output/" "workspace://inbox/route/events/note%3A1"))
          (should (string-search (concat path " denied: " (if reduced "Error: Outside this inspection" "Tool Read is not available")) jobs)))
        (should (string-search (if reduced "Read is not available" "ListExecutions is not available") after))))))

(niwa-deftest niwa-presets-roster-stored-only (:quiet t)
  (dolist (reduced '(nil t))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-preset-apply 'niwa-bash)
      (niwa-plan-mode-enter session)
      (niwa-roster-test--restore-inbox workspace session buffer)
      (pcase-let ((`(,names ,_ ,result ,schemas)
                   (niwa-roster-test--turn
                    "Check my receipt."
                    '(("InboxLookup" :connection "route" :event_id "note:1")
                      ("Read" :file_path "workspace://inbox/route/events/note%3A1")
                      ("Read" :file_path "workspace://inbox/route/threads/issue%3A2")
                      ("Read" :file_path "workspace://inbox/route/events/note%3A1/body")
                      ("Read" :file_path "workspace://inbox/route/events/note%3A2")
                      ("Read" :file_path "workspace://inbox/") ("Read" :file_path "sessions://current/executions/")))))
        (should-not (member "Eval" names))
        (should (member (if reduced "Read" "InboxLookup") names))
        (should-not (member (if reduced "InboxLookup" "Read") names))
        (should (= (if reduced 2 1) (1- (length (split-string result "Stored proof")))))
        (should-not (string-search "Other proof" result))
        (when reduced
          (should (string-search "workspace://inbox/" (format "%S" schemas)))
          (should (string-search "View unavailable" result))
          (should (= 2 (1- (length (split-string result "Outside this inspection"))))))))))

(niwa-deftest niwa-presets-roster-inbox-views (:quiet t)
  (pcase-dolist (`(,reduced ,declared) '((nil t) (t t) (nil nil) (t nil)))
    (niwa-roster-test--with-engines
      (niwa-recording-test--with-processes
        (when reduced (niwa-roster-test--reduce))
        (niwa-preset-apply 'niwa-bash)
        (niwa-plan-mode-enter session)
        (niwa-session-control-transfer-register-root-buffer session buffer)
        (let* ((views [(:name "message" :target "event_id" :kinds ["comment"])
                       (:name "diff" :target "thread_id" :thread_prefix "mr:")])
               (config `(:capabilities (:can_fetch t :can_review t ,@(when declared (list :inbox_views views)))
                         :answers (:note:1 "Body proof" :mr:2 "Review proof")))
               (instance (niwa-recording-test--start workspace "route" (json-parse-string (json-serialize config))))
               (fetchable (or (not reduced) declared))
               (event "workspace://inbox/route/events/note%3A1/message")
               (review "workspace://inbox/route/threads/mr%3A2/diff"))
          (dolist (own '(nil t))
            (niwa-workspace-inbox--tx
             workspace "route" (if own "mr:2" "mr:3") nil
             (lambda (thread)
               (plist-put (plist-put thread :owner (list :session (if own (niwa-session-session-id session) "other")))
                          :events (list (list :event-id (if own "note:1" "note:2") :epoch 1 :phase 'claimed
                                              :kind "comment" :title (if own "My receipt" "Peer receipt")))))))
          (niwa-workspace-inbox-restore-session-tools session)
          (when reduced
            (pcase-let ((`(,names ,_ ,result ,schemas)
                         (niwa-roster-test--turn
                          "Check stored receipts."
                          '(("Read" :file_path "workspace://inbox/route/events/note%3A1")
                            ("Read" :file_path "workspace://inbox/route/threads/mr%3A2")
                            ("Read" :file_path "workspace://inbox/route/events/note%3A2/message")
                            ("Read" :file_path "workspace://inbox/route/threads/mr%3A3/diff")
                            ("Read" :file_path "workspace://inbox/route/events/note%3A1/diff")
                            ("Read" :file_path "workspace://inbox/") ("Read" :file_path "file.txt")))))
              (should (member "Read" names))
              (should (string-search "advertised views" (format "%S" schemas)))
              (should (string-search "My receipt" result))
              (should-not (string-search "Peer receipt" result))
              (should (= 2 (1- (length (split-string result "Outside this inspection")))))
              (should (equal '("configure") (mapcar (lambda (row) (plist-get row :type))
                                                   (niwa-recording-test--input instance))))
              (should (eq declared (and (string-search (concat event "  event_id:") result) t)))
              (should (eq declared (and (string-search (concat review "  thread_id:") result) t)))))
          (pcase-let ((`(,names ,_ ,result ,_)
                       (niwa-roster-test--turn
                        "Get the current content."
                        (if reduced `(("Read" :file_path ,event) ("Read" :file_path ,review))
                          '(("InboxLookup" :connection "route" :event_id "note:1" :include_body t)
                            ("InboxLookup" :connection "route" :thread_id "mr:2" :include_review t))))))
            (should (member (if reduced "Read" "InboxLookup") names))
            (should-not (member (if reduced "InboxLookup" "Read") names))
            (should-not (member "Eval" names))
            (should (eq fetchable (and (string-search "Body proof" result) t)))
            (should (eq fetchable (and (string-search "Review proof" result) t)))
            (should (equal (and fetchable '(("note:1" nil) (nil "mr:2")))
                           (cl-loop for row in (niwa-recording-test--input instance)
                                    when (equal "fetch" (plist-get row :type))
                                    collect (list (plist-get row :event_id) (plist-get row :thread_id)))))))))))

(niwa-deftest niwa-presets-roster-inspection (:quiet t)
  (dolist (reduced '(nil t))
    (niwa-roster-test--with-engines
      (when reduced (niwa-roster-test--reduce))
      (niwa-coordination--with-store
       workspace (lambda (store) (niwa-coordination--write
                                  workspace (plist-put store :chat-id (niwa-session-session-id session)))))
      (niwa-workspace-inbox--tx
       workspace "route" "issue:2" nil
       (lambda (thread)
         (plist-put thread :events '((:event-id "note:1" :epoch 1 :phase claimed :title "Stored proof")))))
      (niwa-preset-apply 'niwa-implement)
      (niwa-skills-install session buffer)
      (pcase-let ((`(,names ,_ ,result ,_)
                   (niwa-roster-test--turn
                    "Find my assignments."
                    '(("Delegate" :action "status") ("Eval" :expression "(niwa-call-tool \"Delegate\" :action \"threads\")")
                      ("Inbox" :action "review" :connection "route" :thread_id "issue:2")
                      ("Skill" :name "pair") ("Eval" :expression "(niwa-call-tool \"Skill\" :name \"pair\")")
                      ("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"workspace://inbox/route/events/note%3A1\")")))))
        (should (member "Delegate" names))
        (should (member "Inbox" names))
        (should (string-search "Unsupported Inbox action" result))
        (should (string-search "not model-invocable" result))
        (should (string-search "Skill is not available" result))
        (should (string-search "Stored proof" result))
        (if reduced
            (let* ((message "Delegate input is invalid") (first (string-search message result)))
              (should first)
              (should (string-search message result (+ first (length message)))))
          (should (string-search "requests" result))
          (should (string-search "threads" result))))
      (niwa-plan-mode-enter session)
      (dolist (mode '(promoted absent explicit))
        (when (eq mode 'absent)
          (setq-local niwa-preset-extra-tool-specs
                      '((niwa-lean (:discoverable (:tool "SubscriptionUsage")))))
          (niwa-preset-apply 'niwa-lean))
        (when (eq mode 'explicit)
          (niwa-session-control-transfer-register-root-buffer session buffer)
          (should (niwa-workspace-inbox--tx
                   workspace "route" "issue:2" 1
                   (lambda (thread) (plist-put thread :owner (list :session (niwa-session-session-id session))))))
          (niwa-workspace-inbox-restore-session-tools session)
          (dolist (name '("SubscriptionUsage" "Skill"))
            (niwa-preset-add-session-tool name)))
        (pcase-let ((`(,names ,_ ,result ,_)
                     (niwa-roster-test--turn
                      "Which records can I inspect?"
                      '(("Read" :file_path "niwa://") ("Read" :file_path "workspace://inbox/route/events/note%3A1")
                        ("Read" :file_path "tools://")))))
          (should-not (member "Eval" names))
          (let ((allowed (not (eq mode 'absent))))
            (should (eq allowed (and (string-search "Stored proof" result) t)))
            (should (eq allowed (and (string-search "niwa://quotas/" result) t)))
            (should (eq allowed (and (member "Skill" names) t)))
            (should (eq (and allowed (not reduced)) (and (member "InboxLookup" names) t)))))))))

(provide 'test-niwa-presets-roster)
;;; test-niwa-presets-roster.el ends here
