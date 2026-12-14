;;; test-niwa-publication-integration.el --- Issue task to bound PR review -*- lexical-binding: t -*-

;;; Commentary:
;; One path with nothing stubbed but the model, the network and the pending-input
;; offer: an Inbox event creates a task in its own worktree and branch, the real
;; StagePullRequest stages that branch from the session's checkout, the owner
;; approves, a fake publisher opens the draft, and a review on the new PR thread
;; reaches the same task.

;;; Code:

(require 'niwa-pending-inputs)
(require 'niwa-publication-review)
(require 'niwa-tool-stage-pr)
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
           wakes
           (adapter (make-niwa-pub-test-adapter :workspace workspace :mode 'sent)))
      (cl-labels ((event (thread id)
                    (niwa-workspace-inbox-submit
                     workspace connection
                     `(:thread-id ,thread :event-id ,id
                       :facts (:author "alice" :body ,id
                               ,@(when (equal thread "pr:2") '(:review_thread "pr:2")))) #'ignore)
                    (niwa-test--await 5 (format "%s never reached a task" id)
                      (plist-get (niwa-workspace-inbox-find-receipt workspace connection id) :recipient)))
                  (task-buffer (thread)
                    (niwa-session-control-transfer-root-buffer-for-id
                     (niwa-workspace-inbox-route workspace connection thread))))
        (niwa-pub-test--git root "init" "-q" "-b" "main")
        (niwa-pub-test--commit root "hello.py" "VERSION = 0\n" "seed")
        (niwa-workspace-inbox-commit-settings
         workspace connection '(:source ("recording")
                                :inbox (:start_rules ((:name "alice" :when (:author "alice"))))))
        (niwa-workspace-outbox-register-adapter workspace connection adapter)
        (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event)
                   (lambda (session &rest _) (push (niwa-session-session-id session) wakes))))
          (event "issue:7" "start")
          (event "issue:9" "other")
          (let* ((buffer (task-buffer "issue:7"))
                 (task (niwa-workspace-inbox-route workspace connection "issue:7"))
                 (dir (buffer-local-value 'default-directory buffer))
                 (branch (niwa-pub-test--git dir "branch" "--show-current"))
                 result)
            ;; The task owns a fresh worktree on a branch StagePullRequest accepts; the
            ;; unrelated issue's task works elsewhere.
            (should (string-prefix-p (concat root ".worktrees/") dir))
            (should (string-prefix-p "niwa/task-" branch))
            (should-not (equal dir (buffer-local-value 'default-directory (task-buffer "issue:9"))))
            (niwa-pub-test--commit dir "hello.py" "VERSION = 1\n" "add version")
            (with-current-buffer buffer
              (niwa-tool-stage-pr--handle
               (lambda (r) (setq result r))
               (list :connection connection :thread_id "issue:7" :branch branch
                     :title "Add version" :body "Adds VERSION." :tests "ok")))
            (let* ((id (plist-get (json-parse-string (plist-get result :result) :object-type 'plist)
                                  :publication_id))
                   (hash (plist-get (niwa-publication-view workspace id) :hash)))
              (should (null (niwa-pub-test-adapter-calls adapter)))
              (niwa-publication-approve workspace id hash)
              (should (eq 'published (niwa-publication-publish workspace id)))
              (should (= 1 (length (niwa-pub-test-adapter-calls adapter)))))
            ;; The new PR thread belongs to the issue's task; its review needs no mention.
            (should (equal task (niwa-workspace-inbox-route workspace connection "pr:2")))
            (with-temp-file (expand-file-name "hello.py" dir) (insert "unfinished edit\n"))
            (event "pr:2" "review")
            (with-current-buffer buffer (should (member "InboxLookup" (mapcar #'gptel-tool-name gptel-tools))))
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
              (setq wakes nil)
              (dolist (next '(("pr:2" "review-2") ("issue:9" "other-2") ("pr:2" "review-3")))
                (event (car next) (cadr next)))
              (should (equal (list task other task) (reverse wakes)))
              ;; While a turn on the review task is open, a further review waits for it: the task
              ;; is not offered a second turn, and the unrelated task is not held up either.
              (let ((session (buffer-local-value 'niwa--session buffer)))
                (with-current-buffer buffer
                  (setq-local niwa--current-request (niwa-request--create :session session :id "open-turn")))
                (event "pr:2" "review-4")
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
