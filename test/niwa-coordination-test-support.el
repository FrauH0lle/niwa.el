;;; niwa-coordination-test-support.el --- Workspace coordination fixture -*- lexical-binding: t -*-

;;; Commentary:
;; A workspace with an owner launch menu and gptel cut off at its realized
;; payload, shared by the gptel and ACP coordination tests.

;;; Code:

(require 'niwa-coordination)
(require 'niwa-tool-delegate)
(require 'niwa-launch-policy)
(require 'niwa-agent-control)
(require 'niwa-skills-ui)
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))

(defvar niwa-coordination-test--payloads nil
  "Realized provider requests of the running test, newest first.")

(defvar niwa-coordination-test--answers nil
  "Texts the next requests are answered with, one each; otherwise none answers.")

(defun niwa-coordination-test--transport (fsm)
  "Record FSM's realized request, mailbox injections included.
It answers only while `niwa-coordination-test--answers' holds a text."
  (push (format "%S" (plist-get (gptel-fsm-info fsm) :data))
        niwa-coordination-test--payloads)
  (when-let* ((text (pop niwa-coordination-test--answers)))
    (run-at-time 0 nil
                 (lambda ()
                   (let ((info (gptel-fsm-info fsm)))
                     (condition-case err
                         (progn (funcall (plist-get info :callback) text info)
                                (dotimes (_ 4)
                                  (unless (memq (gptel-fsm-state fsm) '(DONE ABRT ERRS))
                                    (gptel--fsm-transition fsm))))
                       (error (message "Answer failed: %S" err)))))))
  nil)

(defun niwa-coordination-test--finish-turn (buffer)
  "Drive BUFFER's running gptel request to its end."
  (let ((fsm (niwa-request-fsm (buffer-local-value 'niwa--current-request buffer))))
    (dotimes (_ 5)
      (unless (memq (gptel-fsm-state fsm) '(DONE ABRT ERRS))
        (gptel--fsm-transition fsm)))))

(defun niwa-coordination-test--delegate (session assignment &optional launch)
  "Delegate ASSIGNMENT from SESSION and wait until the task holds its request."
  (let* ((request (niwa-coordination-delegate session assignment launch))
         (workspace (niwa-session-workspace session)))
    (niwa-test--await 5 "The task never received its request"
      (eq 'awaiting (plist-get (niwa-coordination--get
                                workspace (plist-get request :id))
                               :status)))
    (niwa-coordination--get workspace (plist-get request :id))))

(defun niwa-coordination-test--assert-clear-blocked (chat request task turn)
  "Check that clearing CHAT preserves REQUEST's TASK and its active TURN."
  (with-current-buffer chat
    (let* ((before (buffer-string))
           (err (should-error (niwa-cmd--clear nil) :type 'user-error)))
      (should (string-search (plist-get request :id) (cadr err)))
      (should (string-search (plist-get request :recipient-id) (cadr err)))
      (should (equal before (buffer-string)))))
  (should (and turn (eq turn (buffer-local-value 'niwa--current-request task)))))

(defmacro niwa-coordination-test--with-workspace (&rest body)
  "Run BODY with `workspace', an owner launch menu and recorded gptel payloads.
`payloads' holds the realized request of each turn, newest first.
The transport is cut off below gptel's WAIT handlers, so injected mail shows."
  (declare (indent 0) (debug t))
  `(let* ((root (make-temp-file "niwa-coordination-" t))
          (niwa-user-dir (file-name-as-directory (file-name-concat root "user")))
          (workspace (test-niwa-session-persistence--make-workspace
                      (file-name-concat root "workspace")))
          (before (buffer-list))
          (niwa-preset--registry niwa-preset--registry)
          (gptel--known-presets gptel--known-presets)
          (gptel--known-backends nil)
          (backend (gptel-make-openai "co-test" :key "CREDENTIAL-SENTINEL-91c2"
                                      :models '(co-main co-other)))
          (gptel-backend backend)
          (gptel-model 'co-main)
          (niwa-launch-menu '((niwa-implement "co-test:co-main" "co-test:co-other")))
          (niwa-launch-default-preset 'niwa-implement))
     (setq niwa-coordination-test--payloads nil
           niwa-coordination-test--answers nil)
     (niwa-tools-register)
     (niwa--define-presets)
     (unwind-protect
         (cl-letf (((symbol-function 'niwa-readiness-assert) #'ignore)
                   ((symbol-function 'gptel-curl-get-response)
                    #'niwa-coordination-test--transport)
                   ((symbol-function 'gptel--url-get-response)
                    #'niwa-coordination-test--transport))
           (cl-symbol-macrolet ((payloads niwa-coordination-test--payloads))
             ,@body))
       (dolist (buffer (buffer-list))
         (unless (memq buffer before)
           (let (kill-buffer-query-functions) (kill-buffer buffer))))
       (niwa-workspace-clear-registry)
       (delete-directory root t))))

(provide 'niwa-coordination-test-support)
;;; niwa-coordination-test-support.el ends here
