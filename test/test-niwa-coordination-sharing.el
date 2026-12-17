;;; test-niwa-coordination-sharing.el --- Sharing the workspace chat -*- lexical-binding: t -*-

;;; Commentary:
;; A full link contributes to the workspace chat as a collaborator; a view link
;; only watches.  The host's real prompt handler queues the guest's text, so the
;; provenance under test is the one the transcript persists.

;;; Code:

(require 'niwa-coordination)
(require 'niwa-tool-delegate)
(require 'niwa-collaboration)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-share)
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-transport)
(require 'niwa-goal)
(require 'niwa-tool-permission)
(require 'niwa-agents)
(require 'niwa-chat)


(require 'niwa-pending-inputs)
(require 'niwa-readiness)
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))

(defvar niwa-coordination-sharing-test--room-seq 0)

(defun niwa-coordination-sharing-test--share (chat &optional room-id)
  "Register a live room for CHAT with a view, a full and an owner guest.
ROOM-ID defaults to \"room-A\"."
  (let* ((guests (make-hash-table :test #'eql))
         (session (buffer-local-value 'niwa--session chat))
         (room (list :room-id (or room-id "room-A") :data-buffer chat
                     :session session :session-label (niwa-collaboration--session-label session chat)
                     :transport 'transport
                     :ui-requests (make-hash-table :test #'eql))))
    (puthash 1 (list :name "Viewer" :ready t :guest-id "g-view") guests)
    (puthash 2 (list :name "Writer" :writable t :ready t :guest-id "g-full") guests)
    (puthash 3 (list :name "Owner" :writable t :owner t :ready t :guest-id "g-owner")
          guests)
    (setq room (plist-put room :guests guests))
    (puthash chat room niwa-collaboration--rooms)
    room))

(defmacro niwa-coordination-sharing-test--with-room (&rest body)
  "Run BODY with `chat', `room' and the host's guest-frame sender stubbed."
  (declare (indent 0) (debug t))
  `(niwa-coordination-test--with-workspace
     (let* ((chat (niwa-coordination-chat workspace))
            (room (niwa-coordination-sharing-test--share chat)))
       (unwind-protect
           (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                      (lambda (&rest _) t)))
             ,@body)
         (remhash chat niwa-collaboration--rooms)))))

(defun niwa-coordination-sharing-test--turn-attribution (chat)
  "Return the attribution of CHAT's running turn."
  (buffer-local-value 'niwa-view--turn-guest-attribution chat))

(defmacro niwa-coordination-sharing-test--await-query (failure condition)
  "Await CONDITION or report FAILURE, expecting one deferred prompt send."
  (declare (indent 1))
  `(let (progress)
     (niwa-test--with-captured-messages progress
       (niwa-test--await 8 ,failure ,condition))
     (should (equal progress "Querying co-test...\n"))))

(niwa-deftest niwa-coordination-sharing/a-full-guest-prompt-keeps-role-and-room ()
  (niwa-coordination-sharing-test--with-room
    (niwa-collaboration--handle-prompt
     room 2 (list :t "prompt" :text "Test this revision and report back."))
    (niwa-coordination-sharing-test--await-query "The guest's turn never started" (= 1 (length payloads)))
    (let ((attribution (niwa-coordination-sharing-test--turn-attribution chat)))
      (should (eq 'guest-prompt (plist-get attribution :type)))
      (should (equal "Writer" (plist-get attribution :name)))
      (should (eq 'full (plist-get attribution :role)))
      (should (equal "room-A" (plist-get attribution :room))))))


(defun niwa-coordination-sharing-test--tool (chat args)
  "Run the Delegate handler in CHAT with ARGS; return its parsed result."
  (let (result)
    (with-current-buffer chat
      (niwa-tool-delegate--handle (lambda (v) (setq result v)) args))
    (json-parse-string (plist-get result :result) :object-type 'plist)))

(defun niwa-coordination-sharing-test--guest-turn (room chat &optional _count)
  "Queue a full guest's request through ROOM and wait for its turn in CHAT."
  (niwa-collaboration--handle-prompt
   room 2 (list :t "prompt" :text "Test this revision and report back."))
  (niwa-coordination-sharing-test--await-query "The guest's turn never started"
    (cl-some (lambda (p) (string-match-p "Test this revision and report back"
                                         p))
             niwa-coordination-test--payloads))
  (niwa-test--await 5 "The guest's turn never became current"
    (eq 'guest-prompt
        (plist-get (buffer-local-value 'niwa-view--turn-guest-attribution chat)
                   :type)))
  chat)

(defun niwa-coordination-sharing-test--hello (room peer name token)
  "Admit PEER as NAME to ROOM through the real bearer matcher with TOKEN.
TOKEN is the room's write token; return the guest it admits."
  (niwa-collaboration--admit-hello
   room peer (list :t "hello" :proto niwa-collaboration--protocol-version
                   :name name :guestId (format "g-%s" peer)
                   :writeToken (niwa-collaboration--base64url token))))

(defun niwa-coordination-sharing-test--settle (task report &optional chat)
  "Settle TASK with REPORT.  With CHAT, end its guest turn and drain the wake."
  (let* ((session (buffer-local-value 'niwa--session task))
         (workspace (niwa-session-workspace session))
         (id (plist-get (niwa-coordination-report session report) :id)))
    (niwa-coordination-test--finish-turn task)
    (niwa-test--await 5 "The task or its report did not settle"
      (and (not (buffer-local-value 'niwa--current-request task))
           (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))))
  (when chat
    (niwa-coordination-test--finish-turn chat)
    (niwa-test--await 5 "The report never woke the chat"
      (string-search report (car niwa-coordination-test--payloads)))
    (niwa-coordination-test--finish-turn chat)
    (niwa-test--await 5 "The report turn did not settle"
      (not (buffer-local-value 'niwa--current-request chat)))
    (dolist (buffer (list chat task))
      (let ((session (buffer-local-value 'niwa--session buffer)))
        (should-not (niwa-session-pending-follow-ups session))
        (should-not (niwa-agent-control-context-mailbox session))))))

(niwa-deftest niwa-coordination-sharing/a-collaborator-queues-disconnects-and-launches-with-persisted-origin ()
  (niwa-coordination-sharing-test--with-room
    (let ((token (make-string 16 ?w))
          (session (buffer-local-value 'niwa--session chat)))
      (setq room (plist-put room :write-token token))
      ;; The owner's turn is running: the transport holds its answer back.
      (niwa-collaboration--handle-prompt room 3 (list :t "prompt" :text "Owner is busy."))
      (niwa-coordination-sharing-test--await-query "The owner's turn never started" (= 1 (length payloads)))
      (should (string-search "Owner is busy." (car payloads)))
      ;; A full-link holder admitted by the real matcher queues behind it ...
      (let ((guest (niwa-coordination-sharing-test--hello room 7 "Reviewer" token)))
        (should (plist-get guest :writable))
        (should-not (plist-get guest :owner)))
      (niwa-collaboration--handle-prompt
       room 7 (list :t "prompt" :text "Test this revision and report back."))
      (niwa-test--await 5 "The prompt was never queued"
        (niwa-session-pending-follow-ups session))
      (should (= 1 (length payloads)))
      ;; ... and disconnects through the relay's peer-left event.
      (niwa-collaboration--on-control chat 'peer-left 7)
      (should-not (gethash 7 (plist-get room :guests)))
      ;; The owner's turn settles; the queued prompt then runs as the collaborator.
      (niwa-coordination-test--finish-turn chat)
      (niwa-coordination-sharing-test--await-query "The queued prompt never ran"
        (= 2 (length payloads)))
      (should (string-search "Test this revision and report back." (car payloads)))
      (niwa-test--await 5 "The queued turn never became current"
        (eq 'guest-prompt
            (plist-get (niwa-coordination-sharing-test--turn-attribution chat) :type)))
      (should (eq 'collaborator (niwa-coordination-turn-kind session)))
      (let* ((started (niwa-coordination-sharing-test--tool
                       chat '(:action "start" :assignment "Test revision abc123."
                              :model "co-test:co-other")))
             (task (niwa-coordination--live-buffer (plist-get started :task_session)))
             (request (niwa-coordination--get workspace (plist-get started :request_id))))
        (niwa-test--await 5 "The collaborator's task never started" (= 3 (length payloads)))
        (should (string-search "Test revision abc123." (car payloads)))
        (should (string-search ":model \"co-other\"" (car payloads)))
        (should (eq 'collaborator (plist-get (plist-get request :origin) :kind)))
        (should (equal "Reviewer" (plist-get (plist-get request :origin) :name)))
        (should (equal "room-A" (plist-get (plist-get request :origin) :room)))
        (should (equal "co-test:co-other" (plist-get started :provider)))
        (niwa-coordination-sharing-test--settle task "Checked revision abc123." chat)
        ;; Read the same record from disk after the report was delivered.
        (should (equal (plist-get request :origin)
                       (plist-get (niwa-coordination--get workspace (plist-get started :request_id))
                                  :origin)))))))

(niwa-deftest niwa-coordination-sharing/a-collaborator-can-follow-up-only-after-report-delivery ()
  (niwa-coordination-sharing-test--with-room
    (let* ((session (buffer-local-value 'niwa--session chat))
           (earlier (niwa-coordination-test--delegate session "Owner's task."))
           (task-id (plist-get earlier :recipient-id))
           (task (niwa-coordination--live-buffer task-id)))
      (niwa-test--await 5 "The owner's task never started" (= 1 (length payloads)))
      (should (string-search "Owner's task." (car payloads)))
      (niwa-coordination-sharing-test--guest-turn room chat)
      (should (eq 'collaborator (niwa-coordination-turn-kind session)))
      (let* ((args `(:action "start" :assignment "Check revision def456." :task_session ,task-id))
             (err (should-error (niwa-coordination-sharing-test--tool chat args) :type 'user-error)))
        (should (equal (format "Task %s still has an outstanding request" task-id)
                       (error-message-string err)))
        (should (= 1 (length (niwa-coordination-requests workspace))))
        ;; Keep the same guest turn: only the outstanding request changes.
        (niwa-coordination-sharing-test--settle task "Owner's task done.")
        (should (= 2 (length payloads)))
        (let* ((started (niwa-coordination-sharing-test--tool chat args))
               (request (niwa-coordination--get workspace (plist-get started :request_id))))
          (should (equal task-id (plist-get started :task_session)))
          (should-not (equal (plist-get earlier :id) (plist-get started :request_id)))
          (should (eq 'collaborator (plist-get (plist-get request :origin) :kind))))
        (niwa-test--await 5 "The follow-up never reached the worker"
          (= 3 (length payloads)))
        (should (string-search "Check revision def456." (car payloads)))
        (niwa-coordination-sharing-test--settle task "Checked revision def456." chat)
        (should (string-search "Owner's task done." (car payloads)))))))

(niwa-deftest niwa-coordination-sharing/a-view-guest-cannot-prompt-and-the-owner-link-is-owner ()
  (niwa-coordination-sharing-test--with-room
    (niwa-collaboration--handle-prompt room 1 (list :t "prompt" :text "Please launch."))
    (sleep-for 0.5)
    (should (= 0 (length payloads)))
    ;; An owner-link prompt is owner provenance, authenticated by its tier.
    (niwa-collaboration--handle-prompt room 3 (list :t "prompt" :text "Run the tests."))
    (niwa-coordination-sharing-test--await-query "The owner's turn never started" (= 1 (length payloads)))
    (let ((session (buffer-local-value 'niwa--session chat)))
      (should (eq 'owner (niwa-coordination-turn-kind session)))
      (should-not (niwa-coordination-delegate-denial session)))))

(niwa-deftest niwa-coordination-sharing/queued-worker-input-uses-the-original-room (:quiet t)
  (dolist (disconnect '(nil t))
    (niwa-coordination-sharing-test--with-room
      (let* ((request (niwa-coordination-test--delegate
                       (buffer-local-value 'niwa--session chat) "Start existing work."))
             (worker (niwa-coordination--live-buffer (plist-get request :recipient-id)))
             (session (buffer-local-value 'niwa--session worker))
             (worker-room (niwa-coordination-sharing-test--share worker "worker-A")))
        (unwind-protect
            (progn
              (niwa-test--await 5 "Worker's first request did not start" (= 1 (length payloads)))
              (let ((running (buffer-local-value 'niwa--current-request worker)))
                (niwa-collaboration--handle-prompt
                 worker-room 2 '(:t "prompt" :text "Queued worker follow-up."))
                (let* ((entry (car (niwa-session-pending-follow-ups session)))
                       (writer (gethash 2 (plist-get worker-room :guests))))
                  (save-window-excursion
                    (let ((cockpit (with-current-buffer (buffer-local-value 'niwa--view-buffer worker)
                                     (niwa-pending-inputs-open))))
                      (unwind-protect
                          (with-current-buffer cockpit
                            (niwa-cockpit-goto-id (plist-get entry :id))
                            (let ((err (should-error (niwa-pending-inputs-make-steering) :type 'user-error)))
                              (should (string-search "Room input must be delivered" (error-message-string err)))))
                        (kill-buffer cockpit))))
                  (should (plist-get (niwa-collaboration--guest-queue-state worker-room writer) :own))
                  (should-not (plist-get (niwa-collaboration--guest-queue-state
                                          worker-room (plist-put (copy-sequence writer) :writable nil))
                                         :own))
                  (if disconnect
                      (niwa-collaboration--on-state worker 'down)
                    (should (niwa-collaboration-stop-session worker))
                    (let ((replacement (niwa-coordination-sharing-test--share worker "worker-B")))
                      (should-not (plist-get (niwa-collaboration--guest-queue-state replacement writer) :own))
                      (niwa-collaboration--handle-retract replacement 2 (list :id (plist-get entry :id)))
                      (should (memq entry (niwa-session-pending-follow-ups session))))))
                (should (eq running (buffer-local-value 'niwa--current-request worker)))
                (when (not disconnect)
                  (niwa-agent-control-enqueue-session-mail
                   session '(:type REPORT :id "owner-report" :sender "/other-root"
                                   :recipient "/root" :payload "Independent owner report.") #'ignore)
                  (niwa-test--await 5 "Report did not become available"
                    (niwa-agent-control-wake-pending-p session)))
                (let* ((fsm (niwa-request-fsm running))
                       (info (gptel-fsm-info fsm)))
                  (funcall (plist-get info :callback) "First turn done." info)
                  (dotimes (_ 4)
                    (unless (memq (gptel-fsm-state fsm) '(DONE ABRT ERRS))
                      (gptel--fsm-transition fsm))))
                (niwa-test--await 5 "The first worker request did not settle"
                  (not (eq running (buffer-local-value 'niwa--current-request worker)))))
              (niwa-test--await 5
                  (if disconnect "The disconnected guest's follow-up was not delivered"
                    "The owner report did not wake the worker with a held follow-up")
                (= 2 (length payloads)))
              (if disconnect
                  (progn
                    (should (string-search "Queued worker follow-up." (car payloads)))
                    (should-not (niwa-session-pending-follow-ups session)))
                (should (string-search "Independent owner report." (car payloads)))
                (should-not (string-search "Queued worker follow-up." (car payloads)))
                (should (= 1 (length (niwa-session-pending-follow-ups session))))))
          (remhash worker niwa-collaboration--rooms))))))

(niwa-deftest niwa-coordination-sharing/rechecks-the-room-after-follow-up-readiness (:quiet t)
  (niwa-coordination-sharing-test--with-room
    (let ((session (buffer-local-value 'niwa--session chat))
          reached)
      (cl-letf (((symbol-function 'niwa-readiness-assert)
                 (lambda (&rest _)
                   (niwa-collaboration-stop-session chat)
                   (setq reached t))))
        (niwa-collaboration--handle-prompt room 2 '(:t "prompt" :text "Do not forward this."))
        (niwa-test--await 5 "Queued input never finished its admission attempt"
          (and reached
               (not (plist-get (car (niwa-session-pending-follow-ups session)) :delivering))))
        (should-not payloads)
        (should (= 1 (length (niwa-session-pending-follow-ups session))))
        (with-current-buffer chat
          (should-not (string-search "Do not forward this." (buffer-string))))))))

(niwa-deftest niwa-coordination-sharing/a-collaborators-report-wakes-the-chat ()
  (niwa-coordination-sharing-test--with-room
    (let ((session (buffer-local-value 'niwa--session chat)))
      (niwa-coordination-sharing-test--guest-turn room chat 1)
      (let* ((started (niwa-coordination-sharing-test--tool
                       chat '(:action "start" :assignment "Test it.")))
             (task (niwa-coordination--live-buffer (plist-get started :task_session))))
        (niwa-test--await 5 "The task never received its request"
          (eq 'awaiting (plist-get (niwa-coordination--get
                                    workspace (plist-get started :request_id))
                                   :status)))
        (niwa-abort chat)
        (niwa-test--await 5 "The guest's turn never ended"
          (not (buffer-local-value 'niwa--current-request chat)))
        (niwa-coordination-report (buffer-local-value 'niwa--session task) "Passed.")
        (niwa-test--await 8 "The report never woke the chat"
          (cl-some (lambda (p) (string-match-p "Passed\\." p)) payloads))
        (should (eq 'continuation (niwa-coordination-turn-kind session)))))))

(niwa-deftest niwa-coordination-sharing/only-the-workspace-chat-carries-the-forwarding-warning ()
  (niwa-coordination-sharing-test--with-room
    (let* ((other (niwa--chat-buffer "Ordinary" t workspace
                                     (niwa-workspace-root workspace)))
           (warning (niwa-coordination-share-warning chat)))
      (should (string-match-p "as a collaborator" warning))
      (should (string-match-p "Forwarding a link" warning))
      (should-not (string-match-p "in your name" warning))
      (should (equal warning (niwa-coordination-share-warning
                              (buffer-local-value 'niwa--session chat))))
      (should-not (niwa-coordination-share-warning other))
      (dolist (which '(view full))
        (should (string-match-p "as a collaborator"
                                (niwa-collaboration--share-content room which)))))))

(niwa-deftest niwa-coordination-sharing/a-chat-link-cannot-open-a-worker ()
  (niwa-coordination-sharing-test--with-room
    (let* ((session (buffer-local-value 'niwa--session chat))
           (earlier (niwa-coordination-test--delegate session "Owner's task."))
           (task-id (plist-get earlier :recipient-id))
           (lobby (list :transport 'transport :guests (plist-get room :guests)
                        :workspace workspace))
           sent started)
      (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                 (lambda (_transport peer frame) (push (cons peer frame) sent) t))
                ((symbol-function 'niwa-collaboration--start)
                 (lambda (&rest args) (setq started args) room)))
        ;; A full guest guessing the task's or the chat's id gets nothing.
        (dolist (id (list task-id (niwa-session-session-id session)))
          (setq sent nil)
          (niwa-collaboration-lobby--handle-open lobby 2 (list :reqId 5 :id id))
          (should (equal "Session could not be opened"
                         (plist-get (cdar sent) :message)))
          (should-not started))
        ;; An open frame sent inside the chat's own room is no navigation.
        (setq sent nil)
        (niwa-collaboration--dispatch-frame
         room 2 (list :t "open-session" :reqId 6 :id task-id))
        (should-not started)
        (should-not (plist-get (cdar sent) :link))))))

(niwa-deftest niwa-coordination-sharing/a-full-guest-answers-no-card-in-the-reserved-chat ()
  (niwa-coordination-sharing-test--with-room
    ;; A producer that names no audience, like the real permission, plan and patch
    ;; cards: the room's policy, not the producer, keeps it the owner's.
    (let* ((settled nil) sent
           (overlay (with-current-buffer chat
                      (let ((o (make-overlay (point-min) (point-min))))
                        (overlay-put o 'niwa--remote
                                     (list :body "Allow bash?"
                                           :options (list (cons (lambda () (setq settled 'approved))
                                                                "Allow"))))
                        o))))
      (puthash 41 overlay (plist-get room :ui-requests))
      (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                 (lambda (_transport peer frame) (push (cons peer frame) sent) t))
                ((symbol-function 'niwa-collaboration--send-guarded)
                 (lambda (_room peer frame) (push (cons peer frame) sent) t)))
        (niwa-collaboration--send-ui-requests room 2)
        (should-not (cl-some (lambda (e) (equal "ui-request" (plist-get (cdr e) :t))) sent))
        (niwa-collaboration--handle-ui-response room 2 (list :reqId 41 :option 0))
        (should-not settled)
        (niwa-collaboration--send-ui-requests room 3)
        (should (cl-some (lambda (e) (equal "ui-request" (plist-get (cdr e) :t))) sent))
        (let (notice)
          (niwa-test--with-captured-messages notice
            (niwa-collaboration--handle-ui-response room 3 (list :reqId 41 :option 0)))
          (should (equal notice "niwa: interaction answered by guest Owner\n")))
        (should (eq 'approved settled))))))

(niwa-deftest niwa-coordination-sharing/stopping-the-share-revokes-through-the-real-handler ()
  (niwa-coordination-sharing-test--with-room
    (niwa-coordination-sharing-test--guest-turn room chat 1)
    (should-not (niwa-coordination-delegate-denial
                 (buffer-local-value 'niwa--session chat)))
    (let ((id (niwa-session-session-id (buffer-local-value 'niwa--session chat))) stopped)
      (niwa-test--with-captured-messages stopped
        (should (niwa-collaboration-stop-session chat)))
      (should (equal stopped (format "niwa: collaboration stopped for %s\n" id))))
    (should-not (niwa-collaboration--room-for-buffer chat))))

(niwa-deftest niwa-coordination-sharing/a-view-guest-receives-the-earlier-chat-through-the-snapshot ()
  (niwa-coordination-sharing-test--with-room
    (push "Earlier answer." niwa-coordination-test--answers)
    (niwa-collaboration--handle-prompt room 3 (list :t "prompt" :text "Earlier question."))
    (niwa-coordination-sharing-test--await-query "The earlier turn never settled"
      (and (cl-some (lambda (p) (string-match-p "Earlier question" p)) payloads)
           (not (buffer-local-value 'niwa--current-request chat))))
    (niwa-test--await 8 "The earlier answer was never published"
      (cl-some (lambda (record)
                 (equal (plist-get record :text) "Earlier answer."))
               (plist-get room :records)))
    (setq room (plist-put room :write-token (make-string 16 ?w)))
    (let ((guest (niwa-collaboration--admit-hello
                  room 8 (list :t "hello" :proto niwa-collaboration--protocol-version
                               :name "Watcher" :guestId "g-watch"))))
      (should-not (plist-get guest :writable)))
    (let (frames)
      (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                 (lambda (_transport peer frame) (push (cons peer frame) frames) t)))
        (niwa-collaboration--send-snapshot room 8))
      (let ((text (format "%S" frames)))
        (should (string-match-p "Earlier question" text))
        (should (string-match-p "Earlier answer" text))))
    ;; Only the transcript is projected; a view peer's prompt starts nothing.
    (let ((before (length payloads)))
      (niwa-collaboration--handle-prompt room 8 (list :t "prompt" :text "Steer."))
      (sleep-for 0.3)
      (should (= before (length payloads))))))

(provide 'test-niwa-coordination-sharing)
;;; test-niwa-coordination-sharing.el ends here
