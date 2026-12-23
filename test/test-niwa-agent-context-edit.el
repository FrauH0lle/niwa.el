;;; test-niwa-agent-context-edit.el --- Retained gptel context tests -*- lexical-binding: t -*-

;;; Commentary:

;; A retained turn owns its invocation, not the shared session's request.

;;; Code:

(require 'niwa-compact-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-compact-test-support"))
(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'gptel)
(require 'gptel-anthropic)
(require 'gptel-openai)
(require 'gptel-org)
(require 'gptel-openai-responses)
(require 'niwa-claude-code-fork)
(require 'niwa-agent-conversation)
(require 'niwa-agent-control)
(require 'niwa-agent-exec)
(require 'niwa-agent-persistence)
(require 'niwa-agent-runtime)
(require 'niwa-auth)
(require 'niwa-compact)
(require 'niwa-compact-estimation)
(require 'niwa-compact-target)
(require 'niwa-execution)
(require 'niwa-gptel-retry)
(require 'niwa-history)
(require 'niwa-journal-test-support
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-journal-test-support"))
(require 'niwa-models)
(require 'niwa-reminders)
(require 'niwa-session-codec)
(require 'niwa-session-control-transfer)
(require 'niwa-session-persistence)
(require 'niwa-session-publication)
(require 'niwa-side-conversation)
(require 'niwa-tool-registry)
(require 'niwa-transcript-restore)
(require 'niwa-view)
(require 'niwa-workspace)

(defun niwa-agent-context-test--parse (&optional fsm)
  "Serialize this buffer through the gptel prompt-copy boundary for FSM."
  (let ((backend gptel-backend)
        (prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer (point-max))))
    (unwind-protect
        (gptel--request-data
         backend
         (with-current-buffer prompt
           (when fsm (plist-put (gptel-fsm-info fsm) :data prompt))
           (goto-char (point-max))
           (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend)))
      (kill-buffer prompt))))

(defun niwa-agent-context-test--start (path &optional snapshot followup backend)
  "Start BACKEND at PATH from SNAPSHOT or as a FOLLOWUP."
  (unless followup
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t gptel-backend (or backend (gptel--make-openai-responses))
                gptel-system-prompt "System instruction"
                gptel-model 'fixture gptel-cache nil gptel-org-ignore-elements '(property-drawer)
                niwa-compaction t
                niwa--session (niwa-session--create :touched-files (make-hash-table))))
  (let* ((inv (niwa-agent-invocation--create
               :agent (niwa-agent--create :name "fixture")
               :path path :buffer (current-buffer) :parent-session niwa--session
               :started-at (current-time) :transcript-status 'running
               :frozen-configuration
               (niwa-agent-configuration--create :context-editing-p t)))
         (tool (niwa-tool-gptel-tool (niwa-tool-ensure "eval")))
         (fsm (gptel-make-fsm :state 'WAIT)))
    (setq-local niwa--agent-invocation inv)
    (niwa-agent-runtime--insert-prompt inv (current-buffer) path "Task" snapshot followup)
    (setf (niwa-agent-invocation-transcript-relative-path inv) "agents/fixture.chat.org"
          (niwa-agent-invocation-runtime-fsm inv) fsm
          (gptel-fsm-info fsm)
          (list :buffer (current-buffer) :backend gptel-backend :model gptel-model
                :position (point-marker) :tools (list tool) :niwa-agent-invocation inv))
    (plist-put (gptel-fsm-info fsm) :data (niwa-agent-context-test--parse fsm))
    fsm))

(defun niwa-agent-context-test--batch (info id)
  "Record one completed fixture batch ID with its realized INFO."
  (let* ((data (plist-get info :data)) (key (niwa-history--message-key data))
         (messages
          (cond
           ((eq key :input)
            (vector (list :type "function_call" :call_id id :name "read" :arguments "{}")
                    (list :type "function_call_output" :call_id id :output id)))
           ((gptel-anthropic-p gptel-backend)
            `[( :role "assistant" :content [(:type "tool_use" :id ,id :name "read" :input ())])
              ( :role "user" :content [(:type "tool_result" :tool_use_id ,id :content ,id)])])
           (t `[( :role "assistant" :tool_calls [(:type "function" :id ,id
                                                  :function (:name "read" :arguments "{}"))])
                ( :role "tool" :tool_call_id ,id :content ,id)]))))
    (plist-put info :tool-use (list (list :id id)))
    (plist-put data key (vconcat (plist-get data key) messages))
    (goto-char (point-max))
    (insert (propertize (concat "\nresult-" id "\n") 'gptel 'response))
    (set-marker (plist-get info :position) (point))
    (niwa-history-record-tool-batch info)
    (goto-char (point-max))))

(defun niwa-agent-context-test--edit (fsm &optional existing)
  "Replace FSM's own batch, creating it first unless EXISTING, and add another."
  (let ((info (gptel-fsm-info fsm)))
    (unless existing
      (niwa-history-note-dispatch info)
      (niwa-agent-context-test--batch info "own"))
    (niwa-history-note-dispatch info)
    (let ((edit (niwa-working-context-evaluate
                 fsm nil niwa--agent-invocation
                 (lambda ()
                   (dolist (copy (list (niwa-context-buffer t) (niwa-context-buffer)))
                     (with-current-buffer copy
                       (should (string-search "Task" (buffer-string)))
                       (should (string-search "result-own" (buffer-string)))))
                   (with-current-buffer (niwa-context-buffer) (erase-buffer) (insert "own note"))
                   (list :status 'success :result "edited")))))
      (should (eq (plist-get (niwa-working-context-stage edit) :status) 'success)))
    (niwa-agent-context-test--batch info "tail")
    (should niwa-working-context--pending)))

(niwa-deftest niwa-working-context--owner/agent
  (:quiet t)
  ,test
  (test)
  :doc "a refreshed child prefix remains valid for a second edit"
  (with-temp-buffer
    (let* ((fsm (niwa-agent-context-test--start "/root/a"))
           (info (gptel-fsm-info fsm)))
      (dolist (body '("EARLIER" "CURRENT"))
        (plist-put info :niwa-state-prefix (current-time))
        (niwa-reminders-stage-entry fsm 'context-environment body)
        (niwa-reminders--handle-inject fsm)
        (niwa-history-note-dispatch info))
      (should-not (string-search "EARLIER" (prin1-to-string (plist-get info :data))))
      (should (string-search "CURRENT" (prin1-to-string (plist-get info :data))))
      (niwa-agent-context-test--edit fsm)
      (should (string-search "own note" (prin1-to-string (plist-get info :data))))))

  :doc "nested forks isolate edits, replay accepted own history after follow-up and cold restore"
  (let (snapshot)
    (dolist (path '("/root/a" "/root/a/b"))
      (with-temp-buffer
        (let* ((fsm (niwa-agent-context-test--start path snapshot))
               (info (gptel-fsm-info fsm)))
          (insert "* Agent Task: literal\n:PROPERTIES:\n:NIWA_AGENT_PATH: /root/a/b/c\n:END:\n")
          (niwa-reminders-stage-entry fsm 'context-active-goal "Parent-only goal")
          (niwa-reminders-stage-entry fsm 'context-meter
                                      "[harness] turn 8 | context 30 tokens | total in 30 (cached 0) out 3 | 1.0 min elapsed")
          (niwa-reminders--handle-inject fsm)
          (should (string-search "Parent-only goal" (prin1-to-string (plist-get info :data))))
          (niwa-history-note-dispatch info)
          (niwa-agent-context-test--batch info path)
          (let ((groups (niwa-selection-groups (point-min) (point-max))))
            (insert (niwa--format-hook-audit-record
                     (test-niwa-compact--receipt :groups groups :replace-first "parent note"))))
          (setq snapshot (niwa-compact-evidence-context-snapshot 'all)))))
    (with-temp-buffer
      (let* ((path "/root/a/b/c") (fsm (niwa-agent-context-test--start path snapshot))
             (info (gptel-fsm-info fsm)) (data (plist-get info :data))
             (parent (niwa-file-interaction--create :read-offset 42)))
        (puthash "parent" parent (niwa-session-touched-files niwa--session))
        (should-not (niwa-working-context-record))
        (should (= 2 (length (niwa-transcript-audit-buffer-spans 'inherited-note))))
        (should-not (string-search "Parent-only goal" (prin1-to-string data)))
        (should-not (string-search "[harness]" (prin1-to-string data)))
        (should-not (string-search "niwa-context-buffer" (prin1-to-string data)))
        (niwa-agent-context-test--edit fsm)
        (niwa-history-note-dispatch info)
        (setf (gptel-fsm-state fsm) 'TPRE)
        (niwa-working-context-settle fsm info)
        (should (equal 42 (niwa-file-interaction-read-offset parent)))
        (should (equal data (niwa-agent-context-test--parse)))
        (should (equal '("tail")
                       (niwa-working-context--result-ids (plist-get data :input))))
        (should (string-search "own note" (prin1-to-string data)))
        (should (string-search "result-own" (buffer-string)))
        (let* ((task (niwa-compact-evidence-agent-task-heading))
               (body (text-property-any task (point-max) 'gptel 'response))
               (target (list :invocation niwa--agent-invocation :body-start body
                             :history-prefix-regions (list (cons (point-min) task))))
               (evidence (plist-get (niwa-compact-evidence-select target (point-max) t) :content)))
          (should-not (string-search "result-/root/a/b" evidence))
          (should-not (string-search "parent note" evidence))
          (should-not (string-search "Task" evidence))
          (should (string-search "own note" evidence))
          (should (string-search "result-tail" evidence))
          (should-not (string-search "result-own" evidence)))
        (niwa-agent-context-test--start path nil t)
        (let ((live (niwa-agent-context-test--parse)))
          (should (string-search "own note" (prin1-to-string live)))
          (gptel--save-state)
          (let ((file (make-temp-file "agent-context-" nil ".org"))
                (entry (list :task-offset (- (niwa-compact-evidence-agent-task-heading)
                                             (niwa-session-artifacts-content-start (current-buffer))))))
            (unwind-protect
                (progn
                  (write-region (point-min) (point-max) file nil 'silent)
                  (with-temp-buffer
                    (niwa-agent-context-test--start path)
                    (erase-buffer)
                    (insert-file-contents file)
                    (niwa-transcript-restore-properties)
                    (should-not (niwa-working-context-enabled-p))
                    (niwa-agent-conversation--restore-task niwa--agent-invocation entry)
                    (should-not niwa-compact-estimation--usage-totals)
                    (should (equal live (niwa-agent-context-test--parse)))))
              (delete-file file)))))))
  :doc "a child can drop its own copy of an identical ancestor batch, even on follow-up"
  (dolist (backend (list (gptel--make-openai-responses) (gptel--make-openai) (gptel--make-anthropic)))
    (let ((snapshot
           (with-temp-buffer
             (let* ((fsm (niwa-agent-context-test--start "/root/a" nil nil backend))
                    (info (gptel-fsm-info fsm)))
               (niwa-history-note-dispatch info)
               (niwa-agent-context-test--batch info "own")
               (niwa-compact-evidence-context-snapshot 'all)))))
      (dolist (followup '(nil t))
        (with-temp-buffer
          (let ((fsm (niwa-agent-context-test--start "/root/a/b" snapshot nil backend)))
            (when followup
              (niwa-history-note-dispatch (gptel-fsm-info fsm))
              (niwa-agent-context-test--batch (gptel-fsm-info fsm) "own")
              (setq fsm (niwa-agent-context-test--start "/root/a/b" nil t)))
            (niwa-agent-context-test--edit fsm followup)
            (let* ((data (plist-get (gptel-fsm-info fsm) :data))
                   (key (niwa-history--message-key data)) (items (plist-get data key)))
              (should (equal '("tail") (niwa-working-context--result-ids items)))
              (should (equal data (niwa-agent-context-test--parse)))))))))
  :doc "a detached child carries its superseding selection through a native history fork"
  (with-temp-buffer
    (let* ((fsm (niwa-agent-context-test--start "/root/a")) (info (gptel-fsm-info fsm))
           (prior (niwa-claude-code-history-detached
                   nil 1 (niwa-claude-code-history-requirement niwa--session t '(:type working-context)))) fork)
      (setf (niwa-agent-invocation-parent-turn niwa--agent-invocation) 2
            (niwa-session-external-conversations niwa--session) (list (cons "/root/a" prior)))
      (niwa-agent-context-test--edit fsm)
      (niwa-history-note-dispatch info)
      (setf (gptel-fsm-state fsm) 'TPRE)
      (niwa-working-context-settle fsm info)
      (niwa-claude-code-fork-histories
       (niwa-session-external-conversations niwa--session)
       (lambda (histories failure _) (should-not failure) (setq fork (cdar histories))))
      (should (niwa-working-context-record))
      (should (niwa-claude-code-history-assemble niwa--session t nil fork (lambda (&rest _) t)))
      (should (equal (car (plist-get prior :boundaries)) (car (plist-get fork :boundaries))))
      ;; A new summary alone cannot make an earlier archive current.
      (goto-char (point-min))
      (search-forward ":END:\n")
      (let ((inhibit-read-only t))
        (delete-region (point) (point-max))
        (insert (niwa-session-artifacts-summary-block "Child summary")))
      (dolist (epoch '(1 2))
        (setf (niwa-session-publication niwa--session)
              (and (= epoch 2) '(:artifacts (("agents/fixture.compact-0001.chat.org")))))
        (if (= epoch 2)
            (should (niwa-claude-code-history-assemble niwa--session t nil fork (lambda (&rest _) t)))
          (should-error (niwa-claude-code-history-assemble niwa--session t nil fork #'ignore)
                        :type 'user-error)))))
  :doc "a stale edit blocks summary instead of reviving omitted evidence"
  (with-temp-buffer
    (let* ((fsm (niwa-agent-context-test--start "/root/a")) (info (gptel-fsm-info fsm))
           (niwa-compact-evidence-tail-turns 5) (niwa-compact-evidence-tail-budget 1.0))
      (niwa-agent-context-test--edit fsm)
      (niwa-history-note-dispatch info)
      (setf (gptel-fsm-state fsm) 'TPRE)
      (niwa-working-context-settle fsm info)
      (niwa-agent-context-test--start "/root/a" nil t)
      (let* ((body (text-property-any (point-min) (point-max) 'gptel 'response))
             (target (list :invocation niwa--agent-invocation :body-start body))
             (ordinary (niwa-compact-evidence-tail-start (point-max) nil body))
             (valid (niwa-compact-evidence-select target (point-max) nil)))
        (should (< ordinary (plist-get valid :tail-start)))
        (should (string-search "own note" (plist-get valid :content)))
        (goto-char body)
        (search-forward "result-own")
        (replace-match "result-new")
        (should-error (niwa-compact-evidence-select target (point-max) nil) :type 'user-error))))
  :doc "terminal publication precedes DONE; abort, error and tool-limit stop discard unaccepted edits"
  (dolist (status '(completed aborted error limit))
    (with-temp-buffer
      (let* ((fsm (niwa-agent-context-test--start "/root/a")) (info (gptel-fsm-info fsm)))
        (niwa-agent-context-test--edit fsm)
        (unless (eq status 'limit) (niwa-history-note-dispatch info))
        (if (eq status 'limit)
            (progn (setf (gptel-fsm-state fsm) 'DONE) (niwa-working-context-settle fsm info))
          (let (saved)
            (cl-letf (((symbol-function 'niwa-agent-runtime--finalize-step)
                       (lambda (_inv label _function)
                         (when (eq label 'transcript-save)
                           (setq saved (niwa-transcript-audit-buffer-spans 'working-context)))))
                      ((symbol-function 'niwa-execution-stop-owner) #'ignore))
              (niwa-agent-runtime--finalize niwa--agent-invocation status))
            (should (= (length saved) (if (eq status 'completed) 1 0)))))
        (should-not niwa-working-context--pending)
        (should (eq (eq status 'completed) (and (niwa-working-context-record) t)))))))

(niwa-deftest niwa-working-context-enabled-p/agent ()
  ,test
  (test)
  :doc "meter is local, follows completed calls, and does not advance the root reminder"
  (with-temp-buffer
    (let* ((fsm (niwa-agent-context-test--start "/root/a")) (info (gptel-fsm-info fsm))
           (meter (niwa-reminders-make-context-meter)) (data (plist-get info :data))
           (niwa-model-context-limit 272000) (niwa-model-reserve-tokens 20000) (gptel-max-tokens nil))
      (setf (niwa-session-reminders niwa--session) (list meter))
      (niwa-reminders--handle-inject fsm)
      (should-not (string-search "[harness]" (prin1-to-string data)))
      (niwa-history-note-dispatch info)
      (setf (gptel-fsm-state fsm) 'TPRE)
      (plist-put info :tokens (list :input 123 :cached 4 :output 5))
      (niwa-compact-estimation-record-token-baseline fsm)
      (niwa-compact-estimation-record-token-baseline fsm)
      (niwa-agent-context-test--batch info "one")
      (setf (gptel-fsm-state fsm) 'WAIT)
      (niwa-reminders--handle-inject fsm)
      (niwa-reminders--handle-inject fsm)
      (let* ((items (plist-get data :input)) (n (length items)))
        (should (equal "one" (plist-get (aref items (- n 2)) :call_id)))
        (should (equal "developer" (plist-get (aref items (1- n)) :role)))
        (should (string-search "[harness] turn 1 | context 127 / 252,000 tokens (3% cached)" (prin1-to-string items))))
      (should-not (niwa-reminder-last-fired meter))))
  :doc "release before or after DONE counts the final sample once for an idle follow-up"
  (dolist (early '(nil t))
    (with-temp-buffer
      (let* ((fsm (niwa-agent-context-test--start "/root/a"))
             (info (gptel-fsm-info fsm)) (inv niwa--agent-invocation))
        (setq-local gptel--fsm-last (gptel-make-fsm :info (list :data 'other)))
        (niwa-history-note-dispatch info)
        (plist-put info :tokens (list :input 123 :cached 4 :output 5))
        (unless early
          (setf (gptel-fsm-state fsm) 'DONE)
          (niwa-compact-estimation-record-token-baseline fsm))
        (setf (niwa-agent-invocation-transcript-status inv) 'completed
              (niwa-agent-invocation-runtime-settled-p inv) t)
        (plist-put info :niwa-edit (list :sources '(pending)))
        (niwa-agent-runtime-release-turn inv)
        (should (eq (plist-get (gptel-fsm-info gptel--fsm-last) :data) 'other))
        (should-not (plist-get info :data))
        (should-not (plist-get info :niwa-edit))
        (setf (gptel-fsm-state fsm) 'DONE)
        (niwa-compact-estimation-record-token-baseline fsm)
        (let ((next (niwa-agent-context-test--start "/root/a" nil t)))
          (niwa-reminders--handle-inject next)
          (should (string-search "[harness] turn 1 | context 127"
                                 (prin1-to-string (plist-get (gptel-fsm-info next) :data))))))))
  :doc "failed, cancelled, fenced and tool-limit responses do not advance the meter"
  (dolist (state '(ERRS ABRT fenced limit))
    (with-temp-buffer
      (let* ((fsm (niwa-agent-context-test--start "/root/a")) (info (gptel-fsm-info fsm)))
        (niwa-history-note-dispatch info)
        (unless (eq state 'ABRT) (plist-put info :tokens (list :input 22 :output 10)))
        (pcase state
          ('fenced (setf (niwa-agent-invocation-ownership-epoch niwa--agent-invocation) 1
                         (niwa-session-ownership-epoch niwa--session) 2))
          ('limit (niwa-agent-context-test--batch info "last")))
        (setf (gptel-fsm-state fsm) (if (memq state '(fenced limit)) 'DONE state))
        (niwa-compact-estimation-record-token-baseline fsm)
        (should-not niwa-compact-estimation--usage-totals))))
  :doc "a late completion cannot replace a newer invocation's reading or release its payload"
  (with-temp-buffer
    (let* ((old (niwa-agent-context-test--start "/root/a")) (inv niwa--agent-invocation)
           (next (niwa-agent-context-test--start "/root/a" nil t)))
      (setq-local gptel--fsm-last next)
      (dolist (fsm (list next old))
        (niwa-history-note-dispatch (gptel-fsm-info fsm))
        (plist-put (gptel-fsm-info fsm) :tokens (list :input (if (eq fsm old) 88 12) :output 2))
        (setf (gptel-fsm-state fsm) 'DONE)
        (niwa-compact-estimation-record-token-baseline fsm))
      (niwa-agent-runtime-release-turn inv)
      (should (equal 12 (plist-get niwa-compact-estimation--known-token-baseline :input-tokens)))
      (should (equal 12 (plist-get niwa-compact-estimation--usage-totals :input)))
      (should (plist-get (gptel-fsm-info next) :data))))
  :doc "an agent keeps the strategy of its launch when the option changes later"
  (dolist (case '((nil . t) (t . t) (nil . legacy) (t . legacy)))
    (with-temp-buffer
      (let* ((fsm (niwa-agent-context-test--start "/root/a"))
             (info (gptel-fsm-info fsm)) (data (plist-get info :data))
             (frozen (car case))
             (niwa-model-context-limit 272000) (niwa-model-reserve-tokens 20000))
        (setf (niwa-agent-configuration-context-editing-p
               (niwa-agent-invocation-frozen-configuration niwa--agent-invocation))
              frozen)
        (setq-local niwa-compaction (cdr case))
        (setf (niwa-session-reminders niwa--session) (list (niwa-reminders-make-context-meter)))
        (niwa-history-note-dispatch info)
        (plist-put info :tokens (list :input 123 :cached 4 :output 5))
        (setf (gptel-fsm-state fsm) 'TPRE)
        (niwa-compact-estimation-record-token-baseline fsm)
        (niwa-agent-context-test--batch info "one")
        (setf (gptel-fsm-state fsm) 'WAIT)
        (niwa-reminders--handle-inject fsm)
        (should (eq frozen (and (niwa-working-context-enabled-p info) t)))
        (should (eq frozen (and (string-search "[harness]" (prin1-to-string data)) t))))))
  :doc "no editor or new meter for restricted, unsupported or superseded requests"
  (dolist (case '(tools foreign plan payload invocation legacy task))
    (with-temp-buffer
      (let* ((fsm (niwa-agent-context-test--start "/root/a")) (info (gptel-fsm-info fsm)))
        (pcase case
          ('tools (plist-put info :tools nil))
          ('foreign
           (let ((tool (gptel--copy-tool (car (plist-get info :tools)))))
             (setf (gptel-tool-function tool) #'ignore)
             (plist-put info :tools (list tool))))
          ('plan (setf (niwa-agent-invocation-plan-read-only niwa--agent-invocation) t))
          ('payload (plist-put info :data '(:contents [])))
          ('invocation (plist-put info :niwa-agent-invocation (niwa-agent-invocation--create)))
          ('legacy (setf (niwa-agent-configuration-context-editing-p
                          (niwa-agent-invocation-frozen-configuration niwa--agent-invocation))
                         nil))
          ('task
           (erase-buffer)
           (insert "Visible evidence.\n"
                   (niwa--format-hook-audit-record
                    '(:type injected-reminders :phase turn-start
                      :items ((:type working-context :body "UNOWNED-EDITOR")))))
           (let ((wire (prin1-to-string (niwa-agent-context-test--parse))))
             (should (string-search "Visible evidence" wire))
             (should-not (string-search "UNOWNED-EDITOR" wire)))))
        (should-not (niwa-working-context-enabled-p info))
        (niwa-compact-estimation--accumulate-usage info 'fixture 99)
        (should-not niwa-compact-estimation--usage-totals)))))

(niwa-deftest niwa--compact-handle-agent-wait/context-edit
  (:quiet t)
  ,test
  (test)
  :doc "initial gptel WAIT refuses oversize before send and reports to the agent callback"
  (with-temp-buffer
    (let* ((initial (niwa-agent-context-test--start "/root/a"))
           (inv niwa--agent-invocation)
           (gptel--known-backends nil)
           (backend (gptel-make-openai-responses "agent-fixture"))
           (niwa-agent-exec--handlers
            '((WAIT niwa--compact-handle-agent-wait) (ERRS niwa-agent-exec--handle-errs-save)))
           sent events)
      (setq-local gptel-backend backend gptel-tools (plist-get (gptel-fsm-info initial) :tools)
                  gptel-use-tools t)
      (setf (niwa-agent-invocation-frozen-configuration inv)
            (niwa-agent-configuration--create
             :context-editing-p t
             :request-locals `((gptel-backend . ,backend) (gptel-model . fixture))))
      (cl-letf (((symbol-function 'niwa-agent-conversation-configure) #'ignore)
                ((symbol-function 'niwa-auth-assert-ready) #'ignore)
                ((symbol-function 'gptel--update-status) #'ignore)
                ((symbol-function 'niwa-model-usable-input-tokens) (lambda (_) 1))
                ((symbol-function 'niwa-gptel-retry-dispatch) (lambda (_) (setq sent t))))
        (let* ((fsm (niwa-agent-exec-run (lambda (event) (push event events))
                                         "default" "fixture" inv (current-buffer)))
               (info (gptel-fsm-info fsm)))
          (should (eq (gptel-fsm-state fsm) 'ERRS))
          (should (eq (plist-get info :niwa-agent-invocation) inv))
          (should (plist-get info :niwa-context-refused))
          (should-not sent)
          (should (equal 1 (length events)))
          (should (eq (plist-get (car events) :niwa-agent-terminal-status) 'error))
          (should-not (niwa-transcript-audit-buffer-spans 'injected-reminders))))))
  :doc "only an eligible editor bypasses the agent automatic summary gate"
  (dolist (case '(eligible no-eval legacy))
    (with-temp-buffer
      (let* ((fsm (niwa-agent-context-test--start "/root/a"))
             (info (gptel-fsm-info fsm)) (niwa-compact-auto t) decision)
        (plist-put info :history '(TRET))
        (pcase case
          ('no-eval (plist-put info :tools nil))
          ('legacy (setf (niwa-agent-configuration-context-editing-p
                          (niwa-agent-invocation-frozen-configuration niwa--agent-invocation))
                         nil)))
        (cl-letf (((symbol-function 'niwa-compact-target-agent-target) (lambda (_) '(:body-start 1)))
                  ((symbol-function 'niwa-compact-estimation-admission) (lambda (&rest _) 'summarize))
                  ((symbol-function 'niwa--compact-handle-target-wait)
                   (lambda (_fsm _target admission _start) (setq decision admission)))
                  ((symbol-function 'niwa--compact-provider-wait) (lambda (_fsm) (setq decision 'send))))
          (niwa--compact-handle-agent-wait fsm))
        (should (eq decision (if (eq case 'eligible) 'send 'summarize)))))))

(niwa-deftest niwa-agent-control-settle/context-edit (:quiet t)
  ,test
  (test)
  :doc "terminal publication carries an accepted selection through cold agent hydration"
  (niwa-test-journal-capture--with-portable-session
   (lambda (session parent)
     (let* ((niwa-journal-enabled nil)
            (gptel--known-backends (copy-sequence gptel--known-backends))
            (workspace (niwa-session-workspace session))
            (backend (gptel-make-openai-responses "durable-context-fixture"
                       :host "example.test" :key "fixture" :models '(fixture)))
            (path "/root/a") (id "fixture--durable") expected)
       (with-current-buffer parent
         (insert "Root fixture prompt\n")
         (niwa-session-artifacts-save session parent t))
       (with-temp-buffer
         (let* ((fsm (niwa-agent-context-test--start path nil nil backend))
                (info (gptel-fsm-info fsm))
                (inv niwa--agent-invocation)
                (agent (niwa-agent-invocation-agent inv))
                (configuration (niwa-agent-configuration--create
                                :agent agent :context-editing-p t :request-locals
                                (niwa-agent-exec-request-snapshot
                                 (list :backend backend :model gptel-model)))))
           (setq-local niwa--session session)
           (setf (niwa-agent-description agent) "Fixture agent"
                 (niwa-agent-invocation-agent-id inv) id
                 (niwa-agent-invocation-parent-session inv) session
                 (niwa-agent-invocation-parent-data-buffer inv) parent
                 (niwa-agent-invocation-frozen-configuration inv) configuration)
           (niwa-agent-runtime--setup-transcript inv (current-buffer))
           (should-not (niwa-agent-invocation-persistence-failure inv))
           (setf (niwa-session-agent-registry session)
                 (list (cons path (niwa-agent-record--create
                                   :id id :path path :parent-path "/root" :role "fixture"
                                   :activity 'running :configuration configuration
                                   :conversation-location (niwa-agent-invocation-transcript-relative-path inv)
                                   :conversation-buffer (current-buffer) :invocation inv))))
           (niwa-agent-context-test--edit fsm)
           (niwa-history-note-dispatch info)
           (should-not (niwa-transcript-audit-buffer-spans 'working-context))
           (setq expected (copy-tree (plist-get (plist-get info :data) :input) t))
           (should (string-search "own note" (prin1-to-string expected)))
           (should (equal '("tail") (niwa-working-context--result-ids expected)))
           (should (equal "finished" (niwa-agent-control-settle inv "finished")))))
       (let* ((directory (niwa-session-save-path session))
              (publication (niwa-session-publication-read directory))
              (sidecar (niwa-session-persistence-load-sidecar (plist-get publication :sidecar)))
              (cold (plist-get (niwa-session-codec-deserialize sidecar workspace) :session))
              (record (cdr (assoc path (niwa-session-agent-registry cold)))))
         (should (eq (niwa-agent-record-settled-outcome record) 'completed))
         (should-not (niwa-agent-record-conversation-buffer record))
         (setf (niwa-session-save-path cold) directory (niwa-session-publication cold) publication)
         (with-temp-buffer
           (setq-local niwa--session cold niwa--workspace workspace)
           (let ((child (niwa-agent-persistence-ensure-conversation cold record (current-buffer) t)))
             (unwind-protect
                 (with-current-buffer child
                   (setq-local niwa-compaction t)
                   (should (= 1 (length (niwa-transcript-audit-buffer-spans 'working-context))))
                   (should (string-search "result-own" (buffer-string)))
                   (should (equal expected (plist-get (niwa-agent-context-test--parse) :input))))
               (kill-buffer child)))))))))

(niwa-deftest niwa-side-conversation-open/agent-context (:quiet t)
  ,test
  (test)
  :doc "opted-in side dispatch neither offers Eval nor inherits the retained agent's context"
  (let* ((gptel--known-backends nil)
         (backend (gptel-make-openai-responses "side-context-fixture"
                    :host "example.test" :key "fixture" :models '(fixture)))
         (root (niwa-test--placeholder-root))
         (workspace (niwa-workspace--create :type 'file :id root :root root :name "fixture"))
         (session (niwa-session-create "main" workspace))
         (path "/root/a")
         (history-installed (advice-member-p #'niwa-history--prepare-buffer-advice
                                             'gptel--create-prompt-buffer))
         side-fsm)
    (niwa-view-test--with-buffers
      (with-current-buffer data-buf
        (setq-local niwa--session session niwa--workspace workspace
                    gptel-backend backend gptel-model 'fixture
                    gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "eval"))))
        (niwa-session-control-transfer-register-root-buffer session data-buf)
        (add-hook 'kill-buffer-hook
                  (lambda ()
                    (niwa-session-control-transfer-unregister-root-buffer session data-buf)
                    (when-let* ((dir (niwa-session-save-path session)))
                      (niwa-session-persistence-lock-release dir session))) nil t)
        (insert "*** Root fixture prompt\n"))
      (with-temp-buffer
        (let* ((agent-fsm (niwa-agent-context-test--start path nil nil backend))
               (info (gptel-fsm-info agent-fsm))
               (inv niwa--agent-invocation))
          (setq-local niwa--session session)
          (setf (niwa-agent-invocation-parent-session inv) session
                (niwa-session-agent-registry session)
                (list (cons path (niwa-agent-record--create
                                  :path path :invocation inv :conversation-buffer (current-buffer)))))
          (niwa-agent-context-test--edit agent-fsm)
          (niwa-history-note-dispatch info)
          (niwa-working-context-settle agent-fsm info 'completed)
          (let* ((payload (niwa-agent-context-test--parse)) (transcript (buffer-string)))
            (should (string-search "own note" (prin1-to-string payload)))
            (unwind-protect
                (cl-letf (((default-value 'niwa-compaction) t)
                          ((symbol-function 'pop-to-buffer) #'ignore)
                          ((symbol-function 'gptel--handle-wait)
                           (lambda (fsm)
                             (setq side-fsm fsm)
                             (should (eq t (buffer-local-value
                                            'niwa-compaction (plist-get (gptel-fsm-info fsm) :buffer)))))))
                  (unless history-installed (niwa-history-install))
                  (with-current-buffer data-buf
                    (niwa-side-conversation-open "Side fixture prompt")))
              (unless history-installed (niwa-history-uninstall)))
            (should side-fsm)
            (let* ((side (gptel-fsm-info side-fsm))
                   (data (plist-get side :data))
                   (tools (mapcar (lambda (tool) (plist-get tool :name)) (plist-get data :tools)))
                   (wire (prin1-to-string data)))
              (with-current-buffer (plist-get side :buffer)
                (should-not niwa--agent-invocation)
                (should (niwa-request-ephemeral-p niwa--current-request))
                (should-not (eq niwa--session session))
                (niwa-side-conversation--handle-terminal side-fsm))
              (should (member "read" tools))
              (should-not (member "eval" tools))
              (should-not (cl-find "eval" (plist-get side :tools) :key #'gptel-tool-name :test #'equal))
              (should (string-search "Root fixture prompt" wire))
              (should (string-search "Side fixture prompt" wire))
              (dolist (text '("own note" "result-own" "result-tail" "niwa-context-buffer"))
                (should-not (string-search text wire))))
            (should (equal-including-properties transcript (buffer-string)))
            (should (equal payload (niwa-agent-context-test--parse)))))))))

(provide 'test-niwa-agent-context-edit)
;;; test-niwa-agent-context-edit.el ends here
