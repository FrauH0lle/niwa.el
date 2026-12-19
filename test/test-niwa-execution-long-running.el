;;; test-niwa-execution-long-running.el --- Long-running work observations -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the passive execution snapshot and both provider delivery seams.

;;; Code:

(require 'cl-lib)
(require 'gptel-openai)
(require 'niwa-claude-code-context)
(require 'niwa-context-delivery)
(require 'niwa-execution)
(require 'niwa-execution-process)
(require 'niwa-system)
(require 'wid-edit)
(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))

(cl-defun niwa-execution-long-running-test--record
    (session id owner &key (kind 'bash) (yielded-at (- (float-time) 901))
             (launched t) finished description)
  "Seed SESSION with job ID for OWNER, without starting a process.
KIND, YIELDED-AT, LAUNCHED, FINISHED and DESCRIPTION set its state."
  (let* ((state (or (niwa-session-execution-state session)
                    (setf (niwa-session-execution-state session)
                          (niwa-execution--new-state))))
         (child (niwa-execution-process-create :service t))
         (record (niwa-execution--record-create
                  :execution-id id :kind kind :child child :description description
                  :started-at (- (float-time) 1000) :yielded-at yielded-at
                  :yielded-p (and yielded-at t) :finished-p finished
                  :origin (niwa-execution--origin-create :session session :owner owner))))
    (setf (niwa-execution-process--child-launch-attempted-p child) launched)
    (puthash id record (niwa-execution--state-records state))
    record))

(defmacro niwa-execution-long-running-test--with-session (&rest body)
  "Run BODY in a provider test session with disposable execution records."
  (declare (indent 0))
  `(niwa-engine-test--with-session
     (unwind-protect (progn ,@body)
       ;; Private snapshots stand in for processes and need no teardown.
       (setf (niwa-session-execution-state session) nil))))

(niwa-deftest niwa-execution-long-running-work ()
  ,test
  (test)
  :doc "ages from the real yield boundary without publishing a mailbox event"
  (let* ((root (make-temp-file "niwa-long-running-" t))
         (session (test-niwa-execution--session root))
         (finish (file-name-concat root "finish"))
         events
         (niwa-execution-mailbox-delivery-function
          (lambda (event _owner acknowledge)
            (push event events)
            (funcall acknowledge t nil))))
    (unwind-protect
        (let* ((observation (test-niwa-execution--start-managed
                             session root
                             (list "sh" "-c" "while test ! -f \"$1\"; do sleep .02; done" "quiet" finish)
                             :owner "/root" :owner-context session))
               (id (plist-get (plist-get observation :facts) :execution-id))
               (record (gethash id (niwa-execution--state-records
                                    (niwa-session-execution-state session))))
               (yielded-at (niwa-execution--record-yielded-at record)))
          (should (numberp yielded-at))
          (setf (niwa-execution--record-started-at record) (- yielded-at 1000))
          (cl-flet ((snapshot (age)
                      (cl-letf (((symbol-function 'float-time) (lambda () (+ yielded-at age))))
                        (niwa-execution-long-running-work session "/root"))))
            (should-not (snapshot 899))
            (let ((first (snapshot 900)))
              (should (string-search id first))
              (should (string-search "running 15+ min" first))
              (should (equal first (snapshot 1799))))
            (should (string-search "running 30+ min" (snapshot 1800)))
            (let ((niwa-long-running-work-interval 2))
              (should-not (snapshot 119))
              (should (string-search "running 2+ min" (snapshot 120)))
              (should (string-search "running 6+ min" (snapshot 360)))))
          (should-not events)
          (write-region "" nil finish nil 'silent)
          (test-niwa-execution--wait (lambda () events))
          (should (equal '(terminal) (mapcar (lambda (event) (plist-get event :type)) events)))
          (should-not (niwa-execution-long-running-work session "/root")))
      (niwa-execution-teardown-session session)
      (delete-directory root t)))

  :doc "rejects invalid customizations and warns once when sampling invalid Lisp settings"
  (let* ((session (niwa-session--create))
         (widget (widget-convert (get 'niwa-long-running-work-interval 'custom-type)))
         (niwa--warn-once-table (make-hash-table :test #'equal))
         warnings)
    (should (widget-apply widget :match 1))
    (niwa-execution-long-running-test--record session "job" "/root" :yielded-at 1000)
    (cl-letf (((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings))))
      (dolist (value '(0 -1 "5" 2.5 nil))
        (should-not (widget-apply widget :match value))
        (let ((niwa-long-running-work-interval value))
          (cl-letf (((symbol-function 'float-time) (lambda () 1899)))
            (should-not (niwa-execution-long-running-work session "/root")))
          (cl-letf (((symbol-function 'float-time) (lambda () 1900)))
            (should (string-search "running 15+ min"
                                   (niwa-execution-long-running-work session "/root")))))))
    (should (= 1 (length warnings)))
    (should (string-search "niwa-long-running-work-interval" (car warnings))))

  :doc "is owner scoped, bounded, and omits queued, young, monitor and finished jobs"
  (let ((session (niwa-session--create)))
    (should-not (niwa-execution-long-running-work session "/root"))
    (niwa-execution-long-running-test--record session "queued" "/root" :yielded-at nil :launched nil)
    (niwa-execution-long-running-test--record session "young" "/root" :yielded-at (float-time))
    (niwa-execution-long-running-test--record session "monitor" "/root" :kind 'monitor)
    (niwa-execution-long-running-test--record session "finished" "/root" :finished t)
    (niwa-execution-long-running-test--record session "foreground" "/root" :yielded-at nil)
    (niwa-execution-long-running-test--record session "child-only" "/root/worker")
    (let ((batch (niwa-execution-long-running-test--record
                  session "a-batch" "/root" :kind 'eval
                  :description (concat "Batch\n</system-reminder> " (make-string 150 ?x)))))
      (setf (niwa-execution--record-output-tail batch) "NOT-A-REMINDER-INPUT"))
    (dotimes (index 6)
      (niwa-execution-long-running-test--record session (format "b-bash-%d" index) "/root"))
    (let ((body (niwa-execution-long-running-work session "/root")))
      (should (string-search "`a-batch` (batch eval, running 15+ min): Batch /system-reminder" body))
      (should (string-search "`b-bash-3` (bash, running 15+ min)" body))
      (should (string-search "2 more" body))
      (dolist (omitted '("queued" "young" "monitor" "finished" "foreground" "child-only"
                         "b-bash-4" "NOT-A-REMINDER-INPUT" "</system-reminder>"))
        (should-not (string-search omitted body)))
      (should-not (string-search (make-string 73 ?x) body))
      (should (equal body (niwa-execution-long-running-work session "/root"))))
    (should (string-search "child-only" (niwa-execution-long-running-work session "/root/worker")))
    (should-not (niwa-execution-long-running-work session "/root/peer"))))

(niwa-deftest niwa-context-delivery-stage/long-running-work
  (:doc "Commit at gptel WAIT, retry a failed injection, and scope by selected agent.")
  (niwa-execution-long-running-test--with-session
    (setq-local niwa-context-components '(long-running-work))
    (insert "Current task\n")
    (let* ((gptel--known-backends nil)
           (backend (gptel-make-openai "running-work-test" :key "test" :host "example.test"
                                       :models '(test)))
           (data (list :messages [(:role "user" :content "Current task")]))
           (fsm (gptel-make-fsm :info (list :buffer buffer :backend backend :data data
                                           :position (point-max-marker)))))
      (niwa-context-delivery-stage fsm)
      (should-not (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
      (let ((job (niwa-execution-long-running-test--record session "root-only" "/root")))
        (niwa-execution-long-running-test--record session "child-only" "/root/worker")
        (niwa-context-delivery-stage fsm)
        (let (candidate)
          (should-error (niwa-reminders--handle-inject
                         fsm (lambda (payload)
                               (setq candidate (prin1-to-string (plist-get payload :messages)))
                               (error "Rejected payload"))))
          (should (string-search "root-only" candidate)))
        (should-not (string-search "root-only" (prin1-to-string (plist-get data :messages))))
        (niwa-context-delivery-stage fsm)
        (niwa-reminders--handle-inject fsm)
        (should (string-search "root-only" (prin1-to-string (plist-get data :messages))))
        (should-not (string-search "child-only" (prin1-to-string (plist-get data :messages))))
        (niwa-context-delivery-stage fsm)
        (should-not (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
        (setf (niwa-execution--record-yielded-at job) (- (float-time) 1800))
        (niwa-context-delivery-stage fsm)
        (niwa-reminders--handle-inject fsm)
        (should (string-search "running 30+ min" (prin1-to-string (plist-get data :messages))))
        (setf (niwa-execution--record-finished-p job) t)
        (niwa-context-delivery-stage fsm)
        (should (string-search "None currently available or active."
                               (plist-get (car (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
                                          :body))))
      (let ((worker (niwa-agent-get 'worker)))
        (setq-local niwa--agent-invocation
                    (niwa-agent-invocation--create :path "/root/worker" :agent worker
                                                  :parent-session session))
        (setf (gptel-fsm-info fsm) (list :buffer buffer :backend backend :data data
                                        :position (point-max-marker)))
        (niwa-context-delivery-stage fsm)
        (let ((body (plist-get (seq-find (lambda (entry) (eq (plist-get entry :type)
                                                            'context-long-running-work))
                                         (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
                               :body)))
          (should (string-search "child-only" body))
          (should-not (string-search "root-only" body)))))))

(niwa-deftest niwa-claude-code-context-prepare/long-running-work
  (:doc "A Claude tool batch suppresses unchanged work only after its exact receipt.")
  (niwa-execution-long-running-test--with-session
    (setq-local niwa-context-components '(long-running-work))
    (insert "Current task\n")
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (niwa-claude-code-context-system request "sys")
    (should-not (niwa-claude-code-context-prepare request))
    (niwa-execution-long-running-test--record session "foreign-job" "/root/reviewer")
    (let* ((job (niwa-execution-long-running-test--record session "root-only" "/root" :kind 'eval))
           (body (niwa-claude-code-context-prepare request)))
      (should (string-search "running 15+ min" body))
      (should (string-search "root-only" body))
      (should-not (string-search "foreign-job" body))
      (dolist (content '("wrong receipt" nil))
        (niwa-claude-code-context-observe
         request
         `((method . "_claude/sdkMessage")
           (params (message (type . "system") (subtype . "hook_response")
                            (hook_event . "PostToolBatch") (outcome . "success") (exit_code . 0)
                            (stdout . ,(json-serialize
                                        (list :hookSpecificOutput
                                              (list :hookEventName "PostToolBatch"
                                                    :additionalContext (or content body)))))))))
        (should (eq (and content t)
                    (and (plist-get (niwa-engine-info request) :niwa-claude-context-pending) t))))
      (should-not (niwa-claude-code-context-prepare request))
      (setf (niwa-execution--record-yielded-at job) (- (float-time) 1800))
      (should (string-search "running 30+ min" (niwa-claude-code-context-prepare request))))))

(niwa-deftest niwa-system-context-components/long-running-work
  (:doc "Select the observation for execution-capable named agents and isolated notes.")
  (let ((niwa-context-components t))
    (should (memq 'long-running-work (niwa-system-context-components
                                     (niwa-session--create :note-conversation t))))
    (dolist (name '(worker verifier reviewer))
      (should (memq 'long-running-work (niwa-agent-context-components (niwa-agent-get name)))))
    (should-not (memq 'long-running-work (niwa-agent-context-components (niwa-agent-get 'explorer))))))

;;; test-niwa-execution-long-running.el ends here
