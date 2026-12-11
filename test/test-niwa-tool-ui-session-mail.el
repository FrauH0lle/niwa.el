;;; test-niwa-tool-ui-session-mail.el --- Workspace root mail -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the same addressed mailbox through gptel's realized requests and
;; a real ACP client connected to the scripted local adapter.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-claude-code)
(require 'niwa-chat)
(require 'niwa-execution-target)
(require 'niwa-plan-mode)
(require 'niwa-schedules-list)
(require 'niwa-session-artifacts)
(require 'niwa-session-durability)
(require 'niwa-tool-ui)
(require 'niwa-watchdog)
(require 'niwa-workspace-identity)
(require 'niwa-workspace-schedule-runs)

(defun niwa-session-mail-test--root (workspace name &optional provider)
  "Open a root for WORKSPACE called NAME and optionally select PROVIDER."
  (let ((buffer (niwa--chat-buffer name t workspace)))
    (niwa--ensure-chat-preset buffer)
    (with-current-buffer buffer
      (when provider
        (niwa-model-set-session-provider niwa--session
                                         (niwa-model-resolve-provider provider) buffer))
      (should (niwa-session-artifacts-save niwa--session buffer nil t)))
    buffer))

(defun niwa-session-mail-test--id (buffer)
  "Return the stable id of BUFFER's root."
  (niwa-session-session-id (buffer-local-value 'niwa--session buffer)))

(defun niwa-session-mail-test--roster (buffer &optional args)
  "Call ListAgents in BUFFER with ARGS and decode its result."
  (with-current-buffer buffer
    (json-parse-string (plist-get (niwa-tool-ui--list-agents args) :result)
                       :object-type 'plist :array-type 'list)))

(defun niwa-session-mail-test--rows (buffer)
  "Return the workspace roster identity and activity fields visible to BUFFER."
  (mapcar (lambda (row) (cl-subseq row 0 6))
          (plist-get (niwa-session-mail-test--roster buffer '(:scope "workspace")) :sessions)))

(defun niwa-session-mail-test--send (buffer address text)
  "Send TEXT from BUFFER to ADDRESS through the registered handler."
  (with-current-buffer buffer
    (plist-get (funcall (niwa-tool-handler (niwa-tool-get "SendMessage"))
                        (list :target address :message text))
               :result)))

(defun niwa-session-mail-test--prompt (buffer text)
  "Submit TEXT in BUFFER's composer."
  (with-current-buffer (buffer-local-value 'niwa--view-buffer buffer)
    (niwa-view-composer-insert text)
    (niwa-view-send)))

(defun niwa-session-mail-test--close (buffer)
  "Close BUFFER and its view without selecting another window."
  (let (kill-buffer-query-functions)
    (kill-buffer (buffer-local-value 'niwa--view-buffer buffer))
    (kill-buffer buffer)))

(defun niwa-session-mail-test--acp-prompts (trace)
  "Read the prompt text the ACP fixture actually received in TRACE."
  (when (file-exists-p trace)
    (with-temp-buffer
      (insert-file-contents trace)
      (cl-loop for line in (split-string (buffer-string) "\n" t)
               for event = (json-parse-string line :object-type 'plist :array-type 'list)
               when (equal (plist-get event :method) "session/prompt")
               collect (mapconcat (lambda (part) (or (plist-get part :text) ""))
                                  (plist-get (plist-get event :params) :prompt) "\n")))))

(defun niwa-session-mail-test--delivery (payloads text)
  "Return the sole MAIL sender address for TEXT in realized PAYLOADS."
  (let ((pattern (concat "<agent-message type=\"MAIL\" sender=\"\\(session:[^\"]+\\)\""
                         " recipient=\"/root\">\n" (regexp-quote text)))
        senders)
    (dolist (payload payloads)
      (let ((start 0))
        (while (string-match pattern payload start)
          (push (match-string 1 payload) senders)
          (setq start (match-end 0)))))
    (ert-info ((format "Expected one MAIL envelope for %S; found senders %S" text senders))
      (should (= (length senders) 1)))
    (car senders)))

(defun niwa-session-mail-test--gptel-payloads (payloads)
  "Unescape Lisp-printed strings in gptel PAYLOADS."
  (mapcar (lambda (p) (replace-regexp-in-string (regexp-quote "\\\"") "\"" p t t))
          payloads))

(defun niwa-session-mail-test--consumed (buffer text)
  "Check that BUFFER has an empty mailbox and stored one delivery of TEXT."
  (with-current-buffer buffer
    (should-not (niwa-session-messages niwa--session))
    (should (= 1 (niwa-engine-test--count-evidence (regexp-quote text))))))

(defun niwa-session-mail-test--exchange (acp)
  "Send and reply with a busy recipient, using ACP when ACP is non-nil."
  (niwa-coordination-test--with-workspace
    (let* ((trace (file-name-concat root "acp-trace.jsonl"))
           (gate (file-name-concat root "complete-first-prompt"))
           (process-environment (append (list (concat "NIWA_ACP_TEST_TRACE=" trace)
                                             (concat "NIWA_ACP_TEST_FIRST_PROMPT_GATE=" gate))
                                        process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (niwa-preset-extra-tool-specs '((niwa-implement (:tool "SendMessage"))))
           (niwa-sessions-directory (file-name-concat root "shared-sessions"))
           (message "MAIL-IN-f1a9 check the result.")
           (reply "MAIL-OUT-421d verified.")
           (busy-prompt "Do unrelated work first.")
           (sender (niwa-session-mail-test--root workspace "Sender"))
           (sender-id (niwa-session-mail-test--id sender))
           (sender-address (concat "session:" sender-id)))
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (_system _mcp model &rest _)
                    (when (and (equal model "sonnet") (file-exists-p gate))
                      (list :meta
                            `((responseText . "Mail received.")
                              (toolBatches .
                               [[((name . "SendMessage") (id . "mail-reply")
                                  (args . ((target . ,sender-address) (message . ,reply))))]]))))))))
        (when acp
          (niwa-claude-code-register)
          (setq niwa-launch-menu '((niwa-implement "co-test:co-main"
                                                   "Claude Code:sonnet" "Claude Code:opus")))
          (with-current-buffer sender
            (niwa-model-set-session-provider niwa--session
                                             (niwa-model-resolve-provider "Claude Code:opus") sender)
            (should (niwa-session-artifacts-save niwa--session sender nil t))))
        (with-current-buffer sender
          (niwa-plan-mode-enter)
          (should (niwa-plan-read-only-p)))
        (let* ((recipient (niwa-session-mail-test--root workspace "Recipient"
                                                      (and acp "Claude Code:sonnet")))
               (id (niwa-session-mail-test--id recipient))
               (address (concat "session:" id))
               (session (buffer-local-value 'niwa--session recipient))
               (foreign (test-niwa-session-persistence--make-workspace
                         (file-name-concat root "unrelated")))
               (outsider (niwa-session-mail-test--root foreign "Outsider"))
               (outsider-id (niwa-session-mail-test--id outsider))
               msg-id)
          (should (equal (niwa-session-artifacts-sessions-dir workspace)
                         (niwa-session-artifacts-sessions-dir foreign)))
          (should (equal '((:path "/root" :role "default" :activity "idle"))
                         (niwa-session-mail-test--roster sender)))
          (should-not (member address (mapcar (lambda (row) (plist-get row :address))
                                              (niwa-session-mail-test--rows outsider))))
          ;; The foreign id is valid and stored in the shared catalog.  Check
          ;; both directions and both live and cold target resolution.
          (should-error (niwa-session-mail-test--send outsider address "Foreign") :type 'user-error)
          (niwa-session-mail-test--close outsider)
          (should-error (niwa-session-mail-test--send sender (concat "session:" outsider-id) "Foreign")
                        :type 'user-error)
          (should-not (niwa-session-control-transfer-root-buffer-for-id outsider-id))
          (niwa-session-mail-test--prompt recipient busy-prompt)
          (niwa-test--await 10 "Recipient never entered the engine"
            (if acp (file-exists-p (concat gate ".ready"))
              (cl-some (lambda (payload) (string-search busy-prompt payload)) payloads)))
          (let ((rows (niwa-session-mail-test--rows sender)))
            (should (= 2 (length rows)))
            (should (member (list :address address :title "Recipient" :state "busy") rows))
            (should (member (list :address sender-address :title "Sender" :state "idle") rows)))
          (let ((turn (buffer-local-value 'niwa--current-request recipient)))
            (should turn)
            (should (equal (format "Queued for %s." address)
                           (niwa-session-mail-test--send sender address message)))
            (should (eq turn (buffer-local-value 'niwa--current-request recipient))))
          (let ((records (niwa-session-messages session)))
            (should (= (length records) 1))
            (setq msg-id (plist-get (car records) :id))
            (should (member msg-id (niwa-session-persistence-published-unread-mail-ids workspace id))))
          (should (equal 1 (length (if acp (niwa-session-mail-test--acp-prompts trace) payloads))))
          (unless acp
            (setq niwa-coordination-test--answers '("Mail read." "Reply received.")))
          (if acp
              (write-region "" nil gate nil 'silent)
            (let ((fsm (niwa-request-fsm (buffer-local-value 'niwa--current-request recipient))))
              (dotimes (_ 5)
                (unless (memq (gptel-fsm-state fsm) '(DONE ABRT ERRS))
                  (gptel--fsm-transition fsm)))))
          (niwa-test--await 10 "Recipient did not consume the mail"
            (and (null (niwa-agent-control-session-mail-record session msg-id))
                 (null (buffer-local-value 'niwa--current-request recipient))))
          (let* ((actual (if acp (niwa-session-mail-test--acp-prompts trace)
                           (niwa-session-mail-test--gptel-payloads payloads)))
                 (return-address (niwa-session-mail-test--delivery actual message)))
            (should (equal return-address sender-address))
            (unless acp
              (niwa-session-mail-test--send recipient return-address reply)))
          (niwa-test--await 10 "Sender did not consume the reply"
            (and (cl-some (lambda (p) (string-search reply p))
                          (if acp (niwa-session-mail-test--acp-prompts trace) payloads))
                 (not (buffer-local-value 'niwa--current-request sender))))
          (should (equal address
                         (niwa-session-mail-test--delivery
                          (if acp (niwa-session-mail-test--acp-prompts trace)
                            (niwa-session-mail-test--gptel-payloads payloads)) reply)))
          (with-current-buffer sender
            (should (niwa-plan-read-only-p)))
          (dolist (spec (list (list recipient id message)
                              (list sender sender-id reply)))
            (pcase-let ((`(,buffer ,root-id ,text) spec))
              (niwa-session-mail-test--consumed buffer text)
              (niwa-session-mail-test--close buffer)
              (should-not (niwa-session-persistence-published-unread-mail-ids workspace root-id))
              (niwa-session-mail-test--consumed
               (niwa-session-persistence-resume-id workspace root-id) text))))))))

(niwa-deftest niwa-tool-ui--send-session-mail (:quiet t)
  (niwa-session-mail-test--exchange ,acp)
  (acp)
  :doc "a gptel Plan root sends and receives mail once, including across replay"
  nil
  :doc "an ACP Plan root sends and receives mail once, including across replay"
  t)

(niwa-deftest niwa-tool-ui--workspace-roster
  (:doc "a closed workspace root is discoverable and wakes without selecting a window"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((closed (niwa-session-mail-test--root workspace "Closed"))
           (id (niwa-session-mail-test--id closed))
           (address (concat "session:" id))
           (sender (niwa-session-mail-test--root workspace "Sender"))
           (window (selected-window))
           (shown (window-buffer window))
           (text "COLD-MAIL-24b1"))
      (niwa-session-mail-test--close closed)
      (should (member (list :address address :title "Closed" :state "closed")
                      (niwa-session-mail-test--rows sender)))
      (should-not (niwa-session-control-transfer-root-buffer-for-id id))
      (setq niwa-coordination-test--answers '("Read after reopening."))
      (niwa-session-mail-test--send sender address text)
      (should (eq (selected-window) window))
      (should (eq (window-buffer window) shown))
      (let ((reopened (niwa-session-control-transfer-root-buffer-for-id id)))
        (should (buffer-live-p reopened))
        (niwa-test--await 10 "Reopened root did not consume the mail"
          (and payloads (not (buffer-local-value 'niwa--current-request reopened))))
        (niwa-session-mail-test--delivery (niwa-session-mail-test--gptel-payloads payloads) text)
        (niwa-session-mail-test--consumed reopened text)))))

(niwa-deftest niwa-session-persistence-workspace-matches-p
  (:doc "file workspaces sharing a directory and an identity file stay separate"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((dir (niwa-workspace-root workspace))
           (a (niwa-workspace-get-or-create 'file (file-name-concat dir "a") dir "a"))
           (b (niwa-workspace-get-or-create 'file (file-name-concat dir "b") dir "b"))
           (sender (niwa-session-mail-test--root a "Sender"))
           (sender-address (concat "session:" (niwa-session-mail-test--id sender)))
           (peer (niwa-session-mail-test--root a "Peer"))
           (peer-id (niwa-session-mail-test--id peer))
           (peer-address (concat "session:" peer-id))
           (other (niwa-session-mail-test--root b "Other"))
           (target (concat "session:" (niwa-session-mail-test--id other))))
      (should (member (list :address sender-address :title "Sender" :state "idle")
                      (niwa-session-mail-test--rows sender)))
      (niwa-session-mail-test--close peer)
      (should (equal (format "Queued for %s." peer-address)
                     (niwa-session-mail-test--send sender peer-address "Same file workspace")))
      (should (= 1 (length (niwa-session-persistence-published-unread-mail-ids a peer-id))))
      (should-error (niwa-session-mail-test--send sender target "Foreign") :type 'user-error)
      (niwa-session-mail-test--close other)
      (should-not (cl-find target (niwa-session-mail-test--rows sender)
                           :key (lambda (row) (plist-get row :address)) :test #'equal))
      (should-error (niwa-session-mail-test--send sender target "Foreign") :type 'user-error))))

(niwa-deftest niwa-tool-ui--workspace-roster/remote-domain
  (:doc "matching saved identity and native root do not cross execution targets"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((native-root (file-name-as-directory (niwa-workspace-root workspace)))
           (remote-root (concat "/ssh:jump-a|ssh:target:" native-root))
           (remote (niwa-workspace--create :root remote-root :type 'project))
           (niwa-sessions-directory (file-name-concat root "shared-sessions"))
           (sender (niwa-session-mail-test--root workspace "Sender"))
           (recipient (niwa-session-mail-test--root workspace "Recipient"))
           (id (niwa-session-mail-test--id recipient))
           (address (concat "session:" id))
           (identity (niwa-workspace-identity-read native-root)))
      (niwa-session-mail-test--close recipient)
      (should (member (list :address address :title "Recipient" :state "closed")
                      (niwa-session-mail-test--rows sender)))
      (should (niwa-session-persistence-mail-target-p remote (concat remote-root id)))
      (should-not (niwa-session-persistence-mail-target-p
                   remote (concat "/ssh:jump-b|ssh:target:" native-root id)))
      (should-not (niwa-session-persistence-mail-target-p
                   remote (concat "/ssh:jump-a|ssh:other:" native-root id)))
      (cl-letf (((symbol-function 'niwa-workspace-identity-read) (lambda (_) identity)))
        (should (niwa-session-persistence-workspace-matches-p
                 remote (list :type 'project :target-native-root native-root
                              :workspace-id identity)))
        (with-temp-buffer
          (setq-local niwa--session
                      (niwa-session--create :workspace remote :session-id "remote-sender"
                                            :execution-target (niwa-execution-target-create remote-root)))
          (should-not (cl-find address (niwa-session-mail-test--rows (current-buffer))
                               :key (lambda (row) (plist-get row :address)) :test #'equal))
          (should-error (niwa-session-mail-test--send (current-buffer) address "Foreign target")
                        :type 'user-error)))
      (should-not (niwa-session-control-transfer-root-buffer-for-id id)))))

(defun niwa-session-mail-test--remote-origin (send)
  "Check that a local root cannot list or SEND to a remote root in its store."
  (niwa-coordination-test--with-workspace
    (niwa-test--with-local-shell-tramp '("other-mail-host")
      (let* ((niwa-sessions-directory (file-name-concat root "shared-store"))
             (niwa-session-durability-accept-target-storage t)
             (native (file-name-as-directory (niwa-workspace-root workspace)))
             (remote-root (concat "/niwamock:other-mail-host:" native))
             (remote (niwa-workspace-get-or-create 'project remote-root remote-root "Other host"))
             (sender (niwa-session-mail-test--root workspace "Local sender"))
             (fingerprint (secure-hash 'sha256 "other-mail-host"))
             (other (cl-letf (((symbol-function 'niwa-execution-target--probe-incarnation)
                               (lambda (&rest _) fingerprint)))
                      (niwa-session-mail-test--root remote "Remote origin")))
             (session (buffer-local-value 'niwa--session other))
             (id (niwa-session-session-id session))
             (address (concat "session:" id))
             (dir (niwa-session-save-path session)))
        (niwa-session-mail-test--close other)
        (let ((saved (niwa-session-persistence-load-sidecar
                      (plist-get (niwa-session-publication-read dir) :sidecar)))
              (target (niwa-session-execution-target (buffer-local-value 'niwa--session sender))))
          (should (equal fingerprint (plist-get saved :target-incarnation)))
          (should-not (equal fingerprint (niwa-execution-target-incarnation target)))
          (should (niwa-session-persistence-workspace-matches-p workspace (plist-get saved :workspace))))
        (if send
            (progn
              (should (string-search (format "resume %s to make it reachable again" id)
                                     (error-message-string
                                      (should-error
                                       (niwa-session-mail-test--send sender address "Foreign host")
                                       :type 'user-error))))
              (should-not (niwa-session-control-transfer-root-buffer-for-id id))
              (should-not (niwa-session-persistence-published-unread-mail-ids workspace id)))
          (let ((rows (niwa-session-mail-test--rows sender)))
            (should (member (list :address (concat "session:" (niwa-session-mail-test--id sender))
                                  :title "Local sender" :state "idle") rows))
            (should-not (cl-find address rows :key (lambda (row) (plist-get row :address))
                                 :test #'equal))))))))

(niwa-deftest niwa-tool-ui--session-mail/remote-origin (:quiet t)
  (niwa-session-mail-test--remote-origin ,send)
  (send)
  :doc "a local root cannot list a remote-origin session in its own local store" nil
  :doc "a local root cannot send to a remote-origin session in its own local store" t)

(niwa-deftest niwa-tool-ui--workspace-roster/foreign-store
  (:quiet t)
  ,test
  (test)
  :doc "discovery never resolves a configured store on another host"
  (niwa-coordination-test--with-workspace
    (let* ((sender (niwa-session-mail-test--root workspace "Local sender"))
           (address (concat "session:" (niwa-session-mail-test--id sender)))
           (niwa-sessions-directory "/ssh:other-mail-host:~/sessions"))
      (cl-letf (((symbol-function 'niwa-session-artifacts-sessions-dir)
                 (lambda (&rest _) (ert-fail "Resolved an out-of-domain store"))))
        (should (member (list :address address :title "Local sender" :state "idle")
                        (niwa-session-mail-test--rows sender))))))
  :doc "addressed mail never resolves a configured store on another host"
  (niwa-coordination-test--with-workspace
    (let* ((sender (niwa-session-mail-test--root workspace "Local sender"))
           (niwa-sessions-directory "/ssh:other-mail-host:~/sessions"))
      (cl-letf (((symbol-function 'niwa-session-artifacts-sessions-dir)
                 (lambda (&rest _) (ert-fail "Resolved an out-of-domain store"))))
        (should-error (niwa-session-mail-test--send sender "session:absent" "Foreign store")
                      :type 'user-error)))))

(niwa-deftest niwa-tool-ui--workspace-roster/unreadable
  (:doc "the incomplete roster counts unreadable sessions without naming them"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((sender (niwa-session-mail-test--root workspace "Sender"))
           (closed (niwa-session-mail-test--root workspace "Unreadable title"))
           (id (niwa-session-mail-test--id closed))
           (path (niwa-session-save-path (buffer-local-value 'niwa--session closed)))
           (mode (file-modes path)))
      (niwa-session-mail-test--close closed)
      (unwind-protect
          (progn
            (set-file-modes path 0)
            (let* ((args '(:scope "workspace"))
                   (result (with-current-buffer sender
                             (plist-get (niwa-tool-ui--list-agents args) :result)))
                   (rendering (niwa-tool-ui--render-list-agents "ListAgents" args result nil)))
              (should (string-search "1 session could not be read" result))
              (should-not (string-search id result))
              (should-not (string-search "Unreadable title" result))
              (should (string-search "roster is incomplete" (plist-get rendering :body)))))
        (set-file-modes path mode)))))

(niwa-deftest niwa-tool-ui--send-session-mail/child
  (:doc "only workspace roots can send to a session address" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((sender (niwa-session-mail-test--root workspace "Sender"))
           (recipient (niwa-session-mail-test--root workspace "Recipient"))
           (address (concat "session:" (niwa-session-mail-test--id recipient)))
           (session (buffer-local-value 'niwa--session sender)))
      (with-temp-buffer
        (setq-local niwa--session session
                    niwa--agent-invocation (niwa-agent-invocation--create :path "/root/child"))
        (should-error (niwa-session-mail-test--send (current-buffer) address "Child mail")
                      :type 'user-error))
      (should-not (niwa-session-messages (buffer-local-value 'niwa--session recipient))))))

(niwa-deftest niwa-tool-ui--send-session-mail/expired-foreign-lease
  (:doc "background mail refuses an expired foreign lease without prompting" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((sender (niwa-session-mail-test--root workspace "Sender"))
           (recipient (niwa-session-mail-test--root workspace "Recipient"))
           (id (niwa-session-mail-test--id recipient))
           (path (niwa-session-save-path (buffer-local-value 'niwa--session recipient)))
           (now (float-time))
           (niwa-session-lease-seconds 10))
      (niwa-session-mail-test--close recipient)
      (cl-letf (((symbol-function 'niwa-session-durability-target-time) (lambda (&optional _) now))
                ((symbol-function 'yes-or-no-p) (lambda (&rest _) (ert-fail "Unexpected prompt")))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "Unexpected prompt"))))
        (let ((niwa-session-durability--client-id (make-string 64 ?a)))
          (should (niwa-session-durability-lease-acquire path "*foreign holder*")))
        (setq now (+ now 20))
        (let ((niwa-session-durability--client-id (make-string 64 ?b)))
          (should (eq 'expired (niwa-session-durability-lease-state path)))
          (should (string-search "Session is not writable here"
                                 (error-message-string
                                  (should-error
                                   (niwa-session-mail-test--send sender (concat "session:" id) "Mail")
                                   :type 'user-error))))))
      (should-not (niwa-session-control-transfer-root-buffer-for-id id)))))

(defun niwa-session-mail-test--bound-job (workspace buffer prompt &optional scope)
  "Schedule PROMPT in BUFFER's saved session in WORKSPACE with watchdog SCOPE."
  (niwa-workspace-schedule-create
   workspace (append (niwa-workspace-schedule-propose
                     (list :name "Bound fixture" :when "every 15m" :mode 'bound
                           :session-id (niwa-session-mail-test--id buffer) :prompt prompt
                           :policy '(:model-provider "co-test:co-main" :reasoning-effort nil)))
                    (and scope (list :watchdog-scope scope)))))

(defmacro niwa-session-mail-test--with-bound-jobs (&rest body)
  "Run BODY in a fixture that unregisters its jobs before workspace teardown."
  (declare (indent 0) (debug t))
  `(niwa-coordination-test--with-workspace
     (unwind-protect (progn ,@body)
       (dolist (job (niwa-workspace-schedule-list workspace))
         (niwa-workspace-schedule-delete workspace (plist-get job :id))))))

(niwa-deftest niwa-tool-ui--mail-after-unsuccessful-turn (:quiet t)
  (niwa-session-mail-test--with-bound-jobs
    (let* ((trace (file-name-concat root "trace.jsonl"))
           (process-environment (copy-sequence process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (gptel--request-alist nil)
           (prompt (if ,abort "wait" "fail"))
           (text "RECOVERY-MAIL-c943"))
      (setenv "NIWA_ACP_TEST_TRACE" trace)
      (setenv "NIWA_ACP_TEST_HISTORY" root)
      (with-temp-file (file-name-concat root "fixture-session.json") (insert "[]"))
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (&rest _) '(:meta ((responseText . "Read recovery mail.")))))))
        (when ,acp
          (niwa-claude-code-register)
          (setq niwa-launch-menu '((niwa-implement "co-test:co-main" "Claude Code:sonnet"))))
        (let* ((sender (niwa-session-mail-test--root workspace "Sender"))
               (recipient (niwa-session-mail-test--root workspace "Worker"
                                                         (and ,acp "Claude Code:sonnet")))
               (session (buffer-local-value 'niwa--session recipient))
               (address (concat "session:" (niwa-session-session-id session)))
               settled)
          (with-current-buffer recipient
            (add-hook 'niwa-turn-settled-functions
                      (lambda (outcome) (setq settled (cons outcome niwa-turn-settlement-reason))) nil t)
            (niwa--submit-generated-turn prompt nil nil nil 'background-event))
          (niwa-test--await 10 "First turn did not reach provider"
            (if ,acp (niwa-session-mail-test--acp-prompts trace)
              (and payloads (string-search prompt (car payloads)))))
          (when ,acp
            (should (string-prefix-p (concat prompt "\n")
                                     (string-trim-left (car (niwa-session-mail-test--acp-prompts trace))))))
          (unless ,acp
            (let* ((fsm (niwa-request-fsm (buffer-local-value 'niwa--current-request recipient)))
                   (info (gptel-fsm-info fsm)))
              (if ,abort
                  (push (cons 'fake-transport (cons fsm #'ignore)) gptel--request-alist)
                (setf (gptel-fsm-info fsm) (plist-put info :error '(:message "Fixture outage")))
                (gptel--fsm-transition fsm 'ERRS))))
          (when ,abort
            (let* ((view (buffer-local-value 'niwa--view-buffer recipient))
                   (interrupt (niwa-tool-handler (niwa-tool-get "InterruptAgent")))
                   (args (list :target address :reason "Stop the stalled background turn.")))
              (niwa-session-mail-test--bound-job workspace sender "Watchdog" 'unattended)
              (with-current-buffer sender (should-error (funcall interrupt args) :type 'user-error))
              (should-not (niwa-session-messages session))
              (niwa-session-mail-test--bound-job workspace recipient "Worker task")
              (niwa-view-composer-replace "Protect this draft." view)
              (with-current-buffer sender (should-error (funcall interrupt args) :type 'user-error))
              (should-not (niwa-session-messages session))
              (niwa-view-composer-replace "" view)
              (with-current-buffer sender (should (plist-get (funcall interrupt args) :result)))))
          (niwa-test--await 10 "First turn did not settle"
            (and settled (not (niwa-turn-busy-p recipient))))
          (should (eq (if ,abort 'aborted 'error) (niwa-session-last-outcome session)))
          (unless ,abort
            (should (string-search (if ,acp "Fixture prompt failed" "Fixture outage") (cdr settled))))
          (if ,abort
              (let ((reason (car (niwa-session-messages session))))
                (should (equal "Stop the stalled background turn." (plist-get reason :payload)))
                (should-not (plist-get reason :wake))
                (should (member (plist-get reason :id)
                                (niwa-session-persistence-published-unread-mail-ids
                                 workspace (niwa-session-session-id session)))))
            (should-not (niwa-session-messages session)))
          (let ((row (cl-find address (plist-get (niwa-session-mail-test--roster sender '(:scope "workspace")) :sessions)
                              :test #'equal :key (lambda (entry) (plist-get entry :address)))))
            (should (natnump (plist-get row :age_seconds)))
            (should (equal "background-event" (plist-get row :last_origin)))
            (should (equal (if ,abort "aborted" "error") (plist-get row :last_outcome))))
          (setq settled nil)
          (setq niwa-coordination-test--answers '("Read recovery mail."))
          (should (equal (format "Queued for %s." address)
                         (niwa-session-mail-test--send sender address text)))
          (niwa-test--await 10 "Recovery mail did not start and settle another turn"
            (and settled (not (niwa-turn-busy-p recipient))))
          (unless (eq 'success (car settled))
            (ert-fail (format "%S\n%s" settled niwa-test--captured)))
          (let ((actual (if ,acp (niwa-session-mail-test--acp-prompts trace)
                          (niwa-session-mail-test--gptel-payloads payloads))))
            (should (= 2 (length actual)))
            (should (equal (concat "session:" (niwa-session-mail-test--id sender))
                           (niwa-session-mail-test--delivery actual text))))
          (niwa-session-mail-test--consumed recipient text)))))
  (acp abort)
  nil nil
  nil t
  t nil
  t t)

(niwa-deftest niwa-watchdog/disable-delivery (:quiet t)
  (niwa-session-mail-test--with-bound-jobs
    (let* ((trace (file-name-concat root "trace.jsonl"))
           (gate (file-name-concat root "release-first-prompt"))
           (process-environment (copy-sequence process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (gptel--request-alist nil)
           (text "CANCELLED-WATCHDOG-276d"))
      (setenv "NIWA_ACP_TEST_TRACE" trace)
      (setenv "NIWA_ACP_TEST_FIRST_PROMPT_GATE" gate)
      (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                ((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch (lambda (&rest _) '(:meta ((responseText . "Done.")))))))
        (when ,acp (niwa-claude-code-register))
        (let* ((watchdog (niwa-session-mail-test--root workspace "Watchdog" (and ,acp "Claude Code:sonnet")))
               (session (buffer-local-value 'niwa--session watchdog))
               (job (niwa-session-mail-test--bound-job workspace watchdog text 'unattended))
               (id (plist-get job :id))
               (other (niwa-session-mail-test--root workspace "Worker"))
               (other-job (niwa-session-mail-test--bound-job workspace other "Held work"))
               (view (buffer-local-value 'niwa--view-buffer watchdog)))
          (niwa-workspace-schedule-set-paused workspace (plist-get other-job :id) t)
          (when (eq ,scenario 'draft) (niwa-view-composer-replace "Owner draft" view))
          (when (eq ,scenario 'queued)
            (niwa-session-mail-test--prompt watchdog "Owner turn")
            (niwa-test--await 10 "Owner turn never reached the provider"
              (if ,acp (file-exists-p (concat gate ".ready")) payloads)))
          (niwa-workspace-schedule--fire workspace id (plist-get job :due))
          (if (eq ,scenario 'running)
              (niwa-test--await 10 "Tick never reached the provider"
                (if ,acp (file-exists-p (concat gate ".ready")) payloads))
            (niwa-test--await 10 "Tick never queued as unread mail"
              (cl-find text (niwa-session-messages session) :test #'equal
                       :key (lambda (record) (plist-get record :payload)))))
          (let ((request (buffer-local-value 'niwa--current-request watchdog)))
            (should (eq (not (null request)) (not (eq ,scenario 'draft))))
            (when (and (eq ,scenario 'running) (not ,acp))
              (push (cons 'fake-transport (cons (niwa-request-fsm request) #'ignore)) gptel--request-alist))
            (pcase ,delete
              ('toggle (with-current-buffer watchdog (niwa-watchdog)))
              ('standing-jobs
               (save-window-excursion
                 (niwa-schedules-list-open (niwa-cockpit-workspace-context workspace other))
                 (niwa-cockpit-goto-id id)
                 (should (equal id (tabulated-list-get-id)))
                 (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
                   (call-interactively (key-binding (kbd "d"))))))
              ('schedule
               (with-current-buffer other
                 (let (result)
                   (funcall (niwa-tool-handler (niwa-tool-get "Schedule"))
                            (lambda (value) (setq result value)) (list :action "cancel" :id id))
                   (should (string-search id (plist-get result :result)))))))
            (should-not (niwa-workspace-schedule-get workspace id))
            (when (eq ,scenario 'queued)
              (should (eq request (buffer-local-value 'niwa--current-request watchdog)))))
          (write-region "" nil gate nil 'silent)
          (setq niwa-coordination-test--answers '("Owner response." "Unexpected stale wake."))
          (when (eq ,scenario 'draft) (with-current-buffer view (niwa-view-send)))
          (when (and (eq ,scenario 'queued) (not ,acp))
            (let* ((request (buffer-local-value 'niwa--current-request watchdog))
                   (fsm (niwa-request-fsm request)))
              (dotimes (_ 5)
                (unless (memq (gptel-fsm-state fsm) '(DONE ABRT ERRS))
                  (gptel--fsm-transition fsm)))))
          (if (eq ,scenario 'running)
              (niwa-test--await 10 "Disabling did not abort the tick"
                (and (not (niwa-turn-busy-p watchdog)) (eq 'aborted (niwa-session-last-outcome session))))
            (niwa-test--await 10 "Owner turn did not finish and release the wake"
              (and (not (niwa-turn-busy-p watchdog)) (not (niwa-session-messages session))))
            (let ((prompts (if ,acp (niwa-session-mail-test--acp-prompts trace) payloads)))
              (should (= 1 (length prompts)))
              (should-not (string-search text (car prompts)))))))))
  (acp scenario delete)
  nil 'queued 'toggle
  nil 'running 'toggle
  nil 'draft 'toggle
  t 'queued 'toggle
  t 'running 'toggle
  t 'draft 'toggle
  nil 'running 'standing-jobs
  t 'running 'standing-jobs
  nil 'queued 'standing-jobs
  t 'queued 'standing-jobs
  nil 'running 'schedule
  t 'running 'schedule
  nil 'queued 'schedule
  t 'queued 'schedule)

(provide 'test-niwa-tool-ui-session-mail)
;;; test-niwa-tool-ui-session-mail.el ends here
