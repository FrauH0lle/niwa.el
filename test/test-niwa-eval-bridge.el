;;; test-niwa-eval-bridge.el --- Eval tool boundary tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the gptel tool callback and Claude Code MCP bridge with the same
;; real eval, read, cancellation, and child process paths.

;;; Code:

(require 'ert)
(require 'gptel-request)
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'niwa-agent-control)
(require 'niwa-agents)
(require 'niwa-eval-bridge)
(require 'niwa-execution)
(require 'niwa-hooks)
(require 'niwa-mcp-tools)
(require 'mcp)
(require 'mcp-hub)
(require 'niwa-presets)
(require 'niwa-queue)
(require 'niwa-skills-invoke)
(require 'niwa-tool-render-data)
(require 'niwa-tools)
(require 'niwa-turn)

(defvar-local niwa-eval-test--editor-state nil)
(defvar niwa-eval-test--process nil)

(defun niwa-eval-test--wait (predicate)
  "Wait up to five seconds for PREDICATE to become true."
  (let ((deadline (+ (float-time) 5)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.01))
    (should (funcall predicate))))

(defun niwa-eval-test--send (engine expression mode callback)
  "Send EXPRESSION and MODE via ENGINE, delivering to CALLBACK."
  (let* ((tool (niwa-tool-get "eval"))
         (args (list :expression expression :mode mode)))
    (if (eq engine 'claude)
        (niwa-mcp-tools-call
         niwa--current-request (current-buffer) tool args "eval-fixture"
         (lambda (mcp outcome)
           (funcall callback (plist-get (aref (plist-get mcp :content) 0) :text)
                    (plist-get outcome :render-data))))
      (let ((niwa-tools--current-engine
             (gptel-make-fsm :info (list :buffer (current-buffer)
                                        :tools gptel-tools
                                        :niwa-request niwa--current-request))))
        (apply (gptel-tool-function (niwa-tool-gptel-tool tool))
               callback (gptel--map-tool-args (niwa-tool-gptel-tool tool) args))))))

(defun niwa-eval-test--exercise (engine)
  "Exercise live composition, interruption, and batch via ENGINE."
  (let* ((root (make-temp-file "niwa-eval-test-" t))
         (effects (expand-file-name "cancel-effects.txt" root))
         (session (niwa-skills-test--make-session "eval" root))
         received wait-callback output render-data cancelled)
    (unwind-protect
        (niwa-skills-test--with-chat-buffer session
          (setq default-directory (file-name-as-directory root))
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
                              '("eval" "read" "agent-start" "wait-for-mail" "bash" "execution-io")))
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
            (dolist (name '("eval" "skill"))
              (send (format "(niwa-call-tool %S)" name))
              (should (string-search "not available in this eval" (car (result)))))
            (let ((catalog (niwa-session-tool-catalog niwa--session)))
              (send "(progn (setf (niwa-session-tool-catalog niwa--session) nil)
                            (niwa-call-tool \"EvalProbe\" :value \"revoked\"))")
              (should (string-search "no longer available" (car (result))))
              (send (format "(progn (setf (niwa-session-tool-catalog niwa--session) '%S)
                                    (niwa-call-tool \"EvalProbe\" :value \"late\"))" catalog))
              (should (string-search "not available in this eval" (car (result))))
              (should-not received))
            (send "(list niwa-eval-test--editor-state (niwa-call-tool \"EvalProbe\" :value (niwa-call-tool \"read\" :file_path \"input.txt\")))")
            (pcase-let ((`(,text . ,facts) (result)))
              (should (string-match-p "(editor-only 1)" text))
              (should (string-match-p "bridge sample" (car received)))
              (should (equal '("read" "EvalProbe")
                             (mapcar (lambda (row) (plist-get row :tool))
                                     (plist-get facts :calls))))
              (should (equal (car received) (plist-get (car (plist-get facts :calls)) :result))))
            ;; A call returns in the form's own buffer, never in the transcript.
            (let ((transcript (buffer-string)))
              (send "(with-temp-buffer
                       (insert (niwa-call-tool \"read\" :file_path \"input.txt\"))
                       (list :temp (> (buffer-size) 0)))")
              (should (string-search "(:temp t)" (car (result))))
              (should (equal transcript (buffer-string))))
            ;; In a displayed buffer the form keeps its point, the user theirs.
            (let ((shown (generate-new-buffer "eval-shown")))
              (unwind-protect
                  (save-window-excursion
                    (with-current-buffer shown (insert "abcdefghij"))
                    (set-window-buffer nil shown)
                    (set-window-point nil 3)
                    (send "(with-current-buffer (window-buffer)
                             (goto-char 7)
                             (niwa-call-tool \"read\" :file_path \"input.txt\")
                             (insert \"X\")
                             (goto-char 9))")
                    (result)
                    (should (equal "abcdefXghij"
                                   (with-current-buffer shown (buffer-string))))
                    (should (= 3 (window-point)))
                    ;; Point the user moves during a wait stays theirs.
                    (setq wait-callback nil)
                    (send "(with-current-buffer (window-buffer)
                             (niwa-call-tool \"EvalWait\"))")
                    (niwa-eval-test--wait (lambda () wait-callback))
                    (setq unread-command-events (list ?x))
                    (read-event)
                    (set-window-point nil 7)
                    (set-window-buffer nil (current-buffer))
                    (funcall wait-callback '(:result "done"))
                    (result)
                    (should (= 7 (with-current-buffer shown (point))))
                    ;; Other input during a wait does not misplace an edit.
                    (set-window-buffer nil shown)
                    (setq wait-callback nil)
                    (send "(with-current-buffer (window-buffer)
                             (goto-char 9)
                             (niwa-call-tool \"EvalWait\")
                             (insert \"Y\"))")
                    (niwa-eval-test--wait (lambda () wait-callback))
                    (setq unread-command-events (list ?x))
                    (read-event)
                    (funcall wait-callback '(:result "done"))
                    (result)
                    (should (equal "abcdefXgYhij"
                                   (with-current-buffer shown (buffer-string))))
                    ;; An interrupted form cleans up where it was.
                    (set-window-point nil 3)
                    (let ((transcript (buffer-string)))
                      (dolist (form '("(with-temp-buffer
                                         (unwind-protect (niwa-call-tool \"EvalWait\")
                                           (insert \"CLEANUP\")))"
                                      "(with-current-buffer (window-buffer)
                                         (goto-char 11)
                                         (unwind-protect (niwa-call-tool \"EvalWait\")
                                           (insert \"Z\")))"))
                        (setq wait-callback nil cancelled 0)
                        (send form)
                        (niwa-eval-test--wait (lambda () wait-callback))
                        (niwa-request-drain-cancellers niwa--current-request)
                        (niwa-test--await 5 "Interrupted form did not unwind"
                          (not (cl-some (lambda (thread)
                                          (equal "Niwa live eval" (thread-name thread)))
                                        (all-threads))))
                        (fresh-request))
                      (should (equal transcript (buffer-string)))
                      (should (equal "abcdefXgYhZij"
                                     (with-current-buffer shown (buffer-string))))
                      (should (= 3 (window-point)))))
                (setq wait-callback nil)
                (kill-buffer shown)))
            (let ((niwa-skill-dirs '(".niwa/skills")))
              (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "proof"
                                             "name: proof\ndescription: Check" "Prepared proof")
              (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "forked"
                                             "name: forked\ndescription: Check\ncontext: fork" "Child only")
              (niwa-skills-install session (current-buffer)))
            (push '(("niwa" "skill") . "Invoke") (niwa-session-tool-catalog session))
            (let ((catalog (niwa-session-tool-catalog session)))
              (send "(progn (setf (niwa-session-tool-catalog niwa--session) nil)
                            (niwa-call-tool \"skill\" :name \"proof\"))")
              (should (string-search "no longer available" (car (result))))
              (setf (niwa-session-tool-catalog session) catalog))
            (let ((deny t))
              (cl-letf (((symbol-function 'niwa-hooks-run-tool-event)
                         (lambda (event payload callback &rest _)
                           (funcall callback
                                    (when (equal (plist-get payload :tool-name) "skill")
                                      (cond ((and deny (eq event 'PreToolUse))
                                             '(:permission-decision deny :permission-reason "hook denied"))
                                            ((eq event 'PostToolUse) '(:updated-result "Hook replacement"))))))))
                (send "(niwa-call-tool \"skill\" :name \"proof\")")
                (should (string-search "hook denied" (car (result))))
                (should-not (niwa-session-invoked-skills session))
                (setq deny nil)
                (send "(progn (niwa-call-tool \"skill\" :name \"proof\") t)")
                (let ((text (car (result))))
                  (should (string-search "Hook replacement" text))
                  (should-not (string-search "Prepared proof" text)))))
            (fresh-request)
            (setf (niwa-session-invoked-skills session) nil)
            ;; A replacement request can win before cancellation arrives.
            (dolist (case '(("proof" t) ("forked" t) ("proof" nil) ("forked" nil) ("forked" pre)))
              (let ((prepare (symbol-function 'niwa-skills-prepare)) late spawned
                    (pre (eq (cadr case) 'pre))
                    (old niwa--current-request))
                (cl-letf (((symbol-function 'niwa-agent-control-spawn)
                           (lambda (_session _task _message callback &rest _)
                             (setq spawned t)
                             (funcall callback '(:outcome error :error "Unexpected spawn"))))
                          ((symbol-function 'niwa-hooks-run-tool-event)
                           (lambda (event payload callback &rest _)
                             (if (and pre (eq event 'PreToolUse) (equal (plist-get payload :tool-name) "skill"))
                                 (setq late (lambda () (funcall callback nil)))
                               (funcall callback nil))))
                          ((symbol-function 'niwa-skills-prepare)
                           (lambda (skill arguments callback &rest options)
                             (apply prepare skill arguments
                                    (if pre callback
                                      (lambda (outcome) (setq late (lambda () (funcall callback outcome)))))
                                    options))))
                  (send (format "(niwa-call-tool \"skill\" :name %S)" (car case)))
                  (niwa-eval-test--wait (lambda () late))
                  (when (eq (cadr case) t) (niwa-request-drain-cancellers old))
                  (fresh-request)
                  (funcall late)
                  (should-not spawned)
                  (should-not (string-search "Prepared proof" (car (result))))
                  (should-not (niwa-request-attached-skill-records old))
                  (should-not (niwa-request-attached-skill-records niwa--current-request))
                  (should-not (niwa-session-invoked-skills session)))))
            (cl-letf (((symbol-function 'niwa-agent-control-spawn)
                       (lambda (_session _task _message callback &rest _)
                         (funcall callback '(:outcome error :error "Spawn refused")))))
              (send "(niwa-call-tool \"skill\" :name \"forked\")")
              (should (string-search "Spawn refused" (car (result))))
              (should-not (niwa-session-invoked-skills session)))
            (let (pending stopped)
              (cl-letf (((symbol-function 'niwa-agent-control-spawn)
                         (lambda (_session _task _message _callback &rest options)
                           (setq pending (plist-get options :result-handler))
                           (lambda () (setq stopped t)))))
                (send "(niwa-call-tool \"skill\" :name \"forked\")")
                (niwa-eval-test--wait (lambda () pending))
                (niwa-request-drain-cancellers niwa--current-request)
                (result)
                (should stopped)
                (fresh-request)
                (funcall pending '(:sender "/root/old" :outcome completed :payload "Late report"))
                (should-not (niwa-session-invoked-skills session))))
            (setq cancelled 0)
            (send (prin1-to-string
                   `(progn
                      (niwa-call-tool "skill" :name "proof")
                      (niwa-call-tool "EvalProbe" :value "once")
                      (unwind-protect (niwa-call-tool "EvalWait")
                        (write-region "unwind\n" nil ,effects 'append 'silent))
                      (write-region "late\n" nil ,effects 'append 'silent)
                      (niwa-call-tool "EvalProbe" :value "never"))))
            (niwa-eval-test--wait (lambda () wait-callback))
            (should-not output)
            (niwa-request-drain-cancellers niwa--current-request)
            (let* ((delivery (result)) (facts (cdr delivery)) (calls (plist-get facts :calls)))
              (should (string-prefix-p "Skill source:" (car delivery)))
              (should (string-search "Prepared proof" (car delivery)))
              (should (= 1 (length (niwa-session-invoked-skills session))))
              (should (equal '(success success cancelled)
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
              (send "(niwa-call-tool \"agent-start\" :task_name \"probe\" :message \"Probe fixture\")")
              (let ((call (car (plist-get (cdr (result)) :calls))))
                (should (equal "agent-start" (plist-get call :tool)))
                (should (equal "/root/probe" (plist-get (plist-get call :render-data) :path)))))
            (send "(list (niwa-call-tool \"wait-for-mail\") (niwa-call-tool \"bash\" :command \"sleep 1; printf ready\" :description \"Print readiness marker\" :yield_time_ms 250))")
            (niwa-eval-test--wait (lambda () (niwa-agent-control-root-waiting-p niwa--session)))
            (niwa-agent-control--wake niwa--session "/root" 'user)
            (let* ((calls (plist-get (cdr (result)) :calls))
                   (execution-id (plist-get (plist-get (cadr calls) :render-data) :execution-id)))
              (should (equal '("wait-for-mail" "bash")
                             (mapcar (lambda (row) (plist-get row :tool)) calls)))
              (ert-info (calls)
                (should (equal '(success success)
                               (mapcar (lambda (row) (plist-get row :status)) calls))))
              (should (stringp execution-id))
              (send (format "(niwa-call-tool \"execution-io\" :execution_id %S :yield_time_ms 2000)"
                            execution-id))
              (should (string-match-p "ready" (car (result)))))
            (send "(unless (fboundp 'niwa-call-tool) (emacs-pid))" "batch")
            (let ((text (car (result))))
              (should (string-match "Result:\n\\([0-9]+\\)" text))
              (should-not (= (emacs-pid) (string-to-number (match-string 1 text)))))
            (with-temp-buffer
              (insert-file-contents effects)
              (should (equal "unwind\n" (buffer-string))))
            (should (equal '("once") (butlast received)))))
      (niwa-execution-teardown-session session)
      (delete-directory root t))))

(ert-deftest niwa-eval-bridge-gptel-boundary ()
  (niwa-eval-test--exercise 'gptel))

(ert-deftest niwa-eval-bridge-claude-mcp-boundary ()
  (niwa-eval-test--exercise 'claude))

(ert-deftest niwa-eval-bridge-mcp-restricted-guesses ()
  "Exact MCP guesses do not bypass the Eval caller's tool roster."
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "mcp")
    (niwa-tools-register)
    (let ((mcp-server-connections (make-hash-table :test #'equal)) calls)
      (puthash "docs" 'current mcp-server-connections)
      (cl-letf (((symbol-function 'mcp-hub-get-servers)
                 (lambda () '((:name "docs" :status connected :resources [(:uri "db:one" :name "Map")]))))
                ((symbol-function 'mcp-read-resource)
                 (lambda (&rest args) (push args calls) '(:contents [(:text "body")]))))
        (dolist (allowed '(nil t))
          (setq-local gptel-tools
                      (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-get name)))
                              (if allowed '("eval" "read" "glob" "grep") '("eval"))))
          (setq-local niwa--current-request
                      (niwa-request--create
                       :origin "/root" :session niwa--session
                       :context (list :buffer (current-buffer) :tools gptel-tools)))
          (dolist (case '((("read" :file_path "mcp://docs/db%3Aone") "body")
                          (("glob" :path "mcp://docs" :pattern "Map") "mcp://docs/db%3Aone")
                          (("grep" :path "mcp://docs" :pattern "Map") "mcp://docs/db%3Aone")))
            (let (output)
              (niwa-eval-test--send
               'gptel (prin1-to-string (cons 'niwa-call-tool (car case))) "live"
               (lambda (result &rest _) (setq output result)))
              (niwa-eval-test--wait (lambda () output))
              (should (string-search (if allowed (cadr case) "not available in this eval") output))))
          (should (equal calls (when allowed '((current "db:one"))))))))))

(ert-deftest niwa-eval-bridge-minimal-preset-reads-manuals ()
  "The niwa-minimal preset reads the niwa://docs/ manuals it names through Eval."
  (let* ((root (make-temp-file "niwa-eval-test-" t))
         (session (niwa-skills-test--make-session "eval" root))
         output)
    (unwind-protect
        (niwa-skills-test--with-chat-buffer session
          (setq default-directory (file-name-as-directory root))
          (niwa-tools-register)
          (niwa--define-presets)
          (cl-letf (((symbol-function 'niwa-agents--setup-for-request) #'ignore))
            (niwa-preset-apply 'niwa-minimal))
          (should-not (member "read" (mapcar #'gptel-tool-name gptel-tools)))
          (setq-local niwa--current-request
                      (niwa-request--create
                       :origin "/root" :session niwa--session
                       :context (list :buffer (current-buffer) :tools gptel-tools)))
          (niwa-eval-test--send
           'gptel "(niwa-call-tool \"read\" :file_path \"niwa://docs/tools/execution.md\")" "live"
           (lambda (result &rest _) (setq output result)))
          (niwa-eval-test--wait (lambda () output))
          (should (string-search "eval process and state" (format "%s" output))))
      (delete-directory root t))))

(defun niwa-eval-test--receipt (expression handler &rest args)
  "Run live EXPRESSION with a fixture tool using HANDLER and Eval ARGS."
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "receipt")
    (let ((niwa-tool--registry (copy-hash-table niwa-tool--registry))
          receipt)
      (niwa-tool-register
       (niwa-tool--create :name "ReceiptFixture" :category "niwa"
                          :description "Fixture output" :read-only-p t
                          :args '((value string :required "Input value"))
                          :handler handler))
      (setf (niwa-session-tool-catalog niwa--session)
            '((("niwa" "ReceiptFixture") . "Fixture output")))
      (niwa-tool-exec--eval (lambda (outcome) (setq receipt outcome))
                           (cons :expression (cons expression args)))
      (niwa-test--await 5 "Eval did not finish" receipt)
      receipt)))

(ert-deftest niwa-eval-bridge-signals-child-failures ()
  (let* ((calls 0)
         (handler (lambda (_args)
                    (cl-incf calls)
                    (list :status 'error :result "fixture failure")))
         (receipt (niwa-eval-test--receipt
                   "(progn (niwa-call-tool \"ReceiptFixture\" :value \"fail\")
                           (niwa-call-tool \"ReceiptFixture\" :value \"never\"))"
                   handler)))
    (should (eq 'error (plist-get receipt :status)))
    (should (= calls 1))
    (should (string-match-p "fixture failure" (plist-get receipt :result)))
    (dolist (arguments '("" " :value \"fail\""))
      (let ((handled (niwa-eval-test--receipt
                      (format "(condition-case nil (niwa-call-tool \"ReceiptFixture\"%s)
                                 (niwa-tool-error 'handled))" arguments)
                      handler)))
        (should (eq 'success (plist-get handled :status)))
        (should (string-match-p "Result:\nhandled" (plist-get handled :result)))))
    (cl-letf (((symbol-function 'niwa-hooks-run-event)
               (lambda (event _payload callback &rest _)
                 (funcall callback (when (eq event 'PreToolUse)
                                     '(:permission-decision deny :permission-reason "hook blocked"))))))
      (let ((blocked (niwa-eval-test--receipt
                      "(condition-case err (niwa-call-tool \"ReceiptFixture\" :value \"ok\")
                         (niwa-tool-error (error-message-string err)))"
                      handler)))
        (should (eq 'success (plist-get blocked :status)))
        (should (string-match-p "hook blocked" (plist-get blocked :result)))))
    (should (= calls 2))))

(ert-deftest niwa-eval-bridge-marks-a-direct-call ()
  (should (equal '("A" :options (:value "v"))
                 (niwa-eval-bridge-literal-call
                  "(niwa-call-tool \"A\" :options '(:value \"v\"))")))
  (dolist (case '((" ; note\n(niwa-call-tool \"agent-start\" :task_name \"x\")\n; end" . "agent-start")
                  ("(progn (niwa-call-tool \"A\"))" . nil)
                  ("(niwa-call-tool \"A\") (" . nil)
                  ("(niwa-call-tool \"A\" :value (compute))" . nil)
                  ("(niwa-call-tool \"A\") (niwa-call-tool \"B\")" . nil)
                  ("(niwa-call-tool name)" . nil)
                  ("(niwa-call-tool \"A\"" . nil)
                  ("" . nil)
                  ("(foo \"A\")" . nil)
                  ("#.(niwa-call-tool \"A\")" . nil)))
    (should (equal (cdr case) (car (niwa-eval-bridge-literal-call (car case))))))
  (let ((handler (lambda (_args) (list :result "done"))))
    (should (equal "ReceiptFixture"
                   (plist-get
                    (plist-get (niwa-eval-test--receipt
                                "(niwa-call-tool \"ReceiptFixture\" :value \"a\")" handler)
                               :render-data)
                    :direct-tool)))
    (should-not (plist-get
                 (plist-get (niwa-eval-test--receipt
                             "(progn (niwa-call-tool \"ReceiptFixture\" :value \"a\") 1)"
                             handler)
                            :render-data)
                 :direct-tool))))

(ert-deftest niwa-eval-bridge-receipt-isolates-mutable-leaves ()
  (let* ((receipt (niwa-eval-test--receipt
                   "(let* ((arg (copy-sequence \"original\"))
                           (value (niwa-call-tool \"ReceiptFixture\" :value arg)))
                      (aset arg 0 ?x) (aset (aref value 0) 0 ?x)
                      (aset value 1 'changed))"
                   (lambda (args)
                     (let ((value (vector (copy-sequence (plist-get args :value)) 'intact)))
                       (list :result value :render-data (list :value value))))))
         (row (car (plist-get (plist-get receipt :render-data) :calls))))
    (should (eq 'success (plist-get receipt :status)))
    (should (equal "original" (plist-get (plist-get row :args) :value)))
    (should (equal ["original" intact] (plist-get (plist-get row :render-data) :value)))))

(ert-deftest niwa-eval-bridge-prints-a-typed-child-result-in-the-receipt ()
  (let* ((receipt (niwa-eval-test--receipt
                   "(cdr (niwa-call-tool \"ReceiptFixture\" :value \"ok\"))"
                   (lambda (_args) (list :result '(42 . typed)))))
         (row (car (plist-get (plist-get receipt :render-data) :calls))))
    (should (eq 'success (plist-get receipt :status)))
    (should (string-match-p "Result:\ntyped" (plist-get receipt :result)))
    (should (equal "(42 . typed)" (plist-get row :result)))))

(ert-deftest niwa-eval-bridge-bounds-only-the-child-result-preview ()
  (let* ((receipt (niwa-eval-test--receipt
                   "(length (niwa-call-tool \"ReceiptFixture\" :value \"ok\"))"
                   (lambda (_args)
                     (list :result (concat "head" (make-string 29992 ?x) "tail")))))
         (row (car (plist-get (plist-get receipt :render-data) :calls)))
         (preview (plist-get row :result)))
    (should (eq 'success (plist-get receipt :status)))
    (should (string-match-p "Result:\n30000" (plist-get receipt :result)))
    (should (< (length preview) 3000))
    (should (string-prefix-p "head" preview))
    (should (string-suffix-p "tail" preview))))

(ert-deftest niwa-eval-live-ignores-yield-interval ()
  (let ((receipt (niwa-eval-test--receipt "42" #'ignore :yield_time_ms 250)))
    (should (eq 'success (plist-get receipt :status)))
    (should (string-match-p "Result:\n42" (plist-get receipt :result)))))

(ert-deftest niwa-eval-live-refuses-minibuffer-questions ()
  (require 'epg-config)
  (should (memq #'niwa-eval-bridge--refuse-question minibuffer-setup-hook))
  ;; Outside a live eval thread, questions keep their usual course.
  (should-not (niwa-eval-bridge--refuse-question))
  (let ((pinentry (default-value 'epg-pinentry-mode)))
    (unwind-protect
        (progn
          ;; The worker thread sees only global values, not a `let' here.
          (setq-default epg-pinentry-mode 'loopback)
          ;; Batch Emacs reads questions from stdin without the setup hook.
          (cl-letf (((symbol-function 'minibuffer-prompt)
                     (lambda () (propertize "Passphrase: " 'face 'bold))))
            (let ((receipt (niwa-eval-test--receipt
                            "(niwa-eval-bridge--refuse-question)" #'ignore)))
              (should (eq 'error (plist-get receipt :status)))
              (should (string-match-p "live eval cannot prompt the user (Passphrase:)"
                                      (plist-get receipt :result)))))
          (let ((receipt (niwa-eval-test--receipt "epg-pinentry-mode" #'ignore)))
            (should (string-match-p "Result:\nerror" (plist-get receipt :result)))))
      (setq-default epg-pinentry-mode pinentry))))

(ert-deftest niwa-eval-bridge-unlocks-the-form-s-processes-before-parking ()
  (skip-unless (executable-find "cat"))
  (unwind-protect
      (let ((receipt
             (niwa-eval-test--receipt
              "(progn (setq niwa-eval-test--process
                            (make-process :name \"niwa-eval-child\" :command '(\"cat\")
                                          :connection-type 'pipe :noquery t))
                      (niwa-call-tool \"ReceiptFixture\" :value \"ok\"))"
              ;; The handler runs on the main thread while the worker parks.
              (lambda (_args)
                (list :result (format "owner %S"
                                      (process-thread niwa-eval-test--process)))))))
        (should (eq 'success (plist-get receipt :status)))
        (should (string-match-p "Result:\nowner nil" (plist-get receipt :result))))
    (when (processp niwa-eval-test--process) (delete-process niwa-eval-test--process))
    (setq niwa-eval-test--process nil)))

(ert-deftest niwa-eval-live-reaches-a-connection-the-main-thread-opened ()
  (niwa-test--with-local-shell-tramp nil
    (let* ((root (file-name-as-directory (make-temp-file "niwa-eval-remote-" t)))
           (remote (format "/niwamock:%s:%s" (system-name) root)))
      (unwind-protect
          (progn
            ;; Emacs locks the connection to the thread that opens it.
            (should (file-directory-p remote))
            (let ((receipt
                   (niwa-eval-test--receipt
                    (format "(let ((default-directory %S))
                               (write-region \"relayed\" nil \"eval.txt\" nil 'silent)
                               (with-temp-buffer
                                 (insert-file-contents \"eval.txt\")
                                 (buffer-string)))"
                            remote)
                    #'ignore)))
              (should (string-match-p "Result:\n\"relayed\"" (plist-get receipt :result)))
              (should (eq 'success (plist-get receipt :status)))
              (should (file-exists-p (expand-file-name "eval.txt" root)))))
        (delete-directory root t)))))

(ert-deftest niwa-eval-batch-rejects-remote-target-at-execution ()
  (let* ((target (niwa-execution-target-create "/ssh:user@host:/srv/project/"))
         (session (niwa-session--create :execution-target target)))
    (cl-letf (((symbol-function 'niwa-queue--current-session) (lambda () session)))
      (should (string-match-p
               "Batch eval is unavailable for remote sessions"
               (error-message-string
                (should-error (niwa-tool-exec--eval
                               #'ignore '(:expression "42" :mode "batch")))))))))

(provide 'test-niwa-eval-bridge)
;;; test-niwa-eval-bridge.el ends here
