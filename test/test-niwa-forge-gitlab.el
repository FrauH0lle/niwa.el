;;; test-niwa-forge-gitlab.el --- GitLab proposal preflight tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise GitLab preflight at the HTTP response boundary.

;;; Code:

(require 'ert)
(require 'niwa-forge-gitlab)
(require 'niwa-propose-checks)
(require 'niwa-propose-publisher)
(require 'niwa-propose-review)
(require 'url-http)
(require 'niwa-notice-actions)
(require 'niwa-propose-publisher-test-support
         (file-name-concat (file-name-directory load-file-name)
                           "niwa-propose-publisher-test-support.el"))

(defconst niwa-propose-gitlab-test--fixture
  (file-name-concat (file-name-directory load-file-name) "fixtures/propose-gitlab.py"))

(defconst niwa-propose-gitlab-test--gateway
  (expand-file-name "../gateway/" (file-name-directory load-file-name)))

(ert-deftest niwa-propose-gitlab-review-discloses-ci-changes ()
  (let ((repo (make-temp-file "niwa-gitlab-review-" t))
        (warning "Warning: GitLab CI configuration changes.")
        (unknown "The project's configured CI path is unknown.")
        (fork "A project member can run a fork pipeline in the parent project with its resources."))
    (unwind-protect
        (progn
          (niwa-propose-publisher-test--git repo "init" "-b" "main")
          (niwa-propose-publisher-test--commit repo "Default CI" ".gitlab-ci.yml" "# default\n")
          (make-directory (file-name-concat repo "ci"))
          (let* ((base (niwa-propose-publisher-test--commit repo "Custom CI" "ci/custom.yml" "# custom\n"))
                 (meta (list :binding '("lab" "gitlab" "https://lab.example.test") :ci-path nil))
                 (proposal (list :git-dir (file-name-concat repo ".git") :base-tip base
                                 :start base :comparison base :metadata meta :title "Change CI" :body "Review")))
            (cl-labels ((body ()
                          (let* ((tip (niwa-propose-publisher-test--git repo "rev-parse" "HEAD"))
                                 (review (niwa-propose-review
                                          (append proposal (list :checkout-tip tip :commit tip)))))
                            (should-not (plist-get review :blocked))
                            (plist-get review :body))))
              (niwa-propose-publisher-test--git repo "mv" "ci/custom.yml" "ci/renamed.yml")
              (niwa-propose-publisher-test--git repo "-c" "user.name=Owner" "-c" "user.email=owner@example.test"
                                                "commit" "-m" "Rename custom CI")
              (let ((text (body)))
                (should (string-search unknown text))
                (should (string-search fork text))
                (should-not (string-search warning text)))
              (setf (plist-get meta :ci-path) "ci/custom.yml")
              (let ((text (body)))
                (should (string-search warning text))
                (should-not (string-search unknown text)))
              (setf (plist-get meta :ci-path) nil)
              (niwa-propose-publisher-test--git repo "rm" ".gitlab-ci.yml")
              (niwa-propose-publisher-test--git repo "-c" "user.name=Owner" "-c" "user.email=owner@example.test"
                                                "commit" "-m" "Remove default CI")
              (should (string-search warning (body))))))
      (delete-directory repo t))))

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

(ert-deftest niwa-forge-gitlab-reconnects-a-stranded-tls-connection ()
  "Emacs can verify TLS yet never report the connection open, so nothing is sent."
  (let* ((niwa-forge-instances '(("lab" :kind gitlab :base-url "https://example.test/gitlab"
                                  :agent-id 42 :agent-login "bot" :auth-source-host "lab-test")))
         (niwa-forge-binding (niwa-forge-instance-binding "lab"))
         (stranded (make-pipe-process :name "niwa-stranded-tls" :noquery t))
         (status (symbol-function 'process-status))
         (start (float-time))
         attempts)
    (unwind-protect
        (cl-letf (((symbol-function 'process-status)
                   (lambda (process) (if (eq process stranded) 'connect (funcall status process))))
                  ((symbol-function 'gnutls-peer-status)
                   (lambda (process) (and (eq process stranded) '(:certificates (verified)))))
                  ((symbol-function 'url-retrieve)
                   (lambda (_url callback &rest _)
                     (with-current-buffer (car (push (generate-new-buffer " *fake GitLab*") attempts))
                       (if (cdr attempts)
                           (let ((buffer (current-buffer)))
                             (insert "{\"id\":42}")
                             (setq-local url-http-response-status 200)
                             (setq-local url-http-end-of-headers (point-min))
                             ;; Like url-http, answer later, not inside `url-retrieve'.
                             (run-at-time 0 nil (lambda ()
                                                  (with-current-buffer buffer (funcall callback nil)))))
                         (set-process-buffer stranded (current-buffer))
                         ;; Like url-http, the abandoned attempt reports its deletion.
                         (set-process-sentinel stranded (lambda (process _)
                                                          (with-current-buffer (process-buffer process)
                                                            (funcall callback nil)))))
                       (current-buffer)))))
          (should (equal 42 (gethash "id" (cadr (niwa-forge-gitlab--request "GET" "/user" "token")))))
          (should (< (- (float-time) start) 5))
          (should (= 2 (length attempts)))
          (should-not (memq stranded (process-list)))
          (should-not (seq-some #'buffer-live-p attempts)))
      (delete-process stranded)
      (mapc #'kill-buffer (seq-filter #'buffer-live-p attempts)))))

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
              (should (eq (if (equal state "closed") 'closed-change-request 'merged-change-request)
                          (plist-get (niwa-propose-build input) :reason))))
            (niwa-propose-publisher-test--commit workspace "Successor" ".gitlab-ci.yml" "# successor CI\n")
            (let* ((proposal (niwa-propose-build input))
                   (result (niwa-propose-gitlab-test--publish proposal)))
              (should (equal "niwa/s/abc-2" (plist-get proposal :branch)))
              (should (string-suffix-p "/merge_requests/2" (plist-get result :url))))
            (let* ((lab (assoc "lab" niwa-forge-instances))
                   (niwa-forge-instances (list (cons "lab" (plist-put (copy-sequence (cdr lab)) :agent-login nil))))
                   (niwa-propose-workspace-repositories (list (cons workspace '("lab" . "team/project"))))
                   (key (list 'session workspace "owner"))
                   (proposal (niwa-propose-build (append (list :key key :allow-owner t) input)))
                   (git (symbol-function 'niwa-propose-publisher--git))
                   scheduled recovered)
              (niwa-propose-publisher-test--write (file-name-concat root "owner-level") "20")
              (should (eq 'owner-permissions
                          (plist-get (niwa-propose-build (append (list :key key :allow-owner t) input)) :reason)))
              (delete-file (file-name-concat root "owner-level"))
              (cl-letf (((symbol-function 'run-with-idle-timer)
                         (lambda (_secs _repeat function &rest _) (push function scheduled)))
                        ((symbol-function 'run-at-time) #'ignore))
                (niwa-dispatcher-start)
                (niwa-dispatcher-stop))
              (should (memq #'niwa-propose-reconcile-startup scheduled))
              ;; The session ends after the approved push lands and before its merge request.
              (cl-letf (((symbol-function 'niwa-propose-publisher--git)
                         (lambda (directory args &rest others)
                           (let ((result (apply git directory args others)))
                             (if (and (equal (car args) "push") (eq (car result) 0))
                                 (throw 'fixture-crash 'push)
                               result)))))
                (should (eq 'push (catch 'fixture-crash
                                    (niwa-propose-publish proposal (plist-get proposal :digest) #'always)))))
              (let ((niwa-propose-recovery-functions
                     (list (lambda (recovered-key result)
                             (when (equal recovered-key key) (setq recovered result))))))
                (niwa-propose-reconcile-startup))
              (should (string-suffix-p "/merge_requests/3" (plist-get recovered :url)))
              (should (equal (plist-get proposal :commit)
                             (niwa-propose-publisher-test--git upstream "rev-parse" "refs/heads/niwa/s/owner")))
              (should (equal "An Owner <owner@example.test> | An Owner <owner@example.test>"
                             (niwa-propose-publisher-test--git upstream "log" "-1" "--format=%an <%ae> | %cn <%ce>"
                                                              "refs/heads/niwa/s/owner"))))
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

(defun niwa-propose-gitlab-test--certificates (root)
  "Write a fake CA and a server certificate for 127.0.0.1 and 127.0.0.2 in ROOT."
  (let ((default-directory (file-name-as-directory root)))
    (with-temp-buffer
      (dolist (args '(("req" "-x509" "-newkey" "rsa:2048" "-days" "1" "-nodes"
                        "-subj" "/CN=Fake GitLab CA" "-out" "ca.pem" "-keyout" "ca.key"
                        "-addext" "basicConstraints=critical,CA:TRUE"
                        "-addext" "keyUsage=critical,keyCertSign")
                       ("req" "-new" "-newkey" "rsa:2048" "-nodes" "-subj" "/CN=127.0.0.1"
                        "-out" "server.csr" "-keyout" "server.key"
                        "-addext" "subjectAltName=IP:127.0.0.1,IP:127.0.0.2")
                       ("x509" "-req" "-in" "server.csr" "-out" "server.pem" "-days" "1"
                        "-CA" "ca.pem" "-CAkey" "ca.key" "-copy_extensions" "copy")))
        (should (eq 0 (apply #'call-process "openssl" nil (list t nil) nil args)))))))

(defun niwa-propose-gitlab-test--start-broker (root instances)
  "Start the gateway under ROOT with GitLab INSTANCES, each (NAME URL BOT-TOKEN)."
  (let* ((binary (file-name-concat root "gateway"))
         (config (file-name-concat root "gateway-config.json"))
         (inbox (file-name-concat root "inbox"))
         (credentials (file-name-concat root "credentials"))
         (key (file-name-concat credentials "model"))
         (default-directory niwa-propose-gitlab-test--gateway)
         sources forge)
    (with-temp-buffer
      (unless (eq 0 (call-process "go" nil (list t t) nil "build" "-modcacherw" "-o" binary "."))
        (ert-fail (buffer-string))))
    (dolist (directory (list (file-name-concat root "model") (file-name-concat root "forge") credentials))
      (make-directory directory))
    (with-file-modes #o600
      (write-region "fake-model-key" nil key nil 'silent)
      (pcase-dolist (`(,name ,url ,token) instances)
        (let ((poll (file-name-concat credentials (concat name "-poll")))
              (bot (file-name-concat credentials (concat name "-bot"))))
          (write-region (concat "fake-poll-" name) nil poll nil 'silent)
          (write-region token nil bot nil 'silent)
          (push `(:name ,name :kind "gitlab" :base_url ,url :ca_bundle ,(file-name-concat root "ca.pem")
                  :token_file ,poll :repositories ["team/project"])
                sources)
          (push (cons (intern name)
                      `(:token_file ,bot
                        :repositories ((team/project . (:fork "bot/project" :agent_id 42 :base "main"
                                                        :branches ["niwa/s/*"]
                                                        :operations ["push" "pr_open" "pr_update"])))))
                forge))))
    (write-region
     (json-serialize
      `(:inbox ,inbox :poll_interval "1s" :sources ,(vconcat (nreverse sources))
        :broker (:socket ,(file-name-concat root "model/m.sock") :isolation "container"
                 :model_key_file ,key :max_run_tokens 50000 :host_cap_tokens 500000
                 :test_upstream "http://127.0.0.1:9"
                 :forge (:socket ,(file-name-concat root "forge/f.sock") :test_upstream "http://127.0.0.1:9"
                         :instances ,forge))))
     nil config nil 'silent)
    (let ((process (make-process :name "niwa-gitlab-test-broker" :buffer (generate-new-buffer " *gitlab-broker*")
                                 :command (list binary "-config" config "-test-mode")
                                 :noquery t :sentinel #'ignore))
          (deadline (+ (float-time) 10)))
      (while (and (process-live-p process) (not (file-exists-p (file-name-concat inbox "gateway.json")))
                  (< (float-time) deadline))
        (accept-process-output process 0.1))
      (unless (file-exists-p (file-name-concat inbox "gateway.json"))
        (when (process-live-p process) (delete-process process))
        (ert-fail (with-current-buffer (process-buffer process) (buffer-string))))
      process)))

(ert-deftest niwa-propose-gitlab-publishes-through-the-broker ()
  (skip-unless (and (executable-find "go") (executable-find "curl") (executable-find "openssl")))
  (let* ((root (make-temp-file "niwa-gitlab-broker-" t))
         (sibling-root (file-name-concat root "sibling"))
         (workspace (file-name-concat root "work"))
         (upstream (file-name-concat root "team/project.git"))
         (fork (file-name-concat root "bot/project.git"))
         (auth (file-name-concat root "authinfo"))
         (auth-sources (list auth))
         (capture (generate-new-buffer " *fake GitLab lab*"))
         (sibling-capture (generate-new-buffer " *fake GitLab sibling*"))
         (process-environment (cons (concat "XDG_STATE_HOME=" (file-name-concat root "state"))
                                    (copy-sequence process-environment)))
         (niwa-propose-broker-forges '("lab" "sibling"))
         (niwa-propose-author-name "An Owner")
         (niwa-propose-author-email "owner@example.test")
         (niwa-dispatcher-inbox-directory (file-name-concat root "inbox"))
         (niwa-dispatcher--expiry-reports nil)
         (credential (symbol-function 'niwa-propose--credential))
         server sibling broker niwa-forge-instances)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-propose--credential)
                   (lambda (login owner &optional instance read-only)
                     (unless read-only (ert-fail (list "A cut-over GitLab instance read a write token" login)))
                     (funcall credential login owner instance read-only))))
          (make-directory workspace)
          (make-directory (file-name-directory upstream) t)
          (make-directory sibling-root)
          (niwa-propose-publisher-test--git workspace "init" "-b" "main")
          (niwa-propose-publisher-test--commit workspace "Base" ".gitlab-ci.yml" "# old CI\n")
          (niwa-propose-publisher-test--git root "clone" "--bare" workspace upstream)
          (niwa-propose-publisher-test--git upstream "config" "http.receivepack" "true")
          ;; The gateway never creates forks; provision the bot's fork as the operator would.
          (niwa-propose-publisher-test--git root "clone" "--bare" upstream fork)
          (niwa-propose-publisher-test--git fork "config" "http.receivepack" "true")
          (niwa-propose-gitlab-test--certificates root)
          (dolist (file '("server.pem" "server.key"))
            (copy-file (file-name-concat root file) (file-name-concat sibling-root file)))
          ;; Emacs keeps only the owner's read credential; the bot token exists only in the gateway.
          (with-file-modes #o600
            (niwa-propose-publisher-test--write
             auth "machine fake-gitlab-read port https login owner password fake-gitlab-reader\n"))
          (pcase-let ((`(,process . ,url) (niwa-propose-gitlab-test--start root capture "127.0.0.1")))
            (setq server process)
            (pcase-let ((`(,other . ,other-url) (niwa-propose-gitlab-test--start sibling-root sibling-capture "127.0.0.2")))
              (setq sibling other
                    niwa-forge-instances
                    `(("lab" :kind gitlab :base-url ,url :ca-bundle ,(file-name-concat root "ca.pem")
                       :agent-id 42 :agent-login "bot" :auth-source-host "fake-gitlab"
                       :read-credential (:host "fake-gitlab-read" :user "owner"))
                      ("sibling" :kind gitlab :base-url ,other-url :ca-bundle ,(file-name-concat root "ca.pem")
                       :agent-id 42 :agent-login "bot" :auth-source-host "fake-gitlab")))
              ;; A cut-over instance without a healthy gateway refuses instead of falling back.
              (should (eq 'broker-unavailable (plist-get (niwa-propose-check "team/project" "lab") :reason)))
              (setq broker (niwa-propose-gitlab-test--start-broker
                            root `(("lab" ,url "fake-gitlab-bot") ("sibling" ,other-url "fake-gitlab-bot-sibling"))))))
          (let* ((binding (niwa-forge-instance-binding "lab"))
                 (key (list 'session workspace "abc"))
                 (input (list :key key :binding binding :repository "team/project"
                              :checkout workspace :title "Reviewed title" :body "Reviewed body"))
                 (check (niwa-propose-check "team/project" "lab")))
            (unless (plist-get check :ok) (ert-fail check))
            (should (equal (plist-get check :committer-email) "private@noreply.example.test"))
            (should (equal (plist-get check :ci-path) "ci/custom.yml"))
            (should (equal (plist-get check :destination) "bot/project"))
            (should (assoc (cons binding "bot") niwa-dispatcher--expiry-reports))
            (niwa-propose-publisher-test--commit workspace "Update CI" ".gitlab-ci.yml" "# new CI\n")
            (let* ((proposal (niwa-propose-build input))
                   (result (niwa-propose-publish proposal (plist-get proposal :digest) #'always)))
              (unless (eq 'published (plist-get result :status)) (ert-fail result))
              (should (string-suffix-p "/gitlab/team/project/-/merge_requests/1" (plist-get result :url)))
              (should (equal (plist-get proposal :commit)
                             (niwa-propose-publisher-test--git fork "rev-parse" "refs/heads/niwa/s/abc")))
              (should (equal result (niwa-propose-reconcile key))))
            (niwa-propose-publisher-test--commit workspace "Again" ".gitlab-ci.yml" "# newer CI\n")
            (let* ((proposal (niwa-propose-build (plist-put input :title "New title")))
                   (result (niwa-propose-publish proposal (plist-get proposal :digest) #'always)))
              (unless (eq 'published (plist-get result :status)) (ert-fail result))
              (should (string-suffix-p "/merge_requests/1" (plist-get result :url))))
            (let ((actions (plist-get (niwa-propose-publisher--journal key) :outside-actions)))
              (should (= 4 (length actions)))
              (should (seq-every-p (lambda (action) (and (equal (plist-get action 'instance) "lab")
                                                         (equal (plist-get action 'outcome) "done")))
                                   actions))
              (should (equal '("pr_update" "push" "pr_open" "push")
                             (mapcar (lambda (action) (plist-get action 'kind)) actions))))
            (should (= 4 (length (directory-files (file-name-concat root "forge-receipts") nil "\\.json\\'")))))
          (let ((seen (niwa-propose-publisher-test--read (file-name-concat root "requests"))))
            (dolist (event '("git push fork" "POST /projects/43/merge_requests" "PUT /projects/19/merge_requests/1"))
              (should (string-search event seen)))
            (should-not (string-search "git push upstream" seen)))
          (should-not (file-exists-p (file-name-concat sibling-root "requests")))
          (dolist (file (directory-files-recursively root "" nil (lambda (dir) (not (string-suffix-p "/credentials" dir)))))
            (when (and (file-regular-p file) (not (string-match-p "/credentials/\\|/gateway\\'\\|\\.git/objects/" file)))
              (should-not (string-search "fake-gitlab-bot" (niwa-propose-publisher-test--read file))))))
      (dolist (process (list server sibling broker))
        (when (and process (process-live-p process)) (delete-process process)))
      (when broker (kill-buffer (process-buffer broker)))
      (dolist (buffer (list capture sibling-capture))
        (when-let* ((errors (with-current-buffer buffer (buffer-string)))
                    ((string-match-p "Traceback" errors)))
          (message "GitLab fixture errors: %s" errors))
        (kill-buffer buffer))
      (delete-directory root t))))

;;; test-niwa-forge-gitlab.el ends here
