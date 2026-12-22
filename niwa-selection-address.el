;;; niwa-selection-address.el --- Conversation source coordinates -*- lexical-binding: t -*-

;;; Commentary:

;; A transcript's leading drawer can move while gptel saves its bounds.
;; Both live selections and publication ranges count characters after it.

;;; Code:

(require 'niwa-structs)

;; `niwa-agents'
(declare-function niwa-agent-invocation-transcript-relative-path "niwa-agents" (cl-x) t)

;; `niwa-prompt-index'
(autoload 'niwa-session-artifacts-content-start "niwa-prompt-index")

;; `niwa-session-artifacts'
(autoload 'niwa-session-artifacts-segment-number "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-part-number "niwa-session-artifacts")

(defvar-local niwa-selection-sealed nil
  "Sealed prefix of this transcript, or nil while it is wholly in the buffer.
A plist: :base is the logical character where the buffer body starts, :count
the number of sealed dialogue sources, :chains the (COUNT . DIGEST) proof
chain after each part, :parts their manifest entries, :receipt and :project
the latest working context and projection need found in them.")

(defun niwa-selection-base ()
  "Return the logical position of the current buffer's first body character."
  (or (plist-get niwa-selection-sealed :base) 0))

(defun niwa-selection--archive (logical)
  "Return the child conversation and epoch for a canonical archive LOGICAL."
  (let ((case-fold-search nil))
    (when (and (stringp logical)
               (string-match "\\`\\(agents/.+\\)\\.compact-\\([0-9]+\\)\\.chat\\.org\\'" logical)
               (not (string-match-p "/\\.\\.?/\\|//" logical)))
      (let ((stem (match-string 1 logical)) (number (string-to-number (match-string 2 logical))))
        (and (> number 0) (equal logical (format "%s.compact-%04d.chat.org" stem number))
             (cons (concat stem ".chat.org") number))))))

(defun niwa-selection-epochs (names)
  "Index live child epochs by conversation among logical artifact NAMES.
Children without archives default to epoch one and have no entry."
  (let ((epochs (make-hash-table :test #'equal)))
    (dolist (name names epochs)
      (when-let* ((archive (niwa-selection--archive name)))
        (puthash (car archive) (max (1+ (cdr archive)) (gethash (car archive) epochs 1))
                 epochs)))))

(defun niwa-selection-identity (logical names)
  "Return (CONVERSATION . EPOCH) for transcript LOGICAL, nil otherwise.
NAMES lists logical artifacts or is their `niwa-selection-epochs' index."
  (let ((case-fold-search nil))
    (if (and (stringp logical) (string-prefix-p "agents/" logical)
             (string-suffix-p ".chat.org" logical)
             (not (string-match-p "/\\.\\.?/\\|//" logical)))
        (if (string-match-p "\\.compact-[0-9]+\\.chat\\.org\\'" logical)
            (niwa-selection--archive logical)
          (let ((epochs (if (hash-table-p names) names (and names (niwa-selection-epochs names)))))
            (cons logical (if epochs (gethash logical epochs 1) 1))))
      (when-let* ((number (or (niwa-session-artifacts-segment-number logical)
                              (car (niwa-session-artifacts-part-number logical)))))
        ;; A child's sealed part already names its conversation and epoch.
        (if (consp number) number (cons "root" number))))))

(defun niwa-selection--artifact-names (session)
  "Return SESSION's logical names after pending writes, without reading files."
  (let ((names (mapcar #'car (plist-get (niwa-session-publication session) :artifacts))))
    (dolist (batch (append (niwa-session-publication-uncommitted-batches session)
                           (niwa-session-publication-queue session)) names)
      (dolist (entry (plist-get batch :artifacts))
        (let ((name (plist-get entry :logical)))
          (if (plist-get entry :delete) (setq names (delete name names))
            (push name names)))))))

(defun niwa-selection-address (session invocation begin end)
  "Return SESSION's logical address for absolute BEGIN through END (exclusive).
INVOCATION is nil for the live root, an agent invocation or a logical
transcript name.  A fileless agent has no durable address."
  (save-restriction
    (widen)
    (unless (<= (point-min) begin end (point-max))
      (error "Invalid transcript range: %s to %s" begin end))
    (when-let* ((identity
                 (if (or (null invocation) (equal invocation "root"))
                     (cons "root" (or (niwa-session-current-segment session) 1))
                   (when-let* ((name (if (stringp invocation) invocation
                                       (niwa-agent-invocation-transcript-relative-path invocation))))
                     (niwa-selection-identity name (niwa-selection--artifact-names session)))))
                (start (niwa-session-artifacts-content-start (current-buffer))))
      (list :conversation (car identity) :segment (cdr identity)
            :begin (+ (niwa-selection-base) (max 0 (- begin start)))
            :end (+ (niwa-selection-base) (max 0 (- end start)))))))

(provide 'niwa-selection-address)
;;; niwa-selection-address.el ends here
