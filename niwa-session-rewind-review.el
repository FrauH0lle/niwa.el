;;; niwa-session-rewind-review.el --- Review file reversals without writing -*- lexical-binding: t -*-

;;; Commentary:
;; Build exact, operation-proven reversals and offer them in ordinary Ediff.
;; Even opening the comparison doesn't change the visiting buffer's text.

;;; Code:

(require 'button)
(require 'cl-lib)
(require 'niwa-change)
(require 'niwa-session-artifacts)
(require 'subr-x)

;; `ediff'
(declare-function ediff-buffers "ediff" (buffer-A buffer-B &optional startup-hooks job-name))

(defvar-keymap niwa-session-rewind-review-mode-map
  :doc "Keymap for prepared file reviews."
  :parent special-mode-map
  "RET" #'push-button
  "TAB" #'forward-button
  "<backtab>" #'backward-button
  "q" #'quit-window)

(define-derived-mode niwa-session-rewind-review-mode special-mode "Rewind Review"
  "Inspect prepared file reversals without writing checkout files.")

(defun niwa-session-rewind-review--snapshot (path)
  "Read the current state of an eligible PATH without visiting it."
  (unless (and (file-name-absolute-p path) (not (file-remote-p path))
               (equal path (file-truename path))
               (file-regular-p path)
               (= 1 (file-attribute-link-number (file-attributes path))))
    (user-error "Not an existing, unlinked local regular file"))
  (when-let* ((buffer (find-buffer-visiting path))
              ((buffer-modified-p (or (buffer-base-buffer buffer) buffer))))
    (user-error "Visiting buffer has unsaved edits"))
  (niwa-change-snapshot path))

(defun niwa-session-rewind-review--text (state)
  "Return the losslessly decoded text of STATE or refuse it."
  (let* ((bytes (plist-get state :bytes))
         (decoded (niwa-change-text state)))
    (unless (and (not (string-match-p "\0" bytes))
                 (equal bytes (encode-coding-string (car decoded) (cdr decoded))))
      (user-error "Not losslessly decodable text"))
    (car decoded)))

(defun niwa-session-rewind-review--path (session path history)
  "Prepare PATH from SESSION's newest-first HISTORY, or describe the hold."
  (condition-case err
      (let* ((original (niwa-session-rewind-review--snapshot path))
             (state original) reason turns previous)
        ;; A mixed or legacy history must not present a seemingly clean undo.
        (pcase-dolist (`(,turn . ,entry) history)
          (when (eq turn previous)
            (user-error "Turn %d has ambiguous duplicate records" turn))
          (setq previous turn)
          (unless (and (not (or (plist-get entry :gap) (plist-get entry :operation-gap)))
                       (integerp (plist-get entry :operation-mode))
                       (stringp (plist-get entry :pre-backup-name))
                       (stringp (plist-get entry :backup-name)))
            (user-error "Turn %d: %s" turn (or (plist-get entry :gap)
                                              (plist-get entry :operation-gap)
                                              "No operation-time proof"))))
        (catch 'held
          (pcase-dolist (`(,turn . ,entry) history)
            (let ((after (niwa-session-artifacts-read-backup session (plist-get entry :backup-name))))
              (unless (and (equal (plist-get state :bytes) after)
                           (equal (plist-get state :mode) (plist-get entry :operation-mode)))
                (setq reason (format "Turn %d and older held: postimage does not match" turn))
                (throw 'held nil))
              ;; Even if current bytes equal this operation's preimage, stop
              ;; at the mismatch above; a human may have saved that version.
              (setq state (plist-put (copy-sequence state) :bytes
                                     (niwa-session-artifacts-read-backup
                                      session (plist-get entry :pre-backup-name))))
              (push turn turns))))
        (if (niwa-change-same-p original state)
            (list :path path :reason (or reason "No net text change"))
          (let ((before-text (niwa-session-rewind-review--text original))
                (after-text (niwa-session-rewind-review--text state)))
            (when (equal before-text after-text)
              (user-error "The recorded change is not a text difference"))
            (list :path path :before original :after state :turns (nreverse turns)
                  :before-text before-text :after-text after-text :reason reason))))
    (error (list :path path :reason (error-message-string err)))))

(defun niwa-session-rewind-review-plan (session first-discarded)
  "Return review rows for SESSION turns starting at FIRST-DISCARDED."
  (let ((paths (make-hash-table :test #'equal)) rows)
    (dolist (turn (sort (copy-sequence (niwa-session-file-snapshots session))
                       (lambda (a b) (< (car a) (car b)))))
      (when (>= (car turn) first-discarded)
        (pcase-dolist (`(,path . ,entry) (cdr turn))
          (push (cons (car turn) entry) (gethash path paths)))))
    (maphash (lambda (path history)
               (push (niwa-session-rewind-review--path session path history) rows))
             paths)
    (sort rows (lambda (a b) (string< (plist-get a :path) (plist-get b :path))))))

