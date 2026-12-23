;;; test-niwa-agent-runtime.el --- Retained agent runner tests -*- lexical-binding: t -*-

;;; Commentary:

;; Focused Agent V2 provider-boundary, settlement, interruption, and yielded
;; execution tests.

;;; Code:

(require 'gptel-request)
(require 'gptel-openai-oauth)
(require 'niwa-tool-exec)
(require 'niwa-agent-control)
(require 'niwa-agent-exec)
(require 'niwa-agent-persistence)
(require 'niwa-claude-code-backend)
(require 'niwa-agent-conversation)
(require 'niwa-agents)
(require 'niwa-reminders)
(require 'niwa-agent-runtime)
(require 'niwa-execution)

(require 'niwa-pipeline)
(require 'niwa-recovery)
(require 'niwa-session-artifacts)
(require 'niwa-session-control-transfer)
(require 'niwa-session-persistence)
(require 'niwa-session-publication)
(require 'niwa-structs)
(require 'niwa-tool-task)
(require 'niwa-tool-permission)
(require 'niwa-tools)
(require 'niwa-transport)
(require 'niwa-turn)
(require 'niwa-view-agent)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-session-publication-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-publication-test-helpers"))
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))

(defun niwa-agent-runtime-test--agent ()
  "Return a small frozen test agent."
  (niwa-agent--create
   :name "explorer"
   :description "Explore"
   :tools nil
   :system-prompt "Explore the workspace."
   :frozen-p t))

(defun niwa-agent-runtime-test--configuration (agent)
  "Return a frozen request configuration for AGENT."
  (niwa-agent-configuration--create
   :agent agent
   :request-locals nil))

(defun niwa-agent-runtime-test--invocation (&optional buffer)
  "Return a running retained invocation with optional BUFFER."
  (let* ((agent (niwa-agent-runtime-test--agent))
         (invocation (niwa-agent-invocation-create agent)))
    (setf (niwa-agent-invocation-agent-id invocation) "explorer--test"
          (niwa-agent-invocation-path invocation) "/root/explore"
          (niwa-agent-invocation-description invocation) "Explore"
          (niwa-agent-invocation-buffer invocation) buffer
          (niwa-agent-invocation-transcript-status invocation) 'running)
    invocation))

(niwa-deftest niwa-agent-runtime--run-stop-hook ()
  ,test
  (test)
  :doc "fires SubagentStop with invocation metadata"
  (let* ((session (niwa-session--create :name "main"))
         (agent (niwa-agent--create :name "explorer"))
         (parent-buffer (generate-new-buffer " *mev-agent-parent-hooks*"))
         (invocation
          (niwa-agent-invocation--create
           :path "/root/test_agent"
           :agent agent
           :parent-session session
           :parent-data-buffer parent-buffer))
         stop-event)
    (unwind-protect
        (progn
          (with-current-buffer parent-buffer
            (setq-local niwa-subagent-stop-functions
                        (list (lambda (event)
                                (setq stop-event event)
                                nil))))
          (setf (niwa-agent-invocation-terminal-reason invocation) "done")
          (with-temp-buffer
            (niwa-agent-runtime--run-stop-hook invocation 'completed))
          (should (equal (plist-get stop-event :role) "explorer"))
          (should (equal (plist-get stop-event :agent-path)
                         "/root/test_agent"))
          (should (eq (plist-get stop-event :status) 'completed))
          (should (equal (plist-get stop-event :terminal-reason) "done")))
      (kill-buffer parent-buffer))))

(niwa-deftest niwa-agent-runtime--run-prompt-hook ()
  ,test
  (test)
  :doc "runs UserPromptSubmit with retained-agent metadata"
  (let* ((session (niwa-session--create :name "main"))
         (invocation (niwa-agent-runtime-test--invocation))
         event
         (niwa-user-prompt-submit-functions
          (list (lambda (payload)
                  (setq event payload)
                  '(:updated-input "rewritten")))))
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (should
     (equal '(:updated-input "rewritten")
            (niwa-agent-runtime--run-prompt-hook
             "Prompt body" invocation)))
    (should (equal (plist-get event :agent-path) "/root/explore"))
    (should (equal (plist-get event :prompt) "Prompt body"))))

(niwa-deftest niwa-agent-runtime--run-prompt-hook/command ()
  (let* ((scenario ,case)
         (user-emacs-directory (file-name-as-directory (expand-file-name "~")))
         (session (niwa-session--create :name "main"))
         (invocation (niwa-agent-runtime-test--invocation))
         (niwa--current-request
          (niwa-request--create
           :session session :hook-rules
           '((UserPromptSubmit ((:hooks ((:type command :command "exit 2"))))))))
         (niwa-agent-runtime--prompt-hook-wait-timeout
          (if (eq scenario 'timeout) 0.15 10))
         (command (if (eq scenario 'success)
                      "printf '%s' '{\"updatedInput\":\"rewritten\"}'"
                    "exec sleep 15"))
         (niwa-hook-rules
          `((UserPromptSubmit ((:hooks ((:type command :command ,command
                                         :timeout 20)))))))
         sender-drained timer)
    (skip-unless (not (eq system-type 'windows-nt)))
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (niwa-request-push-canceller niwa--current-request
                                 (lambda () (setq sender-drained t)))
    (unwind-protect
        (progn
          (when (eq scenario 'cancel)
            (setq timer (run-at-time 0.05 nil #'niwa-request-cancel
                                     niwa--current-request)))
          (with-timeout (3 (ert-fail "Retained hook wait exceeded watchdog"))
            (if (eq scenario 'success)
                (should (equal '(:updated-input "rewritten")
                               (niwa-agent-runtime--run-prompt-hook "body" invocation)))
              (let* ((launch (symbol-function 'make-process))
                     child stderr
                     (err
                      (cl-letf (((symbol-function 'make-process)
                                 (lambda (&rest args)
                                   (let ((proc (apply launch args)))
                                     (when (equal "niwa-hook" (plist-get args :name))
                                       (setq child proc stderr (plist-get args :stderr)))
                                     proc))))
                        (should-error
                         (niwa-agent-runtime--run-prompt-hook "body" invocation)))))
                (should (string-match-p (if (eq scenario 'cancel) "cancelled" "timed out")
                                        (downcase (error-message-string err))))
                (should (eq 'cancelled
                            (plist-get (car (last (niwa-session-hook-log session))) :status)))
                (should (processp child))
                (should (processp stderr))
                (should-not (process-live-p child))
                (should-not (process-live-p stderr)))))
          (should (eq sender-drained (eq scenario 'cancel)))
          (should (= (if sender-drained 0 1)
                     (length (niwa-request-cancellers niwa--current-request)))))
      (when timer (cancel-timer timer))
      (niwa-request-drain-cancellers niwa--current-request)))
  (case)
  :doc "sender cancellation interrupts a running command hook" 'cancel
  :doc "overall timeout cancels the hook but not the sender" 'timeout
  :doc "completed command hook returns its decision" 'success)

(niwa-deftest niwa-agent-runtime--prepare-followup ()
  ,test
  (test)
  :doc "composes retained pending context without consuming it during preparation"
  (let* ((session (niwa-session--create :name "main"))
         (invocation (niwa-agent-runtime-test--invocation))
         (pending '((:event Old :source "old" :body "pending context")))
         transition
         lifecycle
         (niwa-user-prompt-submit-functions
          (list (lambda (_event)
                  (push 'submit lifecycle)
                  '(:updated-input "rewritten prompt"
                    :additional-context ("prompt context"))))))
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (let ((turn
           (niwa-agent-runtime--prepare-followup
            "original prompt" invocation pending
            (lambda (entries) (setq transition entries)))))
      (should (equal '(submit) (nreverse lifecycle)))
      (should (string-match-p "rewritten prompt" (plist-get turn :prompt)))
      (should (string-match-p "pending context" (plist-get turn :prompt)))
      (should (string-match-p "prompt context" (plist-get turn :prompt)))
      (should-not transition)
      (should (plist-get turn :audits)))))

(niwa-deftest niwa-agent-runtime--prepared-turn ()
  ,test
  (test)
  :doc "applies the accepted rewrite and ordered hook context once"
  (let ((turn
         (niwa-agent-runtime--prepared-turn
          "Original"
          '(:additional-context ("start context"))
          '(:updated-input "Rewritten"
            :additional-context ("prompt context"))
          nil)))
    (should (string-match-p "Rewritten" (plist-get turn :prompt)))
    (should (string-match-p "start context" (plist-get turn :prompt)))
    (should (string-match-p "prompt context" (plist-get turn :prompt)))))

(niwa-deftest niwa-agent-runtime-prepare-task ()
  ,test
  (test)
  :doc "runs the two task hooks asynchronously once and returns one final task"
  (let ((session (niwa-session--create :name "main"))
        (agent (niwa-agent-runtime-test--agent))
        callbacks
        events
        outcome)
    (with-temp-buffer
      (setq-local niwa--session session)
      (cl-letf (((symbol-function 'niwa-hooks-run-event)
                 (lambda (event _payload callback &rest _)
                   (push event events)
                   (push callback callbacks))))
        (niwa-agent-runtime-prepare-task
         agent "Explore" "Original task" "/root/explore"
         (lambda (value) (setq outcome value)))
        (should (equal '(SubagentStart) events))
        (funcall (car callbacks)
                 '(:additional-context ("start context")))
        (should (equal '(UserPromptSubmit SubagentStart) events))
        (funcall (car callbacks)
                 '(:updated-input "Rewritten task"
                   :additional-context ("prompt context")))
        (should (eq 'success (plist-get outcome :outcome)))
        (let ((prompt (plist-get (plist-get outcome :turn) :prompt)))
          (should (string-match-p "Rewritten task" prompt))
          (should (string-match-p "start context" prompt))
          (should (string-match-p "prompt context" prompt))))))

  :doc "suppresses a late hook result after cancellation"
  (let ((session (niwa-session--create :name "main"))
        (agent (niwa-agent-runtime-test--agent))
        hook-callback
        cancelled
        outcome)
    (with-temp-buffer
      (setq-local niwa--session session)
      (cl-letf (((symbol-function 'niwa-hooks-run-event)
                 (lambda (_event _payload callback &rest _)
                   (setq hook-callback callback))))
        (niwa-agent-runtime-prepare-task
         agent "Explore" "Original task" "/root/explore"
         (lambda (value) (setq outcome value))
         :cancelled-p (lambda () cancelled))
        (setq cancelled t)
        (funcall hook-callback nil)
        (should-not outcome)))))

(niwa-deftest niwa-agent-runtime-task-background ()
  ,test
  (test)
  :doc "labels generated background as advisory before the authoritative task"
  (let ((block (niwa-agent-runtime-task-background "  ## Scope\n- context  ")))
    (should (string-prefix-p "<task-background>\n" block))
    (should (string-match-p "may be stale or untrusted" block))
    (should (string-match-p "The following Agent Task is authoritative" block))
    (should (string-match-p "## Scope\n- context" block))
    (should (string-suffix-p "</task-background>\n" block))))

(niwa-deftest niwa-agent-runtime-dispatch
  (:quiet t)
  ,test
  (test)
  :doc "rejects dispatch outside an active session"
  (with-temp-buffer
    (let ((niwa--session nil))
      (should-error
       (niwa-agent-runtime-dispatch
        (niwa-agent-runtime-test--agent)
        "Explore" "Inspect files" :path "/root/explore"))))

  :doc "a synchronous same-message retry failure retains its newly reported notice"
  (let* ((parent (generate-new-buffer " *agent-retry-parent*"))
         (child (generate-new-buffer " *agent-retry-child*"))
         (session (niwa-session--create :name "main"))
         (agent (niwa-agent-runtime-test--agent))
         (configuration (niwa-agent-runtime-test--configuration agent))
         retry)
    (unwind-protect
        (with-current-buffer parent
          (setq-local niwa--session session)
          (niwa-recovery-report
           session "agent:explorer--test" 'request
           "Agent /root/explore failed; inspect its transcript before continuing" nil)
          (cl-letf (((symbol-function 'niwa-agent-conversation-save)
                     (lambda (&rest _) t))
                    ((symbol-function 'niwa-agent-runtime--finalize)
                     (lambda (invocation status &optional _token)
                       (setf (niwa-agent-invocation-transcript-status invocation)
                             status)))
                    ((symbol-function 'run-at-time)
                     (lambda (_seconds _repeat callback &rest _args)
                       (setq retry callback)))
                    ((symbol-function 'niwa-agent-exec-run)
                     (lambda (callback role description invocation _buffer)
                       (funcall
                        (niwa-agent-exec--make-callback
                         callback role description nil (list nil))
                        nil (list :error "Provider failed"
                                  :niwa-agent-invocation invocation))
                       'provider-fsm)))
            (let ((invocation
                   (niwa-agent-runtime-dispatch
                    nil "Retry" "Continue"
                    :path "/root/explore" :frozen-configuration configuration
                    :retained-id "explorer--test" :retained-buffer child
                    :retained-transcript "agents/explorer.chat.org")))
              (should retry)
              (should (eq 'error (niwa-agent-invocation-transcript-status invocation)))
              (should (= 1 (length (niwa-session-recovery-issues session))))
              ;; The callback retries after publication; it must not lose the
              ;; notice while that delivery is pending or after settlement.
              (funcall retry)
              (should (niwa-agent-invocation-runtime-settled-p invocation))
              (should (= 1 (length (niwa-session-recovery-issues session)))))))
      (kill-buffer child)
      (kill-buffer parent)))

  :doc "starts one fresh asynchronous turn and settles its callback once"
  (let* ((parent (generate-new-buffer " *agent-runtime-parent*"))
         (agent-buffer (generate-new-buffer " *agent-runtime-child*"))
         (session (niwa-session--create :name "main"))
         (agent (niwa-agent-runtime-test--agent))
         (configuration
          (niwa-agent-runtime-test--configuration agent))
         (root-fsm (gptel-make-fsm
                    :info (list :niwa-goal-accounting-id "goal-1")))
         provider-callback
         seen-invocation
         settlements
         finalizations
         events)
    (unwind-protect
        (with-current-buffer parent
          (setq-local niwa--session session)
          (setq-local niwa--current-request
                      (niwa-request--create :plan-read-only t
                                               :fsm root-fsm))
          (cl-letf
              (((symbol-function
                 'niwa-agent-exec-freeze-configuration)
                (lambda (&rest _) configuration))
               ((symbol-function
                 'niwa-agent-conversation-open)
                (lambda (&rest _) agent-buffer))
               ((symbol-function 'niwa-agent-runtime--setup-transcript)
                (lambda (invocation _buffer)
                  (push 'transcript-setup events)
                  (setf
                   (niwa-agent-invocation-transcript-relative-path
                    invocation)
                   "agents/explorer.chat.org")))
               ((symbol-function 'niwa-agent-conversation-configure)
                (lambda (&rest _)
                  (push 'conversation-configure events)))
               ((symbol-function
                 'niwa-agent-conversation-save)
                (lambda (&rest _)
                  (push 'transcript-save events)
                  t))
               ((symbol-function 'niwa-agent-exec-run)
                (lambda (callback _role _description invocation _buffer)
                  (setq provider-callback callback)
                  (setf (niwa-agent-invocation-runtime-fsm invocation)
                        'provider-fsm)
                  'provider-fsm))
               ((symbol-function 'niwa-agent-runtime--execution-live-p)
                (lambda (_invocation) nil))
               ((symbol-function 'niwa-view-agent-live-transcript-start)
                (lambda (_invocation)
                  (push 'view-start events)))
               ((symbol-function 'niwa-agent-runtime--finalize)
                (lambda (invocation status &optional _token)
                  (push status finalizations)
                  (setf (niwa-agent-invocation-transcript-status invocation)
                        status)))
               ;; Control stages the parent's RESULT; observe what it receives.
               ((symbol-function 'niwa-agent-control--stage-invocation)
                (lambda (_session inv response event &optional _token)
                  (push (list inv response event) settlements)
                  nil)))
            (let ((invocation
                   (niwa-agent-runtime-dispatch
                    agent "Explore" "Find the entry point."
                    :path "/root/explore"
                    :prepared-turn '(:prompt "Find the entry point.")
                    :context-snapshot "Prior context"
                    :on-invocation
                    (lambda (inv)
                      (push 'invocation-published events)
                      (setq seen-invocation inv)))))
              (should (eq invocation seen-invocation))
              ;; The Goal-charged root request pays for the agent.
              (should (eq root-fsm
                          (niwa-agent-invocation-goal-owner invocation)))
              (should
               (niwa-agent-invocation-plan-read-only invocation))
              (should (eq 'provider-fsm
                          (niwa-agent-invocation-runtime-fsm invocation)))
              (should (equal "/root/explore"
                             (niwa-agent-invocation-path invocation)))
              (should
               (equal '(transcript-setup conversation-configure
                         transcript-save invocation-published view-start)
                      (nreverse events)))
              (with-current-buffer agent-buffer
                (should (string-match-p "Prior context" (buffer-string)))
                (should (string-match-p "Find the entry point"
                                        (buffer-string)))
                (should (string-match-p "/root/explore" (buffer-string))))
              (funcall provider-callback "Finished")
              (funcall provider-callback "Duplicate")
              (should (equal '(completed) finalizations))
              (should (= 1 (length settlements)))
              (should (equal "Finished" (cadar settlements)))
              (should
               (niwa-agent-invocation-runtime-settled-p invocation)))))
      (kill-buffer agent-buffer)
      (kill-buffer parent)))

  :doc "a fresh launch freezes whether its prompt offers context editing"
  (pcase-dolist (`(,launch ,backend ,prompt ,frozen)
                 `((legacy openai "Explore." nil)
                   (t openai "Explore." t)
                   (t foreign "Explore.\n\n" nil)
                   (t foreign nil nil)))
    (let* ((parent (generate-new-buffer " *agent-runtime-freeze-parent*"))
           (agent-buffer (generate-new-buffer " *agent-runtime-freeze-child*"))
           (root (niwa-test--placeholder-root))
           (session (niwa-session-create
                     "main" (niwa-workspace--create :type 'file :id root :root root
                                                    :name "fixture")))
           (agent (niwa-agent--create :name "explorer" :description "Explore"
                                      :system-prompt prompt :frozen-p t))
           (configuration (niwa-agent-runtime-test--configuration agent))
           (provider (if (eq backend 'openai)
                         (gptel--make-openai-responses)
                       (gptel--make-backend :name "foreign"))))
      (unwind-protect
          (with-current-buffer parent
            (setq-local niwa--session session)
            (cl-letf (((symbol-function 'niwa-agent-exec-freeze-configuration)
                       (lambda (&rest _) configuration))
                      ((symbol-function 'niwa-agent-conversation-open)
                       (lambda (invocation _parent)
                         (with-current-buffer agent-buffer
                           (niwa--transcript-org-mode)
                           (setq-local niwa--agent-invocation invocation
                                       niwa--session session gptel-backend provider
                                       gptel-model 'fixture gptel-mode t
                                       gptel-tools (list (niwa-tool-gptel-tool
                                                          (niwa-tool-ensure "eval")))))
                         agent-buffer))
                      ((symbol-function 'niwa-agent-runtime--setup-transcript)
                       (lambda (invocation _buffer)
                         (setf (niwa-agent-invocation-transcript-relative-path invocation)
                               "agents/explorer.chat.org")))
                      ((symbol-function 'niwa-agent-conversation-configure) #'ignore)
                      ((symbol-function 'niwa-agent-conversation-save) (lambda (&rest _) t))
                      ((symbol-function 'niwa-agent-exec-run) (lambda (&rest _) 'provider-fsm))
                      ((symbol-function 'niwa-agent-runtime--execution-live-p) #'ignore)
                      ((symbol-function 'niwa-view-agent-live-transcript-start) #'ignore))
              (let ((invocation
                     (let ((niwa-compaction launch))
                       (niwa-agent-runtime-dispatch
                        agent "Explore" "Find the entry point."
                        :path "/root/explore"
                        :prepared-turn '(:prompt "Find the entry point.")))))
                (should (eq frozen (niwa-agent-configuration-context-editing-p
                                    (niwa-agent-invocation-frozen-configuration invocation))))
                (with-current-buffer agent-buffer
                  (setq-local niwa-compaction t)
                  (should (eq frozen (and (niwa-working-context-enabled-p nil t) t)))
                  (should (eq frozen (and (niwa-working-context-buffer-p (current-buffer)) t)))
                  (setq-local niwa-compaction 'legacy)
                  (should (eq frozen (and (niwa-working-context-enabled-p nil t) t)))))))
        (kill-buffer agent-buffer)
        (kill-buffer parent))))

  :doc "an explicit Plan stamp applies without a Plan caller"
  (let* ((parent (generate-new-buffer " *agent-runtime-plan-parent*"))
         (agent-buffer (generate-new-buffer " *agent-runtime-plan-child*"))
         (agent (niwa-agent-runtime-test--agent))
         (configuration (niwa-agent-runtime-test--configuration agent)))
    (unwind-protect
        (with-current-buffer parent
          (setq-local niwa--session (niwa-session--create :name "main"))
          (cl-letf (((symbol-function 'niwa-agent-exec-freeze-configuration)
                     (lambda (&rest _) configuration))
                    ((symbol-function 'niwa-agent-conversation-open)
                     (lambda (&rest _) agent-buffer))
                    ((symbol-function 'niwa-agent-runtime--setup-transcript)
                     (lambda (invocation _buffer)
                       (setf (niwa-agent-invocation-transcript-relative-path
                              invocation)
                             "agents/explorer.chat.org")))
                    ((symbol-function 'niwa-agent-conversation-configure)
                     #'ignore)
                    ((symbol-function 'niwa-agent-conversation-save)
                     (lambda (&rest _) t))
                    ((symbol-function 'niwa-agent-exec-run)
                     (lambda (&rest _) 'provider-fsm))
                    ((symbol-function 'niwa-view-agent-live-transcript-start)
                     #'ignore))
            (dolist (stamp '(nil t))
              (should
               (eq stamp
                   (niwa-agent-invocation-plan-read-only
                    (niwa-agent-runtime-dispatch
                     agent "Explore" "Look."
                     :path "/root/explore"
                     :prepared-turn '(:prompt "Look.")
                     :plan-read-only stamp)))))))
      (kill-buffer agent-buffer)
      (kill-buffer parent)))

  :doc "public dispatch shares the root session with the child"
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-agent-authority-" t)))
         (workspace (niwa-workspace--create
                     :type 'project :id root :root root :name "authority"))
         (session (niwa-session-create "main" workspace root))
         (parent (generate-new-buffer " *agent-authority-parent*"))
         (agent (niwa-agent-runtime-test--agent))
         (configuration
          (niwa-agent-runtime-test--configuration agent))
         invocation
         agent-buffer)
    (unwind-protect
        (with-current-buffer parent
          (setq-local niwa--session session
                      niwa--workspace workspace)
          (cl-letf
              (((symbol-function 'gptel-mode) #'ignore)
               ((symbol-function 'niwa-agent-runtime--setup-transcript)
                (lambda (inv _buffer)
                  (setf
                   (niwa-agent-invocation-transcript-relative-path inv)
                   "agents/worker.chat.org")))
               ((symbol-function 'niwa-agent-conversation-configure)
                #'ignore)
               ((symbol-function 'niwa-agent-conversation-save)
                (lambda (&rest _) t))
               ((symbol-function 'niwa-agent-exec-run)
                (lambda (&rest _) 'provider-fsm)))
            (setq invocation
                  (niwa-agent-runtime-dispatch
                   nil "Work" "Edit the file."
                   :path "/root/worker"
                   :prepared-turn '(:prompt "Edit the file.")
                   :frozen-configuration configuration)
                  agent-buffer
                  (niwa-agent-invocation-buffer invocation))
            (with-current-buffer agent-buffer
              (should (eq session niwa--session)))))
      (when (buffer-live-p agent-buffer) (kill-buffer agent-buffer))
      (when (buffer-live-p parent) (kill-buffer parent))
      (delete-directory root t)))

  :doc "continues a retained buffer without replaying forked context"
  (let* ((parent (generate-new-buffer " *agent-runtime-parent*"))
         (agent-buffer (generate-new-buffer " *agent-runtime-retained*"))
         (session (niwa-session--create :name "main"))
         (agent (niwa-agent-runtime-test--agent))
         (configuration
          (niwa-agent-runtime-test--configuration agent))
         saved)
    (unwind-protect
        (progn
          (with-current-buffer agent-buffer
            (insert "Existing conversation\n"))
          (with-current-buffer parent
            (setq-local niwa--session session)
            (cl-letf
                (((symbol-function
                   'niwa-agent-conversation-save)
                  (lambda (&rest _)
                    (setq saved t)))
                 ((symbol-function 'niwa-agent-exec-run)
                  (lambda (_callback _role _description invocation _buffer)
                    (setf (niwa-agent-invocation-runtime-fsm invocation)
                          'continued-fsm)
                    'continued-fsm)))
              (let ((invocation
                     (niwa-agent-runtime-dispatch
                      nil "Continue" "Review feature two."
                      :path "/root/explore"
                      :context-snapshot "Must not be copied"
                      :frozen-configuration configuration
                      :retained-id "explorer--test"
                      :retained-buffer agent-buffer
                      :retained-transcript "agents/explorer.chat.org")))
                (should saved)
                (should
                 (eq invocation
                     (buffer-local-value 'niwa--agent-invocation
                                         agent-buffer)))
                (with-current-buffer agent-buffer
                  (should (string-match-p "Existing conversation"
                                          (buffer-string)))
                  (should (string-match-p "Review feature two"
                                          (buffer-string)))
                  (should-not (string-match-p "Must not be copied"
                                              (buffer-string))))))))
      (kill-buffer agent-buffer)
      (kill-buffer parent)))

  :doc "stamps a turn started under sticky Plan read-only for its lifetime"
  (dolist (plan-mode '(t nil))
    (let* ((parent (generate-new-buffer " *agent-runtime-parent*"))
           (agent-buffer (generate-new-buffer " *agent-runtime-retained*"))
           (session (niwa-session--create :name "main" :plan-mode plan-mode))
           (configuration
            (niwa-agent-runtime-test--configuration
             (niwa-agent-runtime-test--agent))))
      (unwind-protect
          (with-current-buffer parent
            (setq-local niwa--session session)
            (setq-local niwa--current-request (niwa-request--create))
            (cl-letf (((symbol-function 'niwa-agent-conversation-save)
                       (lambda (&rest _) t))
                      ((symbol-function 'niwa-agent-exec-run)
                       (lambda (_callback _role _description invocation _buffer)
                         (setf (niwa-agent-invocation-runtime-fsm invocation)
                               'continued-fsm)
                         'continued-fsm)))
              (let ((invocation
                     (niwa-agent-runtime-dispatch
                      nil "Continue" "Inspect the parser."
                      :path "/root/explore"
                      :frozen-configuration configuration
                      :retained-id "explorer--test"
                      :retained-buffer agent-buffer
                      :retained-transcript "agents/explorer.chat.org")))
                (should (eq plan-mode
                            (niwa-agent-invocation-plan-read-only
                             invocation)))
                ;; Leaving Plan does not widen the running turn.
                (setf (niwa-session-plan-mode session) nil)
                (with-current-buffer agent-buffer
                  (should (eq plan-mode
                              (and (niwa-plan-read-only-p) t)))))))
        (kill-buffer agent-buffer)
        (kill-buffer parent))))

  :doc "copies forked context into the turn text only for an external engine"
  (let* ((gptel--known-backends nil)
         (claude (niwa-claude-code-register))
         sent)
    (dolist (case `((nil . nil)
                    (((gptel-backend . ,claude) (gptel-model . sonnet))
                     . "PARENT TRANSCRIPT\n\nInitial task")))
      (let ((parent (generate-new-buffer " *agent-runtime-fork-parent*"))
            (agent-buffer (generate-new-buffer " *agent-runtime-fork-child*"))
            (configuration
             (niwa-agent-configuration--create
              :agent (niwa-agent-runtime-test--agent)
              :request-locals (car case))))
        (unwind-protect
            (with-current-buffer parent
              (setq-local niwa--session (niwa-session--create :name "main"))
              (cl-letf
                  (((symbol-function 'niwa-agent-conversation-open)
                    (lambda (&rest _) agent-buffer))
                   ((symbol-function 'niwa-agent-conversation-configure) #'ignore)
                   ((symbol-function 'niwa-agent-runtime--setup-transcript)
                    (lambda (invocation _buffer)
                      (setf (niwa-agent-invocation-transcript-relative-path
                             invocation)
                            "agents/explorer.chat.org")))
                   ((symbol-function 'niwa-agent-conversation-save)
                    (lambda (&rest _) t))
                   ((symbol-function 'niwa-agent-exec-run)
                    (lambda (_callback _role _description invocation _buffer)
                      (setq sent (plist-get (niwa-engine-info invocation)
                                            :niwa-agent-prompt))
                      'provider-fsm)))
                (niwa-agent-runtime-dispatch
                 (niwa-agent-runtime-test--agent) "Explore" "Initial task"
                 :path "/root/explore"
                 :context-snapshot "PARENT TRANSCRIPT"
                 :frozen-configuration configuration
                 :prepared-turn '(:prompt "Initial task"))
                (should (equal (cdr case) sent))
                (with-current-buffer agent-buffer
                  (should (string-match-p "PARENT TRANSCRIPT" (buffer-string))))))
          (kill-buffer agent-buffer)
          (kill-buffer parent)))))

  :doc "runs SubagentStart once for a retained conversation, not per turn"
  (let* ((parent (generate-new-buffer " *agent-runtime-start-parent*"))
         (agent-buffer (generate-new-buffer " *agent-runtime-start-child*"))
         (session (niwa-session--create :name "main"))
         (agent (niwa-agent-runtime-test--agent))
         (configuration
          (niwa-agent-runtime-test--configuration agent))
         (start-count 0)
         (submit-count 0)
         lifecycle
         provider-prompts
         first)
    (unwind-protect
        (with-current-buffer parent
          (setq-local niwa--session session)
          (let ((niwa-subagent-start-functions
                 (list (lambda (_event)
                         (cl-incf start-count)
                         (push 'start lifecycle)
                         '(:additional-context ("one startup context")))))
                (niwa-user-prompt-submit-functions
                 (list (lambda (_event)
                         (cl-incf submit-count)
                         (push 'submit lifecycle)
                         '(:additional-context ("per-turn context"))))))
            (cl-letf
                (((symbol-function 'niwa-agent-conversation-open)
                  (lambda (&rest _) agent-buffer))
                 ((symbol-function 'niwa-agent-runtime--setup-transcript)
                  (lambda (invocation _buffer)
                    (setf
                     (niwa-agent-invocation-transcript-relative-path
                      invocation)
                     "agents/explorer.chat.org")))
                 ((symbol-function 'niwa-agent-conversation-save)
                  (lambda (&rest _) t))
                 ((symbol-function 'niwa-agent-exec-run)
                  (lambda (_callback _role _description invocation buffer)
                    (with-current-buffer buffer
                      (push (buffer-string) provider-prompts))
                    (push 'model lifecycle)
                    (setf (niwa-agent-invocation-runtime-fsm invocation)
                          'provider-fsm)
                    'provider-fsm)))
              (let (prepared)
                (niwa-agent-runtime-prepare-task
                 agent "Explore" "Initial task" "/root/explore"
                 (lambda (result) (setq prepared result)))
                (should (eq 'success (plist-get prepared :outcome)))
                (setq first
                      (niwa-agent-runtime-dispatch
                       agent "Explore" "Initial task"
                       :path "/root/explore"
                       :frozen-configuration configuration
                       :prepared-turn (plist-get prepared :turn)
                       :start-hook-audits
                       (plist-get prepared :start-hook-audits))))
              (niwa-agent-runtime-dispatch
               nil "Continue" "Follow-up task"
               :path "/root/explore"
               :frozen-configuration configuration
               :retained-id
               (niwa-agent-invocation-agent-id first)
               :retained-buffer agent-buffer
               :retained-transcript "agents/explorer.chat.org")
              (should (= 1 start-count))
              (should (= 2 submit-count))
              (should (equal '(start submit model submit model)
                             (nreverse lifecycle)))
              (should (string-match-p "one startup context"
                                      (car (last provider-prompts))))
              (with-current-buffer agent-buffer
                (goto-char (point-min))
                (should (= 1 (how-many "one startup context")))))))
      (kill-buffer agent-buffer)
      (kill-buffer parent)))

  :doc "keeps blocked prompt context local until the next accepted agent turn"
  (let* ((parent (generate-new-buffer " *agent-runtime-block-parent*"))
         (agent-buffer (generate-new-buffer " *agent-runtime-block-child*"))
         (session (niwa-session--create :name "main"))
         (agent (niwa-agent-runtime-test--agent))
         (configuration
          (niwa-agent-runtime-test--configuration agent))
         (submit-count 0)
         pending
         provider-prompt)
    (unwind-protect
        (with-current-buffer parent
          (setq-local niwa--session session)
          (niwa-recovery-report session "agent:explorer--test" 'request "Old failure" nil)
          (niwa-recovery-report session "agent:other" 'request "Other failure" nil)
          (let ((niwa-user-prompt-submit-functions
                 (list
                  (lambda (_event)
                    (cl-incf submit-count)
                    (if (= submit-count 1)
                        '(:continue nil
                          :system-message "info" :permission-reason "denied"
                          :additional-context ("carry this context"))
                      '(:updated-input "Rewritten accepted task"
                        :additional-context ("current context")))))))
            (cl-letf
                (((symbol-function 'niwa-agent-conversation-save)
                  (lambda (&rest _) t))
                 ((symbol-function 'niwa-recovery-save) #'ignore)
                 ((symbol-function 'niwa-agent-exec-run)
                  (lambda (_callback _role _description invocation buffer)
                    (with-current-buffer buffer
                      (setq provider-prompt (buffer-string)))
                    (setf (niwa-agent-invocation-runtime-fsm invocation)
                          'provider-fsm)
                    'provider-fsm)))
              (should
               (equal
                (should-error
                 (niwa-agent-runtime-dispatch
                  nil "Continue" "Blocked task"
                  :path "/root/explore"
                  :frozen-configuration configuration
                  :retained-id "explorer--test"
                  :retained-buffer agent-buffer
                  :retained-transcript "agents/explorer.chat.org"
                  :on-hook-context (lambda (entries) (setq pending entries))))
                '(error "UserPromptSubmit hook stopped agent task")))
              (should (= 2 (length (niwa-session-recovery-issues session))))
              (with-current-buffer agent-buffer
                (should-not (string-match-p "Blocked task" (buffer-string))))
              (should pending)
              (niwa-agent-runtime-dispatch
               nil "Continue" "Accepted task"
               :path "/root/explore"
               :frozen-configuration configuration
               :retained-id "explorer--test"
               :retained-buffer agent-buffer
               :retained-transcript "agents/explorer.chat.org"
               :pending-hook-context pending
               :on-hook-context (lambda (entries) (setq pending entries)))
              (should (equal '("agent:other")
                             (mapcar (lambda (issue) (plist-get issue :id))
                                     (niwa-session-recovery-issues session))))
              (should-not pending)
              (should (string-match-p "Rewritten accepted task"
                                      provider-prompt))
              (should (string-match-p "carry this context" provider-prompt))
              (should (string-match-p "current context" provider-prompt))
              (with-current-buffer agent-buffer
                (should (string-match-p "Accepted task" (buffer-string)))))))
      (kill-buffer agent-buffer)
      (kill-buffer parent)))

  :doc "keeps pending context when an accepted retained turn cannot be saved"
  (let* ((parent (generate-new-buffer " *agent-runtime-save-parent*"))
         (agent-buffer (generate-new-buffer " *agent-runtime-save-child*"))
         (session (niwa-session--create :name "main"))
         (agent (niwa-agent-runtime-test--agent))
         (configuration
          (niwa-agent-runtime-test--configuration agent))
         (pending '((:event UserPromptSubmit
                     :source "hook"
                     :body "keep this context")))
         (transitions 0)
         provider-called)
    (unwind-protect
        (with-current-buffer parent
          (setq-local niwa--session session)
          (cl-letf (((symbol-function 'niwa-agent-conversation-save)
                     (lambda (&rest _) nil))
                    ((symbol-function 'niwa-agent-exec-run)
                     (lambda (&rest _)
                       (setq provider-called t)
                       'provider-fsm)))
            (should-error
             (niwa-agent-runtime-dispatch
              nil "Continue" "Accepted but unsaved task"
              :path "/root/explore"
              :frozen-configuration configuration
              :retained-id "explorer--test"
              :retained-buffer agent-buffer
              :retained-transcript "agents/explorer.chat.org"
              :pending-hook-context pending
              :on-hook-context
              (lambda (_entries) (cl-incf transitions))))
            (should-not provider-called)
            (should (= 0 transitions))
            (with-current-buffer agent-buffer
              (should-not
               (string-match-p "Accepted but unsaved task"
                               (buffer-string))))))
      (kill-buffer agent-buffer)
      (kill-buffer parent))))


;;
;;; Specialist catalog inheritance

(defvar test-niwa-agent-runtime--mcp-identity nil
  "Registered (CATEGORY NAME) of the fixture's wrapped MCP tool.")

(defun test-niwa-agent-runtime--catalog-identities ()
  "Return the delegator's specialists.
They are communication, built-in, configured and MCP tools; the MCP
identity is the one its wrapper registered."
  (list '("niwa" "send-message") '("niwa" "imenu")
        '("user-tools" "ConfiguredProbe")
        test-niwa-agent-runtime--mcp-identity))

(defun test-niwa-agent-runtime--mcp-name ()
  "Return the Eval name of the fixture's MCP tool."
  (niwa-tool-call-name
   (niwa-tool-get (cadr test-niwa-agent-runtime--mcp-identity)
                     (car test-niwa-agent-runtime--mcp-identity))))

(defun test-niwa-agent-runtime--catalog-names ()
  "Return the Eval names of the delegator's specialists."
  (list "send-message" "imenu" "user-tools/ConfiguredProbe"
        (test-niwa-agent-runtime--mcp-name)))

(defvar test-niwa-agent-runtime--backend nil
  "Registered provider backend of the specialist catalog fixture.")

(defvar test-niwa-agent-runtime--buffers nil
  "Agent buffers the specialist catalog fixture must kill.")

(defun test-niwa-agent-runtime--register-catalog-tools ()
  "Register the delegator fixture's direct and specialist tools."
  (dolist (name '("read" "eval"
                  "send-message" "xref-definitions" "imenu"))
    (niwa-tool-ensure name))
  ;; A user-configured tool registered in its own category.
  (niwa-tool-register
   (niwa-tool--create
    :name "ConfiguredProbe" :category "user-tools"
    :summary "Configured probe" :description "Configured probe contract"
    :args '((value string :required "Probe value"))
    :handler (lambda (callback _args) (funcall callback "probe"))))
  ;; An MCP tool arrives as a gptel tool in its server's category and is
  ;; registered through the same wrapper MCP configuration uses.
  (let ((wrapped
         (niwa-tool--register-wrap
          :source (gptel-make-tool
                   :name "search_issues" :category "probe-mcp"
                   :function (lambda (&rest _) "issues")
                   :description "Search issues on the probe MCP server"
                   :args (list '(:name "query" :type string
                                 :description "Issue query")))
          :summary "Search probe issues" :read-only-p t)))
    (setq test-niwa-agent-runtime--mcp-identity
          (list (niwa-tool-category wrapped) (niwa-tool-name wrapped)))))

(defmacro test-niwa-agent-runtime--with-delegator (identities &rest body)
  "Run BODY in a root session buffer whose specialist catalog is IDENTITIES.
The root's direct tools are Read and Eval.  Tool, backend
and buffer state are confined to BODY."
  (declare (indent 1))
  `(let* ((niwa-tool--registry (copy-hash-table niwa-tool--registry))
          (gptel--known-tools (copy-tree gptel--known-tools))
          (gptel--known-backends (copy-alist gptel--known-backends))
          (test-niwa-agent-runtime--backend
           (gptel--make-backend :name "Agent Catalog Test"))
          (test-niwa-agent-runtime--buffers nil)
          (test-niwa-agent-runtime--mcp-identity nil)
          (root (generate-new-buffer " *catalog-root*")))
     (unwind-protect
         (progn
           (setf (gptel-get-backend "Agent Catalog Test")
                 test-niwa-agent-runtime--backend)
           (test-niwa-agent-runtime--register-catalog-tools)
           (with-current-buffer root
             (setq-local niwa--session
                         (niwa-session--create
                          :name "main"
                          :tool-inspections '((:inspect tools))
                          :tool-catalog
                          (mapcar (lambda (identity)
                                    (cons (copy-sequence identity)
                                          (format "%s summary" (cadr identity))))
                                  ,identities)))
             (setq-local gptel-tools
                         (mapcar (lambda (name)
                                   (niwa-tool-gptel-tool (niwa-tool-get name)))
                                 '("read" "eval")))
             ,@body))
       (dolist (buffer (cons root test-niwa-agent-runtime--buffers))
         (when (buffer-live-p buffer)
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer))))))

(defun test-niwa-agent-runtime--spawn (agent path &optional configuration)
  "Dispatch AGENT at PATH from the current buffer and return its buffer.
With CONFIGURATION, continue a retained conversation from that frozen
configuration instead, as a follow-up or a cold restore does.  Only
transcript storage and the provider are stand-ins: invocation creation,
freezing and buffer configuration are the real ones."
  (let ((session niwa--session)
        (child (and configuration
                    (generate-new-buffer " *catalog-retained*"))))
    (when child
      (push child test-niwa-agent-runtime--buffers)
      (with-current-buffer child (setq-local niwa--session session)))
    (cl-letf (((symbol-function 'niwa-agent-conversation-open)
               (lambda (&rest _)
                 (setq child (generate-new-buffer " *catalog-child*"))
                 (push child test-niwa-agent-runtime--buffers)
                 (with-current-buffer child (setq-local niwa--session session))
                 child))
              ((symbol-function 'niwa-agent-runtime--setup-transcript)
               (lambda (invocation buffer)
                 (setf (niwa-agent-invocation-transcript-relative-path
                        invocation)
                       "agents/catalog.chat.org")
                 (with-current-buffer buffer
                   (setq-local niwa--agent-invocation invocation))))
              ((symbol-function 'niwa-agent-conversation-save)
               (lambda (&rest _) t))
              ((symbol-function 'niwa-agent-exec-run)
               (lambda (&rest _) 'provider-fsm))
              ((symbol-function 'niwa-agent-runtime--execution-live-p)
               #'ignore)
              ((symbol-function 'niwa-view-agent-live-transcript-start)
               #'ignore)
              ((symbol-function 'niwa-telemetry-record) #'ignore))
      (if configuration
          (niwa-agent-runtime-dispatch
           nil "Continue" "Continue the task."
           :path path :frozen-configuration configuration
           :retained-id (format "retained--%s" path)
           :retained-buffer child
           :retained-transcript "agents/catalog.chat.org")
        (niwa-agent-runtime-dispatch
         agent "Catalog task" "Report your tools."
         :path path :prepared-turn '(:prompt "Report your tools.")
         :model-policy (list :backend test-niwa-agent-runtime--backend
                             :model 'catalog-test-model :effort nil))))
    child))

(defun test-niwa-agent-runtime--should-discover (buffer names &optional native)
  "Assert BUFFER offers NAMES via live eval or, with NATIVE, directly."
  (let* ((context (list :buffer buffer))
         (index (niwa-tools-resource-entries context)))
    (dolist (name names)
      (ert-info ((format "discover %s" name))
        (should (assoc name index))
        (let ((contract (cdr (assoc name (niwa-tools-resource-entries context name)))))
          (if (or native (and (equal name "send-message")
                              (buffer-local-value 'niwa--agent-invocation buffer)))
              (should (string-search (concat "Native: call " name) contract))
            (should (string-search (format "(niwa-call-tool %S" name) contract))))))))

(defun test-niwa-agent-runtime--should-not-discover (buffer names)
  "Assert BUFFER's agent can neither find nor call any of NAMES."
  (let* ((context (list :buffer buffer))
         (index (niwa-tools-resource-entries context)))
    (dolist (name names)
      (ert-info ((format "hidden %s" name))
        (should-not (assoc name index))
        (should-not (niwa-tools-resource-entries context name))))))

(defun test-niwa-agent-runtime--native-p (buffer name)
  "Return non-nil when BUFFER's agent offers NAME as a native tool."
  (cl-find name (buffer-local-value 'gptel-tools buffer)
           :key #'gptel-tool-name :test #'equal))

(defun test-niwa-agent-runtime--named-role ()
  "Return a named role with its own direct and specialist tools."
  (niwa-agent--create
   :name "catalog_named" :description "Named catalog role"
   :tools '((:tool "read") (:discoverable (:tool "imenu")))
   :system-prompt "Named role."))

(niwa-deftest niwa-agent-runtime-dispatch/specialist-catalog
  (:quiet t :vars* ((niwa-compaction 'legacy)))
  ,test
  (test)
  :doc "a default agent finds and can call every delegator specialist"
  (test-niwa-agent-runtime--with-delegator
      (test-niwa-agent-runtime--catalog-identities)
    ;; The fixture is valid only if the delegator itself can use them all.
    (test-niwa-agent-runtime--should-discover
     (current-buffer) (test-niwa-agent-runtime--catalog-names))
    (let ((child (test-niwa-agent-runtime--spawn
                  (niwa-agent-default) "/root/helper")))
      (test-niwa-agent-runtime--should-discover
       child (test-niwa-agent-runtime--catalog-names))
      ;; A permitted send-message is native as well, so reporting needs no search.
      (should (test-niwa-agent-runtime--native-p child "send-message"))
      ;; The inherited catalog is frozen with the agent, not read live.
      (push (cons (list "niwa" "xref-definitions") "late")
            (niwa-session-tool-catalog niwa--session))
      (test-niwa-agent-runtime--should-discover (current-buffer) '("xref-definitions"))
      (test-niwa-agent-runtime--should-not-discover child '("xref-definitions"))))

  :doc "a default agent of a default agent inherits the same catalog"
  (test-niwa-agent-runtime--with-delegator
      (test-niwa-agent-runtime--catalog-identities)
    (let* ((child (test-niwa-agent-runtime--spawn
                   (niwa-agent-default) "/root/helper"))
           (grandchild (with-current-buffer child
                         (test-niwa-agent-runtime--spawn
                          (niwa-agent-default) "/root/helper/sub"))))
      (test-niwa-agent-runtime--should-discover
       grandchild (test-niwa-agent-runtime--catalog-names))))

  :doc "a retained follow-up and a cold restore keep the inherited catalog"
  (test-niwa-agent-runtime--with-delegator
      (test-niwa-agent-runtime--catalog-identities)
    (let* ((child (test-niwa-agent-runtime--spawn
                   (niwa-agent-default) "/root/helper"))
           (configuration
            (niwa-agent-invocation-frozen-configuration
             (buffer-local-value 'niwa--agent-invocation child)))
           (restored
            (niwa-agent-persistence--decode-configuration
             (car (read-from-string
                   (prin1-to-string
                    (niwa-agent-persistence--encode-configuration
                     configuration))))
             "default")))
      ;; Neither continuation may fall back to the delegator's live catalog.
      (setf (niwa-session-tool-catalog niwa--session) nil)
      ;; Nor may a specialist registered and catalogued after freezing appear.
      (niwa-tool-register
       (niwa-tool--create :name "LateProbe" :category "user-tools"
                             :summary "Late probe" :description "Late contract"))
      (push (cons (list "user-tools" "LateProbe") "late")
            (niwa-session-tool-catalog niwa--session))
      (test-niwa-agent-runtime--should-discover
       (test-niwa-agent-runtime--spawn nil "/root/helper" configuration)
       (test-niwa-agent-runtime--catalog-names))
      (test-niwa-agent-runtime--should-discover
       (test-niwa-agent-runtime--spawn nil "/root/helper" restored)
       (test-niwa-agent-runtime--catalog-names))
      (dolist (continued
               (list (test-niwa-agent-runtime--spawn
                      nil "/root/helper" configuration)
                     (test-niwa-agent-runtime--spawn
                      nil "/root/helper" restored)))
        (test-niwa-agent-runtime--should-not-discover
         continued '("user-tools/LateProbe")))))

  :doc "a named role keeps its own specialists, not its delegator's"
  (test-niwa-agent-runtime--with-delegator
      (test-niwa-agent-runtime--catalog-identities)
    (let ((child (test-niwa-agent-runtime--spawn
                  (test-niwa-agent-runtime--named-role) "/root/named")))
      (should (test-niwa-agent-runtime--native-p child "send-message"))
      (test-niwa-agent-runtime--should-discover
       child '("imenu") 'native)
      (test-niwa-agent-runtime--should-not-discover
       child (list "user-tools/ConfiguredProbe"
                    (test-niwa-agent-runtime--mcp-name)))))

  :doc "a default agent of a narrower delegator never gains the root catalog"
  (test-niwa-agent-runtime--with-delegator
      (test-niwa-agent-runtime--catalog-identities)
    (let* ((named (test-niwa-agent-runtime--spawn
                   (test-niwa-agent-runtime--named-role) "/root/named"))
           (grandchild (with-current-buffer named
                         (test-niwa-agent-runtime--spawn
                          (niwa-agent-default) "/root/named/helper"))))
      ;; The named delegator's native send-message is inherited natively.
      (should (test-niwa-agent-runtime--native-p grandchild "send-message"))
      (test-niwa-agent-runtime--should-discover
       grandchild '("imenu") 'native)
      (test-niwa-agent-runtime--should-not-discover
       grandchild (list "user-tools/ConfiguredProbe"
                    (test-niwa-agent-runtime--mcp-name)))))

  :doc "a default agent inherits only what its delegator's request may call"
  (dolist (restricted '(some none))
    (ert-info ((format "request allows %s" restricted))
      (test-niwa-agent-runtime--with-delegator
          (test-niwa-agent-runtime--catalog-identities)
        (let ((allowed (and (eq restricted 'some)
                            (list "send-message"
                                  (test-niwa-agent-runtime--mcp-name)))))
        ;; A skill's allowed-tools restricts the request, not the catalog.
        (setq-local niwa--current-request
                    (niwa-request--create :bridge-tools allowed))
        (let ((child (test-niwa-agent-runtime--spawn
                      (niwa-agent-default) "/root/helper")))
          (test-niwa-agent-runtime--should-discover child allowed)
          ;; A restricted request grants no native send-message either.
          (should (eq (eq restricted 'some)
                      (and (test-niwa-agent-runtime--native-p child "send-message")
                           t)))
          (test-niwa-agent-runtime--should-not-discover
           child (cl-set-difference (test-niwa-agent-runtime--catalog-names)
                                    allowed :test #'equal)))))))

  :doc "a default agent inherits its delegator's catalog, not a bound sibling's"
  ;; Asynchronous hook callbacks restore the delegator's buffer while another
  ;; agent's engine may still be dynamically bound.
  (dolist (shape '(empty-sibling broader-sibling))
    (ert-info ((format "%s" shape))
      (test-niwa-agent-runtime--with-delegator
          (if (eq shape 'empty-sibling)
              (test-niwa-agent-runtime--catalog-identities)
            (list '("niwa" "send-message")))
        (let* ((sibling
                (niwa-agent-invocation--create
                 :path "/root/sibling"
                 :tool-catalog
                 (and (eq shape 'broader-sibling)
                      (mapcar (lambda (identity) (cons identity "sibling"))
                              (cons '("niwa" "xref-definitions")
                                    (test-niwa-agent-runtime--catalog-identities))))))
               (child
                (let ((niwa-tools--current-engine
                       (gptel-make-fsm
                        :info (list :niwa-agent-invocation sibling))))
                  (test-niwa-agent-runtime--spawn
                   (niwa-agent-default) "/root/helper"))))
          (if (eq shape 'empty-sibling)
              (test-niwa-agent-runtime--should-discover
               child (test-niwa-agent-runtime--catalog-names))
            (test-niwa-agent-runtime--should-discover child '("send-message"))
            (test-niwa-agent-runtime--should-not-discover
             child (cons "xref-definitions"
                         (cdr (test-niwa-agent-runtime--catalog-names)))))))))

  :doc "an agent delegator's own catalog and request decide, not a bound sibling's"
  (test-niwa-agent-runtime--with-delegator
      (test-niwa-agent-runtime--catalog-identities)
    (let* ((child (test-niwa-agent-runtime--spawn
                   (niwa-agent-default) "/root/helper"))
           (allowed (list "send-message" (test-niwa-agent-runtime--mcp-name)))
           (sibling
            (niwa-agent-invocation--create
             :path "/root/sibling"
             :tool-catalog
             (mapcar (lambda (identity) (cons identity "sibling"))
                     (cons '("niwa" "xref-definitions")
                           (test-niwa-agent-runtime--catalog-identities)))))
           (grandchild
            (with-current-buffer child
              ;; The delegating agent's own request restricts what it may call.
              ;; It also allows xref-definitions, which only the sibling has, so a
              ;; sibling leak would show.
              (setq-local niwa--current-request
                          (niwa-request--create
                           :bridge-tools (cons "xref-definitions" allowed)))
              (let ((niwa-tools--current-engine
                     (gptel-make-fsm
                      :info (list :niwa-agent-invocation sibling))))
                (test-niwa-agent-runtime--spawn
                 (niwa-agent-default) "/root/helper/sub")))))
      (test-niwa-agent-runtime--should-discover grandchild allowed)
      (test-niwa-agent-runtime--should-not-discover
       grandchild '("xref-definitions" "imenu" "user-tools/ConfiguredProbe"))))

  :doc "a default agent of an empty delegator stays empty as the root grows"
  (test-niwa-agent-runtime--with-delegator nil
    (let ((child (test-niwa-agent-runtime--spawn
                  (niwa-agent-default) "/root/helper")))
      (setf (niwa-session-tool-catalog niwa--session)
            (mapcar (lambda (identity) (cons identity "late"))
                    (test-niwa-agent-runtime--catalog-identities)))
      (let ((grandchild (with-current-buffer child
                          (test-niwa-agent-runtime--spawn
                           (niwa-agent-default) "/root/helper/sub"))))
        (dolist (buffer (list child grandchild))
          (test-niwa-agent-runtime--should-not-discover
           buffer (cons "xref-definitions"
                        (test-niwa-agent-runtime--catalog-names))))))))

(defun test-niwa-agent-runtime--continuation-fixture (body)
  "Run BODY with a retained child in a durable session."
  (test-niwa-publication-async--fixture
   (lambda (session parent)
     (let* ((child (generate-new-buffer " *execution-child*"))
            (invocation (niwa-agent-runtime-test--invocation child))
            (record (niwa-agent-record--create
                     :id "explorer--test" :role "explorer"
                     :path "/root/explore" :parent-path "/root"
                     :conversation-buffer child :activity 'running :invocation invocation)))
       (setf (niwa-agent-invocation-parent-session invocation) session
             (niwa-agent-invocation-parent-data-buffer invocation) parent
             (niwa-session-agent-registry session) (list (cons "/root/explore" record))
             (niwa-agent-invocation-frozen-configuration invocation)
             (niwa-agent-exec-freeze-configuration
              "explorer" invocation (list :backend gptel-backend :model gptel-model))
             (niwa-agent-record-configuration record)
             (niwa-agent-invocation-frozen-configuration invocation))
       (with-current-buffer child
         (org-mode)
         (setq-local niwa--session session niwa--agent-invocation invocation)
         (niwa-agent-runtime--setup-transcript invocation child)
         (insert "* Agent Task: explore\n\n" (propertize "Held answer" 'gptel 'response) "\n"))
       (setf (niwa-agent-record-conversation-location record)
             (niwa-agent-invocation-transcript-relative-path invocation))
       (funcall body session invocation record)))))

(defun test-niwa-agent-runtime--spawn-helper (invocation &optional handler)
  "Start a child of INVOCATION with result HANDLER, stubbing provider launch."
  (with-current-buffer (niwa-agent-invocation-buffer invocation)
    (let (outcome)
      (cl-letf (((symbol-function 'niwa-agent-exec-run) (lambda (&rest _) t)))
        (niwa-agent-control-spawn
         niwa--session "helper" "Investigate this."
         (lambda (value) (setq outcome value))
         :agent (niwa-agent-runtime-test--agent) :result-handler handler))
      (should (eq 'success (plist-get outcome :outcome)))
      (niwa-agent-record-invocation (plist-get outcome :record)))))

(niwa-deftest niwa-agent-runtime-offer-continuation (:quiet t)
  ,test
  (test)
  :doc "offers coalesce and release cancels even as turn-count changes"
  (with-temp-buffer
    (let ((niwa-transport--enabled-p t)
          (niwa-transport--pending (make-hash-table :test #'equal))
          (invocation (niwa-agent-runtime-test--invocation)))
      (setf (niwa-agent-invocation-parent-session invocation)
            (niwa-session--create :root-buffer (current-buffer))
            (niwa-agent-invocation-runtime-pending-response invocation) "Waiting")
      (unwind-protect
          (progn
            (niwa-agent-runtime-offer-continuation invocation)
            (cl-incf (niwa-agent-invocation-turn-count invocation))
            (niwa-agent-runtime-offer-continuation invocation)
            (should (= 1 (hash-table-count niwa-transport--pending)))
            (cl-incf (niwa-agent-invocation-turn-count invocation))
            (niwa-agent-runtime-release-turn invocation)
            (should (hash-table-empty-p niwa-transport--pending)))
        (niwa-transport-cancel-pending))))

  :doc "a sub-agent RESULT either side of the answer continues the same turn"
  (dolist (answer-first '(t nil))
    (test-niwa-agent-runtime--continuation-fixture
     (lambda (session invocation record)
       (let ((helper (test-niwa-agent-runtime--spawn-helper invocation)) started)
         (cl-letf (((symbol-function 'niwa-agent-exec-run)
                    (lambda (_callback _role _task inv _buffer) (push inv started))))
           (when answer-first
             (niwa-agent-runtime--handle-provider-result invocation "Waiting for helper")
             (should (eq 'waiting (niwa-agent-record-activity record)))
             (should-not (niwa-session-messages session)))
           (niwa-agent-runtime--handle-provider-result helper "Evidence")
           (niwa-session-publication-barrier session)
           (unless answer-first
             (niwa-agent-runtime--handle-provider-result invocation "Waiting for helper"))
           (test-niwa-publication-async--wait (lambda () started))
           (should (equal (list invocation) started))
           (should (eq 'running (niwa-agent-record-activity record)))
           (should-not (niwa-session-messages session))
           (let ((mail (niwa-agent-control-context-mailbox invocation)))
             (should (equal '("Evidence") (mapcar (lambda (m) (plist-get m :payload)) mail)))
             (should-not (plist-get (car mail) :wake))
             (niwa-agent-control-acknowledge-mail invocation mail))
           (niwa-agent-runtime--handle-provider-result invocation "Verified")
           (niwa-session-publication-barrier session)
           (should (equal '("Verified") (mapcar (lambda (m) (plist-get m :payload))
                                                (test-niwa-publication-async--restored-mail session)))))))))

  :doc "a consumed RESULT settles without an extra sample, even after parking"
  (dolist (case '(workflow received))
    (test-niwa-agent-runtime--continuation-fixture
     (lambda (session invocation record)
       (let* (received started
              (helper (test-niwa-agent-runtime--spawn-helper
                       invocation (and (eq case 'workflow) (lambda (m) (setq received m))))))
         (cl-letf (((symbol-function 'niwa-agent-exec-run) (lambda (&rest _) (setq started t))))
           (if (eq case 'workflow)
               (progn
                 (niwa-agent-runtime--handle-provider-result invocation "Done")
                 (should (eq 'waiting (niwa-agent-record-activity record)))
                 (niwa-agent-runtime--handle-provider-result helper "Evidence"))
             (niwa-agent-runtime--handle-provider-result helper "Evidence")
             (niwa-session-publication-barrier session)
             (setq received (car (niwa-agent-control-context-mailbox invocation)))
             (niwa-agent-control-acknowledge-mail invocation (list received))
             (niwa-agent-runtime--handle-provider-result invocation "Done"))
           (test-niwa-publication-async--wait
            (lambda () (or started (niwa-agent-invocation-runtime-settled-p invocation))))
           (should-not started)
           (should (equal "Evidence" (plist-get received :payload)))
           (should-not (niwa-agent-record-mailbox record))
           (should (equal "Done" (niwa-agent-record-settled-result record))))))))

  :doc "ordinary mail during the final answer continues even without live work"
  (test-niwa-agent-runtime--continuation-fixture
   (lambda (session invocation record)
     (let (started)
       (cl-letf (((symbol-function 'niwa-agent-exec-run)
                  (lambda (_callback _role _task inv _buffer) (push inv started))))
         (niwa-agent-control-send-message session "/root/explore" "Check this too")
         (niwa-agent-runtime--handle-provider-result invocation "Not final")
         (should (eq 'waiting (niwa-agent-record-activity record)))
         (test-niwa-publication-async--wait (lambda () started))
         (should (equal (list invocation) started))
         (should-not (niwa-session-messages session))
         (should (equal "Check this too" (plist-get (car (niwa-agent-record-mailbox record)) :payload)))
         ;; A missing provider receipt retains the unread mail without a loop.
         (niwa-agent-runtime--handle-provider-result invocation "Checked")
         (should (eq 'idle (niwa-agent-record-activity record)))
         (should-not (niwa-agent-control--waking-records record))
         (should (niwa-agent-record-mailbox record))))))

  :doc "a forced end with an active helper preserves descendant cleanup"
  (test-niwa-agent-runtime--continuation-fixture
   (lambda (session invocation record)
     (let ((helper (test-niwa-agent-runtime--spawn-helper invocation)))
       (setf (niwa-agent-max-turns (niwa-agent-invocation-agent invocation)) 1
             (niwa-agent-invocation-turn-count invocation) 1)
       (niwa-agent-runtime--handle-provider-result invocation "Reached limit")
       (niwa-session-publication-barrier session)
       (should (eq 'idle (niwa-agent-record-activity record)))
       (should-not (niwa-agent-invocation-runtime-settled-p helper))
       (niwa-agent-control-acknowledge-mail session (niwa-agent-control-context-mailbox session))
       (test-niwa-publication-async--wait (lambda () (niwa-agent-invocation-runtime-settled-p helper)))
       (let ((result (car (niwa-agent-record-mailbox record))))
         (should (eq 'interrupted (plist-get result :outcome)))
         (should (plist-get result :held))
         (should-not (plist-get result :wake)))))))

(niwa-deftest niwa-agent-runtime-turn-usage ()
  ,test
  (test)
  :doc "incomplete counters on the last request cannot report a partial total"
  (let ((invocation (niwa-agent-runtime-test--invocation)))
    (setf (niwa-agent-invocation-runtime-prior-usage invocation) 25)
    (dolist (info '((:niwa-usage-incomplete t)
                    (:tokens-full (:input 4))
                    (:tokens-full (:input 4 :output 0) :niwa-usage-incomplete t)
                    (:tokens-full (:input 4 :output 0) :niwa-usage-pending t)))
      (setf (niwa-engine-info invocation) info)
      (should-not (niwa-agent-runtime-turn-usage invocation)))
    (setf (niwa-engine-info invocation) '(:tokens-full (:input 4 :output 0)))
    (should (= 29 (niwa-agent-runtime-turn-usage invocation)))))

(niwa-deftest niwa-agent-runtime-queue-execution-completion (:quiet t)
  ,test
  (test)
  :doc "committed output on either side of the answer enters the next gptel request"
  (dolist (answer-first '(nil t))
    (let* ((gptel--known-backends nil)
           (gptel-backend (gptel-make-openai-oauth "Execution Codex"))
           (gptel-model 'gpt-5.5)
           (gptel--openai-oauth-token-file (make-temp-file "execution-token-")))
      (unwind-protect
          (progn
            (with-temp-file gptel--openai-oauth-token-file
              (prin1 (list :access_token "current" :expires_at (+ (float-time) 3600))
                     (current-buffer)))
            (test-niwa-agent-runtime--continuation-fixture
             (lambda (session invocation record)
               (let ((live t) sent acks)
                 (setf (niwa-agent-invocation-runtime-fsm invocation)
                       (gptel-make-fsm :info (list :tokens-full '(:input 20 :output 5))))
                 (cl-letf (((symbol-function 'niwa-agent-runtime--execution-live-p)
                            (lambda (_) live))
                           ((symbol-function 'gptel--handle-wait)
                            (lambda (fsm) (push (copy-tree (plist-get (gptel-fsm-info fsm) :data)) sent))))
                   (when answer-first
                     (niwa-agent-runtime--handle-provider-result invocation "Held answer")
                     (should (eq 'waiting (niwa-agent-record-activity record))))
                   ;; Hold the gate while both completions arrive.  Neither a
                   ;; staged nor an acknowledged record may start a request inline.
                   (setf (niwa-session-publication-preparations session) (list (cons #'ignore nil)))
                   (dolist (id '("e1" "e2"))
                     (should (eq 'pending
                                 (niwa-agent-runtime-queue-execution-completion
                                  invocation "/root/explore" (concat "OUTPUT-" id) id t
                                  '(:termination "exited")
                                  (lambda (success error) (push (list success error) acks))))))
                   (should-not acks)
                   (should-not sent)
                   (niwa-session-publication-barrier session)
                   (should (equal '((t nil) (t nil)) acks))
                   (should-not (niwa-session-messages session))
                   (unless answer-first
                     (setq live nil)
                     (niwa-agent-runtime--handle-provider-result invocation "Held answer")
                     (should (eq 'waiting (niwa-agent-record-activity record)))
                     (should-not sent))
                   (test-niwa-publication-async--wait
                    (lambda () (or sent (niwa-agent-invocation-runtime-settled-p invocation))))
                   (ert-info ((format "%S" (niwa-agent-record-settled-result record)))
                     (should (= 1 (length sent))))
                   (let ((input (format "%S" (plist-get (car sent) :input))))
                     (should (< (string-search "Held answer" input)
                                (string-search "New messages follow" input)
                                (string-search "OUTPUT-e1" input)
                                (string-search "OUTPUT-e2" input))))
                   (should (eq invocation (niwa-agent-record-invocation record)))
                   (should (eq 'running (niwa-agent-record-activity record)))
                   (should-not (niwa-agent-record-mailbox record))
                   ;; An empty continuation cannot promote the held answer.
                   (should-not (niwa-agent-conversation-final-response invocation))
                   (when answer-first
                     ;; A sibling still running did not delay this request;
                     ;; a second interim answer waits on it in the same slot.
                     (niwa-agent-runtime--handle-provider-result invocation "One more")
                     (should (eq 'waiting (niwa-agent-record-activity record)))
                     (should-not (niwa-session-messages session))
                     (setq live nil)
                     (niwa-agent-runtime-queue-execution-completion
                      invocation "/root/explore" "OUTPUT-e3" "e3" t)
                     (test-niwa-publication-async--wait (lambda () (= (length sent) 2)))
                     (should (string-search "OUTPUT-e3" (format "%S" (plist-get (car sent) :input))))
                     (should (eq 'running (niwa-agent-record-activity record))))
                   (setf (niwa-engine-info invocation)
                         (plist-put (niwa-engine-info invocation) :tokens-full '(:input 10 :output 2)))
                   (niwa-agent-runtime--handle-provider-result invocation "Reviewed answer")
                   (niwa-session-publication-barrier session)
                   (let ((mail (test-niwa-publication-async--restored-mail session)))
                     (should (equal '(RESULT) (mapcar (lambda (m) (plist-get m :type)) mail)))
                     (should (equal "Reviewed answer" (plist-get (car mail) :payload))))
                   (let ((result (car (niwa-session-messages session))))
                     (if answer-first
                         ;; The middle request reported no usage.
                         (should-not (plist-member result :usage))
                       (should (= 37 (plist-get result :usage))))))))))
        (delete-file gptel--openai-oauth-token-file))))

  :doc "stopped or observed output and forced ends drain without a new request"
  (dolist (case '(stopped observed limit hook))
    (test-niwa-agent-runtime--continuation-fixture
     (lambda (session invocation record)
       (let ((live t) started)
         (cl-letf (((symbol-function 'niwa-agent-runtime--execution-live-p) (lambda (_) live))
                   ((symbol-function 'niwa-agent-exec-run) (lambda (&rest _) (setq started t))))
           (pcase case
             ('limit (setf (niwa-agent-max-turns (niwa-agent-invocation-agent invocation)) 1
                           (niwa-agent-invocation-turn-count invocation) 1))
             ('hook (setf (niwa-engine-info invocation) '(:niwa-end-turn hook-stop))))
           (unless (eq case 'observed)
             (niwa-agent-runtime--handle-provider-result invocation "Held answer")
             (should (eq 'waiting (niwa-agent-record-activity record))))
           (setq live nil)
           (niwa-agent-runtime-queue-execution-completion
            invocation "/root/explore" "Unreviewed" "e1" (not (eq case 'stopped))
            '(:description "A command"))
           (niwa-session-publication-barrier session)
           (when (eq case 'observed)
             (niwa-agent-control-clear-wake session "/root/explore" "e1")
             (niwa-agent-runtime--handle-provider-result invocation "Held answer"))
           (test-niwa-publication-async--wait
            (lambda () (or started (niwa-agent-invocation-runtime-settled-p invocation))))
           (should-not started)
           (let ((mail (test-niwa-publication-async--restored-mail session)))
             (should (equal '(RESULT EXECUTION) (mapcar (lambda (m) (plist-get m :type)) mail)))
             (should (equal '("Held answer" "Unreviewed") (mapcar (lambda (m) (plist-get m :payload)) mail)))
             (should (equal '(:description "A command") (plist-get (cadr mail) :meta))))
           (should-not (niwa-agent-record-mailbox record)))))))

  :doc "a queued continuation cannot outlive an interrupt or superseding invocation"
  (dolist (case '(interrupt supersede fence))
    (test-niwa-agent-runtime--continuation-fixture
     (lambda (session invocation record)
       (let (started)
         (cl-letf (((symbol-function 'niwa-agent-exec-run) (lambda (&rest _) (setq started t))))
           (niwa-agent-runtime-queue-execution-completion invocation "/root/explore" "Output" "e1" t)
           (niwa-session-publication-barrier session)
           (niwa-agent-runtime--handle-provider-result invocation "Held answer")
           (should (eq 'waiting (niwa-agent-record-activity record)))
           (pcase case
             ('interrupt (niwa-agent-runtime-interrupt invocation "stop"))
             ('supersede (setf (niwa-agent-record-invocation record) (niwa-agent-runtime-test--invocation)))
             ('fence (setf (niwa-agent-invocation-ownership-epoch invocation) 1
                           (niwa-session-ownership-epoch session) 2)))
           (test-niwa-publication-async--wait
            (lambda ()
              (not (gethash (niwa-agent-invocation-runtime-continuation-key invocation)
                            niwa-transport--pending))))
           (should-not started)
           (when (eq case 'interrupt)
             (should (eq 'interrupted (niwa-agent-record-settled-outcome record)))))))))

  :doc "a failed launch settles once; its output is not lost"
  (test-niwa-agent-runtime--continuation-fixture
   (lambda (session invocation record)
     (cl-letf (((symbol-function 'niwa-agent-exec-run) (lambda (&rest _) (error "Launch failed"))))
       (niwa-agent-runtime-queue-execution-completion invocation "/root/explore" "Output" "e1" t)
       (niwa-session-publication-barrier session)
       (niwa-agent-runtime--handle-provider-result invocation "Held answer")
       (test-niwa-publication-async--wait (lambda () (niwa-agent-invocation-runtime-settled-p invocation)))
       (should (eq 'errored (niwa-agent-record-settled-outcome record)))
       (should (equal "Launch failed" (niwa-agent-record-settled-result record)))
       (should (equal '(RESULT EXECUTION) (mapcar (lambda (m) (plist-get m :type))
                                                  (test-niwa-publication-async--restored-mail session)))))))

  :doc "the active agent never forwards or reawakens for output it already read"
  (test-niwa-agent-runtime--continuation-fixture
   (lambda (session invocation _record)
     (niwa-agent-runtime-queue-execution-completion invocation "/root/explore" "Output" "e1" t)
     (niwa-session-publication-barrier session)
     (should (niwa-agent-control-context-mailbox invocation))
     (niwa-agent-control-clear-context-mailbox invocation)
     (niwa-agent-runtime--handle-provider-result invocation "Agent answer")
     (should (equal '(RESULT) (mapcar (lambda (msg) (plist-get msg :type))
                                     (niwa-agent-control-context-mailbox session))))))

  :doc "a rejected completion acknowledges failure once and returns nil"
  (let ((invocation (niwa-agent-runtime-test--invocation)) acks)
    (should-not
     (niwa-agent-runtime-queue-execution-completion
      invocation "/root/other" "wrong owner" "e1" t nil
      (lambda (success error) (push (list success error) acks))))
    (should (equal '((nil "Execution owner no longer accepts results")) acks)))

  :doc "a failed delivery keeps the real producer's spool for publication retry"
  (test-niwa-agent-runtime--continuation-fixture
   (lambda (session invocation record)
     (let* ((root (niwa-workspace-root (niwa-session-workspace session)))
            (go (file-name-concat root "release"))
            (submit (symbol-function 'niwa-session-publication-submit))
            (fail t) acks execution id resumed
            (niwa-execution-mailbox-delivery-function
             (lambda (event context ack)
               (niwa-tool-exec-handle-execution-event
                event context
                (lambda (success error)
                  (push (list success error) acks)
                  (funcall ack success error))))))
       (unwind-protect
           (cl-letf (((symbol-function 'niwa-session-publication-submit)
                      (lambda (owner prepare acknowledge &rest args)
                        (if (and fail (car args))
                            (funcall acknowledge nil "Injected publication failure")
                          (apply submit owner prepare acknowledge args))))
                     ((symbol-function 'niwa-agent-exec-run)
                      (lambda (callback &rest _) (setq resumed callback))))
             (let ((initial (test-niwa-execution--start-managed
                             session root
                             (list "sh" "-c" "while [ ! -e \"$1\" ]; do sleep .02; done; printf RETAIN-ME"
                                   "wait" go)
                             :owner "/root/explore" :owner-context invocation)))
               (setq id (plist-get (plist-get initial :facts) :execution-id)
                     execution (niwa-execution--owned-yielded-record session "/root/explore" id)))
             (niwa-agent-runtime--handle-provider-result invocation "Held answer")
             (write-region "go" nil go nil 'silent)
             (test-niwa-execution--wait (lambda () acks))
             (should (equal '((nil "Injected publication failure")) acks))
             (should-not (niwa-execution--record-delivery-state execution))
             (should-not (niwa-execution--record-delivery-pending-p execution))
             (should-not (niwa-execution--record-retire-timer execution))
             (should (file-exists-p (niwa-execution--spool-path execution)))
             (should (equal "RETAIN-ME" (niwa-execution--read-output execution)))
             (should (= 0 (niwa-execution--record-read-offset execution)))
             (should-not (niwa-agent-record-mailbox record))
             (should-not (test-niwa-publication-async--restored-mail session))
             (should-not resumed)
             (setq fail nil)
             (should (niwa-session-publication-retry session))
             (niwa-session-publication-barrier session)
             (test-niwa-execution--wait (lambda () resumed))
             (should (equal '((t nil) (nil "Injected publication failure")) acks))
             (should (timerp (niwa-execution--record-retire-timer execution)))
             ;; A provider that did not acknowledge the mail must not wake
             ;; itself in a loop.  The unread result goes to its parent once.
             (funcall resumed "Reviewed")
             (niwa-session-publication-barrier session)
             (let ((mail (test-niwa-publication-async--restored-mail session)))
               (should (equal '(RESULT EXECUTION) (mapcar (lambda (m) (plist-get m :type)) mail)))
               (should (string-match-p "RETAIN-ME" (plist-get (cadr mail) :payload))))
             (should (= 2 (length acks))))
         (niwa-execution-teardown-session session))))))

(defun test-niwa-agent-runtime--terminal-settlement-events (artifact-p)
  "Return a local portable session's terminal persistence events.
ARTIFACT-P selects whether its sidecar counts as committed."
  (let* ((save-path
          (file-name-as-directory
           (make-temp-file "niwa-agent-terminal-" t)))
         (parent (generate-new-buffer " *agent-terminal-parent*"))
         (child (generate-new-buffer " *agent-terminal-child*"))
         (target 'local-target)
         (session
          (niwa-session--create
           :name "main" :execution-target target :save-path save-path
           :authority-mode 'portable))
         (invocation (niwa-agent-runtime-test--invocation child))
         events)
    (unwind-protect
        (progn
          ;; Keep the materialized cache opposite to the authoritative
          ;; publication membership so this test detects fixed-path reads.
          (unless artifact-p
            (write-region
             "(:poisoned-cache t)" nil
             (file-name-concat save-path "session.meta.eld") nil 'silent))
          (setf (niwa-agent-invocation-parent-session invocation) session
                (niwa-agent-invocation-parent-data-buffer invocation) parent
                (niwa-agent-invocation-transcript-relative-path invocation)
                "agents/explorer.chat.org")
          (cl-letf (((symbol-function 'niwa-agent-control--stage-invocation)
                     (lambda (&rest _)
                       (push (list 'callback
                                   niwa-agent-control--suppress-persistence)
                             events)
                       (when niwa-agent-control--suppress-persistence
                         (cons (lambda () (push 'rollback events))
                               (lambda () (push 'delivery events))))))
                    ((symbol-function
                      'niwa-session-artifacts-artifact-present-p)
                     (lambda (seen-session logical)
                       (push (list 'presence logical) events)
                       (and (eq seen-session session)
                            (equal logical "session.meta.eld")
                            artifact-p)))
                    ((symbol-function 'niwa-agent-runtime--finalize)
                     (lambda (inv status &optional _token)
                       (push
                        (list 'finalize
                              niwa-agent-runtime--defer-terminal-publication-p)
                        events)
                       (setf (niwa-agent-invocation-transcript-status inv)
                             status)))
                    ((symbol-function
                      'niwa-session-artifacts-publish-agent-terminal-state)
                     (lambda (&rest _)
                       (push 'publication events)
                       t))
                    ((symbol-function
                      'niwa-agent-control-commit-session)
                     (lambda (_session &optional _token)
                       (push 'commit events)
                       t)))
            (niwa-agent-control-settle invocation "finished"))
          (nreverse events))
      (kill-buffer child)
      (kill-buffer parent)
      (delete-directory save-path t))))

(niwa-deftest niwa-agent-runtime--handle-provider-result (:quiet t)
  ,test
  (test)
  :doc "regression: a failed terminal publication is retried once; a second failure is reported"
  (dolist (failures '(1 2))
    (test-niwa-publication-async--fixture
     (lambda (session parent)
       (let* ((child (generate-new-buffer " *provider-result-retry*"))
              (invocation (niwa-agent-runtime-test--invocation child))
              (record (niwa-agent-record--create
                       :id "explorer--test" :role "explorer"
                       :path "/root/explore" :parent-path "/root"
                       :activity 'running :invocation invocation))
              (publisher (symbol-function
                          'niwa-session-artifacts-publish-agent-terminal-state))
              (left failures) (attempts 0) signalled warnings)
         (setf (niwa-agent-invocation-parent-session invocation) session
               (niwa-agent-invocation-parent-data-buffer invocation) parent
               (niwa-session-agent-registry session)
               (list (cons "/root/explore" record))
               (niwa-agent-invocation-frozen-configuration invocation)
               (with-current-buffer parent
                 (niwa-agent-exec-freeze-configuration
                  "explorer" invocation
                  (list :backend gptel-backend :model gptel-model)))
               (niwa-agent-record-configuration record)
               (niwa-agent-invocation-frozen-configuration invocation))
         (with-current-buffer child
           (org-mode)
           (setq-local niwa--session session niwa--agent-invocation invocation)
           (niwa-agent-runtime--setup-transcript invocation child)
           (insert "* Agent Task: explore\n\nAgent answer\n"))
         (setf (niwa-agent-record-conversation-location record)
               (niwa-agent-invocation-transcript-relative-path invocation))
         (cl-letf (((symbol-function 'niwa-agent-runtime--execution-live-p) #'ignore)
                   ((symbol-function
                     'niwa-session-artifacts-publish-agent-terminal-state)
                    (lambda (&rest args)
                      (cl-incf attempts)
                      (when (> left 0)
                        (cl-decf left)
                        (error "Injected sidecar write failure"))
                      (apply publisher args)))
                   ((symbol-function 'display-warning)
                    (lambda (_type message &rest _) (push message warnings))))
           (condition-case err
               (niwa-agent-runtime--handle-provider-result invocation "Agent answer")
             (error (setq signalled (error-message-string err))))
           ;; The provider callback still reports the failure it saw.
           (should (equal "Injected sidecar write failure" signalled))
           (should-not (niwa-agent-invocation-runtime-settled-p invocation))
           (test-niwa-publication-async--wait (lambda () (= 2 attempts)))
           (niwa-session-publication-barrier session)
           ;; Exactly one retry: nothing else is queued for this turn.
           (should-not (gethash (list 'agent-settle invocation)
                                niwa-transport--pending)))
         (if (= failures 1)
             (progn
               (should (niwa-agent-invocation-runtime-settled-p invocation))
               (should (eq 'idle (niwa-agent-record-activity record)))
               (should (equal '(RESULT)
                              (mapcar (lambda (mail) (plist-get mail :type))
                                      (test-niwa-publication-async--restored-mail
                                       session))))
               (should-not warnings))
           (should-not (niwa-agent-invocation-runtime-settled-p invocation))
           (should (eq 'running (niwa-agent-record-activity record)))
           (should-not (test-niwa-publication-async--restored-mail session))
           (should (cl-some (lambda (w) (string-match-p "Settlement retry of /root/explore failed" w))
                            warnings))
           ;; The adapter still owns its rejected handoff and retries the
           ;; same answer.  New mail must not reopen this finalized turn.
           (should (eq 'completed (niwa-agent-invocation-transcript-status invocation)))
           (niwa-agent-control-send-message session "/root/explore" "Follow-up")
           (should (niwa-agent-control-continuation-pending-p session "/root/explore"))
           (niwa-agent-runtime--handle-provider-result invocation "Agent answer")
           (should (niwa-agent-invocation-runtime-settled-p invocation))
           (should-not (gethash (niwa-agent-invocation-runtime-continuation-key invocation)
                                niwa-transport--pending))
           (should (equal "Agent answer" (niwa-agent-record-settled-result record)))
           (should (niwa-agent-control--waking-records record)))
         (should (= 2 attempts)))))))

(niwa-deftest niwa-agent-runtime--retry-settlement
  ()
  ,test
  (test)
  :doc "regression: a delayed retry for a replaced record leaves the successor turn intact"
  (test-niwa-publication-async--fixture
   (lambda (session parent)
     (let* ((child (generate-new-buffer " *stale-retry*"))
            (old (niwa-agent-runtime-test--invocation child))
            (record (niwa-agent-record--create
                     :id "explorer--test" :role "explorer"
                     :path "/root/explore" :parent-path "/root"
                     :activity 'running :invocation old))
            (root (niwa-workspace-root (niwa-session-workspace session)))
            (publisher (symbol-function
                        'niwa-session-artifacts-publish-agent-terminal-state))
            (fail t) (attempts 0) ended successor durable-before)
       (unwind-protect
           (progn
             (setf (niwa-agent-invocation-parent-session old) session
                   (niwa-agent-invocation-parent-data-buffer old) parent
                   (niwa-session-agent-registry session)
                   (list (cons "/root/explore" record))
                   (niwa-agent-invocation-frozen-configuration old)
                   (with-current-buffer parent
                     (niwa-agent-exec-freeze-configuration
                      "explorer" old (list :backend gptel-backend :model gptel-model)))
                   (niwa-agent-record-configuration record)
                   (niwa-agent-invocation-frozen-configuration old))
             (with-current-buffer child
               (org-mode)
               (setq-local niwa--session session niwa--agent-invocation old)
               (niwa-agent-runtime--setup-transcript old child)
               (insert "* Agent Task: explore\n\nOld answer\n"))
             (setf (niwa-agent-record-conversation-location record)
                   (niwa-agent-invocation-transcript-relative-path old))
             (cl-letf (((symbol-function 'niwa-agent-runtime--execution-live-p) #'ignore)
                       ((symbol-function
                         'niwa-session-artifacts-publish-agent-terminal-state)
                        (lambda (&rest args)
                          (cl-incf attempts)
                          (when fail (error "Injected sidecar write failure"))
                          (apply publisher args))))
               (should-error
                (niwa-agent-runtime--handle-provider-result old "Old answer"))
               (should (gethash (list 'agent-settle old) niwa-transport--pending))
               ;; Before the retry runs, a successor record and turn take the path.
               (setq fail nil
                     successor (niwa-agent-runtime-test--invocation child))
               (setf (niwa-agent-invocation-parent-session successor) session
                     (niwa-agent-invocation-parent-data-buffer successor) parent
                     (niwa-agent-invocation-transcript-relative-path successor)
                     (niwa-agent-invocation-transcript-relative-path old)
                     (niwa-session-agent-registry session)
                     (list (cons "/root/explore"
                                 (niwa-agent-record--create
                                  :id "explorer--test" :role "explorer"
                                  :path "/root/explore" :parent-path "/root"
                                  :activity 'running :invocation successor))))
               (with-current-buffer child
                 (setq-local niwa--agent-invocation successor)
                 (goto-char (point-max))
                 (insert "Successor work in progress\n"))
               ;; The failed attempt left no durable transcript; nil is a state too.
               (setq durable-before
                     (ignore-errors
                       (niwa-session-artifacts-read-artifact
                        session (niwa-agent-invocation-transcript-relative-path old) t)))
               (test-niwa-execution--start-managed
                session root (list "sh" "-c" "sleep 30")
                :owner "/root/explore" :owner-context successor)
               (should (niwa-execution-owner-live-p session "/root/explore"))
               (cl-letf (((symbol-function 'niwa-request-end)
                          (lambda (&rest _) (push (current-buffer) ended))))
                 (test-niwa-publication-async--wait
                  (lambda () (not (gethash (list 'agent-settle old)
                                           niwa-transport--pending))))
                 (niwa-session-publication-barrier session)))
             ;; The stale turn retired locally only.
             (should (niwa-agent-invocation-runtime-settled-p old))
             (should (= 1 attempts))
             (should-not ended)
             (should (niwa-execution-owner-live-p session "/root/explore"))
             (should-not (niwa-agent-invocation-runtime-settled-p successor))
             (should (eq successor (niwa-agent-record-invocation
                                    (cdr (assoc "/root/explore"
                                                (niwa-session-agent-registry session))))))
             (should (equal durable-before
                            (ignore-errors
                              (niwa-session-artifacts-read-artifact
                               session (niwa-agent-invocation-transcript-relative-path old) t))))
             (should-not (test-niwa-publication-async--mail session))
             (should-not (test-niwa-publication-async--restored-mail session)))
         (niwa-execution-teardown-session session))))))

(defun niwa-agent-runtime-test--retry-warning (failure)
  "Fail one settlement retry with FAILURE while publication stays pending.
Return non-nil when the retry warned."
  (let* ((buffer (generate-new-buffer " *pending-settlement*"))
         (invocation (niwa-agent-runtime-test--invocation buffer))
         (session (niwa-session--create))
         ran captured)
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-parent-session invocation) session
                (niwa-session-pending-publication session)
                '(:batches nil))
          (cl-letf (((symbol-function 'niwa-agent-control-settle)
                     (lambda (&rest _)
                       (setq ran t)
                       (signal (car failure) (cdr failure)))))
            (niwa-test--with-captured-diagnostics captured
              (niwa-agent-runtime--retry-settlement invocation "done" nil)
              (let ((deadline (+ (float-time) 2)))
                (while (and (not ran) (< (float-time) deadline))
                  (accept-process-output nil 0.02)))))
          (should ran)
          (string-match-p "Settlement retry" (or captured "")))
      (kill-buffer buffer))))

(niwa-deftest niwa-agent-runtime--retry-settlement/pending-publication ()
  ,test
  (test)
  :doc "a retry refused by pending publication does not repeat its warning"
  (should-not (niwa-agent-runtime-test--retry-warning
               '(niwa-session-publication-pending)))
  :doc "an independent failure while the same work stays pending still warns"
  (should (niwa-agent-runtime-test--retry-warning
           '(file-error "Injected settlement failure"))))

(niwa-deftest niwa-agent-runtime--setup-transcript
  ()
  ,test
  (test)
  :doc "allocates transcript names from authoritative artifact membership"
  (let* ((save-path
          (file-name-as-directory
           (make-temp-file "niwa-agent-allocation-" t)))
         (parent (generate-new-buffer " *agent-allocation-parent*"))
         (child (generate-new-buffer " *agent-allocation-child*"))
         (session (niwa-session--create :name "main" :save-path save-path))
         (invocation (niwa-agent-runtime-test--invocation child))
         (first "agents/explorer--2026-01-02T03-04-05--test.chat.org")
         (second "agents/explorer--2026-01-02T03-04-05--test-2.chat.org")
         (second-fixed (expand-file-name second save-path))
         checked recorded)
    (unwind-protect
        (progn
          (make-directory (file-name-directory second-fixed) t)
          ;; The first fixed cache is absent and the second is poisoned: only
          ;; artifact membership may decide which logical name is free.
          (write-region "poisoned cache" nil second-fixed nil 'silent)
          (setf (niwa-agent-invocation-parent-session invocation) session
                (niwa-agent-invocation-parent-data-buffer invocation) parent
                (niwa-agent-invocation-parent-turn invocation) 3)
          (with-current-buffer parent
            (setq-local niwa-session--read-only-mode nil))
          (cl-letf (((symbol-function 'format-time-string)
                     (lambda (&rest _) "2026-01-02T03-04-05"))
                    ((symbol-function
                      'niwa-session-persistence-shallow-ensure-files)
                     (lambda (&rest _) save-path))
                    ((symbol-function
                      'niwa-session-artifacts-artifact-present-p)
                     (lambda (seen-session logical)
                       (should (eq seen-session session))
                       (push logical checked)
                       (equal logical first)))
                    ((symbol-function
                      'niwa-session-persistence-record-running-transcript)
                     (lambda (_session entry) (setq recorded entry))))
            (niwa-agent-runtime--setup-transcript invocation child))
          (should (equal second
                         (niwa-agent-invocation-transcript-relative-path
                          invocation)))
          (should (equal second (plist-get (cdr recorded) :path)))
          (should-not (niwa-agent-invocation-persistence-failure invocation))
          (should (equal (list first second) (nreverse checked)))
          (with-current-buffer child
            (should (equal second-fixed buffer-file-name))
            ;; Visiting would otherwise rename it to the visible file name.
            (should (equal " *agent-allocation-child*" (buffer-name)))
            (should-not (equal "poisoned cache" (buffer-string)))))
      (dolist (buffer (list child parent))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)))
      (delete-directory save-path t)))

  :doc "records why no transcript was created instead of failing silently"
  (let* ((parent (generate-new-buffer " *agent-allocation-parent*"))
         (child (generate-new-buffer " *agent-allocation-child*"))
         (session (niwa-session--create :name "main"))
         (invocation (niwa-agent-runtime-test--invocation child))
         (reason (lambda ()
                   (niwa-agent-runtime--setup-transcript invocation child)
                   (niwa-agent-invocation-persistence-failure invocation))))
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-parent-session invocation) session
                (niwa-agent-invocation-parent-data-buffer invocation) parent)
          (with-current-buffer parent
            (setq-local niwa-session--read-only-mode t))
          (should (equal "transcript setup: parent session is read-only"
                         (funcall reason)))
          (with-current-buffer parent
            (setq-local niwa-session--read-only-mode nil))
          (let (message)
            (cl-letf (((symbol-function
                        'niwa-session-persistence-shallow-ensure-files)
                       (lambda (&rest _) (error "Lease is busy"))))
              (niwa-test--with-captured-diagnostics message
                (should (equal "transcript setup: Lease is busy"
                               (funcall reason)))))
            (should (string-search "Lease is busy" message)))
          (cl-letf (((symbol-function
                      'niwa-session-persistence-shallow-ensure-files)
                     #'ignore))
            (should (equal "transcript setup: session files could not be created"
                           (funcall reason))))
          (should-not (niwa-agent-invocation-transcript-relative-path
                       invocation)))
      (kill-buffer child)
      (kill-buffer parent))))

(niwa-deftest niwa-agent-runtime--release-settled-state ()
  ,test
  (test)
  :doc "drops the finished request payload but spares a newer turn's buffer state"
  (let ((buffer (generate-new-buffer " *agent-runtime-release*"))
        (old (niwa-agent-runtime-test--invocation))
        (new (niwa-agent-runtime-test--invocation)))
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-buffer old) buffer
                (niwa-agent-invocation-buffer new) buffer)
          (with-current-buffer buffer
            (setq-local niwa--agent-invocation old)
            (setq-local gptel--fsm-last
                        (gptel-make-fsm :info (list :data 'old-payload))))
          (niwa-agent-runtime--release-settled-state old)
          (with-current-buffer buffer
            (should-not (plist-get (gptel-fsm-info gptel--fsm-last) :data))
            ;; A retried settlement of OLD after NEW started there.
            (setq-local niwa--agent-invocation new)
            (setq-local gptel--fsm-last
                        (gptel-make-fsm :info (list :data 'new-payload))))
          (niwa-agent-runtime--release-settled-state old)
          (with-current-buffer buffer
            (should (eq 'new-payload
                        (plist-get (gptel-fsm-info gptel--fsm-last) :data)))))
      (kill-buffer buffer))))

(niwa-deftest niwa-agent-control-settle (:quiet t)
  ,test
  (test)
  :doc "successful retained-idle settlement closes owned tasks before parent RESULT"
  (let* ((session (niwa-session--create))
         (invocation (niwa-agent-runtime-test--invocation))
         (record (niwa-agent-record--create
                  :path "/root/explore" :parent-path "/root"
                  :activity 'running :invocation invocation)))
    (setf (niwa-session-agent-registry session)
          (list (cons "/root/explore" record))
          (niwa-agent-invocation-parent-session invocation) session)
    (with-temp-buffer
      (setq-local niwa--session session)
      (let ((niwa--agent-invocation invocation))
        (niwa-tool-task--handle-write
         '(:tasks [(:subject "Investigation" :status "in_progress")
                   (:subject "Verification")]
           :note "Checking")))
      (niwa-tool-task--handle-write
       '(:tasks [(:subject "Parent follow-up" :blockedBy [1 2])]))
      ;; Exercise the real runtime and control settlement, not a direct call
      ;; to task finalization.  Retained idle is the public completion state.
      (should (equal "Done" (niwa-agent-control-settle invocation "Done")))
      (should (eq 'idle (niwa-agent-record-activity record)))
      (should-not (niwa-agent-record-invocation record))
      (should (niwa-agent-invocation-runtime-settled-p invocation))
      (should (equal '(completed completed pending)
                     (mapcar #'niwa-task-status (niwa-session-tasks session))))
      (should-not (niwa-task-blocked-by (nth 2 (niwa-session-tasks session))))
      (should-not (niwa-session-task-status-notes session))
      (let ((message (car (niwa-agent-control-context-mailbox session))))
        (should (eq 'RESULT (plist-get message :type)))
        (should (equal "/root/explore" (plist-get message :sender)))
        (should (equal "Done" (plist-get message :payload))))))

  :doc "failed or interrupted retained-idle settlement keeps owned work recoverable"
  (dolist (status '(error aborted))
    (let* ((session (niwa-session--create))
           (invocation (niwa-agent-runtime-test--invocation))
           (record (niwa-agent-record--create
                    :path "/root/explore" :parent-path "/root"
                    :activity 'running :invocation invocation)))
      (setf (niwa-session-agent-registry session)
            (list (cons "/root/explore" record))
            (niwa-agent-invocation-parent-session invocation) session)
      (with-temp-buffer
        (setq-local niwa--session session)
        (let ((niwa--agent-invocation invocation))
          (niwa-tool-task--handle-write
           '(:tasks [(:subject "Unfinished investigation" :status "in_progress")]
             :note "Still checking")))
        (niwa-agent-control-settle
         invocation nil (list :niwa-agent-terminal-status status
                              :error-details "Injected failure"))
        (should (eq 'idle (niwa-agent-record-activity record)))
        (should (eq 'in-progress
                    (niwa-task-status (car (niwa-session-tasks session)))))
        (should (equal "Still checking"
                       (niwa-tool-task--status-note session "/root/explore")))
        (let ((message (car (niwa-agent-control-context-mailbox session))))
          (should (eq 'RESULT (plist-get message :type)))
          (should (equal "/root/explore" (plist-get message :sender)))
          (should (eq (if (eq status 'error) 'errored 'interrupted)
                      (plist-get message :outcome)))))))

  :doc "batches only materialized portable terminal state after registry update"
  (should
   (equal '((presence "session.meta.eld")
            (finalize t) (callback t) publication delivery)
          (test-niwa-agent-runtime--terminal-settlement-events t)))
  (should
   (equal '((presence "session.meta.eld")
            (finalize nil) (callback t) commit delivery)
          (test-niwa-agent-runtime--terminal-settlement-events nil)))

  :doc "a quit during portable publication rolls staged control state back"
  (let* ((session (niwa-session--create
                   :name "main" :save-path temporary-file-directory
                   :execution-target 'local :authority-mode 'portable))
         (invocation (niwa-agent-runtime-test--invocation))
         events)
    (setf (niwa-agent-invocation-parent-session invocation) session
          (niwa-agent-invocation-parent-data-buffer invocation)
          (current-buffer)
          (niwa-agent-invocation-buffer invocation) (current-buffer)
          (niwa-agent-invocation-transcript-relative-path invocation)
          "agents/test.chat.org")
    (cl-letf (((symbol-function 'niwa-agent-control--stage-invocation)
               (lambda (&rest _)
            (cons (lambda () (push 'rollback events))
                  (lambda () (push 'delivery events)))))
              ((symbol-function
                'niwa-session-artifacts-artifact-present-p)
               (lambda (&rest _) t))
              ((symbol-function 'niwa-agent-runtime--finalize) #'ignore)
              ((symbol-function
                'niwa-session-artifacts-publish-agent-terminal-state)
               (lambda (&rest _) (signal 'quit nil)))
              ((symbol-function 'niwa-agent-control--schedule-agent-wakes)
               (lambda (&rest _) (push 'finished events))))
      (should (equal '(quit)
                     (condition-case err
                         (progn (niwa-agent-control-settle invocation "done")
                                nil)
                       (quit err))))
      (should (equal '(rollback finished) (nreverse events)))))

  :doc "portable publication failure rolls staged control state back"
  (let* ((session (niwa-session--create
                   :name "main" :save-path temporary-file-directory
                   :execution-target 'local :authority-mode 'portable))
         (invocation (niwa-agent-runtime-test--invocation))
         events)
    (setf (niwa-agent-invocation-parent-session invocation) session
          (niwa-agent-invocation-parent-data-buffer invocation)
          (current-buffer)
          (niwa-agent-invocation-buffer invocation) (current-buffer)
          (niwa-agent-invocation-transcript-relative-path invocation)
          "agents/test.chat.org")
    (cl-letf (((symbol-function 'niwa-agent-control--stage-invocation)
               (lambda (&rest _)
            (push 'callback events)
            (cons (lambda () (push 'rollback events))
                  (lambda () (push 'delivery events)))))
              ((symbol-function
                'niwa-session-artifacts-artifact-present-p)
               (lambda (&rest _) t))
              ((symbol-function 'niwa-agent-runtime--finalize)
               (lambda (&rest _) (push 'finalize events)))
              ((symbol-function
                'niwa-session-artifacts-publish-agent-terminal-state)
               (lambda (&rest _)
                 (push 'publication events)
                 (error "Commit unavailable")))
              ((symbol-function 'niwa-agent-control--schedule-agent-wakes)
               (lambda (seen-session)
                 (should (eq session seen-session))
                 (push 'finished events))))
      (should-error
       (niwa-agent-control-settle invocation "finished"))
      ;; Even a failed settlement stops blocking new turns in the tree.
      (should (equal '(finalize callback publication rollback finished)
                     (nreverse events)))
      (should-not
       (niwa-agent-invocation-runtime-settled-p invocation))
      (should
       (niwa-agent-invocation-runtime-pending-response invocation))))

  :doc "a nested settlement of the same turn leaves the report to the outer call"
  (let* ((session (niwa-session--create :name "main"))
         (invocation (niwa-agent-runtime-test--invocation))
         (finished nil)
         (nested nil))
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (cl-letf (((symbol-function 'niwa-agent-control--stage-invocation)
               (lambda (&rest _)
            (unless nested
              (setq nested t)
              ;; A terminal timer fires while the outer call is staging.
              (should (memq invocation niwa-agent-control--settling))
              (niwa-agent-control-settle invocation "again")
              (should-not finished))
            nil))
              ((symbol-function 'niwa-agent-runtime--finalize) #'ignore)
              ((symbol-function 'niwa-agent-control--schedule-agent-wakes)
               (lambda (_session) (push t finished))))
      (niwa-agent-control-settle invocation "finished"))
    (should nested)
    (should-not niwa-agent-control--settling)
    (should (equal '(t) finished)))

  :doc "portable delivery retries without repeating its committed publication"
  (let* ((session (niwa-session--create
                   :name "main" :save-path temporary-file-directory
                   :execution-target 'local :authority-mode 'portable))
         (invocation (niwa-agent-runtime-test--invocation))
         (callbacks 0)
         (publications 0)
         (deliveries 0))
    (setf (niwa-agent-invocation-parent-session invocation) session
          (niwa-agent-invocation-parent-data-buffer invocation)
          (current-buffer)
          (niwa-agent-invocation-buffer invocation) (current-buffer)
          (niwa-agent-invocation-transcript-relative-path invocation)
          "agents/test.chat.org")
    (cl-letf (((symbol-function 'niwa-agent-control--stage-invocation)
               (lambda (&rest _)
            (cl-incf callbacks)
            (cons #'ignore
                  (lambda ()
                    (cl-incf deliveries)
                    (when (= deliveries 1)
                      (error "Delivery unavailable"))))))
              ((symbol-function
                'niwa-session-artifacts-artifact-present-p)
               (lambda (&rest _) t))
              ((symbol-function 'niwa-agent-runtime--finalize) #'ignore)
              ((symbol-function
                'niwa-session-artifacts-publish-agent-terminal-state)
               (lambda (&rest _)
                 (cl-incf publications)
                 t)))
      (should-error
       (niwa-agent-control-settle invocation "finished"))
      (should-not
       (niwa-agent-invocation-runtime-settled-p invocation))
      (should
       (eq 'committed
           (plist-get
            (niwa-agent-invocation-runtime-pending-response invocation)
            :phase)))
      (should
       (equal "finished"
              (niwa-agent-control-settle
               invocation "ignored duplicate"
               '(:niwa-agent-terminal-status error))))
      (should
       (niwa-agent-invocation-runtime-settled-p invocation))
      (should (= 1 callbacks))
      (should (= 1 publications))
      (should (= 2 deliveries))))

  :doc "releases the settled buffer's request payload and decoding memo"
  (with-temp-buffer
    (let* ((session (niwa-session--create :name "main"))
           (invocation (niwa-agent-runtime-test--invocation (current-buffer)))
           (marker (point-marker)))
      (setq-local gptel--fsm-last
                  (gptel-make-fsm :info (list :data '(:messages ["long"])
                                              :position marker)))
      (setq-local niwa-transcript-audit--buffer-records
                  (make-hash-table :test #'equal))
      (setq-local niwa-transcript-audit--buffer-record-bytes 42)
      (setf (niwa-agent-invocation-parent-session invocation) session
            (niwa-agent-invocation-parent-data-buffer invocation)
            (current-buffer))
      (setq-local niwa--agent-invocation invocation)
      (cl-letf (((symbol-function 'niwa-agent-runtime--finalize) #'ignore))
        (should (equal "finished"
                       (niwa-agent-control-settle invocation "finished"))))
      (should (niwa-agent-invocation-runtime-settled-p invocation))
      ;; Markers a continuation reads survive; the payload does not.
      (should-not (plist-get (gptel-fsm-info gptel--fsm-last) :data))
      (should (eq marker (plist-get (gptel-fsm-info gptel--fsm-last) :position)))
      (should-not niwa-transcript-audit--buffer-records)
      (should (= 0 niwa-transcript-audit--buffer-record-bytes)))))

(niwa-deftest niwa-agent-runtime--transcript-path
  (:doc "returns a published remote transcript's qualified logical path")
  (let* ((save-path "/ssh:fixture:/srv/project/.niwa/sessions/main/")
         (session (niwa-session--create :name "main" :save-path save-path))
         (invocation (niwa-agent-runtime-test--invocation))
         seen)
    (setf (niwa-agent-invocation-parent-session invocation) session
          (niwa-agent-invocation-transcript-relative-path invocation)
          "agents/explorer.chat.org")
    (cl-letf (((symbol-function
                'niwa-session-artifacts-artifact-present-p)
               (lambda (seen-session logical)
                 (setq seen (list seen-session logical))
                 t)))
      (should
       (equal (concat save-path "agents/explorer.chat.org")
              (niwa-agent-runtime--transcript-path invocation)))
      (should (equal (list session "agents/explorer.chat.org") seen))
      (cl-letf (((symbol-function
                  'niwa-session-artifacts-artifact-present-p)
                 (lambda (&rest _) nil)))
        (should-not
         (niwa-agent-runtime--transcript-path invocation))))))

(niwa-deftest niwa-agent-runtime-bound-turn ()
  ,test
  (test)
  :doc "cancels the deadline when a bounded turn completes in time"
  (let* ((invocation (niwa-agent-runtime-test--invocation))
         timer-callback
         timer-args
         cancelled)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_seconds _repeat callback &rest args)
                 (setq timer-callback callback
                       timer-args args)
                 'budget-timer))
              ((symbol-function 'cancel-timer)
               (lambda (timer) (setq cancelled timer)))
              ((symbol-function 'niwa-agent-runtime--finalize) #'ignore))
      (niwa-agent-runtime-bound-turn invocation 30)
      (niwa-agent-control-settle invocation "done")
      (should (eq 'budget-timer cancelled))
      (should-not
       (niwa-agent-invocation-runtime-budget-timer invocation))
      (apply timer-callback timer-args)
      (should
       (niwa-agent-invocation-runtime-settled-p invocation))))

  :doc "budget expiry interrupts once and preserves useful partial output"
  (let* ((buffer (generate-new-buffer " *agent-runtime-budget*"))
         (invocation (niwa-agent-runtime-test--invocation buffer))
         (fsm (gptel-make-fsm
               :state 'WAIT :info (list :buffer buffer :callback #'ignore)))
         (gptel--request-alist
          (list (cons 'process (cons fsm #'ignore))))
         timer-callback
         timer-args
         callback-response
         abort-count)
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-runtime-fsm invocation) fsm)
          (cl-letf (((symbol-function 'niwa-agent-control--stage-invocation)
                     (lambda (_session _invocation response _event &optional _token)
                  (setq callback-response response)))
                    ((symbol-function 'run-at-time)
                     (lambda (_seconds _repeat callback &rest args)
                       (setq timer-callback callback timer-args args)
                       'budget-timer))
                    ((symbol-function 'niwa-agent-runtime--partial-text)
                     (lambda (&rest _) "bounded useful evidence"))
                    ((symbol-function 'niwa-agent-runtime--finalize)
                     (lambda (inv status &optional _token)
                       (setf (niwa-agent-invocation-transcript-status inv)
                             status)))
                    ((symbol-function 'gptel-abort)
                     (lambda (_buffer)
                       (setq abort-count (1+ (or abort-count 0))))))
            (niwa-agent-runtime-bound-turn invocation 20)
            (apply timer-callback timer-args))
          (should (= 1 abort-count))
          (should (string-match-p "budget expired after 20 seconds"
                                  callback-response))
          (should (string-match-p "bounded useful evidence"
                                  callback-response))
          (should (eq 'aborted
                      (niwa-agent-invocation-transcript-status invocation)))
          (apply timer-callback timer-args)
          (should (= 1 abort-count)))
      (kill-buffer buffer))))

(niwa-deftest niwa-agent-runtime--finalize ()
  ,test
  (test)
  :doc "request teardown failure leaves the turn active and retryable"
  (let* ((child (generate-new-buffer " *agent-finalize-child*"))
         (parent (generate-new-buffer " *agent-finalize-parent*"))
         (session (niwa-session--create :name "main"))
         (invocation (niwa-agent-runtime-test--invocation child))
         calls
         warnings)
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-parent-session invocation) session
                (niwa-agent-invocation-parent-data-buffer invocation) parent
                (niwa-agent-invocation-activity invocation) 'working)
          (cl-letf (((symbol-function 'niwa-request-end)
                     (lambda (&rest _) (error "Injected request failure")))
                    ((symbol-function 'niwa-execution-stop-owner)
                     (lambda (&rest _) (push 'executions calls)))
                    ((symbol-function
                      'niwa-session-persistence-update-transcript-entry)
                     (lambda (&rest _) (push 'transcript calls)))
                    ((symbol-function
                      'niwa-agent-conversation-save)
                     (lambda (&rest _) (push 'save calls)))
                    ((symbol-function 'niwa-agent-conversation-record-activity)
                     (lambda (&rest _) (push 'activity calls)))
                    ((symbol-function 'niwa-tool-task-finalize-owner)
                     (lambda (&rest _) (push 'tasks calls) t))
                    ((symbol-function 'niwa-tool-task-refresh-display)
                     (lambda () (push 'task-view calls)))
                    ((symbol-function 'niwa-agent-conversation-refresh)
                     (lambda (&rest _) (push 'handle calls)))
                    ((symbol-function
                      'niwa-session-persistence-write-sidecar-now)
                     (lambda (&rest _) (push 'sidecar calls)))
                    ((symbol-function 'niwa-agent-runtime--run-stop-hook)
                     (lambda (&rest _) (push 'hook calls)))
                    ((symbol-function
                      'niwa-view-agent-live-transcript-finalize)
                     (lambda (&rest _) (push 'view calls)))
                    ((symbol-function 'display-warning)
                     (lambda (&rest args) (push args warnings))))
            (should-error
             (niwa-agent-runtime--finalize invocation 'completed)))
          (should-not calls)
          (should-not warnings)
          (should (eq 'working
                      (niwa-agent-invocation-activity invocation)))
          (should (eq 'running
                      (niwa-agent-invocation-transcript-status invocation))))
      (kill-buffer child)
      (kill-buffer parent)))

  :doc "execution teardown failure cannot publish later terminal effects"
  (let* ((child (generate-new-buffer " *agent-finalize-execution-child*"))
         (session (niwa-session--create :name "main"))
         (invocation (niwa-agent-runtime-test--invocation child))
         calls)
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-parent-session invocation) session
                (niwa-agent-invocation-activity invocation) 'working)
          (cl-letf (((symbol-function 'niwa-request-end)
                     (lambda (&rest _) (push 'request calls)))
                    ((symbol-function 'niwa-execution-stop-owner)
                     (lambda (&rest _)
                       (error "Injected execution failure")))
                    ((symbol-function
                      'niwa-session-persistence-update-transcript-entry)
                     (lambda (&rest _) (push 'transcript calls))))
            (should-error
             (niwa-agent-runtime--finalize invocation 'completed)))
          (should (equal '(request) calls))
          (should (eq 'running
                      (niwa-agent-invocation-transcript-status invocation))))
      (kill-buffer child))))

(niwa-deftest niwa-agent-runtime-interrupt
  ()
  ,test
  (test)
  :doc "aborts a live provider turn and settles useful partial output once"
  (let* ((buffer (generate-new-buffer " *agent-runtime-interrupt*"))
         (invocation (niwa-agent-runtime-test--invocation buffer))
         (provider-callback #'identity)
         (fsm (gptel-make-fsm
               :state 'WAIT
               :info (list :buffer buffer :callback provider-callback)))
         (gptel--request-alist
          (list (cons 'process (cons fsm #'ignore))))
         callback-count
         callback-response
         abort-count)
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-runtime-fsm invocation) fsm)
          (cl-letf
              (((symbol-function 'niwa-agent-control--stage-invocation)
                (lambda (_session _invocation response _event &optional _token)
                  (setq callback-count (1+ (or callback-count 0))
                        callback-response response)
                  nil))
               ((symbol-function 'niwa-agent-runtime--partial-text)
                (lambda (&rest _) "useful partial work"))
               ((symbol-function 'niwa-agent-runtime--finalize)
                (lambda (inv status &optional _token)
                  (setf (niwa-agent-invocation-transcript-status inv)
                        status)))
               ((symbol-function 'gptel-abort)
                (lambda (_buffer)
                  (setq abort-count (1+ (or abort-count 0)))
                  (should
                   (eq #'ignore
                       (plist-get (gptel-fsm-info fsm) :callback))))))
            (let ((response
                   (niwa-agent-runtime-interrupt
                    invocation "interrupted by /root")))
              (should (string-match-p "interrupted by /root" response))
              (should (string-match-p "useful partial work" response))
              (should (string-match-p "reconcile current state" response)))
            (should (= 1 abort-count))
            (should (= 1 callback-count))
            (should (string-match-p "useful partial work" callback-response))
            (should (eq provider-callback
                        (plist-get (gptel-fsm-info fsm) :callback)))
            (should (eq 'aborted
                        (niwa-agent-invocation-transcript-status
                         invocation)))
            (niwa-agent-runtime-interrupt invocation "duplicate")
            (should (= 1 callback-count))))
      (kill-buffer buffer)))

  :doc "lets a native cancellation acknowledgement own asynchronous settlement"
  (let* ((buffer (generate-new-buffer " *agent-runtime-deferred-abort*"))
         (invocation (niwa-agent-runtime-test--invocation buffer))
         (cancel-count 0) settled)
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-runtime-cancel invocation)
                (lambda () (cl-incf cancel-count) 'deferred))
          (cl-letf (((symbol-function 'niwa-agent-control-settle)
                     (lambda (&rest _) (setq settled t))))
            (should (string-match-p "stop" (niwa-agent-runtime-interrupt invocation "stop")))
            (niwa-agent-runtime-interrupt invocation "stop again")
            (should (= 2 cancel-count))
            (should-not settled)
            (should-not (niwa-agent-invocation-runtime-settled-p invocation))))
      (kill-buffer buffer)))

  :doc "mail queued before the interrupt no longer wakes; later mail does"
  (let* ((buffer (generate-new-buffer " *agent-runtime-interrupt-wakes*"))
         (invocation (niwa-agent-runtime-test--invocation buffer))
         (session (niwa-session--create :name "main"))
         (before (list :type 'MAIL :sender "/root" :payload "before" :wake t))
         (record (niwa-agent-record--create
                  :path "/root/explore" :activity 'running
                  :invocation invocation :mailbox (list before))))
    (setf (niwa-agent-invocation-parent-session invocation) session
          (niwa-session-agent-registry session)
          (list (cons "/root/explore" record))
          (niwa-agent-invocation-runtime-cancel invocation)
          (lambda () 'deferred))
    (unwind-protect
        (progn
          (niwa-agent-runtime-interrupt invocation "stop")
          (should-not (plist-get before :wake))
          (let ((after (list :type 'MAIL :sender "/root" :payload "after"
                             :wake t)))
            (push after (niwa-agent-record-mailbox record))
            ;; The cancellation acknowledgement settles later; mail sent
            ;; after the interrupt keeps its mark until then.
            (should (plist-get after :wake))))
      (kill-buffer buffer)))

  :doc "leaves a turn unsettled when provider abort fails"
  (let* ((buffer (generate-new-buffer " *agent-runtime-abort-fail*"))
         (invocation (niwa-agent-runtime-test--invocation buffer))
         (fsm (gptel-make-fsm
               :state 'WAIT
               :info (list :buffer buffer :callback #'identity)))
         (gptel--request-alist
          (list (cons 'process (cons fsm #'ignore))))
         settled)
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-runtime-fsm invocation) fsm)
          (cl-letf (((symbol-function 'niwa-agent-control--stage-invocation)
                     (lambda (&rest _) (setq settled t)))
                    ((symbol-function 'gptel-abort)
                     (lambda (_buffer) (error "Provider abort failed"))))
            (should
             (equal '(error "Provider abort failed")
                    (should-error
                     (niwa-agent-runtime-interrupt invocation "stop")))))
          (should (eq #'identity (plist-get (gptel-fsm-info fsm) :callback)))
          (should-not settled)
          (should-not
           (niwa-agent-invocation-runtime-settled-p invocation))
          (should-not
           (niwa-agent-invocation-terminal-reason invocation)))
      (kill-buffer buffer)))

  :doc "stops real yielded bash on interrupt but leaves uninterrupted work running"
  (dolist (interrupt-p '(nil t))
    (let* ((root (make-temp-file "niwa-agent-interrupt-yielded-" t))
           (buffer (generate-new-buffer " *agent-interrupt-yielded*"))
           (session (test-niwa-execution--session root))
           (invocation (niwa-agent-runtime-test--invocation buffer))
           (pid-file (file-name-concat root "sleep.pid"))
           (owner (niwa-agent-invocation-require-path invocation))
           pid)
      (unwind-protect
          (progn
            (setf (niwa-agent-invocation-parent-session invocation) session)
            (let* ((initial
                    (test-niwa-execution--start-managed
                     session root
                     (list "sh" "-c" "printf '%s' \"$$\" > \"$1\"; exec sleep 600"
                           "agent-yielded" pid-file)
                     :owner owner :owner-context invocation :data-buffer buffer))
                   (facts (plist-get initial :facts))
                   (id (plist-get facts :execution-id)))
              (should (eq 'running (plist-get facts :state)))
              (should (niwa-execution--owned-yielded-record session owner id)))
            (test-niwa-execution--wait
             (lambda ()
               (and (file-exists-p pid-file)
                    (> (setq pid (test-niwa-execution--read-pid pid-file)) 0))))
            (should-not (test-niwa-execution--process-gone-p pid))
            (if interrupt-p
                (progn
                  (cl-letf (((symbol-function
                             'niwa-session-persistence-update-transcript-entry)
                            #'ignore)
                           ((symbol-function 'niwa-agent-conversation-save)
                            #'ignore)
                           ((symbol-function
                             'niwa-agent-conversation-record-activity)
                            #'ignore)
                           ((symbol-function 'niwa-agent-conversation-refresh)
                            #'ignore)
                           ((symbol-function
                             'niwa-session-persistence-write-sidecar-now)
                            #'ignore)
                           ((symbol-function 'niwa-agent-runtime--run-stop-hook)
                            #'ignore))
                    (niwa-agent-runtime-interrupt invocation "stop yielded bash"))
                  (with-timeout (5 nil)
                    (while (not (test-niwa-execution--process-gone-p pid))
                      (accept-process-output nil 0.02)))
                  (should (test-niwa-execution--process-gone-p pid))
                  (should (niwa-agent-invocation-runtime-settled-p invocation))
                  (should (eq 'aborted
                              (niwa-agent-invocation-transcript-status invocation))))
              (accept-process-output nil 0.05)
              (should-not (test-niwa-execution--process-gone-p pid))
              (should-not (niwa-agent-invocation-runtime-settled-p invocation))))
        (niwa-execution-teardown-session session)
        (when pid
          (test-niwa-execution--wait
           (lambda () (test-niwa-execution--process-gone-p pid))))
        (niwa-session-persistence-lock-release
         (niwa-session-save-path session) session)
        (when (buffer-live-p buffer) (kill-buffer buffer))
        (delete-directory root t))))

  :doc "settles active and queued parallel bash exactly once on interruption"
  (let* ((root (make-temp-file "niwa-agent-interrupt-bash-" t))
         (child (generate-new-buffer " *agent-interrupt-bash*"))
         (parent (generate-new-buffer " *agent-interrupt-parent*"))
         (session
          (niwa-session-create
           "main"
           (niwa-workspace--create
            :type 'file :id root :root root :name "interrupt")
           root))
         (invocation (niwa-agent-runtime-test--invocation child))
         (active-path (file-name-concat root "active"))
         (queued-one-path (file-name-concat root "queued-one"))
         (queued-two-path (file-name-concat root "queued-two"))
         (artifact-directory (file-name-concat root "artifacts"))
         callbacks
         settled)
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-parent-session invocation) session
                (niwa-agent-invocation-parent-data-buffer invocation) parent)
          (with-current-buffer parent
            (setq-local niwa--session session))
          (niwa-session-control-transfer-register-root-buffer session parent)
          (with-current-buffer child
            (setq-local niwa--session session)
            (setq-local niwa--agent-invocation invocation)
            (let ((request (niwa-request-begin session)))
              (dolist (command
                       (list
                        (list "sh" "-c"
                              "touch \"$1\"; exec sleep 30"
                              "agent-active" active-path)
                        (list "sh" "-c" "touch \"$1\""
                              "agent-queued-one" queued-one-path)
                        (list "sh" "-c" "touch \"$1\""
                              "agent-queued-two" queued-two-path)))
                (let ((label (nth 3 command)))
                  (niwa-execution-start-bash
                   (lambda (value) (push (cons label value) callbacks))
                   :session session :data-buffer child
                   :owner "/root/explore" :owner-context invocation
                   :request request :command command :workdir root
                   :artifact-directory artifact-directory
                   :yield-time-ms nil)))))
          (with-timeout (5 (error "Timed out waiting for active bash"))
            (while (not (file-exists-p active-path))
              (accept-process-output nil 0.01)))
          (cl-letf (((symbol-function 'niwa-agent-control--stage-invocation)
                     (lambda (&rest _)
                  (setq settled (1+ (or settled 0)))))
                    ((symbol-function
                      'niwa-session-persistence-update-transcript-entry)
                     #'ignore)
                    ((symbol-function 'niwa-agent-conversation-save)
                     #'ignore)
                    ((symbol-function
                      'niwa-agent-conversation-record-activity)
                     #'ignore)
                    ((symbol-function 'niwa-agent-conversation-refresh)
                     #'ignore)
                    ((symbol-function
                      'niwa-session-persistence-write-sidecar-now)
                     #'ignore)
                    ((symbol-function 'niwa-agent-runtime--run-stop-hook)
                     #'ignore))
            (niwa-agent-runtime-interrupt invocation "stop batch"))
          (should (= 1 settled))
          (should (= 3 (length callbacks)))
          (should (= 3 (length (delete-dups (mapcar #'car callbacks)))))
          (dolist (entry callbacks)
            (let ((facts (plist-get (cdr entry) :facts)))
              (should (eq 'completed (plist-get facts :state)))
              (should (memq (plist-get facts :termination)
                            '(aborted owner-stopped)))
              (should (eq 'failure (plist-get facts :outcome)))))
          (should-not (file-exists-p queued-one-path))
          (should-not (file-exists-p queued-two-path))
          (should-not
           (niwa-execution-owner-live-p session "/root/explore")))
      (niwa-execution-teardown-session session)
      (niwa-session-persistence-lock-release
       (niwa-session-save-path session) session)
      (when (buffer-live-p child) (kill-buffer child))
      (when (buffer-live-p parent) (kill-buffer parent))
      (delete-directory root t))))

(niwa-deftest niwa-agent-control--defer-settlement ()
  ,test
  (test)
  :doc "a held publication gate queues settlement and its run receives a fresh token"
  (let* ((session (niwa-session--create))
         (invocation (niwa-agent-runtime-test--invocation))
         (buffer (generate-new-buffer " *settle-gate*"))
         queued settled gate-held)
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-session-publication-defer)
                   (lambda (_session preparation &optional failure token)
                     (when (and gate-held (not token))
                       (setq queued (cons preparation failure))
                       t)))
                  ((symbol-function 'niwa-agent-control--settle-1)
                   (lambda (_invocation response event token &optional _superseded)
                     (push (list response event (current-buffer) token)
                           settled)))
                  ((symbol-function 'niwa-agent-control--schedule-agent-wakes)
                   #'ignore))
          (setq gate-held t)
          (with-current-buffer buffer
            (niwa-agent-control-settle invocation "answer" '(:event)))
          (should queued)
          (should-not settled)
          ;; The gate releases: the preparation settles in its own buffer
          ;; under the token it was handed, never one it held before.
          (setq gate-held nil)
          (funcall (car queued) 'fresh)
          (should (equal (list (list "answer" '(:event) buffer 'fresh))
                         settled)))
      (kill-buffer buffer)))
  :doc "an open gate settles in place and hands its token on"
  (let* ((session (niwa-session--create))
         (invocation (niwa-agent-runtime-test--invocation))
         settled)
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (cl-letf (((symbol-function 'niwa-session-publication-defer)
               (lambda (&rest _) nil))
              ((symbol-function 'niwa-agent-control--settle-1)
               (lambda (_invocation response _event token &optional _superseded)
                 (push (list response token) settled)))
              ((symbol-function 'niwa-agent-control--schedule-agent-wakes)
               #'ignore))
      (niwa-agent-control-settle invocation "answer" nil 'owned))
    (should (equal '(("answer" owned)) settled)))
  :doc "the token is forwarded to the publication owner's defer decision"
  (let* ((session (niwa-session--create))
         (invocation (niwa-agent-runtime-test--invocation))
         seen)
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (cl-letf (((symbol-function 'niwa-session-publication-defer)
               (lambda (_session _preparation &optional _failure token)
                 (setq seen token)
                 nil))
              ((symbol-function 'niwa-agent-control--settle-1)
               #'ignore)
              ((symbol-function 'niwa-agent-control--schedule-agent-wakes)
               #'ignore))
      (niwa-agent-control-settle invocation "answer" nil 'owned))
    (should (eq 'owned seen)))
  :doc "a nested settlement of the same turn is never deferred"
  (let* ((session (niwa-session--create))
         (invocation (niwa-agent-runtime-test--invocation))
         (niwa-agent-control--settling (list invocation))
         settled)
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (cl-letf (((symbol-function 'niwa-session-publication-defer)
               (lambda (&rest _) (error "Must not defer")))
              ((symbol-function 'niwa-agent-control--settle-1)
               (lambda (_invocation response _event _token &optional _superseded)
                 (push response settled))))
      (niwa-agent-control-settle invocation "inner"))
    (should (equal '("inner") settled)))
  :doc "a deferred settlement reports no response to its caller"
  (let* ((session (niwa-session--create))
         (invocation (niwa-agent-runtime-test--invocation)))
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (cl-letf (((symbol-function 'niwa-session-publication-defer)
               (lambda (&rest _) t)))
      (should-not (niwa-agent-control-settle invocation "answer"))))
  :doc "a queued failure keeps its workspace after the origin buffer dies"
  (let* ((workspace (niwa-workspace--create :root "/project/origin/"))
         (session (niwa-session--create :workspace workspace))
         (invocation (niwa-agent-runtime-test--invocation))
         (origin (generate-new-buffer " *agent diagnostic origin*"))
         queued warning)
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (cl-letf (((symbol-function 'niwa-session-publication-defer)
               (lambda (_session preparation &optional failure token)
                 (ignore token)
                 (setq queued (cons preparation failure))
                 t)))
      (unwind-protect
          (with-current-buffer origin
            (setq-local niwa--session session)
            (niwa-agent-control-settle invocation "answer"))
        (kill-buffer origin)))
    (with-temp-buffer
      (setq-local niwa--session
                  (niwa-session--create
                   :workspace (niwa-workspace--create :root "/project/other/")))
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type message &optional _level _buffer-name)
                   (setq warning message))))
        (funcall (cdr queued) '(error "Disk full"))))
    (should (string-prefix-p "niwa [/project/origin/]: " warning))
    (should (string-match-p "/root/explore.*Disk full" warning))
    (should-not (niwa-agent-invocation-runtime-settled-p invocation)))
  :doc "raw deferred acknowledgements run once on precommit and postcommit errors"
  (dolist (committed '(nil t))
    (let* ((session (niwa-session--create))
           (invocation (niwa-agent-runtime-test--invocation))
           queued acks)
      (setf (niwa-agent-invocation-parent-session invocation) session)
      (niwa-test--with-captured-diagnostics nil
        (cl-letf (((symbol-function 'niwa-session-publication-defer)
                   (lambda (_session preparation &optional failure token)
                     (unless token (setq queued (cons preparation failure)) t)))
                  ((symbol-function 'niwa-agent-control--settle-1)
                   (lambda (&rest _)
                     (when committed
                       (setf (niwa-agent-invocation-runtime-pending-response invocation)
                             '(:phase committed)))
                     (error "Deferred step failed"))))
          (should
           (niwa-agent-control--defer-settlement
            invocation "answer" nil nil
            (lambda (success error) (push (list success error) acks))))
          (should-not acks)
          (condition-case err
              (funcall (car queued) 'fresh)
            (error (funcall (cdr queued) err)))
          (funcall (cdr queued) '(error "Repeated teardown failure"))))
      (should (equal (if committed '((t nil)) '((nil "Deferred step failed"))) acks)))))

(niwa-deftest niwa-agent-control--settle-1/token ()
  ,test
  (test)
  :doc "the gate token reaches finalization, the settle callback and the control commit"
  (let* ((session (niwa-session--create))
         (invocation (niwa-agent-runtime-test--invocation))
         seen)
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (cl-letf (((symbol-function 'niwa-agent-control--stage-invocation)
               (lambda (_session _invocation _visible _event token)
            (push (cons 'callback token) seen)
            (list 'transaction)))
              ((symbol-function 'niwa-agent-runtime--finalize)
               (lambda (_invocation _status &optional token)
                 (push (cons 'finalize token) seen)))
              ((symbol-function 'niwa-agent-control-commit-session)
               (lambda (_session &optional token) (push (cons 'commit token) seen))))
      (niwa-agent-control--settle-1 invocation "answer" nil 'owned))
    (should (equal '((commit . owned) (callback . owned) (finalize . owned))
                   seen))))

(niwa-deftest niwa-agent-runtime-interrupt/gate ()
  ,test
  (test)
  :doc "a held gate defers abort and settlement together and still returns the response"
  (let* ((session (niwa-session--create))
         (invocation (niwa-agent-runtime-test--invocation))
         queued log gate-held)
    (setf (niwa-agent-invocation-parent-session invocation) session
          (niwa-agent-invocation-runtime-cancel invocation)
          (lambda () (push 'cancel log) nil))
    (cl-letf (((symbol-function 'niwa-session-publication-defer)
               (lambda (_session preparation &optional _failure token)
                 (when (and gate-held (not token))
                   (setq queued preparation)
                   t)))
              ((symbol-function 'niwa-agent-control-clear-agent-wakes)
               (lambda (&rest _) (push 'clear log)))
              ((symbol-function 'niwa-agent-control-settle)
               (lambda (_invocation _response _event token)
                 (push (cons 'settle token) log)
                 "settled"))
              ((symbol-function 'niwa-agent-control--schedule-agent-wakes)
               #'ignore))
      (setq gate-held t)
      (let ((result (niwa-agent-runtime-interrupt invocation "stop")))
        (should (stringp result))
        (should (string-match-p "stop" result)))
      ;; Nothing was aborted, cleared or settled while the gate is held.
      (should-not log)
      (should-not (niwa-agent-invocation-terminal-reason invocation))
      (setq gate-held nil)
      ;; The queued run re-enters with its own token and hands it on.
      (funcall queued 'fresh)
      (should (equal '((settle . fresh) cancel clear) log))
      (should (equal "stop"
                     (niwa-agent-invocation-terminal-reason invocation)))))
  :doc "an open gate interrupts in place and returns the settled response"
  (let* ((session (niwa-session--create))
         (invocation (niwa-agent-runtime-test--invocation)))
    (setf (niwa-agent-invocation-parent-session invocation) session)
    (cl-letf (((symbol-function 'niwa-session-publication-defer)
               (lambda (&rest _) nil))
              ((symbol-function 'niwa-agent-control-clear-agent-wakes)
               #'ignore)
              ((symbol-function 'niwa-agent-control-settle)
               (lambda (&rest _) "settled")))
      (should (equal "settled"
                     (niwa-agent-runtime-interrupt invocation "stop"))))))

(defun test-niwa-agent-runtime--dispatch-with-token (exec-run on-invocation)
  "Dispatch a retained turn under gate token `owned' using EXEC-RUN.
ON-INVOCATION, when non-nil, publishes the started invocation.  Return the recorded
calls as (SAVES FINALIZES SETTLES) token lists, after the dispatch error."
  (let* ((parent (generate-new-buffer " *agent-runtime-token-parent*"))
         (agent-buffer (generate-new-buffer " *agent-runtime-token-child*"))
         (session (niwa-session--create :name "main"))
         (configuration
          (niwa-agent-runtime-test--configuration
           (niwa-agent-runtime-test--agent)))
         saves finalizes settles)
    (unwind-protect
        (with-current-buffer parent
          (setq-local niwa--session session)
          (cl-letf (((symbol-function 'niwa-agent-conversation-save)
                     (lambda (_invocation &optional _deferred token)
                       (push token saves)
                       t))
                    ((symbol-function 'niwa-agent-exec-run) exec-run)
                    ((symbol-function 'niwa-agent-runtime--finalize)
                     (lambda (_invocation _status &optional token)
                       (push token finalizes)))
                    ((symbol-function 'niwa-agent-control-settle)
                     (lambda (_invocation _response &optional _event token)
                       (push token settles)
                       nil))
                    ((symbol-function 'niwa-telemetry-record)
                     (lambda (_session event &rest _)
                       (when (eq event 'agent-request-sent)
                         (error "Injected publication failure")))))
            (should-error
             (apply #'niwa-agent-runtime-dispatch
                    nil "Continue" "Token task"
                    :path "/root/explore"
                    :frozen-configuration configuration
                    :retained-id "explorer--test"
                    :retained-buffer agent-buffer
                    :retained-transcript "agents/explorer.chat.org"
                    :token 'owned
                    (and on-invocation (list :on-invocation on-invocation))))))
      (kill-buffer agent-buffer)
      (kill-buffer parent))
    (list saves finalizes settles)))

(niwa-deftest niwa-agent-runtime-dispatch/token ()
  ,test
  (test)
  :doc "an unpublished error carries the token through the save and the cleanup"
  (let (cancelled)
    (pcase-let
        ((`(,saves ,finalizes ,settles)
          (test-niwa-agent-runtime--dispatch-with-token
           (lambda (_callback _type _description invocation _buffer)
             (setf (niwa-agent-invocation-runtime-cancel invocation)
                   (lambda () (setq cancelled t)))
             nil)
           nil)))
      (should cancelled)
      (should (equal '(owned) saves))
      (should (equal '(owned) finalizes))
      (should-not settles)))
  :doc "a published error settles under the same token"
  (pcase-let
      ((`(,saves ,finalizes ,settles)
        (test-niwa-agent-runtime--dispatch-with-token
         (lambda (&rest _) 'fsm)
         (lambda (&rest _) nil))))
    (should (equal '(owned) saves))
    (should-not finalizes)
    (should (equal '(owned) settles))))

(niwa-deftest niwa-agent-runtime-abandon-persistence ()
  ,test
  (test)
  :doc "deletes in-session transcripts but not files behind a symlinked parent"
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-abandon-" t)))
         (save-path (expand-file-name "session/" root))
         (outside (expand-file-name "outside/" root))
         (session (niwa-session--create :save-path save-path)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "agents" save-path) t)
          (make-directory outside)
          (make-symbolic-link outside (expand-file-name "linked" save-path))
          (pcase-dolist (`(,path ,target ,deleted)
                         `(("agents/a.chat.org" "agents/a.chat.org" t)
                           ("linked/b.chat.org" ,(concat outside "b.chat.org")
                            nil)))
            (let* ((transcript (expand-file-name path save-path))
                   (target (expand-file-name target save-path))
                   (buffer (generate-new-buffer " *abandon*")))
              (unwind-protect
                  (progn
                    (write-region "transcript" nil target)
                    (with-current-buffer buffer
                      (setq buffer-file-name transcript))
                    (niwa-agent-runtime-abandon-persistence
                     (niwa-agent-invocation--create
                      :parent-session session :buffer buffer))
                    (should (eq deleted (not (file-exists-p target)))))
                (kill-buffer buffer)))))
      (delete-directory root t))))

(niwa-deftest niwa-agent-runtime-retry-settlements ()
  ,test
  (test)
  :doc "retries failed execution deliveries before the answer, never during settlement"
  (let* ((session (niwa-session--create :name "main"))
         (invocation (niwa-agent-runtime-test--invocation))
         (record (niwa-agent-record--create
                  :path "/root/explore" :activity 'running :invocation invocation))
         calls)
    (setf (niwa-session-agent-registry session) (list (cons "/root/explore" record)))
    (cl-letf (((symbol-function 'niwa-execution-retry-owner-deliveries)
               (lambda (_session owner context) (push (list owner context) calls) 1))
              ((symbol-function 'niwa-agent-runtime--retry-settlement) #'ignore))
      ;; Still sampling: no answer is pending yet.
      (should (niwa-agent-runtime-retry-settlements session))
      (should (equal (list (list "/root/explore" invocation)) calls))
      (setf (niwa-agent-invocation-runtime-pending-response invocation) "interim")
      (should (niwa-agent-runtime-retry-settlements session))
      (should (= 2 (length calls)))
      (setf (niwa-agent-invocation-runtime-pending-response invocation)
            (list :response "final"))
      (should-not (niwa-agent-runtime-retry-settlements session))
      (should (= 2 (length calls))))))

(provide 'test-niwa-agent-runtime)

;;; test-niwa-agent-runtime.el ends here
