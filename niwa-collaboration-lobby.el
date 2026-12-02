;;; niwa-collaboration-lobby.el --- Collaboration lobby -*- lexical-binding: t; -*-

;;; Commentary:

;; Owns the per-workspace lobby: one bookmarkable browser room that lists
;; the workspace's live and saved sessions, opens one into its own shared
;; room, creates new ones, and deletes saved ones.
;;
;; A lobby is a room bound to a workspace rather than to a session.  Its
;; credentials persist in the workspace state directory, so its links
;; survive Emacs restarts; every session room it hands out keeps the
;; ordinary share lifetime.  A lobby also runs until it is stopped: the
;; roots of running lobbies are recorded in `niwa-user-dir', and
;; `niwa-collaboration-lobby-restore', which `niwa-install' runs
;; once startup is done, restarts them in the next Emacs.
;;
;; Link tiers keep their meaning: a view link lists sessions, a full link
;; also opens them and works with the project files
;; (`niwa-collaboration-files'), and an owner link also creates and
;; deletes sessions.  A guest is always handed a session room at its
;; own tier.
;;
;; Guest frames arrive while nobody may be at the keyboard, so lobby work
;; runs with `inhibit-interaction': a step that would ask in Emacs is
;; refused to the guest instead of waiting for an answer.

;;; Code:

(require 'cl-lib)
(require 'niwa-collaboration)
(require 'niwa-notice-actions)
(require 'niwa-permission-mode)
(require 'niwa-workspace)
(require 'niwa-utilities)

;; `niwa-collaboration-host'
(declare-function niwa-collaboration-host-start "niwa-collaboration-host" ())
(autoload 'niwa-collaboration-host-start "niwa-collaboration-host")

;; `niwa-chat'
(declare-function niwa--workspace-sessions "niwa-chat" (workspace))
(autoload 'niwa--workspace-sessions "niwa-chat")

;; `niwa-collaboration-guest'
(declare-function niwa-collaboration--admit-hello
                  "niwa-collaboration-guest" (room peer frame))
(declare-function niwa-collaboration--announce-lobby
                  "niwa-collaboration-guest" (workspace))
(declare-function niwa-collaboration--dispatch-shared-frame
                  "niwa-collaboration-guest" (room peer frame root))
(declare-function niwa-collaboration--guard-guest-frame
                  "niwa-collaboration-guest" (room peer frame dispatch))
(declare-function niwa-collaboration--handle-push-subscription
                  "niwa-collaboration-guest" (room peer frame &optional persist))
(declare-function niwa-collaboration--push-endpoint-p
                  "niwa-collaboration-guest" (value))
(declare-function niwa-collaboration--push-guests
                  "niwa-collaboration-guest" (room guest-ids))
(declare-function niwa-collaboration--restore-push-subscriptions
                  "niwa-collaboration-guest" (room))
(declare-function niwa-collaboration--model-labels
                  "niwa-collaboration-guest" ())
(declare-function niwa-collaboration--project-name
                  "niwa-collaboration-guest" (workspace))
(declare-function niwa-collaboration--request-id-p
                  "niwa-collaboration-guest" (value))
(declare-function niwa-collaboration--workspace-key
                  "niwa-collaboration-guest" (room))
(autoload 'niwa-collaboration--admit-hello "niwa-collaboration-guest")
;; Loading it loads the shared frame handlers too, so a frame from a peer
;; the lobby never admitted still finds them.
(autoload 'niwa-collaboration--dispatch-shared-frame
  "niwa-collaboration-guest")
(autoload 'niwa-collaboration--guard-guest-frame
  "niwa-collaboration-guest")
(autoload 'niwa-collaboration--model-labels "niwa-collaboration-guest")
(autoload 'niwa-collaboration--request-id-p "niwa-collaboration-guest")
(autoload 'niwa-collaboration--workspace-key "niwa-collaboration-guest")

;; `niwa-collaboration-owner'
(declare-function niwa-collaboration--owner "niwa-collaboration-owner" (room peer))

;; `niwa-collaboration-presence'
(declare-function niwa-collaboration-presence-publish
                  "niwa-collaboration-presence" (room))

;; `niwa-collaboration-share'
(declare-function niwa-collaboration-share-dismiss
                  "niwa-collaboration-share" (room))
(declare-function niwa-collaboration-share-present
                  "niwa-collaboration-share" (room))
(autoload 'niwa-collaboration-share-dismiss "niwa-collaboration-share")
(autoload 'niwa-collaboration-share-present "niwa-collaboration-share")

;; `niwa-collaboration-wake-ups'
(declare-function niwa-collaboration--schedule-time-fields "niwa-collaboration-wake-ups" (due now))
(autoload 'niwa-collaboration--schedule-time-fields "niwa-collaboration-wake-ups")

;; `niwa-collaboration-transport'
(declare-function niwa-collaboration--transport-open
                  "niwa-collaboration-transport" (url key &rest callbacks))
(declare-function niwa-collaboration--transport-open-p
                  "niwa-collaboration-transport" (transport))
(declare-function niwa-collaboration--transport-send
                  "niwa-collaboration-transport" (transport peer frame))
(declare-function niwa-collaboration--transport-stop
                  "niwa-collaboration-transport" (transport))
(autoload 'niwa-collaboration--transport-open "niwa-collaboration-transport")
(autoload 'niwa-collaboration--transport-open-p "niwa-collaboration-transport")
(autoload 'niwa-collaboration--transport-send "niwa-collaboration-transport")
(autoload 'niwa-collaboration--transport-stop "niwa-collaboration-transport")

;; `niwa-collaboration-files'
(declare-function niwa-collaboration-files-handle-get
                  "niwa-collaboration-files" (owner peer frame root))
(declare-function niwa-collaboration-files-handle-list
                  "niwa-collaboration-files" (owner peer frame root))
(declare-function niwa-collaboration-files-handle-remove
                  "niwa-collaboration-files" (owner peer frame root))

;; `niwa-dispatcher'
(defvar niwa-dispatcher-lobby-changed-hook)
(defvar niwa-dispatcher-lobby-snapshot)

;; `niwa-interaction-prompt'
(declare-function niwa--prompt--data-buffer "niwa-interaction-prompt" (&optional buffer))
(defvar niwa-interaction-prompt-first-announced-hook)

(defcustom niwa-collaboration-host-display-name nil
  "Display name in owner lobbies and the host overview, or nil for the system name."
  :type '(choice (const nil) string)
  :group 'niwa)

(defun niwa-collaboration-host-display-label ()
  "Return the display label without changing host or workspace identity."
  (or (default-value 'niwa-collaboration-host-display-name) (system-name)))
(defvar niwa-interaction-prompt-settled-hook)

;; `niwa-schedule'
(declare-function niwa-schedule-format-time "niwa-schedule" (seconds))
(declare-function niwa-schedule-job-run-time "niwa-schedule" (job))
(declare-function niwa-schedule-latest-late-delivery "niwa-schedule" (session))
(declare-function niwa-schedule-now "niwa-schedule" ())
(declare-function niwa-schedule-overview-late-delivery "niwa-schedule" (receipt))
(declare-function niwa-schedule-pending-snapshot "niwa-schedule" (workspace &optional session-id))
(declare-function niwa-schedule-timing-label "niwa-schedule" (timing))
(defvar niwa-schedule-late-delivery-hook)
(defvar niwa-schedule-pending-changed-functions)
(autoload 'niwa-schedule-format-time "niwa-schedule")
(autoload 'niwa-schedule-job-run-time "niwa-schedule")
(autoload 'niwa-schedule-latest-late-delivery "niwa-schedule")
(autoload 'niwa-schedule-overview-late-delivery "niwa-schedule")
(autoload 'niwa-schedule-pending-snapshot "niwa-schedule")
(autoload 'niwa-schedule-timing-label "niwa-schedule")

;; `niwa-session-naming'
(declare-function niwa-session-naming-rename "niwa-session-naming" (session buffer name &optional current-p))
(defvar niwa-session-naming-renamed-hook)
(autoload 'niwa-session-naming-rename "niwa-session-naming")

;; `niwa-session-catalog'
(declare-function niwa-session-persistence-delete
                  "niwa-session-catalog" (workspace save-path))
(declare-function niwa-session-persistence-list-sessions
                  "niwa-session-catalog" (workspace &optional cached observe-sidecar))
(declare-function niwa-session-persistence-parse-iso-time
                  "niwa-session-catalog" (str))
(declare-function niwa-session-persistence-without-dedicated
                  "niwa-session-catalog" (workspace entries))

;; `niwa-session-persistence'
(declare-function niwa-session-persistence-restore
                  "niwa-session-persistence"
                  (session-dir &optional lifecycle-source session-override
                               workspace))

;; `niwa-turn'
(declare-function niwa-turn-busy-p "niwa-turn" (&optional buffer))
(autoload 'niwa-turn-busy-p "niwa-turn")
(autoload 'niwa-session-persistence-delete "niwa-session-catalog")
(autoload 'niwa-session-persistence-without-dedicated
  "niwa-session-catalog")
(autoload 'niwa-session-persistence-list-sessions
  "niwa-session-catalog")
(autoload 'niwa-session-persistence-restore "niwa-session-persistence")
(autoload 'niwa-session-persistence-parse-iso-time "niwa-session-catalog")

;; `niwa-sleep'
(declare-function niwa-sleep-update "niwa-sleep" (&rest _))
(autoload 'niwa-sleep-update "niwa-sleep")

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule-legacy-acp-p "niwa-workspace-schedule" (schedule))
(declare-function niwa-workspace-schedule-list "niwa-workspace-schedule" (workspace &optional strict))
(defvar niwa-workspace-schedule-changed-functions)
(autoload 'niwa-workspace-schedule-list "niwa-workspace-schedule")

;; `niwa-workspace-schedule-runs'
(declare-function niwa-workspace-schedule-set-paused "niwa-workspace-schedule-runs"
                  (workspace id paused))
(autoload 'niwa-workspace-schedule-set-paused "niwa-workspace-schedule-runs")


;;
;;; Credentials

(defconst niwa-collaboration-lobby--max-sessions 200
  "Most sessions one lobby frame lists, newest first.")

(defconst niwa-collaboration-lobby--max-preview-chars 160
  "Longest prompt preview one lobby row carries.")

(defvar niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal)
  "Live lobbies, keyed by their workspace root.")

(defun niwa-collaboration-lobby--credentials-path (workspace)
  "Return the file holding WORKSPACE's lobby credentials."
  (file-name-concat (niwa-workspace-state-dir workspace) "lobby"))

(defun niwa-collaboration-lobby--read-credentials (path)
  "Return the valid lobby credentials stored at PATH, or nil.
The result is a plist of `:room-id' and the unibyte `:key',
`:write-token' and `:owner-token'."
  (niwa-collaboration--read-credentials path t))

(defun niwa-collaboration-lobby--credentials (workspace &optional rotate)
  "Return WORKSPACE's lobby credentials, creating them when needed.
Missing or unreadable credentials are generated and stored, readable
only by this user.  ROTATE replaces stored ones, which revokes every
link made from them."
  (niwa-collaboration--credentials (niwa-collaboration-lobby--credentials-path workspace) t rotate))


;;
;;; Running across restarts

(defconst niwa-collaboration-lobby--push-limit 64
  "Maximum subscriptions per room, as in the relay's maxPushSubscriptions.")

(define-error 'niwa-collaboration-lobby-push-refused "Lobby push refused")

(defun niwa-collaboration-lobby--push-path (workspace room-id)
  "Return WORKSPACE's private endpoint store for the credential generation ROOM-ID."
  (file-name-concat (niwa-workspace-state-dir workspace)
                    (concat "lobby-push-" room-id ".json")))

(defun niwa-collaboration-lobby--load-push (path)
  "Read validated subscriptions from PATH; never silently replace damaged state."
  (let ((subscriptions (make-hash-table :test #'equal)))
    (when-let* ((attrs (file-attributes path)))
      (unless (and (file-regular-p path) (not (file-attribute-type attrs))
                   (= 1 (file-attribute-link-number attrs)))
        (error "Unsafe lobby subscription file"))
      (with-temp-buffer
        ;; 64 IDs and double-escaped 2 KiB endpoints fit in 300 KiB.
        (unless (<= (file-attribute-size attrs) (* 300 1024))
          (error "Oversized lobby subscription file"))
        (let ((coding-system-for-read 'utf-8-unix))
          (insert-file-contents path nil 0 (* 300 1024)))
        (let ((endpoints (json-parse-buffer :false-object :json-false)))
          (unless (and (hash-table-p endpoints)
                       (<= (hash-table-count endpoints) niwa-collaboration-lobby--push-limit)
                       (progn (skip-chars-forward " \t\r\n") (eobp)))
            (error "Invalid lobby subscription file"))
          (maphash (lambda (id value)
                     (let* ((object (hash-table-p value))
                            (endpoint (if object (gethash "endpoint" value) value))
                            (owner (if object (gethash "owner" value) :json-false)))
                       (unless (and (niwa-collaboration--sanitize-guest-id id)
                                    (niwa-collaboration--push-endpoint-p endpoint)
                                    (memq owner '(t :json-false)))
                         (error "Invalid stored lobby subscription"))
                       (puthash id (list :endpoint endpoint :writable t :owner (eq owner t))
                                subscriptions)))
                   endpoints))))
    subscriptions))

(defun niwa-collaboration-lobby--restore-push (workspace room-id)
  "Load ROOM-ID's subscriptions without making WORKSPACE's lobby depend on them.
If its damaged file cannot be quarantined privately, nil disables mutations."
  (let ((path (niwa-collaboration-lobby--push-path workspace room-id)))
    (condition-case nil
        (niwa-collaboration-lobby--load-push path)
      (error
       (let ((saved
              (ignore-errors
                (when (and (file-regular-p path) (not (file-symlink-p path))
                           (= 1 (file-attribute-link-number (file-attributes path))))
                  (let ((backup (make-temp-name (concat path ".damaged-"))))
                    (set-file-modes path #o600)
                    (rename-file path backup nil)
                    backup)))))
         (niwa-diagnostic-warning
          (niwa-workspace-root workspace) 'niwa
          (if saved
              (format "Lobby subscriptions quarantined at %s; devices can re-enroll" saved)
            (format "Cannot safely quarantine %s; lobby subscriptions disabled until repaired" path)))
         (and saved (make-hash-table :test #'equal)))))))

(defun niwa-collaboration-lobby--persist-push (lobby id subscription)
  "Store ID's new SUBSCRIPTION (nil to remove it) before changing live LOBBY."
  (let* ((subscriptions (or (plist-get lobby :push-guests)
                            (signal 'niwa-collaboration-lobby-push-refused
                                    '("Lobby notifications are unavailable; ask the host to repair them."))))
         (current (gethash id subscriptions)))
    (unless (equal subscription current)
      (when (and subscription (not current)
                 (>= (hash-table-count subscriptions) niwa-collaboration-lobby--push-limit))
        (signal 'niwa-collaboration-lobby-push-refused
                '("Lobby notifications are full; unsubscribe another device and try again.")))
      (let ((endpoints (make-hash-table :test #'equal)))
        (maphash (lambda (key value)
                   (unless (equal key id)
                     (puthash key (niwa-collaboration-lobby--encode-subscription value) endpoints)))
                 subscriptions)
        (when subscription
          (puthash id (niwa-collaboration-lobby--encode-subscription subscription) endpoints))
        (niwa--write-file-atomically
         (niwa-collaboration-lobby--push-path (plist-get lobby :workspace)
                                                 (plist-get lobby :room-id))
         (json-serialize endpoints :false-object :json-false) 'utf-8-unix #o600)))))

(defun niwa-collaboration-lobby--encode-subscription (subscription)
  "Return the JSON representation of SUBSCRIPTION."
  (list :endpoint (plist-get subscription :endpoint)
        :owner (if (plist-get subscription :owner) t :json-false)))

(defun niwa-collaboration-lobby--intent-path ()
  "Return the file listing the roots whose lobbies run until stopped."
  (file-name-concat niwa-user-dir "lobbies.eld"))

(defun niwa-collaboration-host--intent-path ()
  "Return the marker for restoring the host link on startup."
  (file-name-concat niwa-user-dir "host-link-enabled"))

(defun niwa-collaboration-lobby--intended ()
  "Return the workspace roots whose lobbies should be running.
An unreadable or malformed record yields nil."
  (niwa-collaboration--recorded-roots (niwa-collaboration-lobby--intent-path)))

(defun niwa-collaboration-lobby--set-intended (root running &optional required)
  "Record whether the lobby of workspace ROOT is RUNNING.
A recorded lobby is restarted when Emacs next starts.  With REQUIRED,
signal a record failure instead of only warning about it."
  (niwa-collaboration--record-root
   (niwa-collaboration-lobby--intent-path) root running "lobby" required))

(defun niwa-collaboration-lobby-push-owner-notice ()
  "Wake owner devices through their own lobbies, restoring intended lobbies."
  (niwa-collaboration-lobby-restore)
  (maphash (lambda (_root lobby) (niwa-collaboration-lobby--wake-owner-devices lobby))
           niwa-collaboration-lobby--lobbies))

(defun niwa-collaboration-lobby--owner-push-targets (lobby)
  "Return LOBBY's verified owner targets as (guest-id . endpoint) pairs."
  (let (targets)
    (when-let* ((subscriptions (plist-get lobby :push-guests)))
      (maphash (lambda (id subscription)
                 (let ((endpoint (plist-get subscription :endpoint)))
                   (when (and (eq t (plist-get subscription :owner))
                              (not (rassoc endpoint targets)))
                     (push (cons id endpoint) targets))))
               subscriptions))
    targets))

(defun niwa-collaboration-lobby--wake-owner-devices (lobby)
  "Request a content-free wake to LOBBY's owner devices once it can send."
  (let ((ids (mapcar #'car (niwa-collaboration-lobby--owner-push-targets lobby))))
    (plist-put lobby :owner-wake-pending
               (and ids (not (niwa-collaboration--push-guests lobby ids))))))

(defun niwa-collaboration-lobby--push-card (workspace card)
  "Wake verified owners in WORKSPACE's lobby for CARD.
CARD is a prompt overlay or permission queue settled cell.
Reserve the selected ids and endpoints even if the wake must wait for
reconnect, so the session room does not also wake the same devices."
  (when-let* ((niwa-collaboration-remote-interactions)
              (workspace)
              (lobby (niwa-collaboration-lobby--find workspace))
              (targets (niwa-collaboration-lobby--owner-push-targets lobby))
              (ids (mapcar #'car targets)))
    (unless (niwa-collaboration--push-guests lobby ids)
      (push (cons card targets) (plist-get lobby :card-wakes)))
    (append ids (mapcar #'cdr targets))))

(defun niwa-collaboration-lobby--forget-card (card)
  "Drop any pending lobby wake for settled CARD."
  (maphash (lambda (_root lobby)
             (when-let* ((pending (plist-get lobby :card-wakes)))
               (setf (plist-get lobby :card-wakes) (assq-delete-all card pending))))
           niwa-collaboration-lobby--lobbies))

(defun niwa-collaboration-lobby--retry-card-wakes (lobby)
  "Send LOBBY's known-unsent wakes to their still-verified targets."
  (dolist (wake (plist-get lobby :card-wakes))
    (let* ((card (car wake))
           (ids (when (and niwa-collaboration-remote-interactions
                           (if (overlayp card)
                               (and (overlay-buffer card)
                                    (not (overlay-get card 'niwa-settled))
                                    (niwa-collaboration--remote-answerable-p
                                     (overlay-get card 'niwa--remote) t))
                             (not (or (car card) (cdr card)))))
                  (cl-loop for (id . endpoint) in (cdr wake)
                           for sub = (gethash id (plist-get lobby :push-guests))
                           when (and (eq t (plist-get sub :owner))
                                     (equal endpoint (plist-get sub :endpoint)))
                           collect id))))
      (when (or (null ids) (niwa-collaboration--push-guests lobby ids))
        (when (and (null ids) (overlayp card))
          (when-let* ((key (overlay-get card 'niwa-lobby-wake-key)))
            (setcar key nil)))
        (setf (plist-get lobby :card-wakes) (delq wake (plist-get lobby :card-wakes)))))))

(defun niwa-collaboration-lobby--wake-prompt (overlay)
  "Wake the lobby of a new, remotely answerable prompt OVERLAY."
  (when-let* (((not (overlay-get overlay 'niwa-permission-queued)))
              ((> (hash-table-count niwa-collaboration-lobby--lobbies) 0))
              ((niwa-collaboration--remote-answerable-p
                (overlay-get overlay 'niwa--remote) t))
              (buffer (overlay-buffer overlay))
              (data (niwa--prompt--data-buffer buffer))
              (session (buffer-local-value 'niwa--session data)))
    (let* ((workspace (niwa-session-workspace session))
           (key (overlay-get overlay 'niwa-lobby-wake-key))
           (previous (car key))
           (ids (if previous (overlay-get previous 'niwa-lobby-woken)
                  (niwa-collaboration-lobby--push-card workspace overlay))))
      (when-let* ((previous)
                  (lobby (niwa-collaboration-lobby--find workspace))
                  (wake (assq previous (plist-get lobby :card-wakes))))
        (setcar wake overlay))
      (overlay-put overlay 'niwa-lobby-woken ids)
      (when (and key ids) (setcar key overlay)))))

(add-hook 'niwa-interaction-prompt-first-announced-hook
          #'niwa-collaboration-lobby--wake-prompt)
(add-hook 'niwa-interaction-prompt-settled-hook
          #'niwa-collaboration-lobby--forget-card)

(defun niwa-collaboration-lobby-restore ()
  "Restart recorded lobbies and the host overview, if enabled.
Stopping a lobby is what ends it, so a lobby still running at exit
comes back with its links.  A lobby that cannot start is reported as a
warning and stays recorded for the next start, unless its directory is
gone, in which case it is forgotten."
  (dolist (root (niwa-collaboration-lobby--intended))
    (unless (gethash root niwa-collaboration-lobby--lobbies)
      (condition-case err
          (let ((inhibit-interaction t))
            (if (not (file-directory-p root))
                (progn
                  (niwa-collaboration-lobby--set-intended root nil)
                  (niwa-diagnostic-warning
                   root 'niwa (format "Lobby of %s forgotten: the directory is gone"
                                     root)))
              (niwa-collaboration-lobby-start root)))
        (error
         (niwa-diagnostic-warning
          root 'niwa
          (format (concat "Lobby of %s not restarted: %s "
                          "(/collab lobby stop there ends the retries)")
                  root (error-message-string err)))))))
  (when (file-exists-p (niwa-collaboration-host--intent-path))
    (condition-case err
        (niwa-collaboration-host-start)
      (error
       (niwa-diagnostic-warning 'global 'niwa
                                (format "Host link not restarted: %s" (error-message-string err)))))))


;;
;;; Listing

(defun niwa-collaboration-lobby--preview (summary)
  "Return SUMMARY's bounded prompt preview, or nil."
  (when-let* ((text (or (plist-get summary :latest-user-message)
                        (plist-get summary :first-user-message)))
              ((stringp text)))
    (truncate-string-to-width
     (string-trim (replace-regexp-in-string "[[:space:]]+" " " text))
     niwa-collaboration-lobby--max-preview-chars nil nil "…")))

(defun niwa-collaboration-lobby--updated (summary)
  "Return SUMMARY's last update in seconds since the epoch, or nil."
  (when-let* ((time (niwa-session-persistence-parse-iso-time
                     (plist-get summary :updated-at))))
    (truncate (float-time time))))

(defun niwa-collaboration-lobby--live-sessions (workspace)
  "Return WORKSPACE's listed live root sessions as (ID NAME . BUFFER) entries.
Dedicated artifact conversations are reached only through their artifact."
  (let (live)
    (pcase-dolist (`(,name . ,buffer) (niwa--workspace-sessions workspace))
      (when-let* ((session (buffer-local-value 'niwa--session buffer))
                  ((not (niwa-session-dedicated-artifact session)))
                  (id (niwa-session-session-id session)))
        (push (cons id (cons name buffer)) live)))
    (nreverse live)))

(defvar niwa-turn-user-ended-p nil)
(defvar-local niwa-collaboration-lobby--row-timer nil)
(defvar niwa-side-conversation--side-buffer nil)
(defvar niwa-view-interaction-changed-hook)
(defvar niwa-interaction-prompt-created-hook)
(defvar niwa-execution-state-change-hook)
(declare-function niwa-view-interaction-prompt-overlays "niwa-view-interaction" (view))
(declare-function niwa-execution-working-p "niwa-execution" (&optional session))
(declare-function niwa-collaboration--remote-answerable-p "niwa-collaboration" (remote owner))

(defun niwa-collaboration-lobby--row-state (buffer)
  "Return (FULL . OWNER) lobby states from live root BUFFER."
  (when-let* ((session (and (buffer-live-p buffer)
                            (buffer-local-value 'niwa--session buffer))))
    (with-current-buffer buffer
      (let* ((side (and (buffer-live-p niwa-side-conversation--side-buffer)
                        niwa-side-conversation--side-buffer))
             (work-buffers
              (cons buffer (cons side (mapcar (lambda (entry)
                                                (niwa-agent-record-conversation-buffer (cdr entry)))
                                              (niwa-session-agent-registry session)))))
             (fallback (cond ((or (seq-some (lambda (buf)
                                              (and (buffer-live-p buf)
                                                   (buffer-local-value 'niwa--current-request buf)))
                                            work-buffers)
                                   (and (fboundp 'niwa-execution-working-p)
                                        (niwa-execution-working-p session)))
                              "working")
                             (niwa-turn-user-ended-p "finished")))
             full owner host)
        (when (fboundp 'niwa-view-interaction-prompt-overlays)
          (dolist (buf (list buffer side))
            (when buf
              (dolist (overlay (niwa-view-interaction-prompt-overlays
                                (buffer-local-value 'niwa--view-buffer buf)))
                (let ((remote (overlay-get overlay 'niwa--remote)))
                  (unless (plist-get remote :informational)
                    (if (and remote (niwa-collaboration--remote-answerable-p remote t))
                        (setq owner t
                              full (or full (niwa-collaboration--remote-answerable-p remote nil)))
                      (setq host t))))))))
        (cons (if full "needs-you" fallback)
              (cond (owner "needs-you") (host "needs-emacs") (t fallback)))))))

(defun niwa-collaboration-lobby--rows (workspace &optional late-deliveries buffers)
  "Return WORKSPACE's session rows for the lobby, newest first.
Live sessions that were never saved lead; saved ones follow in their
own order, marked live or shared when they are open here.  A row's
`:updated' is in seconds since the epoch.
Fill optional LATE-DELIVERIES with confirmed receipts by session ID,
and optional BUFFERS with live buffers by session ID."
  (let* ((live (niwa-collaboration-lobby--live-sessions workspace))
         (saved (niwa-session-persistence-without-dedicated
                 workspace (niwa-session-persistence-list-sessions workspace)))
         (saved-ids (mapcar (lambda (entry)
                              (plist-get (plist-get entry :summary)
                                         :session-id))
                            saved))
         (row (lambda (id name updated preview)
                (let ((buffer (cddr (assoc id live))))
                  (when (and buffer buffers) (puthash id buffer buffers))
                  (list :id id :name (or name "Untitled")
                        :updated updated :preview preview
                        :live (if buffer t :json-false)
                        :shared (if (niwa-collaboration--room-for-buffer
                                     buffer)
                                    t :json-false))))))
    (append
     (cl-loop for (id name . buffer) in live
              unless (member id saved-ids)
              collect (progn
                        (when-let* ((late-deliveries)
                                    (receipt (niwa-schedule-latest-late-delivery
                                              (buffer-local-value 'niwa--session buffer))))
                          (puthash id receipt late-deliveries))
                        (funcall row id name nil nil)))
     (cl-loop for entry in saved
              for summary = (plist-get entry :summary)
              for id = (plist-get summary :session-id)
              for receipt = (and late-deliveries (plist-get summary :latest-late-delivery))
              when (and (stringp id) receipt)
              do (puthash id receipt late-deliveries)
              when (stringp id)
              collect (funcall row id
                               (or (cadr (assoc id live))
                                   (plist-get summary :session-name))
                               (niwa-collaboration-lobby--updated summary)
                               (niwa-collaboration-lobby--preview
                                summary))))))

(defun niwa-collaboration-lobby--frame (lobby rows)
  "Return LOBBY's session listing frame from ROWS."
  (list :t "lobby"
        :project (plist-get lobby :project)
        :workspace (niwa-collaboration--workspace-key lobby)
        :sessions (vconcat (seq-take rows niwa-collaboration-lobby--max-sessions))
        :omitted (max 0 (- (length rows) niwa-collaboration-lobby--max-sessions))
        :timeZone (niwa-host-time-zone)))

(defun niwa-collaboration-lobby--wake-up (workspace id)
  "Return the public pending wake-up summary for session ID of WORKSPACE."
  (when-let* ((entries (niwa-schedule-pending-snapshot workspace id))
              (due (plist-get (car entries) :due)))
    (list :due (niwa-schedule-format-time due)
          :label (format-time-string
                  (if (= (time-to-days due) (time-to-days (niwa-schedule-now)))
                      "%H:%M" "%-d %b %H:%M") due)
          :count (length entries))))

(defun niwa-collaboration-lobby--listing-with-state (frame states select)
  "Add to FRAME the row STATES projected by SELECT."
  (plist-put (copy-sequence frame) :sessions
             (vconcat
              (cl-loop for row across (plist-get frame :sessions)
                       for state = (funcall select (gethash (plist-get row :id) states))
                       collect (if state (append row (list :state state)) row)))))

(defun niwa-collaboration-lobby--listings (lobby)
  "Return LOBBY's (VIEW FULL OWNER) listings from one store snapshot."
  (let* ((workspace (plist-get lobby :workspace))
         (late-deliveries (make-hash-table :test #'equal))
         (buffers (make-hash-table :test #'equal))
         (states (make-hash-table :test #'equal))
         (frame (niwa-collaboration-lobby--frame
                 lobby (niwa-collaboration-lobby--rows workspace late-deliveries buffers)))
         (writable-frame
          (plist-put (copy-sequence frame) :sessions
                     (vconcat
                      (cl-loop for row across (plist-get frame :sessions)
                               for id = (plist-get row :id)
                               for wake-up = (niwa-collaboration-lobby--wake-up workspace id)
                               for receipt = (gethash id late-deliveries)
                               for late-delivery = (and receipt (niwa-schedule-overview-late-delivery receipt))
                               collect (append row (when wake-up (list :wakeUp wake-up))
                                               (list :lateDelivery late-delivery))))))
         view writable owner owner-frame)
    ;; A row patch needs the last receipt, not another scan of saved sessions.
    (plist-put lobby :late-deliveries late-deliveries)
    (condition-case err
        (progn
          (dolist (job (niwa-workspace-schedule-list workspace))
            (let* ((outcome (plist-get job :last-outcome))
                   (timing (plist-get job :timing))
                   (run-time (niwa-schedule-job-run-time job))
                   (expires (plist-get job :expires-at))
                   (reason (unless (plist-get job :event) (plist-get job :pause-reason)))
                   (row (append (list :id (plist-get job :id))
                                (if-let* ((event (niwa-workspace-schedule-event-trigger-label job)))
                                    (list :eventTrigger event)
                                  (list :timing (niwa-schedule-timing-label timing)))
                                (list :status (symbol-name (plist-get job :status)))
                                (when (niwa-workspace-schedule-legacy-acp-p job) (list :legacyAcp t))
                                (when run-time
                                  (list (if (eq (plist-get timing :kind) 'once) :onceAt :nextRun)
                                        (niwa-schedule-format-time run-time)))
                                (when expires (list :expiresAt (niwa-schedule-format-time expires)))
                                (when (memq outcome '(done skipped expired failed))
                                  (list :lastOutcome (symbol-name outcome)))))
                   (named (append row (list :name (plist-get job :name)))))
              (push row view)
              (push named writable)
              (push (if (stringp reason) (append named (list :pauseReason reason)) named) owner)))
          (setq frame (append frame (list :schedules (vconcat (nreverse view))))
                owner-frame (append writable-frame (list :schedules (vconcat (nreverse owner))))
                writable-frame (append writable-frame (list :schedules (vconcat (nreverse writable))))))
      (error
       (niwa--warn-once (plist-get lobby :directory) 'lobby-schedule-listing
                        "Could not list lobby schedules: %s" (error-message-string err))))
    ;; A schedule read can deliver a newer turn patch before the listing is sent.
    (seq-doseq (row (plist-get frame :sessions))
      (when-let* ((id (plist-get row :id))
                  (buffer (gethash id buffers))
                  ((buffer-live-p buffer)))
        (puthash id (niwa-collaboration-lobby--row-state buffer) states)
        (with-current-buffer buffer
          (add-hook 'kill-buffer-hook #'niwa-collaboration-lobby--session-closing nil t))))
    (list frame
          (niwa-collaboration-lobby--listing-with-state writable-frame states #'car)
          (niwa-collaboration-lobby--listing-with-state (or owner-frame writable-frame) states #'cdr))))

(defun niwa-collaboration-lobby--publish-schedules (lobby &optional peer)
  "Send just LOBBY's active schedule times to subscribed PEER or all subscribers."
  (when-let* ((subscribers (plist-get lobby :schedule-guests))
              ((> (hash-table-count subscribers) 0)))
    (let* ((workspace (plist-get lobby :workspace))
           (key (niwa-collaboration--workspace-key lobby))
           (now (niwa-schedule-now)) view writable)
      (condition-case err
          ;; Admission can precede scheduler restore.  Changes already have a fresh snapshot.
          (dolist (job (if peer (seq-filter (lambda (j) (and (eq 'active (plist-get j :status))
                                                           (plist-get j :due)))
                                           (niwa-workspace-schedule-list workspace))
                         (niwa-schedule-pending-snapshot workspace)))
            (let ((row (niwa-collaboration--schedule-time-fields (plist-get job :due) now)))
              (push row view)
              (push (append row (list :name (plist-get job :name))) writable)))
        (error (setq view nil writable nil)
               (niwa--warn-once (plist-get lobby :directory) 'lobby-schedule-listing
                                "Could not list lobby schedules: %s" (error-message-string err))))
      (setq view (vconcat (nreverse view)) writable (vconcat (nreverse writable)))
      (cl-flet ((send (id guest)
                  (niwa-collaboration--send-guarded
                   lobby id (list :t "workspace-schedules" :workspace key
                                  :records (if (plist-get guest :writable) writable view)))))
        (if peer (send peer (gethash peer subscribers)) (maphash #'send subscribers))))))

(defun niwa-collaboration-lobby--schedule-action (lobby peer frame)
  "Apply FRAME's pause or resume request for an admitted owner PEER of LOBBY."
  (when-let* ((guest (niwa-collaboration--guest lobby peer))
              (req (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p req)))
    (let* ((ws (plist-get lobby :workspace))
           (id (plist-get frame :id))
           (action (plist-get frame :action))
           (case-fold-search nil)
           (failure
            (cond
             ((not (plist-get guest :owner)) "Only an owner link can change schedules")
             ((not (and (member action '("pause" "resume")) (stringp id) (= 8 (length id))
                        (string-match-p "\\`s-[0-9a-f]\\{6\\}\\'" id))) "Invalid schedule action")
             (t
              (condition-case err
                  (if (seq-find (lambda (job) (equal id (plist-get job :id)))
                                (niwa-workspace-schedule-list ws))
                      (progn (niwa-workspace-schedule-set-paused ws id (equal action "pause")) nil)
                    "No such schedule")
                (error
                 (niwa-diagnostic-warning
                  (plist-get lobby :directory) 'niwa
                  (format "Could not %s schedule %s: %s" action id (error-message-string err)))
                 "Schedule could not be changed"))))))
      (niwa-collaboration--transport-send
       (plist-get lobby :transport) peer
       (append (list :t "schedule-action" :reqId req)
               (if failure (list :ok :json-false :message failure) (list :ok t)))))))

(defun niwa-collaboration-lobby--dispatcher-fields (lobby)
  "Project the cached dispatcher snapshot for an owner of LOBBY."
  (let ((snapshot (bound-and-true-p niwa-dispatcher-lobby-snapshot))
        (root (directory-file-name (plist-get lobby :directory))))
    (list :gateway (plist-get snapshot :gateway)
          :threadCounts (when-let* ((counts (plist-get snapshot :counts)))
                          (vconcat (cl-loop for (key . row) across counts
                                           when (equal root (car key)) collect row))))))

(defun niwa-collaboration-lobby--notice-row (notice can-open)
  "Project NOTICE for an owner; CAN-OPEN allows opening it in the browser."
  (list :id (plist-get notice :id)
        :createdAt (niwa-schedule-format-time (plist-get notice :created-at))
        :causes
        (vconcat
         (cl-loop for cause in (plist-get notice :causes)
                  for actions = (niwa-notice-cause-actions cause notice)
                  collect (list :key (and actions (plist-get cause :key))
                                :text (plist-get cause :text)
                                :changeRequestUrl (and actions (niwa-notice-cause-change-request-url cause))
                                :actions (vconcat
                                          (mapcar (lambda (action)
                                                    (if (and (eq action 'open) (not can-open))
                                                        "open-in-emacs"
                                                      (symbol-name action)))
                                                  actions)))))))

(defun niwa-collaboration-lobby--send-notices (lobby peer &optional host-roots)
  "Send owner PEER the unseen notices scoped to LOBBY.
For a host overview, HOST-ROOTS is a vector of roots that can be opened;
the snapshot includes unseen notices across all workspaces."
  (when (niwa-collaboration--owner lobby peer)
    (niwa-collaboration--transport-send
     (plist-get lobby :transport) peer
     (list :t "owner-notices" :timeZone (niwa-host-time-zone) :groups
           (vconcat
            (cl-loop with root = (unless host-roots (plist-get lobby :directory))
                     for (workspace . notices) in (niwa-notice-groups nil root)
                     for can-open = (or (not host-roots) (seq-contains-p host-roots workspace))
                     when (or host-roots (and root (equal root workspace)))
                     collect (list :workspace workspace
                                   :notices (vconcat
                                             (mapcar (lambda (notice)
                                                       (niwa-collaboration-lobby--notice-row notice can-open))
                                                     notices)))))))))

(defun niwa-collaboration-lobby--send-listing (lobby peer &optional listings)
  "Send LOBBY's listing to PEER, reusing LISTINGS when broadcasting.
An owner also receives launch models and the host default permission mode."
  (let* ((guest (niwa-collaboration--guest lobby peer))
         (listings (or listings (niwa-collaboration-lobby--listings lobby)))
         (writable (plist-get guest :writable))
         (frame (cond ((and writable (plist-get guest :owner)) (nth 2 listings))
                      (writable (nth 1 listings))
                      (t (car listings)))))
    (when writable
      (let ((states (make-hash-table :test #'equal)))
        (seq-doseq (row (plist-get frame :sessions))
          (puthash (plist-get row :id) (plist-get row :state) states))
        (puthash peer (plist-put guest :lobby-session-states states)
                 (plist-get lobby :guests))))
    (niwa-collaboration--transport-send
     (plist-get lobby :transport) peer
     (append frame
             (when (plist-get guest :owner)
               (append (list :host (niwa-collaboration-host-display-label) :models (niwa-collaboration--model-labels)
                             :defaultMode
                             (symbol-name
                              (default-toplevel-value 'niwa-permission-mode)))
                       (when (bound-and-true-p niwa-dispatcher-lobby-snapshot)
                         (niwa-collaboration-lobby--dispatcher-fields lobby))))))))

(defun niwa-collaboration-lobby--dispatcher-changed ()
  "Send the dispatcher poll update only to verified owners."
  (maphash (lambda (_ lobby)
             (let (frame)
               (maphash (lambda (peer guest)
                          (when (plist-get guest :owner)
                            (unless frame
                              (setq frame (cons :t (cons "lobby-dispatcher"
                                                         (niwa-collaboration-lobby--dispatcher-fields lobby)))))
                            (niwa-collaboration--send-guarded lobby peer frame)))
                        (plist-get lobby :guests))))
           niwa-collaboration-lobby--lobbies))

(add-hook 'niwa-dispatcher-lobby-changed-hook #'niwa-collaboration-lobby--dispatcher-changed)

(defun niwa-collaboration-lobby--broadcast-row-patch (lobby id &rest fields)
  "Send changed public FIELDS of session ID to writable guests listing it in LOBBY."
  (let ((frame (append (list :t "lobby-session-patch" :id id) fields)))
    (maphash (lambda (peer guest)
               (when-let* (((plist-get guest :writable))
                           (states (plist-get guest :lobby-session-states))
                           ((not (eq 'unlisted (gethash id states 'unlisted)))))
                 (niwa-collaboration--transport-send (plist-get lobby :transport) peer frame)))
             (plist-get lobby :guests))))

(defun niwa-collaboration-lobby--patch-state (lobby id buffer)
  "Send LOBBY's writable peers changes to the state of ID in BUFFER."
  (let ((states (niwa-collaboration-lobby--row-state buffer)))
    (maphash (lambda (peer guest)
               (when-let* (((plist-get guest :writable))
                           (listed (plist-get guest :lobby-session-states)))
                 (let ((previous (gethash id listed 'unlisted))
                       (state (if (plist-get guest :owner) (cdr states) (car states))))
                   (unless (or (eq previous 'unlisted) (equal previous state))
                     (puthash id state listed)
                     (niwa-collaboration--send-guarded
                      lobby peer (list :t "lobby-session-patch" :id id :state state))))))
             (plist-get lobby :guests))))

(defun niwa-collaboration-lobby--request-changed (data-buffer)
  "Queue a row update for the session owning DATA-BUFFER."
  (when-let* ((session (and (buffer-live-p data-buffer)
                            (buffer-local-value 'niwa--session data-buffer)))
              (buffer (niwa-session-root-buffer session))
              ((buffer-live-p buffer))
              (workspace (niwa-session-workspace session))
              (lobby (niwa-collaboration-lobby--find workspace))
              ((> (hash-table-count (plist-get lobby :guests)) 0))
              (id (niwa-session-session-id session)))
    (with-current-buffer buffer
      (unless niwa-collaboration-lobby--row-timer
        (setq niwa-collaboration-lobby--row-timer
              (run-at-time
               0 nil
               (lambda ()
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (setq niwa-collaboration-lobby--row-timer nil)))
                 (when (eq lobby (niwa-collaboration-lobby--find workspace))
                   (niwa-collaboration-lobby--patch-state
                    lobby id (niwa-session-root-buffer session))))))))))

(defun niwa-collaboration-lobby--session-closing ()
  "Clear the lobby chip once the current buffer is gone."
  (niwa-collaboration-lobby--request-changed (current-buffer)))

(defun niwa-collaboration-lobby--interactions-changed (&optional _overlay)
  "Queue a row update after the current view's decision registry changes."
  (niwa-collaboration-lobby--request-changed niwa--data-buffer))

(defun niwa-collaboration-lobby--execution-changed (session _data-buffer)
  "Queue a row update after managed work of SESSION changes."
  (niwa-collaboration-lobby--request-changed (niwa-session-root-buffer session)))

(add-hook 'niwa-view-interaction-changed-hook #'niwa-collaboration-lobby--interactions-changed)
(add-hook 'niwa-interaction-prompt-created-hook #'niwa-collaboration-lobby--interactions-changed)
(add-hook 'niwa-execution-state-change-hook #'niwa-collaboration-lobby--execution-changed)

(defun niwa-collaboration-lobby--wake-up-changed (root id)
  "Patch the lobby row for a committed wake-up change in session ID of ROOT."
  (when-let* ((id) (lobby (gethash (file-name-as-directory root)
                                  niwa-collaboration-lobby--lobbies)))
    (let* ((receipts (plist-get lobby :late-deliveries))
           (receipt (and receipts (gethash id receipts))))
      (apply #'niwa-collaboration-lobby--broadcast-row-patch
             lobby id :wakeUp (niwa-collaboration-lobby--wake-up (plist-get lobby :workspace) id)
             (when (and receipt (not (niwa-schedule-overview-late-delivery receipt)))
               (list :lateDelivery nil))))))

(add-hook 'niwa-schedule-pending-changed-functions #'niwa-collaboration-lobby--wake-up-changed)

(defun niwa-collaboration-lobby--late-delivery (session)
  "Patch the lobby row for SESSION's committed late delivery."
  (when-let* ((workspace (niwa-session-workspace session))
              (lobby (niwa-collaboration-lobby--find workspace))
              (id (niwa-session-session-id session))
              (receipt (niwa-schedule-latest-late-delivery session)))
    (when-let* ((receipts (plist-get lobby :late-deliveries))) (puthash id receipt receipts))
    (niwa-collaboration-lobby--broadcast-row-patch
     lobby id :lateDelivery (niwa-schedule-overview-late-delivery receipt))))

(add-hook 'niwa-schedule-late-delivery-hook #'niwa-collaboration-lobby--late-delivery)


;;
;;; Opening a session

(defun niwa-collaboration-lobby--saved-entry (workspace id)
  "Return WORKSPACE's saved session entry for session ID, or nil.
The id only selects among sessions the listing would show; it never
becomes a path of its own.  An artifact's dedicated session is reached
through its artifact."
  (cl-find id (niwa-session-persistence-without-dedicated
               workspace (niwa-session-persistence-list-sessions workspace))
           :key (lambda (entry)
                  (plist-get (plist-get entry :summary) :session-id))
           :test #'equal))

(defun niwa-collaboration-lobby-session-buffer (workspace id)
  "Return WORKSPACE's data buffer for session ID, restoring it if saved.
Only sessions listed by a lobby qualify.  Do not start a relay room."
  (or (cddr (assoc id (niwa-collaboration-lobby--live-sessions workspace)))
      (if-let* ((entry (niwa-collaboration-lobby--saved-entry workspace id)))
          (niwa-session-persistence-restore
           (plist-get entry :save-path) nil nil workspace)
        (user-error "This session is no longer available"))))

(defun niwa-collaboration-lobby--open-reply (lobby peer request-id &rest keys)
  "Send PEER in LOBBY the outcome KEYS of open REQUEST-ID."
  (niwa-collaboration--transport-send
   (plist-get lobby :transport) peer
   (append (list :t "open-session" :reqId request-id) keys)))

(defun niwa-collaboration-lobby--handle-open (lobby peer frame)
  "Share the session FRAME names and hand writable PEER its link.
The session is resumed when it is not live and shared when it is not
already; PEER receives the room at its own tier."
  (when-let* ((guest (niwa-collaboration--guest lobby peer))
              (request-id (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p request-id)))
    (let ((id (plist-get frame :id))
          link failure)
      (cond
       ((not (plist-get guest :writable))
        (setq failure "A view link cannot open sessions"))
       ((not (and (stringp id) (not (string-empty-p id))))
        (setq failure "No session named"))
       (t
        (condition-case err
            (let* ((buffer (niwa-collaboration-lobby-session-buffer
                            (plist-get lobby :workspace) id))
                   (room (niwa-collaboration--start
                          (buffer-local-value 'niwa--session buffer)
                          buffer)))
              (setq link (niwa-collaboration--guest-link room guest)))
          (inhibited-interaction
           (setq failure "This session needs a decision in Emacs first"))
          (error
           (setq failure (format "Session could not be opened: %s"
                                 (error-message-string err)))))))
      (if link
          (niwa-collaboration-lobby--open-reply
           lobby peer request-id :ok t :link link)
        (niwa-collaboration-lobby--open-reply
         lobby peer request-id :ok :json-false :message failure)))))

(defun niwa-collaboration-lobby--share-notice-session (buffer)
  "Share the session in BUFFER and return its owner link."
  (plist-get (niwa-collaboration--start
              (buffer-local-value 'niwa--session buffer) buffer) :link-owner))

(defun niwa-collaboration-lobby--open-notice (lobby open-lobby notice cause)
  "Open NOTICE's CAUSE in LOBBY, or resolve its lobby with OPEN-LOBBY."
  (let ((target (if open-lobby (funcall open-lobby (plist-get notice :workspace)) lobby)))
    (if-let* ((id (plist-get (plist-get cause :action) :session-id)))
        (niwa-collaboration-lobby--share-notice-session
         (niwa-collaboration-lobby-session-buffer (plist-get target :workspace) id))
      (unless (eq lobby target) (plist-get target :link-owner)))))

(defun niwa-collaboration-lobby--notice-action (lobby peer frame &optional open-lobby)
  "Apply FRAME's notice action for owner PEER of LOBBY.
OPEN-LOBBY resolves recorded workspaces for a host-connection action only."
  (when-let* (((niwa-collaboration--guest lobby peer))
              (req (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p req)))
    (let* ((action (plist-get frame :action))
           (workspace (plist-get frame :workspace))
           (id (plist-get frame :id))
           (key (plist-get frame :cause))
           (result
            (condition-case err
                (progn
                  (unless (niwa-collaboration--owner lobby peer)
                    (user-error "Only an owner link can act on notices"))
                  (unless (and (member action '("open" "clear" "start" "start-acp" "start-gptel" "dismiss" "release"
                                                "publish" "discard" "forge-approve" "forge-reconcile" "forge-close"))
                               (stringp workspace) (stringp id) (stringp key))
                    (user-error "Invalid notice action"))
                  (unless (or open-lobby (equal workspace (plist-get lobby :directory)))
                    (user-error "This workspace link can only act on its own notices"))
                  (let ((link (niwa-notice-act (intern action) workspace id key
                                              (apply-partially #'niwa-collaboration-lobby--open-notice lobby open-lobby)
                                              #'niwa-collaboration-lobby--share-notice-session)))
                    (append (list :ok t) (when link (list :link link)))))
              (user-error (list :ok :json-false :message (error-message-string err)))
              (inhibited-interaction (list :ok :json-false :message niwa-collaboration-needs-host-message))
              (error
               (niwa-diagnostic-warning 'global 'niwa (error-message-string err))
               (list :ok :json-false :message "Notice action failed; check Emacs")))))
      (niwa-collaboration--transport-send
       (plist-get lobby :transport) peer (append (list :t "notice-action" :reqId req) result))
      (when (eq t (plist-get result :ok))
        (niwa-collaboration-lobby--send-notices
         lobby peer (when open-lobby (vconcat (niwa-collaboration-lobby--intended))))))))


;;
;;; Renaming a session

(defun niwa-collaboration-lobby--broadcast-listing (lobby)
  "Refresh the admitted guests of LOBBY from a single snapshot."
  (let ((guests (plist-get lobby :guests))
        (report (lambda (err)
                  (niwa-diagnostic-message
                   (niwa-diagnostic-scope (plist-get lobby :workspace))
                   "Lobby refresh failed: %s" (error-message-string err)))))
    (when (> (hash-table-count guests) 0)
      (condition-case err
          (let ((listings (niwa-collaboration-lobby--listings lobby)))
            (maphash (lambda (peer _guest)
                       (condition-case err
                           (niwa-collaboration-lobby--send-listing lobby peer listings)
                         (error (funcall report err)))) guests))
        (error (funcall report err))))))

(defun niwa-collaboration-lobby--workspace-changed (workspace &optional schedules)
  "Refresh WORKSPACE's lobby, including chat subscribers when SCHEDULES changed."
  (when-let* ((workspace) (lobby (niwa-collaboration-lobby--find workspace)))
    (when schedules (niwa-collaboration-lobby--publish-schedules lobby))
    (niwa-collaboration-lobby--broadcast-listing lobby)))

(defun niwa-collaboration-lobby--session-renamed (session)
  "Refresh SESSION's lobby after its name commits."
  (niwa-collaboration-lobby--workspace-changed (niwa-session-workspace session)))

(add-hook 'niwa-session-naming-renamed-hook
          #'niwa-collaboration-lobby--session-renamed)
(add-hook 'niwa-workspace-schedule-changed-functions
          (lambda (workspace) (niwa-collaboration-lobby--workspace-changed workspace t)))

(defun niwa-collaboration-lobby--handle-rename (lobby peer frame)
  "Rename the listed session FRAME names for owner PEER in LOBBY."
  (when-let* ((guest (niwa-collaboration--guest lobby peer))
              (request-id (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p request-id)))
    (let ((failure
           (condition-case err
               (progn
                 (unless (plist-get guest :owner)
                   (user-error "Only an owner link can rename sessions"))
                 (let ((id (plist-get frame :id))
                       (name (niwa-collaboration--guest-text (plist-get frame :name))))
                   (unless (and (stringp id) (not (string-empty-p id)) name)
                     (user-error "A session and nonempty name are required"))
                   (let ((buffer (niwa-collaboration-lobby-session-buffer (plist-get lobby :workspace) id)))
                     (niwa-session-naming-rename
                      (buffer-local-value 'niwa--session buffer) buffer name)))
                 nil)
             (inhibited-interaction "This session needs a decision in Emacs first")
             (error (format "Session could not be renamed: %s" (error-message-string err))))))
      (niwa-collaboration--transport-send
       (plist-get lobby :transport) peer
       (append (list :t "rename-session" :reqId request-id)
               (if failure (list :ok :json-false :message failure) (list :ok t)))))))


;;
;;; Deleting a session

(defun niwa-collaboration-lobby--delete-failure (lobby guest id)
  "Delete LOBBY's session ID for GUEST; return why not, or nil.
A session live in Emacs is closed first, ending its room, unless a turn
is still running there; its buffer would otherwise save it straight
back.  One another client may still hold is refused."
  (let* ((workspace (plist-get lobby :workspace))
         (live (assoc id (niwa-collaboration-lobby--live-sessions
                          workspace)))
         entry)
    (cond
     ((not (plist-get guest :owner))
      "Only an owner link can delete sessions")
     ((not (and (stringp id) (not (string-empty-p id))))
      "No session named")
     ((and live (niwa-turn-busy-p (cddr live)))
      (format "%s is still working; stop it first" (cadr live)))
     ((progn
        (when live
          (let ((kill-buffer-query-functions nil)
                (niwa-collaboration-stop-reason 'session-deleted))
            (kill-buffer (cddr live))))
        (not (setq entry (niwa-collaboration-lobby--saved-entry
                          workspace id))))
      ;; A live session that was never saved is gone with its buffer.
      (unless live "No such session"))
     ((not (niwa-session-persistence-delete
            workspace (plist-get entry :save-path)))
      "The session is still in use elsewhere"))))

(defun niwa-collaboration-lobby--handle-delete (lobby peer frame)
  "Delete the saved session FRAME names for owner PEER.
Every guest of LOBBY receives the new listing after a deletion."
  (when-let* ((guest (niwa-collaboration--guest lobby peer))
              (request-id (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p request-id)))
    (let ((failure (condition-case err
                       (niwa-collaboration-lobby--delete-failure
                        lobby guest (plist-get frame :id))
                     (error (format "Session could not be deleted: %s"
                                    (error-message-string err))))))
      (niwa-collaboration--transport-send
       (plist-get lobby :transport) peer
       (append (list :t "delete-session" :reqId request-id)
               (if failure (list :ok :json-false :message failure)
                 (list :ok t))))
      (unless failure
        (niwa-collaboration-lobby--broadcast-listing lobby)))))


;;
;;; Guest frames

(defun niwa-collaboration-lobby--on-frame (root peer frame)
  "Dispatch guest FRAME from PEER for the lobby of workspace ROOT.
A failing frame is answered to its sender as in a session room; it never
ends the lobby, whose link is meant to keep working."
  (when-let* ((lobby (gethash root niwa-collaboration-lobby--lobbies)))
    (niwa-collaboration--guard-guest-frame
     lobby peer frame
     (lambda (lobby peer frame)
       (niwa-collaboration-lobby--dispatch-frame lobby peer frame root)))))

(defun niwa-collaboration-lobby--dispatch-frame (lobby peer frame root)
  "Handle guest FRAME from PEER in LOBBY of workspace ROOT.
Types a session room shares fall through to
`niwa-collaboration--dispatch-shared-frame', whose status this
returns; for the lobby's own types the value is unspecified."
  (pcase (plist-get frame :t)
    ("hello"
     (when (niwa-collaboration--admit-hello lobby peer frame)
       (if (plist-member frame :scheduleWorkspace)
           (niwa-collaboration-lobby--publish-schedules lobby peer)
         (niwa-collaboration-lobby--send-listing lobby peer)
         (niwa-collaboration-presence-publish lobby)
         (niwa-collaboration-lobby--send-notices lobby peer))))
    ((guard (when-let* ((subscribers (plist-get lobby :schedule-guests)))
              (gethash peer subscribers))) nil)
    ("lobby-refresh"
     (when (niwa-collaboration--guest lobby peer)
       (niwa-collaboration-lobby--send-listing lobby peer)
       (niwa-collaboration-lobby--send-notices lobby peer)))
    ((or "push-subscribe" "push-unsubscribe" "push-state")
     (condition-case refusal
         (niwa-collaboration--handle-push-subscription
          lobby peer frame (apply-partially #'niwa-collaboration-lobby--persist-push lobby))
       (niwa-collaboration-lobby-push-refused
        (niwa-collaboration--transport-send
         (plist-get lobby :transport) peer
         (list :t "notice" :kind "push-refused" :message (cadr refusal))))))
    ("open-session"
     (niwa-collaboration-lobby--handle-open lobby peer frame))
    ("delete-session"
     (niwa-collaboration-lobby--handle-delete lobby peer frame))
    ("schedule-action"
     (niwa-collaboration-lobby--schedule-action lobby peer frame))
    ("notice-action"
     (niwa-collaboration-lobby--notice-action lobby peer frame))
    ("rename-session"
     (niwa-collaboration-lobby--handle-rename lobby peer frame))
    ("files"
     (niwa-collaboration-files-handle-list lobby peer frame root))
    ("file-get"
     (niwa-collaboration-files-handle-get lobby peer frame root))
    ("file-remove"
     (niwa-collaboration-files-handle-remove lobby peer frame root))
    (_ (niwa-collaboration--dispatch-shared-frame lobby peer frame root))))

(defun niwa-collaboration-lobby--on-control (root event peer)
  "Forget PEER in ROOT's lobby when relay control EVENT says it left."
  (when-let* ((lobby (gethash root niwa-collaboration-lobby--lobbies))
              ((eq event 'peer-left)))
    (when-let* ((subscribers (plist-get lobby :schedule-guests))) (remhash peer subscribers))
    (when (gethash peer (plist-get lobby :guests))
      (plist-put lobby :last-guest-departure (float-time))
      (remhash peer (plist-get lobby :guests))
      (niwa-collaboration-presence-publish lobby))))

(defun niwa-collaboration-lobby--on-state (root state)
  "Track relay transport STATE for ROOT's lobby.
The relay collects the room with the host connection, so every guest
rejoins with a fresh hello after a drop."
  (when-let* ((lobby (gethash root niwa-collaboration-lobby--lobbies)))
    (pcase state
      ('open
       ;; The relay must know the endpoints before the pending wake.
       (niwa-collaboration--restore-push-subscriptions lobby)
       (niwa-collaboration-lobby--retry-card-wakes lobby)
       (when (plist-get lobby :owner-wake-pending)
         (niwa-collaboration-lobby--wake-owner-devices lobby)))
      ('down
       (when-let* ((subscribers (plist-get lobby :schedule-guests))) (clrhash subscribers))
       (when (> (hash-table-count (plist-get lobby :guests)) 0)
         (plist-put lobby :last-guest-departure (float-time)))
       (clrhash (plist-get lobby :guests))
       (niwa-collaboration-presence-publish lobby)))))


;;
;;; Lifecycle

(defun niwa-collaboration-lobby--find (workspace)
  "Return WORKSPACE's live lobby, or nil."
  (gethash (niwa-workspace-root workspace)
           niwa-collaboration-lobby--lobbies))

(defun niwa-collaboration-lobby-live-p (workspace)
  "Return non-nil while WORKSPACE's lobby is shared.
It is read from memory, so status displays may call it freely."
  (and workspace (niwa-collaboration-lobby--find workspace) t))

(defun niwa-collaboration-lobby-start (directory)
  "Start the lobby for DIRECTORY's workspace and return it.
Return the live lobby when one is already running.  The returned plist
carries the bearer links under `:link-view', `:link-full' and
`:link-owner'; they stay valid across restarts until the lobby is
rotated.  The lobby is recorded as running, so
`niwa-collaboration-lobby-restore' restarts it in the next Emacs
until it is stopped."
  (require 'niwa-collaboration-files)
  (require 'niwa-collaboration-guest)
  (require 'niwa-collaboration-owner)
  (require 'niwa-collaboration-presence)
  (require 'niwa-collaboration-projection)
  (require 'niwa-collaboration-transport)
  (unless (require 'websocket nil t)
    (user-error "Collaboration requires the 'websocket' package; install it first"))
  (let* ((workspace (niwa-workspace-for-directory directory))
         (root (niwa-workspace-root workspace)))
    (or (niwa-collaboration-lobby--find workspace)
        (let* ((origins (niwa-collaboration--relay-origins))
               (credentials
                (niwa-collaboration-lobby--credentials workspace))
               (room-id (plist-get credentials :room-id))
               (key (plist-get credentials :key))
               (write-token (plist-get credentials :write-token))
               (owner-token (plist-get credentials :owner-token))
               (project (niwa-collaboration--project-name workspace))
               (lobby
                (append
                 (list :workspace workspace
                       :started-at (float-time)
                       :last-guest-departure nil
                       :directory root
                       :project project
                       :session-label (format "Lobby: %s" project)
                       :room-id room-id
                       :key key
                       :write-token write-token
                       :owner-token owner-token
                       :push-guests (niwa-collaboration-lobby--restore-push workspace room-id)
                       :owner-wake-pending nil
                       :card-wakes nil
                       :late-deliveries nil
                       :schedule-guests (make-hash-table :test #'eql)
                       :guests (make-hash-table :test #'eql))
                 (niwa-collaboration--links
                  (cdr origins) room-id key write-token owner-token))))
          (puthash root lobby niwa-collaboration-lobby--lobbies)
          (add-hook 'kill-emacs-hook #'niwa-collaboration-lobby--stop-all)
          (condition-case error-data
              (plist-put
               lobby :transport
               (niwa-collaboration--transport-open
                (format "%s/r/%s?role=host" (car origins) room-id)
                key
                :initial-dial-scope (niwa-diagnostic-scope workspace)
                :headers (niwa-collaboration--host-headers)
                :on-frame (lambda (peer frame)
                            (niwa-collaboration-lobby--on-frame
                             root peer frame))
                :on-control (lambda (event peer)
                              (niwa-collaboration-lobby--on-control
                               root event peer))
                :on-state (lambda (state)
                            (niwa-collaboration-lobby--on-state
                             root state))))
            (error
             (remhash root niwa-collaboration-lobby--lobbies)
             (signal (car error-data) (cdr error-data))))
          (niwa-collaboration-lobby--set-intended root t)
          (niwa-sleep-update)
          ;; Owners in the workspace's rooms get their way to it.
          (ignore-errors (niwa-collaboration--announce-lobby workspace))
          lobby))))

(defun niwa-collaboration-lobby--stop (lobby reason)
  "Stop LOBBY for REASON, telling its guests unless Emacs is exiting.
Its credentials stay stored, so starting it again revives its links.
Only an exit leaves it recorded as running, to restart with Emacs."
  (let* ((workspace (plist-get lobby :workspace))
         (root (niwa-workspace-root workspace)))
    (unless (eq reason 'emacs-exit)
      (niwa-collaboration-lobby--set-intended root nil (eq reason 'user-stop)))
    (remhash root niwa-collaboration-lobby--lobbies)
    (unless (eq reason 'emacs-exit)
      (ignore-errors (niwa-collaboration--announce-lobby workspace))))
  (when (zerop (hash-table-count niwa-collaboration-lobby--lobbies))
    (remove-hook 'kill-emacs-hook #'niwa-collaboration-lobby--stop-all))
  (ignore-errors (niwa-collaboration-share-dismiss lobby))
  (when-let* ((transport (plist-get lobby :transport)))
    (unless (eq reason 'emacs-exit)
      (ignore-errors
        (when (or (> (hash-table-count (plist-get lobby :guests)) 0)
                  (when-let* ((subscribers (plist-get lobby :schedule-guests)))
                    (> (hash-table-count subscribers) 0)))
          (niwa-collaboration--transport-send
           transport 0 (list :t "bye" :reason (format "%s" reason))))))
    (ignore-errors (niwa-collaboration--transport-stop transport)))
  (unless (eq reason 'emacs-exit)
    (ignore-errors (niwa-collaboration-presence-publish lobby))))

(defun niwa-collaboration-lobby--stop-all ()
  "Stop every lobby before Emacs exits."
  (let (lobbies)
    (maphash (lambda (_root lobby) (push lobby lobbies))
             niwa-collaboration-lobby--lobbies)
    (dolist (lobby lobbies)
      (niwa-collaboration-lobby--stop lobby 'emacs-exit))))

(defun niwa-collaboration-lobby--status ()
  "Return a status line for every live lobby, or nil."
  (let (lines)
    (maphash
     (lambda (_root lobby)
       (push (format "%s: relay %s; %d guest%s; %s"
                     (plist-get lobby :session-label)
                     (if (niwa-collaboration--transport-open-p
                          (plist-get lobby :transport))
                         "connected" "reconnecting")
                     (hash-table-count (plist-get lobby :guests))
                     (if (= 1 (hash-table-count (plist-get lobby :guests)))
                         "" "s")
                     (niwa-collaboration--keep-awake-status
                      lobby (float-time)))
             lines))
     niwa-collaboration-lobby--lobbies)
    (and lines (mapconcat #'identity (nreverse lines) "; "))))

(defun niwa-collaboration-lobby-shares ()
  "Return share entries for every running and recorded lobby.
See `niwa-collaboration-shares' for the entry shape.  A recorded lobby
that is not running, usually because it failed to restart, is
`recorded-lobby'."
  (let (live)
    (maphash
     (lambda (root lobby)
       (push (list :kind 'lobby
                   :label (plist-get lobby :project)
                   :guests (hash-table-count (plist-get lobby :guests))
                   :connected (and (plist-get lobby :transport)
                                   (niwa-collaboration--transport-open-p
                                    (plist-get lobby :transport))
                                   t)
                   :directory root)
             live))
     niwa-collaboration-lobby--lobbies)
    (append
     (nreverse live)
     (mapcar (lambda (root)
               (list :kind 'recorded-lobby
                     :label (file-name-nondirectory (directory-file-name root))
                     :guests 0
                     :connected nil
                     :directory root))
             (seq-remove (lambda (root)
                           (gethash root niwa-collaboration-lobby--lobbies))
                         (niwa-collaboration-lobby--intended))))))

(defun niwa-collaboration-lobby-show-directory (root &optional restart)
  "Show the links of workspace ROOT's running lobby.
With RESTART, start a lobby that is recorded to run but is not running,
as the next Emacs start would; the recording is its earlier consent.
Otherwise a lobby that stopped meanwhile is refused."
  (if-let* ((lobby (gethash root niwa-collaboration-lobby--lobbies)))
      (niwa-collaboration-share-present lobby)
    (unless (and restart
                 (member root (niwa-collaboration-lobby--intended)))
      (niwa-diagnostic-user-error root "The lobby of %s is no longer running" root))
    (niwa-collaboration-share-present
     (niwa-collaboration-lobby-start root))))

(defun niwa-collaboration-lobby-stop-directory (root)
  "Stop workspace ROOT's lobby, or forget it when it is only recorded.
Either way it no longer restarts with Emacs."
  (if-let* ((lobby (gethash root niwa-collaboration-lobby--lobbies)))
      (progn
        (niwa-collaboration-lobby--stop lobby 'user-stop)
        (message "niwa: lobby stopped for %s" (plist-get lobby :project)))
    (niwa-collaboration-lobby--set-intended root nil t)
    (message "niwa: lobby of %s no longer restarts" root)))

(defun niwa-collaboration-lobby-stop-every ()
  "Stop every running lobby and forget recorded ones; return how many.
Credentials stay stored, so starting a lobby again revives its links."
  (let ((recorded (niwa-collaboration-lobby--intended))
        lobbies)
    (maphash (lambda (_root lobby) (push lobby lobbies))
             niwa-collaboration-lobby--lobbies)
    (dolist (lobby lobbies)
      (niwa-collaboration-lobby--stop lobby 'user-stop))
    (let ((forgotten (seq-remove
                      (lambda (root)
                        (seq-some (lambda (lobby)
                                    (equal root (plist-get lobby :directory)))
                                  lobbies))
                      recorded)))
      (dolist (root forgotten)
        (niwa-collaboration-lobby--set-intended root nil t))
      (+ (length lobbies) (length forgotten)))))


;;
;;; Commands

(defun niwa-collaboration-lobby ()
  "Start the current workspace's lobby, or show its links."
  (interactive)
  (let* ((workspace (niwa-workspace-current))
         (root (niwa-workspace-root workspace)))
    (unless (or (niwa-collaboration-lobby--find workspace)
                (yes-or-no-p
                 (concat
                  "Share this project's session list through the relay? "
                  "Its links stay valid across restarts until rotated, and "
                  "a full or owner link can open sessions and read, upload "
                  "and remove project files; an owner link can also create "
                  "sessions. ")))
      (niwa-diagnostic-user-error root "Lobby not started"))
    (niwa-collaboration-share-present
     (niwa-collaboration-lobby-start root))))

(defun niwa-collaboration-lobby-stop ()
  "Stop the current workspace's lobby until it is started again.
Its links work again once it is."
  (interactive)
  (let ((workspace (niwa-workspace)))
    (if-let* ((lobby (and workspace
                          (niwa-collaboration-lobby--find workspace))))
        (progn
          (niwa-collaboration-lobby--stop lobby 'user-stop)
          (message "niwa: lobby stopped for %s" (plist-get lobby :project)))
      ;; A lobby that failed to restart is still recorded to run.
      (when workspace
        (niwa-collaboration-lobby--set-intended
         (niwa-workspace-root workspace) nil t))
      (message "niwa: no lobby is running for this workspace"))))

(defun niwa-collaboration-lobby-rotate ()
  "Replace the current workspace's lobby credentials.
Every earlier lobby link stops working; the lobby restarts when it was
running."
  (interactive)
  (let* ((workspace (niwa-workspace-current))
         (lobby (niwa-collaboration-lobby--find workspace))
         (old (or lobby (niwa-collaboration-lobby--read-credentials
                         (niwa-collaboration-lobby--credentials-path workspace)))))
    (when lobby
      (niwa-collaboration-lobby--stop lobby 'rotated))
    (niwa-collaboration-lobby--credentials workspace t)
    (when-let* ((room-id (plist-get old :room-id))
                (store (niwa-collaboration-lobby--push-path workspace room-id))
                ((file-exists-p store)))
      (delete-file store))
    (if lobby
        (niwa-collaboration-share-present
         (niwa-collaboration-lobby-start
          (niwa-workspace-root workspace)))
      (message "niwa: lobby credentials rotated"))))

(provide 'niwa-collaboration-lobby)
;;; niwa-collaboration-lobby.el ends here
