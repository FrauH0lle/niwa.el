;;; test-niwa-workspace-permissions.el --- Workspace permission decisions -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the local cockpit with live queues and the shared room's actual
;; bearer admission, card projection, and answer dispatch.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-coordination-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-coordination-test-support"))
(require 'niwa-permission-queue-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-permission-queue-test-support"))
(require 'niwa-collaboration)
(require 'niwa-coordination)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-transport)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-workspace-inbox-test-support"))
(require 'niwa-workspace-permissions)
(require 'niwa-side-conversation)

(defun niwa-wsp-test--request (data entry callback)
  "Request permission for ENTRY in DATA, with outcome CALLBACK."
  (with-current-buffer data
    (let ((niwa-permission-reviewer 'user))
      (niwa-pq-test--request (append entry (list :origin "/root" :callback callback))
                            niwa--session))))

(defun niwa-wsp-test--worker (owner assignment)
  "Start OWNER's worker with ASSIGNMENT and return its data buffer."
  (niwa-coordination--live-buffer
   (plist-get (niwa-coordination-test--delegate owner assignment) :recipient-id)))

(defun niwa-wsp-test--select (data)
  "Select DATA's request in the currently displayed cockpit."
  (let* ((id (plist-get (car (niwa-permission-queue--get
                             (buffer-local-value 'niwa--session data)))
                        :permission-id)))
    (should (niwa-cockpit-goto-id id))))

(defun niwa-wsp-test--inspect (&rest literals)
  "Inspect the current request and check its report contains LITERALS."
  (let ((cockpit (current-buffer)))
    (call-interactively (key-binding (kbd "RET")))
    (should-not (eq (current-buffer) cockpit))
    (dolist (literal literals)
      (should (string-search literal (buffer-string))))
    (niwa-report-quit)
    (should (eq (current-buffer) cockpit))))

(niwa-deftest niwa-workspace-permissions-open/test
  (:doc "inspect two live worker cards, decide separately, and return to the owner's draft"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (owner (buffer-local-value 'niwa--session chat))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (first (niwa-wsp-test--worker owner "First fixture task."))
           (second (niwa-wsp-test--worker owner "Second fixture task."))
           (draft "> half-typed note\nkeep this line too")
           result-a result-b notices
           (niwa-notify-function (lambda (kind _details) (push kind notices))))
      (save-window-excursion
        (delete-other-windows)
        (switch-to-buffer view)
        (let* ((transcript (selected-window))
               (composer (niwa-view-composer-buffer view))
               (input (split-window transcript nil 'below)))
          (set-window-buffer input composer)
          (select-window input)
          (niwa-view-composer-insert draft nil view)
          (goto-char (+ 3 (niwa-view-composer-draft-start view)))
          (let ((caret (point))
                (viewport (window-start transcript))
                (read-point (window-point transcript)))
            (niwa-wsp-test--request first
                                    '(:kind bash :command "printf 'first-card'")
                                    (lambda (o) (setq result-a o)))
            (niwa-wsp-test--request second
                                    '(:kind eval :expression "(identity \"second-card\")")
                                    (lambda (o) (setq result-b o)))
            (should (equal notices '(permission permission)))
            (should (eq (selected-window) input))
            (should (= (point) caret))
            (should (equal draft (niwa-view-composer-draft-text view t)))
            (let ((surface (call-interactively #'niwa-workspace-permissions-open)))
              (should (eq (current-buffer) surface))
              (should (= 2 (length (niwa-cockpit-surface-items))))
              (niwa-wsp-test--select first)
              (niwa-wsp-test--inspect "printf 'first-card'")
              (niwa-wsp-test--select second)
              (niwa-wsp-test--inspect "(identity \"second-card\")")
              (niwa-wsp-test--select first)
              (call-interactively (key-binding (kbd "a")))
              (should (eq result-a 'allow-once))
              (should-not result-b)
              (niwa-wsp-test--select second)
              (call-interactively (key-binding (kbd "d")))
              (should (eq result-b 'deny-once))
              (should-not (niwa-cockpit-surface-items))
              (call-interactively (key-binding (kbd "q"))))
            (should (eq (selected-window) input))
            (should (eq (current-buffer) composer))
            (should (= (point) caret))
            (should (equal draft (niwa-view-composer-draft-text view t)))
            (should (= viewport (window-start transcript)))
            (should (= read-point (window-point transcript)))))))))

(niwa-deftest niwa-workspace-permissions-deny/test
  (:doc "a stale selected row cannot decide a replacement or an aborted card"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (entry '(:kind generic :tool-name "Read" :specifier-key :path
                    :specifier-value "/fixture/same-visible-label"))
           old new)
      (save-window-excursion
        (switch-to-buffer view)
        (niwa-wsp-test--request chat entry (lambda (o) (setq old o)))
        (niwa-workspace-permissions-open)
        (niwa-wsp-test--select chat)
        (niwa-wsp-test--inspect "Requester: Unknown")
        (should-error (niwa-permission-queue-decide-head
                       (niwa-permission-queue-current-head session) 'allow-session))
        (should-not old)
        (niwa-permission-queue-abort-all session)
        (niwa-wsp-test--request chat entry (lambda (o) (setq new o)))
        (should (eq old 'aborted))
        (should-error (niwa-workspace-permissions-approve) :type 'user-error)
        (should-not new)
        (niwa-wsp-test--select chat)
        (niwa-permission-queue-abort-all session)
        (should-error (niwa-workspace-permissions-deny) :type 'user-error)
        (should (eq new 'aborted))
        (should-not (niwa-cockpit-surface-items))
        (niwa-cockpit-surface-quit)))))

(niwa-deftest niwa-workspace-permissions/shared-room
  (:doc "only the owner gets the real shared-chat card and the full link cannot settle it"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (view (buffer-local-value 'niwa--view-buffer chat))
           (token (make-string 16 ?w))
           (owner-token (make-string 16 ?o))
           (room (list :room-id "permissions-fixture" :data-buffer chat
                       :session session :transport 'transport
                       :guests (make-hash-table) :ui-requests (make-hash-table)
                       :push-guests (make-hash-table)
                       :write-token token :owner-token owner-token))
           (niwa-collaboration-remote-interactions t)
           (niwa-interaction-prompt-created-hook '(niwa-collaboration--on-prompt-created))
           (niwa-interaction-prompt-settled-hook '(niwa-collaboration--on-prompt-settled))
           (literal "/fixture/private-card-details")
           sent result)
      (puthash chat room niwa-collaboration--rooms)
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                     (lambda (_transport peer frame) (push (cons peer frame) sent) t)))
            (let* ((hello (list :t "hello" :proto niwa-collaboration--protocol-version
                                :name "Fixture collaborator" :guestId "g-fixture"
                                :writeToken (niwa-collaboration--base64url token)))
                   (full (niwa-collaboration--admit-hello room 2 hello))
                   (owner (niwa-collaboration--admit-hello
                           room 3 (append hello (list :ownerToken
                                                      (niwa-collaboration--base64url owner-token))))))
              (should (plist-get full :writable))
              (should-not (plist-get full :owner))
              (should (plist-get owner :owner)))
            (niwa-collaboration--dispatch-frame
             room 2 (list :t "prompt" :text "Inspect the synthetic fixture."))
            (niwa-test--await 5 "The collaborator's turn did not start"
              (buffer-local-value 'niwa--current-request chat))
            (setq sent nil)
            (niwa-wsp-test--request
             chat (list :kind 'generic :tool-name "Read" :specifier-key :path
                        :specifier-value literal :request-id
                        (niwa-request-id (buffer-local-value 'niwa--current-request chat)))
             (lambda (o) (setq result o)))
            (let* ((card (cl-find-if (lambda (entry)
                                      (equal "ui-request" (plist-get (cdr entry) :t)))
                                    sent))
                   (id (plist-get (cdr card) :reqId)))
              (should (equal (car card) 3))
              (should (string-search literal (plist-get (cdr card) :body)))
              (niwa-collaboration--send-ui-requests room 2)
              (niwa-collaboration--dispatch-frame room 2
                                                  (list :t "ui-response" :reqId id :option 0))
              (should-not (assq 2 sent))
              (should-not result)
              (should (gethash id (plist-get room :ui-requests))))
            (save-window-excursion
              (switch-to-buffer view)
              (niwa-workspace-permissions-open)
              (niwa-wsp-test--select chat)
              (niwa-wsp-test--inspect literal "Requester: Collaborator Fixture collaborator")
              (niwa-workspace-permissions-deny)
              (should (eq result 'deny-once))
              (niwa-wsp-test--request chat '(:kind eval :expression "(identity t)") #'ignore)
              (niwa-cockpit-surface-refresh)
              (niwa-wsp-test--select chat)
              (niwa-wsp-test--inspect "Requester: Unknown")
              (niwa-workspace-permissions-deny)
              (niwa-cockpit-surface-quit)))
        (remhash chat niwa-collaboration--rooms)))))

(niwa-deftest niwa-workspace-permissions-open/inbox-head-without-overlay
  (:doc "a real Inbox-started head stays discoverable without its own overlay, and fails closed"
   :quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((owner (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
           (worker (niwa-wsp-test--worker owner "Ordinary fixture task."))
           acked result-worker result-inbox)
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-wsp" :thread-id "th-wsp" :facts (:author "alice" :body "Fix this"))
       (lambda (ok) (setq acked ok)))
      (niwa-test--await 5 "The Inbox event was never committed"
        (eq 'committed (plist-get (niwa-workspace-inbox-find-receipt
                                   workspace connection "ev-wsp")
                                  :status)))
      (should (eq t acked))
      (let* ((inbox-id (plist-get (niwa-workspace-inbox-find-receipt
                                   workspace connection "ev-wsp")
                                  :recipient-id))
             (inbox-data (niwa-coordination--live-buffer inbox-id))
             (inbox-session (buffer-local-value 'niwa--session inbox-data))
             (inbox-view (buffer-local-value 'niwa--view-buffer inbox-data)))
        (niwa-wsp-test--request worker '(:kind bash :command "printf 'worker-card'")
                                (lambda (o) (setq result-worker o)))
        (niwa-wsp-test--request inbox-data '(:kind bash :command "printf 'inbox-card'")
                                (lambda (o) (setq result-inbox o)))
        (let ((inbox-entry (car (niwa-permission-queue--get inbox-session))))
          ;; Remove a known rendered card without settling its queue head.
          (should (niwa-permission-queue-head-text inbox-entry))
          (with-current-buffer inbox-view
            (delete-overlay
             (gethash (niwa-queue--entry-metadata-get inbox-entry :interaction-id)
                      niwa-view--interaction-overlays)))
          (should-not (niwa-permission-queue-head-text inbox-entry)))
        (save-window-excursion
          (let* ((origin (selected-window))
                 (status (niwa-coordination-show-status workspace)))
            (should (eq origin (selected-window)))
            (select-window status)
            (goto-char (point-min))
            (should (search-forward "2 waiting for you" nil t))
            (let* ((position (point))
                   (worker-session (buffer-local-value 'niwa--session worker))
                   (entry (car (niwa-permission-queue--get worker-session))))
              (button-activate (button-at (1- position)))
              (should (derived-mode-p 'niwa-workspace-permissions-mode))
              (should (= 2 (length (niwa-cockpit-surface-items))))
              (niwa-wsp-test--select worker)
              (niwa-wsp-test--inspect
               "printf 'worker-card'" "Requester: Unknown"
               (format "Session: %s" (niwa-session-session-id worker-session))
               (format "Permission: %s" (plist-get entry :permission-id)))
              (call-interactively (key-binding (kbd "a")))
              (should (eq result-worker 'allow-once))
              (should (= 1 (length (niwa-cockpit-surface-items))))
              (niwa-wsp-test--select inbox-data)
              (dolist (key '("RET" "a" "d"))
                (should-error (call-interactively (key-binding (kbd key))) :type 'user-error))
              (should-not result-inbox)
              (should (= 1 (length (niwa-cockpit-surface-items))))
              (call-interactively (key-binding (kbd "q")))
              (should (eq status (selected-window)))
              (should (= position (point))))))
        (niwa-permission-queue-abort-all inbox-session)))))

(defun niwa-wsp-test--chat-room (chat &optional offset)
  "Return a live-shaped room for CHAT with a full guest 2 and owner guest 3.
OFFSET shifts both peer ids, for a second room."
  (let* ((token (make-string 16 ?w))
         (owner-token (make-string 16 ?o))
         (room (list :room-id "mirror-fixture" :data-buffer chat
                     :session (buffer-local-value 'niwa--session chat)
                     :transport 'transport
                     :guests (make-hash-table) :ui-requests (make-hash-table)
                     :push-guests (make-hash-table)
                     :write-token token :owner-token owner-token))
         (offset (or offset 0))
         (hello (lambda (guest-id &rest more)
                  (append (list :t "hello"
                                :proto niwa-collaboration--protocol-version
                                :name "Fixture" :guestId guest-id
                                :writeToken (niwa-collaboration--base64url token))
                          more))))
    (puthash chat room niwa-collaboration--rooms)
    (niwa-collaboration--admit-hello room (+ 2 offset)
                                     (funcall hello "g-full-fixture"))
    (niwa-collaboration--admit-hello
     room (+ 3 offset)
     (funcall hello "g-owner-fixture"
              :ownerToken (niwa-collaboration--base64url owner-token)))
    room))

(defun niwa-wsp-test--frames (sent peer type)
  "Return the TYPE frames SENT to PEER, oldest first."
  (nreverse (cl-loop for (to . frame) in sent
                     when (and (eql to peer) (equal type (plist-get frame :t)))
                     collect frame)))

(defmacro niwa-wsp-test--with-mirror (&rest body)
  "Run BODY with `chat', `room', `worker' and a `sent' log of room frames.
The worker is an ordinary task with no room of its own."
  (declare (indent 0))
  `(niwa-coordination-test--with-workspace
     (let* ((chat (niwa-coordination-chat workspace))
            (owner (buffer-local-value 'niwa--session chat))
            (worker (niwa-wsp-test--worker owner "Mirror fixture task."))
            (niwa-collaboration-remote-interactions t)
            (niwa-interaction-prompt-created-hook
             '(niwa-collaboration--on-prompt-created))
            (niwa-interaction-prompt-settled-hook
             '(niwa-collaboration--on-prompt-settled))
            (niwa-collaboration--rooms (make-hash-table :test #'eq))
            room sent pushed)
       (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                  (lambda (_transport peer frame) (push (cons peer frame) sent) t))
                 ((symbol-function 'niwa-collaboration--push-guests)
                  (lambda (_room ids) (push ids pushed)))
                 ((symbol-function 'niwa-collaboration--push-writable-guests)
                  (lambda (&rest _) (push :everyone pushed))))
         ,@body))))

(niwa-deftest niwa-workspace-permissions/mirrored-worker-card
  (:doc "an unshared worker's real card reaches only the chat room's owner and settles once"
   :quiet t)
  (niwa-wsp-test--with-mirror
    (let ((session (buffer-local-value 'niwa--session worker))
          result)
      (setq room (niwa-wsp-test--chat-room chat))
      (niwa-wsp-test--request worker '(:kind bash :command "printf 'mirrored'")
                              (lambda (o) (setq result o)))
      (should-not (niwa-wsp-test--frames sent 2 "ui-request"))
      (let* ((frame (car (niwa-wsp-test--frames sent 3 "ui-request")))
             (id (plist-get frame :reqId)))
        (should (string-search "printf 'mirrored'" (plist-get frame :body)))
        (should (equal (niwa-session-session-id session)
                       (cdr (assoc "id" (plist-get frame :source)))))
        (should (equal (niwa-session-name session)
                       (cdr (assoc "name" (plist-get frame :source)))))
        ;; A full link may neither see nor answer it, even by reconnecting.
        (niwa-collaboration--send-ui-requests room 2)
        (niwa-collaboration--dispatch-frame
         room 2 (list :t "ui-response" :reqId id :option 0))
        (should-not (niwa-wsp-test--frames sent 2 "ui-request"))
        (should-not result)
        ;; The owner's reconnect resends the same card.
        (niwa-collaboration--send-ui-requests room 3)
        (should (equal id (plist-get (car (last (niwa-wsp-test--frames
                                                 sent 3 "ui-request")))
                                     :reqId)))
        (niwa-collaboration--dispatch-frame
         room 3 (list :t "ui-response" :reqId id :option 0))
        (should (eq result 'allow-once))
        (should (equal (list id) (mapcar (lambda (f) (plist-get f :reqId))
                                         (niwa-wsp-test--frames
                                          sent 3 "ui-request-end"))))
        ;; The full link learns nothing, not even the id or that it ended,
        ;; and only the owner is woken.
        (should-not (cl-find 2 sent :key #'car))
        (should (equal '(("g-owner-fixture")) pushed))
        (should (zerop (hash-table-count (plist-get room :ui-requests))))))))

(niwa-deftest niwa-workspace-permissions/mirror-ends-on-owner-surface-decision
  (:doc "a card decided from the Emacs owner surface leaves the room; a reconnect does not resend it"
   :quiet t)
  (niwa-wsp-test--with-mirror
    (let ((session (buffer-local-value 'niwa--session worker))
          result)
      (setq room (niwa-wsp-test--chat-room chat))
      (niwa-wsp-test--request worker '(:kind bash :command "printf 'decided'")
                              (lambda (o) (setq result o)))
      (should (= 1 (length (niwa-wsp-test--frames sent 3 "ui-request"))))
      (niwa-permission-queue-decide-head (niwa-permission-queue-current-head session)
                                         'deny-once)
      (should (eq result 'deny-once))
      (should (= 1 (length (niwa-wsp-test--frames sent 3 "ui-request-end"))))
      (should-not (niwa-wsp-test--frames sent 3 "notice"))
      (should (zerop (hash-table-count (plist-get room :ui-requests))))
      (niwa-collaboration--send-ui-requests room 3)
      (should (= 1 (length (niwa-wsp-test--frames sent 3 "ui-request")))))))

(niwa-deftest niwa-workspace-permissions/mirror-shared-worker
  (:doc "a worker already shared keeps its own card and also reaches the chat owner"
   :quiet t)
  (niwa-wsp-test--with-mirror
    (let ((own (niwa-wsp-test--chat-room worker 10))
          (session (buffer-local-value 'niwa--session worker))
          result)
      (setq room (niwa-wsp-test--chat-room chat))
      (niwa-wsp-test--request worker '(:kind bash :command "printf 'both'")
                              (lambda (o) (setq result o)))
      (let ((mine (car (niwa-wsp-test--frames sent 13 "ui-request")))
            (chat-card (car (niwa-wsp-test--frames sent 3 "ui-request"))))
        (should mine)
        (should-not (plist-get mine :source))
        (should (equal (niwa-session-session-id session)
                       (cdr (assoc "id" (plist-get chat-card :source)))))
        (should-not (cl-find-if (lambda (to) (memq to '(2 12))) sent :key #'car))
        (niwa-collaboration--dispatch-frame
         room 3 (list :t "ui-response" :reqId (plist-get chat-card :reqId)
                      :option 0))
        (should (eq result 'allow-once))
        (should (= 1 (length (niwa-wsp-test--frames sent 13 "ui-request-end"))))
        (should (= 1 (length (niwa-wsp-test--frames sent 3 "ui-request-end"))))
        (should (zerop (hash-table-count (plist-get own :ui-requests))))
        (should (zerop (hash-table-count (plist-get room :ui-requests))))))))

(niwa-deftest niwa-workspace-permissions/chat-room-identity-is-remembered
  (:doc "the coordination record is read once per room, not per card" :quiet t)
  (niwa-wsp-test--with-mirror
    (let ((room (niwa-wsp-test--chat-room chat))
          (reads 0))
      (cl-letf* ((orig (symbol-function 'niwa-coordination--read))
                 ((symbol-function 'niwa-coordination--read)
                  (lambda (&rest args) (cl-incf reads) (apply orig args))))
        (should (niwa-coordination-chat-room-p room))
        (should (niwa-coordination-chat-room-p room))
        (should (= 1 reads))))))

(niwa-deftest niwa-workspace-permissions/mirror-adopt-and-expire
  (:doc "a room started after the request adopts it, and expiry retires it"
   :quiet t)
  (niwa-wsp-test--with-mirror
    (let ((session (buffer-local-value 'niwa--session worker)))
      (niwa-wsp-test--request worker '(:kind bash :command "printf 'early'")
                              #'ignore)
      (should-not sent)
      (setq room (niwa-wsp-test--chat-room chat))
      (niwa-collaboration--adopt-prompts room)
      (should (= 1 (length (niwa-wsp-test--frames sent 3 "ui-request"))))
      (should-not (niwa-wsp-test--frames sent 2 "ui-request"))
      (niwa-collaboration-retire-permission-requests
       session (list (niwa-permission-queue-current-head session)))
      (should (= 1 (length (niwa-wsp-test--frames sent 3 "ui-request-end"))))
      (should (zerop (hash-table-count (plist-get room :ui-requests)))))))

(niwa-deftest niwa-workspace-permissions/mirror-parent-warning
  (:doc "an approval cannot skip a parent-activity warning that is still owed"
   :quiet t)
  (niwa-wsp-test--with-mirror
    (let ((parent (generate-new-buffer " *niwa-wsp-parent*"))
          result)
      (unwind-protect
          (progn
            (setq room (niwa-wsp-test--chat-room chat))
            (with-current-buffer worker
              (setq-local niwa-side-conversation--parent-buffer parent))
            (niwa-wsp-test--request
             worker (list :kind 'bash :command "printf 'mutate'" :mutation-p t
                          :data-buffer worker)
             (lambda (o) (setq result o)))
            (let ((id (plist-get (car (niwa-wsp-test--frames sent 3 "ui-request"))
                                 :reqId)))
              ;; The parent became active after the card was shown.
              (with-current-buffer parent
                (setq-local niwa--current-request 'active))
              (niwa-collaboration--dispatch-frame
               room 3 (list :t "ui-response" :reqId id :option 0))
              (should-not result)
              (should (string-search
                       "Parent activity changed"
                       (plist-get (car (last (niwa-wsp-test--frames
                                              sent 3 "notice")))
                                  :message)))
              (let ((update (car (last (niwa-wsp-test--frames
                                        sent 3 "ui-request")))))
                (should (equal id (plist-get update :reqId)))
                (should (string-search "parent request is still active"
                                       (plist-get update :body))))
              (niwa-collaboration--dispatch-frame
               room 3 (list :t "ui-response" :reqId id :option 0))
              (should (eq result 'allow-once))))
        (kill-buffer parent)))))

(provide 'test-niwa-workspace-permissions)
;;; test-niwa-workspace-permissions.el ends here
