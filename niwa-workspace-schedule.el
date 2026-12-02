;;; niwa-workspace-schedule.el --- Workspace schedules and their runs -*- lexical-binding: t -*-

;;; Commentary:

;; A workspace schedule is a schedule whose target is the workspace: each run
;; starts a new session with the schedule's prompt, base preset and
;; implementation policy.  The workspace state is the source of truth:
;;
;;   .niwa/schedules/ID/schedule.eld        the schedule
;;   .niwa/schedules/ID/runs/SECONDS.eld   one record per run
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
(require 'niwa-engine)
(require 'niwa-forge)
(require 'niwa-implementation-policy)
(require 'niwa-schedule)
(require 'niwa-session-control-fs)
(require 'niwa-structs)
(require 'niwa-workspace)

;; `niwa-chat'
(declare-function niwa-chat-create-fresh "niwa-chat" (name workspace workdir &optional launch))
(declare-function niwa-chat-discard-buffers "niwa-chat" (data-buffer &optional discard-modifications))
(declare-function niwa--submit-generated-turn "niwa-chat"
                  (prompt &optional display-text prompt-submission prepared-outcome trigger))
(declare-function niwa--workspace-sessions "niwa-chat" (workspace))
(autoload 'niwa-chat-create-fresh "niwa-chat")
(autoload 'niwa--submit-generated-turn "niwa-chat")
(autoload 'niwa--workspace-sessions "niwa-chat")

;; `niwa-dispatch'
(declare-function niwa-dispatch-install-run-tool "niwa-dispatch" (schedule prompt))
(autoload 'niwa-dispatch-install-run-tool "niwa-dispatch")

;; `niwa-dispatcher'
(defvar niwa-dispatcher-backend)

;; `niwa-dispatcher-support'
(declare-function niwa-dispatcher-validate-backend "niwa-dispatcher-support" (name))
(autoload 'niwa-dispatcher-validate-backend "niwa-dispatcher-support")
(declare-function niwa-dispatcher-require-timed-gptel-support "niwa-dispatcher-support"
                  (workdir preset backend))
(autoload 'niwa-dispatcher-require-timed-gptel-support "niwa-dispatcher-support")
(declare-function niwa-dispatcher-require-acp-support "niwa-dispatcher-support"
                  (workdir preset model &optional schedule))
(autoload 'niwa-dispatcher-require-acp-support "niwa-dispatcher-support")

;; `niwa-gptel-broker'
(declare-function niwa-gptel-broker-oauth-p "niwa-gptel-broker" (backend))
(autoload 'niwa-gptel-broker-oauth-p "niwa-gptel-broker")

;; `niwa-claude-code-self-test'
(declare-function niwa-claude-code-self-test-never-passed-p "niwa-claude-code-self-test" ())
(autoload 'niwa-claude-code-self-test-never-passed-p "niwa-claude-code-self-test")

;; `niwa-notice-store'
(declare-function niwa-notice-store-add "niwa-notice-store"
                  (workspace kind text key &rest args))
(autoload 'niwa-notice-store-add "niwa-notice-store")

;; `niwa-dispatcher-runs'
(declare-function niwa-dispatcher-settle-run "niwa-dispatcher-runs" (run outcome))
(autoload 'niwa-dispatcher-settle-run "niwa-dispatcher-runs")

(autoload 'niwa-merge-install-run-tool "niwa-merge")

;; `niwa-models'
(declare-function niwa-model-resolve-provider "niwa-models" (spec &optional noerror))
(autoload 'niwa-model-resolve-provider "niwa-models")
(declare-function niwa-model-set-session-effort "niwa-models"
                  (session effort &optional buffer))
(declare-function niwa-model-set-session-provider "niwa-models"
                  (session provider &optional buffer))
(autoload 'niwa-model-set-session-effort "niwa-models")
(autoload 'niwa-model-set-session-provider "niwa-models")

;; `niwa-permission-mode'
(declare-function niwa-permission-mode-transition "niwa-permission-mode" (mode))
(autoload 'niwa-permission-mode-transition "niwa-permission-mode")

;; `niwa-presets'
(declare-function niwa-preset-apply "niwa-presets" (name &optional buffer))
(defvar niwa-preset--registry)
(autoload 'niwa-preset-apply "niwa-presets")

;; `niwa-propose-checkout'
(autoload 'niwa-propose-checkout-prepare "niwa-propose-checkout")

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-save "niwa-session-artifacts"
                  (session buffer &optional settled force token))
(declare-function niwa-session-artifacts-sessions-dir "niwa-session-artifacts"
                  (workspace))
(autoload 'niwa-session-artifacts-save "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-sessions-dir "niwa-session-artifacts")

;; `niwa-session-durability'
(autoload 'niwa-session-durability--holder "niwa-session-durability")

;; `niwa-tool-propose'
(defvar niwa-propose-session-source)

;; `niwa-turn'
(declare-function niwa-turn-busy-p "niwa-turn" (&optional buffer))
(autoload 'niwa-turn-busy-p "niwa-turn")

(defconst niwa-workspace-schedule-max 50
  "Most active or paused workspace schedules one workspace may hold.")

(defconst niwa-workspace-schedule-max-name-length 80
  "Most characters a workspace schedule's name may contain.")

(defcustom niwa-workspace-schedule-owner-author-ids nil
  "Host owner's stable author ID by forge instance, as an alist of strings.
For example, ((\"github\" . \"1234\")); do not use account logins."
  :type '(alist :key-type string :value-type string)
  :group 'niwa)

(defconst niwa-workspace-schedule-event-kind-labels
  '(("pr_opened" . "PR opened")
    ("pr_updated" . "PR updated (head changes, title/body edits, CI recovery, or becoming behind the base branch)")
    ("check_failed" . "Check failed") ("comment" . "Conversation comment"))
  "Supported event kinds and their approval labels.")

(defconst niwa-workspace-schedule-statuses '(active paused finished expired)
  "Statuses of a workspace schedule.  Only an `active' one fires.")

(defconst niwa-workspace-schedule-run-statuses
  '(claimed launched skipped expired setup-error)
  "Statuses this module records for a run.")

(define-error 'niwa-workspace-schedule-missing
  "No such workspace schedule record" 'user-error)

(autoload 'niwa-workspace-schedule-run-fired "niwa-workspace-schedule-runs")
(autoload 'niwa-workspace-schedule-run-settled "niwa-workspace-schedule-runs")
(autoload 'niwa-workspace-schedule-reconcile-run "niwa-workspace-schedule-runs")
(declare-function niwa-signed-assignment-control "niwa-signed-assignment" (schedule action))
(autoload 'niwa-signed-assignment-control "niwa-signed-assignment")
(autoload 'niwa-workspace-schedule-run-blocks-p "niwa-workspace-schedule-runs")
(autoload 'niwa-workspace-schedule-check-model-resume "niwa-workspace-schedule-runs")
(declare-function niwa-workspace-schedule-check-model-resume "niwa-workspace-schedule-runs" (schedule))

(defvar niwa-workspace-schedule-fired-functions '(niwa-workspace-schedule-run-fired)
  "Abnormal hook run once a firing has recorded its run.
Each function receives the workspace and the run record, whatever its
status: `launched', `skipped', `expired' or `setup-error'.")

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
A plist of `:workspace' (its root), `:schedule-id', `:session-id' and
either `:scheduled-at' (timed) or `:thread' and `:assignment' (event).
It is not persisted: the event session stays restricted but is no longer active.")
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
  "Return the single value BYTES print, or nil for malformed data."
  (let ((read-circle nil))
    (ignore-errors
      (pcase-let ((`(,value . ,end) (read-from-string bytes)))
        (when (string-match-p "\\`[ \t\r\n]*\\'" (substring bytes end))
          value)))))

(defun niwa-workspace-schedule--read (path)
  "Return (VALUE . BYTES) of store file PATH, or nil when it is absent."
  (condition-case nil
      (let ((bytes (niwa-session-control-fs-read-file path)))
        (cons (niwa-workspace-schedule--parse bytes) bytes))
    (niwa-session-control-fs-absent nil)))

(defun niwa-workspace-schedule--commit (workspace operations)
  "Run store OPERATIONS under WORKSPACE's schedule lock.
Return nil when every required operation succeeded, else the status of the
first that did not: `mismatch' or `absent' for a failed proof, `conflict'
for an exclusive creation another writer won.  Other failures signal."
  (let ((results (niwa-session-control-fs-run-program
                  operations (niwa-workspace-schedule--path workspace))))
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

(defun niwa-workspace-schedule-admit (workspace &optional id)
  "Return store operations admitting one more schedule slot in WORKSPACE.
Signal `user-error' when WORKSPACE already holds
`niwa-workspace-schedule-max' active or paused schedules.  The operations
prove the count under the store lock: they fail as `mismatch' once another
writer added a schedule or changed one holding no slot, so a commit that
starts with them cannot exceed the limit.  ID names a schedule being
created, whose directory the same commit writes and so cannot prove."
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

(defun niwa-workspace-schedule--event-id-p (id)
  "Return non-nil if ID is a canonical forge account ID string."
  (and (stringp id) (string-match-p "\\`[1-9][0-9]*\\'" id)))

(defun niwa-workspace-schedule--validate-event (event &optional stored)
  "Signal a user error for an invalid EVENT mandate, else return it.
When STORED, keep schedules readable even if their instance was removed."
  (unless (and (proper-list-p event) (cl-evenp (length event))
               (cl-loop for (key _) on event by #'cddr
                        always (memq key '(:source :repositories :kinds :senders :handle
                                           :ceiling :guarded-web))))
    (user-error "Event must be an object with mandate fields"))
  (unless (memq (plist-get event :guarded-web) '(nil t :json-false))
    (user-error "Event guarded-web must be true or false"))
  (let* ((source (plist-get event :source))
        (kind (if stored (if (equal source "github") 'github 'gitlab)
                (niwa-forge-instance-kind source)))
        (repos (plist-get event :repositories))
        (kinds (plist-get event :kinds))
        (senders (plist-get event :senders))
        (handle (plist-get event :handle)))
    (unless (and kind (stringp source) (string-match-p "\\`[a-z0-9][a-z0-9.-]*\\'" source))
      (user-error "Unknown or invalid forge instance %S; check niwa-forge-instances" source))
    (unless (and (vectorp repos) (> (length repos) 0)
                 (seq-every-p (lambda (repo) (niwa-forge-repository-p kind repo)) repos))
      (user-error "Event repositories must list valid project paths for %s" source))
    (unless (and (vectorp kinds) (> (length kinds) 0))
      (user-error "Event needs at least one kind"))
    (seq-doseq (kind kinds)
      (unless (assoc kind niwa-workspace-schedule-event-kind-labels)
        (user-error "Unknown event kind %S" kind)))
    (unless (and (vectorp senders) (> (length senders) 0)
                 (seq-every-p (lambda (sender)
                                (or (member sender '("dependabot" "owner"))
                                    (niwa-workspace-schedule--event-id-p sender)))
                              senders))
      (user-error "Event senders must list stable author IDs, dependabot or owner"))
    (when (and (eq kind 'gitlab) (seq-contains-p senders "dependabot"))
      (user-error "GitLab does not support dependabot; add the bot's numeric user ID"))
    (when (or handle (seq-contains-p kinds "comment"))
      (unless (niwa-forge-handle-p kind handle)
        (user-error "Event handle must be a valid @mention; required for conversation comments")))
    (when (and (eq kind 'gitlab) (member (plist-get event :ceiling) '("apply" "operate")))
      (user-error "Apply/operate on GitLab arrives with ticket 10"))
    (unless (member (plist-get event :ceiling) '("report" "propose" "apply" "operate"))
      (user-error "Unsupported event ceiling %S; use report or propose" (plist-get event :ceiling))))
  event)

(defun niwa-workspace-schedule--check-unsigned-ceiling (event)
  "Refuse Emacs approval of a device-only EVENT ceiling."
  (when (member (plist-get event :ceiling) '("apply" "operate"))
    (user-error "An enrolled device must sign the %s ceiling; Emacs approval stops at propose"
                (plist-get event :ceiling))))

(defun niwa-workspace-schedule-check-event-approval (entry)
  "Check the event mandate's host prerequisites and expiry at approval of ENTRY."
  (when-let* ((event (plist-get entry :event)))
    (niwa-workspace-schedule--check-unsigned-ceiling event)
    (let ((source (plist-get event :source))
          (expiry (plist-get entry :expires-at)))
      (when (plist-member entry :event-format)
        (unless (and (plist-get entry :event-binding)
                     (equal (plist-get entry :event-binding) (niwa-forge-instance-binding source)))
          (user-error "Forge instance changed while awaiting approval; propose the assignment again")))
      (when (and (seq-contains-p (plist-get event :senders) "owner")
                 (not (niwa-workspace-schedule--event-id-p
                       (cdr (assoc source (default-value 'niwa-workspace-schedule-owner-author-ids))))))
        (user-error "Event sender owner needs a stable %s author ID in niwa-workspace-schedule-owner-author-ids"
                    source))
      (when (and expiry (<= expiry (niwa-schedule-now)))
        (user-error "Event schedule expiry is past; give a new expires value")))))

(defun niwa-workspace-schedule-event-trigger-label (entry)
  "Return the public trigger label of event ENTRY, or nil for a timed entry."
  (when-let* ((event (plist-get entry :event)))
    (if (equal (plist-get event :source) "github") "GitHub events" "Forge events")))

(defun niwa-workspace-schedule-entry-p (entry)
  "Return non-nil when ENTRY is a well-formed stored workspace schedule.
Keys this module does not own are allowed."
  (and (proper-list-p entry)
       (cl-evenp (length entry))
       (niwa-workspace-schedule-id-p (plist-get entry :id))
       (stringp (plist-get entry :name))
       (stringp (plist-get entry :prompt))
       (integerp (plist-get entry :created-at))
       (memq (plist-get entry :status) niwa-workspace-schedule-statuses)
       (if-let* ((event (plist-get entry :event)))
           (and (not (plist-member entry :due)) (not (plist-get entry :timing))
                (eq (and (member (plist-get event :ceiling) '("apply" "operate")) t)
                    (and (plist-get entry :signed-mandate) t))
                (ignore-errors (niwa-workspace-schedule--validate-event event t)))
         (and (niwa-schedule-timing-p (plist-get entry :timing) (plist-get entry :created-at))
              (not (plist-get entry :signed-mandate))
              (let ((due (plist-get entry :due)))
                (if (eq 'active (plist-get entry :status)) (integerp due)
                  (or (null due) (integerp due))))))
       (let ((expires (plist-get entry :expires-at)))
         (or (null expires) (integerp expires)))
       (let ((preset (plist-get entry :preset)))
         (and preset (symbolp preset)))
       (plist-get entry :policy)
       (ignore-errors (niwa-implementation-policy-validate (plist-get entry :policy)))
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

(defun niwa-workspace-schedule-list (workspace &optional strict)
  "Return WORKSPACE's workspace schedules, oldest first.
With STRICT, signal on malformed schedules rather than omitting them."
  (let (schedules)
    (dolist (directory (niwa-session-control-fs-list-directory
                        (niwa-workspace-schedule--path workspace)
                        "\\`s-[0-9a-f]\\{6\\}\\'"))
      (when-let* ((path (file-name-concat directory "schedule.eld"))
                  (stored (niwa-workspace-schedule--read path)))
        (let ((entry (car stored)))
          (cond
           ((and (niwa-workspace-schedule-entry-p entry)
                 (equal (plist-get entry :id) (file-name-nondirectory directory)))
            (push entry schedules))
           (strict (error "Invalid workspace schedule: %s" path))))))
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

(defun niwa-workspace-schedule-runs (workspace id)
  "Return the run records of WORKSPACE's schedule ID, oldest first."
  (let* ((paths (niwa-session-control-fs-list-directory
                 (niwa-workspace-schedule--path
                  workspace (niwa-workspace-schedule--id id) "runs")
                 "\\`[0-9]+\\.eld\\'"))
         (results (and paths
                       (niwa-session-control-fs-run-program
                        (mapcar (lambda (path) (list :op 'read :path path :optional t))
                                paths))))
         runs)
    (dolist (result results)
      (when-let* (((eq 'ok (plist-get result :status)))
                  (run (niwa-workspace-schedule--parse
                        (niwa-session-control-fs-program-value result)))
                  ((niwa-workspace-schedule-run-p run)))
        (push run runs)))
    (sort runs (lambda (a b) (< (plist-get a :scheduled-at) (plist-get b :scheduled-at))))))

(defun niwa-workspace-schedule-cleanup-runs (workspace cutoff)
  "Remove recognized runs settled before CUTOFF from WORKSPACE's history."
  (dolist (job (niwa-workspace-schedule-list workspace))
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
                                  ;; Before the index is seeded, any open session might still be busy.
                                  (or (plist-member job :last-claimed-at)
                                      (not (niwa-workspace-schedule--overlap-candidate-p run)))
                                  (memq (plist-get run :status) niwa-workspace-schedule-run-statuses)
                                  (memq (plist-get run :outcome) '(done failed skipped expired))
                                  (integerp (plist-get run :settled-at))
                                  (< (plist-get run :settled-at) cutoff))
                         (push proof proofs)
                         (push (list :op 'delete-file :path p) deletes))))
            (when deletes
              (niwa-workspace-schedule--commit
               workspace (cons (list :op 'verify :path file :content (niwa-workspace-schedule--bytes job))
                               (nconc proofs deletes))))))))))

(defun niwa-workspace-schedule--update-file (workspace path valid-p function
                                                          &optional slot-p refreshing)
  "Replace store file PATH of WORKSPACE with FUNCTION's result.
FUNCTION receives a copy of the current value and returns the new one; an
`equal' result writes nothing.  VALID-P must accept the result.  A value
changed meanwhile by another writer is read again and FUNCTION called again.
When SLOT-P says a value counts against capacity and the new one does but
the current one does not, the change is admitted within capacity.  Return
the committed value.  REFRESHING means the caller is already arming the timer."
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
                  operations)))
          (unless refreshing (niwa-workspace-schedule--refresh workspace))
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
   function #'niwa-workspace-schedule--holds-slot-p))

(defun niwa-workspace-schedule-update-run (workspace id scheduled-at function)
  "Replace the record of WORKSPACE's schedule ID run due at SCHEDULED-AT.
FUNCTION receives the current record and returns the new one, as for
`niwa-workspace-schedule-update'.  Return the committed record."
  (niwa-workspace-schedule--update-file
   workspace (niwa-workspace-schedule--run-path workspace id scheduled-at)
   #'niwa-workspace-schedule-run-p function))

(defun niwa-workspace-schedule--publish-timed-holds (workspace job path)
  "Publish JOB's pending hold notices in WORKSPACE from schedule file PATH.
Return the published entries for acknowledgment."
  (when-let* ((holds (plist-get job :timed-hold-outbox)))
    ;; Replay can see the rename of a hold whose sync failed.
    (when (niwa-workspace-schedule--commit
           workspace (list (list :op 'sync-file-and-directories :path path)))
      (error "Schedule changed during hold publication"))
    (dolist (hold holds)
      (niwa-notice-store-add (niwa-workspace-schedule--root workspace)
                             'hold (cdr hold) (car hold) :push t :dedupe-text nil))
    holds))

(defun niwa-workspace-schedule-delete (workspace id)
  "Delete WORKSPACE's schedule ID with its run records."
  (let* ((directory (niwa-workspace-schedule--path workspace (niwa-workspace-schedule--id id)))
         (path (file-name-concat directory "schedule.eld")))
    (cl-loop repeat 5
             for stored = (niwa-workspace-schedule--read path)
             for job = (car stored)
             do (unless (and (niwa-workspace-schedule-entry-p job) (equal (plist-get job :id) id))
                  (user-error "No workspace schedule with id %s" id))
             ;; Prove that all holds in the schedule being deleted have been published.
             (niwa-workspace-schedule--publish-timed-holds workspace job path)
             (when (plist-get job :signed-mandate)
               (niwa-signed-assignment-control job "mandate-revoke"))
             unless (niwa-workspace-schedule--commit
                     workspace (list (list :op 'verify :path path :content (cdr stored))
                                     (list :op 'delete-directory :path directory)))
             return nil
             finally (error "Schedule %s keeps changing; try again" id)))
  (niwa-workspace-schedule--refresh workspace))


;;
;;; Proposals

(defun niwa-workspace-schedule--new-id (workspace)
  "Return a workspace schedule identity unused in WORKSPACE."
  (let (id)
    (while (or (null id) (niwa-workspace-schedule-get workspace id))
      (setq id (format "s-%06x" (random #x1000000))))
    id))

(defun niwa-workspace-schedule-propose (args &optional previous)
  "Return the schedule ARGS describe, without storing it, or signal `user-error'.
ARGS is a plist of `:name', `:prompt', `:when' and `:expires' (timing
texts; see `niwa-schedule-parse-expiry'), `:preset' (a symbol, default
`niwa-implement') and `:policy' (an implementation policy).  For a
change, PREVIOUS is the stored schedule and supplies whatever ARGS omits.
`:event' is a complete event mandate replacing `:when' and its next run.
Giving `:when' switches back to a timed schedule.  `:resume' proposes the
next future occurrence if the paused timed schedule's old due time passed.  An
`:expires' of \"never\" removes its expiry.  Workspace schedules have no
default expiry."
  (let* ((now (niwa-schedule-now))
         (field (lambda (key) (or (plist-get args key) (plist-get previous key))))
         (name (string-trim (or (funcall field :name) "")))
         (prompt (string-trim (or (funcall field :prompt) "")))
         (when-text (plist-get args :when))
         (event (unless when-text (funcall field :event)))
         (timing (unless event
                   (if when-text (niwa-schedule-parse-timing when-text now)
                     (plist-get previous :timing))))
         (old-due (plist-get previous :due))
         (due (unless event
                (if (or when-text (and timing (plist-get args :resume)
                                      (or (not old-due) (<= old-due now))))
                    (niwa-schedule-next-run timing now)
                  old-due)))
         (expires (plist-get args :expires))
         (expires-at (if expires
                         (niwa-schedule-parse-expiry expires now)
                       (plist-get previous :expires-at)))
         (preset (or (funcall field :preset) 'niwa-implement))
         (policy (funcall field :policy))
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
    (when (and when-text (plist-get args :event))
      (user-error "A workspace schedule takes either when or event, not both"))
    (if event
        (progn
          (when (and (proper-list-p event) (cl-evenp (length event))
                     (not (plist-member event :ceiling)))
            (setq event (append event (list :ceiling
                                            (or (plist-get (plist-get previous :event) :ceiling)
                                                "report")))))
          (niwa-workspace-schedule--validate-event event)
          (niwa-workspace-schedule-check-event-approval (list :event event :expires-at expires-at)))
      (unless timing
        (user-error "A workspace schedule needs when or event"))
      (unless (and due (> due now))
        (user-error "This schedule has no future run; give a new `when'"))
      (when (and expires-at (<= expires-at due))
        (user-error "Schedule expiry %s is not after its next run %s"
                    (niwa-schedule-format-time expires-at)
                    (niwa-schedule-format-time due))))
    (when (plist-get previous :signed-mandate)
      (user-error "Use Standing Jobs to pause, resume or delete a signed assignment"))
    (niwa-workspace-schedule--check-unsigned-ceiling event)
    (unless (and (symbolp preset) (assq preset (bound-and-true-p niwa-preset--registry)))
      (user-error "Unknown preset %s" preset))
    (unless (and policy (ignore-errors (niwa-implementation-policy-validate policy)))
      (user-error "A workspace schedule needs a model and permission mode"))
    (append (list :id (or (plist-get previous :id) (format "s-%06x" (random #x1000000)))
                  :name name
                  :prompt prompt
                  :created-at (or (plist-get previous :created-at) now)
                  :expires-at expires-at
                  :preset preset
                  :policy (copy-tree policy)
                  :overlap 'skip
                  :status status)
            (if event (list :event (copy-tree event t) :event-format 2
                            :event-binding (niwa-forge-instance-binding (plist-get event :source)))
              (list :timing timing :due due))
            ;; Keys owned by other modules survive a change.
            (cl-loop for (key value) on previous by #'cddr
                     unless (memq key '(:id :name :prompt :event :event-format :event-binding :timing :created-at :due
                                            :expires-at :preset :policy :overlap :status))
                     append (list key value)))))

(defun niwa-workspace-schedule-create (workspace entry)
  "Store proposed schedule ENTRY in WORKSPACE and return the stored entry.
ENTRY comes from `niwa-workspace-schedule-propose'; the caller has had it
approved.  A workspace holds at most `niwa-workspace-schedule-max'
active or paused schedules."
  (let ((entry (if (niwa-workspace-schedule-get workspace (plist-get entry :id))
                   (plist-put (copy-sequence entry) :id
                              (niwa-workspace-schedule--new-id workspace))
                 entry)))
    (when (and (plist-get entry :event) (not (plist-member entry :event-format)))
      (setq entry (append entry (list :event-format 2 :event-binding
                                     (niwa-forge-instance-binding (plist-get (plist-get entry :event) :source))))))
    (unless (niwa-workspace-schedule-entry-p entry)
      (error "Invalid workspace schedule: %S" entry))
    (niwa-workspace-schedule-check-event-approval entry)
    (niwa-session-control-fs-make-directory
     (niwa-workspace-schedule--path workspace (plist-get entry :id) "runs") t)
    (cl-loop
     repeat 5
     for status = (niwa-workspace-schedule--commit
                   workspace
                   (append (niwa-workspace-schedule-admit workspace (plist-get entry :id))
                           (list (list :op 'create
                                       :path (niwa-workspace-schedule--path
                                              workspace (plist-get entry :id) "schedule.eld")
                                       :content (niwa-workspace-schedule--bytes entry)))))
     until (null status)
     when (eq status 'conflict)
     do (error "Workspace schedule %s already exists" (plist-get entry :id))
     finally (when status (error "Workspace schedules keep changing; try again")))
    (niwa-workspace-schedule--refresh workspace)
    entry))


;;
;;; Scheduling

(defconst niwa-workspace-schedule-acp-billing
  "Uses a scoped API key billed to the configured API account, not the Claude subscription."
  "Billing change disclosed when approving a restricted timed Claude Code schedule.")

(defconst niwa-workspace-schedule-acp-reapproval
  (concat "Claude Code schedule needs owner re-approval. " niwa-workspace-schedule-acp-billing
          " Use Schedule change to review and resume it.")
  "Pause reason for the one-time migration of a timed Claude Code schedule.")

(defun niwa-workspace-schedule--timed-provider (schedule &optional noerror)
  "Resolve SCHEDULE's approved model, allowing a missing model if NOERROR."
  (niwa-model-resolve-provider (plist-get (plist-get schedule :policy) :model-provider)
                               noerror))

(defun niwa-workspace-schedule--unapproved-acp-p (schedule provider)
  "Return non-nil if timed SCHEDULE's ACP PROVIDER lacks billing approval."
  (and (not (plist-get schedule :event))
       (not (plist-get schedule :timed-acp-approved))
       (niwa-engine-external-p (plist-get provider :backend))))

(defun niwa-workspace-schedule-legacy-acp-p (schedule)
  "Return non-nil if timed SCHEDULE still uses the host's legacy ACP exception."
  (and (memq (plist-get schedule :status) '(active paused))
       (not (plist-member schedule :timed-acp-approved))
       (not (equal (plist-get schedule :pause-reason) niwa-workspace-schedule-acp-reapproval))
       (niwa-workspace-schedule--unapproved-acp-p
        schedule (niwa-workspace-schedule--timed-provider schedule t))
       (niwa-claude-code-self-test-never-passed-p)))

(defun niwa-workspace-schedule-check-timed-support (workspace schedule &optional card)
  "Resolve SCHEDULE's provider for WORKSPACE or refuse unsupported timed use.
CARD means checking for a new owner approval, never for a legacy launch.
The returned provider carries `:legacy-acp' only for the legacy exception."
  (let* ((inhibit-interaction t)
         (workdir (niwa-workspace-root workspace))
         (provider (niwa-workspace-schedule--timed-provider schedule))
         (backend (plist-get provider :backend))
         (preset (plist-get schedule :preset)))
    (cond
     ((not (niwa-engine-external-p backend))
      (niwa-dispatcher-require-timed-gptel-support workdir preset backend)
      provider)
     ((and (not card) (niwa-workspace-schedule-legacy-acp-p schedule))
      (plist-put provider :legacy-acp t))
     (t
      (unless (or card (plist-get schedule :timed-acp-approved))
        (user-error "%s" niwa-workspace-schedule-acp-reapproval))
      (when (niwa-claude-code-self-test-never-passed-p)
        (user-error "Restricted Claude Code needs the self-test; run M-x niwa-claude-code-restricted-self-test"))
      (let ((model (niwa-dispatcher-require-acp-support workdir preset
                                                      (symbol-name (plist-get provider :model)))))
        (niwa-model-resolve-provider (cons (gptel-backend-name backend) model)))))))

(defun niwa-workspace-schedule--pause-timed (workspace schedule reason)
  "Pause unchanged timed SCHEDULE in WORKSPACE once with REASON."
  (let ((id (plist-get schedule :id)))
    (when (catch 'stale
            (niwa-workspace-schedule-update
             workspace id (lambda (current)
                            (unless (equal current schedule) (throw 'stale nil))
                            (setf (plist-get current :status) 'paused
                                  (plist-get current :pause-reason) reason)
                            (when (equal reason niwa-workspace-schedule-acp-reapproval)
                              (setf (plist-get current :timed-acp-approved) nil))
                            current)))
      (niwa-notice-store-add
       (niwa-workspace-schedule--root workspace) 'summary
       (format "Schedule %s (%s) paused: %s" (plist-get schedule :name) id reason)
       (make-temp-name "niwa-timed-pause-")))))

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

(defun niwa-workspace-schedule--read-index-root (file)
  "Return the root from index FILE, nil only when absent; signal for damage."
  (when-let* ((stored (niwa-workspace-schedule--read file)))
    (let ((root (car stored)))
      (unless (and (stringp root) (file-name-absolute-p root)
                   (equal root (niwa-schedule--directory-key root))
                   (equal (file-name-nondirectory file) (concat (md5 root) ".eld")))
        (error "Invalid workspace schedule index: %s" file))
      root)))

(declare-function niwa-signed-assignment-binding "niwa-signed-assignment" (payload))
(autoload 'niwa-signed-assignment-binding "niwa-signed-assignment")

(defun niwa-workspace-schedule-event-binding (schedule)
  "Return the approved instance binding of SCHEDULE, or nil if missing."
  (let* ((source (plist-get (plist-get schedule :event) :source))
         (signed (plist-get schedule :signed-mandate))
         (binding (cond ((eq (plist-get schedule :event-format) 2)
                         (plist-get schedule :event-binding))
                        ((and (not (plist-member schedule :event-format))
                              (not (plist-member schedule :event-binding))
                              (equal source "github"))
                         niwa-forge-github-binding))))
    (when (and (consp binding) (equal (car binding) source)
               (or (not signed)
                   (equal binding (ignore-errors
                                    (niwa-signed-assignment-binding (plist-get signed :payload))))))
      binding)))

(defun niwa-workspace-schedule-event-mandate (entry)
  "Project ENTRY's event and approved binding for dispatcher matching."
  (append (plist-get entry :event)
          (list :forge-binding (niwa-workspace-schedule-event-binding entry))
          (when-let* ((signed (plist-get entry :signed-mandate)))
            (list :signed-thread (plist-get signed :thread)))))

(defun niwa-workspace-schedule-event-assignments ()
  "Return eligible event mandates indexed on this host, keyed by (ROOT . ID).
Include paused assignments, but not expired ones.  Signal on a failed store
read rather than treating an unknown workspace as having no assignments."
  (let ((now (niwa-schedule-now)) (inhibit-interaction t) assignments)
    (dolist (file (niwa-session-control-fs-list-directory
                   (niwa-schedule-workspace-index-directory) "\\.eld\\'"))
      (when-let* ((root (niwa-workspace-schedule--read-index-root file))
                  ((not (niwa-schedule--absent-p root))))
        (let ((workspace (niwa-workspace-schedule-workspace root)))
          (unless (equal root (niwa-workspace-schedule--root workspace))
            (error "Indexed workspace no longer resolves to its original root"))
          (dolist (entry (niwa-workspace-schedule-list workspace t))
            (let ((mandate (plist-get entry :event))
                  (expiry (plist-get entry :expires-at)))
              (when (and mandate (niwa-workspace-schedule--holds-slot-p entry)
                         (or (null expiry) (< now expiry)))
                (push (cons (cons root (plist-get entry :id))
                            (niwa-workspace-schedule-event-mandate entry))
                      assignments)))))))
    (nreverse assignments)))

(defun niwa-workspace-schedule--seed-overlap (workspace job)
  "Index the prior overlap candidate of legacy JOB before arming WORKSPACE."
  (let ((id (plist-get job :id)))
    (when (and (plist-get job :last-scheduled-at) (not (plist-member job :last-claimed-at)))
      (niwa-workspace-schedule--update-file
       workspace (niwa-workspace-schedule--path workspace id "schedule.eld")
       #'niwa-workspace-schedule-entry-p
       (lambda (current)
         (unless (plist-member current :last-claimed-at)
           (setf (plist-get current :last-claimed-at)
                 (cl-loop for run in (reverse (niwa-workspace-schedule-runs workspace id))
                          for at = (plist-get run :scheduled-at)
                          when (and (< at (plist-get current :last-scheduled-at))
                                    (niwa-workspace-schedule--overlap-candidate-p run))
                          return at)))
         current)
       nil t))))

(defun niwa-workspace-schedule--wake-at (entry)
  "Return ENTRY's next timer time: a timed run or event expiry, if any."
  (if (plist-get entry :event)
      (when (niwa-workspace-schedule--holds-slot-p entry) (plist-get entry :expires-at))
    (when (eq 'active (plist-get entry :status)) (plist-get entry :due))))

(defun niwa-workspace-schedule--refresh (workspace &optional strict)
  "Arm WORKSPACE's earliest run or event expiry and index the workspace.
With STRICT, signal instead of overlooking malformed schedules.
Return (TIMER-TIME . INDEXED).  Only startup restore
removes index entries: two Emacs instances sharing `niwa-user-dir' could
otherwise drop each other's entry."
  (let* ((root (niwa-workspace-schedule--root workspace))
         (jobs (niwa-workspace-schedule-list workspace strict))
         (timed (seq-filter (lambda (job) (and (eq 'active (plist-get job :status))
                                               (not (plist-get job :event)))) jobs))
         (times (delq nil (mapcar #'niwa-workspace-schedule--wake-at jobs)))
         (due (and times (apply #'min times)))
         (indexed (or due (seq-some (lambda (job) (and (plist-get job :event)
                                                       (niwa-workspace-schedule--holds-slot-p job)))
                                    jobs))))
    (dolist (job jobs)
      (when (plist-get job :timed-hold-outbox)
        (let ((path (niwa-workspace-schedule--path workspace (plist-get job :id) "schedule.eld")))
          (condition-case err
              (let ((sent (niwa-workspace-schedule--publish-timed-holds workspace job path)))
                (niwa-workspace-schedule--update-file
                 workspace path #'niwa-workspace-schedule-entry-p
                 (lambda (current)
                   (plist-put current :timed-hold-outbox
                              (seq-remove (lambda (hold) (member hold sent))
                                          (plist-get current :timed-hold-outbox))))
                 nil t))
            (niwa-workspace-schedule-missing nil)
            (error
             (setq indexed t)
             (niwa-diagnostic-warning root 'niwa
                                      (format "Schedule hold notice will retry: %s"
                                              (error-message-string err))))))))
    (dolist (job timed) (niwa-workspace-schedule--seed-overlap workspace job))
    (setq niwa-schedule--workspaces
          (cl-remove root niwa-schedule--workspaces :key #'car :test #'equal))
    (when due
      (push (cons root due) niwa-schedule--workspaces))
    (condition-case err
        (when indexed (niwa-workspace-schedule--index root))
      (error
       (niwa-diagnostic-warning
        root 'niwa
        (format "Workspace schedule index for %s could not be updated: %s"
                root (error-message-string err))
        :warning)))
    (niwa-schedule--rearm)
    (niwa-schedule--publish-pending root nil nil timed)
    (run-hook-with-args 'niwa-workspace-schedule-changed-functions workspace)
    (cons due indexed)))

(defun niwa-workspace-schedule--future-cron-p (job now)
  "Return non-nil if JOB has an active cron run strictly after NOW."
  (and (eq 'active (plist-get job :status))
       (eq 'cron (plist-get (plist-get job :timing) :kind))
       (> (plist-get job :due) now)))

(defun niwa-workspace-schedule--restore-workspace (workspace)
  "Reconcile WORKSPACE's runs and timer in the current time zone.
Return non-nil if still indexed."
  (let ((now (niwa-schedule-now)) pending)
    (dolist (job (niwa-workspace-schedule-list workspace t))
      (let ((id (plist-get job :id)))
        (when (and (memq (plist-get job :status) '(active paused))
                   (not (equal (plist-get job :pause-reason) niwa-workspace-schedule-acp-reapproval))
                   (niwa-workspace-schedule--unapproved-acp-p
                    job (niwa-workspace-schedule--timed-provider job t))
                   (not (niwa-claude-code-self-test-never-passed-p)))
          (niwa-workspace-schedule--pause-timed workspace job niwa-workspace-schedule-acp-reapproval))
        (dolist (run (niwa-workspace-schedule-runs workspace id))
          (unless (or (plist-get run :outcome)
                      (niwa-workspace-schedule-reconcile-run workspace run))
            (setq pending t)))
        (when (niwa-workspace-schedule--future-cron-p job now)
          (condition-case nil
              (niwa-workspace-schedule--update-file
               workspace (niwa-workspace-schedule--path workspace id "schedule.eld")
               #'niwa-workspace-schedule-entry-p
               (lambda (current)
                 ;; Leave any due occurrence for the ordinary overdue path.
                 (when (niwa-workspace-schedule--future-cron-p current now)
                   (let ((next (niwa-schedule-next-run
                                (plist-get current :timing)
                                (max now (or (plist-get current :last-scheduled-at) now))))
                         (expires (plist-get current :expires-at)))
                     (if (and next (or (not expires) (<= next expires)))
                         (setf (plist-get current :due) next)
                       (setf (plist-get current :status) 'expired
                             (plist-get current :due) nil))))
                 current)
               nil t)
            (niwa-workspace-schedule-missing nil)))))
    (or (cdr (niwa-workspace-schedule--refresh workspace t))
        (when pending
          (niwa-workspace-schedule--index (niwa-workspace-schedule--root workspace))
          t))))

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
removed: those whose workspace is provably gone or whose readable store holds
no active schedule.  Leave malformed or unreadable entries for repair."
  (let ((inhibit-interaction t))
    (dolist (file (condition-case nil
                      (directory-files (niwa-schedule-workspace-index-directory) t "\\.eld\\'")
                    (file-missing nil)))
      (let (root)
        (condition-case err
            (progn
              (setq root (niwa-workspace-schedule--read-index-root file))
              (cond
               ((null root) nil)
               ((niwa-schedule--absent-p root)
                (delete-file file)
                (niwa-schedule--publish-pending (directory-file-name root) nil nil nil))
               ((not (file-accessible-directory-p root))
                (error "%s is not reachable" root))
               (t (let ((workspace (niwa-workspace-schedule-workspace root)))
                    (unless (equal root (niwa-workspace-schedule--root workspace))
                      (error "Indexed workspace no longer resolves to its original root"))
                    (unless (niwa-workspace-schedule--restore-workspace workspace)
                      (niwa-workspace-schedule--prune workspace file))))))
          (error
           (niwa-diagnostic-warning
            'global 'niwa
            (format "Workspace schedules of %s were not restored: %s"
                    (or root file) (error-message-string err))
            :warning)))))))

(defun niwa-workspace-schedule-run-due (root now)
  "Fire workspace ROOT's timed schedules and expire events at clock seconds NOW.
A failed operation is retried after `niwa-schedule-retry-delay'."
  (condition-case err
      (let ((workspace (niwa-workspace-schedule-workspace root))
            failed)
        (dolist (schedule (niwa-workspace-schedule-list workspace))
          (when-let* ((wake (niwa-workspace-schedule--wake-at schedule)) ((<= wake now)))
            (condition-case err
                (let ((id (plist-get schedule :id)))
                  (if (plist-get schedule :event)
                      (niwa-workspace-schedule--update-file
                       workspace (niwa-workspace-schedule--path workspace id "schedule.eld")
                       #'niwa-workspace-schedule-entry-p
                       (lambda (current)
                         (when-let* (((plist-get current :event))
                                     (at (niwa-workspace-schedule--wake-at current)) ((<= at now)))
                           (setf (plist-get current :status) 'expired))
                         current)
                       nil t)
                    (niwa-workspace-schedule--fire workspace id now)))
              (niwa-workspace-schedule-missing nil)
              (error
               (setq failed t)
               (niwa-diagnostic-warning
                root 'niwa
                (format "Workspace schedule %s %s: %s; retrying in %ds"
                        (plist-get schedule :name)
                        (if (plist-get schedule :event) "could not expire" "did not fire")
                        (error-message-string err)
                        niwa-schedule-retry-delay)
                :warning)))))
        ;; The failed schedule is still due, so its past due time would
        ;; re-arm the timer at once.
        (when (and (car (niwa-workspace-schedule--refresh workspace)) failed)
          (setf (alist-get root niwa-schedule--workspaces nil nil #'equal)
                (+ now niwa-schedule-retry-delay))
          (niwa-schedule--rearm)))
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
  (when (and (plist-get schedule :last-scheduled-at) (not (plist-member schedule :last-claimed-at)))
    (error "Missing overlap index; refresh before firing"))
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

(defun niwa-workspace-schedule--fire (workspace id now)
  "Fire WORKSPACE's schedule ID, due by clock seconds NOW, at most once.
Return the recorded run, or nil when there was nothing to fire or another
Emacs fired it."
  (cl-loop
   repeat 5
   do (pcase-let* ((path (niwa-workspace-schedule--path workspace id "schedule.eld"))
                   (`(,schedule . ,bytes) (niwa-workspace-schedule--read path)))
        (unless (and (niwa-workspace-schedule-entry-p schedule)
                     (eq 'active (plist-get schedule :status))
                     (not (plist-get schedule :event))
                     (<= (plist-get schedule :due) now))
          (cl-return nil))
        (let* ((due (plist-get schedule :due))
               (expires (plist-get schedule :expires-at))
               (late (and expires (> now expires)))
               (previous (niwa-workspace-schedule--previous-run workspace schedule))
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
                                        ((niwa-workspace-schedule--previous-busy-p workspace previous due)
                                         'skipped)
                                        (t 'claimed))))
               provider)
          (when (eq 'claimed (plist-get run :status))
            (condition-case err
                (setq provider (niwa-workspace-schedule-check-timed-support workspace schedule))
              (user-error
               (niwa-workspace-schedule--pause-timed workspace schedule (error-message-string err))
               (cl-return nil))))
          ;; Keep the candidate if this run skips or never acquires a session.
          (setf (plist-get updated :last-claimed-at) (plist-get previous :scheduled-at))
          (when (eq 'claimed (plist-get run :status))
            (setf (plist-get run :holder) (niwa-session-durability--holder)))
          (pcase (niwa-workspace-schedule--commit
                  workspace
                  (list (list :op 'verify :path path :content bytes)
                        (list :op 'create
                              :path (niwa-workspace-schedule--run-path workspace id due)
                              :content (niwa-workspace-schedule--bytes run))
                        (list :op 'write :path path
                              :content (niwa-workspace-schedule--bytes updated))))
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
                                                          updated)))))
               (when-let* ((recorded (car (niwa-workspace-schedule--read
                                           (niwa-workspace-schedule--run-path workspace id due))))
                           ((not (plist-get recorded :outcome))))
                 (run-hook-with-args 'niwa-workspace-schedule-fired-functions
                                     workspace recorded))
               (cl-return nil)))
            (_
             (when (eq 'claimed (plist-get run :status))
               (setq run (niwa-workspace-schedule--launch workspace updated run provider)))
             (run-hook-with-args 'niwa-workspace-schedule-fired-functions workspace run)
             (cl-return run)))))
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

(defun niwa-workspace-schedule--fresh-run (workspace name &optional launch workdir)
  "Create a windowless run in WORKSPACE with unique NAME, LAUNCH and WORKDIR."
  (let ((base name) (count 1))
    (while (assoc name (niwa--workspace-sessions workspace))
      (setq name (format "%s (%d)" base (cl-incf count)))))
  (niwa-chat-create-fresh name workspace (or workdir (niwa-workspace-root workspace)) launch))

(defun niwa-workspace-schedule--save-fresh-run (schedule &optional provider)
  "Apply SCHEDULE's approved policy and optional resolved PROVIDER, then save."
  (let ((session niwa--session) (policy (plist-get schedule :policy)))
    (niwa-preset-apply (plist-get schedule :preset) (current-buffer))
    (niwa-model-set-session-provider
     session (or provider (niwa-model-resolve-provider (plist-get policy :model-provider)))
     (current-buffer))
    (niwa-model-set-session-effort
     session (plist-get policy :reasoning-effort) (current-buffer))
    (niwa-permission-mode-transition (plist-get policy :permission-mode))
    (niwa-session-artifacts-save session (current-buffer) nil t)))

(defun niwa-workspace-schedule-launch-event (workspace schedule thread session-id prompt prepare)
  "Start SCHEDULE of WORKSPACE for THREAD in a fresh session with SESSION-ID.
The dispatcher must already have checked support and durably claimed the run.
Call PREPARE with the saved, restricted session to enqueue EVENT mail, then
submit PROMPT.  Return the data buffer or signal on setup failure."
  (let* ((inhibit-interaction t)
         (provider (niwa-model-resolve-provider
                    (plist-get (plist-get schedule :policy) :model-provider)))
         (root (niwa-workspace-schedule--root workspace))
         (id (plist-get schedule :id))
         (event (plist-get schedule :event))
         source buffer complete)
    (unless (and event (stringp session-id)
                 (or (niwa-engine-external-p (plist-get provider :backend))
                     (eq (plist-get provider :backend)
                         (niwa-dispatcher-validate-backend (default-value 'niwa-dispatcher-backend)))))
      (error "Event launch does not use the designated dispatcher backend"))
    (when (equal "propose" (plist-get event :ceiling))
      (let ((binding (niwa-workspace-schedule-event-binding schedule)))
        (unless binding (error "The proposal assignment needs a verified forge binding"))
        (setq source (if (equal binding niwa-forge-github-binding)
                         (niwa-propose-checkout-prepare root thread session-id id)
                       (niwa-propose-checkout-prepare root thread session-id id nil binding)))))
    (unwind-protect
        (progn
          (setq buffer (niwa-workspace-schedule--fresh-run
                        workspace (plist-get schedule :name)
                        (list :session-id session-id :source-text-p t :source-text-unattended-p t)
                        (plist-get source :checkout)))
          (with-current-buffer buffer
            (setq-local niwa-propose-session-source source)
            (niwa-workspace-schedule--save-fresh-run schedule provider)
            (funcall prepare niwa--session)
            (setq-local niwa-workspace-schedule-run
                        (list :workspace root :schedule-id id :assignment (cons root id)
                              :thread thread :session-id session-id
                              :signed-merge (and (equal "apply" (plist-get event :ceiling))
                                                 (equal thread (plist-get (plist-get schedule :signed-mandate) :thread)))
                              :guarded-web (eq t (plist-get event :guarded-web))
                              :signed-dispatch (and (plist-get schedule :signed-mandate)
                                                    (equal "operate" (plist-get event :ceiling)))
                              :proposal-source source)
                        niwa-workspace-schedule--run-active t)
            (when (plist-get niwa-workspace-schedule-run :signed-merge)
              (niwa-merge-install-run-tool))
            (when (plist-get niwa-workspace-schedule-run :signed-dispatch)
              (setq prompt (niwa-dispatch-install-run-tool schedule prompt)))
            (niwa--submit-generated-turn
             prompt nil nil nil (list :turn-trigger 'workspace-schedule
                                      :workspace-schedule-run niwa-workspace-schedule-run)))
          (setq complete t)
          buffer)
      (when (and (not complete) (buffer-live-p buffer))
        (with-current-buffer buffer
          (setq-local niwa-workspace-schedule--run-active nil))
        (niwa-chat-discard-buffers buffer)))))

(cl-defun niwa-workspace-schedule--launch (workspace schedule run provider)
  "Start claimed RUN of SCHEDULE in a new session of WORKSPACE.
The session's own preset, model, effort and permission mode start as the
approved ones, with preflighted PROVIDER.  The session is saved before its
first message is submitted, without a window.  Return the committed run
record, `setup-error' on failure."
  (let ((inhibit-interaction t)
        (root (niwa-workspace-schedule--root workspace))
        (timed-acp (and (not (plist-get provider :legacy-acp))
                        (niwa-engine-external-p (plist-get provider :backend))))
        (name (format "%s %s" (plist-get schedule :name)
                      (format-time-string "%F %R" (plist-get run :scheduled-at))))
        buffer)
    (condition-case err
        (progn
          (let ((current (car (niwa-workspace-schedule--read
                               (niwa-workspace-schedule--run-path
                                workspace (plist-get run :schedule-id) (plist-get run :scheduled-at))))))
            (unless (and (eq 'claimed (plist-get current :status)) (not (plist-get current :outcome)))
              (cl-return-from niwa-workspace-schedule--launch current)))
          (let ((legacy (plist-get provider :legacy-acp)))
            (when (and legacy (not (niwa-claude-code-self-test-never-passed-p)))
              (niwa-workspace-schedule--pause-timed workspace schedule
                                                   niwa-workspace-schedule-acp-reapproval)
              (cl-return-from niwa-workspace-schedule--launch
                (niwa-workspace-schedule--record workspace run :status 'skipped)))
            (setq buffer (niwa-workspace-schedule--fresh-run
                          workspace name (unless legacy
                                           '(:source-text-p t :source-text-unattended-p t)))))
          (with-current-buffer buffer
            (let ((session niwa--session))
              (niwa-workspace-schedule--save-fresh-run schedule provider)
              (setq run (niwa-workspace-schedule--record
                         workspace run :status 'launched
                         :timed-acp timed-acp
                         :session-id (niwa-session-session-id session)))
              (when (plist-get run :outcome)
                (cl-return-from niwa-workspace-schedule--launch run))
              (setq-local niwa-workspace-schedule-run
                          (append (list :workspace root :schedule-id (plist-get run :schedule-id)
                                        :scheduled-at (plist-get run :scheduled-at)
                                        :session-id (plist-get run :session-id))
                                  (when timed-acp (list :timed-acp t))
                                  (when (niwa-gptel-broker-oauth-p (plist-get provider :backend))
                                    (list :timed-oauth t)))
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
    (if (plist-get niwa-workspace-schedule-run :thread)
        (progn
          (setq-local niwa-workspace-schedule--run-active nil)
          (niwa-dispatcher-settle-run niwa-workspace-schedule-run outcome))
      (niwa-workspace-schedule-run-settled niwa-workspace-schedule-run outcome))
    (setq-local niwa-workspace-schedule--run-active nil)
    (run-hook-with-args 'niwa-workspace-schedule-run-settled-functions
                        niwa-workspace-schedule-run outcome)))

(add-hook 'niwa-turn-settled-functions #'niwa-workspace-schedule--turn-settled)
(add-hook 'niwa-claude-code-self-test-passed-hook #'niwa-workspace-schedule-restore)

(defun niwa-workspace-schedule-active-run ()
  "Return the current root's active run metadata, or nil."
  (and niwa-workspace-schedule--run-active niwa-workspace-schedule-run))

(defun niwa-workspace-schedule-record-notice ()
  "Mark the current root's active run as having emitted a Notify notice."
  (when (and (niwa-workspace-schedule-active-run)
             (not (plist-get niwa-workspace-schedule-run :thread)))
    (condition-case err
        (niwa-workspace-schedule--record
         (niwa-session-workspace niwa--session) niwa-workspace-schedule-run :notified t)
      (error (niwa-diagnostic-warning
              (niwa-diagnostic-scope niwa--session) 'niwa
              (format "Could not record the run's delivered notice: %s" (error-message-string err))
              :warning)))))

(provide 'niwa-workspace-schedule)
;;; niwa-workspace-schedule.el ends here
