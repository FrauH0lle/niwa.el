;;; test-niwa-tool-stage-reply.el --- StageReply tool behavioral tests -*- lexical-binding: t -*-

;;; Commentary:
;; The vertical slice: a real Inbox-dispatched task session calls StageReply
;; for the event that started it.  This proves the committed receipt's
;; thread-id survives mailbox settlement -- the tool reads back its own
;; responsible-session check from durable state, not from a value the test
;; reconstructed.

;;; Code:

(require 'niwa-tool-stage-reply)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(defun niwa-stage-reply-test--await-receipt (workspace connection event-id status)
  "Wait until EVENT-ID's receipt for CONNECTION in WORKSPACE reaches STATUS."
  (niwa-test--await 5 (format "Receipt for %s never reached %s" event-id status)
    (eq status (plist-get (niwa-workspace-inbox-find-receipt workspace connection event-id)
                          :status))))

(niwa-deftest niwa-tool-stage-reply/responsible-session-stages-and-delivers ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-outbox-register-adapter workspace connection adapter)
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-reply" :thread-id "th-reply"
       :facts (:author "alice" :body "Please check this"))
     #'ignore)
    (niwa-stage-reply-test--await-receipt workspace connection "ev-reply" 'committed)
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-reply"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id)))
           result)
      (should buffer)
      (with-current-buffer buffer
        (niwa-tool-stage-reply--handle
         (lambda (r) (setq result r))
         (list :event_ref "ev-reply" :text "Working on it now.")))
      (should result)
      (let ((payload (plist-get result :result)))
        (should (string-match-p "\"staged\":true" payload))
        (should (string-match-p "\"status\":\"sent\"" payload))))))

(niwa-deftest niwa-tool-stage-reply/other-session-is-refused ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-other" :thread-id "th-other" :facts (:author "alice"))
     #'ignore)
    (niwa-stage-reply-test--await-receipt workspace connection "ev-other" 'committed)
    ;; The owner chat is a real session in this workspace but never the task
    ;; the event routed to.
    (with-current-buffer (niwa-coordination-chat workspace)
      (should-error
       (niwa-tool-stage-reply--handle
        #'ignore (list :event_ref "ev-other" :text "Not mine to answer."))
       :type 'user-error))))

(niwa-deftest niwa-tool-stage-reply/ordinary-chat-never-sees-it ()
  (niwa-inbox-test--with-workspace
    ;; The owner chat is an ordinary niwa-implement session with no Inbox
    ;; dispatch of its own: it must neither actively nor discoverably see
    ;; StageReply, which would otherwise always fail there anyway.
    (with-current-buffer (niwa-coordination-chat workspace)
      (should-not (cl-some (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                           gptel-tools))
      (should-not (cl-find '("niwa" "StageReply") (niwa-session-tool-catalog niwa--session)
                          :key #'car :test #'equal)))))

(niwa-deftest niwa-tool-stage-reply/threadless-input-has-no-destination ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-outbox-register-adapter workspace connection adapter)
    (niwa-workspace-inbox-submit
     workspace connection '(:event-id "ev-one-way" :facts (:author "alice" :body "One-way fixture"))
     #'ignore)
    (niwa-stage-reply-test--await-receipt workspace connection "ev-one-way" 'committed)
    (niwa-test--await 5 "Threadless input did not reach the engine" payloads)
    (should (string-search "One-way fixture" (car payloads)))
    (should-not (string-search "StageReply" (car payloads)))
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-one-way"))
           (buffer (cadr (niwa-workspace-inbox-session-status
                          workspace (plist-get receipt :recipient-id)))))
      (with-current-buffer buffer
        (let ((refusal (should-error (niwa-tool-stage-reply--handle
                                      #'ignore (list :event_ref "ev-one-way" :text "No target"))
                                     :type 'user-error)))
          (should (string-search "no reply destination" (error-message-string refusal))))))
    (should-not (niwa-workspace-outbox-sends workspace))
    (should-not (niwa-recording-adapter-sent adapter))))

;;; Rebind authority: a retained-root reuse never lets a new rule answer an old event

(niwa-deftest niwa-tool-stage-reply/old-event-ref-refused-after-release-and-rematch
  (:doc "A thread released and rematched back into its own still-live root
under a fresh generation must not let the model answer the OLD event
through that new authority: only the event's own admission generation,
not merely being \"the responsible session\" (identical either way, since
the very same root was reused), decides this.  The new event's own ref
still reaches the same recording receiver normally.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-outbox-register-adapter workspace connection adapter)
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-old" :thread-id "th-rebind" :facts (:author "alice" :body "First"))
     #'ignore)
    (niwa-stage-reply-test--await-receipt workspace connection "ev-old" 'committed)
    (let* ((original (niwa-workspace-inbox-route workspace connection "th-rebind"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace original))))
      (niwa-workspace-inbox-release workspace connection "th-rebind")
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-new" :thread-id "th-rebind" :facts (:author "alice" :body "Second"))
       #'ignore)
      (niwa-stage-reply-test--await-receipt workspace connection "ev-new" 'committed)
      ;; Reused the very same retained live root -- not a duplicate task.
      (should (equal original (niwa-workspace-inbox-route workspace connection "th-rebind")))
      (with-current-buffer buffer
        (should-error
         (niwa-tool-stage-reply--handle
          #'ignore (list :event_ref "ev-old" :text "Answering the old one."))
         :type 'user-error)
        (let (result)
          (niwa-tool-stage-reply--handle
           (lambda (r) (setq result r))
           (list :event_ref "ev-new" :text "Answering the new one."))
          (should result)
          (should (string-match-p "\"staged\":true" (plist-get result :result))))))))

(niwa-deftest niwa-tool-stage-reply/missing-generation-receipt-is-refused
  (:doc "Negative control: a receipt with no stamped admission generation at
all is refused exactly like a mismatched one, never treated as implicitly
current.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-nogen" :thread-id "th-nogen" :facts (:author "alice"))
     #'ignore)
    (niwa-stage-reply-test--await-receipt workspace connection "ev-nogen" 'committed)
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-nogen"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      (niwa-workspace-inbox--write-receipt
       workspace (plist-put
                  (copy-sequence
                   (niwa-workspace-inbox-find-receipt workspace connection "ev-nogen"))
                  :generation nil))
      (with-current-buffer buffer
        (should-error
         (niwa-tool-stage-reply--handle
          #'ignore (list :event_ref "ev-nogen" :text "Should be refused."))
         :type 'user-error)))))

(provide 'test-niwa-tool-stage-reply)
;;; test-niwa-tool-stage-reply.el ends here
