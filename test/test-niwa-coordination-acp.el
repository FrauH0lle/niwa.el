;;; test-niwa-coordination-acp.el --- Workspace tasks on an ACP engine -*- lexical-binding: t -*-

;;; Commentary:
;; The tracer path with the task on Claude Code (ACP): the assignment reaches the
;; task's engine through its own mailbox, and the task's report reaches the
;; gptel owner chat once.  The peer is the fixture adapter, so this proves the
;; seam and the payload, not a live Claude run.

;;; Code:

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'gptel-request)
(require 'niwa-acp)
(require 'niwa-agent-control)
(require 'niwa-claude-code)
(require 'niwa-claude-code-fork)
(require 'niwa-compact-target)
(require 'niwa-coordination)
(require 'niwa-execution)
(require 'niwa-pending-inputs)
(require 'niwa-session-fork)
(require 'niwa-session-publication)
(require 'niwa-session-rewind)
(require 'niwa-skills-ui)
(require 'niwa-tool-exec)
(require 'niwa-turn)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))

;; The fixture peer appends every JSON-RPC message it receives to the file named
;; by NIWA_ACP_TEST_TRACE: this is what the ACP engine was actually sent.
(defun niwa-coordination-acp-test--trace (file)
  "Return the JSON-RPC messages the fixture peer logged in FILE."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (let (messages)
        (dolist (line (split-string (buffer-string) "\n" t))
          (push (json-parse-string line :object-type 'alist) messages))
        (nreverse messages)))))

(defun niwa-coordination-acp-test--sent (trace method)
  "Return TRACE's params for METHOD, as printed JSON."
  (cl-loop for message in trace
           when (equal (alist-get 'method message) method)
           collect (json-serialize (alist-get 'params message))))

(defun niwa-coordination-acp-test--completion-admission (engine)
  "Check completion admission at ENGINE's actual prompt boundary."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (trace (file-name-concat root "completion-acp.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace)
                                      process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (release (file-name-concat root "release-job"))
           offers yielded unknown wrong known)
      (cl-labels ((prompt ()
                    (if (eq engine 'acp)
                        (car (niwa-coordination-acp-test--sent
                              (niwa-coordination-acp-test--trace trace) "session/prompt"))
                      (car payloads))))
        (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                  ((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (&rest _) '(:meta ((responseText . "Acknowledged"))))))
                  ((symbol-function 'niwa-pending-inputs-offer-root-event)
                   (lambda (&rest _) (cl-incf offers))))
          (when (eq engine 'acp)
            (niwa-claude-code-register)
            (niwa-model-set-session-provider
             session (niwa-model-resolve-provider "Claude Code:sonnet") chat))
          (setq offers 0)
          (let ((niwa-execution-mailbox-delivery-function
                 (lambda (original owner acknowledge)
                   (let ((mismatch (copy-tree original)))
                     (plist-put (plist-get mismatch :facts) :execution-id "wrong-id")
                     (plist-put mismatch :observation '(:output "wrong-job-marker"))
                     (niwa-tool-exec-handle-execution-event
                      mismatch owner (lambda (&rest result) (setq wrong result))))
                   (niwa-tool-exec-handle-execution-event
                    original owner
                    (lambda (success error)
                      (funcall acknowledge success error)
                      (setq known (list success error)))))))
            (unwind-protect
                (progn
                  (niwa-execution-start-bash
                   (lambda (result) (setq yielded result))
                   :session session :owner "/root" :owner-context session
                   :data-buffer chat :workdir root :read-only-p t :yield-time-ms 250
                   :command (list "sh" "-c"
                                  (concat "while [ ! -e release-job ]; do sleep .02; done; "
                                          "printf admitted-job-marker")))
                  (niwa-test--await 5 "Positive job did not yield" yielded)
                  (should (plist-get (plist-get yielded :facts) :execution-id))
                  (niwa-tool-exec-handle-execution-event
                   (list :type 'terminal :delivery 'mailbox :owner "/root"
                         :session session :data-buffer chat
                         :facts '(:execution-id "unknown-id" :termination exited)
                         :observation '(:output "unknown-job-marker"))
                   session
                   (lambda (&rest result) (setq unknown result)))
                  (niwa-test--await 5 "Unknown completion did not settle" unknown)
                  (should (= 0 offers))
                  (write-region "go" nil release nil 'silent)
                  (niwa-test--await 5 "Completion acknowledgements did not settle"
                    (and wrong known))
                  (should (car known))
                  (niwa-test--await 5 "Positive job did not offer to wake the owner"
                    (> offers 0)))
              (niwa-execution-teardown-session session)))
          (with-current-buffer view
            (niwa-view-composer-insert "Inspect the fixture.")
            (niwa-view-send))
          (niwa-test--await 10 "Owner prompt did not reach its engine" (prompt))
          (let ((submitted (prompt)))
            (should (string-search "Inspect the fixture" submitted))
            (should (string-search "admitted-job-marker" submitted))
            (should-not (string-search "unknown-job-marker" submitted))
            (should-not (string-search "wrong-job-marker" submitted)))
          (should-not (car unknown))
          (should-not (car wrong))
          (should (= 1 offers)))))))

(niwa-deftest niwa-coordination/completion-job-admission ()
  ,test
  (test)
  :doc "gptel prompt"
  (niwa-coordination-acp-test--completion-admission 'gptel)
  :doc "ACP wire prompt"
  (niwa-coordination-acp-test--completion-admission 'acp))

(defun niwa-coordination-acp-test--delay-commit-reply (workspace phase dispatch)
  "Delay the helper's reply to DISPATCH after it saves PHASE in WORKSPACE."
  (let* ((marker (file-name-concat (niwa-workspace-root workspace) "reply-withheld"))
         (reply "  printf 'end %s\\0' \"$status\"")
         (delay (format (concat "  if [[ $held == */coordination-lock && ! -e %s ]] "
                                "&& grep -Fq -- %s %s; then touch %s; IFS= read -r -t 3 _ || :; fi\n")
                        (shell-quote-argument marker)
                        (shell-quote-argument (format ":status %s" phase))
                        (shell-quote-argument (niwa-coordination--file workspace))
                        (shell-quote-argument marker))))
    (should (string-search reply niwa-session-control-fs--program-script))
    (let ((niwa-session-control-fs--program-script
           (string-replace reply (concat delay reply) niwa-session-control-fs--program-script))
          (inhibit-quit t))
      (should-error (funcall dispatch) :type 'niwa-session-control-fs-reply-timeout))
    (should (file-exists-p marker))))

(defun niwa-coordination-acp-test--replay-before-enqueue (engine report)
  "Recover a REQUEST or REPORT sent to ENGINE after a durable write times out."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (native (eq engine 'acp))
           (trace (file-name-concat root "replay.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (marker "replay-enqueue-marker")
           (phase (if report 'delivering 'launching))
           (segment (niwa-session-current-segment session))
           launch)
      (cl-labels ((received ()
                    (cl-count-if
                     (lambda (payload) (string-search marker payload))
                     (if native
                         (niwa-coordination-acp-test--sent
                          (niwa-coordination-acp-test--trace trace) "session/prompt")
                       payloads))))
        (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                  ((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch (lambda (&rest _) nil)))
                  ((symbol-function 'niwa-acp--send)
                   (let ((send (symbol-function 'niwa-acp--send)))
                     (lambda (connection request success &optional failure)
                       (funcall send connection request
                                (if (equal "session/prompt" (alist-get :method request)) #'ignore success)
                                failure)))))
          (when native
            (niwa-claude-code-register)
            (if report
                (niwa-model-set-session-provider
                 session (niwa-model-resolve-provider "Claude Code:sonnet") chat)
              (setq launch '(:model "Claude Code:sonnet")
                    niwa-launch-menu '((niwa-implement "co-test:co-main" "Claude Code:sonnet")))))
          (if report
              (let* ((request (niwa-coordination-test--delegate session "Inspect this change."))
                     (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
                (niwa-test--await 5 "Task did not receive the original assignment" payloads)
                (niwa-coordination-acp-test--delay-commit-reply
                 workspace phase (lambda () (niwa-coordination-report
                                             (buffer-local-value 'niwa--session task) marker))))
            (niwa-coordination-acp-test--delay-commit-reply
             workspace phase (lambda () (niwa-coordination-delegate session marker launch))))
          (let* ((request (car (niwa-coordination-requests workspace)))
                 (id (plist-get request :id))
                 (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
                 (mail-id (concat (if report "report:" "request:") id)))
            (should (eq phase (plist-get request :status)))
            (should-not (niwa-coordination-mail-seen-p (if report chat task) mail-id))
            (should (= 0 (received)))
            (niwa-coordination-replay session)
            (niwa-coordination-replay session)
            (niwa-test--await 5 "Replay did not reach the engine"
              (and (= 1 (received))
                   (if report (niwa-coordination-mail-seen-p chat mail-id)
                     (niwa-coordination--assignment-consumed-p task id))))
            (unless report (niwa-abort task))
            (niwa-coordination-replay session)
            (should (= 1 (received)))
            (should (eq (if report 'delivered 'aborted)
                        (plist-get (niwa-coordination--get workspace id) :status)))
            (should-not (niwa-coordination-clear-blocker session))
            (with-current-buffer chat (niwa-cmd--clear nil))
            (should-not (equal segment (niwa-session-current-segment session)))))))))

(niwa-deftest niwa-coordination-delegate/replay-after-timeout-before-enqueue ()
  ,test
  (test)
  :doc "gptel task"
  (niwa-coordination-acp-test--replay-before-enqueue 'gptel nil)
  :doc "ACP task"
  (niwa-coordination-acp-test--replay-before-enqueue 'acp nil))

(niwa-deftest niwa-coordination-report/replay-after-timeout-before-enqueue ()
  ,test
  (test)
  :doc "gptel requester"
  (niwa-coordination-acp-test--replay-before-enqueue 'gptel t)
  :doc "ACP requester"
  (niwa-coordination-acp-test--replay-before-enqueue 'acp t))

(defun niwa-coordination-acp-test--lost-launch-ack (engine &optional early-replay report)
  "Abort an ENGINE helper after admission with its launch ack withheld.
With EARLY-REPLAY, replay before publication.  With REPORT, report instead."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (segment (niwa-session-current-segment session))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (send (symbol-function 'niwa-coordination--send))
           (acp-send (symbol-function 'niwa-acp--send))
           launch-ack acp-result early-record)
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch (lambda (&rest _) nil)))
                ((symbol-function 'niwa-acp--send)
                 (lambda (connection request success &optional failure)
                   (funcall acp-send connection request
                            (if (equal "session/prompt" (alist-get :method request))
                                (lambda (result) (setq acp-result result))
                              success)
                            failure)))
                ((symbol-function 'niwa-coordination--send)
                 (lambda (ws request type sender recipient text done)
                   (when (and early-replay (eq type 'REQUEST))
                     (niwa-coordination-replay session)
                     (setq early-record (niwa-coordination--get ws (plist-get request :id))))
                   (funcall send ws request type sender recipient text
                            (lambda (success)
                              (should success)
                              (if (eq type 'REQUEST) (setq launch-ack done)
                                (funcall done success)))))))
        (when (eq engine 'acp)
          (niwa-claude-code-register)
          (setq niwa-launch-menu '((niwa-implement "co-test:co-main" "Claude Code:sonnet"))))
        (let* ((request (niwa-coordination-delegate
                         session "Check this revision."
                         (and (eq engine 'acp) '(:model "Claude Code:sonnet"))))
               (id (plist-get request :id))
               (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
               (task-session (buffer-local-value 'niwa--session task)))
          (niwa-test--await 10 "Helper never consumed the committed launch mail"
            (and launch-ack (if (eq engine 'acp) acp-result payloads)
                 (not (niwa-agent-control-session-mail-record
                       task-session (format "request:%s" id)))))
          (should (eq 'launching (plist-get (niwa-coordination--get workspace id) :status)))
          (niwa-coordination-test--assert-clear-blocked
           chat request task (buffer-local-value 'niwa--current-request task))
          (if report
              (progn
                (should (niwa-coordination--assignment-consumed-p task id))
                (with-current-buffer task (niwa-coordination-report task-session report))
                (niwa-test--await 5 "Report never reached its requester"
                  (cl-some (lambda (payload) (string-search report payload)) payloads)))
            ;; Stale replay must not revive a request settled by abort.
            (let ((resolve (symbol-function 'niwa-coordination--session-buffer)))
              (cl-letf (((symbol-function 'niwa-coordination--session-buffer)
                         (lambda (ws sid)
                           (niwa-abort task)
                           (funcall resolve ws sid))))
                (niwa-coordination-replay session))))
          (with-current-buffer chat (niwa-cmd--clear nil))
          (should-not (equal segment (niwa-session-current-segment session)))
          (when early-replay
            (should (eq 'launching (plist-get early-record :status))))
          ;; An acknowledgement arriving after abort/replay cannot revive it.
          (funcall launch-ack t)
          (niwa-coordination-replay session)
          (should (eq (if report 'delivered 'aborted)
                      (plist-get (niwa-coordination--get workspace id) :status))))))))

(niwa-deftest niwa-coordination-delegate/abort-with-lost-launch-ack ()
  ,test
  (test)
  :doc "gptel"
  (niwa-coordination-acp-test--lost-launch-ack 'gptel)
  :doc "ACP"
  (niwa-coordination-acp-test--lost-launch-ack 'acp)
  :doc "gptel, replay before publication"
  (niwa-coordination-acp-test--lost-launch-ack 'gptel t)
  :doc "ACP, replay before publication"
  (niwa-coordination-acp-test--lost-launch-ack 'acp t))

(niwa-deftest niwa-coordination-report/consumed-assignment-with-lost-launch-ack ()
  ,test
  (test)
  :doc "gptel"
  (niwa-coordination-acp-test--lost-launch-ack 'gptel t "Revision verified")
  :doc "ACP"
  (niwa-coordination-acp-test--lost-launch-ack 'acp t "Revision verified"))

(defun niwa-coordination-acp-test--finish-turn (buffer finish)
  "Settle BUFFER's turn using ACP callback FINISH, or gptel if nil."
  (if finish (funcall finish)
    (let ((fsm (niwa-request-fsm (buffer-local-value 'niwa--current-request buffer))))
      (dotimes (_ 5)
        (unless (memq (gptel-fsm-state fsm) '(DONE ABRT ERRS))
          (gptel--fsm-transition fsm))))))

(defun niwa-coordination-acp-test--replay-after-rotation (engine type)
  "Keep TYPE mail admitted by ENGINE across segment rotation and reopen."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (owner (buffer-local-value 'niwa--session chat))
           (report (eq type 'REPORT))
           (native (eq engine 'acp))
           (trace (file-name-concat root "rotation.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (send (symbol-function 'niwa-acp--send))
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           (marker "unique-mail-before-rotation")
           (phase (if report 'delivering 'launching))
           ack attempts finish launch request)
      (cl-labels ((received ()
                    (cl-count-if
                     (lambda (payload) (string-search marker payload))
                     (if native
                         (niwa-coordination-acp-test--sent
                          (niwa-coordination-acp-test--trace trace) "session/prompt")
                       payloads))))
        (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                  ((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch (lambda (&rest _) nil)))
                  ((symbol-function 'niwa-acp--send)
                   (lambda (connection call success &optional failure)
                     (funcall send connection call
                              (if (equal "session/prompt" (alist-get :method call))
                                  (lambda (result) (setq finish (lambda () (funcall success result))))
                                success)
                              failure)))
                  ((symbol-function 'niwa-agent-control-enqueue-session-mail)
                   (lambda (recipient record done &optional prepare)
                     (if (string-search marker (plist-get record :payload))
                         (progn
                           (cl-incf attempts)
                           (funcall enqueue recipient record
                                    (lambda (success _error) (should success) (setq ack done)) prepare))
                       (funcall enqueue recipient record done prepare)))))
          (setq attempts 0)
          (when native
            (niwa-claude-code-register)
            (if report
                (niwa-model-set-session-provider
                 owner (niwa-model-resolve-provider "Claude Code:sonnet") chat)
              (setq launch '(:model "Claude Code:sonnet")
                    niwa-launch-menu '((niwa-implement "co-test:co-main" "Claude Code:sonnet")))))
          (setq request (if report (niwa-coordination-test--delegate owner "Inspect the fixture.")
                          (niwa-coordination-delegate owner marker launch)))
          (let* ((id (plist-get request :id))
                 (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
                 (helper (buffer-local-value 'niwa--session task))
                 (target (if report chat task))
                 (receiver (if report owner helper))
                 (target-id (niwa-session-session-id receiver))
                 (segment (niwa-session-current-segment receiver))
                 (mail-id (concat (if report "report:" "request:") id)))
            (when report
              (niwa-test--await 5 "Task did not read assignment"
                (niwa-coordination--assignment-consumed-p task id))
              (niwa-coordination-report helper marker))
            (niwa-test--await 5 "Original mail did not reach the engine"
              (and ack (= 1 (received)) (or (not native) finish)
                   (not (niwa-agent-control-session-mail-record receiver mail-id))))
            (if report
                (progn (niwa-abort target) (when native (funcall finish)))
              ;; An outstanding child keeps the finished task from settling as lost.
              (niwa-coordination-test--delegate helper "Check the nested fixture.")
              (niwa-coordination-acp-test--finish-turn target finish))
            (niwa-test--await 5 "Recipient's turn did not end" (not (niwa-turn-busy-p target)))
            (should (eq phase (plist-get (niwa-coordination--get workspace id) :status)))
            (with-current-buffer target (niwa-compact-target--apply "Summary of previous work."))
            (should (= (1+ segment) (niwa-session-current-segment receiver)))
            (let (kill-buffer-query-functions)
              (kill-buffer (buffer-local-value 'niwa--view-buffer target))
              (kill-buffer target))
            (should-not (niwa-coordination--live-buffer target-id))
            (if report (setq chat (niwa-coordination-chat workspace)
                             owner (buffer-local-value 'niwa--session chat)
                             target chat)
              (niwa-coordination-replay owner)
              (setq target (niwa-coordination--live-buffer target-id)))
            (should (buffer-live-p target))
            (should (= 1 attempts))
            (should (= 1 (received)))
            (should-not (niwa-agent-control-session-mail-record
                         (buffer-local-value 'niwa--session target) mail-id))
            (should (eq (if report 'delivered 'awaiting)
                        (plist-get (niwa-coordination--get workspace id) :status)))))))))

(niwa-deftest niwa-coordination-replay/receipts-survive-segment-rotation ()
  ,test
  (test)
  :doc "gptel report"
  (niwa-coordination-acp-test--replay-after-rotation 'gptel 'REPORT)
  :doc "ACP report"
  (niwa-coordination-acp-test--replay-after-rotation 'acp 'REPORT)
  :doc "gptel assignment"
  (niwa-coordination-acp-test--replay-after-rotation 'gptel 'REQUEST)
  :doc "ACP assignment"
  (niwa-coordination-acp-test--replay-after-rotation 'acp 'REQUEST))

(defun niwa-coordination-acp-test--published-receipts (session)
  "Read SESSION's coordination receipt IDs from the published head."
  (plist-get (read (niwa-session-artifacts-read-artifact session "session.meta.eld"))
             :coordination-receipts))

(defun niwa-coordination-acp-test--retry-after-prune (engine)
  "Keep a prepared report retry out of ENGINE after its receipt is pruned."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (owner (buffer-local-value 'niwa--session chat))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (native (eq engine 'acp))
           (trace (file-name-concat root "late-retry.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           (submit (symbol-function 'niwa-session-publication-submit))
           (report "Report already read before its retry resumes.")
           mail-id first first-ack retry retry-result)
      (cl-labels ((received ()
                    (cl-count-if
                     (lambda (payload) (string-search report payload))
                     (if native
                         (niwa-coordination-acp-test--sent
                          (niwa-coordination-acp-test--trace trace) "session/prompt")
                       payloads))))
        (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                  ((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (&rest _) '(:meta ((responseText . "Owner response."))))))
                  ((symbol-function 'niwa-agent-control-enqueue-session-mail)
                   (lambda (session record done &optional prepare)
                     (funcall enqueue session record
                              (if (and (not first) (equal report (plist-get record :payload)))
                                  (lambda (ok err)
                                    (should ok)
                                    (setq first-ack (lambda () (funcall done ok err))))
                                done)
                              prepare)))
                  ((symbol-function 'niwa-session-publication-submit)
                   (lambda (session prepare acknowledge &optional ids &rest args)
                     (if (and (eq owner session) mail-id (member mail-id ids))
                         (progn
                           (if first
                               (setq retry
                                     (lambda ()
                                       (apply submit session prepare
                                              (lambda (ok err)
                                                (setq retry-result (cons ok err))
                                                (funcall acknowledge ok err)) ids args)))
                             (setq first (lambda () (apply submit session prepare acknowledge ids args))))
                           :pending)
                       (apply submit session prepare acknowledge ids args)))))
          (when native
            (niwa-claude-code-register)
            (niwa-model-set-session-provider
             owner (niwa-model-resolve-provider "Claude Code:sonnet") chat))
          (let* ((request (niwa-coordination-test--delegate owner "Do the work."))
                 (id (plist-get request :id))
                 (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
            (niwa-test--await 5 "Task did not read assignment"
              (niwa-coordination--assignment-consumed-p task id))
            (setq mail-id (concat "report:" id)
                  niwa-coordination-test--answers '("First." "Second." "Third."))
            (niwa-coordination-report (buffer-local-value 'niwa--session task) report)
            (should first)
            (niwa-coordination-replay owner)
            (should retry)
            (should (eq 'delivering (plist-get (niwa-coordination--get workspace id) :status)))
            (funcall first)
            (niwa-test--await 10 "Original report did not reach the engine"
              (and first-ack (= 1 (received)) (not (niwa-turn-busy-p chat))))
            (niwa-session-artifacts-save owner chat nil t)
            (should (equal (list mail-id) (niwa-coordination-acp-test--published-receipts owner)))
            (funcall first-ack)
            (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
            (with-current-buffer chat (niwa-compact-target--apply "Summary without report contents."))
            (should-not (niwa-coordination-acp-test--published-receipts owner))
            (funcall retry)
            (niwa-test--await 10 "Report retry not acknowledged" retry-result)
            (should (car retry-result))
            (let ((turn (niwa-session-turn-count owner)))
              (with-current-buffer view
                (niwa-view-composer-insert "A later unrelated prompt.")
                (niwa-view-send))
              (niwa-test--await 10 "Unrelated turn did not finish"
                (and (> (niwa-session-turn-count owner) turn) (not (niwa-turn-busy-p chat)))))
            (should (= 1 (received)))
            (should-not (niwa-agent-control-session-mail-record owner mail-id))))))))

(niwa-deftest niwa-coordination-replay/prepared-retry-after-prune (:quiet t)
  ,test
  (test)
  :doc "gptel"
  (niwa-coordination-acp-test--retry-after-prune 'gptel)
  :doc "ACP"
  (niwa-coordination-acp-test--retry-after-prune 'acp))

(defun niwa-coordination-acp-test--replay-after-rollback (engine)
  "Keep a skipped retry from dropping ENGINE's report on a fresh replay."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (owner (buffer-local-value 'niwa--session chat))
           (native (eq engine 'acp))
           (trace (file-name-concat root "rollback.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           (submit (symbol-function 'niwa-session-publication-submit))
           (report "Report retained after rollback.")
           (submitted 0) first stale overlapped stale-result)
      (cl-labels ((received ()
                    (cl-count-if
                     (lambda (payload) (string-search report payload))
                     (if native
                         (niwa-coordination-acp-test--sent
                          (niwa-coordination-acp-test--trace trace) "session/prompt")
                       payloads))))
        (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                  ((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (&rest _) '(:meta ((responseText . "Owner response.")))))))
          (when native
            (niwa-claude-code-register)
            (niwa-model-set-session-provider
             owner (niwa-model-resolve-provider "Claude Code:sonnet") chat))
          (let* ((request (niwa-coordination-test--delegate owner "Do the work."))
                 (id (plist-get request :id))
                 (mail-id (concat "report:" id))
                 (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
            (niwa-test--await 5 "Task did not read assignment"
              (niwa-coordination--assignment-consumed-p task id))
            (setq niwa-coordination-test--answers '("Owner response."))
            (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                       (lambda (to record done &optional prepare)
                         (funcall enqueue to record
                                  (if (and (= 1 submitted) (equal mail-id (plist-get record :id)))
                                      (lambda (ok error)
                                        (setq stale-result (list ok error))
                                        (funcall done ok error))
                                    done)
                                  prepare)))
                      ((symbol-function 'niwa-session-publication-submit)
                       (lambda (session prepare acknowledge &optional ids &rest args)
                         (if (not (and (eq owner session) (member mail-id ids)))
                             (apply submit session prepare acknowledge ids args)
                           (pcase (cl-incf submitted)
                             (1 (setq first
                                      (lambda ()
                                        (apply submit session (lambda () (error "Fixture rollback"))
                                               acknowledge ids args))))
                             (2 (setq stale
                                      (lambda ()
                                        (apply submit session
                                               (lambda ()
                                                 (prog1 (funcall prepare)
                                                   (niwa-coordination-replay owner)
                                                   (setq overlapped t)))
                                               acknowledge ids args))))
                             (3 (apply submit session prepare acknowledge ids args))
                             (_ (ert-fail "Unexpected report attempt")))
                           :pending))))
              (niwa-coordination-report (buffer-local-value 'niwa--session task) report)
              (niwa-coordination-replay owner)
              (should (= 2 submitted))
              (funcall first)
              (niwa-test--await 8 "Failed commit did not restore report"
                (eq 'reported (plist-get (niwa-coordination--get workspace id) :status)))
              (should (equal report (plist-get (niwa-coordination--get workspace id) :report)))
              (funcall stale)
              (niwa-test--await 8 "Fresh replay did not interleave" overlapped)
              (should (= 3 submitted))
              (niwa-session-publication-barrier owner)
              (niwa-test--await 8 "Report did not reach the engine"
                (and (= 1 (received)) (not (niwa-turn-busy-p chat))))
              (should (equal '(nil skipped) stale-result))
              (let ((settled (niwa-coordination--get workspace id)))
                (should (eq 'delivered (plist-get settled :status)))
                (should-not (plist-get settled :report))))))))))

(niwa-deftest niwa-coordination-replay/skipped-retry-after-rollback (:quiet t)
  ,test
  (test)
  :doc "gptel"
  (niwa-coordination-acp-test--replay-after-rollback 'gptel)
  :doc "ACP"
  (niwa-coordination-acp-test--replay-after-rollback 'acp))

(defun niwa-coordination-acp-test--queue-acknowledged-reports (session first end)
  "Queue fixture reports FIRST through END (exclusive) for SESSION in one commit."
  (let ((workspace (niwa-session-workspace session)) rows records result)
    (cl-loop for i from first below end
             for id = (format "r-fixture-%d" i)
             for sender = (format "task-%d" i)
             do (push (list :id id :status 'delivered :recipient-id sender
                            :requester-id (niwa-session-session-id session)) rows)
             do (push (list :type 'REPORT :id (concat "report:" id)
                            :sender sender :recipient "/root"
                            :payload (format "Fixture report %d." i) :timestamp (current-time)) records))
    (niwa-agent-control--enqueue-records
     session "/root" (nreverse records) 'session-mail
     (lambda (ok error) (setq result (cons ok error))))
    (niwa-test--await 10 "Report batch did not commit" result)
    (should (car result))
    (niwa-coordination--with-store
     workspace
     (lambda (store)
       (niwa-coordination--write
        workspace (plist-put store :requests (append (plist-get store :requests) rows)))))))

(defun niwa-coordination-acp-test--prompt-and-wait (buffer prompt)
  "Send PROMPT in BUFFER and wait for its turn to settle."
  (let* ((session (buffer-local-value 'niwa--session buffer))
         (turn (niwa-session-turn-count session)))
    (setq niwa-coordination-test--answers '("Owner response."))
    (with-current-buffer (buffer-local-value 'niwa--view-buffer buffer)
      (niwa-view-composer-insert prompt)
      (niwa-view-send))
    (niwa-test--await 10 "Owner turn did not finish"
      (and (> (niwa-session-turn-count session) turn) (not (niwa-turn-busy-p buffer))))))

(defun niwa-coordination-acp-test--save-at-settled-cap (engine)
  "Save ENGINE's transcript after consuming 65 acknowledged reports."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (owner (buffer-local-value 'niwa--session chat))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0))
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (&rest _) '(:meta ((responseText . "Owner response."))))))
                ((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
        (when (eq engine 'acp)
          (niwa-claude-code-register)
          (niwa-model-set-session-provider
           owner (niwa-model-resolve-provider "Claude Code:sonnet") chat))
        (niwa-coordination-acp-test--queue-acknowledged-reports owner 0 65)
        (niwa-coordination-acp-test--prompt-and-wait chat "Read the reports.")
        (with-current-buffer chat
          (should (= 65 (length (niwa-transcript-audit-buffer-spans 'mailbox-receipt)))))
        (niwa-session-artifacts-save owner chat nil t)
        (should-not (niwa-coordination-acp-test--published-receipts owner))))))

(niwa-deftest niwa-coordination-replay/save-prunes-acknowledged-receipts (:quiet t)
  ,test
  (test)
  :doc "gptel"
  (niwa-coordination-acp-test--save-at-settled-cap 'gptel)
  :doc "ACP"
  (niwa-coordination-acp-test--save-at-settled-cap 'acp))

(niwa-deftest niwa-coordination-replay/fork-rewind-prunes-inherited-receipts (:quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (parent (buffer-local-value 'niwa--session chat)))
      (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
        (niwa-coordination-acp-test--queue-acknowledged-reports parent 0 32)
        (niwa-coordination-acp-test--prompt-and-wait chat "Read first reports.")
        (niwa-session-artifacts-save parent chat t)
        (with-current-buffer chat
          (should (= 32 (length (niwa-transcript-audit-buffer-spans 'mailbox-receipt))))
          (niwa-compact-target--apply "Summary without report contents."))
        (niwa-coordination-acp-test--queue-acknowledged-reports parent 32 65)
        (niwa-coordination-acp-test--prompt-and-wait chat "Read remaining reports.")
        (niwa-session-artifacts-save parent chat t)
        (let* ((target (cdr (cl-find-if (lambda (entry) (= 2 (plist-get (cdr entry) :cum-turn)))
                                        (niwa-session-rewind--prompt-candidates parent))))
               (child (niwa-session-fork-create chat target 'conversation))
               (session (buffer-local-value 'niwa--session child)))
          (should-not (equal (niwa-session-session-id parent) (niwa-session-session-id session)))
          (with-current-buffer child
            (should (= 33 (length (niwa-transcript-audit-buffer-spans 'mailbox-receipt)))))
          (niwa-coordination-acp-test--prompt-and-wait child "Discard this turn.")
          (niwa-session-artifacts-save session child t)
          (should (niwa-session-rewind-rewind child target 'after 'conversation (lambda (_) t)))
          (should (= 2 (niwa-session-turn-count session)))
          (should-not (niwa-coordination-acp-test--published-receipts session)))))))

(defun niwa-coordination-acp-test--rewind-receipts (engine across-segments)
  "Rewind ENGINE across a report or keep it in an earlier segment.
ACROSS-SEGMENTS keeps the report and rewinds in segment two."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (owner (buffer-local-value 'niwa--session chat))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (native (eq engine 'acp))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           (report "Report whose acknowledgement was lost.")
           (attempts 0) request id receipt ack target rewound failure)
      (cl-labels ((owner-prompt (text)
                    (let ((turn (niwa-session-turn-count owner)))
                      (setq niwa-coordination-test--answers '("Owner response."))
                      (with-current-buffer view
                        (niwa-view-composer-insert text)
                        (niwa-view-send))
                      (niwa-test--await 10 "Owner turn did not finish"
                        (and (> (niwa-session-turn-count owner) turn) (not (niwa-turn-busy-p chat))))
                      (niwa-session-artifacts-save owner chat nil t)
                      (car (last (niwa-session-artifacts-fork-point-spans chat))))))
        (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                  ((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (&rest _) '(:meta ((responseText . "Owner response.")
                                                (responseMessageId . "fixture-answer"))))))
                  ((symbol-function 'niwa-claude-code-fork-histories)
                   (lambda (histories done &optional _)
                     (funcall done histories nil #'ignore)
                     :pending))
                  ((symbol-function 'niwa-agent-control-enqueue-session-mail)
                   (lambda (recipient record done &optional prepare)
                     (if (equal report (plist-get record :payload))
                         (progn
                           (cl-incf attempts)
                           (funcall enqueue recipient record
                                    (lambda (ok _) (should ok) (setq ack done)) prepare))
                       (funcall enqueue recipient record done prepare)))))
          (when native
            (niwa-claude-code-register)
            (niwa-model-set-session-provider
             owner (niwa-model-resolve-provider "Claude Code:sonnet") chat))
          (unless across-segments (setq target (owner-prompt "Keep this turn.")))
          (setq niwa-coordination-test--answers nil
                request (niwa-coordination-test--delegate owner "Do the work.")
                id (plist-get request :id)
                receipt (concat "report:" id))
          (let ((task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
            (niwa-test--await 5 "Task did not read assignment"
              (niwa-coordination--assignment-consumed-p task id))
            (unless native (setq niwa-coordination-test--answers '("Report received.")))
            (niwa-coordination-report (buffer-local-value 'niwa--session task) report))
          (niwa-test--await 10 "Report turn did not finish"
            (and ack (not (niwa-agent-control-session-mail-record owner receipt))
                 (not (niwa-turn-busy-p chat))))
          (niwa-session-artifacts-save owner chat nil t)
          (should (equal (list receipt) (niwa-coordination-acp-test--published-receipts owner)))
          (should (eq 'delivering (plist-get (niwa-coordination--get workspace id) :status)))
          (when across-segments
            (with-current-buffer chat (niwa-compact-target--apply "Summary without report contents."))
            (setq target (owner-prompt "Keep this turn in segment two."))
            (owner-prompt "Discard this turn."))
          (should target)
          (setq target (plist-put target :segment (if across-segments 2 1)))
          (niwa-session-rewind-rewind
           chat target 'after 'conversation (lambda (_) t)
           (lambda (result error) (setq rewound result failure error)))
          (niwa-test--await 10 "Rewind did not finish" (or rewound failure))
          (should-not failure)
          (should (= (if across-segments 2 1) (niwa-session-current-segment owner)))
          (should (equal (and across-segments (list receipt))
                         (niwa-coordination-acp-test--published-receipts owner)))
          (should (= (if across-segments 1 2) attempts)))))))

(niwa-deftest niwa-coordination-replay/rewind-retains-only-prefix-receipts (:quiet t)
  ,test
  (test)
  :doc "gptel, receipt in segment one and Rewind cut in segment two"
  (niwa-coordination-acp-test--rewind-receipts 'gptel t)
  :doc "ACP, receipt in segment one and Rewind cut in segment two"
  (niwa-coordination-acp-test--rewind-receipts 'acp t)
  :doc "gptel, receipt after the cut in the same segment"
  (niwa-coordination-acp-test--rewind-receipts 'gptel nil)
  :doc "ACP, receipt after the cut in the same segment"
  (niwa-coordination-acp-test--rewind-receipts 'acp nil))

(niwa-deftest niwa-coordination-replay/compaction-prunes-only-acknowledged-receipts ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (owner (buffer-local-value 'niwa--session chat))
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           pending-acks unacknowledged)
      (dotimes (index 13)
        (let* ((request (niwa-coordination-test--delegate owner (format "Task %d." index)))
               (id (plist-get request :id))
               (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
               (mail-id (concat "report:" id))
               (marker (format "Report %d." index)))
          (niwa-test--await 5 "Task never read the assignment"
            (niwa-coordination--assignment-consumed-p task id))
          (setq niwa-coordination-test--answers '("Report received."))
          (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                     (lambda (session record done &optional prepare)
                       (funcall enqueue session record
                                (lambda (ok err)
                                  (should ok)
                                  (if (< index 12)
                                      (push (lambda () (funcall done ok err)) pending-acks)
                                    (setq unacknowledged mail-id)))
                                prepare))))
            (niwa-coordination-report (buffer-local-value 'niwa--session task) marker)
            (niwa-test--await 5 "Report never reached its requester"
              (and (cl-some (lambda (payload) (string-search marker payload)) payloads)
                   (not (niwa-turn-busy-p chat)))))
          (should (eq 'delivering (plist-get (niwa-coordination--get workspace id) :status)))
          (niwa-abort task)
          (niwa-session-artifacts-save owner chat nil t)
          (when (= index 11)
            (should (= 12 (length pending-acks)
                       (length (niwa-coordination-acp-test--published-receipts owner))))
            (mapc #'funcall pending-acks)
            (with-current-buffer chat (niwa-compact-target--apply "Twelve tasks completed."))
            (should-not (niwa-coordination-acp-test--published-receipts owner)))))
      (should unacknowledged)
      (with-current-buffer chat (niwa-compact-target--apply "One acknowledgement is missing."))
      (should (equal (list unacknowledged) (niwa-coordination-acp-test--published-receipts owner))))))

(defun niwa-coordination-acp-test--waiting-for-subtask (engine &optional outcome close)
  "End a helper's turn on ENGINE before its subtask reaches OUTCOME.
OUTCOME is nil for a report, `aborted', or `lost'.  CLOSE tests reopening."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (acp-send (symbol-function 'niwa-acp--send))
           (native (eq engine 'acp))
           (launch (and native '(:model "Claude Code:sonnet")))
           finish pending)
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch (lambda (&rest _) nil)))
                ((symbol-function 'niwa-acp--send)
                 (lambda (connection request success &optional failure)
                   (funcall acp-send connection request
                            (if (equal "session/prompt" (alist-get :method request))
                                (lambda (result)
                                  (setq finish (lambda () (funcall success result))
                                        pending (alist-get :params request)))
                              success)
                            failure))))
        (when native
          (niwa-claude-code-register)
          (setq niwa-launch-menu '((niwa-implement "co-test:co-main" "Claude Code:sonnet"))))
        (let* ((request (niwa-coordination-test--delegate session "Review the changes" launch))
               (id (plist-get request :id))
               (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
               (helper (buffer-local-value 'niwa--session task)))
          (niwa-test--await 5 "Helper did not read assignment"
            (and (niwa-coordination--assignment-consumed-p task id)
                 (if native finish payloads)))
          (let* ((finish-helper (prog1 finish (setq finish nil pending nil)))
                 (subtask (niwa-coordination-test--delegate helper "Check the test output" launch))
                 (child-id (plist-get subtask :id))
                 (child (niwa-coordination--live-buffer (plist-get subtask :recipient-id))))
            (niwa-test--await 5 "Subtask did not read assignment"
              (and (niwa-coordination--assignment-consumed-p child child-id)
                   (if native finish (= 2 (length payloads)))))
            (niwa-coordination-acp-test--finish-turn task finish-helper)
            (niwa-test--await 5 "Helper turn did not end" (not (niwa-turn-busy-p task)))
            (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
            (should (eq 'awaiting (plist-get (niwa-coordination--get workspace child-id) :status)))
            (if outcome
                (progn
                  (when close
                    (let (kill-buffer-query-functions)
                      (kill-buffer (buffer-local-value 'niwa--view-buffer task))
                      (kill-buffer task))
                    (should-not (niwa-coordination--live-buffer (plist-get request :recipient-id))))
                  (if (eq outcome 'aborted) (niwa-abort child)
                    (niwa-coordination-acp-test--finish-turn child finish))
                  (niwa-test--await 5 "Child did not settle"
                    (eq outcome (plist-get (niwa-coordination--get workspace child-id) :status)))
                  (when close
                    (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
                    (setq task (niwa-coordination--session-buffer workspace (plist-get request :recipient-id))
                          helper (buffer-local-value 'niwa--session task))
                    (should (buffer-live-p task)))
                  (should-not (niwa-turn-busy-p task))
                  (should-not (niwa-agent-control-context-mailbox helper))
                  (niwa-coordination-replay session)
                  (should (eq 'lost (plist-get (niwa-coordination--get workspace id) :status)))
                  (with-current-buffer chat (niwa-cmd--clear nil)))
              (with-current-buffer child (niwa-coordination-report niwa--session "The tests passed"))
              (niwa-test--await 5 "Subtask report did not reach the next helper prompt"
                (if native (string-search "The tests passed" (format "%S" pending))
                  (cl-some (lambda (payload) (string-search "The tests passed" payload)) payloads)))
              (with-current-buffer task (niwa-coordination-report helper "Change reviewed"))
              (niwa-test--await 5 "Final report did not reach the requester"
                (cl-some (lambda (payload) (string-search "Change reviewed" payload)) payloads))
              (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status))))))))))

(niwa-deftest niwa-coordination-report/helper-waits-for-subtask-across-turns ()
  ,test
  (test)
  :doc "gptel"
  (niwa-coordination-acp-test--waiting-for-subtask 'gptel)
  :doc "ACP"
  (niwa-coordination-acp-test--waiting-for-subtask 'acp))

(niwa-deftest niwa-coordination-report/last-child-loss-releases-idle-parent ()
  ,test
  (test)
  :doc "gptel child aborted"
  (niwa-coordination-acp-test--waiting-for-subtask 'gptel 'aborted)
  :doc "ACP child aborted"
  (niwa-coordination-acp-test--waiting-for-subtask 'acp 'aborted)
  :doc "gptel child lost"
  (niwa-coordination-acp-test--waiting-for-subtask 'gptel 'lost)
  :doc "ACP child lost"
  (niwa-coordination-acp-test--waiting-for-subtask 'acp 'lost))

(niwa-deftest niwa-coordination-report/reopen-releases-parent-after-child-loss (:quiet t)
  ,test
  (test)
  :doc "gptel child aborted"
  (niwa-coordination-acp-test--waiting-for-subtask 'gptel 'aborted t)
  :doc "ACP child aborted"
  (niwa-coordination-acp-test--waiting-for-subtask 'acp 'aborted t)
  :doc "gptel child lost"
  (niwa-coordination-acp-test--waiting-for-subtask 'gptel 'lost t)
  :doc "ACP child lost"
  (niwa-coordination-acp-test--waiting-for-subtask 'acp 'lost t))

(niwa-deftest niwa-coordination-delegate/acp-engine-receives-what-was-requested ()
  (niwa-coordination-test--with-workspace
    (let* ((trace (file-name-concat root "acp-trace.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace)
                                      process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (acp-send (symbol-function 'niwa-acp--send))
           finish-sonnet)
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (&rest _) '(:meta ((responseText . "Task acknowledged"))))))
                ((symbol-function 'niwa-acp--send)
                 (lambda (connection request success &optional failure)
                   (funcall acp-send connection request
                            (if (and (equal "session/prompt" (alist-get :method request))
                                     (string-search "Investigate #42" (format "%S" request)))
                                (lambda (result)
                                  (setq finish-sonnet (lambda () (funcall success result))))
                              success)
                            failure))))
        (niwa-claude-code-register)
        (setq niwa-launch-menu '((niwa-implement "Claude Code:sonnet"
                                                 "Claude Code:opus")))
        (let* ((chat (niwa-coordination-chat workspace))
               (view (buffer-local-value 'niwa--view-buffer chat))
               (chat-session (buffer-local-value 'niwa--session chat)))
          ;; Control: the sentinel is in the sender engine's own payload first.
          (with-current-buffer view
            (niwa-view-composer-insert "PRIVATE-SENTINEL-7f3a owner only.")
            (niwa-view-send))
          (niwa-test--await 5 "The chat turn never reached its engine"
            (cl-some (lambda (p) (string-match-p "PRIVATE-SENTINEL" p)) payloads))
          (let* ((sonnet (niwa-coordination-test--delegate
                          chat-session "Investigate #42 and report."
                          '(:model "Claude Code:sonnet")))
                 (opus (niwa-coordination-test--delegate
                        chat-session "Check the other helper." '(:model "Claude Code:opus")))
                 (task (niwa-coordination--live-buffer (plist-get sonnet :recipient-id))))
            (should (equal "Claude Code:sonnet" (niwa-model-current-provider-label task)))
            (niwa-test--await 10 "The assignments never reached the ACP engines"
              (let ((prompts (niwa-coordination-acp-test--sent
                              (niwa-coordination-acp-test--trace trace) "session/prompt")))
                (and (cl-some (lambda (p) (string-match-p "Investigate #42" p)) prompts)
                     (cl-some (lambda (p) (string-match-p "Check the other helper" p))
                              prompts))))
            (let* ((messages (niwa-coordination-acp-test--trace trace))
                   (news (niwa-coordination-acp-test--sent messages "session/new")))
              ;; Both model choices are effective on the engine; the roster is the
              ;; MCP server alone, never a native tool.
              (should (cl-some (lambda (p) (string-match-p "\"model\":\"sonnet\"" p)) news))
              (should (cl-some (lambda (p) (string-match-p "\"model\":\"opus\"" p)) news))
              (dolist (p news) (should (string-match-p "\"tools\":\\[\\]" p)))
              ;; Neither engine ever received the sender's private text or key.
              (dolist (m messages)
                (should-not (string-match-p "PRIVATE-SENTINEL\\|CREDENTIAL-SENTINEL"
                                            (json-serialize m)))))
            ;; End the chat's fixture turn and report before the task settles.
            (niwa-abort chat)
            (niwa-test--await 10 "The ACP task never answered" finish-sonnet)
            (niwa-coordination-report (buffer-local-value 'niwa--session task)
                                      "Tested SHA abc123: passed.")
            (funcall finish-sonnet)
            (niwa-test--await 10 "The ACP task never settled"
              (null (buffer-local-value 'niwa--current-request task)))
            ;; A direct steer from the owner reaches the same engine session.
            (with-current-buffer (buffer-local-value 'niwa--view-buffer task)
              (niwa-view-composer-insert "Also check the flaky test.")
              (niwa-view-send))
            (niwa-test--await 10 "The steer never reached the ACP engine"
              (cl-some (lambda (p) (string-match-p "flaky test" p))
                       (niwa-coordination-acp-test--sent
                        (niwa-coordination-acp-test--trace trace) "session/prompt")))
            (niwa-test--await 5 "The owner chat never read the report"
              (= 1 (cl-count-if (lambda (p) (string-match-p "abc123: passed" p))
                                payloads)))
            (should (eq 'delivered (plist-get (niwa-coordination--get
                                              workspace (plist-get sonnet :id)) :status)))
            (should (eq 'lost (plist-get (niwa-coordination--get
                                         workspace (plist-get opus :id)) :status)))))))))

(defun niwa-coordination-acp-test--report-during-abort (engine trigger)
  "Commit a report while ENGINE settles an abort of a TRIGGER turn."
  (niwa-coordination-test--with-workspace
    (let* ((trace (file-name-concat root "abort-trace.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (end (symbol-function 'niwa--turn-end-request))
           (deliver (symbol-function 'niwa-pending-inputs-schedule-held-input-delivery))
           (chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (after-teardown (and (eq engine 'acp) (not trigger)))
           held resume reoffered)
      (cl-labels ((prompts () (if (eq engine 'acp)
                                 (niwa-coordination-acp-test--sent
                                  (niwa-coordination-acp-test--trace trace) "session/prompt")
                               payloads))
                  (read-report () (cl-count-if (lambda (p) (string-search "ABORT-REPORT" p))
                                               (prompts))))
        (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                  ((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch (lambda (&rest _) nil)))
                  ((symbol-function 'niwa--turn-end-request)
                   (lambda (fsm)
                     (cond
                      ((and (not held) niwa--turn-resume
                            (eq chat (plist-get (niwa-engine-info fsm) :buffer)))
                       (when after-teardown (funcall end fsm))
                       (setq held fsm resume niwa--turn-resume)
                       'niwa-turn-pending)
                      ((not (and after-teardown (eq fsm held))) (funcall end fsm)))))
                  ((symbol-function 'niwa-pending-inputs-schedule-held-input-delivery)
                   (lambda (&optional buffer)
                     (when (eq buffer chat) (setq reoffered t))
                     (funcall deliver buffer))))
          (with-current-buffer chat
            (when (eq engine 'acp)
              (niwa-claude-code-register)
              (niwa-model-set-session-provider session (niwa-model-resolve-provider "Claude Code:sonnet") chat))
            ;; The prepared-outcome branch of `niwa--submit-generated-turn'
            ;; in niwa-chat.el sends :model-input without transcript whitespace.
            (niwa--submit-generated-turn
             "wait" nil nil (when (eq engine 'acp)
                              '(:transcript-input "wait" :model-input "wait"))
             trigger))
          (niwa-test--await 5 "The turn did not reach its engine"
            (cl-some (lambda (p) (string-search "wait" p)) (prompts)))
          (when (eq engine 'acp)
            (niwa-test--await 5 "The ACP peer did not enter its wait"
              (with-current-buffer chat
                (when-let* ((start (text-property-any (point-min) (point-max) 'gptel 'response))
                            (end (next-single-property-change start 'gptel nil (point-max))))
                  (equal "waiting" (buffer-substring-no-properties start end))))))
          (niwa-abort chat)
          (niwa-test--await 5 "The abort did not reach request teardown" resume)
          (should (eq 'aborted (plist-get (niwa-engine-info held) :niwa-terminal-status)))
          (niwa-agent-control-enqueue-session-mail
           session '(:type REPORT :id "abort-report" :sender "task" :recipient "/root"
                     :payload "ABORT-REPORT") #'ignore)
          (niwa-test--await 5 "The report did not commit and offer its wake"
            (and (niwa-agent-control-wake-pending-p session)
                 (or (not after-teardown)
                     (eq 'busy (buffer-local-value 'niwa-pending-inputs--wake-refusal chat)))))
          (should (niwa-turn-busy-p chat))
          (should (= 0 (read-report)))
          (funcall resume)
          (if trigger
              (progn
                (niwa-test--await 5 "The background abort did not settle" (not (niwa-turn-busy-p chat)))
                (should-not reoffered)
                (let ((unread (niwa-agent-control-wake-pending-p session)))
                  (should unread)))
            (niwa-test--await 5 "The owner chat never read the report"
              (and (= 1 (read-report)) (not (niwa-agent-control-wake-pending-p session))))))))))

(niwa-deftest niwa-coordination-report/during-abort (:quiet t)
  ,test
  (test)
  :doc "gptel user abort reoffers a report committed before settlement"
  (niwa-coordination-acp-test--report-during-abort 'gptel nil)
  :doc "ACP user abort reoffers a report committed before settlement"
  (niwa-coordination-acp-test--report-during-abort 'acp nil)
  :doc "aborting a background turn does not reoffer the wake"
  (niwa-coordination-acp-test--report-during-abort 'acp 'background-event))

;; An ACP owner chat is the requester here: its report arrives as the prompt the
;; engine is actually sent, for a gptel task and for an ACP task alike.
(niwa-deftest niwa-coordination-report/acp-chat-receives-it-for-either-task-engine ()
  (niwa-coordination-test--with-workspace
    (let* ((trace (file-name-concat root "acp-trace.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace)
                                      process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (n 0))
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (&rest _) '(:meta ((responseText . "Noted")))))))
        (niwa-claude-code-register)
        (setq niwa-launch-menu '((niwa-implement "Claude Code:sonnet"
                                                 "co-test:co-main")))
        (dolist (task-model '("co-test:co-main" "Claude Code:sonnet"))
          (let* ((text (format "Tested SHA abc%d: passed." (cl-incf n)))
                 (chat (niwa-coordination-chat workspace))
                 (session (buffer-local-value 'niwa--session chat)))
            (unless (equal "Claude Code:sonnet" (niwa-model-current-provider-label chat))
              (with-current-buffer chat
                (niwa-model-set-session-provider
                 session (niwa-model-resolve-provider "Claude Code:sonnet") chat)
                (niwa-session-artifacts-save session chat nil t)))
            (let* ((request (niwa-coordination-test--delegate
                             session (format "Run check %d." n)
                             (list :model task-model)))
                   (id (plist-get request :id))
                   (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
              (should (equal task-model (niwa-model-current-provider-label task)))
              (niwa-test--await 10 "The assignment never reached the task engine"
                (if (equal task-model "co-test:co-main")
                    (cl-some (lambda (p) (string-match-p (format "Run check %d" n) p))
                             payloads)
                  (cl-some (lambda (p) (string-match-p (format "Run check %d" n) p))
                           (niwa-coordination-acp-test--sent
                            (niwa-coordination-acp-test--trace trace) "session/prompt"))))
              ;; The ACP requester closes before the report; it is committed to its
              ;; saved mailbox without a turn.
              (let (kill-buffer-query-functions)
                (kill-buffer (buffer-local-value 'niwa--view-buffer chat))
                (kill-buffer chat))
              (niwa-coordination-report (buffer-local-value 'niwa--session task) text)
              (niwa-test--await 5 "The report was never committed"
                (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
              (cl-flet ((uptakes ()
                          (cl-count-if (lambda (p) (string-match-p (regexp-quote text) p))
                                       (niwa-coordination-acp-test--sent
                                        (niwa-coordination-acp-test--trace trace)
                                        "session/prompt"))))
                (should (= 0 (uptakes)))
                ;; Reopening runs the real replay and the ACP engine reads it once.
                (let ((reopened (niwa-coordination-chat workspace)))
                  (should (equal (niwa-session-session-id session)
                                 (niwa-session-session-id
                                  (buffer-local-value 'niwa--session reopened))))
                  (niwa-test--await 10 "The ACP chat engine never received the report"
                    (= 1 (uptakes)))
                  (niwa-test--await 10 "The ACP chat never settled"
                    (null (buffer-local-value 'niwa--current-request reopened)))
                  ;; The acknowledgement is lost after that uptake: replay finds the
                  ;; receipt and neither resends nor loses it, across another reopen.
                  (niwa-coordination--set-status workspace id 'delivering)
                  (niwa-coordination-replay (buffer-local-value 'niwa--session reopened))
                  (should (eq 'delivered (plist-get (niwa-coordination--get workspace id)
                                                    :status)))
                  (let (kill-buffer-query-functions)
                    (kill-buffer (buffer-local-value 'niwa--view-buffer reopened))
                    (kill-buffer reopened))
                  (niwa-coordination-chat workspace)
                  (sleep-for 0.5)
                  (should (= 1 (uptakes))))))))))))

(niwa-deftest niwa-coordination-clear/acp-compaction-with-outstanding-work
  (:doc "native compaction preserves a task and clear waits for durable report receipt"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((trace (file-name-concat root "acp-trace.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace)
                                      process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (events [((sessionUpdate . "compaction_update") (compactionId . "workspace-compact")
                      (status . "completed")
                      (summary . [((type . "text") (text . "WORKSPACE NATIVE SUMMARY"))]))]))
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (&rest _) (list :meta `((compactionEvents . ,events)))))))
        (niwa-claude-code-register)
        (let* ((chat (niwa-coordination-chat workspace))
               (view (buffer-local-value 'niwa--view-buffer chat))
               (owner (buffer-local-value 'niwa--session chat))
               (address (niwa-session-session-id owner))
               (request (niwa-coordination-test--delegate owner "Check fixture revision."))
               (id (plist-get request :id))
               (task-id (plist-get request :recipient-id))
               (task (niwa-coordination--live-buffer task-id))
               (segment (niwa-session-current-segment owner))
               (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
               (report "ACPCHECK-6a93: passed.")
               held turn)
          (niwa-test--await 5 "Task never started" (= 1 (length payloads)))
          (setq turn (buffer-local-value 'niwa--current-request task))
          (should turn)
          (with-current-buffer chat
            (niwa-model-set-session-provider
             owner (niwa-model-resolve-provider "Claude Code:sonnet") chat))
          (niwa-coordination-test--assert-clear-blocked chat request task turn)
          (with-current-buffer view
            (niwa-view-composer-insert "Continue work as the context compacts.")
            (niwa-view-send))
          (niwa-test--await 10 "Native compaction did not finish"
            (and (> (niwa-session-current-segment owner) segment)
                 (not (buffer-local-value 'niwa--current-request chat))))
          (should (with-current-buffer chat
                    (string-search "WORKSPACE NATIVE SUMMARY" (buffer-string))))
          (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
          ;; Delay the real mailbox handoff, not the state that /clear reads.
          (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                     (lambda (&rest args) (setq held args))))
            (niwa-coordination-report (buffer-local-value 'niwa--session task) report)
            (should held)
            (niwa-coordination-test--assert-clear-blocked chat request task turn))
          (apply enqueue held)
          (niwa-test--await 10 "ACP chat did not take up the report"
            (and (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status))
                 (cl-some (lambda (p) (string-search report p))
                          (niwa-coordination-acp-test--sent
                           (niwa-coordination-acp-test--trace trace) "session/prompt"))
                 (not (buffer-local-value 'niwa--current-request chat))))
          (with-current-buffer chat
            (cl-letf (((symbol-function 'yes-or-no-p) #'always)) (niwa-cmd--clear nil))
            (should-not (string-search "WORKSPACE NATIVE SUMMARY" (buffer-string))))
          (should (equal address (niwa-session-session-id
                                  (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))))
          (should (= 1 (cl-count-if
                        (lambda (p) (string-search report p))
                        (niwa-coordination-acp-test--sent
                         (niwa-coordination-acp-test--trace trace) "session/prompt")))))))))

(provide 'test-niwa-coordination-acp)
;;; test-niwa-coordination-acp.el ends here
