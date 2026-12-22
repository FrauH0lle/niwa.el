;;; niwa-view-redraw.el --- Full transcript re-render scheduler -*- lexical-binding: t -*-

;;; Commentary:

;; Owns full re-renders of a view buffer: planning the projection, the
;; batched `while-no-input' installation with priority turns, latest-turn
;; refresh, reanchoring after a projection and the synchronous full render.
;; `niwa-view-render' owns turn projection and live updates; its
;; `niwa-view-render-initialize' loads this module for every view.

;;; Code:

(require 'niwa-view-render)
(require 'text-property-search)
(eval-when-compile (require 'cl-lib))

;; `niwa-selection-address'
(autoload 'niwa-selection-base "niwa-selection-address")
(defvar niwa-selection-sealed)

;; `niwa-session-seal'
(autoload 'niwa-session-seal-part-text "niwa-session-seal")
(defvar org-element-use-cache)
(defvar org-agenda-file-menu-enabled)

;; `cl-extra'
(declare-function cl-subseq "cl-extra" (seq start &optional end))

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-fork-point-spans
                  "niwa-session-artifacts" (buffer))

;; `niwa-session-catalog'
(declare-function niwa-session-persistence-list-sessions
                  "niwa-session-catalog" (workspace &optional cached observe-sidecar))

;; `niwa-transcript'
(declare-function niwa-transcript--overlay-range
                  "niwa-transcript" (segments segment))
(declare-function niwa-transcript--skip-leading-properties-drawer
		  "niwa-transcript" (pos))
(declare-function niwa-transcript-scan-cancel "niwa-transcript" (job))
(declare-function niwa-transcript-scan-result "niwa-transcript" (job))
(declare-function niwa-transcript-scan-start "niwa-transcript" (start end))
(declare-function niwa-transcript-scan-step "niwa-transcript" (job))
(declare-function niwa-transcript-segments "niwa-transcript"
		  (start end))
(declare-function niwa-transcript-summary-body
		  "niwa-transcript" (source))
(declare-function niwa-transcript-summary-source
		  "niwa-transcript" (scan-start &optional agent-p))
(defvar niwa-transcript--tool-block-index)
(defvar niwa-view--path-link-memo)

;; `niwa-transcript-restore'
(declare-function niwa-transcript-restore-properties
                  "niwa-transcript-restore" (&optional only-if-missing))

;; `niwa-transport'
(declare-function niwa-transport-busy-p "niwa-transport" (&optional path))

;; `niwa-view'
(declare-function niwa-view--header-string
                  "niwa-view" (data-buf))
(declare-function niwa-view--pinned-prompt "niwa-view" (window))
(declare-function niwa-view--refresh-continuation-prompt
                  "niwa-view" (data-buffer historical-p))
(declare-function niwa-view--render-status-now
                  "niwa-view" (&optional data-buf))
(declare-function niwa-view--unattended-p "niwa-view" (&optional buffer))
(declare-function niwa-view-rerender "niwa-view" (&optional buffer))
(defvar niwa-view--interaction-marker)
(defvar niwa-view--status-marker)

;; `niwa-view-composer'
(declare-function niwa-view-refresh-input-prompt
                  "niwa-view-composer" ())

;; `niwa-view-disclosure'
(declare-function niwa-view-disclosure-capture-state
                  "niwa-view-disclosure" (from to))
(declare-function niwa-view-disclosure-record-state-for-key
                  "niwa-view-disclosure" (key collapsed))
(declare-function niwa-view-disclosure-reset-state
                  "niwa-view-disclosure" ())
(declare-function niwa-view-disclosure-restore-state
                  "niwa-view-disclosure" (from to states))
(declare-function niwa-view-disclosure-section-bounds
                  "niwa-view-disclosure" (&optional property))
(declare-function niwa-view-disclosure-source-range
                  "niwa-view-disclosure" (data-buffer start end))
(declare-function niwa-view-disclosure-source-start
                  "niwa-view-disclosure" (source))
(declare-function niwa-view-disclosure-state-entry
                  "niwa-view-disclosure" (source vtype))
(declare-function niwa-view-disclosure-state-for-key "niwa-view-disclosure" (key))
(declare-function niwa-view-disclosure-state-snapshot
                  "niwa-view-disclosure" ())

;; `niwa-view-interaction'
(declare-function niwa-view--interaction-focused-visits
                  "niwa-view-interaction" ())
(declare-function niwa-view--interaction-rebuild
                  "niwa-view-interaction" (&optional owned visits))

;; `niwa-view-segments'
(declare-function niwa-view-segments-banner
                  "niwa-view-segments" ())
(declare-function niwa-view-segments-chats-line
                  "niwa-view-segments" ())
(declare-function niwa-view-segments-page-address "niwa-view-segments" (data begin end))
(declare-function niwa-view-segments--session "niwa-view-segments" ())

;; `niwa-view-stream'
(declare-function niwa-view--ensure-request-progress
                  "niwa-view-stream" (&optional data-buf status))
(declare-function niwa-view--schedule-tool-boundary-render
                  "niwa-view-stream" (data-buf))
(declare-function niwa-view--snapshot-tool-animation-targets
                  "niwa-view-stream" ())
(declare-function niwa-view-stream-in-flight-turn-start-position
                  "niwa-view-stream" ())
(declare-function niwa-view-stream-set-in-flight-turn-start
                  "niwa-view-stream" (position))
(defvar niwa-view--carried-tool-samples)
(defvar niwa-view--data-turn-start)
(defvar niwa-view--pending-tool-calls)

;; `niwa-view-viewport'
(declare-function niwa-view--call-with-render-boundaries-advancing
                  "niwa-view-viewport" (thunk &optional types))
(declare-function niwa-view--render-anchor-run-end "niwa-view-viewport" (pos limit))
(declare-function niwa-view-response-offset "niwa-view-viewport" (start position &optional to-display))
(declare-function niwa-view-call-preserving-user-view-state
                  "niwa-view-viewport" (thunk &optional region follow-output))
(declare-function niwa-view-transcript-tail "niwa-view-viewport" ())
(declare-function niwa-view-transcript-tail-marker "niwa-view-viewport" ())


;;
;;; Reader pages

(defvar-local niwa-view-render--pages nil
  "Canonical page index and resident response runs for the displayed source.")

(defvar-local niwa-view-render--page-timer nil
  "One pending reader update after redisplay.")

(defvar-local niwa-view-render--sealing nil
  "Non-nil while a seal may have collapsed rows the view has not rebased yet.")

(defvar niwa-view-render-page-target nil
  "Explicit navigation target (SOURCE-POSITION [BODY-CHUNK CHILD]) or (first).")

(defvar niwa-view-render--segment-readers nil
  "Saved point and window addresses when projecting a different segment.")

(defvar niwa-view-render--page-readers nil
  "Reader addresses captured before reset, or `all' in a scratch turn.")

(defvar-local niwa-view-render--parts nil
  "Displayed sealed parts as (PART BUFFER PAGES TRANSFORMS BUDGET TURNS).")

(defvar-local niwa-view-render--sealed-tail nil
  "In a sealed part's source buffer, the live transcript it precedes.")

(defvar-local niwa-view-render--sealed-part nil
  "In a sealed part's source buffer, the part's manifest entry.")

(defvar-local niwa-view-render--fork-points nil
  "In a sealed part's source buffer, its fork points in source order.")

