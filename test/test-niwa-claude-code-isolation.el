;;; test-niwa-claude-code-isolation.el --- Restricted ACP launch tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise the shared Claude launch at the ACP process boundary.

;;; Code:

(require 'ert)
(require 'niwa-acp)
(require 'niwa-claude-code)
(require 'niwa-dispatcher)
(require 'niwa-model-grant)
(require 'niwa-sandbox)
(require 'niwa-structs)

(ert-deftest niwa-claude-code-isolation-refuses-stale-broker ()
  (let* ((directory (make-temp-file "niwa-acp-test-" t))
         (socket (file-name-concat directory "stale.sock"))
         (session (niwa-session--create :session-id "test-root" :source-text-p t
                                        :save-path directory
                                        :workspace (niwa-workspace--create :root directory)))
         (niwa-claude-code-directory directory))
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-claude-code--runtime-commands)
                   (lambda (_) (list :cli "/bin/true" :adapter "/bin/true")))
                  ((symbol-function 'niwa-model-grant-launch)
                   (lambda (&rest _) (list :model "claude-pinned" :broker-socket socket)))
                  ((symbol-function 'niwa-sandbox-read-restriction-probe)
                   (lambda (&optional _) (list :available t :executable "/usr/bin/bwrap"))))
          (with-temp-file socket)
          (let ((err (should-error (niwa-claude-code-launch "Test" [] "sonnet" nil nil nil session)
                                   :type 'user-error)))
            (should (string-match-p "Cannot connect to the gateway model broker"
                                    (error-message-string err)))))
      (delete-directory directory t))))

(defun niwa-test-claude-isolation-probe (command marker &optional directory)
  "Require COMMAND to run and print MARKER from the child, in DIRECTORY."
  (let ((result (niwa-sandbox--run-probe command directory)))
    (should (equal (plist-get result :status) 0))
    (should (string-search marker (plist-get result :output)))))

(ert-deftest niwa-claude-code-isolation-streams-from-fixture-broker ()
  (skip-unless (equal (getenv "NIWA_TEST_ACP_HERMETIC") "1"))
  (let* ((directory (getenv "NIWA_TEST_ACP_WORKSPACE"))
         (niwa-dispatcher-inbox-directory (getenv "NIWA_TEST_ACP_INBOX"))
         (niwa-claude-code-adapter-executable (getenv "NIWA_TEST_ACP_ADAPTER"))
         (niwa-claude-code-directory directory)
         (session (niwa-session--create :session-id "emacs-fixture" :source-text-p t
                                        :save-path directory
                                        :workspace (niwa-workspace--create :root directory)))
         (process-environment (cons "NIWA_ACP_CANARY=do-not-inherit" process-environment))
         (prompt [((type . "text") (text . "Reply with the fixture message."))])
         (canary (file-name-concat directory "owner-config"))
         connection outcome)
    (make-directory canary)
    (setenv "CLAUDE_CONFIG_DIR" canary)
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
                                                "TOOL_BOX_CHECKED" directory)))
          (when connection (niwa-acp-close connection)))))))

(provide 'test-niwa-claude-code-isolation)
;;; test-niwa-claude-code-isolation.el ends here
