;;; test-niwa-coordination-cutover.el --- Coordination actions and resource reads -*- lexical-binding: t -*-

;;; Commentary:
;; Observe actual coordination actions and inspection on both offline transports.

;;; Code:

(require 'niwa-claude-code)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-pipeline)
(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-workspace-inbox)

(defun niwa-cutover-test--turn (prompt &rest calls)
  "Send PROMPT and CALLS and verify the actual served roster."
  (pcase-let ((`(,names ,_ ,results ,_) (niwa-roster-test--turn prompt calls)))
    (should-not (member "ListAgents" names))
    (should-not (member "TaskList" names))
    (dolist (call calls) (should (member (car call) names)))
    results))

(defun niwa-cutover-test--call (actor name &rest args)
  "Run NAME with ARGS through ACTOR's pipeline outside the scripted transport."
  (with-current-buffer actor
    (let (outcome)
      (niwa-pipeline-run-tool-outcome (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
      (niwa-test--await 10 "Missing tool outcome" outcome)
      (ert-info ((format "%s %S: %S" name args outcome))
        (should (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(defun niwa-cutover-test--history (chat sibling link)
  "Check saved CHAT evidence for LINK as participant and SIBLING."
  (let* ((owner (buffer-local-value 'niwa--session chat))
         (path (format "sessions://%s/history/root" (niwa-session-session-id owner))))
    (niwa-session-artifacts-save owner chat)
    (let (kill-buffer-query-functions) (kill-buffer chat))
    (with-temp-buffer
      (setq-local niwa--session owner)
      (cl-labels ((check (actor text)
                    (ert-info ((substring text 0 (min 1500 (length text))))
                      (should (string-search "Find my assignment" text))
                      (dolist (marker (list link "[c]obalt" "private-cobalt" "verified-indigo" "Alpine"))
                        (should (eq (not (eq actor sibling)) (and (string-search marker text) t)))))))
        (dolist (actor (list (current-buffer) sibling))
          (check actor (niwa-cutover-test--call actor "grep" :path "workspace://history/"
                                                :pattern "assignment|requests/|obalt|indigo|Alpine"
                                                :output_mode "content")))
        (should-not (niwa-coordination--live-buffer (niwa-session-session-id owner)))
        (check sibling (niwa-cutover-test--call sibling "read" :file_path path))
        (let ((reopened (niwa-coordination-chat (niwa-session-workspace owner))))
          (check reopened (niwa-cutover-test--call reopened "read" :file_path path)))))))

(defun niwa-cutover-test--mail (task sibling)
  "Use TASK's listed mail target, leaving SIBLING alone."
  (let* ((recipient (buffer-local-value 'niwa--session task))
         (sid (niwa-session-session-id recipient))
         (listing (niwa-cutover-test--turn "Identify the other roots." '("read" :file_path "sessions://")))
         (target (concat "session:" sid)))
    (should (string-search (concat "sessions://" sid) listing))
    (let ((matches (niwa-cutover-test--turn
                    "Filter roots by ID." (list "glob" :path "sessions://" :pattern (concat "*" (substring sid -12))))))
      (should (string-search (concat "sessions://" sid) matches))
      (should-not (string-search (niwa-session-session-id niwa--session) matches)))
    (should (string-match (regexp-quote target) listing))
    (let* ((address (match-string 0 listing))
           (expression (format "(niwa-call-tool \"send-message\" :target %S :message \"mail-violet\")" address)))
      (should (string-search (concat "Queued for " address)
                             (niwa-cutover-test--turn "Mail the active helper." (list "eval" :expression expression)))))
    (dolist (actor (list task sibling))
      (let* ((mail (niwa-agent-control--mailbox (buffer-local-value 'niwa--session actor) "/root"))
             (messages (cl-loop for entry in mail when (equal "mail-violet" (plist-get entry :payload)) collect entry)))
        (should (= (if (eq actor task) 1 0) (length messages)))
        (when messages
          (should (equal (concat "session:" (niwa-session-session-id niwa--session))
                         (plist-get (car messages) :sender))))))))

(defun niwa-cutover-test--thread (workspace task)
  "Discover a stored thread and bind it to TASK in WORKSPACE without a running connector."
  (let ((dir (file-name-concat niwa-user-dir "connectors" "route"))
        (link "workspace://inbox/route/threads/mr%3A2"))
    (make-directory dir t)
    (with-temp-file (file-name-concat dir "settings.json") (insert "{}"))
    (with-temp-file (file-name-concat dir "niwa-connector.json")
      (insert (json-serialize '(:protocol 1 :name "route" :version "1" :command ["never-run"]
                                :provides ["inbox"] :settings "settings.json" :inbox_actions (:bind t)))))
    (niwa-workspace-inbox-commit-settings workspace "route" '(:source ("route")))
    (niwa-workspace-inbox--tx
     workspace "route" "mr:2" nil
     (lambda (thread)
       (plist-put thread :events '((:event-id "note:1" :epoch 1 :phase claimed :title "Alpine"
                                    :kind "comment" :surface "mr")))))
    (let ((listing (niwa-cutover-test--turn "Find threads." '("read" :file_path "workspace://inbox/route/threads/"))))
      (should (string-search link listing)))
    (let ((record (niwa-cutover-test--turn "Inspect this thread." (list "read" :file_path link))))
      (dolist (field '("Alpine" "mr:2" "bind(task_session)")) (should (string-search field record))))
    (should-not (niwa-workspace-inbox-thread-binding workspace "route" "mr:2"))
    (niwa-cutover-test--turn "Bind it to the task."
                            (list "inbox" :action "bind" :thread link :task_session task))
    (should (equal task (plist-get (niwa-workspace-inbox-thread-binding workspace "route" "mr:2") :session)))))

(niwa-deftest niwa-coordination-cutover-assignment
  (:doc "Assignment inspection sends no report; only explicit reporting settles it" :quiet t)
  (dolist (engine '(gptel acp))
    (ert-info ((symbol-name engine))
      (let ((niwa-tool--registry (make-hash-table :test #'equal))
            (niwa-tool--resolve-cache (make-hash-table :test #'equal)))
        (niwa-coordination-test--with-workspace
          (let* ((chat (niwa-coordination-chat workspace))
                 (owner (buffer-local-value 'niwa--session chat))
                 (sibling (niwa--chat-buffer "Bystander" t workspace))
                 (request (json-parse-string (niwa-cutover-test--call chat "delegate" :action "start"
                                                                     :assignment "Check private-cobalt.")
                                             :object-type 'plist))
                 (id (plist-get request :request_id))
                 (task (niwa-coordination--live-buffer (plist-get request :task_session)))
                 (link (plist-get request :address))
                 (mail (concat "report:" id))
                 (niwa-claude-code-directory (file-name-concat root "claude")))
            (niwa-test--await 10 "No assignment" (= 1 (length payloads)))
            (should (string-search "private-cobalt" (car payloads)))
            (should (string-search link (niwa-cutover-test--call task "read" :file_path "workspace://requests/")))
            (should (string-search "private-cobalt" (niwa-cutover-test--call task "read" :file_path link)))
            (with-current-buffer chat
              (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore))
                (if (eq engine 'acp) (niwa-claude-code-register)
                  (gptel-make-openai "Fixture" :key "fixture" :models '((fixture :capabilities (tool-use)))))
                (niwa-model-set-session-provider
                 owner (niwa-model-resolve-provider
                        (if (eq engine 'acp) "Claude Code:sonnet" "Fixture:fixture")) chat)
                (niwa-preset-apply 'niwa-standard)
                (niwa-preset-add-session-tool 'read)
                (niwa-preset-add-session-tool '(:tool "inbox"))
                (let ((listing (niwa-cutover-test--turn "Find my assignment."
                                                        '("read" :file_path "workspace://requests/"))))
                  (should (string-search link listing))
                  (should (string-search "awaiting" listing)))
                (should (string-search "private-cobalt"
                                       (niwa-cutover-test--turn "Inspect only." (list "read" :file_path link))))
                ;; Only the structured call contains the regex; only the result contains its match.
                (should (string-search "private-cobalt"
                                       (niwa-cutover-test--turn
                                        "Cite the evidence."
                                        (list "grep" :path link :pattern "[c]obalt" :output_mode "content"))))
                (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
                (should-not (niwa-agent-control-session-mail-record owner mail))
                (niwa-cutover-test--mail task sibling)
                (niwa-cutover-test--thread workspace (plist-get request :task_session))
                (niwa-model-set-session-provider owner (niwa-model-resolve-provider "co-test:co-main") chat)))
            (should (eq 'awaiting (plist-get (niwa-coordination--get workspace id) :status)))
            (should-not (niwa-agent-control-session-mail-record owner mail))
            (should (= 1 (length payloads)))
            (setq niwa-coordination-test--answers '("Received."))
            (niwa-cutover-test--call task "delegate" :action "report" :summary "verified-indigo")
            (niwa-test--await 10 "Report not delivered" (and (= 2 (length payloads)) (not (niwa-turn-busy-p chat))))
            (should (string-search "verified-indigo" (car payloads)))
            (niwa-cutover-test--history chat sibling link)))))))

(niwa-deftest niwa-coordination-cutover-schedule
  (:doc "A discovered wake-up can be changed and cancelled by its listed ID" :quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:tool "schedule"))
    (let ((read '("read" :file_path "sessions://current/schedules/")))
      (niwa-cutover-test--turn "Create a reminder." '("schedule" :action "create" :when "30m" :note "original-note"))
      (let ((listing (niwa-cutover-test--turn "Find the reminder." read)))
        (should (string-search "original-note" listing))
        (should (string-match "/schedules/\\(w-[[:xdigit:]]+\\)" listing))
        (let ((id (match-string 1 listing)))
          (niwa-cutover-test--turn "Revise it." (list "schedule" :action "change" :id id :note "revised-note"))
          (let ((updated (niwa-cutover-test--turn "Check it." read)))
            (should (string-search id updated))
            (should (string-search "revised-note" updated))
            (should-not (string-search "original-note" updated)))
          (should (string-search "cancelled" (niwa-cutover-test--turn
                                             "Cancel it." (list "schedule" :action "cancel" :id id))))
          (should-not (niwa-session-schedules session)))))))

(niwa-deftest niwa-coordination-cutover-bound
  (:doc "Bound jobs remain workspace-owned and link to their target and run history" :quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:tool "schedule"))
    (let ((niwa-schedule--workspaces nil)
          (sid (niwa-session-session-id session)))
      (let ((created (niwa-cutover-test--turn
                      "Schedule a repeating check."
                      (list "schedule" :action "create" :target "workspace" :mode "bound" :session_id sid
                            :name "Check build" :when "every 20m" :note "Inspect build results"))))
        (should (string-match-p "s-[[:xdigit:]]+" created)))
      (let ((listing (niwa-cutover-test--turn "Find jobs." '("read" :file_path "workspace://schedules/"))))
        (should (string-match "workspace://schedules/\\(s-[[:xdigit:]]+\\)" listing))
        (let* ((link (match-string 0 listing)) (id (match-string 1 listing))
               (record (niwa-cutover-test--turn "Inspect job." (list "read" :file_path link))))
          (dolist (field (list "Check build" "bound" (concat "sessions://" sid) (concat link "/runs/")))
            (should (string-search field record)))
          (niwa-cutover-test--turn "Rename it." (list "schedule" :action "change" :id id :name "Check CI"))
          (with-current-buffer (niwa-view--ensure buffer)
            (niwa-view--full-rerender)
            (goto-char (niwa-view-transcript-tail))
            (let ((case-fold-search nil))
              (search-backward (concat "schedule: change " id))
              (niwa-view-toggle-section)
              (should (search-forward "Check CI" (niwa-view-transcript-tail) t))))
          (should (string-search "Check CI" (niwa-cutover-test--turn "Check job." (list "read" :file_path link))))
          (should-not (string-search id (niwa-cutover-test--turn
                                         "Find local reminders." '("read" :file_path "sessions://current/schedules/"))))
          (should (string-search "cancelled" (niwa-cutover-test--turn
                                             "Cancel job." (list "schedule" :action "cancel" :id id)))))))))

(niwa-deftest niwa-coordination-cutover-tree
  (:doc "Filter one subtree without its prefix neighbour, then open a settled result" :quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool 'read)
    (niwa-session--set-agent-registry
     session (cl-loop for path in '("/root/a" "/root/ab" "/root/a/b")
                      for name = (file-name-nondirectory path)
                      collect (cons path (niwa-agent-record--create
                                          :id (concat name "--" (md5 path))
                                          :parent-path (directory-file-name (file-name-directory path))
                                          :configuration (test-niwa-session-persistence--agent-configuration)
                                          :conversation-location (concat "agents/" name ".chat.org")
                                          :path path :role "default" :activity 'idle
                                          :settled-outcome 'completed :settled-result (concat "proof:" path)))))
    (let ((hits (niwa-cutover-test--turn
                 "Find the a subtree."
                 '("grep" :path "sessions://current/agents/" :pattern "^/root/a(/| )" :output_mode "content"))))
      (should (string-search "/root/a " hits))
      (should (string-search "/root/a/b " hits))
      (should-not (string-search "/root/ab" hits))
      (should-not (string-search "proof:" hits)))
    (let ((page (niwa-cutover-test--turn
                 "Page to the second hit."
                 '("grep" :path "sessions://current/agents/" :pattern "^/root/a(/| )"
                          :output_mode "content" :offset 1 :head_limit 1))))
      (should (string-search "/root/a/b " page))
      (should-not (string-search "/root/a " page)))
    (let ((names (niwa-cutover-test--turn "Find just descendants."
                                          '("glob" :path "sessions://current/agents/" :pattern "root/a/*"))))
      (should (string-match "sessions://[[:alnum:]_-]+/agents/root/a/b" names))
      (let ((link (match-string 0 names)))
        (should (string-search "proof:/root/a/b"
                               (niwa-cutover-test--turn "Read that result." (list "read" :file_path link))))))))

(niwa-deftest niwa-coordination-cutover-filters
  (:doc "Match IDs and actual task status, not status-like text in a title" :quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool 'read)
    (setf (niwa-session-tasks session)
          (list (niwa-task--create :id 1 :subject "Decoy [in_progress]" :status 'completed)
                (niwa-task--create :id 2 :subject "Actual task" :status 'in-progress :description "Detail only")))
    (let ((hits (niwa-cutover-test--turn
                 "Find open work."
                 '("grep" :path "sessions://current/tasks/" :output_mode "content"
                          :pattern "^sessions://[^ ]+  #\\d+ \\[in_progress\\]"))))
      (should (string-search "Actual task" hits))
      (should-not (string-match-p "Decoy\\|Detail only" hits)))
    (let ((links (niwa-cutover-test--turn "Match IDs." '("glob" :pattern "[2-3]" :path "sessions://current/tasks/"))))
      (should-not (string-search "/tasks/1" links))
      (should (string-match "sessions://[[:alnum:]_-]+/tasks/2" links))
      (should (string-search "Detail only" (niwa-cutover-test--turn
                                            "Open the task." (list "read" :file_path (match-string 0 links))))))))

(niwa-deftest niwa-coordination-cutover-root-routes
  (:doc "Coordinating roots retain only preset-authorized actions, including through Eval" :quiet t)
  (dolist (preset '(niwa-minimal niwa-standard native-coordination))
    (ert-info ((symbol-name preset))
      (niwa-roster-test--with-engines
        (niwa-coordination--with-store
         workspace (lambda (store) (niwa-coordination--write
                                    workspace (plist-put store :chat-id (niwa-session-session-id session)))))
        (niwa-define-preset native-coordination :parents (niwa-standard)
          :tools ((:tool "read") (:tool "eval") (:tool "schedule") (:tool "delegate")))
        (niwa-preset-apply preset)
        (let ((calls '(("eval" :expression "(niwa-call-tool \"schedule\" :action \"cancel\" :id \"w-missing\")")
                       ("eval" :expression "(niwa-call-tool \"delegate\" :action \"report\" :summary \"none\")"))))
          (pcase-let ((`(,names ,_ ,result ,_) (niwa-roster-test--turn "Check coordination routes." calls)))
            (should (member "eval" names))
            (if (eq preset 'native-coordination)
                (dolist (name '("schedule" "delegate" "read")) (should (member name names)))
              (should-not (member "delegate" names))
              (should-not (member "schedule" names)))
            (should (string-search "No schedule with id w-missing" result))
            (should (string-search "No outstanding request" result)))
          (niwa-define-preset inspect-only :parents (niwa-minimal) :tools ((:tool "read") (:tool "eval")))
          (niwa-preset-apply 'inspect-only)
          (let ((result (nth 2 (niwa-roster-test--turn "Check restricted routes." calls))))
            (should (string-search "schedule is not available" result))
            (should (string-search "delegate is not available" result))))))))

(provide 'test-niwa-coordination-cutover)
;;; test-niwa-coordination-cutover.el ends here
