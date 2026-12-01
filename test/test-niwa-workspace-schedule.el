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
(require 'gptel-openai-oauth)
(require 'niwa-chat)
(require 'niwa-claude-code)
(require 'niwa-claude-code-self-test)
(require 'niwa-collaboration-lobby)
(require 'niwa-dispatcher-support)
(require 'niwa-gptel-broker)
(require 'niwa-notify)
(require 'niwa-notice-store)
(require 'niwa-model-grant)
(require 'niwa-presets)
(require 'niwa-read-restriction)
(require 'niwa-sandbox)
(require 'niwa-pipeline)
(require 'niwa-schedule)
(require 'niwa-session-artifacts)
(require 'niwa-session-control-fs)
(require 'niwa-session-durability)
(require 'niwa-session-persistence)
(require 'niwa-structs)
(require 'niwa-tool-fs-read)
(require 'niwa-tool-notify)
(require 'niwa-turn)
(require 'niwa-workspace-schedule)
(require 'niwa-workspace-schedule-runs)
(require 'niwa-transport)
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))

(defconst niwa-workspace-schedule-test--now 1795176000
  "2026-11-20 13:00:00 in Europe/Zurich (12:00 UTC).")

(defconst niwa-workspace-schedule-test--policy
  '(:model-provider "ws-test:ws-model" :reasoning-effort nil :permission-mode full-auto)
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
          (require-backend (symbol-function 'niwa-gptel-broker-require-backend))
          (broker (gptel-make-anthropic
                   "ws-test" :host "niwa-broker.invalid" :protocol "http"
                   :key "niwa-broker-placeholder" :models '(ws-model ws-other)))
          submitted)
     (set-time-zone-rule "Europe/Zurich")
     (niwa-tools-register)
     (niwa--define-presets)
     (niwa-define-preset niwa-implement :tools ((:tool "Read") (:tool "Notify")))
     (put 'ws-model :reasoning-effort '(member low high))
     (unwind-protect
         (cl-letf (((symbol-function 'niwa-gptel-broker-require-backend)
                    (lambda (backend)
                      (unless (eq backend broker) (funcall require-backend backend))))
                   ((symbol-function 'niwa-sandbox-read-restriction-probe)
                    (lambda (_workdir) '(:available t)))
                   ((symbol-function 'niwa--submit-generated-turn)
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
                 (lambda (ws ops)
                   (when (cl-find 'delete-file ops :key (lambda (op) (plist-get op :op)))
                     (niwa-workspace-schedule-update ws id (lambda (job) (plist-put job :last-scheduled-at 4))))
                   (funcall commit ws ops))))
        (niwa-workspace-schedule-cleanup-runs workspace cutoff))
      (should (file-exists-p (file-name-concat dir "4.eld")))
      (niwa-workspace-schedule-cleanup-runs workspace cutoff)
      (should (file-exists-p (file-name-concat dir "1.eld"))) ; unindexed legacy session
      (niwa-workspace-schedule-update workspace id (lambda (job) (plist-put job :last-claimed-at 2)))
      (let ((noninteractive nil) callback)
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
  "Return the current buffer's model, effort and mode as a policy plist."
  (list :model-provider (format "%s:%s" (gptel-backend-name gptel-backend)
                                (gptel--model-name gptel-model))
        :reasoning-effort gptel-reasoning-effort
        :permission-mode (niwa-permission-mode-effective niwa--session
                                                            (current-buffer))))

(defun niwa-workspace-schedule-test--create (workspace &rest overrides)
  "Store an approved schedule in WORKSPACE with OVERRIDES and return it."
  (niwa-workspace-schedule-create
   workspace
   (niwa-workspace-schedule-propose
    (append overrides
            (list :name "Triage" :when "0 7 * * 1-5"
                  :prompt "Triage new GitHub issues; Notify only release blockers."
                  :preset 'niwa-implement
                  :policy niwa-workspace-schedule-test--policy)))))

(ert-deftest niwa-workspace-schedule-timed-keeps-oauth-backend ()
  (niwa-workspace-schedule-test--with-workspace
    (let* ((backend (gptel-make-openai-oauth "ws-login" :models '(ws-login-model)))
           (policy '(:model-provider "ws-login:ws-login-model" :reasoning-effort nil :permission-mode ask))
           (job (niwa-workspace-schedule-test--create workspace :when "1h" :policy policy)))
      (setq now (plist-get job :due))
      (niwa-schedule-run-due)
      (should (= 1 (length submitted)))
      (with-current-buffer (nth 3 (car submitted))
        (should (eq backend gptel-backend))
        (should (niwa-session-source-text-unattended-p niwa--session))))))

(ert-deftest niwa-workspace-schedule-timed-refuses-direct-api-backend ()
  (niwa-workspace-schedule-test--with-workspace
    (let* ((process-environment (copy-sequence process-environment))
           (job (niwa-workspace-schedule-test--create workspace :when "every 1h"))
           (id (plist-get job :id)))
      (setenv "XDG_STATE_HOME" (file-name-concat root "state"))
      (gptel-make-anthropic "ws-test" :key (lambda () (error "Do not read API keys"))
                           :models '(ws-model))
      (should-error (niwa-workspace-schedule-check-timed-support workspace job t)
                    :type 'user-error)
      (setq now (plist-get job :due))
      (niwa-schedule-run-due)
      (should-not submitted)
      (let ((paused (niwa-workspace-schedule-get workspace id)))
        (should (eq 'paused (plist-get paused :status)))
        (should (string-search "niwa-broker.invalid" (plist-get paused :pause-reason)))))))

(ert-deftest niwa-workspace-schedule-timed-gptel-broker ()
  (skip-unless (getenv "NIWA_TEST_GPTEL_BROKER"))
  (let* ((root (getenv "NIWA_TEST_GPTEL_BROKER"))
         (niwa-test--write-roots (cons root niwa-test--write-roots))
         (niwa-test-allow-provider-requests t)
         (niwa-user-dir (file-name-as-directory (file-name-concat root "user")))
         (niwa-dispatcher-inbox-directory (file-name-concat root "inbox"))
         (workspace (test-niwa-session-persistence--make-workspace (file-name-concat root "project")))
         (process-environment (copy-sequence process-environment))
         (before (buffer-list))
         (now (floor (float-time)))
         (niwa-schedule-clock (lambda () now))
         (niwa-model-grant-limit 17)
         (gptel--known-backends nil)
         (gptel-use-curl t)
         (gptel-stream t)
         (gptel-max-tokens 64)
         (host-cap (equal "1" (getenv "NIWA_TEST_BROKER_HOST_CAP")))
         (stop (if host-cap 'host-cap-reached 'limit-reached)))
    (setenv "XDG_STATE_HOME" (file-name-concat root "state"))
    (gptel-make-anthropic "Broker" :host "niwa-broker.invalid" :protocol "http"
                         :key "niwa-broker-placeholder" :stream t :models '(claude-sonnet-4-6))
    (niwa-tools-register)
    (niwa-define-preset broker-fixture :description "Broker test" :tools nil)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-sandbox-read-restriction-probe)
                   (lambda (_workdir) '(:available t))))
          (let* ((job (niwa-workspace-schedule-test--create
                       workspace :when "every 1h" :preset 'broker-fixture
                       :policy '(:model-provider "Broker:claude-sonnet-4-6"
                                 :reasoning-effort nil :permission-mode full-auto)))
                 (id (plist-get job :id))
                 (deadline (+ (float-time) 12)))
            (setq now (plist-get job :due))
            (niwa-schedule-run-due)
            (while (and (< (float-time) deadline)
                        (eq 'active (plist-get (niwa-workspace-schedule-get workspace id) :status)))
              (accept-process-output nil 0.05))
            (let* ((paused (niwa-workspace-schedule-get workspace id))
                   (run (car (niwa-workspace-schedule-runs workspace id)))
                   (status (niwa-model-grant-status (plist-get run :session-id))))
              (should (eq stop (plist-get status :state)))
              (should (= (if host-cap 0 1) (plist-get status :requests)))
              (should (eq 'paused (plist-get paused :status)))
              (should (eq 'failed (plist-get run :outcome)))
              (should (eq stop (car (plist-get paused :model-stop))))
              (cl-incf now 3600)
              (niwa-schedule-run-due)
              (should (= 1 (length (niwa-workspace-schedule-runs workspace id))))
              (should (= 1 (length (niwa-notice-store-list (niwa-workspace-root workspace))))))))
      (niwa-workspace-schedule-test--kill-runs before)
      (setq niwa-schedule--workspaces nil)
      (niwa-schedule--rearm))))

(ert-deftest niwa-workspace-schedule-timed-pauses-for-uncovered-preset ()
  (niwa-workspace-schedule-test--with-workspace
    (let* ((process-environment (copy-sequence process-environment))
           (job (niwa-workspace-schedule-test--create workspace :when "every 1h"))
           (id (plist-get job :id)))
      (setenv "XDG_STATE_HOME" (file-name-concat root "state"))
      (niwa-define-preset niwa-implement :tools ((:discoverable (:tool "WebFetch"))))
      (setq now (plist-get job :due))
      (niwa-schedule-run-due)
      (cl-incf now 3600)
      (niwa-schedule-run-due)
      (should-not submitted)
      (let ((paused (niwa-workspace-schedule-get workspace id)))
        (should (eq 'paused (plist-get paused :status)))
        (should (string-search "WebFetch" (plist-get paused :pause-reason))))
      (should (= 1 (length (niwa-notice-store-list (niwa-workspace-root workspace))))))))

(ert-deftest niwa-workspace-schedule-acp-first-pass-never-falls-back ()
  (niwa-workspace-schedule-test--with-workspace
    (niwa-claude-code-register)
    (let* ((process-environment (copy-sequence process-environment))
           (policy '(:model-provider "Claude Code:sonnet" :reasoning-effort nil :permission-mode ask))
           (job (niwa-workspace-schedule-test--create workspace :when "every 1h" :policy policy))
           (id (plist-get job :id))
           (supported t)
           (checks 0))
      (setenv "XDG_STATE_HOME" (file-name-concat root "state"))
      (cl-letf (((symbol-function 'niwa-dispatcher-require-acp-support)
                 (lambda (_workdir _preset model &optional _schedule)
                   (cl-incf checks)
                   (unless supported (user-error "Runtime upgraded; rerun the self-test"))
                   (should (equal "sonnet" model))
                   "claude-sonnet-4-6")))
        (setq now (plist-get job :due))
        (niwa-schedule-run-due)
        (should (= 1 (length submitted)))
        (should (= 0 checks))
        (with-current-buffer (nth 3 (car submitted))
          (should-not (niwa-session-source-text-p niwa--session))
          (run-hook-with-args 'niwa-turn-settled-functions 'success))
        (let ((file (niwa-claude-code-self-test--file)))
          (make-directory (file-name-directory file) t)
          (with-temp-file file (insert "{\"schema\":1,\"result\":\"pass\"}")))
        (run-hooks 'niwa-claude-code-self-test-passed-hook)
        (setq job (niwa-workspace-schedule-get workspace id))
        (should (eq 'paused (plist-get job :status)))
        (should (string-search "scoped API key" (plist-get job :pause-reason)))
        (should-error (niwa-workspace-schedule-set-paused workspace id nil) :type 'user-error)
        (run-hooks 'niwa-claude-code-self-test-passed-hook)
        (should (= 1 (length (niwa-notice-store-list (niwa-workspace-root workspace)))))
        (niwa-workspace-schedule-update
         workspace id (lambda (entry) (plist-put entry :timed-acp-approved t)))
        (niwa-workspace-schedule-set-paused workspace id nil)
        (setq now (plist-get (niwa-workspace-schedule-get workspace id) :due))
        (niwa-schedule-run-due)
        (should (= 2 (length submitted)))
        (with-current-buffer (nth 3 (car submitted))
          (should (niwa-session-source-text-unattended-p niwa--session))
          (run-hook-with-args 'niwa-turn-settled-functions 'success))
        (setq supported nil now (plist-get (niwa-workspace-schedule-get workspace id) :due))
        (niwa-schedule-run-due)
        (should (= 2 (length submitted)))
        (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status)))
        (should-error (niwa-workspace-schedule-set-paused workspace id nil) :type 'user-error)))))

(ert-deftest niwa-workspace-schedule-acp-stop-holds-before-next-trigger ()
  (dolist (case '((limit-reached . "spending limit reached")
                  (usage-unknown . "usage unknown")
                  (host-cap-reached . "host spending cap reached")))
    (niwa-workspace-schedule-test--with-workspace
      (niwa-claude-code-register)
      (let* ((policy '(:model-provider "Claude Code:sonnet" :reasoning-effort nil :permission-mode ask))
             (entry (niwa-workspace-schedule-test--create workspace :when "every 1h" :policy policy))
             (id (plist-get entry :id))
             (pushes 0)
             allowance)
        (niwa-workspace-schedule-update
         workspace id (lambda (job) (plist-put job :timed-acp-approved t)))
        (cl-letf (((symbol-function 'niwa-claude-code-self-test-never-passed-p) #'ignore)
                  ((symbol-function 'niwa-dispatcher-require-acp-support)
                   (lambda (&rest _) "claude-sonnet-4-6"))
                  ((symbol-function 'niwa-model-grant-status)
                   (lambda (session-id)
                     (should (equal allowance session-id))
                     (list :state (car case))))
                  ((symbol-function 'niwa-collaboration-lobby-push-owner-notice)
                   (lambda ()
                     (cl-incf pushes)
                     (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status))))))
          (setq now (plist-get entry :due))
          (niwa-schedule-run-due)
          (should (= 1 (length submitted)))
          (with-current-buffer (nth 3 (car submitted))
            (setq allowance (niwa-session-session-id niwa--session))
            (run-hook-with-args 'niwa-turn-settled-functions 'success)
            (run-hook-with-args 'niwa-turn-settled-functions 'success))
          (should (= 1 pushes))
          (let ((job (niwa-workspace-schedule-get workspace id)))
            (should (equal (cdr case) (plist-get job :pause-reason)))
            (setq now (plist-get job :due)))
          (niwa-schedule-run-due)
          (should (= 1 (length submitted)))
          (should (= 1 pushes))
          (when (eq 'host-cap-reached (car case))
            (should-error (niwa-workspace-schedule-set-paused workspace id nil) :type 'user-error)))))))

(ert-deftest niwa-workspace-schedule-acp-hold-notice-recovers ()
  (dolist (stage '(paused settled published delete))
    (ert-info ((format "Interrupted at %s" stage))
      (niwa-workspace-schedule-test--with-workspace
        (let* ((entry (niwa-workspace-schedule-test--create workspace :when "every 1h"))
               (id (plist-get entry :id))
               (owner-root (niwa-workspace-root workspace))
               (commit (symbol-function 'niwa-workspace-schedule--commit))
               (add (symbol-function 'niwa-notice-store-add))
               (pushes 0))
          (setq now (plist-get entry :due))
          (niwa-schedule-run-due)
          (let ((run (car (niwa-workspace-schedule-runs workspace id))))
            (cl-letf (((symbol-function 'niwa-collaboration-lobby-push-owner-notice)
                       (lambda () (cl-incf pushes))))
              (should
               (eq 'crashed
                   (catch 'crash
                     (cl-letf (((symbol-function 'niwa-workspace-schedule--commit)
                                (lambda (target operations)
                                  (let ((hold-write (and (memq stage '(paused settled delete))
                                                         (eq 'sync-file-and-directories
                                                             (plist-get (nth 3 operations) :op)))))
                                    (prog1 (funcall commit target
                                                    (if (and hold-write (eq stage 'paused))
                                                        (butlast operations) operations))
                                      (when hold-write (throw 'crash 'crashed))))))
                               ((symbol-function 'niwa-notice-store-add)
                                (lambda (&rest args)
                                  (prog1 (apply add args)
                                    (when (eq stage 'published) (throw 'crash 'crashed))))))
                       (niwa-workspace-schedule--account workspace run 'failed nil
                                                         "Budget exhausted" 'limit-reached)))))
              (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status)))
              (should (eq (unless (eq stage 'paused) 'failed)
                          (plist-get (car (niwa-workspace-schedule-runs workspace id)) :outcome)))
              (should (= (if (eq stage 'published) 1 0) pushes))
              (when (eq stage 'delete) (niwa-workspace-schedule-delete workspace id))
              (restart)
              (dotimes (_ 2) (niwa-workspace-schedule-restore))
              (let* ((notices (niwa-notice-store-list owner-root))
                     (causes (plist-get (car notices) :causes))
                     (job (niwa-workspace-schedule-get workspace id)))
                (should (= 1 pushes (length notices) (length causes)))
                (should (string-search "Budget exhausted" (plist-get (car causes) :text)))
                (should (eq (unless (eq stage 'delete) 'paused) (plist-get job :status)))
                (should-not (plist-get job :timed-hold-outbox)))
              (setq now (+ now 3600))
              (niwa-schedule-run-due)
              (should (= 1 (length submitted))))))))))

(niwa-deftest niwa-workspace-schedule-set-paused ()
  ,test
  (test)
  :doc "event assignments pause, survive restore, resume without a due time, and expire"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((mandate '(:source "github" :repositories ["octo/project"]
                              :kinds ["pr_opened"] :senders ["dependabot"]))
           (active (niwa-workspace-schedule-test--create workspace :when nil :event mandate))
           (expiring (niwa-workspace-schedule-test--create workspace :when nil :event mandate :expires "2h"))
           (timed (niwa-workspace-schedule-test--create workspace :when "1h"))
           (active-id (plist-get active :id))
           (expiring-id (plist-get expiring :id)))
      (niwa-workspace-schedule-set-paused workspace expiring-id t)
      (restart)
      (niwa-workspace-schedule-restore)
      (should (eq 'active (plist-get (niwa-workspace-schedule-get workspace active-id) :status)))
      (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace expiring-id) :status)))
      (should-not (plist-member (niwa-workspace-schedule-set-paused workspace expiring-id nil) :due))
      (niwa-workspace-schedule-set-paused workspace expiring-id t)
      (setq now (plist-get timed :due))
      (niwa-schedule-run-due)
      (should (= 1 (length submitted)))
      (should (eq 'finished (plist-get (niwa-workspace-schedule-get workspace (plist-get timed :id)) :status)))
      (setq now (plist-get expiring :expires-at))
      (niwa-schedule-run-due)
      (should (eq 'expired (plist-get (niwa-workspace-schedule-get workspace expiring-id) :status)))
      (should-error (niwa-workspace-schedule-set-paused workspace expiring-id nil) :type 'user-error)
      (should-not (niwa-workspace-schedule-runs workspace expiring-id))
      (should-not (niwa-workspace-schedule-runs workspace active-id))
      (should (= 1 (length submitted)))
      (should-not niwa-schedule--timer)
      (niwa-workspace-schedule-delete workspace expiring-id)
      (should-not (niwa-workspace-schedule-get workspace expiring-id))))

  :doc "resume after a zone change realigns cron only"
  (niwa-workspace-schedule-test--with-workspace
    (let ((process-environment (copy-sequence process-environment)))
      (setq now (time-convert (encode-time '(0 0 0 1 12 2026 nil nil t)) 'integer))
      (setenv "TZ" "America/New_York")
      (let* ((cron (niwa-workspace-schedule-test--create workspace :when "0 12 * * *"))
             (once (niwa-workspace-schedule-test--create workspace :when "10h"))
             (interval (niwa-workspace-schedule-test--create workspace :when "every 12h")))
        (dolist (job (list cron once interval))
          (niwa-workspace-schedule-set-paused workspace (plist-get job :id) t))
        (restart)
        (setenv "TZ" "Europe/Berlin")
        (niwa-schedule-restore)
        (dolist (job (list cron once interval))
          (let* ((id (plist-get job :id))
                 (resumed (niwa-workspace-schedule-set-paused workspace id nil))
                 (due (plist-get resumed :due)))
            (should (eq 'active (plist-get resumed :status)))
            (should (= due (plist-get (niwa-workspace-schedule-get workspace id) :due)))
            (if (eq job cron)
                (should (equal "2026-12-01 11:00" (format-time-string "%F %R" due t)))
              (should (= (plist-get job :due) due)))))))))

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
        (should (equal "Triage new GitHub issues; Notify only release blockers." prompt))
        (should (eq 'workspace-schedule (plist-get trigger :turn-trigger)))
        (should (eq (buffer-local-value 'niwa-workspace-schedule-run buffer)
                    (plist-get trigger :workspace-schedule-run)))
        (should (equal niwa-workspace-schedule-test--policy policy))
        (let ((session (buffer-local-value 'niwa--session buffer)))
          (should (niwa-session-source-text-p session))
          (should (niwa-session-source-text-unattended-p session))
          (let ((denied (file-name-concat root "host-private")))
            (with-temp-file denied (insert "not for the scheduled run"))
            (with-current-buffer buffer
              (let ((err (should-error (niwa-tool-fs-read--file (list :file_path denied) #'ignore))))
                (should (string-search "Restricted read boundary" (error-message-string err))))))
          (should (equal "Triage 2026-11-23 07:00" (niwa-session-name session)))
          (should (eq 'niwa-implement (niwa-session-preset-name session)))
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
    (let* ((policy '(:model-provider "ws-test:ws-model" :reasoning-effort high
                                     :permission-mode edits))
           (schedule (niwa-workspace-schedule-test--create
                      workspace :when "30m" :policy policy))
           (global-model (default-value 'gptel-model))
           (global-mode (default-value 'niwa-permission-mode)))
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
      (should (eq global-model (default-value 'gptel-model)))
      (should (eq global-mode (default-value 'niwa-permission-mode)))))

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
        ;; A paused legacy schedule can be resumed without a startup restore.
        (niwa-workspace-schedule-set-paused workspace id t)
        (niwa-workspace-schedule-update workspace id
                                        (lambda (job) (cl-remf job :last-claimed-at) job))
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
                       :preset 'niwa-implement :overlap 'skip
                       :policy niwa-workspace-schedule-test--policy)))
      (should-not (niwa-workspace-schedule-entry-p entry))
      (should (niwa-workspace-schedule-entry-p (plist-put (copy-sequence entry)
                                                             :id "s-abcdef"))))))

(niwa-deftest niwa-workspace-schedule--turn-settled ()
  ,test
  (test)
  :doc "a run's first settled root request reports the run once, then Notify is the session's own"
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
        (with-current-buffer buffer (should (niwa-workspace-schedule-active-run)))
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
        (with-current-buffer buffer (should-not (niwa-workspace-schedule-active-run))))))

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
  :doc "only an emitted Notify during the scheduled turn marks the run"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((job (niwa-workspace-schedule-test--create workspace :when "every 20m"))
           (id (plist-get job :id)) notices
           (niwa-notify-function (lambda (kind _details) (push kind notices))))
      (cl-flet ((call (fsm)
                  (let ((niwa--current-request
                         (niwa-request--create :session niwa--session :fsm fsm :origin "/root"))
                        answer)
                    (niwa-pipeline-run-tool-outcome
                     (niwa-tool-for-call "Notify") (lambda (value) (setq answer value))
                     '(:text "CI red") (list :engine fsm :projection 'provider))
                    (niwa-test--await 3 "Notify did not answer" answer)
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

(niwa-deftest niwa-workspace-schedule-propose/event-repositories ()
  ,test
  (test)
  :doc "event repositories use the same OWNER/REPO grammar as the gateway"
  (niwa-workspace-schedule-test--with-workspace
    (let ((mandate '(:source "github" :kinds ["pr_opened"] :senders ["dependabot"])))
      ;; Keep the examples in sync with gateway/testdata/contract/repositories.json.
      (dolist (repo '("FrauH0lle/niwa.el" "owner-2/.github" "A/Name_1" "owner/repo-"))
        (ert-info (repo)
          (let ((entry (niwa-workspace-schedule-test--create
                        workspace :when nil
                        :event (plist-put (copy-sequence mandate) :repositories (vector repo)))))
            (should (equal (vector repo) (plist-get (plist-get entry :event) :repositories))))))
      (dolist (repo '("owner/." "owner/.." "-owner/repo" "owner_2/repo" "owner/" "/repo"
                      "owner/repo/extra" "owner/répo" "owner/repo\n" "https://github.com/owner/repo"))
        (ert-info (repo)
          (should-error (niwa-workspace-schedule-test--create
                         workspace :when nil
                         :event (plist-put (copy-sequence mandate) :repositories (vector repo)))
                        :type 'user-error))))))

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

  :doc "a zone change realigns future cron only and fires overdue cron once"
  (niwa-workspace-schedule-test--with-workspace
    (let ((process-environment (copy-sequence process-environment)))
      (setq now (time-convert (encode-time '(0 0 0 1 12 2026 nil nil t)) 'integer))
      (setenv "TZ" "America/New_York")
      (let* ((future (niwa-workspace-schedule-test--create workspace :when "0 12 * * *"))
             (past (niwa-workspace-schedule-test--create workspace :when "0 1 * * *"))
             (once (niwa-workspace-schedule-test--create workspace :when "10h"))
             (every (niwa-workspace-schedule-test--create workspace :when "every 12h"))
             (expiring (niwa-workspace-schedule-test--create workspace :when "0 7 * * *" :expires "13h"))
             (past-due (plist-get past :due)))
        (setq now (1+ past-due))
        (restart)
        (setenv "TZ" "Europe/Berlin")
        (niwa-schedule-restore)
        (cl-flet ((due (job)
                    (plist-get (niwa-workspace-schedule-get workspace (plist-get job :id)) :due)))
          (should (equal "2026-12-01 11:00" (format-time-string "%F %R" (due future) t)))
          (should (= past-due (due past)))
          (should (= (plist-get once :due) (due once)))
          (should (= (plist-get every :due) (due every)))
          (should (eq 'expired (plist-get (niwa-workspace-schedule-get workspace (plist-get expiring :id)) :status)))
          (niwa-schedule-run-due)
          (niwa-schedule-run-due)
          (should (= 1 (length submitted)))
          (should (equal (list past-due)
                         (mapcar (lambda (run) (plist-get run :scheduled-at))
                                 (niwa-workspace-schedule-runs workspace (plist-get past :id)))))
          (should (equal "2026-12-02 01:00" (format-time-string "%F %R" (due past))))))))

  :doc "an active schedule fires after a restart and stale index entries are dropped"
  (niwa-workspace-schedule-test--with-workspace
    (let* ((schedule (niwa-workspace-schedule-test--create workspace :when "30m"))
           (index (niwa-schedule-workspace-index-directory))
           (missing (file-name-concat root "missing"))
           (gone (niwa-workspace-schedule--index-file missing)))
      (with-temp-file gone (prin1 missing (current-buffer)))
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

(niwa-deftest niwa-workspace-schedule-runs-pre-admission-failure (:quiet t)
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

(niwa-deftest niwa-workspace-schedule-runs-pre-admission-abort (:quiet t)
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
