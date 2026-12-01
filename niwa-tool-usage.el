;;; niwa-tool-usage.el --- Subscription quota tool -*- lexical-binding: t -*-

;;; Commentary:
;; SubscriptionUsage gives the model plain quota readings for the session's
;; backend and every other configured Codex OAuth or Claude Code backend.
;; Retrieval is the usage provider's asynchronous path; this module only
;; serializes the provider's plain readings as JSON.
;; Broker-billed sessions instead receive their shared model allowance.

;;; Code:

(require 'cl-lib)
(require 'niwa-model-grant)
(require 'niwa-structs)
(require 'niwa-tool-registry)
(require 'gptel-request)
(require 'json)

;; `niwa-claude-code-isolation'
(declare-function niwa-claude-code-isolation-session "niwa-claude-code-isolation" (session))
(autoload 'niwa-claude-code-isolation-session "niwa-claude-code-isolation")

(declare-function niwa-subscription-usage-provider-readings
                  "niwa-subscription-usage-provider" (backend callback))
(declare-function niwa-subscription-usage-provider-backends
                  "niwa-subscription-usage-provider" ())
(declare-function niwa-subscription-usage-provider-model
                  "niwa-subscription-usage-provider" (backend current session-model))

(defun niwa-tool-usage--entry (backend current readings error)
  "Return the JSON object for BACKEND, CURRENT, its READINGS or ERROR."
  (append
   `((backend . ,(gptel-backend-name backend))
     (current . ,(if current t :false)))
   (if error
       `((error . ,error))
     `((readings
        . ,(vconcat
            (mapcar (lambda (reading)
                      (cl-loop for (key field) in '((quota :quota) (window :window)
                                                    (used_percent :used-percent)
                                                    (resets :resets))
                               collect (cons key (or (plist-get reading field) :null))))
                    readings)))))))

(cl-defun niwa-tool-usage--handle (callback _args)
  "Deliver the broker allowance or JSON subscription readings to CALLBACK.
For provider retrieval, return (:cancel FN) to cancel pending work."
  (when-let* ((root (and niwa--session (niwa-claude-code-isolation-session niwa--session))))
    (funcall callback (list :result (or (niwa-model-grant-budget-text root)
                                       "Model budget: status unavailable")))
    (cl-return-from niwa-tool-usage--handle nil))
  (require 'niwa-subscription-usage-provider)
  (let* ((backends (niwa-subscription-usage-provider-backends))
         (entries (make-vector (length backends) nil))
         (pending (length backends))
         (model gptel-model)
         (index 0)
         cancellers done)
    (if (null backends)
        (funcall callback (list :result "No Codex OAuth or Claude Code backend is configured."))
      (pcase-dolist (`(,backend . ,current) backends)
        (let ((slot index)
              (gptel-model (niwa-subscription-usage-provider-model backend current model)))
          (push (niwa-subscription-usage-provider-readings
                 backend
                 (lambda (readings error)
                   (unless done
                     (aset entries slot
                           (niwa-tool-usage--entry backend current readings error))
                     (when (zerop (cl-decf pending))
                       (setq done t)
                       (funcall callback (list :result (json-serialize entries)))))))
                cancellers))
        (cl-incf index)))
    (list :cancel (lambda ()
                    (unless done
                      (setq done t)
                      (mapc #'funcall cancellers))))))

;;;###autoload
(defun niwa-tool-usage--register ()
  "Register the SubscriptionUsage tool."
  (niwa-define-tool
   :name "SubscriptionUsage"
   :description "Read the shared model allowance for broker-billed sessions, or account-wide quota windows for configured Codex OAuth and Claude Code backends."
   :summary "Read subscription quota percentages and reset times as plain data."
   :prompt-file "prompts/tools/subscriptionusage.md"
   :handler #'niwa-tool-usage--handle
   :args ()
   :async-p t
   :groups (util)
   :read-only-p t
   :max-result-size 10000))

(provide 'niwa-tool-usage)
;;; niwa-tool-usage.el ends here
