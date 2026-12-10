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
(require 'niwa-permissions)
(require 'niwa-permission-mode)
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
  (let ((guests (make-hash-table :test #'eql))
        (room (list :room-id (or room-id "room-A") :data-buffer chat
                    :session (buffer-local-value 'niwa--session chat)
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

(niwa-deftest niwa-coordination-sharing/a-full-guest-prompt-keeps-role-and-room ()
  (niwa-coordination-sharing-test--with-room
    (niwa-collaboration--handle-prompt
     room 2 (list :t "prompt" :text "Test this revision and report back."))
    (niwa-test--await 8 "The guest's turn never started" (= 1 (length payloads)))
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
  (niwa-test--await 8 "The guest's turn never started"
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

(niwa-deftest niwa-coordination-sharing/a-collaborator-queues-disconnects-and-launches-with-persisted-origin ()
  (niwa-coordination-sharing-test--with-room
    (let* ((token (make-string 16 ?w))
           (session (buffer-local-value 'niwa--session chat))
           (transport (symbol-function 'niwa-coordination-test--transport))
           held)
      (setq room (plist-put room :write-token token))
      ;; The owner's turn is running: the transport holds its answer back.
      (cl-letf (((symbol-function 'niwa-coordination-test--transport)
                 (lambda (fsm)
                   (if held
                       (funcall transport fsm)
                     (setq held fsm)
                     (push (format "%S" (plist-get (gptel-fsm-info fsm) :data))
                           niwa-coordination-test--payloads)
                     nil))))
      (niwa-collaboration--handle-prompt room 3 (list :t "prompt" :text "Owner is busy."))
      (niwa-test--await 8 "The owner's turn never started" (= 1 (length payloads)))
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
      (push "Owner done." niwa-coordination-test--answers)
      (funcall transport held)
      (niwa-test--await 8 "The queued prompt never ran"
        (cl-some (lambda (p) (string-match-p "Test this revision and report back" p))
                 payloads))
      (niwa-test--await 5 "The queued turn never became current"
        (eq 'guest-prompt
            (plist-get (niwa-coordination-sharing-test--turn-attribution chat) :type)))
      (should (eq 'collaborator (niwa-coordination-turn-kind session)))
      (should (eq 'ask (niwa-permission-mode-effective session chat)))
      (let* ((started (niwa-coordination-sharing-test--tool
                       chat '(:action "start" :assignment "Test revision abc123."
                              :model "co-test:co-other")))
             (request (niwa-coordination--get workspace (plist-get started :request_id))))
        (should (eq 'collaborator (plist-get (plist-get request :origin) :kind)))
        (should (equal "Reviewer" (plist-get (plist-get request :origin) :name)))
        (should (equal "room-A" (plist-get (plist-get request :origin) :room)))
        ;; Persisted: the record on disk, read fresh, still names the collaborator.
        (setq niwa-coordination--ids-memo nil)
        (should (equal "Reviewer"
                       (plist-get (plist-get (car (niwa-coordination-requests workspace))
                                             :origin)
                                  :name)))
        (should (equal "co-test:co-other" (plist-get started :provider))))))))

(niwa-deftest niwa-coordination-sharing/a-collaborator-turn-runs-capped-with-a-full-auto-baseline ()
  (niwa-coordination-sharing-test--with-room
    (let ((session (buffer-local-value 'niwa--session chat)))
      (setf (niwa-session-permission-mode session) 'full-auto)
      (niwa-coordination-sharing-test--guest-turn room chat 1)
      ;; The running request is scoped to ask; the baseline is untouched.
      (should (eq 'ask (niwa-permission-mode-effective session chat)))
      (should (eq 'full-auto (niwa-session-permission-mode session)))
      (should (eq 'owner (niwa-coordination-card-audience chat)))
      ;; Re-entry creators are refused for the capped turn.
      (dolist (tool niwa-coordination-capped-tools)
        (let ((facts (niwa-permission--preflight
                      tool :tool-struct (niwa-tool-get tool) :session session
                      :workspace-root (niwa-workspace-root workspace)
                      :mode 'ask)))
          (should (eq 'deny (niwa-permission-decision-raw-outcome
                             (plist-get facts :early-decision)))))))))

(niwa-deftest niwa-coordination-sharing/a-collaborator-cannot-steer-an-existing-task ()
  (niwa-coordination-sharing-test--with-room
    (let* ((session (buffer-local-value 'niwa--session chat))
           (earlier (niwa-coordination-test--delegate session "Owner's task."))
           (task-id (plist-get earlier :recipient-id)))
      (niwa-coordination-report
       (buffer-local-value 'niwa--session (niwa-coordination--live-buffer task-id))
       "Done.")
      (niwa-coordination-sharing-test--guest-turn room chat 3)
      (should-error (niwa-coordination-sharing-test--tool
                     chat `(:action "start" :assignment "More." :task_session ,task-id))
                    :type 'user-error)
      (should (= 1 (length (niwa-coordination-requests workspace)))))))

(niwa-deftest niwa-coordination-sharing/revoking-the-room-denies-a-delivered-queued-prompt ()
  (niwa-coordination-sharing-test--with-room
    ;; The guest queues while connected; the owner stops/rotates the share before
    ;; delivery: the room id the queue knows is gone.
    (setcar (cdr (memq :room-id room)) "room-B")
    (niwa-coordination-sharing-test--guest-turn room chat 1)
    (let ((attribution (niwa-coordination-sharing-test--turn-attribution chat)))
      (should (equal "room-B" (plist-get attribution :room))))
    (remhash chat niwa-collaboration--rooms)
    (niwa-coordination-sharing-test--share chat "room-C")
    (should (equal "This turn was written through a link that no longer holds"
                   (niwa-coordination-delegate-denial (buffer-local-value 'niwa--session chat))))
    (should-error (niwa-coordination-sharing-test--tool
                   chat '(:action "start" :assignment "x"))
                  :type 'user-error)
    (should-not (niwa-coordination-requests workspace))
    ;; The attribution is retained and the turn is still capped.
    (should (niwa-coordination-turn-capped-p (buffer-local-value 'niwa--session chat)))))

(niwa-deftest niwa-coordination-sharing/a-view-guest-cannot-prompt-and-the-owner-link-is-owner ()
  (niwa-coordination-sharing-test--with-room
    (niwa-collaboration--handle-prompt room 1 (list :t "prompt" :text "Please launch."))
    (sleep-for 0.5)
    (should (= 0 (length payloads)))
    ;; An owner-link prompt is owner provenance, authenticated by its tier.
    (niwa-collaboration--handle-prompt room 3 (list :t "prompt" :text "Run the tests."))
    (niwa-test--await 8 "The owner's turn never started" (= 1 (length payloads)))
    (let ((session (buffer-local-value 'niwa--session chat)))
      (should (eq 'owner (niwa-coordination-turn-kind session)))
      (should-not (niwa-coordination-turn-capped-p session))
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

(niwa-deftest niwa-coordination-sharing/a-collaborators-report-wakes-the-chat-capped ()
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
        ;; The wake carries the collaborator's origin: capped, no launching.
        (should (eq 'continuation (niwa-coordination-turn-kind session)))
        (should (niwa-coordination-delegate-denial session))))))

(niwa-deftest niwa-coordination-sharing/ordinary-chats-are-untouched ()
  (niwa-coordination-test--with-workspace
    (let* ((buffer (niwa--chat-buffer "Ordinary" t workspace (niwa-workspace-root workspace)))
           (session (buffer-local-value 'niwa--session buffer)))
      (setf (niwa-session-permission-mode session) 'full-auto)
      (should-not (niwa-coordination-turn-capped-p session))
      (should-not (niwa-coordination-card-audience buffer))
      (niwa-coordination-cap-turn buffer (list :type 'guest-prompt :name "G" :role 'full
                                               :room "r"))
      (should-not (buffer-local-value 'niwa--pending-permission-mode buffer)))))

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

(niwa-deftest niwa-coordination-sharing/a-capped-turn-does-not-continue-the-goal ()
  (niwa-coordination-sharing-test--with-room
    (let ((session (buffer-local-value 'niwa--session chat)))
      (setf (niwa-session-goal session) (niwa-goal--create :id "g" :status 'active))
      (push "Done." niwa-coordination-test--answers)
      (niwa-coordination-sharing-test--guest-turn room chat 1)
      (niwa-test--await 8 "The guest's turn never settled"
        (not (buffer-local-value 'niwa--current-request chat)))
      (let ((before (length payloads)))
        ;; The owner's goal would otherwise run as the owner on the guest's text.
        (should (eq 'collaborator (niwa-goal-continue-if-idle session chat)))
        (sleep-for 0.3)
        (should (= before (length payloads)))
        (should (eq 'active (niwa-goal-status (niwa-session-goal session)))))
      ;; The owner's next turn resumes the goal: nothing persists past it.
      (push "Ok." niwa-coordination-test--answers)
      (niwa-collaboration--handle-prompt room 3 (list :t "prompt" :text "Carry on."))
      (niwa-test--await 8 "The owner's turn never settled"
        (and (not (buffer-local-value 'niwa--current-request chat))
             (cl-some (lambda (p) (string-match-p "Carry on" p)) payloads)))
      (should-not (niwa-coordination-goal-continuation-blocked-p session))
      (should-not (niwa-coordination-card-audience chat)))))

(niwa-deftest niwa-coordination-sharing/an-ordinary-goal-continues-as-before ()
  (niwa-coordination-test--with-workspace
    (let* ((buffer (niwa--chat-buffer "Ordinary" t workspace
                                      (niwa-workspace-root workspace)))
           (session (buffer-local-value 'niwa--session buffer)))
      (should-not (niwa-coordination-goal-continuation-blocked-p session))
      (should-not (eq 'collaborator
                      (niwa-goal-continue-if-idle session buffer))))))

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
                                     (list :body "Allow Bash?"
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
        (niwa-collaboration--handle-ui-response room 3 (list :reqId 41 :option 0))
        (should (eq 'approved settled))))))

(niwa-deftest niwa-coordination-sharing/a-collaborator-turn-cannot-change-a-goal-or-run-yielding-tools ()
  (niwa-coordination-sharing-test--with-room
    (let ((session (buffer-local-value 'niwa--session chat)))
      (niwa-coordination-sharing-test--guest-turn room chat 1)
      (should (member "Bash" niwa-coordination-capped-tools))
      (with-current-buffer chat
        (should-error (niwa-goal-start "Ship it") :type 'user-error))
      (should-not (niwa-session-goal session))
      (should (niwa-coordination-goal-denial session)))))

(niwa-deftest niwa-coordination-sharing/stopping-the-share-revokes-through-the-real-handler ()
  (niwa-coordination-sharing-test--with-room
    (niwa-coordination-sharing-test--guest-turn room chat 1)
    (should-not (niwa-coordination-delegate-denial
                 (buffer-local-value 'niwa--session chat)))
    (niwa-collaboration-stop-session chat)
    (should-not (niwa-collaboration--room-for-buffer chat))
    ;; No room at all (stopped, or after a restart): the persisted attribution holds no grant.
    (should (niwa-coordination-delegate-denial (buffer-local-value 'niwa--session chat)))
    (niwa-coordination-sharing-test--share chat "room-restarted")
    (should (niwa-coordination-delegate-denial (buffer-local-value 'niwa--session chat)))))

(niwa-deftest niwa-coordination-sharing/a-view-guest-receives-the-earlier-chat-through-the-snapshot ()
  (niwa-coordination-sharing-test--with-room
    (push "Earlier answer." niwa-coordination-test--answers)
    (niwa-collaboration--handle-prompt room 3 (list :t "prompt" :text "Earlier question."))
    (niwa-test--await 8 "The earlier turn never settled"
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

(defun niwa-coordination-sharing-test--decide (chat args)
  "Return the real permission pipeline's decision for Delegate ARGS in CHAT."
  (niwa-tool-permission-decide-now "Delegate" args chat))

(defmacro niwa-coordination-sharing-test--counting-cards (&rest body)
  "Run BODY and return how many cards it raised."
  (declare (indent 0) (debug t))
  `(let ((cards 0))
     (cl-letf (((symbol-function 'niwa--prompt-user-with-overlay)
                (lambda (&rest _) (cl-incf cards) nil)))
       ,@body)
     cards))

(niwa-deftest niwa-coordination-sharing/a-valid-full-link-launches-without-an-owner-card ()
  (niwa-coordination-sharing-test--with-room
    (let ((session (buffer-local-value 'niwa--session chat))
          (args '(:action "start" :assignment "Test revision abc123."
                  :model "co-test:co-other")))
      ;; The owner's own call is exactly as before: Ask asks.
      (should (eq 'ask (niwa-coordination-sharing-test--decide chat args)))
      (niwa-coordination-sharing-test--guest-turn room chat 1)
      (should (eq 'ask (niwa-permission-mode-effective session chat)))
      (should (= 0 (niwa-coordination-sharing-test--counting-cards
                     (should (eq 'allow (niwa-coordination-sharing-test--decide
                                         chat args))))))
      ;; Disconnect alone keeps the grant; the real handler then launches once.
      (clrhash (plist-get room :guests))
      (should (eq 'allow (niwa-coordination-sharing-test--decide chat args)))
      (let ((started (niwa-coordination-sharing-test--tool chat args)))
        (should (equal "co-test:co-other" (plist-get started :provider)))
        (should (= 1 (length (niwa-coordination-requests workspace))))
        (should (equal "Writer"
                       (plist-get (plist-get (car (niwa-coordination-requests workspace))
                                             :origin)
                                  :name))))
      ;; Everything else is unchanged: other Delegate calls, other tools, rules.
      (should-not (eq 'allow (niwa-coordination-sharing-test--decide
                              chat '(:action "start" :assignment "x" :task_session "t-1"))))
      (should (eq 'deny (niwa-tool-permission-decide-now
                         "Bash" '(:command "ls") chat)))
      (let ((rules (niwa-session-permission-rules session)))
        (setf (niwa-session-permission-rules session)
              (cons '("Delegate" :action deny) rules))
        (should (eq 'deny (niwa-coordination-sharing-test--decide chat args)))
        (setf (niwa-session-permission-rules session) rules)))))

(niwa-deftest niwa-coordination-sharing/preapproval-needs-the-menu-the-room-and-the-turn ()
  (niwa-coordination-sharing-test--with-room
    (let ((args '(:action "start" :assignment "Test." :model "co-test:co-other")))
      (niwa-coordination-sharing-test--guest-turn room chat 1)
      ;; Out of the owner's menu: refused, no card.
      (should (eq 'deny (niwa-coordination-sharing-test--decide
                         chat '(:action "start" :assignment "x"
                                :model "co-test:co-secret"))))
      ;; Plan mode keeps its refusal.
      (let ((session (buffer-local-value 'niwa--session chat)))
        (cl-letf (((symbol-function 'niwa-plan-read-only-p) (lambda (&rest _) t)))
          (should-not (eq 'allow (niwa-coordination-sharing-test--decide chat args))))
        ;; Revoked before dispatch: the permission decision stood, the handler refuses.
        (should (eq 'allow (niwa-coordination-sharing-test--decide chat args)))
        (niwa-collaboration-stop-session chat)
        (should-not (eq 'allow (niwa-coordination-sharing-test--decide chat args)))
        (should-error (niwa-coordination-sharing-test--tool chat args)
                      :type 'user-error)
        (should-not (niwa-coordination-requests workspace))
        (should session)))))

(niwa-deftest niwa-coordination-sharing/an-explicit-ask-rule-still-asks ()
  (niwa-coordination-sharing-test--with-room
    (let* ((session (buffer-local-value 'niwa--session chat))
           (rules (niwa-session-permission-rules session))
           (args '(:action "start" :assignment "Test." :model "co-test:co-other")))
      (niwa-coordination-sharing-test--guest-turn room chat 1)
      (should (eq 'allow (niwa-coordination-sharing-test--decide chat args)))
      (setf (niwa-session-permission-rules session)
            (cons '("Delegate" :action ask) rules))
      (should (eq 'ask (niwa-coordination-sharing-test--decide chat args)))
      (setf (niwa-session-permission-rules session) rules))))

(defun niwa-coordination-sharing-test--decide-async (chat args)
  "Return the async permission pipeline's decision for Delegate ARGS in CHAT."
  (let (outcome)
    (with-current-buffer chat
      (let* ((session niwa--session)
             (context (niwa-permission--invocation-context
                       :tool-name "Delegate" :args args :session session
                       :workspace (niwa-session-workspace session)
                       :request (bound-and-true-p niwa--current-request)
                       :invocation niwa--agent-invocation :buffer chat)))
        (apply #'niwa-check-permission-async-with-metadata
               "Delegate" (lambda (decision) (setq outcome decision))
               (niwa-permission--checker-args context))))
    (niwa-test--await 5 "The permission chain never answered" outcome)
    (niwa-permission-decision-raw-outcome outcome)))

(niwa-deftest niwa-coordination-sharing/a-bearer-launch-runs-the-whole-pipeline-without-a-card ()
  (niwa-coordination-sharing-test--with-room
    (let* ((token (make-string 16 ?w))
           (session (buffer-local-value 'niwa--session chat))
           (args '(:action "start" :assignment "Test revision abc123."
                   :model "co-test:co-other"))
           outcome started)
      (setq room (plist-put room :write-token token))
      (niwa-coordination-sharing-test--hello room 7 "Reviewer" token)
      (niwa-collaboration--handle-prompt
       room 7 (list :t "prompt" :text "Test this revision and report back."))
      (niwa-test--await 8 "The collaborator's turn never ran"
        (and (cl-some (lambda (p) (string-match-p "Test this revision" p)) payloads)
             (eq 'guest-prompt
                 (plist-get (niwa-coordination-sharing-test--turn-attribution chat)
                            :type))))
      (should (= 0 (hash-table-count (plist-get room :ui-requests))))
      (should (= 0 (niwa-coordination-sharing-test--counting-cards
                     (setq outcome (niwa-coordination-sharing-test--decide-async chat args))
                     (when (eq outcome 'allow)
                       (setq started (niwa-coordination-sharing-test--tool chat args))))))
      (should (eq 'allow outcome))
      (should (= 0 (hash-table-count (plist-get room :ui-requests))))
      (should (= 1 (length (niwa-coordination-requests workspace))))
      (should (equal "Reviewer"
                     (plist-get (plist-get (car (niwa-coordination-requests workspace))
                                           :origin)
                                :name)))
      ;; The worker received the one resolved assignment.
      (niwa-test--await 8 "The worker never received the assignment"
        (cl-some (lambda (p) (string-match-p "Test revision abc123" p)) payloads))
      (should (eq 'ask (niwa-permission-mode-effective session chat)))
      (should (plist-get started :task_session)))))

(provide 'test-niwa-coordination-sharing)
;;; test-niwa-coordination-sharing.el ends here
