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
(require 'niwa-plan-mode)
(require 'niwa-tool-ui)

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
        (unless acp
          (with-current-buffer sender
            (niwa-plan-mode-enter)
            (should (niwa-plan-read-only-p))))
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
          (should (= 1 (length (niwa-session-mail-test--roster outsider '(:scope "workspace")))))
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
          (let ((rows (niwa-session-mail-test--roster sender '(:scope "workspace"))))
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
          (unless acp
            (with-current-buffer sender
              (should (niwa-plan-read-only-p))))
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
  :doc "ACP receives a busy root's mail and replies to the sender's root"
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
                      (niwa-session-mail-test--roster sender '(:scope "workspace"))))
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
           (other (niwa-session-mail-test--root b "Other"))
           (target (concat "session:" (niwa-session-mail-test--id other))))
      (should-error (niwa-session-mail-test--send sender target "Foreign") :type 'user-error)
      (niwa-session-mail-test--close other)
      (should (= (length (niwa-session-mail-test--roster sender '(:scope "workspace"))) 1))
      (should-error (niwa-session-mail-test--send sender target "Foreign") :type 'user-error))))

(provide 'test-niwa-tool-ui-session-mail)
;;; test-niwa-tool-ui-session-mail.el ends here
