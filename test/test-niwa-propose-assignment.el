;;; test-niwa-propose-assignment.el --- Review retained assignment proposals -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise dispatcher intake, model tool calls and owner publication together.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'gptel-request)
(require 'niwa-chat)
(require 'niwa-dispatcher)
(require 'niwa-dispatcher-runs)
(require 'niwa-notice-actions)
(require 'niwa-notice-store)
(require 'niwa-propose-publisher)
(require 'niwa-sandbox)
(require 'niwa-session-control-fs)
(require 'niwa-tool-propose)
(require 'niwa-tools)
(require 'niwa-workspace-schedule)
(require 'niwa-permission-queue-test-support
         (expand-file-name "niwa-permission-queue-test-support" (file-name-directory load-file-name)))
(require 'niwa-propose-publisher-test-support
         (expand-file-name "niwa-propose-publisher-test-support" (file-name-directory load-file-name)))
(require 'niwa-session-test-support
         (expand-file-name "niwa-session-test-support" (file-name-directory load-file-name)))

(defconst niwa-propose-assignment-test--thread "github:owner/project/pull/31")
(defconst niwa-propose-assignment-test--event
  (expand-file-name "../gateway/testdata/contract/entry-v1.json" (file-name-directory load-file-name)))

(defun niwa-propose-assignment-test--send (id &optional kind)
  "Write the gateway fixture into the inbox with ID and optional KIND."
  (with-temp-buffer
    (insert-file-contents niwa-propose-assignment-test--event)
    (let ((event (json-parse-buffer)))
      (puthash "id" id event)
      (puthash "repo" "owner/project" event)
      (puthash "thread" niwa-propose-assignment-test--thread event)
      (puthash "url" "https://github.com/owner/project/pull/31" event)
      (when kind
        (puthash "kinds" (vector kind) event)
        (puthash "published_at" "2026-12-01T12:05:00Z" event))
      (write-region (json-serialize event) nil
                    (file-name-concat niwa-dispatcher-inbox-directory "new" (concat id ".json"))
                    nil 'silent))))

(defun niwa-propose-assignment-test--record ()
  "Read the work record for the forge thread."
  (niwa-dispatcher-read-record niwa-propose-assignment-test--thread))

(defun niwa-propose-assignment-test--held ()
  "Return the proposal retained under the fixture's single assignment."
  (plist-get (cdar (plist-get (niwa-propose-assignment-test--record) :assignments)) :proposal))

(defun niwa-propose-assignment-test--notice (checkout)
  "Return the single proposal notice in CHECKOUT, or nil."
  (let ((notices (seq-filter (lambda (notice) (niwa-propose-assignment-test--cause notice))
                             (niwa-notice-store-list checkout))))
    (should (<= (length notices) 1))
    (car notices)))

(defun niwa-propose-assignment-test--cause (notice)
  "Return NOTICE's proposal cause."
  (seq-find (lambda (cause) (eq (plist-get cause :kind) 'proposal)) (plist-get notice :causes)))

(defun niwa-propose-assignment-test--act (action notice)
  "Invoke owner ACTION for the proposal shown by NOTICE."
  (niwa-notice-act action (plist-get notice :workspace) (plist-get notice :id)
                   (plist-get (niwa-propose-assignment-test--cause notice) :key) #'ignore #'identity))

(defun niwa-propose-assignment-test--buffer (fsm)
  "Return FSM's run data buffer."
  (plist-get (gptel-fsm-info fsm) :buffer))

(defun niwa-propose-assignment-test--propose (fsm body &optional edit)
  "Run the model's Propose call with BODY on FSM, optionally committing EDIT."
  (with-current-buffer (niwa-propose-assignment-test--buffer fsm)
    (when edit
      (niwa-propose-publisher-test--commit default-directory "Assignment edit" "result" edit))
    (let* ((tool (niwa-tool-get "Propose"))
           (invoke (gptel-tool-function (niwa-tool-gptel-tool tool)))
           answer)
      (funcall invoke (lambda (value) (setq answer value)) "Fix result" body)
      (niwa-test--await 5 "Propose tool did not answer" answer)
      (gptel--fsm-transition fsm 'DONE)
      answer)))

(defmacro niwa-propose-assignment-test--with-run (ceiling &rest body)
  "Exercise BODY with inbox, forge, workspace and stubbed model at CEILING."
  (declare (indent 1) (debug (form body)))
  `(niwa-propose-publisher-test--with-forge
     (let* ((niwa-user-dir (file-name-as-directory (file-name-concat root "user")))
            (niwa-dispatcher-inbox-directory (file-name-concat root "inbox"))
            (niwa-dispatcher-unattended t)
            (niwa-dispatcher-backend "assignment-test")
            (niwa-dispatcher-run-limit 1)
            (niwa-dispatcher--leases nil)
            (niwa-dispatcher--instance nil)
            (niwa-schedule-clock (lambda () 1796126400))
            (niwa-schedule--buffers nil)
            (niwa-schedule--closed nil)
            (niwa-schedule--workspaces nil)
            (niwa-schedule--timer nil)
            (niwa-schedule--horizon-timer nil)
            (gptel--known-backends gptel--known-backends)
            (gptel--known-presets gptel--known-presets)
            (niwa-preset--registry niwa-preset--registry)
            (niwa-tool--registry (make-hash-table :test #'equal))
            (gptel-use-curl t)
            (validate (symbol-function 'niwa-workspace-schedule--validate-event))
            (workspace (niwa-workspace-schedule-workspace checkout))
            requests)
       (unwind-protect
           (progn
             (let* ((default-directory (file-name-as-directory checkout))
                    (probe (niwa-sandbox-read-restriction-probe checkout)))
               (unless (plist-get probe :available) (ert-skip (plist-get probe :reason))))
             (niwa-propose-publisher-test--git checkout "push" upstream "HEAD:refs/pull/31/head")
             (niwa-propose-publisher-test--git
              checkout "config" (concat "url." upstream ".insteadOf") "https://github.com/owner/project.git")
             (make-directory (file-name-concat niwa-dispatcher-inbox-directory "new") t)
             (niwa-tools-register)
             (gptel-make-openai "assignment-test" :key "fixture" :models '(assignment-model))
             (niwa-define-preset assignment-test :description "Assignment test" :tools ((:tool "Propose")))
             (cl-letf (((symbol-function 'gptel-curl-get-response) (lambda (fsm) (push fsm requests)))
                       ;; C07 owns admitting propose cards; validate every other field normally.
                       ((symbol-function 'niwa-workspace-schedule--validate-event)
                        (lambda (event)
                          (funcall validate (if (equal (plist-get event :ceiling) "propose")
                                                (plist-put (copy-sequence event) :ceiling "report")
                                              event))
                          event)))
               (niwa-workspace-schedule-create
                workspace (list :id "s-111111" :name "Assignment" :prompt "Handle the event"
                                :created-at 1 :status 'active :preset 'assignment-test :overlap 'skip
                                :policy '(:model-provider "assignment-test:assignment-model"
                                          :reasoning-effort nil :permission-mode full-auto)
                                :event (list :source "github" :repositories ["owner/project"]
                                             :kinds ["pr_opened"] :senders ["dependabot"]
                                             :ceiling ,ceiling)))
               ,@body))
         (dolist (fsm requests)
           (let ((buffer (niwa-propose-assignment-test--buffer fsm)))
             (when (buffer-live-p buffer)
               (with-current-buffer buffer (niwa-permission-queue-abort-all niwa--session))
               (test-niwa-session-persistence--release-and-kill
                buffer (buffer-local-value 'niwa--session buffer)))))
         (dolist (lease niwa-dispatcher--leases)
           (niwa-session-control-fs-lock-session-close (cdr lease)))
         (niwa-workspace-clear-registry)))))

(niwa-deftest niwa-dispatcher-scan/proposal-owner-review
  (:doc "a propose assignment settles pending, releases its slot and awaits the owner" :quiet t)
  (niwa-propose-assignment-test--with-run "propose"
    (let ((before (niwa-propose-publisher-test--git fork "show-ref"))
          (writes (file-name-concat root "writes"))
          (url "https://github.com/owner/project/pull/1"))
      (cl-labels ((untouched ()
                    (should (equal before (niwa-propose-publisher-test--git fork "show-ref")))
                    (should-not (file-exists-p writes)))
                  (run (id count)
                    (niwa-propose-assignment-test--send id)
                    (niwa-dispatcher-scan)
                    (should (= (length requests) count))
                    (should (equal (plist-get (plist-get (niwa-propose-assignment-test--record) :run) :entries)
                                   (list id)))
                    (car requests))
                  (propose (fsm body edit)
                    (should (string-search "pending owner review"
                                           (niwa-propose-assignment-test--propose fsm body edit)))
                    (niwa-test--await 5 "assignment slot was not released"
                      (not (plist-get (niwa-propose-assignment-test--record) :run)))))
        (let ((first (run "proposal-first" 1)))
          (propose first "Original body" "first\n")
          (let* ((held (niwa-propose-assignment-test--held))
                 (review (plist-get held :review))
                 (original (niwa-propose-assignment-test--notice checkout)))
            (dolist (field '(:start :commit :digest :title :body :branch))
              (should (stringp (plist-get review field))))
            (should (equal (plist-get (plist-get review :metadata) :repository) "owner/project"))
            (should (plist-get (niwa-propose-assignment-test--cause original) :push))
            (untouched)
            (with-current-buffer (niwa-propose-assignment-test--buffer first)
              (niwa-pq-test--with-view-here old-view
                (should (eq (current-buffer) (niwa-propose-assignment-test--act 'publish original)))
                (let* ((old-card (niwa-pq-test--card old-view))
                       (opened (seq-find (lambda (notice) (equal (plist-get notice :id) (plist-get original :id)))
                                         (alist-get (plist-get original :workspace) (niwa-notice-groups) nil nil #'equal)))
                       (second (run "proposal-replacement" 2)))
                  (should (string-search "Original body" (plist-get old-card :text)))
                  (should (plist-get opened :seen-at))
                  (untouched)
                  (propose second "Replacement body" "replacement\n")
                  (should-error (niwa-propose-assignment-test--act 'discard original) :type 'user-error)
                  (niwa-test--with-captured-diagnostics nil
                    (niwa-pq-test--answer-captured old-card 'allow-once)
                    (niwa-test--await 5 "stale owner decision did not report refusal"
                      (string-search "Publication authority is no longer current" niwa-test--captured)))
                  (untouched)
                  (let ((current (niwa-propose-assignment-test--notice checkout)))
                    (should-not (plist-get (niwa-propose-assignment-test--cause current) :push))
                    (with-current-buffer (niwa-propose-assignment-test--buffer second)
                      (niwa-pq-test--with-view-here view
                        (should (eq (current-buffer) (niwa-propose-assignment-test--act 'publish current)))
                        (untouched)
                        (let ((card (niwa-pq-test--card view)))
                          (should (string-search "Replacement body" (plist-get card :text)))
                          (niwa-pq-test--press card "RET")))))))))
        (niwa-test--await 5 "published PR never appeared on its notice"
          (seq-some (lambda (notice)
                      (member url (mapcar #'niwa-notice-cause-pr-url (plist-get notice :causes))))
                    (niwa-notice-store-list checkout)))
        (should-not (niwa-propose-assignment-test--held))
        (should (equal (niwa-propose-publisher-test--read writes) "POST /repos/owner/project/pulls\n"))
        (let ((branch (niwa-propose-publisher-test--git fork "branch" "--list" "niwa/*" "--format=%(refname:short)")))
          (should (equal (niwa-propose-publisher-test--git fork "show" (concat branch ":result")) "replacement")))
        (let* ((retry (run "proposal-retry" 3))
               (messages (plist-get (plist-get (gptel-fsm-info retry) :data) :input))
               (published (niwa-propose-publisher-test--git fork "show-ref")))
          (should (seq-some (lambda (message)
                              (string-search (format "Published proposal PR: %S" url)
                                             (or (plist-get message :content) "")))
                            messages))
          (propose retry "Discard me" "not reviewed\n")
          (niwa-propose-assignment-test--act 'discard (niwa-propose-assignment-test--notice checkout))
          (should-not (niwa-propose-assignment-test--held))
          (should-not (niwa-propose-assignment-test--notice checkout))
          (should (equal published (niwa-propose-publisher-test--git fork "show-ref")))
          (should (equal (niwa-propose-publisher-test--read writes) "POST /repos/owner/project/pulls\n"))))))))

(niwa-deftest niwa-dispatcher-scan/proposal-report-refusal
  (:doc "the report ceiling cannot retain or publish a proposal" :quiet t)
  (niwa-propose-assignment-test--with-run "report"
    (niwa-propose-assignment-test--send "report-first")
    (niwa-dispatcher-scan)
    (should (= (length requests) 1))
    (should (string-search "requires a current propose-ceiling assignment"
                           (niwa-propose-assignment-test--propose (car requests) "Refused body")))
    (should-not (niwa-propose-assignment-test--held))
    (should-not (niwa-propose-assignment-test--notice checkout))
    (should-not (file-exists-p (file-name-concat root "writes")))
    (should (equal "" (niwa-propose-publisher-test--git fork "branch" "--list" "niwa/*")))))

(niwa-deftest niwa-dispatcher-scan/proposal-retention
  (:doc "Pause and idle age keep pending work; a confirmed unmerged closure ends it" :quiet t)
  (niwa-propose-assignment-test--with-run "propose"
    (niwa-propose-assignment-test--send "proposal-retained")
    (niwa-dispatcher-scan)
    (niwa-propose-assignment-test--propose (car requests) "Retain this" "retained\n")
    (let* ((id (cdaar (plist-get (niwa-propose-assignment-test--record) :assignments)))
           (niwa-schedule-clock (lambda () (+ 1796126400 (* 31 86400))))
           (before (niwa-propose-assignment-test--held)))
      (should before)
      (niwa-workspace-schedule-update workspace id (lambda (job) (plist-put job :status 'paused)))
      (niwa-dispatcher-scan)
      (should (equal (plist-get before :version) (plist-get (niwa-propose-assignment-test--held) :version)))
      (niwa-propose-assignment-test--send "proposal-closed" "pr_closed")
      ;; The entry alone is not proof of a close or merge outcome.
      (niwa-dispatcher-scan)
      (should (niwa-propose-assignment-test--held))
      (niwa-propose-publisher-test--write state "{\"source_state\":\"closed\",\"source_merged\":false}")
      (niwa-dispatcher-scan)
      (should-not (niwa-propose-assignment-test--held))
      (should-not (niwa-propose-assignment-test--notice checkout))
      (should (seq-some (lambda (notice)
                          (seq-some (lambda (cause) (string-search "closed without merging" (plist-get cause :text)))
                                    (plist-get notice :causes)))
                        (niwa-notice-store-list checkout)))
      (should-not (file-exists-p (file-name-concat root "writes"))))))

(niwa-deftest niwa-dispatcher-scan/proposal-merge-conflict
  (:doc "A verified source merge with conflicting changes replaces review with Start" :quiet t)
  (niwa-propose-assignment-test--with-run "propose"
    (niwa-propose-assignment-test--send "proposal-in-conflict")
    (niwa-dispatcher-scan)
    (niwa-propose-assignment-test--propose (car requests) "Conflicting file" "mine\n")
    (let* ((notice (niwa-propose-assignment-test--notice checkout))
           (writer (file-name-concat root "merge-writer")))
      (should notice)
      (niwa-propose-publisher-test--git root "clone" upstream writer)
      (let ((merged (niwa-propose-publisher-test--commit writer "Merged source" "result" "theirs\n")))
        (niwa-propose-publisher-test--git writer "push" upstream "HEAD:refs/heads/main")
        (niwa-propose-publisher-test--write
         state (format "{\"source_state\":\"closed\",\"source_merged\":true,\"source_merge_sha\":\"%s\"}" merged)))
      (niwa-propose-assignment-test--send "proposal-merged" "pr_closed")
      (niwa-dispatcher-scan)
      (should-error (niwa-propose-assignment-test--act 'publish notice) :type 'user-error)
      (let* ((new (niwa-propose-assignment-test--notice checkout))
             (actions (niwa-notice-cause-actions (niwa-propose-assignment-test--cause new))))
        (should (memq 'start actions))
        (should-not (memq 'publish actions)))
      (should-not (file-exists-p (file-name-concat root "writes"))))))

(niwa-deftest niwa-dispatcher-scan/proposal-replacement-during-approval
  (:doc "A replacement during forge validation cannot inherit the old card's intent" :quiet t)
  (niwa-propose-assignment-test--with-run "propose"
    (niwa-propose-assignment-test--send "approval-first")
    (niwa-dispatcher-scan)
    (let ((first (car requests)))
      (should (string-search "pending owner review"
                             (niwa-propose-assignment-test--propose first "Original" "first\n")))
      (niwa-test--await 5 "assignment slot was not released"
        (not (plist-get (niwa-propose-assignment-test--record) :run)))
      (with-current-buffer (niwa-propose-assignment-test--buffer first)
        (niwa-pq-test--with-view-here view
          (niwa-propose-assignment-test--act 'publish (niwa-propose-assignment-test--notice checkout))
          (let ((card (niwa-pq-test--card view))
                (publish (symbol-function 'niwa-propose-publish))
                (fresh (symbol-function 'niwa-propose-publisher--fresh))
                (before (niwa-propose-publisher-test--git fork "show-ref"))
                replacement result)
            (niwa-propose-assignment-test--send "approval-replacement")
            (niwa-dispatcher-scan)
            (should (= (length requests) 2))
            (cl-letf (((symbol-function 'niwa-propose-publish)
                       (lambda (&rest args) (setq result (apply publish args))))
                      ((symbol-function 'niwa-propose-publisher--fresh)
                       (lambda (proposal)
                         (prog1 (funcall fresh proposal)
                           (unless replacement
                             (setq replacement (niwa-propose-assignment-test--propose
                                                (car requests) "Replacement" "second\n")))))))
              (niwa-test--with-captured-diagnostics nil
                (niwa-pq-test--answer-captured card 'allow-once)
                (niwa-test--await 5 "old approval did not settle" result)))
            (should (and replacement (string-search "pending owner review" replacement)))
            (should (eq (plist-get result :status) 'stopped))
            (should (equal before (niwa-propose-publisher-test--git fork "show-ref")))
            (should-not (file-exists-p (file-name-concat root "writes")))
            (niwa-propose-assignment-test--act 'discard (niwa-propose-assignment-test--notice checkout))
            (should-not (niwa-propose-assignment-test--held))))))))

(provide 'test-niwa-propose-assignment)
;;; test-niwa-propose-assignment.el ends here
