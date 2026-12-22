;;; niwa-session-rewind.el --- Transactional session Rewind -*- lexical-binding: t -*-

;;; Commentary:

;; Owns the transactional conversation Rewind and Redo lifecycles.
;; Checkout reversals are a separate, optional Emacs review.

;;; Code:

(require 'cl-lib)
(require 'niwa-engine)
(require 'niwa-session-checkpoint)
(require 'niwa-transcript-audit)
(require 'niwa-utilities)

(eval-when-compile
  (require 'niwa-agents)
  (require 'niwa-structs))

;; `backtrace'
(declare-function backtrace-get-frames "backtrace" (&optional base args))
(declare-function backtrace-to-string "backtrace" (&optional frames))
(autoload 'backtrace-get-frames "backtrace")
(autoload 'backtrace-to-string "backtrace")

;; `niwa-coordination'
(declare-function niwa-coordination-acknowledged-mail-ids "niwa-coordination" (session ids))
(autoload 'niwa-coordination-acknowledged-mail-ids "niwa-coordination")

;; `niwa-agent-control'
(declare-function niwa-agent-control-active-turn-p "niwa-agent-control" (session))
(autoload 'niwa-agent-control-active-turn-p "niwa-agent-control")

;; `niwa-chat'
(declare-function niwa--chat-buffer-disable-org-element-cache "niwa-chat" nil)
(declare-function niwa--run-session-start-hooks "niwa-chat" (source))
(autoload 'niwa--run-session-start-hooks "niwa-chat")

;; `niwa-claude-code-fork'
(declare-function niwa-claude-code-fork-detach "niwa-claude-code-fork" (scope record answer))
(declare-function niwa-claude-code-fork-histories "niwa-claude-code-fork" (histories complete &optional session))
(autoload 'niwa-claude-code-fork-detach "niwa-claude-code-fork")
(autoload 'niwa-claude-code-fork-histories "niwa-claude-code-fork")

;; `niwa-claude-code-history'
(declare-function niwa-claude-code-history-needs-excerpt-p "niwa-claude-code-history" (record))
(autoload 'niwa-claude-code-history-needs-excerpt-p "niwa-claude-code-history")

;; `niwa-execution'
(declare-function niwa-execution-session-live-p "niwa-execution" (session))
(autoload 'niwa-execution-session-live-p "niwa-execution")

;; `niwa-execution-target'
(declare-function niwa-execution-target-create "niwa-execution-target" (workspace-root))
(declare-function niwa-execution-target-native-path "niwa-execution-target" (target path))
(autoload 'niwa-execution-target-create "niwa-execution-target")
(autoload 'niwa-execution-target-native-path "niwa-execution-target")

;; `niwa-persistence'
(declare-function niwa-instruction-store-rewind-begin "niwa-persistence" (session surviving-turn prune-from))
(declare-function niwa-instruction-store-rewind-end "niwa-persistence" (session committed))
(declare-function niwa-instruction-store-sync "niwa-persistence" (workspace))
(autoload 'niwa-instruction-store-rewind-begin "niwa-persistence")
(autoload 'niwa-instruction-store-rewind-end "niwa-persistence")
(autoload 'niwa-instruction-store-sync "niwa-persistence")
(defvar niwa-instruction-store--inhibit)

;; `niwa-session-seal'
(declare-function niwa-session-seal-restore "niwa-session-seal" (session &optional segment))
(declare-function niwa-session-seal-frame "niwa-session-seal" (session segment parts))
(declare-function niwa-session-seal-part-text "niwa-session-seal" (part))
(declare-function niwa-session-seal-join "niwa-session-seal" (parts tail))
(declare-function niwa-session-seal-begins "niwa-session-seal" (directory))
(autoload 'niwa-session-seal-restore "niwa-session-seal")
(autoload 'niwa-session-seal-frame "niwa-session-seal")
(autoload 'niwa-session-seal-part-text "niwa-session-seal")
(autoload 'niwa-session-seal-join "niwa-session-seal")
(autoload 'niwa-session-seal-begins "niwa-session-seal")
(defvar niwa-selection-sealed)

(defvar niwa--session)

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-part-name "niwa-session-artifacts" (segment part &optional index))
(declare-function niwa-session-artifacts-part-number "niwa-session-artifacts" (logical))
(declare-function niwa-session-artifacts-segment-number "niwa-session-artifacts" (logical))
(autoload 'niwa-session-artifacts-part-name "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-part-number "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-segment-number "niwa-session-artifacts")
(declare-function niwa-session-artifacts--live-sidecar "niwa-session-artifacts" (session &optional data-buffer))
(declare-function niwa-session-artifacts--read-published-artifact "niwa-session-artifacts" (publication logical))
(declare-function niwa-session-artifacts-assert-mutation-authority "niwa-session-artifacts" (session &optional buffer))
(declare-function niwa-session-artifacts-collect-prompts "niwa-session-artifacts" (buffer &optional preview-length))
(declare-function niwa-session-artifacts-fork-point-spans "niwa-session-artifacts" (buffer))
(declare-function niwa-session-artifacts-load-instructions "niwa-session-artifacts" (session))
(declare-function niwa-session-artifacts-printed-value "niwa-session-artifacts" (value))
(declare-function niwa-session-artifacts-read-artifact "niwa-session-artifacts" (session logical &optional committed-only))
(declare-function niwa-session-artifacts-replace-transcript-contents "niwa-session-artifacts" (source))
(declare-function niwa-session-artifacts-segment-path "niwa-session-artifacts" (save-path n))
(declare-function niwa-session-artifacts-sidecar-path "niwa-session-artifacts" (save-path))
(declare-function niwa-session-artifacts-source-range "niwa-session-artifacts" (logical end &optional child-segment))
(declare-function niwa-session-artifacts-stabilize-gptel-bounds "niwa-session-artifacts" nil)
(declare-function niwa-session-artifacts-strip-gptel-config-properties "niwa-session-artifacts" nil)
(declare-function niwa-session-artifacts-update-prompt-index "niwa-session-artifacts" (session buffer))
(autoload 'niwa-session-artifacts-assert-mutation-authority
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts--live-sidecar "niwa-session-artifacts")
(autoload 'niwa-session-artifacts--read-published-artifact "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-collect-prompts
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-fork-point-spans
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-load-instructions
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-printed-value
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-read-artifact
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-replace-transcript-contents
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-segment-path
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-sidecar-path
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-source-range "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-stabilize-gptel-bounds
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-strip-gptel-config-properties
  "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-update-prompt-index
  "niwa-session-artifacts")

;; `niwa-session-codec'
(declare-function niwa-session-codec-deserialize "niwa-session-codec" (plist workspace))
(declare-function niwa-session-codec-portable-authority-p "niwa-session-codec" (session))
(declare-function niwa-session-codec-read "niwa-session-codec" (path))
(declare-function niwa-session-codec-write "niwa-session-codec" (path plist))
(autoload 'niwa-session-codec-deserialize "niwa-session-codec")
(autoload 'niwa-session-codec-portable-authority-p
  "niwa-session-codec")
(autoload 'niwa-session-codec-read "niwa-session-codec")
(autoload 'niwa-session-codec-write "niwa-session-codec")

;; `niwa-session-durability'
(declare-function niwa-session-durability-call-with-reserved-lease "niwa-session-durability" (session function))
(declare-function niwa-session-durability-publication-head "niwa-session-durability" (session-dir &optional names))
(autoload 'niwa-session-durability-publication-head "niwa-session-durability")
(autoload 'niwa-session-durability-call-with-reserved-lease
  "niwa-session-durability")

;; `niwa-session-catalog'
(declare-function niwa-session-persistence-list-sessions "niwa-session-catalog" (workspace &optional cached observe-sidecar))
(declare-function niwa-session-persistence-parse-iso-time "niwa-session-catalog" (str))
(autoload 'niwa-session-persistence-list-sessions
  "niwa-session-catalog")
(autoload 'niwa-session-persistence-parse-iso-time
  "niwa-session-catalog")

;; `niwa-session-persistence'
(declare-function niwa-session-persistence-notify-session-event "niwa-session-persistence" (session event &rest args))
(declare-function niwa-session-persistence-resume-id "niwa-session-persistence" (workspace session-id))
(declare-function niwa-session-persistence-write-current-buffer-atomically "niwa-session-persistence" (path))
(autoload 'niwa-session-persistence-notify-session-event
  "niwa-session-persistence")
(autoload 'niwa-session-persistence-resume-id
  "niwa-session-persistence")
(autoload 'niwa-session-persistence-write-current-buffer-atomically
  "niwa-session-persistence")

;; `niwa-session-publication'
(declare-function niwa-session-publication--files-sha256
                  "niwa-session-publication" (paths))
(declare-function niwa-session-publication-discard-rolled-back
                  "niwa-session-publication" (session &optional failure))
(declare-function niwa-session-publication-generation-summaries
                  "niwa-session-publication" (session-dir &optional limit))
(declare-function niwa-session-publication-head-facts
                  "niwa-session-publication" (session-dir head))
(declare-function niwa-session-publication-logical-path-p "niwa-session-publication" (path))
(declare-function niwa-session-publication-publish "niwa-session-publication" (session artifacts &optional require-commit))
(declare-function niwa-session-publication-read "niwa-session-publication" (session-dir &optional head names))
(declare-function niwa-session-publication-settled-summary-p
                  "niwa-session-publication" (summary))
(autoload 'niwa-session-publication-discard-rolled-back
  "niwa-session-publication")
(autoload 'niwa-session-publication-generation-summaries
  "niwa-session-publication")
(autoload 'niwa-session-publication-head-facts
  "niwa-session-publication")
(autoload 'niwa-session-publication-logical-path-p
  "niwa-session-publication")
(autoload 'niwa-session-publication-publish "niwa-session-publication")
(autoload 'niwa-session-publication-read "niwa-session-publication")

;; `niwa-session-recovery'
(declare-function niwa-session-recovery-refresh-session-buffers
                  "niwa-session-recovery" (session))
(autoload 'niwa-session-recovery-refresh-session-buffers
  "niwa-session-recovery")

;; `niwa-session-rewind-review'
(autoload 'niwa-session-rewind-review-create "niwa-session-rewind-review")
(autoload 'niwa-session-rewind-review-plan "niwa-session-rewind-review")
(autoload 'niwa-workspace-snapshot-available-p "niwa-workspace-snapshot")

;; `niwa-shared-conversation'
(autoload 'niwa-shared-conversation-ranges "niwa-shared-conversation")

;; `niwa-transcript'
(declare-function niwa-transcript--skip-leading-properties-drawer "niwa-transcript" (pos))
(declare-function niwa-transcript--skip-leading-summary-block "niwa-transcript" (pos))
(autoload 'niwa-transcript--skip-leading-properties-drawer "niwa-transcript")
(autoload 'niwa-transcript--skip-leading-summary-block "niwa-transcript")

;; `niwa-transcript-restore'
(declare-function niwa-transcript-restore-properties "niwa-transcript-restore" (&optional only-if-missing))
(autoload 'niwa-transcript-restore-properties "niwa-transcript-restore")

;; `niwa-utilities'
(autoload 'niwa-diagnostic-scope "niwa-utilities")
(autoload 'niwa-diagnostic-user-error "niwa-utilities")
(autoload 'niwa-diagnostic-warning "niwa-utilities")

;; `niwa-view'
(defvar niwa-session-artifacts-backup-cache)

;;
;;; File restore plan

(defun niwa-session-rewind-state-at-turn
    (session cum-turn &optional before-turn)
  "Return SESSION tracked-file state at CUM-TURN.

For each path that ever appeared in SESSION's `:file-snapshots',
picks the latest checkpoint through CUM-TURN.  When BEFORE-TURN is non-nil,
picks its earliest checkpoint in the discarded suffix instead."
  (let ((state (make-hash-table :test #'equal)))
    (dolist
        (turn-entry
         (sort (copy-sequence (niwa-session-file-snapshots session))
               (if before-turn
                   (lambda (a b) (< (car a) (car b)))
                 (lambda (a b) (> (car a) (car b))))))
      (let ((turn (car turn-entry)))
        (when (if before-turn
                  (>= turn cum-turn)
                (<= turn cum-turn))
          (dolist (file-entry (cdr turn-entry))
            (unless (gethash (car file-entry) state)
              (puthash (car file-entry) (cdr file-entry) state))))))
    (let (result)
      (maphash (lambda (k v) (push (cons k v) result)) state)
      result)))

(defun niwa-session-rewind--checkpoint-gaps (session cum-turn)
  "Return SESSION gaps from CUM-TURN onwards, grouping tool effects by tool."
  (let (tools)
    (dolist (turn (niwa-session-untracked-effects session))
      (when (>= (car turn) cum-turn)
        (dolist (effect (cdr turn))
          (let ((entry (assoc (car effect) tools)))
            (unless entry
              (push (setq entry (list (car effect) nil nil)) tools))
            (cl-pushnew (car turn) (nth 1 entry))
            (cl-pushnew (cdr effect) (nth 2 entry) :test #'equal)))))
    (append
     (cl-loop for (turn . entries) in (niwa-session-file-snapshots session)
              when (>= turn cum-turn)
              append (cl-loop for (path . checkpoint) in entries
                              when (plist-get checkpoint :gap)
                              collect (list :path path :turn turn
                                            :reason (plist-get checkpoint :gap))))
     (mapcar (lambda (entry)
               (let ((count (length (nth 1 entry))))
                 (list :path (car entry)
                       :reason (format "%d turn%s: %s" count (if (= count 1) "" "s")
                                       (string-join (nreverse (nth 2 entry)) "; ")))))
             (nreverse tools)))))

;;
;;; Rewind picker

(defun niwa-session-rewind--prompt-label (prompt)
  "Return PROMPT's concise picker and impact label."
  (or (plist-get prompt :preview) "(empty prompt)"))

(defun niwa-session-rewind--prompt-candidates (session)
  "Return alist entries of DISPLAY to PLIST for SESSION prompt history.

PLIST has `:segment', `:turn', `:file-turn', `:cum-turn', `:pos',
`:preview'.
DISPLAY is unique across the whole session -- segment and turn
numbers are folded into the display string so duplicate previews
do not collide.

Segments are listed newest-first (the live segment at the top of
the picker); within each segment, prompts are listed newest-first so
recent turns appear before older turns."
  (let ((all nil))
    (dolist (segment-entry
             (sort (copy-sequence (niwa-session-prompt-index session))
                   ;; Newest segment first.
                   (lambda (a b) (> (car a) (car b)))))
      (let ((segment-n (car segment-entry)))
        (dolist (prompt (reverse (cdr segment-entry)))
          (when (plist-get prompt :fork-point-id)
            (let* ((turn (plist-get prompt :turn))
                   (display
                    (format "S%d T%d  %s" segment-n turn
                            (niwa-session-rewind--prompt-label
                             prompt)))
                   (target (copy-sequence prompt)))
              (plist-put target :segment segment-n)
              (push (cons display target) all))))))
    (nreverse all)))

(defvar niwa-session-rewind--prompt-history nil
  "History list for `niwa-rewind' picks.")

(defun niwa-session-rewind--prompt-collection-fn (candidates lookup)
  "Return a completion table for the rewind picker.

CANDIDATES is the list returned by
`niwa-session-rewind--prompt-candidates' (each element is
`(DISPLAY . PLIST)').  LOOKUP is a hash-table mapping DISPLAY to
PLIST so the metadata helpers resolve in O(1).

The returned function answers `(metadata)' with:
  - category          = `niwa-prompt' (consult/marginalia hook);
  - annotation-function inserts a right-aligned S<segment> T<turn>
    marker so picker rows carry context beyond the preview string;
  - group-function groups rows by segment with headings like
    `Segment N'.

Any other action delegates to `complete-with-action' over the raw
DISPLAY strings in CANDIDATES order -- newest segment first, newest
turn first within each segment."
  (let ((displays (mapcar #'car candidates)))
    (lambda (string pred action)
      (cond
       ((eq action 'metadata)
        `(metadata
          (category . niwa-prompt)
          (display-sort-function . identity)
          (cycle-sort-function . identity)
          (annotation-function
           . ,(lambda (s)
                (when-let* ((p (gethash s lookup)))
                  (format "  S%d T%d"
                          (or (plist-get p :segment) 0)
                          (or (plist-get p :turn) 0)))))
          (group-function
           . ,(lambda (s transform)
                (if transform
                    s
                  (when-let* ((p (gethash s lookup)))
                    (format "Segment %d"
                            (or (plist-get p :segment) 0))))))))
       (t
        (complete-with-action action displays string pred))))))

(defun niwa-session-rewind-format-relative-time (iso)
  "Format ISO (a `YYYY-MM-DDTHH-MM-SS' string) as a relative age.
Returns strings like `2h ago' / `yesterday' / `Apr 22'.  Returns a
placeholder when ISO cannot be parsed."
  (let ((t2 (niwa-session-persistence-parse-iso-time iso)))
    (if (not t2)
        "?"
      (let* ((secs (- (float-time) (float-time t2)))
             (abs  (abs secs)))
        (cond
         ((< abs 60) "just now")
         ((< abs 3600) (format "%dm ago" (/ abs 60)))
         ((< abs (* 24 3600)) (format "%dh ago" (/ abs 3600)))
         ((< abs (* 48 3600)) "yesterday")
         ((< abs (* 7 24 3600)) (format "%dd ago" (/ abs (* 24 3600))))
         (t (format-time-string "%b %d" t2)))))))

(defun niwa-session-rewind--find-turn-cutoff (turn-n)
  "Return the position right before the (TURN-N + 1)th user prompt.
Returns `point-max' when TURN-N is the final user prompt.  Skips the
leading org property drawer, `#+begin_summary'/`#+end_summary' block
bodies, and gptel org tool/reasoning scaffolding to stay consistent with
`niwa-session-artifacts-collect-prompts'."
  (save-excursion
    (save-restriction
      (widen)
      (or (plist-get
           (nth turn-n
                (niwa-session-artifacts-collect-prompts
                 (current-buffer)))
           :pos)
          (point-max)))))

(defun niwa-session-rewind--strip-blank-transcript-properties ()
  "Drop transcript properties when no transcript text is retained.

Rewinding to before the first turn keeps only the leading property
drawer and blank lines.  A transcript property still on them belongs to
a discarded turn: it would be reinstalled into the live buffer,
re-persisted as bounds, hide the retained blank lines behind an
invisibility ellipsis, and project a turn with no content."
  (let ((scan-start
         (niwa-transcript--skip-leading-summary-block
          (niwa-transcript--skip-leading-properties-drawer (point-min)))))
    (when (string-blank-p
           (buffer-substring-no-properties scan-start (point-max)))
      (with-silent-modifications
        (set-text-properties scan-start (point-max) nil)))))

(defun niwa-session-rewind-load-rewind-target
    (session buffer target &optional before-turn)
  "Load SESSION's TARGET transcript boundary into BUFFER without publishing it.
When BEFORE-TURN is non-nil, discard TARGET itself as well as later text."
  (let* ((segment-n (plist-get target :segment))
         (segment-path
          (niwa-session-artifacts-segment-path
           (niwa-session-save-path session) segment-n))
         (logical (file-name-nondirectory segment-path))
         (content
          (condition-case nil
              (niwa-session-artifacts-read-artifact session logical t)
            (error
             (user-error "Published segment %d is unavailable" segment-n)))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (let ((buffer-file-name segment-path))
          (insert
           (decode-coding-string
            content (or buffer-file-coding-system 'utf-8-unix)))
          (when (derived-mode-p 'org-mode)
            (when (fboundp 'niwa--chat-buffer-disable-org-element-cache)
              (niwa--chat-buffer-disable-org-element-cache))
            ;; Restore GPTEL_BOUNDS text properties so fork-point spans
            ;; below are locatable.  Only the transcript text matters in
            ;; this scratch buffer, so gptel's org config restore is
            ;; deliberately not involved.
            (niwa-transcript-restore-properties)))
        (niwa-session-seal-restore session segment-n)
        (let* ((parts (plist-get niwa-selection-sealed :parts))
               (kept (cl-position (plist-get target :part) parts
                                  :key (lambda (part) (plist-get part :logical)) :test #'equal))
               (pos (plist-get target :pos)))
          ;; A target in a sealed part unseals that part and every later one.
          (when kept
            (let ((texts (let ((niwa--session session))
                           (mapcar #'niwa-session-seal-part-text (nthcdr kept parts))))
                  (part (nth kept parts))
                  (tail (buffer-string)))
              (setq pos (- pos (- (1+ (length (car texts)))
                                  (- (plist-get part :end) (plist-get part :begin)))))
              (erase-buffer)
              (insert (niwa-session-seal-join texts tail))
              (setq pos (+ pos (niwa-session-artifacts-content-start (current-buffer))))
              (setq-local niwa-selection-sealed (niwa-session-seal-frame session segment-n kept))))
        (let* ((id (plist-get target :fork-point-id))
               (fork-point
                (cl-find id
                         (niwa-session-artifacts-fork-point-spans
                          buffer)
                         :key (lambda (entry)
                                (plist-get entry :fork-point-id))
                         :test #'equal))
               (cutoff (if before-turn
                           pos
                         (plist-get fork-point :transcript-cutoff))))
          (unless cutoff
            (error "Rewind target is missing from segment %d" segment-n))
          (when (< cutoff (point-max))
            (delete-region cutoff (point-max)))))
        (niwa-transcript-restore-properties t)
        (niwa-session-artifacts-strip-gptel-config-properties)
        (niwa-session-rewind--strip-blank-transcript-properties)
        (niwa-session-artifacts-stabilize-gptel-bounds))
      (setq buffer-file-name nil)
      (set-buffer-modified-p nil))))

(defun niwa-session-rewind-resolve-fork-target (session target)
  "Resolve TARGET's stable identity against SESSION's current index."
  (let ((id (plist-get target :fork-point-id)))
    (or
     (cl-loop for (segment . prompts)
              in (niwa-session-prompt-index session)
              for prompt =
              (cl-find id prompts
                       :key (lambda (entry)
                              (plist-get entry :fork-point-id))
                       :test #'equal)
              when prompt
              return (let ((resolved (copy-sequence prompt)))
                       (plist-put resolved :segment segment)
                       (when-let* ((reservation
                                    (plist-get target
                                               :worktree-reservation)))
                         (plist-put resolved
                                    :worktree-reservation reservation))
                       resolved))
     (user-error "Assistant fork point no longer exists"))))

(defun niwa-session-rewind-assert-stable-source
    (session buffer operation &optional native)
  "Refuse OPERATION when SESSION or BUFFER owns live work.
NATIVE allows retained native history when OPERATION handles it explicitly."
  (unless (or native (member operation '("rewinding" "restoring")))
    (niwa-engine-assert-local-history session operation))
  (when (niwa-session-pending-input-p session)
    (user-error
     "Resolve pending input in the Pending Inputs cockpit or clear it with C-c C-q before %s"
     operation))
  (when (buffer-local-value 'niwa--current-request buffer)
    (user-error "Abort the current request before %s" operation))
  (when (niwa-execution-session-live-p session)
    (user-error "Stop live executions with /ps or /stop before %s" operation))
  (when (niwa-agent-control-active-turn-p session)
    (user-error "Interrupt active agent turns before %s" operation))
  (when-let* ((goal (niwa-session-goal session))
              ((eq (niwa-goal-status goal) 'active)))
    (user-error "Pause the active Goal before %s" operation)))

(defun niwa-session-rewind--rewind-cleared-state (session)
  "Return user-facing names of live SESSION state cleared by Rewind."
  (delq
   nil
   (list
    (and (niwa-session-tasks session) "tasks")
    (and (niwa-session-goal session) "Goal")
    (and (niwa-session-agent-registry session) "agents and mailboxes")
    (and (niwa-session-pending-plan-approval session) "Plan approval")
    (and (niwa-session-plan-metadata session) "Plan handoff")
    (and (niwa-session-pending-input-p session) "pending input")
    (and (niwa-session-execution-state session) "execution state"))))

(defun niwa-session-rewind--detached-child-count
    (session target-turn)
  "Return direct child count detached by rewinding SESSION to TARGET-TURN."
  (let ((session-id (niwa-session-session-id session))
        (count 0))
    (dolist (entry
             (niwa-session-persistence-list-sessions
              (niwa-session-workspace session)))
      (when-let* ((sidecar-path
                   (plist-get (plist-get entry :publication) :sidecar))
                  (sidecar
                   (condition-case nil
                       (niwa-session-codec-read sidecar-path)
                     (error nil))))
        (when (and (equal session-id
                          (plist-get sidecar :forked-from-session-id))
                   (> (or (plist-get sidecar :forked-from-turn) 0)
                      target-turn))
          (cl-incf count))))
    count))

(defun niwa-session-rewind--rewind-impact
    (session target file-plan &optional boundary)
  "Return the complete Rewind impact for SESSION, TARGET, and FILE-PLAN.

BOUNDARY is `after' when TARGET's own turn survives, or `before' -- the
default -- when it is discarded with everything later."
  (let* ((target-turn (plist-get target :cum-turn))
         (before-p (not (eq boundary 'after)))
         (surviving-turn (if before-p (1- target-turn) target-turn))
         (first-discarded (1+ surviving-turn)))
    (list
     :target target
     :boundary (if before-p 'before 'after)
     :file-plan file-plan
     :surviving-turns (max 0 surviving-turn)
     :discarded-turns
     (max 0 (1+ (- (or (niwa-session-turn-count session) 0)
                       first-discarded)))
     :discarded-prompts
     (sort
      (cl-loop
       for (segment . prompts) in (niwa-session-prompt-index session)
       append
       (cl-loop for prompt in prompts
                when (>= (or (plist-get prompt :cum-turn) 0) first-discarded)
                collect (plist-put (copy-sequence prompt)
                                   :segment segment)))
      (lambda (a b)
        (< (plist-get a :cum-turn) (plist-get b :cum-turn))))
     :checkpoint-gaps
     (niwa-session-rewind--checkpoint-gaps session first-discarded)
     :detached-children
     (niwa-session-rewind--detached-child-count
      session surviving-turn)
     :cleared-state
     (niwa-session-rewind--rewind-cleared-state session))))

(defun niwa-session-rewind--rewind-impact-empty-p (impact)
  "Return non-nil when IMPACT would change no Rewind-owned state."
  (and (= 0 (plist-get impact :discarded-turns))
       (null (plist-get impact :file-plan))
       (null (plist-get impact :checkpoint-gaps))
       (null (plist-get impact :cleared-state))))

(defun niwa-session-rewind-reduce-prompt-index
    (index picked-segment picked-cum-turn &optional before-turn)
  "Return a copy of INDEX trimmed to the picked turn.
Drops segments past PICKED-SEGMENT entirely.  In the picked segment,
keeps only prompts whose `:cum-turn' is `<=' PICKED-CUM-TURN, or all
prompts when PICKED-CUM-TURN is nil.  When BEFORE-TURN is non-nil, drops the
picked prompt too."
  (cl-loop for (seg . prompts) in index
           when (< seg picked-segment)
           collect (cons seg (copy-sequence prompts))
           when (= seg picked-segment)
           collect (cons
                    seg
                    (cl-remove-if-not
                     (lambda (prompt)
                       (let ((turn (plist-get prompt :cum-turn)))
                         (or (null picked-cum-turn)
                             (if before-turn
                                 (< turn picked-cum-turn)
                               (<= turn picked-cum-turn)))))
                     prompts))))

(defun niwa-session-rewind-reduce-file-snapshots
    (snapshots picked-cum-turn &optional before-turn)
  "Return SNAPSHOTS trimmed at PICKED-CUM-TURN.
SNAPSHOTS is an alist keyed by cumulative turn number.  When
PICKED-CUM-TURN is nil, returns SNAPSHOTS unchanged.  When BEFORE-TURN is
non-nil, drops the picked checkpoint too."
  (if (null picked-cum-turn)
      snapshots
    (cl-remove-if-not
     (lambda (entry)
       (if before-turn
           (< (car entry) picked-cum-turn)
         (<= (car entry) picked-cum-turn)))
     snapshots)))

(defun niwa-session-rewind-reduce-agent-transcripts
    (entries picked-cum-turn)
  "Return ENTRIES trimmed at PICKED-CUM-TURN.
Entries without an integer `:parent-turn' remain visible."
  (cl-remove-if
   (lambda (entry)
     (let ((parent-turn (plist-get (cdr entry) :parent-turn)))
       (and (integerp parent-turn) (> parent-turn picked-cum-turn))))
   entries))

(defun niwa-session-rewind--rewind-candidate (session target &optional boundary)
  "Return SESSION state reduced in place semantics to TARGET.

BOUNDARY is `after' to keep TARGET's turn as the last surviving one, or
`before' -- the default -- to discard TARGET's turn along with every
later turn.  This is the one place the boundary is decided: staging,
pruning, and the transcript cutoff all derive their own answers from the
candidate's surviving turn count."
  (let* ((candidate (copy-sequence session))
         (target-turn (plist-get target :cum-turn))
         (before-p (not (eq boundary 'after)))
         (turn (if before-p (1- target-turn) target-turn))
         (segment (plist-get target :segment)))
    (setf
     (niwa-session-tasks candidate) nil
     (niwa-session-task-status-notes candidate) nil
     (niwa-session-last-task-write-turn candidate) nil
     (niwa-session-touched-files candidate) (make-hash-table :test #'equal)
     (niwa-session-turn-count candidate) turn
     (niwa-session-pending-reminders candidate) nil
     (niwa-session-messages candidate) nil
     (niwa-session-agent-registry candidate) nil
     (niwa-session-agent-reservations candidate) nil
     (niwa-session-agent-root-activity candidate) 'idle
     (niwa-session-agent-root-waiter candidate) nil
     (niwa-session-pending-steering candidate) nil
     (niwa-session-pending-follow-ups candidate) nil
     (niwa-session-pending-input-next-id candidate) nil
     (niwa-session-pending-input-paused candidate) nil
     (niwa-session-pending-input-failure-paused candidate) nil
     (niwa-session-dropped-file-grants candidate) nil
     (niwa-session-active-dropped-file-grants candidate) nil
     (niwa-session-mentions-shown candidate) (make-hash-table :test #'equal)
     (niwa-session-workspace-instruction-hashes candidate) nil
     (niwa-session-hook-log candidate) nil
     (niwa-session-hook-log-pending candidate) nil
     (niwa-session-repair-log candidate) nil
     (niwa-session-repair-log-pending candidate) nil
     (niwa-session-telemetry-pending candidate) nil
     (niwa-session-hook-context-pending candidate) nil
     (niwa-session-execution-state candidate) nil
     (niwa-session-current-segment candidate) segment
     (niwa-session-updated-at candidate) (format-time-string "%FT%H-%M-%S")
     ;; Only chats closed before the target segment survive; a later `/clear'
     ;; then appends after them in order.
     (niwa-session-chapters candidate)
     (copy-tree
      (cl-remove-if-not
       (lambda (chapter) (< (plist-get chapter :segment) segment))
       (niwa-session-chapters session)))
     (niwa-session-output-bindings candidate)
     (cl-loop for binding in (niwa-session-output-bindings session)
              for n = (niwa-session-artifacts-segment-number (plist-get binding :logical))
              when (and n (or (< n segment)
                              (and (= n segment) (<= (plist-get binding :turn) turn))))
              collect binding)
     (niwa-session-prompt-index candidate)
     (copy-tree
      (niwa-session-rewind-reduce-prompt-index
       (niwa-session-prompt-index session) segment target-turn before-p)
      t)
     (niwa-session-file-snapshots candidate)
     (copy-tree
      (niwa-session-rewind-reduce-file-snapshots
       (niwa-session-file-snapshots session) target-turn before-p)
      t)
     (niwa-session-untracked-effects candidate)
     (copy-tree
      (niwa-session-rewind-reduce-file-snapshots
       (niwa-session-untracked-effects session) target-turn before-p)
      t)
     (niwa-session-invoked-skills candidate)
     (cl-remove-if
      (lambda (record)
        (> (or (niwa-skill-invocation-record-turn record) 0) turn))
      (niwa-session-invoked-skills session))
     (niwa-session-pending-plan-approval candidate) nil
     (niwa-session-plan-metadata candidate) nil
     (niwa-session-goal candidate) nil
     ;; A reduced history must not share its source's mutable checkpoint epoch.
     (niwa-session-checkpoint-state candidate) nil)
    (setf (niwa-session-agent-transcripts candidate)
          (niwa-session-rewind-reduce-agent-transcripts
           (niwa-session-agent-transcripts candidate) turn))
    (setf (niwa-session-external-conversations candidate)
          (niwa-session-rewind--reduce-native-histories candidate turn))
    candidate))

(cl-defun niwa-session-rewind--reduce-native-histories
    (candidate turn &optional (transcripts (niwa-session-agent-transcripts candidate)))
  "Reduce CANDIDATE's native boundaries through TURN for surviving TRANSCRIPTS."
  (cl-loop
   for (scope . original) in (niwa-session-external-conversations candidate)
   when (or (equal scope "root")
            (cl-find scope transcripts
                     :key (lambda (entry) (plist-get (cdr entry) :agent-path))
                     :test #'equal))
   append
   (let* ((record (copy-tree original))
          (boundaries (cl-remove-if
                       (lambda (entry) (> (plist-get entry :turn) turn))
                       (plist-get record :boundaries)))
          (latest (car (last boundaries))))
     (when (and (plist-get record :id) (not (plist-get record :boundaries)))
       (user-error "No recorded native answer boundary for %s; recover its Claude history before Rewind" scope))
     (cond
      ((plist-get latest :detached)
       (list (cons scope (list :engine 'claude-code :state 'unstarted
                               :boundaries boundaries))))
      (latest
       (setq record (plist-put record :boundaries boundaries)
             record (plist-put record :id (plist-get latest :id))
             record (plist-put record :host (plist-get latest :host))
             record (plist-put record :directory (plist-get latest :directory)))
       (unless (eq 'diverged (plist-get record :state))
         (setq record (plist-put record :state
                                 (if (or (and (< (plist-get latest :turn) turn)
                                              (or (equal scope "root")
                                                  (< (length boundaries)
                                                     (length (plist-get original :boundaries)))))
                                         (and (not (equal scope "root"))
                                              (or (memq (plist-get original :state) '(uncertain in-flight))
                                                  (plist-get original :start-failed))))
                                     'uncertain 'ready))))
       (list (cons scope record)))))))

(defvar niwa-session-rewind--native-committed nil
  "Non-nil once a publication may own the prepared native histories.")

(defun niwa-session-rewind--prepare-native
    (session buffer candidate continue complete)
  "Prepare native CANDIDATE for SESSION and BUFFER, then call CONTINUE.
COMPLETE receives the result and nil, or nil and an error string.  Without
COMPLETE, asynchronous failures are reported in SESSION's diagnostic scope."
  (let ((head (plist-get (niwa-session-publication session) :head))
        (tick (buffer-chars-modified-tick buffer))
        (source (niwa-session-artifacts-printed-value
                 (niwa-session-artifacts--live-sidecar session buffer)))
        (scope (niwa-diagnostic-scope session)))
    (with-current-buffer buffer
      (niwa-claude-code-fork-histories
       (niwa-session-external-conversations candidate)
       (lambda (histories failure cleanup)
         (let (result (niwa-session-rewind--native-committed nil))
           (unwind-protect
               (condition-case err
                   (unless failure
                     (unless (and (buffer-live-p buffer)
                                  (eq session (buffer-local-value 'niwa--session buffer))
                                  (= tick (buffer-chars-modified-tick buffer))
                                  (equal source
                                         (niwa-session-artifacts-printed-value
                                          (niwa-session-artifacts--live-sidecar session buffer)))
                                  (equal head (plist-get
                                               (niwa-session-publication-read
                                                (niwa-session-save-path session)) :head)))
                       (user-error "Session source changed during native history preparation; retry"))
                     (niwa-session-artifacts-assert-mutation-authority session buffer)
                     (niwa-session-rewind-assert-stable-source session buffer "rewinding")
                     (setf (niwa-session-external-conversations candidate) histories)
                     (setq result (funcall continue candidate)))
                 ((error quit) (setq failure (error-message-string err))))
             (unless niwa-session-rewind--native-committed (funcall cleanup)))
           (if complete (funcall complete result failure)
             (when failure
               (niwa-diagnostic-warning scope 'niwa failure)))))
       session))))

(defun niwa-session-rewind-prepare-transcript-fork (session buffer target)
  "Check SESSION and BUFFER for Fork and detach foreign answers at TARGET.
Check the selected answers, not the current installation of the tip."
  (niwa-session-rewind-assert-stable-source session buffer "forking" t)
  (when (niwa-session-external-conversations session)
    ;; Detached boundaries still own the required selection at the cutoff.
    ;; Reject edits before projection can drop the evidence.  Legacy histories
    ;; without coordinates retain their original local-history restriction.
    (cl-loop for (_ . record) in (niwa-session-external-conversations session)
             when (and (plist-get record :id)
                       (not (niwa-claude-code-history-needs-excerpt-p record))
                       (not (plist-get record :boundaries)))
             do (niwa-engine-assert-local-history session "forking"))
    (let* ((turn (plist-get target :cum-turn))
           (transcripts (niwa-session-rewind-reduce-agent-transcripts
                         (niwa-session-agent-transcripts session) turn))
           (histories (niwa-session-rewind--reduce-native-histories session turn transcripts))
           (answer (car (last (plist-get (cdr (assoc "root" histories)) :boundaries)))))
      ;; A takeover checkpoint or an earlier answer can survive when the
      ;; adapter omitted the selected root answer's message ID.
      (when (and (niwa-engine-external-history-p session t)
                 (not (and (equal turn (plist-get answer :turn)) (plist-get answer :message-id))))
        (user-error "Forking is unavailable for external conversations without a recorded answer at turn %s" turn))
      (dolist (entry histories)
        (let ((record (cdr entry)))
          (when (plist-get record :id)
            (setcdr entry (or (niwa-claude-code-fork-detach
                               (car entry) record (car (last (plist-get record :boundaries))))
                              (niwa-engine-assert-local-history session "forking"))))))
      histories)))

(defun niwa-session-rewind-prepare-origin-fork (session buffer target continue complete)
  "Prepare SESSION's native history through TARGET for CONTINUE.
BUFFER owns SESSION; COMPLETE receives the result and an optional error."
  (let ((candidate (niwa-session-rewind--rewind-candidate session target 'after)))
    (when (and (niwa-engine-external-history-p session t)
               (not (niwa-engine-external-history-p candidate t)))
      (user-error "No retained native history at the accepted Plan answer"))
    (niwa-session-rewind--prepare-native session buffer candidate continue complete)))

(defun niwa-session-rewind-copy-session-state (from to)
  "Copy every cl-struct slot from session FROM into TO.
The `skills' slot is a scan of this Emacs's own workspace, never persisted,
so FROM (a deserialized session) carries none; keep TO's catalog."
  (let ((skills (niwa-session-skills to)))
    (dotimes (index (length from))
      (aset to index (aref from index)))
    (setf (niwa-session-skills to) skills)))

(defun niwa-session-rewind--copy-rewind-session-state (from to)
  "Copy Rewind state from FROM into TO without replacing durability runtime."
  (let ((origin (niwa-session-merged-origin to (niwa-session-origin from)))
        (pending (niwa-session-pending-publication to))
        (publication (niwa-session-publication to))
        (checkpoint (niwa-session-checkpoint-state to))
        (queue (niwa-session-publication-queue to))
        (uncommitted
         (niwa-session-publication-uncommitted-batches to))
        (active (niwa-session-publication-active-p to))
        (lease (niwa-session-lease to))
        (ownership-epoch (niwa-session-ownership-epoch to))
        (timer (niwa-session-lease-renewal-timer to)))
    (niwa-session-rewind-copy-session-state from to)
    (setf (niwa-session-origin to) origin
          (niwa-session-pending-publication to) pending
          (niwa-session-publication to) publication
          (niwa-session-checkpoint-state to) checkpoint
          (niwa-session-publication-queue to) queue
          (niwa-session-publication-uncommitted-batches to) uncommitted
          (niwa-session-publication-active-p to) active
          (niwa-session-lease to) lease
          (niwa-session-ownership-epoch to) ownership-epoch
          (niwa-session-lease-renewal-timer to) timer)))

(defun niwa-session-rewind-materialize-publication
    (session publication staging-path)
  "Materialize SESSION's committed PUBLICATION below STAGING-PATH.

Only the publication's logical artifacts are copied.  Lease, publication,
recovery, and other control paths are never materialized.

STAGING-PATH is created when absent."
  (unless publication
    (error "Portable project operation requires a committed session publication"))
  (make-directory staging-path t)
  (let ((root (file-name-as-directory (expand-file-name staging-path)))
        copied)
    (dolist (entry (plist-get publication :artifacts))
      (let* ((logical (car entry))
             (destination (expand-file-name logical root))
             (published (plist-get (cdr entry) :published))
             ;; SHA-256 alone cannot verify a transcript's decoded range.
             (local-p (and (stringp published) (not (file-remote-p published))
                           (not (file-remote-p staging-path))
                           (not (niwa-session-artifacts-source-range logical 0))
                           (null (niwa-session-publication-uncommitted-batches session))
                           (not (niwa-session-pending-publication session)))))
        ;; Staging is a fresh directory this operation created, so a lexical
        ;; check after `expand-file-name' resolved any `..' is containment;
        ;; resolving true names cost a tenth of a large Save As.
        (unless (string-prefix-p root destination)
          (error "Session artifact escapes staging: %s" logical))
        (make-directory (file-name-directory destination) t)
        (if local-p
            ;; Immutable local bytes are copied by the kernel and verified
            ;; against the manifest, instead of passing through Lisp.
            (progn
              (copy-file published destination t)
              (push (list logical destination (plist-get (cdr entry) :sha256))
                    copied))
          (let ((content (niwa-session-artifacts--read-published-artifact publication logical))
                (coding-system-for-write 'no-conversion))
            (write-region content nil destination nil 'silent)))))
    ;; One verification pass hashes every copy together.
    (setq copied (nreverse copied))
    (cl-mapc (lambda (copy digest)
               (unless (equal (nth 2 copy) digest)
                 (error "Session artifact does not match its manifest: %s"
                        (car copy))))
             copied
             (niwa-session-publication--files-sha256
              (mapcar #'cadr copied)))))

(defun niwa-session-rewind--prune-remote-rewind-staging
    (candidate target staging-path)
  "Remove post-target artifacts from CANDIDATE's STAGING-PATH snapshot.
TARGET identifies the retained segment and turn."
  (let ((target-segment (plist-get target :segment))
        (stems
         (delq nil
               (mapcar
                (lambda (entry)
                  (when-let* ((path (plist-get (cdr entry) :path)))
                    (string-remove-suffix ".chat.org" path)))
                (niwa-session-agent-transcripts candidate)))))
    (dolist (path (directory-files-recursively staging-path ".*"))
      (let ((logical (file-relative-name path staging-path)))
        (when
            (or
             (and (string-match
                   "\\`segment-\\([0-9]+\\)\\.\\(?:chat\\.org\\|p[0-9]+\\.\\(?:sealed\\.org\\|index\\.eld\\)\\)\\'"
                   logical)
                  (> (string-to-number (match-string 1 logical))
                     target-segment))
             (and (string-prefix-p "agents/" logical)
                  ;; A surviving child owns every file named after its
                  ;; transcript stem: archives, sealed parts and indexes.
                  (not (cl-some
                        (lambda (stem)
                          (string-prefix-p (concat stem ".") logical))
                        stems)))
             (string-prefix-p "plans/" logical)
             (or (member logical '(".lock" ".lease" ".publications"
                                  ".recovery"))
                 (string-prefix-p ".recovery/" logical)))
          (delete-file path))))
    (let ((plans (file-name-concat staging-path "plans")))
      (when (file-directory-p plans)
        (delete-directory plans t)))))

(defun niwa-session-rewind--instruction-path (session file)
  "Resolve receipt FILE under SESSION's current working directory."
  (when-let* ((cwd (niwa-session-working-directory session)))
    (niwa-instruction-retained-path cwd (niwa-session-ancestor-checkout-roots session) file)))

(defun niwa-session-rewind-retain-path-scopes (source candidate segment)
  "Add SOURCE's retained root instruction paths in SEGMENT to CANDIDATE.
The current buffer holds the retained transcript.  Only the injection
records establish when a path was learned; never inherit a delivery hash."
  (when (and (> segment (or (plist-get (car (last (niwa-session-chapters candidate))) :segment) 0))
             (not (and (niwa-session-draft source) (not (niwa-session-draft candidate)))))
    (unless (derived-mode-p 'org-mode)
      (delay-mode-hooks (org-mode))
      (niwa-transcript-restore-properties))
    (let ((isolated (niwa-shared-conversation-ranges)))
      (dolist (span (niwa-transcript-audit-buffer-spans 'injected-reminders))
        (let ((record (plist-get span :record)) (at (plist-get span :start)))
          (when (and (equal (or (plist-get record :recipient) "/root") "/root")
                     (not (cl-some (lambda (range)
                                     (and (<= (plist-get range :start) at)
                                          (< at (plist-get range :end))))
                                   isolated)))
            (dolist (item (plist-get record :items))
              (when-let* ((type (plist-get item :type))
                          ((eq (car-safe type) 'workspace-instructions))
                          ((equal (or (plist-get item :recipient) "/root") "/root"))
                          (file (cdr type))
                          ((stringp file)) ((file-name-absolute-p file))
                          (retained (niwa-session-rewind--instruction-path candidate file)))
                (cl-pushnew (list (list "/root" retained))
                            (niwa-session-workspace-instruction-hashes candidate) :test #'equal)))))))))

(defun niwa-session-rewind--retained-receipts (session candidate directory buffer)
  "Collect SESSION's retained paths for CANDIDATE and return mail receipt IDs.
Read staged segments from DIRECTORY and BUFFER.
BUFFER contains the already trimmed last segment of the retained history."
  (let ((last (buffer-local-value 'buffer-file-name buffer)) ids)
    (cl-labels ((collect-ids (segment)
                  (niwa-session-rewind-retain-path-scopes session candidate segment)
                  (dolist (span (niwa-transcript-audit-buffer-spans 'mailbox-receipt))
                    (let ((id (plist-get (plist-get span :record) :id)))
                      (when (and (stringp id)
                                 (or (string-prefix-p "request:" id) (string-prefix-p "report:" id)))
                        (cl-pushnew id ids :test #'equal))))))
      (dolist (path (directory-files directory t "\\`segment-[0-9]+\\.\\(?:chat\\|p[0-9]+\\.sealed\\)\\.org\\'"))
        (unless (equal path last)
          (with-temp-buffer
            (insert-file-contents path)
            (delay-mode-hooks (org-mode))
            (niwa-transcript-restore-properties)
            (let ((name (file-name-nondirectory path)))
              (collect-ids (or (niwa-session-artifacts-segment-number name)
                               (car (niwa-session-artifacts-part-number name))))))))
      (with-current-buffer buffer (collect-ids (niwa-session-current-segment candidate))))
    (when ids
      (cl-set-difference ids (niwa-coordination-acknowledged-mail-ids session ids) :test #'equal))))

(defun niwa-session-rewind--stage-rewind
    (session candidate target staging-path staging-buffer publication)
  "Stage CANDIDATE and TARGET from SESSION under STAGING-PATH.

Materialize only PUBLICATION's immutable logical artifacts; lease and
publication control directories are never copied."
  (niwa-session-rewind-materialize-publication session publication staging-path)
  (let ((source (copy-sequence session))
        ;; The candidate already decided which turn survives, so the
        ;; transcript cutoff follows it instead of deciding again.
        (before-p (< (or (niwa-session-turn-count candidate) 0)
                     (or (plist-get target :cum-turn) 0))))
    (setf (niwa-session-save-path source) staging-path)
    (niwa-session-rewind-load-rewind-target
     source staging-buffer target before-p))
  (with-current-buffer staging-buffer
    (setq buffer-file-name
          (niwa-session-artifacts-segment-path
           staging-path (plist-get target :segment)))
    (niwa-session-artifacts-stabilize-gptel-bounds)
    (niwa-session-artifacts-update-prompt-index
     candidate staging-buffer)
    (niwa-session-persistence-write-current-buffer-atomically
     buffer-file-name)
    (set-buffer-modified-p nil))
  ;; Parts at and after a sealed target now belong to its tail.
  (cl-loop with segment = (plist-get target :segment)
           for part from (1+ (length (plist-get (buffer-local-value 'niwa-selection-sealed staging-buffer)
                                                :parts)))
           for path = (expand-file-name (niwa-session-artifacts-part-name segment part) staging-path)
           while (file-exists-p path)
           do (delete-file path)
           (delete-file (expand-file-name (niwa-session-artifacts-part-name segment part t) staging-path)))
  (cl-loop for segment from (1+ (plist-get target :segment))
           to (or (niwa-session-current-segment session) 1)
           for path = (niwa-session-artifacts-segment-path
                       staging-path segment)
           when (file-exists-p path)
           do (delete-file path))
  (niwa-session-rewind--prune-remote-rewind-staging
   candidate target staging-path)
  (let ((ids (niwa-session-rewind--retained-receipts session candidate staging-path staging-buffer)))
    (niwa-session-codec-write
     (niwa-session-artifacts-sidecar-path staging-path)
     (niwa-session-checkpoint-add-receipts
      candidate (niwa-session-artifacts--live-sidecar candidate staging-buffer) ids)))
  (let ((decoded
         (niwa-session-codec-deserialize
          (niwa-session-codec-read
           (niwa-session-artifacts-sidecar-path staging-path))
          (niwa-session-workspace session))))
    (setf (niwa-session-checkpoint-state candidate)
          (niwa-session-checkpoint-state (plist-get decoded :session)))
    decoded))

(defun niwa-session-rewind-rewind-publication-artifacts
    (session buffer staging-path &optional state)
  "Return STAGING-PATH as SESSION replacement artifacts, sidecar last.

SESSION supplies the owned publication path.  BUFFER supplies live transcript
state.  STATE, when non-nil, supplies the logical sidecar state without
replacing SESSION's live lease runtime."
  (niwa--with-gc-busy
    (let* ((save-path (niwa-session-save-path session))
           (sidecar-name "session.meta.eld")
           (begins (niwa-session-seal-begins staging-path))
           artifacts)
      (dolist (path (sort (directory-files-recursively staging-path ".*")
                          #'string<))
        (let ((logical (file-relative-name path staging-path)))
          (when (and (not (equal logical sidecar-name))
                     (niwa-session-publication-logical-path-p logical))
            ;; The staged file is handed over whole: reading every artifact
            ;; into a string doubled a large Save As's allocation.
            (push
             (append (list :path (expand-file-name logical save-path)
                           :source-file path)
                     ;; A replacement keeps no committed range to inherit.
                     (when-let* ((begin (assoc logical begins)))
                       (list :begin (cdr begin))))
             artifacts))))
      ;; Input can arrive while confirming a rewind or preparing native history.
      (when state
        (setf (niwa-session-origin state)
              (niwa-session-merged-origin session (niwa-session-origin state))))
      (append
       (nreverse artifacts)
       (list
        (list
         :path (niwa-session-artifacts-sidecar-path save-path)
         :content
         (niwa-session-artifacts-printed-value
          (niwa-session-checkpoint-add-receipts
           (or state session) (niwa-session-artifacts--live-sidecar (or state session) buffer)))
         :commit-marker t
         :replace t))))))

(defun niwa-session-rewind--failure-backtrace ()
  "Return a printable backtrace for the error currently being signaled.

Call this from a `handler-bind' handler, before the stack unwinds.  A
committed portable Rewind cannot be rolled back, so a local application
step that fails afterwards has to name its own frame."
  (ignore-errors
    (backtrace-to-string (backtrace-get-frames nil))))

(defun niwa-session-rewind--install-rewind-buffer
    (buffer staging-buffer session target)
  "Install STAGING-BUFFER as BUFFER for rewound SESSION at TARGET."
  (with-current-buffer buffer
    (let ((inhibit-read-only t))
      ;; `replace-region-contents' runs `after-change-functions', where
      ;; org-fold's fragility check walks one character back from a
      ;; folded region.  A transcript whose folded drawer or block starts
      ;; at point-min makes that `backward-char' signal
      ;; `beginning-of-buffer' and abort an already committed Rewind, so
      ;; the wholesale replacement runs with change hooks inhibited.  The
      ;; rerender below rebuilds the display from the new text anyway.
      (let ((inhibit-modification-hooks t))
        (niwa-session-artifacts-replace-transcript-contents staging-buffer))
      ;; `replace-region-contents' keeps the properties on text it did
      ;; not have to change, so the retained leading blank lines still
      ;; carry the discarded turns' transcript properties.
      (niwa-session-rewind--strip-blank-transcript-properties)
      (niwa-session-seal-restore session)
      (setq buffer-file-name
            (niwa-session-artifacts-segment-path
             (niwa-session-save-path session)
             (plist-get target :segment))
            buffer-file-truename
            (file-truename buffer-file-name))
      (set-buffer-modified-p nil)
      (set-visited-file-modtime)))
  (niwa-session-persistence-notify-session-event
   session 'reset-status-panel)
  (niwa-session-persistence-notify-session-event
   session 'rerender)
  (niwa-session-persistence-notify-session-event
   session 'replace-history))

(defun niwa-session-rewind--end-store-intent (session committed label)
  "Resolve SESSION's instruction store Rewind intent; warn if that fails.
COMMITTED is the Rewind outcome and LABEL names the Rewind in the warning.
An intent left behind names the original turn count, so the next resolution
drops it without pruning anything."
  (condition-case err
      (niwa-instruction-store-rewind-end session committed)
    (error
     (niwa-diagnostic-warning
      (niwa-diagnostic-scope session) 'niwa
      (format (if committed
                  "%s committed, but the instruction store still holds the discarded activity; it is pruned before the next request or at resume: %s"
                "%s rolled back; its instruction store intent is dropped later: %s")
              label (error-message-string err))
      :warning))))

(defun niwa-session-rewind--commit-rewind
    (session buffer target boundary prepared)
  "Commit SESSION and BUFFER to TARGET through one head CAS.
BOUNDARY selects the turn side; PREPARED supplies forked native histories."
  (let* ((workspace (niwa-session-workspace session))
         (save-path (niwa-session-save-path session))
         (publication
          (or (niwa-session-publication session)
              (niwa-session-publication-read save-path)
              (error "Portable project Rewind requires a committed publication")))
         (head-before (plist-get publication :head))
         (temporary-root (make-temp-file "niwa-remote-rewind-" t))
         (staging-path (file-name-concat temporary-root "staging"))
         (candidate
          (or prepared (niwa-session-rewind--rewind-candidate
                        session target boundary)))
         (staging-buffer
          (generate-new-buffer " *niwa-remote-rewind-staging*"))
         (niwa-instruction-store--inhibit workspace)
         publish-attempted
         committed
         post-commit-error
         operation-error)
    (unwind-protect
        (condition-case err
            (progn
              (with-current-buffer staging-buffer
                (funcall (buffer-local-value 'major-mode buffer)))
              (niwa-instruction-store-rewind-begin
               session (or (niwa-session-turn-count candidate) 0)
               (plist-get target :cum-turn))
              ;; Session materialization and the head recheck are one
              ;; synchronous target operation.  Timer renewal stays off-target
              ;; until the wrapper proves the same generation still owns it.
              (niwa-session-durability-call-with-reserved-lease
               session
               (lambda ()
                 (let ((current
                        (niwa-session-publication-read
                         save-path)))
                   (unless (and current
                                (equal head-before
                                       (plist-get current :head)))
                     (user-error
                      "Session state changed before portable project Rewind; retry"))
                   (setq publication current)
                   (setf (niwa-session-publication session) current))
                 (niwa-session-rewind--stage-rewind
                  session candidate target staging-path staging-buffer
                  publication)))
              (setq publish-attempted t)
              (condition-case publish-error
                  (niwa-session-publication-publish
                   session
                   (niwa-session-rewind-rewind-publication-artifacts
                    session staging-buffer staging-path candidate))
                (error
                 ;; The captured head changes at marker CAS, before final lease
                 ;; normalization.  A changed head is already committed and
                 ;; must never be rolled back as though publication failed.
                 (if (not
                      (equal head-before
                             (plist-get (niwa-session-publication session)
                                        :head)))
                     (setq committed t
                           niwa-session-rewind--native-committed t
                           post-commit-error publish-error)
                   (signal (car publish-error) (cdr publish-error)))))
              (unless committed
                (unless
                    (not
                     (equal head-before
                            (plist-get (niwa-session-publication session)
                                       :head)))
                  (error "Portable project Rewind did not commit a publication head"))
                (setq committed t))
              (setq niwa-session-rewind--native-committed t)
              ;; Only the successful head CAS installs logical session state.
              (niwa-session-rewind--copy-rewind-session-state
               candidate session)
              ;; The head is committed and cannot be rolled back, so a
              ;; failed buffer install must not abandon the instruction
              ;; and buffer refreshes that follow it.
              (let (install-backtrace)
                (condition-case install-error
                    (handler-bind
                        ((error
                          (lambda (_error)
                            (setq install-backtrace
                                  (niwa-session-rewind--failure-backtrace)))))
                      (niwa-session-rewind--install-rewind-buffer
                       buffer staging-buffer session target))
                  (error
                   (niwa-diagnostic-warning (niwa-diagnostic-scope session)
                    'niwa
                    (concat
                     (format
                      "Portable project Rewind committed, but the transcript buffer did not install: %s"
                      (error-message-string install-error))
                     (and install-backtrace (concat "\n" install-backtrace)))
                    :warning))))
              ;; The workspace store owns the current set: prune the records
              ;; here and in the store.
              (niwa-session-rewind--end-store-intent
               session t "Portable project Rewind"))
          (error (setq operation-error err)))
      (unless committed
        (niwa-session-rewind--end-store-intent
         session nil "Portable project Rewind")
        (when publish-attempted
          (condition-case err
              (niwa-session-publication-discard-rolled-back session)
            (error
             (niwa-diagnostic-warning (niwa-diagnostic-scope session) 'niwa
              (format "Rewind publication cleanup failed: %s" (error-message-string err)))))))
      (when (buffer-live-p staging-buffer)
        (with-current-buffer staging-buffer
          (set-buffer-modified-p nil))
        (kill-buffer staging-buffer))
      (when (file-directory-p temporary-root)
        (delete-directory temporary-root t)))
    (when operation-error
      (if committed
          (error "Portable project Rewind committed, but local state failed: %s"
                 (error-message-string operation-error))
        (signal (car operation-error) (cdr operation-error))))
    (when post-commit-error
      (error "Portable project Rewind committed, but lease finalization failed: %s"
             (error-message-string post-commit-error)))
    t))

(defun niwa-session-rewind--rewind-confirmation (session impact)
  "Return the Rewind confirmation for SESSION and IMPACT.

The prompt names the boundary and both sides of it, because naming only
the selected turn leaves the reader to guess whether it survives."
  (let* ((target (plist-get impact :target))
         (plan (plist-get impact :file-plan))
         (candidates (cl-count-if (lambda (entry) (plist-get entry :candidate)) plan))
         (exact (cl-remove-if (lambda (entry) (or (plist-get entry :candidate)
                                                 (plist-get entry :snapshot-gap))) plan))
         (prepared (cl-count-if (lambda (entry) (plist-get entry :after)) exact)))
    (format "Rewind %s %s S%d T%d: keep %d turn%s, discard %d (%s%s%sno checkout writes; %s)? "
            (niwa-session-name session)
            (if (eq (plist-get impact :boundary) 'after) "keeping" "to before")
            (plist-get target :segment)
            (plist-get target :turn)
            (plist-get impact :surviving-turns)
            (if (= 1 (plist-get impact :surviving-turns)) "" "s")
            (plist-get impact :discarded-turns)
            (if exact (format "%d file(s) prepared, %d held; " prepared (- (length exact) prepared)) "")
            (if (> candidates 0) (format "%d snapshot candidate(s); " candidates) "")
            (if-let* ((gaps (plist-get impact :checkpoint-gaps)))
                (format "%d coverage gap(s); " (length gaps)) "")
            (niwa-session-rewind--redo-availability session))))

(defun niwa-session-rewind--choose-scope (target boundary)
  "Choose Rewind's scope at TARGET and BOUNDARY before reading files."
  (pcase (car (read-multiple-choice
               (format "Rewind %s S%d T%d?"
                       (if (eq boundary 'after) "keeping" "to before")
                       (plist-get target :segment) (plist-get target :turn))
               '((?c "conversation only" "Do not inspect working files")
                 (?f "conversation and file review" "Prepare eligible reversals without writing files")
                 (?q "cancel" "Change nothing"))))
    (?c 'conversation)
    (?f 'files)
    (_ 'abort)))

(defun niwa-session-rewind-rewind
    (buffer target &optional boundary scope confirm-function complete)
  "Rewind BUFFER to TARGET, selecting BOUNDARY and SCOPE.
CONFIRM-FUNCTION confirms conversation impact without host UI.  COMPLETE
receives (RESULT ERROR), with ERROR nil or a string.  Native preparation
returns `:pending'; local history still completes synchronously."
  (let* ((niwa-session-rewind--native-committed nil)
         (result (niwa-session-rewind--rewind
                  buffer target boundary scope confirm-function complete)))
    (when (and complete (not (eq result :pending)))
      (funcall complete result nil))
    result))

(defun niwa-session-rewind--rewind
    (buffer target &optional boundary scope confirm-function complete)
  "Rewind BUFFER's session in place to stable assistant TARGET.

BOUNDARY says which side of TARGET's turn the transcript ends on.  With
`after', TARGET's turn is the last one kept, which is what pointing at a
response asks for.  With `before' -- the default -- TARGET's turn is
discarded with everything later, which is what picking one of the user's
own prompts asks for, since the point of naming a prompt is to return to
just before sending it.
SCOPE is `conversation' to leave files alone, or `files' to prepare a review.
With `choose', offer a scope choice if discarded turns have captured files.
Nil prepares a review for programmatic callers.
CONFIRM-FUNCTION confirms impact without opening host UI.
COMPLETE receives (RESULT ERROR), where ERROR is nil or a string.  Native
preparation returns `:pending'; local history still completes synchronously."
  (let ((session (buffer-local-value 'niwa--session buffer))
        (niwa-session-artifacts-backup-cache
         (or niwa-session-artifacts-backup-cache (make-hash-table :test #'equal))))
    (unless (and session (plist-get target :fork-point-id))
      (user-error "Rewind requires a settled assistant response"))
    (niwa-session-artifacts-assert-mutation-authority session buffer)
    (setq target
          (niwa-session-rewind-resolve-fork-target
           session target))
    (niwa-session-rewind-assert-stable-source
     session buffer "rewinding")
    (when (niwa-session-note-conversation session)
      (niwa-instruction-store-sync (niwa-session-workspace session)))
    (let* ((turn (plist-get target :cum-turn))
           (first-discarded (if (eq boundary 'after) (1+ turn) turn))
           (captured (and (eq scope 'choose)
                          (or (cl-some (lambda (entry)
                                        (and (>= (car entry) first-discarded) (cdr entry)))
                                      (niwa-session-file-snapshots session))
                              (niwa-workspace-snapshot-available-p session first-discarded))))
           (head (plist-get (niwa-session-publication session) :head))
           (chosen-scope (if (eq scope 'choose)
                             (if captured (niwa-session-rewind--choose-scope target boundary)
                               'conversation)
                           (or scope 'files)))
           (review (eq chosen-scope 'files))
           (impact (unless (eq chosen-scope 'abort)
                     (niwa-session-rewind--rewind-impact
                      session target
                      (and review (niwa-session-rewind-review-plan session first-discarded))
                      boundary))))
      (when impact
        (cond
         ((niwa-session-rewind--rewind-impact-empty-p impact)
          (message "Already at this state") nil)
         ((if confirm-function (funcall confirm-function impact)
            (yes-or-no-p (niwa-session-rewind--rewind-confirmation session impact)))
          (niwa-session-artifacts-assert-mutation-authority session buffer)
          (niwa-session-rewind-assert-stable-source session buffer "rewinding")
          (unless (equal head (plist-get (niwa-session-publication session) :head))
            (user-error "Session changed while confirming Rewind; retry"))
            (let* ((native (niwa-session-external-conversations session))
                 (finish
                  (lambda (candidate)
                    (niwa-session-rewind--commit-rewind session buffer target boundary candidate)
                    (with-current-buffer buffer (niwa--run-session-start-hooks "rewind"))
                    (let ((review-buffer
                           (and (or (and review (plist-get impact :file-plan))
                                    (and (or review (and (eq scope 'choose) (not confirm-function)))
                                         (plist-get impact :checkpoint-gaps)))
                                (niwa-session-rewind-review-create session impact))))
                      (when (and review-buffer (not native) (not confirm-function))
                        (display-buffer review-buffer '(nil (inhibit-same-window . t))))
                      (message "niwa: rewound %s %s S%d T%d; discarded %d turn(s); no checkout files changed%s"
                               (niwa-session-name session)
                               (if (eq boundary 'after) "keeping" "to before")
                               (plist-get target :segment) (plist-get target :turn)
                               (plist-get impact :discarded-turns)
                               (if review-buffer (format "; review: %s" (buffer-name review-buffer)) "")))
                    t)))
            (if native
                (niwa-session-rewind--prepare-native
                 session buffer
                 (niwa-session-rewind--rewind-candidate session target boundary)
                 finish complete)
              (funcall finish nil)))))))))


;;
;;; Redo: restoring a published head

(defun niwa-session-rewind-published-heads (session)
  "Return SESSION's restorable published heads, newest first.

One entry per distinct settled turn state rather than one per published
generation: a generation is written on every committed save, so a turn
that streamed for a minute leaves dozens of heads whose transcripts
differ only in how much of that turn had arrived.  Restoring to any of
them means restoring the same conversation, so the newest generation for
a given turn count and fork point stands for all of them.  The state the
session is already in is excluded for the same reason.

Each entry carries `:head', `:time', `:transcript-bytes', and the turn
facts from the published sidecar.  Workspace-free sessions have no heads."
  (when (niwa-session-codec-portable-authority-p session)
    (let* ((session-dir (niwa-session-save-path session))
           (current
            (or (plist-get (niwa-session-publication session) :head)
                (niwa-session-durability-publication-head session-dir)))
           (seen (make-hash-table :test #'equal))
           entries)
      (when session-dir
        (when-let* ((facts (and current
                                (niwa-session-publication-head-facts
                                 session-dir current)))
                    (turn-count (plist-get facts :turn-count)))
          (puthash (list turn-count (plist-get facts :fork-point-id))
                   t seen))
        (dolist (summary (niwa-session-publication-generation-summaries
                          session-dir))
          (let* ((head (plist-get summary :head))
                 (key (and (niwa-session-publication-settled-summary-p
                            summary)
                           (list (plist-get summary :turn-count)
                                 (plist-get summary :fork-point-id)))))
            ;; No key means the head has no settled turn state to offer:
            ;; either its sidecar could not be read or it captured a turn
            ;; mid-stream.
            (when (and key
                       (not (equal head current))
                       (not (gethash key seen)))
              (puthash key t seen)
              (push summary entries)))))
      ;; Ordered by the turn state each head restores, not by when it was
      ;; published: the reader is choosing a point in the conversation.
      (sort (nreverse entries)
            (lambda (left right)
              (let ((left-turn (or (plist-get left :turn-count) 0))
                    (right-turn (or (plist-get right :turn-count) 0)))
                (if (= left-turn right-turn)
                    (time-less-p (plist-get right :time)
                                 (plist-get left :time))
                  (> left-turn right-turn))))))))

(defun niwa-session-rewind--load-restored-transcript
    (buffer staging-path segment)
  "Load STAGING-PATH's SEGMENT transcript into BUFFER."
  (let ((segment-path
         (niwa-session-artifacts-segment-path staging-path segment)))
    (unless (file-regular-p segment-path)
      (error "Published head has no segment %d transcript" segment))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (let ((buffer-file-name segment-path))
          (insert-file-contents segment-path)
          (when (derived-mode-p 'org-mode)
            (when (fboundp 'niwa--chat-buffer-disable-org-element-cache)
              (niwa--chat-buffer-disable-org-element-cache))
            (niwa-transcript-restore-properties)))
        (niwa-session-artifacts-strip-gptel-config-properties)
        (niwa-session-artifacts-stabilize-gptel-bounds))
      (setq buffer-file-name nil)
      (set-buffer-modified-p nil))))

(defun niwa-session-rewind-restore-head
    (session buffer head &optional confirm-function complete)
  "Restore SESSION and BUFFER to HEAD, optionally notifying COMPLETE.
CONFIRM-FUNCTION may confirm the conversation-only impact.
COMPLETE receives (RESULT ERROR), with ERROR nil or a string.  Native history
is forked asynchronously before restoration and returns `:pending'."
  (let* ((niwa-session-rewind--native-committed nil)
         (result
         (catch 'niwa-native-preparation
           (niwa-session-rewind--restore-head
            session buffer head confirm-function nil complete))))
    (when (and complete (not (eq result :pending)))
      (funcall complete result nil))
    result))

(defun niwa-session-rewind--restore-head
    (session buffer head &optional confirm-function prepared complete)
  "Republish SESSION's immutable HEAD and install its conversation in BUFFER.
No working files are read or written.  CONFIRM-FUNCTION can confirm the
restored turn count.  PREPARED supplies forked native histories and COMPLETE
receives the asynchronous result and error, if any."
  (unless (niwa-session-codec-portable-authority-p session)
    (user-error "A workspace session is required to restore published heads"))
  (niwa-session-rewind-assert-stable-source session buffer "restoring")
  (let* ((save-path (niwa-session-save-path session))
         (publication
          (or (niwa-session-publication-read save-path head)
              (user-error "Published head is unavailable: %s" head)))
         (head-before
          (plist-get (niwa-session-publication session) :head))
         (temporary-root (make-temp-file "niwa-session-restore-" t))
         (staging-path (file-name-concat temporary-root "staging"))
         (source (copy-sequence session))
         (staging-buffer (generate-new-buffer " *niwa-restore-staging*"))
         (workspace (niwa-session-workspace session))
         candidate committed)
    (setf (niwa-session-publication source) publication)
    (unwind-protect
        (progn
          (with-current-buffer staging-buffer
            (funcall (buffer-local-value 'major-mode buffer)))
          ;; Preparation reads immutable published bytes only, so it runs
          ;; before the lease is reserved: the user is not holding session
          ;; authority while a prompt waits.
          (niwa-session-rewind-materialize-publication
           source publication staging-path)
          (setq candidate
                (or (plist-get
                     (niwa-session-codec-deserialize
                      (niwa-session-codec-read
                       (niwa-session-artifacts-sidecar-path staging-path))
                      workspace)
                     :session)
                    (error "Published head has no readable sidecar")))
          (when prepared
            (setf (niwa-session-external-conversations candidate)
                  (niwa-session-external-conversations prepared)))
          ;; The sidecar carries logical state only; where the session
          ;; lives and what it talks to belong to the live session, as
          ;; they do on resume.  Its publication is the head being
          ;; restored, so retained file history resolves against it.
          ;; Wake-ups are live too: an old head's would fire again.
          (setf (niwa-session-save-path candidate) save-path
                (niwa-session-working-directory candidate)
                (niwa-session-working-directory session)
                (niwa-session-schedules candidate)
                (niwa-session-schedules session)
                (niwa-session-latest-late-delivery candidate)
                (niwa-session-latest-late-delivery session)
                (niwa-session-publication candidate) publication)
          (niwa-session-set-execution-target
           candidate (niwa-session-execution-target session))
          (niwa-session-rewind--load-restored-transcript
           staging-buffer staging-path
           (or (niwa-session-current-segment candidate) 1))
          (when (or prepared (null confirm-function)
                    (funcall confirm-function
                             (list :restored-turns (or (niwa-session-turn-count candidate) 0))))
            (when (and (not prepared)
                       (niwa-session-external-conversations candidate))
              (throw 'niwa-native-preparation
                     (niwa-session-rewind--prepare-native
                      session buffer candidate
                      (lambda (ready)
                        (niwa-session-rewind--restore-head session buffer head nil ready))
                      complete)))
            (niwa-session-durability-call-with-reserved-lease
             session
             (lambda ()
               (let ((current (niwa-session-publication-read save-path)))
                 (unless (and current (equal head-before (plist-get current :head)))
                   (user-error "Session state changed before restore; retry"))
                 (setf (niwa-session-publication session) current))))
            (unwind-protect
                (niwa-session-publication-publish
                 session
                 (niwa-session-rewind-rewind-publication-artifacts
                  session staging-buffer staging-path candidate)
                 t)
              (unless (equal head-before
                             (plist-get (niwa-session-publication session) :head))
                (setq committed t niwa-session-rewind--native-committed t)))
            (when (equal head-before
                         (plist-get (niwa-session-publication session)
                                    :head))
              (error "Restore did not commit a publication head"))
            (setq committed t)
            ;; Only the successful head CAS installs logical session state.
            (niwa-session-rewind--copy-rewind-session-state
             candidate session)
            (let (install-backtrace)
              (condition-case install-error
                  (handler-bind
                      ((error
                        (lambda (_error)
                          (setq install-backtrace
                                (niwa-session-rewind--failure-backtrace)))))
                    (niwa-session-rewind--install-rewind-buffer
                     buffer staging-buffer session
                     (list :segment
                           (or (niwa-session-current-segment session) 1))))
                (error
                 (niwa-diagnostic-warning (niwa-diagnostic-scope session)
                  'niwa
                  (concat
                   (format
                    "Session restored, but the transcript buffer did not install: %s"
                    (error-message-string install-error))
                   (and install-backtrace (concat "\n" install-backtrace)))
                  :warning))))
            (condition-case instruction-error
                ;; The store owns the notes: settle it for the restored turn
                ;; count and observe it, instead of loading a historical set.
                (niwa-session-artifacts-load-instructions session)
              (error
               (niwa-diagnostic-warning (niwa-diagnostic-scope session)
                'niwa
                (format
                 "Session restored, but instructions did not refresh: %s"
                 (error-message-string instruction-error))
                :warning)))
            (condition-case refresh-error
                (niwa-session-recovery-refresh-session-buffers session)
              (error
               (niwa-diagnostic-warning (niwa-diagnostic-scope session)
                'niwa
                (format "Session restored, but buffers did not refresh: %s"
                        (error-message-string refresh-error))
                :warning)))
            t))
      (when (buffer-live-p staging-buffer)
        (with-current-buffer staging-buffer (set-buffer-modified-p nil))
        (kill-buffer staging-buffer))
      (when (and (not committed) (niwa-session-pending-publication session))
        (condition-case nil
            (niwa-session-publication-discard-rolled-back session)
          (error nil)))
      (when (file-directory-p temporary-root)
        (delete-directory temporary-root t)))))

(defun niwa-session-rewind--published-head-label (entry)
  "Return the completion label for published head ENTRY.

  A head is named by the turn state it restores, so the label reads like
  the Rewind picker's: segment, turn, and that turn's prompt.  A settled
  head without a prompt falls back to its turn and transcript facts."
  (let ((turn (plist-get entry :turn))
        (segment (plist-get entry :segment))
        (prompt (plist-get entry :prompt))
        (stamp (format-time-string "%F %H:%M" (plist-get entry :time))))
    (cond
     ((and turn segment prompt)
      (format "S%d T%d  %s  %s" segment turn
              (niwa-session-rewind--prompt-label prompt) stamp))
     ((and (null prompt) (equal 0 (plist-get entry :turn-count)))
      (format "%s  before the first turn  %s"
              (if segment (format "S%d" segment) "  ")
              stamp))
     (t
     (format "%s  %s  %s"
              stamp
              (let ((count (plist-get entry :turn-count)))
                (format "%d turn%s" count (if (= 1 count) "" "s")))
              (if-let* ((bytes (plist-get entry :transcript-bytes)))
                  (format "%s transcript" (file-size-human-readable bytes))
                "no transcript"))))))

;;;###autoload
(defun niwa-redo ()
  "Restore this session's conversation to a previously published head.

This is the conversation-scope inverse of Rewind: every published head
stays immutable, so the state a Rewind moved away from can be
republished.  Redo never restores checkout files or workspace notes."
  (interactive)
  (let* ((buffer (niwa-session-rewind--command-buffer))
         (session (buffer-local-value 'niwa--session buffer))
         (scope (niwa-diagnostic-scope (or session buffer))))
    (unless session
      (niwa-diagnostic-user-error (niwa-diagnostic-scope buffer) "Active buffer has no niwa session"))
    (niwa-with-diagnostic-errors scope
      (niwa-session-rewind-assert-stable-source session buffer "restoring"))
    (unless (niwa-session-codec-portable-authority-p session)
      (niwa-diagnostic-user-error (niwa-diagnostic-scope session)
       "A workspace session is required to restore published heads"))
    (let ((heads (niwa-with-diagnostic-errors scope
                   (niwa-session-rewind-published-heads session))))
      (unless heads
        (niwa-diagnostic-user-error (niwa-diagnostic-scope session) "Session has no other published head"))
      (let* ((table (mapcar
                     (lambda (entry)
                       (cons (niwa-session-rewind--published-head-label
                              entry)
                             entry))
                     heads))
             (choice
              (completing-read
               "Restore session to published head: "
               (mapcar #'car table) nil t nil nil (caar table)))
             (entry (cdr (assoc choice table))))
        (unless entry
          (niwa-diagnostic-user-error (niwa-diagnostic-scope session) "No published head selected"))
        (niwa-with-diagnostic-errors scope
          (niwa-session-rewind-restore-head
           session buffer (plist-get entry :head)
           (lambda (impact)
             (yes-or-no-p
              (format "Redo %s (%d turns; conversation only, no checkout files written)? "
                      choice (plist-get impact :restored-turns))))
           (lambda (result failure)
             (cond
              (failure (niwa-diagnostic-warning scope 'niwa failure))
              (result
               (with-current-buffer buffer (niwa--run-session-start-hooks "restore"))
               (message "niwa: restored %s to %s; no checkout files changed"
                        (niwa-session-name session) (plist-get entry :head)))))))))))

(defun niwa-session-rewind-rewind-checkpoint
    (workspace checkpoint &optional buffer)
  "Rewind WORKSPACE to CHECKPOINT, resuming its session when needed.
BUFFER is the already-live execution session when available."
  (let ((session-id (plist-get checkpoint :session-id))
        (turn (plist-get checkpoint :turn)))
    (unless (and (stringp session-id) (natnump turn))
      (user-error "Malformed implementation checkpoint"))
    (unless buffer
      (setq buffer
            (niwa-session-persistence-resume-id workspace session-id)))
    (unless buffer
      (user-error "Execution session is unavailable: %s" session-id))
    (let* ((session (buffer-local-value 'niwa--session buffer))
           (target
            (and session
                 (cl-loop
                  for (_ . candidate) in
                  (niwa-session-rewind--prompt-candidates session)
                  when (= turn (plist-get candidate :cum-turn))
                  return candidate))))
      (unless target
        (user-error "Implementation checkpoint is unavailable: turn %s" turn))
      ;; Rewinding before an implementation discards that attempt, so the
      ;; checkpoint's own turn goes with it.
      (niwa-session-rewind-rewind buffer target 'before))))

;;;###autoload
(defun niwa-session-rewind--redo-availability (session)
  "Return how Rewind describes what SESSION can restore afterwards.

A workspace session's superseded head stays published, so its
conversation can be restored with `niwa-redo'."
  (if (niwa-session-codec-portable-authority-p session)
      "conversation-only redo"
    "no redo"))

(defun niwa-session-rewind--command-buffer ()
  "Return the session data buffer the current buffer commands."
  (cond
   ((and niwa--data-buffer
         (buffer-live-p niwa--data-buffer))
    niwa--data-buffer)
   (niwa--session
    (current-buffer))
   (t (niwa-diagnostic-user-error (niwa-diagnostic-scope (current-buffer)) "Not in a niwa chat or view buffer"))))

(defun niwa-rewind ()
  "Pick one of your prompts and Rewind the session to just before it.

The prompt you pick is discarded with everything after it, so the
session returns to the moment before you sent it -- which is what makes
re-asking it possible.  To keep a turn and discard only what follows,
Rewind from the view with point on that turn's response."
  (interactive)
  (let* ((buffer (niwa-session-rewind--command-buffer))
         (session (buffer-local-value 'niwa--session buffer))
         (scope (niwa-diagnostic-scope (or session buffer))))
    (unless session
      (niwa-diagnostic-user-error (niwa-diagnostic-scope buffer) "Active buffer has no niwa session"))
    (niwa-with-diagnostic-errors scope
      (niwa-session-rewind-assert-stable-source
       session buffer "rewinding"))
    (let* ((candidates
            (niwa-with-diagnostic-errors scope
              (niwa-session-rewind--prompt-candidates session))))
      (unless candidates
        (niwa-diagnostic-user-error (niwa-diagnostic-scope session) "Session has no recorded user prompts"))
      (let* ((lookup (make-hash-table :test #'equal)))
        (dolist (c candidates)
          (puthash (car c) (cdr c) lookup))
        (let* ((collection
                (niwa-session-rewind--prompt-collection-fn
                 candidates lookup))
               (default (caar (last candidates)))
               (chosen  (completing-read
                         "Rewind to before prompt: " collection nil t
                         nil 'niwa-session-rewind--prompt-history
                         default))
               (target (gethash chosen lookup)))
          (when target
            (niwa-with-diagnostic-errors scope
              (niwa-session-rewind-rewind buffer target 'before 'choose))))))))


(provide 'niwa-session-rewind)

;;; niwa-session-rewind.el ends here
