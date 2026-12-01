;;; niwa-dispatcher.el --- Host event inbox intake -*- lexical-binding: t -*-

;;; Commentary:
;; Claim gateway entries, match standing assignments, and commit thread records.
;; Entry snapshots remain untrusted data; intake does not launch anything.

;;; Code:

(require 'cl-lib)
(require 'rx)
(require 'seq)
(require 'subr-x)
(require 'time-date)

;; `niwa-notice-store'
(declare-function niwa-notice-store-remove-cause "niwa-notice-store" (workspace-root key))

;; `niwa-schedule'
(declare-function niwa-schedule-now "niwa-schedule" ())
(autoload 'niwa-schedule-now "niwa-schedule")

;; `niwa-session-control-fs'
(declare-function niwa-session-control-fs-list-directory "niwa-session-control-fs" (directory regexp))
(declare-function niwa-session-control-fs-program-value "niwa-session-control-fs" (result))
(declare-function niwa-session-control-fs-read-file "niwa-session-control-fs"
                  (path &optional coding-system max-bytes))
(declare-function niwa-session-control-fs-run-program "niwa-session-control-fs"
                  (operations &optional lock-directory))

;; `niwa-utilities'
(declare-function niwa-diagnostic-message "niwa-utilities" (scope format-string &rest args))
(autoload 'niwa-diagnostic-message "niwa-utilities")

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule-event-assignments "niwa-workspace-schedule" ())
(defvar niwa-workspace-schedule-owner-author-ids)
(autoload 'niwa-workspace-schedule-event-assignments "niwa-workspace-schedule")

(defconst niwa-dispatcher--github-dependabot-id "49699333"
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
  "Non-nil after the host has initialized dispatcher intake.")

(defvar niwa-dispatcher--scanning nil
  "Non-nil during an intake scan, preventing timer reentry.")

(defvar niwa-dispatcher-lobby-snapshot nil
  "Latest display snapshot from a dispatcher poll, or nil when disabled.")

(defvar niwa-dispatcher-lobby-changed-hook nil
  "Hook run after `niwa-dispatcher-lobby-snapshot' changes.")

(defun niwa-dispatcher--set-inbox (symbol value)
  "Set inbox option SYMBOL to VALUE and refresh polling if initialized."
  (set-default symbol value)
  (when niwa-dispatcher--started
    (niwa-dispatcher-start)))

(defcustom niwa-dispatcher-inbox-directory nil
  "Absolute host-local gateway inbox directory, or nil to disable intake.
Work records live in a directory named dispatcher beside the inbox.
Use Customize or `setopt' to change this after startup."
  :type '(choice (const :tag "Disabled" nil) directory)
  :set #'niwa-dispatcher--set-inbox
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
A dedupe-only tombstone has a non-nil `:ended-at' timestamp."
  (when-let* ((directory (niwa-dispatcher-directory)))
    (niwa-dispatcher--decode-record
     (niwa-dispatcher--record-bytes (niwa-dispatcher--record-path directory thread))
     thread)))

(defun niwa-dispatcher-map-records (function)
  "Call FUNCTION on each work record, including tombstones.
Signal on unreadable or damaged records instead of returning a partial view."
  (when-let* ((directory (niwa-dispatcher-directory)))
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

(defun niwa-dispatcher--commit-record (thread function allow-delete)
  "Commit THREAD's updated record using FUNCTION, allowing nil if ALLOW-DELETE."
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
             for results = (when operations (niwa-session-control-fs-run-program operations directory))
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

(defun niwa-dispatcher-match-entry (entry assignments)
  "Classify ENTRY against ASSIGNMENTS, without writing records.
Return assignment keys in `:matches' (would trigger) and `:context' (would not).
Use the alist from `niwa-workspace-schedule-event-assignments'
as ASSIGNMENTS."
  (let* ((source (gethash "source" entry))
         (repo (gethash "repo" entry))
         (owner-id (cdr (assoc source (bound-and-true-p niwa-workspace-schedule-owner-author-ids))))
         (kinds (gethash "kinds" entry))
         (comment (seq-contains-p kinds "comment"))
         (mentions (gethash "mentions" entry))
         (author (gethash "author" entry))
         (id (and (hash-table-p author) (gethash "id" author)))
         matches context)
    (when (and (integerp id) (> id 0)
               (not (seq-contains-p kinds "pr_closed")))
      (setq id (number-to-string id))
      (pcase-dolist (`(,key . ,mandate) assignments)
        (let ((senders (plist-get mandate :senders))
              (approved-kinds (plist-get mandate :kinds)))
          (when (and (equal source (plist-get mandate :source))
                     (seq-contains-p (plist-get mandate :repositories) repo)
                     (or (seq-contains-p senders id)
                         (and (equal source "github")
                              (equal id niwa-dispatcher--github-dependabot-id)
                              (seq-contains-p senders "dependabot"))
                         (and (equal id owner-id) (seq-contains-p senders "owner"))))
            (cond
             ((not comment)
              (when (seq-some (lambda (kind) (seq-contains-p approved-kinds kind)) kinds)
                (push key matches)))
             ((and (seq-contains-p approved-kinds "comment") (vectorp mentions))
              (if (seq-contains-p mentions (plist-get mandate :handle))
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

(defun niwa-dispatcher--route-entry (record entry assignments)
  "Route ENTRY to waiting, context or unassigned in RECORD using ASSIGNMENTS."
  (let* ((routes (niwa-dispatcher-match-entry entry assignments))
         (matches (plist-get routes :matches)))
    (dolist (key (plist-get routes :context))
      (setq record (niwa-dispatcher--add-to-section record key :context entry)))
    (if (and matches (null (cdr matches)))
        (niwa-dispatcher--add-to-section record (car matches) :waiting entry)
      (plist-put record :unassigned (append (plist-get record :unassigned) (list entry))))))

(defun niwa-dispatcher--consume-entries (record entries)
  "Keep only the dedupe information from ENTRIES in RECORD."
  (let ((consumed (plist-get record :consumed)))
    (dolist (entry entries)
      (setf (alist-get (gethash "id" entry) consumed nil nil #'equal)
            (gethash "published_at" entry)))
    (plist-put record :consumed consumed)))

(defun niwa-dispatcher--rematch-waiting (record assignments)
  "Re-route RECORD's waiting entries for assignments absent from ASSIGNMENTS."
  ;; Settlement still owns the entries of a live run, even if its card is gone.
  (let ((running-key (plist-get (plist-get record :run) :assignment)))
    (dolist (pair (plist-get record :assignments))
      (unless (or (equal (car pair) running-key) (assoc (car pair) assignments))
        (setf (alist-get (car pair) (plist-get record :assignments) nil 'remove #'equal) nil)
        (dolist (entry (plist-get (cdr pair) :waiting))
          (setq record (niwa-dispatcher--route-entry record entry assignments)))
        (setq record (niwa-dispatcher--consume-entries record (plist-get (cdr pair) :context))))))
  record)

(defun niwa-dispatcher--end-if-idle (record now)
  "End RECORD at NOW if idle and closed or at least 30 days inactive."
  (if (or (plist-get record :ended-at)
          (null record)
          (plist-get record :run)
          (seq-some (lambda (pair) (plist-get (cdr pair) :waiting))
                    (plist-get record :assignments))
          (not (or (eq (plist-get record :state) 'closed)
                   (when-let* ((last (niwa-dispatcher--utc-nanoseconds
                                      (plist-get record :last-entry-at))))
                     (<= last (* (- now (* 30 86400)) 1000000000))))))
      record
    (setq record (niwa-dispatcher--consume-entries record (plist-get record :unassigned)))
    (dolist (pair (plist-get record :assignments))
      (setq record (niwa-dispatcher--consume-entries record (plist-get (cdr pair) :context))))
    (list :version 1 :thread (plist-get record :thread) :state (plist-get record :state)
          :state-at (plist-get record :state-at) :last-entry-at (plist-get record :last-entry-at)
          :ended-at now
          :consumed (plist-get record :consumed)
          :pending-close-causes (append (plist-get record :close-causes)
                                        (plist-get record :pending-close-causes)))))

(defun niwa-dispatcher--clear-closed-causes (record)
  "Remove RECORD's committed closure causes from the notice store."
  (when-let* ((causes (plist-get record :pending-close-causes))
              ((require 'niwa-notice-store nil t)))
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
     t)))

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
            (when (or protected (plist-get record :pending-close-causes))
              (plist-put record :consumed (nreverse protected)))
          (let ((room (max 0 (- 500 (length protected)))))
            (if (<= (length acknowledged) room)
                record
              (plist-put record :consumed
                         (append (nreverse protected)
                                 (mapcar #'cdr (take room (sort acknowledged :key #'car :reverse t)))))))))))))

(defun niwa-dispatcher--maintain-records (get-assignments cutoff)
  "Reconcile records using assignments from GET-ASSIGNMENTS and the CUTOFF."
  (let ((now (niwa-schedule-now)))
    (niwa-dispatcher-map-records
     (lambda (record)
       (let* ((assignments (if (plist-get record :assignments) (funcall get-assignments) 'unread))
              (maintain (lambda (current)
                          (niwa-dispatcher--age-record
                           (niwa-dispatcher--end-if-idle
                            (if (eq assignments 'unread) current
                              (niwa-dispatcher--rematch-waiting current assignments))
                            now)
                           cutoff now))))
         (niwa-dispatcher--clear-closed-causes
          (if (equal record (funcall maintain (copy-tree record))) record
            (niwa-dispatcher--commit-record (plist-get record :thread) maintain t))))))))

(defun niwa-dispatcher--store-entry (entry assignments)
  "Store untrusted gateway ENTRY in its thread's record using ASSIGNMENTS."
  (let ((thread (gethash "thread" entry))
        (id (gethash "id" entry))
        (at (gethash "published_at" entry))
        (kinds (gethash "kinds" entry)))
    (niwa-dispatcher-update-record
     thread
     (lambda (record)
       (setq record (or record (list :version 1 :thread thread :state 'open)))
       (if (niwa-dispatcher--seen-entry-p record id)
           record
         (setq record (plist-put record :ended-at nil))
         (let* ((published (niwa-dispatcher--utc-nanoseconds at))
                (last (niwa-dispatcher--utc-nanoseconds (plist-get record :last-entry-at)))
                (state-time (niwa-dispatcher--utc-nanoseconds (plist-get record :state-at)))
                (closed (seq-contains-p kinds "pr_closed")))
           (when (or (not last) (> published last))
             (setq record (plist-put record :last-entry-at at)))
           (when (and (or closed (seq-contains-p kinds "pr_opened"))
                      (or (not state-time) (> published state-time)))
             (setf (plist-get record :state) (if closed 'closed 'open)
                   (plist-get record :state-at) at))
           (if closed (niwa-dispatcher--consume-entries record (list entry))
             (niwa-dispatcher--route-entry record entry assignments))))))))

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
                         :repositories (niwa-dispatcher--gateway-repositories repos)))))))))
       ((file-error json-error) (list :state "unreadable")))
     (list :rejected rejected))))

(defun niwa-dispatcher--gateway-repositories (repos)
  "Project REPOS into a vector of display facts, ordered by repository."
  (vconcat
   (when (hash-table-p repos)
     (cl-loop for repo in (sort (hash-table-keys repos) #'string<)
              for facts = (gethash repo repos)
              when (hash-table-p facts)
              collect (list :repo repo
                            :lastSuccess (let ((value (gethash "last_success" facts)))
                                           (and (stringp value) value))
                            :lastError (let ((value (gethash "last_error" facts)))
                                         (and (stringp value) value))
                            :rateRemaining (let ((value (gethash "rate_remaining" facts)))
                                             (and (natnump value) value)))))))

(defun niwa-dispatcher--thread-counts ()
  "Return a vector of counts keyed by assignment, or nil on an incomplete read."
  (condition-case nil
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
                          collect (cons key (gethash key counts)))))
    (error nil)))

(defun niwa-dispatcher--update-lobby-snapshot (inbox)
  "Publish the completed poll's display snapshot for INBOX, if changed."
  (let ((snapshot (when inbox (list :gateway (niwa-dispatcher--gateway-status inbox)
                                   :counts (niwa-dispatcher--thread-counts)))))
    (unless (equal snapshot niwa-dispatcher-lobby-snapshot)
      (setq niwa-dispatcher-lobby-snapshot snapshot)
      (run-hooks 'niwa-dispatcher-lobby-changed-hook))))

(defun niwa-dispatcher-scan ()
  "Recover claims, drain the configured inbox and reconcile work records."
  (when (and (not niwa-dispatcher--scanning) (niwa-dispatcher-directory))
    (let* ((niwa-dispatcher--scanning t)
           (inbox (expand-file-name niwa-dispatcher-inbox-directory "/"))
           (new (file-name-concat inbox "new"))
           (cur (file-name-concat inbox "cur")))
      (when (file-directory-p inbox)
        (let ((default-directory (file-name-as-directory inbox))
              (cutoff (niwa-dispatcher--committed-through inbox))
              (assignments 'unread))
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
                            (niwa-dispatcher--store-entry entry assignments)
                            (delete-file claim))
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
                (niwa-dispatcher--maintain-records
                 (lambda ()
                   (when (eq assignments 'unread)
                     (setq assignments (niwa-workspace-schedule-event-assignments)))
                   assignments)
                 cutoff)
              (error (niwa-diagnostic-message
                      'global "Dispatcher record maintenance will retry (%s)" (car err)))))))
      (niwa-dispatcher--update-lobby-snapshot inbox))))

(defun niwa-dispatcher-start ()
  "Recover the configured inbox and start its independent 30-second poll."
  (setq niwa-dispatcher--started t)
  (cancel-function-timers #'niwa-dispatcher-scan)
  (if niwa-dispatcher-inbox-directory
      (progn (run-at-time 30 30 #'niwa-dispatcher-scan)
             (niwa-dispatcher-scan))
    (niwa-dispatcher--update-lobby-snapshot nil)))

(defun niwa-dispatcher-stop ()
  "Stop dispatcher polling until the host initializes it again."
  (setq niwa-dispatcher--started nil)
  (cancel-function-timers #'niwa-dispatcher-scan))

(provide 'niwa-dispatcher)
;;; niwa-dispatcher.el ends here
