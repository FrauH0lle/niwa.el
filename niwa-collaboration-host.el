;;; niwa-collaboration-host.el --- Optional browser entry to this host -*- lexical-binding: t; -*-

;;; Commentary:

;; This room has no session or workspace.  Admit guests like any lobby,
;; but dispatch only host operations.  Each open descends to an existing
;; workspace lobby through its own revocable invitation.

;;; Code:

(require 'niwa-collaboration)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-host-account)
(require 'niwa-collaboration-host-workspaces)
(require 'niwa-collaboration-invitation)
(require 'niwa-collaboration-projection)
(require 'niwa-collaboration-transport)
(require 'niwa-model-defaults-host)
(require 'websocket)

;; `niwa-board-copy'
(declare-function niwa-board-copy-handle "niwa-board-copy" (room peer frame resolve))
(autoload 'niwa-board-copy-handle "niwa-board-copy")

;; `niwa-sleep'
(declare-function niwa-sleep-update "niwa-sleep" (&rest _))
(autoload 'niwa-sleep-update "niwa-sleep")

(defun niwa-collaboration-host--send (room peer guest)
  "Send PEER only the workspaces and actions its GUEST can use in ROOM."
  (let ((owner (niwa-collaboration-host-authority-p room guest)))
    (niwa-collaboration--transport-send
     (plist-get room :transport) peer
     (append (list :t "host" :name "Workspaces"
                   :owner (if owner t :json-false)
                   :writable (if (plist-get guest :writable) t :json-false)
                   :workspaces (niwa-collaboration-host--rows owner))
             (when owner
               (list :canCreate (if niwa-collaboration-host-directory t :json-false)
                     :invitations (niwa-collaboration-invitation-list)))))))

(defun niwa-collaboration-host-refresh ()
  "Refresh workspace lists for all connected host guests."
  (when-let* ((room niwa-collaboration-host--room))
    (maphash (lambda (peer guest) (niwa-collaboration-host--send room peer guest))
             (plist-get room :guests))))

(defun niwa-collaboration-host--workspace-request (room peer guest frame owner)
  "Open or manage a workspace for PEER's GUEST in ROOM using FRAME and OWNER."
  (let* ((kind (plist-get frame :t))
         (id (plist-get frame :reqId))
         (open (equal kind "open-workspace")))
    (when (niwa-collaboration--request-id-p id)
      (let ((result
             (condition-case err
                 (if open
                     (let ((ws (niwa-collaboration-host--resolve (plist-get frame :id))))
                       (unless (or owner (niwa-collaboration-host-published-p ws))
                         (user-error "This workspace is no longer available"))
                       (list :ok t :link (niwa-collaboration-invitation-open-workspace
                                         room guest ws)))
                   (unless owner (user-error "Host owner access required"))
                   (niwa-collaboration-host--action frame)
                   (list :ok t))
               (user-error (list :ok :json-false :message (if owner (error-message-string err)
                                                            "Workspace unavailable")))
               (error (list :ok :json-false :message "Could not complete workspace request")))))
        (niwa-collaboration--transport-send (plist-get room :transport) peer
                                            (append (list :t kind :reqId id) result))
        (when (and (not open) (eq t (plist-get result :ok)))
          (niwa-collaboration-host-refresh))))))

(defun niwa-collaboration-host--dispatch (room peer frame)
  "Handle a host FRAME from PEER in ROOM, never falling through to session tools."
  (let* ((kind (plist-get frame :t))
         (guest (if (equal kind "hello")
                    (niwa-collaboration--admit-hello room peer frame)
                  (niwa-collaboration--guest room peer)))
         (owner (and guest (niwa-collaboration-host-authority-p room guest))))
    ;; The primary link is for the local administrator only.  Guest links
    ;; must be individually revocable, not shortened primary links.
    (when (and guest (not owner) (not (plist-get guest :invitation)))
      (remhash peer (plist-get room :guests))
      (setq guest nil)
      (niwa-collaboration--transport-send (plist-get room :transport) peer
                                          '(:t "bye" :reason "revoked")))
    (when guest
      (pcase kind
        ((or "hello" "host-refresh")
         (niwa-collaboration-host--send room peer guest)
         (when owner
           (niwa-collaboration-host-account-send room peer)
           (niwa-model-defaults-send room peer)))
        ((or "open-workspace" "workspace-action")
         (niwa-collaboration-host--workspace-request room peer guest frame owner))
        ((guard (not owner)) nil)
        ("invitation-action" (niwa-collaboration-invitation-handle-action room peer frame))
        ((or "board-list" "board-copy")
         (niwa-board-copy-handle room peer frame #'niwa-collaboration-host--resolve))
        ((or "account-refresh" "account-usage" "account-action")
         (niwa-collaboration-host-account-handle room peer frame))
        ("model-defaults-action" (niwa-model-defaults-handle room peer frame))))))

(defun niwa-collaboration-host--depart (room &optional peer)
  "Forget PEER or all primary guests after a disconnect in ROOM."
  (let* ((guests (plist-get room :guests))
         (before (hash-table-count guests)))
    (if peer (remhash peer guests)
      (maphash (lambda (id guest)
                 (unless (plist-get guest :invitation) (remhash id guests))) guests))
    (when (< (hash-table-count guests) before)
      (plist-put room :last-guest-departure (float-time))
      (niwa-sleep-update))))

(defun niwa-collaboration-host--running-path ()
  "Return the marker for restarting the host room with Emacs."
  (file-name-concat niwa-user-dir "host-lobby.running"))

(defun niwa-collaboration-host--close ()
  "Close the host transport without changing restart intent."
  (when-let* ((room niwa-collaboration-host--room))
    (setq niwa-collaboration-host--room nil)
    (remove-hook 'kill-emacs-hook #'niwa-collaboration-host--close)
    (when-let* ((transport (plist-get room :transport)))
      (niwa-collaboration--transport-stop transport))
    (niwa-sleep-update)))

;;;###autoload
(defun niwa-collaboration-host-stop ()
  "Stop serving the host lobby, keeping its links for the next start.
Workspace lobbies are independent.  Revoke invitations to end access."
  (interactive)
  (let ((path (niwa-collaboration-host--running-path)))
    (when (file-exists-p path) (delete-file path)))
  (niwa-collaboration-host--close))

(defun niwa-collaboration-host-start ()
  "Start or return this Emacs's host lobby.  No workspace is published by default."
  (or niwa-collaboration-host--room
      (let* ((origins (niwa-collaboration--relay-origins))
             (path (file-name-concat niwa-user-dir "host-lobby.eld"))
             (credentials (if (file-exists-p path)
                              (or (niwa-collaboration--read-credentials path t)
                                  (error "Cannot read host lobby credentials"))
                            (niwa-collaboration--credentials path t)))
             (id (plist-get credentials :room-id))
             (key (plist-get credentials :key))
             (room (append (list :host t :session-label "Host lobby" :started-at (float-time)
                                 :guests (make-hash-table :test #'eql) :transport nil)
                           credentials
                           (niwa-collaboration--links (cdr origins) id key
                                                      (plist-get credentials :write-token)
                                                      (plist-get credentials :owner-token)))))
        (niwa-collaboration-host--load-settings)
        (niwa-model-defaults-register-providers)
        (niwa-collaboration-host-account-install)
        (niwa-model-defaults-restore)
        (setq niwa-collaboration-host--room room)
        (condition-case err
            (progn
              (plist-put room :transport
                         (niwa-collaboration--transport-open
                          (format "%s/r/%s?role=host" (car origins) id) key
                          :headers (niwa-collaboration--host-headers)
                          :on-frame (lambda (peer frame)
                                      (when (eq room niwa-collaboration-host--room)
                                        (niwa-collaboration--guard-guest-frame
                                         room peer frame #'niwa-collaboration-host--dispatch)))
                          :on-state (lambda (state)
                                      (when (eq state 'down) (niwa-collaboration-host--depart room)))
                          :on-control (lambda (event peer)
                                        (when (eq event 'peer-left)
                                          (niwa-collaboration-host--depart room peer)))))
              (niwa-collaboration-invitation-attach-host room)
              (niwa--write-private-data-file (niwa-collaboration-host--running-path) t)
              (add-hook 'kill-emacs-hook #'niwa-collaboration-host--close)
              (niwa-sleep-update)
              room)
          (error (niwa-collaboration-host--close) (signal (car err) (cdr err)))))))

(defun niwa-collaboration-host-restore ()
  "Restore host settings before workspace lobbies attach their invitations."
  (condition-case err
      (if (file-exists-p (niwa-collaboration-host--running-path))
          (niwa-collaboration-host-start)
        (niwa-collaboration-host--load-settings))
    (error (niwa-diagnostic-warning 'global 'niwa
                                    (format "Cannot restore host lobby: %s" (error-message-string err))))))

(defun niwa-collaboration-host-copy-owner ()
  "Copy the running host's private administration link without logging it."
  (interactive)
  (unless niwa-collaboration-host--room (user-error "Host lobby is stopped"))
  (kill-new (plist-get niwa-collaboration-host--room :link-owner))
  (message "niwa: private host owner link copied; grants control of every workspace and account"))

;;;###autoload
(defun niwa-collaboration-host ()
  "Offer to start the host lobby, then copy its private owner link."
  (interactive)
  (when (or niwa-collaboration-host--room
            (yes-or-no-p "Enable host administration of all running lobbies and accounts? "))
    (niwa-collaboration-host-start)
    (niwa-collaboration-host-copy-owner)))

(defun niwa-collaboration-host--artifact-rooms (workspace)
  "Return the live artifact rooms of WORKSPACE's shared artifacts."
  (let ((root (niwa-workspace-root workspace)) rooms)
    (maphash (lambda (key room) (when (equal (car key) root) (push room rooms)))
             niwa-collaboration-artifact-room--rooms)
    rooms))

(defun niwa-collaboration-host--artifact-name (workspace room)
  "Return the title and ID of the artifact ROOM shares in WORKSPACE."
  (format "%s (%s)"
          (plist-get (niwa-artifact-store-meta workspace (plist-get room :artifact)) :title)
          (plist-get room :artifact)))

(defun niwa-collaboration-host--choose-artifact (workspace rooms)
  "Read one of WORKSPACE's shared artifacts among ROOMS and return its room."
  (let ((choices (mapcar (lambda (room)
                           (cons (niwa-collaboration-host--artifact-name workspace room) room))
                         rooms)))
    (cdr (assoc (completing-read "Shared artifact: " choices nil t) choices))))

(defun niwa-collaboration-host-manage (workspace &optional room)
  "Manage named invitations and host publication for WORKSPACE.
Invitations to the workspace and host, and publication, need the
workspace lobby.  ROOM is the live room of the current session, whose
own invitations are managed here too, as are those of the workspace's
shared artifacts; neither needs a lobby."
  (let* ((lobby (niwa-collaboration-lobby--find workspace))
         (session (and (plist-get room :session) room))
         (artifacts (niwa-collaboration-host--artifact-rooms workspace))
         (root (niwa-workspace-root workspace))
         (published (and lobby (niwa-collaboration-host-published-p workspace)))
         (actions (append (when lobby '("Invite to workspace"))
                          (when (and lobby niwa-collaboration-host--room)
                            (list "Invite to host" (if published "Unshare" "Share with host guests")))
                          (when session '("Invite to this session"))
                          (when artifacts '("Invite to a shared artifact"))))
         ;; Each is (WHERE . ROW); an artifact's WHERE names it, as rows
         ;; of different artifacts otherwise read alike.
         (existing (append
                    (when lobby
                      (mapcar (lambda (row) (cons "workspace" row))
                              (niwa-collaboration-invitation-list :scope 'workspace :root root)))
                    (and lobby niwa-collaboration-host--room
                         (mapcar (lambda (row) (cons "host" row))
                                 (niwa-collaboration-invitation-list :scope 'host)))
                    (when session
                      (mapcar (lambda (row) (cons "session" row))
                              (niwa-collaboration-invitation-share-list session)))
                    (mapcan (lambda (artifact)
                              (let ((where (format "artifact %s" (niwa-collaboration-host--artifact-name
                                                                  workspace artifact))))
                                (mapcar (lambda (row) (cons where row))
                                        (niwa-collaboration-invitation-share-list artifact))))
                            artifacts)))
         (choices (mapcar (lambda (entry)
                            (let ((item (cdr entry)))
                              (cons (format "%s · %s · %s (%s)"
                                            (car entry) (plist-get item :label)
                                            (plist-get item :tier)
                                            (substring (plist-get item :id) 0 6))
                                    (plist-get item :id))))
                          existing))
         (choice (progn
                   (unless (or actions choices)
                     (user-error "Share this session or an artifact, or start the workspace lobby first"))
                   (completing-read "Sharing: " (append actions (mapcar #'car choices)) nil t))))
    (pcase choice
      ((or "Invite to workspace" "Invite to host" "Invite to this session"
           "Invite to a shared artifact")
       (let* ((target (pcase choice
                        ("Invite to host" (list :scope 'host))
                        ("Invite to workspace" (list :scope 'workspace :root root))
                        ("Invite to this session" (list :scope 'session :room session))
                        (_ (list :scope 'artifact :room
                                 (niwa-collaboration-host--choose-artifact workspace artifacts)))))
              (artifact (eq 'artifact (plist-get target :scope)))
              (label (read-string "Transferable invitation label: "))
              (tier (intern (completing-read
                             "Access: " (if artifact '("view" "edit") '("view" "full" "owner"))
                             nil t)))
              (grant (apply #'niwa-collaboration-invitation-create
                            :tier (if (eq tier 'edit) 'full tier) :label label target)))
         (kill-new (cdr grant))
         (message "niwa: %s invitation copied" tier)))
      ((or "Share with host guests" "Unshare")
       (when (yes-or-no-p
              (format "%s %s (host invitations: %s; direct invitations remain)? "
                      choice (niwa-collaboration-host--name lobby)
                      (mapconcat (lambda (item) (format "%s (%s)" (plist-get item :label)
                                                        (plist-get item :tier)))
                                 (niwa-collaboration-invitation-list :scope 'host) ", ")))
         (niwa-collaboration-host--publish lobby (not published))))
      (_ (when-let* ((id (cdr (assoc choice choices))))
           (if (equal "Copy" (completing-read "Invitation: " '("Copy" "Revoke") nil t))
               (progn (kill-new (niwa-collaboration-invitation-link id))
                      (message "niwa: invitation copied"))
             (when (yes-or-no-p (format "End access through %s? " choice))
               (niwa-collaboration-invitation-revoke id))))))
    (niwa-collaboration-host-refresh)
    (when lobby (niwa-collaboration-lobby--broadcast-listing lobby))))

(provide 'niwa-collaboration-host)
;;; niwa-collaboration-host.el ends here
