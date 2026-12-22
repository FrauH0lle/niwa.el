;;; niwa-claude-code-session.el --- Subscription session dispatch -*- lexical-binding: t -*-

;;; Commentary:
;; Connects normal session selection to the request-owned ACP runner.  Root
;; native history is resumed, including in note sessions; each shared-item turn
;; starts an isolated native conversation from its selected prompt.  The local
;; installed agent owns those histories; session metadata stores references,
;; never credentials or a replay queue for tool effects.

;;; Code:

(require 'niwa-acp-turn)
(require 'niwa-claude-code)
(require 'niwa-claude-code-context)
(require 'niwa-claude-code-history)
(require 'niwa-context-delivery)
(require 'niwa-file-state)
(require 'niwa-implementation-policy)
(require 'niwa-presets)
(require 'niwa-readiness)
(require 'niwa-reminders)
(require 'niwa-session-artifacts)
(require 'niwa-shared-conversation)
(require 'niwa-skills-core)
(require 'niwa-tool-render-data)
(require 'niwa-tools)
(require 'niwa-transcript)
(require 'niwa-turn)

;; `niwa-agent-conversation'
(autoload 'niwa-agent-conversation-prepare-save "niwa-agent-conversation")

;; `niwa-note-conversation'
(declare-function niwa-note-conversation-record-input
                  "niwa-note-conversation" (session data))
(autoload 'niwa-note-conversation-record-input "niwa-note-conversation")

;; `niwa-selection-address'
(declare-function niwa-selection-base "niwa-selection-address" ())
(autoload 'niwa-selection-base "niwa-selection-address")

;; `niwa-session-publication'
(declare-function niwa-session-publication-barrier "niwa-session-publication" (session &optional token))
(autoload 'niwa-session-publication-barrier "niwa-session-publication")
(autoload 'niwa-session-publication-publish "niwa-session-publication")

;; `niwa-skills-invoke'
(defvar niwa-skills--pending-request-context)
(declare-function niwa-skills-request-model-policy "niwa-skills-invoke" ())
(autoload 'niwa-skills-request-model-policy "niwa-skills-invoke")

;; `niwa-structs'
(defun niwa-claude-code--forget-instructions (session owner)
  "Forget SESSION's context base and path acknowledgements for OWNER."
  (when-let* ((buffer (if (equal owner "/root") (niwa-session-root-buffer session)
                        (when-let* ((record (cdr (assoc owner (niwa-session-agent-registry session)))))
                          (niwa-agent-record-conversation-buffer record))))
              ((buffer-live-p buffer)))
    (with-current-buffer buffer (niwa-context-delivery-forget owner)))
  (setf (niwa-session-workspace-instruction-hashes session)
        (mapcar (lambda (entry)
                  (cons (car entry) (unless (equal owner (caar entry)) (cdr entry))))
                (niwa-session-workspace-instruction-hashes session))))

(defun niwa-claude-code-reset-root-delivery (session)
  "Forget root context acknowledgements when SESSION changes engines.
Child conversations keep their independent path-instruction acknowledgements."
  (niwa-claude-code--forget-instructions session "/root")
  (setf (niwa-session-mentions-shown session) (make-hash-table :test #'equal))
  (niwa-reminders-rearm-plan-reference session))

(defun niwa-claude-code-history-barrier (session)
  "Drain earlier writes before changing SESSION's native history.
An unrelated recovery must not be mistaken for a retained native edit."
  (niwa-session-publication-barrier session)
  (when (niwa-session-pending-publication session)
    (signal 'niwa-session-publication-pending nil)))

(defun niwa-claude-code-publish-history (session buffer &optional settled)
  "Commit SESSION's native identity and transcript in BUFFER before dispatch.
SETTLED updates the latest fork point during Retry preparation."
  ;; A nested sidecar alone would publish detachment without its selection.
  (let ((niwa-session-artifacts--terminal-sessions
         (cons session niwa-session-artifacts--terminal-sessions))
        (niwa-session-artifacts-require-agent-commit-p t))
    (unless (niwa-session-artifacts-save session buffer settled t)
      (error "Native conversation history did not publish"))))

(defun niwa-claude-code-release-history (session &optional scope at-turn child automatic receipt)
  "Detach SESSION's native history in SCOPE for transcript continuation.
SCOPE defaults to root; a child keeps an unstarted marker for recovery.
Persist detachment before dispatch so returning to Claude cannot resume an
external conversation missing intervening gptel turns.  Selection alone does
not call this operation.  Edited histories discard prior native coordinates.
AT-TURN defaults to the active or next admitted turn; explicit recovery can
detach immediately at the committed turn instead.  A live CHILD restart has
already drained earlier writes and must publish its own selection atomically.
AUTOMATIC requires unedited foreign history after draining earlier writes.
RECEIPT identifies a new selection published at this same boundary."
  (setq scope (or scope "root"))
  (when (or (and child automatic)
            (and (not child) (assoc scope (niwa-session-external-conversations session))))
    (niwa-claude-code-history-barrier session))
  (when (and child (not (and (eq session (niwa-agent-invocation-parent-session child))
                             (equal scope (niwa-agent-invocation-require-path child))
                             (niwa-claude-code-history-owner-p child))))
    (error "Claude restart no longer owns this child conversation"))
  ;; A detachment marker retains fork coordinates, not an attached history.
  ;; Releasing it again would forget the new engine's delivery receipts.
  (when-let* ((history (alist-get scope (niwa-session-external-conversations session) nil nil #'equal))
              ((plist-get history :id))
              ((or (not automatic) (niwa-claude-code-history-needs-excerpt-p history))))
    (let* ((previous (niwa-session-external-conversations session))
           (head (plist-get (niwa-session-publication session) :head))
           (hashes (niwa-session-workspace-instruction-hashes session))
           (mentions (niwa-session-mentions-shown session))
           (reminder (cl-find 'plan-reference (niwa-session-reminders session)
                              :key #'niwa-reminder-type))
           (fired (and reminder (niwa-reminder-last-fired reminder)))
           (turn (or at-turn (niwa-current-turn session))))
      (setf (niwa-session-external-conversations session)
            (cons (cons scope (niwa-claude-code-history-detached
                               history turn (and receipt (niwa-claude-code-history-requirement session child receipt))))
                  (cl-remove scope previous :key #'car :test #'equal)))
      (if (equal scope "root")
          (niwa-claude-code-reset-root-delivery session)
        (niwa-claude-code--forget-instructions session scope))
      (condition-case err
          (cond
           ((not child) (niwa-claude-code-publish-history session (current-buffer)))
           (automatic
            ;; Unlike a working-context restart, no transcript edit accompanies detachment.
            (niwa-session-artifacts-publish-sidecar-state session (niwa-session-root-buffer session)))
           (t
            (let ((niwa-session-artifacts--terminal-sessions
                   (cons session niwa-session-artifacts--terminal-sessions)))
              (niwa-session-artifacts-call-with-checkpoint
               session
               (lambda ()
                 (let* ((save (niwa-agent-conversation-prepare-save child))
                        (artifacts (plist-get save :artifacts)))
                   (unless (cdr artifacts)
                     (error "Missing child transcript for native restart"))
                   (niwa-session-publication-publish session artifacts t t)
                   (funcall (plist-get save :finish))))))))
        ((error quit)
         ;; A changed head or retained recovery precludes rollback, never authorizes dispatch.
         (when (and (equal head (plist-get (niwa-session-publication session) :head))
                    (not (niwa-session-pending-publication session)))
           (setf (niwa-session-external-conversations session) previous
                 (niwa-session-workspace-instruction-hashes session) hashes
                 (niwa-session-mentions-shown session) mentions)
           (when reminder (setf (niwa-reminder-last-fired reminder) fired)))
         (signal (car err) (cdr err)))))
    (unless automatic
      (message "niwa: %s will continue from its retained transcript on the next send" scope))))

(defun niwa-claude-code--command-session ()
  "Return the session of the current data, view or composer buffer, or nil."
  (or (bound-and-true-p niwa--session)
      (and (buffer-live-p (bound-and-true-p niwa--data-buffer))
           (buffer-local-value 'niwa--session niwa--data-buffer))))

;;;###autoload
(defun niwa-claude-code-recover-history (&optional scope)
  "Recover SCOPE from its retained transcript on the next send.
SCOPE is root (the default) or a retained child's canonical path.
Detach the native reference without deleting the transcript or replaying
effects.
The next Claude turn uses the working selection if present, or a labelled
excerpt, rather than an exact resume.
This command does not start a model request or resume a paused Goal."
  (interactive
   (let ((session (niwa-claude-code--command-session)))
     (list (completing-read "Recover Claude conversation: "
                            (and session
                                 (cl-loop for (scope . _) in (niwa-session-external-conversations session)
                                          when (or (equal scope "root")
                                                   (assoc scope (niwa-session-agent-registry session)))
                                          collect scope))
                            nil t nil nil "root"))))
  (setq scope (or scope "root"))
  (let* ((session (niwa-claude-code--command-session))
         (buffer (and session (niwa-session-root-buffer session))))
    (unless (buffer-live-p buffer) (user-error "No live niwa session here"))
    (with-current-buffer buffer
      (when (or buffer-read-only (bound-and-true-p niwa-session--read-only-mode))
        (user-error "This session is open read-only"))
      (niwa-session-artifacts-assert-new-mutation-authority session)
      (when (or (niwa-turn-busy-p buffer)
                (niwa-agent-control-active-turn-p session))
        (user-error "Wait for or interrupt running turns before recovering Claude history"))
      (when-let* ((goal (niwa-session-goal session))
                  ((eq 'active (niwa-goal-status goal))))
        (user-error "Pause the Goal before recovering Claude history"))
      (unless (and (assoc scope (niwa-session-external-conversations session))
                   (or (equal scope "root")
                       (assoc scope (niwa-session-agent-registry session))))
        (user-error "No retained Claude conversation at %s" scope))
      (niwa-claude-code-release-history session scope (or (niwa-session-turn-count session) 0))
      (when (niwa-recovery-clear session "request")
        (niwa-recovery-save session)))))

(defconst niwa-claude-code--restart-note
  "Continue from the selected conversation without repeating completed effects."
  "Final block of a native restart prompt.")

(defconst niwa-claude-code--edit-missed-note
  "The working context edit did not apply. Context is unchanged."
  "Pending notice for an edit whose turn ended without a confirmed stop.")

(defun niwa-claude-code--report-unapplied-edits (owner session buffer)
  "Report OWNER's edits that did not apply, now that its turn ended in BUFFER.
A mid-turn refusal waits for this: the transcript was still streaming.  An
edit still staged without a confirmed restart is dropped; only root edits
notify SESSION's next root prompt, and a refusal only if its turn event was
never delivered.  Return non-nil when a staged edit was dropped."
  (let ((info (niwa-engine-info owner)) (live (buffer-live-p buffer)))
    (cl-flet ((miss ()
                ;; The turn is over; a turn event would not cross into the next admission.
                (unless (niwa-agent-invocation-p owner)
                  (unless (member niwa-claude-code--edit-missed-note (niwa-session-pending-reminders session))
                    (niwa-session-enqueue-pending-reminder session niwa-claude-code--edit-missed-note))
                  (niwa-session-ensure-reminder session (niwa-reminders-make-pending-events)))))
      (when-let* ((failed (plist-get info :niwa-native-edit-failed)))
        (setf (niwa-engine-info owner) (plist-put info :niwa-native-edit-failed nil))
        (when live (with-current-buffer buffer (niwa-working-context-insert-audit failed)))
        (unless (eq failed (plist-get (niwa-engine-info owner) :niwa-native-edit-heard))
          (miss)))
      (when (and (plist-get (niwa-engine-info owner) :niwa-native-edit)
                 (not (plist-get (niwa-engine-info owner) :niwa-native-restart)))
        (setf (niwa-engine-info owner) (plist-put (niwa-engine-info owner) :niwa-native-edit nil))
        (when live
          (with-current-buffer buffer
            (niwa-working-context-insert-audit
             (niwa-working-context-failed-audit "the turn ended without a confirmed stop" t))))
        (miss)
        t))))

(defun niwa-claude-code--native-restart (request session buffer history record outcome
                                                 prompt-start segment system)
  "Commit REQUEST's staged native edit; return (HISTORY . CONTENT) or nil.
SESSION's native RECORD in BUFFER was opened from HISTORY and ended with
successful OUTCOME.
PROMPT-START and SEGMENT locate the submitted prompt.  SYSTEM is the
composed native system prompt the replacement launches with.
Without a confirmed stop, the turn ends natively: drop the
edit and keep native history.  Only root edits notify the next root prompt.
Otherwise publish the edit and detachment together, then return released history
and selected content for a fresh conversation.
If the SDK reports a hook stop but the restart cannot proceed, signal an
error: the stopped turn has no answer and must not settle as one."
  (let* ((info (niwa-engine-info request))
         (child (and (niwa-agent-invocation-p request) request))
         (scope (if child (niwa-agent-invocation-require-path child) "root"))
         (dropped (niwa-claude-code--report-unapplied-edits request session buffer))
         expected edit)
    (cond
     (dropped
      (when (plist-get outcome :hook-stopped)
        (error "Turn incomplete: Claude stopped at a hook but the context restart was not confirmed"))
      nil)
     ((not (plist-get (niwa-engine-info request) :niwa-native-edit)) nil)
     (t
      (niwa-claude-code-history-barrier session)
      (unless (and record (eq buffer (marker-buffer prompt-start))
                   (niwa-claude-code-history-owner-p request)
                   (eq record (plist-get info :niwa-claude-history))
                   (eq record (alist-get scope (niwa-session-external-conversations session)
                                         nil nil #'equal))
                   (memq (plist-get record :state) '(in-flight ready))
                   ;; Native compaction rotated the prompt out of this segment.
                   (or child (eql segment (niwa-session-current-segment session))))
        (error "Claude stopped for a context restart that cannot proceed; send again to continue natively"))
      (niwa-claude-code-history-settle request history record outcome t)
      (with-current-buffer buffer
        ;; Roll back the selection only together with its native reference.
        (let (failure)
          (atomic-change-group
            (let ((committed (niwa-claude-code-history-commit-edit request)))
              (setq expected (car committed) edit (cdr committed)))
            (let ((inhibit-message t) (message-log-max nil))
              (condition-case err
                  (niwa-claude-code-release-history
                   session scope (if child (niwa-agent-invocation-parent-turn child)
                                   (niwa-request-turn request)) child nil expected)
                ((error quit)
                 (when (eq record (alist-get scope (niwa-session-external-conversations session) nil nil #'equal))
                   (signal (car err) (cdr err)))
                 (setq failure err)))))
          ;; A selection cannot prove a particular Read range survived intact.
          (unless child (niwa-session-forget-read-ranges session))
          (when failure (signal (car failure) (cdr failure)))
          (niwa-claude-code-history-show-replacement request))
        (niwa-claude-code-prepare-restart request)
        (setf (niwa-engine-info request)
              (plist-put (plist-put (niwa-engine-info request) :niwa-native-restart nil)
                         :niwa-native-message-id nil))
        (let ((released (alist-get scope (niwa-session-external-conversations session)
                                   nil nil #'equal))
              (blocks (vector `((type . "text") (text . ,niwa-claude-code--restart-note)))))
          ;; Retry starts at the replacement, not at the turn's first prompt.
          ;; Keep :position at the whole response for post-response hooks.
          (let ((next (niwa-engine-info request)))
            (setq next (plist-put next :niwa-acp-prompted nil)
                  next (plist-put next :niwa-native-before-history (copy-tree released)))
            (unless child
              (setq next (plist-put next :niwa-retry-input (copy-tree blocks t))
                    next (plist-put next :niwa-retry-output-start (copy-marker (point-max)))))
            (setf (niwa-engine-info request) next))
          (message "niwa: continuing in a fresh Claude conversation from the selected context")
          (cons released
                (lambda ()
                  (niwa-claude-code-context-assemble request blocks released (point-max) edit system)))))))))

;;;###autoload
(defun niwa-claude-code-send (&optional model-input model-policy prepared-input trigger)
  "Send MODEL-INPUT through the effective Claude subscription MODEL-POLICY.
When input is omitted, read the latest submitted canonical transcript prompt.
An omitted policy resolves through the common request model resolver.
PREPARED-INPUT retries submitted content from its pre-failure boundary.
Rebuild a selected seed from its receipt, verifying its images again.
TRIGGER names the initiator of an automatic root turn."
  (let* ((niwa-implementation-policy--admission-preparation
          (niwa-implementation-policy-capture-preparation))
         (model-policy (or model-policy (niwa-skills-request-model-policy)))
         (backend (plist-get model-policy :backend))
         (model-id (plist-get model-policy :model))
         (model (gptel--model-name model-id))
         (effort (plist-get model-policy :effort))
         (session (or (and niwa--session
                           (niwa-claude-code-backend-p backend)
                           niwa--session)
                      (user-error "Select Claude Code in a niwa session first")))
         (buffer (current-buffer))
         ;; A shared-item question keeps its own context, apart from the room.
         (shared (niwa-shared-conversation-current))
         ;; Item prompts carry their precisely selected durable
         ;; history.  Resuming hidden history would reintroduce excluded turns,
         ;; and their turns must not enter the root's native history.
         (isolated shared)
         (history (and (not isolated)
                       (alist-get "root" (niwa-session-external-conversations session)
                                  nil nil #'equal)))
         ;; Another machine's unedited native history can only continue from
         ;; the transcript, so the admitted send detaches it instead of refusing.
         (foreign (niwa-claude-code-history-needs-excerpt-p history))
         rebuild
         (transcript-input (buffer-substring-no-properties
                            (niwa-transcript-prompt-transform-start) (point-max)))
         (prompt-start (copy-marker (niwa-transcript-prompt-transform-start)))
         (segment (niwa-session-current-segment session))
         (prompt (concat
                  (when shared (niwa-shared-conversation-prefix session shared t))
                  (niwa-tool-render-data-strip-non-media
                   (or model-input
                       (buffer-substring
                        (niwa-transcript-prompt-transform-start) (point-max))))))
         (pending (bound-and-true-p niwa-skills--pending-request-context))
         (request (or niwa--current-request
                      (niwa-request-begin session)))
         (system-prompt gptel-system-prompt)
         tools record selected restarted composed)
    (condition-case err
        (progn
          (unless (and (eq session (niwa-request-session request))
                       (eq request niwa--current-request))
            (error "Subscription send lost its admitted request"))
          (when foreign
            (niwa-claude-code-release-history session nil nil nil t)
            (setq history (alist-get "root" (niwa-session-external-conversations session)
                                     nil nil #'equal)))
          (setq rebuild (and (not isolated) (not prepared-input) (not (plist-get history :id))
                             (niwa-engine-root-history-p session)))
          (when rebuild
            (niwa-claude-code-reset-root-delivery session)
            (message "niwa: starting Claude with transcript history%s"
                     (if foreign " (its history belongs to another installation)" "")))
          (setf (niwa-engine-info request)
                (append (niwa-engine-info request)
                        (list :context (if (listp trigger) trigger (list :turn-trigger trigger))
                              :backend backend :model model-id :reasoning-effort effort
                              :niwa-readiness-runtime (niwa-readiness-runtime-key)
                              :niwa-native-before-history (copy-tree history)
                              :external-history t :niwa-native-isolated isolated
                              ;; A retry's prepared input may embed an excerpt
                              ;; that a restart cannot separate from the prompt.
                              :niwa-native-no-edit (and (or isolated prepared-input) t))))
          ;; goal-update visibility depends on the request's Goal attribution.
          (niwa-goal-capture-request request)
          ;; Resolve the selected preset's current tools, extras and
          ;; role choices before freezing the external turn's roster.
          ;; A request-only preset has already installed its own scope.
          (unless niwa-preset--temporary-p
            (when-let* ((preset gptel--preset)
                        ((assq preset niwa-preset--registry)))
              (niwa-preset--refresh-tools preset)
              (niwa-preset--setup-scope preset)))
          ;; Pending skills can restrict which specialists may become native.
          (niwa-preset-prepare-request request)
          (setq tools (niwa-tools-native-roster request))
          ;; Live Eval decides editor eligibility off the main thread.
          (setf (niwa-engine-info request)
                (plist-put (niwa-engine-info request) :niwa-native-eval
                           (and (memq (niwa-tool-get "eval" "niwa") tools) t)))
          ;; Preparation can settle before the agent returns an identity.  Record
          ;; that startup state without inventing a resumable native history.
          (unless (or history isolated)
            (setq history (list :engine 'claude-code :state 'unstarted))
            (setf (alist-get "root" (niwa-session-external-conversations session)
                             nil nil #'equal)
                  history)))
      ((error quit)
       ;; ACP has not installed its terminal owner yet.  Admission still owns
       ;; the failed or quit turn, including its reservation and busy/sleep state.
       (when (eq request niwa--current-request)
         ;; A reentrant submission may already own the next skill context.
         (when (and pending (eq pending niwa-skills--pending-request-context))
           (setq-local niwa-skills--pending-request-context nil))
         (setf (niwa-engine-info request)
               (plist-put (niwa-engine-info request) :error
                          (error-message-string err)))
         (niwa-preset--settle-terminal request nil 'error))
       (signal (car err) (cdr err))))
    (niwa-acp-turn-start
     request
     (lambda (mcp hook-command)
       (let* ((launch (niwa-claude-code-launch
                       (setq composed
                             (with-current-buffer buffer
                               (niwa-claude-code-context-system request system-prompt selected (plist-get history :id))))
                       mcp model effort (plist-get history :id) hook-command))
              (prepare (plist-get launch :prepare-session)))
         (setq launch
               (plist-put launch :restart-prompt
                          (lambda (_owner outcome)
                            (when-let* ((next (niwa-claude-code--native-restart
                                               request session buffer history record outcome
                                               prompt-start segment composed)))
                              (setq history (car next) record nil restarted t)
                              (cdr next)))))
         (if (not prepare) launch
           (plist-put launch :prepare-session
                      (lambda (connection metadata ready)
                        (funcall prepare connection metadata
                                 (lambda (acknowledged)
                                   (setf (niwa-engine-info request)
                                         (plist-put (niwa-engine-info request) :niwa-acknowledged-model
                                                    (alist-get 'currentValue
                                                               (niwa-claude-code--option acknowledged "model"))))
                                   (funcall ready acknowledged))))))))
     (lambda ()
       (let* ((blocks (or prepared-input (niwa-claude-code-context-input request prompt)))
              (info (niwa-engine-info request))
              (seed (plist-get info :niwa-retry-seed))
              (dispatch (plist-get info :niwa-retry-dispatch))
              (current (if seed (plist-get seed :blocks) blocks)))
         (cond
          (dispatch (apply #'niwa-claude-code-history-stage-input request dispatch))
          ((not (or isolated prepared-input))
           (niwa-claude-code-history-stage-input
            request prompt-start (alist-get 'text (aref blocks 0)) (cdr (append blocks nil)))))
         (let ((input (niwa-claude-code-context-assemble
                       request current history (if seed (plist-get seed :end) (and rebuild prompt-start))
                       (plist-get seed :edit) composed)))
           (setf (niwa-engine-info request)
                 (append (niwa-engine-info request)
                         (list :niwa-retry-prompt (copy-sequence prompt)
                               :niwa-retry-transcript-input transcript-input
                               :niwa-retry-model-policy (copy-tree model-policy))))
           (when (niwa-session-note-conversation session)
             (niwa-note-conversation-record-input
              session (list :system system-prompt :input input)))
           input)))
     tools
     (lambda (id)
       ;; Each item turn starts an isolated native conversation
       ;; that is never resumed, so its identity needs no durable reference.
       (unless isolated
         (niwa-claude-code-history-barrier session)
         ;; Draining prior saves can run cancellation and settlement callbacks.
         (unless (and (niwa-request-owner-p buffer request nil)
                      (eq session niwa--session)
                      (eql segment (niwa-session-current-segment session))
                      (eq history (alist-get "root" (niwa-session-external-conversations session) nil nil #'equal)))
           (error "Claude startup no longer owns this conversation"))
         (niwa-claude-code-history-assert-current history)
         ;; A submitted prompt belongs to native history even if interruption
         ;; precedes all output.  Exclude mutable leading Org metadata offsets.
         (setq record (niwa-claude-code-history-open
                       request id
                       (cons (niwa-session-current-segment session)
                             ;; A restarted conversation's input ends where the
                             ;; turn's re-anchored output resumes.
                             (+ (with-current-buffer buffer (niwa-selection-base))
                                (- (marker-position (plist-get (niwa-engine-info request)
                                                               (if restarted :tracking-marker :position)))
                                   (niwa-session-artifacts-content-start buffer))))
                       history))
         (setf (alist-get "root" (niwa-session-external-conversations session)
                          nil nil #'equal) record)
         ;; A crash after dispatch leaves an explicit uncertain turn.  The
         ;; retained ID is durable before any model-triggered effect can occur.
         (niwa-claude-code-publish-history session buffer)
         ;; Publishing the first metadata drawer at an empty buffer's start
         ;; leaves a non-advancing submission marker before that drawer.
         (let ((position (plist-get (niwa-engine-info request) :position)))
           (when (< position (niwa-session-artifacts-content-start buffer))
             (set-marker position (niwa-session-artifacts-content-start buffer))))))
     (lambda (outcome)
       ;; A turn ended at a boundary never reaches the restart.
       (niwa-claude-code--report-unapplied-edits request session buffer)
       (niwa-claude-code-history-settle request history record outcome))
     nil
     (lambda (done)
       (when (functionp system-prompt)
         (setq system-prompt (funcall system-prompt)))
       (niwa-claude-code-context-selected
        (lambda (value)
          (setq selected value)
          ;; Edited-file diffs are helper processes, as on gptel's dispatch;
          ;; prepare them before the prompt collects configured reminders.
          (when-let* ((cancel (niwa-reminders-retain-edited-files
                               request done)))
            (niwa-request-push-canceller request cancel))))))
    request))

(provide 'niwa-claude-code-session)
;;; niwa-claude-code-session.el ends here
