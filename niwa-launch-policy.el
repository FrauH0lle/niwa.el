;;; niwa-launch-policy.el --- Owner-approved launches for delegated sessions -*- lexical-binding: t -*-

;;; Commentary:

;; Decides which preset, provider, model and effort a delegated session may
;; start with.  The owner names the choices in `niwa-launch-menu'; the
;; requesting chat picks among them and cannot add to them.  One call,
;; `niwa-launch-resolve', takes the request and returns the exact launch to
;; persist, or signals `niwa-launch-rejected' with a reason: nothing is
;; sent anywhere on a rejection and no other provider stands in.
;;
;; Resolution starts from the destination preset really applied in a fresh
;; buffer (never the requester's), moves to the owner's `task' (or, for a
;; workload, `worker') default from `niwa-model-defaults', applies the
;; workload's tier or provider from that preset's model team, then an
;; explicit model and effort, as `niwa-model-resolve-workload' does.  The
;; resolved provider must be registered, signed in and on the menu for that
;; preset.  With no `niwa-launch-menu', owner-configured task and worker
;; defaults make `niwa-implement' launchable with exactly those providers.
;; The result carries no permission mode: neither a preset nor a stronger
;; model widens what the session may do.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'subr-x)
(require 'gptel)
(require 'niwa-models)
(require 'niwa-presets)
(require 'niwa-model-defaults)

(define-error 'niwa-launch-rejected "Launch rejected")

(defcustom niwa-launch-menu nil
  "Presets and providers a requesting chat may launch.
Each entry is (PRESET \"BACKEND:MODEL\"...): the providers that PRESET may
resolve to, whether by default, a workload tier or an explicit choice.
Nil launches nothing."
  :type '(alist :key-type symbol :value-type (repeat string))
  :group 'niwa)

(defcustom niwa-launch-default-preset nil
  "Preset used when a launch request names none, for example `niwa-implement'.
It must also be on `niwa-launch-menu'."
  :type '(choice (const nil) symbol)
  :group 'niwa)

(defun niwa-launch--reject (reason format-string &rest args)
  "Signal a launch rejection for REASON, explained by FORMAT-STRING and ARGS."
  (signal 'niwa-launch-rejected
          (list reason (apply #'format-message format-string args))))

(defun niwa-launch--unavailable (selector)
  "Reject SELECTOR unless it names a registered provider exactly."
  (unless (niwa-model-resolve-provider selector t)
    (niwa-launch--reject 'unavailable-provider
                         "Provider %s is not available" selector)))

(defun niwa-launch--implicit-menu ()
  "Return the menu entry the owner's task and worker defaults imply, or nil.
It names `niwa-launch-default-preset' (else `niwa-implement') and exactly the
providers the task and worker roles use.  Only a hosted profile counts the
host's own default when the owner has chosen nothing."
  (when (or (niwa-model-defaults-role 'task) niwa-model-defaults-hosted)
    (cons (or niwa-launch-default-preset 'niwa-implement)
          (delete-dups
           (delq nil (mapcar (lambda (role)
                               (plist-get (niwa-model-defaults-effective role) :provider))
                             '(task worker)))))))

(defun niwa-launch-allowed-providers ()
  "Return the providers a delegated launch may use, from the menu or defaults."
  (cdr (if niwa-launch-menu
           (assq (or niwa-launch-default-preset (caar niwa-launch-menu))
                 niwa-launch-menu)
         (niwa-launch--implicit-menu))))

(defun niwa-launch--baseline (role)
  "Start the buffer on ROLE's configured provider and effort, if any.
Return the configured source, or nil."
  (when-let* ((cfg (niwa-model-defaults-role role))
              (label (plist-get cfg :provider)))
    (let ((provider (or (niwa-model-resolve-provider label t)
                        (niwa-launch--reject 'unavailable-provider
                                             "The %s default %s is not available"
                                             role label))))
      (setq-local gptel-backend (plist-get provider :backend)
                  gptel-model (plist-get provider :model)
                  gptel-reasoning-effort (plist-get cfg :effort))
      (plist-get cfg :source))))

(defun niwa-launch--precheck (workload explicit)
  "Require every provider WORKLOAD or EXPLICIT selects to be registered.
`niwa-model-resolve-workload' would otherwise substitute the host default."
  (when workload
    (let* ((spec (or (assq workload niwa-model-workloads)
                     (niwa-launch--reject 'unknown-workload
                                          "Unknown workload %s" workload)))
           (tier (niwa-model-normalize-tier (plist-get (cdr spec) :tier)))
           (tier-provider (and tier (plist-get (alist-get tier niwa-model-tiers)
                                               :provider))))
      (dolist (selector (delq nil (list tier-provider
                                        (plist-get (cdr spec) :provider))))
        (niwa-launch--unavailable selector))))
  (when explicit (niwa-launch--unavailable explicit)))

(defun niwa-launch-resolve (request)
  "Return the approved launch for REQUEST, or signal `niwa-launch-rejected'.
REQUEST is nil or a plist of :preset, :workload (symbol), :model
\"BACKEND:MODEL\" and :effort (string).  The result is (:preset NAME :reason
REASON :provider \"BACKEND:MODEL\" :effort EFFORT) where REASON is `override',
`workload', `role', `preset' or `default'."
  (let* ((implicit (and (null niwa-launch-menu) (niwa-launch--implicit-menu)))
         (preset (or (plist-get request :preset) niwa-launch-default-preset
                     (car implicit)))
         (workload (plist-get request :workload))
         (explicit (plist-get request :model))
         (effort (niwa-model-parse-effort (plist-get request :effort)))
         (allowed (progn
                    (unless (and (or niwa-launch-menu implicit) preset)
                      (niwa-launch--reject
                       'not-configured
                       "Choose a default provider or set `niwa-launch-menu' and `niwa-launch-default-preset' to allow delegated launches"))
                    (or (assq preset (or niwa-launch-menu (list implicit)))
                        (niwa-launch--reject 'unlisted-preset
                                             "Preset %s is not on the launch menu"
                                             preset))))
         policy source)
    ;; A fresh buffer holds the host defaults, not the requester's choices;
    ;; the real preset application then sets the destination's own.
    (with-temp-buffer
      (unless (gptel-get-preset preset)
        (niwa-launch--reject 'unavailable-preset
                             "Preset %s is not defined" preset))
      (niwa-preset-apply preset (current-buffer))
      (unless explicit
        (setq source (niwa-launch--baseline (if workload 'worker 'task))))
      (niwa-launch--precheck workload explicit)
      (setq policy
            (condition-case err
                (niwa-model-resolve-workload
                 workload (and explicit (niwa-model-resolve-provider explicit))
                 effort)
              (user-error
               (niwa-launch--reject 'unsupported-effort "%s"
                                    (error-message-string err))))))
    (let ((label (niwa-model--provider-label policy))
          (down (niwa-model-defaults-backend-problem (plist-get policy :backend))))
      (when down
        (niwa-launch--reject 'unavailable-provider "Provider %s is unavailable: %s"
                             label down))
      (unless (member label (cdr allowed))
        (niwa-launch--reject 'unlisted-provider
                             "Provider %s is not allowed for preset %s"
                             label preset))
      (list :preset preset
            :reason (cond (explicit 'override) (workload 'workload)
                          ((and source (not (eq source 'default))) 'role)
                          ((plist-get request :preset) 'preset) (t 'default))
            :provider label
            :effort (plist-get policy :effort)))))

(provide 'niwa-launch-policy)
;;; niwa-launch-policy.el ends here
