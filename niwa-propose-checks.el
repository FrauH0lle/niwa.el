;;; niwa-propose-checks.el --- Host checks for forge proposals -*- lexical-binding: t -*-

;;; Commentary:
;; Check the agent's identity and fork using only host-held credentials.

;;; Code:

(require 'auth-source)
(require 'cl-lib)
(require 'gnutls)
(require 'mail-utils)
(require 'niwa-propose-broker)
(require 'seq)
(require 'subr-x)
(require 'url-http)

;; `url-http'
(defvar url-http-end-of-headers)
(defvar url-http-response-status)

(defcustom niwa-propose-bot-account nil
  "Forge login of the optional dedicated proposal bot account."
  :type '(choice (const nil) string)
  :group 'niwa)

(defcustom niwa-propose-owner-account nil
  "Forge login of the owner account used when no proposal bot is configured."
  :type '(choice (const nil) string)
  :group 'niwa)

(defcustom niwa-propose-auth-source-host "api.github.com"
  "Auth-source machine for forge tokens, with account login and port https.
This selects a credential entry; it does not change the forge API endpoint."
  :type 'string
  :group 'niwa)

(defcustom niwa-propose-author-name nil
  "Owner's name used as the author of proposal commits."
  :type '(choice (const nil) string)
  :group 'niwa)

(defcustom niwa-propose-author-email nil
  "Owner's public commit email, which can be a forge noreply address."
  :type '(choice (const nil) string)
  :group 'niwa)

(defcustom niwa-propose-workspace-repositories nil
  "Owner-configured forge upstreams for owner-session proposals.
Each entry pairs an absolute workspace root with an OWNER/REPO string."
  :type '(alist :key-type directory :value-type string)
  :group 'niwa)

(defconst niwa-propose--login-pattern "[A-Za-z0-9][A-Za-z0-9-]*")
(defconst niwa-propose--token-pattern "\\`ghp_[A-Za-z0-9_]+\\'")
(defconst niwa-propose--owner-token-pattern "\\`github_pat_[A-Za-z0-9_]+\\'")

(defun niwa-propose--repository-p (name)
  "Return non-nil if NAME is a GitHub owner/repository identifier."
  (and (stringp name)
       (string-match-p (concat "\\`" niwa-propose--login-pattern
                               "/[-A-Za-z0-9_.]+\\'") name)
       (not (member (file-name-nondirectory name) '("." "..")))))

(defun niwa-propose--same-name-p (left right)
  "Return non-nil if GitHub names LEFT and RIGHT match case-insensitively."
  (and (stringp left) (stringp right) (string-equal-ignore-case left right)))

(defun niwa-propose--refuse (reason message fix)
  "Return a preflight refusal with REASON, MESSAGE and one FIX."
  (throw 'niwa-propose-refusal (list :reason reason :message message :fix fix)))

(defun niwa-propose--credential (login owner)
  "Read the host token for LOGIN, using the owner token format if OWNER."
  (let ((host (default-value 'niwa-propose-auth-source-host))
        (default-directory (expand-file-name "~/"))
        (auth-source-do-cache nil)
        (auth-source-netrc-cache nil)
        (auth-source-debug nil)
        ;; Only file sources covered by the restricted-read denial policy.
        (auth-sources (seq-filter
                       (lambda (entry)
                         (let ((path (if (listp entry) (plist-get entry :source) entry)))
                           (and (stringp path) (file-name-absolute-p path)
                                (not (file-remote-p path)))))
                       (default-value 'auth-sources))))
    (condition-case nil
        (when (and (stringp host) (not (string-blank-p host)))
          (let* ((entry (car (auth-source-search :host host :user login :port "https"
                                                 :require '(:secret) :max 1)))
                 (secret (plist-get entry :secret))
                 (token (if (functionp secret) (funcall secret) secret)))
            (and (stringp token)
                 (string-match-p (if owner niwa-propose--owner-token-pattern niwa-propose--token-pattern) token)
                 token)))
      (error nil))))

(defun niwa-propose--read-github (path token)
  "Read PATH from GitHub with TOKEN; return (STATUS SCOPES JSON).
Do not return raw errors or response bodies to the caller."
  (let ((default-directory (expand-file-name "~/"))
        (url-request-method "GET")
        (url-request-data nil)
        (url-request-extra-headers
         `(("Accept" . "application/vnd.github+json")
           ("Authorization" . ,(concat "Bearer " token))
           ("Cache-Control" . "no-cache")
           ("X-GitHub-Api-Version" . "2026-03-10")))
        (url-max-redirections 0)
        (url-debug nil)
        (url-automatic-caching nil)
        (gnutls-verify-error t)
        (network-security-level 'high))
    (condition-case nil
        (when-let* ((buffer (url-retrieve-synchronously
                             (concat "https://api.github.com" path) t t 5)))
          (unwind-protect
              (with-current-buffer buffer
                (if (eq url-http-response-status 200)
                    (let ((scopes (save-restriction
                                    (narrow-to-region (point-min) url-http-end-of-headers)
                                    (split-string (or (mail-fetch-field "X-OAuth-Scopes") "")
                                                  "[, \t\r\n]+" t))))
                      (goto-char url-http-end-of-headers)
                      (list 200 scopes (json-parse-buffer :false-object :false)))
                  (list url-http-response-status)))
            (kill-buffer buffer)))
      (error nil))))

(defun niwa-propose--verify (repository login token author-name author-email owner-p)
  "Verify REPOSITORY and LOGIN using TOKEN and return publication metadata.
AUTHOR-NAME and AUTHOR-EMAIL are the verified host author settings.
With OWNER-P, check the owner's own upstream destination."
  (pcase-let* ((`(,status ,scopes ,user) (or (niwa-propose--read-github "/user" token)
                                            '(nil nil nil)))
               (agent (and (hash-table-p user) (gethash "login" user)))
               (agent-id (and agent (gethash "id" user))))
    (unless (eq status 200)
      (if (eq status 401)
          (niwa-propose--refuse 'token-rejected "The forge rejected the account token."
                                "Replace the account's token in auth-source.")
        (niwa-propose--refuse 'identity-unavailable "Could not verify the forge account."
                              "Restore authenticated access to the forge.")))
    (unless (niwa-propose--same-name-p login agent)
      (niwa-propose--refuse 'wrong-token-owner "The token does not identify the configured forge account."
                            "Use a token belonging to the configured account."))
    (unless (and (integerp agent-id) (> agent-id 0))
      (niwa-propose--refuse 'identity-unavailable "The forge did not report the account ID."
                            "Restore authenticated access to the forge."))
    (let* ((response (niwa-propose--read-github (concat "/repos/" repository) token))
           (upstream (nth 2 response))
           (canonical (and (hash-table-p upstream) (gethash "full_name" upstream)))
           (upstream-id (and canonical (gethash "id" upstream)))
           (branch (and canonical (gethash "default_branch" upstream)))
           (permissions (and canonical (gethash "permissions" upstream)))
           (metadata (list :ok t :message "Propose available" :repository canonical
                           :repository-id upstream-id :default-branch branch
                           :account agent :account-id agent-id :owner-p owner-p
                           :author-name author-name :author-email author-email
                           :committer-name (if owner-p author-name agent)
                           :committer-email (if owner-p author-email
                                              (format "%d+%s@users.noreply.github.com" agent-id agent)))))
      (unless (and (niwa-propose--same-name-p repository canonical)
                   (integerp upstream-id) (> upstream-id 0)
                   (stringp branch) (not (string-blank-p branch)))
        (niwa-propose--refuse 'upstream-unavailable "GitHub did not verify the named upstream."
                              "Check the upstream name and the agent's read access on GitHub."))
      (unless (and (hash-table-p permissions)
                   (if owner-p (eq (gethash "push" permissions) t)
                     (and (eq (gethash "push" permissions) :false)
                          (eq (gethash "admin" permissions) :false)
                          (not (eq (gethash "maintain" permissions) t)))))
        (when owner-p
          (niwa-propose--refuse 'owner-permissions "The forge did not confirm owner write access."
                                "Give the owner credential Contents and Pull requests write on this repository."))
        (niwa-propose--refuse 'upstream-permissions "The agent has write access or GitHub did not prove otherwise."
                              "Ensure the agent has only read access and GitHub reports its repository permissions."))
      (unless (and (not (eq (gethash "archived" upstream) t))
                   (not (eq (gethash "disabled" upstream) t))
                   (not (eq (gethash "has_pull_requests" upstream) :false))
                   (or owner-p (equal (gethash "pull_request_creation_policy" upstream "all") "all")))
        (niwa-propose--refuse 'pr-policy "The upstream does not allow pull requests from non-collaborators."
                              "Choose an upstream that accepts external fork pull requests."))
      (if owner-p (append metadata (list :destination canonical))
      (let ((private (gethash "private" upstream))
            (owner (gethash "owner" upstream)))
        (when (and (eq private t) (hash-table-p owner)
                   (equal (gethash "type" owner) "Organization")
                   (eq (gethash "allow_forking" upstream) t)
                   (eq (gethash "pull" permissions) t))
          (niwa-propose--refuse 'private-scope "Private organization proposals need broader credentials than the current policy permits."
                                "Use report-only until you explicitly choose a private-repository credential policy."))
        (unless (eq private :false)
          (niwa-propose--refuse 'fork-policy "GitHub did not confirm a forkable public upstream."
                                "Use a public repository that accepts fork pull requests.")))
        (unless (and (member "public_repo" scopes) (member "workflow" scopes)
                   (seq-every-p (lambda (scope) (member scope '("public_repo" "workflow"))) scopes))
        (niwa-propose--refuse 'token-scope "The bot token must have public_repo and workflow only."
                              "Install a classic token with public_repo and workflow in auth-source."))
      ;; shortcut: same-name forks only, add an explicit owner mapping if renamed forks are needed.
        (let* ((expected (concat agent "/" (file-name-nondirectory canonical)))
               (response (niwa-propose--read-github (concat "/repos/" expected) token))
               (fork (nth 2 response))
               (destination (and (hash-table-p fork) (gethash "full_name" fork)))
               (owner (and destination (gethash "owner" fork)))
               (parent (and destination (gethash "parent" fork)))
               (access (and destination (gethash "permissions" fork))))
          (when (and (eq (car response) 404) (eq (gethash "allow_forking" upstream) :false))
            (niwa-propose--refuse 'fork-policy "The upstream does not allow making a fork."
                                  "Choose a forkable upstream."))
          (if (eq (car response) 404)
              (append metadata (list :destination expected :fork-needed t))
            (unless (eq (car response) 200)
              (niwa-propose--refuse 'agent-fork "The forge did not verify the bot's fork."
                                    "Restore access to the bot's same-named fork."))
          (unless (and (niwa-propose--same-name-p expected destination)
                       (eq (gethash "fork" fork) t) (hash-table-p owner)
                       (eql (gethash "id" owner) agent-id)
                       (niwa-propose--same-name-p agent (gethash "login" owner)))
            (niwa-propose--refuse 'agent-fork "The agent's fork of this upstream could not be verified."
                                  "Create the same-named fork in the agent account and give the token access to it."))
          (unless (and (hash-table-p parent) (eql (gethash "id" parent) upstream-id)
                       (niwa-propose--same-name-p canonical (gethash "full_name" parent)))
            (niwa-propose--refuse 'fork-parent "The fork's parent is not the named upstream."
                                  "Provision a fork directly from the configured upstream."))
          (unless (and (hash-table-p access) (eq (gethash "push" access) t))
            (niwa-propose--refuse 'fork-permissions "GitHub did not report write access on the agent's fork."
                                  "Restore the agent token's access to its fork."))
            (append metadata (list :destination expected))))))))

(defun niwa-propose--verify-broker (repository login name email)
  "Verify REPOSITORY and LOGIN at the broker for author NAME and EMAIL."
  (let* ((data (niwa-propose-broker-read repository "check"))
         (reason (and data (gethash "reason" data)))
         (agent (and data (gethash "agent_login" data)))
         (id (and data (gethash "agent_id" data)))
         (fork (and data (gethash "fork" data)))
         (base (and data (gethash "default_branch" data))))
    (unless (and data (eq t (gethash "ok" data))
                 (niwa-propose--same-name-p login agent) (integerp id) (> id 0)
                 (niwa-propose--repository-p fork) (stringp base) (not (string-blank-p base)))
      (niwa-propose--refuse
       (or (and (stringp reason) (intern-soft reason))
           (if (and agent (not (niwa-propose--same-name-p login agent)))
               'wrong-token-owner 'broker-unavailable))
       "The proposal gateway did not verify the configured agent and repository."
       "Check the isolated gateway's GitHub credential, repository policy and health."))
    (list :ok t :message "Propose available" :repository (or (gethash "repository" data) repository)
          :destination fork :default-branch base :account agent :account-id id
          :author-name name :author-email email :committer-name agent
          :committer-email (format "%d+%s@users.noreply.github.com" id agent))))

(defun niwa-propose-with-checked-account (repository function &optional allow-owner)
  "Check REPOSITORY and call host FUNCTION with the success plist and token.
The token is nil on a forge that uses the broker.
Return a refusal plist without calling FUNCTION if any check fails.
ALLOW-OWNER permits the Emacs route to use the owner account without a bot.
FUNCTION must not retain the token, include it in its result, or serialize it."
  (let (token)
    (let ((result
           (catch 'niwa-propose-refusal
             (unless (niwa-propose--repository-p repository)
               (niwa-propose--refuse 'repository "No valid forge upstream was specified."
                                     "Set the proposal upstream to OWNER/REPO."))
             (let* ((broker (niwa-propose-broker-p))
                    (bot (default-value 'niwa-propose-bot-account))
                    (owner (and allow-owner (not broker) (not bot) t))
                    (login (if owner (default-value 'niwa-propose-owner-account) bot))
                   (name (default-value 'niwa-propose-author-name))
                   (email (default-value 'niwa-propose-author-email)))
               (unless (and (stringp login)
                            (string-match-p (concat "\\`" niwa-propose--login-pattern "\\'") login))
                 (if owner
                     (niwa-propose--refuse 'owner-account "The owner forge account is not configured."
                                           "Set niwa-propose-owner-account to the owner's forge login.")
                   (niwa-propose--refuse 'agent-login "The proposal bot account is not configured."
                                         "Set niwa-propose-bot-account to the bot's forge login.")))
               (unless (and (stringp name) (not (string-blank-p name))
                            (not (string-match-p "[<>[:cntrl:]]" name))
                            (stringp email)
                            (string-match-p "\\`[^<>@[:space:][:cntrl:]]+@[^<>@[:space:][:cntrl:]]+\\'" email))
                 (niwa-propose--refuse 'author-identity "The owner's commit identity is missing or invalid."
                                       "Set niwa-propose-author-name and niwa-propose-author-email."))
               (if broker
                   (niwa-propose--verify-broker repository login (string-trim name) email)
                 (setq token (niwa-propose--credential login owner))
                 (unless token
                   (niwa-propose--refuse (if owner 'owner-token 'agent-token)
                                         "No usable token was found for the forge account."
                                         "Add the account token to the configured auth-source entry on the host."))
                 (niwa-propose--verify repository login token (string-trim name) email owner))))))
      (if (plist-get result :ok) (funcall function result token) result))))

(defun niwa-propose-check (repository)
  "Check whether this host's bot can propose to forge REPOSITORY (OWNER/REPO).
Return verified metadata with :ok t and :message, or :reason, :message and
:fix on refusal.  Never return a credential.  Intended for background work."
  (niwa-propose-with-checked-account repository (lambda (result _token) result)))

(defun niwa-propose-workspace-repository (workspace-root)
  "Return the owner-configured proposal upstream for absolute WORKSPACE-ROOT."
  (let* ((root (directory-file-name (expand-file-name workspace-root)))
         (entry (seq-find (lambda (setting)
                            (equal root (directory-file-name (expand-file-name (car setting)))))
                          (default-value 'niwa-propose-workspace-repositories))))
    (cdr entry)))

(defun niwa-propose-check-workspace (workspace-root)
  "Check the owner-configured proposal upstream for absolute WORKSPACE-ROOT."
  (if-let* ((repository (niwa-propose-workspace-repository workspace-root)))
      (niwa-propose-check repository)
      (list :reason 'workspace-repository
            :message "This workspace has no configured proposal upstream."
            :fix "Set its forge OWNER/REPO in niwa-propose-workspace-repositories.")))

(defun niwa-propose-git-environment (repository token)
  "Return a child environment for Git HTTPS to verified REPOSITORY using TOKEN.
Bind `process-environment' only while spawning Git in a host-owned
repository, never while awaiting the child."
  (unless (and (niwa-propose--repository-p repository) (stringp token)
               (or (string-match-p niwa-propose--token-pattern token)
                   (string-match-p niwa-propose--owner-token-pattern token)))
    (error "Invalid proposal Git credential or destination"))
  (let* ((url (format "https://github.com/%s.git" repository))
         (config `(("credential.helper" . "")
                   ("core.askPass" . "")
                   ("http.followRedirects" . "false")
                   ("http.sslVerify" . "true")
                   ("http.extraHeader" . "")
                   (,(concat "http." url ".extraHeader") . ,(concat "Authorization: Bearer " token)))))
    (append
     (list "GIT_CONFIG_NOSYSTEM=1" (concat "GIT_CONFIG_GLOBAL=" null-device)
           "GIT_TERMINAL_PROMPT=0" (format "GIT_CONFIG_COUNT=%d" (length config)))
     (cl-loop for (key . value) in config for index from 0
              collect (format "GIT_CONFIG_KEY_%d=%s" index key)
              collect (format "GIT_CONFIG_VALUE_%d=%s" index value))
     (seq-remove (lambda (entry)
                   (string-match-p
                    "\\`\\(?:GIT_CONFIG[=_]\\|GIT_TRACE\\|GIT_ASKPASS=\\|SSH_ASKPASS=\\|GIT_TERMINAL_PROMPT=\\|GIT_CURL_VERBOSE=\\|GIT_SSL_NO_VERIFY=\\)"
                    entry))
                 process-environment))))

(provide 'niwa-propose-checks)
;;; niwa-propose-checks.el ends here
