;;; test-niwa-compact.el -- Tests for niwa-compact.el -*- lexical-binding: t -*-

;;; Commentary:

;;; Code:

(require 'cl-lib)
(require 'gptel-request)
(require 'niwa)
(require 'niwa-agent-control)
(require 'niwa-agent-exec)
(require 'niwa-agent-runtime)
(require 'niwa-auth)
(require 'niwa-compact)
(require 'niwa-compact-estimation)
(require 'niwa-compact-evidence)
(require 'niwa-compact-run)
(require 'niwa-compact-target)
(require 'niwa-context-delivery)
(require 'niwa-context-summary)
(require 'niwa-execution-transcript)
(require 'niwa-goal)
(require 'niwa-gptel-retry)
(require 'niwa-history)
(require 'niwa-mentions)
(require 'niwa-models)
(require 'niwa-reminders)
(require 'niwa-hooks)
(require 'niwa-session-persistence)
(require 'niwa-structs)
(require 'niwa-system)
(require 'niwa-tool-fs-read)
(require 'niwa-tools)
(require 'niwa-utilities)
(require 'niwa-view)
(require 'niwa-view-composer)
(require 'niwa-view-render)
(require 'niwa-view-stream)
(require 'niwa-working-context)
(require 'niwa-workspace)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name
               load-file-name
               byte-compile-current-file))
          "helpers"))
(require 'niwa-compact-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-compact-test-support"))

(defvar gptel--request-params)
(defvar gptel-backend)
(defvar gptel-max-tokens)
(defvar gptel-model)
(defvar gptel-reasoning-effort)


(niwa-deftest niwa-compact ()
  ,test
  (test)
  :doc "refuses direct invocation from historical segment inspection"
  (niwa-view-test--with-buffers
    (with-current-buffer view-buf
      (cl-letf (((symbol-function 'niwa-view-historical-segment-p)
                 (lambda () t)))
        (should-error (niwa-compact) :type 'user-error))))

  :doc "loads facade-owned compaction gates without the umbrella"
  (let ((root (file-name-directory (locate-library "niwa-compact")))
        (emacs (expand-file-name invocation-name invocation-directory)))
    (with-temp-buffer
      (should
       (= 0
          (call-process
           emacs nil t nil "--batch" "-Q" "-L" root
           "--eval"
           (prin1-to-string
            '(progn
               (require 'niwa-compact)
               (let ((niwa-compact-auto nil))
                 (niwa--compact-auto-eligible-p))
               (unless (and (featurep 'niwa-compact-run)
                            (featurep 'niwa-compact-target))
                 (error "Facade did not load compaction owners")))))))
      (should (string-empty-p (string-trim (buffer-string)))))))


(niwa-deftest niwa--compact-should-compact-p (:vars* ((niwa-compaction 'legacy)))
  ,test
  (test)
  :doc "persists both budgets and fallback provenance even below the trigger"
  (let* ((root (make-temp-file "niwa-context-diagnostics-" t))
         (workspace (niwa-workspace--create
                     :type 'project :id "context-diagnostics" :root root
                     :name "context-diagnostics"))
         (session (niwa-session-create "main" workspace root))
         (gptel-model (make-symbol "unknown-target"))
         (gptel-backend nil)
         (gptel-max-tokens nil)
         (gptel--request-params nil)
         (summary-model (make-symbol "known-summary"))
         (niwa-model-context-limit nil)
         (niwa-model-reserve-tokens 20000)
         (niwa-compact-estimation-token-threshold 0.8))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session)
          (setf (niwa-session-save-path session) root)
          (put summary-model :context-window 1000)
          (cl-letf (((symbol-function 'niwa-compact-estimation-workload-policy)
                     (lambda () (list :model summary-model))))
            (should-not (niwa--compact-should-compact-p 10)))
          (let ((entry (with-temp-buffer
                         (insert-file-contents
                          (file-name-concat root "telemetry-log.eld"))
                         (read (current-buffer)))))
            (should (eq 'compaction-threshold-evaluated (plist-get entry :event)))
            (should (= 128000 (plist-get entry :model-context-window)))
            (should (eq 'built-in-fallback (plist-get entry :model-context-source)))
            (should (= 20000 (plist-get entry :target-reserve-tokens)))
            (should (= 108000 (plist-get entry :target-usable-tokens)))
            (should (= 86400 (plist-get entry :target-threshold)))
            (should (equal (symbol-name summary-model)
                           (symbol-name (plist-get entry :summary-model))))
            (should (= 1000000 (plist-get entry :summary-context-window)))
            (should (eq 'model-metadata (plist-get entry :summary-context-source)))
            (should (= 20000 (plist-get entry :summary-reserve-tokens)))
            (should (= 980000 (plist-get entry :summary-usable-tokens)))
            (should (= 784000 (plist-get entry :summary-threshold)))
            (should (= 0.8 (plist-get entry :threshold-ratio)))
            (should (= 86400 (plist-get entry :threshold)))))
      (delete-directory root t))))

(niwa-deftest niwa--compact-provider-wait
  (:doc "injects reminders and records dispatch before forwarding the FSM wait")
  (let* ((session (niwa-session--create :name "provider-dispatch"))
         (buffer (generate-new-buffer " *compact-provider-dispatch*"))
         (fsm (gptel-make-fsm
               :info (list :buffer buffer :niwa-request-id "request-1"
                           :model 'model :reasoning-effort 'high)))
         captured forwarded events)
    (unwind-protect
        (progn
          (with-current-buffer buffer (setq-local niwa--session session))
          (cl-letf (((symbol-function 'niwa-telemetry-record)
                     (lambda (_session event &rest props)
                       (setq captured (cons event props))))
                    ((symbol-function 'gptel--handle-wait)
                     (lambda (value)
                       (push 'provider events)
                       (setq forwarded value)))
                    ((symbol-function 'niwa-context-delivery-stage)
                     (lambda (_fsm) (push 'context events)))
                    ((symbol-function 'niwa-reminders--handle-inject)
                     (lambda (_fsm &optional _validate) (push 'reminders events))))
            (niwa--compact-provider-wait fsm))
          (should (eq fsm forwarded))
          (should (equal '(context reminders provider) (nreverse events)))
          (should (eq 'provider-dispatch (car captured)))
          (should (equal "request-1"
                         (plist-get (cdr captured) :request-id))))
      (kill-buffer buffer))))

(niwa-deftest niwa--compact-provider-wait/unreadable-instructions
  (:doc "failed guidance refresh settles WAIT even after diff preparation returns")
  (let* ((root (make-temp-file "niwa-compact-guidance-" t))
         (dir (file-name-concat root "sub"))
         (file (file-name-concat dir "AGENTS.md"))
         (source (file-name-concat dir "example.el"))
         (workspace (niwa-workspace--create :type 'project :id root :root root :name "test"))
         (niwa-context-components '(environment)))
    (unwind-protect
        (progn
          (make-directory dir)
          (with-temp-file source (insert "example"))
          (dolist (queued '(nil t))
            (with-temp-buffer
              (setq-local niwa--session (niwa-session-create "main" workspace root)
                          niwa--current-request (niwa-request--create))
              (if queued
                  (progn
                    (with-temp-file file (insert "queued"))
                    (niwa-tool-fs-read--queue-workspace-instructions source)
                    (should niwa-reminders--turn-events)
                    (delete-file file))
                (setf (niwa-session-workspace-instruction-hashes niwa--session)
                      (list (cons (list "/root" file) "previous"))))
              (make-directory file)
              (let* ((fsm (gptel-make-fsm :state 'WAIT :handlers nil
                                          :info (list :buffer (current-buffer)
                                                      :data (list :messages []))))
                     (before (copy-tree (niwa-session-workspace-instruction-hashes niwa--session)))
                     resume sent)
                (cl-letf (((symbol-function 'niwa-reminders-prepare-edited-files)
                           (lambda (_fsm continuation) (setq resume continuation) #'ignore))
                          ((symbol-function 'niwa--compact-provider-send) (lambda (_) (setq sent t)))
                          ((symbol-function 'gptel--update-status) #'ignore))
                  (niwa--compact-provider-wait fsm)
                  (should (eq 'WAIT (gptel-fsm-state fsm)))
                  (with-temp-buffer (funcall resume fsm)))
                (should (eq 'ERRS (gptel-fsm-state fsm)))
                (should-not sent)
                (should (string-search file (plist-get (plist-get (gptel-fsm-info fsm) :error) :message)))
                (should (equal before (niwa-session-workspace-instruction-hashes niwa--session))))
              (delete-directory file))))
      (delete-directory root t))))

(niwa-deftest niwa--compact-provider-dispatch/overflow-summary
  (:doc "a size refusal summarizes once and reports what that summary did")
  (let ((buffer (generate-new-buffer " *compact-overflow*")))
    (unwind-protect
        (pcase-dolist (`(,before ,run-result ,runs ,wording)
                       '((nil :skip 1 "(automatic compaction was skipped)")
                         ;; A gate summary just ran for this dispatch.
                         (done nil 0 "after automatic compaction")))
          (let ((fsm (gptel-make-fsm
                      :info (list :buffer buffer :niwa-overflow-summary before)))
                (niwa-compact-auto t) (started 0) reason)
            (cl-letf (((symbol-function 'niwa-context-delivery-stage) #'ignore)
                      ((symbol-function 'niwa-reminders--handle-inject)
                       (lambda (&rest _) (signal 'niwa-context-too-large '(300 200))))
                      ((symbol-function 'niwa-goal-pause-runtime-failure) #'ignore)
                      ((symbol-function 'niwa-compact-target-main-target)
                       (lambda () (list :buffer buffer)))
                      ((symbol-function 'niwa-compact-evidence-find-boundary) (lambda () 1))
                      ((symbol-function 'niwa-compact-estimation-target-policy) #'ignore)
                      ((symbol-function 'niwa-compact-estimation-workload-policy) #'ignore)
                      ((symbol-function 'niwa-compact-run-start)
                       (lambda (&rest args)
                         (cl-incf started)
                         (funcall (plist-get args :callback) run-result)))
                      ((symbol-function 'niwa--compact-target-provider-wait)
                       (lambda (_target fsm) (niwa--compact-provider-dispatch fsm)))
                      ((symbol-function 'niwa--compact-terminate-request)
                       (lambda (_fsm _status why &rest _) (setq reason why))))
              (niwa--compact-provider-dispatch fsm))
            (should (= runs started))
            (should (string-search wording reason))))
      (kill-buffer buffer))))

(niwa-deftest niwa--compact-provider-dispatch/overflow-summary-scope
  (:doc "a sent request ends the attempt, so a later overflow gets its own")
  (let* ((buffer (generate-new-buffer " *compact-overflow-sent*"))
         (fsm (gptel-make-fsm :info (list :buffer buffer :niwa-overflow-summary 'done))))
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-context-delivery-stage) #'ignore)
                  ((symbol-function 'niwa-reminders--handle-inject) #'ignore)
                  ((symbol-function 'niwa--compact-provider-send) #'ignore))
          (niwa--compact-provider-dispatch fsm)
          (should-not (plist-get (gptel-fsm-info fsm) :niwa-overflow-summary)))
      (kill-buffer buffer))))

;; The full estimate alone would refuse the second request.
(niwa-deftest niwa--compact-provider-dispatch/measured-continuation
  (:doc "checks a tool loop's next request against measured usage")
  (with-temp-buffer
    (let* ((big (make-string 6000 ?x))
           (data (list :input (vector (list :role "user" :content "start"))))
           (info (list :buffer (current-buffer) :data data))
           (fsm (gptel-make-fsm :info info)) (sent 0) refused)
      (cl-letf (((symbol-function 'niwa-context-delivery-stage) #'ignore)
                ((symbol-function 'niwa-model-usable-input-tokens) (lambda (_) 2000))
                ((symbol-function 'niwa-compact-estimation-target-policy) #'ignore)
                ((symbol-function 'niwa-reminders--handle-inject)
                 (lambda (fsm validate) (funcall validate (plist-get (gptel-fsm-info fsm) :data)) nil))
                ((symbol-function 'niwa--compact-overflow-retry) #'ignore)
                ((symbol-function 'niwa-goal-pause-runtime-failure) #'ignore)
                ((symbol-function 'niwa--compact-terminate-request) (lambda (&rest _) (setq refused t)))
                ((symbol-function 'niwa--compact-provider-send) (lambda (_) (cl-incf sent))))
        (niwa--compact-provider-dispatch fsm)
        (cl-flet ((continue (input)
                    (plist-put info :tokens (list :input input :output 100))
                    (plist-put data :input
                               (vconcat (plist-get data :input)
                                        (list (list :type "function_call" :arguments big)
                                              (list :type "function_call_output" :output "ok"))))
                    (niwa--compact-provider-dispatch fsm)))
          (continue 500)
          (continue 900)
          (should (equal '(3 nil) (list sent refused)))
          ;; Measured usage also refuses what the full estimate would admit.
          (setq data (plist-put info :data (list :input (vector (list :role "user" :content "start"))))
                data (plist-get info :data))
          (plist-put info :niwa-request-base nil)
          (niwa--compact-provider-dispatch fsm)
          (setq big "small")
          (continue 1900)
          (should (equal '(4 t) (list sent refused))))))))

(niwa-deftest niwa--compact-provider-dispatch/overflow-image-resume
  (:quiet t :vars ((installed (advice-member-p #'niwa-history--prepare-buffer-advice
                                               'gptel--create-prompt-buffer)))
   :before-each (unless installed (niwa-history-install))
   :after-each (unless installed (niwa-history-uninstall)))
  (dolist (case '(text media both too-large changed))
    (dolist (strategy '(legacy t))
      (with-temp-buffer
        (niwa--transcript-org-mode)
        (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses) gptel-model 'fixture
                    niwa--session (niwa-session--create) niwa-compaction strategy)
        (insert "Input λ")
        (let* ((media (memq case '(media both too-large)))
               (expanded (unless (eq case 'media) "Expanded λ"))
               (image (make-temp-file "niwa-submit" nil ".png" "pixels"))
               (info (list :buffer (current-buffer) :backend gptel-backend :model gptel-model
                           :position (point-marker)
                           :niwa-submitted-media (when media (list (list image "image/png")))
                           :niwa-attachments (list (list nil nil t))
                           :niwa-dispatch-input (list :original "Input λ" :prepared "Input λ" :sent expanded
                                                      :begin (copy-marker 1) :end (point-marker))
                           :data (list :input (vector (list :role "user" :content (or expanded "Input λ"))))))
               (fsm (gptel-make-fsm :info info))
               (refusals (if (eq case 'too-large) 2 1)) (summaries 0) sent failure reason)
          (cl-letf (((symbol-function 'niwa-context-delivery-stage) #'ignore)
                    ((symbol-function 'niwa-reminders--handle-inject)
                     (lambda (&rest _)
                       (when (>= (cl-decf refusals) 0) (signal 'niwa-context-too-large '(300 200)))))
                    ((symbol-function 'niwa-compact-evidence-find-boundary) (lambda () 1))
                    ((symbol-function 'niwa-compact-estimation-target-policy) #'ignore)
                    ((symbol-function 'niwa-compact-estimation-workload-policy) #'ignore)
                    ((symbol-function 'niwa-compact-run-start)
                     (lambda (&rest args)
                       (cl-incf summaries)
                       (erase-buffer)
                       (insert (niwa-session-artifacts-summary-block "Prior work.")
                               (if (eq case 'changed) "Other" "Input λ"))
                       (funcall (plist-get args :callback) nil)))
                    ((symbol-function 'niwa--compact-terminate-request)
                     (lambda (_fsm _status why &rest _) (setq reason why)))
                    ((symbol-function 'niwa--compact-main-failure)
                     (lambda (_target _fsm err) (setq failure err)))
                    ((symbol-function 'niwa-gptel-retry-dispatch)
                     (lambda (_)
                       (setq sent (decode-coding-string (json-serialize (plist-get info :data)
                                                                        :false-object :json-false) 'utf-8)))))
            (unwind-protect (niwa-tools--handle-steering-inject fsm) (delete-file image))
            (niwa--compact-provider-dispatch fsm))
          (should (= 1 summaries))
          (if (eq case 'changed)
              (progn
                (should-not sent)
                (should (string-search "retained question" failure)))
            (should-not failure)
            (if (eq case 'too-large)
                (progn
                  (should-not sent)
                  (should (string-search "exceed" reason))
                  (should (string-search (file-name-nondirectory image) reason)))
              (should-not reason)
              (should (string-search (or expanded "Input λ") sent))
              (when expanded
                (should-not (string-search "Input λ" sent))
                (let ((span (car (niwa-transcript-audit-buffer-spans 'transformed-dispatch))))
                  (should (equal expanded (plist-get (plist-get span :record) :text)))))
              (when media
                (should (= (1- (length (plist-get (plist-get info :data) :input)))
                           (nth 3 (car (plist-get info :niwa-attachments)))))
                (let ((bytes (base64-encode-string "pixels" t)))
                  (should (= 2 (length (split-string sent (regexp-quote bytes)))))
                  (goto-char (point-max))
                  (insert (propertize "Answer.\n" 'gptel 'response) "Later")
                  (niwa--compact-rebuild-info-data-from-buffer fsm (current-buffer))
                  (should (eq (eq strategy t)
                              (and (string-search bytes (json-serialize (plist-get info :data) :false-object :json-false)) t))))))))))))

(niwa-deftest niwa--compact-provider-wait/prepared-diffs
  (:doc "a cancelled request ends a dispatch still waiting on its diffs")
  ;; Nothing else moves a machine that has not sent its request out of WAIT:
  ;; gptel's abort only finds requests with a live process.
  (let* ((session (niwa-session--create :name "provider-prepare"))
         (buffer (generate-new-buffer " *compact-provider-prepare*"))
         (request (niwa-request--create :id "request-2"))
         (fsm (gptel-make-fsm
               :info (list :buffer buffer :niwa-request request)))
         stopped transitions forwarded)
    (unwind-protect
        (progn
          (with-current-buffer buffer (setq-local niwa--session session))
          (cl-letf (((symbol-function 'niwa-telemetry-record) #'ignore)
                    ((symbol-function 'niwa-reminders-prepare-edited-files)
                     (lambda (_fsm _continuation)
                       (lambda () (setq stopped t))))
                    ((symbol-function 'gptel--handle-wait)
                     (lambda (_) (setq forwarded t)))
                    ((symbol-function 'gptel--fsm-transition)
                     (lambda (_fsm state) (push state transitions))))
            (niwa--compact-provider-wait fsm)
            (should-not forwarded)
            (should-not transitions)
            (niwa-request-cancel request)
            (should stopped)
            (should (equal '(ABRT) transitions))
            (should-not forwarded)))
      (kill-buffer buffer))))

(niwa-deftest niwa--compact-transform-auto (:vars* ((niwa-compaction 'legacy)))
  ,test
  (test)
  :doc "successful auto-compaction preserves later prompt-buffer transforms"
  (let ((source-buf (generate-new-buffer " *niwa-compact-source*"))
        (prompt-buf (generate-new-buffer " *niwa-compact-prompt*"))
        (continued nil)
        fsm)
    (unwind-protect
        (progn
          (with-current-buffer source-buf
            (org-mode)
            (setq-local niwa-compact-run-in-flight nil)
            (setq-local niwa--view-buffer nil)
            (insert "Old prompt\n")
            (insert (propertize "Old response\n" 'gptel 'response))
            (insert "Pending prompt\n"))
          (with-current-buffer prompt-buf
            (org-mode)
            (insert-buffer-substring source-buf))
          (setq fsm (gptel-make-fsm
                     :info (list :buffer source-buf)))
          (cl-letf (((symbol-function 'niwa--compact-should-compact-p)
                       (lambda (&optional _token-estimate)
                         '(:summary-policy nil :target-pressure nil)))
                      ((symbol-function 'niwa-compact-run-start)
                       (lambda (&rest args)
                         (with-current-buffer prompt-buf
                           (goto-char (point-min))
                           (insert "Late prefix\n")
                           (when-let* ((start (niwa-compact-evidence-find-boundary)))
                             (goto-char start)
                             (insert "Late context\n\n"))
                           (goto-char (point-max))
                           (insert "Concurrent gptel context\n")
                           (setq gptel-system-prompt
                                 (concat "Concurrent gptel context\n\n"
                                         gptel-system-prompt)))
                         (with-current-buffer source-buf
                           (setq-local niwa-compact-target-current-request-reminder
                                       "Re-read /tmp/old.el")
                           (setq-local
                            niwa-compact-target-current-request-hook-context
                            "<hook-context>\n<hook-event name=\"SessionStart\">\ncompact context\n</hook-event>\n</hook-context>")
                           (let ((inhibit-read-only t))
                             (erase-buffer)
                             (insert "#+begin_summary\nSummary\n#+end_summary\n")
                             (insert "Tail prompt\n")
                             (insert (propertize "Tail response\n"
                                                 'gptel 'response))
                             (insert "Pending prompt\n")))
                         (funcall (plist-get args :callback) nil))))
              (with-current-buffer prompt-buf
                (let ((gptel-backend nil)
                      (gptel-model nil)
                      (gptel-reasoning-effort 'high)
                      (gptel-system-prompt "Effective system")
                      (gptel-max-tokens nil)
                      (gptel--request-params nil))
                  (niwa--compact-transform-auto
                   (lambda () (setq continued t))
                   fsm))))
          (with-current-buffer prompt-buf
            (let* ((text (buffer-string))
                   (snapshot
                    (plist-get (gptel-fsm-info fsm)
                               :niwa-model-context))
                   (context-start
                    (string-match "Concurrent gptel context\n" text)))
              (should continued)
              (should (string-match-p "Summary" text))
              (should (string-match-p "Late prefix" text))
              (should (string-match-p "Late context" text))
              (let ((first (string-match "compact context" text)))
                (should first)
                (should-not (string-match "compact context" text (1+ first))))
              ;; The file-reference reminder is staged for the WAIT
              ;; injector rather than written into the prompt text.
              (should (equal '((:type compact-file-references
                                :body "Re-read /tmp/old.el"))
                             (plist-get (gptel-fsm-info fsm)
                                        :niwa-reminder-entries)))
              (should-not (string-match-p "<system-reminder>" text))
              (should-not (string-match-p "Old prompt" text))
              (should (string-match-p "Pending prompt" text))
              (should context-start)
              (should-not (string-match-p "Concurrent gptel context"
                                          snapshot))
              (should (string-match-p "Late context" snapshot))
              (should (string-match-p "compact context" snapshot))
              (let ((locals
                     (plist-get (gptel-fsm-info fsm)
                                :niwa-request-locals)))
                (should (equal "Effective system"
                               (alist-get 'gptel-system-prompt locals)))
                (should (eq 'high
                            (alist-get 'gptel-reasoning-effort locals))))))
          (with-current-buffer source-buf
            (should-not niwa-compact-target-current-request-reminder)
            (should-not niwa-compact-target-current-request-hook-context)))
      (when (buffer-live-p source-buf)
        (kill-buffer source-buf))
      (when (buffer-live-p prompt-buf)
        (kill-buffer prompt-buf))))

  :doc "blocks target-pressure prompt without a transcript boundary"
  (let ((source-buf (generate-new-buffer " *niwa-compact-source*"))
        (prompt-buf (generate-new-buffer " *niwa-compact-prompt*"))
        (continued 0) failure)
    (unwind-protect
        (progn
          (with-current-buffer source-buf
            (org-mode)
            (insert "No response boundary\n"))
          (with-current-buffer prompt-buf
            (org-mode)
            (insert-buffer-substring source-buf))
          (let ((fsm (gptel-make-fsm :info (list :buffer source-buf))))
            (cl-letf (((symbol-function 'niwa--compact-should-compact-p)
                       (lambda (&optional _tokens)
                         '(:summary-policy nil :target-pressure t)))
                      ((symbol-function 'niwa--compact-auto-failure)
                       (lambda (_fsm _buffer err) (setq failure err))))
              (with-current-buffer prompt-buf
                (niwa--compact-transform-auto
                 (lambda () (cl-incf continued)) fsm))))
          (should (= continued 0))
          (should (string-match-p "No compactable history" failure)))
      (when (buffer-live-p source-buf)
        (kill-buffer source-buf))
      (when (buffer-live-p prompt-buf)
        (kill-buffer prompt-buf))))

  :doc "auto threshold uses source baselines and transformed prompt growth"
  (dolist (baseline '(t nil))
    (let ((source-buf (generate-new-buffer " *niwa-compact-source*"))
          (prompt-buf (generate-new-buffer " *niwa-compact-prompt*"))
          (ran nil)
          (continued nil))
      (unwind-protect
          (progn
            (with-current-buffer source-buf
              (org-mode)
              (setq-local niwa-compact-run-in-flight nil)
              (insert "Old prompt\n")
              (insert (propertize "Old response\n" 'gptel 'response))
              (insert "Small pending\n")
              (when baseline
                (setq-local niwa-compact-estimation--known-token-baseline
                            (list :tokens 100
                                  :position (copy-marker (point-max))))))
            (with-current-buffer prompt-buf
              (org-mode)
              (if baseline
                  (insert "tiny\n")
                (insert-buffer-substring source-buf)
                (insert (make-string 400 ?x))))
            (let ((fsm (gptel-make-fsm
                        :info (list :buffer source-buf))))
              (cl-letf (((symbol-function 'niwa--compact-auto-eligible-p)
                         (lambda () t))
                        ((symbol-function 'niwa-compact-run-start)
                         (lambda (&rest args)
                           (setq ran t)
                           (funcall (plist-get args :callback) :skip))))
                (with-current-buffer prompt-buf
                  (let ((niwa-compact-estimation-token-threshold 0.5)
                        (niwa-model-context-limit 200)
                        (gptel-backend nil)
                        (gptel-model nil)
                        (gptel-max-tokens nil)
                        (gptel--request-params nil))
                    (niwa--compact-transform-auto
                     (lambda () (setq continued t))
                     fsm)))))
            (should ran)
            (should continued))
        (when (buffer-live-p source-buf)
          (kill-buffer source-buf))
        (when (buffer-live-p prompt-buf)
          (kill-buffer prompt-buf)))))

  :doc "summarizer pressure triggers before target-model pressure"
  (let ((source-buf (generate-new-buffer " *niwa-compact-source*"))
        (prompt-buf (generate-new-buffer " *niwa-compact-prompt*"))
        captured-args captured-policy)
    (unwind-protect
        (progn
          (put 'niwa-target-model :context-window 2)
          (put 'niwa-summary-model :context-window 0.2)
          (with-current-buffer source-buf
            (org-mode)
            (setq-local niwa-compact-run-in-flight nil)
            (insert "Old prompt\n")
            (insert (propertize "Old response\n" 'gptel 'response))
            (insert "Pending\n")
            (setq-local niwa-compact-estimation--known-token-baseline
                        (list :tokens 200
                              :position (copy-marker (point-max)))))
          (with-current-buffer prompt-buf
            (org-mode)
            (insert-buffer-substring source-buf))
          (let ((fsm (gptel-make-fsm :info (list :buffer source-buf))))
            (cl-letf (((symbol-function 'niwa--compact-auto-eligible-p)
                       (lambda () t))
                      ((symbol-function 'niwa-model-resolve-workload)
                       (lambda (&rest _)
                         '(:backend nil :model niwa-summary-model)))
                      ((symbol-function 'niwa-compact-run-start)
                       (lambda (&rest args)
                         (setq captured-args args
                               captured-policy
                               (plist-get
                                (gptel-fsm-info fsm)
                                :niwa-compaction-target-policy)))))
              (with-current-buffer prompt-buf
                (let ((niwa-compact-estimation-token-threshold 0.8)
                      (niwa-model-reserve-tokens 0)
                      (gptel-backend nil)
                      (gptel-model 'niwa-target-model)
                      (gptel-max-tokens 150)
                      (gptel--request-params '(:temperature 0.5)))
                  (niwa--compact-transform-auto #'ignore fsm)))))
          (should captured-args)
          (should
           (equal captured-policy
                  '(:backend nil :model niwa-target-model
                    :effort nil
                    :max-tokens 150
                    :request-params (:temperature 0.5))))
          (should-not (plist-get (plist-get captured-args :admission)
                                 :target-pressure))
          (should (eq (plist-get
                       (plist-get (plist-get captured-args :admission)
                                  :summary-policy)
                       :model)
                      'niwa-summary-model)))
      (when (buffer-live-p source-buf)
        (kill-buffer source-buf))
      (when (buffer-live-p prompt-buf)
        (kill-buffer prompt-buf)))))

(niwa-deftest niwa--compact-rebuild-info-data-from-buffer ()
  ,test
  (test)
  :doc "stages the current-request reminder before realizing continuation data"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-rebuild*"))
        captured roster-seen)
    (unwind-protect
        (progn
          (with-current-buffer chat-buf
            (org-mode)
            (setq-local niwa--session
                        (niwa-session--create
                         :name "plan" :plan-mode t))
            (setq-local niwa-compact-target-current-request-reminder
                        "Re-read /tmp/old.el")
            (insert "Prompt\n")
            (let ((response-start (point)))
              (insert "Response\n")
              (put-text-property response-start (point) 'gptel 'response))
            (insert "Tool result\n"))
          (let ((fsm (gptel-make-fsm
                      :info (list :buffer chat-buf
                                  :data 'old-data
                                  :niwa-reminder-entries
                                  (list '(:type agent-roster :body "changes"))
                                  :niwa-reminder-commits
                                  (list (lambda () (push 'changes roster-seen)))))))
            (cl-letf (((symbol-function 'gptel--create-prompt-buffer)
                       (lambda (&optional _prompt-end)
                         (let ((buf (generate-new-buffer
                                     " *niwa-compact-realize*")))
                           (with-current-buffer buf
                             (org-mode)
                             (insert-buffer-substring chat-buf))
                           buf)))
                      ((symbol-function 'niwa-tools-agent-roster)
                       (lambda (_owner &optional full-p)
                         (list :body (if full-p "whole" "changes")
                               :commit (lambda () (push 'whole roster-seen)))))
                      ((symbol-function 'gptel--realize-query)
                       (lambda (realize-fsm)
                         (let ((prompt-buffer
                                (plist-get (gptel-fsm-info realize-fsm)
                                           :data)))
                           (with-current-buffer prompt-buffer
                             (setq captured (buffer-string)))
                           (plist-put (gptel-fsm-info realize-fsm)
                                      :data 'realized)))))
              (niwa--compact-rebuild-info-data-from-buffer fsm chat-buf)
              (should (eq (plist-get (gptel-fsm-info fsm) :data) 'realized))
              ;; Staged for the WAIT injector, never inlined into the
              ;; rebuilt prompt text.
              (let ((entries (plist-get (gptel-fsm-info fsm)
                                        :niwa-reminder-entries)))
                (should (equal '(:type compact-file-references
                                 :body "Re-read /tmp/old.el")
                               (car entries)))
                (should (eq 'plan-mode (plist-get (cadr entries) :type)))
                (should (string-match-p
                         "<proposed_plan>\n"
                         (plist-get (cadr entries) :body)))
                ;; The summary dropped the sent roster: only the whole one remains.
                (should (equal '((:type agent-roster :body "whole"))
                               (seq-filter (lambda (entry)
                                             (eq (plist-get entry :type) 'agent-roster))
                                           entries)))
                ;; Commits run in order, so the whole roster's seen state wins.
                (mapc #'funcall (plist-get (gptel-fsm-info fsm) :niwa-reminder-commits))
                (should (eq 'whole (car roster-seen))))
              (should-not (string-match-p "<system-reminder>" captured))
              (with-current-buffer chat-buf
                (should-not niwa-compact-target-current-request-reminder)))))
      (when (buffer-live-p chat-buf)
        (kill-buffer chat-buf)))))

(niwa-deftest niwa--compact-main-wait-decision (:vars* ((niwa-compaction 'legacy)))
  ,test
  (test)
  :doc "evaluates continuation admission with the realized request policy"
  (let* ((chat-buf (generate-new-buffer " *niwa-compact-decision*"))
         (policy '(:backend chosen-backend :model chosen-model
                   :effort high :max-tokens 321
                   :request-params (:temperature 0)))
         (fsm (gptel-make-fsm
               :info (list :buffer chat-buf :history '(TRET)
                           :data 'realized
                           :niwa-compaction-target-policy policy)))
         captured)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-compact-estimation-estimate-data-tokens)
                   (lambda (data)
                     (should (eq data 'realized))
                     42))
                  ((symbol-function 'niwa--compact-should-compact-p)
                   (lambda (estimate)
                     (setq captured
                           (list estimate gptel-backend gptel-model
                                 gptel-reasoning-effort gptel-max-tokens
                                 gptel--request-params))
                     'admitted)))
          (should
           (equal (list :admission 'admitted :target-policy policy)
                  (niwa--compact-main-wait-decision fsm)))
          (should
           (equal '(42 chosen-backend chosen-model high 321
                       (:temperature 0))
                  captured)))
      (kill-buffer chat-buf))))

(niwa-deftest niwa--compact-defer-steering-p ()
  ,test
  (test)
  :doc "caches one admission decision for the final WAIT gate"
  (let* ((decision '(:admission (:target-pressure nil)))
         (fsm (gptel-make-fsm :info nil)))
    (cl-letf (((symbol-function 'niwa--compact-main-wait-decision)
               (lambda (_fsm) decision)))
      (should (equal '(:target-pressure nil)
                     (niwa--compact-defer-steering-p fsm)))
      (should (eq decision
                  (plist-get (gptel-fsm-info fsm)
                             :niwa-compaction-wait-decision))))))

(niwa-deftest niwa--compact-target-provider-wait ()
  ,test
  (test)
  :doc "root compaction reinjects steering before provider dispatch"
  (let ((fsm (gptel-make-fsm :info nil))
        events)
    (cl-letf (((symbol-function 'niwa-tools--handle-steering-inject)
               (lambda (_fsm skip-compaction-gate)
                 (push (list 'steering skip-compaction-gate) events)))
              ((symbol-function 'niwa--compact-provider-wait)
               (lambda (_fsm) (push 'provider events))))
      (niwa--compact-target-provider-wait '(:invocation nil) fsm))
    (should (equal '((steering t) provider) (nreverse events))))
  :doc "a new interaction hold prevents post-compact provider dispatch"
  (let ((fsm (gptel-make-fsm :info nil))
        sent)
    (cl-letf (((symbol-function 'niwa-tools--handle-steering-inject)
              (lambda (actual-fsm _skip-compaction-gate)
                 (setf (gptel-fsm-info actual-fsm)
                       (plist-put (gptel-fsm-info actual-fsm)
                                  :niwa-pending-input-hold t))))
              ((symbol-function 'niwa--compact-provider-wait)
               (lambda (_fsm) (setq sent t))))
      (niwa--compact-target-provider-wait '(:invocation nil) fsm))
    (should-not sent))
  :doc "agent compaction dispatches without root steering"
  (let ((fsm (gptel-make-fsm :info nil))
        events)
    (cl-letf (((symbol-function 'niwa-tools--handle-steering-inject)
               (lambda (&rest _) (error "Root steering called")))
              ((symbol-function 'niwa--compact-provider-wait)
               (lambda (_fsm) (push 'provider events))))
      (niwa--compact-target-provider-wait '(:invocation agent) fsm))
    (should (equal '(provider) (nreverse events)))))

(niwa-deftest niwa--compact-handle-wait (:vars* ((niwa-compaction 'legacy)))
  ,test
  (test)
  :doc "does not run continuation gate on initial INIT to WAIT"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
        (sent 0)
        (checked nil))
    (unwind-protect
        (let ((fsm (gptel-make-fsm
                    :info (list :buffer chat-buf
                                :history '(INIT)
                                :data (list :messages
                                            (vector
                                             (list :role "user"
                                                   :content
                                                   (make-string 400 ?x))))))))
          (cl-letf (((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf sent)))
                    ((symbol-function 'niwa--compact-should-compact-p)
                     (lambda (&optional _tokens)
                       (setq checked t)
                       t)))
            (niwa--compact-handle-wait fsm))
          (should (= sent 1))
          (should-not checked))
      (kill-buffer chat-buf)))

  :doc "initial refusal uses the realized model and rolls back staged guidance before any receipt"
  (dolist (stage '(nil t))
    (with-temp-buffer
      (let* ((model (make-symbol "small"))
             (gptel-model nil) (niwa-model-context-limit 100000)
             (text (make-string 2000 ?x))
             (data (list :messages (vector (list :role "user" :content (if stage "task" text)))))
             (before (gptel--json-encode data))
             (fsm (gptel-make-fsm :info (list :buffer (current-buffer) :backend (gptel--make-openai)
                                             :data data :model model :position (point-marker)
                                             :tokens '(:input 15))))
             committed sent)
        (put model :context-window 0.4)
        (if stage
            (niwa-reminders-stage-entry fsm 'test text (lambda () (setq committed t)))
          (niwa-reminders-stage-commit fsm (lambda () (setq committed t))))
        (cl-letf (((symbol-function 'gptel--handle-wait) (lambda (_) (setq sent t))))
          (niwa--compact-handle-wait fsm))
        (should (eq 'ERRS (gptel-fsm-state fsm)))
        (should (string-search "200 usable" (plist-get (gptel-fsm-info fsm) :status)))
        (should (equal before (gptel--json-encode data)))
        (should-not (plist-get (gptel-fsm-info fsm) :tokens))
        (should-not (or sent committed (> (buffer-size) 0))))))

  :doc "held pending input keeps WAIT open without provider dispatch"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-held-wait*"))
        (sent 0))
    (unwind-protect
        (let ((fsm
               (gptel-make-fsm
                :info (list :buffer chat-buf
                            :history '(TRET)
                            :niwa-pending-input-hold t))))
          (cl-letf (((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf sent))))
            (niwa--compact-handle-wait fsm))
          (should (= sent 0)))
      (kill-buffer chat-buf)))

  :doc "consumes the admission decision cached before steering injection"
  (with-temp-buffer
    (let* ((decision '(:admission admitted :target-policy nil))
           (fsm
            (gptel-make-fsm
             :info (list :buffer (current-buffer)
                         :niwa-compaction-wait-decision decision)))
           captured)
      (cl-letf (((symbol-function 'niwa--compact-main-wait-decision)
                 (lambda (_fsm) (error "Recomputed admission")))
                ((symbol-function 'niwa-compact-target-main-target)
                 (lambda () 'target))
                ((symbol-function 'niwa--compact-handle-target-wait)
                 (lambda (actual-fsm target admission
                          &optional _pending-start)
                   (setq captured (list actual-fsm target admission)))))
        (niwa--compact-handle-wait fsm))
      (should (equal (list fsm 'target 'admitted) captured))
      (should-not (plist-member (gptel-fsm-info fsm)
                                :niwa-compaction-wait-decision))))

  :doc "sends continuation directly when realized data is below threshold"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
        (sent 0)
        (ran nil))
    (unwind-protect
        (let ((fsm (gptel-make-fsm
                    :info (list :buffer chat-buf
                                :history '(TRET)
                                :data (list :messages
                                            (vector
                                             (list :role "user"
                                                   :content "small")))))))
          (with-current-buffer chat-buf
            (insert "Prompt\n")
            (insert (propertize "Response\n" 'gptel 'response))
            (insert "Tool result\n"))
          (cl-letf (((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf sent)))
                    ((symbol-function 'niwa--compact-auto-eligible-p)
                     (lambda () t))
                    ((symbol-function 'niwa-compact-run-start)
                     (lambda (&rest _args) (setq ran t))))
            (let ((niwa-compact-estimation-token-threshold 0.5)
                  (gptel-model nil)
                  (niwa-model-context-limit 200))
              (niwa--compact-handle-wait fsm)))
          (should (= sent 1))
          (should-not ran))
      (kill-buffer chat-buf)))

  :doc "preserves the realized reasoning effort during continuation admission"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
        captured-effort
        sent-effort)
    (unwind-protect
        (let ((fsm (gptel-make-fsm
                    :info (list
                           :buffer chat-buf
                           :history '(TRET)
                           :niwa-compaction-target-policy
                           '(:backend nil :model target-model
                             :effort max :max-tokens nil
                             :request-params nil)
                           :data '(:messages [])))))
          (with-current-buffer chat-buf
            (setq-local gptel-reasoning-effort 'medium))
          (cl-letf (((symbol-function 'niwa--compact-should-compact-p)
                     (lambda (&optional _tokens)
                       (setq captured-effort gptel-reasoning-effort)
                       nil))
                    ((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm)
                       (setq sent-effort gptel-reasoning-effort))))
            (niwa--compact-handle-wait fsm))
          (should (eq captured-effort 'max))
          (should (eq sent-effort 'max)))
      (kill-buffer chat-buf)))

  :doc "does not compact continuation when image payload is below media-aware threshold"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
        (sent 0)
        (ran nil))
    (unwind-protect
        (let* ((prefix "data:image/png;base64,")
               (url (concat prefix (make-string 400 ?A)))
               (fsm (gptel-make-fsm
                     :info (list :buffer chat-buf
                                 :history '(TRET)
                                 :data (list :messages
                                             (vector
                                              (list :role "user"
                                                    :content
                                                    (vector
                                                     (list :type "input_image"
                                                           :image_url
                                                           url)))))))))
          (with-current-buffer chat-buf
            (insert "Prompt\n")
            (insert (propertize "Response\n" 'gptel 'response))
            (insert "Tool result\n"))
          (cl-letf (((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf sent)))
                    ((symbol-function 'niwa-compact-run-start)
                     (lambda (&rest _args) (setq ran t))))
            (let ((niwa-compact-estimation-token-threshold 0.5)
                  (niwa-model-context-limit 200)
                  (niwa-compact-estimation-image-token-estimate 10))
              (niwa--compact-handle-wait fsm)))
          (should (= sent 1))
          (should-not ran))
      (kill-buffer chat-buf)))

  :doc "uses the realized request reserve instead of chat-buffer settings"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
        (sent 0)
        (ran nil))
    (unwind-protect
        (let ((fsm (gptel-make-fsm
                    :info
                    (list
                     :buffer chat-buf
                     :history '(TRET)
                     :niwa-compaction-target-policy
                     '(:backend nil :model nil :max-tokens 100
                       :request-params nil)
                     :data
                     (list :messages
                           (vector
                            (list :role "user"
                                  :content (make-string 240 ?x))))))))
          (with-current-buffer chat-buf
            (setq-local gptel-max-tokens nil)
            (insert "Prompt\n")
            (insert (propertize "Response\n" 'gptel 'response))
            (insert "Tool result\n"))
          (cl-letf (((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf sent)))
                    ((symbol-function 'niwa--compact-auto-eligible-p)
                     (lambda () t))
                    ((symbol-function 'niwa-compact-run-start)
                     (lambda (&rest args)
                       (setq ran t)
                       (funcall (plist-get args :callback) :skip))))
            (let ((niwa-compact-estimation-token-threshold 0.5)
                  (niwa-model-context-limit 200)
                  (niwa-model-reserve-tokens 0))
              (niwa--compact-handle-wait fsm)))
          (should ran)
          (should (= sent 1)))
      (kill-buffer chat-buf)))

  :doc "a skipped compaction sends above threshold only within usable context"
  (dolist (size '(240 400))
    (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
          (sent 0)
          (ran nil))
      (unwind-protect
          (let ((fsm (gptel-make-fsm
                      :info (list :buffer chat-buf
                                  :history '(TRET)
                                  :data (list :messages
                                              (vector
                                               (list :role "user"
                                                     :content
                                                     (make-string size ?x))))))))
            (with-current-buffer chat-buf
              (insert "Prompt\n")
              (insert (propertize "Response\n" 'gptel 'response))
              (insert "Tool result\n"))
            (cl-letf (((symbol-function 'gptel--handle-wait)
                       (lambda (_fsm) (cl-incf sent)))
                      ((symbol-function 'niwa--compact-auto-eligible-p)
                       (lambda () t))
                      ((symbol-function 'niwa-compact-run-start)
                       (lambda (&rest args)
                         (setq ran t)
                         (funcall (plist-get args :callback) :skip))))
              (let ((niwa-compact-estimation-token-threshold 0.5)
                    (gptel-model nil)
                    (niwa-model-context-limit 200))
                (niwa--compact-handle-wait fsm)))
            (should ran)
            (if (= size 240)
                (should (= sent 1))
              (should (zerop sent))
              (should (eq 'ERRS (gptel-fsm-state fsm)))
              (should (equal "context_length_exceeded"
                             (plist-get (plist-get (gptel-fsm-info fsm) :error) :type)))))
        (kill-buffer chat-buf))))

  :doc "suppresses original wait handler until compaction succeeds"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
        (sent 0)
        (rebuilt nil)
        callback)
    (unwind-protect
        (let ((fsm (gptel-make-fsm
                    :info (list :buffer chat-buf
                                :history '(TRET)
                                :data (list :messages
                                            (vector
                                             (list :role "user"
                                                   :content
                                                   (make-string 400 ?x))))))))
          (with-current-buffer chat-buf
            (insert "Prompt\n")
            (insert (propertize "Response\n" 'gptel 'response))
            (insert "Tool result\n"))
          (cl-letf (((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf sent)))
                    ((symbol-function 'niwa--compact-should-compact-p)
                     (lambda (&optional _tokens)
                       '(:summary-policy nil :target-pressure nil)))
                    ((symbol-function 'niwa-compact-run-start)
                     (lambda (&rest args)
                       (setq callback (plist-get args :callback))))
                    ((symbol-function
                      'niwa--compact-rebuild-info-data-from-buffer)
                     (lambda (_fsm _chat-buffer)
                       (setq rebuilt t))))
            (niwa--compact-handle-wait fsm)
            (should (= sent 0))
            (should callback)
            (funcall callback nil))
          (should rebuilt)
          (should (= sent 1)))
      (kill-buffer chat-buf)))

  :doc "does not send continuation when compaction fails"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
        (sent 0)
        warning)
    (unwind-protect
        (let ((fsm (gptel-make-fsm
                    :info (list :buffer chat-buf
                                :history '(TRET)
                                :data (list :messages
                                            (vector
                                             (list :role "user"
                                                   :content
                                                   (make-string 400 ?x))))))))
          (with-current-buffer chat-buf
            (insert "Prompt\n")
            (insert (propertize "Response\n" 'gptel 'response))
            (insert "Tool result\n"))
          (cl-letf (((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf sent)))
                    ((symbol-function 'niwa--compact-should-compact-p)
                     (lambda (&optional _tokens)
                       '(:summary-policy nil :target-pressure nil)))
                    ((symbol-function 'niwa-compact-run-start)
                     (lambda (&rest args)
                       (funcall (plist-get args :callback) "boom")))
                    ((symbol-function 'display-warning)
                     (lambda (_type message &optional _level _buffer)
                       (setq warning message)))
                    ((symbol-function 'gptel--update-status)
                     #'ignore))
            (niwa--compact-handle-wait fsm))
          (should (= sent 0))
          (should (string-match-p
                   "boom (auto-compaction failed; request not sent)"
                   warning)))
      (kill-buffer chat-buf)))

  :doc "blocks target-pressure continuation without a transcript boundary"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
        (sent 0) failure)
    (unwind-protect
        (let ((fsm (gptel-make-fsm
                    :info (list :buffer chat-buf
                                :history '(TRET)
                                :data '(:messages [])))))
          (with-current-buffer chat-buf
            (insert "No response boundary\n"))
          (cl-letf (((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf sent)))
                    ((symbol-function 'niwa--compact-should-compact-p)
                     (lambda (&optional _tokens)
                       '(:summary-policy nil :target-pressure t)))
                    ((symbol-function 'niwa--compact-auto-failure)
                     (lambda (_fsm _buffer err) (setq failure err))))
            (niwa--compact-handle-wait fsm))
          (should (= sent 0))
          (should (string-match-p "No compactable history" failure)))
      (kill-buffer chat-buf)))

  :doc "allows summarizer-only continuation without a transcript boundary"
  (let ((chat-buf (generate-new-buffer " *niwa-compact-wait*"))
        (sent 0))
    (unwind-protect
        (let ((fsm (gptel-make-fsm
                    :info (list :buffer chat-buf
                                :history '(TRET)
                                :data '(:messages [])))))
          (with-current-buffer chat-buf
            (insert "No response boundary\n"))
          (cl-letf (((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf sent)))
                    ((symbol-function 'niwa--compact-should-compact-p)
                     (lambda (&optional _tokens)
                       '(:summary-policy nil :target-pressure nil))))
            (niwa--compact-handle-wait fsm))
          (should (= sent 1)))
      (kill-buffer chat-buf))))


(niwa-deftest niwa--compact-main-resume-status ()
  ,test
  (test)
  :doc "restores main request progress after continuation compaction"
  (let ((chat-buffer (generate-new-buffer " *niwa-compact-chat*"))
        (view-buffer (generate-new-buffer " *niwa-compact-view*"))
        spinner)
    (unwind-protect
        (progn
          (with-current-buffer chat-buffer
            (setq-local niwa--view-buffer view-buffer))
          (cl-letf (((symbol-function 'niwa-view-stream-show-progress)
                     (lambda (view text &optional owner)
                       (setq spinner (list view text owner)))))
            (niwa--compact-main-resume-status
             (list :buffer chat-buffer)))
          (should (equal (list view-buffer "Thinking..." nil) spinner)))
      (kill-buffer chat-buffer)
      (kill-buffer view-buffer))))

(niwa-deftest niwa--compact-target-resume ()
  ,test
  (test)
  :doc "rebuilds a compacted target and resumes its FSM once"
  (let* ((buffer (generate-new-buffer " *niwa-compact-resume*"))
         (marker (with-current-buffer buffer (copy-marker (point-min))))
         (fsm (gptel-make-fsm :info (list :position marker)))
         rebuilt status (waits 0))
    (unwind-protect
        (progn
          (with-current-buffer buffer (insert "compacted"))
          (cl-letf (((symbol-function
                      'niwa--compact-rebuild-info-data-from-buffer)
                     (lambda (actual-fsm actual-buffer)
                       (setq rebuilt (list actual-fsm actual-buffer))))
                    ((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf waits))))
            (niwa--compact-target-resume
             (list :buffer buffer
                   :resume-status
                   (lambda (_target) (setq status t)))
             fsm))
          (should (equal (list fsm buffer) rebuilt))
          (should status)
          (should (= 1 waits))
          (should (= (with-current-buffer buffer (point-max))
                     (marker-position marker))))
      (set-marker marker nil)
      (kill-buffer buffer)))
  :doc "continued output stays after the summary when rotation collapses stream markers"
  (dolist (callback '(gptel-curl--stream-insert-response gptel--insert-response))
    (niwa-view-test--with-buffers
      (let ((draft "> quoted\nsecond line")
            (niwa-gptel-stream-bridge-insert-batch-delay nil))
        (with-current-buffer view-buf
          (niwa-view-test--insert-composer-draft draft 4))
        (with-current-buffer data-buf
          (insert "Old conversation\n")
          (let* ((info (list :buffer data-buf
                             :position (copy-marker (point-max))
                             :tracking-marker (copy-marker (point-max))
                             :reasoning-marker (copy-marker (point-max))
                             :include-reasoning 'ignore))
                 (fsm (gptel-make-fsm :info info)))
            ;; Segment replacement collapses all the old insertion markers.
            (erase-buffer)
            (insert (niwa-session-artifacts-summary-block "Private handoff"))
            (cl-letf (((symbol-function 'niwa--compact-rebuild-info-data-from-buffer)
                       #'ignore)
                      ((symbol-function 'gptel--handle-wait)
                       (lambda (_fsm)
                         (funcall callback '(reasoning . "New reasoning") info)
                         (when (eq callback 'gptel-curl--stream-insert-response)
                           (funcall callback '(reasoning . t) info))
                         (funcall callback "Continued response" info))))
              (niwa--compact-target-resume (list :buffer data-buf) fsm))
            (should (niwa-session-artifacts-segment-summary-bounds))
            (should (< (string-search "Private handoff" (buffer-string))
                       (string-search "Continued response" (buffer-string))))))
        (with-current-buffer view-buf
          (niwa-view--full-rerender)
          (should (string-match-p "conversation compacted" (buffer-string)))
          (should-not (string-match-p "Private handoff" (buffer-string)))
          (should (string-match-p "Continued response" (buffer-string)))
          (should (equal draft (niwa-view-composer-draft-text)))
          (should (= 4 (niwa-view-test--composer-point-offset)))
          ;; Expanding shows what the model received: preface and summary.
          (save-excursion
            (goto-char (point-min))
            (search-forward "conversation compacted")
            (niwa-view-toggle-section))
          (should (string-match-p "Private handoff" (buffer-string)))
          (should (string-match-p "Another language model started"
                                  (buffer-string)))
          (should-not (string-match-p "begin_summary\\|end_summary"
                                      (buffer-string)))
          (should (equal draft (niwa-view-composer-draft-text))))))))

(niwa-deftest niwa--compact-agent-terminal-failure ()
  ,test
  (test)
  :doc "clears activity, records a structured error, and enters ERRS"
  (let* ((invocation
          (niwa-agent-invocation-create
           (niwa-agent--create :name "explorer")))
         (fsm
          (gptel-make-fsm
           :info (list :buffer nil
                       :niwa-agent-invocation invocation)))
         activity status transition)
    (cl-letf (((symbol-function 'gptel--fsm-transition)
               (lambda (_fsm state) (setq transition state)))
              ((symbol-function 'niwa-agent-conversation-record-activity)
               (lambda (_invocation item) (setq activity item)))
              ((symbol-function 'gptel--update-status)
               (lambda (text &optional _face) (setq status text))))
      (niwa--compact-agent-terminal-failure nil fsm "boom"))
    (should (equal '(:type status :summary "error") activity))
    (should (equal " Agent failed" status))
    (should (eq 'ERRS transition))
    (should (equal "Compaction failed: boom"
                   (plist-get (gptel-fsm-info fsm) :status)))
    (should (equal '(:type "compaction_error" :message "boom")
                   (plist-get (gptel-fsm-info fsm) :error)))))

(niwa-deftest niwa--compact-terminate-request ()
  ,test
  (test)
  :doc "records structured failure and enters gptel's terminal error state"
  (let ((fsm (gptel-make-fsm :info (list :buffer nil)))
        status transition)
    (cl-letf (((symbol-function 'gptel--fsm-transition)
               (lambda (_fsm state) (setq transition state)))
              ((symbol-function 'gptel--update-status)
               (lambda (text &optional _face) (setq status text))))
      (niwa--compact-terminate-request fsm " Failed" 'boom))
    (should (equal " Failed" status))
    (should (eq 'ERRS transition))
    (should (equal "Compaction failed: boom"
                   (plist-get (gptel-fsm-info fsm) :status)))
    (should (equal '(:type "compaction_error" :message "boom")
                   (plist-get (gptel-fsm-info fsm) :error))))

  :doc "settles a pre-send refusal through gptel and releases its prompt buffer"
  (with-temp-buffer
    (let* ((gptel-log-level nil)
           (prompt (generate-new-buffer " *compact-refused-prompt*"))
           (fsm (gptel-make-fsm
                 :state 'INIT
                 :handlers (list (list 'ERRS #'gptel--fsm-last))
                 :info (list :buffer (current-buffer) :data prompt))))
      (unwind-protect
          (progn
            (niwa--compact-terminate-request fsm " Failed" "No history")
            (should (eq (gptel-fsm-state fsm) 'ERRS))
            (should (eq gptel--fsm-last fsm))
            (should (plist-get (gptel-fsm-info fsm) :end-time))
            (should-not (buffer-live-p prompt))
            (should-not (plist-get (gptel-fsm-info fsm) :data)))
        (when (buffer-live-p prompt)
          (kill-buffer prompt))))))

(niwa-deftest niwa--compact-main-failure ()
  ,test
  (test)
  :doc "routes target failure through main automatic failure reporting"
  (let ((buffer (generate-new-buffer " *niwa-compact-failure*"))
        (fsm (gptel-make-fsm :info (list :buffer nil)))
        captured paused)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa--compact-auto-failure)
                   (lambda (actual-fsm actual-buffer err)
                     (setq captured (list actual-fsm actual-buffer err))))
                  ((symbol-function 'niwa-goal-pause-runtime-failure)
                   (lambda (actual-buffer reason)
                     (setq paused (list actual-buffer reason)))))
          (niwa--compact-main-failure
           (list :buffer buffer) fsm "boom")
          (should (equal (list fsm buffer "boom") captured))
          (should (equal (list buffer "Compaction failed: boom") paused)))
      (kill-buffer buffer))))

(niwa-deftest niwa--compact-auto-failure ()
  ,test
  (test)

  :doc "warns and moves the refused request to its terminal state"
  ;; A compaction that refuses to send owns the machine it refused for.
  ;; Left in WAIT the turn never settles, so the view keeps reporting a
  ;; running request and queued pending inputs wait on a request that will
  ;; never reach them.
  (let ((buffer (generate-new-buffer " *niwa-compact-auto-failure*"))
        warning status transition)
    (unwind-protect
        (let ((fsm (gptel-make-fsm :info (list :buffer buffer))))
          (cl-letf (((symbol-function 'gptel--fsm-transition)
                     (lambda (_fsm state) (setq transition state)))
                    ((symbol-function 'gptel--update-status)
                     (lambda (text &optional _face) (setq status text)))
                    ((symbol-function 'display-warning)
                     (lambda (_type text &rest _) (setq warning text))))
            (niwa--compact-auto-failure fsm buffer "boom"))
          (should (string-prefix-p "niwa [workspace unavailable]: " warning))
          (should (string-search "boom (auto-compaction failed; request not sent)" warning))
          (should (equal " Compaction failed" status))
          (should (eq 'ERRS transition))
          (should (equal "Compaction failed: boom"
                         (plist-get (gptel-fsm-info fsm) :status)))
          (should (equal '(:type "compaction_error" :message "boom")
                         (plist-get (gptel-fsm-info fsm) :error))))
      (kill-buffer buffer)))

  :doc "reports and settles nothing for a dead chat buffer"
  (let ((buffer (generate-new-buffer " *niwa-compact-auto-failure*"))
        (transition 'none))
    (kill-buffer buffer)
    (cl-letf (((symbol-function 'gptel--fsm-transition)
               (lambda (_fsm state) (setq transition state))))
      (niwa--compact-auto-failure
       (gptel-make-fsm :info (list :buffer nil)) buffer "boom"))
    (should (eq 'none transition))))

(niwa-deftest niwa--compact-handle-target-wait ()
  ,test
  (test)
  :doc "passes through when admission does not request compaction"
  (let ((fsm (gptel-make-fsm :info nil)) (waits 0))
    (cl-letf (((symbol-function 'gptel--handle-wait)
               (lambda (_fsm) (cl-incf waits))))
      (niwa--compact-handle-target-wait fsm nil nil))
    (should (= 1 waits)))

  :doc "settles no-boundary continuations according to target pressure"
  (dolist (pressure '(nil t))
    (let ((fsm (gptel-make-fsm :info nil)) (waits 0) failure)
      (cl-letf (((symbol-function 'niwa-compact-evidence-find-boundary)
                 (lambda () nil))
                ((symbol-function 'gptel--handle-wait)
                 (lambda (_fsm) (cl-incf waits))))
        (niwa--compact-handle-target-wait
         fsm
         (list :fail (lambda (_target _fsm err) (setq failure err)))
         (list :target-pressure pressure)))
      (if pressure
          (progn
            (should (= 0 waits))
            (should (string-match-p "No compactable history" failure)))
        (should (= 1 waits)))))

  :doc "resumes success and routes run or rebuild failures once"
  (dolist (outcome '(success run-error rebuild-error))
    (let ((fsm (gptel-make-fsm :info nil)) resumed failure)
      (cl-letf (((symbol-function 'niwa-compact-evidence-find-boundary)
                 (lambda () 10))
                ((symbol-function 'niwa-compact-run-start)
                 (lambda (&rest args)
                   (funcall (plist-get args :callback)
                            (and (eq outcome 'run-error) "run failed")))))
        (niwa--compact-handle-target-wait
         fsm
         (list :resume
               (lambda (_target _fsm)
                 (if (eq outcome 'rebuild-error)
                     (error "rebuild failed")
                   (setq resumed t)))
               :fail
               (lambda (_target _fsm err) (setq failure err)))
         '(:target-pressure t)))
      (pcase outcome
        ('success (should resumed) (should-not failure))
        ('run-error (should (equal "run failed" failure)))
        ('rebuild-error (should (equal "rebuild failed" failure)))))))

(defun test-niwa-compact--record-eval (info id output)
  "Record one completed Eval with ID and OUTPUT in INFO and the transcript."
  (plist-put info :tool-use (list (list :id id :name "eval")))
  (gptel--inject-prompt
   gptel-backend (plist-get info :data)
   (list (list :type "function_call" :name "eval" :call_id id :arguments "{}")
         (list :type "function_call_output" :call_id id :output output)))
  (goto-char (point-max))
  (insert "\n#+begin_tool (eval)"
          (propertize (concat "\n(:name \"eval\" :args nil)\n\n" output) 'gptel (cons 'tool id))
          "\n#+end_tool\n")
  (set-marker (plist-get info :position) (point-max))
  (niwa-history-record-tool-batch info))

(niwa-deftest niwa--compact-handle-agent-wait/context-replay
  (:vars ((installed (advice-member-p #'niwa-history--prepare-buffer-advice
                                     'gptel--create-prompt-buffer)))
   :before-each (unless installed (niwa-history-install))
   :after-each (unless installed (niwa-history-uninstall)))
  (test-niwa-compact--with-persisted-agent
      (agent-buffer invocation session canonical-path parent-buffer)
    (let* ((followup ,followup)
           (gptel--known-backends nil)
           (backend (gptel-make-openai-oauth "Test Codex" :models '(fixture)))
           (niwa-model-context-limit 27200) (niwa-model-reserve-tokens 2000)
           (niwa-compact-auto t) (niwa-compact-estimation-token-threshold 0.8)
           (niwa-compact-evidence-tail-turns 0)
           (niwa-agent-exec--handlers '((WAIT niwa--compact-handle-agent-wait)))
           (agent (niwa-agent-invocation-agent invocation))
           (summaries 0) sent)
      (setq-local niwa--session session niwa-compaction t gptel-mode t
                  gptel-backend backend gptel-model 'fixture gptel-system-prompt "Base"
                  gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "eval")))
                  gptel-use-tools t)
      (test-niwa-compact--insert-agent-task invocation "inspect" "Inspect this.")
      (insert (propertize (make-string 84000 ?x) 'gptel 'response) "\nFollow up.\n")
      (should (niwa-agent-conversation-save invocation))
      (setf (niwa-agent-invocation-frozen-configuration invocation)
            (niwa-agent-configuration--create
             :agent agent :context-editing-p t :request-locals
             (niwa-agent-exec-request-snapshot (list :backend backend :model gptel-model)))
            (niwa-agent-system-prompt agent) (niwa-system-agent-prompt gptel-system-prompt))
      (should (string-search "niwa-context-buffer" (niwa-agent-system-prompt agent)))
      (cl-letf (((symbol-function 'niwa-auth-assert-ready) #'ignore)
                ((symbol-function 'gptel--update-status) #'ignore)
                ((symbol-function 'niwa-compact-estimation-workload-policy)
                 (lambda () (list :backend backend :model 'fixture)))
                ((symbol-function 'niwa-context-summary-generate)
                 (lambda (_source _purpose callback &rest _)
                   (cl-incf summaries)
                   (funcall callback (list :outcome 'success :summary test-niwa-compact--valid-summary))))
                ((symbol-function 'niwa-gptel-retry-dispatch)
                 (lambda (fsm) (push (plist-get (plist-get (gptel-fsm-info fsm) :data) :input) sent))))
        (niwa-test--with-captured-messages nil
          (let* ((fsm (niwa-agent-exec-run #'ignore "explorer" "inspect" invocation agent-buffer))
                 (info (gptel-fsm-info fsm)))
            (should (niwa-working-context-enabled-p info))
            (should (> (niwa-compact-estimation-estimate-data-tokens (plist-get info :data)) 20160))
            (should (equal (plist-get (aref (car sent) 0) :content) (niwa-agent-system-prompt agent)))
            (dolist (turn '(1 2))
              (setf (gptel-fsm-state fsm) 'TPRE)
              (plist-put info :tokens (list :input 500 :cached 21000 :output 20))
              (niwa-compact-estimation-record-token-baseline fsm)
              (setf (gptel-fsm-state fsm) 'WAIT)
              (plist-put info :history '(TRET))
              (test-niwa-compact--record-eval info (number-to-string turn)
                                             (if (= turn 1) "small" (make-string 20000 ?y)))
              ;; A fresh WAIT has a first replay item but no dispatched prefix yet.
              (if (and followup (= turn 2))
                  (progn
                    (goto-char (point-max))
                    (insert "\nContinue inspecting.\n")
                    (setq fsm (niwa-agent-exec-run #'ignore "explorer" "resume" invocation agent-buffer)
                          info (gptel-fsm-info fsm)))
                (niwa--compact-handle-agent-wait fsm))
              (should (= (1- turn) summaries))
              (should (= (1+ turn) (length sent)))
              (let ((last (aref (car sent) (1- (length (car sent))))))
                (should (equal "developer" (plist-get last :role)))
                (should (string-prefix-p (format "[harness] turn %d | context 21,500 / 25,200" turn)
                                         (plist-get (aref (plist-get last :content) 0) :text)))))
            (should (equal (plist-get (aref (car sent) 0) :content) (niwa-agent-system-prompt agent)))
            (let* ((before (copy-tree (car sent) t))
                   (edit (niwa-working-context-evaluate
                          fsm nil invocation
                          (lambda ()
                            (with-current-buffer (niwa-context-buffer)
                              (should (search-forward "yyyy" nil t))
                              (erase-buffer))
                            (list :status 'success :result "edited")))))
              (should (member "2" (niwa-working-context--result-ids before)))
              (should (eq 'success (plist-get (niwa-working-context-stage edit) :status)))
              (test-niwa-compact--record-eval info "edit" "edited")
              (niwa--compact-handle-agent-wait fsm)
              (should (equal '("edit") (niwa-working-context--result-ids (car sent))))
              (should (equal (aref before 0) (aref (car sent) 0)))
              (should-not (string-search "yyyy" (prin1-to-string (car sent))))))))
      (let* ((events (test-niwa-compact--read-telemetry session))
             (refusal (cl-find 'context-refused events :key (lambda (e) (plist-get e :event))))
             (spans (seq-filter (lambda (e) (eq (plist-get e :event) 'compaction)) events)))
        (should (> (plist-get refusal :estimate) 25200))
        (should (equal (plist-get refusal :agent-path) "/root/explorer"))
        (should (= 2 (length spans)))
        (dolist (event spans) (should (eq (plist-get event :trigger) 'overflow))))))
  (followup)
  :doc "a metered Codex continuation bypasses 80% and can edit the overflow tail"
  nil
  :doc "an oversized retained follow-up can edit the replayed tail after its first WAIT"
  t)

(niwa-deftest niwa--compact-handle-agent-wait ()
  ,test
  (test)
  :doc "only admitted compaction resolves the selection; a refusal settles WAIT"
  (test-niwa-compact--with-persisted-agent
      (agent-buffer invocation session canonical-path parent-buffer)
    (test-niwa-compact--insert-agent-task invocation "inspect" "Task.")
    (insert (propertize "Old response.\n" 'gptel 'response)
            (propertize "Old result.\n" 'gptel '(tool . "old"))
            (propertize "New response.\n" 'gptel 'response)
            (propertize "Pending result.\n" 'gptel '(tool . "pending")))
    (should (niwa-agent-conversation-save invocation))
    (let ((fsm (gptel-make-fsm :info (list :buffer agent-buffer :history '(TRET)
                                           :data '(:messages []) :tool-use '((:id "pending"))
                                           :niwa-agent-invocation invocation
                                           :niwa-compaction-target-policy '(:model test))))
          (niwa-compact-auto t) (waits 0) (calls 0) admitted failure)
      (cl-letf (((symbol-function 'niwa-compact-estimation-admission) (lambda (&rest _) admitted))
                ((symbol-function 'niwa-working-context-resolve)
                 (lambda () (cl-incf calls) (user-error "Damaged receipt")))
                ((symbol-function 'niwa--compact-provider-wait) (lambda (_) (cl-incf waits)))
                ((symbol-function 'niwa--compact-agent-terminal-failure)
                 (lambda (_target _fsm err) (setq failure err))))
        (niwa--compact-handle-agent-wait fsm)
        (should (= 1 waits))
        (should (zerop calls))
        (cl-letf (((symbol-function 'niwa--compact-provider-wait)
                   (lambda (_) (user-error "Provider refusal"))))
          (should (equal '(user-error "Provider refusal")
                         (should-error (niwa--compact-handle-agent-wait fsm) :type 'user-error)))
          (should-not failure))
        (setq admitted '(:target-pressure t))
        (niwa--compact-handle-agent-wait fsm)
        (should (= 1 calls))
        (should (= 1 waits))
        (should (string-search "Damaged receipt" failure))
        ;; Overflow reports why the one emergency summary could not start.
        (should-not (niwa--compact-overflow-retry fsm))
        (should (= 2 calls))
        (should (= 1 waits))
        (should (string-search "Damaged receipt"
                               (plist-get (gptel-fsm-info fsm) :niwa-overflow-summary))))))

  :doc "archives, compacts, rebuilds, and resumes one persisted continuation"
  (test-niwa-compact--with-persisted-agent
      (agent-buffer invocation session canonical-path parent-buffer)
    (let ((task (test-niwa-compact--insert-agent-task
                 invocation "inspect" "Keep this exact task."))
          pre-event post-event captured-system captured-body
          resumed-data statuses messages)
      (setf (niwa-session-goal session) "PARENT-GOAL-ONLY")
      (setf (niwa-session-invoked-skills session)
            (list
             (niwa-skill-invocation-record--create
              :name "parent-only-skill"
              :role 'command
              :origin 'user
              :turn 1)))
      (setf (niwa-session-touched-files session)
            '(("/tmp/PARENT-FILE-ONLY" . 1)))
      (insert (niwa--format-hook-audit-record
               '(:type injected-reminders :phase turn-start
                 :items ((:type context-environment :body "Anchor state")))))
      (dolist (turn '(("Old response one.\n" . "Old user two.\n")
                      ("Old response two.\n" . "Old user three.\n")
                      ("Old response three.\n" . "Recent user four.\n")))
        (let ((start (point)))
          (insert (car turn))
          (put-text-property start (point) 'gptel 'response))
        (insert "\n" (cdr turn))
        (when (equal (cdr turn) "Old user two.\n")
          (insert (niwa--format-hook-audit-record
                   '(:type injected-reminders :phase turn-start
                     :items ((:type context-environment :body "Summary state")
                             (:type context-meter :body "Summary meter")))))))
      (insert (niwa--format-hook-audit-record
               '(:type injected-reminders :phase turn-start
                 :items ((:type context-environment :body "Tail state")
                         (:type context-meter :body "Tail meter")))))
      (let ((start (point)))
        (insert "Recent response four.\n")
        (put-text-property start (point) 'gptel 'response))
      (insert "Pending tool result.\n")
      (should (niwa-agent-conversation-save invocation))
      (let* ((original (buffer-string))
             (data (list :messages
                         (vector
                          (list :role "user"
                                :content (make-string 1000 ?x)))))
             (fsm
              (gptel-make-fsm
               :info
               (list :buffer agent-buffer
                     :history '(TRET)
                     :data data
                     :backend nil
                     :model 'niwa-agent-target-model
                     :niwa-agent-invocation invocation
                     :niwa-compaction-target-policy
                     '(:backend nil :model niwa-agent-target-model
                       :max-tokens 0 :request-params nil)))))
        ;; Admit at 250 tokens and leave room for the rebuilt transcript.
        (put 'niwa-agent-target-model :context-window 0.5)
        (put 'niwa-agent-summary-model :context-window 2)
        (let ((niwa-compact-estimation-token-threshold 0.5)
              (niwa-model-reserve-tokens 0)
              (niwa-compact-evidence-tail-turns 1)
              (niwa-compact-evidence-tail-budget 1.0)
              (niwa-compact-run-warn-on-completion t)
              (gptel-backend nil)
              (gptel-model 'niwa-agent-target-model)
              (gptel-max-tokens 0)
              (gptel--request-params nil)
              (gptel-stream nil)
              (niwa-pre-compact-functions
               (list
                (lambda (event)
                  (setq pre-event event)
                  '(:additional-context ("agent hook context")))))
              (niwa-post-compact-functions
               (list (lambda (event) (setq post-event event)))))
          (cl-letf (((symbol-function 'niwa-model-resolve-workload)
                     (lambda (&rest _)
                       '(:backend nil :model niwa-agent-summary-model)))
                    ((symbol-function 'gptel-get-preset)
                     (lambda (&rest _)
                       '(:description "test" :max-tokens nil
                         :request-params nil)))
                    ((symbol-function 'gptel-request)
                     (lambda (body &rest args)
                       (setq captured-body body
                             captured-system (plist-get args :system))
                       (funcall (plist-get args :callback)
                                (replace-regexp-in-string
                                 "- test"
                                 "- Continue the agent task."
                                 test-niwa-compact--valid-summary
                                 nil t)
                                nil)))
                    ((symbol-function
                      'niwa--compact-rebuild-info-data-from-buffer)
                     (lambda (rebuild-fsm buffer)
                       (plist-put
                        (gptel-fsm-info rebuild-fsm) :data
                        (with-current-buffer buffer (buffer-string)))))
                    ((symbol-function 'gptel--handle-wait)
                     (lambda (wait-fsm)
                       (push (plist-get (gptel-fsm-info wait-fsm) :data)
                             resumed-data)))
                    ((symbol-function 'gptel--update-status)
                     (lambda (status &optional _face) (push status statuses)))
                    ((symbol-function 'display-warning) #'ignore)
                    ((symbol-function 'message)
                     (lambda (format-string &rest args)
                       (when format-string
                         (let ((rendered
                                (apply #'format format-string args)))
                           (push rendered messages)
                           rendered)))))
            (niwa--compact-handle-agent-wait fsm)))
        (let* ((canonical (buffer-string))
               (archives
                (directory-files
                 (file-name-directory canonical-path) t
                 "\\.compact-[0-9]+\\.chat\\.org\\'")))
          (should (= 1 (length archives)))
          (should (equal original
                         (with-temp-buffer
                           (insert-file-contents (car archives))
                           (buffer-string))))
          (should (niwa--same-file-p canonical-path buffer-file-name))
          (should (string-prefix-p task canonical))
          (should (string-match-p "#\\+begin_summary" canonical))
          (should (string-match-p "Continue the agent task" canonical))
          (should (string-match-p "Recent user four" canonical))
          (should (string-match-p "Pending tool result" canonical))
          (should-not (string-match-p "Old user two" canonical))
          (should (string-match-p "niwa-hook-audit" canonical))
          (should-not (plist-get (gptel-fsm-info fsm) :error))
          (should (= 1 (length resumed-data)))
          (should (string-match-p "Continue the agent task"
                                  (car resumed-data)))
          (should (equal (plist-get pre-event :origin) "/root/explorer"))
          (should (eq 'auto (plist-get (cl-find 'compaction (test-niwa-compact--read-telemetry session)
                                                :key (lambda (e) (plist-get e :event)))
                                       :trigger)))
          (should (equal (plist-get pre-event :transcript-path)
                         canonical-path))
          (should (equal (plist-get post-event :origin) "/root/explorer"))
          (should (string-match-p "agent hook context" captured-body))
          (should (string-match-p "Old user two" captured-body))
          (should (string-search "Summary meter" captured-body))
          (should-not (string-search "Summary state" captured-body))
          (should (equal (niwa-transcript-audit-records canonical 'injected-reminders)
                         '((:type injected-reminders :phase turn-start
                            :items ((:type context-meter :body "Tail meter"))))))
          (should-not (string-match-p "Recent user four" captured-body))
          (dolist (parent-only
                   '("PARENT-GOAL-ONLY" "parent-only-skill"
                     "PARENT-FILE-ONLY"))
            (should-not (string-match-p parent-only captured-system))
            (should-not (string-match-p parent-only captured-body))
            (should-not (string-match-p parent-only canonical)))
          (should (member " Compacting..." statuses))
          (should-not
           (cl-some (lambda (entry) (string-match-p "long threads" entry))
                    messages))
          (should-not niwa-compact-target-current-request-reminder)))))

  :doc "preserves reasoning and prose before the current persisted tool batch"
  (test-niwa-compact--with-persisted-agent
      (agent-buffer invocation session canonical-path parent-buffer)
    (test-niwa-compact--insert-agent-task
     invocation "inspect" "Keep this exact task.")
    (let ((old-start (point)))
      (insert "old tool result\n")
      (put-text-property old-start (point) 'gptel '(tool . "call-old")))
    (let ((batch-start (point)))
      (insert "#+begin_reasoning\nthinking\n#+end_reasoning\n")
      (insert (propertize "assistant preface\n" 'gptel 'response))
      (let ((current-start (point)))
        (insert "current tool result\n")
        (put-text-property current-start (point)
                           'gptel '(tool . "call-current")))
      (should (niwa-agent-conversation-save invocation))
      (let* ((fsm
              (gptel-make-fsm
               :info
               (list :buffer agent-buffer
                     :history '(TRET)
                     :data '(:messages [])
                     :tool-use '((:id "call-current"))
                     :niwa-agent-invocation invocation
                     :niwa-compaction-target-policy '(:model test))))
             pending-start waits)
        (let ((niwa-compact-auto t)
              (niwa--compact-auto-disabled nil)
              (niwa-compact-run-in-flight nil))
          (cl-letf (((symbol-function 'niwa-compact-estimation-admission)
                     (lambda (&rest _) '(:target-pressure t)))
                    ((symbol-function 'niwa-compact-run-start)
                     (lambda (&rest args)
                       (setq pending-start
                             (plist-get args :pending-start))))
                    ((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf waits))))
            (niwa--compact-handle-agent-wait fsm)))
        (should (= batch-start pending-start))
        (should-not waits))))

  :doc "updates the anchored summary and archives each persisted continuation"
  (test-niwa-compact--with-persisted-agent
      (agent-buffer invocation session canonical-path parent-buffer)
    (let ((task (test-niwa-compact--insert-agent-task
                 invocation "inspect" "Keep this exact task."))
          (request-data
           (list :messages
                 (vector
                  (list :role "user" :content (make-string 1000 ?x)))))
          systems bodies (resumed 0)
          first-canonical before-second)
      (dolist (turn '(("Old response one.\n" . "Old user two.\n")
                      ("Old response two.\n" . "Old user three.\n")
                      ("Old response three.\n" . "Recent user four.\n")))
        (let ((start (point)))
          (insert (car turn))
          (put-text-property start (point) 'gptel 'response))
        (insert (cdr turn)))
      (let ((start (point)))
        (insert "Recent response four.\n")
        (put-text-property start (point) 'gptel 'response))
      (insert "Pending result four.\n")
      (should (niwa-agent-conversation-save invocation))
      (let ((original (buffer-string))
            (fsm
             (gptel-make-fsm
              :info
              (list :buffer agent-buffer
                    :history '(TRET)
                    :data request-data
                    :backend nil
                    :model 'niwa-agent-target-model
                    :niwa-agent-invocation invocation
                    :niwa-compaction-target-policy
                    '(:backend nil :model niwa-agent-target-model
                      :max-tokens 0 :request-params nil)))))
        (put 'niwa-agent-target-model :context-window 0.4)
        (put 'niwa-agent-summary-model :context-window 2)
        (let ((niwa-compact-estimation-token-threshold 0.5)
              (niwa-model-reserve-tokens 0)
              (niwa-compact-evidence-tail-turns 1)
              (niwa-compact-evidence-tail-budget 1.0)
              (gptel-backend nil)
              (gptel-model 'niwa-agent-target-model)
              (gptel-max-tokens 0)
              (gptel--request-params nil)
              (gptel-stream nil))
          (cl-letf (((symbol-function 'niwa-model-resolve-workload)
                     (lambda (&rest _)
                       '(:backend nil :model niwa-agent-summary-model)))
                    ((symbol-function 'gptel-get-preset)
                     (lambda (&rest _)
                       '(:description "test" :max-tokens nil
                         :request-params nil)))
                    ((symbol-function 'gptel-request)
                     (lambda (body &rest args)
                       (push body bodies)
                       (push (plist-get args :system) systems)
                       (funcall
                        (plist-get args :callback)
                        (replace-regexp-in-string
                         "- test"
                         (if (= (length bodies) 1)
                             "- First retained fact."
                           "- Updated retained fact.")
                         test-niwa-compact--valid-summary nil t)
                        nil)))
                    ((symbol-function
                      'niwa--compact-rebuild-info-data-from-buffer)
                     (lambda (rebuild-fsm _buffer)
                       (plist-put (gptel-fsm-info rebuild-fsm)
                                  :data request-data)))
                    ((symbol-function 'gptel--handle-wait)
                     (lambda (_fsm) (cl-incf resumed)))
                    ((symbol-function 'gptel--update-status) #'ignore)
                    ((symbol-function 'display-warning) #'ignore)
                    ((symbol-function 'message) #'ignore))
            (niwa--compact-handle-agent-wait fsm)
            (setq first-canonical (buffer-string))
            (goto-char (point-max))
            (insert "New user five.\n")
            (let ((start (point)))
              (insert "New response five.\n")
              (put-text-property start (point) 'gptel 'response))
            (insert "New user six.\n")
            (let ((start (point)))
              (insert "New response six.\n")
              (put-text-property start (point) 'gptel 'response))
            (insert "Latest user seven.\n")
            (let ((start (point)))
              (insert "Latest response seven.\n")
              (put-text-property start (point) 'gptel 'response))
            (insert "Pending result seven.\n")
            (should (niwa-agent-conversation-save invocation))
            (setq before-second (buffer-string))
            (plist-put (gptel-fsm-info fsm) :data request-data)
            (niwa--compact-handle-agent-wait fsm)))
        (let* ((canonical (buffer-string))
               (archive-directory (file-name-directory canonical-path))
               (first-archive
                (expand-file-name
                 "explorer-test.compact-0001.chat.org"
                 archive-directory))
               (second-archive
                (expand-file-name
                 "explorer-test.compact-0002.chat.org"
                 archive-directory)))
          (should (= 2 resumed))
          (should (= 2 (length bodies)))
          (should (file-exists-p first-archive))
          (should (file-exists-p second-archive))
          (should
           (equal original
                  (with-temp-buffer
                    (insert-file-contents first-archive)
                    (buffer-string))))
          (should
           (equal before-second
                  (with-temp-buffer
                    (insert-file-contents second-archive)
                    (buffer-string))))
          (should (string-prefix-p task first-canonical))
          (should (string-prefix-p task canonical))
          (should (= 1 (how-many "^#\\+begin_summary" (point-min)
                                 (point-max))))
          (should (string-match-p "Updated retained fact" canonical))
          (should (string-match-p "Latest user seven" canonical))
          (should (string-match-p "Pending result seven" canonical))
          (should-not (string-match-p "New user five" canonical))
          (should (string-match-p "previous continuation summary"
                                  (car bodies)))
          (should (string-match-p "First retained fact" (car bodies)))
          (should (string-match-p "New user five" (car bodies)))
          (should-not (string-match-p "Latest user seven" (car bodies)))
          (should (niwa--same-file-p canonical-path buffer-file-name))))))

  :doc "does not inspect or compact an agent's initial WAIT"
  (let* ((agent-buffer (generate-new-buffer " *niwa-agent-initial-wait*"))
         (invocation (niwa-agent-invocation-create
                      (niwa-agent--create :name "explorer")))
         (fsm (gptel-make-fsm
               :info (list :buffer agent-buffer
                           :history '(INIT)
                           :niwa-agent-invocation invocation)))
         (waits 0)
         compacted)
    (unwind-protect
        (cl-letf (((symbol-function 'gptel--handle-wait)
                   (lambda (_fsm) (cl-incf waits)))
                  ((symbol-function 'niwa-compact-run-start)
                   (lambda (&rest _) (setq compacted t))))
          (niwa--compact-handle-agent-wait fsm)
          (should (= 1 waits))
          (should-not compacted))
      (kill-buffer agent-buffer)))

  :doc "lets ephemeral agents ignore summarizer-only pressure but not target pressure"
  (let* ((agent-buffer (generate-new-buffer " *niwa-ephemeral-agent*"))
         (invocation
          (niwa-agent-invocation-create
           (niwa-agent--create :name "explorer")))
         (fsm
          (gptel-make-fsm
           :table gptel-send--transitions
           :handlers (copy-tree niwa-agent-exec--handlers)
           :state 'WAIT
           :info
           (list :buffer agent-buffer
                 :history '(TRET)
                 :data
                 (list :messages
                       (vector
                        (list :role "user" :content (make-string 1000 ?x))))
                 :niwa-agent-invocation invocation
                 :niwa-compaction-target-policy
                 '(:backend nil :model niwa-large-agent-model
                   :max-tokens 0 :request-params nil))))
         (waits 0) (terminal-events 0))
    (unwind-protect
        (progn
          (setf (niwa-agent-invocation-buffer invocation) agent-buffer)
          (setf (niwa-agent-invocation-agent-id invocation)
                "explorer--ephemeral")
          (setf (niwa-agent-invocation-transcript-status invocation)
                'running)
          (plist-put
           (gptel-fsm-info fsm) :niwa-agent-terminal-callback
           (lambda (_response _info)
             (cl-incf terminal-events)
             (setf (niwa-agent-invocation-transcript-status invocation)
                   'error)))
          (put 'niwa-large-agent-model :context-window 2)
          (put 'niwa-small-agent-model :context-window 0.4)
          (put 'niwa-agent-summary-model :context-window 0.4)
          (let ((niwa-compact-estimation-token-threshold 0.5)
                (niwa-model-reserve-tokens 0))
            (cl-letf (((symbol-function 'niwa-model-resolve-workload)
                       (lambda (&rest _)
                         (error "Summarizer policy must not be resolved")))
                      ((symbol-function 'gptel-get-preset)
                       (lambda (&rest _)
                         '(:description "test" :max-tokens nil
                           :request-params nil)))
                      ((symbol-function 'gptel--handle-wait)
                       (lambda (_fsm) (cl-incf waits)))
                      ((symbol-function 'gptel--handle-error) #'ignore)
                      ((symbol-function 'gptel--update-status) #'ignore))
              (with-current-buffer agent-buffer
                (insert "Ephemeral transcript stays intact.\n"))
              (niwa--compact-handle-agent-wait fsm)
              (should (= 1 waits))
              (should (= 0 terminal-events))
              (plist-put
               (gptel-fsm-info fsm) :niwa-compaction-target-policy
               '(:backend nil :model niwa-small-agent-model
                 :max-tokens 0 :request-params nil))
              (niwa--compact-handle-agent-wait fsm)))
          (should (= 1 waits))
          (should (= 1 terminal-events))
          (should (eq 'ERRS (gptel-fsm-state fsm)))
          (should (eq 'error
                      (niwa-agent-invocation-transcript-status invocation)))
          (with-current-buffer agent-buffer
            (should-not buffer-file-name)
            (should (equal "Ephemeral transcript stays intact.\n"
                           (buffer-string)))))
      (when (buffer-live-p agent-buffer)
        (kill-buffer agent-buffer))))

  :doc "lets a prefixless persisted agent proceed only below target pressure"
  (test-niwa-compact--with-persisted-agent
      (agent-buffer invocation session canonical-path parent-buffer)
    (test-niwa-compact--insert-agent-task
     invocation "inspect" "Keep this task.")
    (let ((start (point)))
      (insert "First recent response.\n")
      (put-text-property start (point) 'gptel 'response))
    (insert "Only recent user turn.\n")
    (let ((start (point)))
      (insert "Second recent response.\n")
      (put-text-property start (point) 'gptel 'response))
    (insert "Pending tool result.\n")
    (should (niwa-agent-conversation-save invocation))
    (let* ((original (buffer-string))
           (fsm
            (gptel-make-fsm
             :table gptel-send--transitions
             :handlers (copy-tree niwa-agent-exec--handlers)
             :state 'WAIT
             :info
             (list :buffer agent-buffer
                   :history '(TRET)
                   :data
                   (list :messages
                         (vector
                          (list :role "user"
                                :content (make-string 1000 ?x))))
                   :niwa-agent-invocation invocation
                   :niwa-compaction-target-policy
                   '(:backend nil :model niwa-large-agent-model
                     :max-tokens 0 :request-params nil))))
           (waits 0) (terminal-events 0) (requests 0))
      (plist-put
       (gptel-fsm-info fsm) :niwa-agent-terminal-callback
       (lambda (_response _info)
         (cl-incf terminal-events)
         (setf (niwa-agent-invocation-transcript-status invocation)
               'error)))
      (put 'niwa-large-agent-model :context-window 20)
      (put 'niwa-small-agent-model :context-window 0.4)
      (put 'niwa-agent-summary-model :context-window 0.4)
      (let ((niwa-compact-estimation-token-threshold 0.5)
            (niwa-model-reserve-tokens 0)
            (niwa-compact-evidence-tail-turns 10)
            (niwa-compact-evidence-tail-budget 1.0))
        (cl-letf (((symbol-function 'niwa-model-resolve-workload)
                   (lambda (&rest _)
                     '(:backend nil :model niwa-agent-summary-model)))
                  ((symbol-function 'gptel-get-preset)
                   (lambda (&rest _)
                     '(:description "test" :max-tokens nil
                       :request-params nil)))
                  ((symbol-function 'gptel-request)
                   (lambda (&rest _) (cl-incf requests)))
                  ((symbol-function 'gptel--handle-wait)
                   (lambda (_fsm) (cl-incf waits)))
                  ((symbol-function 'gptel--handle-error) #'ignore)
                  ((symbol-function 'gptel--update-status) #'ignore)
                  ((symbol-function 'display-warning) #'ignore))
          (niwa--compact-handle-agent-wait fsm)
          (should (= 1 waits))
          (should (= 0 terminal-events))
          (plist-put
           (gptel-fsm-info fsm) :niwa-compaction-target-policy
           '(:backend nil :model niwa-small-agent-model
             :max-tokens 0 :request-params nil))
          (niwa--compact-handle-agent-wait fsm)))
      (should (= 0 requests))
      (should (= 1 waits))
      (should (= 1 terminal-events))
      (should (eq 'ERRS (gptel-fsm-state fsm)))
      (should (equal original (buffer-string)))
      (should
       (equal original
              (with-temp-buffer
                (insert (niwa-session-artifacts-read-artifact
                        session (file-relative-name canonical-path (niwa-session-save-path session))))
                (buffer-string)))))))


(provide 'test-niwa-compact)

(ert-deftest niwa--compact-rebuild-info-data-from-buffer/codex-cache-key ()
  "The real post-compaction rebuild keeps the root and agent cache keys."
  (let* ((gptel--known-backends nil)
         (backend (gptel-make-openai-oauth "Rebuild Codex"))
         (session (niwa-session--create :session-id "root-id"))
         (bufs nil))
    (cl-flet ((rebuilt-key (agent-id)
                (let ((chat (generate-new-buffer " *mev-rebuild-key*")))
                  (push chat bufs)
                  (with-current-buffer chat
                    (insert "Prompt\n")
                    (setq-local gptel-backend backend gptel-model 'gpt-5.5
                                gptel-use-tools nil
                                niwa--session session)
                    (when agent-id
                      (setq-local niwa--agent-invocation
                                  (niwa-agent-invocation--create :agent-id agent-id))))
                  ;; Real prompt buffer and realization; nothing is sent.
                  (let ((fsm (gptel-make-fsm
                              :info (list :buffer chat :backend backend
                                          :model 'gpt-5.5 :data 'old))))
                    (niwa--compact-rebuild-info-data-from-buffer fsm chat)
                    (plist-get (plist-get (gptel-fsm-info fsm) :data)
                               :prompt_cache_key)))))
      (unwind-protect
          (progn
            (should (equal "root-id" (rebuilt-key nil)))
            (should (equal "root-id:a--11111111" (rebuilt-key "a--11111111"))))
        (mapc #'kill-buffer bufs)))))

;;; test-niwa-compact.el ends here
