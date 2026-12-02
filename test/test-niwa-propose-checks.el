;;; test-niwa-propose-checks.el --- GitHub proposal readiness tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the host preflight with a fake GitHub HTTP API.

;;; Code:

(require 'auth-source)
(require 'niwa-execution)
(require 'niwa-sandbox)
(require 'niwa-structs)
(require 'url-http)
(require 'niwa-propose-checks)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(defconst niwa-propose-test--token "ghp_test_canary_not_a_real_secret")
(defconst niwa-propose-test--upstream
  "{\"id\":19,\"full_name\":\"Owner/Project\",\"name\":\"Project\",\"private\":false,\"owner\":{\"type\":\"User\"},\"default_branch\":\"main\",\"permissions\":{\"pull\":true,\"push\":false,\"admin\":false}}")
(defconst niwa-propose-test--fork
  "{\"id\":43,\"full_name\":\"Agent/Project\",\"fork\":true,\"owner\":{\"id\":42,\"login\":\"Agent\"},\"parent\":{\"id\":19,\"full_name\":\"Owner/Project\"},\"permissions\":{\"push\":true}}")

(defconst niwa-propose-test--org
  (string-replace "\"private\":false,\"owner\":{\"type\":\"User\"}"
                  "\"private\":true,\"allow_forking\":true,\"owner\":{\"type\":\"Organization\"}"
                  niwa-propose-test--upstream))

(defmacro niwa-propose-test--with-github (overrides &rest body)
  "Evaluate BODY with fake HTTP response OVERRIDES keyed by request path."
  (declare (indent 1))
  `(let* ((default-directory (file-name-as-directory (make-temp-file "niwa-propose-" t)))
          (auth-file (file-name-concat default-directory ".authinfo"))
          (auth-sources (list auth-file))
          (niwa-forge-instances '(("github" :agent-login "agent")))
          (niwa-propose-author-name "An Owner")
          (niwa-propose-author-email "123+owner@users.noreply.github.com")
          (responses (append ,overrides
                             `(("/user" 200 "{\"login\":\"Agent\",\"id\":42}")
                               ("/repos/owner/project" 200 ,niwa-propose-test--upstream)
                               ("/repos/Agent/Project" 200 ,niwa-propose-test--fork)))))
     (unwind-protect
         (progn
           (write-region (format "machine api.github.com login agent port https password %s\n"
                                 niwa-propose-test--token)
                         nil auth-file nil 'silent)
           (set-file-modes auth-file #o600)
           (cl-letf (((symbol-function 'url-retrieve-synchronously)
                      (lambda (url silent no-cookies timeout)
                        (should (and silent no-cookies timeout))
                        (should (equal url-request-method "GET"))
                        (should (= url-max-redirections 0))
                        (should (equal (cdr (assoc "Authorization" url-request-extra-headers))
                                       (concat "Bearer " niwa-propose-test--token)))
                        (should (string-prefix-p "https://api.github.com/" url))
                        (pcase-let ((`(,_path ,code ,json . ,headers)
                                     (or (assoc (substring url (length "https://api.github.com"))
                                                responses)
                                         (ert-fail (list "Unexpected GitHub request" url)))))
                          (when code
                            (with-current-buffer (generate-new-buffer " *Fake GitHub HTTP*")
                              (insert (format "HTTP/1.1 %d\n%s\n\n%s" code
                                              (or (car headers) "X-OAuth-Scopes: public_repo, workflow")
                                              json))
                              (setq-local url-http-response-status code)
                              (goto-char (point-min))
                              (search-forward "\n\n")
                              (setq-local url-http-end-of-headers (point-marker))
                              (current-buffer)))))))
             ,@body))
       (delete-directory default-directory t))))

(niwa-deftest niwa-propose-check nil
  ,test
  (test)
  :doc "returns the verified destination and identities but not the token"
  (niwa-propose-test--with-github nil
    (let ((result (niwa-propose-check "owner/project")))
      (should (equal result
                     '(:ok t :message "Propose available" :repository "Owner/Project"
                       :repository-id 19 :default-branch "main" :account "Agent" :account-id 42
                       :owner-p nil :author-name "An Owner" :author-email "123+owner@users.noreply.github.com"
                       :committer-name "Agent" :committer-email "42+Agent@users.noreply.github.com"
                       :destination "Agent/Project")))))
  :doc "accepts a missing fork without creating it"
  (niwa-propose-test--with-github '(("/repos/Agent/Project" 404 "not found"))
    (let ((result (niwa-propose-check "owner/project")))
      (should (plist-get result :ok))
      (should (equal "Agent/Project" (plist-get result :destination)))
      (should (plist-get result :fork-needed))))
  :doc "requires an owner credential decision even for a forkable private organization repository"
  (niwa-propose-test--with-github
      `(("/user" 200 "{\"login\":\"Agent\",\"id\":42}" "X-OAuth-Scopes: repo")
        ("/repos/owner/project" 200 ,niwa-propose-test--org))
    (let ((result (niwa-propose-check "owner/project")))
      (should (eq (plist-get result :reason) 'private-scope))
      (should (string-search "report-only" (plist-get result :fix)))))
  :doc "names the failed evidence and provides a setup action without exposing the token"
  (dolist (case `((wrong-token-owner ("/user" 200 "{\"login\":\"Owner\",\"id\":19}"))
                  (token-rejected ("/user" 401 "expired"))
                  (token-scope ("/user" 200 "{\"login\":\"Agent\",\"id\":42}"
                                "X-OAuth-Scopes: public_repo"))
                  (token-scope ("/user" 200 "{\"login\":\"Agent\",\"id\":42}"
                                "X-OAuth-Scopes: read:user"))
                  (token-scope ("/user" 200 "{\"login\":\"Agent\",\"id\":42}"
                                "X-OAuth-Scopes: repo, public_repo, workflow"))
                  (identity-unavailable ("/user" nil nil))
                  (upstream-unavailable ("/repos/owner/project" 301 "redirect"))
                  (upstream-permissions ("/repos/owner/project" 200
                                         ,(string-replace ",\"push\":false" "" niwa-propose-test--upstream)))
                  (upstream-permissions ("/repos/owner/project" 200
                                         ,(string-replace "\"admin\":false" "\"admin\":true" niwa-propose-test--upstream)))
                  (fork-policy ("/repos/owner/project" 200
                                ,(string-replace "\"private\":false" "\"private\":true" niwa-propose-test--upstream)))
                  (fork-policy ("/repos/owner/project" 200
                                ,(string-replace "\"allow_forking\":true" "\"allow_forking\":false" niwa-propose-test--org)))
                  (fork-policy ("/repos/owner/project" 200
                                ,(string-replace "\"allow_forking\":true," "" niwa-propose-test--org)))
                  (pr-policy ("/repos/owner/project" 200
                              ,(concat "{\"pull_request_creation_policy\":\"collaborators_only\","
                                       (substring niwa-propose-test--upstream 1))))
                  (fork-parent ("/repos/Agent/Project" 200
                                ,(string-replace "\"id\":19" "\"id\":30" niwa-propose-test--fork)))
                  (fork-permissions ("/repos/Agent/Project" 200
                                     ,(string-replace "\"push\":true" "\"push\":false" niwa-propose-test--fork)))))
    (niwa-propose-test--with-github (cdr case)
      (let ((result (niwa-propose-check "owner/project")))
        (should (eq (plist-get result :reason) (car case)))
        (should (stringp (plist-get result :message)))
        (should (stringp (plist-get result :fix)))
        (should-not (string-search niwa-propose-test--token (prin1-to-string result))))))
  :doc "refuses missing host setup before making authenticated requests"
  (niwa-propose-test--with-github '(("/user" 500 "not expected"))
    (should (eq (plist-get (niwa-propose-check "//other.example/project") :reason) 'repository))
    (let ((niwa-forge-instances nil))
      (should (eq (plist-get (niwa-propose-check "owner/project") :reason) 'agent-login)))
    (let ((niwa-propose-author-email nil))
      (should (eq (plist-get (niwa-propose-check "owner/project") :reason) 'author-identity)))
    (let ((niwa-forge-instances '(("github" :agent-login "agent" :auth-source-host "other-entry"))))
      (should (eq (plist-get (niwa-propose-check "owner/project") :reason) 'agent-token)))))

(niwa-deftest niwa-propose-check-workspace nil
  ,test
  (test)
  :doc "does not infer an upstream from a checkout's origin"
  (niwa-propose-test--with-github nil
    (should (zerop (call-process "git" nil nil nil "init" "-q")))
    (should (zerop (call-process "git" nil nil nil "remote" "add" "origin"
                                "https://github.com/owner/project.git")))
    (let ((niwa-propose-workspace-repositories nil))
      (should (equal (niwa-propose-check-workspace default-directory)
                     '(:reason workspace-repository
                       :message "This workspace has no configured proposal upstream."
                       :fix "Set its (INSTANCE . PROJECT-PATH) in niwa-propose-workspace-repositories."))))
    (let ((niwa-propose-workspace-repositories
           (list (cons (directory-file-name default-directory) '("github" . "owner/project")))))
      (should (plist-get (niwa-propose-check-workspace default-directory) :ok)))))

(niwa-deftest niwa-propose-with-checked-account nil
  ,test
  (test)
  :doc "does not lend the credential after GitHub reports a gained write right"
  (let ((upstream (string-replace "\"push\":false" "\"push\":true"
                                  niwa-propose-test--upstream)))
    (niwa-propose-test--with-github `(("/repos/owner/project" 200 ,upstream))
      (should (eq (plist-get
                   (niwa-propose-with-checked-account
                    "owner/project" (lambda (&rest _) (ert-fail "called on refusal")))
                   :reason)
                  'upstream-permissions)))))

(niwa-deftest niwa-propose-git-environment
    (:before-each
     (let ((probe (niwa-sandbox-read-restriction-probe)))
       (unless (plist-get probe :available) (ert-skip (plist-get probe :reason)))))
  ,test
  (test)
  :doc "scopes the header to the fork and disables configured credential helpers"
  (niwa-propose-test--with-github nil
    (should (zerop (call-process "git" nil nil nil "init" "-q")))
    (should (zerop (call-process "git" nil nil nil "config" "credential.helper"
                                "!f() { echo username=helper; echo password=helper; }; f")))
    (let ((process-environment (niwa-propose-git-environment "Agent/Project" niwa-propose-test--token)))
      (with-temp-buffer
        (should (zerop (call-process "git" nil t nil "config" "--get-urlmatch" "http.extraHeader"
                                    "https://github.com/Agent/Project.git")))
        (should (equal (buffer-string) (concat "Authorization: Bearer " niwa-propose-test--token "\n")))
        (erase-buffer)
        (should (zerop (call-process "git" nil t nil "config" "--get-urlmatch" "http.extraHeader"
                                    "https://github.com/Owner/Project.git")))
        (should (equal (buffer-string) "\n"))
        (erase-buffer)
        (insert "url=https://github.com/Agent/Project.git\n\n")
        (should-not (zerop (call-process-region (point-min) (point-max) "git" t '(t nil) nil
                                                "credential" "fill")))
        (should (equal (buffer-string) "")))))
  :doc "hides the token from argv, the checkout, and a concurrent restricted run"
  (niwa-propose-test--with-github nil
    (let* ((workspace (niwa-workspace--create :root default-directory))
           (session (niwa-session--create :workspace workspace :source-text-p t))
           (niwa-sandbox-mode 'required)
           (process-environment (cons "GIT_TRACE_CURL=1" process-environment))
           child)
      (unwind-protect
          (niwa-propose-with-checked-account
           "owner/project"
           (lambda (result token)
             (let* ((environment (niwa-propose-git-environment (plist-get result :destination) token))
                    (pid (let ((process-environment environment))
                           (setq child
                                 (make-process :name "proposal-git-test" :buffer nil :noquery t
                                               :sentinel #'ignore :connection-type 'pipe
                                               :command '("git" "-c" "alias.wait=!sleep 30" "wait")))
                           (number-to-string (process-id child))))
                    (proc (file-name-concat "/proc" pid))
                    (deadline (+ (float-time) 5)))
               (should-not (member "GIT_TRACE_CURL=1" environment))
               (with-temp-buffer
                 (while (and (process-live-p child) (< (float-time) deadline)
                             (not (string-search token (buffer-string))))
                   (erase-buffer)
                   (insert-file-contents-literally (file-name-concat proc "environ"))
                   (unless (string-search token (buffer-string))
                     (accept-process-output child 0.02)))
                 (should (string-search (concat "Authorization: Bearer " token) (buffer-string)))
                 (erase-buffer)
                 (insert-file-contents-literally (file-name-concat proc "cmdline"))
                 (should-not (string-search token (buffer-string))))
               (let ((run (niwa-execution-run-one-shot
                           :session session :name "proposal-sandbox-test" :timeout 5
                           :workdir default-directory :writable-roots (list default-directory)
                           :command
                           (list "bash" "-c"
                                 (concat "test ! -r \"$1\" || exit 1; "
                                         "test ! -e \"$2\" || exit 2; "
                                         "if grep -asqF 'Authorization: Bearer ghp_' "
                                         "/proc/[0-9]*/environ; then exit 3; fi")
                                 "proposal-test" auth-file proc))))
                 (should (eq (plist-get (plist-get run :sandbox-facts) :sandbox) 'bubblewrap))
                 (should (eq (plist-get run :exit-code) 0))
                 (should (process-live-p child))))))
        (when (process-live-p child) (delete-process child))))))

(provide 'test-niwa-propose-checks)
;;; test-niwa-propose-checks.el ends here
