;;; test-niwa-claude-code-isolation.el --- Restricted ACP launch tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise the shared Claude launch at the ACP process boundary.
;; Run the streaming case with `python3 test/restricted-acp.broker.py'.

;;; Code:

(require 'ert)
(require 'niwa-acp)
(require 'niwa-acp-turn)
(require 'niwa-chat)
(require 'niwa-claude-code)
(require 'niwa-claude-code-maintenance)
(require 'niwa-claude-code-self-test)
(require 'niwa-dispatcher-support)
(require 'niwa-dispatcher)
(require 'niwa-dispatcher-proof)
(require 'niwa-model-grant)
(require 'niwa-presets)
(require 'niwa-sandbox)
(require 'niwa-schedule)
(require 'niwa-session-codec)
(require 'niwa-structs)
(require 'niwa-tool-exec)
(require 'niwa-tools)
(require 'niwa-workspace-identity)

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
                            ("isolation" "invalid" "Gateway isolation is invalid")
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

(defun niwa-test-claude-isolation-route-changed (launch)
  "Refuse LAUNCH when the broker changes isolation without changing socket."
  (let* ((path (file-name-concat niwa-dispatcher-inbox-directory "gateway.json"))
         (original (with-temp-buffer (insert-file-contents path) (buffer-string)))
         (data (json-parse-string original))
         (broker (gethash "broker" data))
         (grants (file-name-concat (file-name-directory niwa-dispatcher-inbox-directory) "grants"))
         (before (directory-files grants nil "\\.json\\'"))
         reason connection)
    (unwind-protect
        (progn
          (puthash "isolation" (if (equal (gethash "isolation" broker) "container")
                                   "same_user" "container")
                   broker)
          (niwa--write-file-atomically path (json-serialize data))
          (setq connection (niwa-acp-open launch (lambda (_) (ert-fail "Adapter started"))
                                          (lambda (message _) (setq reason message))))
          (should (and reason (string-search "Gateway model route changed" reason)))
          (should (equal before (directory-files grants nil "\\.json\\'"))))
      (when connection (niwa-acp-close connection))
      (niwa--write-file-atomically path original))))

(defun niwa-test-claude-isolation-missing-state (session id)
  "Lift SESSION, restore its sidecar, then refuse to load ID without private state."
  (niwa-read-restriction--clear session 'owner-card)
  (delete-directory (niwa-read-restriction-acp-state session) t)
  (let* ((workspace (niwa-session-workspace session))
         (sidecar (niwa-session-codec-serialize session))
         (restored (plist-get (niwa-session-codec-deserialize sidecar workspace) :session)))
    (setf (niwa-session-save-path restored) (niwa-session-save-path session))
    (should-not (niwa-session-source-text-p restored))
    (should (equal (niwa-session-acp-broker-model restored) "claude-sonnet-4-6"))
    (cl-letf (((symbol-function 'niwa-claude-code-maintenance-check)
               (lambda () (ert-fail "Resume reached the owner login path"))))
      (let ((err (should-error (niwa-claude-code-launch "Never sent" [] "sonnet" nil id nil restored)
                               :type 'user-error)))
        (should (string-search "private .claude-state directory before resuming" (error-message-string err)))))))

(defun niwa-test-claude-isolation-helper (root)
  "Verify an ACP helper uses ROOT's pinned model, allowance and active run key."
  (require 'niwa-workspace-schedule)
  (let* ((helper (niwa-session--create :session-id "emacs-helper" :audit-session root))
         (launch
          (with-temp-buffer
            (setq-local niwa-workspace-schedule--run-active t
                        niwa-workspace-schedule-run '(:assignment ("/fixture/" . "s-111111") :thread "github:fixture"))
            (let ((previous (niwa-session-root-buffer root)))
              (unwind-protect
                  (progn
                    (setf (niwa-session-root-buffer root) (current-buffer))
                    (niwa-claude-code-launch "Never sent" [] "claude-opus-4-7" nil nil nil helper 'helper))
                (setf (niwa-session-root-buffer root) previous)))))
         (grants (file-name-concat (file-name-directory niwa-dispatcher-inbox-directory) "grants"))
         (before (directory-files grants t "\\.json\\'"))
         connection outcome)
    (unwind-protect
        (progn
          (setq connection (niwa-acp-open launch (lambda (_) (setq outcome 'ready))
                                          (lambda (reason _) (setq outcome reason))))
          (with-timeout (10 (ert-fail "Helper adapter did not become ready"))
            (while (not outcome) (accept-process-output nil 0.1)))
          (should (eq outcome 'ready))
          (let* ((paths (directory-files grants t "\\.json\\'"))
                 (added (cl-set-difference paths before :test #'equal))
                 (record (progn (should (= (length added) 1))
                                (with-temp-buffer (insert-file-contents (car added))
                                                  (json-parse-buffer)))))
            (should (cl-subsetp before paths :test #'equal))
            (should (equal (gethash "allowance" record) (niwa-session-session-id root)))
            (should (equal (gethash "session_id" record) "emacs-helper"))
            (should (equal (gethash "run_key" record) ["s-111111" "github:fixture"]))
            (should (equal (gethash "model" record) "claude-sonnet-4-6"))))
      (when connection (niwa-acp-close connection)))))

(defun niwa-test-claude-isolation-with-stream (isolation &optional check)
  "Stream from the boxed adapter with gateway ISOLATION, then call CHECK.
CHECK receives the launch descriptor and session."
  (unless (equal (getenv "NIWA_TEST_ACP_HERMETIC") "1")
    (ert-skip "run through test/restricted-acp.broker.py"))
  (let* ((directory (getenv "NIWA_TEST_ACP_WORKSPACE"))
         (niwa-user-dir (file-name-concat directory "host-state/user/"))
         (niwa-dispatcher-inbox-directory (getenv "NIWA_TEST_ACP_INBOX"))
         (niwa-claude-code-executable (getenv "NIWA_TEST_ACP_CLI"))
         (niwa-claude-code-adapter-executable (getenv "NIWA_TEST_ACP_ADAPTER"))
         (niwa-claude-code-directory directory)
         (session (niwa-session--create
                   :session-id "emacs-fixture" :name "Fixture" :source-text-p t
                   :save-path directory :authority-mode 'portable
                   :permission-mode 'edits :sandbox-mode 'required
                   :execution-target (niwa-execution-target-create directory)
                   :workspace (niwa-workspace--create :root directory :type 'project
                                                      :id (niwa-workspace-identity-ensure directory))))
         (process-environment (cons "NIWA_ACP_CANARY=do-not-inherit" process-environment))
         (prompt [((type . "text") (text . "Reply with the fixture message."))])
         (canary (file-name-concat directory "owner-config"))
         connection outcome)
    (setenv "XDG_STATE_HOME" (file-name-concat directory "host-state"))
    (should-not (file-exists-p (niwa-schedule-workspace-index-directory)))
    (should (niwa-claude-code-self-test-never-passed-p))
    (make-directory canary)
    (setenv "CLAUDE_CONFIG_DIR" canary)
    (should (equal (cadr (niwa-model-grant-require-ready)) isolation))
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
              (niwa-test-claude-isolation-route-changed launch)
              (let ((process-environment (plist-get launch :environment)))
                (niwa-test-claude-isolation-probe
                 (append (list (plist-get launch :command))
                         (butlast (plist-get launch :args) 2)
                         (list "bash" "-ec"
                               "test ! -e \"$1\"; test ! -e \"$2\"; test ! -e /run/niwa-acp/runtime/node_modules/unrelated-fixture/canary; test -z \"${NIWA_ACP_CANARY+x}\"; test \"$(readlink /proc/self/ns/net)\" != \"$3\"; echo ACP_BOX_CHECKED"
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
              (niwa-test-claude-isolation-helper session)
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
              (when check (funcall check launch session))
              (let ((id (niwa-acp-session-id connection)))
                (niwa-acp-close connection)
                (niwa-test-claude-isolation-missing-state session id)))
          (when connection (niwa-acp-close connection)))))
    (let ((niwa-claude-code-executable "/bin/false"))
      (should-error (niwa-claude-code-restricted-self-test) :type 'user-error)
      (should (equal "fail" (gethash "result" (niwa-claude-code-self-test--read))))
      (should-not (niwa-claude-code-self-test-never-passed-p)))))

(ert-deftest niwa-claude-code-isolation-streams-from-fixture-broker ()
  (niwa-test-claude-isolation-with-stream "same_user"))

(defun niwa-test-claude-isolation-tool-egress (session acp-p)
  "Run the fixture probes in SESSION through ACP if ACP-P, otherwise gptel."
  (with-temp-buffer
    (niwa-chat-prepare-transcript-buffer)
    (setq-local niwa--session session
                niwa--workspace (niwa-session-workspace session)
                default-directory (file-name-as-directory (niwa-workspace-root niwa--workspace)))
    (niwa-session-set-root-buffer session (current-buffer))
    (let ((request (niwa-request-begin session '(:permission-mode full-auto)))
          (tools (mapcar #'niwa-tool-ensure '("Bash" "Eval")))
          (niwa-sandbox-mode 'off)
          ;; OpenSSH needs a passwd entry before it attempts a connection.
          (niwa-read-restriction-system-roots
           (cons "/etc/passwd" niwa-read-restriction-system-roots)))
      (unwind-protect
          (with-timeout (20 (error "Egress dispatch timed out (ACP: %s)" acp-p))
            (if acp-p
                (let (outcome)
                  (setf (niwa-engine-info request)
                        (plist-put (niwa-engine-info request) :niwa-native-isolated t))
                  (niwa-acp-turn-start
                   request (lambda (mcp hook)
                             (niwa-claude-code-launch "Egress fixture" mcp "claude-sonnet-4-6"
                                                      nil nil hook session 'egress))
                   (vector `((type . "text") (text . ,(getenv "NIWA_TEST_EGRESS_PROMPT"))))
                   tools nil (lambda (result) (setq outcome result)))
                  ;; A callback must recover the owning buffer, not inherit it from this wait.
                  (with-temp-buffer
                    (while (not outcome) (accept-process-output nil 0.02)))
                  (ert-info ((format "%S" outcome))
                    (should (eq 'success (plist-get outcome :status)))))
              (let* ((calls (json-parse-string (getenv "NIWA_TEST_EGRESS_CALLS")
                                               :object-type 'plist :array-type 'list))
                     (info (append (niwa-engine-info request)
                                   (list :backend (gptel-make-anthropic "Egress fixture" :key "fixture")
                                         :tools (mapcar #'niwa-tool-gptel-tool tools)
                                         :tool-use calls)))
                     ;; Start at provider-delivered calls; do not make a gptel model request.
                     (fsm (gptel-make-fsm :state 'TOOL :info info :table nil :handlers nil)))
                (with-temp-buffer
                  (gptel--handle-tool-use fsm)
                  (while (not (cl-every (lambda (call) (plist-get call :result)) calls))
                    (accept-process-output nil 0.02)))
                (dolist (call calls)
                  (ert-info ((plist-get call :id))
                    (should (string-search (if (equal (plist-get call :name) "Bash")
                                               "NIWA_EGRESS_CHECKED" "Result:\n(0 \"NIWA_EGRESS_CHECKED")
                                           (plist-get call :result))))))))
        (when niwa--current-request (niwa-request-end))
        (niwa-session-set-root-buffer session nil)))))

(ert-deftest niwa-claude-code-isolation-no-egress ()
  (niwa-test-claude-isolation-with-stream
   "container"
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
           (progn
             (niwa-test-claude-isolation-tool-egress gptel nil)
             (niwa-test-claude-isolation-tool-egress acp t))
         (niwa-execution-teardown-session gptel)
         (niwa-execution-teardown-session acp))))))

