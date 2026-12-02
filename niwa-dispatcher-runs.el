;;; niwa-dispatcher-runs.el --- Restricted event report runs -*- lexical-binding: t -*-

;;; Commentary:
;; Check the mandate and claim the thread before starting a saved chat.
;; The thread record, not the timed schedule store, owns the run.

;;; Code:

(require 'niwa-agent-control)
(require 'niwa-chat)
(require 'niwa-claude-code-isolation)
(require 'niwa-dispatcher)
(require 'niwa-dispatcher-support)
(require 'niwa-model-grant)
(require 'niwa-models)
(require 'niwa-notice-store)
(require 'niwa-permission-queue)
(require 'niwa-propose-checkout)
(require 'niwa-read-restriction)
(require 'niwa-sandbox)
(require 'niwa-session-artifacts)
(require 'niwa-session-control-fs)
(require 'niwa-session-control-transfer)
(require 'niwa-session-persistence)
(require 'niwa-turn)
(require 'niwa-utilities)
(require 'niwa-workspace-schedule)

;; `niwa-tool-propose'
(defvar niwa-propose-session-source)

;; `niwa-propose-assignment'
(autoload 'niwa-propose-assignment-discard "niwa-propose-assignment")
(autoload 'niwa-propose-assignment-restart "niwa-propose-assignment")

(defvar-local niwa-dispatcher--lift-status nil
  "Non-nil while waiting for the first suggestion turn or its owner lift card.")

(defun niwa-dispatcher--event-header-line (entry handle)
  "Render only schema facts from ENTRY and the assignment HANDLE."
  (if (seq-contains-p (gethash "kinds" entry) "comment")
      (format "- %S (comment): mention matched: %s; mention list truncated: %s"
              (gethash "id" entry)
              (if (niwa-dispatcher--mentions-p (gethash "mentions" entry) handle)
                  (prin1-to-string handle) "none")
              (if (eq t (gethash "mentions_truncated" entry)) "yes" "no"))
    (let* ((snapshot (gethash "snapshot" entry))
           (context (gethash "context" entry))
           (count (and (hash-table-p context) (gethash "behind_by" context)))
           (behind (and (hash-table-p snapshot) (gethash "behind" snapshot)))
           (ci (and (hash-table-p snapshot) (gethash "merge_base_ci" snapshot)))
           (status (cond ((eq behind t) "yes") ((eq behind :false) "no") (t "unknown")))
           (color (cond ((equal ci "success") "green")
                        ((member ci '("failure" "timed_out" "startup_failure" "action_required" "stale")) "red")
                        (t "unknown")))
           (kinds (seq-filter (lambda (kind)
                                (assoc kind niwa-workspace-schedule-event-kind-labels))
                              (gethash "kinds" entry))))
      (format "- %S (%s): behind base: %s%s; base CI at build time: %s%s"
              (gethash "id" entry) (string-join (append kinds nil) ", ") status
              (if (and (natnump count) (memq behind '(t :false)))
                  (format " (by %d)" count) "")
              color (if (and (eq behind t) (equal color "red"))
                        "; stale: recheck after rebase" "")))))

(defun niwa-dispatcher--event-prompt (schedule key thread entries publication)
  "Return SCHEDULE instructions, KEY, THREAD, ENTRIES and known PUBLICATION state."
  (let ((print-escape-newlines t) (print-escape-control-characters t)
        (handle (plist-get (plist-get schedule :event) :handle)))
    (format "%s\n\nEvent run\nAssignment: %S / %S\nThread: %S%s\nEntries:\n%s"
            (plist-get schedule :prompt) (car key) (cdr key) thread
            (let* ((last (plist-get publication :last))
                   (pr (plist-get last :change-request))
                   (push-tip (or (plist-get (plist-get publication :pending) :observed-push)
                                 (and last (not (plist-get last :complete))
                                      (plist-get (plist-get last :proposal) :commit)))))
              (concat (when (plist-get last :complete)
                        (format "\nPublished proposal PR: %S" (plist-get pr :url)))
                      (when push-tip
                        (format "\nFork tip %S was pushed; the PR write is not complete." push-tip))))
            (mapconcat (lambda (entry) (niwa-dispatcher--event-header-line entry handle))
                       entries "\n"))))

(defun niwa-dispatcher--enqueue-run-event (session thread entry)
  "Queue the THREAD's ENTRY as separate untrusted mail for SESSION."
  (let ((author (gethash "author" entry))
        (snapshot (gethash "snapshot" entry)))
    (niwa-agent-control-enqueue-event
     session (gethash "source" entry) thread (gethash "id" entry)
     (when (hash-table-p author)
       (cl-loop for (field key) in '(("id" :id) ("login" :login) ("type" :type)
                                    ("association" :association) ("edited" :edited))
                for value = (gethash field author)
                when (and value (not (eq value :null)))
                append (list key (if (eq key :edited) (eq value t) value))))
     (concat
      (when (seq-contains-p (gethash "kinds" entry) "comment")
        (format "Mention facts: %s; list truncated: %s\n"
                (json-serialize (vconcat (gethash "mentions" entry)))
                (if (eq t (gethash "mentions_truncated" entry)) "yes" "no")))
      (when snapshot
        (niwa--truncate-bytes (json-serialize snapshot) 65536 "\n[Snapshot truncated]"))))))

(defun niwa-dispatcher--suggestion-acp-provider (workdir)
  "Return the checked Claude Code provider for a suggestion in WORKDIR."
  (let* ((default-acp (niwa-dispatcher-default-acp-p))
         (provider (if default-acp
                       (list :backend (default-value 'gptel-backend)
                             :model (default-value 'gptel-model))
                     (niwa-model-resolve-provider "Claude Code:sonnet" t))))
    (unless (plist-get provider :backend)
      (user-error "Register Claude Code before starting a suggestion with it"))
    (niwa-dispatcher-require-acp-support
     workdir (niwa-chat-default-preset) (plist-get provider :model))
    provider))

(defun niwa-dispatcher-suggestion-acp-p (notice)
  "Return non-nil if NOTICE's workspace supports a Claude Code suggestion."
  (when-let* ((workdir (plist-get notice :workspace)))
    (condition-case nil (niwa-dispatcher--suggestion-acp-provider workdir)
      (user-error nil))))

(defun niwa-dispatcher-start-suggestion (notice cause &optional engine)
  "Start owner NOTICE's CAUSE in a restricted session, returning its data buffer.
ENGINE is `acp' for explicit Claude Code or t for explicit gptel fallback."
  (let* ((default-directory (plist-get notice :workspace))
         (thread (plist-get notice :thread))
         (provider
          (cond ((eq engine 'acp) (niwa-dispatcher--suggestion-acp-provider default-directory))
                ((and (not engine) (niwa-dispatcher-default-acp-p))
                 (user-error "Choose Start with Claude Code (scoped key and budget) or Start with gptel"))
                (t (let ((backend (niwa-dispatcher-validate-backend
                                   (default-value 'niwa-dispatcher-backend))))
                     (list :backend backend :model (if (eq backend (default-value 'gptel-backend))
                                                      (default-value 'gptel-model)
                                                    (car (gptel-backend-models backend))))))))
         (conflict (when (plist-get (plist-get cause :action) :proposal-assignment)
                     (niwa-propose-assignment-restart notice cause)))
         (entries (if conflict (plist-get conflict :entries)
                    (niwa-dispatcher-suggestion-entries
                     (niwa-dispatcher-read-record thread) notice cause :start)))
         workspace session-id source buffer committed forge-binding)
    (dolist (entry entries)
      (let* ((instance (gethash "source" entry))
             (binding (niwa-forge-instance-binding instance))
             (reason (niwa-dispatcher-forge-binding-problem instance binding)))
        (when reason (user-error "%s" reason))
        (unless (niwa-dispatcher-entry-binding-p entry binding)
          (user-error "This suggestion belongs to a different forge endpoint"))
        (when (and forge-binding (not (equal forge-binding binding)))
          (user-error "This suggestion mixes forge destinations"))
        (setq forge-binding binding)))
    (unless (eq engine 'acp)
      (let ((probe (niwa-sandbox-read-restriction-probe default-directory)))
        (unless (plist-get probe :available)
          (user-error "Event read restriction unavailable: %s" (plist-get probe :reason)))))
    (setq workspace (niwa-workspace-schedule-workspace default-directory)
          session-id (niwa-session-persistence-allocate-session-id
                      (niwa-session-artifacts-sessions-dir workspace))
          source (apply #'niwa-propose-checkout-prepare default-directory thread session-id nil
                        (plist-get conflict :closure)
                        (when (equal (cadr forge-binding) "gitlab") (list forge-binding))))
    (unwind-protect
        (progn
          (setq buffer (niwa-chat-create-fresh
                        "Event suggestion" workspace (plist-get source :checkout)
                        (list :source-text-p t :session-id session-id)))
          (with-current-buffer buffer
            (setq-local niwa-propose-session-source source)
            (niwa--ensure-chat-preset buffer)
            (niwa-model-set-session-provider niwa--session provider)
            (niwa-session-artifacts-save niwa--session buffer nil t)
            ;; Mail must be durable before the notice is retired; only the winner submits.
            (dolist (entry entries)
              (niwa-dispatcher--enqueue-run-event niwa--session thread entry))
            (if conflict
                (niwa-propose-assignment-discard notice cause)
              (niwa-dispatcher--remove-suggestion
               notice cause :start (mapcar (lambda (entry) (gethash "id" entry)) entries)))
            (setq committed t)
            (setq niwa-dispatcher--lift-status 'after-turn)
            (condition-case err
                (niwa--submit-generated-turn
                 (if conflict
                     "A prior proposal could not be re-applied. Use the attached EVENT mail and current checkout to assess and prepare the change again."
                   "Summarize what happened in the attached EVENT mail and identify anything that needs my attention."))
              (error
               (setq niwa-dispatcher--lift-status nil)
               (niwa-diagnostic-message default-directory "First event request could not start: %s"
                                        (error-message-string err)))))
          buffer)
      (unless committed
        (niwa-chat-discard-buffers buffer)
        (with-demoted-errors "niwa: could not retire unused suggestion checkout: %S"
          (niwa-propose-checkout-retire default-directory thread session-id))))))

;;;###autoload
(defun niwa-dispatcher-request-lift ()
  "Ask the owner whether to lift this chat's interactive read restriction."
  (interactive)
  (let ((buffer (or (bound-and-true-p niwa--data-buffer) (current-buffer))))
    (with-current-buffer buffer
      (let ((session niwa--session))
        (unless (and session (eq (niwa-session-root-buffer session) buffer)
                     (niwa-session-source-text-p session)
                     (not (niwa-session-source-text-unattended-p session))
                     (not (niwa-session-audit-session session)))
          (user-error "This chat has no owner-liftable read restriction"))
        (when niwa-dispatcher--lift-status
          (user-error "Wait for the first event turn or answer the pending lift card"))
        (niwa-session-artifacts-assert-new-mutation-authority session)
        (setq niwa-dispatcher--lift-status 'pending)
        (condition-case err
            (niwa-permission-request
             (list :kind 'generic :tool-name "Lift read restriction" :owner-only t :origin "/root"
                   :detail (concat "Allow this session to read host data normally available to Niwa, even though its history contains untrusted event text."
                                   (when (and (niwa-engine-external-p gptel-backend)
                                              (niwa-claude-code-isolation-session session))
                                     " Tools can now read outside the restricted roots. This session still uses the scoped API key and its remaining budget."))
                   :callback
                   (lambda (outcome)
                     (when (buffer-live-p buffer)
                       (with-current-buffer buffer
                         (setq niwa-dispatcher--lift-status nil)
                         (when (and (eq outcome 'allow-once) (eq niwa--session session))
                           (niwa-session-artifacts-assert-new-mutation-authority session)
                           (niwa-read-restriction--clear session 'owner-card)
                           (condition-case failure
                               (niwa-session-artifacts-save session buffer nil t)
                             (error
                              (setf (niwa-session-source-text-p session) t)
                              (signal (car failure) (cdr failure)))))))))
             session)
          (error
           (setq niwa-dispatcher--lift-status nil)
           (signal (car err) (cdr err))))))))

(defun niwa-dispatcher--suggestion-turn-settled (_outcome)
  "Offer the lift card after the first restricted request settles."
  (when (eq niwa-dispatcher--lift-status 'after-turn)
    (setq niwa-dispatcher--lift-status nil)
    (niwa-dispatcher-request-lift)))

(add-hook 'niwa-turn-settled-functions #'niwa-dispatcher--suggestion-turn-settled)

(defun niwa-dispatcher-notify-run (run text key)
  "Record RUN's notice KEY and publish TEXT to its thread's notice slot.
Return the notice store receipt, or nil if it already accepted KEY."
  (let ((thread (plist-get run :thread))
        (assignment (plist-get run :assignment))
        (session-id (plist-get run :session-id)))
    (niwa-dispatcher-update-record
     thread
     (lambda (record)
       (let ((current (plist-get record :run)))
         (unless (and current (equal session-id (plist-get current :session-id))
                      (equal assignment (plist-get current :assignment)))
           (error "Notify no longer owns the event run")))
       (cl-pushnew key (plist-get record :notify-keys) :test #'equal)
       record))
    ;; Reuse the key if a replay lands between the record and notice commits.
    (niwa-notice-store-add (car assignment) 'notify text key :thread thread
                           :action (list :session-id session-id) :push t :run-id session-id)))

(defun niwa-dispatcher--thread-held-p (record)
  "Return non-nil if any assignment holds the thread in RECORD."
  (seq-some (lambda (pair) (plist-get (cdr pair) :hold)) (plist-get record :assignments)))

(defun niwa-dispatcher--section-runnable-p (section now)
  "Return non-nil if SECTION has waiting work eligible at NOW."
  (and (plist-get section :waiting)
       (<= (or (plist-get section :retry) now) now)))

(defun niwa-dispatcher--publish-hold (record)
  "Publish any unannounced hold in RECORD, still current under the lock."
  (when-let* ((hold (niwa-dispatcher--thread-held-p record))
              ((consp hold))
              ((plist-get hold :pending)))
    (let ((thread (plist-get record :thread)))
      (niwa-session-control-fs-call-with-locks
       (list (niwa-dispatcher-directory))
       (lambda (lock)
         ;; A crash after publication retries with the same notice key.
         (let ((current (niwa-dispatcher-read-record thread)))
           (dolist (pair (plist-get current :assignments))
             (when-let* ((hold (plist-get (cdr pair) :hold))
                         ((plist-get hold :pending)))
               (niwa-notice-store-add
                (caar pair) 'hold
                (if-let* ((reason (niwa-model-grant-stop-reason (plist-get hold :broker-state))))
                    (format "Event report held: %s. Release to start a new run." reason)
                  "Event report failed twice. Release to retry the waiting entries.")
                (plist-get hold :key) :thread thread :push t
                :action (list :session-id (plist-get hold :session-id) :release t))
               (setf (plist-get hold :pending) nil)))
           (niwa-dispatcher--commit-record thread (lambda (_) current) nil lock)))))))

(defun niwa-dispatcher-release-hold (notice cause)
  "Release only the current hold matching owner NOTICE and CAUSE."
  (let ((thread (plist-get notice :thread))
        (root (plist-get notice :workspace))
        (key (plist-get cause :key))
        (directory (niwa-dispatcher-directory)))
    (unless (and directory (stringp thread))
      (user-error "This report is no longer held"))
    (niwa-session-control-fs-call-with-locks
     (list directory)
     (lambda (lock)
       (let ((saved
              (niwa-dispatcher--commit-record
               thread
               (lambda (record)
                 (let ((pair (seq-find
                              (lambda (assignment)
                                (and (equal (file-name-as-directory (caar assignment)) root)
                                     (equal (plist-get (plist-get (cdr assignment) :hold) :key) key)))
                              (plist-get record :assignments))))
                   (unless pair (user-error "This report is no longer held"))
                   (setf (plist-get (cdr pair) :hold) nil
                         (plist-get (cdr pair) :retry) nil)
                   (niwa-dispatcher--retire-hold-cause record (caar pair) key)))
               nil lock)))
         (condition-case err
             (niwa-dispatcher--clear-closed-causes saved lock)
           (error (niwa-diagnostic-message root "Released report; notice cleanup will retry (%s)" (car err)))))))
    (unless (eq niwa-dispatcher--started 'stopped)
      (run-at-time 0 nil #'niwa-dispatcher-scan))))

(defun niwa-dispatcher-settle-run (run outcome)
  "Settle RUN's current claim with OUTCOME, consuming mail only on success."
  (let ((thread (plist-get run :thread))
        (session-id (plist-get run :session-id))
        (now (niwa-schedule-now))
        settled)
    (let* ((stop (and (stringp session-id) (niwa-model-grant-stop-state session-id)))
           (record
           (niwa-dispatcher-update-record
            thread
            (lambda (record)
              (let ((current (plist-get record :run)))
                (setq settled (and session-id (equal session-id (plist-get current :session-id))))
                (when settled
                  (let* ((key (plist-get current :assignment))
                         (ids (plist-get current :entries))
                         (section (cdr (assoc key (plist-get record :assignments)))))
                    (cond
                     ((and (eq outcome 'success) (not stop))
                      (dolist (field '(:waiting :context))
                        (let* ((entries (plist-get section field))
                               (delivered (lambda (entry) (member (gethash "id" entry) ids))))
                          (setq record (niwa-dispatcher--consume-entries record (seq-filter delivered entries)))
                          (setf (plist-get section field) (seq-remove delivered entries))))
                      (setf (plist-get section :retry) nil))
                     ((or stop (plist-get section :retry))
                      (let ((cause (concat "hold:" session-id)))
                        (push (cons (car key) cause) (plist-get record :close-causes))
                        (setf (plist-get section :hold)
                              (list :key cause :session-id session-id :pending t :broker-state stop))
                        (when stop (setf (plist-get section :retry) nil))))
                     (t (setf (plist-get section :retry) (+ now (* 15 60)))))
                    (setf (alist-get key (plist-get record :assignments) nil nil #'equal) section))
                  (setq record (plist-put record :run nil))))
              record))))
      (when settled
        (unwind-protect
            (progn
              (when (and (not (memq outcome '(setup-error interrupted)))
                         (not (eq niwa-dispatcher--started 'stopped))
                         (default-value 'niwa-dispatcher-unattended))
                ;; Leave request cleanup before running the normal admission scan again.
                (run-at-time 0 nil #'niwa-dispatcher-scan))
              (condition-case err
                  (niwa-dispatcher--publish-hold record)
                (error (niwa-diagnostic-message 'global "Dispatcher hold notice will retry (%s)" (car err)))))
          (niwa-dispatcher--release-idle-leases)))
      record)))

(defun niwa-dispatcher-reconcile-run (record)
  "Settle abandoned claims in RECORD and replay any pending hold notice."
  (let* ((run (plist-get record :run))
         (thread (plist-get record :thread))
         (session-id (plist-get run :session-id)))
    (if (and (stringp session-id) (memq (plist-get run :state) '(starting running)))
        (let ((buffer (niwa-session-control-transfer-root-buffer-for-id session-id)))
          ;; Reconciliation holds the dispatcher lease.  Only this origin's
          ;; request or pending settlement can still own the slot.
          (unless (and (buffer-live-p buffer)
                       (equal (plist-get run :instance) niwa-dispatcher--instance)
                       (niwa-turn-busy-p buffer))
            (when (and (buffer-live-p buffer)
                       (with-current-buffer buffer
                         (and niwa--session
                              (niwa-session-source-text-unattended-p niwa--session)
                              (when-let* ((workspace (niwa-session-workspace niwa--session)))
                                (equal (car (plist-get run :assignment))
                                       (directory-file-name (niwa-workspace-root workspace)))))))
              (niwa-chat-discard-buffers buffer))
            (niwa-dispatcher-settle-run (list :thread thread :session-id session-id) 'interrupted)))
      (niwa-dispatcher--publish-hold record))))

(defun niwa-dispatcher--waiting-since (section)
  "Return the earliest publication time in SECTION's waiting mail, or nil."
  (when-let* ((waiting (plist-get section :waiting)))
    (cl-loop for entry in waiting
             minimize (niwa-dispatcher--utc-nanoseconds (gethash "published_at" entry)))))

(defun niwa-dispatcher--claim-run (thread key workspace schedule session-id queued-at)
  "Claim THREAD for KEY and SESSION-ID if still waiting since QUEUED-AT.
Prove WORKSPACE's SCHEDULE is still approved and reserve a host slot."
  (niwa-session-control-fs-call-with-locks
   ;; Anyone taking both locks must take the dispatcher lock first.
   (list (niwa-dispatcher-directory) (niwa-workspace-schedule--path workspace))
   (lambda (lock _schedule-lock)
     ;; Count and reserve under the same lock used by every record writer.
     (let ((active 0))
       (niwa-dispatcher-map-records
        (lambda (record) (when (plist-get record :run) (cl-incf active))))
       (when-let* (((< active (default-value 'niwa-dispatcher-run-limit)))
                   (mandate (and (plist-get schedule :event)
                                 (niwa-workspace-schedule-event-mandate schedule)))
                   ((eq (plist-get schedule :status) 'active))
                   ((equal schedule (niwa-workspace-schedule-get workspace (cdr key)))))
         (niwa-dispatcher--commit-record
          thread
          (lambda (record)
            (let ((section (cdr (assoc key (plist-get record :assignments))))
                  (assignment (cons key mandate))
                  (expiry (plist-get schedule :expires-at))
                  (started-at (niwa-schedule-now)))
              (if (and (not (eq niwa-dispatcher--started 'stopped))
                       (or (not expiry) (< started-at expiry))
                       (not (plist-get record :run))
                       (not (member key (plist-get record :pending-checkouts)))
                       (not (plist-get record :support-pause-outbox))
                       (not (niwa-dispatcher--thread-held-p record))
                       (niwa-dispatcher--section-runnable-p section started-at)
                       (equal queued-at (niwa-dispatcher--waiting-since section))
                       (seq-every-p
                        (lambda (field)
                          (seq-every-p (lambda (entry)
                                         (niwa-dispatcher--entry-in-mandate-p entry field assignment))
                                       (plist-get section field)))
                        '(:waiting :context))
                       (niwa-dispatcher-unattended-p (list (car key))))
                  (progn
                    (when (equal "propose" (plist-get mandate :ceiling))
                      (setf (alist-get key (plist-get record :assignments) nil nil #'equal)
                            (plist-put section :checkout t)))
                    (plist-put record :run
                               (list :assignment key :session-id session-id :started-at started-at
                                     :instance niwa-dispatcher--instance
                                     :entries (mapcar (lambda (entry) (gethash "id" entry))
                                                      (append (plist-get section :waiting)
                                                              (plist-get section :context)))
                                     :state 'starting)))
                record)))
          t lock))))))

(defun niwa-dispatcher--claim-and-launch (thread key workspace schedule queued-at)
  "Claim THREAD for KEY waiting since QUEUED-AT and launch SCHEDULE in WORKSPACE."
  (let* ((session-id (niwa-session-persistence-allocate-session-id
                      (niwa-session-artifacts-sessions-dir workspace)))
         (claimed
          (niwa-dispatcher--claim-run
           thread key workspace schedule session-id queued-at)))
    (when (equal session-id (plist-get (plist-get claimed :run) :session-id))
      (let* ((section (cdr (assoc key (plist-get claimed :assignments))))
             (entries (append (plist-get section :waiting) (plist-get section :context)))
             (launched
              (condition-case err
                  (niwa-workspace-schedule-launch-event
                   workspace schedule thread session-id
                   (niwa-dispatcher--event-prompt schedule key thread entries (plist-get section :publication))
                   (lambda (session)
                     (dolist (entry entries)
                       (niwa-dispatcher--enqueue-run-event session thread entry))))
                (error
                 (niwa-dispatcher-settle-run (list :thread thread :session-id session-id) 'setup-error)
                 (niwa-diagnostic-message 'global "Dispatcher event setup failed (%s)" (car err))
                 nil))))
        (when launched
          (niwa-dispatcher-update-record
           thread
           (lambda (record)
             (let ((run (plist-get record :run)))
               (when (equal session-id (plist-get run :session-id))
                 (setf (plist-get run :state) 'running)))
             record)))))))

(defun niwa-dispatcher-start-runs (assignments)
  "Start eligible runs for indexed event ASSIGNMENTS, oldest waiting mail first."
  (when (and (not (eq niwa-dispatcher--started 'stopped))
             (default-value 'niwa-dispatcher-unattended))
    (let ((slots (default-value 'niwa-dispatcher-run-limit))
          (now (niwa-schedule-now))
          queue)
      (niwa-dispatcher-map-records
       (lambda (record)
         (cond
          ((plist-get record :run) (cl-decf slots))
          ((not (niwa-dispatcher--thread-held-p record))
           (pcase-dolist (`(,key . ,section) (plist-get record :assignments))
             (when (niwa-dispatcher--section-runnable-p section now)
               (push (list (niwa-dispatcher--waiting-since section)
                           (plist-get record :thread) key) queue)))))))
      (when (> slots 0)
        (cl-loop with started
                 for (at thread key) in
                 (sort queue (lambda (a b) (if (= (car a) (car b))
                                               (string< (cadr a) (cadr b))
                                             (< (car a) (car b)))))
                 while (> slots 0)
                 when (when-let* (((not (member thread started)))
                                  (indexed (assoc key assignments))
                                  (workspace (niwa-workspace-schedule-workspace (car key)))
                                  (schedule (niwa-workspace-schedule-get workspace (cdr key)))
                                  ((equal (cdr indexed) (niwa-workspace-schedule-event-mandate schedule)))
                                  ((niwa-dispatcher-check-launch workspace thread schedule)))
                        (niwa-dispatcher--claim-and-launch thread key workspace schedule at))
                 do (push thread started) (cl-decf slots))))))

(provide 'niwa-dispatcher-runs)
;;; niwa-dispatcher-runs.el ends here
