;;; niwa-model-switch.el --- Fit the context before a smaller model takes over -*- lexical-binding: t; -*-

;;; Commentary:
;; A model or preset switch to a model whose usable input limit is below the
;; current context is settled at switch time, not by the first request.  With
;; a user present one question offers: let the current model trim its working
;; context first, compact, or cancel.  Unattended switches trim without asking
;; when model-directed editing is available.  When trimming falls short, the
;; first request's overflow summary remains the fallback.

;;; Code:

(require 'niwa-compact-estimation)
(require 'niwa-engine)
(require 'niwa-models)

(defvar niwa-claude-code-usage--meter)
(defvar niwa-compact-auto)

(declare-function gptel--model-name "ext:gptel" (model))
(declare-function gptel-get-backend "ext:gptel" (name))
(declare-function gptel-get-preset "ext:gptel" (name))
(declare-function niwa--submit-generated-turn "niwa-chat"
                  (prompt &optional display-text prompt-submission prepared-outcome trigger))
(declare-function niwa-compact "niwa-compact" (&optional aggressive instructions))
(declare-function niwa-readiness-assert "niwa-readiness" (session &optional backend))
(declare-function niwa-turn-busy-p "niwa-turn" (&optional buffer))
(declare-function niwa-working-context-enabled-p "niwa-working-context" (&optional info native))
(declare-function niwa-working-context--live-eval-p "niwa-working-context" (tools))
(autoload 'niwa--submit-generated-turn "niwa-chat")
(autoload 'niwa-compact "niwa-compact" nil t)
(autoload 'niwa-readiness-assert "niwa-readiness")
(autoload 'niwa-turn-busy-p "niwa-turn")
(autoload 'niwa-working-context-enabled-p "niwa-working-context")
(autoload 'niwa-working-context--live-eval-p "niwa-working-context")

(defconst niwa-model-switch--trim-prompt
  "This conversation switches to %s next, which accepts about %d input tokens; \
the current context is about %d.  Before the switch, use (niwa-context-buffer) \
to bring your working context below %d tokens: remove or shorten what is no \
longer needed and keep what open work depends on.  Do nothing else this turn."
  "Instruction for the outgoing model's trim turn.")

(defvar-local niwa-model-switch--cancel-question nil
  "Dismiss the remote question superseded by the next selection.")

(defvar-local niwa-model-switch--pending nil
  "Switch to run when this buffer's trim turn settles.")

(defun niwa-model-switch--policy (provider)
  "Return the size policy of PROVIDER with the current output settings."
  (list :backend (plist-get provider :backend) :model (plist-get provider :model)
        :max-tokens gptel-max-tokens :request-params gptel--request-params))

(defun niwa-model-switch--context-tokens ()
  "Return the current context size in tokens.
Prefer the current engine's last meter reading, else the transcript estimate."
  (or (plist-get (if (niwa-engine-external-p gptel-backend)
                     (bound-and-true-p niwa-claude-code-usage--meter)
                   niwa-compact-estimation--usage-totals)
                 :context)
      (niwa-compact-estimation-estimate-tokens)))

(defun niwa-model-switch--preset-key (name key)
  "Return KEY of preset NAME, inherited from its last parent setting it."
  (let ((preset (gptel-get-preset name)) value)
    (if (plist-member preset key)
        (plist-get preset key)
      (dolist (parent (ensure-list (plist-get preset :parents)) value)
        (when-let* ((found (niwa-model-switch--preset-key parent key)))
          (setq value found))))))

(defun niwa-model-switch-preset-provider (name)
  "Return the provider preset NAME selects, or nil when it keeps the model."
  (when-let* ((model (niwa-model-switch--preset-key name :model)))
    (let ((backend (niwa-model-switch--preset-key name :backend)))
      (list :backend (if (stringp backend) (gptel-get-backend backend)
                       (or backend gptel-backend))
            :model model))))

(defun niwa-model-switch--ask (context usable name trim compact method finish)
  "Choose how to fit CONTEXT into NAME's USABLE limit, then call FINISH.
TRIM enables trimming; COMPACT describes compaction.  METHOD is nil for
Emacs, t for unattended or a function presenting the choices remotely."
  (let* ((prompt (format "Context (~%dk tokens) exceeds %s's limit (~%dk)."
                         (/ context 1000) name (/ usable 1000)))
         (choices `(,@(and trim '((?t "trim first" "Let the current model shorten its context, then switch")))
                    (?c "compact" ,compact)
                    (?q "cancel" "Stay on the current model")))
         (answer (lambda (key)
                   (funcall finish (pcase key
                                     ('timeout (and trim 'trim))
                                     (?t 'trim)
                                     (?c 'compact)
                                     (_ 'cancel))))))
    (cond ((functionp method) (funcall method prompt choices answer))
          (method (funcall answer 'timeout))
          (t (funcall answer (car (read-multiple-choice prompt choices)))))))

(defun niwa-model-switch--trim-failed (switch reason)
  "Run SWITCH unless a newer choice replaced it, as its trim cannot run: REASON."
  (when niwa-model-switch--pending
    (setq switch niwa-model-switch--pending niwa-model-switch--pending nil))
  (message "niwa: trim did not start (%s); switching" reason)
  (funcall switch))

(defun niwa-model-switch (buffer provider switch &optional unattended)
  "Call SWITCH in BUFFER once its context fits PROVIDER's usable input limit.
PROVIDER is the (:backend :model) plist SWITCH selects, or nil when SWITCH
keeps the model.  When PROVIDER's limit is smaller than the current model's
and the context, ask once whether to let the current model trim its working
context first, compact, or cancel.  UNATTENDED trims without asking when
trimming is available and otherwise switches at once.  A function instead
receives the prompt, choices and an answer callback taking a choice key or
`timeout'.  Batch Emacs defaults to unattended.  A switch during the trim
turn replaces the waiting one; another busy BUFFER switches at once.
The first request's overflow summary stays the fallback."
  (with-current-buffer buffer
    (when niwa-model-switch--cancel-question (funcall niwa-model-switch--cancel-question))
    (if niwa-model-switch--pending
        (progn (setq niwa-model-switch--pending switch)
               (message "niwa: the model changes when the trim turn ends"))
      (niwa-model-switch--check buffer provider switch (or unattended noninteractive)))))

(defun niwa-model-switch--check (buffer provider switch unattended)
  "Fit BUFFER's context before SWITCH selects PROVIDER; see `niwa-model-switch'.
UNATTENDED selects how to ask or whether to trim automatically."
  (let* ((new (and provider (niwa-model-switch--policy provider)))
         (usable (and new (niwa-model-usable-input-tokens new)))
         (context (and usable
                       (< usable (niwa-model-usable-input-tokens
                                  (niwa-model-switch--policy
                                   (list :backend gptel-backend :model gptel-model))))
                       (not (niwa-turn-busy-p buffer))
                       (niwa-model-switch--context-tokens))))
    (if (not (and context (> context usable)))
        (funcall switch)
      (let* ((name (gptel--model-name (plist-get provider :model)))
             (native (niwa-engine-external-p (plist-get provider :backend)))
             ;; Native history only becomes local at the first gptel request,
             ;; whose overflow summary then makes it fit.
             (deferred (or native (niwa-engine-external-p gptel-backend)))
             (trim (and (niwa-working-context-enabled-p)
                        (niwa-working-context--live-eval-p gptel-tools))))
        (niwa-model-switch--ask
         context usable name trim
         (cond (native "Switch; Claude compacts on the next request")
               (deferred (if (bound-and-true-p niwa-compact-auto)
                             "Switch; the first request summarizes first"
                           "Switch; an oversized first request stops until you compact"))
               (t "Summarize the conversation, then switch"))
         unattended
         (lambda (choice)
           (with-current-buffer buffer
             (niwa-model-switch--apply choice switch buffer name usable context deferred))))))))

(defun niwa-model-switch--apply (choice switch buffer name usable context deferred)
  "Apply CHOICE for SWITCH to NAME in BUFFER with USABLE tokens for CONTEXT.
DEFERRED leaves compaction to the next request."
  (pcase choice
    ('trim
     (setq niwa-model-switch--pending switch)
     (condition-case err
         (progn
           ;; Refuse a held old model before the prompt is committed.
           (niwa-readiness-assert niwa--session)
           (niwa--submit-generated-turn
            (format niwa-model-switch--trim-prompt
                    name usable context (floor (* 0.9 usable)))
            (format "Trim the working context for %s" name) nil nil 'model-switch-trim)
           ;; Rejected before admission: no settlement will run it.
           (when (and niwa-model-switch--pending (not (niwa-turn-busy-p buffer)))
             (niwa-model-switch--trim-failed switch "not admitted")))
       ;; A held or failing old model must not block the switch itself.
       (error (niwa-model-switch--trim-failed switch (error-message-string err)))))
    ('compact
     (funcall switch)
     (unless deferred (niwa-compact)))
    ('cancel (message "niwa: model unchanged"))
    (_ (funcall switch))))

(defun niwa-model-switch--turn-settled (outcome)
  "Run the switch awaiting this buffer's trim turn unless OUTCOME is `aborted'."
  (when-let* ((switch niwa-model-switch--pending))
    (setq niwa-model-switch--pending nil)
    (if (eq outcome 'aborted)
        (message "niwa: trim stopped; model unchanged")
      (funcall switch))))

(add-hook 'niwa-turn-settled-functions #'niwa-model-switch--turn-settled)

(provide 'niwa-model-switch)
;;; niwa-model-switch.el ends here
