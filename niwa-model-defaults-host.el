;;; niwa-model-defaults-host.el --- Host owner's model settings -*- lexical-binding: t -*-

;;; Commentary:

;; The browser surface of `niwa-model-defaults', for the private host lobby.
;; The host room calls `niwa-model-defaults-send' on an owner's hello and
;; `niwa-model-defaults-handle' for "model-defaults-action" frames.  Only a
;; host-authority owner that proves the owner token may read or change the
;; settings (`niwa-collaboration-host-account-authorized-p'); every change
;; and every sign-in change is sent again to the owners that have seen it.
;; A finished sign-in or a stored key makes that provider the `default' role
;; when nobody chose one, the host's own default cannot serve and it is the
;; only usable provider, so a fresh host owner gets a working chat without
;; opening Models.  Sign-out and key removal never change a choice.
;; Frames carry labels, models and reasons, never credentials.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-model-defaults)
(require 'niwa-launch-policy)
(require 'niwa-collaboration)
(require 'niwa-collaboration-host-account)

(declare-function niwa-collaboration--request-id-p "niwa-collaboration-guest" (value))
(autoload 'niwa-collaboration--request-id-p "niwa-collaboration-guest")
(declare-function niwa-collaboration--transport-open-p "niwa-collaboration-transport" (transport))
(autoload 'niwa-collaboration--transport-open-p "niwa-collaboration-transport")

(defvar niwa-model-defaults-host--rooms nil
  "Rooms that have shown model settings to an owner.")

(defun niwa-model-defaults-host--plist (&rest pairs)
  "Return the keyword PAIRS whose value is non-nil, as a frame plist."
  (cl-loop for (key value) on pairs by #'cddr
           when value append (list key value)))

(defun niwa-model-defaults-host--name (symbol)
  "Return SYMBOL's name, or nil."
  (and symbol (symbol-name symbol)))

(defun niwa-model-defaults-host--launch (workload)
  "Return what a launch naming WORKLOAD would use now, as frame fields."
  (condition-case err
      (let ((launch (niwa-launch-resolve (and workload (list :workload workload)))))
        (niwa-model-defaults-host--plist
         :provider (plist-get launch :provider)
         :effort (niwa-model-defaults-host--name (plist-get launch :effort))
         :reason (symbol-name (plist-get launch :reason))))
    (niwa-launch-rejected (list :blocked (cadr (cdr err))))
    (error (list :blocked "This launch cannot be checked"))))

(defun niwa-model-defaults-host--role (status)
  "Return the frame row for role STATUS."
  (let* ((role (plist-get status :role))
         (provider (plist-get status :provider))
         (effort (niwa-model-defaults-host--name (plist-get status :effort)))
         (source (plist-get status :source)))
    (niwa-model-defaults-host--plist
     :role (symbol-name role)
     :provider provider :effort effort
     :source (niwa-model-defaults-host--name source)
     :available (if (plist-get status :available) t :json-false)
     :reason (plist-get status :reason)
     :effective (and provider (format "%s (%s)" provider (or effort "default effort")))
     :explain (pcase source
                ('host "Host default: nothing chosen yet")
                ('default (and (not (eq role 'default)) "Follows the default"))
                (_ "Set for this role"))
     :remembered
     (vconcat
      (mapcar (lambda (entry)
                (niwa-model-defaults-host--plist
                 :backend (car entry) :model (plist-get (cdr entry) :model)
                 :effort (niwa-model-defaults-host--name
                          (plist-get (cdr entry) :effort))))
              (plist-get status :remembered)))
     ;; What a new launch resolves to, not what a running session uses.
     :launch (pcase role
               ('task (niwa-model-defaults-host--launch nil))
               ('worker (niwa-model-defaults-host--launch 'verifier))))))

(defun niwa-model-defaults-host--provider (name backend)
  "Return the frame row for registered provider NAME and BACKEND."
  (let ((problem (niwa-model-defaults-backend-problem backend)))
    (niwa-model-defaults-host--plist
     :backend name :available (if problem :json-false t) :reason problem
     :models
     (vconcat
      (mapcar (lambda (model)
                (niwa-model-defaults-host--plist
                 :id (gptel--model-name model)
                 :efforts (vconcat (mapcar #'symbol-name
                                           (niwa-model-supported-efforts model)))))
              (gptel-backend-models backend))))))

(defun niwa-model-defaults-host--frame ()
  "Return the current model-settings frame."
  (niwa-model-defaults-register-providers)
  (list :t "model-defaults"
        :hosted (if niwa-model-defaults-hosted t :json-false)
        :roles (vconcat (mapcar #'niwa-model-defaults-host--role
                                (niwa-model-defaults-status)))
        :providers (vconcat (cl-loop for (name . backend) in gptel--known-backends
                                     collect (niwa-model-defaults-host--provider
                                              name backend)))
        :launchProviders (vconcat (niwa-launch-allowed-providers))))

(defun niwa-model-defaults-send (room peer)
  "Send ROOM's model settings to PEER when it may manage the host."
  (when (niwa-collaboration-host-account--authority room peer)
    (cl-pushnew room niwa-model-defaults-host--rooms)
    (niwa-model-defaults--sync-host)
    (niwa-collaboration--send-guarded room peer (niwa-model-defaults-host--frame))))

(defun niwa-model-defaults-host--broadcast (&rest _)
  "Send every room's owners the current settings."
  (setq niwa-model-defaults-host--rooms
        (cl-remove-if-not (lambda (room)
                            (when-let* ((transport (plist-get room :transport)))
                              (niwa-collaboration--transport-open-p transport)))
                          niwa-model-defaults-host--rooms))
  (dolist (room niwa-model-defaults-host--rooms)
    (when-let* ((guests (plist-get room :guests)))
      (maphash (lambda (peer _guest) (niwa-model-defaults-send room peer)) guests))))
(add-hook 'niwa-model-defaults-changed-hook #'niwa-model-defaults-host--broadcast)
(add-hook 'niwa-auth-changed-hook #'niwa-model-defaults-host--broadcast)

(defun niwa-model-defaults-host--adopt (backend)
  "Make BACKEND the `default' role if it just became usable and none was chosen.
