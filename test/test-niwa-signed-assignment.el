;;; test-niwa-signed-assignment.el --- Signed assignment broker integration -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the owner's card and the persisted schedule against a real broker.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-cockpit)
(require 'niwa-collaboration-host)
(require 'niwa-collaboration-transport)
(require 'niwa-dispatch)
(require 'niwa-dispatcher)
(require 'niwa-dispatcher-support)
(require 'niwa-models)
(require 'niwa-notice-actions)
(require 'niwa-notice-store)
(require 'niwa-propose-broker)
(require 'niwa-schedules-list)
(require 'niwa-signed-assignment)
(require 'niwa-workspace-schedule)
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

(defun niwa-signed-assignment-test--with-fixture (mode exercise)
  "Start the real broker in MODE and call EXERCISE with its process."
  (unless (and (executable-find "go") (executable-find "curl"))
    (ert-skip "Go and curl are required for the broker fixture"))
  (let* ((default-directory niwa-signed-assignment-test--gateway)
         (process-environment (append '("GOTOOLCHAIN=local" "GOPROXY=https://proxy.golang.org")
                                      process-environment))
         (binary (make-temp-file "signed-assignment-"))
         (output (generate-new-buffer " *signed-assignment fixture*")) process)
    (setenv "NIWA_TEST_SIGNED_ASSIGNMENT_FIXTURE" mode)
    (unwind-protect
        (progn
          (unless (eq 0 (call-process "go" nil (list output t) nil "test" "-modcacherw" "-c" "-o" binary))
            (ert-fail (with-current-buffer output (buffer-string))))
          (setq process (make-process :name "signed-assignment-fixture" :buffer output
                                      :command (list binary "-test.run=^TestSignedAssignmentERTFixture$" "-test.timeout=90s")
                                      :connection-type 'pipe :noquery t :sentinel #'ignore))
          (funcall exercise process)
          (process-send-eof process)
          (niwa-signed-assignment-test--await process (lambda () (not (process-live-p process))))
          (should (= (process-exit-status process) 0)))
      (when (process-live-p process) (process-send-eof process) (accept-process-output process 1))
      (when (process-live-p process) (delete-process process))
      (kill-buffer output)
      (delete-file binary))))

(niwa-deftest niwa-signed-assignment-offer
  (:doc "A signed card gates launches, lost admission pauses once, and owner controls reach the broker" :quiet t)
  (niwa-signed-assignment-test--with-fixture
   "1" (lambda (process)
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
                 (niwa-workspace-schedule-owner-author-ids '(("github" . "42")))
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
                                                        :kinds ["pr_opened"]
                                                        :senders ["dependabot" "49699333" "owner" "43"]
                                                        :ceiling "report"))))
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
              (let ((raw (plist-get (niwa-signed-assignment-test--await
                                     process (lambda () (car frames))) :payload)))
                (should-not (gethash "standing" (json-parse-string raw))))
              (setq frames nil)
              (niwa-signed-assignment-offer workspace initial scope t)
              (let* ((raw (plist-get (niwa-signed-assignment-test--await
                                      process (lambda () (car frames))) :payload))
                     (standing (gethash "standing" (json-parse-string raw))))
                (should (hash-table-p standing))
                (should-not (gethash "dailyCap" standing)))
              (setq frames nil)
              (let ((choices (list "apply" repo "squash"))
                    (inputs (list "main" "octocat" "2")))
                (cl-letf (((symbol-function 'niwa-cockpit-surface-selected) (lambda () initial))
                          ((symbol-function 'niwa-cockpit-context-workspace) (lambda () workspace))
                          ((symbol-function 'completing-read) (lambda (&rest _) (pop choices)))
                          ((symbol-function 'read-string) (lambda (&rest _) (pop inputs)))
                          ((symbol-function 'read-number) (lambda (&rest _) 17))
                          ((symbol-function 'yes-or-no-p) (lambda (_) t)))
                  (call-interactively #'niwa-schedules-list-sign-mandate)))
              (let* ((card (niwa-signed-assignment-test--await process (lambda () (car frames))))
                     (raw (plist-get card :payload))
                     (standing (gethash "standing" (json-parse-string raw))))
                (should (equal (plist-get card :t) "owner-approval"))
                (should (equal (niwa-signed-assignment-binding raw)
                               '("github" "github" "https://github.com")))
                (should (= (gethash "format" (json-parse-string raw)) 2))
                (should (equal (gethash "kinds" standing) ["pr_opened"]))
                (should (equal (gethash "authors" standing) [49699333 42 43]))
                (should (= (gethash "dailyCap" standing) 2))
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
              (should-error (niwa-signed-assignment-control signed "mandate-resume") :type 'user-error))))))

(defun niwa-signed-assignment-test--sign (process raw fixture)
  "Have PROCESS sign RAW and submit it as the owner enrolled in FIXTURE."
  (process-send-string process (concat raw "\n"))
  (niwa-collaboration-host--dispatch
   niwa-collaboration-host--room 1
   (list :t "owner-device" :reqId 1
         :request (list :action "submit-sign" :payload raw :signer (gethash "signer" fixture)
                        :proof (niwa-signed-assignment-test--read process)))))

(defun niwa-signed-assignment-test--act (root action)
  "Activate owner ACTION from ROOT's actual pending notice."
  (cl-loop for notice in (niwa-notice-store-list root)
           thereis (cl-loop for cause in (plist-get notice :causes)
                            when (memq action (niwa-notice-cause-actions cause notice))
                            do (niwa-notice-act action root (plist-get notice :id)
                                                (plist-get cause :key) #'ignore #'ignore)
                            and return t)))

(niwa-deftest niwa-signed-assignment-dispatch
  (:doc "Dispatch waits for proof, creates a run and recovers a hold without replay" :quiet t)
  (niwa-signed-assignment-test--with-fixture
   "dispatch"
   (lambda (process)
     (let* ((fixture (niwa-signed-assignment-test--read process 60))
            (niwa-dispatcher-inbox-directory (gethash "inbox" fixture))
            (niwa-collaboration-relay-url "wss://viewer.example")
            (guests (make-hash-table))
            (niwa-collaboration-host--room
             (list :transport 'test :guests guests :signed-card nil :forge-approvals (make-hash-table :test #'equal)))
            (root (file-name-as-directory (make-temp-file "assignment-dispatch-" t)))
            (id "s-111111") (repo "owner/project") (thread "github:owner/project/issues/42")
            (scope (list :repository repo :thread thread :operation "dispatch"
                         :workflows (json-parse-string
                                     "[{\"workflow\":\"deploy.yml\",\"ref\":\"main\",\"refKind\":\"branch\",\"refMode\":\"evolving\",\"inputs\":{\"target\":[\"test\",\"production\"]}}]")))
            (expiry (+ (niwa-schedule-now) 3600)) workspace initial signed frames)
       (setenv "NIWA_OWNER_DEVICE_SOCKET" (gethash "socket" fixture))
       (puthash 1 '(:owner t) guests)
       (unwind-protect
           (progn
             (make-directory (file-name-concat root ".git"))
             (setq workspace (niwa-workspace-schedule-workspace root)
                   initial (niwa-workspace-schedule-create
                            workspace (list :id id :name "Operate" :prompt "Deploy when requested" :created-at 1
                                            :status 'active :expires-at expiry :preset 'niwa-implement :overlap 'skip
                                            :policy '(:model-provider "test:model" :reasoning-effort nil :permission-mode full-auto)
                                            :event (list :source "github" :repositories (vector repo)
                                                         :kinds ["comment"] :senders ["1"]
                                                         :handle "@niwa" :ceiling "report"))))
             (cl-letf (((symbol-function 'niwa-model-resolve-provider) (lambda (&rest _) '(:backend test)))
                       ((symbol-function 'niwa-dispatcher-validate-backend) (lambda (_) 'test))
                       ((symbol-function 'niwa-dispatcher--require-isolation) #'ignore)
                       ((symbol-function 'niwa-dispatcher--require-covered-preset) #'ignore)
                       ((symbol-function 'niwa-collaboration--transport-send)
                        (lambda (_transport peer frame) (should (= peer 1)) (push frame frames))))
               (with-file-modes #o600
                 (with-temp-file (gethash "admission" fixture)
                   (insert "{\"build\":\"e07-fixture\",\"viewer_origin\":\"https://viewer.example\",\"device\":\"phone\",\"browser\":\"test\",\"result\":\"pass\"}")))
               (niwa-signed-assignment-offer workspace initial scope)
               (niwa-signed-assignment-test--sign
                process (plist-get (niwa-signed-assignment-test--await process (lambda () (car frames))) :payload)
                fixture)
               (niwa-signed-assignment-test--await
                process (lambda () (setq signed (niwa-workspace-schedule-get workspace id))
                          (plist-get signed :signed-mandate)))
               (niwa-signed-assignment-check signed)
               (process-send-string process "mode no-marker\n")
               (niwa-signed-assignment-test--read process)
               (let ((failure (should-error (niwa-signed-assignment-check signed) :type 'user-error)))
                 (should (string-search "niwa_op in run-name" (error-message-string failure))))
               (with-temp-buffer
                 (setq-local niwa--session (niwa-session--create :workspace workspace :session-id "s-222222"))
                 (should-error (niwa-dispatch-request thread "deploy.yml" "main" "branch"
                                                      [(:name "target" :value "other")])
                               :type 'user-error)
                 (dolist (mode '("id" "unknown"))
                   (setf (niwa-session-session-id niwa--session) (if (equal mode "id") "s-222222" "s-333333"))
                   (when (equal mode "unknown")
                     (setq-local niwa-workspace-schedule--run-active t
                                 niwa-workspace-schedule-run
                                 (list :thread thread :session-id "s-333333" :signed-dispatch t
                                       :assignment (cons (niwa-workspace-root workspace) id)))
                     (let ((prompt (niwa-dispatch-install-run-tool signed "Deploy when requested")))
                       (should (string-search "deploy.yml" prompt))
                       (should (memq (niwa-tool-gptel-tool (niwa-tool-ensure "Dispatch")) gptel-tools)))
                     (should-error (niwa-dispatch-request "github:owner/project/issues/43" "deploy.yml"
                                                          "main" "branch" [(:name "target" :value "test")])
                                   :type 'user-error))
                   (process-send-string process (concat "mode " mode "\n"))
                   (niwa-signed-assignment-test--read process)
                   (setq frames nil)
                   (funcall (niwa-tool-handler (niwa-tool-ensure "Dispatch"))
                            (list :thread thread :workflow "deploy.yml" :ref "main" :ref-kind "branch"
                                  :inputs [(:name "target" :value "test")]))
                   (should (niwa-signed-assignment-test--act root 'forge-approve))
                   (let ((card (niwa-signed-assignment-test--await
                                process (lambda () (cl-find "owner-approval" frames :test #'equal
                                                             :key (lambda (frame) (plist-get frame :t)))))))
                     (should (equal (plist-get card :t) "owner-approval"))
                     (process-send-string process "writes\n")
                     (should (= (niwa-signed-assignment-test--read process) (if (equal mode "id") 0 1)))
                     (niwa-signed-assignment-test--sign process (plist-get card :payload) fixture)
                     (let ((ack (niwa-signed-assignment-test--await
                                 process (lambda () (cl-find 1 frames :key (lambda (frame) (plist-get frame :reqId)))))))
                       (should (eq t (plist-get ack :ok)))))
                   (niwa-signed-assignment-test--await
                    process (lambda () (cl-find (if (equal mode "id") "done" "outcome_unknown")
                                               (niwa-dispatch-receipts signed) :test #'equal
                                               :key (lambda (receipt) (gethash "outcome" receipt))))))
                 (let ((receipt (cl-find "done" (niwa-dispatch-receipts signed) :test #'equal
                                         :key (lambda (record) (gethash "outcome" record)))))
                   (should (equal "Workflow run created (run 101)" (niwa-dispatch-receipt-text receipt))))
                 (niwa-signed-assignment-test--await
                  process (lambda () (niwa-signed-assignment-test--act root 'forge-close)))
                 (niwa-signed-assignment-test--await
                  process (lambda () (cl-find "closed" (niwa-dispatch-receipts signed) :test #'equal
                                              :key (lambda (receipt) (gethash "outcome" receipt)))))
                 (process-send-string process "writes\n")
                 (should (= 2 (niwa-signed-assignment-test--read process))))))
         (delete-directory root t)
         ;; The removed schedule store must also disappear from the live scheduler.
         (when workspace (niwa-workspace-schedule--refresh workspace)))))))

(niwa-deftest niwa-signed-assignment-gitlab-card
  (:doc "a GitLab card signs its instance binding after the gateway checks the apply token"
   :before-each (make-directory "project/.git" t))
  (let* ((root (expand-file-name "project/"))
         (workspace (niwa-workspace-schedule-workspace root))
         (niwa-forge-instances '(("lab" :kind gitlab :base-url "https://lab.example.test/gitlab")))
         (binding '("lab" "gitlab" "https://lab.example.test/gitlab"))
         (thread "lab:team/project/merge_requests/7")
         (schedule (list :id "s-111111" :status 'active :expires-at (+ (niwa-schedule-now) 3600)
                         :event (list :source "lab" :repositories ["team/project"] :kinds ["pr_opened"]
                                      :senders ["555"] :ceiling "report")))
         (scope (list :repository "team/project" :thread thread :operation "merge" :base "main"
                      :method "squash" :authors ["555"]))
         (check (let ((data (make-hash-table :test #'equal)))
                  (puthash "ok" t data) (puthash "token_id" 91 data) (puthash "token_expires_at" "2027-01-01" data)
                  data))
         offered reports read)
    (cl-letf (((symbol-function 'niwa-workspace-schedule-get) (lambda (&rest _) schedule))
              ((symbol-function 'niwa-workspace-schedule-event-binding) (lambda (_) binding))
              ((symbol-function 'niwa-dispatcher-forge-binding-problem) #'ignore)
              ((symbol-function 'niwa-signed-assignment--check-advertisement) #'ignore)
              ((symbol-function 'niwa-collaboration-host-mandate-call) #'ignore)
              ((symbol-function 'niwa-dispatcher-require-assignment-support) #'ignore)
              ((symbol-function 'niwa-propose-broker-apply-check)
               (lambda (instance repository) (push (list instance repository) read) check))
              ((symbol-function 'niwa-dispatcher-report-forge-expiry)
               (lambda (&rest args) (push args reports)))
              ((symbol-function 'niwa-collaboration-host-offer-mandate)
               (lambda (payload _signed) (push payload offered) t)))
      ;; A GitHub thread on a GitLab assignment is refused before any gateway read.
      (should-error (niwa-signed-assignment-offer workspace schedule
                                                  (plist-put (copy-sequence scope) :thread "github:team/project/pull/7"))
                    :type 'user-error)
      (should-not read)
      (let* ((bad-repo "team//project")
             (bad-schedule (copy-tree schedule))
             (bad-scope (list :repository bad-repo :thread "lab:team//project/merge_requests/7" :operation "merge")))
        (setf (plist-get (plist-get bad-schedule :event) :repositories) (vector bad-repo))
        (cl-letf (((symbol-function 'niwa-workspace-schedule-get) (lambda (&rest _) bad-schedule)))
          (should-error (niwa-signed-assignment-offer workspace bad-schedule bad-scope) :type 'user-error)))
      (should-not read)
      (niwa-signed-assignment-offer workspace schedule scope)
      (should (equal (car read) '("lab" "team/project")))
      (should (equal (car reports) (list binding "apply" "91" "2027-01-01" nil)))
      (let ((payload (car offered)))
        (should (eql (plist-get payload :format) 2))
        (should (equal (plist-get payload :binding)
                       '(:name "lab" :kind "gitlab" :baseUrl "https://lab.example.test/gitlab")))
        (should (equal (niwa-signed-assignment-binding (json-serialize (plist-put (copy-sequence payload) :kind "mandate")))
                       binding)))
      ;; The gateway's refusal and its one fix reach the owner; nothing is offered.
      (puthash "ok" :false check)
      (puthash "fix" "Protect the target branch in the project's repository settings." check)
      (setq offered nil)
      (should (string-search "Protect the target branch"
                             (cadr (should-error (niwa-signed-assignment-offer workspace schedule scope)
                                                 :type 'user-error))))
      (should-not offered)
      ;; The card asks GitLab's questions and builds the instance's thread key.
      (let ((choices (list "apply" "team/project" "squash")) (inputs (list "main" "555")) card)
        (cl-letf (((symbol-function 'niwa-cockpit-surface-selected) (lambda () schedule))
                  ((symbol-function 'niwa-cockpit-context-workspace) (lambda () workspace))
                  ((symbol-function 'completing-read)
                   (lambda (prompt collection &rest _)
                     (when (string-prefix-p "Merge method" prompt) (should (equal collection '("merge" "squash"))))
                     (pop choices)))
                  ((symbol-function 'read-string) (lambda (&rest _) (pop inputs)))
                  ((symbol-function 'read-number) (lambda (prompt &rest _) (should (string-search "Merge request" prompt)) 7))
                  ((symbol-function 'yes-or-no-p) #'ignore)
                  ((symbol-function 'niwa-signed-assignment-offer) (lambda (_workspace _job scope &rest _) (setq card scope))))
          (call-interactively #'niwa-schedules-list-sign-mandate))
        (should (equal (plist-get card :thread) thread))
        (should (equal (plist-get card :authors) ["555"]))))
    ;; The broker read targets the instance's apply credential, not its propose credential.
    (let (sent)
      (cl-letf (((symbol-function 'niwa-propose-broker--socket)
                 (lambda (instance field) (should (equal (list instance field) '("lab" "apply_instances"))) "/run/forge.sock"))
                ((symbol-function 'niwa-propose-broker--request)
                 (lambda (_socket _method path payload) (setq sent (cons path payload)) '(200 . :not-a-table))))
        (should-not (niwa-propose-broker-apply-check "lab" "team/project")))
      (should (equal sent '("/v1/forge/read" :schema 1 :kind "apply_check" :instance "lab" :repository "team/project"))))
    ;; Bindings are checked against their thread's instance; legacy mandates stay GitHub's.
    (dolist (payload (list (concat "{\"kind\":\"mandate\",\"format\":2,\"binding\":{\"name\":\"lab\",\"kind\":\"gitlab\","
                                   "\"baseUrl\":\"https://lab.example.test/gitlab\"},\"thread\":\"other:team/project/merge_requests/7\"}")
                           (concat "{\"kind\":\"mandate\",\"format\":2,\"binding\":{\"name\":\"github.com\",\"kind\":\"gitlab\","
                                   "\"baseUrl\":\"https://lab.example.test/gitlab\"},\"thread\":\"github.com:team/project/merge_requests/7\"}")
                           "{\"kind\":\"mandate\",\"thread\":\"lab:team/project/merge_requests/7\"}"))
      (should-error (niwa-signed-assignment-binding payload) :type 'user-error))
    (should (equal (niwa-signed-assignment-binding "{\"kind\":\"mandate\",\"thread\":\"github:o/p/pull/1\"}")
                   niwa-forge-github-binding))))

;;; test-niwa-signed-assignment.el ends here
