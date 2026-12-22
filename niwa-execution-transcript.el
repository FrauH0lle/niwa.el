;;; niwa-execution-transcript.el -- Durable execution transcript state -*- lexical-binding: t -*-

;;; Commentary:

;; Owns durable bash execution render data, compaction archive records, and
;; terminal reconciliation.  Live progress presentation remains in
;; niwa-view-stream.el; segment publication remains in
;; niwa-session-artifacts.el.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'niwa-tool-render-data)
(require 'niwa-transcript-audit)
(require 'niwa-utilities)

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-artifact-present-p
                  "niwa-session-artifacts" (session logical &optional committed-only))
(declare-function niwa-session-artifacts-publish-transcript-state
                  "niwa-session-artifacts"
                  (session root-buffer transcript-path content checkpoint
                           &optional coding prepared token begin))
(declare-function niwa-session-artifacts-read-artifact
                  "niwa-session-artifacts"
                  (session logical &optional committed-only))
(declare-function niwa-session-artifacts-read-transcript-segment
                  "niwa-session-artifacts" (session descriptor &optional paged))
(declare-function niwa-session-artifacts-stabilize-gptel-bounds
                  "niwa-session-artifacts" ())
(declare-function niwa-session-artifacts-transcript-segment-identity
                  "niwa-session-artifacts" (session descriptor))
(declare-function niwa-session-artifacts-transcript-segments
                  "niwa-session-artifacts"
                  (session live-buffer &optional agent-transcript-p))
(autoload 'niwa-session-artifacts-artifact-present-p
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-publish-transcript-state
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-read-artifact
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-read-transcript-segment "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-stabilize-gptel-bounds
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-transcript-segments "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-transcript-segment-identity
  "niwa-session-artifacts")

;; `niwa-session-codec'
(declare-function niwa-session-codec-portable-authority-p
                  "niwa-session-codec" (session))
(autoload 'niwa-session-codec-portable-authority-p
  "niwa-session-codec")

;; `niwa-session-publication'
(declare-function niwa-session-publication-defer
                  "niwa-session-publication" (session preparation &optional failure token))
(autoload 'niwa-session-publication-defer "niwa-session-publication")

;; `niwa-session-persistence'
(declare-function niwa-session-persistence-autosave-soon
                  "niwa-session-persistence" (buffer))
(declare-function niwa-session-persistence-checkpoints-active-p
                  "niwa-session-persistence" ())
(autoload 'niwa-session-persistence-autosave-soon
  "niwa-session-persistence")
(autoload 'niwa-session-persistence-checkpoints-active-p
  "niwa-session-persistence")

;; `niwa-session-seal'
(autoload 'niwa-session-seal-execution-ids "niwa-session-seal")
(autoload 'niwa-session-seal-executions "niwa-session-seal")

;; `niwa-structs'
(defvar niwa-selection-sealed)

;; `niwa-transcript-restore'
(declare-function niwa-transcript-restore-properties
                  "niwa-transcript-restore" (&optional only-if-missing))
(autoload 'niwa-transcript-restore-properties "niwa-transcript-restore")

;; `org'
(defvar org-agenda-file-menu-enabled)

(defvar-local niwa-execution-transcript--pending-terminals nil
  "Tool render-data updates waiting for their transcript rows.")

(defvar-local niwa-execution-transcript--queued-retry nil
  "Ticket for this buffer's queued pending-terminal retry, or nil.")

(defvar-local niwa-execution-transcript--completion-index nil
  "(TICK . TABLE) mapping tool-use ids to their newest recorded render data.")

(defvar-local niwa-execution-transcript--archived-rows nil
  "Execution tool-use ids whose rows were explicitly removed by compaction.")

(defun niwa-execution-transcript--status (facts)
  "Return visual status for terminal execution FACTS."
  (cond
   ((memq (plist-get facts :outcome) '(success no-match different false))
    'success)
   ;; A requested stop is neutral; the outcome fact stays `failure'.
   ((memq (plist-get facts :termination) '(stopped owner-stopped interrupted))
    'cancelled)
   (t 'error)))

(defun niwa-execution-transcript-terminal-render-data (event)
  "Return durable terminal render data projected from EVENT."
  (let* ((facts (copy-tree (plist-get event :facts)))
         (observation (plist-get event :observation)))
    (append
     facts
     (list :status (if (plist-get observation :error)
                       'error
                     (niwa-execution-transcript--status facts))
           :live-execution-p nil
           :output-preview-truncated-p
           (plist-get event :whole-output-truncated-p)
           :permission-approvals
           (copy-tree (plist-get observation :permission-approvals))
           :execution-error (copy-tree (plist-get observation :error))
           :execution-output
           (copy-sequence (or (plist-get event :whole-output) ""))))))

(defvar niwa-execution-transcript--segment-breadcrumbs
  (make-hash-table :test #'equal)
  "Archived segment content identity -> its breadcrumb keys.")

(defconst niwa-execution-transcript--segment-breadcrumbs-limit 256
  "Maximum number of archived segments whose breadcrumb keys are retained.")

(defun niwa-execution-transcript-breadcrumb-keys (buffer)
  "Return (OWNER . EXECUTION-ID) for each completion breadcrumb of BUFFER.
Sealed ones come from the frame, without reading a part."
  (with-current-buffer buffer
    (save-restriction
      (widen)
      (mapcar (lambda (record)
                (cons (plist-get record :owner) (plist-get record :execution-id)))
              (nconc (niwa-transcript-audit-records
                      (buffer-substring (point-min) (point-max))
                      'execution-breadcrumb)
                     (niwa-transcript-audit-facts 'sealed-breadcrumbs))))))

(defun niwa-execution-transcript--segment-breadcrumb-keys (session descriptor)
  "Return breadcrumb keys of SESSION's archived segment DESCRIPTOR, or nil.
Keys are cached by the segment's content identity, a published hash or file
stat, rather than reread and parsed for every completion."
  (let* ((identity (niwa-session-artifacts-transcript-segment-identity
                    session descriptor))
         (cached (if identity
                     (gethash identity niwa-execution-transcript--segment-breadcrumbs
                              :missing)
                   :missing)))
    (if (not (eq cached :missing))
        cached
      (when-let* ((older (condition-case nil
                             (niwa-session-artifacts-read-transcript-segment
                              session descriptor t)
                           (error nil))))
        (let ((keys (unwind-protect
                        (niwa-execution-transcript-breadcrumb-keys older)
                      (kill-buffer older))))
          (when identity
            (when (>= (hash-table-count niwa-execution-transcript--segment-breadcrumbs)
                      niwa-execution-transcript--segment-breadcrumbs-limit)
              (clrhash niwa-execution-transcript--segment-breadcrumbs))
            (puthash identity keys niwa-execution-transcript--segment-breadcrumbs))
          keys)))))

(defun niwa-execution-transcript--breadcrumb-present-p (record)
  "Return non-nil when this receiving transcript already contains RECORD.
Completion retries after compaction must not create a second breadcrumb in
the new segment of the same transcript."
  (let ((key (cons (plist-get record :owner) (plist-get record :execution-id))))
    (or (member key (niwa-execution-transcript-breadcrumb-keys (current-buffer)))
        (when niwa--session
          (cl-some (lambda (descriptor)
                     (and (eq (plist-get descriptor :status) 'readable)
                          (not (plist-get descriptor :current-p))
                          (member key (niwa-execution-transcript--segment-breadcrumb-keys
                                       niwa--session descriptor))))
                   (niwa-session-artifacts-transcript-segments
                    niwa--session (current-buffer)))))))

(defun niwa-execution-transcript--persist-terminal-record
    (record &optional terminal-data token)
  "Persist RECORD beside the current transcript without saving unsent edits.
The visited buffer remains authoritative in memory.  Update only its last
published file with the hidden record and, when TERMINAL-DATA is provided,
the matching original bash row; do not publish an unsent in-memory draft.
TOKEN authorizes only the current publication preparation."
  (when-let* ((path buffer-file-name))
    (let* ((session (or niwa--session
                        (error "Transcript has no session")))
           (relative (file-relative-name
                      path (niwa-session-save-path session)))
           (coding (or buffer-file-coding-system 'utf-8-unix)))
      (when (and (niwa-session-codec-portable-authority-p session)
                 (niwa-session-artifacts-artifact-present-p
                  session relative))
        (with-temp-buffer
          (setq buffer-file-coding-system coding)
          (insert
           (decode-coding-string
            (niwa-session-artifacts-read-artifact session relative)
            coding))
          ;; Bare: the user's Org hooks cost 45 of 80 ms on a 2.9 MB copy.
          (let ((org-agenda-file-menu-enabled nil)) (niwa--transcript-org-mode))
          (niwa-transcript-restore-properties)
          (when terminal-data
            (niwa-tool-render-data-update
             (current-buffer) (plist-get record :tool-use-id) terminal-data))
          (unless (if (eq (plist-get record :type) 'execution-breadcrumb)
                      (niwa-execution-transcript--breadcrumb-present-p record)
                    (niwa-execution-transcript--completion-record-p
                     (plist-get record :tool-use-id) record))
            (goto-char (point-max))
            (insert (niwa--format-hook-audit-record record))
            (niwa-session-artifacts-stabilize-gptel-bounds)
            (niwa-session-artifacts-publish-transcript-state
             session (niwa-session-root-buffer session) path
             (buffer-substring-no-properties (point-min) (point-max))
             ;; These are committed bytes plus an audit, not a freeze of
             ;; the receiving live conversation.  Retain pending mail.
             nil coding nil token)))
        (set-visited-file-modtime)
        t))))

(defun niwa-execution-transcript--record-breadcrumb (event)
  "Record one completion for terminal yielded EVENT.
The event's execution identity is absent for foreground commands.  This
record carries no output copy: the tool row and retained artifact own it.
During a turn, place it at the response marker or before any prose still
streaming there.  An idle transcript receives it at its end.

The record reaches disk with the transcript's next checkpoint, like the
running turn's own output: the in-flight checkpoint while a request runs,
or one queued here otherwise.  Publishing it at once re-read,
re-parsed and republished the whole transcript for one line, a 225 ms
stall per yielded command on a long session."
  (when-let* ((data-buffer (plist-get event :data-buffer))
              ((buffer-live-p data-buffer))
              (facts (plist-get event :facts))
              (execution-id (plist-get facts :execution-id))
              (tool-use-id (plist-get event :tool-use-id)))
    (with-current-buffer data-buffer
      (save-restriction
        (widen)
        (let* ((inhibit-read-only t)
               (record (list :type 'execution-breadcrumb
                             :execution-id execution-id
                             :tool-use-id tool-use-id
                             :owner (plist-get event :owner)
                             :command (plist-get facts :command)
                             :facts (copy-tree facts)
                             :source-target buffer-file-name
                             :emitted-at (plist-get event :emitted-at))))
          (unless (niwa-execution-transcript--breadcrumb-present-p record)
            (let* ((text (niwa--format-hook-audit-record record))
                   (active-position
                    (niwa--insert-at-active-response data-buffer text t)))
              (unless active-position
                (save-excursion
                  (goto-char (point-max))
                  (insert text)))
              (set-buffer-modified-p t)
              ;; In-flight checkpoints carry it.  Without them an idle
              ;; editor may receive no input, and so no auto-save, for hours.
              (when (and niwa--session
                         (niwa-session-save-path niwa--session)
                         (not (niwa-session-persistence-checkpoints-active-p)))
                (niwa-session-persistence-autosave-soon data-buffer)))))))))

(defun niwa-execution-transcript--replace-archived-record
    (tool-use-id replacement)
  "Replace current buffer's archived TOOL-USE-ID with REPLACEMENT.
When an earlier failed live publication already retained REPLACEMENT, remove
only the stale archive so a later retry does not leave two completions."
  (when-let* ((span
               (cl-find-if
                (lambda (candidate)
                  (equal
                   (plist-get (plist-get candidate :record) :tool-use-id)
                   tool-use-id))
                (niwa-transcript-audit-spans
                 (buffer-substring (point-min) (point-max))
                 'execution-archive))))
    (let ((begin (+ (point-min) (plist-get span :start)))
          (end (+ (point-min) (plist-get span :end))))
      (delete-region begin end)
      (unless (niwa-execution-transcript--completion-record-p
               tool-use-id replacement)
        (goto-char begin)
        (insert (niwa--format-hook-audit-record replacement)))
      t)))

(defun niwa-execution-transcript--completion-record-p
    (tool-use-id &optional expected)
  "Return non-nil when the current transcript completed TOOL-USE-ID.
When EXPECTED is non-nil, require the durable record to equal it."
  (cl-some
   (lambda (record) (or (null expected) (equal record expected)))
   (niwa-transcript-audit-facts
    'executions
    (lambda (stub)
      (and (eq (plist-get stub :type) 'execution-completion)
           (equal (plist-get stub :tool-use-id) tool-use-id))))))

(defun niwa-execution-transcript--nested-tool-use-id-p (tool-use-id)
  "Return non-nil for a nested child TOOL-USE-ID.
The PTC driver assigns child ids by appending a slash and call number to
the parent's tool-use id; unlike the parent, these have no gptel segment."
  (and (stringp tool-use-id)
       (string-match-p "/[0-9]+\\'" tool-use-id)))

(defun niwa-execution-transcript--record-nested-terminal
    (data-buffer event render-data &optional token)
  "Keep nested EVENT's terminal RENDER-DATA durable without a child tool row.
The enclosing tool row holds the child's initial output; the hidden
completion holds its updated bounded output when it settles after the call.
TOKEN belongs to the current publication preparation."
  (when (buffer-live-p data-buffer)
    (with-current-buffer data-buffer
      (save-restriction
        (widen)
        (let* ((inhibit-read-only t)
               (modified-p (buffer-modified-p))
               (tool-use-id (plist-get event :tool-use-id))
               (record (list :type 'execution-completion
                             :tool-use-id tool-use-id
                             :owner (plist-get event :owner)
                             :render-data render-data)))
          (unless (niwa-execution-transcript--completion-record-p
                   tool-use-id record)
            (let ((persisted-p
                   (condition-case err
                       (niwa-execution-transcript--persist-terminal-record
                        record nil token)
                     (error
                      (niwa-diagnostic-warning
                       (niwa-diagnostic-scope (or (plist-get event :session) data-buffer))
                       'niwa
                       (format "Could not publish nested execution %s: %s"
                               tool-use-id (error-message-string err))
                       :warning)
                      nil))))
              (save-excursion
                (goto-char (point-max))
                (insert (niwa--format-hook-audit-record record)))
              (set-buffer-modified-p (or modified-p (not persisted-p))))))))))

(defun niwa-execution-transcript--record-archived-terminal
    (data-buffer event render-data &optional token)
  "Record terminal EVENT in DATA-BUFFER after its original row was archived.
RENDER-DATA is retained in the hidden transcript audit record.
TOKEN belongs to the current publication preparation."
  (when (buffer-live-p data-buffer)
    (with-current-buffer data-buffer
      (save-restriction
        (widen)
        (let* ((inhibit-read-only t)
               (modified-p (buffer-modified-p))
               (tool-use-id (plist-get event :tool-use-id))
               (path buffer-file-name)
               (durable
                (and path
                     (niwa-session-codec-portable-authority-p
                      (or niwa--session
                          (error "Transcript has no session")))))
               (replacement
                (list :type 'execution-completion
                      :tool-use-id tool-use-id
                      :owner (plist-get event :owner)
                      :render-data render-data))
               (marker-table niwa-execution-transcript--archived-rows))
          (when durable
            (let ((session niwa--session)
                  (coding (or buffer-file-coding-system 'utf-8-unix)))
              (with-temp-buffer
                (setq buffer-file-coding-system coding)
                (insert
                 (decode-coding-string
                  (niwa-session-artifacts-read-artifact
                   session
                   (file-relative-name
                    path (niwa-session-save-path session)))
                  coding))
                (let ((org-agenda-file-menu-enabled nil))
                  (niwa--transcript-org-mode))
                (niwa-transcript-restore-properties)
                (unless
                    (or
                     (niwa-execution-transcript--replace-archived-record
                      tool-use-id replacement)
                     (niwa-execution-transcript--completion-record-p
                      tool-use-id replacement))
                  (error "Persisted execution record missing: %s" tool-use-id))
                (niwa-session-artifacts-stabilize-gptel-bounds)
                (niwa-session-artifacts-publish-transcript-state
                 session (niwa-session-root-buffer session) path
                 (buffer-substring-no-properties (point-min) (point-max))
                 ;; Only enrich the committed archive; do not checkpoint
                 ;; unsaved live fields or retire pending consumption.
                 nil coding nil token)))
            ;; The atomic rename changed the visited file.  Refresh the
            ;; buffer's baseline before applying the same replacement in
            ;; memory, otherwise Emacs may report a spurious file-supersession
            ;; conflict.
            (set-visited-file-modtime))
          (save-excursion
            (unless
                (or (niwa-execution-transcript--replace-archived-record
                     tool-use-id replacement)
                    (niwa-execution-transcript--completion-record-p
                     tool-use-id replacement))
              (error "Archived execution record missing: %s" tool-use-id)))
          (when path
            (niwa-session-artifacts-stabilize-gptel-bounds))
          ;; Without a durable workspace only an ordinary save keeps the row.
          (set-buffer-modified-p (or modified-p (and path (not durable))))
          (when (hash-table-p marker-table)
            (remhash tool-use-id marker-table)))))))

(defun niwa-execution-transcript-prepare-archive
    (data-buffer tool-use-ids)
  "Return a compaction plan for TOOL-USE-IDS removed from DATA-BUFFER.
Inspect archived records once per call, only when a live row is missing.
A row that polled an execution keeps `running' after it ended; archive it as
a reopen would, since nothing will settle it."
  (niwa-execution-transcript-retry-pending-terminals data-buffer)
  (let (archived live completed)
    (dolist (tool-use-id tool-use-ids)
      (when-let* ((render-data
                   (or (niwa-tool-render-data-for-tool
                        data-buffer tool-use-id)
                       (when (buffer-live-p data-buffer)
                         (unless archived
                           (setq archived (make-hash-table :test #'equal))
                           (with-current-buffer data-buffer
                             (save-restriction
                               (widen)
                               (dolist (record
                                        (niwa-transcript-audit-records
                                         (buffer-substring (point-min) (point-max))))
                                 (when (memq (plist-get record :type)
                                             '(execution-archive execution-completion))
                                   (let ((id (plist-get record :tool-use-id)))
                                     (when (or (eq (plist-get record :type)
                                                   'execution-completion)
                                               (not (gethash id archived)))
                                       (puthash id record archived))))))))
                         (copy-tree
                          (plist-get (gethash tool-use-id archived)
                                     :render-data)))
                       ;; A rotation of a sealed transcript archives its sealed rows too.
                       (when (buffer-live-p data-buffer)
                         (with-current-buffer data-buffer
                           (niwa-transcript-audit-facts 'render-data tool-use-id)))))
                  ((or (plist-get render-data :execution-id)
                       (plist-get render-data :live-execution-p))))
        ;; Public execution facts exist even without a view.  A renderer's
        ;; progress flag is not the authority for command completion.
        (if (memq (plist-get render-data :state) '(queued running stopping))
            (push (cons tool-use-id render-data) live)
          (push (cons tool-use-id render-data) completed))))
    (when live
      (with-current-buffer data-buffer
        (save-restriction
          (widen)
          (let ((ended (append (niwa-session-seal-execution-ids niwa-selection-sealed)
                               (cl-loop for (_ id . state) in (niwa-session-seal-executions (point-min) (point-max))
                                        when (eq state 'settled) collect id))))
            (dolist (entry live)
              (when (member (plist-get (cdr entry) :execution-id) ended)
                (setq live (remq entry live))
                (push (cons (car entry)
                            (plist-put (plist-put (copy-sequence (cdr entry)) :state 'archived)
                                       :live-execution-p nil))
                      completed)))))))
    (list :live (nreverse live) :completed (nreverse completed))))

(defun niwa-execution-transcript-archive-text (plan)
  "Return durable hidden transcript records for archive PLAN."
  (concat
   (mapconcat
    (lambda (entry)
      (niwa--format-hook-audit-record
       (list :type 'execution-archive
             :tool-use-id (car entry)
             :render-data (cdr entry))))
    (plist-get plan :live)
    "")
   (mapconcat
    (lambda (entry)
      (niwa--format-hook-audit-record
       (list :type 'execution-completion
             :tool-use-id (car entry)
             :render-data (cdr entry))))
    (plist-get plan :completed)
    "")))

(defun niwa-execution-transcript-commit-archive
    (data-buffer plan)
  "Commit execution row archive PLAN after DATA-BUFFER compaction succeeds."
  (when (buffer-live-p data-buffer)
    (with-current-buffer data-buffer
      (when-let* ((live (plist-get plan :live)))
        (unless (hash-table-p niwa-execution-transcript--archived-rows)
          (setq-local niwa-execution-transcript--archived-rows
                      (make-hash-table :test #'equal)))
        (dolist (entry live)
          (puthash (car entry) t
                   niwa-execution-transcript--archived-rows))))))

(defun niwa-execution-transcript--archived-row-p
    (data-buffer tool-use-id)
  "Return non-nil when DATA-BUFFER archived TOOL-USE-ID."
  (when (buffer-live-p data-buffer)
    (with-current-buffer data-buffer
      (and (hash-table-p niwa-execution-transcript--archived-rows)
           (gethash tool-use-id
                    niwa-execution-transcript--archived-rows)))))

(defun niwa-execution-transcript--pending-table (data-buffer)
  "Return DATA-BUFFER's pending terminal table, creating it if needed."
  (when (buffer-live-p data-buffer)
    (with-current-buffer data-buffer
      (unless (hash-table-p niwa-execution-transcript--pending-terminals)
        (setq-local niwa-execution-transcript--pending-terminals
                    (make-hash-table :test #'equal)))
      niwa-execution-transcript--pending-terminals)))

(defun niwa-execution-transcript-pending-render-data
    (data-buffer tool-use-id)
  "Return unsettled or retained completion data for TOOL-USE-ID in DATA-BUFFER."
  (when (buffer-live-p data-buffer)
    (with-current-buffer data-buffer
      (or (and (hash-table-p niwa-execution-transcript--pending-terminals)
               (copy-tree
                (plist-get
                 (gethash tool-use-id
                          niwa-execution-transcript--pending-terminals)
                 :render-data)))
          (copy-tree
           (gethash tool-use-id
                    (niwa-execution-transcript--completion-index)))
          ;; Only a row on a sealed page asks for a sealed completion.
          (plist-get
           (car (niwa-transcript-audit-facts
                 'earlier-executions
                 (lambda (stub)
                   (and (eq (plist-get stub :type) 'execution-completion)
                        (equal tool-use-id (plist-get stub :tool-use-id))))))
           :render-data)))))

(defun niwa-execution-transcript--completion-index ()
  "Return the buffer's newest unsealed completion render data by tool-use id.
A view asks once per bash row on every streamed update; parsing the whole
transcript for each question made long turns quadratic.  Rebuild only
after the text changes."
  (let ((tick (buffer-chars-modified-tick)))
    (unless (eql tick (car niwa-execution-transcript--completion-index))
      (let ((table (make-hash-table :test #'equal)))
        (save-restriction
          (widen)
          ;; Later records replace earlier ones: the newest completion wins.
          (dolist (record (niwa-transcript-audit-records
                           (buffer-substring (point-min) (point-max))
                           'execution-completion))
            (puthash (plist-get record :tool-use-id)
                     (plist-get record :render-data) table)))
        (setq niwa-execution-transcript--completion-index
              (cons tick table))))
    (cdr niwa-execution-transcript--completion-index)))

(defun niwa-execution-transcript-store-pending-terminal
    (data-buffer event render-data)
  "Retain EVENT's RENDER-DATA until its durable row is ready."
  (when-let* ((table
               (niwa-execution-transcript--pending-table data-buffer)))
    (let ((tool-use-id (plist-get event :tool-use-id)))
      (puthash tool-use-id
               (list :event event :render-data render-data)
               table))))

(defun niwa-execution-transcript--defer-terminal-retry (data-buffer token)
  "Queue a fresh retry of DATA-BUFFER if TOKEN does not own its busy gate."
  (when-let* ((session niwa--session)
              ((niwa-session-save-path session))
              ((niwa-session-codec-portable-authority-p session)))
    (if (eq (car niwa-execution-transcript--queued-retry) session)
        ;; Only the running preparation can supply TOKEN.
        (not token)
      (let ((ticket (list session)))
        (cl-labels ((clear-ticket ()
                      (when (buffer-live-p data-buffer)
                        (with-current-buffer data-buffer
                          (when (eq niwa-execution-transcript--queued-retry ticket)
                            (setq niwa-execution-transcript--queued-retry nil)
                            (eq niwa--session session))))))
          (setq niwa-execution-transcript--queued-retry ticket)
          (if (niwa-session-publication-defer
               session
               (lambda (token)
                 (when (clear-ticket)
                   (niwa-execution-transcript--retry-pending-terminals data-buffer token)))
               (lambda (err)
                 (when (clear-ticket)
                   (niwa-diagnostic-warning
                    (niwa-diagnostic-scope session) 'niwa (error-message-string err) :warning)))
               token)
              t
            (clear-ticket)
            nil))))))

(defun niwa-execution-transcript--retry-pending-terminals (data-buffer token)
  "Persist pending updates in DATA-BUFFER, using the preparation's TOKEN.
Update live rows immediately; defer only work that can publish committed bytes."
  (when (buffer-live-p data-buffer)
    (with-current-buffer data-buffer
      (when (hash-table-p niwa-execution-transcript--pending-terminals)
        (let (settled)
          (maphash
           (lambda (tool-use-id pending)
             (let ((event (plist-get pending :event))
                   (render-data (plist-get pending :render-data))
                   writing-archive-p)
               ;; One unsettled entry must not abort the sweep, and this
               ;; runs before the caller releases its turn.
               (condition-case err
                   (cond
                    ((niwa-tool-render-data-update
                      data-buffer tool-use-id render-data)
                     (push (cons tool-use-id pending) settled))
                    (t
                     (let ((route
                            (cond
                             ((niwa-execution-transcript--archived-row-p
                               data-buffer tool-use-id) 'archived)
                             ((niwa-execution-transcript--nested-tool-use-id-p
                               tool-use-id) 'nested))))
                       (when (and route
                                  (not (niwa-execution-transcript--defer-terminal-retry
                                        data-buffer token))
                                  (pcase route
                                    ('archived
                                     (setq writing-archive-p t)
                                     (niwa-execution-transcript--record-archived-terminal
                                      data-buffer event render-data token)
                                     t)
                                    ('nested
                                     (niwa-execution-transcript--record-nested-terminal
                                      data-buffer event render-data token)
                                     t)))
                         (push (cons tool-use-id pending) settled)))))
                 (error
                  (when writing-archive-p
                    (niwa-execution-transcript--retain-archived-terminal
                     data-buffer event render-data))
                  (niwa-diagnostic-warning
                   (niwa-diagnostic-scope (or (plist-get event :session) data-buffer))
                   'niwa
                   (format "Could not settle pending execution %s: %s"
                           tool-use-id (error-message-string err))
                   :warning)))))
           niwa-execution-transcript--pending-terminals)
          (pcase-dolist (`(,tool-use-id . ,pending) settled)
            ;; A callback while publishing may have replaced this entry.
            (when (eq pending (gethash tool-use-id niwa-execution-transcript--pending-terminals))
              (remhash tool-use-id niwa-execution-transcript--pending-terminals))))))))

(defun niwa-execution-transcript-retry-pending-terminals (data-buffer)
  "Persist pending tool updates whose rows exist in DATA-BUFFER."
  (niwa-execution-transcript--retry-pending-terminals data-buffer nil))

(defun niwa-execution-transcript-retry-terminals (&rest _args)
  "Persist pending tool updates in the current data buffer."
  (niwa-execution-transcript-retry-pending-terminals (current-buffer))
  nil)

(defun niwa-execution-transcript--retain-archived-terminal (data-buffer event render-data)
  "Keep EVENT's RENDER-DATA in DATA-BUFFER for an ordinary save after failure."
  (when (buffer-live-p data-buffer)
    (with-current-buffer data-buffer
      (save-restriction
        (widen)
        (let* ((inhibit-read-only t)
               (tool-use-id (plist-get event :tool-use-id))
               (replacement (list :type 'execution-completion
                                  :tool-use-id tool-use-id
                                  :owner (plist-get event :owner)
                                  :render-data render-data)))
          (unless (or (condition-case nil
                          (niwa-execution-transcript--replace-archived-record tool-use-id replacement)
                        (error nil))
                      (niwa-execution-transcript--completion-record-p tool-use-id replacement))
            (save-excursion
              (goto-char (point-max))
              (insert (niwa--format-hook-audit-record replacement))))
          (set-buffer-modified-p t))))))

(defun niwa-execution-transcript-handle-event (event)
  "Persist terminal bash EVENT in its authoritative transcript row.
Always return nil; only the mailbox sink may acknowledge durable delivery."
  (let ((type (plist-get event :type))
        (tool-use-id (plist-get event :tool-use-id))
        (data-buffer (plist-get event :data-buffer)))
    (when (and (eq type 'terminal) tool-use-id)
      (let ((render-data
             (niwa-execution-transcript-terminal-render-data event)))
        (cond
         ((niwa-tool-render-data-update
           data-buffer tool-use-id render-data)
          (when-let* ((table
                       (niwa-execution-transcript--pending-table
                        data-buffer)))
            (remhash tool-use-id table)))
         ((niwa-execution-transcript--archived-row-p
           data-buffer tool-use-id)
          (if (with-current-buffer data-buffer
                (niwa-execution-transcript--defer-terminal-retry data-buffer nil))
              (niwa-execution-transcript-store-pending-terminal data-buffer event render-data)
            (condition-case err
                (niwa-execution-transcript--record-archived-terminal data-buffer event render-data)
              (error
               (niwa-execution-transcript--retain-archived-terminal data-buffer event render-data)
               (niwa-execution-transcript-store-pending-terminal data-buffer event render-data)
               (niwa-diagnostic-warning
                (niwa-diagnostic-scope (or (plist-get event :session) data-buffer))
                'niwa
                (format "Could not persist archived execution %s: %s"
                        tool-use-id (error-message-string err))
                :warning)))))
         ((niwa-execution-transcript--nested-tool-use-id-p tool-use-id)
          (condition-case err
              (niwa-execution-transcript--record-nested-terminal
               data-buffer event render-data)
            (error
             (niwa-execution-transcript-store-pending-terminal
              data-buffer event render-data)
             (niwa-diagnostic-warning
              (niwa-diagnostic-scope (or (plist-get event :session) data-buffer))
              'niwa
              (format "Could not retain nested execution %s: %s"
                      tool-use-id (error-message-string err))
              :warning))))
         (t
          (niwa-execution-transcript-store-pending-terminal
           data-buffer event render-data)))
        (condition-case err
            (niwa-execution-transcript--record-breadcrumb event)
          (error
           (niwa-diagnostic-warning
            (niwa-diagnostic-scope (or (plist-get event :session) data-buffer))
            'niwa
            (format "Could not persist execution completion %s: %s"
                    tool-use-id (error-message-string err))
            :warning))))))
  nil)

(provide 'niwa-execution-transcript)

;;; niwa-execution-transcript.el ends here
