;;; test-niwa-resource-agents.el --- Agent inspection -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise live roster and result access through registered tools.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-chat)
(require 'niwa-execution)
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))
(require 'niwa-pipeline)
(require 'niwa-tools)
(require 'niwa-system)
(require 'niwa-view-markdown)

(defun niwa-resource-agents-test--call (success name &rest args)
  "Run NAME with ARGS and check expected SUCCESS."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 10 "Inspection did not settle" outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(niwa-deftest niwa-resource-agents-tree
  (:doc "The tree includes the owning root, live progress and the worker's own directory")
  (niwa-coordination-test--with-workspace
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Caller" workspace nil "here"))
      (let* ((cwd (file-name-concat root "checkout"))
             (record (niwa-agent-record--create
                      :path "/root/work" :role "worker" :activity 'waiting
                      :invocation (niwa-agent-invocation--create :started-at (current-time))
                      :working-directory cwd :settled-result "private payload")))
        (niwa-session--set-agent-registry niwa--session (list (cons "/root/work" record)))
        (let ((tree (niwa-resource-agents-test--call t "read" :file_path "sessions://current/agents/")))
          (dolist (field '("/root " "default" "/root/work " "worker" "waiting" "quiet_seconds"))
            (should (string-search field tree)))
          (should (string-search cwd tree))
          (should (string-search "sessions://here/agents/root/work" tree))
          (should-not (string-search "private payload" tree))
          (should (eq 'waiting (niwa-agent-record-activity record))))))))

(niwa-deftest niwa-resource-agents-child
  (:quiet t :doc "Child inspection uses the owning target and current turn, not a queued move")
  (niwa-coordination-test--with-workspace
    (niwa-test--with-local-shell-tramp '("agents")
      (let* ((native (file-name-concat root "target"))
             (remote (concat "/niwamock:agents:" native))
             (project (test-niwa-session-persistence--make-workspace remote))
             (owner (buffer-local-value 'niwa--session (niwa--chat-buffer "Owner" t project)))
             (path "/root/work")
             (cwd (file-name-as-directory (file-name-concat remote "active")))
             (turn (niwa-agent-invocation--create :path path :parent-session owner :working-directory cwd)))
        (make-directory cwd t)
        (niwa-session--set-agent-registry
         owner (list (cons path (niwa-agent-record--create
                                 :path path :role "worker" :activity 'running :invocation turn
                                 :working-directory (file-name-concat remote "next")))))
        (with-temp-buffer
          (setq-local niwa--session owner niwa--agent-invocation turn default-directory cwd)
          (let ((text (niwa-resource-agents-test--call t "read" :file_path "sessions://current/agents/")))
            (should (string-search (concat "sessions://" (niwa-session-session-id owner) "/agents/root/work") text))
            (should-not (string-search "/niwamock:" text))
            (should (string-search (file-name-concat native "active") text))
            (should-not (string-search "/next" text))))))))

(niwa-deftest niwa-resource-agents-result
  (:doc "A result link reads only the owner's latest settlement, even across a follow-up")
  (niwa-coordination-test--with-workspace
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Caller" workspace nil "here"))
      (let* ((record (niwa-agent-record--create
                      :path "/root/work" :role "worker" :activity 'idle
                      :settled-outcome 'completed :settled-result "{\"a/b\":\"first\"}"))
             (alias "sessions://current/agents/root/work#/a~1b"))
        (niwa-session--set-agent-registry niwa--session (list (cons "/root/work" record)))
        (let* ((tree (niwa-resource-agents-test--call t "read" :file_path "sessions://here/agents/"))
               (link (car (member "sessions://here/agents/root/work" (split-string tree)))))
          (should link)
          (should (string-search "first" (niwa-resource-agents-test--call t "read" :file_path link)))
          (should (string-search "first" (niwa-resource-agents-test--call t "read" :file_path alias)))
          (let ((attempt (niwa-resource-prepare 'read alias (list :session niwa--session))))
            (setf (niwa-agent-record-activity record) 'starting)
            (let ((status (plist-get (niwa-resource-execute attempt) :result)))
              (should (string-search "NOT READY" status))
              (should (string-search link status))
              (should-not (string-search "first" status))))
          (setf (niwa-agent-record-activity record) 'idle
                (niwa-agent-record-settled-result record) "{\"a/b\":\"second\"}")
          (should (string-search "second" (niwa-resource-agents-test--call t "read" :file_path alias)))
          (should (equal "{\"a/b\":\"second\"}" (niwa-agent-record-settled-result record))))))))

(niwa-deftest niwa-resource-agents-peer
  (:doc "Peer metadata links to activity, never private results or pending mail" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (buffer-local-value 'niwa--session (niwa--chat-buffer "Peer" t workspace)))
           (base (concat "sessions://" (niwa-session-session-id peer)))
           (link (concat base "/agents/"))
           (mail '((:wake t :body "queued mail")))
           (record (niwa-agent-record--create :path "/root/work" :role "worker" :activity 'idle
                                              :settled-outcome 'completed :settled-result "private"
                                              :mailbox mail)))
      (niwa-session--set-agent-registry peer (list (cons "/root/work" record)))
      (with-current-buffer caller
        (should (string-search link (niwa-resource-agents-test--call t "read" :file_path base)))
        (let* ((niwa-admission-lag-gate t)
               (niwa-admission--closed-since (float-time))
               (tree (niwa-resource-agents-test--call t "read" :file_path link)))
          (should (string-search "/root/work" tree))
          (should (string-search "delayed_by=editor lag" tree))
          (dolist (secret (list (concat link "root/work") "private" "queued mail"))
            (should-not (string-search secret tree))))
        (dolist (tail '("root/work" "root/work#/x" "root/absent"))
          (should (string-search "owning session" (niwa-resource-agents-test--call
                                                   nil "read" :file_path (concat link tail)))))
        (let ((hit (niwa-resource-agents-test--call t "glob" :pattern "root/*" :path link)))
          (should (string-search (concat link ":3") hit))
          (should (string-search "/root/work" hit))
          (should (equal hit (niwa-resource-agents-test--call t "grep" :pattern "worker" :path link)))
          (should-not (string-search (concat link "root/work") hit)))
        (let ((attempt (niwa-resource-prepare 'read link (list :session niwa--session))))
          (niwa-coordination-set-external-origin niwa--session t)
          (should-error (niwa-resource-execute attempt) :type 'niwa-resource-unavailable)
          (niwa-resource-agents-test--call nil "read" :file_path link)
          (dolist (name '("glob" "grep"))
            (niwa-resource-agents-test--call nil name :path link :pattern "work")))
        (should (eq 'idle (niwa-agent-record-activity record)))
        (should (equal '((:wake t :body "queued mail")) (niwa-agent-record-mailbox record)))))))

(niwa-deftest niwa-resource-agents-search
  (:doc "Match exactly the requested subtree and cite read lines, never search payloads")
  (niwa-coordination-test--with-workspace
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Caller" workspace nil "here"))
      (niwa-session--set-agent-registry
       niwa--session
       (cl-loop for path in '("/root/ab" "/root/a/b" "/root/a")
                collect (cons path (niwa-agent-record--create
                                    :path path :role "worker" :activity 'idle
                                    :settled-outcome 'completed :settled-result "needle"))))
      (let* ((link "sessions://here/agents/")
             (alias "sessions://current/agents/")
             (hits (niwa-resource-agents-test--call t "grep" :path alias :pattern "^/root/a(/| )"
                                                   :output_mode "content"))
             (names (niwa-resource-agents-test--call t "glob" :path alias :pattern "root/a/*")))
        (should (string-search (concat link "root/a/b") names))
        (should (equal names (niwa-resource-agents-test--call
                              t "grep" :path alias :pattern "^/root/a/" :head_limit 1)))
        (should-not (string-search "root/ab" names))
        (should-not (string-search "/root/ab" hits))
        (should (string-search (concat link ":3:/root/a ") hits))
        (should (string-search (concat link ":4:/root/a/b ") hits))
        (should (string-search "/root/a/b " (niwa-resource-agents-test--call
                                             t "read" :file_path link :offset 4 :limit 1)))
        (should-not (string-search link (niwa-resource-agents-test--call t "grep" :path alias :pattern "needle")))
        (dolist (name '("glob" "grep"))
          (niwa-resource-agents-test--call nil name :path (concat link "root/a") :pattern "needle"))
        (niwa-resource-agents-test--call nil "apply-patch" :patch
                                         (concat "*** Begin Patch\n*** Delete File: " link "root/a\n*** End Patch"))
        (should (string-search "needle" (niwa-resource-agents-test--call t "read" :file_path (string-trim names))))))))

(niwa-deftest niwa-resource-agents-links
  (:doc "Follow the roster through an activity citation to a result, not a transcript")
  (niwa-coordination-test--with-workspace
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Caller" workspace root "here"))
      (niwa-session-set-root-buffer niwa--session (current-buffer))
      (niwa-session--set-agent-registry
       niwa--session (list (cons "/root/work" (niwa-agent-record--create
                                              :path "/root/work" :activity 'idle :role "worker"
                                              :settled-outcome 'completed :settled-result "settled"))))
      (let* ((providers (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                '("read" "grep")))
             (niwa-tools--current-engine
              (gptel-make-fsm :info (list :buffer (current-buffer) :tools providers)))
             (roster (niwa-system-build-prompt
                      '(:workspace-aware nil :components (resources))
                      :workspace workspace :working-directory root :session niwa--session
                      :refresh-buffer (current-buffer)))
             buffers)
        (should (string-match "`\\(sessions://\\)`" roster))
        (should-not (string-search "agent://" roster))
        (let* ((roots (niwa-resource-agents-test--call t "read" :file_path (match-string 1 roster)))
               (owner (progn (should (string-match "sessions://here" roots)) (match-string 0 roots)))
               (metadata (niwa-resource-agents-test--call t "read" :file_path owner)))
          (should (string-match "sessions://here/agents/" metadata))
          (insert (niwa-resource-agents-test--call t "grep" :pattern "worker" :output_mode "content"
                                                   :path (match-string 0 metadata))))
        (niwa-view--decorate-markdown-in-range (point-min) (point-max))
        (unwind-protect
            (cl-letf (((symbol-function 'display-buffer) (lambda (buf &rest _) (push buf buffers))))
              (goto-char (point-min))
              (search-forward "sessions://here/agents/")
              (button-activate (button-at (match-beginning 0)))
              (with-current-buffer (car buffers)
                (should (looking-at "/root/work "))
                (search-forward "sessions://here/agents/root/work")
                (button-activate (button-at (match-beginning 0))))
              (with-current-buffer (car buffers)
                (should buffer-read-only)
                (should (equal "settled" (buffer-string)))))
          (mapc #'kill-buffer buffers))))))

(niwa-deftest niwa-resource-agents-delivery
  (:quiet t :doc "Cancellation or lost visibility withholds pending peer matches")
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (buffer-local-value 'niwa--session (niwa--chat-buffer "Peer" t workspace)))
           (link (concat "sessions://" (niwa-session-session-id peer) "/agents/"))
           (start (symbol-function 'niwa-execution-start-helper)))
      (with-current-buffer caller
        (dolist (action '(cancel revoke))
          (let (pending outcomes)
            (cl-letf (((symbol-function 'niwa-execution-start-helper)
                       (lambda (deliver &rest args)
                         (apply start (lambda (value) (setq pending (lambda () (funcall deliver value)))) args))))
              (let ((cancel (niwa-pipeline-run-tool-outcome
                             (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                             (list :pattern "^/root" :path link :output_mode "content"))))
                (niwa-test--await 10 "Missing pending activity" pending)
                (should-not outcomes)
                (if (eq action 'cancel) (funcall cancel)
                  (niwa-coordination-set-external-origin niwa--session t))
                (funcall pending)
                (should (= (length outcomes) 1))
                (if (eq action 'cancel)
                    (should (eq 'cancelled (plist-get (car outcomes) :reason)))
                  (should (eq 'error (plist-get (car outcomes) :status)))
                  (should-not (string-search "/root" (plist-get (car outcomes) :result))))))))))))

(niwa-deftest niwa-resource-agents-running-cancel
  (:quiet t :doc "Cancelling a running helper keeps its input until terminal settlement")
  (niwa-coordination-test--with-workspace
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Caller" workspace root "here"))
      (let ((start (symbol-function 'niwa-execution-start-one-shot))
            (marker (file-name-concat root "started"))
            cancel input scratch finish outcomes termination)
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'niwa-execution-start-one-shot)
                         (lambda (deliver &rest options)
                           (setq input default-directory scratch (plist-get options :workdir))
                           (setf (plist-get options :command)
                                 (list "sh" "-c" ": > \"$1\"; exec sleep 30" "helper" marker))
                           (apply start (lambda (value)
                                          (setq termination (plist-get value :termination)
                                                finish (lambda () (funcall deliver value))))
                                  options))))
                (setq cancel (niwa-pipeline-run-tool-outcome
                              (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                              '(:pattern "root" :path "sessions://current/agents/"))))
              (niwa-test--await 5 "Helper did not start" (file-exists-p marker))
              (should (directory-files-recursively input "."))
              (funcall cancel)
              (niwa-test--await 5 "Helper was not stopped" finish)
              (should (eq termination 'aborted))
              (should (file-directory-p scratch))
              (should (file-directory-p input))
              (funcall finish)
              (setq finish nil)
              (should-not (file-exists-p input))
              (should-not (file-exists-p scratch))
              (should (equal '(cancelled) (mapcar (lambda (row) (plist-get row :reason)) outcomes))))
          (when cancel (funcall cancel))
          (when finish (funcall finish)))))))

(niwa-deftest niwa-resource-agents-direct-cancel
  (:quiet t :doc "Direct grep cancellation stops the helper once and discards late callbacks")
  (niwa-coordination-test--with-workspace
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Caller" workspace root "here"))
      (let* ((address "sessions://current/agents/")
             (attempt (niwa-resource-prepare 'grep address (list :session niwa--session)))
             (niwa-resource-current-attempts (list (cons address attempt)))
             (stops 0) pending delivered)
        (cl-letf (((symbol-function 'niwa-execution-start-helper)
                   (lambda (deliver &rest _)
                     (setq pending deliver)
                     (lambda () (cl-incf stops)))))
          (let ((stop (niwa-tool-fs-search-grep
                       (lambda (value) (setq delivered value))
                       '(:path "sessions://current/agents/" :pattern "worker"))))
            (funcall stop)
            (funcall stop)
            (funcall pending '(:exit-code 1 :output ""))
            (should-not delivered)
            (should (= stops 1))))))))

(provide 'test-niwa-resource-agents)
;;; test-niwa-resource-agents.el ends here
