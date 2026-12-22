;;; niwa-acp-compaction.el --- Retained native summaries -*- lexical-binding: t -*-

;;; Commentary:
;; ACP compaction describes the external model's effective history.  Archive
;; the replaced transcript through ordinary segment publication, preserving
;; output received since compaction began as a recent tail.  Publication
;; retires native context acknowledgements without starting another request.

;;; Code:

(require 'niwa-engine)
(require 'niwa-claude-code-usage)
(require 'niwa-compact-evidence)
(require 'niwa-compact-target)
(require 'niwa-execution-transcript)
(require 'niwa-session-artifacts)

;; `niwa-agents'
(declare-function niwa-agent-invocation-parent-session "niwa-agents" (invocation))

;; `niwa-claude-code-context'
(autoload 'niwa-claude-code-context-compacted "niwa-claude-code-context")

;; `niwa-reminders'
(declare-function niwa-reminders-make-pending-events "niwa-reminders" ())
(declare-function niwa-session-ensure-reminder "niwa-reminders" (session reminder))
(autoload 'niwa-reminders-make-pending-events "niwa-reminders")
(autoload 'niwa-session-ensure-reminder "niwa-reminders")

;; `niwa-view-redraw'
(declare-function niwa-view--full-rerender "niwa-view-redraw")

(defvar-local niwa-acp-compaction--rotations nil
  "Applied (SESSION-ID . COMPACTION-ID) pairs in this live transcript.
These identify repeated lifecycle events, not summaries reissued under new IDs.")

(defun niwa-acp-compaction--applied (owner state key)
  "Retire OWNER's STATE and KEY once the transcript replacement must not repeat."
  (push key niwa-acp-compaction--rotations)
  (plist-put state :terminal "completed")
  (plist-put state :chunks nil)
  (set-marker (plist-get state :start) nil)
  ;; Settlement reads these markers even if publication or cleanup fails.
  (set-marker (plist-get (niwa-engine-info owner) :position) (point-max) (current-buffer))
  (setf (niwa-engine-info owner)
        (plist-put (niwa-engine-info owner) :niwa-native-no-edit t))
  (niwa-claude-code-usage-meter-compacted owner)
  (niwa-claude-code-context-compacted owner (cdr key))
  (dolist (field '(:tracking-marker :reasoning-marker :tool-marker :reasoning-block))
    (setf (niwa-engine-info owner)
          (plist-put (niwa-engine-info owner) field nil))))

(defun niwa-acp-compaction--apply (owner state summary key)
  "Replace OWNER's history with SUMMARY from STATE, recording applied KEY."
  (let* ((info (niwa-engine-info owner))
         (root-p (niwa-request-p owner))
         (session (if root-p (niwa-request-session owner)
                    (niwa-agent-invocation-parent-session owner)))
         (start (plist-get state :start))
         (tail (let* ((text (buffer-substring start (point-max)))
                      ;; State restored after this compaction's reset stays.
                      (reset (car (last (niwa-transcript-audit-spans text 'native-state-reset))))
                      (cut (if reset (niwa-transcript--audit-block-start text (plist-get reset :start))
                             (length text))))
                 (concat (niwa-transcript-without-state (substring text 0 cut)) (substring text cut))))
         (plan (niwa-execution-transcript-prepare-archive
                (current-buffer)
                (delete-dups
                 (append (niwa-transcript-audit-facts 'archived t)
                         (niwa-compact-evidence-archived-tool-use-ids (point-min) start))))))
    (setq summary
          (concat (format "%s's retained compaction summary follows. It may refer to context delivered through hooks.\n\n"
                          (if-let* ((backend (plist-get info :backend)))
                              (gptel-backend-name backend) "External agent"))
                  summary))
    (if root-p
        (let ((bounds (mapcar (lambda (marker) (cons marker (marker-position marker)))
                              (delq nil (list start (plist-get info :position)
                                              (plist-get info :tracking-marker))))))
          (unless (niwa-session-artifacts-rotate-segment
                   session (current-buffer) summary :tail-text tail
                   :archive-text (niwa-execution-transcript-archive-text plan)
                   :after-rewrite
                   (lambda (retained)
                     (if (not retained)
                         ;; Erasure also collapsed the post-response bounds.
                         (pcase-dolist (`(,marker . ,position) bounds)
                           (set-marker marker position))
                       (niwa-acp-compaction--applied owner state key))))
            (error "Native compaction did not publish a successor segment"))
          (niwa-execution-transcript-commit-archive (current-buffer) plan)
          ;; As after local compaction: the summary replaced file contents.
          (when-let* ((reminder (niwa-compact-target-file-reference-reminder-body
                                 session 0 t)))
            (niwa-session-enqueue-pending-reminder session reminder)
            (niwa-session-ensure-reminder session (niwa-reminders-make-pending-events))))
      (let ((target (or (niwa-compact-target-agent-target owner)
                        (error "The child transcript is not ready for compaction"))))
        (setq target (plist-put target :execution-archive-plan plan))
        (setq target (plist-put target :native-history-record
                                (plist-get info :niwa-claude-history)))
        (setq target (plist-put target :after-rewrite
                                (lambda () (niwa-acp-compaction--applied owner state key))))
        (niwa-compact-target-call target :apply summary tail nil nil t 0)
        (niwa-compact-target-call target :complete t)))))

(defun niwa-acp-compaction--finish (owner state summary key)
  "Apply SUMMARY and redraw OWNER's retained replacement for STATE and KEY."
  (let (failure)
    (condition-case err
        (niwa-acp-compaction--apply owner state summary key)
      ((error quit) (setq failure err)))
    ;; A secondary display error must not mask a publication failure or quit.
    (unwind-protect
        (when (and (plist-get state :terminal) (buffer-live-p niwa--view-buffer))
          (with-current-buffer niwa--view-buffer (niwa-view--full-rerender)))
      (when failure (signal (car failure) (cdr failure))))))

(defun niwa-acp-compaction-observe (owner session-id update &optional flush)
  "Apply native SESSION-ID's compaction UPDATE in admitted OWNER's buffer.
Ignore terminal enrichment and already applied IDs across prompt resumes.
Call FLUSH with OWNER only for a live lifecycle update, before taking markers.
A terminal summary supersedes streamed chunks when both arrive."
  (let* ((info (niwa-engine-info owner))
         (id (alist-get 'compactionId update))
         (key (cons session-id id))
         (kind (alist-get 'sessionUpdate update))
         (status (alist-get 'status update))
         (states (plist-get info :niwa-acp-compactions))
         (state (alist-get id states nil nil #'equal)))
    (when (plist-get info :niwa-native-isolated)
      (error "Isolated compaction cannot replace root history"))
    (unless (and (stringp id) (not (string-empty-p id)))
      (error "ACP compaction has no identity"))
    (unless (or (plist-get state :terminal) (member key niwa-acp-compaction--rotations))
      (cond
       ((equal kind "compaction_summary_chunk")
        (when state
          (let ((content (alist-get 'content update)))
            (unless (and (equal "text" (alist-get 'type content))
                         (stringp (alist-get 'text content)))
              (error "ACP compaction summary is not text"))
            (plist-put state :chunks (cons (alist-get 'text content) (plist-get state :chunks))))))
       ((equal kind "compaction_update")
        (when flush (funcall flush owner))
        (unless state
          (when (cl-some (lambda (entry) (not (plist-get (cdr entry) :terminal))) states)
            (error "ACP reported overlapping compactions"))
          (setq state (list :start (copy-marker (or (plist-get info :tracking-marker)
                                                  (point-max)) nil)
                            :chunks nil :terminal nil))
          (push (cons id state) states)
          (setf (niwa-engine-info owner)
                (plist-put info :niwa-acp-compactions states)))
        (pcase status
          ("in_progress" nil)
          ((or "cancelled" "failed")
           (plist-put state :terminal status)
           (set-marker (plist-get state :start) nil))
          ("completed"
           (let ((summary
                  (if-let* ((parts (alist-get 'summary update)))
                      (mapconcat
                       (lambda (part)
                         (unless (and (equal "text" (alist-get 'type part))
                                      (stringp (alist-get 'text part)))
                           (error "ACP compaction summary is not text"))
                         (alist-get 'text part)) parts "\n")
                    (apply #'concat (reverse (plist-get state :chunks))))))
             (when (string-empty-p (string-trim summary))
               (error "Agent completed compaction without a retained summary"))
             (niwa-acp-compaction--finish owner state summary key)))
          (_ (error "Unknown ACP compaction status: %s" status))))))))

(provide 'niwa-acp-compaction)
;;; niwa-acp-compaction.el ends here
