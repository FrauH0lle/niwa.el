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
(autoload 'niwa-working-context--begin "niwa-working-context")
(autoload 'niwa-working-context-resolve "niwa-working-context")
(autoload 'niwa-transcript-summary-body "niwa-transcript")
(autoload 'niwa-transcript-summary-source "niwa-transcript")
(autoload 'niwa-context-delivery-state-p "niwa-context-delivery")

(defun niwa-selection-fail ()
  "Refuse replay without changing the saved selection."
  (user-error "Cannot verify working context; restore the original transcript and use the full topic without a region, or clear the conversation"))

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

(defun niwa-selection--sources (groups begin limit &optional resolved task)
  "Index authored parts and GROUPS from BEGIN through LIMIT.
Keep materialized parts only on RESOLVED.  TASK separates an inherited
copy from its owner's first prompt; never inherit a parent's deliveries."
  (let* ((origin (niwa-session-artifacts-content-start (current-buffer)))
         (at (max begin origin)) (index 0) (print-level nil) (print-length nil)
         (task (or task (and (> begin (point-min)) begin))) sources parts)
    (cl-labels
        ((add (role start end data &optional text record)
           (push (list :id (cl-incf index) :role role :begin (- start origin) :end (- end origin)
                       :digest (secure-hash 'sha256 (prin1-to-string (cons role data)))) sources)
           (when resolved (push (list (or text (buffer-substring start end)) record) parts)))
         (ordinary (start end)
           (when (< start end)
             (save-excursion
               (save-restriction
                 (narrow-to-region start end)
                 (pcase-dolist (`(,role ,from ,to) (niwa-transcript-segments start end))
                   (unless (memq role '(ignored render-data))
                     (let ((text (string-trim (buffer-substring-no-properties from to))))
                       (unless (string-empty-p text) (add role from to text)))))))))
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
                 (cond ((cadr metadata) (add 'event from to (cadr metadata) text (cadr metadata)))
                       ((car metadata)
                        ;; Batched steering can contain trusted attribution blocks.
                        (unless (cl-loop with stop = (+ from (plist-get (car metadata) :length))
                                         for at = from then (next-single-property-change at 'gptel nil stop)
                                         while (< at stop) always (memq (get-text-property at 'gptel) '(nil niwa-hook-audit)))
                          (niwa-selection-fail))
                        (add 'dispatch from to (car metadata) text (car metadata)))
                       ((not (string-empty-p text)) (add 'note from to text text)))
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
                    (add 'summary to at text text (list :type 'summary :text text)))
                (add 'batch to at (list (plist-get record :id) (plist-get record :source-hash)
                                        (plist-get record :messages)) nil record)))))))
    (when resolved (plist-put resolved :parts (vconcat (nreverse parts))))
    (nreverse sources)))

(defun niwa-selection-receipt (groups slots limit &optional begin)
  "Freeze GROUPS with ephemeral editor SLOTS between BEGIN and LIMIT."
  (niwa-selection-freeze groups slots (niwa-selection--sources groups (or begin (point-min)) limit nil
                                                              (when (bound-and-true-p niwa--agent-invocation) (niwa-working-context--begin)))))

(defun niwa-selection-freeze (groups slots sources)
  "Freeze validated GROUPS and SLOTS against the resolved SOURCES."
  (let* ((ids (vconcat (cl-loop for source in sources when (eq (plist-get source :role) 'batch)
                               collect (plist-get source :id))))
         (rest slots) items)
    (unless (= (length slots) (length groups)) (niwa-selection-fail))
    (dolist (source sources)
      (if (eq (plist-get source :role) 'batch)
          (dolist (piece (pop rest))
            (push (if (stringp piece) (list :note (substring-no-properties piece)) (aref ids piece)) items))
        (push (plist-get source :id) items)))
    (list :type 'working-context :frontier (length sources) :sources sources :selection (nreverse items))))

(defun niwa-selection--validate (record actual)
  "Check RECORD against ACTUAL source proofs."
  (let* ((saved (plist-get record :sources)) (count (plist-get record :frontier))
         (seen (make-hash-table :test #'eql)))
    (unless (and (natnump count) (= count (length saved)) (<= count (length actual))
                 (plist-member record :selection) (proper-list-p (plist-get record :selection))
                 (cl-loop for old in saved for now in actual always
                          (cl-every (lambda (key) (equal (plist-get old key) (plist-get now key)))
                                    '(:id :role :digest))))
      (niwa-selection-fail))
    (dolist (item (plist-get record :selection))
      (unless (or (and (integerp item) (<= 1 item count) (not (gethash item seen)) (puthash item t seen))
                  (and (eq (car-safe item) :note) (stringp (cadr item)) (null (cddr item))))
        (niwa-selection-fail)))
    actual))

(defun niwa-selection-note (text)
  "Return TEXT as literal assistant context, not Org control syntax."
  (propertize (concat "\n" (substring-no-properties text) "\n")
              'gptel 'response 'niwa-history-fragment 'working-note 'niwa-selection-note (list text)))

(defun niwa-selection-resolve (begin limit record &optional groups editing task)
  "Resolve RECORD in BEGIN..LIMIT once, including GROUPS when EDITING.
TASK marks the first owned child prompt after inherited material."
  (let* ((groups (or groups (and (or editing record) (niwa-selection-groups begin limit))))
         (resolved (list :record record :begin begin :groups groups :project (and record t)))
         (sources (and (or editing record) (niwa-selection--sources groups begin limit resolved task)))
         (count (or (plist-get record :frontier) 0)))
    (when record (niwa-selection--validate record sources))
    (plist-put resolved :sources sources)
    (when record
      (plist-put resolved :end (if (zerop count) begin
                                 (+ (niwa-session-artifacts-content-start (current-buffer))
                                    (plist-get (nth (1- count) sources) :end)))))
    (when editing
      (plist-put resolved :old
                 (append (mapcar (lambda (item) (if (integerp item) (1- item) (cadr item)))
                                 (plist-get record :selection))
                         (number-sequence count (1- (length sources))))))
    resolved))

(defun niwa-selection-edit (resolved items limit)
  "Install ITEMS through LIMIT on ephemeral RESOLVED, returning it."
  (let ((sources (plist-get resolved :sources)))
    (plist-put resolved :record
               (list :type 'working-context :frontier (length sources) :sources sources
                     :selection (mapcar (lambda (item) (if (integerp item) (1+ item) (list :note item))) items)))
    (plist-put resolved :end limit)
    resolved))

(defun niwa-selection-project (begin end &optional resolved dispatch)
  "Return selected source within BEGIN and END using RESOLVED evidence.
When DISPATCH is supplied, pass each retained transformed input or summary and
its preceding text separately, returning the final remainder."
  (let* ((resolved (or resolved (niwa-working-context-resolve)))
         (record (plist-get resolved :record)) (covered (plist-get resolved :end))
         (start (max (or (plist-get resolved :begin) begin) (niwa-session-artifacts-content-start (current-buffer))))
         (cursor begin) parts)
    (cl-labels ((emit (text meta)
                  (if (and dispatch (memq (plist-get meta :type) '(transformed-dispatch summary)))
                      (progn (funcall dispatch meta (apply #'concat (nreverse parts))) (setq parts nil))
                    (push text parts))))
      (when (and record (< start end) (> covered begin))
        (unless (and (<= begin start) (<= covered end)) (niwa-selection-fail))
        (push (buffer-substring begin start) parts)
        (dolist (item (plist-get record :selection))
          (if (integerp item) (apply #'emit (aref (plist-get resolved :parts) (1- item)))
            (push (niwa-selection-note (cadr item)) parts)))
        (setq cursor covered))
      (dolist (change (niwa-selection--changes cursor end))
        (when (< (car change) cursor) (niwa-selection-fail))
        (push (buffer-substring cursor (car change)) parts)
        (emit (caddr change) (nth 3 change))
        (setq cursor (cadr change))))
    (apply #'concat (nreverse (cons (buffer-substring cursor end) parts)))))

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
