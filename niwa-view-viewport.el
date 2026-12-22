;;; niwa-view-viewport.el -- Transcript window preservation -*- lexical-binding: t -*-

;;; Commentary:

;; Transcript writes and managed zone reconciles resolve positions in
;; their own text.  Both capture and apply the same per-window viewport
;; policy around those writes (ADR 0126).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'niwa-utilities)
(require 'niwa-view-pair)
(require 'niwa-view-zone)

;; `niwa-transcript'
(declare-function niwa-transcript--tool-id-in-range
                  "niwa-transcript" (start end))
(autoload 'niwa-transcript--tool-id-in-range "niwa-transcript")

;; `niwa-view'
(defvar niwa-view--interaction-marker)
(defvar niwa-view--status-marker)

;; `niwa-view-disclosure'
(declare-function niwa-view-disclosure-source-start
                  "niwa-view-disclosure" (source))
(autoload 'niwa-view-disclosure-source-start "niwa-view-disclosure")

;; `niwa-view-sealed-pages'
(autoload 'niwa-view-render-source-offset "niwa-view-sealed-pages")

;; `niwa-view-stream'
(declare-function niwa-view-stream-in-flight-turn-start-position
                  "niwa-view-stream" ())
(autoload 'niwa-view-stream-in-flight-turn-start-position "niwa-view-stream")

(defvar-local niwa-view--transcript-tail nil
  "Boundary after the managed transcript zones.")

(defun niwa-view-transcript-tail-marker ()
  "Return the view's transcript tail marker, or nil before setup."
  (when (and (markerp niwa-view--transcript-tail)
             (eq (marker-buffer niwa-view--transcript-tail) (current-buffer)))
    niwa-view--transcript-tail))

(defun niwa-view-transcript-tail ()
  "Return the view's transcript tail position, or nil before setup."
  (when-let* ((tail (niwa-view-transcript-tail-marker)))
    (marker-position tail)))

(defun niwa-view-transcript-tail-initialize ()
  "Initialize the transcript tail at point and return its position."
  (setq niwa-view--transcript-tail (point-marker))
  (set-marker-insertion-type niwa-view--transcript-tail t)
  (point))

(defun niwa-view-response-boundary (pos)
  "Split a temporary source run at POS before a decoration rewrite.
Return the original offset of the suffix, or nil outside decoration."
  (when-let* ((base (get-text-property pos 'niwa-view-source-offset)))
    (let* ((start (previous-single-property-change (1+ pos) 'niwa-view-source-offset nil (point-min)))
           (offset (+ base (- pos start))))
      (when (< start pos)
        (put-text-property pos (next-single-property-change pos 'niwa-view-source-offset nil (point-max))
                           'niwa-view-source-offset offset))
      offset)))

(defun niwa-view-response-map (start end)
  "Compress the decorated source runs in START..END into breakpoints.
A surviving run counts from its original base.  Generated text without
an explicit source range belongs to the preceding source character."
  (let ((pos start) (prior -1) runs)
    (while (< pos end)
      (let* ((base (get-text-property pos 'niwa-view-source-offset))
             (next (next-single-property-change pos 'niwa-view-source-offset nil end))
             (range (and (not base) (get-text-property pos 'niwa-view-generated)))
             (source (or base (car range) (max 0 prior))))
        (unless base (setq next (next-single-property-change pos 'niwa-view-generated nil next)))
        (when (or range (/= source (1+ prior))) (push (cons (- pos start) source) runs))
        (when (and (not base) (> (- next pos) 1))
          (push (cons (- next start 1) source) runs))
        (when (and range (= next end) (cdr range))
          (push (cons (- next start) (cdr range)) runs))
        (setq prior (if base (+ source (- next pos 1)) source) pos next)))
    (remove-text-properties start end '(niwa-view-source-offset nil))
    (when runs (vconcat (nreverse runs)))))

(defun niwa-view-response-translate (map offset &optional to-source)
  "Look up OFFSET in MAP from source to display, or back with TO-SOURCE.
In a removed interval use the first surviving display boundary."
  (if (not map) offset
    (let ((lo -1) (hi (length map))
          (from (if to-source #'car #'cdr)) (to (if to-source #'cdr #'car)))
      (while (> (- hi lo) 1)
        (let ((mid (/ (+ lo hi) 2)))
          (if (< (funcall from (aref map mid)) offset) (setq lo mid) (setq hi mid))))
      (let ((result (if (< lo 0) offset
                      (let ((run (aref map lo)))
                        (+ (funcall to run) (- offset (funcall from run)))))))
        (if (= hi (length map)) result
          (let ((next (aref map hi)))
            (if (and to-source (= (car next) offset)) (cdr next)
              (min result (funcall to next)))))))))

(defun niwa-view-response-cut (map offset text)
  "Return a legal display cut in TEXT for source OFFSET through MAP.
A table, panel or button crossing the budget belongs to its first page."
  (let ((pos (niwa-view-response-translate map offset)))
    (when (< 0 pos (length text))
      (dolist (prop '(niwa-view-generated button))
        (when (and (< pos (length text)) (get-text-property pos prop text)
                   (eq (get-text-property (1- pos) prop text) (get-text-property pos prop text)))
          (setq pos (next-single-property-change pos prop text (length text))))))
    pos))

(defun niwa-view-response-offset (start position &optional to-display)
  "Translate POSITION in the response slice at START to a source offset.
With TO-DISPLAY, POSITION is a source offset; return a view position."
  (let* ((map (get-text-property start 'niwa-view-response-map))
         (base (or (get-text-property start 'niwa-view-response-base) 0))
         (rendered (niwa-view-response-translate map base)))
    (if to-display
        (+ start (- (niwa-view-response-translate map (+ base position)) rendered))
      (- (niwa-view-response-translate map (+ rendered (- position start)) t) base))))

(defun niwa-view-response-relayout (start end old-end map)
  "Adjust MAP when the generated table START..OLD-END now ends at END."
  (when (and map (get-text-property start 'niwa-view-generated))
    (let* ((beg (previous-single-property-change (1+ start) 'niwa-view-source nil (point-min)))
           (limit (next-single-property-change start 'niwa-view-source nil (point-max)))
           (boundary (- old-end beg 1))
           (delta (- end old-end)))
      (put-text-property
       beg limit 'niwa-view-response-map
       (if (zerop delta) map
         (vconcat (mapcar (lambda (pair)
                            (if (< (car pair) boundary) pair
                              (cons (+ delta (car pair)) (cdr pair)))) map)))))))

(defun niwa-view--generated-anchor (pos offset)
  "Keep OFFSET and POS's local position inside generated text."
  (if (not (get-text-property pos 'niwa-view-generated)) offset
    (let ((beg (previous-single-property-change (1+ pos) 'niwa-view-generated nil (point-min)))
          (end (next-single-property-change pos 'niwa-view-generated nil (point-max))))
      (list offset (- pos beg) (- end beg) (and mark-active (mark t) (= pos (region-end)))))))

(defun niwa-view--generated-position (pos detail)
  "Restore DETAIL within generated text at POS, snapping changed layouts."
  (if (not detail) pos
    (let ((end (next-single-property-change pos 'niwa-view-generated nil (point-max))))
      (cond ((= (- end pos) (cadr detail)) (+ pos (car detail)))
            ((nth 2 detail) end)
            (t pos)))))

(defun niwa-view--render-anchor-identity (pos)
  "Return POS's source start, section role and child discriminator.
Disclosure keys keep grouped rows' standalone roles and distinguish
compound children sharing source coordinates.  Their content hash or
in-flight token is not part of reader identity: it can change as the
section grows or settles."
  (when-let* ((source (get-text-property pos 'niwa-view-source))
              (raw (niwa-view-disclosure-source-start source)))
    (let* ((start (+ raw (niwa-view-render-source-offset source)))
           (key (get-text-property pos 'niwa-view-source-key))
           (identity (if (eq (car-safe key) 'source)
                         (list start (cadr key) (nthcdr 4 key))
                       (list start (get-text-property pos 'niwa-view-type) nil))))
      (if-let* ((page (get-text-property pos 'niwa-view-body-page)))
          (append identity (list page))
        identity))))

(defun niwa-view--render-anchor-run-end (pos limit)
  "Return the next source or section boundary after POS, up to LIMIT."
  (let* ((key (get-text-property pos 'niwa-view-source-key))
         ;; Only disclosure bodies can split inside one source key.
         (body (and (eq (car-safe key) 'source) (not (eq (cadr key) 'response))))
         (span 64) (scan pos) boundary)
    ;; Unbounded independent searches revisit the remaining suffix for a
    ;; constant property at every changing source row.  Probe nearby first;
    ;; keep interval traversal in C even across dense unrelated formatting.
    (while (not boundary)
      (let* ((probe (min limit (+ pos span)))
             (end (next-single-property-change scan 'niwa-view-source nil probe)))
        (setq end (next-single-property-change scan 'niwa-view-type nil end)
              end (next-single-property-change scan 'niwa-view-source-key nil end))
        (when body
          (setq end (next-single-property-change scan 'niwa-view-body-page nil end)))
        (if (or (< end probe) (= probe limit))
            (setq boundary end)
          ;; The prefix is constant.  Overlap its last character so the
          ;; next pass includes a boundary exactly at the old probe.
          (setq scan (1- probe) span (* 2 span)))))
    boundary))

(defun niwa-view--position-render-anchor (pos &optional window region)
  "Return a semantic anchor for POS that survives a re-render, or nil.

Redraws delete and re-insert view text, so a raw buffer position saved
across one lands in different content whenever lengths shift above or
around it.  A managed fragment's semantic anchor or the transcript source
map (section identity
plus offset into its rendered run) identifies the same content after
the redraw.  With WINDOW, POS is its start; managed zone offsets then
count screen rows rather than characters.

REGION, a cons (START . END), says that the redraw replaces START..END.
A POS outside it is not part of the redraw, so a marker follows it: it
advances over text inserted at END.  Only a POS inside the region needs a
semantic anchor, counted from START instead of `point-min'.  Make END an
advancing marker so the anchor finds the region's new end.  Release the
returned anchor with `niwa-view--release-render-anchor'."
  (when (integer-or-marker-p pos)
    (car (niwa-view--position-render-anchors (list pos) window region))))

(defun niwa-view--position-render-anchors (positions &optional window region)
  "Return `niwa-view--position-render-anchor' anchors for POSITIONS.
POSITIONS ascend; the result lists their anchors in the same order, nil
for a position without one.  WINDOW applies to the first position only;
WINDOW and REGION are otherwise as in `niwa-view--position-render-anchor'.
Transcript anchors share one scan of the source runs, so a few nearby
positions cost about as much as one."
  (let* ((first (car positions))
         (anchors
          (mapcar
           (lambda (pos)
             (when (and (>= pos (point-min)) (< pos (point-max)))
               (cond
                ((and region (< pos (car region))) (list 'marker (copy-marker pos)))
                ((and region (>= pos (cdr region))) (list 'marker (copy-marker pos t)))
                (t
                 (or
                  (when-let* ((anchor (niwa-view-zone-position-anchor
                                       pos (and (eq pos first) window))))
                    (list 'fragment anchor))
                  (when-let* ((key (get-text-property pos 'niwa-view-pending-key)))
                    (list 'pending key
                          (get-text-property pos 'niwa-view-pending-tool-use-id)
                          (- pos (save-excursion (goto-char pos)
                                                 (line-beginning-position)))))
                  (when-let* ((identity (niwa-view--render-anchor-identity pos)))
                    (list 'source identity pos)))))))
           positions))
         (todo (seq-filter (lambda (anchor) (eq (car-safe anchor) 'source))
                           anchors)))
    (when todo
      (let ((counts (make-hash-table :test #'equal))
            (scan (if region (car region) (point-min)))
            (limit (min (point-max) (1+ (nth 2 (car (last todo)))))))
        ;; Count only runs of each section.  A retained-tail render can
        ;; give a neighboring separator the same source start; it must
        ;; not shift a group header or its first child's ordinal.
        (while (and todo (<= scan (nth 2 (car todo))))
          (let ((next (niwa-view--render-anchor-run-end scan limit))
                (identity (niwa-view--render-anchor-identity scan)))
            (while (and todo (< (nth 2 (car todo)) next))
              ;; Rewrite the placeholder (source IDENTITY POS) in place.
              (let* ((anchor (pop todo))
                     (pos (nth 2 anchor)))
                (setcdr (cdr anchor)
                        (append (list (gethash (cadr anchor) counts 0)
                                      (if (or (eq (cadr identity) 'response) (nth 3 identity))
                                          (niwa-view--generated-anchor pos (niwa-view-response-offset scan pos))
                                        (- pos scan)))
                                (and region (list (car region) (cdr region)))))))
            (when identity
              (puthash identity (1+ (gethash identity counts 0)) counts))
            (setq scan next)))))
    ;; An unreached placeholder has no anchor.
    (mapcar (lambda (anchor)
              (unless (and (eq (car-safe anchor) 'source) (null (nthcdr 3 anchor)))
                anchor))
            anchors)))

(defun niwa-view--release-render-anchor (anchor)
  "Detach any marker ANCHOR holds, after its final resolution."
  (when (eq (car-safe anchor) 'marker)
    (set-marker (cadr anchor) nil)))

(defconst niwa-view--line-anchor-count 4
  "Lines below a position whose anchors can stand in for its own.")

(defun niwa-view--position-line-render-anchors (pos window region)
  "Return (ANCHOR . LINES) for POS and the line starts after its line.
ANCHOR is POS's own anchor.  A redraw can change the identity of the row
at POS, for example when a row above it moves into another turn, while
the rows below it survive.  LINES is nil or (COLUMN . ENTRIES): COLUMN is
POS's offset in its line and each entry is (LINES . ANCHOR) for the line
LINES below it.  WINDOW and REGION are as in
`niwa-view--position-render-anchor'.  For a POS inside REGION, only
lines inside it count: a marker after the region resolves whatever the
redraw did, so it cannot tell how many lines the region now holds."
  (when (integer-or-marker-p pos)
    (setq pos (if (markerp pos) (marker-position pos) pos))
    (let ((limit (if (and region (<= (car region) pos) (< pos (cdr region)))
                     (min (cdr region) (point-max))
                   (point-max)))
          starts column)
      (when (< pos (point-max))
        (save-excursion
          (goto-char pos)
          (setq column (- pos (line-beginning-position)))
          (dotimes (_ niwa-view--line-anchor-count)
            (when (and (zerop (forward-line 1)) (< (point) limit))
              (push (point) starts)))))
      (setq starts (nreverse starts))
      (let* ((anchors (niwa-view--position-render-anchors
                       (cons pos starts) window region))
             (entries (seq-filter
                       #'cdr (seq-map-indexed (lambda (anchor index)
                                                (cons (1+ index) anchor))
                                              (cdr anchors)))))
        (cons (car anchors) (and entries (cons column entries)))))))

