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

(defun niwa-history-search--project-range (number data start end caller)
  "Project START to END of authorized segment NUMBER under DATA for CALLER."
  (let ((owner (and caller (plist-get data :session-id)
                    (equal (niwa-session-session-id caller) (plist-get data :session-id)) caller)))
    (niwa-agent-conversation-project-range start end owner
                                           (and owner (niwa-history-search--private-start data number)))))

(defun niwa-history-search--part (publication number first last prompt id caller data)
  "Project segment NUMBER of ID from PUBLICATION, from FIRST through LAST.
Apply CALLER's audience under sidecar DATA.
PROMPT owns the start and the completion, even across several rotations."
  (with-temp-buffer
    (niwa-history-search-restore-artifact publication (format "segment-%04d.chat.org" number))
    (let* ((prompts (niwa-session-artifacts-collect-prompts (current-buffer)))
           (file-turn (plist-get prompt :file-turn))
           (start (if (= first number) (plist-get (nth (1- file-turn) prompts) :pos)
                    (niwa-history-search-inherited-end)))
           (end (point-max)))
      (when (= last number)
        (let* ((completion (or (plist-get prompt :continuation) prompt))
               (fork (plist-get completion :fork-point-id))
               (points (seq-filter (lambda (p) (equal (plist-get p :fork-point-id) fork))
                                   (niwa-session-artifacts-fork-point-spans (current-buffer))))
               (point (car points)))
          (unless (and (length= points 1) (eql number (plist-get point :segment))
                       (equal id (or (plist-get point :exchange-id) fork))
                       (eql file-turn (plist-get point :file-turn))
                       (eql (plist-get prompt :cum-turn) (plist-get point :cum-turn)))
            (error "Cannot verify exchange completion"))
          (setq end (plist-get point :record-start))))
      (unless (and start (<= start end)
                   (not (seq-some (lambda (p) (< start (plist-get p :pos) end)) prompts)))
        (error "Cannot verify exchange boundaries"))
      (niwa-history-search--project-range number data start end caller))))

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
                for part = (niwa-history-search--part publication number first last prompt id caller data)
                unless (string-empty-p part) collect part) "\n\n"))))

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

(iter-defun niwa-history-search--conversation (caller components root operation)
  "Yield CALLER's authorized conversation for COMPONENTS at ROOT for OPERATION."
  (pcase-let* ((`(,publication ,data) (niwa-history-search--observed-root caller (car components)))
               (segments (niwa-session-artifacts--cold-segments publication))
               (listing (and (eq operation 'read) (not (cddr components))))
               (own (equal (niwa-session-session-id caller) (car components)))
               (last (plist-get data :current-segment))
               (parts nil))
    (unless (and segments (equal (length segments) last)
                 (cl-loop for logical in segments for n from 1
                          always (= n (niwa-session-artifacts-segment-number logical))))
      (error "Incomplete saved conversation"))
    (unless listing
      (dolist (logical segments)
        (iter-yield 'restoration)
        (let* ((number (niwa-session-artifacts-segment-number logical))
               (part (if (and own (= number last))
                         (let ((live (niwa-session-root-buffer caller)))
                           (unless (and (buffer-live-p live) (eql last (niwa-session-current-segment caller)))
                             (error "Live root conversation changed or unavailable"))
                           (with-current-buffer live (niwa-history-search-project-segment number data caller)))
                       (with-temp-buffer
                         (niwa-history-search-restore-artifact publication logical)
                         (niwa-history-search-project-segment number data caller)))))
          (unless (string-empty-p part) (push part parts)))))
    (iter-yield (list :ready (if listing (concat root "\tsaved root")
                              (string-join (nreverse parts) "\n\n"))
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
                              (equal head (plist-get (car (niwa-history-search--observed-root
                                                           caller (car components))) :head))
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
          (if (eq operation 'read)
              (finish (list :result (if view text (niwa-tool-fs-read--virtual-text text args address))))
            (setq helper (niwa-tool-fs-search--documents
                          #'finish args (niwa-resource-conversation-document root text)
                          #'niwa-tool-fs-search-grep))
            (when (and finished helper) (funcall helper)))))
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
