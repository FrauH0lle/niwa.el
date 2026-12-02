;;; niwa-propose-checks.el --- Host checks for forge proposals -*- lexical-binding: t -*-

;;; Commentary:
;; Check the agent's identity and fork using only host-held credentials.

;;; Code:

(require 'auth-source)
(require 'cl-lib)
(require 'niwa-forge)
(require 'niwa-propose-broker)
(require 'niwa-utilities)
(require 'seq)
(require 'subr-x)
(require 'url-http)

(declare-function niwa-forge-gitlab-verify-broker "niwa-forge-gitlab")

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
Each entry pairs an absolute workspace root with (INSTANCE . PROJECT-PATH)."
  :type '(alist :key-type directory :value-type (cons string string))
  :group 'niwa)


(defun niwa-propose--credential (login owner &optional instance-name read-only)
  "Read the host token for LOGIN on INSTANCE-NAME.
Use OWNER or READ-ONLY to select the corresponding owner credential."
  (let* ((instance-name (or instance-name "github"))
        (instance (niwa-forge-instance instance-name))
        (selector (plist-get instance (cond (read-only :read-credential) (owner :owner-credential))))
        (kind (niwa-forge-instance-kind instance-name))
        (host (or (plist-get selector :host) (plist-get instance :auth-source-host)))
        (port (or (plist-get selector :port) "https"))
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
          (let* ((entry (car (auth-source-search :host host :user login :port port
                                                 :require '(:secret) :max 1)))
                 (secret (plist-get entry :secret))
                 (token (if (functionp secret) (funcall secret) secret)))
            (and (niwa-forge-token-p kind token owner) token)))
      (error nil))))

(defconst niwa-propose--broker-refusals
  '((identity-unavailable "Could not verify the forge account." "Restore the gateway's authenticated access to GitHub.")
    (token-rejected "GitHub rejected the gateway's bot token." "Replace the bot token in the gateway's credential volume.")
    (wrong-token-owner "The gateway's token does not identify the configured bot or fork owner."
                       "Use a token belonging to the configured bot account.")
    (token-scope "The bot token must have public_repo and workflow only."
                 "Install a classic token with public_repo and workflow in the gateway's credential volume.")
    (upstream-unavailable "GitHub did not verify the named upstream."
                          "Check the upstream name and the bot's read access on GitHub.")
    (upstream-permissions "The agent has write access or GitHub did not prove otherwise."
                          "Ensure the agent has only read access and GitHub reports its repository permissions.")
    (pr-policy "The upstream does not allow pull requests from non-collaborators."
               "Choose an upstream that accepts external fork pull requests.")
    (private-scope "Private organization proposals need broader credentials than the current policy permits."
                   "Use report-only until you explicitly choose a private-repository credential policy.")
    (fork-policy "GitHub did not confirm a forkable public upstream."
                 "Use a public repository that allows forks and accepts fork pull requests.")
    (agent-fork "The agent's fork of this upstream could not be verified."
                "Make the gateway policy's fork the bot's own fork and give the token access to it.")
    (fork-parent "The fork's parent is not the named upstream." "Provision a fork directly from the configured upstream.")
    (fork-permissions "GitHub did not report write access on the agent's fork."
                      "Restore the gateway token's access to its fork.")
    (base-mismatch "The upstream default branch differs from the gateway's repository policy."
                   "Update the policy's base branch in the gateway configuration."))
  "Refusals the broker's GitHub check reports, with message and fix.")

(defun niwa-propose--verify-broker (repository login name email)
  "Verify REPOSITORY and LOGIN at the broker for author NAME and EMAIL."
  (let* ((data (niwa-propose-broker-read repository "check"))
         (reason (and data (gethash "reason" data)))
         (agent (and data (gethash "agent_login" data)))
         (id (and data (gethash "agent_id" data)))
         (fork (and data (gethash "fork" data)))
         (base (and data (gethash "default_branch" data))))
    (unless (and data (eq t (gethash "ok" data))
                 (niwa-forge-same-name-p niwa-forge-default-kind login agent) (integerp id) (> id 0)
                 (niwa-forge-repository-p niwa-forge-default-kind fork) (stringp base) (not (string-blank-p base)))
      (let ((entry (assq (and (stringp reason) (intern-soft reason)) niwa-propose--broker-refusals)))
        (cond (entry (niwa-forge-refuse (car entry) (nth 1 entry) (nth 2 entry)))
              ((and agent (not (niwa-forge-same-name-p niwa-forge-default-kind login agent)))
               (niwa-forge-refuse 'wrong-token-owner "The gateway's bot is not the configured :agent-login."
                                  "Match :agent-login to the gateway's bot token and repository policy."))
              (t (niwa-forge-refuse 'broker-unavailable "The proposal gateway did not verify the configured agent and repository."
                                    "Check the isolated gateway's GitHub credential, repository policy and health.")))))
    (append
     (list :ok t :message "Propose available" :repository (or (gethash "repository" data) repository)
           :destination fork :default-branch base :account agent :account-id id
           :author-name name :author-email email :committer-name agent
           :committer-email (niwa-forge-committer-email niwa-forge-default-kind id agent))
     (when (eq t (gethash "fork_needed" data)) (list :fork-needed t)))))

(defun niwa-propose-with-checked-account (repository function &optional allow-owner instance-name)
  "Check REPOSITORY and call host FUNCTION with the success plist and token.
The token is nil on a forge that uses the broker.
Return a refusal plist without calling FUNCTION if any check fails.
ALLOW-OWNER permits the Emacs route to use the owner account without a bot.
INSTANCE-NAME defaults to the built-in GitHub instance.
FUNCTION must not retain the token, include it in its result, or serialize it."
  (let* ((instance-name (or instance-name "github"))
         (niwa-forge-binding (niwa-forge-instance-binding instance-name))
         (kind (niwa-forge-bound-kind))
         token)
    (when (eq kind 'gitlab) (require 'niwa-forge-gitlab))
    (let ((result
           (catch 'niwa-propose-refusal
             (unless (and kind (niwa-forge-repository-p kind repository))
               (niwa-forge-refuse 'repository "No valid forge upstream was specified."
                                     "Set a valid project path on a configured forge instance."))
             (let* ((instance (niwa-forge-instance instance-name))
                    (broker (niwa-propose-broker-p instance-name))
                    (bot (plist-get instance :agent-login))
                    (owner (and allow-owner (not broker) (not bot) t))
                    (login (if owner (plist-get (plist-get instance :owner-credential) :user) bot))
                   (name (default-value 'niwa-propose-author-name))
                   (email (default-value 'niwa-propose-author-email)))
               (unless (niwa-forge-login-p kind login)
                 (if owner
                     (niwa-forge-refuse 'owner-account "The owner forge account is not configured."
                                           "Set the owner's :owner-credential selector for this instance in niwa-forge-instances.")
                   (niwa-forge-refuse 'agent-login "The proposal bot account is not configured."
                                         (format "Set :agent-login for %s in niwa-forge-instances." instance-name))))
               (unless (and (stringp name) (not (string-blank-p name))
                            (not (string-match-p "[<>[:cntrl:]]" name))
                            (stringp email)
                            (string-match-p "\\`[^<>@[:space:][:cntrl:]]+@[^<>@[:space:][:cntrl:]]+\\'" email))
                 (niwa-forge-refuse 'author-identity "The owner's commit identity is missing or invalid."
                                       "Set niwa-propose-author-name and niwa-propose-author-email."))
               (if broker
                   (if (eq kind 'gitlab)
                       (niwa-forge-gitlab-verify-broker repository login (string-trim name) email)
                     (niwa-propose--verify-broker repository login (string-trim name) email))
                 (setq token (if (eq kind 'github) (niwa-propose--credential login owner)
                               (niwa-propose--credential login owner instance-name)))
                 (unless token
                   (niwa-forge-refuse (if owner 'owner-token 'agent-token)
                                         "No usable token was found for the forge account."
                                         "Add the account token to the configured auth-source entry on the host."))
                 (niwa-forge-check-account kind repository login token (string-trim name) email owner))))))
      (if (plist-get result :ok) (funcall function result token) result))))

(defun niwa-propose-check (repository &optional instance-name)
  "Check whether this host's bot can propose to forge REPOSITORY (OWNER/REPO).
Return verified metadata with :ok t and :message, or :reason, :message and
:fix on refusal.  Never return a credential.  INSTANCE-NAME defaults to GitHub.
Intended for background work."
  (niwa-propose-with-checked-account repository (lambda (result _token) result) nil instance-name))

(defun niwa-propose-workspace-provisioned-file (root)
  "Return the host-owned path for ROOT's provisioned upstream."
  (file-name-concat niwa-user-dir "provisioned-upstreams"
                    (secure-hash 'sha256 (directory-file-name (expand-file-name root)))))

(defun niwa-propose-workspace-repository (workspace-root)
  "Return the owner-configured proposal upstream for absolute WORKSPACE-ROOT."
  (let* ((root (directory-file-name (expand-file-name workspace-root)))
         (entry (seq-find (lambda (setting)
                            (equal root (directory-file-name (expand-file-name (car setting)))))
                          (default-value 'niwa-propose-workspace-repositories))))
    (let ((target (if entry (cdr entry)
                    (unless (file-remote-p root)
                      (niwa--read-data-file (niwa-propose-workspace-provisioned-file root))))))
      (when (and (consp target) (niwa-forge-instance-binding (car target))
                 (niwa-forge-repository-p (niwa-forge-instance-kind (car target)) (cdr target)))
        target))))

(defun niwa-propose-check-workspace (workspace-root)
  "Check the owner-configured proposal upstream for absolute WORKSPACE-ROOT."
  (if-let* ((target (niwa-propose-workspace-repository workspace-root)))
      (niwa-propose-check (cdr target) (car target))
      (list :reason 'workspace-repository
            :message "This workspace has no configured proposal upstream."
            :fix "Set its (INSTANCE . PROJECT-PATH) in niwa-propose-workspace-repositories.")))

(defun niwa-propose-git-environment (repository token)
  "Return a host Git child environment for REPOSITORY and TOKEN."
  (niwa-forge-git-environment (niwa-forge-bound-kind) repository token))

(provide 'niwa-propose-checks)
;;; niwa-propose-checks.el ends here
