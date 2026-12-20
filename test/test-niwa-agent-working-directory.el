;;; test-niwa-agent-working-directory.el --- Agent cwd integration -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the registered Agent provider tool through spawn and conversation
;; setup.  Only the final provider request is replaced; paths and state are real.

;;; Code:

(require 'gptel)
(require 'gptel-openai-responses)
(require 'json)
(require 'niwa-agent-control)
(require 'niwa-agent-conversation)
(require 'niwa-agent-exec)
(require 'niwa-agent-runtime)
(require 'niwa-agents)
(require 'niwa-claude-code-context)
(require 'niwa-context-delivery)
(require 'niwa-reminders)
(require 'niwa-session-artifacts)
(require 'niwa-session-persistence)
(require 'niwa-structs)
(require 'niwa-system)
(require 'niwa-tool-render-data)
(require 'niwa-tool-ui)
(require 'niwa-tools)
(require 'niwa-workspace)
(require 'niwa-tool-exec)
(require 'niwa-execution)
(require 'niwa-execution-telemetry)
(require 'niwa-turn)
(require 'niwa-execution-test-helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-execution-test-helpers"))
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(niwa-deftest niwa-agent-control-spawn/working-directory
  (:before-each (niwa-tools-register)
   :after-each (niwa-workspace-clear-registry)
   :quiet t)
  ,test
  (test)
  :doc "registered Agent dispatch isolates canonical cwd and inherits it through grandchildren"
  (let* ((root (file-name-as-directory (make-temp-file "niwa-agent-cwd-dispatch-" t)))
         (session-root (file-name-as-directory (file-name-concat root "session")))
         (child-root (file-name-as-directory (file-name-concat session-root "child")))
         (nested-root (file-name-as-directory (file-name-concat child-root "nested")))
         (alias (file-name-concat session-root "alias"))
         (linked-root (file-name-as-directory (make-temp-file "niwa-agent-linked-cwd-" t)))
         (linked-subdir (file-name-as-directory (file-name-concat linked-root "src")))
         (workspace (niwa-workspace-get-or-create 'project root root "cwd"))
         (session (niwa-session-create "main" workspace session-root))
         (parent (generate-new-buffer " *agent-cwd-dispatch-parent*"))
         (provider (niwa-tool-gptel-tool (niwa-tool-get "agent-start")))
         (rules '(("read" :path "/not-granted/**" :action deny)))
         (grants '((:path "/already-granted.txt" :access read)))
         launches)
    (unwind-protect
        (progn
          (make-directory nested-root t)
          (make-symbolic-link child-root alias)
          (with-temp-file (file-name-concat root "AGENTS.md")
            (insert "Root checkout rules: ROOT-ONLY-CWD-RULE.\n"))
          (dolist (args '(("init" "--initial-branch=main")
                          ("add" "AGENTS.md")
                          ("-c" "user.name=Cwd Test" "-c" "user.email=cwd@example.test"
                           "commit" "-m" "Initial cwd fixture")))
            (should (zerop (apply #'call-process "git" nil nil nil "-C" root args))))
          (should (zerop (call-process "git" nil nil nil "-C" root
                                      "worktree" "add" "-b" "cwd-linked" linked-root)))
          (make-directory linked-subdir)
          (with-temp-file (file-name-concat linked-root "AGENTS.md")
            (insert "Linked checkout rules: LINKED-ONLY-CWD-RULE.\n"))
          (with-current-buffer parent
            (setq-local niwa--session session niwa--workspace workspace
                        default-directory root gptel-tools (list provider)))
          (cl-letf (((symbol-function 'niwa-agent-exec-run)
                     (lambda (callback _role _description invocation buffer &optional _configure)
                       (push (list :callback callback :invocation invocation :buffer buffer) launches)
                       'provider-request)))
            (cl-labels
                ((launch (buffer task expected-cwd expected-directory &optional directory)
                   (let* ((args (list :task_name task :message "Inspect the local files."
                                      :role "" :context "" :model "" :effort ""
                                      :working_directory (or directory "")))
                          (before (length launches)) result)
                     (with-current-buffer buffer
                       (apply (gptel-tool-function provider)
                              (lambda (value &rest _) (setq result value))
                              (mapcar (lambda (arg)
                                        (plist-get args (intern (concat ":" (plist-get arg :name)))))
                                      (gptel-tool-args provider))))
                     (should (= (1+ before) (length launches)))
                     (let* ((path (gethash "path" (json-parse-string
                                                   (niwa-tool-render-data-strip result))))
                            (record (cdr (assoc path (niwa-session-agent-registry session))))
                            (invocation (plist-get (car launches) :invocation))
                            (child (plist-get (car launches) :buffer)))
                       (should (equal expected-cwd (niwa-agent-record-working-directory record)))
                       (should (equal expected-cwd (niwa-agent-invocation-working-directory invocation)))
                       (should (equal expected-cwd
                                      (buffer-local-value 'niwa--conversation-working-directory child)))
                       (should (equal expected-directory (buffer-local-value 'default-directory child)))
                       (should (equal expected-directory (niwa-conversation-working-directory session child)))
                       (should (eq session (buffer-local-value 'niwa--session child)))
                       (should (string-search
                                "Inspect the local files."
                                (decode-coding-string
                                 (niwa-session-artifacts-read-artifact
                                  session (niwa-agent-record-conversation-location record))
                                 'utf-8-unix)))
                       (should (equal session-root (niwa-session-working-directory session)))
                       child))))
              (let* ((child (launch parent "child" child-root child-root "child"))
                     (sibling (launch parent "sibling" nil session-root))
                     (inherited (launch child "inherited" child-root child-root))
                     (nested (launch child "nested" nested-root nested-root "nested")))
                (launch nested "deep" nested-root nested-root)
                ;; Canonicalize a real symlink as well as dot segments.
                (launch parent "absolute" child-root child-root
                        (file-name-concat alias "nested" ".."))
                (should (equal root (buffer-local-value 'default-directory parent)))
                (should-not (buffer-local-value 'niwa--conversation-working-directory parent))
                (should (equal session-root (buffer-local-value 'default-directory sibling)))
                (should (equal child-root (buffer-local-value 'default-directory child)))
                (should (equal "/root/child/inherited"
                               (niwa-agent-invocation-path
                                (buffer-local-value 'niwa--agent-invocation inherited))))
                (let ((linked (with-current-buffer parent
                                (let ((gptel-tools (cons (niwa-tool-gptel-tool (niwa-tool-get "read"))
                                                         gptel-tools)))
                                  (launch parent "linked" linked-subdir linked-subdir linked-subdir)))))
                  (with-current-buffer linked
                    (should (equal linked-root niwa--conversation-instruction-root))
                    (should (eq workspace niwa--workspace))
                    ;; Both simulated engines receive the linked child's frozen providers.
                    (setf (niwa-engine-info niwa--agent-invocation)
                          (plist-put (plist-put (niwa-engine-info niwa--agent-invocation)
                                                :buffer linked)
                                     :tools gptel-tools))
                    (let* ((context (niwa-system--make-context
                                     workspace linked-subdir session linked))
                           (native (niwa-claude-code-context-system
                                    niwa--agent-invocation "Agent instructions."))
                           (native-content
                            (mapconcat (lambda (part) (or (alist-get 'text part) ""))
                                       (niwa-claude-code-context-prompt
                                        niwa--agent-invocation
                                        [((type . "text") (text . "Inspect cwd."))]) "\n"))
                           (backend (let ((gptel--known-backends nil))
                                      (gptel-make-openai-responses "cwd-context" :key "test"
                                                                   :models '(cwd-test))))
                           (data (list :input [(:role "user" :content "Inspect cwd.")]))
                           (fsm (gptel-make-fsm
                                 :info (list :buffer linked :data data :tools gptel-tools
                                             :backend backend :model 'cwd-test
                                             :position (point-marker)))))
                      (should (eq session (niwa-system--context-session context)))
                      (niwa-context-delivery-stage fsm)
                      (should (seq-find
                               (lambda (entry) (eq 'context-environment (plist-get entry :type)))
                               (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)))
                      (niwa-reminders--handle-inject fsm)
                      (should (> (length (plist-get data :input)) 1))
                      (let ((delivered (mapconcat
                                        (lambda (message) (plist-get message :content))
                                        (append (plist-get data :input) nil) "\n")))
                        (should (equal "Agent instructions." native))
                        (dolist (text (list native-content delivered))
                          (should (string-search (concat "Working directory: " linked-subdir) text))
                          (should (string-search "LINKED-ONLY-CWD-RULE" text))
                          (should-not (string-search "ROOT-ONLY-CWD-RULE" text))
                          ;; Cwd selection must not detach session resources.
                          (should (string-search "`sessions://`" text)))))))
                ;; Validation failure must not reserve an identity or dispatch.
                (let ((before (length launches)) result)
                  (with-current-buffer child
                    (apply (gptel-tool-function provider)
                           (lambda (value &rest _) (setq result value))
                           (mapcar
                            (lambda (arg)
                              (plist-get '(:task_name "invalid" :message "Must not launch."
                                           :working_directory "missing")
                                         (intern (concat ":" (plist-get arg :name)))))
                            (gptel-tool-args provider))))
                  (should (string-prefix-p "Error:" result))
                  (should (string-search "does not exist" result))
                  (should (= before (length launches)))
                  (should-not (assoc "/root/child/invalid" (niwa-session-agent-registry session))))))
            ;; A child continues its answered turn for its sub-agents' RESULTs,
            ;; so answer each continuation too until every turn settles.
            (let (answered)
              (niwa-test--await 8 "The delegated turns did not settle"
                (progn
                  (dolist (launch launches)
                    (unless (memq launch answered)
                      (push launch answered)
                      (funcall (plist-get launch :callback) "Directory inspected.")))
                  (cl-every (lambda (entry)
                              (eq 'idle (niwa-agent-record-activity (cdr entry))))
                            (niwa-session-agent-registry session)))))
            (let* ((record (cdr (assoc "/root/child" (niwa-session-agent-registry session))))
                   (child (niwa-agent-record-conversation-buffer record))
                   (sibling (niwa-agent-record-conversation-buffer
                             (cdr (assoc "/root/sibling" (niwa-session-agent-registry session)))))
                   (send (niwa-tool-gptel-tool (niwa-tool-get "send-message")))
                   (before (length launches))
                   result)
              (with-current-buffer parent
                (apply (gptel-tool-function send)
                       (lambda (value &rest _) (setq result value))
                       (mapcar
                        (lambda (arg)
                          (plist-get '(:target "/root/child" :message "Inspect the retained cwd again."
                                       :working_directory "")
                                     (intern (concat ":" (plist-get arg :name)))))
                        (gptel-tool-args send))))
              (should result)
              (should (= (1+ before) (length launches)))
              (let ((invocation (plist-get (car launches) :invocation)))
                (should (equal child-root (niwa-agent-invocation-working-directory invocation)))
                (should (eq child (niwa-agent-invocation-buffer invocation))))
              (should (equal child-root (buffer-local-value 'default-directory child)))
              (should (equal child-root (niwa-conversation-working-directory session child)))
              (should (equal root (buffer-local-value 'default-directory parent)))
              (should (equal session-root (buffer-local-value 'default-directory sibling)))
              (should-not (buffer-local-value 'niwa--conversation-working-directory parent))
              (should-not (buffer-local-value 'niwa--conversation-working-directory sibling))
              (should (equal session-root (niwa-session-working-directory session)))
              (with-current-buffer child
                (apply (gptel-tool-function send)
                       (lambda (value &rest _) (setq result value))
                       (mapcar
                        (lambda (arg)
                          (plist-get '(:target "" :message "Mail to the parent."
                                       :working_directory "")
                                     (intern (concat ":" (plist-get arg :name)))))
                        (gptel-tool-args send))))
              (should (equal "Queued for /root."
                             (niwa-tool-render-data-strip result)))
              (funcall (plist-get (car launches) :callback) "Retained directory inspected."))))
      (dolist (launch launches)
        (let ((buffer (plist-get launch :buffer)))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (kill-buffer buffer))))
      (when (niwa-session-save-path session)
        (niwa-session-persistence-lock-release (niwa-session-save-path session)))
      (when (buffer-live-p parent) (kill-buffer parent))
      (delete-directory linked-root t)
      (delete-directory root t))))

(provide 'test-niwa-agent-working-directory)
;;; test-niwa-agent-working-directory.el ends here
