;;; test-niwa-claude-code-isolation.el --- Restricted ACP launch tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise the shared Claude launch at the ACP process boundary.
;; Run the streaming case with `python3 test/restricted-acp.broker.py'.

;;; Code:

(require 'ert)
(require 'niwa-acp)
(require 'niwa-claude-code)
(require 'niwa-claude-code-self-test)
(require 'niwa-dispatcher-support)
(require 'niwa-dispatcher)
(require 'niwa-model-grant)
(require 'niwa-presets)
(require 'niwa-sandbox)
(require 'niwa-structs)
(require 'niwa-tool-exec)

(ert-deftest niwa-claude-code-isolation-refuses-missing-heartbeat ()
  (let* ((directory (make-temp-file "niwa-acp-test-" t))
         (niwa-dispatcher-inbox-directory directory)
         (session (niwa-session--create :session-id "test-root" :source-text-p t
                                        :save-path directory
                                        :workspace (niwa-workspace--create :root directory)))
         (niwa-claude-code-directory directory))
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-claude-code--runtime-commands)
                   (lambda (_) (list :cli "/bin/true" :adapter "/bin/true")))
                  ((symbol-function 'niwa-model-grant-launch)
                   (lambda (&rest _) (ert-fail "A refusal must not open a grant"))))
          (let ((err (should-error (niwa-claude-code-launch "Test" [] "sonnet" nil nil nil session)
                                   :type 'user-error)))
            (should (string-match-p "Gateway heartbeat missing, invalid or stale; start or restart the gateway"
                                    (error-message-string err)))))
      (delete-directory directory t))))

(defun niwa-test-claude-isolation-probe (command marker &optional directory)
  "Require COMMAND to run and print MARKER from the child, in DIRECTORY."
  (let ((result (niwa-sandbox--run-probe command directory)))
    (unless (equal (plist-get result :status) 0) (ert-fail result))
    (should (string-search marker (plist-get result :output)))))

(defun niwa-test-claude-support-refusals (directory)
  "Exercise broker and policy refusals after a fixture pass in DIRECTORY."
  (let* ((heartbeat (file-name-concat niwa-dispatcher-inbox-directory "gateway.json"))
         (original (with-temp-buffer (insert-file-contents heartbeat) (buffer-string))))
    (cl-labels ((support ()
                  (niwa-dispatcher-require-acp-support directory 'restricted-acp-fixture "claude-sonnet-4-6"))
                (refused (message)
                  (should (string-search message (error-message-string (should-error (support) :type 'user-error))))))
      ;; Inject a failed kernel probe; the hermetic path above exercises the real one.
      (cl-letf (((symbol-function 'niwa-sandbox-read-restriction-probe)
                 (lambda (&optional _) '(:reason "fixture disabled"))))
        (refused "fixture disabled; enable restricted execution"))
      (unwind-protect
          (progn
            (set-file-times heartbeat (time-subtract (current-time) 600))
            (refused "heartbeat missing, invalid or stale; start or restart the gateway")
            (dolist (case '(("key_configured" :false "key not configured; configure")
                            ("up" :false "route is down; check")
                            ("isolation" "same_user" "run the gateway in a container or as a separate user")
                            ("isolation" "separate_user" "no current self-test pass; run M-x")))
              (pcase-let* ((`(,field ,value ,reason) case)
                           (data (json-parse-string original))
                           (broker (gethash "broker" data))
                           (route (gethash "model" (gethash "routes" broker))))
                (puthash field value (if (equal field "isolation") broker route))
                (niwa--write-file-atomically heartbeat (json-serialize data))
                (refused reason))))
        (niwa--write-file-atomically heartbeat original))
      (let ((err (should-error (niwa-dispatcher-require-acp-support directory 'restricted-acp-uncovered
                                                                   "claude-sonnet-4-6") :type 'user-error)))
        (should (string-search "without a read-policy mapping; choose a covered preset"
                               (error-message-string err)))))))

