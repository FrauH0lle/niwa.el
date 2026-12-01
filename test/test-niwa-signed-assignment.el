;;; test-niwa-signed-assignment.el --- Signed assignment broker integration -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the owner's card and the persisted schedule against a real broker.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-collaboration-transport)
(require 'niwa-dispatcher)
(require 'niwa-dispatcher-support)
(require 'niwa-models)
(require 'niwa-notice-store)
(require 'niwa-signed-assignment)
(require 'niwa-workspace-schedule-runs)

(defconst niwa-signed-assignment-test--gateway
  (expand-file-name "../gateway/" (file-name-directory (or load-file-name buffer-file-name))))

(defun niwa-signed-assignment-test--await (process predicate &optional seconds)
  "Wait up to SECONDS for PREDICATE while fixture PROCESS is alive."
  (let ((deadline (+ (float-time) (or seconds 5))) value)
    (while (and (not (setq value (funcall predicate)))
                (process-live-p process) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (unless value
      (ert-fail (list "Timed out waiting for signed-assignment fixture"
                      (with-current-buffer (process-buffer process) (buffer-string)))))
    value))

(defun niwa-signed-assignment-test--read (process &optional seconds)
  "Read the next fixture response from PROCESS, waiting up to SECONDS."
  (niwa-signed-assignment-test--await
   process (lambda ()
             (with-current-buffer (process-buffer process)
               (goto-char (point-min))
               (when (re-search-forward "^fixture \\(.*\\)\n" nil t)
                 (prog1 (json-parse-string (match-string 1))
                   (delete-region (point-min) (point))))))
   seconds))
(niwa-deftest niwa-signed-assignment-offer
  (:doc "A signed card gates launches, lost admission pauses once, and owner controls reach the broker" :quiet t)
  (let* ((default-directory niwa-signed-assignment-test--gateway)
         (process-environment (append '("GOTOOLCHAIN=local" "GOPROXY=off") process-environment))
         (binary (progn (skip-unless (and (executable-find "go") (executable-find "curl")))
                        (make-temp-file "signed-assignment-")))
         (output (generate-new-buffer " *signed-assignment fixture*")) process)
    (setenv "NIWA_TEST_SIGNED_ASSIGNMENT_FIXTURE" "1")
    (unwind-protect
        (progn
          (unless (eq 0 (call-process "go" nil (list output t) nil "test" "-c" "-o" binary))
            (ert-fail (with-current-buffer output (buffer-string))))
          (setq process (make-process :name "signed-assignment-fixture" :buffer output
                                      :command (list binary "-test.run=^TestSignedAssignmentERTFixture$" "-test.timeout=90s")
                                      :connection-type 'pipe :noquery t :sentinel #'ignore))
          (let* ((fixture (niwa-signed-assignment-test--read process 60))
                 (niwa-dispatcher-inbox-directory (gethash "inbox" fixture))
                 (admission (gethash "admission" fixture))
                 (niwa-collaboration-relay-url "wss://viewer.example")
                 (guests (make-hash-table))
                 (niwa-collaboration-host--room (list :transport 'test :guests guests :signed-card nil))
                 (root (make-temp-file "assignment-" t))
                 (id "s-111111") (repo "owner/project") (thread "github:owner/project/pull/17")
                 (scope (list :repository repo :thread thread :operation "merge" :base "main"
                              :method "squash" :authors ["octocat"]))
                 (expiry (+ (niwa-schedule-now) 3600)) workspace initial signed frames)
            (setenv "NIWA_OWNER_DEVICE_SOCKET" (gethash "socket" fixture))
            (puthash 1 '(:owner t) guests)
            (make-directory (file-name-concat root ".git"))
            (setq workspace (niwa-workspace-schedule-workspace root)
                  initial (niwa-workspace-schedule-create
                           workspace (list :id id :name "Weekly" :prompt "Report findings" :created-at 1
                                           :status 'active :expires-at expiry :preset 'niwa-implement :overlap 'skip
                                           :policy '(:model-provider "test:model" :reasoning-effort nil :permission-mode full-auto)
                                           :event (list :source "github" :repositories (vector repo)
                                                        :kinds ["pr_opened"] :senders ["dependabot"] :ceiling "report"))))
            (cl-letf (((symbol-function 'niwa-model-resolve-provider) (lambda (&rest _) '(:backend test)))
                      ((symbol-function 'niwa-dispatcher-validate-backend) (lambda (_) 'test))
                      ((symbol-function 'niwa-dispatcher--require-isolation) #'ignore)
                      ((symbol-function 'niwa-dispatcher--require-covered-preset) #'ignore)
                      ((symbol-function 'niwa-collaboration--transport-send)
                       (lambda (_transport peer frame) (should (= peer 1)) (push frame frames))))
              (should-error (niwa-signed-assignment-offer workspace initial scope) :type 'user-error)
              (should-not frames)
              (with-file-modes #o600
                (with-temp-file admission
                  (insert "{\"build\":\"e07-fixture\",\"viewer_origin\":\"https://viewer.example\",\"device\":\"phone\",\"browser\":\"test\",\"result\":\"pass\"}")))
              (let ((heartbeat (file-name-concat niwa-dispatcher-inbox-directory "gateway.json")))
                (set-file-times heartbeat (time-subtract nil 300))
                (let ((err (should-error (niwa-signed-assignment-offer workspace initial scope)
                                         :type 'user-error)))
                  (should (string-search "heartbeat missing, invalid or stale" (error-message-string err))))
                (set-file-times heartbeat))
              (niwa-signed-assignment-offer workspace initial scope)
              (let* ((card (niwa-signed-assignment-test--await process (lambda () (car frames))))
                     (raw (plist-get card :payload)))
                (should (equal (plist-get card :t) "owner-approval"))
                (should (equal initial (niwa-workspace-schedule-get workspace id)))
                (process-send-string process (concat raw "\n"))
                (niwa-collaboration-host--dispatch
                 niwa-collaboration-host--room 1
                 (list :t "owner-device" :reqId 1
                       :request (list :action "submit-sign" :payload raw :signer (gethash "signer" fixture)
                                      :proof (niwa-signed-assignment-test--read process))))
                (let ((ack (niwa-signed-assignment-test--await
                            process (lambda () (and (eq (plist-get (car frames) :reqId) 1) (car frames))))))
                  (should (eq (plist-get ack :ok) t)))
                (setq signed (niwa-workspace-schedule-get workspace id))
                (should (equal (plist-get (plist-get signed :signed-mandate) :payload) raw)))
              (should (equal (plist-get (plist-get signed :event) :ceiling) "apply"))
              (should-not (niwa-dispatcher-check-launch workspace "github:owner/project/pull/18" signed))
              (should (niwa-dispatcher-check-launch workspace thread signed))
              (niwa-workspace-schedule-set-paused workspace id t)
              (should-error (niwa-signed-assignment-check signed) :type 'user-error)
              (niwa-workspace-schedule-set-paused workspace id nil)
              (should (niwa-dispatcher-check-launch workspace thread signed))
              (niwa-dispatcher-update-record thread (lambda (_) (list :version 1 :thread thread :state 'open)))
              (rename-file admission (concat admission ".bak"))
              (should-not (niwa-dispatcher-check-launch workspace thread signed))
              (should-not (niwa-dispatcher-check-launch workspace thread signed))
              (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status)))
              (should (= (length (niwa-notice-store-list root)) 1))
              (rename-file (concat admission ".bak") admission)
              (should-error (niwa-signed-assignment-check signed) :type 'user-error)
              (niwa-workspace-schedule-set-paused workspace id nil)
              (niwa-workspace-schedule-delete workspace id)
              (should-not (niwa-workspace-schedule-get workspace id))
              (should-error (niwa-signed-assignment-control signed "mandate-resume") :type 'user-error)))
          (process-send-eof process)
          (niwa-signed-assignment-test--await process (lambda () (not (process-live-p process))))
          (should (= (process-exit-status process) 0)))
      (when (process-live-p process) (process-send-eof process) (accept-process-output process 1))
      (when (process-live-p process) (delete-process process))
      (kill-buffer output))))

;;; test-niwa-signed-assignment.el ends here
