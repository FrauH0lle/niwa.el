;;; niwa-notice-store.el --- Durable host notices -*- lexical-binding: t -*-

;;; Commentary:
;; Persist owner notices independently of workspaces, sessions and lobbies.
;; Only host code manages notices; publication and delivery are separate.

;;; Code:

(require 'cl-lib)
(require 'xdg)
(require 'niwa-schedule)
(require 'niwa-session-control-fs)
(require 'niwa-utilities)

;; `niwa-collaboration-lobby'
(declare-function niwa-collaboration-lobby-push-owner-notice "niwa-collaboration-lobby" ())
(autoload 'niwa-collaboration-lobby-push-owner-notice "niwa-collaboration-lobby")

(defconst niwa-notice-store--kinds
  '(hold conflict permission proposal direct-request notify suggestion summary)
  "Cause kinds ordered from most to least urgent.")

(defun niwa-notice-store-directory ()
  "Return the local host notice directory."
  (let* ((default-directory "/")
         (directory (expand-file-name "niwa/notices" (xdg-state-home))))
    (when (file-remote-p directory)
      (error "The host notice store must be local"))
    directory))

(defun niwa-notice-store--file (workspace)
  "Return the local notice file for WORKSPACE."
  (let* ((directory (niwa-notice-store-directory))
         (root (file-name-as-directory (expand-file-name workspace))))
    (when (and (not (file-remote-p root)) (file-in-directory-p directory root))
      (error "The host notice store must be local and outside the workspace"))
    (file-name-concat directory (concat (secure-hash 'sha256 root) ".eld"))))

(defun niwa-notice-store--valid-p (state file)
  "Return non-nil if decoded STATE has the shape and owner expected in FILE."
  (and (plistp state)
       (let ((workspace (plist-get state :workspace)))
         (and (stringp workspace) (file-name-absolute-p workspace)
              (equal (file-name-base file) (secure-hash 'sha256 workspace))
              (proper-list-p (plist-get state :keys))
              (cl-every #'stringp (plist-get state :keys))
              (proper-list-p (plist-get state :runs))
              (cl-every #'stringp (plist-get state :runs))
              (proper-list-p (plist-get state :receipts))
              (cl-every (lambda (item) (and (consp item) (stringp (car item)) (integerp (cdr item))))
                        (plist-get state :receipts))
              (proper-list-p (plist-get state :notices))
              (cl-every
               (lambda (notice)
                 (and (plistp notice) (stringp (plist-get notice :id))
                      (equal workspace (plist-get notice :workspace))
                      (or (null (plist-get notice :thread)) (stringp (plist-get notice :thread)))
                      (integerp (plist-get notice :created-at))
                      (or (null (plist-get notice :seen-at)) (integerp (plist-get notice :seen-at)))
                      (proper-list-p (plist-get notice :causes)) (plist-get notice :causes)
                      (cl-every (lambda (cause)
                                  (and (plistp cause) (memq (plist-get cause :kind) niwa-notice-store--kinds)
                                       (stringp (plist-get cause :key)) (stringp (plist-get cause :text))))
                                (plist-get notice :causes))))
               (plist-get state :notices))))))

(defun niwa-notice-store--read (file)
  "Read FILE or quarantine it if its contents are damaged.
Read or quarantine filesystem errors other than absence propagate."
  (condition-case nil
      (with-temp-buffer
        (insert-file-contents file)
        ;; Validation can autoload compiled libraries that use circular syntax.
        (let ((state (let ((read-circle nil)) (read (current-buffer)))))
          (skip-chars-forward " \t\r\n")
          (unless (and (eobp) (niwa-notice-store--valid-p state file))
            (signal 'invalid-read-syntax nil))
          state))
    (file-missing nil)
    ((end-of-file invalid-read-syntax)
     (let ((saved (make-temp-name (concat file ".damaged-"))))
       (rename-file file saved)
       (niwa-diagnostic-warning 'global 'niwa (format "Damaged notices quarantined at %s" saved) :warning)
       nil))))

(defun niwa-notice-store--call (file function)
  "Call FUNCTION with FILE's state and the held host lock."
  (let ((default-directory "/"))
    (with-file-modes #o700 (make-directory (file-name-directory file) t))
    (niwa-session-control-fs-call-with-locks
     (list (file-name-directory file))
     (lambda (lock) (funcall function (niwa-notice-store--read file) lock)))))

(defun niwa-notice-store--sync (file lock)
  "Confirm FILE and its directory entries are durable under LOCK."
  (niwa-session-control-fs-program-value
   (car (niwa-session-control-fs-run-program
         (list (list :op 'sync-file-and-directories :path file)) lock))))

(defun niwa-notice-store--write (file state lock)
  "Atomically write and sync STATE to private FILE under LOCK."
  (let ((print-length nil) (print-level nil) (print-circle nil))
    (niwa--write-file-atomically file (prin1-to-string state) 'utf-8-unix #o600))
  (niwa-notice-store--sync file lock))

(defun niwa-notice-store--drop-causes (state predicate)
  "Remove causes matching PREDICATE, called with the notice and cause.
Return non-nil if STATE changed."
  (let ((notices (plist-get state :notices)) changed)
    (dolist (notice notices)
      (let* ((causes (plist-get notice :causes))
             (kept (cl-remove-if (lambda (cause) (funcall predicate notice cause)) causes)))
        (unless (equal causes kept)
          (setq changed t)
          (plist-put notice :causes kept))))
    (when changed
      (plist-put state :notices (cl-remove-if-not (lambda (n) (plist-get n :causes)) notices))
      t)))

(defun niwa-notice-store--claim-text (state text now)
  "Return non-nil if TEXT has no recent receipt in STATE, and claim it at NOW."
  (let* ((digest (secure-hash 'sha256 (encode-coding-string text 'utf-8)))
         (receipts (cl-remove-if (lambda (entry) (>= (- now (cdr entry)) 86400))
                                 (plist-get state :receipts))))
    (unless (assoc digest receipts)
      (plist-put state :receipts (cons (cons digest now) receipts))
      t)))

(cl-defun niwa-notice-store-add (workspace kind text key
                                         &key thread action push run-id replace require-replace (dedupe-text t))
  "Add a cause of KIND with TEXT and idempotency KEY to WORKSPACE.
Coalesce with the unseen notice for THREAD, if any, and retain ACTION with
this cause.  PUSH can request delivery only for eligible kinds; `notify'
can claim at most one push per RUN-ID.  A `proposal' can push independently
of other causes.  REPLACE removes the previous cause key in the same commit
and suppresses delivery.  With REQUIRE-REPLACE, admit and deliver only if
the previous cause is present under the same lock.
Request delivery after committing.
Return (:id ID :push BOOLEAN) on admission, nil on replay or 24-hour text
suppression without a THREAD.  Proposals, replacements, and calls with
DEDUPE-TEXT nil bypass text suppression."
  (unless (and (memq kind niwa-notice-store--kinds) (stringp text) (stringp key)
               (or (null replace) (stringp replace))
               (or (null thread) (stringp thread)) (or (null run-id) (stringp run-id)))
    (error "Invalid notice cause"))
  (let* ((workspace (file-name-as-directory (expand-file-name workspace)))
         (file (niwa-notice-store--file workspace))
         result)
    (niwa-notice-store--call
     file
     (lambda (state lock)
       (cond
        ((member key (plist-get state :keys))
           ;; A previous rename can be visible even when its sync failed.
         (niwa-notice-store--sync file lock))
        ((and require-replace
              (not (niwa-notice-store--drop-causes
                    state (lambda (_notice cause) (equal replace (plist-get cause :key)))))) nil)
        (t
         (let ((state (or state (list :workspace workspace)))
               (proposal (eq kind 'proposal))
               (now (niwa-schedule-now)))
           (plist-put state :keys (cons key (plist-get state :keys)))
               (when (and replace (not require-replace))
             (niwa-notice-store--drop-causes
              state (lambda (_notice cause) (equal replace (plist-get cause :key)))))
           (when (or thread proposal replace (not dedupe-text) (niwa-notice-store--claim-text state text now))
             (let* ((notices (plist-get state :notices))
                    (existing (and thread (cl-find-if (lambda (notice)
                                                       (and (not (plist-get notice :seen-at))
                                                            (equal thread (plist-get notice :thread))))
                                                     notices)))
                    (notice (or existing (list :id (secure-hash 'sha256 key) :workspace workspace
                                               :thread thread :pushed nil :causes nil :seen-at nil
                                               :created-at now)))
                    (eligible (and push (or (not replace) require-replace)
                                   (not (memq kind '(suggestion summary))) t))
                    (run (and (eq kind 'notify) run-id))
                    (send (and eligible (or proposal (not (plist-get notice :pushed)))
                               (not (and run (member run (plist-get state :runs)))))))
               (when eligible (plist-put notice :pushed t))
               (when (and send run) (plist-put state :runs (cons run (plist-get state :runs))))
               (plist-put notice :causes
                          (cl-stable-sort
                           (cons (list :kind kind :text text :key key :action action :push eligible)
                                 (plist-get notice :causes)) #'<
                           :key (lambda (cause)
                                  (cl-position (plist-get cause :kind) niwa-notice-store--kinds))))
               (unless existing (plist-put state :notices (cons notice notices)))
               (setq result (list :id (plist-get notice :id) :push send))))
         (niwa-notice-store--write file state lock))))))
    (when (plist-get result :push)
      (condition-case err
          (niwa-collaboration-lobby-push-owner-notice)
        (error (niwa-diagnostic-warning workspace 'niwa
                                        (format "Owner notice push failed: %s" (error-message-string err))))))
    result))

(defun niwa-notice-store-list (&optional workspace)
  "List stored notices for WORKSPACE, or all workspaces when nil.
Prune run notices seen at least 14 days ago."
  (let ((files (if workspace (list (niwa-notice-store--file workspace))
                 (condition-case nil
                     (directory-files (niwa-notice-store-directory) t "\\`[[:xdigit:]]\\{64\\}\\.eld\\'")
                   (file-missing nil)))))
    (cl-loop for file in files append
             (niwa-notice-store--call
              file
              (lambda (state lock)
                (let ((cutoff (- (niwa-schedule-now) (* 14 86400))))
                  (when (niwa-notice-store--drop-causes
                         state (lambda (notice cause)
                                 (let ((seen-at (plist-get notice :seen-at)))
                                   (and seen-at (<= seen-at cutoff)
                                        (eq 'notify (plist-get cause :kind))))))
                    (niwa-notice-store--write file state lock)))
                (plist-get state :notices))))))

(defun niwa-notice-store-mark-seen (workspace id)
  "Mark notice ID in WORKSPACE seen, returning non-nil if found."
  (let ((file (niwa-notice-store--file workspace)))
    (niwa-notice-store--call
     file
     (lambda (state lock)
       (when-let* ((notice (cl-find id (plist-get state :notices) :test #'equal
                                    :key (lambda (n) (plist-get n :id)))))
         (if (plist-get notice :seen-at)
             (niwa-notice-store--sync file lock)
           (plist-put notice :seen-at (niwa-schedule-now))
           (niwa-notice-store--write file state lock))
         t)))))

(defun niwa-notice-store-remove-cause (workspace key)
  "Remove cause KEY in WORKSPACE, returning non-nil if found.
Remove its notice if it was the last cause; retain the replay receipt."
  (let ((file (niwa-notice-store--file workspace)))
    (niwa-notice-store--call
     file (lambda (state lock)
            (if (niwa-notice-store--drop-causes
                 state (lambda (_notice cause) (equal key (plist-get cause :key))))
                (progn (niwa-notice-store--write file state lock) t)
              (when (member key (plist-get state :keys))
                (niwa-notice-store--sync file lock))
              nil)))))

(provide 'niwa-notice-store)
;;; niwa-notice-store.el ends here
