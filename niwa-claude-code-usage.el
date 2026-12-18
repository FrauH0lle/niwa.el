;;; niwa-claude-code-usage.el --- Native sample usage -*- lexical-binding: t -*-

;;; Commentary:
;; SDK message usage is cumulative within one sample, not across a turn.
;; Keep message identities so streamed and consolidated duplicates do not add
;; cost twice.  The adapter's final prompt total remains terminal authority.
;;
;; The opt-in model-directed meter (`niwa-compaction' t)
;; reuses those measured counters.  Its context is the input side of the
;; latest sample, never the adapter's `usage_update' `used' (which adds output
;; and falls back to 0 after compaction); that notification only supplies the
;; window.  Unknown counters stay unknown: no estimate, no price.

;;; Code:

(require 'niwa-engine)

;; `niwa-working-context'
(defvar niwa-compaction)

(defvar-local niwa-claude-code-usage--samples nil
  "SDK sample identities already charged in this buffer, by native session.
Only the current prompt's rows may still receive cumulative updates.")

(defvar-local niwa-claude-code-usage--meter nil
  "Meter state of this chat buffer, kept across requests and compaction.
Earlier requests fold into :closed when the next begins.  The :current
entry pairs the request ID with its latest counters, not their deltas.")

(defun niwa-claude-code-usage--meter-buffer (owner)
  "Return OWNER's chat buffer when it is eligible for the Claude meter.
Retained children need their own admission and an eligible Eval roster.
Isolated native workloads never participate."
  (let ((info (niwa-engine-info owner)))
    (when-let* (((not (plist-get info :niwa-native-isolated)))
                (buffer (plist-get info :buffer))
                ((buffer-live-p buffer))
                ((eq t (buffer-local-value 'niwa-compaction buffer)))
                ((or (niwa-request-p owner)
                     (and (plist-get info :niwa-native-eval)
                          (eq owner (buffer-local-value 'niwa--agent-invocation buffer))
                          (niwa-request-p (plist-get info :niwa-request))
                          (eq (plist-get info :niwa-request)
                              (buffer-local-value 'niwa--current-request buffer))))))
      buffer)))

(defmacro niwa-claude-code-usage--with-meter (owner &rest body)
  "Run BODY in OWNER's chat buffer with `meter' bound to its state, or do nothing."
  (declare (indent 1))
  `(when-let* ((buffer (niwa-claude-code-usage--meter-buffer ,owner)))
     (with-current-buffer buffer
       (let ((meter niwa-claude-code-usage--meter)
             (admission (if (niwa-request-p ,owner) ,owner (plist-get (niwa-engine-info ,owner) :niwa-request))))
         (unless meter
           (setq meter (list :turn 0 :started (float-time (niwa-request-started-at admission)))))
         (prog1 (progn ,@body)
           (setq niwa-claude-code-usage--meter meter))))))

(defun niwa-claude-code-usage--fold (closed row)
  "Add ROW to CLOSED, keeping unknown totals unknown."
  (cl-loop for key in '(:input :cached :output)
           for old = (if closed (plist-get closed key) 0)
           for new = (plist-get row key)
           append (list key (and old new (+ old new)))))

(defun niwa-claude-code-usage--meter-request (owner &optional sample row new)
  "Replace OWNER's request totals and update the latest SAMPLE from ROW.
NEW means this is the first observation of SAMPLE in the SDK usage table."
  (niwa-claude-code-usage--with-meter owner
    (when new
      (cl-incf (plist-get meter :turn))
      (setf (plist-get meter :last-id) sample))
    (when (and sample (equal sample (plist-get meter :last-id)))
      (setf (plist-get meter :context)
            (cl-loop for key in '(input_tokens cache_creation_input_tokens cache_read_input_tokens)
                     for n = (alist-get key row)
                     unless (natnump n) return nil
                     sum n)))
    (let* ((info (niwa-engine-info owner))
           (id (niwa-request-id admission))
           (current (plist-get meter :current))
           (tokens (plist-get info :tokens-full))
           (complete (not (or (plist-get info :niwa-usage-pending)
                              (plist-get info :niwa-usage-incomplete)))))
      (when (and current (not (equal id (car current))))
        (setf (plist-get meter :closed)
              (niwa-claude-code-usage--fold (plist-get meter :closed) (cdr current))))
      (setf (plist-get meter :current)
            (list id :input (and complete (plist-get tokens :input))
                  :output (and complete (plist-get tokens :output))
                  :cached (and (plist-get info :niwa-claude-cached-known)
                               (not (plist-get info :niwa-usage-cached-gap))
                               (plist-get tokens :cached)))))))

(defun niwa-claude-code-usage--meter-window (owner notification)
  "Record OWNER's context window from an adapter `usage_update' NOTIFICATION."
  (let ((update (alist-get 'update (alist-get 'params notification))))
    (when (equal "usage_update" (alist-get 'sessionUpdate update))
      (let ((size (alist-get 'size update)))
        (niwa-claude-code-usage--with-meter owner
          (setq meter (plist-put meter :window (and (natnump size) (> size 0) size))))))))

(defun niwa-claude-code-usage-meter-compacted (owner)
  "Retire OWNER's pre-compaction context reading, keeping totals and turns.
The adapter's own post-compaction figure can be a 0 fallback; the next
measured sample re-arms the reading."
  (niwa-claude-code-usage--with-meter owner
    (setq meter (plist-put (plist-put meter :context nil) :last-id nil))))

(defun niwa-claude-code-usage-meter-reading (owner)
  "Return OWNER's undelivered meter as (TURN . SUM), or nil.
SUM is the plist `niwa-reminders-context-meter-format' takes.  Nil without a
new measured sample since the last delivery.  Totals are omitted, never
guessed, once any request's counters were incomplete; no price exists."
  (niwa-claude-code-usage--with-meter owner
    (let ((turn (plist-get meter :turn)) (context (plist-get meter :context)))
      (when (and (natnump context) (> turn (or (plist-get meter :delivered) 0)))
        (cons turn (append (list :turn turn :context context
                                 :window (plist-get meter :window)
                                 :started (plist-get meter :started))
                           (niwa-claude-code-usage--fold
                            (plist-get meter :closed) (cdr (plist-get meter :current)))))))))

(defun niwa-claude-code-usage-meter-delivered (owner turn)
  "Record that OWNER's meter reading for TURN reached Claude."
  (niwa-claude-code-usage--with-meter owner
    (setq meter (plist-put meter :delivered (max turn (or (plist-get meter :delivered) 0))))))

(defun niwa-claude-code-usage--add-base (target base tokens)
  "Return TARGET with each TOKENS counter added to its BASE counter."
  (cl-loop for (key value) on tokens by #'cddr
           do (setq target (plist-put target key (+ value (or (plist-get base key) 0)))))
  target)

(defun niwa-claude-code-usage--replayed-p (info session id)
  "Record new sample ID or report a replay from a prior prompt in SESSION.
INFO identifies the owning transcript, which survives an adapter reconnect."
  (when-let* (((stringp session)) (buffer (plist-get info :buffer)) ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (unless niwa-claude-code-usage--samples
        (setq niwa-claude-code-usage--samples (make-hash-table :test #'equal)))
      (let ((key (cons session id)))
        (prog1 (gethash key niwa-claude-code-usage--samples)
          (puthash key t niwa-claude-code-usage--samples))))))

(defun niwa-claude-code-usage-observe (owner notification)
  "Record live top-level SDK sample usage from NOTIFICATION for OWNER.
Only nonnegative counters establish known usage.  Partial deltas retain prior
fields, and replayed or older snapshots cannot reduce a sample's counters.
Cache creation contributes to normalized input; cached reads stay separate."
  (niwa-claude-code-usage--meter-window owner notification)
  (when (equal "_claude/sdkMessage" (alist-get 'method notification))
    (let* ((message (alist-get 'message (alist-get 'params notification)))
           (type (alist-get 'type message))
           (event (alist-get 'event message))
           (kind (alist-get 'type event))
           (info (niwa-engine-info owner))
           (rows (plist-get info :niwa-claude-sample-usage))
           (current (plist-get info :niwa-claude-sample-id))
           sample id usage noted new entry)
      (unless (alist-get 'parent_tool_use_id message)
        (cond
         ((and (equal type "stream_event") (equal kind "message_start"))
          (setq sample (alist-get 'message event)
                current (unless (equal "<synthetic>" (alist-get 'model sample))
                          (alist-get 'id sample))
                id current usage (alist-get 'usage sample)))
         ((and (equal type "stream_event") (equal kind "message_delta"))
          (setq id current usage (alist-get 'usage event)))
         ((and (equal type "stream_event") (equal kind "message_stop"))
          (setq current nil))
         ((equal type "result")
          (setq info (plist-put info :niwa-claude-hook-stopped
                                (equal "hook_stopped" (alist-get 'terminal_reason message)))))
         ;; Native compaction, however triggered, retires the measured context.
         ((and (equal type "system") (equal "compact_boundary" (alist-get 'subtype message)))
          (niwa-claude-code-usage-meter-compacted owner))
         ((equal type "assistant")
          (setq sample (alist-get 'message message))
          (unless (equal "<synthetic>" (alist-get 'model sample))
            (setq id (alist-get 'id sample) usage (alist-get 'usage sample)))))
        (when (and (stringp id) (not (string-empty-p id))
                   (not (member id (plist-get info :niwa-claude-finished-samples)))
                   (or (setq entry (assoc id rows))
                       (not (niwa-claude-code-usage--replayed-p
                             info (alist-get 'sessionId (alist-get 'params notification)) id))))
          (let ((row (cdr entry)))
            (setq new (not entry))
            (dolist (key '(input_tokens output_tokens cache_creation_input_tokens cache_read_input_tokens))
              (when-let* ((value (alist-get key usage)) ((natnump value)))
                (setf (alist-get key row) (max value (or (alist-get key row) 0)))))
            (setf (alist-get id rows nil nil #'equal) row))
          (let (tokens complete)
            (dolist (mapping '((:input input_tokens cache_creation_input_tokens)
                               (:output output_tokens) (:cached cache_read_input_tokens)
                               (:cache cache_creation_input_tokens)))
              (let ((known (cl-remove-if-not
                            (lambda (row)
                              (cl-some (lambda (key) (assq key (cdr row))) (cdr mapping)))
                            rows)))
                (when known
                  (let ((count (cl-loop for row in known sum
                                       (cl-loop for key in (cdr mapping)
                                                sum (or (alist-get key (cdr row)) 0)))))
                    (setq tokens (plist-put tokens (car mapping) count))
                    (when (cl-every (lambda (row)
                                      (cl-every (lambda (key) (assq key (cdr row))) (cdr mapping)))
                                    rows)
                      (setq complete (plist-put complete (car mapping) count)))))))
            (setq info (plist-put info :niwa-claude-prompt-usage complete))
            (setq info (plist-put info :niwa-claude-cached-known
                                  (natnump (plist-get complete :cached))))
            (setq info (plist-put info :niwa-usage-pending
                                  (not (and (natnump (plist-get complete :input))
                                            (natnump (plist-get complete :output))))))
            (when (plist-member info :niwa-claude-usage-base)
              (let ((base (plist-get info :niwa-claude-usage-base)))
                (setq tokens (niwa-claude-code-usage--add-base (copy-sequence base) base tokens))))
            (setq info (plist-put info :tokens-full tokens)
                  noted t)))
        (setf (niwa-engine-info owner)
              (plist-put (plist-put info :niwa-claude-sample-id current)
                         :niwa-claude-sample-usage rows))
        (when noted
          (niwa-claude-code-usage--meter-request owner id (alist-get id rows nil nil #'equal) new))))))

(defun niwa-claude-code-usage-complete (owner outcome)
  "Merge native prompt totals from OUTCOME into OWNER's request usage.
Reported totals replace sample counters except that a hook stop cannot
reduce observed usage.  Prior context
continuations contribute their frozen base exactly once.  Missing counters
retain a request-level incomplete marker even after later complete prompts."
  (let* ((info (niwa-engine-info owner))
         (base (plist-get info :niwa-claude-usage-base))
         (known (copy-sequence (plist-get info :tokens-full)))
         (tokens (plist-get outcome :tokens))
         (current (plist-get info :niwa-claude-prompt-usage))
         (complete (cl-every (lambda (key)
                               (or (natnump (plist-get tokens key))
                                   (natnump (plist-get current key))))
                             '(:input :output))))
    (setq info (plist-put info :niwa-usage-pending (not complete)))
    (unless complete
      (setq info (plist-put info :niwa-usage-incomplete t)))
    ;; Cached reads are not part of completeness, so the meter tracks them alone.
    (let ((cached (or (natnump (plist-get tokens :cached))
                      (natnump (plist-get current :cached)))))
      (setq info (plist-put info :niwa-claude-cached-known cached))
      (unless cached (setq info (plist-put info :niwa-usage-cached-gap t))))
    (setq known (niwa-claude-code-usage--add-base known base tokens))
    ;; A hook-stopped adapter can report only the last of several samples.
    (when (plist-get info :niwa-claude-hook-stopped)
      (cl-loop for (key value) on (plist-get info :tokens-full) by #'cddr
               when (and (natnump value) (< (or (plist-get known key) 0) value))
               do (setq known (plist-put known key value)))
      (setq info (plist-put info :niwa-claude-hook-stopped nil)))
    (setf (niwa-engine-info owner) (plist-put info :tokens-full known))
    (niwa-claude-code-usage--meter-request owner)
    (plist-put outcome :tokens known)))

(provide 'niwa-claude-code-usage)
;;; niwa-claude-code-usage.el ends here
