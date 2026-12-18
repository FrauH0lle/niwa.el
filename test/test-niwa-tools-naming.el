;;; test-niwa-tools-naming.el --- Tool identity across engines -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise isolated names through admitted requests, not a provider service.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))

(niwa-deftest niwa-tools-naming-routes
  (:quiet t :doc "Preserve exact native, deferred and wrapped identities through dispatch")
  (niwa-roster-test--with-engines
    (let* ((name ,name) (route ',route) (path (list ,category name))
           (spec (list :tool path)) (native (eq route 'native))
           (wrapped (equal ,category "niwa-extra"))
           (logical (if wrapped "niwa-extra/proof-check" name))
           effects)
      (niwa-define-tool
       :wrap (gptel-make-tool :category "extra" :name "proof-check" :description "External token."
                              :args '((:name "token" :type string :description "Test token"))
                              :function (lambda (token) (push 'external effects) (concat "external:" token)))
       :read-only-p t)
      (niwa-define-tool
       :name name :description "Check a token."
       :args ((token string :required "Test token")) :read-only-p t
       :handler (lambda (args) (push 'local effects) (list :result (concat "checked:" (plist-get args :token)))))
      (niwa-preset-apply 'niwa-standard)
      (niwa-preset-add-session-tool (if native spec (list :discoverable spec)))
      (pcase-let* ((result (if wrapped "external:route-proof" "checked:route-proof"))
                   (`(,schema ,reply ,view)
                    (niwa-roster-test--probe logical '(:token "route-proof") route)))
        (when native
          (let ((params (plist-get schema (if (eq engine 'acp) :inputSchema :parameters))))
            (should (equal (plist-get schema :description) (if wrapped "External token." "Check a token.")))
            (should (equal (plist-get params :type) "object"))
            (should (eq (plist-get params :additionalProperties) :false))
            (should (equal (plist-get params :required) ["token"]))
            (should (equal (plist-get (plist-get (plist-get params :properties) :token) :type) "string"))))
        (should (equal effects (if wrapped '(external) '(local))))
        (should (string-search result reply))
        (with-current-buffer view
          (niwa-view--full-rerender)
          (goto-char (niwa-view-transcript-tail))
          (let ((case-fold-search nil))
            (search-backward (concat (if native name logical) ": route-proof"))
            (niwa-view-toggle-section)
            (should (search-forward result (niwa-view-transcript-tail) t)))))))
  (name category route)
  "proof-check" "niwa" native
  "proof-check" "niwa" eval
  "code" "niwa" native
  "code" "niwa" eval
  "proof-check" "niwa-extra" native
  "proof-check" "niwa-extra" eval)

(niwa-deftest niwa-tools-naming-patch
  (:quiet t :doc "Exercise patch hooks and Plan enforcement on both engines")
  (niwa-roster-test--with-engines
    (niwa-define-preset patch-review :parents (niwa-standard)
      :tools ((:tool "read") (:tool "eval") (:tool "apply-patch")))
    (niwa-preset-apply 'patch-review)
    (let ((niwa-hooks-require-project-trust nil)
          (policy (file-name-concat root ".niwa/hooks/policy.py")))
      (make-directory (file-name-directory policy) t)
      (dolist (path '(".niwa/hooks.json" ".niwa/hooks/policy.py"))
        (copy-file (file-name-concat (file-name-directory (locate-library "niwa")) path)
                   (file-name-concat root path)))
      (pcase-let ((`(,schema ,reply ,view)
                   (niwa-roster-test--probe
                    "apply-patch" '(:patch "*** Begin Patch\n*** Add File: source.txt\n+safe\n*** End Patch") 'native)))
        (should-not (niwa-tool-ensure "ApplyPatch"))
        (should-error (gptel-get-tool "ApplyPatch"))
        (should (string-search "sessions://current/plans/" (plist-get schema :description)))
        (should (string-search "Applied patch: 1 change" reply))
        (should (equal "safe\n" (niwa-test--read-file (file-name-concat root "source.txt"))))
        (with-current-buffer view
          (niwa-view--full-rerender)
          (should (string-search "apply-patch: 1 file" (buffer-string))))
        (let* ((add "*** Begin Patch\n*** Add File: sessions://current/work/check.md\n+verified\n*** End Patch")
               (calls `(("eval" :expression ,(prin1-to-string `(niwa-call-tool "apply-patch" :patch ,add)))
                        ("read" :file_path "sessions://current/work/check.md")))
               (replies (nth 4 (niwa-roster-test--turn "Write a working note and read it." calls))))
          (should (string-search "Applied patch: 1 change" (car replies)))
          (should (string-search "verified" (cadr replies))))
        (let* ((move "*** Begin Patch\n*** Update File: source.txt\n*** Move to: generated.elc\n*** End Patch")
               (calls `(("apply-patch" :patch ,move)
                        ("eval" :expression ,(prin1-to-string `(niwa-call-tool "apply-patch" :patch ,move)))))
               (replies (nth 4 (niwa-roster-test--turn "Try the generated destination." calls))))
          (should (= 2 (length replies)))
          (dolist (result replies)
            (should (string-search "generated .elc files must not be edited" result)))
          (should-not (file-exists-p (file-name-concat root "generated.elc")))
          (with-current-buffer view
            (niwa-view--full-rerender)
            (goto-char (niwa-view-transcript-tail))
            (search-backward "apply-patch")
            (niwa-view-toggle-section)
            (should (search-forward "generated .elc files must not be edited" (niwa-view-transcript-tail) t))))
        (with-temp-file policy (insert "raise SystemExit(1)\n"))
        ;; A failed guard stops the turn, so there may be no next sample.
        (let (outcome)
          (niwa-pipeline-run-tool-outcome
           (niwa-tool-ensure "apply-patch") (lambda (value) (setq outcome value))
           '(:patch "*** Begin Patch\n*** Delete File: source.txt\n*** End Patch"))
          (niwa-test--await 10 "Guard did not settle" outcome)
          (should (string-search "blocked by PreToolUse: Hook exited with status 1" (plist-get outcome :result))))
        (should (equal "safe\n" (niwa-test--read-file (file-name-concat root "source.txt"))))
        (let ((path (niwa-session-save-path session)))
          (test-niwa-session-persistence--release-and-kill buffer session)
          (setq buffer (niwa-session-persistence-restore path nil nil workspace)
                session (buffer-local-value 'niwa--session buffer))
          (with-current-buffer (niwa-view--ensure buffer)
            (niwa-view--full-rerender)
            (goto-char (point-min))
            (search-forward "apply-patch: 1 file")
            (search-forward "apply-patch: 1 file")
            (search-forward "apply-patch")
            (niwa-view-toggle-section)
            (should (search-forward "generated .elc files must not be edited" (niwa-view-transcript-tail) t))))))))

(niwa-deftest niwa-tools-naming-refusals
  (:quiet t :doc "Reject unauthorized calls without executing the handler")
  (niwa-roster-test--with-engines
    (let ((niwa-hooks-require-project-trust nil) events effects)
      (niwa-define-tool
       :name "proof-check" :description "Check a token."
       :args ((token string :required "Test token")) :read-only-p t
       :handler (lambda (args) (push args effects) (list :result (concat "accepted:" (plist-get args :token)))))
      (niwa-define-tool
       :name "proof-check" :category "extra" :description "Not granted."
       :args ((token string :required "Test token")) :read-only-p t
       :handler (lambda (_) (push 'foreign effects) (list :result "wrong tool")))
      (should (niwa-tool-for-call "extra/proof-check"))
      (niwa-preset-apply 'niwa-standard)
      (niwa-preset-add-session-tool '(:tool ("niwa" "proof-check")))
      (niwa-skills-test--write-skill
       (file-name-concat root ".niwa/skills") "observe"
       "name: observe\ndescription: Check identity\nhooks:
  PreToolUse:
    - matcher: proof-check
      hooks:
        - type: elisp
          function: niwa-naming-test--observe" "Observe $ARGUMENTS")
      (niwa-skills-install session buffer)
      (cl-letf (((symbol-function 'niwa-naming-test--observe)
                 (lambda (event) (push (plist-get event :tool-name) events) nil)))
        (pcase-let ((`(,_ ,_ ,_ ,_ (,direct ,child ,case ,prefix ,wrong ,absent ,link))
                     (niwa-roster-test--turn
                      "$observe names"
                      '(("proof-check" :token "first")
                        ("eval" :expression "(niwa-call-tool \"proof-check\" :token \"second\")")
                        ("Proof-Check" :token "wrong")
                        ("mcp__niwa__proof-check" :token "wrong")
                        ("eval" :expression "(niwa-call-tool \"extra/proof-check\" :token \"wrong\")")
                        ("eval" :expression "(niwa-call-tool \"proof_check\" :token \"wrong\")")
                        ("read" :file_path "tools://extra%2Fproof-check")))))
          (should (equal events '("proof-check" "proof-check")))
          (should (equal effects '((:token "second") (:token "first"))))
          (should (string-search "accepted:first" direct))
          (should (string-search "accepted:second" child))
          (dolist (reply (list case prefix))
            (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool") reply)))
          (dolist (reply (list wrong absent)) (should (string-search "is not available" reply)))
          (should (string-search "unavailable" link)))))))

(niwa-deftest niwa-tools-naming-questionnaire
  (:quiet t :doc "Render questionnaire answers and cancellations consistently")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (when ,cancel (niwa-preset-add-session-tool '(:tool "ask")))
    (let* ((view (niwa-view--ensure buffer))
           (timer (run-at-time
                   0 0.05
                   (lambda ()
                     (with-current-buffer view
                       (dolist (overlay (overlays-in (point-min) (point-max)))
                         (let ((form (overlay-get overlay 'niwa--remote)))
                           (when (plist-get form :questions)
                             (if ,cancel (funcall (plist-get form :cancel))
                               (funcall (plist-get form :answer) '("Indigo")))))))))))
      (unwind-protect
          (pcase-let ((`(,_ ,reply ,_)
                       (niwa-roster-test--probe
                        "ask" '(:questions [(:question "Which color?" :options ["Blue" "Green"])]) ',route)))
            (should (string-search ,result reply))
            (with-current-buffer view
              (niwa-view--full-rerender)
              (goto-char (niwa-view-transcript-tail))
              (let ((case-fold-search nil))
                (search-backward (if ,cancel "ask (error)" "ask: 1 question"))
                (niwa-view-toggle-section)
                (should (search-forward ,result (niwa-view-transcript-tail) t)))))
        (cancel-timer timer))))
  (route cancel result)
  eval nil "Indigo"
  native t "questionnaire was cancelled")

(niwa-deftest niwa-tools-naming-notice
  (:quiet t :doc "Report notifications and suppress repeated delivery")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:tool "notify"))
    (let* (notices
           (niwa-notify-function (lambda (kind details)
                                   (when (eq kind 'notify) (push (plist-get details :text) notices))))
           (args '(:text "Build failed")))
      (pcase-let ((`(,_ ,reply ,view) (niwa-roster-test--probe "notify" args 'native)))
        (should (string-search "Notified: Build failed" reply))
        (should (string-search "Duplicate notice suppressed"
                               (nth 2 (niwa-roster-test--turn "Repeat." (list (cons "notify" args))))))
        (should (equal notices '("Build failed")))
        (with-current-buffer view
          (niwa-view--full-rerender)
          (goto-char (niwa-view-transcript-tail))
          (let ((case-fold-search nil))
            (search-backward "notify: Build failed")
            (niwa-view-toggle-section)
            (should (search-forward "Duplicate notice suppressed" (niwa-view-transcript-tail) t))))))))

(niwa-deftest niwa-tools-naming-editor
  (:quiet t :doc "Resolve editor inspection calls without exposing ungranted namesakes")
  (niwa-roster-test--with-engines
    (let* ((name ,name) (route ',route) (spec (list :tool (list "niwa" name))))
      (with-temp-file (expand-file-name "outline.el" root)
        (insert ";;; Outline\n(defun example-leaf () (mapcar #'car nil))\n"))
      (niwa-define-tool :name name :category "extra" :description "Not granted."
                        :args ((token string :required "Token")) :read-only-p t :handler #'ignore)
      (niwa-preset-apply 'niwa-standard)
      (niwa-preset-add-session-tool (if (eq route 'native) spec (list :discoverable spec)))
      (pcase-let ((`(,_ ,reply ,view) (niwa-roster-test--probe name ',args route)))
        (should (string-search ,result reply))
        (with-current-buffer view
          (niwa-view--full-rerender)
          (goto-char (niwa-view-transcript-tail))
          (let ((case-fold-search nil))
            (search-backward (concat name ": " ,target))
            (niwa-view-toggle-section)
            (should (search-forward ,result (niwa-view-transcript-tail) t)))))))
  (name route args target result)
  "emacs-find" eval (:kind "function" :pattern "mapcar") "completions mapcar" "mapcar"
  "emacs-describe" native (:symbol "mapcar" :aspect "documentation") "documentation mapcar" "FUNCTION"
  "xref-definitions" native (:file_path "outline.el" :pattern "^niwa-tools-register$")
  "^niwa-tools-register$ in outline.el" "niwa-tools.el:"
  "xref-references" eval (:file_path "outline.el" :identifier "mapcar")
  "mapcar in outline.el" "outline.el:2:"
  "imenu" native (:file_path "outline.el") "outline.el" "example-leaf"
  "imenu" eval (:file_path "outline.el") "outline.el" "example-leaf")

(niwa-deftest niwa-tools-naming-syntax
  (:quiet t :doc "Present syntax ranges from the JSON grammar")
  (niwa-roster-test--with-engines
    (skip-unless (and (fboundp 'json-ts-mode) (treesit-ready-p 'json t)))
    (let ((auto-mode-alist (cons '("sample[.]json$" . json-ts-mode) auto-mode-alist)))
      (with-temp-file (expand-file-name "sample.json" root) (insert "[42]\n"))
      (niwa-preset-apply 'niwa-standard)
      (pcase-let ((`(,_ ,reply ,view)
                   (niwa-roster-test--probe "tree-sitter" '(:file_path "sample.json" :line 1 :column 1
                                                            :include_ancestors t) 'eval)))
        (should (string-search "Range: 2-4" reply))
        (should (string-search "array (1-5)" reply))
        (with-current-buffer view
          (niwa-view--full-rerender)
          (goto-char (niwa-view-transcript-tail))
          (search-backward "tree-sitter: sample.json (line 1)"))))))

(niwa-deftest niwa-tools-naming-inventory
  (:doc "Resolve every short built-in grant before a registered foreign namesake")
  (let ((niwa-tool--registry (make-hash-table :test #'equal))
        (niwa-tool--resolve-cache (make-hash-table :test #'equal))
        (gptel--known-tools nil)
        (builtins '("agent-start" "apply-patch" "artifact-create"
                    "artifact-edit" "artifact-save-image" "ask" "bash" "delegate" "emacs-describe" "emacs-find"
                    "eval" "execution-io" "execution-stop" "glob" "goal-create" "goal-update" "grep"
                    "imenu" "inbox" "interrupt-turn" "monitor" "note-write" "notify" "outbox" "read" "schedule"
                    "send-message" "skill" "task-write" "tree-sitter" "wait-for-mail" "web-fetch"
                    "web-search" "xref-definitions" "xref-references")))
    (dolist (name builtins)
      (niwa-tool-clear-registry)
      (let ((gptel--known-tools nil))
        (niwa-tool-register (niwa-tool--create :name name :category "extra"))
        (niwa-tool-ensure name)
        (let ((resolved (niwa-tool-resolve `((:tool ,name)))))
          (should (equal (list name) (mapcar #'niwa-tool-call-name (plist-get resolved :active)))))))
    (niwa-tool-clear-registry)
    (niwa-tools-register)
    (should (equal builtins (sort (mapcar #'niwa-tool-call-name (niwa-tool-all)) #'string<)))
    (dolist (old-name '("Eval" "Skill" "SharedCreate" "SharedEdit" "SharedSaveImage"
                        "Delegate" "Inbox" "Outbox" "StageReply" "StagePullRequest"))
      (should-not (niwa-tool-for-call old-name)))
    (should-not (niwa-tool-groups (niwa-tool-for-call "outbox")))))

(niwa-deftest niwa-tools-naming-offers
  (:quiet t :doc "Check exact tool offers across presets and restrictions")
  (niwa-roster-test--with-engines
    (niwa-define-preset native-specialists :parents (niwa-standard)
      :tools (read (:tool "bash") (:tool "apply-patch") (:tool "eval")
                   (:tool "execution-io") (:tool "monitor") (:tool "notify")
                   (:tool "schedule") (:tool "delegate") (:tool "inbox") (:tool "skill")
                   (:inspect tools) (:discoverable (:inspect executions))
                   (:discoverable (:tool "execution-stop")) (:discoverable edit)
                   (:discoverable util) (:discoverable code) (:discoverable web)
                   (:discoverable elisp) (:discoverable tasks) (:discoverable agents) (:discoverable notes)))
    (niwa-preset-apply ',preset)
    (when ,plan (niwa-plan-mode-enter session))
    (should (equal (niwa-roster-test--offer ',call) ',expected)))
  (preset plan call expected)
  niwa-standard nil read
  (("apply-patch" "bash" "eval" "read")
   ("agent-start" "artifact-create" "artifact-edit" "artifact-save-image" "ask" "emacs-describe"
    "emacs-find" "execution-io" "execution-stop" "glob" "goal-create" "grep" "imenu" "interrupt-turn"
    "monitor" "note-write" "notify" "schedule" "send-message" "skill" "task-write" "tree-sitter" "wait-for-mail"
    "web-fetch" "web-search" "xref-definitions" "xref-references")
   nil (agents executions goal inbox info quotas skills tasks tools) nil)
  niwa-minimal nil Eval
  (("bash" "eval")
   ("agent-start" "apply-patch" "artifact-create" "artifact-edit" "artifact-save-image" "ask" "emacs-describe"
    "emacs-find" "execution-io" "execution-stop" "glob" "goal-create" "grep" "imenu" "interrupt-turn"
    "monitor" "note-write" "notify" "read" "schedule" "send-message" "skill" "task-write" "tree-sitter" "wait-for-mail"
    "web-fetch" "web-search" "xref-definitions" "xref-references")
   nil (agents executions goal inbox info quotas skills tasks tools) nil)
  niwa-standard t read (("apply-patch" "bash" "read") nil nil nil nil)
  niwa-minimal t bash (("bash") nil nil nil nil)
  native-specialists nil read
  (("apply-patch" "bash" "eval" "execution-io" "glob" "grep" "monitor" "notify" "read" "schedule"
    "skill")
   ("agent-start" "artifact-create" "artifact-edit" "artifact-save-image" "ask" "emacs-describe"
    "emacs-find" "execution-stop" "goal-create" "imenu" "interrupt-turn" "note-write" "send-message"
    "task-write" "tree-sitter" "wait-for-mail" "web-fetch" "web-search" "xref-definitions"
    "xref-references")
   (tools) (agents executions goal inbox info quotas skills tasks) nil)
  native-specialists t read
  (("agent-start" "apply-patch" "ask" "bash" "emacs-describe" "emacs-find" "execution-io"
    "execution-stop" "glob" "grep" "imenu" "interrupt-turn" "monitor" "note-write" "notify" "read"
    "schedule" "send-message" "skill" "task-write" "tree-sitter" "wait-for-mail" "web-fetch"
    "web-search" "xref-definitions" "xref-references")
   nil (agents executions goal inbox info quotas skills tasks tools) nil
   ("agent-start" "ask" "emacs-describe" "emacs-find" "execution-stop" "imenu" "interrupt-turn"
    "note-write" "send-message" "task-write" "tree-sitter" "wait-for-mail" "web-fetch" "web-search"
    "xref-definitions" "xref-references")))

(niwa-deftest niwa-tools-naming-agent-mail
  (:quiet t :doc "Queue agent mail and show its destination")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (when (eq ',route 'native) (niwa-preset-add-session-tool '(:tool ("niwa" "send-message"))))
    (pcase-let ((`(,_ ,reply ,view)
                 (niwa-roster-test--probe "send-message" '(:target "/root" :message "Check receipt") ',route)))
      (should (string-search "Queued for /root." reply))
      (with-current-buffer view
        (niwa-view--full-rerender)
        (should (string-search "send-message: /root (message queued)" (buffer-string))))))
  (route) native eval)

(niwa-deftest niwa-tools-naming-read-selector
  (:quiet t :doc "Distinguish the read group from a single read grant")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let ((role (niwa-agent--create :name "auditor" :description "Check offers" :frozen-p t
                                    :system-prompt "Report the evidence." :tools '(,selector))))
      (should (equal (car (niwa-roster-test--offer 'read role)) ',expected))))
  (selector expected)
  read ("glob" "grep" "read")
  (:group read) ("glob" "grep" "read")
  (:tool ("niwa" "read")) ("read"))

(niwa-deftest niwa-tools-naming-file-routes
  (:quiet t :doc "Read, glob and grep the same fixture on both engines")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (with-temp-file (file-name-concat root "sample.txt") (insert "needle\n"))
    (when (and (eq ',route 'native) (not (equal ,name "read")))
      (niwa-preset-add-session-tool (list :tool (list "niwa" ,name))))
    (should (string-search ,result (cadr (niwa-roster-test--probe ,name ',args ',route)))))
  (name args route result)
  "read" (:file_path "sample.txt") native "needle"
  "glob" (:pattern "*.txt") native "sample.txt"
  "glob" (:pattern "*.txt") eval "sample.txt"
  "grep" (:pattern "needle") native "sample.txt"
  "grep" (:pattern "needle") eval "sample.txt")

(niwa-deftest niwa-tools-naming-retained
  (:quiet t :doc "Keep retained tool selection distinct from a same-named group")
  (niwa-roster-test--with-engines
    (niwa-define-tool :name "code" :description "Check a token." :read-only-p t
                      :args ((token string :required "Test token")) :handler #'ignore)
    (niwa-preset-apply 'niwa-standard)
    (let ((niwa-agent-conversation-save-debounce 0)
          (role (niwa-agent--create :name "auditor" :description "Check offers" :frozen-p t
                                   :system-prompt "Report the requested evidence."
                                   :tools '((:inspect tools) (:discoverable (:inspect tasks))
                                            (:discoverable (:tool ("niwa" "code")))))))
      (dolist (origin (list role "/root/auditor"))
        (should (equal (niwa-roster-test--offer 'read origin)
                       '(("code" "read") nil (tasks tools) nil ("code"))))))))

(niwa-deftest niwa-tools-naming-session-extras
  (:quiet t :doc "Resolve session code and outbox grants without broadening the preset")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let ((before (niwa-roster-test--offer 'read)))
      (should-not (member "outbox" (append (car before) (cadr before))))
      (niwa-preset-add-session-tool 'code)
      (niwa-preset-add-session-tool '(:tool "outbox"))
      (should (equal (niwa-roster-test--offer 'read)
                     (list '("apply-patch" "bash" "eval" "imenu" "outbox" "read" "tree-sitter"
                             "xref-definitions" "xref-references")
                           (seq-difference (cadr before) '("imenu" "tree-sitter" "xref-definitions" "xref-references"))
                           nil (nth 3 before) nil))))))

(provide 'test-niwa-tools-naming)
;;; test-niwa-tools-naming.el ends here
