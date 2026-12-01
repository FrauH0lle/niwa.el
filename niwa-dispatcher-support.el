;;; niwa-dispatcher-support.el --- Support gate for event assignments -*- lexical-binding: t -*-

;;; Commentary:
;; The approval card and unattended launcher enforce the same host checks.

;;; Code:

(require 'gptel-request)
(require 'niwa-engine)
(require 'niwa-structs)
(require 'subr-x)

;; `gptel'
(declare-function gptel-openai-oauth-p "ext:gptel-openai-oauth" (backend) t)

;; `niwa-dispatcher'
(declare-function niwa-dispatcher-update-record "niwa-dispatcher" (thread function))
(defvar niwa-dispatcher-backend)

;; `niwa-models'
(declare-function niwa-model-resolve-provider "niwa-models" (spec &optional noerror))

;; `niwa-notice-store'
(declare-function niwa-notice-store-add "niwa-notice-store" (workspace kind text key &rest args))

;; `niwa-presets'
(declare-function niwa-preset-resolve-declared-tools "niwa-presets" (name))

;; `niwa-read-restriction'
(declare-function niwa-read-restriction-tool-covered-p "niwa-read-restriction"
                  (call-name &optional session buffer tool))
(declare-function niwa-read-restriction-web-tool-p "niwa-read-restriction"
                  (call-name &optional tool))

;; `niwa-web-guard'
(declare-function niwa-web-guard-available-p "niwa-web-guard" ())

;; `niwa-sandbox'
(declare-function niwa-sandbox-read-restriction-probe "niwa-sandbox" (&optional workdir))

;; `niwa-schedule'
(declare-function niwa-schedule-now "niwa-schedule" ())

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule--root "niwa-workspace-schedule" (workspace))
(declare-function niwa-workspace-schedule-get "niwa-workspace-schedule" (workspace id))
(declare-function niwa-workspace-schedule-update "niwa-workspace-schedule" (workspace id function))

(defun niwa-dispatcher-validate-backend (name)
  "Return the registered gptel backend NAME or refuse unattended use."
  (let ((backend (and (stringp name) (ignore-errors (gptel-get-backend name)))))
    (unless backend
      (user-error "No dispatcher backend is registered; set niwa-dispatcher-backend to a registered API-key backend"))
    (when (niwa-engine-external-p backend)
      (user-error "The dispatcher backend must use gptel, not ACP; choose an API-key backend"))
    (when (and (fboundp 'gptel-openai-oauth-p) (gptel-openai-oauth-p backend))
      (user-error "The dispatcher backend uses a subscription login; choose an API-key backend"))
    (unless (with-temp-buffer
              (let ((gptel-backend backend) (inhibit-interaction t))
                (ignore-errors
                  (when-let* ((source (gptel-backend-key backend))
                              (key (gptel--get-api-key source)))
                    (and (stringp key) (not (string-blank-p key)))))))
      (user-error "The dispatcher backend key does not resolve; configure its key in host Emacs"))
    backend))

(defun niwa-dispatcher-default-acp-p ()
  "Return non-nil if the host's default engine cannot start a suggestion."
  (niwa-engine-external-p (default-value 'gptel-backend)))

(defun niwa-dispatcher--assignment-tool-covered-p (call-name schedule)
  "Return non-nil if CALL-NAME is covered for event SCHEDULE."
  (or (niwa-read-restriction-tool-covered-p call-name)
      (and (niwa-read-restriction-web-tool-p call-name)
           (eq t (plist-get (plist-get schedule :event) :guarded-web))
           (niwa-web-guard-available-p))))

(defun niwa-dispatcher-require-assignment-support (workdir schedule)
  "Refuse unsupported event SCHEDULE in WORKDIR without prompting.
Skip launch support checks for timed and paused schedules."
  (when (eq t (plist-get (plist-get schedule :event) :guarded-web))
    (require 'niwa-read-restriction)
    (unless (niwa-web-guard-available-p)
      (user-error "Event guarded web access needs a working public-address connection guard; install Python 3 and the Niwa helper on the Emacs host")))
  (when (and (plist-get schedule :event) (eq (plist-get schedule :status) 'active))
    (require 'niwa-models)
    (require 'niwa-presets)
    (require 'niwa-read-restriction)
    (require 'niwa-sandbox)
    (let* ((inhibit-interaction t)
           (provider (plist-get (plist-get schedule :policy) :model-provider))
           (backend (plist-get (niwa-model-resolve-provider provider t) :backend))
           (preset (plist-get schedule :preset)))
      (unless backend
        (user-error "Event model %s no longer resolves; select a registered dispatcher model" provider))
      (when (niwa-engine-external-p backend)
        (user-error "ACP cannot enforce the event read restriction; select a gptel dispatcher model"))
      (let ((probe (niwa-sandbox-read-restriction-probe workdir)))
        (unless (plist-get probe :available)
          (user-error "Event read restriction unavailable: %s; enable restricted execution on a local Linux host"
                      (plist-get probe :reason))))
      (dolist (name (niwa-preset-resolve-declared-tools preset))
        (unless (niwa-dispatcher--assignment-tool-covered-p name schedule)
          (user-error "Event preset %s admits %s without a read-policy mapping; choose a covered preset"
                      preset name)))
      (unless (eq backend (niwa-dispatcher-validate-backend (default-value 'niwa-dispatcher-backend)))
        (user-error "Event model %s is not on the dispatcher backend; select a model on %s"
                    provider (default-value 'niwa-dispatcher-backend))))))

(defun niwa-dispatcher--pause-unsupported (workspace thread schedule reason)
  "Pause unchanged SCHEDULE in WORKSPACE and record its THREAD notice for REASON."
  (let ((id (plist-get schedule :id)))
    ;; shortcut: a crash after pausing can lose the notice, until an outbox can replay it.
    (when (catch 'stale
            (niwa-workspace-schedule-update
             workspace id (lambda (current)
                            (unless (equal current schedule) (throw 'stale nil))
                            (plist-put current :status 'paused))))
      (require 'niwa-notice-store)
      (let* ((root (niwa-workspace-schedule--root workspace))
             (assignment (cons root id))
             (key (make-temp-name "niwa-support-pause-")))
        (niwa-dispatcher-update-record
         thread (lambda (record)
                  (unless record (error "Missing dispatcher record for support pause"))
                  (setf (alist-get assignment (plist-get record :support-pauses) nil nil #'equal)
                        key)
                  record))
        (niwa-notice-store-add root 'summary
                               (format "Assignment %s (%s) paused: %s"
                                       (plist-get schedule :name) id reason)
                               key :thread thread)))))

;;;###autoload
(defun niwa-dispatcher-check-launch (workspace thread schedule)
  "Return non-nil if WORKSPACE's SCHEDULE is still current and can launch.
Call for THREAD outside the dispatcher record lock, before claiming the run.
Lost support pauses the assignment and records a notice without prompting.
Stale, paused and expired schedules do not launch or create a notice."
  (require 'niwa-dispatcher)
  (require 'niwa-workspace-schedule)
  (let ((inhibit-interaction t)
        (id (plist-get schedule :id))
        (expiry (plist-get schedule :expires-at)))
    (when (and (plist-get schedule :event) (eq (plist-get schedule :status) 'active)
               (or (not expiry) (< (niwa-schedule-now) expiry))
               (equal schedule (niwa-workspace-schedule-get workspace id)))
      (if-let* ((reason (condition-case err
                            (progn (niwa-dispatcher-require-assignment-support
                                    (niwa-workspace-root workspace) schedule)
                                   nil)
                          (user-error (error-message-string err)))))
          (progn (niwa-dispatcher--pause-unsupported workspace thread schedule reason) nil)
        (and (or (not expiry) (< (niwa-schedule-now) expiry))
             (equal schedule (niwa-workspace-schedule-get workspace id)))))))

(provide 'niwa-dispatcher-support)
;;; niwa-dispatcher-support.el ends here
