;;; niwa-claude-code-context.el --- Acknowledged native context -*- lexical-binding: t -*-

;;; Commentary:
;; Submitted prompt or hook mail stays queued until the SDK echoes that exact
;; complete text in its user-message or successful hook receipt.  At native
;; tool boundaries, changed selected observations use the same receipt boundary
;; before further effects.  As on gptel, the native system prompt carries only
;; static instructions, so resumed launches keep the provider's cached prefix;
;; observations reach the conversation as reminders whenever they differ from
;; what that native conversation last received.  Native compaction retires
;; those reminders, so restoration delivers all current observations again.
;; Each compaction advances the delivery generation once; a batch rendered in
;; an older generation is re-rendered before sending, or loses its state at
;; a late receipt.
;; Receipts reach the transcript as the shared typed injection record and mail
;; blocks, never as wire markers.  The opt-in model-directed meter rides the
;; same batches: one measured reading per new sample, consumed only by receipt.

;;; Code:

(require 'niwa-agent-control)
(require 'niwa-agents)
(require 'niwa-engine)
(require 'niwa-claude-code-usage)
(require 'niwa-claude-code-history)
(require 'niwa-compact-estimation)
(autoload 'niwa-mcp-tools-schemas "niwa-mcp-tools")
(require 'niwa-selection)
(require 'niwa-context-delivery)
(require 'niwa-gptel-stream-bridge)
(require 'niwa-tools)
(require 'niwa-reminders)
(require 'niwa-tool-fs-read)
(require 'niwa-transcript)
(require 'niwa-mentions)
(require 'niwa-attachment)
(require 'niwa-utilities)
(require 'gptel-context)

;; `niwa-acp-turn'
(declare-function niwa-acp-turn--close-reasoning "niwa-acp-turn" (request))

(defun niwa-claude-code-context-selected (callback)
  "Format this conversation's selected gptel context and call CALLBACK.
Reuse the synchronous or asynchronous formatter without starting a model.
CALLBACK receives a plist containing placement, text and media sources."
  (if (not (and gptel-use-context gptel-context))
      (funcall callback nil)
    (let* ((sources (gptel-context--collect))
           (mode gptel-use-context)
           (media (seq-remove
                   (lambda (part) (string-prefix-p "text/" (plist-get part :mime)))
                   ;; Match the backends' call: newer gptel collects (and reorders) inside.
                   (and sources (gptel-context--collect-media))))
           (done (lambda (text) (funcall callback (list :mode mode :text text :media media)))))
      (if (= (car (func-arity gptel-context-string-function)) 2)
          (funcall gptel-context-string-function done sources)
        (funcall done (funcall gptel-context-string-function sources))))))

(defun niwa-claude-code-context--session (owner)
  "Return the session that owns OWNER's conversation."
  (if (niwa-agent-invocation-p owner)
      (niwa-agent-invocation-parent-session owner)
    (niwa-request-session owner)))

(defun niwa-claude-code-context--images (contexts &optional model)
  "Return ACP image parts for media CONTEXTS of (PATH MIME [BYTES]).
MODEL supplies the captured native request's MIME capabilities."
  (mapcar
   (lambda (context)
     (pcase-let ((`(,path ,mime . ,rest) context))
       (unless (and (string-prefix-p "image/" mime)
                    (gptel--model-mime-capable-p mime model))
         (user-error "Claude ACP input does not support %s; use read for this resource" mime))
       `((type . "image") (mimeType . ,mime)
         (data . ,(if (car rest) (base64-encode-string (car rest) t)
                    (gptel--base64-encode path))))))
   contexts))

(defun niwa-claude-code-context-input (owner text)
  "Prepare OWNER's TEXT and accepted mention media as ACP content.
Reuse mention resolution and permission checks.  Keep media in this request,
without adding it to another conversation's persistent gptel context."
  (let* ((child (niwa-agent-invocation-p owner))
         (session (niwa-claude-code-context--session owner))
         (model (plist-get (niwa-engine-info owner) :model))
         (fresh (or child
                    (plist-get (niwa-engine-info owner) :niwa-native-isolated)))
         (expansion (niwa-mentions-expand-user-input text session fresh model))
         (images (niwa-claude-code-context--images
                  (plist-get expansion :media-contexts) model)))
    (when-let* ((attachments (plist-get expansion :attachments)))
      (setf (niwa-engine-info owner) (plist-put (niwa-engine-info owner) :niwa-input-attachments attachments)))
    (dolist (item (plist-get expansion :reminder-items))
      (niwa-reminders-queue-turn-event
       (current-buffer) (cons 'mention (plist-get item :key)) (plist-get item :body)))
    (when (or images (plist-get expansion :dedup-updates) (plist-get expansion :reminder-items))
      (setf (niwa-engine-info owner)
            (plist-put (niwa-engine-info owner) :niwa-claude-input-commit
                       (lambda ()
                         (unless fresh (niwa-mentions-commit-expansion session expansion))))))
    (vconcat (list `((type . "text") (text . ,(plist-get expansion :text)))) images)))

(defun niwa-claude-code-context--user-parts (message)
  "Return the content parts of top-level native user MESSAGE, or nil.
Tool-result messages cannot acknowledge submitted input."
  (let ((parts (alist-get 'content (alist-get 'message message))))
    (and (equal "user" (alist-get 'type message))
         (null (alist-get 'parent_tool_use_id message))
         (equal "user" (alist-get 'role (alist-get 'message message)))
         (sequencep parts) (not (stringp parts))
         (not (seq-some (lambda (part) (equal "tool_result" (alist-get 'type part))) parts))
         parts)))

(defun niwa-claude-code-context--echoed-images (parts)
  "Return the base64 image parts among echoed user message PARTS.
Claude Code resizes and may re-encode an image beyond its dimension or
size limits before echoing it, so neither bytes nor MIME type identify a
submitted image; only its presence does."
  (seq-filter (lambda (part)
                (let ((source (alist-get 'source part)))
                  (and (equal "image" (alist-get 'type part))
                       (equal "base64" (alist-get 'type source))
                       (stringp (alist-get 'data source))
                       (not (string-empty-p (alist-get 'data source)))
                       (string-prefix-p "image/" (alist-get 'media_type source)))))
              parts))

(defun niwa-claude-code-context--input-received-p (content message)
  "Return non-nil when native user MESSAGE echoes all required CONTENT.
Each text part needs its own exact echo in order, possibly split across
consecutive parts.  Require one image per submitted image; tool-result
messages cannot acknowledge a submitted user attachment."
  (let* ((parts (niwa-claude-code-context--user-parts message))
         (texts (mapcar (lambda (part)
                          (and (equal "text" (alist-get 'type part)) (alist-get 'text part)))
                        parts))
         (images (seq-filter (lambda (part) (equal "image" (alist-get 'type part))) content)))
    (and parts
         (= (length images)
            (length (niwa-claude-code-context--echoed-images parts)))
         (seq-every-p
          (lambda (part)
            (or (equal "image" (alist-get 'type part))
                (let ((sent (alist-get 'text part)))
                  ;; Claude Code splits leading <system-reminder> blocks into their own parts.
                  (cl-loop for tail on texts
                           thereis (cl-loop for (text . remaining) on tail
                                            for echoed = text then (concat echoed text)
                                            ;; A repaired wire copy differs from the pending text.
                                            while (and text
                                                       (or (string-prefix-p echoed sent)
                                                           (string-prefix-p
                                                            echoed (setq sent (niwa--normalize-message-text sent t)))))
                                            when (equal echoed sent)
                                            return (progn (setq texts remaining) t))))))
          content))))

(defun niwa-claude-code-context--observations (owner)
  "Render OWNER's currently selected observations through their shared owner."
  (let* ((niwa-tools--current-engine owner)
         (child (niwa-agent-invocation-p owner))
         (session (niwa-claude-code-context--session owner))
         (names (if child
                    (niwa-agent-context-components (niwa-agent-invocation-agent owner))
                  (niwa-system-context-components session))))
    (niwa-context-delivery--observations
     names (niwa-system--make-context
            (niwa-session-workspace session)
            (niwa-conversation-working-directory session) session (current-buffer)))))

(defun niwa-claude-code-context-system (owner system &optional selected resumed)
  "Compose OWNER's native system prompt from SYSTEM and SELECTED context.
Like gptel's, it carries only static instructions and system-placement
selected context, so a resumed launch re-sends identical text and keeps the
provider's cached prefix.  Observations reach the conversation as prompt
reminders.  SELECTED is this turn's formatted gptel context.  RESUMED is the
native conversation ID this launch resumes; its transcript records which
observations that conversation already received."
  (unless (or (null (plist-get selected :text)) (stringp (plist-get selected :text)))
    (error "Context formatter must return text"))
  (setf (niwa-engine-info owner)
        (plist-put
         (plist-put (niwa-engine-info owner) :niwa-claude-selected-context selected)
         :niwa-claude-observations
         (and resumed
              (with-current-buffer (plist-get (niwa-engine-info owner) :buffer)
                (niwa-context-delivery-native resumed)))))
  (string-join (append (when (eq 'system (plist-get selected :mode))
                         (list (or (plist-get selected :text) "")))
                       (list (or system "")))
               "\n\n"))

(defun niwa-claude-code-context--workspace-context (owner &optional previous)
  "Prepare the path instructions learned by OWNER's conversation.
Only PREVIOUS native receipts prove which instructions are still present."
  (let* ((info (niwa-engine-info owner))
         (scope (if (plist-get info :niwa-native-isolated) owner
                  (niwa-claude-code-context--session owner))))
    (with-current-buffer (plist-get info :buffer)
      (niwa-tool-fs-read-workspace-context scope (niwa-context-delivery-owner info) previous))))

(defun niwa-claude-code-context-hook-fits-p (text)
  "Return non-nil when TEXT fits Claude's inline hook output limit.
Claude measures JavaScript string units, not codepoints: emoji count twice."
  (<= (/ (string-bytes (encode-coding-string text 'utf-16le)) 2) 10000))

(defun niwa-claude-code-context--blocks (entries)
  "Render typed ENTRIES as native reminder blocks."
  (mapconcat (lambda (entry)
               (concat (niwa-reminders-format-block (plist-get entry :body)) "\n"))
             entries))

(defun niwa-claude-code-context--batch (entries phase &optional native trailing)
  "Return (BODY . TRANSCRIPT) delivering typed ENTRIES in PHASE.
BODY carries a unique receipt marker for the native wire only.  TRANSCRIPT is
the shared hidden injection record of ENTRIES, empty without them.  NATIVE is
the receiving native conversation's ID, recorded so its later launches can
find what it received.  Record TRAILING entries sent after dialogue in the
same receipt as the state prefix."
  (cons (concat (format "<!-- niwa-delivery:%s -->\n"
                        (md5 (format "%s:%s:%s" (emacs-pid) (current-time) (random))))
                (niwa-claude-code-context--blocks entries))
        (if entries
            (let ((record (niwa-context-delivery-record (append entries trailing) phase)))
              (niwa--format-hook-audit-record
               (if native (plist-put record :native native) record)))
          "")))

(defun niwa-claude-code-context--meter (owner turn-start)
  "Return OWNER's measured meter as (:entries ENTRIES :commits COMMITS), or nil.
TURN-START selects the incoming model.  Only the receipt commits delivery."
  (when-let* ((reading (niwa-claude-code-usage-meter-reading owner turn-start))
              (line (niwa-reminders-context-meter-format (cdr reading))))
    (list :entries (list (list :type 'context-meter :body line))
          :commits (list (lambda ()
                           (niwa-claude-code-usage-meter-delivered owner (car reading)))))))

(defun niwa-claude-code-context--native-id (info)
  "Return INFO's resumable native conversation ID, or nil for isolated turns."
  (plist-get (plist-get info :niwa-claude-history) :id))

(defun niwa-claude-code-context--selected-key (owner)
  "Return OWNER's selected-context dedup key in its native conversation, or nil."
  (when-let* ((id (plist-get (plist-get (niwa-engine-info owner) :niwa-claude-history) :id)))
    (cons 'claude-selected-context id)))

(defun niwa-claude-code-context--generation (info)
  "Return INFO's native delivery generation; each compaction advances it."
  (or (plist-get info :niwa-claude-generation) 0))

(defun niwa-claude-code-context-compacted (owner signal)
  "Retire OWNER's acknowledged state once per native compaction.
SIGNAL is `boundary' (SDK), `restore' (SessionStart) or an ACP compaction ID.
One compaction's signals arrive in any order; the first advances the
generation and the rest join its window, so a restoration delivered meanwhile
survives.  A signal the window already holds starts the next compaction, as
does delivery preparation."
  (let* ((info (niwa-engine-info owner))
         (kind (if (stringp signal) 'acp signal))
         (window (plist-get info :niwa-claude-compacting))
         (seen (assq kind window)))
    (if (and window (or (not seen) (and (stringp signal) (equal signal (cdr seen)))))
        (plist-put info :niwa-claude-compacting (cons (cons kind signal) window))
      (let* ((id (niwa-claude-code-context--native-id info))
             (buffer (plist-get info :buffer))
             (generation
              (1+ (or (plist-get info :niwa-claude-generation)
                      ;; Keep numbering monotonic across a cold resume.
                      (and id (with-current-buffer buffer
                                (cl-loop for record in (niwa-context-delivery--records)
                                         when (and (eq 'native-state-reset (plist-get record :type))
                                                   (equal id (plist-get record :native)))
                                         return (plist-get record :generation))))
                      0))))
        (setf (niwa-engine-info owner)
              (thread-first info
                (plist-put :niwa-claude-observations nil)
                (plist-put :niwa-claude-rebuild t)
                (plist-put :niwa-claude-generation generation)
                (plist-put :niwa-claude-compacting (list (cons kind signal)))))
        (when-let* ((key (niwa-claude-code-context--selected-key owner))
                    (shown (niwa-session-mentions-shown (niwa-claude-code-context--session owner))))
          (remhash key shown))
        (when (and id (with-current-buffer buffer (niwa-context-delivery-native id)))
          ;; Cold resume must see the reset even if no restoration ever arrives.
          (niwa-reminders--write-injection-record
           info buffer nil 'mid-turn
           (list :type 'native-state-reset :native id :generation generation)))))))

(defun niwa-claude-code-context--rerender (owner pending baseline)
  "Render OWNER's unsubmitted PENDING as a rebuild against BASELINE.
Its events join all current observations and learned path instructions.  Its
batch leads both body and transcript; mail and steering follow unchanged."
  (let* ((info (niwa-engine-info owner))
         (old (plist-get pending :batch))
         (instructions (niwa-claude-code-context--workspace-context owner baseline))
         ;; Coalescing keeps the last copy of each state key: the fresh one.
         (entries (niwa-context-delivery-updates
                   (niwa-context-delivery-coalesce
                    (append (plist-get pending :entries)
                            (niwa-context-delivery-entries
                             (niwa-claude-code-context--observations owner) baseline t)
                            (plist-get instructions :entries)))
                   baseline))
         (batch (niwa-claude-code-context--batch
                 entries 'mid-turn (niwa-claude-code-context--native-id info))))
    (plist-put pending :body (concat (car batch) (substring (plist-get pending :body) (length (car old)))))
    (plist-put pending :transcript
               (concat (cdr batch) (substring (plist-get pending :transcript) (length (cdr old)))))
    (plist-put pending :batch batch)
    (plist-put pending :state (seq-filter #'niwa-context-delivery-state-p entries))
    (plist-put pending :delivery-commits
               (append (plist-get pending :delivery-commits) (plist-get instructions :commits)))
    (plist-put pending :rebuild t)
    (plist-put pending :generation (niwa-claude-code-context--generation info))))

(defun niwa-claude-code-context-restore (owner)
  "Restore OWNER's selected context, observations and guidance after compaction.
An oversized update requires a prompt continuation, never a preview accepted
as full restoration.  Compaction retires earlier observation reminders, so
every current observation is delivered again."
  (niwa-claude-code-usage-meter-compacted owner)
  (niwa-claude-code-context-compacted owner 'restore)
  (let* ((info (niwa-engine-info owner))
         (selected (plist-get info :niwa-claude-selected-context))
         (selected-text (and (eq 'user (plist-get selected :mode))
                             (plist-get selected :text)))
         (observations (niwa-claude-code-context--observations owner))
         (roster (unless (and (niwa-request-p owner)
                              (plist-get info :niwa-native-isolated))
                   (niwa-tools-agent-roster owner t)))
         (instructions (niwa-claude-code-context--workspace-context owner))
         (limit (when (niwa-agent-invocation-p owner)
                  (niwa-reminders-agent-turn-limit-context owner)))
         (plans (when (niwa-request-p owner)
                  (let ((session (niwa-request-session owner)))
                    (cl-loop for reminder in (list (niwa-reminders-make-plan-mode)
                                                   (niwa-reminders-make-plan-reference))
                             when (funcall (niwa-reminder-trigger reminder) session)
                             collect (list :type (niwa-reminder-type reminder)
                                           :body (funcall (niwa-reminder-content reminder) session))))))
         (entries (append (niwa-context-delivery-entries observations nil t)
                          (plist-get instructions :entries)
                          (when (and selected-text (not (string-empty-p selected-text)))
                            (list (list :type 'selected-context :body selected-text)))
                          (when roster (list (list :type 'agent-roster :body (plist-get roster :body))))
                          (when limit (list (list :type 'max-turns-warning :body limit)))
                          plans)))
    (when entries
      (let* ((coalesced (niwa-context-delivery-coalesce entries))
             (entries (niwa-context-delivery-updates coalesced nil))
             (batch (niwa-claude-code-context--batch
                     entries 'mid-turn (niwa-claude-code-context--native-id info))))
        (setf (niwa-engine-info owner)
              (plist-put info :niwa-claude-restoration-pending
                         (list :route (if (niwa-claude-code-context-hook-fits-p (car batch))
                                          'hook 'continuation)
                               :event "SessionStart" :body (car batch) :transcript (cdr batch)
                               :entries coalesced :batch batch
                               :rebuild t
                               :generation (niwa-claude-code-context--generation info)
                               :state (seq-filter #'niwa-context-delivery-state-p entries)
                               :delivery-commits (plist-get instructions :commits)
                               :commits (when roster (list (plist-get roster :commit))))))
        (car batch)))))

;;; Steering

(defun niwa-claude-code-context--steering-entries (owner)
  "Return root request OWNER's steering deliverable now, in FIFO order.
A turn ending at a boundary takes none, and held delivery waits."
  (when-let* (((niwa-request-p owner))
              (info (niwa-engine-info owner))
              ((not (plist-get info :niwa-end-turn)))
              (session (niwa-request-session owner))
              ((not (niwa-tools-steering-held-p session (plist-get info :buffer)))))
    (niwa-tools-steering-entries session (niwa-request-id owner))))

(defun niwa-claude-code-context--steering (owner &optional claimed)
  "Assemble OWNER's steering for the prompt, reusing CLAIMED entries if any.
Expand the whole snapshot before checking grants: file reads may process
revocations, including a revocation for an earlier entry."
  (when-let* ((entries (or claimed (niwa-claude-code-context--steering-entries owner))))
    (unless claimed (niwa-tools-steering-claim (niwa-request-session owner) entries))
    (let* ((info (niwa-engine-info owner))
           (session (niwa-request-session owner))
           (fresh (plist-get info :niwa-native-isolated))
           (expanded (with-current-buffer (plist-get info :buffer)
                       (cl-loop for entry in entries
                                for expansion = (niwa-tools-steering-expand session entry fresh (plist-get info :model))
                                for media = (niwa-claude-code-context--images
                                             (plist-get expansion :media-contexts) (plist-get info :model))
                                collect (list expansion media))))
           texts images transcript reminders commits attachments)
      (dolist (entry entries)
        (pcase-let ((`(,expansion ,media) (pop expanded)))
          (when (niwa-tools-steering-admit session entry)
            (push (plist-get expansion :text) texts)
            (setq attachments (append attachments (plist-get expansion :attachments)))
            (setq images (append images media)
                  transcript (concat transcript
                                     (niwa-transcript-audit-steering-entry entry)
                                     "\n"
                                     (mapconcat #'niwa--format-hook-audit-record
                                                (plist-get entry :hook-audits) "")))
            (dolist (item (plist-get expansion :reminder-items))
              (push (list :type (cons 'mention (plist-get item :key)) :body (plist-get item :body))
                    reminders))
            (push (lambda () (niwa-tools-steering-commit session entry expansion fresh)) commits))))
      (when texts
        (let ((text (mapconcat #'identity (nreverse texts) "\n\n")))
          ;; One ACP user block followed by all images, not interleaved
          ;; per queue entry.  Retain authorship in the canonical transcript.
          (unless fresh
            (with-temp-buffer
              (insert transcript)
              (niwa-selection-dispatch
               (point-min) (point-max) text
               (mapcar (lambda (image) (niwa-selection-image-id (alist-get 'mimeType image) (alist-get 'data image)))
                       images))
              (setq transcript (buffer-string))))
          (list :text text :images images :attachments attachments :transcript transcript
                :entries (nreverse reminders) :commits (nreverse commits)))))))

(defun niwa-claude-code-context-check (owner)
  "Reject tool work for OWNER until required context is acknowledged."
  (let ((info (niwa-engine-info owner)))
    (when (or (plist-get info :niwa-claude-input-pending)
              (plist-get info :niwa-claude-restoration-pending)
              (eq 'continuation (plist-get (plist-get info :niwa-claude-context-pending) :route))
              (plist-get (plist-get info :niwa-claude-context-pending) :state)
              (plist-get (plist-get info :niwa-claude-context-pending) :delivery-commits)
              (plist-get (plist-get info :niwa-claude-context-pending) :commits))
      (error "Claude did not acknowledge required context before continuing"))))

(defun niwa-claude-code-context-prepare (owner &optional prompt-p extra)
  "Prepare OWNER's observations, events, roster, steering and mail for delivery.
Never dequeue on send.  A hook receipt can trail the next boundary; until it
arrives, everything else stays queued for a later one.  A prompt echo precedes
every tool, so its absence fails closed.  Oversized whole messages and changes
require a prompt continuation before more effects; no preview counts as full
delivery.  With PROMPT-P, also collect configured reminders and pending hook
context, and include complete mail without the hook limit.  Observations that
changed since the native conversation last received them join tool-boundary
batches and, when PROMPT-P is `start' or `fresh', the turn's first prompt; a
continuation prompt leaves them to its pending delivery or the next boundary.
`fresh' puts state before dialogue in a new native conversation.
EXTRA is an optional plist of further typed `:entries' and their `:commits'."
  (let* ((info (niwa-engine-info owner))
         (pending (plist-get info :niwa-claude-context-pending)))
    (plist-put info :niwa-claude-compacting nil)
    (unless (eq 'hook (plist-get pending :route))
      (let* ((context (if (niwa-agent-invocation-p owner) owner
                        (unless (plist-get info :niwa-native-isolated)
                          (niwa-request-session owner))))
             (observations (unless (eq prompt-p t)
                             (niwa-claude-code-context--observations owner)))
             ;; An unacknowledged restoration of this generation precedes this batch.
             (restoring (let ((restoration (plist-get info :niwa-claude-restoration-pending)))
                          (and (eql (plist-get restoration :generation)
                                    (niwa-claude-code-context--generation info))
                               restoration)))
             (previous (unless (eq prompt-p 'fresh)
                         (niwa-context-delivery-effective
                          (plist-get restoring :state) (plist-get info :niwa-claude-observations))))
             (rebuild (and (not prompt-p) (not restoring) (plist-get info :niwa-claude-rebuild)))
             (instructions (when rebuild (niwa-claude-code-context--workspace-context owner)))
             (events (niwa-reminders--stage-turn-events (plist-get info :buffer)))
             (roster (and context (niwa-tools-agent-roster owner)))
             (reminders (when prompt-p (niwa-reminders-collect owner)))
             ;; A tool hook may precede the continuation by an arbitrary wait.
             ;; Reserve guest batches now, but build no guest payload until then.
             (deferred (and (not pending) (not prompt-p)
                            (niwa-claude-code-context--steering-entries owner)))
             (claimed (when (seq-some (lambda (entry) (plist-get entry :guest-role)) deferred)
                        (niwa-tools-steering-claim (niwa-request-session owner) deferred)
                        deferred))
             (steering (unless (or pending claimed)
                         (niwa-claude-code-context--steering owner)))
             (meter (unless pending (niwa-claude-code-context--meter owner (memq prompt-p '(start fresh)))))
             (entries (append (niwa-context-delivery-entries observations previous rebuild)
                              (plist-get events :entries)
                              (plist-get instructions :entries)
                              (plist-get extra :entries)
                              (plist-get reminders :entries)
                              (plist-get meter :entries)
                              (plist-get steering :entries)
                              (when roster (list (list :type 'agent-roster :body (plist-get roster :body)))))))
        (when (and pending entries)
          (error "Claude's unacknowledged delivery prevents required context updates"))
        (unless pending
          (let* ((coalesced (niwa-context-delivery-coalesce entries))
                 (entries (niwa-context-delivery-updates coalesced previous))
                 (state (seq-filter #'niwa-context-delivery-state-p entries))
                 (prefix (and (eq prompt-p 'fresh) state))
                 (trailing (and prefix (seq-remove #'niwa-context-delivery-state-p entries)))
                 (batch (niwa-claude-code-context--batch
                         (or prefix entries) (if prompt-p 'turn-start 'mid-turn)
                         (niwa-claude-code-context--native-id info) trailing))
                 (body (if prefix (niwa-claude-code-context--blocks trailing) (car batch)))
                 (transcript (concat (cdr batch) (plist-get steering :transcript)))
                 ;; Authored steering needs a user prompt, never hook context.
                 (overflow (and (not prompt-p)
                                ;; Patches against a continuation restoration share its prompt.
                                (or claimed steering (eq 'continuation (plist-get restoring :route))
                                    (not (niwa-claude-code-context-hook-fits-p body)))))
                 (messages (and context (niwa-tools--mailbox-new-messages
                                         context (plist-get info :buffer) t)))
                 selected)
            ;; Claim only what this batch emits: mail left for a later round
            ;; must stay unclaimed, and an excluded claim takes no capacity.
            (cl-loop for message in messages
                     for payload = (plist-get message :payload)
                     for block = (concat (niwa-tools--message-delivery-block message) "\n")
                     for was-overflow = overflow
                     while (or prompt-p overflow
                               (niwa-claude-code-context-hook-fits-p (concat body block))
                               ;; A whole message beyond the hook limit takes
                               ;; the continuation prompt, never a preview.
                               (unless selected (setq overflow t)))
                     if (niwa-tools-mailbox-claim context message owner)
                     do (setq overflow was-overflow)
                     ;; A claim can refresh the payload (Inbox adds current
                     ;; reply guidance), so emit what it left, as gptel does.
                     else do (unless (eq payload (plist-get message :payload))
                               (setq block (concat (niwa-tools--message-delivery-block message) "\n"))
                               (unless (or prompt-p overflow (niwa-claude-code-context-hook-fits-p (concat body block)))
                                 (setq overflow t)))
                     (setq body (concat body block)
                           transcript (concat transcript
                                              (niwa-tools--message-transcript-block
                                               message block)))
                     (push message selected))
            (when (or entries claimed steering selected (plist-get reminders :commits))
              (setf (niwa-engine-info owner)
                    (plist-put info :niwa-claude-context-pending
                               (list :context context :messages (nreverse selected) :body body
                                     :prefix (and prefix (car batch))
                                     :claimed-steering claimed :steering-text (plist-get steering :text)
                                     :attachments (plist-get steering :attachments)
                                     :images (plist-get steering :images)
                                     :transcript transcript
                                     :state state
                                     :entries coalesced :batch batch
                                     :rebuild (or rebuild (and (memq prompt-p '(start fresh)) t))
                                     :generation (niwa-claude-code-context--generation info)
                                     :delivery-commits (append (and entries (plist-get events :commits))
                                                               (plist-get instructions :commits)
                                                               (plist-get extra :commits))
                                     :event-commits (and entries (plist-get events :event-commits))
                                     :commits (append (plist-get reminders :commits)
                                                      (plist-get meter :commits)
                                                      (plist-get steering :commits)
                                                      (when roster (list (plist-get roster :commit))))
                                     :route (cond (prompt-p 'prompt) (overflow 'continuation) (t 'hook))
                                     :event "PostToolBatch")))
              body)))))))

(defun niwa-claude-code-context--prompt-parts (pending)
  "Return ordered ACP content parts for PENDING delivery.
Typed context and mail precede authored steering text and its images."
  (when pending
    (append (unless (string-empty-p (plist-get pending :body))
              (list `((type . "text") (text . ,(plist-get pending :body)))))
            (when-let* ((text (plist-get pending :steering-text)))
              (list `((type . "text") (text . ,text))))
            (plist-get pending :images))))

(defun niwa-claude-code-context-next-prompt (owner)
  "Return OWNER's next native prompt content within the same turn, or nil.
Full overflow context continues the turn, as does steering the user queued
after its last tool boundary.  Delivery still requires the exact SDK user
receipt.  A user boundary stop discards only these unsubmitted batches; their
underlying events remain queued."
  (let* ((info (niwa-engine-info owner))
         (deliveries
          (cl-loop for key in '(:niwa-claude-restoration-pending :niwa-claude-context-pending)
                   for pending = (plist-get info key)
                   when (eq 'continuation (plist-get pending :route))
                   collect (cons key pending)))
         (boundary-p deliveries))
    (plist-put info :niwa-claude-compacting nil)
    ;; A compaction since rendering retired the base of its changes.
    (let ((baseline (plist-get info :niwa-claude-observations)))
      (pcase-dolist (`(,_ . ,pending) deliveries)
        (unless (eql (plist-get pending :generation) (niwa-claude-code-context--generation info))
          (niwa-claude-code-context--rerender owner pending baseline))
        (setq baseline (niwa-context-delivery-effective (plist-get pending :state) baseline))))
    ;; A continuation can also need fresh prompt reminders or steering that
    ;; arrived after the final tool boundary.  Never replace a pending hook.
    (when (and (not (plist-get info :niwa-end-turn))
               (not (plist-get info :niwa-claude-context-pending))
               (or deliveries (niwa-claude-code-context--steering-entries owner))
               (niwa-claude-code-context-prepare owner t))
      (setq deliveries
            (append deliveries
                    (list (cons :niwa-claude-context-pending
                                (plist-get (niwa-engine-info owner) :niwa-claude-context-pending))))))
    (when-let* (((not (plist-get info :niwa-end-turn)))
                (pending (alist-get :niwa-claude-context-pending deliveries))
                (claimed (plist-get pending :claimed-steering))
                (steering (niwa-claude-code-context--steering owner claimed)))
      (let ((batch (when-let* ((entries (plist-get steering :entries)))
                     (niwa-claude-code-context--batch entries 'mid-turn
                                                     (niwa-claude-code-context--native-id info)))))
        (plist-put pending :body (concat (plist-get pending :body) (car batch)))
        (plist-put pending :transcript (concat (plist-get pending :transcript) (cdr batch)
                                               (plist-get steering :transcript)))
        (plist-put pending :commits (append (plist-get pending :commits) (plist-get steering :commits)))
        (plist-put pending :steering-text (plist-get steering :text))
        (plist-put pending :images (plist-get steering :images))
        (plist-put pending :attachments (plist-get steering :attachments))))
    ;; Expansion may process an explicit boundary stop.  Discard only the
    ;; unsubmitted batches; dead-turn settlement releases their queue claims.
    (setq info (niwa-engine-info owner))
    (if (plist-get info :niwa-end-turn)
        (progn
          (dolist (delivery deliveries)
            (setq info (plist-put info (car delivery) nil)))
          (setf (niwa-engine-info owner) info)
          nil)
      (when deliveries
        (let ((content
               (vconcat
                (when (and boundary-p
                           (not (seq-some (lambda (delivery) (plist-get (cdr delivery) :steering-text)) deliveries)))
                  [((type . "text")
                    (text . "Continue the current task after applying the complete context updates below. The prior native prompt stopped only to deliver this context in full. Earlier tool effects remain applied; do not replay them."))])
                (cl-loop for (_key . pending) in deliveries
                         append (niwa-claude-code-context--prompt-parts pending)))))
          (dolist (delivery deliveries)
            (plist-put (cdr delivery) :route 'prompt)
            (plist-put (cdr delivery) :content content))
          content)))))

(defun niwa-claude-code-context-assemble (owner input history end &optional edit system)
  "Assemble OWNER's INPUT for HISTORY, with verified evidence through END.
EDIT is the committed edit this replacement attempt carries, measured with
the composed SYSTEM prompt; its row waits for its own content receipt."
  (let ((child (niwa-agent-invocation-p owner)))
    (niwa-claude-code-history-assemble
     (niwa-claude-code-context--session owner) child end history
     (lambda (prefix receipt)
       (let* ((blocks (vconcat prefix input))
              (content (niwa-claude-code-context-prompt owner blocks history))
              (info (niwa-engine-info owner)))
         (when edit
           (let ((after (niwa-compact-estimation-estimate-data-tokens
                         (list :system system :tools (niwa-mcp-tools-schemas (plist-get info :tools))
                               :messages content))))
             (setq info (plist-put info :niwa-replacement-audit
                                   (list :edit edit :content content
                                         :row (niwa-working-context-request-audit
                                               (plist-get edit :row) (plist-get edit :before) after))))))
         (unless child
           (setq info (plist-put info :niwa-retry-input (copy-tree blocks t))
                 ;; Only the replacement's own Retry inherits its EDIT.
                 info (plist-put info :niwa-retry-seed
                                 (when receipt (list :end (copy-marker end) :blocks input :edit edit)))))
         (setf (niwa-engine-info owner) info)
         content)))))

(defun niwa-claude-code-context-prompt (owner content &optional history)
  "Assemble OWNER's ACP CONTENT and initial deliveries.
A fresh native conversation receives current state before any dialogue.
Selected user-placement context and media already accepted by this native
HISTORY are not repeated, nor are acknowledged unchanged path instructions.
Uncertain HISTORY requires an acknowledged recovery notice before more tools.
The native user-message echo, not submission, confirms delivery."
  (let* ((child (niwa-agent-invocation-p owner))
         (uncertain (memq (plist-get history :state) '(uncertain in-flight)))
         (session (niwa-claude-code-context--session owner))
         (selected (plist-get (niwa-engine-info owner) :niwa-claude-selected-context))
         (text (and (eq 'user (plist-get selected :mode)) (plist-get selected :text)))
         (parts (append (when (and text (not (string-empty-p text)))
                          (list `((type . "text") (text . ,text))))
                        (niwa-claude-code-context--images
                         (mapcar (lambda (part) (list (plist-get part :media) (plist-get part :mime)))
                                 (plist-get selected :media))
                         (plist-get (niwa-engine-info owner) :model))))
         (hash (and parts (secure-hash 'sha256 (prin1-to-string parts))))
         (shown (niwa-session-mentions-shown session))
         (resumed (plist-get history :id))
         (extra (niwa-claude-code-context--workspace-context
                 owner (and resumed (plist-get (niwa-engine-info owner) :niwa-claude-observations)))))
    (when (and hash (not (and shown resumed
                              (equal hash (cdr (gethash (cons 'claude-selected-context resumed)
                                                        shown))))))
      (setq content (vconcat content (cl-remove-if (lambda (part) (seq-contains-p content part)) parts)))
      (let ((commit (plist-get (niwa-engine-info owner) :niwa-claude-input-commit)))
        (setf (niwa-engine-info owner)
              (plist-put (niwa-engine-info owner) :niwa-claude-input-commit
                         (lambda ()
                           (when commit (funcall commit))
                           (when-let* ((key (niwa-claude-code-context--selected-key owner))
                                       (shown (niwa-session-mentions-shown session)))
                             (puthash key (cons (niwa-session-turn-count session) hash) shown)))))))
    (when (and (not child) uncertain)
      ;; Root recovery is a shared pending event.  Use its normal receipt/commit
      ;; instead of adding a second copy beside configured session reminders.
      (unless (member niwa-reminders-reconciliation-body (niwa-session-pending-reminders session))
        (niwa-session-enqueue-pending-reminder session niwa-reminders-reconciliation-body))
      (niwa-session-ensure-reminder session (niwa-reminders-make-pending-events)))
    (when (and child uncertain)
      (setq extra (list :entries (append (plist-get extra :entries)
                                         (list (list :type 'pending-events
                                                     :body (concat niwa-reminders-reconciliation-body
                                                                   " Never replay a prior tool call merely because its result is missing."))))
                        ;; Nothing is consumed, but tools still wait for receipt.
                        :commits (cons #'ignore (plist-get extra :commits)))))
    (when (niwa-claude-code-context-prepare owner (if resumed 'start 'fresh) extra)
      (let* ((pending (plist-get (niwa-engine-info owner) :niwa-claude-context-pending))
             (prefix (plist-get pending :prefix)))
        (setq content (vconcat (when prefix (vector `((type . "text") (text . ,prefix))))
                               content (niwa-claude-code-context--prompt-parts pending)))
        (plist-put pending :content content)))
    (when-let* ((commit (plist-get (niwa-engine-info owner) :niwa-claude-input-commit)))
      (setf (niwa-engine-info owner)
            (plist-put
             (plist-put (niwa-engine-info owner) :niwa-claude-input-commit nil)
             :niwa-claude-input-pending
             (list :content content :commit commit :attachments (plist-get (niwa-engine-info owner) :niwa-input-attachments)))))
    content))

(defun niwa-claude-code-context-observe (owner notification)
  "Return non-nil if SDK NOTIFICATION acknowledged input or context for OWNER.
The ACP connection has already checked the session identity.  Ordinary text,
tool notifications, malformed output and duplicate receipts cannot consume mail."
  (let* ((info (niwa-engine-info owner))
         (params (alist-get 'params notification))
         (id (niwa-claude-code-context--native-id info))
         (message (when (and (equal "_claude/sdkMessage" (alist-get 'method notification))
                             (or (not id) (equal id (alist-get 'sessionId params))))
                    (alist-get 'message params)))
         acknowledged)
    (when (and (equal "system" (alist-get 'type message))
               (equal "compact_boundary" (alist-get 'subtype message)))
      (niwa-claude-code-context-compacted owner 'boundary))
    (when-let* ((pending (plist-get info :niwa-claude-input-pending))
                ((niwa-claude-code-context--input-received-p (plist-get pending :content) message)))
      (setf (niwa-engine-info owner)
            (plist-put (niwa-engine-info owner) :niwa-claude-input-pending nil))
      (niwa-attachment-delivered owner (plist-get pending :attachments) (plist-get pending :content))
      (funcall (plist-get pending :commit))
      (setq acknowledged t))
    (when-let* ((audit (plist-get info :niwa-replacement-audit))
                ((niwa-claude-code-context--input-received-p (plist-get audit :content) message)))
      (plist-put audit :acknowledged t))
    ;; The replacement's first sample proves that Claude is answering it, and
    ;; arrives before any reply text.  Do not wait for the end of a long turn.
    (when-let* ((audit (plist-get info :niwa-replacement-audit))
                ((plist-get audit :acknowledged))
                ((not (plist-get (plist-get audit :edit) :shown)))
                (input (niwa-claude-code-usage-input (niwa-engine-info owner) t)))
      (plist-put (plist-get audit :row) :actual-input input)
      (niwa-claude-code-history-show-replacement owner))
    ;; Restoration first: a continuation sends it first and may patch its state.
    (dolist (key '(:niwa-claude-restoration-pending :niwa-claude-context-pending))
      (let* ((pending (plist-get (niwa-engine-info owner) key))
             ;; A late receipt confirms events, never state retired since.
             (stale (not (eql (plist-get pending :generation)
                              (niwa-claude-code-context--generation (niwa-engine-info owner))))))
        (when (and pending message
                   (pcase (plist-get pending :route)
                     ('prompt
                      (when-let* ((content (plist-get pending :content)))
                        (niwa-claude-code-context--input-received-p content message)))
                     ('hook
                      (and (equal "system" (alist-get 'type message))
                           (equal "hook_response" (alist-get 'subtype message))
                           (equal (plist-get pending :event) (alist-get 'hook_event message))
                           (equal "success" (alist-get 'outcome message))
                           (equal 0 (alist-get 'exit_code message))
                           (let* ((output (ignore-errors
                                            (json-parse-string (alist-get 'stdout message)
                                                               :object-type 'plist)))
                                  (specific (plist-get output :hookSpecificOutput)))
                             (and (equal (plist-get pending :event) (plist-get specific :hookEventName))
                                  (let ((body (plist-get pending :body))
                                        (echo (plist-get specific :additionalContext)))
                                    (or (equal body echo)
                                        (equal (niwa--normalize-message-text body t) echo)))))))))
          (let ((buffer (plist-get info :buffer)))
            (with-current-buffer buffer
              (when (and (plist-get pending :images) (not (plist-get info :niwa-native-isolated)))
                (niwa-claude-code-history-store-images (niwa-claude-code-context--session owner)
                                                       (plist-get pending :images)))
              (niwa-gptel-stream-bridge--flush-gptel-stream-insert-batch info)
              (niwa-acp-turn--close-reasoning owner)
              (niwa--insert-user-role-block-at-marker
               (funcall (if stale #'niwa-transcript-without-state #'identity)
                        (plist-get pending :transcript))
               (niwa--active-response-marker info buffer))
              (setf (niwa-engine-info owner)
                    (plist-put (niwa-engine-info owner) key nil))
              (when-let* (((not stale)) (state (plist-get pending :state)))
                ;; Only the complete current set ends a rebuild.
                (when (plist-get pending :rebuild)
                  (plist-put (niwa-engine-info owner) :niwa-claude-rebuild nil))
                (setf (niwa-engine-info owner)
                      (plist-put (niwa-engine-info owner) :niwa-claude-observations
                                 (niwa-context-delivery-effective
                                  state (plist-get (niwa-engine-info owner) :niwa-claude-observations)))))
              (niwa-attachment-delivered owner (plist-get pending :attachments) (plist-get pending :content))
              ;; Retry replays the turn's input from before this delivery, so
              ;; received steering must join it or the user's words are lost.
              (when-let* ((text (plist-get pending :steering-text))
                          (input (plist-get (niwa-engine-info owner) :niwa-retry-input))
                          (added (cons `((type . "text") (text . ,text))
                                       (copy-tree (plist-get pending :images) t))))
                (let ((info (niwa-engine-info owner)))
                  (setq info (plist-put info :niwa-retry-input (vconcat input added)))
                  (when-let* ((seed (plist-get info :niwa-retry-seed)))
                    (setq info (plist-put info :niwa-retry-seed
                                          (plist-put (copy-sequence seed) :blocks
                                                     (vconcat (plist-get seed :blocks) added)))))
                  (setf (niwa-engine-info owner) info)))
              (dolist (commit (append (plist-get pending (if stale :event-commits :delivery-commits))
                                      (plist-get pending :commits)))
                (funcall commit))
              (when (plist-get pending :context)
                (niwa-tools-acknowledge-turn-mail
                 (plist-get pending :context) owner (plist-get pending :messages)))
              (setq acknowledged t))))))
    acknowledged))

(provide 'niwa-claude-code-context)
;;; niwa-claude-code-context.el ends here
