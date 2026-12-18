;;; test-niwa-tool-task-turn.el --- Task turns on both engines -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise task discovery, writes and receipts through admitted requests.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))

(niwa-deftest niwa-tool-task-turn
  (:quiet t :doc "Create, inspect and update a task through native and eval routes")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (when ,plan
      (niwa-preset-add-session-tool '(:inspect tools))
      (niwa-plan-mode-enter session))
    (pcase-let ((`(,_ ,_ ,_ ,_ (,created ,record ,contract))
                 (niwa-roster-test--turn
                  "Track release work."
                  '(,create ("read" :file_path "sessions://current/tasks/1")
                            ("read" :file_path "tools://task-write")))))
      (should (string-search "#1 [pending] Release" created))
      (should (string-search "#1 [pending] Release" record))
      (should (string-search "\nUpdate: tools://task-write with id 1 and only changed fields." record))
      (dolist (term '("metadata.activity" "retry" "blockedBy" "descendant"))
        (should (string-search term contract)))
      (should-not (string-search "TaskWrite" contract)))
    (pcase-let ((`(,_ ,receipt ,view)
                 (niwa-roster-test--probe "task-write" '(:tasks [(:id 1 :status "in_progress")]) ',route)))
      (should (string-search "#1 [in_progress] Release" receipt))
      (with-current-buffer view
        (niwa-view--full-rerender)
        (goto-char (niwa-view-transcript-tail))
        (should (search-backward "task-write: 1 updated · #1" nil t)))))
  (plan route create)
  nil eval ("eval" :expression "(niwa-call-tool \"task-write\" :tasks [(:subject \"Release\")])")
  t native ("task-write" :tasks [(:subject "Release")]))

