;;; niwa-claude-code-history.el --- Native history and recovery -*- lexical-binding: t -*-

;;; Commentary:
;; A native conversation's identity is durable before its prompt is sent; a
;; turn interrupted after that point is uncertain, never replayed.  Edited or
;; foreign history cannot resume.  Missing history can continue through
;; explicit, labelled transcript evidence.

;;; Code:

(require 'niwa-claude-code-backend)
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

(defun niwa-claude-code-history-detached (history turn)
  "Return a transcript continuation replacing HISTORY at TURN."
  (let ((boundaries (unless (eq 'diverged (plist-get history :state))
                      (cl-remove turn (copy-tree (plist-get history :boundaries))
                                 :key (lambda (entry) (plist-get entry :turn))))))
    (list :engine 'claude-code :state 'unstarted
          :boundaries (append boundaries (list (list :turn turn :detached t))))))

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

(defun niwa-claude-code-history-settle (owner history record outcome)
  "Record OWNER's native OUTCOME on RECORD, opened from previous HISTORY.
Without RECORD, a retained HISTORY failed to start; it is marked so recovery
can be offered, and its diagnosis names excerpt recovery.  Divergence
observed during the turn is preserved.  Successful answers retain the exact
native message boundary, replacing any checkpoint at the same root turn.
If prompt preparation failed after opening RECORD, restore the prior history."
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
    (when-let* (((eq 'success (plist-get outcome :status)))
                (id (plist-get (niwa-engine-info owner) :niwa-native-message-id)))
      (let ((turn (if (niwa-request-p owner) (niwa-request-turn owner)
                    (niwa-agent-invocation-parent-turn owner))))
        (plist-put record :boundaries
                   (append (cl-remove turn (plist-get record :boundaries)
                                      :key (lambda (entry) (plist-get entry :turn)))
                           (list (list :turn turn :id (plist-get record :id)
                                       :host (plist-get record :host)
                                       :directory (plist-get record :directory)
                                       :message-id id
                                       :input-boundary (copy-tree (plist-get record :input-boundary)))))))))))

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

(defun niwa-claude-code-history-stage-input (owner start text)
  "Retain OWNER's transformed user TEXT at START only on the exact SDK echo.
Exclude the child's inherited snapshot and task heading, and preserve the
other input commitments installed by mention expansion."
  (let* ((info (niwa-engine-info owner)) (buffer (current-buffer))
         (end (marker-position (plist-get info :position)))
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
      (unless (equal (string-trim original) (string-trim text))
        (setq begin (copy-marker begin) end (copy-marker end))
        (setf (niwa-engine-info owner)
              (plist-put info :niwa-claude-input-commit
                         (lambda ()
                           (with-current-buffer buffer
                             (unless (equal original (buffer-substring-no-properties begin end))
                               (error "Claude input changed before acknowledgement"))
                             (niwa-selection-dispatch begin end text))
                           (when commit (funcall commit)))))))))

(defun niwa-claude-code-history-commit-edit (request)
  "Record REQUEST's acknowledged selection before publishing detachment."
  (let* ((info (niwa-engine-info request)) (tx (plist-get info :niwa-native-edit))
         (limit (plist-get tx :limit)) (groups (plist-get tx :groups)))
    (plist-put info :niwa-native-edit nil)
    (unless (and groups (plist-get info :niwa-native-restart)
                 (niwa-claude-code-history-editable-p request)
                 (eq (plist-get tx :start) (plist-get info :niwa-claude-history))
                 (eq (marker-buffer limit) (current-buffer)))
      (error "Stale Claude working context edit"))
    (niwa-transcript-normalize-properties)
    (let* ((begin (niwa-working-context--begin))
           (all (niwa-selection-groups begin (point-max)))
           ;; Stream insertion can advance even the copied marker past Eval.
           (current (seq-take all (length groups)))
           (next (nth (length groups) all)))
      (let ((receipt (niwa-working-context-revalidate
                      tx (if next (min limit (+ begin (cadr next))) limit) current)))
        (save-excursion
          (goto-char (point-max))
          (insert (niwa--format-hook-audit-record receipt)
                  (niwa--format-hook-audit-record (plist-get tx :audit))))))
    t))

(defun niwa-claude-code-history--evidence (ranges directory &optional resolved)
  "Project selected native exchanges in RANGES using tool results in DIRECTORY.
Reuse RESOLVED evidence when supplied."
  (let ((resolved (or resolved (niwa-working-context-resolve))))
    (if (not (plist-get resolved :project))
        (niwa-transcript-project-evidence ranges :omit-state t :tool-results-dir directory)
      (mapconcat
       (lambda (range)
         (let ((text (niwa-selection-project (car range) (cdr range) resolved)))
           (with-temp-buffer
             (niwa--transcript-org-mode)
             (insert text)
             (niwa-transcript-project-segments
              (cl-loop for (kind start end) in (niwa-selection-segments (point-min) (point-max))
                       collect (list (if (eq (get-text-property start 'niwa-history-fragment) 'working-note)
                                         'assistant-note kind)
                                     start end))
              :tool-output-max (if (plist-get resolved :record) most-positive-fixnum 8000)
              :omit-state t :omit-reminders '(working-context)
              :hide-render-data t :tool-results-dir directory))))
       ranges "\n\n"))))

(defun niwa-claude-code-history-excerpt (session &optional child end start)
  "Return labelled evidence before the current prompt for SESSION.
CHILD selects its private transcript; root evidence excludes isolated turns.
START limits evidence to work after an independently preserved user prompt.
END is the current prompt's known start.  Without it, the prompt begins after
the last response, so an unanswered earlier prompt would merge into it.
Include the compaction summary once when the selection retains it.
Historical calls are evidence, never executable work or a native resume."
  (let* ((resolved (niwa-working-context-resolve))
         (end (or end (niwa-transcript-prompt-transform-start)))
         (bounds (if child (niwa-compact-evidence-agent-summary-bounds)
                   (niwa-session-artifacts-segment-summary-bounds)))
         (bounds (and (not start) bounds (<= (plist-get bounds :end) end) bounds))
         (ranges (if bounds
                     (list (cons (point-min) (plist-get bounds :begin))
                           (cons (plist-get bounds :end) end))
                   (list (cons (or start (point-min)) end))))
         ;; Views omit the leading root summary from ordinary segmentation.
         ;; Project its body separately, including edits that inherit the
         ;; closing wrapper's sticky ignore property.
         (summary (when bounds
                    (niwa-session-artifacts-strip-summary-handoff-prefix
                     (string-trim
                      (niwa--strip-hook-audit-blocks
                       (niwa-selection-project
                        (plist-get bounds :body-begin)
                        (plist-get bounds :body-end) resolved))))))
         (evidence
          (string-join
           (delq nil
                 (list (when (and summary (not (string-blank-p summary)))
                         (niwa-transcript--summary-evidence-item "compaction-summary" summary))
                       (niwa-claude-code-history--evidence
                        (if child ranges (niwa-compact-evidence--regions-without-isolated-turns ranges))
                        (niwa-session-tool-results-directory session) resolved)))
           "\n\n")))
    (unless (string-blank-p evidence)
      (concat "Excerpt continuation from niwa's current transcript segment. "
              "This starts a new Claude conversation, not an exact native resume. "
              "Historical tool calls/results are evidence of earlier work; do not replay their effects. "
              "Tool output may be shortened with explicit omission markers; earlier segments remain in session history.\n\n"
              evidence (if start "\n\n--- End of work on this request ---\n\n"
                         "\n\n--- End historical excerpt; current request follows ---\n\n")))))

(provide 'niwa-claude-code-history)
;;; niwa-claude-code-history.el ends here
