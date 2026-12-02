;;; niwa-forge-gitlab.el --- GitLab host proposal protocol -*- lexical-binding: t -*-

;;; Commentary:
;; GitLab preflight and publication using the host's bound instance.

;;; Code:

(require 'niwa-forge)
(require 'nsm)
(require 'url)
(require 'url-http)

(defvar url-http-end-of-headers)
(defvar url-http-process)
(defvar url-http-response-status)

(autoload 'niwa-dispatcher-report-forge-expiry "niwa-dispatcher")
(autoload 'niwa-dispatcher-report-forge-setup "niwa-dispatcher")
(declare-function niwa-propose-broker-read "niwa-propose-broker")

(defvar niwa-forge-gitlab--git-ca nil)

(defun niwa-forge-gitlab--field (data key)
  "Read KEY from a GitLab object DATA, preserving explicit JSON null."
  (and (hash-table-p data) (gethash key data)))

(defun niwa-forge-gitlab--ca ()
  "Return the verified host CA file for the bound instance."
  (when-let* ((path (plist-get (niwa-forge-instance (car niwa-forge-binding)) :ca-bundle)))
    (let* ((file (and (stringp path) (file-name-absolute-p path) (not (file-remote-p path))
                      (file-truename path)))
           (attributes (and file (file-attributes file 'integer))))
      (unless (and attributes (null (file-attribute-type attributes))
                   (memq (file-attribute-user-id attributes) (list 0 (user-uid)))
                   (zerop (logand (file-modes file) #o022)) (file-readable-p file))
        (error "Untrusted GitLab CA file"))
      file)))

(defun niwa-forge-gitlab--discard (buffer)
  "Delete BUFFER's live HTTP process, then kill BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((process (or (bound-and-true-p url-http-process) (get-buffer-process buffer))))
        (when (process-live-p process) (delete-process process))))
    (kill-buffer buffer)))

(defun niwa-forge-gitlab--stranded-p (process)
  "Return non-nil if PROCESS finished verified TLS but never became open.
Emacs records peer certificates only after a successful, verified handshake.
When the first attempt inside `gnutls-boot' already succeeds, Emacs 31 never
reports the process open, so url-http has sent nothing on it."
  (and (processp process) (eq (process-status process) 'connect) (fboundp 'gnutls-peer-status)
       (plist-get (gnutls-peer-status process) :certificates)))

(defun niwa-forge-gitlab--request (method path token &optional payload)
  "Send METHOD to bound GitLab API PATH with TOKEN and optional PAYLOAD."
  (when (equal niwa-forge-binding (niwa-forge-instance-binding (car niwa-forge-binding)))
    (condition-case nil
        (let* ((default-directory (expand-file-name "~/"))
               (ca (niwa-forge-gitlab--ca))
               (gnutls-trustfiles (if ca (append gnutls-trustfiles (list ca)) gnutls-trustfiles))
               (gnutls-verify-error t)
               (nsm-noninteractive t)
               (network-security-level (if (eq network-security-level 'low) 'medium network-security-level))
               (url-proxy-services '(("no_proxy" . ".*")))
               (url-http-attempt-keepalives nil)
               (url-http-open-connections (make-hash-table :test #'equal))
               (url-asynchronous t)
               (url-max-redirections 0) (url-debug nil) (url-automatic-caching nil)
               (url-request-method method)
               (url-request-data (and payload (encode-coding-string (json-serialize payload) 'utf-8)))
               (url-request-extra-headers
                `(("PRIVATE-TOKEN" . ,token) ("Accept" . "application/json")
                  ("Content-Type" . "application/json") ("Cache-Control" . "no-cache")))
               (deadline (+ (float-time) 10)) response
               (retrieve (lambda ()
                           (url-retrieve (concat (nth 2 niwa-forge-binding) "/api/v4" path)
                                         (lambda (&rest _) (setq response (current-buffer))) nil t t)))
               (pending (funcall retrieve)))
          (unwind-protect
              (progn
                (while (and (not response) (buffer-live-p pending) (< (float-time) deadline)
                            (let ((process (get-buffer-process pending)))
                              (or (not process) (process-live-p process))))
                  (if (niwa-forge-gitlab--stranded-p (get-buffer-process pending))
                      ;; Nothing was sent, so even a write can reconnect within the deadline.
                      (progn (niwa-forge-gitlab--discard pending)
                             ;; Deleting it can still report the abandoned attempt.
                             (when (eq response pending) (setq response nil))
                             (setq pending (funcall retrieve)))
                    (accept-process-output nil 0.05)))
                (when (buffer-live-p response)
                  (with-current-buffer response
                    (when url-http-end-of-headers
                      (goto-char url-http-end-of-headers)
                      (list url-http-response-status
                            (when (memq url-http-response-status '(200 201 202)) (json-parse-buffer))
                            (save-restriction
                              (narrow-to-region (point-min) url-http-end-of-headers)
                              (mail-fetch-field "X-Next-Page")))))))
            ;; Even a timed-out retrieval can have a live HTTP process.
            (mapc #'niwa-forge-gitlab--discard (delete-dups (list pending response)))))
      (error nil))))

(cl-defmethod niwa-forge-login-p ((_kind (eql gitlab)) login)
  "Return non-nil if LOGIN is a GitLab username."
  (and (stringp login) (string-match-p "\\`[[:alnum:]_][A-Za-z0-9_.-]*\\'" login)))

(cl-defmethod niwa-forge-token-p ((_kind (eql gitlab)) token _owner)
  "Return non-nil if TOKEN can be sent safely as a GitLab credential."
  (and (stringp token) (string-match-p "\\`[A-Za-z0-9_-]+\\'" token)))

(cl-defmethod niwa-forge-same-name-p ((_kind (eql gitlab)) left right)
  "Return non-nil if GitLab identifiers LEFT and RIGHT match."
  (and (stringp left) (stringp right) (string-equal-ignore-case left right)))

(defun niwa-forge-gitlab--project (project)
  "Return the API path of PROJECT, a numeric ID or configured project path."
  (concat "/projects/" (url-hexify-string (format "%s" project))))

(defun niwa-forge-gitlab--branch (project branch)
  "Return the GitLab branch API path for PROJECT and BRANCH."
  (concat (niwa-forge-gitlab--project project) "/repository/branches/" (url-hexify-string branch)))

(defun niwa-forge-gitlab--id-p (value)
  "Return non-nil if VALUE is a GitLab numeric identifier."
  (and (integerp value) (> value 0)))

(defun niwa-forge-gitlab--setup (reason id message fix)
  "Refuse for REASON and notify the owner once for account ID.
Use MESSAGE and FIX in both the notice and the refusal."
  (niwa-dispatcher-report-forge-setup niwa-forge-binding id reason (concat message " " fix))
  (niwa-forge-refuse reason message fix))

(defun niwa-forge-gitlab--token-check (token role &optional user-id)
  "Verify GitLab TOKEN for ROLE and optional USER-ID, and report expiry."
  (pcase-let* ((`(,status ,data . ,_) (niwa-forge-gitlab--request "GET" "/personal_access_tokens/self" token))
               (id (niwa-forge-gitlab--field data "id"))
               (date (niwa-forge-gitlab--field data "expires_at"))
               (scopes (niwa-forge-gitlab--field data "scopes")))
    (niwa-dispatcher-report-forge-expiry
     niwa-forge-binding (symbol-name role) (and (niwa-forge-gitlab--id-p id) (number-to-string id)) date
     (and (memq status '(401 403)) "credential rejected"))
    (unless (and (eq status 200) (niwa-forge-gitlab--id-p id)
                 (or (not user-id) (eql user-id (gethash "user_id" data)))
                 (eq (gethash "active" data) t) (eq (gethash "revoked" data) :false)
                 (vectorp scopes)
                 (if (eq role 'owner-read) (equal scopes ["read_repository"])
                   (and (seq-contains-p scopes "api")
                        (not (seq-some (lambda (scope) (member scope '("sudo" "admin_mode"))) scopes))))
                 (stringp date) (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" date)
                 (string< (format-time-string "%Y-%m-%d" nil t) date))
      (niwa-forge-refuse 'token-evidence "GitLab credential rejected, expired, or its scope could not be verified."
                        (if (eq role 'owner-read)
                            "Install an active, unexpired owner token with only read_repository."
                          "Install an active, unexpired personal token with api and without sudo or admin_mode; check the instance policy.")))
    data))

(defun niwa-forge-gitlab--permissions-p (project)
  "Return non-nil if PROJECT explicitly gives the bot at most Reporter."
  (let ((permissions (niwa-forge-gitlab--field project "permissions")))
    (seq-every-p
     (lambda (key)
       (let* ((row (niwa-forge-gitlab--field permissions key))
              (level (niwa-forge-gitlab--field row "access_level")))
         (or (eq row :null) (and (integerp level) (<= 0 level 20)))))
     '("project_access" "group_access"))))

(defun niwa-forge-gitlab--fork (data project expected)
  "Verify fork DATA has PROJECT as parent and EXPECTED path."
  (and (niwa-forge-gitlab--id-p (niwa-forge-gitlab--field data "id"))
       (niwa-forge-same-name-p 'gitlab expected (gethash "path_with_namespace" data))
       (eql project (niwa-forge-gitlab--field (gethash "forked_from_project" data) "id"))))

(cl-defmethod niwa-forge-check-account ((_kind (eql gitlab)) repository login token name email owner)
  "Verify GitLab REPOSITORY and LOGIN using TOKEN and author NAME and EMAIL.
OWNER permits the explicitly requested owner publication route."
  (let* ((instance (niwa-forge-instance (car niwa-forge-binding)))
         (user (nth 1 (niwa-forge-gitlab--request "GET" "/user" token)))
         (id (niwa-forge-gitlab--field user "id"))
         (account (niwa-forge-gitlab--field user "username")))
    (unless (and (niwa-forge-gitlab--id-p id) (niwa-forge-login-p 'gitlab account)
                 (niwa-forge-same-name-p 'gitlab login account)
                 (equal (gethash "state" user) "active") (eq (gethash "locked" user) :false)
                 (or owner (and (eql (plist-get instance :agent-id) id)
                                (eq (gethash "external" user) :false)
                                ;; GitLab's non-admin self serializer omits this field.
                                (memq (gethash "is_admin" user) '(nil :false)))))
      (niwa-forge-refuse 'identity-evidence "GitLab did not verify the configured account and its privileges."
                        "Match the configured ID and username to an active, unlocked account; the bot must not be external or an administrator."))
    (niwa-forge-gitlab--token-check token (if owner 'owner-publish 'bot) id)
    (let* ((override (plist-get instance :agent-commit-email))
           (primary (gethash "email" user))
           (committer (if owner email (or override (gethash "commit_email" user))))
           (project (nth 1 (niwa-forge-gitlab--request "GET" (niwa-forge-gitlab--project repository) token)))
           (pid (niwa-forge-gitlab--field project "id"))
           (path (niwa-forge-gitlab--field project "path_with_namespace"))
           (branch (niwa-forge-gitlab--field project "default_branch")))
      (unless (and (stringp committer)
                   (string-match-p "\\`[^<>@[:space:][:cntrl:]]+@[^<>@[:space:][:cntrl:]]+\\'" committer)
                   (or owner override (and (stringp primary) (not (string-empty-p primary))
                                           (not (string-equal-ignore-case primary committer)))))
        (niwa-forge-gitlab--setup 'committer-email id "The bot has no safe GitLab commit email."
                                 "In the bot's GitLab profile, select the private commit email (the ID-username noreply address), or set :agent-commit-email for this account in niwa-forge-instances."))
      (unless (and (niwa-forge-gitlab--id-p pid) (niwa-forge-repository-p 'gitlab path)
                   (niwa-forge-same-name-p 'gitlab path repository)
                   (stringp branch) (not (string-blank-p branch)) (eq (gethash "archived" project) :false))
        (niwa-forge-refuse 'upstream-evidence "GitLab did not verify the active upstream and default branch."
                          "Check the configured project path, the token's access, and the project's default branch."))
      (let* ((destination (if owner path (concat account "/" (file-name-nondirectory path))))
             (fork-id (and owner pid)) fork-needed)
        (when owner
          ;; Developer is GitLab's least role that both pushes branches and opens merge requests.
          (pcase-let* ((`(,code ,member . ,_) (niwa-forge-gitlab--request
                                              "GET" (format "/projects/%d/members/all/%d" pid id) token))
                       (level (niwa-forge-gitlab--field member "access_level")))
            (unless (and (eq code 200) (eql id (niwa-forge-gitlab--field member "id"))
                         (integerp level) (>= level 30))
              (niwa-forge-refuse 'owner-permissions "GitLab did not confirm the owner can push branches and open merge requests."
                                "Give the owner account at least the Developer role on this project."))))
        (unless owner
          (unless (eq :false (niwa-forge-gitlab--field
                              (nth 1 (niwa-forge-gitlab--request "GET" "/metadata" token)) "enterprise"))
            (niwa-forge-gitlab--setup 'custom-role-evidence id "GitLab did not positively rule out custom roles for the bot."
                                     "Use an instance that reports enterprise: false, or use report-only or explicitly request owner publication."))
          (pcase-let* ((`(,code ,member . ,_) (niwa-forge-gitlab--request
                                              "GET" (format "/projects/%d/members/all/%d" pid id) token))
                       (level (niwa-forge-gitlab--field member "access_level")))
            (unless (and (niwa-forge-gitlab--permissions-p project)
                         (or (eq code 404)
                             (and (eq code 200) (eql id (niwa-forge-gitlab--field member "id"))
                                  (integerp level) (<= 0 level 20)
                                  (memq (gethash "member_role" member) '(nil :null))
                                  (memq (gethash "member_role_id" member) '(nil :null)))))
              (niwa-forge-refuse 'upstream-permissions "GitLab did not prove the bot has at most Reporter access and no custom role."
                                "Remove higher or custom access, including inherited memberships, and restore the membership read.")))
          (let ((data (nth 1 (niwa-forge-gitlab--request "GET" (niwa-forge-gitlab--branch pid branch) token))))
            (unless (and (equal branch (niwa-forge-gitlab--field data "name"))
                         (eq (gethash "protected" data) t) (eq (gethash "can_push" data) :false))
              (niwa-forge-refuse 'branch-protection "GitLab did not prove the default branch is protected against bot pushes."
                                "Protect the default branch and remove the bot and its groups from branch rules.")))
          (pcase (niwa-forge-gitlab--request "GET" (niwa-forge-gitlab--project destination) token)
            (`(404 . ,_)
             ;; GitLab's can_create_project requires both permission and remaining quota.
             (unless (and (equal (gethash "forking_access_level" project) "enabled")
                          (eq (gethash "can_create_project" user) t))
               (niwa-forge-refuse 'fork-policy "GitLab did not confirm the bot can create the fork."
                                 "Enable forking and allow the bot to create a project within its namespace quota."))
             (setq fork-needed t))
            (`(200 ,data . ,_)
             (unless (niwa-forge-gitlab--fork data pid destination)
               (niwa-forge-refuse 'fork-parent "The same-name GitLab project is not a verified fork of the upstream."
                                 "Rename the conflicting project or provision the correct fork in the bot namespace."))
             (setq fork-id (gethash "id" data)))
            (_ (niwa-forge-refuse 'fork-evidence "GitLab did not verify the bot's destination."
                                 "Restore access to the bot's same-name fork."))))
        (list :ok t :message "Propose available" :repository path :repository-id pid
              :destination destination :destination-id fork-id :fork-needed fork-needed
              :binding niwa-forge-binding :default-branch branch :account account :account-id id
              :owner-p owner :author-name name :author-email email
              :committer-name (if owner name account) :committer-email committer
              :ci-path (let ((ci (gethash "ci_config_path" project)))
                         (when (stringp ci) (if (string-empty-p ci) ".gitlab-ci.yml" ci))))))))

(defconst niwa-forge-gitlab--broker-refusals
  '((token-evidence "GitLab credential rejected, expired, or its scope could not be verified."
                    "Install an active, unexpired bot token with api and without sudo or admin_mode in the gateway's credential volume; check the instance policy.")
    (identity-evidence "GitLab did not verify the configured account and its privileges."
                       "Match the configured ID and username to an active, unlocked account; the bot must not be external or an administrator.")
    (custom-role-evidence "GitLab did not positively rule out custom roles for the bot."
                          "Use an instance that reports enterprise: false, or use report-only.")
    (upstream-evidence "GitLab did not verify the active upstream and default branch."
                       "Check the configured project path, the token's access, and the project's default branch.")
    (upstream-permissions "GitLab did not prove the bot has at most Reporter access and no custom role."
                          "Remove higher or custom access, including inherited memberships, and restore the membership read.")
    (branch-protection "GitLab did not prove the default branch is protected against bot pushes."
                       "Protect the default branch and remove the bot and its groups from branch rules.")
    (fork-policy "GitLab did not confirm the bot can create the fork."
                 "Enable forking and allow the bot to create a project within its namespace quota.")
    (fork-parent "The same-name GitLab project is not a verified fork of the upstream."
                 "Rename the conflicting project or provision the correct fork in the bot namespace.")
    (fork-evidence "GitLab did not verify the bot's destination."
                   "Configure the gateway fork as the bot's same-name project and restore access to it.")
    (base-mismatch "The upstream default branch differs from the gateway's repository policy."
                   "Update the policy's base branch in the gateway configuration."))
  "Refusals the broker's GitLab check reports, with message and fix.")

(defun niwa-forge-gitlab-verify-broker (repository login name email)
  "Verify REPOSITORY and LOGIN at the broker for author NAME and EMAIL.
Apply the Emacs route's identity, custom-role and commit email rules to the
facts the gateway's bot token reports."
  (let* ((instance (niwa-forge-instance (car niwa-forge-binding)))
         (data (niwa-propose-broker-read repository "check"))
         (field (lambda (key) (niwa-forge-gitlab--field data key)))
         (token-id (funcall field "token_id"))
         (id (funcall field "agent_id"))
         (account (funcall field "agent_login"))
         (path (funcall field "repository"))
         (fork (funcall field "fork"))
         (fork-needed (eq t (funcall field "fork_needed")))
         (base (funcall field "default_branch"))
         (ci (funcall field "ci_config_path"))
         (committer (or (plist-get instance :agent-commit-email) (funcall field "commit_email"))))
    (when data
      (niwa-dispatcher-report-forge-expiry
       niwa-forge-binding "bot" (and (niwa-forge-gitlab--id-p token-id) (number-to-string token-id))
       (funcall field "token_expires_at")
       (and (eq t (funcall field "credential_rejected")) "credential rejected")))
    (unless (and data (eq t (gethash "ok" data)))
      (let* ((reason (funcall field "reason"))
             (entry (and (stringp reason) (assq (intern-soft reason) niwa-forge-gitlab--broker-refusals))))
        (when (eq (car entry) 'custom-role-evidence)
          (niwa-forge-gitlab--setup (car entry) (plist-get instance :agent-id) (nth 1 entry) (nth 2 entry)))
        (if entry (niwa-forge-refuse (car entry) (nth 1 entry) (nth 2 entry))
          (niwa-forge-refuse 'broker-unavailable "The proposal gateway did not verify the GitLab bot and project."
                            "Check the isolated gateway's GitLab credential, repository policy and health."))))
    (unless (and (niwa-forge-gitlab--id-p id) (eql id (plist-get instance :agent-id))
                 (niwa-forge-login-p 'gitlab account) (niwa-forge-same-name-p 'gitlab login account)
                 (niwa-forge-gitlab--id-p (funcall field "repository_id"))
                 (niwa-forge-repository-p 'gitlab path) (niwa-forge-same-name-p 'gitlab path repository)
                 (or fork-needed (niwa-forge-gitlab--id-p (funcall field "fork_id")))
                 (niwa-forge-same-name-p 'gitlab fork (concat account "/" (file-name-nondirectory path)))
                 (stringp base) (not (string-blank-p base)))
      (niwa-forge-refuse 'identity-evidence "The proposal gateway's bot does not match the configured GitLab account."
                        "Match :agent-login and :agent-id to the gateway's bot token and repository policy."))
    (unless (and (stringp committer)
                 (string-match-p "\\`[^<>@[:space:][:cntrl:]]+@[^<>@[:space:][:cntrl:]]+\\'" committer))
      (niwa-forge-gitlab--setup 'committer-email id "The bot has no safe GitLab commit email."
                               "In the bot's GitLab profile, select the private commit email (the ID-username noreply address), or set :agent-commit-email for this account in niwa-forge-instances."))
    (list :ok t :message "Propose available" :repository path :repository-id (funcall field "repository_id")
          :destination fork :destination-id (unless fork-needed (funcall field "fork_id")) :fork-needed fork-needed
          :binding niwa-forge-binding :default-branch base :account account :account-id id
          :owner-p nil :author-name name :author-email email
          :committer-name account :committer-email committer :ci-path (and (stringp ci) ci))))

(defun niwa-forge-gitlab--broker-mr (pr metadata)
  "Return the broker's neutral change request PR for METADATA, or nil for none."
  (unless (eq pr :null)
    (let* ((field (lambda (data &rest keys)
                    (dolist (key keys data) (setq data (niwa-forge-gitlab--field data key)))))
           (number (funcall field pr "number"))
           (state (funcall field pr "state"))
           (merged (eq t (funcall field pr "merged")))
           (title (funcall field pr "title"))
           (body (funcall field pr "body"))
           (base (funcall field pr "base" "ref"))
           (closed (funcall field pr (if merged "merged_at" "closed_at"))))
      (unless (and (niwa-forge-gitlab--id-p number)
                   (eql (funcall field pr "user" "id") (plist-get metadata :account-id))
                   (niwa-forge-same-name-p 'gitlab (funcall field pr "head" "repo" "full_name")
                                           (plist-get metadata :destination))
                   (member state '("open" "closed")) (stringp title) (stringp body) (stringp base)
                   (or (equal state "open") (stringp closed)))
        (niwa-forge-stop 'forge-pr "GitLab returned an unexpected merge request for this branch."))
      (list :number number :state state :head (niwa-forge-git-oid (funcall field pr "head" "sha")) :base base
            :title title :body body :closed-at closed :merged merged
            :url (format "%s/%s/-/merge_requests/%d" (nth 2 niwa-forge-binding)
                         (plist-get metadata :repository) number)))))

(cl-defmethod niwa-forge-publish-request ((_kind (eql gitlab)) method path token &optional payload)
  "Send METHOD, PATH and PAYLOAD to GitLab using TOKEN."
  (pcase (niwa-forge-gitlab--request method path token payload)
    (`(,status ,data . ,_) (cons status data))
    (_ (niwa-forge-stop 'forge-unavailable "Could not verify the GitLab response."))))

(cl-defmethod niwa-forge-git-url ((_kind (eql gitlab)) repository)
  "Return the bound instance's Git URL for REPOSITORY."
  (unless (and (niwa-forge-repository-p 'gitlab repository)
               (equal niwa-forge-binding (niwa-forge-instance-binding (car niwa-forge-binding))))
    (niwa-forge-stop 'forge-binding "GitLab destination changed; approve a new proposal."))
  (concat (nth 2 niwa-forge-binding) "/" repository ".git"))

(cl-defmethod niwa-forge-git-environment ((_kind (eql gitlab)) repository token)
  "Return isolated Git child settings for REPOSITORY and TOKEN."
  (let* ((url (niwa-forge-git-url 'gitlab repository))
         (auth (base64-encode-string (concat "oauth2:" token) t))
         (ca niwa-forge-gitlab--git-ca)
         (config (append `(("credential.helper" . "") ("core.askPass" . "")
                           ("http.proxy" . "") ("http.sslVerify" . "true")
                           ("http.followRedirects" . "false") ("http.extraHeader" . "")
                           (,(concat "http." url ".extraHeader") . ,(concat "Authorization: Basic " auth)))
                         (when ca `(("http.sslCAInfo" . ,ca))))))
    (append
     (list "GIT_CONFIG_NOSYSTEM=1" (concat "GIT_CONFIG_GLOBAL=" null-device)
           "GIT_TERMINAL_PROMPT=0" (format "GIT_CONFIG_COUNT=%d" (length config)))
     (cl-loop for (key . value) in config for index from 0
              collect (format "GIT_CONFIG_KEY_%d=%s" index key)
              collect (format "GIT_CONFIG_VALUE_%d=%s" index value))
     (seq-remove (lambda (entry)
                   (let ((case-fold-search t))
                     (string-match-p "\\`\\(?:git_\\|ssh_askpass=\\|[^=]*proxy=\\|ssl_cert_\\|curl_ca_bundle=\\|niwa_forge_git_ca=\\)" entry)))
                 process-environment))))

(cl-defmethod niwa-forge-branch-tip ((_kind (eql gitlab)) repository branch token request &optional missing-ok)
  "Read GitLab REPOSITORY's BRANCH with TOKEN and REQUEST; allow MISSING-OK."
  (pcase (funcall request "GET" (niwa-forge-gitlab--branch repository branch) token)
    (`(200 . ,data)
     (unless (equal branch (niwa-forge-gitlab--field data "name"))
       (niwa-forge-stop 'forge-ref "GitLab returned a different branch."))
     (niwa-forge-git-oid (niwa-forge-gitlab--field (gethash "commit" data) "id")))
    (`(404 . ,_) (unless missing-ok (niwa-forge-stop 'forge-ref "GitLab branch is missing.")))
    (_ (niwa-forge-stop 'forge-ref "Could not verify the GitLab branch."))))

(defun niwa-forge-gitlab--mr-path (project &optional iid)
  "Return the merge requests API path for PROJECT and optional IID."
  (concat (niwa-forge-gitlab--project project) "/merge_requests" (when iid (format "/%d" iid))))

(cl-defmethod niwa-forge-find-change-request
    ((_kind (eql gitlab)) metadata branch token _request broker-read)
  "Find an MR for METADATA and BRANCH using TOKEN and verified project IDs.
Without TOKEN, read it through BROKER-READ."
  (if (not token)
      (let ((data (funcall broker-read (plist-get metadata :repository) "branch_pull_request" :branch branch)))
        (unless data (niwa-forge-stop 'forge-pr "Could not verify the GitLab merge request list."))
        (niwa-forge-gitlab--broker-mr (gethash "pull_request" data) metadata))
    (when-let* ((source (plist-get metadata :destination-id)))
      (let ((target (plist-get metadata :repository-id)) (page "1") found)
        (dotimes (_ 100)
          (when page
            (pcase (niwa-forge-gitlab--request
                    "GET" (concat (niwa-forge-gitlab--mr-path target)
                                  "?scope=all&state=all&per_page=100&page=" page
                                  "&source_branch=" (url-hexify-string branch)) token)
              (`(200 ,items ,next)
               (unless (and (vectorp items) (or (not next) (string-match-p "\\`\\(?:[1-9][0-9]*\\)?\\'" next)))
                 (niwa-forge-stop 'forge-pr "GitLab returned invalid merge request results."))
               (dolist (item (append items nil))
                 (unless (and (niwa-forge-gitlab--id-p (niwa-forge-gitlab--field item "source_project_id"))
                              (stringp (gethash "source_branch" item)))
                   (niwa-forge-stop 'forge-pr "GitLab did not report the source of a merge request."))
                 (when (and (eql (gethash "source_project_id" item) source)
                            (equal (gethash "source_branch" item) branch))
                   (when found (niwa-forge-stop 'forge-pr "More than one merge request uses this branch."))
                   (setq found item)))
               (setq page (and next (not (string-empty-p next)) next)))
              (_ (niwa-forge-stop 'forge-pr "Could not verify the GitLab merge request list.")))))
        (when page (niwa-forge-stop 'forge-pr "GitLab merge request pagination did not complete."))
        (when found
          (let* ((iid (gethash "iid" found))
                 (state (gethash "state" found)) (title (gethash "title" found))
                 (body (gethash "description" found)) (base (gethash "target_branch" found))
                 (closed (gethash (if (equal state "merged") "merged_at" "closed_at") found)))
            (unless (and (niwa-forge-gitlab--id-p iid) (eql (gethash "target_project_id" found) target)
                         (eql (niwa-forge-gitlab--field (gethash "author" found) "id")
                              (plist-get metadata :account-id))
                         (member state '("opened" "closed" "merged"))
                         (stringp title) (stringp body) (stringp base)
                         (or (equal state "opened") (stringp closed)))
              (niwa-forge-stop 'forge-pr "GitLab returned an unexpected merge request for this branch."))
            (list :number iid :state (if (equal state "opened") "open" "closed")
                  :head (niwa-forge-git-oid (gethash "sha" found)) :base base
                  :title title :body body :closed-at closed :merged (equal state "merged")
                  :url (format "%s/%s/-/merge_requests/%d" (nth 2 niwa-forge-binding)
                               (plist-get metadata :repository) iid))))))))

(cl-defmethod niwa-forge-source-anchor
    ((_kind (eql gitlab)) repository branch source token request broker-read)
  "Read MR SOURCE in REPOSITORY for target BRANCH.
Use TOKEN and REQUEST for the verified GitLab read; without TOKEN, use
BROKER-READ."
  (if (not token)
      (let* ((data (funcall broker-read repository "pull_request" :number source))
             (target (niwa-forge-gitlab--field (niwa-forge-gitlab--field data "base") "ref")))
        (unless (and (eql (niwa-forge-gitlab--field data "number") source) (stringp target))
          (niwa-forge-stop 'source-pr "Could not read the source merge request."))
        (cond ((equal (gethash "state" data) "open")
               (list :state 'open :target target
                     :head (niwa-forge-git-oid (niwa-forge-gitlab--field (gethash "head" data) "sha"))))
              ((not (eq t (gethash "merged" data)))
               (niwa-forge-stop 'source-closed "The source merge request closed without merging."))
              ((not (equal branch target))
               (niwa-forge-stop 'source-pr "The source merge request merged into a different branch."))
              (t (list :state 'merged :merge (niwa-forge-git-oid (gethash "merge_commit_sha" data))))))
    (pcase (funcall request "GET" (niwa-forge-gitlab--mr-path repository source) token)
      (`(200 . ,data)
       (unless (and (eql (niwa-forge-gitlab--field data "iid") source)
                    (stringp (gethash "target_branch" data)))
         (niwa-forge-stop 'source-pr "Could not verify the source merge request."))
       (pcase (gethash "state" data)
         ("opened" (list :state 'open :target (gethash "target_branch" data)
                         :head (niwa-forge-git-oid (gethash "sha" data))))
         ("closed" (niwa-forge-stop 'source-closed "The source merge request closed without merging."))
         ("merged"
          (unless (equal branch (gethash "target_branch" data))
            (niwa-forge-stop 'source-pr "The source merge request merged into a different branch."))
          (list :state 'merged :merge (niwa-forge-git-oid (gethash "merge_commit_sha" data))))
         (_ (niwa-forge-stop 'source-pr "The source merge request's state is unknown."))))
      (_ (niwa-forge-stop 'source-pr "Could not read the source merge request.")))))

(cl-defmethod niwa-forge-create-fork ((_kind (eql gitlab)) repository token send)
  "Create a GitLab fork of REPOSITORY with TOKEN through SEND."
  (let ((status (car (funcall send "POST" (concat (niwa-forge-gitlab--project repository) "/fork") token nil))))
    (cond ((memq status '(201 202)) nil)
          ((memq status '(400 401 403 404 422)) (format "GitLab rejected fork creation (HTTP %d)." status))
          (t (niwa-forge-stop 'fork-unknown "GitLab did not confirm fork creation.")))))

(cl-defmethod niwa-forge-write-change-request ((_kind (eql gitlab)) proposal metadata token open send)
  "Write the MR from PROPOSAL and METADATA with TOKEN through SEND.
With OPEN, create it instead of updating it."
  (let* ((source (plist-get metadata :destination-id))
         (target (plist-get metadata :repository-id))
         (payload `((title . ,(plist-get proposal :title))
                    (description . ,(plist-get proposal :body))))
         (status (car (funcall send (if open "POST" "PUT")
                               (if open (niwa-forge-gitlab--mr-path source)
                                 (niwa-forge-gitlab--mr-path
                                  target (plist-get (plist-get proposal :expected-change-request) :number)))
                               token (append payload
                                             (when open
                                               `((target_project_id . ,target)
                                                 (source_branch . ,(plist-get proposal :branch))
                                                 (target_branch . ,(plist-get metadata :default-branch)))))))))
    (cond ((eq status (if open 201 200)) nil)
          ((memq status '(400 401 403 404 422)) (format "GitLab rejected the merge request write (HTTP %d)." status))
          (t (niwa-forge-stop 'pr-unknown "GitLab did not confirm the merge request write.")))))

(cl-defmethod niwa-forge-thread-parts ((_kind (eql gitlab)) thread &optional repository)
  "Return the bound GitLab component parts of THREAD in optional REPOSITORY."
  (when (and (stringp thread)
             (string-match (concat "\\`" (regexp-quote (car niwa-forge-binding))
                                   ":\\(.+\\)/\\(merge_requests\\|issues\\)/\\([1-9][0-9]*\\)\\'") thread))
    (let ((path (match-string 1 thread)) (type (match-string 2 thread)) (number (match-string 3 thread)))
      (when (and (niwa-forge-repository-p 'gitlab path)
                 (or (not repository) (niwa-forge-same-name-p 'gitlab repository path)))
        (list path (if (equal type "issues") 'issue 'change-request) number)))))

(cl-defmethod niwa-forge-thread-change-request ((_kind (eql gitlab)) thread)
  "Return the GitLab merge request IID from THREAD."
  (let ((parts (niwa-forge-thread-parts 'gitlab thread)))
    (when (eq (nth 1 parts) 'change-request) (string-to-number (nth 2 parts)))))

(cl-defmethod niwa-forge-session-thread-p ((_kind (eql gitlab)) thread repository source)
  "Return non-nil if GitLab THREAD matches REPOSITORY and SOURCE."
  (let ((parts (niwa-forge-thread-parts 'gitlab thread repository)))
    (and parts (if source (equal source (niwa-forge-thread-change-request 'gitlab thread))
                 (eq (nth 1 parts) 'issue)))))

(cl-defmethod niwa-forge-source-ref ((_kind (eql gitlab)) number target-start)
  "Return the GitLab ref for NUMBER or default branch for TARGET-START."
  (if (and number (not target-start)) (format "refs/merge-requests/%d/head" number) "HEAD"))

(cl-defmethod niwa-forge-source-reference ((_kind (eql gitlab)) metadata source thread)
  "Format the bound GitLab reference to SOURCE or THREAD using METADATA."
  (let* ((repository (plist-get metadata :repository))
         (parts (niwa-forge-thread-parts 'gitlab thread repository)))
    (cond (source (format "- Source thread: %s/%s/-/merge_requests/%d\n"
                          (nth 2 niwa-forge-binding) repository source))
          ((eq (nth 1 parts) 'issue)
           (format "- Source thread: %s/%s/-/issues/%s\n" (nth 2 niwa-forge-binding) repository (nth 2 parts)))
          (t ""))))

(cl-defmethod niwa-forge-change-request-label ((_kind (eql gitlab)) number)
  "Format GitLab merge request NUMBER."
  (format "MR !%d" number))

(provide 'niwa-forge-gitlab)
;;; niwa-forge-gitlab.el ends here
