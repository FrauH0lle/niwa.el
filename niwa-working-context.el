;;; niwa-working-context.el --- Editable conversation selection -*- lexical-binding: t -*-

;;; Commentary:

;; A live Eval gets a disposable Org copy, never the source or provider data.
;; Unchanged parts keep their roles.  Other text becomes assistant notes.
;; Only the selection is recorded, using the transcript's existing audit log.
;; Each edit or refusal also leaves a `working-context-edit' audit row for the
;; view; like every audit block it is never part of provider data.

;;; Code:

(require 'cl-lib)
(require 'niwa-structs)
(require 'niwa-selection)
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
(autoload 'niwa-claude-code-history-note-selection "niwa-claude-code-history")
(autoload 'niwa-claude-code-history-editable-p "niwa-claude-code-history")

(autoload 'niwa-compact-estimation-request-size "niwa-compact-estimation")
(autoload 'niwa-compact-estimation-size-append "niwa-compact-estimation")
(autoload 'niwa-compact-estimation-size-tokens "niwa-compact-estimation")
(autoload 'niwa-compact-estimation-token-usage-input "niwa-compact-estimation")

;; `niwa-context-delivery'
(autoload 'niwa-context-delivery-replay "niwa-context-delivery")

;; `niwa-gptel-retry'
(autoload 'niwa-gptel-retry-attempt-tokens "niwa-gptel-retry")

;; `niwa-compact-evidence'
(autoload 'niwa-compact-evidence-agent-task-heading "niwa-compact-evidence")

;; `niwa-context-delivery'
(autoload 'niwa-context-delivery-realized "niwa-context-delivery")
(autoload 'niwa-context-delivery-owner "niwa-context-delivery")
(autoload 'niwa-history-serialize "niwa-history")

;; `niwa-engine'
(declare-function niwa-engine-info "niwa-engine" (owner))
(autoload 'niwa-engine-external-p "niwa-engine")

;; `niwa-history'
(autoload 'niwa-history--message-key "niwa-history")
(declare-function niwa-history--provider "niwa-history" (backend))
(declare-function niwa-history--replay-span "niwa-history" (span text backend &optional source-only))

(autoload 'niwa-transcript-normalize-properties "niwa-transcript")

;; `niwa-reminders'
(autoload 'niwa-reminders-queue-turn-event "niwa-reminders")

;; `niwa-shared-conversation'
(autoload 'niwa-shared-conversation-ranges "niwa-shared-conversation")

;; `niwa-tool-registry'
(autoload 'niwa-tool-for-gptel "niwa-tool-registry")
(autoload 'niwa-tool-get "niwa-tool-registry")

(defcustom niwa-compaction t
  "Context strategy for root sessions and eligible retained agents.
A retained agent keeps the value from its launch.
The default t enables the context meter and working selection with live
Eval.  The meter fetches public API rates and context windows from
models.dev in the background.  Claude Code can continue an edit in a fresh
native conversation and keeps native automatic compaction.
On gptel, this replaces automatic summaries with the live Eval editor;
`legacy' uses ordinary history and `niwa-compact-auto'.  Manual compaction
and request size checks apply to both gptel strategies.  Agents without
live Eval or a supported gptel payload keep automatic summaries."
  :type '(choice (const :tag "Model-directed" t)
                 (const :tag "Automatic summaries" legacy))
  :group 'niwa)

(defvar niwa-working-context--eval nil
  "Live Eval transaction, bound only in its owning worker.")

(cl-defstruct (niwa-working-context-edit (:constructor niwa-working-context-edit-create)
                                         (:copier nil))
  "An OWNER's edit at MARKER, provisional until the next successful response.
SELECTION is nil when only a failed edit's ROW is pending.  Until MEASURED,
PRIOR holds the original messages, COUNT the number of messages after
splicing, before late deliveries, and SIZE the original request size."
  owner marker selection row prior count size measured)

(defvar-local niwa-working-context--pending nil
  "The `niwa-working-context-edit' awaiting this buffer's next response.")

(defun niwa-working-context--begin ()
  "Return the start of owned history, never an inherited transcript.
A child whose task heading is sealed holds only owned history."
  (if niwa--agent-invocation
      (or (niwa-compact-evidence-agent-task-heading)
          (and (niwa-transcript-audit-facts 'task) (point-min)))
    (point-min)))

(defun niwa-working-context--live-eval-p (tools)
  "Return non-nil if TOOLS offer Niwa's live Eval."
  (when-let* ((tool (niwa-tool-get "eval" "niwa")))
    (cl-find tool tools :key #'niwa-tool-for-gptel)))

(defun niwa-working-context-engine (backend tools)
  "Return the editor engine for this transcript with BACKEND and TOOLS.
An agent task boundary must already exist.  Before serialization only advertise
known input/messages providers or Claude's native editor.  Dispatch still
checks the actual payload and filtered roster."
  (when (and (niwa-working-context-enabled-p nil t)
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
       (not (niwa-session-plan-mode niwa--session))
       (or (not niwa--agent-invocation)
           (and (niwa-agent-invocation-p niwa--agent-invocation)
                (eq (current-buffer) (niwa-agent-invocation-buffer niwa--agent-invocation))
                (niwa-agent-invocation-transcript-relative-path niwa--agent-invocation)
                (not (niwa-agent-invocation-plan-read-only niwa--agent-invocation))
                (or native (not (niwa-engine-external-p gptel-backend)))
                (or (not info)
                    (eq niwa--agent-invocation (plist-get info :niwa-agent-invocation)))
                (niwa-working-context--begin)))
       (or (not info)
           (and (niwa-working-context-editable-payload-p (plist-get info :data))
                (niwa-working-context--live-eval-p (plist-get info :tools))))
       (not (or (niwa-transcript-audit-facts 'shared) (niwa-shared-conversation-ranges)))))

(defun niwa-working-context-resolve (&optional groups limit)
  "Resolve the owned selection once for this operation.
At an edit boundary LIMIT include the whole dialogue proof, even for
an initial edit.  GROUPS can supply already collected tool batches.
A sealed prefix supplies the receipt and projection need it holds."
  (let* ((begin (niwa-working-context--begin))
         (pending niwa-working-context--pending)
         (end (or limit (point-max)))
         (owned (niwa-transcript-audit-facts 'receipt))
         (project (niwa-transcript-audit-facts 'project))
         dispatches)
    (dolist (span (niwa-transcript-audit-buffer-spans nil (point-min) end #'niwa-selection-fail))
      (let ((record (plist-get span :record)))
        (pcase (plist-get record :type)
          ('working-context
           (unless (and begin (>= (plist-get span :start) begin)) (niwa-selection-fail))
           (setq owned record))
          ('transformed-dispatch
           (let ((at (niwa-transcript--audit-block-start (current-buffer) (plist-get span :start))))
             (push (cons (- at (plist-get record :length)) (plist-get span :end)) dispatches))
           (setq project t))
          ('inherited-note (setq project t)))))
    (when (and pending (niwa-working-context-edit-selection pending)
               (eq (niwa-working-context-edit-owner pending) (or niwa--agent-invocation niwa--current-request)))
      (setq owned (niwa-working-context-edit-selection pending)))
    (let ((resolved (niwa-selection-resolve (point-min) end owned groups limit (and niwa--agent-invocation begin))))
      (when project (plist-put resolved :project t))
      (when dispatches (plist-put resolved :dispatches dispatches))
      resolved)))

(defun niwa-working-context-record ()
  "Return the latest verified owned receipt, independent of editor access."
  (plist-get (niwa-working-context-resolve) :record))

(defun niwa-working-context--verify (tx limit &optional groups)
  "Verify TX at LIMIT against current dialogue and optional GROUPS."
  (let ((now (niwa-working-context-resolve groups limit)))
    (unless (and (equal (plist-get tx :record) (plist-get now :record))
                 (equal (plist-get tx :sealed) (plist-get now :sealed))
                 (equal (plist-get tx :sources) (plist-get now :sources)))
      (error "Stale working context edit"))
    now))

(defun niwa-working-context-revalidate (tx limit &optional groups)
  "Freeze TX after verifying LIMIT and optional GROUPS."
  (niwa-selection-edit (niwa-working-context--verify tx limit groups) (plist-get tx :new) limit))

(defun niwa-working-context--visible (source)
  "Return editable Org for materialized SOURCE."
  (let* ((role (plist-get source :role)) (text (plist-get source :text)) (record (plist-get source :record))
         (name (pcase role ('event (plist-get record :type)) ('dispatch 'user) ('response 'assistant)
                      ('batch 'tool) (_ role)))
         (body (pcase role
                 ('summary (plist-get record :text))
                 ('event (plist-get record :body))
                 ('batch (let ((at 0) parts)
                           (while (< at (length text))
                             (let ((next (next-single-property-change at 'gptel text (length text))))
                               (unless (memq (get-text-property at 'gptel text) '(niwa-hook-audit niwa-render-data))
                                 (push (substring-no-properties text at next) parts))
                               (setq at next)))
                           (apply #'concat (nreverse parts))))
                 (_ (substring-no-properties text)))))
    (concat "* " (capitalize (symbol-name name)) "\n" (string-trim body) "\n"
            (when (eq role 'batch)
              (when (cl-loop for entry across (plist-get record :messages)
                             thereis (or (plist-get entry :encrypted_content)
                                         (and (vectorp (plist-get entry :content))
                                              (cl-loop for item across (plist-get entry :content)
                                                       thereis (plist-get item :signature)))))
                "[Opaque reasoning bound to this batch]\n"))
            (mapconcat (lambda (_) "[User image]\n") (plist-get record :images) ""))))

(defun niwa-context-buffer (&optional originals)
  "Return this live Eval's working Org buffer.
With ORIGINALS, return a separate read-only copy of all conversation parts
through the last dispatch.  Both copies expire when this Eval finishes."
  (let* ((tx niwa-working-context--eval) (key (if originals :originals :buffer))
         (info (plist-get tx :info)))
    (unless info (error "Working context requires enabled live Eval"))
    (or (plist-get tx key)
        (with-current-buffer (plist-get info :buffer)
          (unless (plist-get tx :limit)
            (niwa-transcript-normalize-properties)
            (let* ((native (plist-get tx :native))
                   (limit (if native (or (plist-get info :niwa-native-edit-limit) (plist-get info :position))
                            (plist-get info :niwa-history-start)))
                   (resolved (niwa-working-context-resolve nil limit)))
              (dolist (field '(:record :sealed :sources :old :groups)) (plist-put tx field (plist-get resolved field)))
              (plist-put tx :limit (copy-marker limit nil))
              (plist-put tx :visible
                         (vconcat [nil] (mapcar #'niwa-working-context--visible (niwa-selection-sources resolved))))))
          (let ((buffer (generate-new-buffer " *niwa working context*")))
            (plist-put tx key buffer)
            (with-current-buffer buffer
              (niwa--transcript-org-mode)
              (dolist (item (if originals (number-sequence 1 (1- (length (plist-get tx :visible))))
                              (plist-get tx :old)))
                (insert (if (stringp item) (concat item "\n")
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
        (cond ((and (integerp index) (< 0 index) (< index (length visible)) (not (memq index seen))
                    (equal text (aref visible index)))
               (push index seen) (push index pieces))
              ((stringp (car pieces)) (setcar pieces (concat (car pieces) text)))
              (t (push text pieces)))
        (setq at end)))
    (cl-loop for item in (nreverse pieces) for value = (if (stringp item) (string-trim item) item)
             unless (equal value "") collect value)))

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
                    (niwa-working-context-enabled-p (gptel-fsm-info engine))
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
                (let ((items (niwa-working-context--selection tx)))
                  (unless (equal items (plist-get tx :old))
                    (plist-put tx :new items)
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
            (unless native
              (niwa-working-context--prefix info)
              (niwa-working-context--verify tx (plist-get tx :limit))))
          (plist-put tx :audit (niwa-working-context--audit tx))
          (plist-put tx :native nil)
          (plist-put tx :info nil)
          (plist-put tx :visible nil)
          ;; Returned conversation text would undo the edit's savings.
          (plist-put result :result "Context edit accepted.")
          (when (cl-some (lambda (item) (and (stringp item) (not (member item (plist-get tx :old)))))
                         (plist-get tx :new))
            (plist-put result :result
                       (concat (plist-get result :result)
                               "\nChanged or duplicated parts become literal assistant commentary;"
                               " their bound media and opaque reasoning are not copied.")))
          (plist-put info key tx))
      (error (plist-put result :status 'error)
             (plist-put result :result (error-message-string err)))))
  result)

(defun niwa-working-context--audit (tx)
  "Count the parts affected by TX, relative to the preceding selection."
  (let* ((old (plist-get tx :old))
         (items (plist-get tx :new))
         (kept (cl-remove-if-not #'integerp items)))
    (list :type 'working-context-edit :status 'applied
          :engine (if (plist-get tx :native) 'claude-code 'gptel)
          :kept (length kept)
          :removed (cl-count-if (lambda (i) (and (integerp i) (not (memq i kept)))) old)
          :notes (cl-count-if (lambda (i) (and (stringp i) (not (member i old)))) items))))

(defun niwa-working-context-request-audit (row before after)
  "Describe the request for ROW, separately from later measured input.
BEFORE and AFTER are request token estimates, or nil when unknown."
  (setq row (copy-sequence row))
  (dolist (field '(:before-tokens :after-tokens)) (cl-remf row field))
  (append row (list :scope 'request :before-tokens before :after-tokens after)))

(defun niwa-working-context-measure (info previous delivery)
  "Estimate INFO's pending edit once, after its replacement passed the gate.
PREVIOUS is the payload before reminder DELIVERY, which the unedited
conversation would have received as updates.  A failure leaves both
sizes unknown."
  (when-let* ((edit niwa-working-context--pending)
              ((eq (niwa-working-context-edit-owner edit) (niwa-working-context--owner info)))
              ((not (niwa-working-context-edit-measured edit))))
    (let ((size (niwa-working-context-edit-size edit)) (after (plist-get info :niwa-request-size))
          before)
      (setf (niwa-working-context-edit-measured edit) t)
      (condition-case err
          (when size
            (let* ((data (copy-sequence previous)) (key (niwa-history--message-key data)))
              (plist-put data key (vconcat (niwa-working-context-edit-prior edit)
                                           (seq-drop (plist-get data key) (niwa-working-context-edit-count edit))))
              (when delivery (niwa-context-delivery-replay data delivery))
              ;; Only the appended batch and new deliveries have not passed the gate.
              (plist-put data key (seq-drop (plist-get data key) (plist-get info :niwa-history-count)))
              (setq before (niwa-compact-estimation-size-append
                            size (niwa-compact-estimation-request-size data)))))
        (error (niwa-diagnostic-message (niwa-diagnostic-scope (current-buffer))
                                        "Context edit estimate failed: %S" err)))
      (setf (niwa-working-context-edit-prior edit) nil
            (niwa-working-context-edit-row edit)
            (niwa-working-context-request-audit
             (niwa-working-context-edit-row edit)
             (and before (niwa-compact-estimation-size-tokens before))
             (and after (niwa-compact-estimation-size-tokens after)))))))

(defun niwa-working-context-failed-audit (reason &optional native)
  "Return the row saying an edit on the NATIVE or gptel engine failed for REASON."
  (list :type 'working-context-edit :status 'failed
        :engine (if native 'claude-code 'gptel) :reason reason))

(defun niwa-working-context-insert-audit (record &optional at)
  "Append audit RECORD to the current transcript, or insert it AT a boundary."
  (save-excursion
    (goto-char (or at (point-max)))
    (let ((inhibit-read-only t))
      (if at (insert-before-markers (niwa--format-hook-audit-record record))
        (insert (niwa--format-hook-audit-record record))))))

(defun niwa-working-context-note-messages (backend note)
  "Serialize NOTE as intermediate assistant text on BACKEND."
  (let* ((gptel-cache nil)
         (messages (gptel--parse-list backend (list (cons 'response note)))))
    ;; In isolation gptel would mark this as the turn's final answer.
    (when (and (fboundp 'gptel-openai-responses-p) (gptel-openai-responses-p backend))
      (setf (plist-get (car messages) :phase) "commentary"))
    messages))

(defun niwa-working-context-editable-payload-p (data)
  "Return non-nil for DATA with a supported conversation array."
  (let ((key (niwa-history--message-key data)))
    (and (memq key '(:input :messages)) (vectorp (plist-get data key)))))

(defun niwa-working-context--prefix (info)
  "Verify INFO's protected prefix and return the first editable index."
  (let* ((data (plist-get info :data)) (key (niwa-history--message-key data))
         (messages (plist-get data key)) (limit (plist-get info :niwa-history-count))
         (base (car (niwa-context-delivery-realized info)))
         ;; Responses carries instructions as a plain developer message;
         ;; its editable meter uses typed input blocks instead.
         (system (cl-loop for entry across messages
                          while (or (equal (plist-get entry :role) "system")
                                    (and (equal (plist-get entry :role) "developer")
                                         (stringp (plist-get entry :content)))) count t))
         (start (+ system (length (cadr base)))))
    (unless (and (niwa-working-context-editable-payload-p data)
                 (<= start limit (length messages))
                 (or (not base) (and (= system (car base))
                                     (equal (seq-subseq messages system start) (cadr base))))
                 (not (cl-loop for i from start below limit
                               thereis (equal (plist-get (aref messages i) :role) "system"))))
      (error "Unsupported working context payload"))
    start))

(defun niwa-working-context--splice (tx info resolved)
  "Rebuild INFO's dispatched prefix with TX, preserving its unedited tail.
RESOLVED is the revalidated selection, ending just before the Eval batch."
  (let* ((start (niwa-working-context--prefix info))
         (data (plist-get info :data)) (key (niwa-history--message-key data))
         (messages (plist-get data key)) (limit (plist-get info :niwa-history-count))
         (text (niwa-selection-project (point-min) (plist-get tx :limit) resolved))
         (selected (niwa-history-serialize text (plist-get info :backend))))
    (cons key (vconcat (seq-take messages start) selected (seq-drop messages limit)))))

(defun niwa-working-context-adopt (info end)
  "Apply INFO's staged edit at END after recording the current tool batch."
  (when-let* ((tx (plist-get info :niwa-edit)))
    (plist-put info :niwa-edit nil)
    (condition-case err
        (let* ((start (plist-get info :niwa-history-start))
               (resolved (niwa-working-context-revalidate tx start))
               (replacement (niwa-working-context--splice tx info resolved)))
          (unless (and (niwa-working-context-enabled-p info)
                       (eq start (plist-get tx :start)) (niwa-working-context--owner info))
            (error "Stale working context edit"))
          (setq niwa-working-context--pending
                (niwa-working-context-edit-create
                 :owner (or niwa--agent-invocation niwa--current-request) :marker (copy-marker end nil)
                 :selection (plist-get resolved :record) :row (plist-get tx :audit)
                 :prior (plist-get (plist-get info :data) (car replacement))
                 :count (length (cdr replacement)) :size (plist-get info :niwa-request-size)))
          ;; The replacement passes the gate before it is measured.
          (plist-put info :niwa-request-size nil)
          (plist-put (plist-get info :data) (car replacement) (cdr replacement))
          (plist-put info :niwa-refresh-context 'spliced))
      (error
       (when (niwa-working-context--owner info)
         (niwa-reminders-queue-turn-event
          (current-buffer) 'working-context "The working context edit did not apply. Context is unchanged.")
         ;; Without a selection, settlement records only the refusal row.
         (setq niwa-working-context--pending
               (niwa-working-context-edit-create
                :owner (or niwa--agent-invocation niwa--current-request) :marker (copy-marker end nil)
                :row (niwa-working-context-failed-audit (error-message-string err)) :measured t)))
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
              (owner (niwa-working-context-edit-owner pending))
              ((eq owner (or (plist-get info :niwa-agent-invocation)
                             (plist-get info :niwa-request))))
              ((gptel-fsm-p fsm)))
    (let ((marker (niwa-working-context-edit-marker pending))
          (selection (niwa-working-context-edit-selection pending))
          (record (niwa-working-context-record)))
      (setq niwa-working-context--pending nil)
      (when (and (if terminal (eq terminal 'completed) (memq (gptel-fsm-state fsm) '(TPRE DONE)))
                 ;; A tool-limit stop can reach DONE without another dispatch.
                 (plist-get info :niwa-history-start)
                 (or (not selection) (eq record selection))
                 (eq owner (niwa-working-context--owner info))
                 (eq (marker-buffer marker) (current-buffer)) (> marker (point-min)))
        (save-excursion
          (goto-char marker)
          (let ((inhibit-read-only t))
            (when selection (insert-before-markers (niwa--format-hook-audit-record selection)))
            (let ((row (niwa-working-context-edit-row pending)))
              (when-let* (selection (usage (niwa-gptel-retry-attempt-tokens info))
                          (input (niwa-compact-estimation-token-usage-input usage))
                          ((> input 0)))
                (plist-put row :actual-input input))
              (insert-before-markers (niwa--format-hook-audit-record row)))))
        (when (and selection (niwa-session-external-conversations niwa--session))
          (niwa-claude-code-history-note-selection niwa--session niwa--agent-invocation selection))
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

(provide 'niwa-working-context)
;;; niwa-working-context.el ends here
