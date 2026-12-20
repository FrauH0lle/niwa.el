;;; niwa-claude-code-usage.el --- Native sample usage -*- lexical-binding: t -*-

;;; Commentary:
;; SDK message usage is cumulative within one sample, not across a turn.
;; Keep message identities so streamed and consolidated duplicates do not add
;; cost twice.  The adapter's final prompt total remains terminal authority.
;;
;; The session meter reuses the latest sample's input counters.  ACP reports
;; capacity, not when Claude will compact.  Only the same sample's resolved
;; SDK policy supplies the denominator.  Price each sample at its own
;; reported model's rates, never at the configured alias.

;;; Code:

(require 'niwa-engine)
(require 'niwa-meter-pricing)

;; `niwa-working-context'
(autoload 'niwa-working-context-buffer-p "niwa-working-context")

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
                ((or (and (niwa-request-p owner) (plist-get info :external-history))
                     (niwa-working-context-buffer-p buffer)))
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

(defun niwa-claude-code-usage--sample-cost (row)
  "Price the latest cumulative SDK counters in ROW, or return nil."
  (when-let* ((rates (alist-get 'rates row))
              (input (alist-get 'input_tokens row))
              (writes (alist-get 'cache_creation_input_tokens row))
              (cost (niwa-context-meter-cost
                     (list :input (+ input writes) :cache writes
                           :cached (alist-get 'cache_read_input_tokens row)
                           :output (alist-get 'output_tokens row))
                     rates)))
    (string-to-number (format "%.6f" cost))))

(defun niwa-claude-code-usage-request-cost (info)
  "Sum INFO's priced samples only when they account for the reported totals."
  (when-let* ((rows (plist-get info :niwa-claude-sample-usage))
              (prompt (plist-get info :niwa-claude-prompt-usage))
              (totals (plist-get info :tokens-full))
              ;; Terminal corrections cannot be attributed to individual models.
              ((cl-loop with prior = (plist-get info :niwa-claude-usage-base)
                        for (key count) on prompt by #'cddr
                        always (equal (+ count (or (plist-get prior key) 0))
                                      (plist-get totals key))))
              (base (if (plist-member info :niwa-claude-usage-base)
                        (plist-get info :niwa-claude-usd-base) 0.0)))
    (cl-loop for (_ . row) in rows for usd = (alist-get 'usd row)
             unless usd return nil
             sum usd into total finally return (+ base total))))

(defun niwa-claude-code-usage--fold (closed row)
  "Add ROW to CLOSED, keeping unknown totals unknown."
  (cl-loop for key in '(:input :cached :output :usd)
           for old = (if closed (plist-get closed key) 0)
           for new = (plist-get row key)
           append (list key (and old new (+ old new)))))

(defun niwa-claude-code-usage--meter-request (owner &optional sample row new session model)
  "Replace OWNER's request totals and update the latest SAMPLE from ROW.
NEW means the first observation of SAMPLE in the SDK usage table.
SESSION and MODEL identify the native sample eligible for a policy read."
  (niwa-claude-code-usage--with-meter owner
    (when new
      (cl-incf (plist-get meter :turn))
      (setf (plist-get meter :last-id) sample
            (plist-get meter :policy-key) nil
            (plist-get meter :threshold) nil))
    (when (and sample (equal sample (plist-get meter :last-id)))
      (when (and (stringp session) (not (string-empty-p session))
                 (stringp model) (not (string-empty-p model)))
        (let ((key (list session sample model)))
          (unless (equal key (plist-get meter :policy-key))
            ;; Replays can refine counters, never re-arm a retired policy.
            (setf (plist-get meter :policy-key) (and new key)
                  (plist-get meter :threshold) nil))))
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
                  :usd (niwa-claude-code-usage-request-cost info)
                  :cached (and (plist-get info :niwa-claude-cached-known)
                               (not (plist-get info :niwa-usage-cached-gap))
                               (plist-get tokens :cached)))))))

(defun niwa-claude-code-usage-meter-launch (owner)
  "Retire query-local policy and capacity if OWNER uses the meter.
Return non-nil to request sampling on the new or resumed query."
  (niwa-claude-code-usage--with-meter owner
    (setf (plist-get meter :policy-key) nil
          (plist-get meter :threshold) nil
          (plist-get meter :capacity) nil)
    (niwa-working-context-buffer-p (current-buffer))))

(defun niwa-claude-code-usage--threshold (params)
  "Return a resolved auto-compaction threshold from PARAMS, or nil."
  (when-let* (((eq t (alist-get 'enabled params)))
              ((eq t (alist-get 'sampled params)))
              ((not (alist-get 'ahead params t)))
              (buffers (alist-get 'buffers params))
              ((vectorp buffers)) ((= 1 (length buffers)))
              (buffer (aref buffers 0))
              (raw (alist-get 'raw params))
              (threshold (alist-get 'threshold params))
              ((cl-every (lambda (n) (and (integerp n) (< 0 n) (<= n 1000000)))
                         (list raw threshold buffer)))
              ((= raw (+ threshold buffer))))
    threshold))

(defun niwa-claude-code-usage-meter-compacted (owner)
  "Retire OWNER's pre-compaction context reading, keeping totals and turns.
The adapter's own post-compaction figure can be a 0 fallback; the next
measured sample re-arms the reading."
  (niwa-claude-code-usage--with-meter owner
    (setf (plist-get meter :context) nil
          (plist-get meter :last-id) nil
          (plist-get meter :capacity) nil
          (plist-get meter :policy-key) nil
          (plist-get meter :threshold) nil)))

(defun niwa-claude-code-usage-meter-snapshot ()
  "Return this buffer's latest measured totals without consuming delivery."
  (let* ((meter niwa-claude-code-usage--meter)
         (context (plist-get meter :context)))
    (when (natnump context)
      (append (list :turn (plist-get meter :turn) :context context
                    :window (plist-get meter :threshold)
                    :capacity (plist-get meter :capacity)
                    :started (plist-get meter :started))
              (niwa-claude-code-usage--fold
               (plist-get meter :closed) (cdr (plist-get meter :current)))))))

(defun niwa-claude-code-usage-meter-reading (owner)
  "Return OWNER's undelivered meter as (TURN . SUM), or nil.
SUM is the plist `niwa-reminders-context-meter-format' takes.  Nil without a
new measured sample since the last delivery.  Totals are omitted, never
guessed, once any request's counters were incomplete or a price was unknown."
  (niwa-claude-code-usage--with-meter owner
    (let ((turn (plist-get meter :turn)))
      (when (and (niwa-working-context-buffer-p (current-buffer))
                 (> turn (or (plist-get meter :delivered) 0))
                 (natnump (plist-get meter :context)))
        (cons turn (niwa-claude-code-usage-meter-snapshot))))))

(defun niwa-claude-code-usage-meter-delivered (owner turn)
  "Record that OWNER's meter reading for TURN reached Claude."
  (niwa-claude-code-usage--with-meter owner
    (setq meter (plist-put meter :delivered (max turn (or (plist-get meter :delivered) 0))))))

(defun niwa-claude-code-usage--add-base (target base tokens)
  "Return TARGET with each TOKENS counter added to its BASE counter."
  (cl-loop for (key value) on tokens by #'cddr
           do (setq target (plist-put target key (+ value (or (plist-get base key) 0)))))
  target)

(defun niwa-claude-code-usage--replayed-p (info key)
  "Record a new (SESSION . ID) KEY or report a replay from a prior prompt.
INFO identifies the owning transcript, which survives an adapter reconnect."
  (when-let* (((stringp (car key))) (buffer (plist-get info :buffer)) ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (unless niwa-claude-code-usage--samples
        (setq niwa-claude-code-usage--samples (make-hash-table :test #'equal)))
      (prog1 (gethash key niwa-claude-code-usage--samples)
        (puthash key t niwa-claude-code-usage--samples)))))

(defun niwa-claude-code-usage-observe (owner notification)
  "Record live top-level SDK sample usage from NOTIFICATION for OWNER.
Only nonnegative counters establish known usage.  Partial deltas retain prior
fields, and replayed or older snapshots cannot reduce a sample's counters.
Cache creation contributes to normalized input; cached reads stay separate."
  (let ((params (alist-get 'params notification)))
    (pcase (alist-get 'method notification)
      ("session/update"
       (let ((update (alist-get 'update params)))
         (pcase (alist-get 'sessionUpdate update)
           ("usage_update"
            (niwa-claude-code-usage--with-meter owner
              (let ((size (alist-get 'size update)))
                (setf (plist-get meter :capacity) (and (natnump size) (> size 0) size)))))
           ;; The adapter publishes a whole config, not the changed field.
           ;; Its model alias need not equal the model on the SDK sample.
           ("config_option_update" (niwa-claude-code-usage-meter-launch owner)))))
      ("_niwa/compactPolicy"
       (niwa-claude-code-usage--with-meter owner
         (when (equal (plist-get meter :policy-key)
                      (list (alist-get 'sessionId params) (alist-get 'id params)
                            (alist-get 'model params)))
           (setf (plist-get meter :threshold) (niwa-claude-code-usage--threshold params)))))))
  (when (equal "_claude/sdkMessage" (alist-get 'method notification))
    (let* ((params (alist-get 'params notification))
           (session (alist-get 'sessionId params))
           (message (alist-get 'message params))
           (type (alist-get 'type message))
           (event (alist-get 'event message))
           (kind (alist-get 'type event))
           (info (niwa-engine-info owner))
           (rows (plist-get info :niwa-claude-sample-usage))
           (current (plist-get info :niwa-claude-sample-id))
           sample id usage key row new entry)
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
         ((and (equal type "system") (equal "init" (alist-get 'subtype message)))
          (niwa-claude-code-usage-meter-launch owner))
         ;; Native compaction, however triggered, retires the measured context.
         ((and (equal type "system") (equal "compact_boundary" (alist-get 'subtype message)))
          (niwa-claude-code-usage-meter-compacted owner))
         ((equal type "assistant")
          (setq sample (alist-get 'message message))
          (unless (equal "<synthetic>" (alist-get 'model sample))
            (setq id (alist-get 'id sample) usage (alist-get 'usage sample)))))
        (setq key (and id (cons session id)))
        (when (and (stringp id) (not (string-empty-p id))
                   (not (member key (plist-get info :niwa-claude-finished-samples)))
                   (or (setq entry (assoc key rows))
                       (not (niwa-claude-code-usage--replayed-p info key))))
          (setq new (not entry) row (cdr entry))
          (dolist (field '(input_tokens output_tokens cache_creation_input_tokens cache_read_input_tokens))
            (when-let* ((value (alist-get field usage)) ((natnump value)))
              (setf (alist-get field row) (max value (or (alist-get field row) 0)))))
          (when-let* ((buffer (niwa-claude-code-usage--meter-buffer owner)))
            ;; Deltas omit the model.  Pin even an unknown rate for this call.
            (when-let* ((model (alist-get 'model sample)) ((stringp model))
                        ((not (assq 'rates row))))
              (setf (alist-get 'rates row)
                    (with-current-buffer buffer (niwa-meter-pricing-rates 'claude-code model))))
            (setf (alist-get 'usd row) (niwa-claude-code-usage--sample-cost row)))
          (setf (alist-get key rows nil nil #'equal) row)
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
            (setq info (plist-put info :tokens-full tokens))))
        (setf (niwa-engine-info owner)
              (plist-put (plist-put info :niwa-claude-sample-id current)
                         :niwa-claude-sample-usage rows))
        (when (or new entry)
          (niwa-claude-code-usage--meter-request owner id row new session (alist-get 'model sample)))))))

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
