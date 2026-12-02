;;; niwa-propose-review.el --- Owner disclosure of pinned proposals -*- lexical-binding: t -*-

;;; Commentary:
;; Show what will be published without consulting checkout Git config or
;; attribute filters.  An incomplete disclosure cannot authorize a write.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'niwa-forge)
(require 'niwa-propose-publisher)
(require 'seq)
(require 'subr-x)

(defconst niwa-propose-review--limit (* 32 1024)
  "Maximum JSON-encoded body bytes, leaving room for the remote envelope.")

(defvar niwa-propose-review--warnings nil
  "Reasons to flag or block the current review, dynamically scoped.")

(defun niwa-propose-review--stop (message)
  "Return a blocked review with MESSAGE instead of partial disclosure."
  (throw 'niwa-propose-review-blocked (list :body message :blocked message)))

(cl-defun niwa-propose-review--git
    (directory args &key input checkout (limit niwa-propose-review--limit)
               (disclosure "complete proposal disclosure"))
  "Read Git ARGS in DIRECTORY, optionally with INPUT and work tree CHECKOUT.
Stop if DISCLOSURE exceeds LIMIT, or if Git fails or takes too long."
  (let ((default-directory (file-name-as-directory directory))
        (deadline (+ (float-time) 5))
        (size 0))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (let ((child (make-process
                    :name "niwa-proposal-review" :buffer (current-buffer)
                    :noquery t :connection-type 'pipe :coding 'binary :sentinel #'ignore
                    :filter (lambda (process chunk)
                              (cl-incf size (length chunk))
                              (when (<= size limit)
                                (with-current-buffer (process-buffer process) (insert chunk))))
                    :command (append (list "git" "--no-pager" "--no-lazy-fetch"
                                           "-c" (concat "core.attributesFile=" null-device)
                                           "-c" (concat "core.excludesFile=" null-device)
                                           "-c" "core.quotePath=false"
                                           (concat "--git-dir=" directory))
                                     (when checkout (list (concat "--work-tree=" checkout)))
                                     args))))
        (unwind-protect
            (progn
              (when input
                (process-send-string child input)
                (process-send-eof child))
              (while (and (process-live-p child) (<= size limit) (< (float-time) deadline))
                (accept-process-output child 0.05 nil t))
              (while (and (not (process-live-p child)) (<= size limit)
                          (accept-process-output child 0.01 nil t)))
              (when (> size limit)
                (niwa-propose-review--stop
                 (format "The %s exceeds the review limit; split the proposal and try again."
                         disclosure)))
              (unless (and (eq (process-status child) 'exit) (zerop (process-exit-status child)))
                (niwa-propose-review--stop "Could not read the full proposal; rebuild it from the checkout."))
              (buffer-string))
          (when (process-live-p child) (delete-process child)))))))

(defun niwa-propose-review--visible (text &optional path)
  "Decode TEXT and expose invisible characters; also escape separators in PATH."
  (when (> (string-bytes text) niwa-propose-review--limit)
    (niwa-propose-review--stop "Proposal details exceed the review limit; split the proposal and try again."))
  (let ((decoded (decode-coding-string text 'utf-8-unix)))
    (mapconcat
     (lambda (c)
       (cond
        ((zerop c)
         (niwa-propose-review--stop "Proposal contains a binary change; remove it from this proposal."))
        ((or (eq (char-charset c) 'eight-bit) (>= c #x110000))
         (niwa-propose-review--stop "Proposal contains invalid UTF-8; remove or re-encode that change."))
        ((or (and path (memq c '(?\t ?\n)))
             (and (> c #x7e) (memq (get-char-code-property c 'general-category) '(Cf Cc Zl Zp Zs)))
             (and (< c #x20) (not (memq c '(?\t ?\n))))
             (memq c '(#x7f #x034f #x115f #x1160 #x3164 #xffa0 #xfeff))
             (<= #xfe00 c #xfe0f) (<= #xe0100 c #xe01ef))
         (cl-pushnew 'invisible niwa-propose-review--warnings)
         (format "[U+%04X]" c))
        (t (char-to-string c))))
     decoded "")))

(defvar niwa-propose-review--gitlab nil)
(defvar niwa-propose-review--ci-path nil)

(defun niwa-propose-review--diff (directory from to label)
  "Return stats and patch for FROM to TO in DIRECTORY, below LABEL."
  (let* ((args (list "diff" "--no-color" "--no-renames" "--no-ext-diff" "--no-textconv"
                     "--ignore-submodules=none" "--submodule=short" "--src-prefix=a/" "--dst-prefix=b/"))
         (stats (niwa-propose-review--git directory (append args (list "--numstat" "-z" from to "--"))
                                         :disclosure "proposal file statistics"))
         (patch (niwa-propose-review--git directory (append args (list "--patch" from to "--"))
                                         :disclosure "proposal diff")))
    (when (string-match-p "^\\(?:index [0-9a-f.]+ \\|\\(?:old\\|new\\|deleted file\\|new file\\) mode \\)160000$" patch)
      (cl-pushnew 'gitlink niwa-propose-review--warnings))
    (cons
     (concat label ":\n"
             (mapconcat
              (lambda (record)
                (unless (string-match "\\`\\([0-9]+\\|-\\)\t\\([0-9]+\\|-\\)\t" record)
                  (niwa-propose-review--stop "Could not read proposal file statistics; rebuild the proposal."))
                (let* ((add (match-string 1 record)) (del (match-string 2 record))
                       (raw (substring record (match-end 0)))
                       (path (niwa-propose-review--visible raw t)))
                  (when (equal add "-") (cl-pushnew 'binary niwa-propose-review--warnings))
                  (when (if niwa-propose-review--gitlab
                            (or (equal raw ".gitlab-ci.yml") (equal raw niwa-propose-review--ci-path))
                          (niwa-forge-ci-file-p niwa-forge-default-kind raw))
                    (cl-pushnew 'workflow niwa-propose-review--warnings))
                  (format "  +%s -%s  %s\n" add del path)))
              (split-string stats "\0" t) ""))
     (concat "\n" label ":\n" (niwa-propose-review--visible patch)))))

(defun niwa-propose-review--excluded (directory checkout tip &optional key)
  "List excluded CHECKOUT changes against TIP using DIRECTORY.
KEY selects the host launch record for a restricted checkout."
  (let ((scratch (file-name-concat directory "index"))
        head staged unstaged untracked)
    (if key
        (let ((source (niwa-propose-checkout-recorded-source key checkout)))
          (unless source (niwa-propose-review--stop "Private checkout no longer matches its launch record."))
          (niwa-propose-publisher--snapshot source directory "index")
          (setq head (string-trim (niwa-propose-review--git directory '("rev-parse" "--verify" "HEAD")))))
      (pcase-let* ((`(,owner-head ,_ ,gitdir) (niwa-propose-publisher--checkout checkout))
                   (index (file-name-concat gitdir "index")))
        (setq head owner-head)
        (when (or (file-symlink-p index) (and (file-exists-p index) (not (file-regular-p index))))
          (niwa-propose-review--stop "Could not read the checkout index; rebuild the proposal."))
        (when (file-exists-p index) (copy-file index scratch))))
    (unless (equal head tip)
      (niwa-propose-review--stop "Checkout HEAD changed; build a new proposal."))
    (when (file-exists-p scratch)
      ;; Rebuild to drop stat cache, assume-unchanged, skip-worktree and fsmonitor bits.
      (let ((entries (niwa-propose-review--git directory '("ls-files" "--stage" "-z") :limit (* 8 1024 1024))))
        (delete-file scratch)
        (niwa-propose-review--git directory '("update-index" "-z" "--index-info") :input entries)
        (when (string-match-p "\\(?:\\`\\|\0\\)160000 " entries)
          (cl-pushnew 'checkout-gitlink niwa-propose-review--warnings))))
    (setq staged (mapcar (lambda (path) (niwa-propose-review--visible path t))
                         (split-string
                          (niwa-propose-review--git directory
                           (list "diff-index" "--cached" "--name-only" "--no-renames"
                                 "--ignore-submodules=none" "-z" tip "--") :checkout checkout) "\0" t)))
    (dolist (entry (split-string (niwa-propose-review--git directory
                                 '("status" "--porcelain=v1" "-z" "--no-renames" "--untracked-files=all"
                                   "--ignore-submodules=all") :checkout checkout) "\0" t))
      (unless (and (> (length entry) 3) (eq (aref entry 2) ?\s))
        (niwa-propose-review--stop "Could not read the checkout status; rebuild the proposal."))
      (let ((path (niwa-propose-review--visible (substring entry 3) t)))
        (cond ((string-prefix-p "?? " entry) (push path untracked))
              ((not (eq (aref entry 1) ?\s)) (push path unstaged)))))
    (format "\nExcluded from publication:\nStaged: %s\nUnstaged: %s\nUntracked: %s\n"
            (if staged (string-join staged ", ") "none")
            (if unstaged (string-join (nreverse unstaged) ", ") "none")
            (if untracked (string-join (nreverse untracked) ", ") "none"))))

(defun niwa-propose-review--body (directory proposal checkout)
  "Build the bounded disclosure for PROPOSAL in DIRECTORY, with CHECKOUT."
  (let* ((meta (plist-get proposal :metadata))
         (base (plist-get proposal :base-tip))
         (comparison (plist-get proposal :comparison))
         (niwa-propose-review--gitlab (equal (cadr (plist-get meta :binding)) "gitlab"))
         (niwa-propose-review--ci-path (plist-get meta :ci-path))
         (start (plist-get proposal :start))
         (commit (plist-get proposal :commit))
         (previous (plist-get proposal :previous-commit))
         (previous-start (plist-get proposal :previous-start))
         (recorded-start (plist-get proposal :recorded-start))
         (pr (plist-get proposal :expected-change-request))
         (closed (plist-get proposal :predecessor))
         (destination
          (niwa-propose-review--visible
           (format "%s %s\nDestination: %s:%s -> %s:%s\n%s: %s\nBase tip: %s\nChange request comparison: %s\nStart: %s\nCommit: %s\n"
                   (if pr "Update" "Open") (or (plist-get pr :url) (if niwa-propose-review--gitlab "a merge request" "a change request"))
                   (plist-get meta :account) (plist-get proposal :branch)
                   (plist-get meta :repository) (plist-get meta :default-branch)
                   (cond ((plist-get meta :fork-needed) "Create fork")
                         ((plist-get meta :owner-p) "Upstream") (t "Fork"))
                   (plist-get meta :destination) base comparison start commit)))
         (range (concat base ".." start))
         (count (string-trim (niwa-propose-review--git directory (list "rev-list" "--count" range))))
         (log (niwa-propose-review--visible
               (niwa-propose-review--git directory (list "log" "--no-decorate" "--format=%H %an <%ae>: %s" range))))
         (identities (niwa-propose-review--visible
                      (niwa-propose-review--git directory
                       (list "show" "-s" "--format=Author: %an <%ae>%nCommitter: %cn <%ce>" commit))))
         (title (niwa-propose-review--visible (plist-get proposal :title)))
         (text (niwa-propose-review--visible (plist-get proposal :body)))
         (excluded (and checkout (niwa-propose-review--excluded
                                  directory checkout (plist-get proposal :checkout-tip)
                                  (and (plist-get proposal :restricted) (plist-get proposal :key)))))
         (diffs (delq nil (list (niwa-propose-review--diff directory comparison commit "Complete change request diff")
                                (unless (equal comparison start)
                                  (niwa-propose-review--diff directory start commit "Agent change only"))
                                (when previous
                                  (niwa-propose-review--diff directory previous commit "Update delta since last publish")))))
         (blocked (cond ((memq 'gitlink niwa-propose-review--warnings)
                         "Proposal changes a submodule; remove it from this proposal.")
                        ((memq 'binary niwa-propose-review--warnings)
                         "Proposal contains a binary change; remove it from this proposal.")))
         (body (concat
                destination
                (when previous (format "Last published commit: %s\n" previous))
                (when (and recorded-start (not (equal recorded-start start)))
                  (format "Recorded start moved: %s -> %s\n" recorded-start start))
                (when (and previous-start (not (equal previous-start start)))
                  (format "Last published start moved: %s -> %s\n" previous-start start))
                (when closed (format "Closed predecessor: %s%s\n" (plist-get closed :url)
                                     (if (plist-get closed :merged) " (merged)" " (not merged)")))
                identities (format "Title: %s\n\nChange request body:\n%s\n" title text)
                (format "\nInherited commits: %s\n%s" count log)
                (when (equal comparison start) "The complete change request diff is the agent change.\n")
                (when (memq 'workflow niwa-propose-review--warnings)
                  (if niwa-propose-review--gitlab "Warning: GitLab CI configuration changes.\n"
                    "Warning: Forge workflow files change.\n"))
                (when niwa-propose-review--gitlab
                  (concat (unless niwa-propose-review--ci-path "The project's configured CI path is unknown.\n")
                          (unless (plist-get meta :owner-p)
                            "A project member can run a fork pipeline in the parent project with its resources.\n")))
                (when (memq 'invisible niwa-propose-review--warnings)
                  "Warning: Invisible or bidirectional characters are marked [U+XXXX].\n")
                (when (memq 'checkout-gitlink niwa-propose-review--warnings)
                  "Excluded submodule worktrees are not inspected.\n")
                (when blocked (concat blocked "\n"))
                excluded "\n" (mapconcat #'car diffs "\n") (mapconcat #'cdr diffs ""))))
    (when (> (string-bytes (json-serialize body)) niwa-propose-review--limit)
      (niwa-propose-review--stop
       "The complete proposal details and diff do not fit; split the proposal and try again."))
    (list :body body :blocked blocked)))

(defun niwa-propose-review (proposal &optional checkout)
  "Return :body and optional :blocked explanation for pinned PROPOSAL.
When CHECKOUT is present, disclose its excluded changes by path only."
  (catch 'niwa-propose-review-blocked
    (condition-case nil
        (let ((directory (make-temp-file "niwa-proposal-review-" t))
              (niwa-propose-review--warnings nil)
              (process-environment
               (append (list "GIT_CONFIG_NOSYSTEM=1" (concat "GIT_CONFIG_GLOBAL=" null-device)
                             "GIT_ATTR_NOSYSTEM=1" "GIT_NO_REPLACE_OBJECTS=1" "GIT_OPTIONAL_LOCKS=0"
                             "GIT_DEFAULT_HASH=sha1" "LC_ALL=C")
                       (seq-remove (lambda (entry) (string-prefix-p "GIT_" entry)) process-environment))))
          (unwind-protect
              (progn
                (niwa-propose-review--git directory '("init" "--bare" "--template="))
                (let ((coding-system-for-write 'utf-8-unix))
                  (write-region (concat (file-name-concat (plist-get proposal :git-dir) "objects") "\n") nil
                                (file-name-concat directory "objects/info/alternates") nil 'silent)
                  (write-region (concat (plist-get proposal :checkout-tip) "\n") nil
                                (file-name-concat directory "HEAD") nil 'silent))
                (setenv "GIT_ATTR_SOURCE"
                        (string-trim (niwa-propose-review--git directory '("hash-object" "-t" "tree" "-w" "--stdin") :input "")))
                (niwa-propose-review--body directory proposal checkout))
            (delete-directory directory t)))
      (error (niwa-propose-review--stop "Could not read the full proposal safely; rebuild it from the checkout.")))))

(provide 'niwa-propose-review)
;;; niwa-propose-review.el ends here
