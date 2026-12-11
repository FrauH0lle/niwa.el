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

(defun niwa-stage-reply-test--await-claim (workspace connection event-id)
  "Wait until EVENT-ID for CONNECTION in WORKSPACE is claimed."
  (niwa-test--await 5 (format "Event %s was never claimed" event-id)
    (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection event-id)
                            :phase))))

(defun niwa-stage-reply-test--set-guidance (workspace connection guidance)
  "Accept GUIDANCE as CONNECTION's public reply guidance in WORKSPACE."
  (let ((settings (copy-tree (niwa-workspace-inbox-connection-settings workspace connection))))
    (setf (plist-get settings :outbox) (append (list :reply_permission 'allow)
                                               (when guidance (list :reply_guidance guidance))))
    (niwa-workspace-inbox-commit-settings workspace connection settings)))

(defun niwa-stage-reply-test--call (connection event-ref text)
  "Call StageReply for CONNECTION's EVENT-REF with TEXT and return the parsed result."
  (let (result)
    (niwa-tool-stage-reply--handle (lambda (r) (setq result r))
                                 (list :connection connection :event_ref event-ref :text text))
    (json-parse-string (plist-get result :result) :object-type 'plist)))

;; Staging after a guidance stop needs a later model response, after the
;; guidance state is delivered as context; the engine acceptance tests cover
;; that (`niwa-admission-test--reply-guidance').  These direct calls check
;; only the stop and the first-mail guidance it relies on.

(defmacro niwa-stage-reply-test--with-delivered-guidance (event thread &rest body)
  "Deliver EVENT on THREAD with configured guidance, then run BODY in its task.
The guidance rides the task's first Inbox mail in a realized request."
  (declare (indent 2))
  `(progn
     (niwa-stage-reply-test--set-guidance workspace connection "GUIDANCE-OLD: always sign as the bot.")
     (niwa-workspace-inbox-submit
      workspace connection (list :event-id ,event :thread-id ,thread :facts '(:author "alice" :body "Hello"))
      #'ignore)
     (niwa-stage-reply-test--await-claim workspace connection ,event)
     (niwa-test--await 5 "Guidance never reached the engine"
       (cl-some (lambda (payload) (string-search "GUIDANCE-OLD" payload)) payloads))
     (with-current-buffer (cadr (niwa-workspace-inbox-session-status
                                 workspace (niwa-workspace-inbox-route workspace connection ,thread)))
       ,@body)))

(niwa-deftest niwa-tool-stage-reply/cleared-guidance-stops-staging-once
  (:doc "Review blocker #3: after the owner clears accepted guidance, a
session that was given it must learn the old guidance no longer applies.  Its
next StageReply stages nothing and says so, without repeating the old text.")
  (niwa-inbox-test--with-workspace
    (niwa-stage-reply-test--with-delivered-guidance "ev-cleared" "th-cleared"
      (should (eq t (plist-get (niwa-stage-reply-test--call connection "ev-cleared" "First.") :staged)))
      (niwa-stage-reply-test--set-guidance workspace connection nil)
      (let ((net (niwa-stage-reply-test--call connection "ev-cleared" "Second.")))
        (should (eq :false (plist-get net :staged)))
        (should (string-search "no longer applies" (plist-get net :message)))
        (should-not (string-search "GUIDANCE-OLD" (plist-get net :message))))
      (should (= 1 (length (niwa-workspace-outbox-sends workspace)))))))

(niwa-deftest niwa-tool-stage-reply/guidance-precedes-staging
  (:doc "Configured guidance rides the first Inbox mail, so the responsible
session's first StageReply stages.  After the owner changes the guidance, the
next call stages nothing.")
  (niwa-inbox-test--with-workspace
    (niwa-stage-reply-test--with-delivered-guidance "ev-guide" "th-guide"
      (should (eq t (plist-get (niwa-stage-reply-test--call connection "ev-guide" "First.") :staged)))
      (niwa-stage-reply-test--set-guidance workspace connection "GUIDANCE-TWO: never promise dates.")
      (let ((net (niwa-stage-reply-test--call connection "ev-guide" "Second.")))
        (should (eq :false (plist-get net :staged)))
        (should (string-search "Nothing was staged" (plist-get net :message))))
      (should (= 1 (length (niwa-workspace-outbox-sends workspace)))))))

(niwa-deftest niwa-tool-stage-reply/no-guidance-changes-nothing
  (:doc "Without guidance, mail announces nothing, and the first StageReply
stops to say no guidance applies.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection '(:event-id "ev-plain" :thread-id "th-plain" :facts (:author "alice" :body "Plain"))
     #'ignore)
    (niwa-stage-reply-test--await-claim workspace connection "ev-plain")
    (niwa-test--await 5 "Event never reached the engine"
      (cl-some (lambda (payload) (string-search "Plain" payload)) payloads))
    ;; Absence is never announced in mail.  Bind the match so a failure does
    ;; not print every payload.
    (let ((guided (cl-some (lambda (payload) (or (string-search "No public reply guidance" payload)
                                                 (string-search "Public reply guidance from the owner" payload)))
                           payloads)))
      (should-not guided))
    (with-current-buffer (cadr (niwa-workspace-inbox-session-status
                                workspace (niwa-workspace-inbox-route workspace connection "th-plain")))
      (let ((net (niwa-stage-reply-test--call connection "ev-plain" "Hi.")))
        (should (eq :false (plist-get net :staged)))
        (should (string-search "No public reply guidance" (plist-get net :message))))
      (should-not (niwa-workspace-outbox-sends workspace)))))

(niwa-deftest niwa-tool-stage-reply/responsible-session-stages-and-delivers ()
  (niwa-inbox-test--with-workspace
    (niwa-stage-reply-test--set-guidance workspace connection "GUIDANCE-DELIVERY: be brief.")
    (niwa-recording-test--offer
     (niwa-recording-test--start workspace connection)
     '(:event-id "ev-reply" :thread-id "th-reply"
       :facts (:author "alice" :body "Please check this")))
    (niwa-stage-reply-test--await-claim workspace connection "ev-reply")
    (niwa-test--await 5 "Guidance never reached the engine"
      (cl-some (lambda (payload) (string-search "GUIDANCE-DELIVERY" payload)) payloads))
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-reply"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id)))
           result)
      (should buffer)
      (with-current-buffer buffer
        (niwa-tool-stage-reply--handle
         (lambda (r) (setq result r))
         (list :connection connection :event_ref "ev-reply" :text "Working on it now.")))
      (should result)
      (let ((payload (plist-get result :result)))
        (should (string-match-p "\"staged\":true" payload))
        (let ((id (plist-get (json-parse-string payload :object-type 'plist) :send_id)))
          (niwa-test--await 5 "StageReply did not settle on the connector"
            (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace id) :status))))))))

(niwa-deftest niwa-tool-stage-reply/other-session-is-refused ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-other" :thread-id "th-other" :facts (:author "alice"))
     #'ignore)
    (niwa-stage-reply-test--await-claim workspace connection "ev-other")
    ;; The owner chat is a real session in this workspace but never the task
    ;; the event routed to.
    (with-current-buffer (niwa-coordination-chat workspace)
      (should-error
       (niwa-tool-stage-reply--handle
        #'ignore (list :connection connection :event_ref "ev-other" :text "Not mine to answer."))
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
    (let ((adapter (niwa-recording-test--start workspace connection)))
      (niwa-recording-test--offer
       adapter '(:event-id "ev-one-way" :facts (:author "alice" :body "One-way fixture")))
      (niwa-test--await 5 "Threadless input did not reach the engine" payloads)
      (should (string-search "One-way fixture" (car payloads)))
      (let ((names (mapcar (lambda (tool) (plist-get tool :name))
                           (plist-get (read (car payloads)) :tools))))
        (should (member "Read" names))
        (should (member "Delegate" names))
        (should-not (member "StageReply" names)))
      (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-one-way"))
             (buffer (cadr (niwa-workspace-inbox-session-status
                            workspace (plist-get receipt :recipient)))))
        (with-current-buffer buffer
          (let ((refusal (should-error (niwa-tool-stage-reply--handle
                                        #'ignore (list :connection connection :event_ref "ev-one-way" :text "No target"))
                                       :type 'user-error)))
            (should (string-search "no reply destination" (error-message-string refusal))))))
      (should-not (niwa-workspace-outbox-sends workspace))
      (should-not (niwa-recording-test--posts adapter)))))

;;; Rebind authority: a retained-root reuse never lets a new rule answer an old event

(niwa-deftest niwa-tool-stage-reply/old-event-ref-refused-after-release-and-rematch
  (:doc "A thread released and rematched back into its own still-live root
under a fresh epoch must not let the model answer the OLD event
through that new authority: only the event's own admission epoch,
not merely being \"the responsible session\" (identical either way, since
the very same root was reused), decides this.  The new event's own ref
still reaches the same recording receiver normally.")
  (niwa-inbox-test--with-workspace
    (niwa-recording-test--start workspace connection)
    ;; Configured guidance rides the root's first Inbox mail.
    (niwa-stage-reply-test--set-guidance workspace connection "GUIDANCE-REBIND: be brief.")
    (let ((niwa-coordination-test--answers '("First finished.")))
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-old" :thread-id "th-rebind" :facts (:author "alice" :body "First"))
       #'ignore)
      (niwa-stage-reply-test--await-claim workspace connection "ev-old")
      (let ((first (niwa-workspace-inbox-route workspace connection "th-rebind")))
        (niwa-test--await 5 "First turn did not finish before rematch"
          (not (niwa-turn-busy-p (niwa-coordination--live-buffer first))))))
    (let* ((original (niwa-workspace-inbox-route workspace connection "th-rebind"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace original))))
      (niwa-workspace-inbox-release workspace connection "th-rebind")
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-new" :thread-id "th-rebind" :facts (:author "alice" :body "Second"))
       #'ignore)
      (niwa-stage-reply-test--await-claim workspace connection "ev-new")
      ;; Reused the very same retained live root -- not a duplicate task.
      (should (equal original (niwa-workspace-inbox-route workspace connection "th-rebind")))
      (with-current-buffer buffer
        (should-error
         (niwa-tool-stage-reply--handle
          #'ignore (list :connection connection :event_ref "ev-old" :text "Answering the old one."))
         :type 'user-error)
        (let (result)
          (niwa-tool-stage-reply--handle
           (lambda (r) (setq result r))
           (list :connection connection :event_ref "ev-new" :text "Answering the new one."))
          (should result)
          (should (string-match-p "\"staged\":true" (plist-get result :result))))))))

(niwa-deftest niwa-tool-stage-reply/missing-event-epoch-is-refused
  (:doc "Negative control: an event with no stamped admission epoch at
all is refused exactly like a mismatched one, never treated as implicitly
current.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-nogen" :thread-id "th-nogen" :facts (:author "alice"))
     #'ignore)
    (niwa-stage-reply-test--await-claim workspace connection "ev-nogen")
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-nogen"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      (let ((thread (niwa-workspace-inbox--thread-record workspace connection "th-nogen")))
        (niwa-workspace-inbox--tx
         workspace connection "th-nogen" (plist-get thread :rev)
         (lambda (record)
           (setf (plist-get (car (plist-get record :events)) :epoch) nil)
           record)))
      (with-current-buffer buffer
        (should-error
         (niwa-tool-stage-reply--handle
          #'ignore (list :connection connection :event_ref "ev-nogen" :text "Should be refused."))
         :type 'user-error)))))

(niwa-deftest niwa-tool-stage-reply/same-event-in-two-connections (:quiet t)
  (niwa-inbox-test--with-workspace
    (let ((other "other-forge") (event "provider-local-id"))
      (setq niwa-coordination-test--answers '("First received." "Second received."))
      (niwa-workspace-inbox-write-settings
       workspace other '(:source ("other-forge") :inbox (:start_rules ((:name "alice" :when (:author "alice"))))))
      (niwa-stage-reply-test--set-guidance workspace connection "First forge guidance.")
      (niwa-stage-reply-test--set-guidance workspace other "Second forge guidance.")
      (niwa-workspace-inbox-submit
       workspace connection (list :event-id event :thread-id "first" :facts '(:author "alice")) #'ignore)
      (niwa-stage-reply-test--await-claim workspace connection event)
      (let* ((id (niwa-workspace-inbox-route workspace connection "first"))
             (buffer (cadr (niwa-workspace-inbox-session-status workspace id))))
        (niwa-test--await 5 "The first turn did not settle" (not (niwa-turn-busy-p buffer)))
        (niwa-workspace-inbox-bind-owner-task workspace other "second" id)
        (niwa-workspace-inbox-submit
         workspace other (list :event-id event :thread-id "second" :facts '(:author "alice")) #'ignore)
        (niwa-stage-reply-test--await-claim workspace other event)
        (niwa-test--await 5 "The second turn did not settle" (not (niwa-turn-busy-p buffer)))
        (with-current-buffer buffer
          (dolist (name (list connection other))
            (let (result)
              (niwa-tool-stage-reply--handle
               (lambda (r) (setq result r))
               (list :connection name :event_ref event :text name :keep_as_draft t))
              (should (eq t (plist-get (json-parse-string (plist-get result :result) :object-type 'plist)
                                       :staged))))))
        (let ((destinations (mapcar (lambda (draft) (cons (plist-get draft :connection)
                                                        (plist-get draft :thread-id)))
                                    (niwa-workspace-outbox-sends workspace))))
          (should (= (length destinations) 2))
          (should (member (cons connection "first") destinations))
          (should (member (cons other "second") destinations)))
        (dolist (name (list connection other))
          (let ((reference (format "[connection: %s; event_ref: %s]" name event)))
            (should (and (cl-some (lambda (payload) (string-search reference payload)) payloads) t))))))))

(provide 'test-niwa-tool-stage-reply)
;;; test-niwa-tool-stage-reply.el ends here
