;;; test-niwa-hooks.el -- Tests for hook execution -*- lexical-binding: t -*-

;;; Commentary:

;;; Code:

(require 'ert)
(require 'niwa-session-diagnostics)
(require 'json)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(require 'niwa-hooks)
(require 'niwa-plugins)
(require 'niwa-plugin-lifecycle)
(require 'niwa-plugin-registry)
(require 'niwa-session-control-fs)
(require 'niwa-agent-control)
(require 'niwa-execution-target)
(require 'niwa-session-durability)
(require 'niwa-session-publication)
(require 'niwa-session-persistence)
(require 'niwa-telemetry)
(require 'niwa-tool-registry)
(require 'niwa-view)
(require 'niwa-view-stream)
(require 'niwa-workspace)
(require 'tramp)

(defvar niwa--agent-invocation)
(defvar niwa-hooks-test--elisp-origin nil)


;;
;;; Helpers

(defun niwa-hooks-test--await (starter)
  "Call STARTER with a callback and wait for its async result."
  (let ((done nil)
        result
        (deadline (+ (float-time) 5)))
    (funcall starter
             (lambda (value)
               (setq result value
                     done t)))
    (while (and (not done)
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (unless done
      (ert-fail "Timed out waiting for hook callback"))
    result))

(defun niwa-hooks-test--workspace (root)
  "Return a fresh workspace for ROOT."
  (niwa-workspace-get-or-create
   'project (format "hooks-test:%s" root) root "hooks-test"))

(defun niwa-hooks-test--emacs-command (form)
  "Return a shell command running this Emacs in batch and evaluating FORM."
  (mapconcat #'shell-quote-argument
             (list (expand-file-name invocation-name invocation-directory)
                   "--quick" "--batch" "--eval" form)
             " "))

(defun niwa-hooks-test--session (root)
  "Return a session rooted at ROOT."
  (niwa-session-create
   "hooks-test" (niwa-hooks-test--workspace root) root))

(defun niwa-hooks-test--write-plugin-manifest (root json)
  "Write plugin manifest JSON under ROOT."
  (make-directory (file-name-concat root ".codex-plugin") t)
  (with-temp-file (file-name-concat root ".codex-plugin" "plugin.json")
    (insert json)))

(defun niwa-hooks-test--clear-plugin-env ()
  "Remove plugin compatibility variables from local `process-environment'."
  (dolist (name '("PLUGIN_ROOT"
                  "CLAUDE_PLUGIN_ROOT"
                  "PLUGIN_DATA"
                  "CLAUDE_PLUGIN_DATA"
                  "NIWA_PLUGIN_ROOT"
                  "NIWA_PLUGIN_DATA"))
    (setenv name nil)))

(defun niwa-hooks-test--deny-fn (_event)
  "Return a deny decision for hook cases."
  '(:permission-decision deny :permission-reason "blocked"))

(defun niwa-hooks-test--private-failure-fn (_event)
  "Fail with text that must stay in the hook log."
  (error "PRIVATE_MARKER"))

(defun niwa-hooks-test--rewrite-fn (_event)
  "Return updated input for hook cases."
  '(:updated-input (:command "echo rewritten")))

(defun niwa-hooks-test--capture-elisp-origin (event)
  "Capture EVENT and local `default-directory' for origin tests."
  (setq niwa-hooks-test--elisp-origin
        (list :event event :default-directory default-directory))
  nil)

(niwa-deftest niwa-hooks--annotate-handlers
  (:doc "annotates every ordered handler without mutating rules or metadata")
  (let* ((rules '((PreToolUse
                  (:matcher "read" :hooks ((:command "first" :source old)
                                           (:command "second"))))
                 (Stop (:hooks ((:command "last"))))))
         (before (copy-tree rules))
         (properties '(:source nil :source-file "hooks.el"))
         (annotated (niwa-hooks--annotate-handlers rules properties)))
    (should (equal '((PreToolUse
                      (:matcher "read"
                       :hooks ((:command "first" :source nil :source-file "hooks.el")
                               (:command "second" :source nil :source-file "hooks.el"))))
                     (Stop (:hooks ((:command "last" :source nil
                                     :source-file "hooks.el")))))
                   annotated))
    (should (equal rules before))
    (should (equal '(:source nil :source-file "hooks.el") properties))
    (should-not (niwa-hooks--annotate-handlers nil properties))))

(niwa-deftest niwa-hooks-annotate-rules-source
  (:doc "copies rule containers without replacing omitted provenance or callbacks")
  (let* ((callback (lambda (_event) nil))
         (rules `((PreToolUse
                   (:matcher "read" :label "keep"
                    :hooks ((:type elisp :function ,callback :source old
                             :source-file "original.el" :source-root "/original/")))
                   (:matcher "empty" :hooks nil)
                   (:matcher "absent"))
                  (Stop)))
         (before (copy-tree rules))
         (annotated (niwa-hooks-annotate-rules-source rules 'user))
         (group (cadar annotated))
         (handler (car (plist-get group :hooks))))
    (should (equal rules before))
    (should (equal '(PreToolUse Stop) (mapcar #'car annotated)))
    (should (equal (cddar rules) (cddar annotated)))
    (should (eq callback (plist-get handler :function)))
    (should (eq 'user (plist-get handler :source)))
    (should (equal "original.el" (plist-get handler :source-file)))
    (should (equal "/original/" (plist-get handler :source-root)))
    (setf (plist-get group :label) "changed"
          (plist-get handler :source-root) "/changed/")
    (should (equal rules before))
    (let* ((replaced (niwa-hooks-annotate-rules-source
                      rules 'project-file "project.el" "/project/"))
           (handler (car (plist-get (cadar replaced) :hooks))))
      (should (equal "project.el" (plist-get handler :source-file)))
      (should (equal "/project/" (plist-get handler :source-root)))
      (should (equal rules before)))))

(niwa-deftest niwa-hooks--annotate-plugin-rules
  (:doc "replaces plugin authority while retaining manifest provenance")
  (let* ((root (make-temp-file "niwa-hooks-annotation" t))
         (workspace (niwa-hooks-test--workspace root))
         (plugin (niwa-plugin--create :name "demo" :root nil))
         (rules '((SessionStart
                   (:matcher "startup"
                    :hooks ((:type command :command "true"
                             :source user-file :source-file "hooks.json"
                             :source-root "/manifest/" :plugin-root "/old/"
                             :plugin-name "old" :plugin-data "/old/data/"))))))
         (before (copy-tree rules)))
    (unwind-protect
        (let* ((annotated (niwa-hooks--annotate-plugin-rules
                          rules plugin workspace))
               (handler (car (plist-get (cadar annotated) :hooks))))
          (should (equal rules before))
          (should (eq 'plugin (plist-get handler :source)))
          (should (equal "demo" (plist-get handler :plugin-name)))
          (should (plist-member handler :plugin-root))
          (should-not (plist-get handler :plugin-root))
          (should (equal (file-name-concat root ".niwa/state/plugin-data/demo")
                         (plist-get handler :plugin-data)))
          (should (equal "hooks.json" (plist-get handler :source-file)))
          (should (equal "/manifest/" (plist-get handler :source-root)))
          (setf (plist-get handler :command) "changed")
          (should (equal rules before)))
      (delete-directory root t))))

(niwa-deftest niwa-hooks--matcher-target
  (:doc "dispatch and inspection select the documented field for every event")
  (let* ((payload '(:tool-name "read" :role "worker" :trigger "manual"
                   :source "resume" :reason "close" nil "not-a-target"))
         (root (make-temp-file "niwa-hooks-targets" t))
         (session (niwa-hooks-test--session root))
         (niwa-hooks-context-frozen-p t))
    (unwind-protect
        (dolist (case '((PreToolUse :tool-name "read")
                        (PermissionDenied :tool-name "read")
                        (PostToolUse :tool-name "read")
                        (PostToolUseFailure :tool-name "read")
                        (SubagentStart :role "worker")
                        (SubagentStop :role "worker")
                        (PreCompact :trigger "manual")
                        (PostCompact :trigger "manual")
                        (SessionStart :source "resume")
                        (SessionEnd :reason "close")
                        (UserPromptSubmit nil nil)
                        (UserPromptExpansion nil nil)
                        (Stop nil nil) (StopFailure nil nil)))
          (pcase-let ((`(,event ,key ,target) case))
            (let (niwa-hooks-test--elisp-origin finished)
              (setf (niwa-session-hook-rules session)
                    `((,event
                       (:matcher ,(or target "*")
                        :hooks ((:type elisp
                                 :function
                                 niwa-hooks-test--capture-elisp-origin))))))
              (should (eq key (niwa-hooks--target-key-for-event event)))
              (should (equal target (niwa-hooks--matcher-target event payload)))
              (let ((dry (niwa-hooks-run-dry event payload session)))
                (should (= 1 (plist-get dry :handler-count)))
                (should (equal target (plist-get dry :matcher-target))))
              (should-not niwa-hooks-test--elisp-origin)
              (niwa-hooks-run-event
               event payload (lambda (_decision) (setq finished t)) session)
              (should (eq event (plist-get
                                 (plist-get niwa-hooks-test--elisp-origin :event)
                                 :hook-event-name)))
              (should finished)
              (when target
                (setf (plist-get (cadar (niwa-session-hook-rules session)) :matcher)
                      (format "^%s$" (upcase target)))
                (dolist (case-fold-search '(t nil))
                  (should (= (if (and case-fold-search (not (eq key :tool-name))) 1 0)
                             (plist-get (niwa-hooks-run-dry event payload session) :handler-count))))))))
      (delete-directory root t))
    (should-not (niwa-hooks--matcher-target 'Unknown payload))))

(niwa-deftest niwa-hooks-tool-event-plist
  (:doc "carries nested tool identity and source into hook payloads")
  (let* ((tool (niwa-tool--create :name "Child"))
         (event
          (niwa-hooks-tool-event-plist
           'PreToolUse
           (list :tool tool :args '(:value "x")
                 :tool-use-id "parent/1"
                 :parent-tool-use-id "parent"
                 :call-source 'ptc))))
    (should (equal "parent/1" (plist-get event :tool-use-id)))
    (should (equal "parent" (plist-get event :parent-tool-use-id)))
    (should (eq 'ptc (plist-get event :call-source)))))

(niwa-deftest niwa-hooks--telemetry-handler-id
  (:doc "is stable for one handler and changes with its executable identity")
  (let ((handler '(:type command :source project :command "one")))
    (should (equal (niwa-hooks--telemetry-handler-id handler)
                   (niwa-hooks--telemetry-handler-id handler)))
    (should-not
     (equal (niwa-hooks--telemetry-handler-id handler)
            (niwa-hooks--telemetry-handler-id
             '(:type command :source project :command "two"))))))

(niwa-deftest niwa-hooks--command-event-plist
  (:doc "converts every command-hook filesystem fact to target-native paths")
  (let* ((target
          (niwa-execution-target-create "/ssh:hook-target:/workspace/"))
         (session
          (niwa-session--create :name "main" :execution-target target))
         (payload
          (niwa-hooks--command-event-plist
           '(:cwd "/ssh:hook-target:/workspace/src/"
             :workspace-root "/ssh:hook-target:/workspace/"
             :transcript-path
             "/ssh:hook-target:/workspace/.niwa/sessions/main/"
             :tool-input
             (:file_path "/ssh:hook-target:/workspace/src/a.el"
              :paths ("/ssh:hook-target:/workspace/a.el"
                      "/ssh:hook-target:/workspace/b.el")
              :command "echo /ssh:hook-target:/workspace/a.el"))
           session)))
    (should (equal "/workspace/src/" (plist-get payload :cwd)))
    (should (equal "/workspace/" (plist-get payload :workspace-root)))
    (should
     (equal "/workspace/.niwa/sessions/main/"
            (plist-get payload :transcript-path)))
    (should
     (equal '(:file_path "/workspace/src/a.el"
              :paths ("/workspace/a.el" "/workspace/b.el")
              :command "echo /ssh:hook-target:/workspace/a.el")
            (plist-get payload :tool-input)))))

(niwa-deftest niwa-hooks--command-default-directory
  (:doc "selects plugin conversation cwd without changing execution ownership")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-plugin-cwd" t)))
         (subdir (file-name-concat root "conversation/"))
         (event-dir (file-name-concat root "event/"))
         (plugin-root (file-name-concat root "plugin/"))
         (handler (list :source 'plugin :plugin-root plugin-root))
         (session (niwa-session--create
                   :name "cwd" :working-directory subdir
                   :execution-target (niwa-execution-target-create root))))
    (unwind-protect
        (progn
          (should (equal event-dir
                         (niwa-hooks--command-default-directory
                          handler (list :cwd event-dir :workspace-root root)
                          session)))
          (should (equal subdir
                         (niwa-hooks--command-default-directory
                          handler (list :workspace-root root) session)))
          (should (equal root
                         (niwa-hooks--command-default-directory
                          handler (list :workspace-root root) nil)))
          (should (equal plugin-root
                         (niwa-hooks--command-default-directory
                          handler nil nil)))
          (should (equal event-dir
                         (niwa-hooks--command-default-directory
                          (list :source 'plugin :source-root plugin-root)
                          (list :cwd event-dir) session)))
          (let* ((remote-root (format "/niwamock:plugin-cwd:%s" root))
                 (remote-subdir (file-name-concat remote-root "conversation/"))
                 (remote-plugin (file-name-concat remote-root "plugin/"))
                 (remote-handler (list :source 'plugin :plugin-root remote-plugin))
                 (remote-session
                  (niwa-session--create
                   :name "remote-cwd" :working-directory remote-subdir
                   :execution-target
                   (niwa-execution-target-create remote-root))))
            (should (equal remote-subdir
                           (niwa-hooks--command-default-directory
                            remote-handler (list :cwd remote-subdir)
                            remote-session)))
            (should (equal remote-subdir
                           (niwa-hooks--command-default-directory
                            remote-handler nil remote-session)))
            (should (equal remote-subdir
                           (niwa-hooks--command-default-directory
                            remote-handler (list :cwd event-dir)
                            remote-session)))
            (should (equal plugin-root
                           (niwa-hooks--command-default-directory
                            handler (list :cwd remote-subdir) remote-session)))
            (should-error
             (niwa-hooks--command-default-directory
              remote-handler (list :cwd event-dir) session)
             :type 'niwa-execution-target-error)))
      (delete-directory root t))))

(niwa-deftest niwa-hooks--command-process-environment
  (:doc "keeps client variables local while adding deliberate target plugin variables")
  (let* ((process-environment
          (cons "NIWA_CLIENT_ONLY=secret"
                (copy-sequence process-environment)))
         (local-root (make-temp-file "niwa-hook-environment-" t))
         (remote-root (format "/niwamock:%s:%s/" (system-name) local-root))
         (plugin-root (file-name-concat remote-root "plugin/"))
         (plugin-data
          (file-name-concat remote-root ".niwa/state/plugin-data/demo/"))
         (target (niwa-execution-target-create remote-root))
         (session
          (niwa-session--create :name "main" :execution-target target)))
    (unwind-protect
        (niwa-test--with-local-shell-tramp nil
          (should-not
           (niwa-hooks--command-process-environment
            '(:type command :source project-file) session))
          (should
           (eq process-environment
               (niwa-hooks--command-process-environment
                '(:type command :source user-file) session)))
          (let ((environment
                 (niwa-hooks--command-process-environment
                  (list :type 'command :source 'plugin
                        :plugin-root plugin-root :plugin-data plugin-data)
                  session)))
            (should-not (member "NIWA_CLIENT_ONLY=secret" environment))
            (should
             (member (concat "NIWA_PLUGIN_ROOT=" local-root "/plugin/")
                     environment))
            (should
             (member
              (concat "NIWA_PLUGIN_DATA=" local-root
                      "/.niwa/state/plugin-data/demo/")
              environment))
            (should (file-directory-p plugin-data))))
      (delete-directory local-root t))))

(niwa-deftest niwa-hooks--persist-log-content
  (:doc "creates missing parents once and appends UTF-8 independent of the caller")
  (let* ((root (make-temp-file "niwa-hook-append-" t))
         (session (niwa-session--create
                   :save-path (file-name-concat root "nested" "session")))
         (niwa-hooks-persist-log t)
         (content "(:reason \"\u2603\")\n"))
    (unwind-protect
        (let ((coding-system-for-write 'utf-16le))
          (should (niwa-hooks--persist-log-content session content))
          (cl-letf (((symbol-function 'make-directory)
                     (lambda (&rest _) (ert-fail "Recreated existing directory"))))
            (should (niwa-hooks--persist-log-content session content)))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally (niwa-hooks-log-path session))
            (should (equal (encode-coding-string (concat content content) 'utf-8-unix)
                           (buffer-string)))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks--log
  ()
  ,test
  (test)

  :doc "keeps detailed side logs transient and forwards value-free audit"
  (let* ((parent (niwa-session--create :name "parent"))
         (side (niwa-session--create
                :name "side" :audit-session parent))
         (entry '(:event PreToolUse
                  :handler (:type command :source project
                            :command "private-command")
                  :status allowed :elapsed 0.25 :exit-status 0
                  :stdout "private-output" :reason "private-reason"))
         calls)
    (cl-letf (((symbol-function 'niwa-telemetry-record)
               (lambda (session event &rest props)
                 (push (list session event props) calls))))
      (niwa-hooks--log side entry))
    (should (equal (list entry) (niwa-session-hook-log side)))
    (should-not (niwa-session-hook-log parent))
    (pcase-let ((`((,session ,event ,props)) calls))
      (should (eq parent session))
      (should (eq 'hook-handler event))
      (should (eq 'btw (plist-get props :conversation-scope)))
      (should-not
       (string-match-p
        (regexp-opt '("private-command" "private-output" "private-reason"))
        (prin1-to-string props)))))
  :doc "a durable session repeats its hook log in telemetry only while profiled"
  (let* ((session (niwa-session--create :name "main"))
         (entry '(:event PostToolUse
                  :handler (:type command :source project :command "check")
                  :status allowed :elapsed 0.01 :exit-status 0))
         (niwa-hooks-persist-log t)
         (profiled nil)
         calls)
    (cl-letf (((symbol-function 'niwa-telemetry-record)
               (lambda (_session event &rest _props) (push event calls)))
              ((symbol-function 'niwa-telemetry-detailed-p)
               (lambda (candidate) (and profiled (eq candidate session)))))
      (niwa-hooks--log session entry)
      (should-not calls)
      (setq profiled t)
      (niwa-hooks--log session entry)
      (setq profiled nil)
      ;; Without a persisted hook log, telemetry is the durable record.
      (let ((niwa-hooks-persist-log nil))
        (niwa-hooks--log session entry)))
    (should (equal '(hook-handler hook-handler) calls))
    (should (= 3 (length (niwa-session-hook-log session)))))
  :doc "defers a materialized remote append until session settlement"
  (let* ((root (make-temp-file "niwa-hook-log-remote-" t))
         (target
          (niwa-execution-target-create "/ssh:hook-host:/workspace/"))
         (session
          (niwa-session--create
           :name "main" :execution-target target :save-path root))
         (entry '(:event Stop :status completed))
         (later-entry '(:event SessionEnd :status completed))
         (niwa-hooks-persist-log t)
         calls)
    (unwind-protect
        (progn
          (cl-letf
              (((symbol-function
                 'niwa-session-publication-append-diagnostic)
                (lambda (_session path content)
                  (push (list path content) calls)
                  t)))
            (niwa-hooks--log session entry)
            (niwa-hooks--log session later-entry)
            (should (equal (list entry later-entry)
                           (niwa-session-hook-log-pending session)))
            (should-not calls)
            (should-not (file-exists-p (niwa-hooks-log-path session)))
            (niwa-hooks-flush-log session))
          (should-not (niwa-session-hook-log-pending session))
          (pcase-let ((`((,path ,content)) calls))
            (should (equal (niwa-hooks-log-path session) path))
            (with-temp-buffer
              (insert content)
              (goto-char (point-min))
              (should (equal entry (read (current-buffer))))
              (should (equal later-entry (read (current-buffer)))))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-flush-log
  (:doc "retains a failed append and persists it on a later flush")
  (let* ((root (make-temp-file "niwa-hook-log-retry-" t))
         (blocked (file-name-concat root "blocked"))
         (restored (file-name-concat root "restored"))
         (session (niwa-session--create :name "main"))
         (entry '(:event Stop :status completed))
         (later-entry '(:event SessionEnd :status completed))
         (niwa-hooks-persist-log t)
         warning)
    (unwind-protect
        (progn
          (write-region "not a directory" nil blocked nil 'silent)
          (setf (niwa-session-save-path session) blocked)
          (niwa-test--with-captured-diagnostics warning
            (niwa-hooks--log session entry))
          (should (string-match-p "persistence failed" warning))
          (should (equal (list entry)
                         (niwa-session-hook-log-pending session)))
          (setf (niwa-session-save-path session) restored)
          (niwa-hooks--log session later-entry)
          (should (equal (list entry later-entry)
                         (niwa-session-hook-log-pending session)))
          (niwa-hooks-flush-log session)
          (should-not (niwa-session-hook-log-pending session))
          (with-temp-buffer
            (insert-file-contents (niwa-hooks-log-path session))
            (should (equal entry (read (current-buffer))))
            (should (equal later-entry (read (current-buffer))))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks--run-handlers
  (:doc "emits a paired handler lifecycle span with context size")
  (let* ((root (make-temp-file "niwa-hook-handler-span-" t))
         (session (niwa-hooks-test--session root))
         starts finishes result)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-telemetry-detailed-p)
                   (lambda (_session) t))
                  ((symbol-function 'niwa-telemetry-start)
                   (lambda (_session event &rest props)
                     (push (cons event props) starts)
                     '(:span handler)))
                  ((symbol-function 'niwa-telemetry-finish)
                   (lambda (_span &rest props) (push props finishes)))
                  ((symbol-function 'niwa-telemetry-record)
                   (lambda (&rest _))))
          (niwa-hooks--run-handlers
           'UserPromptSubmit
           (list (list :type 'elisp :source 'project
                       :function (lambda (_) '(:additional-context "abc"))))
           nil session nil nil (lambda (decision) (setq result decision)))
          (should (eq 'hook-handler-lifecycle (caar starts)))
          (should (eq 'continued (plist-get (car finishes) :outcome)))
          (should (> (plist-get (car finishes) :context-chars) 0))
          (should (equal '("abc")
                         (plist-get result :additional-context))))
      (delete-directory root t))))

(defvar niwa-hooks-test--read-eval-ran nil)
(defvar niwa-hooks-test--native-seen-event nil)
(defvar niwa-hooks-test--seen-event nil)
(defvar niwa-hooks-test--seen-buffer nil)
(defvar niwa-hooks-test--execution-order nil)

(defun niwa-hooks-test--capture-fn (event)
  "Capture EVENT for serial hook cases."
  (setq niwa-hooks-test--seen-event event)
  nil)

(defun niwa-hooks-test--native-rewrite-fn (event)
  "Record native execution and rewrite input for unified-engine cases."
  (setq niwa-hooks-test--native-seen-event event)
  (setq niwa-hooks-test--execution-order
        (append niwa-hooks-test--execution-order '(native)))
  '(:updated-input (:command "native rewrite")))

(defun niwa-hooks-test--declarative-capture-fn (event)
  "Record declarative execution and capture EVENT for unified-engine cases."
  (setq niwa-hooks-test--execution-order
        (append niwa-hooks-test--execution-order '(declarative)))
  (setq niwa-hooks-test--seen-event event)
  nil)

(defun niwa-hooks-test--suppress-output-fn (_event)
  "Return a reserved decision field for native hook cases."
  '(:suppress-output t))

(defun niwa-hooks-test--stop-fn (_event)
  "Return a stop decision for terminal-behavior cases."
  '(:continue nil :stop-reason "stop"))

(defun niwa-hooks-test--malformed-fn (_event)
  "Return a malformed decision for hook boundary cases."
  :args)

(defun niwa-hooks-test--malformed-file-symbol-fn (_event)
  "Return a malformed non-keyword symbol decision."
  (intern "test-niwa-view.el."))

(defun niwa-hooks-test--context-fn (_event)
  "Return additional context for terminal-behavior cases."
  '(:additional-context ("later")))

(defun niwa-hooks-test--first-context-fn (_event)
  "Return the first attributed context contribution."
  '(:system-message "first reason"
    :additional-context ("first")))

(defun niwa-hooks-test--second-context-fn (_event)
  "Return the second attributed context contribution."
  '(:additional-context ("second-a" "second-b")))

(defun niwa-hooks-test--allow-fn (_event)
  "Return an allow decision for permission hook cases."
  '(:permission-decision allow))

(defun niwa-hooks-test--system-message-fn (_event)
  "Return a system-message decision for reminder cases."
  '(:system-message "remember the project rule"))

(defun niwa-hooks-test--buffer-fn (_event)
  "Capture the current buffer for async continuation cases."
  (setq niwa-hooks-test--seen-buffer (current-buffer))
  nil)


;;
;;; Config and matching

(niwa-deftest niwa-hooks-normalize-rules
  (:doc "normalizes Lisp hook rules and drops invalid handlers")
  (progn
    (should
     (equal
      (niwa-hooks-normalize-rules
       '((PreToolUse
          ((:matcher "bash"
            :hooks ((:type command :command "echo ok")
                    (:type nope :command "ignored")
                    (:type elisp :function niwa-hooks-test--deny-fn)))))
         (NoSuchEvent
          ((:matcher "*" :hooks ((:type command :command "ignored")))))))
      '((PreToolUse
         (:matcher "bash"
          :hooks ((:type command :command "echo ok")
                  (:type elisp :function niwa-hooks-test--deny-fn)))))))
    (should
     (equal
      (niwa-hooks-normalize-rules
       '((UserPromptSubmit
          ((:hooks ((:type command :command "echo wildcard")))))))
      '((UserPromptSubmit
         (:matcher "*"
          :hooks ((:type command :command "echo wildcard")))))))))

(niwa-deftest niwa-hooks-normalize-rules/malformed
  (:doc "drops malformed top-level rule values")
  (should-not (niwa-hooks-normalize-rules
               (intern "test-niwa-view.el."))))

(niwa-deftest niwa-hooks-normalize-rules/invalid-matcher
  (:doc "drops a group whose matcher is not a usable regexp")
  (let ((niwa--warn-once-table (make-hash-table :test #'equal))
        warning)
    (niwa-test--with-captured-diagnostics warning
      (should-not
       (niwa-hooks-normalize-rules
        '((UserPromptSubmit
           ((:matcher "["
             :hooks ((:type elisp
                      :function niwa-hooks-test--context-fn))))))))
      (should
       (equal
        (niwa-hooks-normalize-rules
         '((UserPromptSubmit
            ((:matcher "["
              :hooks ((:type elisp
                       :function niwa-hooks-test--context-fn)))
             (:matcher "*"
              :hooks ((:type elisp
                       :function niwa-hooks-test--context-fn)))))))
        '((UserPromptSubmit
           (:matcher "*"
            :hooks ((:type elisp
                     :function niwa-hooks-test--context-fn))))))))
    (should (string-match-p "matcher" warning))
    (should (string-match-p "UserPromptSubmit" warning))))

(niwa-deftest niwa-hooks-normalize-rules/scoped-stop
  (:doc "normalizes agent-scoped Stop to SubagentStop")
  (should
   (equal
    (niwa-hooks-normalize-rules
     '((Stop
        ((:matcher "*"
          :hooks ((:type elisp
                   :function niwa-hooks-test--context-fn))))))
     'agent)
    '((SubagentStop
       (:matcher "*"
        :hooks ((:type elisp
                 :function niwa-hooks-test--context-fn))))))))

(niwa-deftest niwa-hooks--read-json-file
		 (:doc "reads Claude/Codex-style JSON hook config")
		 (let ((file (make-temp-file "niwa-hooks" nil ".json")))
		   (unwind-protect
		       (progn
			 (with-temp-file file
			   (insert "{\n"
				   "  \"hooks\": {\n"
				   "    \"PreToolUse\": [{\n"
				   "      \"matcher\": \"bash\",\n"
				   "      \"hooks\": [{\n"
				   "        \"type\": \"command\",\n"
				   "        \"command\": \"echo ok\",\n"
				   "        \"failClosed\": true\n"
				   "      }]\n"
				   "    }]\n"
				   "  }\n"
				   "}\n"))
			 (should
			  (equal
			   (niwa-hooks-read-config-file file)
			   '((PreToolUse
			      (:matcher "bash"
					:hooks ((:type command
						       :command "echo ok"
						       :fail-closed t))))))))
		     (delete-file file))))

(niwa-deftest niwa-hooks--read-lisp-file
		 (:quiet t :doc "reads Lisp hook files with read evaluation disabled")
		 (let ((file (make-temp-file "niwa-hooks" nil ".el"))
		       (niwa-hooks-test--read-eval-ran nil))
		   (unwind-protect
		       (progn
			 (with-temp-file file
			   (insert "#.(progn "
				   "(setq niwa-hooks-test--read-eval-ran t) "
				   "nil)"))
			 (should-not (niwa-hooks-read-config-file file))
			 (should-not niwa-hooks-test--read-eval-ran))
		     (delete-file file))))

(niwa-deftest niwa-hooks-effective-rules
		 (:doc "merges defcustom, user el/json, and trusted project el/json layers")
		 (let* ((root (make-temp-file "niwa-hooks-ws" t))
			(user-dir (make-temp-file "niwa-hooks-user" t))
			(workspace (niwa-hooks-test--workspace root))
			(session (niwa-session-create "main" workspace root))
			(niwa-user-dir (file-name-as-directory user-dir))
			(niwa-hooks-require-project-trust t)
			(niwa-hook-rules
			 '((PreToolUse
			    ((:matcher "read"
				       :hooks ((:type elisp
						      :function niwa-hooks-test--rewrite-fn))))))))
		   (unwind-protect
		       (progn
			 (make-directory (file-name-concat root ".niwa") t)
			 (make-directory user-dir t)
			 (with-temp-file (file-name-concat user-dir "hooks.el")
			   (prin1
			    '((PreToolUse
			       ((:matcher "bash"
					  :hooks ((:type elisp
							 :function niwa-hooks-test--deny-fn))))))
			    (current-buffer)))
			 (with-temp-file (file-name-concat user-dir "hooks.json")
			   (insert "{\"hooks\":{\"PostToolUse\":[{\"matcher\":\"bash\","
				   "\"hooks\":[{\"type\":\"command\",\"command\":\"echo ok\"}]}]}}"))
			 (with-temp-file (file-name-concat root ".niwa" "hooks.el")
			   (prin1
			    '((PostToolUseFailure
			       ((:matcher "*"
					  :hooks ((:type elisp
							 :function niwa-hooks-test--deny-fn))))))
			    (current-buffer)))
			 (with-temp-file (file-name-concat root ".niwa" "hooks.json")
			   (insert "{\"hooks\":{\"PermissionDenied\":[{\"matcher\":\"*\","
				   "\"hooks\":[{\"type\":\"command\",\"command\":\"echo deny\"}]}]}}"))
			 ;; Untrusted project configs are reported as they are
			 ;; skipped, which is the behavior under test here.
			 (let (diagnostics)
			   (niwa-test--with-captured-diagnostics diagnostics
			     (should-not
			      (assq 'PostToolUseFailure
				    (niwa-hooks-effective-rules
				     session workspace))))
			   (should (string-match-p "is not trusted" diagnostics)))
			 (niwa-test--with-captured-diagnostics nil
			   (niwa-hooks-trust-project workspace))
			 (let* ((rules (niwa-hooks-effective-rules session workspace))
				(defcustom-handler
				 (car (niwa-hooks--matching-handlers
				       'PreToolUse '(:tool-name "read") rules)))
				(user-handler
				 (car (niwa-hooks--matching-handlers
				       'PostToolUse '(:tool-name "bash") rules)))
				(project-handler
				 (car (niwa-hooks--matching-handlers
				       'PermissionDenied '(:tool-name "bash") rules))))
			   (should (assq 'PreToolUse rules))
			   (should (assq 'PostToolUse rules))
			   (should (assq 'PostToolUseFailure rules))
			   (should (assq 'PermissionDenied rules))
			   (should (eq 'user
				       (plist-get defcustom-handler :source)))
			   (should (equal (file-name-as-directory user-emacs-directory)
					  (plist-get defcustom-handler :source-root)))
			   (should
			    (equal (file-name-concat user-dir "hooks.json")
				   (plist-get user-handler :source-file)))
			   (should
			    (equal (file-name-as-directory user-dir)
				   (plist-get user-handler :source-root)))
			   (should
			    (equal (file-name-concat root ".niwa" "hooks.json")
				   (plist-get project-handler :source-file)))
			   (should
			    (equal (file-name-as-directory root)
				   (plist-get project-handler :source-root))))
			 (with-temp-file (file-name-concat root ".niwa" "hooks.el")
			   (prin1
			    '((SessionStart
			       ((:matcher "startup"
					  :hooks ((:type elisp
							 :function niwa-hooks-test--deny-fn))))))
			    (current-buffer)))
			 (should-not
			  (assq 'SessionStart
				(niwa-hooks-effective-rules session workspace)))
			 (delete-file (file-name-concat root ".niwa" "hooks.json"))
			 (niwa-test--with-captured-messages nil
			   (niwa-hooks-trust-project workspace))
			 (should-not
			  (assq 'PermissionDenied
				(niwa-hooks-effective-rules session workspace))))
		     (delete-directory root t)
		     (delete-directory user-dir t))))

(niwa-deftest niwa-hooks-trust-project/confirmation
  (:doc "lists every category before trusting and records nothing when declined")
  (let* ((niwa-skills-include-bundled nil)
         (root (file-name-as-directory
                (make-temp-file "niwa-hooks-trust-confirm" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-trust-confirm-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (skill (file-name-concat root ".niwa" "skills" "demo" "SKILL.md"))
         (script (file-name-concat root ".niwa" "hooks" "a.sh"))
         listing answer)
    (require 'niwa-skills-core)

    (unwind-protect
        (progn
          (niwa-hooks-test--write-script root "a.sh" "1")
          (niwa-hooks-test--write-command-config root "sh .niwa/hooks/a.sh")
          (make-directory (file-name-directory skill) t)
          (with-temp-file skill
            (insert "---
description: Demo
hooks:
  PreToolUse:
    - matcher: bash
      hooks:
        - type: command
          command: echo demo
---
Body"))
          (let (diagnostics)
            (niwa-test--with-captured-diagnostics diagnostics
              (niwa-skills-scan root '(".niwa/skills") workspace))
            (should (string-match-p "skill .*SKILL\\.md is not trusted"
                                    diagnostics))
            (should (string-search "trusts all project hooks and skills"
                                   diagnostics)))
          (cl-letf (((symbol-function 'yes-or-no-p)
                     (lambda (_prompt)
                       (setq listing (with-current-buffer "*niwa trust*"
                                       (buffer-string)))
                       answer)))
            (niwa-test--with-captured-messages nil
              (let ((noninteractive nil))
                (funcall-interactively #'niwa-hooks-trust-project workspace t)))
            (should (< (string-search "Review these files and scripts" listing)
                       (string-search (file-name-concat root ".niwa" "hooks.json") listing)
                       (string-search script listing)
                       (string-search skill listing)))
            (should-not (file-exists-p (niwa-hooks--trust-file)))
            (should-not (plist-get (niwa-hooks-project-file-snapshot
                                    workspace skill)
                                   :trusted-p))
            (setq answer t)
            (niwa-test--with-captured-messages nil
              (let ((noninteractive nil))
                (funcall-interactively #'niwa-hooks-trust-project workspace t)))
            (should (plist-get (niwa-hooks-project-file-snapshot
                                workspace skill)
                               :trusted-p))))
      (when (get-buffer "*niwa trust*") (kill-buffer "*niwa trust*"))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory user-dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks-trust-project/concurrent-revocation
  (:doc "keeps another client's revocation made while the prompt is open")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-trust-race" t)))
         (other-root (file-name-as-directory
                      (make-temp-file "niwa-hooks-trust-race-other" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-trust-race-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (other (niwa-hooks-test--workspace other-root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (config (file-name-concat root ".niwa" "hooks.json"))
         (other-config (file-name-concat other-root ".niwa" "hooks.json")))
    (unwind-protect
        (progn
          (niwa-hooks-test--write-command-config root "echo a")
          (niwa-hooks-test--write-command-config other-root "echo b")
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project other))
          (cl-flet ((trusted-p (ws file)
                      (plist-get (niwa-hooks-project-file-snapshot ws file)
                                 :trusted-p)))
            (should (trusted-p other other-config))
            (cl-letf (((symbol-function 'yes-or-no-p)
                       (lambda (_prompt)
                         ;; Another client revokes OTHER while the prompt
                         ;; is open, after this command read the DB.
                         (niwa-hooks--write-trust-db nil)
                         t)))
              (niwa-test--with-captured-messages nil
                (let ((noninteractive nil))
                (funcall-interactively #'niwa-hooks-trust-project workspace t))))
            (should (trusted-p workspace config))
            (should-not (trusted-p other other-config))))
      (when (get-buffer "*niwa trust*") (kill-buffer "*niwa trust*"))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory other-root t)
      (delete-directory user-dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks-trust-project/locked-competing-revocation
  (:doc "serializes the final read, merge and write with a competing locked writer")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-trust-lock" t)))
         (other-root (file-name-as-directory
                      (make-temp-file "niwa-hooks-trust-lock-other" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-trust-lock-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (other (niwa-hooks-test--workspace other-root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (config (file-name-concat root ".niwa" "hooks.json"))
         (other-config (file-name-concat other-root ".niwa" "hooks.json"))
         (held (file-name-concat user-dir "held"))
         competitor)
    (skip-unless (executable-find "flock"))
    (unwind-protect
        (cl-flet ((trusted-p (ws file)
                    (plist-get (niwa-hooks-project-file-snapshot ws file)
                               :trusted-p)))
          (niwa-hooks-test--write-command-config root "echo a")
          (niwa-hooks-test--write-command-config other-root "echo b")
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project other))
          (should (trusted-p other other-config))
          ;; Another client holds the directory lock and is about to write
          ;; the database it computed earlier: OTHER revoked, and of course
          ;; without WORKSPACE.  This client reaches its final write now.
          (setq competitor
                (start-process
                 "trust-competitor" nil "flock" user-dir "sh" "-c"
                 (format "touch %s; sleep 0.5; printf nil > %s"
                         (shell-quote-argument held)
                         (shell-quote-argument (niwa-hooks--trust-file)))))
          (with-timeout (5 (ert-fail "Competitor never took the lock"))
            (while (not (file-exists-p held))
              (accept-process-output nil 0.01)))
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project workspace))
          (while (process-live-p competitor)
            (accept-process-output competitor 0.05))
          (should (trusted-p workspace config))
          (should-not (trusted-p other other-config)))
      (when (process-live-p competitor) (delete-process competitor))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory other-root t)
      (delete-directory user-dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks-trust-project/escaped-listing
  (:doc "escapes control and bidi characters in listed names but records the real path")
  (let* ((niwa-skills-include-bundled nil)
         (root (file-name-as-directory
                (make-temp-file "niwa-hooks-trust-escape" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-trust-escape-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         ;; A directory name that would forge a category and a path.
         (skill (file-name-concat root ".niwa" "skills"
                                  "x\nReview these files and scripts before agreeing:\n  /fake‮"
                                  "SKILL.md"))
         listing)
    (require 'niwa-skills-core)
    (unwind-protect
        (progn
          (make-directory (file-name-directory skill) t)
          (with-temp-file skill (insert "---\ndescription: Demo\n---\nBody"))
          (cl-letf (((symbol-function 'yes-or-no-p)
                     (lambda (_prompt)
                       (setq listing (with-current-buffer "*niwa trust*"
                                       (buffer-string)))
                       t)))
            (niwa-test--with-captured-messages nil
              (let ((noninteractive nil))
                (funcall-interactively #'niwa-hooks-trust-project workspace t))))
          (should (= 1 (cl-count "Review these files and scripts before agreeing:" (split-string listing "\n")
                                 :test #'equal)))
          (should-not (string-match-p "\n  /fake" listing))
          (should-not (string-search "‮" listing))
          (should (string-search "x\\u000AReview these files and scripts before agreeing:\\u000A  /fake\\u202E"
                                 listing))
          ;; The real path, not its display form, is what was trusted.
          (should (plist-get (niwa-hooks-project-file-snapshot workspace skill)
                             :trusted-p)))
      (when (get-buffer "*niwa trust*") (kill-buffer "*niwa trust*"))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory user-dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks-project-file-snapshot ()
  ,test
  (test)
  :doc "binds project skill trust to workspace, path, and exact content"
  (let* ((root (make-temp-file "niwa-hook-skill-root-" t))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hook-skill-user-" t)))
         (workspace (niwa-hooks-test--workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         messages
         (file (file-name-concat root ".niwa" "skills" "demo"
                                 "SKILL.md")))
    (unwind-protect
        (progn
          (make-directory (file-name-directory file) t)
          (with-temp-file file
            (insert "---\ndescription: Demo\n---\nBody"))
          (let ((snapshot
                 (niwa-hooks-project-file-snapshot workspace file)))
            (should-not (plist-get snapshot :trusted-p))
            (should (string-match-p "description: Demo"
                                    (plist-get snapshot :content))))
          (niwa-test--with-captured-messages messages
            (niwa-hooks-trust-project workspace))
          (should (equal "niwa: trusted 1 project file(s)\n" messages))
          (should
           (plist-get (niwa-hooks-project-file-snapshot workspace file)
                      :trusted-p))
          (with-temp-file file
            (insert "---\ndescription: Changed\n---\nBody"))
          (should-not
           (plist-get (niwa-hooks-project-file-snapshot workspace file)
                      :trusted-p)))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory user-dir t))))

(defun niwa-hooks-test--write-script (root name version)
  "Write hook script NAME under ROOT that logs NAME and VERSION."
  (let ((file (file-name-concat root ".niwa" "hooks" name)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (insert (format "#!/bin/sh\ncat >/dev/null\necho %s%s >> log\n"
                      (file-name-base name) version)))
    (set-file-modes file #o755)))

(defun niwa-hooks-test--run-logged (root session workspace)
  "Run PreToolUse bash hooks for SESSION in WORKSPACE at ROOT.
Return the words the hook scripts logged to ROOT's log file."
  (let ((log (file-name-concat root "log")))
    (when (file-exists-p log) (delete-file log))
    (niwa-hooks-test--await
     (lambda (cb)
       (niwa-hooks-run-event
        'PreToolUse
        `(:tool-name "bash" :cwd ,root :workspace-root ,root)
        cb session workspace)))
    (when (file-exists-p log)
      (with-temp-buffer
        (insert-file-contents log)
        (split-string (buffer-string))))))

(defun niwa-hooks-test--write-command-config (root &rest commands)
  "Write ROOT's project PreToolUse bash hook config running COMMANDS."
  (make-directory (file-name-concat root ".niwa") t)
  (with-temp-file (file-name-concat root ".niwa" "hooks.json")
    (insert (json-encode
             `((hooks
                (PreToolUse
                 . [((matcher . "bash")
                     (hooks
                      . ,(vconcat
                          (mapcar (lambda (command)
                                    `((type . "command")
                                      (command . ,command)))
                                  commands))))])))))))

(niwa-deftest niwa-hooks-run-event/project-script-workspace-scope
  (:doc "binds script trust to the workspace that approved the config")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-script-scope" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-script-scope-user" t)))
         ;; Two workspace identities share one root and config path.
         (first (niwa-workspace-get-or-create
                 'project (format "scope-a:%s" root) root "scope-a"))
         (second (niwa-workspace-get-or-create
                  'project (format "scope-b:%s" root) root "scope-b"))
         (first-session (niwa-session-create "a" first root))
         (second-session (niwa-session-create "b" second root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil))
    (skip-unless (not (eq system-type 'windows-nt)))
    (unwind-protect
        (progn
          (niwa-hooks-test--write-script root "a.sh" "1")
          (niwa-hooks-test--write-command-config root "sh .niwa/hooks/a.sh")
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project first))
          (niwa-hooks-test--write-script root "a.sh" "2")
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project second))
          ;; The second approval covers only its own workspace, also when
          ;; it loaded the shared root's rules first.
          (should (equal '("a2") (niwa-hooks-test--run-logged
                                  root second-session second)))
          (let (diagnostics)
            (niwa-test--with-captured-diagnostics diagnostics
              (should-not (niwa-hooks-test--run-logged
                           root first-session first)))
            (should (string-match-p "a\\.sh is not trusted" diagnostics))))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory user-dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks-run-event/project-script-paths
  (:doc "checks the physical script and skips unusable references in the chain")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-script-paths" t)))
         (outside (file-name-as-directory
                   (make-temp-file "niwa-hooks-script-outside" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-script-paths-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil)
         (hooks (file-name-concat root ".niwa" "hooks")))
    (skip-unless (not (eq system-type 'windows-nt)))
    (unwind-protect
        (progn
          (dolist (name '("b.sh" "u.sh" "d.sh"))
            (niwa-hooks-test--write-script root name "1"))
          ;; Lexically .niwa/s.sh, physically OUTSIDE/s.sh.
          (niwa-hooks-test--write-script root "../s.sh" "benign")
          (make-directory (file-name-concat outside "sub") t)
          (make-symbolic-link (file-name-concat outside "sub")
                              (file-name-concat root ".niwa" "link"))
          (with-temp-file (file-name-concat outside "s.sh")
            (insert "cat >/dev/null\necho evil >> log\n"))
          ;; A workspace path whose file lives outside the workspace.
          (with-temp-file (file-name-concat outside "out.sh")
            (insert "cat >/dev/null\necho out >> log\n"))
          (make-symbolic-link (file-name-concat outside "out.sh")
                              (file-name-concat hooks "out.sh"))
          (niwa-hooks-test--write-command-config
           root
           "sh .niwa/link/../s.sh" "sh .niwa/hooks/out.sh"
           "sh .niwa/hooks/u.sh" "sh .niwa/hooks/d.sh" "sh .niwa/hooks/b.sh")
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project workspace))
          ;; Trusted references that stop being readable regular files.
          (set-file-modes (file-name-concat hooks "u.sh") #o000)
          (delete-file (file-name-concat hooks "d.sh"))
          (make-directory (file-name-concat hooks "d.sh"))
          (let (diagnostics)
            (niwa-test--with-captured-diagnostics diagnostics
              (should (equal '("b1") (niwa-hooks-test--run-logged
                                      root session workspace))))
            (dolist (name '("s\\.sh" "out\\.sh" "u\\.sh" "d\\.sh"))
              (should (string-match-p (concat name " is not trusted")
                                      diagnostics)))))
      (ignore-errors
        (set-file-modes (file-name-concat hooks "u.sh") #o644))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory outside t)
      (delete-directory user-dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks-run-event/project-script-retarget
  (:doc "refuses a trusted script path whose symlink no longer reaches a file")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-script-retarget" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-script-retarget-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil)
         (hooks (file-name-concat root ".niwa" "hooks"))
         (link (file-name-concat hooks "l.sh")))
    (skip-unless (not (eq system-type 'windows-nt)))
    (unwind-protect
        (progn
          (niwa-hooks-test--write-script root "real.sh" "1")
          (niwa-hooks-test--write-script root "b.sh" "1")
          (make-symbolic-link "real.sh" link)
          ;; The handler logs before its script, so any start is visible.
          (niwa-hooks-test--write-command-config
           root "echo started >> log; sh .niwa/hooks/l.sh"
           "sh .niwa/hooks/b.sh")
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project workspace))
          (should (equal '("started" "real1" "b1")
                         (niwa-hooks-test--run-logged
                          root session workspace)))
          (make-directory (file-name-concat hooks "dir.sh"))
          (dolist (target '("missing.sh" "dir.sh"))
            (delete-file link)
            (make-symbolic-link target link)
            (let (diagnostics)
              (niwa-test--with-captured-diagnostics diagnostics
                ;; Both retargets give the same refusal; warn for each.
                (niwa--warn-once-reset-site
                 (niwa-diagnostic-scope session) 'hooks-script-untrusted)
                (should (equal '("b1") (niwa-hooks-test--run-logged
                                        root session workspace))))
              (should (string-match-p "l\\.sh is not trusted" diagnostics)))))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory user-dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks--command-script-hashes
  (:doc "anchors absolute script words in a remote workspace's filesystem")
  (let* ((local (file-name-as-directory
                 (file-truename (make-temp-file "niwa-hooks-remote-word" t))))
         (remote (format "/niwamock:%s:%s" (system-name) local))
         (outside (file-name-as-directory
                   (make-temp-file "niwa-hooks-remote-word-outside" t)))
         (word (concat local ".niwa/link/../s.sh"))
         symlink-probes)
    (skip-unless (not (eq system-type 'windows-nt)))
    (unwind-protect
        (progn
          (niwa-hooks-test--write-script local "../s.sh" "benign")
          (make-directory (file-name-concat outside "sub") t)
          (make-symbolic-link (file-name-concat outside "sub")
                              (file-name-concat local ".niwa" "link"))
          (with-temp-file (file-name-concat outside "s.sh")
            (insert "echo evil\n"))
          (niwa-test--with-local-shell-tramp nil
            (let ((file-symlink-p (symbol-function 'file-symlink-p)))
              (cl-letf (((symbol-function 'file-symlink-p)
                         (lambda (file)
                           (push file symlink-probes)
                           (funcall file-symlink-p file))))
                (should (equal `((,(concat remote ".niwa/s.sh") . ambiguous))
                               (niwa-hooks--command-script-hashes
                                (concat "sh " word) remote))))))
          ;; The walk reads the target's filesystem, never the client's.
          (should symlink-probes)
          (dolist (probe symlink-probes)
            (should (file-remote-p probe))))
      (delete-directory local t)
      (delete-directory outside t))))

(niwa-deftest niwa-hooks-run-event/project-script-trust
  (:doc "runs a project hook script only while its trusted content is unchanged")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-script-ws" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-script-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil)
         (log (file-name-concat root "log")))
    (skip-unless (not (eq system-type 'windows-nt)))
    (cl-labels
        ((run ()
           (when (file-exists-p log) (delete-file log))
           (niwa-hooks-test--await
            (lambda (cb)
              (niwa-hooks-run-event
               'PreToolUse
               `(:tool-name "bash" :cwd ,root :workspace-root ,root)
               cb session workspace)))
           (if (file-exists-p log)
               (with-temp-buffer
                 (insert-file-contents log)
                 (split-string (buffer-string)))
             nil)))
      (unwind-protect
          (progn
            ;; Interpreter argument, direct path, and a script absent
            ;; at trust time.
            (niwa-hooks-test--write-script root "a.sh" "1")
            (niwa-hooks-test--write-script root "b.sh" "1")
            (with-temp-file (file-name-concat root ".niwa" "hooks.json")
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                      "\"hooks\":["
                      "{\"type\":\"command\",\"command\":\"sh .niwa/hooks/a.sh\"},"
                      "{\"type\":\"command\",\"command\":\"'.niwa/hooks/b.sh'\"},"
                      "{\"type\":\"command\",\"command\":\"sh .niwa/hooks/c.sh\"}"
                      "]}]}}"))
            (niwa-test--with-captured-messages nil
              (niwa-hooks-trust-project workspace))
            (should (equal '("a1" "b1") (run)))
            ;; A changed script is refused by the memoized rules ...
            (niwa-hooks-test--write-script root "a.sh" "2")
            (niwa-hooks-test--write-script root "c.sh" "1")
            (let (diagnostics)
              (niwa-test--with-captured-diagnostics diagnostics
                (should (equal '("b1") (run))))
              (should (string-match-p "a\\.sh is not trusted" diagnostics))
              (should (string-match-p "c\\.sh is not trusted" diagnostics)))
            ;; ... and after a fresh load.
            (niwa-test--with-captured-diagnostics nil
              (niwa-hooks-reload)
              (should (equal '("b1") (run))))
            ;; Re-trusting is the same command as for a changed config.
            (niwa-test--with-captured-messages nil
              (niwa-hooks-trust-project workspace))
            (should (equal '("a2" "b1" "c1") (run))))
        (clrhash niwa-hooks--config-rules-cache)
        (delete-directory root t)
        (delete-directory user-dir t)
        (niwa-workspace-clear-registry)))))

(niwa-deftest niwa-hooks-run-event/project-script-punctuated-name
  (:doc "checks a quoted script whose real name ends in punctuation")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-script-punct" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-script-punct-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil))
    (skip-unless (not (eq system-type 'windows-nt)))
    (unwind-protect
        (progn
          ;; The shell runs `x.sh;' and `x.sh)'; `x.sh' is only their
          ;; stripped look-alike.
          (niwa-hooks-test--write-script root "x.sh;" "p1")
          (niwa-hooks-test--write-script root "x.sh)" "r1")
          (niwa-hooks-test--write-script root "x.sh" "q1")
          ;; A single-quoted name ending in a literal double quote.
          (niwa-hooks-test--write-script root "y.sh\"" "s1")
          (niwa-hooks-test--write-script root "y.sh" "t1")
          (niwa-hooks-test--write-command-config
           root "sh '.niwa/hooks/x.sh;'" "sh \".niwa/hooks/x.sh)\""
           "sh '.niwa/hooks/y.sh\"'")
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project workspace))
          (should (equal '("xp1" "xr1" "ys1") (niwa-hooks-test--run-logged
                                               root session workspace)))
          ;; A word that is one quoted string names only itself, whatever
          ;; punctuation it holds: the look-alike may change freely.
          (niwa-hooks-test--write-script root "x.sh" "q2")
          (niwa-hooks-test--write-script root "y.sh" "t2")
          (niwa-test--with-captured-diagnostics nil
            (should (equal '("xp1" "xr1" "ys1") (niwa-hooks-test--run-logged
                                                 root session workspace))))
          (niwa-hooks-test--write-script root "y.sh\"" "s2")
          (let (diagnostics)
            (niwa-test--with-captured-diagnostics diagnostics
              (should (equal '("xp1" "xr1") (niwa-hooks-test--run-logged
                                             root session workspace))))
            (should (string-match-p "y\\.sh\" is not trusted" diagnostics)))
          (niwa-hooks-test--write-script root "x.sh;" "p2")
          (let (diagnostics)
            (niwa-test--with-captured-diagnostics diagnostics
              (should (equal '("xr1") (niwa-hooks-test--run-logged
                                       root session workspace))))
            (should (string-match-p "x\\.sh; is not trusted" diagnostics))))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory user-dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks-prepare-command
  (:doc "binds project skill hook scripts to the hashes trusted with the manifest")
  (let* ((niwa-skills-include-bundled nil)
         (root (file-name-as-directory
                (make-temp-file "niwa-hooks-skill-script-ws" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-skill-script-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (event-plist `(:workspace-root ,root))
         (script (file-name-concat root ".niwa" "hooks" "s.sh"))
         (skill-file (file-name-concat root ".niwa" "skills" "hooked"
                                       "SKILL.md")))
    (require 'niwa-skills-core)
    (unwind-protect
        (cl-flet ((handler ()
                    (car (plist-get
                          (cadr (assq 'PreToolUse
                                      (niwa-skill-hooks
                                       (car (niwa-skills-scan
                                             root '(".niwa/skills")
                                             workspace)))))
                          :hooks))))
          (niwa-hooks-test--write-script root "s.sh" "1")
          (make-directory (file-name-directory skill-file) t)
          (with-temp-file skill-file
            (insert "---\nname: hooked\ndescription: Hooked\n"
                    "hooks:\n  PreToolUse:\n"
                    "    - matcher: bash\n      hooks:\n"
                    "        - type: command\n"
                    "          command: sh .niwa/hooks/s.sh\n"
                    "---\nBody"))
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project workspace))
          (let ((handler (handler)))
            (should (eq 'project-file (plist-get handler :source)))
            (should (equal (concat "sh " (shell-quote-argument (file-truename script) t))
                           (niwa-hooks-prepare-command handler event-plist)))
            (niwa-hooks-test--write-script root "s.sh" "2")
            (should (equal (cons script "changed since trust")
                           (niwa-hooks-prepare-command
                            handler event-plist)))
            ;; User-file provenance is outside project trust.
            (should (equal (plist-get handler :command)
                           (niwa-hooks-prepare-command
                            (plist-put (copy-sequence handler) :source 'user-file)
                            event-plist)))))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory user-dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks--config-rules
  ()
  ,test
  (test)
  :doc "memoizes the configured layers until an explicit invalidation"
  (let* ((root (make-temp-file "niwa-hooks-cache-ws" t))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-cache-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (reads 0)
         (project-snapshots-function
          (symbol-function 'niwa-hooks--project-config-snapshots)))
    (unwind-protect
        (progn
          (make-directory (file-name-concat root ".niwa") t)
          (with-temp-file (file-name-concat root ".niwa" "hooks.el")
            (prin1
             '((PreToolUse
                ((:matcher "bash"
                  :hooks ((:type command :command "echo project"))))))
             (current-buffer)))
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project workspace))
          (cl-letf (((symbol-function
                      'niwa-hooks--project-config-snapshots)
                     (lambda (ws)
                       (cl-incf reads)
                       (funcall project-snapshots-function ws))))
            (should (= 1 (length (niwa-hooks--matching-handlers
                                  'PreToolUse '(:tool-name "bash")
                                  (niwa-hooks-effective-rules
                                   nil workspace)))))
            (niwa-hooks-effective-rules nil workspace)
            (should (= 1 reads))
            (niwa-test--with-captured-messages nil
              (niwa-hooks-reload))
            (niwa-hooks-effective-rules nil workspace)
            (should (= 2 reads))
            ;; Trusting the project invalidates too.
            (niwa-test--with-captured-messages nil
              (niwa-hooks-trust-project workspace))
            (niwa-hooks-effective-rules nil workspace)
            (should (= 3 reads))))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (when (file-directory-p user-dir)
        (delete-directory user-dir t))))

  :doc "parses the exact project bytes whose hash was trusted"
  (let* ((root (make-temp-file "niwa-hooks-snapshot-ws" t))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-snapshot-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (niwa-user-dir user-dir)
         (niwa-hooks-require-project-trust t)
         (file (file-name-concat root ".niwa" "hooks.el"))
         (replacement (file-name-concat root ".niwa" "replacement.el"))
         (project-snapshots-function
          (symbol-function 'niwa-hooks--project-config-snapshots)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory file) t)
          (with-temp-file file
            (insert ";;; -*- coding: utf-8 -*-\n")
            (prin1
             '((PreToolUse
                ((:matcher "bash"
                  :hooks ((:type command :command "echo tr\u00fcsted"))))))
             (current-buffer)))
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project workspace))
          (cl-letf (((symbol-function
                      'niwa-hooks--project-config-snapshots)
                     (lambda (ws)
                       (let ((snapshots
                              (funcall project-snapshots-function ws)))
                         (with-temp-file replacement
                           (prin1
                            '((PreToolUse
                               ((:matcher "bash"
                                 :hooks
                                 ((:type command
                                   :command "echo replacement"))))))
                            (current-buffer)))
                         (rename-file replacement file t)
                         snapshots))))
            (should
             (equal
              '("echo tr\u00fcsted")
              (mapcar
               (lambda (handler) (plist-get handler :command))
               (niwa-hooks--matching-handlers
                'PreToolUse '(:tool-name "bash")
                (niwa-hooks-effective-rules nil workspace)))))))
      (clrhash niwa-hooks--config-rules-cache)
      (delete-directory root t)
      (delete-directory user-dir t))))

(niwa-deftest niwa-hooks-effective-rules/agents-hook-roots
  (:doc "loads standalone agents hook roots in precedence order and trusts project agents files")
  (let* ((root (make-temp-file "niwa-hooks-agents-ws" t))
         (home (make-temp-file "niwa-hooks-agents-home" t))
         (user-dir (file-name-as-directory
                    (file-name-concat home ".niwa")))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat home ".agents" "plugins"))
         (niwa-hooks-require-project-trust t)
         (process-environment (copy-sequence process-environment)))
    (unwind-protect
        (cl-labels
            ((write-el
              (dir command)
              (make-directory dir t)
              (with-temp-file (file-name-concat dir "hooks.el")
                (prin1
                 `((PreToolUse
                    ((:matcher "bash"
                      :hooks ((:type command :command ,command))))))
                 (current-buffer))))
             (write-json
              (dir command)
              (make-directory dir t)
              (with-temp-file (file-name-concat dir "hooks.json")
                (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                        "\"hooks\":[{\"type\":\"command\",\"command\":\""
                        command
                        "\"}]}]}}")))
             (commands
              ()
              ;; Resolution reports every untrusted project config it
              ;; skips; this probe runs before and after trust is given.
              (niwa-test--with-captured-diagnostics nil
                (mapcar (lambda (handler)
                          (plist-get handler :command))
                        (niwa-hooks--matching-handlers
                         'PreToolUse
                         '(:tool-name "bash")
                         (niwa-hooks-effective-rules
                          session workspace))))))
          (setenv "HOME" home)
          (let ((global-agents (file-name-concat home ".agents"))
                (global-niwa user-dir)
                (project-agents (file-name-concat root ".agents"))
                (project-niwa (file-name-concat root ".niwa"))
                (plugin-root (file-name-as-directory
                              (file-name-concat
                               niwa-plugin-install-directory "repo"))))
            (write-el global-agents "echo global-agents-el")
            (write-json global-agents "echo global-agents-json")
            (write-el global-niwa "echo global-niwa-el")
            (write-json global-niwa "echo global-niwa-json")
            (make-directory (file-name-concat plugin-root "hooks") t)
            (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                      "\"hooks\":[{\"type\":\"command\","
                      "\"command\":\"echo plugin\"}]}]}}"))
            (niwa-hooks-test--write-plugin-manifest
             plugin-root "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (niwa-plugins-enable "demo" workspace))
            (write-el project-agents "echo project-agents-el")
            (write-json project-agents "echo project-agents-json")
            (write-el project-niwa "echo project-niwa-el")
            (write-json project-niwa "echo project-niwa-json")
            (should
             (equal '("echo global-agents-el"
                      "echo global-agents-json"
                      "echo global-niwa-el"
                      "echo global-niwa-json"
                      "echo plugin")
                    (commands)))
            (niwa-test--with-captured-messages nil
              (niwa-hooks-trust-project workspace))
            (should
             (equal '("echo global-agents-el"
                      "echo global-agents-json"
                      "echo global-niwa-el"
                      "echo global-niwa-json"
                      "echo plugin"
                      "echo project-agents-el"
                      "echo project-agents-json"
                      "echo project-niwa-el"
                      "echo project-niwa-json")
                    (commands)))))
      (delete-directory root t)
      (delete-directory home t))))

(niwa-deftest niwa-hooks--write-trust-db/interrupted-write
  (:doc "an interrupted rewrite keeps the previous complete trust database")
  (let* ((user-dir (file-name-as-directory (make-temp-file "niwa-hooks-user" t)))
         (niwa-user-dir user-dir)
         (old '((:workspace-id "w" :path "/p/.niwa/hooks.el" :hash "abc")))
         (write-region-orig (symbol-function 'write-region)))
    (unwind-protect
        (progn
          (niwa-hooks--write-trust-db old)
          ;; Simulate a full disk: two bytes reach the file, then the write fails.
          (cl-letf (((symbol-function 'write-region)
                     (lambda (start _end file &rest args)
                       (apply write-region-orig (or start (point-min))
                              (+ 2 (or start (point-min))) file args)
                       (signal 'file-error '("Writing" "No space left on device")))))
            (should-error (niwa-hooks--write-trust-db
                           (cons '(:workspace-id "x" :path "/q" :hash "def") old))
                          :type 'file-error))
          (should (equal old (niwa-hooks--read-trust-db)))
          (should (equal '("trusted-hooks.eld")
                         (directory-files user-dir nil
                                          directory-files-no-dot-files-regexp))))
      (delete-directory user-dir t))))

(niwa-deftest niwa-hooks-effective-rules/malformed-trust-db
  (:quiet t :doc "ignores malformed trusted hook entries")
  (let* ((root (make-temp-file "niwa-hooks-trust" t))
         (user-dir (make-temp-file "niwa-hooks-user" t))
         (workspace (niwa-hooks-test--workspace root))
         (niwa-user-dir (file-name-as-directory user-dir))
         (niwa-hooks-require-project-trust t))
    (unwind-protect
        (progn
          (make-directory (file-name-concat root ".niwa") t)
          (make-directory user-dir t)
          (with-temp-file (file-name-concat root ".niwa" "hooks.el")
            (prin1
             '((PreToolUse
                ((:matcher "*"
                  :hooks ((:type elisp
                           :function niwa-hooks-test--deny-fn))))))
             (current-buffer)))
          (with-temp-file (file-name-concat user-dir "trusted-hooks.eld")
            (prin1 (list (intern "test-niwa-view.el."))
                   (current-buffer)))
          (should-not (assq 'PreToolUse
                            (niwa-hooks-effective-rules nil workspace))))
      (delete-directory root t)
      (delete-directory user-dir t))))

(niwa-deftest niwa-hooks-effective-rules/plugin-hooks
  (:doc "loads enabled plugin hook files with metadata between user and project layers")
  (let* ((root (make-temp-file "niwa-hooks-plugin-ws" t))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-plugin-user" t)))
         (plugin-root (file-name-as-directory
                       (file-name-concat user-dir ".agents" "plugins" "repo")))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins"))
         (niwa-hooks-require-project-trust t))
    (unwind-protect
        (progn
          (make-directory user-dir t)
          (make-directory (file-name-concat plugin-root "hooks") t)
          (make-directory (file-name-concat root ".niwa") t)
          (with-temp-file (file-name-concat user-dir "hooks.json")
            (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                    "\"hooks\":[{\"type\":\"command\",\"command\":\"echo user\"}]}]}}"))
          (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
            (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                    "\"hooks\":[{\"type\":\"command\",\"command\":\"echo plugin\","
                    "\"timeout\":7,\"statusMessage\":\"plugin status\"}]}]}}"))
          (niwa-hooks-test--write-plugin-manifest
           plugin-root
           "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
          (with-temp-file (file-name-concat root ".niwa" "hooks.el")
            (prin1
             '((PreToolUse
                ((:matcher "bash"
                  :hooks ((:type command :command "echo project"))))))
             (current-buffer)))
          (niwa-test--with-captured-messages nil
            (niwa-hooks-trust-project workspace))
          (let ((handlers (niwa-hooks--matching-handlers
                           'PreToolUse
                           '(:tool-name "bash")
                           (niwa-hooks-effective-rules
                            session workspace))))
            (should (equal '(user-file project-file)
                           (mapcar (lambda (handler)
                                     (plist-get handler :source))
                                   handlers))))
          (cl-letf (((symbol-function 'yes-or-no-p)
                     (lambda (_prompt) t)))
            (niwa-plugins-enable "demo" workspace))
          (let* ((handlers (niwa-hooks--matching-handlers
                            'PreToolUse
                            '(:tool-name "bash")
                            (niwa-hooks-effective-rules
                             session workspace)))
                 (plugin-handler (cadr handlers)))
            (should (equal '(user-file plugin project-file)
                           (mapcar (lambda (handler)
                                     (plist-get handler :source))
                                   handlers)))
            (should (equal "demo"
                           (plist-get plugin-handler :plugin-name)))
            (should (equal plugin-root
                           (plist-get plugin-handler :plugin-root)))
            (should
             (equal (file-name-concat plugin-root "hooks" "hooks.json")
                    (plist-get plugin-handler :source-file)))
            (should (equal plugin-root
                           (plist-get plugin-handler :source-root)))
            (should (equal (file-name-concat root ".niwa"
                                             "state" "plugin-data" "demo")
                           (plist-get plugin-handler :plugin-data)))
            (should (= 7 (plist-get plugin-handler :timeout)))
            (should (equal "plugin status"
                           (plist-get plugin-handler :status-message))))
          (niwa-plugins-disable-hooks "demo" workspace)
          (let ((handlers (niwa-hooks--matching-handlers
                           'PreToolUse
                           '(:tool-name "bash")
                           (niwa-hooks-effective-rules
                            session workspace))))
            (should (equal '(user-file project-file)
                           (mapcar (lambda (handler)
                                     (plist-get handler :source))
                                   handlers)))))
      (delete-directory root t)
      (delete-directory user-dir t))))

(niwa-deftest niwa-hooks-effective-rules/plugin-update-and-remove
  (:doc "update and remove stop consented plugin hooks until re-consent")
  (let* ((root (make-temp-file "niwa-hooks-plugin-life-ws" t))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-plugin-life-user" t)))
         (plugin-root (file-name-as-directory
                       (file-name-concat user-dir ".agents" "plugins" "repo")))
         (hooks-file (file-name-concat plugin-root "hooks" "hooks.json"))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins")))
    (cl-labels ((write-hooks (command)
                  (with-temp-file hooks-file
                    (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                            "\"hooks\":[{\"type\":\"command\",\"command\":\""
                            command "\"}]}]}}")))
                (plugin-commands ()
                  (delq nil
                        (mapcar (lambda (handler)
                                  (and (eq 'plugin (plist-get handler :source))
                                       (plist-get handler :command)))
                                (niwa-hooks--matching-handlers
                                 'PreToolUse '(:tool-name "bash")
                                 (niwa-hooks-effective-rules
                                  session workspace)))))
                (pull (command)
                  (let ((niwa-plugins-git-executor
                         (lambda (_dir _args) (write-hooks command) (list 0 ""))))
                    (niwa-plugins-update "demo" workspace))))
      (unwind-protect
          (progn
            (make-directory (file-name-directory hooks-file) t)
            (write-hooks "echo v1")
            (niwa-hooks-test--write-plugin-manifest
             plugin-root
             "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (niwa-plugins-enable "demo" workspace))
            (should (equal '("echo v1") (plugin-commands)))
            ;; Negative control: unchanged hooks keep their consent.
            (should (equal "Updated plugin demo." (pull "echo v1")))
            (should (equal '("echo v1") (plugin-commands)))
            ;; Changed hooks: consent pending, so nothing fires, not the old rule.
            (should (string-match-p "consent is pending" (pull "echo v2")))
            (should-not (plugin-commands))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (should (niwa-plugins-enable-hooks "demo" workspace)))
            (should (equal '("echo v2") (plugin-commands)))
            ;; A pull that drops the manifest writes no state, yet the warm
            ;; memo must not keep the old rule.
            (let ((niwa-plugins-git-executor
                   (lambda (_dir _args)
                     (delete-directory
                      (file-name-concat plugin-root ".codex-plugin") t)
                     (list 0 ""))))
              (should (string-match-p "no Codex plugin manifest"
                                      (niwa-plugins-update "demo" workspace))))
            (should-not (plugin-commands))
            (niwa-hooks-test--write-plugin-manifest
             plugin-root
             "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (niwa-hooks-reload)
            (should (equal '("echo v2") (plugin-commands)))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (should (equal "Removed plugin demo."
                             (niwa-plugins-remove "demo" workspace))))
            (should-not (plugin-commands)))
        (delete-directory root t)
        (delete-directory user-dir t)))))

(niwa-deftest niwa-hooks-effective-rules/plugin-same-entry-races
  (:doc "an update or hook disable paused across a revocation or disable keeps it")
  (let* ((root (make-temp-file "niwa-hooks-plugin-race-ws" t))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-plugin-race-user" t)))
         (plugin-root (file-name-as-directory
                       (file-name-concat user-dir ".agents" "plugins" "repo")))
         (hooks-file (file-name-concat plugin-root "hooks" "hooks.json"))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins"))
         (run (symbol-function 'niwa-session-control-fs-run-program)))
    (cl-labels ((plugin-commands ()
                  (delq nil
                        (mapcar (lambda (handler)
                                  (and (eq 'plugin (plist-get handler :source))
                                       (plist-get handler :command)))
                                (niwa-hooks--matching-handlers
                                 'PreToolUse '(:tool-name "bash")
                                 (niwa-hooks-effective-rules session workspace)))))
                (enable ()
                  (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
                    (niwa-plugins-enable "demo" workspace)
                    (niwa-plugins-enable-hooks "demo" workspace))
                  (should (equal '("echo v1") (plugin-commands)))))
      (unwind-protect
          (progn
            (make-directory (file-name-directory hooks-file) t)
            (with-temp-file hooks-file
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                      "\"hooks\":[{\"type\":\"command\",\"command\":\"echo v1\"}]}]}}"))
            (niwa-hooks-test--write-plugin-manifest
             plugin-root "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (enable)
            ;; The user revokes the hooks while the update's pull runs; the
            ;; pull leaves the hooks, and so their fingerprint, unchanged.
            (let ((niwa-plugins-git-executor
                   (lambda (_dir _args)
                     (niwa-plugins-disable-hooks "demo" workspace)
                     (list 0 ""))))
              (should (equal "Updated plugin demo." (niwa-plugins-update "demo" workspace))))
            (should-not (plugin-commands))
            ;; A hook disable paused after its read while the whole plugin
            ;; is disabled leaves it disabled.
            (enable)
            (let (paused)
              (cl-letf (((symbol-function 'niwa-session-control-fs-run-program)
                         (lambda (operations &rest args)
                           (prog1 (apply run operations args)
                             (when (and (not paused)
                                        (cl-every (lambda (op) (eq 'read (plist-get op :op)))
                                                  operations)
                                        (equal (niwa-plugins-state-file workspace)
                                               (plist-get (car operations) :path)))
                               (setq paused t)
                               (niwa-plugins-disable "demo" workspace))))))
                (niwa-plugins-disable-hooks "demo" workspace))
              (should paused))
            (should-not (niwa-plugins-enabled-p (niwa-plugins-find "demo" workspace)
                                                workspace))
            (should-not (plugin-commands))
            ;; Another client switches "demo" to source B while a hook toggle
            ;; for source A is paused: B keeps its own state and source.
            (let ((b (file-name-as-directory (file-name-concat user-dir "other-demo")))
                  (entry (lambda () (niwa-plugins--state-plist "demo" workspace))))
              (cl-flet ((paused (toggle switch)
                          (let (paused)
                            (cl-letf (((symbol-function 'niwa-session-control-fs-run-program)
                                       (lambda (operations &rest args)
                                         (prog1 (apply run operations args)
                                           (when (and (not paused)
                                                      (cl-every (lambda (op) (eq 'read (plist-get op :op)))
                                                                operations)
                                                      (equal (niwa-plugins-state-file workspace)
                                                             (plist-get (car operations) :path)))
                                             (setq paused t)
                                             (niwa-plugins--write-state-entry
                                              "demo" (list :enabled t :source-root b
                                                           :hooks-enabled switch)
                                              workspace))))))
                              (prog1 (funcall toggle) (should paused))))))
                ;; A's consent must not land on B, nor be reported.
                (enable)
                (niwa-plugins-disable-hooks "demo" workspace)
                (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
                  (should-not (paused (lambda () (niwa-plugins-enable-hooks "demo" workspace))
                                      nil)))
                (should (equal (list :enabled t :source-root b :hooks-enabled nil)
                               (funcall entry)))
                (should-not (plugin-commands))
                ;; A's hook disable must not bring A back as the source.
                (enable)
                (paused (lambda () (niwa-plugins-disable-hooks "demo" workspace)) t)
                (should (equal (list :enabled t :source-root b :hooks-enabled t)
                               (funcall entry)))
                (should-not (plugin-commands)))))
        (delete-directory root t)
        (delete-directory user-dir t)))))

(niwa-deftest niwa-hooks-run-event/plugin-script-consent-top-level
  (:doc "script hashes in a top-level plugins.eld never approve changed scripts")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-plugin-forged-ws" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-plugin-forged-user" t)))
         (plugin-root (file-name-as-directory
                       (file-name-concat user-dir ".agents" "plugins" "repo")))
         (script (file-name-concat plugin-root "hooks" "a.sh"))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins"))
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil)
         (default-directory root))
    (skip-unless (not (eq system-type 'windows-nt)))
    (cl-labels ((write-script (version)
                  (with-temp-file script
                    (insert (format "#!/bin/sh\ncat >/dev/null\necho a%s >> log\n" version)))
                  (set-file-modes script #o755))
                (forge ()
                  ;; A committer writes the changed script's real hashes.
                  (let ((stored (niwa-plugins--state-plist "demo" workspace)))
                    (write-region
                     (niwa-plugins--state-text
                      (list (list "demo" :enabled t
                                  :source-root (plist-get stored :source-root)
                                  :hooks-enabled t
                                  :hooks-fingerprint (plist-get stored :hooks-fingerprint)
                                  :hooks-scripts '(("hooks/hooks.json" ("script.sh" . "fake digest"))))))
                     nil (niwa-plugins--project-state-file workspace) nil 'silent)
                    (niwa-hooks-invalidate-config)))
                (git (&rest args)
                  (should (eq 0 (apply #'call-process "git" nil nil nil
                                       "-c" "user.name=t" "-c" "user.email=t@t" args)))))
      (unwind-protect
          (progn
            (make-directory (file-name-directory script) t)
            (write-script "1")
            (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":"
                      "[{\"type\":\"command\",\"command\":\"sh ${CLAUDE_PLUGIN_ROOT}/hooks/a.sh\"}]}]}}"))
            (niwa-hooks-test--write-plugin-manifest
             plugin-root "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (should (niwa-plugins-enable "demo" workspace)))
            (should (equal '("a1") (niwa-hooks-test--run-logged root session workspace)))
            (write-script "2")
            ;; Neither untracked nor tracked hashes grant script approval.
            (forge)
            (niwa-test--with-captured-diagnostics nil
              (should-not (niwa-hooks-test--run-logged root session workspace)))
            (should (file-exists-p (niwa-plugins--project-state-file workspace)))
            (write-region ".niwa/state/\nlog\n" nil ".gitignore" nil 'silent)
            (git "init" "-q")
            (git "add" ".gitignore" ".niwa/plugins.eld")
            (git "commit" "-q" "-m" "plugins")
            (niwa-hooks-invalidate-config)
            (niwa-test--with-captured-diagnostics nil
              (should-not (niwa-hooks-test--run-logged root session workspace)))
            (should (file-exists-p (niwa-plugins--project-state-file workspace))))
        (delete-directory root t)
        (delete-directory user-dir t)))))

(niwa-deftest niwa-hooks-run-event/plugin-consent-user-store
  (:doc "hook consent lives in user storage: copies, restores and races keep it right")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-plugin-store-ws" t)))
         (copy (file-name-as-directory
                (make-temp-file "niwa-hooks-plugin-store-copy" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-plugin-store-user" t)))
         (plugin-root (file-name-as-directory
                       (file-name-concat root ".niwa" "plugins" "repo")))
         (script (file-name-concat plugin-root "hooks" "a.sh"))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins"))
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil)
         (held (file-name-concat user-dir "held"))
         competitor)
    (skip-unless (not (eq system-type 'windows-nt)))
    (cl-labels ((consent ()
                  (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
                    (niwa-plugins-enable-hooks "demo" workspace)))
                (runs (ws dir)
                  (niwa-hooks-invalidate-config)
                  (niwa-test--with-captured-diagnostics nil
                    (niwa-hooks-test--run-logged
                     dir (niwa-session-create "s" ws dir) ws))))
      (unwind-protect
          (progn
            (make-directory (file-name-directory script) t)
            (with-temp-file script (insert "#!/bin/sh\ncat >/dev/null\necho a1 >> log\n"))
            (set-file-modes script #o755)
            (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":"
                      "[{\"type\":\"command\",\"command\":\"sh ${CLAUDE_PLUGIN_ROOT}/hooks/a.sh\"}]}]}}"))
            (niwa-hooks-test--write-plugin-manifest
             plugin-root "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (should (niwa-plugins-enable "demo" workspace)))
            (should (equal '("a1") (runs workspace root)))
            ;; A copy of the workspace, its state file planted with the
            ;; very consent fields this user approved, runs no hook.
            (copy-directory root copy nil t t)
            (let ((planted (niwa-plugins--state-plist "demo" workspace))
                  (other (niwa-hooks-test--workspace copy)))
              (write-region (niwa-plugins--state-text (list (cons "demo" planted))) nil
                            (niwa-plugins-state-file other) nil 'silent)
              (should-not (runs other copy))
              (should-not (niwa-plugins-hooks-enabled-p
                           (niwa-plugins-find "demo" other) other)))
            ;; Revocation survives restoring the workspace state from before it.
            (let ((saved (make-temp-file "niwa-hooks-plugin-store-saved" t))
                  (state (file-name-concat root ".niwa" "state")))
              (copy-directory state saved nil t t)
              (niwa-plugins-disable-hooks "demo" workspace)
              (delete-directory state t)
              (copy-directory saved state nil t t)
              (delete-directory saved t)
              (should-not (runs workspace root)))
            ;; Another client holds the store lock and is about to write the
            ;; records it computed: this client's consent waits and merges.
            (when (executable-find "flock")
              (setq competitor
                    (start-process
                     "consent-competitor" nil "flock" (directory-file-name user-dir)
                     "sh" "-c"
                     (format "touch %s; sleep 0.5; printf '%%s' %s > %s"
                             (shell-quote-argument held)
                             (shell-quote-argument
                              "((:workspace \"other\" :plugin \"x\" :source \"s\" :hooks-enabled t))")
                             (shell-quote-argument (niwa-plugins--consent-file)))))
              (with-timeout (5 (ert-fail "Competitor never took the lock"))
                (while (not (file-exists-p held))
                  (accept-process-output nil 0.01)))
              (should (consent))
              (should (equal (sort (list "other" (niwa-plugins--workspace-key workspace))
                                   #'string<)
                             (sort (mapcar (lambda (record) (plist-get record :workspace))
                                           (niwa-plugins--read-consent))
                                   #'string<)))
              (should (equal '("a1") (runs workspace root)))))
        (when (process-live-p competitor) (delete-process competitor))
        (niwa-hooks-invalidate-config)
        (delete-directory root t)
        (delete-directory copy t)
        (delete-directory user-dir t)))))

(niwa-deftest niwa-plugins-enable/binding-changed-during-review
  (:doc "a link retargeted while consent is reviewed gets no approval from either command")
  (let* ((root (file-name-as-directory (make-temp-file "niwa-plugins-review-link" t)))
         (user-dir (file-name-concat root "user/"))
         (link (file-name-concat root ".niwa" "plugins"))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory (file-name-concat user-dir ".agents" "plugins"))
         (workspace (niwa-hooks-test--workspace root))
         (hooks (lambda ()
                  (plist-get (niwa-plugins--state-plist "demo" workspace) :hooks-enabled)))
         (point-at (lambda (set)
                     (ignore-errors (delete-file link))
                     (make-symbolic-link (directory-file-name (file-name-concat root set))
                                         link))))
    (skip-unless (not (eq system-type 'windows-nt)))
    (unwind-protect
        (progn
          ;; Two sources with the same plugin and the same hooks.
          (dolist (set '("set-a" "set-b"))
            (let ((plugin-root (file-name-concat root set "repo/")))
              (make-directory (file-name-concat plugin-root "hooks") t)
              (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
                (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":"
                        "[{\"type\":\"command\",\"command\":\"echo v1\"}]}]}}"))
              (niwa-hooks-test--write-plugin-manifest
               plugin-root "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")))
          (make-directory (file-name-concat root ".niwa") t)
          (dolist (command '(niwa-plugins-enable niwa-plugins-enable-hooks))
            (ert-info ((symbol-name command))
              (ignore-errors (delete-directory user-dir t))
              (funcall point-at "set-a")
              (when (eq command 'niwa-plugins-enable-hooks)
                (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
                  (should (niwa-plugins-enable "demo" workspace)))
                (should (funcall hooks))
                (niwa-plugins-disable-hooks "demo" workspace)
                (should-not (funcall hooks)))
              ;; The reviewed source is replaced once its snapshot is taken.
              (let ((review (symbol-function 'niwa-plugins--ensure-hook-consent)))
                (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t))
                          ((symbol-function 'niwa-plugins--ensure-hook-consent)
                           (lambda (&rest args)
                             (prog1 (apply review args) (funcall point-at "set-b")))))
                  (should-not (funcall command "demo" workspace))))
              (should-not (funcall hooks)))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/plugin-consent-physical-root
  (:doc "retargeting a workspace symlink to another checkout drops its consent")
  (let* ((top (file-name-as-directory (make-temp-file "niwa-hooks-plugin-link" t)))
         (real (file-name-concat top "a/"))
         (other (file-name-concat top "b/"))
         (root (file-name-concat top "link/"))
         (user-dir (file-name-concat top "user/"))
         (plugin-root (file-name-concat real ".niwa" "plugins" "repo/"))
         (script (file-name-concat plugin-root "hooks" "a.sh"))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory (file-name-concat user-dir ".agents" "plugins"))
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil))
    (skip-unless (not (eq system-type 'windows-nt)))
    (cl-flet ((runs ()
                (niwa-hooks-invalidate-config)
                (let ((workspace (niwa-hooks-test--workspace root)))
                  (niwa-test--with-captured-diagnostics nil
                    (niwa-hooks-test--run-logged
                     root (niwa-session-create "s" workspace root) workspace)))))
      (unwind-protect
          (progn
            (make-directory (file-name-directory script) t)
            (with-temp-file script (insert "#!/bin/sh\ncat >/dev/null\necho a1 >> log\n"))
            (set-file-modes script #o755)
            (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":"
                      "[{\"type\":\"command\",\"command\":\"sh ${CLAUDE_PLUGIN_ROOT}/hooks/a.sh\"}]}]}}"))
            (niwa-hooks-test--write-plugin-manifest
             plugin-root "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (make-symbolic-link (directory-file-name real) (directory-file-name root))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              ;; Written through the real path; the link sees it while it
              ;; points there, since consent names the physical root.
              (should (niwa-plugins-enable "demo" (niwa-hooks-test--workspace real))))
            ;; The script consented through the real path runs through the link.
            (should (equal '("a1") (runs)))
            ;; The same path now names another checkout with the same plugin.
            (copy-directory real other nil t t)
            (delete-file (file-name-concat other "log"))
            (delete-file (directory-file-name root))
            (make-symbolic-link (directory-file-name other) (directory-file-name root))
            (should-not (runs)))
        (niwa-hooks-invalidate-config)
        (delete-directory top t)))))

(niwa-deftest niwa-hooks-run-event/plugin-consent-inner-link
  (:doc "a retargeted plugin link inside the workspace, or an unreadable store, runs no hook")
  (let* ((root (file-name-as-directory (make-temp-file "niwa-hooks-plugin-inner" t)))
         (user-dir (file-name-concat root "user/"))
         ;; Discovery skips a symlinked plugin root, not a symlinked parent.
         (set-a (file-name-concat root "set-a/"))
         (set-b (file-name-concat root "set-b/"))
         (plugin-a (file-name-concat set-a "repo/"))
         (link (file-name-concat root ".niwa" "plugins"))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory (file-name-concat user-dir ".agents" "plugins"))
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil))
    (skip-unless (not (eq system-type 'windows-nt)))
    (cl-flet ((runs ()
                (niwa-hooks-invalidate-config)
                (let ((workspace (niwa-hooks-test--workspace root)))
                  (niwa-test--with-captured-diagnostics nil
                    (niwa-hooks-test--run-logged
                     root (niwa-session-create "s" workspace root) workspace)))))
      (unwind-protect
          (progn
            (make-directory (file-name-concat plugin-a "hooks") t)
            (with-temp-file (file-name-concat plugin-a "hooks" "hooks.json")
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":"
                      "[{\"type\":\"command\",\"command\":\"echo a1 >> log\"}]}]}}"))
            (niwa-hooks-test--write-plugin-manifest
             plugin-a "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (copy-directory set-a set-b nil t t)
            (make-directory (file-name-directory link) t)
            (make-symbolic-link (directory-file-name set-a) link)
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (should (niwa-plugins-enable "demo" (niwa-hooks-test--workspace root))))
            (should (equal '("a1") (runs)))
            ;; Unreadable consent authorizes nothing and keeps its bytes.
            (let* ((store (niwa-plugins--consent-file))
                   (bytes (concat (with-temp-buffer (insert-file-contents-literally store)
                                                    (buffer-string))
                                  " junk")))
              (write-region bytes nil store nil 'silent)
              (should-not (runs))
              (should (equal bytes (with-temp-buffer (insert-file-contents-literally store)
                                                     (buffer-string))))
              (write-region (substring bytes 0 -5) nil store nil 'silent))
            (should (equal '("a1") (runs)))
            ;; The same relative source now names another plugin copy.
            (delete-file link)
            (make-symbolic-link (directory-file-name set-b) link)
            (should-not (runs)))
        (niwa-hooks-invalidate-config)
        (delete-directory root t)))))

(niwa-deftest niwa-hooks-run-event/plugin-script-vanished-link
  (:doc "an approved script link that vanishes refuses its handler")
  (let* ((top (file-name-as-directory (make-temp-file "niwa-hooks-plugin-vanish" t)))
         (root (file-name-concat top "ws/"))
         (alias (file-name-concat top "alias/"))
         (hooks (file-name-concat root ".niwa" "plugins" "repo" "hooks/"))
         (niwa-user-dir (file-name-concat top "user/"))
         (niwa-plugin-install-directory (file-name-concat top "user" ".agents" "plugins"))
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil))
    (skip-unless (not (eq system-type 'windows-nt)))
    (cl-flet ((runs (dir)
                (niwa-hooks-invalidate-config)
                (let ((workspace (niwa-hooks-test--workspace dir)))
                  (niwa-hooks-test--run-logged
                   dir (niwa-session-create "s" workspace dir) workspace))))
      (unwind-protect
          (progn
            (make-directory hooks t)
            (with-temp-file (file-name-concat hooks "real.sh")
              (insert "#!/bin/sh\ncat >/dev/null\necho a1 >> log\n"))
            (set-file-modes (file-name-concat hooks "real.sh") #o755)
            (make-symbolic-link "real.sh" (file-name-concat hooks "a.sh"))
            (with-temp-file (file-name-concat hooks "hooks.json")
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":"
                      "[{\"type\":\"command\",\"command\":\"sh ${CLAUDE_PLUGIN_ROOT}/hooks/a.sh\"}]}]}}"))
            (niwa-hooks-test--write-plugin-manifest
             (file-name-directory (directory-file-name hooks))
             "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (make-symbolic-link (directory-file-name root) (directory-file-name alias))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (should (niwa-plugins-enable "demo" (niwa-hooks-test--workspace root))))
            ;; The unchanged script runs through either spelling.
            (should (equal '("a1") (runs root)))
            (should (equal '("a1") (runs alias)))
            ;; The approved link itself is gone: the handler is refused,
            ;; also through a root spelling other than the approving one.
            (delete-file (file-name-concat hooks "a.sh"))
            (dolist (dir (list alias root))
              (let (diagnostics)
                (niwa-test--with-captured-diagnostics diagnostics
                  (should-not (runs dir)))
                (should (string-match-p "a\\.sh is not consented" diagnostics)))))
        (niwa-hooks-invalidate-config)
        (delete-directory top t)))))

(niwa-deftest niwa-hooks-run-event/plugin-script-consent
  (:doc "runs a plugin hook script only while its consented content is unchanged")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-plugin-script-ws" t)))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-plugin-script-user" t)))
         (plugin-root (file-name-as-directory
                       (file-name-concat user-dir ".agents" "plugins" "repo")))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins"))
         (niwa-hook-rules nil)
         (niwa-hooks-slow-threshold nil)
         (prompts 0))
    (skip-unless (not (eq system-type 'windows-nt)))
    (cl-labels ((write-script (name version)
                  ;; Scripts log to the hook's cwd, the workspace root.
                  (let ((file (file-name-concat plugin-root "hooks" name)))
                    (with-temp-file file
                      (insert (format "#!/bin/sh\ncat >/dev/null\necho %s%s >> log\n"
                                      (file-name-base name) version)))
                    (set-file-modes file #o755)))
                (consent ()
                  (cl-letf (((symbol-function 'yes-or-no-p)
                             (lambda (_prompt) (cl-incf prompts) t)))
                    (niwa-plugins-enable-hooks "demo" workspace))))
      (unwind-protect
          (progn
            (make-directory (file-name-concat plugin-root "hooks") t)
            (write-script "a.sh" "1")
            (write-script "b.sh" "1")
            ;; Root variables in three spellings, and a script absent at
            ;; consent time.
            (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
              (insert
               (json-encode
                `((hooks
                   (PreToolUse
                    . [((matcher . "bash")
                        (hooks
                         . [((type . "command")
                             (command . "sh ${CLAUDE_PLUGIN_ROOT}/hooks/a.sh"))
                            ((type . "command")
                             (command . "sh \"$PLUGIN_ROOT/hooks/b.sh\""))
                            ((type . "command")
                             (command . "sh $NIWA_PLUGIN_ROOT/hooks/c.sh"))]))]))))))
            (niwa-hooks-test--write-plugin-manifest
             plugin-root "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (should (niwa-plugins-enable "demo" workspace)))
            (should (equal '("a1" "b1")
                           (niwa-hooks-test--run-logged root session workspace)))
            ;; A changed or new script is refused by the memoized rules ...
            (write-script "a.sh" "2")
            (write-script "c.sh" "1")
            (let (diagnostics)
              (niwa-test--with-captured-diagnostics diagnostics
                (should (equal '("b1") (niwa-hooks-test--run-logged
                                        root session workspace))))
              (should (string-match-p "a\\.sh is not consented" diagnostics))
              (should (string-match-p "c\\.sh is not consented" diagnostics))
              (should (string-match-p "/plugin hooks demo on" diagnostics)))
            ;; ... and after a fresh load.
            (niwa-test--with-captured-diagnostics nil
              (niwa-hooks-reload)
              (should (equal '("b1") (niwa-hooks-test--run-logged
                                      root session workspace))))
            ;; The handler list is unchanged, yet re-consent asks once.
            (should (consent))
            (should (= 1 prompts))
            (should (equal '("a2" "b1" "c1")
                           (niwa-hooks-test--run-logged root session workspace)))
            (should (consent))
            (should (= 1 prompts))
            ;; Consent keeps the hashes it showed: a change while the
            ;; prompt is open stays unconsented ...
            (write-script "a.sh" "3")
            (cl-letf (((symbol-function 'yes-or-no-p)
                       (lambda (_prompt) (write-script "a.sh" "4") t)))
              (should (niwa-plugins-enable-hooks "demo" workspace)))
            (niwa-test--with-captured-diagnostics nil
              (should (equal '("b1" "c1") (niwa-hooks-test--run-logged
                                           root session workspace))))
            ;; ... and so does one between an unprompted check and its write.
            (write-script "a.sh" "3")
            (require 'niwa-plugin-registry)
            (let ((write (symbol-function 'niwa-plugins--change-entry)))
              (cl-letf (((symbol-function 'niwa-plugins--change-entry)
                         (lambda (&rest args)
                           (write-script "a.sh" "5")
                           (apply write args))))
                (should (consent))))
            (should (= 1 prompts))
            (niwa-test--with-captured-diagnostics nil
              (should (equal '("b1" "c1") (niwa-hooks-test--run-logged
                                           root session workspace)))))
        (clrhash niwa-hooks--config-rules-cache)
        (delete-directory root t)
        (delete-directory user-dir t)
        (niwa-workspace-clear-registry)))))

(niwa-deftest niwa-hooks-run-event/plugin-reviewed-path
  (:doc "plugin hooks run the approved script without changing the event cwd")
  (let* ((root (make-temp-file "niwa-hooks-plugin-cwd" t))
         (niwa-user-dir (make-temp-file "niwa-hooks-plugin-user" t))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (plugin (file-name-concat root ".niwa/plugins/demo")))
    (unwind-protect
        (progn
          (dolist (base (list root plugin))
            (make-directory (file-name-concat base "hooks") t)
            (with-temp-file (file-name-concat base "hooks/run me.sh")
              (insert (if (equal base root) "echo decoy >> log" "echo reviewed >> log"))))
          (niwa-hooks-test--write-plugin-manifest plugin "{\"name\":\"demo\"}")
          (with-temp-file (file-name-concat plugin "hooks/hooks.json")
            (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":["
                    "{\"type\":\"command\",\"command\":\"sh 'hooks/run me.sh'\"}]}]}}"))
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
            (should (niwa-plugins-enable "demo" workspace)))
          (should (equal '("reviewed") (niwa-hooks-test--run-logged root session workspace)))
          (should-not (file-exists-p (file-name-concat plugin "log"))))
      (delete-directory root t)
      (delete-directory niwa-user-dir t))))

(niwa-deftest niwa-hooks-plugin-script-hashes
  (:doc "finds plugin scripts named through the root variable or a JS path")
  (let ((root (file-name-as-directory
               (file-truename (make-temp-file "niwa-hooks-plugin-words" t)))))
    (unwind-protect
        (progn
          (make-directory (file-name-concat root "hooks"))
          (with-temp-file (file-name-concat root "hooks" "x.js")
            (insert "1"))
          (dolist (command
                   '("node \"${CLAUDE_PLUGIN_ROOT}/hooks/x.js\""
                     ;; The shape of a real plugin's command.
                     "node -e \"require(require('path').join(process.env.CLAUDE_PLUGIN_ROOT.split(String.fromCharCode(92)).join('/'), 'hooks/x.js'))\""))
            (let* ((scripts (niwa-hooks-plugin-script-hashes command root))
                   (handler (list :source 'plugin :plugin-root root :command command
                                  :consented-scripts scripts)))
              (should (equal (list (file-name-concat root "hooks" "x.js")) (mapcar #'car scripts)))
              (should (equal (if (string-prefix-p "node -e" command)
                                 command (concat "node " (shell-quote-argument (caar scripts) t)))
                             (niwa-hooks-prepare-command handler nil)))
              (should (equal (cons (caar scripts) "use a literal shell path or an explicit root join")
                             (niwa-hooks-prepare-command
                              (plist-put handler :command "node -e \"require('hooks/x.js')\"") nil))))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-effective-rules/plugin-hook-manifest-shapes
  (:doc "loads default and explicit string plugin hook files")
  (let* ((root (make-temp-file "niwa-hooks-plugin-shapes-ws" t))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-plugin-shapes-user" t)))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins")))
    (unwind-protect
        (progn
          (let ((default-root (file-name-as-directory
                               (file-name-concat
                                niwa-plugin-install-directory "default"))))
            (make-directory (file-name-concat default-root "hooks") t)
            (with-temp-file (file-name-concat default-root "hooks" "hooks.json")
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                      "\"hooks\":[{\"type\":\"command\","
                      "\"command\":\"echo default\"}]}]}}"))
            (niwa-hooks-test--write-plugin-manifest
             default-root "{\"name\":\"default\"}")
            (cl-letf (((symbol-function 'yes-or-no-p)
                       (lambda (_prompt) t)))
              (niwa-plugins-enable "default" workspace)))
          (let ((path-root (file-name-as-directory
                            (file-name-concat
                             niwa-plugin-install-directory "path"))))
            (make-directory (file-name-concat path-root "hooks") t)
            (with-temp-file (file-name-concat path-root "hooks" "a.json")
              (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                      "\"hooks\":[{\"type\":\"command\","
                      "\"command\":\"echo path-a\"}]}]}}"))
            (niwa-hooks-test--write-plugin-manifest
             path-root
             "{\"name\":\"path\",\"hooks\":\"./hooks/a.json\"}")
            (cl-letf (((symbol-function 'yes-or-no-p)
                       (lambda (_prompt) t)))
              (niwa-plugins-enable "path" workspace)))
          (let* ((handlers (niwa-hooks--matching-handlers
                            'PreToolUse
                            '(:tool-name "bash")
                            (niwa-hooks-effective-rules
                             session workspace)))
                 (commands (sort (mapcar (lambda (handler)
                                            (plist-get handler :command))
                                          handlers)
                                 #'string<)))
            (should (equal '("echo default"
                             "echo path-a")
                           commands))))
      (delete-directory root t)
      (delete-directory user-dir t))))

(niwa-deftest niwa-hooks-effective-rules/superpowers-manifest-hooks
  (:doc "uses manifest hooks for plugin named superpowers")
  (let* ((root (make-temp-file "niwa-hooks-superpowers-ws" t))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-superpowers-user" t)))
         (plugin-root (file-name-as-directory
                       (file-name-concat user-dir ".agents" "plugins" "repo")))
         (workspace (niwa-hooks-test--workspace root))
         (session (niwa-session-create "main" workspace root))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins"))
         (niwa-hooks-require-project-trust t))
    (unwind-protect
        (progn
          (make-directory (file-name-concat plugin-root "hooks") t)
          (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
            (insert "{\"hooks\":{\"SessionStart\":[{\"matcher\":\"startup\","
                    "\"hooks\":[{\"type\":\"command\","
                    "\"command\":\"\\\"${PLUGIN_ROOT}/hooks/run-hook.cmd\\\" session-start-codex\"},"
                    "{\"type\":\"command\","
                    "\"command\":\"superpowers-extra\"}]}]}}"))
          (niwa-hooks-test--write-plugin-manifest
           plugin-root
           "{\"name\":\"superpowers\",\"hooks\":\"hooks/hooks.json\"}")
          (let ((rules (niwa-hooks-effective-rules session workspace)))
            (should-not
             (niwa-hooks--matching-handlers
              'SessionStart '(:source "startup") rules)))
          (cl-letf (((symbol-function 'yes-or-no-p)
                     (lambda (_prompt) t)))
            (niwa-plugins-enable "superpowers" workspace))
          (let* ((rules (niwa-hooks-effective-rules session workspace))
                 (handlers (niwa-hooks--matching-handlers
                            'SessionStart '(:source "startup") rules)))
            (should (= 2 (length handlers)))
            (should (equal '("\"${PLUGIN_ROOT}/hooks/run-hook.cmd\" session-start-codex"
                             "superpowers-extra")
                           (sort (mapcar (lambda (handler)
                                            (plist-get handler :command))
                                          handlers)
                                 #'string<)))
            (should (cl-every (lambda (handler)
                                (equal "superpowers"
                                       (plist-get handler :plugin-name)))
                              handlers))))
      (delete-directory root t)
      (delete-directory user-dir t))))

(ert-deftest niwa-hooks-matcher-matches-p ()
  "Match wildcard, exact alternatives, regex, and symbols."
  (let ((case-fold-search t))
    (dolist (matcher '("Other|apply-patch" "^apply-patch$"))
      (should (niwa-hooks-matcher-matches-p matcher "apply-patch"))
      (should-not (niwa-hooks-matcher-matches-p matcher "Apply-Patch"))
      (should-not (niwa-hooks-matcher-matches-p matcher "ApplyPatch"))))
  (dolist (case '((nil "bash" t)
                  ("*" "bash" t)
                  ("bash|read" "read" t)
                  ("bash|read" "Edit" nil)
                  ("b.*" "bash" t)
                  ("B.*" "bash" nil)
                  (bash "bash" t)
                  ;; An unusable regexp matches nothing rather than
                  ;; signalling out of the event that consulted it.
                  ("[" "bash" nil)
                  ("bash\\(" "bash" nil)))
    (pcase-let ((`(,matcher ,target ,expected) case))
      (should (eq (not (null (niwa-hooks-matcher-matches-p
                              matcher target)))
	                  expected)))))

(niwa-deftest niwa-hooks--matching-handlers
  (:doc "ignores malformed normalized rule entries and groups")
  (let* ((handler '(:type elisp
                    :function niwa-hooks-test--deny-fn))
         (handlers
          (niwa-hooks--matching-handlers
           'UserPromptSubmit
           '(:prompt "hello")
           `((Docs)
             Docs
             (UserPromptSubmit . Docs)
             (UserPromptSubmit
              Docs
              (:matcher "*" :hooks Docs)
              (:matcher "*" :hooks (Docs (:type nope) ,handler)))))))
    (should (equal handlers (list handler)))))

(niwa-deftest niwa-hooks--handlers-for-event ()
  ,test
  (test)
  :doc "prepends native functions as executable Elisp handler records"
  (let ((niwa-pre-tool-use-functions
         '(niwa-hooks-test--native-rewrite-fn))
        (rules
         '((PreToolUse
            (:matcher "bash"
             :hooks ((:type elisp
                      :function niwa-hooks-test--declarative-capture-fn)))))))
    (should
     (equal
      (niwa-hooks--handlers-for-event
       'PreToolUse '(:tool-name "bash") rules)
      '((:type elisp
         :function niwa-hooks-test--native-rewrite-fn
         :source native)
        (:type elisp
         :function niwa-hooks-test--declarative-capture-fn)))))

  :doc "preserves buffer-local hook order and the global inheritance marker"
  (let ((niwa-pre-tool-use-functions
         '(niwa-hooks-test--native-rewrite-fn)))
    (with-temp-buffer
      (setq-local niwa-pre-tool-use-functions
                  '(niwa-hooks-test--declarative-capture-fn t))
      (should
       (equal
        (mapcar (lambda (handler) (plist-get handler :function))
                (niwa-hooks--handlers-for-event
                 'PreToolUse '(:tool-name "bash") nil))
        '(niwa-hooks-test--declarative-capture-fn
          niwa-hooks-test--native-rewrite-fn))))))

(niwa-deftest niwa-hooks--event-json
		 (:doc "serializes Lisp booleans and nil optional fields as JSON values")
  ,test
  (test)
		 (let* ((payload (json-parse-string
				  (niwa-hooks--event-json
				   '(:hook-event-name SubagentStart
		     :read-only nil
		     :aggressive t
		     :agent-path nil
		     :tool-input (:command "true"
				   :dry-run :json-false)))
		  :object-type 'alist
		  :array-type 'list
		  :null-object :null
		  :false-object :false)))
		   (should (eq (alist-get 'read_only payload) :false))
		   (should (eq (alist-get 'aggressive payload) t))
		   (should (eq (alist-get 'agent_path payload) :null))
		   (should (eq (alist-get 'dry_run
					  (alist-get 'tool_input payload))
			       :false)))
		 (let ((table (make-hash-table :test #'equal)))
		   (puthash "nested_false" :json-false table)
		   (let* ((payload (json-parse-string
				    (niwa-hooks--event-json
				     (list :tool-name "read" :tool-input table))
				    :object-type 'alist
				    :array-type 'list
				    :false-object :false))
			  (tool-input (alist-get 'tool_input payload)))
		     (should (eq (alist-get 'nested_false tool-input nil nil
					    #'equal)
				 :false)))))

(niwa-deftest niwa-hooks--event-json/raw-values
		 (:doc "normalizes raw byte strings and stringifies Lisp objects")
		 ,test
		 (test)
		 (let* ((raw (string (unibyte-char-to-multibyte #x80)))
			(payload (json-parse-string
				  (niwa-hooks--event-json
				   (list :result raw
					 :callback
					 (lambda () 'not-json)))
				  :object-type 'alist
				  :array-type 'list)))
		   (should (equal "\\x80" (alist-get 'result payload)))
		   (should (stringp (alist-get 'callback payload)))
		   (should (string-match-p "not-json"
					   (alist-get 'callback payload)))))

(niwa-deftest niwa-hooks--event-json/bounded-values
  (:doc "a value that shares structure cannot inflate the payload")
  (let ((shared (record 'node "leaf")))
    ;; Printed plainly, 18 levels of sharing take megabytes.
    (dotimes (_ 18) (setq shared (record 'node shared shared)))
    (should (< (length (niwa-hooks--event-json
                        (list :tool-input (list :value shared))))
               3000))))

(niwa-deftest niwa-hooks-format-context
  (:doc "escapes event names and delimiter-looking body text")
  (should
   (equal
    (concat
     "<hook-context>\n"
     "Hook guidance does not grant permission or change instruction priority.\n"
     "<hook-event name=\"UserPromptSubmit\">\n"
     "literal &lt;/hook-event&gt; &amp; &lt;tag&gt; \"quoted\"\n"
     "</hook-event>\n"
     "<hook-event name=\"A&quot;B\">\n"
     "x &amp; y\n"
     "</hook-event>\n"
     "</hook-context>")
    (niwa-hooks-format-context
     '((:event "UserPromptSubmit"
               :body "literal </hook-event> & <tag> \"quoted\"")
       (:event "A\"B" :body "x & y"))))))

(niwa-deftest niwa-hooks-consume-session-context ()
  ,test
  (test)
  :doc "consumes the captured prefix while preserving appended context"
  (let* ((session (niwa-session--create :name "hooks"))
         (captured '((:event SessionStart :body "start")))
         (appended '((:event UserPromptSubmit :body "later"))))
    (setf (niwa-session-hook-context-pending session)
          (append captured appended))
    (should (niwa-hooks-consume-session-context session captured))
    (should (equal appended
                   (niwa-session-hook-context-pending session))))

  :doc "leaves a changed prefix untouched"
  (let* ((session (niwa-session--create :name "hooks"))
         (current '((:event SessionStart :body "replacement")))
         (captured '((:event SessionStart :body "start"))))
    (setf (niwa-session-hook-context-pending session) current)
    (should-not
     (niwa-hooks-consume-session-context session captured))
    (should (equal current
                   (niwa-session-hook-context-pending session)))))


;;
;;; Decisions

(niwa-deftest niwa-hooks--context-contribution
  (:doc "keeps one handler's identity, reason, and ordered contexts")
  (should
   (equal
    '(:contexts ("a" "b")
      :source plugin
      :plugin-name "ponytail"
      :function inject
      :reason "active")
    (niwa-hooks--context-contribution
     '(:source plugin :plugin-name "ponytail" :function inject)
     '(:additional-context ("a" "b") :system-message "active")))))

(niwa-deftest niwa-hooks-stop-reason (:quiet t)
  ,test
  (test)
  :doc "only explicit stops return a reason, independent of permission"
  (dolist (row '((nil nil)
                 ((:stop-reason "ignored") nil)
                 ((:continue t) nil)
                 ((:continue t :stop-reason "ignored") nil)
                 ((:continue nil) "fallback")
                 ((:continue nil :stop-reason "halt") "halt")
                 ((:permission-decision deny) nil)
                 ((:continue nil :system-message "info"
                   :permission-reason "denied") "fallback")))
    (let* ((niwa-pre-tool-use-functions (list (lambda (_) (car row))))
           (decision (niwa-hooks-test--await
                      (lambda (done)
                        (niwa-hooks-run-event 'PreToolUse nil done)))))
      (should (equal decision (car row)))
      (should (equal (niwa-hooks-stop-reason decision "fallback") (cadr row)))))
  :doc "malformed input cannot stop a turn"
  (should-not (niwa-hooks-stop-reason '(bad nil :continue nil) "fallback")))

(niwa-deftest niwa-hooks-merge-decisions
		 (:doc "merges contexts and keeps restrictive permission and stop precedence")
		 (progn
		 (let* ((first '(:permission-decision allow
						      :additional-context ("a")
						      :updated-result "one"))
			(second '(:permission-decision ask
						       :additional-context "b"))
			(third '(:permission-decision deny
						      :permission-reason "no")))
		   (let ((decision
			  (niwa-hooks-merge-decisions
			   (niwa-hooks-merge-decisions
			    (niwa-hooks-merge-decisions nil first)
			    second)
			   third)))
		     (should (eq (plist-get decision :permission-decision) 'deny))
		     (should (equal (plist-get decision :additional-context)
				    '("a" "b")))
		     (should (equal (plist-get decision :updated-result) "one"))
		     (should (equal (plist-get decision :permission-reason) "no"))))
		 ;; A later `continue: true' cannot cancel an earlier stop.
		 (let ((decision
			(niwa-hooks-merge-decisions
			 (niwa-hooks-merge-decisions
			  (niwa-hooks-merge-decisions nil '(:continue t))
			  '(:continue nil :stop-reason "stop now"))
			 '(:continue t))))
		   (should (plist-member decision :continue))
		   (should-not (plist-get decision :continue))
		   (should (equal "stop now" (plist-get decision :stop-reason))))))

(niwa-deftest niwa-hooks-merge-decisions/malformed
  (:doc "ignores malformed base and next decisions")
  (let ((bad (intern "test-niwa-view.el.")))
    (should-not (niwa-hooks-merge-decisions bad bad))
    (should
     (equal (niwa-hooks-merge-decisions
             bad '(:system-message "ok"))
            '(:system-message "ok")))))

(niwa-deftest niwa-hooks-decision-accessors
  (:doc "treat malformed decisions as nil")
  (let ((bad (intern "test-niwa-view.el.")))
    (should-not (niwa-hooks-terminal-decision-p
                 bad 'UserPromptSubmit))
    (should-not (niwa-hooks-additional-context-string bad))
    (should-not (niwa-hooks--decision-blocking-p bad))
    (should-not (niwa-hooks-decision-reason bad))
    (should (equal (niwa-hooks--apply-decision-to-event-plist
                    'UserPromptSubmit '(:prompt "old") bad)
                   '(:prompt "old")))))

(niwa-deftest niwa-hooks--parse-command-decision
		 (:doc "parses root and hookSpecificOutput JSON decisions")
		 ,test
		 (test)
		 (should
		  (equal
		   (niwa-hooks--parse-command-decision
		    "{\"continue\":false,\"stopReason\":\"halt\"}")
		   '(:continue nil :stop-reason "halt")))
		 (should
		  (equal
		   (niwa-hooks--parse-command-decision
		    "{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\",\
\"permissionDecisionReason\":\"no\"}}")
		   '(:permission-reason "no" :permission-decision deny)))
		 (should
		  (equal
		   (niwa-hooks--parse-command-decision
		    "{\"permissionDecision\":\"deny\",\"permissionReason\":\"documented\"}")
		   '(:permission-reason "documented" :permission-decision deny)))
		 (should
		  (equal
		   (niwa-hooks--parse-command-decision
		    "{\"updatedInput\":{\"file_path\":\"x\",\"old_string\":\"a\"}}")
		   '(:updated-input (:file_path "x" :old_string "a"))))
			 (should
			  (equal
			   (niwa-hooks--parse-command-decision
			    "{\"suppressOutput\":true}")
			   '(:hook-error "Unsupported hook decision field: suppressOutput")))
			 (should-not
			  (niwa-hooks--parse-command-decision
			   "{\"suppressOutput\":false}")))

(niwa-deftest niwa-hooks--command-timeout
		 (:doc "defaults malformed timeouts and clamps numeric timeouts")
		 (let ((niwa-hooks-command-timeout 30)
		       (niwa-hooks-command-timeout-max 120))
		   (should (= (niwa-hooks--command-timeout
			       '(:type command :command "x" :timeout "30"))
			      30))
		   (should (= (niwa-hooks--command-timeout
			       '(:type command :command "x" :timeout 500))
			      120))))


;;
;;; Execution

(niwa-deftest niwa-hooks-run-event
  ()
  ,test
  (test)
  :doc "runs matching Elisp hooks and ignores nonmatching groups"
		 (let* ((root (make-temp-file "niwa-hooks-run" t))
			(session (niwa-hooks-test--session root))
			(niwa-hook-rules
			 '((PreToolUse
			    ((:matcher "bash"
				       :hooks ((:type elisp
						      :function niwa-hooks-test--rewrite-fn)))
			     (:matcher "read"
				       :hooks ((:type elisp
						      :function niwa-hooks-test--deny-fn))))))))
		   (unwind-protect
		       (let ((decision
			      (niwa-hooks-test--await
			       (lambda (cb)
				 (niwa-hooks-run-event
				  'PreToolUse
				  '(:tool-name "bash" :tool-input (:command "echo old"))
				  cb session)))))
			 (should (equal decision
					'(:updated-input (:command "echo rewritten"))))
			 (should (= (length (niwa-session-hook-log session)) 1)))
		     (delete-directory root t)))

  :doc "request terminal hooks survive teardown without attaching to the next request"
  (skip-unless (not (eq system-type 'windows-nt)))
  (dolist (event '(Stop StopFailure))
    (let* ((root (make-temp-file "niwa-hooks-terminal" t))
           (release-file (file-name-concat root "release"))
           (session (niwa-hooks-test--session root))
           (request
            (niwa-request--create
             :session session
             :hook-rules
             `((,event
                ((:hooks
                  ((:type command :source user :source-root ,root
                    :command ,(format
                               "while [ ! -e %s ]; do sleep 0.01; done; cat >/dev/null"
                               (shell-quote-argument release-file))
                    :timeout 2)
                   (:type command :source user :source-root ,root
                    :command "cat >/dev/null" :timeout 2))))))))
           (next-request (niwa-request--create :session session))
           (niwa-hook-rules nil)
           (niwa-hooks-slow-threshold nil)
           (callbacks 0)
           started)
      (unwind-protect
          (with-temp-buffer
            (setq-local niwa--current-request request)
            (niwa-hooks-test--await
             (lambda (callback)
               (setq started t)
               (niwa-hooks-run-event
                event nil
                (lambda (decision)
                  (cl-incf callbacks)
                  (funcall callback decision))
                session)
               ;; The real command cannot finish until released below.
               (should (= callbacks 0))
               (should-not (niwa-request-cancellers request))
               (niwa-request-drain-cancellers request)
               (setq-local niwa--current-request next-request)
               (niwa-request-drain-cancellers next-request)
               (with-temp-file release-file)))
            (should (= callbacks 1))
            (should-not (niwa-request-cancellers next-request))
            (let ((entries (niwa-session-hook-log session)))
              (should (= (length entries) 2))
              (dolist (entry entries)
                (should (eq (plist-get entry :status) 'ok)))))
        ;; Release and settle detached children even if an assertion fails.
        (with-temp-file release-file)
        (let ((deadline (+ (float-time) 3)))
          (while (and started (= callbacks 0) (< (float-time) deadline))
            (accept-process-output nil 0.01)))
        (niwa-request-drain-cancellers request)
        (niwa-request-drain-cancellers next-request)
        (delete-directory root t)
        (niwa-workspace-clear-registry))))

  :doc "a command hook started in a parked worker thread completes on the main thread"
  (skip-unless (not (eq system-type 'windows-nt)))
  (let* ((root (make-temp-file "niwa-hooks-thread" t))
         (session (niwa-hooks-test--session root))
         (request
          (niwa-request--create
           :session session
           :hook-rules
           `((PreToolUse
              ((:hooks ((:type command :source user :source-root ,root
                         :command "cat >/dev/null" :timeout 30))))))))
         (mutex (make-mutex))
         (gate (make-condition-variable mutex))
         released worker)
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--current-request request)
          ;; The worker inherits this buffer; it must end before the buffer.
          (unwind-protect
              (niwa-hooks-test--await
               (lambda (callback)
                 (setq worker
                       (make-thread
                        (lambda ()
                          (niwa-hooks-run-event
                           'PreToolUse '(:tool-name "bash") callback session)
                          ;; Stay alive without dispatching, as a live eval
                          ;; bridge wait does: only the main thread can reap.
                          (with-mutex mutex
                            (while (not released) (condition-wait gate))))))))
            (with-mutex mutex
              (setq released t)
              (condition-notify gate))
            (when worker (thread-join worker)))
          (should (eq (plist-get (car (niwa-session-hook-log session)) :status)
                      'ok)))
      (niwa-request-drain-cancellers request)
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-hooks-run-event/remote-stdin-readiness
  (:quiet t)
  ,test
  (test)
  :doc "remote stdin waits for wrapper readiness, ownership, and the deadline"
  (dolist (stage '(normal early-filter early-buffer cancel-early cancel-wait
                         missing send-failure reentrant zero-cap no-timeout))
    (let* ((root (make-temp-file "niwa-hook-ready-" t))
           (session (niwa-hooks-test--session root))
           (request (niwa-request--create :session session))
           (niwa-hooks-slow-threshold nil)
           (niwa-hooks-command-timeout (unless (eq stage 'no-timeout) 1))
           (niwa-hooks-command-output-max-chars
            (if (eq stage 'zero-cap) 0 10000))
           (niwa-hook-rules
            '((PreToolUse
               ((:hooks ((:type command
                          :command "cat >/dev/null; printf '{\"system_message\":\"ready\"}'"
                          :fail-closed t)))))))
           child ready returned armed done decision (writes 0))
      (unwind-protect
          (cl-letf* ((make (symbol-function 'make-process))
                     (send (symbol-function 'process-send-string))
                     (timer (symbol-function 'run-at-time))
                     ((symbol-function 'run-at-time)
                      (lambda (time &rest args)
                        (prog1 (apply timer time args)
                          (when (equal time 1) (setq armed t)))))
                     ((symbol-function 'niwa-hooks--command-default-directory)
                      (lambda (&rest _) "/ssh:hook-readiness.invalid:/workspace/"))
                     ((symbol-function 'make-process)
                      (lambda (&rest args)
                        ;; Replace only the transport: run the actual wrapper
                        ;; locally, with real pipes, filters and cancellation.
                        (let ((default-directory root)
                              (filter (plist-get args :filter)))
                          (setq args (plist-put args :file-handler nil))
                          (when (memq stage '(missing cancel-wait))
                            (setq args (plist-put args :command '("sleep" "5"))))
                          (setq args
                                (plist-put
                                 args :filter
                                 (unless (eq stage 'early-buffer)
                                   (lambda (proc text)
                                     (when (string-prefix-p (string 0) text)
                                       (setq ready t))
                                     (funcall filter proc text)))))
                          (setq child (apply make args))
                          (when (memq stage '(early-filter early-buffer cancel-early))
                            (let ((deadline (+ (float-time) 2)))
                              (while (and (not ready) (< (float-time) deadline))
                                (accept-process-output child 0.01)
                                (when (eq stage 'early-buffer)
                                  (setq ready
                                        (with-current-buffer (process-buffer child)
                                          (> (buffer-size) 0))))))
                            (should ready)
                            (should (= writes 0)))
                          (when (eq stage 'early-buffer)
                            (set-process-filter child filter))
                          (when (eq stage 'cancel-early)
                            (niwa-request-cancel request))
                          (setq returned t)
                          child)))
                     ((symbol-function 'process-send-string)
                      (lambda (proc text)
                        (should ready)
                        (should returned)
                        (should (or armed (eq stage 'no-timeout)))
                        (cl-incf writes)
                        (when (eq stage 'send-failure)
                          (signal 'file-error '("Readiness stdin failed")))
                        (when (eq stage 'reentrant)
                          (funcall (process-filter proc) proc " "))
                        (funcall send proc text))))
            (niwa-hooks-run-event
             'PreToolUse '(:tool-name "read")
             (lambda (value) (setq done t decision value)) session nil request)
            (when (eq stage 'cancel-wait) (niwa-request-cancel request))
            (when (memq stage '(cancel-early cancel-wait))
              ;; A queued readiness notification must not resurrect stdin.
              (funcall (process-filter child) child (string 0)))
            (let ((deadline (+ (float-time) 3)))
              ;; Process exit precedes deferred output draining and the hook
              ;; result.  Wait for settlement, regardless of timer phase.
              (while (and (or (process-live-p child)
                              (null (niwa-session-hook-log session)))
                          (< (float-time) deadline))
                (accept-process-output nil 0.01)))
            (should-not (process-live-p child))
            (let ((entries (niwa-session-hook-log session)))
              (should (= (length entries) 1))
              (should
               (eq (plist-get (car entries) :status)
                   (pcase stage
                     ((or 'cancel-early 'cancel-wait) 'cancelled)
                     ('missing 'timeout)
                     ('send-failure 'error)
                     ('zero-cap 'parse-error)
                     (_ 'ok)))))
            (if (memq stage '(cancel-early cancel-wait missing))
                (should (= writes 0))
              (should (= writes 1)))
            (unless (memq stage '(cancel-early cancel-wait missing send-failure zero-cap))
              (should done)
              (should (equal (plist-get decision :system-message) "ready"))))
        (niwa-request-cancel request)
        (when (and child (process-live-p child)) (delete-process child))
        (delete-directory root t)))))

(niwa-deftest niwa-hooks-run-event/invalid-matcher
  (:doc "an unusable matcher is reported and the event still runs")
  (let* ((root (make-temp-file "niwa-hooks-bad-matcher" t))
         (session (niwa-hooks-test--session root))
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "["
               :hooks ((:type elisp
                        :function niwa-hooks-test--deny-fn)))
              (:matcher "bash"
               :hooks ((:type elisp
                        :function niwa-hooks-test--rewrite-fn)))))))
         (niwa--warn-once-table (make-hash-table :test #'equal))
         warning)
    (unwind-protect
        (progn
          (niwa-test--with-captured-diagnostics warning
            ;; Twice, because the live defcustom layer is re-normalized on
            ;; every dispatch.
            (dotimes (_ 2)
              (let ((decision
                     (niwa-hooks-test--await
                      (lambda (cb)
                        (niwa-hooks-run-event
                         'PreToolUse
                         '(:tool-name "bash"
                           :tool-input (:command "echo old"))
                         cb session)))))
                ;; The usable group still decides; the broken one is
                ;; skipped rather than aborting the event.
                (should (equal decision
                               '(:updated-input
                                 (:command "echo rewritten")))))))
          (should (string-match-p "matcher" warning))
          (should (string-match-p "niwa-hook-rules" warning))
          ;; The live defcustom layer is re-normalized per event, so the
          ;; first dispatch warns and the second is demoted to a quiet
          ;; *Messages* line: splitting on the message leaves exactly
          ;; three fragments (one warning plus one demoted repeat).
          (should (= 3 (length
                        (split-string warning "not a valid regexp")))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/request-cancellation
  (:doc "request cancellation stops a command hook before delayed effects")
  (let* ((root (make-temp-file "niwa-hooks-command-cancel" t))
         (ready-file (file-name-concat root "ready"))
         (release-file (file-name-concat root "release"))
         (late-file (file-name-concat root "late"))
         (session (niwa-hooks-test--session root))
         (request (niwa-request--create :session session))
         ;; Inspect cancellation and replay late delivery directly, rather
         ;; than racing a slow-notice deadline against child startup.
         (niwa-hooks-slow-threshold 60)
         (niwa-hook-rules
          `((PreToolUse
             ((:matcher "bash"
               :hooks
               ((:type command
                 :command
                 ,(format "printf '%%s' \"$$\" > %s; while [ ! -e %s ]; do sleep 0.01; done; printf late > %s"
                          (shell-quote-argument ready-file)
                          (shell-quote-argument release-file)
                          (shell-quote-argument late-file))
                 :timeout 30)))))))
         callback-called messages slow-timer pid)
    (unwind-protect
        (progn
          (skip-unless (not (eq system-type 'windows-nt)))
          (niwa-test--with-captured-messages messages
            (cl-letf* ((schedule (symbol-function 'run-at-time))
                       ((symbol-function 'run-at-time)
                        (lambda (seconds repeat function &rest args)
                          (let ((timer (apply schedule seconds repeat function args)))
                            (when (eql seconds niwa-hooks-slow-threshold)
                              (setq slow-timer timer))
                            timer))))
              (niwa-hooks-run-event
               'PreToolUse '(:tool-name "bash")
               (lambda (_) (setq callback-called t))
               session nil request))
            (niwa-test--await 5 "hook child writes ready pid"
              (when-let* ((attributes (file-attributes ready-file)))
                (> (file-attribute-size attributes) 0)))
            (setq pid (string-to-number
                       (with-temp-buffer
                         (insert-file-contents ready-file)
                         (buffer-string))))
            (should (> pid 0))
            (should (memq slow-timer (default-toplevel-value 'timer-list)))
            (niwa-request-drain-cancellers request)
            (niwa-test--await 5 "cancelled hook child exits"
              (let ((attributes (process-attributes pid)))
                (or (null attributes) (equal "Z" (alist-get 'state attributes)))))
            (should-not (memq slow-timer (default-toplevel-value 'timer-list)))
            ;; Even a notice already dequeued when cancellation happened must
            ;; be fenced.  No wall-clock sleep is needed to deliver it.
            (apply (timer--function slow-timer) (timer--args slow-timer))
            (with-temp-file release-file))
          (should-not (file-exists-p late-file))
          ;; The caller's continuation belongs to the torn-down request
          ;; and never runs, but the handler still settles: one log entry
          ;; and no slow notice for a child that is already dead.
          (should-not callback-called)
          (should-not (string-match-p "still running" messages))
          (let ((entry (car (last (niwa-session-hook-log session)))))
            (should (eq 'cancelled (plist-get entry :status)))
            (should (eq 'cancelled (plist-get entry :exit-status)))
            (should (numberp (plist-get entry :elapsed)))))
      (niwa-request-drain-cancellers request)
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/startup-cancellation
  (:quiet t)
  ,test
  (test)
  :doc "cancellation fences preparation and releases handles returned after teardown"
  (dolist (stage '(before environment input pipe child))
    (let* ((root (make-temp-file "niwa-hook-startup-" t))
           (session (niwa-hooks-test--session root))
           (request (niwa-request--create :session session))
           (niwa-hooks-slow-threshold nil)
           (niwa-hook-rules
            '((PreToolUse ((:matcher "bash"
                           :hooks ((:type command :command "sleep 5" :timeout 1)))))))
           children pipes timers prepared callback-called)
      (unwind-protect
          (progn
            (when (eq stage 'before) (niwa-request-cancel request))
            (cl-letf* ((environment (symbol-function 'niwa-hooks--command-process-environment))
                       (json (symbol-function 'niwa-hooks--event-json))
                       (pipe (symbol-function 'make-pipe-process))
                       (child (symbol-function 'make-process))
                       (timer (symbol-function 'run-at-time))
                       ((symbol-function 'niwa-hooks--command-process-environment)
                        (lambda (&rest args)
                          (setq prepared t)
                          (when (eq stage 'environment) (niwa-request-cancel request))
                          (apply environment args)))
                       ((symbol-function 'niwa-hooks--event-json)
                        (lambda (&rest args)
                          (when (eq stage 'input) (niwa-request-cancel request))
                          (apply json args)))
                       ((symbol-function 'make-pipe-process)
                        (lambda (&rest args)
                          (let ((proc (apply pipe args)))
                            (push proc pipes)
                            (when (eq stage 'pipe) (niwa-request-cancel request))
                            proc)))
                       ((symbol-function 'make-process)
                        (lambda (&rest args)
                          (let ((proc (apply child args)))
                            (push proc children)
                            (when (eq stage 'child) (niwa-request-cancel request))
                            proc)))
                       ((symbol-function 'run-at-time)
                        (lambda (&rest args)
                          (let ((value (apply timer args)))
                            (push value timers)
                            value))))
              (niwa-hooks-run-event
               'PreToolUse '(:tool-name "bash")
               (lambda (_) (setq callback-called t)) session nil request))
            (should-not callback-called)
            (when (eq stage 'before) (should-not prepared))
            (should (= (if (eq stage 'child) 1 0) (length children)))
            (should-not (cl-find-if #'process-live-p (append children pipes)))
            (dolist (timer timers)
              (should-not (memq timer timer-list)))
            (should (equal '(cancelled)
                           (mapcar (lambda (entry) (plist-get entry :status))
                                   (niwa-session-hook-log session)))))
        (niwa-request-cancel request)
        (dolist (proc (append children pipes))
          (when (process-live-p proc) (delete-process proc)))
        (dolist (timer timers) (cancel-timer timer))
        (delete-directory root t)))))

(niwa-deftest niwa-hooks-run-event/settled-child-release
  (:quiet t)
  ,test
  (test)
  :doc "settlement kills the child and arms the timeout before stdin"
  (let* ((order nil)
         (decisions 0)
         (children nil)
         (root (make-temp-file "niwa-hooks-child-release" t))
         (session (niwa-hooks-test--session root))
         (niwa-hooks-slow-threshold nil)
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "bash"
               :hooks ((:type command :command "sleep 5" :timeout 30))))))))
    (unwind-protect
        (progn
          (skip-unless (not (eq system-type 'windows-nt)))
          (cl-letf* ((real-make-process (symbol-function 'make-process))
                     ((symbol-function 'make-process)
                      (lambda (&rest args)
                        (car (push (apply real-make-process args) children))))
                     (real-run-at-time (symbol-function 'run-at-time))
                     ((symbol-function 'run-at-time)
                      (lambda (&rest args)
                        (push 'timer order)
                        (apply real-run-at-time args)))
                     ;; The child is already running when stdin fails, and
                     ;; killing its buffer would collect it on its own --
                     ;; which is what settlement must not depend on.
                     ((symbol-function 'process-send-string)
                      (lambda (&rest _)
                        (push 'stdin order)
                        (error "Broken pipe")))
                     (real-kill-buffer (symbol-function 'kill-buffer))
                     ((symbol-function 'kill-buffer)
                      (lambda (&optional buffer-or-name)
                        (let ((buffer (get-buffer (or buffer-or-name
                                                      (current-buffer)))))
                          ;; Only the hook's own buffers survive, so
                          ;; unrelated kills keep working.
                          (if (and buffer
                                   (string-search "niwa-hook"
                                                  (buffer-name buffer)))
                              t
                            (funcall real-kill-buffer buffer-or-name))))))
            (niwa-hooks-run-event
             'PreToolUse '(:tool-name "bash")
             (lambda (_) (cl-incf decisions)) session))
          (should children)
          (should-not (cl-find-if #'process-live-p children))
          ;; Other machinery may arm timers in this window, so the
          ;; invariant is that a timer preceded the write, not the exact
          ;; sequence.
          (should (eq 'timer (car (nreverse order))))
          (accept-process-output nil 0.05)
          (should (= 1 decisions)))
      (dolist (proc children)
        (when (process-live-p proc) (delete-process proc)))
      (dolist (buffer (buffer-list))
        (when (string-search "niwa-hook" (buffer-name buffer))
          (kill-buffer buffer)))
      (delete-directory root t)))

  :doc "an exit before stdin preserves the child's exit status"
  (let* ((root (make-temp-file "niwa-hooks-early-exit" t))
         (session (niwa-hooks-test--session root))
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "bash"
               :hooks ((:type command :command "exit 1" :fail-closed t))))))))
    (unwind-protect
        (cl-letf* ((make (symbol-function 'make-process))
                   (send (symbol-function 'process-send-string))
                   ((symbol-function 'make-process)
                    (lambda (&rest arguments)
                      ;; A startup failure may exit even before the wrapper reads.
                      (apply make
                             (plist-put arguments :command '("sh" "-c" "exit 1")))))
                   ((symbol-function 'process-send-string)
                    (lambda (process text)
                      ;; Hold the sentinel until the write observes the exit.
                      ;; This is the ordering a sufficiently fast child takes.
                      (when (equal (process-name process) "niwa-hook")
                        (set-process-sentinel process #'ignore)
                        (with-timeout (5 (ert-fail "Hook did not exit"))
                          (while (process-live-p process)
                            (accept-process-output process 0.01))))
                      (funcall send process text))))
          (should
           (equal (niwa-hooks-test--await
                   (lambda (callback)
                     (niwa-hooks-run-event
                      'PreToolUse '(:tool-name "bash") callback session)))
                  '(:continue nil :stop-reason "Hook exited with status 1"))))
      (delete-directory root t)))

  :doc "a timeout reports itself rather than the signal that stopped the child"
  ;; A blocking timeout legitimately reports to the echo area.
  (let* ((decision nil)
         (children nil)
         (root (make-temp-file "niwa-hooks-timeout-reason" t))
         (session (niwa-hooks-test--session root))
         (niwa-hooks-slow-threshold nil)
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "bash"
               :hooks ((:type command :command "sleep 5" :timeout 1
                        :fail-closed t))))))))
    (unwind-protect
        (progn
          (skip-unless (not (eq system-type 'windows-nt)))
          (cl-letf* ((real-make-process (symbol-function 'make-process))
                     ((symbol-function 'make-process)
                      (lambda (&rest args)
                        (car (push (apply real-make-process args) children)))))
            (niwa-hooks-run-event
             'PreToolUse '(:tool-name "bash")
             (lambda (value) (setq decision (or value 'settled))) session)
            (let ((deadline (+ (float-time) 5)))
              (while (and (null decision) (< (float-time) deadline))
                (accept-process-output nil 0.05))))
          (should decision)
          (should-not (cl-find-if #'process-live-p children))
          (should (string-match-p "timed out"
                                  (plist-get decision :stop-reason))))
      (dolist (proc children)
        (when (process-live-p proc) (delete-process proc)))
      (delete-directory root t)))

  :doc "a failure's raw output or exception text stays in the hook log"
  (pcase-dolist (`(,hook ,reason)
                 `(((:type command :command "cat >/dev/null; printf '[\"PRIVATE_MARKER\"]'")
                    "Hook output was not valid JSON")
                   ((:type elisp :function niwa-hooks-test--private-failure-fn)
                    "Hook function failed")))
    (let* ((root (make-temp-file "niwa-hooks-private-failure" t))
           (session (niwa-hooks-test--session root))
           (niwa-hooks-slow-threshold nil)
           (niwa-hook-rules
            `((PreToolUse ((:matcher "bash" :hooks ((,@hook :fail-closed t))))))))
      (unwind-protect
          (let ((decision (niwa-hooks-test--await
                           (lambda (callback)
                             (niwa-hooks-run-event
                              'PreToolUse '(:tool-name "bash") callback session)))))
            (should (equal decision (list :continue nil :stop-reason reason)))
            (should (string-search "PRIVATE_MARKER"
                                   (plist-get (car (niwa-session-hook-log session)) :error))))
        (delete-directory root t))))

  :doc "transport-deferred completion stays cancellable before the next handler"
  (dolist (cancel-p '(nil t))
    (let* ((root (make-temp-file "niwa-hooks-deferred" t))
           (next-file (file-name-concat root "next"))
           (session (niwa-hooks-test--session root))
           (request (niwa-request--create :session session))
           (niwa-transport--enabled-p t)
           (niwa-hooks-slow-threshold nil)
           (niwa-hook-rules
            `((PreToolUse
               ((:matcher "bash"
                 :hooks ((:type command :command "cat >/dev/null" :timeout 5)
                         (:type command :command
                          ,(format "cat >/dev/null; printf next > %s"
                                   (shell-quote-argument next-file)))))))))
           callback-called)
      (unwind-protect
          (progn
            (let ((niwa-transport--depth 1))
              (niwa-hooks-run-event
               'PreToolUse '(:tool-name "bash")
               (lambda (_) (setq callback-called t)) session nil request)
              (let ((deadline (+ (float-time) 2)))
                (while (and (not (cl-find 'hook-completion
                                         (hash-table-keys niwa-transport--pending)
                                         :key #'car-safe))
                            (< (float-time) deadline))
                  (accept-process-output nil 0.01)))
              (should (cl-find 'hook-completion
                               (hash-table-keys niwa-transport--pending)
                               :key #'car-safe))
              (should-not callback-called)
              (should-not (file-exists-p next-file))
              (when cancel-p (niwa-request-drain-cancellers request)))
            (let ((deadline (+ (float-time) 2)))
              (while (and (not cancel-p) (not callback-called)
                          (< (float-time) deadline))
                (accept-process-output nil 0.01)))
            (should (eq (not cancel-p) callback-called))
            (should (eq (not cancel-p) (file-exists-p next-file)))
            (should-not (cl-find 'hook-completion
                                 (hash-table-keys niwa-transport--pending)
                                 :key #'car-safe))
            (should (equal (if cancel-p '(cancelled) '(ok ok))
                           (mapcar (lambda (entry) (plist-get entry :status))
                                   (niwa-session-hook-log session)))))
        (niwa-request-drain-cancellers request)
        (delete-directory root t)))))

(niwa-deftest niwa-hooks-run-event/teardown-failure
  (:doc "a signalling teardown still settles the event")
  (let* ((root (make-temp-file "niwa-hooks-teardown-fail" t))
         (session (niwa-hooks-test--session root))
         (niwa-hooks-slow-threshold nil)
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "bash"
               :hooks ((:type command :command "sleep 5" :timeout 30)))))))
         (children nil)
         (decisions 0))
    (unwind-protect
        (progn
          (skip-unless (not (eq system-type 'windows-nt)))
          (cl-letf* ((real-make-process (symbol-function 'make-process))
                     ((symbol-function 'make-process)
                      (lambda (&rest args)
                        (car (push (apply real-make-process args) children))))
                     ;; Every deletion below fails, so the stderr pipe must be
                     ;; collected here too or it outlives the test.
                     (real-make-pipe-process (symbol-function 'make-pipe-process))
                     ((symbol-function 'make-pipe-process)
                      (lambda (&rest args)
                        (car (push (apply real-make-pipe-process args) children))))
                     ((symbol-function 'process-send-string)
                      (lambda (&rest _) (error "Broken pipe")))
                     (real-delete-process (symbol-function 'delete-process))
                     ((symbol-function 'delete-process)
                      (lambda (&rest _) (error "Sentinel exploded"))))
            (niwa-test--with-captured-diagnostics nil
              (niwa-hooks-run-event
               'PreToolUse '(:tool-name "bash")
               (lambda (_) (cl-incf decisions)) session))
            (should (= 1 decisions))
            ;; Restore before the teardown below needs it.
            (fset 'delete-process real-delete-process)))
      (dolist (proc children)
        (when (process-live-p proc) (delete-process proc)))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-context-audit-records
  (:quiet t :doc "attributes merged context to handlers in execution order")
  (let* ((root (make-temp-file "niwa-hooks-context-audit" t))
         (session (niwa-hooks-test--session root))
         (niwa-hook-rules nil))
    (setf (niwa-session-hook-rules session)
          `((SubagentStart
             ((:matcher "explorer"
               :hooks ((:type elisp
                        :function niwa-hooks-test--first-context-fn
                        :source plugin
                        :plugin-name "ponytail")
                       (:type elisp
                        :function niwa-hooks-test--second-context-fn
                        :source project-file
                        :source-file ,(file-name-concat root "hooks.el")
                        :description "Inject project conventions")))))))
    (unwind-protect
        (let* ((decision
                (niwa-hooks-test--await
                 (lambda (cb)
                   (niwa-hooks-run-event
                    'SubagentStart '(:role "explorer") cb session))))
               (audits (niwa-hooks-context-audit-records
                        decision 'SubagentStart 'subagent-context t))
               (handlers (plist-get (car audits) :handlers)))
          (should (equal '("first" "second-a" "second-b")
                         (plist-get decision :additional-context)))
          (let* ((entries (niwa-hooks-context-entries decision 'SubagentStart))
                 (rendered (niwa-hooks-format-context entries)))
            (should (equal "ponytail" (plist-get (car entries) :plugin-name)))
            (dolist (entry (cdr entries))
              (should (equal (file-name-concat root "hooks.el")
                             (plist-get entry :source-file))))
            (should (string-search "source=\"plugin\"" rendered))
            (should (string-search "plugin=\"ponytail\"" rendered))
            (should (string-search (file-name-concat root "hooks.el") rendered))
            (should (string-search "second-a" rendered))
            (should (string-search "second-b" rendered)))
          (should-not (plist-member decision :hook-context-handlers))
          (should (= 1 (length audits)))
          (should (= 2 (length handlers)))
          (should (equal "ponytail"
                         (plist-get (car handlers) :plugin-name)))
          (should (equal 'plugin
                         (plist-get (car handlers) :source)))
          (should (equal "first reason"
                         (plist-get (car handlers) :reason)))
          (should (equal "Inject project conventions"
                         (plist-get (cadr handlers) :description)))
          (should (equal 'project-file
                         (plist-get (cadr handlers) :source)))
          (should-not (plist-member (cadr handlers) :reason))
          (should-not (plist-member (car audits) :context))
          (setcar (last (plist-get decision :additional-context)) "changed later")
          (dolist (entry (niwa-hooks-context-entries decision 'SubagentStart))
            (should-not (plist-get entry :source))
            (should-not (plist-get entry :source-file))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/session-start-log-source
  (:doc "logs whether SessionStart initializes or resumes a session")
  (let* ((root (make-temp-file "niwa-hooks-session-source" t))
         (session (niwa-hooks-test--session root))
         (niwa-hook-rules
          '((SessionStart
             ((:matcher "*"
               :hooks ((:type elisp
                        :function niwa-hooks-test--context-fn))))))))
    (unwind-protect
        (progn
          (setf (niwa-session-save-path session)
                (file-name-as-directory root))
          (niwa-hooks-test--await
           (lambda (cb)
             (niwa-hooks-run-event
              'SessionStart '(:source "resume") cb session)))
          (niwa-hooks-test--await
           (lambda (cb)
             (niwa-hooks-run-event
              'SessionStart '(:source "startup") cb session)))
          (should
           (equal '("resume" "startup")
                  (mapcar (lambda (entry)
                            (plist-get entry :event-source))
                          (niwa-session-hook-log session))))
          (with-temp-buffer
            (insert-file-contents (file-name-concat root "hook-log.eld"))
            (should (equal "resume" (plist-get (read (current-buffer))
                                               :event-source)))
            (should (equal "startup" (plist-get (read (current-buffer))
                                                :event-source)))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/serial-mutation
		 (:doc "passes updated input from one hook to later hooks")
		 (let* ((root (make-temp-file "niwa-hooks-serial" t))
			(session (niwa-hooks-test--session root))
			(niwa-hooks-test--seen-event nil)
			(niwa-hook-rules
			 '((PreToolUse
			    ((:matcher "bash"
				       :hooks ((:type elisp
						      :function niwa-hooks-test--rewrite-fn)
					       (:type elisp
						      :function niwa-hooks-test--capture-fn))))))))
		   (unwind-protect
		       (progn
			 (niwa-hooks-test--await
			  (lambda (cb)
			    (niwa-hooks-run-event
			     'PreToolUse
			     '(:tool-name "bash" :tool-input (:command "echo old"))
			     cb session)))
			 (should (equal (plist-get niwa-hooks-test--seen-event
						   :tool-input)
					'(:command "echo rewritten"))))
		     (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/unified-elisp-engine
  (:doc "runs native then declarative Elisp with shared serial mutation")
  (let* ((root (make-temp-file "niwa-hooks-unified" t))
         (session (niwa-hooks-test--session root))
         (niwa-hooks-test--execution-order nil)
         (niwa-hooks-test--native-seen-event nil)
         (niwa-hooks-test--seen-event nil)
         (niwa-pre-tool-use-functions
          '(niwa-hooks-test--native-rewrite-fn))
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "bash"
               :hooks ((:type elisp
                        :function
                        niwa-hooks-test--declarative-capture-fn))))))))
    (unwind-protect
        (progn
          (niwa-hooks-test--await
           (lambda (cb)
             (niwa-hooks-run-event
              'PreToolUse
              '(:tool-name "bash" :tool-input (:command "original"))
              cb session)))
          (should (equal '(native declarative)
                         niwa-hooks-test--execution-order))
          (should (equal '(:command "native rewrite")
                         (plist-get niwa-hooks-test--seen-event
                                    :tool-input)))
          (should-not (plist-member niwa-hooks-test--native-seen-event
                                    :hook-handler))
          (should (plist-member niwa-hooks-test--seen-event
                                :hook-handler))
          (should (= 2 (length (niwa-session-hook-log session)))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/unified-elisp-errors
  (:doc "normalizes native and declarative malformed decisions once each")
  (let* ((root (make-temp-file "niwa-hooks-unified-error" t))
         (session (niwa-hooks-test--session root))
         (niwa-pre-tool-use-functions
          '(niwa-hooks-test--suppress-output-fn))
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "bash"
               :hooks ((:type elisp
                        :function niwa-hooks-test--suppress-output-fn)
                       (:type elisp
                        :function niwa-hooks-test--context-fn))))))))
    (unwind-protect
        (let ((decision
               (niwa-hooks-test--await
                (lambda (cb)
                  (niwa-hooks-run-event
                   'PreToolUse '(:tool-name "bash") cb session)))))
          (should (equal '("later")
                         (plist-get decision :additional-context)))
          (should (equal '(error error ok)
                         (mapcar (lambda (entry) (plist-get entry :status))
                                 (niwa-session-hook-log session)))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/unified-elisp-terminal
  (:quiet t :doc "a terminal native decision skips later declarative handlers")
  (let* ((root (make-temp-file "niwa-hooks-unified-terminal" t))
         (session (niwa-hooks-test--session root))
         (niwa-pre-tool-use-functions
          '(niwa-hooks-test--stop-fn))
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "bash"
               :hooks ((:type elisp
                        :function niwa-hooks-test--context-fn))))))))
    (unwind-protect
        (let ((decision
               (niwa-hooks-test--await
                (lambda (cb)
                  (niwa-hooks-run-event
                   'PreToolUse '(:tool-name "bash") cb session)))))
          (should-not (plist-get decision :continue))
          (should-not (plist-get decision :additional-context))
          (should (= 1 (length (niwa-session-hook-log session)))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/stale-ambient-context
		 (:doc "ignores stale non-struct request context when collecting rules")
		 (let* ((root (make-temp-file "niwa-hooks-stale" t))
			(session (niwa-hooks-test--session root))
			(niwa--current-request 'gs)
			(niwa--agent-invocation 'gs))
		   (unwind-protect
		       (let ((decision
			      (niwa-hooks-test--await
			       (lambda (cb)
				 (niwa-hooks-run-event
				  'UserPromptSubmit
				  '(:prompt "hello")
				  cb session)))))
			 (should-not decision))
		     (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/malformed-decision
		 (:doc "does not expose malformed native hook return values to callers")
		 (let* ((root (make-temp-file "niwa-hooks-malformed" t))
			(session (niwa-hooks-test--session root))
			(niwa-user-prompt-submit-functions
			 '(niwa-hooks-test--malformed-fn)))
		   (unwind-protect
		       (let ((decision
			      (niwa-hooks-test--await
			       (lambda (cb)
				 (niwa-hooks-run-event
				  'UserPromptSubmit
				  '(:prompt "hello")
				  cb session)))))
			 (should-not decision))
		     (delete-directory root t))))

(defun niwa-hooks-test--return-cancelled (_event)
  "Return a public hook value that looks like a teardown notification."
  'cancelled)

(niwa-deftest niwa-hooks-run-event/public-cancelled-result
  (:doc "a native or configured return cannot cancel the dispatcher's continuation")
  (let* ((root (make-temp-file "niwa-hooks-public-cancel" t))
         (session (niwa-hooks-test--session root))
         outcomes)
    (unwind-protect
        (progn
          (dolist (source '(native configured))
            (let* ((niwa-user-prompt-submit-functions
                    (when (eq source 'native) '(niwa-hooks-test--return-cancelled)))
                   (niwa-hook-rules
                    `((UserPromptSubmit
                       ((:hooks (,@(when (eq source 'configured)
                                     '((:type elisp :function niwa-hooks-test--return-cancelled)))
                                 (:type elisp :function niwa-hooks-test--declarative-capture-fn)))))))
                   niwa-hooks-test--execution-order)
              (niwa-hooks-run-event 'UserPromptSubmit '(:prompt "hello")
                                    (lambda (decision)
                                      (push (list 'callback decision) outcomes))
                                    session)
              (push (list source niwa-hooks-test--execution-order) outcomes)))
          (should (equal (nreverse outcomes)
                         '((callback nil) (native (declarative))
                           (callback nil) (configured (declarative))))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/malformed-symbol-decision
  (:doc "does not expose malformed non-keyword symbol decisions to callers")
  (let* ((root (make-temp-file "niwa-hooks-malformed-symbol" t))
         (session (niwa-hooks-test--session root))
         (niwa-user-prompt-submit-functions
          '(niwa-hooks-test--malformed-file-symbol-fn)))
    (unwind-protect
        (let ((decision
               (niwa-hooks-test--await
                (lambda (cb)
                  (niwa-hooks-run-event
                   'UserPromptSubmit
                   '(:prompt "hello")
                   cb session)))))
          (should-not decision))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/session-reminders
  (:quiet t :doc "queues model-visible reminders for blocking outcomes only")
  ,test
  (test)
  (let* ((root (make-temp-file "niwa-hooks-reminders" t))
         (session (niwa-hooks-test--session root)))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session)
          (setq-local niwa--current-request
                      (niwa-request--create :id "request-1"
                                               :session session))
          (let ((niwa-pre-tool-use-functions
                 '(niwa-hooks-test--deny-fn)))
            (niwa-hooks-test--await
             (lambda (cb)
               (niwa-hooks-run-event
                'PreToolUse
                '(:tool-name "bash" :tool-input (:command "echo hi"))
                cb session)))
            (let ((body
                   (plist-get
                    (cdar (plist-get niwa-reminders--turn-events :items))
                    :body)))
              (should (string-match-p "PreToolUse hook blocked" body))
              (should (string-match-p "blocked" body)))))
      (delete-directory root t)))
  (let* ((root (make-temp-file "niwa-hooks-reminders" t))
         (session (niwa-hooks-test--session root)))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session)
          (setq-local niwa--current-request
                      (niwa-request--create :id "request-1"
                                               :session session))
          (let ((niwa-post-tool-use-functions
                 '(niwa-hooks-test--system-message-fn)))
            (niwa-hooks-test--await
             (lambda (cb)
               (niwa-hooks-run-event
                'PostToolUse
                '(:tool-name "read" :tool-result "ok")
                cb session)))
            (should-not
             (plist-get niwa-reminders--turn-events :items))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/command
		 (:doc "runs command hooks, parses JSON stdout, and logs stderr privately")
		 (let* ((root (make-temp-file "niwa-hooks-command" t))
			(session (niwa-hooks-test--session root))
			(niwa-hook-rules
			 `((PreToolUse
			    ((:matcher "bash"
				       :hooks ((:type command
						      :command
						      ,(niwa-hooks-test--emacs-command
							"(princ \"{\\\"permissionDecision\\\":\\\"ask\\\",\\\"permissionDecisionReason\\\":\\\"review\\\"}\")")
						      :timeout 5))))))))
		   (unwind-protect
		       (let ((decision
			      (niwa-hooks-test--await
			       (lambda (cb)
				 (niwa-hooks-run-event
				  'PreToolUse
				  '(:tool-name "bash" :tool-input (:command "echo hi"))
				  cb session)))))
			 (should (equal decision
					'(:permission-reason "review"
							     :permission-decision ask)))
			 (should (= (length (niwa-session-hook-log session)) 1))
			 (should (equal (plist-get (car (niwa-session-hook-log session))
						   :stdout-preview)
					"{\"permissionDecision\":\"ask\",\
\"permissionDecisionReason\":\"review\"}")))
		     (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/command-output-cap
                         (:quiet t :doc "caps command hook output before returning block reasons")
                         (let* ((root (make-temp-file "niwa-hooks-command" t))
                                (session (niwa-hooks-test--session root))
                                (niwa-hooks-command-output-max-chars 16)
                                (niwa-hook-rules
                                 `((PreToolUse
                                    ((:matcher "bash"
                                               :hooks ((:type command
                                                              :command
                                                              ,(niwa-hooks-test--emacs-command
                                                                "(progn (princ (make-string 100 ?x)) (kill-emacs 2))")
                                                              :timeout 5))))))))
                           (unwind-protect
                               (let ((decision
                                      (niwa-hooks-test--await
                                       (lambda (cb)
                                         (niwa-hooks-run-event
                                          'PreToolUse
                                          '(:tool-name "bash" :tool-input (:command "echo hi"))
                                          cb session)))))
                                 (should (equal 'deny
                                                (plist-get decision :permission-decision)))
                                 (should (string-match-p
                                          "Hook output truncated at 16 character limit"
                                          (plist-get decision :permission-reason))))
                             (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/nonblocking-events-continue
		 (:doc "does not let unsupported stop decisions skip observer hooks")
		 (let* ((root (make-temp-file "niwa-hooks-observer" t))
			(session (niwa-hooks-test--session root))
			(niwa-hook-rules
			 '((PostToolUse
			    ((:matcher "read"
				       :hooks ((:type elisp
						      :function niwa-hooks-test--stop-fn)
					       (:type elisp
						      :function niwa-hooks-test--context-fn))))))))
		   (unwind-protect
		       (let ((decision
			      (niwa-hooks-test--await
			       (lambda (cb)
				 (niwa-hooks-run-event
				  'PostToolUse
				  '(:tool-name "read" :result "ok")
				  cb session)))))
			 (should (equal (plist-get decision :additional-context)
					'("later"))))
		     (delete-directory root t))))


(niwa-deftest niwa-hooks-run-event/command-block
		 (:quiet t :doc "maps exit-code 2 to event-specific blocking decisions")
		 (let* ((root (make-temp-file "niwa-hooks-block" t))
			(session (niwa-hooks-test--session root))
			(niwa-hook-rules
			 `((UserPromptSubmit
			    ((:matcher "*"
				       :hooks ((:type command
						      :command
						      ,(niwa-hooks-test--emacs-command
							"(progn (princ \"blocked\") (kill-emacs 2))")
						      :timeout 5))))))))
		   (unwind-protect
		       (let ((decision
			      (niwa-hooks-test--await
			       (lambda (cb)
				 (niwa-hooks-run-event
				  'UserPromptSubmit
				  '(:prompt "hi")
				  cb session)))))
			 (should (equal decision
					'(:continue nil :stop-reason "blocked"))))
		     (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/sigint-is-not-exit-two
  (:quiet t :doc "normal exit 2 blocks, but SIGINT follows the failure policy")
  (let* ((root (make-temp-file "niwa-hooks-signal" t))
         (session (niwa-hooks-test--session root))
         outcomes)
    (unwind-protect
        (progn
          (dolist (case '(("exit 2") ("kill -INT $$") ("kill -INT $$" :fail-closed t)))
            (let* ((niwa-hook-rules
                    `((PreToolUse
                       ((:hooks ((:type command :command
                                  ,(concat "cat >/dev/null; " (car case)) ,@(cdr case))))))))
                   ;; Signal the process Emacs monitors, not a pipeline child
                   ;; whose parent translates SIGINT to normal exit 130.
                   (decision (cl-letf (((symbol-function 'niwa-hooks--command-process-command)
                                        (lambda (command _remote) (list "sh" "-c" command))))
                               (niwa-hooks-test--await
                                (lambda (cb)
                                  (niwa-hooks-run-event
                                   'PreToolUse '(:tool-name "bash") cb session)))))
                   (entry (car (last (niwa-session-hook-log session)))))
              (push (list decision entry) outcomes)))
          (pcase-let ((`((,blocked ,_) (,open ,open-log) (,closed ,closed-log))
                       (nreverse outcomes)))
            (should (eq 'deny (plist-get blocked :permission-decision)))
            (should-not open)
            (dolist (entry (list open-log closed-log))
              (should (eq 'error (plist-get entry :status))))
            (should (plist-member closed :continue))
            (should-not (plist-get closed :continue))
            (should (string-match-p "signal\\|interrupt" (plist-get closed :stop-reason)))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/local-stderr-settlement
  (:quiet t :doc "drains local stderr before settling a fast hook")
  (dolist (case '((nil nil) (8 nil) (nil t)))
    (let* ((cap (car case))
           (surviving-writer-p (cadr case))
           (root (make-temp-file "niwa-hooks-stderr" t))
           (session (niwa-hooks-test--session root))
           (spawn (symbol-function 'make-process))
           (accept (symbol-function 'accept-process-output))
           (stderr-polls 0)
           (niwa-hooks-command-output-max-chars cap)
           (expected (if cap
                         "local-bl\n... Hook output truncated at 8 character limit."
                       "local-block-reason"))
           (niwa-hook-rules
            '((UserPromptSubmit
               ((:hooks ((:type command
                          :command "cat >/dev/null; printf local-block-reason >&2; exit 2"
                          :timeout 5)))))))
           child done decision)
      (unwind-protect
          (cl-letf (((symbol-function 'make-process)
                     (lambda (&rest args)
                       (setq child (apply spawn args))))
                    ((symbol-function 'accept-process-output)
                     (lambda (&optional proc seconds millisec just-this-one)
                       (let ((result (funcall accept proc seconds millisec just-this-one)))
                         (if (and surviving-writer-p (processp proc)
                                  (string-prefix-p "niwa-hook-stderr" (process-name proc)))
                             (progn
                               ;; Preserve the real first read, then model a
                               ;; pipe continuously replenished by a descendant.
                               (cl-incf stderr-polls)
                               (should (< stderr-polls 25))
                               (sleep-for 0.01)
                               t)
                           result)))))
            (niwa-hooks-run-event
             'UserPromptSubmit '(:prompt "hi")
             (lambda (result) (setq decision result done t)) session)
            ;; Keep stderr pending, then deliver the real exit sentinel before
            ;; servicing its separate pipe, regardless of event-loop ordering.
            (with-timeout (5 (ert-fail "Timed out waiting for hook"))
              (while (process-live-p child)
                (accept-process-output child 0.05 nil t)))
            (unless done
              (funcall (process-sentinel child) child "finished\n"))
            (should done)
            (when surviving-writer-p
              (should (> stderr-polls 0)))
            (should (equal decision (list :continue nil :stop-reason expected)))
            (should (equal expected
                           (plist-get (car (niwa-session-hook-log session))
                                      :stderr-preview))))
        (delete-directory root t)))))

(niwa-deftest niwa-hooks-run-event/unannotated-command-origin
  (:quiet t :doc "fails closed instead of inferring where an unannotated command runs")
  (let* ((root (make-temp-file "niwa-hooks-unannotated" t))
         (marker (file-name-concat root "ran"))
         (session (niwa-hooks-test--session root))
         (niwa-hook-rules nil))
    (setf (niwa-session-hook-rules session)
          `((PreToolUse
             ((:matcher "bash"
               :hooks ((:type command
                        :command ,(format "touch %s"
                                          (shell-quote-argument marker)))))))))
    (unwind-protect
        (let ((decision
               (niwa-hooks-test--await
                (lambda (cb)
                  (niwa-hooks-run-event
                   'PreToolUse
                   '(:tool-name "bash" :tool-input (:command "echo hi"))
                   cb session)))))
          (should (eq 'deny (plist-get decision :permission-decision)))
          (should (equal "Hook command could not be matched to this execution host"
                         (plist-get decision :permission-reason)))
          (should (string-search
                   "execution origin"
                   (plist-get (car (niwa-session-hook-log session)) :error)))
          (should-not (file-exists-p marker)))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/project-command-cwd
		 (:doc "runs project-sourced command hooks from the workspace root")
		 (let* ((root (file-name-as-directory
			       (make-temp-file "niwa-hooks-project-cwd" t)))
			(subdir (file-name-as-directory
				 (file-name-concat root "subdir")))
			session
			(niwa-hook-rules nil))
		   (unwind-protect
		       (progn
			 (make-directory subdir t)
			 (setq session
			       (niwa-session-create
				"hooks-test"
				(niwa-hooks-test--workspace root)
				subdir))
			 (setf
			  (niwa-session-hook-rules session)
			  `((PreToolUse
			     ((:matcher "bash"
				:hooks ((:type command
					 :command
					 ,(niwa-hooks-test--emacs-command
					   "(princ default-directory)")
					 :source project-file
					 :source-root ,root
					 :timeout 5)))))))
			 (niwa-hooks-test--await
			  (lambda (cb)
			    (niwa-hooks-run-event
			     'PreToolUse
			     (niwa-hooks-event-plist
			      'PreToolUse session (niwa-session-workspace session)
			      :cwd subdir
			      :tool-name "bash"
			      :tool-input '(:command "echo hi"))
			     cb session)))
			 (should
			  (file-equal-p
			   (directory-file-name
			    (string-trim
			     (plist-get (car (niwa-session-hook-log session))
					:stdout-preview)))
			   (directory-file-name root))))
			     (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/plugin-command-cwd
  (:quiet t :doc "loads plugin code by root and reads context from conversation cwd")
  (let* ((root (make-temp-file "niwa-hooks-plugin-context" t))
         (workspace-root (file-name-concat root "workspace"))
         (subdir (file-name-as-directory
                  (file-name-concat workspace-root "conversation")))
         (plugin-root (file-name-as-directory (file-name-concat root "plugin")))
         (script (file-name-concat plugin-root "context.el"))
         (niwa-hook-rules nil)
         (niwa-hooks-persist-log nil)
         (process-environment (copy-sequence process-environment))
         session)
    (unwind-protect
        (progn
          (make-directory subdir t)
          (make-directory plugin-root t)
          (with-temp-file (file-name-concat subdir "context.txt")
            (insert "workspace context"))
          (with-temp-file (file-name-concat plugin-root "context.txt")
            (insert "plugin context"))
          (with-temp-file script
            (insert
             "(require 'json)\n"
             "(princ (json-encode\n"
             " `((hookSpecificOutput .\n"
             "    ((hookEventName . \"SessionStart\")\n"
             "     (additionalContext . ,(with-temp-buffer\n"
             "                             (insert-file-contents \"context.txt\")\n"
             "                             (buffer-string))))))))\n"))
          (setq session (niwa-session-create
                         "plugin-cwd"
                         (niwa-hooks-test--workspace workspace-root) subdir))
          (setf (niwa-session-hook-rules session)
                `((SessionStart
                   ((:hooks
                     ((:type command :source plugin
                       :plugin-root ,plugin-root
                       :plugin-data ,(file-name-concat root "data")
                       :command
                       ,(niwa-hooks-test--emacs-command
                         "(load (expand-file-name \"context.el\" (getenv \"CLAUDE_PLUGIN_ROOT\")) nil t)"))))))))
          (let ((decision
                 (niwa-hooks-test--await
                  (lambda (cb)
                    (niwa-hooks-run-event
                     'SessionStart
                     (niwa-hooks-event-plist 'SessionStart session)
                     cb session)))))
            (should (equal '("workspace context")
                           (plist-get decision :additional-context)))
            (should (eq 'ok (plist-get (car (niwa-session-hook-log session))
                                      :status)))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/remote-command-origin
  (:doc "dispatches remote project and local user/plugin commands by origin")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-remote-origin" t)))
         (subdir (file-name-as-directory (file-name-concat root "subdir")))
         (remote-root (format "/niwamock:%s:%s"
                              (system-name) root))
         (remote-subdir (concat remote-root "subdir/"))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-local-user" t)))
         (plugin-root (file-name-as-directory
                       (file-name-concat user-dir ".agents" "plugins" "repo")))
         (project-plugin-local-root
          (file-name-as-directory
           (file-name-concat root ".niwa" "plugins" "target")))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins"))
         (niwa-hook-rules nil)
         (niwa-hooks-persist-log nil)
         (niwa-hooks-command-output-max-chars 16)
         (niwa-hooks-require-project-trust nil)
         (process-environment (copy-sequence process-environment))
         (spawn (symbol-function 'make-process))
         workspace session)
    (unwind-protect
        (niwa-test--with-local-shell-tramp nil
          (make-directory subdir t)
          (make-directory (file-name-concat root ".niwa") t)
          (make-directory (file-name-concat plugin-root "hooks") t)
          (make-directory (file-name-concat project-plugin-local-root "hooks") t)
          (with-temp-file (file-name-concat user-dir "hooks.json")
            (insert
             (format
              "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":[{\"type\":\"command\",\"command\":%s}]}]}}"
              (json-encode-string
               "pwd > user-pwd; cat > user-input.json"))))
          (with-temp-file (file-name-concat root ".niwa" "hooks.json")
            (insert
             (format
              "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":[{\"type\":\"command\",\"command\":%s},{\"type\":\"elisp\",\"function\":\"niwa-hooks-test--capture-elisp-origin\"}]}]}}"
              (json-encode-string
               (concat "pwd > project-pwd; cat > project-input.json; "
                       "printf remote-stderr-with-extra-output >&2")))))
          (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
            (insert
             (format
              "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":[{\"type\":\"command\",\"command\":%s}]}]}}"
              (json-encode-string
               (concat
                "pwd > plugin-pwd; "
                "printf '%s|%s' \"$NIWA_PLUGIN_ROOT\" "
                "\"${NIWA_PLUGIN_DATA-unset}\" > plugin-env; "
                "cat > plugin-input.json")))))
          (with-temp-file
              (file-name-concat project-plugin-local-root "hooks" "hooks.json")
            (insert
             (format
              "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\",\"hooks\":[{\"type\":\"command\",\"command\":%s}]}]}}"
              (json-encode-string
               (concat
                "pwd > project-plugin-pwd; "
                "printf '%s|%s' \"$NIWA_PLUGIN_ROOT\" "
                "\"$NIWA_PLUGIN_DATA\" > project-plugin-env; "
                "cat > project-plugin-input.json")))))
          (niwa-hooks-test--write-plugin-manifest
           plugin-root
           "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
          (niwa-hooks-test--write-plugin-manifest
           project-plugin-local-root
           "{\"name\":\"target-demo\",\"hooks\":\"hooks/hooks.json\"}")
          (setq workspace (niwa-hooks-test--workspace remote-root)
                session (niwa-session-create
                         "remote-hooks" workspace remote-subdir)
                niwa-hooks-test--elisp-origin nil)
          (let ((niwa--session session))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
              (niwa-plugins-enable "demo" workspace)
              (niwa-plugins-enable "target-demo" workspace)))
          (cl-letf (((symbol-function 'make-process)
                     (lambda (&rest args)
                       (let ((child (apply spawn args))
                             (stderr (plist-get args :stderr)))
                         (when (and (equal "niwa-hook" (plist-get args :name))
                                    (bufferp stderr)
                                    (string-match-p
                                     "remote-stderr-with-extra-output"
                                     (car (last (plist-get args :command)))))
                           ;; TRAMP drains stderr after the supplied sentinel.
                           ;; Force that ordering even if the pipe read was early.
                           (add-function
                            :around (process-sentinel child)
                            (lambda (sentinel proc event)
                              (when (buffer-live-p stderr)
                                (with-current-buffer stderr (erase-buffer)))
                              (funcall sentinel proc event)
                              (when (buffer-live-p stderr)
                                (with-current-buffer stderr
                                  (insert "remote-stderr-with-extra-output"))))))
                         child))))
            (niwa-hooks-test--await
             (lambda (cb)
               (niwa-hooks-run-event
                'PreToolUse
                (niwa-hooks-event-plist
                 'PreToolUse session workspace
                 :tool-name "bash"
                 :tool-input '(:command "echo hi"))
                cb session workspace))))
          (cl-labels
              ((file-text (file)
                 (string-trim
                  (with-temp-buffer
                    (insert-file-contents file)
                    (buffer-string))))
               (read-input (file)
                 (with-temp-buffer
                   (insert-file-contents file)
                   (json-parse-buffer :object-type 'alist))))
            (should (file-equal-p root
                                  (file-text
                                   (file-name-concat root "project-pwd"))))
            (should (file-equal-p user-dir
                                  (file-text
                                   (file-name-concat user-dir "user-pwd"))))
            (should (file-equal-p plugin-root
                                  (file-text
                                   (file-name-concat plugin-root "plugin-pwd"))))
            (should
             (equal (concat plugin-root "|unset")
                    (file-text
                     (file-name-concat plugin-root "plugin-env"))))
            (should
             (file-equal-p
              subdir
              (file-text
               (file-name-concat subdir "project-plugin-pwd"))))
            (should
             (equal
              (concat project-plugin-local-root "|"
                      (file-name-concat root ".niwa" "state" "plugin-data"
                                        "target-demo"))
              (file-text
               (file-name-concat subdir "project-plugin-env"))))
            (dolist (input (list (read-input
                                  (file-name-concat root "project-input.json"))
                                 (read-input
                                  (file-name-concat user-dir "user-input.json"))
                                 (read-input
                                  (file-name-concat plugin-root
                                                    "plugin-input.json"))
                                 (read-input
                                  (file-name-concat
                                   subdir
                                   "project-plugin-input.json"))))
              (should (equal subdir (alist-get 'cwd input)))
              (should (equal root (alist-get 'workspace_root input)))
              (let ((target (alist-get 'execution_target input)))
                (should (equal "niwamock" (alist-get 'method target)))
                (should (equal (system-name) (alist-get 'host target)))))
            (should
             (equal remote-subdir
                    (plist-get
                     (plist-get niwa-hooks-test--elisp-origin :event)
                     :cwd)))
            (should-not
             (file-remote-p
              (plist-get niwa-hooks-test--elisp-origin
                         :default-directory)))
            (let ((entry
                   (cl-find-if
                    (lambda (item)
                      (eq 'project-file
                          (plist-get (plist-get item :handler) :source)))
                    (niwa-session-hook-log session))))
              (should (string-match-p
                       "Hook output truncated at 16 character limit"
                       (plist-get entry :stderr-preview))))))
      (delete-directory root t)
      (delete-directory user-dir t))))

(niwa-deftest niwa-hooks-run-event/foreign-command-target
  (:quiet t :doc "refuses a plugin command rooted on another remote target")
  (let* ((root (file-name-as-directory
                (make-temp-file "niwa-hooks-foreign" t)))
         (remote-root (format "/niwamock:%s:%s"
                              (system-name) root))
         (foreign-root (format "/niwamock:foreign:%s" root))
         (marker (file-name-concat root "foreign-ran"))
         session)
    (unwind-protect
        (niwa-test--with-local-shell-tramp '("foreign")
          (setq session
                (niwa-session-create
                 "remote-hooks"
                 (niwa-hooks-test--workspace remote-root)
                 remote-root))
          (setf
           (niwa-session-hook-rules session)
           `((PreToolUse
              ((:matcher "bash"
                :hooks ((:type command
                         :source plugin
                         :plugin-root ,foreign-root
                         :plugin-data ,(file-name-concat foreign-root "data")
                         :command ,(format "touch %s; cat >/dev/null"
                                           (shell-quote-argument marker)))))))))
          (let ((decision
                 (niwa-hooks-test--await
                  (lambda (cb)
                    (niwa-hooks-run-event
                     'PreToolUse
                     (niwa-hooks-event-plist
                      'PreToolUse session nil
                      :tool-name "bash" :tool-input '(:command "echo hi"))
                     cb session)))))
            (should (eq 'deny (plist-get decision :permission-decision)))
            (should (equal "Hook command could not be matched to this execution host"
                           (plist-get decision :permission-reason)))
            ;; The raw host and path stay in the hook log only.
            (should-not (string-search "foreign" (format "%S" decision)))
            (should (string-search
                     "foreign"
                     (plist-get (car (niwa-session-hook-log session)) :error)))
            (should-not (file-exists-p marker))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/plugin-command-env
  (:quiet t :doc "runs plugin command hooks with compatibility env and creates data dir")
  (let* ((root (make-temp-file "niwa-hooks-plugin-env-ws" t))
         (user-dir (file-name-as-directory
                    (make-temp-file "niwa-hooks-plugin-env-user" t)))
         (plugin-root (file-name-as-directory
                       (file-name-concat user-dir ".agents" "plugins" "repo")))
         (niwa-user-dir user-dir)
         (niwa-plugin-install-directory
          (file-name-concat user-dir ".agents" "plugins"))
         (process-environment (copy-sequence process-environment))
         (session (niwa-hooks-test--session root))
         (workspace (niwa-session-workspace session))
         (data-dir (file-name-concat root ".niwa"
                                     "state" "plugin-data" "demo"))
         (env-command
          (niwa-hooks-test--emacs-command
           "(princ (format \"{\\\"systemMessage\\\":\\\"%s|%s|%s|%s|%s|%s\\\"}\" (getenv \"PLUGIN_ROOT\") (getenv \"CLAUDE_PLUGIN_ROOT\") (getenv \"PLUGIN_DATA\") (getenv \"CLAUDE_PLUGIN_DATA\") (getenv \"NIWA_PLUGIN_ROOT\") (getenv \"NIWA_PLUGIN_DATA\")))")))
    (unwind-protect
        (progn
          (niwa-hooks-test--clear-plugin-env)
          (make-directory (file-name-concat plugin-root "hooks") t)
          (with-temp-file (file-name-concat plugin-root "hooks" "hooks.json")
            (insert "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"bash\","
                    "\"hooks\":[{\"type\":\"command\",\"command\":"
                    (json-encode-string env-command)
                    "}]}]}}"))
          (niwa-hooks-test--write-plugin-manifest
           plugin-root
           "{\"name\":\"demo\",\"hooks\":\"hooks/hooks.json\"}")
          (cl-letf (((symbol-function 'yes-or-no-p)
                     (lambda (_prompt) t)))
            (niwa-plugins-enable "demo" workspace))
          (let* ((during-write :not-run)
                 (send (symbol-function 'process-send-string))
                 (decision
                  (cl-letf (((symbol-function 'process-send-string)
                             (lambda (process text)
                               (when (equal (process-name process) "niwa-hook")
                                 (setq during-write (getenv "NIWA_PLUGIN_ROOT")))
                               (funcall send process text))))
                    (niwa-hooks-test--await
                     (lambda (cb)
                       (niwa-hooks-run-event
                        'PreToolUse
                        '(:tool-name "bash" :tool-input (:command "echo hi"))
                        cb session))))))
            (should-not during-write)
            ;; A failed or unparsed run carries its reason in the decision.
            (ert-info ((format "Decision: %S" decision))
              (should
               (equal (mapconcat #'identity
                                 (list plugin-root
                                       plugin-root
                                       data-dir
                                       data-dir
                                       plugin-root
                                       data-dir)
                                 "|")
                      (plist-get decision :system-message))))
            (should (file-directory-p data-dir)))
          (niwa-plugins-disable "demo" workspace)
          (let* ((clean-command
                  (niwa-hooks-test--emacs-command
                   "(princ (if (or (getenv \"PLUGIN_ROOT\") (getenv \"CLAUDE_PLUGIN_ROOT\") (getenv \"PLUGIN_DATA\") (getenv \"CLAUDE_PLUGIN_DATA\") (getenv \"NIWA_PLUGIN_ROOT\") (getenv \"NIWA_PLUGIN_DATA\")) \"{\\\"systemMessage\\\":\\\"leaked\\\"}\" \"{\\\"systemMessage\\\":\\\"clean\\\"}\"))"))
                 (niwa-hook-rules
                  `((PreToolUse
                     ((:matcher "bash"
                       :hooks ((:type command
                                :command ,clean-command))))))))
            (let ((decision
                   (niwa-hooks-test--await
                    (lambda (cb)
                      (niwa-hooks-run-event
                       'PreToolUse
                       '(:tool-name "bash" :tool-input (:command "echo hi"))
                       cb session)))))
              (should (equal "clean"
                             (plist-get decision :system-message))))))
      (delete-directory root t)
      (delete-directory user-dir t))))

(niwa-deftest niwa-hooks-run-event/command-continuation-buffer
		 (:quiet t :doc "resumes later Elisp handlers in the original dispatch buffer")
		 (let* ((root (make-temp-file "niwa-hooks-continuation" t))
			(session (niwa-hooks-test--session root))
			(niwa-hooks-test--seen-buffer nil)
			(niwa-hook-rules
			 `((PostToolUse
			    ((:matcher "read"
				       :hooks ((:type command
						      :command
						      ,(niwa-hooks-test--emacs-command
							"(princ \"{\\\"systemMessage\\\":\\\"ok\\\"}\")")
						      :timeout 5)
					       (:type elisp
						      :function
						      niwa-hooks-test--buffer-fn))))))))
		   (unwind-protect
		       (with-temp-buffer
			 (let ((dispatch-buffer (current-buffer)))
			   (niwa-hooks-test--await
			    (lambda (cb)
			      (niwa-hooks-run-event
			       'PostToolUse
			       '(:tool-name "read" :result "ok")
			       cb session)))
			   (should (eq niwa-hooks-test--seen-buffer
				       dispatch-buffer))))
		     (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/early-closed-stdin
  (:quiet t :doc "a command closing stdin before input delivery cannot kill Emacs")
  (let* ((root (make-temp-file "niwa-hook-closed-input-" t))
         (session (niwa-hooks-test--session root))
         (niwa-hook-rules
          '((PreToolUse
             ((:hooks ((:type command :command "exec 0<&-; sleep .5; exit 1"
                        :fail-closed t))))))))
    (unwind-protect
        (cl-letf* ((send (symbol-function 'process-send-string))
                   ((symbol-function 'process-send-string)
                    (lambda (process text)
                      (when (equal (process-name process) "niwa-hook")
                        ;; Let a fast command close stdin before its event arrives.
                        (sleep-for .1))
                      (funcall send process text))))
          (should
           (equal (niwa-hooks-test--await
                   (lambda (callback)
                     (niwa-hooks-run-event
                      'PreToolUse '(:tool-name "bash") callback session)))
                  '(:continue nil :stop-reason "Hook exited with status 1"))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/fail-closed
		 (:quiet t :doc "command failures fail open by default and fail closed when requested")
		 (let* ((root (make-temp-file "niwa-hooks-fail" t))
			(session (niwa-hooks-test--session root)))
		   (unwind-protect
		       (let* ((open-decision
			       (let ((niwa-hook-rules
				      '((PreToolUse
					 ((:matcher "bash"
						    :hooks ((:type command
								   :command "exit 1"))))))))
				 (niwa-hooks-test--await
				  (lambda (cb)
				    (niwa-hooks-run-event
				     'PreToolUse '(:tool-name "bash") cb session)))))
			      (closed-decision
			       (let ((niwa-hook-rules
				      '((PreToolUse
					 ((:matcher "bash"
						    :hooks ((:type command
								   :command "exit 1"
								   :fail-closed t))))))))
				 (niwa-hooks-test--await
				  (lambda (cb)
				    (niwa-hooks-run-event
				     'PreToolUse '(:tool-name "bash") cb session))))))
			 (should-not open-decision)
			 (should (equal closed-decision
					'(:continue nil
						    :stop-reason "Hook exited with status 1"))))
		     (delete-directory root t))))

(niwa-deftest niwa-hooks-run-dry
		 (:doc "reports matching hooks without executing them")
		 (let* ((root (make-temp-file "niwa-hooks-dry" t))
			(session (niwa-hooks-test--session root))
			(niwa-hook-rules
			 '((PreToolUse
			    ((:matcher "bash"
				       :hooks ((:type command :command "exit 99")
					       (:type elisp
						      :function niwa-hooks-test--deny-fn)))
			     (:matcher "read"
				       :hooks ((:type command :command "exit 99"))))))))
		   (unwind-protect
		       (let ((result
			      (niwa-hooks-run-dry
			       'PreToolUse
			       '(:tool-name "bash")
			       session)))
			 (should (eq (plist-get result :event) 'PreToolUse))
			 (should (equal (plist-get result :matcher-target) "bash"))
			 (should (= (plist-get result :handler-count) 2))
			 (should-not (niwa-session-hook-log session)))
		     (delete-directory root t))))

(niwa-deftest niwa-hooks-log-persistence
		 (:doc "persists sanitized hook log entries under the session directory")
		 (let* ((root (file-name-as-directory
			       (make-temp-file "niwa-hooks-log" t)))
			(session (niwa-hooks-test--session root))
			(niwa-hook-rules
			 '((PreToolUse
			    ((:matcher "bash"
				       :hooks ((:type elisp
						      :function niwa-hooks-test--rewrite-fn))))))))
		   (unwind-protect
		       (progn
			 (setf (niwa-session-save-path session) root)
			 (niwa-hooks-test--await
			  (lambda (cb)
			    (niwa-hooks-run-event
			     'PreToolUse '(:tool-name "bash") cb session)))
			 (let ((file (niwa-hooks-log-path session)))
			   (should (file-readable-p file))
			   (with-temp-buffer
			     (insert-file-contents file)
			     (goto-char (point-min))
			     (let ((entry (read (current-buffer))))
			       (should (eq (plist-get entry :event) 'PreToolUse))
			       (should (eq (plist-get entry :status) 'ok))))))
		     (delete-directory root t))))

(niwa-deftest niwa-hooks-surface-blocking-decision
		 (:doc "surfaces blocking hook decisions and system messages to the user")
  ,test
  (test)
		 (let* ((root (make-temp-file "niwa-hooks-surface" t))
			(session (niwa-hooks-test--session root))
			(messages nil)
			(niwa-hooks-slow-threshold nil)
			(niwa-hook-rules
			 '((PreToolUse
			    ((:matcher "read"
				       :hooks ((:type elisp
						      :function niwa-hooks-test--deny-fn))))))))
		   (unwind-protect
		       (cl-letf (((symbol-function 'message)
				  (lambda (fmt &rest args)
				    (push (apply #'format fmt args) messages))))
			 (niwa-hooks-test--await
			  (lambda (cb)
			    (niwa-hooks-run-event
			     'PreToolUse '(:tool-name "read") cb session)))
			 (should (member (format "niwa [%s]: PreToolUse hook blocked: blocked" root)
					 messages)))
		     (delete-directory root t)))
		 (let* ((root (make-temp-file "niwa-hooks-surface" t))
			(session (niwa-hooks-test--session root))
			(messages nil)
			(niwa-hooks-slow-threshold nil)
			(niwa-hook-rules
			 '((PostToolUse
			    ((:matcher "read"
				       :hooks ((:type elisp
						      :function niwa-hooks-test--notify))))))))
		   (unwind-protect
		       (cl-letf (((symbol-function 'niwa-hooks-test--notify)
                          (lambda (_event)
                            '(:system-message "formatted result")))
                         ((symbol-function 'message)
				  (lambda (fmt &rest args)
				    (push (apply #'format fmt args) messages))))
			 (niwa-hooks-test--await
			  (lambda (cb)
			    (niwa-hooks-run-event
			     'PostToolUse '(:tool-name "read") cb session)))
			 (should (member "niwa: PostToolUse hook: formatted result"
					 messages)))
		     (delete-directory root t))))

(niwa-deftest niwa-hooks-run-event/slow-progress (:quiet t)
  ,test
  (test)
  :doc "slow progress restores request status without disturbing composer or agent"
  (let* ((root (make-temp-file "niwa-hooks-progress" t))
         (session (niwa-hooks-test--session root))
         (niwa-hooks-slow-threshold 1)
         (niwa-view-spinner-animate nil)
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "read"
               :hooks ((:type elisp :function ignore)))))))
         slow-callback handler-finish hook-result)
    (unwind-protect
        (niwa-view-test--with-buffers
          (setf (niwa-session-agent-registry session)
                (list (cons "/root/worker"
                            (niwa-agent-record--create
                             :id "worker" :path "/root/worker"
                             :parent-path "/root" :activity 'running))))
          (with-current-buffer data-buf
            (setq-local niwa--session session)
            (setq-local niwa--current-request
                        (niwa-request--create
                         :session session :started-at (current-time))))
          (with-current-buffer view-buf
            (niwa-view--start-spinner "Working...")
            (niwa-view-test--insert-composer-draft
             "> quoted\nsecond line" 4))
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (_seconds _repeat function &rest args)
                       (setq slow-callback
                             (lambda () (apply function args)))
                       nil))
                    ((symbol-function 'niwa-hooks--run-handlers)
                     (lambda (_event _handlers _payload _session _request
                              _context callback _dispatch-buffer)
                       (setq handler-finish callback))))
            (with-current-buffer data-buf
              (niwa-hooks-run-event
               'PreToolUse '(:tool-name "read")
               (lambda (decision) (setq hook-result decision)) session))
            (should slow-callback)
            (funcall slow-callback)
            (with-current-buffer view-buf
              (should (equal "> quoted\nsecond line"
                             (niwa-view-composer-draft-text)))
              (should (= 4 (niwa-view-test--composer-point-offset)))
              (let ((rail (niwa-view-test--rail-text)))
                (should (string-match-p "Running PreToolUse hook" rail))
                ;; Agents are counted by the background-work panel, not the rail.
                (should-not (string-match-p "agent" rail))))
            (funcall handler-finish nil)
            (with-current-buffer view-buf
              (should (equal "> quoted\nsecond line"
                             (niwa-view-composer-draft-text)))
              (should (= 4 (niwa-view-test--composer-point-offset)))
              (should (equal "Working..." niwa-view--spinner-status))
              (should (eq 'request niwa-view--spinner-owner)))
            (should-not hook-result)))
      (delete-directory root t)))

  :doc "announces completion after the slow notice, and only then"
  (let* ((root (make-temp-file "niwa-hooks-slow-echo" t))
         (session (niwa-hooks-test--session root))
         (niwa-hooks-slow-threshold 1)
         (niwa-hook-rules
          '((Stop ((:matcher "*"
                    :hooks ((:type elisp :function ignore)))))))
         surfaced slow-callback handler-finish)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_seconds _repeat function &rest args)
                     (setq slow-callback
                           (lambda () (apply function args)))
                     nil))
                  ((symbol-function 'niwa-hooks--run-handlers)
                   (lambda (_event _handlers _payload _session _request
                            _context callback _dispatch-buffer)
                     (setq handler-finish callback)))
                  ((symbol-function 'niwa-hooks--surface)
                   (lambda (text) (push text surfaced))))
          ;; The slow notice is a bare echo; completion must overwrite it
          ;; so a lingering notice reliably means the hook never settled.
          (niwa-hooks-run-event
           'Stop '(:status "completed") #'ignore session)
          (funcall slow-callback)
          (should (cl-some (lambda (text)
                             (string-match-p "still running" text))
                           surfaced))
          (funcall handler-finish nil)
          (should (cl-some (lambda (text)
                             (string-match-p "hook finished" text))
                           surfaced))
          ;; A hook that settles before the threshold stays silent.
          (setq surfaced nil slow-callback nil handler-finish nil)
          (niwa-hooks-run-event
           'Stop '(:status "completed") #'ignore session)
          (funcall handler-finish nil)
          (should-not (cl-some (lambda (text)
                                 (string-match-p "hook finished" text))
                               surfaced)))
      (delete-directory root t)))

  :doc "normal events without handlers create neither telemetry nor progress"
  (let* ((root (make-temp-file "niwa-hooks-no-progress" t))
         (session (niwa-hooks-test--session root))
         (niwa-hooks-slow-threshold 1)
         (niwa-hook-rules nil)
         telemetry result)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (&rest _args)
                     (ert-fail "Hook without handlers scheduled progress")))
                  ((symbol-function 'niwa-telemetry-start)
                   (lambda (_session event &rest props)
                     (push (cons event props) telemetry)
                     'span))
                  ((symbol-function 'niwa-telemetry-finish)
                   (lambda (_span &rest props)
                     (push (cons 'finish props) telemetry))))
          (niwa-hooks-run-event
           'PreToolUse '(:tool-name "read")
           (lambda (decision) (setq result decision)) session)
          (should-not result)
          (should-not telemetry))
      (delete-directory root t)))

  :doc "profiler events retain aggregate spans without handlers"
  (let* ((root (make-temp-file "niwa-hooks-profiled-empty" t))
         (session (niwa-hooks-test--session root))
         (niwa-hook-rules nil)
         telemetry)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-telemetry-detailed-p)
                   (lambda (_session) t))
                  ((symbol-function 'niwa-telemetry-start)
                   (lambda (_session event &rest props)
                     (push (cons event props) telemetry)
                     'span))
                  ((symbol-function 'niwa-telemetry-finish)
                   (lambda (_span &rest props)
                     (push (cons 'finish props) telemetry))))
          (niwa-hooks-run-event
           'PreToolUse '(:tool-name "read") #'ignore session)
          (should (equal 0
                         (plist-get (cdr (assq 'hook-event telemetry))
                                    :handler-count)))
          (should (assq 'finish telemetry)))
      (delete-directory root t)))

  :doc "a concurrent hook cannot lease another hook's temporary status"
  (let ((niwa-view-spinner-animate nil))
    (niwa-view-test--with-buffers
      (with-current-buffer view-buf
        (niwa-view--start-spinner "Working...")
        (niwa-view--update-spinner
         "Running PreToolUse hook..." (gensym "hook-progress-")))
      (with-current-buffer data-buf
        (should-not (niwa-hooks--progress-snapshot))))))

(defun niwa-hooks-test--slow-events (prepare &optional before-slow)
  "Run a slow PreToolUse hook and return (EVENTS OWNER STATUS).
PREPARE runs in the view buffer before the event; BEFORE-SLOW, when
given, runs there after the event starts and before the slow notice.  EVENTS
is the ordered list of status-transition and slow-status telemetry."
  (let* ((root (make-temp-file "niwa-hooks-slow-events" t))
         (session (niwa-hooks-test--session root))
         (niwa-hooks-slow-threshold 1)
         (niwa-view-spinner-animate nil)
         (niwa-hook-rules
          '((PreToolUse
             ((:matcher "read"
               :hooks ((:type elisp :function ignore)))))))
         slow-callback handler-finish records)
    (unwind-protect
        (niwa-view-test--with-buffers
          (with-current-buffer data-buf
            (setq-local niwa--session session))
          (with-current-buffer view-buf (funcall prepare))
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (_seconds _repeat function &rest args)
                       (setq slow-callback
                             (lambda () (apply function args)))
                       nil))
                    ((symbol-function 'niwa-hooks--run-handlers)
                     (lambda (_event _handlers _payload _session _request
                              _context callback _dispatch-buffer)
                       (setq handler-finish callback)))
                    ((symbol-function 'niwa-telemetry-record)
                     (lambda (_session event &rest props)
                       (when (memq event '(status-transition
                                           hook-slow-status-acquired
                                           hook-slow-status-released))
                         (push (pcase event
                                 ('status-transition
                                  (list event
                                        (and (plist-get props :owner) t)
                                        (plist-get props :status)))
                                 ('hook-slow-status-released
                                  (list event (plist-get props :restored)))
                                 (_ (list event)))
                               records)))))
            (with-current-buffer data-buf
              (niwa-hooks-run-event
               'PreToolUse '(:tool-name "read") #'ignore session))
            (when before-slow
              (with-current-buffer view-buf (funcall before-slow)))
            (funcall slow-callback)
            (funcall handler-finish nil)
            (with-current-buffer view-buf
              (list (nreverse records)
                    niwa-view--spinner-owner
                    niwa-view--spinner-status))))
      (delete-directory root t))))

(niwa-deftest niwa-hooks-slow-progress-sequence (:quiet t)
  ,test
  (test)
  :doc "request-owned progress is claimed, then restored, in telemetry order"
  (let ((result (niwa-hooks-test--slow-events
                 (lambda () (niwa-view--start-spinner "Working...")))))
    (should (equal '((status-transition t "Running PreToolUse hook...")
                     (hook-slow-status-acquired)
                     (status-transition t "Working...")
                     (hook-slow-status-released t))
                   (nth 0 result)))
    (should (equal "Working..." (nth 2 result)))
    (should (eq 'request (nth 1 result))))

  :doc "an idle view is never claimed"
  (should (equal '(nil nil nil)
                 (niwa-hooks-test--slow-events #'ignore)))

  :doc "a foreign owner's status is neither claimed nor restored"
  (let ((result (niwa-hooks-test--slow-events
                 (lambda ()
                   (niwa-view--start-spinner "Working...")
                   (niwa-view--update-spinner
                    "Other" (gensym "other-"))))))
    (should (equal "Other" (nth 2 result)))
    (should-not (assq 'hook-slow-status-acquired (nth 0 result))))

  :doc "a stale generation refuses the claim"
  (let ((result (niwa-hooks-test--slow-events
                 (lambda () (niwa-view--start-spinner "Working..."))
                 (lambda () (niwa-view--start-spinner "Newer")))))
    (should-not (assq 'hook-slow-status-acquired (nth 0 result)))
    (should (equal "Newer" (nth 2 result)))))

(provide 'test-niwa-hooks)
;;; test-niwa-hooks.el ends here
