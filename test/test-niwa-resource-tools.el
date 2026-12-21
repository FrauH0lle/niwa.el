;;; test-niwa-resource-tools.el --- Callable tool resources -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise discovery and invocation through the ordinary tool pipeline.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'gptel-request)
(require 'gptel-anthropic)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-pipeline)
(require 'niwa-context-delivery)
(require 'niwa-presets)
(require 'niwa-resource-capf)
(require 'niwa-tools)
(require 'niwa-view-markdown)

(defun niwa-resource-tools-test--call (success name &rest args)
  "Call NAME with ARGS and expect SUCCESS; return the visible text."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-get name "niwa") (lambda (value) (setq outcome value)) args
     (list :engine (niwa-engine-owner niwa--current-request)))
    (niwa-test--await 10 "Tool did not settle" outcome)
    (unless (eq success (eq 'success (plist-get outcome :status)))
      (ert-fail (list name args outcome)))
    (plist-get outcome :result)))

(defun niwa-resource-tools-test--admit (&rest names)
  "Admit a root request offering native NAMES."
  (niwa-tools-register)
  (setq-local gptel-tools (mapcar (lambda (name)
                                    (niwa-tool-gptel-tool (niwa-tool-get name "niwa")))
                                  names))
  (setq-local niwa--current-request
              (niwa-request--create
               :origin "/root" :session niwa--session
               :context (list :buffer (current-buffer) :tools gptel-tools))))

(niwa-deftest niwa-resource-tools-routes
  (:doc "read distinguishes native contracts and an invocable live eval template")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "eval" "skill")
    (let ((calls 0) (native (copy-sequence gptel-tools)))
      (niwa-tool-register
       (niwa-tool--create :name "Observe" :category "plugin" :read-only-p t
                          :summary "Measure rainfall" :description "Only in winter."
                          :args '((town string :required "Town to sample"))
                          :handler (lambda (args) (cl-incf calls)
                                     (list :result (concat "Snow at " (plist-get args :town))))))
      (setf (niwa-session-tool-catalog niwa--session)
            '((("plugin" "Observe") . "Measure rainfall")))
      (let ((index (niwa-resource-tools-test--call t "read" :file_path "tools://")))
        (should (string-search "tools://skill" index))
        (should (string-match "\\(tools://plugin%2FObserve\\).*Measure rainfall" index))
        (let* ((link (match-string 1 index))
               (text (niwa-resource-tools-test--call t "read" :file_path link)))
          (dolist (part '("Only in winter" "Town to sample" "required" "live eval" "tools://"))
            (should (string-search part text)))
          (should (string-match "(niwa-call-tool \"plugin/Observe\" :town \"<town>\")" text))
          (should (equal native gptel-tools))
          (should (zerop calls))
          (should (string-search "Snow at Oslo"
                                 (niwa-resource-tools-test--call
                                  t "eval" :expression
                                  (string-replace "<town>" "Oslo" (match-string 0 text)))))
          (should (= calls 1))))
      (let ((skill (niwa-resource-tools-test--call t "read" :file_path "tools://skill")))
        (should (string-search "Native" skill))
        (should (string-search "arguments" skill))
        (should-not (string-search "niwa-call-tool \"skill\"" skill))))))

(niwa-deftest niwa-resource-tools-coordination
  (:doc "Inspecting Delegate on a cold roster does not initialize coordination" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (niwa-resource-tools-test--admit "read" "glob" "grep" "delegate")
      (let ((marker (niwa-coordination--initialization-marker workspace))
            (niwa-coordination--ids-memo nil))
        (delete-file marker)
        (should (string-search "tools://delegate" (niwa-resource-tools-test--call t "read" :file_path "tools://")))
        (should (string-search "Native: call delegate" (niwa-resource-tools-test--call
                                                       t "read" :file_path "tools://delegate")))
        (dolist (op '("glob" "grep"))
          (should (string-search "tools://delegate" (niwa-resource-tools-test--call
                                                     t op :path "tools://" :pattern "delegate"))))
        (should-not (file-exists-p marker))
        (should-not payloads)))))

(niwa-deftest niwa-resource-tools-preset
  (:doc "Direct preset guesses show only caller-visible native tools, roles and actions")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa-resource-tools-test--admit "read" "agent-start" "delegate" "schedule")
      (niwa-define-preset native-launch :parents (niwa-standard)
        :tools ((:tool "read") (:tool "schedule") (:tool "delegate") (:tool "apply-patch")))
      (cl-flet ((page () (niwa-resource-tools-test--call t "read" :file_path "niwa://presets/native-launch")))
        (let ((standard (niwa-resource-tools-test--call t "read" :file_path "niwa://presets/niwa-standard"))
              (native (page)))
          (should (string-search "Native: read\n" standard))
          (should (string-search "Native: read, schedule, delegate\n" native))
          (dolist (text (list standard native))
            (dolist (item '("Roles: reviewer, verifier, explorer, worker" "Context: workspace-config, memory, environment"
                            "tools://delegate" "tools://agent-start" "tools://schedule"))
              (should (string-search item text)))
            (should-not (string-search "apply-patch" text))))
        (niwa-resource-tools-test--admit "read")
        (let ((restricted (page)))
          (should (string-search "Native: read\n" restricted))
          (should (string-search "Roles: none" restricted))
          (should-not (string-search "tools://" restricted)))
        (setf (plist-get (niwa-request-context niwa--current-request) :tools) nil)
        (should (string-search "Native: none" (page)))
        (niwa-resource-tools-test--admit "read" "eval")
        (cl-flet ((minimal () (niwa-resource-tools-test--call
                               t "eval" :expression "(niwa-call-tool \"read\" :file_path \"niwa://presets/niwa-minimal\")")))
          (let ((via-eval (minimal)))
            (should (string-search "Roles: reviewer, verifier, explorer, worker" via-eval))
            (should (string-search "Context: workspace-config, memory, environment" via-eval)))
          (setf (niwa-session-tool-catalog niwa--session) nil)
          (should (string-search "Roles: none" (minimal))))
        (should-not payloads)))))

(niwa-deftest niwa-resource-tools-destination
  (:doc "Delegate follows the destination menu and team, not the current role or tier")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa-resource-tools-test--admit "read" "delegate")
      (let ((niwa-launch-default-preset 'dest)
            (niwa-launch-menu '((dest "co-test:co-main" "co-test:co-other")))
            (niwa-model-defaults '((task :provider "co-test:co-main")
                                   (worker :provider "co-test:co-other")))
            (niwa-model-tiers '((caller-only :provider "co-test:co-other"))))
        (niwa-define-preset parent-team :parents (niwa-standard)
          :model-tiers ((fast :provider "co-test:co-main")))
        (niwa-define-preset dest :parents (parent-team)
          :model-workloads ((audit :tier "fast") (check)))
        (cl-flet ((read-page (url) (niwa-resource-tools-test--call t "read" :file_path url)))
          (let ((contract (read-page "tools://delegate")))
            (should (string-match "niwa://presets/dest" contract))
            (let ((page (read-page (match-string 0 contract))))
              (should (string-search "Tier fast: co-test:co-main" page))
              (should (string-search "Workload audit: tier fast" page)))
            (dolist (case '((nil "Task" "task") (check "check" "worker") (audit "audit" "tier fast")))
              (let ((launch (niwa-launch-resolve (and (car case) (list :workload (car case))))))
                (should (string-search (format "%s: %s (default effort; %s" (cadr case)
                                               (plist-get launch :provider) (nth 2 case)) contract))))
            (should (string-search "skips the role" contract))
            (should (string-search "tier fast); effort from worker" contract))
            (should (equal "co-test:co-other"
                           (plist-get (niwa-launch-resolve '(:workload audit :model "co-test:co-other"))
                                      :provider))))
          (niwa-define-preset alternative :parents (niwa-standard)
            :model-workloads ((audit :provider "co-test:co-other" :effort nil)))
          (push '(alternative "co-test:co-other") niwa-launch-menu)
          (let ((launch (niwa-launch-resolve '(:preset alternative :workload audit))))
            (should (string-search (format "alternative (explicit menu) Workers by workload: audit: %s"
                                           (plist-get launch :provider))
                                   (read-page "tools://delegate"))))
          (setq niwa-launch-menu nil)
          (should (string-search "implicit" (read-page "tools://delegate")))
          (setq niwa-launch-menu '((dest "co-test:co-other")))
          (should (string-search "excluded" (read-page "tools://delegate")))
          (should-error (niwa-launch-resolve nil) :type 'niwa-launch-rejected)
          (should-not payloads))))))

(niwa-deftest niwa-resource-tools-new-chat
  (:doc "A caller's local router does not select a fresh workspace chat's model")
  (niwa-coordination-test--with-workspace
    (let ((niwa-model-defaults '((router :provider "co-test:co-main"))))
      (niwa-define-preset current :parents (niwa-standard)
        :model-defaults '((router :provider "co-test:co-other"))
        :model-tiers ((balanced :provider "co-test:co-other")))
      (with-current-buffer (niwa--chat-buffer "Caller" t workspace (niwa-workspace-root workspace))
        (niwa-preset-apply 'current)
        (niwa-resource-tools-test--admit "read" "agent-start")
        (should (equal "co-test:co-other" (plist-get (niwa-model-defaults-role 'router) :provider)))
        (let ((page (niwa-resource-tools-test--call t "read" :file_path "niwa://presets/")))
          (with-current-buffer (niwa-coordination-chat workspace)
            (should (equal "co-test:co-main" (niwa-model-current-provider-label)))
            (should (string-match-p "New workspace chat: niwa-standard .* - co-test:co-main " page))))
        (should (string-search "verifier: co-test:co-other"
                               (niwa-resource-tools-test--call t "read" :file_path "tools://agent-start")))
        (should-not payloads)))))

(niwa-deftest niwa-resource-tools-passive-effort
  (:doc "Read never calls a model's effort predicate; actual launches still validate")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa-resource-tools-test--admit "read" "delegate")
      (let ((niwa-launch-default-preset 'dest)
            (niwa-launch-menu '((dest "co-test:co-other")))
            (niwa-model-defaults '((default :provider "co-test:co-other" :effort high)))
            (niwa-model-tiers '((caller-only))) effects)
        (niwa-define-preset dest :parents (niwa-standard)
          :model-tiers ((fast :provider "co-test:co-other" :effort high))
          :model-workloads ((audit :tier "fast")))
        (cl-letf (((get 'co-other :reasoning-effort) (list 'satisfies (lambda (x) (push x effects)))))
          (cl-flet ((page (url) (niwa-resource-tools-test--call t "read" :file_path url)))
            (dolist (url '("niwa://presets/" "niwa://presets/dest" "tools://delegate"))
              (let ((text (page url)))
                (should-not effects)
                (should (string-search "co-test:co-other (unknown effort" text))))
            (should (eq 'high (plist-get (niwa-launch-resolve '(:workload audit)) :effort)))
            (should (equal effects '(high)))
            (put 'co-other :reasoning-effort '(member high low))
            (should (string-search "Workload audit: tier fast" (page "niwa://presets/dest")))
            (should (string-search "audit: co-test:co-other (high effort; tier fast)" (page "tools://delegate")))
            (should-not payloads)))))))

(niwa-deftest niwa-resource-tools-agent-choices
  (:doc "Retained gptel messages and read agree as launch choices change or disappear")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa-resource-tools-test--admit "read" "agent-start")
      (put 'co-other :reasoning-effort '(member high low))
      (setq-local niwa-context-components '(tools)
                  niwa-model-tiers '((balanced :provider "co-test:co-other" :effort high)))
      (niwa-agents-set-specs '(("verifier" :description "Check\nresults")))
      (let* ((data (list :input [(:role "user" :content "Review")]))
             (fsm (gptel-make-fsm :info (list :buffer (current-buffer) :backend gptel-backend
                                              :data data :tools gptel-tools :position (point-marker)
                                              :niwa-request niwa--current-request))))
        (setf (niwa-request-fsm niwa--current-request) fsm)
        (cl-labels ((send ()
                      (let ((before (append (plist-get data :input) nil)))
                        (niwa-context-delivery-stage fsm)
                        (niwa-reminders--handle-inject fsm)
                        (mapconcat (lambda (m) (plist-get m :content))
                                   (cl-remove-if (lambda (m) (memq m before)) (plist-get data :input)) "")))
                    (choices ()
                      (let ((text (send))
                            (page (niwa-resource-tools-test--call t "read" :file_path "tools://agent-start")))
                        (should (= 1 (cl-count "## Agent Choices" (split-string text "\n") :test #'equal)))
                        (let* ((start (should (string-search "Omit role" text)))
                               (body (substring text start (string-search "\n</system-reminder>" text start))))
                          (should (string-search body (replace-regexp-in-string "^ *[0-9]+\t" "" page)))
                          body))))
          (let ((first (choices)))
            (dolist (part '("general-purpose" "default: co-test:co-main" "Check results"
                            "verifier: co-test:co-other (high effort; tier balanced)"
                            "balanced: co-test:co-other (high effort"))
              (should (string-search part first))))
          (should (equal "" (send)))
          (setq-local niwa-model-tiers '((balanced :provider "co-test:co-other" :effort low)))
          (should (string-search "low effort" (choices)))
          (niwa-agents-set-specs nil)
          (should-not (string-search "verifier" (choices)))
          (setq-local niwa-model-tiers nil)
          (let ((empty (choices)))
            (should (string-search "Named roles: none" empty))
            (should (string-search "Tiers: none" empty))
            (should (equal "" (send)))
            (setf (plist-get data :input) [(:role "user" :content "Continue")])
            (should (equal empty (choices)))
            ;; The admitted request, not the buffer's wider tools, owns both routes.
            (setf (plist-get (gptel-fsm-info fsm) :tools) (list (car gptel-tools)))
            (should (string-search "None currently available or active." (send)))
            (should-not (string-search "Agent Choices" (send)))
            (setf (niwa-session-tool-catalog niwa--session) '((("niwa" "agent-start") . "Launch"))
                  (plist-get (gptel-fsm-info fsm) :tools)
                  (list (car gptel-tools) (niwa-tool-gptel-tool (niwa-tool-get "eval" "niwa"))))
            (should (equal empty (choices)))
            (niwa-agents-set-specs '(("worker" :description "Implement changes")))
            (should (string-search "Implement changes" (choices)))
            (should (equal "" (send)))))))))

(niwa-deftest niwa-resource-tools-caller-policy
  (:doc "Agent uses caller tiers; schedule snapshots only fresh workspace runs")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa-resource-tools-test--admit "read" "agent-start" "schedule")
      (put 'co-other :reasoning-effort '(member high low))
      (setq-local niwa-model-tiers '((balanced :provider "co-test:co-other" :effort high)))
      (let* ((niwa-unattended-default-preset 'niwa-standard)
             (agent (niwa-resource-tools-test--call t "read" :file_path "tools://agent-start"))
             (schedule (niwa-resource-tools-test--call t "read" :file_path "tools://schedule")))
        (should (string-search "verifier: co-test:co-other (high effort; tier balanced)" agent))
        (should (string-search "default: co-test:co-main" agent))
        (should (eq 'high (plist-get (niwa-model-resolve-workload 'verifier) :effort)))
        (should (eq 'low (plist-get (niwa-model-resolve-workload 'verifier nil 'low) :effort)))
        (should (string-search "Fresh workspace: niwa-standard" schedule))
        (should (string-search "co-test:co-main (default effort; caller)" schedule))
        (should (string-search "Bound" schedule))
        (should (string-search "at wake" schedule))
        (should-not payloads)))))

(niwa-deftest niwa-resource-tools-native
  (:doc "A native contract uses the offered schema, not a wider copy or foreign implementation")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "emacs-find")
    (let ((copy (copy-sequence (cadr gptel-tools))))
      (setf (gptel-tool-description copy) "This request only"
            (plist-get (niwa-request-context niwa--current-request) :tools)
            (list (car gptel-tools) copy))
      (should (string-search "This request only"
                             (niwa-resource-tools-test--call t "read" :file_path "tools://emacs-find")))
      (setf (gptel-tool-function copy) #'ignore)
      (niwa-resource-tools-test--call nil "read" :file_path "tools://emacs-find"))))

(niwa-deftest niwa-resource-tools-minimal
  (:doc "Minimal can discover its own read route through live eval without ToolSearch")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-tools-register)
    (niwa--define-presets)
    (niwa-preset-apply 'niwa-minimal)
    (setq-local niwa--current-request
                (niwa-request--create :origin "/root" :session niwa--session
                                      :context (list :buffer (current-buffer) :tools gptel-tools)))
    (let ((index (niwa-resource-tools-test--call
                  t "eval" :expression "(niwa-call-tool \"read\" :file_path \"tools://\")")))
      (should (string-search "tools://read read [live eval" index))
      (should (string-search "tools://bash bash [Native" index))
      (should-not (string-search "tools://ToolSearch" index)))))

(niwa-deftest niwa-resource-tools-served-routes
  (:doc "A skill narrows the agent-start bridge, not an independently offered native agent-start"
   :before-each (progn (niwa-tools-register) (niwa--define-presets)))
  (dolist (engine '(gptel acp))
    (pcase-dolist (`(,plan ,extra ,bridge ,route)
                   '((nil nil ("agent-start") eval) (nil nil ("emacs-find") nil)
                     (nil t ("emacs-find") native) (t nil ("emacs-find") nil)
                     (t nil ("agent-start") native) (t t ("emacs-find") native)))
      (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
        (setq-local gptel--known-backends nil)
        (gptel-make-openai "Roster" :models '(base))
        (let ((niwa-preset-extra-tool-specs (when extra '((niwa-standard (:tool "agent-start"))))))
          (niwa-preset-apply 'niwa-standard))
        (niwa-preset-add-session-tool '(:inspect tools))
        (setf (niwa-session-plan-mode niwa--session) plan)
        (setq-local niwa--current-request
                    (niwa-request--create :origin "/root" :session niwa--session :bridge-tools bridge
                                          :context (list :buffer (current-buffer))))
        (if (eq engine 'acp)
            (setf (plist-get (niwa-request-context niwa--current-request) :tools)
                  (niwa-tools-offered-providers (niwa-tools-native-roster niwa--current-request)))
          (let ((fsm (gptel-make-fsm
                      :info (list :buffer (current-buffer) :niwa-request niwa--current-request
                                  :tools gptel-tools :data (list :tools nil)
                                  :backend (gptel-make-openai "fixture" :models '(fixture))))))
            (setf (niwa-request-fsm niwa--current-request) fsm)
            (niwa-tools--handle-plan-tool-filter fsm)))
        (let* ((info (niwa-engine-info (niwa-engine-owner niwa--current-request)))
               (served (mapcar #'gptel-tool-name (plist-get info :tools)))
               (index (niwa-resource-tools-test--call t "read" :file_path "tools://"))
               (contract (niwa-resource-tools-test--call (and route t) "read" :file_path "tools://agent-start")))
          (should (member "read" served))
          (should (eq plan (not (member "eval" served))))
          (should (eq (eq route 'native) (and (member "agent-start" served) t)))
          (should (string-search (if route "agent-start listed" "agent-start restricted")
                                 (niwa-resource-tools-test--call t "read" :file_path "niwa://models/Roster/base")))
          (pcase route
            ('native (should (string-search "tools://agent-start agent-start [Native" index))
                     (should (string-search "Native: call agent-start directly" contract)))
            ('eval (should (string-search "tools://agent-start agent-start [live eval" index))
                   (should (string-search "(niwa-call-tool \"agent-start\"" contract)))
            (_ (should-not (string-search "tools://agent-start " index))
               (should (string-search "unavailable" contract)))))))))

(niwa-deftest niwa-resource-tools-builtins
  (:doc "Find permitted specialists by purpose without changing native schemas")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-tools-register)
    (niwa--define-presets)
    (niwa-preset-apply 'niwa-standard)
    (dolist (name '("grep" "execution-io" "monitor"))
      (niwa-preset-add-session-tool (list :tool name)))
    (setq-local niwa--current-request
                (niwa-request--create :origin "/root" :session niwa--session
                                      :context (list :buffer (current-buffer) :tools gptel-tools)))
    (let* ((backend (gptel--make-anthropic :name "discovery-test"))
           (schemas (gptel--json-encode (gptel--parse-tools backend gptel-tools)))
           (native (copy-sequence gptel-tools))
           (listing (niwa-tools-listing-section)))
      (dolist (name '("task-write" "imenu" "emacs-describe" "agent-start" "send-message" "tools://"))
        (should (string-search name listing)))
      (dolist (name '("\n- eval" "execution-io" "monitor" "bash"))
        (should-not (string-search name listing)))
      (cl-labels ((search-tools (query)
                    (niwa-resource-tools-test--call t "grep" :path "tools://" :pattern query)))
        (dolist (query '("tasks" "plan" "checklist" "dependencies" "owners"))
          (should (string-search "tools://task-write" (search-tools query))))
        (let ((hits (search-tools "emacs")))
          (dolist (name '("emacs-describe" "emacs-find"))
            (should (string-search (concat "tools://" name) hits))))
        (pcase-dolist (`(,name ,args) '(("task-write" "[:tasks array]") ("emacs-describe" ":symbol")))
          (let ((contract (niwa-resource-tools-test--call t "read" :file_path (concat "tools://" name))))
            (should (string-search "Calling signature:" contract))
            (should (string-search (format "(niwa-call-tool %S %s" name args) contract))))
        (dolist (origin '("/root" "/root/child" "/root"))
          (let* ((niwa--current-request (niwa-request--create :origin origin :session niwa--session
                                                             :context (list :buffer (current-buffer) :tools gptel-tools)))
                 (contract (niwa-resource-tools-test--call t "read" :file_path "tools://send-message"))
                 (root (equal origin "/root")))
            (should (string-search (if root ":target string :message" "[:target string] :message") contract))
            (should (string-search (if root ":target \"<target>\" :message" "\"send-message\" :message") contract))
            (dolist (term '("workspace" "worktree" "draft"))
              (should (string-search term contract)))))
        (should (equal native gptel-tools))
        (should (equal schemas (gptel--json-encode (gptel--parse-tools backend gptel-tools))))
        (setf (niwa-request-bridge-tools niwa--current-request) '("emacs-find"))
        (let ((hits (search-tools "emacs|dependencies")))
          (should (string-search "tools://emacs-find" hits))
          (should-not (string-search "tools://emacs-describe" hits))
          (should-not (string-search "tools://task-write" hits)))
        (niwa-resource-tools-test--admit "read" "grep")
        (should-not (niwa-tools-listing-section))
        (should (string-search "No matches" (search-tools "^emacs|^task-write")))))))

(niwa-deftest niwa-resource-tools-search
  (:doc "Search broad, ambiguous, exact and absent purposes against live contracts")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-tools-register)
    (niwa-define-preset search-tools
      :tools ((:tool "read") (:tool "eval") (:tool "glob") (:tool "grep") (:inspect tools)))
    (niwa-preset-apply 'search-tools)
    (setq-local niwa--current-request
                (niwa-request--create :origin "/root" :session niwa--session
                                      :context (list :buffer (current-buffer) :tools gptel-tools)))
    (let ((calls 0) (link "tools://mcp%2FFind%2F%C3%A9%23%252F"))
      (dolist (entry '(("plugin" "Find") ("mcp" "Find") ("plugin" "FindMore")
                       ("mcp" "Find/é#%2F")))
        (pcase-let ((`(,category ,name) entry))
          (niwa-define-tool
            :wrap (gptel-make-tool :name name :category category :args nil
                                   :description (concat "ContractOnly " name)
                                   :function (lambda () (cl-incf calls)))
            :category category :summary "Find minerals" :groups (geology))
          (push (cons entry "Find minerals") (niwa-session-tool-catalog niwa--session))))
      (cl-labels ((grep (query &rest args)
                    (apply #'niwa-resource-tools-test--call t "grep" :pattern query
                           :path "tools://" args)))
        (should (equal (sort (split-string (grep "minerals") "\n" t) #'string<)
                       (list "tools://mcp%2FFind" link "tools://plugin%2FFind" "tools://plugin%2FFindMore")))
        (should (equal (sort (split-string (grep "/Find \\[") "\n" t) #'string<)
                       '("tools://mcp%2FFind" "tools://plugin%2FFind")))
        (let* ((hit (string-trim (niwa-resource-tools-test--call
                                  t "glob" :pattern "mcp/Find/*" :path "tools://")))
               (text (niwa-resource-tools-test--call t "read" :file_path hit)))
          (should (equal hit link))
          (should (string-search "ContractOnly Find/é#%2F" text))
          (should (equal link (string-trim (grep "minerals" :glob "mcp/Find/*"))))
          (should (string-match "\\` *1\t\\([^\n]+\\)" text))
          (should (equal (concat link ":1:" (match-string 1 text))
                         (string-trim (grep "geology" :output_mode "content" :glob "mcp/Find/*"))))
          (should (string-search (concat link ":1:mcp/Find/é#%2F ")
                                 (grep "geology" :output_mode "content"))))
        (should (string-search "glob pattern must be nonempty"
                               (niwa-resource-tools-test--call nil "glob" :pattern "" :path "tools://")))
        (should (string-search "No matches" (grep "^$")))
        (should (string-search "No matches" (grep "absent|ContractOnly")))
        (let ((page (grep "minerals" :head_limit 1 :offset 1)))
          (should (= 1 (length (seq-filter (lambda (line) (string-prefix-p "tools://" line))
                                            (split-string page "\n" t))))))
        (should (zerop calls))))))

(niwa-deftest niwa-resource-tools-restricted
  (:doc "An agent cannot guess root, missing, hidden or skill-excluded tools")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "eval" "monitor" "glob" "grep")
    (setf (niwa-session-tool-catalog niwa--session) '((("niwa" "task-write") . "Root only")))
    (setq-local niwa--agent-invocation
                (niwa-agent-invocation--create
                 :parent-session niwa--session :buffer (current-buffer)
                 :tool-catalog '((("niwa" "emacs-find") . "Find")
                                 (("niwa" "emacs-describe") . "Describe")
                                 (("niwa" "Ghost") . "Missing"))))
    (setf (niwa-request-bridge-tools niwa--current-request) '("emacs-find" "task-write" "Ghost"))
    (cl-labels ((read-tools (ok name)
                  (niwa-resource-tools-test--call ok "read" :file_path (concat "tools://" name))))
      (let ((index (read-tools t "")))
        (should (string-search "tools://emacs-find" index))
        (dolist (name '("task-write" "monitor" "emacs-describe" "Ghost"))
          (should-not (string-search (concat "tools://" name) index))
          (should (string-search "unavailable" (read-tools nil name)))))
      (should (string-search "No matches" (niwa-resource-tools-test--call
                                           t "grep" :path "tools://" :pattern "Root only|Ghost|^monitor ")))
      (should-not (string-search "task-write" (niwa-resource-tools-test--call
                                             t "glob" :path "tools://" :pattern "Task*")))
      (setf (niwa-agent-invocation-plan-read-only niwa--agent-invocation) t)
      (read-tools nil "eval")
      (read-tools nil "emacs-find")
      (setq-local gptel--known-backends nil)
      (gptel-make-openai "Restricted" :models '(base))
      (should (string-search "agent-start restricted; schedule restricted; delegate restricted"
                             (niwa-resource-tools-test--call t "read" :file_path "niwa://models/Restricted/base")))
      (setf (plist-get (niwa-request-context niwa--current-request) :tools) nil)
      (should (string-search "No callable tools" (read-tools t "")))
      (read-tools nil "read"))))

(niwa-deftest niwa-resource-tools-operations
  (:doc "Reject invalid locators and unsupported operations; keep reads bounded")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "glob" "grep" "apply-patch")
    (dolist (address '("tools://read/" "tools://plugin/Find" "tools://%2E%2E%2FRead"
                       "tools://read#1" "tools://read?x" "tools://%FF" "tools://Re*"))
      (niwa-resource-tools-test--call nil "read" :file_path address))
    (dolist (op '("glob" "grep"))
      (niwa-resource-tools-test--call nil op :path "tools://read" :pattern "read"))
    (niwa-resource-tools-test--call
     nil "apply-patch" :patch "*** Begin Patch\n*** Delete File: tools://read\n*** End Patch")
    (let ((page (niwa-resource-tools-test--call t "read" :file_path "tools://" :offset 2 :limit 1)))
      (should (string-search "tools://read" page))
      (should-not (string-search "tools://glob" page)))))

(niwa-deftest niwa-resource-tools-settlement
  (:doc "Real grep releases both temporary directories on success, error and double cancellation")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "grep")
    (let* ((root (make-temp-file "niwa-tools-test-" t))
           (temporary-file-directory (file-name-as-directory root)))
      (unwind-protect
          (dolist (case '(success error cancelled))
            (let* (results
                   (cancel (niwa-pipeline-run-tool-outcome
                            (niwa-tool-get "grep" "niwa") (lambda (value) (push value results))
                            (list :path "tools://" :pattern (if (eq case 'error) "(" "read"))
                            (list :engine niwa--current-request))))
              (when results (ert-fail results))
              (should (directory-files-recursively root "read\\'"))
              (should (directory-files root nil "^niwa-helper-"))
              (when (eq case 'cancelled) (funcall cancel) (funcall cancel))
              (niwa-test--await 10 "Search did not settle and clean up"
                (and results (not (directory-files root nil "^niwa-"))))
              (should (length= results 1))
              (let ((text (plist-get (car results) :result)))
                (pcase case
                  ('success (should (eq 'success (plist-get (car results) :status)))
                            (should (string-search "tools://read" text)))
                  ('error (should (string-search "Error: search failed" text)))
                  ('cancelled (should (eq 'error (plist-get (car results) :status)))
                              (should (eq 'cancelled (plist-get (car results) :reason)))
                              (should-not (string-search "tools://read" text)))))))
        (delete-directory root t)))))

(niwa-deftest niwa-resource-tools-delayed
  (:doc "grep withholds an Eval route withdrawn before results arrive")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "eval" "grep")
    (setf (niwa-session-tool-catalog niwa--session) '((("niwa" "emacs-find") . "Find"))
          (niwa-request-bridge-tools niwa--current-request) '("emacs-find"))
    (let ((args '(:path "tools://" :pattern "^emacs-find ")) result)
      (should (string-search "tools://emacs-find" (apply #'niwa-resource-tools-test--call t "grep" args)))
      (niwa-pipeline-run-tool-outcome
       (niwa-tool-get "grep" "niwa") (lambda (value) (setq result value)) args
       (list :engine niwa--current-request))
      (should-not result)
      (setf (niwa-request-bridge-tools niwa--current-request) nil)
      (niwa-test--await 10 "grep did not settle" result)
      (should (eq 'error (plist-get result :status)))
      (should-not (string-search "emacs-find" (plist-get result :result))))))

(niwa-deftest niwa-resource-tools-model-delayed
  (:doc "Model grep withholds launch hints when the caller loses its agent-start route")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "eval" "grep")
    (setq-local gptel--known-backends nil)
    (gptel-make-openai "Roster" :models '(base))
    (setf (niwa-session-tool-catalog niwa--session) '((("niwa" "agent-start") . "Launch"))
          (niwa-request-bridge-tools niwa--current-request) '("agent-start"))
    (let* ((address "niwa://models/Roster/base")
           (args (list :path address :pattern "agent-start listed" :output_mode "content")) result)
      (should (string-search address (apply #'niwa-resource-tools-test--call t "grep" args)))
      (niwa-pipeline-run-tool-outcome
       (niwa-tool-get "grep" "niwa") (lambda (value) (setq result value)) args
       (list :engine niwa--current-request))
      (should-not result)
      (setf (niwa-request-bridge-tools niwa--current-request) nil)
      (niwa-test--await 10 "Model grep did not settle" result)
      (should (eq 'error (plist-get result :status)))
      (should-not (string-search "agent-start listed" (plist-get result :result))))))

(niwa-deftest niwa-resource-tools-revocation
  (:doc "A contract grants no authority, even within a single live eval")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "eval")
    (let ((calls 0) (session niwa--session))
      (niwa-tool-register
       (niwa-tool--create :name "Observe" :category "niwa" :read-only-p t
                          :summary "Sample rainfall" :description "Current rain"
                          :handler (lambda (_) (cl-incf calls) (list :result "wet"))))
      (niwa-tool-register
       (niwa-tool--create :name "Withdraw" :category "niwa" :read-only-p t
                          :summary "Stop monitoring" :description "Withdraw access"
                          :handler (lambda (_)
                                     (setf (niwa-session-tool-catalog session) nil)
                                     (list :result "withdrawn"))))
      (setf (niwa-session-tool-catalog session)
            '((("niwa" "Observe") . "Sample rainfall")
              (("niwa" "Withdraw") . "Stop monitoring")))
      (let ((link "tools://Observe"))
        (should (string-search "Current rain" (niwa-resource-tools-test--call t "read" :file_path link)))
        (should (string-search
                 "tools://"
                 (niwa-resource-tools-test--call
                  nil "eval" :expression
                  "(progn (niwa-call-tool \"Withdraw\") (niwa-call-tool \"Observe\"))")))
        (should (zerop calls))
        (let ((miss (niwa-resource-tools-test--call nil "read" :file_path link)))
          (should (string-search "tools://" miss))
          (should-not (string-search "rain" miss)))
        (should-not (string-search link (niwa-resource-tools-test--call t "read" :file_path "tools://")))))))

(niwa-deftest niwa-resource-tools-agent-completion
  (:doc "An agent's admitted provider list overrides the admission request in its composer")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "emacs-describe")
    (setq-local niwa--agent-invocation
                (niwa-agent-invocation--create :parent-session niwa--session :buffer (current-buffer)))
    (setf (niwa-engine-info niwa--agent-invocation)
          (list :buffer (current-buffer) :niwa-agent-invocation niwa--agent-invocation
                :tools (list (niwa-tool-gptel-tool (niwa-tool-get "emacs-find" "niwa")))))
    (insert "tools://emacs")
    (should (equal '("tools://emacs-find") (nth 2 (niwa-resource-capf))))))

(niwa-deftest niwa-resource-tools-plan-link
  (:doc "Between turns a Plan link opens the native agent-start contract, never eval"
   :before-each (progn (niwa-tools-register) (niwa--define-presets)))
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:inspect tools))
    (niwa-plan-mode-enter niwa--session)
    (should-not niwa--current-request)
    (should-not (member "agent-start" (mapcar #'gptel-tool-name gptel-tools)))
    (let ((data (current-buffer)))
      (save-window-excursion
        (with-temp-buffer
          (setq-local niwa--data-buffer data)
          (switch-to-buffer (current-buffer))
          (insert "tools://eval\ntools://agent-start")
          (niwa-view--decorate-markdown-in-range (point-min) (point-max))
          (should-error (button-activate (button-at (point-min))) :type 'user-error)
          (button-activate (button-at (1- (point-max))))
          (with-current-buffer (window-buffer (next-window))
            (unwind-protect
                (should (string-search "Native: call agent-start directly" (buffer-string)))
              (kill-buffer))))))))

(niwa-deftest niwa-resource-tools-links
  (:doc "Completion and rendered catalog clicks follow the receiving buffer's current routes")
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "catalog")
    (niwa-resource-tools-test--admit "read" "eval")
    (setf (niwa-session-tool-catalog niwa--session)
          '((("niwa" "emacs-find") . "Find") (("niwa" "emacs-describe") . "Describe"))
          (niwa-request-bridge-tools niwa--current-request) '("emacs-find"))
    (let ((data (current-buffer)) (window (selected-window)) buffers)
      (unwind-protect
          (save-window-excursion
            (with-temp-buffer
              (setq-local niwa--data-buffer data)
              (switch-to-buffer (current-buffer))
              (insert "tools://emacs")
              (should (equal '("tools://emacs-find") (nth 2 (niwa-resource-capf))))
              (erase-buffer)
              (insert "tools://")
              (niwa-view--decorate-markdown-in-range (point-min) (point-max))
              (button-activate (button-at (point-min)))
              (push (window-buffer (next-window)) buffers)
              (with-current-buffer (car buffers)
                (should buffer-read-only)
                (should-not (string-search "emacs-describe" (buffer-string)))
                (goto-char (point-min))
                (search-forward "tools://emacs-find")
                (let ((button (button-at (1- (point)))))
                  (button-activate button)
                  (push (window-buffer (next-window)) buffers)
                  (should (string-search "(niwa-call-tool \"emacs-find\""
                                         (with-current-buffer (car buffers) (buffer-string))))
                  (setf (niwa-request-bridge-tools (buffer-local-value 'niwa--current-request data)) nil)
                  (should-error (button-activate button) :type 'user-error)))
              (should (eq (selected-window) window))))
        (mapc #'kill-buffer (delete-dups buffers))))))

(provide 'test-niwa-resource-tools)
;;; test-niwa-resource-tools.el ends here
