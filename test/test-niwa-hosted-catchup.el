;;; test-niwa-hosted-catchup.el --- Catch-up after downtime and a read-only follower -*- lexical-binding: t -*-

;;; Commentary:
;; A replayable local source receives events while the host is down.  The
;; restarted host uses Inbox receipts to avoid a second task, turn or notice.
;; Its reviewed reply goes only to the local recording connector.  Separately,
;; a read-only TRAMP follower sees the owner's committed head without gaining
;; authority.  Neither the session lease nor Inbox receipts fence delivery.

;;; Code:

(require 'niwa-recording-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-recording-test-support"))
(require 'niwa-tool-outbox)
(require 'button)
(require 'niwa-session-control-transfer)
(require 'niwa-session-durability)
(require 'niwa-session-publication)
(require 'niwa-claude-code-context)
(require 'niwa-pending-inputs)
(require 'tramp-sh)
(require 'niwa-chat)
(require 'niwa-workspace-inbox)
(require 'niwa-coordination)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-hosted-catchup-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-hosted-catchup-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(defconst niwa-catchup-test--thread "recording-thread")

(defun niwa-catchup-test--drop (source id author text)
  "Write event ID from AUTHOR with TEXT into the disposable SOURCE."
  (niwa--write-private-data-file
   (file-name-concat source (concat id ".eld"))
   (list :event-id id :thread-id niwa-catchup-test--thread
         :facts (list :author author :body text))))

(defun niwa-catchup-test--settings (workspace connection)
  "Allow Alice to start WORKSPACE's CONNECTION and Bob to follow up.
Configured reply guidance rides the task's first Inbox mail."
  (let ((settings (niwa-recording-test--settings
                   connection 'reviewed '((:name "alice" :when (:author "alice") :reply_permission inherit))
                   '(:author "bob"))))
    (setf (plist-get settings :outbox) '(:reply_permission reviewed :reply_guidance "Reply as the catch-up fixture."))
    (niwa-workspace-inbox-write-settings workspace connection (plist-put settings :source '("recording")))))

(defun niwa-catchup-test--poll (workspace connection source adapter)
  "Replay every event in SOURCE into CONNECTION in WORKSPACE via ADAPTER."
  (dolist (file (directory-files source t "\\.eld\\'"))
    (let* ((event (niwa--read-data-file file))
           (id (plist-get event :event-id)))
      (niwa-recording-test--offer adapter event t)
      (niwa-test--await 5 "Connector event was not recorded"
        (niwa-workspace-inbox-find-receipt workspace connection id))
      (niwa-workspace-outbox-notify-owner
       workspace (concat connection ":" id) (concat "Recorded catch-up event " id)))))

(defun niwa-catchup-test--received (adapter)
  "Return a sorted list of distinct event IDs acked by ADAPTER."
  (sort (delete-dups (niwa-recording-test--received adapter)) #'string<))

(defun niwa-catchup-test--published-p (workspace connection id)
  "Return non-nil if WORKSPACE has published CONNECTION event ID."
  (let* ((event (niwa-workspace-inbox-find-receipt workspace connection id))
         (task (plist-get event :recipient)))
    (and task (member (niwa-workspace-inbox--mail-id connection id (plist-get event :epoch))
                      (niwa-session-persistence-published-unread-mail-ids workspace task)))))

(defun niwa-catchup-test--turns (text)
  "Return how many recorded provider requests carry TEXT."
  (cl-count-if (lambda (p) (string-search text p))
               niwa-coordination-test--payloads))

(defmacro niwa-catchup-test--with-workspace (&rest body)
  "Run BODY in a hosted workspace with managed connector fixtures."
  (declare (indent 0) (debug t))
  `(niwa-coordination-test--with-workspace
     (niwa-recording-test--with-processes ,@body)))

(niwa-deftest niwa-hosted-catchup/replays-without-duplicating-a-busy-task (:quiet t)
  (niwa-catchup-test--with-workspace
    (let* ((source (file-name-concat root "source"))
           (connection "recording-01")
           (events (lambda () (plist-get (niwa-workspace-inbox-thread-record
                                          workspace connection niwa-catchup-test--thread) :events))))
      (make-directory source)
      (niwa-catchup-test--settings workspace connection)
      (niwa-catchup-test--drop source "c1" "alice" "CATCHUP-ONE")
      (should-not (funcall events))
      (should-not niwa-coordination-test--payloads)
      (let ((adapter (niwa-recording-test--start workspace connection)))
        (niwa-catchup-test--poll workspace connection source adapter)
        (niwa-test--await 5 "First catch-up event was not claimed"
          (equal '("c1") (niwa-catchup-test--received adapter)))
        (niwa-test--await 5 "catch-up turn never ran"
          (= 1 (niwa-catchup-test--turns "CATCHUP-ONE")))
        (niwa-catchup-test--drop source "c2" "bob" "CATCHUP-TWO")
        (niwa-catchup-test--poll workspace connection source adapter)
        (niwa-test--await 5 "Busy task's follow-up was not published"
          (niwa-catchup-test--published-p workspace connection "c2"))
        (niwa-recording-test--stop adapter))
      (let* ((original (funcall events))
             (notices (niwa-workspace-outbox-notices workspace))
             (task (niwa-workspace-inbox-route workspace connection niwa-catchup-test--thread))
             (adapter (niwa-recording-test--start workspace connection)))
        (should (= 2 (length original)))
        (should (= 2 (length notices)))
        (niwa-catchup-test--poll workspace connection source adapter)
        (niwa-test--await 5 "Claimed event was not re-acknowledged"
          (equal '("c1") (niwa-catchup-test--received adapter)))
        (should (equal original (funcall events)))
        (should (equal notices (niwa-workspace-outbox-notices workspace)))
        (niwa-catchup-test--drop source "c3" "bob" "CATCHUP-THREE")
        (niwa-catchup-test--poll workspace connection source adapter)
        (niwa-test--await 5 "New event after replay was not published"
          (niwa-catchup-test--published-p workspace connection "c3"))
        (should (equal '("c1") (niwa-catchup-test--received adapter)))
        (should task)
        (should (= 3 (length (funcall events))))
        (dolist (event (funcall events))
          (should (equal task (plist-get event :recipient)))
          ;; An open turn keeps follow-ups unclaimed.
          (should (eq (if (equal "c1" (plist-get event :event-id)) 'claimed 'deliver)
                      (plist-get event :phase))))
        (should (= 1 (length niwa-coordination-test--payloads)))
        (should (= 3 (length (niwa-workspace-outbox-notices workspace))))))))

(niwa-deftest niwa-session-follow/tramp-follower-follows-without-authority (:quiet t)
  (niwa-catchup-test--follow nil))

;;; Killed and restarted Emacs on one store

(defconst niwa-catchup-test--file (or load-file-name buffer-file-name))

(defmacro niwa-catchup-test--in-store (&rest body)
  "Run BODY in the coordination fixture rooted at $NIWA_HOSTED_CATCHUP_STORE.
Only the fixture's first temporary root is redirected, so a second process
meets the first one's state."
  (declare (indent 0))
  `(let ((first t) (orig (symbol-function 'make-temp-file)))
     (cl-letf (((symbol-function 'make-temp-file)
                (lambda (&rest args)
                  (if first (progn (setq first nil) (getenv "NIWA_HOSTED_CATCHUP_STORE"))
                    (apply orig args)))))
       (niwa-catchup-test--with-workspace ,@body))))

(defun niwa-catchup-test--event-ids (request)
  "Return the event ids ACP's hook selected into REQUEST."
  (mapcar (lambda (r) (plist-get (plist-get r :meta) :event-id))
          (plist-get (plist-get (niwa-engine-info request) :niwa-claude-context-pending)
                     :messages)))

(defun niwa-catchup-test--claim (workspace connection id)
  "Run ACP's turn-start context preparation once ID is ready in WORKSPACE.
Return the event IDs claimed from CONNECTION's task mailbox."
  (let* ((session (niwa-workspace-inbox--resolve-session
                   workspace (niwa-workspace-inbox-route workspace connection
                                                         niwa-catchup-test--thread)))
         (buffer (niwa-session-root-buffer session))
         (event (niwa-workspace-inbox-find-receipt workspace connection id))
         (mail-id (niwa-workspace-inbox--mail-id connection id (plist-get event :epoch))))
    (niwa-test--await 10 "Published mail did not reach the live ACP mailbox"
      (niwa-agent-control-session-mail-record session mail-id))
    (with-current-buffer buffer
      (let ((request (niwa-request-begin session)))
        (setf (niwa-engine-info request) (list :buffer buffer))
        (niwa-claude-code-context-prepare request 'start)
        (niwa-catchup-test--event-ids request)))))

(defun niwa-catchup-test--review-reply (workspace connection task adapter)
  "Stage TASK's reply to CONNECTION's c2 in WORKSPACE.
Record it via ADAPTER only after review."
  (let ((text "Confirmed after restart.\n\n  Build ✓\n")
        (session (niwa-workspace-inbox--resolve-session workspace task)))
    (with-current-buffer (niwa-session-root-buffer session)
      (niwa-tool-outbox--handle #'ignore (list :operation "reply" :connection connection :event_ref "c2" :text text)))
    (let* ((draft (car (niwa-workspace-outbox-sends workspace)))
           (id (plist-get draft :id)))
      (should (eq 'draft-only (plist-get draft :status)))
      (niwa-workspace-outbox-review workspace id)
      (with-current-buffer "*niwa reply review*"
        (should (search-forward text nil t))
        (forward-button 1)
        (should-not (niwa-recording-test--posts adapter))
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
          (push-button (point))))
      (niwa-test--await 5 "The reviewed reply did not settle"
        (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace id) :status)))
      (let ((recorded (niwa-recording-test--posts adapter)))
        (should (= 1 (length recorded)))
        (should (equal text (plist-get (car recorded) :text)))
        (should (equal id (plist-get (car recorded) :send_id)))
        (should (equal task (plist-get draft :session-id)))
        (should (equal "c2" (plist-get (car recorded) :in_reply_to)))))))

(defun niwa-catchup-test--child (engine phase)
  "Body of one child Emacs.  ENGINE is `gptel' or `acp'; PHASE 1 or 2.
Skip unless the parent test provided a store."
  (unless (getenv "NIWA_HOSTED_CATCHUP_STORE") (ert-skip "child of the restart fixture"))
  (let ((source (getenv "NIWA_HOSTED_CATCHUP_SOURCE"))
        (out (getenv "NIWA_HOSTED_CATCHUP_OUT"))
        (connection "recording-01"))
    (setq niwa-test--write-roots (append (list source out (getenv "NIWA_HOSTED_CATCHUP_STORE"))
                                         niwa-test--write-roots))
    (niwa-catchup-test--in-store
      ;; ACP prepares its own request, so only the automatic gptel wake is held.
      (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event)
                 (if (eq engine 'acp) #'ignore
                   (symbol-function 'niwa-pending-inputs-offer-root-event))))
        (when (= phase 1) (niwa-catchup-test--settings workspace connection))
        (let ((adapter (niwa-recording-test--start workspace connection)))
          (niwa-catchup-test--poll workspace connection source adapter)
          (if (= phase 1)
              (progn
                (if (eq engine 'acp)
                    (progn
                      (niwa-test--await 10 "c1 was not published"
                        (niwa-catchup-test--published-p workspace connection "c1"))
                      (should (equal '("c1") (niwa-catchup-test--claim workspace connection "c1"))))
                  (niwa-test--await 10 "turn never started"
                    (= 1 (niwa-catchup-test--turns "CATCHUP-ONE"))))
                (niwa-test--await 10 "c1 never acknowledged"
                  (equal '("c1") (niwa-catchup-test--received adapter)))
                (niwa--write-private-data-file
                 (file-name-concat out "ready")
                 (niwa-workspace-inbox-route workspace connection niwa-catchup-test--thread))
                (while t (sleep-for 1)))
            (when (eq engine 'gptel)
              (niwa-test--await 10
                  (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "c2"))
                         (task (plist-get receipt :recipient))
                         (buffer (and task (niwa-session-control-transfer-root-buffer-for-id task)))
                         (session (and buffer (buffer-local-value 'niwa--session buffer))))
                    (format "Follow-up turn count %s; receipt %S; published %S; wake %S; gate %S"
                            (niwa-catchup-test--turns "CATCHUP-TWO") receipt
                            (niwa-catchup-test--published-p workspace connection "c2")
                            (and session (niwa-agent-control-wake-pending-p session))
                            (and buffer (buffer-local-value 'niwa-pending-inputs--wake-refusal buffer))))
                (= 1 (niwa-catchup-test--turns "CATCHUP-TWO")))
              (niwa-catchup-test--review-reply
               workspace connection (niwa--read-data-file (file-name-concat out "ready")) adapter))
            (with-temp-file (file-name-concat out "result.eld")
              (let ((claimed (when (eq engine 'acp)
                               (niwa-test--await 10 "c2 was not published"
                                 (niwa-catchup-test--published-p workspace connection "c2"))
                               (niwa-catchup-test--claim workspace connection "c2"))))
                (niwa-test--await 10 "Restarted adapter did not acknowledge both events"
                  (equal '("c1" "c2") (niwa-catchup-test--received adapter)))
                (prin1 (list
                        :events (plist-get (niwa-workspace-inbox-thread-record
                                            workspace connection niwa-catchup-test--thread) :events)
                        :turns-one (niwa-catchup-test--turns "CATCHUP-ONE")
                        :turns-two (niwa-catchup-test--turns "CATCHUP-TWO")
                        :claimed claimed :notices (length (niwa-workspace-outbox-notices workspace)))
                       (current-buffer))))))))))

(niwa-deftest niwa-hosted-restart-child/gptel-phase-1 (:quiet t)
  (niwa-catchup-test--child 'gptel 1))

(niwa-deftest niwa-hosted-restart-child/gptel-phase-2 (:quiet t)
  (niwa-catchup-test--child 'gptel 2))

(niwa-deftest niwa-hosted-restart-child/acp-phase-1 (:quiet t)
  (niwa-catchup-test--child 'acp 1))

(niwa-deftest niwa-hosted-restart-child/acp-phase-2 (:quiet t)
  (niwa-catchup-test--child 'acp 2))

(defun niwa-catchup-test--admitting-child (phase)
  "Exercise PHASE of the connector host killed before derived task launch."
  (unless (getenv "NIWA_HOSTED_CATCHUP_STORE") (ert-skip "child of the restart fixture"))
  (let* ((source (getenv "NIWA_HOSTED_CATCHUP_SOURCE"))
         (ready (file-name-concat (getenv "NIWA_HOSTED_CATCHUP_OUT") "ready"))
         (niwa-test--write-roots (append (list source (file-name-directory ready)
                                              (getenv "NIWA_HOSTED_CATCHUP_STORE")) niwa-test--write-roots))
         (connection "recording-01"))
    (niwa-catchup-test--in-store
      (when (= phase 1) (niwa-catchup-test--settings workspace connection))
      (let ((adapter (niwa-recording-test--start workspace connection)))
        (if (= phase 1)
            (cl-letf (((symbol-function 'niwa-coordination-launch-task)
                       (lambda (&rest _)
                         (let* ((event (niwa-workspace-inbox-find-receipt workspace connection "c1"))
                                (id (plist-get event :recipient)))
                           (should (eq 'deliver (plist-get event :phase)))
                           (should (stringp id))
                           (should (equal id (niwa-workspace-inbox-route workspace connection niwa-catchup-test--thread)))
                           (should-not (plist-get (niwa-coordination--read workspace) :tasks))
                           (niwa--write-private-data-file ready id)
                           (while t (sleep-for 1))))))
              (niwa-catchup-test--poll workspace connection source adapter))
          (let ((id (niwa--read-data-file ready)))
            (niwa-catchup-test--poll workspace connection source adapter)
            (niwa-test--await 10 "Recovered event was not acknowledged"
              (equal '("c1") (niwa-catchup-test--received adapter)))
            (should (equal (list id) (plist-get (niwa-coordination--read workspace) :tasks)))
            (should (equal id (niwa-workspace-inbox-route workspace connection niwa-catchup-test--thread)))))))))

(niwa-deftest niwa-hosted-restart-child/admitting-phase-1 (:quiet t)
  (niwa-catchup-test--admitting-child 1))

(niwa-deftest niwa-hosted-restart-child/admitting-phase-2 (:quiet t)
  (niwa-catchup-test--admitting-child 2))

(defun niwa-catchup-test--run-child (engine phase env &optional until-file)
  "Run child Emacs ENGINE/PHASE with ENV; with UNTIL-FILE, SIGKILL it once seen.
Return the exit status or signal name."
  (with-temp-buffer
    (let* ((process-environment (append env process-environment))
           (process (make-process
                     :name "restart-child" :buffer (current-buffer) :noquery t
                     :connection-type 'pipe :sentinel #'ignore
                     :command
                     (list (expand-file-name invocation-name invocation-directory)
                           "--batch" "-Q" "--eval"
                           (format "(setq load-path '%S native-comp-jit-compilation nil)" load-path)
                           "-l" niwa-catchup-test--file "--eval"
                           (format "(ert-run-tests-batch-and-exit %S)"
                                   (format "^niwa-hosted-restart-child/%s-phase-%d/" engine phase))))))
      (unwind-protect
          (with-timeout (120 (ert-fail (format "child %s/%d timed out: %s" engine phase (buffer-string))))
            (when until-file
              (while (and (process-live-p process) (not (file-exists-p until-file)))
                (accept-process-output process 0.05))
              (unless (file-exists-p until-file)
                (accept-process-output process 0)
                (ert-fail (format "Child %s/%d exited before readiness (status %s):\n%s"
                                  engine phase (process-exit-status process) (buffer-string))))
              (signal-process process 'KILL))
            (while (process-live-p process) (accept-process-output process 0.05)))
        (when (process-live-p process) (delete-process process)))
      (accept-process-output process 0)
      (prog1 (process-status process)
        (unless (or until-file (= 0 (process-exit-status process)))
          (ert-fail (format "Child %s/%d failed (status %s):\n%s"
                            engine phase (process-exit-status process) (buffer-string))))
        (when until-file (should (= 9 (process-exit-status process))))))))

(niwa-deftest niwa-workspace-inbox-replay/recovers-task-id-after-host-kill (:quiet t)
  (let* ((root (make-temp-file "niwa-restart-admitting-" t))
         (store (file-name-concat root "store"))
         (source (file-name-concat root "source"))
         (env (list (concat "NIWA_HOSTED_CATCHUP_STORE=" store)
                    (concat "NIWA_HOSTED_CATCHUP_SOURCE=" source)
                    (concat "NIWA_HOSTED_CATCHUP_OUT=" root)))
         (niwa-test--write-roots (cons root niwa-test--write-roots)))
    (unwind-protect
        (progn
          (make-directory source)
          (make-directory store)
          (niwa-catchup-test--drop source "c1" "alice" "Retry this event")
          (should (eq 'signal (niwa-catchup-test--run-child 'admitting 1 env (file-name-concat root "ready"))))
          (should (eq 'exit (niwa-catchup-test--run-child 'admitting 2 env))))
      (delete-directory root t))))

(defun niwa-catchup-test--restart (engine)
  "Kill an ENGINE host after it took c1; restart it on its store with c2 delivered."
  (let* ((source (make-temp-file "niwa-hosted-restart-source-" t))
         (store (make-temp-file "niwa-hosted-restart-store-" t))
         (out (make-temp-file "niwa-hosted-restart-out-" t))
         (env (list (concat "NIWA_HOSTED_CATCHUP_STORE=" store)
                    (concat "NIWA_HOSTED_CATCHUP_SOURCE=" source)
                    (concat "NIWA_HOSTED_CATCHUP_OUT=" out)))
         (niwa-test--write-roots (append (list source store out) niwa-test--write-roots)))
    (unwind-protect
        (progn
          (niwa-catchup-test--drop source "c1" "alice" "CATCHUP-ONE")
          (should (eq 'signal (niwa-catchup-test--run-child engine 1 env (file-name-concat out "ready"))))
          ;; The source retains c1 for replay; c2 arrives while Emacs is down.
          (niwa-catchup-test--drop source "c2" "bob" "CATCHUP-TWO")
          (should (eq 'exit (niwa-catchup-test--run-child engine 2 env)))
          (let* ((result (niwa--read-data-file (file-name-concat out "result.eld")))
                 (events (plist-get result :events))
                 (task (niwa--read-data-file (file-name-concat out "ready"))))
            (should (equal '("c1" "c2") (mapcar (lambda (e) (plist-get e :event-id)) events)))
            ;; One task for both, and c1 stays consumed.
            (should task)
            (should (equal (list task task) (mapcar (lambda (e) (plist-get e :recipient)) events)))
            (should (or (eq 'claimed (plist-get (car events) :phase))
                        (eq 'interrupted (plist-get (car events) :outcome))))
            (should (= 2 (plist-get result :notices)))
            (pcase engine
              ('gptel (should (= 0 (plist-get result :turns-one)))
                      (should (= 1 (plist-get result :turns-two))))
              ('acp (should (equal '("c2") (plist-get result :claimed)))))))
      (dolist (d (list source store out)) (delete-directory d t)))))

(niwa-deftest niwa-hosted-restart/killed-emacs-gptel-catches-up-once (:quiet t)
  (niwa-catchup-test--restart 'gptel))

(niwa-deftest niwa-hosted-restart/killed-emacs-acp-catches-up-once (:quiet t)
  (niwa-catchup-test--restart 'acp))

(provide 'test-niwa-hosted-catchup)
;;; test-niwa-hosted-catchup.el ends here
