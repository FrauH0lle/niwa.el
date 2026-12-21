;;; test-niwa-workspace-inbox.el --- Workspace Inbox behavioral tests -*- lexical-binding: t -*-

;;; Commentary:
;; Admission and recovery across interrupted effects, both engines' claim
;; paths, thread ownership, and connection settings.

;;; Code:

(require 'niwa-workspace-inbox)
(require 'niwa-workspace-outbox)
(require 'niwa-connector)
(require 'niwa-coordination)
(require 'niwa-session-artifacts)
(require 'niwa-claude-code-context)
(require 'niwa-claude-code)
(require 'niwa-agent-control)
(require 'niwa-pending-inputs)
(require 'niwa-pipeline)
(require 'niwa-tools)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-inbox-semantic)
(require 'niwa-workspace-router)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'cl-lib)

;;; Fault proof: durable prefixes and changed facts at the real uptake seams.

(defun niwa-inbox-test--uptake (session engine &optional live model-info)
  "Return SESSION's mail text through ENGINE, with LIVE buffer context.
MODEL-INFO represents the model selected for the turn, when supplied."
  (let* ((buffer (and live (niwa-session-root-buffer session)))
         (data (list :messages []))
         (info (append (list :buffer buffer :data data
                             :position (and buffer (with-current-buffer buffer (point-max-marker))))
                       model-info)))
    (if (eq engine 'acp)
        (let ((request (niwa-request--create :session session)))
          (setf (niwa-engine-info request) info)
          (or (niwa-claude-code-context-prepare request t) ""))
      (let ((fsm (gptel-make-fsm :info info)))
        (if live
            (niwa-tools--handle-message-inject fsm)
          ;; With no buffer, supply the session explicitly and omit transcript insertion.
          (cl-letf (((symbol-function 'niwa-tools--context-for) (lambda (_) session))
                    ((symbol-function 'niwa-tools--insert-session-injected-prompt) #'always))
            (niwa-tools--handle-message-inject fsm)))
        (mapconcat (lambda (item) (plist-get item :content))
                   (or (plist-get data :input) (plist-get data :messages)) "\n")))))

(defun niwa-inbox-test--mail (session connection event-id epoch)
  "Return SESSION's copy of EVENT-ID for CONNECTION and EPOCH."
  (niwa-agent-control-session-mail-record
   session (niwa-workspace-inbox--mail-id connection event-id epoch)))

(defun niwa-inbox-test--take-router (session engine epoch)
  "Receive SESSION's Router offer at EPOCH in a real ENGINE turn context."
  (niwa-test--await 5 "Router offer not published"
    (cl-some (lambda (mail)
               (let ((meta (plist-get mail :meta)))
                 (and (plist-get meta :router) (equal epoch (plist-get meta :epoch)))))
             (niwa-agent-control-context-mailbox session)))
  (with-current-buffer (niwa-session-root-buffer session)
    (let* ((info (list :buffer (current-buffer) :data (list :messages []) :position (point-max-marker)))
           (fsm (and (eq engine 'gptel) (gptel-make-fsm :info info)))
           (request (niwa-request--create :session session :fsm fsm :id "router-proof")))
      (setq-local niwa--current-request request)
      (if fsm
          (niwa-tools--handle-message-inject fsm)
        (setf (niwa-engine-info request) info)
        (niwa-claude-code-context-system request "Fixture system")
        (let* ((body (niwa-claude-code-context-prepare request))
               (stdout (json-serialize (list :hookSpecificOutput
                                             (list :hookEventName "PostToolBatch" :additionalContext body)))))
          (should body)
          (niwa-claude-code-context-observe
           request `((method . "_claude/sdkMessage")
                     (params (message (type . "system") (subtype . "hook_response")
                                      (hook_event . "PostToolBatch") (outcome . "success")
                                      (exit_code . 0) (stdout . ,stdout)))))))
      (let ((owner (niwa-engine-owner request)))
        (should (= 1 (length (plist-get (niwa-engine-info owner) :niwa-router-mail))))
        owner))))

(defun niwa-inbox-test--consume (session engine)
  "Return mail text SESSION's live ENGINE turn takes up and acknowledges.
ACP preparation never dequeues, so confirm its hook receipt as the SDK would."
  (with-current-buffer (niwa-session-root-buffer session)
    (if (eq engine 'gptel)
        (niwa-inbox-test--uptake session engine t (list :backend gptel-backend :model gptel-model))
      (let ((request (niwa-request--create :session session :id "consume-proof")))
        (setq-local niwa--current-request request)
        (setf (niwa-engine-info request)
              (list :buffer (current-buffer) :data (list :messages []) :position (point-max-marker)
                    :backend gptel-backend :niwa-acknowledged-model gptel-model))
        (niwa-claude-code-context-system request "Fixture system")
        (let ((body (niwa-claude-code-context-prepare request)))
          (when body
            (niwa-claude-code-context-observe
             request `((method . "_claude/sdkMessage")
                       (params (message (type . "system") (subtype . "hook_response")
                                        (hook_event . "PostToolBatch") (outcome . "success") (exit_code . 0)
                                        (stdout . ,(json-serialize
                                                    (list :hookSpecificOutput
                                                          (list :hookEventName "PostToolBatch"
                                                                :additionalContext body)))))))))
          (or body ""))))))

(defun niwa-inbox-test--start-fault (cut fault engine)
  "Interrupt a real start at CUT, apply FAULT, and check uptake in ENGINE."
  (ert-info ((format "cut=%s fault=%s engine=%s" cut fault engine))
    (niwa-inbox-test--with-workspace
      (let* ((settings (copy-tree '(:source ("recording")
                                    :inbox (:start_rules ((:name "alice-rule" :when (:author "alice")))
                                            :close_when (:kind "deleted")
                                            :follow_up_when (:author "carol")))))
             (inbox (plist-get settings :inbox))
             (launch (symbol-function 'niwa-coordination-launch-task))
             (publish (symbol-function 'niwa-workspace-inbox--publish))
             (wake (symbol-function 'niwa-workspace-inbox--wake))
             (source (list t)) acks launches publications wake-cut verdicts)
        (when (eq fault 'verdict) (setf (plist-get inbox :semantic) "Match a regression"))
        (niwa-workspace-inbox-commit-settings workspace connection (plist-put settings :inbox inbox))
        (cl-labels ((offer (id facts)
                      (niwa-workspace-inbox-submit
                       workspace connection (list :thread-id "thread" :event-id id :facts facts)
                       (lambda (ok) (when ok (push id acks)))
                       (let ((offer-source source)) (lambda () (eq source offer-source)))))
                    (receipt (id) (niwa-workspace-inbox-find-receipt workspace connection id))
                    (thread () (niwa-workspace-inbox-thread-record workspace connection "thread"))
                    (reconcile () (niwa-workspace-inbox-reconcile workspace connection "thread")))
          (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore)
                    ((symbol-function 'niwa-workspace-inbox-semantic-request)
                     (lambda (_criterion _facts callback) (push callback verdicts)))
                    ((symbol-function 'niwa-coordination-launch-task)
                     (lambda (&rest args)
                       (when (eq cut 'launch)
                         (niwa-coordination-register-task workspace (nth 3 args) t)
                         (throw 'power-loss cut))
                       (push (nth 3 args) launches)
                       (prog1 (apply launch args)
                         (when (eq cut 'saved) (throw 'power-loss cut)))))
                    ((symbol-function 'niwa-workspace-inbox--publish)
                     (lambda (&rest args)
                       (when (eq cut 'publish) (throw 'power-loss cut))
                       (push (plist-get (nth 2 args) :epoch) publications)
                       (apply publish args)))
                    ((symbol-function 'niwa-workspace-inbox--wake)
                     (lambda (&rest args)
                       (if (eq cut 'wake) (setq wake-cut t) (apply wake args)))))
            (let* ((facts '(:author "alice" :author_allowed t :body "ORIGINAL-START"))
                   (stopped
                    (catch 'power-loss
                      (pcase fault
                        ('verdict
                         (offer "start" '(:author "alice" :body "EARLIER-FACTS"))
                         (offer "start" facts)
                         (should (= 2 (length verdicts)))
                         (funcall (pop verdicts) '(match . "Current facts match")))
                        (_ (offer "start" facts)))
                      nil))
                   (reserved (plist-get (thread) :owner))
                   (id (plist-get reserved :session))
                   (session (and launches (niwa-workspace-inbox--resolve-session workspace id)))
                   (saved-session (and session t))
                   old prior-publications)
              (should (eq stopped (and (memq cut '(launch saved publish)) cut)))
              (when (memq cut '(wake complete))
                (niwa-test--await 5 "Publication did not reach the wake boundary"
                  (if (eq cut 'wake) wake-cut
                    (plist-get (niwa-inbox-test--mail session connection "start" 1) :wake))))
              (setq old (and session (niwa-inbox-test--mail session connection "start" 1))
                    prior-publications (length publications))
              (should id)
              (should (eq 'start (plist-get reserved :kind)))
              (should (equal "start" (plist-get reserved :lead)))
              (should (> (plist-get (thread) :rev) 1))
              (should (eq 'deliver (plist-get (receipt "start") :phase)))
              (should (eq 'start (plist-get (receipt "start") :role)))
              (should (equal id (plist-get (receipt "start") :recipient)))
              (should (= 1 (plist-get (thread) :epoch) (plist-get (receipt "start") :epoch)))
              (should (eq (and old t) (and (memq cut '(wake complete)) t)))
              (should (eq (and (plist-get old :wake) t) (eq cut 'complete)))
              (should (eq (plist-get reserved :created) (and (memq cut '(publish wake complete)) t)))
              (when (eq cut 'launch)
                (should (niwa-coordination-task-p workspace id))
                (should (equal '(:deleted) (niwa-workspace-inbox-session-status workspace id))))
              (should-not acks)
              (setq cut nil)
              (pcase fault
                ('verdict
                 (let ((accepted (plist-get (receipt "start") :semantic)))
                   (should (eq 'match (nth 1 accepted)))
                   (funcall (pop verdicts) '(no-match . "Old facts do not match"))
                   (should (equal accepted (plist-get (receipt "start") :semantic))))
                 (offer "start" facts))
                ('router
                 (setf (plist-get inbox :on_new_thread) 'ask-router)
                 (niwa-workspace-inbox-commit-settings workspace connection settings)
                 (offer "start" facts)
                 (let ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace))))
                   (should-not (niwa-workspace-router-start chat (cons connection "thread")
                                                           "late" "Do not start" nil nil))
                   (should-not (plist-get (thread) :router))))
                ('veto
                 (if (not old)
                     (offer "start" '(:author "alice" :author_allowed nil :body "VETO"))
                   ;; Uptake can run before reconciliation has materialized the new veto.
                   (cl-letf (((symbol-function 'niwa-workspace-inbox-reconcile) #'ignore))
                     (offer "start" '(:author "alice" :author_allowed nil :body "VETO"))
                     (should (eq 'deliver (plist-get (receipt "start") :phase)))
                     (should-not (string-search "ORIGINAL-START" (niwa-inbox-test--uptake session engine t))))
                   (reconcile)))
                ('matcher
                 (let ((settings (niwa-workspace-inbox-connection-settings workspace connection)))
                   (setf (plist-get (plist-get settings :inbox) :start_rules)
                         '((:name "alice-rule" :when (:author "carol"))))
                   (niwa-workspace-inbox-commit-settings workspace connection settings))
                 (reconcile))
                ('close (offer "close" '(:author "alice" :kind "deleted")))
                ('release
                 (setq source nil)
                 (niwa-workspace-inbox-release workspace connection "thread")
                 (reconcile)
                 (should-not (plist-get (thread) :owner))
                 (should-not acks)
                 (when old (should (niwa-inbox-test--mail session connection "start" 1)))
                 (setq source (list t) facts '(:author "alice" :body "READMITTED-START"))
                 (offer "start" facts))
                (_ (offer "start" facts)))
              (pcase fault
                ((or 'veto 'close)
                 (if (eq fault 'close)
                     (progn
                       (niwa-test--await 5 "Close did not settle behind published mail" (member "close" acks))
                       (should (eq 'closed (plist-get (receipt "close") :outcome)))
                       (should (eq 'stale (plist-get (receipt "start") :outcome)))
                       (should (= 2 (plist-get (thread) :epoch)))
                       (should (equal '("close" "start") acks))
                       (offer "close" '(:author "alice" :kind "deleted"))
                       (should (equal '("close" "close" "start") acks))
                       (should (= 2 (plist-get (thread) :epoch))))
                   (should (eq 'dropped (plist-get (receipt "start") :phase)))
                   (should (eq 'no-match (plist-get (receipt "start") :outcome)))
                   (should (equal '("start") acks)))
                 (should-not (plist-get (thread) :owner))
                 (when-let* ((recipient (and launches
                                              (niwa-workspace-inbox--resolve-session workspace (car launches)))))
                   (should-not (string-search "ORIGINAL-START" (niwa-inbox-test--uptake recipient engine t)))))
                (_
                 (let* ((epoch (if (eq fault 'release) 2 1))
                        (event (receipt "start"))
                        (recipient (plist-get event :recipient))
                        (session (niwa-workspace-inbox--resolve-session workspace recipient)))
                   (should (equal (list recipient) launches))
                   (when (or (not (eq fault 'release)) saved-session)
                     (should (equal id recipient)))
                   (should (equal recipient (plist-get (plist-get (thread) :owner) :session)))
                   (should (eq 'start (plist-get event :role)))
                   (should (= epoch (plist-get event :epoch) (plist-get (thread) :epoch)))
                   (niwa-test--await 5 "Recovered mail did not become ready to wake"
                     (plist-get (niwa-inbox-test--mail session connection "start" epoch) :wake))
                   (when (and old (memq fault '(retry verdict router matcher)))
                     (should (= prior-publications (length publications))))
                   (should (equal (delete-dups (copy-sequence publications))
                                  (if (and old (eq fault 'release)) '(2 1) (list epoch))))
                   (should-not acks)
                   (let ((body (niwa-inbox-test--uptake session engine t)))
                     (should (string-search (plist-get facts :body) body))
                     (when (eq fault 'release) (should-not (string-search "ORIGINAL-START" body))))
                   (should (eq 'claimed (plist-get (receipt "start") :phase)))
                   (reconcile)
                   (should (equal '("start") acks))
                   (niwa-workspace-inbox-release workspace connection "thread")
                   (offer "start" '(:author "alice" :author_allowed nil :body "VETO"))
                   (should (equal '("start" "start") acks))
                   (should (eq 'claimed (plist-get (receipt "start") :phase)))
                   (should-not (plist-get (thread) :owner))
                   (should (equal '("start")
                                  (mapcar (lambda (item) (plist-get item :event-id)) (plist-get (thread) :events))))
                   (should-not (string-search (plist-get facts :body)
                                             (niwa-inbox-test--uptake session engine t)))
                   (should (equal (list recipient) launches))))))))))))

(niwa-deftest niwa-workspace-inbox-reconcile/fault-matrix (:quiet t)
  (dolist (cut '(launch saved publish wake complete))
    (dolist (fault '(retry veto matcher close release verdict router))
      (dolist (engine '(gptel acp))
        (niwa-inbox-test--start-fault cut fault engine)))))

(defmacro niwa-inbox-test--with-recovery-workspace (&rest body)
  "Run BODY in an Inbox workspace and drain publications before teardown."
  (declare (indent 0) (debug t))
  `(niwa-inbox-test--with-workspace
     (unwind-protect (progn ,@body)
       ;; Reconciliation can resume a recipient after its buffer is killed.
       (cl-loop for (_ . buffer) in (niwa--workspace-sessions workspace)
                for session = (buffer-local-value 'niwa--session buffer)
                when (equal (niwa-workspace-root (niwa-session-workspace session))
                            (niwa-workspace-root workspace))
                do (niwa-session-publication-barrier session)))))

(defun niwa-inbox-test--recovery-case (scenario engine)
  "Exercise SCENARIO through ENGINE after a durable Inbox effect."
  (niwa-inbox-test--with-recovery-workspace
    (let ((source (list t)) acks verdicts
          (thread "thread")
          (settings (niwa-workspace-inbox-connection-settings workspace connection)))
      (cl-labels ((offer (id body &optional after extra)
                    (let ((active source))
                      (niwa-workspace-inbox-submit
                       workspace connection
                       (list :thread-id thread :event-id id :facts (append extra (list :author "alice" :body body)))
                       (lambda (ok) (when ok (push id acks) (when after (funcall after))))
                       (lambda () (eq source active)))))
                  (record () (niwa-workspace-inbox-thread-record workspace connection thread))
                  (receipt (id) (niwa-workspace-inbox-find-receipt workspace connection id))
                  (session () (niwa-workspace-inbox--resolve-session
                               workspace (plist-get (plist-get (record) :owner) :session)))
                  (uptake (target) (niwa-inbox-test--uptake target engine t))
                  (mail (target id)
                    (let (found)
                      (niwa-test--await 5 "Inbox copy was not published"
                        (setq found (cl-find id (niwa-agent-control-context-mailbox target)
                                             :key (lambda (msg) (plist-get (plist-get msg :meta) :event-id)) :test #'equal)))
                      found)))
        (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore)
                  ((symbol-function 'niwa-workspace-inbox-semantic-request)
                   (lambda (_criterion facts callback) (push (cons (plist-get facts :body) callback) verdicts))))
          (when (memq scenario '(semantic-before semantic-after budget router-bounded router-threadless
                                 router-resume router-revoke-launching router-assignment-unknown router-assignment-released matcher-changed author-veto
                                 router-correction router-declined observer-veto
                                 router-observed router-observed-other router-observed-close
                                 router-observed-correction router-observed-promoted
                                 router-observed-promoted-unpublished
                                 router-observed-lost-wake router-promoted-lost-wake))
            (let ((inbox (plist-get settings :inbox)))
              (when (memq scenario '(semantic-before semantic-after budget router-correction router-declined))
                (setf (plist-get inbox :semantic) "Match a regression"))
              (when (memq scenario '(router-bounded router-threadless router-correction router-declined
                                     router-resume router-revoke-launching router-assignment-unknown router-assignment-released
                                     router-observed router-observed-other router-observed-close
                                     router-observed-correction router-observed-promoted
                                     router-observed-promoted-unpublished
                                     router-observed-lost-wake router-promoted-lost-wake))
                (setf (plist-get inbox :on_new_thread) 'ask-router))
              (when (memq scenario '(router-correction observer-veto router-observed-other router-observed-promoted
                                     router-resume router-revoke-launching router-assignment-unknown router-assignment-released matcher-changed author-veto
                                     router-promoted-lost-wake
                                     router-observed-promoted-unpublished))
                (setq settings (plist-put settings :source '("recording"))))
              (when (memq scenario '(router-declined router-observed-close))
                (setf (plist-get inbox :close_when) '(:kind "deleted")))
              (when (eq scenario 'semantic-after)
                (setf (plist-get inbox :start_rules)
                      '((:name "first" :when (:author "alice"))
                        (:name "second" :when (:author "bob")))))
              (niwa-workspace-inbox-commit-settings workspace connection (plist-put settings :inbox inbox))))
          (pcase scenario
            ('router-admission
             (setf (plist-get (plist-get settings :inbox) :on_new_thread) 'ask-router)
             (niwa-workspace-inbox-commit-settings workspace connection settings)
             (offer "a" "ROUTER-LEAD")
             (let* ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
                    (msg (mail chat "a")) (meta (plist-get msg :meta))
                    (file (niwa-workspace-inbox--file workspace)) (backup (concat file ".held")))
               (niwa-test--await 5 "Router wake not committed" (plist-get msg :wake))
               (dolist (case '(deliver hold waiting unknown capped-unreadable capped non-owner stale))
                 (ert-info ((format "Router admission: %s" case))
                   (setf (plist-get msg :wake) t
                         (plist-get meta :event-id) (if (eq case 'waiting) "old" "a")
                         (plist-get meta :epoch) (pcase case ('hold nil) ((or 'deliver 'waiting) 1) (_ 0))
                         (plist-get (plist-get msg :meta) :origin)
                         (when (memq case '(capped capped-unreadable)) '(:kind collaborator)))
                   (should (eq (and (memq case '(capped capped-unreadable)) t)
                               (plist-get (niwa-coordination-event-attribution chat) :capped)))
                   (when (memq case '(unknown capped-unreadable)) (rename-file file backup))
                   (unwind-protect
                       (with-current-buffer (niwa-session-root-buffer chat)
                         (let ((niwa-view--turn-guest-attribution
                                (when (eq case 'non-owner) '(:type background-event :capped t))))
                           (when (memq case '(deliver hold waiting unknown))
                             (should (eq (eq case 'deliver) (not (niwa-workspace-inbox-claim-dispatch chat msg))))
                             (should (eq (not (eq case 'waiting)) (plist-get msg :wake)))
                             (plist-put msg :wake t))
                           (should (eq (eq case 'unknown) (niwa-workspace-inbox-prune-wakes chat)))
                           (should (eq (and (memq case '(deliver unknown)) t) (plist-get msg :wake)))
                           (should (eq (eq case 'stale) (not (memq msg (niwa-agent-control-context-mailbox chat)))))))
                     (when (file-exists-p backup) (rename-file backup file)))))))
            ('primary-admission
             (offer "a" "PRIMARY")
             (let* ((target (session)) (msg (mail target "a")) (meta (plist-get msg :meta))
                    (claim (file-name-concat (niwa-workspace-writer--dir workspace) "gen-9999999999.eld")))
               (niwa-test--await 5 "Primary wake not committed" (plist-get msg :wake))
               (write-region "(" nil claim nil 'silent)
               (unwind-protect
                   (progn
                     (should-error (niwa-workspace-writer-require workspace) :type 'niwa-workspace-writer-held)
                     (should (niwa-workspace-inbox-prune-wakes target))
                     (dolist (epoch '(1 0))
                       (plist-put meta :epoch epoch)
                       (should (niwa-workspace-inbox-claim-dispatch target msg))
                       (should (memq msg (niwa-agent-control-context-mailbox target)))
                       (should (plist-get msg :wake))
                       (should (eq 'deliver (plist-get (receipt "a") :phase)))))
                 (delete-file claim))
               (plist-put meta :epoch 1)
               (should-not (niwa-workspace-inbox-prune-wakes target))
               (should (plist-get msg :wake))
               (should-not (niwa-workspace-inbox-claim-dispatch target msg))
               (should (eq 'claimed (plist-get (receipt "a") :phase)))
               (should-not (niwa-workspace-inbox-prune-wakes target))
               (should-not (plist-get msg :wake))
               (should-not (eq 'interrupted (plist-get (receipt "a") :outcome)))
               (should (niwa-workspace-inbox-claim-dispatch target msg))
               (should (eq 'interrupted (plist-get (receipt "a") :outcome)))
               (should-not (memq msg (niwa-agent-control-context-mailbox target)))))
            ('empty-facts
             (offer "seed" "SEED-TEXT")
             (let ((target (session)))
               (mail target "seed")
               (should (string-search "SEED-TEXT" (uptake target)))
               (niwa-test--await 5 "Seed was not acknowledged" (member "seed" acks))
               (niwa-workspace-inbox-submit
                workspace connection
                (list :thread-id thread :event-id "empty"
                      :facts (niwa-connector--facts (json-parse-string "{}")))
                (lambda (ok) (when ok (push "empty" acks))))
               (offer "next" "NEXT-TEXT")
               (mail target "empty")
               (should-not (niwa-workspace-inbox-prune-wakes target))
               (should (niwa-agent-control-wake-pending-p target))
               (let ((text (uptake target)))
                 (should (string-search "event_ref: empty" text))
                 (should-not (string-search "NEXT-TEXT" text)))
               (niwa-test--await 5 "Empty event was not acknowledged" (member "empty" acks))
               (mail target "next")
               (should (string-search "NEXT-TEXT" (uptake target)))
               (niwa-test--await 5 "Subsequent event was not acknowledged" (member "next" acks))
               (should (equal '("next" "empty" "seed") acks))))
            ((or 'observer 'observer-correction)
             (offer "seed" "SEED-TEXT")
             (let* ((primary (session))
                    (id (cdr (niwa-coordination-launch-task workspace "Review observer" nil)))
                    (observer (niwa-workspace-inbox--resolve-session workspace id)))
               (mail primary "seed")
               (should (string-search "SEED-TEXT" (uptake primary)))
               (niwa-workspace-inbox-set-observer workspace connection thread id t)
               (offer "next" "CACHED-OBSERVER")
               (mail observer "next")
               (when (eq scenario 'observer-correction)
                 (should (string-search "CACHED-OBSERVER" (uptake observer))))
               (setq source (list t))
               (when (eq scenario 'observer)
                 (should-not (string-search "CACHED-OBSERVER" (uptake observer))))
               (should (eq 'deliver (plist-get (receipt "next") :phase)))
               (let ((body (if (eq scenario 'observer-correction) "CORRECTED-OBSERVER" "CACHED-OBSERVER")))
                 (offer "next" body)
                 (niwa-test--await 5 "Observer cache was not refreshed"
                   (cl-some (lambda (msg) (string-search body (plist-get msg :payload)))
                            (niwa-agent-control-context-mailbox observer)))
                 (niwa-test--await 5 "Primary did not receive current facts"
                   (cl-some (lambda (msg) (string-search body (plist-get msg :payload)))
                            (niwa-agent-control-context-mailbox primary)))
                 (should (string-search body (uptake primary)))
                 (niwa-test--await 5 "The primary claim was not acknowledged" (member "next" acks))
                 (let ((text (uptake observer)))
                   (should (string-search body text))
                   (when (eq scenario 'observer-correction)
                     (should-not (string-search "CACHED-OBSERVER" text)))))))
            ((or 'observer-after-claim 'observer-interrupted 'observer-veto)
             (offer "seed" "SEED-TEXT")
             (let* ((primary (session))
                    (id (cdr (niwa-coordination-launch-task workspace "Review observer" nil)))
                    (observer (niwa-workspace-inbox--resolve-session workspace id))
                    (status (symbol-function 'niwa-workspace-inbox-session-status)))
               (mail primary "seed")
               (should (string-search "SEED-TEXT" (uptake primary)))
               (niwa-workspace-inbox-set-observer workspace connection thread id t)
               (cl-letf (((symbol-function 'niwa-workspace-inbox-session-status)
                          (lambda (scope session-id &rest args)
                            (if (equal id session-id) '(:inaccessible) (apply status scope session-id args)))))
                 (offer "next" "ACCEPTED-BODY")
                 (mail primary "next")
                 (should (string-search "ACCEPTED-BODY" (uptake primary)))
                 (when (eq scenario 'observer-interrupted)
                   (should (niwa-workspace-inbox-claim-dispatch primary (mail primary "next")))
                   (should (eq 'interrupted (plist-get (receipt "next") :outcome))))
                 (niwa-workspace-inbox-reconcile workspace connection thread)
                 (should-not (member "next" acks)))
               (if (eq scenario 'observer-veto)
                   (progn
                     (offer "next" "CORRECTED-BODY" nil '(:author_allowed :false))
                     (niwa-test--await 5 "Vetoed reoffer was not acknowledged" (member "next" acks))
                     (should-not (string-search "CORRECTED-BODY" (uptake observer)))
                     (should-not (niwa-agent-control-mail-committed-p
                                  observer (niwa-workspace-inbox--mail-id connection "next" 1))))
                 (offer "next" "CORRECTED-BODY"
                        (lambda ()
                          (should (cl-some (lambda (msg)
                                             (niwa-agent-control-mail-committed-p observer (plist-get msg :id)))
                                           (niwa-agent-control-context-mailbox observer)))))
                 (niwa-test--await 5 "Corrected offer not acknowledged after observer publication" (member "next" acks))
                 (should (string-search "CORRECTED-BODY" (uptake observer))))
               (should-not (string-search "CORRECTED-BODY" (uptake primary)))))
            ((or 'first-save-live 'first-save-cold 'first-save-released)
             (let ((save (symbol-function 'niwa-session-artifacts-save)) path buffer id)
               (cl-letf (((symbol-function 'niwa-session-artifacts-save)
                          (lambda (target buf &rest args)
                            (if (niwa-coordination-externally-triggered-p target)
                                (progn
                                  (setq id (niwa-session-session-id target) buffer buf
                                        path (or (niwa-session-save-path target)
                                                 (niwa-session-artifacts-allocate target buf)))
                                  (throw 'first-save 'cut))
                              (apply save target buf args)))))
                 (should (eq 'cut (catch 'first-save (offer "a" "FIRST-SAVE"))))
                 (when (eq scenario 'first-save-released)
                   (niwa-workspace-inbox-release workspace connection thread)
                   (should (eq 'cut (catch 'first-save (offer "a" "FIRST-SAVE")))))
                 (when (eq scenario 'first-save-live)
                   (catch 'first-save (offer "a" "FIRST-SAVE"))))
               (should (file-directory-p path))
               (should-not (niwa-session-durability-publication-head path))
               (should-not (plist-get (plist-get (record) :owner) :created))
               (when (eq scenario 'first-save-cold)
                 (with-current-buffer buffer
                   (niwa-session-persistence-lock-release path niwa--session)
                   (let (kill-buffer-hook kill-buffer-query-functions) (kill-buffer buffer))))
               (offer "a" "FIRST-SAVE")
               (let ((target (session)))
                 (should target)
                 (mail target "a")
                 (should (equal id (niwa-session-session-id target)))
                 (should (niwa-session-durability-publication-head path))
                 (should (string-search "FIRST-SAVE" (uptake target))))))
            ('fifo
             (offer "a" "FIFO-FIRST")
             (offer "b" "FIFO-SECOND")
             (let ((target (session)))
               (mail target "a") (mail target "b")
               (setq source (list t))
               (offer "b" "FIFO-SECOND")
               (should-not (string-search "FIFO-SECOND" (uptake target)))
               (should (eq 'deliver (plist-get (receipt "a") :phase)))
               (should (eq 'deliver (plist-get (receipt "b") :phase)))
               (offer "a" "FIFO-FIRST")
               (let* ((body (uptake target)) (a (string-search "FIFO-FIRST" body))
                      (b (string-search "FIFO-SECOND" body)))
                 (should (and a b (< a b))))))
            ('ack-release
             (offer "a" "ACK-FIRST" (lambda () (niwa-workspace-inbox-release workspace connection thread)))
             (offer "b" "ACK-SECOND")
             (let ((target (session))
                   (schedule (symbol-function 'run-at-time)))
               (mail target "a") (mail target "b")
               (cl-letf (((symbol-function 'run-at-time)
                          (lambda (delay repeat function &rest args)
                            (unless (eq function #'niwa-workspace-inbox-reconcile)
                              (apply schedule delay repeat function args))))
                         ((symbol-function 'niwa-workspace-inbox-claim-dispatch)
                          (let ((claim (symbol-function 'niwa-workspace-inbox-claim-dispatch)))
                            (lambda (context msg)
                              (or (equal "b" (plist-get (plist-get msg :meta) :event-id))
                                  (funcall claim context msg))))))
                 (should (string-search "ACK-FIRST" (uptake target))))
               (should-not acks)
               (niwa-workspace-inbox-reconcile workspace connection thread)
               (should (member "a" acks))
               (should (= 2 (plist-get (receipt "b") :epoch)))
               (niwa-test--await 5 "Ack release did not recover B in epoch 2"
                 (niwa-inbox-test--mail target connection "b" 2))
               (should (string-search "ACK-SECOND" (uptake target)))))
            ((or 'plain-after 'semantic-before 'semantic-after)
             (let ((semantic (not (eq scenario 'plain-after))))
               (offer "a" "ORIGINAL-BODY" nil
                      '(:title "Original title" :author_login "alice" :url "https://example.test/old"))
               (when (eq scenario 'semantic-after)
                 (funcall (cdr (assoc "ORIGINAL-BODY" verdicts)) '(match . "Original matched")))
               (unless (eq scenario 'semantic-before) (mail (session) "a"))
               (when (eq scenario 'plain-after)
                 (cl-letf (((symbol-function 'niwa-workspace-inbox-reconcile) #'ignore))
                   (offer "a" "CORRECTED-BODY")
                   (should-not (string-search "ORIGINAL-BODY" (uptake (session))))))
               (offer "a" "CORRECTED-BODY" nil
                      (list :title "Corrected title" :author_login "bob"
                            :author (if (eq scenario 'semantic-after) "bob" "alice")))
               (when (eq scenario 'semantic-before)
                 (should (assoc "CORRECTED-BODY" verdicts))
                 (funcall (cdr (assoc "CORRECTED-BODY" verdicts)) '(match . "Correction matched")))
               (when (eq scenario 'semantic-after)
                 (should (= 1 (length verdicts)))
                 (should (equal "first" (plist-get (plist-get (record) :owner) :rule))))
               (let ((target (session)))
                 (niwa-test--await 5 "Corrected copy was not published"
                   (cl-some (lambda (msg) (string-search "CORRECTED-BODY" (plist-get msg :payload)))
                            (niwa-agent-control-context-mailbox target)))
                 (let ((text (uptake target)))
                   (should (string-search "CORRECTED-BODY" text))
                   (should-not (string-search "ORIGINAL-BODY" text)))
                 (unless semantic
                   (with-current-buffer (niwa-session-root-buffer target)
                     (let (outcome)
                       (niwa-pipeline-run-tool-outcome
                        (niwa-tool-ensure "read") (lambda (value) (setq outcome value))
                        (list :file_path (format "workspace://inbox/%s/events/a" connection)))
                       (niwa-test--await 5 "Missing corrected receipt" outcome)
                       (should (eq 'success (plist-get outcome :status)))
                       (let ((text (plist-get outcome :result)))
                         (should (string-search "\"title\":\"Corrected title\"" text))
                         (should (string-search "\"author_login\":\"bob\"" text))
                         (should-not (string-search "\"url\":" text)))))))))
            ('budget
             (dotimes (n 10) (offer "a" (format "PRIOR-BODY-%d" n)))
             (should (= niwa-workspace-inbox--semantic-max-attempts (length verdicts)))
             (dolist (entry verdicts) (funcall (cdr entry) '(match . "Outdated match")))
             (should-not (session))
             (should-not acks)
             (niwa-workspace-inbox-retry-semantic workspace connection "a")
             (should (equal "PRIOR-BODY-9" (caar verdicts)))
             (funcall (cdar verdicts) '(match . "Current match"))
             (mail (session) "a")
             (should (string-search "PRIOR-BODY-9" (uptake (session)))))
            ((or 'matcher-changed 'author-veto)
             (offer "a" "FROZEN-ADMISSION")
             (let ((target (session)))
               (mail target "a")
               (let ((inbox (copy-tree (plist-get settings :inbox))))
                 (setf (plist-get inbox :start_rules) '((:name "bob" :when (:author "bob"))))
                 (niwa-workspace-inbox-commit-settings workspace connection
                                                      (plist-put settings :inbox inbox)))
               (when (eq scenario 'author-veto)
                 (offer "a" "VETOED-ADMISSION" nil '(:author_allowed :false)))
               (let ((text (uptake target)))
                 (should (eq (eq scenario 'matcher-changed)
                             (and (string-search "FROZEN-ADMISSION" text) t)))
                 (should-not (string-search "VETOED-ADMISSION" text)))))
            ((or 'router-resume 'router-revoke-launching)
             (offer "a" "ROUTER-LEAD")
             (let ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
                   (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
                   (attempts 0) id)
               (niwa-inbox-test--take-router chat engine 1)
               (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                          (lambda (target message &rest args)
                            (when-let* ((request (plist-get (plist-get message :meta) :request-id)))
                              (when (= 1 (cl-incf attempts))
                                (setq id request)
                                (niwa-workspace-router-reconcile-assignment workspace (record))
                                (throw 'before-mail t)))
                            (apply enqueue target message args))))
                 (should (catch 'before-mail
                           (niwa-coordination-delegate chat "Resume" nil nil (cons connection thread)) nil))
                 (should (= attempts 1))
                 (let ((request (niwa-coordination-inbox-assignment workspace id)))
                   (should (eq 'launching (plist-get request :status)))
                   (if (eq scenario 'router-revoke-launching)
                       (should (eq 'aborted (plist-get (niwa-coordination-revoke-inbox-assignment
                                                        workspace id (plist-get request :recipient-id)
                                                        (plist-get (plist-get request :origin) :inbox-route) 'released)
                                                       :status)))
                     (niwa-workspace-router-reconcile-assignment workspace (record))
                     (should (= attempts 2))
                     (niwa-test--await 5 "Resumed assignment was not delivered"
                       (eq 'awaiting (plist-get (niwa-coordination-inbox-assignment workspace id) :status))))))))
            ((or 'router-assignment-unknown 'router-assignment-released)
             (offer "a" "ROUTER-LEAD")
             (let ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
                   (destination (cons connection thread))
                   (text "ROUTER-ASSIGNMENT-MARKER"))
               (niwa-inbox-test--take-router chat engine 1)
               (let* ((request (niwa-coordination-delegate chat text nil nil destination))
                      (id (plist-get request :id))
                      (target (session))
                      (mail-id (concat "request:" id))
                      (file (niwa-workspace-inbox--file workspace))
                      (backup (concat file ".held")))
                 (niwa-test--await 5 "Assignment was not committed"
                   (and (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status))
                        (plist-get (niwa-agent-control-session-mail-record target mail-id) :wake)))
                 (let* ((before (niwa-coordination-inbox-assignment workspace id))
                        (recipient (plist-get before :recipient-id))
                        (route (plist-get (plist-get before :origin) :inbox-route)))
                   (should route)
                   (should-not (niwa-coordination-revoke-inbox-assignment workspace id "other" route 'released))
                   (should-not (niwa-coordination-revoke-inbox-assignment workspace id recipient nil 'released))
                   (should (equal before (niwa-coordination-inbox-assignment workspace id))))
                 (should-not (niwa-workspace-inbox-prune-wakes target))
                 (let ((record (niwa-agent-control-session-mail-record target mail-id)))
                   (should (plist-get record :wake))
                   (should-not (niwa-workspace-inbox-claim-dispatch target record)))
                 (if (eq scenario 'router-assignment-released)
                     (progn
                       (niwa-workspace-inbox-release workspace connection thread)
                       (should-not (string-search text (uptake target)))
                       (let ((settled (niwa-coordination--get workspace id)))
                         (should (eq 'aborted (plist-get settled :status)))
                         (should-not (niwa-coordination-revoke-inbox-assignment
                                      workspace id (plist-get settled :recipient-id)
                                      (plist-get (plist-get settled :origin) :inbox-route) 'expired))
                         (should (equal settled (niwa-coordination-inbox-assignment workspace id)))
                         (should (eq 'released (plist-get settled :inbox-reason)))))
                   (rename-file file backup)
                   (unwind-protect
                       (progn
                         (should-not (string-search text (uptake target)))
                         (should (niwa-workspace-inbox-prune-wakes target))
                         (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
                         (should (plist-get (niwa-agent-control-session-mail-record target mail-id) :wake)))
                     (rename-file backup file))
                   (let* ((received (niwa-inbox-test--consume target engine))
                          (start (string-search text received)))
                     (should start)
                     (should-not (string-search text received (+ start (length text)))))
                   (should-not (string-search text (niwa-inbox-test--consume target engine)))))))
            ('router-correction
             (offer "a" "ORIGINAL-LEAD")
             (funcall (cdar verdicts) '(match . "A matched"))
             (let* ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
                    (id (cdr (niwa-coordination-launch-task workspace "Router target" nil)))
                    (destination (cons connection thread)))
               (mail chat "a")
               (offer "a" "EDITED-BEFORE-UPTAKE")
               (niwa-test--await 5 "Router did not publish the corrected lead"
                 (cl-some (lambda (msg) (string-search "EDITED-BEFORE-UPTAKE" (plist-get msg :payload)))
                          (niwa-agent-control-context-mailbox chat)))
               (niwa-inbox-test--take-router chat engine 1)
               (should (niwa-workspace-router-authorized-p chat destination))
               (let* ((old (record)) (lead (niwa-workspace-inbox-router-lead workspace old)))
                 (offer "b" "ORIGINAL-FOLLOWER")
                 (funcall (cdar verdicts) '(match . "B matched"))
                 (let ((fresh (record)))
                   (should (< (plist-get old :rev) (plist-get fresh :rev)))
                   (should (equal lead (niwa-workspace-inbox-router-lead workspace fresh)))
                   (should-not (niwa-workspace-inbox-route-to-task workspace old lead id))
                   (should (equal fresh (record)))))
               (offer "a" "EDITED-AFTER-UPTAKE")
               (offer "b" "EDITED-FOLLOWER")
               (should (= 2 (length verdicts)))
               (should-not acks)
               (let ((save (symbol-function 'niwa-session-artifacts-save)) unsaved)
                 (catch 'first-save
                   (cl-letf (((symbol-function 'niwa-session-artifacts-save)
                              (lambda (target buffer &rest args)
                                (if (niwa-coordination-externally-triggered-p target)
                                    (progn
                                      (setq unsaved (niwa-session-session-id target))
                                      (niwa-session-artifacts-allocate target buffer)
                                      (throw 'first-save t))
                                  (apply save target buffer args)))))
                     (niwa-coordination-launch-task workspace "Unsaved Router task" nil nil t)))
                 (should unsaved)
                 (should-error (niwa-workspace-router-bind chat destination unsaved) :type 'user-error)
                 (should-not (plist-get (record) :owner)))
               (should (niwa-workspace-router-bind chat destination id))
               (dolist (event '("a" "b"))
                 (should (eq 'router-routed (plist-get (receipt event) :outcome)))
                 (should (member event acks)))
               (offer "b" "EDITED-AFTER-ROUTING" nil '(:title "Final title"))
               (should (eq 'router-routed (plist-get (receipt "b") :outcome)))
               (should (equal "Final title" (plist-get (receipt "b") :title)))
               (should (= 2 (length verdicts)))))
            ('router-declined
             (offer "a" "ROUTER-LEAD")
             (funcall (cdar verdicts) '(match . "Lead matched"))
             (let ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace))))
               (niwa-workspace-router-complete-turn (niwa-inbox-test--take-router chat engine 1)))
             (offer "b" "ROUTER-FOLLOWER")
             (offer "c" "SOURCE-CLOSE" nil '(:kind "deleted"))
             (should (= 1 (length verdicts)))
             (should (eq 'router-declined (plist-get (receipt "b") :outcome)))
             (should (eq 'closed (plist-get (receipt "c") :outcome)))
             (should (equal '("c" "b" "a") acks)))
            ((or 'router-observed 'router-observed-close 'router-observed-correction)
             (offer "a" "OBSERVED-LEAD")
             (let* ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
                    (chat-id (niwa-session-session-id chat))
                    (turn (niwa-inbox-test--take-router chat engine 1)))
               (when (eq scenario 'router-observed-correction)
                 ;; The turn keeps authority over a corrected lead it has not read.
                 (offer "a" "CORRECTED-LEAD")
                 (niwa-test--await 5 "Router did not publish the corrected lead"
                   (cl-some (lambda (msg) (string-search "CORRECTED-LEAD" (plist-get msg :payload)))
                            (niwa-agent-control-context-mailbox chat))))
               ;; Settlement: the offer is decided and acknowledged without a writer binding.
               (should (niwa-workspace-router-subscribe chat (cons connection thread) chat-id))
               (niwa-workspace-router-complete-turn turn)
               (should-not (plist-get (record) :owner))
               (should (eq 'observed (plist-get (plist-get (record) :router) :state)))
               (should (equal (list chat-id) (niwa-workspace-inbox--observers (record))))
               (pcase scenario
                 ('router-observed-correction
                  ;; Only the revision the chat actually read counts as seen.
                  (niwa-test--await 5 "Corrected lead copy was not published"
                    (niwa-agent-control-session-mail-record
                     chat (niwa-workspace-inbox--event-mail-id (record) (receipt "a"))))
                  (niwa-test--await 5 "Corrected lead was not acknowledged" (member "a" acks))
                  (let ((text (uptake chat)))
                    (should (string-search "Read-only Inbox context" text))
                    (should (string-search "CORRECTED-LEAD" text))))
                 ('router-observed-close
                  (niwa-test--await 5 "Observed lead was not acknowledged" (member "a" acks))
                  (should-not (niwa-inbox-test--mail chat connection "a" 1))
                  (offer "b" "SOURCE-CLOSE" nil '(:kind "deleted"))
                  (should (eq 'closed (plist-get (receipt "b") :outcome)))
                  (should (member "b" acks))
                  (should-not (plist-get (record) :router))
                  (should-not (niwa-workspace-inbox--observers (record))))
                 (_
                  (niwa-test--await 5 "Observed lead was not acknowledged" (member "a" acks))
                  (should-not (niwa-inbox-test--mail chat connection "a" 1))
                  ;; Fanout: a later admitted event reaches the subscriber and starts no task.
                  (offer "b" "OBSERVED-FOLLOWER")
                  (mail chat "b")
                  (niwa-test--await 5 "Observed follower was not acknowledged" (member "b" acks))
                  (let ((text (uptake chat)))
                    (should (string-search "OBSERVED-FOLLOWER" text))
                    (should (string-search "No task is responsible" text)))
                  (should-not (plist-get (record) :owner))
                  ;; The last unsubscribe ends the settlement; the next event is offered again.
                  (should-not (niwa-workspace-inbox-set-observer workspace connection thread chat-id nil))
                  (should-not (plist-get (record) :router))
                  (offer "c" "AFTER-UNSUBSCRIBE")
                  (should (eq 'router-pending (niwa-workspace-inbox-event-status (receipt "c"))))
                  (should-not (plist-get (record) :owner))))))
            ('router-observed-other
             (niwa-connector-install niwa-recording-test--root)
             (offer "a" "OTHER-LEAD")
             (let* ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
                    (id (cdr (niwa-coordination-launch-task workspace "Router subscriber" nil)))
                    (observer (niwa-workspace-inbox--resolve-session workspace id))
                    (task (cdr (niwa-coordination-launch-task workspace "Later task" nil))))
               (niwa-inbox-test--take-router chat engine 1)
               ;; Lose the chat ID between Router authorization and subscriber validation.
               (let* ((before (record))
                      (lead (niwa-workspace-inbox-router-lead workspace before))
                      (file (niwa-coordination--file workspace))
                      (backup (concat file ".held")))
                 (should (niwa-workspace-router-authorized-p chat (cons connection thread)))
                 (rename-file file backup)
                 (unwind-protect
                     (progn
                       (should-error (niwa-coordination-workspace-chat-id workspace) :type 'file-error)
                       (let ((err (should-error (niwa-workspace-inbox-route-to-observers
                                                 workspace before lead (list id)) :type 'user-error)))
                         (should (equal (error-message-string err)
                                        "Choose a writable root session in this workspace and execution target")))
                       (should (equal before (record))))
                   (rename-file backup file)))
               (with-current-buffer (niwa-session-root-buffer chat)
                 (let (result)
                   (niwa-pipeline-run-tool-outcome
                    (niwa-tool-ensure "inbox") (lambda (reply) (setq result reply))
                    (list :action "subscribe" :thread (format "workspace://inbox/%s/threads/thread" connection) :task_session id))
                   (should (eq 'success (plist-get result :status)))
                   (should (string-search "\"subscribed\":true" (plist-get result :result)))
                   ;; Using the same offer twice must not fall through to ordinary binding.
                   (niwa-pipeline-run-tool-outcome
                    (niwa-tool-ensure "inbox") (lambda (reply) (setq result reply))
                    (list :action "bind" :thread (format "workspace://inbox/%s/threads/thread" connection) :task_session task))
                   (should (string-search "not current" (plist-get result :result)))))
               (should-not (niwa-workspace-inbox-route workspace connection thread))
               ;; The chosen session gets the lead the Router chat already read.
               (mail observer "a")
               (niwa-test--await 5 "Lead copy was not acknowledged" (member "a" acks))
               (should-not (niwa-inbox-test--mail chat connection "a" 1))
               ;; Binding is separate: a task taking the thread keeps its subscriber and unread copy.
               (niwa-workspace-inbox-bind-owner-task workspace connection thread task)
               (should (equal task (niwa-workspace-inbox-route workspace connection thread)))
               (should-not (plist-get (record) :router))
               (should (equal (list id) (niwa-workspace-inbox--observers (record))))
               (should (string-search "OTHER-LEAD" (uptake observer)))
               (offer "b" "BOUND-FOLLOWER")
               (mail (session) "b")
               (should (equal (list id) (plist-get (receipt "b") :observers)))
               (mail observer "b")))
            ((or 'router-observed-promoted 'router-observed-promoted-unpublished)
             (offer "a" "PROMOTED-LEAD")
             (let* ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
                    (id (cdr (niwa-coordination-launch-task workspace "Promoted subscriber" nil)))
                    (subscriber (niwa-workspace-inbox--resolve-session workspace id))
                    (other-id (cdr (niwa-coordination-launch-task workspace "Other subscriber" nil)))
                    (other (niwa-workspace-inbox--resolve-session workspace other-id))
                    other-mail)
               (niwa-inbox-test--take-router chat engine 1)
               (if (eq scenario 'router-observed-promoted)
                   (progn
                     (should (niwa-workspace-router-subscribe chat (cons connection thread) id))
                     (mail subscriber "a")
                     (niwa-test--await 5 "Lead copy was not acknowledged" (member "a" acks))
                     ;; The subscriber becomes the writer before it reads its queued lead copy.
                     (niwa-workspace-inbox-bind-owner-task workspace connection thread id))
                 ;; The subscriber becomes the writer before its first mailbox write succeeds.
                 (let ((publish (symbol-function 'niwa-workspace-inbox--publish)) attempted)
                   (cl-letf (((symbol-function 'niwa-workspace-inbox--publish)
                              (lambda (scope record event target facts &optional observer)
                                (if (and observer (eq target subscriber))
                                    (setq attempted t)
                                  (funcall publish scope record event target facts observer)))))
                     (should (niwa-workspace-inbox-route-to-observers
                              workspace (record) (niwa-workspace-inbox-router-lead workspace (record))
                              (list id other-id)))
                     (niwa-workspace-inbox-reconcile workspace connection thread)
                     (niwa-test--await 5 "Lead copy publication was not attempted" attempted)
                     (setq other-mail (plist-get (mail other "a") :id))
                     (should-not (member "a" acks))
                     (niwa-workspace-inbox-bind-owner-task workspace connection thread id)))
                 (let ((status (symbol-function 'niwa-workspace-inbox-session-status)))
                   (cl-letf (((symbol-function 'niwa-workspace-inbox-session-status)
                              (lambda (scope session &rest args)
                                (if (equal id session) '(:inaccessible) (apply status scope session args)))))
                     (niwa-workspace-inbox-reconcile workspace connection thread)
                     (should-not (plist-get (receipt "a") :recipient))
                     (should-not (member "a" acks))))
                 (niwa-workspace-inbox-reconcile workspace connection thread)
                 ;; The unread lead is ordinary writer work: a REQUEST to the bound recipient.
                 (should (eq 'REQUEST (plist-get (mail subscriber "a") :type)))
                 (should-not (string-search "Bound follow-up" (plist-get (mail subscriber "a") :payload)))
                 (should (equal id (plist-get (receipt "a") :recipient))))
               (should (equal id (niwa-workspace-inbox-route workspace connection thread)))
               (should (equal (and other-mail (list other-id)) (niwa-workspace-inbox--observers (record))))
               (when (eq scenario 'router-observed-promoted)
                 ;; A committed observer copy stays the only copy; promotion adds no REQUEST.
                 (should-not (plist-get (receipt "a") :recipient))
                 (should-not (cl-some (lambda (msg) (and (eq 'REQUEST (plist-get msg :type))
                                                         (equal "a" (plist-get (plist-get msg :meta) :event-id))))
                                      (niwa-agent-control-context-mailbox subscriber))))
               (when other-mail
                 (offer "a" "CORRECTED-WRITER")
                 (niwa-test--await 5 "The writer did not receive the correction"
                   (cl-some (lambda (msg) (string-search "CORRECTED-WRITER" (plist-get msg :payload)))
                            (niwa-agent-control-context-mailbox subscriber))))
               (should (string-search (if other-mail "CORRECTED-WRITER" "PROMOTED-LEAD")
                                      (niwa-inbox-test--consume subscriber engine)))
               (when (eq scenario 'router-observed-promoted-unpublished)
                 (niwa-test--await 5 "Writer claim was not acknowledged" (member "a" acks))
                 (should-not (niwa-workspace-inbox-bound-follow-up-p (record)))
                 (should (equal other-mail (plist-get (mail other "a") :id)))
                 (let ((text (niwa-inbox-test--consume other engine)))
                   (should-not (string-search "CORRECTED-WRITER" text))
                   (should (string-search "PROMOTED-LEAD" text))))
               ;; The writer receives the lead once, even after replay.
               (niwa-workspace-inbox-replay workspace connection)
               (should-not (string-search "PROMOTED-LEAD" (niwa-inbox-test--consume subscriber engine)))))
            ((or 'router-observed-lost-wake 'router-promoted-lost-wake)
             (offer "a" "SLEEPING-LEAD")
             (let* ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
                    (id (cdr (niwa-coordination-launch-task workspace "Sleeping subscriber" nil)))
                    (subscriber (niwa-workspace-inbox--resolve-session workspace id))
                    (mail-id nil))
               (cl-labels ((copy () (niwa-agent-control-session-mail-record subscriber mail-id)))
                 (niwa-inbox-test--take-router chat engine 1)
                 (should (niwa-workspace-router-subscribe chat (cons connection thread) id))
                 (setq mail-id (plist-get (mail subscriber "a") :id))
                 (niwa-test--await 5 "Lead copy was not committed with a wake" (plist-get (copy) :wake))
                 (niwa-test--await 5 "Lead copy was not acknowledged" (member "a" acks))
                 (when (eq scenario 'router-promoted-lost-wake)
                   (niwa-workspace-inbox-bind-owner-task workspace connection thread id)
                   (should (equal id (niwa-workspace-inbox-route workspace connection thread))))
                 (cl-letf (((symbol-function 'niwa-workspace-inbox--read)
                            (lambda (&rest _) (signal 'file-error '("Cannot read Inbox store")))))
                   (should (niwa-workspace-inbox-prune-wakes subscriber))
                   (should (niwa-workspace-inbox-claim-dispatch subscriber (copy)))
                   (should (plist-get (copy) :wake)))
                 ;; A crash between commit and wake leaves the unread copy committed but asleep.
                 (plist-put (copy) :wake nil)
                 (niwa-workspace-inbox-replay workspace connection)
                 (should (plist-get (copy) :wake))
                 (plist-put (copy) :wake nil)
                 (niwa-workspace-inbox-reconcile workspace connection thread)
                 (should (plist-get (copy) :wake))
                 (should (string-search "SLEEPING-LEAD" (niwa-inbox-test--consume subscriber engine)))
                 ;; Stop late reconciliation from reopening the chat during fixture cleanup.
                 (niwa-workspace-inbox-release workspace connection thread))))
            ((or 'router-threadless 'router-bounded)
             (let* ((extra (list :title (make-string 12000 ?Q) :author_login (make-string 8000 ?Z)))
                    (chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace))))
               (when (eq scenario 'router-threadless) (setq thread nil))
               (offer "a" "ROUTER-BODY" nil extra)
               (let ((msg (mail chat "a")))
                 (should (string-search "ROUTER-BODY" (plist-get msg :payload)))
                 (should (< (length (plist-get msg :payload)) 1500)))
               (let ((turn (niwa-inbox-test--take-router chat engine 1)))
                 (if thread
                     (progn
                       (niwa-workspace-router-complete-turn turn)
                       (should (eq 'router-declined (plist-get (receipt "a") :outcome))))
                   (let (result)
                     (with-current-buffer (niwa-session-root-buffer chat)
                       (niwa-pipeline-run-tool-outcome
                        (niwa-tool-ensure "delegate") (lambda (reply) (setq result reply))
                        (list :action "start" :connection connection :event_ref "a"
                              :assignment "Do the one-off task.")))
                     (should (eq 'success (plist-get result :status)))
                     (should (gethash "task_session" (json-parse-string (plist-get result :result))))
                     (should (eq 'router-routed (plist-get (receipt "a") :outcome)))))
                 (should (member "a" acks)))))
            ('hand-back
             (offer "a" "HANDBACK-START")
             (let ((target (session))
                   (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
                   (chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace))))
               (mail target "a")
               (should (string-search "HANDBACK-START" (uptake target)))
               (cl-letf (((symbol-function 'niwa-coordination-turn-kind) (lambda (_) 'owner))
                         ((symbol-function 'niwa-agent-control-enqueue-session-mail)
                          (lambda (recipient record &rest args)
                            (when (string-prefix-p "hand-back:" (plist-get record :id))
                              (throw 'hand-back 'cut))
                            (apply enqueue recipient record args))))
                 (should (eq 'cut (catch 'hand-back
                                    (niwa-workspace-router-hand-back target connection thread 1 "HAND-BACK-REASON" #'ignore)))))
               (should-not (niwa-workspace-inbox-route workspace connection thread))
               (let* ((pending (record)) (rev (plist-get pending :rev))
                      (pop (symbol-function 'niwa-workspace-inbox-pop-hand-back)) delivered retried)
                 (cl-letf (((symbol-function 'niwa-workspace-inbox-pop-hand-back)
                            (lambda (scope conn key current)
                              (should (= rev current))
                              (setq delivered (cl-find-if (lambda (msg) (string-prefix-p "hand-back:" (plist-get msg :id)))
                                                          (niwa-agent-control-context-mailbox chat)))
                              (funcall pop scope conn key (1- current)))))
                   (should (niwa-workspace-router-reconcile-hand-back workspace pending)))
                 (should delivered)
                 (should (equal pending (record)))
                 (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                            (lambda (recipient message &rest args)
                              (when (string-prefix-p "hand-back:" (plist-get message :id)) (setq retried t))
                              (apply enqueue recipient message args))))
                   (dotimes (_ 2) (niwa-workspace-inbox-replay workspace connection)))
                 (should-not retried)
                 (should-not (plist-get (record) :hand-backs))
                 (should (niwa-agent-control-mail-committed-p chat (plist-get delivered :id))))
               (niwa-test--await 5 "Release reason was lost"
                 (= 1 (cl-count-if (lambda (msg) (string-search "HAND-BACK-REASON" (plist-get msg :payload)))
                                   (niwa-agent-control-context-mailbox chat))))))))))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/admission (:quiet t)
  (niwa-inbox-test--recovery-case ,scenario 'gptel)
  (scenario)
  'router-admission 'primary-admission)

(niwa-deftest niwa-workspace-inbox-reconcile/recovery-matrix (:quiet t)
  (niwa-inbox-test--recovery-case ,scenario ,engine)
  (scenario engine)
  'observer 'gptel 'observer 'acp
  'observer-correction 'gptel 'observer-correction 'acp
  'observer-after-claim 'gptel 'observer-after-claim 'acp
  'observer-interrupted 'acp
  'first-save-live 'gptel 'first-save-live 'acp
  'first-save-released 'gptel 'first-save-released 'acp
  'first-save-cold 'gptel 'first-save-cold 'acp
  'fifo 'gptel 'fifo 'acp
  'empty-facts 'gptel 'empty-facts 'acp
  'ack-release 'gptel 'ack-release 'acp
  'plain-after 'gptel 'plain-after 'acp
  'semantic-before 'gptel 'semantic-before 'acp
  'semantic-after 'gptel 'semantic-after 'acp
  'budget 'gptel 'budget 'acp
  'router-correction 'gptel 'router-correction 'acp
  'router-resume 'gptel 'router-revoke-launching 'gptel
  'router-assignment-unknown 'gptel 'router-assignment-unknown 'acp
  'router-assignment-released 'gptel 'router-assignment-released 'acp
  'matcher-changed 'gptel 'matcher-changed 'acp
  'author-veto 'gptel 'author-veto 'acp
  'router-threadless 'gptel 'router-threadless 'acp
  'router-bounded 'gptel 'router-bounded 'acp
  'hand-back 'gptel 'hand-back 'acp
  'observer-veto 'gptel 'observer-veto 'acp
  'router-declined 'gptel 'router-declined 'acp
  'router-observed 'gptel 'router-observed 'acp
  'router-observed-close 'gptel 'router-observed-close 'acp
  'router-observed-other 'gptel 'router-observed-other 'acp
  'router-observed-correction 'gptel 'router-observed-correction 'acp
  'router-observed-promoted 'gptel 'router-observed-promoted 'acp
  'router-observed-promoted-unpublished 'gptel 'router-observed-promoted-unpublished 'acp
  'router-observed-lost-wake 'gptel 'router-observed-lost-wake 'acp
  'router-promoted-lost-wake 'gptel 'router-promoted-lost-wake 'acp)

(niwa-deftest niwa-workspace-inbox-reconcile/restart-close-before-claim (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-inbox-test--write-close-settings workspace connection t)
    (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
      (let ((start '(:thread-id "thread" :event-id "start" :facts (:author "alice" :body "UNCLAIMED-BEFORE-CLOSE")))
            (process (niwa-recording-test--start workspace connection)) session)
        (niwa-recording-test--offer process start t)
        (niwa-test--await 5 "Start was not published"
          (when-let* ((id (niwa-workspace-inbox-route workspace connection "thread")))
            (setq session (niwa-workspace-inbox--resolve-session workspace id))
            (and session (niwa-inbox-test--mail session connection "start" 1))))
        (should-not (niwa-recording-test--received process))
        (niwa-recording-test--stop process)
        (setq process (niwa-recording-test--start workspace connection))
        (should-not (string-search "UNCLAIMED-BEFORE-CLOSE"
                                  (niwa-inbox-test--uptake session 'gptel t)))
        (should (niwa-inbox-test--mail session connection "start" 1))
        ;; The recording fixture retries only when prompted; the old source is gone.
        (niwa-recording-test--offer process start t)
        (niwa-recording-test--offer process '(:thread-id "thread" :event-id "close" :facts (:author "alice" :kind "deleted")) t)
        (niwa-test--await 5 "Only terminal events should be acknowledged, in arrival order"
          (equal '("start" "close") (niwa-recording-test--received process)))
        (should (eq 'stale (plist-get (niwa-workspace-inbox-find-receipt workspace connection "start") :outcome)))
        (should (eq 'closed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "close") :outcome)))
        (should-not (niwa-workspace-inbox-route workspace connection "thread"))
        (should-not (string-search "UNCLAIMED-BEFORE-CLOSE"
                                  (niwa-inbox-test--uptake session 'acp t)))))))

(niwa-deftest niwa-workspace-inbox-reconcile/created-owner (:quiet t)
  (niwa-inbox-test--with-workspace
    (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
      (let* ((event '(:thread-id "thread" :event-id "start" :facts (:author "alice" :body "CREATED-START")))
             (catalog (directory-file-name (niwa-session-artifacts-sessions-dir workspace)))
             (parked (concat catalog ".parked")) acks)
        (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (when ok (push ok acks))))
        (niwa-inbox-test--await-mail workspace connection "start")
        (let* ((id (niwa-workspace-inbox-route workspace connection "thread"))
               (session (niwa-workspace-inbox--resolve-session workspace id))
               (buffer (niwa-session-root-buffer session)))
          (should (niwa-inbox-test--mail session connection "start" 1))
          (should (plist-get (niwa-workspace-inbox-thread-binding workspace connection "thread") :created))
          (kill-buffer buffer)
          (if ,unknown
              (progn
                (rename-file catalog parked)
                (unwind-protect
                    (progn
                      (write-region "catalog inaccessible" nil catalog nil 'silent)
                      (should (equal '(:inaccessible) (niwa-workspace-inbox-session-status workspace id)))
                      (niwa-workspace-inbox-reconcile workspace connection "thread")
                      (should (equal id (niwa-workspace-inbox-route workspace connection "thread")))
                      (should (= 1 (niwa-workspace-inbox-binding-epoch workspace connection "thread")))
                      (should-not acks))
                  (when (file-regular-p catalog) (delete-file catalog))
                  (rename-file parked catalog)))
            (delete-directory (file-name-concat catalog id) t)
            (should (niwa-coordination-task-p workspace id))
            (should (equal '(:deleted) (niwa-workspace-inbox-session-status workspace id))))
          (niwa-workspace-inbox-reconcile workspace connection "thread")
          (niwa-inbox-test--await-mail workspace connection "start")
          (let* ((recipient (niwa-workspace-inbox-route workspace connection "thread"))
                 (epoch (if ,unknown 1 2))
                 (session (niwa-workspace-inbox--resolve-session workspace recipient)))
            (should (eq ,unknown (equal recipient id)))
            (should (= epoch (niwa-workspace-inbox-binding-epoch workspace connection "thread")))
            (should (niwa-inbox-test--mail session connection "start" epoch))
            (should-not acks)
            (should (string-search "CREATED-START" (niwa-inbox-test--uptake session 'gptel t)))
            (niwa-workspace-inbox-reconcile workspace connection "thread")
            (should (equal '(t) acks)))))))
  (unknown)
  :doc "Confirmed deletion after creation advances the epoch"
  nil
  :doc "An unreadable saved session keeps its reservation and recovers in place"
  t)

(niwa-deftest niwa-workspace-inbox-reconcile/semantic-fifo (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-commit-settings
     workspace connection '(:inbox (:semantic "Match regressions"
                                    :start_rules ((:name "alice" :when (:author "alice")))
                                    :follow_up_when (:author "carol"))))
    (let ((publish (symbol-function 'niwa-workspace-inbox--publish))
          (blocked t) (source (list t)) verdicts acks)
      (cl-labels ((offer (id author)
                    (niwa-workspace-inbox-submit
                     workspace connection `(:thread-id "thread" :event-id ,id :facts (:author ,author :body ,id))
                     (lambda (ok) (when ok (push id acks)))
                     (let ((offer-source source)) (lambda () (eq source offer-source)))))
                  (receipt (id) (niwa-workspace-inbox-find-receipt workspace connection id))
                  (reconcile () (niwa-workspace-inbox-reconcile workspace connection "thread")))
        (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore)
                  ((symbol-function 'niwa-workspace-inbox-semantic-request)
                   (lambda (_criterion _facts callback) (push callback verdicts)))
                  ((symbol-function 'niwa-workspace-inbox--publish)
                   (lambda (&rest args) (unless blocked (apply publish args)))))
          (offer "FIRST-FIFO" "alice")
          (offer "SECOND-FIFO" "carol")
          (niwa-test--await 5 "First semantic verdict was not requested" (= 1 (length verdicts)))
          (should (eq 'held (plist-get (receipt "SECOND-FIFO") :phase)))
          (when ,late
            (setq source nil)
            (niwa-workspace-inbox-release workspace connection "thread")
            (funcall (pop verdicts) '(match . "Stale verdict"))
            (should-not (niwa-workspace-inbox-route workspace connection "thread"))
            (should-not acks)
            (setq source (list t))
            (offer "FIRST-FIFO" "alice")
            (offer "SECOND-FIFO" "carol")
            (should (= 1 (length verdicts))))
          (funcall (pop verdicts) '(match . "Start permitted"))
          (should (eq 'deliver (plist-get (receipt "FIRST-FIFO") :phase)))
          (should (eq 'held (plist-get (receipt "SECOND-FIFO") :phase)))
          (should-not verdicts)
          (setq blocked nil)
          (reconcile)
          (niwa-test--await 5 "Follow-up verdict remained fenced after publication" (= 1 (length verdicts)))
          (should-not acks)
          (funcall (pop verdicts) '(match . "Follow-up permitted"))
          (should (eq 'follow-up (plist-get (receipt "SECOND-FIFO") :role)))
          (niwa-inbox-test--await-mail workspace connection "SECOND-FIFO")
          (let* ((id (plist-get (receipt "FIRST-FIFO") :recipient))
                 (session (niwa-workspace-inbox--resolve-session workspace id))
                 (body (niwa-inbox-test--uptake session 'acp t)))
            (should (equal id (plist-get (receipt "SECOND-FIFO") :recipient)))
            (should (< (string-search "FIRST-FIFO" body) (string-search "SECOND-FIFO" body))))
          (reconcile)
          (should (equal '("SECOND-FIFO" "FIRST-FIFO") acks))))))
  (late)
  :doc "Both semantic wait and unfinished publication fence later decisions"
  nil
  :doc "A late verdict cannot bind a released epoch, and a fresh verdict drains FIFO"
  t)

(niwa-deftest niwa-workspace-inbox-reconcile/router-fence (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-commit-settings
     workspace connection '(:source ("recording")
                            :inbox (:on_new_thread ask-router :close_when (:kind "deleted")
                                    :start_rules ((:name "alice" :when (:author "alice"))))))
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (destination (cons connection "thread")) acks)
      (cl-labels ((offer (id facts)
                    (niwa-workspace-inbox-submit
                     workspace connection `(:thread-id "thread" :event-id ,id :facts ,facts)
                     (lambda (ok) (when ok (push id acks)))))
                  (uptake (epoch)
                    (niwa-inbox-test--take-router session 'gptel epoch)))
        (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
          (offer "lead" '(:author "alice" :body "ROUTER-LEAD"))
          (let ((stale (uptake 1)))
            (should (niwa-workspace-router-authorized-p session destination))
            (should-not acks)
            (if ,close
                (offer "close" '(:kind "deleted"))
              (niwa-workspace-inbox-release workspace connection "thread"))
            (offer "fresh" '(:author "alice" :body "ROUTER-FRESH"))
            (should (= 2 (niwa-workspace-inbox-binding-epoch workspace connection "thread")))
            (should-not (niwa-workspace-router-authorized-p session destination))
            (should-error (niwa-workspace-router-start session destination "old" "Do not start" nil nil) :type 'user-error)
            (niwa-workspace-router-complete-turn stale)
            (should-not (member "fresh" acks))
            (should-not (niwa-workspace-inbox-route workspace connection "thread"))
            (should-not (plist-get (niwa-coordination--read workspace) :tasks))
            (niwa-workspace-router-complete-turn (uptake 2))
            (should (eq 'router-declined
                        (plist-get (niwa-workspace-inbox-find-receipt workspace connection "fresh") :outcome)))
            (should (member "fresh" acks)))))))
  (close)
  :doc "A Router turn cannot decide after release"
  nil
  :doc "A Router turn cannot decide after source close"
  t)

(defun niwa-inbox-test--await-mail (workspace connection event-id)
  "Wait for EVENT-ID's mail in WORKSPACE and CONNECTION, without starting a turn."
  (let (session)
    (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
      (niwa-test--await 5 (format "Mail for %s never committed" event-id)
        (when-let* ((event (niwa-workspace-inbox-find-receipt workspace connection event-id))
                    (id (plist-get event :recipient))
                    ((setq session (niwa-workspace-inbox--resolve-session workspace id))))
          (niwa-agent-control-mail-committed-p
           session (niwa-workspace-inbox--mail-id connection event-id (plist-get event :epoch)))))
      (niwa-session-publication-barrier session))))

;;; Receive and persist

(niwa-deftest niwa-workspace-inbox-submit/dispatches-via-real-launch-primitive ()
  (niwa-inbox-test--with-workspace
    (niwa-recording-test--offer
     (niwa-recording-test--start workspace connection)
     '(:event-id "ev-01" :thread-id "th-01" :facts (:author "alice" :body "Fix this")))
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-01"))
           (task-id (plist-get receipt :recipient)))
      (should (eq 'claimed (plist-get receipt :phase)))
      (should task-id)
      (should (eq :live (car (niwa-workspace-inbox-session-status workspace task-id))))
      (should (equal task-id (niwa-workspace-inbox-route workspace connection "th-01"))))))

(niwa-deftest niwa-workspace-inbox-submit/same-truncated-event-id-across-connections-stays-independent
  (:doc "Two different connections admitting event ids that share the same
first characters must never collide into one task: the launch primitive
gets-or-creates its chat buffer by exact display-name string, so a naive
name built only from a truncated event-id can silently reuse an unrelated
connection's session, co-mingling two sources' prompts into one buffer.
The task's own display name must disambiguate by connection and a fresh
random component, never by event-id alone.")
  (niwa-inbox-test--with-workspace
    (let ((other-connection "other-connection"))
      (niwa-workspace-inbox-write-settings
       workspace other-connection
       (niwa-recording-test--settings
        other-connection 'allow
        (list (list :name "alice-rule" :when '(:author "alice") :reply_permission 'inherit))))
      (niwa-recording-test--offer
       (niwa-recording-test--start workspace connection)
       '(:event-id "ev-same-prefix-a" :thread-id "th-collide-a" :facts (:author "alice")))
      (niwa-recording-test--offer
       (niwa-recording-test--start workspace other-connection)
       '(:event-id "ev-same-prefix-b" :thread-id "th-collide-b" :facts (:author "alice")))
      (niwa-test--await 5 "Both independent turns must run in this fixture" (= 2 (length payloads)))
      (let ((task-a (niwa-workspace-inbox-route workspace connection "th-collide-a"))
            (task-b (niwa-workspace-inbox-route workspace other-connection "th-collide-b")))
        (should task-a)
        (should task-b)
        (should-not (equal task-a task-b))
        ;; Genuinely two independent live buffers, not the same buffer
        ;; answering to two names.
        (should-not (eq (cadr (niwa-workspace-inbox-session-status workspace task-a))
                        (cadr (niwa-workspace-inbox-session-status workspace task-b))))))))

(niwa-deftest niwa-workspace-inbox-submit/dispatched-task-has-stage-reply-active ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-tool" :thread-id "th-tool" :facts (:author "alice" :body "Fix this"))
     #'ignore)
    (niwa-inbox-test--await-mail workspace connection "ev-tool")
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-tool"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      (with-current-buffer buffer
        ;; Eagerly active, not merely discoverable: an Inbox-dispatched task
        ;; must not need ToolSearch to find its own reply tool.
        (should (cl-some (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                         gptel-tools))))))

;;; Source-close rule: unconditional precedence, no turn/launch

(defun niwa-inbox-test--write-close-settings (workspace connection &optional with-rule)
  "Give CONNECTION a `:close_when' matching `:kind \"deleted\"' in WORKSPACE.
WITH-RULE, when non-nil, also keeps an `alice-rule' start rule active so a
close fact's precedence over a simultaneously-matching start rule can be
exercised."
  (niwa-workspace-inbox-write-settings
   workspace connection
   (list :connection connection
        :outbox (list :reply_permission 'allow)
        :inbox (list :start_rules
                     (if with-rule
                         (list (list :name "alice-rule" :when '(:author "alice")
                                    :reply_permission 'inherit))
                       nil)
                     :close_when (list :kind "deleted")))))

(niwa-deftest niwa-workspace-inbox-submit/close-rule-precedes-unbound-matching-start-rule
  (:doc "A close fact that would ALSO match an active start rule, on a
thread never bound at all, still closes: the close rule's precedence is
unconditional, not merely a property of an already-bound thread.")
  (niwa-inbox-test--with-workspace
    (niwa-inbox-test--write-close-settings workspace connection t)
    (let (acked)
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-close-fresh" :thread-id "th-never-bound"
         :facts (:author "alice" :kind "deleted"))
       (lambda (ok) (setq acked ok)))
      (should (eq t acked))
      (should (eq 'closed (plist-get (niwa-workspace-inbox-find-receipt
                                      workspace connection "ev-close-fresh")
                                     :outcome)))
      (should-not (niwa-workspace-inbox-route workspace connection "th-never-bound")))))

;;; Rule evaluation

(niwa-deftest niwa-workspace-inbox-eval-rule/match ()
  (should (niwa-workspace-inbox-eval-rule '(:when (:author "alice")) '(:author "alice"))))

(niwa-deftest niwa-workspace-inbox-eval-rule/no-match ()
  (should-not (niwa-workspace-inbox-eval-rule '(:when (:author "alice")) '(:author "bob"))))

(niwa-deftest niwa-workspace-inbox-eval-rule/empty-matcher ()
  (should (niwa-workspace-inbox-eval-rule '(:when nil) '(:author "x"))))

(niwa-deftest niwa-workspace-inbox-eval-rule/t-matches-truthy ()
  (should (niwa-workspace-inbox-eval-rule '(:when (:mentions_agent t)) '(:mentions_agent "yes"))))

(niwa-deftest niwa-workspace-inbox-submit/no-dispatch-without-matching-rule ()
  (niwa-inbox-test--with-workspace
    (let (acked)
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-nomatch" :thread-id "th-nomatch" :facts (:author "carol"))
       (lambda (ok) (setq acked ok)))
      (should (eq t acked))
      (should (eq 'no-match (plist-get (niwa-workspace-inbox-find-receipt
                                        workspace connection "ev-nomatch")
                                       :outcome)))
      (should-not (niwa-workspace-inbox-route workspace connection "th-nomatch")))))

;;; Follow-up routing (A3): a known thread never re-evaluates rules

(niwa-deftest niwa-workspace-inbox-bound-follow-up-p ()
  (let ((event '(:role follow-up :phase claimed :recipient "task" :epoch 2)))
    (dolist (change '(nil (:role start) (:phase deliver) (:recipient "other") (:epoch 1)))
      (should (eq (not change)
                  (niwa-workspace-inbox-bound-follow-up-p
                   (list :owner '(:session "task") :epoch 2 :events (list (append change event)))))))))

(niwa-deftest niwa-workspace-inbox-submit/routes-follow-up-without-new-session ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-a1" :thread-id "th-a1" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-mail workspace connection "ev-a1")
    (let ((task-id (niwa-workspace-inbox-route workspace connection "th-a1")))
      (should task-id)
      (niwa-workspace-inbox-submit
       workspace connection
       ;; An author a rule would reject on its own: proves routing, not
       ;; re-matching, decided this.
       '(:event-id "ev-a2" :thread-id "th-a1" :facts (:author "carol" :body "Still failing?"))
       #'ignore)
      (niwa-inbox-test--await-mail workspace connection "ev-a2")
      (let* ((session (niwa-workspace-inbox--resolve-session workspace task-id))
             (epoch (niwa-workspace-inbox-binding-epoch workspace connection "th-a1")))
        (should (string-prefix-p "Thread: " (plist-get (niwa-inbox-test--mail session connection "ev-a1" epoch) :payload)))
        (should (string-prefix-p "Bound follow-up\nThread: "
                                 (plist-get (niwa-inbox-test--mail session connection "ev-a2" epoch) :payload))))
      (should (equal task-id (plist-get (niwa-workspace-inbox-find-receipt
                                         workspace connection "ev-a2")
                                        :recipient))))))

(niwa-deftest niwa-workspace-inbox-submit/regrants-stage-reply-after-independent-resume ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-regrant1" :thread-id "th-regrant" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-mail workspace connection "ev-regrant1")
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-regrant"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      ;; Simulate a buffer resumed through the ordinary session catalog,
      ;; independently of this plugin, before this event ever arrived: the
      ;; buffer is genuinely live, but its Outbox grant never ran in
      ;; this process.
      (with-current-buffer buffer
        (setq-local niwa-preset-extra-tool-specs nil)
        (setq-local gptel-tools (cl-remove-if (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                                               gptel-tools))
        (should-not (cl-some (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                             gptel-tools)))
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-regrant2" :thread-id "th-regrant" :facts (:author "alice"))
       #'ignore)
      (niwa-inbox-test--await-mail workspace connection "ev-regrant2")
      (with-current-buffer buffer
        (should (cl-some (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                         gptel-tools))))))

(niwa-deftest niwa-workspace-inbox-session-start/regrants-before-any-inbox-event
  (:doc "An owner's own ordinary catalog resume of a responsible root --
before any Inbox event ever reaches it -- must still carry the Outbox
grant, so a local prompt typed right after resuming can use it.  This is
the generic `niwa-session-start-hook' listener's own scenario, distinct
from a follow-up Inbox event's defensive re-grant in
`niwa-workspace-inbox--resolve-session': here nothing Inbox-specific runs
at all before the grant must already be in place.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-startgrant" :thread-id "th-startgrant" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-mail workspace connection "ev-startgrant")
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-startgrant"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      (with-current-buffer buffer
        ;; Strip the grant, exactly as a buffer that had never been
        ;; dispatched in this process would lack it, then run only the
        ;; generic session-start machinery an ordinary catalog resume
        ;; triggers -- no Inbox submit, no `--resolve-session' call.
        (setq-local niwa-preset-extra-tool-specs nil)
        (setq-local gptel-tools (cl-remove-if (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                                               gptel-tools))
        (should-not (cl-some (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                             gptel-tools))
        (run-hooks 'niwa-session-start-hook)
        (should (cl-some (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                         gptel-tools))
        ;; Drain the resume hook's deferred Inbox reconciliation in its own workspace.
        (let (drained)
          (run-at-time 0 nil (lambda () (setq drained t)))
          (niwa-test--await 5 "Resume reconciliation did not drain" drained))))))

(niwa-deftest niwa-workspace-inbox-session-start/ignores-released-binding
  (:doc "Negative control: a released thread's former task must never be
granted Outbox merely because its own session once was responsible --
`niwa-workspace-inbox-release' revokes exactly this.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-released-grant" :thread-id "th-released-grant" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-mail workspace connection "ev-released-grant")
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-released-grant"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      (niwa-workspace-inbox-release workspace connection "th-released-grant")
      (with-current-buffer buffer
        (setq-local niwa-preset-extra-tool-specs nil)
        (setq-local gptel-tools (cl-remove-if (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                                               gptel-tools))
        (run-hooks 'niwa-session-start-hook)
        (should-not (cl-some (lambda (tool) (equal "outbox" (gptel-tool-name tool)))
                             gptel-tools))))))

;;; Release

(niwa-deftest niwa-workspace-inbox-release/stops-follow-up-routing ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-rel1" :thread-id "th-rel" :facts (:author "alice"))
     #'ignore)
    (niwa-test--await 5 "Start was not claimed"
      (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-rel1") :phase)))
    (should (niwa-workspace-inbox-route workspace connection "th-rel"))
    (niwa-workspace-inbox-release workspace connection "th-rel")
    (should-not (niwa-workspace-inbox-route workspace connection "th-rel"))
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-rel2" :thread-id "th-rel" :facts (:author "carol"))
     #'ignore)
    (should (eq 'no-match (plist-get (niwa-workspace-inbox-find-receipt
                                      workspace connection "ev-rel2")
                                     :outcome)))))

;;; Inactivity: no background monitor, only a lazy check at local ingress

(defun niwa-inbox-test--backdate (workspace connection thread-id seconds)
  "Set WORKSPACE's CONNECTION owner on THREAD-ID to SECONDS of inactivity."
  (let ((thread (niwa-workspace-inbox-thread-record workspace connection thread-id)))
    (should (niwa-workspace-inbox--tx
             workspace connection thread-id (plist-get thread :rev)
             (lambda (current)
               (setf (plist-get (plist-get current :owner) :last-activity) (- (float-time) seconds))
               current)))))

(niwa-deftest niwa-workspace-inbox-submit/inactive-binding-releases-and-rematches
  (:doc "A thread whose binding has gone stale past the connection's own
configured `:inactivity_seconds' is released on the very next local
ingress -- no timer, no background monitor, only this lazy check inside
admission itself -- and that same event then falls through to ordinary
start-rule matching, same as any other never-bound thread.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "alice-rule" :when '(:author "alice") :reply_permission 'inherit)
            (list :name "bob-rule" :when '(:author "bob") :reply_permission 'inherit))))
    (niwa-workspace-inbox-accept-pending-settings workspace connection)
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-stale1" :thread-id "th-stale" :facts (:author "alice"))
     #'ignore)
    (niwa-test--await 5 "Start was not claimed"
      (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-stale1") :phase)))
    (let ((original (niwa-workspace-inbox-route workspace connection "th-stale")))
      (should original)
      (niwa-inbox-test--backdate workspace connection "th-stale" 1000)
      ;; Now give the connection an inactivity ceiling shorter than that
      ;; backdated age.
      (let ((settings (niwa-workspace-inbox-connection-settings workspace connection)))
        (niwa-workspace-inbox-write-settings
         workspace connection
         (plist-put (copy-sequence settings) :inbox
                    (plist-put (copy-sequence (plist-get settings :inbox))
                               :inactivity_seconds 60))))
      (should-not (niwa-workspace-inbox-pending-settings workspace connection))
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-stale2" :thread-id "th-stale" :facts (:author "bob"))
       #'ignore)
      (niwa-inbox-test--await-mail workspace connection "ev-stale2")
      ;; A genuinely fresh bind, not a routed follow-up to the stale
      ;; original: the thread's own start rule is now "bob-rule" --
      ;; "alice"'s facts could never have matched it -- proving this event
      ;; was rematched from scratch, not routed through the old binding
      ;; (which carried "alice-rule" and no rule re-evaluation at all).
      ;; The retained task can be reused, so the rule is the rematch evidence.
      (should (equal "bob-rule" (niwa-workspace-inbox-thread-rule
                                workspace connection "th-stale")))
      (should (> (niwa-workspace-inbox-binding-epoch workspace connection "th-stale")
                1)))))

(niwa-deftest niwa-workspace-inbox-submit/activity-touch-prevents-staleness
  (:doc "Genuine ongoing follow-up activity refreshes the binding's own
activity record on every routed event, so a thread used right up to the
inactivity ceiling never goes stale underneath active work.")
  (niwa-inbox-test--with-workspace
    (let ((settings (niwa-workspace-inbox-connection-settings workspace connection)))
      (niwa-workspace-inbox-write-settings
       workspace connection
       (plist-put (copy-sequence settings) :inbox
                  (plist-put (copy-sequence (plist-get settings :inbox))
                             :inactivity_seconds 60))))
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-touch1" :thread-id "th-touch" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-mail workspace connection "ev-touch1")
    (let ((original (niwa-workspace-inbox-route workspace connection "th-touch")))
      ;; Backdate the binding's own activity close to -- but still inside --
      ;; the ceiling.  Only a real touch on the next routed follow-up, not
      ;; merely a value still fresh from `--bind' moments ago, can explain
      ;; the refreshed value checked below.
      (niwa-inbox-test--backdate workspace connection "th-touch" 55)
      ;; A follow-up well inside the ceiling must touch, not release.
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-touch2" :thread-id "th-touch" :facts (:author "carol"))
       #'ignore)
      (niwa-inbox-test--await-mail workspace connection "ev-touch2")
      (should (equal original (niwa-workspace-inbox-route workspace connection "th-touch")))
      ;; The follow-up must refresh the stored activity rather than merely route.
      (should (< (- (float-time)
                   (plist-get (niwa-workspace-inbox-thread-binding workspace connection "th-touch")
                              :last-activity))
                2)))))

(niwa-deftest niwa-workspace-inbox-submit/no-inactivity-ceiling-never-releases
  (:doc "Negative control: a connection with no `:inactivity_seconds'
configured at all -- the default, matching every connection's settings
before this field existed -- never auto-releases, however old the
binding's own activity record is.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-nolimit1" :thread-id "th-nolimit" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-mail workspace connection "ev-nolimit1")
    (let ((original (niwa-workspace-inbox-route workspace connection "th-nolimit")))
      (niwa-inbox-test--backdate workspace connection "th-nolimit" 100000)
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-nolimit2" :thread-id "th-nolimit" :facts (:author "carol"))
       #'ignore)
      (niwa-inbox-test--await-mail workspace connection "ev-nolimit2")
      (should (equal original (niwa-workspace-inbox-route workspace connection "th-nolimit"))))))

(niwa-deftest niwa-workspace-inbox-effective-permission/denies-after-release
  (:doc "A released thread's binding carries a real `allow'-ceiling rule right
up to release.  Release must revoke that authority outright, not leave a
staged-but-undelivered reply able to fall back to the connection's raw
ceiling as though the thread had never carried a rule at all.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-rel-perm" :thread-id "th-rel-perm" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-mail workspace connection "ev-rel-perm")
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-rel-perm")))
    (niwa-workspace-inbox-release workspace connection "th-rel-perm")
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                             workspace connection "th-rel-perm")))))

;;; Effective permission: settings/rule/ceiling interaction sample cases

(niwa-deftest niwa-workspace-inbox-effective-permission/ceiling-draft-only-overrides-rule-allow ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'draft-only
      (list (list :name "r" :when nil :reply_permission 'allow))))
    (niwa-workspace-inbox--bind workspace connection "th-ceiling" "sess-x" "r")
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-ceiling")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/rule-inherit-uses-ceiling ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'inherit))))
    (niwa-workspace-inbox--bind workspace connection "th-inherit" "sess-x" "r")
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-inherit")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/deleted-rule-denies
  (:doc "The rule that originally admitted this thread no longer exists in
current settings (deleted or renamed since): the original authority can no
longer be confirmed, so this fails closed rather than falling back to the
connection ceiling.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'inherit))))
    (niwa-workspace-inbox--bind workspace connection "th-del" "sess-x" "r")
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow nil))
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-del")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/direct-bind-without-rule-uses-ceiling ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow nil))
    (niwa-workspace-inbox--bind workspace connection "th-direct" "sess-x")
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-direct")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/never-bound-thread-uses-ceiling ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'draft-only nil))
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-never-bound")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/unreadable-settings-store-denies ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow nil))
    (niwa-workspace-inbox--bind workspace connection "th-corrupt" "sess-x")
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-corrupt")))
    (write-region "not a valid (plist" nil
                  (niwa-workspace-inbox--settings-file workspace) nil 'silent)
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-corrupt")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/unreadable-routing-store-denies ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'inherit))))
    (niwa-workspace-inbox--bind workspace connection "th-route-corrupt" "sess-x" "r")
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-route-corrupt")))
    ;; An incomplete form (missing closing parens) reliably signals at read
    ;; time; a bare symbol followed by stray text would not -- `read' only
    ;; needs its first complete form, and a downstream accessor can tolerate
    ;; a non-list value silently instead of erroring.
    (write-region "(:threads (:connection \"x\"" nil
                  (niwa-workspace-inbox--file workspace) nil 'silent)
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-route-corrupt")))))

;;; Resume status: deleted vs. inaccessible (never conflated)

(niwa-deftest niwa-workspace-inbox-session-status/unknown-id-is-deleted ()
  (niwa-inbox-test--with-workspace
    ;; The sessions directory itself is real and listable; this id simply
    ;; never existed in it -- confirmed absence, not a guess.
    (make-directory (niwa-session-artifacts-sessions-dir workspace) t)
    (should (eq :deleted (car (niwa-workspace-inbox-session-status
                               workspace "never-existed-id"))))))

(niwa-deftest niwa-workspace-inbox-session-status/unreadable-catalog-is-inaccessible ()
  (niwa-inbox-test--with-workspace
    (let ((sessions-dir (niwa-session-artifacts-sessions-dir workspace)))
      (make-directory sessions-dir t)
      (set-file-modes sessions-dir #o000)
      (unwind-protect
          ;; The parent listing itself fails: absence cannot be confirmed.
          (should (eq :inaccessible (car (niwa-workspace-inbox-session-status
                                         workspace "whatever-id"))))
        (set-file-modes sessions-dir #o755)))))

(niwa-deftest niwa-workspace-inbox-submit/payload-is-a-bounded-authored-string ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-text" :thread-id "th-text"
       :facts (:author "alice" :body "Please check this"))
     #'ignore)
    (niwa-inbox-test--await-mail workspace connection "ev-text")
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-text"))
           (session (niwa-workspace-inbox--resolve-session
                     workspace (plist-get receipt :recipient)))
           (record (niwa-inbox-test--mail session connection "ev-text" (plist-get receipt :epoch))))
      (should (stringp (plist-get record :payload)))
      (should (string-match-p "alice" (plist-get record :payload)))
      (should (string-match-p "Please check this" (plist-get record :payload)))
      ;; The model's only way to learn which id to call Outbox with.
      (should (string-match-p "ev-text" (plist-get record :payload))))))

;;; Settings widening waits for owner acceptance

(niwa-deftest niwa-workspace-inbox-write-settings/widening-waits-for-acceptance (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'draft-only))
    (should (eq 'draft-only
               (plist-get (plist-get (niwa-workspace-inbox-connection-settings
                                      workspace connection)
                                     :outbox)
                          :reply_permission)))
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow))
    ;; Still draft-only: the widening is pending, not applied.
    (should (eq 'draft-only
               (plist-get (plist-get (niwa-workspace-inbox-connection-settings
                                      workspace connection)
                                     :outbox)
                          :reply_permission)))
    (should (niwa-workspace-inbox-pending-settings workspace connection))
    (niwa-workspace-inbox-accept-pending-settings workspace connection)
    (should (eq 'allow
               (plist-get (plist-get (niwa-workspace-inbox-connection-settings
                                      workspace connection)
                                     :outbox)
                          :reply_permission)))))

(niwa-deftest niwa-workspace-inbox-write-settings/rule-level-widening-under-same-ceiling-waits
  (:quiet t :doc "A changed rule's own `:reply_permission' can widen what a thread
bound to it actually gets, even while the connection's bare ceiling never
moves: the ceiling-only comparison the old code used missed exactly this.
Detection must be a durable per-name resolution, not a position or identity
assumption, so this also covers a rule kept at the same name throughout.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'draft-only))))
    (niwa-workspace-inbox--bind workspace connection "th-rulewiden" "sess-x" "r")
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-rulewiden")))
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'allow))))
    ;; Still draft-only: the connection ceiling never changed, but the
    ;; rule's own permission widened, and that alone must still wait.
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-rulewiden")))
    (should (niwa-workspace-inbox-pending-settings workspace connection))
    (niwa-workspace-inbox-accept-pending-settings workspace connection)
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                       workspace connection "th-rulewiden")))))

(niwa-deftest niwa-workspace-inbox-write-settings/brand-new-rule-applies-immediately
  (:doc "Negative control: introducing a rule CURRENT never named at all,
even one resolving above `draft-only', is not a widening of anything the
owner already had a stance on, and applies at once -- ordinary Inbox
configuration routinely adds and renames rules; gating every addition
would make that unusable.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "new-rule" :when nil :reply_permission 'allow))))
    (should-not (niwa-workspace-inbox-pending-settings workspace connection))
    (should (niwa-workspace-inbox--rule-by-name
            (niwa-workspace-inbox-connection-settings workspace connection)
            "new-rule"))))

(niwa-deftest niwa-workspace-inbox-write-settings/narrowing-applies-immediately
  (:doc "Negative control: a change that only narrows -- here, a rule that
used to grant `allow' now grants `draft-only', ceiling unchanged -- is never
gated; it must apply at once, with nothing left pending.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'allow))))
    (niwa-workspace-inbox--bind workspace connection "th-narrow" "sess-x" "r")
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'draft-only))))
    (should-not (niwa-workspace-inbox-pending-settings workspace connection))
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-narrow")))))

;;; Description refresh: explicit owner overrides as data, not inferred

(niwa-deftest niwa-workspace-inbox-refresh-settings/preserves-sibling-inbox-keys
  (:doc "A refresh must not rebuild `:inbox'/`:outbox' from just the two
keys it merges: `:close_when' and `:inactivity_seconds' sitting alongside
`:start_rules' in NEW-DEFAULTS have to survive untouched, or every
refresh would silently disable an active close rule and inactivity
release.")
  (niwa-inbox-test--with-workspace
    (let ((new-defaults
           (list :outbox (list :reply_permission 'draft-only)
                 :inbox (list :start_rules
                              (list (list :name "alice-rule" :when '(:author "alice")
                                          :reply_permission 'inherit))
                              :close_when (list :kind "deleted")
                              :inactivity_seconds 900))))
      (niwa-workspace-inbox-refresh-settings workspace connection new-defaults)
      (let ((merged (niwa-workspace-inbox-connection-settings workspace connection)))
        (should (equal (list :kind "deleted")
                      (plist-get (plist-get merged :inbox) :close_when)))
        (should (= 900 (plist-get (plist-get merged :inbox) :inactivity_seconds)))))))

(niwa-deftest niwa-workspace-inbox-refresh-settings/explicit-override-survives-same-value-as-default
  (:doc "Negative control: the owner picking exactly the same value a
default already has is still an override that must outlive a later
refresh whose default for that rule changes -- never inferred from a
value difference against whatever the default used to be.")
  (niwa-inbox-test--with-workspace
    (let* ((rule-allow (list :name "alice-rule" :when '(:author "alice")
                             :reply_permission 'allow))
           (defaults-1 (list :outbox (list :reply_permission 'allow)
                             :inbox (list :start_rules (list rule-allow))))
           (overrides (list :inbox (list :start_rules (list rule-allow)))))
      (niwa-workspace-inbox-refresh-settings workspace connection defaults-1 overrides)
      (should (eq 'allow (niwa-workspace-inbox-effective-permission
                         workspace connection nil)))
      ;; A later refresh narrows the *default* for this rule; the owner's
      ;; retained override (never resupplied) must still win.
      (let ((defaults-2 (list :outbox (list :reply_permission 'allow)
                              :inbox (list :start_rules
                                          (list (list :name "alice-rule"
                                                      :when '(:author "alice")
                                                      :reply_permission 'draft-only))))))
        (niwa-workspace-inbox-refresh-settings workspace connection defaults-2)
        (should (equal rule-allow
                      (niwa-workspace-inbox--rule-by-name
                       (niwa-workspace-inbox-connection-settings workspace connection)
                       "alice-rule")))))))

(niwa-deftest niwa-workspace-inbox-refresh-settings/conflicting-override-leaves-settings-intact
  (:doc "A removed override target flags a conflict without changing active settings.")
  (niwa-inbox-test--with-workspace
    (let* ((rule '(:name "retired-rule" :when (:author "fixture") :reply_permission draft-only))
           (overrides (list :inbox (list :start_rules (list rule))))
           (original (list :outbox '(:reply_permission allow)
                           :inbox (list :start_rules (list rule))))
           (new-defaults '(:outbox (:reply_permission draft-only) :inbox (:start_rules nil)))
           warnings)
      (niwa-workspace-inbox-write-settings workspace connection original :overrides overrides)
      (cl-letf (((symbol-function 'display-warning)
                (lambda (_type msg &rest _) (push msg warnings))))
        (niwa-workspace-inbox-refresh-settings workspace connection new-defaults))
      (should (cl-some (lambda (w) (string-match-p "retired-rule" w)) warnings))
      (should (equal original (niwa-workspace-inbox-connection-settings workspace connection)))
      (should-not (niwa-workspace-inbox-pending-settings workspace connection)))))

(niwa-deftest niwa-workspace-inbox-refresh-settings/new-default-rule-waits-for-acceptance
  (:quiet t :doc "A brand-new rule introduced only by the plugin's own refreshed
defaults -- nobody's explicit override -- was reviewed by no one, so it
must wait for owner acceptance like any other widening, even though the
connection ceiling never moves and the generic widening check
deliberately ignores brand-new rule names on an ordinary direct write.")
  (niwa-inbox-test--with-workspace
    (let ((new-defaults (list :outbox (list :reply_permission 'allow)
                              :inbox (list :start_rules
                                          (list (list :name "alice-rule"
                                                      :when '(:author "alice")
                                                      :reply_permission 'inherit)
                                                (list :name "unreviewed-new"
                                                      :when nil
                                                      :reply_permission 'allow))))))
      (niwa-workspace-inbox-refresh-settings workspace connection new-defaults)
      (should (niwa-workspace-inbox-pending-settings workspace connection))
      (should-not (niwa-workspace-inbox--rule-by-name
                  (niwa-workspace-inbox-connection-settings workspace connection)
                  "unreviewed-new"))
      (niwa-workspace-inbox-accept-pending-settings workspace connection)
      (should (niwa-workspace-inbox--rule-by-name
              (niwa-workspace-inbox-connection-settings workspace connection)
              "unreviewed-new")))))

(niwa-deftest niwa-workspace-inbox-refresh-settings/owner-authored-new-rule-applies-immediately
  (:doc "Negative control: the same brand-new rule, but this time named in
the owner's own explicit OWNER-OVERRIDES, is the owner's own reviewed
choice and applies at once, exactly like a direct settings write would.")
  (niwa-inbox-test--with-workspace
    (let* ((new-rule (list :name "owner-new" :when nil :reply_permission 'allow))
           (new-defaults (list :outbox (list :reply_permission 'allow)
                               :inbox (list :start_rules
                                           (list (list :name "alice-rule"
                                                       :when '(:author "alice")
                                                       :reply_permission 'inherit)
                                                 new-rule))))
           (overrides (list :inbox (list :start_rules (list new-rule)))))
      (niwa-workspace-inbox-refresh-settings workspace connection new-defaults overrides)
      (should-not (niwa-workspace-inbox-pending-settings workspace connection))
      (should (niwa-workspace-inbox--rule-by-name
              (niwa-workspace-inbox-connection-settings workspace connection)
              "owner-new")))))

(niwa-deftest niwa-workspace-inbox-accept-pending-settings/retains-overrides-through-acceptance
  (:quiet t :doc "Accepting a pending refreshed revision must not lose the
explicit override set that refresh stored alongside it: a later refresh
with no OWNER-OVERRIDES argument must still reuse it.")
  (niwa-inbox-test--with-workspace
    (let* ((rule-allow (list :name "alice-rule" :when '(:author "alice")
                             :reply_permission 'allow))
           (overrides (list :inbox (list :start_rules (list rule-allow))))
           ;; Ceiling widens draft-only -> allow, so this refresh waits.
           (defaults-1 (list :outbox (list :reply_permission 'allow)
                             :inbox (list :start_rules (list rule-allow)))))
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-test--settings connection 'draft-only))
      (niwa-workspace-inbox-refresh-settings workspace connection defaults-1 overrides)
      (should (niwa-workspace-inbox-pending-settings workspace connection))
      (niwa-workspace-inbox-accept-pending-settings workspace connection)
      ;; Now refresh again with a narrower default for the rule and no
      ;; overrides argument: the retained override must still win.
      (let ((defaults-2 (list :outbox (list :reply_permission 'allow)
                              :inbox (list :start_rules
                                          (list (list :name "alice-rule"
                                                      :when '(:author "alice")
                                                      :reply_permission 'draft-only))))))
        (niwa-workspace-inbox-refresh-settings workspace connection defaults-2)
        (should (equal rule-allow
                      (niwa-workspace-inbox--rule-by-name
                       (niwa-workspace-inbox-connection-settings workspace connection)
                       "alice-rule")))))))

;;; Sample match: a side-effect-free dry run

(niwa-deftest niwa-workspace-inbox-sample-match/returns-matched-rule-and-permission ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "bug" :when '(:kind "bug") :reply_permission 'inherit)
            (list :name "other" :when nil :reply_permission 'draft-only))))
    (should (equal '(:rule "bug" :permission allow)
                   (niwa-workspace-inbox-sample-match
                    workspace connection '(:kind "bug" :author "alice"))))))

(niwa-deftest niwa-workspace-inbox-sample-match/no-side-effects
  (:doc "A sample match never admits an event, starts a task, writes a
receipt or touches routing: only the connection's own settings are read.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow nil))
    (niwa-workspace-inbox-sample-match workspace connection '(:author "alice"))
    (should-not (plist-get (niwa-workspace-inbox--read workspace) :threads))))

(niwa-deftest niwa-workspace-inbox-sample-match/unreadable-settings-fails-closed ()
  (niwa-inbox-test--with-workspace
    (let ((file (niwa-workspace-inbox--settings-file workspace)))
      (make-directory (file-name-directory file) t)
      (with-temp-file file (insert "(:connections (:connection \"x\"")))
    (should (equal '(:rule nil :permission draft-only)
                   (niwa-workspace-inbox-sample-match
                    workspace connection '(:author "alice"))))))

;;; Persistence: a tight ambient print-length/print-level never truncates

(niwa-deftest niwa-workspace-inbox--read/rejects-retired-store (:quiet t)
  (niwa-inbox-test--with-workspace
    (let ((file (niwa-workspace-inbox--file workspace)) acked)
      (make-directory (file-name-directory file) t)
      (dolist (key '(:receipts :routing :merge-watches))
        (let ((bytes (format "(%S ((retained record)))\n" key)))
          (write-region bytes nil file nil 'silent)
          (let ((err (should-error
                      (niwa-workspace-inbox-submit
                       workspace connection '(:event-id "new" :thread-id "thread" :facts (:author "alice"))
                       (lambda (_) (setq acked t))))))
            (should (string-search "offline" (error-message-string err))))
          (should (equal bytes (with-temp-buffer (insert-file-contents file) (buffer-string))))
          (should-not acked)
          (let ((err (should-error (niwa-workspace-inbox--read workspace t))))
            (should (string-search "offline" (error-message-string err)))))))))

(niwa-deftest niwa-workspace-inbox--write/survives-ambient-print-truncation
  (:doc "Round-trip complete Inbox state and settings with tight print limits.")
  (let* ((root (make-temp-file "niwa-inbox-persist-" t))
         (workspace (niwa-workspace-get-or-create 'project root root "persist"))
         (events (mapcar (lambda (n)
                           (list :event-id (format "ev-%02d" n)
                                 :epoch 1 :phase 'claimed :recipient "task"))
                         (number-sequence 1 40)))
         (settings (list :outbox (list :reply_permission 'allow)
                        :inbox (list :start_rules
                                     (mapcar (lambda (n)
                                               (list :name (format "rule-%d" n)
                                                     :when (list :author (format "a-%d" n))
                                                     :reply_permission 'inherit))
                                             (number-sequence 1 10))))))
    (unwind-protect
        (let ((print-length 2) (print-level 2))
          (niwa-workspace-inbox--tx workspace "c" "thread" nil
                                   (lambda (thread) (plist-put thread :events events)))
          (should (equal events (plist-get (niwa-workspace-inbox-thread-record workspace "c" "thread") :events)))
          (niwa-workspace-inbox--settings-write-all
           workspace (list (list :connection "c" :settings settings)))
          (should (equal settings
                        (plist-get (car (niwa-workspace-inbox--settings-read-all workspace))
                                   :settings))))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/dropped-mail
  (:quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((buffer (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session buffer))
           (id (niwa-workspace-inbox--mail-id connection "dropped" 1))
           (text "DROPPED-INBOX-MAIL"))
      (niwa-workspace-inbox-submit
       workspace connection '(:event-id "dropped" :thread-id "thread" :facts (:author "bob"))
       #'ignore)
      (should (eq 'dropped (plist-get (niwa-workspace-inbox-find-receipt workspace connection "dropped") :phase)))
      (niwa-agent-control-enqueue-session-mail
       session (list :id id :type 'REQUEST :sender (concat "/inbox/" connection)
                     :recipient "/root" :payload text :held t
                     :meta (list :connection connection :event-id "dropped" :epoch 1)) nil)
      (niwa-agent-control-enqueue-session-mail
       session '(:id "ordinary" :type REPORT :sender "/other-root" :recipient "/root"
                 :payload "ORDINARY-REPORT" :held t) nil)
      (should (niwa-inbox-test--mail session connection "dropped" 1))
      (let ((body (niwa-inbox-test--uptake session ,engine ,live)))
        (should (string-search "ORDINARY-REPORT" body))
        (should-not (string-search text body)))))
  (engine live)
  :doc "gptel with a live buffer"
  'gptel t
  :doc "gptel without a live buffer"
  'gptel nil
  :doc "ACP with a live buffer"
  'acp t
  :doc "ACP without a live buffer"
  'acp nil)

(defun niwa-inbox-test--hook-request (workspace connection sizes &rest event-ids)
  "Return (SESSION REQUEST . RECORDS) for Inbox mail on one thread.
WORKSPACE and CONNECTION name the Inbox.  SIZES are the body lengths of
EVENT-IDS, which must be unread when the ACP hook first sees them."
  ;; The gptel transport stub records the payload only after mail is claimed.
  ;; Hold the automatic wake, not intake, while preparing the ACP request.
  (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
    (cl-mapc (lambda (id size)
               (niwa-workspace-inbox-submit
                workspace connection
                `(:event-id ,id :thread-id "th-hook"
                  :facts (:author "alice" :body ,(make-string size ?x)))
                #'ignore)
               (niwa-inbox-test--await-mail workspace connection id))
             event-ids sizes))
  (should-not niwa-coordination-test--payloads)
  (let* ((session (niwa-workspace-inbox--resolve-session
                   workspace (niwa-workspace-inbox-route workspace connection "th-hook")))
         (buffer (niwa-session-root-buffer session))
         (request (with-current-buffer buffer (niwa-request-begin session)))
         (records (niwa-tools--mailbox-new-messages session buffer t)))
    (should (equal event-ids (mapcar (lambda (record) (plist-get (plist-get record :meta) :event-id))
                                    records)))
    (dolist (id event-ids)
      (should (eq 'deliver (plist-get (niwa-workspace-inbox-find-receipt workspace connection id) :phase))))
    (setf (niwa-engine-info request) (list :buffer buffer))
    (cons session (cons request records))))

(defun niwa-inbox-test--partial-hook (request first)
  "Prepare REQUEST's hook with room for FIRST but not both messages."
  ;; Give just this batch fixed-size context independent of the preset's guidance.
  (let ((niwa-context-components nil)
        (extra `(:entries ((:type context-workspace-config :body ,(make-string 7500 ?y))))))
    (should (niwa-claude-code-context-prepare request nil extra)))
  (let ((batch (plist-get (niwa-engine-info request) :niwa-claude-context-pending)))
    (should (eq 'hook (plist-get batch :route)))
    (should (equal (list first) (plist-get batch :messages)))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/hook-leftover-is-claimed-only-when-selected
  (:doc "ACP's hook batch emits only what fits; mail it leaves behind must not
be claimed (and so later retired as interrupted) before it is ever emitted.")
  (niwa-inbox-test--with-workspace
    (pcase-let* ((`(,session ,request ,first ,second)
                  (niwa-inbox-test--hook-request
                   workspace connection '(300 3900) "ev-hook-1" "ev-hook-2"))
                 (phase (lambda (id)
                          (plist-get (niwa-workspace-inbox-find-receipt workspace connection id) :phase))))
      (niwa-inbox-test--partial-hook request first)
      (should (eq 'claimed (funcall phase "ev-hook-1")))
      (should (eq 'deliver (funcall phase "ev-hook-2")))
      ;; The first batch is received; the leftover is still eligible next round.
      (niwa-agent-control-acknowledge-mail session (list first))
      (setf (niwa-engine-info request)
            (plist-put (niwa-engine-info request) :niwa-claude-context-pending nil))
      (should (niwa-claude-code-context-prepare request))
      (let ((batch (plist-get (niwa-engine-info request) :niwa-claude-context-pending)))
        (should (eq 'hook (plist-get batch :route)))
        (should (equal (list second) (plist-get batch :messages))))
      (should (eq 'claimed (funcall phase "ev-hook-2"))))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/hook-claim-failure-fails-closed ()
  (niwa-inbox-test--with-workspace
    (pcase-let* ((`(,session ,request ,record)
                  (niwa-inbox-test--hook-request
                   workspace connection '(100) "ev-hook-fail"))
                 (writes nil))
      (cl-letf (((symbol-function 'niwa-workspace-inbox--write)
                 (lambda (_workspace store)
                   (push (plist-get (car (plist-get (car (plist-get store :threads)) :events)) :phase) writes)
                   (signal 'file-error '("Claim write failed")))))
        (condition-case nil (niwa-claude-code-context-prepare request) (file-error nil)))
      (should (equal '(claimed) writes))
      (should-not payloads)
      (should-not (plist-get (plist-get (niwa-engine-info request) :niwa-claude-context-pending) :messages))
      (should (eq 'deliver (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-hook-fail") :phase)))
      (should (equal (list record) (niwa-agent-control-context-mailbox session))))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/lost-hook-reply-redelivers-once (:quiet t)
  ;; A hook reply whose write failed proves Claude never saw its claimed event.
  (niwa-inbox-test--with-workspace
    (pcase-let* ((`(,session ,request ,record)
                  (niwa-inbox-test--hook-request workspace connection '(100) "ev-lost"))
                 (phase (lambda ()
                          (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-lost") :phase))))
      (should (plist-get (niwa-claude-code--control request '(:hook_event_name "PostToolBatch"))
                         :hookSpecificOutput))
      (should (eq 'claimed (funcall phase)))
      ;; The reply write fails: release the claim, once.
      (niwa-claude-code--release-lost-hook
       request (list :kind 'hook :id 1 :carried (niwa-claude-code--hook-carried request)))
      (should (eq 'deliver (funcall phase)))
      (should-not (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-lost") :outcome))
      ;; The next turn redelivers the same event exactly once.
      (setf (niwa-engine-info request)
            (plist-put (plist-put (niwa-engine-info request) :niwa-claude-context-pending nil)
                       :niwa-claude-hook-batch nil))
      (should (niwa-claude-code-context-prepare request))
      (should (equal (list record)
                     (plist-get (plist-get (niwa-engine-info request) :niwa-claude-context-pending)
                                :messages)))
      (should (eq 'claimed (funcall phase)))
      (niwa-agent-control-acknowledge-mail session (list record))
      (setf (niwa-engine-info request)
            (plist-put (niwa-engine-info request) :niwa-claude-context-pending nil))
      (niwa-claude-code-context-prepare request)
      (should-not (plist-get (plist-get (niwa-engine-info request) :niwa-claude-context-pending)
                             :messages))
      (should (eq 'claimed (funcall phase))))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/lost-hook-error-after-receipt-keeps-claim (:quiet t)
  ;; A cancel or error reply carries no batch, and a batch Claude acknowledged
  ;; is no longer pending: neither failed write may release a received event.
  (niwa-inbox-test--with-workspace
    (pcase-let* ((`(,session ,request ,record)
                  (niwa-inbox-test--hook-request workspace connection '(100) "ev-seen"))
                 (phase (lambda ()
                          (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-seen") :phase))))
      (niwa-claude-code--control request '(:hook_event_name "PostToolBatch"))
      (let ((batch (niwa-claude-code--hook-carried request)))
        (should batch)
        ;; Claude's receipt acknowledges the mail and retires the pending batch.
        (niwa-agent-control-acknowledge-mail session (list record))
        (setf (niwa-engine-info request)
              (plist-put (niwa-engine-info request) :niwa-claude-context-pending nil))
        (niwa-claude-code--release-lost-hook request (list :kind 'hook :id 2 :carried batch))
        (niwa-claude-code--release-lost-hook request (list :kind 'hook :id 3))
        (should (eq 'claimed (funcall phase)))))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/lost-hook-real-receipt-keeps-claim (:quiet t)
  ;; Same as above, but Claude's hook_response receipt goes through the real
  ;; observer instead of being simulated.
  (niwa-inbox-test--with-workspace
    (pcase-let* ((`(,_session ,request ,_record)
                  (niwa-inbox-test--hook-request workspace connection '(100) "ev-real"))
                 (output (plist-get (niwa-claude-code--control request '(:hook_event_name "PostToolBatch"))
                                    :hookSpecificOutput))
                 (batch (niwa-claude-code--hook-carried request)))
      (should (and output batch))
      (niwa-claude-code-context-observe
       request `((method . "_claude/sdkMessage")
                 (params (message (type . "system") (subtype . "hook_response")
                                  (hook_event . "PostToolBatch") (outcome . "success") (exit_code . 0)
                                  (stdout . ,(json-serialize (list :hookSpecificOutput output)))))))
      (niwa-claude-code--release-lost-hook request (list :kind 'hook :id 2 :carried batch))
      (should (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-real")
                                      :phase))))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/mid-turn-hook-holds-released-mail (:quiet t)
  (niwa-inbox-test--with-workspace
    (pcase-let ((`(,session ,request ,first ,queued)
                 (niwa-inbox-test--hook-request workspace connection '(300 3900) "first" "later")))
      (should (eq request (buffer-local-value 'niwa--current-request
                                                  (niwa-session-root-buffer session))))
      (niwa-inbox-test--partial-hook request first)
      (niwa-agent-control-acknowledge-mail session (list first))
      (setf (niwa-engine-info request)
            (plist-put (niwa-engine-info request) :niwa-claude-context-pending nil))
      (niwa-workspace-inbox-release workspace connection "th-hook")
      (let (ack)
        (niwa-agent-control-enqueue-session-mail
         session '(:type REPORT :id "owner-report" :sender "/other-root"
                         :recipient "/root" :payload "Report for the owner.")
         (lambda (ok error) (setq ack (list ok error))))
        (niwa-test--await 5 "Report publication was not acknowledged"
          ack)
        (should (equal ack '(t nil))))
      (niwa-test--await 5 "Committed owner report was not marked to wake"
        (plist-get (niwa-agent-control-session-mail-record session "owner-report") :wake))
      (should (niwa-claude-code-context-prepare request))
      (let ((batch (plist-get (niwa-engine-info request) :niwa-claude-context-pending)))
        (should (eq 'hook (plist-get batch :route)))
        (should (equal '("owner-report")
                       (mapcar (lambda (record) (plist-get record :id)) (plist-get batch :messages)))))
      (should-not (memq queued (niwa-agent-control-context-mailbox session)))
      (should (eq request (buffer-local-value 'niwa--current-request (niwa-session-root-buffer session))))
      (should (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "first") :phase)))
      (should-not (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "later") :phase))))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/interrupted-claim-is-not-redispatched (:quiet t)
  (niwa-inbox-test--with-workspace
    (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
      (let ((event '(:thread-id "thread" :event-id "event" :facts (:author "alice" :body "UNRECEIVED-CLAIM")))
            acks)
        (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (when ok (push ok acks))))
        (niwa-inbox-test--await-mail workspace connection "event")
        (let* ((id (niwa-workspace-inbox-route workspace connection "thread"))
               (session (niwa-workspace-inbox--resolve-session workspace id)))
          ;; ACP has formed its prompt but has not received the SDK echo: that
          ;; is ambiguous, so unlike a failed hook write it is never released.
          (should (string-search "UNRECEIVED-CLAIM" (niwa-inbox-test--uptake session 'acp t)))
          (should (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "event") :phase)))
          (should (niwa-inbox-test--mail session connection "event" 1))
          (niwa-workspace-inbox-reconcile workspace connection "thread")
          (should (equal '(t) acks))
          (kill-buffer (niwa-session-root-buffer session))
          (setq session (niwa-workspace-inbox--resolve-session workspace id))
          (should (eq 'interrupted (plist-get (niwa-workspace-inbox-find-receipt workspace connection "event") :outcome)))
          (should-not (niwa-agent-control-wake-pending-p session))
          (should-not (string-search "UNRECEIVED-CLAIM" (niwa-inbox-test--uptake session 'gptel t)))
          (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (when ok (push ok acks))))
          (should (equal '(t t) acks))
          (should-not (niwa-inbox-test--mail session connection "event" 1)))))))

(defun niwa-inbox-test--routing-reply (engine &optional recover)
  "Check ENGINE's template approval, optionally recovering after RECOVER."
  (niwa-inbox-test--with-workspace
    (let* ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
           (adapter (niwa-recording-test--start workspace connection))
           (settings (copy-tree (niwa-workspace-inbox-connection-settings workspace connection)))
           (thread "issue:2")
           (event "public-router-lead"))
      (setf (plist-get settings :source) '("recording")
            (plist-get (plist-get settings :inbox) :on_new_thread) 'ask-router
            (plist-get (plist-get settings :outbox) :routing_reply) "This thread is {status}.")
      (niwa-workspace-inbox-commit-settings workspace connection settings)
      (niwa-recording-test--offer adapter `(:event-id ,event :thread-id ,thread
                                          :facts (:author "alice" :body "UNTRUSTED REQUEST")) t)
      (niwa-inbox-test--take-router chat engine 1)
      (let* ((destination (cons connection thread))
             (pending (format "niwa [%s]: Outbox routing draft is pending: Fixture: "
                              (niwa-workspace-root workspace)))
             (unwritable (concat pending "Outbox store temporarily unwritable\n"))
             diagnostic)
        (cl-labels ((route ()
                      (if (eq recover 'start)
                          (niwa-coordination-delegate chat "Review the issue." nil nil destination)
                        (niwa-workspace-router-bind
                         chat destination (cdr (niwa-coordination-launch-task workspace "Template target" nil))))))
          (if (not recover) (should (route))
            (cl-letf (((symbol-function 'niwa-workspace-outbox-stage)
                       (lambda (&rest _) (error "Fixture: Outbox store temporarily unwritable"))))
              (niwa-test--with-captured-diagnostics diagnostic
                (should (route))))
            (should (equal diagnostic (concat unwritable unwritable)))
            (should-not (niwa-workspace-outbox-sends workspace))
            (should (niwa-workspace-inbox-route workspace connection thread))
            (let ((stage (symbol-function 'niwa-workspace-outbox-stage)))
              (cl-letf (((symbol-function 'niwa-workspace-outbox-stage)
                         (lambda (&rest args)
                           (apply stage args)
                           (error "Fixture: lost acknowledgement of saved draft"))))
                (niwa-test--with-captured-diagnostics diagnostic
                  (niwa-workspace-inbox-replay workspace connection))))
            (should (equal diagnostic (concat pending "lost acknowledgement of saved draft\n")))
            (should (= 1 (length (niwa-workspace-outbox-sends workspace))))
            (niwa-workspace-inbox-replay workspace connection)
            (should (= 1 (length (niwa-workspace-outbox-sends workspace))))))
        (pcase-let* ((task (niwa-workspace-inbox-route workspace connection thread))
                     (`(,draft) (niwa-workspace-outbox-sends workspace))
                     (id (plist-get draft :id))
                     (free (niwa-workspace-outbox-stage workspace connection event "FREE TEXT" task thread)))
          (should (eq 'draft-only (plist-get draft :status)))
          (should (equal "This thread is assigned for review." (plist-get draft :text)))
          (should-error (niwa-workspace-outbox-approve workspace (plist-get free :id) (niwa-workspace-outbox-review-hash free)))
          (niwa-workspace-outbox-replay workspace adapter connection)
          (should-not (niwa-recording-test--posts adapter))
          (let ((changed (copy-tree settings)))
            (setf (plist-get (plist-get changed :outbox) :routing_reply) "A different template.")
            (niwa-workspace-inbox-commit-settings workspace connection changed)
            (should-error (niwa-workspace-outbox-approve workspace id (niwa-workspace-outbox-review-hash draft))))
          (niwa-workspace-inbox-commit-settings workspace connection settings)
          (niwa-workspace-outbox-approve workspace id (niwa-workspace-outbox-review-hash draft))
          (niwa-workspace-outbox-deliver workspace id adapter)
          (niwa-test--await 5 "Approved template did not post"
            (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace id) :status)))
          (pcase-let ((`(,post) (niwa-recording-test--posts adapter)))
            (should (equal (plist-get draft :text) (plist-get post :text)))))))))

(niwa-deftest niwa-workspace-outbox/router-template ()
  ,test
  (test)
  :doc "gptel routing templates require exact Outbox approval even under Allow"
  (niwa-inbox-test--routing-reply 'gptel)
  :doc "ACP routing templates require exact Outbox approval even under Allow"
  (niwa-inbox-test--routing-reply 'acp))

(niwa-deftest niwa-workspace-outbox/router-template-recovery ()
  ,test
  (test)
  :doc "gptel recovers exactly one draft after binding an existing task"
  (niwa-inbox-test--routing-reply 'gptel 'bind)
  :doc "ACP recovers exactly one draft after binding an existing task"
  (niwa-inbox-test--routing-reply 'acp 'bind)
  :doc "gptel recovers exactly one draft after starting a task"
  (niwa-inbox-test--routing-reply 'gptel 'start)
  :doc "ACP recovers exactly one draft after starting a task"
  (niwa-inbox-test--routing-reply 'acp 'start))

(niwa-deftest niwa-workspace-inbox-bind-publication/same-task (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-commit-settings
     workspace connection '(:source ("recording")
                            :inbox (:start_rules ((:name "alice" :when (:author "alice"))))))
    (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
      (niwa-workspace-inbox-submit
       workspace connection '(:thread-id "issue:7" :event-id "start" :facts (:author "alice" :body "FIX")) #'ignore)
      (niwa-inbox-test--await-mail workspace connection "start")
      (let ((task (niwa-workspace-inbox-route workspace connection "issue:7")))
        ;; An unrelated origin yields no task and changes nothing.
        (should-error (niwa-workspace-inbox-bind-publication workspace connection "issue:8" connection "pr:12")
                      :type 'user-error)
        (should-not (niwa-workspace-inbox-route workspace connection "pr:12"))
        (let ((epoch (niwa-workspace-inbox-bind-publication workspace connection "issue:7" connection "pr:12")))
          (should (equal task (niwa-workspace-inbox-route workspace connection "pr:12")))
          ;; A crash retry is a no-op, and replies stay draft-only.
          (should (equal epoch (niwa-workspace-inbox-bind-publication
                                workspace connection "issue:7" connection "pr:12")))
          (should (eq 'draft-only (niwa-workspace-inbox-effective-permission workspace connection "pr:12")))
          (should (equal (list (cons connection "issue:7") (cons connection "pr:12"))
                         (sort (niwa-workspace-inbox-session-threads workspace task)
                               (lambda (a b) (string< (cdr a) (cdr b)))))))
        ;; A review needs no mention and reaches the issue's task.
        (niwa-workspace-inbox-submit
         workspace connection '(:thread-id "pr:12" :event-id "review" :facts (:author "alice" :body "REVIEW")) #'ignore)
        (niwa-inbox-test--await-mail workspace connection "review")
        (should (equal task (plist-get (niwa-workspace-inbox-find-receipt workspace connection "review") :recipient)))
        ;; Another task's thread is never taken over.
        (niwa-workspace-inbox-submit
         workspace connection '(:thread-id "issue:9" :event-id "other" :facts (:author "alice" :body "OTHER")) #'ignore)
        (niwa-inbox-test--await-mail workspace connection "other")
        (should-error (niwa-workspace-inbox-bind-publication workspace connection "issue:9" connection "pr:12")
                      :type 'user-error)
        (should (equal task (niwa-workspace-inbox-route workspace connection "pr:12")))))))

(niwa-deftest niwa-workspace-inbox/unrelated-tasks-get-own-worktrees (:quiet t)
  (niwa-inbox-test--with-workspace
    (let ((root (niwa-workspace-root workspace)))
      (dolist (args '(("init") ("-c" "user.name=t" "-c" "user.email=t@example.invalid"
                        "commit" "--allow-empty" "-m" "init")))
        (should (zerop (apply #'call-process "git" nil nil nil "-C" root args))))
      (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
        (dolist (thread '("one" "two"))
          (niwa-workspace-inbox-submit
           workspace connection `(:thread-id ,thread :event-id ,thread :facts (:author "alice" :body "GO")) #'ignore)
          (niwa-inbox-test--await-mail workspace connection thread))
        (let ((dirs (mapcar (lambda (thread)
                              (niwa-session-working-directory
                               (niwa-workspace-inbox--resolve-session
                                workspace (niwa-workspace-inbox-route workspace connection thread))))
                            '("one" "two"))))
          (should-not (equal (car dirs) (cadr dirs)))
          (dolist (dir dirs)
            (should (string-prefix-p (file-name-concat (file-name-as-directory root) ".worktrees/") dir))))))))

;; A connection with a verified checkout selects the task's repository: Inbox, Router replay and
;; owner-bound launches share the primitive that resolves it, whether or not the task is external.
(defmacro niwa-inbox-test--with-checkout (&rest body)
  "Run BODY with `connection' selecting a real checkout `checkout' in a plain workspace root."
  (declare (indent 0) (debug t))
  `(niwa-inbox-test--with-workspace
     (let ((checkout (file-name-as-directory (file-name-concat (niwa-workspace-root workspace) "github-400"))))
       (make-directory checkout t)
       (dolist (args '(("init") ("-c" "user.name=t" "-c" "user.email=t@example.invalid"
                         "commit" "--allow-empty" "-m" "init")))
         (should (zerop (apply #'call-process "git" nil nil nil "-C" checkout args))))
       (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore)
                 ((symbol-function 'niwa-github-onboarding-target)
                  (lambda (_workspace name &optional task directory)
                    (when (equal name connection)
                      (when (and directory (not (niwa-worktree-task-registered-p checkout directory task)))
                        (user-error "Task %s is not working in its worktree" task))
                      (list :root checkout :checkout "github-400" :bind-id "b400" :repository "acme/widget")))))
         ,@body))))

(niwa-deftest niwa-workspace-inbox/connection-tasks-work-in-the-selected-checkout (:quiet t)
  (niwa-inbox-test--with-checkout
    (let ((worktrees (file-name-concat checkout ".worktrees/")))
      ;; An Inbox start: the workspace root is a plain folder, the task is in the selected checkout.
      (niwa-workspace-inbox-submit
       workspace connection '(:thread-id "one" :event-id "one" :facts (:author "alice" :body "GO")) #'ignore)
      (niwa-inbox-test--await-mail workspace connection "one")
      (let* ((id (niwa-workspace-inbox-route workspace connection "one"))
             (session (niwa-workspace-inbox--resolve-session workspace id))
             (thread (list :connection connection)))
        (should (string-prefix-p worktrees (niwa-session-working-directory session)))
        (should (niwa-workspace-inbox--target-ok-p workspace thread session))
        ;; Mail for a task that has left its worktree is held, not worked on at the workspace root.
        (let ((own (niwa-session-working-directory session)))
          (setf (niwa-session-working-directory session) (niwa-workspace-root workspace))
          (should-not (niwa-workspace-inbox--target-ok-p workspace thread session))
          (setf (niwa-session-working-directory session) own))
        ;; No connection checkout means no constraint.
        (should (niwa-workspace-inbox--target-ok-p workspace '(:connection "other") session)))
      ;; The owner-bound and Router-replay primitive picks the same root without an external origin.
      (let* ((bound (cdr (niwa-coordination-launch-task workspace "Bound" nil nil nil connection)))
             (replay (cdr (niwa-coordination-launch-resolved-task
                           workspace "Replay" (niwa-launch-resolve nil) nil nil connection)))
             (plain (cdr (niwa-coordination-launch-task workspace "Workspace-wide" nil))))
        (dolist (id (list bound replay))
          (should (equal (file-name-as-directory (niwa-session-working-directory
                                                  (niwa-workspace-inbox--resolve-session workspace id)))
                         (file-name-as-directory (file-name-concat worktrees id)))))
        ;; An untargeted task stays workspace-wide.
        (should (equal (file-name-as-directory (niwa-session-working-directory
                                                (niwa-workspace-inbox--resolve-session workspace plain)))
                       (file-name-as-directory (niwa-workspace-root workspace))))))))

(niwa-deftest niwa-workspace-inbox/connection-task-never-falls-back-to-the-workspace-root (:quiet t)
  (niwa-inbox-test--with-checkout
    ;; A checkout that is no longer a Git top level cannot host the task: the launch signals.
    (delete-directory (file-name-concat checkout ".git") t)
    (let ((before (niwa-coordination-launch-task workspace "Unrelated" nil)))
      (should before))
    (should-error (niwa-coordination-launch-task workspace "Bound" nil nil nil connection) :type 'user-error)))

(provide 'test-niwa-workspace-inbox)
;;; test-niwa-workspace-inbox.el ends here
