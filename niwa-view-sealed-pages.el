;;; niwa-view-sealed-pages.el --- Sealed transcript parts in the paged view -*- lexical-binding: t -*-

;;; Commentary:

;; A sealed transcript keeps its settled prefix in immutable parts outside
;; the live buffer.  The paged view first shows each part as one unread page
;; and decodes it into a read-only source buffer only when a reader reaches
;; it.  This module owns those displayed entries, the compaction summary a
;; first part can lead with, and the one integer display order in which a
;; part's positions precede the live tail's.  `niwa-view-redraw' pages,
;; projects and renders the pages these entries hold.

;;; Code:

(require 'niwa-structs)
(eval-when-compile (require 'cl-lib))

;; `niwa-prompt-index'
(declare-function niwa-session-artifacts-content-start "niwa-prompt-index" (buffer))
(declare-function niwa-session-artifacts-fork-point-spans "niwa-prompt-index" (buffer))

;; `niwa-selection-address'
(autoload 'niwa-selection-base "niwa-selection-address")

;; `niwa-session-seal'
(autoload 'niwa-session-seal-part-text "niwa-session-seal")

;; `niwa-transcript'
(declare-function niwa-transcript-segments "niwa-transcript" (start end))

;; `niwa-utilities'
(declare-function niwa--transcript-org-mode "niwa-utilities" ())

;; `niwa-view-redraw'
(declare-function niwa-view-render--index-pages "niwa-view-redraw" (data turns live scope))
(declare-function niwa-view-render--plan-bounds "niwa-view-redraw" (data-buf view-buf))
(declare-function niwa-view-render--without-summary "niwa-view-redraw" (segments summary-source))
(defvar niwa-view-render--pages)
(defvar niwa-view-render--transforms)

;; `niwa-view-render'
(declare-function niwa-view--group-into-turns "niwa-view-render" (segments data-buf &optional state next))

;; `niwa-view-segments'
(declare-function niwa-view-segments--session "niwa-view-segments" ())
(declare-function niwa-view-segments-display-buffer "niwa-view-segments" ())

;; `niwa-view-tool-render'
(defvar niwa-view-render-page-bytes)

;; `org'
(defvar org-agenda-file-menu-enabled)
(defvar org-element-use-cache)

(cl-defstruct (niwa-view-sealed-entry (:constructor niwa-view-sealed-entry-create) (:copier nil))
  "A sealed part the view has decoded.
PART is its `niwa-sealed-part' and BUFFER the read-only source buffer
holding its text.  PAGES and TURNS are BUFFER's pages and canonical turns,
TRANSFORMS its transformed response runs and BUDGET the page size its pages
were cut for."
  part buffer pages transforms budget turns)

(cl-defstruct (niwa-view-sealed-summary (:constructor niwa-view-sealed-summary-create) (:copier nil))
  "The compaction summary a sealed part leads with.
SOURCE and AUDITS are as a projection plan's :summary-source and
:summary-audits; FIRST is the start of the part's first turn."
  source audits first)

(defvar-local niwa-view-render--parts nil
  "Displayed sealed parts as `niwa-view-sealed-entry's.")

(defvar-local niwa-view-render--sealed-tail nil
  "In a sealed part's source buffer, the live transcript it precedes.")

(defvar-local niwa-view-render--sealed-part nil
  "In a sealed part's source buffer, the part's `niwa-sealed-part'.")

(defvar-local niwa-view-render--fork-points nil
  "In a sealed part's source buffer, its fork points in source order.")

(defvar-local niwa-view-render--summary nil
  "In a sealed part's source buffer, its leading `niwa-view-sealed-summary'.")

;;; Display order

(defun niwa-view-render-origin (buffer)
  "Return the position of BUFFER's logical character zero, possibly before it."
  (with-current-buffer buffer
    (- (niwa-session-artifacts-content-start buffer) (niwa-selection-base))))

