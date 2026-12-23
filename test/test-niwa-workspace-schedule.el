;;; test-niwa-workspace-schedule.el --- Workspace schedules fire runs -*- lexical-binding: t -*-

;;; Commentary:
;; The scheduler seam for workspace schedules: store an approved schedule,
;; advance the injectable clock and run the scheduler.  A run creates a new
;; saved session; the provider request is replaced by recording the submission.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa)
(require 'niwa-chat)
(require 'niwa-notify)
(require 'niwa-presets)
(require 'niwa-pipeline)
(require 'niwa-schedule)
(require 'niwa-session-artifacts)
(require 'niwa-session-control-fs)
(require 'niwa-session-durability)
(require 'niwa-session-persistence)
(require 'niwa-structs)
(require 'niwa-tool-notify)
(require 'niwa-turn)
(require 'niwa-watchdog)
(require 'niwa-workspace-schedule)
(require 'niwa-workspace-schedule-runs)
(require 'niwa-transport)
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))

(defconst niwa-workspace-schedule-test--now 1795176000
  "2026-11-20 13:00:00 in Europe/Zurich (12:00 UTC).")

(defconst niwa-workspace-schedule-test--policy
  '(:model-provider "ws-test:ws-model" :reasoning-effort nil)
  "An approved implementation policy.")

(defmacro niwa-workspace-schedule-test--with-workspace (&rest body)
  "Run BODY with `workspace' at `root', a fixed clock `now' and recorded turns.
`submitted' holds (PROMPT TRIGGER POLICY BUFFER) for each started run, newest
first.  `restart' drops every in-memory trace of the scheduler and the run
sessions, as an Emacs restart would."
  (declare (indent 0) (debug t))
  `(let* ((root (make-temp-file "niwa-workspace-schedule-" t))
          (niwa-user-dir (file-name-as-directory (file-name-concat root "user")))
          (workspace (test-niwa-session-persistence--make-workspace
                      (file-name-concat root "workspace")))
          (now niwa-workspace-schedule-test--now)
          (niwa-schedule-clock (lambda () now))
          (zone (getenv "TZ"))
          (before (buffer-list))
          ;; The standard presets, without leaking them to other tests.
          (niwa-preset--registry niwa-preset--registry)
          (gptel--known-presets gptel--known-presets)
          (gptel--known-backends gptel--known-backends)
          submitted)
     (set-time-zone-rule "Europe/Zurich")
     (niwa-tools-register)
     (niwa--define-presets)
     (put 'ws-model :reasoning-effort '(member low high))
     (gptel-make-openai "ws-test" :key "test" :models '(ws-model ws-other))
     (unwind-protect
         (cl-letf (((symbol-function 'niwa--submit-generated-turn)
                    ;; A real turn would send a provider request.
                    (lambda (prompt &optional _display _submission _outcome trigger)
                      (push (list prompt trigger
                                  (niwa-workspace-schedule-test--selection)
                                  (current-buffer))
                            submitted))))
           (cl-flet ((restart ()
                       (niwa-workspace-schedule-test--kill-runs before)
                       (setq niwa-schedule--workspaces nil)
                       (niwa-schedule--rearm)))
             ,@body))
       (niwa-workspace-schedule-test--kill-runs before)
       (setq niwa-schedule--workspaces nil)
       (niwa-schedule--rearm)
       (should-not niwa-schedule--timer)
       (set-time-zone-rule zone)
       (delete-directory root t)
       (niwa-workspace-clear-registry))))

(niwa-deftest niwa-schedule-pending-summary ()
  ,test
  (test)
  :doc "only active workspace jobs contribute; their prompts never enter the snapshot"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((session (niwa-session-create "Planning" workspace))
           (a (niwa-workspace-schedule-test--create workspace :when "20m"))
           (b (niwa-workspace-schedule-test--create workspace :when "10m")))
      (should (equal (cons (+ now 600) 2) (niwa-schedule-pending-summary workspace session)))
      (should (equal (list :id (plist-get b :id) :due (+ now 600) :name "Triage")
                     (car (niwa-schedule-pending-snapshot workspace))))
      (niwa-workspace-schedule-set-paused workspace (plist-get b :id) t)
      (should (equal (cons (+ now 1200) 1) (niwa-schedule-pending-summary workspace session)))
      (niwa-workspace-schedule-delete workspace (plist-get a :id))
      (should-not (niwa-schedule-pending-summary workspace session)))))

(niwa-deftest niwa-workspace-schedule-run-retention ()
  ,test
  (test)
  :doc "idle session cleanup expires only settled history not needed for overlap"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((id (plist-get (niwa-workspace-schedule-test--create workspace) :id))
           (dir (niwa-workspace-schedule--path workspace id "runs"))
           (commit (symbol-function 'niwa-workspace-schedule--commit))
           (niwa-session-max-age-days 30)
           (cutoff (- (float-time) (* 30 86400))))
      ;; Inactive legacy schedules have not had their overlap index seeded.
      (niwa-workspace-schedule-set-paused workspace id t)
      (dolist (row '((1 launched done "older") (2 launched done "latest")
                     (3 launched nil nil) (4 skipped skipped nil) (5 expired expired nil)
                     (6 skipped skipped nil) (7 future done nil) (8 skipped skipped nil)))
        (pcase-let ((`(,at ,status ,outcome ,session) row))
          (niwa-workspace-schedule--commit
           workspace (list (list :op 'create :path (niwa-workspace-schedule--run-path workspace id at)
                                 :content (prin1-to-string
                                           (list :schedule-id (if (= at 8) "other" id)
                                                 :scheduled-at at :fired-at at :status status
                                                 :outcome outcome :session-id session
                                                 :settled-at (if (= at 6) (floor (float-time)) at))))))))
      (with-temp-file (file-name-concat dir "notes") (insert "keep"))
      ;; Move the index between inspection and deletion, as another writer could.
      (cl-letf (((symbol-function 'niwa-workspace-schedule--commit)
                 (lambda (ws ops &rest options)
                   (when (cl-find 'delete-file ops :key (lambda (op) (plist-get op :op)))
                     (niwa-workspace-schedule-update ws id (lambda (job) (plist-put job :last-scheduled-at 4))))
                   (apply commit ws ops options))))
        (niwa-workspace-schedule-cleanup-runs workspace cutoff))
      (should (file-exists-p (file-name-concat dir "4.eld")))
      (niwa-workspace-schedule-cleanup-runs workspace cutoff)
      (should (file-exists-p (file-name-concat dir "1.eld"))) ; unindexed legacy session
      (niwa-workspace-schedule-update workspace id (lambda (job) (plist-put job :last-claimed-at 2)))
      (let ((noninteractive nil)
            (niwa-session-persistence--cleanup-throttle (make-hash-table :test #'equal))
            callback)
        (cl-letf (((symbol-function 'niwa-transport-schedule-idle)
                   (lambda (_table _key _tag _path thunk) (setq callback thunk))))
          (niwa-session-persistence-schedule-cleanup workspace))
        (should (file-exists-p (file-name-concat dir "1.eld")))
        (funcall callback))
      (should (equal (directory-files dir nil "\\`[^.]")
                     '("2.eld" "3.eld" "4.eld" "6.eld" "7.eld" "8.eld" "notes"))))))

(defun niwa-workspace-schedule-test--kill-runs (before)
  "Kill the session buffers created since buffer list BEFORE."
  (dolist (buffer (buffer-list))
    (unless (memq buffer before)
      (when-let* ((session (buffer-local-value 'niwa--session buffer)))
        (when (eq buffer (niwa-session-root-buffer session))
          (test-niwa-session-persistence--release-and-kill buffer session))))
    (when (and (buffer-live-p buffer) (not (memq buffer before)))
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buffer)))))

(defun niwa-workspace-schedule-test--selection ()
  "Return the current buffer's model and effort as a policy plist."
  (list :model-provider (format "%s:%s" (gptel-backend-name gptel-backend)
                                (gptel--model-name gptel-model))
        :reasoning-effort gptel-reasoning-effort))

(defun niwa-workspace-schedule-test--create (workspace &rest overrides)
  "Store an approved schedule in WORKSPACE with OVERRIDES and return it."
  (niwa-workspace-schedule-create
   workspace
   (niwa-workspace-schedule-propose
    (append overrides
            (list :name "Triage" :when "0 7 * * 1-5"
                  :prompt "Triage new GitHub issues; notify only release blockers."
                  :preset 'niwa-standard
                  :policy niwa-workspace-schedule-test--policy)))))

(niwa-deftest niwa-workspace-schedule-default-preset ()
  ,test
  (test)
  :doc "an omitted schedule preset follows `niwa-unattended-default-preset', nil restores niwa-standard and an explicit preset wins"
  (niwa-workspace-schedule-test--with-workspace
   (let ((propose (lambda (&rest extra)
                   (plist-get
                    (niwa-workspace-schedule-propose
                     (append extra
                             (list :name "Triage" :when "0 7 * * 1-5" :prompt "Triage."
                                   :policy niwa-workspace-schedule-test--policy)))
                    :preset))))
    (should (eq 'niwa-minimal (funcall propose)))
    (let ((niwa-unattended-default-preset nil))
      (should (eq 'niwa-standard (funcall propose))))
    (let ((niwa-unattended-default-preset 'niwa-standard))
      (should (eq 'niwa-standard (funcall propose)))
      (should (eq 'niwa-minimal (funcall propose :preset 'niwa-minimal)))))))

(niwa-deftest niwa-workspace-schedule-run-due ()
  ,test
  (test)
  :doc "a due schedule starts a new saved session with its preset, policy and prompt, quietly and without a window"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace))
           (id (plist-get schedule :id))
           (windows (window-list nil t))
           (selected (selected-window)))
      ;; Friday 2026-11-20 13:00; next weekday 07:00 is Monday 2026-11-23.
      (should (equal "2026-11-23T07:00:00+01:00"
                     (niwa-schedule-format-time (plist-get schedule :due))))
      (should niwa-schedule--timer)
      (setq now (+ (plist-get schedule :due) 5))
      (niwa-schedule-run-due)
      (should (= 1 (length submitted)))
      (pcase-let ((`(,prompt ,trigger ,policy ,buffer) (car submitted)))
        (should (equal "Triage new GitHub issues; notify only release blockers." prompt))
        (should (eq 'workspace-schedule (plist-get trigger :turn-trigger)))
        (should (eq (buffer-local-value 'niwa-workspace-schedule-run buffer)
                    (plist-get trigger :workspace-schedule-run)))
        (should (equal niwa-workspace-schedule-test--policy policy))
        (let ((session (buffer-local-value 'niwa--session buffer)))
          (should (equal "Triage 2026-11-23 07:00" (niwa-session-name session)))
          (should (eq 'niwa-standard (niwa-session-preset-name session)))
          (should (niwa-session-save-path session))
          (let ((run (car (niwa-workspace-schedule-runs workspace id))))
            (should (equal (niwa-session-session-id session) (plist-get run :session-id)))
            (should (eq 'launched (plist-get run :status)))
            (should (= (plist-get schedule :due) (plist-get run :scheduled-at)))
            (should (= now (plist-get run :fired-at))))))
      (should (equal windows (window-list nil t)))
      (should (eq selected (selected-window)))
      ;; The next run is Tuesday 07:00, timed from this firing.
      (should (equal "2026-11-24T07:00:00+01:00"
                     (niwa-schedule-format-time
                      (plist-get (niwa-workspace-schedule-get workspace id) :due))))))

  :doc "a later background-event turn in a run session runs under the approved policy"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((policy '(:model-provider "ws-test:ws-model" :reasoning-effort high))
           (schedule (niwa-workspace-schedule-test--create
                      workspace :when "30m" :policy policy))
           (global-model (default-value 'gptel-model)))
      (setq now (plist-get schedule :due))
      (niwa-schedule-run-due)
      (let* ((buffer (nth 3 (car submitted)))
             (session (buffer-local-value 'niwa--session buffer)))
        (should (equal policy (nth 2 (car submitted))))
        ;; The run itself schedules a wake-up; it fires as a background event.
        (with-current-buffer buffer
          (niwa-schedule-create session buffer "20m" "Check again"))
        (setq now (+ now 1200))
        (niwa-schedule-run-due)
        (niwa-test--await 5 "The wake-up did not start a turn"
          (= 2 (length submitted)))
        (pcase-let ((`(,_prompt ,trigger ,selection ,turn-buffer) (car submitted)))
          (should (eq 'scheduled-wake (plist-get trigger :turn-trigger)))
          (should (eq buffer turn-buffer))
          (should (equal policy selection))))
      (should (eq global-model (default-value 'gptel-model)))))

  :doc "a run due while the previous run's session is still working is skipped and recorded"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get schedule :id)))
      (setq now (plist-get schedule :due))
      (niwa-schedule-run-due)
      (let ((first (nth 3 (car submitted))))
        ;; Submission can wait for provider admission without an active request.
        (should-not (niwa-turn-busy-p first))
        (setq now (+ now 1200))
        (niwa-schedule-run-due)
        (should (= 1 (length submitted)))
        (should (equal '(launched skipped)
                       (mapcar (lambda (run) (plist-get run :status))
                               (niwa-workspace-schedule-runs workspace id))))
        (should-not (plist-get (cadr (niwa-workspace-schedule-runs workspace id))
                               :session-id))
        ;; A current paused schedule can be resumed without a startup restore.
        (niwa-workspace-schedule-set-paused workspace id t)
        (delete-file (niwa-workspace-schedule--index-file
                      (niwa-workspace-schedule--root workspace)))
        (niwa-workspace-schedule-set-paused workspace id nil)
        ;; A skip does not replace the busy session, or require reading history.
        (cl-letf (((symbol-function 'niwa-workspace-schedule-runs)
                   (lambda (&rest _) (error "Firing read the full run history"))))
          (cl-incf now 1200)
          (niwa-schedule-run-due))
        (should (= 1 (length submitted)))
        (should (equal '(launched skipped skipped)
                       (mapcar (lambda (run) (plist-get run :status))
                               (niwa-workspace-schedule-runs workspace id))))
        (niwa--turn-record-settlement (gptel-make-fsm :info (list :buffer first)) 'success)
        (setq now (+ now 1200))
        (niwa-schedule-run-due)
        (should (= 2 (length submitted))))))

  :doc "restore, firing and expiry leave an unindexed schedule and its runs untouched"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((job (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get job :id))
           (root (niwa-workspace-schedule--root workspace))
           (path (niwa-workspace-schedule--path workspace id "schedule.eld"))
           (at (- (plist-get job :due) 1200))
           (run-path (niwa-workspace-schedule--run-path workspace id at))
           (run (niwa-workspace-schedule--bytes
                 (list :schedule-id id :scheduled-at at :fired-at at
                       :status 'skipped :outcome 'skipped :settled-at at)))
           (legacy (niwa-workspace-schedule--bytes (plist-put job :last-scheduled-at (+ at 1))))
           (niwa--warn-once-table (make-hash-table :test #'equal))
           warnings)
      (write-region legacy nil path nil 'silent)
      (write-region run nil run-path nil 'silent)
      (setq now (plist-get job :due))
      (niwa-test--with-captured-diagnostics warnings
        (should (niwa-workspace-schedule--restore-workspace workspace))
        (niwa-workspace-schedule-run-due root now)
        (niwa-workspace-schedule-cleanup-runs workspace now))
      (should (string-search "missing overlap index" warnings))
      (should-not submitted)
      (should (equal legacy (cdr (niwa-workspace-schedule--read path))))
      (should (equal run (cdr (niwa-workspace-schedule--read run-path))))
      (should (= 1 (length (niwa-workspace-schedule-runs workspace id))))
      (should (file-exists-p (niwa-workspace-schedule--index-file root)))))

  :doc "an obsolete policy blocks reading, replacing and firing a saved schedule"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((job (niwa-workspace-schedule-test--create workspace))
           (id (plist-get job :id))
           (path (niwa-workspace-schedule--path workspace id "schedule.eld"))
           (policy (plist-put (copy-sequence (plist-get job :policy)) :permission-mode 'ask))
           (bytes (niwa-workspace-schedule--bytes (plist-put (copy-sequence job) :policy policy)))
           warnings)
      (write-region bytes nil path nil 'silent)
      (should (string-search "scripts/migrate-sessions.el"
                             (error-message-string
                              (should-error (niwa-workspace-schedule-get workspace id)))))
      ;; The replacement has a valid current policy.  Refusal must precede
      ;; the callback, not just validation of its result.
      (should-error (niwa-workspace-schedule-update
                     workspace id (lambda (_) (plist-put (copy-sequence job) :name "Overwrite")))
                    :type 'niwa-implementation-policy-migration-required)
      (setq now (plist-get job :due))
      (niwa-test--with-captured-diagnostics warnings
        (niwa-workspace-schedule-run-due (niwa-workspace-schedule--root workspace) now))
      (should (string-search "scripts/migrate-sessions.el" warnings))
      (should-not submitted)
      (should-not (niwa-workspace-schedule-runs workspace id))
      (should (equal bytes (niwa-session-control-fs-read-file path)))))

  :doc "two same-named schedules due together each start their own run session"
  (niwa-workspace-schedule-test--with-workspace
    (let ((first (niwa-workspace-schedule-test--create workspace))
          (second (niwa-workspace-schedule-test--create workspace)))
      (setq now (plist-get first :due))
      (niwa-schedule-run-due)
      (should (= 2 (length submitted)))
      (should (equal '("Triage 2026-11-23 07:00" "Triage 2026-11-23 07:00 (2)")
                     (sort (mapcar (lambda (entry)
                                     (niwa-session-name
                                      (buffer-local-value 'niwa--session (nth 3 entry))))
                                   submitted)
                           #'string<)))
      (dolist (schedule (list first second))
        (should (eq 'launched (plist-get (car (niwa-workspace-schedule-runs
                                               workspace (plist-get schedule :id)))
                                         :status))))))

  :doc "a previous run still working in another Emacs is skipped until its first request settles"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get schedule :id)))
      (setq now (plist-get schedule :due))
      (niwa-schedule-run-due)
      (let* ((buffer (nth 3 (car submitted)))
             (session (buffer-local-value 'niwa--session buffer))
             (directory (niwa-session-save-path session))
             (first (car (niwa-workspace-schedule-runs workspace id))))
        ;; The run session moves to another live Emacs.
        (test-niwa-session-persistence--release-and-kill buffer session)
        (let ((niwa-session-durability--client-id (make-string 64 ?b)))
          (should (niwa-session-durability-lease-acquire directory "elsewhere")))
        (setq now (+ now 1200))
        (niwa-schedule-run-due)
        (should (= 1 (length submitted)))
        (should (eq 'skipped (plist-get (car (last (niwa-workspace-schedule-runs workspace id)))
                                        :status)))
        (niwa-schedule-restore)
        (should-not (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome))
        ;; That Emacs records the first request's settlement.
        (niwa-workspace-schedule-update-run
         workspace id (plist-get first :scheduled-at)
         (lambda (run) (plist-put run :settled-at now)))
        (setq now (+ now 1200))
        (niwa-schedule-run-due)
        (should (= 2 (length submitted))))))

  :doc "a run past the schedule's expiry is recorded as expired without a session"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create
                      workspace :when "every 1h" :expires "90m"))
           (id (plist-get schedule :id)))
      ;; Emacs slept through the first run and the expiry.
      (setq now (+ now 7200))
      (niwa-schedule-run-due)
      (should-not submitted)
      (let ((run (car (niwa-workspace-schedule-runs workspace id))))
        (should (eq 'expired (plist-get run :status)))
        (should (= (plist-get schedule :due) (plist-get run :scheduled-at))))
      (should (eq 'expired (plist-get (niwa-workspace-schedule-get workspace id) :status)))
      (should-not niwa-schedule--workspaces)))

  :doc "a run another Emacs already fired is not fired again"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (stale (copy-sequence niwa-schedule--workspaces)))
      (setq now (plist-get schedule :due))
      (niwa-schedule-run-due)
      ;; A second Emacs still remembers the old due time.
      (setq niwa-schedule--workspaces stale)
      (niwa-schedule-run-due)
      (should (= 1 (length submitted)))
      (should (= 1 (length (niwa-workspace-schedule-runs workspace (plist-get schedule :id)))))))

  :doc "a firing whose schedule write fails backs off, then moves on and settles the unlaunched run"
  (dolist (timing '("every 20m" "30m"))
    (niwa-workspace-schedule-test--with-workspace
      (let* (notices warnings
             (schedule (niwa-workspace-schedule-test--create workspace :when timing))
             (id (plist-get schedule :id))
             (directory (niwa-workspace-schedule--path workspace id))
             (file (file-name-concat directory "schedule.eld"))
             (niwa-notify-function (lambda (kind details)
                                        (push (cons kind (plist-get details :text)) notices))))
        (ert-info (timing)
          (setq now (plist-get schedule :due))
          ;; The run record lands in runs/, but the schedule cannot be rewritten.
          (set-file-modes file #o444)
          (set-file-modes directory #o555)
          (unwind-protect
              (niwa-test--with-captured-diagnostics warnings
                (niwa-schedule-run-due))
            (set-file-modes directory #o755)
            (set-file-modes file #o644))
          (should (string-search "did not fire" warnings))
          (should (= 1 (length (niwa-workspace-schedule-runs workspace id))))
          (should (= now (plist-get (niwa-workspace-schedule-get workspace id) :due)))
          ;; The timer is not re-armed at the past due time.
          (should (equal (list (+ now niwa-schedule-retry-delay))
                         (mapcar #'cdr niwa-schedule--workspaces)))
          (should (= now (plist-get (car (niwa-schedule-pending-snapshot workspace)) :due)))
          (setq now (+ now niwa-schedule-retry-delay))
          (niwa-schedule-run-due)
          (should-not submitted)
          (let ((runs (niwa-workspace-schedule-runs workspace id))
                (entry (niwa-workspace-schedule-get workspace id)))
            (should (= 1 (length runs)))
            (should (equal '(failed "Run interrupted before launch")
                           (list (plist-get (car runs) :outcome) (plist-get (car runs) :error))))
            (should (= 1 (plist-get entry :failures)))
            (if (equal timing "30m")
                (progn (should (eq 'finished (plist-get entry :status)))
                       (should-not niwa-schedule--timer))
              (should (= (+ now 1200) (plist-get entry :due)))))
          (should (equal '(failure) (mapcar #'car notices)))
          (should (string-search "interrupted before launch" (cdar notices)))))))

  :doc "a run that cannot start keeps its run key as a setup error"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "30m"))
           (id (plist-get schedule :id)))
      (setq now (plist-get schedule :due))
      (cl-letf (((symbol-function 'niwa-session-artifacts-save)
                 (lambda (&rest _) (error "Disk full"))))
        (niwa-schedule-run-due))
      (should-not submitted)
      (let ((run (car (niwa-workspace-schedule-runs workspace id))))
        (should (eq 'setup-error (plist-get run :status)))
        (should (equal "Disk full" (plist-get run :error)))
        (should (= (plist-get schedule :due) (plist-get run :scheduled-at))))
      ;; A one-shot schedule is finished either way.
      (should (eq 'finished (plist-get (niwa-workspace-schedule-get workspace id) :status))))))

(niwa-deftest niwa-workspace-schedule-create ()
  ,test
  (test)
  :doc "a creation or a reactivating change past capacity fails, even when another writer takes the last slot meanwhile"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((niwa-workspace-schedule-max 2)
           (commit (symbol-function 'niwa-workspace-schedule--commit))
           (finish (lambda (entry) (plist-put (plist-put entry :status 'finished) :due nil)))
           (reactivate (lambda (entry) (plist-put (plist-put entry :status 'active)
                                                  :due (+ now 600))))
           (active (plist-get (niwa-workspace-schedule-test--create workspace) :id))
           (finished (plist-get (niwa-workspace-schedule-test--create workspace) :id))
           raced)
      (niwa-workspace-schedule-update workspace finished finish)
      ;; Another Emacs reactivates the finished schedule after this one counted.
      (cl-letf (((symbol-function 'niwa-workspace-schedule--commit)
                 (lambda (&rest args)
                   (unless raced
                     (setq raced t)
                     (niwa-workspace-schedule-update workspace finished reactivate))
                   (apply commit args))))
        (should-error (niwa-workspace-schedule-test--create workspace) :type 'user-error))
      (should raced)
      (should (= 2 (length (niwa-workspace-schedule-list workspace))))
      (niwa-workspace-schedule-update workspace finished finish)
      (should (niwa-workspace-schedule-test--create workspace))
      (should-error (niwa-workspace-schedule-update workspace finished reactivate)
                    :type 'user-error)
      (should (eq 'finished (plist-get (niwa-workspace-schedule-get workspace finished) :status)))
      (should (= 2 (cl-count-if (lambda (entry) (eq 'active (plist-get entry :status)))
                                (niwa-workspace-schedule-list workspace))))
      (should (eq 'active (plist-get (niwa-workspace-schedule-get workspace active) :status)))))

  :doc "a schedule published after its absence was read is counted, not proven by a later listing"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((niwa-workspace-schedule-max 1)
           (list-directory (symbol-function 'niwa-session-control-fs-list-directory))
           (other (plist-put (niwa-workspace-schedule-propose
                              (list :name "Other" :when "1h" :prompt "Other."
                                    :policy niwa-workspace-schedule-test--policy))
                             :id "s-bbbbbb"))
           (other-directory (niwa-workspace-schedule--path workspace "s-bbbbbb"))
           published)
      ;; Another Emacs has made its schedule's directory but not its record...
      (make-directory (file-name-concat other-directory "runs") t)
      (cl-letf (((symbol-function 'niwa-session-control-fs-list-directory)
                 (lambda (directory regexp)
                   ;; ...and publishes the record while this one inspects it.
                   (when (and (not published)
                              (equal (file-name-as-directory directory)
                                     (file-name-as-directory other-directory)))
                     (setq published t)
                     (should-not (niwa-workspace-schedule--commit
                                  workspace
                                  (list (list :op 'create
                                              :path (file-name-concat other-directory "schedule.eld")
                                              :content (niwa-workspace-schedule--bytes other))))))
                   (funcall list-directory directory regexp))))
        (should-error (niwa-workspace-schedule-test--create workspace) :type 'user-error))
      (should published)
      (should (equal '("s-bbbbbb")
                     (mapcar (lambda (entry) (plist-get entry :id))
                             (niwa-workspace-schedule-list workspace)))))))

(niwa-deftest niwa-workspace-schedule-id-p ()
  ,test
  (test)
  :doc "only lowercase s-xxxxxx ids are canonical, whatever the case folding"
  (let ((case-fold-search t))
    (should (niwa-workspace-schedule-id-p "s-0a1b2c"))
    (dolist (id '("s-ABCDEF" "S-abcdef" "s-abcde" "s-abcdef/.." "../s-abcdef" nil))
      (ert-info ((format "%S" id))
        (should-not (niwa-workspace-schedule-id-p id))
        (should-error (niwa-workspace-schedule--id id) :type 'user-error)))
    (let ((entry (list :id "s-ABCDEF" :name "x" :prompt "y" :created-at 0
                       :timing '(:kind once :at 60) :status 'active :due 60
                       :preset 'niwa-standard :overlap 'skip
                       :policy niwa-workspace-schedule-test--policy)))
      (should-not (niwa-workspace-schedule-entry-p entry))
      (should (niwa-workspace-schedule-entry-p (plist-put (copy-sequence entry)
                                                             :id "s-abcdef"))))))

(niwa-deftest niwa-workspace-schedule--turn-settled ()
  ,test
  (test)
  :doc "a run's first settled root request reports the run once, then notify is the session's own"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "30m"))
           settled)
      (setq now (plist-get schedule :due))
      (niwa-schedule-run-due)
      (let* ((buffer (nth 3 (car submitted)))
             (session (buffer-local-value 'niwa--session buffer))
             (fsm (gptel-make-fsm :info (list :buffer buffer)))
             (niwa-workspace-schedule-run-settled-functions
              (list (lambda (run outcome) (push (list run outcome) settled)))))
        (should (equal (niwa-workspace-schedule--path
                        workspace (plist-get schedule :id) "notify-receipts.json")
                       (niwa-tool-notify--receipt-file session)))
        (niwa--turn-record-settlement fsm 'error)
        (niwa--turn-record-settlement fsm 'success)
        (let ((record (car (niwa-workspace-schedule-runs workspace (plist-get schedule :id)))))
          (should (equal now (plist-get record :settled-at)))
          (should (eq 'failed (plist-get record :outcome))))
        (should (equal `(((:workspace ,(directory-file-name
                                        (expand-file-name (niwa-workspace-root workspace)))
                                      :schedule-id ,(plist-get schedule :id)
                                      :scheduled-at ,(plist-get schedule :due)
                                      :session-id ,(niwa-session-session-id session))
                          error))
                       settled))
        (should (equal (file-name-concat (niwa-session-save-path session)
                                         "notify-receipts.json")
                       (niwa-tool-notify--receipt-file session))))))

  :doc "a run whose schedule was deleted meanwhile settles without a warning"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "30m"))
           settled warnings)
      (setq now (plist-get schedule :due))
      (niwa-schedule-run-due)
      (niwa-workspace-schedule-delete workspace (plist-get schedule :id))
      (let ((niwa-workspace-schedule-run-settled-functions
             (list (lambda (_run outcome) (push outcome settled)))))
        (niwa-test--with-captured-diagnostics warnings
          (niwa--turn-record-settlement
           (gptel-make-fsm :info (list :buffer (nth 3 (car submitted)))) 'success)))
      (should (equal '(success) settled))
      (should (equal "" warnings)))))

(niwa-deftest niwa-workspace-schedule-run-notified ()
  ,test
  (test)
  :doc "only an emitted notify during the scheduled turn marks the run"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((job (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get job :id)) notices
           (niwa-notify-function (lambda (kind _details) (push kind notices))))
      (cl-flet ((call (fsm)
                  (let ((niwa--current-request
                         (niwa-request--create :session niwa--session :fsm fsm :origin "/root"))
                        answer)
                    (niwa-pipeline-run-tool-outcome
                     (niwa-tool-for-call "notify") (lambda (value) (setq answer value))
                     '(:text "CI red") (list :engine fsm :projection 'provider))
                    (niwa-test--await 3 "notify did not answer" answer)
                    (plist-get answer :result))))
        (dolist (expected '("Notified: CI red" "Duplicate notice suppressed."))
          (setq now (plist-get (niwa-workspace-schedule-get workspace id) :due))
          (niwa-schedule-run-due)
          (with-current-buffer (nth 3 (car submitted))
            (let ((fsm (gptel-make-fsm :info (list :buffer (current-buffer)))))
              (should (equal expected (call fsm)))
              (niwa--turn-record-settlement fsm 'success))
            ;; A later user turn has its own receipt and sends, but cannot mark the run.
            (should (equal "Notified: CI red" (call (gptel-make-fsm :info (list :buffer (current-buffer))))))))
        (should (equal '(notify notify notify) notices))
        (should (equal '(t nil) (mapcar (lambda (run) (plist-get run :notified))
                                        (niwa-workspace-schedule-runs workspace id))))))))

(niwa-deftest niwa-workspace-schedule-restore ()
  ,test
  (test)
  :doc "a missing index is empty, but a file in its place is an error"
  (let ((niwa-user-dir (make-temp-file "niwa-user-" t)))
    (unwind-protect
        (let ((index (niwa-schedule-workspace-index-directory)))
          (should-not (file-exists-p index))
          (should-not (niwa-workspace-schedule-restore))
          (should-not (file-exists-p index))
          (write-region "not an index directory" nil index nil 'silent)
          (should-error (niwa-workspace-schedule-restore) :type 'file-error))
      (delete-directory niwa-user-dir t)))

  :doc "an active schedule fires after a restart and stale index entries are dropped"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "30m"))
           (index (niwa-schedule-workspace-index-directory))
           (gone (file-name-concat index "gone.eld")))
      (with-temp-file gone (prin1 (file-name-concat root "missing") (current-buffer)))
      (restart)
      (should-not niwa-schedule--timer)
      (niwa-schedule-restore)
      (should niwa-schedule--timer)
      (should-not (file-exists-p gone))
      (should (= 1 (length (directory-files index nil "\\.eld\\'"))))
      (setq now (plist-get schedule :due))
      (niwa-schedule-run-due)
      (should (= 1 (length submitted)))
      ;; Once its first request settles, a finished job leaves the index.
      (niwa-workspace-schedule-runs-test--settle submitted 'success)
      (should-not niwa-schedule--workspaces)
      (should (directory-files index nil "\\.eld\\'"))
      (niwa-schedule-restore)
      (should-not (directory-files index nil "\\.eld\\'"))))

  :doc "a schedule created while restore prunes the workspace keeps its index entry"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "30m"))
           (index (niwa-schedule-workspace-index-directory))
           (delete (symbol-function 'delete-file))
           created)
      ;; The workspace reads as inactive at restore...
      (niwa-workspace-schedule-delete workspace (plist-get schedule :id))
      (restart)
      ;; ...and another Emacs commits a schedule just before the entry goes.
      (cl-letf (((symbol-function 'delete-file)
                 (lambda (file &rest args)
                   (when (and (not created) (string-prefix-p index file))
                     (setq created (niwa-workspace-schedule-test--create
                                    workspace :when "1h")))
                   (apply delete file args))))
        (niwa-schedule-restore))
      (should created)
      (should (directory-files index nil "\\.eld\\'"))
      (should (equal (list (plist-get created :due))
                     (mapcar #'cdr niwa-schedule--workspaces)))))

  :doc "an index entry that cannot be read now is kept and restored once readable"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "30m"))
           (file (car (directory-files (niwa-schedule-workspace-index-directory) t "\\.eld\\'")))
           warnings)
      (restart)
      (set-file-modes file #o000)
      (unwind-protect
          (niwa-test--with-captured-diagnostics warnings
            (niwa-schedule-restore))
        (set-file-modes file #o644))
      (should (string-search "not restored" warnings))
      (should (file-exists-p file))
      (should-not niwa-schedule--workspaces)
      (niwa-schedule-restore)
      (should (equal (list (plist-get schedule :due))
                     (mapcar #'cdr niwa-schedule--workspaces)))))

  :doc "a workspace behind an unsearchable parent keeps its index entry"
  (niwa-workspace-schedule-test--with-workspace
    ;; The index must stay readable while the workspace's parent is not.
    (let ((niwa-user-dir (file-name-as-directory (make-temp-file "niwa-user-" t))))
      (unwind-protect
          (progn
            (niwa-workspace-schedule-test--create workspace :when "30m")
            (let* ((index (niwa-schedule-workspace-index-directory))
                   (parent (directory-file-name (file-name-directory
                                                 (directory-file-name
                                                  (niwa-workspace-root workspace)))))
                   (modes (file-modes parent))
                   warnings)
              (restart)
              (set-file-modes parent #o000)
              (unwind-protect
                  (niwa-test--with-captured-diagnostics warnings
                    (niwa-schedule-restore))
                (set-file-modes parent modes))
              (should (string-search "not restored" warnings))
              (should (directory-files index nil "\\.eld\\'"))
              (should (niwa-schedule-pending-snapshot workspace))
              (delete-directory (niwa-workspace-root workspace) t)
              (niwa-schedule-restore)
              (should-not (niwa-schedule-pending-snapshot workspace))))
        (delete-directory niwa-user-dir t)))))

(defun niwa-workspace-schedule-runs-test--settle (submitted outcome &optional reason)
  "Settle the newest turn in SUBMITTED with OUTCOME and provider REASON."
  (let ((fsm (gptel-make-fsm :info (list :buffer (nth 3 (car submitted))
                                        :error (and reason (list :message reason))))))
    (niwa--turn-record-settlement fsm outcome)))

(niwa-deftest niwa-workspace-schedule-runs-success ()
  ,test
  (test)
  :doc "a successful first settlement survives restart without a notice"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace))
           (id (plist-get schedule :id)) notices
           (niwa-notify-function (lambda (&rest notice) (push notice notices))))
      (setq now (plist-get schedule :due))
      (niwa-schedule-run-due)
      (niwa-workspace-schedule-runs-test--settle submitted 'success)
      (restart)
      (should-not notices)
      (let ((run (car (niwa-workspace-schedule-runs workspace id))))
        (should (eq 'done (plist-get run :outcome)))
        (should (plist-member run :notified))
        (should-not (plist-get run :notified)))
      (should (eq 'done (plist-get (niwa-workspace-schedule-get workspace id) :last-outcome))))))

(niwa-deftest niwa-workspace-schedule-runs-streak ()
  ,test
  (test)
  :doc "success resets failures, interruption preserves them, and failure three pauses and notifies once"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get schedule :id)) notices
           (niwa-notify-function (lambda (kind payload) (push (cons kind payload) notices))))
      (dolist (step '((error 1) (success 0) (error 1) (abort 1) (error 2) (error 3)))
        (setq now (plist-get (niwa-workspace-schedule-get workspace id) :due))
        (niwa-schedule-run-due)
        (niwa-workspace-schedule-runs-test--settle submitted (car step) "Login expired")
        (should (= (cadr step) (plist-get (niwa-workspace-schedule-get workspace id) :failures))))
      (let ((entry (niwa-workspace-schedule-get workspace id))
            (runs (niwa-workspace-schedule-runs workspace id)))
        (should (eq 'paused (plist-get entry :status)))
        (should (string-match-p "Login expired" (plist-get entry :pause-reason)))
        (should (equal "Login expired" (plist-get (car (last runs)) :error)))
        (should (equal '(failed done failed skipped failed failed)
                       (mapcar (lambda (r) (plist-get r :outcome)) runs)))
        (should (equal '(t nil t nil t t) (mapcar (lambda (r) (plist-get r :notified)) runs))))
      (should-not niwa-schedule--timer)
      (should (equal '(failure failure failure failure) (mapcar #'car notices)))
      (should (eq (buffer-local-value 'niwa--session (nth 3 (car submitted)))
                  (plist-get (cdar notices) :session)))
      (should (string-match-p "paused" (plist-get (cdar notices) :text)))
      (should (string-match-p "Login expired" (plist-get (cdar notices) :text))))))

(niwa-deftest niwa-watchdog/toggle-and-idle (:quiet t)
  (niwa-workspace-schedule-test--with-workspace
    (let ((default-directory (niwa-workspace-root workspace))
          (niwa-unattended-default-preset ',setting)
          (niwa-launch-menu '((niwa-standard "ws-test:ws-other") (niwa-minimal "ws-test:ws-model")))
          (niwa-watchdog-scope 'unattended) (niwa-watchdog-interval "every 15m"))
      (should-not (niwa-workspace-schedule-list workspace))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt choices &rest _)
                   (should (equal (list "fast" ,provider) choices))
                   ,provider)))
        (niwa-watchdog))
      (let* ((job (car (niwa-workspace-schedule-list workspace)))
             (id (plist-get job :id)))
        (should (eq 'bound (plist-get job :mode)))
        (should (eq ',preset (plist-get job :preset)))
        (should (equal ,provider (plist-get (plist-get job :policy) :model-provider)))
        (should (eq 'unattended (plist-get job :watchdog-scope)))
        (should (plist-get job :keep-running-on-failure))
        (should-error (niwa-workspace-schedule-create workspace job) :type 'user-error)
        (setq now (plist-get job :due))
        (niwa-schedule-run-due)
        (should-not submitted)
        (should-not (plist-get (niwa-workspace-schedule-get workspace id) :session-id))
        (should (eq 'skipped (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome)))
        (niwa-watchdog)
        (should-not (niwa-workspace-schedule-list workspace)))))
  (setting preset provider)
  niwa-minimal niwa-minimal "ws-test:ws-model"
  nil niwa-standard "ws-test:ws-other")

(niwa-deftest niwa-watchdog/custom-preset (:quiet t)
  (niwa-workspace-schedule-test--with-workspace
    (let ((default-directory (niwa-workspace-root workspace))
          (niwa-unattended-default-preset 'watchdog-custom)
          (niwa-launch-menu '((watchdog-custom "ws-test:ws-model")))
          (niwa-preset-extra-tool-specs nil)
          asked)
      (niwa-define-preset watchdog-custom
        :post (lambda () (ert-fail "Preflight ran a preset hook"))
        :tools '((:tool "read") (:tool "apply-patch") (:discoverable agents) (:discoverable (:tool "notify"))))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (setq asked t) "ws-test:ws-model")))
        (let ((err (should-error (niwa-watchdog) :type 'user-error)))
          (should (string-search "interrupt-turn" (error-message-string err))))
        (should-not asked)
        (should-not (niwa-workspace-schedule-list workspace))
        ;; Only the session currently opening the menu has Eval.
        (with-temp-buffer
          (setq-local niwa-preset-extra-tool-specs '((watchdog-custom (:tool "eval"))))
          (should-error (niwa-watchdog) :type 'user-error))
        (should-not asked)
        (should-not (niwa-workspace-schedule-list workspace))
        (let ((niwa-preset-extra-tool-specs '((watchdog-custom (:inspect tools)))))
          (niwa-watchdog))
        (should asked)
        (should (eq 'watchdog-custom (plist-get (car (niwa-workspace-schedule-list workspace)) :preset)))
        ;; Disabling does not require the old preset's tools.
        (niwa-watchdog)
        (should-not (niwa-workspace-schedule-list workspace))
        (niwa-define-preset watchdog-inherited :parents 'watchdog-custom)
        (let ((niwa-unattended-default-preset 'watchdog-inherited)
              (niwa-preset-extra-tool-specs '((watchdog-inherited (:tool "eval")))))
          (should (eq 'watchdog-inherited (niwa-watchdog--preset workspace))))
        (niwa-define-preset watchdog-native :tools '(agents read apply-patch notify))
        (let ((niwa-unattended-default-preset 'watchdog-native))
          (should (eq 'watchdog-native (niwa-watchdog--preset workspace))))))))

(niwa-deftest niwa-watchdog/one-notice-per-outage (:quiet t)
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get schedule :id)) notices
           (niwa-notify-function (lambda (kind _payload) (push kind notices))))
      (niwa-workspace-schedule-update workspace id
                                      (lambda (entry) (plist-put entry :keep-running-on-failure t)))
      (dolist (outcome '(error error error success error error))
        (setq now (plist-get (niwa-workspace-schedule-get workspace id) :due))
        (niwa-schedule-run-due)
        (niwa-workspace-schedule-runs-test--settle submitted outcome "Provider outage")
        (should (eq 'active (plist-get (niwa-workspace-schedule-get workspace id) :status))))
      (should (equal '(t nil nil nil t nil)
                     (mapcar (lambda (run) (plist-get run :notified))
                             (niwa-workspace-schedule-runs workspace id))))
      (should (equal '(failure failure) notices)))))

(niwa-deftest niwa-workspace-schedule-runs-pre-admission-failure
    (:quiet t :vars* ((niwa-compaction 'legacy)))
  ,test
  (test)
  :doc "a deferred compaction failure before WAIT fails only its own launched run"
  (let ((submit (symbol-function 'niwa--submit-generated-turn))
        (gptel--known-backends (copy-sequence gptel--known-backends)))
    (require 'niwa-compact)
    (require 'niwa-compact-evidence)
    (require 'niwa-compact-run)
    (gptel-make-openai "ws-test" :host "127.0.0.1:1" :key "test" :models '(ws-model))
    (dolist (replaced '(t nil))
      (niwa-workspace-schedule-test--with-workspace
        (let* ((job (niwa-workspace-schedule-test--create workspace))
               (id (plist-get job :id)) callback machine notices
               (niwa-notify-function (lambda (kind _details) (push kind notices))))
          (setq now (plist-get job :due))
          (cl-letf (((symbol-function 'niwa--submit-generated-turn)
                     (lambda (&rest args)
                       (let ((gptel-prompt-transform-functions '(niwa--compact-transform-auto)))
                         (setq machine (apply submit args)))))
                    ((symbol-function 'niwa--compact-should-compact-p) (lambda (_) '(:target-pressure t)))
                    ((symbol-function 'niwa-compact-evidence-find-boundary) #'point-min)
                    ((symbol-function 'niwa-compact-run-start)
                     (lambda (&rest args) (setq callback (plist-get args :callback)))))
            (niwa-schedule-run-due))
          (should (functionp callback))
          (with-current-buffer (plist-get (gptel-fsm-info machine) :buffer)
            (should niwa-workspace-schedule--run-active)
            (should-not niwa--current-request)
            (when replaced
              (setq niwa-workspace-schedule-run
                    (plist-put (copy-sequence niwa-workspace-schedule-run) :scheduled-at (1+ now))))
            (funcall callback "Summary unavailable")
            (should (eq 'ERRS (gptel-fsm-state machine)))
            (should (eq 'error (plist-get (gptel-fsm-info machine) :niwa-terminal-status)))
            (should-not (plist-get (gptel-fsm-info machine) :niwa-request-id))
            (let ((run (car (niwa-workspace-schedule-runs workspace id))))
              (should (equal (if replaced '(nil t nil) '(failed nil (failure)))
                             (list (plist-get run :outcome)
                                   niwa-workspace-schedule--run-active notices))))))))))

(niwa-deftest niwa-workspace-schedule-runs-pre-admission-abort
    (:quiet t :vars* ((niwa-compaction 'legacy)))
  ,test
  (test)
  :doc "aborting a scheduled turn while its compaction summary is in flight skips without a failure"
  (let ((submit (symbol-function 'niwa--submit-generated-turn))
        (gptel--known-backends (copy-sequence gptel--known-backends)))
    (require 'niwa-compact)
    (require 'niwa-compact-estimation)
    (require 'niwa-compact-evidence)
    (gptel-make-openai "ws-test" :host "127.0.0.1:1" :key "test" :models '(ws-model))
    (niwa-workspace-schedule-test--with-workspace
      (let* ((job (niwa-workspace-schedule-test--create workspace)) (id (plist-get job :id))
             (niwa-compact-estimation-token-threshold 0.00001) (niwa-compact-evidence-tail-turns 0)
             (gptel-use-curl t) gptel--request-alist machine summary cancelled notices
             (niwa-notify-function (lambda (kind _details) (push kind notices))))
        (setq now (plist-get job :due))
        (cl-letf (((symbol-function 'niwa--submit-generated-turn)
                   (lambda (&rest args)
                     (goto-char (point-max))
                     (insert "Prior question\n" (propertize "Prior answer\n" 'gptel 'response))
                     (let ((gptel-prompt-transform-functions '(niwa--compact-transform-auto)))
                       (setq machine (apply submit args)))))
                  ((symbol-function 'gptel-curl-get-response)
                   (lambda (fsm)
                     (setq summary (plist-get (gptel-fsm-info fsm) :context))
                     (push (cons 'held (cons fsm (lambda () (setq cancelled t)))) gptel--request-alist))))
          (niwa-schedule-run-due)
          (should (plist-get summary :niwa-context-summary))
          (with-current-buffer (plist-get (gptel-fsm-info machine) :buffer)
            (should niwa-compact-run-in-flight)
            (should-not niwa--current-request)
            (niwa-abort)
            (should cancelled)
            (should (eq 'ABRT (gptel-fsm-state machine)))
            (should (eq 'aborted (plist-get (gptel-fsm-info machine) :niwa-terminal-status)))
            (let ((run (car (niwa-workspace-schedule-runs workspace id))))
              (should (equal '(skipped nil 0 nil)
                             (list (plist-get run :outcome) niwa-workspace-schedule--run-active
                                   (or (plist-get (niwa-workspace-schedule-get workspace id) :failures) 0)
                                   notices))))))))))

(niwa-deftest niwa-workspace-schedule-runs-setup-failure ()
  ,test
  (test)
  :doc "a setup failure notifies the workspace once without pausing a finished one-shot"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "30m"))
           (id (plist-get schedule :id)) notices
           (niwa-notify-function (lambda (kind payload) (push (cons kind payload) notices))))
      (niwa-workspace-schedule-update workspace id (lambda (job) (plist-put job :failures 2)))
      (setq now (plist-get schedule :due))
      (cl-letf (((symbol-function 'niwa-session-artifacts-save)
                 (lambda (&rest _) (error "Disk full"))))
        (niwa-schedule-run-due))
      (let ((run (car (niwa-workspace-schedule-runs workspace id))))
        (should (eq 'failed (plist-get run :outcome)))
        (should (plist-get run :notified))
        (run-hook-with-args 'niwa-workspace-schedule-fired-functions workspace run))
      (should (equal '(failure) (mapcar #'car notices)))
      (should (file-equal-p (niwa-workspace-root workspace)
                            (niwa-workspace-root (plist-get (cdar notices) :workspace))))
      (should (string-match-p "Disk full" (plist-get (cdar notices) :text)))
      (should (eq 'finished (plist-get (niwa-workspace-schedule-get workspace id) :status))))))

(niwa-deftest niwa-workspace-schedule-runs-late ()
  ,test
  (test)
  :doc "a failure after an overlap skip counts, but history still shows the newer skip"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get schedule :id)))
      (setq now (plist-get schedule :due))
      (niwa-schedule-run-due)
      (with-current-buffer (nth 3 (car submitted))
        (setq-local niwa--turn-settlements-pending t))
      (cl-incf now 1200)
      (niwa-schedule-run-due)
      (should (= 1 (length submitted)))
      (niwa-workspace-schedule-runs-test--settle submitted 'error)
      (let ((job (niwa-workspace-schedule-get workspace id)))
        (should (eq 'skipped (plist-get job :last-outcome)))
        (should (= 1 (plist-get job :failures))))
      (should (equal '(failed skipped)
                     (mapcar (lambda (r) (plist-get r :outcome))
                             (niwa-workspace-schedule-runs workspace id)))))))

(niwa-deftest niwa-workspace-schedule-runs-interrupted ()
  ,test
  (test)
  :doc "restore retains a live one-shot, then records its abandoned first turn once"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((job (niwa-workspace-schedule-test--create workspace :when "30m"))
           (id (plist-get job :id)) notices
           (niwa-notify-function (lambda (&rest notice) (push notice notices))))
      (setq now (plist-get job :due))
      (niwa-schedule-run-due)
      (niwa-schedule-restore)
      (should-not notices)
      (restart)
      (niwa-schedule-restore)
      (niwa-schedule-restore)
      (let ((run (car (niwa-workspace-schedule-runs workspace id))))
        (should (eq 'failed (plist-get run :outcome)))
        (should (string-match-p "interrupted" (plist-get run :error)))
        (should (integerp (plist-get run :settled-at))))
      (should (equal '(failure) (mapcar #'car notices)))
      (should (eq 'finished (plist-get (niwa-workspace-schedule-get workspace id) :status))))))

(niwa-deftest niwa-workspace-schedule-runs-abandoned-claim ()
  ,test
  (test)
  :doc "an interrupted launch fails only after the claiming process provably exits"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((job (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get job :id))
           (process (start-process "schedule-holder" nil "sleep" "60")))
      (unwind-protect
          (let* ((holder (niwa-session-durability--process-holder (process-id process)))
                 (niwa-session-durability--holder-cache (cons (emacs-pid) holder)))
            (skip-unless holder)
            (setq now (plist-get job :due))
            (catch 'interrupted
              (cl-letf (((symbol-function 'niwa-workspace-schedule--launch)
                         (lambda (&rest _) (throw 'interrupted nil))))
                (niwa-schedule-run-due)))
            (niwa-schedule-restore)
            (should-not (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome))
            (delete-process process)
            (cl-incf now 1200)
            (niwa-schedule-run-due)
            (should (= 1 (length submitted)))
            (should (eq 'failed (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome))))
        (when (process-live-p process) (delete-process process))))))

(niwa-deftest niwa-workspace-schedule-runs-superseded-claim ()
  ,test
  (test)
  :doc "a later firing retires an unidentified claim; its resumed launcher cannot submit or fail it"
  (dolist (race '(before-setup during-setup setup-error))
    (niwa-workspace-schedule-test--with-workspace
      (let* ((job (niwa-workspace-schedule-test--create workspace :when "every 20m"))
             (id (plist-get job :id))
             (niwa-session-durability--holder-cache (cons (emacs-pid) nil))
             (args (catch 'interrupted
                     (cl-letf (((symbol-function 'niwa-workspace-schedule--launch)
                                (lambda (&rest args) (throw 'interrupted args))))
                       (setq now (plist-get job :due))
                       (niwa-schedule-run-due)))))
        (restart)
        (niwa-schedule-restore)
        (cl-incf now 1200)
        (if (eq race 'before-setup)
            (progn
              (niwa-schedule-run-due)
              (apply #'niwa-workspace-schedule--launch args)
              (should (= 1 (length (directory-files (niwa-session-artifacts-sessions-dir workspace)
                                                    nil directory-files-no-dot-files-regexp)))))
          (let ((preset (symbol-function 'niwa-preset-apply)) fired)
            (cl-letf (((symbol-function 'niwa-preset-apply)
                       (lambda (&rest params)
                         (unless fired
                           (setq fired t)
                           (niwa-schedule-run-due)
                           (when (eq race 'setup-error) (error "Setup failed")))
                         (apply preset params))))
              (apply #'niwa-workspace-schedule--launch args))))
        (should (= 1 (length submitted)))
        (let ((old (car (niwa-workspace-schedule-runs workspace id))))
          (should-not (plist-get old :session-id))
          (should (eq 'skipped (plist-get old :outcome)))
          (should-not (eq 'setup-error (plist-get old :status))))))))

(niwa-deftest niwa-workspace-schedule-runs-expired-lease ()
  ,test
  (test)
  :doc "a foreign lease blocks while live, but expiry admits a new run without inventing failure"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((job (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get job :id))
           (clock (- (floor (float-time)) 2400)))
      (setq now (plist-get job :due))
      (niwa-schedule-run-due)
      (let ((dir (niwa-session-save-path
                  (buffer-local-value 'niwa--session (nth 3 (car submitted))))))
        (restart)
        (cl-letf (((symbol-function 'niwa-session-durability-target-time) (lambda (&rest _) clock)))
          (let ((niwa-session-durability--client-id (make-string 64 ?e))
                (niwa-session-durability--holder-cache (cons (emacs-pid) nil)))
            (should (niwa-session-durability-lease-acquire dir "Other client")))
          (niwa-schedule-restore)
          (cl-incf now 1200)
          (niwa-schedule-run-due)
          (should (= 1 (length submitted)))
          (cl-incf clock 2400)
          (cl-incf now 1200)
          (should (eq 'expired (plist-get (niwa-session-durability-cleanup-assessment dir) :state)))
          (niwa-schedule-run-due)
          (should (= 2 (length submitted)))
          (should-not (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome)))))))

(niwa-deftest niwa-workspace-schedule-runs-reboot ()
  ,test
  (test)
  :doc "only a valid holder from this machine's former boot proves an interrupted claim"
  (dolist (identity '(previous-boot other-machine malformed))
    (niwa-workspace-schedule-test--with-workspace
      (let* ((job (niwa-workspace-schedule-test--create workspace :when "every 20m"))
             (id (plist-get job :id))
             (machine (make-string 32 ?a))
             (boot "fafafafa-abcd-1111-aaaa-123456789abc")
             (suffix (concat "/" machine "/pid:[1]"))
             (niwa-session-durability--host-cache
              (cons (emacs-pid) (concat "eeeeeeee-abcd-2222-bbbb-123456789def" suffix)))
             (holder (list :host (concat boot (if (eq identity 'other-machine)
                                                   (concat "/" (make-string 32 ?b) "/pid:[1]") suffix))
                           :uid (user-uid) :pid 1 :process (if (eq identity 'malformed) "?" (concat boot ":123"))))
             (niwa-session-durability--holder-cache (cons (emacs-pid) holder)))
        (setq now (plist-get job :due))
        (catch 'interrupted
          (cl-letf (((symbol-function 'niwa-workspace-schedule--launch)
                     (lambda (&rest _) (throw 'interrupted nil))))
            (niwa-schedule-run-due)))
        (restart)
        (niwa-schedule-restore)
        (cl-incf now 1200)
        (niwa-schedule-run-due)
        (should (= 1 (length submitted)))
        (should (eq (if (eq identity 'previous-boot) 'failed 'skipped)
                    (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome)))))))

(niwa-deftest niwa-workspace-schedule-runs-expired ()
  ,test
  (test)
  :doc "a missed expiry stays quiet and terminal in history"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((job (niwa-workspace-schedule-test--create workspace :when "30m" :expires "45m"))
           (id (plist-get job :id)))
      (cl-incf now 3600)
      (niwa-schedule-run-due)
      (let ((run (car (niwa-workspace-schedule-runs workspace id))))
        (should (eq 'expired (plist-get run :outcome)))
        (should-not (plist-get run :notified)))
      (should (eq 'expired (plist-get (niwa-workspace-schedule-get workspace id) :last-outcome))))))

(niwa-deftest niwa-workspace-schedule-runs-deleted ()
  ,test
  (test)
  :doc "a queued callback cannot resurrect a deleted schedule or notify for it"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((job (niwa-workspace-schedule-test--create workspace))
           (id (plist-get job :id)) notices
           (niwa-notify-function (lambda (&rest notice) (push notice notices))))
      (setq now (plist-get job :due))
      (niwa-schedule-run-due)
      (niwa-workspace-schedule-delete workspace id)
      (with-current-buffer (nth 3 (car submitted))
        (run-hook-with-args 'niwa-workspace-schedule-run-settled-functions
                            niwa-workspace-schedule-run 'error))
      (should-not notices)
      (should-not (niwa-workspace-schedule-get workspace id))
      (should-not (niwa-workspace-schedule-runs workspace id)))))

(provide 'test-niwa-workspace-schedule)
;;; test-niwa-workspace-schedule.el ends here
