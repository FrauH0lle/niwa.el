;;; niwa-dispatcher.el --- Host event inbox intake -*- lexical-binding: t -*-

;;; Commentary:
;; Claim gateway entries, match standing assignments, and commit thread records.
;; Entry snapshots remain untrusted data; intake does not launch anything.

;;; Code:

(require 'cl-lib)
(require 'rx)
(require 'seq)

;; `niwa-session-control-fs'
(declare-function niwa-session-control-fs-program-value "niwa-session-control-fs" (result))
(declare-function niwa-session-control-fs-read-file "niwa-session-control-fs"
                  (path &optional coding-system max-bytes))
(declare-function niwa-session-control-fs-run-program "niwa-session-control-fs"
                  (operations &optional lock-directory))

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule-event-assignments "niwa-workspace-schedule" ())
(defvar niwa-workspace-schedule-owner-author-ids)
(autoload 'niwa-workspace-schedule-event-assignments "niwa-workspace-schedule")

(defconst niwa-dispatcher--github-dependabot-id "49699333"
  "Stable GitHub account ID of Dependabot.")

(defvar niwa-dispatcher--started nil
  "Non-nil after the host has initialized dispatcher intake.")

(defvar niwa-dispatcher--scanning nil
  "Non-nil during an intake scan, preventing timer reentry.")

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
               (equal (plist-get record :thread) thread)
               (memq (plist-get record :state) '(open closed)))
    (error "Invalid dispatcher record"))
  record)

(defun niwa-dispatcher--decode-record (bytes thread)
  "Decode serialized work record BYTES for THREAD, or signal on damage."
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
with no unique trigger, including otherwise context-only entries."
  (when-let* ((directory (niwa-dispatcher-directory)))
    (niwa-dispatcher--decode-record
     (niwa-dispatcher--record-bytes (niwa-dispatcher--record-path directory thread))
     thread)))

(defun niwa-dispatcher-update-record (thread function)
  "Compare and write THREAD's record using FUNCTION, returning the saved record.
FUNCTION takes the latest record or nil and returns the replacement record.
It may be called again after a concurrent write, so it must have no outside
effects.  Signal on a failed commit rather than treating it as saved."
  (let* ((directory (or (niwa-dispatcher-directory) (error "Dispatcher disabled")))
         (path (niwa-dispatcher--record-path directory thread)))
    (with-file-modes #o700
      (make-directory directory t))
    (or (cl-loop repeat 3
                 for bytes = (niwa-dispatcher--record-bytes path)
                 for record = (niwa-dispatcher--check-record
                               (funcall function (niwa-dispatcher--decode-record bytes thread))
                               thread)
                 for content = (let ((print-length nil) (print-level nil) (print-circle nil))
                                 (prin1-to-string record))
                 for verify = (when bytes (list :op 'verify :path path :content bytes))
                 for write = (list :op (if bytes 'write 'create) :path path :content content)
                 for operations = (cond ((null bytes) (list write))
                                        ((equal bytes content) (list verify))
                                        (t (list verify write)))
                 for results = (niwa-session-control-fs-run-program operations directory)
                 for failure = (cl-find-if-not (lambda (r) (eq (plist-get r :status) 'ok))
                                               results)
                 unless failure return record
                 unless (memq (plist-get failure :status) '(absent mismatch conflict))
                 do (niwa-session-control-fs-program-value failure))
        (error "Dispatcher record changed during intake"))))

(defun niwa-dispatcher--read-entry (path)
  "Read a schema-1 gateway entry at PATH, or return nil for invalid input."
  (when (and (not (file-symlink-p path)) (file-regular-p path))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally path nil 0 (1+ (* 1024 1024)))
      (when (<= (buffer-size) (* 1024 1024))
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
                     (stringp at)
                     (let ((case-fold-search nil))
                       (string-match-p
                        (rx bos (= 4 digit) "-" (= 2 digit) "-" (= 2 digit)
                            "T" (= 2 digit) ":" (= 2 digit) ":" (= 2 digit)
                            (? "." (** 1 9 digit)) "Z" eos)
                        at))
                     (vectorp (gethash "kinds" entry))
                     (cl-every #'stringp (gethash "kinds" entry)))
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
         (section (cdr (assoc key sections))))
    (setf (alist-get key sections nil nil #'equal)
          (plist-put section field (append (plist-get section field) (list entry))))
    (plist-put record :assignments sections)))

(defun niwa-dispatcher--store-entry (entry assignments)
  "Store untrusted gateway ENTRY in its thread's record using ASSIGNMENTS."
  (let ((thread (gethash "thread" entry))
        (id (gethash "id" entry))
        (at (gethash "published_at" entry)))
    (niwa-dispatcher-update-record
     thread
     (lambda (record)
       (setq record (or record (list :version 1 :thread thread :state 'open)))
       (if (niwa-dispatcher--seen-entry-p record id)
           record
         (let ((last (plist-get record :last-entry-at)))
           ;; Drop the Z so the whole second sorts before its fractions.
           (when (or (null last) (string< (substring last 0 -1) (substring at 0 -1)))
             (setq record (plist-put record :last-entry-at at))))
         (if (seq-contains-p (gethash "kinds" entry) "pr_closed")
             (progn
               (setq record (plist-put record :state 'closed))
               (plist-put record :consumed (cons (cons id at) (plist-get record :consumed))))
           (let* ((routes (niwa-dispatcher-match-entry entry assignments))
                  (matches (plist-get routes :matches)))
             (dolist (key (plist-get routes :context))
               (setq record (niwa-dispatcher--add-to-section record key :context entry)))
             (if (and matches (null (cdr matches)))
                 (niwa-dispatcher--add-to-section record (car matches) :waiting entry)
               (plist-put record :unassigned
                          (append (plist-get record :unassigned) (list entry)))))))))))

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

(defun niwa-dispatcher-scan ()
  "Finish claims in cur/, then claim new/ entries from the configured inbox."
  (when (and (not niwa-dispatcher--scanning) (niwa-dispatcher-directory))
    (let* ((niwa-dispatcher--scanning t)
           (inbox (expand-file-name niwa-dispatcher-inbox-directory "/"))
           (new (file-name-concat inbox "new"))
           (cur (file-name-concat inbox "cur")))
      (when (file-directory-p inbox)
        (let ((default-directory (file-name-as-directory inbox))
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
                  (error (message "Niwa dispatcher: inbox entry left for retry (%s)"
                                  (car err))))))))))))

(defun niwa-dispatcher-start ()
  "Recover the configured inbox and start its independent 30-second poll."
  (setq niwa-dispatcher--started t)
  (cancel-function-timers #'niwa-dispatcher-scan)
  (when niwa-dispatcher-inbox-directory
    (run-at-time 30 30 #'niwa-dispatcher-scan)
    (niwa-dispatcher-scan)))

(defun niwa-dispatcher-stop ()
  "Stop dispatcher polling until the host initializes it again."
  (setq niwa-dispatcher--started nil)
  (cancel-function-timers #'niwa-dispatcher-scan))

(provide 'niwa-dispatcher)
;;; niwa-dispatcher.el ends here
