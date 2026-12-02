;;; test-niwa-forge-gitlab.el --- GitLab proposal preflight tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise GitLab preflight at the HTTP response boundary.

;;; Code:

(require 'ert)
(require 'niwa-propose-checks)
(require 'url-http)
(require 'niwa-notice-actions)
(require 'niwa-propose-publisher-test-support
         (file-name-concat (file-name-directory load-file-name)
                           "niwa-propose-publisher-test-support.el"))

(defconst niwa-propose-gitlab-test--fixture
  (file-name-concat (file-name-directory load-file-name) "fixtures/propose-gitlab.py"))

(ert-deftest niwa-propose-gitlab-checks-account-evidence ()
  (let* ((niwa-forge-instances
          '(("lab" :kind gitlab :base-url "https://example.test/gitlab"
             :agent-id 42 :agent-login "bot" :auth-source-host "lab-test")))
         (niwa-propose-author-name "Owner")
         (niwa-propose-author-email "owner@example.test")
         (responses
          '(("/user" 200 "{\"id\":42,\"username\":\"bot\",\"state\":\"active\",\"locked\":false,\"external\":false,\"email\":\"primary@example.test\",\"commit_email\":\"private@noreply.example.test\",\"can_create_project\":true}")
            ("/personal_access_tokens/self" 200 "{\"id\":71,\"user_id\":42,\"active\":true,\"revoked\":false,\"scopes\":[\"api\"],\"expires_at\":\"2099-01-01\"}")
            ("/metadata" 200 "{\"enterprise\":false}")
            ("/projects/team%2Fproject" 200 "{\"id\":19,\"path_with_namespace\":\"team/project\",\"default_branch\":\"main\",\"archived\":false,\"forking_access_level\":\"enabled\",\"permissions\":{\"project_access\":null,\"group_access\":{\"access_level\":20}}}")
            ("/projects/19/members/all/42" 200 "{\"id\":42,\"access_level\":20}")
            ("/projects/19/repository/branches/main" 200 "{\"name\":\"main\",\"protected\":true,\"can_push\":false}")
            ("/projects/bot%2Fproject" 404 "{}")))
         (root (make-temp-file "niwa-gitlab-checks-" t))
         (auth-file (file-name-concat root "authinfo"))
         (auth-sources (list auth-file))
         (niwa-dispatcher-inbox-directory (file-name-concat root "inbox"))
         (niwa-dispatcher--expiry-reports nil)
         (process-environment (cons (concat "XDG_STATE_HOME=" (file-name-concat root "state"))
                                    (copy-sequence process-environment))))
    (unwind-protect
        (progn
          (write-region "machine lab-test login bot port https password fake-gitlab-token\n"
                        nil auth-file nil 'silent)
          (cl-letf (((symbol-function 'url-retrieve)
                     (lambda (url callback &rest _args)
                       (let ((prefix "https://example.test/gitlab/api/v4"))
                         (should (string-prefix-p prefix url))
                         (should (equal (cdr (assoc "PRIVATE-TOKEN" url-request-extra-headers))
                                        "fake-gitlab-token"))
                         (pcase-let ((`(,_path ,status ,json . ,_)
                                      (or (assoc (substring url (length prefix)) responses)
                                          (ert-fail url))))
                           (with-current-buffer (generate-new-buffer " *fake GitLab*")
                             (insert json)
                             (setq-local url-http-response-status status)
                             (setq-local url-http-end-of-headers (point-min))
                             (funcall callback nil)
                             (current-buffer)))))))
            (let ((result (niwa-propose-check "team/project" "lab")))
              (should (plist-get result :ok))
              (should (equal (plist-get result :destination) "bot/project"))
              (should (plist-get result :fork-needed)))
            (let ((baseline responses))
              (dolist (case
                       '(("/metadata" 200 "{\"enterprise\":true}" custom-role-evidence)
                         ("/user" 200 "{\"id\":42,\"username\":\"bot\",\"state\":\"active\",\"locked\":false,\"external\":false,\"is_admin\":true}" identity-evidence)
                         ("/projects/19/members/all/42" 200 "{\"id\":42,\"access_level\":30}" upstream-permissions)
                         ("/projects/19/members/all/42" 200 "{\"id\":42,\"access_level\":20,\"member_role\":{\"id\":5}}" upstream-permissions)
                         ("/projects/19/members/all/42" 200 "{\"id\":42}" upstream-permissions)
                         ("/projects/19/repository/branches/main" 200 "{\"name\":\"main\",\"protected\":true,\"can_push\":true}" branch-protection)
                         ("/projects/bot%2Fproject" 200 "{\"id\":43,\"path_with_namespace\":\"bot/project\",\"forked_from_project\":{\"id\":18}}" fork-parent)
                         ("/personal_access_tokens/self" 200 "{\"id\":71,\"user_id\":42,\"active\":true,\"revoked\":false,\"scopes\":[\"api\"],\"expires_at\":\"2000-01-01\"}" token-evidence)))
                (setq responses (cons case baseline))
                (let ((failure (niwa-propose-check "team/project" "lab")))
                  (should (eq (plist-get failure :reason) (nth 3 case)))
                  (should (stringp (plist-get failure :fix)))))
              (setq responses
                    (cons (list "/user" 200 (string-replace "private@noreply.example.test" "primary@example.test"
                                                            (nth 2 (assoc "/user" baseline)))) baseline))
              (should (eq (plist-get (niwa-propose-check "team/project" "lab") :reason) 'committer-email))
              (should (eq (plist-get (niwa-propose-check "team/project" "lab") :reason) 'committer-email))
              (let ((causes (mapcan (lambda (notice) (copy-sequence (plist-get notice :causes)))
                                    (niwa-notice-store-list niwa-dispatcher-inbox-directory))))
                (should (= 2 (length causes)))
                (should (seq-every-p (lambda (cause) (plist-get (plist-get cause :action) :host-only)) causes)))
              (let ((niwa-forge-instances
                     (list (cons "lab" (plist-put (copy-sequence (cdar niwa-forge-instances))
                                                   :agent-commit-email "primary@example.test")))))
                (should (equal (plist-get (niwa-propose-check "team/project" "lab") :committer-email)
                               "primary@example.test"))))))
      (delete-directory root t))))

(defun niwa-propose-gitlab-test--start (root capture address)
  "Start the fake forge in ROOT on ADDRESS, keeping output in CAPTURE."
  (let* ((server (make-process :name "niwa-fake-gitlab" :buffer capture :noquery t
                               :sentinel #'ignore :connection-type 'pipe
                               :command (list "python3" "-u" niwa-propose-gitlab-test--fixture root address)))
         (deadline (+ (float-time) 5)) endpoint)
    (while (and (process-live-p server) (< (float-time) deadline) (not endpoint))
      (accept-process-output server 0.1)
      (with-current-buffer capture
        (goto-char (point-min))
        (when (looking-at "\\([0-9]+\\)\n")
          (setq endpoint (format "https://%s:%s/gitlab" address (match-string 1))))))
    (unless endpoint (delete-process server) (ert-fail "GitLab fixture did not start"))
    (cons server endpoint)))

(defun niwa-propose-gitlab-test--publish (proposal)
  "Publish PROPOSAL and examine the actual Git push command."
  (let ((start (symbol-function 'make-process)) push)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (let ((command (plist-get args :command)))
                   (when (and (equal (car command) "git") (member "push" command))
                     (setq push command)))
                 (apply start args))))
      (let ((result (niwa-propose-publish proposal (plist-get proposal :digest) #'always)))
        (unless (eq 'published (plist-get result :status))
          (ert-fail (list (plist-get proposal :branch) (plist-get result :reason) (plist-get result :message))))
        (should (seq-some (lambda (arg) (string-prefix-p "--force-with-lease=" arg)) push))
        (should-not (seq-some (lambda (arg) (string-search "fake-gitlab-" arg)) push))
        (should-not (seq-some (lambda (arg) (string-search "Authorization" arg)) push))
        result))))

(ert-deftest niwa-propose-gitlab-publishes-using-a-scoped-local-ca ()
  (let* ((root (make-temp-file "niwa-gitlab-fixture-" t))
         (workspace (file-name-concat root "work"))
         (upstream (file-name-concat root "team/project.git"))
         (fork (file-name-concat root "bot/project.git"))
         (ca (file-name-concat root "ca.pem"))
         (auth (file-name-concat root "authinfo"))
         (auth-sources (list auth))
         (capture (generate-new-buffer " *fake GitLab server*"))
         (process-environment (cons (concat "XDG_STATE_HOME=" (file-name-concat root "state"))
                                    (copy-sequence process-environment)))
         (niwa-propose-broker-forges '("github"))
         (niwa-propose-author-name "An Owner")
         (niwa-propose-author-email "owner@example.test")
         (niwa-dispatcher-inbox-directory nil)
         (niwa-dispatcher--expiry-reports nil)
         server wrong-server base niwa-forge-instances endpoint wrong-endpoint)
    (unwind-protect
        (progn
          (make-directory workspace)
          (make-directory (file-name-directory upstream) t)
          (niwa-propose-publisher-test--git workspace "init" "-b" "main")
          (setq base (niwa-propose-publisher-test--commit workspace "Base" ".gitlab-ci.yml" "# old CI\n"))
          (niwa-propose-publisher-test--git root "clone" "--bare" workspace upstream)
          (niwa-propose-publisher-test--git upstream "config" "http.receivepack" "true")
          (niwa-propose-publisher-test--git upstream "update-ref" "refs/merge-requests/12/head" base)
          (let ((default-directory (file-name-as-directory root)))
            (with-temp-buffer
              (dolist (args '(("req" "-x509" "-newkey" "rsa:2048" "-days" "1" "-nodes"
                                "-subj" "/CN=Fake GitLab CA" "-out" "ca.pem" "-keyout" "ca.key"
                                "-addext" "basicConstraints=critical,CA:TRUE"
                                "-addext" "keyUsage=critical,keyCertSign")
                               ("req" "-new" "-newkey" "rsa:2048" "-nodes" "-subj" "/CN=127.0.0.1"
                                "-out" "server.csr" "-keyout" "server.key"
                                "-addext" "subjectAltName=IP:127.0.0.1")
                               ("x509" "-req" "-in" "server.csr" "-out" "server.pem" "-days" "1"
                                "-CA" "ca.pem" "-CAkey" "ca.key" "-copy_extensions" "copy")))
                (should (eq 0 (apply #'call-process "openssl" nil (list t nil) nil args))))))
          (with-file-modes #o600
            (niwa-propose-publisher-test--write
             auth (concat "machine fake-gitlab port https login bot password fake-gitlab-bot\n"
                          "machine fake-gitlab port https login owner password fake-gitlab-owner\n"
                          "machine fake-gitlab-read port https login owner password fake-gitlab-reader\n")))
          (pcase-let ((`(,process . ,url) (niwa-propose-gitlab-test--start root capture "127.0.0.1")))
            (setq server process endpoint url))
          (with-current-buffer capture (erase-buffer))
          (pcase-let ((`(,process . ,url) (niwa-propose-gitlab-test--start root capture "127.0.0.2")))
            (setq wrong-server process wrong-endpoint url))
          (setq niwa-forge-instances
                `(("lab" :kind gitlab :base-url ,endpoint :ca-bundle ,ca :agent-id 42 :agent-login "bot"
                   :auth-source-host "fake-gitlab" :owner-credential (:user "owner")
                   :read-credential (:host "fake-gitlab-read" :user "owner"))
                  ("sibling" :kind gitlab :base-url ,endpoint :agent-id 42 :agent-login "bot"
                   :auth-source-host "fake-gitlab")
                  ("wrong-host" :kind gitlab :base-url ,wrong-endpoint
                   :ca-bundle ,ca :agent-id 42 :agent-login "bot" :auth-source-host "fake-gitlab")))
          (let* ((binding (niwa-forge-instance-binding "lab"))
                 (input (list :key (list 'session workspace "abc") :binding binding :repository "team/project"
                              :checkout workspace :title "Reviewed title" :body "Reviewed body"))
                 (request-log (file-name-concat root "requests")))
            (should (plist-get (niwa-propose-check "team/project" "lab") :ok))
            (let ((previous (niwa-propose-publisher-test--read request-log)))
              (dolist (instance '("sibling" "wrong-host"))
                (should (eq (plist-get (niwa-propose-check "team/project" instance) :reason) 'identity-evidence))
                (let* ((niwa-forge-binding (niwa-forge-instance-binding instance))
                       (url (niwa-forge-git-url 'gitlab "team/project"))
                       (result (niwa-propose-publisher--git upstream (list "ls-remote" url)
                                                            "team/project" "fake-gitlab-reader")))
                  (should-not (eq 0 (car result)))))
              (should (equal previous (niwa-propose-publisher-test--read request-log))))
            (let ((gnutls-trustfiles (cons ca gnutls-trustfiles)))
              (should (plist-get (niwa-propose-check "team/project" "sibling") :ok)))
            (niwa-propose-publisher-test--git workspace "config" "url.file:///not-the-upstream.insteadOf" endpoint)
            (let ((source (niwa-propose-checkout-prepare workspace "lab:team/project/merge_requests/12"
                                                        "source" nil nil binding)))
              (should (equal (plist-get source :source-head) base))
              (should (equal (plist-get source :binding) binding)))
            (niwa-propose-publisher-test--commit workspace "Update CI" ".gitlab-ci.yml" "# new CI\n")
            (let ((proposal (niwa-propose-build input)))
              (should (eq (plist-get proposal :status) 'ready))
              (should-not (file-exists-p fork))
              (let* ((previous (niwa-propose-publisher-test--read request-log))
                     (niwa-forge-instances
                      (cons (cons "lab" (plist-put (copy-sequence (cdr (assoc "lab" niwa-forge-instances)))
                                                    :base-url (concat endpoint "-other")))
                            (assoc-delete-all "lab" (copy-sequence niwa-forge-instances))))
                     (result (niwa-propose-publish proposal (plist-get proposal :digest) #'always)))
                (should (eq (plist-get result :reason) 'forge-binding))
                (should (equal previous (niwa-propose-publisher-test--read request-log))))
              (let* ((result (niwa-propose-gitlab-test--publish proposal))
                     (url (plist-get result :url)))
                (should (equal url (concat endpoint "/team/project/-/merge_requests/1")))
                (should (equal url (niwa-notice-cause-change-request-url
                                    (list :action (list :change-request-url url)))))
                (should-not (niwa-notice-cause-change-request-url
                             (list :action (list :change-request-url (string-replace "/gitlab/" "/else/" url)))))
                (should (equal (plist-get proposal :commit)
                               (niwa-propose-publisher-test--git fork "rev-parse" "refs/heads/niwa/s/abc")))))
            (niwa-propose-publisher-test--commit workspace "Again" ".gitlab-ci.yml" "# newer CI\n")
            (let* ((proposal (niwa-propose-build (plist-put input :title "New title")))
                   (result (niwa-propose-gitlab-test--publish proposal)))
              (should (string-suffix-p "/merge_requests/1" (plist-get result :url))))
            (dolist (state '("closed" "merged"))
              (niwa-propose-publisher-test--write (file-name-concat root "mr-state") state)
              (should (eq (if (equal state "closed") 'closed-pr 'merged-pr)
                          (plist-get (niwa-propose-build input) :reason))))
            (niwa-propose-publisher-test--commit workspace "Successor" ".gitlab-ci.yml" "# successor CI\n")
            (let* ((proposal (niwa-propose-build input))
                   (result (niwa-propose-gitlab-test--publish proposal)))
              (should (equal "niwa/s/abc-2" (plist-get proposal :branch)))
              (should (string-suffix-p "/merge_requests/2" (plist-get result :url))))
            (let* ((lab (assoc "lab" niwa-forge-instances))
                   (niwa-forge-instances (list (cons "lab" (plist-put (copy-sequence (cdr lab)) :agent-login nil))))
                   (proposal (niwa-propose-build (append (list :key (list 'session workspace "owner") :allow-owner t) input)))
                   (result (niwa-propose-gitlab-test--publish proposal)))
              (should (string-suffix-p "/merge_requests/3" (plist-get result :url)))
              (should (equal (plist-get proposal :commit)
                             (niwa-propose-publisher-test--git upstream "rev-parse" "refs/heads/niwa/s/owner"))))
            (dolist (role '("bot" "owner-publish" "owner-read"))
              (should (assoc (cons binding role) niwa-dispatcher--expiry-reports)))
            (let ((seen (niwa-propose-publisher-test--read request-log)))
              (dolist (event '("git fetch upstream" "git push fork" "git push upstream"
                               "POST /projects/43/merge_requests" "PUT /projects/19/merge_requests/1"
                               "POST /projects/19/merge_requests"))
                (should (string-search event seen)))
              (should-not (string-search "fake-gitlab-" seen)))
            (dolist (file (directory-files-recursively root "\\(?:config\\|requests\\|\\.el\\)\\'"))
              (let ((contents (niwa-propose-publisher-test--read file)))
                (should-not (string-match-p "fake-gitlab-\\(?:bot\\|owner\\|reader\\)" contents))
                (should-not (string-search "Authorization: Basic" contents))))))
      (when (and server (process-live-p server)) (delete-process server))
      (when (and wrong-server (process-live-p wrong-server)) (delete-process wrong-server))
      (when-let* ((errors (with-current-buffer capture (buffer-string)))
                  ((string-match-p "Traceback" errors)))
        (message "GitLab fixture errors: %s" errors))
      (kill-buffer capture)
      (delete-directory root t))))

;;; test-niwa-forge-gitlab.el ends here
