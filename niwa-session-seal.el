;;; niwa-session-seal.el --- Seal settled transcript prefixes -*- lexical-binding: t -*-

;;; Commentary:

;; A long segment keeps growing until compaction rotates it.  Sealing moves
;; the settled prefix of the current segment into immutable parts, so the
;; live buffer and every save hold only the tail.  Parts are never
;; rewritten: the logical transcript is parts followed by the tail, and
;; selection addresses keep counting characters from the segment's start.

;;; Code:

(require 'org)
(require 'niwa-compact-evidence)
(require 'niwa-session-artifacts)
(require 'niwa-transcript-restore)
(require 'niwa-selection)

(eval-when-compile
  (require 'niwa-session-durability))

;; `niwa-execution'
(autoload 'niwa-execution-live-p "niwa-execution")

;; `niwa-working-context'
(autoload 'niwa-working-context-record "niwa-working-context")
(autoload 'niwa-working-context--begin "niwa-working-context")

;; `niwa-compact-evidence'
(autoload 'niwa-compact-evidence-agent-summary-bounds "niwa-compact-evidence")

;; `niwa-engine'
(autoload 'niwa-engine-info "niwa-engine")

;; `gptel-request'
(declare-function gptel-fsm-state "ext:gptel-request" (cl-x) t)

;; `niwa-agents'
(declare-function niwa-agent-invocation-path "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-runtime-fsm "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-runtime-settled-p "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-agent-id "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-parent-data-buffer "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-transcript-relative-path "niwa-agents" (cl-x) t)

;; `niwa-agent-control'
(declare-function niwa-agent-record-conversation-buffer "niwa-agent-control" (cl-x) t)

;; `niwa-compact-estimation'
(autoload 'niwa-compact-estimation-model-visible-chars "niwa-compact-estimation")

;; `niwa-agent-conversation'
(autoload 'niwa-agent-conversation--finish-save "niwa-agent-conversation")
(autoload 'niwa-agent-conversation--freeze-content "niwa-agent-conversation")

;; `niwa-context-delivery'
(autoload 'niwa-context-delivery-retained "niwa-context-delivery")

;; `niwa-shared-conversation'
(autoload 'niwa-shared-conversation-ranges "niwa-shared-conversation")

;; `niwa-tool-render-data'
(autoload 'niwa-tool-render-data-blocks "niwa-tool-render-data")
(autoload 'niwa-tool-render-data-call-range-p "niwa-tool-render-data")
(autoload 'niwa-tool-render-data-executions "niwa-tool-render-data")
(autoload 'niwa-tool-render-data-for-tool "niwa-tool-render-data")

;; `niwa-view'
(declare-function niwa-view-rerender "niwa-view" (&optional buffer))

(defconst niwa-session-seal--tail-properties
  '("NIWA_INHERITED" "NIWA_SEGMENT_TAIL_PROMPTS" "NIWA_SEGMENT_TRUNCATED_TAIL")
  "Drawer properties that describe the segment's leading text.
Only the part holding that text keeps them.")

(defun niwa-session-seal--build (drawer body coding &optional part)
  "Return DRAWER followed by propertized BODY with stable bounds, using CODING.
PART numbers a sealed part; otherwise the result is a tail."
  (with-temp-buffer
    (setq buffer-file-coding-system coding)
    (insert drawer)
    (let ((org-agenda-file-menu-enabled nil))
      (org-mode))
    (if part
        (org-entry-put (point-min) "NIWA_SEALED_PART" (number-to-string part))
      (dolist (name (cons "NIWA_SEALED_PART" niwa-session-seal--tail-properties))
        (org-entry-delete (point-min) name)))
    (goto-char (point-max))
    (insert body)
    (niwa-session-artifacts-stabilize-gptel-bounds)
    (buffer-string)))

(defun niwa-session-seal-split (text coding cut part)
  "Split segment TEXT at body character CUT into sealed PART and its tail.
TEXT carries its `gptel' properties; its drawer bounds may be stale.  CODING
is the transcript's coding system.  Return (PART-TEXT . TAIL-TEXT); both
carry the original drawer, adjusted for what each one holds."
  (with-temp-buffer
    (insert text)
    (let ((org-agenda-file-menu-enabled nil))
      (org-mode))
    (let* ((start (niwa-session-artifacts-content-start (current-buffer)))
           (at (+ start cut))
           (drawer (buffer-substring-no-properties (point-min) start)))
      (unless (and (natnump cut) (< start at (point-max)))
        (error "Invalid seal cut: %s" cut))
      (cons (niwa-session-seal--build drawer (buffer-substring start at) coding part)
            (niwa-session-seal--build drawer (buffer-substring at (point-max)) coding)))))

(defconst niwa-session-seal--cache-bytes (* 8 1024 1024)
  "Decoded part bytes kept for repeated reads.
One part plus its neighbours covers scrolling and a changed selection.")

(defvar niwa-session-seal--cache nil
  "Recently decoded parts as (SHA256 . TEXT), newest first.")

(defvar niwa-session-seal-reads 0
  "Count of sealed part text lookups, cached or not.")

(defun niwa-session-seal--decode (session part)
  "Return the text of SESSION's PART with persisted properties restored."
  (let ((bytes (unless (niwa-sealed-part-text part)
                 (niwa-session-artifacts-read-artifact session (niwa-sealed-part-logical part) t))))
    (with-temp-buffer
      (insert (or (niwa-sealed-part-text part) (decode-coding-string bytes 'utf-8-unix)))
      (let ((org-agenda-file-menu-enabled nil))
        (org-mode))
      (niwa-transcript-restore-properties)
      (unless (equal (niwa-sealed-part-end part)
                     (+ (niwa-sealed-part-begin part)
                        (- (point-max) (niwa-session-artifacts-content-start (current-buffer)))))
        (error "Sealed part %s does not match its range" (niwa-sealed-part-logical part)))
      (buffer-string))))

(defun niwa-session-seal-part-text (session part)
  "Return the text of SESSION's sealed PART with properties.
It is decoded once while cached.  SESSION's publication must hold PART: a
staged copy has none yet."
  ;; Also when cached, so a caller without a session never works by chance.
  (cl-check-type session niwa-session)
  (cl-incf niwa-session-seal-reads)
  (let* ((sha (niwa-sealed-part-sha256 part))
         (entry (or (assoc sha niwa-session-seal--cache)
                    (cons sha (niwa-session-seal--decode session part))))
         (kept (list entry)) (bytes (string-bytes (cdr entry))))
    (when (<= bytes niwa-session-seal--cache-bytes)
      (dolist (other niwa-session-seal--cache)
        (unless (eq other entry)
          (when (<= (cl-incf bytes (string-bytes (cdr other))) niwa-session-seal--cache-bytes)
            (push other kept))))
      (setq niwa-session-seal--cache (nreverse kept)))
    (cdr entry)))

(defun niwa-session-seal-cache-bytes ()
  "Return the bytes held by decoded sealed parts."
  (cl-loop for (_ . text) in niwa-session-seal--cache sum (string-bytes text)))

(defun niwa-session-seal-part-proofs (session part)
  "Return the source proofs of SESSION's sealed PART, reading its index once."
  (or (niwa-sealed-part-proofs part)
      (let ((index (car (read-from-string
                         (decode-coding-string
                          (niwa-session-artifacts-read-artifact session (niwa-sealed-part-index part) t)
                          'utf-8-unix)))))
        (unless (and (vectorp (plist-get index :proofs))
                     (equal (plist-get index :chain) (niwa-sealed-part-chain part)))
          (error "Sealed index %s does not match its part" (niwa-sealed-part-index part)))
        (setf (niwa-sealed-part-proofs part) (plist-get index :proofs)))))

(defun niwa-session-seal--chain (chain proofs)
  "Extend proof CHAIN with PROOFS."
  (let ((print-level nil) (print-length nil))
    (secure-hash 'sha256
                 (prin1-to-string
                  (cons chain (cl-loop for proof across proofs
                                       collect (list (plist-get proof :id) (plist-get proof :role)
                                                     (plist-get proof :digest))))))))

(defun niwa-session-seal--same-text-p (expected actual)
  "Return non-nil if ACTUAL equals EXPECTED, in the same `gptel' role runs.
A restore need not repeat display properties, nor the role of blank text
beside a run or of a tool's hidden render data, which no request reads."
  (cl-flet ((runs (text)
              (let ((at 0) (size (length text)) (text (copy-sequence text)) runs)
                (pcase-dolist (`(,begin ,end . ,_) (niwa-tool-render-data-blocks text))
                  (when (eq 'tool (car-safe (get-text-property begin 'gptel text)))
                    (put-text-property begin end 'gptel 'niwa-render-data text)))
                (while (< at size)
                  (let* ((end (next-single-property-change at 'gptel text size))
                         (run (string-trim (substring-no-properties text at end))))
                    (unless (string-empty-p run)
                      (push (cons (get-text-property at 'gptel text) run) runs))
                    (setq at end)))
                runs)))
    ;; `equal' alone would accept the same characters in another role.
    (and (equal expected actual)
         (or (not (stringp expected)) (equal (runs expected) (runs actual))))))

(defun niwa-session-seal--same-sources-p (expected actual)
  "Return non-nil if ACTUAL sources equal EXPECTED, text properties included."
  (and (= (length expected) (length actual))
       (cl-every (lambda (old new)
                   (and (equal (niwa-selection-proof old) (niwa-selection-proof new))
                        (niwa-session-seal--same-text-p (plist-get old :text) (plist-get new :text))
                        (equal (plist-get old :record) (plist-get new :record))))
                 expected actual)))

(defun niwa-session-seal--projection (record &optional task from)
  "Return the current buffer's body projection with RECORD and its gptel runs.
TASK is a child's owned-history start.  Without RECORD, FROM leaves out
the sealed text before that logical position."
  (let* ((resolved (append (and from (not record) (list :covered from))
                           (niwa-selection-resolve (point-min) (point-max) record nil nil task)))
         (text (niwa-selection-project (point-min) (point-max) resolved)))
    (substring text (- (niwa-session-artifacts-content-start (current-buffer)) (point-min)))))

(defconst niwa-session-seal--facts
  '(receipt project mail guidance deliveries executions shared chars task)
  "`niwa-sealed-frame' slots each index persists.
They serve readers of the whole transcript without reading a part.")

(defconst niwa-session-seal--part-slots '(logical index sha256 begin end count chain)
  "`niwa-sealed-part' slots an index persists for each part.")

(defun niwa-session-seal--plist (type slots object)
  "Return struct OBJECT of TYPE's SLOTS as a keyword plist, as indexes store them."
  (cl-loop for slot in slots
           append (list (intern (format ":%s" slot)) (cl-struct-slot-value type slot object))))

(defun niwa-session-seal--slots (slots plist)
  "Return the keyword arguments for SLOTS read from index PLIST."
  (cl-loop for slot in slots
           for key = (intern (format ":%s" slot))
           append (list key (plist-get plist key))))

(defun niwa-session-seal--row-facts (start end)
  "Return (POSITION . DATA) for each tool row with hidden facts in START..END.
Read in one pass: looking up each row by id would search from the start."
  (cl-loop for (from to data) in (niwa-tool-render-data-blocks (buffer-substring-no-properties start end))
           when (niwa-tool-render-data-call-range-p data (+ start from) (+ start to))
           collect (cons (+ start from) data)))

(defun niwa-session-seal--nested-executions (part at tool-use-id data)
  "Return PART's entries at AT for executions nested in TOOL-USE-ID's DATA."
  (cl-loop for (id) in (niwa-tool-render-data-executions data)
           unless (or (null id) (equal id (plist-get data :execution-id)))
           collect (cl-list* part at (list :type 'nested :tool-use-id tool-use-id :owner nil :execution-id id))))

(defun niwa-session-seal--facts (frame part start end)
  "Return FRAME's facts extended by audit records from START to END, as a plist.
PART numbers the sealed part that will hold them.  Lists are newest first.
A mailbox receipt is (PART . ID).
Execution records and tool rows with an execution keep only (PART LOGICAL
. IDENTITY): their payload can be large, and only explicit lookups need it.
An execution nested in such a row or record has an identity of type `nested'.
Shared-item turn ranges are logical and oldest first."
  (let* ((receipt (niwa-sealed-frame-receipt frame)) (project (niwa-sealed-frame-project frame))
         (logical (let ((base (niwa-selection-base))) (lambda (pos) (+ base (- pos start)))))
         (rows (make-hash-table :test #'equal)) mail guidance deliveries executions)
    (pcase-dolist (`(,_ . ,data) (nreverse (niwa-session-seal--row-facts start end)))
      (puthash (plist-get data :niwa-tool-use-id) data rows))
    (pcase-dolist (`(,kind ,from ,to) (niwa-transcript-segments start end))
      (when-let* (((eq kind 'tool))
                  (id (niwa-transcript--tool-id-in-range from to))
                  (data (gethash id rows)))
        (setq executions (nconc (niwa-session-seal--nested-executions part (funcall logical from) id data)
                                executions))
        (when-let* ((execution (plist-get data :execution-id)))
          (push (cl-list* part (funcall logical from)
                          (list :type 'tool :tool-use-id id :owner nil :execution-id execution))
                executions))))
    (dolist (span (niwa-transcript-audit-buffer-spans nil start end #'niwa-selection-fail))
      (let ((record (plist-get span :record)))
        (pcase (plist-get record :type)
          ('working-context (setq receipt record))
          ((or 'transformed-dispatch 'inherited-note) (setq project t))
          ('mailbox-receipt (push (cons part (plist-get record :id)) mail))
          ('reply-guidance
           (push (list 'reply-guidance (plist-get record :connection) (plist-get record :version))
                 guidance))
          ('native-state-reset (push record deliveries))
          ('injected-reminders
           (push record deliveries)
           (dolist (item (plist-get record :items))
             (when (stringp (plist-get item :body))
               (push (list 'injected-reminders (plist-get item :type)
                           (secure-hash 'sha256 (plist-get item :body)))
                     guidance))))
          ((or 'execution-completion 'execution-archive 'execution-breadcrumb)
           (setq executions
                 (nconc (niwa-session-seal--nested-executions
                         part (funcall logical (plist-get span :start))
                         (plist-get record :tool-use-id) (plist-get record :render-data))
                        executions))
           (push (cl-list* part (funcall logical (plist-get span :start))
                           (niwa-transcript-audit-execution-stub record))
                 executions)))))
    (list :receipt receipt :project project
          :mail (append mail (niwa-sealed-frame-mail frame))
          :guidance (cl-remove-duplicates (append guidance (niwa-sealed-frame-guidance frame))
                                          :key (lambda (fact) (take 2 fact)) :test #'equal :from-end t)
          :deliveries (niwa-context-delivery-retained
                       (append deliveries (niwa-sealed-frame-deliveries frame)))
          :executions (cl-remove-duplicates
                       (append (cl-sort executions #'> :key #'cadr) (niwa-sealed-frame-executions frame))
                       :key #'cddr :test #'equal :from-end t)
          :shared (append (niwa-sealed-frame-shared frame)
                          (cl-loop for range in (niwa-shared-conversation-ranges)
                                   when (< (plist-get range :start) end)
                                   collect (list :start (funcall logical (plist-get range :start))
                                                 :end (funcall logical (plist-get range :end))
                                                 :shared (plist-get range :shared))))
          :chars (+ (or (niwa-sealed-frame-chars frame) 0)
                    (save-restriction
                      (narrow-to-region start end)
                      (niwa-compact-estimation-model-visible-chars))))))

(defun niwa-session-seal-records (predicate)
  "Return the current transcript's sealed execution records, newest first.
Include the newest record of each identity satisfying PREDICATE, reading
only the parts that hold one."
  (cl-loop with parts = (niwa-sealed-frame-parts niwa-selection-sealed)
           for (part _ . stub) in (niwa-sealed-frame-executions niwa-selection-sealed)
           when (and (not (memq (plist-get stub :type) '(tool nested))) (funcall predicate stub))
           collect (cl-find stub (reverse (niwa-transcript-audit-records
                                           (niwa-session-seal-part-text niwa--session (nth (1- part) parts))
                                           (plist-get stub :type)))
                            :key #'niwa-transcript-audit-execution-stub :test #'equal)))

(defun niwa-session-seal-render-data (tool-use-id)
  "Return sealed TOOL-USE-ID's execution render data, or nil.
Like an uncut lookup, its row wins over the newest completion or archive
record.  Read only the part holding it, and none for an unsealed id."
  (cl-flet ((sealed (type) (cl-find-if (lambda (entry)
                                         (and (eq (plist-get (cddr entry) :type) type)
                                              (equal tool-use-id (plist-get (cddr entry) :tool-use-id))))
                                       (niwa-sealed-frame-executions niwa-selection-sealed))))
    (if-let* ((row (sealed 'tool)))
        (let ((text (niwa-session-seal-part-text
                     niwa--session (nth (1- (car row)) (niwa-sealed-frame-parts niwa-selection-sealed)))))
          (with-temp-buffer
            (insert text)
            (niwa-tool-render-data-for-tool (current-buffer) tool-use-id)))
      (when-let* ((type (cl-find-if #'sealed '(execution-completion execution-archive))))
        (plist-get (car (niwa-session-seal-records
                         (lambda (stub) (and (eq (plist-get stub :type) type)
                                             (equal tool-use-id (plist-get stub :tool-use-id))))))
                   :render-data)))))

(defun niwa-session-seal-tool-use-ids (&optional shared until)
  "Return ids a rotation archives from the current sealed prefix, oldest first.
Like `niwa-compact-evidence-archived-tool-use-ids' over the uncut history:
tool rows with an execution and execution archive records.  Leave out those
in shared-item turns unless SHARED, and those from logical UNTIL on.  Read
no part."
  (let ((isolated (unless shared (niwa-sealed-frame-shared niwa-selection-sealed))))
    (delete-dups
     (cl-loop for (_ at . stub) in (reverse (niwa-sealed-frame-executions niwa-selection-sealed))
              when (and (memq (plist-get stub :type) '(tool execution-archive))
                        (or (not until) (< at until))
                        (not (cl-some (lambda (range) (and (<= (plist-get range :start) at)
                                                           (< at (plist-get range :end))))
                                      isolated)))
              collect (plist-get stub :tool-use-id)))))

(defun niwa-session-seal-text (begin end)
  "Return the current transcript's text from logical BEGIN to END.
Read only the sealed parts it overlaps."
  (let ((base (niwa-selection-base)) (start (niwa-session-artifacts-content-start (current-buffer))))
    (concat
     (mapconcat
      (lambda (part)
        (let ((from (max begin (niwa-sealed-part-begin part))) (to (min end (niwa-sealed-part-end part))))
          (if (>= from to) ""
            (let ((text (niwa-session-seal-part-text niwa--session part)))
              (with-temp-buffer
                (insert text)
                (let ((offset (- (niwa-session-artifacts-content-start (current-buffer))
                                 (niwa-sealed-part-begin part))))
                  (buffer-substring (+ offset from) (+ offset to))))))))
      (niwa-selection-sealed-parts) "")
     (if (<= end base) ""
       (buffer-substring (+ start (max 0 (- begin base))) (+ start (- end base)))))))

(defun niwa-session-seal-prepare (segment cut record &optional task)
  "Prepare sealing the current transcript before buffer position CUT.
SEGMENT names the transcript as `niwa-session-artifacts-part-name' does and
RECORD is its current receipt or nil.  TASK is a child's owned-history
start, its task heading until that is sealed.
CUT moves back to the start of the dialogue source holding it.  Return
\(:cut POSITION :part TEXT :tail TEXT :entry PART :frame FRAME), or a string
naming why the tail would not reproduce the uncut sources and projection."
  (save-restriction
    (widen)
    (let* ((frame (or niwa-selection-sealed (niwa-sealed-frame-create))) (session niwa--session)
           (start (niwa-session-artifacts-content-start (current-buffer)))
           (base (niwa-selection-base)) (previous (niwa-sealed-frame-count frame))
           (number (1+ (length (niwa-sealed-frame-parts frame))))
           (sources (niwa-selection--sources (niwa-selection-groups (point-min) (point-max))
                                             (point-min) (point-max) task))
           (logical (+ base (- cut start)))
           (sealed (cl-count-if (lambda (source) (<= (plist-get source :end) logical)) sources))
           ;; A prompt can start inside its source's leading whitespace.
           (logical (if (< sealed (length sources))
                        (min logical (plist-get (aref sources sealed) :begin))
                      logical))
           (cut (+ start (- logical base)))
           (proofs (cl-map 'vector #'niwa-selection-proof (seq-take sources sealed)))
           (split (niwa-session-seal-split
                   (buffer-substring (point-min) (point-max))
                   buffer-file-coding-system (- cut start) number))
           ;; Earlier parts are the same immutable files on both sides; reading
           ;; them again would make each seal dearer than the last.
           (expected (list (niwa-session-seal--projection nil task base)
                           (and record (niwa-session-seal--projection record task))))
           (sealed-task (or (niwa-sealed-frame-task frame)
                            (and task (< task cut)
                                 (cons (+ base (- task start)) (get-text-property task 'niwa-agent-task))))))
      (let* ((last (car (last (niwa-sealed-frame-parts frame))))
             (chain (niwa-session-seal--chain (and last (niwa-sealed-part-chain last)) proofs))
             (entry (niwa-sealed-part-create
                     :logical (niwa-session-artifacts-part-name segment number)
                     :index (niwa-session-artifacts-part-name segment number t)
                     :sha256 (secure-hash 'sha256 (encode-coding-string (car split) 'utf-8-unix))
                     :begin base :end logical :count (+ previous sealed) :chain chain
                     :proofs proofs :text (car split)))
             (next (apply #'niwa-sealed-frame-create
                          :base logical :count (+ previous sealed)
                          :parts (append (niwa-sealed-frame-parts frame) (list entry))
                          :task sealed-task
                          (niwa-session-seal--facts frame number start cut))))
        (with-temp-buffer
          (insert (cdr split))
          (let ((org-agenda-file-menu-enabled nil))
            (org-mode))
          (niwa-transcript-restore-properties)
          (setq-local niwa--session session niwa-selection-sealed next)
          ;; The tail of a sealed task holds only owned history.
          (let* ((tail-task (and task (point-min)))
                 (tail (niwa-selection--sources (niwa-selection-groups (point-min) (point-max))
                                                (point-min) (point-max) tail-task)))
            (cond
             ((and task (not sealed-task)) "the cut precedes the agent task")
             ((not (niwa-session-seal--same-sources-p (seq-drop sources sealed) tail))
              "tail sources differ from the uncut suffix")
             ((not (cl-every #'niwa-session-seal--same-text-p
                             expected (list (niwa-session-seal--projection nil tail-task base)
                                            (and record (niwa-session-seal--projection record tail-task)))))
              "projection differs from the uncut transcript")
             (t (setf (niwa-sealed-part-text entry) nil)
                (list :cut cut :part (car split) :tail (cdr split) :entry entry :frame next)))))))))

;;; Sealing a settled turn

(defconst niwa-session-seal-threshold (* 512 1024)
  "Encoded tail bytes after which a settled turn seals its prefix.
Each seal costs time in proportion to the tail it cuts, and each save in
proportion to the tail it leaves.")

(defconst niwa-session-seal--live-bytes (* 128 1024)
  "Encoded bytes that a cut inside a child's turn leaves live, if it can.")

(defconst niwa-session-seal--no-turn "no settled turn precedes the preserved tail"
  "Skip reason while a chat is too short to hold anything but its tail.")

(defvar-local niwa-session-seal--skipped nil
  "Consecutive skipped seals as (COUNT . REASONS-ALREADY-REPORTED).")

(defvar-local niwa-session-seal--refused nil
  "(CUT . REASON) for the last cut whose projection check refused the seal.
Checking costs a full projection, so the same cut is not checked again;
a settled turn moves the cut.")

(defvar-local niwa-session-seal--blocked nil
  "(ID . MARKER) of the running execution that left the last seal no cut.
Until it settles or its row at MARKER leaves the tail, looking again cannot
find a cut.")

(defvar-local niwa-session-seal--pending nil
  "The seal whose publication went pending, until reconciled.
A plist of its part's :part logical name and :sha256, and the prefix :text,
:frame, prompt :index and :modified flag from before it.  For a compacted
child, :part is its archive, :text its whole tail, :end the marker after the
compacted transcript and :settle a function to call with nil after restoring.")

(defun niwa-session-seal--skip (session reason)
  "Record that SESSION's current buffer kept its prefix for REASON; return nil.
Every skip reaches telemetry with its run length, and each new reason is
reported once, so a seal that never succeeds cannot stay silent.  A short
chat with large turns is normal, so that reason waits for a second skip."
  (let ((count (1+ (or (car niwa-session-seal--skipped) 0)))
        (reported (cdr niwa-session-seal--skipped)))
    (niwa-telemetry-record session 'transcript-seal-skipped :reason reason :consecutive count)
    (unless (or (member reason reported)
                (and (= count 1) (equal reason niwa-session-seal--no-turn)))
      (push reason reported)
      (niwa-diagnostic-message (niwa-diagnostic-scope session)
                               "Transcript stays unsealed (%d attempts): %s" count reason))
    (setq niwa-session-seal--skipped (cons count reported))
    nil))

(defun niwa-session-seal--index-text (entry frame)
  "Return the index of sealed ENTRY, carrying FRAME's cumulative facts."
  (let ((print-level nil) (print-length nil))
    (prin1-to-string
     (append (list :version 1 :proofs (niwa-sealed-part-proofs entry) :chain (niwa-sealed-part-chain entry)
                   :count (niwa-sealed-frame-count frame)
                   :parts (mapcar (apply-partially #'niwa-session-seal--plist
                                                   'niwa-sealed-part niwa-session-seal--part-slots)
                                  (niwa-sealed-frame-parts frame)))
             (niwa-session-seal--plist 'niwa-sealed-frame niwa-session-seal--facts frame)))))

(defun niwa-session-seal-frame (session segment parts)
  "Return the frame of SEGMENT's first PARTS sealed parts in SESSION, or nil.
SEGMENT is as for `niwa-session-artifacts-part-name'.
Read only the newest kept part's index; older parts load on demand."
  (when (> parts 0)
    (let* ((index (car (read-from-string
                        (decode-coding-string
                         (niwa-session-artifacts-read-artifact
                          session (niwa-session-artifacts-part-name segment parts t) t)
                         'utf-8-unix))))
           (kept (plist-get index :parts)))
      (unless (= (length kept) parts)
        (error "Sealed index %d of %s does not list its parts" parts segment))
      (apply #'niwa-sealed-frame-create
             :base (plist-get (car (last kept)) :end) :count (plist-get index :count)
             :parts (mapcar (lambda (part)
                              (apply #'niwa-sealed-part-create
                                     (niwa-session-seal--slots niwa-session-seal--part-slots part)))
                            kept)
             (niwa-session-seal--slots niwa-session-seal--facts index)))))

(defun niwa-session-seal--tail-name (segment exists)
  "Return the logical name of SEGMENT's tail.
A child epoch's tail is its archive once EXISTS returns non-nil for that name."
  (if (not (consp segment))
      (file-name-nondirectory (niwa-session-artifacts-segment-path "" segment))
    (let ((archive (format "%s.compact-%04d.chat.org"
                           (string-remove-suffix ".chat.org" (car segment)) (cdr segment))))
      (if (funcall exists archive) archive (car segment)))))

(defun niwa-session-seal-segment-frame (session segment)
  "Return the frame of all SEGMENT's sealed parts in SESSION's head, or nil."
  (niwa-session-seal-frame
   session segment
   (or (cl-loop for (name . _) in (plist-get (niwa-session-publication session) :artifacts)
                for number = (niwa-session-artifacts-part-number name)
                when (equal (car number) segment) maximize (cdr number))
       0)))

(defun niwa-session-seal-execution-ids (frame)
  "Return the ids of the executions sealed in FRAME, reading no part.
None is awaited, as no cut passes a running one the transcript owns.  A nil
FRAME seals none."
  (cl-loop for (_ _ . stub) in (and frame (niwa-sealed-frame-executions frame))
           when (plist-get stub :execution-id) collect it))

(defun niwa-session-seal-executions (start end)
  "Return (POSITION ID . STATE) for each execution named from START to END.
Rows and execution records name them, with STATE and nested calls as in
`niwa-tool-render-data-executions'.  A row that polled an execution keeps
the state it saw, so only all of an id's entries together tell if it runs."
  (cl-flet ((entries (at data)
              (mapcar (lambda (execution) (cons at execution)) (niwa-tool-render-data-executions data))))
    (nconc
     (cl-loop for (at . data) in (niwa-session-seal--row-facts start end)
              nconc (entries at data))
     (cl-loop for span in (niwa-transcript-audit-buffer-spans nil start end)
              for record = (plist-get span :record)
              nconc (pcase (plist-get record :type)
                      ((or 'execution-archive 'execution-completion)
                       (entries (plist-get span :start) (plist-get record :render-data)))
                      ;; Written only for a finished execution.
                      ('execution-breadcrumb
                       (list (cl-list* (plist-get span :start) (plist-get record :execution-id) 'settled))))))))

(defun niwa-session-seal-restore (session &optional segment)
  "Install SEGMENT's sealed frame from SESSION's published head.
SEGMENT defaults to the current root segment; a child's is its
\(CONVERSATION . EPOCH)."
  (let* ((segment (or segment (niwa-session-current-segment session)))
         (artifacts (plist-get (niwa-session-publication session) :artifacts))
         (tail (cdr (assoc (niwa-session-seal--tail-name segment (lambda (name) (assoc name artifacts)))
                           artifacts)))
         (frame (niwa-session-seal-segment-frame session segment))
         (last (and frame (car (last (niwa-sealed-frame-parts frame))))))
    (unless (or (null frame)
                (and (eql (plist-get (plist-get tail :range) :begin) (niwa-sealed-frame-base frame))
                     (equal (niwa-sealed-part-sha256 last)
                            (plist-get (cdr (assoc (niwa-sealed-part-logical last) artifacts)) :sha256))))
      (error "Sealed index of %s does not match the published head" segment))
    (setq-local niwa-selection-sealed frame)))

(defun niwa-session-seal-begins (directory)
  "Return an alist of sealed transcripts' logical offsets staged in DIRECTORY.
Each transcript's newest staged index gives its parts' offsets, and its
tail starts where the last part ends.  Child epochs are staged in agents/."
  (let ((agents (expand-file-name "agents" directory)) begins)
    (dolist (path (append (directory-files directory t "\\`segment-[0-9]+\\.p[0-9]+\\.index\\.eld\\'")
                          (and (file-directory-p agents)
                               (directory-files agents t "\\.e[0-9]+p[0-9]+\\.index\\.eld\\'"))))
      (let ((parts (plist-get (car (read-from-string
                                    (with-temp-buffer
                                      (let ((coding-system-for-read 'utf-8-unix))
                                        (insert-file-contents path))
                                      (buffer-string))))
                              :parts)))
        (dolist (part parts)
          (push (cons (plist-get part :logical) (plist-get part :begin)) begins))
        (push (cons (niwa-session-seal--tail-name
                     (car (niwa-session-artifacts-part-number (plist-get (car parts) :logical)))
                     (lambda (name) (file-exists-p (expand-file-name name directory))))
                    (plist-get (car (last parts)) :end))
              begins)))
    begins))

(defun niwa-session-seal-unawaited-executions (executions)
  "Return a hash table of ids the current transcript need not wait for.
EXECUTIONS are its body's, as from `niwa-session-seal-executions'.  Those are
the ones a row or record says settled, the sealed ones, and in a child two
more kinds.  Those named before its own task are its parent's, whose copied
row never changes.  Those this Emacs does not run ended with an earlier one,
and only the root transcript gets its lost executions repaired."
  (let ((ids (make-hash-table :test #'equal)) (own (or (niwa-working-context--begin) (point-min))))
    (dolist (id (niwa-session-seal-execution-ids niwa-selection-sealed))
      (puthash id t ids))
    (pcase-dolist (`(,at ,id . ,state) executions)
      (when (and id (or (eq state 'settled) (< at own)
                         (and (eq state 'live) (bound-and-true-p niwa--agent-invocation)
                              (not (niwa-execution-live-p niwa--session id)))))
        (puthash id t ids)))
    ids))

(defun niwa-session-seal--live-limit (start end)
  "Return (POSITION . ID) of the first execution from START to END that runs.
A late completion rewrites the row, or a reopen marks it lost, so it must
stay in the tail until then.  A nested call's row is not rewritten but gets
a record, and a poll's row never changes, so
`niwa-session-seal-unawaited-executions' judges all entries of an id together.
An agent's start row need not stay: its current status is saved separately."
  (let* ((executions (niwa-session-seal-executions start (point-max)))
         (unawaited (niwa-session-seal-unawaited-executions executions)) first)
    (pcase-dolist (`(,at ,id . ,state) executions)
      (when (and (eq state 'live) (not (gethash id unawaited)) (or (null first) (< at (car first))))
        (setq first (cons at id))))
    (and first (< (car first) end) first)))

(defun niwa-session-seal--blocked-p (session)
  "Return non-nil while the execution that left SESSION's buffer no cut runs."
  (pcase-let ((`(,id . ,at) niwa-session-seal--blocked))
    (and id
         ;; Text removed by a rotation leaves its marker at the body's start.
         (< (niwa-session-artifacts-content-start (current-buffer)) at)
         (niwa-execution-live-p session id))))

(defconst niwa-session-seal--running "a running execution precedes every settled prompt"
  "Reason for a seal without a cut before a running execution.")

(defun niwa-session-seal--batch-cut (start limits)
  "Return the newest end of a tool batch after START that may begin the tail.
Leave `niwa-session-seal--live-bytes' live, or else at least the last
batch, and never pass one of LIMITS.  Return nil without such an end."
  (let* ((room (- (position-bytes (point-max)) niwa-session-seal--live-bytes))
         (ends (cl-loop for ((_ _ finish) next) on (niwa-selection-groups start (point-max))
                        while (and next (cl-every (lambda (limit) (<= (+ start finish) limit)) limits))
                        collect (+ start finish))))
    (or (cl-find-if (lambda (end) (<= (position-bytes end) room)) ends :from-end t)
        (car (last ends)))))

(defun niwa-session-seal--cut (buffer &optional after)
  "Return the position in BUFFER that may begin its tail, or a reason.
The tail keeps the turns compaction preserves verbatim, at least one.  When
that leaves a child over the threshold, the cut moves on to a batch end.
Prompts up to AFTER, a child's inherited copy, task and summary, are sealed."
  (with-current-buffer buffer
    (let* ((start (niwa-session-artifacts-content-start buffer))
           (child (bound-and-true-p niwa--agent-invocation))
           (edit (and child (plist-get (plist-get (niwa-engine-info child) :niwa-replacement-audit)
                                       :edit)))
           (inherited (string-to-number
                       (or (org-entry-get (point-min) "NIWA_SEGMENT_TAIL_PROMPTS") "0")))
           (prompts (niwa-session-artifacts-collect-prompts buffer 1))
           (owned (if after
                      (cl-remove-if (lambda (prompt) (<= (plist-get prompt :pos) after)) prompts)
                    (nthcdr inherited prompts)))
           ;; A seal holds at least one owned prompt, so the prompt index can
           ;; number the tail after its sealed entries.
           (starts (cl-loop for prompt in (cdr (butlast owned (1- (max 1 niwa-compact-evidence-tail-turns))))
                            collect (plist-get prompt :pos)))
           (newest (car (last starts)))
           (limit (and (or newest child)
                       (niwa-session-seal--live-limit start (if child (point-max) newest))))
           (cut (car (last (if limit (cl-remove-if (lambda (at) (> at (car limit))) starts) starts))))
           (cut (or (and child
                         (>= (- (position-bytes (point-max)) (position-bytes (or cut start)))
                             niwa-session-seal-threshold)
                         (niwa-session-seal--batch-cut
                          (or cut after start)
                          (delq nil (list (car limit)
                                          ;; Claude's row for an edit goes there later.
                                          (and edit (not (plist-get edit :shown))
                                               (plist-get edit :marker))))))
                    cut)))
      (setq niwa-session-seal--blocked
            (and limit (not cut) (cons (cdr limit) (copy-marker (car limit)))))
      (cond (cut) (limit niwa-session-seal--running)
            (t niwa-session-seal--no-turn)))))

(defun niwa-session-seal--held-p (invocation)
  "Return non-nil while INVOCATION's running turn needs its transcript uncut.
Its running tools and a staged edit go on from the text they started with."
  (and invocation
       (not (niwa-agent-invocation-runtime-settled-p invocation))
       (if-let* ((fsm (niwa-agent-invocation-runtime-fsm invocation)))
           (not (memq (gptel-fsm-state fsm) '(WAIT TYPE MRETRY)))
         (let* ((info (niwa-engine-info invocation)) (busy (plist-get info :niwa-acp-busy-p)))
           (or (and busy (funcall busy)) (plist-get info :niwa-native-edit))))))

(defun niwa-session-seal-turn (session buffer &optional invocation)
  "Seal SESSION's BUFFER prefix after a save of an oversized tail.
INVOCATION owns BUFFER when it is a retained child's transcript, whose turn
may still run.
Return the new part's logical name, or nil when nothing was sealed."
  (with-current-buffer buffer
    (save-restriction
      (widen)
      (when (and (niwa-session-save-path session) buffer-file-name
                 (eq invocation (bound-and-true-p niwa--agent-invocation))
                 ;; The internal representation is UTF-8 for every character a
                 ;; transcript can hold, so this is the encoded size.
                 (>= (1- (position-bytes (point-max))) niwa-session-seal-threshold)
                 (not (niwa-session-seal--held-p invocation)))
        (let* ((tick (buffer-modified-tick))
               (task (and invocation (niwa-working-context--begin)))
               (cut (cond ((or (niwa-session-pending-publication session)
                               (and (not invocation) (bound-and-true-p niwa--current-request)))
                           "the session is busy")
                          ((niwa-session-seal--blocked-p session) niwa-session-seal--running)
                          ((and invocation (not task)) "the agent task heading is missing")
                          (t (niwa-session-seal--cut
                              buffer
                              (and task (not (niwa-transcript-audit-facts 'task))
                                   (or (plist-get (niwa-compact-evidence-agent-summary-bounds) :end) task))))))
               (plan (cond
                      ((stringp cut) cut)
                      ((and niwa-session-seal--refused
                            (eql cut (marker-position (car niwa-session-seal--refused))))
                       (cdr niwa-session-seal--refused))
                      (t
                       (let ((plan (niwa-session-seal-prepare
                                    (if invocation
                                        (niwa-selection-identity
                                         (niwa-agent-invocation-transcript-relative-path invocation)
                                         (mapcar #'car (plist-get (niwa-session-publication session) :artifacts)))
                                      (niwa-session-current-segment session))
                                    cut (niwa-working-context-record) task)))
                         (when (stringp plan)
                           (setq niwa-session-seal--refused (cons (copy-marker cut) plan)))
                         plan)))))
          (if (stringp plan) (niwa-session-seal--skip session plan)
            (niwa-session-durability-with-transaction
             (niwa-session-artifacts-assert-mutation-authority session buffer)
             (niwa-session-artifacts-call-with-checkpoint
              session
              (lambda ()
                (niwa-session-seal--commit
                 session buffer (plist-put plan :tick tick)
                 (niwa-session-artifacts--acknowledged-mail session) invocation))))))))))

(defun niwa-session-seal-settled (session buffer &optional invocation)
  "Seal SESSION's BUFFER for INVOCATION like `niwa-session-seal-turn'.
A failure is reported as a skipped seal and never reaches the caller."
  (condition-case err
      (niwa-session-seal-turn session buffer invocation)
    ;; A pending publication retries the seal batch itself.
    (error (unless (niwa-session-pending-publication session)
             (with-current-buffer buffer
               (niwa-session-seal--skip session (error-message-string err)))))))

(defun niwa-session-seal-child (invocation)
  "Seal INVOCATION's transcript prefix when its tail is oversized.
A failure is reported as a skipped seal and never reaches the turn."
  (when-let* ((session (niwa-agent-invocation-parent-session invocation))
              (buffer (niwa-agent-invocation-buffer invocation))
              ((buffer-live-p buffer))
              ((niwa-agent-invocation-transcript-relative-path invocation))
              ((niwa-session-codec-portable-authority-p session)))
    (niwa-session-seal-settled session buffer invocation)))

(defun niwa-session-seal--commit (session buffer plan acknowledged &optional invocation)
  "Publish sealing PLAN for SESSION's BUFFER as one batch with ACKNOWLEDGED mail.
INVOCATION owns BUFFER when it is a retained child's transcript.
PLAN's :tick is the buffer's modification tick before PLAN was prepared;
any change since, including text properties, makes PLAN stale.
The live buffer drops the sealed prefix before publication, so a pending
batch retries the exact state in memory; any other failure restores it."
  (with-current-buffer buffer
    (let* ((frame niwa-selection-sealed)
           (cut (plist-get plan :cut)) (tail (plist-get plan :tail)) (entry (plist-get plan :entry))
           (old (buffer-substring (point-min) cut)) (modified (buffer-modified-p))
           (dir (niwa-session-save-path session)) (coding buffer-file-coding-system)
           (drawer (substring tail 0 (- (length tail) (- (point-max) cut))))
           (root (if invocation
                     (or (niwa-session-root-buffer session)
                         (niwa-agent-invocation-parent-data-buffer invocation))
                   buffer))
           ;; The view's rows in the prefix lose their source with it.
           (rebase (and (fboundp 'niwa-view-render-sealing) (niwa-view-render-sealing buffer)))
           checkpoint applied committed index)
      (condition-case err
          (progn
            (niwa-session-artifacts-refresh-visited-file-modtime-or-error)
            (unless (and (= (plist-get plan :tick) (buffer-modified-tick))
                         ;; Staging an edit changes no text.
                         (not (niwa-session-seal--held-p invocation)))
              (error "Transcript changed while sealing; retry"))
            (unless invocation
              (setq checkpoint (niwa-session-checkpoint-capture session "/root" nil acknowledged)))
            (let ((inhibit-read-only t) (buffer-undo-list t))
              (setq applied t)
              ;; Markers in the prefix collapse to the body's start.
              (goto-char (point-min))
              (insert drawer)
              (delete-region (point) (+ (length drawer) cut)))
            (unless (eq buffer-undo-list t) (setq buffer-undo-list nil))
            (unless (niwa-session-seal--same-text-p tail (buffer-string))
              (error "Sealed tail does not reproduce the transcript"))
            (setq-local niwa-selection-sealed (plist-get plan :frame))
            (when invocation
              ;; The task heading left the tail; its part keeps the mark.
              (niwa-session-persistence-update-transcript-entry
               session (niwa-agent-invocation-agent-id invocation) (list :task-offset nil))
              (setq checkpoint (niwa-session-checkpoint-capture
                                session (niwa-agent-invocation-path invocation) nil acknowledged)))
            ;; Sealed prompts keep positions in the part's own buffer.  The
            ;; prompt index and the checkpoint's root fields are the root's.
            (unless invocation
              (setq index (niwa-prompt-index-seal session (niwa-sealed-part-logical entry) cut
                                                  (- (1+ (length (plist-get plan :part))) cut)))
              (niwa-session-artifacts-update-prompt-index session buffer)
              (setq checkpoint (niwa-session-checkpoint-with-root
                                checkpoint (niwa-session-artifacts--live-sidecar session buffer))))
            (let ((inhibit-quit t) (frozen (buffer-chars-modified-tick)))
              (niwa-session-publication-publish
               session
               (list (list :path (expand-file-name (niwa-sealed-part-logical entry) dir)
                           :content (plist-get plan :part) :coding coding :begin (niwa-sealed-part-begin entry))
                     (list :path (expand-file-name (niwa-sealed-part-index entry) dir)
                           :content (niwa-session-seal--index-text entry (plist-get plan :frame)))
                     (list :path buffer-file-name :content tail :coding coding :begin (niwa-sealed-part-end entry))
                     (niwa-session-artifacts--sidecar-artifact session root checkpoint))
               t)
              (setq committed t)
              (if invocation (set-visited-file-modtime 0)
                (niwa-session-artifacts--set-visited-segment-file buffer-file-name frozen))
              (set-buffer-modified-p (or modified (/= frozen (buffer-chars-modified-tick)))))
            (setq niwa-session-seal--skipped nil niwa-session-seal--refused nil)
            (niwa-telemetry-record session 'transcript-sealed :part (niwa-sealed-part-logical entry)
                                   :bytes (string-bytes (plist-get plan :part)))
            (when (and (not invocation) (fboundp 'niwa-collaboration-notify-history-changed))
              (niwa-collaboration-notify-history-changed buffer))
            (when rebase (funcall rebase))
            (niwa-sealed-part-logical entry))
        ((error quit)
         (let ((inhibit-quit t))
           (cond
            (committed)
            ((and checkpoint (niwa-session-publication-pending-checkpoint-p session checkpoint))
             ;; `niwa-session-seal-reconcile' keeps it if the batch lands.
             (setq niwa-session-seal--pending
                   (list :part (niwa-sealed-part-logical entry) :sha256 (niwa-sealed-part-sha256 entry)
                         :text old :frame frame :index index :modified modified)))
            (t
             (when applied (niwa-session-seal--unseal old frame modified))
             (when index (setf (niwa-session-prompt-index session) index))
             (niwa-session-publication-discard-rolled-back session))))
         (when rebase (funcall rebase (not applied)))
         (signal (car err) (cdr err)))))))

(defun niwa-session-seal--unseal (old frame modified &optional end)
  "Put sealed prefix OLD back before the current buffer's tail body.
With END, OLD instead replaces the text before END, a compacted transcript.
Reinstall the sealed FRAME and the MODIFIED flag from before the seal, and
a child's task heading offset."
  (let ((inhibit-read-only t) (buffer-undo-list t))
    (delete-region (point-min) (or end (niwa-session-artifacts-content-start (current-buffer))))
    (goto-char (point-min))
    (insert old))
  (setq-local niwa-selection-sealed frame)
  (set-buffer-modified-p modified)
  (when-let* ((invocation (bound-and-true-p niwa--agent-invocation)))
    (niwa-session-persistence-update-transcript-entry
     (niwa-agent-invocation-parent-session invocation) (niwa-agent-invocation-agent-id invocation)
     (list :task-offset (niwa-agent-conversation-task-offset invocation)))))

(defun niwa-session-seal-archive-child (session invocation archive rewrite settle)
  "Compact retained INVOCATION's sealed epoch, archiving its tail at ARCHIVE.
REWRITE replaces the current buffer with the compacted transcript.  One
SESSION batch moves the tail to ARCHIVE after its parts and publishes the
rewritten transcript as the next epoch, so every head can be replayed.
Call SETTLE with t once the rewritten buffer is committed or pending, then
with `archived' once the batch is published, now or on a later retry.  Call
it with nil after restoring the tail, also when a pending batch is abandoned."
  (let* ((frame niwa-selection-sealed) (old (buffer-string)) (modified (buffer-modified-p))
         (buffer (current-buffer)) (end (make-marker)) checkpoint committed)
    (niwa-session-durability-with-transaction
      (niwa-session-artifacts-assert-mutation-authority session buffer)
      (niwa-session-artifacts-call-with-checkpoint
       session
       (lambda ()
         (condition-case err
             (let ((acknowledged (niwa-session-artifacts--acknowledged-mail session)) frozen)
               (kill-local-variable 'niwa-selection-sealed)
               (funcall rewrite)
               (setq frozen (niwa-agent-conversation--freeze-content invocation session)
                     checkpoint (niwa-session-checkpoint-capture
                                 session (niwa-agent-invocation-path invocation) nil acknowledged))
               (set-marker end (point-max))
               (let ((inhibit-quit t))
                 (niwa-session-publication-publish
                  session
                  (list (list :path archive :content (substring-no-properties old)
                              :coding 'utf-8-unix :begin (niwa-sealed-frame-base frame))
                        (list :path buffer-file-name :content (plist-get frozen :content)
                              :coding 'utf-8-unix :begin 0)
                        (niwa-session-artifacts--sidecar-artifact
                         session (or (niwa-session-root-buffer session)
                                     (niwa-agent-invocation-parent-data-buffer invocation))
                         checkpoint))
                  t)
                 (setq committed t)
                 (funcall settle t)
                 (funcall settle 'archived)
                 (niwa-agent-conversation--finish-save (plist-get frozen :frozen-tick))))
           ((error quit)
            (let ((inhibit-quit t))
              (cond
               (committed)
               ((and checkpoint (niwa-session-publication-pending-checkpoint-p session checkpoint))
                ;; `niwa-session-seal-reconcile' keeps it if the batch lands.
                (setq niwa-session-seal--pending
                      (list :part (file-relative-name archive (niwa-session-save-path session))
                            :sha256 (secure-hash 'sha256 (encode-coding-string old 'utf-8-unix))
                            :text old :frame frame :modified modified :end end :settle settle))
                (funcall settle t))
               (t
                (niwa-session-seal--unseal old frame modified (or (marker-position end) (point-max)))
                (funcall settle nil)
                (niwa-session-publication-discard-rolled-back session))))
            (signal (car err) (cdr err)))))))))

(defun niwa-session-seal-reconcile (session)
  "Settle SESSION's seals that went pending, once no publication is pending.
A seal stands when the published head holds its part; otherwise its root or
retained child gets its prefix, sealed frame and modified flag back, and a
root its prompt index.  A child's compaction stands with its archive; else
the child gets its sealed tail back, before any text appended since."
  (unless (niwa-session-pending-publication session)
    (dolist (buffer (cons (niwa-session-root-buffer session)
                          (cl-loop for (_ . record) in (niwa-session-agent-registry session)
                                   collect (niwa-agent-record-conversation-buffer record))))
      (when-let* (((buffer-live-p buffer))
                  (record (buffer-local-value 'niwa-session-seal--pending buffer)))
        (with-current-buffer buffer
          (setq niwa-session-seal--pending nil)
          (if (equal (plist-get record :sha256)
                     (plist-get (cdr (assoc (plist-get record :part)
                                            (plist-get (niwa-session-publication session) :artifacts)))
                                :sha256))
              (when-let* ((settle (plist-get record :settle))) (funcall settle 'archived))
            (let* ((end (plist-get record :end))
                   (rebase (and (not end) (fboundp 'niwa-view-render-sealing) (niwa-view-render-sealing buffer))))
              (save-restriction
                (widen)
                ;; Turns settled while pending stay in the tail and keep it modified.
                (niwa-session-seal--unseal (plist-get record :text) (plist-get record :frame)
                                           (or (plist-get record :modified) (buffer-modified-p)) end)
                (when end (funcall (plist-get record :settle) nil))
                (unless (bound-and-true-p niwa--agent-invocation)
                  (setf (niwa-session-prompt-index session) (plist-get record :index))
                  (niwa-session-artifacts-update-prompt-index session buffer)))
              (when rebase (funcall rebase))
              ;; A compaction replaced every row, so nothing can be rebased.
              (when-let* ((end) (view niwa--view-buffer) ((buffer-live-p view)))
                (niwa-view-rerender view)))))))))

(defun niwa-session-seal-join (parts tail)
  "Return the uncut transcript of restored PARTS texts followed by TAIL's.
It keeps TAIL's drawer with the leading-text properties of the first part,
and stable bounds, so positions are its content start plus logical addresses."
  (let ((org-agenda-file-menu-enabled nil) bodies leading)
    (dolist (text parts)
      (with-temp-buffer
        (org-mode)
        (insert text)
        (unless leading
          (setq leading (mapcar (lambda (name) (cons name (org-entry-get (point-min) name)))
                                niwa-session-seal--tail-properties)))
        (push (buffer-substring (niwa-session-artifacts-content-start (current-buffer)) (point-max))
              bodies)))
    (with-temp-buffer
      (org-mode)
      (insert tail)
      (pcase-dolist (`(,name . ,value) leading)
        (when value (org-entry-put (point-min) name value)))
      (goto-char (niwa-session-artifacts-content-start (current-buffer)))
      (apply #'insert (nreverse bodies))
      (niwa-session-artifacts-stabilize-gptel-bounds)
      (buffer-string))))

(defun niwa-session-seal-transcript-text (session &optional buffer)
  "Return SESSION's current root transcript with its sealed parts, uncut.
BUFFER is another live transcript, such as a retained child's.  For
explicit inspection and search: it reads every part."
  (with-current-buffer (or buffer (niwa-session-root-buffer session))
    (save-restriction
      (widen)
      (niwa-session-seal-join
       (mapcar (apply-partially #'niwa-session-seal-part-text session) (niwa-selection-sealed-parts))
       (buffer-string)))))

(defun niwa-session-seal-join-buffer (session segment)
  "Put SESSION's sealed parts of SEGMENT before the inspection buffer's tail.
SEGMENT is as for `niwa-session-seal-restore'.  Readers of an archived
transcript then see the whole logical transcript and handle no parts."
  (let ((niwa--session session))
    (niwa-session-seal-restore session segment)
    (when-let* ((parts (niwa-selection-sealed-parts))
                (text (niwa-session-seal-join
                       (mapcar (apply-partially #'niwa-session-seal-part-text session) parts)
                       (save-restriction (widen) (buffer-string))))
                (inhibit-read-only t))
      (erase-buffer)
      (insert text)
      (niwa-transcript-restore-properties)
      (set-buffer-modified-p nil))
    (kill-local-variable 'niwa-selection-sealed)))

(defun niwa-session-seal-segment-buffer (session number)
  "Return a read-only inspection buffer of SESSION's archived root segment NUMBER.
It holds the whole logical transcript, sealed parts joined with the tail, so
readers of older segments handle no parts.  Signal as
`niwa-session-artifacts-read-segment' does."
  (let ((buffer (niwa-session-artifacts-read-segment session number)))
    (condition-case err
        (with-current-buffer buffer
          (niwa-session-seal-join-buffer session number)
          buffer)
      (error (kill-buffer buffer)
             (user-error "Could not read segment %d: %s" number (error-message-string err))))))

(provide 'niwa-session-seal)
;;; niwa-session-seal.el ends here