(defun niwa-test-claude-isolation-with-stream (&optional check)
  "Stream from the boxed adapter, then call CHECK with its launch and session."
  (unless (equal (getenv "NIWA_TEST_ACP_HERMETIC") "1")
    (ert-skip "run through test/restricted-acp.broker.py"))
  (let* ((directory (getenv "NIWA_TEST_ACP_WORKSPACE"))
         (niwa-dispatcher-inbox-directory (getenv "NIWA_TEST_ACP_INBOX"))
         (niwa-claude-code-executable (getenv "NIWA_TEST_ACP_CLI"))
         (niwa-claude-code-adapter-executable (getenv "NIWA_TEST_ACP_ADAPTER"))
         (niwa-claude-code-directory directory)
         (session (niwa-session--create :session-id "emacs-fixture" :source-text-p t
                                        :save-path directory
                                        :workspace (niwa-workspace--create :root directory)))
         (process-environment (cons "NIWA_ACP_CANARY=do-not-inherit" process-environment))
         (prompt [((type . "text") (text . "Reply with the fixture message."))])
         (canary (file-name-concat directory "owner-config"))
         connection outcome)
    (setenv "XDG_STATE_HOME" (file-name-concat directory "host-state"))
    (make-directory canary)
    (setenv "CLAUDE_CONFIG_DIR" canary)
    (should-error (niwa-claude-code-launch "Never sent" [] "claude-sonnet-4-6"
                                         nil nil nil session)
                  :type 'user-error)
    (let ((record (niwa-claude-code-restricted-self-test)))
      (should (equal (plist-get record :result) "pass"))
      (should (version<= "2.1.293" (plist-get record :cli)))
      (should (version<= "0.86.0" (plist-get record :adapter)))
      (should (equal (plist-get record :model) "claude-sonnet-4-6"))
      (should (numberp (plist-get record :time))))
    (niwa-define-preset restricted-acp-fixture :tools ())
    (niwa-tool--register-wrap
     :source (gptel-make-tool :function #'ignore :name "Probe"
                              :category "mcp-test" :description "Unsupported probe")
     :category-override "mcp-test")
    (niwa-define-preset restricted-acp-uncovered :tools ((:tool ("mcp-test" "Probe"))))
    (should (equal "claude-sonnet-4-6"
                   (niwa-dispatcher-require-acp-support directory 'restricted-acp-fixture "claude-sonnet-4-6")))
    (niwa-test-claude-support-refusals directory)
    (dolist (changed '(cli adapter))
      (let ((niwa-claude-code-executable
             (if (eq changed 'cli) "/bin/true" niwa-claude-code-executable))
            (niwa-claude-code-adapter-executable
             (if (eq changed 'adapter) "/bin/true" niwa-claude-code-adapter-executable)))
        (let ((err (should-error (niwa-claude-code-launch "Never sent" [] "claude-sonnet-4-6"
                                                         nil nil nil session)
                                 :type 'user-error)))
          (should (string-search "niwa-claude-code-restricted-self-test" (error-message-string err))))))
    (with-temp-buffer
      (let* ((transcript (current-buffer))
             (launch (niwa-claude-code-launch "Fixed fixture prompt" [] "claude-sonnet-4-6"
                                             nil nil nil session))
             (until (+ (float-time) 20)))
        (unwind-protect
            (progn
              (should-not (plist-get launch :auth-expiry))
              (should-not (plist-get launch :auth-hint))
              (should-not (getenv-internal "NIWA_ACP_CANARY" (plist-get launch :environment)))
              (let ((process-environment (plist-get launch :environment)))
                (niwa-test-claude-isolation-probe
                 (append (list (plist-get launch :command))
                         (butlast (plist-get launch :args) 2)
                         (list "bash" "-ec"
                               "test ! -e \"$1\"; test ! -e \"$2\"; test -z \"${NIWA_ACP_CANARY+x}\"; test \"$(readlink /proc/self/ns/net)\" != \"$3\"; echo ACP_BOX_CHECKED"
                               "bash" directory canary (file-symlink-p "/proc/self/ns/net")))
                 "ACP_BOX_CHECKED"))
              (setq connection
                    (niwa-acp-open
                     launch
                     (lambda (connection)
                       (niwa-acp-prompt
                        connection prompt
                        (lambda (notification)
                          (let ((update (alist-get 'update (alist-get 'params notification))))
                            (when (equal (alist-get 'sessionUpdate update) "agent_message_chunk")
                              (with-current-buffer transcript
                                (insert (alist-get 'text (alist-get 'content update)))))))
                        (lambda (result) (setq outcome result))))
                     (lambda (error &optional _code) (setq outcome (list :error error)))))
              (while (and (not outcome) (< (float-time) until)) (accept-process-output nil 0.1))
              (should (eq (plist-get outcome :status) 'success))
              (should (string-match-p "Hermetic broker reply\\." (buffer-string)))
              (let* ((pid (process-id (niwa-acp--process connection)))
                     (environ (format "/proc/%s/environ" pid))
                     (socket (plist-get (niwa-model-grant-launch session "claude-sonnet-4-6")
                                        :broker-socket))
                     (state (niwa-read-restriction-acp-state session))
                     (prepared
                      (niwa-sandbox-prepare
                       (list "bash" "-ec"
                             "test ! -r \"$1\"; test ! -r \"$2\"; python3 -c 'import socket, sys; sys.exit(socket.socket(socket.AF_UNIX).connect_ex(sys.argv[1]) == 0)' \"$3\"; echo TOOL_BOX_CHECKED"
                             "bash" environ state socket)
                       directory nil nil nil nil nil nil nil session)))
                (should (file-readable-p environ))
                (should (file-readable-p state))
                (should (eq (plist-get prepared :state) 'confined))
                (niwa-test-claude-isolation-probe (plist-get prepared :command)
                                                "TOOL_BOX_CHECKED" directory))
              (when check (funcall check launch session)))
          (when connection (niwa-acp-close connection)))))))

(ert-deftest niwa-claude-code-isolation-streams-from-fixture-broker ()
  (niwa-test-claude-isolation-with-stream))

(defun niwa-test-claude-isolation-tool-egress (session script)
  "Run the egress probe SCRIPT through SESSION's Bash and both child Eval modes."
  (let ((niwa--session session)
        (default-directory (file-name-directory script))
        (niwa-sandbox-mode 'off)
        ;; OpenSSH needs a passwd entry before it attempts a connection.
        (niwa-read-restriction-system-roots
         (cons "/etc/passwd" niwa-read-restriction-system-roots))
        (argv (list "/usr/bin/python3" "-I" script "tool")))
    (dolist (mode '("Bash" "fresh" "sandbox"))
      (ert-info ((format "Session %s, %s" (niwa-session-session-id session) mode))
        (let (reply)
          (if (equal mode "Bash")
              (niwa-tool-exec--bash
               (lambda (value) (setq reply value))
               (list :command (mapconcat #'shell-quote-argument argv " ")
                     :wait-for-completion-p t :timeout_ms 10000))
            (niwa-tool-exec--eval
             (lambda (value) (setq reply value))
             (list :mode mode :yield_time_ms 10000
                   :expression
                   (prin1-to-string
                    `(with-temp-buffer
                       (let ((status (call-process ,(car argv) nil '(t t) nil ,@(cdr argv))))
                         (list status (buffer-string))))))))
          (with-timeout (12 (error "%s egress probe timed out" mode))
            (while (null reply) (accept-process-output nil 0.02)))
          (should (string-search (if (equal mode "Bash") "NIWA_EGRESS_CHECKED"
                                   "Result:\n(0 \"NIWA_EGRESS_CHECKED")
                                 (plist-get reply :result))))))))

(ert-deftest niwa-claude-code-isolation-no-egress ()
  (niwa-test-claude-isolation-with-stream
   (lambda (launch acp)
     (let* ((workspace (niwa-session-workspace acp))
            (root (niwa-workspace-root workspace))
            (gptel (niwa-session--create :session-id "gptel-fixture" :source-text-p t
                                         :workspace workspace :working-directory root))
            (state (niwa-read-restriction-acp-state acp))
            (payload '("egress.py" "egress.json" "cert.pem" "client-key" "known-hosts")))
       ;; The workspace is not mounted into ACP.  Stage only synthetic probe inputs.
       (dolist (file payload)
         (copy-file (file-name-concat root file) (file-name-concat state file)))
       (let ((process-environment (plist-get launch :environment)))
         (niwa-test-claude-isolation-probe
          (append (list (plist-get launch :command))
                  (butlast (plist-get launch :args) 3)
                  (list "--ro-bind" (file-name-concat root "fixture-passwd") "/etc/passwd"
                        "--" "/usr/bin/python3" "-I" "egress.py" "acp"))
          "NIWA_EGRESS_CHECKED"))
       (unwind-protect
           (dolist (session (list gptel acp))
             (niwa-test-claude-isolation-tool-egress session (file-name-concat root "egress.py")))
         (niwa-execution-teardown-session gptel)
         (niwa-execution-teardown-session acp))))))

(provide 'test-niwa-claude-code-isolation)
;;; test-niwa-claude-code-isolation.el ends here
