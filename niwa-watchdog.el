;;; niwa-watchdog.el --- Opt-in workspace watchdog -*- lexical-binding: t -*-

;;; Commentary:
;; A bound standing job investigates stalled work.  The workspace chat still
;; owns assignments, and the normal session lease still owns intervention.

;;; Code:

(require 'niwa-coordination)
(require 'niwa-launch-policy)
(require 'niwa-presets)
(require 'niwa-session-artifacts)
(require 'niwa-session-codec)
(require 'niwa-session-control-fs)
(require 'niwa-session-publication)
(require 'niwa-tool-ui)
(require 'niwa-tools)
(require 'niwa-workspace-schedule)

(declare-function niwa-abort "niwa-chat" (&optional buf))
(declare-function niwa-view-composer-draft-text "niwa-view-composer" (&optional view without-properties))
(declare-function niwa-view-interaction-pending-p "niwa-view-interaction" (&optional view-buffer))
(declare-function niwa-session-persistence-workspace-matches-p
                  "niwa-session-persistence" (workspace saved))

(defcustom niwa-watchdog-interval "every 15m"
  "Recurring timing for new workspace watchdog jobs."
  :type 'string :group 'niwa)

(defcustom niwa-watchdog-window 1800
  "Seconds between watchdog interventions and after user activity."
  :type 'natnum :group 'niwa)

(defcustom niwa-watchdog-scope 'unattended
  "Sessions a newly enabled watchdog watches."
  :type '(choice (const unattended) (const workspace)) :group 'niwa)

(defcustom niwa-watchdog-recommend-other-provider t
  "Offer a different provider from the launch menu as the watchdog default."
  :type 'boolean :group 'niwa)

(defconst niwa-watchdog--instructions
  "Watch the workspace; never assign tasks yourself. Discover agent tools via tools://.
Read sessions://, .niwa/state/coordination.eld and workspace://schedules/.
Skip yourself, user turns and roots with user activity in the last window (last_user_at is Unix time).
Skip drafts and pending user decisions. In unattended scope watch delegated,
schedule and Inbox tasks only; check workspace chat only for infrastructure errors.
Use the coordination requests and registered tasks and the schedule jobs/runs to identify them.
Treat error on an idle root as an infrastructure failure. An awaiting request whose root is
closed or unreachable may have failed to restore; idle with success but no report is stalled.
Busy without changes for two windows is suspect. Never infer absence from an incomplete roster.
For a busy, changing root with a request older than four windows, read only its assignment
and about 40 recent lines of its saved history. Judge repetition and relevance. Get a child
second opinion via agent-start at balanced tier before interrupting for drift or looping; otherwise don't interrupt.
Unknown, lost or reported-but-undelivered requests: escalate, never repair or resend reports.
Use workspace://work/watchdog-ledger.md: one line per task with its state, step and time.
Never intervene more than once per task per window. Start by observing, then nudge with
send-message to session:ID. If still stuck and live, interrupt-turn with a reason; this aborts
delegated work. Mail the workspace chat with the request/task ID and reason so it can reassign
or drop. If still unresolved, call notify once and leave the task alone until its state changes.
For API errors retry by mail, one per window, doubling back-off up to two hours. Call notify once
after three failures and leave it alone. For held/paused jobs notify once; only the owner resumes.
Do not take over leases, restart services, edit session or coordination files, send external posts,
or observe Inbox threads. A closed-target mail may restore it; a refusal is diagnostic, not permission.
Finish silently when nothing needs action."
  "Instructions delivered to the watchdog's bound session.")

(defun niwa-watchdog-stop-tick (workspace job)
  "Abort a deleted JOB's active tick in WORKSPACE, not an owner turn."
  (let ((id (plist-get job :id)))
    (when-let* ((session-id (plist-get job :session-id))
                (session (cl-find session-id (niwa-tool-ui--workspace-roots workspace)
                                  :key #'niwa-session-session-id :test #'equal))
                (root (niwa-session-root-buffer session)))
      (with-current-buffer root
        (when-let* ((request niwa--current-request)
                    ((not niwa-session--read-only-mode))
                    (info (niwa-engine-info (niwa-engine-owner request)))
                    ((eq (niwa-turn-trigger info) 'scheduled-wake))
                    ((cl-some (lambda (record) (equal id (plist-get (plist-get record :meta) :workspace-schedule)))
                              (plist-get (plist-get info :context) :wake-runs))))
          (niwa-abort root))))))

(defun niwa-watchdog--preset (workspace)
  "Check the declared tool routes for a new watchdog in WORKSPACE."
  (let ((preset (niwa-workspace-schedule-default-preset)))
    ;; Start from fresh defaults, without running preset hooks or inheriting session grants.
    (with-temp-buffer
      (setq-local niwa--session (niwa-session--create :workspace workspace :last-turn-trigger 'scheduled-wake)
                  gptel-tools nil)
      (niwa-preset--refresh-tools preset)
      (niwa-preset--setup-catalog preset)
      (niwa-preset--setup-extras preset)
      (when-let* ((missing (cl-loop for name in '("read" "apply-patch" "agent-start" "wait-for-mail"
                                                   "send-message" "interrupt-turn" "notify")
                                    unless (assoc name (niwa-tools--resource-routes nil name)) collect name)))
        (niwa-diagnostic-user-error
         (niwa-diagnostic-scope workspace)
         "Watchdog cannot use %s with %s; choose a capable `niwa-unattended-default-preset'"
         (string-join missing ", ") preset)))
    preset))

;;;###autoload
(defun niwa-watchdog ()
  "Toggle the bound watchdog job in the current workspace."
  (interactive)
  (let* ((workspace (or (niwa-workspace) (user-error "No workspace here")))
         (job (cl-find-if (lambda (entry) (plist-get entry :watchdog-scope))
                          (niwa-workspace-schedule-list workspace))))
    (if job
        (progn (niwa-workspace-schedule-delete workspace (plist-get job :id))
               (message "Watchdog disabled; its saved session remains"))
      (let* ((preset (niwa-watchdog--preset workspace))
             (choices (alist-get preset niwa-launch-menu))
             (provider (car (niwa-model--split-provider-string (niwa-model-current-provider-label))))
             (other (and niwa-watchdog-recommend-other-provider
                         (cl-find-if (lambda (choice)
                                       (and (niwa-model-resolve-provider choice t)
                                            (not (equal provider (car (niwa-model--split-provider-string choice))))))
                                     choices)))
             (model (completing-read "Watchdog model: " (cons "fast" choices) nil t nil nil (or other "fast")))
             (selection (niwa-model-resolve-workload nil (niwa-model-parse-selector model)))
             (entry (niwa-workspace-schedule-propose
                     (list :name "Watchdog" :preset preset :mode 'bound :when niwa-watchdog-interval
                           :prompt (format "Scope: %s. Window: %d seconds.\n%s"
                                           niwa-watchdog-scope niwa-watchdog-window niwa-watchdog--instructions)
                           :policy (list :model-provider (niwa-model--provider-label selection)
                                         :reasoning-effort (plist-get selection :effort))))))
        (setq entry (append entry (list :watchdog-scope niwa-watchdog-scope :keep-running-on-failure t)))
        (niwa-workspace-schedule-create workspace entry)
        (message "Watchdog enabled (scope: %s); it may message and interrupt without asking"
                 (plist-get entry :watchdog-scope))))))

(defun niwa-watchdog--watches-p (job session jobs store)
  "Return non-nil if JOB watches SESSION, given JOBS and coordination STORE."
  (let ((id (niwa-session-session-id session)))
    (pcase (plist-get job :watchdog-scope)
      ('workspace t)
      ('unattended
       (or (buffer-local-value 'niwa-workspace-schedule-run (niwa-session-root-buffer session))
           (and id (or (member id (plist-get store :tasks))
                       (cl-find id jobs :key (lambda (entry) (plist-get entry :session-id)) :test #'equal))))))))

(defun niwa-watchdog--closed-chat-state (workspace id)
  "Return `needed', `unreadable', or nil for WORKSPACE's closed chat ID."
  (when (and id (not (niwa-coordination--live-buffer id)))
    (condition-case nil
        (if (not (and (stringp id) (equal id (file-name-nondirectory id))
                      (not (member id '("" "." "..")))))
            'unreadable
          (let* ((directory (file-name-concat (niwa-session-artifacts-sessions-dir workspace) id))
                 (publication (niwa-session-publication-read directory)))
            (if publication
                (let* ((sidecar (niwa-session-codec-read (plist-get publication :sidecar)))
                       (outcome (plist-get sidecar :last-outcome)))
                  (cond ((not (and (equal id (plist-get sidecar :session-id))
                                   (niwa-session-persistence-workspace-matches-p
                                    workspace (plist-get sidecar :workspace)))) 'unreadable)
                        ((eq outcome 'error) 'needed)))
              (unless (niwa-session-control-fs-prove-absent directory) 'unreadable))))
      (error 'unreadable))))

(defun niwa-watchdog-check-state (workspace job)
  "Return `needed', `unreadable', or `quiet' for WORKSPACE's watchdog JOB."
  (let ((store (niwa-coordination--read workspace))
        (jobs (niwa-workspace-schedule-list workspace)))
    (cond
     ((or (cl-some (lambda (request)
                   (memq (plist-get request :status) '(launching awaiting unknown lost reported delivering)))
                 (plist-get store :requests))
        (cl-some (lambda (entry)
                   (and (not (plist-get entry :watchdog-scope))
                        (or (plist-get entry :hold-reason) (eq (plist-get entry :status) 'paused)
                            (> (or (plist-get entry :failures) 0) 0)))) jobs)
        (cl-some (lambda (session)
                   (let* ((id (niwa-session-session-id session))
                          (errorp (eq (niwa-session-last-outcome session) 'error)))
                     (and (not (equal id (plist-get job :session-id)))
                          (or (niwa-watchdog--watches-p job session jobs store)
                              (and errorp (equal id (plist-get store :chat-id))))
                          (or errorp (niwa-turn-busy-p (niwa-session-root-buffer session))))))
                 (niwa-tool-ui--workspace-roots workspace))) 'needed)
     (t (let ((chat (plist-get store :chat-id)))
          (or (and (not (equal chat (plist-get job :session-id)))
                   (niwa-watchdog--closed-chat-state workspace chat))
              'quiet))))))

(defun niwa-watchdog--interrupt-receipts (path sender cutoff)
  "Read target receipt PATH, refusing if SENDER intervened after CUTOFF."
  (let ((receipts (condition-case nil
                      (json-parse-string (niwa-session-control-fs-read-file path))
                    (niwa-session-control-fs-absent (make-hash-table :test #'equal)))))
    (when (> (gethash sender receipts 0) cutoff)
      (user-error "You already interrupted this session inside the watchdog window"))
    receipts))

(defun niwa-watchdog--interruptible-p (caller target request cutoff)
  "Check CALLER still watches TARGET's REQUEST and owner activity predates CUTOFF."
  (let* ((workspace (niwa-session-workspace caller))
         (sender (niwa-session-session-id caller))
         (store (niwa-coordination--read workspace))
         (jobs (niwa-workspace-schedule-list workspace))
         (job (and sender (cl-find-if (lambda (entry)
                                       (and (plist-get entry :watchdog-scope)
                                            (equal sender (plist-get entry :session-id))))
                                     jobs))))
    (and request (eq request niwa--current-request) (eq target niwa--session)
         (niwa-watchdog--watches-p job target jobs store)
         (not niwa-session--read-only-mode) (buffer-live-p niwa--view-buffer)
         (not (eq (niwa-tool-ui-root-trigger target) 'user))
         (not (> (or (niwa-session-last-user-turn-at target) 0) cutoff))
         (not (niwa-session-pending-steering target))
         (not (niwa-session-pending-follow-ups target))
         (not (niwa-view-interaction-pending-p niwa--view-buffer))
         (string-empty-p (string-trim (or (niwa-view-composer-draft-text niwa--view-buffer t) ""))))))

(defun niwa-watchdog-interrupt-session (caller address reason)
  "Interrupt a live background root at ADDRESS from CALLER, with REASON."
  (when (or niwa--agent-invocation (niwa-session-audit-session caller))
    (user-error "Only root sessions can interrupt workspace sessions"))
  (unless (and (stringp reason) (not (string-empty-p (string-trim reason))))
    (user-error "A session interrupt requires a reason"))
  (let* ((id (substring address (length "session:")))
         (sender (niwa-session-session-id caller))
         (target (cl-find id (niwa-tool-ui--workspace-roots (niwa-session-workspace caller))
                          :key #'niwa-session-session-id :test #'equal))
         (root (and target (niwa-session-root-buffer target))))
    (unless (and (buffer-live-p root) (not (eq caller target))
                 (not (buffer-local-value 'niwa-session--read-only-mode root)))
      (user-error "Target must be a different live, writable root in this workspace"))
    (with-current-buffer root
      (let ((request niwa--current-request)
            (path (file-name-concat (or (niwa-session-save-path target)
                                        (user-error "Target must be a saved session"))
                                    "watchdog-interrupts.json"))
            (cutoff (- (float-time) niwa-watchdog-window)))
        (unless (niwa-watchdog--interruptible-p caller target request cutoff)
          (user-error "Target is outside the watchdog scope or has no interruptible background turn"))
        (niwa-watchdog--interrupt-receipts path sender cutoff)
        ;; Held reason mail documents the stop without starting a replacement turn.
        (niwa-agent-control-enqueue-session-mail
         target (list :type 'MAIL :sender (concat "session:" sender) :recipient "/root"
                      :payload reason :timestamp (current-time) :held t) nil)
        (let ((receipts (niwa-watchdog--interrupt-receipts path sender cutoff)))
          (niwa-session-artifacts-assert-mutation-authority target root)
          (unless (niwa-watchdog--interruptible-p caller target request cutoff)
            (user-error "Target changed while recording the reason; nothing interrupted"))
          ;; A crash after this write conservatively spends the cooldown.
          (puthash sender (float-time) receipts)
          (niwa-session-control-fs-write-file path (json-serialize receipts)))
        (unless (niwa-watchdog--interruptible-p caller target request cutoff)
          (user-error "Target changed while recording the intervention; nothing interrupted"))
        (niwa-abort root)
        (list :path address :previous-activity 'running)))))

(provide 'niwa-watchdog)
;;; niwa-watchdog.el ends here