(defun niwa-view-render-source-shift (buffer)
  "Return what moves BUFFER's positions into the displayed transcript's order.
Sealed parts count from the live tail's origin, so their rows precede it
in one integer order; live positions stay unchanged."
  (if-let* ((tail (and (buffer-live-p buffer)
                       (buffer-local-value 'niwa-view-render--sealed-tail buffer))))
      (- (niwa-view-render-origin tail) (niwa-view-render-origin buffer))
    0))

(defun niwa-view-render-display-position (buffer position)
  "Return source POSITION of BUFFER in the displayed transcript's order."
  (+ position (niwa-view-render-source-shift buffer)))

(defun niwa-view-render-turn-covers-p (context position)
  "Return non-nil when turn CONTEXT's turn holds displayed-order POSITION."
  (when-let* ((turn (plist-get context :turn)))
    (let ((shift (niwa-view-render-source-shift (plist-get context :data))))
      (and (<= (+ shift (plist-get turn :start)) position)
           (< position (+ shift (plist-get turn :end)))))))

(defun niwa-view-render-continued-p (buffer position)
  "Return non-nil when text before POSITION in BUFFER is all in sealed parts.
An assistant turn starting there is the rest of one that a seal cut."
  (with-current-buffer buffer
    (and (> (niwa-selection-base) 0)
         (save-excursion
           (goto-char (niwa-session-artifacts-content-start buffer))
           (skip-chars-forward " \t\n\r")
           (<= position (point))))))

(defun niwa-view-render-source-offset (source)
  "Return the shift of rendered SOURCE coordinates into the displayed order."
  (if (markerp (car-safe source)) (niwa-view-render-source-shift (marker-buffer (car source))) 0))

(defun niwa-view-render-source-buffer (source)
  "Return the live buffer rendered SOURCE counts in, or nil.
A sealed row's markers are in its part's source buffer."
  (let ((buffer (if (markerp (car-safe source)) (marker-buffer (car source))
                  (niwa-view-segments-display-buffer))))
    (and (buffer-live-p buffer) buffer)))

(defun niwa-view-render-source-part (buffer)
  "Return the sealed part whose text BUFFER holds, or nil for a transcript."
  (and (buffer-live-p buffer) (buffer-local-value 'niwa-view-render--sealed-part buffer)))

(defun niwa-view-render-source-transcript (buffer)
  "Return the transcript whose rows BUFFER's text renders."
  (or (and (buffer-live-p buffer) (buffer-local-value 'niwa-view-render--sealed-tail buffer))
      buffer))

(defun niwa-view-render-sealed-position (logical position &optional shown)
  "Return POSITION of sealed part LOGICAL's file text in the displayed order.
A nil LOGICAL names a live POSITION.  SHOWN reads no part: an undisplayed
part's positions all order as its start, after every row before it and
before every row after it.  Return nil when the transcript has no such part."
  (if (null logical) position
    (let* ((data (niwa-view-segments-display-buffer))
           (part (cl-find logical (niwa-selection-sealed-parts data)
                          :key #'niwa-sealed-part-logical :test #'equal))
           (entry (and part (if shown (niwa-view-render--shown-part data part)
                              (niwa-view-render--part niwa-view-render--pages part)))))
      (cond (entry (niwa-view-render-display-position (niwa-view-sealed-entry-buffer entry) position))
            (part (+ (niwa-view-render-origin data) (niwa-sealed-part-begin part)))))))

;;; Displayed entries

(defun niwa-view-render--sealed-page (part origin scope)
  "Return the unread page of sealed PART in SCOPE, placed by ORIGIN."
  (let ((address (copy-sequence scope)))
    (setf (plist-get address :begin) (niwa-sealed-part-begin part)
          (plist-get address :end) (niwa-sealed-part-end part))
    (list :address address :prompt nil :sealed part
          :turns (list (list :role 'sealed :start (+ origin (niwa-sealed-part-begin part))
                             :end (+ origin (niwa-sealed-part-end part)))))))

(defun niwa-view-render--read-part (index part)
  "Return the displayed entry of sealed PART of INDEX's transcript.
Decode the part into a read-only source buffer parsed like the live one."
  (let* ((tail (plist-get index :data)) (view (current-buffer))
         (session (niwa-view-segments--session))
         ;; An archived segment's buffer carries no session of its own.
         (text (niwa-session-seal-part-text (or (buffer-local-value 'niwa--session tail) session) part))
         (buffer (generate-new-buffer (format " *niwa sealed %s*" (niwa-sealed-part-logical part))))
         niwa-view-render--transforms)
    (add-hook 'kill-buffer-hook #'niwa-view-render--drop-parts nil t)
    (with-current-buffer buffer
      (insert text)
      (let ((org-element-use-cache nil) (org-agenda-file-menu-enabled nil))
        (niwa--transcript-org-mode))
      (setq-local niwa-selection-sealed (niwa-sealed-frame-create :base (niwa-sealed-part-begin part))
                  niwa-view-render--sealed-tail tail
                  niwa-view-render--sealed-part part
                  niwa--view-buffer view
                  default-directory (buffer-local-value 'default-directory tail)
                  buffer-read-only t)
      (let ((bounds (niwa-view-render--plan-bounds buffer view)))
        (narrow-to-region (plist-get bounds :start) (plist-get bounds :end))
        (setq-local niwa-view-render--fork-points
                    (vconcat (niwa-session-artifacts-fork-point-spans buffer)))
        (let ((turns (mapcar (lambda (turn) (append turn (list :data buffer)))
                             (niwa-view--group-into-turns
                              (niwa-view-render--without-summary
                               (niwa-transcript-segments (point-min) (point-max))
                               (plist-get bounds :summary-source))
                              buffer))))
          (when-let* ((summary (plist-get bounds :summary-source)))
            (setq-local niwa-view-render--summary
                        (niwa-view-sealed-summary-create
                         :source summary :audits (plist-get bounds :summary-audits)
                         :first (plist-get (car turns) :start))))
          (niwa-view-sealed-entry-create
           :part part :buffer buffer
           :pages (niwa-view-render--index-pages buffer turns nil (plist-get index :scope))
           :transforms niwa-view-render--transforms :budget niwa-view-render-page-bytes
           :turns turns))))))

(defun niwa-view-render--shown-part (data part)
  "Return the displayed entry of DATA's sealed PART, or nil."
  (cl-find-if (lambda (entry)
                (let ((shown (niwa-view-sealed-entry-part entry)))
                  (and (equal (niwa-sealed-part-logical shown) (niwa-sealed-part-logical part))
                       (equal (niwa-sealed-part-sha256 shown) (niwa-sealed-part-sha256 part))
                       (eq data (niwa-view-render-source-transcript (niwa-view-sealed-entry-buffer entry))))))
              niwa-view-render--parts))

(defun niwa-view-render--part (index part)
  "Return sealed PART's displayed entry for INDEX, reading it only if not shown."
  (let ((entry (niwa-view-render--shown-part (plist-get index :data) part)))
    (unless (and entry (buffer-live-p (niwa-view-sealed-entry-buffer entry))
                 (eql (niwa-view-sealed-entry-budget entry) niwa-view-render-page-bytes))
      (when entry (niwa-view-render--drop-part entry))
      (setq entry (niwa-view-render--read-part index part))
      (push entry niwa-view-render--parts))
    entry))

(defun niwa-view-render--drop-part (entry)
  "Forget displayed sealed part ENTRY and kill its source buffer."
  (setq niwa-view-render--parts (delq entry niwa-view-render--parts))
  (when (buffer-live-p (niwa-view-sealed-entry-buffer entry))
    (kill-buffer (niwa-view-sealed-entry-buffer entry))))

(defun niwa-view-render--drop-parts (&optional index)
  "Drop displayed sealed parts that INDEX no longer shows; all without INDEX."
  (let ((shown (make-hash-table :test #'eq)))
    (dolist (page (plist-get index :ranges))
      (when-let* ((buffer (niwa-view-render--page-source page)))
        (puthash buffer t shown)))
    (dolist (entry niwa-view-render--parts)
      (unless (gethash (niwa-view-sealed-entry-buffer entry) shown)
        (niwa-view-render--drop-part entry)))))

(defun niwa-view-render--page-source (page)
  "Return the sealed part buffer holding PAGE, or nil for the live source."
  (let ((unit (car (plist-get page :turns))))
    (plist-get (or (plist-get unit :owner) unit) :data)))

(defun niwa-view-render--expand-parts (index needed)
  "Replace INDEX's NEEDED unread sealed pages with their pages.
Return non-nil if any page was replaced."
  (let (expanded)
    (setf (plist-get index :ranges)
          (cl-loop for page in (plist-get index :ranges)
                   for part = (plist-get page :sealed)
                   if (and part (gethash page needed))
                   append (let ((entry (niwa-view-render--part index part)))
                            (setq expanded t)
                            (setf (plist-get index :transforms)
                                  (append (niwa-view-sealed-entry-transforms entry)
                                          (plist-get index :transforms)))
                            (niwa-view-sealed-entry-pages entry))
                   else collect page))
    expanded))

(defun niwa-view-render--collapse-parts (index needed)
  "Return INDEX's sealed parts without NEEDED pages to unread pages."
  (let ((shown (make-hash-table :test #'eq)) hidden)
    (dolist (page (plist-get index :ranges))
      (when-let* ((buffer (niwa-view-render--page-source page)))
        (if (gethash page needed) (puthash buffer t shown) (push buffer hidden))))
    (when-let* ((hidden (cl-remove-if (lambda (buffer) (gethash buffer shown)) hidden)))
      (setf (plist-get index :transforms)
            (cl-remove-if (lambda (run) (memq (plist-get run :data) hidden))
                          (plist-get index :transforms))
            (plist-get index :ranges)
            (cl-loop with last for page in (plist-get index :ranges)
                     for buffer = (niwa-view-render--page-source page)
                     if (not (memq buffer hidden)) collect page
                     else unless (eq buffer last)
                     collect (niwa-view-render--sealed-page
                              (niwa-view-sealed-entry-part
                               (cl-find buffer niwa-view-render--parts :key #'niwa-view-sealed-entry-buffer))
                              (plist-get index :origin) (plist-get index :scope))
                     and do (setq last buffer))))))

(provide 'niwa-view-sealed-pages)
;;; niwa-view-sealed-pages.el ends here
