;;; test-niwa-eval-bridge.el --- Eval tool boundary tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the gptel tool callback and Claude Code MCP bridge with the same
;; real Eval, Read, cancellation, and child process paths.

;;; Code:

(require 'ert)
(require 'gptel-request)
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'niwa-agent-control)
(require 'niwa-execution)
(require 'niwa-mcp-tools)
(require 'niwa-queue)
(require 'niwa-tool-render-data)
(require 'niwa-tools)
(require 'niwa-turn)

(defvar-local niwa-eval-test--editor-state nil)

(defun niwa-eval-test--wait (predicate)
  "Wait up to five seconds for PREDICATE to become true."
  (let ((deadline (+ (float-time) 5)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.01))
    (should (funcall predicate))))

(defun niwa-eval-test--send (engine expression mode callback)
  "Send EXPRESSION and MODE via ENGINE, delivering to CALLBACK."
  (let* ((tool (niwa-tool-get "Eval"))
         (args (list :expression expression :mode mode)))
    (if (eq engine 'claude)
        (niwa-mcp-tools-call
         niwa--current-request (current-buffer) tool args "eval-fixture"
         (lambda (_mcp outcome)
           (funcall callback (plist-get outcome :result) (plist-get outcome :render-data))))
      (let ((niwa-tools--current-engine
             (gptel-make-fsm :info (list :buffer (current-buffer)
                                        :tools gptel-tools
                                        :niwa-request niwa--current-request))))
        (apply (gptel-tool-function (niwa-tool-gptel-tool tool))
               callback (gptel--map-tool-args (niwa-tool-gptel-tool tool) args))))))

(defun niwa-eval-test--exercise (engine)
  "Exercise live composition, interruption, and batch via ENGINE."
  (let* ((root (make-temp-file "niwa-eval-test-" t))
         (session (niwa-skills-test--make-session "eval" root))
         received wait-callback output render-data cancelled)
    (unwind-protect
        (niwa-skills-test--with-chat-buffer session
          (setq default-directory (file-name-as-directory root))
          (setf (niwa-session-permission-mode niwa--session) 'full-auto)
          (setq-local niwa-eval-test--editor-state 'editor-only)
          (with-temp-file (expand-file-name "input.txt") (insert "bridge sample\n"))
          (niwa-tools-register)
          (niwa-tool-register
           (niwa-tool--create
            :name "EvalProbe" :category "niwa" :description "Fixture effect"
            :read-only-p t :args '((value string :required "Input value"))
            :handler (lambda (args)
                       (push (plist-get args :value) received)
                       (list :result (length received)))))
          (niwa-tool-register
           (niwa-tool--create
            :name "EvalWait" :category "niwa" :description "Fixture wait"
            :read-only-p t :async-p t
            :handler (lambda (callback _args)
                       (setq wait-callback callback)
                       (list :cancel (lambda () (cl-incf cancelled))))))
          (setq-local gptel-tools
                      (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-get name)))
                              '("Eval" "Read" "Agent" "WaitAgent" "Bash" "WriteStdin")))
          (setf (niwa-session-tool-catalog niwa--session)
                '((("niwa" "EvalProbe") . "Fixture effect")
                  (("niwa" "EvalWait") . "Fixture wait")))
          (cl-labels ((fresh-request ()
                        (setq-local niwa--current-request
                                    (niwa-request--create
                                     :origin "/root" :session niwa--session
                                     :context (list :buffer (current-buffer) :tools gptel-tools))))
                      (send (expression &optional mode)
                        (setq output nil render-data nil)
                        (niwa-eval-test--send engine expression (or mode "live")
                                              (lambda (result &optional facts)
                                                (setq output result render-data facts))))
                      (result ()
                        (niwa-eval-test--wait (lambda () output))
                        (if (eq engine 'claude)
                            (cons output render-data)
                          (niwa-tool-render-data-extract output niwa--session nil t))))
            (fresh-request)
            (send "(list niwa-eval-test--editor-state (niwa-call-tool \"EvalProbe\" :value (niwa-call-tool \"Read\" :file_path \"input.txt\")))")
            (pcase-let ((`(,text . ,facts) (result)))
              (should (string-match-p "(editor-only 1)" text))
              (should (string-match-p "bridge sample" (car received)))
              (should (equal '("Read" "EvalProbe")
                             (mapcar (lambda (row) (plist-get row :tool))
                                     (plist-get facts :calls))))
              (should (equal (car received) (plist-get (car (plist-get facts :calls)) :result))))
            (setq cancelled 0)
            (send "(progn (niwa-call-tool \"EvalProbe\" :value \"once\") (niwa-call-tool \"EvalWait\") (niwa-call-tool \"EvalProbe\" :value \"never\"))")
            (niwa-eval-test--wait (lambda () wait-callback))
            (should-not output)
            (niwa-request-drain-cancellers niwa--current-request)
            (let* ((facts (cdr (result))) (calls (plist-get facts :calls)))
              (should (equal '(success cancelled)
                             (mapcar (lambda (row) (plist-get row :status)) calls))))
            (should (= 1 cancelled))
            (funcall wait-callback (list :result "late"))
            (fresh-request)
            (cl-letf (((symbol-function 'niwa-agent-control-spawn)
                       (lambda (_session _task _message callback &rest _options)
                         (let ((timer (run-at-time
                                       0 nil callback
                                       (list :outcome 'success
                                             :record (niwa-agent-record--create :path "/root/probe")))))
                           (lambda () (cancel-timer timer))))))
              (send "(niwa-call-tool \"Agent\" :task_name \"probe\" :message \"Probe fixture\")")
              (let ((call (car (plist-get (cdr (result)) :calls))))
                (should (equal "Agent" (plist-get call :tool)))
                (should (equal "/root/probe" (plist-get (plist-get call :render-data) :path)))))
            (send "(list (niwa-call-tool \"WaitAgent\") (niwa-call-tool \"Bash\" :command \"sleep 1; printf ready\" :description \"Print readiness marker\" :yield_time_ms 250))")
            (niwa-eval-test--wait (lambda () (niwa-agent-control-root-waiting-p niwa--session)))
            (niwa-agent-control--wake niwa--session "/root" 'user)
            (let* ((calls (plist-get (cdr (result)) :calls))
                   (execution-id (plist-get (plist-get (cadr calls) :render-data) :execution-id)))
              (should (equal '("WaitAgent" "Bash")
                             (mapcar (lambda (row) (plist-get row :tool)) calls)))
              (ert-info (calls)
                (should (equal '(success success)
                               (mapcar (lambda (row) (plist-get row :status)) calls))))
              (should (stringp execution-id))
              (send (format "(niwa-call-tool \"WriteStdin\" :execution_id %S :yield_time_ms 2000)"
                            execution-id))
              (should (string-match-p "ready" (car (result)))))
            (send "(emacs-pid)" "batch")
            (let ((text (car (result))))
              (should (string-match "Result:\n\\([0-9]+\\)" text))
              (should-not (= (emacs-pid) (string-to-number (match-string 1 text)))))
            (should (equal '("once") (butlast received)))))
      (niwa-execution-teardown-session session)
      (delete-directory root t))))

(ert-deftest niwa-eval-bridge-gptel-boundary ()
  (niwa-eval-test--exercise 'gptel))

(ert-deftest niwa-eval-bridge-claude-mcp-boundary ()
  (niwa-eval-test--exercise 'claude))

(ert-deftest niwa-eval-batch-rejects-remote-target-at-execution ()
  (let* ((target (niwa-execution-target-create "/ssh:user@host:/srv/project/"))
         (session (niwa-session--create :execution-target target)))
    (cl-letf (((symbol-function 'niwa-queue--current-session) (lambda () session)))
      (should (string-match-p
               "Batch Eval is unavailable for remote sessions"
               (error-message-string
                (should-error (niwa-tool-exec--eval
                               #'ignore '(:expression "42" :mode "batch")))))))))

(provide 'test-niwa-eval-bridge)
;;; test-niwa-eval-bridge.el ends here