(defvar-local niwa-view-render--summary nil
  "In a sealed part's source buffer, (SOURCE AUDITS FIRST) of its leading summary.
FIRST is the start of the part's first turn.")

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

(defun niwa-view-render-source-offset (source)
  "Return the shift of rendered SOURCE coordinates into the displayed order."
  (if (markerp (car-safe source)) (niwa-view-render-source-shift (marker-buffer (car source))) 0))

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
           (part (cl-find logical (plist-get (buffer-local-value 'niwa-selection-sealed data) :parts)
                          :key (lambda (part) (plist-get part :logical)) :test #'equal))
           (entry (and part (if shown (niwa-view-render--shown-part data part)
                              (niwa-view-render--part niwa-view-render--pages part)))))
      (cond (entry (+ position (niwa-view-render-source-shift (nth 1 entry))))
            (part (+ (niwa-view-render-origin data) (plist-get part :begin)))))))

(defun niwa-view-render--unit-shift (unit)
  "Return the shift of page UNIT's positions into the displayed order."
  (niwa-view-render-source-shift (plist-get (or (plist-get unit :owner) unit) :data)))

(defun niwa-view-render-address-position (address)
  "Return the reader position of logical page ADDRESS in this view.
A sealed address precedes the live buffer: a page target, not a position."
  (+ (niwa-view-render-origin (niwa-view-segments-display-buffer)) (plist-get address :begin)))

(defun niwa-view-render--page-end (start end)
  "Return a line boundary at most one page after START, capped at END.
A single giant line breaks at a character boundary."
  (let ((limit (+ (position-bytes start) niwa-view-render-page-bytes)))
    (if (<= (position-bytes end) limit) end
      (save-excursion
        (goto-char (max (1+ start) (byte-to-position limit)))
        (if (search-backward "\n" start t) (1+ (point)) (point))))))

(defvar niwa-view-render--transforms nil
  "Shared descriptors of transformed responses in the index being built.")

(defun niwa-view-render--response-units (seg)
  "Index visible slices of the complete classified response SEG.
Offsets are characters in the visible run.  Keep non-identity cleanup only
until the run is decorated or evicted.  Plain text stays in the source."
  (let* ((start (cadr seg)) (end (caddr seg))
         (raw (buffer-substring-no-properties start end))
         (text (niwa-view--visible-response-text (string-trim raw)))
         (offset (string-search text raw))
         (run (list :start start :end end :offset offset :clean (unless offset text)
                    :size (length text) :map nil :text nil :style nil :data (current-buffer)
                    :key (list 'source 'response start (md5 raw))))
         (size (length text)) cuts)
    (push run niwa-view-render--transforms)
    (cl-labels ((cut (base)
                  (let ((pos base) (limit (+ base size)))
                    (while (< pos limit)
                      (let ((next (niwa-view-render--page-end pos limit)))
                        (push (list 'response (+ start (- pos base))
                                    (if (= next limit) end (+ start (- next base)))
                                    (> pos base) (< next limit) run (- next base)) cuts)
                        (setq pos next))))))
      (if offset (cut (+ start offset))
        (with-temp-buffer (insert text) (cut (point-min)))))
    (or (nreverse cuts) (list seg))))

(defun niwa-view-render--turn-units (turn live)
  "Return page units belonging to canonical TURN, never splitting LIVE.
Substantive reasoning separates activity groups; glue and hook records
stay with their owners.  Only the renderer emits a turn or its header."
  (let ((start (plist-get turn :start)) (end (plist-get turn :end)))
    (if (or live (not (eq (plist-get turn :role) 'assistant))
            (<= (- (position-bytes end) (position-bytes start))
                niwa-view-render-page-bytes))
        (list turn)
      (let (pending units)
        (cl-labels ((flush ()
                      (when pending
                        (let ((segments (nreverse pending)))
                          (push (list :owner turn :segments segments
                                      :start (cadar segments)
                                      :end (nth 2 (car (last segments)))) units))
                        (setq pending nil))))
          (dolist (seg (plist-get turn :segments))
            (pcase (car seg)
              ('response
               (flush)
               (dolist (slice (niwa-view-render--response-units seg))
                 (push slice pending)
                 (when (nth 4 slice) (flush))))
              ((or 'reasoning 'system-reminder)
               (if (niwa-view--scaffolding-only-p (current-buffer) (cadr seg) (caddr seg))
                   (push seg pending)
                 (flush) (push seg pending) (flush)))
              (_ (push seg pending))))
          (flush))
        (if (cdr units) (nreverse units) (list turn))))))

(defun niwa-view-render--oversize-p (data)
  "Return non-nil if DATA exceeds a single reader page."
  (with-current-buffer data
    (> (- (position-bytes (point-max)) (position-bytes (point-min)))
       niwa-view-render-page-bytes)))

(defun niwa-view-render--page-prompt (unit previous)
  "Return the prompt enclosing UNIT, inheriting PREVIOUS for non-user rows."
  (if (eq (plist-get unit :role) 'user) unit previous))

(defun niwa-view-render--index-pages (data turns live scope)
  "Return DATA's TURNS as ordered pages of transcript SCOPE, never splitting LIVE.
Each page records its enclosing prompt even if that prompt precedes it."
  (let ((origin (niwa-view-render-origin data)) pages prompt owner start end pending)
    (with-current-buffer data
      (cl-labels ((flush ()
                    (when pending
                      (let ((address (copy-sequence scope)))
                        (setf (plist-get address :begin) (- start origin)
                              (plist-get address :end) (- end origin))
                        (push (list :address address :prompt owner
                                    :turns (nreverse pending)) pages))
                      (setq pending nil))))
        (dolist (turn turns)
          (dolist (unit (niwa-view-render--turn-units turn (eq turn live)))
            (when (and pending
                       (> (- (position-bytes (plist-get unit :end))
                             (position-bytes start)) niwa-view-render-page-bytes))
              (flush))
            (setq prompt (niwa-view-render--page-prompt unit prompt))
            (unless pending (setq start (plist-get unit :start) owner prompt))
            (push unit pending)
            (setq end (plist-get unit :end))))
        (flush)))
    (nreverse pages)))

(defun niwa-view-render--sealed-page (part origin scope)
  "Return the unread page of sealed PART in SCOPE, placed by ORIGIN."
  (let ((address (copy-sequence scope)))
    (setf (plist-get address :begin) (plist-get part :begin)
          (plist-get address :end) (plist-get part :end))
    (list :address address :prompt nil :sealed part
          :turns (list (list :role 'sealed :start (+ origin (plist-get part :begin))
                             :end (+ origin (plist-get part :end)))))))

(defun niwa-view-render--page-index (data turns)
  "Address canonical TURNS in DATA as ordered logical source ranges.
Sealed parts of DATA's transcript stand first, each as one unread page
whose positions continue DATA's order backward from its origin."
  (let ((sealed (plist-get (buffer-local-value 'niwa-selection-sealed data) :parts)))
    (when (or sealed (niwa-view-render--oversize-p data))
      (let* ((origin (niwa-view-render-origin data))
             (scope (niwa-view-segments-page-address data 1 1))
             (live (and (eq data niwa--data-buffer)
                        (niwa-view-stream-in-flight-turn-start-position)
                        (car (last turns))))
             niwa-view-render--transforms
             (pages (append (mapcar (lambda (part) (niwa-view-render--sealed-page part origin scope))
                                    sealed)
                            (niwa-view-render--index-pages data turns live scope))))
        (when pages
          (list :data data :tick (buffer-modified-tick data) :budget niwa-view-render-page-bytes
                :live (and live t) :origin origin :scope scope :turns turns
                :transforms niwa-view-render--transforms :demand nil :ranges pages))))))

(defun niwa-view-render--read-part (index part)
  "Return the displayed entry of sealed PART of INDEX's transcript.
Decode the part into a read-only source buffer parsed like the live one."
  (let* ((tail (plist-get index :data)) (view (current-buffer))
         (session (niwa-view-segments--session))
         ;; An archived segment's buffer carries no session of its own.
         (text (with-current-buffer tail
                 (let ((niwa--session (or niwa--session session)))
                   (niwa-session-seal-part-text part))))
         (buffer (generate-new-buffer (format " *niwa sealed %s*" (plist-get part :logical))))
         niwa-view-render--transforms)
    (add-hook 'kill-buffer-hook #'niwa-view-render--drop-parts nil t)
    (with-current-buffer buffer
      (insert text)
      (let ((org-element-use-cache nil) (org-agenda-file-menu-enabled nil))
        (niwa--transcript-org-mode))
      (setq-local niwa-selection-sealed (list :base (plist-get part :begin))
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
                        (list summary (plist-get bounds :summary-audits) (plist-get (car turns) :start))))
          (list part buffer (niwa-view-render--index-pages buffer turns nil (plist-get index :scope))
                niwa-view-render--transforms niwa-view-render-page-bytes turns))))))

(defun niwa-view-render--shown-part (data part)
  "Return the displayed entry of DATA's sealed PART, or nil."
  (cl-find-if (lambda (entry)
                (and (equal (plist-get (car entry) :logical) (plist-get part :logical))
                     (equal (plist-get (car entry) :sha256) (plist-get part :sha256))
                     (eq data (niwa-view-render-source-transcript (nth 1 entry)))))
              niwa-view-render--parts))

(defun niwa-view-render--part (index part)
  "Return sealed PART's displayed entry for INDEX, reading it only if not shown."
  (let ((entry (niwa-view-render--shown-part (plist-get index :data) part)))
    (unless (and entry (buffer-live-p (nth 1 entry)) (eql (nth 4 entry) niwa-view-render-page-bytes))
      (when entry (niwa-view-render--drop-part entry))
      (setq entry (niwa-view-render--read-part index part))
      (push entry niwa-view-render--parts))
    entry))

(defun niwa-view-render--drop-part (entry)
  "Forget displayed sealed part ENTRY and kill its source buffer."
  (setq niwa-view-render--parts (delq entry niwa-view-render--parts))
  (when (buffer-live-p (nth 1 entry))
    (kill-buffer (nth 1 entry))))

(defun niwa-view-render--drop-parts (&optional index)
  "Drop displayed sealed parts that INDEX no longer shows; all without INDEX."
  (let ((shown (make-hash-table :test #'eq)))
    (dolist (page (plist-get index :ranges))
      (when-let* ((buffer (niwa-view-render--page-source page)))
        (puthash buffer t shown)))
    (dolist (entry niwa-view-render--parts)
      (unless (gethash (nth 1 entry) shown)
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
                                  (append (nth 3 entry) (plist-get index :transforms)))
                            (nth 2 entry))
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
                              (car (cl-find buffer niwa-view-render--parts :key #'cadr))
                              (plist-get index :origin) (plist-get index :scope))
                     and do (setq last buffer))))))

(defun niwa-view-render--reader-address (pos limit)
  "Return the source interval or disclosure address at POS before LIMIT."
  (or (get-text-property pos 'niwa-view-body-address)
      (when-let* ((source (get-text-property pos 'niwa-view-source))
                  (raw (niwa-view-disclosure-source-start source)))
        (let* ((shift (niwa-view-render-source-offset source)) (start (+ raw shift)))
          (if (and (eq 'response (get-text-property pos 'niwa-view-type))
                   (not (get-text-property pos 'niwa-view-collapsed)))
              (let* ((begin (previous-single-property-change (1+ pos) 'niwa-view-source nil (point-min)))
                     (offset (niwa-view-response-offset begin pos))
                     (end (+ shift (1- (cdr source)))))
                (list (min end (+ start offset)) 'through (min end (+ start (niwa-view-response-offset begin (1- limit))))))
            (list start))))))

(defun niwa-view-render--reader-addresses ()
  "Return source addresses for each viewport and one screen of margin.
Collect only materialized rows, not the intervening gaps."
  (let ((ranges (list (list (point) (1+ (point)))))
        (addresses (and niwa-view-render-page-target (list niwa-view-render-page-target))))
    (when (and mark-active (mark))
      (push (list (region-beginning) (1+ (region-end))) ranges))
    (dolist (window (niwa-view--windows 'geometry))
      (push (list (window-point window) (1+ (window-point window))) ranges)
      (save-excursion
        (goto-char (window-start window))
        (let ((height (window-body-height window)))
          (vertical-motion (- height) window)
          (let ((start (point)))
            (goto-char (window-start window))
            (vertical-motion (* 2 height) window)
            (push (list start (1+ (point)) (window-start window)) ranges)))))
    (dolist (range ranges)
      (let ((pos (car range)) (limit (min (cadr range) (point-max)))
            (viewport (nth 2 range)))
        (while (< pos limit)
          (let* ((next (next-single-property-change pos 'niwa-view-body-page nil
                        (next-single-property-change pos 'niwa-view-page-gap nil
                         (next-single-property-change pos 'niwa-view-source nil limit))))
                 (gap (get-text-property pos 'niwa-view-page-gap))
                 ;; A region must not fill every gap between its endpoints.
                 (address (if gap
                              (and viewport (not niwa-view-render-page-target)
                                   (if (<= pos viewport) (cdr gap) (car gap)))
                            (niwa-view-render--reader-address pos next))))
            (when address (cl-pushnew address addresses :test #'equal))
            (setq pos next)))))
    addresses))

(defun niwa-view-render-index-turns ()
  "Return all canonical turns in source order for the paged view."
  (when (and niwa-view-render--pages
             (not (niwa-view-render--cache-current-p (niwa-view-segments-display-buffer))))
    (niwa-view--full-rerender))
  (plist-get niwa-view-render--pages :turns))

(defun niwa-view-render-find-turn (edge backward predicate)
  "Return PREDICATE's first non-nil value on turns from displayed EDGE.
Walk BACKWARD or forward in displayed order, calling PREDICATE with each
canonical TURN, its source buffer and its displayed start.  Read a sealed
part only when the walk reaches it."
  (let* ((turns (niwa-view-render-index-turns)) (index niwa-view-render--pages)
         (origin (plist-get index :origin))
         (sources (append (plist-get (buffer-local-value 'niwa-selection-sealed (plist-get index :data))
                                     :parts)
                          (list nil))))
    (prog1
        (cl-loop
         for part in (if backward (reverse sources) sources)
         thereis
         (unless (and part (if backward (> (+ origin (plist-get part :begin)) edge)
                             (<= (+ origin (plist-get part :end)) edge)))
           (let* ((entry (and part (niwa-view-render--part index part)))
                  (data (if entry (nth 1 entry) (plist-get index :data)))
                  (shift (niwa-view-render-source-shift data)))
             (cl-loop for turn in (if backward (reverse (if entry (nth 5 entry) turns))
                                    (if entry (nth 5 entry) turns))
                      thereis (funcall predicate turn data (+ shift (plist-get turn :start)))))))
      ;; Parts the walk passed without a hit hold no reader page.
      (niwa-view-render--drop-parts niwa-view-render--pages))))

(defun niwa-view-render-ensure-source (position &optional owned)
  "Materialize source POSITION, preserving other readers.
OWNED means the caller already holds projection ownership."
  (when (or niwa-view-render--pages niwa-view-render--batch)
    (let ((niwa-view-render-page-target (list position)))
      (if owned (niwa-view-render--full-now) (niwa-view--full-rerender)))))

(defun niwa-view-render-logical-turn (context function)
  "Call FUNCTION in a temporary complete projection of split CONTEXT.
Use canonical segments, sharing decorated responses with the reader pages.
No scratch markers, parser jobs or whole-turn text survive the call."
  (let* ((data (plist-get context :data)) (turn (copy-sequence (plist-get context :turn)))
         (runs (make-hash-table :test #'eql))
         (states (niwa-view-disclosure-state-snapshot))
         (bodies (and niwa-view-render--bodies (copy-hash-table niwa-view-render--bodies)))
         (view (current-buffer))
         (cache (and niwa-view--tool-rendering-cache (copy-hash-table niwa-view--tool-rendering-cache))))
    (dolist (run (plist-get niwa-view-render--pages :transforms))
      (when (eq (plist-get run :data) data)
        (puthash (plist-get run :start) (copy-sequence run) runs)))
    (setf (plist-get turn :segments)
          (mapcar (lambda (segment)
                    (if-let* (((eq (car segment) 'response)) (run (gethash (cadr segment) runs)))
                        (if (cdr (niwa-view-disclosure-state-for-key (plist-get run :key)))
                            (list 'response-fold (cadr segment) (caddr segment) run)
                          (append segment (list nil nil run (plist-get run :size))))
                      segment))
                  (plist-get turn :segments)))
    (with-temp-buffer
      (niwa-view-render-inherit-context view)
      (setq-local niwa--data-buffer data niwa-view-render--bodies bodies
                  niwa-view--tool-rendering-cache cache)
      (dolist (state states)
        (niwa-view-disclosure-record-state-for-key (car state) (cdr state)))
      (let ((niwa-view--render-insertion-marker (copy-marker (point-min) t))
            (niwa-view-prepare-enabled nil)
            (niwa-view-render--page-readers 'all))
        (niwa-view--render-turn turn data)
        (funcall function (point-min) (point-max))))))

(defun niwa-view-render--folded-run (unit)
  "Return a folded response descriptor if UNIT begins with one."
  (when-let* ((seg (car (plist-get unit :segments)))
              ((eq (car seg) 'response)) (run (nth 5 seg))
              ((cdr (niwa-view-disclosure-state-for-key (plist-get run :key)))))
    run))

(defun niwa-view-render-toggle-response-page (key collapsed)
  "Project every visible slice of response KEY with the same COLLAPSED state."
  (let ((on-row (equal key (get-text-property (point) 'niwa-view-response-key))))
    (niwa-view-disclosure-record-state-for-key key collapsed)
    (niwa-view-render-ensure-source
     (+ (nth 2 key) (niwa-view-render-source-shift
                     (plist-get (cl-find key (plist-get niwa-view-render--pages :transforms)
                                         :key (lambda (run) (plist-get run :key)) :test #'equal)
                                :data)))
     t)
    (when on-row
      (save-restriction
        (goto-char (point-min))
        (when-let* ((row (text-property-search-forward 'niwa-view-response-key key #'equal)))
          (goto-char (prop-match-beginning row)))))))

(defun niwa-view-render--stage-pages (index)
  "Copy INDEX's mutable decorations before a speculative projection.
Keep immutable page addresses, canonical turns and cached strings shared.
Every slice of the same response sees the same unpublished descriptor."
  (when index
    (let ((copy (copy-sequence index)) (runs (make-hash-table :test #'eq)))
      (setf (plist-get copy :transforms)
            (mapcar (lambda (run) (puthash run (copy-sequence run) runs)) (plist-get index :transforms)))
      (when (> (hash-table-count runs) 0)
        (setf (plist-get copy :ranges)
              (cl-loop for page in (plist-get index :ranges)
                       collect
                       (plist-put
                        (copy-sequence page) :turns
                        (cl-loop for unit in (plist-get page :turns)
                                 for segments = (plist-get unit :segments)
                                 for run = (gethash (nth 5 (car segments)) runs)
                                 collect
                                 (if (not run) unit
                                   (let ((seg (copy-sequence (car segments))))
                                     (setf (nth 5 seg) run)
                                     (plist-put (copy-sequence unit) :segments (cons seg (cdr segments))))))))))
      copy)))

(declare-function niwa-view-response-cut "niwa-view-viewport" (map offset text))
(declare-function niwa-view-response-translate "niwa-view-viewport" (map offset &optional to-source))

(defun niwa-view-render--legal-unit (unit)
  "Move UNIT's tentative cuts to plain text, dropping duplicate cuts."
  (let* ((segments (plist-get unit :segments)) (seg (car segments))
         (run (and (eq (car seg) 'response) (nth 5 seg)))
         (text (plist-get run :text)) (map (plist-get run :map)))
    (if (not text) unit
      (let* ((base (plist-get run :start))
             (lo (niwa-view-response-cut map (- (cadr seg) base) text))
             (hi (if (nth 4 seg) (niwa-view-response-cut map (nth 6 seg) text) (length text)))
             (start (if (zerop lo) base (+ base (niwa-view-response-translate map lo t))))
             (end (if (= hi (length text)) (plist-get run :end)
                    (+ base (niwa-view-response-translate map hi t)))))
        (cond
         ((= lo hi)
          (when (cdr segments)
            (list :owner (plist-get unit :owner) :segments (cdr segments)
                  :start (cadadr segments) :end (plist-get unit :end))))
         ((and (= start (cadr seg)) (= end (caddr seg))) unit)
         (t (list :owner (plist-get unit :owner)
                  :segments (cons (list 'response start end (> lo 0) (< hi (length text)) run (- end base))
                                  (cdr segments))
                  :start start :end (if (cdr segments) (plist-get unit :end) end))))))))

(defun niwa-view-render--prepare-runs (index needed prepared)
  "Decorate NEEDED runs in INDEX once, returning non-nil for new work.
PREPARED tracks shared response descriptors across changes of page bounds."
  (let (changed)
    (dolist (page (plist-get index :ranges))
      (when (gethash page needed)
        (dolist (unit (plist-get page :turns))
          (when-let* ((seg (car (plist-get unit :segments)))
                      ((eq (car seg) 'response)) (run (nth 5 seg))
                      ((not (gethash run prepared)))
                      ((not (niwa-view-render--folded-run unit))))
            (niwa-view-render--decorate-response run (plist-get run :data))
            (puthash run t prepared)
            (setq changed t)))))
    changed))

(defun niwa-view-render--legal-pages (index)
  "Refine tentative INDEX boundaries around indivisible decorated blocks."
  (let ((origin (plist-get index :origin)))
    (setf (plist-get index :ranges)
          (cl-loop for page in (plist-get index :ranges)
                   for units = (delq nil (mapcar #'niwa-view-render--legal-unit (plist-get page :turns)))
                   for shift = (niwa-view-render--unit-shift (car units))
                   when units collect
                   (let ((address (copy-sequence (plist-get page :address)))
                         (copy (copy-sequence page)))
                     (setf (plist-get address :begin) (- (+ shift (plist-get (car units) :start)) origin)
                           (plist-get address :end) (- (+ shift (plist-get (car (last units)) :end)) origin)
                           (plist-get copy :address) address
                           (plist-get copy :prompt)
                           (niwa-view-render--page-prompt (car units) (plist-get page :prompt))
                           (plist-get copy :turns) units)
                     copy)))))

(defun niwa-view-render--materialize (index needed)
  "Select NEEDED windows from INDEX, keeping one row per canonical turn.
Gaps take the displayed order, since they can span sealed parts."
  (let (result owner parts seen gap last shift)
    (cl-labels
        ((finish ()
           (when owner
             (if seen
                 (progn
                   (when gap
                     (push (list :role 'gap :start gap :end last) result)
                     (setq gap nil))
                   (push (if (eq seen owner) owner
                           (let ((view (copy-sequence owner)))
                             (setf (plist-get view :segments) (nreverse parts))
                             (plist-put view :canonical owner))) result))
               (setq gap (or gap (+ shift (plist-get owner :start))) last (+ shift (plist-get owner :end)))))
           (setq seen nil parts nil)))
      (dolist (page (plist-get index :ranges))
        (dolist (unit (plist-get page :turns))
          (let* ((turn (or (plist-get unit :owner) unit))
                 (fold (niwa-view-render--folded-run unit))
                 (wanted (or (gethash page needed) (gethash turn needed))))
            (unless (eq owner turn)
              (finish)
              (setq owner turn shift (niwa-view-render--unit-shift turn)))
            (cond
             (wanted
              (setq seen unit)
              (unless (eq unit turn)
                (dolist (segment (plist-get unit :segments))
                  (if (and fold (eq (car segment) 'response))
                      (unless (and (eq (caar parts) 'response-fold) (eq (nth 3 (car parts)) fold))
                        (push (list 'response-fold (plist-get fold :start) (plist-get fold :end) fold) parts))
                    (push segment parts)))))
             ((and fold (not (cdr (plist-get unit :segments))))
              (unless (eq (nth 3 (car parts)) fold)
                (push (list 'response-fold (plist-get fold :start) (plist-get fold :end) fold) parts)))
             ((eq (caar parts) 'gap) (setf (caddar parts) (+ shift (plist-get unit :end))))
             (t (push (list 'gap (+ shift (plist-get unit :start)) (+ shift (plist-get unit :end)))
                      parts))))))
      (finish))
    (nreverse result)))

(defun niwa-view-render--page-demand (index readers)
  "Select INDEX pages for READERS, their prompts, and the live tip.
Represent each skipped interval by one navigable gap, never a placeholder
per omitted turn."
  (let* ((pages (plist-get index :ranges)) (tip (car (last pages)))
         (needed (make-hash-table :test #'eq)))
    ;; A carried prompt at the end of the preceding page is already
    ;; resident.  Counting it as demand for that page would recursively
    ;; fetch every earlier prompt while the reader stayed still.
    (dolist (page (reverse pages))
      (when (or (eq page tip)
                (let* ((range (plist-get page :address))
                       (origin (plist-get index :origin))
                       (start (+ origin (plist-get range :begin)))
                       (end (+ origin (plist-get range :end)))
                       (tail (car (last (plist-get page :turns)))))
                  (seq-some
                   (lambda (address)
                     (let ((pos (car address)))
                       (if (eq pos 'first) (eq page (car pages))
                         (and (< pos end)
                              (<= start (if (eq (cadr address) 'through) (nth 2 address) pos))
                              (not (and (gethash tail needed)
                                        (>= pos (+ (niwa-view-render--unit-shift tail)
                                                   (plist-get tail :start)))))))))
                   readers)))
        (puthash page t needed)
        (puthash (plist-get page :prompt) t needed)))
    needed))

(defun niwa-view-render--page-turns (index readers)
  "Prepare INDEX for READERS before publishing the resulting turns.
Read a sealed part only for a page a reader needs; return unneeded parts
to unread pages."
  (let ((needed (niwa-view-render--page-demand index readers)))
    (while (niwa-view-render--expand-parts index needed)
      (setq needed (niwa-view-render--page-demand index readers)))
    (when (plist-get index :transforms)
      ;; Moving a block to its first page can expose another tentative tail.
      ;; Each pass prepares at least one previously unseen response.
      (let ((prepared (make-hash-table :test #'eq)))
        (while (niwa-view-render--prepare-runs index needed prepared)
          (niwa-view-render--legal-pages index)
          (setq needed (niwa-view-render--page-demand index readers)))))
    (niwa-view-render--collapse-parts index needed)
    (setf (plist-get index :demand) needed)
    (niwa-view-render--materialize index needed)))

(defun niwa-view-render-gap-count ()
  "Count all materialized gap links, including those inside disclosures."
  (save-excursion
    (goto-char (point-min))
    (cl-loop while (text-property-search-forward 'niwa-view-page-gap nil nil) count t)))

(defun niwa-view-render--gap (first last)
  "Return a clickable page boundary covering addresses FIRST through LAST."
  (setq-local isearch-search-fun-function #'niwa-view-render--page-search
              isearch-push-state-function #'niwa-view-render--save-search-pages)
  (propertize "⋯ Load history ⋯\n" 'niwa-view-page-gap (cons first last)
              'read-only t 'mouse-face 'highlight 'face 'link
              'keymap button-map 'button t 'category 'default-button
              'action #'niwa-view-render--open-gap 'rear-nonsticky t))

(defvar niwa-view-render--search-pages nil
  "Explicit reader demand for navigation or Isearch restoration.")

(defun niwa-view-render--open-gap (button)
  "Load the adjacent page requested by BUTTON."
  (let* ((gap (button-get button 'niwa-view-page-gap)) (start (button-start button))
         (forward (text-property-not-all (point-min) start 'niwa-view-source nil))
         (niwa-view-render-page-target (if forward (car gap) (cdr gap)))
         ;; Point on the button is not a reader.  Keep the line it follows
         ;; so the next click advances instead of reopening the same page.
         (niwa-view-render--search-pages (niwa-view-render--reader-addresses)))
    (when-let* ((before (and forward (niwa-view-render--reader-address (1- start) start))))
      (push before niwa-view-render--search-pages))
    (niwa-view--full-rerender)))

(declare-function niwa-view--position-render-anchor "niwa-view-viewport" (pos &optional window region))
(declare-function niwa-view--render-anchor-position "niwa-view-viewport" (anchor &optional strict))

(defun niwa-view-render--save-search-pages ()
  "Return a pop function restoring the projection of this Isearch state."
  (when-let* ((index niwa-view-render--pages))
    (let ((readers (plist-get index :readers)) (origin isearch-opoint))
      (lambda (_state)
        (when (and (eq (plist-get index :turns) (plist-get niwa-view-render--pages :turns))
                   (niwa-view-render--cache-current-p (niwa-view-segments-display-buffer)))
          (setq isearch-opoint origin)
          (unless (equal readers (plist-get niwa-view-render--pages :readers))
            (let ((niwa-view-render--search-pages (or readers '((0)))))
              (niwa-view--full-rerender))))))))

(defun niwa-view-render--search-load (addresses)
  "Materialize ADDRESSES and rebase native Isearch's live coordinates."
  (let* ((niwa-view-render-page-target (car addresses))
         (niwa-view-render--search-pages (append addresses (niwa-view-render--reader-addresses)))
         (positions (and isearch-mode (list isearch-opoint isearch-barrier isearch-other-end)))
         (anchors (mapcar (lambda (pos)
                            (cond ((null pos) nil) ((= pos (point-max)) 'end)
                                  (t (niwa-view--position-render-anchor pos)))) positions)))
    (niwa-view--full-rerender)
    (when positions
      (pcase-let ((`(,origin ,barrier ,other)
                   (cl-mapcar (lambda (anchor old)
                                (cond ((eq anchor 'end) (point-max))
                                      (old (or (niwa-view--render-anchor-position anchor)
                                               (min old (point-max))))))
                              anchors positions)))
        (setq isearch-opoint origin isearch-barrier barrier isearch-other-end other)))))

(defun niwa-view-render--search-turn (context start search string backward)
  "Search split CONTEXT at gap START for STRING, going BACKWARD or forward.
Run native SEARCH on the complete turn.  Map the matched span, not the
pattern length, to the pages needed for native matching in the view."
  (let* ((lo (previous-single-property-change (1+ start) 'niwa-view-turn-id nil (point-min)))
         (hi (next-single-property-change start 'niwa-view-turn-id nil (point-max)))
         (origin (and (<= lo (point)) (< (point) hi)
                      (not (get-text-property (point) 'niwa-view-page-gap))
                      (niwa-view--position-render-anchor (point))))
         (syntax (syntax-table)) (case-table (current-case-table)) (fold case-fold-search)
         (hit (save-match-data
                (niwa-view-render-logical-turn
                 context
                 (lambda (beg end)
                   (set-syntax-table syntax)
                   (set-case-table case-table)
                   (setq-local case-fold-search fold)
                   (goto-char (or (and origin (niwa-view--render-anchor-position origin 'identity))
                                  (if backward end beg)))
                   (when (funcall search string nil t)
                     (let* ((pos (match-beginning 0)) (limit (match-end 0))
                            (anchor (niwa-view--position-render-anchor pos)) addresses)
                       (while (< pos limit)
                         (let ((next (niwa-view--render-anchor-run-end pos limit)))
                           (when-let* ((address (niwa-view-render--reader-address pos next)))
                             (push address addresses))
                           (setq pos next)))
                       (list anchor addresses (- limit (match-beginning 0))))))))))
    (if (not hit)
        (progn (goto-char (if backward lo hi)) (niwa-view-render-sweep-responses) 'miss)
      (niwa-view-render--search-load (cadr hit))
      (when-let* ((pos (niwa-view--render-anchor-position (car hit) 'identity)))
        (goto-char (+ pos (if backward (nth 2 hit) 0)))
        (if backward pos (+ pos (nth 2 hit)))))))

(defun niwa-view-render--search-run (range search string backward)
  "Search the canonical turn or result crossing RANGE, if any.
SEARCH is native Isearch for STRING, going BACKWARD or forward.
Return the new search bound on a hit, `miss' if exhausted or nil to page."
  (let* ((gap (car range)) (start (cadr range))
         (header (previous-single-property-change (1+ start) 'niwa-view-turn-id nil (point-min)))
         (context (get-text-property header 'niwa-view-turn-context)))
    (when (and context (or (cadar gap) (plist-get context :window-turn)))
      (niwa-view-render--search-turn context start search string backward))))

(defun niwa-view-render--search-edge (backward)
  "Return (GAP START END) for the next range, going BACKWARD or forward."
  (when-let* ((pos (if backward
                       (save-excursion
                         (when-let* ((match (text-property-search-backward 'niwa-view-page-gap nil nil)))
                           (prop-match-beginning match)))
                     (text-property-not-all (point) (point-max) 'niwa-view-page-gap nil))))
    (list (get-text-property pos 'niwa-view-page-gap)
          (previous-single-property-change (1+ pos) 'niwa-view-page-gap nil (point-min))
          (next-single-property-change pos 'niwa-view-page-gap nil (point-max)))))

(defun niwa-view-render--search-cross (range backward)
  "Load the adjacent source page at RANGE, going BACKWARD or forward.
Resume at the newly loaded source, not a possibly unrelated separator."
  (let* ((gap (car range)) (target (if backward (cdr gap) (car gap)))
         (source (car target)) (pos (point-min)) found)
    (niwa-view-render--search-load (list target))
    (while (and (< pos (point-max)) (not found))
      (let* ((context (get-text-property pos 'niwa-view-turn-context))
             (turn (plist-get context :turn))
             (shift (niwa-view-render-source-shift (plist-get context :data)))
             (next (next-single-property-change pos 'niwa-view-turn-context nil (point-max))))
        (when (and turn (<= (+ shift (plist-get turn :start)) source) (< source (+ shift (plist-get turn :end))))
          (setq found (if backward next pos)))
        (setq pos next)))
    (when found (goto-char found))))

(defun niwa-view-render--page-search ()
  "Return an Isearch function that crosses unloaded ranges on demand."
  (let ((search (isearch-search-fun-default)))
    (lambda (string &optional bound noerror count)
      (if (or bound count (not (or niwa-view-render--pages niwa-view-render--bodies)))
          (funcall search string bound noerror count)
        (let ((backward (not isearch-forward)) (visited (make-hash-table :test #'equal)))
          (catch 'done
            (while-let ((range (niwa-view-render--search-edge backward)))
              (let* ((gap (cadr range)) (origin (point))
                     (limit (if backward (min origin (nth 2 range)) (max origin gap))))
                (when-let* ((found (funcall search string limit t)))
                  ;; A greedy regexp can already match a resident prefix.
                  ;; Only the canonical text determines where it ends.
                  (if (and isearch-regexp
                           (or (cadar (car range))
                               (plist-get (get-text-property gap 'niwa-view-turn-context) :window-turn))
                           (eq (get-text-property gap 'niwa-view-turn-id)
                               (get-text-property (match-beginning 0) 'niwa-view-turn-id)))
                      (goto-char origin)
                    (throw 'done found))))
              (when (gethash (car range) visited) (throw 'done nil))
              (puthash (car range) t visited)
              (pcase (niwa-view-render--search-run range search string backward)
                ('nil (niwa-view-render--search-cross range backward))
                ('miss nil)
                (limit (throw 'done (funcall search string limit noerror)))))
            (funcall search string nil noerror)))))))

(defun niwa-view-render--cache-current-p (data)
  "Return non-nil if DATA still has the indexed source revision."
  (and (eq data (plist-get niwa-view-render--pages :data))
       (eq (and (eq data niwa--data-buffer) (niwa-view-stream-in-flight-turn-start-position) t)
           (plist-get niwa-view-render--pages :live))
       (eql niwa-view-render-page-bytes (plist-get niwa-view-render--pages :budget))
       (eql (with-current-buffer data (buffer-modified-tick))
            (plist-get niwa-view-render--pages :tick))))

(declare-function niwa-view-render-sweep-bodies "niwa-view-tool-render" ())

(defun niwa-view-render-sweep-responses ()
  "Drop transformed text once no expanded slice of its response is visible."
  (when-let* ((runs (plist-get niwa-view-render--pages :transforms)))
    (let ((pos (point-min)) visible)
      (while (< pos (point-max))
        (when-let* ((key (get-text-property pos 'niwa-view-response-key))
                    ((not (get-text-property pos 'niwa-view-collapsed))))
          (push key visible))
        (setq pos (next-single-property-change pos 'niwa-view-response-key nil (point-max))))
      (dolist (run runs)
        (unless (memq (plist-get run :key) visible)
          (setf (plist-get run :clean) nil (plist-get run :text) nil (plist-get run :map) nil))))))

(defun niwa-view-render--capture-folds ()
  "Capture visible folds and retain choices for temporarily absent pages."
  (append (niwa-view-disclosure-capture-state (point-min) (niwa-view-transcript-tail))
          (niwa-view-disclosure-state-snapshot)))

(defun niwa-view-render--publish-pages (plan)
  "Adopt the page addresses and reader ranges of installed PLAN."
  (setq niwa-view-render--pages (plist-get plan :pages))
  (niwa-view-render--drop-parts niwa-view-render--pages)
  (niwa-view-render-sweep-bodies)
  (niwa-view-render-sweep-responses)
  (when niwa-view-render--pages
    (niwa-view-prepare-retain (plist-get plan :turns))
    (when (hash-table-p niwa-view--response-fontify-cache)
      (maphash (lambda (key _)
                 (unless (gethash key niwa-view-render--resident-responses)
                   (remhash key niwa-view--response-fontify-cache)))
               niwa-view--response-fontify-cache)
      (setq niwa-view--response-cache-entries (hash-table-count niwa-view--response-fontify-cache)))
    (let ((metadata (copy-sequence plan)))
      (setf (plist-get metadata :pages) nil (plist-get metadata :turns) nil
            (plist-get niwa-view-render--pages :readers) niwa-view-render--page-readers
            (plist-get niwa-view-render--pages :bodies)
            (seq-filter (lambda (address) (natnump (cadr address))) niwa-view-render--page-readers)
            (plist-get niwa-view-render--pages :plan) metadata))))

(defun niwa-view-render-page-cancel ()
  "Cancel a deferred page check on view teardown."
  (when niwa-view-render--page-timer
    (cancel-timer niwa-view-render--page-timer)
    (setq niwa-view-render--page-timer nil)))

(defun niwa-view-render-page-notify ()
  "Queue one viewport check after redisplay, without reading any source."
  (when (and (or niwa-view-render--pages niwa-view-render--bodies) (not niwa-view-render--page-timer))
    (setq niwa-view-render--page-timer
          (run-at-time 0 nil #'niwa-view-render-page-update (current-buffer)))))

(defun niwa-view-render-page-update (view)
  "Request the pages around VIEW's current readers after scroll or resize."
  (when (buffer-live-p view)
    (with-current-buffer view
      (niwa-view-render-page-cancel)
      (when (and (or niwa-view-render--pages niwa-view-render--bodies) (not isearch-mode) (not niwa-view-render--batch)
                 (not niwa-view-render--sealing) (not (niwa-view--unattended-p)))
        (let ((readers (niwa-view-render--reader-addresses)))
          (unless (and (or (not niwa-view-render--pages)
                           (and (niwa-view-render--cache-current-p (niwa-view-segments-display-buffer))
                                (let ((current (plist-get niwa-view-render--pages :demand))
                                      (next (niwa-view-render--page-demand niwa-view-render--pages readers)))
                                  (and (= (hash-table-count current) (hash-table-count next))
                                       (cl-loop for page being the hash-keys of next always (gethash page current))))))
                       (equal (seq-filter (lambda (address) (natnump (cadr address))) readers)
                              (plist-get niwa-view-render--pages :bodies)))
            (niwa-view-render-batched-full)))))))


;;
;;; Full re-render
(defun niwa-view--live-tail-rendered-position
    (live-tail limit &optional prefix-start prefix-end)
  "Return the position where LIVE-TAIL already appears before LIMIT.

Full rerenders may preserve an in-flight view tail when the data buffer
has not yet received a replacement assistant turn.  Some refresh paths
can lose the data-turn anchor while the same assistant text is already
renderable from the data buffer; in that case appending the preserved
tail would duplicate the visible transcript.  PREFIX-START restricts
stable-prefix matching to the latest rendered assistant turn, which
ends at PREFIX-END."
  (let* ((tail (string-trim
                (substring-no-properties (or live-tail ""))))
         (lines (and (not (string-empty-p tail))
                     (split-string tail "\n[ \t\n]*" t "[ \t]+")))
         (stable-lines
          (cl-loop for line in lines
                   unless (niwa-view--volatile-live-tail-line-p line)
                   collect line))
         (prefix-lines (cl-subseq stable-lines
                                  0 (min 2 (length stable-lines)))))
    (when lines
      (or (niwa-view--live-tail-lines-rendered-position lines limit)
          (when (and prefix-start prefix-end (cdr prefix-lines))
            (niwa-view--live-tail-lines-rendered-position
             prefix-lines prefix-end prefix-start))))))

(defun niwa-view--volatile-live-tail-line-p (line)
  "Return non-nil when LINE is too volatile for live-tail matching.
In-flight tool decorations never reach this check: they are stripped
before the tail is matched."
  (let ((trimmed (string-trim (or line ""))))
    (or (string-empty-p trimmed)
        (string-match-p "\\`[[:space:]]*… Thinking\\.\\.\\." trimmed)
        (string-match-p "\\`[[:space:]]*[✓✗●!›…]?[[:space:]]*Agent:"
                        trimmed))))

(defun niwa-view--live-tail-lines-rendered-position
    (lines limit &optional start)
  "Return position where literal LINES appear from START to LIMIT.
Blank gaps and indentation between lines are allowed."
  (when lines
    (cl-labels
        ((skip-gap ()
           (let (saw-newline)
             (while (and (< (point) limit)
                         (memq (char-after) '(?\s ?\t ?\n)))
               (when (eq (char-after) ?\n)
                 (setq saw-newline t))
               (forward-char 1))
             saw-newline))
         (looking-at-line-p (line)
           (let ((end (+ (point) (length line))))
             (and (<= end limit)
                  (equal line (buffer-substring-no-properties
                               (point) end))
                  (or (= end limit)
                      (eq (char-after end) ?\n))))))
      (let ((first (car lines))
            (rest (cdr lines)))
        (save-excursion
          (goto-char (or start (point-min)))
          (unless (bolp)
            (forward-line 1))
          (catch 'found
            (while (< (point) limit)
              (skip-chars-forward " \t" limit)
              (let ((candidate (point)))
                (save-excursion
                  (when (looking-at-line-p first)
                    (goto-char (+ (point) (length first)))
                    (catch 'mismatch
                      (dolist (line rest)
                        (unless (and (skip-gap)
                                     (looking-at-line-p line))
                          (throw 'mismatch nil))
                        (goto-char (+ (point) (length line))))
                      (throw 'found candidate)))))
              (forward-line 1))))))))

(defun niwa-view--compaction-header (&optional open)
  "Return the compaction row's header text.
A trailing marker says the row expands: `▸' collapsed, `▾' when OPEN."
  (propertize (concat "--- conversation compacted --- " (if open "▾" "▸"))
              'font-lock-face 'niwa-view-separator))

(defun niwa-view--insert-compaction-indicator
    (view-buf data-buf source &optional hook-audits)
  "Insert the compaction summary row into VIEW-BUF.
SOURCE is the summary's (START . END) range in DATA-BUF.  The row is a
source-backed disclosure, collapsed by default: expanding it shows the
summary the model received.  HOOK-AUDITS are audit records attached to it."
  (when (buffer-live-p view-buf)
    (with-current-buffer view-buf
      (save-excursion
        (goto-char (niwa-view-transcript-tail-marker))
        (let ((tail-type (marker-insertion-type (niwa-view-transcript-tail-marker))))
          (set-marker-insertion-type (niwa-view-transcript-tail-marker) t)
          (unwind-protect
              (let* ((source (niwa-view-disclosure-source-range
                              data-buf (car source) (cdr source)))
                     (saved (niwa-view-disclosure-state-entry
                             source 'compaction-summary))
                     (start (point)))
                (niwa-view--insert-rendered-tool
                 (list :header (niwa-view--compaction-header
                                (and saved (not (cdr saved))))
                       :vtype 'compaction-summary
                       :initially-collapsed-p t
                       :body-mode 'markdown-mode
                       ;; Only a remembered expansion needs the body now; a
                       ;; collapsed row costs nothing.
                       :body (and saved (not (cdr saved))
                                  (with-current-buffer data-buf
                                    (niwa-transcript-summary-body source)))
                       :hook-audits hook-audits)
                 source)
                (niwa-view-render-add-display-properties
                 start (point) 'compaction-summary))
            (set-marker-insertion-type (niwa-view-transcript-tail-marker) tail-type)))))))

(defun niwa-view-render--insert-summary (view data plan)
  "Insert the compaction row of PLAN's projection of DATA into VIEW.
A summary sealed into the first part shows once that part's first turn does."
  (if-let* ((summary (plist-get plan :summary-source)))
      (niwa-view--insert-compaction-indicator view data summary (plist-get plan :summary-audits))
    (when-let* ((turn (car (plist-get plan :turns)))
                (source (plist-get turn :data))
                (sealed (buffer-local-value 'niwa-view-render--summary source))
                ((eql (plist-get turn :start) (nth 2 sealed))))
      (niwa-view--insert-compaction-indicator view source (car sealed) (nth 1 sealed)))))

(defun niwa-view--summary-hook-audits (data-buf start end)
  "Return hook audit records stored in DATA-BUF summary START..END."
  (when (and data-buf (buffer-live-p data-buf) (< start end))
    (with-current-buffer data-buf
      (niwa-view--hook-audit-records-from-text
       (buffer-substring start end)))))

(defun niwa-view--full-rerender-reset
    (data-buf session-data-buf historical-p agent-transcript-p)
  "Reset the current view before projecting DATA-BUF.
SESSION-DATA-BUF supplies the live header.  HISTORICAL-P inserts the
historical banner.  AGENT-TRANSCRIPT-P selects the headerless layout."
  (unless agent-transcript-p
    (niwa-view--refresh-continuation-prompt data-buf historical-p))
  (niwa-view-render--invalidate-live-tail)
  (niwa-view--forget-tool-row-starts)
  (if agent-transcript-p
      (progn
        (niwa-view--debug-log
         'full-rerender-delete-transcript
         :region (niwa-view--debug-region (point-min) (point-max))
         :state (niwa-view--debug-state data-buf))
        (delete-region (point-min) (point-max))
        (goto-char (point-min)))
    (niwa-view--debug-log
     'full-rerender-delete-display
     :region (niwa-view--debug-region
              (point-min)
              (marker-position (niwa-view-transcript-tail-marker)))
     :state (niwa-view--debug-state data-buf))
    (delete-region (point-min) (niwa-view-transcript-tail-marker))
    (goto-char (point-min))
    (insert (niwa-view--header-string session-data-buf))
    (if historical-p
        (insert (niwa-view-segments-banner))
      (when-let* ((line (niwa-view-segments-chats-line)))
        (insert line))))
  (set-marker (niwa-view-transcript-tail-marker) (point))
  (when (markerp niwa-view--status-marker)
    (set-marker niwa-view--status-marker (point)))
  (when (markerp niwa-view--interaction-marker)
    (set-marker niwa-view--interaction-marker (point)))
  (niwa-view--debug-log
   'full-rerender-after-header
   :state (niwa-view--debug-state data-buf)))

(defun niwa-view-render--plan-bounds (data-buf view-buf)
  "Return DATA-BUF's source bounds and summary for VIEW-BUF.
Call after restoring properties.  This does not mutate the view."
  (with-current-buffer data-buf
    (let ((scan-start
           (niwa-transcript--skip-leading-properties-drawer (point-min)))
          summary-source)
      (when-let* ((transcript-start
                   (buffer-local-value 'niwa-view--transcript-start view-buf))
                  ((markerp transcript-start))
                  ((eq (marker-buffer transcript-start) data-buf)))
        (setq scan-start (max scan-start (marker-position transcript-start))))
      ;; Agents keep their task anchor ahead of the summary.  Discovery stays
      ;; in full-history preparation, never on the streaming/grouping path.
      (pcase-let ((`(,source . ,next)
                   (niwa-transcript-summary-source
                    scan-start
                    (buffer-local-value 'niwa-view--agent-transcript-p
                                        view-buf))))
        (setq summary-source source
              scan-start next))
      (let ((summary-audits
             (and summary-source
                  (niwa-view--summary-hook-audits
                   data-buf (car summary-source) (cdr summary-source)))))
        (list :start scan-start :end (point-max)
              :summary-source summary-source :summary-audits summary-audits)))))

(defun niwa-view-render--without-summary (segments summary-source)
  "Return SEGMENTS without the skipped SUMMARY-SOURCE range.
Leading root summaries are already outside the scan.  An agent summary can
overlap prompt or whitespace segments; retain their portions on either side."
  (if (or (not summary-source) (not segments)
          (<= (cdr summary-source) (cadar segments)))
      segments
    (cl-remove-if
     (lambda (segment) (eq (car segment) 'compaction-summary))
     (niwa-transcript--overlay-range
      segments (list 'compaction-summary
                     (car summary-source) (cdr summary-source))))))

(defun niwa-view-render--plan-finish
    (plan turns data-buf session-data-buf agent-transcript-p)
  "Add TURNS and variant metadata to PLAN without changing the view."
  (let* ((session (and (not agent-transcript-p)
                       (buffer-local-value 'niwa--session session-data-buf)))
         (fork-points
          (vconcat
           (when (and session (niwa-session-save-path session))
             (with-current-buffer data-buf
               (save-restriction
                 (narrow-to-region (or (plist-get plan :start) (point-min))
                                   (or (plist-get plan :end) (point-max)))
                 (niwa-session-artifacts-fork-point-spans data-buf))))))
         (variants
          (when (and session
                     (or (> (length fork-points) 0)
                         (plist-get (buffer-local-value 'niwa-selection-sealed data-buf) :parts))
                     (niwa-session-workspace session))
            ;; Settled buttons use the last live listing; activation enumerates
            ;; live instead of requiring a target round trip per rendered turn.
            (niwa-session-persistence-list-sessions
             (niwa-session-workspace session) 'cached))))
    (append plan (list :turns turns :session session :variants variants
                       :fork-points fork-points))))

(defun niwa-view--full-rerender-plan
    (data-buf session-data-buf view-buf agent-transcript-p)
  "Prepare DATA-BUF's canonical turns without changing VIEW-BUF.
SESSION-DATA-BUF supplies live session metadata.  AGENT-TRANSCRIPT-P selects
headerless agent history.  Return source limits, turns, summary and variants."
  (with-current-buffer data-buf
    (unless (niwa-view--running-agent-transcript-buffer-p)
      (niwa-transcript-restore-properties t))
    (let ((plan (niwa-view-render--plan-bounds data-buf view-buf)))
      (save-restriction
        (narrow-to-region (plist-get plan :start) (plist-get plan :end))
        (niwa-view-render--plan-finish
         plan (niwa-view--group-into-turns
               (niwa-view-render--without-summary
                (niwa-transcript-segments (point-min) (point-max))
                (plist-get plan :summary-source))
               data-buf)
         data-buf session-data-buf agent-transcript-p)))))

(defun niwa-view-render--plan-fontify-step (job)
  "Prepare one response's Markdown in JOB without projecting a partial turn.
Non-response segments are skipped in groups.  Completed output enters the
bounded persistent response cache as well as JOB's publication table."
  (if-let* ((fontify (plist-get job :fontify)))
      (when (niwa-view--markdown-fontify-job-step fontify 2048)
        (let ((key (plist-get job :fontify-key))
              (output (niwa-view--markdown-fontify-job-result fontify)))
          (let ((inhibit-quit t))
            (when (hash-table-p niwa-view--response-fontify-cache)
              (niwa-view--cache-put niwa-view--response-fontify-cache key output
                                      'niwa-view--response-cache-entries))
            (puthash key output (plist-get job :fontified))
            (niwa-view--markdown-fontify-job-cancel fontify)
            (setf (plist-get job :fontify) nil
                  (plist-get job :fontify-key) nil))))
    (let ((turns (plist-get job :fontify-turns))
          (segments (plist-get job :fontify-segments))
          (source (or (plist-get job :fontify-source) (plist-get job :data)))
          (count 0))
      (while (and (< count 24) (not (plist-get job :fontify))
                  (or segments turns))
        (unless segments
          (setq segments (plist-get (car turns) :segments)
                source (or (plist-get (car turns) :data) (plist-get job :data))
                turns (cdr turns)))
        (when-let* ((segment (pop segments))
                    ((eq (car segment) 'response))
                    ((not (nth 5 segment)))
                    ((and niwa-view-fontify-responses
                          (niwa-view--markdown-fontify-mode)))
                    (text (with-current-buffer source
                            (niwa-view-render-response-text segment)))
                    ((not (string-empty-p text))))
          (let ((key (list :response niwa-view-fontify-responses
                           (niwa-view--markdown-fontify-mode)
                           (niwa-view--render-cache-key text))))
            (unless (or (gethash key (plist-get job :fontified))
                        (and (hash-table-p niwa-view--response-fontify-cache)
                             (gethash key niwa-view--response-fontify-cache)))
              ;; Mode setup and private-buffer ownership transfer are atomic;
              ;; subsequent fontification is interruptible, including long lines.
              (let ((inhibit-quit t))
                (setf (plist-get job :fontify-key) key
                      (plist-get job :fontify)
                      (niwa-view--markdown-fontify-job-start text))))))
        (let ((inhibit-quit t))
          (setf (plist-get job :fontify-turns) turns
                (plist-get job :fontify-segments) segments
                (plist-get job :fontify-source) source))
        (setq count (1+ count)))
      (unless (or turns segments (plist-get job :fontify))
        (let ((states (niwa-view-disclosure-state-snapshot)))
          (let ((inhibit-quit t))
            (setf (plist-get job :tools-turns) (plist-get job :turns)
                  ;; Preparation reads remembered fold choices, not reader/composer
                  ;; anchors.  Any intervening view mutation invalidates its entries;
                  ;; publication still captures the reader's current state below.
                  (plist-get job :tool-state-tick) (buffer-modified-tick)
                  (plist-get job :tool-states) states
                  (plist-get job :prepare-stage) 'tools)))))))

(defun niwa-view-render--plan-tool-step (job)
  "Prepare a few settled tool entries in JOB without mutating the view.
The same cache is used when projecting the canonical run.  The source and
the reader's disclosure state are checked again before publication."
  (let ((turns (plist-get job :tools-turns))
        (segments (plist-get job :tools-segments))
        (source (plist-get job :tools-source))
        (data (plist-get job :data))
        (plan (plist-get job :plan))
        (count 0)
        (niwa-view--activity-entry-cache (plist-get job :tool-cache)))
    (while (and (< count 4) (or segments turns))
      (unless segments
        (setq source (plist-get (car turns) :data)
              segments
              (niwa-view-render--in-source
               (car turns) data plan
               (lambda (buffer)
                 (cl-remove-if-not
                  (lambda (segment)
                    (niwa-view--tool-activity-tool-segment-p segment buffer))
                  (niwa-view--merge-tool-hook-audit-segments
                   (plist-get (car turns) :segments) buffer))))
              turns (cdr turns))
        (let ((inhibit-quit t))
          (setf (plist-get job :tools-turns) turns
                (plist-get job :tools-segments) segments
                (plist-get job :tools-source) source)))
      (when-let* ((segment (car segments)))
        (niwa-view-render--in-source
         (list :data source) data plan
         (lambda (buffer)
           (with-current-buffer (plist-get job :view)
             (niwa-view--tool-segment-entry segment buffer))))
        ;; Commit each normalized entry independently.  An interrupted callback
        ;; may repeat the current entry, never the earlier entries in its group.
        (setq segments (cdr segments))
        (let ((inhibit-quit t))
          (setf (plist-get job :tools-segments) segments)))
      (setq count (1+ count)))
    (unless (or turns segments)
      (setf (plist-get job :prepare-stage) 'finish))))

(defun niwa-view-render--plan-step (job)
  "Advance JOB's canonical source preparation by one bounded stage.
Return non-nil when the complete plan is ready.  Until then the old view
remains intact; no unclassified placeholder can acquire a wrong prompt."
  (let ((data (plist-get job :data))
        (view (current-buffer))
        (stage (plist-get job :prepare-stage)))
    (pcase stage
      ('restore
       (with-current-buffer data
         (unless (niwa-view--running-agent-transcript-buffer-p)
           (niwa-transcript-restore-properties t))
         (setf (plist-get job :tick) (buffer-modified-tick)))
       (setf (plist-get job :prepare-stage) 'bounds))
      ('bounds
       (let* ((plan (niwa-view-render--plan-bounds data view))
              (scan (with-current-buffer data
                      (save-restriction
                        (narrow-to-region (plist-get plan :start) (plist-get plan :end))
                        (niwa-transcript-scan-start (point-min) (point-max))))))
         (let ((inhibit-quit t))
           (setf (plist-get job :plan) plan
                 (plist-get job :scan) scan
                 (plist-get job :prepare-stage) 'scan))))
      ('scan
       (when (with-current-buffer data
               (save-restriction
                 (narrow-to-region (plist-get (plist-get job :plan) :start)
                                   (plist-get (plist-get job :plan) :end))
                 (niwa-transcript-scan-step (plist-get job :scan))))
         (let ((inhibit-quit t))
           (setf (plist-get job :remaining)
                 (niwa-transcript-scan-result (plist-get job :scan))
                 (plist-get job :scan) nil
                 (plist-get job :prepare-stage) 'filter))))
      ('filter
       (let ((rest (plist-get job :remaining))
             (filtered (plist-get job :filtered-rev))
             (summary-source (plist-get (plist-get job :plan) :summary-source))
             (count 0))
         (while (and rest (< count 24))
           (if (and summary-source
                    (< (cadar rest) (cdr summary-source))
                    (> (caddar rest) (car summary-source)))
               (dolist (segment (niwa-view-render--without-summary
                                 (list (car rest)) summary-source))
                 (push segment filtered))
             (push (car rest) filtered))
           (setq rest (cdr rest) count (1+ count)))
         (let ((remaining (if rest rest (reverse filtered))))
           (let ((inhibit-quit t))
             (setf (plist-get job :remaining) remaining
                   (plist-get job :filtered-rev) (and rest filtered))
             (unless rest
               (setf (plist-get job :prepare-stage) 'group))))))
      ('group
       (let* ((rest (plist-get job :remaining))
              (chunk (cl-loop for seg in rest repeat 24 while seg collect seg))
              (remaining (nthcdr (length chunk) rest))
              (result (niwa-view--group-into-turns
                       chunk data (plist-get job :group-state) (car remaining))))
         (let ((inhibit-quit t))
           (setf (plist-get job :remaining) remaining)
           (if remaining
               (setf (plist-get job :group-state) result)
             (setf (plist-get job :turns) result
                   (plist-get job :group-state) nil
                   (plist-get job :prepare-stage) 'pages)))))
      ('pages
       (let* ((turns (plist-get job :turns))
              (pages (or (plist-get job :pages) (niwa-view-render--page-index data turns)))
              (readers (and (or pages niwa-view-render--bodies) (niwa-view-render--reader-addresses)))
              (selected (if pages (niwa-view-render--page-turns pages readers) turns)))
         (let ((inhibit-quit t))
           (setf (plist-get job :pages) pages (plist-get job :readers) readers
                 (plist-get job :turns) selected (plist-get job :fontify-turns) selected
                 (plist-get job :prepare-stage) 'fontify))))
      ('fontify
       (niwa-view-render--plan-fontify-step job))
      ('tools
       (niwa-view-render--plan-tool-step job))
      ('finish
       (let ((plan (niwa-view-render--plan-finish
                    (plist-get job :plan) (plist-get job :turns) data
                    (plist-get job :live-data) (plist-get job :agent))))
         (let ((inhibit-quit t))
           (setf (plist-get plan :pages) (plist-get job :pages)
                 (plist-get job :plan) plan
                 (plist-get job :turns) nil
                 (plist-get job :fontify-turns) nil
                 (plist-get job :fontify-segments) nil
                 (plist-get job :tools-turns) nil
                 (plist-get job :tools-segments) nil
                 (plist-get job :remaining) nil
                 (plist-get job :prepare-stage) 'done)))))
    (eq (plist-get job :prepare-stage) 'done)))

(defvar niwa-view-render--prepared-plan nil
  "Plan captured before the synchronous reset, while readers still have rows.")

(defun niwa-view-render--in-source (turn data plan function)
  "Call FUNCTION with TURN's source buffer, current and restricted.
DATA is restricted to PLAN's range; a sealed part keeps its own range
and fork points."
  (let* ((source (or (plist-get turn :data) data))
         (niwa-view--conversation-fork-points
          (if (eq source data) niwa-view--conversation-fork-points
            (buffer-local-value 'niwa-view-render--fork-points source))))
    (with-current-buffer source
      (save-restriction
        (when (eq source data)
          (narrow-to-region (plist-get plan :start) (plist-get plan :end)))
        (funcall function source)))))

(defun niwa-view--full-rerender-project
    (data-buf session-data-buf render-view-buf
              agent-transcript-p data-turn-start-pos saved-states)
  "Project DATA-BUF into its view and return the last-turn rendering state.
SESSION-DATA-BUF supplies live session metadata.  RENDER-VIEW-BUF is
the view when AGENT-TRANSCRIPT-P marks an agent transcript.
DATA-TURN-START-POS identifies the live turn.  SAVED-STATES restores
matching disclosure state."
  (let* ((niwa-view--markdown-resolved-mode
          (let ((niwa-view--markdown-resolved-mode 'unresolved))
            (niwa-view--markdown-fontify-mode)))
         (view-buf (if agent-transcript-p render-view-buf
                     (buffer-local-value 'niwa--view-buffer data-buf)))
         (plan (or niwa-view-render--prepared-plan
                   (niwa-view--full-rerender-plan
                    data-buf session-data-buf view-buf agent-transcript-p)))
         (niwa-view--conversation-variant-sessions (plist-get plan :variants))
         (niwa-view--conversation-fork-points (plist-get plan :fork-points))
         last-assistant-turn-start last-assistant-turn-end
         last-assistant-turn-data-start last-current-assistant-turn-start
         last-current-assistant-turn-data-start last-turn-role)
    (niwa-view-render--insert-summary view-buf data-buf plan)
    (with-current-buffer view-buf
      (dolist (turn (plist-get plan :turns))
        (setq last-turn-role (plist-get turn :role))
        (when (and (eq last-turn-role 'assistant) (not (plist-get turn :data)))
              (let ((view-turn-start
                     (copy-marker (niwa-view-transcript-tail-marker) nil)))
                (setq last-assistant-turn-start view-turn-start
                      last-assistant-turn-data-start (plist-get turn :start))
                (when (and data-turn-start-pos (plist-get turn :end)
                           (> (plist-get turn :end) data-turn-start-pos))
                  (setq last-current-assistant-turn-start view-turn-start
                        last-current-assistant-turn-data-start (plist-get turn :start)))))
        (niwa-view-render--in-source
         turn data-buf plan
         (lambda (source)
           (with-current-buffer view-buf
             (niwa-view--render-turn turn source t (plist-get plan :session)))))
        (when (and (eq last-turn-role 'assistant) (not (plist-get turn :data)))
          (setq last-assistant-turn-end
                (copy-marker (niwa-view-transcript-tail-marker) nil))))
      (when saved-states
        (niwa-view-disclosure-restore-state
         (point-min) (niwa-view-transcript-tail-marker) saved-states)))
    (list :view-buffer view-buf
          :last-assistant-turn-start last-assistant-turn-start
          :last-assistant-turn-end last-assistant-turn-end
          :last-assistant-turn-data-start last-assistant-turn-data-start
          :last-current-assistant-turn-start last-current-assistant-turn-start
          :last-current-assistant-turn-data-start last-current-assistant-turn-data-start
          :last-turn-role last-turn-role)))

(defconst niwa-view-render--gc-grace 5
  "Seconds a finished history job keeps deferring collection during typing.")

(defun niwa-view-render-cancel-batch ()
  "Cancel this view's pending full-history callbacks and release their markers."
  (when niwa-view-render--batch
    (when-let* ((timer (plist-get niwa-view-render--batch :timer)))
      (cancel-timer timer))
    (when-let* ((scan (plist-get niwa-view-render--batch :scan)))
      (niwa-transcript-scan-cancel scan))
    (when-let* ((fontify (plist-get niwa-view-render--batch :fontify)))
      (niwa-view--markdown-fontify-job-cancel fontify))
    (dolist (entry (plist-get niwa-view-render--batch :pending))
      (set-marker (nth 1 entry) nil)
      (set-marker (nth 2 entry) nil))
    (setf (plist-get niwa-view-render--batch :settled-until)
          (+ (float-time) niwa-view-render--gc-grace))
    (setq niwa-view-render--batch nil)))

(defun niwa-view-render--hold-gc (job)
  "Hold the busy collection threshold while this view runs batch JOB.
Collection waits for a pause in typing while the job runs and briefly
after it: a refresh allocates tens of megabytes, and one collection
landing in a callback was its slowest step.  A job parked on an
unattended view releases the hold, which would otherwise keep the
threshold raised and the maintenance timer waking each second until the
view is shown again; resuming takes it again."
  (let ((view (current-buffer)))
    (niwa--gc-hold
     job (lambda ()
           (or (and (buffer-live-p view)
                    (eq job (buffer-local-value
                             'niwa-view-render--batch view)))
               (< (float-time)
                  (or (plist-get job :settled-until) 0)))))))

(defun niwa-view-render-resume-batch ()
  "Resume this view's paused history work without scheduling duplicate callbacks."
  (when (and niwa-view-render--batch
             (or (eq (plist-get niwa-view-render--batch :phase) 'prepare)
                 (plist-get niwa-view-render--batch :pending))
             (not (niwa-view--unattended-p))
             (not (niwa--timer-pending-p
                   (plist-get niwa-view-render--batch :timer))))
    (niwa-view-render--hold-gc niwa-view-render--batch)
    (setf (plist-get niwa-view-render--batch :timer)
          (run-at-time 0.001 nil #'niwa-view-render--batch-step
                       (current-buffer) niwa-view-render--batch))))

(defun niwa-view-render--priority-turns (turns &optional anchors-only)
  "Return TURNS visible to the current view's readers.
With ANCHORS-ONLY, return only turns needed immediately to restore point,
selection and window starts, plus their governing prompts; other visible
turns may follow in callbacks."
  (let ((ranges (list (cons (point) (1+ (point))))) sources selected prompt)
    (when (and mark-active (mark))
      (push (cons (region-beginning) (1+ (region-end))) ranges))
    (dolist (window (niwa-view--windows 'geometry))
      ;; The response at the top is anchored, but its governing user turn
      ;; can be farther up.  Keep that header in the immediate projection.
      (when anchors-only
        (when-let* ((pinned (niwa-view--pinned-prompt window)))
          (push (cons (car pinned) (1+ (car pinned))) ranges)))
      (push (cons (window-start window)
                  (if anchors-only
                      (1+ (window-start window))
                    (or (window-end window) (window-start window)))) ranges)
      (push (cons (window-point window) (1+ (window-point window))) ranges))
    (dolist (range ranges)
      (let ((pos (max (point-min) (car range)))
            (end (min (point-max) (cdr range))))
        (while (< pos end)
          (when-let* ((source (get-text-property pos 'niwa-view-source))
                      ((consp source))
                      (start (niwa-view-disclosure-source-start source)))
            ;; Keep the whole range: a turn boundary written after this
            ;; rendering can move its start into the previous turn.
            (let ((end (if (markerp (cdr source))
                           (marker-position (cdr source))
                         (cdr source))))
              (push (cons start (if (and (integerp end) (> end start))
                                    end
                                  (1+ start)))
                    sources)))
          (setq pos (next-single-property-change pos 'niwa-view-source nil end)))))
    (dolist (turn turns)
      (when (and anchors-only (eq (plist-get turn :role) 'user))
        (setq prompt turn))
      (when (seq-some (lambda (source)
                       (and (< (plist-get turn :start) (cdr source))
                            (< (car source) (plist-get turn :end))))
                      sources)
        (when (and anchors-only prompt (not (eq prompt turn))
                   (not (memq prompt selected)))
          (push prompt selected))
        (push turn selected)))
    ;; A new view has no source anchors.  Its current conversation comes first.
    (or (nreverse selected)
        (if (and anchors-only prompt (not (eq prompt (car (last turns)))))
            (list prompt (car (last turns)))
          (last turns)))))

(defun niwa-view-render--batch-turn (job entry)
  "Replace JOB's placeholder ENTRY with its canonical rendered turn."
  (let* ((data (plist-get job :data))
         (plan (plist-get job :plan))
         (start (nth 1 entry))
         (end (nth 2 entry))
         (insertion (copy-marker start t))
         (niwa-view--render-insertion-marker insertion)
         (niwa-view--markdown-resolved-mode
          (if (plist-member job :markdown-mode)
              (plist-get job :markdown-mode)
            (niwa-view--markdown-fontify-mode)))
         (niwa-view--conversation-variant-sessions (plist-get plan :variants))
         (niwa-view--conversation-fork-points (plist-get plan :fork-points))
         (niwa-transcript--tool-block-index (plist-get job :index))
         (niwa-transcript-audit--decode-cache (plist-get job :audits))
         (niwa-view--activity-entry-cache (plist-get job :tool-cache))
         (view (current-buffer))
         (inhibit-read-only t))
    (unwind-protect
        (progn
          (set-marker-insertion-type start nil)
          (set-marker-insertion-type end t)
          (delete-region start end)
          (niwa-view-render--in-source
           (car entry) data plan
           (lambda (source)
             (with-current-buffer view
               (niwa-view--render-turn (car entry) source t (plist-get plan :session)))))
          (niwa-view-disclosure-restore-state
           start end (plist-get job :states)))
      (set-marker insertion nil)
      (set-marker-insertion-type start t)
      (set-marker-insertion-type end nil))))

(defun niwa-view-render--replace-turn (data plan turn pos)
  "Re-render TURN from DATA under PLAN in place of the rendered turn at POS.
PLAN supplies the source restriction, session and variants, as a turn
context does.  Preserve reader, composer and disclosure state.  Return
non-nil on success; nil leaves the old rendering in place."
  (let* ((bounds (save-excursion
                   (goto-char pos)
                   (niwa-view-disclosure-section-bounds
                    'niwa-view-turn-id)))
         (from (copy-marker (car bounds)))
         (to (copy-marker (cdr bounds)))
         (copy (copy-sequence turn))
         (job (list :data data :plan plan
                    :index (make-hash-table :test #'eq)
                    :audits (make-hash-table :test #'equal)
                    :states (niwa-view-disclosure-capture-state from to))))
    (setf (plist-get copy :render-id)
          (get-text-property pos 'niwa-view-turn-id))
    (unwind-protect
        (condition-case err
            (progn
              (niwa-view-call-preserving-user-view-state
               (lambda ()
                 (atomic-change-group
                   (niwa-view-render--batch-turn
                    job (list copy from to)))))
              t)
          (error
           (niwa-view--debug-log 'local-render-recovery :error err)
           nil))
      (set-marker from nil)
      (set-marker to nil))))

(defun niwa-view-render--replace-turns (data plan turns start end)
  "Re-render TURNS from DATA under PLAN in place of the view's START..END.
The region holds whole rendered turns and the live prompt blocks between
them; END may be the history boundary above the status zone, which stays
below the new text.  A fresh turn keeps the identity of the next rendered
turn with its role, so disclosure and reader state stay attached.  Return
non-nil on success; nil leaves the old rendering in place."
  (let* ((from (copy-marker start))
         (to (copy-marker end))
         (rendered (let ((pos start) found)
                     (while (< pos end)
                       (when-let* ((id (get-text-property pos 'niwa-view-turn-id))
                                   (context (get-text-property pos 'niwa-view-turn-context))
                                   ((not (eq id (cdar found)))))
                         (push (cons (plist-get (plist-get context :turn) :role) id)
                               found))
                       (setq pos (next-single-property-change
                                  pos 'niwa-view-turn-id nil end)))
                     (nreverse found)))
         (copies (mapcar (lambda (turn)
                           (let ((copy (copy-sequence turn)))
                             (when (and rendered
                                        (eq (caar rendered) (plist-get turn :role)))
                               (setf (plist-get copy :render-id) (cdr (pop rendered))))
                             copy))
                         turns))
         (job (list :data data :plan plan
                    :index (make-hash-table :test #'eq)
                    :audits (make-hash-table :test #'equal)
                    :states (niwa-view-disclosure-capture-state from to)))
         markers)
    (unwind-protect
        (condition-case err
            (progn
              (niwa-view-call-preserving-user-view-state
               (lambda ()
                 (niwa-view-render--with-boundaries-advancing
                   (atomic-change-group
                     (niwa-view-render--batch-turn job (list (car copies) from to))
                     (dolist (copy (cdr copies))
                       (let ((start (copy-marker to))
                             (end (copy-marker to)))
                         (setq markers (nconc (list start end) markers))
                         (niwa-view-render--batch-turn job (list copy start end))
                         (set-marker to end)))))))
              t)
          (error
           (niwa-view--debug-log 'local-render-recovery :error err)
           nil))
      (dolist (marker (nconc (list from to) markers))
        (set-marker marker nil)))))

(defun niwa-view-render--refresh-source (data start end)
  "Refresh the rendered turn containing DATA's START..END, if still current.
Return non-nil on success.  The caller already owns view mutation.  A source
change or missing context leaves the existing full-history fallback in charge."
  (when (and (buffer-live-p data)
             (eq data (niwa-view-segments-display-buffer)))
    (let ((pos (point-min))
          (limit (niwa-view-transcript-tail))
          (tick (with-current-buffer data (buffer-modified-tick))))
      (catch 'refreshed
        (while (< pos limit)
          (let* ((context (get-text-property pos 'niwa-view-turn-context))
                 (turn (or (plist-get context :window-turn) (plist-get context :turn))))
            (when (and (eq data (plist-get context :data))
                       (eql tick (plist-get context :tick))
                       (<= (plist-get turn :start) start end
                           (plist-get turn :end)))
              (throw 'refreshed
                     (niwa-view-render--replace-turn data context turn pos)))
            (setq pos (next-single-property-change
                       pos 'niwa-view-turn-context nil limit))))))))

(defun niwa-view-render--last-turn-position ()
  "Return the start of the last rendered turn before the composer, or nil."
  (car (last (niwa-view-render--last-turn-positions 1))))

(defun niwa-view-render--last-turn-positions (count)
  "Return the starts of up to COUNT last rendered turns, oldest first.
A local redraw can give part of a turn its own context; such runs belong
to the turn they share an identity with."
  (let ((pos (niwa-view-transcript-tail))
        found)
    (while (and pos (> pos (point-min))
                (or (< (length found) count)
                    ;; The oldest found turn may start farther up.
                    (eq (get-text-property (1- pos) 'niwa-view-turn-id)
                        (get-text-property (car found) 'niwa-view-turn-id))))
      (setq pos (previous-single-property-change
                 pos 'niwa-view-turn-context nil (point-min)))
      (when (get-text-property pos 'niwa-view-turn-context)
        (if (and found
                 (eq (get-text-property pos 'niwa-view-turn-id)
                     (get-text-property (car found) 'niwa-view-turn-id)))
            (setcar found pos)
          (push pos found))))
    found))

(defun niwa-view-render--recorded-turn-start (context)
  "Return the current data position where CONTEXT's turn starts.
Its source marker follows insertions earlier in the transcript; the
recorded integer is a fallback for contexts without one."
  (let ((marker (car-safe (plist-get context :source))))
    (if (and (markerp marker)
             (eq (marker-buffer marker) (plist-get context :data)))
        (marker-position marker)
      (plist-get (plist-get context :turn) :start))))

(defconst niwa-view-render--latest-turn-span 3
  "Most rendered turns a latest-turn refresh may look back over.
An engine can write context or bookkeeping at a turn boundary after the
view drew it: prompt context the SDK acknowledges late, the previous
reply's fork-point record, or the prompt text of a turn a background
message started.  The refresh redraws everything after the newest
rendered turn that DATA still regroups exactly, so the fresh tail may
hold up to twice this many turns.")

(defun niwa-view-render--latest-turn-candidate (data end base)
  "Return (CONTEXT . TURNS) to redraw after the rendered turn at BASE.
BASE's recorded source range must still hold exactly one turn of its role
when DATA regroups from its start through END, and must have kept its
recorded length, so nothing was written inside it.  A prompt written at the
start of a reply that a background message began comes first; the view
shows it as the live block above that reply.  TURNS are the fresh turns
after BASE's, ending with a reply; CONTEXT is BASE's turn context."
  (let* ((context (get-text-property base 'niwa-view-turn-context))
         (recorded (plist-get context :turn))
         (role (plist-get recorded :role))
         (limit (cdr-safe (plist-get context :source)))
         (from (niwa-view-render--recorded-turn-start context))
         (to (and (markerp limit) (eq (marker-buffer limit) data)
                  (marker-position limit))))
    (when (and (eq data (plist-get context :data))
               from to (<= from to end)
               (eql (- to from) (- (plist-get recorded :end)
                                   (plist-get recorded :start))))
      (let* ((all (with-current-buffer data
                    (save-restriction
                      (narrow-to-region (plist-get context :start) end)
                      (niwa-view--group-into-turns
                       (niwa-transcript-segments from end)
                       data))))
             (own (if (and (eq role 'assistant)
                           (eq 'user (plist-get (car all) :role)))
                      (cdr all)
                    all))
             (turns (cdr own)))
        (when (and (eql (plist-get (car all) :start) from)
                   (eq (plist-get (car own) :role) role)
                   (eql (plist-get (car own) :end) to)
                   turns
                   (eq 'assistant (plist-get (car (last turns)) :role))
                   (<= (length turns) (* 2 niwa-view-render--latest-turn-span)))
          (cons context turns))))))

(defun niwa-view-render--summary-row-current-p (data summary end)
  "Return non-nil when the view's compaction row before END still fits SUMMARY.
SUMMARY is the plan's (START . END) summary range in DATA.  A collapsed row
without hook audits shows only its header, which no summary text changes.
An expanded body or an audit row can be stale once text is written into the
summary, and only a full projection redraws the row."
  (when-let* ((summary)
              (row (text-property-any (niwa-view--after-header-position) end
                                      'niwa-view-type 'compaction-summary)))
    (and (get-text-property row 'niwa-view-collapsed)
         (not (text-property-any row end 'niwa-view-type 'hook-audit))
         (null (niwa-view--summary-hook-audits
                data
                (if (markerp (car summary)) (marker-position (car summary)) (car summary))
                (if (markerp (cdr summary)) (marker-position (cdr summary)) (cdr summary)))))))

(defun niwa-view-render--first-turn-candidate (data end first)
  "Return (START CONTEXT . TURNS) to redraw from the rendered turn at FIRST.
FIRST is the oldest rendered turn and no rendered turn precedes it: a new
or compacted conversation whose prompts the view echoed live.  DATA must
still regroup, from where a full projection starts through END, into at
most one prompt and then a turn of FIRST's role starting where FIRST's
recorded start lies, or after it when that start fell inside the prompt.
A recorded start before the projected turns counts as their start while
FIRST's recorded range still reaches past it and the compaction row above
FIRST still shows the current summary's range.
TURNS are those turns, ending with a reply; START
is where the view shows the first of them: FIRST's own start, or the
prompt's live echo below the header and any compaction row.  CONTEXT is
FIRST's turn context."
  (let* ((context (get-text-property first 'niwa-view-turn-context))
         (role (plist-get (plist-get context :turn) :role))
         ;; Inherited history, the properties drawer and a compaction
         ;; summary lie before the projected turns.
         (bounds (niwa-view-render--plan-bounds data (current-buffer)))
         (scan-start (plist-get bounds :start))
         (section (car (save-excursion
                         (goto-char first)
                         (niwa-view-disclosure-section-bounds 'niwa-view-turn-id))))
         (from (let ((recorded (niwa-view-render--recorded-turn-start context))
                     (to (cdr-safe (plist-get context :source))))
                 (when (and (markerp to) (eq (marker-buffer to) data))
                   (setq to (marker-position to)))
                 ;; Text written at FIRST's start, such as the end of a
                 ;; rewritten compaction summary, leaves its marker in
                 ;; history a full projection skips.
                 (if (and recorded scan-start (< recorded scan-start))
                     (and (integerp to) (< scan-start to) scan-start)
                   recorded))))
    (when (and (eq data (plist-get context :data))
               from scan-start (<= scan-start from end)
               ;; The redraw never redraws the compaction row above it.
               (or (null (plist-get bounds :summary-source))
                   (niwa-view-render--summary-row-current-p
                    data (plist-get bounds :summary-source) section)))
      (let* ((all (with-current-buffer data
                    (save-restriction
                      (narrow-to-region scan-start end)
                      (niwa-view--group-into-turns
                       (niwa-transcript-segments (point-min) end)
                       data))))
             (own (seq-drop-while (lambda (turn) (< (plist-get turn :start) from))
                                  all))
             (prompts (- (length all) (length own)))
             (start (pcase prompts
                      (0 section)
                      ;; The prompt's live echo precedes FIRST; rows above
                      ;; it, such as a compaction's, are not turns and stay.
                      (1 (let* ((head (niwa-view--after-header-position))
                                (echo (and (< head section)
                                           (text-property-any
                                            head section 'niwa-view-type 'user))))
                           (and echo
                                (eq 'user (plist-get (car all) :role))
                                (not (text-property-not-all
                                      head section 'niwa-view-turn-id nil))
                                echo))))))
        (when (and start
                   (or (eql (plist-get (car own) :start) from)
                       ;; An engine can write display records at the end of
                       ;; the prompt, where the reply's start was recorded.
                       ;; The redraw starts at the prompt's echo, so it
                       ;; covers that text too.
                       (and (= prompts 1)
                            (< from (plist-get (car own) :start))))
                   (eq (plist-get (car own) :role) role)
                   (eq 'assistant (plist-get (car (last all)) :role))
                   (<= (length all) (* 2 niwa-view-render--latest-turn-span)))
          (cons start (cons context all)))))))

(defun niwa-view-render--latest-turn-match (data end)
  "Return (START CONTEXT . TURNS) to redraw the view's tail from DATA, or nil.
START is the view position where the redraw begins: the end of the newest
rendered turn that DATA still regroups exactly through END, at most
`niwa-view-render--latest-turn-span' turns back, trying the closest
first; see `niwa-view-render--latest-turn-candidate'.  When no rendered
turn precedes the oldest one found, START can instead be that turn's own
start; see `niwa-view-render--first-turn-candidate'."
  (let* ((found (nreverse (niwa-view-render--last-turn-positions
                           (1+ niwa-view-render--latest-turn-span))))
         (positions found)
         match)
    (when-let* ((newest (car positions))
                (context (get-text-property newest 'niwa-view-turn-context))
                ((eq 'assistant (plist-get (plist-get context :turn) :role))))
      (while (and (not match) (setq positions (cdr positions)))
        (when-let* ((candidate (niwa-view-render--latest-turn-candidate
                                data end (car positions))))
          (setq match (cons (cdr (save-excursion
                                   (goto-char (car positions))
                                   (niwa-view-disclosure-section-bounds
                                    'niwa-view-turn-id)))
                            candidate))))
      (when-let* (((not match))
                  ((< (length found) (1+ niwa-view-render--latest-turn-span)))
                  (first (car (last found))))
        (setq match (niwa-view-render--first-turn-candidate data end first))))
    match))

(defun niwa-view-render--refresh-latest-turn-now (data)
  "Re-render DATA's newest assistant turn, and any drifted turns before it.
Return non-nil when the view is current afterwards; nil asks for a full
projection.  The caller owns view mutation."
  (cond
   ((not (buffer-live-p data)) t)
   ;; An archived segment is on display: the live turn is not rendered.
   ((not (eq data (niwa-view-segments-display-buffer))) t)
   ;; Settlement changes page boundaries, including the first time a
   ;; streamed response takes this transcript over the page budget.
   ((or niwa-view-render--pages (niwa-view-render--oversize-p data)
        (niwa-view-stream-in-flight-turn-start-position)) nil)
   (t
    (when-let* ((end (with-current-buffer data (point-max)))
                (match (niwa-view-render--latest-turn-match data end))
                ;; The status zone starts where history ends; a boundary
                ;; above the newest turn would cut into history.
                (history-end
                 (if (and (markerp niwa-view--status-marker)
                          (eq (marker-buffer niwa-view--status-marker)
                              (current-buffer)))
                     (marker-position niwa-view--status-marker)
                   (niwa-view--history-tail-position)))
                ((<= (car match)
                     (cdr (save-excursion
                            (goto-char (niwa-view-render--last-turn-position))
                            (niwa-view-disclosure-section-bounds
                             'niwa-view-turn-id)))
                     history-end)))
      (let* ((plan (copy-sequence (cadr match)))
             (metadata (niwa-view-render--plan-finish
                        nil nil data niwa--data-buffer
                        niwa-view--agent-transcript-p)))
        (setf (plist-get plan :end) end
              (plist-get plan :variants) (plist-get metadata :variants)
              (plist-get plan :fork-points) (plist-get metadata :fork-points))
        (niwa-view-render--replace-turns
         data plan (cddr match) (car match) history-end))))))

(defun niwa-view-render-refresh-latest-turn (data)
  "Re-render the newest assistant turn after settlement appended to DATA.
Saving a settled turn appends its durable fork-point record after the
response, outside the coordinates that turn was rendered with.  Render
that turn again, with any recent turns whose boundaries drifted, instead
of rebuilding history.  When the view's tail cannot be matched to DATA's,
schedule a full projection instead."
  ;; A pending history job revalidates the source tick and restarts by
  ;; itself.  Entering the writer queue would force it to finish now.
  (unless niwa-view-render--batch
    (niwa-view-render-mutate
     'latest-turn
     (lambda ()
       (unless (niwa-view-render--refresh-latest-turn-now data)
         (niwa-view-rerender (current-buffer)))))))

(defun niwa-view-render--batch-step (view job)
  "Advance one preparation stage or project one turn of JOB in VIEW."
  (when (buffer-live-p view)
    (with-current-buffer view
      (when (eq job niwa-view-render--batch)
        (when-let* ((timer (plist-get job :timer))) (cancel-timer timer))
        (setf (plist-get job :timer) nil)
        (niwa-view-render-mutate
         'full-batch
         (lambda ()
           (let ((niwa-view--markdown-resolved-mode (plist-get job :markdown-mode))
                 (niwa-view-prepare-enabled t)
                 (niwa-view--tool-cache-used (plist-get job :cache-used)))
             ;; Timers can fire inside a yielding writer.  Validate and consume
             ;; the job only after acquiring ownership, never when merely queued.
             (when (eq job niwa-view-render--batch)
               (let ((data (plist-get job :data)))
		 (cond
                  ((not (buffer-live-p data)) (niwa-view-render-cancel-batch))
                  ((niwa-view--unattended-p) (niwa--gc-release job))
                  ((niwa-transport-busy-p (buffer-local-value 'default-directory data))
                   (setf (plist-get job :timer)
			 (run-at-time 0.1 nil #'niwa-view-render--batch-step view job)))
                  ((or (not (eq data (niwa-view-segments-display-buffer)))
                       (not (= (plist-get job :tick)
                               (with-current-buffer data (buffer-modified-tick)))))
                   (niwa-view-render--start-batch))
                  ((eq (plist-get job :phase) 'prepare)
                   (condition-case err
                       (let ((niwa-transcript--tool-block-index
                              (plist-get job :index))
                             (niwa-transcript-audit--decode-cache
                              (plist-get job :audits)))
                         (pcase
                             (let ((niwa-view--tool-cache-used
                                    (plist-get job :prepared-cache-used)))
                               ;; Tag normal completion: `while-no-input' returns
                               ;; t on input abort; ordinary quit returns nil or
                               ;; propagates when the caller permits quitting.
                               ;; Only one pure preparation unit is cancellable.
                               (if (eq (plist-get job :prepare-stage) 'restore)
                                   (if (niwa-view-render--plan-step job)
                                       'ready 'pending)
                                 (while-no-input
                                   (if (niwa-view-render--plan-step job)
                                       'ready 'pending))))
                           ('ready
                            (if (and (eq job niwa-view-render--batch)
                                     (eql (plist-get job :tick) (with-current-buffer data (buffer-modified-tick)))
                                     (or (not (or (plist-get job :pages) niwa-view-render--bodies))
                                         (equal (plist-get job :readers) (niwa-view-render--reader-addresses))))
                                (niwa-view-render--install-batch job)
                              (when (eq job niwa-view-render--batch)
                                (niwa-view-render--start-batch))))
                           ('nil (niwa-view-render-cancel-batch))
                           (_ (niwa-view-render-resume-batch))))
                     (quit
                      (niwa-view-render-cancel-batch)
                      (signal 'quit nil))
                     (error
                      (niwa-view-render-cancel-batch)
                      (niwa-view--debug-log 'batch-prepare-recovery :error err)
                      (niwa-view-render--full-now))))
                  (t
                   (condition-case err
                       (let ((niwa-view-render--prepared-responses
                              (plist-get job :fontified)))
                         (niwa-view-call-preserving-user-view-state
                          (lambda ()
                            (atomic-change-group
                              (niwa-view-render--batch-turn
                               job (car (plist-get job :pending)))))))
                     (error
                      (niwa-view-render-cancel-batch)
                      (niwa-view--debug-log 'batch-render-recovery :error err)
                      (niwa-view-render--full-now)))
                   (when (eq job niwa-view-render--batch)
                     (let ((entry (pop (plist-get job :pending))))
                       (set-marker (nth 1 entry) nil)
                       (set-marker (nth 2 entry) nil))
                     (if (plist-get job :pending)
			 (niwa-view-render-resume-batch)
                       (niwa-view--sweep-tool-rendering-cache
                        (plist-get job :cache-used))
                       (niwa-view-render-cancel-batch))))))))))))))

(defun niwa-view-render-batched-full ()
  "Rebuild history around its readers, then fill remaining turns in callbacks."
  (niwa-view-render-mutate
   'full (lambda ()
           (let ((niwa-view-prepare-enabled t))
             (niwa-view-render--start-batch)))))

(defun niwa-view-render--start-batch ()
  "Start a resumable settled-history projection with mutation ownership held.
In-flight streaming retains synchronous reconciliation of view-only live text."
  (niwa-view-render-cancel-batch)
  (if (niwa-view-stream-in-flight-turn-start-position)
      (niwa-view-render--full-now)
    (let* ((data (niwa-view-segments-display-buffer))
           (job (list :data data :view (current-buffer)
                      :markdown-mode
                      (let ((niwa-view--markdown-resolved-mode 'unresolved))
                        (niwa-view--markdown-fontify-mode))
                      :live-data niwa--data-buffer
                      :agent niwa-view--agent-transcript-p
                      :started (float-time) :phase 'prepare
                      :prepare-stage 'restore :scan nil :remaining nil
                      :filtered-rev nil :group-state nil :turns nil
                      :fontify-turns nil :fontify-segments nil
                      :fontify nil :fontify-key nil
                      :fontified (make-hash-table :test #'equal)
                      :tools-turns nil :tools-segments nil :tool-state-tick nil
                      :tool-states nil
                      :tool-cache (make-hash-table :test #'equal)
                      :prepared-cache-used (make-hash-table :test #'equal)
                      :cache-used (make-hash-table :test #'equal)
                      :plan nil :pages nil :readers nil :states nil :pending nil :timer nil
                      :settled-until nil
                      :tick (with-current-buffer data (buffer-modified-tick))
                      :index (make-hash-table :test #'eq)
                      :audits (make-hash-table :test #'equal))))
      (when (niwa-view-render--cache-current-p data)
        (setf (plist-get job :pages) (niwa-view-render--stage-pages niwa-view-render--pages)
              (plist-get job :plan) (niwa-view-render--plan-bounds data (current-buffer))
              (plist-get job :prepare-stage) 'pages))
      (setq niwa-view-render--batch job)
      (niwa-view-render-resume-batch))))

(defun niwa-view-render--install-batch (job)
  "Publish JOB's prepared history with reader state captured now.
Until the complete plan is ready, keep the previous view in place."
  (let* ((view (current-buffer))
         (data (plist-get job :data))
         (live-data (plist-get job :live-data))
         (historical (not (eq data live-data)))
         (agent (plist-get job :agent))
         (started (plist-get job :started))
         (plan (plist-get job :plan))
         (interaction-visits (niwa-view--interaction-focused-visits))
         (niwa-view-render--resident-responses (and (plist-get plan :pages) (make-hash-table :test #'equal)))
         (niwa-view-render--page-readers (plist-get job :readers))
         (niwa-view-render--prepared-responses (plist-get job :fontified))
         (niwa-transcript--tool-block-index (plist-get job :index))
         (niwa-transcript-audit--decode-cache (plist-get job :audits))
         ;; Everything a reader can see renders now.  A visible placeholder
         ;; would be drawn and then replaced, moving text the reader is on.
         (immediate (append (niwa-view-render--priority-turns
                             (plist-get plan :turns))
                            (niwa-view-render--priority-turns
                             (plist-get plan :turns) t)))
           (states (niwa-view-render--capture-folds))
           installed)
      ;; The projection removes running rows; their next live render
      ;; restores the phase they displayed.
      (when (and (not historical) niwa-view--pending-tool-calls)
        (setq niwa-view--carried-tool-samples
              (niwa-view--snapshot-tool-animation-targets)))
      ;; A reader can move onto any pending response before its callback.
      ;; Project chat prompts now so each such response has a real header
      ;; above it, with both a preview and a click target.  Keep the costly
      ;; assistant turns deferred.
      (unless agent
        (dolist (turn (plist-get plan :turns))
          (when (eq (plist-get turn :role) 'user)
            (push turn immediate))))
      (when (plist-get plan :pages)
        (setq immediate (plist-get plan :turns)))
      (setf (plist-get job :states) states)
      (if (and (eql (buffer-modified-tick) (plist-get job :tool-state-tick))
                   ;; The fresh capture above can itself remember choices that
                   ;; preparation had not seen, without modifying view text.
                   (equal (niwa-view-disclosure-state-snapshot)
                          (plist-get job :tool-states)))
          ;; Normalized entry hits bypass the rendering cache lookup.  Accept
          ;; their dependency keys only at publication, never on an input abort.
          (maphash (lambda (key _) (puthash key t (plist-get job :cache-used)))
                   (plist-get job :prepared-cache-used))
        (clrhash (plist-get job :tool-cache)))
      (unwind-protect
          (progn
            (niwa-view-call-preserving-user-view-state
             (lambda ()
               (atomic-change-group
                 (let ((inhibit-read-only t))
                   (niwa-view--full-rerender-reset data live-data historical agent)
                   (niwa-view-render--insert-summary view data plan)
                   (dolist (turn (plist-get plan :turns))
                     (goto-char (niwa-view-transcript-tail-marker))
                     (let ((start (copy-marker (point) nil)))
                       (niwa-view-render--with-boundaries-advancing
                         (insert (propertize
                                  "Loading conversation turn...\n"
                                  'read-only t
                                  'niwa-view-type 'history-pending
                                  'niwa-view-turn-id (make-symbol "pending-turn")
                                  'niwa-view-source
                                  (niwa-view-disclosure-source-range
                                   data (plist-get turn :start) (plist-get turn :end)))))
                       (set-marker-insertion-type start t)
                       (push (list turn start (copy-marker (point) nil))
                             (plist-get job :pending))))
                   (setf (plist-get job :pending) (nreverse (plist-get job :pending)))
                   (dolist (entry (plist-get job :pending))
                     (when (memq (car entry) immediate)
                       (niwa-view-render--batch-turn job entry)
                       (set-marker (nth 1 entry) nil)
                       (set-marker (nth 2 entry) nil)))
                   (setf (plist-get job :pending)
                         (cl-remove-if (lambda (entry) (memq (car entry) immediate))
                                       (plist-get job :pending)))
                   (niwa-view--full-rerender-finish
                    data live-data
                    (list :view-buffer view
                          :interaction-visits interaction-visits)
                    historical
                    started)))))
            (niwa-view-render--publish-pages plan)
            (setf (plist-get job :phase) 'project)
            (if (plist-get job :pending)
                (niwa-view-render-resume-batch)
              (niwa-view--sweep-tool-rendering-cache (plist-get job :cache-used))
              (niwa-view-render-cancel-batch))
            (setq installed t))
        (unless installed (niwa-view-render-cancel-batch)))))

(defun niwa-view--reanchor-data-turn-start (data-buf position)
  "Point `niwa-view--data-turn-start' at POSITION in DATA-BUF.
Call from the view buffer.  POSITION nil leaves the marker untouched."
  (when position
    (when (markerp niwa-view--data-turn-start)
      (set-marker niwa-view--data-turn-start nil))
    (setq niwa-view--data-turn-start
          (with-current-buffer data-buf
            (copy-marker position nil)))))

(defun niwa-view--full-rerender-reanchor
    (data-buf rendering in-flight-was data-turn-start-pos preserved-live-tail)
  "Recover the live-turn anchor after projecting DATA-BUF.
RENDERING is the projection state.  IN-FLIGHT-WAS enables recovery.
DATA-TURN-START-POS identifies the active data turn, and
PRESERVED-LIVE-TAIL contains any view-only streamed text."
  (when in-flight-was
    (let ((view-buf (plist-get rendering :view-buffer))
          (last-assistant
           (plist-get rendering :last-assistant-turn-start))
          (last-assistant-end
           (plist-get rendering :last-assistant-turn-end))
          (last-current-assistant
           (plist-get rendering :last-current-assistant-turn-start))
          (last-role (plist-get rendering :last-turn-role)))
      (with-current-buffer view-buf
        (let ((tail-start
               (and preserved-live-tail
                    (niwa-view--live-tail-rendered-position
                     preserved-live-tail (niwa-view-transcript-tail-marker)
                     last-assistant last-assistant-end))))
          (cond
           (last-current-assistant
            (niwa-view--debug-log
             'full-rerender-reanchor
             :decision 'current-assistant
             :last-turn-role last-role
             :last-assistant-turn-start last-assistant
             :last-current-assistant-turn-start last-current-assistant
             :data-turn-start data-turn-start-pos
             :state (niwa-view--debug-state data-buf))
            (niwa-view-stream-set-in-flight-turn-start
             last-current-assistant)
            (niwa-view--reanchor-data-turn-start
             data-buf
             (plist-get rendering :last-current-assistant-turn-data-start)))
           ((and (not data-turn-start-pos)
                 (eq last-role 'assistant)
                 last-assistant)
            (niwa-view--debug-log
             'full-rerender-reanchor
             :decision 'last-assistant
             :last-turn-role last-role
             :last-assistant-turn-start last-assistant
             :state (niwa-view--debug-state data-buf))
            (niwa-view-stream-set-in-flight-turn-start last-assistant)
            (niwa-view--reanchor-data-turn-start
             data-buf
             (plist-get rendering :last-assistant-turn-data-start)))
           (tail-start
            (niwa-view--debug-log
             'full-rerender-reanchor
             :decision 'existing-live-tail
             :last-turn-role last-role
             :tail-start tail-start
             :state (niwa-view--debug-state data-buf))
            (niwa-view-stream-set-in-flight-turn-start tail-start))
           (preserved-live-tail
            (goto-char (niwa-view-transcript-tail-marker))
            (niwa-view-render--with-boundaries-advancing
              (let ((tail-start (point)))
                (insert preserved-live-tail)
                (niwa-view--debug-log
                 'full-rerender-reanchor
                 :decision 'preserved-live-tail
                 :last-turn-role last-role
                 :tail-start tail-start
                 :state (niwa-view--debug-state data-buf))
                (niwa-view-stream-set-in-flight-turn-start tail-start))))
           (t
            (niwa-view--debug-log
             'full-rerender-reanchor
             :decision 'prompt-boundary
             :last-turn-role last-role
             :state (niwa-view--debug-state data-buf))
            (niwa-view-stream-set-in-flight-turn-start
             (niwa-view-transcript-tail-marker))))
          ;; The projection just rendered everything up to the data
          ;; buffer's end as settled history.  When no assistant turn
          ;; anchored the data marker above, park it at that end so the
          ;; next incremental render extracts only content that arrives
          ;; later, instead of re-rendering from a stale position -- a
          ;; whole-buffer rewrite (compaction, segment rotation)
          ;; collapses the old marker to `point-min', which made every
          ;; incremental render re-render the entire transcript.
          (unless (or last-current-assistant
                      (and (not data-turn-start-pos)
                           (eq last-role 'assistant)
                           last-assistant))
            (niwa-view--reanchor-data-turn-start
             data-buf
             (with-current-buffer data-buf (point-max)))))))))

(defun niwa-view--full-rerender-finish
    (data-buf live-data-buf rendering historical-p start-time)
  "Rebuild live chrome after projecting DATA-BUF.
LIVE-DATA-BUF owns live status.  RENDERING identifies the view.
HISTORICAL-P suppresses live-only rows.  START-TIME is for diagnostics.
The projection drew settled history only; in-flight tool calls return
with a live render of the turn.  Under a projection writer that render
queues behind it and runs before redisplay, so the running rows never
disappear from the screen; otherwise it waits for the next boundary render."
  (with-current-buffer (plist-get rendering :view-buffer)
    (when (and (not historical-p) niwa-view--pending-tool-calls)
      (if (and niwa-view-render--owner
               (niwa-view-stream-in-flight-turn-start-position)
               (markerp niwa-view--data-turn-start))
          (niwa-view-render-live-update live-data-buf)
        (niwa-view--schedule-tool-boundary-render live-data-buf)))
    (unless niwa-view--agent-transcript-p
      (niwa-view-refresh-input-prompt)
      ;; Reset removed these zones too.  Materialize them under the current
      ;; writer so its preservation wrapper can resolve their reader anchors;
      ;; queued redraws would run only after those anchors were restored.
      (niwa-view--render-status-now live-data-buf)
      (niwa-view--interaction-rebuild
       t (plist-get rendering :interaction-visits))
      (niwa-view--ensure-request-progress live-data-buf)
      (when (fboundp 'niwa-note-frame-refresh)
        (niwa-note-frame-refresh)))
    (niwa-view--debug-log
     'full-rerender-after-render
     :last-assistant-turn-start
     (plist-get rendering :last-assistant-turn-start)
     :last-current-assistant-turn-start
     (plist-get rendering :last-current-assistant-turn-start)
     :elapsed (- (float-time) start-time)
     :state (niwa-view--debug-state data-buf))))

(defun niwa-view--full-rerender (&optional transcript-buffer source-changed-p)
  "Rebuild the projection, coalescing nested requests for its current source.
TRANSCRIPT-BUFFER selects the transcript; SOURCE-CHANGED-P drops old fold state."
  (niwa-view-render-mutate
   'full
   (lambda ()
     (niwa-view-render--full-now transcript-buffer source-changed-p))
   source-changed-p))

(declare-function niwa-view--capture-window-restoration "niwa-view-viewport"
                  (positions-preserved region follow-output))

(defun niwa-view-render-sealing (data)
  "Return a function that rebases DATA's view once its prefix is sealed, or nil.
Call this before the prefix leaves DATA: the view's source markers there
collapse with it.  Sealing moves every displayed coordinate by the change
of DATA's origin, so the rebase renders the readers' captured addresses
and restores point and window starts moved by that change.  A rolled-back
seal moves nothing and still repairs the collapsed markers.
Reader updates pause until the rebase renders; call the function with
non-nil ABORT instead when the prefix never left DATA."
  (when-let* ((view (buffer-local-value 'niwa--view-buffer data))
              ((buffer-live-p view))
              ((with-current-buffer view (eq (niwa-view-segments-display-buffer) data))))
    (let ((origin (niwa-view-render-origin data))
          (readers (with-current-buffer view (niwa-view-render--reader-addresses)))
          (restore (with-current-buffer view (niwa-view--capture-window-restoration nil nil nil))))
      (with-current-buffer view (setq niwa-view-render--sealing t))
      (lambda (&optional abort)
        ;; The seal's outcome stands whatever the view does.
        (with-demoted-errors "Rebasing the view after a seal: %S"
         (when (buffer-live-p view)
          (with-current-buffer view
           (if abort (setq niwa-view-render--sealing nil)
            (niwa-view-render-mutate
             'full
             (lambda ()
               (setq niwa-view-render--sealing nil)
               (let ((delta (- (niwa-view-render-origin data) origin)))
                 (unwind-protect
                     (let ((niwa-view-render--search-pages
                            (mapcar (lambda (address)
                                      (if (eq (cadr address) 'through)
                                          (list (+ (car address) delta) 'through (+ (nth 2 address) delta))
                                        (cons (+ (car address) delta) (cdr address))))
                                    readers)))
                       (niwa-view-render--full-now))
                   (funcall restore delta)))))))))))))

(defun niwa-view-render--full-now (&optional transcript-buffer source-changed-p)
  "Re-render the view from TRANSCRIPT-BUFFER or its displayed transcript.
Wipe all rendered content and re-render from scratch.  Used after
compaction, session resume, or manual refresh.

When SOURCE-CHANGED-P is non-nil, do not carry disclosure state from the
previously projected transcript into this render.

Preserves the active composer, live window state, and an in-flight
assistant anchor while rebuilding the transcript projection and live
view chrome."
  (unless niwa--data-buffer
    (error "No data buffer"))
  (unless (bound-and-true-p niwa-view-prepare-enabled)
    (niwa-view-prepare-cancel))
  (niwa-view-render-cancel-batch)
  (niwa-view-call-preserving-user-view-state
    (lambda ()
      ;; Roll back the text before restoring semantic point, mark and windows.
      (atomic-change-group
        ;; Page selection already needs the target segment's fold choices.
        (when source-changed-p
          (niwa-view-disclosure-reset-state)
          (dolist (entry niwa-view-render--segment-folds)
            (niwa-view-disclosure-record-state-for-key (car entry) (cdr entry))))
      (let* ((niwa-view--tool-cache-used (make-hash-table :test #'equal))
             (niwa-transcript--tool-block-index (make-hash-table :test #'eq))
             (niwa-view--path-link-memo (make-hash-table :test #'equal))
             (niwa-transcript-audit--decode-cache (make-hash-table :test #'equal))
             (start-time (float-time))
             (data-buf
              (or transcript-buffer
                  (niwa-view-segments-display-buffer)))
             (live-data-buf niwa--data-buffer)
             (historical-p (not (eq data-buf live-data-buf)))
             (session-data-buf
              (if historical-p live-data-buf data-buf))
             (render-view-buf (current-buffer))
             (agent-transcript-p niwa-view--agent-transcript-p)
             (niwa-view-render--page-readers
              (cond (source-changed-p (delq nil (cons niwa-view-render-page-target niwa-view-render--segment-readers)))
                    (niwa-view-render--search-pages)
                    (t (niwa-view-render--reader-addresses))))
             (niwa-view-render--prepared-plan
              (if (and (or niwa-view-render-page-target niwa-view-render--search-pages)
                       (niwa-view-render--cache-current-p data-buf))
                  (let* ((pages (niwa-view-render--stage-pages niwa-view-render--pages))
                         (plan (copy-sequence (plist-get pages :plan))))
                    (setf (plist-get plan :pages) pages
                          (plist-get plan :turns) (niwa-view-render--page-turns pages niwa-view-render--page-readers))
                    plan)
                (let* ((plan (niwa-view--full-rerender-plan
                              data-buf session-data-buf render-view-buf agent-transcript-p))
                       (pages (niwa-view-render--page-index data-buf (plist-get plan :turns))))
                  (when pages
                    (setf (plist-get plan :turns) (niwa-view-render--page-turns
                                                   pages niwa-view-render--page-readers)
                          (plist-get plan :pages) pages))
                  plan)))
             (niwa-view-render--resident-responses
              (and (plist-get niwa-view-render--prepared-plan :pages) (make-hash-table :test #'equal)))
             (inhibit-read-only t)
             (inhibit-modification-hooks t)
             (inhibit-redisplay t)
             (saved-states
              (and (not source-changed-p)
                   (niwa-view-transcript-tail-marker)
                   (niwa-view-render--capture-folds)))
             (data-turn-start-pos
              (and (not historical-p)
                   (markerp niwa-view--data-turn-start)
                   (marker-position niwa-view--data-turn-start)))
             (in-flight-was
              (and (not historical-p)
                   (niwa-view-stream-in-flight-turn-start-position)))
             (interaction-visits (niwa-view--interaction-focused-visits))
             (preserved-live-tail
              (when-let* (((not historical-p))
                          ((not agent-transcript-p))
                          (tail-start
                           (niwa-view-stream-in-flight-turn-start-position))
                          ((markerp niwa-view--status-marker))
                          (tail-end
                           (marker-position niwa-view--status-marker))
                          ((< tail-start tail-end)))
                (niwa-view--strip-pending-decorations-from-string
                 (buffer-substring tail-start tail-end)))))
        (when (and (not historical-p) niwa-view--pending-tool-calls)
          (setq niwa-view--carried-tool-samples
                (niwa-view--snapshot-tool-animation-targets)))
        (niwa-view--debug-log
         'full-rerender-begin
         :in-flight-was in-flight-was
         :preserved-live-tail-len
         (and preserved-live-tail (length preserved-live-tail))
         :state (niwa-view--debug-state data-buf))
        (niwa-view--full-rerender-reset
         data-buf session-data-buf historical-p agent-transcript-p)
        (let ((rendering
               (niwa-view--full-rerender-project
                data-buf session-data-buf render-view-buf
                agent-transcript-p data-turn-start-pos saved-states)))
          (setq rendering (plist-put rendering :interaction-visits
                                     interaction-visits))
          (niwa-view--full-rerender-reanchor
           data-buf rendering in-flight-was
           data-turn-start-pos preserved-live-tail)
          (prog1
              (niwa-view--full-rerender-finish
               data-buf live-data-buf rendering historical-p start-time)
            (niwa-view-render--publish-pages niwa-view-render--prepared-plan)
            (niwa-view--sweep-tool-rendering-cache
             niwa-view--tool-cache-used))))))))

(provide 'niwa-view-redraw)
;;; niwa-view-redraw.el ends here
