;;; niwa-dispatcher.el --- Host event inbox intake -*- lexical-binding: t -*-

;;; Commentary:
;; Claim gateway entries, match standing assignments, and commit thread records.
;; Entry snapshots remain untrusted data.  A separate run step uses the
;; committed records after intake, only on unattended hosts.

;;; Code:

(require 'cl-lib)
(require 'niwa-forge)
(require 'rx)
(require 'seq)
(require 'subr-x)
(require 'time-date)

;; `niwa-dispatcher-support'
(declare-function niwa-dispatcher-default-acp-p "niwa-dispatcher-support" ())
(declare-function niwa-dispatcher-reconcile-support-pause "niwa-dispatcher-support" (thread &optional workspace schedule reason))
(declare-function niwa-dispatcher-validate-backend "niwa-dispatcher-support" (name))
(autoload 'niwa-dispatcher-default-acp-p "niwa-dispatcher-support")
(autoload 'niwa-dispatcher-reconcile-support-pause "niwa-dispatcher-support")
(autoload 'niwa-dispatcher-validate-backend "niwa-dispatcher-support")

;; `niwa-dispatcher-proof'
(declare-function niwa-dispatcher-unattended-p "niwa-dispatcher-proof" (&optional roots))
(autoload 'niwa-dispatcher-unattended-p "niwa-dispatcher-proof")
(autoload 'niwa-dispatcher-prove-host-credentials "niwa-dispatcher-proof" nil t)

;; `niwa-dispatcher-runs'
(declare-function niwa-dispatcher-reconcile-run "niwa-dispatcher-runs" (record))
(declare-function niwa-dispatcher-release-hold "niwa-dispatcher-runs" (notice cause))
(declare-function niwa-dispatcher-start-suggestion "niwa-dispatcher-runs" (notice cause &optional engine))
(declare-function niwa-dispatcher-suggestion-acp-p "niwa-dispatcher-runs" (notice))
(declare-function niwa-dispatcher-start-runs "niwa-dispatcher-runs" (assignments))
(autoload 'niwa-dispatcher-reconcile-run "niwa-dispatcher-runs")
(autoload 'niwa-dispatcher-release-hold "niwa-dispatcher-runs")
(autoload 'niwa-dispatcher-start-suggestion "niwa-dispatcher-runs")
(autoload 'niwa-dispatcher-suggestion-acp-p "niwa-dispatcher-runs")
(autoload 'niwa-dispatcher-start-runs "niwa-dispatcher-runs")

;; `niwa-notice-actions'
(declare-function niwa-notice-register-action "niwa-notice-actions" (action function &optional available))

;; `niwa-notice-store'
(declare-function niwa-notice-store-add "niwa-notice-store"
                  (workspace kind text key &rest args))
(declare-function niwa-notice-store-directory "niwa-notice-store" ())
(declare-function niwa-notice-store-list "niwa-notice-store" (&optional workspace))
(declare-function niwa-notice-store-remove-cause "niwa-notice-store" (workspace key))
(autoload 'niwa-notice-store-add "niwa-notice-store")
(autoload 'niwa-notice-store-directory "niwa-notice-store")
(autoload 'niwa-notice-store-list "niwa-notice-store")
(autoload 'niwa-notice-store-remove-cause "niwa-notice-store")

;; `niwa-propose-assignment'
(autoload 'niwa-propose-assignment-authorize "niwa-propose-assignment")
(autoload 'niwa-propose-assignment-discard "niwa-propose-assignment")
(autoload 'niwa-propose-assignment-maintain "niwa-propose-assignment")
(autoload 'niwa-propose-assignment-published "niwa-propose-assignment")
(autoload 'niwa-propose-assignment-review "niwa-propose-assignment")

;; `niwa-propose-checkout'
(autoload 'niwa-propose-checkout-retire "niwa-propose-checkout")

;; `niwa-propose-publisher'
(defvar niwa-propose-assignment-recovery-authorizer)
(autoload 'niwa-propose-reconcile-startup "niwa-propose-publisher")

;; `niwa-schedule'
(declare-function niwa-schedule-now "niwa-schedule" ())
(autoload 'niwa-schedule-now "niwa-schedule")

;; `niwa-session-control-fs'
(declare-function niwa-session-control-fs-call-with-locks "niwa-session-control-fs" (directories function))
(declare-function niwa-session-control-fs-list-directory "niwa-session-control-fs" (directory regexp))
(declare-function niwa-session-control-fs-lock-session-close "niwa-session-control-fs" (process))
(declare-function niwa-session-control-fs-lock-session-open "niwa-session-control-fs" (directory &optional wait))
(declare-function niwa-session-control-fs-program-value "niwa-session-control-fs" (result))
(declare-function niwa-session-control-fs-read-file "niwa-session-control-fs"
                  (path &optional coding-system max-bytes))
(declare-function niwa-session-control-fs-write-file "niwa-session-control-fs"
                  (path content &optional coding-system))
(declare-function niwa-session-control-fs-run-program "niwa-session-control-fs"
                  (operations &optional lock-directory))
(autoload 'niwa-session-control-fs-call-with-locks "niwa-session-control-fs")

;; `niwa-signed-assignment'
(declare-function niwa-signed-assignment-control "niwa-signed-assignment" (schedule action))
(autoload 'niwa-signed-assignment-control "niwa-signed-assignment")

;; `niwa-utilities'
(declare-function niwa-diagnostic-message "niwa-utilities" (scope format-string &rest args))
(autoload 'niwa-diagnostic-message "niwa-utilities")

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule-event-assignments "niwa-workspace-schedule" ())
(declare-function niwa-workspace-schedule-event-binding "niwa-workspace-schedule" (schedule))
(declare-function niwa-workspace-schedule-get "niwa-workspace-schedule" (workspace id))
(declare-function niwa-workspace-schedule-update "niwa-workspace-schedule" (workspace id function))
(declare-function niwa-workspace-schedule-workspace "niwa-workspace-schedule" (root))
(defvar niwa-workspace-schedule-owner-author-ids)
(autoload 'niwa-workspace-schedule-event-assignments "niwa-workspace-schedule")

(defconst niwa-dispatcher--github-dependabot-id
  (niwa-forge-dependabot-id niwa-forge-default-kind)
  "Stable GitHub account ID of Dependabot.")

(defconst niwa-dispatcher--entry-byte-limit (* 512 1024)
  "Maximum encoded size of a schema-1 inbox entry.")

(defconst niwa-dispatcher--utc-pattern
  (rx bos (group (= 4 digit) "-" (= 2 digit) "-" (= 2 digit)
                 "T" (= 2 digit) ":" (= 2 digit) ":" (= 2 digit))
      (? "." (group (** 1 9 digit))) "Z" eos)
  "Shape of a gateway UTC timestamp, including optional nanoseconds.")

(defun niwa-dispatcher--utc-nanoseconds (stamp)
  "Return gateway STAMP as Unix nanoseconds, or nil if invalid."
  (let ((case-fold-search nil))
    (when (and (stringp stamp) (string-match niwa-dispatcher--utc-pattern stamp))
      (let* ((seconds (match-string 1 stamp))
             (fraction (or (match-string 2 stamp) ""))
             (time (condition-case nil (date-to-time (concat seconds "Z")) (error nil))))
        (when (and time (equal seconds (format-time-string "%FT%T" time t)))
          (+ (* (time-convert time 'integer) 1000000000)
             (string-to-number (concat fraction (make-string (- 9 (length fraction)) ?0)))))))))

(defvar niwa-dispatcher--started nil
  "Dispatcher polling state: t when started, `stopped' after an explicit stop.")

(defvar niwa-dispatcher--scanning nil
  "Non-nil during an intake scan, preventing timer reentry.")

(defvar niwa-dispatcher--instance nil
  "Identity of this Emacs in durable dispatcher run claims.")

(defvar niwa-dispatcher--leases nil
  "Control helpers holding dispatcher ownership, keyed by store directory.")

(defvar niwa-dispatcher-lobby-snapshot nil
  "Latest display snapshot from a dispatcher poll, or nil when disabled.")

(defvar niwa-dispatcher-lobby-changed-hook nil
  "Hook run after `niwa-dispatcher-lobby-snapshot' changes.")

(defvar niwa-dispatcher--source-users (make-hash-table :test #'equal)
  "Latest observed login by approved forge binding and numeric ID.")

(defvar niwa-dispatcher--expiry-reports nil
  "Latest host-side credential expiry facts, by instance and credential role.")

(defun niwa-dispatcher--set-inbox (symbol value)
  "Set inbox option SYMBOL to VALUE and refresh polling if initialized."
  (set-default symbol value)
  (when (eq niwa-dispatcher--started t)
    (niwa-dispatcher-start)))

(defcustom niwa-dispatcher-inbox-directory nil
  "Absolute host-local gateway inbox directory, or nil to disable intake.
Work records live in a directory named dispatcher beside the inbox.
Use Customize or `setopt' to change this after startup."
  :type '(choice (const :tag "Disabled" nil) directory)
  :set #'niwa-dispatcher--set-inbox
  :group 'niwa)

(defcustom niwa-dispatcher-backend nil
  "Name of the host's broker-backed gptel backend for event assignments.
Nil disables gptel event approval and launch.  Register the backend first, then
set this with Customize or `setopt'.  Subscription logins are not supported.
Start with gptel uses this backend for the new chat.
Use Anthropic Messages or OpenAI Responses.  Keep the API key in the gateway."
  :type '(choice (const :tag "Not configured" nil) string)
  :set (lambda (symbol value)
         (when value (niwa-dispatcher-validate-backend value))
         (set-default symbol value))
  :group 'niwa)

(defcustom niwa-dispatcher-unattended nil
  "Whether this host requests restricted unattended event runs.
Starts also require a current `niwa-dispatcher-prove-host-credentials' pass.
Inbox matching, records and suggestions work without unattended starts."
  :type 'boolean
  :group 'niwa)

(defcustom niwa-dispatcher-extra-credential-paths nil
  "Host-local absolute credential paths to include in the unattended proof.
List any nonstandard relay, lobby, Git, model or gateway credential locations
not discovered by the restricted read policy.  This setting tests paths; to
explicitly hide them, use `niwa-read-restriction-host-denials'."
  :type '(repeat file)
  :group 'niwa)

(defcustom niwa-dispatcher-run-limit 2
  "Maximum concurrent event report runs on this host.
Starting runs and runs waiting for an owner decision count toward the limit.
Lowering the limit does not stop existing runs.  Zero prevents new runs."
  :type 'natnum
  :group 'niwa)

(defcustom niwa-dispatcher-suggestion-workspaces nil
  "Pairs (INSTANCE . PROJECT-PATH) mapped to workspace roots for suggestions.
An explicit mapping takes precedence over a repository's sole assignment
workspace.  Without either, the suggestion offers no workspace action."
  :type '(alist :key-type (cons string string) :value-type directory)
  :group 'niwa)

(defun niwa-dispatcher-directory ()
  "Return the absolute dispatcher store directory, or nil when disabled."
  (when niwa-dispatcher-inbox-directory
    (let ((inbox (expand-file-name niwa-dispatcher-inbox-directory "/")))
      (unless (and (file-name-absolute-p niwa-dispatcher-inbox-directory)
                   (not (file-remote-p inbox)))
        (error "The dispatcher inbox must be an absolute local path"))
      (file-name-concat (file-name-directory (directory-file-name inbox))
                        "dispatcher"))))

(defun niwa-dispatcher--record-path (directory thread)
  "Return the path in DIRECTORY for THREAD's work record."
  (file-name-concat directory
                    (concat (secure-hash 'sha256 (encode-coding-string thread 'utf-8-unix))
                            ".eld")))

(defun niwa-dispatcher--record-bytes (path)
  "Read work record PATH, returning nil only when it is absent."
  (require 'niwa-session-control-fs)
  (condition-case nil
      (niwa-session-control-fs-read-file path)
    (niwa-session-control-fs-absent nil)))

(defun niwa-dispatcher--check-record (record thread)
  "Return RECORD if it identifies THREAD and has supported state, else signal."
  (unless (and (proper-list-p record)
               (eq (plist-get record :version) 1)
               (stringp (plist-get record :thread))
               (or (null thread) (equal (plist-get record :thread) thread))
               (memq (plist-get record :state) '(open closed)))
    (error "Invalid dispatcher record"))
  record)

(defun niwa-dispatcher--decode-record (bytes &optional thread)
  "Decode serialized work record BYTES, optionally checking THREAD."
  (when bytes
    (pcase-let* ((read-circle nil)
                 (`(,record . ,end) (read-from-string bytes)))
      (unless (= end (length bytes))
        (error "Invalid dispatcher record"))
      (niwa-dispatcher--check-record record thread))))

(defun niwa-dispatcher-read-record (thread)
  "Read THREAD's work record, or return nil when disabled or absent.
`:assignments' maps (WORKSPACE-ROOT . SCHEDULE-ID) keys to section plists
with `:waiting' and `:context' entry lists.  `:unassigned' holds entries
with no unique trigger, including otherwise context-only entries.
`:notify-keys' holds admitted run Notify keys until the record ends.
A dedupe-only tombstone has a non-nil `:ended-at' timestamp."
  (when-let* ((directory (niwa-dispatcher-directory)))
    (niwa-dispatcher--decode-record
     (niwa-dispatcher--record-bytes (niwa-dispatcher--record-path directory thread))
     thread)))

(defun niwa-dispatcher-map-records (function &optional directory)
  "Call FUNCTION on each work record, including tombstones.
Read DIRECTORY, defaulting to the current dispatcher store.
Signal on unreadable or damaged records instead of returning a partial view."
  (when-let* ((directory (or directory (niwa-dispatcher-directory))))
    (require 'niwa-session-control-fs)
    (dolist (path (niwa-session-control-fs-list-directory
                   directory (rx bos (= 64 (in "0-9a-f")) ".eld" eos)))
      (when-let* ((record (niwa-dispatcher--decode-record
                           (niwa-dispatcher--record-bytes path))))
        (unless (equal (file-name-nondirectory path)
                       (file-name-nondirectory
                        (niwa-dispatcher--record-path directory (plist-get record :thread))))
          (error "Misnamed dispatcher record"))
        (funcall function record)))))

(defun niwa-dispatcher-update-record (thread function)
  "Compare and write THREAD's record using FUNCTION, returning the saved record.
FUNCTION takes the latest record or nil and returns the replacement record.
It may be called again after a concurrent write, so it must have no outside
effects.  Signal on a failed commit rather than treating it as saved.
Register only suggestion, conflict and hold causes to clear on closure in
`:close-causes', as (WORKSPACE-ROOT . KEY) pairs.  Use a fresh idempotency
key when adding a cause after a thread has ended and become active again."
  (niwa-dispatcher--commit-record thread function nil))

(defun niwa-dispatcher--commit-record (thread function allow-delete &optional lock)
  "Commit THREAD's record using FUNCTION, allowing nil if ALLOW-DELETE.
Use the already-held dispatcher LOCK when supplied."
  (let* ((directory (or (niwa-dispatcher-directory) (error "Dispatcher disabled")))
         (path (niwa-dispatcher--record-path directory thread)))
    (with-file-modes #o700
      (make-directory directory t))
    (cl-loop repeat 3
             for bytes = (niwa-dispatcher--record-bytes path)
             for record = (funcall function (niwa-dispatcher--decode-record bytes thread))
             for content = (unless (and allow-delete (null record))
                             (niwa-dispatcher--check-record record thread)
                             (let ((print-length nil) (print-level nil) (print-circle nil))
                               (prin1-to-string record)))
             for verify = (when bytes (list :op 'verify :path path :content bytes))
             ;; A replay may see the rename of a write whose sync failed.
             for operations = (append (and verify (list verify))
                                      (unless (equal bytes content)
                                        (list (if content
                                                  (list :op (if bytes 'write 'create)
                                                        :path path :content content)
                                                (list :op 'delete-file :path path))))
                                      (when content
                                        (list (list :op 'sync-file-and-directories :path path))))
             for results = (when operations
                             (niwa-session-control-fs-run-program operations (or lock directory)))
             for failure = (cl-find-if-not (lambda (r) (eq (plist-get r :status) 'ok)) results)
             unless failure return record
             unless (memq (plist-get failure :status) '(absent mismatch conflict))
             do (niwa-session-control-fs-program-value failure)
             finally (error "Dispatcher record changed during intake"))))

(defun niwa-dispatcher--committed-through (inbox)
  "Read INBOX's acknowledged publication cutoff, or nil if unknown."
  (let ((path (file-name-concat inbox "gateway.json"))
        (limit (* 1024 1024)))
    (condition-case nil
        (when (and (not (file-symlink-p path)) (file-regular-p path))
          (with-temp-buffer
            (insert-file-contents-literally path nil 0 (1+ limit))
            (when (<= (buffer-size) limit)
              (let* ((heartbeat (json-parse-buffer))
                     (schemas (and (hash-table-p heartbeat) (gethash "supported_schemas" heartbeat))))
                (when (and (vectorp schemas) (seq-contains-p schemas 1)
                           (progn (skip-chars-forward " \t\r\n") (eobp)))
                  (niwa-dispatcher--utc-nanoseconds (gethash "committed_through" heartbeat)))))))
      ((file-error json-error) nil))))

(defun niwa-dispatcher--entry-within-limits-p (entry)
  "Return non-nil if ENTRY meets the producer's schema-1 inner limits."
  (let* ((snapshot (gethash "snapshot" entry))
         (context (gethash "context" entry))
         (jobs (and (hash-table-p snapshot) (gethash "failing_jobs" snapshot)))
         (lists (list (gethash "kinds" entry) (gethash "mentions" entry) jobs
                      (and (hash-table-p snapshot) (gethash "truncated" snapshot))
                      (and (hash-table-p context) (gethash "pending_checks" context)))))
    (and (cl-every (lambda (items)
                     (or (memq items '(nil :null))
                         (and (vectorp items) (<= (length items) 128)
                              (cl-every #'stringp items))))
                   lists)
         (or (null snapshot)
             (and (hash-table-p snapshot)
                  (let ((text (mapcar (lambda (key) (gethash key snapshot ""))
                                      '("state" "head_sha" "base_ref" "ci_conclusion" "merge_base"
                                        "merge_base_ci" "parent" "title" "body" "comment_body"))))
                    (when (vectorp jobs) (setq text (append text jobs nil)))
                    (and (cl-every #'stringp text)
                         (<= (cl-loop for value in text
                                      sum (string-bytes (encode-coding-string value 'utf-8-unix)))
                             (* 64 1024)))))))))

(defun niwa-dispatcher--read-entry (path)
  "Read a schema-1 gateway entry at PATH, or return nil for invalid input."
  (when (and (not (file-symlink-p path)) (file-regular-p path))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally path nil 0 (1+ niwa-dispatcher--entry-byte-limit))
      (when (<= (buffer-size) niwa-dispatcher--entry-byte-limit)
        (let* ((entry (condition-case nil
                          (json-parse-buffer)
                        (json-error nil)))
               (at (and (hash-table-p entry) (gethash "published_at" entry))))
          (when (and (hash-table-p entry)
                     (progn (skip-chars-forward " \t\r\n") (eobp))
                     (eq 1 (gethash "schema" entry))
                     (equal (file-name-base path) (gethash "id" entry))
                     (stringp (gethash "thread" entry))
                     (not (equal "" (gethash "thread" entry)))
                     (niwa-dispatcher--utc-nanoseconds at)
                     (vectorp (gethash "kinds" entry))
                     (niwa-dispatcher--entry-within-limits-p entry))
            entry))))))

(defun niwa-dispatcher--mentions-p (mentions handle &optional source)
  "Return non-nil if MENTIONS includes the assignment HANDLE for SOURCE."
  (when-let* ((kind (niwa-forge-instance-kind (or source "github"))))
    (niwa-forge-mentions-p kind mentions handle)))

(defun niwa-dispatcher-entry-binding-p (entry binding)
  "Return non-nil when gateway ENTRY belongs to approved BINDING.
GitLab URLs are generated by the gateway from its polling source, not read
from an API payload.  Use them only as evidence, never as destinations."
  (let ((source (gethash "source" entry)))
    (and binding (equal source (car binding))
         (or (equal binding niwa-forge-github-binding)
             (let* ((repo (gethash "repo" entry)) (thread (gethash "thread" entry))
                    (url (gethash "url" entry)) (prefix (concat source ":" repo "/"))
                    (case-fold-search nil))
               (when (and (niwa-forge-repository-p 'gitlab repo) (stringp thread)
                          (string-prefix-p prefix thread) (stringp url))
                 (let ((path (substring thread (length prefix))))
                   (and (string-match-p "\\`\\(?:merge_requests\\|issues\\)/[1-9][0-9]*\\'" path)
                        (string-match-p (concat "\\`" (regexp-quote (concat (nth 2 binding) "/" repo "/-/" path))
                                                "\\(?:#note_[1-9][0-9]*\\)?\\'") url)))))))))

(defun niwa-dispatcher--mandate-binding (mandate)
  "Return MANDATE's binding, accounting for the legacy GitHub wire shape."
  (if (plist-member mandate :forge-binding) (plist-get mandate :forge-binding)
    (and (equal (plist-get mandate :source) "github") niwa-forge-github-binding)))

(defun niwa-dispatcher--addressed-p (entry assignments)
  "Return non-nil if ENTRY mentions any ASSIGNMENTS handle for its source."
  (let ((source (gethash "source" entry)) (mentions (gethash "mentions" entry)))
    (seq-some (lambda (pair)
                (let ((mandate (cdr pair)))
                  (and (niwa-dispatcher-entry-binding-p entry (niwa-dispatcher--mandate-binding mandate))
                       (niwa-dispatcher--mentions-p mentions (plist-get mandate :handle) source))))
              assignments)))

(defun niwa-dispatcher--suggestible-p (entry assignments)
  "Return non-nil if ENTRY can be kept for review under ASSIGNMENTS."
  (or (not (seq-contains-p (gethash "kinds" entry) "comment"))
      (niwa-dispatcher--addressed-p entry assignments)))

(defun niwa-dispatcher--sender-listed-p (source id mandate)
  "Return non-nil if SOURCE's positive numeric author ID is listed on MANDATE."
  (when (and (integerp id) (> id 0) (equal source (plist-get mandate :source)))
    (let ((id (number-to-string id))
          (senders (plist-get mandate :senders)))
      (or (seq-contains-p senders id)
          (and (niwa-forge-source-p niwa-forge-default-kind source) (equal id niwa-dispatcher--github-dependabot-id)
               (seq-contains-p senders "dependabot"))
          (and (seq-contains-p senders "owner")
               (boundp 'niwa-workspace-schedule-owner-author-ids)
               (equal id (cdr (assoc source (default-value 'niwa-workspace-schedule-owner-author-ids)))))))))

(defun niwa-dispatcher-match-entry (entry assignments)
  "Classify ENTRY against ASSIGNMENTS, without writing records.
Return assignment keys in `:matches' (would trigger) and `:context' (would not).
Use the alist from `niwa-workspace-schedule-event-assignments'
as ASSIGNMENTS."
  (let* ((source (gethash "source" entry))
         (binding (niwa-forge-instance-binding source))
         (repo (gethash "repo" entry))
         (kinds (gethash "kinds" entry))
         (comment (seq-contains-p kinds "comment"))
         (mentions (gethash "mentions" entry))
         (author (gethash "author" entry))
         (id (and (hash-table-p author) (gethash "id" author)))
         matches context)
    (when (and (niwa-dispatcher-entry-binding-p entry binding) (integerp id) (> id 0)
               (not (seq-contains-p kinds "pr_closed")))
      (pcase-dolist (`(,key . ,mandate) assignments)
        (let ((approved-kinds (plist-get mandate :kinds)))
          (when (and (equal binding (niwa-dispatcher--mandate-binding mandate))
                     (or (not (plist-get mandate :signed-thread))
                         (equal (plist-get mandate :signed-thread) (gethash "thread" entry)))
                     (seq-contains-p (plist-get mandate :repositories) repo)
                     (niwa-dispatcher--sender-listed-p source id mandate))
            (cond
             ((not comment)
              (when (seq-some (lambda (kind) (seq-contains-p approved-kinds kind)) kinds)
                (push key matches)))
             ((and (seq-contains-p approved-kinds "comment") (vectorp mentions))
              (if (niwa-dispatcher--mentions-p mentions (plist-get mandate :handle) source)
                  (when (eq (gethash "edited" author) :false)
                    (push key matches))
                (push key context))))))))
    (list :matches (nreverse matches) :context (nreverse context))))

(defun niwa-dispatcher--seen-entry-p (record id)
  "Return non-nil if ID is already in RECORD."
  (let ((has-id (lambda (entry) (equal (gethash "id" entry) id))))
    (or (assoc id (plist-get record :consumed))
        (seq-some has-id (plist-get record :unassigned))
        (seq-some (lambda (section)
                    (or (seq-some has-id (plist-get (cdr section) :waiting))
                        (seq-some has-id (plist-get (cdr section) :context))))
                  (plist-get record :assignments)))))

(defun niwa-dispatcher--add-to-section (record key field entry)
  "Append ENTRY to FIELD of assignment KEY in RECORD."
  (let* ((sections (plist-get record :assignments))
         (section (cdr (assoc key sections)))
         (entries (plist-get section field))
         (id (gethash "id" entry)))
    (unless (seq-some (lambda (item) (equal (gethash "id" item) id)) entries)
      (setf (alist-get key sections nil nil #'equal)
            (plist-put section field (append entries (list entry)))))
    (plist-put record :assignments sections)))

(defun niwa-dispatcher--context-keys (record routes)
  "Restrict ROUTES' context keys to RECORD's existing assignments."
  (seq-filter (lambda (key)
                (or (assoc key (plist-get record :assignments))
                    (equal key (plist-get (plist-get record :run) :assignment))))
              (plist-get routes :context)))

(defun niwa-dispatcher--place-entry (record entry routes)
  "Keep ENTRY as context or waiting in RECORD according to ROUTES."
  (let ((matches (plist-get routes :matches)))
    (dolist (key (niwa-dispatcher--context-keys record routes))
      (setq record (niwa-dispatcher--add-to-section record key :context entry)))
    (if (length= matches 1)
        (niwa-dispatcher--add-to-section record (car matches) :waiting entry)
      record)))

(defun niwa-dispatcher--route-entry (record entry assignments)
  "Route ENTRY to waiting, context or unassigned in RECORD using ASSIGNMENTS."
  (let ((routes (niwa-dispatcher-match-entry entry assignments)))
    (setq record (niwa-dispatcher--place-entry record entry routes))
    (cond
     ((length= (plist-get routes :matches) 1) record)
     ((niwa-dispatcher--suggestible-p entry assignments)
      (unless (seq-some (lambda (item) (equal (gethash "id" item) (gethash "id" entry)))
                        (plist-get record :unassigned))
        (setq record (plist-put record :unassigned (append (plist-get record :unassigned) (list entry)))))
      record)
     (t (niwa-dispatcher--consume-entries record (list entry))))))

(defun niwa-dispatcher--consume-entries (record entries)
  "Keep only the dedupe information from ENTRIES in RECORD."
  (let ((consumed (plist-get record :consumed)))
    (dolist (entry entries)
      (setf (alist-get (gethash "id" entry) consumed nil nil #'equal)
            (gethash "published_at" entry)))
    (plist-put record :consumed consumed)))

(defun niwa-dispatcher--retire-hold-cause (record root key)
  "Keep a durable removal of ROOT's hold notice KEY in RECORD."
  (let ((cause (cons root key)))
    (cl-pushnew cause (plist-get record :pending-close-causes) :test #'equal)
    (setf (plist-get record :close-causes) (remove cause (plist-get record :close-causes))))
  record)

(defun niwa-dispatcher--entry-in-mandate-p (entry field assignment)
  "Return whether ENTRY fits FIELD (`:waiting' or `:context') under ASSIGNMENT."
  (plist-get (niwa-dispatcher-match-entry entry (and assignment (list assignment)))
             (if (eq field :waiting) :matches :context)))

(defun niwa-dispatcher--rematch-waiting (record assignments)
  "Re-route RECORD's waiting and context entries no longer allowed by ASSIGNMENTS."
  ;; Settlement still owns the entries of a live run, even if its card is gone.
  (let ((running-key (plist-get (plist-get record :run) :assignment)) withdrawn)
    (dolist (pair (plist-get record :assignments))
      (unless (equal (car pair) running-key)
        (let* ((section (cdr pair))
               (assignment (assoc (car pair) assignments))
               (publication (plist-get section :publication))
               (proposal (plist-get section :proposal)))
          (dolist (field '(:waiting :context))
            (when-let* ((entries (plist-get section field)))
              (setf (plist-get section field)
                    (seq-filter (lambda (entry)
                                  (or (niwa-dispatcher--entry-in-mandate-p entry field assignment)
                                      (progn (push entry withdrawn) nil)))
                                entries))))
          (unless assignment
            (when-let* ((cause (plist-get (plist-get section :hold) :key)))
              (setq record (niwa-dispatcher--retire-hold-cause record (caar pair) cause)))
            (when (and (plist-get section :checkout) (not (or proposal (plist-get publication :pending))))
              (cl-pushnew (car pair) (plist-get record :pending-checkouts) :test #'equal))
            (setf (alist-get (car pair) (plist-get record :assignments) nil 'remove #'equal)
                  (when (or proposal (plist-get publication :pending))
                    (list :publication publication :proposal proposal :checkout (plist-get section :checkout))))))))
    (dolist (entry (nreverse withdrawn))
      (setq record (niwa-dispatcher--route-entry record entry assignments))))
  record)

(defun niwa-dispatcher--suggestion-workspace (entry assignments)
  "Choose a workspace for ENTRY from the host map or ASSIGNMENTS."
  (let ((source (gethash "source" entry)))
    (when (niwa-dispatcher-entry-binding-p entry (niwa-forge-instance-binding source))
      (let* ((repo (gethash "repo" entry))
           (explicit (cdr (assoc (cons source repo) (default-value 'niwa-dispatcher-suggestion-workspaces))))
           (roots (delete-dups
                   (cl-loop for ((root . _) . mandate) in assignments
                            when (and (equal (plist-get mandate :source) (gethash "source" entry))
                                      (seq-contains-p (plist-get mandate :repositories) repo))
                            collect root))))
      (or (and (stringp explicit) (file-name-absolute-p explicit) explicit)
          (and (not (cdr roots)) (car roots)))))))

(defun niwa-dispatcher--rematch-unassigned (record assignments)
  "Re-route RECORD's unassigned entries against ASSIGNMENTS.
Return (RECORD . CONFLICT-KEYS), with keys of every conflicting card."
  (let (unassigned conflicts)
    (dolist (entry (plist-get record :unassigned))
      (let* ((routes (niwa-dispatcher-match-entry entry assignments))
             (matches (plist-get routes :matches)))
        (setq record (niwa-dispatcher--place-entry record entry routes))
        (unless (length= matches 1)
          (if (niwa-dispatcher--suggestible-p entry assignments)
              (progn
                (push entry unassigned)
                (dolist (key matches) (cl-pushnew key conflicts :test #'equal)))
            (setq record (niwa-dispatcher--consume-entries record (list entry)))))))
    (cons (plist-put record :unassigned (nreverse unassigned))
          (seq-filter (lambda (key) (member key conflicts)) (mapcar #'car assignments)))))

(defun niwa-dispatcher--direct-request-p (entry assignments)
  "Return non-nil if ENTRY is a fresh mention from a listed sender.
Only ASSIGNMENTS' source, handles and senders matter for reporting."
  (let ((source (gethash "source" entry))
        (author (gethash "author" entry)))
    (and (seq-contains-p (gethash "kinds" entry) "comment")
         (hash-table-p author) (eq (gethash "edited" author) :false)
         (niwa-dispatcher--addressed-p entry assignments)
         (seq-some (lambda (pair)
                     (niwa-dispatcher--sender-listed-p source (gethash "id" author) (cdr pair)))
                   assignments))))

(defun niwa-dispatcher--routing-notice (record assignments conflicts)
  "Describe RECORD's notice given ASSIGNMENTS and CONFLICTS."
  (when-let* ((entry (car (plist-get record :unassigned))))
    (let* ((direct (unless conflicts
                     (seq-find (lambda (item) (niwa-dispatcher--direct-request-p item assignments))
                               (reverse (plist-get record :unassigned)))))
           (root (or (caar conflicts) (niwa-dispatcher--suggestion-workspace entry assignments)))
           (thread (plist-get record :thread)))
      (append (list (file-name-as-directory (or root (niwa-dispatcher-directory)))
                    (cond (conflicts 'conflict) (direct 'direct-request) (t 'suggestion))
                    (truncate-string-to-width (replace-regexp-in-string "[[:cntrl:]]" " " thread) 200)
                    (unless conflicts (if root '(:start t :dismiss t) '(:host-only t)))
                    conflicts (and direct (gethash "id" direct)))
              (when conflicts
                (list (delete-dups (mapcar (lambda (key) (file-name-as-directory (car key)))
                                          conflicts))))))))

(defun niwa-dispatcher--assignment-label (key)
  "Return the name and ID of the assignment designated by KEY."
  (pcase-let* ((`(,root . ,id) key)
               (workspace (niwa-workspace-schedule-workspace root))
               (name (plist-get (niwa-workspace-schedule-get workspace id) :name)))
    (format "%s (%s/%s)" (or name "Assignment")
            (file-name-nondirectory (directory-file-name root)) id)))

(defun niwa-dispatcher--routing-causes (spec key)
  "Return the workspace and receipt KEY pairs for routing SPEC."
  (mapcar (lambda (root) (cons root key)) (or (nth 6 spec) (list (car spec)))))

(defun niwa-dispatcher--set-routing-notice (record spec key)
  "Update RECORD to notice SPEC with fresh KEY, retiring the previous cause."
  (let ((old (plist-get record :routing-notice)))
    (unless (equal (plist-get old :spec) spec)
      (when old
        (dolist (cause (niwa-dispatcher--routing-causes (plist-get old :spec) (plist-get old :key)))
          (push cause (plist-get record :pending-close-causes))
          (setf (plist-get record :close-causes) (remove cause (plist-get record :close-causes)))))
      (setf (plist-get record :routing-notice) (and spec (list :spec spec :key key :pending t)))
      (when spec
        (setf (plist-get record :close-causes)
              (append (niwa-dispatcher--routing-causes spec key) (plist-get record :close-causes)))))
    record))

(defun niwa-dispatcher--publish-conflict (label thread key conflicts roots)
  "Publish the conflict LABEL for THREAD under KEY, with CONFLICTS scoped to ROOTS."
  (let* ((labels (mapcar (lambda (card) (cons (file-name-as-directory (car card))
                                            (niwa-dispatcher--assignment-label card))) conflicts))
         (prefix (format "Assignment conflict on %s: " label))
         (primary (car roots)))
    ;; Durably publish every workspace view before the host's one push.
    (dolist (root (append (cdr roots) (list primary)))
      (let* ((cards (seq-filter (lambda (item) (equal (car item) root)) labels))
             (local (concat prefix (mapconcat #'cdr cards "; "))))
        (if (equal root primary)
            (niwa-notice-store-add root 'conflict (concat prefix (mapconcat #'cdr labels "; ")) key
                                   :thread thread :action (list :workspace-text local) :push t)
          (niwa-notice-store-add root 'conflict local key :thread thread
                                 :action '(:workspace-only t)))))))

(defun niwa-dispatcher--publish-routing-notice (record lock)
  "Publish RECORD's committed routing cause and acknowledge it under LOCK."
  (let ((notice (plist-get record :routing-notice))
        (thread (plist-get record :thread)))
    (when (plist-get notice :pending)
      (pcase-let* ((spec (plist-get notice :spec))
                   (`(,root ,kind ,label ,action ,conflicts . ,_) spec)
                   (key (plist-get notice :key)))
        (if (eq kind 'conflict)
            (niwa-dispatcher--publish-conflict label thread key conflicts (or (nth 6 spec) (list root)))
          (let ((direct (eq kind 'direct-request)))
            (niwa-notice-store-add root kind (format (if direct "Direct request: %s" "Unassigned event: %s") label)
                                   key :thread thread :action action :push direct))))
      (niwa-dispatcher--commit-record
       thread (lambda (current)
                (setf (plist-get (plist-get current :routing-notice) :pending) nil)
                current)
       nil lock))))

(defun niwa-dispatcher--end-if-idle (record now)
  "End RECORD at NOW if idle and closed or at least 30 days inactive."
  (if (or (plist-get record :ended-at)
          (null record)
          (plist-get record :run)
          (plist-get record :proposal-outbox)
          (plist-get record :support-pause-outbox)
          (seq-some (lambda (pair) (or (plist-get (cdr pair) :waiting)
                                      (plist-get (cdr pair) :proposal)
                                      (plist-get (plist-get (cdr pair) :publication) :pending)))
                    (plist-get record :assignments))
          (not (or (eq (plist-get record :state) 'closed)
                   (when-let* ((last (niwa-dispatcher--utc-nanoseconds
                                      (plist-get record :last-entry-at))))
                     (<= last (* (- now (* 30 86400)) 1000000000))))))
      record
    (setq record (niwa-dispatcher--consume-entries record (plist-get record :unassigned)))
    (dolist (pair (plist-get record :assignments))
      (when (plist-get (cdr pair) :checkout)
        (cl-pushnew (car pair) (plist-get record :pending-checkouts) :test #'equal))
      (setq record (niwa-dispatcher--consume-entries record (plist-get (cdr pair) :context))))
    (list :version 1 :thread (plist-get record :thread) :state (plist-get record :state)
          :state-at (plist-get record :state-at) :last-entry-at (plist-get record :last-entry-at)
          :ended-at now
          :consumed (plist-get record :consumed)
          :pending-checkouts (plist-get record :pending-checkouts)
          :pending-close-causes (append (plist-get record :close-causes)
                                        (plist-get record :pending-close-causes)))))

(defun niwa-dispatcher--clear-closed-causes (record lock)
  "Remove RECORD's committed closure causes from the notice store under LOCK."
  (when-let* ((causes (plist-get record :pending-close-causes)))
    ;; A crash after removal retries the same idempotency keys on the next scan.
    (dolist (cause causes)
      (niwa-notice-store-remove-cause (car cause) (cdr cause)))
    (niwa-dispatcher--commit-record
     (plist-get record :thread)
     (lambda (current)
       (when current
         (plist-put current :pending-close-causes
                    (seq-remove (lambda (cause) (member cause causes))
                                (plist-get current :pending-close-causes)))))
     t lock)))

(defun niwa-dispatcher-suggestion-entries (record notice cause action)
  "Return RECORD's unassigned entries if NOTICE and CAUSE still offer ACTION."
  (let* ((current (plist-get record :routing-notice))
         (spec (plist-get current :spec)))
    (unless (and (plist-get (nth 3 spec) action)
                 (equal (car spec) (plist-get notice :workspace))
                 (equal (plist-get current :key) (plist-get cause :key))
                 (plist-get record :unassigned))
      (user-error "Suggestion is no longer available"))
    (plist-get record :unassigned)))

(defun niwa-dispatcher--remove-suggestion (notice cause action &optional expected-ids)
  "Consume NOTICE's CAUSE for ACTION if it still represents EXPECTED-IDS.
When EXPECTED-IDS is nil, consume all current unassigned entries."
  (let* ((thread (plist-get notice :thread))
         (directory (niwa-dispatcher-directory)))
    (unless (and directory (stringp thread))
      (user-error "Suggestion is no longer available"))
    (niwa-session-control-fs-call-with-locks
     (list directory)
     (lambda (lock)
       (let ((saved
              (niwa-dispatcher--commit-record
               thread
               (lambda (record)
                 (let ((entries (niwa-dispatcher-suggestion-entries record notice cause action)))
                   (when (and expected-ids
                              (not (equal expected-ids (mapcar (lambda (entry) (gethash "id" entry)) entries))))
                     (user-error "The suggestion changed during setup; start it again"))
                   (setq record (niwa-dispatcher--consume-entries record entries))
                   (niwa-dispatcher--set-routing-notice (plist-put record :unassigned nil) nil nil)))
               nil lock)))
         ;; A committed Start must still open its saved session if notice removal fails.
         (if (eq action :start)
             (condition-case err
                 (niwa-dispatcher--clear-closed-causes saved lock)
               (error (niwa-diagnostic-message (plist-get notice :workspace)
                                               "Event notice cleanup failed: %s"
                                               (error-message-string err))))
           (niwa-dispatcher--clear-closed-causes saved lock)))))))

(defun niwa-dispatcher-dismiss-suggestion (notice cause)
  "Dismiss the unassigned entries represented by owner NOTICE and CAUSE."
  (niwa-dispatcher--remove-suggestion notice cause :dismiss))

(defun niwa-dispatcher--age-record (record cutoff now)
  "Age RECORD's receipts at NOW using the pre-drain CUTOFF, if known."
  (let ((ended (plist-get record :ended-at))
        (receipts (plist-get record :consumed)))
    (cond
     ((or (not record) (not cutoff)) record)
     ((and ended (< now (+ ended (* 7 86400)))) record)
     ((and (not ended) (<= (length receipts) 500)) record)
     (t
      (let (acknowledged protected)
        (dolist (receipt receipts)
          (let ((published (niwa-dispatcher--utc-nanoseconds (cdr receipt))))
            (if (and published (< published cutoff))
                (push (cons published receipt) acknowledged)
              (push receipt protected))))
        (if ended
            (when (or protected (plist-get record :pending-close-causes)
                      (plist-get record :pending-checkouts))
              (plist-put record :consumed (nreverse protected)))
          (let ((room (max 0 (- 500 (length protected)))))
            (if (<= (length acknowledged) room)
                record
              (plist-put record :consumed
                         (append (nreverse protected)
                                 (mapcar #'cdr (take room (sort acknowledged :key #'car :reverse t)))))))))))))

(defun niwa-dispatcher--retire-checkouts (record lock)
  "Retire RECORD's committed checkout keys under LOCK before acknowledging them."
  (let ((thread (plist-get record :thread)))
    (pcase-dolist (`(,root . ,id) (plist-get record :pending-checkouts))
      (condition-case err
          (progn
            (niwa-propose-checkout-retire root thread nil id)
            (niwa-dispatcher--commit-record
             thread (lambda (current)
                      (plist-put current :pending-checkouts
                                 (remove (cons root id) (plist-get current :pending-checkouts))))
             nil lock))
        (error (niwa-diagnostic-message root "Dispatcher checkout cleanup failed: %s"
                                        (error-message-string err)))))))

(defun niwa-dispatcher--maintain-records (get-assignments cutoff)
  "Reconcile records using assignments from GET-ASSIGNMENTS and the CUTOFF."
  (let ((now (niwa-schedule-now)))
    (niwa-dispatcher-map-records
     (lambda (record)
       (let* ((thread (plist-get record :thread))
              (key (concat "routing:" (secure-hash 'sha256
                                                   (format "%s:%s:%s" thread (current-time)
                                                           (make-temp-name "niwa-routing-")))))
              (maintain
               (lambda (current)
                 (when (or (plist-get current :assignments) (plist-get current :unassigned))
                   (let ((assignments (funcall get-assignments)))
                     (setq current (niwa-dispatcher--rematch-waiting current assignments))
                     (when (and (plist-get current :unassigned) (eq (plist-get current :state) 'open))
                       (pcase-let ((`(,routed . ,conflicts)
                                    (niwa-dispatcher--rematch-unassigned current assignments)))
                         (setq current (niwa-dispatcher--set-routing-notice
                                        routed (niwa-dispatcher--routing-notice routed assignments conflicts)
                                        key))))))
                 (when (and (plist-get current :routing-notice) (not (plist-get current :unassigned)))
                   (setq current (niwa-dispatcher--set-routing-notice current nil nil)))
                 (niwa-dispatcher--age-record (niwa-dispatcher--end-if-idle current now) cutoff now))))
         (when (or (plist-get record :proposal-outbox)
                   (seq-some (lambda (pair) (plist-get (cdr pair) :proposal)) (plist-get record :assignments)))
           (niwa-propose-assignment-maintain record (funcall get-assignments)))
         (when (or (plist-get record :pending-close-causes)
                   (plist-get record :pending-checkouts)
                   (plist-get (plist-get record :routing-notice) :pending)
                   (not (equal record (funcall maintain (copy-tree record)))))
           (niwa-session-control-fs-call-with-locks
            (list (niwa-dispatcher-directory))
            (lambda (lock)
              ;; Commit before publishing; replay after a crash uses the same key.
              (let ((saved (niwa-dispatcher--commit-record thread maintain t lock)))
                (niwa-dispatcher--retire-checkouts saved lock)
                (niwa-dispatcher--publish-routing-notice saved lock)
                (niwa-dispatcher--clear-closed-causes saved lock))))))))))

(defun niwa-dispatcher--store-entry (entry assignments)
  "Store untrusted gateway ENTRY in its thread's record using ASSIGNMENTS."
  (let ((thread (gethash "thread" entry))
        (id (gethash "id" entry))
        (at (gethash "published_at" entry))
        (kinds (gethash "kinds" entry)))
    (niwa-dispatcher--commit-record
     thread
     (lambda (record)
       (let* ((closed (seq-contains-p kinds "pr_closed"))
              (suggestible (or closed (niwa-dispatcher--suggestible-p entry assignments)))
              (context (and (not suggestible) (eq (plist-get record :state) 'open)
                            (niwa-dispatcher-match-entry entry assignments))))
         (if (or (niwa-dispatcher--seen-entry-p record id)
                 (not (or suggestible (niwa-dispatcher--context-keys record context))))
             record
           (setq record (plist-put (or record (list :version 1 :thread thread :state 'open)) :ended-at nil))
           (let* ((published (niwa-dispatcher--utc-nanoseconds at))
                  (last (niwa-dispatcher--utc-nanoseconds (plist-get record :last-entry-at)))
                  (state-time (niwa-dispatcher--utc-nanoseconds (plist-get record :state-at))))
             (when (or (not last) (> published last))
               (setq record (plist-put record :last-entry-at at)))
             (when (and (or closed (seq-contains-p kinds "pr_opened"))
                        (or (not state-time) (> published state-time)))
               (setf (plist-get record :state) (if closed 'closed 'open)
                     (plist-get record :state-at) at))
             (cond
              (closed (niwa-dispatcher--consume-entries record (list entry)))
              (context (niwa-dispatcher--place-entry record entry context))
              (t (niwa-dispatcher--route-entry record entry assignments)))))))
     t)))

(defun niwa-dispatcher--observe-author (entry binding)
  "Remember ENTRY's author display name under BINDING, not as authority."
  (when-let* ((author (gethash "author" entry))
              ((hash-table-p author))
              (id (gethash "id" author)) ((and (integerp id) (> id 0)))
              (name (gethash "login" author))
              ((and (stringp name) (<= 1 (length name) 255)
                    (string-match-p "\\`[-A-Za-z0-9_.]+\\(?:\\[bot\\]\\)?\\'" name))))
    (puthash (cons binding (number-to-string id)) name niwa-dispatcher--source-users)))

(defun niwa-dispatcher-author-login (source id)
  "Return the last observed login for SOURCE's account ID, if any."
  (gethash (cons (niwa-forge-instance-binding source) id) niwa-dispatcher--source-users))

(defun niwa-dispatcher--reject (claim inbox)
  "Move invalid CLAIM to INBOX's rejected directory without overwriting evidence."
  (let* ((directory (file-name-concat inbox "rejected"))
         (destination (file-name-concat directory (file-name-nondirectory claim))))
    (when (file-symlink-p directory)
      (error "Symlinked rejected directory"))
    (with-file-modes #o700
      (make-directory directory t))
    (when (or (file-exists-p destination) (file-symlink-p destination))
      (setq destination (make-temp-name (concat destination "."))))
    (rename-file claim destination)))

(defun niwa-dispatcher--poll-seconds (duration)
  "Return the seconds in a positive Go DURATION string, or nil if invalid."
  (when (stringp duration)
    (let ((units '(("h" . 3600) ("m" . 60) ("s" . 1) ("ms" . 0.001)
                   ("\u00b5s" . 0.000001) ("ns" . 0.000000001)))
          (pattern (rx (group (+ digit) (? "." (+ digit)))
                       (group (or "h" "ms" "m" "s" "\u00b5s" "ns"))))
          (pos 0) (total 0) (case-fold-search nil))
      (while (and (string-match pattern duration pos) (= (match-beginning 0) pos))
        (setq pos (match-end 0)
              total (+ total (* (string-to-number (match-string 1 duration))
                                (cdr (assoc (match-string 2 duration) units))))))
      (and (= pos (length duration)) (> total 0) total))))

(defun niwa-dispatcher--rejected-count (inbox)
  "Count rejected files in INBOX, or return nil if they cannot be listed."
  (let ((directory (file-name-concat inbox "rejected")))
    (unless (file-symlink-p directory)
      (condition-case nil
          (cl-count-if-not (lambda (entry) (eq t (file-attribute-type (cdr entry))))
                           (directory-files-and-attributes directory nil nil t))
        (file-missing 0)
        (file-error nil)))))

(defun niwa-dispatcher--gateway-status (inbox)
  "Return bounded lobby health facts from INBOX's gateway heartbeat."
  (let ((path (file-name-concat inbox "gateway.json"))
        (rejected (niwa-dispatcher--rejected-count inbox))
        (limit (* 1024 1024)))
    (append
     (condition-case nil
         (let ((attrs (file-attributes path)))
           (cond
            ((null attrs) (list :state "missing"))
            ((or (file-attribute-type attrs) (not (file-regular-p path))
                 (> (file-attribute-size attrs) limit)) (list :state "unreadable"))
            (t
             (with-temp-buffer
               (set-buffer-multibyte nil)
               (insert-file-contents-literally path nil 0 (1+ limit))
               (let* ((data (and (<= (buffer-size) limit) (json-parse-buffer)))
                      (schemas (and (hash-table-p data) (gethash "supported_schemas" data)))
                      (interval (and (hash-table-p data)
                                     (niwa-dispatcher--poll-seconds (gethash "poll_interval" data))))
                      (repos (and (hash-table-p data) (gethash "repositories" data)))
                      (poll (file-attribute-modification-time attrs)))
                 (skip-chars-forward " \t\r\n")
                 (cond
                  ((not (and (hash-table-p data) (eobp))) (list :state "unreadable"))
                  ((not (and (vectorp schemas) (seq-contains-p schemas 1)))
                   (list :state "unsupported"))
                  ((not interval) (list :state "unreadable"))
                  (t
                   (list :state (if (> (float-time (time-since poll)) (* 3 interval)) "down" "up")
                         :lastPoll (format-time-string "%FT%TZ" poll t)
                         :repositories (niwa-dispatcher--gateway-repositories repos)
                         :sources (niwa-dispatcher--gateway-sources (gethash "sources" data))))))))))
       ((file-error json-error) (list :state "unreadable")))
     (list :rejected rejected))))

(defun niwa-dispatcher--gateway-sources (sources)
  "Return bounded identity and credential status facts from SOURCES."
  (when (hash-table-p sources)
    (vconcat
     (cl-loop for name in (sort (hash-table-keys sources) #'string<)
              for facts = (gethash name sources)
              when (and (hash-table-p facts)
                        (string-match-p "\\`[a-z0-9][a-z0-9.-]*\\'" name))
              collect
              (let* ((kind (gethash "kind" facts))
                     (credential (gethash "credential" facts)))
                (list :name name :kind (and (member kind '("github" "gitlab")) kind)
                      :baseUrl (niwa-forge-canonical-base-url (gethash "base_url" facts))
                      :credential (when (hash-table-p credential)
                                    (niwa-dispatcher--credential-fact
                                     name "poll" (gethash "id" credential)
                                     (gethash "expires_at" credential)
                                     (gethash "status" credential)))))))))

(defun niwa-dispatcher--credential-fact (source role id date status)
  "Build the bounded lobby fact for SOURCE, ROLE, ID, DATE and STATUS."
  (list :instance source :role role
        :id (let ((id (if (and (integerp id) (> id 0)) (number-to-string id) id)))
              (when (and (stringp id) (string-match-p "\\`[A-Za-z0-9_.-]\\{1,100\\}\\'" id)) id))
        :expiresAt (if (and (stringp date) (niwa-dispatcher--utc-nanoseconds (concat date "T00:00:00Z")))
                       date "unknown")
        :status (when (stringp status)
                  (truncate-string-to-width (replace-regexp-in-string "[[:cntrl:]]" " " status) 120))))

(defun niwa-dispatcher--expiry-date-seconds (date)
  "Return the UTC start of expiry DATE, or nil if unknown."
  (when-let* ((stamp (niwa-dispatcher--utc-nanoseconds (concat date "T00:00:00Z"))))
    (/ stamp 1000000000)))

(defun niwa-dispatcher--expiry-notices (credentials directory)
  "Reconcile host-only expiry notices for CREDENTIALS in DIRECTORY."
  (when (and directory (or credentials (file-directory-p (niwa-notice-store-directory))))
    (let ((now (niwa-schedule-now)))
      (dolist (notice (niwa-notice-store-list directory))
        (dolist (cause (plist-get notice :causes))
          (when-let* ((old (plist-get (plist-get cause :action) :forge-expiry))
                      (expiry (niwa-dispatcher--expiry-date-seconds (plist-get old :expiresAt))))
            (when (or (<= expiry now)
                      (seq-some (lambda (fact)
                                  (and (plist-get fact :id)
                                       (equal (plist-get fact :instance) (plist-get old :instance))
                                       (equal (plist-get fact :role) (plist-get old :role))
                                       (not (equal (plist-get fact :id) (plist-get old :id)))))
                                credentials))
              (niwa-notice-store-remove-cause directory (plist-get cause :key))))))
      (dolist (fact credentials)
        (let ((id (plist-get fact :id)) (date (plist-get fact :expiresAt))
              (instance (plist-get fact :instance)))
          (when-let* ((expiry (niwa-dispatcher--expiry-date-seconds date))
                      ((and id (< now expiry) (<= expiry (+ now (* 14 86400))))))
            (niwa-notice-store-add
             directory 'notify (format "Forge credential for %s expires on %s." instance date)
             (format "forge-expiry:%s:%s:%s" instance id date)
             :action (list :host-only t :forge-expiry fact) :dedupe-text nil)))))))

(defun niwa-dispatcher-report-forge-setup (binding id reason message)
  "File a one-time owner-only setup MESSAGE for BINDING, account ID and REASON."
  (when (equal binding (niwa-forge-instance-binding (car binding)))
    (niwa-notice-store-add
     (or niwa-dispatcher-inbox-directory (niwa-notice-store-directory)) 'notify message
     (format "forge-setup:%s:%s:%s" (secure-hash 'sha256 (prin1-to-string binding)) id reason)
     :action '(:host-only t) :dedupe-text nil)))

(defun niwa-dispatcher-report-forge-expiry (binding role id date &optional status)
  "Report non-secret credential expiry facts for approved BINDING.
ROLE identifies the credential slot; ID is a non-secret stable identity.
DATE is UTC YYYY-MM-DD or unknown.  STATUS is an optional safe summary."
  (when (and (equal (cadr binding) "gitlab")
             (equal binding (niwa-forge-instance-binding (car binding))))
    (setf (alist-get (cons binding role) niwa-dispatcher--expiry-reports nil nil #'equal)
          (niwa-dispatcher--credential-fact (car binding) role id date status))
    (niwa-dispatcher--update-lobby-snapshot niwa-dispatcher-inbox-directory)))

(defun niwa-dispatcher-forge-binding-problem (source binding &optional gateway)
  "Explain why SOURCE cannot use approved BINDING, using GATEWAY facts if supplied."
  (let* ((local (niwa-forge-instance-binding source))
         (status (or gateway (and niwa-dispatcher-inbox-directory
                                  (niwa-dispatcher--gateway-status niwa-dispatcher-inbox-directory))))
         (advertised (seq-find (lambda (item) (equal source (plist-get item :name)))
                               (plist-get status :sources))))
    (cond ((null binding) "Forge instance binding missing; approve the assignment again")
          ((not (equal local binding)) "Forge instance configuration changed; approve the assignment again")
          ((and advertised (not (equal local (list source (plist-get advertised :kind)
                                                    (plist-get advertised :baseUrl)))))
           "Gateway advertises a different forge instance; check its configuration and approve the assignment again"))))

(defun niwa-dispatcher--pause-forge-mandates (assignments gateway)
  "Pause ASSIGNMENTS with changed or missing bindings in GATEWAY's scan."
  (pcase-dolist (`((,root . ,id) . ,event) assignments)
    (when-let* ((reason (niwa-dispatcher-forge-binding-problem
                         (plist-get event :source) (niwa-dispatcher--mandate-binding event) gateway))
                (workspace (niwa-workspace-schedule-workspace root))
                (schedule (niwa-workspace-schedule-get workspace id))
                ((eq (plist-get schedule :status) 'active)))
      (niwa-workspace-schedule-update
       workspace id
       (lambda (current)
         (when (equal current schedule)
           (when (plist-get current :signed-mandate)
             (ignore-errors (niwa-signed-assignment-control current "mandate-pause")))
           ;; Commit the replay-safe notice first; an interrupted pause retries it.
           (niwa-notice-store-add
            root 'summary (format "Assignment %s (%s) paused: %s" (plist-get current :name) id reason)
            (format "forge-binding:%s:%s" id (secure-hash 'sha256 (prin1-to-string current)))
            :dedupe-text nil)
           (setq current (plist-put current :status 'paused))
           (setq current (plist-put current :pause-reason 'forge-binding)))
         current)))))

(defun niwa-dispatcher--gateway-repositories (repos)
  "Project REPOS into display facts ordered by instance-qualified key."
  (vconcat
   (when (hash-table-p repos)
     (let ((case-fold-search nil))
       (cl-loop for repo in (sort (hash-table-keys repos) #'string<)
                for facts = (gethash repo repos)
                when (and (hash-table-p facts)
                          (string-match-p
                           "\\`[a-z0-9][a-z0-9.-]*:[-A-Za-z0-9_.]+\\(?:/[-A-Za-z0-9_.]+\\)+\\'" repo))
                collect (list :repo repo
                              :lastSuccess (let ((value (gethash "last_success" facts)))
                                             (and (stringp value) value))
                              :lastError (let ((value (gethash "last_error" facts)))
                                           (and (stringp value) value))
                              :rateRemaining (let ((value (gethash "rate_remaining" facts)))
                                               (and (natnump value) value))))))))

(defun niwa-dispatcher--thread-counts ()
  "Return a vector of counts keyed by assignment."
  (let ((counts (make-hash-table :test #'equal)))
    (cl-flet ((bump (key field)
                (let ((row (or (gethash key counts)
                               (list :id (cdr key) :waiting 0 :running 0 :held 0))))
                  (cl-incf (plist-get row field))
                  (puthash key row counts))))
      (niwa-dispatcher-map-records
       (lambda (record)
         (unless (plist-get record :ended-at)
           (let* ((sections (plist-get record :assignments))
                  (run (plist-get record :run))
                  (running (when (memq (plist-get run :state) '(starting running))
                             (plist-get run :assignment))))
             (when (and running (not (plist-get (cdr (assoc running sections)) :hold)))
               (bump running :running))
             (pcase-dolist (`(,key . ,section) sections)
               (cond ((plist-get section :hold) (bump key :held))
                     ((and (not (equal key running)) (plist-get section :waiting))
                      (bump key :waiting)))))))))
    (vconcat (cl-loop for key in (sort (hash-table-keys counts)
                                       (lambda (a b) (if (equal (car a) (car b))
                                                         (string< (cdr a) (cdr b))
                                                       (string< (car a) (car b)))))
                      collect (cons key (gethash key counts))))))

(defun niwa-dispatcher--update-lobby-snapshot (inbox)
  "Publish the completed poll's display snapshot for INBOX, if changed."
  (let* ((gateway (when inbox (niwa-dispatcher--gateway-status inbox)))
         (credentials
          (append (seq-keep (lambda (source)
                              (let ((name (plist-get source :name)))
                                (when (equal (list name (plist-get source :kind) (plist-get source :baseUrl))
                                             (niwa-forge-instance-binding name))
                                  (plist-get source :credential))))
                            (plist-get gateway :sources))
                  (cl-loop for ((binding . _) . fact) in niwa-dispatcher--expiry-reports
                           when (equal binding (niwa-forge-instance-binding (car binding))) collect fact)))
         (snapshot (when (or inbox credentials)
                     (list :gateway (append gateway (when credentials (list :credentials (vconcat credentials))))
                           :counts (and inbox (condition-case nil (niwa-dispatcher--thread-counts) (error nil)))))))
    (niwa-dispatcher--expiry-notices credentials (niwa-dispatcher-directory))
    (unless (equal snapshot niwa-dispatcher-lobby-snapshot)
      (setq niwa-dispatcher-lobby-snapshot snapshot)
      (run-hooks 'niwa-dispatcher-lobby-changed-hook))))

(defun niwa-dispatcher--summarize-waiting (key)
  "Store list-only summaries of waiting threads, using transition KEY."
  (let ((groups (seq-group-by #'caar (niwa-dispatcher--thread-counts))))
    (pcase-dolist (`(,root . ,rows) groups)
      (let ((items (cl-loop for ((nil . id) . row) in rows
                            for waiting = (plist-get row :waiting)
                            when (> waiting 0) collect (format "%s: %d" id waiting))))
        (when items
          (niwa-notice-store-add root 'summary
                                 (concat "Unattended enabled. Waiting threads by assignment: "
                                         (string-join items "; "))
                                 key :dedupe-text nil))))))

(defun niwa-dispatcher-observe-unattended (enabled)
  "Persist the host's effective unattended state ENABLED and summarize switch-ons."
  (require 'niwa-session-control-fs)
  (let* ((directory (niwa-dispatcher-directory))
         (path (file-name-concat directory "unattended"))
         (before (condition-case nil
                     (niwa-session-control-fs-read-file path nil 4)
                   (niwa-session-control-fs-absent nil)))
         (after (if enabled "on\n" "off\n")))
    (unless (equal before after)
      (when (and (equal before "off\n") (equal after "on\n"))
        ;; Keep the off marker until every notice is durable; retries reuse its key.
        (let ((attrs (or (file-attributes path) (error "Missing unattended state"))))
          (niwa-dispatcher--summarize-waiting
           (format "unattended:%s:%S:%S" path (file-attribute-inode-number attrs)
                   (file-attribute-modification-time attrs)))))
      (with-file-modes #o700 (make-directory directory t))
      (niwa-session-control-fs-write-file path after))
    (equal before "on\n")))

(defun niwa-dispatcher--lease (directory)
  "Try to acquire the dispatcher ownership lock in DIRECTORY."
  (require 'niwa-session-control-fs)
  (let ((path (file-name-concat directory "owner")))
    (condition-case err
        (progn
          (with-file-modes #o700 (make-directory path t))
          (niwa-session-control-fs-lock-session-open path .5))
      (file-error
       (unless (string-prefix-p "Control lock wait expired" (or (cadr err) ""))
         (niwa-diagnostic-message 'global "Dispatcher ownership unavailable: %s"
                                  (error-message-string err)))
       nil))))

(defun niwa-dispatcher--release-idle-leases ()
  "Release stopped dispatcher ownership when no run needs to settle."
  (when (and (eq niwa-dispatcher--started 'stopped) (not niwa-dispatcher--scanning))
    (dolist (pair niwa-dispatcher--leases)
      (when (condition-case err
                (or (not (process-live-p (cdr pair)))
                    (catch 'busy
                      (niwa-dispatcher-map-records
                       (lambda (record)
                         (when-let* ((run (plist-get record :run))
                                     ((equal (plist-get run :instance) niwa-dispatcher--instance)))
                           (throw 'busy nil)))
                       (car pair))
                      t))
              (error
               (niwa-diagnostic-message 'global "Dispatcher ownership retained: %s"
                                        (error-message-string err))
               nil))
        (setq niwa-dispatcher--leases (delq pair niwa-dispatcher--leases))
        (niwa-session-control-fs-lock-session-close (cdr pair))))))

(defun niwa-dispatcher-scan ()
  "Recover claims and drain the inbox only while owning its dispatcher store."
  (when-let* (((not niwa-dispatcher--scanning))
              ((not (eq niwa-dispatcher--started 'stopped)))
              (directory (niwa-dispatcher-directory)))
    (unwind-protect
        (let* ((niwa-dispatcher--scanning t)
               (current (alist-get directory niwa-dispatcher--leases nil nil #'equal))
               (lease (if (process-live-p current) current
                        (when current (niwa-session-control-fs-lock-session-close current))
                        (niwa-dispatcher--lease directory)))
               (retain (or (eq current lease) (eq niwa-dispatcher--started t)
                           (default-value 'niwa-dispatcher-unattended))))
          (when lease
            (when retain
              (unless niwa-dispatcher--instance
                (setq niwa-dispatcher--instance (make-temp-name (format "%s/" (current-time)))))
              (setf (alist-get directory niwa-dispatcher--leases nil nil #'equal) lease))
            (unwind-protect
                (unless (eq niwa-dispatcher--started 'stopped)
                  (niwa-dispatcher--scan-owned))
              ;; One-shot scans that cannot launch leave no background helper.
              (unless retain (niwa-session-control-fs-lock-session-close lease)))))
      (niwa-dispatcher--release-idle-leases))))

(defun niwa-dispatcher--scan-owned ()
  "Recover and reconcile dispatcher work while holding the origin lease."
  (let* ((inbox (expand-file-name niwa-dispatcher-inbox-directory "/"))
         (new (file-name-concat inbox "new"))
         (cur (file-name-concat inbox "cur"))
         (gateway (niwa-dispatcher--gateway-status inbox)))
    (condition-case err
        (niwa-dispatcher-map-records
         (lambda (record)
           (when (plist-get record :support-pause-outbox)
             (condition-case err
                 (niwa-dispatcher-reconcile-support-pause (plist-get record :thread))
               (error (niwa-diagnostic-message
                       'global "Dispatcher support pause recovery will retry (%s)" (car err)))))
           (when (or (plist-get record :run)
                     (seq-some (lambda (pair)
                                 (let ((hold (plist-get (cdr pair) :hold)))
                                   (and (consp hold) (plist-get hold :pending))))
                               (plist-get record :assignments)))
             (niwa-dispatcher-reconcile-run record))))
      (error (niwa-diagnostic-message 'global "Dispatcher run recovery will retry (%s)" (car err))))
    (when (file-directory-p inbox)
      (let ((default-directory (file-name-as-directory inbox))
            (cutoff (niwa-dispatcher--committed-through inbox))
            (assignments 'unread))
        (when (or (plist-get gateway :sources) (default-value 'niwa-forge-instances))
          (setq assignments (niwa-workspace-schedule-event-assignments))
          (niwa-dispatcher--pause-forge-mandates assignments gateway)
          (setq assignments
                (seq-remove (lambda (pair)
                              (let ((event (cdr pair)))
                                (niwa-dispatcher-forge-binding-problem
                                 (plist-get event :source) (niwa-dispatcher--mandate-binding event) gateway)))
                            assignments)))
        (when (or (file-symlink-p cur) (file-symlink-p new))
          (error "Symlinked dispatcher maildir"))
        (with-file-modes #o700
          (make-directory cur t))
        (dolist (directory (list cur new))
          (when (file-directory-p directory)
            (dolist (path (directory-files directory t "\\.json\\'"))
              (condition-case err
                  (let ((claim (file-name-concat cur (file-name-nondirectory path))))
                    (unless (equal directory cur)
                      (when (file-directory-p claim)
                        (error "Claim path is a directory"))
                      (rename-file path claim))
                    (if-let* ((entry (niwa-dispatcher--read-entry claim)))
                        (progn
                          (when (and (eq assignments 'unread)
                                     (not (seq-contains-p (gethash "kinds" entry) "pr_closed")))
                            (setq assignments (niwa-workspace-schedule-event-assignments)))
                          (let* ((source (gethash "source" entry))
                                 (binding (niwa-forge-instance-binding source)))
                            (if (and (niwa-dispatcher-entry-binding-p entry binding)
                                     (not (niwa-dispatcher-forge-binding-problem source binding gateway)))
                                (progn (niwa-dispatcher--observe-author entry binding)
                                       (niwa-dispatcher--store-entry entry assignments))
                              (niwa-dispatcher--reject claim inbox)))
                          (when (file-exists-p claim) (delete-file claim)))
                      (niwa-dispatcher--reject claim inbox)))
                (error (niwa-diagnostic-message
                        'global "Dispatcher claim %S left for retry (%s); check the inbox, record store or schedule inventory if it persists"
                        (replace-regexp-in-string "[[:cntrl:]]" "?" (file-name-base path))
                        (car err)))))))
        ;; Check new before cur: an overlapping scanner can move a file only that way.
        (when (and (file-directory-p new)
                   (null (directory-files new nil "\\.json\\'" t))
                   (null (directory-files cur nil "\\.json\\'" t)))
          (condition-case err
              (progn
                (niwa-dispatcher--maintain-records
                 (lambda ()
                   (when (eq assignments 'unread)
                     (setq assignments (niwa-workspace-schedule-event-assignments)))
                   assignments)
                 cutoff)
                (when (and (default-value 'niwa-dispatcher-unattended) (eq assignments 'unread))
                  (setq assignments (niwa-workspace-schedule-event-assignments)))
                (let ((enabled (niwa-dispatcher-unattended-p
                                (unless (eq assignments 'unread)
                                  (delete-dups (mapcar #'caar assignments))))))
                  (niwa-dispatcher-observe-unattended enabled)
                  (when enabled (niwa-dispatcher-start-runs assignments))))
            (error (niwa-diagnostic-message
                    'global "Dispatcher record maintenance will retry (%s)" (car err)))))))
    (niwa-dispatcher--update-lobby-snapshot inbox)))

(defun niwa-dispatcher-start ()
  "Recover the configured inbox and start its independent 30-second poll."
  (setq niwa-dispatcher--started t)
  (cancel-function-timers #'niwa-dispatcher-scan)
  (cancel-function-timers #'niwa-propose-reconcile-startup)
  (when (seq-some (lambda (name)
                    (let ((instance (niwa-forge-instance name)))
                      (or (plist-get instance :agent-login) (plist-get instance :owner-credential))))
                  (cons "github" (mapcar #'car (default-value 'niwa-forge-instances))))
    (run-with-idle-timer 0 nil #'niwa-propose-reconcile-startup))
  (if niwa-dispatcher-inbox-directory
      (progn (run-at-time 30 30 #'niwa-dispatcher-scan)
             (niwa-dispatcher-scan))
    (niwa-dispatcher--update-lobby-snapshot nil)))

(defun niwa-dispatcher-stop ()
  "Stop dispatcher polling, retaining ownership for in-flight reports."
  (setq niwa-dispatcher--started
        (when (or niwa-dispatcher-inbox-directory niwa-dispatcher--leases
                  niwa-dispatcher--scanning)
          'stopped))
  (cancel-function-timers #'niwa-propose-reconcile-startup)
  (cancel-function-timers #'niwa-dispatcher-scan)
  (niwa-dispatcher--release-idle-leases))

(with-eval-after-load 'niwa-notice-actions
  (niwa-notice-register-action 'start #'niwa-dispatcher-start-suggestion)
  (niwa-notice-register-action 'start-acp
                               (lambda (notice cause) (niwa-dispatcher-start-suggestion notice cause 'acp))
                               #'niwa-dispatcher-suggestion-acp-p)
  (niwa-notice-register-action 'start-gptel
                               (lambda (notice cause) (niwa-dispatcher-start-suggestion notice cause t))
                               (lambda (_) (niwa-dispatcher-default-acp-p)))
  (niwa-notice-register-action 'dismiss #'niwa-dispatcher-dismiss-suggestion)
  (niwa-notice-register-action 'release #'niwa-dispatcher-release-hold)
  (niwa-notice-register-action 'publish #'niwa-propose-assignment-review)
  (niwa-notice-register-action 'discard #'niwa-propose-assignment-discard))

(with-eval-after-load 'niwa-propose-publisher
  (setq niwa-propose-assignment-recovery-authorizer #'niwa-propose-assignment-authorize)
  (add-hook 'niwa-propose-recovery-functions #'niwa-propose-assignment-published))

(provide 'niwa-dispatcher)
;;; niwa-dispatcher.el ends here
