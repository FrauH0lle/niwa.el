;;; niwa-working-context.el --- Editable completed tool exchanges -*- lexical-binding: t -*-

;;; Commentary:

;; A live Eval gets a disposable Org copy, never the source or provider data.
;; Each original batch owns a slot between immutable messages.  A slot may
;; become empty, assistant text, or complete originals in a different order.
;; Only the selection is recorded, using the transcript's existing audit log.
;; Each edit or refusal also leaves a `working-context-edit' audit row for the
;; view; like every audit block it is never part of provider data.

;;; Code:

(require 'cl-lib)
(require 'niwa-structs)
(require 'niwa-transcript-audit)
(require 'niwa-utilities)

;; `gptel-openai-responses'
(declare-function gptel-openai-responses-p "ext:gptel-openai-responses" (cl-x) t)

;; `gptel-request'
(declare-function gptel--parse-list "ext:gptel-request" (backend prompt-list))
(declare-function gptel-fsm-info "ext:gptel-request" (cl-x) t)
(declare-function gptel-fsm-p "ext:gptel-request" (cl-x))
(declare-function gptel-fsm-state "ext:gptel-request" (cl-x) t)
(defvar gptel-backend)
(defvar gptel-cache)

;; `niwa-agents'
(declare-function niwa-agent-configuration-context-editing-p "niwa-agents" (cl-x) t)
(declare-function niwa-agent-configuration-p "niwa-agents" (cl-x))
(declare-function niwa-agent-invocation-buffer "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-frozen-configuration "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-p "niwa-agents" (cl-x))
(declare-function niwa-agent-invocation-plan-read-only "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-runtime-fsm "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-runtime-settled-p "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-transcript-relative-path "niwa-agents" (cl-x) t)

;; `niwa-claude-code-history'
(autoload 'niwa-claude-code-history-editable-p "niwa-claude-code-history")
(autoload 'niwa-claude-code-history-groups "niwa-claude-code-history")
(autoload 'niwa-claude-code-history-selection "niwa-claude-code-history")

;; `niwa-compact-evidence'
(autoload 'niwa-compact-evidence-agent-task-heading "niwa-compact-evidence")

;; `niwa-context-delivery'
(autoload 'niwa-context-delivery-realized "niwa-context-delivery")
(autoload 'niwa-context-delivery-owner "niwa-context-delivery")
(autoload 'niwa-context-delivery-without-state "niwa-context-delivery")

;; `niwa-engine'
(declare-function niwa-engine-info "niwa-engine" (owner))
(autoload 'niwa-engine-external-p "niwa-engine")

;; `niwa-history'
(autoload 'niwa-history--message-key "niwa-history")
(declare-function niwa-history--provider "niwa-history" (backend))
(declare-function niwa-history--replay-span "niwa-history" (span text backend &optional source-only))

;; `niwa-reminders'
(autoload 'niwa-reminders-queue-turn-event "niwa-reminders")

;; `niwa-shared-conversation'
(autoload 'niwa-shared-conversation-ranges "niwa-shared-conversation")

;; `niwa-tool-registry'
(autoload 'niwa-tool-for-gptel "niwa-tool-registry")
(autoload 'niwa-tool-get "niwa-tool-registry")

(defcustom niwa-compaction 'legacy
  "Context strategy for root sessions and eligible retained agents.
A retained agent keeps the value from its launch.
Set to t before opening a session to enable the experimental context meter
and working selection with live Eval.  The meter fetches public API
rates from models.dev in the background.  Claude Code can continue an edit
in a fresh native conversation and keeps native automatic compaction.
On gptel, this replaces automatic summaries with the live Eval editor;
`legacy' uses ordinary history and `niwa-compact-auto'.  Manual compaction
and request size checks apply to both gptel strategies.  Agents without
live Eval or a supported gptel payload keep automatic summaries."
  :type '(choice (const :tag "Automatic summaries" legacy)
                 (const :tag "Model-directed (experimental)" t))
  :group 'niwa)

(defvar niwa-working-context--eval nil
  "Live Eval transaction, bound only in its owning worker.")

(defvar-local niwa-working-context--pending nil
  "Provisional (OWNER MARKER RECORD AUDIT) until the next successful response.
RECORD is nil when only a failed edit's AUDIT row is pending.")

(defun niwa-working-context--begin ()
  "Return the start of owned history, never an inherited transcript."
  (if niwa--agent-invocation (niwa-compact-evidence-agent-task-heading) (point-min)))

(defun niwa-working-context--live-eval-p (tools)
  "Return non-nil if TOOLS offer Niwa's live Eval."
  (when-let* ((tool (niwa-tool-get "eval" "niwa")))
    (cl-find tool tools :key #'niwa-tool-for-gptel)))

(defun niwa-working-context-agent-engine (backend tools)
  "Return the editor engine for a new agent with frozen BACKEND and TOOLS.
The task boundary must already exist.  Before serialization only advertise
known input/messages providers or Claude's native editor.  Dispatch still
checks the actual payload and filtered roster."
  (when (and niwa--agent-invocation (niwa-working-context-enabled-p nil t)
             (niwa-working-context--live-eval-p tools))
    (cond
     ((niwa-engine-external-p backend)
      (and (fboundp 'niwa-claude-code-backend-p) (niwa-claude-code-backend-p backend) 'claude-code))
     ((cl-some (lambda (pred) (and (fboundp pred) (funcall pred backend)))
               '(gptel-openai-p gptel-openai-responses-p gptel-anthropic-p
                 gptel-ollama-p gptel-bedrock-p))
      'gptel))))

(defun niwa-working-context-buffer-p (buffer)
  "Return non-nil if BUFFER's strategy allows context editing.
Roots read `niwa-compaction' live.  An agent keeps the setting frozen at launch
with its prompt, so a later change cannot expose it to an unguided editor."
  (if-let* ((invocation (buffer-local-value 'niwa--agent-invocation buffer)))
      (and (niwa-agent-invocation-p invocation)
           (let ((configuration (niwa-agent-invocation-frozen-configuration invocation)))
             (and (niwa-agent-configuration-p configuration)
                  (niwa-agent-configuration-context-editing-p configuration))))
    (eq (buffer-local-value 'niwa-compaction buffer) t)))

(defun niwa-working-context-enabled-p (&optional info native)
  "Return non-nil for an eligible transcript without isolated shared turns.
With INFO, also require Niwa's live Eval in the filtered gptel roster.
NATIVE allows Claude to check the same transcript boundary independently."
  (and (niwa-working-context-buffer-p (current-buffer)) (bound-and-true-p niwa--session)
       (or (not niwa--agent-invocation)
           (and (niwa-agent-invocation-p niwa--agent-invocation)
                (eq (current-buffer) (niwa-agent-invocation-buffer niwa--agent-invocation))
                (niwa-agent-invocation-transcript-relative-path niwa--agent-invocation)
                (not (niwa-agent-invocation-plan-read-only niwa--agent-invocation))
                (not (niwa-session-plan-mode niwa--session))
                (or native (not (niwa-engine-external-p gptel-backend)))
                (or (not info)
                    (and (eq niwa--agent-invocation (plist-get info :niwa-agent-invocation))
                         (niwa-working-context-editable-payload-p (plist-get info :data))))
                (niwa-working-context--begin)))
       (or (not info)
           (niwa-working-context--live-eval-p (plist-get info :tools)))
       (not (niwa-shared-conversation-ranges))))

(defun niwa-working-context--key (record)
  "Identify one completed RECORD without storing its provider payload."
  (cons (plist-get record :id) (plist-get record :source-hash)))

(defun niwa-working-context-batch-span (key)
  "Find the completed batch identified by KEY in this segment."
  (cl-find key (niwa-transcript-audit-buffer-spans 'provider-tool-batch (niwa-working-context--begin))
           :key (lambda (span) (niwa-working-context--key (plist-get span :record)))
           :test #'equal))

(defun niwa-working-context-record (&optional groups)
  "Return the current segment's selection, if still applicable to GROUPS."
  (when (niwa-working-context-enabled-p)
    (let* ((pending niwa-working-context--pending)
           (record (or (and (eq (car pending) (or niwa--agent-invocation niwa--current-request))
                            (nth 2 pending))
                       (plist-get (car (last (niwa-transcript-audit-buffer-spans
                                              'working-context (niwa-working-context--begin)))) :record))))
      ;; An edited batch can precede the first selectable one.  Rotation
      ;; can copy the receipt without copying even that first batch.
      (when (and record
                 (if groups (niwa-working-context-applies-p groups record (current-buffer))
                   (niwa-working-context-batch-span (car (plist-get record :keys)))))
        record))))

(defun niwa-working-context--groups (text)
  "Collect complete source groups in TEXT as (RECORD START END)."
  (cl-loop for span in (niwa-transcript-audit-spans text 'provider-tool-batch)
           for range = (niwa-history--replay-span span text gptel-backend t)
           when range collect (cons (plist-get span :record) (seq-take range 2))))

(defun niwa-working-context--matches-p (groups record)
  "Return non-nil if GROUPS still begin with RECORD's complete source."
  (let ((keys (plist-get record :keys)))
    (equal keys (mapcar (lambda (g) (niwa-working-context--key (car g)))
                        (seq-take groups (length keys))))))

(defvar-local niwa-working-context--stale nil
  "First batch keys of segments whose stale selection was reported.")

(defun niwa-working-context-applies-p (groups record owner)
  "Return non-nil if RECORD still selects from GROUPS.
Report a stale RECORD once per OWNER buffer and segment.  A missing first
batch is expected: topic selection or rotation excluded the segment start."
  (or (niwa-working-context--matches-p groups record)
      (let ((first (car (plist-get record :keys))))
        (when (and (member first (mapcar (lambda (g) (niwa-working-context--key (car g)))
                                         groups))
                   (not (member first (buffer-local-value 'niwa-working-context--stale owner))))
          (with-current-buffer owner (push first niwa-working-context--stale))
          (niwa-diagnostic-message
           (niwa-diagnostic-scope owner)
           "Saved working context no longer matches its transcript; using full history"))
        nil)))

(defun niwa-working-context--slots (groups record)
  "Validate RECORD against GROUPS and extend it with newly completed batches."
  (let* ((keys (plist-get record :keys)) (slots (plist-get record :slots))
         (count (length keys)) seen)
    (unless (and (= count (length slots)) (niwa-working-context--matches-p groups record))
      (error "Working context source changed"))
    (dolist (slot slots)
      (dolist (item slot)
        (unless (or (stringp item)
                    (and (natnump item) (< item count) (not (memq item seen))
                         (push item seen)))
          (error "Invalid working context selection"))))
    (append slots (cl-loop for i from count below (length groups) collect (list i)))))

(defun niwa-working-context--visible (text group)
  "Return editable Org for GROUP in TEXT, without metadata or properties."
  (let ((at (cadr group)) (end (caddr group)) parts)
    (while (< at end)
      (let ((next (next-single-property-change at 'gptel text end)))
        (unless (memq (get-text-property at 'gptel text) '(niwa-hook-audit niwa-render-data))
          (push (substring-no-properties text at next) parts))
        (setq at next)))
    (string-trim-left (apply #'concat (nreverse parts)))))

(defun niwa-context-buffer (&optional originals)
  "Return this live Eval's working Org buffer.
With ORIGINALS, return a separate read-only copy of all completed batches
for recovering passages.  Both copies expire when this Eval finishes."
  (let* ((tx niwa-working-context--eval) (key (if originals :originals :buffer))
         (info (plist-get tx :info)))
    (unless info (error "Working context requires enabled live Eval"))
    (or (plist-get tx key)
        (with-current-buffer (plist-get info :buffer)
          (unless (plist-get tx :groups)
            (let* ((native (plist-get tx :native))
                   (limit (if native (or (plist-get info :niwa-native-edit-limit) (plist-get info :position))
                            (plist-get info :niwa-history-start)))
                   (text (buffer-substring (niwa-working-context--begin) limit))
                   (groups (if native (niwa-claude-code-history-groups nil limit)
                             (niwa-working-context--groups text)))
                   (record (if native (niwa-claude-code-history-selection groups)
                             (niwa-working-context-record groups))))
              (unless groups (error "No completed tool exchanges yet"))
              (plist-put tx :groups groups)
              (plist-put tx :visible (vconcat (mapcar (lambda (g) (niwa-working-context--visible text g)) groups)))
              (plist-put tx :slots (niwa-working-context--slots groups record))))
          (let ((buffer (generate-new-buffer " *niwa working context*")))
            (plist-put tx key buffer)
            (with-current-buffer buffer
              (niwa--transcript-org-mode)
              (dolist (item (if originals (number-sequence 0 (1- (length (plist-get tx :groups))))
                              (apply #'append (plist-get tx :slots))))
                (insert (if (stringp item) item
                          (propertize (aref (plist-get tx :visible) item) 'niwa-source item))))
              (goto-char (point-min))
              (setq buffer-read-only originals)
              (set-buffer-modified-p nil))
            buffer)))))

(defun niwa-working-context--selection (tx)
  "Read TX's edited copy, treating even forged text properties as hints."
  (let ((visible (plist-get tx :visible)) (at (point-min)) pieces seen)
    (while (< at (point-max))
      (let* ((end (next-single-property-change at 'niwa-source nil (point-max)))
             (index (get-text-property at 'niwa-source))
             (text (buffer-substring-no-properties at end)))
        (cond ((and (natnump index) (< index (length visible)) (not (memq index seen))
                    (equal text (aref visible index)))
               (push index seen) (push index pieces))
              ((stringp (car pieces)) (setcar pieces (concat (car pieces) text)))
              (t (push text pieces)))
        (setq at end)))
    ;; Keep surviving exchanges in place when possible.  Never move or
    ;; overwrite the intervening user messages and harness observations.
    (let* ((old (plist-get tx :slots)) (new (make-vector (length old) nil))
           (slot (cl-position-if #'identity old)))
      (unless slot (error "No completed exchange to anchor edits"))
      (dolist (piece (nreverse pieces))
        (if (integerp piece)
            (setq slot (max slot (or (cl-position-if (lambda (s) (memq piece s)) old) slot)))
          (setq piece (string-trim piece)))
        (unless (equal piece "") (push piece (aref new slot))))
      (mapcar #'nreverse new))))

(defun niwa-working-context--owner (info)
  "Return INFO's current turn owner, or nil after replacement or release."
  (if-let* ((invocation (plist-get info :niwa-agent-invocation)))
      (and (eq invocation niwa--agent-invocation)
           (not (niwa-agent-invocation-runtime-settled-p invocation))
           (when-let* ((fsm (niwa-agent-invocation-runtime-fsm invocation)))
             (and (eq info (gptel-fsm-info fsm)) invocation)))
    (and (not niwa--agent-invocation)
         (eq niwa--current-request (plist-get info :niwa-request)) niwa--current-request)))

(defun niwa-working-context-evaluate (engine request invocation evaluate)
  "Run EVALUATE for ENGINE, REQUEST and INVOCATION in a fresh edit scope."
  (let* ((info (and (or invocation request) (gptel-fsm-p engine)
                    (niwa-working-context-enabled-p (and invocation (gptel-fsm-info engine)))
                    (gptel-fsm-info engine)))
         (niwa-working-context--eval
          (if (and request (eq request niwa--current-request)
                   (eq engine (or invocation request))
                   (niwa-claude-code-history-editable-p engine))
              (let ((context (niwa-engine-info engine)))
                (list :info context :native engine :start (plist-get context :niwa-claude-history)))
            (and info (not (plist-get info :niwa-shared-item))
               (eq invocation (plist-get info :niwa-agent-invocation))
               (eq (current-buffer) (plist-get info :buffer))
               (eq (or invocation request) (niwa-working-context--owner info))
               (markerp (plist-get info :niwa-history-start))
               (eq (marker-buffer (plist-get info :niwa-history-start)) (current-buffer))
               (list :info info :start (plist-get info :niwa-history-start)))))
         (tx niwa-working-context--eval))
    (unwind-protect
        (let ((result (funcall evaluate)))
          (when-let* ((buffer (plist-get tx :buffer)) ((buffer-live-p buffer))
                      ((buffer-modified-p buffer))
                      ((eq (plist-get result :status) 'success)))
            (with-current-buffer buffer
              (save-restriction
                (widen)
                (let ((slots (niwa-working-context--selection tx)))
                  (unless (equal slots (plist-get tx :slots))
                    (plist-put tx :new slots)
                    (plist-put result :niwa-edit tx))))))
          result)
      (dolist (key '(:buffer :originals))
        (when-let* ((buffer (plist-get tx key)) ((buffer-live-p buffer)))
          (kill-buffer buffer))))))

(defun niwa-working-context-stage (result)
  "Stage a successful live Eval RESULT on the main thread, before delivery."
  (when-let* ((tx (plist-get result :niwa-edit)) (info (plist-get tx :info)))
    (cl-remf result :niwa-edit)
    (condition-case err
        (let* ((native (plist-get tx :native))
               (key (if native :niwa-native-edit :niwa-edit)))
          (unless (and (buffer-live-p (plist-get info :buffer))
                       (eq (plist-get tx :start) (plist-get info (if native :niwa-claude-history :niwa-history-start)))
                       (not (plist-get info key)))
            (error "Working context changed; retry the edit"))
          (with-current-buffer (plist-get info :buffer)
            (unless (if native (and (eq info (niwa-engine-info native))
                                    (niwa-claude-code-history-editable-p native))
                      (niwa-working-context--owner info))
              (error "Working context request expired"))
            (unless native (niwa-working-context--splice tx info)))
          (plist-put tx :audit (niwa-working-context--audit tx))
          (plist-put tx :native nil)
          (plist-put tx :info nil)
          (plist-put tx :visible nil)
          (plist-put info key tx))
      (error (plist-put result :status 'error)
             (plist-put result :result (error-message-string err)))))
  result)

(defun niwa-working-context--audit (tx)
  "Return the row describing TX's accepted edit, measured from its :visible text.
Counts and sizes compare the selection before this edit, not the full history."
  (let* ((visible (plist-get tx :visible))
         (old (apply #'append (plist-get tx :slots)))
         (items (apply #'append (plist-get tx :new)))
         (kept (cl-remove-if-not #'integerp items))
         (size (lambda (items)
                 (/ (apply #'+ (mapcar (lambda (i) (length (if (integerp i) (aref visible i) i))) items)) 4))))
    (list :type 'working-context-edit :status 'applied
          :engine (if (plist-get tx :native) 'claude-code 'gptel)
          :kept (length kept)
          :removed (cl-count-if (lambda (i) (and (integerp i) (not (memq i kept)))) old)
          :notes (cl-count-if (lambda (i) (and (stringp i) (not (member i old)))) items)
          :before-tokens (funcall size old)
          :after-tokens (funcall size items))))

(defun niwa-working-context-failed-audit (reason &optional native)
  "Return the row saying an edit on the NATIVE or gptel engine failed for REASON."
  (list :type 'working-context-edit :status 'failed
        :engine (if native 'claude-code 'gptel) :reason reason))

(defun niwa-working-context-insert-audit (record)
  "Append audit RECORD to the current transcript."
  (save-excursion
    (goto-char (point-max))
    (let ((inhibit-read-only t))
      (insert (niwa--format-hook-audit-record record)))))

(defun niwa-working-context-note-messages (backend note)
  "Serialize NOTE as intermediate assistant text on BACKEND."
  (let* ((gptel-cache nil)
         (messages (gptel--parse-list backend (list (cons 'response note)))))
    ;; In isolation gptel would mark this as the turn's final answer.
    (when (and (fboundp 'gptel-openai-responses-p) (gptel-openai-responses-p backend))
      (setf (plist-get (car messages) :phase) "commentary"))
    messages))

(defun niwa-working-context--messages (slot groups backend)
  "Serialize SLOT from GROUPS on BACKEND without parsing notes as Org."
  (cl-loop for item in slot append
           (if (integerp item)
               (append (plist-get (car (nth item groups)) :messages) nil)
             (niwa-working-context-note-messages backend item))))

(defun niwa-working-context-editable-payload-p (data)
  "Return non-nil for DATA with a supported conversation array."
  (let ((key (niwa-history--message-key data)))
    (and (memq key '(:input :messages)) (vectorp (plist-get data key)))))

(defun niwa-working-context--splice (tx info)
  "Return INFO's message vector with TX applied only to matched prefix runs."
  (let* ((data (plist-get info :data)) (key (niwa-history--message-key data))
         (messages (plist-get data key)) (limit (plist-get info :niwa-history-count))
         (backend (plist-get info :backend)) (groups (plist-get tx :groups))
         (prefix (and niwa--agent-invocation (plist-get info :niwa-agent-history-prefix)))
         (at (length prefix)) parts)
    (unless (and (niwa-working-context-editable-payload-p data) (<= limit (length messages))
                 (or (not niwa--agent-invocation)
                     (and (vectorp prefix) (<= at limit)
                          (equal prefix (seq-subseq messages 0 at))))
                 (cl-every (lambda (group)
                             (let ((record (car group)))
                               (and (equal (plist-get record :backend) (niwa-history--provider backend))
                                    (eq (plist-get record :model) (plist-get info :model))
                                    (equal (plist-get record :cache) gptel-cache))))
                           groups))
      (error "Unsupported working context payload"))
    ;; Remove updates at their proven slots before tool edits can move them.
    ;; The leading prefix stays in place for final admission and attachment rebasing.
    (let* ((base (niwa-context-delivery-realized info))
           (prior (niwa-context-delivery-without-state (seq-take messages limit) (cdr base))))
      (setq messages (vconcat prior (seq-drop messages limit)) limit (length prior)))
    (when prefix (push prefix parts))
    (cl-loop for old in (plist-get tx :slots) for new in (plist-get tx :new)
             for before = (niwa-working-context--messages old groups backend)
             for size = (length before)
             when old do
             (let ((start (cl-loop for i from at to (- limit size)
                                   when (and (equal (aref messages i) (car before))
                                             (equal (seq-subseq messages i (+ i size)) (vconcat before)))
                                   return i)))
               (unless start (error "Working context no longer matches request"))
               (push (seq-subseq messages at start) parts)
               (push (niwa-working-context--messages new groups backend) parts)
               (setq at (+ start size))))
    (push (seq-subseq messages at) parts)
    (cons key (apply #'vconcat (nreverse parts)))))

(defun niwa-working-context-adopt (info end)
  "Apply INFO's staged edit at END after recording the current tool batch."
  (when-let* ((tx (plist-get info :niwa-edit)))
    (plist-put info :niwa-edit nil)
    (condition-case err
        (let* ((groups (plist-get tx :groups))
               (keys (mapcar (lambda (g) (niwa-working-context--key (car g))) groups))
               (start (plist-get info :niwa-history-start))
               (text (buffer-substring (niwa-working-context--begin) start))
               (replacement (niwa-working-context--splice tx info)))
          (unless (and (niwa-working-context-enabled-p (and niwa--agent-invocation info))
                       (eq start (plist-get tx :start)) (niwa-working-context--owner info)
                       (equal groups (niwa-working-context--groups text))
                       (equal (plist-get tx :slots)
                              (niwa-working-context--slots groups (niwa-working-context-record groups))))
            (error "Stale working context edit"))
          (setq niwa-working-context--pending
                (list (or niwa--agent-invocation niwa--current-request) (copy-marker end nil)
                      (list :type 'working-context :keys keys :slots (plist-get tx :new))
                      (plist-get tx :audit)))
          (plist-put (plist-get info :data) (car replacement) (cdr replacement))
          (plist-put info :niwa-refresh-context 'spliced))
      (error
       (when (niwa-working-context--owner info)
         (niwa-reminders-queue-turn-event
          (current-buffer) 'working-context "The working context edit did not apply. Context is unchanged.")
         ;; Without a selection, settlement records only the refusal row.
         (setq niwa-working-context--pending
               (list (or niwa--agent-invocation niwa--current-request) (copy-marker end nil) nil
                     (niwa-working-context-failed-audit (error-message-string err)))))
       (niwa-diagnostic-message (niwa-diagnostic-scope (current-buffer))
                                "Working context unchanged: %s" (error-message-string err))))))

(defun niwa-working-context--result-ids (items)
  "Return tool result IDs proven by the retained provider ITEMS."
  (cl-loop for m across items
           when (equal (plist-get m :type) "function_call_output")
           collect (plist-get m :call_id)
           when (equal (plist-get m :role) "tool")
           collect (plist-get m :tool_call_id)
           when (and (equal (plist-get m :role) "user") (vectorp (plist-get m :content)))
           append (cl-loop for block across (plist-get m :content)
                           when (equal (plist-get block :type) "tool_result")
                           collect (plist-get block :tool_use_id)
                           when (plist-get block :toolResult)
                           collect (plist-get (plist-get block :toolResult) :toolUseId))))

(defun niwa-working-context-settle (fsm info &optional terminal)
  "Persist an accepted FSM selection, or drop it on terminal failure in INFO.
An agent callback can settle with TERMINAL status before gptel enters DONE."
  (when-let* ((pending niwa-working-context--pending)
              ((eq (car pending) (or (plist-get info :niwa-agent-invocation)
                                     (plist-get info :niwa-request))))
              ((gptel-fsm-p fsm)))
    (let ((marker (cadr pending)) (selection (nth 2 pending)) (record (niwa-working-context-record)))
      (setq niwa-working-context--pending nil)
      (when (and (if terminal (eq terminal 'completed) (memq (gptel-fsm-state fsm) '(TPRE DONE)))
                 ;; A tool-limit stop can reach DONE without another dispatch.
                 (or (not niwa--agent-invocation) (plist-get info :niwa-history-start))
                 (or (not selection) (eq record selection))
                 (eq (car pending) (niwa-working-context--owner info))
                 (eq (marker-buffer marker) (current-buffer)) (> marker (point-min)))
        (save-excursion
          (goto-char marker)
          (let ((inhibit-read-only t))
            (when selection (insert-before-markers (niwa--format-hook-audit-record selection)))
            (insert-before-markers (niwa--format-hook-audit-record (nth 3 pending)))))
        (unless (or niwa--agent-invocation (not selection))
          (let* ((data (plist-get info :data))
                 (items (plist-get data (niwa-history--message-key data)))
                 (retained (niwa-working-context--result-ids items)))
            (maphash (lambda (_path entry)
                       (unless (and-let* ((id (niwa-file-interaction-read-call-id entry)))
                                 (member id retained))
                         (setf (niwa-file-interaction-read-offset entry) 'compacted)))
                     (niwa-session-touched-files niwa--session))))
        (when selection (message "niwa: model edited its working context"))))))

(defun niwa-working-context-project (record groups text)
  "Project RECORD over GROUPS in TEXT, never copying properties from Eval."
  (let ((at 0) parts)
    ;; Topic selection or a source edit can exclude even the first batch.
    (cl-loop for group in groups
             for slot in (and (niwa-working-context--matches-p groups record)
                              (niwa-working-context--slots groups record)) do
             (push (substring text at (cadr group)) parts)
             (dolist (item slot)
               (push (if (integerp item)
                         (let ((source (nth item groups)))
                           (substring text (cadr source) (caddr source)))
                       (propertize (concat "\n" (substring-no-properties item) "\n")
                                   'gptel 'response 'niwa-history-fragment 'working-note)) parts))
             (setq at (caddr group)))
    (push (substring text at) parts)
    (apply #'concat (nreverse parts))))

(provide 'niwa-working-context)
;;; niwa-working-context.el ends here
