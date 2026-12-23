;;; niwa-state-cleanup.el --- Referenced workspace artifact retention -*- lexical-binding: t -*-

;;; Commentary:

;; Collect old generated media and review packages only after a complete search
;; of retained workspace state and this client's buffers.  Historical snapshots
;; count as references too.  Live foreign session owners postpone collection
;; because their unsaved input is invisible here; legacy pre-lease control
;; state also refuses collection.  Plugin data belongs to its plugin;
;; journal recovery and rotating diagnostics have their own retention owners.
;; The hourly cleanup opportunity, driven by turns and the idle maintenance
;; timer in `niwa-journal-idle', runs this collection.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'ring)
(require 'niwa-session-control-fs)
(require 'niwa-session-durability)
(require 'niwa-structs)

;; `gptel'
(defvar gptel-context)

;; `niwa-transport'
(autoload 'niwa-transport-run-when-idle "niwa-transport")

;; `niwa-utilities'
(autoload 'niwa-diagnostic-message "niwa-utilities")
(autoload 'niwa-diagnostic-scope "niwa-utilities")

;; `niwa-view-history'
(defvar niwa-view-history--ring)
(defvar niwa-view-history--stored-incomplete)

(defun niwa-state-cleanup--candidates (root now)
  "Return old generated files and their attributes below ROOT.
NOW is target time.  Keep symlinks, unknown names, and files over 32 MiB."
  (let (candidates)
    (dolist (spec '(("media" . "\\`\\(?:clipboard\\|guest\\)-[0-9]\\{8\\}-[0-9]\\{6\\}\\(?:-[0-9]+\\)?\\.png\\'")
                    ("review-packages" . "\\`review-[[:alnum:]]+\\.md\\'")))
      (dolist (path (niwa-session-control-fs-list-directory
                     (file-name-concat root "state" (car spec)) (cdr spec)))
        (let ((attrs (file-attributes path)))
          (when (and attrs (null (file-attribute-type attrs))
                     (<= (file-attribute-size attrs) (* 32 1024 1024))
                     (< (float-time (file-attribute-modification-time attrs))
                        (- now (* 7 86400))))
            (push (cons path attrs) candidates)))))
    (nreverse candidates)))

(defun niwa-state-cleanup--check-owners (root)
  "Refuse cleanup when a foreign session under ROOT can hold unsaved input."
  (dolist (directory (niwa-session-control-fs-list-directory
                      (file-name-concat root "sessions") "\\`[^.]"))
    (when (file-directory-p directory)
      (niwa-session-durability-assert-cleanup-safe directory))))

;; The artifact and diagnostics directories, which hold no references.
(defconst niwa-state-cleanup--excluded
  '("state/media" "state/review-packages" "state/diagnostics"
    "media" "review-packages" "diagnostics"))

