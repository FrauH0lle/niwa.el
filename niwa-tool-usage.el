;;; niwa-tool-usage.el --- Subscription quota tool -*- lexical-binding: t -*-

;;; Commentary:
;; SubscriptionUsage gives the model plain quota readings for the session's
;; backend and every other configured Codex OAuth or Claude Code backend.
;; Explicit quota Read shares the parallel collector and can select one
;; backend.  Only the provider's plain readings reach either route.

;;; Code:

(require 'cl-lib)
(require 'niwa-tool-registry)
(require 'gptel-request)
(require 'json)

;; `niwa-resource'
(autoload 'niwa-resource-encode-component "niwa-resource")
(autoload 'niwa-resource--has-control-character-p "niwa-resource")

;; `niwa-subscription-usage-provider'
(declare-function niwa-subscription-usage-provider-readings
                  "niwa-subscription-usage-provider" (backend callback))
(declare-function niwa-subscription-usage-provider-backends
                  "niwa-subscription-usage-provider" ())
(declare-function niwa-subscription-usage-provider-model
                  "niwa-subscription-usage-provider" (backend current session-model))

;; `niwa-tools'
(autoload 'niwa-tools--current-context "niwa-tools")
(autoload 'niwa-tools--dispatch-restriction "niwa-tools")
(autoload 'niwa-tools--eval-roster "niwa-tools")
(autoload 'niwa-tools--native-tools "niwa-tools")
(defvar niwa-tools--current-engine)

(defun niwa-tool-usage-available-p ()
  "Return non-nil if this caller may inspect subscription usage."
  (let* ((owner (niwa-tools--current-context))
         (engine niwa-tools--current-engine))
    (and owner
         (member "SubscriptionUsage"
                 (niwa-tools--eval-roster
                  owner :engine engine :restriction (niwa-tools--dispatch-restriction owner engine)))
         (cl-some (lambda (provider)
                    (when-let* ((tool (niwa-tool-for-gptel provider)))
                      (member (niwa-tool-call-name tool) '("Eval" "SubscriptionUsage"))))
                  (niwa-tools--native-tools owner engine)))))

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

(defun niwa-tool-usage--collect (backends callback)
  "Deliver the ordered quota entries for BACKENDS to CALLBACK.
Return (:cancel FN); FN cancels every pending provider retrieval."
  (let* ((entries (make-vector (length backends) nil))
         (pending (length backends))
         (model gptel-model)
         (index 0)
         cancellers done)
    (if (null backends)
        (funcall callback nil)
      (pcase-dolist (`(,backend . ,current) backends)
        (let ((slot index)
              (gptel-model (niwa-subscription-usage-provider-model backend current model)))
          (let ((cancel
                 (niwa-subscription-usage-provider-readings
                  backend
                  (lambda (readings error)
                    (unless (or done (aref entries slot))
                      (aset entries slot
                            (niwa-tool-usage--entry backend current readings error))
                      (when (zerop (cl-decf pending))
                        (setq done t)
                        (funcall callback entries)))))))
            (push (lambda () (unless (aref entries slot) (funcall cancel))) cancellers)))
        (cl-incf index)))
    (list :cancel (lambda ()
                    (unless done
                      (setq done t)
                      (mapc #'funcall cancellers))))))

(defun niwa-tool-usage--address (name backends)
  "Return an exact quota address if NAME identifies one of BACKENDS."
  (when (and (stringp name) (not (member name '("" "." "..")))
             (not (niwa-resource--has-control-character-p name))
             (= 1 (cl-count name backends :test #'equal
                            :key (lambda (entry) (gptel-backend-name (car entry))))))
    (concat "niwa://quotas/" (niwa-resource-encode-component name))))

(defun niwa-tool-usage-links ()
  "Return configured quota addresses for completion without fetching usage."
  (when (niwa-tool-usage-available-p)
    (require 'niwa-subscription-usage-provider)
    (cl-loop with backends = (niwa-subscription-usage-provider-backends)
             for (backend) in backends
             for link = (niwa-tool-usage--address (gptel-backend-name backend) backends)
             when link collect link)))

(defun niwa-tool-usage-read (name callback)
  "Deliver fresh quota text for backend NAME, or all if nil, to CALLBACK."
  (unless (niwa-tool-usage-available-p)
    (error "Subscription quota access denied for this caller"))
  (require 'niwa-subscription-usage-provider)
  (let ((matches (cl-remove-if-not
                  (lambda (entry) (or (null name) (equal (gptel-backend-name (car entry)) name)))
                  (niwa-subscription-usage-provider-backends))))
    (when (and name (not (length= matches 1)))
      (error "Subscription backend unavailable or ambiguous; Read niwa://quotas/ for all"))
    (niwa-tool-usage--collect
     matches
     (lambda (entries)
       (funcall callback
                (if (not entries) "No Codex OAuth or Claude Code backend is configured."
                  (concat (format-time-string "On-demand account-wide subscription quotas (%FT%T%z)\n")
                          (mapconcat
                           (lambda (entry)
                             (concat (or (niwa-tool-usage--address (alist-get 'backend entry) matches)
                                         "Exact link unavailable: invalid or ambiguous backend name")
                                     "\n"
                                     (decode-coding-string (json-serialize entry) 'utf-8)))
                           entries "\n"))))))))

(defun niwa-tool-usage--handle (callback _args)
  "Deliver plain subscription quota readings as JSON to CALLBACK."
  (require 'niwa-subscription-usage-provider)
  (niwa-tool-usage--collect
   (niwa-subscription-usage-provider-backends)
   (lambda (entries)
     (funcall callback (list :result (if entries (json-serialize entries)
                                       "No Codex OAuth or Claude Code backend is configured."))))))

;;;###autoload
(defun niwa-tool-usage--register ()
  "Register the SubscriptionUsage tool."
  (niwa-define-tool
   :name "SubscriptionUsage"
   :description "Read account-wide subscription quota windows (used percentage and reset time) for the session's backend and other configured Codex OAuth or Claude Code backends."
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
