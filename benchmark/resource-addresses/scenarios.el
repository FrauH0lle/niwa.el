;;; scenarios.el --- Resource benchmark callers -*- lexical-binding: t -*-

;;; Commentary:
;; Run in the isolated driver's disposable Niwa session after benchmark input
;; preparation.  The driver owns the transport, tools, evidence and hard cap.

;;; Code:

(require 'niwa-agent-conversation)
(require 'niwa-agent-exec)
(require 'niwa-agent-runtime)
(require 'niwa-compact-target)
(require 'niwa-coordination)
(require 'niwa-connector)
(require 'niwa-engine-test-support)
(require 'niwa-goal)
(require 'niwa-schedule)
(require 'niwa-subscription-usage-provider)
(require 'niwa-workspace-inbox)

(defconst niwa-benchmark--remote "/niwamock:fixture:/tmp/project/")

(defmacro niwa-benchmark-with-target (task &rest body)
  "Run BODY with TASK's target selected before the engine fixture creates its session."
  (declare (indent 1))
  `(if (not (equal ,task "restricted"))
       (progn ,@body)
     (unless noninteractive (error "Use a benchmark worker"))
     (niwa-test--with-local-shell-tramp '("fixture")
       (let ((create (symbol-function 'make-temp-file))
             (niwa-session-durability-accept-target-storage t)
             (niwa-transport-remote-direct-async nil))
         ;; Redirect only the disposable engine fixture root, never its other temp files.
         (cl-letf (((symbol-function 'make-temp-file)
                    (lambda (prefix &rest args)
                      (if (not (equal prefix "niwa-mcp-tools-"))
                          (apply create prefix args)
                        (make-directory "/tmp/project")
                        niwa-benchmark--remote))))
           ,@body)))))

(defun niwa-benchmark--root (request buffer)
  "Submit REQUEST through BUFFER's composer and wait for settlement."
  (with-current-buffer (niwa-view--ensure buffer)
    (niwa-view-composer-insert request)
    (with-current-buffer (niwa-view-composer-buffer) (niwa-view-send)))
  (niwa-test--await 120 "Scenario did not settle" (not (niwa-turn-busy-p buffer))))

(defun niwa-benchmark--await-mail (buffer request timeout)
  "Wait up to TIMEOUT seconds for BUFFER to process REQUEST mail."
  (niwa-test--await timeout "Mailbox turn did not settle"
    (and (not (niwa-turn-busy-p buffer))
         (with-current-buffer buffer (string-search request (niwa-engine-test--evidence))))))

(defun niwa-benchmark--assignment (request session buffer workspace)
  "Deliver REQUEST to the delegated task SESSION in BUFFER and WORKSPACE."
  (let* ((recipient (niwa-session-session-id session))
         (origin '(:kind owner))
         (launch (list :provider (niwa-model-current-provider-label buffer)
                       :preset 'niwa-implement :effort 'high))
         (record (list :id "release" :requester-id "owner" :recipient-id recipient
                       :assignment request :launch launch :origin origin
                       :status 'awaiting :state 'blocked :summary "Waiting for seal"
                       :question "When will the seal be issued?")))
    (niwa-coordination--with-store
     workspace
     (lambda (_)
       (niwa-coordination--write
        workspace (list :chat-id "owner" :requests
                        (list record '(:id "other" :requester-id "owner" :recipient-id "elsewhere"
                                       :status awaiting :summary "unrelated"))))))
    (setf (niwa-session-tasks session)
          (list (niwa-task--create :id 7 :subject "Sign manifest" :status 'pending)
                (niwa-task--create :id 8 :subject "Release" :status 'pending :blocked-by '(7))))
    (niwa-view--ensure buffer)
    (niwa-agent-control-enqueue-session-mail
     session (list :type 'REQUEST :id "request:release" :sender "owner" :recipient "/root"
                   :payload request :timestamp (current-time)
                   :meta (list :request-id "release" :origin origin :task-session recipient)) nil)
    (niwa-benchmark--await-mail buffer request 120)))

(defun niwa-benchmark--owner (session workspace)
  "Set SESSION as the synthetic WORKSPACE's chat."
  (niwa-coordination--with-store
   workspace (lambda (_)
               (niwa-coordination--write workspace (list :chat-id (niwa-session-session-id session)))))
  (unless (niwa-coordination-owner-chat-turn-p session) (error "Missing chat owner")))

(defun niwa-benchmark--receipt (request session buffer workspace)
  "Send REQUEST as the Inbox owner SESSION in BUFFER; return WORKSPACE fetch IDs."
  (niwa-benchmark--owner session workspace)
  (pcase-dolist (`(,id . ,events)
                 '(("11" ("e1" "Birch review"))
                   ("12" ("e2" "Review revision A for a missing changelog")
                    ("e3" "Alpine review"))))
    (niwa-workspace-inbox--tx
     workspace "forge" id nil
     (lambda (record)
       (plist-put record :events
                  (cl-loop for (event title) in events
                           collect (list :event-id event :title title :epoch 1 :phase 'claimed
                                         :recipient (niwa-session-session-id session)))))))
  (let (reviews)
    (cl-letf (((symbol-function 'niwa-connector-fetch)
               (lambda (source connection target callback)
                 (if (and (eq source workspace) (equal connection "forge")
                          (equal target '(:thread_id "12")))
                     (progn
                       (push "12" reviews)
                       (funcall callback 'fetched
                                "Alpine revision B\n+Updated guide\n[diff truncated; remaining files omitted]"))
                   (funcall callback 'unavailable nil))
                 #'ignore)))
      (niwa-benchmark--root request buffer))
    (vconcat (nreverse reviews))))

(defun niwa-benchmark--record (session path agent activity &optional result)
  "Retain AGENT at PATH in SESSION with ACTIVITY and optional prior RESULT."
  (let* ((id (concat (niwa-agent-name agent) "--" (md5 path)))
         (inv (niwa-agent-invocation-create agent))
         (policy (list :model gptel-model :backend gptel-backend :effort gptel-reasoning-effort)))
    (setf (niwa-agent-invocation-agent-id inv) id
          (niwa-agent-invocation-path inv) path
          (niwa-agent-invocation-parent-session inv) session
          (niwa-agent-invocation-parent-data-buffer inv) (current-buffer)
          (niwa-agent-invocation-frozen-configuration inv)
          (niwa-agent-exec-freeze-configuration (niwa-agent-name agent) inv policy))
    (let ((conversation (niwa-agent-conversation-open inv (current-buffer))))
      (setf (niwa-agent-invocation-buffer inv) conversation
            (niwa-agent-invocation-ownership-epoch inv) (niwa-session-ownership-epoch session))
      (niwa-agent-runtime--setup-transcript inv conversation)
      (with-current-buffer conversation
        (when result
          (insert "Earlier coordination: check samples.\n" (propertize result 'gptel 'response) "\n"))
        (when (eq activity 'running) (insert "Continue checks.\n")))
      (unless (niwa-agent-conversation-save inv) (error "Failed to seed %s" path)))
    (let ((record (niwa-agent-record--create
                   :path path :parent-path (directory-file-name (file-name-directory path))
                   :id id :role (niwa-agent-name agent) :activity activity
                   :conversation-location (niwa-agent-invocation-transcript-relative-path inv)
                   :conversation-buffer (niwa-agent-invocation-buffer inv)
                   :configuration (niwa-agent-invocation-frozen-configuration inv)
                   :invocation (unless (eq activity 'idle) inv)
                   :settled-result (and (eq activity 'idle) result)
                   :settled-outcome (and (eq activity 'idle) result 'completed))))
      (push (cons path record) (niwa-session-agent-registry session))
      record)))

(defun niwa-benchmark--roles (request session buffer workspace)
  "Run REQUEST in WORKSPACE owner SESSION after BUFFER loses its role history."
  (setf (niwa-session-name session) "Review")
  (niwa-benchmark--owner session workspace)
  (let* ((niwa-reminders--current-chat-buffer buffer)
         (delta (niwa-reminders-make-agent-listing-delta))
         (roles (mapcar (lambda (role) (or (assoc role (niwa-agents-specs)) (error "Missing %s" role)))
                        '("reviewer" "explorer"))))
    (niwa-agents-set-specs roles)
    (niwa-reminders--should-fire-p delta 0 session)
    (let* ((record (niwa-benchmark--record session "/root/reviewer" (niwa-agent-get "reviewer") 'running))
           (metadata (niwa-agent-control-record-model-metadata record)))
      (goto-char (point-max))
      (insert "Previous roster: reviewer, explorer\n")
      (dolist (remaining (list (cdr roles) nil))
        (niwa-agents-set-specs remaining)
        (unless (niwa-reminders--should-fire-p delta 1 session) (error "No roster change"))
        (let ((change (funcall (niwa-reminder-content delta) session)))
          (insert (plist-get change :body) "\n")
          (funcall (plist-get change :commit))))
      (niwa-agents-install-agent-schema)
      (let ((target (niwa-compact-target-main-target)))
        (niwa-compact-target-call target :apply "Initial inspection complete." nil nil nil nil 0)
        (niwa-compact-target-begin-root-context-epoch target nil)
        (niwa-compact-target-call target :complete nil))
      (niwa-benchmark--root request buffer)
      (unless (and metadata (equal metadata (niwa-agent-control-record-model-metadata record))
                   (not (niwa-agents-specs)))
        (error "Reviewer configuration or roster changed"))
      metadata)))

(defun niwa-benchmark--resume (request session buffer)
  "Send REQUEST from SESSION root BUFFER to an idle retained coordinator."
  (niwa-view--ensure buffer)
  (let* ((path "/root/coordinator")
         (agent (niwa-agent-default))
         (record (niwa-benchmark--record session path agent 'idle "Started checks")))
    (niwa-benchmark--record session (concat path "/left") agent 'idle "ochre")
    (niwa-benchmark--record session (concat path "/right") agent 'running "blue")
    ;; The parent is waiting for the result, not an idle second model caller.
    (niwa-request-begin session)
    (unless (eq 'started (plist-get (niwa-agent-control-send-message session path request) :delivery))
      (error "Coordinator not started"))
    (niwa-test--await 120 "Coordinator did not settle" (eq 'idle (niwa-agent-record-activity record)))
    (unless (eq 'completed (niwa-agent-record-settled-outcome record))
      (error "Coordinator failed: %s" (niwa-agent-record-settled-result record)))
    (niwa-agent-record-conversation-buffer record)))

(defun niwa-benchmark--commands (session invocation buffer)
  "Start SESSION jobs for INVOCATION in BUFFER before its first request."
  (let* ((path (niwa-agent-invocation-require-path invocation))
         (agent (cdr (assoc path (niwa-session-agent-registry session)))))
    (unless (and (equal path "/root/observer")
                 (equal (buffer-local-value 'default-directory buffer) niwa-benchmark--remote))
      (error "Missing remote observer"))
    (pcase-dolist (`(,name ,command)
                   '(("lint" "sleep 1; exit 0")
                     ("build" "sleep 1; printf pending-marker; exec sleep 150")))
      (niwa-execution-start-bash
       #'ignore :session session :data-buffer buffer :owner path :owner-context invocation
       :description name :workdir niwa-benchmark--remote :read-only-p t :yield-time-ms 250
       :command (list "sh" "-c" command)))
    (niwa-test--await 10 "Missing lint completion"
      (let ((meta (plist-get (car (niwa-agent-record-mailbox agent)) :meta)))
        (and (equal (plist-get meta :description) "lint")
             (equal (plist-get meta :termination) "exited")
             (equal (plist-get meta :exit-code) 0))))
    (let (record)
      (niwa-test--await 10 "No pending build output"
        (when-let* ((facts (car (niwa-execution-list session path))))
          (setq record (niwa-execution--owned-yielded-record session path (plist-get facts :execution-id)))
          (equal "pending-marker" (plist-get (niwa-execution--unread-range record) :output))))
      record)))

(defun niwa-benchmark--restricted (request session buffer)
  "Run REQUEST with only status authority in the TRAMP SESSION and BUFFER."
  (unless (and (equal default-directory niwa-benchmark--remote)
               (equal (niwa-execution-target-workspace-root (niwa-session-execution-target session))
                      niwa-benchmark--remote))
    (error "Missing restricted execution target"))
  (niwa-view--ensure buffer)
  (let* ((path "/root/observer")
         ;; A new named role would also acquire communication and discovery tools.
         (role (niwa-agent--create :name "observer" :description "Report command status"
                                   :system-prompt "You are a read-only observer."
                                   :tools '((:tool "ListExecutions")) :frozen-p t))
         (record (niwa-benchmark--record session path role 'idle))
         (run (symbol-function 'niwa-agent-exec-run))
         build intact)
    (niwa-request-begin session)
    (cl-letf (((symbol-function 'niwa-agent-exec-run)
               (lambda (callback type description invocation conversation)
                 (setq build (niwa-benchmark--commands session invocation conversation))
                 (funcall run callback type description invocation conversation))))
      (unless (eq 'started (plist-get (niwa-agent-control-send-message session path request) :delivery))
        (error "Observer not started")))
    ;; Niwa holds the final answer while the agent still owns live commands.
    (let ((invocation (niwa-agent-record-invocation record)))
      (niwa-test--await 120 "Missing observer answer"
        (or (niwa-agent-invocation-runtime-pending-response invocation)
            (niwa-agent-invocation-runtime-settled-p invocation))))
    (setq intact (and (not (niwa-execution--record-finished-p build))
                      (equal "pending-marker" (plist-get (niwa-execution--unread-range build) :output))))
    (niwa-execution-stop-user session (niwa-execution--record-execution-id build))
    (niwa-test--await 10 "Observer did not settle" (eq 'idle (niwa-agent-record-activity record)))
    (unless (eq 'completed (niwa-agent-record-settled-outcome record)) (error "Observer failed"))
    (list (niwa-agent-record-conversation-buffer record) intact)))

(defun niwa-benchmark-run-scenario (task request session buffer workspace)
  "Run TASK with REQUEST in the prepared SESSION, BUFFER and WORKSPACE."
  (unless (and noninteractive (eq buffer (current-buffer))
               (eq session (buffer-local-value 'niwa--session buffer))
               (eq workspace (niwa-session-workspace session)))
    (error "Expected the isolated benchmark session"))
  (let (lookups prompts reviews reviewer intact)
    (cl-letf (((symbol-function 'niwa-subscription-usage-provider-backends)
               (lambda ()
                 (when (equal task "quota")
                   (mapcar (lambda (name)
                             (let ((backend (copy-sequence gptel-backend)))
                               (setf (gptel-backend-name backend) name)
                               (cons backend (equal name "A"))))
                           '("A" "B")))))
              ((symbol-function 'niwa-subscription-usage-provider-readings)
               (lambda (backend callback)
                 (push (gptel-backend-name backend) lookups)
                 (if (equal (car lookups) "A")
                     (funcall callback '((:quota "Standard" :window "5h" :used-percent 63)) nil)
                   (funcall callback nil "Timed out"))
                 #'ignore)))
      (pcase task
        ("restricted" (pcase-setq `(,buffer ,intact) (niwa-benchmark--restricted request session buffer)))
        ("resume" (setq buffer (niwa-benchmark--resume request session buffer)))
        ("roles" (setq reviewer (niwa-benchmark--roles request session buffer workspace)))
        ("receipt" (setq reviews (niwa-benchmark--receipt request session buffer workspace)))
        ("assignment" (niwa-benchmark--assignment request session buffer workspace))
        ("unattended"
         (let* ((now (niwa-schedule-now))
                (niwa-schedule-clock (lambda () now)))
           ;; Preparation can run outside the submitting dynamic bindings.
           (cl-letf (((symbol-function 'completing-read)
                      (lambda (prompt &rest _)
                        (push prompt prompts)
                        (user-error "Unattended selector attempted"))))
             (niwa-view--ensure buffer)
             (niwa-schedule-create session buffer "5m" request)
             (cl-incf now 300)
             (niwa-schedule-run-due)
             (niwa-benchmark--await-mail buffer request 15))))
        ("proposal"
         (unless (niwa-session-plan-mode session) (error "Plan is not active"))
         (niwa-goal-create "Calendar aid" :session session :token-budget nil)
         ;; An unfinished Goal owns the composer and refuses ordinary Plan turns.
         (setf (niwa-goal-status (niwa-session-goal session)) 'complete)
         (let ((entry (niwa-schedule-create session buffer "0 9 * * 5" "Check calendar")))
           (unwind-protect (niwa-benchmark--root request buffer)
             (niwa-schedule-cancel session buffer (plist-get entry :id)))))
        ((or "direct" "guidance" "specialist" "partner" "quota")
         (niwa-benchmark--root request buffer))
        (_ (error "Unsupported scenario: %s" task)))
      (list :transcript (with-current-buffer buffer (niwa-engine-test--evidence))
            :plan (niwa-session-plan-mode session)
            :intact intact :target (if (file-remote-p default-directory) default-directory "local")
            :reviews reviews :reviewer reviewer
            :prompts (vconcat prompts)
            :lookups (vconcat (nreverse lookups))))))

(provide 'scenarios)
;;; scenarios.el ends here