(niwa-deftest niwa-tool-task-retained
  (:quiet t :doc "Keep shared task access within the retained agent’s grants")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let ((niwa-agent-conversation-save-debounce 0)
          (role (niwa-agent--create :name "writer" :description "Manage tasks" :frozen-p t
                                    :system-prompt "Track progress." :tools '(tasks (:tool ("niwa" "read"))))))
      (setf (niwa-session-tasks session)
            (cl-loop for id from 1 for owner in '(nil "QA" "/root/writer/sub" "/root/writer2")
                     collect (niwa-task--create :id id :subject "Work" :owner owner :status 'pending)))
      (pcase-let ((`(,names ,_ ,_ ,_ (,limited ,unavailable))
                   (niwa-roster-test--turn
                    "Inspect shared work."
                    '(("read" :file_path "sessions://current/tasks/2") ("read" :file_path "tools://task-write"))
                    nil (niwa-agent--create :name "writer2" :description "Check tasks" :frozen-p t
                                            :system-prompt "Report progress." :tools '((:inspect tasks))))))
        (should (equal names '("read")))
        (should (string-search "Owner: QA" limited))
        (should-not (string-search "task-write" limited))
        (should (string-search "Outside this inspection" unavailable)))
      (push (cons "/root/writer/sub"
                  (niwa-agent-record--create
                   :id "sub" :path "/root/writer/sub" :parent-path "/root/writer" :role "default"
                   :configuration (test-niwa-session-persistence--agent-configuration)
                   :activity 'idle :settled-outcome 'completed :settled-result "Done"
                   :conversation-location "agents/sub.chat.org"))
            (niwa-session-agent-registry session))
      (pcase-let ((`(,_ ,_ ,_ ,_ (,created ,main ,bucket ,child ,peer ,self ,contract))
                   (niwa-roster-test--turn
                    "Check task ownership."
                    '(("task-write" :tasks [(:subject "Mine")] :note "Checking")
                      ("read" :file_path "sessions://current/tasks/1")
                      ("read" :file_path "sessions://current/tasks/2")
                      ("read" :file_path "sessions://current/tasks/3")
                      ("read" :file_path "sessions://current/tasks/4")
                      ("read" :file_path "sessions://current/tasks/5")
                      ("read" :file_path "tools://task-write")) nil role)))
        (should (string-search "Status note for /root/writer: Checking" created))
        (should (string-search "Native: call task-write directly." contract))
        (dolist (record (list main bucket child self)) (should (string-search "tools://task-write" record)))
        (should (string-search "Owner: /root/writer2" peer))
        (should-not (string-search "task-write" peer)))
      (should-not (niwa-session-task-status-notes session))
      (pcase-let ((`(,_ ,_ ,_ ,_ (,receipt ,record))
                   (niwa-roster-test--turn
                    "Transfer the shared task."
                    '(("eval" :expression "(niwa-call-tool \"task-write\" :tasks [(:id 2 :owner \"/root/writer2\")])")
                      ("read" :file_path "sessions://current/tasks/2")))))
        (should (string-search "owner=/root/writer2" receipt))
        (should (string-search "tools://task-write with id 2" record)))
      (pcase-let ((`(,_ ,_ ,_ ,_ (,done ,denied ,main))
                   (niwa-roster-test--turn
                    "Reconcile progress."
                    '(("read" :file_path "sessions://current/tasks/5")
                      ("task-write" :tasks [(:id 1 :subject "Changed") (:id 2 :status "completed")]
                                    :note "Not applied" :noteOwner "")
                      ("read" :file_path "sessions://current/tasks/1")) nil "/root/writer")))
        (should (string-search "#5 [completed] Mine" done))
        (should-not (string-search "task-write" done))
        (should (string-search "cannot be changed by /root/writer" denied))
        (should (string-search "#1 [pending] Work" main))
        (should-not (niwa-session-task-status-notes session))))))

(niwa-deftest niwa-tool-task-batch
  (:quiet t :doc "Reject invalid task batches without applying earlier operations")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:tool ("niwa" "task-write")))
    (pcase-let ((`(,_ ,_ ,_ ,_ (,old ,created ,updated ,invalid ,state ,finished ,final))
                 (niwa-roster-test--turn
                  "Revise the prerequisites."
                  '(("TaskWrite" :tasks [(:subject "Retired")])
                    ("task-write" :tasks [(:subject "A") (:subject "B")
                                          (:subject "C" :description "Clear" :blockedBy [1])]
                                  :note "Starting")
                    ("task-write" :tasks [(:id 3 :blockedBy [2]) (:id 3 :description "")])
                    ("task-write" :tasks [(:id 1 :status "completed") (:id 2 :blockedBy [3])]
                                  :note "Rejected")
                    ("read" :file_path "sessions://current/tasks/3")
                    ("task-write" :tasks [(:id 2 :blockedBy [3]) (:id 3 :status "completed")])
                    ("read" :file_path "sessions://current/tasks/")))))
      (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool") old))
      (should (string-search "#3 [pending] C blockedBy=[1]" created))
      (should (string-search "Updated 1 task:" updated))
      (should (string-search "Dependency cycle" invalid))
      (should (string-search "Blocked by: 2" state))
      (should-not (string-search "Description:" state))
      (should (string-search "#3 [completed] C" finished))
      (should (string-search "#1 [pending] A" final))
      (should (string-search "#2 [pending] B" final))
      (should-not (string-search "#2 [pending] B blockedBy" final))
      (should (equal "Starting" (plist-get (cdar (niwa-session-task-status-notes session)) :note))))))

(niwa-deftest niwa-tool-task-observations
  (:quiet t :doc "Match task observations across engines and distinguish peer sessions")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:tool "grep"))
    (let* ((peer (niwa--chat-buffer "Peer" t (niwa-session-workspace session)))
           (other (buffer-local-value 'niwa--session peer))
           (link (concat "sessions://" (niwa-session-session-id other) "/tasks/1"))
           (here (concat "sessions://" (niwa-session-session-id session) "/tasks/1")))
      (with-current-buffer peer
        (niwa--ensure-chat-preset peer)
        (setf (niwa-session-tasks other) (list (niwa-task--create :id 1 :subject "Peer" :status 'pending)))
        (should (niwa-session-artifacts-save other peer nil t)))
      (setf (niwa-session-tasks session) (list (niwa-task--create :id 1 :subject "Local" :status 'pending)))
      (pcase-let ((`(,_ ,_ ,_ ,_ (,full ,listing ,page ,continued ,hits ,live))
                   (niwa-roster-test--turn
                    "Compare live progress."
                    `(("read" :file_path ,here) ("read" :file_path "sessions://current/tasks/")
                      ("read" :file_path ,here :limit 1) ("read" :file_path ,here :offset 2)
                      ("grep" :path ,here :pattern "Local|task-write" :output_mode "content")
                      ("read" :file_path ,link)))))
        (should (string-search "tools://task-write" full))
        (should (string-search here listing))
        (should (string-search "live observed" page))
        (should-not (string-search "Local" page))
        (should (string-search "2\t#1 [pending] Local" continued))
        (should (string-search (concat here ":2:") hits))
        (should (string-search "#1 [pending] Peer" live))
        (dolist (result (list listing page continued hits live)) (should-not (string-search "task-write" result))))
      (let (kill-buffer-query-functions)
        (kill-buffer (buffer-local-value 'niwa--view-buffer peer))
        (kill-buffer peer))
      (pcase-let ((`(,_ ,_ ,_ ,_ (,saved ,receipt ,local ,again))
                   (niwa-roster-test--turn
                    "Change only our task."
                    `(("read" :file_path ,link)
                      ("eval" :expression "(niwa-call-tool \"task-write\" :tasks [(:id 1 :subject \"Updated\")])")
                      ("read" :file_path ,here) ("read" :file_path ,link)))))
        (should (string-search "saved" saved))
        (should (string-search "#1 [pending] Peer" saved))
        (should-not (string-search "task-write" saved))
        ;; Compare the stamped records, not the MCP request IDs.
        (should (equal (substring saved (string-search "1\tsaved" saved))
                       (substring again (string-search "1\tsaved" again))))
        (dolist (result (list receipt local)) (should (string-search "#1 [pending] Updated" result)))))))

(provide 'test-niwa-tool-task-turn)
;;; test-niwa-tool-task-turn.el ends here
