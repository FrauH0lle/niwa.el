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
;; defaults make `niwa-minimal' launchable with exactly those providers
;; unless the owner selected another `niwa-launch-default-preset'.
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
Nil uses the implicit menu from task and worker defaults, if configured."
  :type '(alist :key-type symbol :value-type (repeat string))
  :group 'niwa)

(defcustom niwa-launch-default-preset nil
  "Preset used when a launch request names none.
With an explicit `niwa-launch-menu', the preset must be on that menu.
With the implicit menu, nil selects `niwa-minimal'."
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
It names `niwa-launch-default-preset' (else `niwa-minimal') and exactly the
providers the task and worker roles use.  Only a hosted profile counts the
host's own default when the owner has chosen nothing."
  (when (or (niwa-model-defaults-role 'task) niwa-model-defaults-hosted)
    (cons (or niwa-launch-default-preset 'niwa-minimal)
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

(defun niwa-launch-destination (request)
  "Return the configured (PRESET . PROVIDERS) for REQUEST, or reject it."
  (let* ((implicit (and (null niwa-launch-menu) (niwa-launch--implicit-menu)))
         (preset (or (plist-get request :preset) niwa-launch-default-preset
                     (car implicit))))
    (unless (and (or niwa-launch-menu implicit) preset)
      (niwa-launch--reject
       'not-configured
       "Choose a default provider or set `niwa-launch-menu' and `niwa-launch-default-preset' to allow delegated launches"))
    (or (assq preset (or niwa-launch-menu (list implicit)))
        (niwa-launch--reject 'unlisted-preset
                             "Preset %s is not on the launch menu" preset))))

(defun niwa-launch-resolve (request)
  "Return the approved launch for REQUEST, or signal `niwa-launch-rejected'.
REQUEST is nil or a plist of :preset, :workload (symbol), :model
\"BACKEND:MODEL\" and :effort (string).  The result is (:preset NAME :reason
REASON :provider \"BACKEND:MODEL\" :effort EFFORT) where REASON is `override',
`workload', `role', `preset' or `default'."
  (let* ((workload (plist-get request :workload))
         (explicit (plist-get request :model))
         (effort (niwa-model-parse-effort (plist-get request :effort)))
         (allowed (niwa-launch-destination request))
         (preset (car allowed))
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

(defun niwa-launch--projection (preset)
  "Project PRESET over fresh defaults, or return nil for dynamic settings."
  ;; Even a collecting setter in gptel runs parent hooks and value forms.
  (let ((policy (list :backend (default-value 'gptel-backend)
                      :model (default-value 'gptel-model) :source 'host :effort-source 'host
                      :tiers (default-value 'niwa-model-tiers)
                      :workloads (default-value 'niwa-model-workloads)
                      :reasoning-effort (and (default-boundp 'gptel-reasoning-effort)
                                             (default-value 'gptel-reasoning-effort)))))
    (catch 'dynamic
      (cl-labels ((visit (name)
                    (let ((meta (alist-get name niwa-preset--registry))
                          (spec (gptel-get-preset name)))
                      (unless (and (plist-get meta :static-post)
                                   (eq (plist-get meta :static-post) (plist-get spec :post))
                                   (not (plist-get spec :pre))
                                   (equal (plist-get spec :parents) (plist-get meta :parents)))
                        (throw 'dynamic nil))
                      (mapc #'visit (niwa-preset--parent-list meta))
                      (pcase-dolist (`(,key . ,value) (plist-get meta :team))
                        (if (eq key :model-tiers)
                            (setf (plist-get policy :tiers)
                                  (niwa-model-merge-tiers value (plist-get policy :tiers)))
                          (setf (plist-get policy :workloads)
                                (niwa-model-merge-workloads value (plist-get policy :workloads)))))
                      (pcase-dolist (`(,key . ,value) (plist-get meta :settings))
                        (unless (memq key '(niwa-model-workloads niwa-model-tiers))
                          (when (or (memq key '(niwa-model-defaults niwa-model-fallback-provider))
                                    (and (keywordp (car-safe value))
                                         (or (plist-member value :eval) (plist-member value :function))))
                            (throw 'dynamic nil))))
                      (cl-loop for (key value) on spec by #'cddr do
                               (when (and (keywordp (car-safe value))
                                          (or (plist-member value :eval) (plist-member value :function)))
                                 (throw 'dynamic nil))
                               (when (memq key '(:model :backend :reasoning-effort))
                                 (when (consp value) (throw 'dynamic nil))
                                 (setq policy (plist-put policy key value))
                                 (setf (plist-get policy (if (eq key :reasoning-effort)
                                                             :effort-source :source)) 'preset))))))
        (visit preset))
      (when (stringp (plist-get policy :backend))
        (setf (plist-get policy :backend) (gptel-get-backend (plist-get policy :backend))))
      (when (and (gptel-backend-p (plist-get policy :backend))
                 (or (symbolp (plist-get policy :model)) (stringp (plist-get policy :model)))
                 (symbolp (plist-get policy :reasoning-effort)))
        policy))))

(defun niwa-launch--choice (policy effort source effort-source)
  "Describe POLICY and EFFORT with SOURCE and EFFORT-SOURCE, not readiness."
  (concat (format "%s (%s effort; %s)" (niwa-model--provider-label policy) (or effort "default") source)
          (unless (equal source effort-source) (format "; effort from %s" effort-source))))

(defun niwa-launch-chat-preview (role)
  "Describe a prospective chat for ROLE without applying a preset."
  ;; New chats select the action, role and fallback in their own buffer.
  (with-temp-buffer (niwa-launch--fresh-chat-preview role)))

(defun niwa-launch--fresh-chat-preview (role)
  "Describe ROLE in a fresh destination buffer."
  (let* ((action (bound-and-true-p niwa-default-chat-preset))
         (preset (niwa-preset-chat-default)))
    (format "%s: %s (%s) - %s"
            (if (eq role 'router) "New workspace chat" "New chat") preset
            (if (alist-get action niwa-action-preset-alist) action 'fallback)
            (or (ignore-errors
                  (when-let* ((policy (niwa-launch--projection preset)))
                    (if-let* ((cfg (niwa-model-defaults-role role))
                              (selector (plist-get cfg :provider)))
                        (let* ((resolved (niwa-model-recover-provider selector))
                               (model (plist-get resolved :model))
                               (requested (plist-get cfg :effort))
                               (effort (if (niwa-model-effort-opaque-p model requested) 'unknown
                                         (ignore-errors (niwa-model-validate-effort model requested)))))
                          (niwa-launch--choice resolved effort
                                               (if (equal selector (niwa-model--provider-label resolved))
                                                   (plist-get cfg :source) 'fallback)
                                               (if (or effort (not requested))
                                                   (plist-get cfg :source) 'unsupported-fallback)))
                      (niwa-launch--choice policy (plist-get policy :reasoning-effort)
                                           (plist-get policy :source) (plist-get policy :effort-source)))))
                "unknown (dynamic or unavailable preset)"))))

(defun niwa-launch-workload-preview (name source &optional menu baseline-effort-source)
  "Resolve NAME with SOURCE and BASELINE-EFFORT-SOURCE, subject to MENU.
Return display fields only.  Do not record fallback notices in a session."
  (condition-case nil
      (let* ((spec (alist-get name niwa-model-workloads))
             (tier (niwa-model-normalize-tier (plist-get spec :tier)))
             (entry (alist-get tier niwa-model-tiers))
             (selector (or (plist-get spec :provider) (plist-get entry :provider)))
             (origin (cond ((and selector (not (niwa-model-resolve-provider selector t))) 'fallback)
                           ((plist-get spec :provider) 'workload)
                           ((plist-get entry :provider) (format "tier %s" tier))
                           (t source)))
             (configured (or (plist-member spec :effort) (plist-member entry :effort)))
             (_ (when menu (niwa-launch--precheck name nil)))
             (policy (niwa-model-preview-workload name))
             (label (niwa-model--provider-label policy))
             (effort (plist-get policy :effort))
             (effort-source
              (cond ((and (not effort) (if configured (cadr configured) (bound-and-true-p gptel-reasoning-effort)))
                     'unsupported-fallback)
                    ((plist-member spec :effort) 'workload)
                    (configured (format "tier %s" tier))
                    (t (or baseline-effort-source source))))
             (excluded (and menu (not (member label (cdr menu))))))
        (list :provider (unless excluded label) :effort effort
              :summary (concat (niwa-launch--choice policy effort origin effort-source)
                               (when excluded " - excluded by destination menu"))))
    (error (list :summary "unavailable (check provider, tier and effort)"))))

(defun niwa-launch--destination-preview (role menu)
  "Describe prospective ROLE settings for a destination MENU entry."
  (let* ((preset (car menu))
         (policy (and preset (ignore-errors (niwa-launch--projection preset))))
         (prefix (format "%s (%s menu)" (or preset "No default destination")
                         (if niwa-launch-menu "explicit" "implicit"))))
    (cond
     ((not menu) (list :summary (concat prefix " - no default launch")))
     ((not policy) (list :summary (concat prefix " - unknown (dynamic or unavailable preset)")))
     (t
      (with-temp-buffer
        (setq-local niwa-model-tiers (plist-get policy :tiers)
                    niwa-model-workloads (plist-get policy :workloads)
                    gptel-model (plist-get policy :model)
                    gptel-backend (plist-get policy :backend)
                    gptel-reasoning-effort (plist-get policy :reasoning-effort))
        (condition-case nil
            (let* ((baseline (niwa-launch--baseline role))
                   (source (or baseline (plist-get policy :source)))
                   (effort-source (or baseline (plist-get policy :effort-source))))
              (if (eq role 'task)
                  (let ((result (niwa-launch-workload-preview nil source menu effort-source)))
                    (setf (plist-get result :summary)
                          (concat prefix " Task: " (plist-get result :summary)))
                    result)
                (list :summary
                      (concat prefix " Workers by workload: "
                              (mapconcat
                               (lambda (entry)
                                 (format "%s: %s" (car entry)
                                         (plist-get (niwa-launch-workload-preview
                                                     (car entry) source menu effort-source) :summary)))
                               niwa-model-workloads "; ")))))
          (niwa-launch-rejected (list :summary (format "%s - %s default unavailable" prefix role)))))))))

(defun niwa-launch-preview (role)
  "Describe prospective ROLE settings, not a running session."
  (if (memq role '(chat router))
      (list :summary (niwa-launch-chat-preview role))
    (let* ((default (ignore-errors (niwa-launch-destination nil)))
           (result (niwa-launch--destination-preview role default)))
      (setf (plist-get result :summary)
            (concat "Default: " (plist-get result :summary)
                    (cl-loop for entry in niwa-launch-menu
                             when (and (not (eq entry default)) (eq entry (assq (car entry) niwa-launch-menu)))
                             concat (concat "\nIf selected: "
                                            (plist-get (niwa-launch--destination-preview role entry) :summary)))))
      result)))

(provide 'niwa-launch-policy)
;;; niwa-launch-policy.el ends here
