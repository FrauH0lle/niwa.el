;;; test-niwa-loading.el --- Fresh feature boundary tests -*- lexical-binding: t -*-

;;; Commentary:
;; Each source and compiled probe starts without umbrella-preloaded fixtures.

;;; Code:
(require 'ert)
(require 'cl-lib)

(defun niwa-loading--emacs (form)
  "Evaluate FORM in a fresh batch Emacs; return its exit status and output.
A child that outlives two minutes is killed and fails the test."
  (with-temp-buffer
    (let ((process
           (make-process
            :name "niwa-loading" :buffer (current-buffer) :noquery t
            :connection-type 'pipe :sentinel #'ignore
            :command (list (expand-file-name invocation-name invocation-directory)
                           "--batch" "-Q" "--eval" (prin1-to-string form)))))
      (with-timeout (120 (delete-process process)
                         (ert-fail (format "Child Emacs timed out: %s" (buffer-string))))
        (while (process-live-p process) (accept-process-output process 0.05)))
      (accept-process-output process 0)
      (list (process-exit-status process) (buffer-string)))))

;; Independent children overlap; the first features run is otherwise ~48 serial Emacs starts.
(defconst niwa-loading--concurrency 4 "Child Emacsen the features test runs at once.")

(defun niwa-loading--run-chains (chains)
  "Run CHAINS, lists of (LABEL FORM), and return the failures.
Chains overlap; the entries of one chain run in order.  A failure is
\\(LABEL STATUS OUTPUT) for a child that exited non-zero, printed anything
or outlived two minutes (STATUS `timeout', OUTPUT as captured so far)."
  (let (active failures
        (pending (copy-sequence chains)))
    (cl-flet ((start (chain)
                (pcase-let* ((`((,label ,form) . ,_) chain)
                             (buffer (generate-new-buffer " *niwa-loading*" t)))
                  (list (make-process
                         :name "niwa-loading" :buffer buffer :noquery t
                         :connection-type 'pipe :sentinel #'ignore
                         :command (list (expand-file-name invocation-name invocation-directory)
                                        "--batch" "-Q" "--eval" (prin1-to-string form)))
                        label (cdr chain) (float-time)))))
      (while (or pending active)
        (while (and pending (< (length active) niwa-loading--concurrency))
          (push (start (pop pending)) active))
        (accept-process-output nil 0.05)
        (dolist (entry active)
          (pcase-let* ((`(,process ,label ,rest ,started) entry)
                       (timed-out (and (process-live-p process)
                                       (> (- (float-time) started) 120))))
            (unless (and (process-live-p process) (not timed-out))
              (when timed-out (delete-process process))
              (accept-process-output process 0)
              (setq active (delq entry active))
              (let ((output (with-current-buffer (process-buffer process) (buffer-string))))
                (kill-buffer (process-buffer process))
                (cond (timed-out (push (list label 'timeout output) failures))
                      ((and (equal 0 (process-exit-status process)) (equal "" output))
                       (when rest (push (start rest) active)))
                      (t (push (list label (process-exit-status process) output)
                               failures)))))))))
    failures))

(ert-deftest niwa-loading/features ()
  (should (string-match-p "niwa-test-home-" (getenv "HOME")))
  (let* ((root (file-name-directory (locate-library "niwa")))
         (fixture (file-name-concat root "test/fixtures/loading.el"))
         (compiled (make-temp-file "niwa-loading-compiled-" t))
         (states (list (make-temp-file "niwa-loading-session-" t)
                       (make-temp-file "niwa-loading-session-" t))))
    (cl-flet ((chains (entry state)
                ;; The first send saves a session that a second Emacs resumes,
                ;; and a restored lobby then opens it for a guest.
                (let ((run (lambda (scenario &optional state)
                             (list (format "%s %s" entry scenario)
                                   `(progn
                                      (setq load-path ',(cons entry load-path))
                                      (load ,fixture nil t)
                                      (niwa-test-loading ',scenario ,state))))))
                  (append (mapcar (lambda (scenario) (list (funcall run scenario)))
                                  '(commands stop-shares installation find-file handoff-progress
                                    request-progress artifacts gptel chat chat-in-directory
                                    tools renderers live-execution claude worker-teardown
                                    native-btw lobby room notes note-lifecycle))
                          (list (mapcar (lambda (scenario) (funcall run scenario state))
                                        '(send resume lobby-open)))))))
      (unwind-protect
          (progn
            ;; Compile every file in one process, as package managers do, so
            ;; earlier files' definitions are known while later ones compile.
            ;; Source siblings preserve ordinary prompt and resource resolution.
            (dolist (file (directory-files root t "\\`niwa.*\\.el\\'"))
              (make-symbolic-link file (file-name-concat compiled (file-name-nondirectory file))))
            (should-not
             (niwa-loading--run-chains
              (cons (list (list "compile"
                                `(progn
                                   (setq load-path ',(cons compiled load-path))
                                   (require 'bytecomp)
                                   ;; Terminal-only Emacs builds lack this primitive.
                                   (fmakunbound 'font-info)
                                   (let ((byte-compile-error-on-warn t)
                                         (byte-compile-verbose nil))
                                     (dolist (file (directory-files ,compiled t "\\.el\\'"))
                                       (unless (byte-compile-file file)
                                         (error "Compilation failed: %s" file)))))))
                    (chains root (car states)))))
            (should-not (niwa-loading--run-chains (chains compiled (cadr states)))))
        (delete-directory compiled t)
        (mapc (lambda (state) (delete-directory state t)) states)))))

(ert-deftest niwa-loading/cold-inbox-mail ()
  "Restored source mail needs Inbox authority, even on cold engine entry."
  (let (failures)
    (dolist (engine '(gptel acp))
      (pcase-let ((`(,status ,output)
                   (niwa-loading--emacs
                    `(progn
                       (setq load-path ',load-path)
                       (require 'cl-lib)
                       (require 'niwa-claude-code-context)
                       (require 'niwa-tools)
                       (when (featurep 'niwa-workspace-inbox)
			 (error "Inbox was preloaded"))
                       (let* ((workspace (niwa-workspace--create :type 'project :root (getenv "HOME")))
                              (session (niwa-session--create :workspace workspace))
                              (source '(:id "inbox-copy" :type REQUEST :sender "/inbox/forge"
					    :recipient "/root" :payload "SOURCE-MARKER"
					    :meta (:connection "forge" :event-id "event" :epoch 1)))
                              (ordinary '(:id "ordinary" :type REPORT :sender "/task"
                                              :recipient "/root" :payload "ORDINARY-MARKER"))
                              (data (list :messages []))
                              (info (list :data data))
                              body)
			 (niwa-session--set-messages session (list ordinary source))
			 (setq body
                               (if (eq ',engine 'acp)
                                   (let ((request (niwa-request--create :session session)))
                                     (setf (niwa-engine-info request) info)
                                     (niwa-claude-code-context-prepare request t))
				 (cl-letf (((symbol-function 'niwa-tools--context-for)
                                            (lambda (_) session))
                                           ((symbol-function 'niwa-tools--insert-session-injected-prompt)
                                            #'always))
                                   (niwa-tools--handle-message-inject (gptel-make-fsm :info info))
                                   (mapconcat (lambda (item) (plist-get item :content))
                                              (plist-get data :messages) "\n"))))
			 (unless (and (string-search "ORDINARY-MARKER" body)
                                      (not (string-search "SOURCE-MARKER" body))
                                      (memq source (niwa-session-messages session)))
                           (error "Cold %s failed: ordinary=%s source=%s held=%s" ',engine
                                  (and (string-search "ORDINARY-MARKER" body) t)
                                  (and (string-search "SOURCE-MARKER" body) t)
                                  (and (memq source (niwa-session-messages session)) t))))))))
	(unless (= 0 status)
          (push (or (seq-find (lambda (line) (string-search "Cold " line)) (split-string output "\n"))
                    (car (split-string output "\n" t)))
		failures))))
    (should-not failures)))

(ert-deftest niwa-loading/deferred-tables ()
  "Deferred table cases initialize their view without earlier composer cases."
  (pcase-let ((`(,status ,output)
               (niwa-loading--emacs
                `(progn
                   (setq load-path ',load-path)
                   (load ,(file-name-concat
                           (file-name-directory (locate-library "niwa"))
                           "test/test-niwa-view-table-deferred.el") nil t)
                   (ert-run-tests-batch-and-exit
                    "^niwa-view-table-rerender/deferred/test@")))))
    (ert-info (output)
      (should (equal 0 status))
      (should (string-match-p "5 results as expected, 0 unexpected" output)))))

(ert-deftest niwa-loading/completion-verb ()
  "The completion classifier loads on first use from the notice, breadcrumb and projection."
  (pcase-let ((`(,status ,output)
               (niwa-loading--emacs
                `(progn
                   (setq load-path ',load-path)
                   (require 'niwa-collaboration-projection)
                   (require 'niwa-view-audit)
                   (when (featurep 'niwa-tool-exec)
                     (error "Classifier module loaded before first use"))
                   (let ((notice (niwa-view--mail-notice
                                  "<agent-message type=\"MONITOR_TERMINAL\" description=\"w\" termination=\"exited\">"
                                  'agent-message "/root" ""))
                         (record (niwa-collaboration--forwarded-execution-record
                                  '(:owner "/root" :execution-id "e"
                                    :facts (:kind monitor :termination exited)))))
                     (unless (and (string-prefix-p "Monitor \"w\" ended" (car notice))
                                  (equal "ended" (plist-get record :verb))
                                  (equal "Ended" (niwa-view-audit-breadcrumb-status
                                                  '(:facts (:termination exited)))))
                       (error "Unexpected verbs: %S %S" notice record)))
                   (princ "ok")))))
    (ert-info (output)
      (should (equal 0 status))
      (should (equal "ok" output)))))

(ert-deftest niwa-loading/viewport-entries ()
  (dolist (entry '(niwa-view-zone niwa-view-viewport niwa-view-composer))
    (pcase-let ((`(,status ,output)
                 (niwa-loading--emacs
                  `(progn
                     (setq load-path ',load-path)
                     (require ',entry)
                     (with-temp-buffer
                       (switch-to-buffer (current-buffer))
                       (pcase ',entry
                         ('niwa-view-zone
                          (cl-assert (not (featurep 'niwa-view-viewport)))
                          (let ((start (point-marker)))
                            (niwa-view-zone-reconcile
                             'status start start '((:namespace status :id row :body "Status"))))
                          (cl-assert (string-search "Status" (buffer-string))))
                         ('niwa-view-viewport
                          (niwa-view-viewport-apply
                           (niwa-view-viewport-capture nil)
                           (list (list (selected-window) 1 :lost-p nil))))
                         ('niwa-view-composer
                          (niwa-view-call-preserving-user-view-state
                           (lambda () (insert "written")))
                          (cl-assert (equal "written" (buffer-string))))))
                     (cl-assert (featurep 'niwa-view-viewport))
                     ,(unless (eq entry 'niwa-view-composer)
                        '(cl-assert (not (featurep 'niwa-view-composer))))))))
      (ert-info ((format "Cold %s: %s" entry output))
        (should (zerop status))
        (should (equal output ""))))))

(provide 'test-niwa-loading)
;;; test-niwa-loading.el ends here
