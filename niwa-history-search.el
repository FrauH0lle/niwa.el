;;; niwa-history-search.el --- Search filtered saved conversations -*- lexical-binding: t -*-

;;; Commentary:
;; Workspace history access without resuming sessions. Native persistence owns
;; authority and transcript classification owns filtering. This module prepares
;; disposable projections in bounded steps and reuses ordinary resource tools.

;;; Code:

(require 'cl-lib)
(require 'generator)
(require 'niwa-agent-conversation)
(require 'niwa-session-persistence)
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

;; `niwa-session-publication'
(declare-function niwa-session-publication--valid-published-path-p
                  "niwa-session-publication" (path))
(autoload 'niwa-session-publication--valid-published-path-p "niwa-session-publication")
(declare-function niwa-session-publication-read-batch
                  "niwa-session-publication" (directories listings))
(autoload 'niwa-session-publication-read-batch "niwa-session-publication")

;; `niwa-tool-fs-read'
(declare-function niwa-tool-fs-read--virtual-text
                  "niwa-tool-fs-read" (text args address))

;; `niwa-tool-fs-search'
(declare-function niwa-tool-fs-search--documents
                  "niwa-tool-fs-search" (callback args descriptor operation))
(declare-function niwa-tool-fs-search--glob-names "niwa-tool-fs-search" (pattern rows))
(declare-function niwa-tool-fs-search-glob
                  "niwa-tool-fs-search" (callback args))
(declare-function niwa-tool-fs-search-grep
                  "niwa-tool-fs-search" (callback args))
(defvar niwa-tool-fs-search--resource-address)
(defvar niwa-tool-fs-search--resource-dispatching)
(defvar niwa-tool-fs-search--teardown)

(defconst niwa-history-search--cache-limit (* 64 1024 1024)
  "Maximum retained projection payload bytes; not a process memory limit.")

(defvar niwa-history-search--cache (make-hash-table :test #'equal)
  "Disposable projections keyed by logical source path, as (SHA256 . TEXT).")

(defvar niwa-history-search--cache-bytes 0
  "Payload bytes retained in `niwa-history-search--cache'.")

(defun niwa-history-search--remember (key digest text)
  "Remember TEXT for KEY and DIGEST within the disposable payload bound."
  (when-let* ((old (gethash key niwa-history-search--cache)))
    (cl-decf niwa-history-search--cache-bytes (string-bytes (cdr old))))
  (remhash key niwa-history-search--cache)
  (when (> (+ niwa-history-search--cache-bytes (string-bytes text))
           niwa-history-search--cache-limit)
    (clrhash niwa-history-search--cache)
    (setq niwa-history-search--cache-bytes 0))
  (when (<= (string-bytes text) niwa-history-search--cache-limit)
    (puthash key (cons digest text) niwa-history-search--cache)
    (cl-incf niwa-history-search--cache-bytes (string-bytes text)))
  text)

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
                   (equal digest (plist-get (cdr entry) :sha256))
                   (string-suffix-p (concat "/" published) (plist-get (cdr entry) :published)))
          (push (car entry) matches))))
    (unless (length= matches 1) (error "Unverified transcript evidence"))
    (car matches)))

