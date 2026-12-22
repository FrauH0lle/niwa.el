;;; niwa-session-seal-test-support.el --- Shared sealed-transcript test helpers -*- lexical-binding: t -*-

;;; Commentary:

;; Receipt and request helpers shared by the seal tests, which compare a
;; sealed transcript's request bytes and receipts with its uncut control.

;;; Code:

(require 'gptel)
(require 'gptel-openai)
(require 'gptel-org)
(require 'niwa-history)
(require 'niwa-selection)
(require 'niwa-session-seal)
(require 'niwa-shared-conversation)
(require 'niwa-working-context)

(defun test-niwa-seal-request--wire ()
  "Return the serialized gptel request for the whole current transcript.
As a room request it leaves out shared-item turns."
  (save-excursion
    (goto-char (point-max))
    (niwa-session-set-root-buffer niwa--session (current-buffer))
    (let ((backend gptel-backend) (source (current-buffer))
          (prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer (point-max))))
      (unwind-protect
          (with-current-buffer prompt
            (niwa-shared-conversation-transform (gptel-make-fsm :info (list :buffer source)))
            (goto-char (point-max))
            (encode-coding-string
             (gptel--json-encode
              (list :messages (vconcat (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))))
             'utf-8))
        (kill-buffer prompt)))))

(defun test-niwa-seal-request--select (items)
  "Append a working-context receipt selecting ITEMS of the current sources."
  (let ((resolved (niwa-selection-resolve (point-min) (point-max) (niwa-working-context-record) nil t)))
    (niwa-working-context-insert-audit
     (plist-get (niwa-selection-edit resolved items (point-max)) :record))))

;; shortcut: compares what an index persists, not caches; extend if a cache must survive restore.
(defun test-niwa-session-seal--persisted (frame)
  "Return FRAME's persisted fields, its parts as their index plists."
  (append (niwa-session-seal--plist 'niwa-sealed-frame (cons 'base niwa-session-seal--facts) frame)
          (list :count (niwa-sealed-frame-count frame)
                :parts (mapcar (lambda (part)
                                 (niwa-session-seal--plist 'niwa-sealed-part niwa-session-seal--part-slots part))
                               (niwa-sealed-frame-parts frame)))))

(provide 'niwa-session-seal-test-support)
;;; niwa-session-seal-test-support.el ends here
