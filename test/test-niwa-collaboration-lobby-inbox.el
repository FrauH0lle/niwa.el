;;; test-niwa-collaboration-lobby-inbox.el --- Lobby task origins from real Inbox admissions -*- lexical-binding: t -*-

;;; Commentary:
;; An owner's task row names how the Inbox started it.  These cases run a
;; real direct admission, which registers no coordination request, and a
;; real Router assignment, which does.

;;; Code:

(require 'niwa-collaboration-lobby)
(require 'niwa-coordination)
(require 'niwa-pending-inputs)
(require 'niwa-tools)
(require 'niwa-tool-delegate)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-router)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'cl-lib)

(defun niwa-lobby-inbox-test--origin (workspace task-id)
  "Return the origin label of owner row TASK-ID in WORKSPACE's lobby listing."
  (let* ((split (niwa-collaboration-lobby--split-coordination
                 workspace (list (list :id task-id :name "Task"))))
         (row (cl-find task-id (cdr split) :key (lambda (r) (plist-get r :id)) :test #'equal)))
    (should (equal "task" (plist-get row :kind)))
    (plist-get row :origin)))

(niwa-deftest niwa-collaboration-lobby--origin/direct-inbox-start
  (:doc "names the rule and direct start of a task the Inbox started without a request")
  (niwa-inbox-test--with-workspace
    (let* ((instance (niwa-recording-test--start workspace connection))
           (_ (niwa-recording-test--offer
               instance '(:event-id "ev-01" :thread-id "th-01" :facts (:author "alice" :body "Fix this"))))
           (task-id (niwa-workspace-inbox-route workspace connection "th-01")))
      (should task-id)
      (should-not (cl-find task-id (niwa-coordination-requests workspace)
                           :key (lambda (r) (plist-get r :recipient-id)) :test #'equal))
      (should (equal "Inbox · recording-01 · rule alice-rule · started directly"
                     (niwa-lobby-inbox-test--origin workspace task-id)))
      (niwa-test--await 5 "First task turn did not reach the provider" payloads)
      (niwa-coordination-test--finish-turn (cadr (niwa-workspace-inbox-session-status workspace task-id)))
      (niwa-recording-test--offer
       instance '(:event-id "ev-02" :thread-id "th-01" :facts (:author "alice" :body "More details")))
      (should (equal "Inbox · bound follow-up · recording-01 · rule alice-rule · started directly"
                     (niwa-lobby-inbox-test--origin workspace task-id))))))

(niwa-deftest niwa-collaboration-lobby--origin/router-assignment
  (:doc "names a Router assignment, and drops the routing facts once the thread moves")
  (niwa-inbox-test--with-workspace
    (let* ((settings (niwa-workspace-inbox-connection-settings workspace connection))
           (inbox (plist-put (copy-sequence (plist-get settings :inbox)) :on_new_thread 'ask-router))
           (destination (cons connection "thread")))
      (niwa-workspace-inbox-commit-settings
       workspace connection (plist-put (plist-put settings :inbox inbox) :source '("recording")))
      (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
        (niwa-workspace-inbox-submit
         workspace connection
         (list :thread-id "thread" :event-id "a" :facts '(:author "alice" :body "ROUTER-LEAD"))
         #'ignore (lambda () t))
        (let* ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
               (chat-id (niwa-session-session-id chat)))
          (niwa-test--await 5 "Router offer not published"
            (cl-some (lambda (mail) (plist-get (plist-get mail :meta) :router))
                     (niwa-agent-control-context-mailbox chat)))
          (with-current-buffer (niwa-session-root-buffer chat)
            (let* ((info (list :buffer (current-buffer) :data (list :messages []) :position (point-max-marker)))
                   (fsm (gptel-make-fsm :info info)))
              (setq-local niwa--current-request
                          (niwa-request--create :session chat :fsm fsm :id "router-proof"))
              (niwa-tools--handle-message-inject fsm)))
          (let* ((request (niwa-coordination-delegate chat "Resume" nil nil destination))
                 (task-id (plist-get request :recipient-id)))
            (niwa-test--await 5 "Assignment was not committed"
              (eq 'awaiting (plist-get (niwa-coordination--get workspace (plist-get request :id)) :status)))
            (should (equal task-id (niwa-workspace-inbox-route workspace connection "thread")))
            (should (equal "Inbox · recording-01 · via Router"
                           (niwa-collaboration-lobby--origin
                            workspace chat-id task-id (niwa-coordination-requests workspace))))
            ;; The thread now belongs to another task: no routing facts.
            (cl-letf (((symbol-function 'niwa-workspace-inbox-session-threads) (lambda (&rest _) nil)))
              (should (equal "Inbox · recording-01"
                             (niwa-collaboration-lobby--origin
                              workspace chat-id task-id (niwa-coordination-requests workspace)))))))))))

(provide 'test-niwa-collaboration-lobby-inbox)
;;; test-niwa-collaboration-lobby-inbox.el ends here
