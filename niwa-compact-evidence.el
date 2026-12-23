;;; niwa-compact-evidence.el -- Compaction transcript evidence -*- lexical-binding: t -*-

;;; Commentary:

;; Owns transcript projection, turn boundaries, and structure-safe tool output
;; truncation for compaction.  It does not mutate a target or own request state.

;;; Code:

(require 'cl-lib)
(require 'niwa-selection)
(require 'niwa-shared-conversation)
(require 'niwa-transcript)
(require 'niwa-transcript-audit)
(require 'niwa-working-context)
(require 'subr-x)

;; `gptel-request'
(declare-function gptel-fsm-info "ext:gptel-request" (cl-x) t)
(defvar gptel--request-alist)

;; `niwa-agents'
(declare-function niwa-agent-invocation-require-path
                  "niwa-agents" (invocation))
(defvar niwa-agent-task-path-property)

;; `niwa-compact-estimation'
(declare-function niwa-compact-estimation-usable-tokens
                  "niwa-compact-estimation" ())
(autoload 'niwa-compact-estimation-usable-tokens
  "niwa-compact-estimation")

;; `niwa-prompt-index'
(autoload 'niwa-session-artifacts-content-start "niwa-prompt-index")

;; `niwa-session-seal'
(autoload 'niwa-session-seal-text "niwa-session-seal")

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-segment-summary-bounds
                  "niwa-session-artifacts" ())
(declare-function niwa-session-artifacts-strip-summary-handoff-prefix
                  "niwa-session-artifacts" (summary))
(autoload 'niwa-session-artifacts-segment-summary-bounds
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-strip-summary-handoff-prefix
  "niwa-session-artifacts")

(defcustom niwa-compact-evidence-tail-turns 2
  "Target number of recent complete turns to preserve verbatim."
  :type 'natnum
  :group 'niwa)

(defcustom niwa-compact-evidence-tail-budget 0.25
  "Maximum fraction of usable context reserved for preserved tail."
  :type '(restricted-sexp
          :tag "Fraction of usable context"
          :match-alternatives
          ((lambda (value)
             (and (floatp value)
                  (<= 0.0 value)
                  (<= value 1.0)))))
  :group 'niwa)

(defcustom niwa-compact-evidence-tail-tool-output-max 4000
  "Per-tool-result character cap inside the preserved tail."
  :type 'natnum
  :group 'niwa)

(defcustom niwa-compact-evidence-body-tool-output-max 8000
  "Per-tool-result character cap inside the compaction request body."
  :type 'natnum
  :group 'niwa)

(defun niwa-compact-evidence--tool-output-prop-p (prop)
  "Return non-nil if PROP is a gptel tool output span."
  (and (consp prop) (eq (car prop) 'tool)))

(defun niwa-compact-evidence--truncation-marker (omitted)
  "Return the marker inserted when OMITTED tool-output chars are removed."
  (format "\n[niwa: tool output truncated; omitted %d chars]\n"
          omitted))

(defun niwa-compact-evidence--string-arg-marker (omitted)
  "Return the marker inserted when OMITTED string-argument chars are removed."
  (format "\n[niwa: string argument truncated; omitted %d chars]"
          omitted))

(defun niwa-compact-evidence--truncate-string-arg (string limit)
  "Return STRING shortened to LIMIT chars, preserving a truncation marker."
  (if (and (integerp limit) (> (length string) limit))
      (concat (substring string 0 limit)
              (niwa-compact-evidence--string-arg-marker
               (- (length string) limit)))
    string))

(defun niwa-compact-evidence--truncate-tool-args (value limit)
  "Return VALUE with nested string arguments shortened to LIMIT chars."
  (cond
   ((stringp value)
    (niwa-compact-evidence--truncate-string-arg value limit))
   ((vectorp value)
    (vconcat (mapcar (lambda (item)
                       (niwa-compact-evidence--truncate-tool-args item limit))
                     value)))
   ((consp value)
    (cons (niwa-compact-evidence--truncate-tool-args (car value) limit)
          (niwa-compact-evidence--truncate-tool-args (cdr value) limit)))
   (t value)))

(defun niwa-compact-evidence--tool-arg-limit (cap)
  "Return the string argument retention limit for tool CAP."
  (max 80 (min 800 (or cap 800))))

(defun niwa-compact-evidence--truncate-tool-header (text limit)
  "Return TEXT with a trailing readable org tool header shortened to LIMIT."
  (if (string-match "#\\+begin_tool[[:space:]]+" text)
      (condition-case nil
          (let* ((form-start (match-end 0))
                 (read-result (read-from-string text form-start))
                 (form (car read-result))
                 (form-end (cdr read-result))
                 (trailing (substring text form-end)))
            (if (and (consp form)
                     (string-match-p "\\`[[:space:]]*\\'" trailing))
                (concat (substring text 0 form-start)
                        (prin1-to-string
                         (niwa-compact-evidence--truncate-tool-args form limit))
                        trailing)
              text))
        (error text))
    text))

(defun niwa-compact-evidence--escape-tool-body-markers (text)
  "Return TEXT with org tool markers escaped for use inside tool bodies."
  (replace-regexp-in-string "^#\\+\\(begin\\|end\\)_tool" "# +\\1_tool" text
                            nil nil))

(defun niwa-compact-evidence--tool-output-close (text)
  "Return the trailing org tool close marker in TEXT, or nil."
  (when (string-match "\n#\\+end_tool[^\n]*\n?\\'" text)
    (cons (match-beginning 0) (match-end 0))))

(defun niwa-compact-evidence--raw-tool-truncation (text cap)
  "Return TEXT truncated to CAP chars with the standard omitted marker."
  (concat (substring text 0 cap)
          (niwa-compact-evidence--truncation-marker (- (length text) cap))))

(defun niwa-compact-evidence--truncate-tool-body (body cap)
  "Return BODY truncated to CAP chars with the standard omitted marker."
  (if (and (integerp cap) (> (length body) cap))
      (concat (niwa-compact-evidence--escape-tool-body-markers
               (substring body 0 cap))
              (niwa-compact-evidence--truncation-marker (- (length body) cap)))
    (niwa-compact-evidence--escape-tool-body-markers body)))

(defun niwa-compact-evidence--structural-tool-span (text cap)
  "Return a structurally safe compacted org tool span for TEXT.
CAP is the maximum retained body size.  Return nil when TEXT is not
parseable as a persisted org tool span."
  (when-let* ((sexp-start (string-match "(\\s-*:name\\_>" text)))
    (condition-case nil
        (let* ((read-result (read-from-string text sexp-start))
               (sexp (car read-result))
               (sexp-end (cdr read-result)))
          (when (and (listp sexp) (stringp (plist-get sexp :name)))
            (let* ((arg-limit (niwa-compact-evidence--tool-arg-limit cap))
                   (safe-sexp
                    (niwa-compact-evidence--truncate-tool-args sexp arg-limit))
                   (prefix (niwa-compact-evidence--truncate-tool-header
                            (substring text 0 sexp-start) arg-limit))
                   (suffix (substring text sexp-end))
                   (close (niwa-compact-evidence--tool-output-close suffix))
                   (body-end (or (car close) (length suffix)))
                   (body (substring suffix 0 body-end))
                   (close-text (and close
                                    (substring suffix (car close) (cdr close)))))
              (concat prefix
                      (prin1-to-string safe-sexp)
                      (niwa-compact-evidence--truncate-tool-body body cap)
                      close-text))))
      (error nil))))

(defun niwa-compact-evidence--tool-sexp-start (text)
  "Return the readable tool sexp start in TEXT, or nil.
For org tool blocks, only accept the sexp immediately after the
`#+begin_tool' header and whitespace.  For raw tool spans, require the
span itself to start with the sexp, allowing leading whitespace."
  (if (string-prefix-p "#+begin_tool" text)
      (when-let* ((header-end (string-match "\n" text)))
        (let ((pos (1+ header-end)))
          (while (and (< pos (length text))
                      (memq (aref text pos) '(?\s ?\t ?\n)))
            (setq pos (1+ pos)))
          (when (and (string-match "(\\s-*:name\\_>" text pos)
                     (= (match-beginning 0) pos))
            pos)))
    (when (string-match "\\`[ \t\n]*(\\s-*:name\\_>" text)
      (match-beginning 0))))

(defun niwa-compact-evidence--tool-subranges (text)
  "Return parseable tool subranges for compacted org tool TEXT.

The returned plist has `:tool-start', `:tool-end', `:prefix-start',
`:prefix-end', `:suffix-start', and `:suffix-end'.  The tool range starts
at the readable `(:name ...)' sexp and excludes org scaffolding."
  (when-let* ((sexp-start (niwa-compact-evidence--tool-sexp-start text)))
    (condition-case nil
        (let* ((read-result (read-from-string text sexp-start))
               (sexp (car read-result))
               (sexp-end (cdr read-result)))
          (when (and (listp sexp) (stringp (plist-get sexp :name)))
            (let* ((close (string-match "\n#\\+end_tool[^\n]*\n?" text sexp-end))
                   (tool-end (or close (length text)))
                   (suffix-end (if close (match-end 0) (length text))))
              (list :prefix-start 0
                    :prefix-end sexp-start
                    :tool-start sexp-start
                    :tool-end tool-end
                    :suffix-start tool-end
                    :suffix-end suffix-end))))
      (error nil))))

(defun niwa-compact-evidence--propertize-tool-span (text prop no-properties)
  "Return TEXT with PROP restored unless NO-PROPERTIES is non-nil.
When TEXT is an org tool block, restore PROP only on the readable
`(:name ...)' sexp and result body so provider parsers can `read' the
range directly."
  (unless no-properties
    (remove-text-properties 0 (length text) '(gptel nil) text)
    (if-let* ((parts (niwa-compact-evidence--tool-subranges text)))
        (progn
          (add-text-properties (plist-get parts :prefix-start)
                               (plist-get parts :prefix-end)
                               '(gptel ignore)
                               text)
          (add-text-properties (plist-get parts :tool-start)
                               (plist-get parts :tool-end)
                               `(gptel ,prop)
                               text)
          (add-text-properties (plist-get parts :suffix-start)
                               (plist-get parts :suffix-end)
                               '(gptel ignore)
                               text))
      (add-text-properties 0 (length text)
                           (if (or (string-prefix-p "#+begin_tool" text)
                                   (string-match-p "\\`[ \\t\\n]*(" text))
                               '(gptel ignore)
                             `(gptel ,prop))
                           text)))
  text)

(defun niwa-compact-evidence--tool-span-with-output-cap (text prop cap no-properties)
  "Return compacted tool span TEXT with PROP preserved when appropriate.
CAP limits the visible result body.  When NO-PROPERTIES is non-nil, return
plain text."
  (niwa-compact-evidence--propertize-tool-span
   (or (niwa-compact-evidence--structural-tool-span text cap)
       (if (> (length text) cap)
           (niwa-compact-evidence--raw-tool-truncation text cap)
         text))
   prop no-properties))

(defun niwa-compact-evidence-region-with-tool-output-cap (beg end cap
                                                         &optional no-properties)
  "Return text from BEG to END, truncating each tool output span to CAP.

When NO-PROPERTIES is non-nil, strip text properties from copied text."
  (let ((pos beg)
        (parts nil))
    (while (< pos end)
      (let* ((next (next-single-property-change pos 'gptel nil end))
             (prop (get-text-property pos 'gptel))
             (tool-output-p (niwa-compact-evidence--tool-output-prop-p prop))
             (text-fn (if no-properties
                          #'buffer-substring-no-properties
                        #'buffer-substring))
             (text (funcall text-fn pos next)))
        (push (cond
               ((and tool-output-p (integerp cap))
                (niwa-compact-evidence--tool-span-with-output-cap
                 (substring-no-properties text) prop cap no-properties))
               ((and (integerp cap)
                     (null prop)
                     (< next end)
                     (niwa-compact-evidence--tool-output-prop-p
                      (get-text-property next 'gptel)))
                (niwa-compact-evidence--truncate-tool-header
                 text (niwa-compact-evidence--tool-arg-limit cap)))
               (t text))
              parts)
        (setq pos next)))
    (apply #'concat (nreverse parts))))

(defun niwa-compact-evidence--skill-provenance
    (session preserved-tail-turns &optional agent-path)
  "Return skill provenance selected for SESSION's compacted prefix.
PRESERVED-TAIL-TURNS is the number of newest turns excluded from it.
When AGENT-PATH is non-nil, include only invocations from that conversation.
Include the recorded prepared body, not current source-file contents.  This
is historical evidence, not an activation or assertion of current applicability."
  (if-let* ((session session)
            (records (niwa-session-invoked-skills session)))
      (let ((cutoff (- (or (niwa-session-turn-count session) 0)
                       (max 0 (or preserved-tail-turns 0)))))
        (mapcar
         (lambda (rec)
           (format (concat "$%s%s (role: %s, origin: %s, turn: %s%s)\n"
                           "Conversation: %s\nSource: %s\n"
                           "Prepared body (historical, not a new invocation):\n%s")
                   (niwa-skill-invocation-record-name rec)
                   (let ((args (niwa-skill-invocation-record-args rec)))
                     (if (and args (not (string-empty-p args)))
                         (concat " " args)
                       ""))
                   (or (niwa-skill-invocation-record-role rec) "?")
                   (or (niwa-skill-invocation-record-origin rec) "?")
                   (or (niwa-skill-invocation-record-turn rec) "?")
                   (if-let* ((parent
                              (niwa-skill-invocation-record-required-by-source-path
                               rec)))
                       (format ", required-by: %s, depth: %s"
                               parent
                               (or (niwa-skill-invocation-record-dependency-depth
                                    rec)
                                   "?"))
                     "")
                   (or (niwa-skill-invocation-record-agent-path rec) "unknown")
                   (or (niwa-skill-invocation-record-source-path rec) "unknown")
                   (or (niwa-skill-invocation-record-prepared-body rec)
                       "(not recorded; do not infer the missing guidance)")))
         (seq-filter
          (lambda (rec)
            (and (<= (or (niwa-skill-invocation-record-turn rec) 0)
                     cutoff)
                 (or (null agent-path)
                     (equal agent-path
                            (niwa-skill-invocation-record-agent-path
                             rec)))))
          records)))
    nil))

(defun niwa-compact-evidence-buffer-active-p (buf)
  "Return non-nil if BUF has an active gptel request."
  (cl-find-if
   (lambda (entry)
     (eq (thread-first (cadr entry)
                       (gptel-fsm-info)
                       (plist-get :buffer))
         buf))
   gptel--request-alist))

(defun niwa-compact-evidence-shift ()
  "Return what turns a logical address into a position in the current buffer.
A sealed address gives a position before the body.  Compaction works with
such positions, and `niwa-compact-evidence-text' reads from them."
  (- (niwa-session-artifacts-content-start (current-buffer)) (niwa-selection-base)))

(defun niwa-compact-evidence-text (begin &optional end)
  "Return the transcript from BEGIN, perhaps sealed, to END or its end."
  (let ((end (or end (point-max))) (shift (niwa-compact-evidence-shift)))
    (if (< begin (+ shift (niwa-selection-base)))
        (niwa-session-seal-text (- begin shift) (- end shift))
      (buffer-substring begin end))))

(defun niwa-compact-evidence--find-in-parts (function)
  "Return FUNCTION's position from the newest sealed part where it finds one."
  (when-let* ((address (niwa-selection-find-in-parts
                        (lambda (_part)
                          (when-let* ((position (funcall function)))
                            (- position (niwa-compact-evidence-shift)))))))
    (+ address (niwa-compact-evidence-shift))))

(defun niwa-compact-evidence-find-boundary ()
  "Find the compaction boundary in the current transcript.
Return the later of the last response end and completed fork-point end,
or nil when neither exists.  Tool/error history through a completed
fork point belongs to the predecessor, not to the pending request.
The boundary may be sealed, see `niwa-compact-evidence-shift'."
  (cl-flet ((find ()
              (let (boundary)
                (dolist (seg (niwa-transcript-segments (point-min) (point-max)))
                  (when (eq (car seg) 'response)
                    (setq boundary (caddr seg))))
                (dolist (span (niwa-transcript-audit-buffer-spans
                               'fork-point (point-min) (point-max)))
                  (setq boundary (max (or boundary (point-min)) (plist-get span :end))))
                boundary)))
    (or (find) (niwa-compact-evidence--find-in-parts #'find))))

(defun niwa-compact-evidence-turn-starts-before (limit &optional body-start)
  "Return complete turn start positions before LIMIT, oldest first.

User-authored text after the previous assistant response begins a turn.
Tool-call/result spans between assistant response chunks do not create a
new turn.  BODY-START defaults to the main-session body start."
  (let ((after-response t)
        ;; The segments arrive in order, so one carried state counts the
        ;; block-depth prefix once for the whole pass.
        (scan-state (niwa-transcript-prompt-scan-state))
        starts)
    (dolist (seg (niwa-transcript-segments
                  (or body-start (niwa-compact-evidence-body-start)) limit))
      (let ((seg-end (min (caddr seg) limit)))
        (when (< (cadr seg) seg-end)
          (pcase (car seg)
            ('response
             (setq after-response t))
            ('user
             (when-let* ((prompt-start
                          (and after-response
                               (niwa-transcript--user-prompt-start
                                (cadr seg) seg-end nil scan-state))))
               (push prompt-start starts)
               (setq after-response nil)))))))
    (nreverse starts)))

(defun niwa-compact-evidence--recent (context invocation)
  "Copy the summary and last CONTEXT turns, scoped to INVOCATION when set."
  (let* ((summary (if invocation (niwa-compact-evidence-agent-summary-bounds invocation)
                    (niwa-session-artifacts-segment-summary-bounds)))
         (body-start (or (plist-get summary :end) (point-min)))
         (starts (niwa-compact-evidence-turn-starts-before (point-max) body-start))
         (tail (if (<= (length starts) context) body-start (car (last starts context)))))
    (niwa-transcript-without-state
     (concat (and summary (buffer-substring (point-min) body-start))
             (and summary (< body-start tail) (eq (char-after body-start) ?\n)
                  (buffer-substring body-start (1+ body-start)))
             (buffer-substring tail (point-max))))))

(defun niwa-compact-evidence-context-snapshot (context)
  "Return the current effective conversation selected by CONTEXT.

CONTEXT is `all', `none', or a positive integer.  The snapshot copies
text properties because gptel uses them to distinguish user, response, and
tool spans.  Exclude current-state deliveries from inherited history.
Positive limits retain the anchored summary, when present, and
the requested number of most recent live turns.  This function reads only the
current buffer, so turns already rotated into compacted segments cannot be
reconstructed into a child conversation."
  (pcase context
    ('none "")
    ('all (niwa-transcript-without-state (niwa-selection-project (point-min) (point-max))))
    ((pred (lambda (value) (and (integerp value) (> value 0))))
     (let ((resolved (niwa-working-context-resolve)) (invocation niwa--agent-invocation))
       (if (not (or (plist-get resolved :project) niwa-selection-sealed))
           (niwa-compact-evidence--recent context invocation)
         ;; Count turns after projection: the selection may reorder them,
         ;; and sealed turns exist only there.
         (let ((text (niwa-selection-project (point-min) (point-max) resolved)))
           (with-temp-buffer
             (niwa--transcript-org-mode)
             (insert text)
             (niwa-compact-evidence--recent context invocation))))))
    (_ (error "Invalid normalized agent context: %S" context))))

(defun niwa-compact-evidence--project (regions resolved session path turns directory &optional exclude)
  "Project selected REGIONS for RESOLVED, excluding tool EXCLUDE if supplied.
SESSION, PATH and preserved TURNS scope skill provenance.  DIRECTORY holds
retained media.  Resolve selection before filtering the delegating call."
  (let ((options
         (list :omit-state t :tool-output-max niwa-compact-evidence-body-tool-output-max
               :tool-results-dir directory
               ;; The live registry has no source or epoch identity.  After
               ;; selection or rotation use only the retained dispatches,
               ;; skill results and summary, never a discarded invocation.
               :skill-provenance
               (when (and (not (plist-get resolved :record)) session (niwa-session-invoked-skills session)
                          (not (niwa-selection-leading-summary niwa--agent-invocation)))
                 (niwa-compact-evidence--skill-provenance session turns path)))))
    (cl-flet ((verbatim (regions)
                (if exclude
                    (apply #'niwa-transcript-project-segments
                           (niwa-compact-evidence--without-call
                            (niwa-transcript-segments (point-min) (point-max)) exclude)
                           :hide-render-data 'facts options)
                  (apply #'niwa-transcript-project-evidence regions options))))
      (cond
       ((plist-get resolved :project)
        (let ((text (string-join (niwa-selection-project-regions regions resolved #'identity) "\n")))
          (with-temp-buffer
            (niwa--transcript-org-mode)
            (insert text)
            (apply #'niwa-transcript-project-segments
                   (niwa-compact-evidence--without-call
                    (niwa-selection-segments (point-min) (point-max)) exclude)
                   :hide-render-data 'facts options))))
       ;; Without a projection need the sealed prefix joins verbatim.
       (niwa-selection-sealed (niwa-selection-call-projected regions resolved #'verbatim))
       (t (verbatim regions))))))

(defun niwa-compact-evidence--without-call (segments id)
  "Return SEGMENTS without the delegating tool call ID."
  (if (not id) segments
    (cl-remove-if (lambda (segment)
                    (and (eq (car segment) 'tool)
                         (equal id (niwa-transcript--tool-id-in-range
                                    (cadr segment) (caddr segment)))))
                  segments)))

(defun niwa-compact-evidence-summary-context-evidence (tool-use-id)
  "Return frozen parent evidence excluding TOOL-USE-ID's tool segment."
  (niwa-compact-evidence--project
   (list (cons (point-min) (point-max))) (niwa-working-context-resolve) niwa--session
   (if niwa--agent-invocation (niwa-agent-invocation-require-path niwa--agent-invocation) "/root")
   0 (niwa-session-tool-results-directory niwa--session) tool-use-id))

(defun niwa-compact-evidence--regions-without-isolated-turns (regions)
  "Return REGIONS with shared-item turns removed.
A sealed turn removes only its live rest here; `niwa-selection-skip' splits
the sealed prefix."
  (let ((isolated (let ((body (niwa-session-artifacts-content-start (current-buffer)))
                        (base (niwa-selection-base)))
                    (nconc (cl-loop for range in (niwa-transcript-audit-facts 'shared)
                                    when (> (plist-get range :end) base)
                                    collect (list :start body :end (+ body (- (plist-get range :end) base))))
                           (niwa-shared-conversation-ranges))))
        result)
    (dolist (region regions)
      (let ((cursor (car region))
            (end (cdr region))
            (body (niwa-session-artifacts-content-start (current-buffer)))
            pieces)
        (dolist (range isolated)
          (let ((range-start (plist-get range :start))
                (range-end (plist-get range :end)))
            (when (and (< range-start end) (> range-end cursor))
              (when (< cursor range-start)
                (push (cons cursor (min range-start end)) pieces))
              (setq cursor (max cursor range-end)))))
        (when (< cursor end)
          (push (cons cursor end) pieces))
        (setq pieces (nreverse pieces))
        ;; The sealed prefix joins at the body start, even when no live text
        ;; precedes the preserved tail there.
        (when (and niwa-selection-sealed (<= (car region) body (cdr region))
                   (not (cl-find-if (lambda (piece) (<= (car piece) body (cdr piece))) pieces)))
          (setq pieces (sort (cons (cons body body) pieces) #'car-less-than-car)))
        (setq result (nconc result pieces))))
    result))

(defun niwa-compact-evidence--turns (from limit body)
  "Return (WHOLE . STARTS), the turn starts from FROM to LIMIT, oldest first.
They may be sealed and may include earlier ones.  WHOLE is where history
starts: BODY, or nil unless all sealed parts were read.  Parts are read back,
each once, until a response before FROM settles which prompts start a turn."
  (if (not niwa-selection-sealed)
      (cons body (niwa-compact-evidence-turn-starts-before limit body))
    (let ((shift (niwa-compact-evidence-shift)) (child niwa--agent-invocation)
          (source (current-buffer)) (end limit))
      (with-temp-buffer
        (cl-loop
         for (begin . older) on (with-current-buffer source
                                  (cons (niwa-selection-base)
                                        (reverse (mapcar #'niwa-sealed-part-begin (niwa-selection-sealed-parts)))))
         for origin = (+ begin shift)
         when (< origin end) do
         (goto-char (point-min))
         (insert (with-current-buffer source (niwa-compact-evidence-text origin end)))
         until (or (not older)
                   (and (< origin (min from end))
                        (assq 'response (niwa-transcript-segments (point-min) (- (min from end) origin -1)))))
         do (setq end (min end origin))
         finally return
         (let* ((offset (- origin (point-min)))
                (whole (cond (older nil) (child (- body offset))
                             (t (niwa-compact-evidence-body-start)))))
           (mapcar (lambda (at) (and at (+ at offset)))
                   (cons whole (niwa-compact-evidence-turn-starts-before
                                (point-max) (or whole (point-min)))))))))))

(defun niwa-compact-evidence-tail-start (limit aggressive &optional body-start)
  "Return tail start before LIMIT, or LIMIT when AGGRESSIVE.
The tail starts after the response preceding the preserved recent turns.
If keeping `niwa-compact-evidence-tail-turns' turns would exceed
`niwa-compact-evidence-tail-budget', older preserved turns are dropped,
down to none: a single agentic turn can outgrow the budget on its own, and
preserving it verbatim would leave nothing for compaction to reclaim.
BODY-START defaults to the main-session body start.  The tail may start in
a sealed part, see `niwa-compact-evidence-shift'."
  (let ((max-turns (max 0 niwa-compact-evidence-tail-turns)))
    (if (or aggressive (zerop max-turns))
        limit
      (pcase-let*
          ((budget-chars
            (* 4 (round (* niwa-compact-evidence-tail-budget
                           (niwa-compact-estimation-usable-tokens)))))
           (`(,whole . ,starts)
            (niwa-compact-evidence--turns (- limit budget-chars) limit
                                          (or body-start (niwa-compact-evidence-body-start))))
           ;; Text before the first start, as a child's own task turn, is
           ;; kept only together with all later turns.
           ;; ponytail: whole-turn granularity, so a lone oversized turn loses
           ;; its tail entirely; cut at a segment boundary inside the turn if
           ;; keeping the most recent tool calls verbatim turns out to matter.
           (start (or (cl-find-if (lambda (start) (<= (- limit start) budget-chars))
                                  (append (and whole starts (<= (length starts) max-turns) (list whole))
                                          (last starts max-turns)))
                      limit)))
        (or (cl-loop with shift = (niwa-compact-evidence-shift)
                     for (from . to) in
                     (nconc (cl-loop for range in (niwa-transcript-audit-facts 'shared)
                                     collect (cons (+ shift (plist-get range :start)) (+ shift (plist-get range :end))))
                            (cl-loop for range in (niwa-shared-conversation-ranges)
                                     collect (cons (plist-get range :start) (plist-get range :end))))
                     when (< from start to) return from)
            start)))))

(defun niwa-compact-evidence-pending-text-from-prompt-buffer ()
  "Return pending request text from the current prompt buffer.

The prompt buffer may already contain expanded mentions and injected
system reminders, so source-buffer positions are not reliable here."
  (when-let* ((start (niwa-compact-evidence-find-boundary)))
    (buffer-substring start (point-max))))

(defun niwa-compact-evidence-prefix-before-pending (pending-text)
  "Return current buffer text before the reattached PENDING-TEXT."
  (let ((boundary (niwa-compact-evidence-find-boundary)))
    (unless boundary
      (when (and pending-text
                 (not (string-empty-p pending-text))
                 (string-suffix-p
                  (substring-no-properties pending-text)
                  (buffer-substring-no-properties (point-min) (point-max))))
        (setq boundary (- (point-max) (length pending-text)))))
    (when boundary
      (buffer-substring (point-min) boundary))))

(defun niwa-compact-evidence--marker-range-live-p (start end)
  "Return non-nil when START and END delimit a live marker range."
  (and (markerp start)
       (markerp end)
       (marker-buffer start)
       (marker-buffer end)
       (<= (marker-position start) (marker-position end))))

(defun niwa-compact-evidence-rebuild-prompt-buffer
    (prompt-buffer source-buffer source-pending-text
                   prompt-history-start prompt-pending-start)
  "Rebuild PROMPT-BUFFER after SOURCE-BUFFER has been compacted.

SOURCE-PENDING-TEXT identifies the pending prompt in SOURCE-BUFFER.
PROMPT-HISTORY-START and PROMPT-PENDING-START delimit the old transcript
span.  Only that span is replaced, so prompt transforms that ran while
compaction was in flight remain in place."
  (let ((compacted-prefix
         (with-current-buffer source-buffer
           (niwa-compact-evidence-prefix-before-pending source-pending-text))))
    (with-current-buffer prompt-buffer
      (let ((inhibit-read-only t))
        (if (and compacted-prefix
                 (niwa-compact-evidence--marker-range-live-p
                  prompt-history-start prompt-pending-start))
            (progn
              (delete-region prompt-history-start prompt-pending-start)
              (goto-char prompt-history-start)
              (insert compacted-prefix))
          (erase-buffer)
          (insert-buffer-substring source-buffer))
        (dolist (range (niwa-shared-conversation-ranges))
          (add-text-properties (plist-get range :start) (plist-get range :end)
                               '(gptel ignore)))))))

(defun niwa-compact-evidence-cleared-through (resolved)
  "Return the end of a selected nonempty prefix in RESOLVED."
  (when-let* ((record (plist-get resolved :record))
              ((> (plist-get record :frontier) 0)))
    (plist-get resolved :end)))

(defun niwa-compact-evidence-previous-summary (&optional resolved)
  "Return the leading compaction summary body, or nil, using RESOLVED."
  (when-let* ((body (plist-get (niwa-selection-leading-summary) :body))
              ((not (niwa-compact-evidence-cleared-through
                     (or resolved (niwa-working-context-resolve))))))
    (niwa-session-artifacts-strip-summary-handoff-prefix
     (string-trim
      (niwa--strip-hook-audit-blocks body)))))

(defun niwa-compact-evidence-body-start ()
  "Return the position after the leading summary block, if present."
  (if-let* ((bounds (niwa-session-artifacts-segment-summary-bounds)))
      (plist-get bounds :end)
    (point-min)))

(defun niwa-compact-evidence-agent-task-heading (&optional invocation)
  "Return INVOCATION's own persisted task-heading position, or nil.

Only the runtime marks the initial heading.  A matching Org example in
inherited context is not authority.  Check the drawer as well, so a stale
or edited mark cannot silently move the boundary."
  (when-let* ((invocation (or invocation
                              niwa--agent-invocation))
              (path (niwa-agent-invocation-require-path invocation)))
    (save-excursion
      (save-match-data
        (goto-char (point-min))
        (when-let* ((mark (text-property-search-forward 'niwa-agent-task path t)))
          (goto-char (prop-match-beginning mark))
          (when (looking-at-p (format "^\\* Agent Task: .*\n:PROPERTIES:\n:%s: %s\n:END:$"
                                      (regexp-quote niwa-agent-task-path-property)
                                      (regexp-quote path)))
            (point)))))))

(defun niwa-compact-evidence-agent-summary-bounds (&optional invocation)
  "Return INVOCATION's anchored agent-summary bounds, or nil."
  (save-excursion
    (when-let* ((task-heading
                 (niwa-compact-evidence-agent-task-heading invocation)))
      (goto-char task-heading)
      (when (re-search-forward "^#\\+begin_summary\\b.*$" nil t)
        (let ((begin (match-beginning 0))
              (body-begin (match-end 0)))
          (when (re-search-forward "^#\\+end_summary\\b.*$" nil t)
            (list :begin begin
                  :body-begin (1+ body-begin)
                  :body-end (match-beginning 0)
                  :end (match-end 0))))))))

(defun niwa-compact-evidence-archived-tool-use-ids (begin end)
  "Return live tool-use ids removed within BEGIN..END.
This includes both concrete tool rows and durable execution archives carried
forward by an earlier compaction."
  (let ((position begin)
        ids)
    (while (< position end)
      (let ((property (get-text-property position 'gptel)))
        (when (and (consp property)
                   (eq (car property) 'tool)
                   (stringp (cdr property)))
          (cl-pushnew (cdr property) ids :test #'equal)))
      (setq position
            (or (next-single-property-change position 'gptel nil end)
                end)))
    (dolist (record
             (niwa-transcript-audit-records
              (buffer-substring begin end)
              'execution-archive))
      (when-let* ((tool-use-id (plist-get record :tool-use-id)))
        (cl-pushnew tool-use-id ids :test #'equal)))
    (nreverse ids)))

(defun niwa-compact-evidence-current-tool-batch-start (info body-start)
  "Return the start of INFO's current transcript tool batch.
Only search from BODY-START so inherited parent history cannot become the
pending continuation.  The batch before it may be sealed."
  (let ((ids
         (delq nil
               (mapcar
                (lambda (call)
                  (and (listp call) (plist-get call :id)))
                (plist-get info :tool-use))))
        batch-start
        found)
    (dolist (segment
             (niwa-transcript-segments (max body-start (point-min)) (point-max)))
      (when (and (not found) (eq (car segment) 'tool))
        (if (cl-some
             (lambda (id)
               (member id
                       (niwa-compact-evidence-archived-tool-use-ids
                        (cadr segment) (caddr segment))))
             ids)
            (setq found (or batch-start
                            (max body-start
                                 (or (niwa-compact-evidence--find-in-parts
                                      (lambda ()
                                        (caddr (assq 'tool (nreverse (niwa-transcript-segments
                                                                      (point-min) (point-max)))))))
                                     body-start))))
          (setq batch-start (caddr segment)))))
    found))

(defun niwa-compact-evidence-resolution (target)
  "Resolve TARGET once on selection or direct native application.
Agent WAIT constructs a private target even when no compaction is admitted."
  (or (plist-get target :resolved)
      (let ((resolved (niwa-working-context-resolve)))
        (when (plist-get target :invocation)
          (setf (plist-get target :resolved) resolved)
          (when (niwa-compact-evidence-cleared-through resolved)
            (setf (plist-get target :previous-summary) nil)))
        resolved)))

(defun niwa-compact-evidence-select (target limit aggressive)
  "Return TARGET's projected evidence selection ending at LIMIT.
AGGRESSIVE selects whether to preserve the ordinary recent-turn tail."
  (when (and (plist-get target :resolved)
             (not (equal (plist-get target :source-tick) (buffer-modified-tick))))
    (niwa-selection-fail))
  (let* ((resolved (niwa-selection-skip (niwa-compact-evidence-resolution target)
                                        (niwa-transcript-audit-facts 'shared)))
         (record (plist-get resolved :record))
         (body-start (plist-get target :body-start))
         ;; A reordered selection is one indivisible prefix, including any
         ;; inherited task and prior summary.  Neither may be restored twice.
         (shift (niwa-compact-evidence-shift))
         (covered (and (niwa-compact-evidence-cleared-through resolved)
                       (+ shift (plist-get resolved :covered))))
         (body-start (cond ((not covered) body-start)
                           (niwa-selection-sealed shift)
                           (t (plist-get resolved :begin))))
         (ordinary (niwa-compact-evidence-tail-start limit aggressive body-start))
         ;; Keep moved groups together; an unprojected tail must not resurrect
         ;; a discarded result or split an exchange across the rotation.
         (tail-start (if (and covered (< ordinary covered))
                         (or (cl-find-if (lambda (pos) (>= pos covered))
                                         (cdr (niwa-compact-evidence--turns covered limit body-start)))
                             limit)
                       ordinary))
         (body (+ shift (niwa-selection-base)))
         (resolved (niwa-selection-skip
                    resolved (and niwa-selection-sealed (< tail-start body)
                                  (list (list :start (- tail-start shift) :end (niwa-selection-base))))))
         (regions (niwa-compact-evidence--regions-without-isolated-turns
                   (append (unless covered (plist-get target :history-prefix-regions))
                           (list (if niwa-selection-sealed
                                     (cons (point-min) (max body tail-start))
                                   (cons body-start (max body-start tail-start)))))))
         (turns (niwa-compact-evidence-preserved-tail-turn-count tail-start limit aggressive)))
    (when (and record (or (not (eq (plist-get target :invocation) niwa--agent-invocation))
                          (> covered limit)))
      (niwa-selection-fail))
    (list :content (niwa-compact-evidence--project
                    regions resolved (plist-get target :prompt-session)
                    (plist-get target :skill-agent-path) turns (plist-get target :tool-results-dir))
          :history-regions regions :preserved-tail-turns turns :tail-start tail-start)))

(defun niwa-compact-evidence-preserved-tail-turn-count (tail-start limit aggressive)
  "Return the number of complete user-authored requests in retained tail.
TAIL-START and LIMIT delimit the retained tail.  AGGRESSIVE means no
tail is retained."
  (if aggressive
      0
    (let ((text (niwa-compact-evidence-text tail-start limit)))
      (with-temp-buffer
        (insert text)
        (length (niwa-compact-evidence-turn-starts-before (point-max) (point-min)))))))

(provide 'niwa-compact-evidence)

;;; niwa-compact-evidence.el ends here