(defun niwa-history-search-restore-artifact (publication logical)
  "Restore verified LOGICAL from PUBLICATION into the empty current buffer."
  (insert (decode-coding-string
           (niwa-session-artifacts--read-published-artifact publication logical) 'utf-8-unix))
  (niwa--transcript-org-mode)
  (niwa-transcript-restore-properties))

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

(defun niwa-history-search--part (publication number first prompt caller data)
  "Project segment NUMBER of PROMPT from PUBLICATION, starting in FIRST.
Apply CALLER's audience under sidecar DATA."
  (with-temp-buffer
    (niwa-history-search-restore-artifact publication (format "segment-%04d.chat.org" number))
    (pcase-let ((`(,start ,end ,_)
                 (niwa-history-search--bounds
                  number first prompt (niwa-session-artifacts-collect-prompts (current-buffer))
                  (niwa-session-artifacts-fork-point-spans (current-buffer))
                  (unless (= first number) (niwa-history-search-inherited-end)))))
      (niwa-history-search--project-range number data start end caller t))))

(defun niwa-history-search--exchange (publication data id caller)
  "Project the uniquely indexed exchange ID from PUBLICATION and DATA for CALLER."
  (let (matches)
    (dolist (entry (plist-get data :prompt-index))
      (dolist (prompt (cdr entry))
        (when (equal id (plist-get prompt :exchange-id))
          (push (cons (car entry) prompt) matches))))
    (unless (and (stringp id) (length= matches 1))
      (error "Saved exchange is unavailable"))
    (pcase-let* ((`((,first . ,prompt)) matches)
                 (completion (or (plist-get prompt :continuation) prompt))
                 (last (or (plist-get completion :segment) first)))
      (unless (and (stringp (plist-get completion :fork-point-id))
                   (<= 1 first last (plist-get data :current-segment)))
        (error "Unverified or incomplete exchange"))
      (string-join
       (cl-loop for number from first to last
                for part = (niwa-history-search--part publication number first prompt caller data)
                unless (string-empty-p part) collect part) "\n\n"))))

;;;###autoload
(defun niwa-history-search-fork-origin (caller sid point)
  "Return the verified exchange ID in SID for CALLER's fork POINT, or nil."
  (when (stringp point)
    (ignore-errors
      (pcase-let ((`(,publication ,data) (niwa-history-search--observed-root caller sid)))
        (let (matches)
          (dolist (entry (plist-get data :prompt-index))
            (dolist (prompt (cdr entry))
              (when (equal point (plist-get (or (plist-get prompt :continuation) prompt) :fork-point-id))
                (push (plist-get prompt :exchange-id) matches))))
          (and (length= matches 1)
               (niwa-history-search--exchange publication data (car matches) caller)
               (car matches)))))))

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

(iter-defun niwa-history-search--prepare (workspace components args directory &optional allowed-ids)
  "Yield preparation steps for WORKSPACE and selected COMPONENTS.
ARGS carries ordinary search options. DIRECTORY receives disposable files.
When ALLOWED-IDS is non-nil, consider only those session IDs.
The final yielded value is (:ready SOURCES), using relative public names."
  (let* ((root (niwa-session-artifacts-sessions-dir workspace))
         (mode (niwa-session-authority-mode-for-workspace workspace))
         (selected-session (cadr components))
         (selected-source (caddr components))
         (contents (or (eq (plist-get args :operation) 'grep)
                       (and selected-source (eq (plist-get args :operation) 'read))))
         (glob (and (eq (plist-get args :operation) 'grep) (plist-get args :glob)))
         (skipped 0)
         entries sources)
    (iter-yield 'discovery)
    (when (and allowed-ids selected-session (not (member selected-session allowed-ids)))
      (error "Saved conversation is unavailable; Read history://saved to discover sources"))
    (when (file-directory-p root)
      (setq entries
            (cond (selected-session (list (file-name-concat root selected-session)))
                  (allowed-ids (mapcar (lambda (id) (file-name-concat root id)) allowed-ids))
                  (t (directory-files root t "\\`[^.]" t)))))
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
              (let* ((entry
                      (condition-case nil
                          (niwa-session-persistence--discover-entry
                           path mode (cdr (assoc path controls)) (cdr (assoc path listings))
                           (cdr (assoc path observations)))
                        (error nil)))
                     (publication (plist-get entry :publication)))
                (when (or (null entry) (eq (plist-get entry :kind) 'incompatible))
                  (cl-incf skipped))
                (when (and entry (not (eq (plist-get entry :kind) 'incompatible)))
                  (dolist (logical (niwa-session-artifacts--cold-segments publication))
                    (let* ((name (concat (file-name-nondirectory path) "/" logical))
                           (artifact (cdr (assoc logical (plist-get publication :artifacts)))))
                      (when (or (null selected-source) (equal logical selected-source))
                        (push (list :name name :key (file-name-concat path logical)
                                    :path (plist-get artifact :published)
                                    :digest (plist-get artifact :sha256)) sources)))))))))))
    (setq sources (sort sources :key (lambda (source) (plist-get source :name))
                        :lessp #'string-lessp))
    (when (and selected-session (null sources) (not glob))
      (error "Saved conversation is unavailable; Read history://saved to discover sources"))
    (let ((remaining sources))
      (while remaining
        (let* ((batch (seq-take remaining 32))
               (results
                (when contents
                  (iter-yield 'reads)
                  (niwa-session-control-fs-run-program
                   (mapcar (lambda (source)
                             (list :op 'read :path (plist-get source :path)
                                   :coding 'no-conversion)) batch)))))
          (setq remaining (nthcdr (length batch) remaining))
          (dolist (source batch)
            (let* ((bytes (and contents (niwa-session-control-fs-program-value (pop results))))
                   (digest (and bytes (secure-hash 'sha256 bytes)))
                   (key (plist-get source :key))
                   (cached (and contents (gethash key niwa-history-search--cache)))
                   (name (plist-get source :name))
                   (file (file-name-concat directory name))
                   (text ""))
              (when (and (plist-get source :digest) contents
                         (not (equal digest (plist-get source :digest))))
                (error "Published conversation failed verification: %s" name))
              (when contents
                (if (and cached (equal digest (car cached)))
                    (setq text (cdr cached))
                  (let ((projection-buffer (generate-new-buffer " *history-projection*")))
                    (unwind-protect
                        (progn
                          (iter-yield 'restoration)
                          (with-current-buffer projection-buffer
                            (insert (decode-coding-string bytes 'utf-8-unix))
                            (niwa--transcript-org-mode)
                            (niwa-transcript-restore-properties))
                          (iter-yield 'projection)
                          (with-current-buffer projection-buffer
                            (setq text
                                  (concat "Source: history://saved/"
                                          (mapconcat #'niwa-resource-encode-component
                                                     (split-string name "/") "/")
                                          "\nHistorical conversation; later corrections supersede earlier statements.\n\n"
                                          (niwa-agent-conversation-project-history (current-buffer))))))
                      (kill-buffer projection-buffer)))
                  (niwa-history-search--remember key digest text)))
              (iter-yield 'temporary-preparation)
              (make-directory (file-name-directory file) t)
              (let ((coding-system-for-write 'utf-8-unix))
                (write-region text nil file nil 'silent)))))))
    (iter-yield (list :ready sources :skipped skipped))))

(defun niwa-history-search-project-segment (number data &optional caller)
  "Project authorized segment NUMBER under verified sidecar DATA for CALLER.
Without CALLER, omit participant-only evidence.
After the first, a segment can inherit a copy.  Missing or changed proof
must keep the evidence visible, never discard a possibly original message."
  (let ((start (if (= number 1) (point-min)
                 (condition-case nil (niwa-history-search-inherited-end) (error nil)))))
    (concat (unless start "[Inherited boundary unverified; possible repetitions.]\n\n")
            (niwa-history-search--project-range number data (or start (point-min)) (point-max) caller))))

(defun niwa-history-search--turn-parts (number data caller bodies &optional root)
  "Collect indexed exchange parts in restored segment NUMBER under DATA.
Only project BODIES for CALLER on content search.  Each row contains an
ID, a newly observed prompt preview and optional text.  A failed part
invalidates the whole exchange, not just this segment.  For ROOT, keep
standalone evidence between exchanges with no ID."
  (let* ((prompts (niwa-session-artifacts-collect-prompts (current-buffer)))
         (points (niwa-session-artifacts-fork-point-spans (current-buffer)))
         (inherited (and (> number 1) (ignore-errors (niwa-history-search-inherited-end))))
         (classified (and bodies (niwa-transcript-segments (point-min) (point-max))))
         (owner (and (equal (niwa-session-session-id caller) (plist-get data :session-id)) caller))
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
                  (push (cons id bounds) ranges)
                (push (list id :incomplete) rows)))))))
    (when (and root (> number 1) (not inherited))
      (push '(nil nil "[Inherited boundary unverified; possible repetitions.]") rows))
    (cl-labels ((project (start end)
                  (while (and classified (<= (nth 2 (car classified)) start)) (pop classified))
                  (when (and bodies classified (< start end))
                    (niwa-agent-conversation-project-range
                     start end owner private classified
                     (unless root (niwa-history-search--turn-links number owner private))))))
      (pcase-dolist (`(,id ,start ,end ,preview) (sort ranges :key #'cadr :lessp #'<))
        (when (< start cursor) (error "Overlapping exchange evidence"))
        (when (and root (< cursor start)) (push (list nil nil (project cursor start)) rows))
        (push (list id preview (project start end)) rows)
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

(defun niwa-history-search--root-document (root parts)
  "Map visible lines of PARTS to ROOT and their verified exchanges."
  (let ((bad (make-hash-table :test #'equal))
        (base (concat (file-name-directory root) "turns/")) texts links)
    (pcase-dolist (`(,id ,preview ,_) parts)
      (when (eq preview :incomplete) (puthash id t bad)))
    (pcase-dolist (`(,id ,_ ,text) parts)
      (when (and text (not (string-empty-p text)))
        (when texts (push root links))
        (push text texts)
        (let ((target (if (and id (not (gethash id bad))) (concat base id) root)))
          (dotimes (_ (1+ (cl-count ?\n text))) (push target links)))))
    (let* ((result (niwa-resource-conversation-document root (string-join (nreverse texts) "\n\n")))
           (document (cdar (plist-get result :resource-search-maps))))
      (when links (plist-put document :turn-links (vconcat (nreverse links))))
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

(iter-defun niwa-history-search--conversation (caller components root operation)
  "Yield CALLER's authorized conversation for COMPONENTS at ROOT for OPERATION."
  (pcase-let* ((`(,publication ,data) (niwa-history-search--observed-root caller (car components)))
               (segments (niwa-session-artifacts--cold-segments publication))
               (listing (and (eq operation 'read) (not (cddr components))))
               (turns (equal (caddr components) "turns"))
               (own (equal (niwa-session-session-id caller) (car components)))
               (last (plist-get data :current-segment))
               (parts nil))
    (unless (and segments (equal (length segments) last)
                 (cl-loop for logical in segments for n from 1
                          always (= n (niwa-session-artifacts-segment-number logical))))
      (error "Incomplete saved conversation"))
    (cond
     ((and turns (nth 3 components))
      (push (niwa-history-search--exchange publication data (nth 3 components) caller) parts))
     ((not listing)
      (dolist (logical segments)
        (iter-yield 'restoration)
        (let* ((number (niwa-session-artifacts-segment-number logical))
               (project (lambda ()
                          (if (or turns (eq operation 'grep))
                              (niwa-history-search--turn-parts number data caller (eq operation 'grep) (not turns))
                            (niwa-history-search-project-segment number data caller))))
               (part (if (and own (not turns) (= number last))
                         (let ((live (niwa-session-root-buffer caller)))
                           (unless (and (buffer-live-p live) (eql last (niwa-session-current-segment caller)))
                             (error "Live root conversation changed or unavailable"))
                           (with-current-buffer live
                             (if (eq operation 'grep)
                                 (niwa-history-search--live-parts publication logical project)
                               (funcall project))))
                       (with-temp-buffer
                         (niwa-history-search-restore-artifact publication logical)
                         (funcall project)))))
          (unless (equal part "") (push part parts))))))
    (iter-yield (list :ready (cond
                              (listing (concat root "\tsaved root\n" (file-name-directory root) "turns/\troot exchanges"))
                              ((and turns (not (nth 3 components)))
                               (niwa-history-search--turn-results (concat root "/") (apply #'append (nreverse parts)) operation))
                              ((and (not turns) (eq operation 'grep))
                               (niwa-history-search--root-document root (apply #'append (nreverse parts))))
                              (t (string-join (nreverse parts) "\n\n")))
                      :head (plist-get publication :head)))))

;;;###autoload
(defun niwa-history-search-start (callback args descriptor)
  "Run an authorized saved-history operation from DESCRIPTOR with ARGS.
For a session conversation opened by the view, nil ARGS requests the
whole filtered document rather than a numbered tool page.
Return an idempotent canceller immediately. CALLBACK receives one ordinary
handler result; owner teardown drops delivery and releases owned resources."
  (let* ((workspace (plist-get descriptor :history-workspace))
         (components (plist-get descriptor :history-components))
         (caller (plist-get descriptor :history-caller))
         (caller-id (and caller (niwa-session-session-id caller)))
         (root (plist-get descriptor :history-root))
         (allowed-ids (plist-get descriptor :history-allowed-ids))
         (operation (plist-get descriptor :operation))
         (address (plist-get descriptor :address))
         (request (bound-and-true-p niwa--current-request))
         (origin-buffer (current-buffer))
         (invocation niwa--agent-invocation)
         (view (null args))
         (args (plist-put (copy-sequence args) :operation operation))
         directory iterator timer helper finished stepping delivery skipped resume-step head)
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
          (when (and caller head (not (eq (plist-get result :status) 'error))
                     (not (condition-case nil
                              (and (equal head (plist-get (car (niwa-history-search--observed-root
                                                                caller (car components))) :head))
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
        (setq head (plist-get value :head))
        (let ((text (plist-get value :ready)))
          (cond
           ((eq operation 'read)
            (finish (list :result (if view text (niwa-tool-fs-read--virtual-text text args address)))))
           ((eq operation 'glob)
            (finish (list :result (concat (when-let* ((warning (plist-get text :warning))) (concat warning "\n"))
                                          (niwa-tool-fs-search--glob-names (plist-get args :pattern) (plist-get text :rows))))))
           (t
            (setq helper (niwa-tool-fs-search--documents
                          #'finish args (if (stringp text) (niwa-resource-conversation-document root text) text)
                          #'niwa-tool-fs-search-grep))
            (when (and finished helper) (funcall helper))))))
      (ready (sources skipped-count)
        (setq skipped skipped-count)
        (if (eq operation 'read)
            (let ((text
                   (if (caddr components)
                       (with-temp-buffer
                         (insert-file-contents (file-name-concat directory (plist-get (car sources) :name)))
                         (buffer-string))
                     (if sources
                         (mapconcat
                          (lambda (source)
                            (concat "history://saved/"
                                    (mapconcat #'niwa-resource-encode-component
                                               (split-string (plist-get source :name) "/") "/")))
                          sources "\n")
                       "No saved workspace history"))))
              (finish (list :result (niwa-tool-fs-read--virtual-text text args address))))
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
            (plist-put native :resource-roots
                       (list (list :path directory :address "history://saved")))
            (setq helper
                  (funcall (if (eq operation 'glob) #'niwa-tool-fs-search-glob
                             #'niwa-tool-fs-search-grep)
                           #'finish native))
            (when (and finished helper) (funcall helper)))))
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
                        (if caller
                            (setq iterator (niwa-history-search--conversation caller components root operation))
                          (setq directory (make-temp-file "niwa-history-search-" t)
                                iterator (niwa-history-search--prepare workspace components args directory allowed-ids))))
                      ;; Cheap yields can share a short event-loop turn.
                      ;; Expensive native operations still end that turn.
                      (let ((deadline (+ (float-time) 0.005)) ready-p)
                        (while (and (not finished) (not ready-p)
                                    (< (float-time) deadline))
                          (let ((value (iter-next iterator)))
                            (when (and (not finished) (listp value)
                                       (plist-member value :ready))
                              (setq ready-p t)
                              (if caller (conversation value)
                                (ready (plist-get value :ready) (plist-get value :skipped))))))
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
     (setq resume-step (niwa-pipeline-handler-resumable #'step)
           timer (run-at-time 0 nil resume-step))
     #'cancel)))

(provide 'niwa-history-search)
;;; niwa-history-search.el ends here
