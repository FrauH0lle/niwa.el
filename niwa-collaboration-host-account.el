;;; niwa-collaboration-host-account.el --- Host account controls -*- lexical-binding: t; -*-

;;; Commentary:

;; Owner-only provider sign-in, status, sign-out and API-key storage for the
;; private host lobby, so an owner can sign in without any session.  Browser
;; login reuses `niwa-auth'.  API keys live in a private file under
;; `niwa-user-dir' and reach each backend through its `key' slot; neither
;; keys, login codes nor tokens appear in frames to other peers, logs or
;; errors.  The host room calls `niwa-collaboration-host-account-handle' for
;; "account-refresh", "account-usage" and "account-action" frames and
;; `niwa-collaboration-host-account-send' on an owner's hello.  "account-usage"
;; answers with the plain subscription quota readings the Emacs usage reader
;; already provides, for that owner only.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-auth)
(require 'niwa-collaboration)
(require 'niwa-utilities)
;; Host authority is decided there; load it when present, never assume it.
(require 'niwa-collaboration-invitation nil t)

;; `niwa-structs'
(defvar niwa-user-dir)

;; `niwa-claude-code-backend'
(declare-function niwa-claude-code-register "niwa-claude-code-backend" ())

;; `niwa-collaboration-guest'
(declare-function niwa-collaboration--request-id-p "niwa-collaboration-guest" (value))
(autoload 'niwa-collaboration--request-id-p "niwa-collaboration-guest")

;; `niwa-collaboration-invitation'
(declare-function niwa-collaboration-host-authority-p "niwa-collaboration-invitation" (room guest))

;; `niwa-utilities'
(declare-function niwa--read-data-file "niwa-utilities" (path))
(declare-function niwa--write-private-data-file "niwa-utilities" (path value))

;; `niwa-subscription-usage-provider'
(declare-function niwa-subscription-usage-provider-backends "niwa-subscription-usage-provider" ())
(declare-function niwa-subscription-usage-provider-model "niwa-subscription-usage-provider"
                  (backend current session-model))
(declare-function niwa-subscription-usage-provider-readings "niwa-subscription-usage-provider"
                  (backend callback))

;; `niwa-collaboration-transport'
(declare-function niwa-collaboration--transport-open-p "niwa-collaboration-transport" (transport))
(autoload 'niwa-collaboration--transport-open-p "niwa-collaboration-transport")

(defvar niwa-collaboration-host-account-changed-hook nil
  "Functions called with a BACKEND whose stored API key was set or cleared.")

(defvar niwa-collaboration-host-account--rooms nil
  "Rooms that have shown account state to an owner.")

(defvar niwa-collaboration-host-account--originals (make-hash-table :test #'eq :weakness 'key)
  "Each key-wrapped backend's own key, wrapped in a list.")

;;
;;; API-key store

(defun niwa-collaboration-host-account--keys ()
  "Return the stored API keys as an alist of (BACKEND-NAME . KEY)."
  (let ((keys (niwa--read-data-file (file-name-concat niwa-user-dir "api-keys.eld"))))
    (and (proper-list-p keys)
         (seq-filter (lambda (entry) (and (consp entry) (stringp (car entry)) (stringp (cdr entry))))
                     keys))))

(defun niwa-collaboration-host-account--key-backend-p (backend)
  "Return non-nil when BACKEND authenticates with a configurable API key.
A backend configured without a key, such as a local server, is not offered."
  (and (not (niwa-auth-supported-p backend)) (gptel-backend-key backend) t))

(defun niwa-collaboration-host-account--install (backend)
  "Make BACKEND prefer its stored key over the key it was configured with."
  (unless (gethash backend niwa-collaboration-host-account--originals)
    (let ((original (gptel-backend-key backend))
          (name (gptel-backend-name backend)))
      (puthash backend (list original) niwa-collaboration-host-account--originals)
      (setf (gptel-backend-key backend)
            (lambda ()
              (or (cdr (assoc name (niwa-collaboration-host-account--keys)))
                  (if (functionp original) (funcall original) original)))))))

(defun niwa-collaboration-host-account--providers ()
  "Return (NAME BACKEND KIND) for every provider an owner can configure."
  (when (require 'niwa-claude-code-backend nil t) (niwa-claude-code-register))
  (cl-loop for (name . backend) in gptel--known-backends
           for kind = (cond ((niwa-auth-supported-p backend) 'login)
                            ((niwa-collaboration-host-account--key-backend-p backend) 'api-key))
           when kind collect (list name backend kind)))

(defun niwa-collaboration-host-account-install ()
  "Apply stored API keys to their backends.  Call at host start."
  (dolist (provider (niwa-collaboration-host-account--providers))
    (when (eq 'api-key (nth 2 provider))
      (niwa-collaboration-host-account--install (nth 1 provider)))))

(defun niwa-collaboration-host-account-key-stored-p (backend)
  "Return non-nil when an owner stored an API key for BACKEND."
  (and (assoc (gptel-backend-name backend) (niwa-collaboration-host-account--keys)) t))

(defun niwa-collaboration-host-account--set-key (backend value)
  "Store VALUE as BACKEND's API key, or clear it when VALUE is nil."
  (let ((name (gptel-backend-name backend)))
    (niwa-collaboration-host-account--install backend)
    (niwa--write-private-data-file
     (file-name-concat niwa-user-dir "api-keys.eld")
     (append (and value (list (cons name value)))
             (seq-remove (lambda (entry) (equal name (car entry)))
                         (niwa-collaboration-host-account--keys))))
    (run-hook-with-args 'niwa-collaboration-host-account-changed-hook backend)))

;;
;;; Frames

(defun niwa-collaboration-host-account--row (name backend kind)
  "Return the safe owner-visible row for provider NAME.
BACKEND is its gptel backend and KIND `login' or `api-key'."
  (let* ((login (eq kind 'login))
         (state (and login (niwa-auth-state backend)))
         (signed (if login (niwa-auth-signed-in-p backend)
                   (niwa-collaboration-host-account-key-stored-p backend)))
         (status (cond ((member (plist-get state :status) '("login" "refreshing" "failed"))
                        (plist-get state :status))
                       (signed "ready")
                       (t "signed-out"))))
    (append (list :id name :name name :kind (if login "login" "api-key")
                  :signedIn (if signed t :json-false) :status status)
            (and state (plist-get state :message) (list :message (plist-get state :message)))
            (and (equal status "login") (plist-get state :url) (list :url (plist-get state :url)))
            (and (equal status "login") (plist-get state :code) (list :code (plist-get state :code)))
            (and (equal status "login") (plist-get state :id) (list :opId (plist-get state :id))))))

(defun niwa-collaboration-host-account--frame ()
  "Return the current account frame."
  (let ((rows (mapcar (lambda (provider) (apply #'niwa-collaboration-host-account--row provider))
                      (niwa-collaboration-host-account--providers))))
    (list :t "account"
          :configured (if (cl-some (lambda (row) (eq t (plist-get row :signedIn))) rows) t :json-false)
          :providers (vconcat rows))))

(defun niwa-collaboration-host-account--authority (room peer)
  "Return PEER's guest plist when it may change ROOM's host accounts.
Host authority belongs to the host owner link and to host-scoped co-owner
invitations alike, never to an invitation limited to a workspace.  The
predicate that says so is required: without it nobody has authority."
  (when-let* ((guest (niwa-collaboration--guest room peer))
              ((plist-get guest :owner))
              ;; A peer of a revoked invitation proves nothing any longer.
              ((niwa-collaboration--peer-credentials room peer))
              ((fboundp 'niwa-collaboration-host-authority-p))
              ((niwa-collaboration-host-authority-p room guest)))
    guest))

(defun niwa-collaboration-host-account-authorized-p (room peer frame)
  "Return non-nil when PEER may act on host accounts through FRAME.
It must be a host-authority owner whose FRAME proves the owner token PEER's
own link carries: ROOM's for the host link, an invitation's for its co-owner."
  (and (niwa-collaboration-host-account--authority room peer)
       (niwa-collaboration--owner-token-proved-p room peer frame)))

(defun niwa-collaboration-host-account-send (room peer)
  "Send ROOM's account state to PEER when it may manage host accounts."
  (when (niwa-collaboration-host-account--authority room peer)
    (cl-pushnew room niwa-collaboration-host-account--rooms)
    (niwa-collaboration--send-guarded room peer (niwa-collaboration-host-account--frame))))

(defun niwa-collaboration-host-account--broadcast (&rest _)
  "Send every room's account managers the current state."
  (setq niwa-collaboration-host-account--rooms
        (cl-remove-if-not (lambda (room)
                            (when-let* ((transport (plist-get room :transport)))
                              (niwa-collaboration--transport-open-p transport)))
                          niwa-collaboration-host-account--rooms))
  (dolist (room niwa-collaboration-host-account--rooms)
    (when-let* ((guests (plist-get room :guests)))
      (maphash (lambda (peer _guest) (niwa-collaboration-host-account-send room peer)) guests))))
(add-hook 'niwa-auth-changed-hook #'niwa-collaboration-host-account--broadcast)
(add-hook 'niwa-collaboration-host-account-changed-hook
          #'niwa-collaboration-host-account--broadcast)

;;
;;; Actions

(defun niwa-collaboration-host-account--usage (room peer req)
  "Send PEER in ROOM the plain quota readings of every subscription backend.
REQ, the browser's request id or nil, is echoed so it can drop stale answers.
Each entry carries the backend name and its readings or a short error; the
provider's readings have no account, plan, credit or credential field."
  (require 'niwa-subscription-usage-provider)
  (let* ((backends (mapcar #'car (niwa-subscription-usage-provider-backends)))
         (entries (make-vector (length backends) nil))
         (pending (length backends))
         (slot 0))
    (cl-flet ((done () (niwa-collaboration--send-guarded
                        room peer (append (list :t "account-usage")
                                          (and req (list :reqId req))
                                          (list :providers entries)))))
      (if (zerop pending)
          (done)
        (dolist (backend backends)
          (let ((slot slot)
                (backend backend)
                (gptel-model (niwa-subscription-usage-provider-model backend nil nil)))
            (niwa-subscription-usage-provider-readings
             backend
             (lambda (readings error)
               (aset entries slot
                     (append (list :name (gptel-backend-name backend))
                             (if error
                                 (list :error
                                       (cond ((not (stringp error)) "Usage unavailable")
                                             ;; Emacs commands mean nothing to a browser user.
                                             ((string-search "M-x" error)
                                              "Sign in again under Account, then refresh.")
                                             (t (truncate-string-to-width error 200 nil nil "…"))))
                               (list :readings
                                     (vconcat
                                      (mapcar (lambda (reading)
                                                (list :quota (plist-get reading :quota)
                                                      :window (plist-get reading :window)
                                                      :usedPercent (plist-get reading :used-percent)
                                                      :resets (plist-get reading :resets)))
                                              readings))))))
               (when (zerop (cl-decf pending)) (done)))))
          (cl-incf slot))))))

(defun niwa-collaboration-host-account--perform (frame)
  "Apply FRAME's closed account action.  Signal `user-error' to refuse it."
  (let* ((action (plist-get frame :action))
         (value (plist-get frame :value))
         (provider (assoc (plist-get frame :provider)
                          (niwa-collaboration-host-account--providers)))
         (backend (nth 1 provider))
         (login (eq 'login (nth 2 provider))))
    (unless provider (user-error "Unknown provider"))
    (pcase action
      ("login" (unless login (user-error "This provider has no browser sign-in"))
       (niwa-auth-start backend))
      ("login-code" (unless login (user-error "This provider has no browser sign-in"))
       (niwa-auth-submit-code backend (plist-get frame :id) value))
      ("cancel-login" (unless login (user-error "This provider has no browser sign-in"))
       (niwa-auth-cancel backend))
      ((or "sign-out" "api-key-clear")
       (if login (niwa-auth-sign-out backend)
         (niwa-collaboration-host-account--set-key backend nil)))
      ("api-key-set"
       (when login (user-error "This provider signs in with a browser"))
       (let ((key (and (stringp value) (string-trim value))))
         ;; Printable ASCII without spaces: every provider key is; refusing
         ;; the rest catches a pasted sentence before it is stored.
         (unless (and key (string-match-p "\\`[!-~]\\{8,512\\}\\'" key))
           (user-error "That does not look like an API key"))
         (niwa-collaboration-host-account--set-key backend key)))
      (_ (user-error "Unknown account action")))))

(defun niwa-collaboration-host-account-handle (room peer frame)
  "Handle account FRAME from PEER in the host ROOM.
Only an owner link that proves its token and holds host authority may act."
  (when (niwa-collaboration-host-account-authorized-p room peer frame)
    (cl-pushnew room niwa-collaboration-host-account--rooms)
    (pcase (plist-get frame :t)
      ("account-refresh" (niwa-collaboration-host-account-send room peer))
      ("account-usage"
       (niwa-collaboration-host-account--usage
        room peer (let ((req (plist-get frame :reqId)))
                    (and (niwa-collaboration--request-id-p req) req))))
      (_
       (when-let* ((req (plist-get frame :reqId))
                   ((niwa-collaboration--request-id-p req)))
         (let ((failure
                ;; Never report the underlying error: it could quote the frame.
                (condition-case err
                    (progn (niwa-collaboration-host-account--perform frame) nil)
                  (user-error (error-message-string err))
                  (error "The account change failed"))))
           (niwa-collaboration--send-guarded
            room peer (append (list :t "account-action" :reqId req)
                              (if failure (list :ok :json-false :message failure) (list :ok t))))
           (niwa-collaboration-host-account--broadcast)))))))

(provide 'niwa-collaboration-host-account)
;;; niwa-collaboration-host-account.el ends here
