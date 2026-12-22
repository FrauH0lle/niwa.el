;;; test-niwa-session-persistence-executions.el --- Lost-execution repair -*- lexical-binding: t -*-

;;; Commentary:

;; Reopen and Fork repair find an execution that is recorded only in a
;; hidden, encoded audit record.

;;; Code:

(require 'niwa-chat)
(require 'niwa-execution-transcript)
(require 'niwa-models)
(require 'niwa-session-fork)
(require 'niwa-session-persistence)
(require 'niwa-session-rewind)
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

(provide 'test-niwa-session-persistence-executions)
;;; test-niwa-session-persistence-executions.el ends here
