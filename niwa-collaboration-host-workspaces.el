;;; niwa-collaboration-host-workspaces.el --- Host workspace actions -*- lexical-binding: t; -*-

;;; Commentary:

;; A host lists the primary lobbies already running in this Emacs.  Only
;; publication and display names are extra state.  Key them by the lobby's
;; credential generation, not a path that a new project might later reuse.

;;; Code:

(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-lobby)

;; `niwa-chat'
(declare-function niwa--workspace-sessions "niwa-chat" (workspace))
(autoload 'niwa--workspace-sessions "niwa-chat")

;; `niwa-collaboration-host'
(declare-function niwa-collaboration-host-refresh "niwa-collaboration-host" ())

;; `niwa-collaboration-invitation'
(declare-function niwa-collaboration-invitation-forget-workspace
                  "niwa-collaboration-invitation" (workspace))
(declare-function niwa-collaboration-invitation-unshare
                  "niwa-collaboration-invitation" (workspace))

;; `niwa-connector-settings'
(declare-function niwa-connections--instance "niwa-connector-settings" (workspace connection))
(declare-function niwa-connections--names "niwa-connector-settings" (workspace))
(autoload 'niwa-connections--names "niwa-connector-settings")

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule-list "niwa-workspace-schedule" (workspace))
(autoload 'niwa-workspace-schedule-list "niwa-workspace-schedule")

(defcustom niwa-collaboration-host-directory nil
  "Directory for host-managed workspaces, or nil to disable creation.
Only immediate, non-symlink children created through this host can be
deleted through the browser.  Existing desktop folders are never adopted."
  :type '(choice (const :tag "Do not manage folders" nil) directory)
  :group 'niwa)

(defvar niwa-collaboration-host--settings nil
  "Alist of lobby id to host-only settings.")

(defun niwa-collaboration-host--settings-path ()
  "Return the private host settings path."
  (file-name-concat niwa-user-dir "host-workspaces.eld"))

(defun niwa-collaboration-host--load-settings ()
  "Read the host settings without mistaking damage for an empty list."
  (let* ((path (niwa-collaboration-host--settings-path))
         (data (when (file-exists-p path) (niwa--read-data-file path))))
    (when (and (file-exists-p path)
               (not (and (consp data) (proper-list-p data)
                         (cl-every (lambda (item)
                                     (and (consp item) (stringp (car item))
                                          (proper-list-p (cdr item))))
                                   data))))
      (error "Cannot read host workspace settings"))
    (setq niwa-collaboration-host--settings data)))

(defun niwa-collaboration-host--get (lobby key)
  "Return the setting KEY for LOBBY."
  (plist-get (cdr (assoc (plist-get lobby :room-id)
                         niwa-collaboration-host--settings)) key))

(defun niwa-collaboration-host--put (lobby key value)
  "Persist LOBBY's setting KEY as VALUE before advertising it."
  (let* ((id (plist-get lobby :room-id))
         (old (copy-sequence (cdr (assoc id niwa-collaboration-host--settings))))
         (next (cons (cons id (plist-put old key value))
                     (assoc-delete-all id (copy-sequence niwa-collaboration-host--settings)))))
    (niwa--write-private-data-file (niwa-collaboration-host--settings-path) next)
    (setq niwa-collaboration-host--settings next)))

(defun niwa-collaboration-host-published-p (workspace)
  "Return non-nil if WORKSPACE is published to host guests."
  (when-let* ((lobby (niwa-collaboration-lobby--find workspace)))
    (eq t (niwa-collaboration-host--get lobby :published))))

(defun niwa-collaboration-host-rotate-workspace (old new)
  "Keep host settings across an explicit lobby rotation from OLD to NEW.
Do not carry anything over when credentials were lost or a path reused."
  (when-let* ((entry (assoc (plist-get old :room-id) niwa-collaboration-host--settings)))
    (let ((next (cons (cons (plist-get new :room-id) (cdr entry))
                      (remq entry niwa-collaboration-host--settings))))
      (niwa--write-private-data-file (niwa-collaboration-host--settings-path) next)
      (setq niwa-collaboration-host--settings next))))

(defun niwa-collaboration-host--identity (root)
  "Return ROOT's local directory identity under the managed directory."
  (when (and niwa-collaboration-host-directory root
             (not (file-remote-p root))
             (not (file-remote-p niwa-collaboration-host-directory)))
    (let* ((dir (directory-file-name (expand-file-name root)))
           (parent (file-name-as-directory (expand-file-name niwa-collaboration-host-directory))))
      (when (and (equal (file-name-directory dir) parent)
                 (not (string-prefix-p "." (file-name-nondirectory dir))))
        (when-let* ((attrs (file-attributes dir))
                    ((eq t (file-attribute-type attrs))))
          (list dir (file-attribute-device-number attrs) (file-attribute-inode-number attrs)))))))

(defun niwa-collaboration-host-managed-p (workspace)
  "Return non-nil for a WORKSPACE created and still owned by the host."
  (when-let* ((lobby (niwa-collaboration-lobby--find workspace))
              (created (niwa-collaboration-host--get lobby :managed)))
    (equal created (niwa-collaboration-host--identity (niwa-workspace-root workspace)))))

(defun niwa-collaboration-host--name (lobby)
  "Return the display name for LOBBY without moving its checkout."
  (or (niwa-collaboration-host--get lobby :name) (plist-get lobby :project)))

(defun niwa-collaboration-host--resolve (id)
  "Return the live primary workspace with opaque ID, or refuse."
  (or (and (stringp id)
           (cl-loop for lobby being the hash-values of niwa-collaboration-lobby--lobbies
                    when (equal id (niwa-collaboration--workspace-key lobby))
                    return (plist-get lobby :workspace)))
      (user-error "This workspace is no longer available")))

(defun niwa-collaboration-host--rows (owner)
  "Return the live workspace rows visible to a host guest or OWNER."
  (let (rows)
    (maphash
     (lambda (_root lobby)
       (let* ((ws (plist-get lobby :workspace))
              (published (niwa-collaboration-host-published-p ws)))
         (when (or owner published)
           (push (list :id (niwa-collaboration--workspace-key lobby)
                       :name (niwa-collaboration-host--name lobby)
                       :published (or published :json-false)
                       :managed (or (and owner (niwa-collaboration-host-managed-p ws)) :json-false)
                       :generation (and owner (plist-get lobby :room-id)))
                 rows))))
     niwa-collaboration-lobby--lobbies)
    (vconcat (sort rows (lambda (a b) (string-lessp (plist-get a :name) (plist-get b :name)))))))

(defun niwa-collaboration-host--valid-name (name)
  "Validate NAME as one ordinary local directory component."
  (unless (and (stringp name) (<= 1 (length name) 80)
               (equal name (string-trim name))
               (string-match-p "\\`[[:alnum:]][[:alnum:] ._-]*\\'" name))
    (user-error "Use a name starting with a letter or number, without slashes"))
  name)

(defun niwa-collaboration-host-create (name)
  "Create a private workspace named NAME and return its lobby.
The operator supplies `niwa-collaboration-host-directory'.  Never take
over an existing directory, including on retry after a failed start."
  (unless (and niwa-collaboration-host-directory
               (not (file-remote-p niwa-collaboration-host-directory))
               (file-directory-p niwa-collaboration-host-directory))
    (user-error "Workspace creation is not configured on this host"))
  (let ((root (file-name-as-directory
               (expand-file-name (niwa-collaboration-host--valid-name name)
                                 niwa-collaboration-host-directory))))
    (when (or (file-exists-p root) (file-symlink-p (directory-file-name root)))
      (user-error "That workspace already exists"))
    (make-directory root)
    (let ((ws (niwa-workspace-for-directory root)))
      (unless (equal root (niwa-workspace-root ws))
        (delete-directory root)
        (user-error "Choose a workspace directory outside an existing project"))
      (let ((lobby (niwa-collaboration-lobby-start root)))
        (niwa-collaboration-host--put lobby :managed (niwa-collaboration-host--identity root))
        (niwa-collaboration-host-refresh)
        lobby))))

(defun niwa-collaboration-host--publish (lobby enabled)
  "Set host publication of LOBBY to ENABLED, preserving direct invitations."
  (niwa-collaboration-host--put lobby :published enabled)
  (unless enabled
    (niwa-collaboration-invitation-unshare (plist-get lobby :workspace))))

(defun niwa-collaboration-host--delete (lobby frame)
  "Delete a managed LOBBY's local workspace after confirmation in FRAME."
  (let* ((ws (plist-get lobby :workspace))
         (root (niwa-workspace-root ws))
         (created (niwa-collaboration-host--get lobby :managed)))
    (unless (and (eq t (plist-get frame :confirm))
                 (equal (plist-get frame :generation) (plist-get lobby :room-id))
                 (equal (plist-get frame :name) (niwa-collaboration-host--name lobby))
                 (niwa-collaboration-host-managed-p ws))
      (user-error "Confirm deletion of a host-created workspace"))
    (when (or (niwa--workspace-sessions ws)
              (niwa-workspace-schedule-list ws)
              (seq-some (lambda (name) (niwa-connections--instance ws name))
                        (niwa-connections--names ws))
              (cl-loop for room being the hash-values of niwa-collaboration-artifact-room--rooms
                       thereis (eq ws (plist-get room :workspace))))
      (user-error "Close sessions, stop connections and artifact shares, and remove schedules first"))
    (niwa-collaboration-invitation-forget-workspace ws)
    (niwa-collaboration-lobby--stop lobby 'workspace-deleted)
    (unless (equal created (niwa-collaboration-host--identity root))
      (user-error "Workspace folder changed; deletion stopped"))
    (delete-directory (directory-file-name root) t)
    (remhash (cons (niwa-workspace-type ws) (niwa-workspace-id ws)) niwa-workspace--registry)))

(defun niwa-collaboration-host--action (frame)
  "Perform an authenticated host owner's workspace action in FRAME."
  (let* ((action (plist-get frame :action))
         (name (plist-get frame :name))
         (lobby (unless (equal action "create")
                  (niwa-collaboration-lobby--find
                   (niwa-collaboration-host--resolve (plist-get frame :id))))))
    (pcase action
      ("create" (niwa-collaboration-host-create name))
      ("rename"
       (niwa-collaboration-host--put lobby :name (niwa-collaboration-host--valid-name name))
       (niwa-collaboration-lobby--broadcast-listing lobby))
      ("share" (niwa-collaboration-host--publish lobby t))
      ("unshare" (niwa-collaboration-host--publish lobby nil))
      ("delete" (niwa-collaboration-host--delete lobby frame))
      (_ (user-error "Unknown workspace action")))))

(provide 'niwa-collaboration-host-workspaces)
;;; niwa-collaboration-host-workspaces.el ends here
