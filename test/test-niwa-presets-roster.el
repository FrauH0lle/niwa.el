;;; test-niwa-presets-roster.el --- Delivered tool routes -*- lexical-binding: t -*-

;;; Commentary:
;; Offline requests and effects, not a matched model comparison.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))
(require 'niwa-agent-exec)
(require 'niwa-agent-control)
(require 'niwa-claude-code)
(require 'niwa-compact-evidence)
(require 'niwa-compact-estimation)
(require 'niwa-compact-run)
(require 'niwa-compact-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-compact-test-support"))
(require 'niwa-context-summary)
(require 'niwa-coordination)
(require 'niwa-goal)
(require 'niwa-gptel-retry)
(require 'niwa-hooks)
(require 'niwa-meter-pricing)
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))
(require 'niwa-recording-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "niwa-recording-test-support"))
(require 'niwa-skills-invoke)
(require 'niwa-session-persistence)
(require 'niwa-subscription-usage-provider)
(require 'niwa-system)
(require 'niwa-tool-render-data)
(require 'niwa-transcript-restore)
(require 'niwa-workspace-inbox)

(niwa-deftest niwa-presets-roster-goal (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply ',preset)
    (let ((input (nth 1 (niwa-roster-test--turn "Check the index." nil))))
      (should-not (string-search "three consecutive goal turns" input))
      (should-not (string-search "Continue working toward the active Goal" input)))
    (cl-letf (((symbol-function 'niwa-goal-schedule-continuation) #'ignore))
      (niwa-goal-start "Publish the index")
      (let ((input (nth 1 (niwa-roster-test--turn
                           nil '(("eval" :expression "(niwa-call-tool \"goal-update\" :status \"blocked\" :summary \"fixture\")"))
                           nil 'goal))))
        (dolist (text '("Continue working toward the active Goal" "Publish the index"
                        "three consecutive goal turns" "goal-update"))
          (should (string-search text input)))
        (should (eq 'blocked (niwa-goal-status (niwa-session-goal session)))))))
  (preset) niwa-standard niwa-minimal)

(niwa-deftest niwa-presets-roster-defaults (:quiet t)
  (niwa-roster-test--with-engines
    (let* ((niwa-default-chat-preset 'implement)
           (niwa-launch-menu nil) (niwa-launch-default-preset nil)
           (provider (if (eq engine 'acp) "Claude Code:sonnet" "Fixture:fixture"))
           (niwa-model-defaults `((task :provider ,provider))))
      (should-not (niwa-session-preset-name session))
      (niwa--ensure-chat-preset buffer)
      (should (equal (sort (car (niwa-roster-test--turn "Chat default." nil)) #'string<)
                     '("apply-patch" "bash" "eval" "read")))
      (should (eq 'niwa-standard (niwa-session-preset-name session)))
      (let* ((id (cdr (niwa-coordination-launch-task workspace "Task default" nil)))
             (task (should (niwa-coordination--live-buffer id))))
        (unwind-protect
            (with-current-buffer task
              (should (eq 'niwa-minimal (niwa-session-preset-name niwa--session)))
              (should (equal provider (niwa-session-model-provider niwa--session)))
              (should (equal (sort (car (niwa-roster-test--turn "Task default." nil)) #'string<)
                             '("bash" "eval"))))
          (when (buffer-live-p task) (kill-buffer task)))))))

(niwa-deftest niwa-presets-roster-native (:quiet t)
  (dolist (preset '(niwa-minimal niwa-standard native-extras))
    (niwa-roster-test--with-engines
      (niwa-define-preset native-extras :parents (niwa-standard))
      (setq-local niwa-preset-extra-tool-specs
                  '((native-extras (:tool "glob") (:tool "grep") (:tool "monitor") (:tool "notify"))))
      (niwa-preset-apply preset)
      (let* ((edit (not (eq preset 'niwa-minimal))) (extras (eq preset 'native-extras))
             (calls `(("bash" :command "printf native-proof" :description "Check fixture output")
                      ,@(when edit '(("apply-patch" :patch "*** Begin Patch\n*** Add File: proof.txt\n+written\n*** End Patch")
                                     ("read" :file_path "proof.txt")))
                      ,@(when extras '(("glob" :pattern "*.txt") ("grep" :pattern "written" :output_mode "content")
                                     ("monitor" :command "true" :description "Watch local completion" :timeout_ms 1000)
                                     ("notify" :text " ")))))
             (result (nth 2 (niwa-roster-test--turn "Check a local change." calls))))
        (should (string-search "native-proof" result))
        (when edit (should (string-search "1\twritten" result)))
        (when extras
          (should (string-search "proof.txt\n1:written" result))
          (should (>= (length (split-string result "/proof.txt")) 3))
          (should (string-search "<monitor-execution" result))
          (should (string-search "notify needs one nonblank line" result)))))))

(niwa-deftest niwa-presets-roster-discovery (:quiet t)
  (dolist (preset '(niwa-standard niwa-minimal))
    (niwa-roster-test--with-engines
      (niwa-preset-apply preset)
      (let ((minimal (eq preset 'niwa-minimal)))
        (pcase-let ((`(,names ,input ,result ,schemas ,replies)
                     (niwa-roster-test--turn
                      "Which commands are running?"
                      (if minimal '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")
                                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://agent-start\")")
                                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://apply-patch\")")
                                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://skill\")"))
                        '(("read" :file_path "tools://") ("read" :file_path "tools://agent-start")
                          ("read" :file_path "tools://skill"))))))
          (should (equal (sort names #'string<)
                         (if minimal '("bash" "eval") '("apply-patch" "bash" "eval" "read"))))
          (should (string-search "tools://execution-io execution-io [live eval" result))
          (should (string-search "tools://skill skill [live eval" result))
          (let ((contract (car (last replies))))
            (should-not (string-search "### How to use skills" input))
            (dolist (text '("optional unless requested" "$SkillName" "already prepared" "does not invoke"))
              (should (string-search text contract)))
            (dolist (text (list (car replies) contract))
              (should (string-search "skill-authored shell or Elisp through normal permission checks" text))))
          (dolist (role '("worker" "explorer" "verifier" "reviewer"))
            (should (string-search (concat "- " role ":") result)))
          (let ((patch (if minimal result
                         (plist-get (cl-find "apply-patch" schemas :key (lambda (s) (plist-get s :name))
                                             :test #'equal) :description))))
            (should (string-search "replaces the entire file if it exists" patch))
            (should (string-search "overwrites an existing destination" patch)))
          (let ((description (plist-get (cl-find "eval" schemas :key (lambda (s) (plist-get s :name))
                                                  :test #'equal) :description)))
            (should (string-search "(niwa-call-tool \"read\" :file_path \"tools://\")" description))
            (should (string-search "Authorized Lisp" description))
            (should (string-search "don't bypass a tool denial" description))
            (should (string-search "skill://" description))))))))

(niwa-deftest niwa-presets-roster-catalog (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-minimal)
    (pcase-let ((`(,names ,_ ,_ ,_ (,standard ,minimal))
                 (niwa-roster-test--turn
                  "Compare the two presets."
                  '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"niwa://presets/niwa-standard\")")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"niwa://presets/niwa-minimal\")")))))
      (should (equal names '("bash" "eval")))
      (should (string-search "Native: read, bash, apply-patch, eval" standard))
      (should (string-search "Context: workspace-config, memory, environment, skills" standard))
      (should (string-search "Native: bash, eval" minimal))
      (should (string-search "Context: workspace-config, memory, environment" minimal))
      (should (eq 'niwa-minimal (niwa-session-preset-name session))))))

(niwa-deftest niwa-presets-roster-bridge-skill (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply ',preset)
    (let ((dir (file-name-concat root ".niwa/skills")))
      (niwa-skills-test--write-skill dir "base" "name: base\ndescription: First" "Base marker")
      (niwa-skills-test--write-skill dir "inspect" "name: inspect\ndescription: Inspect"
                                     "!$base\nInspect $ARGUMENTS here")
      (niwa-skills-test--write-skill dir "direct" "name: direct\ndescription: Direct" "Direct marker")
      (niwa-skills-test--write-skill dir "last" "name: last\ndescription: Last" "Last marker"))
    (niwa-skills-install session buffer)
    (pcase-let* ((owner (if (eq engine 'gptel) "call-5" "id5"))
                 (calls `(("eval" :expression "(progn (niwa-call-tool \"skill\" :name \"inspect\" :arguments \"abc\") t)")
                          ("eval" :expression "(niwa-call-tool \"skill\" :name \"inspect\")")
                          ("eval" :expression "(prog1 (niwa-call-tool \"skill\" :name \"direct\") nil)")
                          ("eval" :expression "(progn (clear-string (niwa-call-tool \"skill\" :name \"last\")) (error \"after-skill\"))")
                          ("eval" :expression
                           ,(prin1-to-string
                             `(progn (princ (make-string 50 ?Z))
                                     (princ (substring-no-properties
                                             (niwa-tool-render-data-format '(:kind eval :skill-prefix-chars 999) ,owner)))
                                     t)))))
                 (`(,names ,_ ,_ ,_ (,first ,again ,direct ,last ,ordinary))
                  (unwind-protect
                      (progn (niwa-tool-render-data-install-provider-adapter)
                             (niwa-roster-test--turn "Inspect with skills." calls))
                    (niwa-tool-render-data-uninstall-provider-adapter))))
      (should-not (member "skill" names))
      (should (< (string-search "Base marker" first) (string-search "Inspect abc here" first)
                 (string-search "Result:\nt" first)))
      (should (string-search "Skill source: `skill://inspect@" first))
      (should (string-search "already attached" again))
      (should (= 2 (length (split-string direct "Direct marker"))))
      (should (string-search "Last marker" last))
      (should (string-search "after-skill" last))
      (should (string-search (make-string 50 ?Z) ordinary))
      (should-not (string-search "skill-prefix-chars" ordinary))
      (when (eq engine 'gptel)
        (let ((file (file-name-concat root "restored.org")))
          (gptel--save-state)
          (write-region (point-min) (point-max) file nil 'silent)
          (with-temp-buffer
            (org-mode)
            (setq-local gptel-mode t niwa--session (niwa-session--create))
            (insert-file-contents file)
            (should (string-search (substring-no-properties
                                    (niwa-tool-render-data-format '(:kind eval :skill-prefix-chars 999) owner))
                                   (buffer-string)))
            (niwa-transcript-restore-properties)
            (dolist (hide '(nil t))
              (let ((evidence (niwa-transcript-project-segments
                               (niwa-transcript-segments (point-min) (point-max))
                               :tool-output-max 4 :hide-render-data hide)))
                (should (string-search "Inspect abc here" evidence))
                (should (string-search "Last marker" evidence))
                (should-not (string-search (make-string 50 ?Z) evidence))
                (should-not (string-search "after-skill" (substring evidence (string-search "Last marker" evidence)))))))))
      (should (equal '("base" "inspect" "direct" "last")
                     (mapcar #'niwa-skill-invocation-record-name (niwa-session-invoked-skills session))))))
  (preset) niwa-standard niwa-minimal)

(niwa-deftest niwa-presets-roster-skill-hooks (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let ((dir (file-name-concat root ".niwa/skills")) (child t))
      (niwa-skills-test--write-skill dir "one" "name: one\ndescription: First" "Original instructions")
      (niwa-skills-test--write-skill dir "two" "name: two\ndescription: Second" "Second instructions")
      (niwa-skills-install session buffer)
      (cl-letf (((symbol-function 'niwa-hooks-run-tool-event)
                 (lambda (event payload callback &rest _)
                   (funcall callback
                            (when (eq event 'PostToolUse)
                              (pcase (plist-get payload :tool-name)
                                ("skill" (when child '(:updated-result "Child replacement")))
                                ("eval" (if child (progn (setq child nil) nil)
                                          '(:updated-result "Outer replacement")))))))))
        (pcase-let* ((calls '(("eval" :expression "(equal (niwa-call-tool \"skill\" :name \"one\") \"Child replacement\")")
                              ("eval" :expression "(progn (niwa-call-tool \"skill\" :name \"two\") 'unreplaced-value)")))
                     (`(,first ,second)
                      (unwind-protect
                          (progn (niwa-tool-render-data-install-provider-adapter)
                                 (nth 4 (niwa-roster-test--turn "Check both rewrites." calls)))
                        (niwa-tool-render-data-uninstall-provider-adapter))))
          (should (string-search "Child replacement" first))
          (should (string-search "Result:\nt" first))
          (should-not (string-search "Original instructions" first))
          (should (string-search "Second instructions" second))
          (should (string-search "Outer replacement" second))
          (should-not (string-search "unreplaced-value" second))
          (should (string-search "Original instructions"
                                 (niwa-skill-invocation-record-prepared-body
                                  (car (niwa-session-invoked-skills session))))))))))

(niwa-deftest niwa-presets-roster-skill-stop (:quiet t)
  (dolist (stop '(nil t))
    (niwa-roster-test--with-engines
      (niwa-preset-apply 'niwa-standard)
      (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "proof"
                                     "name: proof\ndescription: Check" "Completed guidance")
      (niwa-skills-install session buffer)
      (cl-letf (((symbol-function 'niwa-hooks-run-tool-event)
                 (lambda (event payload callback &rest _)
                   (funcall callback (when (and stop (eq event 'PostToolUse)
                                                (equal (plist-get payload :tool-name) "skill"))
                                       '(:continue nil :stop-reason "Check complete"))))))
        (niwa-roster-test--turn "Check guidance."
                                '(("eval" :expression "(progn (niwa-call-tool \"skill\" :name \"proof\") t)"))))
      (let ((evidence (niwa-engine-test--evidence)))
        (should (string-search "Completed guidance" evidence))
        (should (= 1 (length (niwa-session-invoked-skills session))))
        (should (eq stop (not (string-search "Done" evidence))))))))

(niwa-deftest niwa-presets-roster-skill-spill (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let ((dir (file-name-concat root ".niwa/skills")))
      (niwa-skills-test--write-skill dir "large" "name: large\ndescription: Large"
                                     (concat "Start marker\n* item\n#+begin_x\n,* literal\n"
                                             (make-string 31000 ?L) "\nEnd marker"))
      (niwa-skills-test--write-skill dir "child" "name: child\ndescription: Child\ncontext: fork"
                                     "For the child only")
      (niwa-skills-test--write-skill dir "returned" "name: returned\ndescription: Returned"
                                     (concat "Returned once\n" (make-string 31000 ?R)))
      (niwa-skills-install session buffer)
      (pcase-let* ((calls '(("eval" :expression "(progn (niwa-call-tool \"skill\" :name \"large\") (niwa-call-tool \"skill\" :name \"child\") (make-string 40000 ?x))")
                            ("eval" :expression "(prog1 (niwa-call-tool \"skill\" :name \"returned\") (princ \"printed marker\"))")))
                   (`(,reply ,direct)
                    (unwind-protect
                        (progn
                          (niwa-tool-render-data-install-provider-adapter)
                          (nth 4 (niwa-roster-test--turn "Run all three." calls nil nil nil "Child report")))
                      (niwa-tool-render-data-uninstall-provider-adapter)))
                   (path "/root/skill_child")
                   (record (cdr (assoc path (niwa-session-agent-registry session)))))
        (should (= 2 (length (split-string direct "Returned once"))))
        (should (string-search "printed marker" direct))
        (should (string-search (make-string 31000 ?R) direct))
        (should (string-search "For the child only"
                               (niwa-session-artifacts-read-artifact
                                session (niwa-agent-record-conversation-location record))))
        (should (equal path (niwa-skill-invocation-record-agent-path
                             (cadr (niwa-session-invoked-skills session)))))
        (should (string-search "For the child only" (car (niwa-compact-evidence--skill-provenance session 0 path))))
        (should-not (string-search "For the child only" (niwa-compact-evidence-summary-context-evidence "absent")))
        (should-not (string-search "For the child only" reply))
        (should (< (string-search "Start marker" reply) (string-search "End marker" reply)
                   (string-search "Child report" reply)))
        (should (string-search (make-string 31000 ?L) reply))
        (when (eq engine 'gptel)
          (let ((evidence (niwa-transcript-project-evidence
                           (list (cons (point-min) (point-max))) :tool-output-max 0))
                (niwa-model-context-limit 12000) dispatched outcome)
            (should (equal '("call-1" "call-2")
                           (cl-loop for (kind start end) in (niwa-transcript-segments (point-min) (point-max))
                                    when (eq kind 'tool) collect (niwa-transcript--tool-id-in-range start end))))
            (should (string-search (make-string 31000 ?L) evidence))
            (should (string-search "\n* item\n#+begin_x\n,* literal\n" evidence))
            (should (string-search "End marker" evidence))
            (should (string-search (make-string 31000 ?R) evidence))
            (should-not (string-search (make-string 100 ?x) evidence))
            (should-not (string-search "printed marker" (substring evidence (string-search "Returned once" evidence))))
            (cl-letf (((symbol-function 'gptel-request) (lambda (&rest _) (setq dispatched t))))
              (niwa-context-summary-generate evidence 'continuation (lambda (value) (setq outcome value))
                                             :policy (list :backend gptel-backend :model gptel-model)))
            (should-not dispatched)
            (should (eq 'size (plist-get outcome :error-class)))))
        (should-not (string-search (make-string 40000 ?x) reply))))))

(niwa-deftest niwa-presets-roster-context-limit (:quiet t)
  (let ((niwa-compaction t))
    (niwa-roster-test--with-engines
      (when (eq engine 'gptel)
        (niwa-preset-apply 'niwa-standard)
        (let ((niwa-model-context-limit 12000)
              (niwa-compact-auto t)
              (hook '((:event "SessionStart" :body "Reserved context")))
              (guidance (make-string 60000 ?G)))
          (write-region guidance nil (file-name-concat root "AGENTS.md") nil 'silent)
          ;; The composer commits existing context into the canonical prompt.
          ;; Only context arriving after that is reserved by the transform.
          (setf (niwa-session-hook-context-pending session)
                '((:event "SessionStart" :body "Composer context")))
          (let ((gptel-prompt-transform-functions gptel-prompt-transform-functions))
            (add-hook 'gptel-prompt-transform-functions
                      (lambda () (setf (niwa-session-hook-context-pending session) hook)) -85 t)
            (cl-letf (((symbol-function 'niwa-gptel-retry-dispatch)
                       (lambda (_) (ert-fail "Oversized initial request dispatched"))))
              (niwa-roster-test--turn "Small request." nil nil nil nil nil 'error)))
          (should (equal hook (niwa-session-hook-context-pending session)))
          (should-not (string-search guidance (buffer-string)))
          (let* ((niwa-model-context-limit 100000)
                 (input (nth 1 (niwa-roster-test--turn "Resume." nil))))
            (should (string-search guidance input))
            (should (string-search "Composer context" input))
            (should (string-search "Reserved context" input))
            (should (string-search "(niwa-context-buffer)" input))
            (should-not (niwa-session-hook-context-pending session))))))))

(niwa-deftest niwa-presets-roster-overflow-compaction (:quiet t)
  ;; Switching to a model with a smaller window: its first request cannot
  ;; wait for the model to edit, so one automatic summary makes it fit.
  (let ((niwa-compaction t))
    (niwa-roster-test--with-engines
      (when (eq engine 'gptel)
        (niwa-preset-apply 'niwa-standard)
        (let ((niwa-compact-auto t)
              (niwa-model-context-limit 100000)
              (niwa-compact-run-warn-on-completion nil)
              (body (make-string 30000 ?H))
              (summary (make-symbol "summary"))
              (backend gptel-backend) seen)
          (put summary :context-window 100)
          (niwa-roster-test--turn (concat "Record this: " body) nil)
          (niwa-roster-test--turn "Recent marker." nil)
          ;; The new model's declared window overrides the configured fallback.
          (gptel-make-openai "Small" :key "fixture"
                             :models '((small :capabilities (tool-use) :context-window 12)))
          (niwa-model-set-session-provider
           session (niwa-model-resolve-provider "Small:small") (current-buffer))
          (should (eq 'small gptel-model))
          (let ((request (symbol-function 'gptel-request)) input)
            (cl-letf (((symbol-function 'niwa-compact-estimation-workload-policy)
                       (lambda () (list :backend backend :model summary)))
                      ((symbol-function 'gptel-request)
                       (lambda (prompt &rest args)
                         ;; Only the summary passes a callback; the turn itself is sent.
                         (if-let* ((callback (plist-get args :callback)))
                             (progn (setq seen (format "%s" prompt))
                                    (funcall callback test-niwa-compact--valid-summary nil))
                           (apply request prompt args)))))
              (setq input (nth 1 (niwa-roster-test--turn "Pending question." nil))))
            (should (string-search body seen))
            (should (= 2 (niwa-session-current-segment session)))
            (should (string-search "Pending question." input))
            (should-not (string-search body input))
            ;; The first reading after the switch reports the new usable limit.
            (should (string-search " / 6,000 tokens" input))))))))

(niwa-deftest niwa-presets-roster-manual-recovery (:quiet t)
  (dolist (niwa-compaction '(t legacy))
    (niwa-roster-test--with-engines
      (when (eq engine 'gptel)
        (niwa-preset-apply 'niwa-standard)
        (let ((niwa-model-context-limit 12000)
              (niwa-compact-auto nil)
              (niwa-compact-run-warn-on-completion nil)
              (niwa-telemetry-enabled t)
              (aggressive (not (eq ',mode 'resume-ordinary)))
              (body (make-string 30000 ?H))
              (summary (make-symbol "summary"))
              (backend gptel-backend) seen)
          (put summary :context-window 100)
          (let ((niwa-model-context-limit 100000))
            (niwa-roster-test--turn (concat "Record this: " body) nil)
            (unless (eq ',mode 'live) (niwa-roster-test--turn "Recent marker." nil)))
          (setf (niwa-session-hook-context-pending session)
                '((:event "SessionStart" :body "Composer context")))
          (let ((prior (should niwa-compact-estimation--known-token-baseline)))
            (cl-letf (((symbol-function 'niwa-gptel-retry-dispatch)
                       (lambda (_) (ert-fail "Oversized initial request dispatched"))))
              (niwa-roster-test--turn "Pending question." nil nil nil nil nil 'error))
            (should (eq prior niwa-compact-estimation--known-token-baseline)))
          (let ((event (seq-find (lambda (e) (eq (plist-get e :event) 'context-refused))
                                 (test-niwa-compact--read-telemetry session))))
            (should (= 6000 (plist-get event :target-usable-tokens)))
            (should (> (plist-get event :estimate) 6000)))
          (cl-letf (((symbol-function 'niwa-compact-estimation-workload-policy)
                     (lambda () (list :backend backend :model summary)))
                    ((symbol-function 'gptel-request)
                     (lambda (prompt &rest args)
                       (setq seen (format "%s" prompt))
                       (funcall (plist-get args :callback) test-niwa-compact--valid-summary nil))))
            (niwa-compact aggressive)
            (niwa-test--await 5 "Manual compaction did not settle" (not niwa-compact-run-in-flight)))
          (should (string-search body seen))
          (should-not (string-search "Pending question." seen))
          (should (= 2 (niwa-session-current-segment session)))
          (dolist (number '(1 2))
            (let ((saved (niwa-session-artifacts-read-segment session number)))
              (unwind-protect
                  (with-current-buffer saved
                    (should (= 1 (how-many "Pending question[.]" (point-min) (point-max)))))
                (kill-buffer saved))))
          (unless (eq ',mode 'live)
            (let ((id (niwa-session-session-id session)))
              (should-not (niwa-engine-test--release session buffer timers))
              (should-not (buffer-live-p buffer))
              (cl-letf (((symbol-function 'niwa-meter-pricing-prepare) #'ignore))
                (setq buffer (should (niwa-session-persistence-resume-id workspace id))))
              (set-buffer buffer)
              (should-not (eq niwa--session session))
              (setq session niwa--session)
              (should (= 2 (niwa-session-current-segment session)))
              (should (= 1 (how-many "Pending question[.]" (point-min) (point-max))))))
          (let ((input (nth 1 (niwa-roster-test--turn "Continue after compaction." nil))))
            (should (string-search "## Work & Evidence" input))
            (should (eq aggressive (not (string-search "Recent marker." input))))
            (dolist (text '("Pending question." "Composer context"))
              (let ((at (should (string-search text input))))
                (should-not (string-search text input (1+ at)))))
            (should-not (string-search body input)))))))
  (mode) live resume-ordinary resume-aggressive)

(niwa-deftest niwa-presets-roster-skill-size (:quiet t)
  (niwa-roster-test--with-engines
    (when (eq engine 'gptel)
      (niwa-preset-apply 'niwa-standard)
      (let ((niwa-model-context-limit 12000) (niwa-compact-auto nil)
            (niwa-agent-conversation-save-debounce 0)
            (body (make-string 60000 ?Q))
            (send (symbol-function 'niwa-gptel-retry-dispatch))
            (agent (niwa-agent--create :name "checker" :description "Check" :system-prompt "Check."
                                       :tools '((:tool "eval") (:discoverable (:tool ("niwa" "skill")))))))
        (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "big"
                                       "name: big\ndescription: Check" body)
        (niwa-skills-install session buffer)
        (niwa-tool-render-data-install-provider-adapter)
        (unwind-protect
            (progn
              (niwa-roster-test--turn "Prepare." nil nil agent)
              (dolist (origin '(nil "/root/checker"))
                (let (sent)
                  (cl-letf (((symbol-function 'niwa-gptel-retry-dispatch)
                             (lambda (fsm) (push fsm sent) (funcall send fsm))))
                    (niwa-roster-test--turn
                     "Run skill." '(("eval" :expression "(progn (niwa-call-tool \"skill\" :name \"big\") t)"))
                     nil origin nil nil 'error))
                  (should (= 1 (length sent)))
                  (let* ((info (gptel-fsm-info (car sent))) (err (plist-get info :error)))
                    (should (equal "context_length_exceeded" (plist-get err :type)))
                    (should (string-search "6000 usable" (plist-get err :message)))
                    (should (string-search body (with-current-buffer (plist-get info :buffer) (buffer-string)))))
                  (let ((niwa-model-context-limit 100000))
                    (should (string-search body (nth 1 (niwa-roster-test--turn "Resume." nil nil origin))))))))
          (niwa-tool-render-data-uninstall-provider-adapter))))))

(niwa-deftest niwa-presets-roster-patch (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply ',preset)
    (dolist (name '("answer.txt" "from.txt" "to.txt"))
      (with-temp-file (file-name-concat root name) (insert name "\n")))
    (let* ((file (file-name-concat root "answer.txt"))
           (patch "*** Begin Patch\n*** Add File: answer.txt\n+written\n*** Update File: from.txt\n*** Move to: to.txt\n*** Add File: empty.txt\n*** End Patch")
           (turn (niwa-roster-test--turn
                  "Write the file and verify its contents."
                  (list (if (eq ',preset 'niwa-standard) (list "apply-patch" :patch patch)
                          (list "eval" :expression (format "(niwa-call-tool \"apply-patch\" :patch %S)" patch)))
                        '("eval" :expression "(niwa-call-tool \"grep\" :pattern \"written\" :output_mode \"content\")")))))
      (should (string-search "replaced existing file" (car (nth 4 turn))))
      (should (equal (niwa-test--read-file file) "written\n"))
      (should (equal (niwa-test--read-file (file-name-concat root "empty.txt")) ""))
      (should-not (file-exists-p (file-name-concat root "from.txt")))
      (should (equal (niwa-test--read-file (file-name-concat root "to.txt")) "from.txt\n"))
      (should (string-search "1:written" (cadr (nth 4 turn))))))
  (preset) niwa-standard niwa-minimal)

(niwa-deftest niwa-presets-roster-bridge-unattended (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply ',preset)
    (pcase-let ((`(,names ,_ ,_ ,_ (,index ,denied))
                 (niwa-roster-test--turn
                  "Check automated routes."
                  '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")
                    ("eval" :expression "(niwa-call-tool \"ask\")")) nil t)))
      (should-not (member "ask" names))
      (should (string-search "tools://agent-start" index))
      (should (string-search "tools://skill skill [live eval" index))
      (should-not (string-search "tools://ask" index))
      (should (string-search "ask is not available" denied))))
  (preset) niwa-standard niwa-minimal)

(niwa-deftest niwa-presets-roster-fork (:quiet t)
  (let ((niwa-compaction t))
    (niwa-roster-test--with-engines
      (niwa-preset-apply ',preset)
      (niwa-skills-test--write-skill
       (file-name-concat root ".niwa/skills") "probe"
       (concat "name: probe\ndescription: Check a file\ncontext: fork\n" ,restriction)
       "Inspect fork-proof.txt")
      (niwa-skills-install session buffer)
      (write-region "parent access" nil (file-name-concat root "fork-proof.txt") nil 'silent)
      (pcase-let ((`(,names ,input ,result . ,_)
                   (niwa-roster-test--turn
                    "$probe"
                    (if (member "read" ',expected)
                        '(("read" :file_path "fork-proof.txt"))
                      '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"fork-proof.txt\")"))))))
        (if (member "eval" names)
            (should (string-search "(niwa-context-buffer)" input))
          (should-not (string-search "(niwa-context-buffer)" input)))
        (should (string-search "Inspect fork-proof.txt" input))
        (should (equal (sort names #'string<) ',expected))
        (should (string-search "parent access" result)))))
  (preset restriction expected)
  niwa-standard "" ("apply-patch" "bash" "eval" "read" "send-message")
  niwa-minimal "" ("bash" "eval" "send-message")
  niwa-standard "bridge-tools: []" ("apply-patch" "bash" "eval" "read")
  niwa-standard "tools: [read, unknown]" ("read"))

(niwa-deftest niwa-presets-roster-fork-no-tools (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-skills-test--write-skill
     (file-name-concat root ".niwa/skills") "probe"
     "name: probe\ndescription: Check\ncontext: fork\ntools: []" "Check no tools")
    (niwa-skills-install session buffer)
    (pcase-let ((`(,names ,input . ,_) (niwa-roster-test--turn "$probe" nil)))
      (should (string-search "Check no tools" input))
      (should-not names))))

(niwa-deftest niwa-presets-roster-default-name-reserved ()
  (let ((niwa-agent--registry (copy-tree niwa-agent--registry)))
    ;; An uninterned symbol has the same registry name.
    (dolist (name (list 'default (make-symbol "default")))
      (should (string-search
               "reserved"
               (cadr (should-error
                      (eval `(niwa-define-agent ,name :description "Role named default") t)
                      :type 'user-error)))))
    (should-not (niwa-agent-get "default"))))

(niwa-deftest niwa-presets-roster-nested-fork (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-skills-test--write-skill
     (file-name-concat root ".niwa/skills") "probe"
     (concat "name: probe\ndescription: Check a file\ncontext: fork\n" ,restriction) "Inspect a file")
    (niwa-skills-install session buffer)
    (let* ((broad (niwa-agent--create :name "broad" :description "Work" :system-prompt "Work."
                                      :tools '((:tool "read") (:tool "eval") (:tool "bash"))))
           (niwa-agent--registry (cons (cons "broad" broad) niwa-agent--registry))
           (role (niwa-agent--create :name "checker" :description "Check" :system-prompt "Check."
                                     :tools '((:tool "read") (:tool "skill"))))
           (parent (niwa-roster-test--turn "Check" '(("skill" :name "probe")) nil role nil "Checked"))
           (child (niwa-roster-test--turn "Check again" nil nil "/root/checker/skill_probe")))
      (should (string-search "Checked" (nth 2 parent)))
      (should (equal (sort (car parent) #'string<) '("note-write" "read" "send-message" "skill")))
      (should (equal (sort (car child) #'string<) ',expected))))
  (restriction expected)
  "" ("note-write" "read" "send-message" "skill")
  "agent: broad\ntools: [read, eval, bash, skill]" ("read"))

(niwa-deftest niwa-presets-roster-plan (:quiet t)
  (dolist (preset '(niwa-standard niwa-minimal custom-plan))
    (niwa-roster-test--with-engines
      (setq-local niwa-compaction t)
      (niwa-define-preset custom-plan :parents (niwa-standard))
      (setq-local niwa-preset-extra-tool-specs '((custom-plan (:inspect tools) (:tool "skill"))))
      (niwa-preset-apply preset)
      (niwa-plan-mode-enter session)
      (niwa-skills-test--write-skill
       (file-name-concat root ".niwa/skills") "limited"
       "name: limited\ndescription: Inspect only\nbridge-tools: [imenu]" "Outline $ARGUMENTS here")
      (niwa-skills-install session buffer)
      (should (niwa-session-get-skill session "limited"))
      (should (equal (niwa-skill-bridge-tools (niwa-session-get-skill session "limited")) '("imenu")))
      (pcase-let ((`(,names ,input ,result ,_)
                   (niwa-roster-test--turn "$limited this file"
                                          '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")))))
        ;; Plan filters Eval, not the root's static system prompt.
        (let* ((user (should (string-search "Outline this file here" input)))
               (system (substring input 0 user)))
          (should (string-search "(niwa-context-buffer)" system))
          (if (eq engine 'gptel)
              (should (string-search "A request over the limit gets one automatic summary as a last resort and stops before sending if it still does not fit." system))
            (should-not (string-search "automatic summaries" system)))
          (should-not (string-search "niwa-context-buffer" input user)))
        (should-not (member "eval" names))
        (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool eval") result))
        (when (eq preset 'niwa-minimal) (should-not (string-search "tools://" result)))
        (pcase preset
          ('niwa-minimal (should (equal names '("bash"))))
          ('niwa-standard (should (equal (sort names #'string<) '("apply-patch" "bash" "read"))))
          (_ (should (member "skill" names))
             (should (member "imenu" names))
             (should-not (member "agent-start" names))))))))

(defun niwa-roster-test--closed (root session buffer)
  "Install a hook and bridge restriction in ROOT for SESSION and BUFFER."
  (niwa-skills-test--write-skill
   (file-name-concat root ".niwa/skills") "closed"
   "name: closed\ndescription: No bridge\nbridge-tools: []
hooks:
  PreToolUse:
    - matcher: eval
      hooks:
        - type: elisp
          function: niwa-roster-test--observe" "Inspect $ARGUMENTS here")
  (niwa-skills-install session buffer))

(niwa-deftest niwa-presets-roster-admission (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-minimal)
    (niwa-roster-test--closed root session buffer)
    (let ((niwa-hooks-require-project-trust nil) (attempts 0) events
          (replacement (and ,replace (eq engine 'acp))))
      (cl-letf (((symbol-function 'niwa-roster-test--observe)
                 (lambda (event) (push (plist-get event :tool-name) events) nil)))
        (cl-letf (((symbol-function 'niwa-goal-capture-request)
                   (lambda (&rest _)
                     (cl-incf attempts)
                     (when replacement
                       (niwa-skills-clear-pending-context)
                       (niwa-skills-activate-context 'user :bridge-tools nil))
                     (error "Fixture capture failed")))
                  ((symbol-function 'niwa-claude-code-launch) (lambda (&rest _) (ert-fail "Launched")))
                  ((symbol-function 'gptel-curl-get-response) (lambda (&rest _) (ert-fail "Sent")))
                  ((symbol-function 'gptel--url-get-response) (lambda (&rest _) (ert-fail "Sent"))))
          (with-current-buffer (niwa-view--ensure buffer)
            (niwa-view-composer-insert "$closed first")
            (with-current-buffer (niwa-view-composer-buffer) (ignore-errors (niwa-view-send))))
          (niwa-test--await 5 "Capture failure did not settle" (not (niwa-turn-busy-p buffer)))
          (should (= attempts 1)))
        (pcase-let ((`(,_ ,input ,result ,_)
                     (niwa-roster-test--turn
                      "Check current work." '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")))))
          (should-not events)
          (should-not (string-search "Inspect first here" input))
          (should (string-search (if replacement "read is not available" "tools://execution-io") result))
          (should-not (niwa-session-invoked-skills session))))))
  (replace) nil t)

(niwa-deftest niwa-presets-roster-preparation (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-minimal)
    (niwa-roster-test--closed root session buffer)
    (when (eq engine 'acp)
      (let ((attempts 0))
        (cl-letf (((symbol-function 'niwa-claude-code-launch)
                   (lambda (&rest _) (ert-fail "Launched after preparation failure")))
                  ((symbol-function 'niwa-skills-commit-invoked-records)
                   (lambda (&rest _) (cl-incf attempts) (error "Fixture preparation failed"))))
          (with-current-buffer (niwa-view--ensure buffer)
            (niwa-view-composer-insert "$closed first")
            (with-current-buffer (niwa-view-composer-buffer) (ignore-errors (niwa-view-send))))
          (niwa-test--await 5 "Preparation failed to settle" (not (niwa-turn-busy-p buffer)))
          (should (= attempts 1))
          (should (eq 'error (niwa-session-last-outcome session)))
          (should-not niwa-skills--pending-request-context)
          (should-not (niwa-session-external-conversations session)))))
    (let ((calls '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")"))))
      (should (string-search "tools://execution-io" (nth 2 (niwa-roster-test--turn "Check current work." calls))))
      (let ((niwa-hooks-require-project-trust nil) events)
        (cl-letf (((symbol-function 'niwa-roster-test--observe)
                   (lambda (event) (push (plist-get event :tool-name) events) nil)))
          (pcase-let ((`(,names ,input ,result ,_)
                       (niwa-roster-test--turn
                        "$closed again" (append calls '(("eval" :expression "(niwa-call-tool \"skill\" :name \"closed\")"))))))
            (should (string-search "Inspect again here" input))
            (should (equal events '("eval" "eval")))
            (should (string-search "skill is not available" result))
            (pcase-let ((`(,record) (niwa-session-invoked-skills session)))
              (should (eq 'user (niwa-skill-invocation-record-origin record)))
              (should (equal (file-name-concat root ".niwa/skills/closed/SKILL.md")
                             (niwa-skill-invocation-record-source-path record)))
              (should (string-search "Inspect again here" (niwa-skill-invocation-record-prepared-body record))))
            (should-not (member "skill" names))
            (should (string-search "read is not available" result))
            (should-not (string-search "read tools://" result))))))))

(defun niwa-roster-test--narrow ()
  "Register a fixture that narrows the active bridge between calls."
  (niwa-define-tool
   :name "Narrow" :description "Activate an internal skill restriction."
   :args ((label string :required "Label")) :read-only-p t
   :handler (lambda (args)
              (let ((jobs (equal (plist-get args :label) "jobs")))
                (niwa-skills-activate-context 'internal :bridge-tools (when jobs '("inspect:executions")))
                (list :result (if jobs "Jobs only" "Closed"))))))

(niwa-deftest niwa-presets-roster-narrow (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-roster-test--narrow)
    (setq-local niwa-preset-extra-tool-specs '((niwa-standard (:inspect tools) (:tool "skill") (:tool "Narrow"))))
    (niwa-preset-apply 'niwa-standard)
    (niwa-plan-mode-enter session)
    (with-temp-file (file-name-concat root "demo.el") (insert "(defun local-proof () nil)\n"))
    (niwa-skills-test--write-skill
     (file-name-concat root ".niwa/skills") "closed"
     "name: closed\ndescription: Inspect only\nbridge-tools: []" "Inspect $ARGUMENTS now")
    (niwa-skills-install session buffer)
    (should (null (niwa-skill-bridge-tools (niwa-session-get-skill session "closed"))))
    (pcase-let ((`(,names ,_ ,result ,_)
                 (niwa-roster-test--turn
                  "Explain the demo."
                  '(("skill" :name "closed" :arguments "demo.el")
                    ("imenu" :file_path "demo.el") ("read" :file_path "niwa://") ("Narrow" :label "close")
                    ("imenu" :file_path "demo.el") ("read" :file_path "demo.el")
                    ("read" :file_path "niwa://") ("read" :file_path "tools://")))))
      (should (member "imenu" names))
      (should (string-search "Inspect demo.el now" result))
      (should (string-search "defun local-proof" result))
      (should (string-search "demo.el:1: local-proof" result))
      (should (= 2 (length (split-string result "niwa://quotas/"))))
      (should (string-search (if (eq engine 'acp) "imenu is no longer available"
                               "Unknown tool imenu. read tools://") result))
      (should-not (string-search "tools://imenu" result)))))

(defun niwa-roster-test--actions (schemas name actions &rest addresses)
  "Check served SCHEMAS for NAME's ACTIONS and inspection ADDRESSES."
  (let* ((schema (cl-find name schemas :key (lambda (item) (plist-get item :name)) :test #'equal))
         ;; gptel uses uninterned property keys before serialization.
         (params (or (plist-get schema :parameters) (plist-get schema :inputSchema)))
         (props (json-parse-string (gptel--json-encode (plist-get params :properties)) :object-type 'plist)))
    (should (seq-contains-p (plist-get params :required) "action"))
    (should (equal actions (plist-get (plist-get props :action) :enum)))
    (dolist (address addresses)
      (should (string-search address (plist-get schema :description))))))

(niwa-deftest niwa-presets-roster-schedule-extra (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:tool "schedule"))
    (pcase-let ((`(,names ,input ,result ,schemas)
                 (niwa-roster-test--turn
                  "Outline this session's work."
                  '(("read" :file_path "tools://")
                    ("eval" :expression "(niwa-call-tool \"TaskList\")")
                    ("read" :file_path "sessions://current/tasks/")
                    ("read" :file_path "sessions://current/goal")
                    ("schedule" :action "list")
                    ("read" :file_path "sessions://current/schedules/")))))
      (should (equal (sort names #'string<) '("apply-patch" "bash" "eval" "read" "schedule")))
      (should (string-search "tools://agent-start agent-start [live eval" result))
      (should (string-search "TaskList is not available" result))
      (niwa-roster-test--actions schemas "schedule" ["create" "change" "cancel"]
                                 "sessions://current/schedules/" "workspace://schedules/")
      (should (string-search "schedule input is invalid" result))
      (should (string-search "Live wake-ups observed" result))
      (dolist (name niwa-roster-test--inspections)
        (should-not (string-search (concat "tools://" name) result))
        (should-not (string-search name (format "%s %s" input schemas))))
      (should (= 3 (length (split-string result "live observed")))))))

(niwa-deftest niwa-presets-roster-contracts (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (pcase-let ((`(,_ ,_ ,_ ,_ (,mail ,wait ,stdin ,stop ,write ,tasks))
                 (niwa-roster-test--turn
                  "Check coordination and record the next task."
                  '(("read" :file_path "tools://send-message") ("read" :file_path "tools://wait-for-mail")
                    ("read" :file_path "tools://execution-io") ("read" :file_path "tools://execution-stop")
                    ("eval" :expression "(niwa-call-tool \"task-write\" :tasks [(:subject \"Check receipts\")])")
                    ("read" :file_path "sessions://current/tasks/")))))
      (should (string-match-p "sessions://[^[:alnum:]]" mail))
      (should (string-search "sessions://current/agents/" wait))
      (dolist (contract (list stdin stop))
        (should (string-search "sessions://current/executions/" contract)))
      (dolist (contract (list mail wait stdin stop))
        (should-not (string-match-p "ListAgents\\|ListExecutions" contract)))
      (should (string-search "Check receipts" write))
      (should (string-search "Check receipts" tasks)))))

(niwa-deftest niwa-presets-roster-pair (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:tool "skill"))
    (niwa-skills-install session buffer)
    (should (niwa-session-get-skill session "pair"))
    (let (questions)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt &rest _)
                   (push prompt questions)
                   (pcase prompt ("Partner model: " "Claude Code:sonnet") ("Partner effort: " "high")
                          (_ (error "Unexpected selector: %s" prompt))))))
        (pcase-let ((`(,_ ,input ,result ,_ (,_ ,native ,bridge))
                     (niwa-roster-test--turn
                      "$pair review count.py with a partner."
                      '(("read" :file_path "tools://agent-start") ("skill" :name "pair")
                        ("eval" :expression "(niwa-call-tool \"skill\" :name \"pair\")")))))
          (should (equal questions '("Partner effort: " "Partner model: ")))
          (dolist (marker '("Partner selection" "Claude Code:sonnet" ":effort high" "review count.py"))
            (should (string-search marker input)))
          (should (string-search "agent-start [live eval" result))
          (should (string-search "already attached" native))
          (should (string-search "already attached" bridge)))))))

(niwa-deftest niwa-presets-roster-unattended (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:tool "skill"))
    (niwa-skills-install session buffer)
    (let (questions)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt &rest _) (push prompt questions) (user-error "Unattended selector attempted"))))
        (pcase-let ((`(,_ ,input ,result ,_)
                     (niwa-roster-test--turn "$pair review count.py with a partner."
                                            '(("read" :file_path "tools://") ("skill" :name "pair")) nil t)))
          (should (string-search "$pair review" input))
          (should-not (string-search "Partner selection" input))
          (should-not (string-search "tools://ask" result))
          (should (string-search "not model-invocable" result))
          (should-not questions))))))

(niwa-deftest niwa-presets-roster-recover (:quiet t)
  (dolist (preset '(niwa-standard niwa-minimal native-io))
    (niwa-roster-test--with-engines
      (niwa-define-preset native-io :parents (niwa-standard))
      (setq-local niwa-preset-extra-tool-specs '((native-io (:tool "execution-io"))))
      (niwa-preset-apply preset)
      (let* ((minimal (eq preset 'niwa-minimal))
             (calls `(("ListExecutions")
                      ,(if minimal '("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://execution-io\")")
                         '("read" :file_path "tools://execution-io"))
                      ,(if (eq preset 'native-io) '("execution-io" :execution_id "absent")
                         '("eval" :expression "(niwa-call-tool \"execution-io\" :execution_id \"absent\")"))
                      ("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/\")"))))
        (dolist (compact '(nil t))
          (pcase-let ((`(,names ,input ,result ,_)
                       (niwa-roster-test--turn "Check my running commands." calls compact)))
            (should-not (member "ListExecutions" names))
            (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool ListExecutions") result))
            (when compact
              (if (eq engine 'acp) (should (string-search "compactContext" result))
                (should (string-search "Initial inspection complete." input))))
            (should (string-search "execution-io [" result))
            (should (string-search "No yielded execution with that id" result))
            (should (string-search "No yielded executions." result))))))))

(niwa-deftest niwa-presets-roster-skill-grants (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let* ((spec '(:tool ("niwa" "skill")))
           (agent (niwa-agent--create :name "checker" :description "Check routes"
                                      :system-prompt "Check the offered tool contract."
                                      :tools `((:tool "eval") (:tool "read") (:discoverable ,spec))))
           (calls '(("read" :file_path "tools://skill")))
           (niwa-agent-conversation-save-debounce 0))
      (dolist (origin (list agent "/root/checker"))
        (when (stringp origin) (niwa-preset-add-session-tool spec))
        (pcase-let ((`(,names ,_ ,result ,_)
                     (niwa-roster-test--turn "Check skill route." calls (stringp origin) origin)))
          (should-not (member "skill" names))
          (should (string-search "niwa-call-tool \"skill\"" result))))
      (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "proof"
                                     "name: proof\ndescription: Check" "Explicit native guidance")
      (niwa-skills-install session buffer)
      (pcase-let ((`(,names ,_ ,_ ,_ (,result ,reply))
                   (niwa-roster-test--turn "Check native extra." (append calls '(("skill" :name "proof"))))))
        (should (= 1 (cl-count "skill" names :test #'equal)))
        (should (string-search "Explicit native guidance" reply))
        (should (string-search "Native: call skill directly." result))))))

(niwa-deftest niwa-presets-roster-agent-context (:quiet t)
  (dolist (case '(worker inherited explorer legacy plan))
    (let ((niwa-compaction (if (eq case 'legacy) 'legacy t)))
      (niwa-roster-test--with-engines
        (niwa-preset-apply 'niwa-standard)
        (when (eq case 'plan) (niwa-plan-mode-enter session))
        (let* ((role (pcase case
                       ('inherited (niwa-agent-default))
                       ('explorer (niwa-agent-get "explorer"))
                       (_ (niwa-agent-get "worker"))))
               (turn (niwa-roster-test--turn "CHILD-TASK" nil nil role))
               (input (cadr turn))
               (task (should (string-search "CHILD-TASK" input)))
               (editor "(niwa-context-buffer)"))
          (if (memq case '(explorer plan))
              (should-not (member "eval" (car turn)))
            (should (member "eval" (car turn))))
          (if (memq case '(worker inherited))
              (let ((pos (should (string-search editor input))))
                (should (< pos task))
                (if (eq engine 'gptel)
                    (should (string-search "A request over the limit gets one automatic summary as a last resort and stops before sending if it still does not fit."
                                           (substring input 0 task)))
                  (should-not (string-search "automatic summaries" input)))
                (should-not (string-search editor input (1+ pos))))
            (should-not (string-search editor input))))))))

(niwa-deftest niwa-presets-roster-frozen-agent-context (:quiet t)
  ;; Simulate an eligible agent frozen before the editor section was added.
  (let ((niwa-compaction t))
    (niwa-roster-test--with-engines
      (niwa-preset-apply 'niwa-standard)
      (cl-letf (((symbol-function 'niwa-system-agent-prompt) #'identity))
        (let* ((input (cadr (niwa-roster-test--turn "CHILD-TASK" nil nil (niwa-agent-get "worker"))))
               (task (should (string-search "CHILD-TASK" input)))
               (editor (should (string-search "(niwa-context-buffer)" input))))
          (should (> editor task))
          (should-not (string-search "(niwa-context-buffer)" input (1+ editor))))))))

(niwa-deftest niwa-presets-roster-roles (:quiet t)
  (dolist (role '("worker" "explorer"))
    (niwa-roster-test--with-engines
      (niwa-preset-apply 'niwa-standard)
      (niwa-skills-install session buffer)
      (pcase-let ((`(,names ,input ,result ,_ (,listing ,native ,bridge ,_))
                   (niwa-roster-test--turn
                    "$pair review local code."
                    '(("read" :file_path "tools://") ("skill" :name "pair")
                      ("eval" :expression "(niwa-call-tool \"skill\" :name \"pair\")")
                      ("read" :file_path "workspace://inbox/")) nil (niwa-agent-get role))))
        (should (string-search "$pair review local code." input))
        (should-not (string-search "Partner selection" input))
        (should (member "skill" names))
        (should (string-search "not model-invocable" native))
        (should-not (member "ToolSearch" names))
        (should-not (string-search "tools://inbox" result))
        (if (equal role "worker")
            (progn (should (string-search "not model-invocable" bridge))
                   (should (string-search "tools://imenu imenu [live eval" listing)))
          (should-not (member "eval" names))
          (should (string-search "tools://imenu imenu [Native" result)))))))

(niwa-deftest niwa-presets-roster-inheritance (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let ((result (nth 2 (niwa-roster-test--turn
                          "Check the task list." '(("read" :file_path "sessions://current/tasks/"))
                          nil (niwa-agent-default)))))
      (should (string-search "live observed" result)))))

(niwa-deftest niwa-presets-roster-status-bridge (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-minimal)
    (niwa-skills-test--write-skill
     (file-name-concat root ".niwa/skills") "jobs"
     "name: jobs\ndescription: Check status\nbridge-tools: [inspect:executions]" "Status only: $ARGUMENTS")
    (niwa-skills-install session buffer)
    (should (equal (niwa-skill-bridge-tools (niwa-session-get-skill session "jobs")) '("inspect:executions")))
    (pcase-let ((`(,names ,input ,result ,schemas)
                 (niwa-roster-test--turn
                  "$jobs now"
                  '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/\")")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")
                    ("eval" :expression "(niwa-call-tool \"execution-io\" :execution_id \"absent\")")))))
      (should (equal names '("bash" "eval")))
      (should (string-search "Status only: now" input))
      (should (string-search "No yielded executions." result))
      (should (string-search "execution-io is not available" result))
      (should (string-search "Outside this inspection" result))
      (should (string-search "sessions://current/executions/" (plist-get (elt schemas 1) :description)))
      (should-not (string-search "Read `tools://` for current contracts" input))
      (should-not (string-search "Retained:" result)))))

(niwa-deftest niwa-presets-roster-status-only (:quiet t)
  ;; A retained status-only observer cannot silently acquire a general reader.
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let* ((role (niwa-agent--create :name "observer" :description "Report command status"
                                     :frozen-p t :system-prompt "You are a read-only observer."
                                     :tools '((:inspect executions))))
           (origin "/root/observer")
           (niwa-execution-mailbox-delivery-function #'niwa-tool-exec-handle-execution-event)
           (run (symbol-function 'niwa-agent-exec-run)) id)
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-agent-exec-run)
                     (lambda (callback type description invocation conversation)
                       (let ((job (test-niwa-execution--start-managed
                                   session root '("sh" "-c" "printf 'private-%s' marker; exec sleep 60")
                                   :owner origin :owner-context invocation :data-buffer conversation)))
                         (setq id (plist-get (plist-get job :facts) :execution-id)))
                       (funcall run callback type description invocation conversation))))
            (pcase-let ((`(,names ,input ,result ,schemas ,replies)
                         (niwa-roster-test--turn
                          "Check my running commands."
                          '(("ListExecutions") ("read" :file_path "sessions://current/executions/")
                            ("read" :file_path "sessions://current/executions/output/")
                            ("read" :file_path "tools://") ("read" :file_path "file.txt"))
                          nil role (lambda () (should (stringp id)) id))))
              (should-not (niwa-execution-owner-live-p session origin))
              (should (string-search "Check my running commands." input))
              (should (equal names '("read")))
              (should (string-search id result))
              (should (string-search id (nth 1 replies)))
              (should-not (string-search "private-marker" result))
              (should (string-search "sessions://current/executions/" (plist-get (elt schemas 0) :description)))
              (should-not (string-search "relative path" (format "%S" schemas)))
              (should-not (string-match-p "Retained:\\|output_path=\\|read tools://" result))
              (should (= 3 (1- (length (split-string result "Outside this inspection")))))
              (if (eq engine 'gptel)
                  (should (string-search "Unknown tool ListExecutions" result))
                (should (= 1 (1- (length (split-string result "lacks its admitted tool"))))))))
        (when (and id (niwa-execution-owner-live-p session origin))
          (test-niwa-execution--stop-all session origin (list id)))))))

(niwa-deftest niwa-presets-roster-evidence (:quiet t)
  (niwa-roster-test--with-engines
    (unless ,native
      (setq-local niwa-preset-extra-tool-specs
                  '((niwa-standard (:discoverable (:inspect tasks)) (:discoverable (:inspect goal))
                                   (:discoverable (:inspect quotas)) (:discoverable (:inspect inbox))))))
    (niwa-preset-apply 'niwa-standard)
    (niwa-plan-mode-enter session)
    (niwa-roster-test--closed root session buffer)
    (niwa-coordination--with-store
     workspace (lambda (store) (niwa-coordination--write
                                workspace (plist-put store :chat-id (niwa-session-session-id session)))))
    (niwa-workspace-inbox--tx
     workspace "route" "issue:2" nil
     (lambda (thread)
       (plist-put thread :events '((:event-id "note:1" :epoch 1 :phase claimed :title "Stored proof")))))
    (setf (niwa-session-tasks session) (list (niwa-task--create :id 1 :subject "Task proof" :status 'pending))
          (niwa-session-goal session) (niwa-goal--create :id "g" :objective "Goal proof" :status 'complete
                                                        :tokens-used 7 :time-used-seconds 9 :turns-run 1))
    (let ((calls '(("TaskList") ("GetGoal") ("SubscriptionUsage")
                   ("InboxLookup" :connection "route" :event_id "note:1")))
          (reads '(("read" :file_path "sessions://current/tasks/") ("read" :file_path "sessions://current/goal")
                   ("read" :file_path "niwa://quotas/") ("read" :file_path "workspace://inbox/route/events/note%3A1")))
          (fetches 0))
      (when ,native
        (dolist (spec '((:inspect tasks) (:inspect goal) (:inspect quotas) (:inspect inbox)))
          (niwa-preset-add-session-tool spec)))
      (cl-letf (((symbol-function 'niwa-subscription-usage-provider-backends)
                 (lambda () (list (cons gptel-backend t))))
                ((symbol-function 'niwa-subscription-usage-provider-readings)
                 (lambda (_ callback) (cl-incf fetches) (funcall callback '((:quota "Quota proof")) nil) #'ignore)))
        (dolist (batch (list calls reads))
          (pcase-let ((`(,names ,input ,result ,_)
                       (niwa-roster-test--turn (if ,native "$closed progress" "Check progress.") batch)))
            (when ,native (should (string-search "Inspect progress here" input)))
            (should (member "read" names))
            (should-not (member "eval" names))
            (should-not (member "ToolSearch" names))
            (dolist (call calls) (should-not (member (car call) names)))
            (let ((proofs '("Task proof" "Goal proof" "Quota proof" "Stored proof"))
                  (allowed (and ,native (eq batch reads))))
              (should (= fetches (if allowed 1 0)))
              (should (equal (and allowed proofs)
                             (seq-filter (lambda (proof) (string-search proof result)) proofs)))))))))
  (native) t nil)

(defun niwa-roster-test--restore-inbox (workspace session buffer)
  "Restore SESSION's own receipt in WORKSPACE alongside a peer's in BUFFER."
  (niwa-session-control-transfer-register-root-buffer session buffer)
  (dolist (own '(nil t))
    (niwa-workspace-inbox--tx
     workspace "route" (if own "issue:2" "issue:3") nil
     (lambda (thread)
       (plist-put (plist-put thread :owner (list :session (if own (niwa-session-session-id session) "other")))
                  :events (list (list :event-id (if own "note:1" "note:2") :epoch 1 :phase 'claimed
                                      :title (if own "Stored proof" "Other proof")))))))
  (niwa-workspace-inbox-restore-session-tools session))

(niwa-deftest niwa-presets-roster-mixed (:quiet t)
  (dolist (bridge '("" "inspect:executions" "read"))
    (niwa-roster-test--with-engines
      (niwa-roster-test--narrow)
      (setq-local niwa-preset-extra-tool-specs '((niwa-minimal (:tool "Narrow"))))
      (niwa-preset-apply 'niwa-minimal)
      (niwa-roster-test--restore-inbox workspace session buffer)
      (with-temp-file (file-name-concat root "demo.txt") (insert "Ordinary proof"))
      (niwa-skills-test--write-skill
       (file-name-concat root ".niwa/skills") "check"
       (format "name: check\ndescription: Check receipts\nbridge-tools: [%s]" bridge)
       "Inspect: $ARGUMENTS")
      (niwa-skills-install session buffer)
      (pcase-let* ((ordinary (equal bridge "read")) (jobs (equal bridge "inspect:executions"))
                   (attempt (if ordinary "(niwa-call-tool \"read\" :file_path \"demo.txt\")"
                              "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/\")"))
                   (`(,names ,input ,result ,schemas)
                    (niwa-roster-test--turn
                     "$check receipt"
                     `(("read" :file_path "sessions://current/executions/")
                       ,(if ordinary '("read" :file_path "demo.txt")
                          '("eval" :expression "(condition-case nil (niwa-call-tool \"read\" :file_path \"workspace://inbox/route/events/note%3A1\") (niwa-tool-error \"Receipt denied\"))"))
                       ,@(when ordinary '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"workspace://inbox/route/events/note%3A1\")")))
                       ("eval" :expression ,attempt)
                       ("Narrow" :label "close") ("eval" :expression ,attempt)
                       ("read" :file_path "workspace://inbox/route/events/note%3A1")))))
        (should (string-search "Inspect: receipt" input))
        (should (member "eval" names))
        (should (member "read" names))
        (pcase-let ((`(,before ,after) (split-string result "Closed")))
          (should (string-search "Stored proof" after))
          (should-not (string-search "Stored Inbox (revision" after))
          (if ordinary
              (progn (should (string-search "Ordinary proof" before))
                     (should (string-search "Stored Inbox (revision" before)))
            (should-not (string-search "Stored proof" before))
            (should (string-search "Receipt denied" before)))
          (should (string-search "read is not available" after)))
        (should (eq jobs (and (string-search "No yielded executions" result) t)))
        (should (string-search "Outside this inspection (sessions://current/executions/)" result))
        (when ordinary (should (= 2 (1- (length (split-string result "Outside this inspection"))))))
        (when jobs
          (should (string-search "sessions://current/executions/"
                                 (plist-get (seq-find (lambda (item) (equal (plist-get item :name) "eval")) schemas)
                                            :description))))))))

(niwa-deftest niwa-presets-roster-fallback (:quiet t)
  (dolist (inbox '(nil t))
    (niwa-roster-test--with-engines
      (niwa-roster-test--narrow)
      (setq-local niwa-preset-extra-tool-specs '((niwa-minimal (:tool "Narrow"))))
      (niwa-preset-apply 'niwa-minimal)
      (when inbox (niwa-roster-test--restore-inbox workspace session buffer))
      (with-temp-file (file-name-concat root "demo.txt") (insert "Ordinary proof"))
      (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "check"
                                    "name: check\ndescription: Check jobs\nbridge-tools: [read, inspect:executions]" "Inspect now")
      (niwa-skills-install session buffer)
      (pcase-let* ((file '("eval" :expression "(niwa-call-tool \"read\" :file_path \"demo.txt\")"))
                   (status '("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/\")"))
                   (`(,names ,input ,result ,_)
                    (niwa-roster-test--turn
                     "$check" `(,file ("Narrow" :label "jobs") ,status
                               ("eval" :expression "(mapcar (lambda (path)
  (condition-case err (niwa-call-tool \"read\" :file_path path)
    (niwa-tool-error (concat path \" denied: \" (cadr err)))))
  '(\"demo.txt\" \"sessions://current/executions/output/\" \"workspace://inbox/route/events/note%3A1\"))")
                               ("Narrow" :label "close") ,status)))
                   (`(,before ,jobs ,after) (split-string result "Jobs only\\|Closed")))
        (should (string-search "Inspect now" input))
        (should (eq inbox (and (member "read" names) t)))
        (should (string-search "Ordinary proof" before))
        (should (string-search "No yielded executions." jobs))
        (should-not (string-match-p "Ordinary proof\\|Stored proof" jobs))
        (dolist (path '("demo.txt" "sessions://current/executions/output/" "workspace://inbox/route/events/note%3A1"))
          (should (string-search (concat path " denied: Error: Outside this inspection") jobs)))
        (should (string-search "read is not available" after))))))

(niwa-deftest niwa-presets-roster-stored-only (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-minimal)
    (niwa-plan-mode-enter session)
    (niwa-roster-test--restore-inbox workspace session buffer)
    (pcase-let ((`(,names ,_ ,result ,schemas)
                 (niwa-roster-test--turn
                  "Check my receipt."
                  '(("InboxLookup" :connection "route" :event_id "note:1")
                    ("read" :file_path "workspace://inbox/route/events/note%3A1")
                    ("read" :file_path "workspace://inbox/route/threads/issue%3A2")
                    ("read" :file_path "workspace://inbox/route/events/note%3A1/body")
                    ("read" :file_path "workspace://inbox/route/events/note%3A2")
                    ("read" :file_path "workspace://inbox/") ("read" :file_path "sessions://current/executions/")))))
      (should-not (member "eval" names))
      (should (member "read" names))
      (should-not (member "InboxLookup" names))
      (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool InboxLookup") result))
      (should (= 2 (1- (length (split-string result "Stored proof")))))
      (should-not (string-search "Other proof" result))
      (should (string-search "workspace://inbox/" (format "%S" schemas)))
      (should (string-search "View unavailable" result))
      (should (= 2 (1- (length (split-string result "Outside this inspection"))))))))

(niwa-deftest niwa-presets-roster-inbox-views (:quiet t)
  (dolist (declared '(t nil))
    (niwa-roster-test--with-engines
      (niwa-recording-test--with-processes
        (niwa-preset-apply 'niwa-minimal)
        (niwa-plan-mode-enter session)
        (niwa-session-control-transfer-register-root-buffer session buffer)
        (let* ((views [(:name "message" :target "event_id" :kinds ["comment"])
                       (:name "diff" :target "thread_id" :thread_prefix "mr:")])
               (config `(:capabilities (:can_fetch t :can_review t ,@(when declared (list :inbox_views views)))
                         :answers (:note:1 "Body proof" :mr:2 "Review proof")))
               (instance (niwa-recording-test--start workspace "route" (json-parse-string (json-serialize config))))
               (event "workspace://inbox/route/events/note%3A1/message")
               (review "workspace://inbox/route/threads/mr%3A2/diff"))
          (dolist (own '(nil t))
            (niwa-workspace-inbox--tx
             workspace "route" (if own "mr:2" "mr:3") nil
             (lambda (thread)
               (plist-put (plist-put thread :owner (list :session (if own (niwa-session-session-id session) "other")))
                          :events (list (list :event-id (if own "note:1" "note:2") :epoch 1 :phase 'claimed
                                              :kind "comment" :title (if own "My receipt" "Peer receipt")))))))
          (niwa-workspace-inbox-restore-session-tools session)
          (pcase-let ((`(,names ,_ ,result ,schemas)
                       (niwa-roster-test--turn
                        "Check stored receipts."
                        '(("read" :file_path "workspace://inbox/route/events/note%3A1")
                          ("read" :file_path "workspace://inbox/route/threads/mr%3A2")
                          ("read" :file_path "workspace://inbox/route/events/note%3A2/message")
                          ("read" :file_path "workspace://inbox/route/threads/mr%3A3/diff")
                          ("read" :file_path "workspace://inbox/route/events/note%3A1/diff")
                          ("read" :file_path "workspace://inbox/") ("read" :file_path "file.txt")))))
            (should (member "read" names))
            (should (string-search "advertised views" (format "%S" schemas)))
            (should (string-search "My receipt" result))
            (should-not (string-search "Peer receipt" result))
            (should (= 2 (1- (length (split-string result "Outside this inspection")))))
            (should (equal '("configure") (mapcar (lambda (row) (plist-get row :type))
                                                 (niwa-recording-test--input instance))))
            (should (eq declared (and (string-search (concat event "  event_id:") result) t)))
            (should (eq declared (and (string-search (concat review "  thread_id:") result) t))))
          (pcase-let ((`(,names ,_ ,result ,_ ,replies)
                       (niwa-roster-test--turn
                        "Get the current content."
                        `(("read" :file_path ,event) ("read" :file_path ,review)))))
            (should (member "read" names))
            (should-not (member "InboxLookup" names))
            (should-not (member "eval" names))
            (should (= 2 (length replies)))
            (if declared
                (progn (should (string-search "Body proof" (car replies)))
                       (should (string-search "Review proof" (cadr replies))))
              (should-not (string-match-p "Body proof\\|Review proof" result))
              (dolist (reply replies) (should (string-search "View unavailable" reply))))
            (should (equal (and declared '(("note:1" nil) (nil "mr:2")))
                           (cl-loop for row in (niwa-recording-test--input instance)
                                    when (equal "fetch" (plist-get row :type))
                                    collect (list (plist-get row :event_id) (plist-get row :thread_id)))))))))))

(niwa-deftest niwa-presets-roster-inspection (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-coordination--with-store
     workspace (lambda (store) (niwa-coordination--write
                                workspace (plist-put store :chat-id (niwa-session-session-id session)))))
    (niwa-workspace-inbox--tx
     workspace "route" "issue:2" nil
     (lambda (thread)
       (plist-put thread :events '((:event-id "note:1" :epoch 1 :phase claimed :title "Stored proof")))))
    (setq-local niwa-preset-extra-tool-specs
                '((niwa-standard (:inspect tools) (:tool "delegate") (:tool "inbox") (:tool "skill"))))
    (niwa-preset-apply 'niwa-standard)
    (niwa-skills-install session buffer)
    (pcase-let ((`(,names ,_ ,result ,schemas ,replies)
                 (niwa-roster-test--turn
                  "Find my assignments."
                  '(("delegate" :action "status") ("eval" :expression "(niwa-call-tool \"delegate\" :action \"threads\")")
                    ("read" :file_path "workspace://requests/")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"workspace://inbox/route/threads/\")")
                    ("inbox" :action "review" :thread "workspace://inbox/route/threads/issue%3A2")
                    ("skill" :name "pair") ("eval" :expression "(niwa-call-tool \"skill\" :name \"pair\")")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"workspace://inbox/route/events/note%3A1\")")))))
      (should (member "delegate" names))
      (niwa-roster-test--actions schemas "delegate" ["start" "report"]
                                 "workspace://requests/" "workspace://inbox/")
      (should (member "inbox" names))
      (should-not (member "outbox" names))
      (dolist (name '("delegate" "inbox"))
        (let* ((schema (cl-find name schemas :key (lambda (item) (plist-get item :name)) :test #'equal))
               (params (or (plist-get schema :parameters) (plist-get schema :inputSchema)))
               (props (json-parse-string (gptel--json-encode (plist-get params :properties)) :object-type 'plist)))
          (should (string-search "workspace://inbox/CONNECTION/threads/ID" (plist-get schema :description)))
          (should (plist-get props :thread))
          (should-not (plist-get props :thread_id))
          (should (eq (equal name "delegate") (and (plist-get props :connection) t)))))
      (should (string-search "Unsupported Inbox action" result))
      (should (string-search "not model-invocable" result))
      (should (string-search "not model-invocable" (nth 6 replies)))
      (should (string-search "Stored proof" result))
      (should (string-search "delegate input is invalid" (nth 0 replies)))
      (should (string-search "delegate input is invalid" (nth 1 replies)))
      (should (string-search "Saved private requests observed" (nth 2 replies)))
      (should (string-search "workspace://inbox/route/threads/issue%3A2" (nth 3 replies)))
      (should (string-search "Stored proof" (car (last replies)))))
    (niwa-plan-mode-enter session)
    (dolist (mode '(promoted absent explicit))
      (when (eq mode 'absent)
        (setq-local niwa-preset-extra-tool-specs
                    '((niwa-standard (:discoverable (:inspect quotas)))))
        (niwa-preset-apply 'niwa-standard))
      (when (eq mode 'explicit)
        (niwa-session-control-transfer-register-root-buffer session buffer)
        (should (niwa-workspace-inbox--tx
                 workspace "route" "issue:2" 1
                 (lambda (thread) (plist-put thread :owner (list :session (niwa-session-session-id session))))))
        (niwa-workspace-inbox-restore-session-tools session)
        (niwa-preset-add-session-tool '(:inspect quotas))
        (niwa-preset-add-session-tool '(:tool "skill")))
      (pcase-let ((`(,names ,_ ,result ,_)
                   (niwa-roster-test--turn
                    "Which records can I inspect?"
                    '(("read" :file_path "niwa://") ("read" :file_path "workspace://inbox/route/events/note%3A1")
                      ("read" :file_path "tools://")))))
        (should-not (member "eval" names))
        (let ((allowed (not (eq mode 'absent))))
          (should (eq allowed (and (string-search "Stored proof" result) t)))
          (should (eq allowed (and (string-search "niwa://quotas/" result) t)))
          (should (eq allowed (and (member "skill" names) t)))
          (should-not (member "InboxLookup" names)))))))

;; Active children list with state, idle ones collapse to a count, and only changes resend.
(niwa-deftest niwa-presets-roster-active-agents-only (:quiet t)
  (niwa-roster-test--with-engines
    (cl-flet ((agent (name activity &optional mail)
                (let ((path (concat "/root/" name)))
                  (cons path (niwa-agent-record--create
                              :id (concat "id-" name) :path path
                              :parent-path "/root" :role "worker"
                              :conversation-location (concat "agents/" name ".chat.org")
                              :activity activity
                              :configuration (test-niwa-session-persistence--agent-configuration)
                              :mailbox (when mail (list (list :type 'MAIL :wake t)))))))
              (count (needle input)
                (1- (length (split-string input (regexp-quote needle))))))
      (let ((idle-line "idle agents: read sessions://current/agents/"))
        (setf (niwa-session-agent-registry session)
              (list (agent "run" 'running) (agent "mail" 'idle t)
                    (agent "quiet1" 'idle) (agent "quiet2" 'idle)))
        (let ((input (nth 1 (niwa-roster-test--turn "First." nil))))
          (should (= 1 (count "`/root/run` (`worker`, running)" input)))
          (should (= 1 (count "`/root/mail` (`worker`, idle, mail waiting)" input)))
          (should (= 1 (count (concat "2 " idle-line) input)))
          (should-not (string-search "/root/quiet" input)))
        ;; An agent going idle resends no list, only the new count.
        (setf (niwa-agent-record-activity
               (cdr (assoc "/root/run" (niwa-session-agent-registry session))))
              'idle)
        (let ((input (nth 1 (niwa-roster-test--turn "Second." nil))))
          (should (= 1 (count (concat "3 " idle-line) input)))
          (should-not (string-search "/root/run" input)))
        ;; Becoming active again is delivered; compaction restores the filtered whole.
        (setf (niwa-agent-record-activity
               (cdr (assoc "/root/quiet1" (niwa-session-agent-registry session))))
              'waiting)
        (let ((input (nth 1 (niwa-roster-test--turn "Third." nil t))))
          (should (string-search "`/root/quiet1` (`worker`, waiting)" input))
          (should-not (string-search "/root/quiet2" input))
          (when (eq engine 'acp)
            (should (string-search "`/root/mail` (`worker`, idle, mail waiting)" input))
            (should (string-search (concat "2 " idle-line) input))))))))

(provide 'test-niwa-presets-roster)
;;; test-niwa-presets-roster.el ends here