(ert-deftest niwa-claude-code-isolation-streams-from-fixture-inbox ()
  (skip-unless (equal (getenv "NIWA_TEST_ACP_HERMETIC") "1"))
  (require 'niwa-dispatcher-runs)
  (let* ((fixture (expand-file-name "gateway/testdata/contract/entry-v1.json"))
         (entry (with-temp-buffer (insert-file-contents fixture) (json-parse-buffer)))
         (thread (gethash "thread" entry))
         (id (gethash "id" entry))
         (fixture-root (getenv "NIWA_TEST_ACP_WORKSPACE"))
         (directory (file-name-concat fixture-root "project/"))
         (niwa-user-dir (file-name-concat fixture-root "user/"))
         (niwa-dispatcher-inbox-directory (getenv "NIWA_TEST_ACP_INBOX"))
         (niwa-claude-code-executable (getenv "NIWA_TEST_ACP_CLI"))
         (niwa-claude-code-adapter-executable (getenv "NIWA_TEST_ACP_ADAPTER"))
         (niwa-claude-code-directory fixture-root)
         ;; A CLI title request may run before the first prompt on this runtime.
         (niwa-model-grant-limit 20)
         (now 1796126400)
         (niwa-schedule-clock (lambda () now))
         (niwa-dispatcher-unattended t)
         (process-environment (copy-sequence process-environment))
         (grants (file-name-concat (file-name-directory niwa-dispatcher-inbox-directory) "grants"))
         (initial-grants (directory-files grants nil "\\.json\\'"))
         run-id buffer released)
    (setenv "XDG_STATE_HOME" (file-name-concat fixture-root "host-state"))
    (make-directory (niwa-schedule-workspace-index-directory) t)
    (should (equal "pass" (plist-get (niwa-claude-code-restricted-self-test) :result)))
    (make-directory (file-name-concat directory ".git") t)
    (make-directory (file-name-concat niwa-dispatcher-inbox-directory "new") t)
    (niwa-claude-code-register)
    (niwa-define-preset restricted-acp-fixture :tools ())
    (let ((workspace (niwa-workspace-schedule-workspace directory)))
      (niwa-workspace-schedule-create
       workspace
       '(:id "s-111111" :name "Hermetic report" :prompt "Report from the hermetic dispatcher."
         :created-at 1 :status active :preset restricted-acp-fixture :overlap skip
         :policy (:model-provider "Claude Code:claude-sonnet-4-6" :reasoning-effort nil :permission-mode full-auto)
         :event (:source "github" :repositories ["FrauH0lle/niwa.el"]
                 :kinds ["pr_opened"] :senders ["dependabot"] :ceiling "report" :handle "@agent"))))
    (puthash "body" "Untrusted <fixture> & body" (gethash "snapshot" entry))
    (write-region (json-serialize entry) nil
                  (file-name-concat niwa-dispatcher-inbox-directory "new" (concat id ".json")))
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-dispatcher-proof--current-p) (lambda (_) t)))
          (niwa-dispatcher-scan)
          (setq run-id (plist-get (plist-get (niwa-dispatcher-read-record thread) :run) :session-id)
                buffer (niwa-session-control-transfer-root-buffer-for-id run-id))
          (ert-info ((format "Record: %S; notices: %S" (niwa-dispatcher-read-record thread)
                             (niwa-notice-store-list directory)))
            (should (buffer-live-p buffer)))
          (with-current-buffer buffer
            (should (niwa-session-source-text-p niwa--session))
            (should (niwa-session-source-text-unattended-p niwa--session)))
          (let ((until (+ (float-time) 20)))
            (while (and (plist-get (niwa-dispatcher-read-record thread) :run)
                        (< (float-time) until))
              (accept-process-output nil 0.1)))
          (should (equal initial-grants (directory-files grants nil "\\.json\\'")))
          (cl-incf now 900)
          (niwa-dispatcher-scan)
          (let* ((record (niwa-dispatcher-read-record thread))
                 (section (cdar (plist-get record :assignments)))
                 (notices (niwa-notice-store-list directory))
                 (causes (plist-get (car notices) :causes)))
            (should-not (plist-get record :run))
            (should-not (plist-get section :retry))
            (should (eq (plist-get (plist-get section :hold) :broker-state) 'limit-reached))
            (should (= 1 (length notices) (length causes)))
            (should (string-search "spending limit reached" (plist-get (car causes) :text)))
            (let ((niwa-model-grant-limit 100))
              (niwa-notice-act 'release directory (plist-get (car notices) :id)
                               (plist-get (car causes) :key) #'ignore #'identity)
              (niwa-dispatcher-scan)
              (let ((next-id (plist-get (plist-get (niwa-dispatcher-read-record thread) :run) :session-id)))
                (should (stringp next-id))
                (should-not (equal run-id next-id))
                (setq released (niwa-session-control-transfer-root-buffer-for-id next-id))
                (let ((until (+ (float-time) 20)))
                  (while (and (plist-get (niwa-dispatcher-read-record thread) :run)
                              (< (float-time) until))
                    (accept-process-output nil 0.1)))
                (should (eq 'active (plist-get (niwa-model-grant-status next-id) :state)))
                (should (assoc id (plist-get (niwa-dispatcher-read-record thread) :consumed))))))
          (with-current-buffer buffer
            (goto-char (point-min))
            (should (search-forward "Hermetic broker reply." nil t))))
      (dolist (chat (list buffer released))
        (when (buffer-live-p chat) (niwa-chat-discard-buffers chat))))))

(provide 'test-niwa-claude-code-isolation)
;;; test-niwa-claude-code-isolation.el ends here
