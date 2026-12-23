;;; test-niwa-history.el --- Retained history regressions -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise retained provider fragments through prompt preparation and restore.

;;; Code:

(require 'niwa-compact-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-compact-test-support"))
(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name
                                   byte-compile-current-file))
          "helpers"))
(require 'gptel)
(require 'gptel-org)
(require 'gptel-gemini)
(require 'gptel-anthropic)
(require 'gptel-openai)
(require 'gptel-openai-responses)
(require 'gptel-bedrock)
(require 'gptel-ollama)
(require 'niwa-agent-conversation)
(require 'niwa-agent-runtime)
(require 'niwa-compact)
(require 'niwa-compact-evidence)
(require 'niwa-tool-render-data)
(require 'niwa-transcript)
(require 'niwa-history)
(require 'niwa-context-delivery)
(require 'niwa-reminders)
(require 'gptel-context)
(require 'niwa-engine)
(require 'niwa-models)
(require 'niwa-transcript-restore)
(require 'niwa-view-composer)
(require 'niwa-tools)
(require 'niwa-mentions)

(niwa-deftest niwa-working-context--splice/state ()
  ,test
  (test)
  :doc "shrinking a tool group cannot strand the state update that followed it"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t)
    (insert "task")
    (let* ((backend (gptel--make-openai))
           (data (list :messages [(:role "user" :content "task")]))
           (info (list :data data :backend backend :buffer (current-buffer) :position (point-marker)))
           (fsm (gptel-make-fsm :info info))
           (group (list :backend (niwa-history--provider backend) :cache gptel-cache
                        :messages [(:role "assistant" :content "call") (:role "tool" :content "result")]))
           (tx (list :limit (point-max))))
      (plist-put info :niwa-state-prefix "initial")
      (niwa-reminders-stage-entry fsm 'context-memory "FIRST")
      (niwa-reminders--handle-inject fsm)
      (gptel--inject-prompt backend data (append (plist-get group :messages) nil))
      (niwa-reminders-stage-entry fsm 'context-memory "STALE")
      (niwa-reminders--handle-inject fsm)
      (plist-put info :niwa-history-count (length (plist-get data :messages)))
      (plist-put data :messages (cdr (niwa-working-context--splice tx info (niwa-working-context-resolve))))
      (plist-put info :niwa-state-prefix "refreshed")
      (niwa-reminders-stage-entry fsm 'context-memory "CURRENT")
      (niwa-reminders--handle-inject fsm)
      (should (= 2 (length (plist-get data :messages))))
      (should (string-search "CURRENT" (prin1-to-string (aref (plist-get data :messages) 0))))
      (should (equal "task" (plist-get (aref (plist-get data :messages) 1) :content))))))

(niwa-deftest niwa-context-delivery-stage/serialized (:quiet t)
  ,test
  (test)
  :doc "retry copies, item turns and context media leave a single prefix after instructions"
  (let ((gptel--known-backends nil)
        (file (make-temp-file "niwa-context-" nil ".png" "image")))
    (niwa-history-install)
    (unwind-protect
        (pcase-dolist (`(,expected . ,backend)
                       (list (cons 'gptel-openai (gptel-make-openai "Chat" :host "example.test" :key "fixture"))
                             (cons 'gptel-openai-responses (gptel-make-openai-responses "Responses" :key "fixture"))))
          (should (eq expected (type-of backend)))
          (with-temp-buffer
            (niwa--transcript-org-mode)
            (setq-local gptel-mode t gptel-backend backend gptel-model 'gpt-4o
                        gptel-use-tools nil gptel-use-context 'user
                        gptel-context (list (list file :mime "image/png"))
                        niwa--session (niwa-session--create
                                       :workspace (niwa-workspace--create :root default-directory)
                                       :working-directory default-directory))
            (insert "DIALOGUE\n")
            (cl-letf (((symbol-function 'niwa-context-delivery--observations)
                       (lambda (&rest _) '((context-memory . "STATE-MARK")))))
              (cl-labels ((turn ()
                            (goto-char (point-max))
                            (gptel-request nil :system "INSTRUCTION" :dry-run t :stream nil))
                          (send (fsm)
                            (niwa-context-delivery-stage fsm)
                            (niwa-reminders--handle-inject fsm)
                            (let ((data (plist-get (gptel-fsm-info fsm) :data)))
                              (plist-get data (niwa-history--message-key data)))))
                (let* ((fsm (turn)) (info (gptel-fsm-info fsm)) (first (send fsm)))
                  (should (equal "INSTRUCTION" (plist-get (aref first 0) :content)))
                  (should (string-search "STATE-MARK" (prin1-to-string (aref first 1))))
                  (plist-put info :data (copy-tree (plist-get info :data) t))
                  (should (equal first (send fsm)))
                  (let* ((base (copy-tree (niwa-context-delivery-base "/root") t))
                         (item (gptel-request "ITEM" :system "INSTRUCTION" :dry-run t :stream nil))
                         (isolated (gptel-fsm-info item)))
                    (plist-put isolated :niwa-shared-item "doc")
                    (plist-put isolated :niwa-request (niwa-request--create :fsm item))
                    (setf (niwa-session-workspace-instruction-hashes niwa--session)
                          (list (list (list "/root" file))))
                    (should-not (string-search file (prin1-to-string (send item))))
                    (should (equal base (niwa-context-delivery-base "/root")))
                    (setf (niwa-session-workspace-instruction-hashes niwa--session) nil))
                  (insert (propertize "Answer.\n" 'gptel 'response) "Continue.\n")
                  (let* ((proof (copy-tree (plist-get info :niwa-realized-state) t))
                         (warm (send (turn))))
                    (should (equal proof (plist-get info :niwa-realized-state)))
                    (should (equal (aref first 1) (aref warm 1)))
                    (should (string-search "image" (prin1-to-string (aref warm 2))))
                    (should (string-search "DIALOGUE" (prin1-to-string (aref warm 2))))
                    (should (= 2 (length (split-string (prin1-to-string warm) "STATE-MARK"))))))))))
      (niwa-history-uninstall)
      (delete-file file))))

(niwa-deftest niwa-context-delivery-stage/active (:quiet t)
  ,test
  (test)
  :doc "model switching forgets future reuse without abandoning an active request's proof"
  (let ((gptel--known-backends nil))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t gptel-use-tools nil gptel-use-context nil
                  gptel-backend (gptel-make-openai-responses "Responses" :key "fixture")
                  gptel-model 'gpt-4o
                  niwa--session (niwa-session--create :workspace (niwa-workspace--create :root default-directory)
                                                      :working-directory default-directory))
      (insert "Question\n")
      (let* ((value "ROOM-A") (fsm (gptel-request nil :system "SYSTEM" :dry-run t :stream nil))
             (data (plist-get (gptel-fsm-info fsm) :data)))
        (cl-letf (((symbol-function 'niwa-context-delivery--observations)
                   (lambda (&rest _) (list (cons 'context-memory value)))))
          (niwa-context-delivery-stage fsm)
          (niwa-reminders--handle-inject fsm)
          (should (string-search value (prin1-to-string data)))
          (niwa-model-set-session-provider niwa--session (list :backend gptel-backend :model 'gpt-4.1))
          (gptel--inject-prompt gptel-backend data '((:type "function_call_output" :call_id "x" :output "ok")))
          (setq value "ROOM-B")
          (niwa-context-delivery-stage fsm)
          (niwa-reminders--handle-inject fsm)
          (should-not (string-search "ROOM-A" (prin1-to-string data)))
          (should (string-search "ROOM-B" (prin1-to-string (aref (plist-get data :input) 1))))
          (should (string-search "function_call_output" (prin1-to-string data))))))))

(niwa-deftest niwa-context-delivery-stage/continuity (:quiet t)
  ,test
  (test)
  :doc "a changed serializer, directive, dialogue or receipt requires a fresh snapshot"
  (let ((gptel--known-backends nil))
    (niwa-history-install)
    (unwind-protect
        (dolist (change '(gemini backend model switch directive dialogue receipt quote))
          (with-temp-buffer
            (niwa--transcript-org-mode)
            (setq-local gptel-mode t gptel-use-tools nil gptel-use-context nil
                        gptel-backend (gptel-make-openai "Chat" :host "example.test" :key "fixture")
                        gptel-model 'gpt-4o
                        niwa--session (niwa-session--create
                                       :workspace (niwa-workspace--create :root default-directory)
                                       :working-directory default-directory))
            (when (eq change 'gemini)
              (setq gptel-backend (gptel-make-gemini "Gemini" :key "fixture") gptel-model 'gemini-2.5-flash))
            (let ((system "SYSTEM") (value "ROOM-A"))
              (cl-letf (((symbol-function 'niwa-context-delivery--observations)
                         (lambda (&rest _) (list (cons 'context-memory value)))))
                (cl-labels ((turn ()
                              (goto-char (point-max))
                              (let* ((fsm (gptel-request nil :system system :dry-run t :stream nil))
                                     (data (plist-get (gptel-fsm-info fsm) :data)))
                                (niwa-context-delivery-stage fsm)
                                (niwa-reminders--handle-inject fsm)
                                (plist-get data (niwa-history--message-key data)))))
                  (insert "Question\n")
                  (let ((wire (turn)))
                    (unless (eq change 'gemini) (should (equal "system" (plist-get (aref wire 0) :role))))
                    (insert (propertize "Answer.\n" 'gptel 'response) "Continue.\n")
                    (setq value "ROOM-B")
                    (let ((warm (turn)))
                      (let ((slot (niwa-context-delivery-slot wire)))
                        (should (equal (aref wire slot) (aref warm slot))))
                      (should (string-search value (prin1-to-string (aref warm (1- (length warm)))))))
                    (insert (propertize "Next.\n" 'gptel 'response) "Another.\n")
                    (let ((again (prin1-to-string (turn))))
                      (dolist (item '("ROOM-A" "ROOM-B"))
                        (should (= 2 (length (split-string again item))))))
                    (insert (propertize "And then.\n" 'gptel 'response) "Last.\n")
                    (pcase change
                      ('backend (setq gptel-backend (gptel-make-gemini "Gemini" :key "fixture")
                                      gptel-model 'gemini-2.5-flash))
                      ('model (setq gptel-model 'gpt-4.1))
                      ('switch
                       (niwa-model-set-session-provider niwa--session (list :backend gptel-backend :model 'gpt-4.1))
                       (should-not (niwa-context-delivery-base "/root")))
                      ('gemini (setq system "NEW SYSTEM"))
                      ('directive (setq system '("SYSTEM" "Example Q" "Example A")))
                      ('dialogue (goto-char 1) (insert "Earlier.\n" (propertize "Earlier answer.\n" 'gptel 'response)))
                      ('receipt (let ((span (car (last (niwa-transcript-audit-buffer-spans 'injected-reminders)))))
                                  (delete-region (plist-get span :start) (plist-get span :end))))
                      ('quote (erase-buffer) (insert (plist-get (aref wire 1) :content))))
                    (setq value "ROOM-C")
                    (let* ((fresh (turn)) (text (prin1-to-string fresh)))
                      (ert-info ((format "change: %s wire: %s" change text))
                        (should-not (string-search "ROOM-B" text))
                        (should (= (if (eq change 'quote) 2 1) (length (split-string text "ROOM-A"))))
                        (should (string-search value (prin1-to-string (aref fresh (niwa-context-delivery-slot fresh)))))
                        (when (eq change 'backend)
                          (should (cl-every (lambda (item) (plist-get item :parts)) fresh)))))))))))
      (niwa-history-uninstall))))

(niwa-deftest niwa--compact-provider-wait/removed-receipt (:quiet t)
  ,test
  (test)
  :doc "a receipt removed while WAIT prepares diffs still leaves one current state copy"
  (let ((gptel--known-backends nil))
    (niwa-history-install)
    (unwind-protect
        (with-temp-buffer
          (niwa--transcript-org-mode)
          (setq-local gptel-mode t gptel-use-tools nil gptel-use-context nil
                      gptel-backend (gptel-make-openai-responses "Responses" :key "fixture")
                      gptel-model 'gpt-4o
                      niwa--session (niwa-session--create
                                     :workspace (niwa-workspace--create :root default-directory)
                                     :working-directory default-directory))
          (let ((value "FIRST") resume sent)
            (cl-letf (((symbol-function 'niwa-context-delivery--observations)
                       (lambda (&rest _) (list (cons 'context-memory value))))
                      ((symbol-function 'niwa-reminders-prepare-edited-files)
                       (lambda (fsm continuation) (setq resume (apply-partially continuation fsm)) #'ignore))
                      ((symbol-function 'niwa--compact-provider-send)
                       (lambda (fsm) (setq sent (plist-get (gptel-fsm-info fsm) :data)))))
              (cl-flet ((turn ()
                          (goto-char (point-max))
                          (gptel-request nil :system "SYSTEM" :dry-run t :stream nil)))
                (insert "Question\n")
                (niwa--compact-provider-wait (turn))
                (funcall resume)
                (insert (propertize "Answer.\n" 'gptel 'response) "Continue.\n")
                (let ((fsm (turn)))
                  (should (plist-get (gptel-fsm-info fsm) :niwa-realized-state))
                  (setq value "SECOND" sent nil)
                  (niwa--compact-provider-wait fsm)
                  (let ((span (car (niwa-transcript-audit-buffer-spans 'injected-reminders))))
                    (delete-region (plist-get span :start) (plist-get span :end)))
                  (funcall resume))
                (let ((wire (plist-get sent :input)))
                  (ert-info ((format "wire: %S" wire))
                    (should-not (string-search "FIRST" (prin1-to-string wire)))
                    (should (equal "SYSTEM" (plist-get (aref wire 0) :content)))
                    (should (string-search "SECOND" (prin1-to-string (aref wire 1))))
                    (should (string-search "Question" (prin1-to-string (aref wire 2))))))))))
      (niwa-history-uninstall))))

(niwa-deftest niwa-context-delivery-coalesce ()
  ,test
  (test)
  :doc "queued and learned paths follow selected sections in broad-to-narrow order"
  (let ((root '(:type (workspace-instructions . "/a/AGENTS.md")))
        (child '(:type (workspace-instructions . "/a/b/AGENTS.md")))
        (memory '(:type context-memory)))
    (should (equal (list memory root child)
                   (niwa-context-delivery-coalesce (list child memory root))))))

(defun niwa-history-test--parse (backend &optional system info)
  "Reconstruct the current transcript through Org preparation with SYSTEM and INFO."
  (let ((gptel-backend backend))
    (save-excursion
      (goto-char (point-max))
      (let ((prompt (niwa-history--prepare-buffer-advice
                     #'gptel--create-prompt-buffer)))
        (unwind-protect
            (with-current-buffer prompt
              (goto-char (point-max))
              (let* ((niwa-history--info info)
                     (messages (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))
                     (key (if (gptel-openai-responses-p backend) :input :messages)))
                (if system
                    (plist-get (niwa-history--realized (list key (vconcat (list system) messages))) key)
                  messages)))
          (kill-buffer prompt))))))

(niwa-deftest niwa-context-delivery-stage/rebuild (:quiet t)
  ,test
  (test)
  :doc "cold and edited requests replace only trusted state; warm replay keeps the admitted prefix"
  (dolist (backend (list (gptel--make-openai) (gptel--make-openai-responses)))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (let* ((key (if (gptel-openai-responses-p backend) :input :messages))
             (workspace (niwa-workspace--create :root default-directory))
             (niwa-context-components '(environment))
             (value "CURRENT-A")
             (system '(:role "system" :content "stable"))
             (line "[harness] turn 1 | context 300 tokens | total in 300 (cached 0) out 10 | 0.1 min elapsed"))
        (setq-local gptel-mode t niwa--session (niwa-session--create :workspace workspace
                                                                    :working-directory default-directory))
        (insert "Question quotes <system-reminder>literal</system-reminder>\n"
                (niwa--format-hook-audit-record
                 (list :type 'injected-reminders :phase 'turn-start
                       :items (list '(:type context-environment :body "OBSOLETE")
                                    '(:type hook :body "HOOK-EVENT")
                                    '(:type plan-reference :body "PLAN-EVENT")
                                    (list :type 'context-meter :body line))))
                (propertize "Answer.\n" 'gptel 'response) "Continue.\n")
        (cl-letf (((symbol-function 'niwa-context-delivery--observations)
                   (lambda (&rest _) (list (cons 'context-environment value)))))
          (cl-labels ((turn ()
                        (let* ((info (list :backend backend :buffer (current-buffer) :position (point-max-marker)))
                               (fsm (gptel-make-fsm :info info)))
                          (plist-put info :data (list key (niwa-history-test--parse backend system info)))
                          (niwa-context-delivery-stage fsm)
                          (niwa-reminders--handle-inject fsm)
                          fsm))
                      (wire (fsm) (plist-get (plist-get (gptel-fsm-info fsm) :data) key))
                      (check (messages expected)
                        (should (eq system (aref messages 0)))
                        (should (string-search expected (prin1-to-string (aref messages 1))))
                        (let ((text (prin1-to-string messages)))
                          (should-not (string-search "OBSOLETE" text))
                          (dolist (event '("literal" "HOOK-EVENT" "PLAN-EVENT" "[harness]"))
                            (should (= 2 (length (split-string text (regexp-quote event)))))))))
            (let* ((first (wire (turn))) (prefix (aref first 1)))
              (check first value)
              (insert (propertize "Next.\n" 'gptel 'response) "Another task.\n")
              (setq value "CURRENT-B")
              (let* ((warm (turn)) (info (gptel-fsm-info warm)) (before (wire warm)))
                (should (equal prefix (aref before 1)))
                (should (string-search value (prin1-to-string (aref before (1- (length before))))))
                (setq value "CURRENT-A")
                (plist-put info :niwa-refresh-context t)
                (niwa-context-delivery-stage warm)
                (let ((text (buffer-string)))
                  (should-error (niwa-reminders--handle-inject warm (lambda (_) (error "Reject"))))
                  (should (equal text (buffer-string)))
                  (should (equal before (wire warm))))
                (niwa-reminders--handle-inject warm)
                (check (wire warm) value)
                (should-not (string-search "CURRENT-B" (prin1-to-string (wire warm))))
                (should (= 2 (length (split-string (prin1-to-string (wire warm)) value))))
                (should (string-search "OBSOLETE" (prin1-to-string (niwa-transcript-audit-records (buffer-string)))))
                (should (equal prefix (aref (wire (turn)) 1)))))))))))

(niwa-deftest niwa-history--parse-buffer-advice
  (:quiet t)
  ,test
  (test)
  :doc "preserves grouped calls and exact results through real file restore"
  (let ((gptel--known-tools nil))
    (dolist (backend (list (gptel--make-openai)
                          (gptel--make-openai-responses)
                          (gptel--make-anthropic)))
      (with-temp-buffer
        (niwa--transcript-org-mode)
        (setq-local gptel-mode t
                    niwa--session (niwa-session--create))
        (setq-local gptel-model 'fixture)
        (insert "Inspect the fixture.\n\n")
        (let* ((responses (gptel-openai-responses-p backend))
               (key (if responses :input :messages))
               (data (list key [(:role "user" :content "Inspect the fixture.")]))
               (tool (gptel-make-tool :name "read" :function #'ignore
                                      :description "Read fixture." :args nil))
               (eval-tool (gptel-make-tool :name "eval" :function #'ignore
                                           :description "Eval fixture." :args nil))
               (info (list :buffer (current-buffer) :backend backend :data data
                           :model gptel-model :callback #'gptel--insert-response
                           :position (point-marker) :tools (list tool eval-tool)))
               (calls [( :id "call_a" :type "function"
                         :function (:name "read" :arguments "{\"path\":\"a\"}"))
                       ( :id "call_b" :type "function"
                         :function (:name "read" :arguments "{\"path\":\"b\"}"))
                       ( :id "call_c" :type "function"
                         :function (:name "eval" :arguments "{\"expression\":\"(invoke)\"}"))]))
          (niwa-history-note-dispatch info)
          (gptel--parse-response
           backend
           (cond
            ((gptel-anthropic-p backend)
             '(:content [(:type "thinking" :thinking "Opaque reasoning." :signature "SIGNATURE")
                          (:type "tool_use" :id "call_a" :name "read" :input (:path "a"))
                          (:type "tool_use" :id "call_b" :name "read" :input (:path "b"))
                          (:type "tool_use" :id "call_c" :name "eval" :input (:expression "(invoke)"))]))
            (responses
               '(:output [(:type "function_call" :call_id "call_a"
                           :name "read" :arguments "{\"path\":\"a\"}")
                          (:type "function_call" :call_id "call_b"
                           :name "read" :arguments "{\"path\":\"b\"}")
                          (:type "function_call" :call_id "call_c"
                           :name "eval" :arguments "{\"expression\":\"(invoke)\"}")]))
            (t (list :choices (vector (list :message (list :role "assistant"
                                                         :tool_calls calls))))))
           info)
          (dolist (call (plist-get info :tool-use))
            (plist-put call :result
                       (pcase (plist-get call :id)
                         ("call_a" "result call_a\n\n")
                         ("call_b" (concat "result call_b\n\n"
                                           (niwa--format-hook-audit-record
                                            '(:type tool-input-repair :state committed))
                                           "\nNote: Repaired tool input.\n"))
                         ("call_c" (concat "Skill obligation\n\nResult:\nresult call_c\n\n"
                                           (niwa-tool-render-data-format
                                            (list :kind 'eval :skill-prefix-chars
                                                  (length "Skill obligation")) "call_c"))))))
          (gptel--inject-prompt
           backend data
           (niwa-tool-render-data--provider-advice
            #'gptel--parse-tool-results backend (plist-get info :tool-use)))
          (niwa-tool-render-data--display-results-advice
           #'gptel--display-tool-results
           (mapcar (lambda (call)
                     (list (if (equal (plist-get call :id) "call_c") eval-tool tool)
                           (plist-get call :args) (plist-get call :result)))
                   (plist-get info :tool-use))
           info)
          (niwa-transcript-normalize-properties)
          (goto-char (point-max))
          (let ((expected (append (plist-get data key) nil))
                (file (make-temp-file "niwa-history-" nil ".org")))
            (unwind-protect
                (progn
                  (should (equal expected
                                 (niwa-history-test--parse backend)))
                  (let* ((gptel-backend backend)
                         (prompt (niwa-history--prepare-buffer-advice
                                  #'gptel--create-prompt-buffer (point-max))))
                    (unwind-protect
                        (with-current-buffer prompt
                          ;; Filtering a completed span changes role properties
                          ;; even when it leaves its text untouched.
                          (let ((before (buffer-string)))
                            (put-text-property (point-min) (point-max) 'gptel 'ignore)
                            (goto-char (point-max))
                            (should-not (niwa-history--parse-buffer-advice
                                         #'gptel--parse-buffer backend))
                            (erase-buffer)
                            (insert before))
                          (dolist (filter '(nil t))
                            (let ((before (buffer-string)))
                              (goto-char (point-min))
                              (search-forward "result call_c")
                              (if filter
                                  (put-text-property (match-beginning 0) (match-end 0) 'gptel 'ignore)
                                (replace-match "edited eval"))
                              (goto-char (point-max))
                              (let* ((wire (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))
                                     (text (prin1-to-string wire)))
                                (should-not (equal expected wire))
                                (should-not (string-search "result call_c" text))
                                (should (string-search "Skill obligation" text))
                                (unless filter (should (string-search "edited eval" text))))
                              (erase-buffer)
                              (insert before)))
                          (goto-char (point-min))
                          (search-forward "result call_a")
                          (replace-match "prepared edit")
                          (goto-char (point-max))
                          (should-not
                           (equal expected
                                  (niwa-history--parse-buffer-advice
                                   #'gptel--parse-buffer backend)))
                          (goto-char (point-min))
                          (search-forward "(:name \"read\" :args (:path \"b\"))")
                          (goto-char (match-beginning 0))
                          (narrow-to-region (point) (point-max))
                          (goto-char (point-max))
                          (should-not
                           (string-search "call_a"
                                          (prin1-to-string
                                           (niwa-history--parse-buffer-advice
                                            #'gptel--parse-buffer backend)))))
                      (kill-buffer prompt)))
                  (should-not (text-property-not-all
                               (point-min) (point-max) 'niwa-history-fragment nil))
                  ;; An identity projection leaves raw source bytes intact.
                  ;; Invalid mapped fragments must not fall back to raw replay.
                  (let* ((gptel-backend backend)
                         (prompt (niwa-history--prepare-buffer-advice
                                  (lambda (&rest _)
                                    (let ((text (buffer-string))
                                          (prompt (generate-new-buffer " *history-copy*")))
                                      (with-current-buffer prompt
                                        (insert text)
                                        (setq-local gptel-model 'fixture))
                                      prompt)))))
                    (unwind-protect
                        (with-current-buffer prompt
                          (goto-char (point-min))
                          (search-forward "result call_a")
                          (put-text-property (match-beginning 0) (match-end 0)
                                             'gptel 'ignore)
                          (goto-char (point-max))
                          (should-not (equal expected
                                             (niwa-history--parse-buffer-advice
                                              #'gptel--parse-buffer backend))))
                      (kill-buffer prompt)))
                  (let ((before (buffer-string)))
                    (goto-char (point-min))
                    (search-forward "result call_a")
                    (put-text-property (match-beginning 0) (match-end 0) 'gptel 'ignore)
                    ;; Editable context first restores roles from the source.
                    (let ((niwa-compaction 'legacy))
                      (should-not (equal expected (niwa-history-test--parse backend))))
                    (erase-buffer)
                    (insert before))
                  (gptel--save-state)
                  (write-region (point-min) (point-max) file nil 'silent)
                  (with-temp-buffer
                    (org-mode)
                    (setq-local gptel-mode t gptel-model 'fixture
                                niwa--session (niwa-session--create))
                    (insert-file-contents file)
                    (niwa-transcript-restore-properties)
                    (goto-char (point-max))
                    (let ((wire (niwa-history-test--parse backend)))
                      (should (equal expected wire))
                      (should (string-search "Skill obligation" (prin1-to-string wire)))
                      (should-not (string-search "skill-prefix-chars" (prin1-to-string wire)))
                      (should (string-search "Skill obligation"
                                             (niwa-transcript-project-evidence
                                              (list (cons (point-min) (point-max))) :tool-output-max 0))))
                    ;; Model switches use the backend serializer instead of
                    ;; forwarding opaque data from another model.
                    (setq-local gptel-model 'another-fixture)
                    (should-not (equal expected (niwa-history-test--parse backend)))
                    (setq-local gptel-model 'fixture)
                    ;; Edits invalidate the retained representation.
                    (goto-char (point-min))
                    (search-forward "result call_a")
                    (replace-match "changed call_a")
                    (goto-char (point-max))
                    (should-not (equal expected
                                       (niwa-history-test--parse backend)))))
              (delete-file file))))))))

(niwa-deftest niwa-history--message-key
  ()
  ,test
  (test)
  :doc "recognizes native conversation arrays without copying settings"
  (should (eq :messages (niwa-history--message-key '(:messages [] :tools []))))
  (should (eq :input (niwa-history--message-key '(:input [] :instructions "policy"))))
  (should (eq :contents (niwa-history--message-key '(:contents []))))
  (should-not (niwa-history--message-key '(:unknown []))))

(niwa-deftest niwa-history-reminder-messages ()
  (let* ((backend (gptel--make-openai-responses))
         (line "[harness] turn 1 | context 30 tokens | total in 30 (cached 0) out 1 | 0.1 min elapsed")
         (bad (concat line "\nextra instructions"))
         (messages (niwa-history-reminder-messages
                    backend (list (list :type 'context-meter :body bad)
                                  (list :type 'other :body line)))))
    (should (equal messages (list (list :role "user" :content
                                        (concat (niwa-reminders-format-block bad) "\n"
                                                (niwa-reminders-format-block line))))))))

(niwa-deftest niwa-history--replay-span
  (:quiet t)
  ,test
  (test)
  :doc "retains long nested reminders and a separate footer through follow-up and file restore"
  (dolist (backend (list (gptel--make-openai) (gptel--make-openai-responses)))
    (let ((file (make-temp-file "niwa-history-reminders-" nil ".org")))
      (unwind-protect
          (with-temp-buffer
            (org-mode)
            (setq-local gptel-mode t niwa--session (niwa-session--create))
            (insert "Task quotes `" niwa--hook-audit-open "`.\n\n")
            (let* ((key (if (gptel-openai-responses-p backend) :input :messages))
                   (data (list key (vector
                                    (list :role "user" :content
                                          (string-trim (buffer-string))))))
                   (body (concat (make-string 20000 ?x)
                                 "\n<system-reminder>\nquoted\n</system-reminder>\nEnd."))
                   (line (concat "[harness] turn 2 | context 3,000 / 272,000 tokens (67% cached) | "
                                 "total in 53,000 (cached 2,000) out 200 | $0.42 | 0.0 min elapsed"))
                   (fsm (gptel-make-fsm
                         :info (list :buffer (current-buffer) :backend backend :data data
                                     :position (point-marker)
                                     :niwa-reminder-entries
                                     (list (list :type 'context-meter :body line)
                                           (list :type 'fixture :body body)))))
                   expected)
              (niwa-reminders--handle-inject fsm)
              (setq expected (append (plist-get data key) nil))
              (should (= (length expected) 3))
              (should (equal (plist-get (nth 1 expected) :content) (niwa-reminders-format-block body)))
              (should (equal (nth 2 expected)
                             (if (eq key :input)
                                 (list :type "message" :role "developer"
                                       :content (vector (list :type "input_text" :text line)))
                               (list :role "user" :content line))))
              (niwa-transcript-normalize-properties)
              (goto-char (point-max))
              (should (equal expected (niwa-history-test--parse backend)))
              (goto-char (point-max))
              (insert (propertize "Answer.\n" 'gptel 'response) "Next task.\n")
              (goto-char (point-max))
              (let ((next (niwa-history-test--parse backend)))
                (should (equal expected (cl-subseq next 0 3))))
              (gptel--save-state)
              (write-region (point-min) (point-max) file nil 'silent)
              (with-temp-buffer
                (org-mode)
                (setq-local gptel-mode t niwa--session (niwa-session--create))
                (insert-file-contents file)
                (niwa-transcript-restore-properties)
                (goto-char (point-max))
                (should (equal expected
                               (cl-subseq (niwa-history-test--parse backend) 0 3))))))
        (delete-file file)))))

(niwa-deftest niwa-history-note-dispatch
  ()
  ,test
  (test)
  :doc "dispatch replaces authored input but retains trailing skill and rewrite metadata"
  (dolist (metadata (list (niwa-tool-render-data-format '(:kind inline-skill :name "fixture"))
                          (niwa--format-hook-audit-record
                           (niwa--hook-prompt-rewrite-audit-record 'UserPromptSubmit "original" "$fixture"))))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses)
                  niwa--session (niwa-session--create) niwa--pending-model-input "Expansion λ")
      (if (get-text-property 0 'niwa-render-data metadata)
          (niwa--insert-user-turn (concat "$fixture" metadata))
        (niwa--insert-user-turn "$fixture")
        (insert metadata))
      (let* ((info (list :buffer (current-buffer) :backend gptel-backend
                         :position (point-marker) :data nil))
             (fsm (gptel-make-fsm :info info))
             (prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer)))
        (unwind-protect
            (with-current-buffer prompt
              (niwa-view--transform-model-input fsm)
              (niwa-history-stage-input fsm)
              (plist-put info :data (list :input (vconcat (niwa-history--parse-buffer-advice
                                                           #'gptel--parse-buffer gptel-backend)))))
          (kill-buffer prompt))
        (niwa-history-note-dispatch info)
        (should (string-search "Expansion λ" (prin1-to-string (plist-get info :data))))
        (should (string-search metadata (buffer-string)))
        (should (= 1 (length (niwa-transcript-audit-buffer-spans 'transformed-dispatch))))
        (should (equal (append (plist-get (plist-get info :data) :input) nil)
                       (niwa-history-test--parse gptel-backend))))))

  :doc "tracks only the active session boundary and detaches previous markers"
  (with-temp-buffer
    (let ((info (list :buffer (current-buffer) :position (point-marker)
                      :data '(:messages [(:role "user" :content "Task.")]))))
      (niwa-history-note-dispatch info)
      (should-not (plist-get info :niwa-history-start))
      (setq-local niwa--session (niwa-session--create))
      (niwa-history-note-dispatch info)
      (let ((first (plist-get info :niwa-history-start)))
        (should (= 1 (plist-get info :niwa-history-count)))
        (niwa-history-note-dispatch info)
        (should-not (marker-buffer first))))))

(niwa-deftest niwa-history--insert-projection ()
  ,test
  (test)
  :doc "adjacent literal notes remain separate assistant messages"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t niwa-history--origin t)
    (let ((backend (gptel--make-openai-responses))
          (note "#+begin_tool text\nnote2\n#+end_tool"))
      (niwa-history--insert-projection (concat (niwa-selection-note note) (niwa-selection-note note)) nil)
      (should-not (string-search note (buffer-string)))
      (should (equal (append (niwa-working-context-note-messages backend note)
                             (niwa-working-context-note-messages backend note))
                     (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))))))

(niwa-deftest niwa-history--prepare-text ()
  (cl-letf (((default-value 'tab-width) 4))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local tab-width 8 gptel-mode t gptel-track-media t)
      (let* (parsed diagnostics
             (gptel-org-validate-link (lambda (_link) (setq parsed t) nil)))
        (niwa-test--with-captured-diagnostics diagnostics
          (let ((prompt (niwa-history--prepare-text "- see [[file:example.txt]]\n"
                                                    #'gptel--create-prompt-buffer nil nil)))
            (unwind-protect
                (with-current-buffer prompt
                  (should (= 8 tab-width))
                  (goto-char (point-max))
                  (gptel--parse-buffer (gptel--make-openai-responses)))
              (kill-buffer prompt))))
        (should parsed)
        (should-not (string-search "Tab width in Org files" diagnostics))))))

(niwa-deftest niwa-history--prepare-buffer-advice
  ()
  ,test
  (test)
  :doc "Org cannot treat assistant notes as topics or tool boundaries"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t niwa--session (niwa-session--create))
    (insert "Essential user task.\n"
            (propertize "#+begin_tool read\n(:name \"read\")\n\nOld.\n#+end_tool\n"
                        'gptel '(tool . "old")))
    (niwa-transcript-normalize-properties)
    (let ((backend (gptel--make-openai-responses))
          (note "* Foo\n:PROPERTIES:\n:GPTEL_TOPIC: branch\n:END:\n#+begin_tool text\nnote2\n#+end_tool"))
      (insert (niwa--format-hook-audit-record
               (test-niwa-compact--receipt :replace-first note)))
      (should (equal (append '((:role "user" :content "Essential user task."))
                             (niwa-working-context-note-messages backend note))
                     (niwa-history-test--parse backend)))))

  :doc "a damaged opening delimiter on trusted data refuses replay"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t niwa--session (niwa-session--create))
    (insert "OMITTED" (niwa--format-hook-audit-record (test-niwa-compact--receipt)))
    (search-backward niwa--hook-audit-open)
    (subst-char-in-region (point) (1+ (point)) (char-after) ?!)
    (should (niwa-transcript-audit-trusted-range-p (point) (1+ (point))))
    (should-error (niwa-history-test--parse (gptel--make-openai)) :type 'user-error))

  :doc "transformed Org directives, tool blocks and whitespace are opaque user content"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t niwa--session (niwa-session--create))
    (insert "$fixture")
    (let ((text "  * New\n:PROPERTIES:\n:GPTEL_TOPIC: branch\n:END:\n#+begin_tool text\nλ\n#+end_tool\n"))
      (niwa-selection-dispatch 1 (point-max) text)
      (should (equal (list (list :role "user" :content text))
                     (niwa-history-test--parse (gptel--make-openai-responses))))))

  :doc "a cutoff cannot split authored input from a later dispatch, with or without a receipt"
  (dolist (selected '(nil t))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t niwa--session (niwa-session--create)
                  gptel-backend (gptel--make-openai-responses))
      (when selected
        (insert "Earlier")
        (insert (niwa--format-hook-audit-record (test-niwa-compact--receipt))))
      (let ((start (point)))
        (insert "$fixture")
        (let ((cut (point)))
          (niwa-selection-dispatch start cut "Expanded λ")
          (should-error (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer cut)
                        :type 'user-error)))))

  :doc "transformed-only history must not broaden restricted requests"
  (dolist (scope '(region narrowing topic branching messages))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t niwa--session (niwa-session--create))
      (insert "Earlier input")
      (niwa-selection-dispatch 1 (point-max) "Expanded λ")
      (insert (propertize "Previous response.\n" 'gptel 'response))
      (let ((start (point)))
        (when (eq scope 'topic) (insert "* Local\n:PROPERTIES:\n:GPTEL_TOPIC: branch\n:END:\n"))
        (insert "New question")
        (pcase scope
          ('region (setq-local transient-mark-mode t) (set-mark start) (should (use-region-p)))
          ('narrowing (narrow-to-region start (point-max)))
          ('branching (setq-local gptel-org-branching-context t))
          ('messages (setq-local gptel--num-messages-to-send 1)))
        (should-error (niwa-history-test--parse (gptel--make-openai)) :type 'user-error))))

  :doc "a parser limit cannot silently truncate a selection"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t niwa--session (niwa-session--create)
                gptel-backend (gptel--make-openai-responses))
    (insert "Task.\n")
    (insert (niwa--format-hook-audit-record (test-niwa-compact--receipt)))
    (dotimes (i 5) (insert (format "Q%d\n" i) (propertize (format "A%d\n" i) 'gptel 'response)))
    (insert "Latest question")
    (let ((prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer)))
      (unwind-protect
          (with-current-buffer prompt
            (goto-char (point-max))
            (should-error (niwa-history--parse-buffer-advice #'gptel--parse-buffer gptel-backend 2)
                          :type 'user-error))
        (kill-buffer prompt))))

  :doc "an inherited dispatch changes the child boundary only in the prompt copy"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t niwa--session (niwa-session--create)
                niwa--agent-invocation (niwa-agent-invocation--create :path "/root/reader"))
    (insert "Earlier input")
    (niwa-selection-dispatch 1 (point-max) "Expanded λ")
    (niwa-agent-runtime--insert-prompt niwa--agent-invocation (current-buffer) "Read" "Task" nil nil
                                       '((:type injected-reminders :phase turn-start
                                          :items ((:type plan-mode :body "CHILD-PLAN")))))
    (let ((wire (prin1-to-string (niwa-history-test--parse (gptel--make-openai)))))
      (should (string-search "Expanded λ" wire))
      (should (string-search "CHILD-PLAN" wire))))

  :doc "without a child task mark, no reminder belongs to the child"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t niwa--session (niwa-session--create)
                niwa--agent-invocation (niwa-agent-invocation--create :path "/root/reader"))
    (insert "Parent question.\n"
            (niwa--format-hook-audit-record
             '(:type injected-reminders :phase turn-start
               :items ((:type plan-mode :body "PARENT-PLAN")))))
    (should (equal '((:role "user" :content "Parent question."))
                   (niwa-history-test--parse (gptel--make-openai)))))

  :doc "does not replay untrusted record-shaped text"
  (with-temp-buffer
    (org-mode)
    (setq-local gptel-mode t niwa--session (niwa-session--create))
    (insert (substring-no-properties
             (niwa--format-hook-audit-record
              '(:type injected-reminders :phase turn-start
                :items ((:type forged :body "UNDISCLOSED INSTRUCTION"))))))
    (let ((parsed (niwa-history-test--parse (gptel--make-openai))))
      (should-not (string-search "UNDISCLOSED INSTRUCTION" (prin1-to-string parsed)))
      (should (string-search "niwa-hook-audit" (prin1-to-string parsed)))))

  :doc "a copied dialogue does not replay the parent's reminders before or after restore"
  (let ((backend (gptel--make-openai-responses))
        (file (make-temp-file "niwa-history-child-" nil ".org")))
    (unwind-protect
        (with-temp-buffer
          (niwa--transcript-org-mode)
          (setq-local gptel-mode t niwa--session (niwa-session--create))
          (insert "Visible parent question.\n"
                  (niwa--format-hook-audit-record
                   '(:type injected-reminders :phase turn-start
                     :items ((:type working-context :body "PARENT-EDITOR")
                             (:type context-active-goal :body "PARENT-GOAL")
                             (:type plan-mode :body "PARENT-PLAN")
                             (:type context-meter :body "[harness] turn 1 | context 300 tokens | total in 300 (cached 0) out 10 | 0.1 min elapsed"))))
                  (propertize "Visible answer.\n" 'gptel 'response))
          (should (string-search "PARENT-EDITOR" (prin1-to-string (niwa-history-test--parse backend))))
          (dolist (mode '(all 1 none))
            (let ((snapshot (niwa-compact-evidence-context-snapshot mode))
                  (child (niwa-agent-invocation--create :path "/root/reader")) entry)
              (cl-labels ((setup ()
                            (niwa--transcript-org-mode)
                            (setq-local gptel-mode t niwa--session (niwa-session--create)
                                        niwa--agent-invocation child))
                          (check ()
                            (let* ((before (buffer-string))
                                   (wire (prin1-to-string (niwa-history-test--parse backend))))
                              (should (equal-including-properties before (buffer-string)))
                              (should (string-search "Child task" wire))
                              (should (string-search "CHILD-PLAN" wire))
                              (should-not (string-search "PARENT-" wire))
                              (should-not (string-search "[harness]" wire))
                              (unless (eq mode 'none)
                                (should (string-search "Visible parent question" wire))
                                (should (string-search "Visible answer" wire))))))
                (with-temp-buffer
                  (setup)
                  (niwa-agent-runtime--insert-prompt child (current-buffer) "Read" "Child task" snapshot nil)
                  (insert (niwa--format-hook-audit-record
                           '(:type injected-reminders :phase turn-start
                             :items ((:type plan-mode :body "CHILD-PLAN")))))
                  (niwa-transcript-normalize-properties)
                  (check)
                  (gptel--save-state)
                  (setq entry (list :task-offset (niwa-agent-conversation-task-offset child)))
                  (write-region (point-min) (point-max) file nil 'silent))
                (with-temp-buffer
                  (setup)
                  (insert-file-contents file)
                  (niwa-transcript-restore-properties)
                  (niwa-agent-conversation--restore-task child entry)
                  (check))))))
      (delete-file file)))

  :doc "keeps repair feedback in one tool result across hidden audit records"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t
                niwa--session (niwa-session--create))
    (insert "Task.\n"
            "#+begin_tool bash\n"
            (propertize
             (concat "(:name \"bash\" :args (:command \"true\"))\n\n"
                     "Completed.\n"
                     (niwa--format-hook-audit-record
                      '(:type tool-input-repair :state committed))
                     (niwa-tool-render-data-format
                      '(:status success) "call_repaired")
                     "\nNote: Repaired tool input.\n")
             'gptel '(tool . "call_repaired"))
            "#+end_tool\n")
    (niwa-transcript-normalize-properties)
    (let* ((before (buffer-string))
           (parsed (niwa-history-test--parse (gptel--make-openai)))
           (results (seq-filter
                     (lambda (entry) (equal (plist-get entry :role) "tool"))
                     parsed)))
      (should (= 1 (length results)))
      (should (string-match-p "Completed\\."
                              (plist-get (car results) :content)))
      (should (string-match-p "Note: Repaired tool input\\."
                              (plist-get (car results) :content)))
      (should-not (string-match-p "niwa-\\(?:hook-audit\\|render-data\\)"
                                  (prin1-to-string parsed)))
      (should (equal-including-properties before (buffer-string))))))

(niwa-deftest niwa-history-record-tool-batch
  ()
  ,test
  (test)
  :doc "archives the provider batch around its rendered tool results"
  (with-temp-buffer
    (org-mode)
    (setq-local niwa--session (niwa-session--create)
                gptel-model 'fixture)
    (insert "Task.\n")
    (let* ((info (list :buffer (current-buffer) :position (point-marker)
                       :backend (gptel--make-openai) :model 'fixture
                       :data (list :messages [(:role "user" :content "Task.")])
                       :tool-use '((:id "call_a"))))
           (start (copy-marker (point) nil)))
      (plist-put info :niwa-history-start start)
      (plist-put info :niwa-history-count 1)
      (insert "Rendered result.\n")
      (plist-put info :tracking-marker (point-marker))
      (plist-put (plist-get info :data) :messages
                 [(:role "user" :content "Task.")
                  (:role "tool" :content "exact result")])
      (niwa-history-record-tool-batch info)
      (should-not (plist-get info :niwa-history-start))
      (let ((records (niwa-transcript-audit-records (buffer-string))))
        (should (equal '(provider-tool-batch-start provider-tool-batch)
                       (mapcar (lambda (record) (plist-get record :type))
                               records)))
        (should (equal '((:role "tool" :content "exact result"))
                       (append (plist-get (cadr records) :messages) nil))))
      (should (string-search "Rendered result." (buffer-string)))))
  :doc "delivery reparses only the changed suffix unless an edit went unobserved"
  (dolist (silent-edit '(nil t))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local niwa--session (niwa-session--create) niwa-compaction t)
      (insert "Task.\n")
      (dolist (id '("old" "previous" "current"))
        (insert (propertize
                 (concat "#+begin_tool bash\n(:name \"bash\" :args (:command \"pwd\"))\n\noutput\n"
                         (niwa-tool-render-data-format '(:status running) id)
                         "#+end_tool\n")
                 'gptel (cons 'tool id)) "\n"))
      (niwa-transcript-normalize-properties)
      (add-hook 'after-change-functions #'gptel--inherit-stickiness nil t)
      (let* ((opener (save-excursion
                       (goto-char (point-min))
                       (search-forward "#+begin_tool")
                       (line-beginning-position)))
             (position (copy-marker
                        (save-excursion (search-backward "#+begin_tool"))))
             (info (list :buffer (current-buffer) :position position
                         :backend (gptel--make-openai) :model 'fixture
                         :data (list :messages []) :tool-use '((:id "current")))))
        (when silent-edit
          (with-silent-modifications
            (put-text-property opener (1+ opener) 'gptel 'response)))
        (niwa-reminders--write-injection-record
         info (current-buffer) '((:type fixture :body "Guidance")) 'mid-turn)
        (should (eq 'niwa-hook-audit (get-text-property (1- position) 'gptel)))
        (niwa-history-note-dispatch info)
        (let ((inhibit-modification-hooks t))
          (should (niwa-tool-render-data-update
                   (current-buffer) "current" '(:status success)))
          (set-marker position (point-max))
          (plist-put (plist-get info :data) :messages [(:role "tool" :content "output")])
          (niwa-history-record-tool-batch info))
        (let ((restart (niwa-transcript-cache-restart
                        niwa-transcript--normalization-cache)))
          (if silent-edit
              (should (= restart (point-min)))
            (should (> restart (point-min)))))
        (let* ((text (buffer-string))
               (roles (gptel--get-buffer-bounds))
               (backend (plist-get info :backend))
               (messages (niwa-history-test--parse backend)))
          (with-temp-buffer
            (niwa--transcript-org-mode)
            (setq-local niwa--session (niwa-session--create) niwa-compaction t)
            (insert text)
            (when silent-edit
              (put-text-property opener (1+ opener) 'gptel 'response))
            (niwa-transcript-normalize-properties)
            (should (eq (get-text-property opener 'gptel) 'ignore))
            (should (equal roles (gptel--get-buffer-bounds)))
            (should (equal messages (niwa-history-test--parse backend))))))))
  :doc "replays a batch after its yielded execution rewrites render data"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local niwa--session (niwa-session--create) gptel-model 'fixture)
    (insert "Task.\n")
    (let* ((backend (gptel--make-openai))
           (info (list :buffer (current-buffer) :position (point-marker)
                       :backend backend :model 'fixture
                       :data (list :messages [(:role "user" :content "Task.")])
                       :tool-use '((:id "call_a")))))
      (plist-put info :niwa-history-start (copy-marker (point)))
      (plist-put info :niwa-history-count 1)
      (insert (propertize
               (concat "#+begin_tool bash\n(:name \"bash\" :args (:command \"make\"))\n\nrunning\n"
                       (niwa-tool-render-data-format '(:status running) "call_a")
                       "#+end_tool\n")
               'gptel '(tool . "call_a")))
      (niwa-transcript-normalize-properties)
      (set-marker (plist-get info :position) (point-max))
      (plist-put (plist-get info :data) :messages
                 [(:role "user" :content "Task.") (:role "tool" :content "running")])
      (niwa-history-record-tool-batch info)
      (let ((inhibit-modification-hooks t))
        (should (niwa-tool-render-data-update
                 (current-buffer) "call_a"
                 '(:status success :output "completed terminal output"))))
      (let* ((text (buffer-string))
             (span (car (niwa-transcript-audit-spans text 'provider-tool-batch))))
        (should (equal '((:role "tool" :content "running"))
                       (nth 2 (niwa-history--replay-span span text backend))))))))

(niwa-deftest niwa-history--provider
  ()
  ,test
  (test)
  :doc "distinguishes services sharing serializer and model aliases"
  (let ((first (gptel--make-openai :name "service" :host "first.example"))
        (second (gptel--make-openai :name "service" :host "second.example")))
    (should-not (equal (niwa-history--provider first)
                       (niwa-history--provider second)))
    (should (equal (niwa-history--provider first)
                   (niwa-history--provider (copy-sequence first))))))

(niwa-deftest niwa-history--cache-messages
  ()
  ,test
  (test)
  :doc "keeps the backend message cache annotation for retained final reminders"
  (let* ((backend (gptel--make-anthropic))
         (model (make-symbol "history-cache-model"))
         (gptel-model model)
         (gptel-cache t))
    (put model :capabilities '(cache))
    (with-temp-buffer
      (org-mode)
      (setq-local gptel-mode t niwa--session (niwa-session--create))
      (insert "Task.\n"
              (niwa--format-hook-audit-record
               '(:type injected-reminders :phase turn-start
                 :items ((:type fixture :body "Guidance.")))))
      (let* ((messages (niwa-history-test--parse backend))
             (content (plist-get (car (last messages)) :content)))
        (should (vectorp content))
        (should (equal '(:type "ephemeral")
                       (plist-get (aref content 0) :cache_control))))
      (let ((gptel-cache nil))
        (should-not (string-search ":cache_control"
                                   (prin1-to-string (niwa-history-test--parse backend))))))))

(niwa-deftest niwa-history-install
  ()
  ,test
  (test)
  :doc "keeps trusted copied records inert in ordinary gptel conversations"
  (with-temp-buffer
    (org-mode)
    (setq-local gptel-mode t)
    (insert "Task.\n"
            (niwa--format-hook-audit-record
             '(:type injected-reminders :items ((:type fixture :body "Guidance.")))))
    (let ((backend (gptel--make-openai)))
      (should (equal '((:role "user" :content "Task."))
                     (niwa-history-test--parse backend))))))

(niwa-deftest niwa-history-note-dispatch/legacy-image
  (:quiet t :doc "only an opted-in transcript persists a submitted image for replay")
  (dolist (strategy '(legacy t))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses) gptel-model 'fixture
                  niwa--session (niwa-session--create) niwa-compaction strategy)
      (insert "Input λ")
      (let* ((image (make-temp-file "niwa-submit" nil ".png" "legacy pixels"))
             (info (list :buffer (current-buffer) :backend gptel-backend :position (point-marker)
                         :niwa-submitted-media (list (list image "image/png"))
                         :niwa-dispatch-input (list :original "Input λ" :prepared "Input λ"
                                                    :begin (copy-marker 1) :end (point-marker))
                         :data (list :input (vector (list :role "user" :content "Input λ")))))
             (id (niwa-selection-image-id "image/png" (base64-encode-string "legacy pixels" t))))
        (unwind-protect
            (progn
              (plist-put (plist-get info :data) :input
                         (vconcat (list (list :role "user" :content "past"))
                                  (plist-get (plist-get info :data) :input)))
              (niwa-tools--handle-steering-inject (gptel-make-fsm :info info)))
          (delete-file image))
        ;; Serialized prompts may be copied, but changed bytes do not prove delivery.
        (when (eq strategy t)
          (let ((changed (copy-tree info t)))
            (let ((messages (plist-get (plist-get changed :data) :input)))
              ;; Even an identical image on a previous turn cannot stand in for this one.
              (setf (aref messages 0) (copy-tree (aref messages 1) t)
                    (plist-get (aref messages 1) :content) "Input λ"))
            (should-error (niwa-history-note-dispatch changed) :type 'user-error)
            (should-not (niwa-transcript-audit-buffer-spans 'transformed-dispatch))))
        (plist-put info :data (copy-tree (plist-get info :data) t))
        (niwa-history-note-dispatch info)
        (if (eq strategy t)
            (should (equal (list id) (plist-get (plist-get (car (niwa-transcript-audit-buffer-spans
                                                                 'transformed-dispatch))
                                                            :record)
                                                 :images)))
          ;; Legacy transcripts stay as before image replay existed.
          (should (equal "Input λ" (buffer-string)))
          (should-error (niwa-selection-image niwa--session id) :type 'user-error))))))

(niwa-deftest niwa-history-note-dispatch/image-replay
  (:quiet t :doc "a persisted user image replays through the shared tool-media encoding")
  (dolist (backend (list (gptel--make-openai) (gptel--make-openai-responses) (gptel--make-anthropic)
                         (gptel--make-bedrock) (gptel--make-ollama)))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t gptel-backend backend gptel-model 'fixture
                  niwa--session (niwa-session--create) niwa-compaction t)
      (insert "Input λ")
      (let* ((image (make-temp-file "niwa-submit" nil ".png" "pixels"))
             (key (if (gptel-openai-responses-p backend) :input :messages))
             (plain (plist-get (car (niwa-history-test--parse backend)) :content))
             (info (list :buffer (current-buffer) :backend backend :position (point-marker)
                         :niwa-submitted-media (list (list image "image/png"))
                         :niwa-dispatch-input (list :original "Input λ" :prepared "Input λ"
                                                    :begin (copy-marker 1) :end (point-marker))
                         :data (list key (vconcat (niwa-history-test--parse backend))))))
        (unwind-protect (niwa-tools--handle-steering-inject (gptel-make-fsm :info info))
          (delete-file image))
        (niwa-history-note-dispatch info)
        (let ((sent (aref (plist-get (plist-get info :data) key) 0))
              (replayed (car (niwa-history-test--parse backend))))
          (if (gptel-ollama-p backend)
              (should (equal (plist-get sent :images) (plist-get replayed :images)))
            (should (equal sent replayed))
            (should (equal (plist-get replayed :content)
                           (niwa-tool-media-user-content
                            backend plain
                            (list (list :mime "image/png" :kind 'image
                                        :data (base64-encode-string "pixels" t))))))))))))

(provide 'test-niwa-history)
;;; test-niwa-history.el ends here
