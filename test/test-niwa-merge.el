;;; test-niwa-merge.el --- Signed merge request checks -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise owner and run admission with durable files, and the complete host
;; path against the merge broker fixture when its environment is supplied.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
                           "helpers"))
(require 'niwa-collaboration)
(require 'niwa-collaboration-host)
(require 'niwa-collaboration-transport)
(require 'niwa-dispatch)
(require 'niwa-dispatcher)
(require 'niwa-forge-action)
(require 'niwa-merge)
(require 'niwa-model-grant)
(require 'niwa-signed-assignment)
(require 'niwa-workspace-schedule)

(defconst niwa-test-merge--thread "github:owner/project/pull/42")
(defconst niwa-test-merge--head "0123456789abcdef0123456789abcdef01234567")

(niwa-deftest niwa-merge-refuses-uncovered-owner-and-run
  (:doc "neither owner nor run can request an uncovered merge"
   :before-each (make-directory ".git"))
  (let ((workspace (niwa-workspace-schedule-workspace default-directory)))
    (with-temp-buffer
      (setq-local niwa--session (niwa-session--create :workspace workspace))
      (should-error (niwa-merge-request niwa-test-merge--thread niwa-test-merge--head "octocat")
                    :type 'user-error)
      (should-error (funcall (niwa-tool-handler (niwa-tool-ensure "Merge"))
                             (list :head niwa-test-merge--head :author "octocat"))
                    :type 'user-error))))

(niwa-deftest niwa-merge-standing
  (:doc "standing uses the claimed trigger, preserves results and only falls back on approval_required"
   :quiet t :before-each (make-directory "project/.git" t))
  (let* ((process-environment (copy-sequence process-environment))
         (root (expand-file-name "project/"))
         (workspace (niwa-workspace-schedule-workspace root))
         (niwa-dispatcher-inbox-directory (expand-file-name "inbox" root))
         (thread niwa-test-merge--thread)
         (assignment (cons root "s-a6c012"))
         (session-id "s-111111")
         (expiry (+ (niwa-schedule-now) 3600))
         (operation ,operation)
         (merge (eq operation 'merge))
         (schedule
          (list :id (cdr assignment) :status 'active :expires-at expiry
                :event (list :ceiling (if merge "apply" "operate"))
                :signed-mandate
                (list :thread thread :selector '(:mandateId "s-a6c012" :version 1) :payload
                      (json-serialize
                       (list :operation (symbol-name operation) :repository "owner/project" :thread thread
                             :authors ["octocat"] :method "merge" :base "main" :expiresAt expiry
                             :workflows (vector (list :workflow "deploy.yml" :ref "main" :refKind "branch"
                                                      :refMode "evolving" :inputs (make-hash-table)))
                             :mandateId "s-a6c012" :version 1
                             :standing '(:kinds ["pr_opened"] :authors [1]))))))
         (entry (json-parse-string
                 (format "{\"id\":\"gateway-entry\",\"kinds\":[\"pr_opened\"],\"author\":{\"id\":1},\"snapshot\":{\"head_sha\":\"%s\"}}"
                         niwa-test-merge--head)))
         (later (copy-hash-table entry))
         (notice (lambda () (car (niwa-notice-store-list root))))
         (cause (lambda () (car (plist-get (funcall notice) :causes))))
         request respond)
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (puthash "id" "not-in-claim" later)
    (niwa-dispatcher-update-record
     thread (lambda (_) (list :version 1 :thread thread :state 'open
                              :run (list :assignment assignment :session-id session-id :entries '("gateway-entry"))
                              :assignments (list (list assignment :waiting (list later entry))))))
    (cl-letf (((symbol-function 'niwa-workspace-schedule-get) (lambda (&rest _) schedule))
              ((symbol-function 'niwa-workspace-schedule-list) (lambda (&rest _) (list schedule)))
              ((symbol-function 'niwa-signed-assignment-check) #'ignore)
              ((symbol-function 'niwa-forge-action-call)
               (lambda (_kind payload reply) (setq request payload respond reply))))
      (with-temp-buffer
        (setq-local niwa--session (niwa-session--create :workspace workspace :session-id session-id
                                                       :source-text-unattended-p (not ,owner)))
        (unless ,owner
          (setq-local niwa-workspace-schedule--run-active t
                      niwa-workspace-schedule-run
                      (list :signed-merge t :signed-dispatch t :session-id session-id :schedule-id (cdr assignment)
                            :thread thread :assignment assignment)))
        (cond
         ((not merge) (niwa-dispatch-request thread "deploy.yml" "main" "branch" []))
         (,owner (niwa-merge-request thread niwa-test-merge--head "octocat"))
         (t (funcall (niwa-tool-handler (niwa-tool-ensure "Merge"))
                     (list :head niwa-test-merge--head :author "octocat")))))
      (if ,owner
          (should-not request)
        (should (equal "standing" (plist-get request :action)))
        (should (equal "gateway-entry" (plist-get request :inbox_entry_id)))
        (should (equal "s-a6c012" (plist-get request :mandate_id)))
        (should (= 1 (plist-get request :mandate_version)))
        (let ((intent (json-parse-string (plist-get request :payload) :object-type 'plist)))
          (should (equal (symbol-name operation) (plist-get intent :operation)))
          (should (< (plist-get intent :expiresAt) expiry)))
        (should-not (plist-get request :signer))
        (should-not (plist-get request :proof))
        (should (plist-get (plist-get (funcall cause) :action) :forge-reconcile))
        (should-not (string-search "gateway-entry" (prin1-to-string (funcall cause))))
        (funcall respond ,status ,body))
      (let ((found (funcall cause)))
        (should (equal ,text (plist-get found :text)))
        (should (eq ,approval (and (plist-get (plist-get found :action) :forge-approve) t)))
        (should (eq (or (and (string-search "approval requested" ,text) t) (equal ,text "Forge outcome unknown"))
                    (plist-get found :push)))
        (when (equal ,text "Forge outcome unknown")
          (let ((id (plist-get request :operation_id)))
            (niwa-notice-act 'forge-reconcile root (plist-get (funcall notice) :id)
                             (plist-get found :key) #'ignore #'ignore)
            (should (equal "reconcile" (plist-get request :action)))
            (should (equal id (plist-get request :operation_id)))
            (should-not (plist-get request :inbox_entry_id))
            (funcall respond 200 '(:outcome "observed"))
            (should (equal "Merge observed; not attributed to this approval" (plist-get (funcall cause) :text))))))))
  (operation owner status body text approval)
  'merge nil 200 '(:outcome "done") "Merged" nil
  'merge nil 200 '(:outcome "observed") "Merge observed; not attributed to this approval" nil
  'dispatch nil 200 '(:outcome "done" :run_id 42) "Workflow run created (42)" nil
  'merge nil 200 '(:outcome "waiting_review") "Waiting for review; a fresh approval is needed" t
  'merge nil 403 '(:error (:type "approval_required")) "Merge approval requested for github:owner/project/pull/42" t
  'merge nil 403 '(:error (:type "invalid_grant")) "Forge write not performed" nil
  'merge nil 500 '(:error (:type "approval_required")) "Forge outcome unknown" nil
  'merge t nil nil "Merge approval requested for github:owner/project/pull/42" t
  'dispatch t nil nil "Dispatch approval requested for github:owner/project/pull/42" t)

(defun niwa-test-merge--fixture (path &optional body)
  "Call the loopback test fixture's PATH with optional BODY."
  (with-temp-buffer
    (when body (insert body))
    (should (zerop (apply #'call-process-region (point-min) (point-max) "curl" t t nil
                          (append '("-q" "--silent" "--fail" "--max-time" "5" "--noproxy" "*")
                                  (when body '("--data-binary" "@-"))
                                  (list (concat (getenv "NIWA_E09_SIGNER_URL") path))))))
    (goto-char (point-min))
    (json-parse-buffer :object-type 'plist)))

(niwa-deftest niwa-merge-gitlab-requests
  (:doc "GitLab merge and pipeline requests repeat the signed binding, and their grant names the instance"
   :before-each (make-directory "project/.git" t))
  (let* ((root (expand-file-name "project/"))
         (workspace (niwa-workspace-schedule-workspace root))
         (niwa-forge-instances '(("lab" :kind gitlab :base-url "https://lab.example.test/gitlab")))
         (thread "lab:team/project/merge_requests/7")
         (repo "team/project")
         (binding '(:name "lab" :kind "gitlab" :baseUrl "https://lab.example.test/gitlab"))
         (expiry (+ (niwa-schedule-now) 3600))
         (mandate (lambda (operation ceiling &rest scope)
                    (list :id "s-a6c012" :status 'active :expires-at expiry :event (list :ceiling ceiling)
                          :signed-mandate
                          (list :thread thread :selector '(:mandateId "s-a6c012" :version 1)
                                :payload (json-serialize
                                          (append (list :kind "mandate" :format 2 :binding binding :operation operation
                                                        :repository repo :thread thread :expiresAt expiry
                                                        :mandateId "s-a6c012" :version 1)
                                                  scope))))))
         (schedules (list (funcall mandate "merge" "apply" :authors ["555"] :method "squash" :base "main")
                          (funcall mandate "dispatch" "operate"
                                   :workflows (vector (list :ref "main" :refKind "branch" :refMode "evolving"
                                                            :inputs '(:TARGET ["staging" "production"]))))))
         requested)
    (cl-letf (((symbol-function 'niwa-workspace-schedule-list) (lambda (&rest _) schedules))
              ((symbol-function 'niwa-signed-assignment-check) #'ignore)
              ((symbol-function 'niwa-forge-action-request)
               (lambda (kind _workspace _session payload &rest _) (push (cons kind payload) requested) nil)))
      (with-temp-buffer
        (setq-local niwa--session (niwa-session--create :workspace workspace :session-id "s-111111"))
        ;; A matching signed string still has to be a valid forge thread.
        (let ((valid-schedules schedules)
              (valid-thread thread)
              (valid-repo repo))
          (unwind-protect
              (progn
                (setq repo "team//project" thread "lab:team//project/merge_requests/7"
                      schedules (list (funcall mandate "merge" "apply" :authors ["555"] :method "squash" :base "main")))
                (should-error (niwa-merge-request thread niwa-test-merge--head "555") :type 'user-error)
                (should-not requested))
            (setq schedules valid-schedules thread valid-thread repo valid-repo)))
        ;; GitLab authors are numeric user IDs; a username is not covered.
        (should-error (niwa-merge-request thread niwa-test-merge--head "someone") :type 'user-error)
        (niwa-merge-request thread niwa-test-merge--head "555")
        (niwa-dispatch-request thread "" "main" "branch" [(:name "TARGET" :value "staging")])
        (should-error (niwa-dispatch-request thread "ci.yml" "main" "branch" [(:name "TARGET" :value "staging")])
                      :type 'user-error)))
    (pcase-let ((`((dispatch . ,pipeline) (merge . ,merge)) requested))
      (should (equal (plist-get merge :binding) binding))
      (should (eql (plist-get merge :format) 2))
      (should (eql (plist-get merge :pr) 7))
      (should (equal (plist-get merge :author) "555"))
      (let ((wire (json-parse-string (json-serialize pipeline))))
        (should (equal (gethash "kind" (gethash "binding" wire)) "gitlab"))
        (should (eql (gethash "format" wire) 2))
        (should-not (gethash "workflow" wire))
        (should (equal (gethash "TARGET" (gethash "inputs" wire)) "staging"))))
    ;; The grant carries the instance and the destination this host approved; GitHub's stays unchanged.
    (let ((grants (expand-file-name "grants" root)) written)
      (make-directory grants)
      (set-file-modes grants #o750)
      (cl-letf (((symbol-function 'niwa-model-grant-require-fresh-heartbeat)
                 (lambda () (let ((data (make-hash-table :test #'equal)))
                              (puthash "broker" (make-hash-table :test #'equal) data)
                              data)))
                ((symbol-function 'niwa-model-grant--socket) (lambda (&rest _) "/run/forge.sock"))
                ((symbol-function 'niwa-model-grant--inbox) (lambda () (expand-file-name "inbox" root)))
                ((symbol-function 'niwa-model-grant--write)
                 (lambda (_path data &rest _) (push (alist-get 'forge data) written) (error "Stop before the broker call"))))
        (dolist (thread (list thread niwa-test-merge--thread))
          (should-error (niwa-forge-action-call 'merge (list :schema 1 :operation_id "op" :repository "team/project"
                                                             :thread thread :head niwa-test-merge--head)
                                                #'ignore)))
        (should-error (niwa-forge-action-call 'merge (list :schema 1 :operation_id "op" :repository "team/project"
                                                           :thread "nowhere:team/project/merge_requests/7")
                                              #'ignore)
                      :type 'user-error))
      (pcase-let ((`(,github ,lab) written))
        (should (equal (plist-get lab :instance) "lab"))
        (should (equal (plist-get lab :destination) "https://lab.example.test/gitlab"))
        (should-not (plist-member github :instance))
        (should-not (plist-member github :destination))))))

(defun niwa-test-merge--await (predicate)
  "Wait for PREDICATE while Emacs processes broker replies."
  (let ((deadline (+ 12 (float-time))))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(niwa-deftest niwa-merge-real-broker
  (:doc "the owner frame and host grant drive only the broker's exact merge")
  (let* ((process-environment (copy-sequence process-environment))
         (root (expand-file-name "project/"))
         (inbox (or (getenv "NIWA_E09_INBOX") (ert-skip "Run TestForgeMergeHostERT to start the real broker")))
         (niwa-test--write-roots (cons (file-name-directory inbox) niwa-test--write-roots))
         (niwa-dispatcher-inbox-directory inbox)
         (raw (getenv "NIWA_E09_MANDATE"))
         (mandate (json-parse-string raw :object-type 'plist))
         (schedule (list :id "s-a6c012" :status 'active :expires-at (plist-get mandate :expiresAt)
                         :event '(:ceiling "apply") :signed-mandate (list :thread niwa-test-merge--thread :payload raw)))
         (peer "phone")
         (guests (make-hash-table :test #'equal))
         (niwa-collaboration-host--room (list :guests guests :forge-approvals (make-hash-table :test #'equal)))
         frames)
    (make-directory (file-name-concat root ".git") t)
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (puthash peer '(:owner t) guests)
    (with-temp-file (file-name-concat inbox "gateway.json")
      (insert (json-serialize (list :poll_interval "10s" :broker (list :forge_socket (getenv "NIWA_E09_FORGE_SOCKET"))))))
    (cl-letf (((symbol-function 'niwa-workspace-schedule-list) (lambda (&rest _) (list schedule)))
              ((symbol-function 'niwa-workspace-schedule-get) (lambda (&rest _) schedule))
              ((symbol-function 'niwa-collaboration--relay-origins)
               (lambda () (cons nil (plist-get mandate :viewerOrigin))))
              ((symbol-function 'niwa-collaboration--transport-send)
               (lambda (_transport _peer frame) (push frame frames))))
      (cl-loop for (scenario text writes) in '(("move" "head moved" 0)
                                              ("review" "Waiting for review" 1)
                                              ("unknown" "Forge outcome unknown" 1)
                                              ("happy" "Merged" 1)
                                              ("retarget" "Incident hold: PR base is release" 1))
               for index from 1 do
               (niwa-test-merge--fixture "/state" scenario)
               (let ((session-id (format "session-%d" index)))
                 (with-temp-buffer
                   (setq-local niwa--session (niwa-session--create :session-id session-id
                                                                  :workspace (niwa-workspace-schedule-workspace root)))
                   (if (= index 1)
                       (let ((data (current-buffer)))
                         (with-temp-buffer
                           (setq-local niwa--data-buffer data)
                           (niwa-merge-request niwa-test-merge--thread niwa-test-merge--head "octocat")))
                     (setq-local niwa-workspace-schedule--run-active t
                                 niwa-workspace-schedule-run
                                 (list :signed-merge t :session-id session-id :schedule-id "s-a6c012"
                                       :thread niwa-test-merge--thread))
                     (funcall (niwa-tool-handler (niwa-tool-ensure "Merge"))
                              (list :head niwa-test-merge--head :author "octocat"))))
                 (let* ((find-cause (lambda ()
                                      (cl-loop for item in (niwa-notice-store-list root)
                                               thereis (when-let* ((cause (cl-find session-id (plist-get item :causes)
                                                                                 :test #'equal
                                                                                 :key (lambda (x) (plist-get (plist-get x :action) :session-id)))))
                                                         (cons item cause)))))
                        (act (lambda (action)
                               (pcase-let ((`(,item . ,cause) (funcall find-cause)))
                                 (niwa-notice-act action root (plist-get item :id) (plist-get cause :key) #'ignore #'ignore)))))
                   (should (plist-get (cdr (funcall find-cause)) :push))
                   (funcall act 'open)
                   (funcall act 'forge-approve)
                   (niwa-test-merge--await (lambda () (equal "owner-approval" (plist-get (car frames) :t))))
                   (should (= (plist-get (niwa-test-merge--fixture "/state") :writes) 0))
                   (let* ((payload (plist-get (pop frames) :payload))
                          (proof (niwa-test-merge--fixture "/sign" payload))
                          (frame (list :t "owner-device" :reqId index :request
                                       (append (list :action "submit-sign" :payload payload) proof))))
                     (niwa-collaboration-host--dispatch niwa-collaboration-host--room peer frame)
                     (niwa-test-merge--await (lambda () (eql index (plist-get (car frames) :reqId))))
                     (ert-info ((format "%s; device response %S" scenario (car frames)))
                       (should (string-search text (plist-get (cdr (funcall find-cause)) :text))))
                     (niwa-collaboration-host--dispatch niwa-collaboration-host--room peer frame)
                     (should (eq :json-false (plist-get (car frames) :ok))))
                   (should (= (plist-get (niwa-test-merge--fixture "/state") :writes) writes))
                   (when (equal scenario "happy")
                     (should-not (plist-get (cdr (funcall find-cause)) :push)))
                   (when (equal scenario "unknown")
                     (dolist (action '(forge-reconcile forge-close))
                       (funcall act action)
                       (niwa-test-merge--await
                        (lambda () (not (seq-some (lambda (process)
                                                     (and (string-prefix-p "niwa-forge-action" (process-name process))
                                                          (process-live-p process)))
                                                   (process-list))))))
                     (should (equal "Closed without retry" (plist-get (cdr (funcall find-cause)) :text)))
                     (should (= (plist-get (niwa-test-merge--fixture "/state") :writes) writes)))))))))

;;; test-niwa-merge.el ends here
