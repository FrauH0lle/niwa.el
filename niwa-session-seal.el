;;; niwa-session-seal.el --- Seal settled transcript prefixes -*- lexical-binding: t -*-

;;; Commentary:

;; A long segment keeps growing until compaction rotates it.  Sealing moves
;; the settled prefix of the current segment into immutable parts, so the
;; live buffer and every save hold only the tail.  Parts are never
;; rewritten: the logical transcript is parts followed by the tail, and
;; selection addresses keep counting characters from the segment's start.

;;; Code:

(require 'org)
(require 'niwa-session-artifacts)
(require 'niwa-transcript-restore)
(require 'niwa-selection)
(eval-when-compile
  (require 'niwa-session-durability))

;; `niwa-execution-transcript'
(autoload 'niwa-execution-transcript-prepare-archive "niwa-execution-transcript")

;; `niwa-working-context'
(autoload 'niwa-working-context-record "niwa-working-context")

;; `niwa-compact-estimation'
(autoload 'niwa-compact-estimation-model-visible-chars "niwa-compact-estimation")

;; `niwa-shared-conversation'
(autoload 'niwa-shared-conversation-ranges "niwa-shared-conversation")

;; `niwa-tool-render-data'
(autoload 'niwa-tool-render-data-for-tool "niwa-tool-render-data")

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

(defun niwa-session-seal--decode (part)
  "Return PART's text with persisted properties restored."
  (with-temp-buffer
    (insert (or (plist-get part :text)
                (decode-coding-string
                 (niwa-session-artifacts-read-artifact niwa--session (plist-get part :logical) t)
                 'utf-8-unix)))
    (let ((org-agenda-file-menu-enabled nil))
      (org-mode))
    (niwa-transcript-restore-properties)
    (unless (equal (plist-get part :end)
                   (+ (plist-get part :begin)
                      (- (point-max) (niwa-session-artifacts-content-start (current-buffer)))))
      (error "Sealed part %s does not match its range" (plist-get part :logical)))
    (buffer-string)))

(defun niwa-session-seal-part-text (part)
  "Return sealed PART's text with properties, decoded once while cached."
  (cl-incf niwa-session-seal-reads)
  (let* ((sha (plist-get part :sha256))
         (entry (or (assoc sha niwa-session-seal--cache)
                    (cons sha (niwa-session-seal--decode part))))
         (kept (list entry)) (bytes (string-bytes (cdr entry))))
    (dolist (other niwa-session-seal--cache)
      (unless (eq other entry)
        (when (<= (cl-incf bytes (string-bytes (cdr other))) niwa-session-seal--cache-bytes)
          (push other kept))))
    (setq niwa-session-seal--cache (cons entry (cdr (nreverse kept))))
    (cdr entry)))

(defun niwa-session-seal-cache-bytes ()
  "Return the bytes held by decoded sealed parts."
  (cl-loop for (_ . text) in niwa-session-seal--cache sum (string-bytes text)))

(defun niwa-session-seal-part-proofs (part)
  "Return sealed PART's source proofs, reading its index once."
  (or (plist-get part :proofs)
      (let ((index (car (read-from-string
                         (decode-coding-string
                          (niwa-session-artifacts-read-artifact niwa--session (plist-get part :index) t)
                          'utf-8-unix)))))
        (unless (and (vectorp (plist-get index :proofs))
                     (equal (plist-get index :chain) (plist-get part :chain)))
          (error "Sealed index %s does not match its part" (plist-get part :index)))
        (plist-put part :proofs (plist-get index :proofs))
        (plist-get index :proofs))))

(defun niwa-session-seal--proof (source)
  "Return the stored proof of dialogue SOURCE."
  (cl-loop for key in '(:id :role :begin :end :digest) append (list key (plist-get source key))))

(defun niwa-session-seal--chain (chain proofs)
  "Extend proof CHAIN with PROOFS."
  (let ((print-level nil) (print-length nil))
    (secure-hash 'sha256
                 (prin1-to-string
                  (cons chain (cl-loop for proof across proofs
                                       collect (list (plist-get proof :id) (plist-get proof :role)
                                                     (plist-get proof :digest))))))))

(defun niwa-session-seal--same-text-p (expected actual)
  "Return non-nil if ACTUAL equals EXPECTED with properties, ignoring stickiness.
Restoring a transcript adds stickiness, which affects insertion, not requests."
  (cl-flet ((plain (text)
              (let ((copy (copy-sequence text)))
                (remove-list-of-text-properties 0 (length copy) '(front-sticky rear-nonsticky) copy)
                copy)))
    (or (equal expected actual)
        (and (stringp expected) (stringp actual)
             (equal-including-properties (plain expected) (plain actual))))))

(defun niwa-session-seal--same-sources-p (expected actual)
  "Return non-nil if ACTUAL sources equal EXPECTED, text properties included."
  (and (= (length expected) (length actual))
       (cl-every (lambda (old new)
                   (and (equal (niwa-session-seal--proof old) (niwa-session-seal--proof new))
                        (niwa-session-seal--same-text-p (plist-get old :text) (plist-get new :text))
                        (equal (plist-get old :record) (plist-get new :record))))
                 expected actual)))

(defun niwa-session-seal--projection (record)
  "Return the current buffer's body projection with RECORD and its gptel runs."
  (let* ((resolved (niwa-selection-resolve (point-min) (point-max) record))
         (text (niwa-selection-project (point-min) (point-max) resolved)))
    (substring text (- (niwa-session-artifacts-content-start (current-buffer)) (point-min)))))

(defconst niwa-session-seal--facts
  '(:receipt :project :mail :guidance :executions :shared :chars)
  "Frame keys that carry what readers of the whole transcript found in its parts.")

(defun niwa-session-seal--stub (record)
  "Return the identity of execution audit RECORD that readers search by."
  (list :type (plist-get record :type) :tool-use-id (plist-get record :tool-use-id)
        :owner (plist-get record :owner)
        :execution-id (or (plist-get record :execution-id)
                          (plist-get (plist-get record :render-data) :execution-id))))

(defun niwa-session-seal--facts (frame part start end)
  "Return FRAME's facts extended by audit records from START to END.
PART numbers the sealed part that will hold them.  Lists are newest first.
Execution records and tool rows with an execution keep only (PART LOGICAL
. IDENTITY): their payload can be large, and only explicit lookups need it.
Shared-item turn ranges are logical and oldest first."
  (let* ((receipt (plist-get frame :receipt)) (project (plist-get frame :project))
         (logical (let ((base (niwa-selection-base))) (lambda (pos) (+ base (- pos start)))))
         mail guidance executions)
    (pcase-dolist (`(,kind ,from ,to) (niwa-transcript-segments start end))
      (when-let* (((eq kind 'tool))
                  (id (niwa-transcript--tool-id-in-range from to))
                  (execution (plist-get (niwa-tool-render-data-for-tool (current-buffer) id)
                                        :execution-id)))
        (push (cl-list* part (funcall logical from)
                        (list :type 'tool :tool-use-id id :owner nil :execution-id execution))
              executions)))
    (dolist (span (niwa-transcript-audit-buffer-spans nil start end #'niwa-selection-fail))
      (let ((record (plist-get span :record)))
        (pcase (plist-get record :type)
          ('working-context (setq receipt record))
          ((or 'transformed-dispatch 'inherited-note) (setq project t))
          ('mailbox-receipt (push (plist-get record :id) mail))
          ('reply-guidance
           (push (list 'reply-guidance (plist-get record :connection) (plist-get record :version))
                 guidance))
          ('injected-reminders
           (dolist (item (plist-get record :items))
             (when (stringp (plist-get item :body))
               (push (list 'injected-reminders (plist-get item :type)
                           (secure-hash 'sha256 (plist-get item :body)))
                     guidance))))
          ((or 'execution-completion 'execution-archive 'execution-breadcrumb)
           (push (cl-list* part (funcall logical (plist-get span :start))
                           (niwa-session-seal--stub record))
                 executions)))))
    (list :receipt receipt :project project
          :mail (append mail (plist-get frame :mail))
          :guidance (cl-remove-duplicates (append guidance (plist-get frame :guidance))
                                          :key (lambda (fact) (take 2 fact)) :test #'equal :from-end t)
          :executions (cl-remove-duplicates
                       (append (cl-sort executions #'> :key #'cadr) (plist-get frame :executions))
                       :key #'cddr :test #'equal :from-end t)
          :shared (append (plist-get frame :shared)
                          (cl-loop for range in (niwa-shared-conversation-ranges)
                                   when (< (plist-get range :start) end)
                                   collect (list :start (funcall logical (plist-get range :start))
                                                 :end (funcall logical (plist-get range :end))
                                                 :shared (plist-get range :shared))))
          :chars (+ (or (plist-get frame :chars) 0)
                    (save-restriction
                      (narrow-to-region start end)
                      (niwa-compact-estimation-model-visible-chars))))))

(defun niwa-session-seal-records (predicate)
  "Return the current transcript's sealed execution records, newest first.
Include the newest record of each identity satisfying PREDICATE, reading
only the parts that hold one."
  (cl-loop with parts = (plist-get niwa-selection-sealed :parts)
           for (part _ . stub) in (plist-get niwa-selection-sealed :executions)
           when (and (not (eq (plist-get stub :type) 'tool)) (funcall predicate stub))
           collect (cl-find stub (reverse (niwa-transcript-audit-records
                                           (niwa-session-seal-part-text (nth (1- part) parts))
                                           (plist-get stub :type)))
                            :key #'niwa-session-seal--stub :test #'equal)))

(defun niwa-session-seal-render-data (tool-use-id)
  "Return sealed TOOL-USE-ID's execution render data, or nil.
Like an uncut lookup, its row wins over the newest completion or archive
record.  Read only the part holding it, and none for an unsealed id."
  (cl-flet ((sealed (type) (cl-find-if (lambda (entry)
                                         (and (eq (plist-get (cddr entry) :type) type)
                                              (equal tool-use-id (plist-get (cddr entry) :tool-use-id))))
                                       (plist-get niwa-selection-sealed :executions))))
    (if-let* ((row (sealed 'tool)))
        (let ((text (niwa-session-seal-part-text
                     (nth (1- (car row)) (plist-get niwa-selection-sealed :parts)))))
          (with-temp-buffer
            (insert text)
            (niwa-tool-render-data-for-tool (current-buffer) tool-use-id)))
      (when-let* ((type (cl-find-if #'sealed '(execution-completion execution-archive))))
        (plist-get (car (niwa-session-seal-records
                         (lambda (stub) (and (eq (plist-get stub :type) type)
                                             (equal tool-use-id (plist-get stub :tool-use-id))))))
                   :render-data)))))

(defun niwa-session-seal-tool-use-ids ()
  "Return ids a rotation archives from the current sealed prefix, oldest first.
Like `niwa-compact-evidence-archived-tool-use-ids' over the uncut history:
tool rows with an execution and execution archive records, outside
shared-item turns.  Read no part."
  (let ((isolated (plist-get niwa-selection-sealed :shared)))
    (delete-dups
     (cl-loop for (_ at . stub) in (reverse (plist-get niwa-selection-sealed :executions))
              when (and (memq (plist-get stub :type) '(tool execution-archive))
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
        (let ((from (max begin (plist-get part :begin))) (to (min end (plist-get part :end))))
          (if (>= from to) ""
            (with-temp-buffer
              (insert (niwa-session-seal-part-text part))
              (let ((offset (- (niwa-session-artifacts-content-start (current-buffer))
                               (plist-get part :begin))))
                (buffer-substring (+ offset from) (+ offset to)))))))
      (plist-get niwa-selection-sealed :parts) "")
     (if (<= end base) ""
       (buffer-substring (+ start (max 0 (- begin base))) (+ start (- end base)))))))

(defun niwa-session-seal-prepare (segment cut record)
  "Prepare sealing the current transcript before buffer position CUT.
SEGMENT numbers the transcript and RECORD is its current receipt or nil.
CUT moves back to the start of the dialogue source holding it.  Return
\(:cut POSITION :part TEXT :tail TEXT :entry PART :frame FRAME), or a string
naming why the tail would not reproduce the uncut sources and projection."
  (save-restriction
    (widen)
    (let* ((frame niwa-selection-sealed)
           (start (niwa-session-artifacts-content-start (current-buffer)))
           (base (niwa-selection-base)) (previous (or (plist-get frame :count) 0))
           (number (1+ (length (plist-get frame :parts))))
           (sources (niwa-selection--sources (niwa-selection-groups (point-min) (point-max))
                                             (point-min) (point-max)))
           (logical (+ base (- cut start)))
           (sealed (cl-count-if (lambda (source) (<= (plist-get source :end) logical)) sources))
           ;; A prompt can start inside its source's leading whitespace.
           (logical (if (< sealed (length sources))
                        (min logical (plist-get (aref sources sealed) :begin))
                      logical))
           (cut (+ start (- logical base)))
           (proofs (cl-map 'vector #'niwa-session-seal--proof (seq-take sources sealed)))
           (split (niwa-session-seal-split
                   (buffer-substring (point-min) (point-max))
                   buffer-file-coding-system (- cut start) number))
           (expected (list (niwa-session-seal--projection nil)
                           (and record (niwa-session-seal--projection record)))))
      (let* ((chain (niwa-session-seal--chain (plist-get (car (last (plist-get frame :parts))) :chain)
                                              proofs))
             (entry (list :logical (niwa-session-artifacts-part-name segment number)
                          :index (niwa-session-artifacts-part-name segment number t)
                          :sha256 (secure-hash 'sha256 (encode-coding-string (car split) 'utf-8-unix))
                          :begin base :end logical :count (+ previous sealed) :chain chain
                          :proofs proofs :text (car split)))
             (next (append (list :base logical :count (+ previous sealed)
                                 :parts (append (plist-get frame :parts) (list entry)))
                           (niwa-session-seal--facts frame number start cut))))
        (with-temp-buffer
          (insert (cdr split))
          (let ((org-agenda-file-menu-enabled nil))
            (org-mode))
          (niwa-transcript-restore-properties)
          (setq-local niwa-selection-sealed next)
          (let ((tail (niwa-selection--sources (niwa-selection-groups (point-min) (point-max))
                                               (point-min) (point-max))))
            (cond
             ((not (niwa-session-seal--same-sources-p (seq-drop sources sealed) tail))
              "tail sources differ from the uncut suffix")
             ((not (cl-every #'niwa-session-seal--same-text-p
                             expected (list (niwa-session-seal--projection nil)
                                            (and record (niwa-session-seal--projection record)))))
              "projection differs from the uncut transcript")
             (t (cl-remf entry :text)
                (list :cut cut :part (car split) :tail (cdr split) :entry entry :frame next)))))))))

;;; Sealing a settled turn

(defconst niwa-session-seal-threshold (* 2 1024 1024)
  "Encoded tail bytes after which a settled turn seals its prefix.")

(defvar-local niwa-session-seal--skipped nil
  "Consecutive skipped seals as (COUNT . REASONS-ALREADY-REPORTED).")

(defun niwa-session-seal--skip (session reason)
  "Record that SESSION's current buffer kept its prefix for REASON; return nil.
Every skip reaches telemetry with its run length, and each new reason is
reported once, so a seal that never succeeds cannot stay silent."
  (let ((count (1+ (or (car niwa-session-seal--skipped) 0)))
        (reported (cdr niwa-session-seal--skipped)))
    (niwa-telemetry-record session 'transcript-seal-skipped :reason reason :consecutive count)
    (unless (member reason reported)
      (push reason reported)
      (niwa-diagnostic-message (niwa-diagnostic-scope session)
                               "Transcript stays unsealed (%d settled turns): %s" count reason))
    (setq niwa-session-seal--skipped (cons count reported))
    nil))

(defun niwa-session-seal--part-summary (part)
  "Return the durable description of sealed PART."
  (cl-loop for key in '(:logical :index :sha256 :begin :end :count :chain)
           append (list key (plist-get part key))))

(defun niwa-session-seal--index-text (entry frame)
  "Return the index of sealed ENTRY, carrying FRAME's cumulative facts."
  (let ((print-level nil) (print-length nil))
    (prin1-to-string
     (append (list :version 1 :proofs (plist-get entry :proofs) :chain (plist-get entry :chain)
                   :count (plist-get frame :count)
                   :parts (mapcar #'niwa-session-seal--part-summary (plist-get frame :parts)))
             (cl-loop for key in niwa-session-seal--facts append (list key (plist-get frame key)))))))

(defun niwa-session-seal-frame (session segment parts)
  "Return the frame of root SEGMENT's first PARTS sealed parts in SESSION, or nil.
Read only the newest kept part's index; older parts load on demand."
  (when (> parts 0)
    (let* ((index (car (read-from-string
                        (decode-coding-string
                         (niwa-session-artifacts-read-artifact
                          session (niwa-session-artifacts-part-name segment parts t) t)
                         'utf-8-unix))))
           (kept (plist-get index :parts)))
      (unless (= (length kept) parts)
        (error "Sealed index %d of segment %d does not list its parts" parts segment))
      (append (list :base (plist-get (car (last kept)) :end) :count (plist-get index :count) :parts kept)
              (cl-loop for key in niwa-session-seal--facts append (list key (plist-get index key)))))))

(defun niwa-session-seal-restore (session &optional segment)
  "Install root SEGMENT's sealed frame from SESSION's published head.
SEGMENT defaults to the current one."
  (let* ((segment (or segment (niwa-session-current-segment session)))
         (artifacts (plist-get (niwa-session-publication session) :artifacts))
         (tail (cdr (assoc (file-name-nondirectory (niwa-session-artifacts-segment-path "" segment))
                           artifacts)))
         (frame (niwa-session-seal-frame
                 session segment
                 (or (cl-loop for (name . _) in artifacts
                              for number = (niwa-session-artifacts-part-number name)
                              when (eql (car number) segment) maximize (cdr number))
                     0)))
         (last (car (last (plist-get frame :parts)))))
    (unless (or (null frame)
                (and (eql (plist-get (plist-get tail :range) :begin) (plist-get frame :base))
                     (equal (plist-get last :sha256)
                            (plist-get (cdr (assoc (plist-get last :logical) artifacts)) :sha256))))
      (error "Sealed index of segment %d does not match the published head" segment))
    (setq-local niwa-selection-sealed frame)))

(defun niwa-session-seal-begins (directory)
  "Return an alist of sealed transcripts' logical offsets staged in DIRECTORY.
Each segment's newest staged index gives its parts' offsets, and its tail
starts where the last part ends."
  (let (begins)
    (dolist (path (directory-files directory t "\\`segment-[0-9]+\\.p[0-9]+\\.index\\.eld\\'"))
      (let ((parts (plist-get (car (read-from-string
                                    (with-temp-buffer
                                      (let ((coding-system-for-read 'utf-8-unix))
                                        (insert-file-contents path))
                                      (buffer-string))))
                              :parts)))
        (dolist (part parts)
          (push (cons (plist-get part :logical) (plist-get part :begin)) begins))
        (push (cons (file-name-nondirectory
                     (niwa-session-artifacts-segment-path
                      "" (car (niwa-session-artifacts-part-number (plist-get (car parts) :logical)))))
                    (plist-get (car (last parts)) :end))
              begins)))
    begins))

(defun niwa-session-seal--live-limit (buffer start end)
  "Return the first position from START to END in BUFFER of a running execution.
A late completion rewrites its row, so a running row must stay in the tail."
  (let (rows)
    (pcase-dolist (`(,kind ,from ,to) (niwa-transcript-segments start end))
      (when-let* (((eq kind 'tool)) (id (niwa-transcript--tool-id-in-range from to)))
        (push (cons id from) rows)))
    (dolist (span (niwa-transcript-audit-buffer-spans 'execution-archive start end))
      (push (cons (plist-get (plist-get span :record) :tool-use-id) (plist-get span :start)) rows))
    (cl-loop for (id . _) in (plist-get (niwa-execution-transcript-prepare-archive
                                         buffer (delete-dups (mapcar #'car rows)))
                                        :live)
             minimize (cl-loop for (row . at) in rows when (equal row id) minimize at)
             into limit finally return (and limit (< limit end) limit))))

(defun niwa-session-seal--cut (buffer)
  "Return the newest prompt start in BUFFER that may begin its tail, or a reason."
  (with-current-buffer buffer
    (let* ((start (niwa-session-artifacts-content-start buffer))
           (inherited (string-to-number
                       (or (org-entry-get (point-min) "NIWA_SEGMENT_TAIL_PROMPTS") "0")))
           ;; A seal holds at least one owned prompt, so the prompt index can
           ;; number the tail after its sealed entries.
           (starts (cl-loop for prompt in (cdr (nthcdr inherited (niwa-session-artifacts-collect-prompts buffer 1)))
                            collect (plist-get prompt :pos)))
           (newest (car (last starts)))
           (limit (and newest (niwa-session-seal--live-limit buffer start newest))))
      (or (car (last (if limit (cl-remove-if (lambda (at) (> at limit)) starts) starts)))
          (if newest "a running execution precedes every settled prompt"
            "no settled turn precedes the newest prompt")))))

(defun niwa-session-seal-turn (session buffer)
  "Seal SESSION's BUFFER prefix after a settled save of an oversized tail.
Return the new part's logical name, or nil when nothing was sealed."
  (with-current-buffer buffer
    (save-restriction
      (widen)
      (when (and (niwa-session-save-path session) buffer-file-name
                 (not (bound-and-true-p niwa--agent-invocation))
                 ;; The internal representation is UTF-8 for every character a
                 ;; transcript can hold, so this is the encoded size.
                 (>= (1- (position-bytes (point-max))) niwa-session-seal-threshold))
        (let* ((cut (if (or (niwa-session-pending-publication session)
                            (bound-and-true-p niwa--current-request))
                        "the session is busy"
                      (niwa-session-seal--cut buffer)))
               (plan (if (stringp cut) cut
                       (niwa-session-seal-prepare (niwa-session-current-segment session) cut
                                                  (niwa-working-context-record)))))
          (if (stringp plan) (niwa-session-seal--skip session plan)
            (niwa-session-durability-with-transaction
              (niwa-session-artifacts-assert-mutation-authority session buffer)
              (niwa-session-artifacts-call-with-checkpoint
               session
               (lambda ()
                 (niwa-session-seal--commit
                  session buffer plan (niwa-session-artifacts--acknowledged-mail session)))))))))))

(defun niwa-session-seal--commit (session buffer plan acknowledged)
  "Publish sealing PLAN for SESSION's BUFFER as one batch with ACKNOWLEDGED mail.
The live buffer drops the sealed prefix before publication, so a pending
batch retries the exact state in memory; any other failure restores it."
  (with-current-buffer buffer
    (let* ((tick (buffer-chars-modified-tick)) (frame niwa-selection-sealed)
           (cut (plist-get plan :cut)) (tail (plist-get plan :tail)) (entry (plist-get plan :entry))
           (old (buffer-substring (point-min) cut)) (modified (buffer-modified-p))
           (dir (niwa-session-save-path session)) (coding buffer-file-coding-system)
           (drawer (substring tail 0 (- (length tail) (- (point-max) cut))))
           (checkpoint (niwa-session-checkpoint-capture session "/root" nil acknowledged))
           ;; The view's rows in the prefix lose their source with it.
           (rebase (and (fboundp 'niwa-view-render-sealing) (niwa-view-render-sealing buffer)))
           applied committed index)
      (condition-case err
          (progn
            (niwa-session-artifacts-refresh-visited-file-modtime-or-error)
            (unless (= tick (buffer-chars-modified-tick))
              (error "Transcript changed while sealing; retry"))
            (let ((inhibit-read-only t) (buffer-undo-list t))
              (setq applied t)
              (delete-region (point-min) cut)
              (goto-char (point-min))
              (insert drawer))
            (unless (eq buffer-undo-list t) (setq buffer-undo-list nil))
            (unless (niwa-session-seal--same-text-p tail (buffer-string))
              (error "Sealed tail does not reproduce the transcript"))
            (setq-local niwa-selection-sealed (plist-get plan :frame))
            ;; Sealed prompts keep positions in the part's own buffer.
            (setq index (niwa-prompt-index-seal session (plist-get entry :logical) cut
                                                (- (1+ (length (plist-get plan :part))) cut)))
            (niwa-session-artifacts-update-prompt-index session buffer)
            (setq checkpoint (niwa-session-checkpoint-with-root
                              checkpoint (niwa-session-artifacts--live-sidecar session buffer)))
            (let ((inhibit-quit t) (frozen (buffer-chars-modified-tick)))
              (niwa-session-publication-publish
               session
               (list (list :path (expand-file-name (plist-get entry :logical) dir)
                           :content (plist-get plan :part) :coding coding :begin (plist-get entry :begin))
                     (list :path (expand-file-name (plist-get entry :index) dir)
                           :content (niwa-session-seal--index-text entry (plist-get plan :frame)))
                     (list :path buffer-file-name :content tail :coding coding :begin (plist-get entry :end))
                     (niwa-session-artifacts--sidecar-artifact session buffer checkpoint))
               t)
              (setq committed t)
              (niwa-session-artifacts--set-visited-segment-file buffer-file-name frozen)
              (set-buffer-modified-p (or modified (/= frozen (buffer-chars-modified-tick)))))
            (setq niwa-session-seal--skipped nil)
            (niwa-telemetry-record session 'transcript-sealed :part (plist-get entry :logical)
                                   :bytes (string-bytes (plist-get plan :part)))
            (niwa-session-forget-read-ranges session)
            (when (fboundp 'niwa-collaboration-notify-history-changed)
              (niwa-collaboration-notify-history-changed buffer))
            (when rebase (funcall rebase))
            (plist-get entry :logical))
        ((error quit)
         (let ((inhibit-quit t))
           (unless (or committed (niwa-session-publication-pending-checkpoint-p session checkpoint))
             (when applied
               (let ((inhibit-read-only t) (buffer-undo-list t))
                 (delete-region (point-min) (niwa-session-artifacts-content-start buffer))
                 (goto-char (point-min))
                 (insert old))
               (setq-local niwa-selection-sealed frame)
               (set-buffer-modified-p modified))
             (when index (setf (niwa-session-prompt-index session) index))
             (niwa-session-publication-discard-rolled-back session)))
         (when (and applied rebase) (funcall rebase))
         (signal (car err) (cdr err)))))))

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

(defun niwa-session-seal-transcript-text (session)
  "Return SESSION's current root transcript with its sealed parts, uncut.
For explicit inspection and search: it reads every part."
  (with-current-buffer (niwa-session-root-buffer session)
    (save-restriction
      (widen)
      (niwa-session-seal-join
       (mapcar #'niwa-session-seal-part-text (plist-get niwa-selection-sealed :parts))
       (buffer-string)))))

(provide 'niwa-session-seal)
;;; niwa-session-seal.el ends here
