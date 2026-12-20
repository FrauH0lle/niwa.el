;;; test-niwa-coordination.el --- Workspace chat, tasks and reports -*- lexical-binding: t -*-

;;; Commentary:
;; Owner chat -> independent task -> addressed report, through the real session,
;; mailbox, pending-input and request seams.  gptel's transport is cut short at
;; its realized payload (`:dry-run'), which is also the evidence of what a model
;; would have been sent.

;;; Code:

(require 'niwa-coordination)
(require 'niwa-session-persistence)
(require 'tramp)
(require 'niwa-tool-delegate)
(require 'niwa-pipeline)
(require 'niwa-launch-policy)
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration)
(require 'niwa-collaboration-transport)
(require 'niwa-chat)
(require 'niwa-permission-rules)
(require 'niwa-workspace)

(require 'niwa-context-summary)
(require 'niwa-utilities)
(require 'niwa-agent-control)
(require 'niwa-skills-ui)
(require 'niwa-session-control-transfer)
(require 'niwa-session-control-fs)
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))

(niwa-deftest niwa-coordination-delegate/launches-independent-root ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (chat-session (buffer-local-value 'niwa--session chat))
           request task)
      (with-current-buffer chat (insert "PRIVATE-CHAT-NOTE"))
      (setq request (niwa-coordination-test--delegate
                     chat-session "Investigate #42 and report."
                     '(:model "co-test:co-other")))
      (setq task (niwa-session-control-transfer-root-buffer-for-id
                  (plist-get request :recipient-id)))
      (should (buffer-live-p task))
      (should-not (eq task chat))
      (should (equal (niwa-session-session-id chat-session)
                     (plist-get request :requester-id)))
      (should (eq 'awaiting (plist-get request :status)))
      ;; The route record holds no body: the assignment lives in the task's mailbox.
      (should-not (plist-member request :assignment))
      (should (equal "co-test:co-other" (plist-get (plist-get request :launch) :provider)))
      (should (equal "co-test:co-other" (niwa-model-current-provider-label task)))
      ;; The stored record is the one the owner and a restart see.
      (should (equal request (car (niwa-coordination-requests workspace))))
      ;; The task's first request carries the assignment, not the chat's notes.
      (niwa-test--await 5 "The task never started" (= 1 (length payloads)))
      (should (string-match-p "type=.?\"REQUEST" (car payloads)))
      (should (string-match-p "Investigate #42" (car payloads)))
      (should-not (string-match-p "PRIVATE-CHAT-NOTE" (car payloads))))))

(niwa-deftest niwa-coordination-report/reaches-requester-once ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (chat-session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate chat-session "Test abc123."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (task-session (buffer-local-value 'niwa--session task)))
      (niwa-coordination-report task-session "Tested SHA abc123: 12 passed.")
      (niwa-test--await 5 "The requester never received the report"
        (= 2 (length payloads)))
      ;; The idle requester got one turn whose context holds the report.
      (should (string-match-p "Tested SHA abc123: 12 passed" (car payloads)))
      (should (string-match-p (regexp-quote (plist-get request :recipient-id))
                              (car payloads)))
      (should (eq 'delivered
                  (plist-get (car (niwa-coordination-requests workspace)) :status)))
      ;; Once received, the body is the requester's mail, not a second store.
      (should-not (plist-member (car (niwa-coordination-requests workspace)) :report))
      ;; A repeat, from the right session or anyone else, makes no second result.
      (should-error (niwa-coordination-report task-session "Again.") :type 'user-error)
      (should-error (niwa-coordination-report chat-session "Forged.") :type 'user-error)
      (should-not (niwa-agent-control-context-mailbox chat-session)))))

(niwa-deftest niwa-coordination-report/waits-for-a-closed-requester ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (chat-id (niwa-session-session-id (buffer-local-value 'niwa--session chat)))
           (request (niwa-coordination-test--delegate
                     (buffer-local-value 'niwa--session chat) "Test abc123."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
      (let (kill-buffer-query-functions) (kill-buffer chat))
      (should-not (niwa-coordination--live-buffer chat-id))
      (niwa-coordination-report (buffer-local-value 'niwa--session task)
                                "Tested SHA abc123: passed.")
      ;; The report is committed to the saved requester's mailbox, without a
      ;; window or a turn.
      (niwa-test--await 5 "The report was never committed"
        (eq 'delivered (plist-get (car (niwa-coordination-requests workspace)) :status)))
      ;; No router turn or wake opens the saved requester meanwhile.
      (let ((until (+ (float-time) 2)))
        (while (< (float-time) until) (accept-process-output nil 0.05)))
      (should (= 1 (length payloads)))
      ;; Reopening the same chat reads it exactly once.
      (let ((reopened (niwa-coordination-chat workspace)))
        (should (equal chat-id (niwa-session-session-id
                                (buffer-local-value 'niwa--session reopened))))
        (niwa-test--await 5 "The reopened requester never received the report"
          (= 2 (length payloads)))
        (should (string-match-p "Tested SHA abc123: passed" (car payloads)))
        (should (= 1 (cl-count-if (lambda (p) (string-match-p "abc123: passed" p))
                                  payloads)))))))

(defmacro niwa-coordination-test--expect (text &rest body)
  "Return BODY's result, requiring just one diagnostic containing TEXT."
  (declare (indent 1))
  `(let (diagnostics)
     (prog1 (niwa-test--with-captured-diagnostics diagnostics ,@body)
       (should (length= (split-string diagnostics "\n" t) 1))
       (should (string-search ,text diagnostics)))))

