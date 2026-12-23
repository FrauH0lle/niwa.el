;;; niwa-selection.el --- Conversation-local selection proofs -*- lexical-binding: t -*-

;;; Commentary:

;; Resolve references against canonical role boundaries, never against a
;; previous projection.  Positions are hints: a properties drawer, mutable
;; render block or inserted audit can move the same source on disk.

;;; Code:

(require 'cl-lib)
(require 'niwa-transcript-audit)
(autoload 'niwa-transcript-segments "niwa-transcript")
(autoload 'niwa-transcript--tool-id-in-range "niwa-transcript")
(require 'niwa-selection-address)
(require 'niwa-tool-media)
(require 'niwa-attachment)

;; `niwa-history'
(autoload 'niwa-history-source "niwa-history")
(autoload 'niwa-history--replay-span "niwa-history")

;; `niwa-working-context'
(autoload 'niwa-working-context-resolve "niwa-working-context")
(autoload 'niwa-transcript-summary-body "niwa-transcript")
(autoload 'niwa-transcript-summary-source "niwa-transcript")
(autoload 'niwa-context-delivery-state-p "niwa-context-delivery")

;; `niwa-session-seal'
(autoload 'niwa-session-seal-part-text "niwa-session-seal")
(autoload 'niwa-session-seal-part-proofs "niwa-session-seal")

;; `niwa-session-artifacts'
(autoload 'niwa-session-artifacts-segment-summary-bounds "niwa-session-artifacts")

;; `niwa-compact-evidence'
(autoload 'niwa-compact-evidence-agent-summary-bounds "niwa-compact-evidence")
(autoload 'niwa-compact-evidence-agent-task-heading "niwa-compact-evidence")

;; `niwa-utilities'
(declare-function niwa--transcript-org-mode "niwa-utilities" ())

(defun niwa-selection-fail ()
  "Refuse replay without changing the saved selection."
  (user-error "Cannot verify working context; restore the original transcript and use the full topic without a region, or clear the conversation"))

(defun niwa-selection-digest (receipt)
  "Return the durable identity of a working-context RECEIPT."
  (secure-hash 'sha256 (niwa--format-hook-audit-record receipt)))

(defun niwa-selection-groups (begin end)
  "Return complete tool groups between BEGIN and END, relative to BEGIN.
A provider batch owns all its parallel results.  Other tools are native."
  (let* ((text (buffer-substring begin end))
         (batches (cl-loop for span in (niwa-transcript-audit-spans text 'provider-tool-batch)
                           for range = (niwa-history--replay-span span text nil t)
                           when range collect (cons (plist-get span :record) (seq-take range 2))))
         (remaining batches) native)
    (pcase-dolist (`(,kind ,start ,finish) (niwa-transcript-segments begin end))
      (while (and remaining (<= (caddar remaining) (- start begin))) (pop remaining))
      (when (and (eq kind 'tool) (or (not remaining) (<= (- finish begin) (cadar remaining))))
        (when-let* ((id (niwa-transcript--tool-id-in-range start finish)))
          (push (list (list :id id :source-hash
                            (secure-hash 'sha256 (niwa-history-source (buffer-substring start finish))))
                      (- start begin) (- finish begin)) native))))
    (sort (append batches native) (lambda (a b) (< (cadr a) (cadr b))))))

(defun niwa-selection-image-id (mime data)
  "Return the media identity for MIME and base64 DATA without storing it."
  (secure-hash 'sha256 (concat mime "\0" data)))

(defun niwa-selection-store-image (session mime data &optional staging)
  "Retain a submitted image's MIME and base64 DATA in SESSION by digest.
Use STAGING instead during fork publication."
  (let* ((id (niwa-selection-image-id mime data))
         (items (list (list :mime mime :kind 'image :data data)))
         (record (list :version 1 :id id :tool-use-id "user-image" :items items))
         (dir (or staging (niwa-session-tool-results-directory session))))
    (unless (niwa-tool-media-normalize-items items) (niwa-selection-fail))
    (if dir (niwa-tool-media--write-media-store-record record dir (unless staging session))
      (niwa-tool-media--cache-put id record))
    id))

(defun niwa-selection-prompt-images (session prompt media)
  "Retain the images actually serialized for SESSION in PROMPT from MEDIA."
  (let* ((body (or (plist-get prompt :content) (plist-get prompt :parts)))
         (parts (nreverse (cdr (niwa-attachment--wire body nil)))))
    (when-let* ((images (plist-get prompt :images)))
      (unless (= (length images) (length media)) (error "Unverified image count"))
      (setq parts (cl-map 'list (lambda (item bytes) (cons (cadr item) bytes)) media images)))
    (cl-loop for (mime . data) in parts when (string-prefix-p "image/" mime)
             collect (niwa-selection-store-image session mime data))))

(defun niwa-selection-image (session id)
  "Resolve submitted image ID in SESSION, refusing missing or changed data."
  (let* ((dir (niwa-session-tool-results-directory session))
         (image (car (if dir (niwa-tool-media--read-media-store-record id dir "user-image" session)
                       (plist-get (cdr (assoc id niwa-tool-media--store)) :items)))))
    (unless (and (eq 'image (plist-get image :kind))
                 (equal id (niwa-selection-image-id (plist-get image :mime) (plist-get image :data))))
      (user-error "Cannot verify a selected user image; restore the original session media or clear the conversation"))
    image))

(defun niwa-selection-dispatch (begin end text &optional images)
  "Map authored BEGIN to END to dispatched TEXT and IMAGES, returning the new end.
Store only the changed variant.  Never borrow properties from input."
  (let ((original (buffer-substring-no-properties begin end)))
    (if (and (not images) (equal (string-trim original) (string-trim text))) end
      (save-excursion
        (goto-char end)
        (let ((inhibit-read-only t))
          (insert-before-markers
           (niwa--format-hook-audit-record
            (append (list :type 'transformed-dispatch :length (length original)
                          :digest (secure-hash 'sha256 original) :text (substring-no-properties text))
                    (when images (list :images images))))))
        (point)))))

(defun niwa-selection-copy-images (source staging)
  "Copy current transcript's referenced images from SOURCE into STAGING."
  (dolist (span (niwa-transcript-audit-buffer-spans 'transformed-dispatch))
    (dolist (id (plist-get (plist-get span :record) :images))
      (let ((image (niwa-selection-image source id)))
        (niwa-selection-store-image source (plist-get image :mime) (plist-get image :data)
                                    (file-name-concat staging "tool-results"))))))

(defun niwa-selection-steering (entry text images)
  "Return authored steering ENTRY with acknowledged TEXT and IMAGES."
  (let ((authored (or (plist-get entry :transcript-payload) (plist-get entry :input))))
    (with-temp-buffer
      (insert (niwa-transcript-audit-steering authored))
      (niwa-selection-dispatch (- (point) (length authored)) (point) text images)
      (when-let* ((guest (niwa-transcript-audit-guest-record entry)))
        (insert (niwa--format-hook-audit-record guest)))
      (buffer-string))))

(defun niwa-selection-inherit (text)
  "Persist literal note boundaries in projected TEXT for a child copy.
Measure backwards from each attached audit so leading drawers can move."
  (let ((at 0) parts)
    (while-let ((start (text-property-not-all at (length text) 'niwa-selection-note nil text)))
      (let ((end (next-single-property-change start 'niwa-selection-note text (length text))))
        (push (substring text at end) parts)
        (push (niwa--format-hook-audit-record
               (list :type 'inherited-note :length (- end start)
                     :digest (secure-hash 'sha256 (substring-no-properties text start end)))) parts)
        (setq at end)))
    (let ((copy (if parts (apply #'concat (nreverse (cons (substring text at) parts)))
                  (copy-sequence text))))
      (remove-text-properties 0 (length copy) '(niwa-selection-dispatch nil) copy)
      copy)))

(defun niwa-selection--changes (begin end)
  "Return ordered replacements for trusted metadata within BEGIN and END."
  (let (changes)
    (dolist (span (niwa-transcript-audit-buffer-spans nil begin end))
      (let* ((record (plist-get span :record)) (kind (plist-get record :type))
             (at (niwa-transcript--audit-block-start (current-buffer) (plist-get span :start)))
             (to (niwa-transcript--audit-block-end (current-buffer) (plist-get span :end))))
        (pcase kind
          ('working-context (push (list at to "") changes))
          ('inherited-note
           (let* ((from (- at (plist-get record :length)))
                  (raw (and (>= from begin) (buffer-substring-no-properties from at))))
             (unless (and raw (equal (secure-hash 'sha256 raw) (plist-get record :digest)))
               (niwa-selection-fail))
             (push (list from to (niwa-selection-note (substring raw 1 -1))) changes)))
          ('transformed-dispatch
           (let* ((from (- at (plist-get record :length))) (text (plist-get record :text)))
             (unless (and (>= from begin) (stringp text)
                          (equal (secure-hash 'sha256 (buffer-substring-no-properties from at))
                                 (plist-get record :digest)))
               (niwa-selection-fail))
             (let ((raw (buffer-substring-no-properties from at)))
               (push (list from to (concat (substring raw 0 (- (length raw) (length (string-trim-left raw))))
                                           (propertize (string-trim (substring-no-properties text))
                                                       'niwa-selection-dispatch record)
                                           (substring raw (length (string-trim-right raw)))) record) changes)))))))
    (nreverse changes)))

(defun niwa-selection--sources (groups begin limit &optional task)
  "Index authored parts and GROUPS from BEGIN through LIMIT.
TASK separates an inherited copy from its owner's first prompt; a sealed
part holding a child's task heading supplies it."
  (let* ((origin (niwa-session-artifacts-content-start (current-buffer)))
         (base (niwa-selection-base))
         (at (max begin origin)) (index (niwa-selection--sealed-count))
         (print-level nil) (print-length nil)
         (task (or task (and niwa-selection-sealed (niwa-sealed-frame-task-at niwa-selection-sealed))
                   (and (> begin (point-min)) begin)))
         sources)
    (cl-labels
        ((add (role start end &key data text record)
           (push (list :id (cl-incf index) :role role
                       :begin (+ base (- start origin)) :end (+ base (- end origin))
                       :digest (secure-hash 'sha256 (prin1-to-string (cons role data)))
                       :text text :record record) sources))
         (ordinary (start end)
           (when (< start end)
             (save-excursion
               (save-restriction
                 (narrow-to-region start end)
                 (pcase-dolist (`(,role ,from ,to) (niwa-transcript-segments start end))
                   (unless (memq role '(ignored render-data))
                     (let ((text (string-trim (buffer-substring-no-properties from to))))
                       (unless (string-empty-p text) (add role from to :data text :text (buffer-substring from to))))))))))
         (dialogue (start end)
           (let ((changes (niwa-selection--changes start end)))
             (unless (and task (<= end task))
               (dolist (span (niwa-transcript-audit-buffer-spans 'injected-reminders start end))
                 (let ((record (plist-get span :record)))
                   (dolist (event (plist-get record :items))
                     (unless (niwa-context-delivery-state-p event)
                       (push (list (niwa-transcript--audit-block-start (current-buffer) (plist-get span :start))
                                   (niwa-transcript--audit-block-end (current-buffer) (plist-get span :end))
                                   (niwa--format-hook-audit-record (list :type 'injected-reminders :items (list event)))
                                   nil event) changes))))))
             (dolist (change (cl-stable-sort (nreverse changes) #'< :key #'car))
               (pcase-let ((`(,from ,to ,text . ,metadata) change))
                 (ordinary start from)
                 (cond ((cadr metadata) (add 'event from to :data (cadr metadata) :text text :record (cadr metadata)))
                       ((car metadata)
                        ;; Batched steering can contain trusted attribution blocks.
                        (unless (cl-loop with stop = (+ from (plist-get (car metadata) :length))
                                         for at = from then (next-single-property-change at 'gptel nil stop)
                                         while (< at stop) always (memq (get-text-property at 'gptel) '(nil niwa-hook-audit)))
                          (niwa-selection-fail))
                        (add 'dispatch from to :data (car metadata) :text text :record (car metadata)))
                       ((not (string-empty-p text)) (add 'note from to :data text :text text)))
                 (setq start to)))
             (ordinary start end))))
      (when-let* ((summary (car (niwa-transcript-summary-source at task)))
                  ((<= (cdr summary) (if groups (+ begin (cadar groups)) limit))))
        (push (list 'summary (- (car summary) begin) (- (cdr summary) begin)) groups))
      (dolist (group (append groups '(nil)))
        (let ((to (if group (+ begin (cadr group)) limit)))
          (when (and task (< at task to)) (dialogue at task) (setq at task))
          (when (< at to) (dialogue at to))
          (when group
            (setq at (+ begin (caddr group)))
            (let ((record (car group)))
              (if (eq record 'summary)
                  (let ((text (niwa-transcript-summary-body (cons to at))))
                    ;; The ignored wrapper separates this message from the next user prompt.
                    (add 'summary to at :data text :text (buffer-substring to at)
                         :record (list :type 'summary :text text)))
                (add 'batch to at :text (buffer-substring to at) :record record
                     :data (list (plist-get record :id) (plist-get record :source-hash)
                                 (plist-get record :messages)))))))))
    (vconcat (nreverse sources))))

(defun niwa-selection--sealed-count ()
  "Return the number of dialogue sources sealed before this buffer."
  (if niwa-selection-sealed (niwa-sealed-frame-count niwa-selection-sealed) 0))

(defun niwa-selection--marks ()
  "Return the (COUNT . CHAIN) proof mark after each sealed part."
  (mapcar (lambda (part) (cons (niwa-sealed-part-count part) (niwa-sealed-part-chain part)))
          (niwa-selection-sealed-parts)))

(defun niwa-selection--in-part (part previous function)
  "Call FUNCTION in a copy of sealed PART after PREVIOUS sealed sources.
A child's task heading in PART is marked, as in its live transcript.  The
copy's frame holds only its base, count and task heading position."
  (let ((text (niwa-session-seal-part-text niwa--session part))
        (task (niwa-sealed-frame-task niwa-selection-sealed))
        (begin (niwa-sealed-part-begin part)))
    (with-temp-buffer
      (insert text)
      (setq-local niwa-selection-sealed (niwa-sealed-frame-create :base begin :count previous))
      (when-let* ((at (car task))
                  ((<= begin at))
                  ((< at (niwa-sealed-part-end part)))
                  (heading (+ (niwa-session-artifacts-content-start (current-buffer))
                              (- at begin))))
        (put-text-property heading (1+ heading) 'niwa-agent-task (cdr task))
        (setf (niwa-sealed-frame-task-at niwa-selection-sealed) heading))
      (funcall function))))

(defun niwa-selection--sealed-proof (id)
  "Return the stored proof of sealed source ID."
  (let ((previous 0))
    (cl-loop for part in (niwa-selection-sealed-parts)
             for count = (niwa-sealed-part-count part)
             when (<= id count)
             return (aref (niwa-session-seal-part-proofs niwa--session part) (- id previous 1))
             do (setq previous count))))

(defun niwa-selection--validate (record actual)
  "Check RECORD against ACTUAL tail proofs and sealed proofs.
Return the logical end of the last covered source, or 0.  Sealed proofs are
compared once per receipt and transcript, so a repeated send reads no part."
  (let* ((saved (plist-get record :sources)) (count (plist-get record :frontier))
         (sealed (niwa-selection--sealed-count)) (mark (plist-get record :sealed))
         (first (or (car-safe mark) 0)) (seen (make-hash-table :test #'eql))
         (memo (and (> sealed 0)
                    (or (niwa-sealed-frame-verified niwa-selection-sealed)
                        (setf (niwa-sealed-frame-verified niwa-selection-sealed)
                              (make-hash-table :test #'equal)))))
         (digest (and memo (niwa-selection-digest record)))
         (hit (and memo (gethash digest memo))))
    (unless (and (natnump count) (natnump first) (proper-list-p saved)
                 (= (- count first) (length saved)) (<= first count (+ sealed (length actual)))
                 (or (null mark) (member mark (niwa-selection--marks)))
                 (plist-member record :selection) (proper-list-p (plist-get record :selection))
                 (cl-loop for old in saved for id from (1+ first) always
                          (or (and hit (<= id sealed))
                              (let ((now (if (<= id sealed) (niwa-selection--sealed-proof id)
                                           (aref actual (- id sealed 1)))))
                                (cl-every (lambda (key) (equal (plist-get old key) (plist-get now key)))
                                          '(:id :role :digest))))))
      (niwa-selection-fail))
    (dolist (item (plist-get record :selection))
      (unless (or (and (integerp item) (<= 1 item count) (not (gethash item seen)) (puthash item t seen))
                  (and (eq (car-safe item) :note) (stringp (cadr item)) (null (cddr item))))
        (niwa-selection-fail)))
    (cond ((zerop count) 0)
          ((> count sealed) (plist-get (aref actual (- count sealed 1)) :end))
          (hit)
          ;; The source's own end: a part's end would skip the turn's trailing audits.
          (t (puthash digest (plist-get (niwa-selection--sealed-proof count) :end) memo)))))

(defun niwa-selection-note (text)
  "Return TEXT as literal assistant context, not Org control syntax."
  (propertize (concat "\n" (substring-no-properties text) "\n")
              'gptel 'response 'niwa-history-fragment 'working-note 'niwa-selection-note (list text)))

(defun niwa-selection-resolve (begin limit record &optional groups editing task)
  "Resolve RECORD in BEGIN..LIMIT once, including GROUPS when EDITING.
TASK marks the first owned child prompt after inherited material."
  (let* ((groups (or groups (and (or editing record) (niwa-selection-groups begin limit))))
         (resolved (list :record record :begin begin :groups groups :project (and record t)))
         (sources (and (or editing record) (niwa-selection--sources groups begin limit task)))
         (count (or (plist-get record :frontier) 0)) (sealed (niwa-selection--sealed-count))
         (covered (and record (niwa-selection--validate record sources))))
    (plist-put resolved :sources sources)
    (when (> sealed 0) (plist-put resolved :sealed (car (last (niwa-selection--marks)))))
    (when record
      (plist-put resolved :covered covered)
      (plist-put resolved :end (if (zerop count) begin
                                 (+ (niwa-session-artifacts-content-start (current-buffer))
                                    (max 0 (- covered (niwa-selection-base)))))))
    (when editing
      (plist-put resolved :old
                 (append (mapcar (lambda (item) (if (integerp item) item (cadr item)))
                                 (plist-get record :selection))
                         (number-sequence (1+ count) (+ sealed (length sources))))))
    resolved))

(defun niwa-selection-find-in-parts (function &optional numbers)
  "Return FUNCTION's first non-nil value for a sealed part, newest first.
Call it with each `niwa-sealed-part' in a copy of that part.  A miss reads
every part, or those with NUMBERS, so only explicit lookups and compaction
may ask."
  (cl-loop for (part . older) on (reverse (niwa-selection-sealed-parts))
           thereis (and (or (not numbers) (memql (1+ (length older)) numbers))
                        (niwa-selection--in-part
                         part (if older (niwa-sealed-part-count (car older)) 0)
                         (lambda () (funcall function part))))))

(defun niwa-selection--sealed-prefix (resolved)
  "Return (TEXTS . REST) for RESOLVED's sealed sources.
TEXTS maps each selected sealed id to its (TEXT . RECORD); REST holds the
projected (TEXT . RECORD) items after the covered source, before the logical
`:until' of RESOLVED if any.  Parts are read only when the receipt or the
sealed prefix changed."
  (when-let* ((until (plist-get resolved :until))
              ((< until (or (plist-get resolved :covered) 0))))
    (niwa-selection-fail))
  (let* ((frame niwa-selection-sealed) (record (plist-get resolved :record))
         (covered (or (plist-get resolved :covered) 0))
         (until (plist-get resolved :until))
         (key (list (and record (niwa-selection-digest record)) covered until (niwa-sealed-frame-count frame))))
    (if-let* ((hit (assoc key (niwa-sealed-frame-prefix frame)))) (cdr hit)
      (let ((wanted (seq-filter #'integerp (plist-get record :selection)))
            (texts (make-hash-table)) (previous 0) rest)
        (dolist (part (niwa-sealed-frame-parts frame))
          (let* ((count (niwa-sealed-part-count part)) (from previous)
                 (within (and (< covered (niwa-sealed-part-end part))
                              (or (not until) (< (niwa-sealed-part-begin part) until)))))
            (when (or within
                      (cl-some (lambda (id) (< from id (1+ count))) wanted))
              (niwa-selection--in-part
               part from
               (lambda ()
                 (when (cl-some (lambda (id) (< from id (1+ count))) wanted)
                   (cl-loop for source across (niwa-selection--sources
                                               (niwa-selection-groups (point-min) (point-max))
                                               (point-min) (point-max))
                            for id = (plist-get source :id)
                            when (memq id wanted)
                            do (puthash id (cons (plist-get source :text) (plist-get source :record)) texts)))
                 (when within
                   (let ((start (niwa-session-artifacts-content-start (current-buffer))))
                     (setq rest (append rest (niwa-selection--change-items
                                              (+ start (max 0 (- covered (niwa-sealed-part-begin part))))
                                              (if until (min (point-max) (+ start (- until (niwa-sealed-part-begin part))))
                                                (point-max))))))))))
            (setq previous count)))
        ;; Two keys: a child request projects its inherited copy apart.
        (setf (niwa-sealed-frame-prefix frame)
              (cons (cons key (cons texts rest)) (take 1 (niwa-sealed-frame-prefix frame))))
        (cons texts rest)))))

(defun niwa-selection-sources (resolved)
  "Return every dialogue source of RESOLVED, reading each sealed part once.
Sealed parts always contribute their sources; the tail contributes
RESOLVED's :sources, so RESOLVED must come from an editing resolution."
  (let ((previous 0) sources)
    (dolist (part (niwa-selection-sealed-parts))
      (let ((from previous))
        (niwa-selection--in-part
         part from
         (lambda ()
           (push (niwa-selection--sources (niwa-selection-groups (point-min) (point-max))
                                          (point-min) (point-max))
                 sources))))
      (setq previous (niwa-sealed-part-count part)))
    (apply #'vconcat (nreverse (cons (plist-get resolved :sources) sources)))))

(defun niwa-selection-leading-summary (&optional child)
  "Return the current transcript's leading compaction summary, or nil.
CHILD selects a retained child's summary, which follows its task heading.
The value is (:body TEXT :begin BEGIN :end END :bounds BOUNDS): TEXT is the
stored body, BEGIN and END the logical bounds of its block, and BOUNDS its
`:begin', `:body-begin', `:body-end' and `:end' positions in the buffer, or
nil when the first sealed part holds it.  Reading that part is costly, so
only compaction and fresh seeds may ask a sealed transcript."
  (let ((invocation (and child niwa--agent-invocation)))
    (cl-flet ((summary (live)
                (when-let* ((bounds (if child (niwa-compact-evidence-agent-summary-bounds invocation)
                                      (niwa-session-artifacts-segment-summary-bounds))))
                  (let ((offset (- (niwa-selection-base) (niwa-session-artifacts-content-start (current-buffer)))))
                    (list :body (buffer-substring (plist-get bounds :body-begin) (plist-get bounds :body-end))
                          :begin (+ offset (plist-get bounds :begin)) :end (+ offset (plist-get bounds :end))
                          :bounds (and live bounds))))))
      (or (summary t)
          (when-let* ((part (car (niwa-selection-sealed-parts))))
            (niwa-selection--in-part part 0 (lambda () (summary nil))))))))

(defun niwa-selection-in-task-part (function)
  "Call FUNCTION at a child's sealed task heading in a copy of its part.
Return its value, or nil without a sealed heading.  The first seal holds
the heading, so a logical offset there is a position minus the copy's
content start.  This reads the part, so only compaction may call it."
  (when-let* ((part (car (niwa-selection-sealed-parts)))
              ((niwa-sealed-frame-task niwa-selection-sealed)))
    (niwa-selection--in-part
     part 0 (lambda () (when-let* ((heading (niwa-sealed-frame-task-at niwa-selection-sealed)))
                         (funcall function heading))))))

(defun niwa-selection-skip (resolved ranges)
  "Return RESOLVED leaving logical RANGES out of its projected sealed prefix.
RANGES are ordered plists with :start and :end."
  (if ranges
      (append (list :skip (cl-merge 'list (copy-sequence (plist-get resolved :skip)) (copy-sequence ranges)
                                    #'< :key (lambda (range) (plist-get range :start))))
              resolved)
    resolved))

(defun niwa-selection-project-regions (regions resolved function &optional dispatch)
  "Return FUNCTION applied, in order, to each of REGIONS projected with RESOLVED.
The ranges in RESOLVED's :skip, see `niwa-selection-skip', split the sealed
prefix as REGIONS split the live tail, each kept window becoming its own
projection.  A receipt's selection belongs to the first window, and what it
covers is in none.  DISPATCH is passed to `niwa-selection-project'."
  (let ((body (niwa-session-artifacts-content-start (current-buffer)))
        (base (niwa-selection-base)))
    (cl-loop
     for (begin . end) in regions
     nconc
     (if (not (and niwa-selection-sealed (<= begin body end)))
         (list (funcall function (niwa-selection-project begin end resolved dispatch)))
       (let ((from (or (plist-get resolved :covered) 0)) results)
         (cl-flet ((project (end &rest window)
                     (push (funcall function
                                    (niwa-selection-project
                                     begin end
                                     (append window (and results (list :record nil)) resolved) dispatch))
                           results)
                     (setq begin body)))
         (dolist (range (plist-get resolved :skip))
           (let ((to (plist-get range :start)))
             (when (and (<= from to) (or (< begin body) (< from to)))
               (project body :covered from :until to))
             (setq from (max from (plist-get range :end)))))
         (when (or (< begin body) (< from base) (< body end))
           (project end :covered from))
         (nreverse results)))))))

(defun niwa-selection-call-projected (regions resolved function)
  "Call FUNCTION on REGIONS projected with RESOLVED into a temporary transcript.
FUNCTION receives the projected regions as ranges of that buffer, so range
boundaries stay where `niwa-selection-project-regions' puts them."
  (let ((texts (niwa-selection-project-regions regions resolved #'identity)))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (funcall function (mapcar (lambda (text) (cons (point) (progn (insert text) (point)))) texts)))))

(defun niwa-selection-proof (source)
  "Return the stored proof of dialogue SOURCE."
  (cl-loop for key in '(:id :role :begin :end :digest) append (list key (plist-get source key))))

(defun niwa-selection-edit (resolved items limit)
  "Install ITEMS through LIMIT on ephemeral RESOLVED, returning it."
  (let* ((parts (plist-get resolved :sources))
         (proofs (mapcar #'niwa-selection-proof parts))
         (mark (plist-get resolved :sealed))
         (record (append
                  (list :type 'working-context)
                  (when mark (list :sealed mark))
                  (list :frontier (+ (or (car mark) 0) (length parts)) :sources proofs
                        :selection (mapcar (lambda (item) (if (integerp item) item
                                                          (list :note (substring-no-properties item)))) items)))))
    (plist-put resolved :record record)
    (plist-put resolved :end limit)
    ;; Else the projection adds the sealed sources again.
    (plist-put resolved :covered
               (+ (niwa-selection-base)
                  (- limit (niwa-session-artifacts-content-start (current-buffer)))))
    resolved))

(defun niwa-selection--change-items (cursor end)
  "Return trusted replacements from CURSOR to END as (TEXT . RECORD) items.
RECORD is nil for verbatim text."
  (let (items)
    (dolist (change (niwa-selection--changes cursor end))
      (when (< (car change) cursor) (niwa-selection-fail))
      (push (list (buffer-substring cursor (car change))) items)
      (push (cons (caddr change) (nth 3 change)) items)
      (setq cursor (cadr change)))
    (nreverse (cons (list (buffer-substring cursor end)) items))))

(defun niwa-selection-project (begin end &optional resolved dispatch)
  "Return selected source within BEGIN and END using RESOLVED evidence.
When DISPATCH is supplied, pass each retained transformed input or summary and
its preceding text separately, returning the final remainder.  A sealed
prefix joins the projection when BEGIN precedes the buffer's body."
  (let* ((resolved (or resolved (niwa-working-context-resolve)))
         (record (plist-get resolved :record)) (covered (plist-get resolved :end))
         (start (max (or (plist-get resolved :begin) begin) (niwa-session-artifacts-content-start (current-buffer))))
         ;; The sealed prefix sits at the body start: a region ending there holds it.
         (sealed (and niwa-selection-sealed (<= begin start end)))
         (count (niwa-selection--sealed-count))
         (cursor begin) parts prefix)
    ;; Each lookup of the sealed prefix digests the whole receipt, so do one.
    (cl-labels ((prefix () (or prefix (setq prefix (niwa-selection--sealed-prefix resolved))))
                (source (id)
                  (if (<= id count) (gethash id (car (prefix)))
                    (let ((part (aref (plist-get resolved :sources) (- id count 1))))
                      (cons (plist-get part :text) (plist-get part :record)))))
                (emit (text meta)
                  (if (and dispatch (memq (plist-get meta :type) '(transformed-dispatch summary)))
                      (progn (funcall dispatch meta (apply #'concat (nreverse parts))) (setq parts nil))
                    (push text parts))))
      (when (and record (or sealed (and (< start end) (> covered begin))))
        (unless (and (<= begin start) (<= covered end)) (niwa-selection-fail))
        (push (buffer-substring begin start) parts)
        (dolist (item (plist-get record :selection))
          (if (integerp item)
              (let ((source (source item)))
                (emit (car source) (cdr source)))
            (push (niwa-selection-note (cadr item)) parts)))
        (setq cursor covered))
      (when sealed
        (when (= cursor begin)
          (push (buffer-substring begin start) parts)
          (setq cursor start))
        (pcase-dolist (`(,text . ,meta) (cdr (prefix)))
          (emit text meta)))
      (pcase-dolist (`(,text . ,meta) (niwa-selection--change-items cursor end))
        (emit text meta)))
    (apply #'concat (nreverse parts))))

(defun niwa-selection-segments (begin end)
  "Classify projected BEGIN to END without parsing notes as Org."
  (cl-loop for at = begin then next while (< at end)
           for next = (next-single-property-change at 'niwa-history-fragment nil end)
           append (if (eq (get-text-property at 'niwa-history-fragment) 'working-note)
                      (list (list 'response at next))
                    ;; The scanner expands to whole roles, including adjacent notes.
                    (save-excursion
                      (save-restriction
                        (narrow-to-region at next)
                        (niwa-transcript-segments at next))))))

(provide 'niwa-selection)
;;; niwa-selection.el ends here
