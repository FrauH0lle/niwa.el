;;; niwa-collaboration-host.el --- Owner-only host overview -*- lexical-binding: t; -*-

;;; Commentary:

;; A separately revocable collaboration room for the owner.  A workspace
;; lobby cannot dispatch host frames or start another workspace's lobby.

;;; Code:

(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-owner)
(require 'niwa-collaboration-transport)
(require 'niwa-utilities)

(defvar niwa-collaboration-host--room nil
  "The running host overview room, or nil.")

(defun niwa-collaboration-host--credentials-path ()
  "Return the path to the host room credentials."
  (file-name-concat niwa-user-dir "host-link"))

(defun niwa-collaboration-host--open-lobby (root)
  "Return ROOT's lobby, starting it only if still recorded."
  (unless (member root (niwa-collaboration-lobby--intended))
    (user-error "This lobby is not recorded; start it in Emacs first"))
  (or (gethash root niwa-collaboration-lobby--lobbies)
      (progn
        (unless (and (file-directory-p root)
                     (equal root (niwa-workspace-root (niwa-workspace-for-directory root))))
          (user-error "This workspace is no longer available"))
        (niwa-collaboration-lobby-start root))))

(defun niwa-collaboration-host--send-overview (room peer)
  "Send ROOM's project and notice snapshots to owner PEER."
  (let ((roots (niwa-collaboration-lobby--intended)))
    (niwa-collaboration--transport-send
     (plist-get room :transport) peer
     (list :t "host-overview" :host (system-name) :timeZone (niwa-host-time-zone) :projects
           (vconcat
            (mapcar (lambda (root)
                      (let ((lobby (gethash root niwa-collaboration-lobby--lobbies)))
                        (list :id root :project (or (plist-get lobby :project)
                                                    (file-name-nondirectory (directory-file-name root)))
                              :running (if lobby t :json-false))))
                    roots))))
    (niwa-collaboration-lobby--send-notices room peer (vconcat roots))))

(defun niwa-collaboration-host--open (room peer frame)
  "Open FRAME's recorded lobby for owner PEER in ROOM alone."
  (when-let* ((req (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p req)))
    (let ((result (condition-case err
                      (list :ok t :link
                            (plist-get (niwa-collaboration-host--open-lobby (plist-get frame :id)) :link-owner))
                    (user-error (list :ok :json-false :message (cadr err)))
                    (inhibited-interaction (list :ok :json-false :message niwa-collaboration-needs-host-message))
                    (error
                     (niwa-diagnostic-warning 'global 'niwa (error-message-string err))
                     (list :ok :json-false :message "Could not open this lobby; check Emacs")))))
      (niwa-collaboration--transport-send
       (plist-get room :transport) peer (append (list :t "host-open" :reqId req) result)))))

(defun niwa-collaboration-host--dispatch (room peer frame)
  "Handle FRAME from PEER, exclusively on the running host ROOM."
  (when (eq room niwa-collaboration-host--room)
    (if (equal (plist-get frame :t) "hello")
        (unless (plist-member frame :scheduleWorkspace)
          (when-let* ((guest (niwa-collaboration--admit-hello room peer frame)))
            (if (plist-get guest :owner)
                (niwa-collaboration-host--send-overview room peer)
              (remhash peer (plist-get room :guests))
              (niwa-collaboration--transport-send
               (plist-get room :transport) peer
               (list :t "error" :code "host-owner-required"
                     :message "This host overview requires an owner link")))))
      (when (niwa-collaboration--owner room peer)
        (pcase (plist-get frame :t)
          ("host-refresh" (niwa-collaboration-host--send-overview room peer))
          ("host-open" (niwa-collaboration-host--open room peer frame))
          ("notice-action"
           (niwa-collaboration-lobby--notice-action
            room peer frame #'niwa-collaboration-host--open-lobby)))))))

;;;###autoload
(defun niwa-collaboration-host-start ()
  "Start and return the owner-only host room, keeping its existing link."
  (interactive)
  (unless (require 'websocket nil t)
    (user-error "Collaboration requires the 'websocket' package; install it first"))
  (or niwa-collaboration-host--room
      (let* ((origins (niwa-collaboration--relay-origins))
             (credentials (niwa-collaboration--credentials (niwa-collaboration-host--credentials-path) t))
             (id (plist-get credentials :room-id))
             (key (plist-get credentials :key))
             (guests (make-hash-table :test #'eql))
             (link (plist-get (niwa-collaboration--links
                              (cdr origins) id key (plist-get credentials :write-token)
                              (plist-get credentials :owner-token)) :link-owner))
             (room (append (list :transport nil :guests guests :link-owner link) credentials))
             (intent (niwa-collaboration-host--intent-path)))
        (unless (file-exists-p intent) (niwa--write-private-data-file intent t))
        (setf (plist-get room :transport)
              (niwa-collaboration--transport-open
               (format "%s/host/%s" (car origins) id) key
               :headers (niwa-collaboration--host-headers)
               :on-frame (lambda (peer frame)
                           (niwa-collaboration--guard-guest-frame room peer frame
                                                                 #'niwa-collaboration-host--dispatch))
               :on-control (lambda (event peer) (when (eq event 'peer-left) (remhash peer guests)))
               :on-state (lambda (state) (when (eq state 'down) (clrhash guests)))))
        (setq niwa-collaboration-host--room room))))

;;;###autoload
(defun niwa-collaboration-host-link ()
  "Return the host owner link, starting the host room if needed.
Interactively print it in Emacs.  Treat it as a password."
  (interactive)
  (let ((link (plist-get (niwa-collaboration-host-start) :link-owner)))
    (when (called-interactively-p 'interactive) (message "%s" link))
    link))

(defun niwa-collaboration-host--close (reason)
  "Close the host room, telling guests REASON."
  (when-let* ((room niwa-collaboration-host--room)
              (transport (plist-get room :transport)))
    (setq niwa-collaboration-host--room nil)
    (unwind-protect
        (maphash (lambda (peer _guest)
                   (ignore-errors (niwa-collaboration--transport-send
                                   transport peer (list :t "bye" :reason reason))))
                 (plist-get room :guests))
      (niwa-collaboration--transport-stop transport))))

;;;###autoload
(defun niwa-collaboration-host-stop ()
  "Stop serving the host link, without changing credentials or lobbies."
  (interactive)
  (let ((intent (niwa-collaboration-host--intent-path)))
    (when (file-exists-p intent) (delete-file intent)))
  (niwa-collaboration-host--close "user-stop"))

;;;###autoload
(defun niwa-collaboration-host-rotate ()
  "Replace just the host link credentials, reconnecting if it was running."
  (interactive)
  (niwa-collaboration--credentials (niwa-collaboration-host--credentials-path) t t)
  (when niwa-collaboration-host--room
    (niwa-collaboration-host--close "rotated")
    (niwa-collaboration-host-start)))

(provide 'niwa-collaboration-host)
;;; niwa-collaboration-host.el ends here