Only a default nobody chose (source `host') that cannot serve is replaced, and
only when BACKEND is the one usable provider: an owner's own choice stays,
unusable or not, and Models shows its reason.  The provider's first model
serves; the owner can change it."
  (when (and niwa-model-defaults-hosted
             (not (niwa-model-defaults-backend-problem backend)))
    (let ((row (seq-find (lambda (row) (eq 'default (plist-get row :role)))
                         (niwa-model-defaults-status)))
          (usable (cl-remove-if (lambda (provider)
                                  (niwa-model-defaults-backend-problem (nth 1 provider)))
                                (niwa-collaboration-host-account--providers))))
      (when (and (eq 'host (plist-get row :source))
                 (not (plist-get row :available))
                 usable (null (cdr usable)) (eq backend (nth 1 (car usable))))
        (condition-case nil
            (niwa-model-defaults-select
             'default (caar usable)
             (gptel--model-name (car (gptel-backend-models backend))))
          (user-error nil))))))

(defun niwa-model-defaults-host--signed-in (backend state)
  "Adopt BACKEND after a finished sign-in; STATE is its safe auth state.
A sign-out, a cancelled or failed login and a renewal in progress adopt nothing."
  (when (equal "ready" (plist-get state :status))
    (niwa-model-defaults-host--adopt backend)))

(defun niwa-model-defaults-host--key-changed (backend)
  "Adopt BACKEND after its API key was stored, not after it was removed."
  (when (niwa-collaboration-host-account-key-stored-p backend)
    (niwa-model-defaults-host--adopt backend)))
(add-hook 'niwa-auth-changed-hook #'niwa-model-defaults-host--signed-in)
(add-hook 'niwa-collaboration-host-account-changed-hook #'niwa-model-defaults-host--key-changed)
;; Storing or clearing a key changes which providers Models can offer.
(add-hook 'niwa-collaboration-host-account-changed-hook #'niwa-model-defaults-host--broadcast)

(defun niwa-model-defaults-host--perform (frame)
  "Apply FRAME's closed model-settings action.  Signal `user-error' to refuse."
  (let* ((action (plist-get frame :action))
         (role (cl-find (plist-get frame :role) niwa-model-default-roles
                        :key #'symbol-name :test #'equal))
         (effort (plist-get frame :effort)))
    (unless (member action '("refresh" "select" "clear"))
      (user-error "Unknown model action"))
    (unless (or (equal action "refresh") role)
      (user-error "Unknown model role"))
    (pcase action
      ("clear" (niwa-model-defaults-clear role))
      ("select"
       (unless (and (stringp (plist-get frame :provider))
                    (or (null (plist-get frame :model)) (stringp (plist-get frame :model)))
                    (or (null effort) (stringp effort)))
         (user-error "Invalid model choice"))
       (niwa-model-defaults-select
        role (plist-get frame :provider) (plist-get frame :model)
        (cond ((null effort) nil)
              ((equal effort "default") 'default)
              ((intern-soft effort))
              (t (user-error "Unknown reasoning effort"))))))))

(defun niwa-model-defaults-handle (room peer frame)
  "Handle model-settings FRAME from PEER in the host ROOM.
Only an owner link that proves its token and holds host authority may act."
  (when (niwa-collaboration-host-account-authorized-p room peer frame)
    (cl-pushnew room niwa-model-defaults-host--rooms)
    (when-let* ((req (plist-get frame :reqId))
                ((niwa-collaboration--request-id-p req)))
      (let ((failure
             ;; Never report the underlying error: it could quote the frame.
             (condition-case err
                 (progn (niwa-model-defaults-host--perform frame) nil)
               (user-error (error-message-string err))
               (error "The model change failed"))))
        (niwa-collaboration--send-guarded
         room peer (append (list :t "model-defaults-action" :reqId req)
                           (if failure (list :ok :json-false :message failure) (list :ok t))))
        (when (equal (plist-get frame :action) "refresh")
          (niwa-model-defaults-send room peer))))))

(provide 'niwa-model-defaults-host)
;;; niwa-model-defaults-host.el ends here
