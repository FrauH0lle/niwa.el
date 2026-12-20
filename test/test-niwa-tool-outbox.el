;;; test-niwa-tool-outbox.el --- Outbox tool behavioral tests -*- lexical-binding: t -*-

;;; Commentary:
;; The vertical slice: a real Inbox-dispatched task session calls Outbox
;; for the event that started it.  This proves the committed receipt's
;; thread-id survives mailbox settlement -- the tool reads back its own
;; responsible-session check from durable state, not from a value the test
;; reconstructed.

;;; Code:

(require 'niwa-tool-outbox)
(require 'niwa-pipeline)
(require 'niwa-tools)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(defmacro niwa-outbox-test--with-package (&rest body)
  "Run BODY with a locally installed recording connector."
  (declare (indent 0))
  `(niwa-inbox-test--with-workspace
     (niwa-test--with-captured-messages nil (niwa-connector-install niwa-recording-test--root))
     (niwa-workspace-inbox-commit-settings workspace connection (plist-put settings :source '("recording")))
     ,@body))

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
  "Call Outbox for CONNECTION's EVENT-REF with TEXT and return the parsed result."
  (let (result)
    (niwa-tool-outbox--handle (lambda (r) (setq result r))
                                 (list :operation "reply" :connection connection :event_ref event-ref :text text))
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

(niwa-deftest niwa-tool-outbox/cleared-guidance-stops-staging-once
  (:doc "Review blocker #3: after the owner clears accepted guidance, a
session that was given it must learn the old guidance no longer applies.  Its
next Outbox stages nothing and says so, without repeating the old text.")
  (niwa-outbox-test--with-package
    (niwa-stage-reply-test--with-delivered-guidance "ev-cleared" "th-cleared"
      (should (eq t (plist-get (niwa-stage-reply-test--call connection "ev-cleared" "First.") :staged)))
      (niwa-stage-reply-test--set-guidance workspace connection nil)
      (let ((net (niwa-stage-reply-test--call connection "ev-cleared" "Second.")))
        (should (eq :false (plist-get net :staged)))
        (should (string-search "no longer applies" (plist-get net :message)))
        (should-not (string-search "GUIDANCE-OLD" (plist-get net :message))))
      (should (= 1 (length (niwa-workspace-outbox-sends workspace)))))))

(niwa-deftest niwa-tool-outbox/guidance-precedes-staging
  (:doc "Configured guidance rides the first Inbox mail, so the responsible
session's first Outbox stages.  After the owner changes the guidance, the
next call stages nothing.")
  (niwa-outbox-test--with-package
    (niwa-stage-reply-test--with-delivered-guidance "ev-guide" "th-guide"
      (should (eq t (plist-get (niwa-stage-reply-test--call connection "ev-guide" "First.") :staged)))
      (niwa-stage-reply-test--set-guidance workspace connection "GUIDANCE-TWO: never promise dates.")
      (let ((net (niwa-stage-reply-test--call connection "ev-guide" "Second.")))
        (should (eq :false (plist-get net :staged)))
        (should (string-search "Nothing was staged" (plist-get net :message))))
      (should (= 1 (length (niwa-workspace-outbox-sends workspace)))))))

(niwa-deftest niwa-tool-outbox/no-guidance-changes-nothing
  (:doc "Without guidance, mail announces nothing, and the first Outbox
stops to say no guidance applies.")
  (niwa-outbox-test--with-package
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

(defun niwa-outbox-test--call (success &rest args)
  "Run Outbox with ARGS and check expected SUCCESS."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure "outbox") (lambda (value) (setq outcome value)) args)
    (niwa-test--await 5 "Outbox did not settle" outcome)
    (ert-info ((format "%S: %S" args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (if success (json-parse-string (plist-get outcome :result) :object-type 'plist)
        (plist-get outcome :result)))))

(niwa-deftest niwa-tool-outbox/installed-reply
  (:doc "Render verified replies and deliver only the staged one")
  (niwa-outbox-test--with-package
    (niwa-stage-reply-test--with-delivered-guidance "ev-local" "thread"
      (should (member "outbox" (mapcar #'gptel-tool-name gptel-tools)))
      (dolist (retired '("StageReply" "StagePullRequest"))
        (should-not (niwa-tool-ensure retired)))
      (niwa-outbox-test--call nil :operation "reply" :connection connection :event_ref "ev-local" :text "Mixed"
                              :thread (format "workspace://inbox/%s/threads/thread" connection))
      (should-not (niwa-workspace-outbox-sends workspace))
      (let* ((args (list :operation "reply" :connection connection :event_ref "ev-local" :text "Exact."))
             (draft-args (append '(:keep_as_draft t) args))
             (private (apply #'niwa-outbox-test--call t draft-args))
             (staged (apply #'niwa-outbox-test--call t args)))
        (should (equal "draft-only" (plist-get private :status)))
        (should (equal (format "workspace://inbox/%s/threads/thread" connection) (plist-get private :thread)))
        (should (equal "staged" (plist-get staged :status)))
        (dolist (record (list private staged))
          (let* ((args (if (eq record private) draft-args args))
                 (parent (list :expression (prin1-to-string `(niwa-call-tool "outbox" ,@args))))
                 (body (json-serialize record))
                 (child (list :tool "outbox" :args args :status 'success :result body))
                 (data (list :kind 'eval :status 'success :direct-tool "outbox" :calls (list child)))
                 (tool (niwa-tool-ensure "eval"))
                 (unverified (niwa-view--invoke-renderer tool data nil "Result: ...")))
            (should (string-prefix-p "eval:" (plist-get unverified :header)))
            (dolist (render (list (niwa-view--invoke-renderer (niwa-tool-ensure "outbox") nil args body)
                                  (niwa-view--invoke-renderer tool data parent "Result: ...")))
              (should (string-search (concat "outbox: reply · " (plist-get record :status)) (plist-get render :header)))
              (should (string-search "threads/thread" (plist-get render :header)))
              (should (string-search (concat "Send ID: " (plist-get record :send_id))
                                     (plist-get render :body))))))
        (should-not (niwa-workspace-outbox-adapter workspace connection))
        (let ((adapter (niwa-recording-test--start workspace connection)))
          (niwa-test--await 5 "Queued reply not delivered" (niwa-recording-test--posts adapter))
          (pcase-let ((`(,post) (niwa-recording-test--posts adapter)))
            (should (equal "Exact." (plist-get post :text)))
            (should (equal (plist-get staged :send_id) (plist-get post :send_id)))))))))

(niwa-deftest niwa-tool-outbox/interrupted-after-post (:quiet t)
  (niwa-outbox-test--with-package
    (niwa-stage-reply-test--with-delivered-guidance "ev-lost" "crash-unconfirmed"
      (let* ((adapter (niwa-recording-test--start workspace connection))
             (reply (niwa-outbox-test--call t :operation "reply" :connection connection
                                            :event_ref "ev-lost" :text "Once"))
             (id (plist-get reply :send_id)))
        (niwa-test--await 10 "Missing status check after interruption"
          (and (seq-find (lambda (row) (equal "status" (plist-get row :type)))
                         (niwa-recording-test--input adapter))
               (eq 'unknown (plist-get (niwa-workspace-outbox-find-send workspace id) :status))))
        (niwa-recording-test--stop adapter)
        (setq adapter (niwa-recording-test--start workspace connection))
        (niwa-workspace-outbox-replay workspace adapter connection)
        (let ((saved (niwa-workspace-outbox-find-send workspace id)))
          (should (eq 'unknown (plist-get saved :status)))
          (should-not (plist-get saved :chat-receipt)))
        (should (equal (list id) (mapcar (lambda (post) (plist-get post :send_id))
                                         (niwa-recording-test--posts adapter))))
        (should (= 1 (cl-count "send" (niwa-recording-test--input adapter)
                               :key (lambda (row) (plist-get row :type)) :test #'equal)))))))

(niwa-deftest niwa-tool-outbox/current-connector-limits (:quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((package (file-name-concat (niwa-workspace-root workspace) "fixture"))
           (manifest (file-name-concat package "niwa-connector.json")))
      (copy-directory niwa-recording-test--root package)
      (let ((data (with-temp-buffer (insert-file-contents manifest) (json-parse-buffer))))
        (remhash "outbox_actions" data)
        (with-temp-file manifest (insert (json-serialize data))))
      (niwa-connector-install package)
      (niwa-workspace-inbox-commit-settings workspace connection (plist-put settings :source '("recording")))
      (niwa-stage-reply-test--with-delivered-guidance "ev-limit" "thread"
        (let* ((args (list :operation "reply" :connection connection :event_ref "ev-limit" :text "long"))
               (refusal (apply #'niwa-outbox-test--call nil args)) id)
          (should (string-search "owner" refusal))
          (should (string-search "M-x niwa-connector-update" refusal))
          (should-not (niwa-workspace-outbox-sends workspace))
          (copy-file (file-name-concat niwa-recording-test--root "niwa-connector.json") manifest t)
          (niwa-connector-update "recording")
          (setq id (plist-get (apply #'niwa-outbox-test--call t args) :send_id))
          (let ((data (with-temp-buffer (insert-file-contents manifest) (json-parse-buffer))))
            (dolist (action '("{\"effect\":\"post\",\"inputs\":{}}"
                              "{\"effect\":\"reply\",\"inputs\":{\"text\":3}}"
                              "{\"effect\":\"reply\",\"inputs\":{\"event_ref\":\"string\",\"text\":0}}"
                              "{\"effect\":\"reply\",\"inputs\":{\"event_ref\":\"string\",\"text\":3,\"branch\":\"string\"}}"
                              "{\"effect\":\"reply\",\"inputs\":{\"event_ref\":\"string\",\"text\":3}}"))
              (puthash "outbox_actions" (json-parse-string (concat "{\"comment\":" action "}")) data)
              (with-temp-file manifest (insert (json-serialize data)))
              (unless (equal action "{\"effect\":\"reply\",\"inputs\":{\"event_ref\":\"string\",\"text\":3}}")
                (should-error (niwa-connector-read-package package)))))
          (niwa-connector-update "recording")
          (let (outcome)
            (niwa-pipeline-run-tool-outcome
             (niwa-tool-ensure "read") (lambda (value) (setq outcome value))
             (list :file_path (concat "workspace://connections/" connection)))
            (niwa-test--await 5 "Missing connection" outcome)
            (dolist (word '("comment" "reply" "event_ref" "text" "3"))
              (should (string-search word (plist-get outcome :result)))))
          (apply #'niwa-outbox-test--call nil args)
          (setf (plist-get args :operation) "comment")
          (should (string-search "at most 3 characters" (apply #'niwa-outbox-test--call nil args)))
          (let ((guess (niwa-outbox-test--call nil :operation "comment" :connection connection
                                               :event_ref "guessed" :text "long")))
            (should (string-search "no inbox event" guess))
            (should-not (string-search "3 characters" guess)))
          (dolist (extra '((:title "not a publication") (:keep_as_draft t)))
            (apply #'niwa-outbox-test--call nil :operation "comment" :connection connection :event_ref "ev-limit"
                   :text "ok" extra))
          (let ((adapter (niwa-connector-start workspace connection
                                               (niwa-connector-read-package
                                                (file-name-concat niwa-user-dir "connectors" "recording"))
                                               (make-hash-table :test #'equal))))
            (niwa-test--await 5 "Sender never started" (niwa-workspace-adapter-available-p adapter))
            (should (eq 'draft-only-narrowed (plist-get (niwa-workspace-outbox-find-send workspace id) :status)))
            (should-not (niwa-recording-test--posts adapter))
            (should (= 1 (length (niwa-workspace-outbox-sends workspace))))
            (niwa-outbox-test--call t :operation "comment" :connection connection :event_ref "ev-limit" :text "ok")
            (niwa-test--await 5 "Short reply never arrived" (niwa-recording-test--posts adapter))
            (should (equal '("ok") (mapcar (lambda (r) (plist-get r :text)) (niwa-recording-test--posts adapter))))))))))

(niwa-deftest niwa-tool-outbox/responsible-session-stages-and-delivers ()
  (niwa-outbox-test--with-package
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
        (niwa-tool-outbox--handle
         (lambda (r) (setq result r))
         (list :operation "reply" :connection connection :event_ref "ev-reply" :text "Working on it now.")))
      (should result)
      (let ((payload (plist-get result :result)))
        (should (string-match-p "\"staged\":true" payload))
        (let ((id (plist-get (json-parse-string payload :object-type 'plist) :send_id)))
          (niwa-test--await 5 "Outbox did not settle on the connector"
            (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace id) :status))))))))

(niwa-deftest niwa-tool-outbox/other-session-is-refused ()
  (niwa-outbox-test--with-package
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-other" :thread-id "th-other" :facts (:author "alice"))
     #'ignore)
    (niwa-stage-reply-test--await-claim workspace connection "ev-other")
    ;; The owner chat is a real session in this workspace but never the task
    ;; the event routed to.
    (with-current-buffer (niwa-coordination-chat workspace)
      (should-error
       (niwa-tool-outbox--handle
        #'ignore (list :operation "reply" :connection connection :event_ref "ev-other" :text "Not mine to answer."))
       :type 'user-error))))

(niwa-deftest niwa-tool-outbox/ordinary-chat-never-sees-it ()
  (niwa-outbox-test--with-package
    ;; The owner chat is an ordinary niwa-standard session with no Inbox
    ;; dispatch of its own: it must neither actively nor discoverably see
    ;; Outbox, which would otherwise always fail there anyway.
    (with-current-buffer (niwa-coordination-chat workspace)
      (should-not (cl-some (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                           gptel-tools))
      (should-not (cl-find '("niwa" "outbox") (niwa-session-tool-catalog niwa--session)
                          :key #'car :test #'equal)))))

(niwa-deftest niwa-tool-outbox/threadless-input-has-no-destination ()
  (niwa-outbox-test--with-package
    (let ((niwa-preset-extra-tool-specs '((niwa-standard (:tool "delegate"))))
          (adapter (niwa-recording-test--start workspace connection)))
      (niwa-recording-test--offer
       adapter '(:event-id "ev-one-way" :facts (:author "alice" :body "One-way fixture")))
      (niwa-test--await 5 "Threadless input did not reach the engine" payloads)
      (should (string-search "One-way fixture" (car payloads)))
      (let ((names (mapcar (lambda (tool) (plist-get tool :name))
                           (plist-get (read (car payloads)) :tools))))
        (should (member "read" names))
        (should (member "delegate" names))
        (should-not (member "outbox" names)))
      (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-one-way"))
             (buffer (cadr (niwa-workspace-inbox-session-status
                            workspace (plist-get receipt :recipient)))))
        (with-current-buffer buffer
          (let ((refusal (should-error (niwa-tool-outbox--handle
                                        #'ignore (list :operation "reply" :connection connection :event_ref "ev-one-way" :text "No target"))
                                       :type 'user-error)))
            (should (string-search "no reply destination" (error-message-string refusal))))))
      (should-not (niwa-workspace-outbox-sends workspace))
      (should-not (niwa-recording-test--posts adapter)))))

;;; Rebind authority: a retained-root reuse never lets a new rule answer an old event

(niwa-deftest niwa-tool-outbox/old-event-ref-refused-after-release-and-rematch
  (:doc "A thread released and rematched back into its own still-live root
under a fresh epoch must not let the model answer the OLD event
through that new authority: only the event's own admission epoch,
not merely being \"the responsible session\" (identical either way, since
the very same root was reused), decides this.  The new event's own ref
still reaches the same recording receiver normally.")
  (niwa-outbox-test--with-package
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
         (niwa-tool-outbox--handle
          #'ignore (list :operation "reply" :connection connection :event_ref "ev-old" :text "Answering the old one."))
         :type 'user-error)
        (let (result)
          (niwa-tool-outbox--handle
           (lambda (r) (setq result r))
           (list :operation "reply" :connection connection :event_ref "ev-new" :text "Answering the new one."))
          (should result)
          (should (string-match-p "\"staged\":true" (plist-get result :result))))))))

(niwa-deftest niwa-tool-outbox/missing-event-epoch-is-refused
  (:doc "Negative control: an event with no stamped admission epoch at
all is refused exactly like a mismatched one, never treated as implicitly
current.")
  (niwa-outbox-test--with-package
    (let ((niwa-coordination-test--answers '("Received.")) acknowledged)
      (niwa-stage-reply-test--set-guidance workspace connection "Be brief.")
      (niwa-workspace-inbox-submit
       workspace connection '(:event-id "ev-nogen" :thread-id "th-nogen" :facts (:author "alice"))
       (lambda (ok) (setq acknowledged ok)))
      (niwa-test--await 5 "Inbox did not acknowledge the event" acknowledged)
      (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-nogen"))
             (buffer (niwa-coordination--live-buffer task-id)))
        (niwa-test--await 5 "Inbox turn did not finish" (and payloads (not (niwa-turn-busy-p buffer))))
        (let* ((thread (niwa-workspace-inbox-thread-record workspace connection "th-nogen"))
               (event (car (plist-get thread :events))))
          (should (= (plist-get event :epoch) (niwa-workspace-inbox-binding-epoch workspace connection "th-nogen")))
          (let ((changed (niwa-workspace-inbox--change-event
                          workspace thread (plist-put (copy-sequence event) :epoch nil))))
            (should changed)
            (unwind-protect
                (with-current-buffer buffer
                  (should (string-search "admission has been superseded"
                                         (niwa-outbox-test--call nil :operation "reply" :connection connection
                                                                 :event_ref "ev-nogen" :text "Refuse this."))))
              (should (niwa-workspace-inbox--change-event workspace changed event))))
          (should-not (niwa-workspace-outbox-sends workspace)))))))

(niwa-deftest niwa-tool-outbox/same-event-in-two-connections (:quiet t)
  (niwa-outbox-test--with-package
    (let ((other "other-forge") (event "provider-local-id"))
      (setq niwa-coordination-test--answers '("First received." "Second received."))
      (niwa-workspace-inbox-write-settings
       workspace other '(:source ("recording") :inbox (:start_rules ((:name "alice" :when (:author "alice"))))))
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
              (niwa-tool-outbox--handle
               (lambda (r) (setq result r))
               (list :operation "reply" :connection name :event_ref event :text name :keep_as_draft t))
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

(provide 'test-niwa-tool-outbox)
;;; test-niwa-tool-outbox.el ends here
