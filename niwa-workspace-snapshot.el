;;; niwa-workspace-snapshot.el --- Private Git checkpoints for Rewind -*- lexical-binding: t -*-

;;; Commentary:
;; Capture saved workspace bytes without writing the project's Git index.
;; A turn's ref is keyed by its conversation fork point, not its reused number.

;;; Code:

(require 'cl-lib)
(require 'niwa-structs)
(require 'subr-x)

(autoload 'niwa-transport-accept-process-output "niwa-transport")

(autoload 'niwa-session-artifacts-sessions-dir "niwa-session-artifacts")

(defvar niwa-workspace-snapshot-directory nil
  "Override the private repository directory under `niwa-user-dir'.")
(defvar niwa-workspace-snapshot--deadline nil
  "Deadline shared by the Git commands in one checkpoint or review.")
(defvar niwa-workspace-snapshot--index nil
  "Temporary index used by the current capture.")
(defvar niwa-workspace-snapshot--timed-out (make-hash-table :test #'eq :weakness 'key)
  "Live sessions whose capture exceeded its deadline.")
(define-error 'niwa-workspace-snapshot-timeout "Workspace snapshot timed out")
(defconst niwa-workspace-snapshot--timeout 2.0)
(defconst niwa-workspace-snapshot--max-bytes (* 1024 1024))
(defconst niwa-workspace-snapshot--excluded
  '(".git" ".niwa" ".niwa.staging/" ".worktrees/" ".eask" "node_modules/"
    ".venv/" "venv/" "__pycache__/" "*.pyc" ".cache/" ".mypy_cache/"
    ".pytest_cache/" ".ruff_cache/" ".tox/"))

(defun niwa-workspace-snapshot--git (root store input &rest args)
  "Run Git in ROOT against STORE with INPUT and ARGS; return literal bytes.
Nil STORE permits read-only access to the project repository and ignore rules."
  (let ((environment
         (append (when (and store niwa-workspace-snapshot--index)
                   (list (concat "GIT_INDEX_FILE=" niwa-workspace-snapshot--index)))
                 (when store (list "GIT_CONFIG_NOSYSTEM=1" (concat "GIT_CONFIG_GLOBAL=" null-device)))
                 (list "GIT_OPTIONAL_LOCKS=0" "GIT_NO_LAZY_FETCH=1"
                       "GIT_AUTHOR_NAME=Niwa" "GIT_AUTHOR_EMAIL=niwa@localhost"
                       "GIT_COMMITTER_NAME=Niwa" "GIT_COMMITTER_EMAIL=niwa@localhost")
                 (cl-remove-if (lambda (item)
                                 (and (string-prefix-p "GIT_" item)
                                      (or store (not (string-match-p
                                                      "\\`GIT_CONFIG_\\(?:GLOBAL\\|SYSTEM\\|NOSYSTEM\\)=" item)))))
                               process-environment))))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (when (<= niwa-workspace-snapshot--deadline (float-time))
        (signal 'niwa-workspace-snapshot-timeout nil))
      (let* ((stderr (make-pipe-process :name "niwa-snapshot-stderr" :buffer nil :filter #'ignore
                                        :sentinel #'ignore :noquery t))
             proc)
        (unwind-protect
            (progn
              ;; Pipe writes and waits can dispatch unrelated commands using Git.
              (let ((default-directory root)
                    (process-environment environment))
                (setq proc (make-process
                            :name "niwa-workspace-snapshot" :buffer (current-buffer)
                            :command (append (list "git" "-c" "core.fsmonitor=false")
                                             (when store (list (concat "--git-dir=" store)
                                                               (concat "--work-tree=" root)))
                                             args)
                            :connection-type 'pipe :coding 'no-conversion :sentinel #'ignore
                            :stderr stderr :noquery t)))
              (when input (process-send-string proc input))
              (when (process-live-p proc) (process-send-eof proc))
              (while (process-live-p proc)
                (let ((remaining (- niwa-workspace-snapshot--deadline (float-time))))
                  (unless (> remaining 0) (signal 'niwa-workspace-snapshot-timeout nil))
                  (niwa-transport-accept-process-output proc remaining nil 1)))
              (niwa-transport-accept-process-output proc 0 nil 1)
              (when (<= niwa-workspace-snapshot--deadline (float-time))
                (signal 'niwa-workspace-snapshot-timeout nil))
              (unless (eq (process-exit-status proc) 0)
                (error "Git snapshot command failed: %s" (car args)))
              (buffer-string))
          (when proc (delete-process proc))
          (delete-process stderr))))))

(defun niwa-workspace-snapshot--root (session)
  "Return the local workspace root for SESSION, or nil if unsupported."
  (when-let* ((workspace (niwa-session-workspace session))
              (path (niwa-workspace-root workspace))
              ((not (file-remote-p path)))
              ((not (niwa-session-note-conversation session)))
              ((not (and (niwa-session-plan-mode session) (niwa-session-draft session))))
              ((not (file-remote-p (niwa-conversation-working-directory session)))))
    (let ((root (file-name-as-directory (file-truename path))))
      (unless (member root (list "/" (file-name-as-directory (file-truename "~/"))))
        root))))

(defun niwa-workspace-snapshot--store (root)
  "Return the private repository name for ROOT, outside the work tree."
  (let ((base (file-name-as-directory
               (file-truename (or niwa-workspace-snapshot-directory
                                  (file-name-concat niwa-user-dir "state" "workspace-snapshots"))))))
    (unless (or (file-remote-p base) (string-prefix-p root base))
      (let ((store (file-name-concat base (secure-hash 'sha256 root))))
        (unless (file-symlink-p store) store)))))

(defun niwa-workspace-snapshot--init (root store project)
  "Initialize STORE for ROOT and borrow objects when PROJECT is non-nil."
  (unless (file-exists-p (file-name-concat store "HEAD"))
    (let* ((repo (when project
                   (split-string (niwa-workspace-snapshot--git
                                  root nil nil "rev-parse" "--path-format=absolute"
                                  "--git-common-dir" "--show-object-format") "\n" t))))
      (make-directory store t)
      (set-file-modes store #o700)
      (niwa-workspace-snapshot--git root store nil "init" "--quiet" "--template="
                                    (concat "--object-format=" (or (cadr repo) "sha1")))
      (when-let* ((common (car repo))
                  (objects (file-name-concat common "objects"))
                  ((file-directory-p objects)))
        (write-region (concat objects "\n") nil
                      (file-name-concat store "objects" "info" "alternates") nil 'silent)))))

(defun niwa-workspace-snapshot--files (root store session-dir project)
  "List saved files as (literal path . Git mode) in ROOT for STORE.
Exclude SESSION-DIR; use PROJECT's Git index and ignore rules read-only."
  (let* ((coding (or file-name-coding-system default-file-name-coding-system))
         (excludes (mapcar (lambda (s) (concat "--exclude=" s)) niwa-workspace-snapshot--excluded))
         (args (append '("--exclude-standard" "-z") excludes '("--" ".")))
         (excluded (make-hash-table :test #'equal))
         (paths (apply #'niwa-workspace-snapshot--git root (unless project store) nil
                       "ls-files" (if project "-co" "--others") args)))
    ;; Git's --others respects excludes, but --cached also lists tracked exclusions.
    (when project
      (dolist (path (split-string (apply #'niwa-workspace-snapshot--git root nil nil "ls-files" "-ci" args) "\0" t))
        (puthash path t excluded)))
    (cl-loop for path in (delete-dups (split-string paths "\0" t))
             for file = (file-name-concat root (decode-coding-string path coding))
             for attrs = (progn
                           (when (<= niwa-workspace-snapshot--deadline (float-time))
                             (signal 'niwa-workspace-snapshot-timeout nil))
                           (unless (or (gethash path excluded) (string-suffix-p "/" path)
                                       (and session-dir (string-prefix-p session-dir file)))
                             (file-attributes file)))
             when (and attrs (not (file-attribute-type attrs)) (file-regular-p file)
                       (= 1 (file-attribute-link-number attrs))
                       (equal file (file-truename file))
                       (<= (file-attribute-size attrs) niwa-workspace-snapshot--max-bytes))
             collect (cons path (if (zerop (logand #o100 (file-modes file)))
                                    "100644" "100755")))))

(defun niwa-workspace-snapshot--tree (root store session-dir)
  "Write ROOT's saved files to STORE using a fresh index, excluding SESSION-DIR."
  (let* ((project (locate-dominating-file root ".git"))
         (index (progn (niwa-workspace-snapshot--init root store project)
                       (make-temp-file (file-name-concat store "index-"))))
         (niwa-workspace-snapshot--index index))
    (unwind-protect
        (progn
          (delete-file index)
          (let* ((files (niwa-workspace-snapshot--files root store session-dir project))
                 (print-escape-newlines t)
                 (print-escape-control-characters nil)
                 (hashes (when files
                           (split-string
                            (niwa-workspace-snapshot--git
                             root store (mapconcat (lambda (file)
                                                    (concat (prin1-to-string (car file)) "\n"))
                                                  files)
                             "hash-object" "-w" "--no-filters" "--stdin-paths") "\n" t))))
            (when files
              (niwa-workspace-snapshot--git
               root store (string-join (cl-mapcar (lambda (file oid)
                                                   (concat (cdr file) " " oid "\t" (car file) "\0"))
                                                 files hashes))
               "update-index" "-z" "--index-info"))
            (string-trim (niwa-workspace-snapshot--git root store nil "write-tree"))))
      (when (file-exists-p index) (delete-file index))
      (when (file-exists-p (concat index ".lock")) (delete-file (concat index ".lock"))))))

(defun niwa-workspace-snapshot-capture (session)
  "Best-effort capture of SESSION's saved workspace, or nil if unavailable."
  (condition-case nil
      (when-let* (((not (gethash session niwa-workspace-snapshot--timed-out)))
                  (root (niwa-workspace-snapshot--root session))
                  (store (niwa-workspace-snapshot--store root))
                  ((executable-find "git")))
        (let* ((niwa-workspace-snapshot--deadline (+ (float-time) niwa-workspace-snapshot--timeout))
               (dir (niwa-session-artifacts-sessions-dir (niwa-session-workspace session)))
               (local-dir (unless (file-remote-p dir) (file-name-as-directory (file-truename dir)))))
          (cons root (niwa-workspace-snapshot--tree root store local-dir))))
    (niwa-workspace-snapshot-timeout (puthash session t niwa-workspace-snapshot--timed-out) nil)
    (error nil)))

(defun niwa-workspace-snapshot--ref (id)
  "Return the private checkpoint ref for conversation fork point ID."
  (concat "refs/niwa/turns/" (secure-hash 'sha256 id)))

(defun niwa-workspace-snapshot--operations (root store before after operations)
  "Keep text OPERATIONS for changed paths in both BEFORE and AFTER trees.
Store them in STORE, relative to ROOT.
Only the candidate planner uses these boundaries; they are not undo proof."
  (when (and operations (not (equal before after)))
    (let* ((coding (or file-name-coding-system default-file-name-coding-system))
           (captured (make-hash-table :test #'equal))
           (paths (niwa-workspace-snapshot--git
                   root store nil "diff-tree" "--name-only" "--diff-filter=M" "--no-renames"
                   "--no-commit-id" "-r" "-z" before after)))
      (dolist (path (split-string paths "\0" t))
        (puthash (file-name-concat root (decode-coding-string path coding)) t captured))
      (when-let* ((entries
           (cl-loop for (path . pair) in operations
                    when (gethash path captured)
                    collect
                    (let* ((pre (and (consp pair) (plist-get (car pair) :bytes)))
                           (post (and (consp pair) (plist-get (cdr pair) :bytes)))
                           (data (if (cl-every (lambda (s)
                                                (and (stringp s) (not (string-search "\0" s))
                                                     (<= (length s) niwa-workspace-snapshot--max-bytes)))
                                              (list pre post))
                                     (concat pre "\0" post) ""))
                           (blob (string-trim (niwa-workspace-snapshot--git
                                               root store data "hash-object" "-w" "--stdin"))))
                      (format "100644 blob %s\t%s\0" blob (secure-hash 'sha256 path))))))
        (string-trim (niwa-workspace-snapshot--git root store (string-join entries) "mktree" "-z"))))))

(defun niwa-workspace-snapshot-publish (before after id &optional operations)
  "Bind BEFORE and AFTER captures and OPERATIONS to fork point ID."
  (ignore-errors
    (when-let* (((and before after id (equal (car before) (car after))))
                (root (car before))
                (store (niwa-workspace-snapshot--store root))
                ((file-directory-p store)))
      (let* ((niwa-workspace-snapshot--deadline (+ (float-time) niwa-workspace-snapshot--timeout))
             (base (string-trim (niwa-workspace-snapshot--git
                                 root store nil "commit-tree" (cdr before) "-m" "Turn start")))
             (tree (niwa-workspace-snapshot--operations root store (cdr before) (cdr after) operations))
             (receipts (and tree (string-trim (niwa-workspace-snapshot--git
                                               root store nil "commit-tree" tree "-m" "Tool boundaries"))))
             (subject (if (equal (cdr before) (cdr after)) "Turn end (unchanged)" "Turn end"))
             (tip (string-trim (apply #'niwa-workspace-snapshot--git
                                      root store nil "commit-tree" (cdr after) "-p" base "-m" subject
                                      (when receipts (list "-p" receipts))))))
        (niwa-workspace-snapshot--git root store nil "update-ref" (niwa-workspace-snapshot--ref id)
                                     tip (make-string (length tip) ?0))))))

(defun niwa-workspace-snapshot-turns (session first)
  "Return SESSION's fork-point identities from turn FIRST onward."
  (delete-dups (cl-loop for segment in (niwa-session-prompt-index session)
                        append (cl-loop for prompt in (cdr segment)
                                        for turn = (plist-get prompt :cum-turn)
                                        for id = (plist-get prompt :fork-point-id)
                                        when (and (integerp turn) (>= turn first) (stringp id))
                                        collect (cons turn id)))))

(defun niwa-workspace-snapshot-available-p (session first)
  "Return non-nil if SESSION has a changed private checkpoint from FIRST onward."
  (ignore-errors
    (when-let* ((turns (niwa-workspace-snapshot-turns session first))
                (root (niwa-workspace-snapshot--root session))
                (store (niwa-workspace-snapshot--store root))
                ((file-directory-p store)))
      (let* ((niwa-workspace-snapshot--deadline (+ (float-time) niwa-workspace-snapshot--timeout))
             (changed (make-hash-table :test #'equal)))
        (dolist (line (split-string (niwa-workspace-snapshot--git
                                     root store nil "for-each-ref" "--format=%(refname) %(subject)" "refs/niwa/turns") "\n" t))
          (when (string-suffix-p " Turn end" line)
            (puthash (string-remove-suffix " Turn end" line) t changed)))
        (cl-some (lambda (turn) (gethash (niwa-workspace-snapshot--ref (cdr turn)) changed)) turns)))))

(defun niwa-workspace-snapshot-changes (session id)
  "Return a list of saved differences for SESSION and fork point ID, or nil.
The list starts with t to distinguish an empty capture from an unavailable one."
  (ignore-errors
    (when-let* ((root (niwa-workspace-snapshot--root session))
                (store (niwa-workspace-snapshot--store root))
                ((file-directory-p store)))
      (let* ((niwa-workspace-snapshot--deadline (+ (float-time) niwa-workspace-snapshot--timeout))
             (tip (niwa-workspace-snapshot--ref id))
             (parts (split-string (niwa-workspace-snapshot--git
                                   root store nil "diff-tree" "--raw" "-r" "-z" "--no-renames"
                                   "--no-abbrev" (concat tip "^") tip) "\0" t))
             (parents (split-string (niwa-workspace-snapshot--git root store nil "rev-list" "--parents" "-1" tip)))
             (receipts (when (nth 2 parents)
                         (split-string (niwa-workspace-snapshot--git
                                        root store nil "ls-tree" "--name-only" "-z" (nth 2 parents)) "\0" t)))
             (coding (or file-name-coding-system default-file-name-coding-system)))
        (cons t
              (cl-loop for (header raw-path) on parts by #'cddr
                       for (old-mode new-mode old new status) = (split-string (substring header 1))
                       for path = (file-name-concat root (decode-coding-string raw-path coding))
                       for key = (secure-hash 'sha256 path)
                       collect (list path status
                                     (and (member old-mode '("100644" "100755"))
                                          (niwa-workspace-snapshot--git root store nil "cat-file" "blob" old))
                                     (and (member new-mode '("100644" "100755"))
                                          (niwa-workspace-snapshot--git root store nil "cat-file" "blob" new))
                                     old-mode new-mode
                                     (when (member key receipts)
                                       (let ((pair (niwa-workspace-snapshot--git
                                                    root store nil "cat-file" "blob"
                                                    (concat (nth 2 parents) ":" key))))
                                         (if (string-empty-p pair) 'ambiguous
                                           (split-string pair "\0")))))))))))

(provide 'niwa-workspace-snapshot)
;;; niwa-workspace-snapshot.el ends here
