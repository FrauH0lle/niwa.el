;;; test-niwa-admission-acceptance.el --- Session admission across engines -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the real composer, room and Inbox entry points.  Only the
;; provider and external delivery transports are fixtures.

;;; Code:

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'niwa-acp-turn)
(require 'niwa-agent-control)
(require 'niwa-claude-code)
(require 'niwa-collaboration)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-projection)
(require 'niwa-collaboration-transport)
(require 'niwa-hooks)
(require 'niwa-history-search)
(require 'niwa-connector-settings)
(require 'niwa-coordination)
(require 'niwa-journal-store)
(require 'niwa-memory-list)
(require 'niwa-mcp)
(require 'niwa-pending-inputs)
(require 'niwa-transcript-audit)
(require 'niwa-session-artifacts)
(require 'niwa-tool-fs-search)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-outbox)

(defconst niwa-admission-test--task "Inspect the acceptance fixture."
  "Identical task text submitted through all three input routes.")

(defun niwa-admission-test--trace-prompts (file)
  "Return the newline-terminated ACP session/prompt payloads logged in FILE."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-max))
      ;; A peer may still be appending the last frame.
      (when (search-backward "\n" nil t)
        (cl-loop for line in (split-string (buffer-substring-no-properties (point-min) (point)) "\n" t)
                 for frame = (json-parse-string line :object-type 'alist)
                 when (equal "session/prompt" (alist-get 'method frame))
                 collect (json-serialize (alist-get 'params frame)))))))

(niwa-deftest niwa-admission-test--trace-prompts ()
  ,test
  (test)
  :doc "returns earlier prompts while an ACP trace frame is partially written"
  (let ((file (make-temp-file "niwa-acp-trace-" nil ".jsonl"))
        (first "{\"text\":\"first\"}")
        (partial "{\"method\":\"session/prompt\",\"params\":{\"text\":"))
    (unwind-protect
        (progn
          (write-region (format "{\"method\":\"session/prompt\",\"params\":%s}\n%s" first partial)
                        nil file nil 'silent)
          (should (equal (list first) (niwa-admission-test--trace-prompts file)))
          (write-region "\"second\"}}\n" nil file t 'silent)
          (should (equal (list first "{\"text\":\"second\"}")
                         (niwa-admission-test--trace-prompts file)))
          (write-region (concat partial "\n") nil file t 'silent)
          (should-error (niwa-admission-test--trace-prompts file) :type 'json-end-of-file))
      (delete-file file))))

(defun niwa-admission-test--batches (calls)
  "Return CALLS as one batch of (NAME . ARGS) calls per model response.
CALLS is either one such batch or a list of batches."
  (if (and calls (consp (caar calls))) calls (and calls (list calls))))

(defun niwa-admission-test--call-id (batch index)
  "Return the tool call id for INDEX in model response BATCH."
  (if (zerop batch) (format "probe-%s" index) (format "probe-%s-%s" batch index)))

(defun niwa-admission-test--acp-script (calls)
  "Return the local peer script for the supplied tool CALLS.
See `niwa-admission-test--batches'; each batch is a later model response."
  (let ((batches (cl-loop for batch in (niwa-admission-test--batches calls) for n from 0
                          collect (vconcat
                                   (cl-loop for (name . args) in batch for i from 1
                                            collect `((name . ,name) (id . ,(niwa-admission-test--call-id n i))
                                                      (args . ,(cl-loop for (key value) on args by #'cddr
                                                                        collect (cons (intern (substring (symbol-name key) 1))
                                                                                      value)))))))))
    `(:meta ((responseText . "Fixture done")
             ,@(when batches `((toolBatches . ,(vconcat batches))))))))

(defmacro niwa-admission-test--with-engine (engine &rest body)
  "Run BODY in a real workspace with a fake provider for ENGINE."
  (declare (indent 1) (debug (form body)))
  `(niwa-inbox-test--with-workspace
     (let* ((acp-p (eq ,engine 'acp))
            (niwa-preset-extra-tool-specs '((niwa-standard read (:tool "delegate") (:tool "inbox"))))
            (trace (file-name-concat root "acp.jsonl"))
            (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
            (niwa-claude-code-directory (file-name-concat root "claude"))
            (acp--shutdown-grace-period 0)
            (niwa-collaboration--rooms (make-hash-table :test #'eq))
            (mcp-start (symbol-function 'niwa-mcp-start))
            (gptel-result (symbol-function 'gptel--process-tool-call))
            calls rosters results gptel-probe gptel-probe-fsm acp-probe-buffer)
       (cl-labels ((prompts () (if acp-p (niwa-admission-test--trace-prompts trace) payloads))
                   (gptel-transport (fsm)
                     ;; One batch of CALLS per model response of the same request FSM.
                     (let* ((info (gptel-fsm-info fsm))
                            (batches (niwa-admission-test--batches calls))
                            (n (or (plist-get info :acceptance-probed) 0)))
                       (if (and (< n (length batches))
                                (or (not gptel-probe) (eq fsm gptel-probe-fsm)
                                    (and (not gptel-probe-fsm) (funcall gptel-probe info))))
                           (let ((probe-calls (nth n batches)))
                             (when gptel-probe (setq gptel-probe-fsm fsm))
                             (niwa-coordination-test--transport fsm)
                             (push (mapcar #'gptel-tool-name (plist-get info :tools)) rosters)
                             (setf (gptel-fsm-info fsm) (plist-put info :acceptance-probed (1+ n)))
                             (run-at-time
                              0 nil
                              (lambda ()
                                (plist-put info :tool-use
                                           (cl-loop for (name . args) in probe-calls for i from 1
                                                    collect (list :name name :args args
                                                                  :id (niwa-admission-test--call-id n i))))
                                (gptel--fsm-transition fsm 'TOOL))))
                         (let ((niwa-coordination-test--answers '("Fixture done")))
                           (niwa-coordination-test--transport fsm))))))
         (cl-letf (((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                   ((symbol-function 'niwa-claude-code-launch)
                    (niwa-engine-test--claude-launch
                     (lambda (&rest _) (niwa-admission-test--acp-script calls))))
                   ((symbol-function 'gptel-curl-get-response) #'gptel-transport)
                   ((symbol-function 'gptel--url-get-response) #'gptel-transport)
                   ((symbol-function 'gptel--process-tool-call)
                    (lambda (fsm tool call result)
                      (when (or (not gptel-probe) (eq fsm gptel-probe-fsm))
                        (push (cons (plist-get call :name) (gptel--to-string result)) results))
                      (funcall gptel-result fsm tool call result)))
                   ((symbol-function 'niwa-mcp-start)
                    (lambda (schemas dispatch &rest args)
                      (when calls
                        (push (mapcar (lambda (schema) (plist-get schema :name))
                                      (append (funcall schemas) nil)) rosters))
                      (let ((buffer (current-buffer)))
                        (apply mcp-start schemas
                               (lambda (name arguments meta done)
                                 (funcall dispatch name arguments meta
                                          (lambda (result &optional error)
                                            (when (or (not acp-probe-buffer) (eq buffer acp-probe-buffer))
                                              (push (cons name (if (or error (eq t (plist-get result :isError)))
                                                                   (list 'error (or error result))
                                                                 (plist-get (aref (plist-get result :content) 0) :text)))
                                                    results))
                                            (funcall done result error)))) args))))
                   ((symbol-function 'niwa-collaboration--transport-send) #'ignore))
           (when acp-p
             (setq gptel-backend (niwa-claude-code-register)
                   gptel-model 'sonnet
                   niwa-launch-menu '((niwa-standard "Claude Code:sonnet"))))
           ,@body)))))

(defun niwa-admission-test--submit (workspace connection id author text state &optional thread)
  "Submit ID from AUTHOR with TEXT to WORKSPACE's CONNECTION; await STATE.
Use THREAD if supplied, else the fixture's default thread."
  (niwa-workspace-inbox-submit
   workspace connection `(:event-id ,id :thread-id ,(or thread "thread") :facts (:author ,author :body ,text)) #'ignore)
  (niwa-test--await 5 "Inbox event did not reach expected state"
    (let ((event (niwa-workspace-inbox-find-receipt workspace connection id)))
      (eq state (or (plist-get event :outcome) (plist-get event :phase)))))
  (niwa-workspace-inbox-find-receipt workspace connection id))

(defun niwa-admission-test--wait-turn (buffer marker payloads)
  "Wait for MARKER in a PAYLOADS reader and for BUFFER's turn to settle."
  (niwa-test--await 10 "Marker never reached the provider"
    (cl-some (lambda (payload) (string-search marker payload)) (funcall payloads)))
  (niwa-test--await 10 "Fixture turn did not settle" (not (niwa-turn-busy-p buffer))))

(defun niwa-admission-test--owner-send (buffer text)
  "Send TEXT through BUFFER's local owner composer."
  (with-current-buffer (buffer-local-value 'niwa--view-buffer buffer)
    (niwa-view-composer-replace text)
    (niwa-view-send)))

(defun niwa-admission-test--room (buffer)
  "Register a local synthetic room with a full-link teammate for BUFFER."
  (let* ((guests (make-hash-table :test #'eql))
         (room (list :room-id "acceptance-room" :data-buffer buffer :guests guests
                     :session (buffer-local-value 'niwa--session buffer))))
    (puthash 1 (list :name "Teammate" :guest-id "peer-one" :role 'full :writable t) guests)
    (puthash buffer room niwa-collaboration--rooms)
    room))

(defun niwa-admission-test--probes (root origin)
  "Return independent tool calls for ORIGIN confined to fixture ROOT."
  (let ((source (file-name-concat root (format "%s-source.txt" origin)))
        (bridge (file-name-concat root (format "%s-bridge.txt" origin)))
        (patch (file-name-concat root "patched.txt")))
    (write-region "READ-MARKER" nil source nil 'silent)
    (write-region "BRIDGE-MARKER" nil bridge nil 'silent)
    `(("read" :file_path ,source)
      ("apply-patch" :patch ,(format "*** Begin Patch\n*** Add File: %s\n+PATCH-MARKER\n*** End Patch\n" patch))
      ("bash" :command "printf BASH-MARKER" :description "Print inert acceptance marker")
      ("eval" :mode "live"
       :expression ,(format "(concat \"LIVE-MARKER \" (niwa-call-tool \"read\" :file_path %S))" bridge)))))

(defun niwa-admission-test--parity (engine)
  "Verify the same admitted task has the same tools on ENGINE."
  (niwa-admission-test--with-engine engine
    (let* ((receipt (niwa-admission-test--submit workspace connection "seed" "alice" "Bind the fixture." 'claimed))
           (buffer (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (patch (file-name-concat (niwa-workspace-root workspace) "patched.txt"))
           baseline)
      ;; Keep the bound session (and its Outbox capability) constant.
      (niwa-admission-test--wait-turn buffer "Bind the fixture." #'prompts)
      (let ((room (niwa-admission-test--room buffer)))
        (dolist (origin '(owner teammate inbox))
          (ert-info ((format "%s on %s" origin engine))
            (setq results nil rosters nil
                  calls (niwa-admission-test--probes (niwa-workspace-root workspace) origin))
            (let* ((session (buffer-local-value 'niwa--session buffer))
                   (turns (niwa-session-turn-count session))
                   (before (length (prompts))))
              (pcase origin
                ('owner (niwa-admission-test--owner-send buffer niwa-admission-test--task))
                ('teammate
                 (niwa-collaboration--handle-prompt room 1 (list :text niwa-admission-test--task))
                 (should (equal "acceptance-room" (plist-get (car (niwa-session-pending-follow-ups session)) :guest-room))))
                ('inbox (niwa-admission-test--submit workspace connection "repeat" "alice"
                                                     niwa-admission-test--task 'claimed)))
              (niwa-test--await 10 "The admitted origin did not finish one turn"
                (and (> (length (prompts)) before) (> (niwa-session-turn-count session) turns)
                     (not (niwa-turn-busy-p buffer))))
              (should (= (1+ turns) (niwa-session-turn-count session)))
              (should (string-search niwa-admission-test--task
                                     (nth (if acp-p before (- (length (prompts)) before 1)) (prompts))))
              (when (eq origin 'inbox)
                (should (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "repeat") :phase)))))
            (should (= 1 (length rosters)))
            (let ((names (sort (car rosters) #'string<)))
              (dolist (name '("read" "apply-patch" "bash" "eval"))
                (should (member name names)))
              (if baseline (should (equal baseline names)) (setq baseline names)))
            (should (= 4 (length results)))
            (dolist (pair '(("read" . "READ-MARKER") ("apply-patch" . "Applied patch: 1 change")
                            ("bash" . "BASH-MARKER")
                            ("eval" . "LIVE-MARKER")))
              (should (string-search (cdr pair) (cdr (assoc (car pair) results)))))
            (should (string-search "BRIDGE-MARKER" (cdr (assoc "eval" results))))
            (with-temp-buffer
              (insert-file-contents patch)
              (should (equal "PATCH-MARKER\n" (buffer-string))))
            (delete-file patch)))))))

(defun niwa-admission-test--memory (engine)
  "Check the memory surface of ordinary, Inbox, and delegated tasks on ENGINE."
  (niwa-admission-test--with-engine engine
    (let* ((project (file-name-concat (niwa-workspace-root workspace) ".niwa/memory"))
           (personal (file-name-concat root "personal/.agents/memory"))
           (linked (file-name-concat (niwa-workspace-root workspace) "linked-memory"))
           (linked-index (file-name-concat (niwa-workspace-root workspace) "linked-index"))
           (target (file-name-concat project "added.md"))
           (niwa-memory-dirs (list ".niwa/memory/" personal "linked-memory/" "linked-index/"
                                   (file-relative-name personal (niwa-workspace-root workspace))))
           (ordinary (niwa-coordination-chat workspace))
           (niwa-journal-max-age-days nil)
           (digest (niwa-journal-store-publish-digest
                    (niwa-workspace-root workspace)
                    (list :capture-id (make-string 64 ?a) :session "source-session"
                          :session-name "Source" :workspace (make-string 64 ?b)
                          :trigger 'session-end :segment 1 :source-revision (make-string 64 ?c)
                          :turns '(1) :turn-ids (list (make-string 64 ?d))
                          :created "2026-09-07T12:00:00Z" :model "provider:model")
                    "## Done\n- none\n\n## Learned\n- User: JOURNAL-ONLY (turn 1).\n\n## Surprised\n- none\n\n## Unfinished\n- none"))
           (evidence (concat "memory://journal/" (niwa-resource-encode-component (plist-get digest :file))))
           external-session)
      (dolist (entry `((,project "PROJECT-INDEX" "project.md" "PROJECT-TOPIC")
                       (,personal "PERSONAL-INDEX" "personal.md" "PERSONAL-TOPIC")))
        (pcase-let ((`(,dir ,index ,name ,text) entry))
          (make-directory dir t)
          (write-region (format "- [%s](%s) - summary" index name) nil
                        (file-name-concat dir "MEMORY.md") nil 'silent)
          (write-region text nil (file-name-concat dir name) nil 'silent)))
      (make-symbolic-link personal linked)
      (make-directory linked-index)
      (make-symbolic-link (file-name-concat personal "MEMORY.md")
                          (file-name-concat linked-index "MEMORY.md"))
      ;; Warm the prompt cache with ordinary scope before either restricted task.
      (dolist (origin '(ordinary inbox delegate))
        (ert-info ((format "%s on %s" origin engine))
          (setq results nil
                calls `(("read" :file_path "memory://global-agents/personal.md")
                        ("read" :file_path "memory://local-niwa/project.md")
                        ("read" :file_path "memory://")
                        ("glob" :pattern "*.md" :path "memory://")
                        ("grep" :pattern "TOPIC|JOURNAL-ONLY" :path "memory://" :output_mode "content")
                        ("read" :file_path ,evidence)
                        ("read" :file_path "memory://journal/")
                        ("grep" :pattern "JOURNAL-ONLY" :path "memory://journal/" :output_mode "content")
                        ("apply-patch" :patch
                         "*** Begin Patch\n*** Add File: memory://local-niwa/added.md\n+NEW-TOPIC\n*** End Patch")))
          (let* ((marker (format "MEMORY-PROBE-%s" origin))
                 (buffer
                  (pcase origin
                    ('ordinary
                     (let ((rewrite (symbol-function 'niwa-tool-fs-search--rewrite-resource-search-roots)))
                       (cl-letf (((symbol-function 'niwa-tool-fs-search--rewrite-resource-search-roots)
                                  (lambda (output roots &optional path-list-p separator)
                                    ;; Force the rejected symlink ahead of ripgrep's valid paths.
                                    (funcall rewrite
                                             (if path-list-p
                                                 (concat (file-name-concat linked-index "MEMORY.md") "\0" output)
                                               output)
                                             roots path-list-p separator))))
                         (niwa-admission-test--owner-send ordinary marker)
                         (niwa-admission-test--wait-turn ordinary marker #'prompts)))
                     ordinary)
                    ('inbox (niwa-coordination--live-buffer
                             (plist-get (niwa-admission-test--submit
                                         workspace connection "memory" "alice" marker 'claimed)
                                        :recipient)))
                    ('delegate (niwa-coordination--live-buffer
                                (plist-get (niwa-coordination-test--delegate external-session marker)
                                           :recipient-id)))))
                 (session (buffer-local-value 'niwa--session buffer)))
            (unless (eq origin 'ordinary)
              (niwa-admission-test--wait-turn buffer marker #'prompts))
            (should (= (length calls) (length results)))
            (let* ((first-prompt (cl-find-if (lambda (payload) (string-search marker payload))
                                             (if acp-p (prompts) (reverse (prompts)))))
                   (reads (mapconcat (lambda (pair) (format "%s" (cdr pair)))
                                     (assoc-delete-all "apply-patch" (copy-sequence results)) "\n"))
                   (patch-result (format "%s" (cdr (assoc "apply-patch" results))))
                   (glob-result (cdr (assoc "glob" results))))
              (should (string-search "PROJECT-INDEX" first-prompt))
              (should (string-search "PROJECT-TOPIC" reads))
              (should (stringp glob-result))
              (should-not (string-prefix-p "Error:" glob-result))
              (should (string-search "project.md" glob-result))
              (let ((matches (cl-find-if (lambda (pair) (and (equal (car pair) "grep")
                                                              (stringp (cdr pair))
                                                              (string-search "PROJECT-TOPIC" (cdr pair)))) results)))
                (should matches)
                (should-not (string-search "JOURNAL-ONLY" (cdr matches))))
              (if (eq origin 'ordinary)
                  (progn
                    (should (string-search "JOURNAL-ONLY" reads))
                    (should (string-search evidence reads))
                    (should (string-search "PERSONAL-INDEX" first-prompt))
                    (should (string-search "PERSONAL-INDEX" reads))
                    (should (string-search "PERSONAL-TOPIC" reads))
                    (should (string-search "personal.md" glob-result))
                    (should (string-search "Warning: Resource search" glob-result))
                    (should-not (string-search linked-index glob-result))
                    (should (string-search "Applied patch: 1 change" patch-result))
                    (should (file-exists-p target))
                    (delete-file target))
                (should-not (string-search "JOURNAL-ONLY" reads))
                (should-not (string-search "JOURNAL-ONLY" first-prompt))
                (should-not (string-search "PERSONAL-INDEX" first-prompt))
                (should-not (string-search personal first-prompt))
                (should-not (string-search "PERSONAL-INDEX" reads))
                (should-not (string-search "PERSONAL-TOPIC" reads))
                (should (string-search "Memory root is not configured" reads))
                (should-not (string-search "personal.md" (cdr (assoc "glob" results))))
                (should (string-search "Memory is read-only" patch-result))
                (should-not (file-exists-p target))
                (let ((context (list :workspace workspace :session session)))
                  (should-error (niwa-remember nil context) :type 'user-error)
                  (should-error (niwa-remember-drain context) :type 'user-error)
                  (with-temp-buffer
                    (niwa-memory-list-mode)
                    (setq-local niwa-cockpit--context context)
                    (let ((err (should-error (niwa-memory-list-accept) :type 'user-error)))
                      (should (string-search "Memory is read-only" (error-message-string err))))))))
            (when (eq origin 'inbox)
              (let ((id (niwa-session-session-id session)))
                (should (kill-buffer buffer))
                (setq external-session
                      (buffer-local-value 'niwa--session
                                          (niwa-coordination--session-buffer workspace id)))
                (should (niwa-session-p external-session))
                (should-not (eq session external-session))))))))))

(niwa-deftest niwa-coordination-externally-triggered-p (:quiet t)
  ,test
  (test)
  :doc "Expose and protect only project memory on gptel"
  (niwa-admission-test--memory 'gptel)
  :doc "Expose and protect only project memory on ACP"
  (niwa-admission-test--memory 'acp))

(defun niwa-admission-test--saved-history (engine)
  "Exercise saved-history reads and searches on ENGINE across both scopes."
  (niwa-admission-test--with-engine engine
    (let ((owner (niwa-coordination-chat workspace)))
      (niwa-admission-test--owner-send owner "SAVED-PROBE-PRIVATE")
      (niwa-admission-test--wait-turn owner "SAVED-PROBE-PRIVATE" #'prompts)
      (let* ((session (buffer-local-value 'niwa--session owner))
             (id (plist-get (cadar (niwa-session-prompt-index session)) :exchange-id)))
        (should (stringp id))
        (should (equal (niwa-history-search-read-evidence session (niwa-session-session-id session) id)
                       (concat "--- evidence item; provenance: user ---\nSAVED-PROBE-PRIVATE\n--- end evidence item ---\n\n"
                               "--- evidence item; provenance: assistant ---\nFixture done\n--- end evidence item ---"))))
      (let* ((receipt (niwa-admission-test--submit workspace connection "history" "alice" "SAVED-PROBE-INBOX" 'claimed))
             (inbox (niwa-coordination--live-buffer (plist-get receipt :recipient)))
             (peer-receipt (niwa-admission-test--submit workspace connection "peer" "alice" "SAVED-PROBE-PEER" 'claimed "peer-thread"))
             (peer (niwa-coordination--live-buffer (plist-get peer-receipt :recipient)))
             ids)
        (should-not (eq inbox peer))
        (niwa-admission-test--wait-turn inbox "SAVED-PROBE-INBOX" #'prompts)
        (niwa-admission-test--wait-turn peer "SAVED-PROBE-PEER" #'prompts)
        (dolist (buffer (list peer inbox owner))
          (with-current-buffer buffer
            (niwa-session-artifacts-save niwa--session buffer nil t)
            (push (niwa-session-session-id niwa--session) ids)))
        (pcase-let ((`(,private ,own ,same-scope) ids))
          (dolist (buffer (list owner inbox))
            (let* ((restricted (eq buffer inbox))
                   (marker (if restricted "Inbox history check" "Owner history check")))
              (setq results nil
                    calls `(("glob" :pattern "*" :path "workspace://history/")
                            ("grep" :pattern "SAVED-PROBE-" :path "workspace://history/" :output_mode "content")
                            ("read" :file_path ,(format "sessions://%s/history/root" private))))
              (niwa-admission-test--owner-send buffer marker)
              (niwa-admission-test--wait-turn buffer marker #'prompts)
              (should (= (length calls) (length results)))
              (let ((listed (cdr (assoc "glob" results)))
                    (matches (cdr (assoc "grep" results)))
                    (direct (format "%s" (cdr (assoc "read" results)))))
                (should (string-search own listed))
                (should (string-search same-scope listed))
                (should (string-search "SAVED-PROBE-INBOX" matches))
                (should (string-search "SAVED-PROBE-PEER" matches))
                (if restricted
                    (progn
                      (should-not (string-search private listed))
                      (should-not (string-search "SAVED-PROBE-PRIVATE" matches))
                      (should-not (string-search "SAVED-PROBE-PRIVATE" direct))
                      (should (string-search "Saved conversation is unavailable" direct)))
                  (should (string-search private listed))
                  (should (string-search "SAVED-PROBE-PRIVATE" matches))
                  (should (string-search "SAVED-PROBE-PRIVATE" direct)))))))))))

(niwa-deftest niwa-admission-saved-history (:quiet t)
  ,test
  (test)
  :doc "Keep owner history out of Inbox tool results on gptel"
  (niwa-admission-test--saved-history 'gptel)
  :doc "Keep owner history out of Inbox tool results on ACP"
  (niwa-admission-test--saved-history 'acp))

(defun niwa-admission-test--rejection (engine kind)
  "Refuse KIND of input before starting a turn on ENGINE."
  (niwa-admission-test--with-engine engine
    (when (eq kind 'author-veto)
      (niwa-workspace-inbox-commit-settings workspace connection (plist-put settings :source '("recording"))))
    (let* ((receipt (niwa-admission-test--submit workspace connection "seed" "alice" "Bind the fixture." 'claimed))
           (buffer (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (view (buffer-local-value 'niwa--view-buffer buffer))
           (session (buffer-local-value 'niwa--session buffer))
           (marker "WITHHELD-MARKER"))
      (niwa-admission-test--wait-turn buffer "Bind the fixture." #'prompts)
      (let ((before (length (prompts)))
            (turns (niwa-session-turn-count session)))
        ;; Hold the normal idle dispatch behind paused delivery.
        (niwa-admission-test--hold buffer t)
        (pcase kind
          ('room
           (let ((room (niwa-admission-test--room buffer)))
             (niwa-collaboration--handle-prompt room 1 (list :text marker))
             (should (niwa-session-pending-follow-ups session))
             (niwa-collaboration--stop-internal room 'revoked)))
          ('author-veto
           (niwa-admission-test--submit workspace connection "withheld" "alice" marker 'deliver)
           (niwa-test--await 5 "Withheld Inbox mail did not register a wake behind the hold"
             (niwa-agent-control-wake-pending-p session))
           (niwa-workspace-inbox-submit
            workspace connection `(:event-id "withheld" :thread-id "thread"
                                   :facts (:author "alice" :author_allowed :false :body ,marker)) #'ignore)
           (should (eq 'no-match (plist-get (niwa-workspace-inbox-find-receipt workspace connection "withheld") :outcome))))
          ('unmatched
           (niwa-workspace-inbox-write-settings
            workspace connection (niwa-recording-test--settings
                                  connection 'allow (plist-get (plist-get settings :inbox) :start_rules)
                                  '(:author "alice")))
           (should-not (plist-get (niwa-admission-test--submit workspace connection "withheld" "bob" marker 'no-match)
                                  :recipient))))
        (should (= before (length (prompts))))
        (niwa-admission-test--hold buffer nil)
        (niwa-view--drain-follow-up buffer)
        (niwa-pending-inputs--run-event-wake buffer)
        (niwa-test--await 10 "Dispatch did not settle" (not (niwa-turn-busy-p buffer)))
        (let ((after (list (length (prompts)) (niwa-session-turn-count session))))
          ;; The same provider is still reachable and cannot inherit held input.
          (niwa-admission-test--owner-send buffer "Allowed control.")
          (niwa-admission-test--wait-turn buffer "Allowed control." #'prompts)
          (should-not (cl-some (lambda (payload) (string-search marker payload)) (prompts)))
          (should-not (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "withheld") :phase)))
          (ert-info ((format "%s on %s: provider prompts and settled turns" kind engine))
            (should (equal (list before turns) after))))))))

(defun niwa-admission-test--report (engine)
  "Wake the idle owner from a worker report on ENGINE, without posting."
  (niwa-admission-test--with-engine engine
    (let* ((adapter (niwa-recording-test--start workspace connection))
           (receipt (niwa-admission-test--submit workspace connection "seed" "alice" "Bind the fixture." 'claimed))
           (chat (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (session (buffer-local-value 'niwa--session chat)))
      (niwa-admission-test--wait-turn chat "Bind the fixture." #'prompts)
      (should (eq 'allow (niwa-workspace-inbox-effective-permission workspace connection "thread")))
      (let* ((request (niwa-coordination-test--delegate session "Internal assignment."))
             (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
             (turns (niwa-session-turn-count session)))
        ;; The fixture provider's final response does not itself send a report.
        (niwa-coordination-report (buffer-local-value 'niwa--session task) "INTERNAL-REPORT-MARKER")
        (niwa-admission-test--wait-turn task "Internal assignment." #'prompts)
        (niwa-admission-test--wait-turn chat "INTERNAL-REPORT-MARKER" #'prompts)
        (should (= (1+ turns) (niwa-session-turn-count session)))
        (should-not (niwa-workspace-outbox-sends workspace))
        (should-not (niwa-recording-test--posts adapter))))))

(defun niwa-admission-test--shared-report (engine)
  "Receive one private report on ENGINE while a view link watches and a route exists."
  (niwa-admission-test--with-engine engine
    (let* ((adapter (niwa-recording-test--start workspace connection))
           (receipt (niwa-admission-test--submit workspace connection "seed" "alice"
                                                  "Bind a separate issue." 'claimed))
           (issue (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (route (niwa-workspace-inbox-thread-binding workspace connection "thread"))
           (chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (niwa-collaboration-relay-url "ws://fixture.invalid")
           (marker "PRIVATE-SHARED-REPORT")
           (niwa-pre-tool-use-functions
            (list (lambda (event)
                    (when (equal "delegate" (plist-get event :tool-name)) (setq calls nil))
                    nil)))
           frames room observer-error)
      (niwa-admission-test--wait-turn issue "Bind a separate issue." #'prompts)
      (should (equal (plist-get receipt :recipient) (plist-get route :session)))
      (should (eq 'allow (niwa-workspace-inbox-effective-permission workspace connection "thread")))
      (cl-letf (((symbol-function 'niwa-collaboration--transport-open)
                 (lambda (&rest _) 'fixture-transport))
                ((symbol-function 'niwa-collaboration--transport-stop) #'ignore)
                ((symbol-function 'niwa-collaboration--transport-send)
                 (lambda (_transport peer frame) (push (cons peer frame) frames) t))
                ((symbol-function 'niwa-collaboration--observer-failure)
                 (lambda (_room &optional error) (setq observer-error error))))
        (setq room (niwa-collaboration--start session chat))
        (unwind-protect
            (progn
              (niwa-collaboration--dispatch-frame
               room 1 (list :t "hello" :proto niwa-collaboration--protocol-version
                            :name "Viewer" :guestId "view-one"))
              (let ((welcome (cl-find "welcome" frames :test #'equal
                                      :key (lambda (entry) (plist-get (cdr entry) :t)))))
                (should (eql (car welcome) 1))
                (should (eq t (plist-get (cdr welcome) :readOnly)))
                (should-not (plist-get (cdr welcome) :commands)))
              (should-not (string-search marker (format "%S" frames)))
              (setq calls `(("delegate" :action "report" :summary ,marker)))
              (let* ((request (niwa-coordination-delegate session "Run and report privately."))
                     (id (plist-get request :id))
                     (task-id (plist-get request :recipient-id))
                     (task (niwa-coordination--live-buffer task-id)))
                (niwa-admission-test--wait-turn task "Run and report privately." #'prompts)
                (niwa-admission-test--wait-turn chat marker #'prompts)
                (niwa-test--await 5 "Connected viewer did not receive the later report"
                  (or observer-error
                      (cl-some (lambda (entry)
                                 (let* ((frame (cdr entry)) (record (plist-get frame :record)))
                                   (and (memq (car entry) '(0 1))
                                        (equal "record" (plist-get frame :t))
                                        (equal "report" (alist-get "mailType" record nil nil #'equal))
                                        (equal task-id (alist-get "sender" record nil nil #'equal))
                                        (equal marker (alist-get "text" record nil nil #'equal)))))
                               frames)))
                (should-not observer-error)
                (niwa-collaboration--dispatch-frame
                 room 1 '(:t "prompt" :text "Unauthorized viewer launch."))
                (niwa-coordination-replay session)
                (should-not (niwa-session-pending-follow-ups session))
                (should-not (niwa-turn-busy-p chat))
                (should (= 1 (niwa-session-turn-count session)))
                (should (= 1 (cl-count-if (lambda (prompt) (string-search marker prompt)) (prompts))))
                (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
                (should (= 1 (length (niwa-coordination-requests workspace))))
                (should (equal route (niwa-workspace-inbox-thread-binding workspace connection "thread")))
                (should-not (niwa-workspace-outbox-sends workspace))
                (should-not (niwa-recording-test--posts adapter))))
          (niwa-collaboration-stop-session chat))))))

(defun niwa-admission-test--blocked-assignment (engine)
  "Run a hook-stopped assignment and retry on ENGINE without a second report."
  (niwa-admission-test--with-engine engine
    (let* ((chat (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session chat))
           (blocked (file-name-concat (niwa-workspace-root workspace) "ran-command"))
           (command `(("bash" :command ,(concat "touch " (shell-quote-argument blocked))
                       :description "Run fixture build")))
           (blocker "Missing fixture build approval")
           (prefix (format "niwa [%s]: PreToolUse hook " (niwa-workspace-root workspace)))
           (expected (concat prefix "blocked: " blocker "\n" prefix "stopped the turn: " blocker "\n"))
           (stops 0)
           (niwa-pre-tool-use-functions
            (list (lambda (event)
                    (when (equal "bash" (plist-get event :tool-name))
                      (cl-incf stops)
                      (setq calls nil)
                      (list :continue nil :stop-reason blocker))))))
      (setq calls command)
      (let (request id task-id task diagnostic)
        (niwa-test--with-captured-messages diagnostic
          (setq request (niwa-coordination-test--delegate session "Run the fixture build.")
                id (plist-get request :id)
                task-id (plist-get request :recipient-id)
                task (niwa-coordination--live-buffer task-id))
          (niwa-admission-test--wait-turn task "Run the fixture build." #'prompts))
        (should (equal diagnostic expected))
        (ert-info ((format "Tool results: %S" results)) (should (= 1 stops)))
        (should-not (file-exists-p blocked))
        (niwa-admission-test--wait-turn chat blocker #'prompts)
        (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
        (let (kill-buffer-query-functions) (kill-buffer task))
        (setq task (niwa-coordination--session-buffer workspace task-id)
              calls command)
        (niwa-test--with-captured-messages diagnostic
          (niwa-admission-test--owner-send task "Retry the blocked build.")
          (niwa-admission-test--wait-turn task "Retry the blocked build." #'prompts))
        (should (equal diagnostic (concat (unless acp-p "Querying co-test...\n") expected)))
        (should (= 2 stops))
        (niwa-coordination-replay session)
        (with-current-buffer chat
          (should (= 1 (cl-count (format "report:%s" id) (niwa-transcript-audit-buffer-spans 'mailbox-receipt)
                                 :key (lambda (span) (plist-get (plist-get span :record) :id))
                                 :test #'equal))))
        (should (= 1 (niwa-session-turn-count session)))
        (should-not (file-exists-p blocked))))))

(niwa-deftest niwa-coordination-report/hook-stopped-assignment ()
  ,test
  (test)
  :doc "gptel reports the blocker once on the addressed route"
  (niwa-admission-test--blocked-assignment 'gptel)
  :doc "ACP reports the blocker once on the addressed route"
  (niwa-admission-test--blocked-assignment 'acp))

(defun niwa-admission-test--browser-outbox-receipt (chat id private deliver)
  "Connect CHAT's owner before DELIVER; check the receipt for ID, not PRIVATE."
  (let ((niwa-collaboration-relay-url "ws://fixture.invalid") sent)
    (cl-letf (((symbol-function 'niwa-collaboration--transport-open)
               (lambda (&rest _) 'fixture-transport))
              ((symbol-function 'niwa-collaboration--transport-stop) #'ignore)
              ((symbol-function 'niwa-collaboration--transport-send)
               (lambda (_transport peer frame) (push (cons peer frame) sent) t)))
      (let* ((room (niwa-collaboration--start (buffer-local-value 'niwa--session chat) chat))
             (hello (list :t "hello" :proto niwa-collaboration--protocol-version :name "Owner"
                          :writeToken (niwa-collaboration--base64url (plist-get room :write-token))
                          :ownerToken (niwa-collaboration--base64url (plist-get room :owner-token))))
             (frame (list :t "outbox-receipt" :id id))
             receipt stopped)
        (unwind-protect
            (progn
              (niwa-collaboration--dispatch-frame room 3 hello)
              (should (plist-get (gethash 3 (plist-get room :guests)) :owner))
              (should (plist-get room :snapshot-chunks))
              (should-not (string-search id (prin1-to-string sent)))
              (setq sent nil)
              (funcall deliver)
              (niwa-test--await 5 "The send's chat receipt was not saved"
                (eq t (plist-get (niwa-workspace-outbox-find-send
                                  (niwa-session-workspace (plist-get room :session)) id)
                                 :chat-receipt)))
              (niwa-test--await 5 "Connected owner did not receive the Outbox record"
                (setq receipt
                      (cl-loop for (peer . payload) in sent
                               for record = (plist-get payload :record)
                               when (and (memq peer '(0 3)) (equal "record" (plist-get payload :t))
                                         (equal id (alist-get "outboxId" record nil nil #'equal)))
                               return record)))
              (should (equal "Public reply sent." (alist-get "text" receipt nil nil #'equal)))
              (niwa-collaboration--dispatch-frame room 4 hello)
              (should (cl-loop for (peer . payload) in sent
                               thereis (and (= peer 4) (equal "snapshot-chunk" (plist-get payload :t))
                                            (member receipt (append (plist-get payload :records) nil)))))
              (should-not (string-search private (prin1-to-string sent)))
              (setq sent nil)
              (puthash 1 '(:name "Viewer") (plist-get room :guests))
              (puthash 2 '(:name "Full" :writable t) (plist-get room :guests))
              (dolist (peer '(1 2))
                (niwa-collaboration--guard-guest-frame room peer frame #'niwa-collaboration--dispatch-frame))
              (niwa-collaboration--guard-guest-frame room 3 '(:t "outbox-receipt" :id "not-in-room")
                                                     #'niwa-collaboration--dispatch-frame)
              (should (equal '("notice" "notice" "notice")
                             (mapcar (lambda (entry) (plist-get (cdr entry) :t)) sent)))
              (should-not (string-search private (prin1-to-string sent)))
              (setq sent nil)
              (niwa-collaboration--dispatch-frame room 3 frame)
              (should (equal '(3) (mapcar #'car sent)))
              (should (equal id (plist-get (cdar sent) :id)))
              (should (string-search private (plist-get (cdar sent) :text))))
          (niwa-test--with-captured-messages stopped
            (niwa-collaboration-stop-session chat)))
        (should (equal stopped (format "niwa: collaboration stopped for %s\n" (plist-get room :session-label))))
        (should-not (niwa-collaboration-room-summary chat))))))

(defun niwa-admission-test--outbox-receipt (engine &optional wait-for-chat)
  "Check ENGINE's receipt link, creating the chat late if WAIT-FOR-CHAT."
  (niwa-admission-test--with-engine engine
    (let ((chat (unless wait-for-chat (niwa-coordination-chat workspace)))
          (adapter (niwa-recording-test--start workspace connection)))
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-test--settings
                             connection (if wait-for-chat 'reviewed 'allow)
                             '((:name "alice" :when (:author "alice")))))
      (let* ((receipt (niwa-admission-test--submit workspace connection "reply-event" "alice" "Reply here." 'claimed))
             (writer (niwa-coordination--live-buffer (plist-get receipt :recipient)))
             (private "EXACT-PUBLIC-TEXT")
             (reply (niwa-workspace-outbox-stage
                     workspace connection "reply-event" private (plist-get receipt :recipient) "thread"))
             (id (plist-get reply :id))
             (mail-id (concat "outbox-receipt:" id))
             before)
        (niwa-admission-test--wait-turn writer "Reply here." #'prompts)
        (should-not (niwa-recording-test--posts adapter))
        (when chat (should-not (niwa-turn-busy-p chat)))
        (setq before (length (prompts)))
        (when wait-for-chat
          (niwa-workspace-outbox-approve workspace id (niwa-workspace-outbox-review-hash reply)))
        (if wait-for-chat
            (niwa-workspace-outbox-deliver workspace id adapter)
          (niwa-admission-test--browser-outbox-receipt
           chat id private (lambda () (niwa-workspace-outbox-deliver workspace id adapter))))
        (when wait-for-chat
          (niwa-test--await 5 "Receipt was not recorded for the sent reply"
            (eq 'pending (plist-get (niwa-workspace-outbox-find-send workspace id) :chat-receipt)))
          (niwa-workspace-outbox-replay workspace adapter connection)
          (should-not (plist-get (niwa-coordination--read workspace) :chat-id))
          (setq chat (niwa-coordination-chat workspace)))
        (niwa-test--await 5 "The chat did not display the Outbox receipt"
          (with-current-buffer (buffer-local-value 'niwa--view-buffer chat)
            (string-search "Public reply sent · Outbox" (buffer-string))))
        (niwa-test--await 5 "The chat receipt did not settle"
          (eq t (plist-get (niwa-workspace-outbox-find-send workspace id) :chat-receipt)))
        (niwa-workspace-outbox-replay workspace adapter connection)
        (should (= before (length (prompts))))
        (should-not (niwa-turn-busy-p chat))
        (should-not (niwa-agent-control-wake-pending-p (buffer-local-value 'niwa--session chat)))
        (should (= 1 (length (niwa-recording-test--posts adapter))))
        (with-current-buffer chat
          (should (= 1 (cl-count mail-id (niwa-transcript-audit-buffer-spans 'mailbox-receipt)
                                 :key (lambda (span) (plist-get (plist-get span :record) :id)) :test #'equal))))
        (with-current-buffer (buffer-local-value 'niwa--view-buffer chat)
          (goto-char (point-min))
          (should (search-forward "Public reply sent · Outbox" nil t))
          (should-not (string-search private (buffer-string)))
          (let (opened)
            (cl-letf (((symbol-function 'niwa-workspace-outbox-review)
                       (lambda (ws send-id) (setq opened (list ws send-id)))))
              (button-activate (button-at (1- (point)))))
            (should (equal opened (list workspace id)))))))))

(niwa-deftest niwa-workspace-outbox/chat-receipt ()
  ,test
  (test)
  :doc "gptel renders a receipt with no copy of the sent text"
  (niwa-admission-test--outbox-receipt 'gptel)
  :doc "ACP renders a receipt with no copy of the sent text"
  (niwa-admission-test--outbox-receipt 'acp)
  :doc "gptel records the receipt without starting a new workspace chat"
  (niwa-admission-test--outbox-receipt 'gptel t)
  :doc "ACP records the receipt without starting a new workspace chat"
  (niwa-admission-test--outbox-receipt 'acp t))

(niwa-deftest niwa-view--input-hint-display/issue-audience ()
  (niwa-admission-test--with-engine 'gptel
    (let* ((receipt (niwa-admission-test--submit workspace connection "issue-guidance" "alice" "Issue work." 'claimed))
           (task (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (view (buffer-local-value 'niwa--view-buffer task))
           (draft ">Private guidance draft\nDo not post."))
      (niwa-admission-test--wait-turn task "Issue work." #'prompts)
      (with-current-buffer (niwa-view-composer-buffer view)
        (goto-char (point-min))
        (let ((hint (get-text-property (line-beginning-position 2) 'display)))
          (should (stringp hint))
          (should (string-search (concat connection " / thread") hint))
          (should (string-search "Private guidance" hint)))
        (niwa-view-composer-insert draft nil view)
        (goto-char (1- (point-max)))
        (let ((point (point)) (window (selected-window)))
          (niwa-workspace-inbox-release workspace connection "thread")
          (should (= point (point)))
          (should (eq window (selected-window))))
        (should (equal draft (niwa-view-composer-draft-text view t)))
        (goto-char (point-min))
        (should-not (get-text-property (line-beginning-position 2) 'display)))
      (should-not (niwa-workspace-outbox-sends workspace)))))

(defun niwa-admission-test--outbox-observer (engine)
  "Check ENGINE's subscribed session receives the sent reply as context."
  (niwa-admission-test--with-engine engine
    (let* ((adapter (niwa-recording-test--start workspace connection))
           (chat (niwa-coordination-chat workspace))
           (observer-id (cdr (niwa-coordination-launch-task workspace "Reply observer" nil)))
           (observer (niwa-coordination--live-buffer observer-id))
           (receipt (niwa-admission-test--submit workspace connection "reply-event" "alice" "Reply here." 'claimed))
           (writer-id (plist-get receipt :recipient))
           (writer (niwa-coordination--live-buffer writer-id)))
      (niwa-admission-test--wait-turn writer "Reply here." #'prompts)
      (dolist (buffer (list observer chat))
        (niwa-workspace-inbox-set-observer workspace connection "thread"
                                          (niwa-session-session-id (buffer-local-value 'niwa--session buffer)) t))
      (let* ((text "POSTED-OBSERVER-CONTEXT")
             (id (plist-get (niwa-workspace-outbox-stage workspace connection "reply-event" text writer-id "thread") :id))
             (mail-id (concat "outbox-context:" id)))
        (niwa-workspace-outbox-deliver workspace id adapter)
        (niwa-admission-test--wait-turn observer text #'prompts)
        (niwa-test--await 5 "The chat did not display the Outbox receipt"
          (with-current-buffer (buffer-local-value 'niwa--view-buffer chat)
            (string-search "Public reply sent · Outbox" (buffer-string))))
        (niwa-workspace-outbox-replay workspace adapter connection)
        (should (= 1 (length (niwa-recording-test--posts adapter))))
        (with-current-buffer observer
          (should (= 1 (cl-count mail-id (niwa-transcript-audit-buffer-spans 'mailbox-receipt)
                                 :key (lambda (span) (plist-get (plist-get span :record) :id)) :test #'equal))))
        (dolist (buffer (list writer chat))
          (with-current-buffer buffer (should-not (string-search text (buffer-string)))))))))

(niwa-deftest niwa-workspace-outbox/observer-context ()
  ,test
  (test)
  :doc "gptel delivers read-only context to the observer once"
  (niwa-admission-test--outbox-observer 'gptel)
  :doc "ACP delivers read-only context to the observer once"
  (niwa-admission-test--outbox-observer 'acp))

(defun niwa-admission-test--outbox-copied-p (buffer mail-id)
  "Return non-nil when BUFFER's session committed MAIL-ID."
  (niwa-agent-control-mail-committed-p (buffer-local-value 'niwa--session buffer) mail-id))

(defun niwa-admission-test--outbox-fanout-failure (engine)
  "Check a failing observer mailbox on ENGINE leaves the healthy one delivered."
  (niwa-admission-test--with-engine engine
    (let* ((adapter (niwa-recording-test--start workspace connection))
           (broken-id (cdr (niwa-coordination-launch-task workspace "Broken observer" nil)))
           (healthy-id (cdr (niwa-coordination-launch-task workspace "Healthy observer" nil)))
           (broken (niwa-coordination--live-buffer broken-id))
           (healthy (niwa-coordination--live-buffer healthy-id))
           (receipt (niwa-admission-test--submit workspace connection "reply-event" "alice" "Reply here." 'claimed))
           (writer-id (plist-get receipt :recipient))
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           (fail t) diagnostic)
      (niwa-admission-test--wait-turn (niwa-coordination--live-buffer writer-id) "Reply here." #'prompts)
      (dolist (observer (list broken-id healthy-id))
        (niwa-workspace-inbox-set-observer workspace connection "thread" observer t))
      (let* ((text "FANOUT-OBSERVER-CONTEXT")
             (id (plist-get (niwa-workspace-outbox-stage workspace connection "reply-event" text writer-id "thread") :id))
             (mail-id (concat "outbox-context:" id)))
        (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                   (lambda (session record &rest args)
                     (when (and fail (equal broken-id (niwa-session-session-id session)))
                       (error "Injected mailbox commit failure"))
                     (apply enqueue session record args))))
          (niwa-test--with-captured-diagnostics diagnostic
            (niwa-workspace-outbox-deliver workspace id adapter)
            (niwa-test--await 10 "Healthy observer got no copy"
              (niwa-admission-test--outbox-copied-p healthy mail-id)))
          (should (equal diagnostic
                         (format "niwa [%s]: Outbox context for %s is pending: Injected mailbox commit failure\n"
                                 (niwa-workspace-root workspace) broken-id)))
          (should-not (niwa-admission-test--outbox-copied-p broken mail-id))
          (should (equal (list broken-id)
                         (mapcar #'car (plist-get (niwa-workspace-outbox-find-send workspace id) :pending-observers))))
          (setq fail nil)
          (niwa-workspace-outbox-replay workspace adapter connection))
        (niwa-test--await 10 "Replay did not deliver the failed copy"
          (niwa-admission-test--outbox-copied-p broken mail-id))
        (should-not (plist-get (niwa-workspace-outbox-find-send workspace id) :pending-observers))
        (dolist (observer (list healthy broken))
          (with-current-buffer observer
            (niwa-test--await 10 "Observer did not finish its turn"
              (and (> (niwa-session-turn-count niwa--session) 0) (not (niwa-turn-busy-p observer))))
            (should (= 1 (cl-count mail-id (niwa-transcript-audit-buffer-spans 'mailbox-receipt)
                                   :key (lambda (span) (plist-get (plist-get span :record) :id)) :test #'equal)))))
        (should (= 2 (cl-count-if (lambda (prompt) (string-search text prompt)) (prompts))))
        (should (= 1 (length (niwa-recording-test--posts adapter))))))))

(niwa-deftest niwa-workspace-outbox/observer-fanout-failure ()
  ,test
  (test)
  :doc "gptel keeps delivering to healthy observers past a failing mailbox"
  (niwa-admission-test--outbox-fanout-failure 'gptel)
  :doc "ACP keeps delivering to healthy observers past a failing mailbox"
  (niwa-admission-test--outbox-fanout-failure 'acp))

(defun niwa-admission-test--outbox-receipt-reopen (engine)
  "Check ENGINE retries a pending receipt when the existing chat resolves again."
  (niwa-admission-test--with-engine engine
    (let ((adapter (niwa-recording-test--start workspace connection)))
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-test--settings
                             connection 'reviewed '((:name "alice" :when (:author "alice")))))
      (let* ((receipt (niwa-admission-test--submit workspace connection "reply-event" "alice" "Reply here." 'claimed))
             (writer (niwa-coordination--live-buffer (plist-get receipt :recipient)))
             (reply (niwa-workspace-outbox-stage
                     workspace connection "reply-event" "REOPEN-PUBLIC-TEXT" (plist-get receipt :recipient) "thread"))
             (id (plist-get reply :id))
             (mail-id (concat "outbox-receipt:" id))
             chat)
        (niwa-admission-test--wait-turn writer "Reply here." #'prompts)
        (niwa-workspace-outbox-approve workspace id (niwa-workspace-outbox-review-hash reply))
        (niwa-workspace-outbox-deliver workspace id adapter)
        (niwa-test--await 5 "Receipt was not recorded for the sent reply"
          (eq 'pending (plist-get (niwa-workspace-outbox-find-send workspace id) :chat-receipt)))
        ;; Interrupt reconciliation after the new chat id is saved.
        (cl-letf (((symbol-function 'niwa-workspace-outbox-reconcile-chat)
                   (lambda (_) (error "Injected interruption"))))
          (ignore-errors (niwa-coordination-chat workspace)))
        (should (plist-get (niwa-coordination--read workspace) :chat-id))
        (should (eq 'pending (plist-get (niwa-workspace-outbox-find-send workspace id) :chat-receipt)))
        (setq chat (niwa-coordination-chat workspace))
        (niwa-test--await 5 "Receipt was not recorded after reopening the chat"
          (eq t (plist-get (niwa-workspace-outbox-find-send workspace id) :chat-receipt)))
        (should (eq t (plist-get (niwa-workspace-outbox-find-send workspace id) :chat-receipt)))
        (niwa-coordination-chat workspace)
        (with-current-buffer chat
          (should (= 1 (cl-count mail-id (niwa-transcript-audit-buffer-spans 'mailbox-receipt)
                                 :key (lambda (span) (plist-get (plist-get span :record) :id))
                                 :test #'equal))))))))

(niwa-deftest niwa-workspace-outbox/chat-receipt-reopen ()
  ,test
  (test)
  :doc "gptel publishes a pending receipt when the existing chat resolves again"
  (niwa-admission-test--outbox-receipt-reopen 'gptel)
  :doc "ACP publishes a pending receipt when the existing chat resolves again"
  (niwa-admission-test--outbox-receipt-reopen 'acp))

(defun niwa-admission-test--observer-next-turn (observer engine prompts)
  "Send OBSERVER's next turn on ENGINE and await it in PROMPTS."
  (let (progress)
    (niwa-test--with-captured-messages progress
      (niwa-admission-test--owner-send observer "OBSERVER-NEXT-TURN"))
    (should (equal progress (if (eq engine 'gptel) "Querying co-test...\n" "")))
    (niwa-admission-test--wait-turn observer "OBSERVER-NEXT-TURN" prompts)))

(defun niwa-admission-test--outbox-observer-fence (engine change &optional resume)
  "Check an unread sent-reply copy on ENGINE after CHANGE; nil keeps it.
With RESUME, read it from the saved mailbox instead of the live queue.
After `resubscribe', a copy sent under the new subscription still arrives."
  (niwa-admission-test--with-engine engine
    (let* ((adapter (niwa-recording-test--start workspace connection))
           (observer-id (cdr (niwa-coordination-launch-task workspace "Reply observer" nil)))
           (observer (niwa-coordination--live-buffer observer-id))
           (session (buffer-local-value 'niwa--session observer))
           (receipt (niwa-admission-test--submit workspace connection "reply-event" "alice" "Reply here." 'claimed))
           (writer-id (plist-get receipt :recipient))
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail)))
      (niwa-admission-test--wait-turn (niwa-coordination--live-buffer writer-id) "Reply here." #'prompts)
      (niwa-workspace-inbox-set-observer workspace connection "thread" observer-id t)
      (cl-flet ((deliver-held (text)
                  (let* ((id (plist-get (niwa-workspace-outbox-stage
                                         workspace connection "reply-event" text writer-id "thread")
                                        :id))
                         (mail-id (concat "outbox-context:" id)))
                    ;; Commit the copy without a wake, so it is still unread at CHANGE; the
                    ;; connector settles asynchronously, so await the commit inside the wrapper.
                    (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                               (lambda (target record &rest args)
                                 (apply enqueue target
                                        (if (equal mail-id (plist-get record :id)) (plist-put record :held t) record)
                                        args))))
                      (niwa-workspace-outbox-deliver workspace id adapter)
                      (niwa-test--await 10 "Observer copy was not committed"
                        (niwa-agent-control-mail-committed-p session mail-id)))
                    (should (niwa-agent-control-session-mail-record session mail-id))
                    mail-id))
                (prompted-p (text) (and (cl-some (lambda (p) (string-search text p)) (prompts)) t)))
        (let* ((text "FENCED-OBSERVER-CONTEXT")
               (mail-id (deliver-held text))
               (fresh "FRESH-OBSERVER-CONTEXT")
               fresh-id)
          (pcase change
            ('unsubscribe (niwa-workspace-inbox-set-observer workspace connection "thread" observer-id nil))
            ;; Subscribing again without a gap keeps the subscription the copy was sent under.
            ('repeat (niwa-workspace-inbox-set-observer workspace connection "thread" observer-id t))
            ('resubscribe
             (niwa-workspace-inbox-set-observer workspace connection "thread" observer-id nil)
             (niwa-workspace-inbox-set-observer workspace connection "thread" observer-id t)
             (setq fresh-id (deliver-held fresh)))
            ('release (niwa-workspace-inbox-release workspace connection "thread")))
          (when resume
            (kill-buffer observer)
            (setq observer (niwa-coordination--session-buffer workspace observer-id)
                  session (buffer-local-value 'niwa--session observer))
            (should (niwa-agent-control-session-mail-record session mail-id)))
          (niwa-admission-test--observer-next-turn observer engine #'prompts)
          (should (eq (and (memq change '(nil repeat)) t) (prompted-p text)))
          (when fresh-id
            (should (prompted-p fresh))
            (should-not (niwa-agent-control-session-mail-record session fresh-id)))
          (should-not (niwa-agent-control-session-mail-record session mail-id)))))))

(niwa-deftest niwa-workspace-outbox/observer-copy-fence ()
  ,test
  (test)
  :doc "gptel still delivers an unread copy to a current observer"
  (niwa-admission-test--outbox-observer-fence 'gptel nil)
  :doc "ACP still delivers an unread copy to a current observer"
  (niwa-admission-test--outbox-observer-fence 'acp nil)
  :doc "gptel drops an unread copy after unsubscribe"
  (niwa-admission-test--outbox-observer-fence 'gptel 'unsubscribe)
  :doc "ACP drops an unread copy after unsubscribe"
  (niwa-admission-test--outbox-observer-fence 'acp 'unsubscribe)
  :doc "gptel drops an unread copy after the thread is released"
  (niwa-admission-test--outbox-observer-fence 'gptel 'release)
  :doc "ACP drops an unread copy after the thread is released"
  (niwa-admission-test--outbox-observer-fence 'acp 'release)
  :doc "gptel delivers a saved copy to a resumed current observer"
  (niwa-admission-test--outbox-observer-fence 'gptel nil t)
  :doc "ACP delivers a saved copy to a resumed current observer"
  (niwa-admission-test--outbox-observer-fence 'acp nil t)
  :doc "gptel rejects a saved copy if the observer has unsubscribed"
  (niwa-admission-test--outbox-observer-fence 'gptel 'unsubscribe t)
  :doc "ACP rejects a saved copy if the observer has unsubscribed"
  (niwa-admission-test--outbox-observer-fence 'acp 'unsubscribe t)
  :doc "gptel rejects the old copy after resubscribe but delivers a new one"
  (niwa-admission-test--outbox-observer-fence 'gptel 'resubscribe)
  :doc "ACP rejects the old copy after resubscribe but delivers a new one"
  (niwa-admission-test--outbox-observer-fence 'acp 'resubscribe)
  :doc "gptel keeps an unread copy when Subscribe repeats without a gap"
  (niwa-admission-test--outbox-observer-fence 'gptel 'repeat)
  :doc "ACP keeps an unread copy when Subscribe repeats without a gap"
  (niwa-admission-test--outbox-observer-fence 'acp 'repeat))

(defun niwa-admission-test--outbox-observer-read-failure (engine site &optional persistent)
  "Check ENGINE's idle observer still wakes after Inbox reads fail at SITE.
SITE is `prune' (wake check) or `claim' (dispatch check).  The copy keeps its
wake and arrives by itself once reads succeed.  With PERSISTENT, reads keep
failing through an automatic retry, which must start no turn, before access recovers.
`directory' simulates the outage by removing actual traversal permissions."
  (when (and (eq persistent 'directory) (zerop (user-uid)))
    (ert-skip "Root can traverse the denied Inbox directory"))
  (niwa-admission-test--with-engine engine
    (let* ((adapter (niwa-recording-test--start workspace connection))
           (observer-id (cdr (niwa-coordination-launch-task workspace "Reply observer" nil)))
           (observer (niwa-coordination--live-buffer observer-id))
           (session (buffer-local-value 'niwa--session observer))
           (receipt (niwa-admission-test--submit workspace connection "reply-event" "alice" "Reply here." 'claimed))
           (writer-id (plist-get receipt :recipient))
           (current-p (symbol-function 'niwa-workspace-inbox--outbox-copy-current-p))
           (caller (if (eq site 'prune) 'niwa-workspace-inbox-prune-wakes 'niwa-workspace-inbox-claim-dispatch))
           (original (symbol-function caller))
           inside (failures 0) (fail t))
      (niwa-admission-test--wait-turn (niwa-coordination--live-buffer writer-id) "Reply here." #'prompts)
      (niwa-workspace-inbox-set-observer workspace connection "thread" observer-id t)
      (let* ((text "RECOVERED-OBSERVER-CONTEXT")
             (id (plist-get (niwa-workspace-outbox-stage workspace connection "reply-event" text writer-id "thread") :id))
             (mail-id (concat "outbox-context:" id))
             (before (progn (niwa-test--await 10 "Observer did not settle" (not (niwa-turn-busy-p observer)))
                            (list (length (prompts)) (niwa-session-turn-count session)))))
        ;; Only the copy check called from SITE fails: once, or until FAIL clears.
        (cl-letf (((symbol-function caller)
                   (lambda (&rest args)
                     (setq inside t)
                     (unwind-protect (apply original args) (setq inside nil))))
                  ((symbol-function 'niwa-workspace-inbox--outbox-copy-current-p)
                   (lambda (&rest args)
                     (if (not (and inside fail (or persistent (zerop failures))))
                         (apply current-p args)
                       (cl-incf failures)
                       (if (eq persistent 'directory)
                           (let* ((file (niwa-workspace-inbox--file workspace))
                                  (directory (file-name-directory file))
                                  (mode (file-modes directory)))
                             (unwind-protect
                                 (progn
                                   (set-file-modes directory #o600)
                                   (should-not (file-exists-p file))
                                   (apply current-p args))
                               (set-file-modes directory mode)))
                         (cl-letf (((symbol-function 'niwa-workspace-inbox--read)
                                    (lambda (&rest _) (error "Injected Inbox read failure"))))
                           (apply current-p args)))))))
          (niwa-workspace-outbox-deliver workspace id adapter)
          (niwa-test--await 10 "The copy check never read the Inbox" (> failures 0))
          (should (niwa-agent-control-mail-committed-p session mail-id))
          ;; The failed check leaves the wake, unless a retry already delivered the copy.
          (let ((record (niwa-agent-control-session-mail-record session mail-id)))
            (should (or (null record) (plist-get record :wake))))
          (when persistent
            (niwa-test--await 10 "No automatic retry reached the failing check" (> failures 1))
            (niwa-test--await 10 "Observer did not settle" (not (niwa-turn-busy-p observer)))
            ;; From delivery on, an unknown subscription neither spends a turn nor retires the copy.
            (should (equal before (list (length (prompts)) (niwa-session-turn-count session))))
            (should (plist-get (niwa-agent-control-session-mail-record session mail-id) :wake))
            (setq fail nil))
          ;; Access recovers; the retained wake delivers to the idle observer, with no manual turn.
          (niwa-admission-test--wait-turn observer text #'prompts))
        (should-not (niwa-agent-control-session-mail-record session mail-id))))))

(niwa-deftest niwa-workspace-outbox/observer-copy-read-failure ()
  ,test
  (test)
  :doc "gptel wakes the idle observer after one failed wake-check read"
  (niwa-admission-test--outbox-observer-read-failure 'gptel 'prune)
  :doc "ACP wakes the idle observer after one failed wake-check read"
  (niwa-admission-test--outbox-observer-read-failure 'acp 'prune)
  :doc "gptel wakes the idle observer after one failed dispatch-check read"
  (niwa-admission-test--outbox-observer-read-failure 'gptel 'claim)
  :doc "ACP wakes the idle observer after one failed dispatch-check read"
  (niwa-admission-test--outbox-observer-read-failure 'acp 'claim)
  :doc "gptel spends no turn while wake-check reads keep failing, then recovers"
  (niwa-admission-test--outbox-observer-read-failure 'gptel 'prune t)
  :doc "ACP spends no turn while wake-check reads keep failing, then recovers"
  (niwa-admission-test--outbox-observer-read-failure 'acp 'prune t)
  :doc "gptel keeps the wake when the Inbox directory is not traversable"
  (niwa-admission-test--outbox-observer-read-failure 'gptel 'prune 'directory)
  :doc "ACP keeps the wake when the Inbox directory is not traversable"
  (niwa-admission-test--outbox-observer-read-failure 'acp 'prune 'directory))

(defun niwa-admission-test--outbox-tramp-unreadable (engine &optional lapse)
  "Check ENGINE keeps an unread copy while its TRAMP-read Inbox store is unreadable.
Store reads use the local-shell TRAMP fixture.  With LAPSE, the store stays
readable and a confirmed unsubscribe retires the copy instead."
  (when (and (not lapse) (zerop (user-uid)))
    (ert-skip "Root can traverse the denied Inbox directory"))
  (niwa-admission-test--with-engine engine
    (niwa-test--with-local-shell-tramp '("localhost")
      (let* ((adapter (niwa-recording-test--start workspace connection))
             (observer-id (cdr (niwa-coordination-launch-task workspace "Reply observer" nil)))
             (observer (niwa-coordination--live-buffer observer-id))
             (session (buffer-local-value 'niwa--session observer))
             (receipt (niwa-admission-test--submit workspace connection "reply-event" "alice" "Reply here." 'claimed))
             (writer-id (plist-get receipt :recipient))
             (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
             (local (niwa-workspace-inbox--file workspace))
             (state (file-name-directory local))
             (remote (concat "/niwamock:localhost:" local))
             (remote-file-name-inhibit-cache t)
             (text "TRAMP-OBSERVER-CONTEXT")
             mail-id record)
        (niwa-admission-test--wait-turn (niwa-coordination--live-buffer writer-id) "Reply here." #'prompts)
        (niwa-workspace-inbox-set-observer workspace connection "thread" observer-id t)
        (let ((id (plist-get (niwa-workspace-outbox-stage workspace connection "reply-event" text writer-id "thread") :id)))
          (setq mail-id (concat "outbox-context:" id))
          ;; Commit the copy unread without offering a turn; the connector settles asynchronously.
          (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                     (lambda (target record &rest args)
                       (apply enqueue target
                              (if (equal mail-id (plist-get record :id)) (plist-put record :held t) record)
                              args))))
            (niwa-workspace-outbox-deliver workspace id adapter)
            (niwa-test--await 10 "Observer copy was not committed"
              (niwa-agent-control-mail-committed-p session mail-id))))
        (setq record (niwa-agent-control-session-mail-record session mail-id))
        (should record)
        (should (file-exists-p local))
        (plist-put record :wake t)
        (should-not (niwa-workspace-inbox-prune-wakes session))
        (should (plist-get record :wake))
        (should-not (niwa-workspace-inbox-claim-dispatch session record))
        (when lapse (niwa-workspace-inbox-set-observer workspace connection "thread" observer-id nil))
        ;; From here every Inbox store read goes through the local-shell TRAMP method.
        (cl-letf (((symbol-function 'niwa-workspace-inbox--file) (lambda (_) remote)))
          (if lapse
              (progn
                (should-not (niwa-workspace-inbox-prune-wakes session))
                (should-not (plist-get record :wake))
                (should (eq record (niwa-agent-control-session-mail-record session mail-id)))
                (should (niwa-workspace-inbox-claim-dispatch session record)))
            (let ((mode (file-modes state)) probe prune claim)
              (set-file-modes state #o600)
              (unwind-protect
                  (progn
                    (niwa-test--with-captured-messages probe
                      (should (eq 'file-missing
                                  (car (should-error (with-temp-buffer (insert-file-contents remote)))))))
                    (niwa-test--with-captured-messages prune
                      (niwa-workspace-inbox-prune-wakes session))
                    (niwa-test--with-captured-messages claim
                      (should (niwa-workspace-inbox-claim-dispatch session record)))
                    (should (eq record (niwa-agent-control-session-mail-record session mail-id)))
                    (should (plist-get record :wake)))
                (set-file-modes state mode))
              (dolist (diagnostics (list probe prune claim))
                (should (equal (delete-dups (string-lines diagnostics))
                               (list (concat "File is missing: " remote)))))))
          (should (eq (and lapse t) (null (niwa-agent-control-session-mail-record session mail-id))))
          (niwa-admission-test--observer-next-turn observer engine #'prompts))
        (should-not (niwa-agent-control-session-mail-record session mail-id))
        (with-current-buffer observer
          (should (= (if lapse 0 1)
                     (cl-count mail-id (niwa-transcript-audit-buffer-spans 'mailbox-receipt)
                               :key (lambda (span) (plist-get (plist-get span :record) :id))
                               :test #'equal))))
        (should (eq (and (not lapse) t) (and (cl-some (lambda (p) (string-search text p)) (prompts)) t)))))))

(niwa-deftest niwa-workspace-outbox/observer-copy-tramp-unreadable ()
  ,test
  (test)
  :doc "gptel keeps the copy and its wake while the TRAMP Inbox store is unreadable"
  (niwa-admission-test--outbox-tramp-unreadable 'gptel)
  :doc "ACP keeps the copy and its wake while the TRAMP Inbox store is unreadable"
  (niwa-admission-test--outbox-tramp-unreadable 'acp)
  :doc "gptel retires the copy after a confirmed lapse read through TRAMP"
  (niwa-admission-test--outbox-tramp-unreadable 'gptel t)
  :doc "ACP retires the copy after a confirmed lapse read through TRAMP"
  (niwa-admission-test--outbox-tramp-unreadable 'acp t))

(defun niwa-admission-test--observer-writer-unavailable (engine)
  "Check ENGINE's idle observer spends no turn while the writer claim is unavailable.
The Inbox store stays readable; only the claim directory denies access.  The
unread copy keeps its wake and is taken up by itself once access returns."
  (when (zerop (user-uid))
    (ert-skip "Root can traverse the denied claim directory"))
  (niwa-admission-test--with-engine engine
    (let* ((receipt (niwa-admission-test--submit workspace connection "seed" "alice" "Primary seed." 'claimed))
           (primary (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (id (cdr (niwa-coordination-launch-task workspace "Idle observer" nil)))
           (observer (niwa-coordination--live-buffer id))
           (session (buffer-local-value 'niwa--session observer))
           (claims (niwa-workspace-writer--dir workspace))
           (text "WRITER-HELD-CONTEXT")
           mail-id)
      (niwa-admission-test--wait-turn primary "Primary seed." #'prompts)
      (niwa-admission-test--hold observer t)
      (niwa-workspace-inbox-set-observer workspace connection "thread" id t)
      (niwa-workspace-inbox-submit
       workspace connection `(:event-id "held-lead" :thread-id "thread" :facts (:author "alice" :body ,text)) #'ignore)
      ;; The primary takes its own copy first, so only the observer's copy is pending.
      (niwa-admission-test--wait-turn primary text #'prompts)
      (niwa-test--await 10 "Observer copy did not get a wake"
        (when-let* ((mail (niwa-admission-test--mail-id workspace connection "held-lead")))
          (setq mail-id mail)
          (plist-get (niwa-agent-control-session-mail-record session mail-id) :wake)))
      (should (file-directory-p claims))
      (should (file-readable-p (niwa-workspace-inbox--file workspace)))
      (let ((turns (niwa-session-turn-count session)) (mode (file-modes claims)))
        (set-file-modes claims #o000)
        (unwind-protect
            (progn
              (should-error (niwa-workspace-writer-require workspace) :type 'niwa-workspace-writer-held)
              ;; Releasing the hold offers the wake; then retry once more as a finished turn would.
              (niwa-admission-test--hold observer nil)
              (niwa-test--await 10 "Observer did not settle" (not (niwa-turn-busy-p observer)))
              (niwa-pending-inputs--run-event-wake observer)
              (niwa-test--await 10 "Observer did not settle" (not (niwa-turn-busy-p observer)))
              (should (= turns (niwa-session-turn-count session)))
              (should (plist-get (niwa-agent-control-session-mail-record session mail-id) :wake))
              (should (zerop (niwa-admission-test--mail-count observer connection "held-lead"))))
          (set-file-modes claims mode)))
      ;; Access returns: the retained wake delivers with no owner turn.
      (niwa-test--await 15 "Observer did not take up its copy after access returned"
        (= 1 (niwa-admission-test--mail-count observer connection "held-lead")))
      (niwa-test--await 10 "Observer did not settle" (not (niwa-turn-busy-p observer)))
      (should-not (niwa-agent-control-session-mail-record session mail-id))
      (should (= 1 (niwa-admission-test--mail-count observer connection "held-lead"))))))

(niwa-deftest niwa-workspace-inbox/observer-wake-writer-unavailable ()
  ,test
  (test)
  :doc "gptel defers an idle observer's turn until the writer claim is available"
  (niwa-admission-test--observer-writer-unavailable 'gptel)
  :doc "ACP defers an idle observer's turn until the writer claim is available"
  (niwa-admission-test--observer-writer-unavailable 'acp))

(defun niwa-admission-test--inbox-lead-resubscribe (engine &optional keep)
  "Check ENGINE fences an unread Inbox lead after unsubscribe and resubscribe.
The bound primary keeps the thread's settlement throughout.  With KEEP, the
observer stays subscribed and still reads the lead."
  (niwa-admission-test--with-engine engine
    (let* ((receipt (niwa-admission-test--submit workspace connection "seed" "alice" "Primary seed." 'claimed))
           (primary (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (id (cdr (niwa-coordination-launch-task workspace "Resubscribed observer" nil)))
           (observer (niwa-coordination--live-buffer id))
           (session (buffer-local-value 'niwa--session observer))
           (text "OLD-LEAD-CONTEXT")
           mail-id)
      (niwa-admission-test--wait-turn primary "Primary seed." #'prompts)
      (niwa-admission-test--hold observer t)
      (niwa-workspace-inbox-set-observer workspace connection "thread" id t)
      (niwa-workspace-inbox-submit
       workspace connection `(:event-id "old-lead" :thread-id "thread" :facts (:author "alice" :body ,text)) #'ignore)
      (niwa-test--await 5 "Observer lead was not published"
        (when-let* ((mail (niwa-admission-test--mail-id workspace connection "old-lead")))
          (setq mail-id mail)
          (niwa-agent-control-session-mail-record session mail-id)))
      (unless keep
        (niwa-workspace-inbox-set-observer workspace connection "thread" id nil)
        (niwa-workspace-inbox-set-observer workspace connection "thread" id t))
      (should (equal (list id) (plist-get (niwa-workspace-inbox-thread-binding workspace connection "thread") :observers)))
      (niwa-admission-test--hold observer nil)
      (niwa-test--await 10 "Observer did not settle" (not (niwa-turn-busy-p observer)))
      (niwa-admission-test--observer-next-turn observer engine #'prompts)
      ;; The bound primary reads the same lead, so only the observer's own transcript counts.
      (should (= (if keep 1 0) (niwa-admission-test--mail-count observer connection "old-lead")))
      (should-not (niwa-agent-control-session-mail-record session mail-id)))))

(niwa-deftest niwa-workspace-inbox/observer-lead-resubscribe-fence ()
  ,test
  (test)
  :doc "gptel still delivers an unread lead to an uninterrupted subscriber"
  (niwa-admission-test--inbox-lead-resubscribe 'gptel t)
  :doc "ACP still delivers an unread lead to an uninterrupted subscriber"
  (niwa-admission-test--inbox-lead-resubscribe 'acp t)
  :doc "gptel drops the old lead after unsubscribe and resubscribe"
  (niwa-admission-test--inbox-lead-resubscribe 'gptel)
  :doc "ACP drops the old lead after unsubscribe and resubscribe"
  (niwa-admission-test--inbox-lead-resubscribe 'acp))

(defun niwa-admission-test--retried-stage (results outcome &optional stop)
  "Check RESULTS hold a guidance stop, then a Outbox OUTCOME.
The first Outbox stops because the session lacks the current guidance
state; it says STOP, by default that no guidance is set.  Only the next model
response, after that context is delivered, stages."
  (let ((outcomes (cl-loop for (name . result) in (reverse results)
                           when (equal name "outbox") collect (format "%s" result))))
    (should (= 2 (length outcomes)))
    (should (string-search "Nothing was staged" (nth 0 outcomes)))
    (should (string-search (or stop "No public reply guidance") (nth 0 outcomes)))
    (should (string-search outcome (nth 1 outcomes)))))

(defun niwa-admission-test--draft (engine &optional explicit-draft)
  "Stage a reply on ENGINE under draft-only or EXPLICIT-DRAFT intent."
  (niwa-admission-test--with-engine engine
    (let* ((connection "no-reply-setting")
           (adapter (niwa-recording-test--start workspace connection))
           (stage `("outbox" :operation "reply" :connection ,connection :event_ref "draft-event" :text "EXACT-DRAFT-MARKER"
                    ,@(when explicit-draft '(:keep_as_draft t)))))
      (niwa-workspace-inbox-write-settings
       workspace connection (append '(:source ("recording") :inbox (:start_rules ((:name "alice" :when (:author "alice")))))
                                    (when explicit-draft '(:outbox (:reply_permission allow)))))
      ;; Two model responses: the retry follows the delivered guidance state.
      (setq calls (list (list stage) (list stage)))
      (let* ((receipt (niwa-admission-test--submit workspace connection "draft-event" "alice" "Draft a reply." 'claimed))
             (buffer (niwa-coordination--live-buffer (plist-get receipt :recipient))))
        (niwa-admission-test--wait-turn buffer "Draft a reply." #'prompts)
        (when explicit-draft
          (should (eq 'allow (niwa-workspace-inbox-effective-permission workspace connection "thread"))))
        (niwa-admission-test--retried-stage results "draft-only")
        (pcase-let ((`(,record) (niwa-workspace-outbox-sends workspace)))
          (should (eq 'draft-only (plist-get record :status)))
          (should (equal "EXACT-DRAFT-MARKER" (plist-get record :text)))
          (should-error (niwa-workspace-outbox-deliver workspace (plist-get record :id) adapter)))
        (should-not (niwa-recording-test--posts adapter))))))

(defun niwa-admission-test--owner-delegates-thread (engine)
  "Bind a task from an owner composer turn on ENGINE and route a reply."
  (niwa-admission-test--with-engine engine
    (let ((chat (niwa-coordination-chat workspace))
          (launch (symbol-function 'niwa-coordination-launch-task))
          (settings '(:source ("recording" ("repo" . "team/repo"))
                      :outbox (:reply_permission allow)
                      :inbox (:start_rules ((:name "mention" :when (:mentions_agent t)))
                              :follow_up_when (:author "alice")))))
      (niwa-workspace-inbox-commit-settings workspace connection settings)
      (niwa-workspace-inbox-submit
       workspace connection '(:event-id "seed" :thread-id "thread"
                               :facts (:title "Broken search" :body "Search fails.")) #'ignore)
      (niwa-test--await 5 "Unmatched thread receipt did not commit"
        (eq 'no-match (plist-get (niwa-workspace-inbox-find-receipt workspace connection "seed") :outcome)))
      (setq calls `(("read" :file_path ,(format "workspace://inbox/%s/threads/" connection))
                    ("delegate" :action "start" :thread ,(format "workspace://inbox/%s/threads/nonexistent" connection)
                     :assignment "Do not launch for unknown threads")
                    ("delegate" :action "start" :thread ,(format "workspace://inbox/%s/threads/thread" connection)
                    :assignment "INVESTIGATE-BROKEN-SEARCH")))
      (cl-letf (((symbol-function 'niwa-coordination-launch-task)
                 (lambda (&rest args)
                   (setq calls nil)
                   (apply launch args))))
        (niwa-admission-test--owner-send chat "Investigate the Broken search issue.")
        (niwa-admission-test--wait-turn chat "Investigate the Broken search issue." #'prompts)
        (niwa-test--await 10 "Delegate did not run" (= 3 (length results)))
        (let ((listing (cdr (assoc "read" results))))
          (should (string-search "Broken search" listing))
          (should (string-search (format "workspace://inbox/%s/threads/thread" connection) listing)))
        (should (cl-some (lambda (entry) (string-search "known thread" (format "%s" (cdr entry)))) results))
        (let* ((tasks (plist-get (niwa-coordination--read workspace) :tasks))
               (id (niwa-workspace-inbox-route workspace connection "thread")))
          (should id)
          (should (equal (list id) tasks))
          (should (eq 'draft-only (niwa-workspace-inbox-effective-permission workspace connection "thread")))
          (let ((task (niwa-coordination--live-buffer id)))
            (niwa-admission-test--wait-turn task "INVESTIGATE-BROKEN-SEARCH" #'prompts)
            (let ((receipt (niwa-admission-test--submit workspace connection "follow" "alice"
                                                         "UNMENTIONED-SEARCH-FOLLOWUP" 'claimed)))
              (should (equal id (plist-get receipt :recipient)))
              (niwa-admission-test--wait-turn task "UNMENTIONED-SEARCH-FOLLOWUP" #'prompts)
              (should (equal tasks (plist-get (niwa-coordination--read workspace) :tasks))))))))))

(defun niwa-admission-test--referenced-comment (engine)
  "Verify scoped comment context reaches the receiving task on ENGINE."
  (niwa-admission-test--with-engine engine
    (let ((instance (niwa-recording-test--start
                     workspace connection
                     (json-parse-string
                      (json-serialize '(:capabilities (:can_review t :inbox_views [(:name "diff" :target "thread_id")])
                                        :answers (:pr:7 "Current review evidence"))))))
          (link (format "workspace://inbox/%s/threads/pr%%3A7/diff" connection))
          (url "https://github.com/team/repo/issues/7#issuecomment-14"))
      (setq calls `(("read" :file_path ,link)))
      (niwa-recording-test--offer
       instance `(:event-id "reference" :thread-id "pr:7"
                   :facts (:author "alice" :body "Fix this reference." :review_thread "pr:7"
                           :referenced_comment_body "The search error details are here."
                           :referenced_comment_url ,url)))
      (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "reference"))
             (buffer (niwa-coordination--live-buffer (plist-get receipt :recipient))))
        (niwa-admission-test--wait-turn buffer "Fix this reference." #'prompts)
        (should (cl-some (lambda (payload)
                           (and (string-search url payload)
                                (string-search (concat "Before reviewing, read " link) payload)
                                (string-search "The search error details are here." payload)))
                         (prompts)))
        (should (member "read" (car rosters)))
        (should (string-search "Current review evidence" (cdr (assoc "read" results))))
        (setq calls nil)
        (niwa-recording-test--offer
         instance `(:event-id "inline" :thread-id "pr:7"
                     :facts (:author "alice" :body ,(concat "Unmentioned review" (make-string 4000 ?x))
                             :review_thread "pr:7"
                             :review_location "old.py -> new.py, old lines 17-19 at abc123\n-removed()"
                             :referenced_comment_url ,url :referenced_comment_body ,(make-string 1200 ?y))))
        (niwa-admission-test--wait-turn buffer "Unmentioned review" #'prompts)
        (should (cl-some (lambda (payload)
                           (cl-every (lambda (text) (string-search text payload))
                                     (list "Unmentioned review" link "old.py -> new.py, old lines 17-19 at abc123"
                                           "-removed()" "Referenced comment")))
                         (prompts)))
        (niwa-recording-test--offer
         instance '(:event-id "bad-reference" :thread-id "pr:7"
                     :facts (:author "alice" :body "Ignore this invalid reference."
                             :referenced_comment_body "UNSAFE-REFERENCE"
                             :referenced_comment_url "file:///outside")))
        (niwa-admission-test--wait-turn buffer "Ignore this invalid reference." #'prompts)
        (should-not (cl-some (lambda (payload) (string-search "UNSAFE-REFERENCE" payload)) (prompts)))))))

(defun niwa-admission-test--hold (buffer held)
  "Pause BUFFER's delivery like an open Pending Inputs cockpit when HELD.
Releasing it offers the held wake."
  (niwa-session-set-pending-input-paused
   (buffer-local-value 'niwa--session buffer) held)
  (unless held (niwa-pending-inputs--run-event-wake buffer)))

(defun niwa-admission-test--mail-id (workspace connection event)
  "Return the mailbox ID of EVENT in WORKSPACE's CONNECTION, if admitted."
  (when-let* ((record (niwa-workspace-inbox-find-receipt workspace connection event))
              (epoch (plist-get record :epoch)))
    (niwa-workspace-inbox--mail-id connection event epoch)))

(defun niwa-admission-test--mail-count (buffer connection event)
  "Count the transcript receipts in BUFFER for CONNECTION's EVENT."
  (with-current-buffer buffer
    (let ((id (niwa-admission-test--mail-id (niwa-session-workspace niwa--session) connection event)))
      (cl-count id (niwa-transcript-audit-buffer-spans 'mailbox-receipt) :test #'equal
                :key (lambda (span) (plist-get (plist-get span :record) :id))))))

(defun niwa-admission-test--observers (engine)
  "Follow one issue and send a private finding through ENGINE's real tools."
  (niwa-admission-test--with-engine engine
    (let* ((adapter (niwa-recording-test--start workspace connection))
           (thread "issue:7")
           (url "https://github.com/team/repo/issues/7#issuecomment-14")
           (observer (niwa--chat-buffer "Ordinary observer" t workspace))
           (observer-session (buffer-local-value 'niwa--session observer))
           (observer-id (niwa-session-session-id observer-session)))
      (with-current-buffer observer
        (niwa-preset-apply 'niwa-standard)
        (niwa-model-set-session-provider observer-session
                                         (niwa-model-resolve-provider
                                          (if acp-p "Claude Code:sonnet" "co-test:co-main")) observer))
      (niwa-workspace-inbox-commit-settings
       workspace connection '(:source ("recording" ("repo" . "team/repo"))
                              :outbox (:reply_permission allow)
                              :inbox (:start_rules ((:name "mention" :when (:mentions_agent t)))
                                      :follow_up_when (:author "alice"))))
      (cl-labels ((offer (id body &rest facts)
                    (niwa-recording-test--offer
                     adapter `(:event-id ,id :thread-id ,thread :facts (:author "alice" :body ,body ,@facts))
                     t)
                    (niwa-test--await 5 "Connector event was not recorded"
                      (niwa-workspace-inbox-find-receipt workspace connection id)))
                  (subscribe (action)
                    (setq results nil calls `(("inbox" :action ,action :thread ,(format "workspace://inbox/%s/threads/issue%%3A7" connection))))
                    (let ((marker (format "Please %s to the issue." action)))
                      (niwa-admission-test--owner-send observer marker)
                      (niwa-admission-test--wait-turn observer marker #'prompts)
                      (niwa-test--await 5 "Subscribe/unsubscribe tool returned no result"
                        (assoc "inbox" results)))
                    (setq calls nil)
                    (should (string-search (format "\"subscribed\":%s" (if (equal action "subscribe") "true" "false"))
                                           (cdr (assoc "inbox" results)))))
                  (continuation-probe (recipient)
                    (lambda (info)
                      (and (eq recipient (plist-get info :buffer))
                           (string-search "ISSUE-CONTINUATION" (format "%S" (plist-get info :data)))))))
        (offer "mention" "ISSUE-MENTION" :mentions_agent t :title "Broken search")
        (let* ((primary-id (niwa-workspace-inbox-route workspace connection thread))
               (primary (niwa-coordination--live-buffer primary-id))
               (primary-session (buffer-local-value 'niwa--session primary))
               (address (concat "session:" primary-id))
               (epoch (plist-get (niwa-workspace-inbox-thread-record workspace connection thread) :epoch))
               (other-id (cdr (niwa-coordination-launch-task workspace "Owner-picked observer" nil)))
               (other (niwa-coordination--live-buffer other-id))
               (other-path (niwa-session-save-path (buffer-local-value 'niwa--session other)))
               findings)
          (niwa-admission-test--wait-turn primary "ISSUE-MENTION" #'prompts)
          (should (niwa-coordination-delegate-denial observer-session))
          (subscribe "subscribe")
          (should (member "inbox" (car rosters)))
          (should-not (member "delegate" (car rosters)))
          (should-not (member "outbox" (car rosters)))
          (save-window-excursion
            (let ((inbox (niwa-connections--show-inbox workspace connection)))
              (with-current-buffer inbox
                (search-forward "Subscribe a session")
                (let ((button (button-at (match-beginning 0))))
                  (cl-letf (((symbol-function 'completing-read)
                             (lambda (_ choices &rest _)
                               (or (car (rassoc other-id choices)) (ert-fail "Missing observer choice")))))
                    (button-activate button))))
              (kill-buffer inbox)))
          (should (equal primary-id (niwa-workspace-inbox-route workspace connection thread)))
          (should (= epoch (plist-get (niwa-workspace-inbox-thread-record workspace connection thread) :epoch)))
          (dolist (buffer (list primary other)) (niwa-admission-test--hold buffer t))
          (offer "reference" "ISSUE-REFERENCE" :referenced_comment_url url :referenced_comment_body "REFERENCE-DETAILS")
          (niwa-admission-test--wait-turn observer "ISSUE-REFERENCE" #'prompts)
          (should (cl-some (lambda (payload)
                             (cl-every (lambda (text) (string-search text payload))
                                       (list "Read-only Inbox context" "not an assignment" address url "REFERENCE-DETAILS"
                                             (format "workspace://inbox/%s/threads/issue%%3A7" connection))))
                           (prompts)))
          (should (= 1 (niwa-admission-test--mail-count observer connection "reference")))
          ;; An observer may read the live lead, but not a later unclaimed event ahead of it.
          (niwa-admission-test--hold primary nil)
          (niwa-admission-test--wait-turn primary "ISSUE-REFERENCE" #'prompts)
          (should (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "reference") :phase)))
          (niwa-admission-test--hold primary t)
          ;; Even an existing tool grant for another thread cannot authorize this reply.
          (with-current-buffer observer (niwa-preset-add-session-tool '(:tool "outbox")))
          (setq calls `(("outbox" :operation "reply" :connection ,connection :event_ref "continuation" :text "Do not post")
                        ("eval" :mode "live"
                         :expression ,(format "(niwa-call-tool \"send-message\" :target %S :message \"PRIVATE-FINDING\")"
                                               address)))
                results nil acp-probe-buffer observer
                gptel-probe (continuation-probe observer))
          (offer "continuation" "ISSUE-CONTINUATION")
          (niwa-admission-test--wait-turn observer "ISSUE-CONTINUATION" #'prompts)
          (niwa-test--await 5 "Observer continuation turn did not return both tool results"
            (and (assoc "outbox" results) (assoc "eval" results)))
          (should (string-search "no inbox event" (format "%s" (cdr (assoc "outbox" results)))))
          (should (string-search address (format "%s" (cdr (assoc "eval" results)))))
          (should-not (niwa-workspace-outbox-sends workspace))
          (niwa-test--await 5 "Private finding did not reach the primary mailbox"
            (setq findings (cl-remove-if-not
                            (lambda (mail)
                              (and (eq 'MAIL (plist-get mail :type))
                                   (equal (concat "session:" observer-id) (plist-get mail :sender))
                                   (equal "PRIVATE-FINDING" (plist-get mail :payload))))
                            (niwa-agent-control-context-mailbox primary-session))))
          (should (= 1 (length findings)))
          ;; The observer can report before the primary's independent copy commits.
          (niwa-test--await 5 "Primary continuation was not published"
            (niwa-agent-control-session-mail-record
             primary-session (niwa-admission-test--mail-id workspace connection "continuation")))
          (setq calls `((("outbox" :operation "reply" :connection ,connection :event_ref "continuation" :text "Primary draft" :keep_as_draft t))
                        (("outbox" :operation "reply" :connection ,connection :event_ref "continuation" :text "Primary draft" :keep_as_draft t)))
                results nil acp-probe-buffer primary
                gptel-probe (continuation-probe primary)
                gptel-probe-fsm nil)
          (niwa-admission-test--hold primary nil)
          (niwa-admission-test--wait-turn primary "PRIVATE-FINDING" #'prompts)
          (niwa-test--await 5 "Primary continuation turn did not return Outbox"
            (= 2 (cl-count "outbox" results :key #'car :test #'equal)))
          (should (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "continuation") :phase)))
          (niwa-admission-test--retried-stage results "draft-only")
          (setq calls nil gptel-probe nil gptel-probe-fsm nil acp-probe-buffer nil)
          ;; Replay after primary and observer consumption, but before OTHER reads.
          (niwa-workspace-inbox-replay workspace connection)
          (niwa-recording-test--offer
           adapter '(:event-id "continuation" :thread-id "issue:7" :facts (:author "alice" :body "ISSUE-CONTINUATION")))
          (niwa-admission-test--hold other nil)
          (niwa-admission-test--wait-turn other "ISSUE-CONTINUATION" #'prompts)
          (dolist (buffer (list primary observer other))
            (should (= 1 (niwa-admission-test--mail-count buffer connection "continuation"))))
          (with-current-buffer primary
            ;; Count the delivered body and its identity, not incidental mentions of the marker.
            (ert-info ((format "Raw finding mentions: %d" (how-many "PRIVATE-FINDING" (point-min) (point-max))))
              (should (= 1 (how-many (regexp-quote (niwa-tools--message-delivery-block (car findings)))
                                     (point-min) (point-max)))))
            (should (= 1 (cl-count (plist-get (car findings) :id)
                                   (niwa-transcript-audit-buffer-spans 'mailbox-receipt)
                                   :key (lambda (span) (plist-get (plist-get span :record) :id))
                                   :test #'equal))))
          (with-current-buffer other
            (should-not (string-search "PRIVATE-FINDING" (buffer-string))))
          (let (kill-buffer-query-functions) (kill-buffer other))
          (delete-directory other-path t)
          (offer "after-delete" "AFTER-DELETE")
          ;; The shared prompt trace can show one recipient while the other
          ;; is still idle. Wait for each receipt before checking settlement,
          ;; so Unsubscribe starts a fresh turn rather than steering one.
          (dolist (buffer (list primary observer))
            (niwa-test--await 10 "Recipient did not receive after-delete"
              (> (niwa-admission-test--mail-count buffer connection "after-delete") 0))
            (niwa-admission-test--wait-turn buffer "AFTER-DELETE" #'prompts))
          (should (= 1 (niwa-admission-test--mail-count observer connection "after-delete")))
          (should (equal (list observer-id)
                         (plist-get (niwa-workspace-inbox-thread-binding workspace connection thread) :observers)))
          (subscribe "unsubscribe")
          (offer "unsubscribed" "AFTER-UNSUBSCRIBE")
          (niwa-admission-test--wait-turn primary "AFTER-UNSUBSCRIBE" #'prompts)
          (should-not (niwa-agent-control-session-mail-record
                       observer-session (niwa-admission-test--mail-id workspace connection "unsubscribed")))
          (should (zerop (niwa-admission-test--mail-count observer connection "unsubscribed")))
          (subscribe "subscribe")
          (niwa-admission-test--hold observer t)
          (offer "pending-release" "PENDING-AT-RELEASE")
          (niwa-admission-test--wait-turn primary "PENDING-AT-RELEASE" #'prompts)
          (niwa-test--await 5 "Observer copy was not published before release"
            (niwa-agent-control-session-mail-record
             observer-session (niwa-admission-test--mail-id workspace connection "pending-release")))
          (niwa-workspace-inbox-release workspace connection thread)
          (niwa-admission-test--hold observer nil)
          (niwa-admission-test--owner-send observer "Release control turn.")
          (niwa-admission-test--wait-turn observer "Release control turn." #'prompts)
          (should (zerop (niwa-admission-test--mail-count observer connection "pending-release")))
          (offer "released" "AFTER-RELEASE")
          (should (eq 'no-match (plist-get (niwa-workspace-inbox-find-receipt workspace connection "released") :outcome)))
          (offer "rebound" "AFTER-REBIND" :mentions_agent t)
          (niwa-admission-test--wait-turn primary "AFTER-REBIND" #'prompts)
          (should-not (plist-get (niwa-workspace-inbox-thread-binding workspace connection thread) :observers))
          (dolist (event '("mention" "released" "rebound"))
            (should-not (niwa-agent-control-session-mail-record
                         observer-session (niwa-admission-test--mail-id workspace connection event)))
            (should (zerop (niwa-admission-test--mail-count observer connection event))))
          (should-not (niwa-recording-test--posts adapter)))))))

(niwa-deftest niwa-admission-test/recovers-lost-observer-commit-callback (:quiet t)
  (niwa-admission-test--with-engine 'gptel
    (let* ((receipt (niwa-admission-test--submit workspace connection "seed" "alice" "Primary seed." 'claimed))
           (primary (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (id (cdr (niwa-coordination-launch-task workspace "Observer" nil)))
           (observer (niwa-coordination--live-buffer id))
           (session (buffer-local-value 'niwa--session observer))
           (event '(:event-id "recover" :thread-id "thread" :facts (:author "alice" :body "RECOVERED-CONTEXT")))
           (mail-id (niwa-workspace-inbox--mail-id connection "recover" 1))
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           committed acked)
      (niwa-admission-test--wait-turn primary "Primary seed." #'prompts)
      (dolist (buffer (list primary observer)) (niwa-admission-test--hold buffer t))
      (niwa-workspace-inbox-set-observer workspace connection "thread" id t)
      (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                 (lambda (target record acknowledge &optional prepare)
                   (funcall enqueue target record
                            (if (eq target session) (lambda (ok _error) (setq committed ok)) acknowledge)
                            prepare))))
        (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (setq acked ok)))
        (niwa-test--await 5 "Observer mailbox did not commit" committed))
      (should-not acked)
      (should (member mail-id (niwa-session-persistence-published-unread-mail-ids workspace id)))
      (let (kill-buffer-query-functions) (kill-buffer observer))
      (should-not (niwa-coordination--live-buffer id))
      (niwa-workspace-inbox-replay workspace connection)
      (should-not acked)
      (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (setq acked ok)))
      (setq session (niwa-workspace-inbox--resolve-session workspace id)
            observer (niwa-session-root-buffer session))
      (niwa-admission-test--hold primary nil)
      (niwa-test--await 5 "Recovered event did not acknowledge after claim" acked)
      (niwa-admission-test--hold observer nil)
      (niwa-admission-test--wait-turn observer "RECOVERED-CONTEXT" #'prompts)
      (niwa-workspace-inbox-submit workspace connection event #'ignore)
      ;; Complete the reoffer's publication callback while the primary is still live.
      (niwa-session-publication-barrier session)
      (should (= 1 (niwa-admission-test--mail-count observer connection "recover")))
      (should-not (niwa-agent-control-session-mail-record session mail-id)))))

(defun niwa-admission-test--replay-attempted-observer (engine)
  "Replay an attempted but durably unread observer message on ENGINE."
  (niwa-admission-test--with-engine engine
    (let* ((receipt (niwa-admission-test--submit workspace connection "seed" "alice" "Primary seed." 'claimed))
           (primary (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (id (cdr (niwa-coordination-launch-task workspace "Attempted observer" nil)))
           (observer (niwa-coordination--live-buffer id))
           (session (buffer-local-value 'niwa--session observer))
           (event '(:event-id "attempted" :thread-id "thread" :facts (:author "alice" :body "UNREAD-OBSERVER")))
           (mail-id (niwa-workspace-inbox--mail-id connection "attempted" 1))
           acked)
      (niwa-admission-test--wait-turn primary "Primary seed." #'prompts)
      (dolist (buffer (list primary observer)) (niwa-admission-test--hold buffer t))
      (niwa-workspace-inbox-set-observer workspace connection "thread" id t)
      (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (setq acked ok)))
      (niwa-test--await 5 "Observer copy was not published"
        (niwa-agent-control-session-mail-record session mail-id))
      (should-not acked)
      (niwa-admission-test--hold primary nil)
      (niwa-test--await 5 "Source was not acknowledged" acked)
      (let ((mail (niwa-agent-control-session-mail-record session mail-id)))
        (should mail)
        (should-not (niwa-workspace-inbox-claim-dispatch session mail)))
      (should (zerop (niwa-admission-test--mail-count observer connection "attempted")))
      (should (member mail-id (niwa-session-persistence-published-unread-mail-ids workspace id)))
      (let (kill-buffer-query-functions) (kill-buffer observer))
      (should-not (niwa-coordination--live-buffer id))
      (niwa-workspace-inbox-replay workspace connection)
      (setq observer (niwa-session-root-buffer (niwa-workspace-inbox--resolve-session workspace id)))
      (should (buffer-live-p observer))
      (niwa-admission-test--hold observer nil)
      (niwa-admission-test--wait-turn observer "UNREAD-OBSERVER" #'prompts)
      (niwa-workspace-inbox-replay workspace connection)
      (niwa-workspace-inbox-submit workspace connection event #'ignore)
      (niwa-session-publication-barrier (buffer-local-value 'niwa--session observer))
      (should-not (niwa-agent-control-session-mail-record
                   (buffer-local-value 'niwa--session observer) mail-id))
      (should (= 1 (niwa-admission-test--mail-count observer connection "attempted"))))))

(niwa-deftest niwa-admission-test/missing-observer-catalog-holds-ack (:quiet t)
  (niwa-admission-test--with-engine 'gptel
    (let* ((receipt (niwa-admission-test--submit workspace connection "seed" "alice" "Primary seed." 'claimed))
           (primary (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (id (cdr (niwa-coordination-launch-task workspace "Cold observer" nil)))
           (observer (niwa-coordination--live-buffer id))
           (catalog (niwa-session-artifacts-sessions-dir workspace))
           (unreachable (file-name-concat root "unreachable-catalog"))
           (enqueue (symbol-function 'niwa-agent-control-enqueue-session-mail))
           (event '(:event-id "missing" :thread-id "thread" :facts (:author "alice" :body "COLD-CONTEXT")))
           checked claimed acked acked-while-unavailable)
      (niwa-admission-test--wait-turn primary "Primary seed." #'prompts)
      (niwa-admission-test--hold primary t)
      (niwa-workspace-inbox-set-observer workspace connection "thread" id t)
      (let (kill-buffer-query-functions) (kill-buffer observer))
      (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
                 (lambda (session record callback &optional prepare)
                   (funcall enqueue session record
                            (if (eq (plist-get record :type) 'REQUEST)
                                (lambda (ok err)
                                  (run-at-time
                                   0 nil
                                   (lambda ()
                                     ;; Hold the catalog unavailable across reconciliation and primary claim.
                                     (rename-file catalog unreachable)
                                     (unwind-protect
                                         (progn
                                           (funcall callback ok err)
                                           (setq claimed (not (niwa-workspace-inbox-claim-dispatch session record)))
                                           (niwa-workspace-inbox-reconcile workspace connection "thread")
                                           (setq acked-while-unavailable acked))
                                       (setq checked (if (file-exists-p catalog) 'recreated 'missing))
                                       (when (eq checked 'recreated) (delete-directory catalog))
                                       (rename-file unreachable catalog)))))
                              callback)
                            prepare))))
        (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (setq acked ok)))
        (niwa-test--await 5 "Catalog lookup did not run" checked))
      (should (eq 'missing checked))
      (should claimed)
      (should (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "missing") :phase)))
      (should-not acked-while-unavailable)
      (should (equal (list id) (plist-get (niwa-workspace-inbox-thread-binding workspace connection "thread") :observers)))
      (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (setq acked ok)))
      (niwa-test--await 5 "Source retry was not acknowledged" acked)
      (setq observer (niwa-coordination--live-buffer id))
      (niwa-admission-test--wait-turn observer "COLD-CONTEXT" #'prompts)
      (should (= 1 (niwa-admission-test--mail-count observer connection "missing"))))))

(niwa-deftest niwa-admission-acceptance (:quiet t)
  ,test
  (test)

  :doc "gptel gives owner, teammate and Inbox identical tools and execution"
  (niwa-admission-test--parity 'gptel)
  :doc "ACP gives owner, teammate and Inbox identical tools and execution"
  (niwa-admission-test--parity 'acp)
  :doc "gptel never starts a turn from an input queued under a revoked link"
  (niwa-admission-test--rejection 'gptel 'room)
  :doc "ACP never starts a turn from an input queued under a revoked link"
  (niwa-admission-test--rejection 'acp 'room)
  :doc "gptel never starts a turn from queued Inbox input after an author veto"
  (niwa-admission-test--rejection 'gptel 'author-veto)
  :doc "ACP never starts a turn from queued Inbox input after an author veto"
  (niwa-admission-test--rejection 'acp 'author-veto)
  :doc "gptel receives no turn or content for an unmatched Inbox input"
  (niwa-admission-test--rejection 'gptel 'unmatched)
  :doc "ACP receives no turn or content for an unmatched Inbox input"
  (niwa-admission-test--rejection 'acp 'unmatched)
  :doc "an internal report wakes the gptel owner without producing an Outbox send"
  (niwa-admission-test--report 'gptel)
  :doc "an internal report wakes the ACP owner without producing an Outbox send"
  (niwa-admission-test--report 'acp)
  :doc "a gptel shared chat and its view link receive a private report once"
  (niwa-admission-test--shared-report 'gptel)
  :doc "an ACP shared chat and its view link receive a private report once"
  (niwa-admission-test--shared-report 'acp)
  :doc "gptel stages but cannot deliver a reply without a connection reply setting"
  (niwa-admission-test--draft 'gptel)
  :doc "ACP stages but cannot deliver a reply without a connection reply setting"
  (niwa-admission-test--draft 'acp)
  :doc "gptel deliberately keeps a draft under allow"
  (niwa-admission-test--draft 'gptel t)
  :doc "ACP deliberately keeps a draft under allow"
  (niwa-admission-test--draft 'acp t)
  :doc "gptel owner delegates a known thread and the same task gets its follow-up"
  (niwa-admission-test--owner-delegates-thread 'gptel)
  :doc "ACP owner delegates a known thread and the same task gets its follow-up"
  (niwa-admission-test--owner-delegates-thread 'acp)
  :doc "gptel's receiving task sees the referenced comment"
  (niwa-admission-test--referenced-comment 'gptel)
  :doc "ACP's receiving task sees the referenced comment"
  (niwa-admission-test--referenced-comment 'acp)
  :doc "gptel follows a bound issue and privately reports a finding without reply authority"
  (niwa-admission-test--observers 'gptel)
  :doc "ACP follows a bound issue and privately reports a finding without reply authority"
  (niwa-admission-test--observers 'acp)
  :doc "gptel replays observer mail attempted before engine uptake"
  (niwa-admission-test--replay-attempted-observer 'gptel)
  :doc "ACP replays observer mail attempted before engine uptake"
  (niwa-admission-test--replay-attempted-observer 'acp))

;; Public reply guidance.  The first Outbox of a session that lacks the
;; current guidance state stops; only a later model response, after that
;; state is delivered as context, can stage.

(defun niwa-admission-test--guidance-reminders (buffer connection)
  "Return the reply-guidance bodies BUFFER's transcript records as injected.
Only trusted injected-reminder records for CONNECTION's guidance key count."
  (with-current-buffer buffer
    (cl-loop for span in (niwa-transcript-audit-buffer-spans 'injected-reminders)
             append (cl-loop for item in (plist-get (plist-get span :record) :items)
                             when (equal (cons 'reply-guidance connection) (plist-get item :type))
                             collect (plist-get item :body)))))

(defun niwa-admission-test--reply-guidance (engine &optional mode)
  "Check ENGINE's responsible session acts on current reply guidance.
Without MODE, guidance rides the first Inbox mail and the first Outbox
stages.  MODE `withdraw': the owner clears delivered guidance; in the next
Inbox turn the first Outbox stops to say none applies, and the next model
response stages.  MODE `changed': the owner changes delivered guidance; in an owner turn the
first Outbox stops and the next model response stages.  MODE `restart':
the session is saved and resumed while the owner clears the guidance; its
first Outbox stops to say none applies, and the next response stages.
MODE `kept': the session is saved and resumed with guidance unchanged; its
transcript already proves delivery, so the first Outbox stages.
Each stop injects the current guidance state exactly once as a reminder."
  (niwa-admission-test--with-engine engine
    (let* ((connection "guided")
           (adapter (niwa-recording-test--start workspace connection))
           (rules '(:start_rules ((:name "alice" :when (:author "alice")))))
           (stage `("outbox" :operation "reply" :connection ,connection :event_ref "guided-event" :text "GUIDED-REPLY"))
           (later (if (eq mode 'kept) (list stage) (list (list stage) (list stage))))
           (cleared "No public reply guidance is set for guided; any earlier guidance no longer applies.")
           (launch (symbol-function 'niwa-claude-code-launch)))
      (niwa-workspace-inbox-write-settings
       workspace connection `(:source ("recording") :inbox ,rules
                              :outbox (:reply_permission draft-only :reply_guidance "EXACT-GUIDANCE-MARKER")))
      (setq calls (unless mode (list stage)))
      ;; A live ACP session scripts its next prompt at launch; a resumed one
      ;; relaunches with the then-current `calls'.  gptel reads them per request.
      (cl-letf (((symbol-function 'niwa-claude-code-launch)
                 (if (memq mode '(withdraw changed))
                     (niwa-engine-test--claude-launch
                      (lambda (&rest _)
                        `(:meta ((responseText . "Fixture done")
                                 (continuationPrompts
                                  . ,(vector (plist-get (niwa-admission-test--acp-script later) :meta)))))))
                   launch)))
        (let* ((receipt (niwa-admission-test--submit
                         workspace connection (if (eq mode 'withdraw) "guided-first" "guided-event")
                         "alice" "Answer politely." 'claimed))
               (id (plist-get receipt :recipient))
               (buffer (niwa-coordination--live-buffer id)))
          (niwa-admission-test--wait-turn buffer "Answer politely." #'prompts)
          ;; Bind the match so a failure does not print every prompt.
          (let ((guided (cl-some (lambda (prompt) (string-search "EXACT-GUIDANCE-MARKER" prompt)) (prompts))))
            (should guided))
          (when mode
            (should-not (niwa-workspace-outbox-sends workspace))
            (setq calls later results nil))
          (pcase mode
            ('withdraw
             (niwa-workspace-inbox-commit-settings
              workspace connection `(:source ("recording") :inbox ,rules :outbox (:reply_permission draft-only)))
             (niwa-admission-test--submit workspace connection "guided-event" "alice" "Answer again." 'claimed)
             (niwa-admission-test--wait-turn buffer "Answer again." #'prompts)
             (niwa-admission-test--retried-stage results "draft-only")
             (should (equal (list cleared) (niwa-admission-test--guidance-reminders buffer connection))))
            ('changed
             (niwa-workspace-inbox-commit-settings
              workspace connection `(:source ("recording") :inbox ,rules
                                     :outbox (:reply_permission draft-only :reply_guidance "CHANGED-GUIDANCE-MARKER")))
             (niwa-admission-test--owner-send buffer "Reply now.")
             (niwa-admission-test--wait-turn buffer "Reply now." #'prompts)
             (niwa-admission-test--retried-stage results "draft-only" "Nothing was staged")
             (should (equal (list (concat "Public reply guidance from the owner for guided; "
                                          "follow it in every Outbox text:\nCHANGED-GUIDANCE-MARKER"))
                            (niwa-admission-test--guidance-reminders buffer connection)))
             ;; gptel's next request carries the delivered context; ACP's rides a hook.
             (unless acp-p
               (let ((delivered (cl-some (lambda (prompt) (string-search "CHANGED-GUIDANCE-MARKER" prompt))
                                         (prompts))))
                 (should delivered))))
            ('restart
             (let (kill-buffer-query-functions) (kill-buffer buffer))
             (niwa-workspace-inbox-commit-settings
              workspace connection `(:source ("recording") :inbox ,rules :outbox (:reply_permission draft-only)))
             ;; Resume through production persistence, keeping the saved transcript.
             (setq buffer (niwa-session-root-buffer (niwa-workspace-inbox--resolve-session workspace id)))
             (should (buffer-live-p buffer))
             (niwa-admission-test--owner-send buffer "Reply now.")
             (niwa-admission-test--wait-turn buffer "Reply now." #'prompts)
             (niwa-admission-test--retried-stage results "draft-only")
             (should (equal (list cleared) (niwa-admission-test--guidance-reminders buffer connection))))
            ('kept
             (let (kill-buffer-query-functions) (kill-buffer buffer))
             ;; The retained transcript's delivery evidence survives the resume.
             (setq buffer (niwa-session-root-buffer (niwa-workspace-inbox--resolve-session workspace id)))
             (should (buffer-live-p buffer))
             (niwa-admission-test--owner-send buffer "Reply now.")
             (niwa-admission-test--wait-turn buffer "Reply now." #'prompts)
             (should (= 1 (cl-count "outbox" results :key #'car :test #'equal)))
             (should (string-search "draft-only" (cdr (assoc "outbox" results))))
             (should-not (niwa-admission-test--guidance-reminders buffer connection)))
            (_
             ;; The first call staged; the guidance stop did not fire.
             (should (string-search "draft-only" (cdr (assoc "outbox" results))))))
          (pcase-let ((`(,record) (niwa-workspace-outbox-sends workspace)))
            (should (equal "GUIDED-REPLY" (plist-get record :text))))
          (should-not (niwa-recording-test--posts adapter)))))))

(niwa-deftest niwa-admission-test/reply-guidance-before-staging (:quiet t)
  ,test
  (test)
  :doc "gptel receives accepted reply guidance before its first Outbox"
  (niwa-admission-test--reply-guidance 'gptel)
  :doc "ACP receives accepted reply guidance before its first Outbox"
  (niwa-admission-test--reply-guidance 'acp)
  :doc "gptel stages withdrawn guidance only in the response after the stop"
  (niwa-admission-test--reply-guidance 'gptel 'withdraw)
  :doc "ACP stages withdrawn guidance only in the response after the stop"
  (niwa-admission-test--reply-guidance 'acp 'withdraw)
  :doc "gptel stages after a restart only in the response after the guidance stop"
  (niwa-admission-test--reply-guidance 'gptel 'restart)
  :doc "ACP stages after a restart only in the response after the guidance stop"
  (niwa-admission-test--reply-guidance 'acp 'restart)
  :doc "gptel stages at once after a restart with unchanged delivered guidance"
  (niwa-admission-test--reply-guidance 'gptel 'kept)
  :doc "ACP stages at once after a restart with unchanged delivered guidance"
  (niwa-admission-test--reply-guidance 'acp 'kept)
  :doc "gptel stages changed guidance only in the response after the stop"
  (niwa-admission-test--reply-guidance 'gptel 'changed)
  :doc "ACP stages changed guidance only in the response after the stop"
  (niwa-admission-test--reply-guidance 'acp 'changed))

(defun niwa-admission-test--guidance-batches (engine)
  "Check ENGINE stages only in a model response after a guidance stop.
The session has no recorded guidance state.  Its first response emits two
Outbox calls in one batch; neither may stage, because the model emitted
both before it saw the stop.  Its next response, after the stop, stages."
  (niwa-admission-test--with-engine engine
    (let* ((connection "batched")
           (adapter (niwa-recording-test--start workspace connection)))
      (niwa-workspace-inbox-write-settings
       workspace connection '(:source ("recording") :inbox (:start_rules ((:name "alice" :when (:author "alice"))))))
      (setq calls `((("outbox" :operation "reply" :connection ,connection :event_ref "batch-event" :text "SAME-BATCH-ONE")
                     ("outbox" :operation "reply" :connection ,connection :event_ref "batch-event" :text "SAME-BATCH-TWO"))
                    (("outbox" :operation "reply" :connection ,connection :event_ref "batch-event" :text "AFTER-GUIDANCE"))))
      (let* ((receipt (niwa-admission-test--submit workspace connection "batch-event" "alice" "Reply in batches." 'claimed))
             (buffer (niwa-coordination--live-buffer (plist-get receipt :recipient))))
        (niwa-admission-test--wait-turn buffer "Reply in batches." #'prompts)
        (niwa-test--await 10 "The second model response did not return Outbox"
          (= 3 (cl-count "outbox" results :key #'car :test #'equal)))
        ;; RESULTS is newest first; the first batch finishes before the second starts.
        (let ((outcomes (cl-loop for (name . result) in (reverse results)
                                 when (equal name "outbox") collect (format "%s" result))))
          (should (string-search "Nothing was staged" (nth 0 outcomes)))
          (should (string-search "Nothing was staged" (nth 1 outcomes)))
          (should (string-search "draft-only" (nth 2 outcomes))))
        (pcase-let ((`(,record) (niwa-workspace-outbox-sends workspace)))
          (should (equal "AFTER-GUIDANCE" (plist-get record :text))))
        ;; Both stops queue one trusted reminder, delivered before the second response.
        (should (equal '("No public reply guidance is set for batched; any earlier guidance no longer applies.")
                       (niwa-admission-test--guidance-reminders buffer connection)))
        (should-not (niwa-recording-test--posts adapter))))))

(niwa-deftest niwa-admission-test/guidance-stop-holds-same-batch (:quiet t)
  ,test
  (test)
  :doc "gptel cannot stage in the batch that hit the guidance stop, only after it"
  (niwa-admission-test--guidance-batches 'gptel)
  :doc "ACP cannot stage in the batch that hit the guidance stop, only after it"
  (niwa-admission-test--guidance-batches 'acp))

(provide 'test-niwa-admission-acceptance)
;;; test-niwa-admission-acceptance.el ends here
