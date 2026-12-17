;;; test-niwa-model-resource.el --- Configured model resource tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the same prepared addresses and file handlers as tool callers.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-execution-spool-test-support
         (file-name-concat (file-name-directory (or buffer-file-name load-file-name))
                           "niwa-execution-spool-test-support"))
(require 'gptel-openai)
(require 'niwa-acp)
(require 'niwa-auth)
(require 'niwa-claude-code)
(require 'niwa-claude-code-session)
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or buffer-file-name load-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-execution)
(require 'niwa-launch-policy)
(require 'niwa-models)
(require 'niwa-readiness)
(require 'niwa-view-markdown)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or buffer-file-name load-file-name))
                           "niwa-coordination-test-support"))

(defun niwa-model-resource-test--page (address &optional session &rest options)
  "Read ADDRESS for SESSION with OPTIONS."
  (plist-get (apply #'test-niwa-spool--tool session 'read address options) :result))

(niwa-deftest niwa-model-resource-execute ()
  ,test
  (test)
  :doc "follow opaque backend and model links to the registered selector"
  (let* ((gptel--known-backends nil)
         (model (make-symbol "family/mini:8b%2F#"))
         (backend (gptel-make-openai "Lab /\u03c0" :models (list model)))
         (catalog (niwa-model-resource-test--page "niwa://")))
    (should (string-match "niwa://models/" catalog))
    (let ((root (niwa-model-resource-test--page (match-string 0 catalog))))
      (should (string-match "niwa://models/Lab%20%2F%CF%80/" root))
      (should-not (string-search "mini" root))
      (let ((list (niwa-model-resource-test--page (match-string 0 root))))
        (should (string-match "niwa://models/Lab%20%2F%CF%80/family%2Fmini%3A8b%252F%23" list))
        (let ((page (niwa-model-resource-test--page (match-string 0 list))))
          (should (string-match "Selector: \\(Lab /\u03c0:family/mini:8b%2F#\\)" page))
          (should (equal (list :backend backend :model model)
                         (niwa-model-resolve-provider (match-string 1 page))))))))
  :doc "show declared capabilities, never fallback budgets, secrets or probes"
  (let ((gptel--known-backends nil)
        (niwa-model-context-limit 111111)
        (niwa-model-tiers '((private-tier)))
        effects)
    (gptel-make-openai
     "Lab" :host "private-host" :key (lambda () (push 'auth effects) "private-key")
     :models `((,(make-symbol "pro") :context-window 32.5 :description "private-name"
                :reasoning-effort (member low high) :capabilities (media tool-use)
                :mime-types ("image/png" "application/pdf") :request-params (:secret "private-param"))
               ,(make-symbol "tiny")))
    (let ((pro (niwa-model-resource-test--page "niwa://models/Lab/pro"))
          (tiny (niwa-model-resource-test--page "niwa://models/Lab/tiny")))
      (dolist (item '("Efforts: low, high" "Context: 32500 tokens" "Inputs: text, image/png, application/pdf"))
        (should (string-search item pro)))
      (dolist (item '("Efforts: unknown" "Context: unknown" "Inputs: text, media unknown"))
        (should (string-search item tiny)))
      (should-not (string-match-p "private-\\|111111" (concat pro tiny)))
      (should-not effects)))
  :doc "Claude startup evidence follows the owning session and exact configuration"
  (let* ((gptel--known-backends nil)
         (backend (niwa-claude-code-register))
         (address "niwa://models/Claude%20Code/sonnet"))
    (with-temp-buffer
      (let ((session (niwa-session--create :root-buffer (current-buffer))))
        (setq-local niwa--session session gptel-backend backend
                    gptel-model (car (gptel-backend-models backend)))
        (niwa-test--with-captured-diagnostics nil
          (niwa-readiness-record nil "private-path or private-key"))
        (with-temp-buffer
          (let ((other (niwa-session--create :root-buffer (current-buffer)))
                (page (niwa-model-resource-test--page address session)))
            (should (string-match-p "Readiness: last-attempt-failed (session startup, [0-9-]+T" page))
            (should-not (string-search "private-" page))
            (should (string-search "Readiness: unknown" (niwa-model-resource-test--page address other)))
            (should (string-search "Readiness: unknown" (niwa-model-resource-test--page address)))))
        (let ((info (list :backend backend :model gptel-model :niwa-acp-prompted t))
              (gptel-model (cadr (gptel-backend-models backend))))
          (should (equal "opus" (gptel--model-name gptel-model)))
          (niwa-readiness-record-turn info 'success nil)
          (should (string-search "Readiness: unknown"
                                 (niwa-model-resource-test--page "niwa://models/Claude%20Code/opus" session))))
        (niwa-readiness-record t)
        (should (string-search "Readiness: available (session startup," (niwa-model-resource-test--page address session)))
        (let ((niwa-claude-code-executable "changed"))
          (should (string-search "Readiness: unknown" (niwa-model-resource-test--page address session)))))))
  :doc "a recorded sign-in requirement is scoped to the login, not an outage"
  (let* ((gptel--known-backends nil)
         (backend (gptel-make-openai-oauth "Demo" :models '(example)))
         (niwa-auth--operations (make-hash-table :test #'equal))
         (niwa-auth-changed-hook nil)
         (gptel--openai-oauth-token-file "/synthetic/private-store")
         (address "niwa://models/Demo/example"))
    ;; An empty synthetic backend has nothing to renew and publishes required.
    (niwa-auth-refresh backend)
    (should (equal "required" (plist-get (niwa-auth-state backend) :status)))
    (let ((page (niwa-model-resource-test--page address)))
      (should (string-match-p "Readiness: unavailable (account login, [0-9-]+T.*sign-in required" page))
      (should-not (string-search "private-store" page)))
    (let ((gptel--openai-oauth-token-file "/other"))
      (should (string-search "Readiness: unknown" (niwa-model-resource-test--page address))))))

(niwa-deftest niwa-model-resource-search ()
  ,test
  (test)
  :doc "glob matches decoded backend and model names, returning only canonical links"
  (let ((gptel--known-backends nil))
    (gptel-make-openai "Lab /A" :models '(base family/mini:8b))
    (gptel-make-openai "Other" :models '(family/mini:8b))
    (cl-labels ((matches (path pattern)
                  (plist-get (test-niwa-spool--tool nil 'glob path :pattern pattern) :result)))
      (should (equal "niwa://models/Lab%20%2FA/\n" (matches "niwa://models/" "Lab *")))
      (should (equal "niwa://models/Lab%20%2FA/family%2Fmini%3A8b\n"
                     (matches "niwa://models/Lab%20%2fA" "family/*:8b")))
      (should-not (string-search "niwa://" (matches "niwa://models/Other/" "base")))
      (let ((many (gptel-make-openai "Large" :models (cl-loop for n below 110 collect (format "test%d" n)))))
        (should (= (length (gptel-backend-models many)) 110))
        (should (string-search "Results truncated (limit: 100)" (matches "niwa://models/Large/" "*"))))))
  :doc "grep matches only visible summaries, with a followable Read line"
  (let ((gptel--known-backends nil))
    (gptel-make-openai "Other" :models '(base))
    (gptel-make-openai "Lab /A" :host "secret-host"
      :models `((,(make-symbol "a/b") :context-window 42)))
    (cl-labels ((search (path pattern &rest args)
                  (plist-get (apply #'test-niwa-spool--tool nil 'grep path
                                    :pattern pattern args) :result)))
      (dolist (scope '("niwa://models/" "niwa://models/Lab%20%2FA/"))
        (let ((hit (search scope "42000 tokens" :output_mode "content")))
          (should (string-match "^\\(niwa://models/Lab%20%2FA/a%2Fb\\):1:\\(.+\\)" hit))
          (let ((address (match-string 1 hit)) (summary (match-string 2 hit)))
            (should (string-search summary (niwa-model-resource-test--page address nil :limit 1)))
            (should (string-search address (search scope "42000"))))))
      (should (string-search "No matches" (search "niwa://models/" "secret-host")))
      (dolist (filter '(:glob :type))
        (should-error (search "niwa://models/" "base" filter "model") :type 'niwa-resource-error))
      (should (string-search "No matches" (search "niwa://models/Lab%20%2FA/" "Other"))))))

(niwa-deftest niwa-model-resource-invalid-names
  (:doc "discovery and search never offer unopenable locators")
  (let ((gptel--known-backends nil))
    (gptel-make-openai ".." :models '(hidden))
    (gptel-make-openai "Lab" :models '(visible "bad\nname" "."))
    (should-not (string-search "../" (niwa-model-resource-test--page "niwa://models/")))
    (should (equal "niwa://models/Lab/visible\n"
                   (plist-get (test-niwa-spool--tool nil 'glob "niwa://models/Lab/" :pattern "*") :result)))
    (let ((hits (plist-get (test-niwa-spool--tool nil 'grep "niwa://models/" :pattern "Selector") :result)))
      (should (string-search "niwa://models/Lab/visible" hits))
      (should-not (string-match-p "hidden\\|bad\\|Lab/\\." hits)))))

(niwa-deftest niwa-model-resource-scope
  (:doc "exact search never widens to siblings, even after catalog changes")
  (let* ((gptel--known-backends nil)
         (address "niwa://models/Lab/base"))
    (should (string-search "No registered backends" (niwa-model-resource-test--page "niwa://models/")))
    (gptel-make-openai "Lab" :models '(base sibling))
    (dolist (bad '("niwa:///models" "niwa://models//" "niwa://models/Lab/*"
                   "niwa://models/%2e%2e" "niwa://models/Lab/base/" "niwa://models/Lab/a/b"))
      (should-error (niwa-model-resource-test--page bad) :type 'niwa-resource-error))
    (should-error (niwa-resource-prepare 'apply-patch address nil) :type 'niwa-resource-error)
    (should-error (test-niwa-spool--tool nil 'glob address :pattern "*") :type 'niwa-resource-error)
    (should (string-search "No matches" (plist-get (test-niwa-spool--tool nil 'grep address :pattern "sibling") :result)))
    (should (string-search address (plist-get (test-niwa-spool--tool nil 'grep address :pattern "base") :result)))
    (dolist (op '(read grep))
      (let ((attempt (niwa-resource-prepare op address nil))
            (gptel--known-backends (copy-tree gptel--known-backends)))
        (gptel-make-openai "Lab" :models '(sibling))
        (should-error (niwa-resource-execute attempt) :type 'niwa-resource-unavailable)
        (should-error (niwa-resource-execute attempt) :type 'niwa-resource-error)))))

(niwa-deftest niwa-model-resource-missing-roster
  (:doc "A missing caller buffer is not an observed empty roster")
  (let ((gptel--known-backends nil) (address "niwa://models/Lab/base") session)
    (gptel-make-openai "Lab" :models '(base))
    (with-temp-buffer
      (setq-local gptel-tools nil niwa--session (niwa-session--create))
      (setq session niwa--session)
      (should-not (niwa-session-root-buffer session))
      (should (string-search "agent-start restricted; schedule restricted; Delegate restricted"
                             (niwa-model-resource-test--page address session))))
    ;; The spool fixture would rebind this session as the current caller.
    (let ((attempt (niwa-resource-prepare 'read address (list :session session))))
      (should (string-search "Launch: unknown" (plist-get (niwa-resource-execute attempt) :result))))
    (should (string-search "Launch: no session" (niwa-model-resource-test--page address)))))

(niwa-deftest niwa-model-resource-launch
  (:doc "the caller sees tool and menu restrictions, not a launch authorization")
  (niwa-coordination-test--with-workspace
    (let ((address "niwa://models/co-test/co-main") effects)
      (should (string-search "Launch: no session" (niwa-model-resource-test--page address)))
      (with-current-buffer (niwa-coordination-chat workspace)
        (let ((niwa-launch-menu '((niwa-implement "co-test:co-main"))))
          (cl-labels ((call (success name &rest args)
                        (let (outcome)
                          (niwa-pipeline-run-tool-outcome
                           (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
                          (niwa-test--await 10 "Model tool did not settle" outcome)
                          (should (eq success (eq 'success (plist-get outcome :status))))
                          (plist-get outcome :result)))
                      (blocked (&rest _) (push 'probe effects) (error "Unexpected probe")))
            (cl-letf (((symbol-function 'niwa-launch-resolve) #'blocked)
                      ((symbol-function 'niwa-readiness-assert) #'blocked)
                      ((symbol-function 'niwa-readiness-check) #'blocked)
                      ((symbol-function 'niwa-auth-refresh) #'blocked)
                      ((symbol-function 'niwa-auth-codex-ready-p) #'blocked))
              (let ((page (call t "read" :file_path address)))
                (should (string-search "agent-start listed" page))
                (should (string-search "Delegate menu: listed" page))
                (should (string-search "not permission or quota" page))
                (should-not (string-search "CREDENTIAL" page)))
              (should (string-search "Delegate menu: excluded"
                                     (call t "read" :file_path "niwa://models/co-test/co-other")))
              (setf (niwa-session-plan-mode niwa--session) t)
              (should (string-search "Delegate restricted" (call t "read" :file_path address)))
              (should (string-search address (call t "grep" :path "niwa://models/" :pattern "Delegate restricted")))
              (should (string-search address (call t "glob" :path "niwa://models/co-test/" :pattern "*")))
              (call nil "read" :file_path "niwa://models/co-test/absent")
              (call nil "apply-patch" :patch (concat "*** Begin Patch\n*** Delete File: " address "\n*** End Patch"))
              (should-not effects)
              (should-not payloads))))))))

(niwa-deftest niwa-model-resource-link
  (:doc "a rendered grep citation opens the exact live model, not a local file")
  (let ((gptel--known-backends nil) page)
    (gptel-make-openai "Lab" :models '(a/b:8b))
    (unwind-protect
        (with-temp-buffer
          (insert (plist-get (test-niwa-spool--tool nil 'grep "niwa://models/"
                                                   :pattern "Selector" :output_mode "content") :result))
          (niwa-view--linkify-resource-addresses-in-range (point-min) (point-max))
          (cl-letf (((symbol-function 'display-buffer) (lambda (buffer &rest _) (setq page buffer))))
            (button-activate (button-at (point-min))))
          (with-current-buffer page
            (should-not buffer-file-name)
            (should (string-search "Selector: Lab:a/b:8b" (buffer-string)))))
      (when (buffer-live-p page) (kill-buffer page)))))

(niwa-deftest niwa-model-resource-cancel
  (:doc "cancelling catalog grep removes its snapshot and ignores late completion")
  (with-temp-buffer
    (niwa-tools-register)
    (let ((gptel--known-backends nil) (count 0) directory deliver results cancel)
      (gptel-make-openai "Lab" :models '(base))
      (cl-letf (((symbol-function 'niwa-execution-start-helper)
                 (lambda (callback _name _command _read _write &rest options)
                   (setq deliver callback directory default-directory)
                   (lambda ()
                     (cl-incf count)
                     (funcall (plist-get options :teardown-callback))))))
        (setq cancel (niwa-pipeline-run-tool-outcome
                      (niwa-tool-ensure "grep") (lambda (value) (push value results))
                      '(:path "niwa://models/" :pattern "base"))))
      (should (file-exists-p (file-name-concat directory "model/1")))
      (funcall cancel)
      (funcall cancel)
      (should (= count 1))
      (should-not (file-exists-p directory))
      (funcall deliver '(:exit-code 1 :output ""))
      (should (equal (mapcar (lambda (row) (plist-get row :reason)) results) '(cancelled))))))

(niwa-deftest niwa-model-resource-helper-cleanup
  (:doc "Real model grep releases its snapshot and helper scratch after cancellation")
  (with-temp-buffer
    (niwa-tools-register)
    (let* ((gptel--known-backends nil)
           (root (make-temp-file "niwa-model-test-" t))
           (temporary-file-directory (file-name-as-directory root)) results)
      (unwind-protect
          (progn
            (gptel-make-openai "Lab" :models '(base))
            (let ((cancel (niwa-pipeline-run-tool-outcome
                           (niwa-tool-ensure "grep") (lambda (value) (push value results))
                           '(:path "niwa://models/" :pattern "base"))))
              (should (seq-some (lambda (path) (string-suffix-p "/model/1" path))
                                (directory-files-recursively root "\\`1\\'")))
              (should (directory-files root nil "^niwa-helper-"))
              (funcall cancel)
              (niwa-test--await 10 "Model search did not settle and clean up"
                (and results (not (directory-files root nil "^niwa-"))))
              (should (equal (mapcar (lambda (row) (plist-get row :reason)) results) '(cancelled)))))
        (delete-directory root t)))))

(niwa-deftest niwa-model-resource-unrepresentable
  (:doc "never recommend a selector that names a different backend")
  (let ((gptel--known-backends nil))
    (gptel-make-openai "Lab" :models '(a:mini))
    (gptel-make-openai "Lab:a" :models '(mini))
    (let ((page (niwa-model-resource-test--page "niwa://models/Lab%3Aa/mini")))
      (should (string-search "Selector: unavailable" page))
      (should (string-search "Backend: Lab:a" page))
      (should-not (string-search "Lab:a:mini" page)))))

(niwa-deftest niwa-model-resource-late-check
  (:doc "a late explicit check does not mark a changed runtime ready")
  (let* ((gptel--known-backends nil)
         (backend (niwa-claude-code-register))
         ready)
    (with-temp-buffer
      (let ((session (niwa-session--create :root-buffer (current-buffer))))
        (setq-local niwa--session session gptel-backend backend
                    gptel-model (car (gptel-backend-models backend)))
        (cl-letf (((symbol-function 'niwa-claude-code-launch) #'ignore)
                  ((symbol-function 'niwa-acp-open)
                   (lambda (_launch callback _failed) (setq ready callback) 'synthetic))
                  ((symbol-function 'niwa-acp-close) #'ignore))
          (niwa-readiness-check)
          (let ((niwa-claude-code-executable "changed"))
            (funcall ready 'synthetic)
            (should (string-search "Readiness: unknown"
                                   (niwa-model-resource-test--page "niwa://models/Claude%20Code/sonnet" session)))))))))

(niwa-deftest niwa-model-resource-late-turn (:quiet t)
  (niwa-engine-test--with-claude-session :file-workspace t
    (niwa-request-end)
    (setq-local gptel-system-prompt "Test startup" gptel-tools nil)
    (let ((niwa-journal-enabled nil) started)
      (cl-letf (((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch (lambda (&rest _) (setq started t) nil))))
        (let ((owner (niwa--submit-generated-turn "Test startup")))
          (niwa-test--await 5 "Fixture never started" started)
          (should (niwa-turn-busy-p buffer))
          (let ((niwa-claude-code-executable "changed"))
            (niwa-test--await 5 "Fixture did not settle" (not (niwa-turn-busy-p buffer)))
            (should (plist-get (niwa-engine-info owner) :niwa-acp-prompted))
            (should (string-search "Readiness: unknown"
                                   (niwa-model-resource-test--page "niwa://models/Claude%20Code/sonnet" session)))))))))

(provide 'test-niwa-model-resource)
;;; test-niwa-model-resource.el ends here
