;;; niwa-propose-checks.el --- Host checks for forge proposals -*- lexical-binding: t -*-

;;; Commentary:
;; Check the agent's identity and fork using only host-held credentials.

;;; Code:

(require 'auth-source)
(require 'cl-lib)
(require 'niwa-forge)
(require 'niwa-propose-broker)
(require 'seq)
(require 'subr-x)
(require 'url-http)

(defcustom niwa-propose-bot-account nil
  "Forge login of the optional dedicated proposal bot account."
  :type '(choice (const nil) string)
  :group 'niwa)

(defcustom niwa-propose-owner-account nil
  "Forge login of the owner account used when no proposal bot is configured."
  :type '(choice (const nil) string)
  :group 'niwa)

(defcustom niwa-propose-auth-source-host
  (niwa-forge-auth-source-host niwa-forge-default-kind)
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
            (and (niwa-forge-token-p niwa-forge-default-kind token owner) token)))
      (error nil))))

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
      (niwa-forge-refuse
       (or (and (stringp reason) (intern-soft reason))
           (if (and agent (not (niwa-forge-same-name-p niwa-forge-default-kind login agent)))
               'wrong-token-owner 'broker-unavailable))
       "The proposal gateway did not verify the configured agent and repository."
       "Check the isolated gateway's GitHub credential, repository policy and health."))
    (list :ok t :message "Propose available" :repository (or (gethash "repository" data) repository)
          :destination fork :default-branch base :account agent :account-id id
          :author-name name :author-email email :committer-name agent
          :committer-email (niwa-forge-committer-email niwa-forge-default-kind id agent))))

(defun niwa-propose-with-checked-account (repository function &optional allow-owner)
  "Check REPOSITORY and call host FUNCTION with the success plist and token.
The token is nil on a forge that uses the broker.
Return a refusal plist without calling FUNCTION if any check fails.
ALLOW-OWNER permits the Emacs route to use the owner account without a bot.
FUNCTION must not retain the token, include it in its result, or serialize it."
  (let (token)
    (let ((result
           (catch 'niwa-propose-refusal
             (unless (niwa-forge-repository-p niwa-forge-default-kind repository)
               (niwa-forge-refuse 'repository "No valid forge upstream was specified."
                                     "Set the proposal upstream to OWNER/REPO."))
             (let* ((broker (niwa-propose-broker-p))
                    (bot (default-value 'niwa-propose-bot-account))
                    (owner (and allow-owner (not broker) (not bot) t))
                    (login (if owner (default-value 'niwa-propose-owner-account) bot))
                   (name (default-value 'niwa-propose-author-name))
                   (email (default-value 'niwa-propose-author-email)))
               (unless (niwa-forge-login-p niwa-forge-default-kind login)
                 (if owner
                     (niwa-forge-refuse 'owner-account "The owner forge account is not configured."
                                           "Set niwa-propose-owner-account to the owner's forge login.")
                   (niwa-forge-refuse 'agent-login "The proposal bot account is not configured."
                                         "Set niwa-propose-bot-account to the bot's forge login.")))
               (unless (and (stringp name) (not (string-blank-p name))
                            (not (string-match-p "[<>[:cntrl:]]" name))
                            (stringp email)
                            (string-match-p "\\`[^<>@[:space:][:cntrl:]]+@[^<>@[:space:][:cntrl:]]+\\'" email))
                 (niwa-forge-refuse 'author-identity "The owner's commit identity is missing or invalid."
                                       "Set niwa-propose-author-name and niwa-propose-author-email."))
               (if broker
                   (niwa-propose--verify-broker repository login (string-trim name) email)
                 (setq token (niwa-propose--credential login owner))
                 (unless token
                   (niwa-forge-refuse (if owner 'owner-token 'agent-token)
                                         "No usable token was found for the forge account."
                                         "Add the account token to the configured auth-source entry on the host."))
                 (niwa-forge-check-account niwa-forge-default-kind repository login token (string-trim name) email owner))))))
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
  "Return a host Git child environment for REPOSITORY and TOKEN."
  (niwa-forge-git-environment niwa-forge-default-kind repository token))

(provide 'niwa-propose-checks)
;;; niwa-propose-checks.el ends here
