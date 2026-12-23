;;; niwa-history.el --- Preserve delivered conversation fragments -*- lexical-binding: t -*-

;;; Commentary:

;; Reconstruct delivered reminders and complete tool-response groups from trusted
;; transcript records.  Ordinary text still uses gptel's backend serializers.
;; Provider fragments cover one rendered response, never the complete history.

;;; Code:

(require 'cl-lib)
(require 'niwa-transcript-audit)
(require 'niwa-transcript-source)
(require 'niwa-utilities)
(require 'niwa-working-context)
(require 'niwa-selection)
(require 'niwa-attachment)
(require 'niwa-tool-media)
(require 'niwa-context-delivery)

(declare-function gptel-org--get-topic-start "ext:gptel-org" ())
(declare-function gptel--with-buffer-copy-internal "ext:gptel-request" (buf start end body-thunk))
(defvar gptel-org-branching-context)
(defvar gptel-org-ignore-elements)

;; `gptel-request'
(declare-function gptel-fsm-info "ext:gptel-request" (cl-x) t)
(declare-function gptel-fsm-p "ext:gptel-request" (cl-x))
(declare-function gptel--parse-list "ext:gptel-request" (backend prompt-list))
(declare-function gptel-backend-endpoint "ext:gptel-request" (cl-x) t)
(declare-function gptel-backend-host "ext:gptel-request" (cl-x) t)
(declare-function gptel-backend-name "ext:gptel-request" (cl-x) t)
(declare-function gptel-backend-protocol "ext:gptel-request" (cl-x) t)
(defvar gptel--num-messages-to-send)
(defvar gptel-backend)
(defvar gptel-cache)
(defvar gptel-model)

;; `gptel-openai-responses'
(declare-function gptel-openai-responses-p "ext:gptel-openai-responses" (cl-x) t)

;; `niwa-agents'
(declare-function niwa-agent-invocation-runtime-fsm "niwa-agents" (cl-x) t)

;; `niwa-transcript'
(autoload 'niwa-transcript-prompt-transform-start "niwa-transcript")
(autoload 'niwa-transcript-normalize-properties "niwa-transcript")

;; `niwa-tool-render-data'
(declare-function niwa-tool-render-data-blocks "niwa-tool-render-data" (string))
(autoload 'niwa-tool-render-data-blocks "niwa-tool-render-data")

(defvar-local niwa-history--origin nil
  "Non-nil in a niwa prompt copy; the owning FSM for a retained agent.")

(defvar-local niwa-history--info nil
  "Request metadata in the temporary prompt being realized.")

(defvar-local niwa-history--chain nil
  "Trusted state receipts present in this prompt, deferred through media handling.")

(defun niwa-history--realizing (fsm)
  "Bind FSM's admission evidence to its own disposable prompt."
  (let ((info (gptel-fsm-info fsm)))
    (when-let* ((prompt (plist-get info :data)) ((buffer-live-p prompt)))
      (with-current-buffer prompt
        (when niwa-history--origin (setq niwa-history--info info))))))

(defun niwa-history--realized (data)
  "Restore state only for a proven append-only continuation of DATA.
Replaying dialogue first means failed verification never requires guessing
which user message to remove.  Slots are hints, not authority."
  (when-let* ((chain niwa-history--chain)
              (proof (nth 3 (car (last chain))))
              (key (niwa-history--message-key data))
              (messages (plist-get data key)))
    (setq niwa-history--chain nil)
    (catch 'rebuild
      (dolist (entry chain)
        (let ((slot (car entry)))
          (when (> slot (length messages)) (throw 'rebuild nil))
          (setq messages (vconcat (seq-take messages slot) (cadr entry) (seq-drop messages slot)))))
      (when (equal proof (niwa-context-delivery-proof
                          gptel-backend (plist-get niwa-history--info :model)
                          (plist-put (copy-sequence data) key messages) (car proof)))
        (plist-put data key messages)
        (when niwa-history--info (plist-put niwa-history--info :niwa-realized-state chain)))))
  data)

(defun niwa-history--prepared-hash (text)
  "Fingerprint TEXT and its nonblank provider-visible role boundaries.
Audit insertion can reclassify adjacent blank separators without changing text."
  (let ((position 0) properties)
    (while (< position (length text))
      (let* ((next (next-single-property-change position 'gptel text (length text)))
             (run (substring-no-properties text position next)))
        (when (string-match "[^ \t\n\r]" run)
          (push (list (+ position (match-beginning 0))
                      (get-text-property position 'gptel text)) properties))
        (setq position next)))
    (secure-hash 'sha256
                 (concat (secure-hash 'sha256 (substring-no-properties text))
                         (prin1-to-string (nreverse properties))))))

(defun niwa-history--provider (backend)
  "Return a transport-credential-free identity for BACKEND."
  (secure-hash 'sha256
               (prin1-to-string
                (list (type-of backend) (gptel-backend-name backend)
                      (gptel-backend-protocol backend) (gptel-backend-host backend)
                      (gptel-backend-endpoint backend)))))

(defun niwa-history-source (text)
  "Return TEXT without render data, which completing executions rewrite.
The prompt copy drops render data, so it is never provider-visible.  Block
bounds come from text: restore does not reproduce the property's framing."
  (let ((position 0) parts)
    (pcase-dolist (`(,begin ,end . ,_) (niwa-tool-render-data-blocks text))
      (when (text-property-any begin end 'niwa-render-data t text)
        (push (substring text position begin) parts)
        (setq position end)))
    (apply #'concat (nreverse (cons (substring text position) parts)))))

(defun niwa-history--source-start (text end length)
  "Return where `niwa-history-source' of LENGTH characters starts before END.
TEXT holds the source.  Return nil when no such start exists."
  (let ((start (- end length)) (size 0))
    ;; Widening adds at most the missing characters, so SIZE never overshoots.
    (while (and (>= start 0)
                (progn
                  ;; Only whole blocks are recognized; never start inside one.
                  (when (and (> start 0)
                             (get-text-property (1- start) 'niwa-render-data text))
                    (setq start (or (previous-single-property-change
                                     start 'niwa-render-data text)
                                    0)))
                  (< (setq size (length (niwa-history-source
                                          (substring text start end))))
                     length)))
      (setq start (- start (- length size))))
    (and (>= start 0) start)))

(defun niwa-history--message-key (data)
  "Return the conversation-array key in provider DATA, or nil."
  (cl-find-if (lambda (key) (plist-member data key))
              '(:messages :input :contents)))

(defvar-local niwa-history--projected nil
  "Non-nil when truncating this prompt would bypass selected history.")

(defun niwa-history--prompt-text ()
  "Return the latest model input without attached display or audit data."
  (let ((begin (niwa-transcript-prompt-transform-start)))
    (buffer-substring-no-properties begin (next-single-property-change begin 'gptel nil (point-max)))))

(defvar-local niwa-history--input nil
  "Original user input and pre-transform text in a disposable prompt copy.")

(defun niwa-history-stage-input (fsm &optional rebuild)
  "Associate FSM with this prompt's authored input through serialization.
On REBUILD restore the unsent transformation without rerunning hooks.
Media submissions already retain the entire serialized message."
  (let* ((info (gptel-fsm-info fsm))
         (old (and rebuild (plist-get info :niwa-dispatch-input)))
         (sent (plist-get old :sent)))
    (when (and sent (not (plist-get info :niwa-media-submission)))
      (unless (and niwa-history--input
                   (equal (plist-get old :original) (plist-get niwa-history--input :original)))
        (user-error "Cannot identify the retained question for transformed input"))
      (let ((begin (niwa-transcript-prompt-transform-start)))
        (delete-region begin (next-single-property-change begin 'gptel nil (point-max)))
        (goto-char begin)
        (insert sent)
        (goto-char (point-max))))
    (when (or rebuild niwa-history--input)
      (plist-put info :niwa-dispatch-input niwa-history--input))))

(defun niwa-history--media-id (prompt)
  "Identify the exact user PROMPT including submitted bytes."
  (secure-hash 'sha256 (json-serialize prompt :false-object :json-false)))

(defun niwa-history-stage-media (info prompt media)
  "Keep INFO's submitted PROMPT and MEDIA through a possible size refusal."
  (let ((input (plist-get info :niwa-dispatch-input)))
    (plist-put info :niwa-media-submission
               (list :prompt prompt :id (niwa-history--media-id prompt) :media media
                     :slot (1- (length (niwa-attachment-prompts (plist-get info :data))))
                     :attachments (plist-get info :niwa-attachments)
                     :original (plist-get input :original)
                     :sent (or (plist-get input :sent) (plist-get input :prepared))))))

(defun niwa-history-resume-media (info)
  "Reattach INFO's unsent submission to its retained question after a rebuild."
  (when-let* ((submission (plist-get info :niwa-media-submission)))
    (let* ((input (plist-get info :niwa-dispatch-input))
           (messages (niwa-attachment-prompts (plist-get info :data)))
           (slot (1- (length messages))))
      (unless (and input (equal (plist-get submission :original) (plist-get input :original))
                   (>= slot 0) (equal (plist-get (elt messages slot) :role) "user"))
        (user-error "Cannot identify the retained question for submitted media"))
      (setf (elt messages slot) (plist-get submission :prompt))
      (plist-put input :sent (plist-get submission :sent))
      (plist-put submission :slot slot)
      (niwa-attachment-bind info (plist-get submission :attachments)))))

(defun niwa-history--capture-input (info)
  "Record a changed user variant once at dispatch of INFO."
  (let* ((input (plist-get info :niwa-dispatch-input))
         (submission (plist-get info :niwa-media-submission))
         (retain (and submission (niwa-working-context-buffer-p (current-buffer)))))
    (when submission
      (let ((messages (niwa-attachment-prompts (plist-get info :data)))
            (slot (plist-get submission :slot)))
        (unless (and (<= 0 slot) (< slot (length messages))
                     (equal (plist-get submission :id) (niwa-history--media-id (elt messages slot))))
          (niwa-selection-fail))))
    (when (and input (or retain (plist-get input :sent)))
      (let ((begin (plist-get input :begin)) (end (plist-get input :end))
            (text (or (plist-get input :sent) (plist-get input :prepared))))
        (unless (and (eq (marker-buffer begin) (current-buffer))
                     (equal (buffer-substring-no-properties begin end) (plist-get input :original)))
          (niwa-selection-fail))
        (niwa-selection-dispatch
         begin end text
         (when retain
           (niwa-selection-prompt-images niwa--session (plist-get submission :prompt)
                                         (plist-get submission :media))))))
    (plist-put info :niwa-dispatch-input nil)
    (plist-put info :niwa-media-submission nil)))

(defun niwa-history-note-dispatch (info)
  "Remember INFO's rendered boundary and message count before dispatch."
  (when-let* ((buffer (plist-get info :buffer))
              ((buffer-live-p buffer))
              ((buffer-local-value 'niwa--session buffer))
              (key (niwa-history--message-key (plist-get info :data)))
              (marker (niwa--active-response-marker info buffer)))
    (with-current-buffer buffer (niwa-history--capture-input info))
    (when-let* ((old (plist-get info :niwa-history-start)))
      (set-marker old nil))
    (plist-put info :niwa-history-start (copy-marker marker nil))
    (plist-put info :niwa-history-count
               (length (plist-get (plist-get info :data) key)))))

(defun niwa-history-record-tool-batch (info)
  "Retain INFO's completed provider response beside its rendered text.
The source digest prevents replay after edits or partial context selection."
  (when-let* ((start (plist-get info :niwa-history-start))
              (buffer (marker-buffer start))
              ((buffer-live-p buffer))
              (end (niwa--active-response-marker info buffer))
              ((< start end))
              (key (niwa-history--message-key (plist-get info :data)))
              (messages (plist-get (plist-get info :data) key))
              (count (plist-get info :niwa-history-count))
              ((< count (length messages))))
    (with-current-buffer buffer
      (let* ((inhibit-read-only t)
             (mode major-mode)
             (text (buffer-substring start end))
             (id (plist-get (car (plist-get info :tool-use)) :id))
             (opening (niwa--format-hook-audit-record
                       (list :type 'provider-tool-batch-start :id id)))
             (source (with-temp-buffer
                       (delay-mode-hooks (funcall mode))
                       (insert text)
                       (niwa-transcript-normalize-properties)
                       (niwa-history-source (buffer-string))))
             (record (list :type 'provider-tool-batch :id id
                           :backend (niwa-history--provider (plist-get info :backend))
                           :model (plist-get info :model)
                           :cache gptel-cache
                           :source-length (length source)
                           :opening-length (length opening)
                           :source-hash (niwa-history--prepared-hash source)
                           :messages (cl-subseq messages count)))
             (closing (niwa--format-hook-audit-record record)))
        ;; gptel displays results with modification hooks inhibited.
        (niwa-transcript-source-call-with-change
         start end
         (lambda ()
           (save-excursion
             (goto-char end)
             (insert closing)
             (set-marker end (point))
             (goto-char start)
             (insert opening))))
        (when (niwa-working-context-enabled-p)
          ;; The source digest uses normalized Org roles, even before autosave.
          (niwa-transcript-normalize-properties)
          (niwa-working-context-adopt info end))))
    (set-marker start nil)
    (plist-put info :niwa-history-start nil)))

(defconst niwa-history--meter-pattern
  (rx string-start "[harness] turn " (+ digit) " | context " (+ (any "0-9,"))
      (optional " / " (or "unknown" (+ (any "0-9,")))) " tokens"
      (optional " (" (or "100" (** 1 2 digit)) "% cached)")
      " | total in " (+ (any "0-9,"))
      " (cached " (+ (any "0-9,")) ") out " (+ (any "0-9,"))
      (optional " | $" (+ digit) "." (= 2 digit))
      " | " (+ digit) "." digit " min elapsed" string-end)
  "Only a validated meter line can become a Responses developer message.")

(defun niwa-history-meter-entry (entries)
  "Return the one valid meter in ENTRIES serialized outside the reminder block."
  (let ((case-fold-search nil))
    (cl-find-if (lambda (item)
                  (and (eq (plist-get item :type) 'context-meter)
                       (stringp (plist-get item :body))
                       (string-match-p niwa-history--meter-pattern (plist-get item :body))))
                entries)))

(defun niwa-history-reminder-messages (backend entries)
  "Serialize ENTRIES for both initial injection and replay on BACKEND."
  (let* ((meter (niwa-history-meter-entry entries))
         (ordinary (if meter (remq meter entries) entries))
         (line (plist-get meter :body)))
    (append
     (when ordinary
       (gptel--parse-list
        backend (list (cons 'prompt
                            (mapconcat (lambda (entry)
                                         (format "<system-reminder>\n%s\n</system-reminder>"
                                                 (plist-get entry :body)))
                                       ordinary "\n")))))
     (when line
       (if (and (fboundp 'gptel-openai-responses-p) (gptel-openai-responses-p backend))
           (list (list :type "message" :role "developer"
                       :content (vector (list :type "input_text" :text line))))
         (gptel--parse-list backend (list (cons 'prompt line))))))))

(defun niwa-history--replay-span (span text backend &optional source-only)
  "Return (START END MESSAGES) for a replayable SPAN in TEXT for BACKEND.
With SOURCE-ONLY, validate source boundaries but return no messages.
Offsets are relative to TEXT.  Reject modified or incomplete source spans."
  (let* ((record (plist-get span :record))
         (begin (niwa-transcript--audit-block-start
                 text (plist-get span :start)))
         (end (niwa-transcript--audit-block-end text (plist-get span :end))))
    (unless (eq (get-text-property (plist-get span :start) 'gptel text) 'ignore)
      (pcase (plist-get record :type)
	('injected-reminders
	 (let ((gptel-cache nil))
           (list begin end
                 (unless (get-text-property (plist-get span :start) 'niwa-history-ancestor text)
                   (niwa-history-reminder-messages
                    backend (cl-remove-if #'niwa-context-delivery-state-p
                                          (plist-get record :items)))))))
	('provider-tool-batch
	 (let* ((length (plist-get record :source-length))
		(start (and (natnump length)
                            (niwa-history--source-start text begin length))))
           (when (and start
                      (equal (plist-get record :source-hash)
                             (niwa-history--prepared-hash
                              (niwa-history-source (substring text start begin))))
                      (or source-only
                          (and (equal (plist-get record :backend) (niwa-history--provider backend))
                               (equal (plist-get record :model) gptel-model)
                               (equal (plist-get record :cache) gptel-cache))))
             (let* ((opening-length (plist-get record :opening-length))
                    (opening-start (and (natnump opening-length)
					(- start opening-length))))
               (when (and opening-start (>= opening-start 0)
                          (equal
                           (substring-no-properties text opening-start start)
                           (substring-no-properties
                            (niwa--format-hook-audit-record
                             (list :type 'provider-tool-batch-start
                                   :id (plist-get record :id))))))
		 (list opening-start end
                       (unless source-only
                         (append (copy-tree (plist-get record :messages) t) nil))))))))))))

(defun niwa-history--join-split-results ()
  "Keep edits inside one tool result in the disposable prompt up to point.
Each gptel tool run must start with a call plist, never a result suffix."
  (let ((pos (point-min)))
    (while (< pos (point))
      (let* ((next (next-single-property-change pos 'gptel nil (point)))
             (role (get-text-property pos 'gptel))
             (left (and (> pos (point-min)) (get-text-property (1- pos) 'gptel))))
        (when (and (memq role '(nil ignore)) (eq (car-safe left) 'tool)
                   (< next (point)) (eq left (get-text-property next 'gptel)))
          ;; Repairing the role must not revalidate the original batch.
          (remove-text-properties (1- pos) pos '(niwa-history-fragment nil))
          (if role
              (progn (delete-region pos next) (setq next pos))
            (put-text-property pos next 'gptel left)))
        (setq pos next)))))

(defun niwa-history--user-prompt (backend record)
  "Restore RECORD as a user message on BACKEND without reading user files."
  (let* ((body (plist-get record :text))
         (prompts (gptel--parse-list backend (list body)))
         (prompt (car prompts)) (media (plist-get record :media)))
    (when media
      (unless (and prompt (null (cdr prompts))) (niwa-selection-fail))
      (if (and (fboundp 'gptel-ollama-p) (gptel-ollama-p backend))
          (setcar prompts (plist-put prompt :images (vconcat (mapcar (lambda (item) (plist-get item :data)) media))))
        (plist-put prompt :content (or (niwa-tool-media-user-content backend (plist-get prompt :content) media)
                                       (niwa-selection-fail)))))
    prompts))

(defun niwa-history--parse-buffer-advice (original backend &optional max-entries)
  "Reconstruct retained fragments while ORIGINAL parses ordinary text.
Respect BACKEND and MAX-ENTRIES, and never read beyond the selected context."
  (if (not (or niwa-history--origin (bound-and-true-p niwa--session)))
      (funcall original backend max-entries)
    (when (and niwa-history--projected max-entries) (niwa-selection-fail))
    (when niwa-history--input
      (let ((text (niwa-history--prompt-text)))
        (plist-put niwa-history--input :sent
                   (unless (equal text (plist-get niwa-history--input :prepared)) text))))
    (when niwa-history--origin (niwa-history--join-split-results))
    (let* ((end (point))
           (ordinary (funcall original backend max-entries))
           (begin (point))
           (text (buffer-substring begin end))
           (spans (niwa-transcript-audit-spans text))
           (cursor 0)
           (agent-info (and (gptel-fsm-p niwa-history--origin)
                            (gptel-fsm-info niwa-history--origin)))
           (admitted (niwa-context-delivery-base (niwa-context-delivery-owner (or niwa-history--info agent-info))))
           receipts replays
           fragments)
      (let ((position 0))
	(while (< position (length text))
          (let* ((next (next-single-property-change
			position 'niwa-history-fragment text (length text)))
		 (record (get-text-property position 'niwa-history-fragment text)))
              (when (eq (car-safe record) 'transformed-dispatch)
                (push (list position next (niwa-history--user-prompt backend (cdr record))) replays))
              (when (and (stringp record)
                         (not (text-property-not-all position next 'gptel 'response text)))
                (push (list position next (niwa-working-context-note-messages backend record)) replays))
	      (when (and (consp record)
                       (equal (plist-get record :backend) (niwa-history--provider backend))
                       (equal (plist-get record :model) gptel-model)
                       (equal (plist-get record :cache) gptel-cache)
                       (equal (plist-get record :prepared-hash)
                              (niwa-history--prepared-hash (substring text position next)))
                       (let ((records (niwa-transcript-audit-records
                                       (substring text position next))))
			 (and (cl-find (plist-get record :id) records :test #'equal
                                       :key (lambda (entry)
                                              (and (eq (plist-get entry :type)
                                                       'provider-tool-batch-start)
                                                   (plist-get entry :id))))
                              (cl-find (plist-get record :id) records :test #'equal
                                       :key (lambda (entry)
                                              (and (eq (plist-get entry :type)
                                                       'provider-tool-batch)
                                                   (plist-get entry :id)))))))
              (push (list position next
                          (append (copy-tree (plist-get record :messages) t) nil))
                    replays))
            (setq position next))))
      (dolist (span spans)
	(unless (and niwa-history--origin
                     (eq (plist-get (plist-get span :record) :type) 'provider-tool-batch))
          (when-let* ((replay (niwa-history--replay-span span text backend)))
            (let ((record (plist-get span :record)))
              (when (and admitted (eq (plist-get record :type) 'injected-reminders)
                         (equal (plist-get record :recipient) (plist-get (nth 2 (car admitted)) :recipient))
                         (not (plist-get record :native))
                         (not (get-text-property (plist-get span :start) 'niwa-history-ancestor text)))
                (when (plist-get record :state-prefix) (setq receipts nil))
                (push record receipts)))
            (push replay replays))))
      (dolist (replay (sort replays (lambda (a b) (< (car a) (car b)))))
	(when (>= (car replay) cursor)
          (when (< cursor (car replay))
            (let ((gptel-cache nil))
              (save-restriction
		(narrow-to-region (+ begin cursor) (+ begin (car replay)))
		(goto-char (point-max))
		(push (funcall original backend nil) fragments))))
          (push (nth 2 replay) fragments)
          (setq cursor (nth 1 replay))))
      (if (null fragments)
          ordinary
	(when (< cursor (length text))
          (save-restriction
            (narrow-to-region (+ begin cursor) end)
            (goto-char (point-max))
            (unless (string-blank-p (buffer-substring-no-properties (point-min) (point-max)))
              (push (funcall original backend nil) fragments))))
	(goto-char begin)
        (setq niwa-history--chain
              (and (equal (nreverse receipts) (mapcar (lambda (entry) (nth 2 entry)) admitted)) admitted))
        (niwa-history--cache-messages backend (apply #'append (nreverse fragments)))))))

(defun niwa-history--cache-messages (backend messages)
  "Apply BACKEND's current message-cache annotation to assembled MESSAGES."
  (when-let* ((last (car (last messages))))
    (let* ((content (plist-get last :content))
           (template (car (gptel--parse-list backend (list (cons 'prompt "")))))
           (parts (plist-get template :content))
           (control (and (vectorp parts) (> (length parts) 0)
                         (plist-get (aref parts 0) :cache_control))))
      (when control
        (if (stringp content)
            (plist-put last :content
                       (vector (list :type "text" :text content :cache_control control)))
          (when (and (vectorp content) (> (length content) 0))
            (plist-put (aref content 0) :cache_control control))))))
  messages)

(defun niwa-history--insert-projection (text session)
  "Insert projected TEXT with opaque slots for notes and SESSION prompts."
  (let ((at 0) (end (length text)))
    (while (< at end)
      (let ((next (min (next-single-property-change at 'niwa-selection-note text end)
                       (next-single-property-change at 'niwa-selection-dispatch text end)))
            (note (get-text-property at 'niwa-selection-note text))
            (dispatch (get-text-property at 'niwa-selection-dispatch text)))
        (insert (cond
                 (note (propertize "\n.\n" 'gptel 'response 'niwa-history-fragment
                                   (substring-no-properties (car note))))
                 (dispatch
                  (let ((images (mapcar (lambda (id) (niwa-selection-image session id)) (plist-get dispatch :images))))
                    (propertize "\n.\n" 'niwa-history-fragment
                                (cons 'transformed-dispatch (list :text (plist-get dispatch :text) :media images)))))
                 (t (substring text at next))))
        (setq at next)))))

(defun niwa-history--prepare-text (text original owner bases)
  "Prepare projected TEXT with ORIGINAL for OWNER and BASES in a disposable copy."
  (let ((session niwa--session) (source-tab-width tab-width)
        (ignore-elements (bound-and-true-p gptel-org-ignore-elements)))
    (gptel--with-buffer-copy-internal
     (current-buffer) nil nil
     (lambda ()
       (unwind-protect
           (progn
             (setq-local tab-width source-tab-width gptel-org-ignore-elements ignore-elements)
             (niwa-history--insert-projection text session)
             (when (and (derived-mode-p 'org-mode) (gptel-org--get-topic-start))
               (niwa-selection-fail))
             (niwa-history--prepare original (list (point-max)) owner nil bases))
         (kill-buffer (current-buffer)))))))

(defun niwa-history-serialize (text backend)
  "Serialize selected TEXT for BACKEND as on reopen, without rerunning transforms."
  (unless (string-empty-p text)
    (let ((prompt (niwa-history--prepare-text text #'gptel--create-prompt-buffer nil nil)))
      (unwind-protect
          (with-current-buffer prompt
            (goto-char (point-max))
            (niwa-history--parse-buffer-advice
             (lambda (provider limit)
               ;; The parser may already carry this advice.  Reconstruct only once.
               (let ((niwa-history--origin nil)) (gptel--parse-buffer provider limit)))
             backend))
        (kill-buffer prompt)))))

(defun niwa-history--prepare-buffer-advice (original &rest arguments)
  "Carry validated fragments through ORIGINAL's prompt-buffer projection.
Org removes block headers and unescapes results while copying the transcript.
Temporary properties map the already-validated spans through those edits.
Remove hidden metadata between runs of one tool result in the prompt copy,
so backend parsers read its call metadata once and retain the entire result."
  (if (not (bound-and-true-p niwa--session))
      (apply original arguments)
    (when (and (not (use-region-p)) (niwa-working-context-enabled-p))
      (niwa-transcript-normalize-properties))
    (let* ((owner (and niwa--agent-invocation (niwa-agent-invocation-runtime-fsm niwa--agent-invocation)))
           (bases niwa-context-delivery--bases)
           (end (or (car arguments) (point)))
           (resolved (save-excursion (save-restriction (widen) (niwa-working-context-resolve))))
           ;; A sealed task heading leaves its inherited copy in the sealed prefix.
           (task (car (niwa-transcript-audit-facts 'task)))
           (ancestor (and niwa--agent-invocation (not task)
                          (min end (or (niwa-working-context--begin) end))))
           ;; gptel would drop the sealed prefix; a region or narrowing excludes it anyway.
           (project (or (plist-get resolved :project)
                        (and niwa-selection-sealed (not (use-region-p)) (not (buffer-narrowed-p))))))
      (when (and project (or (use-region-p) (buffer-narrowed-p)
                             (< end (or (plist-get resolved :end) end))
                             (cl-some (lambda (pair) (< (car pair) end (cdr pair)))
                                      (plist-get resolved :dispatches))
                             (bound-and-true-p gptel--num-messages-to-send)
                             (bound-and-true-p gptel-org-branching-context)
                             (and (derived-mode-p 'org-mode)
                                  (save-excursion (goto-char end) (gptel-org--get-topic-start)))))
        (niwa-selection-fail))
      (let ((prompt
             (if (not project)
                 (niwa-history--prepare original arguments owner ancestor bases)
               (let ((text (cond
                            ((plist-get resolved :record) (niwa-selection-project (point-min) end resolved))
                            (ancestor
                             (concat (propertize (niwa-selection-project (point-min) ancestor resolved)
                                                 'niwa-history-ancestor t)
                                     (niwa-selection-project ancestor end resolved)))
                            (task
                             (let ((texts (niwa-selection-project-regions
                                           (list (cons (point-min) end))
                                           (niwa-selection-skip resolved (list (list :start task :end task)))
                                           #'identity)))
                               (concat (propertize (car texts) 'niwa-history-ancestor t)
                                       (apply #'concat (cdr texts)))))
                            (t (niwa-selection-project (point-min) end resolved)))))
                 (niwa-history--prepare-text text original owner bases)))))
        (when project (with-current-buffer prompt (setq-local niwa-history--projected t)))
        (when (and (= end (point-max)) (not (use-region-p)) (not (buffer-narrowed-p)))
          (let* ((begin (max (niwa-session-artifacts-content-start (current-buffer))
                             (niwa-transcript-prompt-transform-start)))
                 (finish (next-single-property-change begin 'gptel nil end)))
            (when (and (< begin finish) (not (get-text-property begin 'gptel)))
              (let ((input (list :begin (copy-marker begin t) :end (copy-marker finish)
                                 :original (buffer-substring-no-properties begin finish))))
                (with-current-buffer prompt
                  (setq-local niwa-history--input (plist-put input :prepared (niwa-history--prompt-text))))))))
        prompt))))

(defun niwa-history--prepare (original arguments owner ancestor-end bases)
  "Run ORIGINAL with ARGUMENTS carrying OWNER, ANCESTOR-END and BASES."
  (let ((buffer (current-buffer))
        (modified (buffer-modified-p))
        (text (buffer-string)) ranges)
      (unwind-protect
          (progn
            (with-silent-modifications
              ;; Org can strip the task drawer. Carry the boundary through its copy.
              (when ancestor-end
                (put-text-property (point-min) ancestor-end 'niwa-history-ancestor t))
              (dolist (span (niwa-transcript-audit-spans text 'provider-tool-batch))
		(when-let* ((replay (niwa-history--replay-span span text gptel-backend)))
                  (let ((start (+ (point-min) (car replay)))
			(end (+ (point-min) (nth 1 replay))))
                    (put-text-property start end 'niwa-history-fragment
                                       (plist-get span :record))
                    (push (cons (copy-marker start) (copy-marker end)) ranges)))))
            (let ((prompt (apply original arguments)))
              (with-current-buffer prompt
		(setq-local niwa-history--origin (or owner t)
                            niwa-context-delivery--bases bases)
		(let ((position (point-min)))
                  (while (< position (point-max))
                    (let ((next (next-single-property-change
                                 position 'gptel nil (point-max)))
                          (previous (and (> position (point-min))
                                         (get-text-property (1- position) 'gptel))))
                      (when (and (eq (car-safe previous) 'tool)
                                 (memq (get-text-property position 'gptel)
                                       '(niwa-hook-audit niwa-render-data)))
                        (while (and (< next (point-max))
                                    (memq (get-text-property next 'gptel)
                                          '(niwa-hook-audit niwa-render-data)))
                          (setq next (next-single-property-change
                                      next 'gptel nil (point-max))))
                        (when (equal previous (get-text-property next 'gptel))
                          (delete-region position next)
                          (setq next position)))
                      (setq position next))))
		(let ((position (point-min)))
                  (while (< position (point-max))
                    (let* ((next (next-single-property-change
                                  position 'niwa-history-fragment nil (point-max)))
                           (record (get-text-property position 'niwa-history-fragment)))
                      (when (and (consp record) (not (eq (car record) 'transformed-dispatch)))
			(put-text-property
			 position next 'niwa-history-fragment
			 (plist-put (copy-sequence record) :prepared-hash
                                    (niwa-history--prepared-hash
                                     (buffer-substring position next)))))
                      (setq position next)))))
              prompt))
	(when (buffer-live-p buffer)
          (with-current-buffer buffer
            (with-silent-modifications
              (when ancestor-end
                (remove-text-properties (point-min) ancestor-end '(niwa-history-ancestor nil)))
              (dolist (range ranges)
		(remove-text-properties (car range) (cdr range)
					'(niwa-history-fragment nil))
		(set-marker (car range) nil)
		(set-marker (cdr range) nil)))
            (set-buffer-modified-p modified))))))

(defun niwa-history-install ()
  "Install retained-history reconstruction at gptel's parsing boundary."
  (advice-add 'gptel--create-prompt-buffer :around #'niwa-history--prepare-buffer-advice)
  (advice-add 'gptel--realize-query :before #'niwa-history--realizing)
  (advice-add 'gptel--request-data :filter-return #'niwa-history--realized)
  (advice-add 'gptel--parse-buffer :around #'niwa-history--parse-buffer-advice))

(defun niwa-history-uninstall ()
  "Remove retained-history reconstruction."
  (advice-remove 'gptel--create-prompt-buffer #'niwa-history--prepare-buffer-advice)
  (advice-remove 'gptel--realize-query #'niwa-history--realizing)
  (advice-remove 'gptel--request-data #'niwa-history--realized)
  (advice-remove 'gptel--parse-buffer #'niwa-history--parse-buffer-advice))

(provide 'niwa-history)
;;; niwa-history.el ends here
