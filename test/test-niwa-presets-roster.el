;;; test-niwa-presets-roster.el --- Delivered tool routes -*- lexical-binding: t -*-

;;; Commentary:
;; Offline requests and effects, not a matched model comparison.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-agent-exec)
(require 'niwa-claude-code)
(require 'niwa-goal)
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))
(require 'niwa-recording-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "niwa-recording-test-support"))
(require 'niwa-skills-invoke)
(require 'niwa-subscription-usage-provider)
(require 'niwa-workspace-inbox)

(niwa-deftest niwa-presets-roster-native (:quiet t)
  (dolist (preset '(niwa-bash niwa-lean niwa-implement))
    (niwa-roster-test--with-engines
      (niwa-preset-apply preset)
      (let* ((edit (not (eq preset 'niwa-bash))) (full (eq preset 'niwa-implement))
             (calls `(("bash" :command "printf native-proof" :description "Check fixture output")
                      ,@(when edit '(("apply-patch" :patch "*** Begin Patch\n*** Add File: proof.txt\n+written\n*** End Patch")
                                     ("read" :file_path "proof.txt")))
                      ,@(when full '(("glob" :pattern "*.txt") ("grep" :pattern "written" :output_mode "content")
                                     ("monitor" :command "true" :description "Watch local completion" :timeout_ms 1000)
                                     ("notify" :text " ")))))
             (result (nth 2 (niwa-roster-test--turn "Check a local change." calls))))
        (should (string-search "native-proof" result))
        (when edit (should (string-search "1\twritten" result)))
        (when full
          (should (string-search "proof.txt\n1:written" result))
          (should (>= (length (split-string result "/proof.txt")) 3))
          (should (string-search "<monitor-execution" result))
          (should (string-search "notify needs one nonblank line" result)))))))

(niwa-deftest niwa-presets-roster-discovery (:quiet t)
  (dolist (preset '(niwa-lean niwa-bash))
    (niwa-roster-test--with-engines
      (niwa-preset-apply preset)
      (let ((bash (eq preset 'niwa-bash)))
        (pcase-let ((`(,names ,_ ,result ,schemas)
                     (niwa-roster-test--turn
                      "Which commands are running?"
                      (if bash '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")"))
                        '(("read" :file_path "tools://"))))))
          (should (equal (sort names #'string<)
                         (if bash '("bash" "eval") '("apply-patch" "bash" "eval" "read"))))
          (should (string-search "tools://execution-io execution-io [live eval" result))
          (should-not (string-search "tools://skill" result))
          (let ((description (plist-get (cl-find "eval" schemas :key (lambda (s) (plist-get s :name))
                                                  :test #'equal) :description)))
            (should (string-search "(niwa-call-tool \"read\" :file_path \"tools://\")" description))
            (should (string-search "skill://" description))))))))

(niwa-deftest niwa-presets-roster-plan (:quiet t)
  (dolist (preset '(niwa-lean niwa-bash niwa-implement))
    (niwa-roster-test--with-engines
      (niwa-preset-apply preset)
      (niwa-plan-mode-enter session)
      (niwa-skills-test--write-skill
       (file-name-concat root ".niwa/skills") "limited"
       "name: limited\ndescription: Inspect only\nbridge-tools: [imenu]" "Outline $ARGUMENTS here")
      (niwa-skills-install session buffer)
      (should (niwa-session-get-skill session "limited"))
      (should (equal (niwa-skill-bridge-tools (niwa-session-get-skill session "limited")) '("imenu")))
      (pcase-let ((`(,names ,input ,result ,_)
                   (niwa-roster-test--turn "$limited this file"
                                          '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")))))
        (should (string-search "Outline this file here" input))
        (should-not (member "eval" names))
        (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool eval") result))
        (when (eq preset 'niwa-bash) (should-not (string-search "tools://" result)))
        (pcase preset
          ('niwa-bash (should (equal names '("bash"))))
          ('niwa-lean (should (equal (sort names #'string<) '("apply-patch" "bash" "read"))))
          (_ (should (member "skill" names))
             (should (member "imenu" names))
             (should-not (member "agent-start" names))))))))

(defun niwa-roster-test--closed (root session buffer)
  "Install a hook and bridge restriction in ROOT for SESSION and BUFFER."
  (niwa-skills-test--write-skill
   (file-name-concat root ".niwa/skills") "closed"
   "name: closed\ndescription: No bridge\nbridge-tools: []
hooks:
  PreToolUse:
    - matcher: eval
      hooks:
        - type: elisp
          function: niwa-roster-test--observe" "Inspect $ARGUMENTS here")
  (niwa-skills-install session buffer))

(niwa-deftest niwa-presets-roster-admission (:quiet t)
  (niwa-roster-test--with-engines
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
                      "Check current work." '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")))))
          (should-not events)
          (should-not (string-search "Inspect first here" input))
          (should (string-search (if replacement "read is not available" "tools://execution-io") result))
          (should-not (niwa-session-invoked-skills session))))))
  (replace) nil t)

(niwa-deftest niwa-presets-roster-preparation (:quiet t)
  (niwa-roster-test--with-engines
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
    (let ((calls '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")"))))
      (should (string-search "tools://execution-io" (nth 2 (niwa-roster-test--turn "Check current work." calls))))
      (let ((niwa-hooks-require-project-trust nil) events)
        (cl-letf (((symbol-function 'niwa-roster-test--observe)
                   (lambda (event) (push (plist-get event :tool-name) events) nil)))
          (pcase-let ((`(,names ,input ,result ,_)
                       (niwa-roster-test--turn "$closed again" calls)))
            (should (string-search "Inspect again here" input))
            (should (equal events '("eval")))
            (pcase-let ((`(,record) (niwa-session-invoked-skills session)))
              (should (eq 'user (niwa-skill-invocation-record-origin record)))
              (should (equal (file-name-concat root ".niwa/skills/closed/SKILL.md")
                             (niwa-skill-invocation-record-source-path record)))
              (should (string-search "Inspect again here" (niwa-skill-invocation-record-prepared-body record))))
            (should-not (member "skill" names))
            (should (string-search "read is not available" result))
            (should-not (string-search "read tools://" result))))))))

(defun niwa-roster-test--narrow ()
  "Register a fixture that narrows the active bridge between calls."
  (niwa-define-tool
   :name "Narrow" :description "Activate an internal skill restriction."
   :args ((label string :required "Label")) :read-only-p t
   :handler (lambda (args)
              (let ((jobs (equal (plist-get args :label) "jobs")))
                (niwa-skills-activate-context 'internal :bridge-tools (when jobs '("inspect:executions")))
                (list :result (if jobs "Jobs only" "Closed"))))))

(niwa-deftest niwa-presets-roster-narrow (:quiet t)
  (niwa-roster-test--with-engines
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
                  '(("skill" :name "closed" :arguments "demo.el")
                    ("imenu" :file_path "demo.el") ("read" :file_path "niwa://") ("Narrow" :label "close")
                    ("imenu" :file_path "demo.el") ("read" :file_path "demo.el")
                    ("read" :file_path "niwa://") ("read" :file_path "tools://")))))
      (should (member "imenu" names))
      (should (string-search "Inspect demo.el now" result))
      (should (string-search "defun local-proof" result))
      (should (string-search "demo.el:1: local-proof" result))
      (should (= 2 (length (split-string result "niwa://quotas/"))))
      (should (string-search (if (eq engine 'acp) "imenu is no longer available"
                               "Unknown tool imenu. read tools://") result))
      (should-not (string-search "tools://imenu" result)))))

(defun niwa-roster-test--actions (schemas name actions &rest addresses)
  "Check served SCHEMAS for NAME's ACTIONS and inspection ADDRESSES."
  (let* ((schema (cl-find name schemas :key (lambda (item) (plist-get item :name)) :test #'equal))
         ;; gptel uses uninterned property keys before serialization.
         (params (or (plist-get schema :parameters) (plist-get schema :inputSchema)))
         (props (json-parse-string (gptel--json-encode (plist-get params :properties)) :object-type 'plist)))
    (should (seq-contains-p (plist-get params :required) "action"))
    (should (equal actions (plist-get (plist-get props :action) :enum)))
    (dolist (address addresses)
      (should (string-search address (plist-get schema :description))))))

(niwa-deftest niwa-presets-roster-implement (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-implement)
    (pcase-let ((`(,names ,input ,result ,schemas)
                 (niwa-roster-test--turn
                  "Outline this session's work."
                  '(("read" :file_path "tools://")
                    ("eval" :expression "(niwa-call-tool \"TaskList\")")
                    ("read" :file_path "sessions://current/tasks/")
                    ("read" :file_path "sessions://current/goal")
                    ("schedule" :action "list")
                    ("read" :file_path "sessions://current/schedules/")))))
      (should (equal (sort names #'string<)
                     '("apply-patch" "bash" "eval" "execution-io" "glob" "grep" "monitor" "notify"
                       "read" "schedule" "skill")))
      (should (string-search "tools://agent-start agent-start [live eval" result))
      (should (string-search "TaskList is not available" result))
      (niwa-roster-test--actions schemas "schedule" ["create" "change" "cancel"]
                                 "sessions://current/schedules/" "workspace://schedules/")
      (should (string-search "schedule input is invalid" result))
      (should (string-search "Live wake-ups observed" result))
      (dolist (name niwa-roster-test--inspections)
        (should-not (string-search (concat "tools://" name) result))
        (should-not (string-search name (format "%s %s" input schemas))))
      (should (= 3 (length (split-string result "live observed")))))))

(niwa-deftest niwa-presets-roster-contracts (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-implement)
    (pcase-let ((`(,_ ,_ ,_ ,_ (,mail ,wait ,stdin ,stop ,write ,tasks))
                 (niwa-roster-test--turn
                  "Check coordination and record the next task."
                  '(("read" :file_path "tools://send-message") ("read" :file_path "tools://wait-for-mail")
                    ("read" :file_path "tools://execution-io") ("read" :file_path "tools://execution-stop")
                    ("eval" :expression "(niwa-call-tool \"task-write\" :tasks [(:subject \"Check receipts\")])")
                    ("read" :file_path "sessions://current/tasks/")))))
      (should (string-match-p "sessions://[^[:alnum:]]" mail))
      (should (string-search "sessions://current/agents/" wait))
      (dolist (contract (list stdin stop))
        (should (string-search "sessions://current/executions/" contract)))
      (dolist (contract (list mail wait stdin stop))
        (should-not (string-match-p "ListAgents\\|ListExecutions" contract)))
      (should (string-search "Check receipts" write))
      (should (string-search "Check receipts" tasks)))))

(niwa-deftest niwa-presets-roster-pair (:quiet t)
  (niwa-roster-test--with-engines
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
                      '(("read" :file_path "tools://agent-start") ("skill" :name "pair")
                        ("eval" :expression "(niwa-call-tool \"skill\" :name \"pair\")")))))
          (should (equal questions '("Partner effort: " "Partner model: ")))
          (dolist (marker '("Partner selection" "Claude Code:sonnet" ":effort high" "review count.py"))
            (should (string-search marker input)))
          (should (string-search "agent-start [live eval" result))
          (should (string-search "already attached" result))
          (should (string-search "skill is not available" result)))))))

(niwa-deftest niwa-presets-roster-unattended (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-implement)
    (niwa-skills-install session buffer)
    (let (questions)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt &rest _) (push prompt questions) (user-error "Unattended selector attempted"))))
        (pcase-let ((`(,_ ,input ,result ,_)
                     (niwa-roster-test--turn "$pair review count.py with a partner."
                                            '(("read" :file_path "tools://") ("skill" :name "pair")) nil t)))
          (should (string-search "$pair review" input))
          (should-not (string-search "Partner selection" input))
          (should-not (string-search "tools://ask" result))
          (should (string-search "not model-invocable" result))
          (should-not questions))))))

(niwa-deftest niwa-presets-roster-recover (:quiet t)
  (dolist (preset '(niwa-lean niwa-bash niwa-implement))
    (niwa-roster-test--with-engines
      (niwa-preset-apply preset)
      (let* ((bash (eq preset 'niwa-bash))
             (calls `(("ListExecutions")
                      ,(if bash '("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://execution-io\")")
                         '("read" :file_path "tools://execution-io"))
                      ,(if (eq preset 'niwa-implement) '("execution-io" :execution_id "absent")
                         '("eval" :expression "(niwa-call-tool \"execution-io\" :execution_id \"absent\")"))
                      ("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/\")"))))
        (dolist (compact '(nil t))
          (pcase-let ((`(,names ,input ,result ,_)
                       (niwa-roster-test--turn "Check my running commands." calls compact)))
            (should-not (member "ListExecutions" names))
            (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool ListExecutions") result))
            (when compact
              (if (eq engine 'acp) (should (string-search "compactContext" result))
                (should (string-search "Initial inspection complete." input))))
            (should (string-search "execution-io [" result))
            (should (string-search "No yielded execution with that id" result))
            (should (string-search "No yielded executions." result))))))))

(niwa-deftest niwa-presets-roster-roles (:quiet t)
  (dolist (role '("worker" "explorer"))
    (niwa-roster-test--with-engines
      (niwa-preset-apply 'niwa-implement)
      (niwa-skills-install session buffer)
      (pcase-let ((`(,names ,input ,result ,_)
                   (niwa-roster-test--turn
                    "$pair review local code."
                    '(("read" :file_path "tools://") ("skill" :name "pair")
                      ("eval" :expression "(niwa-call-tool \"skill\" :name \"pair\")")
                      ("read" :file_path "workspace://inbox/")) nil (niwa-agent-get role))))
        (should (string-search "$pair review local code." input))
        (should-not (string-search "Partner selection" input))
        (should (member "skill" names))
        (should (string-search "not model-invocable" result))
        (should-not (member "ToolSearch" names))
        (should-not (string-search "tools://inbox" result))
        (if (equal role "worker")
            (progn (should (string-search "skill is not available" result))
                   (should (string-search "tools://imenu imenu [live eval" result)))
          (should-not (member "eval" names))
          (should (string-search "tools://imenu imenu [Native" result)))))))

(niwa-deftest niwa-presets-roster-inheritance (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-implement)
    (let ((result (nth 2 (niwa-roster-test--turn
                          "Check the task list." '(("read" :file_path "sessions://current/tasks/"))
                          nil (niwa-agent-default)))))
      (should (string-search "live observed" result)))))

(niwa-deftest niwa-presets-roster-status-bridge (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-bash)
    (niwa-skills-test--write-skill
     (file-name-concat root ".niwa/skills") "jobs"
     "name: jobs\ndescription: Check status\nbridge-tools: [inspect:executions]" "Status only: $ARGUMENTS")
    (niwa-skills-install session buffer)
    (should (equal (niwa-skill-bridge-tools (niwa-session-get-skill session "jobs")) '("inspect:executions")))
    (pcase-let ((`(,names ,input ,result ,schemas)
                 (niwa-roster-test--turn
                  "$jobs now"
                  '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/\")")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")
                    ("eval" :expression "(niwa-call-tool \"execution-io\" :execution_id \"absent\")")))))
      (should (equal names '("bash" "eval")))
      (should (string-search "Status only: now" input))
      (should (string-search "No yielded executions." result))
      (should (string-search "execution-io is not available" result))
      (should (string-search "Outside this inspection" result))
      (should (string-search "sessions://current/executions/" (plist-get (elt schemas 1) :description)))
      (should-not (string-search "Read `tools://` for current contracts" input))
      (should-not (string-search "Retained:" result)))))

(niwa-deftest niwa-presets-roster-status-only (:quiet t)
  ;; A retained status-only observer cannot silently acquire a general reader.
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-implement)
    (let* ((role (niwa-agent--create :name "observer" :description "Report command status"
                                     :frozen-p t :system-prompt "You are a read-only observer."
                                     :tools '((:inspect executions))))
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
            (pcase-let ((`(,names ,input ,result ,schemas ,replies)
                         (niwa-roster-test--turn
                          "Check my running commands."
                          '(("ListExecutions") ("read" :file_path "sessions://current/executions/")
                            ("read" :file_path "sessions://current/executions/output/")
                            ("read" :file_path "tools://") ("read" :file_path "file.txt"))
                          nil role (lambda () (should (stringp id)) id))))
              (should (string-search "Check my running commands." input))
              (should (equal names '("read")))
              (should (string-search id result))
              (should (string-search id (nth 1 replies)))
              (should-not (string-search "private-marker" result))
              (should (string-search "sessions://current/executions/" (plist-get (elt schemas 0) :description)))
              (should-not (string-search "relative path" (format "%S" schemas)))
              (should-not (string-match-p "Retained:\\|output_path=\\|read tools://" result))
              (should (= 3 (1- (length (split-string result "Outside this inspection")))))
              (if (eq engine 'gptel)
                  (should (string-search "Unknown tool ListExecutions" result))
                (should (= 1 (1- (length (split-string result "lacks its admitted tool"))))))))
        (when id (test-niwa-execution--stop-all session origin (list id)))))))

(niwa-deftest niwa-presets-roster-evidence (:quiet t)
  (niwa-roster-test--with-engines
    (unless ,native
      (setq-local niwa-preset-extra-tool-specs
                  '((niwa-lean (:discoverable (:inspect tasks)) (:discoverable (:inspect goal))
                               (:discoverable (:inspect quotas)) (:discoverable (:inspect inbox))))))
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
          (reads '(("read" :file_path "sessions://current/tasks/") ("read" :file_path "sessions://current/goal")
                   ("read" :file_path "niwa://quotas/") ("read" :file_path "workspace://inbox/route/events/note%3A1")))
          (fetches 0))
      (when ,native
        (dolist (spec '((:inspect tasks) (:inspect goal) (:inspect quotas) (:inspect inbox)))
          (niwa-preset-add-session-tool spec)))
      (cl-letf (((symbol-function 'niwa-subscription-usage-provider-backends)
                 (lambda () (list (cons gptel-backend t))))
                ((symbol-function 'niwa-subscription-usage-provider-readings)
                 (lambda (_ callback) (cl-incf fetches) (funcall callback '((:quota "Quota proof")) nil) #'ignore)))
        (dolist (batch (list calls reads))
          (pcase-let ((`(,names ,input ,result ,_)
                       (niwa-roster-test--turn (if ,native "$closed progress" "Check progress.") batch)))
            (when ,native (should (string-search "Inspect progress here" input)))
            (should (member "read" names))
            (should-not (member "eval" names))
            (should-not (member "ToolSearch" names))
            (dolist (call calls) (should-not (member (car call) names)))
            (let ((proofs '("Task proof" "Goal proof" "Quota proof" "Stored proof"))
                  (allowed (and ,native (eq batch reads))))
              (should (= fetches (if allowed 1 0)))
              (should (equal (and allowed proofs)
                             (seq-filter (lambda (proof) (string-search proof result)) proofs)))))))))
  (native) t nil)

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
  (dolist (bridge '("" "inspect:executions" "read"))
    (niwa-roster-test--with-engines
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
      (pcase-let* ((ordinary (equal bridge "read")) (jobs (equal bridge "inspect:executions"))
                   (attempt (if ordinary "(niwa-call-tool \"read\" :file_path \"demo.txt\")"
                              "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/\")"))
                   (`(,names ,input ,result ,schemas)
                    (niwa-roster-test--turn
                     "$check receipt"
                     `(("read" :file_path "sessions://current/executions/")
                       ,(if ordinary '("read" :file_path "demo.txt")
                          '("eval" :expression "(condition-case nil (niwa-call-tool \"read\" :file_path \"workspace://inbox/route/events/note%3A1\") (niwa-tool-error \"Receipt denied\"))"))
                       ,@(when ordinary '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"workspace://inbox/route/events/note%3A1\")")))
                       ("eval" :expression ,attempt)
                       ("Narrow" :label "close") ("eval" :expression ,attempt)
                       ("read" :file_path "workspace://inbox/route/events/note%3A1")))))
        (should (string-search "Inspect: receipt" input))
        (should (member "eval" names))
        (should (member "read" names))
        (pcase-let ((`(,before ,after) (split-string result "Closed")))
          (should (string-search "Stored proof" after))
          (should-not (string-search "Stored Inbox (revision" after))
          (if ordinary
              (progn (should (string-search "Ordinary proof" before))
                     (should (string-search "Stored Inbox (revision" before)))
            (should-not (string-search "Stored proof" before))
            (should (string-search "Receipt denied" before)))
          (should (string-search "read is not available" after)))
        (should (eq jobs (and (string-search "No yielded executions" result) t)))
        (should (string-search "Outside this inspection (sessions://current/executions/)" result))
        (when ordinary (should (= 2 (1- (length (split-string result "Outside this inspection"))))))
        (when jobs
          (should (string-search "sessions://current/executions/"
                                 (plist-get (seq-find (lambda (item) (equal (plist-get item :name) "eval")) schemas)
                                            :description))))))))

(niwa-deftest niwa-presets-roster-fallback (:quiet t)
  (dolist (inbox '(nil t))
    (niwa-roster-test--with-engines
      (niwa-roster-test--narrow)
      (setq-local niwa-preset-extra-tool-specs '((niwa-bash (:tool "Narrow"))))
      (niwa-preset-apply 'niwa-bash)
      (when inbox (niwa-roster-test--restore-inbox workspace session buffer))
      (with-temp-file (file-name-concat root "demo.txt") (insert "Ordinary proof"))
      (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "check"
                                    "name: check\ndescription: Check jobs\nbridge-tools: [read, inspect:executions]" "Inspect now")
      (niwa-skills-install session buffer)
      (pcase-let* ((file '("eval" :expression "(niwa-call-tool \"read\" :file_path \"demo.txt\")"))
                   (status '("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/\")"))
                   (`(,names ,input ,result ,_)
                    (niwa-roster-test--turn
                     "$check" `(,file ("Narrow" :label "jobs") ,status
                               ("eval" :expression "(mapcar (lambda (path)
  (condition-case err (niwa-call-tool \"read\" :file_path path)
    (niwa-tool-error (concat path \" denied: \" (cadr err)))))
  '(\"demo.txt\" \"sessions://current/executions/output/\" \"workspace://inbox/route/events/note%3A1\"))")
                               ("Narrow" :label "close") ,status)))
                   (`(,before ,jobs ,after) (split-string result "Jobs only\\|Closed")))
        (should (string-search "Inspect now" input))
        (should (eq inbox (and (member "read" names) t)))
        (should (string-search "Ordinary proof" before))
        (should (string-search "No yielded executions." jobs))
        (should-not (string-match-p "Ordinary proof\\|Stored proof" jobs))
        (dolist (path '("demo.txt" "sessions://current/executions/output/" "workspace://inbox/route/events/note%3A1"))
          (should (string-search (concat path " denied: Error: Outside this inspection") jobs)))
        (should (string-search "read is not available" after))))))

(niwa-deftest niwa-presets-roster-stored-only (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-bash)
    (niwa-plan-mode-enter session)
    (niwa-roster-test--restore-inbox workspace session buffer)
    (pcase-let ((`(,names ,_ ,result ,schemas)
                 (niwa-roster-test--turn
                  "Check my receipt."
                  '(("InboxLookup" :connection "route" :event_id "note:1")
                    ("read" :file_path "workspace://inbox/route/events/note%3A1")
                    ("read" :file_path "workspace://inbox/route/threads/issue%3A2")
                    ("read" :file_path "workspace://inbox/route/events/note%3A1/body")
                    ("read" :file_path "workspace://inbox/route/events/note%3A2")
                    ("read" :file_path "workspace://inbox/") ("read" :file_path "sessions://current/executions/")))))
      (should-not (member "eval" names))
      (should (member "read" names))
      (should-not (member "InboxLookup" names))
      (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool InboxLookup") result))
      (should (= 2 (1- (length (split-string result "Stored proof")))))
      (should-not (string-search "Other proof" result))
      (should (string-search "workspace://inbox/" (format "%S" schemas)))
      (should (string-search "View unavailable" result))
      (should (= 2 (1- (length (split-string result "Outside this inspection"))))))))

(niwa-deftest niwa-presets-roster-inbox-views (:quiet t)
  (dolist (declared '(t nil))
    (niwa-roster-test--with-engines
      (niwa-recording-test--with-processes
        (niwa-preset-apply 'niwa-bash)
        (niwa-plan-mode-enter session)
        (niwa-session-control-transfer-register-root-buffer session buffer)
        (let* ((views [(:name "message" :target "event_id" :kinds ["comment"])
                       (:name "diff" :target "thread_id" :thread_prefix "mr:")])
               (config `(:capabilities (:can_fetch t :can_review t ,@(when declared (list :inbox_views views)))
                         :answers (:note:1 "Body proof" :mr:2 "Review proof")))
               (instance (niwa-recording-test--start workspace "route" (json-parse-string (json-serialize config))))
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
          (pcase-let ((`(,names ,_ ,result ,schemas)
                       (niwa-roster-test--turn
                        "Check stored receipts."
                        '(("read" :file_path "workspace://inbox/route/events/note%3A1")
                          ("read" :file_path "workspace://inbox/route/threads/mr%3A2")
                          ("read" :file_path "workspace://inbox/route/events/note%3A2/message")
                          ("read" :file_path "workspace://inbox/route/threads/mr%3A3/diff")
                          ("read" :file_path "workspace://inbox/route/events/note%3A1/diff")
                          ("read" :file_path "workspace://inbox/") ("read" :file_path "file.txt")))))
            (should (member "read" names))
            (should (string-search "advertised views" (format "%S" schemas)))
            (should (string-search "My receipt" result))
            (should-not (string-search "Peer receipt" result))
            (should (= 2 (1- (length (split-string result "Outside this inspection")))))
            (should (equal '("configure") (mapcar (lambda (row) (plist-get row :type))
                                                 (niwa-recording-test--input instance))))
            (should (eq declared (and (string-search (concat event "  event_id:") result) t)))
            (should (eq declared (and (string-search (concat review "  thread_id:") result) t))))
          (pcase-let ((`(,names ,_ ,result ,_ ,replies)
                       (niwa-roster-test--turn
                        "Get the current content."
                        `(("read" :file_path ,event) ("read" :file_path ,review)))))
            (should (member "read" names))
            (should-not (member "InboxLookup" names))
            (should-not (member "eval" names))
            (should (= 2 (length replies)))
            (if declared
                (progn (should (string-search "Body proof" (car replies)))
                       (should (string-search "Review proof" (cadr replies))))
              (should-not (string-match-p "Body proof\\|Review proof" result))
              (dolist (reply replies) (should (string-search "View unavailable" reply))))
            (should (equal (and declared '(("note:1" nil) (nil "mr:2")))
                           (cl-loop for row in (niwa-recording-test--input instance)
                                    when (equal "fetch" (plist-get row :type))
                                    collect (list (plist-get row :event_id) (plist-get row :thread_id)))))))))))

(niwa-deftest niwa-presets-roster-inspection (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-coordination--with-store
     workspace (lambda (store) (niwa-coordination--write
                                workspace (plist-put store :chat-id (niwa-session-session-id session)))))
    (niwa-workspace-inbox--tx
     workspace "route" "issue:2" nil
     (lambda (thread)
       (plist-put thread :events '((:event-id "note:1" :epoch 1 :phase claimed :title "Stored proof")))))
    (niwa-preset-apply 'niwa-implement)
    (niwa-skills-install session buffer)
    (pcase-let ((`(,names ,_ ,result ,schemas ,replies)
                 (niwa-roster-test--turn
                  "Find my assignments."
                  '(("delegate" :action "status") ("eval" :expression "(niwa-call-tool \"delegate\" :action \"threads\")")
                    ("read" :file_path "workspace://requests/")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"workspace://inbox/route/threads/\")")
                    ("inbox" :action "review" :thread "workspace://inbox/route/threads/issue%3A2")
                    ("skill" :name "pair") ("eval" :expression "(niwa-call-tool \"skill\" :name \"pair\")")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"workspace://inbox/route/events/note%3A1\")")))))
      (should (member "delegate" names))
      (niwa-roster-test--actions schemas "delegate" ["start" "report"]
                                 "workspace://requests/" "workspace://inbox/")
      (should (member "inbox" names))
      (should-not (member "outbox" names))
      (dolist (name '("delegate" "inbox"))
        (let* ((schema (cl-find name schemas :key (lambda (item) (plist-get item :name)) :test #'equal))
               (params (or (plist-get schema :parameters) (plist-get schema :inputSchema)))
               (props (json-parse-string (gptel--json-encode (plist-get params :properties)) :object-type 'plist)))
          (should (string-search "workspace://inbox/CONNECTION/threads/ID" (plist-get schema :description)))
          (should (plist-get props :thread))
          (should-not (plist-get props :thread_id))
          (should (eq (equal name "delegate") (and (plist-get props :connection) t)))))
      (should (string-search "Unsupported Inbox action" result))
      (should (string-search "not model-invocable" result))
      (should (string-search "skill is not available" result))
      (should (string-search "Stored proof" result))
      (should (string-search "delegate input is invalid" (nth 0 replies)))
      (should (string-search "delegate input is invalid" (nth 1 replies)))
      (should (string-search "Saved private requests observed" (nth 2 replies)))
      (should (string-search "workspace://inbox/route/threads/issue%3A2" (nth 3 replies)))
      (should (string-search "Stored proof" (car (last replies)))))
    (niwa-plan-mode-enter session)
    (dolist (mode '(promoted absent explicit))
      (when (eq mode 'absent)
        (setq-local niwa-preset-extra-tool-specs
                    '((niwa-lean (:discoverable (:inspect quotas)))))
        (niwa-preset-apply 'niwa-lean))
      (when (eq mode 'explicit)
        (niwa-session-control-transfer-register-root-buffer session buffer)
        (should (niwa-workspace-inbox--tx
                 workspace "route" "issue:2" 1
                 (lambda (thread) (plist-put thread :owner (list :session (niwa-session-session-id session))))))
        (niwa-workspace-inbox-restore-session-tools session)
        (niwa-preset-add-session-tool '(:inspect quotas))
        (niwa-preset-add-session-tool '(:tool "skill")))
      (pcase-let ((`(,names ,_ ,result ,_)
                   (niwa-roster-test--turn
                    "Which records can I inspect?"
                    '(("read" :file_path "niwa://") ("read" :file_path "workspace://inbox/route/events/note%3A1")
                      ("read" :file_path "tools://")))))
        (should-not (member "eval" names))
        (let ((allowed (not (eq mode 'absent))))
          (should (eq allowed (and (string-search "Stored proof" result) t)))
          (should (eq allowed (and (string-search "niwa://quotas/" result) t)))
          (should (eq allowed (and (member "skill" names) t)))
          (should-not (member "InboxLookup" names)))))))

(provide 'test-niwa-presets-roster)
;;; test-niwa-presets-roster.el ends here
