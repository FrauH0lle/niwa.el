;;; test-niwa-claude-code-context.el --- Native context workflows -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise context delivery through ordinary root and retained-agent turns.

;;; Code:

(require 'niwa-acp-compaction)
(require 'niwa-acp-turn)
(require 'niwa-agent-exec)
(require 'niwa-pending-inputs)
(require 'niwa-claude-code)
(require 'niwa-claude-code-context)
(require 'niwa-execution-transcript)
(require 'niwa-mentions)
(require 'niwa-mcp)
(require 'niwa-session-artifacts)
(require 'niwa-session-checkpoint)
(require 'niwa-session-publication)
(require 'niwa-tools)

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-claude-code-session)
(require 'niwa-view-render)
(require 'niwa-view-audit)

(niwa-deftest niwa--send-request/claude-child-roster (:quiet t)
  (dolist (receipt '(t nil compact))
    (niwa-engine-test--with-claude-session
      :file-workspace (not (eq receipt t))
      (let ((file (file-name-concat root "evidence.txt"))
            record root-turn)
        (write-region "Evidence" nil file nil 'silent)
        (setq-local gptel-system-prompt "Root fixture"
                    gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "read"))))
        (niwa-session-add-reminder
         session (niwa-reminders-make-user-revised-patch "ROOT-ONLY-REMINDER"))
        (unwind-protect
            (cl-letf (((symbol-function 'niwa-claude-code-launch)
                       (niwa-engine-test--claude-launch
                        (lambda (_system mcp _model _effort &optional id hook)
                          (list :meta `((hookCommand . ,hook)
                                        (compactBeforeBatch . ,(when (eq receipt 'compact) 0))
                                        (fixtureSessionId . ,(if root-turn "root" "child"))
                                        (promptAcknowledgement . ,(if (or (not root-turn) receipt) t :false))
                                        (responseText . "Completed")
                                        (toolBatches . ,(if root-turn
                                                            (vector (vector `((name . "read") (id . "root-read")
                                                                              (args . ((file_path . ,file))))))
                                                          []))))))))
              (niwa-agent-control-spawn
               session "reader" "Inspect this task."
               (lambda (value) (setq record (plist-get value :record)))
               :agent (niwa-agent--create :name "reader" :description "Read evidence"
                                            :tools '((:tool ("niwa" "read"))) :system-prompt "Child fixture"
                                            :reminders (list (niwa-reminders-make-user-revised-patch "CHILD-ONLY-REMINDER"))))
              (niwa-test--await 5 "Roster child did not settle"
                (not (niwa-agent-control-active-turn-p session)))
              (should record)
              (with-current-buffer (niwa-agent-record-conversation-buffer record)
                (should (= 1 (niwa-engine-test--count-evidence "CHILD-ONLY-REMINDER")))
                (should-not (string-search "ROOT-ONLY-REMINDER" (niwa-engine-test--evidence))))
              (setq root-turn t)
              (insert "Continue with the retained child")
              (niwa--send-request "Continue with the retained child")
              (niwa-test--await 5 "Roster root did not settle"
                (not (niwa-turn-busy-p buffer)))
              (ert-info ((format "receipt=%S error=%S" receipt
                                 (plist-get (niwa-engine-info request) :error)))
                (should (eq (if receipt 'success 'error)
                            (plist-get (niwa-engine-info request) :niwa-acp-outcome))))
              (should (= (if receipt 2 0)
                         (niwa-engine-test--count-evidence "<agent-roster>")))
              (when receipt
                ;; The unread result lists the idle child, then it collapses into the count.
                (should (string-search "- `/root/reader` (`reader`, idle, result unread)" (niwa-engine-test--evidence)))
                (should (string-search "1 idle agent: read sessions://current/agents/" (niwa-engine-test--evidence)))
                (should (= 1 (niwa-engine-test--count-evidence "ROOT-ONLY-REMINDER"))))
              (should-not (string-search "CHILD-ONLY-REMINDER" (niwa-engine-test--evidence)))
              (should (= (if receipt 1 0) (how-many "^#\\+begin_tool" (point-min) (point-max)))))
          (when (and record (buffer-live-p (niwa-agent-record-conversation-buffer record)))
            (kill-buffer (niwa-agent-record-conversation-buffer record))))))))

(niwa-deftest niwa--send-request/claude-reminders (:quiet t)
  (dolist (receipt '(t nil late silent compact))
    (niwa-engine-test--with-claude-session
      :file-workspace (not (eq receipt t))
      (let* ((file (file-name-concat root "evidence.txt"))
             (reminder (niwa-reminders-make-user-revised-patch
                        (concat "REVISED-PATCH-7194 " (make-string 11000 ?x))))
             (commits 0) queued)
        (write-region "Evidence" nil file nil 'silent)
        (setq-local gptel-system-prompt "Reminder fixture"
                    gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "read"))))
        (unless (eq receipt 'silent)
          (niwa-reminders-install-defaults session)
          (niwa-session-add-reminder session reminder)
          (niwa-session-enqueue-pending-reminder session "QUEUED-BEFORE-2194")
          (niwa-hooks-record-session-context
           session '(:additional-context ("INITIAL-HOOK-4813")) 'SessionStart))
        (when (eq receipt 'compact) (setf (niwa-session-plan-mode session) t))
        (niwa-session-add-reminder
         session (niwa-reminder-create
                  :type 'silent :trigger (lambda (_) t) :interval 'one-shot
                  :content (lambda (_) (list :commit (lambda () (cl-incf commits))))))
        (cl-letf (((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (_system mcp _model _effort &optional id hook)
                      (list :observe (lambda (owner notification)
                                       (when (and (eq receipt 'late) (not queued)
                                                  (equal "user" (alist-get 'type (alist-get 'message (alist-get 'params notification)))))
                                         (setq queued t)
                                         (niwa-session-enqueue-pending-reminder session "QUEUED-LATER-4529")
                                         (niwa-hooks-record-session-context
                                          session '(:additional-context ("LATER-HOOK-2974")) 'SessionStart))
                                       (niwa-claude-code-context-observe owner notification))
                            :meta `((hookCommand . ,hook) (promptAcknowledgement . ,(if receipt t :false))
                                    (compactBeforeBatch . ,(when (eq receipt 'compact) 0))
                                    (responseText . "Completed")
                                    (toolBatches . [[((name . "read") (id . "read-1") (args . ((file_path . ,file))))]
                                                    [((name . "read") (id . "read-2") (args . ((file_path . ,file))))]])))))))
          (insert "Use current reminders")
          (niwa--send-request "Use current reminders")
          (niwa-test--await 5 "Reminder turn did not settle" (not (niwa-turn-busy-p buffer)))
          (ert-info ((format "receipt=%S" receipt))
            (should (eq (if receipt 'success 'error)
                        (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
            (should (= (if receipt 1 0) commits))
            (let* ((records (niwa-transcript-audit-records
                             (buffer-substring (point-min) (point-max))))
                   (injections (seq-filter
                                (lambda (r) (eq (plist-get r :type) 'injected-reminders))
                                records))
                   (typed (seq-find
                           (lambda (r) (seq-find
                                        (lambda (item) (eq (plist-get item :type) 'user-revised-patch))
                                        (plist-get r :items))) injections)))
              (should (eq (and (memq receipt '(t late compact)) t) (and typed t)))
              (when typed
                (should (eq 'turn-start (plist-get typed :phase)))
                (let* ((turns (niwa-view--group-into-turns
                               (niwa-transcript-segments (point-min) (point-max)) buffer))
                       (audits (niwa-view--user-turn-hook-audits
                                (plist-get (car turns) :segments) buffer)))
                  (should (eq 'user (plist-get (car turns) :role)))
                  (should (member (list :type (plist-get typed :type)
                                        :phase (plist-get typed :phase)
                                        :items (plist-get typed :items))
                                  (mapcar (lambda (r)
                                            (list :type (plist-get r :type)
                                                  :phase (plist-get r :phase)
                                                  :items (plist-get r :items))) audits))))))
            (should (= (if receipt 2 0) (how-many "^#\\+begin_tool" (point-min) (point-max))))
            (should (= (if (memq receipt '(t late compact)) 1 0)
                       (niwa-engine-test--count-evidence "REVISED-PATCH-7194")))
            (should (equal (pcase receipt ('nil '("QUEUED-BEFORE-2194")) ('late '("QUEUED-LATER-4529")))
                           (niwa-session-pending-reminders session)))
            (should (= (if (memq receipt '(t late compact)) 1 0)
                       (niwa-engine-test--count-evidence "INITIAL-HOOK-4813")))
            (should (equal (pcase receipt ('nil '("INITIAL-HOOK-4813")) ('late '("LATER-HOOK-2974")))
                           (mapcar (lambda (entry) (plist-get entry :body))
                                   (niwa-session-hook-context-pending session))))
            (should (= (if (eq receipt 'compact) 1 0)
                       (niwa-engine-test--count-evidence "Plan mode is active")))
            (should (= (if (eq receipt 'compact) 1 0)
                       (niwa-engine-test--count-evidence "Plan mode remains active")))
            (when (eq receipt 'compact)
              (should (string-search "niwa://docs/plan-mode.md"
                                     (niwa-engine-test--evidence))))
            (should-not (string-search "Context pressure is high" (niwa-engine-test--evidence)))))))))

(niwa-deftest niwa--send-request/claude-compacted-plan-reference (:quiet t)
  (dolist (receipt '(t nil))
    (niwa-engine-test--with-claude-session
      (let* ((file (file-name-concat root "evidence.txt"))
             (plan-path "local/plans/accepted-20261006-120000.md")
             (plan-file (file-name-concat (niwa-session-save-path session) plan-path)))
        (write-region "Evidence" nil file nil 'silent)
        (niwa-session-artifacts-publish-text
         session plan-file "# Accepted plan\n\nACCEPTED-PLAN-5192" 'utf-8-unix)
        (setf (niwa-session-plan-metadata session)
              (list :status 'accepted :accepted-path plan-path))
        (niwa-reminders-install-defaults session)
        (setq-local gptel-system-prompt "Plan reference fixture"
                    gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "read"))))
        (cl-letf (((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (_system mcp _model _effort &optional id hook)
                      (list :meta `((hookCommand . ,hook) (compactBeforeBatch . 1)
                                    (compactAcknowledgement . ,(if receipt t :false))
                                    (responseText . "Completed")
                                    (toolBatches . [[((name . "read") (id . "read-1") (args . ((file_path . ,file))))]
                                                    [((name . "read") (id . "read-2") (args . ((file_path . ,file))))]])))))))
          (insert "Continue the accepted plan")
          (niwa--send-request "Continue the accepted plan")
          (niwa-test--await 5 "Accepted-plan turn did not settle"
            (not (niwa-turn-busy-p buffer)))
          (should (eq (if receipt 'success 'error)
                      (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
          (should (= (if receipt 2 1)
                     (niwa-engine-test--count-evidence "ACCEPTED-PLAN-5192")))
          (should (= (if receipt 2 1)
                     (how-many "^#\\+begin_tool" (point-min) (point-max)))))))))

(niwa-deftest niwa--send-request/claude-compacted-path-instructions (:quiet t)
  (dolist (change '(unchanged updated removed missing-receipt oversized))
    (niwa-engine-test--with-claude-session
      (let* ((directory (file-name-concat root "lib"))
             (file (file-name-concat directory "evidence.txt"))
             (instructions (file-name-concat directory "AGENTS.md"))
             (other (file-name-concat root "other.txt"))
             changed)
        (make-directory directory)
        (write-region "Evidence" nil file nil 'silent)
        (write-region "Other evidence" nil other nil 'silent)
        (write-region "ORIGINAL-PATH-GUIDANCE-5341" nil instructions nil 'silent)
        (setq-local gptel-system-prompt "Compacted path context fixture"
                    gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "read"))))
        (cl-letf (((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (_system mcp _model _effort &optional id hook)
                      (list :observe (lambda (owner notification)
                                       (niwa-claude-code-context-observe owner notification)
                                       (when (and (not changed)
                                                  (equal "agent_message_chunk"
                                                         (alist-get 'sessionUpdate (alist-get 'update (alist-get 'params notification)))))
                                         (setq changed t)
                                         (pcase change
                                           ('removed (delete-file instructions))
                                           ((or 'updated 'oversized)
                                            (write-region (concat "UPDATED-PATH-GUIDANCE-6759"
                                                                  (when (eq change 'oversized) (make-string 11000 ?x)))
                                                          nil instructions nil 'silent)))))
                            :meta `((hookCommand . ,hook) (compactBeforeBatch . 1) (preToolHook . t)
                                    (compactAcknowledgement . ,(if (eq change 'missing-receipt) :false t))
                                    (responseText . "Completed")
                                    (toolBatches . [[((name . "read") (id . "scoped-read") (args . ((file_path . ,file))))]
                                                    [((name . "read") (id . "other-read") (args . ((file_path . ,other))))]])
                                    (continuationPrompts . [((toolBatches . [[((name . "read") (id . "continued-other")
                                                                               (args . ((file_path . ,other))))]]))])))))))
          (insert "Continue with current path instructions after compaction")
          (niwa--send-request "Continue with current path instructions after compaction")
          (niwa-test--await 5 "Compacted path context did not settle"
            (not (niwa-turn-busy-p buffer)))
          (ert-info ((format "change=%S" change))
            (should (eq (if (eq change 'missing-receipt) 'error 'success)
                        (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
            (should (= (if (eq change 'missing-receipt) 1 2)
                       (how-many "^#\\+begin_tool" (point-min) (point-max))))
            (should (= (if (eq change 'unchanged) 2 1)
                       (niwa-engine-test--count-evidence "ORIGINAL-PATH-GUIDANCE-5341")))
            (should (= (if (memq change '(updated oversized)) 1 0)
                       (niwa-engine-test--count-evidence "UPDATED-PATH-GUIDANCE-6759")))
            (should (= (if (eq change 'removed) 1 0)
                       (niwa-engine-test--count-evidence "no longer present"))))
          (should (= 1 (niwa-session-turn-count session))))))))

(niwa-deftest niwa-agent-control-spawn/claude-compacted-path-scope (:quiet t)
  (niwa-engine-test--with-claude-session
    (let* ((first-dir (file-name-concat root "first"))
           (second-dir (file-name-concat root "second"))
           (deep-dir (file-name-concat second-dir "deep"))
           (other (file-name-concat root "other.txt"))
           records)
      (make-directory first-dir)
      (make-directory deep-dir t)
      (dolist (directory (list first-dir deep-dir))
        (write-region "Evidence" nil (file-name-concat directory "evidence.txt") nil 'silent))
      (write-region "Other evidence" nil other nil 'silent)
      (write-region "SIBLING-ONLY-7193" nil (file-name-concat first-dir "AGENTS.md") nil 'silent)
      (write-region "BROAD-2358" nil (file-name-concat second-dir "AGENTS.md") nil 'silent)
      (write-region "LOCAL-4863" nil (file-name-concat second-dir "AGENTS.local.md") nil 'silent)
      (write-region "DEEP-3297" nil (file-name-concat deep-dir "AGENTS.md") nil 'silent)
      (niwa-tool-ensure "read")
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-claude-code-launch)
                     (niwa-engine-test--claude-launch
                      (lambda (system mcp _model _effort &optional id hook)
                        (let* ((first (equal system "first"))
                               (file (file-name-concat (if first first-dir deep-dir) "evidence.txt")))
                          (list :meta `((hookCommand . ,hook) (fixtureSessionId . ,system)
                                        (compactBeforeBatch . ,(unless first 1))
                                        (responseText . "Completed")
                                        (toolBatches . [[((name . "read") (id . "scoped-read") (args . ((file_path . ,file))))]
                                                        [((name . "read") (id . "other-read") (args . ((file_path . ,other))))]]))))))))
            (dolist (name '("first" "second"))
              (niwa-agent-control-spawn
               session name "Read the assigned evidence."
               (lambda (value) (should-not (plist-get value :error)) (push (plist-get value :record) records))
               :agent (niwa-agent--create :name name :description "Read evidence" :tools '((:tool ("niwa" "read"))) :system-prompt name))
              (niwa-test--await 5 "Scoped child did not settle"
                (not (niwa-agent-control-active-turn-p session)))
              (should (string-suffix-p "Completed" (niwa-agent-record-settled-result (car records)))))
            (with-current-buffer (niwa-agent-record-conversation-buffer (cadr records))
              (should (= 1 (niwa-engine-test--count-evidence "SIBLING-ONLY-7193"))))
            (with-current-buffer (niwa-agent-record-conversation-buffer (car records))
              (should-not (string-search "SIBLING-ONLY-7193" (niwa-engine-test--evidence)))
              (dolist (marker '("BROAD-2358" "LOCAL-4863" "DEEP-3297"))
                (should (= 2 (niwa-engine-test--count-evidence marker))))
              (let ((evidence (niwa-engine-test--evidence)))
                (with-temp-buffer
                  (insert evidence)
                  (goto-char (point-min))
                  (dotimes (_ 2)
                    (should (search-forward "BROAD-2358" nil t))
                    (should (search-forward "LOCAL-4863" nil t))
                    (should (search-forward "DEEP-3297" nil t)))))))
        (dolist (record records)
          (when (buffer-live-p (niwa-agent-record-conversation-buffer record))
            (kill-buffer (niwa-agent-record-conversation-buffer record))))))))

;;; Direct delivery seams

(defun niwa-claude-code-context-test--hook-receipt (body &optional id event)
  "Return a successful SDK receipt for hook BODY in session ID.
EVENT names the hook, PostToolBatch by default."
  `((method . "_claude/sdkMessage")
    (params (sessionId . ,id)
            (message (type . "system") (subtype . "hook_response")
                     (hook_event . ,(or event "PostToolBatch")) (outcome . "success") (exit_code . 0)
                     (stdout . ,(json-serialize
                                 (list :hookSpecificOutput
                                       (list :hookEventName (or event "PostToolBatch")
                                             :additionalContext body))))))))

(defun niwa-claude-code-context-test--steer (session request text)
  "Queue TEXT in SESSION as steering for REQUEST or a request id."
  (niwa-session-enqueue-pending-input
   session 'steering
   (list :input text :model-input text :transcript-payload text
         :request-id (if (stringp request) request (niwa-request-id request)))))

(defun niwa-claude-code-context-test--echo (content)
  "Return the SDK user-message echo of submitted ACP CONTENT."
  (mapcar (lambda (part)
            (if (equal "image" (alist-get 'type part))
                `((type . "image")
                  (source (type . "base64") (data . ,(alist-get 'data part))
                          (media_type . ,(alist-get 'mimeType part))))
              part))
          content))

(defun niwa-claude-code-context-test--user-receipt (content &optional id)
  "Return a top-level SDK user receipt for ACP CONTENT in session ID."
  `((method . "_claude/sdkMessage")
    (params (sessionId . ,id)
            (message (type . "user")
                     (message (role . "user")
                              (content . ,(niwa-claude-code-context-test--echo content)))))))

(defun niwa-claude-code-context-test--guidance (line)
  "Return a guidance file with one variable LINE among stable instructions."
  (mapconcat (lambda (n)
               (if (= n 15) line (format "STABLE-2763-%02d: Keep paragraph %d unchanged." n n)))
             (number-sequence 1 30) "\n"))

(defconst niwa-claude-code-context-test--boundary
  '((method . "_claude/sdkMessage")
    (params (sessionId . "native") (message (type . "system") (subtype . "compact_boundary"))))
  "The SDK's compact_boundary frame for native session \"native\".")

(defun niwa-claude-code-context-test--acp (request id status)
  "Report REQUEST's ACP compaction ID with STATUS."
  (niwa-acp-compaction-observe
   request "native" `((sessionUpdate . "compaction_update") (compactionId . ,id) (status . ,status)
                      ,@(when (equal status "completed")
                          '((summary . [((type . "text") (text . "Retained"))]))))))

(defun niwa-claude-code-context-test--count (needle content)
  "Count NEEDLE in the text parts of ACP CONTENT or a string."
  (let ((text (if (stringp content) content
                (mapconcat (lambda (part) (or (alist-get 'text part) "")) content "\n")))
        (at 0) (count 0))
    (while (setq at (string-search needle text at))
      (cl-incf count)
      (cl-incf at))
    count))

(defmacro niwa-claude-code-context-test--acknowledged (line &rest body)
  "Run BODY after a native conversation acknowledged guidance with LINE."
  (declare (indent 1))
  `(niwa-engine-test--with-session
     (let ((config (file-name-concat root "AGENTS.md")))
       (insert "Question?\n\n")
       (setq-local niwa-context-components '(workspace-config))
       (write-region (niwa-claude-code-context-test--guidance ,line) nil config nil 'silent)
       (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)
                                              :niwa-claude-history '(:id "native" :state ready)))
       (let ((content (niwa-claude-code-context-prompt request [((type . "text") (text . "hi"))])))
         (niwa-claude-code-context-observe
          request (niwa-claude-code-context-test--user-receipt content "native")))
       ,@body)))

(defun niwa-claude-code-context-test--settled (request line)
  "Assert REQUEST's native baseline holds LINE and needs no redelivery."
  (should (string-search line (alist-get 'context-workspace-config
                                         (niwa-context-delivery-native "native"))))
  (should (equal (niwa-context-delivery-native "native")
                 (plist-get (niwa-engine-info request) :niwa-claude-observations)))
  (should-not (niwa-claude-code-context-check request))
  (should-not (niwa-claude-code-context-prepare request)))

(niwa-deftest niwa-claude-code-context-generation (:quiet t)
  ,test
  (test)
  :doc "an exact hook receipt after wire repair releases the next tool batch"
  (niwa-claude-code-context-test--acknowledged "BEFORE-RAW"
    (niwa-reminders-queue-turn-event buffer 'pending-events
                                     (decode-coding-string (unibyte-string #o200 #o231) 'utf-8-unix))
    (let* ((body (niwa-claude-code-context-prepare request))
           (sent (plist-get (json-parse-string (niwa-mcp--encode (list :additionalContext body))
                                               :object-type 'plist) :additionalContext)))
      (should (string-search "\ufffd\ufffd" sent))
      (should (niwa-claude-code-context-observe
               request (niwa-claude-code-context-test--hook-receipt sent "native")))
      (should-not (niwa-claude-code-context-check request))))

  :doc "an unsent continuation rendered before compaction is sent against the new baseline"
  (dolist (signal '(sdk acp hook))
    (niwa-claude-code-context-test--acknowledged "BEFORE-6113"
      (let ((events 0))
        (write-region (niwa-claude-code-context-test--guidance "AFTER-6113") nil config nil 'silent)
        (niwa-reminders-queue-turn-event buffer 'pending-events
                                         (concat "EVENT-6113 " (make-string 11000 ?e))
                                         (lambda () (cl-incf events)))
        (ert-info ((format "signal=%S" signal))
          (should (string-search "Changes only" (niwa-claude-code-context-prepare request)))
          (should (eq 'continuation (plist-get (plist-get (niwa-engine-info request)
                                                          :niwa-claude-context-pending)
                                               :route)))
          (pcase signal
            ('sdk (niwa-claude-code-context-observe request niwa-claude-code-context-test--boundary))
            ('acp (niwa-claude-code-context-test--acp request "g1" "completed"))
            ('hook
             (let ((body (niwa-claude-code-context-restore request)))
               (should (string-search "AFTER-6113" body))
               (niwa-claude-code-context-observe
                request (niwa-claude-code-context-test--hook-receipt body "native" "SessionStart")))))
          (let ((content (niwa-claude-code-context-next-prompt request)))
            (should (zerop (niwa-claude-code-context-test--count "Changes only" content)))
            ;; Restoration already delivered the whole state.
            (should (= (if (eq signal 'hook) 0 1)
                       (niwa-claude-code-context-test--count "AFTER-6113" content)
                       (niwa-claude-code-context-test--count "STABLE-2763-01" content)))
            (should (= 1 (niwa-claude-code-context-test--count "EVENT-6113" content)))
            (should-error (niwa-claude-code-context-check request))
            (niwa-claude-code-context-observe
             request (niwa-claude-code-context-test--user-receipt content "native")))
          (should (= 1 events))
          (niwa-claude-code-context-test--settled request "AFTER-6113")
          (should-not (seq-some (lambda (record) (null (plist-get record :items)))
                                (niwa-view--hook-audit-records-from-text (buffer-string))))
          (let ((resets (niwa-view--hook-audit-records-from-text (buffer-string) 'native-state-reset)))
            ;; ACP rotation already removed the retired receipts.
            (should (equal (if (eq signal 'acp) nil '(1))
                           (mapcar (lambda (record) (plist-get record :generation)) resets)))
            (should-not (string-search
                         "reminder" (niwa-view--format-hook-audit-block
                                     '(:type native-state-reset :native "native" :generation 1) t))))))))

  :doc "a restoration delivered during ACP compaction survives that compaction's terminal frames"
  (dolist (route '(continuation hook))
    (let ((line (if (eq route 'hook) "RESTORED-4410"
                  (concat "RESTORED-4410 " (make-string 11000 ?r)))))
      (niwa-claude-code-context-test--acknowledged line
        (ert-info ((format "route=%S" route))
          (niwa-claude-code-context-test--acp request "g2" "in_progress")
          (let ((body (niwa-claude-code-context-restore request)))
            (should (eq route (plist-get (plist-get (niwa-engine-info request)
                                                    :niwa-claude-restoration-pending)
                                         :route)))
            (when (eq route 'hook)
              (niwa-claude-code-context-observe
               request (niwa-claude-code-context-test--hook-receipt body "native" "SessionStart"))))
          (niwa-claude-code-context-test--acp request "g2" "completed")
          (niwa-claude-code-context-observe request niwa-claude-code-context-test--boundary)
          (when (eq route 'continuation)
            (let ((content (niwa-claude-code-context-next-prompt request)))
              (should (= 1 (niwa-claude-code-context-test--count "RESTORED-4410" content)))
              (niwa-claude-code-context-observe
               request (niwa-claude-code-context-test--user-receipt content "native"))))
          (niwa-claude-code-context-test--settled request "RESTORED-4410")))))

  :doc "a stale continuation re-sends the whole rebuild set, including learned path instructions"
  (dolist (signal '(sdk acp))
    (niwa-engine-test--with-session
      (let ((config (file-name-concat root "AGENTS.md"))
            (file (file-name-concat root "sub" "AGENTS.md")))
        (insert "Question?\n\n")
        (make-directory (file-name-directory file))
        (write-region "PATH-9001" nil file nil 'silent)
        (setq-local niwa-context-components '(workspace-config))
        (write-region (niwa-claude-code-context-test--guidance "BEFORE-9001") nil config nil 'silent)
        (setf (niwa-session-workspace-instruction-hashes session) (list (cons (list "/root" file) nil))
              (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)
                                               :niwa-claude-history '(:id "native" :state ready)))
        (let ((content (niwa-claude-code-context-prompt request [((type . "text") (text . "hi"))])))
          (should (= 1 (niwa-claude-code-context-test--count "PATH-9001" content)))
          (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content "native")))
        (write-region (niwa-claude-code-context-test--guidance "AFTER-9001") nil config nil 'silent)
        (niwa-reminders-queue-turn-event buffer 'pending-events (concat "EVENT-9001 " (make-string 11000 ?e)))
        (ert-info ((format "signal=%S" signal))
          (should (eq 'continuation (progn (niwa-claude-code-context-prepare request)
                                           (plist-get (plist-get (niwa-engine-info request)
                                                                 :niwa-claude-context-pending)
                                                      :route))))
          (if (eq signal 'sdk)
              (niwa-claude-code-context-observe request niwa-claude-code-context-test--boundary)
            (niwa-claude-code-context-test--acp request "g3" "completed"))
          (let ((content (niwa-claude-code-context-next-prompt request)))
            (dolist (needle '("PATH-9001" "AFTER-9001" "STABLE-2763-01" "EVENT-9001"))
              (should (= 1 (niwa-claude-code-context-test--count needle content))))
            (niwa-claude-code-context-observe
             request (niwa-claude-code-context-test--user-receipt content "native")))
          (should (seq-some (lambda (entry) (and (consp (car entry)) (string-search "PATH-9001" (cdr entry))))
                            (niwa-context-delivery-native "native")))
          (niwa-claude-code-context-test--settled request "AFTER-9001")))))

  :doc "a second compaction before any delivery preparation still retires the restored state"
  (dolist (signal '(sdk acp hook))
    (niwa-claude-code-context-test--acknowledged "TWICE-7730"
      (ert-info ((format "signal=%S" signal))
        (cl-flet ((compact (id)
                    (pcase signal
                      ('sdk (niwa-claude-code-context-observe request niwa-claude-code-context-test--boundary))
                      ('acp (niwa-claude-code-context-test--acp request id "completed"))
                      ('hook nil))))
          (compact "first")
          (niwa-claude-code-context-observe
           request (niwa-claude-code-context-test--hook-receipt
                    (niwa-claude-code-context-restore request) "native" "SessionStart"))
          (should (plist-get (niwa-engine-info request) :niwa-claude-observations))
          (compact "second")
          (when (eq signal 'hook) (niwa-claude-code-context-restore request))
          (should (= 2 (plist-get (niwa-engine-info request) :niwa-claude-generation)))
          (unless (eq signal 'hook)
            (should-not (plist-get (niwa-engine-info request) :niwa-claude-observations))
            (should-not (niwa-context-delivery-native "native")))))))

  :doc "a tool boundary during an unsent restoration renders against it and rides the same prompt"
  (niwa-claude-code-context-test--acknowledged (concat "RESTORING-2081 " (make-string 11000 ?r))
    (let ((events 0))
      (niwa-claude-code-context-observe request niwa-claude-code-context-test--boundary)
      (niwa-claude-code-context-restore request)
      (should (eq 'continuation (plist-get (plist-get (niwa-engine-info request)
                                                      :niwa-claude-restoration-pending)
                                           :route)))
      (niwa-reminders-queue-turn-event buffer 'pending-events "EVENT-2081" (lambda () (cl-incf events)))
      (let ((body (niwa-claude-code-context-prepare request)))
        (should (zerop (niwa-claude-code-context-test--count "STABLE-2763-01" body)))
        (should (= 1 (niwa-claude-code-context-test--count "EVENT-2081" body))))
      (let ((content (niwa-claude-code-context-next-prompt request)))
        (dolist (needle '("RESTORING-2081" "STABLE-2763-01" "EVENT-2081"))
          (should (= 1 (niwa-claude-code-context-test--count needle content))))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--user-receipt content "native")))
      (should (= 1 events))
      (niwa-claude-code-context-test--settled request "RESTORING-2081")))

  :doc "a late receipt from an older generation never replaces the restored baseline"
  (niwa-claude-code-context-test--acknowledged "BEFORE-5520"
    (let ((events 0))
      (write-region (niwa-claude-code-context-test--guidance "AFTER-5520") nil config nil 'silent)
      (niwa-reminders-queue-turn-event buffer 'pending-events "EVENT-5520" (lambda () (cl-incf events)))
      (let ((late (niwa-claude-code-context-prepare request)))
        (should (string-search "Changes only" late))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--hook-receipt
                  (niwa-claude-code-context-restore request) "native" "SessionStart"))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--hook-receipt late "native")))
      (should (= 1 events))
      (should-not (rassq 'unknown (niwa-context-delivery-native "native")))
      (niwa-claude-code-context-test--settled request "AFTER-5520"))))

(niwa-deftest niwa-claude-code-context-hook-fits-p ()
  ,test
  (test)
  :doc "measures the hook limit in UTF-16 units, so emoji count twice"
  (should (niwa-claude-code-context-hook-fits-p (make-string 10000 ?x)))
  (should-not (niwa-claude-code-context-hook-fits-p (make-string 10001 ?x)))
  (should (niwa-claude-code-context-hook-fits-p (make-string 5000 #x1F600)))
  (should-not (niwa-claude-code-context-hook-fits-p (make-string 5001 #x1F600))))

(niwa-deftest niwa-claude-code-context-compacted (:quiet t)
  (dolist (signal '(acp sdk hook))
    (niwa-engine-test--with-session
      (let* ((config (file-name-concat root "AGENTS.md"))
             (line "AFTER-ROTATION-8821")
             (file (file-name-concat root "sub" "AGENTS.md"))
             (completed '((sessionUpdate . "compaction_update") (compactionId . "rotate")
                          (status . "completed") (summary . [((type . "text") (text . "Retained"))]))))
        (insert "Question?\n\n")
        (make-directory (file-name-directory file))
        (write-region "PATH-ROTATION-8821" nil file nil 'silent)
        (setq-local niwa-context-components '(workspace-config))
        (write-region (niwa-claude-code-context-test--guidance "BEFORE-ROTATION-8821") nil config nil 'silent)
        (setf (niwa-session-workspace-instruction-hashes session) (list (cons (list "/root" file) nil))
              (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)
                                               :niwa-claude-history '(:id "native" :state ready)))
        (let ((content (niwa-claude-code-context-prompt request [((type . "text") (text . "hi"))])))
          (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content "native")))
        (should (assq 'context-workspace-config (niwa-context-delivery-native "native")))
        (write-region (niwa-claude-code-context-test--guidance line) nil config nil 'silent)
        (ert-info ((format "signal=%S" signal))
          (pcase signal
            ('acp (niwa-acp-compaction-observe request "native" completed))
            ('sdk (niwa-claude-code-context-observe
                   request '((method . "_claude/sdkMessage")
                             (params (sessionId . "native") (message (type . "system") (subtype . "compact_boundary"))))))
            ('hook (niwa-claude-code-context-restore request)))
          (should-not (plist-get (niwa-engine-info request) :niwa-claude-observations))
          (should-not (niwa-context-delivery-native "native"))
          (unless (eq signal 'hook)
            (let ((body (niwa-claude-code-context-prepare request)))
              (should (string-search line body))
              (should (string-search "STABLE-2763-01" body))
              (should (string-search "PATH-ROTATION-8821" body))
              (should-not (niwa-context-delivery-native "native"))
              (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt body "native")))
            (when (eq signal 'acp) (niwa-acp-compaction-observe request "native" completed))
            (should (equal (niwa-context-delivery-native "native")
                           (plist-get (niwa-engine-info request) :niwa-claude-observations)))
            (should-not (niwa-claude-code-context-prepare request))))))))

(niwa-deftest niwa-claude-code-context-prepare (:quiet t)
  ,test
  (test)
  :doc "late pre-compaction receipts commit only events, leaving paths for full redelivery"
  (niwa-engine-test--with-session
    (setq-local niwa-context-components nil)
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)
                                          :niwa-claude-history '(:id "native" :state ready)))
    (let ((events 0) (paths 0))
      (niwa-reminders-queue-turn-event buffer 'pending-events "EVENT-7911" (lambda () (cl-incf events)))
      (niwa-reminders-queue-turn-event buffer '(workspace-instructions . "/lib/AGENTS.md")
                                       "PATH-7911" (lambda () (cl-incf paths)))
      (let* ((body (niwa-claude-code-context-prepare request))
             (receipt (niwa-claude-code-context-test--hook-receipt body "native")))
        (should (string-search "EVENT-7911" body))
        (should (string-search "PATH-7911" body))
        (niwa-claude-code-context-observe
         request '((method . "_claude/sdkMessage")
                   (params (sessionId . "native") (message (type . "system") (subtype . "compact_boundary")))))
        (niwa-claude-code-context-observe request receipt)
        (niwa-claude-code-context-observe request receipt)
        (should (= 1 events))
        (should (zerop paths))
        (should-not (niwa-context-delivery-native "native"))
        (should-not (plist-get (niwa-engine-info request) :niwa-claude-observations)))
      (let ((body (niwa-claude-code-context-prepare request)))
        (should-not (string-search "EVENT-7911" body))
        (should (string-search "PATH-7911" body))
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt body "native"))
        (should (= 1 paths))
        (should (= 1 events)))))

  :doc "hook guidance uses the same broad-to-narrow order as a fresh snapshot"
  (niwa-engine-test--with-session
    (setq-local niwa-context-components '(environment))
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-reminders-queue-turn-event buffer '(workspace-instructions . "/lib/sub/AGENTS.md") "DEEP-3732")
    (niwa-reminders-queue-turn-event buffer '(workspace-instructions . "/lib/AGENTS.md") "BROAD-3732")
    (let ((body (niwa-claude-code-context-prepare request)))
      (should (< (string-search "## Environment" body) (string-search "BROAD-3732" body)
                 (string-search "DEEP-3732" body)))))

  :doc "a native receipt consumes captured reports but preserves later waking mail"
  (niwa-engine-test--with-session
    (insert "Question?\n\n")
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (niwa-claude-code-context-system request "sys")
    (let* ((first (list :type 'MAIL :sender "/root/reader" :recipient "/root"
                        :payload "FIRST-REPORT-7192" :wake t :timestamp (current-time)))
           (later (list :type 'RESULT :sender "/root/reader" :recipient "/root"
                        :outcome 'completed :payload "LATER-RESULT-8821"
                        :wake t :timestamp (current-time))))
      (niwa-agent-control--enqueue session "/root" first)
      (let ((body (niwa-claude-code-context-prepare request)))
        (should (string-search "FIRST-REPORT-7192" body))
        (niwa-agent-control--enqueue session "/root" later)
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--hook-receipt body))
        (should (equal (list later) (niwa-agent-control-context-mailbox session)))
        (should (niwa-agent-control-wake-pending-p session))
        ;; A duplicate receipt cannot acknowledge the later report.
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--hook-receipt body)))
      (should (string-search "FIRST-REPORT-7192" (buffer-string)))
      (should-not (string-search "LATER-RESULT-8821" (buffer-string)))
      (let ((body (niwa-claude-code-context-prepare request)))
        (should (string-search "LATER-RESULT-8821" body))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--hook-receipt body)))
      (should (string-search "LATER-RESULT-8821" (buffer-string)))
      (should-not (niwa-agent-control-wake-pending-p session))))

  :doc "native redelivery skips a received durable ID but keeps distinct equal mail"
  (niwa-engine-test--with-session
    (insert "Question?\n\n")
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (niwa-claude-code-context-system request "sys")
    (niwa-agent-control-send-message session "/root" "SAME-REPORT")
    (let ((durable (copy-tree (niwa-session-messages session))))
      (let ((body (niwa-claude-code-context-prepare request)))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--hook-receipt body)))
      (setf (niwa-session-messages session) durable)
      (niwa-agent-control-send-message session "/root" "SAME-REPORT")
      (let ((body (niwa-claude-code-context-prepare request)))
        (should (= 1 (length (niwa-session-messages session))))
        (should (string-search "SAME-REPORT" body))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--hook-receipt body)))
      (should-not (niwa-session-messages session))
      (let ((receipts (niwa-transcript-audit-records (buffer-string) 'mailbox-receipt)))
        (should (= 2 (length receipts)))
        (should-not (equal (plist-get (car receipts) :id)
                           (plist-get (cadr receipts) :id))))))

  :doc "a whole message beyond the hook limit takes the continuation route"
  (niwa-engine-test--with-session
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-claude-code-context-system request "sys")
    (niwa-agent-control--enqueue
     session "/root"
     (list :type 'RESULT :sender "/root/reader" :recipient "/root"
           :outcome 'completed :payload (make-string 15000 ?r) :timestamp (current-time)))
    (let ((body (niwa-claude-code-context-prepare request)))
      (should (string-search (make-string 15000 ?r) body))
      (should (eq 'continuation (plist-get (plist-get (niwa-engine-info request)
                                                     :niwa-claude-context-pending)
                                          :route)))
      (should-error (niwa-claude-code-context-check request)))
    (should (= 1 (length (niwa-agent-control-context-mailbox session)))))

  :doc "a claimed message that grows past the hook limit takes the continuation route"
  (niwa-engine-test--with-session
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-claude-code-context-system request "sys")
    (niwa-agent-control-send-message session "/root" "ORIGINAL")
    (let ((expanded (make-string 15000 ?r)))
      (cl-letf (((symbol-function 'niwa-tools-mailbox-claim)
                 (lambda (_ message _owner) (plist-put message :payload expanded) nil)))
        (let ((body (niwa-claude-code-context-prepare request))
              (pending (plist-get (niwa-engine-info request) :niwa-claude-context-pending)))
          (should (eq 'continuation (plist-get pending :route)))
          (should (string-search expanded body))
          (should-not (string-search "ORIGINAL" body))))))

  :doc "a hook receipt records typed observations and mail without the wire marker"
  (niwa-engine-test--with-session
    (insert "Question?\n\n")
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (niwa-claude-code-context-system request "sys")
    (setf (niwa-engine-info request)
          (plist-put (niwa-engine-info request) :niwa-claude-observations nil))
    (niwa-agent-control-send-message session "/root" "MAIL-5521")
    (let ((body (niwa-claude-code-context-prepare request)))
      (should (string-prefix-p "<!-- niwa-delivery:" body))
      (should (eq 'hook (plist-get (plist-get (niwa-engine-info request)
                                             :niwa-claude-context-pending)
                                  :route)))
      ;; The hook receipt can trail the next boundary, which then defers.
      (should-not (niwa-claude-code-context-prepare request))
      (niwa-claude-code-context-observe
       request (niwa-claude-code-context-test--hook-receipt body)))
    (should-not (plist-get (niwa-engine-info request) :niwa-claude-context-pending))
    (should-not (niwa-agent-control-context-mailbox session))
    (should-not (string-search "niwa-delivery:" (buffer-string)))
    (should (string-search "MAIL-5521" (buffer-string)))
    (let ((types (mapcan (lambda (record)
                           (mapcar (lambda (item) (plist-get item :type)) (plist-get record :items)))
                         (niwa-transcript-audit-records (buffer-string)))))
      (should (memq 'context-environment types))))

  :doc "steering stops at a boundary and becomes user input only on its user echo"
  (niwa-engine-test--with-session
    (insert "Question?\n\n")
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (niwa-claude-code-context-system request "sys")
    (niwa-claude-code-context-test--steer session request "STEER-7731")
    (niwa-claude-code-context-test--steer session "another-request" "OTHER-STEER")
    (let ((body (niwa-claude-code-context-prepare request)))
      (should-not (string-search "STEER-7731" body))
      (should-not (string-search "OTHER-STEER" body))
      ;; Sending is not delivery: the entry stays queued and tools wait.
      (should (= 2 (length (niwa-session-pending-steering session))))
      (let ((entry (car (niwa-session-pending-steering session))))
        (should (plist-get entry :delivering))
        (should-error (niwa-pending-inputs--assert-removable session entry)
                      :type 'user-error))
      (should-error (niwa-claude-code-context-check request))
      (niwa-claude-code-context-observe
       request (niwa-claude-code-context-test--hook-receipt body))
      (should (= 2 (length (niwa-session-pending-steering session))))
      (should-not (string-search "STEER-7731" (buffer-string)))
      (let ((content (niwa-claude-code-context-next-prompt request)))
        (should (equal '((type . "text") (text . "STEER-7731")) (aref content (1- (length content)))))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--user-receipt content))))
    (should (equal '("OTHER-STEER")
                   (mapcar (lambda (entry) (plist-get entry :input))
                           (niwa-session-pending-steering session))))
    (should-not (niwa-claude-code-context-check request))
    (should (= 1 (how-many "STEER-7731" (point-min) (point-max)))))

  :doc "steering images stop at the batch and continue the turn as a prompt"
  (niwa-engine-test--with-session
    (let ((image '((type . "image") (mimeType . "image/png") (data . "UElYRUxT"))))
      (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
      (niwa-claude-code-context-system request "sys")
      (niwa-claude-code-context-test--steer session request "IMAGE-STEER-3108")
      (cl-letf (((symbol-function 'niwa-claude-code-context--images)
                 (lambda (contexts &optional _model) (and contexts (list image))))
                ((symbol-function 'niwa-mentions-expand-user-input)
                 (lambda (text &rest _)
                   (list :text text :media-contexts '(("board.png" "image/png"))))))
        (let* ((decision (niwa-claude-code--control
                          request '(:hook_event_name "PostToolBatch")))
               (pending (plist-get (niwa-engine-info request)
                                   :niwa-claude-context-pending)))
          ;; Neither authored text nor its image rides hook context.
          (should (eq :json-false (plist-get decision :continue)))
          (should (niwa-claude-code-context-hook-fits-p (plist-get pending :body)))
          (should (eq 'continuation (plist-get pending :route)))
          (should (equal (list image) (plist-get pending :images)))
          ;; A call attempted before the continuation is denied, not fed hook text.
          (should (equal "deny"
                         (plist-get (plist-get (niwa-claude-code--control
                                                request '(:hook_event_name "PreToolUse"))
                                               :hookSpecificOutput)
                                    :permissionDecision)))
          (let ((content (niwa-claude-code-context-next-prompt request)))
            (should (equal image (aref content (1- (length content)))))
            ;; Text alone does not deliver the image.
            (niwa-claude-code-context-observe
             request `((method . "_claude/sdkMessage")
                       (params (message (type . "user")
                                        (message (role . "user")
                                                 (content . ,(seq-remove
                                                              (lambda (part) (alist-get 'mimeType part))
                                                              content)))))))
            (should (= 1 (length (niwa-session-pending-steering session))))
            (niwa-claude-code-context-observe
             request `((method . "_claude/sdkMessage")
                       (params (message (type . "user")
                                        (message (role . "user")
                                                 (content . ,(niwa-claude-code-context-test--echo
                                                              content))))))))
          (should-not (niwa-session-pending-steering session))
          (should (= 1 (how-many "IMAGE-STEER-3108" (point-min) (point-max))))))))

  :doc "steering waits for outstanding hook mail and never consumes its receipt"
  (niwa-engine-test--with-session
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (niwa-claude-code-context-system request "sys")
    (niwa-agent-control-send-message session "/root" "PENDING-MAIL-6621")
    (let ((body (niwa-claude-code-context-prepare request)))
      (niwa-claude-code-context-test--steer session request "WAITING-STEER-6642")
      (should-not (niwa-claude-code-context-prepare request))
      (should-not (niwa-claude-code-context-next-prompt request))
      (should-not (plist-get (car (niwa-session-pending-steering session)) :delivering))
      (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt body))
      (should (= 1 (length (niwa-session-pending-steering session))))
      (let ((content (niwa-claude-code-context-next-prompt request)))
        (should (equal "WAITING-STEER-6642" (alist-get 'text (aref content (1- (length content))))))
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content))))
    (should-not (niwa-session-pending-steering session)))

  :doc "equal batches require their own complete user echo, not partial or tool output"
  (niwa-engine-test--with-session
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (niwa-claude-code-context-system request "sys")
    (dotimes (_ 2) (niwa-claude-code-context-test--steer session request "Stop original task"))
    (niwa-claude-code--control request '(:hook_event_name "PostToolBatch"))
    (let* ((content (niwa-claude-code-context-next-prompt request))
           (receipt (niwa-claude-code-context-test--user-receipt content)))
      (should (= 2 (length content)))
      (should (equal "Stop original task\n\nStop original task" (alist-get 'text (aref content 1))))
      (dotimes (_ 2) (niwa-claude-code-context-test--steer session request "Stop original task"))
      (dolist (part (append content nil))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--user-receipt (vector part))))
      (niwa-claude-code-context-observe
       request (niwa-claude-code-context-test--user-receipt
                (vector `((type . "tool_result") (tool_use_id . "forged") (content . ,content)))))
      (niwa-claude-code-context-observe
       request (niwa-claude-code-context-test--user-receipt
                (vconcat [((type . "tool_result") (tool_use_id . "mixed") (content . "done"))]
                         content)))
      (should (= 4 (length (niwa-session-pending-steering session))))
      (should-not (string-search "Stop original task" (buffer-string)))
      (dotimes (_ 2) (niwa-claude-code-context-observe request receipt))
      (should (= 2 (length (niwa-session-pending-steering session))))
      (should (= 2 (how-many "Stop original task" (point-min) (point-max))))
      (niwa-claude-code--control request '(:hook_event_name "PostToolBatch"))
      (let ((next (niwa-claude-code-context-next-prompt request)))
        (should-not (equal (aref content 0) (aref next 0)))
        (should (equal (aref content 1) (aref next 1)))
        (niwa-claude-code-context-observe request receipt)
        (should (= 2 (length (niwa-session-pending-steering session))))
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt next))))
    (should-not (niwa-session-pending-steering session))
    (should (= 4 (how-many "Stop original task" (point-min) (point-max)))))

  :doc "oversized mail stays typed before authored steering in the same prompt"
  (niwa-engine-test--with-session
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (niwa-claude-code-context-system request "sys")
    (let ((mail (concat "MAIL-CONTEXT-4427 " (make-string 11000 ?m))))
      (niwa-agent-control-send-message session "/root" mail)
      (niwa-claude-code-context-test--steer session request "AUTHORED-AFTER-MAIL-4451")
      (should (eq :json-false (plist-get (niwa-claude-code--control request '(:hook_event_name "PostToolBatch")) :continue)))
      (let* ((content (niwa-claude-code-context-next-prompt request))
             (body (alist-get 'text (aref content 0)))
             (authored (alist-get 'text (aref content 1))))
        (should (string-search "<agent-message" body))
        (should (string-search mail body))
        (should-not (string-search "AUTHORED-AFTER-MAIL-4451" body))
        (should (equal "AUTHORED-AFTER-MAIL-4451" authored))
        (should (niwa-agent-control-context-mailbox session))
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content)))
      (should-not (niwa-session-pending-steering session))
      (should-not (niwa-agent-control-context-mailbox session))))

  :doc "ordinary budget events use hooks unless authored steering needs a prompt"
  (dolist (steering '(nil t))
    (niwa-engine-test--with-session
      (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
      (niwa-claude-code-context-system request "sys")
      (let ((commits 0))
        (niwa-reminders-queue-turn-event buffer 'goal-budget "BUDGET-WRAP-UP-7321"
                                          (lambda () (cl-incf commits)))
        (when steering
          (niwa-claude-code-context-test--steer session request "USER-BUDGET-7332"))
        (let ((decision (niwa-claude-code--control request '(:hook_event_name "PostToolBatch"))))
          (should (eq steering (eq :json-false (plist-get decision :continue))))
          (should (= 0 commits))
          (if steering
              (let ((content (niwa-claude-code-context-next-prompt request)))
                (should (string-search "BUDGET-WRAP-UP-7321" (alist-get 'text (aref content 0))))
                (should (equal "USER-BUDGET-7332" (alist-get 'text (aref content 1))))
                (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content)))
            (let ((body (plist-get (plist-get decision :hookSpecificOutput) :additionalContext)))
              (should (string-search "BUDGET-WRAP-UP-7321" body))
              (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt body)))))
        (should (= 1 commits)))))

  :doc "cockpit pause or an unresolved interaction holds steering at both boundaries"
  (dolist (hold '(pause interaction))
    (niwa-engine-test--with-session
      (setf (niwa-engine-info request) (list :buffer buffer))
      (niwa-claude-code-context-system request "sys")
      ;; Establish the normal first-prompt receipt before testing a tool boundary.
      (let ((content (niwa-claude-code-context-prompt
                      request [((type . "text") (text . "hi"))])))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--user-receipt content)))
      (niwa-claude-code-context-test--steer session request "HELD-STEER")
      (let ((entry (car (niwa-session-pending-steering session))) view)
        (unwind-protect
            (progn
              (if (eq hold 'pause)
                  (niwa-session-set-pending-input-paused session t)
                (setq view (generate-new-buffer " *acp-held-interaction*"))
                (setq-local niwa--view-buffer view)
                (with-current-buffer view
                  (setq-local niwa-view--interaction-descriptors (make-hash-table :test #'equal))
                  (puthash 'ask '(:kind ask) niwa-view--interaction-descriptors)))
              (should-not (niwa-claude-code-context-prepare request))
              (should-not (niwa-claude-code-context-next-prompt request))
              (should (equal (list entry) (niwa-session-pending-steering session)))
              (should-not (plist-get entry :delivering)))
          (when (buffer-live-p view) (kill-buffer view)))))))

(niwa-deftest niwa-claude-code-context-next-prompt (:quiet t)
  ,test
  (test)
  :doc "steering left at a prompt's end continues the turn without the overflow preamble"
  (niwa-engine-test--with-session
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (niwa-claude-code-context-system request "sys")
    (niwa-claude-code-context-test--steer session request "LATE-STEER-2290")
    (let* ((content (niwa-claude-code-context-next-prompt request))
           (text (mapconcat (lambda (part) (alist-get 'text part)) content "\n")))
      (should (string-search "LATE-STEER-2290" text))
      (should-not (string-search "Continue the current task" text))
      (should (= 1 (length (niwa-session-pending-steering session))))
      (niwa-claude-code-context-observe
       request `((method . "_claude/sdkMessage")
                 (params (message (type . "user")
                                  (message (role . "user") (content . ,content)))))))
    (should-not (niwa-session-pending-steering session))
    (should (= 1 (how-many "LATE-STEER-2290" (point-min) (point-max)))))

  :doc "Retry input gains steering once Claude received it, never before"
  (niwa-engine-test--with-session
    (setf (niwa-engine-info request)
          (list :buffer buffer :position (point-max-marker)
                :niwa-retry-input [((type . "text") (text . "QUESTION"))]))
    (niwa-claude-code-context-system request "sys")
    (niwa-claude-code-context-test--steer session request "RETRY-STEER-5104")
    (let ((content (niwa-claude-code-context-next-prompt request))
          (texts (lambda () (mapcar (lambda (part) (alist-get 'text part))
                                    (plist-get (niwa-engine-info request) :niwa-retry-input)))))
      (should (equal '("QUESTION") (funcall texts)))
      (dotimes (_ 2)
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content)))
      (should (equal '("QUESTION" "RETRY-STEER-5104") (funcall texts)))))

  :doc "arrivals during expansion wait for a later snapshot and an explicit stop discards unsent content"
  (dolist (stop '(nil t))
    (niwa-engine-test--with-session
      (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
      (niwa-claude-code-context-system request "sys")
      (niwa-claude-code-context-test--steer session request "FIRST-SNAPSHOT-2186")
      (let ((expand (symbol-function 'niwa-tools-steering-expand)) queued)
        (cl-letf (((symbol-function 'niwa-tools-steering-expand)
                   (lambda (&rest args)
                     (prog1 (apply expand args)
                       (unless queued
                         (setq queued t)
                         (niwa-claude-code-context-test--steer session request "LATER-SNAPSHOT-2274")
                         (when stop
                           (setf (niwa-engine-info request)
                                 (plist-put (niwa-engine-info request) :niwa-end-turn 'user))))))))
          (let ((content (niwa-claude-code-context-next-prompt request)))
            (if stop
                (progn
                  (should-not content)
                  (should-not (plist-get (niwa-engine-info request) :niwa-claude-context-pending))
                  (should (= 2 (length (niwa-session-pending-steering session)))))
              (should (equal "FIRST-SNAPSHOT-2186" (alist-get 'text (aref content (1- (length content))))))
              (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content))
              (should (equal '("LATER-SNAPSHOT-2274")
                             (mapcar (lambda (entry) (plist-get entry :input))
                                     (niwa-session-pending-steering session))))))))))

  :doc "nothing continues a turn that already ends or has no steering"
  (niwa-engine-test--with-session
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-claude-code-context-system request "sys")
    (should-not (niwa-claude-code-context-next-prompt request))
    (niwa-claude-code-context-test--steer session request "ENDING-STEER")
    (setf (niwa-engine-info request)
          (plist-put (niwa-engine-info request) :niwa-end-turn 'user))
    (should-not (niwa-claude-code-context-next-prompt request))
    (should (= 1 (length (niwa-session-pending-steering session))))))

(niwa-deftest niwa-claude-code-context--prompt-parts ()
  ,test
  (test)
  :doc "keeps authored text and images after typed context without a preamble"
  (let ((image '((type . "image") (mimeType . "image/png") (data . "QUJD"))))
    (should (equal (list '((type . "text") (text . "CONTEXT"))
                        '((type . "text") (text . "Stop and do something else")) image)
                   (niwa-claude-code-context--prompt-parts
                    (list :body "CONTEXT" :steering-text "Stop and do something else" :images (list image)))))
    (should (equal '(((type . "text") (text . "CONTEXT")))
                   (niwa-claude-code-context--prompt-parts '(:body "CONTEXT"))))
    (should-not (niwa-claude-code-context--prompt-parts nil))))

(niwa-deftest niwa-claude-code-context--echoed-images ()
  ,test
  (test)
  :doc "keeps base64 image parts whatever their bytes or image MIME type"
  (let ((png '((type . "image") (mimeType . "image/png") (data . "QUJD")))
        (jpeg '((type . "image") (mimeType . "image/jpeg") (data . "QUI="))))
    (should (= 2 (length (niwa-claude-code-context--echoed-images
                          (niwa-claude-code-context-test--echo
                           (list '((type . "text") (text . "t")) png jpeg))))))
    (should-not (niwa-claude-code-context--echoed-images
                 (niwa-claude-code-context-test--echo
                  (list '((type . "image") (mimeType . "image/png") (data . ""))
                        '((type . "image") (mimeType . "text/plain") (data . "QUJD"))))))
    (should-not (niwa-claude-code-context--echoed-images
                 '(((type . "image") (source (type . "url") (url . "x"))))))))

(niwa-deftest niwa-claude-code-context--input-received-p ()
  ,test
  (test)
  :doc "an exact echo of repaired wire text can release pending context"
  (let* ((raw (decode-coding-string (unibyte-string #o200 #o231) 'utf-8-unix))
         (content `[((type . "text") (text . ,raw))])
         (echo (json-parse-string (acp--serialize-json content) :object-type 'alist)))
    (should (equal raw (alist-get 'text (aref content 0))))
    (should (niwa-claude-code-context--input-received-p
             content `((type . "user") (message (role . "user") (content . ,echo))))))
  :doc "accepts an image Claude Code resized and re-encoded before echoing"
  (let* ((text '((type . "text") (text . "look")))
         (sent '((type . "image") (mimeType . "image/png") (data . "T1JJRw==")))
         (resized '((type . "image") (mimeType . "image/jpeg") (data . "U01BTEw=")))
         (content (vector text sent)))
    (cl-flet ((received (parts)
                (niwa-claude-code-context--input-received-p
                 content `((type . "user")
                           (message (role . "user")
                                    (content . ,(niwa-claude-code-context-test--echo
                                                 parts)))))))
      (should (received (list text sent)))
      (should (received (list text resized)))
      ;; Text alone does not establish image delivery.
      (should-not (received (list text)))
      (should-not (received (list text sent resized)))
      (should-not (received (list '((type . "text") (text . "loo")) sent)))))

  :doc "accepts text Claude Code split at a leading reminder, as for an inline skill"
  (let* ((reminder "<system-reminder>\nattached skill\n</system-reminder>\n\n")
         (content (vector `((type . "text") (text . ,(concat reminder "Skill body")))
                          '((type . "text") (text . "BATCH")))))
    (cl-flet ((received (&rest texts)
                (niwa-claude-code-context--input-received-p
                 content `((type . "user")
                           (message (role . "user")
                                    (content . ,(mapcar (lambda (text) `((type . "text") (text . ,text)))
                                                        texts)))))))
      (should (received (concat reminder "Skill body") "BATCH"))
      (should (received reminder "Skill body" "BATCH"))
      ;; Parts must be consecutive, complete and in order.
      (should-not (received "BATCH" reminder "Skill body"))
      (should-not (received reminder "BATCH" "Skill body"))
      (should-not (received reminder "Skill bod" "BATCH"))
      (should-not (received "Skill body" reminder "BATCH")))))

(niwa-deftest niwa-claude-code-context-prompt (:quiet t)
  ,test
  (test)
  :doc "quoting a trailing reminder cannot acknowledge its missing SDK echo"
  (niwa-engine-test--with-session
    (setq-local niwa-context-components '(environment))
    (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
    (let* ((body "PLAN-2627")
           (quoted (concat (niwa-reminders-format-block body) "\n"))
           (commits 0))
      (should (niwa-reminders-queue-turn-event buffer 'plan-mode body (lambda () (cl-incf commits))))
      (let ((content (niwa-claude-code-context-prompt request (vector `((type . "text") (text . ,quoted))))))
        (should (= 3 (length content)))
        (should (equal (aref content 1) (aref content 2)))
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt (substring content 0 2)))
        (should (zerop commits))
        (should-error (niwa-claude-code-context-check request))
        (should-not (niwa-transcript-audit-buffer-spans 'injected-reminders))
        (dotimes (_ 2)
          (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content)))
        (should (= 1 commits))
        (should (= 1 (length (niwa-transcript-audit-buffer-spans 'injected-reminders)))))))

  :doc "isolated guidance and its acknowledgement belong to the item or question, never the room"
  (niwa-engine-test--with-session
    (let* ((file (file-name-concat root "AGENTS.md"))
           (room (list (cons (list "/root" file) "room-hash"))))
      (setq-local niwa-context-components nil)
      (write-region "ITEM-PATH-9225" nil file nil 'silent)
      (setf (niwa-session-workspace-instruction-hashes session) room)
      (pcase-dolist (`(,isolated ,recipient)
                     '(((:shared (:itemId "board" :questionId "q1")) "shared:board")
                       ((:questionId "q2") "question:q2")))
        (let ((key (list recipient file)))
          (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)
                                                :niwa-native-isolated isolated)
                (niwa-request-workspace-instruction-hashes request) (list (cons key nil)))
          (let ((content (niwa-claude-code-context-prompt request [((type . "text") (text . "Question"))])))
            (should (string-search "ITEM-PATH-9225" (alist-get 'text (aref content 0))))
            (should-not (cdr (assoc key (niwa-request-workspace-instruction-hashes request))))
            (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content))
            (should (equal (secure-hash 'sha256 "ITEM-PATH-9225")
                           (cdr (assoc key (niwa-request-workspace-instruction-hashes request)))))
            (should (equal "room-hash" (cdar (niwa-session-workspace-instruction-hashes session)))))))))

  :doc "workspace and path instructions agree with native receipts and gptel reminders"
  (niwa-engine-test--with-session
    (let* ((file (file-name-concat root "AGENTS.md"))
           (key (list "/root" file))
           (raw (concat "-*- coding: utf-8 -*-\nrule" (unibyte-string #o200 #o231)))
           (clean "-*- coding: utf-8 -*-\nrule\ufffd\ufffd"))
      (setq-local niwa-context-components '(workspace-config))
      (let ((coding-system-for-write 'no-conversion)) (write-region raw nil file nil 'silent))
      (setf (niwa-session-workspace-instruction-hashes session) (list (cons key nil))
            (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
      (let* ((body (plist-get (niwa-system--workspace-config-observation
                               (niwa-session-workspace session) root) :body))
             (messages (niwa-history-reminder-messages (gptel--make-openai) (list (list :body body))))
             (content (niwa-claude-code-context-prompt request [((type . "text") (text . "Task"))]))
             (echo (json-parse-string (acp--serialize-json content) :object-type 'alist)))
        (should (string-search clean body))
        (should (gptel--json-encode (vconcat messages)))
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt echo))
        (should-not (niwa-claude-code-context-check request))
        (should (equal (secure-hash 'sha256 clean) (cdr (assoc key (niwa-session-workspace-instruction-hashes session))))))))

  :doc "a fresh path snapshot supersedes queued guidance; only the full echo commits mail and paths"
  (niwa-engine-test--with-session
    (let* ((dir (file-name-concat root "sub"))
           (file (file-name-concat dir "AGENTS.md"))
           (key (list "/root" file))
           (mail (list :type 'MAIL :sender "/root/reader" :recipient "/root"
                       :payload "REPORT-2627" :timestamp (current-time))))
      (make-directory dir)
      (write-region "CURRENT-2627" nil file nil 'silent)
      (setf (niwa-session-workspace-instruction-hashes session) (list (cons key nil))
            (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
      (niwa-claude-code-context-system request "sys")
      (niwa-agent-control--enqueue session "/root" mail)
      (should (niwa-reminders-queue-turn-event buffer (cons 'workspace-instructions file) "QUEUED-2627"))
      (let* ((content (niwa-claude-code-context-prompt request [((type . "text") (text . "Task"))]))
             (wire (mapconcat (lambda (part) (alist-get 'text part)) content "\n")))
        (should-not (string-search "QUEUED-2627" wire))
        (should (< (string-search "CURRENT-2627" wire) (string-search "Task" wire)
                   (string-search "REPORT-2627" wire)))
        (dolist (partial (list (substring content 1) (substring content 0 -1)))
          (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt partial))
          (should (niwa-agent-control-context-mailbox session))
          (should-not (cdr (assoc key (niwa-session-workspace-instruction-hashes session)))))
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--user-receipt content))
        (should-not (niwa-agent-control-context-mailbox session))
        (should (equal (secure-hash 'sha256 "CURRENT-2627")
                       (cdr (assoc key (niwa-session-workspace-instruction-hashes session))))))))

  :doc "Only acknowledged native history suppresses unchanged Agent choices"
  (niwa-engine-test--with-claude-session
    (setq-local niwa-context-components '(tools)
                niwa-model-tiers '((quick))
                gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "agent-start"))))
    (niwa-agents-set-specs '(("checker" :description "Validate outputs")))
    (cl-flet ((send (id)
                (let ((history (list :id id :state 'ready)))
                  (setf (niwa-engine-info request)
                        (list :buffer buffer :position (point-max-marker) :tools gptel-tools
                              :niwa-claude-history history))
                  (niwa-claude-code-context-system request "sys" nil id)
                  (let* ((content (niwa-claude-code-context-prompt
                                   request (vector '((type . "text") (text . "hi"))) history))
                         (text (mapconcat (lambda (part) (alist-get 'text part)) content "\n")))
                    (niwa-claude-code-context-observe
                     request (niwa-claude-code-context-test--user-receipt content id))
                    text))))
      (let* ((first (send "native"))
             (context (list :buffer buffer :engine request :session session))
             (page (cdar (niwa-tools-resource-entries context "agent-start"))))
        (should (string-search "Validate outputs" first))
        (should (string-search "quick: Claude Code:sonnet" first))
        (should (string-search (substring page (should (string-search "Omit role" page))) first)))
      (should-not (string-search "Agent Choices" (send "native")))
      (niwa-agents-set-specs '(("checker" :description "Inspect files")))
      (should (string-search "Inspect files" (send "native")))
      (niwa-agents-set-specs nil)
      (should (string-search "Named roles: none" (send "native")))
      (setq-local niwa-model-tiers nil)
      (should (string-search "Tiers: none" (send "native")))
      (should-not (string-search "Agent Choices" (send "native")))
      (should (string-search "general-purpose" (send "new-conversation")))
      (should (string-search "Named roles: none" (niwa-claude-code-context-restore request)))))

  :doc "a retained child's wake mail follows its prompt and waits for exact ACP receipt"
  (niwa-engine-test--with-claude-session
    (let* ((history '(:id "retained-child" :state ready))
           (configuration (niwa-agent-configuration--create
                           :agent (niwa-agent--create
                                   :name "default" :description "Mail test" :frozen-p t)
                           :request-locals (niwa-agent-exec-request-snapshot
                                            (list :backend gptel-backend :model gptel-model))))
           (owner (niwa-agent-invocation--create
                   :path "/root/work" :parent-session session :buffer buffer
                   :agent (niwa-agent-configuration-agent configuration)
                   :agent-id "wake-agent" :frozen-configuration configuration
                   :runtime-context (list :buffer buffer :niwa-claude-history history)))
           (record (niwa-agent-record--create
                    :id "wake-agent" :role "default" :configuration configuration
                    :conversation-location "agents/wake.chat.org"
                    :path "/root/work" :parent-path "/root"
                    :activity 'running :invocation owner))
           (wake niwa-agent-control--wake-prompt))
      (setf (niwa-session-agent-registry session) (list (cons "/root/work" record)))
      (niwa-agent-control-send-message session "/root/work" "ACP-FIRST-MAIL")
      (niwa-agent-control-send-message session "/root/work" "ACP-SECOND-MAIL")
      (let* ((content (niwa-claude-code-context-prompt
                       owner (vector `((type . "text") (text . ,wake))) history))
             (text (mapconcat (lambda (part) (alist-get 'text part)) content "\n")))
        (should (< (string-search wake text) (string-search "ACP-FIRST-MAIL" text)))
        (should (< (string-search "ACP-FIRST-MAIL" text)
                   (string-search "ACP-SECOND-MAIL" text)))
        (should (= 2 (length (niwa-agent-record-mailbox record))))
        (should (eq history (plist-get (niwa-engine-info owner) :niwa-claude-history)))
        (let ((receipt (niwa-claude-code-context-test--user-receipt content "retained-child")))
          (niwa-claude-code-context-observe owner receipt)
          (niwa-claude-code-context-observe owner receipt))
        (should-not (niwa-agent-record-mailbox record))
        (should (= 2 (length (niwa-transcript-audit-buffer-spans 'mailbox-receipt)))))))

  :doc "path patches need native proof; a matching session hash alone is not a receipt"
  (niwa-engine-test--with-session
    (let* ((dir (file-name-concat root "sub"))
           (file (file-name-concat dir "AGENTS.md"))
           (key (cons 'workspace-instructions file))
           (initial (niwa-claude-code-context-test--guidance "SUBDIR-INSTRUCTIONS-8812")))
      (setq-local niwa-context-components '(environment))
      (make-directory dir t)
      (write-region initial nil file nil 'silent)
      (cl-labels ((send (id)
                    (let ((history (list :id id :state 'ready)))
                      (setf (niwa-engine-info request)
                            (list :buffer buffer :position (point-max-marker) :niwa-claude-history history))
                      (niwa-claude-code-context-system request "sys" nil id)
                      (niwa-claude-code-context-prompt request [((type . "text") (text . "hi"))] history)))
                  (accept (content)
                    (niwa-claude-code-context-observe
                     request (niwa-claude-code-context-test--user-receipt content "native")))
                  (current ()
                    (plist-get (car (plist-get (niwa-tool-fs-read-workspace-context session "/root") :entries)) :body))
                  (effective ()
                    (cdr (assoc key (plist-get (niwa-engine-info request) :niwa-claude-observations)))))
        (accept (send "native"))
        (should (assq 'context-environment (niwa-context-delivery-native "native")))
        (setf (niwa-session-workspace-instruction-hashes session)
              (list (cons (list "/root" file) (secure-hash 'sha256 initial))))
        (let ((first (send "native")))
          (should (string-search "SUBDIR-INSTRUCTIONS-8812" (json-serialize first)))
          (should-not (effective))
          (accept first)
          (should (equal (current) (effective))))
        (should (= 1 (length (send "native"))))
        (dolist (line '("SUBDIR-CHANGED-4410" "SUBDIR-INSTRUCTIONS-8812"))
          (write-region (niwa-claude-code-context-test--guidance line) nil file nil 'silent)
          (let* ((content (send "native")) (wire (json-serialize content)))
            (should (string-search line wire))
            (should-not (string-search "STABLE-2763-01" wire))
            (should-not (equal (current) (effective)))
            (accept content)
            (should (equal (current) (effective)))
            (should (equal (current) (cdr (assoc key (niwa-context-delivery-native "native")))))))
        (should (string-search "STABLE-2763-01" (json-serialize (send "another")))))))

  :doc "a late hook advances effective state only for its own ID and exact event"
  (niwa-engine-test--with-session
    (let* ((config (file-name-concat root "AGENTS.md"))
           (line "SECOND-2763")
           (history '(:id "one" :state ready)))
      (setq-local niwa-context-components '(workspace-config))
      (write-region (niwa-claude-code-context-test--guidance "FIRST-2763") nil config nil 'silent)
      (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)
                                            :niwa-claude-history history))
      (cl-labels ((effective () (plist-get (niwa-engine-info request) :niwa-claude-observations))
                  (echo (id text)
                    (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt text id))))
        (let ((first (niwa-claude-code-context-prepare request)))
          (echo "one" first)
          (should (equal (niwa-claude-code-context--observations request) (effective))))
        (write-region (niwa-claude-code-context-test--guidance line) nil config nil 'silent)
        (niwa-reminders-queue-turn-event buffer 'pending-events "EVENT-2763")
        (let ((before (copy-tree (effective))) (body (niwa-claude-code-context-prepare request)))
          (should (string-search "EVENT-2763" body))
          (should (string-search line body))
          (should-not (string-search "STABLE-2763-01" body))
          (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt body))
          (echo "two" body)
          (echo "one" (concat body "wrong"))
          (should (equal before (effective)))
          (should-error (niwa-claude-code-context-check request))
          (echo "one" body)
          (should (equal (niwa-claude-code-context--observations request) (effective)))
          (should-not (niwa-claude-code-context-prepare request))
          (should (string-search "STABLE-2763-01" (niwa-claude-code-context-restore request)))))))

  :doc "selected user context is sent once per native conversation until it changes"
  (niwa-engine-test--with-session
    (let ((history '(:id "native-1" :state ready))
          (count 0))
      (dolist (step '(("SELECTED-3391" t) ("SELECTED-3391" nil) ("SELECTED-4402" t)
                      (new "SELECTED-4402" t) (restore "SELECTED-4402" t)))
        (let* ((new (eq 'new (car step)))
               (restore (eq 'restore (car step)))
               (step (if (symbolp (car step)) (cdr step) step))
               (owner-history (if new '(:state ready) history)))
          (setf (niwa-engine-info request)
                (list :buffer buffer :position (point-max-marker) :niwa-claude-history history))
          (niwa-claude-code-context-system request "sys" (list :mode 'user :text (car step)))
          (when restore
            (setf (niwa-engine-info request)
                  (plist-put (niwa-engine-info request) :niwa-claude-restoration-pending nil))
            (niwa-claude-code-context-restore request)
            (setf (niwa-engine-info request)
                  (plist-put (niwa-engine-info request) :niwa-claude-restoration-pending nil)))
          (let* ((content (niwa-claude-code-context-prompt
                           request (vector '((type . "text") (text . "hi"))) owner-history))
                 (text (mapconcat (lambda (part) (or (alist-get 'text part) "")) content "\n")))
            (cl-incf count)
            (ert-info ((format "step %d" count))
              (should (eq (cadr step) (and (string-search (car step) text) t))))
            ;; The exact user echo commits the dedup mark.
            (when (plist-get (niwa-engine-info request) :niwa-claude-input-pending)
              (niwa-claude-code-context-observe
               request (niwa-claude-code-context-test--user-receipt content "native-1")))))))))

;;; Model-directed meter

(defun niwa-claude-code-context-test--sample (id input read output &optional kind model)
  "Return SDK sample ID with INPUT, cache READ and OUTPUT counts for MODEL.
If KIND is non-nil, return that system notification instead."
  (if kind
      `((method . "_claude/sdkMessage")
        (params . ((message . ((type . "system") (subtype . ,kind))))))
    `((method . "_claude/sdkMessage")
      (params . ((sessionId . "native")
                 (message . ((type . "assistant")
                            (message . ((id . ,id) (model . ,(or model "sonnet"))
                                        (usage . ((input_tokens . ,input)
                                                  (cache_creation_input_tokens . 0)
                                                  (cache_read_input_tokens . ,read)
                                                  (output_tokens . ,output))))))))))))

(defun niwa-claude-code-context-test--meter-turn (request &rest notifications)
  "Observe NOTIFICATIONS for REQUEST, then return the next boundary body or nil."
  (dolist (notification notifications)
    (niwa-claude-code-usage-observe request notification))
  (niwa-claude-code-context-prepare request))

(defmacro niwa-claude-code-context-test--with-meter (mode &rest body)
  "Run BODY in a session whose native observations were already delivered.
MODE is the buffer's `niwa-compaction'."
  (declare (indent 1))
  `(niwa-engine-test--with-session
     (insert "Question?\n\n")
     (setq-local niwa-compaction ,mode niwa-user-dir root
                 process-environment (copy-sequence process-environment))
     (setenv "CLAUDE_CODE_DISABLE_1M_CONTEXT" nil)
     (setenv "ANTHROPIC_DEFAULT_SONNET_MODEL" nil)
     (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
     (niwa-claude-code-context-system request "sys")
     (let ((body (niwa-claude-code-context-prepare request)))
       (when body
         (niwa-claude-code-context-observe
          request (niwa-claude-code-context-test--hook-receipt body))))
     (let ((niwa-claude-code-usage--windows (make-hash-table :test #'equal))
           (niwa-meter-pricing--table (niwa-test-model-windows)))
       ,@body)))

(niwa-deftest niwa-claude-code-context-meter (:quiet t)
  ,test
  (test)

  :doc "only the opt-in root meters; the native default delivers nothing extra"
  (dolist (mode '(legacy nil t))
    (niwa-claude-code-context-test--with-meter mode
      (niwa-claude-code-usage-observe
       request (niwa-claude-code-context-test--sample "m1" 10 30 5))
      (let ((body (niwa-claude-code-context-prepare request)))
        (ert-info ((format "mode=%S" mode))
          (should (eq (eq mode t) (and body (string-search "[harness] turn 1" body) t)))
          (unless (eq mode t) (should-not body))))))

  :doc "measured line waits for the hook receipt and is delivered once per sample"
  (niwa-claude-code-context-test--with-meter t
    (niwa-claude-code-usage-observe
     request '((method . "session/update")
               (params . ((update . ((sessionUpdate . "usage_update")
                                     (size . 1000000) (used . 99999999)))))))
    (let ((body (niwa-claude-code-context-test--meter-turn
                 request (niwa-claude-code-context-test--sample "m1" 10 30 5)
                 '((method . "_niwa/compactPolicy")
                   (params . ((sessionId . "native") (id . "m1") (model . "sonnet")
                              (enabled . t) (sampled . t) (ahead . nil) (buffers . [33000])
                              (raw . 400000) (threshold . 367000)))))))
      (should (string-search "[harness] turn 1 | context 40 / 367,000 tokens" body))
      (should (eq 'hook (plist-get (plist-get (niwa-engine-info request)
                                              :niwa-claude-context-pending)
                                   :route)))
      ;; Submission is not delivery: the reading survives an unacknowledged batch.
      (should-not (niwa-claude-code-context-prepare request))
      (should (niwa-claude-code-usage-meter-reading request))
      (niwa-claude-code-context-observe
       request (niwa-claude-code-context-test--hook-receipt body))
      (should-not (niwa-claude-code-usage-meter-reading request))
      (should (= 1 (niwa-engine-test--count-evidence "\\[harness\\] turn 1")))
      ;; A duplicate receipt and a boundary without a new sample add nothing.
      (niwa-claude-code-context-observe
       request (niwa-claude-code-context-test--hook-receipt body))
      (should-not (niwa-claude-code-context-prepare request))
      (should (= 1 (niwa-engine-test--count-evidence "\\[harness\\] turn 1"))))
    (let ((body (niwa-claude-code-context-test--meter-turn
                 request (niwa-claude-code-context-test--sample "m2" 12 40 7))))
      (should (string-search "[harness] turn 2 | context 52 / 367,000 tokens (77% cached)" body))
      (should (string-search "total in 92 (cached 70) out 12" body))
      (niwa-claude-code-context-observe
       request (niwa-claude-code-context-test--hook-receipt body))))

  :doc "a late receipt acknowledges only its own sample, not the next reading"
  (niwa-claude-code-context-test--with-meter t
    (let ((first (niwa-claude-code-context-test--meter-turn
                  request (niwa-claude-code-context-test--sample "m1" 10 30 5))))
      (should (string-search "[harness] turn 1" first))
      (should-not (niwa-claude-code-context-test--meter-turn
                   request (niwa-claude-code-context-test--sample "m2" 12 40 7)))
      (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt first))
      (let ((second (niwa-claude-code-context-prepare request)))
        (should (string-search "[harness] turn 2 | context 52 / 967,000 tokens" second))
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt first))
        (should (equal 2 (car (niwa-claude-code-usage-meter-reading request))))
        (should-not (niwa-claude-code-context-prepare request))
        (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt second))
        (should-not (niwa-claude-code-usage-meter-reading request))
        (should (= 1 (niwa-engine-test--count-evidence "\\[harness\\] turn 2"))))))

  :doc "retained-agent recovery measures the next turn against the acknowledged model"
  (niwa-claude-code-context-test--with-meter t
    (let* ((frozen (niwa-agent-configuration--create
                    :context-editing-p t :request-locals '((gptel-model . claude-sonnet-5))))
           (child (niwa-agent-invocation--create :frozen-configuration frozen :buffer buffer)))
      (setq-local niwa--agent-invocation child)
      (setf (niwa-engine-info child)
            (list :model 'claude-sonnet-5 :buffer buffer :niwa-native-eval t :niwa-request request))
      (niwa-claude-code-usage-observe
       child (niwa-claude-code-context-test--sample "m1" 10 30 5 nil "claude-sonnet-5"))
      (niwa-agent-exec-acknowledge-provider child 'claude-sonnet-4-6 nil)
      (should (= 167000 (plist-get (cdr (niwa-claude-code-usage-meter-reading child t)) :window)))
      (niwa-claude-code-usage-observe
       child (niwa-claude-code-context-test--sample "m2" 10 30 5 nil "claude-sonnet-4-6"))
      (niwa-agent-exec-acknowledge-provider child 'claude-sonnet-5 nil)
      (should (= 967000 (plist-get (cdr (niwa-claude-code-usage-meter-reading child t)) :window)))))

  :doc "a pinned alias switching to [1m] keeps the selector for the catalog and cache"
  (niwa-claude-code-context-test--with-meter t
    (setenv "ANTHROPIC_DEFAULT_SONNET_MODEL" "claude-sonnet-4-6")
    (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :model 'sonnet))
    (niwa-claude-code-usage-observe
     request (niwa-claude-code-context-test--sample "m1" 10 30 5 nil "claude-sonnet-4-6"))
    (should (= 167000 (plist-get (niwa-claude-code-usage-meter-snapshot) :window)))
    (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :model "sonnet[1m]"))
    (should (string-search "context 40 / 967,000 tokens"
                           (json-serialize (niwa-claude-code-context-prompt request [])))))

  :doc "an incoming pinned alias uses its exact SDK model's validated window"
  (niwa-claude-code-context-test--with-meter t
    (niwa-claude-code-usage-observe
     request (niwa-claude-code-context-test--sample "m1" 10 30 5 nil "claude-sonnet-5"))
    (niwa-claude-code-usage--window "claude-sonnet-4-6" 367000)
    (setenv "ANTHROPIC_DEFAULT_SONNET_MODEL" "claude-sonnet-4-6")
    (setf (niwa-engine-info request)
          (plist-put (niwa-engine-info request) :model (niwa-claude-code--model "sonnet")))
    (should (string-search "context 40 / 367,000 tokens"
                           (json-serialize (niwa-claude-code-context-prompt request [])))))

  :doc "the recovered model wins over the requested model on the incoming prompt"
  (niwa-claude-code-context-test--with-meter t
    (niwa-claude-code-usage-observe
     request (niwa-claude-code-context-test--sample "m1" 10 30 5 nil "claude-sonnet-5"))
    (setf (niwa-engine-info request)
          (append (niwa-engine-info request)
                  '(:model claude-sonnet-5 :niwa-acknowledged-model "claude-sonnet-4-6")))
    (should (string-search "context 40 / 167,000 tokens"
                           (json-serialize (niwa-claude-code-context-prompt request [])))))

  :doc "a recovered sample remembers the acknowledged selection, not the failed request"
  (niwa-claude-code-context-test--with-meter t
    (setf (niwa-engine-info request)
          (append (niwa-engine-info request)
                  '(:model claude-sonnet-5 :niwa-acknowledged-model "claude-sonnet-4-6")))
    (niwa-claude-code-usage-observe
     request (niwa-claude-code-context-test--sample "m1" 10 30 5 nil "claude-sonnet-4-6"))
    (setf (niwa-engine-info request)
          (plist-put (niwa-engine-info request) :niwa-acknowledged-model "claude-sonnet-5"))
    (should (string-search "context 40 / 967,000 tokens"
                           (json-serialize (niwa-claude-code-context-prompt request [])))))

  :doc "the same configured alias keeps its exact SDK model window on the next prompt"
  (niwa-claude-code-context-test--with-meter t
    (setf (niwa-engine-info request)
          (plist-put (niwa-engine-info request) :model (niwa-claude-code--model "sonnet")))
    (niwa-claude-code-usage-observe
     request (niwa-claude-code-context-test--sample "m1" 10 30 5 nil "claude-sonnet-4-6"))
    (should (string-search "context 40 / 167,000 tokens"
                           (json-serialize (niwa-claude-code-context-prompt request [])))))

  :doc "the incoming turn measures the previous input against the new model"
  (niwa-claude-code-context-test--with-meter t
    (niwa-claude-code-usage-observe
     request (niwa-claude-code-context-test--sample "m1" 10 30 5 nil "claude-sonnet-5"))
    (should (= 967000 (plist-get (niwa-claude-code-usage-meter-snapshot) :window)))
    (setf (niwa-engine-info request)
          (plist-put (niwa-engine-info request) :model (niwa-claude-code--model "claude-sonnet-4-6")))
    (should (string-search "context 40 / 167,000 tokens"
                           (json-serialize (niwa-claude-code-context-prompt request [])))))

  :doc "native defaults leave the ordinary prompt bytes unchanged after a measured sample"
  (dolist (mode '(legacy nil))
    (niwa-claude-code-context-test--with-meter mode
      (let* ((content [((type . "text") (text . "Continue.\n"))])
             (before (json-serialize content)))
        (niwa-claude-code-usage-observe request (niwa-claude-code-context-test--sample "m1" 10 30 5))
        (should (equal before (json-serialize (niwa-claude-code-context-prompt
                                              request content '(:id "native" :state ready)))))
        (should-not niwa-claude-code-usage--meter))))

  :doc "a receipted hook batch cannot veto the next edit"
  (niwa-claude-code-context-test--with-meter t
    (niwa-claude-code-usage-observe
     request (niwa-claude-code-context-test--sample "m1" 10 30 5))
    (let* ((event '(:hook_event_name "PostToolBatch"))
           (reply (niwa-claude-code--control request event))
           (body (plist-get (plist-get reply :hookSpecificOutput) :additionalContext)))
      (should (string-search "turn 1" body))
      (should (niwa-claude-code--hook-carried request))
      (niwa-claude-code-context-observe request (niwa-claude-code-context-test--hook-receipt body))
      (should-not (plist-get (niwa-engine-info request) :niwa-claude-context-pending))
      (setf (niwa-engine-info request)
            (plist-put (niwa-engine-info request) :niwa-native-edit '(:staged t)))
      (should (eq :json-false (plist-get (niwa-claude-code--control request event) :continue)))
      (should (plist-get (niwa-engine-info request) :niwa-native-stop))))

  :doc "a cancelled turn leaves the reading undelivered and redelivers it exactly once"
  (niwa-claude-code-context-test--with-meter t
    (let ((body (niwa-claude-code-context-test--meter-turn
                 request (niwa-claude-code-context-test--sample "m1" 10 30 5))))
      (should (string-search "turn 1" body))
      ;; Dead-turn settlement discards the unacknowledged batch.
      (setf (niwa-engine-info request)
            (plist-put (niwa-engine-info request) :niwa-claude-context-pending nil))
      (let ((again (niwa-claude-code-context-prepare request)))
        (should (string-search "turn 1" again))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--hook-receipt again)))
      (should-not (niwa-claude-code-context-prepare request))))

  :doc "compaction retires the stale context but keeps totals and never resets turns"
  (dolist (retire '(restore boundary))
    (niwa-claude-code-context-test--with-meter t
      (let ((body (niwa-claude-code-context-test--meter-turn
                   request (niwa-claude-code-context-test--sample "m1" 10 30 5))))
        (niwa-claude-code-context-observe
         request (niwa-claude-code-context-test--hook-receipt body)))
      (niwa-claude-code-usage-observe
       request (niwa-claude-code-context-test--sample "m2" 20 60 5))
      (ert-info ((format "retire=%S" retire))
        (if (eq retire 'restore)
            (niwa-claude-code-context-restore request)
          (niwa-claude-code-usage-observe
           request (niwa-claude-code-context-test--sample nil nil nil nil "compact_boundary")))
        (should-not (niwa-claude-code-usage-meter-reading request))
        ;; The adapter's 0 fallback cannot become a reading.
        (niwa-claude-code-usage-observe
         request '((method . "session/update")
                   (params . ((update . ((sessionUpdate . "usage_update")
                                         (size . 200000) (used . 0)))))))
        (should-not (niwa-claude-code-usage-meter-reading request))
        (let ((sum (cdr (progn
                          (niwa-claude-code-usage-observe
                           request (niwa-claude-code-context-test--sample "m3" 3 9 1))
                          (niwa-claude-code-usage-meter-reading request)))))
          (should (= 3 (plist-get sum :turn)))
          (should (= 12 (plist-get sum :context)))
          (should (= 33 (plist-get sum :input)))
          (should (= 99 (plist-get sum :cached)))
          (should (= 11 (plist-get sum :output)))))))

  :doc "ACP-only rotation retires the reading once, not on failure or duplicate completion"
  (niwa-claude-code-context-test--with-meter t
    (let ((completed '((sessionUpdate . "compaction_update") (compactionId . "rotate")
                       (status . "completed") (summary . [((type . "text") (text . "Retained"))]))))
      (niwa-claude-code-usage-observe request (niwa-claude-code-context-test--sample "m1" 12 30 5))
      (niwa-acp-compaction-observe request "native" '((sessionUpdate . "compaction_update")
                                                      (compactionId . "abandoned") (status . "failed")))
      (should (= 42 (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :context)))
      (niwa-acp-compaction-observe request "native" completed)
      (should (= 2 (niwa-session-current-segment session)))
      (should-not (niwa-claude-code-usage-meter-reading request))
      (niwa-claude-code-usage-observe request (niwa-claude-code-context-test--sample "m2" 3 9 1))
      ;; A late terminal enrichment must not interrupt the next reasoning block.
      (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :niwa-acp-reasoning t))
      (niwa-acp-turn--event request `((params (sessionId . "native") (update . ,completed))))
      (should (plist-get (niwa-engine-info request) :niwa-acp-reasoning))
      (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
        (should (= 2 (plist-get sum :turn)))
        (should (= 12 (plist-get sum :context)))
        (should (= 15 (plist-get sum :input)))
        (should (= 39 (plist-get sum :cached)))
        (should (= 6 (plist-get sum :output))))))

  :doc "retry only an unpublished rotation, never one whose archive cleanup failed"
  (niwa-claude-code-context-test--with-meter t
    (let ((update '((sessionUpdate . "compaction_update") (compactionId . "retry")
                    (status . "completed") (summary . [((type . "text") (text . "Published"))]))))
      (niwa-claude-code-usage-observe request (niwa-claude-code-context-test--sample "m1" 12 30 5))
      (cl-letf (((symbol-function 'niwa-session-artifacts-rotate-segment) #'ignore))
        (should-error (niwa-acp-compaction-observe request "native" update)))
      (should (= 42 (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :context)))
      (cl-letf (((symbol-function 'niwa-execution-transcript-commit-archive)
                 (lambda (&rest _) (error "Fixture cleanup failed"))))
        (should-error (niwa-acp-compaction-observe request "native" update)))
      (should (= 2 (niwa-session-current-segment session)))
      (should-not (niwa-claude-code-usage-meter-reading request))
      (niwa-acp-compaction-observe request "native" update)
      (should (= 2 (niwa-session-current-segment session)))
      (niwa-acp-compaction-observe request "native" '((sessionUpdate . "compaction_update")
                                                      (compactionId . "next") (status . "failed")))))

  :doc "a visited-file hook failure after commit cannot repeat a native rotation"
  (niwa-claude-code-context-test--with-meter t
    (let ((update '((sessionUpdate . "compaction_update") (compactionId . "hook")
                    (status . "completed") (summary . [((type . "text") (text . "Published"))]))))
      (niwa-claude-code-usage-observe request (niwa-claude-code-context-test--sample "m1" 12 30 5))
      (let ((after-set-visited-file-name-hook (list (lambda () (error "Fixture after visit")))))
        (should-error (niwa-acp-compaction-observe request "native" update)))
      (should (= 2 (niwa-session-current-segment session)))
      (should-not (niwa-claude-code-usage-meter-reading request))
      (should (plist-get (niwa-engine-info request) :niwa-native-no-edit))
      (niwa-acp-compaction-observe request "native" update)
      (should (= 2 (niwa-session-current-segment session)))))

  :doc "a rolled-back successor leaves its event retryable with the original tail"
  (niwa-claude-code-context-test--with-meter t
    (niwa-acp-compaction-observe request "native" '((sessionUpdate . "compaction_update")
                                                    (compactionId . "rollback") (status . "in_progress")))
    (goto-char (point-max))
    (insert (propertize "Output during compaction.\n" 'gptel 'response))
    (let ((update '((sessionUpdate . "compaction_update") (compactionId . "rollback")
                    (status . "completed") (summary . [((type . "text") (text . "Retry summary"))])))
          (before (buffer-string)) observed)
      (niwa-claude-code-usage-observe request (niwa-claude-code-context-test--sample "m1" 12 30 5))
      (cl-letf (((symbol-function 'niwa-session-publication--stage-artifacts)
                 (lambda (&rest _)
                   (setq observed (niwa-session-current-segment session))
                   (error "Fixture staging failure"))))
        (should-error (niwa-acp-compaction-observe request "native" update)))
      (should (= 2 observed))
      (should-not (niwa-session-pending-publication session))
      (should (= 1 (niwa-session-current-segment session)))
      (should (equal before (buffer-string)))
      (should-not niwa-acp-compaction--rotations)
      (should (niwa-claude-code-usage-meter-reading request))
      (niwa-acp-compaction-observe request "native" update)
      (should (= 2 (niwa-session-current-segment session)))
      (should (string-search "Retry summary" (buffer-string)))
      (should (= 1 (how-many "Output during compaction" (point-min) (point-max))))
      (should-not (string-search "Question?" (buffer-string)))))

  :doc "a staged successor retries publication, not the native rotation"
  (dolist (failure '(error quit))
    (niwa-claude-code-context-test--with-meter t
      (let ((update '((sessionUpdate . "compaction_update") (compactionId . "pending")
                      (status . "completed") (summary . [((type . "text") (text . "Staged summary"))])))
            (head (plist-get (niwa-session-publication session) :head)))
        (niwa-claude-code-usage-observe request (niwa-claude-code-context-test--sample "m1" 12 30 5))
        (cl-letf (((symbol-function 'niwa-session-publication--commit-marker-publication)
                   (lambda (&rest _) (signal failure '("Fixture publication failure")))))
          (should (eq failure
                      (condition-case nil
                          (niwa-acp-compaction-observe request "native" update)
                        (niwa-session-publication-pending 'error)
                        (quit 'quit)))))
        (should (niwa-session-pending-publication session))
        (should (equal head (plist-get (niwa-session-publication session) :head)))
        (should (= 1 (plist-get (niwa-session-checkpoint-project session nil) :current-segment)))
        (should (= 2 (niwa-session-current-segment session)))
        (should (string-search "Staged summary" (buffer-string)))
        (should-not (niwa-session-publication-pending-checkpoint-p
                     session (niwa-session-checkpoint-capture session "/root")))
        (niwa-session-publication-retry session)
        (should-not (niwa-session-pending-publication session))
        (should (= 2 (plist-get (niwa-session-checkpoint-project session nil) :current-segment)))
        (should (equal (buffer-string)
                       (decode-coding-string (niwa-session-artifacts-read-artifact
                                              session "segment-0002.chat.org" t) 'utf-8-unix)))
        (niwa-acp-compaction-observe request "native" update)
        (should (= 2 (niwa-session-current-segment session)))
        (should-not (niwa-claude-code-usage-meter-reading request)))))

  :doc "missing usage delivers no line and consumes nothing"
  (niwa-claude-code-context-test--with-meter t
    (should-not (niwa-claude-code-context-prepare request))
    (niwa-claude-code-usage-observe
     request '((method . "_claude/sdkMessage")
               (params . ((message . ((type . "assistant")
                                     (message . ((id . "bare") (model . "sonnet")))))))))
    (should-not (niwa-claude-code-context-prepare request))
    (should-not (plist-get (niwa-engine-info request) :niwa-claude-context-pending))))

(niwa-deftest niwa--send-request/claude-context-meter (:quiet t)
  (dolist (mode '(t legacy))
    (niwa-engine-test--with-claude-session
      :file-workspace t
      (let ((file (file-name-concat root "evidence.txt"))
            (niwa-claude-code-usage--windows (make-hash-table :test #'equal))
            (process-environment (copy-sequence process-environment)))
        (setenv "CLAUDE_CODE_DISABLE_1M_CONTEXT" nil)
        (setenv "ANTHROPIC_DEFAULT_SONNET_MODEL" nil)
        (write-region "Evidence" nil file nil 'silent)
        (setq-local niwa-compaction mode niwa-user-dir root
                    gptel-system-prompt "Meter fixture"
                    gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "read"))))
        (cl-letf (((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (_system mcp _model _effort &optional id hook)
                      (list :observe
                            (lambda (owner notification)
                              ;; The adapter streams a sample's usage before announcing its tool.
                              (let ((update (alist-get 'update (alist-get 'params notification))))
                                (when (equal "tool_call" (alist-get 'sessionUpdate update))
                                  (niwa-claude-code-usage-observe
                                   owner (niwa-claude-code-context-test--sample
                                          (alist-get 'toolCallId update)
                                          (if (equal "read-1" (alist-get 'toolCallId update)) 10 12)
                                          30 5))))
                              (niwa-claude-code--observe owner notification))
                            :meta `((hookCommand . ,hook) (promptAcknowledgement . t)
                                    (responseText . "Completed")
                                    (toolBatches . [[((name . "read") (id . "read-1") (args . ((file_path . ,file))))]
                                                    [((name . "read") (id . "read-2") (args . ((file_path . ,file))))]])))))))
          (insert "Measure the context")
          (niwa--send-request "Measure the context")
          (niwa-test--await 5 "Meter turn did not settle" (not (niwa-turn-busy-p buffer)))
          (ert-info ((format "mode=%S" mode))
            (should (eq 'success (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
            (should (= (if (eq mode t) 1 0)
                       (niwa-engine-test--count-evidence "\\[harness\\] turn 1 | context 40 / 967,000 tokens")))
            (should (= (if (eq mode t) 1 0)
                       (niwa-engine-test--count-evidence "\\[harness\\] turn 2 | context 42 / 967,000 tokens")))))))))

(provide 'test-niwa-claude-code-context)
;;; test-niwa-claude-code-context.el ends here
