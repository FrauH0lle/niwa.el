;;; test-niwa-workspace-schedule-bound.el --- Standing jobs in retained sessions -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the scheduling timer, mailbox, and actual engine payloads.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-claude-code)
(require 'niwa-agent-control)
(require 'niwa-chat)
(require 'niwa-schedule)
(require 'niwa-session-control-fs)
(require 'niwa-session-persistence)
(require 'niwa-workspace-schedule)
(require 'niwa-workspace-schedule-runs)
(require 'niwa-session-catalog)

(defconst niwa-bound-schedule-test--directory (file-name-directory load-file-name))

(defun niwa-bound-schedule-test--frames (file method)
  "Read the JSON-RPC requests for METHOD that the peer logged to FILE."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (cl-loop for line in (split-string (buffer-string) "\n" t)
               for frame = (json-parse-string line :object-type 'alist)
               when (equal method (alist-get 'method frame))
               collect (alist-get 'params frame)))))

(defun niwa-bound-schedule-test--run (engine)
  "Exercise a continuing job through ENGINE, including cold resumption."
  (niwa-coordination-test--with-workspace
    (let* ((acp-p (eq engine 'acp))
           (trace (file-name-concat root "trace.jsonl"))
           (process-environment (copy-sequence process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (now 1795176000)
           (niwa-schedule-clock (lambda () now))
           (niwa-schedule--workspaces nil)
           (niwa-workspace-schedule--restore-retries nil)
           (niwa-session-max-age-days 0)
           (niwa-session-auto-max-age-days 0)
           (niwa-session-keep-recent-count 0)
           (backend (if acp-p "Claude Code:sonnet" "co-test:co-main"))
           (settle (symbol-function 'niwa-schedule-settle-wake)) outcomes)
      (setenv "NIWA_ACP_TEST_TRACE" trace)
      (setenv "NIWA_ACP_TEST_HISTORY" root)
      (when acp-p
        (with-temp-file (file-name-concat root "fixture-session.json") (insert "[]")))
      (cl-letf (((symbol-function 'niwa-schedule-settle-wake)
                 (lambda (session buffer context outcome reason)
                   (push outcome outcomes)
                   (funcall settle session buffer context outcome reason)))
                ((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch #'ignore)))
        (when acp-p (niwa-claude-code-register))
        (unwind-protect
            (let* ((job (niwa-workspace-schedule-create
                         workspace (niwa-workspace-schedule-propose
                                    (list :mode 'bound :name "Check build" :when "every 1m"
                                          :prompt "FIRST-CADENCE"
                                          :policy (list :model-provider backend :reasoning-effort nil)))))
                   (id (plist-get job :id)) buffer session sid path)
              (cl-labels ((stored () (niwa-workspace-schedule-get workspace id))
                          (fire () (setq now (plist-get (stored) :due)) (niwa-schedule-run-due))
                          (payloads () (if acp-p
                                           (mapcar #'json-serialize
                                                   (niwa-bound-schedule-test--frames trace "session/prompt"))
                                         payloads))
                          (seen (text) (cl-find-if (lambda (payload) (string-search text payload)) (payloads)))
                          (close () (test-niwa-session-persistence--release-and-kill buffer session)))
                (setq niwa-coordination-test--answers '("First answer"))
                (fire)
                (setq sid (plist-get (stored) :session-id)
                      buffer (niwa-session-control-transfer-root-buffer-for-id sid)
                      session (buffer-local-value 'niwa--session buffer)
                      path (niwa-session-save-path session))
                (niwa-test--await 10 "First firing did not reach the engine"
                  (and (seen "FIRST-CADENCE") outcomes (not (niwa-turn-busy-p buffer))))
                (should (equal outcomes '(success)))
                (should (eq 'auto (niwa-session-origin session)))
                (should (string-search "WAKE_UP" (seen "FIRST-CADENCE")))
                (with-current-buffer (buffer-local-value 'niwa--view-buffer buffer)
                  (niwa-view-composer-insert "wait")
                  (niwa-view-send))
                (niwa-test--await 10 "The fixture did not enter a real busy turn"
                  (and (seen "\"wait\"") (niwa-turn-busy-p buffer)))
                (niwa-workspace-schedule-update
                 workspace id (lambda (entry) (plist-put entry :prompt "BUSY-CADENCE")))
                (dotimes (_ 2) (fire))
                (niwa-test--await 10 "Two due firings did not settle to one unread record"
                  (eq 'coalesced (plist-get (car (last (niwa-workspace-schedule-runs workspace id))) :outcome)))
                ;; A wake offered during abort is reoffered after settlement.
                (niwa-test--await 10 "Busy turn did not receive the queued wake offer"
                  (not (niwa-session-mail-notifications session)))
                (should (niwa-turn-busy-p buffer))
                (should (equal '("BUSY-CADENCE")
                               (mapcar (lambda (r) (plist-get r :payload))
                                       (niwa-agent-control-context-mailbox session))))
                (should-not (seen "BUSY-CADENCE"))
                (setq niwa-coordination-test--answers '("Busy cadence answer"))
                (niwa-abort buffer)
                (niwa-test--await 10 "Busy turn did not abort" (not (niwa-turn-busy-p buffer)))
                ;; Previously offered mail must survive closing and wake on a cold restore.
                (should-not (seen "BUSY-CADENCE"))
                (close)
                (should-not (niwa-session-control-transfer-root-buffer-for-id sid))
                (niwa-session-persistence-cleanup-expired workspace t)
                (should (file-directory-p path))
                ;; Drop scheduler state and resume only from the persisted index and job.
                (setq niwa-schedule--workspaces nil)
                (niwa-schedule-restore)
                (should (equal sid (plist-get (stored) :session-id)))
                (setq buffer (niwa-session-control-transfer-root-buffer-for-id sid)
                      session (buffer-local-value 'niwa--session buffer))
                (should (buffer-live-p buffer))
                (should (eq 'user (niwa-session-origin session)))
                (should (niwa-agent-control-wake-pending-p session))
                (should-not (niwa-recovery-blocker session))
                (niwa-test--await 10 "Restored session did not receive its unread firing"
                  (and (seen "BUSY-CADENCE") (= 2 (length outcomes)) (not (niwa-turn-busy-p buffer))))
                (should (equal outcomes '(success success)))
                (should-not (niwa-agent-control-context-mailbox session))
                (if acp-p
                    ;; ACP carries prior context by resuming the provider's history ID.
                    (progn
                      (should (equal '("fixture-session" "fixture-session" "fixture-session")
                                     (mapcar (lambda (p) (alist-get 'sessionId p))
                                             (niwa-bound-schedule-test--frames trace "session/prompt"))))
                      (should (= 1 (length (niwa-bound-schedule-test--frames trace "session/new"))))
                      (should (equal "fixture-session"
                                     (alist-get 'sessionId
                                                (car (or (niwa-bound-schedule-test--frames trace "session/resume")
                                                         (niwa-bound-schedule-test--frames trace "session/load"))))))
                      (with-current-buffer buffer
                        (goto-char (point-max))
                        (should (search-backward "History:" nil t))
                        ;; The peer echoes its native first-text-block history;
                        ;; the wake note itself was sent in a separate block.
                        (should (search-forward "| wait |" nil t))))
                  (should (string-search "First answer" (seen "BUSY-CADENCE"))))
                (should (equal (list sid) (directory-files (file-name-directory (directory-file-name path)) nil "\\`[^.]")))
                (close)
                (niwa-workspace-schedule-set-paused workspace id t)
                (niwa-session-persistence-cleanup-expired workspace t)
                (should-not (file-exists-p path))
                (let ((err (should-error (niwa-workspace-schedule-set-paused workspace id nil) :type 'user-error)))
                  (should (string-search "was deleted" (error-message-string err))))
                (should (eq 'paused (plist-get (stored) :status)))
                (should-not (niwa-schedule-job-run-time (stored)))
                (cl-incf now niwa-schedule-retry-delay)
                (niwa-schedule-run-due)
                (should-not niwa-schedule--workspaces)
                (should (equal '(done done coalesced)
                               (mapcar (lambda (run) (plist-get run :outcome))
                                       (niwa-workspace-schedule-runs workspace id))))))
          (setq niwa-schedule--workspaces nil)
          (niwa-schedule--rearm))))))

(niwa-deftest niwa-workspace-schedule--deliver-bound (:quiet t)
  ,test
  (test)
  :doc "gptel reads coalesced standing-job mail with prior context after restart"
  (niwa-bound-schedule-test--run 'gptel)
  :doc "ACP reads coalesced standing-job mail using the same native history after restart"
  (niwa-bound-schedule-test--run 'acp))

(defmacro niwa-bound-schedule-test--with-job (&rest body)
  "Run BODY with a bound gptel job and a configured schedule clock."
  (declare (indent 0) (debug t))
  `(niwa-coordination-test--with-workspace
     (let* ((now 1795176000)
            (niwa-schedule-clock (lambda () now))
            (niwa-schedule--workspaces nil)
            (niwa-workspace-schedule--restore-retries nil)
            (niwa-sessions-directory (file-name-concat root "sessions"))
            (niwa-session-max-age-days 0)
            (niwa-session-auto-max-age-days 0)
            (niwa-session-keep-recent-count 0)
            (job (niwa-workspace-schedule-create
                  workspace (niwa-workspace-schedule-propose
                             (list :mode 'bound :name "Check build" :when "every 1m"
                                   :prompt "BOUND-REGRESSION"
                                   :policy '(:model-provider "co-test:co-main" :reasoning-effort nil)))))
            (id (plist-get job :id)))
       (cl-labels ((stored () (niwa-workspace-schedule-get workspace id))
                   (fire () (setq now (plist-get (stored) :due)) (niwa-schedule-run-due))
                   (sid () (plist-get (stored) :session-id))
                   (live () (niwa-session-control-transfer-root-buffer-for-id (sid)))
                   (session () (buffer-local-value 'niwa--session (live)))
                   (mail () (niwa-session-persistence-published-unread-mail-ids workspace (sid)))
                   (close () (test-niwa-session-persistence--release-and-kill (live) (session)))
                   (deliver ()
                     (cl-letf (((symbol-function 'niwa-workspace-schedule--offer-bound) #'ignore))
                       (fire)
                       (niwa-test--await 5 "Firing did not commit unread mail" (mail)))))
         (unwind-protect (progn ,@body)
           (setq niwa-schedule--workspaces nil)
           (niwa-schedule--rearm))))))

(niwa-deftest niwa-workspace-schedule/unread-retention (:quiet t)
  ,test
  (test)
  :doc "pausing the job does not make its closed unread target expire"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (let ((path (niwa-session-save-path (session))) (unread (mail)))
      (close)
      (niwa-workspace-schedule-set-paused workspace id t)
      (niwa-session-persistence-cleanup-expired workspace t)
      (should (file-directory-p path))
      (should (equal unread (mail)))))
  :doc "cleanup in another workspace sharing the session store preserves unread mail"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (let ((path (niwa-session-save-path (session))) (unread (mail))
          (other (test-niwa-session-persistence--make-workspace (file-name-concat root "other"))))
      (close)
      (niwa-session-persistence-cleanup-expired other t)
      (should (file-directory-p path))
      (should (equal unread (mail))))))

(niwa-deftest niwa-workspace-schedule/preflight-rejection (:quiet t)
  ,test
  (test)
  :doc "a rejected wake records a failed run and leaves the original mail unread"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (let ((unread (mail)))
      (niwa-test--await 5 "Wake did not become visible in the live mailbox"
        (niwa-agent-control-session-mail-record (session) (car unread)))
      (niwa-agent-control-mark-wake (session) (car unread))
      (cl-letf (((symbol-function 'niwa--submit-generated-turn)
                 (lambda (&rest _) (user-error "Fixture preflight rejection"))))
        (should-error (niwa-pending-inputs--wake-for-event (live)) :type 'user-error))
      (should (equal unread (mail)))
      (should-not (niwa-agent-control-wake-pending-p (session)))
      (should-not payloads)
      (let ((run (car (niwa-workspace-schedule-runs workspace id))))
        (should (eq 'failed (plist-get run :outcome)))
        (should (string-search "Fixture preflight rejection" (plist-get run :error))))
      (should (= 1 (plist-get (stored) :failures))))))

(niwa-deftest niwa-workspace-schedule/restore-unreadable (:quiet t)
  ,test
  (test)
  :doc "an unsettled firing retries after a failed mailbox read"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (close)
    (niwa-workspace-schedule-update
     workspace id (lambda (job) (plist-put job :due (+ now 3600))))
    (cl-letf (((symbol-function 'niwa-session-persistence-published-unread-mail-ids)
               (lambda (&rest _) (signal 'file-error '("Fixture mailbox inaccessible")))))
      (niwa-schedule-restore))
    (should (directory-files (niwa-schedule-workspace-index-directory) nil "\\.eld\\'"))
    (should-not (live))
    (setq niwa-coordination-test--answers '("Restored"))
    (cl-incf now niwa-schedule-retry-delay)
    (niwa-schedule-run-due)
    (niwa-test--await 5 "The restored turn did not settle"
      (and (cl-some (lambda (payload) (string-search "BOUND-REGRESSION" payload)) payloads)
           (not (niwa-turn-busy-p (live)))))))

(niwa-deftest niwa-workspace-schedule/lease-retry (:quiet t)
  ,test
  (test)
  :doc "a headless follower is closed, allowing the next firing to acquire the lease"
  (niwa-bound-schedule-test--with-job
    (setq niwa-coordination-test--answers '("First" "Second"))
    (fire)
    (niwa-test--await 5 "First turn did not finish" (and payloads (not (niwa-turn-busy-p (live)))))
    (let ((path (niwa-session-save-path (session)))
          (other-client (make-string 64 ?b)))
      (close)
      (let ((lease (let ((niwa-session-durability--client-id other-client))
                     (niwa-session-durability-lease-acquire path "*other client*"))))
        (should lease)
        (unwind-protect
            (progn
              (fire)
              (should-not (live))
              (should (string-search "unavailable" (plist-get (stored) :hold-reason))))
          (let ((niwa-session-durability--client-id other-client))
            (niwa-session-durability-lease-release path))))
      (cl-incf now niwa-schedule-retry-delay)
      (niwa-schedule-run-due)
      (niwa-test--await 5 "The retried turn did not settle"
        (and (= 2 (length payloads)) (not (niwa-turn-busy-p (live)))))
      (should (niwa-schedule--session (live))))))

(niwa-deftest niwa-workspace-schedule/ambiguous-deletion (:quiet t)
  ,test
  (test)
  :doc "a dot-only directory listing from an unreadable target is not proof of deletion"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (close)
    (let ((directory-files (symbol-function 'directory-files))
          (exists (symbol-function 'niwa-session-control-fs-path-exists-p))
          (path (file-name-concat niwa-sessions-directory (sid)))
          (probe-error t))
      (cl-letf (((symbol-function 'niwa-session-persistence-resume-id) #'ignore)
                ((symbol-function 'directory-files)
                 (lambda (dir &rest args)
                   (if (equal dir niwa-sessions-directory) '("." "..")
                     (apply directory-files dir args))))
                ((symbol-function 'niwa-session-control-fs-path-exists-p)
                 (lambda (candidate)
                   (if (equal path candidate)
                       (when probe-error (signal 'file-error '("Fixture target unreadable")))
                     (funcall exists candidate)))))
        (fire)
        (should (string-search "unreadable" (plist-get (stored) :hold-reason)))
        (setq probe-error nil)
        (cl-incf now niwa-schedule-retry-delay)
        (niwa-schedule-run-due)
        (should (string-search "unreadable" (plist-get (stored) :hold-reason)))
        (should (eq 'active (plist-get (stored) :status)))))))

(niwa-deftest niwa-workspace-schedule/settlement-race (:quiet t)
  ,test
  (test)
  :doc "mail committed during run accounting stays unread in memory and on disk"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (let* ((mail-id (car (mail)))
           (account (symbol-function 'niwa-workspace-schedule-settle-bound-wake))
           committed failure)
      (niwa-test--await 5 "Wake did not become visible in the live mailbox"
        (niwa-agent-control-session-mail-record (session) mail-id))
      (cl-letf (((symbol-function 'niwa-workspace-schedule-settle-bound-wake)
                 (lambda (session record outcome reason)
                   (niwa-agent-control-enqueue-session-mail
                    session (list :id "concurrent-report" :type 'REPORT :sender "/producer"
                                  :recipient "/root" :payload "Report" :timestamp (current-time) :held t)
                    (lambda (success err) (setq committed success failure err)))
                   (unless (niwa-session-publication-preparation-token session)
                     (niwa-session-publication-barrier session))
                   (funcall account session record outcome reason))))
        (niwa-schedule-settle-wake (session) (live)
                                   (list :wake-runs (list (niwa-agent-control-session-mail-record (session) mail-id)))
                                   'error "Rejected"))
      (should-not failure)
      (should committed)
      (should (niwa-agent-control-session-mail-record (session) "concurrent-report"))
      (should (member "concurrent-report" (mail))))))

(niwa-deftest niwa-workspace-schedule/owner-retention (:quiet t)
  ,test
  (test)
  :doc "the sweeping workspace respects the stored owner's active binding even with no mail"
  (niwa-bound-schedule-test--with-job
    (setq niwa-coordination-test--answers '("Done"))
    (fire)
    (niwa-test--await 5 "Wake did not finish" (and payloads (not (niwa-turn-busy-p (live)))))
    (should-not (mail))
    (let ((path (niwa-session-save-path (session)))
          (other (test-niwa-session-persistence--make-workspace (file-name-concat root "other"))))
      (close)
      (let* ((owner (niwa-workspace-root workspace))
             (store (file-name-concat owner ".niwa")) (offline (concat store "-offline")))
        (should (niwa-workspace-identity-ensure owner))
        (should (niwa-workspace-identity-read owner))
        (rename-file store offline)
        (unwind-protect
            (progn
              (niwa-session-persistence-cleanup-expired other t)
              (should (file-directory-p path)))
          (when (file-directory-p store) (rename-file store (concat store "-replacement")))
          (rename-file offline store)))
      (niwa-workspace-schedule-set-paused workspace id t)
      (niwa-session-persistence-cleanup-expired other t)
      (should-not (file-directory-p path)))))

(niwa-deftest niwa-workspace-schedule/delete-pin (:quiet t)
  ,test
  (test)
  :doc "job deletion removes its pin, but unreadable pin metadata retains the session"
  (niwa-bound-schedule-test--with-job
    (setq niwa-coordination-test--answers '("Done"))
    (fire)
    (niwa-test--await 5 "Wake did not settle"
      (and (eq 'done (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome))
           (not (mail))))
    (let* ((path (niwa-session-save-path (session)))
           (pins (file-name-concat path ".schedule-pins")))
      (close)
      (niwa-workspace-schedule-delete workspace id)
      (should-not (directory-files pins nil "\\`[^.]"))
      (delete-directory pins)
      (make-symbolic-link ".schedule-pins" pins)
      (niwa-session-persistence-cleanup-expired workspace t)
      (should (file-directory-p path))
      (delete-file pins)
      (niwa-session-persistence-cleanup-expired workspace t)
      (should-not (file-directory-p path)))))

(defmacro niwa-bound-schedule-test--with-closed-target (&rest body)
  "Run BODY with a closed, empty-mailbox TARGET and its TARGET-PATH."
  (declare (indent 0) (debug t))
  `(niwa-bound-schedule-test--with-job
     (setq niwa-coordination-test--answers '("Done"))
     (fire)
     (niwa-test--await 5 "Wake did not settle"
       (and (eq 'done (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome))
            (not (mail))))
     (let ((target (sid)) (target-path (niwa-session-save-path (session))))
       (close)
       ,@body)))

(niwa-deftest niwa-workspace-schedule/pin-on-resume (:quiet t)
  ,test
  (test)
  :doc "resuming a paused job pins its session even when the pin directory exists"
  (niwa-bound-schedule-test--with-closed-target
    (niwa-workspace-schedule-set-paused workspace id t)
    (niwa-workspace-schedule-set-paused workspace id nil)
    (should (equal target (sid)))
    (should (eq 'active (plist-get (stored) :status)))
    (niwa-session-persistence-cleanup-expired workspace t)
    (should (file-directory-p target-path))))

(niwa-deftest niwa-workspace-schedule/shared-target-pins (:quiet t)
  ,test
  (test)
  :doc "deleting the first of two jobs does not unpin their shared target"
  (niwa-bound-schedule-test--with-closed-target
    (let* ((other (niwa-workspace-schedule-create
                   workspace (niwa-workspace-schedule-propose
                              (list :mode 'bound :session-id target :name "Check again" :when "every 1m"
                                    :prompt "OTHER" :policy (plist-get (stored) :policy)))))
           (second-id (plist-get other :id)))
      (niwa-workspace-schedule-delete workspace id)
      (should (equal target (plist-get (niwa-workspace-schedule-get workspace second-id) :session-id)))
      (niwa-session-persistence-cleanup-expired workspace t)
      (should (file-directory-p target-path))
      (should (equal (list (concat (niwa-workspace-identity-read (niwa-workspace-root workspace)) "-" second-id))
                     (directory-files (file-name-concat target-path ".schedule-pins") nil "\\`[^.]"))))))

(niwa-deftest niwa-workspace-schedule/failed-pin-write (:quiet t)
  ,test
  (test)
  :doc "resuming does not publish an active binding when the pin write fails"
  (niwa-bound-schedule-test--with-closed-target
    (niwa-workspace-schedule-set-paused workspace id t)
    (let ((run (symbol-function 'niwa-workspace-schedule--run-program)))
      (cl-letf (((symbol-function 'niwa-workspace-schedule--run-program)
                 (lambda (operations lock)
                   (if (cl-some (lambda (op)
                                  (and (eq 'write (plist-get op :op))
                                       (string-prefix-p (file-name-concat target-path ".schedule-pins/")
                                                        (plist-get op :path))))
                                operations)
                       'conflict
                     (funcall run operations lock)))))
        (should-error (niwa-workspace-schedule-set-paused workspace id nil))))
    (should (equal target (sid)))
    (should (eq 'paused (plist-get (stored) :status)))))

(niwa-deftest niwa-workspace-schedule/workspace-move-pin (:quiet t)
  ,test
  (test)
  :doc "deleting a job from a moved workspace releases the same identity pin"
  (niwa-bound-schedule-test--with-closed-target
    (let* ((original (niwa-workspace-root workspace))
           (identity (niwa-workspace-identity-read original))
           (moved (file-name-concat root "renamed")))
      (should identity)
      (rename-file (directory-file-name original) moved)
      (let ((renamed (test-niwa-session-persistence--make-workspace moved)))
        (should (equal identity (niwa-workspace-identity-read moved)))
        (should (equal target (plist-get (niwa-workspace-schedule-get renamed id) :session-id)))
        (niwa-workspace-schedule-delete renamed id)
        (should-not (directory-files (file-name-concat target-path ".schedule-pins") nil "\\`[^.]"))
        (niwa-session-persistence-cleanup-expired renamed t)
        (should-not (file-directory-p target-path))))))

(niwa-deftest niwa-workspace-schedule/orphan-pin (:quiet t)
  ,test
  (test)
  :doc "expiry keeps a leftover pin without blocking explicit deletion"
  (niwa-bound-schedule-test--with-closed-target
    (let ((run (symbol-function 'niwa-workspace-schedule--run-program))
          (pins (file-name-concat target-path ".schedule-pins"))
          interrupted)
      (cl-letf (((symbol-function 'niwa-workspace-schedule--run-program)
                 (lambda (operations lock)
                   (prog1 (funcall run operations lock)
                     (when (cl-find 'delete-directory operations :key (lambda (op) (plist-get op :op)))
                       (setq interrupted t)
                       (error "Fixture interruption after job delete"))))))
        (should-error (niwa-workspace-schedule-delete workspace id)))
      (should interrupted)
      (should-not (stored))
      (niwa-session-persistence-cleanup-expired workspace t)
      (should (file-directory-p target-path))
      (should (= 1 (length (directory-files pins nil "\\`[^.]"))))
      (should (niwa-session-persistence-delete workspace target-path))
      (should-not (file-directory-p target-path)))))

(niwa-deftest niwa-workspace-schedule/older-copy-retains-pin (:quiet t)
  ,test
  (test)
  :doc "expiry from a workspace copy missing the job cannot drop its active pin"
  (niwa-bound-schedule-test--with-closed-target
    (let* ((original (niwa-workspace-root workspace))
           (copy-root (file-name-concat root "copy")))
      (copy-directory original copy-root nil t t)
      (let ((copy (test-niwa-session-persistence--make-workspace copy-root)))
        (delete-directory (file-name-concat (niwa-workspace-schedule--path copy) id) t)
        (should (equal (niwa-workspace-identity-read original)
                       (niwa-workspace-identity-read (niwa-workspace-root copy))))
        (should-not (niwa-workspace-schedule-get copy id))
        (niwa-session-persistence-cleanup-expired copy t)
        (should (eq 'active (plist-get (stored) :status)))
        (should (file-directory-p target-path))))))

(niwa-deftest niwa-workspace-schedule/show-pin-in-sessions (:quiet t)
  ,test
  (test)
  :doc "a pinned Sessions row explains retention but offers the normal Resume action"
  (niwa-bound-schedule-test--with-closed-target
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_ choices &rest _)
                 (should (seq-some (lambda (row) (string-match-p "\\`Resume .*kept by schedule pin" row))
                                   (all-completions "" choices)))
                 (signal 'quit nil))))
      (should (eq 'quit (condition-case nil
                            (niwa-session-persistence-choose-entry workspace)
                          (quit 'quit)))))
    (should (memq 'schedule-pins
                  (plist-get (cdar (niwa-session-durability-assess-batch (list target-path))) :reasons)))))

(niwa-deftest niwa-workspace-schedule/interrupted-rebind-pin (:quiet t)
  ,test
  (test)
  :doc "retrying an interrupted binding adopts its leftover pin so job deletion can release it"
  (niwa-bound-schedule-test--with-closed-target
    (niwa-workspace-schedule-update workspace id (lambda (job) (plist-put job :session-id nil)))
    (let ((run (symbol-function 'niwa-workspace-schedule--run-program))
          (pins (file-name-concat target-path ".schedule-pins/")) interrupted)
      (delete-directory pins)
      (cl-letf (((symbol-function 'niwa-workspace-schedule--run-program)
                 (lambda (operations lock)
                   (prog1 (funcall run operations lock)
                     (when (cl-some (lambda (op)
                                      (and (eq 'write (plist-get op :op))
                                           (string-prefix-p pins (plist-get op :path))))
                                    operations)
                       (setq interrupted t)
                       (error "Fixture interruption after pin write"))))))
        (should-error (niwa-workspace-schedule-update
                       workspace id (lambda (job) (plist-put job :session-id target)))))
      (should interrupted)
      (should-not (sid))
      (niwa-session-persistence-cleanup-expired workspace t)
      (should (file-directory-p target-path))
      (niwa-workspace-schedule-update workspace id (lambda (job) (plist-put job :session-id target)))
      (niwa-workspace-schedule-delete workspace id)
      (niwa-session-persistence-cleanup-expired workspace t)
      (should-not (file-directory-p target-path)))))

(niwa-deftest niwa-workspace-schedule/history-write-error (:quiet t)
  ,test
  (test)
  :doc "a one-shot still offers committed mail if the history write fails"
  (niwa-bound-schedule-test--with-job
    (niwa-workspace-schedule-update
     workspace id (lambda (job) (niwa-workspace-schedule-propose '(:when "1m") job)))
    (let ((record (symbol-function 'niwa-workspace-schedule--record)) failed)
      (cl-letf (((symbol-function 'niwa-workspace-schedule--record)
                 (lambda (workspace run &rest fields)
                   (if (eq 'mailed (plist-get fields :status))
                       (progn (setq failed t) (signal 'file-error '("Fixture history write failed")))
                     (apply record workspace run fields)))))
        (setq niwa-coordination-test--answers '("Done"))
        (fire)
        (niwa-test--await 5 "Committed one-shot mail was never offered"
          (and failed payloads (not (niwa-turn-busy-p (live))))))
      (should (eq 'finished (plist-get (stored) :status)))
      (should (string-search "BOUND-REGRESSION" (car payloads)))
      (should (eq 'done (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome))))))

(niwa-deftest niwa-workspace-schedule/rebound-restore (:quiet t)
  ,test
  (test)
  :doc "after rebinding, restore offers a pending run to its original target"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (let ((original (sid)) (due now))
      (close)
      (let* ((run (car (niwa-workspace-schedule-runs workspace id)))
             (target (niwa-workspace-schedule--new-session workspace (stored) run))
             (target-id (niwa-session-session-id (buffer-local-value 'niwa--session target))))
        (niwa-workspace-schedule-update
         workspace id (lambda (job) (plist-put job :session-id target-id))))
      (should-not (equal original (sid)))
      (should-not (mail))
      (close)
      (setq niwa-coordination-test--answers '("Original target"))
      (niwa-schedule-restore)
      (should (niwa-session-control-transfer-root-buffer-for-id original))
      (niwa-test--await 5 "Old target did not get its wake"
        (and (not (niwa-turn-busy-p (niwa-session-control-transfer-root-buffer-for-id original)))
             (eq 'done (plist-get (cl-find due (niwa-workspace-schedule-runs workspace id)
                                          :key (lambda (r) (plist-get r :scheduled-at))) :outcome))))
      (should-not (niwa-session-persistence-published-unread-mail-ids workspace original)))))

(niwa-deftest niwa-workspace-schedule/preflight-streak (:quiet t)
  ,test
  (test)
  :doc "three rejected firings pause the job without replacing its unread note"
  (niwa-bound-schedule-test--with-job
    (let ((starts 0) unread)
      (cl-letf (((symbol-function 'niwa--submit-generated-turn)
                 (lambda (&rest _) (cl-incf starts) (user-error "Fixture preflight rejection"))))
        (dotimes (index niwa-schedule-max-failures)
          (fire)
          (niwa-test--await 5 "Next firing was not attempted" (= (1+ index) starts))
          (setq unread (or unread (mail)))
          (should (equal unread (mail)))))
      (should (eq 'paused (plist-get (stored) :status)))
      (should (= niwa-schedule-max-failures (plist-get (stored) :failures)))
      (should (equal '(failed failed failed)
                     (mapcar (lambda (run) (plist-get run :outcome))
                             (niwa-workspace-schedule-runs workspace id))))
      (let ((target (sid)))
        (close)
        (niwa-workspace-schedule--restore-workspace workspace)
        (should-not (niwa-session-control-transfer-root-buffer-for-id target))
        (niwa-workspace-schedule-set-paused workspace id nil)
        (niwa-workspace-schedule--restore-workspace workspace)
        (should-not (niwa-session-control-transfer-root-buffer-for-id target))
        (should (equal unread (niwa-session-persistence-published-unread-mail-ids workspace target)))))))

(niwa-deftest niwa-workspace-schedule/deleted-with-sibling-link (:quiet t)
  ,test
  (test)
  :doc "a sibling symlink does not obscure a confirmed deletion"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (let ((target (sid)))
      (close)
      (delete-directory (file-name-concat niwa-sessions-directory target) t)
      (make-symbolic-link "other" (file-name-concat niwa-sessions-directory "latest"))
      (fire)
      (should (eq 'paused (plist-get (stored) :status)))
      (should (string-search "was deleted" (plist-get (stored) :hold-reason))))))

(niwa-deftest niwa-workspace-schedule/storage-loop (:quiet t)
  ,test
  (test)
  :doc "a symlink loop above the session store is not a deleted session"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (close)
    (let ((loop (file-name-concat root "loop")))
      (make-symbolic-link "loop" loop)
      (let ((niwa-sessions-directory (file-name-concat loop "sessions")))
        (fire)))
    (should (string-search "unreadable" (plist-get (stored) :hold-reason)))
    (should (eq 'active (plist-get (stored) :status)))))

(niwa-deftest niwa-workspace-schedule/settled-cleanup (:quiet t)
  ,test
  (test)
  :doc "settled bound runs age out, keeping only the latest protected run"
  (niwa-bound-schedule-test--with-job
    (setq niwa-coordination-test--answers '("First" "Second" "Third"))
    (dotimes (index 3)
      (fire)
      (niwa-test--await 5 "Wake did not settle"
        (and (= (1+ index) (length payloads)) (not (niwa-turn-busy-p (live))))))
    (should (equal '(settled settled settled)
                   (mapcar (lambda (run) (plist-get run :status))
                           (niwa-workspace-schedule-runs workspace id))))
    (niwa-workspace-schedule-cleanup-runs workspace (1+ now))
    (should (equal (list now) (mapcar (lambda (run) (plist-get run :scheduled-at))
                                      (niwa-workspace-schedule-runs workspace id))))))

(defun niwa-bound-schedule-test--peer (workspace form)
  "Run FORM in a second batch Emacs with the same WORKSPACE store.
FORM runs with `workspace' bound to a new handle on that store."
  (let* ((body `(progn
                  (setq load-path ',(cons niwa-bound-schedule-test--directory load-path) debug-on-error t
                        niwa-user-dir ,niwa-user-dir niwa-sessions-directory ,niwa-sessions-directory)
                  (require 'test-niwa-workspace-schedule-bound)
                  (let ((workspace (test-niwa-session-persistence--make-workspace
                                    ,(niwa-workspace-root workspace))))
                    ,form)))
         (buffer (generate-new-buffer " *bound schedule peer*"))
         (peer (make-process :name "bound-schedule-peer" :buffer buffer :noquery t
                             :command (list (file-name-concat invocation-directory invocation-name)
                                            "-Q" "--batch" "--eval" (prin1-to-string body)))))
    (unwind-protect
        (progn
          (niwa-test--await 25 "Peer did not exit" (not (process-live-p peer)))
          (unless (zerop (process-exit-status peer))
            (ert-fail (with-current-buffer buffer (buffer-string)))))
      (when (process-live-p peer) (delete-process peer))
      (kill-buffer buffer))))

(niwa-deftest niwa-workspace-schedule/concurrent-restore (:quiet t)
  ,test
  (test)
  :doc "another Emacs recording delivery cannot mask a retry turn's outcome"
  (niwa-bound-schedule-test--with-job
    (cl-letf (((symbol-function 'niwa--submit-generated-turn)
               (lambda (&rest _) (user-error "First rejection"))))
      (fire)
      (niwa-test--await 5 "First rejection missing" (= 1 (or (plist-get (stored) :failures) 0))))
    (let ((transport (lambda (fsm) (niwa-coordination-test--transport fsm))) request)
      (let ((capture (lambda (fsm) (setq request fsm) (funcall transport fsm))))
        (cl-letf (((symbol-function 'gptel--url-get-response) capture)
                  ((symbol-function 'gptel-curl-get-response) capture))
          (fire)
          (niwa-test--await 5 "Provider not reached" (and request payloads))))
      (let ((retry (car (last (niwa-workspace-schedule-runs workspace id)))))
        (niwa-test--await 5 "Note not consumed"
          (not (niwa-agent-control-session-mail-record (session) (plist-get retry :mail-id)))))
      (with-current-buffer (live) (niwa-session-artifacts-save (session) (live) nil t))
      (should-not (mail))
      (should (niwa-turn-busy-p (live)))
      (niwa-bound-schedule-test--peer
       workspace `(niwa-workspace-schedule--restore-workspace workspace))
      (should (eq 'delivered (plist-get (car (last (niwa-workspace-schedule-runs workspace id))) :outcome)))
      (setq niwa-coordination-test--answers '("Successful retry"))
      (funcall transport request)
      (niwa-test--await 5 "Retry outcome was not recorded"
        (equal '(failed done) (mapcar (lambda (run) (plist-get run :outcome))
                                     (niwa-workspace-schedule-runs workspace id))))
      (should (zerop (plist-get (stored) :failures))))))

(niwa-deftest niwa-workspace-schedule/former-owner-settlement (:quiet t)
  ,test
  (test)
  :doc "the old Emacs cannot account for a run after an actual takeover"
  (niwa-bound-schedule-test--with-job
    (deliver)
    (niwa-test--await 5 "Wake not in live mailbox"
      (niwa-agent-control-session-mail-record (session) (car (mail))))
    (let ((target (sid)) (path (niwa-session-save-path (session)))
          (record (niwa-agent-control-session-mail-record (session) (car (mail))))
          (account (symbol-function 'niwa-workspace-schedule-settle-bound-wake)))
      (cl-letf (((symbol-function 'niwa-workspace-schedule-settle-bound-wake)
                 (lambda (&rest args)
                   (niwa-bound-schedule-test--peer
                    workspace
                    `(progn
                       (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
                         (cl-assert (niwa-session-durability-lease-acquire ,path "*peer*" nil nil t)))
                       (let* ((buffer (niwa-session-persistence-resume-id workspace ,target))
                              (session (buffer-local-value 'niwa--session buffer)) ack)
                         (niwa-agent-control-enqueue-session-mail
                          session (list :id "peer-report" :type 'REPORT :sender "/producer" :recipient "/root"
                                        :payload "Report" :timestamp (current-time) :held t)
                          (lambda (ok _err) (setq ack ok)))
                         (niwa-session-publication-barrier session)
                         (cl-assert ack))))
                   (apply account args))))
        (niwa-schedule-settle-wake (session) (live) (list :wake-runs (list record)) 'error "Rejected"))
      (should (member "peer-report" (mail)))
      (should-not (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome)))))

(provide 'test-niwa-workspace-schedule-bound)
;;; test-niwa-workspace-schedule-bound.el ends here