(defun niwa-state-cleanup--search-command (names)
  "Return the ripgrep command that prints each of NAMES found in given paths.
Search hidden, ignored, binary and linked files, including old publication
generations."
  (append '("rg" "--no-config" "--text" "--hidden" "--no-ignore"
            "--follow" "--fixed-strings" "--only-matching"
            "--no-filename" "--no-line-number" "--color=never")
          (mapcar (lambda (directory) (format "--glob=!%s/**" directory))
                  niwa-state-cleanup--excluded)
          (cl-mapcan (lambda (name) (list "-e" name)) names)
          '("--")))

(defun niwa-state-cleanup--found (status output)
  "Return the names in search OUTPUT, or signal unless STATUS proves it complete."
  (unless (memq status '(0 1))
    (error "Workspace artifact reference search failed (%s)" status))
  (delete-dups (split-string output "\n" t)))

(defun niwa-state-cleanup--references (root names)
  "Return referenced NAMES after a complete target-side search under ROOT.
Signal on unavailable search or unreadable state."
  (let ((default-directory (file-name-as-directory root))
        (command (niwa-state-cleanup--search-command names)))
    (with-temp-buffer
      (niwa-state-cleanup--found
       (apply #'process-file (car command) nil (list t nil) nil (append (cdr command) '(".")))
       (buffer-string)))))

(defun niwa-state-cleanup--recent-references (root names since)
  "Return NAMES referenced by files under local ROOT changed since time SINCE.
This covers what a background search may have passed before it was written."
  (let ((default-directory (file-name-as-directory root)))
    (with-temp-buffer
      (niwa-state-cleanup--found
       (apply #'process-file "find" nil (list t nil) nil
              (append '("-L" "." "(")
                      (cdr (cl-mapcan (lambda (directory) (list "-o" "-path" (concat "./" directory)))
                                      niwa-state-cleanup--excluded))
                      (list ")" "-prune" "-o" "-type" "f" "-newerct" (format "@%d" (1- (floor since)))
                            ;; No match exits 1, which find would report as failure.
                            "-exec" "sh" "-c" "\"$@\"; [ $? -le 1 ]" "sh")
                      (niwa-state-cleanup--search-command names)
                      '("{}" "+")))
       (buffer-string)))))

(defun niwa-state-cleanup--live-reference-p (name)
  "Return non-nil when a live buffer or gptel context references NAME."
  (cl-some
   (lambda (buffer)
     (with-current-buffer buffer
       (or (and buffer-file-name (string-search name buffer-file-name))
           (and (boundp 'niwa-view-history--ring)
                (ring-p niwa-view-history--ring)
                (cl-some (lambda (text) (string-search name text))
                         (ring-elements niwa-view-history--ring)))
           (and (boundp 'niwa-view-history--stored-incomplete)
                (stringp niwa-view-history--stored-incomplete)
                (string-search name niwa-view-history--stored-incomplete))
           (and (boundp 'gptel-context)
                (cl-some (lambda (entry)
                           (and (stringp (car entry))
                                (string-search name (car entry))))
                         gptel-context))
           (save-restriction
             (widen)
             (save-excursion
               (goto-char (point-min))
               (search-forward name nil t))))))
   (buffer-list)))

(defun niwa-state-cleanup--unreferenced (candidates referenced)
  "Return CANDIDATES that neither REFERENCED nor live editor state mentions."
  (cl-remove-if (lambda (candidate)
                  (let ((name (file-name-nondirectory (car candidate))))
                    (or (member name referenced)
                        (niwa-state-cleanup--live-reference-p name))))
                candidates))

(defun niwa-state-cleanup--names (candidates)
  "Return the file names of CANDIDATES."
  (mapcar (lambda (entry) (file-name-nondirectory (car entry))) candidates))

(defun niwa-state-cleanup--delete (root candidates referenced &optional since)
  "Delete up to 100 CANDIDATES below ROOT that are not REFERENCED.
SINCE is when a background search began; search later changes here.
Return the number of deleted files."
  (let ((deleted 0))
    (setq candidates (niwa-state-cleanup--unreferenced candidates referenced))
    (when candidates
      (niwa-state-cleanup--check-owners root)
      (when since
        (setq candidates
              (niwa-state-cleanup--unreferenced
               candidates (niwa-state-cleanup--recent-references
                           root (niwa-state-cleanup--names candidates) since)))))
    (dolist (candidate candidates)
      (let ((path (car candidate)))
        (unless (or (>= deleted 100)
                    (niwa-state-cleanup--live-reference-p (file-name-nondirectory path)))
          (let ((bytes (niwa-session-control-fs-read-file
                        path 'no-conversion (1+ (* 32 1024 1024)))))
            ;; Reading can update atime; compare mtime, ctime, size,
            ;; modes and identity instead.
            (when (equal (nthcdr 5 (cdr candidate))
                         (nthcdr 5 (file-attributes path)))
              (niwa-session-control-fs-program-value
               (car (last (niwa-session-control-fs-run-program
                           (list (list :op 'verify :path path :content bytes)
                                 (list :op 'delete-file :path path))
                           (directory-file-name (file-name-directory path))))))
              (cl-incf deleted))))))
    deleted))

(defmacro niwa-state-cleanup--reporting (workspace &rest body)
  "Run BODY for WORKSPACE, reporting an error as postponed and returning nil."
  (declare (indent 1) (debug t))
  `(condition-case err
       (progn ,@body)
     (error
      (niwa-diagnostic-message (niwa-diagnostic-scope ,workspace) "artifact cleanup postponed: %s" (error-message-string err))
      nil)))

(defvar niwa-state-cleanup--admitted (make-hash-table :test #'equal)
  "Time of the last admitted collection, keyed by workspace root.")

;;;###autoload
(defun niwa-state-cleanup-due-p (workspace)
  "Admit at most one artifact collection an hour for WORKSPACE.
Further batches of a forced journal cleanup must not repeat the full search."
  (let* ((root (niwa-workspace-root workspace))
         (last (gethash root niwa-state-cleanup--admitted)))
    (when (or (null last) (>= (- (float-time) last) 3600))
      (puthash root (float-time) niwa-state-cleanup--admitted))))

;;;###autoload
(defun niwa-state-cleanup (workspace)
  "Collect one batch of unreferenced generated artifacts for WORKSPACE.
Files must be at least seven days old.  Saved workspace state, historical
snapshots, input history, live buffers and gptel context retain referenced
files.  Foreign session ownership or an incomplete scan retains the batch.
Return a deletion count, or nil on failure with a diagnostic message.
The search blocks; local workspaces use `niwa-state-cleanup-start'."
  (niwa-state-cleanup--reporting workspace
    (let* ((root (file-name-concat (niwa-workspace-root workspace) ".niwa"))
           (candidates
            (and (file-directory-p root)
                 (niwa-state-cleanup--candidates
                  root (niwa-session-control-fs-target-time root)))))
      (if candidates
          (niwa-state-cleanup--delete
           root candidates
           (niwa-state-cleanup--references root (niwa-state-cleanup--names candidates)))
        0))))

;;;###autoload
(defun niwa-state-cleanup-start (workspace)
  "Collect like `niwa-state-cleanup' for local WORKSPACE, searching in background.
Before deleting, search again what changed since the search began.
Return the search process, or nil when there is nothing to search for."
  (niwa-state-cleanup--reporting workspace
    (let* ((root (file-name-concat (niwa-workspace-root workspace) ".niwa"))
           (since (and (file-directory-p root) (niwa-session-control-fs-target-time root)))
           (candidates (and since (niwa-state-cleanup--candidates root since))))
      (when candidates
        (let ((default-directory (file-name-as-directory root)))
          (make-process
           :name "niwa-state-cleanup" :noquery t :connection-type 'pipe
           :buffer (generate-new-buffer " *niwa-state-cleanup*" t)
           :command (append (niwa-state-cleanup--search-command
                             (niwa-state-cleanup--names candidates))
                            '("."))
           :sentinel
           (lambda (process _event)
             (when (and (memq (process-status process) '(exit signal))
                        (buffer-live-p (process-buffer process)))
               (let ((status (if (eq (process-status process) 'exit)
                                 (process-exit-status process)
                               'signal))
                     (output (with-current-buffer (process-buffer process) (buffer-string))))
                 (kill-buffer (process-buffer process))
                 (niwa-transport-run-when-idle
                  (list 'state-cleanup root) root
                  (lambda ()
                    (niwa-state-cleanup--reporting workspace
                      (niwa-state-cleanup--delete
                       root candidates (niwa-state-cleanup--found status output) since)))))))))))))

(provide 'niwa-state-cleanup)
;;; niwa-state-cleanup.el ends here
