;;; niwa-workspace-schedule.el --- Workspace schedules and their runs -*- lexical-binding: t -*-

;;; Commentary:

;; A workspace schedule starts a fresh session per run by default.  A bound
;; schedule instead wakes one saved session through its mailbox.
;;
;;   .niwa/schedules/ID/schedule.eld        the schedule
;;   .niwa/schedules/ID/runs/SECONDS.eld   one record per run
;;   .niwa/schedules/ID/notify-receipts.json
;;
;; A run is keyed by its schedule and scheduled time.  Every change runs as
;; one target program under a lock on `.niwa/schedules/', proving the bytes
;; it read before writing, so Emacs instances sharing a workspace never lose
;; each other's updates.  A firing exclusively creates its run record in the
;; same program that moves the schedule to its next time: exactly one Emacs
;; fires each run, and it is recorded before its session starts, so a crash
;; cannot repeat it.  There is no holder that could go stale.
;;
;; `niwa-schedule' owns the one timer; it asks this module to fire a
;; workspace when its earliest active schedule is due.  An index under
;; `niwa-user-dir' names the workspaces with active schedules, so they
;; are restored at startup.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-implementation-policy)
(require 'niwa-schedule)
(require 'niwa-session-control-fs)
(require 'niwa-structs)
(require 'niwa-workspace)
(require 'niwa-workspace-identity)

;; `niwa-agent-control'
(autoload 'niwa-agent-control-mark-wake "niwa-agent-control")
(autoload 'niwa-agent-control-session-mail-record "niwa-agent-control")

;; `niwa-chat'
(declare-function niwa--chat-buffer "niwa-chat"
                  (session-name &optional create workspace working-directory))
(declare-function niwa--submit-generated-turn "niwa-chat"
                  (prompt &optional display-text prompt-submission prepared-outcome trigger))
(declare-function niwa--workspace-sessions "niwa-chat" (workspace))
(autoload 'niwa--chat-buffer "niwa-chat")
(autoload 'niwa--submit-generated-turn "niwa-chat")
(autoload 'niwa--workspace-sessions "niwa-chat")

;; `niwa-models'
(declare-function niwa-model-resolve-provider "niwa-models" (spec &optional noerror))
(declare-function niwa-model-set-session-effort "niwa-models"
                  (session effort &optional buffer))
(declare-function niwa-model-set-session-provider "niwa-models"
                  (session provider &optional buffer))
(autoload 'niwa-model-set-session-effort "niwa-models")
(autoload 'niwa-model-set-session-provider "niwa-models")

;; `niwa-presets'
(declare-function niwa-preset-apply "niwa-presets" (name &optional buffer))
(defvar niwa-preset--registry)
(autoload 'niwa-preset-apply "niwa-presets")

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-save "niwa-session-artifacts"
                  (session buffer &optional settled force token))
(declare-function niwa-session-artifacts-sessions-dir "niwa-session-artifacts"
                  (workspace))
(autoload 'niwa-session-artifacts-save "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-sessions-dir "niwa-session-artifacts")

;; `niwa-session-persistence'
(autoload 'niwa-session-persistence-resume-id "niwa-session-persistence")
(autoload 'niwa-session-persistence-published-unread-mail-ids "niwa-session-persistence")

;; `niwa-session-durability'
(autoload 'niwa-session-durability--holder "niwa-session-durability")

;; `niwa-turn'
(declare-function niwa-turn-busy-p "niwa-turn" (&optional buffer))
(autoload 'niwa-turn-busy-p "niwa-turn")

(defcustom niwa-unattended-default-preset 'niwa-minimal
  "Preset a new workspace schedule stores when none is given.
Nil selects `niwa-standard'.  Stored schedules and explicit presets are
unchanged; Delegate launches use `niwa-launch-default-preset' instead."
  :type '(choice (const :tag "niwa-standard" nil) symbol)
  :group 'niwa)

(defun niwa-workspace-schedule-default-preset ()
  "Return the base preset for new workspace jobs without a selection."
  (or niwa-unattended-default-preset 'niwa-standard))

(defconst niwa-workspace-schedule-max 50
  "Most active or paused workspace schedules one workspace may hold.")

(defconst niwa-workspace-schedule-max-name-length 80
  "Most characters a workspace schedule's name may contain.")

(defconst niwa-workspace-schedule-statuses '(active paused finished expired)
  "Statuses of a workspace schedule.  Only an `active' one fires.")

(defconst niwa-workspace-schedule-run-statuses
  '(claimed launched skipped expired setup-error delivered coalesced mailed settled)
  "Statuses this module records for a run.")

(define-error 'niwa-workspace-schedule-missing
  "No such workspace schedule record" 'user-error)

(autoload 'niwa-workspace-schedule-run-fired "niwa-workspace-schedule-runs")
(autoload 'niwa-workspace-schedule-run-settled "niwa-workspace-schedule-runs")
(autoload 'niwa-workspace-schedule-reconcile-run "niwa-workspace-schedule-runs")
(autoload 'niwa-workspace-schedule--account "niwa-workspace-schedule-runs")
(autoload 'niwa-workspace-schedule-run-blocks-p "niwa-workspace-schedule-runs")
(autoload 'niwa-watchdog-stop-tick "niwa-watchdog")

(defvar niwa-workspace-schedule-fired-functions '(niwa-workspace-schedule-run-fired)
  "Abnormal hook run once a firing has recorded its run.
Each function receives the workspace and the run record after launch,
mailbox adoption or a terminal firing outcome.")

(defvar niwa-workspace-schedule-run-settled-functions nil
  "Abnormal hook run when a run's first root request settles.
Each function receives the run, as in `niwa-workspace-schedule-run', and
the terminal outcome, such as `success', `error' or `abort'.  It runs in the
run session's data buffer, for native and external engines alike.")

(defvar niwa-workspace-schedule-changed-functions nil
  "Abnormal hook run after a committed change to a workspace's schedules.
Each function receives the workspace.  Creating, changing, deleting and
firing a schedule and updating a run record all run it.")

(defvar-local niwa-workspace-schedule-run nil
  "The workspace schedule run this root data buffer was started for, or nil.
A plist of `:workspace' (its root), `:schedule-id', `:scheduled-at' and
`:session-id'.  It is not persisted: a reopened run session is ordinary.")
(put 'niwa-workspace-schedule-run 'permanent-local t)

(defvar-local niwa-workspace-schedule--run-active nil
  "Non-nil until this run session's first root request settles.")
(put 'niwa-workspace-schedule--run-active 'permanent-local t)


;;
;;; Store

(defun niwa-workspace-schedule--path (workspace &rest names)
  "Return the file NAMES name under WORKSPACE's schedule store."
  (apply #'file-name-concat (niwa-workspace-state-dir workspace) "schedules" names))

(defun niwa-workspace-schedule-id-p (id)
  "Return non-nil when ID is a canonical workspace schedule id, s-xxxxxx.
The x are lowercase hexadecimal digits whatever `case-fold-search' says."
  (and (stringp id)
       (let ((case-fold-search nil))
         (string-match-p "\\`s-[0-9a-f]\\{6\\}\\'" id))))

(defun niwa-workspace-schedule--id (id)
  "Return ID when it is a canonical workspace schedule id, else signal.
Ids name store directories, so nothing else may reach a store path."
  (if (niwa-workspace-schedule-id-p id)
      id
    (user-error "Invalid workspace schedule id: %S" id)))

(defun niwa-workspace-schedule--run-path (workspace id scheduled-at)
  "Return the record of WORKSPACE's schedule ID run due at SCHEDULED-AT."
  (niwa-workspace-schedule--path
   workspace (niwa-workspace-schedule--id id) "runs"
   (format "%d.eld" scheduled-at)))

(defun niwa-workspace-schedule--bytes (value)
  "Return VALUE printed in full, as stored."
  (let ((print-length nil) (print-level nil))
    (prin1-to-string value)))

(defun niwa-workspace-schedule--parse (bytes)
  "Return the value BYTES print, or nil when they do not read."
  (ignore-errors (car (read-from-string bytes))))

(defun niwa-workspace-schedule--read (path)
  "Return (VALUE . BYTES) of store file PATH, or nil when it is absent."
  (condition-case nil
      (let ((bytes (niwa-session-control-fs-read-file path)))
        (cons (niwa-workspace-schedule--parse bytes) bytes))
    (niwa-session-control-fs-absent nil)))

(cl-defun niwa-workspace-schedule--commit (workspace operations &key old new owner)
  "Run store OPERATIONS under WORKSPACE's schedule lock.
Return nil when every required operation succeeded, else the status of the
first that did not: `mismatch' or `absent' for a failed proof, `conflict'
for an exclusive creation another writer won.  Other failures signal.
OLD and NEW describe a job change that may move its retention pin.
OWNER requires proof of the session lease or returns `lease-lost'."
  (let* ((store (niwa-workspace-schedule--path workspace))
         (old-target (niwa-workspace-schedule--pin-target old))
         (new-target (niwa-workspace-schedule--pin-target new))
         (move (not (equal old-target new-target)))
         (sessions (if-let* ((path (and owner (niwa-session-save-path owner))))
                       (file-name-directory (directory-file-name path))
                     (when (or move owner) (niwa-session-artifacts-sessions-dir workspace)))))
    (if (not sessions)
        (niwa-workspace-schedule--run-program operations store)
      (niwa-session-control-fs-call-with-locks
       (list store sessions)
       (lambda (lock pin-lock)
         (if (and owner (not (niwa-session-durability-prove-writer owner pin-lock)))
             'lease-lost
           (let* ((root (and move (niwa-workspace-schedule--root workspace)))
                  (key (when root
                         (let ((niwa-workspace-identity--cache (make-hash-table :test #'equal)))
                           (concat (niwa-workspace-identity-ensure root) "-" (plist-get (or new old) :id)))))
                  (before (and key old-target (file-name-concat sessions old-target ".schedule-pins" key)))
                  (after (and key new-target (file-name-concat sessions new-target ".schedule-pins" key)))
                  (created (and after (niwa-session-control-fs-prove-absent after))))
             ;; Pin before publishing a binding; release only after its removal.
             ;; An uncertain write conservatively leaves the pin in place.
             (when after
               (when (niwa-session-control-fs-prove-absent
                      (file-name-concat sessions new-target))
                 (user-error "Bound session %s was deleted; restore it or choose another target"
                             new-target))
               ;; A separate mkdir treats an existing directory as success
               ;; without skipping the subsequent required write.
               (niwa-session-control-fs-make-directory (directory-file-name (file-name-directory after)))
               (when (niwa-workspace-schedule--run-program
                      (list (list :op 'write :path after :content "")) pin-lock)
                 (error "Could not write schedule binding pin %s" after)))
             (let* ((status (niwa-workspace-schedule--run-program operations lock))
                    (release (if status (and created after) before)))
               (when (and release (not (niwa-session-control-fs-prove-absent release)))
                 (niwa-workspace-schedule--run-program (list (list :op 'delete-file :path release)) pin-lock))
               status))))))))

(defun niwa-workspace-schedule--pin-target (job)
  "Return JOB's active binding target, or nil."
  (when-let* (((eq (plist-get job :status) 'active))
              ((eq (plist-get job :mode) 'bound))
              (target (plist-get job :session-id))
              ((niwa-workspace-schedule--session-id-p target))
              ((niwa-workspace-schedule-id-p (plist-get job :id))))
    target))

(defun niwa-workspace-schedule--run-program (operations lock)
  "Return the first conditional failure of OPERATIONS under LOCK."
  (let ((results (niwa-session-control-fs-run-program operations lock)))
    (cl-loop for operation in operations
             for result in results
             for status = (plist-get result :status)
             unless (or (eq status 'ok) (plist-get operation :optional))
             return (if (memq status '(mismatch absent conflict))
                        status
                      (niwa-session-control-fs-program-value result)))))

(defun niwa-workspace-schedule--holds-slot-p (entry)
  "Return non-nil when schedule ENTRY counts against the workspace's capacity."
  (memq (plist-get entry :status) '(active paused)))

(defun niwa-workspace-schedule-admit (workspace &optional id watchdog)
  "Return store operations admitting one more schedule slot in WORKSPACE.
Signal `user-error' when WORKSPACE already holds
`niwa-workspace-schedule-max' active or paused schedules.  The operations
prove the count under the store lock: they fail as `mismatch' once another
writer added a schedule or changed one holding no slot, so a commit that
starts with them cannot exceed the limit.  ID names a schedule being
created, whose directory the same commit writes and so cannot prove.
With WATCHDOG, also reject an existing watchdog job."
  (let* ((store (niwa-workspace-schedule--path workspace))
         (names (niwa-session-control-fs-list-directory store ""))
         (proof (list (niwa-session-control-fs-listing-proof store names)))
         (count 0))
    (dolist (directory names)
      (when (and (niwa-workspace-schedule-id-p (file-name-nondirectory directory))
                 (not (equal id (file-name-nondirectory directory))))
        ;; List before reading: a record published after the listing makes
        ;; the listing proof fail, while one read as absent and published
        ;; before a later listing would pass it uncounted.
        (let* ((file (file-name-concat directory "schedule.eld"))
               (entries (niwa-session-control-fs-list-directory directory ""))
               (stored (and (member file entries) (niwa-workspace-schedule--read file))))
          (when (and watchdog (plist-get (car stored) :watchdog-scope))
            (user-error "This workspace already has a watchdog job"))
          (cond
           ;; A creation may have made its directory but not yet its record;
           ;; a record that vanished after the listing fails this proof.
           ((null stored)
            (push (niwa-session-control-fs-listing-proof directory entries) proof))
           ((and (niwa-workspace-schedule-entry-p (car stored))
                 (niwa-workspace-schedule--holds-slot-p (car stored)))
            (cl-incf count))
           (t (push (list :op 'verify :path file :content (cdr stored)) proof))))))
    (when (>= count niwa-workspace-schedule-max)
      (user-error "This workspace already has %d workspace schedules; delete one first"
                  niwa-workspace-schedule-max))
    proof))

(defun niwa-workspace-schedule-entry-p (entry)
  "Return non-nil when ENTRY is a well-formed stored workspace schedule.
Keys this module does not own are allowed.  Obsolete policies signal that
the schedule needs offline migration."
  (and (proper-list-p entry)
       (cl-evenp (length entry))
       (niwa-workspace-schedule-id-p (plist-get entry :id))
       (stringp (plist-get entry :name))
       (stringp (plist-get entry :prompt))
       (integerp (plist-get entry :created-at))
       (niwa-schedule-timing-p (plist-get entry :timing) (plist-get entry :created-at))
       (memq (plist-get entry :status) niwa-workspace-schedule-statuses)
       (let ((due (plist-get entry :due)))
         (if (eq 'active (plist-get entry :status)) (integerp due) (or (null due) (integerp due))))
       (let ((expires (plist-get entry :expires-at)))
         (or (null expires) (integerp expires)))
       (let ((preset (plist-get entry :preset)))
         (and preset (symbolp preset)))
       (let ((policy (plist-get entry :policy)))
         (niwa-implementation-policy-require-current policy)
         (ignore-errors (niwa-implementation-policy-validate policy)))
       (memq (plist-get entry :mode) '(nil fresh bound))
       (or (not (plist-get entry :session-id))
           (and (eq 'bound (plist-get entry :mode))
                (niwa-workspace-schedule--session-id-p (plist-get entry :session-id))))
       (eq 'skip (plist-get entry :overlap))))

(defun niwa-workspace-schedule-run-p (run)
  "Return non-nil when RUN is a well-formed stored run record.
Statuses and keys added by other modules are allowed."
  (and (proper-list-p run)
       (cl-evenp (length run))
       (stringp (plist-get run :schedule-id))
       (integerp (plist-get run :scheduled-at))
       (integerp (plist-get run :fired-at))
       (plist-get run :status)
       (symbolp (plist-get run :status))
       (let ((session-id (plist-get run :session-id)))
         (or (null session-id) (stringp session-id)))))

(defun niwa-workspace-schedule-list (workspace)
  "Return WORKSPACE's workspace schedules, oldest first."
  (niwa-workspace-schedule--list workspace nil))

(defun niwa-workspace-schedule--inspect-record (bytes)
  "Return a single record from BYTES, never a prefix of a damaged store."
  (let ((read-circle nil))
    (ignore-errors
      (pcase-let ((`(,entry . ,end) (read-from-string bytes)))
        (unless (string-match-p "[^ \t\r\n]" bytes end) entry)))))

(defun niwa-workspace-schedule--paths (directory regexp inspect)
  "List DIRECTORY paths matching REGEXP, proving absence for INSPECT."
  (if (not inspect) (niwa-session-control-fs-list-directory directory regexp)
    ;; Preserve the distinction between an empty listing and a failed parent lookup.
    (let ((dir (niwa-session-control-fs-physical-path directory)))
      (condition-case err
          (cl-loop for name in (niwa-session-control-fs-program-value
                                (car (niwa-session-control-fs-run-program
                                      (list (list :op 'list-directory :path dir)))))
                   when (string-match-p regexp name) collect (expand-file-name name dir))
        (niwa-session-control-fs-absent
         (unless (niwa-session-control-fs-prove-absent dir) (signal (car err) (cdr err))))))))

(defun niwa-workspace-schedule--list (workspace incomplete &optional id)
  "List WORKSPACE schedules or only ID, calling INCOMPLETE for inspection skips."
  (let (schedules)
    (dolist (directory (if id (list (niwa-workspace-schedule--path workspace (niwa-workspace-schedule--id id)))
                         (niwa-workspace-schedule--paths
                          (niwa-workspace-schedule--path workspace) "\\`s-[0-9a-f]\\{6\\}\\'" incomplete)))
      (let* ((file (file-name-concat directory "schedule.eld"))
             (entry (if incomplete
                        (condition-case nil
                            (niwa-workspace-schedule--inspect-record (niwa-session-control-fs-read-file file))
                          ((file-error niwa-session-control-fs-absent) nil))
                      (car (niwa-workspace-schedule--read file)))))
        (if (and (niwa-workspace-schedule-entry-p entry)
                 (equal (plist-get entry :id) (file-name-nondirectory directory)))
            (push entry schedules)
          (when incomplete (funcall incomplete)))))
    (sort schedules (lambda (a b) (< (plist-get a :created-at) (plist-get b :created-at))))))

(defun niwa-workspace-schedule-get (workspace id)
  "Return WORKSPACE's workspace schedule ID, or nil.
Signal for an ID that is not a canonical schedule id."
  (let ((entry (car (niwa-workspace-schedule--read
                     (niwa-workspace-schedule--path
                      workspace (niwa-workspace-schedule--id id) "schedule.eld")))))
    (and (niwa-workspace-schedule-entry-p entry)
         (equal id (plist-get entry :id))
         entry)))

(defun niwa-workspace-schedule-wake-state (workspace id)
  "Return `current', `deleted', or `unknown' for WORKSPACE schedule ID.
Only a proven deletion permits discarding its queued watchdog wake."
  (condition-case nil
      (cond ((niwa-workspace-schedule-get workspace id) 'current)
            ((niwa-session-control-fs-prove-absent
              (niwa-workspace-schedule--path workspace id "schedule.eld")) 'deleted)
            (t 'unknown))
    (error 'unknown)))

(defun niwa-workspace-schedule-runs (workspace id)
  "Return the run records of WORKSPACE's schedule ID, oldest first."
  (niwa-workspace-schedule--runs workspace id nil))

(defun niwa-workspace-schedule--runs (workspace id incomplete &optional at)
  "Read WORKSPACE schedule ID's runs or only the run AT a given epoch.
For inspection, verify each record's identity and call INCOMPLETE on
mismatch.  Recovery still sees every structurally valid record."
  (let* ((paths (if at (list (niwa-workspace-schedule--run-path workspace id at))
                  (niwa-workspace-schedule--paths
                   (niwa-workspace-schedule--path
                    workspace (niwa-workspace-schedule--id id) "runs")
                   "\\`[0-9]+\\.eld\\'" incomplete)))
         (results (and paths
                       (niwa-session-control-fs-run-program
                        (mapcar (lambda (path) (list :op 'read :path path :optional t))
                                paths))))
         runs)
    (cl-loop for path in paths for result in results do
             (if-let* (((eq 'ok (plist-get result :status)))
                       (bytes (niwa-session-control-fs-program-value result))
                       (run (if incomplete (niwa-workspace-schedule--inspect-record bytes)
                              (niwa-workspace-schedule--parse bytes)))
                       ((niwa-workspace-schedule-run-p run))
                       ((or (not incomplete)
                            (and (equal id (plist-get run :schedule-id))
                                 (equal (file-name-nondirectory path) (format "%d.eld" (plist-get run :scheduled-at)))
                                 (symbolp (plist-get run :outcome))
                                 (integerp (or (plist-get run :settled-at) 0))))))
                 (push run runs)
               (when incomplete (funcall incomplete))))
    (sort runs (lambda (a b) (< (plist-get a :scheduled-at) (plist-get b :scheduled-at))))))

(defun niwa-workspace-schedule-cleanup-runs (workspace cutoff)
  "Remove recognized runs settled before CUTOFF from WORKSPACE's history."
  (dolist (job (seq-remove #'niwa-workspace-schedule--needs-overlap-index-p
                           (niwa-workspace-schedule-list workspace)))
    (let* ((id (plist-get job :id))
           (file (niwa-workspace-schedule--path workspace id "schedule.eld"))
           (paths (niwa-session-control-fs-list-directory
                   (niwa-workspace-schedule--path workspace id "runs") "\\`[0-9]+\\.eld\\'")))
      (let ((old (cl-remove-if-not
                  (lambda (p)
                    (let ((at (string-to-number (file-name-nondirectory p))))
                      (and (< at cutoff) (not (eql at (plist-get job :last-scheduled-at)))
                           (not (eql at (plist-get job :last-claimed-at)))))) paths)))
        (dolist (batch (seq-partition old 64))
          (let ((results (niwa-session-control-fs-run-program
                          (mapcar (lambda (p) (list :op 'read :path p :optional t)) batch)))
                proofs deletes)
            (cl-loop for p in batch for result in results
                     when (eq 'ok (plist-get result :status)) do
                     (let* ((bytes (niwa-session-control-fs-program-value result))
                            (run (niwa-workspace-schedule--parse bytes))
                            (at (and (niwa-workspace-schedule-run-p run) (plist-get run :scheduled-at)))
                            (proof (list :op 'verify :path p :content bytes)))
                       (when (and at (equal id (plist-get run :schedule-id))
                                  (equal p (niwa-workspace-schedule--run-path workspace id at))
                                  (equal bytes (niwa-workspace-schedule--bytes run))
                                  ;; On the first firing, the run can land before the job update.
                                  (or (plist-member job :last-claimed-at)
                                      (not (niwa-workspace-schedule--overlap-candidate-p run)))
                                  (memq (plist-get run :status) niwa-workspace-schedule-run-statuses)
                                  (memq (plist-get run :outcome)
                                        '(done failed skipped expired delivered coalesced))
                                  (integerp (plist-get run :settled-at))
                                  (< (plist-get run :settled-at) cutoff))
                         (push proof proofs)
                         (push (list :op 'delete-file :path p) deletes))))
            (when deletes
              (niwa-workspace-schedule--commit
               workspace (cons (list :op 'verify :path file :content (niwa-workspace-schedule--bytes job))
                               (nconc proofs deletes))))))))))

(defun niwa-workspace-schedule--update-file (workspace path valid-p function &optional slot-p)
  "Replace store file PATH of WORKSPACE with FUNCTION's result.
FUNCTION receives a copy of the current value and returns the new one; an
`equal' result writes nothing.  VALID-P must accept the result.  A value
changed meanwhile by another writer is read again and FUNCTION called again.
When SLOT-P says a value counts against capacity and the new one does but
the current one does not, the change is admitted within capacity.  Return
the committed value."
  (cl-loop
   repeat 5
   do (pcase-let* ((`(,value . ,bytes)
                    (or (niwa-workspace-schedule--read path)
                        (signal 'niwa-workspace-schedule-missing (list path))))
                   (new (funcall function (copy-tree value)))
                   (operations (list (list :op 'verify :path path :content bytes)
                                     (list :op 'write :path path
                                           :content (niwa-workspace-schedule--bytes new)))))
        (cond
         ((equal new value) (cl-return value))
         ((not (funcall valid-p new)) (error "Invalid schedule record: %S" new))
         ((not (niwa-workspace-schedule--commit
                workspace
                (if (and slot-p (funcall slot-p new) (not (funcall slot-p value)))
                    (append (niwa-workspace-schedule-admit workspace) operations)
                  operations)
                :old (and slot-p value) :new (and slot-p new)))
          (niwa-workspace-schedule--refresh workspace)
          (cl-return new))))
   finally (error "Schedule record %s keeps changing; try again" path)))

(defun niwa-workspace-schedule-update (workspace id function)
  "Replace WORKSPACE's schedule ID with FUNCTION's result and return it.
FUNCTION receives the current schedule and returns the new one, and may be
called again when another writer changed it meanwhile.  The scheduler and
index follow the committed schedule; no session is needed.  A change that
makes a finished or expired schedule active or paused again must fit
within `niwa-workspace-schedule-max'."
  (niwa-workspace-schedule--update-file
   workspace (niwa-workspace-schedule--path
              workspace (niwa-workspace-schedule--id id) "schedule.eld")
   (lambda (entry)
     (and (niwa-workspace-schedule-entry-p entry) (equal id (plist-get entry :id))))
   (lambda (entry)
     (niwa-implementation-policy-require-current (plist-get entry :policy))
     (funcall function entry))
   #'niwa-workspace-schedule--holds-slot-p))

(defun niwa-workspace-schedule-update-run (workspace id scheduled-at function)
  "Replace the record of WORKSPACE's schedule ID run due at SCHEDULED-AT.
FUNCTION receives the current record and returns the new one, as for
`niwa-workspace-schedule-update'.  Return the committed record."
  (niwa-workspace-schedule--update-file
   workspace (niwa-workspace-schedule--run-path workspace id scheduled-at)
   #'niwa-workspace-schedule-run-p function))

(defun niwa-workspace-schedule-delete (workspace id)
  "Delete WORKSPACE's schedule ID and its run records.
Stop its active local tick if the job is a watchdog."
  (let* ((directory (niwa-workspace-schedule--path workspace (niwa-workspace-schedule--id id)))
         (file (file-name-concat directory "schedule.eld"))
         (deleted
          (cl-loop repeat 5
                   for (job . bytes) = (niwa-workspace-schedule--read file)
                   unless (niwa-workspace-schedule-entry-p job)
                   do (user-error "No workspace schedule with id %s" id)
                   unless (niwa-workspace-schedule--commit
                           workspace (list (list :op 'verify :path file :content bytes)
                                           (list :op 'delete-directory :path directory)) :old job)
                   return job
                   finally (error "Schedule record %s keeps changing; try again" file))))
    (unwind-protect (niwa-workspace-schedule--refresh workspace)
      (when (plist-get deleted :watchdog-scope)
        (niwa-watchdog-stop-tick workspace deleted)))))


;;
;;; Proposals

(defun niwa-workspace-schedule--new-id (workspace)
  "Return a workspace schedule identity unused in WORKSPACE."
  (let (id)
    (while (or (null id) (niwa-workspace-schedule-get workspace id))
      (setq id (format "s-%06x" (random #x1000000))))
    id))

(defun niwa-workspace-schedule--session-id-p (id)
  "Return non-nil when ID is safe to use as a saved session directory name."
  (and (stringp id) (string-match-p "\\`[[:alnum:]_-]+\\'" id)))

(defun niwa-workspace-schedule-propose (args &optional previous)
  "Return the schedule ARGS describe, without storing it, or signal `user-error'.
ARGS is a plist of `:name', `:prompt', `:when' and `:expires' (timing
texts; see `niwa-schedule-parse-expiry'), `:preset' (a symbol, default
`niwa-unattended-default-preset', else `niwa-standard') and `:policy' (an
implementation policy).  `:mode' is
`fresh' (default) or `bound' and is fixed at creation; `:session-id' names
the saved session to bind, leaving first firing to create it if omitted.  For a
change, PREVIOUS is the stored schedule and supplies whatever ARGS omits;
it keeps its timing and next run unless ARGS gives `:when', and an
`:expires' of \"never\" removes its expiry.  Workspace schedules have no
default expiry."
  (let* ((now (niwa-schedule-now))
         (field (lambda (key) (or (plist-get args key) (plist-get previous key))))
         (name (string-trim (or (funcall field :name) "")))
         (prompt (string-trim (or (funcall field :prompt) "")))
         (when-text (plist-get args :when))
         (timing (if when-text
                     (niwa-schedule-parse-timing when-text now)
                   (plist-get previous :timing)))
         (due (if when-text
                  (niwa-schedule-next-run timing now)
                (plist-get previous :due)))
         (expires (plist-get args :expires))
         (expires-at (if expires
                         (niwa-schedule-parse-expiry expires now)
                       (plist-get previous :expires-at)))
         (preset (or (funcall field :preset) (niwa-workspace-schedule-default-preset)))
         (policy (funcall field :policy))
         (mode (or (funcall field :mode) 'fresh))
         (session-id (funcall field :session-id))
         (status (cond ((null previous) 'active)
                       ((eq 'paused (plist-get previous :status)) 'paused)
                       (t 'active))))
    (when (string-empty-p name)
      (user-error "A workspace schedule needs a name"))
    (when (or (> (length name) niwa-workspace-schedule-max-name-length)
              (string-match-p "[[:cntrl:]]" name))
      (user-error "Schedule name must be one line of at most %d characters"
                  niwa-workspace-schedule-max-name-length))
    (when (string-empty-p prompt)
      (user-error "A workspace schedule needs a prompt"))
    (when (> (length prompt) niwa-schedule-max-note-length)
      (user-error "Schedule prompt exceeds %d characters" niwa-schedule-max-note-length))
    (unless timing
      (user-error "A workspace schedule needs `when'"))
    (unless (and due (or (> due now) (and (not when-text) (plist-get previous :hold-reason))))
      (user-error "This schedule has no future run; give a new `when'"))
    (when (and expires-at (<= expires-at due))
      (user-error "Schedule expiry %s is not after its next run %s"
                  (niwa-schedule-format-time expires-at)
                  (niwa-schedule-format-time due)))
    (unless (and (symbolp preset) (assq preset (bound-and-true-p niwa-preset--registry)))
      (user-error "Unknown preset %s" preset))
    (unless (and policy (ignore-errors (niwa-implementation-policy-validate policy)))
      (user-error "A workspace schedule needs a model"))
    (unless (memq mode '(fresh bound)) (user-error "Unknown schedule mode %s" mode))
    (when (and previous (not (eq mode (or (plist-get previous :mode) 'fresh))))
      (user-error "Schedule mode is fixed at creation"))
    (when (and session-id (not (and (eq mode 'bound)
                                    (niwa-workspace-schedule--session-id-p session-id))))
      (user-error "A saved session ID requires bound mode"))
    (append (list :id (or (plist-get previous :id) (format "s-%06x" (random #x1000000)))
                  :name name
                  :prompt prompt
                  :timing timing
                  :created-at (or (plist-get previous :created-at) now)
                  :due due
                  :expires-at expires-at
                  :preset preset
                  :policy (niwa-implementation-policy-validate policy)
                  :mode mode :session-id session-id
                  :overlap 'skip
                  :status status)
            ;; Keys owned by other modules survive a change.
            (cl-loop for (key value) on previous by #'cddr
                     unless (memq key '(:id :name :prompt :timing :created-at :due
                                            :expires-at :preset :policy :mode :session-id :overlap :status))
                     append (list key value)))))

(defun niwa-workspace-schedule-create (workspace entry)
  "Store proposed schedule ENTRY in WORKSPACE and return the stored entry.
ENTRY comes from `niwa-workspace-schedule-propose'.
A workspace holds up to `niwa-workspace-schedule-max'
active or paused schedules."
  (let ((entry (if (niwa-workspace-schedule-get workspace (plist-get entry :id))
                   (plist-put (copy-sequence entry) :id
                              (niwa-workspace-schedule--new-id workspace))
                 entry)))
    (unless (niwa-workspace-schedule-entry-p entry)
      (error "Invalid workspace schedule: %S" entry))
    (niwa-session-control-fs-make-directory
     (niwa-workspace-schedule--path workspace (plist-get entry :id) "runs") t)
    (cl-loop
     repeat 5
     for status = (niwa-workspace-schedule--commit
                   workspace
                   (append (niwa-workspace-schedule-admit workspace (plist-get entry :id)
                                                          (plist-get entry :watchdog-scope))
                           (list (list :op 'create
                                       :path (niwa-workspace-schedule--path
                                              workspace (plist-get entry :id) "schedule.eld")
                                       :content (niwa-workspace-schedule--bytes entry))))
                   :new entry)
     until (null status)
     when (eq status 'conflict)
     do (error "Workspace schedule %s already exists" (plist-get entry :id))
     finally (when status (error "Workspace schedules keep changing; try again")))
    (niwa-workspace-schedule--refresh workspace)
    entry))


;;
;;; Scheduling

(defun niwa-workspace-schedule--root (workspace)
  "Return WORKSPACE's root in the one spelling runs and the index store."
  (niwa-schedule--directory-key (niwa-workspace-root workspace)))

(defun niwa-workspace-schedule-workspace (root)
  "Return the workspace whose root is ROOT."
  (with-temp-buffer
    (setq default-directory (file-name-as-directory root))
    (or (niwa-workspace) (error "No niwa workspace at %s" root))))

(defun niwa-workspace-schedule--index-file (root)
  "Return the index file naming workspace ROOT."
  (file-name-concat (niwa-schedule-workspace-index-directory)
                    (concat (md5 root) ".eld")))

(defun niwa-workspace-schedule--index (root)
  "Name workspace ROOT in the index unless it already is."
  (let ((file (niwa-workspace-schedule--index-file root)))
    (unless (file-exists-p file)
      (make-directory (file-name-directory file) t)
      (with-temp-file file (prin1 root (current-buffer))))))

(defun niwa-workspace-schedule--needs-overlap-index-p (job)
  "Return non-nil if JOB has fired but has no overlap index."
  (and (plist-get job :last-scheduled-at) (not (plist-member job :last-claimed-at))))

(defvar niwa-workspace-schedule--restore-retries nil
  "Earliest mailbox restore retry by workspace root.")

(defun niwa-workspace-schedule--refresh (workspace)
  "Schedule WORKSPACE's earliest active schedule and index the workspace.
Return its due time, or nil when nothing is active.  Only startup restore
removes index entries: two Emacs instances sharing `niwa-user-dir' could
otherwise drop each other's entry."
  (let* ((root (niwa-workspace-schedule--root workspace))
         (active (cl-loop for job in (niwa-workspace-schedule-list workspace)
                          for id = (plist-get job :id)
                          if (niwa-workspace-schedule--needs-overlap-index-p job)
                          do (niwa--warn-once
                              root (list 'schedule-overlap-index id)
                              "Schedule %s left untouched: missing overlap index. Close Niwa and run scripts/migrate-sessions.el on the project" id)
                          else when (eq 'active (plist-get job :status)) collect job))
         (due (and active (cl-loop for job in active minimize (plist-get job :due))))
         (retry (alist-get root niwa-workspace-schedule--restore-retries nil nil #'equal)))
    (when retry (setq due (if due (min due retry) retry)))
    (setq niwa-schedule--workspaces
          (cl-remove root niwa-schedule--workspaces :key #'car :test #'equal))
    (when due
      (push (cons root due) niwa-schedule--workspaces))
    (condition-case err
        (when due (niwa-workspace-schedule--index root))
      (error
       (niwa-diagnostic-warning
        root 'niwa
        (format "Workspace schedule index for %s could not be updated: %s"
                root (error-message-string err))
        :warning)))
    (niwa-schedule--rearm)
    (niwa-schedule--publish-pending root nil nil active)
    (run-hook-with-args 'niwa-workspace-schedule-changed-functions workspace)
    due))

(defun niwa-workspace-schedule--restore-workspace (workspace)
  "Reconcile WORKSPACE's runs and timer.  Return non-nil if still indexed."
  (let ((root (niwa-workspace-schedule--root workspace)) pending retry)
    (dolist (job (niwa-workspace-schedule-list workspace))
      (pcase (niwa-workspace-schedule--restore-job workspace job)
        ('retry (setq retry t))
        ('pending (setq pending t))))
    (setf (alist-get root niwa-workspace-schedule--restore-retries nil t #'equal)
          (and retry (+ (niwa-schedule-now) niwa-schedule-retry-delay)))
    (or (niwa-workspace-schedule--refresh workspace)
        (when pending
          (niwa-workspace-schedule--index root)
          t))))

(cl-defun niwa-workspace-schedule--restore-job (workspace job)
  "Restore JOB in WORKSPACE, returning `retry', `pending' or nil."
  (when (niwa-workspace-schedule--needs-overlap-index-p job)
    (cl-return-from niwa-workspace-schedule--restore-job 'pending))
  (let* ((id (plist-get job :id))
         (bound (eq 'bound (plist-get job :mode)))
         (_ (when (and bound (eq 'paused (plist-get job :status)))
              (cl-return-from niwa-workspace-schedule--restore-job nil)))
         (runs (cl-remove-if (lambda (run) (plist-get run :outcome))
                             (niwa-workspace-schedule-runs workspace id)))
         (targets (and bound (seq-group-by (lambda (run) (plist-get run :session-id)) runs)))
         (mailboxes (cl-loop for (sid . pending) in targets when sid
                             collect (cons sid (niwa-workspace-schedule--reoffer-bound workspace sid pending))))
         pending)
    (dolist (run runs)
      (let ((unread (cdr (assoc (plist-get run :session-id) mailboxes))))
        (unless (cond
                 ((eq unread 'retry) nil)
                 ((eq unread 'deleted)
                  (niwa-workspace-schedule--account workspace run 'failed nil "Bound session was deleted"))
                 ((member (niwa-workspace-schedule--mail-id run) unread) nil)
                 ((eq (plist-get run :status) 'mailed)
                  ;; An ordinary user turn can read the note too.
                  (niwa-workspace-schedule--account workspace run 'delivered))
                 (t (niwa-workspace-schedule-reconcile-run workspace run)))
          (setq pending t))))
    (cond ((rassq 'retry mailboxes) 'retry) (pending 'pending))))

(defun niwa-workspace-schedule--prune (workspace file)
  "Delete WORKSPACE's index FILE after its store read as inactive.
The store is read again afterwards, as `niwa-schedule--prune' does for
wake-ups: a schedule another Emacs committed in between is indexed again,
and a re-read that signals puts the entry back before the error propagates."
  (delete-file file)
  (let (confirmed)
    (unwind-protect
        (progn (niwa-workspace-schedule--restore-workspace workspace)
               (setq confirmed t))
      (unless confirmed
        (niwa-workspace-schedule--index (niwa-workspace-schedule--root workspace))))))

;;;###autoload
(defun niwa-workspace-schedule-restore ()
  "Schedule the active workspace schedules of every indexed workspace.
Run at startup.  A missing index is empty.  Only entries proven stale are
removed: malformed ones, and those whose workspace is provably gone or whose
readable store holds no active schedule.  An entry that cannot be read now
is kept."
  (let ((inhibit-interaction t))
    (dolist (file (condition-case nil
                      (directory-files (niwa-schedule-workspace-index-directory) t "\\.eld\\'")
                    (file-missing nil)))
      (let (root)
        (condition-case err
            (progn
              ;; An unreadable entry file signals here and is kept.
              (setq root (with-temp-buffer
                           (insert-file-contents file)
                           (ignore-errors (read (current-buffer)))))
              (cond
               ((not (stringp root)) (delete-file file))
               ((niwa-schedule--absent-p root)
                (delete-file file)
                (niwa-schedule--publish-pending (directory-file-name root) nil nil nil))
               ((not (file-accessible-directory-p root))
                (error "%s is not reachable" root))
               (t (let ((workspace (niwa-workspace-schedule-workspace root)))
                    (unless (niwa-workspace-schedule--restore-workspace workspace)
                      (niwa-workspace-schedule--prune workspace file))))))
          (error
           (niwa-diagnostic-warning
            'global 'niwa
            (format "Workspace schedules of %s were not restored: %s"
                    (or root file) (error-message-string err))
            :warning)))))))

(defun niwa-workspace-schedule-run-due (root now)
  "Fire workspace ROOT's schedules due by clock seconds NOW.
A schedule that fails to fire is retried after `niwa-schedule-retry-delay'."
  (condition-case err
      (let ((workspace (niwa-workspace-schedule-workspace root))
            failed)
        (when (<= (or (alist-get root niwa-workspace-schedule--restore-retries nil nil #'equal)
                      (1+ now)) now)
          (niwa-workspace-schedule--restore-workspace workspace))
        (dolist (schedule (niwa-workspace-schedule-list workspace))
          (when (and (eq 'active (plist-get schedule :status))
                     (<= (plist-get schedule :due) now))
            (condition-case err
                (when (eq 'held (niwa-workspace-schedule--fire workspace (plist-get schedule :id) now))
                  (setq failed t))
              (error
               (setq failed t)
               (niwa-diagnostic-warning
                root 'niwa
                (format "Workspace schedule %s did not fire: %s; retrying in %ds"
                        (plist-get schedule :name) (error-message-string err)
                        niwa-schedule-retry-delay)
                :warning)))))
        ;; The failed schedule is still due, so its past due time would
        ;; re-arm the timer at once.
        (when (and (niwa-workspace-schedule--refresh workspace) failed)
          (setf (alist-get root niwa-schedule--workspaces nil nil #'equal)
                (+ now niwa-schedule-retry-delay))
          (niwa-schedule--rearm)))
    (niwa-implementation-policy-migration-required
     (niwa-diagnostic-warning root 'niwa (error-message-string err) :warning))
    (error
     (push (cons root (+ now niwa-schedule-retry-delay)) niwa-schedule--workspaces)
     (niwa-diagnostic-warning
      root 'niwa
      (format "Workspace schedules of %s could not be read (%s); retrying in %ds"
              root (error-message-string err) niwa-schedule-retry-delay)
      :warning))))


;;
;;; Runs

(defun niwa-workspace-schedule--overlap-candidate-p (run)
  "Return non-nil when RUN has a session or may still launch one."
  (or (plist-get run :session-id) (eq 'claimed (plist-get run :status))))

(defun niwa-workspace-schedule--previous-run (workspace schedule)
  "Return the last overlap candidate of SCHEDULE in WORKSPACE."
  (cl-loop for key in '(:last-scheduled-at :last-claimed-at)
           for at = (plist-get schedule key)
           for run = (and at (car (niwa-workspace-schedule--read
                                   (niwa-workspace-schedule--run-path
                                    workspace (plist-get schedule :id) at))))
           when (and (niwa-workspace-schedule-run-p run)
                     (niwa-workspace-schedule--overlap-candidate-p run)) return run))

(defun niwa-workspace-schedule--previous-busy-p (workspace run due)
  "Return non-nil when RUN in WORKSPACE still blocks the firing at DUE."
  (when run
    (if-let* ((session-id (plist-get run :session-id))
              (open (cl-find-if
                     (lambda (entry)
                       (equal session-id (niwa-session-session-id
                                          (buffer-local-value 'niwa--session (cdr entry)))))
                     (niwa--workspace-sessions workspace))))
        (or (buffer-local-value 'niwa-workspace-schedule--run-active (cdr open))
            (niwa-turn-busy-p (cdr open)))
      (niwa-workspace-schedule-run-blocks-p workspace run due))))

(autoload 'niwa-watchdog-check-state "niwa-watchdog")

(defun niwa-workspace-schedule--fire (workspace id now)
  "Fire WORKSPACE's schedule ID, due by clock seconds NOW, at most once.
Return the recorded run, or nil when there was nothing to fire or another
Emacs fired it.  Return `held' when a retry is needed before firing."
  (cl-loop
   repeat 5
   do (pcase-let* ((path (niwa-workspace-schedule--path workspace id "schedule.eld"))
                   (`(,schedule . ,bytes) (niwa-workspace-schedule--read path)))
        (unless (and (niwa-workspace-schedule-entry-p schedule)
                     (not (niwa-workspace-schedule--needs-overlap-index-p schedule))
                     (eq 'active (plist-get schedule :status))
                     (<= (plist-get schedule :due) now))
          (cl-return nil))
        (let* ((due (plist-get schedule :due))
               (expires (plist-get schedule :expires-at))
               (late (and expires (> now expires)))
               (watchdog (and (not late) (plist-get schedule :watchdog-scope)
                              (niwa-watchdog-check-state workspace schedule)))
               (quiet (eq watchdog 'quiet))
               (bound (eq 'bound (plist-get schedule :mode)))
               (target (and bound (not (or late quiet (eq watchdog 'unreadable)))
                            (plist-get schedule :session-id)
                            (niwa-workspace-schedule--bound-target workspace (plist-get schedule :session-id))))
               (previous (unless (and bound (plist-get schedule :session-id))
                           (niwa-workspace-schedule--previous-run workspace schedule)))
               (next (and (not late) (niwa-schedule-next-run (plist-get schedule :timing) now)))
               (status (cond (late 'expired)
                             ((null next) 'finished)
                             ((and expires (> next expires)) 'expired)
                             (t 'active)))
               (updated (plist-put (plist-put (plist-put (copy-sequence schedule)
                                                         :status status)
                                              :due (and (eq status 'active) next))
                                   :last-scheduled-at due))
               (run (list :schedule-id id :scheduled-at due :fired-at now
                          :status (cond (late 'expired)
                                        (quiet 'skipped)
                                        ((niwa-workspace-schedule--previous-busy-p workspace previous due)
                                         'skipped)
                                        (t 'claimed)))))
          (when-let* ((hold (or (and (eq watchdog 'unreadable) 'watchdog-chat-unreadable)
                                (and (symbolp target) target))))
            (cl-return (and (niwa-workspace-schedule--hold workspace path bytes schedule hold)
                            (not (eq hold 'deleted)) 'held)))
          (cl-remf updated :hold-reason)
          ;; Keep the candidate if this run skips or never acquires a session.
          (setf (plist-get updated :last-claimed-at) (plist-get previous :scheduled-at))
          (when (eq 'claimed (plist-get run :status))
            (setf (plist-get run :holder) (niwa-session-durability--holder))
            (when (bufferp target)
              (setf (plist-get run :session-id) (plist-get schedule :session-id))))
          (pcase (niwa-workspace-schedule--commit
                  workspace
                  (list (list :op 'verify :path path :content bytes)
                        (list :op 'create
                              :path (niwa-workspace-schedule--run-path workspace id due)
                              :content (niwa-workspace-schedule--bytes run))
                        (list :op 'write :path path
                              :content (niwa-workspace-schedule--bytes updated)))
                  :old schedule :new updated)
            ('mismatch nil)
            ('absent (cl-return nil))
            ;; This run was recorded by a firing whose schedule write never
            ;; landed, so nobody launched it: move the schedule on and settle
            ;; the run, which no later firing of a one-shot would retire.
            ('conflict
             (unless (eq 'mismatch (niwa-workspace-schedule--commit
                                    workspace
                                    (list (list :op 'verify :path path :content bytes)
                                          (list :op 'write :path path
                                                :content (niwa-workspace-schedule--bytes
                                                          updated)))
                                    :old schedule :new updated))
               (when-let* ((recorded (car (niwa-workspace-schedule--read
                                           (niwa-workspace-schedule--run-path workspace id due))))
                           ((not (plist-get recorded :outcome))))
                 (run-hook-with-args 'niwa-workspace-schedule-fired-functions
                                     workspace recorded))
               (cl-return nil)))
            (_
             (cl-return
              (if (and bound (eq 'claimed (plist-get run :status)))
                  (niwa-workspace-schedule--deliver-bound workspace updated run target)
                (when (eq 'claimed (plist-get run :status))
                  (setq run (niwa-workspace-schedule--launch workspace updated run)))
                (run-hook-with-args 'niwa-workspace-schedule-fired-functions workspace run)
                run))))))
   finally (error "Schedule %s keeps changing while it fires" id)))

(defun niwa-workspace-schedule--record (workspace run &rest keys)
  "Store KEYS into claimed RUN of WORKSPACE and return the committed record."
  (niwa-workspace-schedule-update-run
   workspace (plist-get run :schedule-id) (plist-get run :scheduled-at)
   (lambda (current)
     (unless (and (plist-member keys :status) (plist-get current :outcome))
       (cl-loop for (key value) on keys by #'cddr
                do (setq current (plist-put current key value))))
     current)))

(defun niwa-workspace-schedule--prompt (schedule run)
  "Return the first message of SCHEDULE's RUN, noting a late start."
  (let ((late (- (plist-get run :fired-at) (plist-get run :scheduled-at))))
    (if (< late niwa-schedule-overdue-threshold)
        (plist-get schedule :prompt)
      (format "%s\n\n(Scheduled for %s; started overdue by %s.)"
              (plist-get schedule :prompt)
              (niwa-schedule-format-time (plist-get run :scheduled-at))
              (niwa--duration-label late)))))

(defun niwa-workspace-schedule--bound-target-present-p (workspace id)
  "Test whether WORKSPACE's bound session ID exists, signalling on access errors."
  (let ((path (file-name-concat (niwa-session-artifacts-sessions-dir workspace) id)))
    (or (niwa-session-control-fs-path-exists-p path)
        (unless (niwa-session-control-fs-prove-absent path)
          (error "Cannot confirm absence of bound session %s" id)))))

(defun niwa-workspace-schedule--bound-target (workspace id)
  "Resume WORKSPACE's session ID headlessly, or return the reason it is held."
  (condition-case nil
      (let* ((inhibit-interaction t)
             (existing (buffer-list))
             (buffer (niwa-session-persistence-resume-id workspace id))
             (session (niwa-schedule--session buffer)))
        (cond
         (session (if (and (equal id (niwa-session-session-id session))
                           (eq workspace (niwa-session-workspace session))) buffer 'unreadable))
         (buffer
          (unless (memq buffer existing)
            (let ((kill-buffer-query-functions nil)) (kill-buffer buffer)))
          'unavailable)
         ((niwa-workspace-schedule--bound-target-present-p workspace id) 'unreadable)
         (t 'deleted)))
    (error 'unreadable)))

(defun niwa-workspace-schedule--hold (workspace path bytes job reason)
  "Hold JOB with REASON if PATH in WORKSPACE still matches BYTES.
Confirmed deletion pauses the job until the owner resumes it."
  (let ((old (copy-sequence job))
        (text (if (eq reason 'watchdog-chat-unreadable)
                  "Saved workspace chat outcome cannot be read; retrying"
                (format "Bound session %s %s" (plist-get job :session-id)
                        (pcase reason
                          ('deleted "was deleted; restore it before resuming the job")
                          ('unreadable "or its store is unreadable")
                          (_ "is unavailable for writing"))))))
    (or (and (not (eq reason 'deleted)) (equal text (plist-get job :hold-reason)))
        (progn
          (when (eq reason 'deleted)
            (setf (plist-get job :status) 'paused))
          (setf (plist-get job :hold-reason) text)
          (unless (niwa-workspace-schedule--commit
                   workspace (list (list :op 'verify :path path :content bytes)
                                   (list :op 'write :path path :content
                                         (niwa-workspace-schedule--bytes job))) :old old :new job)
            (niwa-diagnostic-warning (niwa-workspace-schedule--root workspace) 'niwa
                                     (format "Schedule %s held: %s" (plist-get job :name) text) :warning)
            t)))))

(defun niwa-workspace-schedule--offer-bound (session buffer)
  "Offer committed schedule mail to SESSION in BUFFER at its normal boundary."
  (niwa-agent-control-notify
   session (list 'root-wake buffer)
   (lambda () (niwa-pending-inputs-offer-root-event session buffer))))

(defun niwa-workspace-schedule--reoffer-bound (workspace session-id runs)
  "Reoffer WORKSPACE's SESSION-ID mail for only the given unsettled RUNS.
Return unread IDs, `deleted' on confirmed absence, or `retry' if unavailable."
  (condition-case err
      (if (not (niwa-workspace-schedule--bound-target-present-p workspace session-id))
          'deleted
        (when-let* ((ids (niwa-session-persistence-published-unread-mail-ids workspace session-id t))
                    (unread (cl-remove-if-not (lambda (run) (member (niwa-workspace-schedule--mail-id run) ids)) runs)))
          (if-let* ((buffer (niwa-workspace-schedule--bound-target workspace session-id))
                    ((bufferp buffer))
                    (session (buffer-local-value 'niwa--session buffer)))
              (progn
                ;; The mailbox codec keeps unread mail, not its transient wake flag.
                (dolist (run unread)
                  (let ((mail-id (niwa-workspace-schedule--mail-id run)))
                    (niwa-agent-control-mark-wake session mail-id)
                    (niwa-workspace-schedule--associate-wake session mail-id run)))
                (niwa-workspace-schedule--offer-bound session buffer)
                ids)
            'retry)))
    (error
     (niwa-diagnostic-warning
      (niwa-workspace-schedule--root workspace) 'niwa
      (format "Schedule mailbox for %s could not be restored: %s" session-id (error-message-string err)) :warning)
     'retry)))

(defun niwa-workspace-schedule--mail-id (run)
  "Return the bound mailbox record ID for RUN."
  (or (plist-get run :mail-id)
      (format "%s:%d" (plist-get run :schedule-id) (plist-get run :scheduled-at))))

(defun niwa-workspace-schedule--associate-wake (session mail-id run)
  "Carry RUN's identity on SESSION's MAIL-ID into the next request context."
  (when-let* ((mail (niwa-agent-control-session-mail-record session mail-id)))
    (setf (plist-get mail :meta)
          (plist-put (copy-sequence (plist-get mail :meta)) :workspace-run-at (plist-get run :scheduled-at)))))

(defun niwa-workspace-schedule--deliver-bound (workspace job run buffer)
  "Deliver claimed RUN of WORKSPACE's bound JOB to BUFFER, creating it if needed."
  (let ((inhibit-interaction t) (id (plist-get job :id)))
    (condition-case err
        (progn
          (unless buffer
            (setq buffer (niwa-workspace-schedule--new-session workspace job run))
            (niwa-workspace-schedule-update
             workspace id
             (lambda (current)
               (unless (equal current job) (error "Schedule changed during session creation"))
               (plist-put current :session-id
                          (niwa-session-session-id (buffer-local-value 'niwa--session buffer))))))
          (let ((session (buffer-local-value 'niwa--session buffer)) coalesced)
            (unless (plist-get run :session-id)
              (setq run (niwa-workspace-schedule--record workspace run :session-id
                                                         (niwa-session-session-id session))))
            (niwa-agent-control-enqueue-wake-up
             session (plist-get job :prompt)
             (list :workspace-schedule id
                   :watchdog-scope (plist-get job :watchdog-scope)
                   :scheduled-at (niwa-schedule-format-time (plist-get run :scheduled-at))
                   :fired-at (niwa-schedule-format-time (plist-get run :fired-at)))
             (lambda (success failure)
               (let ((retry-id (and success coalesced (plist-get coalesced :id))))
                 ;; Once a failed attempt stops waking, the next cadence owns
                 ;; a new attempt on the same note, not another mailbox item.
                 (when (and retry-id (not (niwa-agent-control-mark-wake session retry-id)))
                   (setq retry-id nil))
                 (when retry-id (niwa-workspace-schedule--associate-wake session retry-id run))
                 (when success (niwa-workspace-schedule--offer-bound session buffer))
                 (run-hook-with-args
                  'niwa-workspace-schedule-fired-functions workspace
                  (niwa-workspace-schedule--record
                   workspace run :status (cond ((not success) 'setup-error)
                                               ((and coalesced (not retry-id)) 'coalesced)
                                               (t 'mailed))
                   :mail-id retry-id :error (and failure (error-message-string failure))))))
             (lambda (record)
               ;; Check under the mailbox gate, including tentative records in this batch.
               (setq coalesced
                     (cl-find-if (lambda (mail) (equal id (plist-get (plist-get mail :meta) :workspace-schedule)))
                                 (niwa-session-messages session)))
               (setf (plist-get record :id) (niwa-workspace-schedule--mail-id run))
               (not coalesced))))
          run)
      (error
       (let ((failed (niwa-workspace-schedule--record
                      workspace run :status 'setup-error :error (error-message-string err))))
         (run-hook-with-args 'niwa-workspace-schedule-fired-functions workspace failed)
         failed)))))

(defun niwa-workspace-schedule--new-session (workspace schedule run)
  "Create and save an undisplayed session for WORKSPACE's SCHEDULE and RUN."
  (let* ((base (format "%s %s" (plist-get schedule :name)
                       (format-time-string "%F %R" (plist-get run :scheduled-at))))
         (name base) (count 1) (policy (plist-get schedule :policy)))
    (while (assoc name (niwa--workspace-sessions workspace))
      (setq name (format "%s (%d)" base (cl-incf count))))
    (let ((buffer (niwa--chat-buffer name 'auto workspace (niwa-workspace-root workspace))))
      (with-current-buffer buffer
        (niwa-preset-apply (plist-get schedule :preset) buffer)
        (niwa-model-set-session-provider
         niwa--session (niwa-model-resolve-provider (plist-get policy :model-provider)) buffer)
        (niwa-model-set-session-effort niwa--session (plist-get policy :reasoning-effort) buffer)
        (niwa-session-artifacts-save niwa--session buffer nil t))
      buffer)))

(cl-defun niwa-workspace-schedule--launch (workspace schedule run)
  "Start claimed RUN of SCHEDULE in a new session of WORKSPACE.
The new session starts with the stored preset, model and effort.  It is
saved before its first message is submitted, without opening a window.
  Return the committed run record, `setup-error' on failure."
  (let ((inhibit-interaction t)
        (root (niwa-workspace-schedule--root workspace))
        buffer)
    (condition-case err
        (progn
          (let ((current (car (niwa-workspace-schedule--read
                               (niwa-workspace-schedule--run-path
                                workspace (plist-get run :schedule-id) (plist-get run :scheduled-at))))))
            (unless (and (eq 'claimed (plist-get current :status)) (not (plist-get current :outcome)))
              (cl-return-from niwa-workspace-schedule--launch current)))
          (setq buffer (niwa-workspace-schedule--new-session workspace schedule run))
          (with-current-buffer buffer
            (let ((session niwa--session))
              (setq run (niwa-workspace-schedule--record
                         workspace run :status 'launched
                         :session-id (niwa-session-session-id session)))
              (when (plist-get run :outcome)
                (cl-return-from niwa-workspace-schedule--launch run))
              (setq-local niwa-workspace-schedule-run
                          (list :workspace root :schedule-id (plist-get run :schedule-id)
                                :scheduled-at (plist-get run :scheduled-at)
                                :session-id (plist-get run :session-id))
                          niwa-workspace-schedule--run-active t)
              (niwa--submit-generated-turn
               (niwa-workspace-schedule--prompt schedule run)
               nil nil nil (list :turn-trigger 'workspace-schedule
                                 :workspace-schedule-run niwa-workspace-schedule-run))))
          run)
      (error
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq-local niwa-workspace-schedule--run-active nil)))
       (niwa-workspace-schedule--record
        workspace run :status 'setup-error :error (error-message-string err))))))

(defun niwa-workspace-schedule--turn-settled (outcome)
  "Record and report the current run session's first settled root request.
OUTCOME is its terminal outcome.  The record's `:settled-at' tells another
Emacs that the run no longer blocks the next one."
  (when (and niwa-workspace-schedule--run-active niwa-workspace-schedule-run)
    (setq-local niwa-workspace-schedule--run-active nil)
    (niwa-workspace-schedule-run-settled niwa-workspace-schedule-run outcome)
    (run-hook-with-args 'niwa-workspace-schedule-run-settled-functions
                        niwa-workspace-schedule-run outcome)))

(add-hook 'niwa-turn-settled-functions #'niwa-workspace-schedule--turn-settled)

(defun niwa-workspace-schedule-notify-receipt-file (session)
  "Return the notify receipt file for SESSION's active run, or nil.
Until its first root request settles, a run session's notices share one
receipt file per schedule, so a repeated notice from a later run is dropped."
  (when-let* ((buffer (niwa-session-root-buffer session))
              ((buffer-live-p buffer))
              ((buffer-local-value 'niwa-workspace-schedule--run-active buffer))
              (run (buffer-local-value 'niwa-workspace-schedule-run buffer)))
    (niwa-workspace-schedule--path (niwa-session-workspace session)
                                      (plist-get run :schedule-id)
                                      "notify-receipts.json")))

(defun niwa-workspace-schedule-record-notice ()
  "Mark the current root's active run as having emitted a notify notice."
  (when (and niwa-workspace-schedule--run-active niwa-workspace-schedule-run)
    (condition-case err
        (niwa-workspace-schedule--record
         (niwa-session-workspace niwa--session) niwa-workspace-schedule-run :notified t)
      (error (niwa-diagnostic-warning
              (niwa-diagnostic-scope niwa--session) 'niwa
              (format "Could not record the run's delivered notice: %s" (error-message-string err))
              :warning)))))

(provide 'niwa-workspace-schedule)
;;; niwa-workspace-schedule.el ends here
