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
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-transport)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-workspace-inbox-test-support"))
(require 'niwa-workspace-permissions)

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

(provide 'test-niwa-workspace-permissions)
;;; test-niwa-workspace-permissions.el ends here
