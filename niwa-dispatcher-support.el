;;; niwa-dispatcher-support.el --- Support gate for event assignments -*- lexical-binding: t -*-

;;; Commentary:
;; The approval card and unattended launcher enforce the same host checks.

;;; Code:

(require 'gptel-request)
(require 'niwa-engine)
(require 'niwa-gptel-broker)
(require 'niwa-structs)
(require 'seq)
(require 'subr-x)

;; `niwa-claude-code-self-test'
(declare-function niwa-claude-code-self-test-runtime-commands "niwa-claude-code-self-test" ())
(declare-function niwa-claude-code-require-tested-runtime "niwa-claude-code-self-test" (commands))

;; `niwa-claude-code-isolation'
(declare-function niwa-claude-code-isolation-check-socket "niwa-claude-code-isolation" (socket))

;; `niwa-claude-code-backend'
(declare-function niwa-claude-code-pin-model "niwa-claude-code-backend" (model))

;; `niwa-dispatcher'
(declare-function niwa-dispatcher--commit-record "niwa-dispatcher" (thread function allow-delete &optional lock))
(declare-function niwa-dispatcher-directory "niwa-dispatcher" ())
(declare-function niwa-dispatcher-forge-binding-problem "niwa-dispatcher" (source binding &optional gateway))
(autoload 'niwa-dispatcher-forge-binding-problem "niwa-dispatcher")
(declare-function niwa-dispatcher-read-record "niwa-dispatcher" (thread))
(defvar niwa-dispatcher-backend)

(declare-function niwa-signed-assignment-check "niwa-signed-assignment" (schedule))
(declare-function niwa-signed-assignment-control "niwa-signed-assignment" (schedule action))
(autoload 'niwa-signed-assignment-check "niwa-signed-assignment")
(autoload 'niwa-signed-assignment-control "niwa-signed-assignment")

;; `niwa-models'
(declare-function niwa-model-resolve-provider "niwa-models" (spec &optional noerror))

;; `niwa-notice-store'
(declare-function niwa-notice-store-add "niwa-notice-store" (workspace kind text key &rest args))

;; `niwa-presets'
(declare-function niwa-preset-resolve-declared-tools "niwa-presets" (name))

;; `niwa-propose-checks'
(declare-function niwa-propose-check "niwa-propose-checks" (repository &optional instance-name))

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
(declare-function niwa-schedule--absent-p "niwa-schedule" (directory))
(declare-function niwa-schedule-now "niwa-schedule" ())

;; `niwa-session-control-fs'
(declare-function niwa-session-control-fs-call-with-locks "niwa-session-control-fs" (directories function))
(declare-function niwa-session-control-fs-program-value "niwa-session-control-fs" (result))
(declare-function niwa-session-control-fs-run-program "niwa-session-control-fs" (operations &optional lock-directory))

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule--bytes "niwa-workspace-schedule" (value))
(declare-function niwa-workspace-schedule--path "niwa-workspace-schedule" (workspace &rest names))
(declare-function niwa-workspace-schedule--read "niwa-workspace-schedule" (path))
(declare-function niwa-workspace-schedule--root "niwa-workspace-schedule" (workspace))
(declare-function niwa-workspace-schedule-entry-p "niwa-workspace-schedule" (entry))
(declare-function niwa-workspace-schedule-get "niwa-workspace-schedule" (workspace id))

(defcustom niwa-dispatcher-dedicated-execution-host nil
  "Whether this Emacs runs on a dedicated unattended execution host.
Enable only in the host's own configuration, not on a desktop.
This does not enable unattended execution or replace its restriction checks."
  :type 'boolean
  :group 'niwa)

(defun niwa-dispatcher-validate-backend (name)
  "Return the registered gptel backend NAME or refuse unattended use."
  (let ((backend (and (stringp name) (ignore-errors (gptel-get-backend name)))))
    (unless backend
      (user-error "No dispatcher backend is registered; set niwa-dispatcher-backend to a registered broker backend"))
    (when (niwa-engine-external-p backend)
      (user-error "The dispatcher backend must use gptel, not ACP; choose a broker backend"))
    (when (niwa-gptel-broker-oauth-p backend)
      (user-error "The dispatcher backend uses a subscription login; choose a broker backend"))
    (niwa-gptel-broker-require-backend backend)
    backend))

(defun niwa-dispatcher-default-acp-p ()
  "Return non-nil if the host's default engine is ACP."
  (niwa-engine-external-p (default-value 'gptel-backend)))

(defun niwa-dispatcher--assignment-tool-covered-p (call-name schedule)
  "Return non-nil if CALL-NAME is covered for event SCHEDULE."
  (or (niwa-read-restriction-tool-covered-p call-name)
      (and (niwa-read-restriction-web-tool-p call-name)
           (eq t (plist-get (plist-get schedule :event) :guarded-web))
           (niwa-web-guard-available-p))))

(defun niwa-dispatcher--require-isolation (workdir)
  "Signal a support refusal unless restricted execution works in WORKDIR."
  (require 'niwa-sandbox)
  (let ((probe (niwa-sandbox-read-restriction-probe workdir)))
    (unless (plist-get probe :available)
      (user-error "Read restriction unavailable: %s; enable restricted execution on a local Linux host"
                  (plist-get probe :reason)))))

(defun niwa-dispatcher--require-covered-preset (preset schedule)
  "Signal a refusal if PRESET declares tools outside SCHEDULE's read policy."
  (require 'niwa-presets)
  (require 'niwa-read-restriction)
  (dolist (name (niwa-preset-resolve-declared-tools preset))
    (unless (niwa-dispatcher--assignment-tool-covered-p name schedule)
      (user-error "Preset %s admits %s without a read-policy mapping; choose a covered preset"
                  preset name))))

(defun niwa-dispatcher-require-timed-gptel-support (workdir preset backend)
  "Require isolation in WORKDIR, a covered PRESET and a supported BACKEND."
  (niwa-dispatcher--require-isolation workdir)
  (niwa-dispatcher--require-covered-preset preset nil)
  (unless (niwa-gptel-broker-oauth-p backend)
    (niwa-gptel-broker-require-backend backend)))

;;;###autoload
(defun niwa-dispatcher-require-acp-support (workdir preset model &optional schedule)
  "Return the pinned ACP MODEL if WORKDIR and PRESET support a restricted launch.
Signal a reason and remedy on failure, without starting a model request.
SCHEDULE, when supplied, carries the event's approved guarded-web policy."
  (require 'niwa-claude-code-self-test)
  (let ((inhibit-interaction t))
    (niwa-dispatcher--require-isolation workdir)
    (let ((route (niwa-claude-code-require-tested-runtime
                  (niwa-claude-code-self-test-runtime-commands))))
      (niwa-claude-code-isolation-check-socket (car route)))
    (niwa-dispatcher--require-covered-preset preset schedule)
    (niwa-claude-code-pin-model (gptel--model-name model))))

(defun niwa-dispatcher--proposal-readiness (event)
  "Return the verified agent identity or an :unavailable reason for EVENT."
  (if (not (eq t (default-value 'niwa-dispatcher-dedicated-execution-host)))
      '(:unavailable "Propose requires a dedicated execution target; run this assignment on a dedicated Niwa host.")
    (require 'niwa-propose-checks)
    (let ((inhibit-interaction t) agent)
      (catch 'unavailable
        (seq-doseq (repository (plist-get event :repositories))
          (let ((result (if (equal (plist-get event :source) "github")
                            (niwa-propose-check repository)
                          (niwa-propose-check repository (plist-get event :source)))))
            (unless (plist-get result :ok)
              (throw 'unavailable
                     (list :unavailable (format "Propose unavailable for %s: %s %s"
                                                repository (plist-get result :message)
                                                (plist-get result :fix)))))
            (let ((identity (list :account (plist-get result :account)
                                  :account-id (plist-get result :account-id))))
              (when (and agent (not (equal agent identity)))
                (throw 'unavailable
                       '(:unavailable "The proposal agent changed during verification; retry with one configured bot account.")))
              (setq agent identity))))
        agent))))

(defun niwa-dispatcher-require-assignment-support (workdir schedule &optional prefer-propose)
  "Refuse unsupported event SCHEDULE in WORKDIR without prompting.
Skip event launch checks for timed and paused schedules.
Return proposal readiness for a propose mandate or when PREFER-PROPOSE is
non-nil.  A failed propose mandate signals; a failed preference does not."
  (when (eq t (plist-get (plist-get schedule :event) :guarded-web))
    (require 'niwa-read-restriction)
    (unless (niwa-web-guard-available-p)
      (user-error "Event guarded web access needs a working public-address connection guard; install Python 3 and the Niwa helper on the Emacs host")))
  (when (and (plist-get schedule :event) (eq (plist-get schedule :status) 'active))
    (when-let* ((reason (niwa-dispatcher-forge-binding-problem
                         (plist-get (plist-get schedule :event) :source)
                         (niwa-workspace-schedule-event-binding schedule))))
      (user-error "%s" reason))
    (when (plist-get schedule :signed-mandate)
      (niwa-signed-assignment-check schedule))
    (require 'niwa-models)
    (require 'niwa-presets)
    (require 'niwa-read-restriction)
    (require 'niwa-sandbox)
    (let* ((inhibit-interaction t)
           (spec (plist-get (plist-get schedule :policy) :model-provider))
           (provider (niwa-model-resolve-provider spec t))
           (backend (plist-get provider :backend))
           (preset (plist-get schedule :preset)))
      (unless backend
        (user-error "Event model %s no longer resolves; select a registered dispatcher model" spec))
      (if (niwa-engine-external-p backend)
          (niwa-dispatcher-require-acp-support workdir preset (plist-get provider :model) schedule)
        (niwa-dispatcher--require-isolation workdir)
        (niwa-dispatcher--require-covered-preset preset schedule)
        (unless (eq backend (niwa-dispatcher-validate-backend (default-value 'niwa-dispatcher-backend)))
          (user-error "Event model %s is not on the dispatcher backend; select a model on %s"
                      spec (default-value 'niwa-dispatcher-backend))))))
  (when-let* ((event (plist-get schedule :event))
              ((or prefer-propose (equal "propose" (plist-get event :ceiling))))
              (readiness (niwa-dispatcher--proposal-readiness event)))
    (when (and (not prefer-propose) (plist-get readiness :unavailable))
      (user-error "%s" (plist-get readiness :unavailable)))
    readiness))

(defun niwa-dispatcher--support-pause-card (thread intent lock workspace schedule reason)
  "Settle or admit THREAD's support pause under dispatcher LOCK.
INTENT replays a pause; WORKSPACE, SCHEDULE and REASON admit a new one.
Return (INTENT . PAUSED) if a notice is due."
  (let* ((store (or (plist-get intent :store) (niwa-workspace-schedule--path workspace)))
         (id (or (plist-get intent :id) (plist-get schedule :id)))
         (path (file-name-concat store id "schedule.eld")))
    (unless (niwa-schedule--absent-p store)
      ;; Common order with launch claims: dispatcher -> workspace schedules.
      (niwa-session-control-fs-call-with-locks
       (list store)
       (lambda (schedule-lock)
         (let* ((stored (niwa-workspace-schedule--read path))
                (current (car stored))
                (bytes (cdr stored))
                (expiry (plist-get current :expires-at))
                (live (and bytes (or (not expiry) (< (niwa-schedule-now) expiry))))
                (hash (and bytes (secure-hash 'sha256 bytes))))
           (when (and bytes (not (niwa-workspace-schedule-entry-p current)))
             (error "Invalid schedule during support pause"))
           (when (and (not intent) live (equal current schedule))
             (when (plist-get current :signed-mandate)
               (condition-case err
                   (niwa-signed-assignment-control current "mandate-pause")
                 (user-error
                  (setq reason (format "%s; gateway pause not acknowledged: %s"
                                       reason (error-message-string err))))))
             (setq intent (list :store store :id id :root (niwa-workspace-schedule--root workspace)
                                :name (plist-get schedule :name) :reason reason :hash hash
                                :key (make-temp-name "niwa-support-pause-")))
             (niwa-dispatcher--commit-record
              thread (lambda (record) (plist-put record :support-pause-outbox intent)) nil lock))
           (when intent
             (let* ((key (plist-get intent :key))
                    (write (and live (equal hash (plist-get intent :hash))))
                    (paused (or write (and (eq 'paused (plist-get current :status))
                                           (equal key (plist-get current :support-pause))))))
               (when paused
                 ;; The receipt survives an owner resume, unlike a status-only change.
                 (mapc #'niwa-session-control-fs-program-value
                       (niwa-session-control-fs-run-program
                        (append (when write
                                  (list (list :op 'verify :path path :content bytes)
                                        (list :op 'write :path path :content
                                              (niwa-workspace-schedule--bytes
                                               (plist-put (plist-put current :status 'paused)
                                                          :support-pause key)))))
                                (list (list :op 'sync-file-and-directories :path path)))
                        schedule-lock)))
               (cons intent paused)))))))))

(defun niwa-dispatcher-reconcile-support-pause (thread &optional workspace schedule reason)
  "Deliver THREAD's pending pause, or pause SCHEDULE in WORKSPACE for REASON."
  (require 'niwa-notice-store)
  (require 'niwa-workspace-schedule)
  (niwa-session-control-fs-call-with-locks
   (list (niwa-dispatcher-directory))
   (lambda (lock)
     (let* ((record (niwa-dispatcher-read-record thread))
            (pending (plist-get record :support-pause-outbox)))
       (when (or pending (and record schedule (not (plist-get record :ended-at))))
         ;; A failed sync may have left the intent's rename visible.
         (when pending (niwa-dispatcher--commit-record thread #'identity nil lock))
         (pcase-let ((`(,intent . ,paused)
                      (or (niwa-dispatcher--support-pause-card thread pending lock workspace schedule reason)
                          (and pending (list pending)))))
           (when intent
             (let ((key (plist-get intent :key)) (root (plist-get intent :root))
                   (id (plist-get intent :id)))
               (niwa-notice-store-add
                root 'summary
                (format "Assignment %s (%s) %s: %s" (plist-get intent :name) id
                        (if paused "paused" "lost support (approval changed, expired or was removed)")
                        (plist-get intent :reason))
                key :thread thread)
               (niwa-dispatcher--commit-record
                thread (lambda (current)
                         (setf (alist-get (cons root id) (plist-get current :support-pauses) nil nil #'equal) key)
                         (plist-put current :support-pause-outbox nil))
                nil lock)))))))))

(defun niwa-dispatcher--pause-unsupported (workspace thread schedule reason)
  "Pause unchanged SCHEDULE in WORKSPACE and record its THREAD notice for REASON."
  (niwa-dispatcher-reconcile-support-pause thread workspace schedule reason))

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
               (or (not (plist-get schedule :signed-mandate))
                   (equal thread (plist-get (plist-get schedule :signed-mandate) :thread)))
               (or (not expiry) (< (niwa-schedule-now) expiry))
               (equal schedule (niwa-workspace-schedule-get workspace id)))
      (if-let* ((reason (condition-case err
                            (progn (niwa-dispatcher-require-assignment-support
                                    (niwa-workspace-root workspace) schedule)
                                   nil)
                          (user-error (error-message-string err)))))
          (progn (niwa-dispatcher--pause-unsupported workspace thread schedule reason) nil)
        (and (equal (plist-get (plist-get schedule :event) :source) "github")
             (or (not expiry) (< (niwa-schedule-now) expiry))
             (equal schedule (niwa-workspace-schedule-get workspace id)))))))

(provide 'niwa-dispatcher-support)
;;; niwa-dispatcher-support.el ends here
