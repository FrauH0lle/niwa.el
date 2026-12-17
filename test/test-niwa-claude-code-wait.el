;;; test-niwa-claude-code-wait.el --- Native parent waits on a held child tool -*- lexical-binding: t -*-

;;; Commentary:
;; A real ACP parent waits while its retained child holds a read callback.

;;; Code:

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-claude-code)
(require 'niwa-claude-code-session)
(require 'niwa-tool-fs-read)

(niwa-deftest niwa--send-request/claude-child-held-tool-wait (:quiet t)
  (dolist (scenario '((release) (interrupt) (release . t) (interrupt . t)))
    (niwa-engine-test--with-claude-session
     :file-workspace (not (equal scenario '(release)))
     (let* ((decision (car scenario))
            (nested (cdr scenario))
            (path (if nested "/root/reader/helper" "/root/reader"))
            (file (file-name-concat root "evidence.txt"))
            (read (symbol-function 'niwa-tool-fs-read))
            record held held-origin)
       (write-region "CHILD-EVIDENCE-72851" nil file nil 'silent)
       (setf (niwa-session-agent-turn-capacity session) (if nested 2 1))
       (setq-local gptel-system-prompt "Retained child held-tool fixture"
                   gptel-tools (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                       '("agent-start" "wait-for-mail" "read")))
       (unwind-protect
           (cl-letf (((symbol-function 'niwa-tool-fs-read)
                      (lambda (callback args)
                        (setq held (cons callback args)
                              held-origin (niwa-current-origin))
                        nil))
                     ((symbol-function 'niwa-claude-code-launch)
                      (niwa-engine-test--claude-launch
                       (lambda (_system mcp _model _effort &optional id hook)
                         (let* ((parent (eq (current-buffer) buffer))
                                (branch (or parent (and nested (equal "/root/reader" (niwa-current-origin))))))
                           (list :meta `((hookCommand . ,hook) (preToolHook . t)
                                         (fixtureSessionId . ,(niwa-current-origin))
                                         (responseText . ,(if parent "Parent complete" "Child complete"))
                                         (toolBatches . ,(if branch
                                                             `[[((name . "agent-start") (id . "spawn")
                                                                 (args . ((task_name . ,(if parent "reader" "helper")) (message . "Read the evidence."))))]
                                                               [((name . "wait-for-mail") (id . "wait") (args . ((timeout_ms . 10000))))]]
                                                           `[[((name . "read") (id . "read") (args . ((file_path . ,file))))]])))))))))
             (niwa--insert-user-turn "Delegate a read and wait for its result")
             (niwa--send-request "Delegate a read and wait for its result")
             (niwa-test--await 8 "Held child Read and parent wait did not become ready"
               (and (niwa-agent-control-root-waiting-p session)
                    held
                    (or (not nested)
                        (equal "waiting"
                               (plist-get (cl-find "/root/reader" (niwa-agent-control-list-agents session)
                                                   :key (lambda (row) (plist-get row :path)) :test #'equal)
                                          :activity)))))
             (setq record (cdr (assoc path (niwa-session-agent-registry session))))
             (should (equal path held-origin))
             (should (niwa-turn-busy-p buffer))
             (should (niwa-agent-control-active-turn-p session))
             (should-error (niwa-agent-control-spawn session "overflow" "No capacity remains." #'ignore)
                           :type 'user-error)
             (pcase decision
               ('release (funcall read (car held) (cdr held)))
               ('interrupt (niwa-agent-control-interrupt session path)))
             (niwa-test--await 8 "Child settlement did not wake and settle its parent"
               (not (or (niwa-turn-busy-p buffer) (niwa-agent-control-active-turn-p session))))
             (should-not (niwa-agent-control-root-waiting-p session))
             (should (eq 'success (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
             (should (= 1 (niwa-session-turn-count session)))
             (should (= 2 (how-many "^#\\+begin_tool" (point-min) (point-max))))
             (should (eq (if (eq decision 'interrupt) 'interrupted 'completed)
                         (niwa-agent-record-settled-outcome record)))
             ;; A late delivery after interruption must not revive the child or parent.
             (when (eq decision 'interrupt)
               (ignore-errors (funcall read (car held) (cdr held))))
             (should (= 1 (niwa-session-turn-count session)))
             (with-current-buffer (niwa-agent-record-conversation-buffer record)
               (should (eq (and (string-search "CHILD-EVIDENCE-72851" (buffer-string)) t)
                           (eq decision 'release))))
             (let (replacement)
               (niwa-agent-control-spawn session "replacement" "Use the released capacity."
                                         (lambda (value) (setq replacement value)))
               (niwa-test--await 8 "Released child capacity was not reusable"
                 replacement)
               (should (eq 'success (plist-get replacement :outcome)))
               (niwa-agent-control-interrupt session "/root/replacement")
               (niwa-test--await 8 "Replacement interruption did not settle"
                 (not (niwa-agent-control-active-turn-p session)))
               (should (= 1 (niwa-session-turn-count session)))))
         (niwa-agent-control-teardown-session session))))))

(provide 'test-niwa-claude-code-wait)
;;; test-niwa-claude-code-wait.el ends here
