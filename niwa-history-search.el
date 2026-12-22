;;; niwa-history-search.el --- Search filtered saved conversations -*- lexical-binding: t -*-

;;; Commentary:
;; Workspace history access without resuming sessions. Native persistence owns
;; authority and transcript classification owns filtering. This module prepares
;; disposable projections in bounded steps and reuses ordinary resource tools.

;;; Code:

(require 'cl-lib)
(require 'generator)
(require 'niwa-agent-conversation)
(require 'niwa-attachment)
(require 'niwa-session-persistence)
(require 'niwa-tool-media)
(require 'niwa-transport)
(require 'niwa-turn)

;; `niwa-session-output'
(autoload 'niwa-session-output-history-links "niwa-session-output")

;; `niwa-coordination'
(declare-function niwa-coordination-external-task-ids "niwa-coordination" (session))
(autoload 'niwa-coordination-external-task-ids "niwa-coordination")

;; `niwa-execution'
(declare-function niwa-execution--owner-admissible-p
                  "niwa-execution" (owner-context))
(autoload 'niwa-execution--owner-admissible-p "niwa-execution")

;; `niwa-pipeline'
(declare-function niwa-pipeline-handler-resumable "niwa-pipeline" (function))
(autoload 'niwa-pipeline-handler-resumable "niwa-pipeline")

;; `niwa-resource'
(declare-function niwa-resource-conversation-document "niwa-resource" (address text))
(declare-function niwa-resource-encode-component "niwa-resource" (value))
(declare-function niwa-resource-error-message
                  "niwa-resource" (failure &optional address private-paths))
(declare-function niwa-resource-text-document "niwa-resource" (address text))

;; `niwa-session-artifacts'
(autoload 'niwa-session-artifacts-valid-range-p "niwa-session-artifacts")

;; `niwa-session-seal'
(autoload 'niwa-session-seal-join "niwa-session-seal")
(autoload 'niwa-session-seal-transcript-text "niwa-session-seal")

;; `niwa-session-publication'
(declare-function niwa-session-publication--valid-published-path-p
                  "niwa-session-publication" (path))
(autoload 'niwa-session-publication--valid-published-path-p "niwa-session-publication")
(declare-function niwa-session-publication-read-batch
                  "niwa-session-publication" (directories listings))
(autoload 'niwa-session-publication-read-batch "niwa-session-publication")

;; `niwa-tool-fs-read'
(autoload 'niwa-tool-fs-read-attachment "niwa-tool-fs-read")
(declare-function niwa-tool-fs-read--virtual-text
                  "niwa-tool-fs-read" (text args address))

;; `niwa-tool-fs-search'
(declare-function niwa-tool-fs-search--documents
                  "niwa-tool-fs-search" (callback args descriptor operation))
(declare-function niwa-tool-fs-search--glob-names "niwa-tool-fs-search" (pattern rows))
(declare-function niwa-tool-fs-search-grep
                  "niwa-tool-fs-search" (callback args))
(defvar niwa-tool-fs-search--resource-address)
(defvar niwa-tool-fs-search--resource-dispatching)
(defvar niwa-tool-fs-search--teardown)

(defconst niwa-history-search--cache-limit (* 64 1024 1024)
  "Maximum retained projection payload bytes; not a process memory limit.")

(defvar niwa-history-search--cache (make-hash-table :test #'equal)
  "Verified non-owner projections by logical path: (PROOF SIZE PARTS).")

(defvar niwa-history-search--cache-bytes 0
  "Payload bytes retained in `niwa-history-search--cache'.")

(defvar-local niwa-history-search--archive nil
  "One (OWNER PROOF PARTS SIZE) prefix for grep in the live root only.
Never put these private projections in the workspace search cache.")

(defun niwa-history-search--forget (key)
  "Discard the cached projection for KEY and its payload charge."
  (when-let* ((old (gethash key niwa-history-search--cache)))
    (cl-decf niwa-history-search--cache-bytes (cadr old))
    (remhash key niwa-history-search--cache)))

(defun niwa-history-search--payload-size (parts)
  "Count the retained string bytes in projected PARTS."
  (cl-loop for part in parts sum
           (cl-loop for value in part when (stringp value) sum (string-bytes value))))

(defun niwa-history-search--make-room (size)
  "Return non-nil if SIZE fits, evicting public entries as necessary.
Count live charges only on admission.  No registry keeps private data or
needs cleanup when a root dies or loses its buffer-local state."
  (let ((available niwa-history-search--cache-limit))
    (dolist (buffer (buffer-list))
      (when-let* ((archive (buffer-local-value 'niwa-history-search--archive buffer)))
        (cl-decf available (nth 3 archive))))
    (when (> (+ niwa-history-search--cache-bytes size) available)
      (clrhash niwa-history-search--cache)
      (setq niwa-history-search--cache-bytes 0))
    (<= size available)))

(defun niwa-history-search--remember (key proof parts)
  "Remember public PARTS for KEY and PROOF within the payload bound."
  (niwa-history-search--forget key)
  (let ((size (niwa-history-search--payload-size parts)))
    (when (niwa-history-search--make-room size)
      (puthash key (list proof size parts) niwa-history-search--cache)
      (cl-incf niwa-history-search--cache-bytes size))))

(defun niwa-history-search--observed-root (caller sid)
  "Return the committed publication and sidecar for CALLER's permitted SID."
  (let* ((allowed (niwa-coordination-external-task-ids caller))
         (workspace (niwa-session-workspace (niwa-session-audit-target caller)))
         (root (niwa-session-artifacts-sessions-dir workspace)))
    (unless (and (stringp sid) (string-match-p "\\`[^./][^/]*\\'" sid)
                 (or (not allowed) (member sid allowed)))
      (error "Saved conversation is unavailable"))
    (let ((path (file-name-concat root sid)))
      (unless (and (file-directory-p path) (not (file-symlink-p path))
                   (file-in-directory-p path root))
        (error "Saved conversation is unavailable"))
      (niwa-session-durability-with-transaction
        (let* ((row (cdar (niwa-session-persistence--observe-directories (list (list path)))))
               (observation (plist-get row :publication-read))
               (entry (niwa-session-persistence--discover-entry
                       path (niwa-session-authority-mode-for-workspace workspace)
                       (plist-get row :controls) (plist-get row :listing) observation))
               (data (plist-get observation :sidecar-data)))
          (unless (and (plist-get entry :publication)
                       (not (eq (plist-get entry :kind) 'incompatible))
                       (equal sid (plist-get data :session-id)))
            (error "Saved conversation is unavailable"))
          (list (plist-get entry :publication) data))))))

(defun niwa-history-search-inherited-end ()
  "Return the end of the proved inherited prefix in this restored segment.
Never extrapolate from a prompt count or a matching suffix."
  (niwa-history-search--prefix-end (niwa-transcript-leading-property "NIWA_INHERITED")))

(defconst niwa-history-search--prefix-regexp "\\`\\([0-9]+\\) \\([0-9a-f]\\{64\\}\\)\\'"
  "Length and SHA-256 of a copied transcript prefix.")

(defun niwa-history-search--prefix-end (proof)
  "Verify PROOF against the current segment body and return its prefix end."
  (let ((start (niwa-session-artifacts-content-start (current-buffer))))
    (unless (and (stringp proof) (string-match niwa-history-search--prefix-regexp proof))
      (error "Missing inherited transcript boundary"))
    (let ((end (+ start (string-to-number (match-string 1 proof))))
          (digest (match-string 2 proof)))
      (unless (and (<= end (point-max))
                   (equal digest (secure-hash 'sha256 (buffer-substring-no-properties start end))))
        (error "Inherited transcript boundary changed"))
      end)))

(defun niwa-history-search-range-name (publication sid proof)
  "Resolve PROOF to one immutable transcript in SID's PUBLICATION.
Only compare recorded provenance; never open a path taken from PROOF."
  (let ((published (plist-get proof :published))
        (digest (plist-get proof :sha256))
        matches)
    (when (and (equal sid (plist-get proof :session-id)) digest
               (stringp published) (niwa-session-publication--valid-published-path-p published))
      (dolist (entry (plist-get publication :artifacts))
        (when (and (niwa-session-artifacts-segment-number (car entry))
                   (or (equal digest (plist-get (cdr entry) :sha256))
                       (equal digest (plist-get (cdr entry) :migrated-from-sha256)))
                   (string-suffix-p (concat "/" published) (plist-get (cdr entry) :published)))
          (push (car entry) matches))))
    (unless (length= matches 1) (error "Unverified transcript evidence"))
    (car matches)))

(defun niwa-history-search--restore (bytes)
  "Restore verified transcript BYTES into the empty current buffer."
  ;; Starting Org on populated storage scans the whole segment for settings.
  (niwa--transcript-org-mode)
  (insert (decode-coding-string bytes 'utf-8-unix))
  (niwa-transcript-restore-properties))

(defun niwa-history-search--bytes (publication logical)
  "Return verified LOGICAL bytes from PUBLICATION without exposing paths."
  (condition-case nil
      (niwa-session-artifacts--read-published-artifact publication logical)
    (error (error "Published conversation unavailable or failed verification"))))

(defun niwa-history-search-restore-artifact (publication logical)
  "Restore verified LOGICAL from PUBLICATION into the empty current buffer."
  (niwa-history-search--restore-segment
   publication logical (niwa-history-search--bytes publication logical)))

(defun niwa-history-search--restore-segment (publication logical bytes)
  "Restore LOGICAL's verified BYTES, after its sealed parts in PUBLICATION.
A sealed root segment is restored uncut, as it was before sealing."
  (let* ((number (niwa-session-artifacts-segment-number logical))
         (parts (and number
                     (cl-loop for (name . _) in (plist-get publication :artifacts)
                              for part = (niwa-session-artifacts-part-number name)
                              when (eql (car part) number) collect (cons (cdr part) name)))))
    (if (not parts) (niwa-history-search--restore bytes)
      (cl-flet ((text (bytes) (with-temp-buffer (niwa-history-search--restore bytes) (buffer-string))))
        (niwa--transcript-org-mode)
        (insert (niwa-session-seal-join
                 (mapcar (lambda (part) (text (niwa-history-search--bytes publication (cdr part))))
                         (sort parts :key #'car))
                 (text bytes)))))))

(defun niwa-history-search--private-start (data number)
  "Find the first position in segment NUMBER owned by the session in DATA.
A fork copies earlier segments and its source's prefix, not their grants."
  (if (not (plist-get data :forked-from-session-id)) (point-min)
    (pcase (plist-get data :history-copy-boundary)
      (`(,sid ,segment ,proof)
       (when (and (equal sid (plist-get data :session-id)) (integerp segment) (> segment 0)
                  (stringp proof) (string-match-p niwa-history-search--prefix-regexp proof))
         (ignore-errors
           (cond
            ((= number segment) (niwa-history-search--prefix-end proof))
            ((and (> number segment) (equal (niwa-transcript-leading-property "NIWA_SESSION_ID") sid))
             (niwa-history-search-inherited-end)))))))))

(defun niwa-history-search--turn-links (number owner private)
  "Bind segment NUMBER's output destinations to OWNER after PRIVATE."
  (let ((logical (format "segment-%04d.chat.org" number)))
    (lambda (start id facts)
      (niwa-session-output-history-links (and private (>= start private) owner) logical id facts))))

(defun niwa-history-search--project-range (number data start end caller &optional turn)
  "Project START to END of authorized segment NUMBER under DATA for CALLER."
  (let* ((owner (and caller (plist-get data :session-id)
                     (equal (niwa-session-session-id caller) (plist-get data :session-id)) caller))
         (private (and owner (niwa-history-search--private-start data number))))
    (niwa-agent-conversation-project-range start end owner private nil
                                           (and turn (niwa-history-search--turn-links number owner private)))))

(defun niwa-history-search--bounds (number first prompt prompts points inherited)
  "Verify PROMPT's part in segment NUMBER, starting in FIRST.
Use the restored PROMPTS, completion POINTS and proved INHERITED boundary."
  (let* ((completion (or (plist-get prompt :continuation) prompt))
         (fork (plist-get completion :fork-point-id))
         (file-turn (plist-get prompt :file-turn))
         (actual (and (= first number) (nth (1- file-turn) prompts)))
         (start (if (= first number) (plist-get actual :pos) inherited))
         (end (point-max)))
    (when (= number (or (plist-get completion :segment) first))
      (let* ((matches (seq-filter (lambda (p) (equal (plist-get p :fork-point-id) fork)) points))
             (point (car matches)))
        (unless (and fork (length= matches 1) (eql number (plist-get point :segment))
                     (equal (plist-get prompt :exchange-id) (or (plist-get point :exchange-id) fork))
                     (eql file-turn (plist-get point :file-turn))
                     (eql (plist-get prompt :cum-turn) (plist-get point :cum-turn)))
          (error "Cannot verify exchange completion"))
        (setq end (plist-get point :record-start))))
    (unless (and start (<= start end)
                 (not (seq-some (lambda (p) (< start (plist-get p :pos) end)) prompts)))
      (error "Cannot verify exchange boundaries"))
    (list start end (when actual (niwa-agent-conversation-redact-media (plist-get actual :preview))))))

(defun niwa-history-search--part (publication number first prompt caller data &optional links)
  "Project segment NUMBER of PROMPT from PUBLICATION, starting in FIRST.
Apply CALLER's audience under sidecar DATA.  LINKS admits private attachments."
  (with-temp-buffer
    (niwa-history-search-restore-artifact publication (format "segment-%04d.chat.org" number))
    (pcase-let ((`(,start ,end ,_)
                 (niwa-history-search--bounds
                  number first prompt (niwa-session-artifacts-collect-prompts (current-buffer))
                  (niwa-session-artifacts-fork-point-spans (current-buffer))
                  (unless (= first number) (niwa-history-search-inherited-end)))))
      (let ((text (niwa-history-search--project-range number data start end caller t)))
        (if-let* (links ((= number first)) ((plist-get prompt :attachments))
                  ((equal (niwa-session-session-id caller) (plist-get data :session-id)))
                  (private (niwa-history-search--private-start data number)) ((>= start private))
                  (rows (niwa-attachment-rows caller prompt (niwa-attachment-identities data))))
            (concat text "\n\nAttachments:\n" (mapconcat #'caddr rows "\n"))
          text)))))

(defun niwa-history-search--unique-prompt (data id key)
  "Find the one (SEGMENT . PROMPT) in DATA whose KEY returns ID."
  (let (match)
    (dolist (entry (plist-get data :prompt-index))
      (dolist (prompt (cdr entry))
        (when (equal id (funcall key prompt))
          (when match (error "Saved exchange is unavailable"))
          (setq match (cons (car entry) prompt)))))
    (unless (and (stringp id) match)
      (error "Saved exchange is unavailable"))
    match))

(defun niwa-history-search--exchange (publication data id caller &optional links)
  "Project exchange ID from PUBLICATION and DATA for CALLER with optional LINKS."
  (let ((key (lambda (item) (plist-get item :exchange-id))))
    (pcase-let* ((`(,first . ,prompt) (niwa-history-search--unique-prompt data id key))
                 (completion (or (plist-get prompt :continuation) prompt))
                 (last (or (plist-get completion :segment) first)))
      (unless (and (stringp (plist-get completion :fork-point-id))
                   (<= 1 first last (plist-get data :current-segment)))
        (error "Unverified or incomplete exchange"))
      (string-join
       (cl-loop for number from first to last
                for part = (niwa-history-search--part publication number first prompt caller data links)
                unless (string-empty-p part) collect part) "\n\n"))))

;;;###autoload
(defun niwa-history-search-fork-origin (caller sid point)
  "Return the verified exchange ID in SID for CALLER's fork POINT, or nil."
  (when (stringp point)
    (ignore-errors
      (pcase-let ((`(,publication ,data) (niwa-history-search--observed-root caller sid)))
        (let* ((key (lambda (item) (plist-get (or (plist-get item :continuation) item) :fork-point-id)))
               (match (niwa-history-search--unique-prompt data point key))
               (id (plist-get (cdr match) :exchange-id)))
          (and (niwa-history-search--exchange publication data id caller) id))))))

(defun niwa-history-search-read-evidence (caller sid citation)
  "Read saved root CITATION for CALLER from SID without resuming it.
Resolve the exchange ID or exact artifact proof in one verified head,
never against the live buffer."
  (pcase-let ((`(,publication ,data) (niwa-history-search--observed-root caller sid)))
    (if (stringp citation)
        (niwa-history-search--exchange publication data citation caller)
      (with-temp-buffer
        (let ((name (niwa-history-search-range-name publication sid citation)))
          (niwa-history-search-restore-artifact publication name)
          (niwa-history-search--project-range
           (niwa-session-artifacts-segment-number name) data (point-min) (point-max) caller))))))

(defun niwa-history-search--segments (publication data)
  "Check that PUBLICATION contains all segments indexed by DATA."
  (let ((segments (niwa-session-artifacts--cold-segments publication))
        (last (plist-get data :current-segment)))
    (unless (and segments (equal (length segments) last)
                 (cl-loop for logical in segments for n from 1
                          always (= n (niwa-session-artifacts-segment-number logical))))
      (error "Incomplete saved conversation"))
    segments))

(iter-defun niwa-history-search--prepare (workspace allowed-ids caller directory)
  "Yield saved WORKSPACE history for CALLER limited to ALLOWED-IDS if set.
For grep, project verified segments into DIRECTORY and yield their maps."
  (let* ((root (niwa-session-artifacts-sessions-dir workspace))
         (mode (niwa-session-authority-mode-for-workspace workspace))
         (skipped 0) entries rows sources maps)
    (iter-yield 'discovery)
    (when (file-directory-p root)
      (setq entries (if allowed-ids
                        (mapcar (lambda (id) (file-name-concat root id)) allowed-ids)
                      (directory-files root t "\\`[^.]" t))))
    (while entries
      (let ((batch (seq-take entries 32)) entries-valid)
        (setq entries (nthcdr (length batch) entries))
        (dolist (path batch)
          (iter-yield 'discovery)
          (when (and (file-directory-p path)
                     (not (file-symlink-p (directory-file-name path)))
                     (file-in-directory-p path root))
            (push path entries-valid)))
        (setq entries-valid (nreverse entries-valid))
        (niwa-session-durability-with-transaction
          (iter-yield 'discovery)
          (let ((controls (niwa-session-persistence--control-artifacts entries-valid))
                listings observations)
            (iter-yield 'discovery)
            (setq listings (niwa-session-persistence--lease-listings entries-valid))
            (iter-yield 'discovery)
            (setq observations
                  (niwa-session-publication-read-batch entries-valid listings))
            (dolist (path entries-valid)
              (iter-yield 'discovery)
              (let* ((sid (file-name-nondirectory path))
                     (observation (cdr (assoc path observations)))
                     (data (plist-get observation :sidecar-data))
                     (entry (ignore-errors
                              (niwa-session-persistence--discover-entry
                               path mode (cdr (assoc path controls)) (cdr (assoc path listings)) observation)))
                     (publication (plist-get entry :publication)))
                (if-let* ((publication) ((not (eq (plist-get entry :kind) 'incompatible)))
                          ((equal sid (plist-get data :session-id))) ((not (equal sid "current")))
                          (segments (ignore-errors (niwa-history-search--segments publication data))))
                    (push (list (concat "sessions://" (niwa-resource-encode-component sid) "/history/")
                                sid data publication segments) rows)
                  (cl-incf skipped))))))))
    (setq rows (sort rows :key #'cadr :lessp #'string-lessp))
    (when directory
      (make-directory (file-name-concat directory "history"))
      (pcase-dolist (`(,_ ,sid ,data ,publication ,segments) rows)
        (dolist (logical segments)
          (push (list sid data publication logical (cdr (assoc logical (plist-get publication :artifacts))))
                sources)))
      (setq sources (nreverse sources))
      (let (parts damaged-sid)
        (while sources
          (iter-yield 'reads)
          (let* ((batch (seq-take sources 32))
                 (results (niwa-session-control-fs-run-program
                           (mapcar (lambda (item)
                                     (list :op 'read :path (plist-get (nth 4 item) :published)
                                           :coding 'no-conversion :optional t)) batch))))
            (pcase-dolist (`(,sid ,data ,publication ,logical ,artifact) batch)
              (pop sources)
              (let* ((read-result (pop results))
                     (bytes (pcase (plist-get read-result :status)
                              ('ok (plist-get read-result :value))
                              ((or 'absent 'failed) nil)
                              (_ (error "Saved conversation batch unavailable"))))
                     (digest (and bytes (secure-hash 'sha256 bytes)))
                     (number (niwa-session-artifacts-segment-number logical))
                     (key (file-name-concat root sid logical))
                     (proof (cons (plist-get publication :head) digest))
                     (cached (gethash key niwa-history-search--cache))
                     (owner (equal sid (niwa-session-session-id caller))))
                ;; Segments of one SID are contiguous, even across read batches.
                (cond
                 ((equal damaged-sid sid))
                 ((not (and digest (equal digest (plist-get artifact :sha256))
                            (niwa-session-artifacts-valid-range-p logical artifact bytes)))
                  (setq damaged-sid sid parts nil)
                  (cl-incf skipped)
                  (dolist (name (niwa-session-artifacts--cold-segments publication))
                    (niwa-history-search--forget (file-name-concat root sid name))))
                 ((and (not owner) (equal proof (car cached))) (push (nth 2 cached) parts))
                 (t
                  (iter-yield 'restoration)
                  (let ((buffer (generate-new-buffer " *history-projection*")))
                    (unwind-protect
                        (progn
                          (with-current-buffer buffer
                            (niwa-history-search--restore-segment publication logical bytes))
                          (iter-yield 'projection)
                          (with-current-buffer buffer
                            (push (niwa-history-search--turn-parts number data (and owner caller) t t) parts))
                          (unless (or owner (with-current-buffer buffer
                                              (string-search niwa-tool-media--data-open (buffer-string))))
                            (niwa-history-search--remember key proof (car parts))))
                      (kill-buffer buffer)))))
                (when (and (not (equal damaged-sid sid)) (= number (plist-get data :current-segment)))
                  (iter-yield 'temporary-preparation)
                  (let* ((name (niwa-resource-encode-component sid))
                         (result (iter-yield-from
                                  (niwa-history-search--root-document
                                   (concat "sessions://" name "/history/root") (apply #'append (nreverse parts)))))
                         (coding-system-for-write 'utf-8-unix))
                    (write-region (cdar (plist-get result :resource-search-documents)) nil
                                  (file-name-concat directory "history" name) nil 'silent)
                    (push (cons (concat "history/" name) (cdar (plist-get result :resource-search-maps))) maps)
                    (setq parts nil)))))))
        (when (and damaged-sid (null maps))
          (error "Published conversation failed verification"))))
    (iter-yield (list :ready (list :rows rows :maps (nreverse maps)) :skipped skipped))))

(defun niwa-history-search--listing (rows)
  "Render bounded saved titles from ROWS, never prompt previews."
  (if rows
      (mapconcat (lambda (row)
                   (let ((data (nth 2 row)))
                     (format "%s  saved %s  %s" (car row) (or (plist-get data :updated-at) "unknown")
                             (truncate-string-to-width
                              (replace-regexp-in-string "[[:cntrl:]]" " " (or (plist-get data :session-name) ""))
                              120 nil nil "..."))))
                 rows "\n")
    "No saved workspace history"))

(defun niwa-history-search-project-segment (number data &optional caller)
  "Project authorized segment NUMBER under verified sidecar DATA for CALLER.
Without CALLER, omit participant-only evidence.
After the first, a segment can inherit a copy.  Missing or changed proof
must keep the evidence visible, never discard a possibly original message."
  (let ((start (if (= number 1) (point-min)
                 (condition-case nil (niwa-history-search-inherited-end) (error nil)))))
    (concat (unless start "[Inherited boundary unverified; possible repetitions.]\n\n")
            (niwa-history-search--project-range number data (or start (point-min)) (point-max) caller))))

(defun niwa-history-search--turn-parts (number data caller bodies &optional root attachments)
  "Collect indexed exchange parts in restored segment NUMBER under DATA.
Only project BODIES for CALLER on content search.  Each row contains an
ID, a newly observed prompt preview and optional text.  A failed part
invalidates the whole exchange, not just this segment.  For ROOT, keep
standalone evidence between exchanges with no ID.  ATTACHMENTS requests
the originating prompt for each proved private exchange."
  (let* ((prompts (niwa-session-artifacts-collect-prompts (current-buffer)))
         (points (niwa-session-artifacts-fork-point-spans (current-buffer)))
         (inherited (and (> number 1) (ignore-errors (niwa-history-search-inherited-end))))
         (classified (and bodies (niwa-transcript-segments (point-min) (point-max))))
         (owner (and caller (equal (niwa-session-session-id caller) (plist-get data :session-id)) caller))
         (private (and owner (niwa-history-search--private-start data number)))
         (cursor (or inherited (point-min))) ranges rows)
    (dolist (entry (plist-get data :prompt-index))
      (let ((first (car entry)))
        (dolist (prompt (cdr entry))
          (let* ((id (plist-get prompt :exchange-id))
                 (last (or (plist-get (plist-get prompt :continuation) :segment) first)))
            (when (<= first number last)
              (if-let* ((id) ((<= last (plist-get data :current-segment)))
                        (bounds (ignore-errors (niwa-history-search--bounds number first prompt prompts points inherited))))
                  (push (append (cons id bounds)
                                (when (and attachments (= first number) owner private (>= (car bounds) private))
                                  (list prompt))) ranges)
                (push (list id :incomplete) rows)))))))
    (when (and root (> number 1) (not inherited))
      (push '(nil nil "[Inherited boundary unverified; possible repetitions.]") rows))
    (cl-labels ((project (start end)
                  (while (and classified (<= (nth 2 (car classified)) start)) (pop classified))
                  (when (and bodies classified (< start end))
                    (niwa-agent-conversation-project-range
                     start end owner private classified
                     (unless root (niwa-history-search--turn-links number owner private))))))
      (pcase-dolist (`(,id ,start ,end ,preview . ,prompt) (sort ranges :key #'cadr :lessp #'<))
        (when (< start cursor) (error "Overlapping exchange evidence"))
        (when (and root (< cursor start)) (push (list nil nil (project cursor start)) rows))
        (push (append (list id preview (project start end)) prompt) rows)
        (setq cursor end))
      (when root (push (list nil nil (project cursor (point-max))) rows)))
    (nreverse rows)))

(defun niwa-history-search--live-parts (publication logical project)
  "Project live root hits, withholding citations for unsaved changes.
PROJECT identifies ranges by their recorded IDs.  Check each against
the same ID in PUBLICATION's LOGICAL segment, never search by text."
  (let ((parts (funcall project)) (digests (make-hash-table :test #'equal)))
    (when (seq-some #'car parts)
      (with-temp-buffer
        (niwa-history-search-restore-artifact publication logical)
        (pcase-dolist (`(,id ,_ ,text) (funcall project))
          (when (and id text) (puthash id (secure-hash 'sha256 text) digests))))
      (pcase-dolist (`(,id ,_ ,text) parts)
        (when (and id text (not (equal (gethash id digests) (secure-hash 'sha256 text))))
          (push (list id :incomplete) parts))))
    parts))

(defun niwa-history-search--call-live (buffer caller function)
  "Call FUNCTION in CALLER's live root BUFFER, restored uncut when sealed."
  (if (not (buffer-local-value 'niwa-selection-sealed buffer))
      (with-current-buffer buffer (funcall function))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (insert (niwa-session-seal-transcript-text caller))
      (funcall function))))

(iter-defun niwa-history-search--root-document (root parts)
  "Map visible lines of PARTS to ROOT and their verified exchanges."
  (let ((bad (make-hash-table :test #'equal))
        (base (concat (file-name-directory root) "turns/")) texts links)
    (pcase-dolist (`(,id ,preview ,_) parts)
      (when (eq preview :incomplete) (puthash id t bad)))
    (pcase-dolist (`(,id ,_ ,text) parts)
      (when (and text (not (string-empty-p text)))
        (when texts (push root links))
        (push text texts)
        (let ((target (if (and id (not (gethash id bad))) (concat base id) root))
              (start 0))
          (push target links)
          (while (setq start (string-search "\n" text start))
            (push target links)
            (cl-incf start)))
        (iter-yield 'turn-links)))
    (let* ((result (niwa-resource-conversation-document root (string-join (nreverse texts) "\n\n")))
           (document (cdar (plist-get result :resource-search-maps))))
      ;; The first document selects link mode even when its transcript is empty.
      (plist-put document :turn-links (vconcat (nreverse links)))
      (iter-yield 'snapshot)
      result)))

(defun niwa-history-search--turn-results (base parts operation)
  "Combine PARTS in source order for OPERATION on BASE."
  (let ((texts (make-hash-table :test #'equal))
        (bad (make-hash-table :test #'equal)) rows docs maps)
    (pcase-dolist (`(,id ,preview ,text) parts)
      (when (eq preview :incomplete) (puthash id t bad))
      (when (and text (not (string-empty-p text))) (push text (gethash id texts))))
    (pcase-dolist (`(,id ,preview ,_) parts)
      (when (and preview (not (gethash id bad)))
        (let ((link (concat base id)))
          (push (list link id preview) rows)
          (when (eq operation 'grep)
            (let ((text (string-join (nreverse (gethash id texts)) "\n\n"))
                  (name (concat "turns/" id)))
              (push (cons name text) docs)
              (push (cons name (niwa-resource-text-document link text)) maps))))))
    (let ((warning (unless (hash-table-empty-p bad)
                     "Incomplete: some exchanges are unverified; inspect the root transcript.")))
      (pcase operation
        ('read (concat (when warning (concat warning "\n"))
                       (if rows (mapconcat (lambda (row) (concat (propertize (car row) 'niwa-history-link t)
                                                                 "\t" (nth 2 row))) (nreverse rows) "\n")
                         "No verified root exchanges")))
        ('glob (list :rows (nreverse rows) :warning warning))
        ('grep (list :address base :resource-search-documents docs :resource-search-maps maps
                     :resource-search-warning warning))))))

(iter-defun niwa-history-search--archive-parts (caller publication data segments)
  "Yield reversed root grep parts for CALLER's archived SEGMENTS.
Verify every read against PUBLICATION, even on a hit.  Only the live
segment's index may change in DATA without invalidating the prefix."
  (let* ((live (niwa-session-root-buffer caller))
         (last (plist-get data :current-segment))
         (digests (mapcar (lambda (name)
                            (plist-get (cdr (assoc name (plist-get publication :artifacts))) :sha256))
                          segments))
         (proof (and (not (memq nil digests))
                     (list (plist-get data :session-id) digests
                           (plist-get data :forked-from-session-id)
                           (plist-get data :history-copy-boundary)
                           (assq-delete-all last (copy-sequence (plist-get data :prompt-index))))))
         (cache (and proof (buffer-live-p live) (eq caller (buffer-local-value 'niwa--session live))
                     (buffer-local-value 'niwa-history-search--archive live)))
         (hit (and (eq caller (car cache)) (equal proof (cadr cache))))
         (size 0) parts)
    (dolist (logical segments)
      (iter-yield 'restoration)
      (let ((bytes (niwa-history-search--bytes publication logical)))
        (unless hit
          (with-temp-buffer
            (niwa-history-search--restore-segment publication logical bytes)
            ;; Media references resolve against a separate, mutable store.
            (when (and proof (string-search niwa-tool-media--data-open (buffer-string))) (setq proof nil))
            (push (niwa-history-search--turn-parts
                   (niwa-session-artifacts-segment-number logical) data caller t t) parts))
          (cl-incf size (niwa-history-search--payload-size (car parts))))))
    (unless (and (buffer-live-p live) (eq live (niwa-session-root-buffer caller))
                 (or (not hit) (eq caller (buffer-local-value 'niwa--session live)))
                 (eql last (niwa-session-current-segment caller)))
      (error "Live root conversation changed or unavailable"))
    (if hit (copy-sequence (nth 2 cache))
      (with-current-buffer live
        (when (eq niwa--session caller)
          (let ((print-level nil) (print-length nil))
            (cl-incf size (string-bytes (prin1-to-string proof))))
          (setq niwa-history-search--archive nil)
          (when (and proof (niwa-history-search--make-room size))
            (setq niwa-history-search--archive (list caller proof (copy-sequence parts) size)))))
      parts)))

(defun niwa-history-search--conversation-proof (publication data)
  "Return the committed inputs to a root projection from PUBLICATION and DATA.
Keep the exact immutable transcript and output entries, but compare only
the sidecar facts that identify the source, exchanges and private links.
An agent or queue save republishes the sidecar even between read steps."
  (cons (cl-remove "session.meta.eld" (plist-get publication :artifacts)
                   :key #'car :test #'equal)
        (mapcar (lambda (key) (plist-get data key))
                '(:session-id :workspace :target-incarnation :current-segment
                  :prompt-index :forked-from-session-id :history-copy-boundary
                  :output-bindings))))

(defun niwa-history-search--live-proof (caller)
  "Identify CALLER's live segment, including text and property edits."
  (let ((buffer (niwa-session-root-buffer caller)))
    (when (buffer-live-p buffer)
      (list buffer (niwa-session-current-segment caller) (buffer-modified-tick buffer)))))

(iter-defun niwa-history-search--conversation (caller components root operation &optional links)
  "Yield CALLER's conversation for COMPONENTS at ROOT for OPERATION and LINKS."
  (pcase-let* ((`(,publication ,data) (niwa-history-search--observed-root caller (car components)))
               (segments (niwa-history-search--segments publication data))
               (attachments (equal (cadr components) "attachments"))
               (listing (and (not attachments) (eq operation 'read) (not (cddr components))))
               (turns (equal (caddr components) "turns"))
               (own (equal (niwa-session-session-id caller) (car components)))
               (last (plist-get data :current-segment))
               (live-proof nil)
               (parts nil))
    (cond
     ((and turns (nth 3 components))
      (push (niwa-history-search--exchange publication data (nth 3 components) caller links) parts))
     ((not listing)
      (when (and own (not turns) (not attachments) (eq operation 'grep) (> last 1))
        (setq parts (iter-yield-from
                     (niwa-history-search--archive-parts caller publication data (butlast segments)))
              segments (last segments)))
      (dolist (logical segments)
        (iter-yield 'restoration)
        (let* ((number (niwa-session-artifacts-segment-number logical))
               (project (lambda ()
                          (if (or turns attachments (eq operation 'grep))
                              (niwa-history-search--turn-parts
                               number data caller (and (not attachments) (eq operation 'grep))
                               (not (or attachments turns)) attachments)
                            (niwa-history-search-project-segment number data caller))))
               (part (if (and own (not turns) (not attachments) (= number last))
                         (progn
                           (setq live-proof (niwa-history-search--live-proof caller))
                           (unless (eql last (cadr live-proof))
                             (error "Live root conversation changed or unavailable"))
                           (niwa-history-search--call-live
                            (car live-proof) caller
                            (lambda ()
                              (if (eq operation 'grep)
                                  (niwa-history-search--live-parts publication logical project)
                                (funcall project)))))
                       (with-temp-buffer
                         (niwa-history-search-restore-artifact publication logical)
                         (funcall project)))))
          (unless (equal part "") (push part parts))))))
    (when attachments
      (let* ((all (apply #'append (nreverse parts)))
             (bad (mapcar #'car (seq-filter (lambda (p) (eq (cadr p) :incomplete)) all)))
             (unique (niwa-attachment-identities data)))
        (setq parts (cl-loop for (id _ _ prompt) in all
                             when (and prompt (not (member id bad)))
                             append (niwa-attachment-rows caller prompt unique)))
        (when (eq operation 'grep)
          (dolist (row parts)
            (when (or (not (caddr components)) (equal (caddr components) (plist-get (nth 3 row) :id)))
              (iter-yield 'attachment)
              (nconc row (list (niwa-attachment-document caller row))))))))
    (iter-yield (list :ready (cond
                              (attachments (niwa-attachment-result caller parts (caddr components) operation))
                              (listing (concat root "\tsaved root\n" (file-name-directory root) "turns/\troot exchanges"))
                              ((and turns (not (nth 3 components)))
                               (niwa-history-search--turn-results (concat root "/") (apply #'append (nreverse parts)) operation))
                              ((and (not turns) (eq operation 'grep))
                               (iter-yield-from
                                (niwa-history-search--root-document root (apply #'append (nreverse parts)))))
                              (t (string-join (nreverse parts) "\n\n")))
                      :live-proof live-proof
                      :proof (niwa-history-search--conversation-proof publication data)))))

;;;###autoload
(defun niwa-history-search-start (callback args descriptor)
  "Run an authorized history operation from DESCRIPTOR with ARGS.
For a session conversation opened by the view, nil ARGS requests the
whole filtered document rather than a numbered tool page.
Return an idempotent canceller immediately. CALLBACK receives one ordinary
handler result; owner teardown drops delivery and releases owned resources."
  (let* ((workspace (plist-get descriptor :history-workspace))
         (components (plist-get descriptor :history-components))
         (caller (plist-get descriptor :history-caller))
         (caller-id (and caller (niwa-session-session-id caller)))
         (root (plist-get descriptor :history-root))
         (live-only (plist-get descriptor :history-live-only))
         (allowed-ids (plist-get descriptor :history-allowed-ids))
         (operation (plist-get descriptor :operation))
         (address (plist-get descriptor :address))
         (request (bound-and-true-p niwa--current-request))
         (origin-buffer (current-buffer))
         (invocation niwa--agent-invocation)
         (view (null args))
         (args (plist-put (copy-sequence args) :operation operation))
         directory iterator timer helper finished stepping delivery skipped resume-step proof live-proof)
    (cl-labels
     ((cleanup ()
        ;; A producer may settle or be cancelled while its launch is still
        ;; returning. Close the iterator only once that step has unwound.
        (unless stepping
          (when timer (cancel-timer timer) (setq timer nil))
          (when iterator (iter-close iterator) (setq iterator nil))
          (when (buffer-live-p origin-buffer)
            (with-current-buffer origin-buffer
              (remove-hook 'kill-buffer-hook #'teardown t)))
          (when directory (ignore-errors (delete-directory directory t)))
          (when delivery
            (let ((result delivery))
              (setq delivery nil)
              (when (and (buffer-live-p origin-buffer)
                         (niwa-execution--owner-admissible-p invocation))
                (funcall callback result))))))
      (finish (result)
        (unless finished
          ;; An audience change or rewind can race the search helper.
          (when (and caller (not (eq (plist-get result :status) 'error))
                     (not (condition-case nil
                              (and (cond
                                    (live-only live-proof)
                                    (root (equal proof (apply #'niwa-history-search--conversation-proof
                                                              (niwa-history-search--observed-root
                                                               caller (car components)))))
                                    (t (equal allowed-ids (niwa-coordination-external-task-ids caller))))
                                   (or (not live-proof)
                                       (equal live-proof (niwa-history-search--live-proof caller)))
                                   (equal caller-id (niwa-session-session-id caller))
                                   (eq workspace (niwa-session-workspace (niwa-session-audit-target caller))))
                            (error nil))))
            (setq result '(:status error :result "Error: Conversation changed or unavailable")))
          (when (and skipped (> skipped 0) (not (eq (plist-get result :status) 'error)))
            (setq result (copy-sequence result))
            (plist-put result :result
                       (concat (plist-get result :result)
                               (format "\n\nSkipped %d unavailable or incompatible saved sessions." skipped))))
          (setq finished t delivery result)
          (cleanup)))
      (cancel (&optional quiet)
        (unless finished
          (setq finished t
                delivery (unless quiet '(:result "History operation cancelled." :status cancelled)))
          (when helper (funcall helper))
          (cleanup)))
      (teardown () (cancel t))
      (conversation (value)
        (setq proof (plist-get value :proof) live-proof (plist-get value :live-proof)
              skipped (plist-get value :skipped))
        (let ((text (plist-get value :ready)))
          (cond
           ((and (eq operation 'read) (listp text) (plist-get text :bytes))
            (setq helper (niwa-tool-fs-read-attachment text (unless view args) address #'finish))
            (when (and finished helper) (funcall helper)))
           ((eq operation 'read)
            (unless root (setq text (niwa-history-search--listing (plist-get text :rows))))
            (finish (list :result (if view text (niwa-tool-fs-read--virtual-text text args address)))))
           ((eq operation 'glob)
            (finish (list :result (concat (when-let* ((warning (plist-get text :warning))) (concat warning "\n"))
                                          (niwa-tool-fs-search--glob-names (plist-get args :pattern) (plist-get text :rows))))))
           (directory
            (let ((native (copy-sequence args))
                  (default-directory (file-name-as-directory directory))
                  (niwa--session nil)
                  (niwa--current-request request)
                  (niwa--agent-invocation invocation)
                  (niwa-tool-fs-search--resource-dispatching t)
                  (niwa-tool-fs-search--resource-address address)
                  (niwa-tool-fs-search--teardown #'teardown))
              (plist-put native :path nil)
              (plist-put native :resource-address address)
              (plist-put native :resource-search-maps (plist-get text :maps))
              (plist-put native :resource-roots (list (list :path directory :address address)))
              (setq helper (niwa-tool-fs-search-grep #'finish native))
              (when (and finished helper) (funcall helper))))
           (t
            (setq helper (niwa-tool-fs-search--documents
                          #'finish args (if (stringp text) (niwa-resource-conversation-document root text) text)
                          #'niwa-tool-fs-search-grep))
            (when (and finished helper) (funcall helper))))))
      (step ()
        (setq timer nil stepping t)
        (unwind-protect
            (unless finished
              (cond
               ((or (not (buffer-live-p origin-buffer))
                    (not (niwa-execution--owner-admissible-p invocation)))
                (teardown))
               ((niwa-transport-busy-p (niwa-workspace-root workspace))
                (setq timer (run-at-time 0.02 nil resume-step)))
               (t
                (condition-case err
                    (progn
                      (unless iterator
                        (when (and (not root) (eq operation 'grep))
                          (setq directory (make-temp-file "niwa-history-search-" t)))
                        (setq iterator (if root (niwa-history-search--conversation
                                                 caller components root operation (plist-get descriptor :attachment-links))
                                         (niwa-history-search--prepare workspace allowed-ids caller directory))))
                      ;; Cheap yields can share a short event-loop turn.
                      ;; Expensive native operations still end that turn.
                      (let ((deadline (+ (float-time) 0.005)) ready-p)
                        (while (and (not finished) (not ready-p)
                                    (< (float-time) deadline))
                          (let ((value (iter-next iterator)))
                            (when (and (not finished) (listp value)
                                       (plist-member value :ready))
                              (setq ready-p t)
                              (conversation value))))
                        (unless (or finished ready-p)
                          (setq timer (run-at-time 0.001 nil resume-step)))))
                  (error
                   (finish (list :result
                                 (concat "Error: "
                                         (niwa-resource-error-message
                                          err address (list directory (niwa-session-artifacts-sessions-dir workspace))))
                                 :status 'error)))))))
          (setq stepping nil)
          (when finished (cleanup)))))
     (with-current-buffer origin-buffer (add-hook 'kill-buffer-hook #'teardown nil t))
     (niwa-request-push-canceller request #'teardown)
     (if live-only
         (condition-case err
             (let ((snapshot (niwa-history-search--live-proof caller)))
               (unless snapshot (error "Root conversation is unavailable"))
               (conversation (list :live-proof snapshot
                                   :ready (niwa-agent-conversation-project-history (car snapshot) caller))))
           ((error quit)
            (teardown)
            (signal (car err) (cdr err))))
       (setq resume-step (niwa-pipeline-handler-resumable #'step)
             timer (run-at-time 0 nil resume-step)))
     #'cancel)))

(provide 'niwa-history-search)
;;; niwa-history-search.el ends here
