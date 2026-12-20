;;; niwa-session-output.el --- Retained session output -*- lexical-binding: t -*-

;;; Commentary:
;; Portable output is an immutable logical publication, not the fixed
;; tool-results tree.  Borrow a verified snapshot for the ordinary handlers.

;;; Code:

(require 'niwa-execution-spool)
(require 'niwa-session-artifacts)
(require 'niwa-session-durability)
(require 'niwa-session-publication)
(require 'niwa-structs)
(require 'niwa-turn)

;; `niwa-resource'
(autoload 'niwa-resource-output-p "niwa-resource")
(autoload 'niwa-resource-output-prefix "niwa-resource")
(autoload 'niwa-resource-visit-path "niwa-resource")

;; `niwa-tool-fs-search'
(defvar niwa-tool-fs-search--snapshot-owner)
(defvar niwa-tool-fs-search--teardown)

(defun niwa-session-output-evidence (facts)
  "Fingerprint the complete structured execution FACTS, not their printed link."
  (let ((print-length nil) (print-level nil) (print-circle t)
        (print-escape-newlines t) (print-escape-nonascii t))
    (secure-hash 'sha256 (prin1-to-string facts))))

(defun niwa-session-output-map (id data function)
  "Project execution paths in trusted call ID and DATA through FUNCTION.
Only descend through numbered calls owned by an Eval or ToolCall."
  (cond
   ((and (stringp (plist-get data :execution-id)) (plist-get data :output-path))
    (plist-put (copy-sequence data) :output-path (funcall function id data)))
   ((and (stringp id) (memq (plist-get data :kind) '(eval ptc))
         (proper-list-p (plist-get data :calls)))
    (plist-put
     (copy-sequence data) :calls
     (cl-loop for call in (plist-get data :calls)
              for child = (plist-get call :id)
              for facts = (plist-get call :render-data)
              collect (if (and facts (stringp child)
                               (string-match-p (concat "\\`" (regexp-quote id) "/[1-9][0-9]*\\'") child))
                          (plist-put (copy-sequence call) :render-data
                                     (niwa-session-output-map child facts function))
                        call))))
   (t data)))

(defun niwa-session-output-project (session logical tool-use-id render-data)
  "Return trusted RENDER-DATA from LOGICAL for TOOL-USE-ID in SESSION.
Never interpret a historical locator.  Project only a converted binding
whose actual destination still has the recorded bytes."
  (niwa-session-output-map
   tool-use-id render-data
   (lambda (id facts)
     (let ((address (plist-get facts :output-path)))
       (if (niwa-resource-output-p address) address
         (when-let* ((bindings (and session (niwa-session-output-bindings session)))
                     (key (niwa-session-output-evidence facts))
                     (binding (cl-find-if
                               (lambda (entry)
                                 (and (equal (niwa-session-session-id session) (plist-get entry :session-id))
                                      (equal logical (plist-get entry :logical))
                                      (equal id (plist-get entry :tool-use-id))
                                      (equal key (plist-get entry :evidence)))) bindings))
                     (link (concat (niwa-resource-output-prefix session) (plist-get binding :handle)))
                     ((ignore-errors (niwa-resource-visit-path link (list :session session)))))
           link))))))

(defun niwa-session-output-history-links (session logical id data)
  "Return verified output links or gaps for tool ID and DATA in LOGICAL.
Nil SESSION means this caller cannot follow a private output handle."
  (let (lines)
    (niwa-session-output-map
     id data
     (lambda (child facts)
       (let ((link (and session (plist-get (niwa-session-output-project session logical child facts)
                                           :output-path))))
         (push (if (and link (string-prefix-p (niwa-resource-output-prefix session) link)
                        (ignore-errors
                          (let ((file (niwa-resource-visit-path link (list :session session))))
                            (and file (file-regular-p file) (not (file-symlink-p file))))))
                   (concat "Full output: " (propertize link 'niwa-history-link t))
                 "[Full output unavailable]") lines))))
    (when lines (string-join (nreverse lines) "\n"))))

(defun niwa-session-output-entries (session)
  "List logical output in SESSION without fetching published bodies.
Only compressed execution logs can survive takeover outside the manifest."
  (let* ((save (niwa-session-save-path session))
         (logs (file-name-concat save "tool-results" "logs"))
         (publication (or (niwa-session-publication session)
                          (setf (niwa-session-publication session)
                                (niwa-session-publication-read save))))
         (names (mapcar #'car (plist-get publication :artifacts)))
         (batches (append (niwa-session-publication-uncommitted-batches session)
                          (niwa-session-publication-queue session)))
         deleted)
    (dolist (batch (and batches (niwa-session-durability-lease-owned-p session) batches))
      (dolist (item (plist-get batch :artifacts))
        (let ((key (plist-get item :logical)))
          (if (plist-get item :delete)
              (progn (push key deleted) (setq names (remove key names)))
            (unless (file-regular-p (plist-get item :source)) (error "Missing staged evidence"))
            (push key names)))))
    (let ((entries
           (cl-loop for name in names
                    when (and (string-prefix-p "tool-results/" name)
                              (not (niwa-execution-spool-private-p name))
                              (not (string-suffix-p ".log.gz" name)))
                    collect (cons (string-remove-prefix "tool-results/" name) name))))
      (when (and (file-directory-p logs) (not (file-symlink-p logs))
                 (not (file-symlink-p (file-name-directory (directory-file-name logs)))))
        (dolist (file (directory-files logs nil "\\.log\\.gz\\'"))
          (let ((name (concat "logs/" (niwa-execution-spool-logical-name file))))
            (unless (or (assoc name entries) (member (concat "tool-results/" name) deleted)
                        (niwa-execution-spool-private-p file)
                        (file-symlink-p (file-name-concat logs file)))
              (push (cons name nil) entries)))))
      (delete-dups entries))))

(defun niwa-session-output--source (session logical)
  "Return the bounded publication or owner-staged source for SESSION LOGICAL."
  (let* ((staged (niwa-session-publication-uncommitted-artifact session logical))
         (entry (cdr (assoc logical (plist-get (niwa-session-publication session) :artifacts))))
         (file (if (and staged (niwa-session-durability-lease-owned-p session)) staged
                 (plist-get entry :published))))
    (unless (and file (file-regular-p file) (not (file-symlink-p file))
                 (<= (file-attribute-size (file-attributes file)) (* 64 1024 1024)))
      (error "Missing or oversized session output"))
    file))

(defun niwa-session-output-local-proofs (session handle)
  "Return migrated proofs relative to the local view of SESSION's HANDLE."
  (let ((prefix (if (string-empty-p handle) "" (concat handle "/")))
        (proofs (make-hash-table :test #'equal)))
    (dolist (item (niwa-session-output-bindings session))
      (let ((name (plist-get item :handle)))
        (when (or (equal handle name) (string-prefix-p prefix name))
          (let* ((key (if (equal handle name) "" (string-remove-prefix prefix name)))
                 (proof (vector (plist-get item :sha256) (or (plist-get item :compressed) :false))))
            (unless (and (equal (niwa-session-session-id session) (plist-get item :session-id))
                         (equal proof (gethash key proofs proof)))
              (error "Conflicting session output proof"))
            (puthash key proof proofs)))))
    (unless (hash-table-empty-p proofs) proofs)))

(defun niwa-session-output-resolve (session handle path async &optional inspect)
  "Resolve SESSION output HANDLE at PATH, rechecking migrated evidence.
ASYNC handlers borrow their own view, so pass them the logical path.
For published output, INSPECT returns a buffer from the verified read
or a list of relative names for a directory in the same manifest."
  (let* ((bindings (unless async
                     (cl-remove-if-not (lambda (item) (equal (plist-get item :handle) handle))
                                       (niwa-session-output-bindings session))))
         (remote (and (not async) (file-remote-p path)))
         (entries (and remote (niwa-session-output-entries session)))
         (entry (assoc handle entries))
         (logical (cdr entry))
         (source (cond (async path)
                       (logical (niwa-session-output--source session logical))
                       (entry (concat path ".gz"))
                       (remote nil)
                       (t (niwa-execution-spool-physical-path path)))))
    (when (or (not bindings)
              (and source (file-regular-p source) (not (file-symlink-p source))
                   (<= (file-attribute-size (file-attributes source)) (* 64 1024 1024))
                   (let ((digest (secure-hash 'sha256 (niwa-session-artifacts-read-file-raw source))))
                     (cl-every (lambda (item)
                                 (and (equal (niwa-session-session-id session) (plist-get item :session-id))
                                      (eq (string-suffix-p ".gz" source) (plist-get item :compressed))
                                      (equal digest (plist-get item :sha256))))
                               bindings))))
      (cond ((and inspect entries (not entry))
             (let ((prefix (concat handle "/")))
               (sort (cl-loop for (name) in entries when (string-prefix-p prefix name)
                              collect (substring name (length prefix))) #'string<)))
            ((not logical) source)
            (inspect (niwa-session-artifacts-find-artifact-noselect session logical t))
            (t (niwa-session-artifacts-read-artifact session logical) source)))))

(defun niwa-session-output-with-view (session handle operation callback executor)
  "Run EXECUTOR on verified SESSION output HANDLE for OPERATION.
Transfer one entry per step and deliver the result to CALLBACK.
A running helper retains its snapshot until
terminal settlement or owner teardown, even after cancellation."
  (let* ((entries (niwa-session-output-entries session))
         (exact (assoc handle entries))
         (prefix (if (equal handle "") "" (concat handle "/")))
         (pending (if exact (list exact)
                    (seq-filter (lambda (item) (string-prefix-p prefix (car item))) entries)))
         (proofs (unless (eq operation 'glob) (niwa-session-output-local-proofs session handle)))
         (root (make-temp-file "niwa-output-" t))
         (view (if exact (file-name-concat root (file-name-nondirectory handle)) root))
         (publication (niwa-session-publication session))
         (owner (niwa-current-origin))
         (sid (niwa-session-session-id session))
         (epoch (niwa-session-ownership-epoch session))
         (budget (* 512 1024 1024)) timer deadline cancel settled cancelled searching)
    (cl-labels
        ((cleanup ()
           (setq settled t)
           (when timer (cancel-timer timer))
           (when deadline (cancel-timer deadline))
           (delete-directory root t))
         (failure () (list :status 'error :result "Error: Session output missing or failed verification"))
         (stop ()
           (unless (or settled cancelled)
             (setq cancelled t)
             (cancel-timer deadline)
             (unless searching (cleanup))
             (when (functionp cancel) (funcall cancel))))
         (deliver (result)
           (unless settled
             (cleanup)
             (unless cancelled
               (funcall callback (if (and (eq publication (niwa-session-publication session))
                                          (equal epoch (niwa-session-ownership-epoch session))
                                          (equal sid (niwa-session-session-id session)))
                                     result (failure))))))
         (next () (unless settled (setq timer (run-at-time 0 nil #'step))))
         (step ()
           (unless settled
             (condition-case nil
                 (if (not pending)
                     (let ((niwa-tool-fs-search--teardown #'cleanup)
                           (niwa-tool-fs-search--snapshot-owner owner))
                       (setq cancel (funcall executor view #'deliver)
                             searching (and (memq operation '(glob grep)) (functionp cancel))))
                   (pcase-let* ((`(,name . ,logical) (pop pending))
                                (relative (if exact "" (string-remove-prefix prefix name)))
                                (proof (and proofs (gethash relative proofs)))
                                (file (if exact view (file-name-concat root relative))))
                     (unless (and (niwa-session-publication-logical-path-p (concat "tool-results/" name))
                                  (file-in-directory-p file root))
                       (error "Invalid output handle"))
                     (make-directory (file-name-directory file) t)
                     (cond
                      ((eq operation 'glob) (with-temp-file file) (next))
                      (logical
                       (niwa-session-output--source session logical)
                       (let ((bytes (niwa-session-artifacts-read-artifact session logical))
                             (coding-system-for-write 'no-conversion))
                         (when (< (cl-decf budget (length bytes)) 0) (error "Output too large"))
                         (when (and proof (not (equal proof (vector (secure-hash 'sha256 bytes) :false))))
                           (error "Changed session output"))
                         (unless settled (write-region bytes nil file nil 'silent) (next))))
                      (t
                       ;; Isolate the gzip: the worker prefers a sibling raw log,
                       ;; which on takeover could be an unpublished fixed cache.
                       (let ((source (file-name-concat (niwa-session-save-path session)
                                                       "tool-results" (concat name ".gz")))
                             (archive (concat file ".gz")))
                         (unless (and (file-regular-p source) (not (file-symlink-p source))
                                      (<= (file-attribute-size (file-attributes source)) (* 64 1024 1024)))
                           (error "Invalid compressed output"))
                         (copy-file source archive)
                         (setq cancel
                               (niwa-execution-spool-with-path
                                archive operation (lambda (result) (if result (deliver result) (next)))
                                (lambda (selected done)
                                  (when (< (cl-decf budget (file-attribute-size (file-attributes selected))) 0)
                                    (error "Output too large"))
                                  (delete-file archive)
                                  (copy-file selected file)
                                  (funcall done nil))
                                nil (when proof
                                      (let ((checks (make-hash-table :test #'equal)))
                                        (puthash "" proof checks)
                                        checks)))))))))
               (error (deliver (failure)))))))
      (setq deadline (run-at-time 120 nil (lambda ()
                                            (unless (or settled cancelled)
                                              (stop)
                                              (funcall callback (failure))))))
      (if (or pending (string-empty-p handle)) (next) (deliver (failure)))
      #'stop)))

(provide 'niwa-session-output)
;;; niwa-session-output.el ends here
