;;; niwa-note-change.el -- Prepared note changes -*- lexical-binding: t -*-

;;; Commentary:

;; Note-session source patches settle immediately as durable proposals.  User
;; commands later apply them through the normal patch transaction and review.
;; Recorded application pairs support checked reversal without Rewind.

;;; Code:

(require 'cl-lib)
(require 'niwa-change)
(require 'niwa-notes)
(require 'niwa-note-draft)
(require 'niwa-persistence)
(require 'niwa-reminders)
(require 'niwa-tool-patch)
(require 'niwa-session-artifacts)
(require 'niwa-session-control-transfer)
(require 'niwa-session-persistence)
(require 'niwa-session-publication)

;; `niwa-note-conversation'
(declare-function niwa-note-conversation-display "niwa-note-conversation" (note view &optional origin))
(autoload 'niwa-note-conversation-display "niwa-note-conversation")
(declare-function niwa-note-conversation-rerun "niwa-note-conversation" (session run))
(autoload 'niwa-note-conversation-rerun "niwa-note-conversation")

(declare-function niwa-patch-review-start "niwa-patch-review" (proposal callback data-buffer))

;; `niwa-session-rewind'
(autoload 'niwa-session-artifacts-read-backup "niwa-session-artifacts")

(defvar niwa-note-change--applying nil
  "Proposal IDs actively applying in this Emacs.")

(defun niwa-note-change-record (proposal changes data-buffer &optional before)
  "Capture PROPOSAL and CHANGES owned by DATA-BUFFER's current turn.
Use the supplied BEFORE snapshots instead of reading source when non-nil."
  (with-current-buffer data-buffer
    (let ((session niwa--session)
          (proposal (copy-tree proposal))
          (changes (copy-tree changes)))
      (cl-remf proposal :baseline)
      (dolist (operation (plist-get proposal :operations))
        (cl-remf operation :baseline-content))
      (unless before
        (setq before (mapcar (lambda (change)
                               (or (plist-get change :before)
                                   (niwa-change-snapshot (plist-get change :path))))
                             changes)))
      (dolist (change changes)
        (cl-remf change :before)
        (when (plist-get change :bytes)
          (cl-remf change :content)))
      (list :id (niwa--create-uuid)
            :session-id (niwa-session-session-id session)
            :turn (if niwa--current-request
                      (niwa-current-turn session)
                    (or (niwa-session-turn-count session) 0))
            :proposal proposal :changes changes
            :before (copy-tree before)))))

(defun niwa-note-change--base-extent (note record)
  "Return NOTE's zero-based line extent in RECORD's base coordinates."
  (with-current-buffer (overlay-buffer note)
    (save-restriction
      (widen)
      (when-let* ((before (cl-find buffer-file-name (plist-get record :before)
                                  :key (lambda (item) (plist-get item :path)) :test #'equal)))
        (let* ((start (1- (line-number-at-pos (overlay-start note))))
               (end (line-number-at-pos (max (overlay-start note) (1- (overlay-end note)))))
               (bytes (encode-coding-string
                       (buffer-substring-no-properties (point-min) (point-max))
                       buffer-file-coding-system))
               (base (or (plist-get before :bytes) ""))
               (mapped (car (niwa-change-map-extents bytes base (list (cons start end)))))
               (touched (plist-get mapped :touched)))
          (list :path buffer-file-name
                :start-line (apply #'min (plist-get mapped :start) (mapcar #'car touched))
                :end-line (apply #'max (plist-get mapped :end) (mapcar #'cdr touched))))))))

(defun niwa-note-change--touches-p (note record)
  "Return non-nil when RECORD changes NOTE's marked source lines."
  (with-current-buffer (overlay-buffer note)
    (save-restriction
      (widen)
      (when-let* ((change (cl-find buffer-file-name (plist-get record :changes)
                                  :key (lambda (item) (plist-get item :path)) :test #'equal)))
        (or (eq 'delete (plist-get change :action))
            (let* ((before (cl-find buffer-file-name (plist-get record :before)
                                    :key (lambda (item) (plist-get item :path)) :test #'equal))
                   (current (niwa-note-change--source-snapshot
                             (if (plist-get record :draft-id)
                                 (niwa-change-snapshot buffer-file-name)
                               before)))
                   (after (plist-put
                           (copy-sequence before) :bytes
                           (or (plist-get change :bytes)
                               (encode-coding-string (plist-get change :content) 'utf-8-unix))))
                   (prepared (niwa-change-prepare before after current))
                   (start (1- (line-number-at-pos (overlay-start note))))
                   (end (line-number-at-pos (max (overlay-start note) (1- (overlay-end note))))))
              (cond
               ((plist-get prepared :ranges)
                (cl-some (lambda (run) (niwa-change-overlap-p start end (car run) (cadr run)))
                         (plist-get prepared :ranges)))
               ((plist-get prepared :conflicts) t)
               (t (plist-get (car (niwa-change-map-extents
                                   (or (plist-get current :bytes) "")
                                   (or (plist-get (plist-get prepared :after) :bytes) "")
                                   (list (cons start end)))) :touched)))))))))

(defun niwa-note-prepare-change (proposal changes data-buffer)
  "Hold PROPOSAL and CHANGES for DATA-BUFFER's notes without writing source.
Return an ordinary tool result immediately; no tool callback is retained."
  (let* ((session (buffer-local-value 'niwa--session data-buffer))
         (workspace (niwa-session-workspace session))
         (id (niwa-session-session-id session))
         (notes (cl-remove-if-not
                 (lambda (entry)
                   (equal id (plist-get (plist-get entry :properties)
                                        'niwa-note-session-id)))
                 (niwa-notes-open workspace)))
         (record (niwa-note-change-record proposal changes data-buffer)))
    (unless notes (error "No open note owns this conversation"))
    (setq notes (niwa-notes-resolve-entries notes workspace))
    ;; New-file-only work still belongs to the requesting conversation.
    (setq notes (or (cl-remove-if-not
                     (lambda (note) (niwa-note-change--touches-p note record)) notes)
                    notes))
    (setq record (plist-put record :note-extents
                            (delq nil (mapcar (lambda (note)
                                                (niwa-note-change--base-extent note record))
                                              notes))))
    (with-current-buffer data-buffer
      (when niwa--current-request
        (let ((snapshots (niwa-request-file-snapshots niwa--current-request)))
          (dolist (before (plist-get record :before))
            (let ((path (plist-get before :path)))
              (when (equal (gethash path snapshots 'missing) (plist-get before :bytes))
                (remhash path snapshots)))))))
    (niwa-note-hold-change notes record)
    (niwa-instruction-store-flush t)
    (let* ((result (niwa-tool-patch-result proposal changes))
           (text (plist-get result :result)))
      (plist-put result :result
                 (concat "Prepared change ready; source files are unchanged. "
                         "The user can apply, review, or merge later.\n\n" text))
      result)))

(defun niwa-note-change--frozen-paths (proposal)
  "Return explicitly edited origin paths and relative names in PROPOSAL."
  (let ((root (plist-get proposal :root)) paths)
    (unless (and (stringp root) (file-name-absolute-p root) (not (file-remote-p root)))
      (error "Note draft proposal needs a local origin root"))
    (dolist (operation (plist-get proposal :operations))
      (let* ((name (plist-get operation :rel-path))
             (path (and (stringp name) (expand-file-name name root))))
        (unless (and (eq (plist-get operation :kind) 'update)
                     (not (plist-get operation :resource-path-p))
                     (not (plist-get operation :move-path))
                     path (not (string-empty-p name))
                     (not (niwa-tool-patch-resource-address-p name))
                     (equal name (file-relative-name path root))
                     (not (string-prefix-p "../" name))
                     (not (equal name "..")) (not (assoc path paths)))
          (error "Note draft proposal needs distinct existing file updates: %s" name))
        (push (cons path name) paths)))
    (nreverse paths)))

(defun niwa-note-change--frozen-record (proposal paths pairs prior data-buffer)
  "Make a new record from PAIRS and PRIOR, replacing only explicit PATHS.
PROPOSAL identifies the draft checkpoint; DATA-BUFFER owns the new revision."
  (cl-labels ((untouched (items key)
                (cl-remove-if (lambda (item) (assoc (funcall key item) paths)) items)))
    (let ((operations (untouched (plist-get (plist-get prior :proposal) :operations)
                                 #'niwa-tool-patch-physical-path))
          (changes (untouched (plist-get prior :changes) (lambda (item) (plist-get item :path))))
          (before (untouched (plist-get prior :before) (lambda (item) (plist-get item :path))))
          seen)
      (dolist (pair pairs)
        (let* ((base (plist-get pair :before))
               (after (plist-get pair :after))
               (path (plist-get base :path))
               (name (cdr (assoc path paths)))
               (mode (plist-get base :mode)))
          (unless (and name (not (member path seen)) (equal path (plist-get after :path))
                       (eq t (plist-get base :exists)) (eq t (plist-get after :exists))
                       (integerp mode) (equal mode (plist-get after :mode))
                       (stringp (plist-get base :bytes)) (stringp (plist-get after :bytes)))
            (error "Unsupported frozen Note draft update: %s" (or name path)))
          (push path seen)
          (unless (niwa-change-same-p base after)
            (let* ((last-coding-system-used nil)
                   (old (decode-coding-string (plist-get base :bytes) 'undecided))
                   (coding last-coding-system-used)
                   (new-bytes (plist-get after :bytes))
                   (new (decode-coding-string new-bytes coding))
                   (hunks (niwa-tool-patch-hunks-from-content old new)))
              (unless (and hunks
                           (equal new-bytes (encode-coding-string
                                             (niwa-tool-patch-apply-hunks old hunks name) coding)))
                (error "Frozen Note draft update cannot be reviewed as text: %s" name))
              (push (list :kind 'update :path path :rel-path name :hunks hunks) operations)
              (push (list :path path :action 'write :bytes (copy-sequence new-bytes) :mode mode)
                    changes)
              (push (list :path path :exists t :bytes (copy-sequence (plist-get base :bytes)) :mode mode)
                    before)))))
      (cond
       ((and (not (cl-set-exclusive-or changes (plist-get prior :changes) :test #'equal))
             (not (cl-set-exclusive-or before (plist-get prior :before) :test #'equal)))
        prior)
       (changes
        (let ((record (niwa-note-change-record
                       (list :root (plist-get proposal :root) :operations operations)
                       changes data-buffer before)))
          (plist-put record :draft-id (plist-get proposal :draft-id))))))))

(defun niwa-note-change--publish-frozen (updates workspace)
  "Publish note UPDATES in WORKSPACE without retrying a failed proposal."
  (let ((dirty (memq workspace niwa-instruction-store--dirty)) staged outcome)
    (unwind-protect
        (progn
          (let ((niwa-instruction-store--inhibit t))
            (dolist (update updates)
              (push update staged)
              (niwa-note-hold-change (list (car update)) (nth 3 update))))
          (setq outcome (niwa-instruction-store-sync workspace))
          (unless (memq outcome '(written unchanged merged))
            (error "Could not publish the frozen Note draft proposal (%s)" (car-safe outcome))))
      ;; A merged/refused store result already installed authoritative state.
      (unless (or (memq outcome '(written unchanged merged stale))
                  (eq (car-safe outcome) 'refused))
        (let ((niwa-instruction-store--inhibit t))
          (pcase-dolist (`(,note ,old ,attention ,record) staged)
            (when (and (overlay-buffer note)
                       (eq (overlay-get note 'niwa-note-prepared-change) record)
                       (eq (overlay-get note 'niwa-note-attention-state) (and record 'ready)))
              (niwa-note-hold-change
               (list note) old (lambda (live) (overlay-put live 'niwa-note-attention-state attention))))))
        (when dirty (niwa-instruction-store-touch workspace))))))

(defun niwa-note-prepare-frozen-change (proposal pairs data-buffer)
  "Publish PROPOSAL's origin-addressed frozen PAIRS for the Note in DATA-BUFFER.
PROPOSAL has an origin :root, a stable :draft-id and root-relative operations.
PAIRS are `(:before SNAPSHOT :after SNAPSHOT)' for changed explicit paths.
An explicit path without a pair is back at its checkpoint.  Return the waiting
record or nil if no change remains.  Signal failure without replaying or
modifying the accepted private draft."
  (let* ((session (buffer-local-value 'niwa--session data-buffer))
         (workspace (niwa-session-workspace session))
         (id (niwa-session-session-id session))
         (draft (plist-get proposal :draft-id))
         (paths (niwa-note-change--frozen-paths proposal))
         notes observed prior updates)
    (unless (and (niwa-session-note-conversation session) (stringp draft))
      (error "Frozen proposal needs an owning Note draft session"))
    (niwa-session-artifacts-assert-new-mutation-authority session)
    (niwa-instruction-store-observe workspace)
    (setq notes (niwa-notes-resolve-entries
                 (cl-remove-if-not
                  (lambda (entry)
                    (equal id (plist-get (plist-get entry :properties) 'niwa-note-session-id)))
                  (niwa-notes-open workspace)) workspace))
    (unless notes (error "No open note owns this conversation"))
    (dolist (note notes)
      (let ((waiting (overlay-get note 'niwa-note-prepared-change)))
        (push (cons note waiting) observed)
        (when (and (equal draft (plist-get waiting :draft-id))
                   (equal id (plist-get waiting :session-id)))
          (when (and prior (not (equal (plist-get prior :id) (plist-get waiting :id))))
            (error "Several waiting proposals belong to this Note draft"))
          (when (or (not prior) (plist-get waiting :apply-attempt))
            (setq prior waiting)))))
    (let* ((record (niwa-note-change--frozen-record proposal paths pairs prior data-buffer))
           (targets (and record (not (eq record prior))
                         (or (cl-remove-if-not (lambda (note) (niwa-note-change--touches-p note record))
                                               notes)
                             notes))))
      (unless (eq record prior)
        (when record
          (setq record (plist-put record :note-extents
                                  (delq nil (mapcar (lambda (note) (niwa-note-change--base-extent note record))
                                                    targets)))))
        (when (and prior (or (niwa-note-change-recovery session prior)
                             (member (plist-get prior :id) niwa-note-change--applying)))
          (error "Resolve this Note's interrupted or active Apply before proposing another change"))
        (dolist (note notes)
          (let ((waiting (overlay-get note 'niwa-note-prepared-change))
                (target (memq note targets))
                (old (cdr (assq note observed))))
            (when (and (or target (and old (equal (plist-get prior :id) (plist-get old :id))))
                       (not (and (overlay-buffer note) (eq waiting old))))
              (error "The waiting Note change changed during preparation"))
            (when (and waiting target
                       (not (equal (plist-get prior :id) (plist-get waiting :id))))
              (error "Another prepared change is waiting on this Note; settle it first"))
            (when (or target (and waiting (equal (plist-get prior :id) (plist-get waiting :id))))
              (push (list note waiting (overlay-get note 'niwa-note-attention-state)
                          (and target record)) updates))))
        (niwa-note-change--publish-frozen (nreverse updates) workspace))
      record)))

(defun niwa-note-change--note (&optional note)
  "Return live NOTE, the source note at point, or this conversation's note."
  (let* ((data (if (buffer-live-p niwa--data-buffer) niwa--data-buffer (current-buffer)))
         (session (buffer-local-value 'niwa--session data))
         (workspace (and session (niwa-session-workspace session))))
    (setq note
          (or note
              (niwa--highest-priority-instruction (niwa--instructions-at (point)))
              (when session
                (when-let* ((entries (cl-remove-if-not
                                     (lambda (entry)
                                       (equal (niwa-session-session-id session)
                                              (plist-get (plist-get entry :properties)
                                                         'niwa-note-session-id)))
                                     (niwa-notes-open workspace)))
                            (entry (or (cl-find-if
                                        (lambda (entry)
                                          (plist-get (plist-get entry :properties)
                                                     'niwa-note-prepared-change)) entries)
                                       (car entries))))
                  (niwa-note-resolve (plist-get entry :uuid) workspace)))))
    (unless (niwa-note-overlay-p note)
      (user-error "No live note here"))
    note))

(defun niwa-note-change--record (note)
  "Return NOTE's waiting change, or refuse."
  (or (overlay-get note 'niwa-note-prepared-change)
      (user-error "No prepared change for this note")))

(defun niwa-note-change--source-snapshot (disk)
  "Return DISK's snapshot with visiting source text, including unsaved edits."
  (let ((snapshot (copy-sequence disk)))
    (when-let* ((buffer (find-buffer-visiting (plist-get disk :path)))
                ((buffer-modified-p buffer)))
      (with-current-buffer buffer
        (unless (verify-visited-file-modtime buffer)
          (user-error "File changed on disk; reconcile unsaved edits before applying or reverting %s"
                      (plist-get disk :path)))
        (save-restriction
          (widen)
          (when (unencodable-char-position (point-min) (point-max) buffer-file-coding-system)
            (user-error "Save %s first: its coding cannot write some characters"
                        (plist-get disk :path)))
          (setq snapshot (plist-put snapshot :exists t))
          (setq snapshot
                (plist-put snapshot :bytes
                           (encode-coding-string
                            (buffer-substring-no-properties (point-min) (point-max))
                            buffer-file-coding-system))))))
    snapshot))

(defun niwa-note-change--saved (path)
  "Refuse to replace or save a dirty buffer visiting PATH."
  (when-let* ((buffer (niwa-change--visiting-buffer path))
              ((buffer-modified-p buffer)))
    (user-error "Unsaved buffer for %s; save it yourself or omit it in review" path)))

(defun niwa-note-change--image (change before)
  "Return the exact file snapshot CHANGE would write over BEFORE."
  (let ((write (eq (plist-get change :action) 'write)))
    (list :path (plist-get change :path) :exists write
          :bytes (when write (or (plist-get change :bytes)
                                 (encode-coding-string (plist-get change :content) 'utf-8-unix)))
          :mode (when write (or (plist-get change :mode) (plist-get before :mode)
                               (default-file-modes))))))

(defun niwa-note-change--plan (note &optional selected review-snapshots)
  "Prepare NOTE's waiting changes against current source, without writes.
In review, prepare only SELECTED against the pinned REVIEW-SNAPSHOTS."
  (let ((record (niwa-note-change--record note))
        changes conflicts)
    (when (and (not review-snapshots)
               (or (eq 'stale (niwa-notes-attention-state note))
                   (cl-some
                    (lambda (entry)
                      (let ((props (plist-get entry :properties)))
                        (and (equal (plist-get record :id)
                                    (plist-get (plist-get props 'niwa-note-prepared-change) :id))
                             (eq 'stale (plist-get props 'niwa-note-attention-state)))))
                    (niwa-notes-open
                     (niwa--instruction-buffer-workspace (overlay-buffer note))))))
      (user-error "Change stale; ask in the conversation or merge"))
    (dolist (change (or selected (plist-get record :changes)))
      (let* ((path (plist-get change :path))
             (before (cl-find path (plist-get record :before)
                              :key (lambda (item) (plist-get item :path)) :test #'equal))
             (disk (niwa-change-snapshot path))
             (extents (cl-remove-if-not
                       (lambda (extent) (equal path (plist-get extent :path)))
                       (plist-get record :note-extents)))
             (after (niwa-note-change--image change before))
             (prepared (niwa-change-prepare before after disk)))
        (niwa-note-change--saved path)
        (when (and review-snapshots
                   (not (niwa-change-same-p disk (cdr (assoc path review-snapshots)))))
          (user-error "Source changed during review: %s; reopen the review" path))
        (when extents
          (cond
           ((not (eq (plist-get before :exists) (plist-get disk :exists)))
            (push (list :path path :start-line 1 :end-line 1) conflicts))
           (t
            (dolist (mapped (niwa-change-map-extents
                             (or (plist-get before :bytes) "") (or (plist-get disk :bytes) "")
                             (mapcar (lambda (extent)
                                       (cons (plist-get extent :start-line)
                                             (plist-get extent :end-line))) extents)))
              (dolist (run (plist-get mapped :touched))
                (cl-pushnew (list :path path :start-line (1+ (car run))
                                  :end-line (max (1+ (car run)) (cdr run))) conflicts :test #'equal))))))
        (setq conflicts (append conflicts (plist-get prepared :conflicts)))
        (unless (plist-get prepared :conflicts)
          (let* ((result (plist-get prepared :after))
                 (buffer (find-buffer-visiting path))
                 (coding (if buffer (buffer-local-value 'buffer-file-coding-system buffer)
                           (if (plist-get disk :exists)
                               (cdr (niwa-change-text disk)) 'utf-8-unix))))
            (push (list :path path :before disk
                        :action (if (plist-get result :exists) 'write 'delete)
                        :bytes (plist-get result :bytes)
                        :content (and (plist-get result :exists)
                                      (decode-coding-string (plist-get result :bytes) coding))
                        :mode (plist-get result :mode)) changes)))))
    (when conflicts
      (niwa-note-mark-stale note)
      (user-error "Change stale at %s; ask in the conversation or merge"
                  (mapconcat (lambda (conflict)
                               (format "%s:%d-%d" (plist-get conflict :path)
                                       (plist-get conflict :start-line)
                                       (plist-get conflict :end-line))) conflicts ", ")))
    (nreverse changes)))

(defun niwa-note-change--data (note record)
  "Resolve RECORD's preparing session for NOTE."
  (let ((id (plist-get record :session-id)))
    (or (niwa-session-control-transfer-root-buffer-for-id id)
        (niwa-session-persistence-resume-id
         (niwa--instruction-buffer-workspace (overlay-buffer note)) id)
        (user-error "Note conversation is unavailable: %s" id))))

(defun niwa-note-change--intent-name (record)
  "Return the session artifact name for RECORD's Apply intent."
  (concat "note-apply-" (secure-hash 'sha256 (plist-get record :id)) ".eld"))

(defun niwa-note-change--disk-state (path pair)
  "Classify PATH against the two published snapshots in PAIR."
  (condition-case nil
      (if (and (equal path (plist-get (car pair) :path))
               (equal path (plist-get (cdr pair) :path)))
          (let ((current (niwa-change-snapshot path)))
            (cond ((file-symlink-p path) 'changed)
                  ;; A failed existence probe alone does not prove a deletion.
                  ((and (not (plist-get current :exists))
                        (directory-files (file-name-directory path) nil
                                         (concat "\\`" (regexp-quote (file-name-nondirectory path)) "\\'") t))
                   'unknown)
                  ((niwa-change-same-p current (car pair)) 'before)
                  ((niwa-change-same-p current (cdr pair)) 'accepted)
                  (t 'changed)))
        'unknown)
    (error 'unknown)))

(defun niwa-note-change-recovery (session record)
  "Return RECORD's interrupted Apply in SESSION as (ALL-BEFORE . REPORT), or nil."
  (let* ((attempt (plist-get record :apply-attempt))
         (logical (niwa-note-change--intent-name record))
         (present (condition-case nil
                      (niwa-session-artifacts-artifact-present-p session logical t)
                    (error 'unknown))))
    (when (or attempt present)
      (let* ((paths (or (plist-get attempt :paths)
                        (mapcar (lambda (change) (plist-get change :path)) (plist-get record :changes))))
             (pairs
              (condition-case nil
                  (when (and attempt (eq present t))
                    (let ((bytes (niwa-session-artifacts-read-artifact session logical t)))
                      (when (equal (plist-get attempt :digest) (secure-hash 'sha256 bytes))
                        (let ((intent (car (read-from-string (decode-coding-string bytes 'utf-8-unix)))))
                          (when (cl-every (lambda (key) (equal (plist-get intent key) (plist-get record key)))
                                          '(:id :session-id :turn))
                            (plist-get intent :pairs))))))
                (error nil)))
             (states (mapcar (lambda (path) (cons path (niwa-note-change--disk-state path (pop pairs)))) paths))
             (all-before (and states (cl-every (lambda (entry) (eq (cdr entry) 'before)) states))))
        (cons all-before
              (format "Apply interrupted: %s. %s"
                      (mapconcat (lambda (entry) (format "%s (%s)" (car entry) (cdr entry))) states ", ")
                      (if all-before "No selected file differs from its before image"
                        "Check the files manually; nothing replayed")))))))

(defun niwa-note-change--check-recovery (session record &optional confirm)
  "Report SESSION's interrupted RECORD, and require CONFIRM for a fresh Apply."
  (when-let* ((recovery (niwa-note-change-recovery session record)))
    (unless (car recovery) (user-error "%s" (cdr recovery)))
    (message "%s" (cdr recovery))
    (when (and confirm (not (yes-or-no-p "All selected files match their before images.  Apply again? ")))
      (user-error "Apply cancelled"))))

(defun niwa-note-change--compare-test-run (binding run &optional prediction)
  "Compare RUN to the checkout for BINDING, or use PREDICTION's pending pairs."
  (let* ((tested (plist-get run :revision))
         (result (plist-get run :result))
         (command (plist-get run :command))
         (ignore-change (cl-some (lambda (pair)
                                   (equal ".gitignore" (file-name-nondirectory
                                                        (plist-get (car pair) :path))))
                                 prediction))
         (revision (and (stringp tested) (not ignore-change)
                        (condition-case err
                            (niwa-note-draft-revision binding (plist-get binding :origin) prediction)
                          (error (message "niwa: Could not compare draft revision: %s"
                                          (error-message-string err))
                                 nil))))
         (match (and revision (equal tested revision))))
    (list :summary (cond
                    ((not run) "No draft test recorded.")
                    (ignore-change "Apply changes ignore rules; comparison will follow Apply.")
                    ((and match (eq result 'passed)) (format "Matches the draft run of `%s` (exit 0)." command))
                    ((eq tested 'changed) "Could not compare: draft inputs changed after the recorded command.")
                    ((eq tested 'not-captured) (format "Draft inputs were not captured for `%s`." command))
                    ((not revision) "Could not compare the accepted bytes with the draft run.")
                    ((not match) "Accepted bytes differ from the last draft run.")
                    (t (format "Matches the draft run of `%s`, but no pass was verified." command)))
          :tested-revision (and (stringp tested) tested) :revision revision :draft-result result :match match)))

(defun niwa-note-change--test-evidence (session record pairs)
  "Compare SESSION's tested draft to RECORD's proposed accepted PAIRS."
  (if (not (plist-get record :draft-id))
      (list :summary "No draft test recorded.")
    (let* ((binding (niwa-session-draft session))
           (root (niwa-note-draft-session-root session))
           (_ (unless (equal root (plist-get record :draft-id))
                (user-error "This change's draft is unavailable; nothing applied")))
           (run (niwa-note-draft-last-run binding))
           (run (when run
                  (plist-put run :revision
                             (condition-case err
                                 (niwa-note-draft-tested-revision session run)
                               (error (message "niwa: Could not verify draft run: %s"
                                               (error-message-string err))
                                      nil)))))
           (prediction (niwa-note-change--compare-test-run binding run pairs)))
      (when (and run (not (and (plist-get prediction :match) (eq (plist-get run :result) 'passed)))
                 (not noninteractive))
        (pcase (read-char-choice (concat (plist-get prediction :summary)
                                         "  [r] Rerun current draft  [a] Apply  [q] Cancel ")
                                 '(?r ?a ?q))
          (?r (niwa-note-conversation-rerun session run)
              (user-error "Rerunning in the draft; Apply again after it finishes"))
          (?q (user-error "Apply cancelled"))))
      (plist-put prediction :run run))))

(defun niwa-note-change--commit (note record plan)
  "Commit NOTE's changes from PLAN and retain exact pairs under RECORD's turn."
  (let* ((workspace (niwa--instruction-buffer-workspace (overlay-buffer note)))
         (uuid (overlay-get note 'niwa-uuid))
         (id (plist-get record :session-id))
         (data (niwa-note-change--data note record))
         (session (buffer-local-value 'niwa--session data))
         (turn (plist-get record :turn))
         (proposal-id (plist-get record :id))
         (logical (niwa-note-change--intent-name record)))
    (when (member proposal-id niwa-note-change--applying)
      (user-error "This proposal is already applying"))
    (let ((niwa-note-change--applying (cons proposal-id niwa-note-change--applying)))
      (niwa-session-artifacts-assert-new-mutation-authority session)
      (niwa-instruction-store-observe workspace)
      (setq note (niwa-note-resolve uuid workspace))
      (unless (and note (equal proposal-id
                               (plist-get (niwa-note-change--record note) :id)))
        (user-error "The waiting change changed; reopen its review"))
      (niwa-note-change--check-recovery session (niwa-note-change--record note) t)
      (let* ((changes (funcall plan note))
             (pairs (mapcar (lambda (change)
                              (let ((before (plist-get change :before)))
                                (cons before (niwa-note-change--image change before)))) changes))
             (offered (plist-get record :changes))
             (as-proposed (and (= (length pairs) (length offered))
                               (cl-every (lambda (change)
                                           (let* ((path (plist-get change :path))
                                                  (base (cl-find path (plist-get record :before)
                                                                 :key (lambda (item) (plist-get item :path))
                                                                 :test #'equal)))
                                             (cl-find (niwa-note-change--image change base) pairs
                                                      :key #'cdr :test #'niwa-change-same-p))) offered)))
             (test-evidence (niwa-note-change--test-evidence session record pairs))
             (intent (list :id proposal-id :session-id id :turn turn
                           :as-proposed as-proposed :offered (length offered) :pairs pairs
                           :test-preflight (list :tested-revision (plist-get test-evidence :tested-revision)
                                                 :predicted-revision (plist-get test-evidence :revision)
                                                 :draft-result (plist-get test-evidence :draft-result))))
             (bytes (encode-coding-string (niwa-session-artifacts-printed-value intent) 'utf-8-unix))
             (attempt (list :digest (secure-hash 'sha256 bytes)
                            :paths (mapcar (lambda (change) (plist-get change :path)) changes)))
             files)
        (dolist (change changes) (niwa-note-change--saved (plist-get change :path)))
        ;; The application can be interrupted between any two renames.  Publish
        ;; the exact accepted result before creating the first such window.
        (niwa-session-artifacts-publish-transcript-state
         session data (file-name-concat (niwa-session-save-path session) logical)
         bytes nil 'no-conversion)
        (niwa-note-mark-applying record attempt workspace)
        (unless (memq (niwa-instruction-store-sync workspace) '(written unchanged merged))
          (user-error "Could not commit Note Apply evidence; nothing written"))
        (niwa-instruction-store-observe workspace)
        (setq note (niwa-note-resolve uuid workspace))
        (unless (and note
                     (let ((waiting (niwa-note-change--record note)))
                       (and (equal proposal-id (plist-get waiting :id))
                            (equal attempt (plist-get waiting :apply-attempt)))))
          (user-error "The waiting change changed during Apply; reopen its review"))
        (dolist (change changes)
          (when-let* ((buffer (niwa-change--visiting-buffer (plist-get change :path))))
            (with-current-buffer buffer (undo-boundary))))
        (niwa-change-commit changes :keep-links t :before-write #'niwa-note-change--saved
                            :check-at-write t)
        (setq test-evidence (niwa-note-change--compare-test-run
                             (niwa-session-draft session) (plist-get test-evidence :run)))
        (dolist (change changes)
          (when-let* ((buffer (niwa-change--visiting-buffer (plist-get change :path))))
            (with-current-buffer buffer (undo-boundary))))
        (niwa-session-artifacts-record-applied
         session turn changes :application-backups (not (equal id (overlay-get note 'niwa-note-session-id)))
         :accepted (mapcar (lambda (pair) (cons (plist-get (car pair) :path) (cdr pair))) pairs)
         :then (lambda (applied) (setq files applied)))
        (niwa-note-change--finish note record files workspace)
        (let ((summary (format "Note Apply, turn %s: %d of %d files applied (%s). %s No checkout tests were run."
                               turn (length pairs) (length offered)
                               (if as-proposed "as proposed" "differs from proposal")
                               (plist-get test-evidence :summary))))
          (niwa-reminders-queue-turn-event data (cons 'note-apply proposal-id) summary)
          (message "niwa: %s" summary))))))

(defun niwa-note-change--finish (note record files &optional workspace)
  "Record applied RECORD and FILES, then close its conversation's notes.
NOTE identifies the applying suggestion; WORKSPACE survives source deletion."
  (setq workspace (or workspace (niwa--instruction-buffer-workspace (overlay-buffer note))))
  (niwa-note-record-applied record files workspace)
  (niwa-notes-close-applied note (plist-get record :session-id) workspace)
  (niwa-instruction-store-flush t))

(defun niwa-note-change--review (note record)
  "Open the existing detailed review for NOTE's waiting RECORD."
  (require 'niwa-patch-review)
  (let* ((data (niwa-note-change--data note record))
         (_ (niwa-note-change--check-recovery (buffer-local-value 'niwa--session data) record))
         (proposal (copy-tree (plist-get record :proposal)))
         (review-snapshots
          (mapcar (lambda (change)
                    (let ((path (plist-get change :path)))
                      (cons path (niwa-change-snapshot path)))) (plist-get record :changes))))
    (plist-put proposal :prepared-snapshots (copy-tree (plist-get record :before)))
    (dolist (operation (plist-get proposal :operations))
      (when-let* ((before (cl-find (niwa-tool-patch-physical-path operation)
                                  (plist-get proposal :prepared-snapshots) :test #'equal
                                  :key (lambda (snapshot) (plist-get snapshot :path))))
                  ((plist-get before :exists)))
        (plist-put operation :baseline-content
                   (decode-coding-string (plist-get before :bytes) 'undecided))))
    (plist-put proposal :commit
               (lambda (_data selected done _failed)
                 (niwa-note-change--commit
                  note record (lambda (live) (niwa-note-change--plan live selected review-snapshots)))
                 (funcall done)))
    ;; No callback: Note Apply has no model turn to send comments to.
    (niwa-patch-review-start proposal nil data)
    (let ((view (buffer-local-value 'niwa--view-buffer data)))
      (if (overlay-get note 'niwa-note-session-id)
          (niwa-note-conversation-display note view)
        (pop-to-buffer view)))))

;;;###autoload
(defun niwa-note-apply-change (&optional note review)
  "Apply NOTE's prepared change as one undo step, refusing newer source edits.
With prefix argument REVIEW, open the existing detailed apply-patch review.
Confirming a partial selection drops the rest of this waiting change."
  (interactive (list nil current-prefix-arg))
  (setq note (niwa-note-change--note note))
  (let ((workspace (niwa--instruction-buffer-workspace (overlay-buffer note)))
        (uuid (overlay-get note 'niwa-uuid)))
    (niwa-with-diagnostic-errors (niwa-diagnostic-scope workspace)
      (niwa-instruction-store-observe workspace)
      (setq note (or (niwa-note-resolve uuid workspace)
                     (user-error "Note no longer available: %s" uuid)))
      (let ((record (niwa-note-change--record note)))
        (if review
            (niwa-note-change--review note record)
          (niwa-note-change--commit note record #'niwa-note-change--plan))))))

(defun niwa-note-change--revert-plan (session turn entries)
  "Prepare SESSION's applied TURN ENTRIES for reversal, refusing all conflicts."
  (let (changes conflicts)
    (unless entries (user-error "No applied change at turn %s" turn))
    (dolist (entry entries)
      (let* ((path (car entry))
             (record (cdr entry))
             (disk (niwa-change-snapshot path))
             (current (niwa-note-change--source-snapshot disk))
             (buffer (find-buffer-visiting path)))
        (when (plist-get record :gap)
          (user-error "Cannot revert uncaptured change at %s: %s"
                      path (plist-get record :gap)))
        (cl-labels ((snapshot (name)
                      (list :path path :exists (and name t)
                            :bytes (and name (niwa-session-artifacts-read-backup session name))
                            ;; File history records bytes, not modes; retain today's mode.
                            :mode (and name (plist-get current :mode)))))
          (let* ((before (snapshot (plist-get record :pre-backup-name)))
                 (after (snapshot (plist-get record :backup-name)))
                 (prepared (if (niwa-change-same-p before current)
                               (list :after current)
                             (niwa-change-prepare before after current t)))
                 (result (plist-get prepared :after)))
            (setq conflicts (append conflicts (plist-get prepared :conflicts)))
            (when (and result (not (niwa-change-same-p result current)))
              (let ((coding (if buffer (buffer-local-value 'buffer-file-coding-system buffer)
                              (if (plist-get current :exists)
                                  (cdr (niwa-change-text current)) 'utf-8-unix))))
                (push (list :path path :before disk
                            :action (if (plist-get result :exists) 'write 'delete)
                            :bytes (plist-get result :bytes)
                            :content (and (plist-get result :exists)
                                          (decode-coding-string (plist-get result :bytes) coding))
                            :mode (plist-get result :mode)) changes)))))))
    (when conflicts
      (user-error "Cannot revert; changed lines at %s"
                  (mapconcat (lambda (conflict)
                               (format "%s:%d-%d" (plist-get conflict :path)
                                       (plist-get conflict :start-line)
                                       (plist-get conflict :end-line))) conflicts ", ")))
    (nreverse changes)))

(defun niwa-note-change--revert-target (note workspace)
  "Resolve live or closed NOTE in WORKSPACE, prompting without a context note."
  (niwa-notes--load-closed workspace)
  (let* ((entries (append (niwa-notes-open workspace)
                          (mapcar (lambda (entry)
                                    (let* ((instruction (plist-get entry :instruction))
                                           (props (plist-get instruction :properties)))
                                      (list :properties props
                                            :uuid (plist-get props 'niwa-uuid)
                                            :closed-reason (plist-get instruction :closed-reason))))
                                  (niwa-notes-closed workspace t))))
         (at-point (niwa--highest-priority-instruction
                    (niwa--instructions-at (point))))
         (data (if (buffer-live-p niwa--data-buffer) niwa--data-buffer (current-buffer)))
         (session (buffer-local-value 'niwa--session data))
         (id (or (if (overlayp note) (overlay-get note 'niwa-uuid) note)
                 (and at-point (overlay-get at-point 'niwa-uuid))
                 (when session
                   (plist-get
                    (cl-find (niwa-session-session-id session) entries
                             :key (lambda (entry)
                                    (plist-get (plist-get entry :properties) 'niwa-note-session-id))
                             :test #'equal) :uuid))
                 (let ((choices (mapcar
                                 (lambda (entry)
                                   (let ((props (plist-get entry :properties)))
                                     (cons (format "%s: %s%s" (plist-get props 'niwa-id)
                                                   (plist-get props 'niwa-note-text)
                                                   (if (plist-get entry :closed-reason)
                                                       " (closed)" ""))
                                           (plist-get entry :uuid)))) entries)))
                   (unless choices (user-error "No notes here"))
                   (cdr (assoc (completing-read "Revert change of note: " choices nil t) choices))))))
    (or (cl-find id entries :test #'equal
                 :key (lambda (entry)
                        (if (numberp id) (plist-get (plist-get entry :properties) 'niwa-id)
                          (plist-get entry :uuid))))
        (user-error "No note %s" id))))

;;;###autoload
(defun niwa-note-revert-change (&optional note turn workspace)
  "Revert one applied TURN of NOTE without rewinding its conversation.
NOTE is an overlay, display number or UUID in WORKSPACE; default to the source
or conversation note, or prompt.  When TURN is omitted, select from
the recorded applied turns.  Refuse if affected lines changed.  Reopen a done
note only after success; do not change the conversation or its history."
  (interactive)
  (setq workspace
        (or workspace
            (when (and (overlayp note) (not (overlay-buffer note)))
              (when-let* ((id (or (overlay-get note 'niwa-note-session-id)
                                  (plist-get (car (overlay-get note 'niwa-note-applied-changes))
                                             :session-id)))
                          (data (niwa-session-control-transfer-root-buffer-for-id id))
                          (session (buffer-local-value 'niwa--session data)))
                (niwa-session-workspace session)))
            (niwa--instruction-buffer-workspace
             (if (and (overlayp note) (overlay-buffer note))
                 (overlay-buffer note) (current-buffer)))))
  (niwa-with-diagnostic-errors (niwa-diagnostic-scope workspace)
    (setq note (or note (niwa--highest-priority-instruction
                        (niwa--instructions-at (point)))))
    (when (overlayp note)
      (setq note (overlay-get note 'niwa-uuid)))
    (niwa-instruction-store-observe workspace)
    (let* ((target (niwa-note-change--revert-target note workspace))
           (props (plist-get target :properties))
           (own-id (plist-get props 'niwa-note-session-id))
           (own-data (and own-id
                          (or (niwa-session-control-transfer-root-buffer-for-id own-id)
                              (niwa-session-persistence-resume-id workspace own-id))))
           (pairs (copy-sequence (plist-get props 'niwa-note-applied-changes))))
      (when own-data
        (dolist (entry (niwa-session-file-snapshots
                        (buffer-local-value 'niwa--session own-data)))
          (when (cdr entry)
            (cl-pushnew (list :session-id own-id :turn (car entry)) pairs :test #'equal))))
      (when turn
        (setq pairs (cl-remove-if-not (lambda (pair) (= turn (plist-get pair :turn))) pairs)))
      (unless pairs (user-error "Note has no applied changes"))
      (let* ((choices (mapcar (lambda (pair)
                               (cons (format "%s: turn %d" (plist-get pair :session-id)
                                             (plist-get pair :turn)) pair))
                             (sort pairs (lambda (a b) (> (plist-get a :turn)
                                                          (plist-get b :turn))))))
             (pair (if (null (cdr choices)) (cdar choices)
                     (cdr (assoc (completing-read "Revert applied turn: " choices nil t) choices))))
             (id (plist-get pair :session-id))
             (data (or (niwa-session-control-transfer-root-buffer-for-id id)
                       (niwa-session-persistence-resume-id workspace id)
                       (user-error "The conversation that made this change no longer exists: %s" id)))
             (session (buffer-local-value 'niwa--session data))
             (turn (plist-get pair :turn)))
        (niwa-session-artifacts-assert-new-mutation-authority session)
        (niwa-change-commit
         (niwa-note-change--revert-plan
          session turn (if (equal own-id id)
                           (cdr (assq turn (niwa-session-file-snapshots session)))
                         (or (plist-get pair :files)
                             (user-error "This note has no captured application files"))))
         :check-at-write t)
        (when (eq 'done (plist-get target :closed-reason))
          (niwa-note-restore (plist-get target :uuid) workspace)
          (niwa-instruction-store-flush t))
        (message "niwa: note change reverted")))))

(provide 'niwa-note-change)
;;; niwa-note-change.el ends here
