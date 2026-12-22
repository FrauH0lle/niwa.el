;;; test-niwa-session-persistence-executions.el --- Lost-execution repair -*- lexical-binding: t -*-

;;; Commentary:

;; Reopen and Fork repair find an execution that is recorded only in a
;; hidden, encoded audit record.

;;; Code:

(require 'gptel-openai)
(require 'niwa-agent-control)
(require 'niwa-chat)
(require 'niwa-execution-transcript)
(require 'niwa-models)
(require 'niwa-session-fork)
(require 'niwa-session-persistence)
(require 'niwa-session-rewind)
(require 'niwa-tool-exec)
(require 'niwa-tool-render-data)
(require 'niwa-tools)
(require 'niwa-view-stream)
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))

(defun test-niwa-session-seal-executions--row (id facts)
  "Return a tool row ID holding render data FACTS."
  (propertize (concat "#+begin_tool (bash :command \"true\")\n(:name \"bash\" :args (:command \"true\"))\n\nok ü\n"
                      (niwa-tool-render-data-format facts id) "#+end_tool\n")
              'gptel (cons 'tool id)))

(defun test-niwa-session-seal-executions--turns (from to)
  "Append settled turns FROM below TO, each with its fork point.
One turn precedes turn 0."
  (goto-char (point-max))
  (cl-loop for i from from below to do
           (niwa--insert-user-turn (format "Frage %d — ü日本" i))
           (insert (propertize (format "Antwort %d — ä語\n" i) 'gptel 'response)
                   (niwa--format-hook-audit-record
                    (list :type 'fork-point :fork-point-id (format "fork-%d" i) :cum-turn (+ i 2))))))

(defun test-niwa-session-seal-executions--with-root (function)
  "Call FUNCTION with a saved session and its emptied root buffer."
  (cl-destructuring-bind (session . tempdir) (test-niwa-session-persistence--make-materialized-session)
    (unwind-protect
        (let ((buffer (get-buffer "*test-data-buf*")))
          (with-current-buffer buffer
            (setq-local niwa--session session)
            (niwa-session-set-root-buffer session buffer)
            (delete-region (niwa-session-artifacts-content-start buffer) (point-max))
            (funcall function session buffer)))
      (test-niwa-session-persistence--cleanup tempdir))))

(defun test-niwa-session-seal-executions--settle (session buffer)
  "Save SESSION's root BUFFER."
  ;; gptel's save hook writes the bounds a reload restores records from.
  (niwa-session-artifacts-stabilize-gptel-bounds)
  (niwa-session-artifacts-save session buffer t))

(defun test-niwa-session-seal-executions--succeeded (session buffer)
  "Fill SESSION's BUFFER with a monitor of segment 1 that finishes in segment 2."
  (niwa--insert-user-turn "Überwache — ü")
  (insert (test-niwa-session-seal-executions--row
           "t0" '(:kind monitor :execution-id "x0" :state running :live-execution-p t))
          (propertize "Läuft\n" 'gptel 'response))
  (setf (niwa-session-turn-count session) 1)
  (test-niwa-session-seal-executions--settle session buffer)
  (should (niwa-session-artifacts-rotate-segment session buffer "Zusammenfassung — ü"))
  (test-niwa-session-seal-executions--turns 0 2)
  (insert (niwa--format-hook-audit-record
           '(:type execution-completion :tool-use-id "t0"
             :render-data (:kind monitor :execution-id "x0" :state completed))))
  (test-niwa-session-seal-executions--turns 2 7)
  (setf (niwa-session-turn-count session) 8)
  (test-niwa-session-seal-executions--settle session buffer))

(defun test-niwa-session-seal-executions--state (text)
  "Return the monitor's state recorded in segment TEXT."
  (and (string-match ":state \\([a-z]+\\)" text) (match-string 1 text)))

(defun test-niwa-session-seal-executions--repair (session)
  "Repair SESSION's older segments as reopening does.
Return the lost monitors and the repaired artifacts."
  (let (lost repaired)
    (niwa-session-persistence-reconcile-lost-execution-segments
     session
     (niwa-session-artifacts-segment-path
      (niwa-session-save-path session) (niwa-session-current-segment session))
     (lambda (artifact) (push artifact repaired)) (lambda (facts) (push facts lost)))
    (cons lost repaired)))

(niwa-deftest niwa-session-persistence-reconcile-lost-execution-segments/encoded (:quiet t)
  (test-niwa-session-seal-executions--with-root
   (lambda (session buffer)
     (test-niwa-session-seal-executions--succeeded session buffer)
     ;; The current segment finds the completion first, then a third one
     ;; finds it in the second.
     (dolist (rotate '(nil t))
       (when rotate
         (should (niwa-session-artifacts-rotate-segment session buffer "Zusammenfassung — ü")))
       (pcase-let ((`(,lost . ,repaired) (test-niwa-session-seal-executions--repair session)))
         (should-not lost)
         (should (equal '("archived")
                        (mapcar (lambda (artifact)
                                  (test-niwa-session-seal-executions--state (plist-get artifact :content)))
                                repaired))))))))

(niwa-deftest niwa-session-persistence--reconcile-lost-execution-file/encoded (:quiet t)
  ;; The running execution is named by nothing but an encoded archive record.
  (test-niwa-session-seal-executions--with-root
   (lambda (session buffer)
     (niwa--insert-user-turn "Überwache — ü")
     (insert (niwa--format-hook-audit-record
              '(:type execution-archive :tool-use-id "t0"
                :render-data (:kind monitor :execution-id "x0" :state running :live-execution-p t))))
     (setf (niwa-session-turn-count session) 1)
     (test-niwa-session-seal-executions--settle session buffer)
     (should (niwa-session-artifacts-rotate-segment session buffer "Zusammenfassung — ü"))
     (pcase-let ((`(,lost . ,repaired) (test-niwa-session-seal-executions--repair session)))
       (should (= 1 (length lost)))
       (should (= 1 (length repaired)))))))

(niwa-deftest niwa-session-fork-create/encoded-successor (:quiet t)
  ;; Turn 6 is last; turn 2 cuts just after the completion.
  (dolist (id '("fork-6" "fork-2"))
    (ert-info (id)
      (test-niwa-session-seal-executions--with-root
       (lambda (session buffer)
         (test-niwa-session-seal-executions--succeeded session buffer)
         (let ((child (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                                ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
                        (niwa-session-fork-create
                         buffer (niwa-session-rewind-resolve-fork-target session (list :fork-point-id id))
                         'conversation))))
           (unwind-protect
               (should (equal "archived"
                              (test-niwa-session-seal-executions--state
                               (niwa-session-persistence--segment-text
                                (buffer-local-value 'niwa--session child)
                                (niwa-session-artifacts-segment-path
                                 (niwa-session-save-path (buffer-local-value 'niwa--session child)) 1)))))
             (test-niwa-session-persistence--release-and-kill
              child (buffer-local-value 'niwa--session child)))))))))

;; Reopen through the real entry point: MOVE rotates the monitor's row out of
;; segment 1 and finishes it in segment 2, then the session is restored.
(defun test-niwa-session-persistence-executions--reopened (move)
  "Return segment 1's monitor state and the notices after MOVE and a restore."
  (let (result)
    (test-niwa-session-seal-executions--with-root
     (lambda (session buffer)
       (let ((directory (niwa-session-save-path session)) restored)
         (funcall move session buffer)
         (test-niwa-session-seal-executions--settle session buffer)
         (test-niwa-session-persistence--release-and-kill buffer session)
         (unwind-protect
             (progn
               (setq restored (niwa-session-persistence-restore directory))
               (let ((session (buffer-local-value 'niwa--session restored)))
                 (setq result
                       (list (test-niwa-session-seal-executions--state
                              (niwa-session-persistence--segment-text
                               session (niwa-session-artifacts-segment-path directory 1)))
                             (seq-filter (lambda (mail) (eq (plist-get mail :type) 'MONITOR_TERMINAL))
                                         (niwa-session-messages session))))))
           (test-niwa-session-persistence--release-and-kill
            restored (and restored (buffer-local-value 'niwa--session restored)))))))
    result))

(niwa-deftest niwa-session-persistence-restore/executions (:quiet t)
  ,test
  (test)
  :doc "a monitor that finished after its row was archived is not reported lost"
  (should
   (equal
    '("archived" nil)
    (test-niwa-session-persistence-executions--reopened
     (lambda (session buffer)
       (niwa--insert-user-turn "Überwache — ü")
       (insert (test-niwa-session-seal-executions--row
                "t0" '(:kind monitor :execution-id "x0" :state running :live-execution-p t)))
       (test-niwa-session-seal-executions--settle session buffer)
       (let ((plan (niwa-execution-transcript-prepare-archive buffer '("t0"))))
         (should (niwa-session-artifacts-rotate-segment
                  session buffer "Zusammenfassung — ü"
                  :tail-text (niwa-execution-transcript-archive-text plan)))
         (niwa-execution-transcript-commit-archive buffer plan))
       (niwa-execution-transcript-handle-event
        (list :type 'terminal :session session :data-buffer buffer :tool-use-id "t0"
              :facts '(:kind monitor :execution-id "x0" :state completed :outcome success)
              :whole-output "fertig — 語")))))))

(niwa-deftest niwa-session-persistence-restore/nested-executions (:quiet t)
  ,test
  (test)
  :doc "nor is a nested one whose row the compacted tail kept and finished"
  (should
   (equal
    '("archived" nil)
    (test-niwa-session-persistence-executions--reopened
     (lambda (session buffer)
       (cl-flet ((row (state live)
                   (test-niwa-session-seal-executions--row
                    "t0" `(:kind ptc :calls
                                 ((:render-data (:kind monitor :execution-id "x0"
                                                       :state ,state :live-execution-p ,live)))))))
         (niwa--insert-user-turn "Überwache — ü")
         (insert (row 'running t))
         (test-niwa-session-seal-executions--settle session buffer)
         (should (niwa-session-artifacts-rotate-segment
                  session buffer "Zusammenfassung — ü" :tail-text (row 'completed nil)))))))))

;; Rows as `execution-io' saves them: a poll keeps the state it saw, and
;; nothing updates it when the execution settles later.
(defun test-niwa-session-persistence-executions--monitor (tool state &rest more)
  "Return a row of tool call TOOL that saw the monitor in STATE, plus MORE facts."
  (test-niwa-session-seal-executions--row
   tool (append (list :kind 'monitor :execution-id "x0" :state state) more)))

(defun test-niwa-session-persistence-executions--restored (fill)
  "Reopen the session FILL writes.
Return the states saved per segment and the number of monitor notices."
  (let (result)
    (test-niwa-session-seal-executions--with-root
     (lambda (session buffer)
       (let ((directory (niwa-session-save-path session)) restored)
         (funcall fill session buffer)
         (test-niwa-session-seal-executions--settle session buffer)
         (test-niwa-session-persistence--release-and-kill buffer session)
         (unwind-protect
             (progn
               (setq restored (niwa-session-persistence-restore directory))
               (let ((session (buffer-local-value 'niwa--session restored)))
                 (setq result
                       (list
                        (cl-loop for segment from 1 to (niwa-session-current-segment session)
                                 collect (let ((text (niwa-session-persistence--segment-text
                                                      session (niwa-session-artifacts-segment-path directory segment)))
                                               (start 0) states)
                                           (while (string-match ":state \\([a-z]+\\)" text start)
                                             (setq start (match-end 0))
                                             (push (match-string 1 text) states))
                                           (nreverse states)))
                        (seq-count (lambda (mail) (eq (plist-get mail :type) 'MONITOR_TERMINAL))
                                   (niwa-session-messages session))))))
           (test-niwa-session-persistence--release-and-kill
            restored (and restored (buffer-local-value 'niwa--session restored)))))))
    result))

(niwa-deftest niwa-session-persistence-restore/poll-rows (:quiet t)
  ,test
  (test)
  :doc "a poll row is not lost when its start row in the same segment completed"
  (dolist (rotate '(nil t))
    (should
     (equal
      (if rotate '((("completed" "archived") nil) 0) '((("completed" "archived")) 0))
      (test-niwa-session-persistence-executions--restored
       (lambda (session buffer)
         (niwa--insert-user-turn "Überwache — ü")
         (insert (test-niwa-session-persistence-executions--monitor "t0" 'completed)
                 (test-niwa-session-persistence-executions--monitor "t1" 'running))
         (when rotate
           (test-niwa-session-seal-executions--settle session buffer)
           (should (niwa-session-artifacts-rotate-segment session buffer "Zusammenfassung — ü"))))))))

  :doc "nor when only an older segment records the completion"
  (dolist (record '((:type execution-completion :tool-use-id "t0"
                           :render-data (:kind monitor :execution-id "x0" :state completed))
                    (:type execution-breadcrumb :execution-id "x0" :owner "main")))
    (should
     (equal
      '((nil ("archived")) 0)
      (test-niwa-session-persistence-executions--restored
       (lambda (session buffer)
         (niwa--insert-user-turn "Überwache — ü")
         (insert (niwa--format-hook-audit-record record))
         (test-niwa-session-seal-executions--settle session buffer)
         (should (niwa-session-artifacts-rotate-segment
                  session buffer "Zusammenfassung — ü"
                  :tail-text (test-niwa-session-persistence-executions--monitor "t1" 'running))))))))

  :doc "an execution nothing settled is lost, with one notice"
  (should
   (equal
    '((("lost" "lost")) 1)
    (test-niwa-session-persistence-executions--restored
     (lambda (_session _buffer)
       (niwa--insert-user-turn "Überwache — ü")
       (insert (test-niwa-session-persistence-executions--monitor "t0" 'running :live-execution-p t)
               (test-niwa-session-persistence-executions--monitor "t1" 'running))))))

  :doc "queued and stopping are unsettled, also nested"
  (dolist (state '(queued stopping))
    (dolist (row (list (test-niwa-session-persistence-executions--monitor "t0" state)
                       (test-niwa-session-seal-executions--row
                        "t0" `(:kind ptc :calls ((:render-data (:kind monitor :execution-id "x0" :state ,state)))))))
      (should
       (equal
        '((("lost")) 1)
        (test-niwa-session-persistence-executions--restored
         (lambda (_session _buffer)
           (niwa--insert-user-turn "Überwache — ü")
           (insert row))))))))

(niwa-deftest niwa-session-fork-create/settled-earlier (:quiet t)
  ,test
  (test)
  :doc "the copy does not lose a poll row whose completion an older segment holds"
  (test-niwa-session-seal-executions--with-root
   (lambda (session buffer)
     (niwa--insert-user-turn "Überwache — ü")
     (insert (test-niwa-session-persistence-executions--monitor "t0" 'completed)
             (propertize "Fertig\n" 'gptel 'response))
     (setf (niwa-session-turn-count session) 1)
     (test-niwa-session-seal-executions--settle session buffer)
     (should (niwa-session-artifacts-rotate-segment session buffer "Zusammenfassung — ü"))
     (niwa--insert-user-turn "Nachfrage — ü")
     (insert (test-niwa-session-persistence-executions--monitor "t1" 'running))
     (test-niwa-session-seal-executions--turns 0 1)
     (setf (niwa-session-turn-count session) 2)
     (test-niwa-session-seal-executions--settle session buffer)
     (let ((child (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                            ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
                    (niwa-session-fork-create
                     buffer (niwa-session-rewind-resolve-fork-target session '(:fork-point-id "fork-0"))
                     'conversation))))
       (unwind-protect
           (let ((text (niwa-session-persistence--segment-text
                        (buffer-local-value 'niwa--session child)
                        (niwa-session-artifacts-segment-path
                         (niwa-session-save-path (buffer-local-value 'niwa--session child)) 2))))
             (should-not (string-search ":state lost" text)))
         (test-niwa-session-persistence--release-and-kill
          child (buffer-local-value 'niwa--session child)))))))

;; Real calls through gptel's tool handler and row insertion, a real process,
;; `execution-io' and the terminal-event handler.
(defun test-niwa-session-persistence-executions--call (buffer id name &rest args)
  "Call tool NAME with ARGS from BUFFER; its result becomes row ID."
  (with-current-buffer buffer
    (goto-char (point-max))
    (gptel--handle-tool-use
     (gptel-make-fsm
      :state 'TOOL :table '((TOOL . ((t . TRET))) (TRET . ((t . DONE))))
      :handlers '((TRET gptel--handle-tool-result))
      :info (list :buffer buffer :position (point-marker) :data (list :messages [])
                  :backend (gptel--make-openai :name "Execution fixture")
                  :callback #'gptel--insert-response
                  :tools (list (gptel-get-tool (list "niwa" name)))
                  :tool-use (list (list :id id :name name :args args)))))))

(defun test-niwa-session-persistence-executions--polled (tool)
  "Start TOOL, poll it while it runs, let it finish, save and reopen.
The model reads the notices of the end before that.  Return the states of
the saved rows before and after the reopen, and the notices after it."
  (let (result)
    (test-niwa-session-seal-executions--with-root
     (lambda (session buffer)
       (let* ((directory (niwa-session-save-path session))
              (flags (make-temp-file "niwa-poll-" t))
              (gptel-confirm-tool-calls nil) (gptel-include-tool-results t)
              (niwa-execution-event-functions (list #'niwa-view-stream-handle-execution-event))
              (niwa-execution-mailbox-delivery-function #'niwa-tool-exec-handle-execution-event)
              restored)
         (cl-flet ((row (id) (niwa-tool-render-data-for-tool buffer id))
                   (step (name) (write-region "" nil (file-name-concat flags name) nil 'silent))
                   (states (session)
                     (mapcar (lambda (block) (plist-get (caddr block) :state))
                             (niwa-tool-render-data-blocks
                              (niwa-session-persistence--segment-text
                               session (niwa-session-artifacts-segment-path directory 1))))))
           (setq-local niwa--current-request (niwa-request--create :session session :ephemeral-p t))
           (niwa--insert-user-turn "Starte — ü")
           (unwind-protect
               (progn
                 (apply #'test-niwa-session-persistence-executions--call
                        buffer "t0" tool :description "Lauf" :command
                        (format "cd %s; until test -e line; do sleep 0.02; done; echo eins; until test -e stop; do sleep 0.02; done"
                                (shell-quote-argument flags))
                        (and (equal tool "bash") '(:yield_time_ms 250)))
                 (niwa-test--await 10 "No start row" (row "t0"))
                 (test-niwa-session-persistence-executions--call
                  buffer "t1" "execution-io" :chars "" :execution_id (plist-get (row "t0") :execution-id))
                 ;; Mail ends the poll early: the monitor's line, or a wake-up.
                 (step "line")
                 (when (equal tool "bash") (niwa-agent-control-enqueue-wake-up session "Weiter" nil #'ignore))
                 (niwa-test--await 10 "No poll row" (row "t1"))
                 (step "stop")
                 (niwa-test--await 10 "The start row did not settle" (eq 'completed (plist-get (row "t0") :state)))
                 (when (equal tool "monitor")
                   (niwa-test--await 10 "No notice of the end"
                     (cl-find 'MONITOR_TERMINAL (niwa-session-messages session)
                              :key (lambda (mail) (plist-get mail :type)))))
                 (niwa-tools--handle-message-inject
                  (gptel-make-fsm :info (list :buffer buffer :position (copy-marker (point-max))
                                              :data (list :messages [])
                                              :backend (gptel--make-openai :name "Execution fixture"))))
                 (should-not (niwa-session-messages session))
                 (test-niwa-session-seal-executions--settle session buffer)
                 (push (states session) result)
                 (test-niwa-session-persistence--release-and-kill buffer session)
                 (setq restored (niwa-session-persistence-restore directory))
                 (let ((session (buffer-local-value 'niwa--session restored)))
                   (push (states session) result)
                   (push (niwa-session-messages session) result)))
             (test-niwa-session-persistence--release-and-kill
              restored (and restored (buffer-local-value 'niwa--session restored)))
             (delete-directory flags t))))))
    (nreverse result)))

(niwa-deftest niwa-session-persistence-restore/real-poll (:quiet t)
  (progn
    (niwa-tools-register)
    (niwa-tool-render-data-install-provider-adapter)
    (unwind-protect
        (should (equal '((completed running) (completed archived) nil)
                       (test-niwa-session-persistence-executions--polled ,tool)))
      (niwa-tool-render-data-uninstall-provider-adapter)))
  (tool)
  "monitor"
  "bash")

(provide 'test-niwa-session-persistence-executions)
;;; test-niwa-session-persistence-executions.el ends here
