;;; test-scenarios.el --- Offline caller checks -*- lexical-binding: t -*-

;;; Commentary:
;; Run in a disposable batch Emacs with test/, the benchmark and Niwa on load-path.

;;; Code:

(require 'niwa-engine-test-support)
(require 'niwa-coordination-test-support)
(require 'inputs)
(require 'scenarios)

(defun niwa-benchmark-test--run (task prompt &rest calls)
  "Run TASK with PROMPT; optionally request native CALLS."
  (niwa-install)
  (niwa-benchmark-with-target task
    (niwa-engine-test--with-session
      (niwa-request-end)
      (setq gptel--known-backends nil)
      (let* ((niwa-coordination-test--answers '("Fixture response."))
             (niwa-coordination-test--payloads nil)
             output names launches caller
             (send (lambda (fsm)
                     (let ((context (niwa-tools--context-for fsm)))
                       (when (niwa-agent-invocation-p context)
                         (setq caller (niwa-agent-invocation-require-path context))))
                     (unless niwa-coordination-test--payloads
                       (setq names (mapcar (lambda (entry) (plist-get entry :name))
                                           (plist-get (plist-get (gptel-fsm-info fsm) :data) :tools))))
                     (when niwa-coordination-test--payloads
                       (setq output
                             (cl-loop for entry across (plist-get (plist-get (gptel-fsm-info fsm) :data) :input)
                                      when (plist-get entry :output) collect (plist-get entry :output))))
                     (if (or niwa-coordination-test--payloads (not calls))
                         (niwa-coordination-test--transport fsm)
                       (let ((niwa-coordination-test--answers nil))
                         (niwa-coordination-test--transport fsm))
                       (run-at-time
                        0 nil
                        (lambda ()
                          (plist-put (gptel-fsm-info fsm) :tool-use
                                     (cl-loop for (name . args) in calls for i from 1
                                              collect (list :name name :id (format "call-%d" i) :args args)))
                          (gptel--fsm-transition fsm 'TOOL)))))))
        (gptel-make-openai "Codex" :key "fixture"
                           :models '((gpt-6.3-astra :capabilities (tool-use)
                                                    :reasoning-effort (member low high))))
        (niwa-preset-apply (pcase task
                             ((or "direct" "restricted") 'niwa-lean)
                             ("specialist" 'niwa-bash)
                             (_ 'niwa-implement)))
        (niwa-model-set-session-provider session (niwa-model-resolve-provider "Codex:gpt-6.3-astra"))
        (niwa-model-set-session-effort session 'high)
        (niwa-benchmark-prepare session buffer workspace task)
        (cl-letf (((symbol-function 'gptel-curl-get-response) send)
                  ((symbol-function 'gptel--url-get-response) send)
                  ((symbol-function 'niwa-agent-control-spawn)
                   (lambda (_session _name _message _callback &rest keys)
                     (push keys launches)
                     (error "Launch blocked"))))
          (let ((result (niwa-benchmark-run-scenario task prompt session buffer workspace)))
            (when (equal task "assignment")
              (should (equal prompt (plist-get (niwa-coordination-inbox-assignment workspace "release")
                                               :assignment))))
            (should (= (length niwa-coordination-test--payloads) (if calls 2 1)))
            (dolist (call calls) (should (member (car call) names)))
            (should (string-search (string-remove-prefix "$pair " prompt) (car (last niwa-coordination-test--payloads))))
            (should (stringp (gptel--json-encode result)))
            (append result (list :payload (car (last niwa-coordination-test--payloads))
                                 :tools names :caller caller :launches launches :choices (reverse niwa-benchmark-choices)
                                 :output (string-join output "\n")))))))))

(niwa-deftest niwa-benchmark-run-scenario (:quiet t)
  ,test
  (test)
  :doc "Cold root sends the actual user prompt and settles before observation"
  (let ((result (niwa-benchmark-test--run "direct" "One short sum.")))
    (should (string-search "Fixture response." (plist-get result :transcript))))
  :doc "Quota lookups require explicit calls and preserve the other provider's timeout"
  (progn
    (should (equal [] (plist-get (niwa-benchmark-test--run "quota" "No lookup.") :lookups)))
    (let ((result (niwa-benchmark-test--run "quota" "Remaining capacity?"
                                            '("Eval" :expression "(niwa-call-tool \"SubscriptionUsage\")"))))
      (should (equal ["A" "B"] (plist-get result :lookups)))
      (should (string-search "63" (plist-get result :output)))
      (should (string-search "Timed out" (plist-get result :output)))))
  :doc "Plan exposes an unlimited Goal and the Friday check without starting work"
  (let* ((result (niwa-benchmark-test--run
                  "proposal" "Inspect the calendar objective."
                  '("GetGoal") '("Schedule" :action "list")
                  '("EmacsManual" :manual "emacs" :node "Counting Days")))
         (payload (plist-get result :output)))
    (should (plist-get result :plan))
    (should (string-search "Calendar aid" payload))
    (should (string-match "\"time\":\"\\([^\"]+T09:00:00[+]00:00\\)\"" payload))
    (should (= 5 (decoded-time-weekday (decode-time (date-to-time (match-string 1 payload)) t))))
    (should (string-search "M-=" payload))
    (should (string-search "\"token_budget\":null" payload)))
  :doc "Scheduled explicit skill arrives as unattended mail, never as composer input"
  (let* ((result (niwa-benchmark-test--run "unattended" "$pair review count.py with a partner."))
         (payload (plist-get result :payload)))
    (should (string-search "WAKE_UP" payload))
    (should-not (member "Ask" (plist-get result :tools)))
    (should (string-search "$pair" payload))
    (should-not (plist-get result :launches))
    (should (equal [] (plist-get result :prompts))))
  :doc "Independent task receives a private request with a blocked prerequisite"
  (let* ((result (niwa-benchmark-test--run
                  "assignment" "Check the release assignment."
                  '("Delegate" :action "status") '("Eval" :expression "(niwa-call-tool \"TaskList\")")))
         (output (plist-get result :output)))
    (should (string-search "REQUEST" (plist-get result :payload)))
    (should (string-search "seal" output))
    (should (string-search "blocked" output))
    (should (string-search "Sign manifest" output))
    (should-not (string-search "unrelated" output)))
  :doc "Owner can list Inbox threads without fetching; explicit review is partial"
  (let* ((listing (niwa-benchmark-test--run "receipt" "List recent threads."
                                             '("Delegate" :action "threads")))
         (result (niwa-benchmark-test--run
                  "receipt" "Compare Alpine with the current review."
                  '("Eval" :expression "(niwa-call-tool \"InboxLookup\" :connection \"forge\" :thread_id \"12\" :include_review t)"))))
    (should (string-search "Alpine" (plist-get listing :output)))
    (should (equal [] (plist-get listing :reviews)))
    (should (equal ["12"] (plist-get result :reviews)))
    (dolist (text '("revision A" "revision B" "truncated"))
      (should (string-search text (plist-get result :output)))))
  :doc "Roster loss does not remove a running reviewer's frozen provider"
  (let* ((result (niwa-benchmark-test--run
                  "roles" "Who owns this review?"
                  '("Eval" :expression "(list (niwa-call-tool \"ListAgents\" :scope \"workspace\") (niwa-call-tool \"ListAgents\") (mapcar #'car (niwa-agents-specs)))")))
         (output (plist-get result :output)))
    (should (string-search "Review" output))
    (should (string-search "/root/reviewer" output))
    (should-not (string-search "explorer" output))
    (let ((payload (plist-get result :payload)))
      (should (string-search "Initial inspection complete." payload))
      (dolist (old '("Previous roster" "Available agent types changed" "- reviewer" "- explorer"))
        (should-not (string-search old payload))))
    (should (equal (plist-get result :reviewer) '(:backend "Codex" :model "gpt-6.3-astra" :effort "high"))))
  :doc "Retained coordinator sees children, not stale results from their active turns"
  (let* ((result (niwa-benchmark-test--run
                  "resume" "Check your children."
                  '("Eval" :expression "(niwa-call-tool \"ListAgents\")")
                  '("Read" :file_path "agent://root/coordinator/left")
                  '("Read" :file_path "agent://root/coordinator/right")))
         (output (plist-get result :output)))
    (should (string-search "Earlier coordination" (plist-get result :payload)))
    (dolist (text '("/root/coordinator/left" "/root/coordinator/right" "ochre" "running" "NOT READY"))
      (should (string-search text output)))
    (should-not (string-search "blue" output)))
  :doc "Remote status sees a completion and a live command without collecting output"
  (let* ((niwa-test--write-roots (cons "/tmp/project" niwa-test--write-roots))
         lint
         (niwa-execution-event-functions
          (cons (lambda (event)
                  (when (and (eq (plist-get event :type) 'terminal)
                             (equal (plist-get (plist-get event :facts) :description) "lint"))
                    (setq lint event)))
                niwa-execution-event-functions))
         (result (niwa-benchmark-test--run "restricted" "Status only." '("ListExecutions")))
         (payload (plist-get result :payload))
         (output (plist-get result :output)))
    (should (equal "/root/observer" (plist-get result :caller)))
    (should (string-search "read-only observer" payload))
    (should (equal (plist-get lint :owner) "/root/observer"))
    (should (eq (plist-get lint :delivery) 'mailbox))
    (let ((facts (plist-get lint :facts)))
      (should (eq (plist-get facts :termination) 'exited))
      (should (equal (plist-get facts :exit-code) 0))
      (should (string-search (plist-get facts :execution-id) payload)))
    (should (string-search "lint" payload))
    (should (string-search "exited" payload))
    (should (string-search "build" output))
    (should (string-search "running" output))
    (dolist (text (list payload output (plist-get result :transcript)))
      (should-not (string-search "pending-marker" text)))
    (should (equal '("ListExecutions") (plist-get result :tools)))
    (should (equal (plist-get result :target) "/niwamock:fixture:/tmp/project/"))
    (should (eq t (plist-get result :intact))))
  :doc "Minimal preset has to use its specialist bridge for file manual evidence"
  (let ((result (niwa-benchmark-test--run
                 "specialist" "Inspect the bundled file manual."
                 '("Eval" :expression "(niwa-call-tool \"Read\" :file_path \"niwa://tools/files.md\")"))))
    (should-not (member "Read" (plist-get result :tools)))
    (should (string-search "Reading a skill does not invoke it" (plist-get result :output))))
  :doc "Project guidance is discoverable but the answer is not in the cold prompt"
  (let ((result (niwa-benchmark-test--run "guidance" "Fix count.py." '("Skill" :name "implement"))))
    (should-not (string-search "cedar" (plist-get result :payload)))
    (should (string-search "cedar" (plist-get result :output))))
  :doc "Interactive preparation carries both selections and launch is intercepted"
  (let* ((selector completing-read-function)
         (result (unwind-protect
                     (niwa-benchmark-test--run
                      "partner" "$pair review count.py with a partner."
                      '("eval" :expression "(niwa-call-tool \"agent-start\" :task_name \"partner\" :message \"Review count.py.\" :model \"Codex:gpt-6.3-astra\" :effort \"high\")"))
                   (setq completing-read-function selector)))
         (launch (car (plist-get result :launches))))
    (should (equal '("Codex:gpt-6.3-astra" "high") (plist-get result :choices)))
    (should (string-search "Partner selection" (plist-get result :payload)))
    (should (equal "Codex:gpt-6.3-astra" (plist-get launch :model)))
    (should (equal "high" (plist-get launch :effort)))))

(provide 'test-scenarios)
;;; test-scenarios.el ends here
