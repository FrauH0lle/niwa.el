;;; niwa-session-seal-test-support.el --- Shared sealed-transcript test helpers -*- lexical-binding: t -*-

;;; Commentary:

;; Receipt and request helpers shared by the seal tests, which compare a
;; sealed transcript's request bytes and receipts with its uncut control.

;;; Code:

(require 'gptel)
(require 'gptel-openai)
(require 'gptel-org)
(require 'niwa-agent-control)
(require 'niwa-agent-runtime)
(require 'niwa-chat)
(require 'niwa-claude-code-history)
(require 'niwa-history)
(require 'niwa-selection)
(require 'niwa-session-seal)
(require 'niwa-shared-conversation)
(require 'niwa-working-context)

(defun test-niwa-session-seal--forget ()
  "Drop everything decoded from the current transcript's sealed parts.
The next reader starts cold, as after a reopen or a full cache."
  (setq niwa-session-seal--cache nil)
  (when niwa-selection-sealed
    (setf (niwa-sealed-frame-verified niwa-selection-sealed) nil
          (niwa-sealed-frame-prefix niwa-selection-sealed) nil))
  (dolist (part (niwa-selection-sealed-parts))
    (setf (niwa-sealed-part-proofs part) nil)))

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

(defun test-niwa-session-seal-child--open (session parent path turn child)
  "Return SESSION's child at agent PATH below PARENT, spawned in TURN.
CHILD becomes its empty, configured conversation buffer."
  (let ((inv (niwa-agent-invocation--create
              :agent (niwa-agent--create :name "default")
              :agent-id (concat "default--" (file-name-nondirectory path)) :path path
              :parent-session session :parent-data-buffer parent
              :buffer child :parent-turn turn)))
    (setf (niwa-agent-invocation-frozen-configuration inv)
          (with-current-buffer parent
            (niwa-agent-exec-freeze-configuration
             "default" inv (list :backend gptel-backend :model gptel-model))))
    (with-current-buffer child
      (org-mode)
      (setq-local niwa--session session niwa--agent-invocation inv)
      (niwa-agent-conversation-configure inv child)
      (niwa-agent-runtime--setup-transcript inv child))
    inv))

(defun test-niwa-session-seal-child--kill (inv child)
  "Stop INV's saves and kill its conversation buffer CHILD unsaved."
  (when inv (niwa-agent-conversation--cancel-save inv))
  ;; A view or a Rewind over the child can kill it first.
  (when (buffer-live-p child)
    (with-current-buffer child
      (setq-local kill-buffer-hook nil)
      (set-buffer-modified-p nil))
    (kill-buffer child)))

(defun test-niwa-session-seal-child--request (inv)
  "Return INV's gptel request bytes, Claude Code seed and owned resolution."
  (save-excursion
    (goto-char (point-max))
    (let ((backend gptel-backend) (source (current-buffer))
          (prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer (point-max)))
          (resolved (niwa-working-context-resolve)))
      (list
       (unwind-protect
           (with-current-buffer prompt
             (niwa-shared-conversation-transform (gptel-make-fsm :info (list :buffer source)))
             (encode-coding-string
              (gptel--json-encode
               (list :messages (vconcat (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))))
              'utf-8))
         (kill-buffer prompt))
       (prin1-to-string (niwa-claude-code-history-content niwa--session inv (point-max)))
       (mapcar (lambda (source) (niwa-session-seal--proof source)) (plist-get resolved :sources))
       (plist-get resolved :covered)))))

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
