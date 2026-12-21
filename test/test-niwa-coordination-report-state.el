;;; test-niwa-coordination-report-state.el --- Structured Delegate reports -*- lexical-binding: t -*-

;;; Commentary:
;; progress and blocked reports are non-final: they update the request record
;; the owner sees and keep the task resumable.  A blocker wakes the requester.
;; ready, failed and dropped are final and delivered once.

;;; Code:

(require 'niwa-agent-control)
(require 'niwa-coordination)
(require 'niwa-compact-target)
(require 'niwa-pipeline)
(require 'niwa-tool-delegate)
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration)
(require 'niwa-collaboration-transport)
(require 'niwa-chat)
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))

(defun niwa-coordination-rs--tool (buffer args)
  "Run the Delegate tool with ARGS in BUFFER and return its decoded result."
  (let (result)
    (with-current-buffer buffer
      (niwa-tool-delegate--handle (lambda (value) (setq result value)) args))
    (json-parse-string (plist-get result :result) :object-type 'plist)))

(defun niwa-coordination-rs--lobby (workspace)
  "Return a lobby for WORKSPACE with one owner guest, peer 3."
  (let ((guests (make-hash-table :test #'eql)))
    (puthash 3 '(:name "Owner" :writable t :owner t) guests)
    (list :transport 'transport :guests guests :workspace workspace
          :directory (niwa-workspace-root workspace) :project "p")))

(defun niwa-coordination-rs--listed (lobby peer)
  "Return the session rows LOBBY sends PEER."
  (let (sent)
    (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
               (lambda (_transport _peer frame) (setq sent frame) t)))
      (niwa-collaboration-lobby--send-listing lobby peer))
    (append (plist-get sent :sessions) nil)))

(defmacro niwa-coordination-report-state-test--with-task (&rest body)
  "Run BODY with WORKSPACE, CHAT, SESSION, REQUEST, ID, TASK and TASK-SESSION bound."
  (declare (indent 0) (debug t))
  `(niwa-coordination-test--with-workspace
     (let* ((chat (niwa-coordination-chat workspace))
            (session (buffer-local-value 'niwa--session chat))
            (request (niwa-coordination-test--delegate session "Test abc123."))
            (id (plist-get request :id))
            (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
            (task-session (buffer-local-value 'niwa--session task)))
       (niwa-test--await 5 "The task never started" (= 1 (length payloads)))
       ,@body)))

(niwa-deftest niwa-coordination-report-state/blocked-stays-open-and-resumable ()
  (niwa-coordination-report-state-test--with-task
    (cl-flet ((open () (niwa-coordination-task-report workspace (niwa-session-session-id task-session)))
              (record () (niwa-coordination--get workspace id)))
      (niwa-coordination-report task-session "Reading logs" 'progress)
      (should (equal '(:state "progress" :summary "Reading logs") (open)))
      (niwa-coordination-report task-session (make-string 501 ?界) 'progress (make-string 501 ?a))
      (should (= 500 (length (plist-get (open) :summary))))
      (should (= 500 (length (plist-get (open) :question))))
      (niwa-coordination-report task-session "Reading logs" 'progress nil)
      ;; A blocked report needs its one question, and says nothing without it.
      (should-error (niwa-coordination-report task-session "Stuck" 'blocked) :type 'user-error)
      (should-error (niwa-coordination-report task-session "x" 'bogus) :type 'user-error)
      (should (eq 'blocked (plist-get (niwa-coordination-report
                                       task-session "Need a decision" 'blocked "Which branch?")
                                      :state)))
      (niwa-test--await 5 "The blocker never woke the requester" (= 2 (length payloads)))
      (should (string-search (format "Request %s blocked: Need a decision" id) (car payloads)))
      (should (string-search "Question: Which branch?" (car payloads)))
      (niwa-coordination-test--finish-turn chat)
      (should (equal '(:state "blocked" :summary "Need a decision"
                       :question "Which branch?" :needsYou t)
                     (open)))
      ;; Omitted keeps the question; a new text replaces it.
      (niwa-coordination-report task-session "Still waiting" 'progress)
      (should (equal "Which branch?" (plist-get (record) :question)))
      (niwa-coordination-report task-session "Still waiting" 'blocked "Which tag?")
      (should (equal "Which tag?" (plist-get (record) :question)))
      (niwa-test--await 5 "A new blocker did not wake the requester" (= 3 (length payloads)))
      (should (string-search "Which tag?" (car payloads)))
      (niwa-coordination-test--finish-turn chat)
      (niwa-coordination-report task-session "Still waiting" 'blocked)
      ;; A blocker is not a final answer.
      (should (eq 'awaiting (plist-get (record) :status)))
      (should-not (plist-member (record) :report))
      ;; The task ending its turn while the owner has not answered is not a loss,
      ;; and neither is a replay of the closed requester.
      (with-current-buffer task
        (setq niwa-coordination-room-kind 'task)
        (niwa-coordination-finish-task task-session))
      (niwa-coordination-replay session)
      (setq niwa-coordination--ids-memo nil)
      (should (eq 'awaiting (plist-get (record) :status)))
      (should (equal "Which tag?" (plist-get (record) :question)))
      ;; The owner's answer resumes the task: clearing the question drops the flag.
      (niwa-coordination-report task-session "Resumed" 'progress "")
      (should-not (plist-get (open) :needsYou))
      (should-not (plist-member (record) :question))
      ;; A later final report still reaches the requester once, with no question.
      (niwa-coordination-report task-session "Need a decision again" 'blocked "Ship it?")
      (niwa-test--await 5 "Missing blocker after resuming" (= 4 (length payloads)))
      (should (string-search "Ship it?" (car payloads)))
      (niwa-coordination-test--finish-turn chat)
      (niwa-coordination-report task-session "Could not reproduce" 'failed)
      (niwa-test--await 5 "The requester never received the report" (= 5 (length payloads)))
      (should (string-match-p "Failed: Could not reproduce" (car payloads)))
      (should (eq 'delivered (plist-get (record) :status)))
      (should (eq 'failed (plist-get (record) :state)))
      (should-not (plist-member (record) :question))
      (should-not (open))
      (should-error (niwa-coordination-report task-session "Again" 'progress) :type 'user-error))))

(niwa-deftest niwa-coordination--notify-blocker ()
  (niwa-coordination-report-state-test--with-task
    (let* ((changes 0)
           (niwa-coordination-report-changed-functions (list (lambda (_) (cl-incf changes))))
           diagnostic)
      (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                 (lambda (&rest _) (error "Session publication is stopping"))))
        (niwa-test--with-captured-messages diagnostic
          (should (eq 'blocked (plist-get (niwa-coordination-report task-session "Waiting" 'blocked "Which?")
                                          :state)))))
      (should (string-search "requester notification failed" diagnostic))
      (should (= 1 changes))
      (niwa-coordination-report task-session "Waiting" 'blocked)
      (niwa-test--await 5 "Missing retried blocker" (= 2 (length payloads)))
      (niwa-coordination-test--finish-turn chat)
      (niwa-test--await 5 "Requester save did not settle" (not (niwa-turn-busy-p chat)))
      (should-not (buffer-local-value 'niwa-session--save-failed chat))
      (let ((segment (niwa-session-current-segment session)))
        (with-current-buffer chat
          (niwa-compact-target--apply "Summary without blocker text.")
          (should-not (string-search "Which?" (buffer-string))))
        (should (> (niwa-session-current-segment session) segment)))
      (let (resent)
        (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                   (lambda (&rest _) (setq resent t))))
          (niwa-coordination-report task-session "Waiting" 'blocked))
        (should-not resent))
      (niwa-coordination-report task-session "Waiting" 'blocked "Which tag?")
      (niwa-test--await 5 "Missing replacement blocker" (= 3 (length payloads)))
      (should (string-search "Question: Which tag?" (car payloads))))))

(niwa-deftest niwa-coordination--notify-blocker/ack-write-failure ()
  (niwa-coordination-report-state-test--with-task
    (let ((update (symbol-function 'niwa-coordination--update))
          committed waking diagnostic)
      (niwa-test--with-captured-diagnostics diagnostic
        (cl-letf (((symbol-function 'niwa-coordination--update)
                   (lambda (ws key change)
                     (if (not (equal id key)) (funcall update ws key change)
                       (setq committed (car (niwa-agent-control-context-mailbox session))
                             waking (plist-get committed :wake))
                       (error "Injected blocker acknowledgement failure")))))
          (niwa-coordination-report task-session "Waiting" 'blocked "Which build?")
          (niwa-test--await 5 "Missing blocker acknowledgement" committed)
          (should (string-search "Which build?" (plist-get committed :payload)))
          (should waking)
          (niwa-test--await 5 "Acknowledgement failure stranded the blocker" (= 2 (length payloads)))))
      (should (string-search "Which build?" (car payloads)))
      (should (string-search "Injected blocker acknowledgement failure" diagnostic))
      (should-not (plist-get (niwa-coordination--get workspace id) :blocker-notified)))))

(niwa-deftest niwa-coordination-report-state/delegate-tool-states-and-question-semantics ()
  (niwa-coordination-report-state-test--with-task
    (let (outcome)
      (should-error (niwa-coordination-rs--tool
                     task '(:action "report" :state "bogus" :summary "x"))
                    :type 'user-error)
      (let ((blocked (niwa-coordination-rs--tool
                      task '(:action "report" :state "blocked" :summary "Need input"
                             :question "Which?"))))
        (should (equal "blocked" (plist-get blocked :state)))
        (should (equal "Which?" (plist-get blocked :question)))
        (with-current-buffer chat
          (niwa-pipeline-run-tool-outcome
           (niwa-tool-ensure "read") (lambda (value) (setq outcome value))
           (list :file_path (plist-get blocked :address)))
          (niwa-test--await 5 "Missing private request" outcome)
          (should (eq 'success (plist-get outcome :status)))
          (should (string-search "Question: Which?" (plist-get outcome :result)))))
      ;; Omitting keeps, an empty string clears.
      (should (equal "Which?" (plist-get (niwa-coordination-rs--tool
                                          task '(:action "report" :state "progress"
                                                 :summary "Waiting"))
                                         :question)))
      (should-not (plist-member (niwa-coordination-rs--tool
                                 task '(:action "report" :state "progress" :summary "Go"
                                        :question ""))
                                :question))
      ;; Without a state the report is final, as before.
      (niwa-coordination-rs--tool task '(:action "report" :summary "Done."))
      (niwa-test--await 5 "The report never reached the chat"
        (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status))))))

(niwa-deftest niwa-coordination-report-state/owner-sees-the-question ()
  (niwa-coordination-report-state-test--with-task
    (niwa-coordination-report task-session "Need a decision" 'blocked "Which branch?")
    ;; The lobby row of the task carries it for the browser.
    (let* ((lobby (niwa-coordination-rs--lobby workspace))
           (task-id (niwa-session-session-id task-session)))
      (cl-letf (((symbol-function 'niwa-collaboration--start)
                 (lambda (&rest _) '(:link-view "v" :link-full "f" :link-owner "o"))))
        (let ((row (seq-find (lambda (row) (equal task-id (plist-get row :id)))
                             (niwa-coordination-rs--listed lobby 3))))
          (should (equal '(:state "blocked" :summary "Need a decision"
                           :question "Which branch?" :needsYou t)
                         (plist-get row :report))))))
    ;; So does the tasks buffer.
    (niwa-coordination-show-status workspace)
    (with-current-buffer "*niwa tasks*"
      (should (string-match-p "needs you: Which branch\\?" (buffer-string))))))

(niwa-deftest niwa-coordination-report-state/replay-delivers-a-saved-final-report-once ()
  (niwa-coordination-report-state-test--with-task
    (niwa-coordination-report task-session "Need a decision" 'blocked "Which branch?")
    (niwa-test--await 5 "Missing blocker" (= 2 (length payloads)))
    (niwa-coordination-test--finish-turn chat)
    ;; A crash after the final report was saved but before its mail committed.
    (niwa-coordination--update
     workspace id
     (lambda (r)
       (cl-remf r :question)
       (plist-put (plist-put (plist-put (copy-sequence r) :status 'reported)
                             :state 'dropped)
                  :report "Dropped: superseded by #43.")))
    (niwa-coordination-replay session)
    (niwa-test--await 5 "The saved report was never delivered" (= 3 (length payloads)))
    (niwa-coordination-replay session)
    (should (= 3 (length payloads)))
    (should (string-match-p "Dropped: superseded by #43\\." (car payloads)))
    (should (equal '(delivered dropped)
                   (list (plist-get (niwa-coordination--get workspace id) :status)
                         (plist-get (niwa-coordination--get workspace id) :state))))
    (should-not (plist-member (niwa-coordination--get workspace id) :question))))

(provide 'test-niwa-coordination-report-state)
;;; test-niwa-coordination-report-state.el ends here
