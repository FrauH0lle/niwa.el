;;; test-niwa-claude-code-agent.el --- Native retained agent limits -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise limits and follow-ups through retained-agent control.

;;; Code:

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-claude-code)
(require 'niwa-claude-code-agent)
(require 'niwa-claude-code-session)
(require 'niwa-tool-exec)

(niwa-deftest niwa-claude-code-history-stage-input/child (:quiet t)
  (niwa-engine-test--with-claude-session
    (insert "Inherited text\n\n")
    (let ((start (point-marker)) (commits 0))
      (insert "* Agent Task: assignment\n:PROPERTIES:\n:NIWA_AGENT_PATH: /root/work\n:END:\n\nAuthored\n"
              (niwa--format-hook-audit-record '(:type prompt-rewrite :submitted "Authored")))
      (setf (niwa-engine-info request)
            (list :buffer buffer :position (point-max-marker)
                  :niwa-agent-prompt "Inherited text\n\nAuthored"
                  :niwa-agent-prompt-body "Authored"
                  :niwa-claude-input-commit (lambda () (cl-incf commits))))
      (niwa-claude-code-history-stage-input request start "Inherited text\n\nExpanded")
      (should-not (niwa-transcript-audit-buffer-spans 'transformed-dispatch))
      (funcall (plist-get (niwa-engine-info request) :niwa-claude-input-commit))
      (should (= 1 commits))
      (let ((text (niwa-selection-project (point-min) (point-max))))
        (should (string-prefix-p "Inherited text\n\n* Agent Task: assignment" text))
        (should (string-search ":END:\n\nExpanded" text))
        (should (niwa-transcript-audit-spans text 'prompt-rewrite))))))

(niwa-deftest niwa-agent-control-spawn/claude-execution-wake (:quiet t)
  (niwa-engine-test--with-claude-session
    (let* ((go (file-name-concat root "release"))
           (command (format "while [ ! -f %s ]; do sleep .02; done; printf 'OUTPUT-%%s' 893"
                            (shell-quote-argument go)))
           (niwa-execution-mailbox-delivery-function #'niwa-tool-exec-handle-execution-event)
           launches invocation record woke)
      (niwa-tool-ensure "bash")
      (setf (niwa-session-agent-turn-capacity session) 1)
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-claude-code-launch)
                     (niwa-engine-test--claude-launch
                      (lambda (_system _mcp _model _effort &optional id _hook)
                        (push id launches)
                        (if id (list :meta '((echoAllText . t)))
                          (list :meta `((responseText . "Waiting for output")
                                        (toolBatches . [[((name . "bash") (id . "child-bash")
                                                          (args . ((description . "Run a test")
                                                                   (command . ,command)
                                                                   (yield_time_ms . 1))))]]))))))))
            (niwa-agent-control-spawn
             session "runner" "Run the test."
             (lambda (value) (setq record (plist-get value :record)))
             :agent (niwa-agent--create :name "runner" :description "Run a test"
                                        :tools '((:tool ("niwa" "bash"))) :system-prompt "Run tests")
             :on-invocation (lambda (value) (setq invocation value)))
            (niwa-agent-control-wait session (lambda (reason) (setq woke reason)) 20000)
            (niwa-test--await 8 "Child did not return its first answer"
              (or (niwa-agent-invocation-runtime-pending-response invocation)
                  (niwa-agent-invocation-runtime-settled-p invocation)))
            (should (eq 'waiting (niwa-agent-record-activity record)))
            (should-not woke)
            (should-not (niwa-session-messages session))
            (should-error (niwa-agent-control-spawn session "overflow" "No capacity." #'ignore)
                          :type 'user-error)
            ;; Mail can resume the same native turn at capacity; the pending
            ;; command parks it again, without waking the waiting root.
            (niwa-agent-control-send-message session "/root/runner" "MAIL-271")
            (niwa-test--await 8 "Mail did not resume and re-park the child"
              (and (= 2 (length launches))
                   (niwa-agent-invocation-runtime-pending-response invocation)))
            (should (string-search "MAIL-271" (niwa-agent-invocation-runtime-pending-response invocation)))
            (should (eq 'waiting (niwa-agent-record-activity record)))
            (should-not (niwa-agent-record-mailbox record))
            (should-not woke)
            (write-region "go" nil go nil 'silent)
            (niwa-test--await 8 "Resumed child did not settle"
              (and woke (niwa-agent-invocation-runtime-settled-p invocation)))
            (should (equal '("fixture-session" "fixture-session" nil) launches))
            (should (= 4 (niwa-agent-invocation-turn-count invocation)))
            (should (eq 'completed (niwa-agent-record-settled-outcome record)))
            (should (string-search "OUTPUT-893" (niwa-agent-record-settled-result record)))
            (should-not (niwa-agent-record-mailbox record))
            (should (equal '(RESULT) (mapcar (lambda (m) (plist-get m :type))
                                            (niwa-session-messages session)))))
        (niwa-agent-control-teardown-session session)))))

(niwa-deftest niwa-agent-control-spawn/claude-sample-limit (:quiet t)
  (dolist (limit '(1 3 8 nil))
    (niwa-engine-test--with-claude-session
      :file-workspace (not (equal limit 1))
      (let ((file (file-name-concat root "evidence.txt"))
            (launches 0) record invocation)
        (write-region "Evidence" nil file nil 'silent)
        (dolist (name '("read" "send-message")) (niwa-tool-ensure name))
        (unwind-protect
            (cl-letf (((symbol-function 'niwa-claude-code-launch)
                       (niwa-engine-test--claude-launch
                        (lambda (_system mcp _model _effort &optional id hook)
                          (cl-incf launches)
                          (list :meta `((hookCommand . ,hook) (suppressResponseOnStop . t)
                                        (compactBeforeBatch . ,(when (equal limit 3) 2))
                                        (responseText . "All work completed")
                                        (toolBatches . ,(vconcat
                                                         (cl-loop for batch below 5 collect
                                                                  (vconcat
                                                                   (cl-loop for tool below 2 collect
                                                                            `((name . "read")
                                                                              (id . ,(format "%d-%d-%d" launches batch tool))
                                                                              (args . ((file_path . ,file)))))))))))))))
              (dotimes (phase 2)
                (if (= phase 0)
                    (niwa-agent-control-spawn
                     session "limited" "Read the evidence in several steps."
                     (lambda (value) (setq record (plist-get value :record)))
                     :agent (niwa-agent--create :name "limited" :description "Read evidence"
                                                  :tools '((:tool ("niwa" "read"))) :max-turns limit
                                                  :system-prompt "Read evidence")
                     :on-invocation (lambda (value) (setq invocation value)))
                  (niwa-agent-control-send-message session "/root/limited" "Continue the investigation.")
                  (setq invocation (niwa-agent-record-invocation record)))
                (niwa-test--await 10 "Limited child did not settle"
                  (niwa-agent-invocation-runtime-settled-p invocation))
                (ert-info ((format "limit=%S phase=%d" limit phase))
                  (should (= (min (or limit 6) 6) (niwa-agent-invocation-turn-count invocation)))
                  (should (eq 'completed (niwa-agent-record-settled-outcome record)))
                  (if (and limit (<= limit 5))
                      (should (string-search (format "%d-turn limit was reached" limit)
                                             (niwa-agent-record-settled-result record)))
                    (should (string-suffix-p "All work completed" (niwa-agent-record-settled-result record))))
                  (with-current-buffer (niwa-agent-record-conversation-buffer record)
                    (should (= (* (1+ phase) 2 (min (or limit 5) 5))
                               (how-many "^#\\+begin_tool" (point-min) (point-max))))
                    (when (and limit (<= limit 5))
                      (should (= (* (1+ phase) (if (equal limit 3) 2 1))
                                 (niwa-engine-test--count-evidence "This is your final turn"))))
                    (when (equal limit 3)
                      (should (= (1+ phase) (niwa-engine-test--count-evidence "You have used 2 of 3 turns"))))))))
          (when (and record (buffer-live-p (niwa-agent-record-conversation-buffer record)))
            (kill-buffer (niwa-agent-record-conversation-buffer record))))))))

(niwa-deftest niwa-agent-control-spawn/claude-hook-stop (:quiet t)
  ;; A fail-closed PreToolUse hook stops the child's turn: it times out, or
  ;; its output is not a decision.  Only niwa's own reason reaches the parent.
  (pcase-dolist (`(,command ,reason)
                 '(("sleep 5" "Hook timed out after 1 seconds")
                   ("cat >/dev/null; printf '[\"PRIVATE_MARKER\"]'"
                    "Hook output was not valid JSON")))
   (niwa-engine-test--with-claude-session
    (let ((file (file-name-concat root "evidence.txt"))
          ;; User hooks run here; keep them inside the fixture.
          (user-emacs-directory (file-name-as-directory root))
          (niwa-hooks-slow-threshold nil)
          (niwa-hook-rules
           `((PreToolUse
              ((:matcher "read"
                :hooks ((:type command :command ,command :timeout 1
                         :fail-closed t)))))))
          (launches 0) record invocation)
      (write-region "Evidence" nil file nil 'silent)
      (niwa-tool-ensure "read")
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-claude-code-launch)
                     (niwa-engine-test--claude-launch
                      (lambda (_system _mcp _model _effort &optional _id hook)
                        (cl-incf launches)
                        (list :meta `((hookCommand . ,hook) (suppressResponseOnStop . t)
                                      (responseText . "All work completed")
                                      (toolBatches . [[((name . "read") (id . ,(format "read-%d" launches))
                                                        (args . ((file_path . ,file))))]])))))))
            (niwa-agent-control-spawn
             session "guarded" "Read the evidence."
             (lambda (value) (setq record (plist-get value :record)))
             :agent (niwa-agent--create :name "guarded" :description "Read evidence"
                                          :tools '((:tool ("niwa" "read"))) :system-prompt "Read evidence")
             :on-invocation (lambda (value) (setq invocation value)))
            (niwa-test--await 10 "Hook-stopped child did not settle"
              (niwa-agent-invocation-runtime-settled-p invocation))
            (should (eq 'completed (niwa-agent-record-settled-outcome record)))
            (should (string-suffix-p
                     (format "[Stopped before a final answer: PreToolUse hook stopped the turn: %s]"
                             reason)
                     (niwa-agent-record-settled-result record)))
            ;; Raw hook output stays in the hook log, out of the result and transcript.
            (should-not (string-search "PRIVATE_MARKER" (niwa-agent-record-settled-result record)))
            (should-not (string-search "PRIVATE_MARKER" (niwa-engine-test--evidence)))
            (with-current-buffer (niwa-agent-record-conversation-buffer record)
              (should-not (string-search "PRIVATE_MARKER" (buffer-string))))
            (when (string-search "PRIVATE_MARKER" command)
              ;; Not vacuous: the hook did print it, and the log keeps it.
              (should (string-search "PRIVATE_MARKER"
                                     (format "%S" (niwa-session-hook-log session)))))
            ;; The parent resumes it; without the stop its answer carries no note.
            (setq niwa-hook-rules nil)
            (niwa-agent-control-send-message session "/root/guarded" "Continue.")
            (setq invocation (niwa-agent-record-invocation record))
            (niwa-test--await 10 "Resumed child did not settle"
              (niwa-agent-invocation-runtime-settled-p invocation))
            (should (eq 'completed (niwa-agent-record-settled-outcome record)))
            (should (string-suffix-p "All work completed"
                                     (niwa-agent-record-settled-result record)))
            (should-not (string-search "Stopped before"
                                       (niwa-agent-record-settled-result record))))
        (when (and record (buffer-live-p (niwa-agent-record-conversation-buffer record)))
          (kill-buffer (niwa-agent-record-conversation-buffer record))))))))

(niwa-deftest niwa-agent-control-spawn/claude-bridge-timeout-stop (:quiet t)
  ;; Emacs never decides this stop: the bridge answers continue:false when
  ;; Emacs does not reply in time.  The CLI's hook_response receipt carries it.
  (niwa-engine-test--with-claude-session
    (let ((file (file-name-concat root "evidence.txt")) record invocation)
      (write-region "Evidence" nil file nil 'silent)
      (niwa-tool-ensure "read")
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-claude-code-launch)
                     (niwa-engine-test--claude-launch
                      (lambda (&rest _)
                        (list :meta `((hookCommand . "cat >/dev/null; printf '%s' '{\"continue\": false, \"stopReason\": \"The owning niwa turn is unavailable.\"}'")
                                      (suppressResponseOnStop . t) (preToolHook . t)
                                      (responseText . "Partial work")
                                      (toolBatches . [[((name . "read") (id . "read-1")
                                                        (args . ((file_path . ,file))))]])))))))
            (niwa-agent-control-spawn
             session "bridged" "Read the evidence."
             (lambda (value) (setq record (plist-get value :record)))
             :agent (niwa-agent--create :name "bridged" :description "Read evidence"
                                          :tools '((:tool ("niwa" "read"))) :system-prompt "Read evidence")
             :on-invocation (lambda (value) (setq invocation value)))
            (niwa-test--await 10 "Bridge-stopped child did not settle"
              (niwa-agent-invocation-runtime-settled-p invocation))
            (should (eq 'completed (niwa-agent-record-settled-outcome record)))
            (should (string-suffix-p
                     "[Stopped before a final answer: PreToolUse hook stopped the turn: The owning niwa turn is unavailable.]"
                     (niwa-agent-record-settled-result record))))
        (when (and record (buffer-live-p (niwa-agent-record-conversation-buffer record)))
          (kill-buffer (niwa-agent-record-conversation-buffer record)))))))

(niwa-deftest niwa-claude-code-note-hook-stop/niwa-decisions-unlabelled (:quiet t)
  ;; Niwa's own PreToolUse decisions, through the real control, reach the
  ;; receipt too; none of them is a stop the agent's answer should report.
  (niwa-engine-test--with-claude-session
    (pcase-dolist (`(,case . ,info)
                   '((allowed)
                     (cancel :niwa-cancelled t)
                     (end-turn :niwa-end-turn user)
                     (pause :niwa-claude-context-pending (:route continuation :body "STEER"))))
      (let* ((invocation (niwa-agent-invocation--create
                          :buffer buffer :path "/root/negative" :description "Negative"
                          :runtime-context (list :buffer buffer :niwa-request request)))
             (_ (setf (niwa-engine-info invocation) (copy-tree info)))
             (decision (niwa-claude-code--control
                        invocation '(:hook_event_name "PreToolUse")))
             (stdout (json-serialize decision :false-object :json-false)))
        (ert-info ((format "%s: %s" case stdout))
          (when (memq case '(cancel end-turn pause))
            (should (eq :json-false (plist-get decision :continue))))
          (niwa-claude-code--note-hook-stop
           invocation
           `((method . "_claude/sdkMessage")
             (params . ((message . ((type . "system") (subtype . "hook_response")
                                    (hook_event . "PreToolUse") (stdout . ,stdout)))))))
          (should-not (plist-get (niwa-engine-info invocation) :niwa-agent-stop-note)))))))

(niwa-deftest niwa-agent-control-send-message/claude-edited-history (:quiet t)
  (dolist (phase '(completed compacted active reopened))
    (niwa-engine-test--with-claude-session
      (niwa-request-end)
      (let ((launches 0) record invocation receipt restored restored-session)
        (unwind-protect
            (cl-letf (((symbol-function 'niwa-claude-code-launch)
                       (niwa-engine-test--claude-launch
                        (lambda (_system mcp _model _effort &optional id _hook)
                          (cl-incf launches)
                          (list :observe (lambda (owner event)
                                           (niwa-claude-code-context-observe owner event)
                                           (when (equal "user" (alist-get 'type (alist-get 'message (alist-get 'params event))))
                                             (setq receipt t)))
                                :meta `((echoAllText . t)
                                        (compactionEvents .
                                                          ,(if (eq phase 'compacted)
                                                               [((sessionUpdate . "agent_message_chunk")
                                                                 (content . ((type . "text") (text . "Prior response\n"))))
                                                                ((sessionUpdate . "compaction_update") (compactionId . "child")
                                                                 (status . "completed")
                                                                 (summary . [((type . "text") (text . "RETAINED CHILD SUMMARY"))]))]
                                                             []))))))))
              (niwa-agent-control-spawn
               session "editor" (if (memq phase '(compacted active reopened)) "wait-silent" "SUBMITTED CHILD INPUT")
               (lambda (value) (setq record (plist-get value :record)))
               :agent (niwa-agent--create :name "editor" :description "Respond"
                                            :tools nil :system-prompt "Respond")
               :on-invocation (lambda (value) (setq invocation value)))
              (niwa-test--await 5 "Child did not acknowledge submitted input" receipt)
              (unless (memq phase '(compacted active reopened))
                (niwa-test--await 5 "Child did not settle"
                  (niwa-agent-invocation-runtime-settled-p invocation))
                (should (eq 'completed (niwa-agent-record-settled-outcome record))))
              (with-current-buffer (niwa-agent-record-conversation-buffer record)
                (should-not buffer-read-only)
                (gptel--save-state)
                (gptel--save-state)
                (goto-char (point-max))
                (insert "\nnext drafX")
                (delete-char -1)
                (insert "t")
                (should-not (eq 'diverged (plist-get (alist-get "/root/editor" (niwa-session-external-conversations session) nil nil #'equal) :state))))
              (when (eq phase 'reopened)
                (niwa-agent-control-interrupt session "/root/editor")
                (niwa-test--await 5 "Child interrupt did not settle"
                  (not (niwa-agent-control-active-turn-p session)))
                (let ((path (niwa-session-save-path session)))
                  (niwa-agent-control-teardown-session session)
                  (test-niwa-session-persistence--release-and-kill buffer session)
                  (setq restored (niwa-session-persistence-restore path nil nil workspace)
                        restored-session (buffer-local-value 'niwa--session restored)
                        session restored-session
                        record (niwa-agent-control--record-at-path session "/root/editor")))
                (niwa-agent-persistence-ensure-conversation session record restored))
              ;; A child edit must not poison the independent root scope.
              (setf (alist-get "root" (niwa-session-external-conversations session) nil nil #'equal)
                    (list :engine 'claude-code :id "root-native" :host (system-name)
                          :directory niwa-claude-code-directory :state 'ready))
              (with-current-buffer (niwa-agent-record-conversation-buffer record)
                (goto-char (point-min))
                (search-forward (pcase phase ('compacted "RETAINED CHILD SUMMARY")
                                  ((or 'active 'reopened) "wait-silent") (_ "SUBMITTED CHILD INPUT")))
                (replace-match "USER EDITED EVIDENCE" t t)
                (ert-info ((format "phase=%S" phase))
                  (should (string-search "USER EDITED EVIDENCE"
                                         (if (eq phase 'compacted)
                                             (alist-get 'text (aref (niwa-claude-code-history-content session t) 0))
                                           (niwa-engine-test--evidence)))))
                (should (eq 'diverged (plist-get (alist-get "/root/editor" (niwa-session-external-conversations session) nil nil #'equal) :state)))
                (should (eq 'ready (plist-get (alist-get "root" (niwa-session-external-conversations session) nil nil #'equal) :state))))
              (when (memq phase '(compacted active))
                (niwa-agent-control-interrupt session "/root/editor")
                (niwa-test--await 5 "Edited child interrupt did not settle"
                  (not (niwa-agent-control-active-turn-p session))))
              (should (eq 'diverged (plist-get (alist-get "/root/editor" (niwa-session-external-conversations session) nil nil #'equal) :state)))
              (with-current-buffer (or restored buffer)
                (should-error (niwa-agent-control-send-message session "/root/editor" "Continue using my edited evidence.") :type 'user-error))
              (should (= 1 launches))
              (with-current-buffer (or restored buffer)
                (niwa-claude-code-recover-history "/root/editor")
                (niwa-agent-control-send-message session "/root/editor" "Continue using my edited evidence."))
              (niwa-test--await 5 "Recovered child did not settle"
                (not (niwa-agent-control-active-turn-p session)))
              (should (= 2 launches))
              (should (eq 'completed (niwa-agent-record-settled-outcome record)))
              (should (string-search "Excerpt continuation" (niwa-agent-record-settled-result record)))
              (should (string-search "USER EDITED EVIDENCE" (niwa-agent-record-settled-result record))))
          (when (and record (buffer-live-p (niwa-agent-record-conversation-buffer record)))
            (kill-buffer (niwa-agent-record-conversation-buffer record)))
          (niwa-agent-control-teardown-session session)
          (when (buffer-live-p restored)
            (test-niwa-session-persistence--release-and-kill restored restored-session)))))))

(niwa-deftest niwa-agent-control-spawn/claude-success-preserves-divergence (:quiet t)
  (niwa-engine-test--with-claude-session
    (niwa-request-end)
    (let (record invocation edited)
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-claude-code-launch)
                     (niwa-engine-test--claude-launch
                      (lambda (_system mcp _model _effort &optional id _hook)
                        (list :observe (lambda (owner event)
                                         (niwa-claude-code-context-observe owner event)
                                         (when (and (not edited)
                                                    (equal "user" (alist-get 'type (alist-get 'message (alist-get 'params event)))))
                                           (setq edited t)
                                           (with-current-buffer (niwa-agent-invocation-buffer owner)
                                             (goto-char (point-min))
                                             (search-forward "SUBMITTED CHILD INPUT")
                                             (replace-match "USER EDITED INPUT" t t)))))))))
            (niwa-agent-control-spawn
             session "editor" "SUBMITTED CHILD INPUT"
             (lambda (value) (setq record (plist-get value :record)))
             :agent (niwa-agent--create :name "editor" :description "Respond"
                                          :tools nil :system-prompt "Respond")
             :on-invocation (lambda (value) (setq invocation value)))
            (niwa-test--await 5 "Edited successful child did not settle"
              (niwa-agent-invocation-runtime-settled-p invocation))
            (should edited)
            (should (eq 'completed (niwa-agent-record-settled-outcome record)))
            (should (eq 'diverged (plist-get (alist-get "/root/editor" (niwa-session-external-conversations session) nil nil #'equal) :state))))
        (when (and record (buffer-live-p (niwa-agent-record-conversation-buffer record)))
          (kill-buffer (niwa-agent-record-conversation-buffer record)))
        (niwa-agent-control-teardown-session session)))))

(provide 'test-niwa-claude-code-agent)
;;; test-niwa-claude-code-agent.el ends here
