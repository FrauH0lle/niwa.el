;;; test-niwa-reminder-memory.el --- Retained memory tests -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise automatic index delivery using only temporary fixture roots.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'gptel-openai)
(require 'niwa-agents)
(require 'niwa-context-delivery)
(require 'niwa-coordination)
(require 'niwa-history)
(require 'niwa-presets)
(require 'niwa-reminders)
(require 'niwa-system)
(require 'niwa-tool-render-data)
(require 'niwa-roster-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-roster-test-support"))

(niwa-deftest niwa-context-delivery--previous/memory ()
  ,test
  (test)
  :doc "acknowledges a memory reminder co-delivered with a separate meter"
  (with-temp-buffer
    (let* ((gptel--known-backends nil)
           (backend (gptel-make-openai "memory" :key "fixture" :models '(fixture)))
           (entries '((:type context-memory :body "fixture memory")
                      (:type context-meter :body
                       "[harness] turn 1 | context 30 tokens | total in 35 (cached 0) out 4 | 0.1 min elapsed")))
           (record (list :type 'injected-reminders :state-prefix "live" :items entries))
           (messages (vconcat (niwa-context-delivery-state-messages backend record)
                              (niwa-history-reminder-messages backend (cdr entries)))))
      (niwa-context-delivery-admit "/root" 0 (list (aref messages 0)) record)
      (should (= (length messages) 2))
      (insert (niwa--format-hook-audit-record record))
      (should (equal '((context-memory . "fixture memory"))
                     (niwa-context-delivery--previous
                      '(context-memory) (list :messages messages)))))))

(niwa-deftest niwa-context-delivery/memory-presets (:quiet t)
  ,test
  (test)
  :doc "both presets deliver indexes, restore after compaction and read topics only on demand"
  (niwa-roster-test--with-engines
    (let* ((niwa-memory-dirs '(".agents/memory/"))
           (dir (file-name-concat root ".agents/memory"))
           (index (file-name-concat dir "MEMORY.md"))
           (topic (file-name-concat dir "topic.md"))
           (index-key (symbol-function 'niwa-system--memory-index-key))
           (read-file (symbol-function 'insert-file-contents))
           (heading "## Memory\n")
           (unavailable "Index currently unavailable.")
           (probes 0) reads deny-index)
      (make-directory dir t)
      (with-temp-file topic (insert "FIXTURE-TOPIC-BODY"))
      (niwa-tool-render-data-install-provider-adapter)
      (unwind-protect
          (cl-flet ((send (prompt)
                      (let ((input (nth 1 (niwa-roster-test--turn prompt nil))))
                        (substring input (should (string-search prompt input)))))
                    (restored (index-name input result prompt)
                      (let ((wire (if (eq engine 'acp) result input)))
                        (should (= 1 (1- (length (split-string wire index-name)))))
                        (if (eq engine 'acp)
                            (should (string-search index-name wire (should (string-search "compactContext" wire))))
                          (should (< (should (string-search index-name wire))
                                     (should (string-search "Initial inspection complete." wire))
                                     (should (string-search prompt wire))))))))
            (cl-letf (((symbol-function 'niwa-system--memory-index-key)
                       (lambda (path)
                         (should (equal path index))
                         (cl-incf probes)
                         (funcall index-key path)))
                      ((symbol-function 'insert-file-contents)
                       (lambda (path &rest args)
                         (when (equal path index)
                           (push path reads)
                           (when deny-index (signal 'file-error (list "Permission denied" path))))
                         (when (equal path topic) (push path reads))
                         (apply read-file path args))))
              (niwa-preset-apply 'niwa-standard)
              (let ((first (nth 1 (niwa-roster-test--turn "Start without an index." nil))))
                (should (string-search "Start without an index." first))
                (should-not (string-search heading first)))
              (should-not reads)
              (with-temp-file index (insert "- [FIXTURE-INDEX](topic.md) - summary-only"))
              (setq probes 0)
              (niwa-preset-apply 'niwa-minimal)
              ;; A preset switch changes gptel's system directive and rebuilds the prefix.
              (let ((minimal (nth 1 (niwa-roster-test--turn "Use the index in Minimal." nil))))
                (when (eq engine 'gptel)
                  (should (< (should (string-search heading minimal))
                             (should (string-search "Use the index in Minimal." minimal)))))
                (should (string-search heading minimal))
                (should (string-search "[FIXTURE-INDEX](topic.md)" minimal))
                (should (string-search "memory://local-agents/" minimal))
                (should-not (string-search "summary-only" minimal))
                (should-not (string-search "FIXTURE-TOPIC-BODY" minimal)))
              (should (> probes 0))
              (should (equal reads (list index)))
              (setq probes 0 reads nil)
              (pcase-let ((`(,_ ,input ,result ,_ (,reply))
                           (niwa-roster-test--turn
                            "Explicitly read the preference after compaction."
                            '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"memory://local-agents/topic.md\")"))
                            t)))
                (restored "FIXTURE-INDEX" input result "Explicitly read the preference after compaction.")
                (should (string-search "FIXTURE-TOPIC-BODY" reply)))
              (should (> probes 0))
              (should-not (member index reads))
              (setq probes 0 reads nil)
              (niwa-preset-apply 'niwa-standard)
              (should-not (string-search heading (send "Keep the same index in Standard.")))
              (with-temp-file index (insert "- [FIXTURE-STANDARD](topic.md) - summary-only"))
              (let ((first (send "Use relevant preferences.")))
                (should (string-search heading first))
                (should (string-search "FIXTURE-STANDARD" first))
                (should (string-search "ignore memory, neither use nor mention it" first))
                (should-not (string-search "FIXTURE-TOPIC-BODY" first))
                (should (> probes 0))
                (should (equal reads (list index))))
              (should-not (string-search "ignore memory"
                                         (niwa-system-build-prompt 'standard :retained t :session session)))
              (let ((second (nth 1 (niwa-roster-test--turn "Continue unchanged." nil))))
                (should (= (if (eq engine 'acp) 0 1)
                           (1- (length (split-string second "FIXTURE-STANDARD")))))
                (should-not (string-search heading second (should (string-search "Continue unchanged." second)))))
              (should (equal reads (list index)))
              (with-temp-file index (insert "- [FIXTURE-REVISED](topic.md) - summary-only"))
              ;; Simulate transient read failure without changing the new index's metadata.
              (setq deny-index t)
              (let ((input (send "Continue while the index is unreadable.")))
                (should (string-search heading input))
                (should (string-search unavailable input))
                (should-not (string-search "None currently available or active." input))
                (should-not (string-search "FIXTURE-STANDARD" input)))
              (should-not (string-search heading (send "Retry while the index is unreadable.")))
              (should (equal reads (list index index index)))
              (setq deny-index nil)
              (let ((recovered (send "Continue after the read recovers.")))
                (should (string-search "FIXTURE-REVISED" recovered))
                (should-not (string-search unavailable recovered)))
              (pcase-let ((`(,_ ,input ,result ,_ ,_)
                           (niwa-roster-test--turn "Continue after context loss."
                                                  '(("read" :file_path "tools://")) t)))
                (should-not (string-search "FIXTURE-STANDARD" input))
                (should-not (string-search "FIXTURE-STANDARD" result))
                (when (eq engine 'acp) (should-not (string-search "FIXTURE-REVISED" input)))
                (restored "FIXTURE-REVISED" input result "Continue after context loss."))
              (with-temp-file index (insert "\n"))
              (let ((cleared (send "Continue after the index becomes blank.")))
                (should (string-match-p
                         (rx "## Memory\n" (+ nonl) "\n\nNone currently available or active.\n</system-reminder>")
                         cleared))
                (should-not (string-search "FIXTURE-REVISED" cleared)))
              (delete-file index)
              (pcase-let ((`(,_ ,input ,_ ,_ (,reply))
                           (niwa-roster-test--turn
                            "Read the topic after the blank index is removed."
                            '(("read" :file_path "memory://local-agents/topic.md")))))
                (should-not (string-search heading input
                                           (should (string-search "Read the topic after" input))))
                (should (string-search "FIXTURE-TOPIC-BODY" reply)))))
        (niwa-tool-render-data-uninstall-provider-adapter)))))

(niwa-deftest niwa-context-delivery-stage/memory-audience (:quiet t)
  ,test
  (test)
  :doc "limits memory to selected roles and does not reuse unrestricted roots for Inbox tasks"
  (let* ((root (make-temp-file "niwa-memory-audience-" t))
         (project (file-name-as-directory (file-name-concat root "project")))
         (local (file-name-concat project ".agents/memory"))
         (escape (file-name-concat project ".niwa/memory"))
         (global (file-name-concat root "global"))
         (niwa-memory-dirs (list ".agents/memory/" ".niwa/memory/" global))
         (workspace (niwa-workspace--create :type 'project :id project :root project :name "memory"))
         (session (niwa-session-create "memory" workspace))
         (niwa-context-components '(memory)))
    (unwind-protect
        (progn
          (dolist (dir (list local escape global)) (make-directory dir t))
          (with-temp-file (file-name-concat local "MEMORY.md") (insert "- [PROJECT-INDEX](topic.md) - private"))
          (with-temp-file (file-name-concat global "MEMORY.md") (insert "- [GLOBAL-INDEX](topic.md) - private"))
          (make-symbolic-link (file-name-concat global "MEMORY.md")
                              (file-name-concat escape "MEMORY.md"))
          (with-temp-buffer
            (setq-local niwa--session session)
            (setq-local default-directory project)
            (cl-flet ((stage (&optional role)
                        (let ((niwa--agent-invocation
                               (when role (niwa-agent-invocation--create
                                           :agent (niwa-agent-get role) :path "/root/worker")))
                              (fsm (gptel-make-fsm :info (list :buffer (current-buffer)))))
                          (niwa-context-delivery-stage fsm)
                          (plist-get
                           (cl-find 'context-memory (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)
                                    :key (lambda (item) (plist-get item :type)))
                           :body))))
              (should (string-search "GLOBAL-INDEX" (stage)))
              (should (string-search "PROJECT-INDEX" (stage 'worker)))
              (dolist (role '(explorer verifier reviewer))
                (should-not (stage role)))
              (niwa-coordination-register-task workspace (niwa-session-session-id session) t)
              (should (niwa-coordination-externally-triggered-p session))
              (dolist (role '(nil worker))
                (let ((memory (stage role)))
                  (should (string-search "PROJECT-INDEX" memory))
                  (should (string-search "read-only in this Inbox-triggered task" memory))
                  (should-not (string-search "niwa://docs/memory.md" memory))
                  (should-not (string-search "GLOBAL-INDEX" memory))
                  (should-not (string-search escape memory)))))))
      (delete-directory root t))))

(provide 'test-niwa-reminder-memory)
;;; test-niwa-reminder-memory.el ends here
