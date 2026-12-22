;;; niwa-claude-code-history.el --- Native history and recovery -*- lexical-binding: t -*-

;;; Commentary:
;; A native conversation's identity is durable before its prompt is sent; a
;; turn interrupted after that point is uncertain, never replayed.  Edited or
;; foreign history cannot resume.  Missing history can continue through
;; explicit, labelled transcript evidence.

;;; Code:

(require 'niwa-claude-code-backend)
(autoload 'niwa-claude-code-usage-input "niwa-claude-code-usage")
(require 'niwa-engine)
(require 'niwa-selection)
(require 'niwa-session-artifacts)
(require 'niwa-transcript)
(require 'niwa-compact-evidence)
(require 'niwa-turn)
(require 'niwa-working-context)

;; `niwa-agent-conversation'
(autoload 'niwa-agent-conversation-fenced-p "niwa-agent-conversation")

;; `niwa-agents'
(declare-function niwa-agent-invocation-buffer "niwa-agents" (invocation))
(declare-function niwa-agent-invocation-parent-session "niwa-agents" (invocation))
(declare-function niwa-agent-invocation-parent-turn "niwa-agents" (invocation))
(declare-function niwa-agent-invocation-require-path "niwa-agents" (invocation))
(declare-function niwa-agent-invocation-runtime-settled-p "niwa-agents" (invocation))

(defun niwa-claude-code-history-foreign-p (record)
  "Return non-nil when another machine or installation retained RECORD."
  (and (plist-get record :id)
       (not (and (eq 'claude-code (plist-get record :engine))
                 (equal (system-name) (plist-get record :host))
                 (equal (expand-file-name niwa-claude-code-directory)
                        (plist-get record :directory))))))

(defun niwa-claude-code-history-needs-excerpt-p (record)
  "Refuse edits to RECORD, otherwise return whether it needs a local start."
  (when (eq 'diverged (plist-get record :state))
    (user-error "The transcript was edited after Claude received it; use M-x niwa-claude-code-recover-history before continuing"))
  (niwa-claude-code-history-foreign-p record))

(defun niwa-claude-code-history-assert-current (record)
  "Reject native continuation of RECORD when it was edited or is foreign."
  (when (niwa-claude-code-history-needs-excerpt-p record)
    (user-error "This Claude history belongs to another installation; its transcript remains readable.  Use M-x niwa-claude-code-recover-history to continue from it")))

(defun niwa-claude-code-history-unresumable-p (record)
  "Return non-nil when RECORD's native history needs transcript recovery.
That is when it was refused as edited or foreign, or failed to start."
  (and (plist-get record :id)
       (or (eq 'diverged (plist-get record :state))
           (niwa-claude-code-history-foreign-p record)
           (plist-get record :start-failed))))

(defun niwa-claude-code-history-epoch (session child)
  "Return SESSION's active root or CHILD transcript number."
  (when (and child (not niwa--agent-invocation)) (niwa-selection-fail))
  (or (plist-get (niwa-selection-address session (and child niwa--agent-invocation)
                                         (point-min) (point-max)) :segment)
      (niwa-selection-fail)))

(defun niwa-claude-code-history-requirement (session child receipt)
  "Bind SESSION's published RECEIPT to its root or CHILD epoch."
  (list (niwa-claude-code-history-epoch session child) (niwa-selection-digest receipt)))

(defun niwa-claude-code-history--required (history)
  "Return the required (EPOCH DIGEST) at HISTORY's latest native boundary."
  (plist-get (car (last (plist-get history :boundaries))) :selection))

(defun niwa-claude-code-history-detached (history turn &optional requirement)
  "Return a transcript continuation replacing HISTORY at TURN with REQUIREMENT."
  (let ((required (or requirement (niwa-claude-code-history--required history)))
        (boundaries (unless (eq 'diverged (plist-get history :state))
                      (cl-remove turn (copy-tree (plist-get history :boundaries))
                                 :key (lambda (entry) (plist-get entry :turn))))))
    (list :engine 'claude-code :state 'unstarted
          :boundaries (append boundaries (list (append (list :turn turn :detached t)
                                                      (when required (list :selection required))))))))

(defun niwa-claude-code-history-note-selection (session child receipt)
  "Record the published RECEIPT for the current epoch of SESSION.
A retained CHILD owns a separate timeline at its parent turn."
  (let* ((scope (if child (niwa-agent-invocation-require-path child) "root"))
         (history (assoc scope (niwa-session-external-conversations session))))
    (when history
      (let ((turn (if child (niwa-agent-invocation-parent-turn child) (niwa-current-turn session))))
        (setcdr history (niwa-claude-code-history-detached
                         (cdr history) turn (niwa-claude-code-history-requirement session child receipt)))))))

(defun niwa-claude-code-history-open (owner id &optional boundary prior-history)
  "Return OWNER's in-flight native record for conversation ID.
BOUNDARY is the submitted input's (SEGMENT . OFFSET), protecting it from
undetected edits.  Preserve PRIOR-HISTORY's exact native boundaries.
The record is attached to OWNER's turn context."
  (let ((record (list :engine 'claude-code :id id :host (system-name)
                      :directory (expand-file-name niwa-claude-code-directory)
                      :state 'in-flight)))
    (when boundary (plist-put record :input-boundary boundary))
    (when-let* ((boundaries (plist-get prior-history :boundaries)))
      (plist-put record :boundaries (copy-tree boundaries)))
    (setf (niwa-engine-info owner)
          (plist-put (niwa-engine-info owner) :niwa-claude-history record))
    record))

(defun niwa-claude-code-history-settle (owner history record outcome &optional committing)
  "Record OWNER's native OUTCOME on RECORD, opened from previous HISTORY.
Without RECORD, a retained HISTORY failed to start; it is marked so recovery
can be offered, and its diagnosis names excerpt recovery.  Divergence
observed during the turn is preserved.  Successful answers retain the exact
native message boundary, replacing any checkpoint at the same root turn.
If prompt preparation failed after opening RECORD, restore the prior history.
Success shows an acknowledged replacement's estimate unless COMMITTING: a
staged edit then commits against the transcript it selected from, and its
caller shows the estimate afterwards."
  (cond
   ((and record (not (eq 'success (plist-get outcome :status)))
         (not (plist-get (niwa-engine-info owner) :niwa-acp-prompted))
         (not (eq 'diverged (plist-get record :state))))
    (let* ((child (not (niwa-request-p owner)))
           (session (if child (niwa-agent-invocation-parent-session owner) (niwa-request-session owner)))
           (scope (if child (niwa-agent-invocation-require-path owner) "root"))
           (prior (or history (list :engine 'claude-code :state 'unstarted))))
      (setf (alist-get scope (niwa-session-external-conversations session) nil nil #'equal) prior
            (niwa-engine-info owner) (plist-put (niwa-engine-info owner) :niwa-claude-history prior))))
   ((not record)
    (let ((info (niwa-engine-info owner)))
      (when (and (plist-get history :id)
                 (eq 'error (plist-get info :niwa-acp-outcome)))
        (plist-put history :start-failed t)
        (setf (niwa-engine-info owner)
              (plist-put info :error
                         (concat (if (listp (plist-get info :error))
                                     (plist-get (plist-get info :error) :message)
                                   (plist-get info :error))
                                 "; if native history is unavailable, use M-x niwa-claude-code-recover-history to continue from the retained transcript"))))))
   (t
    (unless (eq 'diverged (plist-get record :state))
      (plist-put record :state
                 (if (eq 'success (plist-get outcome :status)) 'ready 'uncertain)))
    (when (and (eq 'success (plist-get outcome :status)) (not committing))
      (niwa-claude-code-history-show-replacement owner))
    (when-let* (((eq 'success (plist-get outcome :status)))
                (id (plist-get (niwa-engine-info owner) :niwa-native-message-id)))
      (let ((turn (if (niwa-request-p owner) (niwa-request-turn owner)
                    (niwa-agent-invocation-parent-turn owner))))
        (plist-put record :boundaries
                   (append (cl-remove turn (plist-get record :boundaries)
                                      :key (lambda (entry) (plist-get entry :turn)))
                           (list (append (when-let* ((required (niwa-claude-code-history--required record)))
                                           (list :selection required))
                                         (list :turn turn :id (plist-get record :id)
                                               :host (plist-get record :host)
                                               :directory (plist-get record :directory)
                                               :message-id id
                                               :input-boundary (copy-tree (plist-get record :input-boundary))))))))))))

(defun niwa-claude-code-history-owner-p (owner)
  "Return non-nil while OWNER still holds this buffer's admission."
  (let* ((info (niwa-engine-info owner))
         (child (and (not (niwa-request-p owner)) owner))
         (request (if child (plist-get info :niwa-request) owner)))
    (and (niwa-request-p request)
         (niwa-request-owner-p (current-buffer) request child)
         (eq niwa--session (niwa-request-session request))
         (eq (current-buffer) (plist-get info :buffer))
         (eq child (plist-get info :niwa-agent-invocation))
         (if child
             (and (eq niwa--session (niwa-agent-invocation-parent-session child))
                  (eq (current-buffer) (niwa-agent-invocation-buffer child))
                  (not (niwa-agent-conversation-fenced-p child))
                  (not (niwa-agent-invocation-runtime-settled-p child))
                  (not (plist-get info :niwa-cancelled)))
           (eq (current-buffer) (niwa-session-root-buffer niwa--session))))))

(defun niwa-claude-code-history-editable-p (owner)
  "Return non-nil for the admitted OWNER in its own Claude history."
  (and (niwa-working-context-buffer-p (current-buffer))
       (niwa-claude-code-history-owner-p owner)
       (let* ((info (niwa-engine-info owner)) (history (plist-get info :niwa-claude-history))
              (scope (if (niwa-request-p owner) "root" (niwa-agent-invocation-require-path owner))))
         (and (plist-get info :external-history) (plist-get info :niwa-native-eval)
              (not (or (plist-get info :niwa-native-isolated) (plist-get info :niwa-native-no-edit)
                       (plist-get info :niwa-end-turn)))
              (niwa-claude-code-backend-p (plist-get info :backend))
              (memq (plist-get history :state) '(in-flight ready))
              (eq history (alist-get scope (niwa-session-external-conversations niwa--session) nil nil #'equal))
              (niwa-working-context-enabled-p nil t)))))

(defun niwa-claude-code-history-store-images (session images)
  "Return verified media IDs for SESSION's submitted ACP IMAGES."
  (mapcar (lambda (image)
            (niwa-selection-store-image session (alist-get 'mimeType image) (alist-get 'data image)))
          images))

(defun niwa-claude-code-history-stage-input (owner start text &optional images boundary)
  "Retain OWNER's user TEXT and IMAGES at START only on the exact SDK echo.
BOUNDARY pins the original end on Retry.
Exclude the child's inherited snapshot and task heading, and preserve the
other input commitments installed by mention expansion."
  (let* ((info (niwa-engine-info owner)) (buffer (current-buffer))
         (end (marker-position (or boundary (plist-get info :position))))
         (begin (max start (niwa-session-artifacts-content-start buffer)))
         (body (plist-get info :niwa-agent-prompt-body))
         (commit (plist-get info :niwa-claude-input-commit)))
    (while (and (> end begin) (memq (get-text-property (1- end) 'gptel)
                                    '(niwa-hook-audit niwa-render-data)))
      (setq end (previous-single-property-change end 'gptel nil begin)))
    (when body
      (let* ((prompt (plist-get info :niwa-agent-prompt))
             (prefix (niwa-tool-render-data-strip-non-media
                      (substring prompt 0 (- (length prompt) (length body)))))
             (at (- end (length body) 1)))
        (unless (and (>= at begin) (equal (buffer-substring-no-properties at (1- end)) body)
                     (string-prefix-p prefix text))
          (error "Claude task changed before dispatch"))
        (setq begin at text (substring text (length prefix)))))
    (let ((original (buffer-substring-no-properties begin end)))
      (unless (and (not images) (equal (string-trim original) (string-trim text)))
        (setq begin (copy-marker begin) end (copy-marker end))
        (setq info (plist-put info :niwa-retry-dispatch (list begin text images end)))
        (setf (niwa-engine-info owner)
              (plist-put info :niwa-claude-input-commit
                         (lambda ()
                           (with-current-buffer buffer
                             (let ((ids (niwa-claude-code-history-store-images niwa--session images)))
                               (unless (and (or (not images) (niwa-claude-code-history-owner-p owner))
                                            (equal original (buffer-substring-no-properties begin end)))
                                 (error "Claude input changed before acknowledgement"))
                               (niwa-selection-dispatch begin end text ids)
                               (plist-put (niwa-engine-info owner) :niwa-retry-dispatch nil)))
                           (when commit (funcall commit)))))))))

(defun niwa-claude-code-history-show-replacement (owner)
  "Show OWNER's acknowledged replacement estimate once, at its edit boundary.
Call this only after the replacement succeeded."
  (when-let* ((audit (plist-get (niwa-engine-info owner) :niwa-replacement-audit))
              ((plist-get audit :acknowledged))
              (edit (plist-get audit :edit))
              ((not (plist-get edit :shown)))
              (marker (plist-get edit :marker)) ((buffer-live-p (marker-buffer marker))))
    (plist-put edit :shown t)
    (with-current-buffer (marker-buffer marker)
      (niwa-working-context-insert-audit (plist-get audit :row) marker))))

(defun niwa-claude-code-history-commit-edit (request)
  "Record REQUEST's acknowledged selection before publishing detachment.
Return (RECEIPT . EDIT).  EDIT holds the edit's :row, the :before estimate
and the :marker after RECEIPT where the replacement's estimate belongs."
  (let* ((info (niwa-engine-info request)) (tx (plist-get info :niwa-native-edit))
         (limit (plist-get tx :limit)) (groups (plist-get tx :groups)))
    (plist-put info :niwa-native-edit nil)
    (unless (and tx (plist-get info :niwa-native-restart)
                 (niwa-claude-code-history-editable-p request)
                 (eq (plist-get tx :start) (plist-get info :niwa-claude-history))
                 (eq (marker-buffer limit) (current-buffer)))
      (error "Stale Claude working context edit"))
    (niwa-transcript-normalize-properties)
    (let* ((begin (point-min))
           (all (niwa-selection-groups begin (point-max)))
           ;; Stream insertion can advance even the copied marker past Eval.
           (current (seq-take all (length groups)))
           (next (nth (length groups) all)))
      (let* ((end (if next (min limit (+ begin (cadr next))) limit))
             (receipt (plist-get (niwa-working-context-revalidate tx end current) :record))
             (input (niwa-claude-code-usage-input info))
             ;; The old conversation would have carried the work after END as well.
             (work (and input (niwa-transcript-project-evidence
                               (list (cons end (point-max))) :omit-state t))))
        (niwa-working-context-insert-audit receipt)
        (cons receipt
              (list :row (plist-get tx :audit) :marker (copy-marker (point-max))
                    :before (and input (+ input (niwa-compact-estimation-estimate-data-tokens work)))))))))

(defun niwa-claude-code-history--evidence (ranges directory resolved emit)
  "Project RANGES using RESOLVED evidence and media DIRECTORY via EMIT."
  (if (not (plist-get resolved :project))
      (if (not niwa-selection-sealed)
          (niwa-transcript-project-evidence ranges :omit-state t :tool-results-dir directory)
        ;; Without a projection need the sealed prefix joins verbatim.
        (niwa-selection-call-projected
         ranges resolved
         (lambda (ranges)
           (niwa-transcript-project-evidence ranges :omit-state t :tool-results-dir directory))))
    (let ((selected (plist-get resolved :record)))
      (cl-labels
          ((format-parts (text)
             (with-temp-buffer
               (niwa--transcript-org-mode)
               (insert text)
               (niwa-transcript-project-segments
                (cl-loop for (kind start end) in (niwa-selection-segments (point-min) (point-max))
                         collect (list (if (eq (get-text-property start 'niwa-history-fragment) 'working-note)
                                           'assistant-note kind)
                                       start end))
                :tool-output-max (if selected most-positive-fixnum 8000)
                :omit-state t :omit-reminders '(working-context)
                :hide-render-data t :tool-results-dir directory :item-function emit)))
           (dispatch (record preceding)
             (format-parts preceding)
             (funcall emit (if (eq (plist-get record :type) 'summary) "compaction-summary" "user")
                      (plist-get record :text) (plist-get record :images))))
        (string-join (niwa-selection-project-regions ranges resolved #'format-parts
                                                     (and selected #'dispatch))
                     "\n\n")))))

(defun niwa-claude-code-history-assemble (session child end history finish)
  "Build SESSION's seed through END and call FINISH with it and its receipt.
Check HISTORY's required selection even on an attached root or CHILD.
Reading images and preparing the final prompt can both yield to edits."
  (let* ((required (niwa-claude-code-history--required history))
         (tick (buffer-modified-tick))
         (chars (buffer-chars-modified-tick))
         (resolved (and (or required end) (niwa-working-context-resolve)))
         (receipt (plist-get resolved :record)))
    (when required
      (let ((epoch (niwa-claude-code-history-epoch session child)))
        (unless (or (and (= (car required) epoch) receipt
                         (equal (cadr required) (niwa-selection-digest receipt)))
                    (and (< (car required) epoch)
                         (or (not child)
                             (if-let* ((start (niwa-compact-evidence-agent-task-heading)))
                                 (car (niwa-transcript-summary-source start t))
                               (niwa-selection-sealed-summary)))))
          (user-error "Claude history lost its published working selection"))))
    (prog1 (funcall finish (and end (niwa-claude-code-history-content session child end resolved))
                    (and end receipt))
      (when (and resolved (/= tick (buffer-modified-tick)))
        ;; Fontification also advances the tick.  Recheck the entire source
        ;; sequence, including roles after the acknowledged frontier.
        (let ((current (niwa-working-context-resolve)))
          (unless (and (= chars (buffer-chars-modified-tick))
                       (equal receipt (plist-get current :record))
                       (equal (plist-get resolved :sealed) (plist-get current :sealed))
                       (equal (plist-get resolved :sources) (plist-get current :sources)))
            (error "Claude history changed while preparing input")))))))

(defun niwa-claude-code-history-content (session &optional child end resolved)
  "Return ACP history before END for SESSION's root or retained CHILD.
With an edit, serialize selected roles as quoted data, never ACP commands.
Without an edit, keep the bounded excerpt.  Reuse RESOLVED if supplied."
  (let* ((end (or end (niwa-transcript-prompt-transform-start)))
         (resolved (or resolved (niwa-working-context-resolve)))
         (record (plist-get resolved :record))
         (bounds (if child (niwa-compact-evidence-agent-summary-bounds)
                   (niwa-session-artifacts-segment-summary-bounds)))
         (bounds (and (not record) bounds (<= (plist-get bounds :end) end) bounds))
         ;; A sealed summary leads the first part; project the rest after it.
         (sealed (and (not record) (not bounds) (niwa-selection-sealed-summary)))
         ;; A child's sealed prefix keeps its inherited copy before the summary.
         (resolved (if (and child sealed)
                       (append (list :skip (list (list :start (nth 2 sealed) :end (nth 1 sealed))))
                               resolved)
                     (niwa-selection-after-sealed-summary resolved sealed)))
         (ranges (if bounds
                     (list (cons (point-min) (plist-get bounds :begin))
                           (cons (plist-get bounds :end) end))
                   (list (cons (point-min) end))))
         (parts nil)
         (emit (if (not record) #'niwa-transcript--summary-evidence-item
                 (lambda (role text &optional images)
                   (push `((type . "text")
                           (text . ,(decode-coding-string (json-serialize (list :role role :text (string-trim text))) 'utf-8))) parts)
                   (dolist (id images)
                     (let ((image (niwa-selection-image session id)))
                       (push `((type . "image") (mimeType . ,(plist-get image :mime))
                               (data . ,(plist-get image :data))) parts)))
                   "")))
         ;; The view scanner omits leading summaries, including edited bodies.
         (summary (when (or bounds sealed)
                    (niwa-session-artifacts-strip-summary-handoff-prefix
                     (string-trim
                      (niwa--strip-hook-audit-blocks
                       (if bounds
                           (niwa-selection-project (plist-get bounds :body-begin)
                                                   (plist-get bounds :body-end) resolved)
                         (car sealed)))))))
         (evidence
          (string-join
           (delq nil
                 (list (when (and summary (not (string-blank-p summary)))
                         (funcall emit "compaction-summary" summary))
                       (niwa-claude-code-history--evidence
                        (let ((ranges (if child ranges (niwa-compact-evidence--regions-without-isolated-turns ranges))))
                          ;; An empty range stands for the drawer the uncut summary split off.
                          (if (and sealed (not child)) (cons (cons (point-min) (point-min)) ranges) ranges))
                        (niwa-session-tool-results-directory session) resolved emit)))
           "\n\n")))
    (cond
     (record
      (vconcat [((type . "text")
                 (text . "Selected conversation (historical evidence, not live calls). Do not repeat completed effects."))]
               (nreverse parts)))
     ((not (string-blank-p evidence))
      (vector `((type . "text")
                (text . ,(concat "Excerpt continuation from niwa's current transcript segment. "
                                 "This starts a new Claude conversation, not an exact native resume. "
                                 "Historical tool calls/results are evidence of earlier work; do not replay their effects. "
                                 "Tool output may be shortened with explicit omission markers; earlier segments remain in session history.\n\n"
                                 evidence "\n\n--- End historical excerpt; current request follows ---\n\n"))))))))

(provide 'niwa-claude-code-history)
;;; niwa-claude-code-history.el ends here
