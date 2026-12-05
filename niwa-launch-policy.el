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
;; buffer (never the requester's), applies the workload's tier or provider from that preset's model
;; team, then an explicit model and effort, as `niwa-model-resolve-workload'
;; does.  The resolved provider must be on the menu for that preset.  The
;; result carries no permission mode: neither a preset nor a stronger model
;; widens what the session may do.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'subr-x)
(require 'gptel)
(require 'niwa-models)
(require 'niwa-presets)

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
`workload', `preset' or `default'."
  (let* ((preset (or (plist-get request :preset) niwa-launch-default-preset))
         (workload (plist-get request :workload))
         (explicit (plist-get request :model))
         (effort (niwa-model-parse-effort (plist-get request :effort)))
         (allowed (progn
                    (unless (and niwa-launch-menu preset)
                      (niwa-launch--reject
                       'not-configured
                       "Set `niwa-launch-menu' and `niwa-launch-default-preset' to allow delegated launches"))
                    (or (assq preset niwa-launch-menu)
                        (niwa-launch--reject 'unlisted-preset
                                             "Preset %s is not on the launch menu"
                                             preset))))
         policy)
    ;; A fresh buffer holds the host defaults, not the requester's choices;
    ;; the real preset application then sets the destination's own.
    (with-temp-buffer
      (unless (gptel-get-preset preset)
        (niwa-launch--reject 'unavailable-preset
                             "Preset %s is not defined" preset))
      (niwa-preset-apply preset (current-buffer))
      (niwa-launch--precheck workload explicit)
      (setq policy
            (condition-case err
                (niwa-model-resolve-workload
                 workload (and explicit (niwa-model-resolve-provider explicit))
                 effort)
              (user-error
               (niwa-launch--reject 'unsupported-effort "%s"
                                    (error-message-string err))))))
    (let ((label (niwa-model--provider-label policy)))
      (unless (member label (cdr allowed))
        (niwa-launch--reject 'unlisted-provider
                             "Provider %s is not allowed for preset %s"
                             label preset))
      (list :preset preset
            :reason (cond (explicit 'override) (workload 'workload)
                          ((plist-get request :preset) 'preset) (t 'default))
            :provider label
            :effort (plist-get policy :effort)))))

(provide 'niwa-launch-policy)
;;; niwa-launch-policy.el ends here