(defun niwa-session-rewind-review--compare (button)
  "Compare BUTTON's prepared text against the unchanged source in Ediff."
  (let* ((entry (button-get button 'niwa-rewind-entry))
         (path (plist-get entry :path)))
    (unless (niwa-change-same-p (plist-get entry :before)
                               (niwa-session-rewind-review--snapshot path))
      (user-error "Source changed since Rewind; this reversal is no longer current"))
    (let ((source (or (find-buffer-visiting path) (find-file-noselect path))))
      (unless (with-current-buffer source
                (and (not (buffer-modified-p)) (verify-visited-file-modtime)
                     (equal (save-restriction
                              (widen) (buffer-substring-no-properties (point-min) (point-max)))
                            (plist-get entry :before-text))))
        (user-error "Visiting buffer no longer matches the reviewed source"))
      (let ((proposal (generate-new-buffer (format "*Rewind proposal: %s*" (file-name-nondirectory path))))
            started)
        (unwind-protect
            (progn
              (with-current-buffer proposal
                (insert (plist-get entry :after-text))
                (setq buffer-read-only t)
                (set-buffer-modified-p nil))
              (ediff-buffers source proposal
                             (list (lambda ()
                                     (add-hook 'ediff-quit-hook
                                               (lambda () (kill-buffer proposal)) nil t))))
              (setq started t))
          (unless started (kill-buffer proposal)))))))

(defun niwa-session-rewind-review-create (session impact)
  "Create a non-visiting review for the committed SESSION Rewind IMPACT."
  (with-current-buffer (generate-new-buffer (format "*Rewind review: %s*" (niwa-session-name session)))
    (insert (format "Conversation rewound: kept %d turn(s), discarded %d.\n"
                    (plist-get impact :surviving-turns) (plist-get impact :discarded-turns))
            "No checkout files, visiting buffers or Git index entries changed.\n\n"
            "RET on a prepared file opens Ediff (A: working buffer, B: proposal).\n"
            "Use b in Ediff to copy selected changes to A; save A yourself if wanted.\n\n")
    (when-let* ((cleared (plist-get impact :cleared-state)))
      (insert "Cleared live state: " (string-join cleared ", ") "\n"))
    (when-let* ((count (plist-get impact :detached-children)) ((> count 0)))
      (insert (format "Child forks detached: %d\n" count)))
    (when (plist-get impact :discarded-prompts)
      (insert "Discarded session events:\n"))
    (dolist (prompt (plist-get impact :discarded-prompts))
      (insert (format "Discarded S%d T%d: %s\n" (plist-get prompt :segment)
                      (plist-get prompt :turn) (or (plist-get prompt :preview) "(no preview)"))))
    (dolist (entry (plist-get impact :file-plan))
      (let ((path (plist-get entry :path)) (reason (plist-get entry :reason)))
        (if (plist-get entry :after)
            (progn
              (insert "Prepared (not applied): ")
              (insert-text-button path 'action #'niwa-session-rewind-review--compare
                                  'niwa-rewind-entry entry 'follow-link t)
              (insert (format " — turns %s" (mapconcat #'number-to-string (plist-get entry :turns) ", ")))
              (when reason (insert "; " reason))
              (insert "\n"))
          (insert (format "Not prepared: %s — %s\n" path reason)))))
    (dolist (gap (plist-get impact :checkpoint-gaps))
      (insert (format "Coverage gap: %s — %s\n" (plist-get gap :path) (plist-get gap :reason))))
    (unless (or (plist-get impact :file-plan) (plist-get impact :checkpoint-gaps))
      (insert "No recorded file changes to review.\n"))
    (goto-char (point-min))
    (niwa-session-rewind-review-mode)
    (set-buffer-modified-p nil)
    (current-buffer)))

(provide 'niwa-session-rewind-review)
;;; niwa-session-rewind-review.el ends here