(defun niwa-view--line-render-anchors-position (anchors &optional floor)
  "Return the position line ANCHORS imply, or nil.
ANCHORS is the LINES part of `niwa-view--position-line-render-anchors'.
Each line anchor that resolves exactly implies the original line, the
same number of lines above it.  Return the line most of them agree on,
at the original column, so one row that moved cannot outvote the rest;
nil when none resolves.  When the line lies before FLOOR, return FLOOR:
rows above the survivors then folded into fewer lines, such as tool rows
into their group's row, so the count overshoots."
  (let ((column (car anchors)) (votes nil))
    (dolist (entry (cdr anchors))
      (when-let* ((pos (niwa-view--render-anchor-position (cdr entry) t)))
        (let ((line (save-excursion
                      (goto-char pos)
                      (forward-line (- (car entry)))
                      (point))))
          (if-let* ((vote (assq line votes)))
              (setcdr vote (1+ (cdr vote)))
            (push (cons line 1) votes)))))
    (when votes
      (let ((best (car (sort (nreverse votes)
                             (lambda (a b) (> (cdr a) (cdr b)))))))
        (if (and floor (< (car best)
                          (save-excursion (goto-char floor)
                                          (line-beginning-position))))
            floor
          (save-excursion
            (goto-char (car best))
            (min (line-end-position) (+ (car best) column))))))))

(defun niwa-view--release-line-render-anchors (anchors)
  "Detach the markers held by line ANCHORS."
  (dolist (entry (cdr anchors))
    (niwa-view--release-render-anchor (cdr entry))))

(defun niwa-view--render-anchor-position (anchor &optional strict)
  "Return the buffer position ANCHOR identifies after a redraw, or nil.
ANCHOR comes from `niwa-view--position-render-anchor'.  The result
is clamped into the re-rendered fragment or source run, so a position
whose content shrank stays inside the same content instead of drifting
into a neighbor.  A source anchor whose run is gone resolves to the run
that now contains its source, if any.  With STRICT `identity', still clamp
but return nil instead of using that container.  With any other non-nil
STRICT, also return nil instead of clamping a lost offset."
  (pcase anchor
    (`(marker ,marker) (marker-position marker))
    (`(fragment ,anchor)
     (niwa-view-zone-anchor-position anchor (not (memq strict '(nil identity)))))
    (`(pending ,key ,id ,offset)
     (let ((pos (text-property-any (point-min) (point-max)
                                   'niwa-view-pending-key key)))
       ;; Once the result lands, the pipeline id is gptel's transcript id.
       ;; Search only on that transition; ordinary pending redraws use the key.
       (when (and (not pos) id)
         (let ((scan (or (niwa-view-stream-in-flight-turn-start-position)
                         (point-min)))
               (limit (point-max)))
           (while (and (not pos) (< scan limit))
             (let ((source (get-text-property scan 'niwa-view-source)))
               (when (and (eq (get-text-property scan 'niwa-view-type)
                              'tool-summary)
                          (consp source) (markerp (car source))
                          (equal id (with-current-buffer (marker-buffer (car source))
                                      (niwa-transcript--tool-id-in-range
                                       (car source) (cdr source)))))
                 (setq pos scan)))
             (setq scan (niwa-view--render-anchor-run-end scan limit)))))
       (when pos
         (save-excursion
           (goto-char pos)
           (let ((position (+ (line-beginning-position) offset)))
             (when (or (memq strict '(nil identity)) (<= position (line-end-position)))
               (min (line-end-position) position)))))))
    (`(source ,identity ,nth ,offset . ,region)
     ;; A region anchor counts runs from the replaced region's start and
     ;; ends where the text after it now begins.
     (let* ((limit (if region (min (point-max) (nth 1 region)) (point-max)))
           (pos (if region (min (car region) (point-max)) (point-min)))
           (count 0)
           (detail (cdr-safe offset))
           (offset (if detail (car offset) offset))
           found done)
       (while (and (not done) (< pos limit))
         (let ((next (niwa-view--render-anchor-run-end pos limit))
               (current (niwa-view--render-anchor-identity pos)))
           (cond
            ((and (equal identity current) (< count nth)) (cl-incf count))
            ;; Both splitting a settled response and coalescing a retained
            ;; paragraph preserve source coordinates, not decorated lengths.
            ((and (eq (cadr identity) 'response) (eq (cadr current) 'response)
                  (not (get-text-property pos 'niwa-view-collapsed))
                  (<= (car current) (+ (car identity) offset))
                  ;; A completed paragraph can absorb a live one including
                  ;; its terminal newline.  A page cut belongs to the next slice.
                  (let* ((source (get-text-property pos 'niwa-view-source))
                         (end (+ (cdr source) (niwa-view-render-source-offset source))))
                    (if-let* ((run (get-text-property pos 'niwa-view-response-run)))
                        (or (< (+ (car identity) offset) end)
                            (= (+ (car identity) offset) end (plist-get run :end)))
                      (< (car identity) end))))
             (let ((target (niwa-view-response-offset pos (- (+ (car identity) offset) (car current)) t)))
               (setq done t found (and (or (memq strict '(nil identity)) (< target next))
                                       (min (1- next) target)))))
            ((and (equal identity current) (eq (cadr identity) 'response)
                  (not (get-text-property pos 'niwa-view-collapsed)))
             (unless (and strict (not (eq strict 'identity))) (setq found (1- next))))
            ((equal identity current)
             (when (nth 3 identity)
               (setq offset (- (niwa-view-response-offset pos offset t) pos)))
             (setq done t
                   found (and (or (memq strict '(nil identity)) (< (+ pos offset) next))
                              (min (max pos (1- next)) (+ pos offset))))))
           (setq pos next)))
       (or (and found (niwa-view--generated-position found detail))
           (and (not strict)
               (niwa-view--render-anchor-container
                (car identity) limit (car region))))))))

(defun niwa-view--render-anchor-container (source-start limit &optional origin)
  "Return the start of the narrowest rendered run containing SOURCE-START.
A redraw can fold a section into an enclosing one, such as a tool row into
its group's single row; the reader then belongs on what now shows it.
Search rendered runs from ORIGIN, default `point-min', before LIMIT."
  (let ((pos (or origin (point-min)))
        best best-size)
    (while (< pos limit)
      (let ((source (get-text-property pos 'niwa-view-source))
            (next (or (next-single-property-change
                       pos 'niwa-view-source nil limit)
                      limit)))
        (when-let* (((consp source))
                    (raw (niwa-view-disclosure-source-start source))
                    (shift (niwa-view-render-source-offset source))
                    (start (+ raw shift))
                    (end (and (integer-or-marker-p (cdr source))
                              (+ shift (if (markerp (cdr source))
                                           (marker-position (cdr source))
                                         (cdr source)))))
                    ((<= start source-start))
                    ((< source-start end))
                    ((or (null best-size) (< (- end start) best-size))))
          (setq best pos
                best-size (- end start)))
        (setq pos next)))
    best))

(defun niwa-view--window-body-geometry (window)
  "Return WINDOW's fresh (TOP . HEIGHT) in pixels before or after redisplay.
TOP includes header and tab lines.  HEIGHT excludes those lines, the mode
line, horizontal scrollbar and bottom divider.  Native visibility queries
measure fresh chrome, so cached line heights cannot supply either value."
  (let* ((buffer (window-buffer window))
         (top (or (window-parameter window 'header-line-format)
                  (buffer-local-value 'header-line-format buffer)
                  (window-parameter window 'tab-line-format)
                  (buffer-local-value 'tab-line-format buffer)))
         (mode (or (window-parameter window 'mode-line-format)
                   (buffer-local-value 'mode-line-format buffer)))
         (start (window-start window))
         (chrome 0)
         (bottom 0))
    (when (or top mode)
      ;; Zero caps positive text height, but pixel vscroll can make it
      ;; negative.  Subtract the same text-only baseline to isolate chrome.
      (let ((text-height (cdr (window-text-pixel-size
                               window start start nil 0 nil t))))
        (setq chrome (- (cdr (window-text-pixel-size
                              window start start nil 0 t t))
                        text-height)
              bottom (cond
                      ((not mode) 0)
                      ((not top) chrome)
                      (t (- (cdr (window-text-pixel-size
                                  window start start nil 0 'mode-line t))
                            text-height))))))
    (cons (- chrome bottom)
          (max 0 (- (window-pixel-height window)
                    (window-scroll-bar-height window)
                    (window-bottom-divider-width window)
                    chrome)))))

(defun niwa-view--position-screen-y (position window &optional fully)
  "Return POSITION's body-relative pixel Y in WINDOW, or nil if hidden.
When FULLY is non-nil, reject partially visible lines too.
The native visibility query traverses the current window, even before
redisplay after a mutation; unlike `window-end', it is not a cached extent."
  (when-let* ((visible (pos-visible-in-window-p position window t))
              ((or (not fully) (null (cddr visible)))))
    (- (cadr visible) (car (niwa-view--window-body-geometry window)))))

(defun niwa-view--viewport-at-y (window position y)
  "Return (START . VSCROLL) placing POSITION at body pixel Y in WINDOW.
Native backward traversal handles wrapping and variable-height lines.
On terminals the same API uses character cells as pixels."
  (if (<= y 0)
      (cons (save-excursion
              (goto-char position)
              (vertical-motion 0 window)
              (point))
            (- y))
    (let ((size (window-text-pixel-size
                 window (cons position (- y)) position nil nil nil t)))
      (cons (nth 2 size) (max 0 (- (nth 1 size) y))))))

(defun niwa-view--set-viewport (window viewport)
  "Set WINDOW to VIEWPORT's (START . VSCROLL), avoiding redundant setters.
A window `niwa-view--geometry-excluded-p' accepts keeps its own viewport."
  (unless (niwa-view--geometry-excluded-p window)
    (unless (= (window-start window) (car viewport))
      (set-window-start window (car viewport) t))
    ;; Setting the start can reset vertical scrolling, so check it afterwards.
    (unless (= (window-vscroll window t) (cdr viewport))
      (set-window-vscroll window (cdr viewport) t t))))

(defun niwa-view--keep-native-vscroll ()
  "Ask the next redisplay to keep each window's pixel scrolling.
Run after restoring window starts.  `set-window-start' lets redisplay
recompute a start inside a wrapped line when text around it changed;
that clears pixel scrolling unless preservation was requested since the
previous redisplay, and then moves point off a bottom row the reset
clips.  The request lasts for one redisplay, so renew it after every
restoration, including numeric no-ops."
  (dolist (window (niwa-view--windows 'geometry))
    (let ((vscroll (window-vscroll window t)))
      (unless (zerop vscroll)
        (set-window-vscroll window vscroll t t)))))

(defun niwa-view--last-page (window)
  "Return the viewport that fits the last page of WINDOW."
  (niwa-view--viewport-at-y
   window (point-max)
   (max 0 (- (cdr (niwa-view--window-body-geometry window))
             (with-selected-window window
               (save-excursion
                 (goto-char (point-max))
                 (line-pixel-height)))))))

(defun niwa-view-transcript-end-visible-p (window)
  "Return non-nil if WINDOW fully shows its buffer end, even before redisplay."
  (pos-visible-in-window-p (with-current-buffer (window-buffer window) (point-max))
                           window))

(defun niwa-view-transcript-show-end (window)
  "Show WINDOW's transcript end without changing focus.
Keep its caret if it remains visible on the last page."
  (with-current-buffer (window-buffer window)
    (unless (niwa-view-transcript-end-visible-p window)
      (niwa-view--set-viewport window (niwa-view--last-page window))
      (unless (pos-visible-in-window-p (window-point window) window t)
        (set-window-point window (point-max))))))

(defun niwa-view--clamp-window-starts (windows)
  "Fill the last page of WINDOWS, whose logical start a write removed.
A surviving start never moves: text shrinking below it leaves blank space
rather than sliding what the reader sees (ADR 0126).  Compute the last
page in pixels, including wrapped and variable-height lines."
  (dolist (window windows)
    (when (and (window-live-p window)
               (eq (window-buffer window) (current-buffer))
               (or (> (window-start window) (point-min))
                   (> (window-vscroll window t) 0)))
      (let* ((last-page (niwa-view--last-page window))
             (current (window-start window)))
        (when (or (> current (car last-page))
                  (and (= current (car last-page))
                       (> (window-vscroll window t) (cdr last-page))))
          (niwa-view--set-viewport window last-page))))))

(defun niwa-view--window-end-row (window)
  "Return (Y . HEIGHT) of WINDOW's final buffer row, or nil if hidden.
Measure fresh native rows, not glyph Y: text beside a tall image can sit
below the row top.  Limit traversal to the visible window, and measure the
last row separately because an empty EOF has no text pixel size."
  (when (niwa-view--position-screen-y (point-max) window t)
    (cons (cdr (window-text-pixel-size
                window (window-start window) (point-max) nil nil nil t))
          (with-selected-window window
            (save-excursion
              (goto-char (point-max))
              (line-pixel-height))))))

(defun niwa-view--window-blank-pixels (window)
  "Return blank body pixels below the buffer end in WINDOW, or nil if hidden."
  (when-let* ((row (niwa-view--window-end-row window)))
    (max 0 (- (cdr (niwa-view--window-body-geometry window))
              (car row) (cdr row)))))

(defun niwa-view--restore-window-blank-pixels (window blank)
  "Fill only blank pixels in WINDOW exceeding the previous amount BLANK."
  (when-let* ((row (niwa-view--window-end-row window))
              (current (max 0 (- (cdr (niwa-view--window-body-geometry window))
                                 (car row) (cdr row))))
              ((> current blank)))
    (niwa-view--set-viewport
     window (niwa-view--viewport-at-y
             window (point-max)
             (+ (car row) (- current blank))))))

(defun niwa-view-viewport-capture (follow-output)
  "Capture viewport policy before a write to the current transcript.
With FOLLOW-OUTPUT, remember windows showing the end whose caret is at
the end too; a caret placed in the transcript is a reader.  FOLLOW-OUTPUT
`always' ignores the caret and moves it to the end, for a new turn.
Return an opaque snapshot for `niwa-view-viewport-apply'."
  (when-let* ((windows (niwa-view--windows 'geometry)))
    (let (placements)
      (dolist (window windows)
        (let* ((point (window-point window))
               (visit (niwa-view-zone-visit-anchor point))
               (y (and visit (niwa-view--position-screen-y point window)))
               (following (and follow-output
                               (or (eq follow-output 'always)
                                   (niwa-view--caret-at-end-p point))
                               (pos-visible-in-window-p (point-max) window)
                               (if (eq follow-output 'always) 'caret t))))
          (when (or y following)
            (push (list window (and y visit) y
                        (and y (eq (car visit) 'interaction)
                             (or (niwa-view--window-blank-pixels window) 0))
                        following)
                  placements))))
      (list windows placements))))

(defun niwa-view--caret-at-end-p (point)
  "Return non-nil if POINT follows all transcript text.
That is the buffer end or the zones after the history."
  (or (= point (point-max))
      (when-let* ((status (and (markerp niwa-view--status-marker)
                               (marker-position niwa-view--status-marker))))
        (>= point status))))

(defun niwa-view-viewport-follow-new-turn ()
  "Hand the caret to the end in windows showing the current transcript's end.
A new turn's output then follows there, whatever the caret was reading.
For a turn that starts without `niwa-view--insert-user-message'."
  (dolist (window (niwa-view--windows 'geometry))
    (when (pos-visible-in-window-p (point-max) window)
      (set-window-point window (point-max)))))

(defun niwa-view-viewport-apply (snapshot resolved)
  "Restore the captured viewport SNAPSHOT using RESOLVED window starts.
Each entry is (WINDOW START :lost-p LOST)."
  (pcase-let ((`(,_windows ,placements) snapshot)
              (lost nil) (placed nil))
    (dolist (entry resolved)
      (pcase-let ((`(,window ,start :lost-p ,lost-p) entry))
        (when (and (window-live-p window) (eq (window-buffer window) (current-buffer)))
          (when lost-p (push window lost))
          (let* ((placement (assq window placements))
                 (visit (nth 1 placement))
                 (position (and visit (niwa-view-zone-anchor-position visit)))
                 (following (nth 4 placement)))
            (if position
                (progn
                  (set-window-point window position)
                  (niwa-view--set-viewport window (niwa-view--viewport-at-y
                                                   window position (nth 2 placement)))
                  (when-let* ((blank (nth 3 placement)))
                    (niwa-view--restore-window-blank-pixels window blank))
                  (push window placed))
              ;; Check end visibility from the restored start, not the raw marker.
              (when (and start (<= start (point-max)))
                (set-window-start window start t))
              (when following
                (niwa-view-transcript-show-end window)
                ;; A new turn hands the caret to the end, so its output follows.
                (when (eq following 'caret)
                  (set-window-point window (point-max)))
                (push window placed)))))))
    (niwa-view--clamp-window-starts (seq-remove (lambda (window) (memq window placed)) lost))
    (niwa-view--keep-native-vscroll)))

(defun niwa-view--call-preserving-window-state
    (thunk &optional positions-preserved region follow-output)
  "Call THUNK while preserving each displayed window's browsing state.
Preserves those values for every window displaying the current buffer.
With FOLLOW-OUTPUT, windows showing the end with their caret there
continue to show it unless they have a surviving visit to a visible tool
row or managed row.  FOLLOW-OUTPUT `always' disregards the caret and
moves it to the end, as for a new turn.
Other windows retain their reading viewport.

Used to wrap delete-and-re-render operations so the user's scroll
position and caret do not jump back to the edit site on every
progress tick.  Point, window points, and window starts are restored
through semantic render anchors (`niwa-view--position-render-anchor')
so a position inside re-rendered text returns to the same content
rather than to the same numeric offset; a position whose anchor cannot
be resolved after BODY is quietly clamped to the buffer.  The buffer
mark, active-region state, and selection direction are preserved with
point.
With POSITIONS-PRESERVED, THUNK owns exact point, mark and `window-start'
relocation (for example, table cell splicing).  Keep viewport policy but
do not override that relocation or classify its old offsets as lost.
REGION, a cons (START . END), says that THUNK replaces that transcript
text.  Markers then follow positions outside it, and anchors inside it are
found without scanning the rest of the buffer."
  (let ((restore (niwa-view--capture-window-restoration
                  positions-preserved region follow-output)))
    (unwind-protect (funcall thunk) (funcall restore))))

(defun niwa-view--capture-window-restoration
    (positions-preserved region follow-output)
  "Return a one-shot restoration of the current view's browsing state.
POSITIONS-PRESERVED, REGION and FOLLOW-OUTPUT are as in
`niwa-view--call-preserving-window-state'.  The restoration takes an
optional SHIFT by which the redraw moved every displayed source coordinate."
  (let* ((region (and region (cons (copy-marker (car region))
                                   (copy-marker (cdr region) t))))
         (old-end (point-max))
         (snapshot (niwa-view-viewport-capture follow-output))
         (selected (selected-window))
         (buffer (current-buffer))
         (old-point (point))
         (point-anchor (niwa-view--position-render-anchor old-point nil region))
         (old-mark (mark t))
         (mark-anchor (and old-mark (niwa-view--position-render-anchor old-mark nil region)))
         (active mark-active) (deactivate deactivate-mark)
         (saved (mapcar (lambda (window)
                          (let* ((wp (window-point window)) (ws (window-start window))
                                 (wp-all (niwa-view--position-line-render-anchors
                                          wp nil region))
                                 (ws-all (niwa-view--position-line-render-anchors
                                          ws window region)))
                            (list window wp ws (car wp-all) (car ws-all)
                                  (cdr wp-all) (cdr ws-all))))
                        (car snapshot))))
    (lambda (&optional shift)
      ;; Restoration can fail too; detach this call's markers anyway.
      (unwind-protect
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (when shift
                (dolist (anchor (append (list point-anchor mark-anchor)
                                        (mapcan (lambda (entry)
                                                  (append (list (nth 3 entry) (nth 4 entry))
                                                          (mapcar #'cdr (cdr (nth 5 entry)))
                                                          (mapcar #'cdr (cdr (nth 6 entry)))))
                                                saved)))
                  (when (eq (car-safe anchor) 'source)
                    (setcar (cadr anchor) (+ (car (cadr anchor)) shift)))))
              (niwa-view-pair-refresh-turn-rule)
              (unless positions-preserved
                (goto-char (min (point-max) (or (niwa-view--render-anchor-position point-anchor)
                                                old-point))))
              (let (resolved)
                (dolist (entry saved)
                  (pcase-let ((`(,window ,wp ,ws ,wp-anchor ,ws-anchor ,wp-lines ,ws-lines)
                               entry))
                    (when (and (window-live-p window) (eq (window-buffer window) buffer))
                      (if positions-preserved
                          (push (list window nil :lost-p nil) resolved)
                        ;; A row whose identity the redraw changed loses its
                        ;; anchor; the rows below it place it unless they put
                        ;; it above the run that now holds its content, which
                        ;; then takes it.
                        (let ((point
                               (or (niwa-view--render-anchor-position wp-anchor 'identity)
                                   (let ((container (niwa-view--render-anchor-position
                                                     wp-anchor)))
                                     (or (and wp-lines
                                              (niwa-view--line-render-anchors-position
                                               wp-lines container))
                                         container))))
                              (start
                               (or (niwa-view--render-anchor-position ws-anchor t)
                                   (let* ((floor (niwa-view--render-anchor-position
                                                  ws-anchor))
                                          (vote (and ws-lines
                                                     (niwa-view--line-render-anchors-position
                                                      ws-lines floor))))
                                     ;; A window starts at a line start.
                                     (if (and vote (eql vote floor))
                                         (save-excursion (goto-char floor)
                                                         (line-beginning-position))
                                       vote)))))
                          (set-window-point window (if (= wp old-end) (point-max)
                                                     (min (point-max) (or point wp))))
                          (when (eq window selected) (goto-char (window-point window)))
                          (push (list window (or start ws) :lost-p (and ws-anchor (not start)))
                                resolved))))))
                (when (and (not positions-preserved) old-mark)
                  (set-marker (mark-marker)
                              (min (point-max) (or (niwa-view--render-anchor-position mark-anchor)
                                                   old-mark)))
                  (setq mark-active active deactivate-mark deactivate))
                (niwa-view-viewport-apply snapshot (nreverse resolved))
                ;; A degraded point anchor can resolve above the restored
                ;; start, such as the start of a response whose live
                ;; paragraph it lost.  Redisplay would scroll back to show
                ;; it; keep the viewport of a point that was in view.
                (unless positions-preserved
                  (dolist (entry saved)
                    (pcase-let ((`(,window ,wp ,ws . ,_) entry))
                      (when (and (window-live-p window) (eq (window-buffer window) buffer)
                                 (>= wp ws)
                                 (< (window-point window) (window-start window)))
                        (set-window-point window (window-start window)))))))))
        (when region
          (niwa-view--release-render-anchor point-anchor)
          (niwa-view--release-render-anchor mark-anchor)
          (dolist (entry saved)
            (niwa-view--release-render-anchor (nth 3 entry))
            (niwa-view--release-render-anchor (nth 4 entry))
            (niwa-view--release-line-render-anchors (nth 5 entry))
            (niwa-view--release-line-render-anchors (nth 6 entry)))
          (set-marker (car region) nil)
          (set-marker (cdr region) nil))))))

(defun niwa-view-capture-window-configuration ()
  "Return a one-shot restoration of frame layout and semantic view positions."
  (let ((configuration (current-window-configuration))
        (buffers (delete-dups
                  (mapcar #'window-buffer (window-list nil 'no-minibuffer))))
        restorations)
    (dolist (buffer buffers)
      (with-current-buffer buffer
        (when (derived-mode-p 'niwa-view-mode)
          (push (niwa-view--capture-window-restoration nil nil nil) restorations))))
    (lambda ()
      (unwind-protect (set-window-configuration configuration)
        (mapc #'funcall restorations)))))

(defun niwa-view-call-preserving-window-configuration (thunk)
  "Call THUNK, restoring frame layout and semantic view positions on exit."
  (let ((restore (niwa-view-capture-window-configuration)))
    (unwind-protect (funcall thunk) (funcall restore))))

(defun niwa-view--call-with-render-boundaries-advancing (thunk &optional types)
  "Call THUNK with advancing zone boundaries, then restore their types.
Explicit TYPES sets the status, interaction and tail insertion types."
  (let* ((types (or types '(t t t)))
         (status (bound-and-true-p niwa-view--status-marker))
         (interaction (bound-and-true-p niwa-view--interaction-marker))
         (tail (niwa-view-transcript-tail-marker))
         (s (and (markerp status) (marker-insertion-type status)))
         (i (and (markerp interaction) (marker-insertion-type interaction)))
         (e (and tail (marker-insertion-type tail))))
    (unwind-protect
        (progn
          (when (markerp status) (set-marker-insertion-type status (car types)))
          (when (markerp interaction) (set-marker-insertion-type interaction (nth 1 types)))
          (when tail (set-marker-insertion-type tail (nth 2 types)))
          (funcall thunk))
      (when (markerp status) (set-marker-insertion-type status s))
      (when (markerp interaction) (set-marker-insertion-type interaction i))
      (when tail (set-marker-insertion-type tail e)))))

(defmacro niwa-view--with-render-boundaries-advancing (&rest body)
  "Execute BODY while zone boundary markers advance across insertions."
  (declare (indent 0) (debug t))
  `(niwa-view--call-with-render-boundaries-advancing
    (lambda () ,@body)))

(defun niwa-view-call-preserving-user-view-state (thunk &optional region follow-output)
  "Call THUNK, a view write the user did not command; return its value.
This is the entry every asynchronous view writer uses: timers, process
output, stream chunks, deferred and batched renders.  Around THUNK it keeps
transcript point and mark, and each window's reading or visited-row
viewport.  A lost start fills the last page.  With FOLLOW-OUTPUT, a window
already showing the end with its caret there keeps it visible, unless a
row visit survives.  FOLLOW-OUTPUT `always' is for a new turn: such a
window follows whatever its caret, which moves to the end.
The separate composer is outside this write.

REGION, a cons (START . END), promises that THUNK replaces only that text.
Anchors inside it are then resolved locally instead of scanning the
buffer, so frequent small writers stay cheap."
  (niwa-view--call-preserving-window-state
   (lambda () (let ((inhibit-modification-hooks t)) (funcall thunk)))
   nil region follow-output))

(provide 'niwa-view-viewport)
;;; niwa-view-viewport.el ends here
