;;; niwa-note-draft.el --- Private local snapshots for Note drafts -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:

;; A saved-worktree copy and checkpoint for one Note session.  Its binding
;; lives beside the draft, outside both Git repositories and the transcript.
;; This is not a sandbox for commands that can name arbitrary paths.

;;; Code:

(require 'cl-lib)
(require 'crm)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'niwa-change)
(require 'niwa-structs)
(require 'niwa-utilities)

(defvar niwa-sessions-directory)

(defun niwa-note-draft--parent ()
  "Return the private local draft storage path."
  (file-name-as-directory (expand-file-name "niwa-note-drafts" user-emacs-directory)))

(defun niwa-note-draft-directory-name-p (directory)
  "Return non-nil if DIRECTORY has the reserved local draft syntax.
Recognize drafts from other Emacs configurations without trusting their paths."
  (and (stringp directory) (not (file-remote-p directory))
       (file-name-absolute-p directory)
       (string-match-p "/niwa-note-drafts/note-draft-[[:alnum:]]+/?\\'"
                       (expand-file-name directory))))

(defun niwa-note-draft--binding-file (draft)
  "Return the binding path for DRAFT in the private storage directory."
  (let ((parent (niwa-note-draft--parent)))
    (unless (and (niwa-note-draft-directory-name-p draft)
                 (equal parent (file-name-directory (directory-file-name draft)))
                 (equal parent (file-truename parent))
                 (zerop (logand #o077 (or (file-modes parent) #o777))))
      (user-error "Note draft is not in this Emacs's private draft storage"))
    (concat (directory-file-name draft) ".eld")))

(defun niwa-note-draft-select-ignored (choices)
  "Return explicitly selected ignored inputs from CHOICES."
  (when choices
    (when noninteractive
      (user-error "Start the private draft interactively to select ignored inputs"))
    (if (seq-some (lambda (name) (string-match-p crm-separator name)) choices)
        (let (name selected)
          (while (and choices
                      (not (string-empty-p
                            (setq name (completing-read "Ignored build input to copy (empty finishes): "
                                                        choices nil t)))))
            (push name selected)
            (setq choices (remove name choices)))
          (nreverse selected))
      (completing-read-multiple "Ignored build inputs to copy (empty means none): " choices nil t))))

(defun niwa-note-draft-confirm (inventory &optional omitted)
  "Show INVENTORY and OMITTED ignored paths; ask before copying saved files."
  (when noninteractive
    (user-error "Start the private draft interactively to review its inventory"))
  (save-window-excursion
    (with-temp-buffer-window "*Niwa private draft inventory*" nil nil
      (princ "Only saved bytes are copied. .git, .niwa, .worktrees, .scratch and editor locks are excluded.\n")
      (princ "The configured session store is excluded even when it is outside .niwa.\n")
      (princ "Ignored inputs are copied but not checkpointed. Check for secrets before approving.\n\n")
      (pcase-dolist (`(,path ,checkpoint) inventory)
        (princ (format "%s %S\n" (if checkpoint "checkpoint" "input only") path)))
      (when omitted
        (princ "\nIgnored entries not copied (include needed inputs; missing dependencies are not tested):\n")
        (dolist (name omitted) (princ (format "  %S\n" name)))))
    (yes-or-no-p "Copy this inventory into a private draft? ")))

(defun niwa-note-draft-start (origin)
  "Create a reviewed private draft for local checkout ORIGIN."
  (when (file-remote-p origin)
    (user-error "Private drafts are not supported over TRAMP; no request was sent"))
  (let* ((origin (niwa-note-draft--root origin))
         (parent (niwa-note-draft--parent))
         (stores (niwa-note-draft--session-store-paths origin))
         (ignored (niwa-note-draft--names origin "ls-files" "--others" "--ignored"
                                         "--exclude-standard" "--directory"
                                         "--no-empty-directory" "-z"))
         (excluded (lambda (path) (niwa-note-draft--excluded-input-p path stores)))
         (choices (seq-remove excluded ignored))
         (selected (niwa-note-draft-select-ignored choices))
         (extras (cl-loop for entry in selected
                          unless (member entry choices)
                          do (user-error "Ignored draft input was not offered: %s" entry)
                          append (if (string-suffix-p "/" entry)
                                     (seq-remove excluded
                                                 (niwa-note-draft--names
                                                  origin "ls-files" "--others" "--ignored"
                                                  "--exclude-standard" "-z" "--" entry))
                                   (list entry)))))
    (unless (and (not (file-remote-p parent)) (equal parent (file-truename parent))
                 (not (file-in-directory-p parent origin)))
      (user-error "Niwa's private Note draft storage must be local and outside the checkout"))
    (unless (file-directory-p parent)
      (make-directory parent t)
      (set-file-modes parent #o700))
    (unless (zerop (logand #o077 (file-modes parent)))
      (user-error "Note draft storage must not be accessible to other users"))
    (niwa-note-draft-create
     origin parent extras
     (lambda (inventory)
       (niwa-note-draft-confirm inventory (seq-remove (lambda (name) (member name selected)) ignored))))))

(defun niwa-note-draft-save (binding session-id)
  "Persist BINDING for exactly SESSION-ID, without copying draft contents."
  (niwa--write-file-atomically
   (niwa-note-draft--binding-file (plist-get binding :draft))
   (let ((print-length nil) (print-level nil)) (prin1-to-string (cons session-id binding)))
   'utf-8-unix #o600))

(defun niwa-note-draft--discard-target (binding path)
  "Return PATH if it still names BINDING's directory, or nil if absent."
  (when-let* ((attrs (file-attributes (directory-file-name path))))
    (unless (and (eq t (file-attribute-type attrs))
                 (equal (file-attribute-file-identifier attrs) (plist-get binding :draft-id)))
      (user-error "Refusing to discard a replacement directory: %s" path))
    path))

(defun niwa-note-draft-restore (directory origin session-id &optional discarding)
  "Load DIRECTORY's binding for ORIGIN and SESSION-ID.
DISCARDING permits a partially removed draft, but never a replacement."
  (unless (or discarding (file-directory-p directory))
    (user-error "This draft is gone; checkout execution is disabled"))
  (let* ((file (niwa-note-draft--binding-file directory))
         (record (when (and (file-regular-p file) (not (file-symlink-p file)))
                   (with-temp-buffer
                     (insert-file-contents file)
                     (let ((read-circle nil)) (read (current-buffer)))))))
    (unless (and record (equal session-id (car record))
                 (if discarding
                     (and (equal directory (plist-get (cdr record) :draft))
                          (equal (niwa-note-draft--root origin) (plist-get (cdr record) :origin))
                          (progn (or (niwa-note-draft--discard-target (cdr record) (concat file ".discarding"))
                                     (niwa-note-draft--discard-target (cdr record) directory))
                                 t))
                   (equal directory (niwa-note-draft-directory (cdr record) origin))))
      (user-error "Note draft binding is missing or invalid; checkout execution is disabled"))
    (cdr record)))

(defun niwa-note-draft-discard-unlaunched (binding)
  "Remove BINDING and its draft after a launch that did not publish."
  (let* ((draft (niwa-note-draft-directory binding (plist-get binding :origin)))
         (file (niwa-note-draft--binding-file draft)))
    (when (file-exists-p file) (delete-file file))
    (delete-directory draft t)))

(defun niwa-note-draft-discard-published (session archive)
  "Remove SESSION's private Note draft; ARCHIVE saves each deletion status."
  (unless (and (niwa-session-note-conversation session)
               (not (eq 'discarded (niwa-session-note-conversation session))))
    (user-error "Only Note drafts can be discarded here"))
  (let* ((retrying (eq 'discarding (niwa-session-note-conversation session)))
         (draft (if retrying (niwa-session-working-directory session)
                  (plist-get (niwa-session-draft session) :draft)))
         (binding (niwa-note-draft-restore draft (niwa-workspace-root (niwa-session-workspace session))
                                          (niwa-session-session-id session) retrying))
         (file (niwa-note-draft--binding-file draft))
         (held (concat file ".discarding"))
         (evidence (niwa-note-draft--run-file binding)))
    (unless retrying (funcall archive 'discarding))
    (let ((inhibit-quit t))
      ;; Verify what was moved, not what the old path named before rename.
      (when (and (not (niwa-note-draft--discard-target binding held))
                 (niwa-note-draft--discard-target binding draft))
        (rename-file (directory-file-name draft) held)
        (condition-case err
            (niwa-note-draft--discard-target binding held)
          (user-error
           (unless (file-attributes (directory-file-name draft))
             (rename-file held (directory-file-name draft)))
           (signal (car err) (cdr err))))))
    ;; Replacing HELD between this check and deletion requires a same-user writer in private storage.
    (when (niwa-note-draft--discard-target binding held) (delete-directory held t))
    (when (file-attributes held)
      (user-error "The Note draft was not removed; retry discarding it"))
    (funcall archive 'discarded)
    (setf (niwa-session-draft session) nil)
    (when (file-exists-p evidence) (delete-file evidence))
    (delete-file file)))

(defun niwa-note-draft-session-root (session)
  "Return SESSION's validated draft directory; return nil for ordinary Chat."
  (when session
    (pcase (niwa-session-note-conversation session)
      ('discarding (user-error "Finish discarding this Note draft before continuing"))
      ('discarded (user-error "This Note draft was discarded; send a new Note to work in a draft")))
    (if-let* ((binding (niwa-session-draft session)))
        (niwa-note-draft-directory binding
                                   (niwa-workspace-root (niwa-session-workspace session)) t)
      (when (niwa-session-note-conversation session)
        (user-error "This Note has no draft binding; send a new Note to work in a draft")))))

(defun niwa-note-draft-assert-path (root path)
  "Refuse canonical PATH outside ROOT or naming internal metadata."
  (let ((path (file-name-as-directory path)))
    (unless (and (string-prefix-p root path)
                 (not (niwa-note-draft--reserved-p (substring path (length root)))))
      (user-error "Use a path inside the private Note draft, not %s" path))))

(defun niwa-note-draft-assert-proposable (binding root name)
  "Check that NAME in ROOT is an existing BINDING checkpoint input."
  (unless (assoc name (plist-get binding :modes))
    (user-error "Note Apply needs an existing checkpointed file: %s" name))
  (niwa-note-draft--file root name))

(defun niwa-note-draft--git (root &rest args)
  "Run local Git plumbing for ROOT with ARGS and return its literal stdout."
  (let ((default-directory root)
        (coding-system-for-read 'no-conversion)
        (process-environment
         (append '("GIT_CONFIG_NOSYSTEM=1" "GIT_CONFIG_GLOBAL=/dev/null"
                   "GIT_ATTR_NOSYSTEM=1")
                 (seq-remove (lambda (entry) (string-prefix-p "GIT_" entry))
                             process-environment))))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (unless (eq 0 (apply #'call-process "git" nil '(t nil) nil
                           "--no-optional-locks" "--literal-pathspecs" args))
        (user-error "Draft Git operation failed (%s)" (car args)))
      (buffer-string))))

(defun niwa-note-draft--root (path)
  "Return canonical local directory PATH or refuse it."
  (unless (and (stringp path) (file-name-absolute-p path)
               (not (file-remote-p path)) (file-directory-p path))
    (user-error "Note draft requires an existing local directory"))
  (file-name-as-directory (file-truename path)))

(defun niwa-note-draft--reserved-p (path)
  "Return whether PATH names metadata or private working material."
  (seq-some (lambda (part) (member (downcase part) '(".git" ".niwa" ".worktrees" ".scratch")))
            (split-string path "/")))

(defun niwa-note-draft--session-store-paths (origin)
  "Return lexical and physical session store prefixes within ORIGIN."
  (when (bound-and-true-p niwa-sessions-directory)
    (let ((configured (file-name-as-directory (expand-file-name niwa-sessions-directory origin))))
      (unless (file-remote-p configured)
        (let ((paths (delete-dups (list configured (file-name-as-directory (file-truename configured))))))
          (when (seq-some (lambda (path) (string-prefix-p path origin)) paths)
            (user-error "The checkout is at or inside the configured session store; choose a separate store"))
          (cl-loop for path in paths when (string-prefix-p origin path)
                   collect (substring path (length origin))))))))

(defun niwa-note-draft--excluded-input-p (name stores)
  "Return non-nil if NAME is reserved metadata or in one of the STORES."
  (or (niwa-note-draft--reserved-p name)
      (seq-some (lambda (store) (string-prefix-p store (file-name-as-directory name))) stores)))

(defun niwa-note-draft--path (root name)
  "Return a lexical path for safe inventory NAME below ROOT."
  (unless (and (stringp name) (not (file-name-absolute-p name))
               (not (niwa-note-draft--reserved-p name))
               (not (seq-some (lambda (part) (member part '("" "." "..")))
                              (split-string name "/"))))
    (user-error "Unsupported file in Note draft inventory"))
  (file-name-concat root name))

(defun niwa-note-draft--file (root name)
  "Resolve an ordinary relative NAME below ROOT without following symlinks."
  (let ((path (niwa-note-draft--path root name)))
    (unless (and (equal path (file-truename path)) (file-regular-p path))
      (user-error "Note draft requires saved regular files without symlinks"))
    path))

(defun niwa-note-draft--stat (path)
  "Return PATH identity and change metadata, excluding access time."
  (let ((attrs (file-attributes path)))
    (unless attrs (user-error "Note draft input disappeared"))
    (list (file-attribute-file-identifier attrs)
          (file-attribute-type attrs) (file-attribute-size attrs)
          (file-attribute-modification-time attrs)
          (file-attribute-status-change-time attrs) (file-modes path 'nofollow))))

(defun niwa-note-draft--names (root &rest args)
  "Return nul-delimited Git inventory from ROOT for ARGS."
  (split-string (decode-coding-string (apply #'niwa-note-draft--git root args)
                                      (or file-name-coding-system 'utf-8-unix))
                "\0" t))

(defun niwa-note-draft--inventory (origin extra)
  "Discover ORIGIN's saved files and classify reviewed ignored paths EXTRA."
  (let* ((tracked (niwa-note-draft--names origin "ls-files" "--cached" "-z"))
         (untracked (seq-remove
                     (lambda (name)
                       (and (string-prefix-p ".#" (file-name-nondirectory name))
                            (file-symlink-p (file-name-concat origin name))))
                     (niwa-note-draft--names origin "ls-files" "--others" "--exclude-standard" "-z")))
         (stores (niwa-note-draft--session-store-paths origin))
         (names (seq-remove (lambda (name) (niwa-note-draft--excluded-input-p name stores))
                            (delete-dups (append tracked untracked))))
         (extra (delete-dups (copy-sequence extra)))
         (inputs (make-hash-table :test #'equal))
         (ignored (when extra (make-hash-table :test #'equal))))
    (when extra
      (dolist (group (seq-partition extra 32))
        (dolist (name (apply #'niwa-note-draft--names origin "ls-files" "--others" "--ignored"
                             "--exclude-standard" "-z" "--" group))
          (puthash name t ignored))))
    (dolist (name extra)
      (when (niwa-note-draft--excluded-input-p name stores)
        (user-error "A reserved input cannot be copied to the private draft: %s" name))
      (unless (gethash name ignored)
        (user-error "Extra Note draft inputs must be explicitly ignored files")))
    (dolist (name (append names extra)) (puthash name t inputs))
    (mapcar (lambda (name)
              (let* ((path (niwa-note-draft--path origin name))
                     (stat (niwa-note-draft--stat path))
                     (link (cadr stat)))
                (if (stringp link)
                    (let ((peer (concat (file-name-directory name) link))
                          (parent (file-name-directory path)))
                (unless (and (not (file-name-absolute-p link))
                                   (equal parent (file-truename parent))
                                   (gethash peer inputs)
                                   (niwa-note-draft--file origin peer))
                        (user-error "Draft link must point directly to another copied file: %s" name)))
                  (niwa-note-draft--file origin name))
                (list name (not (and ignored (gethash name ignored))) stat)))
            (append names extra))))

(defun niwa-note-draft--copy (source destination stat)
  "Copy approved SOURCE identity STAT to new DESTINATION, not a link."
  (condition-case nil
      (progn
        (make-directory (file-name-directory destination) t)
        (niwa-pin-with-file source
          (let ((pinned (niwa-pin-open-path source)))
            (unless (and (file-equal-p source pinned) (equal stat (niwa-note-draft--stat source)))
              (user-error "Note draft input changed before copy"))
            (copy-file pinned destination nil t)))
        (set-file-modes destination (logand (nth 5 stat) #o777)))
    ((file-error niwa-pin-refused) (user-error "Could not copy an approved Note draft input"))))

(defun niwa-note-draft--checkpoint-files (draft inventory)
  "Index the copied regular files in DRAFT from approved INVENTORY.
Hash literal bytes: attributes and clean filters must not rewrite a baseline."
  (dolist (group (seq-partition (seq-filter (lambda (entry) (and (cadr entry) (not (cadr (nth 2 entry)))))
                                            inventory) 16))
    (let ((hashes (split-string (apply #'niwa-note-draft--git draft "hash-object" "-w" "--no-filters"
                                       "--" (mapcar #'car group)) "\n" t)))
      (unless (= (length hashes) (length group)) (error "Draft baseline object count mismatch"))
      (apply #'niwa-note-draft--git draft "update-index" "--add"
             (cl-mapcan (lambda (entry hash)
                          (list "--cacheinfo"
                                (format "%s,%s,%s" (if (zerop (logand #o111 (nth 5 (nth 2 entry))))
                                                       "100644" "100755")
                                        hash (car entry))))
                        group hashes)))))

(defun niwa-note-draft--relocation-warnings (draft origin inventory)
  "Identify common relocation problems in DRAFT for ORIGIN's INVENTORY."
  (let ((origin-pattern (concat (regexp-quote (encode-coding-string (directory-file-name origin)
                                                                    'utf-8-unix))
                                (rx (group (or (any "/\"' ;\t\r\n") eos)))))
        absolute history)
    (pcase-dolist (`(,name ,_ ,stat) inventory)
      ;; shortcut: scan common build entry points and generated dependency metadata,
      ;; extend the list when a real project exposes another recurring format.
      (when (string-match-p
             (rx (or bos "/")
                 (or "Makefile" "makefile" "GNUmakefile" "CMakeCache.txt"
                     "CMakeLists.txt" "package.json" "package-lock.json"
                     "pyproject.toml" "direct_url.json" "Cargo.toml" "go.mod"
                     (seq (+ (not (any "/"))) (or ".pth" ".egg-link" ".pc"))) eos)
             name)
        (let* ((link (cadr stat))
               (file (niwa-note-draft--file
                      draft (if link (concat (file-name-directory name) link) name))))
          (with-temp-buffer
            (insert-file-contents-literally file nil 0
                                            (min (file-attribute-size (file-attributes file)) 65536))
            (when (re-search-forward origin-pattern nil t)
              (push (format "%S" name) absolute))
            (goto-char (point-min))
            (when (re-search-forward
                   (rx (or (seq symbol-start "git" (+ blank)
                                (or "describe" "log" "show" "rev-list"))
                           "setuptools_scm" "hatch-vcs")) nil t)
              (push (format "%S" name) history))))))
    (delq nil
          (list (when absolute
                  (format "Absolute checkout paths in %s can read or write the original"
                          (string-join (nreverse absolute) ", ")))
                (when history
                  (format "Build inputs in %s may depend on Git history; the draft has only a private checkpoint"
                          (string-join (nreverse history) ", ")))))))

(defun niwa-note-draft-create (origin parent extra approve)
  "Create a private local Git draft of ORIGIN below PARENT.
Discover saved tracked and nonignored untracked files.  EXTRA is an explicit
list of ignored build inputs; copy but never checkpoint them.  A relative
link directly naming another approved regular file is recreated in the
draft, not followed into the checkout or offered for Apply.  Call
APPROVE with the complete `(NAME CHECKPOINT)' inventory before reading any
candidate bytes.  A nil result refuses the copy.  Git's local ignores apply;
user Git configuration is not loaded.  This approval is not secret detection.
PARENT is caller-owned storage outside ORIGIN.  Return a serializable binding;
the caller owns its persistence and the draft's lifetime."
  (let* ((origin (niwa-note-draft--root origin))
         (parent (niwa-note-draft--root parent)))
    (unless (and (not (or (equal origin parent) (file-in-directory-p parent origin)))
                 (equal origin (niwa-note-draft--root
                                (string-trim-right
                                 (decode-coding-string
                                  (niwa-note-draft--git origin "rev-parse" "--show-toplevel")
                                  (or file-name-coding-system 'utf-8-unix)) "\n"))))
      (user-error "Note draft needs the checkout root and separate storage"))
    (let* ((stores (niwa-note-draft--session-store-paths origin))
           (inventory (niwa-note-draft--inventory origin extra))
           (origin-id (car (niwa-note-draft--stat origin)))
           draft complete)
      (unless (funcall approve (mapcar (lambda (entry) (list (copy-sequence (car entry)) (cadr entry)))
                                       inventory))
        (user-error "Note draft inventory was not approved"))
      (unless (equal stores (niwa-note-draft--session-store-paths origin))
        (user-error "The configured session store changed during draft review"))
      (unwind-protect
          (progn
            (setq draft (file-name-as-directory
                         (make-temp-file (file-name-concat parent "note-draft-") t)))
            (niwa-note-draft--git draft "init" "--quiet" "--template=")
            (dolist (entry inventory)
              (pcase-let* ((`(,name ,checkpoint ,stat) entry)
                           (destination (file-name-concat draft name)))
                (if (stringp (cadr stat))
                    (progn
                      (make-directory (file-name-directory destination) t)
                      (make-symbolic-link (cadr stat) destination)
                      (when checkpoint (niwa-note-draft--git draft "update-index" "--add" "--" name)))
                  (niwa-note-draft--copy (niwa-note-draft--file origin name) destination stat))))
            (let ((warnings (niwa-note-draft--relocation-warnings draft origin inventory)))
              (when (and warnings
                         (not (yes-or-no-p
                               (concat (string-join warnings ". ")
                                       ". This copy may not build faithfully. Continue? "))))
                (user-error "Draft copy cancelled")))
            (niwa-note-draft--checkpoint-files draft inventory)
            (unless (and (equal origin-id (car (niwa-note-draft--stat origin)))
                         (equal inventory (niwa-note-draft--inventory origin extra)))
              (user-error "Saved workspace changed during Note draft creation"))
            (let* ((tree (string-trim (niwa-note-draft--git draft "write-tree")))
                   (commit (string-trim (niwa-note-draft--git
                                         draft "-c" "user.name=Niwa" "-c" "user.email=niwa@localhost"
                                         "commit-tree" tree "-m" "Saved draft inputs"))))
              (niwa-note-draft--git draft "update-ref" "HEAD" commit)
              (setq complete t)
              (list :version 1 :origin origin :origin-id origin-id :draft draft
                    :draft-id (car (niwa-note-draft--stat draft)) :baseline commit
                    :ignored-inputs (copy-sequence extra)
                    :git-id (car (niwa-note-draft--stat (file-name-concat draft ".git/")))
                    :modes (cl-loop for (name checkpoint stat) in inventory
                                    when (and checkpoint (not (cadr stat)))
                                    collect (cons name (logand (nth 5 stat) #o777))))))
        (when (and draft (not complete)) (delete-directory draft t))))))

(defun niwa-note-draft-directory (binding origin &optional identity-only)
  "Validate BINDING for ORIGIN and return its draft, without fallback.
IDENTITY-ONLY skips verifying the baseline's Git object on routine dispatch."
  (unless binding (user-error "Note draft binding is missing"))
  (let* ((origin (niwa-note-draft--root origin))
         (draft (niwa-note-draft--root (plist-get binding :draft)))
         (git (file-name-concat draft ".git/"))
         (baseline (plist-get binding :baseline)))
    (unless (and (eql 1 (plist-get binding :version))
                 (equal origin (plist-get binding :origin))
                 (equal draft (plist-get binding :draft))
                 (not (equal draft origin)) (not (file-in-directory-p draft origin))
                 (equal (car (niwa-note-draft--stat origin)) (plist-get binding :origin-id))
                 (equal (car (niwa-note-draft--stat draft)) (plist-get binding :draft-id))
                 (file-directory-p git) (equal (file-truename git) git)
                 (equal (car (niwa-note-draft--stat git)) (plist-get binding :git-id))
                 (not (seq-some (lambda (name)
                                  (let ((path (file-name-concat git name)))
                                    (or (file-exists-p path) (file-symlink-p path))))
                                '("commondir" "objects/info/alternates")))
                 (stringp baseline) (string-match-p "\\`[[:xdigit:]]\\{40,64\\}\\'" baseline)
                 (or identity-only
                     (equal "commit\n" (niwa-note-draft--git draft "cat-file" "-t" baseline))))
      (user-error "Note draft binding is no longer valid"))
    draft))

(defun niwa-note-draft--revision-names (binding root &optional extra)
  "List the saved input paths in ROOT for BINDING and proposed EXTRA names."
  (unless (plist-member binding :ignored-inputs)
    (user-error "This draft predates revision capture; its copied ignored inputs are unknown"))
  (let ((stores (niwa-note-draft--session-store-paths (plist-get binding :origin))))
    (seq-remove
     (lambda (name) (niwa-note-draft--excluded-input-p name stores))
     (sort (delete-dups (append (niwa-note-draft--names
                                root "ls-files" "--cached" "--others" "--exclude-standard" "-z")
                               (copy-sequence (plist-get binding :ignored-inputs))
                               extra)) #'string<))))

(defconst niwa-note-draft--fingerprint-script
  "import hashlib, json, os, subprocess, sys

def fingerprint(config):
    root, extra, stores = config
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
               GIT_ATTR_NOSYSTEM='1')
    names = subprocess.check_output(
        ['git', '--no-optional-locks', '--literal-pathspecs', 'ls-files',
         '--cached', '--others', '--exclude-standard', '-z'],
        cwd=root, env=env, stderr=subprocess.DEVNULL).split(b'\\0')
    digest = hashlib.sha256()
    reserved = {b'.git', b'.niwa', b'.worktrees', b'.scratch'}
    stores = tuple(map(os.fsencode, stores))
    root = os.fsencode(root)
    for name in sorted(set(names).union(map(os.fsencode, extra)) - {b''}):
        parts = name.lower().split(b'/')
        if reserved.intersection(parts) or (name + b'/').startswith(stores):
            continue
        if any(part in (b'', b'.', b'..') for part in parts):
            raise ValueError('invalid draft input path')
        try:
            st = os.lstat(os.path.join(root, name))
            info = (st.st_dev, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
        except FileNotFoundError:
            info = None
        digest.update(repr((name, info)).encode('ascii') + b'\\n')
    return digest.hexdigest()

if len(sys.argv) == 1:
    print(fingerprint(json.load(sys.stdin)))
else:
    capture = sys.argv[1]
    try:
        with open(os.path.join(capture, 'inputs'), encoding='utf-8') as config:
            stamp = fingerprint(json.load(config))
        with open(os.path.join(capture, 'fingerprint'), 'x', encoding='ascii') as out:
            out.write(stamp + '\\n')
    except (OSError, ValueError, subprocess.SubprocessError):
        pass"
  "Inventory draft metadata, optionally recording it for the shell launcher.")

(defun niwa-note-draft--input-config (binding root)
  "Return the fingerprint inventory configuration for BINDING at ROOT."
  (when (plist-member binding :ignored-inputs)
    (json-serialize
     (vector root (vconcat (plist-get binding :ignored-inputs))
             (vconcat (niwa-note-draft--session-store-paths (plist-get binding :origin)))))))

(defun niwa-note-draft--input-fingerprint (binding root)
  "Fingerprint ROOT's saved input metadata for BINDING at Apply."
  (when-let* ((config (niwa-note-draft--input-config binding root))
              (python (executable-find "python3")))
    (with-temp-buffer
      (insert config)
      (let ((coding-system-for-write 'utf-8-unix))
        (when (eq 0 (call-process-region (point-min) (point-max) python t '(t nil) nil
                                         "-I" "-c" niwa-note-draft--fingerprint-script))
          (string-trim (buffer-string)))))))

(defun niwa-note-draft-tested-revision (session run)
  "Hash RUN's inputs for Apply only if SESSION's draft is unchanged.
Return `changed' on a verified mismatch, `not-captured' for a command
without capture, or nil if the saved evidence cannot be verified."
  (when (plist-get run :result)
    (if-let* ((fingerprint (plist-get run :fingerprint)))
        (when-let* ((binding (niwa-session-draft session))
                    (root (niwa-note-draft-session-root session))
                    (before (niwa-note-draft--input-fingerprint binding root)))
          (if (not (equal fingerprint before))
              'changed
            (let ((revision (niwa-note-draft-revision binding root)))
              (when-let* ((after (niwa-note-draft--input-fingerprint binding root)))
                (if (equal fingerprint after) revision 'changed)))))
      (if (plist-member run :fingerprint) 'not-captured
        (plist-get run :revision)))))

(defun niwa-note-draft-revision (binding root &optional accepted)
  "Hash saved project inputs in ROOT for BINDING, with ACCEPTED image overrides.
Include explicitly copied ignored inputs, but not other ignored output or
Git metadata.  ACCEPTED holds `(BEFORE . AFTER)' snapshots for Note Apply."
  (let* ((overrides
          (mapcar (lambda (pair)
                    (cons (file-relative-name (plist-get (cdr pair) :path) root)
                          (cdr pair))) accepted))
         (names (niwa-note-draft--revision-names binding root (mapcar #'car overrides))))
    (with-temp-buffer
      (dolist (name names)
        (let* ((path (niwa-note-draft--path root name))
                 (parent (file-name-directory path))
                 (image (cdr (assoc name overrides)))
                 (link (file-symlink-p path)))
            (unless (equal parent (file-truename parent))
              (user-error "Draft revision cannot follow a directory link: %s" name))
            (when-let* ((entry
                         (cond
                          (image (when (plist-get image :exists)
                                   (list (plist-get image :mode)
                                         (secure-hash 'sha256 (plist-get image :bytes)))))
                          (link (unless (and (not (file-name-absolute-p link))
                                             (string-prefix-p root (file-truename path)))
                                  (user-error "Draft revision cannot verify an external link: %s" name))
                                (list 'link (secure-hash 'sha256 (encode-coding-string link 'utf-8-unix))))
                          ((file-regular-p path)
                           (let ((stat (niwa-note-draft--stat path))
                                 (snapshot (niwa-change-snapshot path)))
                             (unless (and (plist-get snapshot :exists)
                                          (equal stat (niwa-note-draft--stat path)))
                               (user-error "Saved input changed during revision capture: %s" name))
                             (list (plist-get snapshot :mode)
                                   (secure-hash 'sha256 (plist-get snapshot :bytes)))))
                          ((file-exists-p path)
                           (user-error "Unsupported draft revision input: %s" name)))))
              (insert (secure-hash 'sha256 (encode-coding-string name 'utf-8-unix)) " "
                      (if (eq (car entry) 'link) "link" (number-to-string (car entry)))
                      " " (cadr entry) "\n"))))
      (secure-hash 'sha256 (current-buffer)))))

(defun niwa-note-draft--run-file (binding)
  "Return the private latest command record path for BINDING."
  (concat (niwa-note-draft--binding-file (plist-get binding :draft)) ".run"))

(defun niwa-note-draft-last-run (binding)
  "Return BINDING's last captured build or test command, if available."
  (let ((file (niwa-note-draft--run-file binding)))
    (when (and (not (file-symlink-p file)) (file-regular-p file))
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer))))))

(defun niwa-note-draft--save-run (binding run)
  "Write the private command evidence RUN for BINDING."
  (niwa--write-file-atomically (niwa-note-draft--run-file binding)
                               (let ((print-length nil) (print-level nil)) (prin1-to-string run))
                               'utf-8-unix #o600))

(defun niwa-note-draft-start-run (session command directory kind)
  "Prepare to capture SESSION's inputs before COMMAND runs in DIRECTORY.
KIND identifies Bash versus an Emacs compilation command."
  (when-let* ((binding (niwa-session-draft session))
              (root (niwa-note-draft-session-root session))
              ((string-prefix-p root (file-name-as-directory directory))))
    (let (capture python saved)
      (unwind-protect
          (let* ((default-directory (file-name-as-directory directory))
                 (ready
                  (condition-case err
                      (when-let* ((config (niwa-note-draft--input-config binding root))
                                  ((setq python (executable-find "python3"))))
                        (setq capture (make-temp-file (file-name-concat root ".git/niwa-run-") t))
                        (let ((coding-system-for-write 'utf-8-unix))
                          (write-region config nil (file-name-concat capture "inputs") nil 'silent))
                        t)
                    (error (message "niwa: Could not prepare draft command capture: %s"
                                    (error-message-string err))
                           nil)))
                 (run (list :command command :kind kind :directory directory
                            :id (make-temp-name "run-") :python python :capture (and ready capture))))
            ;; Even without capture, the latest command must replace old evidence before launch.
            (niwa-note-draft--save-run binding run)
            (setq saved (and ready t))
            run)
        (when (and capture (not saved)) (ignore-errors (delete-directory capture t)))))))

(defun niwa-note-draft-run-command (run command)
  "Wrap resolved COMMAND to fingerprint RUN's inputs before launch."
  (if-let* ((capture (plist-get run :capture)))
      ;; Python changes signal dispositions and can change locale variables.
      (append (list "/bin/sh" "-p" "-c" "\"$1\" -I -c \"$2\" \"$3\"; shift 3; exec \"$@\""
                    "niwa-draft" (plist-get run :python) niwa-note-draft--fingerprint-script capture)
              command)
    command))

(defun niwa-note-draft-run-shell (run shell)
  "Create a compilation launcher for RUN that delegates to SHELL."
  (when-let* ((capture (plist-get run :capture))
              (program (executable-find shell)))
    (let ((launcher (file-name-concat capture "shell"))
          (command (niwa-note-draft-run-command run (list program))))
      (condition-case err
          (progn
            (niwa--write-file-atomically
             launcher (concat "#!/bin/sh\nexec "
                              (mapconcat (lambda (arg) (shell-quote-argument arg t)) command " ")
                              " \"$@\"\n")
             'utf-8-unix #o700)
            launcher)
        (file-error (message "niwa: Could not prepare compilation capture: %s" (error-message-string err))
                    nil)))))

(defun niwa-note-draft--run-fingerprint (capture)
  "Read only the fixed-size evidence produced in CAPTURE before exec."
  (when-let* ((capture)
              (file (file-name-concat capture "fingerprint"))
              (attrs (file-attributes file))
              ((and (not (file-attribute-type attrs)) (= 65 (file-attribute-size attrs))
                    (file-regular-p file))))
    (with-temp-buffer
      (insert-file-contents-literally file nil 0 65)
      (when (looking-at "\\`[[:xdigit:]]\\{64\\}\n\\'")
        (buffer-substring-no-properties (point-min) (1- (point-max)))))))

(defun niwa-note-draft-finish-run (session run success)
  "Record RUN's SUCCESS without reading SESSION's draft inputs again."
  (when run
    (condition-case err
        (let ((binding (niwa-session-draft session))
              (capture (plist-get run :capture)))
          (unwind-protect
              (when (equal run (niwa-note-draft-last-run binding))
                (let ((fingerprint (niwa-note-draft--run-fingerprint capture)))
                  (niwa-note-draft--save-run
                   binding (append run (list :fingerprint fingerprint
                                             :result (if success 'passed 'failed))))))
            (when (and capture (file-directory-p capture)) (delete-directory capture t))))
      (error (message "niwa: Could not finish draft command evidence: %s"
                      (error-message-string err))))))

(defun niwa-note-draft-freeze (binding origin names)
  "Freeze saved ORIGIN and BINDING's draft bytes for explicitly proposed NAMES.
Return origin-path `(:before SNAPSHOT :after SNAPSHOT)' pairs.  Only changes
to checkpointed existing files are supported; no ignored inputs or build
outputs are inferred from Git status.  This says nothing about test coverage."
  (let* ((draft (niwa-note-draft-directory binding origin))
         (origin (plist-get binding :origin))
         (baseline (plist-get binding :baseline))
         (paths (mapcar (lambda (name) (niwa-note-draft--file draft name)) names))
         (stats (mapcar #'niwa-note-draft--stat paths))
         changes)
    (cl-mapc
     (lambda (name path)
       (let* ((mode (cdr (assoc name (plist-get binding :modes))))
              (origin-path (file-name-concat origin name)))
         (unless mode (user-error "Note draft proposal needs a checkpointed file"))
         (let* ((before (list :path origin-path :exists t :mode mode
                              :bytes (niwa-note-draft--git
                                      draft "cat-file" "blob" (concat baseline ":" name))))
                (after (niwa-change-snapshot path)))
           (unless (plist-get after :exists) (user-error "Note draft proposal file disappeared"))
           (setq after (plist-put after :path origin-path))
           (unless (niwa-change-same-p before after)
             (push (list :before before :after after) changes)))))
     names paths)
    (unless (equal stats (mapcar #'niwa-note-draft--stat paths))
      (user-error "Note draft proposal changed while freezing"))
    (nreverse changes)))

(provide 'niwa-note-draft)
;;; niwa-note-draft.el ends here
