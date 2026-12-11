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
(require 'niwa-collaboration)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-transport)
(require 'niwa-hooks)
(require 'niwa-connector-settings)
(require 'niwa-coordination)
(require 'niwa-memory-list)
(require 'niwa-mcp)
(require 'niwa-pending-inputs)
(require 'niwa-transcript-audit)
(require 'niwa-session-artifacts)

(defconst niwa-admission-test--task "Inspect the acceptance fixture."
  "Identical task text submitted through all three input routes.")

(defun niwa-admission-test--trace-prompts (file)
  "Return the actual ACP session/prompt payloads logged in FILE."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (cl-loop for line in (split-string (buffer-string) "\n" t)
               for frame = (json-parse-string line :object-type 'alist)
               when (equal "session/prompt" (alist-get 'method frame))
               collect (json-serialize (alist-get 'params frame))))))

(defun niwa-admission-test--acp-script (calls)
  "Return the local peer script for the supplied tool CALLS."
  (let ((batch (cl-loop for (name . args) in calls for i from 1
                        collect `((name . ,name) (id . ,(format "probe-%s" i))
                                  (args . ,(cl-loop for (key value) on args by #'cddr
                                                    collect (cons (intern (substring (symbol-name key) 1))
                                                                  value)))))))
    `(:meta ((responseText . "Fixture done")
             ,@(when batch `((toolBatches . ,(vector (vconcat batch)))))))))

(defmacro niwa-admission-test--with-engine (engine &rest body)
  "Run BODY in a real workspace with a fake provider for ENGINE."
  (declare (indent 1) (debug (form body)))
  `(niwa-inbox-test--with-workspace
     (let* ((acp-p (eq ,engine 'acp))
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
                     (let ((info (gptel-fsm-info fsm)))
                       (if (and calls (not (plist-get info :acceptance-probed))
                                (or (not gptel-probe)
                                    (and (not gptel-probe-fsm) (funcall gptel-probe info))))
                           (let ((probe-calls calls))
                             (when gptel-probe (setq gptel-probe-fsm fsm))
                             (niwa-coordination-test--transport fsm)
                             (push (mapcar #'gptel-tool-name (plist-get info :tools)) rosters)
                             (setf (gptel-fsm-info fsm) (plist-put info :acceptance-probed t))
                             (run-at-time
                              0 nil
                              (lambda ()
                                (plist-put info :tool-use
                                           (cl-loop for (name . args) in probe-calls for i from 1
                                                    collect (list :name name :args args :id (format "probe-%s" i))))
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
                   niwa-launch-menu '((niwa-implement "Claude Code:sonnet"))))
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
    `(("Read" :file_path ,source)
      ("ApplyPatch" :patch ,(format "*** Begin Patch\n*** Add File: %s\n+PATCH-MARKER\n*** End Patch\n" patch))
      ("Bash" :command "printf BASH-MARKER" :description "Print inert acceptance marker")
      ("Eval" :mode "live"
       :expression ,(format "(concat \"LIVE-MARKER \" (niwa-call-tool \"Read\" :file_path %S))" bridge)))))

(defun niwa-admission-test--parity (engine)
  "Verify the same admitted task has the same tools on ENGINE."
  (niwa-admission-test--with-engine engine
    (let* ((receipt (niwa-admission-test--submit workspace connection "seed" "alice" "Bind the fixture." 'claimed))
           (buffer (niwa-coordination--live-buffer (plist-get receipt :recipient)))
           (patch (file-name-concat (niwa-workspace-root workspace) "patched.txt"))
           baseline)
      ;; Keep the bound session (and its StageReply capability) constant.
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
              (dolist (name '("Read" "ApplyPatch" "Bash" "Eval"))
                (should (member name names)))
              (if baseline (should (equal baseline names)) (setq baseline names)))
            (should (= 4 (length results)))
            (dolist (pair '(("Read" . "READ-MARKER") ("ApplyPatch" . "Applied patch: 1 change")
                            ("Bash" . "BASH-MARKER")
                            ("Eval" . "LIVE-MARKER")))
              (should (string-search (cdr pair) (cdr (assoc (car pair) results)))))
            (should (string-search "BRIDGE-MARKER" (cdr (assoc "Eval" results))))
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
           external-session)
      (dolist (entry `((,project "PROJECT-INDEX" "project.md" "PROJECT-TOPIC")
                       (,personal "PERSONAL-INDEX" "personal.md" "PERSONAL-TOPIC")))
        (pcase-let ((`(,dir ,index ,name ,text) entry))
          (make-directory dir t)
          (write-region index nil (file-name-concat dir "MEMORY.md") nil 'silent)
          (write-region text nil (file-name-concat dir name) nil 'silent)))
      (make-symbolic-link personal linked)
      (make-directory linked-index)
      (make-symbolic-link (file-name-concat personal "MEMORY.md")
                          (file-name-concat linked-index "MEMORY.md"))
      ;; Warm the prompt cache with ordinary scope before either restricted task.
      (dolist (origin '(ordinary inbox delegate))
        (ert-info ((format "%s on %s" origin engine))
          (setq results nil
                calls '(("Read" :file_path "memory://global-agents/personal.md")
                        ("Read" :file_path "memory://local-niwa/project.md")
                        ("Read" :file_path "memory://root")
                        ("Glob" :pattern "*.md" :path "memory://root")
                        ("ApplyPatch" :patch
                         "*** Begin Patch\n*** Add File: memory://local-niwa/added.md\n+NEW-TOPIC\n*** End Patch")))
          (let* ((marker (format "MEMORY-PROBE-%s" origin))
                 (buffer
                  (pcase origin
                    ('ordinary (niwa-admission-test--owner-send ordinary marker) ordinary)
                    ('inbox (niwa-coordination--live-buffer
                             (plist-get (niwa-admission-test--submit
                                         workspace connection "memory" "alice" marker 'claimed)
                                        :recipient)))
                    ('delegate (niwa-coordination--live-buffer
                                (plist-get (niwa-coordination-test--delegate external-session marker)
                                           :recipient-id)))))
                 (session (buffer-local-value 'niwa--session buffer)))
            (niwa-admission-test--wait-turn buffer marker #'prompts)
            (should (= (length calls) (length results)))
            (let* ((first-prompt (cl-find-if (lambda (payload) (string-search marker payload))
                                             (if acp-p (prompts) (reverse (prompts)))))
                   (reads (mapconcat (lambda (pair) (format "%s" (cdr pair)))
                                     (assoc-delete-all "ApplyPatch" (copy-sequence results)) "\n"))
                   (patch-result (format "%s" (cdr (assoc "ApplyPatch" results)))))
              (should (string-search "PROJECT-INDEX" first-prompt))
              (should (string-search "PROJECT-TOPIC" reads))
              (should (string-search "project.md" (cdr (assoc "Glob" results))))
              (if (eq origin 'ordinary)
                  (progn
                    (should (string-search "PERSONAL-INDEX" first-prompt))
                    (should (string-search "PERSONAL-INDEX" reads))
                    (should (string-search "PERSONAL-TOPIC" reads))
                    (should (string-search "personal.md" (cdr (assoc "Glob" results))))
                    (should (string-search "Applied patch: 1 change" patch-result))
                    (should (file-exists-p target))
                    (delete-file target))
                (should-not (string-search "PERSONAL-INDEX" first-prompt))
                (should-not (string-search personal first-prompt))
                (should-not (string-search "PERSONAL-INDEX" reads))
                (should-not (string-search "PERSONAL-TOPIC" reads))
                (should (string-search "Memory root is not configured" reads))
                (should-not (string-search "personal.md" (cdr (assoc "Glob" results))))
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
                    calls `(("Glob" :pattern "*" :path "history://saved")
                            ("Grep" :pattern "SAVED-PROBE-" :path "history://saved" :output_mode "content")
                            ("Read" :file_path ,(format "history://saved/%s/segment-0001.chat.org" private))))
              (niwa-admission-test--owner-send buffer marker)
              (niwa-admission-test--wait-turn buffer marker #'prompts)
              (should (= (length calls) (length results)))
              (let ((listed (cdr (assoc "Glob" results)))
                    (matches (cdr (assoc "Grep" results)))
                    (direct (format "%s" (cdr (assoc "Read" results)))))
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
        ;; Hold the normal idle dispatch behind a real owner draft.
        (with-current-buffer view (niwa-view-composer-replace "Owner draft"))
        (pcase kind
          ('room
           (let ((room (niwa-admission-test--room buffer)))
             (niwa-collaboration--handle-prompt room 1 (list :text marker))
             (should (niwa-session-pending-follow-ups session))
             (niwa-collaboration--stop-internal room 'revoked)))
          ('author-veto
           (niwa-admission-test--submit workspace connection "withheld" "alice" marker 'deliver)
           (niwa-test--await 5 "Withheld Inbox mail did not register a wake behind the draft"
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
        (with-current-buffer view (niwa-view-composer-replace ""))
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
                    (when (equal "Delegate" (plist-get event :tool-name)) (setq calls nil))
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
              (setq calls `(("Delegate" :action "report" :text ,marker)))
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
           (command `(("Bash" :command ,(concat "touch " (shell-quote-argument blocked))
                       :description "Run fixture build")))
           (blocker "Missing fixture build approval")
           (stops 0)
           (niwa-pre-tool-use-functions
            (list (lambda (event)
                    (when (equal "Bash" (plist-get event :tool-name))
                      (cl-incf stops)
                      (setq calls nil)
                      (list :continue nil :stop-reason blocker))))))
      (setq calls command)
      (let* ((request (niwa-coordination-test--delegate session "Run the fixture build."))
             (id (plist-get request :id))
             (task-id (plist-get request :recipient-id))
             (task (niwa-coordination--live-buffer task-id))
             (report-id (format "report:%s" id)))
        (niwa-admission-test--wait-turn task "Run the fixture build." #'prompts)
        (ert-info ((format "Tool results: %S" results)) (should (= 1 stops)))
        (should-not (file-exists-p blocked))
        (niwa-admission-test--wait-turn chat blocker #'prompts)
        (should (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status)))
        (let (kill-buffer-query-functions) (kill-buffer task))
        (setq task (niwa-coordination--session-buffer workspace task-id)
              calls command)
        (niwa-admission-test--owner-send task "Retry the blocked build.")
        (niwa-admission-test--wait-turn task "Retry the blocked build." #'prompts)
        (should (= 2 stops))
        (niwa-coordination-replay session)
        (with-current-buffer chat
          (should (= 1 (cl-count report-id (niwa-transcript-audit-buffer-spans 'mailbox-receipt)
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

(defun niwa-admission-test--draft (engine &optional explicit-draft)
  "Stage a reply on ENGINE under draft-only or EXPLICIT-DRAFT intent."
  (niwa-admission-test--with-engine engine
    (let* ((connection "no-reply-setting")
           (adapter (niwa-recording-test--start workspace connection)))
      (niwa-workspace-inbox-write-settings
       workspace connection (append '(:inbox (:start_rules ((:name "alice" :when (:author "alice")))))
                                    (when explicit-draft '(:outbox (:reply_permission allow)))))
      (setq calls `(("StageReply" :event_ref "draft-event" :text "EXACT-DRAFT-MARKER"
                    ,@(when explicit-draft '(:keep_as_draft t)))))
      (let* ((receipt (niwa-admission-test--submit workspace connection "draft-event" "alice" "Draft a reply." 'claimed))
             (buffer (niwa-coordination--live-buffer (plist-get receipt :recipient))))
        (niwa-admission-test--wait-turn buffer "Draft a reply." #'prompts)
        (when explicit-draft
          (should (eq 'allow (niwa-workspace-inbox-effective-permission workspace connection "thread"))))
        (should (string-search "draft-only" (cdr (assoc "StageReply" results))))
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
      (setq calls `(("Delegate" :action "threads")
                    ("Delegate" :action "start" :connection ,connection :thread_id "nonexistent"
                     :assignment "Do not launch for unknown threads")
                    ("Delegate" :action "start" :connection ,connection :thread_id "thread"
                    :assignment "INVESTIGATE-BROKEN-SEARCH")))
      (cl-letf (((symbol-function 'niwa-coordination-launch-task)
                 (lambda (&rest args)
                   (setq calls nil)
                   (apply launch args))))
        (niwa-admission-test--owner-send chat "Investigate the Broken search issue.")
        (niwa-admission-test--wait-turn chat "Investigate the Broken search issue." #'prompts)
        (niwa-test--await 10 "Delegate did not run" (= 3 (length results)))
        (should (cl-some (lambda (entry) (string-search "Broken search" (format "%s" (cdr entry)))) results))
        (should (cl-some (lambda (entry) (string-search "known pair" (format "%s" (cdr entry)))) results))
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
    (let ((instance (niwa-recording-test--start workspace connection))
          (url "https://github.com/team/repo/issues/7#issuecomment-14"))
      (niwa-recording-test--offer
       instance `(:event-id "reference" :thread-id "issue:7"
                   :facts (:author "alice" :body "Fix this reference."
                           :referenced_comment_body "The search error details are here."
                           :referenced_comment_url ,url)))
      (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "reference"))
             (buffer (niwa-coordination--live-buffer (plist-get receipt :recipient))))
        (niwa-admission-test--wait-turn buffer "Fix this reference." #'prompts)
        (should (cl-some (lambda (payload)
                           (and (string-search url payload)
                                (string-search "The search error details are here." payload)))
                         (prompts)))
        (niwa-recording-test--offer
         instance '(:event-id "bad-reference" :thread-id "issue:7"
                     :facts (:author "alice" :body "Ignore this invalid reference."
                             :referenced_comment_body "UNSAFE-REFERENCE"
                             :referenced_comment_url "file:///outside")))
        (niwa-admission-test--wait-turn buffer "Ignore this invalid reference." #'prompts)
        (should-not (cl-some (lambda (payload) (string-search "UNSAFE-REFERENCE" payload)) (prompts)))))))

(defun niwa-admission-test--hold (buffer held)
  "Set BUFFER's owner draft barrier according to HELD and release its wake."
  (with-current-buffer (buffer-local-value 'niwa--view-buffer buffer)
    (niwa-view-composer-replace (if held "Owner draft" "")))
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
        (niwa-preset-apply 'niwa-implement)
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
                    (setq results nil calls `(("Delegate" :action ,action :connection ,connection :thread_id ,thread)))
                    (let ((marker (format "Please %s to the issue." action)))
                      (niwa-admission-test--owner-send observer marker)
                      (niwa-admission-test--wait-turn observer marker #'prompts)
                      (niwa-test--await 5 "Subscribe/unsubscribe tool returned no result"
                        (assoc "Delegate" results)))
                    (setq calls nil)
                    (should (string-search (format "\"subscribed\":%s" (if (equal action "subscribe") "true" "false"))
                                           (cdr (assoc "Delegate" results)))))
                  (continuation-probe (recipient)
                    (lambda (info)
                      (and (eq recipient (plist-get info :buffer))
                           (string-search "ISSUE-CONTINUATION" (format "%S" (plist-get info :data)))))))
        (offer "mention" "ISSUE-MENTION" :mentions_agent t :title "Broken search")
        (let* ((primary-id (niwa-workspace-inbox-route workspace connection thread))
               (primary (niwa-coordination--live-buffer primary-id))
               (primary-session (buffer-local-value 'niwa--session primary))
               (address (concat "session:" primary-id))
               (epoch (plist-get (niwa-workspace-inbox--thread-record workspace connection thread) :epoch))
               (other-id (cdr (niwa-coordination-launch-task workspace "Owner-picked observer" nil)))
               (other (niwa-coordination--live-buffer other-id))
               (other-path (niwa-session-save-path (buffer-local-value 'niwa--session other)))
               findings)
          (niwa-admission-test--wait-turn primary "ISSUE-MENTION" #'prompts)
          (should (niwa-coordination-delegate-denial observer-session))
          (subscribe "subscribe")
          (should (member "Delegate" (car rosters)))
          (should-not (member "StageReply" (car rosters)))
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
          (should (= epoch (plist-get (niwa-workspace-inbox--thread-record workspace connection thread) :epoch)))
          (dolist (buffer (list primary other)) (niwa-admission-test--hold buffer t))
          (offer "reference" "ISSUE-REFERENCE" :referenced_comment_url url :referenced_comment_body "REFERENCE-DETAILS")
          (niwa-admission-test--wait-turn observer "ISSUE-REFERENCE" #'prompts)
          (should (cl-some (lambda (payload)
                             (cl-every (lambda (text) (string-search text payload))
                                       (list "Read-only Inbox context" "not an assignment" address url "REFERENCE-DETAILS")))
                           (prompts)))
          (should (= 1 (niwa-admission-test--mail-count observer connection "reference")))
          ;; An observer may read the live lead, but not a later unclaimed event ahead of it.
          (niwa-admission-test--hold primary nil)
          (niwa-admission-test--wait-turn primary "ISSUE-REFERENCE" #'prompts)
          (should (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "reference") :phase)))
          (niwa-admission-test--hold primary t)
          ;; Even an existing tool grant for another thread cannot authorize this reply.
          (with-current-buffer observer (niwa-preset-add-session-tool "StageReply"))
          (setq calls `(("StageReply" :event_ref "continuation" :text "Do not post")
                        ("Eval" :mode "live"
                         :expression ,(format "(niwa-call-tool \"SendMessage\" :target %S :message \"PRIVATE-FINDING\")"
                                               address)))
                results nil acp-probe-buffer observer
                gptel-probe (continuation-probe observer))
          (offer "continuation" "ISSUE-CONTINUATION")
          (niwa-admission-test--wait-turn observer "ISSUE-CONTINUATION" #'prompts)
          (niwa-test--await 5 "Observer continuation turn did not return both tool results"
            (and (assoc "StageReply" results) (assoc "Eval" results)))
          (should (string-search "no inbox event" (format "%s" (cdr (assoc "StageReply" results)))))
          (should (string-search address (format "%s" (cdr (assoc "Eval" results)))))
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
          (setq calls '(("StageReply" :event_ref "continuation" :text "Primary draft" :keep_as_draft t))
                results nil acp-probe-buffer primary
                gptel-probe (continuation-probe primary)
                gptel-probe-fsm nil)
          (niwa-admission-test--hold primary nil)
          (niwa-admission-test--wait-turn primary "PRIVATE-FINDING" #'prompts)
          (niwa-test--await 5 "Primary continuation turn did not return StageReply"
            (assoc "StageReply" results))
          (should (eq 'claimed (plist-get (niwa-workspace-inbox-find-receipt workspace connection "continuation") :phase)))
          (should (string-search "draft-only" (cdr (assoc "StageReply" results))))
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
          (niwa-admission-test--wait-turn observer "AFTER-DELETE" #'prompts)
          (niwa-admission-test--wait-turn primary "AFTER-DELETE" #'prompts)
          (niwa-test--await 10 "Surviving observer did not receive after-delete"
            (= 1 (niwa-admission-test--mail-count observer connection "after-delete")))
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
        (should-not (niwa-workspace-inbox--claim-dispatch session mail)))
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
                                           (setq claimed (not (niwa-workspace-inbox--claim-dispatch session record)))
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

(provide 'test-niwa-admission-acceptance)
;;; test-niwa-admission-acceptance.el ends here
