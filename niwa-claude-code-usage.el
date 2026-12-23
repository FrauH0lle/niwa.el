;;; niwa-claude-code-usage.el --- Native sample usage -*- lexical-binding: t -*-

;;; Commentary:
;; SDK message usage is cumulative within one sample, not across a turn.
;; Keep message identities so streamed and consolidated duplicates do not add
;; cost twice.  The adapter's final prompt total remains terminal authority.
;;
;; The session meter reuses the latest sample's input counters.  ACP reports
;; capacity, not when Claude will compact.  Keep the latest SDK policy by
;; model across queries and samples.  Price each sample at its own
;; reported model's rates, never at the configured alias.

;;; Code:

(require 'niwa-claude-code-backend)
(require 'niwa-engine)
(require 'niwa-meter-pricing)

;; `niwa-agents'
(declare-function niwa-agent-configuration-request-locals "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-frozen-configuration "niwa-agents" (cl-x) t)

;; `niwa-working-context'
(autoload 'niwa--warn-once "niwa-utilities")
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

(defun niwa-claude-code-usage-input (info &optional first)
  "Return INFO's latest matched SDK input, or its FIRST on a replacement.
Each SDK message accounts for one request.  Never use the turn total."
  (let* ((id (plist-get (plist-get info :niwa-claude-history) :id))
         (rows (plist-get info :niwa-claude-sample-usage))
         (row (cdr (and id (cl-find id rows :key #'caar :test #'equal :from-end first)))))
    (when-let* ((input (alist-get 'input_tokens row))
                (read (alist-get 'cache_read_input_tokens row))
                (write (alist-get 'cache_creation_input_tokens row)))
      (+ input read write))))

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

(defvar niwa-claude-code-usage--windows (make-hash-table :test #'equal)
  "Newest (VALIDATION-TIME-NS . WINDOW) per SDK model and selector in this Emacs.
A nil value records a cold lookup without a usable reading.")

(defun niwa-claude-code-usage--window-file (model)
  "Return the cold-start file for MODEL's validated compaction threshold."
  (file-name-concat niwa-user-dir "meter-windows" (concat (secure-hash 'sha256 model) ".eld")))

(defun niwa-claude-code-usage--read-window (file)
  "Read one (VALIDATION-TIME-NS . WINDOW) from FILE, rejecting trailing data."
  (when-let* ((attrs (file-attributes file))
              (modes (file-attribute-modes attrs))
              ((string-prefix-p "-" modes)))
    (with-temp-buffer
      ;; One byte beyond the longest valid record rejects a valid prefix.
      (insert-file-contents-literally file nil 0 31)
      (save-match-data
        (when (looking-at (rx string-start "(" (group (any "1-9") (** 0 18 digit))
                              " . " (group (any "1-9") (** 0 5 digit)) ")" string-end))
          (cons (string-to-number (match-string 1)) (string-to-number (match-string 2))))))))

(defun niwa-claude-code-usage--window (model &optional validated)
  "Return MODEL's shared window, recording VALIDATED when supplied.
The file seeds this Emacs once.  Failed writes never roll back a validation."
  (when model
    (let* ((latest (gethash model niwa-claude-code-usage--windows 'cold))
           (file (and (or validated (eq latest 'cold)) (niwa-claude-code-usage--window-file model))))
      (when (eq latest 'cold)
        (setq latest (condition-case nil (niwa-claude-code-usage--read-window file) (file-error nil)))
        (puthash model latest niwa-claude-code-usage--windows))
      (when validated
        (let ((time (car (time-convert nil 1000000000))))
          (when (> time (or (car latest) 0))
            (setq latest (cons time validated))
            (puthash model latest niwa-claude-code-usage--windows))
          (condition-case nil (niwa--write-private-data-file file latest) (file-error nil))))
      (or (cdr latest)
          (when-let* ((size (niwa-claude-code--context-window model)))
            (- (round (* size 1000)) 33000))))))

(defun niwa-claude-code-usage--selected-model (owner &optional query-model)
  "Resolve QUERY-MODEL or OWNER's acknowledged or requested model."
  (let* ((info (niwa-engine-info owner))
         (acknowledged
          (if (niwa-request-p owner) (plist-get info :niwa-acknowledged-model)
            (when-let* ((frozen (niwa-agent-invocation-frozen-configuration owner)))
              (alist-get 'gptel-model (niwa-agent-configuration-request-locals frozen))))))
    (when-let* ((model (or query-model acknowledged (plist-get info :model)))
                (name (gptel--model-name model)))
      (or (niwa-claude-code--model-override name) name))))

(defun niwa-claude-code-usage--meter-request (owner &optional sample row new session model)
  "Replace OWNER's request totals and update the latest SAMPLE from ROW.
NEW means the first observation of SAMPLE in the SDK usage table.
SESSION and MODEL identify the native sample eligible for a policy read."
  (niwa-claude-code-usage--with-meter owner
    (when new
      (cl-incf (plist-get meter :turn))
      (when (niwa-working-context-buffer-p (current-buffer))
        (let ((unread (1+ (or (plist-get meter :unread) 0))))
          (setf (plist-get meter :unread) unread)
          ;; The first sample of a query is never read and one read can time out.
          (when (= unread 5)
            (niwa--warn-once
             'global 'claude-compact-policy
             "Claude no longer reports its compaction limit, so the context meter shows an estimate.  A Claude Code or adapter update probably changed the interface used by scripts/niwa-claude-policy.mjs"))))
      (setf (plist-get meter :last-id) (cons session sample)
            (plist-get meter :model) nil
            (plist-get meter :selected) (niwa-claude-code-usage--selected-model owner (plist-get meter :query-model))
            (plist-get meter :policy-key) (and (stringp session) (not (string-empty-p session))
                                               (cons session sample))))
    (when (and sample (equal (cons session sample) (plist-get meter :last-id)))
      ;; A streamed sample can acquire its model later, but never rearm a retired read.
      (when (and (not (plist-get meter :model)) (stringp model) (not (string-blank-p model)))
        (setf (plist-get meter :model) model))
      (setf (plist-get meter :context)
            (cl-loop for key in '(input_tokens cache_creation_input_tokens cache_read_input_tokens)
                     for n = (alist-get key row)
                     unless (natnump n) return nil
                     sum n)
            (plist-get meter :context-cached)
            (and (plist-get meter :context) (alist-get 'cache_read_input_tokens row))))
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

(defun niwa-claude-code-usage-meter-launch (owner &optional config)
  "Retire pending policy reads and capacity if OWNER uses the meter.
An in-query CONFIG update selects the model for subsequent samples only.
Return non-nil to request sampling on the new or resumed query."
  (niwa-claude-code-usage--with-meter owner
    (if config
        (when-let* ((model (alist-get 'currentValue (niwa-claude-code--option config "model")))
                    ((stringp model)) ((not (string-blank-p model))))
          (setf (plist-get meter :query-model) model))
      (setf (plist-get meter :query-model) nil
            (plist-get meter :unread) 0))
    (setf (plist-get meter :policy-key) nil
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
          (plist-get meter :context-cached) nil
          (plist-get meter :last-id) nil
          (plist-get meter :capacity) nil
          (plist-get meter :policy-key) nil)))

(defun niwa-claude-code-usage-meter-snapshot (&optional incoming)
  "Return measured totals without consuming delivery, for INCOMING if switched.
An unchanged configured alias still uses the exact SDK model of the sample."
  (let* ((meter niwa-claude-code-usage--meter)
         (context (plist-get meter :context))
         (selected (plist-get meter :selected))
         (model (if (and incoming (not (equal incoming selected))) incoming
                  (when-let* ((id (plist-get meter :model)))
                    (niwa-claude-code--with-selector id selected)))))
    (when (natnump context)
      (append (list :turn (plist-get meter :turn) :context context
                    :context-cached (plist-get meter :context-cached)
                    :window (niwa-claude-code-usage--window model)
                    :capacity (plist-get meter :capacity)
                    :started (plist-get meter :started))
              (niwa-claude-code-usage--fold
               (plist-get meter :closed) (cdr (plist-get meter :current)))))))

(defun niwa-claude-code-usage-meter-reading (owner &optional turn-start)
  "Return OWNER's undelivered meter as (TURN . SUM), or nil.
At TURN-START measure against the incoming model after a switch.
SUM is the plist `niwa-reminders-context-meter-format' takes.  Nil without a
new measured sample since the last delivery.  Totals are omitted, never
guessed, once any request's counters were incomplete or a price was unknown."
  (niwa-claude-code-usage--with-meter owner
    (let ((turn (plist-get meter :turn)))
      (when (and (niwa-working-context-buffer-p (current-buffer))
                 (> turn (or (plist-get meter :delivered) 0))
                 (natnump (plist-get meter :context)))
        (cons turn (niwa-claude-code-usage-meter-snapshot
                    (and turn-start (niwa-claude-code-usage--selected-model owner))))))))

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
           ("config_option_update" (niwa-claude-code-usage-meter-launch owner update)))))
      ("_niwa/compactPolicy"
       (niwa-claude-code-usage--with-meter owner
         (when (or (not (eq t (alist-get 'enabled params)))
                   (niwa-claude-code-usage--threshold params))
           (setf (plist-get meter :unread) 0))
         (when-let* ((model (plist-get meter :model))
                     ((equal model (alist-get 'model params)))
                     ((equal (plist-get meter :policy-key)
                             (cons (alist-get 'sessionId params) (alist-get 'id params))))
                     (threshold (niwa-claude-code-usage--threshold params)))
           (niwa-claude-code-usage--window
            (niwa-claude-code--with-selector model (plist-get meter :selected)) threshold))))))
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
