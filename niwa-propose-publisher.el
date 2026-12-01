;;; niwa-propose-publisher.el --- Host-owned proposal publication -*- lexical-binding: t -*-

;;; Commentary:
;; Build one pinned commit, then journal and reconcile writes to its fork PR.
;; Callers own the review card, mandate, and unapproved pending proposal.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'niwa-dispatcher)
(require 'niwa-pin)
(require 'niwa-propose-checks)
(require 'niwa-session-control-fs)
(require 'niwa-utilities)
(require 'seq)
(require 'subr-x)
(require 'url-util)

;; `url-http'
(defvar url-http-end-of-headers)
(defvar url-http-response-status)

;; `niwa-propose-checkout'
(autoload 'niwa-propose-checkout-recorded-source "niwa-propose-checkout")
(autoload 'niwa-propose-checkout-retire-owner "niwa-propose-checkout")
;; `niwa-session-artifacts'
(autoload 'niwa-session-artifacts-sessions-dir "niwa-session-artifacts")

(defvar niwa-propose-publisher--active (make-hash-table :test #'equal))
(defvar niwa-propose-publisher--dispatched nil
  "Non-nil once the current write called its transport.")

(defun niwa-propose-publisher-directory ()
  "Return the proposal store, under the restricted-read state denial."
  (file-name-concat (or (getenv "XDG_STATE_HOME") (expand-file-name "~/.local/state"))
                    "niwa" "proposals"))

(defun niwa-propose-publisher--directory (key)
  "Return the private store directory for KEY."
  (file-name-concat (niwa-propose-publisher-directory)
                    (secure-hash 'sha256 (prin1-to-string key))))

(defun niwa-propose-publisher--stop (reason message)
  "Return a stopped result with REASON and MESSAGE."
  (throw 'niwa-propose-stopped (list :status 'stopped :reason reason :message message)))

(defun niwa-propose-publisher--oid (value)
  "Return VALUE if it is a GitHub object ID, otherwise stop."
  (if (and (stringp value) (string-match-p "\\`[0-9a-f]\\{40\\}\\'" value)) value
    (niwa-propose-publisher--stop 'git-object "Could not verify the Git object ID.")))

(defun niwa-propose-publisher--git-url (repository)
  "Return the explicit HTTPS Git URL for verified REPOSITORY."
  (format "https://github.com/%s.git" repository))

(defun niwa-propose-publisher--git (directory args &optional repository token identity)
  "Run Git in DIRECTORY with ARGS and return (STATUS . OUTPUT).
If given REPOSITORY and TOKEN, scope authentication to that Git URL.
IDENTITY contains the commit author and committer environment, if needed."
  (let ((default-directory (file-name-as-directory directory))
        (process-environment
         (append identity (list "GIT_CONFIG_NOSYSTEM=1" (concat "GIT_CONFIG_GLOBAL=" null-device)
                                "GIT_TERMINAL_PROMPT=0" "GIT_NO_REPLACE_OBJECTS=1" "LC_ALL=C")
                 (seq-remove (lambda (entry) (string-prefix-p "GIT_" entry)) process-environment))))
    (with-temp-buffer
      (let ((child (let ((process-environment
                         (if token (niwa-propose-git-environment repository token)
                           process-environment)))
                     (make-process
                      :name "niwa-proposal-git" :buffer (current-buffer) :noquery t
                      :connection-type 'pipe :sentinel #'ignore :coding 'utf-8-unix
                      :command (append (list "git" (concat "--git-dir=" directory)
                                             "-c" (concat "core.hooksPath=" null-device)
                                             "-c" "gc.auto=0" "-c" "protocol.ext.allow=never"
                                             "-c" "transfer.fsckObjects=true") args))))
            (deadline (+ (float-time) 90)))
        (unwind-protect
            (progn
              (while (and (process-live-p child) (< (float-time) deadline))
                (accept-process-output child 0.1))
              (when (process-live-p child)
                (niwa-propose-publisher--stop 'git-timeout "Git did not reply before its deadline."))
              (while (accept-process-output child 0.01 nil t))
              (cons (if (eq (process-status child) 'exit) (process-exit-status child) -1)
                    (string-trim (buffer-string))))
          (when (process-live-p child) (delete-process child)))))))

(defun niwa-propose-publisher--git-ok (directory &rest args)
  "Run Git ARGS in DIRECTORY, returning output only on success."
  (pcase (niwa-propose-publisher--git directory args)
    (`(0 . ,output) output)
    (_ (niwa-propose-publisher--stop 'git "Could not read or prepare the proposal's Git objects."))))

(defun niwa-propose-publisher--api (method path token &optional payload)
  "Call GitHub METHOD on PATH with TOKEN and optional JSON PAYLOAD.
Return (STATUS . JSON), or stop on a transport or decoding error."
  (let ((default-directory (expand-file-name "~/"))
        (url-request-method method)
        (url-request-data (and payload (encode-coding-string (json-serialize payload) 'utf-8)))
        (url-request-extra-headers
         `(("Accept" . "application/vnd.github+json") ("Content-Type" . "application/json")
           ("Authorization" . ,(concat "Bearer " token)) ("Cache-Control" . "no-cache")
           ("X-GitHub-Api-Version" . "2026-03-10")))
        (url-max-redirections 0) (url-debug nil) (url-automatic-caching nil)
        (gnutls-verify-error t) (network-security-level 'high))
    (or (condition-case nil
            (when-let* ((buffer (url-retrieve-synchronously
                                 (concat "https://api.github.com" path) t t 10)))
              (unwind-protect
                  (with-current-buffer buffer
                    (let ((status url-http-response-status))
                      (goto-char url-http-end-of-headers)
                      (cons status (when (memq status '(200 201)) (json-parse-buffer)))))
                (kill-buffer buffer)))
          (error nil))
        (niwa-propose-publisher--stop 'forge-unavailable "Could not verify the GitHub response."))))

(defun niwa-propose-publisher--get (repository path token)
  "Read PATH under GitHub REPOSITORY using TOKEN, or stop."
  (pcase (niwa-propose-publisher--api "GET" (concat "/repos/" repository path) token)
    (`(200 . ,data) data)
    (_ (niwa-propose-publisher--stop 'forge-unavailable "Could not read current state from GitHub."))))

(defun niwa-propose-publisher--checked (repository function &optional allow-owner)
  "Call FUNCTION with checked REPOSITORY metadata and credential.
ALLOW-OWNER permits publication with the owner account if no bot is set."
  (let ((result (niwa-propose-with-checked-account repository
                  (lambda (metadata token) (cons t (funcall function metadata token))) allow-owner)))
    (if (eq (car result) t) (cdr result)
      (throw 'niwa-propose-stopped (plist-put result :status 'stopped)))))

(defun niwa-propose-publisher--source-pr (key input)
  "Return the source PR number from KEY or trusted INPUT."
  (if (eq (car key) 'assignment)
      (when (string-match "/pull/\\([0-9]+\\)\\'" (nth 3 key))
        (string-to-number (match-string 1 (nth 3 key))))
    (plist-get input :source-change-request)))

(defun niwa-propose-publisher--checked-proposal (proposal function)
  "Check the destination of PROPOSAL and call FUNCTION with metadata and token."
  (niwa-propose-publisher--checked (plist-get (plist-get proposal :metadata) :repository)
                                  function (plist-get proposal :allow-owner)))

(defun niwa-propose-publisher--branch (key repository)
  "Derive the branch stem for KEY in REPOSITORY without using source text."
  (pcase-let* ((`(,kind ,root ,id . ,rest) key)
               (thread (car rest)))
    (unless (and (stringp root) (file-name-absolute-p root) (not (file-remote-p root))
                 (stringp id) (string-match-p "\\`[A-Za-z0-9][A-Za-z0-9_-]*\\'" id)
                 (pcase kind
                   ('session (null rest))
                   ('assignment (and (null (cdr rest)) (stringp thread)
                                     (let ((case-fold-search t))
                                       (string-match
                                        (concat "\\`github:" (regexp-quote repository)
                                                "/\\(pull\\|issues\\)/\\([1-9][0-9]*\\)\\'") thread))))))
      (niwa-propose-publisher--stop 'key "Invalid proposal work key."))
    (if (eq kind 'session) (concat "niwa/s/" id)
      (concat "niwa/a/" id "/" (if (equal (match-string 1 thread) "issues") "issue" "pull")
              "-" (match-string 2 thread)))))

(defun niwa-propose-publisher--repo (key)
  "Open or initialize KEY's bare Git repository outside its workspace."
  (let ((directory (niwa-propose-publisher--directory key)))
    (unless (and (file-name-absolute-p directory) (not (file-remote-p directory))
                 (not (file-in-directory-p (file-truename directory)
                                            (file-truename (nth 1 key)))))
      (niwa-propose-publisher--stop 'store "The proposal store must be local and outside the workspace."))
    (with-file-modes #o700 (make-directory directory t))
    (unless (file-exists-p (file-name-concat directory "objects"))
      (niwa-propose-publisher--git-ok directory "init" "--bare" "--template="))
    directory))

(defun niwa-propose-publisher--ref-path (branch)
  "Encode BRANCH for the GitHub git-ref API."
  (concat "/git/ref/heads/" (mapconcat #'url-hexify-string (split-string branch "/") "/")))

(defun niwa-propose-publisher--ref (repository branch token &optional missing-ok)
  "Read REPOSITORY's BRANCH with TOKEN, allowing a 404 only if MISSING-OK."
  (pcase (niwa-propose-publisher--api
          "GET" (concat "/repos/" repository (niwa-propose-publisher--ref-path branch)) token)
    (`(200 . ,data)
     (unless (equal (gethash "ref" data) (concat "refs/heads/" branch))
       (niwa-propose-publisher--stop 'forge-ref "GitHub returned a different branch."))
     (niwa-propose-publisher--oid (gethash "sha" (gethash "object" data))))
    (`(404 . ,_) (unless missing-ok
                  (niwa-propose-publisher--stop 'forge-ref "The upstream default branch is missing.")))
    (_ (niwa-propose-publisher--stop 'forge-ref "Could not verify the GitHub branch."))))

(defun niwa-propose-publisher--read-ref (metadata branch token &optional fork)
  "Read BRANCH in METADATA's upstream or FORK, using TOKEN on the legacy route."
  (if token
      (niwa-propose-publisher--ref (plist-get metadata (if fork :destination :repository)) branch token fork)
    (let* ((data (niwa-propose-broker-read (plist-get metadata :repository) "ref"
                                           :side (if fork "fork" "upstream") :branch branch))
           (sha (and data (gethash "sha" data))))
      (if (and fork (eq sha :null)) nil
        (niwa-propose-publisher--oid sha)))))

(defun niwa-propose-publisher--source-reference (metadata source thread)
  "Format the GitHub reference to SOURCE or THREAD based on METADATA."
  (let ((repository (plist-get metadata :repository)))
    (cond (source (format "- Source thread: https://github.com/%s/pull/%d\n" repository source))
          ((and thread (string-match "/issues?/\\([0-9]+\\)\\'" thread))
           (format "- Source thread: https://github.com/%s/issues/%s\n" repository (match-string 1 thread)))
          (t ""))))

(defun niwa-propose-publisher--anchors (metadata source token)
  "Read current (DEFAULT-TIP . SOURCE-ANCHOR) using METADATA and TOKEN.
SOURCE is the PR number, or nil when there is no source PR."
  (let* ((repository (plist-get metadata :repository))
         (branch (plist-get metadata :default-branch))
         (anchor
          (when source
            (let* ((pr (if token
                           (niwa-propose-publisher--get repository (format "/pulls/%d" source) token)
                         (niwa-propose-broker-read repository "pull_request" :number source)))
                   (base (and (hash-table-p pr) (gethash "base" pr)))
                   (repo (and (hash-table-p base) (gethash "repo" base))))
              (unless (and (hash-table-p repo) (equal (gethash "number" pr) source)
                           (niwa-propose--same-name-p (gethash "full_name" repo) repository))
                (niwa-propose-publisher--stop 'source-pr "GitHub did not verify the source PR's identity."))
              (pcase (list (gethash "state" pr) (gethash "merged" pr))
                (`("open" :false)
                 (let ((head (gethash "head" pr)) (target (gethash "ref" base)))
                   (unless (and (hash-table-p head) (stringp target))
                     (niwa-propose-publisher--stop 'source-pr "The source PR's anchors are incomplete."))
                   (list :state 'open :target target
                         :head (niwa-propose-publisher--oid (gethash "sha" head)))))
                (`("closed" :false)
                 (niwa-propose-publisher--stop 'source-closed "The source PR closed without merging."))
                (`("closed" t)
                 (unless (equal (gethash "ref" base) branch)
                   (niwa-propose-publisher--stop 'source-pr "The source PR did not merge into the current target branch."))
                 (list :state 'merged :merge (niwa-propose-publisher--oid (gethash "merge_commit_sha" pr))))
                (_ (niwa-propose-publisher--stop 'source-pr "The source PR's merge state is unknown.")))))))
    (cons (niwa-propose-publisher--read-ref metadata branch token) anchor)))

(defun niwa-propose-source-closure (input)
  "Verify the source PR's closure from held INPUT without reading its checkout."
  (catch 'niwa-propose-stopped
    (niwa-propose-publisher--checked
     (plist-get input :repository)
     (lambda (metadata token)
       (let ((anchor (cdr (niwa-propose-publisher--anchors
                           metadata (niwa-propose-publisher--source-pr (plist-get input :key) input) token))))
         (unless (eq (plist-get anchor :state) 'merged)
           (niwa-propose-publisher--stop 'source-pr "The source PR closure is not yet confirmed."))
         (list :status 'ready))))))

(defun niwa-propose-publisher--fetch (directory metadata oid token)
  "Fetch upstream OID under METADATA with TOKEN into DIRECTORY."
  (let ((repository (plist-get metadata :repository)))
    (unless (eq 0 (car (niwa-propose-publisher--git
                        directory (list "fetch" "--no-tags" "--no-write-fetch-head"
                                        (niwa-propose-publisher--git-url repository) oid)
                        repository token (unless token (list (concat "HOME=" directory))))))
      (niwa-propose-publisher--stop 'source-fetch "Could not fetch the verified upstream commit."))))

(defun niwa-propose-publisher--fetch-recorded-start (directory root source)
  "Fetch SOURCE's pinned start from trusted ROOT into DIRECTORY."
  (let ((ref (plist-get source :start-ref))
        (target "refs/niwa/imported-start"))
    (niwa-propose-publisher--git-ok directory "fetch" "--no-tags" "--no-write-fetch-head"
                                    root (concat "+" ref ":" target))
    (unless (equal (plist-get source :start)
                   (niwa-propose-publisher--git-ok directory "rev-parse" "--verify" target))
      (niwa-propose-publisher--stop 'start "The host-pinned checkout start changed."))))

(defun niwa-propose-publisher--read-small (path)
  "Read the small Git metadata file at PATH without invoking Git."
  (unless (and (not (file-remote-p path)) (not (file-symlink-p path)) (file-regular-p path))
    (signal 'file-error '("Not a local regular Git metadata file")))
  (with-temp-buffer
    (insert-file-contents-literally path nil 0 4096)
    (string-trim-right (buffer-string) "[\r\n]+")))

(defun niwa-propose-publisher--checkout (checkout)
  "Return CHECKOUT's HEAD, object directory and Git directory without Git."
  (unless (and (file-name-absolute-p checkout) (not (file-remote-p checkout)))
    (signal 'file-error '("Not a local checkout")))
  (let* ((marker (file-name-concat checkout ".git"))
         (gitdir (if (file-directory-p marker) marker
                   (let ((pointer (niwa-propose-publisher--read-small marker)))
                     (unless (string-prefix-p "gitdir: " pointer) (signal 'file-error '("Invalid Git directory")))
                     (expand-file-name (substring pointer 8) checkout))))
         (commondir (file-name-concat gitdir "commondir"))
         (common (if (and (not (file-remote-p commondir)) (file-exists-p commondir))
                     (expand-file-name (niwa-propose-publisher--read-small commondir) gitdir)
                   gitdir))
         (head (niwa-propose-publisher--read-small (file-name-concat gitdir "HEAD"))))
    (when (string-prefix-p "ref: " head)
      (let* ((ref (substring head 5)) (path (file-name-concat common ref)))
        (unless (and (not (file-remote-p path)) (string-prefix-p "refs/heads/" ref)
                     (not (string-match-p "\\.\\.\\|[[:cntrl:]\\\\]" ref)))
          (signal 'file-error '("Invalid Git HEAD")))
        (setq head (if (file-exists-p path) (niwa-propose-publisher--read-small path)
                     (with-temp-buffer
                       (let ((packed (file-name-concat common "packed-refs")))
                         (unless (and (not (file-symlink-p packed)) (file-regular-p packed))
                           (signal 'file-error '("Invalid packed refs")))
                         (insert-file-contents-literally packed))
                       (goto-char (point-min))
                       (when (re-search-forward (concat "^\\([0-9a-f]+\\) " (regexp-quote ref) "$") nil t)
                         (match-string 1)))))))
    (list (niwa-propose-publisher--oid head) (file-name-concat common "objects") gitdir)))

(defun niwa-propose-publisher--snapshot (source destination mode)
  "Copy private SOURCE Git data of MODE into the trusted DESTINATION."
  (pcase-let ((`(,git-id ,objects-id) (plist-get source :git-identity)))
    (unless (and git-id objects-id
                 (equal 0 (call-process
                           "timeout" nil nil nil "30s" "python3" "-I" niwa-pin--script
                           "--proposal-snapshot" (plist-get source :checkout) destination
                           (format "%d:%d" (car git-id) (cadr git-id))
                           (format "%d:%d" (car objects-id) (cadr objects-id)) mode)))
      (signal 'file-error '("Private checkout Git data moved or could not be read safely")))))

(defun niwa-propose-checkout-tip (checkout &optional key)
  "Read CHECKOUT's HEAD without its config, or return nil.
KEY is required for a restricted checkout and selects its launch record."
  (condition-case nil
      (if key
          (when-let* ((source (niwa-propose-checkout-recorded-source key checkout)))
            (let ((scratch (make-temp-file "niwa-propose-tip-" t)))
              (unwind-protect
                  (let ((result
                         (catch 'niwa-propose-stopped
                           (niwa-propose-publisher--git-ok scratch "init" "--bare" "--template=")
                           (niwa-propose-publisher--snapshot source scratch "head")
                           (niwa-propose-publisher--git-ok scratch "rev-parse" "--verify" "HEAD"))))
                    (and (stringp result) result))
                (delete-directory scratch t))))
        (let ((result (catch 'niwa-propose-stopped (niwa-propose-publisher--checkout checkout))))
          (and (stringp (car result)) (car result))))
    (error nil)))

(defun niwa-propose-publisher--import (directory checkout &optional source)
  "Import CHECKOUT's exact tip into DIRECTORY without running its Git config.
With private SOURCE, snapshot its launch-bound Git objects and HEAD."
  (let ((quarantine (make-temp-file (file-name-concat directory "import-") t))
        head)
    (unwind-protect
        (progn
          (niwa-propose-publisher--git-ok quarantine "init" "--bare" "--template=")
          (if source
              (niwa-propose-publisher--snapshot source quarantine "objects")
            (pcase-let ((`(,tip ,objects ,_) (niwa-propose-publisher--checkout checkout)))
              (setq head tip)
              (when (or (file-remote-p objects) (file-symlink-p objects))
                (signal 'file-error '("Invalid checkout object directory")))
              (dolist (name (directory-files objects nil "\\`\\(?:[0-9a-f][0-9a-f]\\|pack\\)\\'"))
                (let ((from (file-name-concat objects name))
                      (target (file-name-concat quarantine "objects" name)))
                  (when (and (not (file-symlink-p from)) (file-directory-p from))
                    (make-directory target t)
                    (dolist (file (directory-files from t (if (equal name "pack")
                                                            "\\`pack-[0-9a-f]+\\.\\(?:pack\\|idx\\)\\'"
                                                          "\\`[0-9a-f]\\{38\\}\\'")))
                      (when (and (not (file-symlink-p file)) (file-regular-p file))
                        (make-symbolic-link file (file-name-concat target (file-name-nondirectory file))))))))))
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region (concat (file-name-concat directory "objects") "\n") nil
                          (file-name-concat quarantine "objects/info/alternates") nil 'silent))
          (unless head
            (setq head (niwa-propose-publisher--oid
                        (niwa-propose-publisher--git-ok quarantine "rev-parse" "--verify" "HEAD"))))
          (niwa-propose-publisher--git-ok directory "fetch" "--no-tags" "--no-write-fetch-head" quarantine head)
          head)
      (delete-directory quarantine t))))

(defun niwa-propose-publisher--identity (metadata)
  "Return the Git commit identity environment derived from verified METADATA."
  (list (concat "GIT_AUTHOR_NAME=" (plist-get metadata :author-name))
        (concat "GIT_AUTHOR_EMAIL=" (plist-get metadata :author-email))
        (concat "GIT_COMMITTER_NAME=" (plist-get metadata :committer-name))
        (concat "GIT_COMMITTER_EMAIL=" (plist-get metadata :committer-email))))

(defun niwa-propose-publisher--commit (directory tree parent title metadata)
  "Make a commit in DIRECTORY with TREE, PARENT, TITLE and verified METADATA."
  (pcase (niwa-propose-publisher--git directory (list "commit-tree" tree "-p" parent "-m" title)
                                    nil nil (niwa-propose-publisher--identity metadata))
    (`(0 . ,oid) (niwa-propose-publisher--oid oid))
    (_ (niwa-propose-publisher--stop 'git "Could not build the host proposal commit."))))

(defun niwa-propose-publisher--tree (directory commit)
  "Return COMMIT's tree in DIRECTORY."
  (niwa-propose-publisher--oid (niwa-propose-publisher--git-ok
                              directory "rev-parse" "--verify" (concat commit "^{tree}"))))

(defun niwa-propose-publisher--merge-base (directory base commit)
  "Return the unique merge base of BASE and COMMIT in DIRECTORY."
  (pcase (niwa-propose-publisher--git directory (list "merge-base" "--all" base commit))
    (`(0 . ,oid) (niwa-propose-publisher--oid oid))
    (_ (niwa-propose-publisher--stop 'merge-base "No common commit with the upstream default branch."))))

(defun niwa-propose-publisher--pr (metadata branch token)
  "Return the agent's open or closed PR for BRANCH using METADATA and TOKEN."
  (let* ((repository (plist-get metadata :repository))
         (fork (plist-get metadata :destination))
         (agent (plist-get metadata :account))
         (items (if token
                    (niwa-propose-publisher--get
                     repository (concat "/pulls?state=all&per_page=100&head="
                                        (url-hexify-string (concat agent ":" branch))) token)
                  (when-let* ((data (niwa-propose-broker-read repository "branch_pull_request" :branch branch)))
                    (let ((pr (gethash "pull_request" data)))
                      (if (eq pr :null) [] (vector pr)))))))
    (unless (and (vectorp items) (<= (length items) 1))
      (niwa-propose-publisher--stop 'forge-pr "GitHub did not identify a unique PR for this fork branch."))
    (when (> (length items) 0)
      (let* ((pr (aref items 0))
             (head (gethash "head" pr)) (base (gethash "base" pr))
             (number (gethash "number" pr)) (state (gethash "state" pr))
             (title (gethash "title" pr)) (body (gethash "body" pr))
             (closed (gethash "closed_at" pr))
             (merged (gethash "merged_at" pr)))
        (unless (and (integerp number) (> number 0) (member state '("open" "closed"))
                     (stringp title) (stringp body)
                     (eql (gethash "id" (gethash "user" pr)) (plist-get metadata :account-id))
                     (equal (gethash "ref" head) branch)
                     (niwa-propose--same-name-p (gethash "full_name" (gethash "repo" head)) fork)
                     (niwa-propose--same-name-p (gethash "full_name" (gethash "repo" base)) repository)
                     (or (equal state "open") (and (stringp closed) (or (eq merged :null) (stringp merged))))
                     (stringp (gethash "ref" base)))
          (niwa-propose-publisher--stop 'forge-pr "GitHub returned an unexpected PR for the fork branch."))
        (list :number number :state state :head (niwa-propose-publisher--oid (gethash "sha" head))
              :base (gethash "ref" base) :title title :body body :closed-at closed
              :merged (stringp merged)
              :url (format "https://github.com/%s/pull/%d" repository number))))))

(defun niwa-propose-publisher--assignment-state (record key)
  "Return KEY's publication journal from dispatcher RECORD."
  (plist-get (cdr (assoc (cons (nth 1 key) (nth 2 key)) (plist-get record :assignments)))
             :publication))

(defun niwa-propose-publisher--owner-bytes (key)
  "Read KEY's host journal bytes, returning nil only for explicit absence."
  (condition-case nil
      (niwa-session-control-fs-read-file (file-name-concat (niwa-propose-publisher--directory key) "publication.eld"))
    (niwa-session-control-fs-absent nil)))

(defun niwa-propose-publisher--decode (bytes)
  "Decode the host publication journal BYTES."
  (when bytes
    (pcase-let ((`(,journal . ,end) (read-from-string bytes)))
      (unless (and (= end (length bytes)) (eq (plist-get journal :version) 1))
        (error "Invalid proposal journal"))
      journal)))

(defun niwa-propose-publisher--journal (key)
  "Read KEY's publication journal from its owning store."
  (if (eq (car key) 'assignment)
      (niwa-propose-publisher--assignment-state (niwa-dispatcher-read-record (nth 3 key)) key)
    (niwa-propose-publisher--decode (niwa-propose-publisher--owner-bytes key))))

(defun niwa-propose-publication-unresolved-p (key)
  "Return non-nil if KEY has an active or unresolved publication."
  (or (gethash key niwa-propose-publisher--active)
      (plist-get (niwa-propose-publisher--journal key) :pending)))

(defun niwa-propose-publisher--save (key previous journal &optional version)
  "Replace KEY's PREVIOUS journal with JOURNAL using the owning store's CAS.
Check the held assignment proposal's VERSION when starting its intent."
  (if (eq (car key) 'assignment)
      (niwa-dispatcher-update-record
       (nth 3 key)
       (lambda (record)
         (unless (and record (not (plist-get record :ended-at))
                      (equal previous (niwa-propose-publisher--assignment-state record key)))
           (niwa-propose-publisher--stop 'journal-changed "Another publisher changed the work record."))
         (let* ((id (cons (nth 1 key) (nth 2 key)))
                (sections (plist-get record :assignments))
                (section (cdr (assoc id sections)))
                (held (plist-get section :proposal)))
           (when (and version
                      (not (and (equal version (plist-get held :version))
                                (equal (plist-get (plist-get held :review) :digest)
                                       (plist-get (plist-get (plist-get journal :pending) :proposal) :digest))
                                (or (not (eq (plist-get record :state) 'closed))
                                    (and (plist-get held :closure)
                                         (equal (plist-get held :closure) (plist-get record :state-at)))))))
             (niwa-propose-publisher--stop 'authority "This proposal was replaced, closed, or discarded."))
           (setf (alist-get id (plist-get record :assignments) nil nil #'equal)
                 (plist-put section :publication journal))
           record)))
    (let* ((directory (niwa-propose-publisher--directory key))
           (path (file-name-concat directory "publication.eld"))
           (bytes (niwa-propose-publisher--owner-bytes key))
           (print-length nil) (print-level nil) (print-circle nil))
      (unless (equal previous (niwa-propose-publisher--decode bytes))
        (niwa-propose-publisher--stop 'journal-changed "Another publisher changed this session's proposal."))
      (let ((results (niwa-session-control-fs-run-program
                      (append (when bytes (list (list :op 'verify :path path :content bytes)))
                              (list (list :op (if bytes 'write 'create) :path path :content (prin1-to-string journal))
                                    (list :op 'sync-file-and-directories :path path))) directory)))
        (unless (cl-every (lambda (result) (eq (plist-get result :status) 'ok)) results)
          (error "Could not commit the proposal journal")))))
  journal)

(defun niwa-propose-publisher--digest (proposal)
  "Return the approval digest of PROPOSAL's immutable inputs."
  (let ((print-length nil) (print-level nil))
    (secure-hash 'sha256 (prin1-to-string (plist-put (copy-sequence proposal) :digest nil)))))

(defun niwa-propose-publisher--same-metadata-p (left right)
  "Compare LEFT and RIGHT, ignoring whether their verified fork needs creation."
  (equal (plist-put (copy-sequence left) :fork-needed nil)
         (plist-put (copy-sequence right) :fork-needed nil)))

(defun niwa-propose-publisher--destination (input journal metadata stem tree token)
  "Read destination state for INPUT given JOURNAL, METADATA, STEM, TREE and TOKEN."
  (let* ((published (plist-get journal :last))
         (prior (plist-get published :proposal))
         (sequence (or (plist-get prior :sequence) 1))
         (branch (if prior (plist-get prior :branch) stem))
         (tip (unless (plist-get metadata :fork-needed)
                (niwa-propose-publisher--read-ref metadata branch token t)))
         (pr (niwa-propose-publisher--pr metadata branch token))
         predecessor)
    (cond
     ((null prior)
      (when (or tip pr)
        (niwa-propose-publisher--stop 'foreign-branch "This unrecorded destination branch or change request already exists.")))
     ((not (and (niwa-propose-publisher--same-metadata-p (plist-get prior :metadata) metadata)
                (or (not pr) (equal (plist-get prior :commit) (plist-get pr :head)))
                (equal (plist-get (plist-get published :change-request) :number) (plist-get pr :number))))
      (niwa-propose-publisher--stop 'foreign-pr "The prior change request no longer matches the recorded publication."))
     ((equal (plist-get pr :state) "closed")
      (when (plist-get metadata :owner-p)
        (niwa-propose-publisher--stop 'closed "This session's change request is closed; start a new session to publish again."))
      (when (or (equal tree (plist-get prior :tree))
                (and (not (plist-get pr :merged)) (eq (car (plist-get input :key)) 'assignment)
                     (not (and (numberp (plist-get input :entries-after))
                               (stringp (plist-get pr :closed-at))
                               (> (plist-get input :entries-after)
                                  (float-time (date-to-time (plist-get pr :closed-at))))))))
        (niwa-propose-publisher--stop
         (if (plist-get pr :merged) 'merged-pr 'closed-pr)
         (format (if (equal tree (plist-get prior :tree)) "PR #%d is closed; the proposed files are unchanged."
                   "PR #%d is closed; successor proposals require new source entries.")
                 (plist-get pr :number))))
      (setq predecessor pr sequence (1+ sequence) branch (format "%s-%d" stem sequence)
            tip (niwa-propose-publisher--read-ref metadata branch token t)
            pr (niwa-propose-publisher--pr metadata branch token))
      (when (or tip pr)
        (niwa-propose-publisher--stop 'foreign-branch "The successor branch or change request already exists.")))
     ((not (and (equal tip (plist-get prior :commit)) (equal pr (plist-get published :change-request))))
      (niwa-propose-publisher--stop 'foreign-pr "The destination branch or open change request changed outside publication.")))
    (list :branch branch :sequence sequence :expected-tip tip :expected-change-request pr :predecessor predecessor
          :previous-commit (plist-get prior :commit) :previous-start (plist-get prior :start))))

(defun niwa-propose-build (input)
  "Build and pin a reviewable proposal from trusted host INPUT.
Required keys: :key (session ROOT ID) or (assignment ROOT ID THREAD),
:repository (mandated forge upstream), :checkout, :title, and :body.
Only an ordinary owner session can set :allow-owner to permit owner fallback.
Optional :start is the recorded old start; :source-change-request is the
source change request number (derived from THREAD for assignments).
The :thread key identifies an
optional source thread for a session's provenance; :entries-after is the
oldest new entry's receipt time for a closed successor, in epoch seconds.
Return a proposal with :status `ready', or `stopped' with :reason and :message."
  (niwa-propose-publisher--build input nil))

(defun niwa-propose-refresh (held input &optional closed)
  "Rebuild HELD from its pinned change against current anchors using INPUT.
INPUT is the original trusted build input, but its checkout is never read.
With CLOSED, wait for the forge to confirm source PR closure.
Return HELD when unchanged, otherwise a new ready proposal or a stopped
result as in `niwa-propose-build'."
  (if held (niwa-propose-publisher--build input held closed)
    (list :status 'stopped :reason 'approval :message "There is no held proposal to refresh.")))

(defun niwa-propose-publisher--pinned-tip (directory held)
  "Return HELD's verified pinned commit in DIRECTORY."
  (let ((oid (niwa-propose-publisher--oid (plist-get held :commit))))
    (unless (and (equal directory (plist-get held :git-dir))
                 (equal (niwa-propose-publisher--git
                         directory (list "rev-parse" "--verify" (concat "refs/niwa/pinned/" oid)))
                        (cons 0 oid)))
      (niwa-propose-publisher--stop 'pin "The held proposal's pinned commit is missing."))
    oid))

(defun niwa-propose-publisher--build (input held &optional closed)
  "Prepare a pinned proposal from INPUT, reapplying HELD when non-nil.
With CLOSED, wait for the forge to confirm source PR closure."
  (catch 'niwa-propose-stopped
    (condition-case nil
        (let* ((key (plist-get input :key)) (repository (plist-get input :repository))
               (checkout (plist-get input :checkout)) (title (plist-get input :title))
               (body (plist-get input :body))
               (stem (niwa-propose-publisher--branch key repository))
               (source (niwa-propose-publisher--source-pr key input))
               (old (when-let* ((start (plist-get input :start))) (niwa-propose-publisher--oid start)))
               (thread (or (nth 3 key) (plist-get input :thread)))
               (restricted (or source thread (eq (car key) 'assignment)))
               (run (plist-get input :run-id))
               (journal (niwa-propose-publisher--journal key))
               (allow-owner (and (plist-get input :allow-owner) (eq (car key) 'session)
                                 (not (or old source thread)))))
          (when (and held (not (and (eq (plist-get held :status) 'ready)
                                    (equal key (plist-get held :key))
                                    (equal source (plist-get held :source-change-request))
                                    (equal repository (plist-get (plist-get held :metadata) :repository))
                                    (equal (plist-get held :digest) (niwa-propose-publisher--digest held)))))
            (niwa-propose-publisher--stop 'approval "The held proposal does not match the recorded input."))
          (unless (and (or held (and (stringp checkout) (file-name-absolute-p checkout) (not (file-remote-p checkout))))
                       (stringp title) (not (string-blank-p title))
                       (not (string-match-p "[[:cntrl:]]" title)) (stringp body)
                       (not (string-match-p "[\0\r]" body))
                       (or (not run) (and (stringp run) (string-match-p "\\`[A-Za-z0-9_-]+\\'" run)))
                       (or (not source) (and (integerp source) (> source 0)))
                       (or (not (or source thread (eq (car key) 'assignment))) old)
                       (or (not thread) (eq (car key) 'assignment)
                           (and (stringp thread)
                                (let ((case-fold-search t))
                                  (string-match-p
                                   (concat "\\`github:" (regexp-quote repository)
                                           (if source (format "/pull/%d\\'" source)
                                             "/issues/[1-9][0-9]*\\'")) thread)))))
            (niwa-propose-publisher--stop 'input "The proposal is missing a valid checkout, start point or PR text."))
          (when (plist-get journal :pending)
            (niwa-propose-publisher--stop 'pending-publication "Reconcile the previous publication before building another."))
          (let ((context (when (and restricted (not held))
                           (niwa-propose-checkout-recorded-source key checkout))))
            (when (and restricted (not held)
                       (not (and context (equal old (plist-get context :start))
                                 (equal source (plist-get context :source-pr))
                                 (equal thread (plist-get context :thread))
                                 (niwa-propose--same-name-p repository (plist-get context :repository)))))
              (niwa-propose-publisher--stop 'checkout "The private checkout does not match its host launch record."))
            (niwa-propose-publisher--checked
           repository
           (lambda (metadata token)
             (pcase-let* ((directory (niwa-propose-publisher--repo key))
                          (`(,base . ,anchor) (niwa-propose-publisher--anchors metadata source token))
                          (_ (when (and closed (not (eq (plist-get anchor :state) 'merged)))
                               (niwa-propose-publisher--stop 'source-pr "The source PR closure is not yet confirmed.")))
                          (source-head (plist-get anchor :head))
                          (merge (plist-get anchor :merge))
                          (_ (niwa-propose-publisher--fetch directory metadata base token))
                          (_ (when (and merge (not (eq 0 (car (niwa-propose-publisher--git
                                                               directory (list "merge-base" "--is-ancestor" merge base))))))
                               (niwa-propose-publisher--stop 'source-pr "The merge is not verified on the current target branch.")))
                          (_ (when (and source-head (not (equal source-head base)))
                               (niwa-propose-publisher--fetch directory metadata source-head token)))
                          (_ (when context
                               (niwa-propose-publisher--fetch-recorded-start directory (nth 1 key) context)))
                          (tip (if held (niwa-propose-publisher--pinned-tip directory held)
                                 (niwa-propose-publisher--import directory checkout context)))
                          (old (or (plist-get held :start) old (niwa-propose-publisher--merge-base directory base tip)))
                          (start (or source-head (if (or source thread (plist-get input :start)) base
                                                   (niwa-propose-publisher--merge-base directory base tip))))
                          (tree (if (equal old start) (niwa-propose-publisher--tree directory tip)
                                  (pcase (niwa-propose-publisher--git
                                          directory (list "merge-tree" "--write-tree" "--no-messages"
                                                          (concat "--merge-base=" old) start tip))
                                    (`(0 . ,oid) (niwa-propose-publisher--oid oid))
                                    (`(1 . ,_) (niwa-propose-publisher--stop 'needs-new-run "The start point moved and the change conflicts; start a new run."))
                                    (_ (niwa-propose-publisher--stop 'git "Could not re-apply the proposal on the current start point.")))))
                          (title (string-trim title)))
               (unless (equal old (niwa-propose-publisher--merge-base directory old tip))
                 (niwa-propose-publisher--stop 'start "The recorded start is not an ancestor of the checkout tip."))
               (when (equal tree (niwa-propose-publisher--tree directory start))
                 (niwa-propose-publisher--stop 'empty "The proposal has no change at the current start point."))
               (let ((destination (niwa-propose-publisher--destination input journal metadata stem tree token)))
                 (if (and held (equal metadata (plist-get held :metadata)) (equal start (plist-get held :start))
                          (equal base (plist-get held :base-tip)) (equal anchor (plist-get held :source-anchor))
                          (equal tree (plist-get held :tree))
                          (cl-loop for (key value) on destination by #'cddr always (equal (plist-get held key) value)))
                     held
                   (let* ((title (or (plist-get held :title) title))
                          (commit (niwa-propose-publisher--commit directory tree start title metadata))
                      (proposal (append (list :status 'ready :digest nil :key key :git-dir directory
                                              :metadata metadata :allow-owner allow-owner
                                              :source-change-request source :source-anchor anchor
                                              :base-tip base :start start
                                              :restricted (and restricted t)
                                              :recorded-start (or (plist-get held :recorded-start) old)
                                              :checkout-tip (or (plist-get held :checkout-tip) tip)
                                              :comparison (niwa-propose-publisher--merge-base directory base commit)
                                              :tree tree :commit commit :title title
                                              :body (or (plist-get held :body)
                                                       (concat "Niwa proposal\n\n" (format "- %s: `%s`\n" (capitalize (symbol-name (car key))) (nth 2 key))
                                                            (niwa-propose-publisher--source-reference metadata source thread)
                                                            (if run (format "- Run: `%s`\n" run) "")
                                                            "\n" body))) destination)))
                     (niwa-propose-publisher--git-ok directory "update-ref" (concat "refs/niwa/pinned/" commit) commit)
                     (plist-put proposal :digest (niwa-propose-publisher--digest proposal)))))))
           allow-owner)))
      (file-error (niwa-propose-publisher--stop 'local-state "Could not read the proposal's checkout or host state."))
      (wrong-type-argument (niwa-propose-publisher--stop 'invalid-state "The proposal or GitHub response is incomplete.")))))

(defun niwa-propose-publisher--expected-pr (proposal)
  "Return the expected old PR after PROPOSAL's branch change."
  (when-let* ((pr (plist-get proposal :expected-change-request)))
    (plist-put (copy-sequence pr) :head (plist-get proposal :commit))))

(defun niwa-propose-publisher--matches (proposal pr)
  "Return non-nil if PR proves PROPOSAL's exact PR effect."
  (and (equal (plist-get pr :head) (plist-get proposal :commit))
       (equal (plist-get pr :base) (plist-get (plist-get proposal :metadata) :default-branch))
       (equal (plist-get pr :title) (plist-get proposal :title))
       (equal (plist-get pr :body) (plist-get proposal :body))
       (or (not (plist-get proposal :expected-change-request))
           (equal (plist-get pr :number) (plist-get (plist-get proposal :expected-change-request) :number)))))

(defun niwa-propose-publisher--verify (proposal metadata)
  "Check that current METADATA still agrees with approved PROPOSAL."
  (unless (niwa-propose-publisher--same-metadata-p metadata (plist-get proposal :metadata))
    (niwa-propose-publisher--stop 'stale "The destination, default branch or commit identity changed; review again.")))

(defun niwa-propose-publisher--predecessor (proposal metadata token)
  "Verify PROPOSAL's closed predecessor against METADATA and TOKEN."
  (when-let* ((pr (plist-get proposal :predecessor)))
    (let* ((branch (plist-get proposal :branch))
           (seq (plist-get proposal :sequence))
           (stem (string-remove-suffix (format "-%d" seq) branch))
           (previous (if (= seq 2) stem (format "%s-%d" stem (1- seq)))))
      (unless (equal pr (niwa-propose-publisher--pr metadata previous token))
        (niwa-propose-publisher--stop 'stale "The reviewed closed predecessor changed; review again.")))))

(defun niwa-propose-publisher--observe (proposal)
  "Return PROPOSAL's observed (FORK-TIP . PR), without mutating GitHub."
  (niwa-propose-publisher--checked-proposal
   proposal
   (lambda (metadata token)
     (unless (cl-every (lambda (key) (equal (plist-get metadata key)
                                           (plist-get (plist-get proposal :metadata) key)))
                       '(:repository :repository-id :destination :account-id :account))
       (niwa-propose-publisher--stop 'forge-changed "The recorded GitHub account or fork no longer matches."))
     (let ((branch (plist-get proposal :branch)))
       (when (plist-get metadata :fork-needed)
         (niwa-propose-publisher--stop 'fork-missing "The approved destination fork is missing."))
       (cons (niwa-propose-publisher--read-ref metadata branch token t)
             (niwa-propose-publisher--pr metadata branch token))))))

(defun niwa-propose-publisher--fresh (proposal)
  "Refuse if PROPOSAL's reviewed anchors or closed predecessor moved."
  (niwa-propose-publisher--checked-proposal
   proposal
   (lambda (metadata token)
     (niwa-propose-publisher--verify proposal metadata)
     (niwa-propose-publisher--verify-anchors proposal metadata token)
     (niwa-propose-publisher--predecessor proposal metadata token))))

(defun niwa-propose-publisher--verify-anchors (proposal metadata token)
  "Verify PROPOSAL's reviewed anchors using METADATA and TOKEN."
  (pcase-let ((`(,base . ,anchor)
               (niwa-propose-publisher--anchors metadata (plist-get proposal :source-change-request) token)))
    (unless (and (equal base (plist-get proposal :base-tip))
                 (equal anchor (plist-get proposal :source-anchor)))
      (niwa-propose-publisher--stop 'stale "The reviewed source or default branch changed; review again."))))

(defun niwa-propose-publisher--send (proposal step authorize)
  "Send PROPOSAL's STEP if host predicate AUTHORIZE still admits it.
Return nil after success, or a definite rejection message."
  (niwa-propose-publisher--checked-proposal
   proposal
   (lambda (metadata token)
     (niwa-propose-publisher--verify proposal metadata)
     (let* ((repository (plist-get metadata :repository))
            (branch (plist-get proposal :branch))
            (fork (plist-get metadata :destination)))
       (when (and (not (eq step 'fork)) (plist-get metadata :fork-needed))
         (niwa-propose-publisher--stop 'fork-missing "The approved destination fork is missing."))
       ;; shortcut: GitHub's PR write has no lease; compare again at dispatch until the forge offers CAS.
       (unless (or (memq step '(fork push))
                   (and (equal (niwa-propose-publisher--pr metadata branch token)
                               (niwa-propose-publisher--expected-pr proposal))
                        (equal (niwa-propose-publisher--ref fork branch token t) (plist-get proposal :commit))))
         (niwa-propose-publisher--stop 'foreign-effect "The destination branch or change request changed before the PR write."))
       (niwa-propose-publisher--verify-anchors proposal metadata token)
       (unless (and authorize (funcall authorize proposal))
         (niwa-propose-publisher--stop 'authority "Publication authority is no longer current."))
       (cond
        ((eq step 'fork)
         (when (plist-get metadata :fork-needed)
           (setq niwa-propose-publisher--dispatched t)
           (let ((status (car (niwa-propose-publisher--api
                               "POST" (concat "/repos/" repository "/forks") token
                               '((default_branch_only . t))))))
             (cond ((eq status 202) nil)
                   ((memq status '(400 401 403 404 422))
                    (format "The forge rejected fork creation (HTTP %d)." status))
                   (t (niwa-propose-publisher--stop 'fork-unknown "The forge did not confirm fork creation."))))))
        ((eq step 'push)
           (let* ((ref (concat "refs/heads/" branch))
                  (result (progn
                            (setq niwa-propose-publisher--dispatched t)
                            (niwa-propose-publisher--git
                             (plist-get proposal :git-dir)
                             (list "push" "--porcelain" "--no-follow-tags" "--no-verify"
                                   (format "--force-with-lease=%s:%s" ref (or (plist-get proposal :expected-tip) ""))
                                   (niwa-propose-publisher--git-url fork)
                                   (concat (plist-get proposal :commit) ":" ref)) fork token))))
             (unless (eq (car result) 0)
               (let ((output (cdr result)))
                 (if (string-match-p "\\[\\(?:remote rejected\\|rejected\\)\\]" output)
                     (truncate-string-to-width
                      (replace-regexp-in-string "[[:cntrl:]]" " " (string-replace token "[redacted]" output)) 1024)
                   (niwa-propose-publisher--stop 'git-unknown "Git did not confirm the push outcome."))))))
        (t
         (let* ((open (eq step 'change_request_open))
                (payload `((title . ,(plist-get proposal :title)) (body . ,(plist-get proposal :body)))))
           (when open
             (setq payload (append payload
                                   `((head . ,(if (plist-get metadata :owner-p) branch
                                                (concat (plist-get metadata :account) ":" branch)))
                                     (base . ,(plist-get metadata :default-branch)))
                                   (unless (plist-get metadata :owner-p) '((maintainer_can_modify . :false))))))
           (setq niwa-propose-publisher--dispatched t)
           (let ((status (car (niwa-propose-publisher--api
                               (if open "POST" "PATCH")
                               (concat "/repos/" repository "/pulls"
                                       (unless open (format "/%d" (plist-get (plist-get proposal :expected-change-request) :number))))
                               token payload))))
             (cond ((eq status (if open 201 200)) nil)
                   ((memq status '(400 401 403 404 422)) (format "The forge rejected the change request write (HTTP %d)." status))
                   (t (niwa-propose-publisher--stop 'pr-unknown "The forge did not confirm the change request write outcome.")))))))))))

(defun niwa-propose-publisher--transition (key journal pending &optional version)
  "Replace KEY's JOURNAL pending state with PENDING, checking held VERSION."
  (niwa-propose-publisher--save key journal
                               (plist-put (or (copy-sequence journal) (list :version 1)) :pending pending) version))

(defun niwa-propose-publisher--published (proposal pr)
  "Return the completed publication result for PROPOSAL and PR."
  (let ((metadata (plist-get proposal :metadata)))
    (list :status 'published :url (plist-get pr :url) :change-request pr :digest (plist-get proposal :digest)
          :fork (when (plist-get metadata :fork-needed) (plist-get metadata :destination)))))

(defun niwa-propose-publisher--broker-operation (proposal pending)
  "Build the exact broker operation for approved PROPOSAL and PENDING step."
  (let* ((key (plist-get proposal :key))
         (metadata (plist-get proposal :metadata))
         (step (plist-get pending :step))
         (prior (plist-get proposal :expected-change-request)))
    (append
     (list :schema 1 :kind (symbol-name step)
           :operation_id (secure-hash 'sha256 (format "%s:%s:%s" (plist-get proposal :digest)
                                                       step (or (plist-get pending :attempt) 0)))
           :repository (plist-get metadata :repository)
           :thread (or (nth 3 key) (concat "session:" (plist-get proposal :branch)))
           :branch (plist-get proposal :branch) :head (plist-get proposal :commit))
     (if (eq step 'push)
         (list :fork (plist-get metadata :destination) :lease (or (plist-get proposal :expected-tip) (make-string 40 ?0)))
       (append (list :approved (list :title (plist-get proposal :title) :body (plist-get proposal :body)))
               (if (eq step 'pr_open)
                   (list :fork (plist-get metadata :destination) :base (plist-get metadata :default-branch))
                 (list :pull_request (plist-get prior :number)
                       :previous (list :title (plist-get prior :title) :body (plist-get prior :body)))))))))

(defun niwa-propose-publisher--broker-push (proposal socket nonce id)
  "Push PROPOSAL to SOCKET with NONCE and operation ID over Git HTTP."
  (let ((ref (concat "refs/heads/" (plist-get proposal :branch))))
    (niwa-propose-broker-with-git
     socket nonce id
     (lambda (environment)
       (niwa-propose-publisher--git
        (plist-get proposal :git-dir)
        (list "push" "--porcelain" "--no-follow-tags" "--no-verify"
              (format "--force-with-lease=%s:%s" ref (or (plist-get proposal :expected-tip) ""))
              "http://niwa.invalid/v1/forge/git" (concat (plist-get proposal :commit) ":" ref))
        nil nil environment)))))

(defun niwa-propose-publisher--broker-ready (proposal step)
  "Verify PROPOSAL's anchors and the intended starting state for STEP."
  (niwa-propose-publisher--fresh proposal)
  (pcase-let ((`(,tip . ,pr) (niwa-propose-publisher--observe proposal)))
    (unless (if (eq step 'push)
                (and (equal tip (plist-get proposal :expected-tip)) (equal pr (plist-get proposal :expected-change-request)))
              (and (equal tip (plist-get proposal :commit))
                   (equal pr (niwa-propose-publisher--expected-pr proposal))))
      (niwa-propose-publisher--stop 'foreign-effect "The fork branch or PR changed; nothing was overwritten."))))

(defun niwa-propose-publisher--broker-progress (proposal journal authorize retry)
  "Advance PROPOSAL in JOURNAL with AUTHORIZE and explicit RETRY after rejection."
  (let* ((key (plist-get proposal :key))
         (pending (copy-sequence (plist-get journal :pending)))
         (step (plist-get pending :step))
         (phase (plist-get pending :phase))
         (operation (niwa-propose-publisher--broker-operation proposal pending)))
    (pcase phase
      ('unknown (niwa-propose-publisher--stop 'outcome-unknown "Publication outcome unknown; the broker will not repeat the write."))
      ('rejected
       (unless retry (niwa-propose-publisher--stop 'forge-rejected "The broker verified that the write did not land."))
       (when (eq retry 'review) (throw 'niwa-propose-stopped proposal))
       (setq pending (plist-put pending :attempt (1+ (or (plist-get pending :attempt) 0)))
             operation (niwa-propose-publisher--broker-operation proposal pending))))
    (when (and (not (eq phase 'sent)) (eq retry 'review))
      (throw 'niwa-propose-stopped proposal))
    (let ((write (memq phase '(intent rejected))))
      (when write
        (unless authorize (niwa-propose-publisher--stop 'authority "Publication authority is no longer current."))
        (niwa-propose-publisher--broker-ready proposal step)
        (unless (funcall authorize proposal)
          (niwa-propose-publisher--stop 'authority "Publication authority is no longer current."))
        (setq pending (plist-put pending :phase 'sent)
              journal (niwa-propose-publisher--transition key journal pending)))
      (let* ((receipt (condition-case nil
                          (niwa-propose-broker-operation
                           operation write (lambda (socket nonce id)
                                             (niwa-propose-publisher--broker-push proposal socket nonce id)))
                        (error nil)))
             (outcome (and receipt (gethash "outcome" receipt))))
        (unless receipt
          (niwa-propose-publisher--stop 'outcome-unknown "Publication outcome unknown; no broker receipt is available yet."))
        (let* ((action (cl-loop for field in '(schema operation_id kind repository thread outcome)
                                append (list field (gethash (symbol-name field) receipt))))
               (next (plist-put (copy-sequence journal) :outside-actions
                                (cons action (remove action (plist-get journal :outside-actions))))))
          (pcase outcome
            ("done"
             (if (eq step 'push)
                 (let ((pr (plist-get proposal :expected-change-request)))
                   (setq next (plist-put next :pending
                                         (list :proposal proposal :backend 'broker :step (if pr 'pr_update 'pr_open)
                                               :phase 'intent :observed-push (plist-get proposal :commit))))
                   (niwa-propose-publisher--broker-progress
                    proposal (niwa-propose-publisher--save key journal next) authorize retry))
               (pcase-let ((`(,tip . ,pr) (niwa-propose-publisher--observe proposal)))
                 (unless (and (equal tip (plist-get proposal :commit))
                              (niwa-propose-publisher--matches proposal pr))
                   (niwa-propose-publisher--save key journal next)
                   (niwa-propose-publisher--stop 'foreign-effect "The broker recorded the write, but the branch or PR changed afterward."))
                 (niwa-propose-publisher--save key journal
                                              (plist-put (plist-put next :pending nil) :last
                                                         (list :proposal proposal :change-request pr :complete t)))
                 (niwa-propose-publisher--published proposal pr))))
            ("not_done"
             (niwa-propose-publisher--save key journal
                                          (plist-put next :pending (plist-put (copy-sequence pending) :phase 'rejected)))
             (if (eq retry 'review) proposal
               (niwa-propose-publisher--stop 'forge-rejected "The broker verified that the write did not land.")))
            ("outcome_unknown"
             (niwa-propose-publisher--save key journal
                                          (plist-put next :pending (plist-put (copy-sequence pending) :phase 'unknown)))
             (niwa-propose-publisher--stop 'outcome-unknown "Publication outcome unknown; the broker will not repeat the write."))))))))

(defun niwa-propose-publisher--progress (proposal journal authorize retry)
  "Reconcile JOURNAL's PROPOSAL using its recorded publication route."
  (let ((broker (eq 'broker (plist-get (plist-get journal :pending) :backend))))
    (unless (eq broker (and (niwa-propose-broker-p) t))
      (niwa-propose-publisher--stop 'publication-cutover "The pending publication belongs to a different route; resolve or hold it before cutover."))
    (if broker (niwa-propose-publisher--broker-progress proposal journal authorize retry)
      (niwa-propose-publisher--legacy-progress proposal journal authorize retry))))

(defun niwa-propose-publisher--legacy-progress (proposal journal authorize retry)
  "Reconcile JOURNAL's PROPOSAL and advance known-safe writes with AUTHORIZE.
RETRY allows a new attempt after a definite rejection; `review' only observes."
  (let* ((key (plist-get proposal :key))
         (pending (plist-get journal :pending))
         (step (plist-get pending :step))
         (phase (plist-get pending :phase))
         (commit (plist-get proposal :commit))
         (fork-step (eq step 'fork))
         (observation (unless fork-step (niwa-propose-publisher--observe proposal)))
         (tip (car observation)) (pr (cdr observation)))
    (cond
     ((and fork-step
           (niwa-propose-publisher--checked-proposal
            proposal (lambda (metadata _token)
                       (niwa-propose-publisher--verify proposal metadata)
                       (not (plist-get metadata :fork-needed)))))
      (niwa-propose-publisher--progress
       proposal (niwa-propose-publisher--transition
                 key journal (list :proposal proposal :step 'push :phase 'intent)) authorize retry))
     ((and (equal tip commit) (niwa-propose-publisher--matches proposal pr))
      (niwa-propose-publisher--save key journal
                                   (list :version 1 :pending nil :last (list :proposal proposal :change-request pr :complete t)))
      (niwa-propose-publisher--published proposal pr))
     ((and (eq step 'push) (equal tip commit)
           (equal pr (niwa-propose-publisher--expected-pr proposal)))
      (niwa-propose-publisher--progress
       proposal (niwa-propose-publisher--transition
                 key journal (list :proposal proposal :step (if pr 'change_request_update 'change_request_open)
                                   :phase 'intent :observed-push tip)) authorize retry))
     (t
      (unless (or fork-step
                  (if (eq step 'push)
                      (and (equal tip (plist-get proposal :expected-tip)) (equal pr (plist-get proposal :expected-change-request)))
                    (and (equal tip commit) (equal pr (niwa-propose-publisher--expected-pr proposal)))))
        (niwa-propose-publisher--stop 'foreign-effect "The destination branch or change request differs from both recorded states; nothing was overwritten."))
      (pcase phase
        ('sent (niwa-propose-publisher--stop 'unconfirmed "A sent write may still take effect; it will not be repeated."))
        ('rejected (unless retry (niwa-propose-publisher--stop 'forge-rejected (plist-get pending :message)))))
      (when (eq retry 'review)
        (throw 'niwa-propose-stopped proposal))
      (unless (and authorize (funcall authorize proposal))
        (niwa-propose-publisher--stop 'authority "Publication authority is no longer current."))
      (niwa-propose-publisher--fresh proposal)
      ;; The intent is safe to resume; an armed/sent write is never replayed on absence alone.
      (setq pending (plist-put (copy-sequence pending) :phase 'sent)
            journal (niwa-propose-publisher--transition key journal pending))
      (let* ((niwa-propose-publisher--dispatched nil)
             (result (catch 'niwa-propose-stopped
                       (cons t (niwa-propose-publisher--send proposal step authorize)))))
        (unless (eq (car result) t)
          (unless niwa-propose-publisher--dispatched
            (niwa-propose-publisher--transition key journal (plist-put (copy-sequence pending) :phase 'intent)))
          (throw 'niwa-propose-stopped result))
        (when (cdr result)
          (niwa-propose-publisher--transition key journal
                                              (plist-put (plist-put (copy-sequence pending) :phase 'rejected)
                                                         :message (cdr result)))
          (niwa-propose-publisher--stop 'forge-rejected (cdr result))))
      (niwa-propose-publisher--progress proposal journal authorize nil)))))

(defun niwa-propose-publisher--execute (key proposal digest authorize &optional version review)
  "Reconcile KEY or publish PROPOSAL with DIGEST, AUTHORIZE and VERSION.
With REVIEW, only observe queued writes and return a safely retryable proposal."
  (catch 'niwa-propose-stopped
    (condition-case nil
        (niwa-propose-publisher--locked key proposal digest authorize version review)
      (error (niwa-propose-publisher--stop 'publication-state "Could not verify local or forge state; reconcile before retrying.")))))

(defun niwa-propose-publisher--locked (key proposal digest authorize version review)
  "Reconcile KEY's approved PROPOSAL with DIGEST, AUTHORIZE and VERSION.
With REVIEW, only observe its pending write and return it if safely retryable."
    (when (gethash key niwa-propose-publisher--active)
      (niwa-propose-publisher--stop 'busy "Publication is already in progress."))
    (puthash key t niwa-propose-publisher--active)
    (unwind-protect
        (let* ((journal (niwa-propose-publisher--journal key))
               (existing (plist-get (plist-get journal :pending) :proposal))
               (published (plist-get journal :last)))
          (when proposal
            (unless (and (eq (plist-get proposal :status) 'ready)
                         (equal digest (plist-get proposal :digest))
                         (equal digest (niwa-propose-publisher--digest proposal)))
              (niwa-propose-publisher--stop 'approval "This is not the exact reviewed proposal."))
            (unless (or (not existing) (equal existing proposal))
              (niwa-propose-publisher--stop 'pending-publication "Reconcile the previous publication before another write.")))
          (cond (existing (niwa-propose-publisher--progress
                           existing journal authorize (if review 'review (and proposal t))))
                ((or (not proposal) (equal proposal (plist-get published :proposal)))
                 (if (plist-get published :complete)
                     (niwa-propose-publisher--published (plist-get published :proposal) (plist-get published :change-request))
                   (list :status 'none :pushed (plist-get (plist-get published :proposal) :commit))))
                (t
                 (unless (equal (plist-get proposal :previous-commit)
                                (plist-get (plist-get published :proposal) :commit))
                   (niwa-propose-publisher--stop 'stale "A newer proposal was already published; review again."))
                 (unless (and authorize (funcall authorize proposal))
                   (niwa-propose-publisher--stop 'authority "Publication authority is no longer current."))
                 (let* ((broker (niwa-propose-broker-p))
                        (unchanged-tip (and broker (equal (plist-get proposal :commit) (plist-get proposal :expected-tip))))
                        (step (cond (unchanged-tip 'pr_update)
                                    ((plist-get (plist-get proposal :metadata) :fork-needed) 'fork)
                                    (t 'push))))
                   (when (and (not broker) (plist-get journal :outside-actions))
                     (niwa-propose-publisher--stop 'publication-cutover "A brokered publication cannot fall back to Emacs."))
                   (niwa-propose-publisher--fresh proposal)
                   (niwa-propose-publisher--progress
                    proposal (niwa-propose-publisher--transition
                              key journal (list :proposal proposal :step step :phase 'intent
                                                :backend (and broker 'broker)
                                                :observed-push (and unchanged-tip (plist-get proposal :commit))) version)
                    authorize nil)))))
      (remhash key niwa-propose-publisher--active)))

(defun niwa-propose-publish (proposal digest authorize &optional version)
  "Publish exactly PROPOSAL approved as DIGEST by the host's owner card.
AUTHORIZE is a host predicate of the proposal; recheck current owner or
assignment authorization including the pending digest.  It must not yield
when called at the write boundary.  Check assignment VERSION atomically
when creating its first intent.  Return `published' with :url and :digest
or `stopped' with :reason and :message under :status.  Run outside the
interactive path."
  (niwa-propose-publisher--execute (plist-get proposal :key) proposal digest authorize version))

(defun niwa-propose-reconcile (key &optional authorize)
  "Read forge state for KEY and record exact observed effects.
With a non-nil AUTHORIZE predicate (as in `niwa-propose-publish'), advance
the previously approved publication when it is safe to do so.  No write
is sent if a prior request may still take effect.  Return the same status
plist as publishing, or (:status none) for an unjournaled key."
  (niwa-propose-publisher--execute key nil nil authorize))

(defun niwa-propose-retry-review (key)
  "Reconcile KEY and return its exact proposal only when a retry is safe.
Use the `niwa-propose-reconcile' result otherwise.  Never send a forge write."
  (niwa-propose-publisher--execute key nil nil nil nil t))

(defun niwa-propose-unpin (proposal)
  "Release an unapproved session PROPOSAL's ref, keeping journaled commits.
The caller must not release a ref shared by another pending review."
  (condition-case nil
      (catch 'niwa-propose-stopped
        (let ((key (plist-get proposal :key)))
          (when (and (eq (car key) 'session) (not (gethash key niwa-propose-publisher--active)))
            (let ((directory (niwa-propose-publisher--directory key))
                  (oid (niwa-propose-publisher--oid (plist-get proposal :commit))))
              (when (and (equal directory (plist-get proposal :git-dir))
                         (not (file-remote-p directory)) (file-directory-p directory))
                (puthash key t niwa-propose-publisher--active)
                (unwind-protect
                    (let ((journal (niwa-propose-publisher--journal key)))
                      (unless (cl-some (lambda (entry)
                                         (equal oid (plist-get (plist-get (plist-get journal entry) :proposal) :commit)))
                                       '(:last :pending))
                        (eq 0 (car (niwa-propose-publisher--git
                                    directory (list "update-ref" "--no-deref" "-d" (concat "refs/niwa/pinned/" oid) oid))))))
                  (remhash key niwa-propose-publisher--active)))))))
    (error nil)))

(defun niwa-propose-discard-publication (key digest)
  "Discard KEY's write intent approved as DIGEST, without undoing any write.
An unknown or active write cannot be discarded.  Reconcile it first.
Keep the observed fork tip as the lease for a later freshly approved proposal."
  (catch 'niwa-propose-stopped
    (when (gethash key niwa-propose-publisher--active)
      (niwa-propose-publisher--stop 'busy "Publication is already in progress."))
    (let* ((journal (niwa-propose-publisher--journal key))
           (pending (plist-get journal :pending))
           (proposal (plist-get pending :proposal)))
      (when pending
        (unless (equal digest (plist-get proposal :digest))
          (niwa-propose-publisher--stop 'stale "A newer proposal has replaced this one."))
        (let ((result (niwa-propose-retry-review key)))
          (unless (and (eq 'ready (plist-get result :status))
                       (equal digest (plist-get result :digest)))
            (throw 'niwa-propose-stopped result)))
        ;; Observation may have proved the push and advanced to the PR step.
        (setq journal (niwa-propose-publisher--journal key)
              pending (plist-get journal :pending))
        (unless (equal digest (plist-get (plist-get pending :proposal) :digest))
          (niwa-propose-publisher--stop 'stale "The earlier proposal already settled."))
        (when (eq (plist-get pending :phase) 'sent)
          (niwa-propose-publisher--stop 'unconfirmed "A sent write may still take effect; reconcile before discarding."))
        (niwa-propose-publisher--save
         key journal
         (plist-put (plist-put (copy-sequence journal) :pending nil)
                    :last (if (plist-get pending :observed-push)
                              (list :proposal proposal :change-request (niwa-propose-publisher--expected-pr proposal))
                            (plist-get journal :last)))))
      (list :status 'discarded))))

(defun niwa-propose-publisher--owner-authorized-p (proposal)
  "Check that PROPOSAL's reviewed upstream remains the owner workspace setting."
  (niwa-propose--same-name-p
   (niwa-propose-workspace-repository (nth 1 (plist-get proposal :key)))
   (plist-get (plist-get proposal :metadata) :repository)))

(defvar niwa-propose-recovery-functions nil
  "Functions called after startup reconciliation with work KEY and result.
A saved `published' result can be reported again; consumers match :digest.")

(defun niwa-propose-publisher--recover (key authorize)
  "Reconcile one startup KEY using AUTHORIZE, isolating errors from other keys."
  (condition-case nil
      (let ((result (niwa-propose-reconcile key authorize)))
        (run-hook-with-args 'niwa-propose-recovery-functions key result)
        (when (and (eq (car key) 'session) (not (niwa-propose-publication-unresolved-p key)))
          (let* ((root (nth 1 key))
                 (id (nth 2 key))
                 (sessions (niwa-session-artifacts-sessions-dir (niwa-workspace--create :root root))))
            (when (and (file-accessible-directory-p sessions)
                       (not (member id (directory-files sessions nil nil t))))
              (niwa-propose-checkout-retire-owner root id)))))
    (error (niwa-diagnostic-message (nth 1 key) "Could not reconcile a proposal journal; its state is unchanged."))))

(defun niwa-propose-reconcile-startup ()
  "Reconcile outstanding and report completed proposal journals at startup."
  (dolist (directory (niwa-session-control-fs-list-directory
                      (niwa-propose-publisher-directory) "\\`[0-9a-f]\\{64\\}\\'"))
    (let ((path (file-name-concat directory "publication.eld")))
      (when (file-exists-p path)
        (condition-case nil
            (let* ((journal (niwa-propose-publisher--decode (niwa-session-control-fs-read-file path)))
                   (entry (or (plist-get journal :pending) (plist-get journal :last)))
                   (proposal (plist-get entry :proposal))
                   (key (plist-get proposal :key)))
              (when (and (or (plist-get journal :pending) (plist-get entry :complete))
                         (eq (car key) 'session) (equal directory (niwa-propose-publisher--directory key)))
                (niwa-propose-publisher--recover key #'niwa-propose-publisher--owner-authorized-p)))
          (error (niwa-diagnostic-message 'global "Could not read a host proposal journal."))))))
  (niwa-dispatcher-map-records
   (lambda (record)
     (dolist (pair (plist-get record :assignments))
       (let ((journal (plist-get (cdr pair) :publication)))
         (when (or (plist-get journal :pending) (plist-get (plist-get journal :last) :complete))
           (niwa-propose-publisher--recover
            (list 'assignment (caar pair) (cdar pair) (plist-get record :thread)) nil)))))))

(provide 'niwa-propose-publisher)
;;; niwa-propose-publisher.el ends here
