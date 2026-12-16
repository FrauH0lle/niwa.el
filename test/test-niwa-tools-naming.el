;;; test-niwa-tools-naming.el --- Tool identity across engines -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise isolated names through admitted requests, not a provider service.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))

(niwa-deftest niwa-tools-naming-routes (:quiet t)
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
      (niwa-preset-apply 'niwa-lean)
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

(niwa-deftest niwa-tools-naming-refusals (:quiet t)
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
      (niwa-preset-apply 'niwa-lean)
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
                        ("Eval" :expression "(niwa-call-tool \"proof-check\" :token \"second\")")
                        ("Proof-Check" :token "wrong")
                        ("mcp__niwa__proof-check" :token "wrong")
                        ("Eval" :expression "(niwa-call-tool \"extra/proof-check\" :token \"wrong\")")
                        ("Eval" :expression "(niwa-call-tool \"proof_check\" :token \"wrong\")")
                        ("Read" :file_path "tools://extra%2Fproof-check")))))
          (should (equal events '("proof-check" "proof-check")))
          (should (equal effects '((:token "second") (:token "first"))))
          (should (string-search "accepted:first" direct))
          (should (string-search "accepted:second" child))
          (dolist (reply (list case prefix))
            (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool") reply)))
          (dolist (reply (list wrong absent)) (should (string-search "is not available" reply)))
          (should (string-search "unavailable" link)))))))

(niwa-deftest niwa-tools-naming-inventory ()
  (let ((niwa-tool--registry (make-hash-table :test #'equal))
        (niwa-tool--resolve-cache (make-hash-table :test #'equal))
        (gptel--known-tools nil)
        (builtins '("Agent" "ApplyPatch" "Ask" "Bash" "CreateGoal" "Delegate" "EmacsDescribe"
                    "EmacsFind" "Eval" "Glob" "Grep" "Imenu" "Inbox" "InterruptAgent" "Monitor"
                    "NoteWrite" "Notify" "Outbox" "Read" "Schedule" "SendMessage" "SharedCreate"
                    "SharedEdit" "SharedSaveImage" "Skill" "StopExecution" "TaskWrite" "Treesitter"
                    "UpdateGoal" "WaitAgent" "WriteStdin" "XrefDefinitions" "XrefReferences"
                    "niwa-web/WebFetch" "niwa-web/WebSearch")))
    (dolist (name (remove "Outbox" builtins))
      (niwa-tool-clear-registry)
      (let ((gptel--known-tools nil))
        (should (equal name (niwa-tool-call-name (niwa-tool-ensure (car (last (split-string name "/")))))))))
    (niwa-tool-clear-registry)
    (niwa-tools-register)
    (should (equal builtins (sort (mapcar #'niwa-tool-call-name (niwa-tool-all)) #'string<)))
    (should-not (niwa-tool-groups (niwa-tool-for-call "Outbox")))))

(niwa-deftest niwa-tools-naming-offers (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply ',preset)
    (when ,plan (niwa-plan-mode-enter session))
    (should (equal (niwa-roster-test--offer ',call) ',expected)))
  (preset plan call expected)
  niwa-lean nil Read
  (("ApplyPatch" "Bash" "Eval" "Read") ("StopExecution" "WriteStdin") nil (executions) nil)
  niwa-bash nil Eval
  (("Bash" "Eval") ("Read" "StopExecution" "WriteStdin") nil (executions) nil)
  niwa-lean t Read (("ApplyPatch" "Bash" "Read") nil nil nil nil)
  niwa-bash t Bash (("Bash") nil nil nil nil)
  niwa-implement nil Read
  (("ApplyPatch" "Bash" "Eval" "Glob" "Grep" "Monitor" "Notify" "Read" "Schedule" "Skill" "WriteStdin")
   ("Agent" "Ask" "CreateGoal" "EmacsDescribe" "EmacsFind" "Imenu" "InterruptAgent" "NoteWrite"
    "SendMessage" "SharedCreate" "SharedEdit" "SharedSaveImage" "StopExecution" "TaskWrite"
    "Treesitter" "WaitAgent" "XrefDefinitions" "XrefReferences" "niwa-web/WebFetch" "niwa-web/WebSearch")
   (tools) (agents executions goal inbox info quotas skills tasks) nil)
  niwa-implement t Read
  (("Agent" "ApplyPatch" "Ask" "Bash" "EmacsDescribe" "EmacsFind" "Glob" "Grep" "Imenu"
    "InterruptAgent" "Monitor" "NoteWrite" "Notify" "Read" "Schedule" "SendMessage" "Skill"
    "StopExecution" "TaskWrite" "Treesitter" "WaitAgent" "WriteStdin" "XrefDefinitions" "XrefReferences"
    "niwa-web/WebFetch" "niwa-web/WebSearch")
   nil (agents executions goal inbox info quotas skills tasks tools) nil
   ("Agent" "Ask" "EmacsDescribe" "EmacsFind" "Imenu" "InterruptAgent" "NoteWrite" "SendMessage"
    "StopExecution" "TaskWrite" "Treesitter" "WaitAgent" "XrefDefinitions" "XrefReferences"
    "niwa-web/WebFetch" "niwa-web/WebSearch")))

(niwa-deftest niwa-tools-naming-retained (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-define-tool :name "code" :description "Check a token." :read-only-p t
                      :args ((token string :required "Test token")) :handler #'ignore)
    (niwa-preset-apply 'niwa-implement)
    (let ((niwa-agent-conversation-save-debounce 0)
          (role (niwa-agent--create :name "auditor" :description "Check offers" :frozen-p t
                                   :system-prompt "Report the requested evidence."
                                   :tools '((:inspect tools) (:discoverable (:inspect tasks))
                                            (:discoverable (:tool ("niwa" "code")))))))
      (dolist (origin (list role "/root/auditor"))
        (should (equal (niwa-roster-test--offer 'Read origin)
                       '(("Read" "code") nil (tasks tools) nil ("code"))))))))

(niwa-deftest niwa-tools-naming-session-extras (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-lean)
    (niwa-preset-add-session-tool 'code)
    (niwa-preset-add-session-tool '(:tool ("niwa" "Outbox")))
    (should (equal (niwa-roster-test--offer 'Read)
                   '(("ApplyPatch" "Bash" "Eval" "Imenu" "Outbox" "Read" "Treesitter"
                      "XrefDefinitions" "XrefReferences") ("StopExecution" "WriteStdin") nil (executions) nil)))))

(provide 'test-niwa-tools-naming)
;;; test-niwa-tools-naming.el ends here