(niwa-deftest niwa-coordination-report/ignores-a-requester-of-another-workspace ()
  (niwa-coordination-test--with-workspace
    (let* ((other-root (make-temp-file "niwa-coordination-other-" t))
           (other (niwa-workspace-get-or-create 'project "other-id" other-root "other"))
           (stranger (niwa-coordination-chat other))
           (chat (niwa-coordination-chat workspace))
           (request (niwa-coordination-test--delegate
                     (buffer-local-value 'niwa--session chat) "Test abc123."))
           (id (plist-get request :id)))
      (unwind-protect
          (progn
            ;; A record whose requester id names a live session elsewhere.
            (niwa-coordination--update
             workspace id
             (lambda (r) (plist-put (copy-sequence r) :requester-id
                                    (niwa-session-session-id
                                     (buffer-local-value 'niwa--session stranger)))))
            (niwa-coordination-test--expect "the requester is outside this workspace"
              (niwa-coordination-report
               (buffer-local-value 'niwa--session (niwa-coordination--live-buffer (plist-get request :recipient-id)))
               "Leak."))
            (let ((answer (niwa-coordination--get workspace id)))
              (should (eq 'undeliverable (plist-get answer :status)))
              (should (eq 'revoked (plist-get answer :report-destination))))
            (should-not (niwa-agent-control-context-mailbox
                         (buffer-local-value 'niwa--session stranger))))
        (unwind-protect
            (let (kill-buffer-query-functions)
              (kill-buffer stranger)
              (should-not (buffer-live-p stranger)))
          (delete-directory other-root t))))))

(defun niwa-coordination-test--report-destination (failure expected)
  "Check that destination FAILURE produces the EXPECTED report state."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (directory (niwa-session-save-path session))
           (request (niwa-coordination-test--delegate session "Test this revision."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (resume (symbol-function 'niwa-session-persistence-resume-id))
           (report "The exact report body."))
      (let (kill-buffer-query-functions) (kill-buffer chat))
      (when (eq failure 'gone) (delete-directory directory t))
      (cl-letf (((symbol-function 'niwa-session-persistence-resume-id)
                 (if (eq failure 'inaccessible)
                     (lambda (&rest _) (signal 'file-error '("Storage is offline")))
                   resume)))
        (let ((answer (niwa-coordination-test--expect
                          (if (eq failure 'gone) "the requester was deleted" "the requester's store is inaccessible")
                        (niwa-coordination-report (buffer-local-value 'niwa--session task) report))))
          (should (eq expected (plist-get answer :status)))
          (should (eq failure (plist-get answer :report-destination)))
          (should (equal (symbol-name failure)
                         (plist-get (niwa-tool-delegate--request-json answer)
                                    :report_destination)))
          (should (equal report (plist-get answer :report)))))
      (when (eq failure 'inaccessible)
        (setq chat (niwa-coordination-chat workspace))
        (niwa-test--await 5 "Saved report was not delivered on resume"
          (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
        (should-not (plist-get (niwa-coordination--get workspace id) :report-destination))
        (niwa-test--await 5 "Reopened requester never read the restored report"
          (= 2 (length payloads)))
        (should (string-search report (car payloads)))
        (should (niwa-coordination-mail-seen-p chat (concat "report:" id)))))))

(niwa-deftest niwa-coordination-report/distinguishes-destination-failures ()
  ,test
  (test)
  :doc "a confirmed deletion is terminal, but the report body is kept"
  (niwa-coordination-test--report-destination 'gone 'undeliverable)
  :doc "unavailable storage is retryable, and its report is later delivered"
  (niwa-coordination-test--report-destination 'inaccessible 'reported))

(niwa-deftest niwa-coordination-replay/never-repeats-a-read-report ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test abc123."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
      (niwa-coordination-report (buffer-local-value 'niwa--session task) "Done.")
      (niwa-test--await 5 "The report never reached a request" (= 2 (length payloads)))
      ;; The acknowledgement was lost after the report was read.
      (niwa-coordination--set-status workspace id 'delivering)
      (niwa-coordination-replay session)
      (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
      (should-not (niwa-agent-control-context-mailbox session))
      (should (= 2 (length payloads)))
      ;; An unavailable mailbox cannot prove a receipt or accept a retry.
      (niwa-coordination--update
       workspace "r-other"
       (lambda (_) (list :id "r-other" :requester-id (niwa-session-session-id session)
                         :recipient-id "x" :status 'delivering :report "Lost.")))
      (cl-letf (((symbol-function 'niwa-coordination--session-buffer) #'ignore))
        (niwa-coordination-replay session))
      (should (eq 'unknown (plist-get (niwa-coordination--get workspace "r-other") :status)))
      ;; The exact body stays with the unknown outcome for the owner to inspect.
      (should (equal "Lost." (plist-get (niwa-coordination--get workspace "r-other")
                                        :report)))
      (should-not (niwa-agent-control-context-mailbox session)))))

(niwa-deftest niwa-coordination-replay/receipt-committed-between-lookup-and-enqueue ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Audit the fixture."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (mail-id (concat "report:" id))
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           (seen-p (symbol-function 'niwa-coordination-mail-seen-p))
           publish)
      (niwa-test--await 5 "Task did not read assignment"
        (niwa-coordination--assignment-consumed-p task id))
      (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                 (lambda (to record _done &optional prepare)
                   (setq publish (lambda () (funcall enqueue to record (lambda (ok _) (should ok))
                                                     prepare))))))
        (niwa-coordination-report (buffer-local-value 'niwa--session task) "One result."))
      (cl-letf (((symbol-function 'niwa-coordination-mail-seen-p)
                 (lambda (buffer identity)
                   (prog1 (funcall seen-p buffer identity)
                     (when (and publish (equal identity mail-id))
                       (funcall (prog1 publish (setq publish nil)))
                       (niwa-test--await 5 "Original report did not reach provider" (= 2 (length payloads)))
                       (niwa-abort chat)
                       (niwa-session-artifacts-save session chat nil t))))))
        (niwa-coordination-replay session))
      (niwa-session-publication-barrier session)
      (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
      (should-not (niwa-agent-control-session-mail-record session mail-id))
      (should (= 2 (length payloads))))))

(niwa-deftest niwa-coordination-replay/recovers-timed-out-report-acknowledgement ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test the fixture."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (mail-id (format "report:%s" id))
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           (write (symbol-function 'niwa-coordination--write))
           (pause (file-name-concat root "ack-write-paused"))
           acknowledge warnings)
      (niwa-test--await 5 "Task did not read assignment"
        (niwa-coordination--assignment-consumed-p task id))
      (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                 (lambda (recipient record done &optional prepare)
                   (funcall enqueue recipient record
                            (lambda (success error)
                              (should success)
                              (setq acknowledge (lambda () (funcall done success error))))
                            prepare))))
        (niwa-coordination-report (buffer-local-value 'niwa--session task) "Exact report body."))
      (niwa-test--await 5 "Report commit did not acknowledge" acknowledge)
      (should (niwa-coordination-mail-seen-p chat mail-id))
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-coordination--write)
                     (lambda (target store)
                       (let ((niwa-session-control-fs--test-pause-file pause))
                         (funcall write target store))))
                    ((symbol-function 'niwa-diagnostic-warning)
                     (lambda (_scope _category message &rest _) (push message warnings))))
            (let ((inhibit-quit t)
                  (niwa-session-control-fs--callback-reply-budget 0.5))
              (funcall acknowledge))
            (should (file-exists-p pause))
            (should (eq 'delivering (plist-get (niwa-coordination--get workspace id) :status))))
        (write-region "" nil (concat pause ".continue") nil 'silent))
      (should (cl-some (lambda (message) (string-search "write outcome is unknown" message)) warnings))
      (niwa-coordination-replay session)
      (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
      (should-not (niwa-coordination-clear-blocker session))
      (niwa-test--await 5 "Report did not reach the requester prompt"
        (cl-some (lambda (payload) (string-search "Exact report body." payload)) payloads))
      (should (= 1 (cl-count-if (lambda (payload) (string-search "Exact report body." payload))
                                payloads))))))

(niwa-deftest niwa-coordination-report/a-failed-commit-keeps-the-report-reported ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test abc123."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail)))
      (niwa-test--await 5 "The task never started" (= 1 (length payloads)))
      ;; The signal arrives before anything was committed: not uncertain.
      (let (warnings)
        (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                   (lambda (&rest _) (error "Disk full")))
                  ((symbol-function 'niwa-diagnostic-warning)
                   (lambda (_scope _category message &rest _)
                     (push message warnings))))
          ;; The task is told truthfully that the report is saved, not delivered.
          (let ((answer (niwa-coordination-report
                         (buffer-local-value 'niwa--session task) "Exact body.")))
            (should (eq 'reported (plist-get answer :status)))))
        ;; The owner is told once; nothing retries or polls on its own.
        (should (= 1 (length warnings)))
        (should (string-match-p "Disk full" (car warnings))))
      (let ((stored (niwa-coordination--get workspace id)))
        (should (eq 'reported (plist-get stored :status)))
        (should (equal "Exact body." (plist-get stored :report))))
      (should (= 1 (length payloads)))
      ;; The commit works again: replay delivers it once.
      (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail) enqueue))
        (niwa-coordination-replay session))
      (niwa-test--await 5 "The saved report never arrived"
        (and (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status))
             (= 2 (length payloads))))
      (should-not (plist-member (niwa-coordination--get workspace id) :report)))))


(niwa-deftest niwa-coordination-clear/waits-for-outcome-and-receipt ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test abc123."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (turn (buffer-local-value 'niwa--current-request task)))
      (cl-flet ((refused-p ()
                  (with-current-buffer chat
                    (let ((before (buffer-string))
                          (err (should-error (niwa-cmd--clear nil) :type 'user-error)))
                      (should (string-match-p id (cadr err)))
                      (should (string-match-p (plist-get request :recipient-id)
                                              (cadr err)))
                      (should (equal before (buffer-string)))
                      ;; Nothing was cancelled, restarted or forked.
                      (should (eq turn (buffer-local-value 'niwa--current-request task)))
                      (should (eq task (niwa-coordination--live-buffer
                                        (plist-get request :recipient-id))))))))
        (refused-p)                       ; the outcome is outstanding
        (dolist (status '(launching reported delivering unknown)) ; no confirmed receipt
          (niwa-coordination--set-status workspace id status)
          (refused-p)))
      (niwa-coordination--set-status workspace id 'delivered)
      (with-current-buffer chat
        (cl-letf (((symbol-function 'yes-or-no-p) #'always))
          (niwa-coordination-test--expect "started a fresh chat segment" (niwa-cmd--clear nil))))
      (should (eq chat (niwa-coordination-chat workspace))))))

(defun niwa-coordination-test--tool (buffer args)
  "Run the Delegate tool with ARGS in BUFFER and return its decoded result."
  (let (result)
    (with-current-buffer buffer
      (niwa-tool-delegate--handle (lambda (value) (setq result value)) args))
    (json-parse-string (plist-get result :result) :object-type 'plist)))

(defun niwa-coordination-test--workspace-buffers (workspace)
  "Return WORKSPACE's root chats, excluding fixtures with the same project ID."
  (cl-loop for (_ . buffer) in (niwa--workspace-sessions workspace)
           for session = (buffer-local-value 'niwa--session buffer)
           when (equal (niwa-workspace-root (niwa-session-workspace session))
                       (niwa-workspace-root workspace))
           collect buffer))

(niwa-deftest niwa-tool-delegate/start-inspect-report-and-rejection ()
  (niwa-coordination-test--with-workspace
    (let ((chat (niwa-coordination-chat workspace)))
      ;; A launch off the owner's menu creates and sends nothing.
      (should-error (niwa-coordination-test--tool
                     chat '(:action "start" :assignment "x"
                            :model "co-test:co-nope"))
                    :type 'niwa-launch-rejected)
      (should-error (niwa-coordination-test--tool
                     chat '(:action "start" :assignment "x"
                            :preset "niwa-review"))
                    :type 'niwa-launch-rejected)
      (dolist (key '(:preset :workload))
        (should-error (niwa-coordination-test--tool
                       chat (list :action "start" :assignment "x" key "nil"))
                      :type 'niwa-launch-rejected))
      (should-not (niwa-coordination-requests workspace))
      (should (equal (list chat) (niwa-coordination-test--workspace-buffers workspace)))
      (let* ((started (niwa-coordination-test--tool
                       chat '(:action "start" :assignment "Investigate #42."
                              :model "co-test:co-other")))
             (id (plist-get started :request_id))
             (task (niwa-coordination--live-buffer (plist-get started :task_session))))
        (should (equal "co-test:co-other" (plist-get started :provider)))
        (niwa-test--await 5 "The task never received its request"
          (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
        (dolist (action '("status" "threads"))
          (should-error (niwa-coordination-test--tool chat (list :action action)) :type 'user-error))
        (with-current-buffer chat
          (let (outcome)
            (niwa-pipeline-run-tool-outcome
             (niwa-tool-ensure "read") (lambda (value) (setq outcome value))
             (list :file_path (plist-get started :address)))
            (niwa-test--await 5 "Missing private request" outcome)
            (should (eq 'success (plist-get outcome :status)))
            (should (string-search "awaiting" (plist-get outcome :result)))
            (should (string-search "Investigate #42." (plist-get outcome :result)))))
        ;; Only the designated task can report.
        (should-error (niwa-coordination-test--tool
                       chat '(:action "report" :summary "Forged."))
                      :type 'user-error)
        (niwa-coordination-test--tool task '(:action "report" :summary "Done."))
        (niwa-test--await 5 "The report never reached the chat"
          (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))))))

(niwa-deftest niwa-coordination/owner-steers-the-task-through-its-composer ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-coordination-test--delegate
                     (buffer-local-value 'niwa--session chat) "Investigate."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (task-session (buffer-local-value 'niwa--session task))
           (view (buffer-local-value 'niwa--view-buffer task)))
      (niwa-test--await 5 "The task never started" (= 1 (length payloads)))
      (should (eq 'user (niwa-session-origin (buffer-local-value 'niwa--session chat))))
      (should (eq 'auto (niwa-session-origin task-session)))
      ;; The owner opens the existing task, not a copy, and steers its running turn.
      (should (eq task (niwa-coordination--session-buffer
                        workspace (plist-get request :recipient-id))))
      (with-current-buffer view
        (niwa-view-composer-insert "Also check the flaky test.")
        (niwa-coordination-test--expect "queued steering for this turn" (niwa-view-send))
        (should (string-empty-p (niwa-view-composer-draft-text nil t))))
      (should (eq 'user (niwa-session-origin task-session)))
      (should (string-search "flaky test"
                             (format "%S" (niwa-session-pending-steering task-session))))
      (should (= 1 (length (niwa-coordination-requests workspace)))))))

(niwa-deftest niwa-coordination-report/leaves-the-requesters-draft-alone ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (chat-session (buffer-local-value 'niwa--session chat))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (request (niwa-coordination-test--delegate chat-session "Test abc123."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
      (niwa-test--await 5 "The task never started" (= 1 (length payloads)))
      (with-current-buffer view (niwa-view-composer-insert "half-typed note"))
      (let ((point (with-current-buffer view (point))))
        (niwa-coordination-report (buffer-local-value 'niwa--session task) "Done.")
        (niwa-test--await 5 "The report was never committed"
          (eq 'delivered (plist-get (niwa-coordination--get workspace
                                                           (plist-get request :id))
                                    :status)))
        ;; The report wakes the requester's turn despite the open draft and
        ;; reaches it exactly once.
        (niwa-test--await 5 "The report did not wake the requester"
          (= 2 (length payloads)))
        (sit-for 0.1)
        (should (= 2 (length payloads)))
        (should (= 1 (cl-count-if (lambda (payload) (string-search "Done." payload))
                                  payloads)))
        (should-not (niwa-agent-control-context-mailbox chat-session))
        (with-current-buffer view
          (should (equal "half-typed note" (niwa-view-composer-draft-text nil t)))
          (should (= point (point))))))))

(niwa-deftest niwa-coordination-delegate/follow-up-keeps-the-tasks-own-setup ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (chat-session (buffer-local-value 'niwa--session chat))
           (first (niwa-coordination-test--delegate chat-session "Test abc123."))
           (task-id (plist-get first :recipient-id))
           (task (niwa-coordination--live-buffer task-id)))
      (niwa-test--await 5 "The task never started" (= 1 (length payloads)))
      ;; A second request to a task that still owes a report is refused.
      (should-error (niwa-coordination-delegate chat-session "More." nil task-id)
                    :type 'user-error)
      ;; So is a session this chat did not launch.
      (should-error (niwa-coordination-delegate
                     chat-session "More." nil (niwa-session-session-id chat-session))
                    :type 'user-error)
      (niwa-coordination-report (buffer-local-value 'niwa--session task) "Done.")
      (niwa-test--await 5 "The report never reached the chat"
        (eq 'delivered (plist-get (niwa-coordination--get workspace (plist-get first :id))
                                  :status)))
      ;; The task's first turn never gets an answer in this fixture; end it so
      ;; the follow-up can be injected.
      (niwa-abort task)
      ;; The requester changes its own model; the follow-up targets the same task.
      (with-current-buffer chat
        (niwa-model-set-session-provider
         chat-session (niwa-model-resolve-provider "co-test:co-other") chat))
      (let ((second (niwa-coordination-delegate chat-session "Test def456." nil task-id)))
        (should-not (equal (plist-get first :id) (plist-get second :id)))
        (should (equal task-id (plist-get second :recipient-id)))
        (niwa-test--await 5 (format "The follow-up never reached the task: %S %d %S"
                                    (plist-get (niwa-coordination--get workspace (plist-get second :id)) :status)
                                    (length payloads)
                                    (buffer-local-value 'gptel--request-alist task))
          (cl-some (lambda (p) (string-match-p "Test def456" p)) payloads))
        (should (equal "co-test:co-main" (niwa-model-current-provider-label task)))
        (should (string-match-p ":model \"co-main\"" (car payloads)))))))

(niwa-deftest niwa-tool-delegate/plan-mode-cannot-start-or-report ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat)))
      (setf (niwa-session-plan-mode session) t)
      ;; Hidden from the roster, denied by permission, refused by the handler.
      (with-current-buffer chat
        (should-not (funcall (niwa-tools-visibility nil) "delegate")))
      (should-error (niwa-coordination-test--tool
                     chat '(:action "start" :assignment "x"))
                    :type 'error)
      (should-not (niwa-coordination-requests workspace))
      (should (equal (list chat) (niwa-coordination-test--workspace-buffers workspace)))
      (setf (niwa-session-plan-mode session) nil))))

(niwa-deftest niwa-tool-delegate/report-ignores-a-sender-supplied-route ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (started (niwa-coordination-test--tool
                     chat '(:action "start" :assignment "Investigate #42.")))
           (id (plist-get started :request_id))
           (task (niwa-coordination--live-buffer (plist-get started :task_session))))
      (niwa-test--await 5 "The task never received its request"
        (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
      ;; A route in the arguments is not part of the schema and changes nothing.
      (niwa-coordination-test--tool
       task `(:action "report" :summary "Done." :requester_session "elsewhere"
              :recipient "elsewhere"))
      (niwa-test--await 5 "The report never reached the chat"
        (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
      (should (equal (niwa-session-session-id
                      (buffer-local-value 'niwa--session chat))
                     (plist-get (niwa-coordination--get workspace id)
                                :requester-id))))))

(defun niwa-coordination-test--lobby (workspace)
  "Return a lobby for WORKSPACE with a view, a full and an owner guest."
  (let ((guests (make-hash-table :test #'eql)))
    (puthash 1 '(:name "Viewer") guests)
    (puthash 2 '(:name "Writer" :writable t) guests)
    (puthash 3 '(:name "Owner" :writable t :owner t) guests)
    (list :transport 'transport :guests guests :workspace workspace
          :directory (niwa-workspace-root workspace) :project "p")))

(defun niwa-coordination-test--listed (lobby peer)
  "Return the session rows LOBBY sends PEER."
  (let (sent)
    (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
               (lambda (_transport _peer frame) (setq sent frame) t)))
      (niwa-collaboration-lobby--send-listing lobby peer))
    (append (plist-get sent :sessions) nil)))

(niwa-deftest niwa-collaboration-lobby/only-the-owner-tier-lists-and-opens-delegated-sessions ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (chat-id (niwa-session-session-id (buffer-local-value 'niwa--session chat)))
           (started (niwa-coordination-test--tool
                     chat '(:action "start" :assignment "Investigate #42.")))
           (task-id (plist-get started :task_session))
           (lobby (niwa-coordination-test--lobby workspace))
           (reads 0)
           (counter (lambda (&rest _) (cl-incf reads))))
      (cl-letf (((symbol-function 'niwa-collaboration--start)
                 (lambda (&rest _) '(:link-view "v" :link-full "f" :link-owner "o"))))
        ;; The real store, one read per listing, however many rows.
        (advice-add 'niwa-coordination-snapshot :before counter)
        (unwind-protect
            (progn
              (dolist (peer '(1 2))
                (let ((rows (niwa-coordination-test--listed lobby peer)))
                  (should-not (seq-some (lambda (row) (or (plist-get row :kind)
                                                         (member (plist-get row :id)
                                                                 (list chat-id task-id))))
                                        rows))))
              (setq reads 0)
              (niwa-collaboration-lobby--listings lobby)
              (should (<= reads 1)))
          (advice-remove 'niwa-coordination-snapshot counter))
        (let ((owner (niwa-coordination-test--listed lobby 3)))
          (dolist (kind-and-id (list (cons "workspace" chat-id) (cons "task" task-id)))
            (let ((rows (seq-filter (lambda (row) (equal (cdr kind-and-id) (plist-get row :id))) owner)))
              (should (= (length rows) 1))
              (should (equal (plist-get (car rows) :kind) (car kind-and-id))))))
        ;; A guessed id opens nothing for a view or full link; the owner link may.
        (cl-flet ((open (peer id)
                    (let (reply)
                      (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                                 (lambda (_t _p frame) (setq reply frame) t)))
                        (niwa-collaboration-lobby--handle-open
                         lobby peer (list :reqId 7 :id id)))
                      reply)))
          (dolist (peer '(1 2))
            (dolist (id (list chat-id task-id))
              (should (eq :json-false (plist-get (open peer id) :ok)))
              (should-not (string-match-p id (format "%S" (open peer id))))))
          (should (eq t (plist-get (open 3 task-id) :ok))))
        (niwa-test--await 5 "Task never read its assignment before store corruption"
          (= 1 (length payloads)))
        (should (string-search "Investigate #42." (car payloads)))
        ;; Teardown cannot settle the task against a deliberately broken store.
        (let ((task (niwa-coordination--live-buffer task-id)))
          (niwa-abort task)
          (niwa-test--await 5 "Task still active before store corruption"
            (not (buffer-local-value 'niwa--current-request task))))
        ;; An unreadable record is unknown, not absent: nothing is listed to
        ;; view or full links, while the owner still lists every session.
        (with-temp-file (niwa-coordination--file workspace) (insert "(unbalanced"))
        (should-not (niwa-coordination-test--listed lobby 2))
        (should (seq-find (lambda (row) (equal (plist-get row :id) chat-id))
                          (niwa-coordination-test--listed lobby 3)))
        (should (eq :json-false
                    (plist-get (let (reply)
                                 (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                                            (lambda (_t _p frame) (setq reply frame) t)))
                                   (niwa-collaboration-lobby--handle-open
                                    lobby 2 (list :reqId 7 :id "anything")))
                                 reply)
                               :ok)))))))

(niwa-deftest niwa-collaboration-room/owner-navigation-does-not-follow-direct-guest-links ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (started (niwa-coordination-test--tool
                     chat '(:action "start" :assignment "Investigate #42.")))
           (task (niwa-coordination--live-buffer (plist-get started :task_session)))
           (chat-room (list :session (buffer-local-value 'niwa--session chat)
                            :link-owner "synthetic-owner-link"))
           (task-room (list :session (buffer-local-value 'niwa--session task)))
           (owner '(:writable t :owner t))
           (writer '(:writable t)))
      (cl-letf (((symbol-function 'niwa-collaboration--room-list)
                 (lambda () (list chat-room task-room))))
        (should (equal (niwa-collaboration--coordination-destination chat-room owner)
                       '(:roomKind "workspace")))
        (should (equal (niwa-collaboration--coordination-destination task-room owner)
                       '(:roomKind "task" :workspaceLink "synthetic-owner-link")))
        (dolist (guest (list nil writer))
          (should-not (niwa-collaboration--coordination-destination chat-room guest))
          (should (equal (niwa-collaboration--coordination-destination task-room guest)
                         '(:roomKind "task")))))
      (cl-letf (((symbol-function 'niwa-collaboration--room-list) (lambda () (list task-room))))
        (should (equal (niwa-collaboration--coordination-destination task-room owner)
                       '(:roomKind "task")))))))

(niwa-deftest niwa-coordination-delegate/follow-up-never-leaks-to-a-fallback-model ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (chat-session (buffer-local-value 'niwa--session chat))
           (first (niwa-coordination-test--delegate chat-session "Test abc123."))
           (task-id (plist-get first :recipient-id))
           (task (niwa-coordination--live-buffer task-id))
           (host (gptel-make-openai "co-host" :key "x" :models '(host-model))))
      (niwa-test--await 5 "The task never consumed its assignment"
        (and (niwa-coordination--assignment-consumed-p task (plist-get first :id))
             (cl-some (lambda (packet) (string-search "Test abc123." packet)) payloads)))
      ;; Aborting a consumed assignment settles it as aborted, not reportable.
      (niwa-coordination-report (buffer-local-value 'niwa--session task) "Finished abc123.")
      (niwa-test--await 5 "The report never reached the chat"
        (and (eq 'delivered (plist-get (niwa-coordination--get workspace (plist-get first :id))
                                       :status))
             (cl-some (lambda (packet) (string-search "Finished abc123." packet)) payloads)))
      (niwa-abort task)
      ;; The task closes and its launch model disappears; the host default stays.
      (let (kill-buffer-query-functions) (kill-buffer task))
      (setq gptel--known-backends (list (assoc "co-host" gptel--known-backends))
            gptel-backend host
            gptel-model 'host-model)
      (let ((count (length payloads)))
        (should-error (niwa-coordination-delegate
                       chat-session "LEAK-ME assignment." nil task-id)
                      :type 'user-error)
        (let ((failed (car (last (niwa-coordination-requests workspace))))
              (resumed (niwa-coordination--live-buffer task-id)))
          (should (eq 'failed (plist-get failed :status)))
          (should (equal "co-host:host-model" (niwa-model-current-provider-label resumed)))
          (should-not (niwa-coordination-mail-seen-p
                       resumed (format "request:%s" (plist-get failed :id)))))
        (should (= count (length payloads)))
        (should-not (cl-some (lambda (p) (string-match-p "LEAK-ME" p)) payloads))))))

(niwa-deftest niwa-coordination-replay/compaction-neither-loses-nor-repeats-mail ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (first (niwa-coordination-test--delegate session "Test abc123."))
           (id (plist-get first :id))
           (task (niwa-coordination--live-buffer (plist-get first :recipient-id))))
      (niwa-test--await 5 "The task never started" (= 1 (length payloads)))
      ;; Compacting the chat with the task in flight: the request stays awaiting.
      (with-current-buffer chat (niwa--run-session-start-hooks "compact"))
      (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
      (should (= 1 (length payloads)))
      (niwa-coordination-report (buffer-local-value 'niwa--session task)
                                "Tested SHA abc123: passed.")
      (niwa-test--await 5 "The owner chat never read the report"
        (and (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status))
             (= 2 (length payloads))))
      ;; Compacting after consumption does not deliver the report again.
      (with-current-buffer chat (niwa--run-session-start-hooks "compact"))
      (sleep-for 0.5)
      (should (= 2 (length payloads)))
      (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
      ;; The address survives /clear once the report is received.
      (with-current-buffer chat
        (cl-letf (((symbol-function 'yes-or-no-p) #'always))
          (niwa-coordination-test--expect "started a fresh chat segment" (niwa-cmd--clear nil))))
      (should (eq chat (niwa-coordination-chat workspace))))))

(niwa-deftest niwa-coordination-store/is-protected-from-task-writes ()
  (niwa-coordination-test--with-workspace
    (niwa-coordination-chat workspace)
    (let ((store (niwa-coordination--file workspace))
          (ordinary (file-name-concat (niwa-workspace-root workspace) "notes.txt")))
      (should (file-exists-p store))
      ;; A task may read its route record but never edit it; ordinary files
      ;; of the workspace stay as protected as before (not at all).
      (should (niwa-permission-rules-path-protected-p store nil 'write))
      (should-not (niwa-permission-rules-path-protected-p store nil 'read))
      (should-not (niwa-permission-rules-path-protected-p ordinary nil 'write)))))

(defun niwa-coordination-test--tasks-button (label)
  "Return the button labelled LABEL in the displayed task list."
  (with-current-buffer "*niwa tasks*"
    (save-excursion
      (goto-char (point-min))
      (let (found)
        (while (and (not found) (re-search-forward (regexp-quote label) nil t))
          (setq found (button-at (match-beginning 0))))
        (or found (error "No %s button" label))))))

(niwa-deftest niwa-coordination-entry/command-and-button-open-the-same-roots ()
  (niwa-coordination-test--with-workspace
    (let (shown)
      (cl-letf (((symbol-function 'niwa-workspace-current) (lambda () workspace))
                ((symbol-function 'niwa--display-chat-buffer)
                 (lambda (buffer) (push buffer shown) nil)))
        ;; The command creates the owner chat once, then reopens that root.
        (niwa-coordination-workspace-chat)
        (let* ((chat (car shown))
               (session (buffer-local-value 'niwa--session chat))
               (started (niwa-coordination-test--tool
                         chat '(:action "start" :assignment "Investigate #42.")))
               (task (niwa-coordination--live-buffer (plist-get started :task_session))))
          (niwa-coordination-workspace-chat)
          (should (eq chat (cadr shown)))
          (should (equal (niwa-session-session-id session)
                         (plist-get (niwa-coordination--read workspace) :chat-id)))
          ;; The status list opens the same live roots, not copies.
          (with-current-buffer chat (niwa-coordination-status))
          (button-activate (niwa-coordination-test--tasks-button
                            (niwa-session-name (buffer-local-value 'niwa--session task))))
          (should (eq task (car shown)))
          (should (eq 'task (buffer-local-value 'niwa-coordination-room-kind task)))
          (button-activate (niwa-coordination-test--tasks-button "Workspace · "))
          (should (eq 'workspace (buffer-local-value 'niwa-coordination-room-kind chat)))
          (should (eq chat (car shown))))))))

(niwa-deftest niwa-coordination-clear/refusal-shows-the-task-without-touching-the-chat ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test abc123."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           shown)
      (with-current-buffer chat (insert "my unsent draft") (goto-char 4))
      (cl-letf (((symbol-function 'niwa--display-chat-buffer)
                 (lambda (buffer) (push buffer shown) nil)))
        (let ((before (with-current-buffer chat (list (buffer-string) (point)))))
          (should-error (with-current-buffer chat (niwa-cmd--clear nil))
                        :type 'user-error)
          (should (equal before (with-current-buffer chat (list (buffer-string) (point)))))
          ;; The refusal leaves a list whose link opens the task directly.
          (should (get-buffer-window "*niwa tasks*" t))
          (button-activate (niwa-coordination-test--tasks-button
                            (niwa-session-name (buffer-local-value 'niwa--session task))))
          (should (equal (plist-get request :recipient-id)
                         (niwa-session-session-id
                          (buffer-local-value 'niwa--session (car shown))))))))))

(niwa-deftest niwa-tool-delegate/only-the-chat-and-its-tasks-may-delegate ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (started (niwa-coordination-test--tool
                     chat '(:action "start" :assignment "Investigate #42.")))
           (task (niwa-coordination--live-buffer (plist-get started :task_session)))
           (plain (niwa--chat-buffer "Plain" t workspace (niwa-workspace-root workspace))))
      (cl-flet ((offered (buffer)
                  (with-current-buffer buffer
                    (and (funcall (niwa-tools-visibility nil) "delegate") t))))
        ;; The owner chat and a task asking another task are authorised.
        (should (offered chat))
        (should (offered task))
        ;; An ordinary root never sees the tool and cannot call it by forging
        ;; the schema.
        (should-not (offered plain))
        (should-error (niwa-coordination-test--tool
                       plain '(:action "start" :assignment "x"))
                      :type 'user-error)
        (should-error (niwa-coordination-test--tool
                       plain '(:action "report" :summary "x"))
                      :type 'user-error)
        (should-not (cl-set-exclusive-or (list chat task plain)
                                        (niwa-coordination-test--workspace-buffers workspace)))
        ;; A roster is never provenance, either way: a guest admitted to the room
        ;; neither grants nor takes away the tool from the owner's turn.
        (let ((guests (make-hash-table :test #'eql)))
          (puthash 2 '(:name "Writer" :writable t) guests)
          (cl-letf (((symbol-function 'niwa-collaboration--room-for-buffer)
                     (lambda (buffer) (and (eq buffer chat) (list :guests guests)))))
            (should (offered chat))
            (should (offered task))
            (clrhash guests)
            (puthash 3 '(:name "Owner" :writable t :owner t) guests)
            (should (offered chat))))))))

(niwa-deftest niwa-coordination-reserved-ids/reread-only-when-the-record-changes ()
  (niwa-coordination-test--with-workspace
    (should-not (niwa-coordination-reserved-ids workspace))
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Look."))
           (reads 0)
           (read (symbol-function 'niwa-coordination-snapshot)))
      (cl-letf (((symbol-function 'niwa-coordination-snapshot)
                 (lambda (&rest args) (cl-incf reads) (apply read args))))
        (let ((ids (niwa-coordination-reserved-ids workspace)))
          (should (member (plist-get request :recipient-id) ids))
          ;; Count only this listing's own reads: other code (mail callbacks)
          ;; may read the record meanwhile.  Reading the file, which moves its
          ;; access time, must not look like a change.
          (setq reads 0)
          (let ((file (niwa-coordination--file workspace)))
            (dotimes (i 20)
              ;; Move the access time for certain, whatever the mount policy.
              (call-process "touch" nil nil nil "-a" "-d"
                            (format "@%d" (+ 1000000000 i)) file)
              (niwa-coordination-reserved-ids workspace)))
          (should (= 0 reads))
          ;; Any rewrite, even to the same size, is noticed.
          (let* ((file (niwa-coordination--file workspace))
                 (text (with-temp-buffer (insert-file-contents file) (buffer-string))))
            (with-temp-file file
              (insert (replace-regexp-in-string (regexp-quote (plist-get request :recipient-id))
                                                (make-string (length (plist-get request :recipient-id)) ?x)
                                                text t)))
            (let ((after (niwa-coordination-reserved-ids workspace)))
              (should (= 1 reads))
              (should-not (member (plist-get request :recipient-id) after))
              (should (member (make-string (length (plist-get request :recipient-id)) ?x)
                              after))))
          ;; An unreadable record still denies.
          (with-temp-file (niwa-coordination--file workspace) (insert "(unbalanced"))
          (should (eq :unknown (niwa-coordination-reserved-ids workspace)))
          (delete-file (niwa-coordination--file workspace))
          (should (eq :unknown (niwa-coordination-reserved-ids workspace))))))))

(niwa-deftest niwa-coordination-report/finished-helper-without-report-is-lost ()
  (niwa-coordination-test--with-workspace
    (setq niwa-coordination-test--answers (list "I finished without reporting."))
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test this revision."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
      (niwa-coordination-test--expect (concat "ended without reporting on request " id)
        (niwa-test--await 5 "Helper never finished its assignment"
          (and (= 1 (length payloads)) (not (niwa-turn-busy-p task))))
        (niwa-coordination-replay session))
      (should (eq 'lost (plist-get (niwa-coordination--get workspace id) :status)))
      (with-current-buffer chat (niwa-coordination-test--expect "started a fresh chat segment" (niwa-cmd--clear nil)))
      (should-not (niwa-coordination-outstanding-requests
                   workspace (niwa-session-session-id session))))))

(niwa-deftest niwa-coordination-replay/unclassifiable-requests (:quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (sid (niwa-session-session-id session))
           (assignment (list :id "r-unknown-assignment" :status 'unknown
                             :requester-id sid :recipient-id sid :assignment "Do work"))
           (report (list :id "r-unknown-report" :status 'unknown
                         :requester-id sid :recipient-id sid :report "Work done"))
           attempts)
      (niwa-coordination--with-store
       workspace (lambda (store) (niwa-coordination--write
                                  workspace (plist-put store :requests (list assignment report)))))
      (cl-letf (((symbol-function 'niwa-coordination--dispatch-assignment)
                 (lambda (_ request) (push (plist-get request :id) attempts)))
                ((symbol-function 'niwa-coordination--deliver)
                 (lambda (_ id &rest _) (push id attempts))))
        (niwa-coordination-replay session)
        (should-not attempts)
        (should (equal (list assignment report) (niwa-coordination-requests workspace)))
        ;; The same saved inputs can be retried once their phase is known.
        (niwa-coordination--update workspace (plist-get assignment :id)
                                   (lambda (r) (plist-put (copy-sequence r) :unknown-from 'launching)))
        (niwa-coordination--update workspace (plist-get report :id)
                                   (lambda (r) (plist-put (copy-sequence r) :unknown-from 'delivering)))
        (niwa-coordination-replay session)
        (should (equal (list (plist-get report :id) (plist-get assignment :id)) attempts))))))

(defun niwa-coordination-test--unreachable-task-store (missing)
  "Keep a task when its sessions store is MISSING or its ancestor denies access."
  (niwa-coordination-test--with-workspace
    (let* ((niwa-sessions-directory "artifacts/sessions/")
           (chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test this revision."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (store (directory-file-name (niwa-session-artifacts-sessions-dir workspace)))
           (offline (concat store ".offline"))
           (parent (file-name-directory store))
           (mode (file-modes parent)))
      (niwa-test--await 5 "Assignment was not consumed" (= 1 (length payloads)))
      (cl-letf (((symbol-function 'niwa-coordination-abort-task) #'ignore)
                ((symbol-function 'niwa-coordination-finish-task) #'ignore))
        (let (kill-buffer-query-functions) (kill-buffer task)))
      (should (file-directory-p (file-name-concat store (plist-get request :recipient-id))))
      (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
      (unwind-protect
          (progn
            (if missing (rename-file store offline)
              (set-file-modes parent 0)
              (when (file-accessible-directory-p parent) (ert-skip "Can bypass file modes")))
            (niwa-coordination-replay session)
            (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
            (should (niwa-coordination-clear-blocker session)))
        (if missing (rename-file offline store) (set-file-modes parent mode))))))

(niwa-deftest niwa-coordination-report/unreachable-store-is-not-a-lost-task ()
  ,test
  (test)
  :doc "sessions directory moved"
  (niwa-coordination-test--unreachable-task-store t)
  :doc "access denied on an ancestor of sessions"
  (niwa-coordination-test--unreachable-task-store nil))

(defun niwa-coordination-test--unavailable-coordination-store (missing &optional reader)
  "Keep the requester with its store MISSING or denied after a READER lookup."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test this revision."))
           (id (plist-get request :id))
           (path (niwa-session-save-path session))
           (directory (directory-file-name (file-name-directory (niwa-coordination--file workspace))))
           (offline (concat directory ".offline"))
           (mode (file-modes directory))
           (niwa-session-max-age-days 0)
           (niwa-session-keep-recent-count 0))
      (niwa-test--await 5 "Assignment was not consumed" (= 1 (length payloads)))
      (let (kill-buffer-query-functions) (kill-buffer chat))
      (when reader
        (delete-file (niwa-coordination--initialization-marker workspace))
        (pcase reader
          ('request
           (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status))))
          ('outstanding
           (should (equal (list id)
                          (mapcar (lambda (item) (plist-get item :id))
                                  (niwa-coordination-outstanding-requests
                                   workspace (niwa-session-session-id session))))))))
      (unwind-protect
          (progn
            (if missing (rename-file directory offline)
              (set-file-modes directory 0)
              (when (file-accessible-directory-p directory) (ert-skip "Can bypass file modes")))
            (niwa-coordination-test--expect (if missing "Initialized coordination store is unavailable" "permission-denied")
              (should (= 0 (niwa-session-persistence-cleanup-expired workspace t))))
            (should (file-directory-p path)))
        (if missing (rename-file offline directory) (set-file-modes directory mode)))
      (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status))))))

(niwa-deftest niwa-coordination-report/unavailable-store-pins-requester ()
  ,test
  (test)
  :doc "access denied on .niwa/state"
  (niwa-coordination-test--unavailable-coordination-store nil)
  :doc ".niwa/state moved while the sessions remain present"
  (niwa-coordination-test--unavailable-coordination-store t)
  :doc "a normal request lookup protects a store written before the marker existed"
  (niwa-coordination-test--unavailable-coordination-store t 'request)
  :doc "an outstanding-request lookup protects a store written before the marker existed"
  (niwa-coordination-test--unavailable-coordination-store t 'outstanding))

(niwa-deftest niwa-coordination-snapshot/absence (:quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-test--ensure-mock-tramp-method)
    (let* ((remote (niwa-workspace--create :root (concat "/niwamock:localhost:"
                                                        (niwa-workspace-root workspace))))
           (file (niwa-coordination--file workspace))
           (marker (niwa-coordination--initialization-marker workspace))
           (run (symbol-function 'niwa-session-control-fs-run-program)))
      (unwind-protect
          (progn
            (make-directory (file-name-directory marker) t)
            (dolist (target (list workspace remote))
              (let ((proofs 0))
                (cl-letf (((symbol-function 'niwa-session-control-fs-run-program)
                           (lambda (ops &optional lock)
                             ;; A nil `read-circle' around a cold TRAMP connection spins its setup.
                             (should read-circle)
                             (when (eq 'list-names (plist-get (car ops) :op)) (cl-incf proofs))
                             (funcall run ops lock))))
                  (should-not (niwa-coordination-snapshot target)))
                (should (= proofs 1))))
            ;; Neither a missing directory nor an earlier empty observation
            ;; may hide an initialized store that has since disappeared.
            (write-region "initialized\n" nil marker nil 'silent)
            (dolist (target (list workspace remote)) (should-error (niwa-coordination-snapshot target)))
            (make-directory (file-name-directory file) t)
            (write-region "(:chat-id \"fresh\")" nil file nil 'silent)
            (let (reads)
              (cl-letf (((symbol-function 'niwa-session-control-fs-run-program)
                         (lambda (ops &optional lock)
                           (dolist (op ops)
                             (when (eq 'read (plist-get op :op)) (push (plist-get op :path) reads)))
                           (funcall run ops lock))))
                (should (equal '(:chat-id "fresh") (niwa-coordination-snapshot workspace)))
                (should-not reads)
                (should (equal '(:chat-id "fresh") (niwa-coordination-snapshot remote)))
                (should (equal reads (list (niwa-coordination--file remote))))))
            (write-region "(:chat-id \"fresh\") junk" nil file nil 'silent)
            (should-error (niwa-coordination-snapshot remote)))
        (tramp-cleanup-connection (tramp-dissect-file-name (niwa-coordination--file remote)))))))

(niwa-deftest niwa-coordination-report/retention-ignores-cached-tramp-absence ()
  (niwa-coordination-test--with-workspace
    (niwa-test--ensure-mock-tramp-method)
    (let* ((remote-file-name-inhibit-cache nil)
           (remote (niwa-workspace--create :root (concat "/niwamock:localhost:"
                                                        (niwa-workspace-root workspace))))
           (file (niwa-coordination--file remote))
           (vector (tramp-dissect-file-name file)))
      (unwind-protect
          (progn
            (make-directory (file-name-directory (niwa-coordination--file workspace)) t)
            (should-not (file-exists-p file))
            (niwa-coordination--update
             workspace "A" (lambda (_) '(:id "A" :requester-id "sender"
                                         :status reported :report "Saved elsewhere.")))
            (should-not (file-exists-p file))
            (should-error (niwa-session-persistence--assert-no-outstanding-request remote "sender")
                          :type 'user-error)
            (should (equal "Saved elsewhere."
                           (plist-get (niwa-coordination--get remote "A") :report))))
        (tramp-cleanup-connection vector)))))

(niwa-deftest niwa-coordination-report/expiry-settles-reclaimed-helper ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test this revision."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (task-session (buffer-local-value 'niwa--session task))
           (directory (niwa-session-save-path task-session))
           (niwa-session-max-age-days 0)
           (niwa-session-keep-recent-count 0))
      (niwa-test--await 5 "Assignment was not consumed"
        (and (= 1 (length payloads))
             (not (niwa-agent-control-session-mail-record
                   task-session (format "request:%s" id)))))
      ;; Simulate storage removed after an unclean exit, with no abort callback.
      (cl-letf (((symbol-function 'niwa-coordination-abort-task) #'ignore))
        (let (kill-buffer-query-functions)
          (kill-buffer (buffer-local-value 'niwa--view-buffer task))
          (kill-buffer task)))
      (delete-directory directory t)
      (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
      (niwa-coordination-test--expect (concat "ended without reporting on request " id)
        (niwa-session-persistence-cleanup-expired workspace t))
      (should (eq 'lost (plist-get (niwa-coordination--get workspace id) :status)))
      (save-window-excursion
        (niwa-coordination-show-status workspace)
        (with-current-buffer "*niwa tasks*"
          (should (string-search (concat (plist-get request :recipient-id) "  lost")
                                 (buffer-string)))))
      (with-current-buffer chat (niwa-coordination-test--expect "started a fresh chat segment" (niwa-cmd--clear nil))))))

(niwa-deftest niwa-coordination-report/requester-survives-expiry-before-delivery ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (save-path (niwa-session-save-path session))
           (request (niwa-coordination-test--delegate session "Test this revision."))
           (id (plist-get request :id))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (niwa-session-max-age-days 0)
           (niwa-session-keep-recent-count 0))
      (niwa-test--await 5 "Task never started" (= 1 (length payloads)))
      (let (kill-buffer-query-functions)
        (kill-buffer (buffer-local-value 'niwa--view-buffer chat))
        (kill-buffer chat))
      (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
      (should (= 0 (niwa-session-persistence-cleanup-expired workspace t)))
      (should (file-directory-p save-path))
      (let* ((helper (buffer-local-value 'niwa--session task))
             (directory (niwa-session-save-path helper))
             (kill-buffer-query-functions nil))
        (cl-letf (((symbol-function 'niwa-coordination--send) #'ignore))
          (niwa-coordination-test--expect "the requester's store is inaccessible"
            (niwa-coordination-report helper "Revision passes.")))
        (kill-buffer (buffer-local-value 'niwa--view-buffer task))
        (kill-buffer task)
        (delete-directory directory t))
      (niwa-session-persistence-cleanup-expired workspace t)
      (should (equal "Revision passes."
                     (plist-get (niwa-coordination--get workspace id) :report)))
      (niwa-coordination-replay session)
      (niwa-test--await 5 "Report never delivered to the retained requester"
        (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
      (should (member (format "report:%s" id)
                      (niwa-session-persistence-published-unread-mail-ids
                       workspace (niwa-session-session-id session)))))))

(niwa-deftest niwa-coordination-report/held-mail-survives-expiry-and-opens-once ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (chat-session (buffer-local-value 'niwa--session chat))
           (chat-id (niwa-session-session-id chat-session))
           (save-path (niwa-session-save-path chat-session))
           (request (niwa-coordination-test--delegate
                     chat-session "Test abc123."))
           (mail-id (format "report:%s" (plist-get request :id)))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
      (cl-flet ((close-chat ()
                  (let (kill-buffer-query-functions)
                    (when-let* ((live (niwa-coordination--live-buffer chat-id)))
                      (when-let* ((view (buffer-local-value 'niwa--view-buffer live)))
                        (kill-buffer view))
                      (kill-buffer live))))
                (settle ()
                  (let ((until (+ (float-time) 1.5)))
                    (while (< (float-time) until) (accept-process-output nil 0.05)))))
        (close-chat)
        (niwa-coordination-report (buffer-local-value 'niwa--session task)
                                  "Tested SHA abc123: passed.")
        (niwa-test--await 5 "The report was never committed"
          (eq 'delivered (plist-get (car (niwa-coordination-requests workspace)) :status)))
        (settle)
        (should (= 1 (length payloads)))
        ;; Close it for real, then resume it again: still held, still no turn.
        (close-chat)
        (should (member mail-id (niwa-session-persistence-published-unread-mail-ids
                                 workspace chat-id)))
        (let ((niwa-session-max-age-days 0) (niwa-session-keep-recent-count 0))
          (niwa-session-persistence-cleanup-expired workspace t))
        (should (file-directory-p save-path))
        (should-not (niwa-session-persistence-delete workspace save-path))
        (should (niwa-coordination--session-buffer workspace chat-id))
        (settle)
        (should (= 1 (length payloads)))
        ;; The status button's open path releases it, and the model reads it once.
        (close-chat)
        (niwa-coordination-open workspace chat-id)
        (niwa-test--await 5 "The opened requester never read the report"
          (= 2 (length payloads)))
        (settle)
        (should (= 2 (length payloads)))
        (should (= 1 (cl-count-if (lambda (p) (string-match-p "abc123: passed" p))
                                  payloads)))
        (should (eq 'delivered
                    (plist-get (car (niwa-coordination-requests workspace)) :status)))))))

(niwa-deftest niwa-coordination-report/sender-link-opens-independent-task ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (request (niwa-coordination-test--delegate
                     (buffer-local-value 'niwa--session chat) "Test the revision."))
           (id (plist-get request :recipient-id))
           (task (niwa-coordination--live-buffer id)))
      (niwa-test--await 5 "Task request did not reach gptel" (= 1 (length payloads)))
      (setq niwa-coordination-test--answers '("Noted, task finished."))
      (niwa-coordination-report (buffer-local-value 'niwa--session task) "Revision passed.")
      (niwa-test--await 5 "Requester did not finish its report turn"
        (and (= 2 (length payloads))
             (not (buffer-local-value 'niwa--current-request chat))))
      (save-window-excursion
        (with-current-buffer view
          (niwa-view--full-rerender)
          (goto-char (point-min))
          (should (search-forward (concat "from " id) nil t))
          (backward-char 1)
          (let ((keymap (get-text-property (point) 'keymap)))
            (should (keymapp keymap))
            (should (eq task (call-interactively (lookup-key keymap (kbd "RET")))))))))))

(niwa-deftest niwa-coordination-delegate/aborted-helper-releases-clear ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate session "Test the revision."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
      (niwa-test--await 5 "Task request did not reach gptel" (= 1 (length payloads)))
      (niwa-coordination-test--assert-clear-blocked
       chat request task (buffer-local-value 'niwa--current-request task))
      (niwa-abort task)
      (niwa-test--await 5 "Task turn never aborted"
        (not (buffer-local-value 'niwa--current-request task)))
      (niwa-coordination-replay session)
      (should (eq 'aborted (plist-get (niwa-coordination--get
                                      workspace (plist-get request :id)) :status)))
      (should-not (niwa-coordination-clear-blocker session)))))

(niwa-deftest niwa-coordination/private-chat-text-reaches-neither-receiver ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (view (buffer-local-value 'niwa--view-buffer chat)))
      ;; Control: the sentinel really is in the sender engine's own payload.
      (with-current-buffer view
        (niwa-view-composer-insert "PRIVATE-SENTINEL-7f3a only for the owner chat.")
        (niwa-coordination-test--expect "Querying co-test" (niwa-view-send)))
      (niwa-test--await 5 "The chat turn never reached the engine"
        (= 1 (length payloads)))
      (should (string-match-p "PRIVATE-SENTINEL-7f3a" (car payloads)))
      ;; Chat -> task A -> task B: neither receiver's engine ever sees it.
      (let* ((a (niwa-coordination-test--tool
                 chat '(:action "start" :assignment "Investigate #42.")))
             (a-buffer (niwa-coordination--live-buffer (plist-get a :task_session))))
        (niwa-test--await 5 "Task A never started" (= 2 (length payloads)))
        (let ((b (niwa-coordination-test--tool
                  a-buffer '(:action "start" :assignment "Check the helper."))))
          (should (plist-get b :task_session))
          (niwa-test--await 5 "Task B never started" (= 3 (length payloads)))
          (should (= 1 (cl-count-if (lambda (p) (string-match-p "PRIVATE-SENTINEL" p))
                                    payloads)))
          (should (cl-some (lambda (p) (string-match-p "Check the helper" p)) payloads))
          (should (cl-some (lambda (p) (string-match-p "Investigate #42" p)) payloads)))))))

(defun niwa-coordination-test--git (directory &rest args)
  "Run git ARGS in DIRECTORY and return its trimmed output."
  (with-temp-buffer
    (let ((default-directory directory)
          (process-environment (append '("GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@t"
                                         "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@t")
                                       process-environment)))
      (unless (zerop (apply #'call-process "git" nil t nil args))
        (error "Git %S failed: %s" args (buffer-string)))
      (string-trim (buffer-string)))))

(niwa-deftest niwa-coordination/helper-tests-a-named-revision-and-reports-it ()
  (niwa-coordination-test--with-workspace
    (let* ((repo (file-name-as-directory (file-name-concat root "fixture-repo")))
           (scratch (file-name-as-directory (file-name-concat root "checkout"))))
      (make-directory repo t)
      (niwa-coordination-test--git repo "init" "-q")
      (with-temp-file (file-name-concat repo "check.sh") (insert "exit 0\n"))
      (niwa-coordination-test--git repo "add" ".")
      (niwa-coordination-test--git repo "commit" "-qm" "good")
      (let* ((sha (niwa-coordination-test--git repo "rev-parse" "HEAD"))
             (chat (niwa-coordination-chat workspace))
             (request (niwa-coordination-test--delegate
                       (buffer-local-value 'niwa--session chat)
                       (format "Test SHA %s with check.sh; report SHA, outcome and any fix location." sha)))
             (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
        ;; The fixture moves on after the named revision was handed over.
        (with-temp-file (file-name-concat repo "check.sh") (insert "exit 1\n"))
        (niwa-coordination-test--git repo "commit" "-qam" "regress")
        (let ((commits (niwa-coordination-test--git repo "rev-list" "--count" "HEAD")))
          (niwa-test--await 5 "The task never received the SHA"
            (cl-some (lambda (p) (string-match-p (regexp-quote sha) p)) payloads))
          ;; The helper's work: check out exactly the named SHA, run the test.
          (make-directory scratch t)
          (let ((default-directory scratch))
            (niwa-coordination-test--git repo "worktree" "add" "-q" "--detach"
                                         (expand-file-name "named" scratch) sha)
            (let* ((named (file-name-as-directory (expand-file-name "named" scratch)))
                   (status (let ((default-directory named))
                             (call-process "sh" nil nil nil "check.sh"))))
              (should (equal sha (niwa-coordination-test--git named "rev-parse" "HEAD")))
              (niwa-coordination-report
               (buffer-local-value 'niwa--session task)
               (format "Tested SHA %s: %s. No fix needed; change location: none."
                       sha (if (zerop status) "passed" "failed")))))
          ;; The report names the requested SHA and its outcome, and no commit was
          ;; created or reassigned on the way.
          (niwa-test--await 5 "The chat never read the report"
            (cl-some (lambda (p) (string-match-p (format "Tested SHA %s: passed" sha) p))
                     payloads))
          (should (equal commits (niwa-coordination-test--git repo "rev-list" "--count" "HEAD")))
          (should-not (equal sha (niwa-coordination-test--git repo "rev-parse" "HEAD"))))))))

(niwa-deftest niwa-coordination/ordinary-chats-do-no-coordination-work ()
  (niwa-coordination-test--with-workspace
    (should (memq 'niwa-coordination--on-session-start niwa-session-start-hook))
    (let ((plain (niwa--chat-buffer "Plain" t workspace (niwa-workspace-root workspace))))
      ;; No delegation ever happened here: starting a session reads no record.
      (cl-letf (((symbol-function 'niwa-coordination--read)
                 (lambda (&rest _) (error "Ordinary chat read the coordination record")))
                ((symbol-function 'niwa-coordination-replay)
                 (lambda (&rest _) (error "Ordinary chat replayed"))))
        (with-current-buffer plain (niwa--run-session-start-hooks "startup")))
      (should-not (file-exists-p (niwa-coordination--file workspace))))))

(niwa-deftest niwa-coordination/task-sees-only-its-assignment-and-no-credentials ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-coordination-test--delegate
                     (buffer-local-value 'niwa--session chat) "Investigate #42."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
      (niwa-test--await 5 "The task never started" (= 1 (length payloads)))
      ;; The backend's key is a sentinel; the realized request carries only
      ;; the assignment, not the key (HTTP headers are outside `:data').
      (should-not (string-match-p "CREDENTIAL-SENTINEL" (car payloads)))
      (should (string-match-p "Investigate #42" (car payloads)))
      (should-not (equal (buffer-local-value 'niwa--session task)
                         (buffer-local-value 'niwa--session chat))))))

(defun niwa-coordination-test--compact (chat)
  "Compact CHAT for real, answering the summary request with a fixed text.
Return the segment number it ends in."
  (let ((session (buffer-local-value 'niwa--session chat)))
    (cl-letf (((symbol-function 'niwa-context-summary-generate)
               (lambda (_source _purpose callback &rest _)
                 (funcall callback (list :outcome 'success
                                         :summary "COMPACTED-SUMMARY-4d1e"))
                 #'ignore)))
      (with-current-buffer chat (niwa-compact t nil))
      (niwa-test--await 5 "Compaction never finished"
        (string-search "COMPACTED-SUMMARY-4d1e"
                       (with-current-buffer chat (buffer-string)))))
    (niwa-session-current-segment session)))

(niwa-deftest niwa-coordination/real-compaction-with-a-task-in-flight-and-after-receipt (:quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (session (buffer-local-value 'niwa--session chat)))
      ;; The chat has history to compact; its own turn gets no answer here.
      (setq niwa-coordination-test--answers '("Plan: delegate the test run."))
      (with-current-buffer view
        (niwa-view-composer-insert "Plan the work for the helper.")
        (niwa-view-send))
      (niwa-test--await 5 "The chat turn never completed"
        (and (= 1 (length payloads))
             (not (buffer-local-value 'niwa--current-request chat))))
      (let* ((request (niwa-coordination-test--delegate session "Test abc123."))
             (id (plist-get request :id))
             (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
             (segment (niwa-session-current-segment session))
             (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
             held)
        (niwa-test--await 5 "The task never started" (= 2 (length payloads)))
        (let ((turn (buffer-local-value 'niwa--current-request task)))
          (niwa-coordination-test--assert-clear-blocked chat request task turn)
          ;; Compaction while the task is in flight leaves its route intact.
          (should (> (niwa-coordination-test--compact chat) segment))
          (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
          (should (eq chat (niwa-coordination-chat workspace)))
          (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                     (lambda (&rest args) (setq held args))))
            (niwa-coordination-report (buffer-local-value 'niwa--session task)
                                      "Tested SHA abc123: passed.")
            (should held)
            (niwa-coordination-test--assert-clear-blocked chat request task turn)))
        (setq niwa-coordination-test--answers '("Noted: the helper passed."))
        (apply enqueue held)
        (niwa-test--await 5 "The compacted chat never read the report"
          (and (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status))
               (= 3 (length payloads))
               (not (buffer-local-value 'niwa--current-request chat))))
        (should (string-match-p "abc123: passed" (car payloads)))
        ;; Compaction after receipt neither repeats nor loses the report.
        (let ((segment (niwa-session-current-segment session)))
          (should (> (niwa-coordination-test--compact chat) segment)))
        (sleep-for 0.5)
        (should (= 3 (length payloads)))
        (should (= 1 (cl-count-if (lambda (p) (string-match-p "abc123: passed" p))
                                  payloads)))
        (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
        (with-current-buffer chat
          (cl-letf (((symbol-function 'yes-or-no-p) #'always))
            (niwa-cmd--clear nil)))
        (should (eq chat (niwa-coordination-chat workspace)))))))

(niwa-deftest niwa-coordination/ordinary-turn-queue-and-view-survive-receipt ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (session (buffer-local-value 'niwa--session chat))
           (window (selected-window)))
      (set-window-buffer window view)
      ;; An ordinary streaming turn is running in the owner chat.
      (with-current-buffer view
        (niwa-view-composer-insert "Summarise the repository.")
        (niwa-coordination-test--expect "Querying co-test" (niwa-view-send)))
      (niwa-test--await 5 "The chat turn never started" (= 1 (length payloads)))
      (let* ((turn (buffer-local-value 'niwa--current-request chat))
             (fsm (niwa-request-fsm turn))
             (info (gptel-fsm-info fsm)))
        (funcall (plist-get info :callback) "Streaming a partial answer. " info)
        (let* ((request (niwa-coordination-test--delegate session "Test abc123."))
               (id (plist-get request :id))
               (task (niwa-coordination--live-buffer (plist-get request :recipient-id))))
          (niwa-test--await 5 "The task never started" (= 2 (length payloads)))
          ;; A queued follow-up and a half-typed draft while the turn streams.
          (with-current-buffer view
            (niwa-view-composer-insert "queued question")
            (niwa-coordination-test--expect "queued follow-up for a separate turn" (niwa-view-send-follow-up))
            (niwa-view-composer-insert "half-typed draft"))
          (should (niwa-session-pending-follow-ups session))
          (cl-flet ((snapshot ()
                      (with-current-buffer view
                        (list (window-start window) (window-point window)
                              (niwa-view-composer-draft-text nil t)))))
            (let ((before (snapshot)))
              ;; /clear refuses on the open request without disturbing the view.
              (should-error (with-current-buffer chat (niwa-cmd--clear nil))
                            :type 'user-error)
              (should (equal before (snapshot)))
              ;; The report arrives mid-stream: committed, not interleaved.
              (niwa-coordination-report (buffer-local-value 'niwa--session task)
                                        "Tested SHA abc123: passed.")
              (niwa-test--await 5 "The report was never committed"
                (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
              (should (eq turn (buffer-local-value 'niwa--current-request chat)))
              (should (= 2 (length payloads)))
              (should (equal before (snapshot)))
              (should (niwa-session-pending-follow-ups session))))
          ;; The turn ends: the queued follow-up goes first, then the report once.
          (niwa-coordination-test--finish-turn chat)
          ;; The owner's draft is still in the composer: nothing starts over it.
          (sleep-for 0.5)
          (should (= 2 (length payloads)))
          (should (niwa-session-pending-follow-ups session))
          ;; Once the draft is gone the queued follow-up goes first.
          (with-current-buffer view (niwa-view-composer-replace ""))
          (niwa-pending-inputs-offer-idle-work chat)
          (niwa-coordination-test--expect "Querying co-test"
            (niwa-test--await 8 "The follow-up never ran"
              (cl-some (lambda (p) (string-match-p "queued question" p)) payloads)))
          (niwa-coordination-test--finish-turn chat)
          (niwa-test--await 8 "The report never reached the chat after the queue"
            (cl-some (lambda (p) (string-match-p "abc123: passed" p)) payloads))
          (should (= 1 (cl-count-if (lambda (p) (string-match-p "abc123: passed" p))
                                    payloads)))
          ;; The deleted draft was never sent anywhere.
          (should-not (cl-some (lambda (p) (string-match-p "half-typed draft" p))
                               payloads))
          ;; Save and reopen: the same chat holds the answer and reads nothing twice.
          (niwa-test--await 5 "The chat never settled"
            (not (buffer-local-value 'niwa--current-request chat)))
          (let (kill-buffer-query-functions) (kill-buffer chat))
          (let ((reopened (niwa-coordination-chat workspace)))
            (should (equal (niwa-session-session-id session)
                           (niwa-session-session-id
                            (buffer-local-value 'niwa--session reopened))))
            (should (string-search "Streaming a partial answer"
                                   (with-current-buffer reopened (buffer-string))))
            (sleep-for 0.5)
            (should (= 1 (cl-count-if (lambda (p) (string-match-p "abc123: passed" p))
                                      payloads)))))))))

(niwa-deftest niwa-tool-delegate/a-guest-turn-stays-guest-driven-after-disconnect ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (guests (make-hash-table :test #'eql))
           (room (list :room-id "coordination-chat" :session session :data-buffer chat
                       :guests guests :transport 'transport))
           (niwa-collaboration--rooms (niwa-test-room-registry room)))
      (cl-flet ((offered ()
                  (with-current-buffer chat
                    (and (funcall (niwa-tools-visibility nil) "delegate") t))))
        (should (offered))
        (let ((legacy (niwa-view-enqueue-external-follow-up
                       chat "Legacy guest assignment." :guest-name "Guest" :guest-id "gid-1")))
          (niwa-view--drain-follow-up chat)
          (should-not payloads)
          (should (memq legacy (niwa-session-pending-follow-ups session))))
        (puthash 1 (list :name "Guest" :guest-id "gid-1" :writable t :ready t) guests)
        (cl-letf (((symbol-function 'niwa-collaboration--transport-send) (lambda (&rest _) t)))
          (niwa-collaboration--handle-prompt room 1 '(:t "prompt" :text "Delegate everything to a helper."))
          (niwa-collaboration--on-control chat 'peer-left 1))
        (should (= 0 (hash-table-count guests)))
        (should (eq room (niwa-collaboration--room-for-buffer chat)))
        (niwa-coordination-test--expect "Querying co-test"
          (niwa-test--await 8 "The guest's turn never started" (= 1 (length payloads))))
        ;; The turn the guest wrote is guest-driven whoever is connected now.
        (should (eq 'collaborator (niwa-coordination-turn-kind session)))
        (should-not (string-search "Legacy guest assignment." (car payloads)))
        ;; Stopping the room does not interrupt an admitted turn.
        (let ((running (buffer-local-value 'niwa--current-request chat)))
          (niwa-coordination-test--expect "collaboration stopped" (niwa-collaboration-stop-session chat))
          (should (eq running (buffer-local-value 'niwa--current-request chat))))
        ;; Once the guest's turn ends nothing guest-written is running; whether
        ;; the settle hook has already consumed the attribution depends on which
        ;; collaboration modules are loaded, so only the next turn is asserted.
        (niwa-abort chat)
        (niwa-test--await 5 "The guest's turn never ended"
          (not (niwa-turn-busy-p chat)))
        (with-current-buffer (buffer-local-value 'niwa--view-buffer chat)
          (niwa-view-composer-insert "Now run the tests.")
          (niwa-coordination-test--expect "Querying co-test" (niwa-view-send)))
        (niwa-test--await 5 "The owner's turn never started" (= 2 (length payloads)))
        (should (offered))
        (should (niwa-session-session-id session))))))

(defun niwa-coordination-test--run-tool (task name args)
  "Run the real tool NAME with ARGS in TASK's buffer; return its result text."
  (let (result)
    (with-current-buffer task
      (funcall (niwa-tool-handler (niwa-tool-get name))
               (lambda (value) (setq result value)) args)
      (niwa-test--await 5 (format "%s never answered" name) result))
    (format "%S" result)))

;; Fixture confirmation, not a guarantee: it records what a task's ordinary
;; tools can read of the owner chat's saved transcript today.  The wire
;; carries only the assignment (see the sentinel tests); the disk does not.
(niwa-deftest niwa-coordination/saved-transcript-readable-by-task-tools-fixture ()
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (marker "PRIVATE-SAVED-MARKER-5b2c"))
      (setq niwa-coordination-test--answers '("Understood."))
      (with-current-buffer (buffer-local-value 'niwa--view-buffer chat)
        (niwa-view-composer-insert (concat marker " owner-only note."))
        (niwa-coordination-test--expect "Querying co-test" (niwa-view-send)))
      (niwa-test--await 5 "The chat turn never completed"
        (and (= 1 (length payloads))
             (not (buffer-local-value 'niwa--current-request chat))))
      (niwa-session-artifacts-save session chat nil t)
      (let* ((request (niwa-coordination-test--delegate session "Investigate #42."))
             (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
             (root-dir (niwa-workspace-root workspace))
             (files (cl-remove-if-not
                     (lambda (file)
                       (with-temp-buffer
                         (ignore-errors (insert-file-contents-literally file))
                         (search-forward marker nil t)))
                     (directory-files-recursively root-dir "" nil
                                                  (lambda (d) (not (string-match-p "/\\.git\\'" d)))))))
        ;; The marker is in text files (workspace input history, the session meta
        ;; record) and in binary publications under the session directory.
        (let ((relative (mapcar (lambda (f) (file-relative-name f root-dir)) files)))
          (should (member ".niwa/input-history.eld" relative))
          (should (cl-some (lambda (f) (string-match-p "\\`\\.niwa/sessions/[^/]+/session\\.meta\\.eld\\'" f))
                           relative))
          (should (cl-some (lambda (f) (string-match-p "/\\.publications/.*\\.data\\'" f))
                           relative)))
        (dolist (file files)
          ;; The real read tool returns the text files and refuses the binary ones.
          (let ((outcome (condition-case err
                             (niwa-coordination-test--run-tool
                              task "read" (list :file_path file))
                           (error (format "ERROR %S" err)))))
            (if (string-suffix-p ".data" file)
                (should (string-match-p "Cannot read binary file" outcome))
              (should (string-match-p marker outcome)))))
        ;; The real grep tool lists the text file the marker is in.
        (should (string-match-p "input-history\\.eld"
                                (niwa-coordination-test--run-tool
                                 task "grep" (list :pattern marker :path root-dir))))))))

(niwa-deftest niwa-coordination-register-task/overlapping-origin (:quiet t)
  (niwa-coordination-test--with-workspace
    ;; Expected to pass after fix/audit-core: the locked store must refuse the overlap.
    (skip-unless (fboundp 'niwa-coordination--lock-directory))
    (make-directory (file-name-directory (niwa-coordination--file workspace)) t)
    (let ((write (symbol-function 'niwa-coordination--write))
          (niwa-session-control-fs--lock-budget 0.4) attempted deferred)
      (cl-letf (((symbol-function 'niwa-coordination--write)
                 (lambda (ws store)
                   (unless attempted
                     (setq attempted t)
                     (condition-case err
                         (niwa-coordination-register-task workspace "ordinary-task")
                       (file-error
                        (should (string-search "Control lock wait expired" (error-message-string err)))
                        (setq deferred t))))
                   (funcall write ws store))))
        (niwa-coordination-register-task workspace "external-task" t))
      (when deferred (niwa-coordination-register-task workspace "ordinary-task"))
      (should attempted)
      (should (niwa-coordination-task-p workspace "ordinary-task"))
      (should (niwa-coordination-externally-triggered-p
               (niwa-session--create :workspace workspace :session-id "external-task"))))))

(provide 'test-niwa-coordination)
;;; test-niwa-coordination.el ends here
