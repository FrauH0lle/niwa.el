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
(require 'niwa-chat)
(require 'niwa-permissions)
(require 'niwa-permission-mode)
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

(niwa-deftest niwa-coordination-sharing/a-collaborator-launches-from-the-menu-with-persisted-origin ()
  (niwa-coordination-sharing-test--with-room
    (niwa-coordination-sharing-test--guest-turn room chat 1)
    ;; Disconnect: the guest leaves the room; the grant is the turn's, not the roster's.
    (clrhash (plist-get room :guests))
    (let* ((started (niwa-coordination-sharing-test--tool
                     chat '(:action "start" :assignment "Test revision abc123."
                            :model "co-test:co-other")))
           (request (niwa-coordination--get workspace (plist-get started :request_id))))
      (should (eq 'collaborator (plist-get (plist-get request :origin) :kind)))
      (should (equal "Writer" (plist-get (plist-get request :origin) :name)))
      (should (equal "room-A" (plist-get (plist-get request :origin) :room)))
      ;; Persisted: the record on disk, read fresh, still names the collaborator.
      (setq niwa-coordination--ids-memo nil)
      (should (equal "Writer"
                     (plist-get (plist-get (car (niwa-coordination-requests workspace))
                                           :origin)
                                :name)))
      ;; The task it launched is on the owner's menu only.
      (should (equal "co-test:co-other" (plist-get started :provider))))))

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

(provide 'test-niwa-coordination-sharing)
;;; test-niwa-coordination-sharing.el ends here
