;;; test-niwa-publication-integration.el --- Issue task to bound PR review -*- lexical-binding: t -*-

;;; Commentary:
;; One path with nothing stubbed but the model, the network and the pending-input
;; offer: an Inbox event creates a task in its own worktree and branch, the real
;; Outbox stages that branch from the session's checkout, the owner
;; approves, a fake publisher opens the draft, and a review on the new PR thread
;; reaches the same task.

;;; Code:

(require 'niwa-agent-control)
(require 'niwa-pending-inputs)
(require 'niwa-publication-review)
(require 'niwa-pipeline)
(require 'niwa-tool-outbox)
(require 'niwa-tools)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'niwa-publication-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-publication-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(niwa-deftest niwa-publication/task-worktree-to-bound-review
  (:quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((root (file-name-as-directory (niwa-workspace-root workspace)))
           wakes wake-ids
           (adapter (make-niwa-pub-test-adapter :workspace workspace :mode 'sent)))
      (cl-labels ((waking-events (session)
                    (cl-loop for mail in (niwa-agent-control-context-mailbox session)
                             when (plist-get mail :wake)
                             collect (plist-get (plist-get mail :meta) :event-id)))
                  (event (thread id &optional leave-unread)
                    (niwa-workspace-inbox-submit
                     workspace connection
                     `(:thread-id ,thread :event-id ,id
                       :facts (:author "alice" :body ,id
                               ,@(when (equal thread "pr:2") '(:review_thread "pr:2")))) #'ignore)
                    (niwa-test--await 5 (format "%s never woke its task" id)
                      (equal (list id) (car wake-ids)))
                    (should (equal (niwa-workspace-inbox-route workspace connection thread) (car wakes)))
                    (should (equal (car wakes) (plist-get (niwa-workspace-inbox-find-receipt workspace connection id)
                                                         :recipient)))
                    ;; An unclaimed predecessor fences later wakes on its thread.
                    (unless leave-unread
                      (with-current-buffer (task-buffer thread)
                        (let* ((data (list :messages []))
                               (info (list :buffer (current-buffer) :position (point-max-marker)
                                           :data data :backend gptel-backend :model gptel-model)))
                          (niwa-tools--handle-message-inject (gptel-make-fsm :info info))
                          (should (cl-some (lambda (item)
                                             (string-search (format "event_ref: %s]" id)
                                                            (plist-get item :content)))
                                           (or (plist-get data :input) (plist-get data :messages))))
                          (should-not (waking-events niwa--session))))))
                  (task-buffer (thread)
                    (niwa-session-control-transfer-root-buffer-for-id
                     (niwa-workspace-inbox-route workspace connection thread))))
        (niwa-pub-test--git root "init" "-q" "-b" "main")
        (niwa-pub-test--commit root "hello.py" "VERSION = 0\n" "seed")
        (niwa-connector-install (file-name-concat (file-name-directory niwa-recording-test--root)
                                                  "publication-connector"))
        (niwa-workspace-inbox-commit-settings
         workspace connection '(:source ("publication") :outbox (:reply_permission allow)
                                :inbox (:start_rules ((:name "alice" :when (:author "alice"))))))
        (niwa-workspace-outbox-register-adapter workspace connection adapter)
        (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event)
                   (lambda (session &rest _)
                     (push (niwa-session-session-id session) wakes)
                     (push (waking-events session) wake-ids))))
          (event "issue:7" "start")
          (event "issue:9" "other")
          (let* ((buffer (task-buffer "issue:7"))
                 (task (niwa-workspace-inbox-route workspace connection "issue:7"))
                 (dir (buffer-local-value 'default-directory buffer))
                 (branch (niwa-pub-test--git dir "branch" "--show-current"))
                 (issue (format "workspace://inbox/%s/threads/issue%%3A7" connection))
                 (pr (format "workspace://inbox/%s/threads/pr%%3A2" connection))
                 result)
            ;; The task owns a fresh worktree on a branch Outbox accepts; the
            ;; unrelated issue's task works elsewhere.
            (should (string-prefix-p (concat root ".worktrees/") dir))
            (should (string-prefix-p "niwa/task-" branch))
            (should-not (equal dir (buffer-local-value 'default-directory (task-buffer "issue:9"))))
            (niwa-pub-test--commit dir "hello.py" "VERSION = 1\n" "add version")
            (with-current-buffer buffer
              (let (contract)
                (niwa-pipeline-run-tool-outcome
                 (niwa-tool-ensure "read") (lambda (value) (setq contract (plist-get value :result)))
                 (list :file_path (concat "workspace://connections/" connection)))
                (niwa-test--await 5 "Missing connection contract" contract)
                (should (string-search "pull_request" contract))
                (should (string-search "\"thread\"" contract))
                (should-not (string-search "thread_id" contract)))
              (dolist (input `((:operation "pull_request" :thread ,issue :branch "niwa/wrong" :update_of "pub:1")
                               (:operation "reply" :connection ,connection :event_ref "start" :text "Not supported")))
                (let (refusal)
                  (niwa-pipeline-run-tool-outcome
                   (niwa-tool-ensure "outbox") (lambda (r) (setq refusal r))
                   input)
                  (niwa-test--await 5 "Missing Outbox refusal" refusal)
                  (should (eq 'error (plist-get refusal :status)))
                  (should (string-search "Outbox:" (plist-get refusal :result)))))
              (dolist (extra `((:thread ,issue :connection ,connection) (:thread ,issue :event_ref "start")
                               (:thread ,issue :thread_id "issue:7") (:connection ,connection :thread_id "issue:7")
                               (:thread ,(format "workspace://inbox/%s/threads/issue%%3A9" connection))
                               (:thread ,(concat issue "/diff"))))
                (let (refusal)
                  (niwa-pipeline-run-tool-outcome
                   (niwa-tool-ensure "outbox") (lambda (r) (setq refusal r))
                   (append (list :operation "pull_request" :branch branch :title "Wrong" :body "Draft" :tests "ok") extra))
                  (niwa-test--await 5 "Missing target refusal" refusal)
                  (should (eq 'error (plist-get refusal :status)))))
              (should-not (niwa-publication-list workspace))
              (niwa-pipeline-run-tool-outcome
               (niwa-tool-ensure "outbox") (lambda (r) (setq result r))
               (list :operation "pull_request" :thread issue :branch branch
                     :title "Add version" :body "Adds VERSION." :tests "ok"))
              (niwa-test--await 5 "Missing Outbox response" result)
              (should (string-search issue (plist-get result :result)))
              (should (eq 'success (plist-get result :status))))
            (let* ((id (plist-get (json-parse-string (plist-get result :result) :object-type 'plist)
                                  :publication_id))
                   (hash (plist-get (niwa-publication-view workspace id) :hash)))
              (should (null (niwa-pub-test-adapter-calls adapter)))
              (should-error (niwa-workspace-outbox-approve-reviewed workspace id hash) :type 'user-error)
              (should-error (niwa-publication-publish workspace id) :type 'user-error)
              (niwa-publication-approve workspace id hash)
              (should (eq 'published (niwa-publication-publish workspace id)))
              (should (string-search pr (niwa-publication-receipt-text (niwa-publication-find workspace id))))
              (niwa-pub-test--commit dir "hello.py" "VERSION = 2\n" "update version")
              (with-current-buffer buffer
                (setq result nil)
                (niwa-pipeline-run-tool-outcome
                 (niwa-tool-ensure "outbox") (lambda (r) (setq result r))
                 (list :operation "pull_request" :thread pr :update_of id
                       :title "Review fix" :body "Second revision." :tests "ok"))
                (niwa-test--await 5 "Missing update response" result)
                (should (eq 'success (plist-get result :status))))
              (let* ((next (plist-get (json-parse-string (plist-get result :result) :object-type 'plist)
                                      :publication_id))
                     (record (niwa-publication-find workspace next)))
                (should (equal id (plist-get record :update-of)))
                (should (equal branch (plist-get record :branch)))
                (should (eq 'pending (plist-get record :status)))
                (should-error (niwa-publication-approve workspace next hash) :type 'user-error))
              (should (= 1 (length (niwa-pub-test-adapter-calls adapter)))))
            ;; The new PR thread belongs to the issue's task; its review needs no mention.
            (should (equal task (niwa-workspace-inbox-route workspace connection "pr:2")))
            (with-temp-file (expand-file-name "hello.py" dir) (insert "unfinished edit\n"))
            (event "pr:2" "review")
            (dolist (actor (list buffer (task-buffer "issue:9")))
              (with-current-buffer actor
                (let (receipt)
                  (niwa-pipeline-run-tool-outcome
                   (niwa-tool-ensure "read") (lambda (value) (setq receipt value))
                   (list :file_path (format "workspace://inbox/%s/events/review" connection)))
                  (niwa-test--await 5 "Missing review receipt" receipt)
                  (if (eq actor buffer)
                      (progn
                        (should (eq 'success (plist-get receipt :status)))
                        (should (string-search "\"thread_id\":\"pr:2\"" (plist-get receipt :result)))
                        (should (string-search task (plist-get receipt :result))))
                    (should (eq 'error (plist-get receipt :status)))
                    (should-not (string-search task (plist-get receipt :result)))))))
            (should (equal branch (niwa-pub-test--git dir "branch" "--show-current")))
            (with-temp-buffer
              (insert-file-contents (expand-file-name "hello.py" dir))
              (should (equal "unfinished edit\n" (buffer-string))))
            (should (equal task (plist-get (niwa-workspace-inbox-find-receipt workspace connection "review")
                                           :recipient)))
            (should-not (equal task (niwa-workspace-inbox-route workspace connection "issue:9")))
            ;; Issue and review events interleave: each reaches only its own task, one wake
            ;; per event and in submission order, and the other task's checkout is untouched.
            (let* ((other (niwa-workspace-inbox-route workspace connection "issue:9"))
                   (other-dir (buffer-local-value 'default-directory (task-buffer "issue:9")))
                   (other-head (niwa-pub-test--git other-dir "rev-parse" "HEAD"))
                   (other-branch (niwa-pub-test--git other-dir "branch" "--show-current")))
              (should (equal '(("start") ("other") ("review")) (reverse wake-ids)))
              (setq wakes nil wake-ids nil)
              (event "pr:2" "review-2")
              (event "issue:9" "other-2" 'leave-unread)
              (event "pr:2" "review-3")
              (should (equal (list task other task) (reverse wakes)))
              (should (equal '(("review-2") ("other-2") ("review-3")) (reverse wake-ids)))
              ;; While a turn on the review task is open, a further review waits for it: the task
              ;; is not offered a second turn, and the unrelated task is not held up either.
              (let ((session (buffer-local-value 'niwa--session buffer))
                    (other-session (buffer-local-value 'niwa--session (task-buffer "issue:9"))))
                (with-current-buffer buffer
                  (setq-local niwa--current-request (niwa-request--create :session session :id "open-turn")))
                (event "pr:2" "review-4" 'leave-unread)
                (should (= 4 (length wakes)))
                (should (equal '("review-4") (waking-events session)))
                (should (equal '("other-2") (waking-events other-session)))
                (should (equal task (plist-get (niwa-workspace-inbox-find-receipt workspace connection "review-4")
                                               :recipient)))
                (should-not (niwa-pending-inputs--idle-work buffer))
                (should (eq 'event (niwa-pending-inputs--idle-work (task-buffer "issue:9"))))
                (with-current-buffer buffer (kill-local-variable 'niwa--current-request))
                (should (eq 'event (niwa-pending-inputs--idle-work buffer))))
              (dolist (id '("review" "review-2" "review-3"))
                (should (equal task (plist-get (niwa-workspace-inbox-find-receipt workspace connection id)
                                               :recipient))))
              (should (equal other (plist-get (niwa-workspace-inbox-find-receipt workspace connection "other-2")
                                              :recipient)))
              (should (equal other-head (niwa-pub-test--git other-dir "rev-parse" "HEAD")))
              (should (equal other-branch (niwa-pub-test--git other-dir "branch" "--show-current")))
              (should (string-empty-p (niwa-pub-test--git other-dir "status" "--porcelain")))
              (should-not (equal other-branch branch)))))))))

(provide 'test-niwa-publication-integration)
;;; test-niwa-publication-integration.el ends here
