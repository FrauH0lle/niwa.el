;;; niwa-collaboration-recovery.el --- Owner recovery actions -*- lexical-binding: t -*-

;;; Commentary:
;; Closed browser actions reuse host model, preset, login and history APIs.
;; Login challenges are ephemeral and sent only to authenticated owner peers
;; viewing that provider's credential store; each owner keeps the provider it
;; last selected.

;;; Code:

(require 'niwa-collaboration-owner)
(require 'niwa-collaboration-invitation)
(require 'niwa-readiness)
(require 'niwa-presets)
(require 'niwa-claude-code-maintenance)
(require 'niwa-pending-inputs)
(require 'niwa-meter-pricing)

;; `gptel'
(defvar gptel-reasoning-effort)

;; `niwa-agent-control'
(declare-function niwa-agent-control-active-turn-p "niwa-agent-control" (session))

;; `niwa-claude-code-history'
(declare-function niwa-claude-code-history-unresumable-p "niwa-claude-code-history" (record))
(autoload 'niwa-claude-code-history-unresumable-p "niwa-claude-code-history")

;; `niwa-claude-code-usage'
(autoload 'niwa-claude-code-usage-meter-snapshot "niwa-claude-code-usage")

;; `niwa-collaboration'
(declare-function niwa-collaboration--guest-grant-valid-p "niwa-collaboration" (entry session data-buffer))
(declare-function niwa-collaboration--guest-text "niwa-collaboration" (value))
(declare-function niwa-collaboration--publish-queue "niwa-collaboration" (room))
(declare-function niwa-collaboration--publish-status "niwa-collaboration" (room))
(declare-function niwa-collaboration--room-data-buffer "niwa-collaboration" (room))
(declare-function niwa-collaboration--room-for-buffer "niwa-collaboration" (data-buffer))
(defvar niwa-collaboration--rooms)
(defvar niwa-collaboration-remote-interactions)

;; `niwa-collaboration-guest'
(autoload 'niwa-collaboration--guest-follow-up-keys "niwa-collaboration-guest")
(autoload 'niwa-collaboration--audience-peers-for "niwa-collaboration-guest")
(autoload 'niwa-collaboration--present-prompt "niwa-collaboration-guest")

;; `niwa-collaboration-host-account'
(autoload 'niwa-collaboration-host-account-usage "niwa-collaboration-host-account")

;; `niwa-collaboration-transport'
(declare-function niwa-collaboration--transport-send "niwa-collaboration-transport" (transport peer frame))

;; `niwa-compact-estimation'
(autoload 'niwa-compact-estimation-meter-window "niwa-compact-estimation")
(defvar niwa-compact-estimation--usage-totals)

;; `niwa-coordination'
(declare-function niwa-coordination-approve-assignment-model
                  "niwa-coordination" (session provider))
(autoload 'niwa-coordination-approve-assignment-model "niwa-coordination")

;; `niwa-interaction-prompt'
(autoload 'niwa--prompt--settle "niwa-interaction-prompt")

;; `niwa-model-switch'
(defvar niwa-model-switch--cancel-question)
(declare-function niwa-model-switch "niwa-model-switch" (buffer provider switch &optional unattended))
(declare-function niwa-model-switch-preset-provider "niwa-model-switch" (name))
(autoload 'niwa-model-switch "niwa-model-switch")
(autoload 'niwa-model-switch-preset-provider "niwa-model-switch")

;; `niwa-session-naming'
(declare-function niwa-session-naming-rename "niwa-session-naming" (session buffer name &optional current-p))
(autoload 'niwa-session-naming-rename "niwa-session-naming")

(defun niwa-collaboration-recovery--recoverable-histories (session)
  "Return SESSION's retained native history scopes offered for recovery."
  (cl-loop for (scope . record) in (niwa-session-external-conversations session)
           when (and (or (equal scope "root")
                         (assoc scope (niwa-session-agent-registry session)))
                     (niwa-claude-code-history-unresumable-p record))
           collect scope))

;; Frames are sent only when they change; installation state is cached in
;; the room and refreshed by maintenance events instead of read per frame.
(defun niwa-collaboration-recovery-send (room peer)
  "Send owner PEER ROOM's recovery choices and its selected login state.
The selected provider is the one this owner last chose, else the session's."
  (when-let* ((guest (niwa-collaboration--owner room peer))
              (buffer (niwa-collaboration--room-data-buffer room)))
    (with-current-buffer buffer
      (let* ((host-authority (niwa-collaboration-host-authority-p room guest))
             (provider (or (plist-get guest :recovery-backend)
                           (and (niwa-auth-supported-p gptel-backend)
                                gptel-backend)))
             (session (plist-get room :session))
             (frame
              (list
               :t "recovery" :models (vconcat (mapcar #'car (niwa-model-candidates)))
               :presets (vconcat (mapcar (lambda (row) (symbol-name (car row))) niwa-preset--registry))
               ;; The picker selects by its option labels, which are exact
               ;; BACKEND:MODEL pairs; a bare name matches none of them.
               :model (niwa-model-current-provider-label buffer)
               :efforts (vconcat (mapcar #'symbol-name
                                        (niwa-model-supported-efforts gptel-model)))
               :effort (when (bound-and-true-p gptel-reasoning-effort)
                         (format "%s" gptel-reasoning-effort))
               :provider (and provider (gptel-backend-name provider))
               ;; Only providers with a browser login can be signed in to, and
               ;; only by an owner who may change host-wide credentials.
               :providers (vconcat (and host-authority
                                        (cl-loop for (name . backend) in gptel--known-backends
                                                 when (niwa-auth-supported-p backend)
                                                 collect name)))
               :auth (and provider host-authority
                          (condition-case nil (niwa-auth-state provider) (user-error nil)))
               ;; Resuming the queue is offered only while a failure paused it.
               :paused (if (niwa-session-pending-input-failure-paused session) t :json-false)
               :issues (vconcat (niwa-session-recovery-issues session))
               :steering (vconcat (mapcar (lambda (entry)
                                            (list :id (plist-get entry :id) :text (plist-get entry :input)))
                                          (cl-remove-if-not
                                           (lambda (entry) (eq 'failed-turn (plist-get entry :state)))
                                           (append (niwa-session-pending-steering session)
                                                   (niwa-session-pending-follow-ups session)))))
               ;; Only histories `niwa-claude-code-recover-history' accepts,
               ;; and only once Claude cannot or did not resume them.
               :histories (vconcat (niwa-collaboration-recovery--recoverable-histories session))
               ;; Runtime maintenance and its update check exist only for Claude.
               :runtime (when (niwa-claude-code-backend-p gptel-backend)
                          (let ((state (if (plist-member room :recovery-runtime)
                                           (plist-get room :recovery-runtime)
                                         (plist-get (plist-put room :recovery-runtime
                                                               (niwa-claude-code-maintenance-state))
                                                    :recovery-runtime))))
                            (list :status (plist-get state :status)
                                  :message (plist-get state :message)))))))
        (unless (equal frame (plist-get guest :recovery-state))
          (when (niwa-collaboration--transport-send (plist-get room :transport) peer frame)
            (plist-put guest :recovery-state frame)))))))

(defun niwa-collaboration-recovery--send-owners (room)
  "Send every owner peer of ROOM its changed recovery frame."
  (maphash (lambda (peer _guest) (niwa-collaboration-recovery-send room peer))
           (plist-get room :guests)))

(defun niwa-collaboration-recovery-refresh (buffer)
  "Resend BUFFER's room owners their recovery frame after its issues change."
  (when-let* (((boundp 'niwa-collaboration--rooms))
              (room (niwa-collaboration--room-for-buffer buffer)))
    (niwa-collaboration-recovery--send-owners room)))

(defun niwa-collaboration-recovery-auth-changed (backend _state)
  "Publish BACKEND's login state to owners viewing its credential store.
A nil BACKEND refreshes every owner."
  (when (boundp 'niwa-collaboration--rooms)
    (maphash
     (lambda (_buffer room)
       (when-let* ((buffer (niwa-collaboration--room-data-buffer room)))
         (maphash
          (lambda (peer guest)
            (let ((selected (or (plist-get guest :recovery-backend)
                                (buffer-local-value 'gptel-backend buffer))))
              (when (or (null backend)
                        (condition-case nil
                            (equal (niwa-auth--key backend) (niwa-auth--key selected))
                          (user-error nil)))
                (niwa-collaboration-recovery-send room peer))))
          (plist-get room :guests))))
     niwa-collaboration--rooms)))
(add-hook 'niwa-auth-changed-hook #'niwa-collaboration-recovery-auth-changed)

(defun niwa-collaboration-recovery-runtime-changed (state)
  "Publish current installation STATE to live owners without reading storage."
  (when (boundp 'niwa-collaboration--rooms)
    (maphash (lambda (_buffer room) (plist-put room :recovery-runtime state))
             niwa-collaboration--rooms))
  (niwa-collaboration-recovery-auth-changed nil nil))
(add-hook 'niwa-claude-code-maintenance-changed-hook #'niwa-collaboration-recovery-runtime-changed)

(defun niwa-collaboration-recovery-usage (room peer)
  "Send ROOM owner PEER the session meter and fresh quota windows."
  (let ((guest (or (niwa-collaboration--owner room peer)
                   (user-error "An owner link is required for usage"))))
    (with-current-buffer (or (niwa-collaboration--room-data-buffer room)
                             (user-error "Session is unavailable"))
      (unless niwa-meter-pricing--table (niwa-meter-pricing-prepare))
      (let* ((native (niwa-engine-external-p gptel-backend))
             (meter (if native (niwa-claude-code-usage-meter-snapshot)
                      (bound-and-true-p niwa-compact-estimation--usage-totals)))
             (frame (list :t "usage" :context (plist-get meter :context)
                          :window (if native (plist-get meter :window)
                                    (niwa-compact-estimation-meter-window))
                          :usd (plist-get meter :usd))))
        (plist-put guest :usage-request frame)
        (if (not (niwa-collaboration-host-authority-p room guest))
            (niwa-collaboration--transport-send (plist-get room :transport) peer frame)
          (niwa-collaboration-host-account-usage
           (lambda (entries)
             (when (and (eq guest (niwa-collaboration--owner room peer))
                        (eq frame (plist-get guest :usage-request))
                        (niwa-collaboration-host-authority-p room guest))
               (niwa-collaboration--transport-send
                (plist-get room :transport) peer (append frame (list :providers entries)))))))))))

(defun niwa-collaboration-recovery--publish (room peer session-action)
  "Publish ROOM after PEER's action, saving changes for SESSION-ACTION."
  (when session-action
    (niwa-recovery-save (plist-get room :session))
    (when (buffer-live-p niwa--view-buffer)
      (with-current-buffer niwa--view-buffer
        (niwa-pending-inputs-schedule-held-input-delivery))))
  (niwa-collaboration--publish-status room)
  (niwa-collaboration--publish-queue room)
  ;; Settings such as effort can change without changing public status.
  (if session-action
      (niwa-collaboration-recovery--send-owners room)
    (niwa-collaboration-recovery-send room peer)))

(defun niwa-collaboration-recovery--assert-idle (session buffer)
  "Require authority to change idle SESSION in BUFFER."
  (when (or (niwa-turn-busy-p buffer) (niwa-agent-control-active-turn-p session))
    (user-error "Wait for or interrupt running turns before recovering the session"))
  (niwa-session-artifacts-assert-new-mutation-authority session))

(defun niwa-collaboration-recovery--timeout (overlay)
  "Settle an unanswered browser switch OVERLAY without prompting in Emacs."
  (when-let* ((buffer (overlay-buffer overlay)))
    (with-current-buffer buffer
      (let ((inhibit-interaction t))
        (condition-case err
            (niwa--prompt--settle overlay 'timeout)
          (user-error
           (niwa-diagnostic-message (niwa-diagnostic-scope buffer) "%s" (error-message-string err))))))))

(defun niwa-collaboration-recovery--ask (room peer prompt choices answer)
  "Offer PROMPT and CHOICES only to ROOM's initiating PEER, then call ANSWER."
  (let* ((buffer (current-buffer))
         (guest (niwa-collaboration--owner room peer))
         (audience (cons 'requester guest))
         (grant (niwa-collaboration--guest-follow-up-keys room guest))
         (session (plist-get room :session))
         (model gptel-model) (backend gptel-backend)
         (turn (niwa-session-turn-count session))
         (_ (unless (and niwa-collaboration-remote-interactions guest
                         (memq peer (niwa-collaboration--audience-peers-for room audience)))
              (user-error "Cannot ask about the context limit; enable remote interactions or switch in Emacs")))
         ;; Only the browser gets a decision surface.  The zero-width overlay
         ;; gives it the usual replay, authority and exactly-once settlement.
         (overlay (make-overlay (point-min) (point-min)))
         (timer (run-at-time 120 nil #'niwa-collaboration-recovery--timeout overlay)))
    (setq niwa-model-switch--cancel-question (lambda () (niwa--prompt--settle overlay ?q)))
    (overlay-put overlay 'niwa--callback
                 (lambda (key)
                   (cancel-timer timer)
                   (setq niwa-model-switch--cancel-question nil)
                   (when (and (not (eq key ?q))
                              (eq room (niwa-collaboration--room-for-buffer buffer))
                              (eq session niwa--session) (eq model gptel-model) (eq backend gptel-backend)
                              (equal turn (niwa-session-turn-count session))
                              (niwa-collaboration--guest-grant-valid-p grant session buffer))
                     (niwa-collaboration-recovery--assert-idle session buffer)
                     (funcall answer key)
                     (niwa-collaboration-recovery--publish room peer t))))
    (overlay-put overlay 'niwa--remote
                 (list :audience audience
                       :body (concat prompt "\n\n"
                                     (mapconcat (lambda (choice) (format "%s: %s" (nth 1 choice) (nth 2 choice)))
                                                choices "\n")
                                     (if (assq ?t choices) "\nAfter two minutes without an answer, trim first."
                                       "\nAfter two minutes without an answer, switch without trimming."))
                       :options (mapcar (lambda (choice) (cons (car choice) (capitalize (nth 1 choice))))
                                        choices)))
    (let (sent)
      (unwind-protect
          (unless (setq sent (niwa-collaboration--present-prompt room overlay))
            (user-error "Cannot deliver the context question; reconnect or switch in Emacs"))
        (unless sent (niwa--prompt--settle overlay ?q))))))

(defun niwa-collaboration-recovery-handle (room peer frame)
  "Apply the closed recovery action in FRAME for an authenticated ROOM owner."
  (unless (niwa-collaboration--owner room peer)
    (user-error "An owner link is required for recovery"))
  (let* ((buffer (niwa-collaboration--room-data-buffer room))
         (session (plist-get room :session))
         (action (plist-get frame :action))
         (value (plist-get frame :value))
         (session-action (not (member action '("status" "login" "login-code" "cancel-login" "update" "rename")))))
    (unless (and session (buffer-live-p buffer)) (user-error "Session is unavailable"))
    ;; Sign-in and runtime updates change the whole host, not this session.
    (when (and (member action '("login" "login-code" "cancel-login" "update"))
               (not (niwa-collaboration-host-authority-p
                     room (niwa-collaboration--owner room peer))))
      (user-error "Only a host owner can change provider sign-in"))
    (with-current-buffer buffer
      (let ((backend (if (plist-get frame :provider)
                         (gptel-get-backend (plist-get frame :provider))
                       gptel-backend)))
        (when session-action
          (niwa-collaboration-recovery--assert-idle session buffer))
        (when (and (plist-get frame :provider)
                   (member action '("status" "login" "login-code" "cancel-login")))
          (unless (and backend (niwa-auth-supported-p backend))
            (user-error "Provider does not support browser sign-in")))
        (pcase action
          ("status" nil)
          ("rename"
           (niwa-session-naming-rename
            session buffer (or (niwa-collaboration--guest-text value)
                               (user-error "Empty session name"))))
          ("model"
           (let ((provider (or (cdr (assoc value (niwa-model-candidates)))
                               (user-error "Model is unavailable"))))
             (niwa-model-switch
              buffer provider
              (lambda ()
                (niwa-model-set-session-provider session provider buffer)
                (niwa-coordination-approve-assignment-model session value)
                ;; The previous provider's login no longer gates this session.
                (niwa-recovery-clear session "authentication"))
              (apply-partially #'niwa-collaboration-recovery--ask room peer))))
          ("effort"
           (let ((effort (and (stringp value)
                              (cl-find value (niwa-model-supported-efforts gptel-model)
                                       :key #'symbol-name :test #'equal))))
             ;; An explicit nil selects the default.  Do not intern browser
             ;; strings or mistake an unknown effort for a default request.
             (unless (and (plist-member frame :value) (or (null value) effort))
               (user-error "Reasoning effort is unavailable"))
             (niwa-model-set-session-effort session effort buffer)))
          ("preset"
           (let ((name (and (stringp value) (intern-soft value))))
             (unless (assq name niwa-preset--registry) (user-error "Preset is unavailable"))
             (niwa-model-switch buffer (niwa-model-switch-preset-provider name)
                                (lambda () (niwa-preset-apply name buffer))
                                (apply-partially #'niwa-collaboration-recovery--ask room peer))))
          ("history"
           (unless (member (or value "root")
                           (niwa-collaboration-recovery--recoverable-histories session))
             (user-error "This native history is not awaiting recovery"))
           (niwa-claude-code-recover-history (or value "root")))
          ((or "input-discard" "input-requeue")
           (let ((entry (cl-find value (append (niwa-session-pending-steering session)
                                               (niwa-session-pending-follow-ups session))
                                 :key (lambda (row) (plist-get row :id)))))
             (unless (and entry (eq 'failed-turn (plist-get entry :state)))
               (user-error "Retained input is no longer awaiting review"))
             (let ((replacement (if (equal action "input-requeue")
                                    (niwa-pending-inputs--as-follow-up session entry)
                                  (niwa-pending-inputs--discard (list entry)) nil)))
               (niwa-pending-inputs--set-queues
                session 'steering (remq entry (niwa-session-pending-steering session))
                'follow-up (append (remq entry (niwa-session-pending-follow-ups session))
                                   (and replacement (list replacement)))))))
          ("login" (niwa-auth-start backend))
          ("login-code" (niwa-auth-submit-code backend (plist-get frame :id) value))
          ("cancel-login" (niwa-auth-cancel backend))
          ("update"
           (unless (niwa-claude-code-backend-p gptel-backend)
             (user-error "Runtime updates apply only to Claude Code sessions"))
           (niwa-claude-code-maintenance-check t))
          ("retry"
           (when (cl-find 'failed-turn (append (niwa-session-pending-steering session)
                                               (niwa-session-pending-follow-ups session))
                          :key (lambda (entry) (plist-get entry :state)))
             (user-error "Resolve retained input before resuming the queue"))
           (niwa-session-set-pending-input-failure-paused session nil)
           ;; A provider known to be failing is checked again; its success
           ;; wakes the queue.
           (condition-case nil (niwa-readiness-assert session) (user-error nil))
           (when (and (niwa-claude-code-backend-p gptel-backend)
                      (niwa-readiness-failed-p))
             (niwa-readiness-check)))
          (_ (user-error "Unknown recovery action")))
        (when (and (plist-get frame :provider)
                   (member action '("status" "login" "login-code" "cancel-login")))
          (plist-put (niwa-collaboration--owner room peer) :recovery-backend backend))
        (unless (and (member action '("model" "preset")) (bound-and-true-p niwa-model-switch--cancel-question))
          (niwa-collaboration-recovery--publish room peer session-action))))))

(provide 'niwa-collaboration-recovery)
;;; niwa-collaboration-recovery.el ends here
