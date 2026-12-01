;;; niwa-claude-code-self-test.el --- Prove the isolated broker route -*- lexical-binding: t -*-
;;; Commentary:
;; Only the explicit command and runtime maintenance may make a test request.
;; Restricted launches check the host record without running the probe again.
;;; Code:

(require 'niwa-claude-code)
(require 'niwa-claude-code-isolation)
(require 'niwa-model-grant)
(require 'niwa-transport)

(defconst niwa-claude-code-self-test--model "claude-sonnet-4-6")
(defvar niwa-claude-code-self-test--running nil)

(defun niwa-claude-code-self-test--file ()
  "Return the self-test record under the denied host state directory."
  (let ((state (expand-file-name (or (getenv "XDG_STATE_HOME") "~/.local/state"))))
    (when (file-remote-p state)
      (user-error "Claude self-test state is not local; set XDG_STATE_HOME to a local directory"))
    (file-name-concat state "niwa" "restricted-acp-self-test.json")))

(defun niwa-claude-code-self-test--fingerprint (commands)
  "Identify the installed CLI and adapter files in COMMANDS without starting them."
  (secure-hash 'sha256
               (prin1-to-string
                (mapcar (lambda (key)
                          (niwa-claude-code--version-key (plist-get commands key)))
                        '(:cli :adapter)))))

(defun niwa-claude-code-self-test--read ()
  "Read the bounded host record or return nil if unavailable."
  (condition-case nil
      (niwa-model-grant--read (niwa-claude-code-self-test--file) 4096)
    (error nil)))

(defun niwa-claude-code-self-test-never-passed-p ()
  "Return non-nil if this host has no evidence of an ACP self-test pass.
An unreadable or malformed record is not evidence that legacy launch is safe."
  (condition-case nil
      (let* ((file (niwa-claude-code-self-test--file))
             (record (niwa-model-grant--read file 4096)))
        (and (not (file-exists-p (concat file ".passed")))
             (or (not record)
                 (and (eq 1 (gethash "schema" record))
                      (equal "fail" (gethash "result" record))))))
    (error nil)))

(defvar niwa-claude-code-self-test-passed-hook nil
  "Hook run after recording a successful restricted Claude Code self-test.")

(defun niwa-claude-code-self-test--matches-p (record commands route)
  "Return non-nil if RECORD describes COMMANDS and the current ROUTE."
  (and record (eq 1 (gethash "schema" record))
       (equal "model" (gethash "route" record))
       (equal (car route) (gethash "socket" record))
       (equal (cadr route) (gethash "isolation" record))
       (equal (gethash "fingerprint" record)
              (condition-case nil (niwa-claude-code-self-test--fingerprint commands) (file-error nil)))
       (stringp (gethash "fingerprint" record))
       (equal niwa-claude-code-self-test--model (gethash "model" record))))

(defun niwa-claude-code-require-tested-runtime (commands)
  "Return the healthy broker route only if COMMANDS have a recorded pass."
  (let ((route (niwa-model-grant-require-ready))
        (record (niwa-claude-code-self-test--read)))
    (unless (and (niwa-claude-code-self-test--matches-p record commands route)
                 (equal "pass" (gethash "result" record))
                 (numberp (gethash "time" record))
                 (cl-loop for (field . minimum) in
                          `(("cli" . ,niwa-claude-code--cli-version)
                            ("adapter" . ,niwa-claude-code--adapter-version))
                          for version = (gethash field record)
                          always (and (stringp version)
                                      (equal version (niwa-claude-code--version version minimum)))))
      (user-error "Restricted ACP has no current self-test pass; run M-x niwa-claude-code-restricted-self-test"))
    route))

(defun niwa-claude-code-self-test-runtime-commands ()
  "Resolve the exact local commands the restricted launcher would use."
  (when (file-remote-p niwa-claude-code-directory)
    (user-error "Claude runtime state is not local; set niwa-claude-code-directory to a local directory"))
  (let ((default-directory temporary-file-directory))
    (niwa-claude-code--runtime-commands (niwa-claude-code-maintenance-state))))

(defun niwa-claude-code-self-test--start (commands route ready failure)
  "Test COMMANDS and ROUTE asynchronously, settling through READY or FAILURE."
  (when niwa-claude-code-self-test--running
    (user-error "A restricted Claude self-test is already running; wait for its result"))
  (let* ((file (niwa-claude-code-self-test--file))
         (fingerprint (niwa-claude-code-self-test--fingerprint commands))
         (directory (file-truename (make-temp-file "niwa-claude-self-test-" t)))
         (id (concat "self-test-" (file-name-nondirectory directory)))
         (buffer (generate-new-buffer " *niwa restricted Claude self-test*"))
         (origin (niwa-session--create :session-id id :source-text-p t :save-path directory
                                       :workspace (niwa-workspace--create :root directory)))
         (record (list :schema 1 :cli nil :adapter nil :route "model" :socket (car route)
                       :isolation (cadr route) :model niwa-claude-code-self-test--model
                       :fingerprint fingerprint :time nil :result "fail"))
         (failed "Restricted Claude self-test did not complete an authenticated stream; check the gateway model route")
         command timer connection streamed done)
    (setq niwa-claude-code-self-test--running t)
    (cl-labels
        ((write-record ()
           (setf (plist-get record :time) (float-time))
           (when (or (equal "pass" (plist-get record :result))
                     (not (niwa-claude-code-self-test-never-passed-p)))
             (unless (file-exists-p (concat file ".passed"))
               (niwa--write-file-atomically (concat file ".passed") "pass\n" nil #o600)))
           (niwa--write-file-atomically file (json-serialize record :null-object nil) nil #o600))
         (finish (reason)
           (unless done
             (setq done t niwa-claude-code-self-test--running nil)
             (when command (funcall command))
             (when timer (cancel-timer timer))
             (when connection (niwa-acp-close connection))
             (kill-buffer buffer)
             (ignore-errors (delete-directory directory t))
             (setf (plist-get record :result) (if reason "fail" "pass"))
             (condition-case nil (write-record)
               (file-error (setq reason "Cannot write the restricted Claude self-test record; check host state permissions")))
             (if reason (funcall failure reason)
               (run-hooks 'niwa-claude-code-self-test-passed-hook)
               (funcall ready record))))
         (event (notification)
           (let* ((update (alist-get 'update (alist-get 'params notification)))
                  (text (alist-get 'text (alist-get 'content update))))
             (when (and (equal "agent_message_chunk" (alist-get 'sessionUpdate update))
                        (stringp text) (not (string-blank-p text)))
               (setq streamed t))))
         (complete (outcome)
           (unless done
             (finish
              (condition-case nil
                  (let ((status (niwa-model-grant-status id)))
                    (unless (and streamed (eq 'success (plist-get outcome :status))
                                 (eq 'limit-reached (plist-get status :state))
                                 (eq 1 (plist-get status :requests))
                                 (> (plist-get status :output) 0)
                                 (not (plist-get status :in-flight))
                                 (equal route (niwa-model-grant-require-ready))
                                 (equal fingerprint (niwa-claude-code-self-test--fingerprint commands)))
                      failed))
                (error failed)))))
         (launch ()
           (condition-case err
               (let* ((fields (with-current-buffer buffer
                                (niwa-claude-code--launch
                                 "Niwa broker self-test. No tools." [] niwa-claude-code-self-test--model
                                 nil nil nil origin nil commands route)))
                      (opened (niwa-acp-open
                               (plist-put fields :prompt-retry-delay nil)
                               (lambda (client)
                                 (niwa-acp-prompt client [((type . "text") (text . "Reply with OK."))]
                                                  #'event #'complete))
                               (lambda (&rest _) (finish failed)))))
                 (if done (niwa-acp-close opened) (setq connection opened)))
             (user-error (finish (error-message-string err)))
             (error (finish failed))))
         (version (key minimum next)
           (let ((default-directory directory))
             (setq command
                   (niwa-claude-code--command-output-async
                    (plist-get commands key) '("--version")
                    (lambda (output)
                      (if-let* ((version (niwa-claude-code--version output minimum)))
                          (progn (setf (plist-get record key) version) (funcall next))
                        (finish (format "Unsupported Claude %s; upgrade it to %s or newer" key minimum))))
                    #'finish)))))
      (condition-case nil
          (progn
            (write-record)
            (setq timer (niwa-transport-run-at-time
                         30 (lambda () (finish "Restricted Claude self-test timed out; check the gateway model route"))))
            (version :cli niwa-claude-code--cli-version
                     (lambda () (version :adapter niwa-claude-code--adapter-version #'launch))))
        (error (finish failed)))
      (lambda () (finish "Restricted Claude self-test cancelled")))))

;;;###autoload
(defun niwa-claude-code-restricted-self-test ()
  "Send one fixed, billable request through the isolated model broker.
Record the result on this host and return the passing record, or signal a
refusal with a remedy.  Never use the owner login or conversation text."
  (interactive)
  (niwa-with-diagnostic-errors 'global
    (let* ((route (niwa-model-grant-require-ready))
           (commands (niwa-claude-code-self-test-runtime-commands))
           (record (niwa-claude-code--wait
                    (lambda (ready failure)
                      (niwa-claude-code-self-test--start commands route ready failure)))))
      (when (called-interactively-p 'interactive)
        (message "Niwa restricted Claude self-test passed"))
      record)))

(defun niwa-claude-code-self-test-after-maintenance ()
  "Test a newly checked runtime if the host has a healthy broker."
  (unless niwa-claude-code-self-test--running
    (condition-case nil
        (let ((route (niwa-model-grant-require-ready))
              (commands (niwa-claude-code-self-test-runtime-commands)))
          (unless (niwa-claude-code-self-test--matches-p (niwa-claude-code-self-test--read) commands route)
            (niwa-claude-code-self-test--start
             commands route #'ignore (lambda (reason) (niwa-diagnostic-warning 'global 'niwa reason)))))
      (error nil))))

(provide 'niwa-claude-code-self-test)
;;; niwa-claude-code-self-test.el ends here
