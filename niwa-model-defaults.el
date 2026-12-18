;;; niwa-model-defaults.el --- Provider defaults per role -*- lexical-binding: t -*-

;;; Commentary:

;; The owner's provider choices in one place.  One `default' provider serves
;; every role; the advanced settings override it per role: `chat' (new
;; chats), `router' (the Workspace chat), `task' (delegated tasks) and
;; `worker' (delegated launches that name a workload).  A role with no
;; setting uses `default'; with none either, the host's own default applies.
;;
;; Switching a role's provider remembers the one it leaves, with its model
;; and effort, and restores them on switching back (GPT -> DeepSeek -> GPT).
;; A provider that is unregistered, signed out (`niwa-auth-signed-in-p'),
;; without an API key in a hosted profile or not supporting the effort is
;; rejected before any setting changes; nothing substitutes another provider
;; (`niwa-model-defaults-host' only fills in a default that cannot serve, when
;; exactly one provider can).  Changes reach new chats and
;; launches only.  Sub-agent tiers stay with `niwa-model-workloads' and
;; preset model teams.
;;
;; The settings persist in a private file under `niwa-user-dir'.  In a hosted
;; profile (`niwa-model-defaults-hosted') the `default' role also becomes the
;; host's own default provider, and launches may use the configured task and
;; worker providers without a `niwa-launch-menu'.  The browser surface is in
;; `niwa-model-defaults-host'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-models)
(require 'niwa-auth)
(require 'niwa-engine)
(require 'niwa-utilities)

(defvar niwa-user-dir)
(declare-function niwa-session-set-model-provider "niwa-structs" (session provider))
(declare-function niwa-session-set-reasoning-effort "niwa-structs" (session effort))
(declare-function niwa-claude-code-register "niwa-claude-code-backend" ())

;; The owner's browser surface; the host room calls these.
(autoload 'niwa-model-defaults-send "niwa-model-defaults-host")
(autoload 'niwa-model-defaults-handle "niwa-model-defaults-host")

(defconst niwa-model-default-roles '(default chat router task worker)
  "Roles that can hold a provider setting, `default' being the fallback.")

(defcustom niwa-model-defaults nil
  "Provider and effort per role.
Each entry is (ROLE :provider \"BACKEND:MODEL\" :effort EFFORT); see
`niwa-model-default-roles'.  Change it with `niwa-model-defaults-select'."
  :type '(alist :key-type symbol :value-type plist)
  :group 'niwa)

(defcustom niwa-model-provider-memory nil
  "Model and effort last used per role and backend.
Each entry is ((ROLE . \"BACKEND\") :model \"MODEL\" :effort EFFORT)."
  :type '(alist :key-type (cons symbol string) :value-type plist)
  :group 'niwa)

(defcustom niwa-model-defaults-hosted nil
  "Non-nil in a hosted profile, where the owner's choices govern everything.
The `default' role then also sets the host's default provider, so internal
work does not fall back to the provider the host was installed with, and
delegated launches need no `niwa-launch-menu'."
  :type 'boolean
  :group 'niwa)

(defvar niwa-model-defaults-changed-hook nil
  "Functions called, without arguments, after the settings changed.")

(defvar niwa-model-defaults--host-original nil
  "The host's own default (BACKEND MODEL EFFORT) before a hosted sync.")

;;
;;; Storage

(defun niwa-model-defaults--file ()
  "Return the private file holding the settings."
  (file-name-concat niwa-user-dir "model-defaults.eld"))

(defun niwa-model-defaults--clean (data)
  "Return (DEFAULTS . MEMORY) from stored DATA, dropping malformed entries."
  (let ((roles niwa-model-default-roles) defaults memory)
    (dolist (entry (plist-get data :defaults))
      (when-let* (((consp entry)) ((memq (car entry) roles))
                  ((proper-list-p (cdr entry)))
                  (provider (plist-get (cdr entry) :provider))
                  ((niwa-model--split-provider-string provider))
                  ((symbolp (plist-get (cdr entry) :effort))))
        (push (list (car entry) :provider provider
                    :effort (plist-get (cdr entry) :effort))
              defaults)))
    (dolist (entry (plist-get data :memory))
      (when-let* (((consp entry)) ((consp (car entry)))
                  ((memq (caar entry) roles)) ((stringp (cdar entry)))
                  ((proper-list-p (cdr entry)))
                  ((stringp (plist-get (cdr entry) :model)))
                  ((symbolp (plist-get (cdr entry) :effort))))
        (push (cons (car entry) (list :model (plist-get (cdr entry) :model)
                                      :effort (plist-get (cdr entry) :effort)))
              memory)))
    (cons (nreverse defaults) (nreverse memory))))

(defun niwa-model-defaults-restore ()
  "Load the saved settings and, in a hosted profile, apply the default role.
Settings the host configured stay when nothing was saved yet, or when the
saved file is unreadable or malformed; a malformed entry in a good file is
dropped."
  (let ((data (niwa--read-data-file (niwa-model-defaults--file))))
    (when (and data (proper-list-p data) (cl-evenp (length data)))
      (pcase-let ((`(,defaults . ,memory) (niwa-model-defaults--clean data)))
        (setq niwa-model-defaults defaults
              niwa-model-provider-memory memory))))
  (niwa-model-defaults--sync-host)
  niwa-model-defaults)

(defun niwa-model-defaults--commit (defaults memory)
  "Save DEFAULTS and MEMORY, then make them current.
A failed write signals `user-error' and changes nothing."
  (condition-case nil
      (progn (make-directory niwa-user-dir t)
             (niwa--write-private-data-file
              (niwa-model-defaults--file) (list :defaults defaults :memory memory)))
    (error (user-error "Could not save the model settings")))
  (setq niwa-model-defaults defaults
        niwa-model-provider-memory memory)
  (niwa-model-defaults--sync-host)
  (run-hooks 'niwa-model-defaults-changed-hook))

(defun niwa-model-defaults--put (alist key value)
  "Return ALIST with KEY mapped to VALUE, leaving ALIST untouched."
  (cons (cons key value) (cl-remove key alist :key #'car :test #'equal)))

;;
;;; Providers and availability

(defun niwa-model-defaults-register-providers ()
  "Register the providers a host owner can choose from, once."
  (when (and (require 'niwa-claude-code-backend nil t)
             (fboundp 'niwa-claude-code-register))
    (niwa-claude-code-register)))

(defun niwa-model-defaults--key-absent-p (backend)
  "Return non-nil when key-backed BACKEND has no API key to send.
A configured key counts as present without being verified: only a request
shows whether the provider accepts it.  A backend configured without a key,
such as a local server, is not key-backed."
  (and (not (niwa-auth-supported-p backend))
       (gptel-backend-key backend)
       (not (condition-case nil
                (let ((key (gptel--get-api-key (gptel-backend-key backend))))
                  (and (stringp key) (not (string-empty-p key))))
              (error nil)))))

(defun niwa-model-defaults-backend-problem (backend)
  "Return why BACKEND cannot serve now, or nil.
A hosted profile asks the account layer: a backend with a browser login must
be signed in and a key-backed one must hold a key.  A present key is not
verified, so a wrong one still fails at the first request; other backends
count as available because their credentials cannot be probed.  Otherwise
only the engine's own positive knowledge counts: a Claude login can also come
from the environment."
  (if niwa-model-defaults-hosted
      (cond ((niwa-auth-supported-p backend)
             (and (not (niwa-auth-signed-in-p backend)) "Not signed in"))
            ((niwa-model-defaults--key-absent-p backend) "No API key"))
    (niwa-engine-text-unavailable backend)))

(defun niwa-model-defaults-problem (label effort &optional passive)
  "Return why provider LABEL with EFFORT cannot serve now, or nil.
For PASSIVE display return `unknown' instead of running a type predicate."
  (let ((provider (niwa-model-resolve-provider label t)))
    (cond
     ((null provider) (format "%s is not registered" label))
     ((niwa-model-defaults-backend-problem (plist-get provider :backend))
      (format "%s: %s" label
              (niwa-model-defaults-backend-problem (plist-get provider :backend))))
     ((and passive (niwa-model-effort-opaque-p (plist-get provider :model) effort)) 'unknown)
     (effort
      (condition-case err
          (progn (niwa-model-validate-effort (plist-get provider :model) effort)
                 nil)
        (user-error (error-message-string err)))))))

(defun niwa-model-defaults--host-label ()
  "Return the host's own default provider label, or nil."
  (and (default-value 'gptel-backend) (default-value 'gptel-model)
       (niwa-model--provider-label
        (list :backend (default-value 'gptel-backend)
              :model (default-value 'gptel-model)))))

(defun niwa-model-defaults--host-effort ()
  "Return the host's own default reasoning effort, or nil."
  (and (default-boundp 'gptel-reasoning-effort) (default-value 'gptel-reasoning-effort)))

(defun niwa-model-defaults--sync-host ()
  "In a hosted profile, make the `default' role the host's default provider.
Clearing it restores the host's own.  A provider not registered yet changes
nothing, so a later call can apply it."
  (when niwa-model-defaults-hosted
    (niwa-model-defaults-register-providers)
    (unless niwa-model-defaults--host-original
      (setq niwa-model-defaults--host-original
            (list (default-value 'gptel-backend) (default-value 'gptel-model)
                  (niwa-model-defaults--host-effort))))
    (let* ((cfg (alist-get 'default niwa-model-defaults))
           (provider (and cfg (niwa-model-resolve-provider
                               (plist-get cfg :provider) t))))
      (cond
       (provider (set-default 'gptel-backend (plist-get provider :backend))
                 (set-default 'gptel-model (plist-get provider :model))
                 (set-default 'gptel-reasoning-effort (plist-get cfg :effort)))
       ((null cfg)
        (pcase-let ((`(,backend ,model ,effort) niwa-model-defaults--host-original))
          (set-default 'gptel-backend backend)
          (set-default 'gptel-model model)
          (set-default 'gptel-reasoning-effort effort)))))))

;;
;;; Roles

(defun niwa-model-defaults-role (role)
  "Return ROLE's configured (:provider LABEL :effort EFFORT :source SOURCE).
SOURCE is ROLE when it has its own setting, else `default'.  Return nil when
the host default applies."
  (when-let* ((source (cl-find-if
                       (lambda (key)
                         (plist-get (alist-get key niwa-model-defaults) :provider))
                       (list role 'default))))
    (append (alist-get source niwa-model-defaults) (list :source source))))

(defun niwa-model-defaults-effective (role)
  "Return ROLE's (:provider LABEL :effort EFFORT :source SOURCE), or nil.
SOURCE is ROLE, `default' or `host', the host's own default."
  (or (niwa-model-defaults-role role)
      (when-let* ((label (niwa-model-defaults--host-label)))
        (list :provider label
              :effort (niwa-model-defaults--host-effort) :source 'host))))

(defun niwa-model-defaults-status (&optional passive)
  "Return each role's effective provider and whether it can serve.
For PASSIVE display, availability can be `unknown' for opaque effort types.
Each element is (:role R :provider LABEL :effort E :source SOURCE :available
BOOL :reason TEXT :remembered ((BACKEND :model M :effort E)...)).  SOURCE is
the role, `default' or `host'."
  (mapcar
   (lambda (role)
     (let* ((cfg (niwa-model-defaults-effective role))
            (provider (plist-get cfg :provider))
            (reason (if provider
                        (niwa-model-defaults-problem provider (plist-get cfg :effort) passive)
                      "No provider is configured")))
       (list :role role :provider provider :effort (plist-get cfg :effort)
             :source (plist-get cfg :source)
             :available (if (eq reason 'unknown) 'unknown (not reason))
             :reason (and (stringp reason) reason)
             :remembered (cl-loop for (key . plist) in niwa-model-provider-memory
                                  when (eq (car key) role)
                                  collect (cons (cdr key) plist)))))
   niwa-model-default-roles))

(defun niwa-model-defaults--remember (role defaults memory)
  "Return MEMORY plus ROLE's provider in DEFAULTS, filed under its backend."
  (if-let* ((cfg (alist-get role defaults))
            (split (niwa-model--split-provider-string (plist-get cfg :provider))))
      (niwa-model-defaults--put memory (cons role (car split))
                                (list :model (cadr split)
                                      :effort (plist-get cfg :effort)))
    memory))

(defun niwa-model-defaults-select (role backend &optional model effort)
  "Set ROLE's provider to BACKEND and MODEL, with EFFORT.
Omitted MODEL and EFFORT restore what ROLE last used on BACKEND; EFFORT
`default' selects the provider's default effort.  Signal `user-error' without
changing anything when the choice cannot serve.  Return the new setting."
  (unless (memq role niwa-model-default-roles)
    (user-error "Unknown model role %S" role))
  (let* ((remembered (cdr (assoc (cons role backend) niwa-model-provider-memory)))
         (model (or model (plist-get remembered :model)
                    (user-error "Choose a model for %s" backend)))
         (effort (cond ((eq effort 'default) nil)
                       (effort)
                       (t (plist-get remembered :effort))))
         (label (format "%s:%s" backend model))
         (problem (niwa-model-defaults-problem label effort)))
    (when problem (user-error "%s" problem))
    (niwa-model-defaults--commit
     (niwa-model-defaults--put niwa-model-defaults role
                               (list :provider label :effort effort))
     (niwa-model-defaults--remember role niwa-model-defaults
                                    niwa-model-provider-memory))
    (alist-get role niwa-model-defaults)))

(defun niwa-model-defaults-clear (role)
  "Remove ROLE's own setting so it follows `default', keeping its memory."
  (niwa-model-defaults--commit
   (cl-remove role niwa-model-defaults :key #'car)
   (niwa-model-defaults--remember role niwa-model-defaults
                                  niwa-model-provider-memory)))

(defun niwa-model-defaults-apply-chat (session role &optional buffer)
  "Start fresh SESSION in BUFFER on ROLE's provider, when ROLE has one.
An unavailable provider is handled as for a saved session: the notice names
it and the configured fallback serves.  A session that already chose a
provider keeps it."
  (when-let* (((not (niwa-session-model-provider session)))
              (cfg (niwa-model-defaults-role role)))
    (niwa-session-set-model-provider session (plist-get cfg :provider))
    (niwa-session-set-reasoning-effort session (plist-get cfg :effort))
    (niwa-model-apply-session-policy session buffer)))

(provide 'niwa-model-defaults)
;;; niwa-model-defaults.el ends here
