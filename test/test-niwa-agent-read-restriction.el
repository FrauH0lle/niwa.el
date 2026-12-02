;;; test-niwa-agent-read-restriction.el --- Child read authority -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the registered Agent, SendMessage and Read tools with real retained
;; conversations.  Replace only the final provider dispatch.

;;; Code:

(require 'gptel)
(require 'niwa-agent-control)
(require 'niwa-agent-exec)
(require 'niwa-agents)
(require 'niwa-hooks)
(require 'niwa-read-restriction)
(require 'niwa-session-persistence)
(require 'niwa-system)
(require 'niwa-tool-render-data)
(require 'niwa-tools)
(require 'niwa-workspace)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(defun niwa-agent-read-restriction-test--call (buffer name &rest args)
  "Call registered tool NAME with ARGS from BUFFER and return its text."
  (let ((tool (niwa-tool-gptel-tool (niwa-tool-get name))) result)
    (with-current-buffer buffer
      (apply (gptel-tool-function tool)
             (lambda (value &rest _) (setq result value))
             (mapcar (lambda (arg)
                       (plist-get args (intern (concat ":" (plist-get arg :name)))))
                     (gptel-tool-args tool))))
    (niwa-tool-render-data-strip result)))

(niwa-deftest niwa-agent-control-spawn/read-restriction
  (:before-each (niwa-tools-register)
   :after-each (niwa-workspace-clear-registry)
   :quiet t)
  (let* ((restricted ,restricted-p)
         (area (make-temp-file "niwa-agent-read-restriction-" t))
         (root (file-name-as-directory (file-name-concat area "workspace")))
         (linked (file-name-as-directory (file-name-concat area "linked")))
         (allowed (file-name-as-directory (file-name-concat linked "src")))
         (denied (file-name-as-directory (file-name-concat root "private")))
         (private-file (file-name-concat denied "hidden.txt"))
         (public-file (file-name-concat allowed "visible.txt"))
         (linked-instructions (file-name-concat linked "AGENTS.md"))
         (allowed-instructions (file-name-concat allowed "AGENTS.md"))
         (linked-local (file-name-concat allowed "AGENTS.local.md"))
         (workspace (niwa-workspace-get-or-create 'project root root "restricted"))
         (session (niwa-session-create "main" workspace root))
         (parent (generate-new-buffer " *agent-restriction-parent*"))
         (niwa-read-restriction-workspace-roots (list (list root allowed)))
         (niwa-read-restriction-host-denials (list denied))
         launches)
    (unwind-protect
        (progn
          (make-directory denied t)
          (should (zerop (call-process "git" nil nil nil "-C" root "init")))
          (should (zerop (call-process "git" nil nil nil "-C" root "worktree"
                                      "add" "--orphan" "-b" "linked" linked)))
          (make-directory allowed)
          (dolist (entry `((,public-file . "public fixture")
                           (,private-file . "private fixture")
                           (,linked-instructions . "linked-root fixture")
                           (,allowed-instructions . "allowed-instructions fixture")))
            (with-temp-file (car entry) (insert (cdr entry))))
          (make-symbolic-link private-file linked-local)
          (setf (niwa-session-permission-mode session) 'full-auto
                (niwa-session-source-text-p session) restricted
                (niwa-session-source-text-unattended-p session) restricted)
          (with-current-buffer parent
            (setq-local niwa--session session niwa--workspace workspace
                        default-directory root))
          (niwa-session-set-root-buffer session parent)
          (cl-letf (((symbol-function 'niwa-agent-exec-run)
                     (lambda (callback _role _description _invocation buffer)
                       (push (cons buffer callback) launches)
                       'provider-request)))
            (let ((result (niwa-agent-read-restriction-test--call
                           parent "Agent" :task_name "private" :message "Inspect."
                           :role "worker" :working_directory denied)))
              (if restricted
                  (progn
                    (should (string-search "Restricted read boundary" result))
                    (should-not launches))
                (should (string-search "/root/private" result))
                (funcall (cdar launches) "Done.")))
            (should (string-search
                     "/root/inspect"
                     (niwa-agent-read-restriction-test--call
                      parent "Agent" :task_name "inspect" :message "Inspect."
                      :role "worker" :working_directory allowed)))
            (let ((child (caar launches)))
              (should (eq session (buffer-local-value 'niwa--session child)))
              (should (equal allowed (buffer-local-value 'default-directory child)))
              (let ((instructions
                     (with-current-buffer child
                       (niwa-system-build-prompt '(:workspace-aware nil :components (workspace-config))
                        :workspace workspace :working-directory allowed :session niwa--session))))
                (should (string-search "allowed-instructions fixture" instructions))
                (if restricted
                    (progn
                      (should-not (string-search "linked-root fixture" instructions))
                      (should-not (string-search "private fixture" instructions)))
                  (should (string-search "linked-root fixture" instructions))
                  (should (string-search "private fixture" instructions))))
              (should (string-search
                       "public fixture"
                       (niwa-agent-read-restriction-test--call child "Read" :file_path public-file)))
              (let ((result (niwa-agent-read-restriction-test--call
                             child "Read" :file_path private-file)))
                (if restricted
                    (progn
                      (should (string-search "Restricted read boundary" result))
                      (should-not (string-search "private fixture" result)))
                  (should (string-search "private fixture" result))))
              (funcall (cdar launches) "Done.")
              (kill-buffer child)
              (should (string-search
                       "/root/inspect"
                       (niwa-agent-read-restriction-test--call
                        parent "SendMessage" :target "/root/inspect"
                        :message "Inspect again.")))
              (should (buffer-live-p (caar launches)))
              (should (eq session (buffer-local-value 'niwa--session (caar launches))))
              (should (string-search
                       (if restricted "Restricted read boundary" "private fixture")
                       (niwa-agent-read-restriction-test--call
                        (caar launches) "Read" :file_path private-file)))
              (funcall (cdar launches) "Done."))
            (when restricted
              (with-temp-buffer
                (setq-local niwa--session (niwa-session-create "foreign" workspace root)
                            niwa--workspace workspace default-directory root)
                (let ((foreign (current-buffer))
                      (before launches))
                  ;; A hook can settle after losing its originating buffer.
                  (cl-letf (((symbol-function 'niwa-hooks-run-event)
                             (lambda (event _payload callback &rest _)
                               (if (eq event 'UserPromptSubmit)
                                   (with-current-buffer foreign (funcall callback nil))
                                 (funcall callback nil)))))
                    (should (string-search
                             "Restricted read boundary"
                             (niwa-agent-read-restriction-test--call
                              parent "Agent" :task_name "foreign" :message "Inspect."))))
                  (should (eq before launches))))
              (let ((before launches)
                    (niwa-read-restriction-host-denials (list denied allowed)))
                (should (string-search
                         "Restricted read boundary"
                         (niwa-agent-read-restriction-test--call
                          parent "SendMessage" :target "/root/inspect" :message "Inspect again.")))
                (setf (niwa-session-working-directory session) denied)
                (should (string-search
                         "Restricted read boundary"
                         (niwa-agent-read-restriction-test--call
                          parent "Agent" :task_name "inherited" :message "Inspect.")))
                (should (eq before launches))))))
      (dolist (launch launches)
        (when (buffer-live-p (car launch))
          (with-current-buffer (car launch) (set-buffer-modified-p nil))
          (kill-buffer (car launch))))
      (niwa-session-set-root-buffer session nil)
      (kill-buffer parent)
      (delete-directory area t)))
  (restricted-p)
  :doc "Ordinary children can select either directory and read either file"
  nil
  :doc "Restricted children and retained turns keep the root session's read ceiling"
  t)

;;; test-niwa-agent-read-restriction.el ends here
