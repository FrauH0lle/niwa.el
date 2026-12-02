;;; niwa-forge.el --- Forge methods for proposal and source handling -*- lexical-binding: t -*-

;;; Commentary:
;; Forge-specific protocol and naming.  Callers own checkout, approval and
;; recovery state; methods do not change its representation.

;;; Code:

(require 'cl-lib)
(require 'gnutls)
(require 'seq)
(require 'subr-x)
(require 'url-vars)

;; `mail-utils'
(autoload 'mail-fetch-field "mail-utils")
;; `url'
(autoload 'url-retrieve-synchronously "url")
;; `url-util'
(autoload 'url-hexify-string "url-util")
;; `url-http'
(defvar url-http-end-of-headers)
(defvar url-http-response-status)

(defconst niwa-forge-default-kind 'github
  "Forge kind of the built-in GitHub.com instance.")

(defconst niwa-forge-github-binding
  '("github" "github" "https://github.com")
  "Fixed instance name, kind and base URL of GitHub.com.")

(defvar niwa-forge-binding niwa-forge-github-binding
  "Verified destination of the current host proposal operation.")

(defun niwa-forge-bound-kind ()
  "Return the method kind for the current host proposal."
  (pcase (cadr niwa-forge-binding)
    ("github" 'github) ("gitlab" 'gitlab)))

(defconst niwa-forge--github-instance
  '(:kind github :base-url "https://github.com" :auth-source-host "api.github.com"))

(defcustom niwa-forge-instances nil
  "Host forge instances, as (NAME . PLIST) entries.
GitHub.com is built in as \"github\"; an entry with that name can set its
account options but not its endpoint.  For GitLab supply `:kind' gitlab and
the HTTPS `:base-url', including any installation path.  Optional settings
are `:ca-bundle', `:agent-login', `:auth-source-host', `:owner-credential'
and `:read-credential'.  The last two are auth-source selector plists
with `:user' and optional `:host' and `:port', not credentials.
GitLab bots also need numeric `:agent-id'; `:agent-commit-email' explicitly
selects the commit address for that account."
  :type '(alist :key-type string :value-type plist)
  :group 'niwa)

(defun niwa-forge-instance (name)
  "Return the host configuration of instance NAME, or nil if unknown."
  (let* ((entries (default-value 'niwa-forge-instances))
         (entry (assoc name entries)))
    (unless (assoc name (cdr (member entry entries)))
      (if (equal name "github")
          (append (cdr entry) niwa-forge--github-instance)
        (cdr entry)))))

(defun niwa-forge-canonical-base-url (url)
  "Return canonical HTTPS forge base URL for URL, or nil if invalid."
  (let ((case-fold-search nil))
    (when (and (stringp url)
               (string-match
                (concat "\\`https://\\([A-Za-z0-9][A-Za-z0-9.-]*\\|\\[[A-Fa-f0-9:]+\\]\\)"
                        "\\(?::\\([0-9]+\\)\\)?\\(\\(?:/[A-Za-z0-9._~-]+\\)*/?\\)\\'")
                url))
      (let* ((host (string-remove-suffix "." (downcase (match-string 1 url))))
             (port (and (match-beginning 2) (string-to-number (match-string 2 url))))
             (path (string-remove-suffix "/" (match-string 3 url))))
        (when (and (or (not port) (<= 1 port 65535))
                   (not (seq-intersection (split-string path "/" t) '("." ".."))))
          (concat "https://" host (and port (/= port 443) (format ":%d" port)) path))))))

(defun niwa-forge-instance-binding (name)
  "Return the trusted (NAME KIND BASE-URL) binding, or nil if invalid."
  (let* ((case-fold-search nil)
         (entry (niwa-forge-instance name))
         (kind (plist-get entry :kind))
         (base (niwa-forge-canonical-base-url (plist-get entry :base-url))))
    (cond ((equal name "github")
           (and (eq kind 'github) (equal base (nth 2 niwa-forge-github-binding))
                niwa-forge-github-binding))
          ((and (eq kind 'gitlab) base (stringp name)
                (string-match-p "\\`[a-z0-9][a-z0-9.-]*\\'" name))
           (list name "gitlab" base)))))

(defun niwa-forge-instance-kind (name)
  "Return the method dispatch kind of configured instance NAME."
  (pcase (cadr (niwa-forge-instance-binding name))
    ("github" 'github) ("gitlab" 'gitlab)))

(defun niwa-forge-thread-instance (thread)
  "Return the GitLab instance name THREAD's key starts with, or nil.
GitLab keys are INSTANCE:PATH/merge_requests/N or /issues/N; GitHub keys and
GitHub's reserved names yield nil."
  (let ((case-fold-search nil))
    (when (and (stringp thread)
               (string-match "\\`\\([a-z0-9][a-z0-9.-]*\\):.+/\\(?:merge_requests\\|issues\\)/[1-9][0-9]*\\'" thread)
               (not (member (match-string 1 thread) '("github" "github.com"))))
      (match-string 1 thread))))

(cl-defmethod niwa-forge-repository-p ((_kind (eql gitlab)) name)
  "Return non-nil if NAME is a GitLab project path."
  (and (stringp name)
       (string-match-p "\\`[A-Za-z0-9_][A-Za-z0-9_.-]*\\(?:/[A-Za-z0-9_][A-Za-z0-9_.-]*\\)+\\'" name)))

(defun niwa-forge-handle-p (kind handle)
  "Return non-nil if HANDLE is a complete mention for forge KIND."
  (and (stringp handle)
       (if (eq kind 'gitlab)
           (and (string-match-p "\\`@[A-Za-z0-9_.][A-Za-z0-9_.-]*\\(?:/[A-Za-z0-9_.][A-Za-z0-9_.-]*\\)*\\'" handle)
                (let ((path (split-string (substring handle 1) "/")))
                  (and (<= (length path) 21)
                       (seq-every-p (lambda (part)
                                      (and (<= (length part) 255)
                                           (not (seq-some (lambda (suffix) (string-suffix-p suffix part))
                                                          '("." ".git" ".atom")))))
                                    path))))
         (string-match-p "\\`@[A-Za-z0-9-]+\\'" handle))))

(defconst niwa-forge--github-api-host "api.github.com")
(defconst niwa-forge--github-host "github.com")
(defconst niwa-forge--github-login-pattern "[A-Za-z0-9][A-Za-z0-9-]*")
(defconst niwa-forge--github-token-pattern "\\`ghp_[A-Za-z0-9_]+\\'")
(defconst niwa-forge--github-owner-token-pattern "\\`github_pat_[A-Za-z0-9_]+\\'")

(defun niwa-forge--github-api-url (path)
  "Return the API URL for PATH."
  (concat "https://" niwa-forge--github-api-host path))

(cl-defmethod niwa-forge-auth-source-host ((_kind (eql github)))
  "Return the default credential lookup host."
  niwa-forge--github-api-host)

(cl-defmethod niwa-forge-web-host ((_kind (eql github)))
  "Return the host used for the forge's web and Git URLs."
  niwa-forge--github-host)

(cl-defmethod niwa-forge-git-url ((kind (eql github)) repository)
  "Return the HTTPS Git URL for REPOSITORY on forge KIND."
  (format "https://%s/%s.git" (niwa-forge-web-host kind) repository))

(cl-defmethod niwa-forge-login-p ((_kind (eql github)) login)
  "Return non-nil if LOGIN names a forge account."
  (and (stringp login)
       (string-match-p (concat "\\`" niwa-forge--github-login-pattern "\\'") login)))

(cl-defmethod niwa-forge-token-p ((_kind (eql github)) token owner)
  "Return non-nil if TOKEN has the required format for OWNER or the bot."
  (and (stringp token)
       (string-match-p (if owner niwa-forge--github-owner-token-pattern
                         niwa-forge--github-token-pattern) token)))

(cl-defmethod niwa-forge-committer-email ((_kind (eql github)) id login)
  "Return the forge's noreply address for account ID and LOGIN."
  (format "%d+%s@users.noreply.github.com" id login))

(cl-defmethod niwa-forge-repository-p ((_kind (eql github)) name)
  "Return non-nil if NAME is a GitHub owner/repository identifier."
  (and (stringp name)
       (string-match-p (concat "\\`" niwa-forge--github-login-pattern
                               "/[-A-Za-z0-9_.]+\\'") name)
       (not (member (file-name-nondirectory name) '("." "..")))))

(cl-defmethod niwa-forge-same-name-p ((_kind (eql github)) left right)
  "Return non-nil if GitHub names LEFT and RIGHT match case-insensitively."
  (and (stringp left) (stringp right) (string-equal-ignore-case left right)))

(cl-defmethod niwa-forge-check-account ((kind (eql github)) repository login token author-name author-email owner-p)
  "Verify REPOSITORY and LOGIN using TOKEN for forge KIND.
Return publication metadata.
AUTHOR-NAME and AUTHOR-EMAIL are the verified host author settings.
With OWNER-P, check the owner's own upstream destination."
  (pcase-let* ((`(,status ,scopes ,user) (or (niwa-forge--github-check-read "/user" token)
                                            '(nil nil nil)))
               (agent (and (hash-table-p user) (gethash "login" user)))
               (agent-id (and agent (gethash "id" user))))
    (unless (eq status 200)
      (if (eq status 401)
          (niwa-forge-refuse 'token-rejected "The forge rejected the account token."
                                "Replace the account's token in auth-source.")
        (niwa-forge-refuse 'identity-unavailable "Could not verify the forge account."
                              "Restore authenticated access to the forge.")))
    (unless (niwa-forge-same-name-p kind login agent)
      (niwa-forge-refuse 'wrong-token-owner "The token does not identify the configured forge account."
                            "Use a token belonging to the configured account."))
    (unless (and (integerp agent-id) (> agent-id 0))
      (niwa-forge-refuse 'identity-unavailable "The forge did not report the account ID."
                            "Restore authenticated access to the forge."))
    (let* ((response (niwa-forge--github-check-read (concat "/repos/" repository) token))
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
                                              (niwa-forge-committer-email kind agent-id agent)))))
      (unless (and (niwa-forge-same-name-p kind repository canonical)
                   (integerp upstream-id) (> upstream-id 0)
                   (stringp branch) (not (string-blank-p branch)))
        (niwa-forge-refuse 'upstream-unavailable "GitHub did not verify the named upstream."
                              "Check the upstream name and the agent's read access on GitHub."))
      (unless (and (hash-table-p permissions)
                   (if owner-p (eq (gethash "push" permissions) t)
                     (and (eq (gethash "push" permissions) :false)
                          (eq (gethash "admin" permissions) :false)
                          (not (eq (gethash "maintain" permissions) t)))))
        (when owner-p
          (niwa-forge-refuse 'owner-permissions "The forge did not confirm owner write access."
                                "Give the owner credential Contents and Pull requests write on this repository."))
        (niwa-forge-refuse 'upstream-permissions "The agent has write access or GitHub did not prove otherwise."
                              "Ensure the agent has only read access and GitHub reports its repository permissions."))
      (unless (and (not (eq (gethash "archived" upstream) t))
                   (not (eq (gethash "disabled" upstream) t))
                   (not (eq (gethash "has_pull_requests" upstream) :false))
                   (or owner-p (equal (gethash "pull_request_creation_policy" upstream "all") "all")))
        (niwa-forge-refuse 'pr-policy "The upstream does not allow pull requests from non-collaborators."
                              "Choose an upstream that accepts external fork pull requests."))
      (if owner-p (append metadata (list :destination canonical))
      (let ((private (gethash "private" upstream))
            (owner (gethash "owner" upstream)))
        (when (and (eq private t) (hash-table-p owner)
                   (equal (gethash "type" owner) "Organization")
                   (eq (gethash "allow_forking" upstream) t)
                   (eq (gethash "pull" permissions) t))
          (niwa-forge-refuse 'private-scope "Private organization proposals need broader credentials than the current policy permits."
                                "Use report-only until you explicitly choose a private-repository credential policy."))
        (unless (eq private :false)
          (niwa-forge-refuse 'fork-policy "GitHub did not confirm a forkable public upstream."
                                "Use a public repository that accepts fork pull requests.")))
        (unless (and (member "public_repo" scopes) (member "workflow" scopes)
                   (seq-every-p (lambda (scope) (member scope '("public_repo" "workflow"))) scopes))
        (niwa-forge-refuse 'token-scope "The bot token must have public_repo and workflow only."
                              "Install a classic token with public_repo and workflow in auth-source."))
      ;; shortcut: same-name forks only, add an explicit owner mapping if renamed forks are needed.
        (let* ((expected (concat agent "/" (file-name-nondirectory canonical)))
               (response (niwa-forge--github-check-read (concat "/repos/" expected) token))
               (fork (nth 2 response))
               (destination (and (hash-table-p fork) (gethash "full_name" fork)))
               (owner (and destination (gethash "owner" fork)))
               (parent (and destination (gethash "parent" fork)))
               (access (and destination (gethash "permissions" fork))))
          (when (and (eq (car response) 404) (eq (gethash "allow_forking" upstream) :false))
            (niwa-forge-refuse 'fork-policy "The upstream does not allow making a fork."
                                  "Choose a forkable upstream."))
          (if (eq (car response) 404)
              (append metadata (list :destination expected :fork-needed t))
            (unless (eq (car response) 200)
              (niwa-forge-refuse 'agent-fork "The forge did not verify the bot's fork."
                                    "Restore access to the bot's same-named fork."))
          (unless (and (niwa-forge-same-name-p kind expected destination)
                       (eq (gethash "fork" fork) t) (hash-table-p owner)
                       (eql (gethash "id" owner) agent-id)
                       (niwa-forge-same-name-p kind agent (gethash "login" owner)))
            (niwa-forge-refuse 'agent-fork "The agent's fork of this upstream could not be verified."
                                  "Create the same-named fork in the agent account and give the token access to it."))
          (unless (and (hash-table-p parent) (eql (gethash "id" parent) upstream-id)
                       (niwa-forge-same-name-p kind canonical (gethash "full_name" parent)))
            (niwa-forge-refuse 'fork-parent "The fork's parent is not the named upstream."
                                  "Provision a fork directly from the configured upstream."))
          (unless (and (hash-table-p access) (eq (gethash "push" access) t))
            (niwa-forge-refuse 'fork-permissions "GitHub did not report write access on the agent's fork."
                                  "Restore the agent token's access to its fork."))
            (append metadata (list :destination expected))))))))

(cl-defmethod niwa-forge-git-environment ((kind (eql github)) repository token)
  "Return the Git HTTPS environment for forge KIND, REPOSITORY and TOKEN.
Bind `process-environment' only while spawning Git in a host-owned
repository, never while awaiting the child."
  (unless (and (niwa-forge-repository-p kind repository) (or (niwa-forge-token-p kind token nil)
                   (niwa-forge-token-p kind token t)))
    (error "Invalid proposal Git credential or destination"))
  (let* ((url (niwa-forge-git-url kind repository))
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

(defun niwa-forge-refuse (reason message fix)
  "Return a preflight refusal with REASON, MESSAGE and one FIX."
  (throw 'niwa-propose-refusal (list :reason reason :message message :fix fix)))

(defun niwa-forge--github-check-read (path token)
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
                             (niwa-forge--github-api-url path) t t 5)))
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

(cl-defmethod niwa-forge-publish-request ((_kind (eql github)) method path token &optional payload)
  "Call GitHub METHOD on PATH with TOKEN and optional JSON PAYLOAD.
Return (STATUS . JSON), or stop on a transport or decoding error."
  (let ((default-directory (expand-file-name "~/"))
        (url-request-method method)
        (url-request-data (and payload (encode-coding-string (json-serialize payload) 'utf-8)))
        (url-request-extra-headers
         `(("Accept" . "application/vnd.github+json") ("Content-Type" . "application/json")
           ("Authorization" . ,(concat "Bearer " token)) ("Cache-Control" . "no-cache")
           ("X-GitHub-Api-Version" . "2026-03-10")))
        (url-max-redirections 0) (url-debug nil) (url-automatic-caching nil)
        (gnutls-verify-error t) (network-security-level 'high))
    (or (condition-case nil
            (when-let* ((buffer (url-retrieve-synchronously
                                 (niwa-forge--github-api-url path) t t 10)))
              (unwind-protect
                  (with-current-buffer buffer
                    (let ((status url-http-response-status))
                      (goto-char url-http-end-of-headers)
                      (cons status (when (memq status '(200 201)) (json-parse-buffer)))))
                (kill-buffer buffer)))
          (error nil))
        (niwa-forge-stop 'forge-unavailable "Could not verify the GitHub response."))))

(defun niwa-forge-stop (reason message)
  "Return a stopped result with REASON and MESSAGE."
  (throw 'niwa-propose-stopped (list :status 'stopped :reason reason :message message)))

(defun niwa-forge-git-oid (value)
  "Return VALUE if it is a supported Git object ID, otherwise stop."
  (if (and (stringp value) (string-match-p "\\`[0-9a-f]\\{40\\}\\'" value)) value
    (niwa-forge-stop 'git-object "Could not verify the Git object ID.")))

(defun niwa-forge--github-get (repository path token request)
  "Read PATH under GitHub REPOSITORY using TOKEN and REQUEST, or stop."
  (pcase (funcall request "GET" (concat "/repos/" repository path) token)
    (`(200 . ,data) data)
    (_ (niwa-forge-stop 'forge-unavailable "Could not read current state from GitHub."))))

(defun niwa-forge--github-ref-path (branch)
  "Encode BRANCH for the GitHub git-ref API."
  (concat "/git/ref/heads/" (mapconcat #'url-hexify-string (split-string branch "/") "/")))

(cl-defmethod niwa-forge-branch-tip ((_kind (eql github)) repository branch token request &optional missing-ok)
  "Read REPOSITORY's BRANCH with TOKEN, using REQUEST.
Allow a 404 only if MISSING-OK."
  (pcase (funcall request
          "GET" (concat "/repos/" repository (niwa-forge--github-ref-path branch)) token)
    (`(200 . ,data)
     (unless (equal (gethash "ref" data) (concat "refs/heads/" branch))
       (niwa-forge-stop 'forge-ref "GitHub returned a different branch."))
     (niwa-forge-git-oid (gethash "sha" (gethash "object" data))))
    (`(404 . ,_) (unless missing-ok
                  (niwa-forge-stop 'forge-ref "The upstream default branch is missing.")))
    (_ (niwa-forge-stop 'forge-ref "Could not verify the GitHub branch."))))

(cl-defmethod niwa-forge-source-reference ((_kind (eql github)) metadata source thread)
  "Format the GitHub reference to SOURCE or THREAD based on METADATA."
  (let ((repository (plist-get metadata :repository)))
    (cond (source (format "- Source thread: https://github.com/%s/pull/%d\n" repository source))
          ((and thread (string-match "/issues?/\\([0-9]+\\)\\'" thread))
           (format "- Source thread: https://github.com/%s/issues/%s\n" repository (match-string 1 thread)))
          (t ""))))

(cl-defmethod niwa-forge-find-change-request ((kind (eql github)) metadata branch token request broker-read)
  "Return the open or closed change request for BRANCH on forge KIND.
Authenticate with TOKEN and check the response against METADATA.
Use REQUEST for direct HTTP and BROKER-READ for broker evidence."
  (let* ((repository (plist-get metadata :repository))
         (fork (plist-get metadata :destination))
         (items (if token
                    ;; GitHub filters `head' by the head repository's owner, an organization for owner work.
                    (niwa-forge--github-get
                     repository (concat "/pulls?state=all&per_page=100&head="
                                        (url-hexify-string (concat (car (split-string fork "/")) ":" branch)))
                     token request)
                  (when-let* ((data (funcall broker-read repository "branch_pull_request" :branch branch)))
                    (let ((pr (gethash "pull_request" data)))
                      (if (eq pr :null) [] (vector pr)))))))
    (unless (and (vectorp items) (<= (length items) 1))
      (niwa-forge-stop 'forge-pr "GitHub did not identify a unique PR for this fork branch."))
    (when (> (length items) 0)
      (let* ((pr (aref items 0))
             (head (gethash "head" pr)) (base (gethash "base" pr))
             (number (gethash "number" pr)) (state (gethash "state" pr))
             (title (gethash "title" pr)) (body (gethash "body" pr))
             (closed (gethash "closed_at" pr))
             (merged (gethash "merged_at" pr)))
        (unless (and (integerp number) (> number 0) (member state '("open" "closed"))
                     (stringp title) (stringp body)
                     (eql (gethash "id" (gethash "user" pr)) (plist-get metadata :account-id))
                     (equal (gethash "ref" head) branch)
                     (niwa-forge-same-name-p kind (gethash "full_name" (gethash "repo" head)) fork)
                     (niwa-forge-same-name-p kind (gethash "full_name" (gethash "repo" base)) repository)
                     (or (equal state "open") (and (stringp closed) (or (eq merged :null) (stringp merged))))
                     (stringp (gethash "ref" base)))
          (niwa-forge-stop 'forge-pr "GitHub returned an unexpected PR for the fork branch."))
        (list :number number :state state :head (niwa-forge-git-oid (gethash "sha" head))
              :base (gethash "ref" base) :title title :body body :closed-at closed
              :merged (stringp merged)
              :url (format "https://github.com/%s/pull/%d" repository number))))))

(cl-defmethod niwa-forge-source-anchor
    ((kind (eql github)) repository branch source token request broker-read)
  "Read SOURCE anchors for REPOSITORY and BRANCH on forge KIND.
Use TOKEN and REQUEST on the direct route.
Use BROKER-READ instead of REQUEST on the broker route."
  (let* ((pr (if token
                 (niwa-forge--github-get repository (format "/pulls/%d" source) token request)
               (funcall broker-read repository "pull_request" :number source)))
         (base (and (hash-table-p pr) (gethash "base" pr)))
         (repo (and (hash-table-p base) (gethash "repo" base))))
    (unless (and (hash-table-p repo) (equal (gethash "number" pr) source)
                 (niwa-forge-same-name-p kind (gethash "full_name" repo) repository))
      (niwa-forge-stop 'source-pr "GitHub did not verify the source PR's identity."))
    (pcase (list (gethash "state" pr) (gethash "merged" pr))
      (`("open" :false)
       (let ((head (gethash "head" pr)) (target (gethash "ref" base)))
         (unless (and (hash-table-p head) (stringp target))
           (niwa-forge-stop 'source-pr "The source PR's anchors are incomplete."))
         (list :state 'open :target target
               :head (niwa-forge-git-oid (gethash "sha" head)))))
      (`("closed" :false)
       (niwa-forge-stop 'source-closed "The source PR closed without merging."))
      (`("closed" t)
       (unless (equal (gethash "ref" base) branch)
         (niwa-forge-stop 'source-pr "The source PR did not merge into the current target branch."))
       (list :state 'merged :merge (niwa-forge-git-oid (gethash "merge_commit_sha" pr))))
      (_ (niwa-forge-stop 'source-pr "The source PR's merge state is unknown.")))))

(cl-defmethod niwa-forge-create-fork ((_kind (eql github)) repository token send)
  "Create a fork of REPOSITORY using TOKEN through SEND."
  (let ((status (car (funcall send "POST" (concat "/repos/" repository "/forks")
                              token '((default_branch_only . t))))))
    (cond ((eq status 202) nil)
          ((memq status '(400 401 403 404 422))
           (format "The forge rejected fork creation (HTTP %d)." status))
          (t (niwa-forge-stop 'fork-unknown "The forge did not confirm fork creation.")))))

(cl-defmethod niwa-forge-write-change-request
    ((_kind (eql github)) proposal metadata token open send)
  "Write PROPOSAL using checked METADATA and TOKEN through SEND.
OPEN creates the request instead of editing the recorded one."
  (let* ((repository (plist-get metadata :repository))
         (branch (plist-get proposal :branch))
         (payload `((title . ,(plist-get proposal :title)) (body . ,(plist-get proposal :body)))))
    (when open
      (setq payload (append payload
                            `((head . ,(if (plist-get metadata :owner-p) branch
                                         (concat (plist-get metadata :account) ":" branch)))
                              (base . ,(plist-get metadata :default-branch)))
                            (unless (plist-get metadata :owner-p) '((maintainer_can_modify . :false))))))
    (let ((status (car (funcall send (if open "POST" "PATCH")
                                (concat "/repos/" repository "/pulls"
                                        (unless open (format "/%d" (plist-get (plist-get proposal :expected-change-request) :number))))
                                token payload))))
      (cond ((eq status (if open 201 200)) nil)
            ((memq status '(400 401 403 404 422))
             (format "The forge rejected the change request write (HTTP %d)." status))
            (t (niwa-forge-stop 'pr-unknown "The forge did not confirm the change request write outcome."))))))

(cl-defmethod niwa-forge-thread-parts ((_kind (eql github)) thread &optional repository)
  "Return THREAD's (REPOSITORY KIND NUMBER-TEXT), or nil if it does not match.
When REPOSITORY is supplied, use the publisher's case-insensitive match."
  (let ((case-fold-search (and repository t)))
    (when (string-match
           (concat "\\`github:\\(" (if repository (regexp-quote repository) "[A-Za-z0-9-]+/[A-Za-z0-9_.-]+")
                   "\\)/\\(pull\\|issues\\)/\\([1-9][0-9]*\\)\\'") thread)
      (list (match-string 1 thread)
            (if (equal (match-string 2 thread) "issues") 'issue 'change-request)
            (match-string 3 thread)))))

(cl-defmethod niwa-forge-thread-change-request ((_kind (eql github)) thread)
  "Return the change request number at the end of THREAD, if present."
  (when (string-match "/pull/\\([0-9]+\\)\\'" thread)
    (string-to-number (match-string 1 thread))))

(cl-defmethod niwa-forge-session-thread-p ((_kind (eql github)) thread repository source)
  "Return non-nil if owner-session THREAD matches REPOSITORY and SOURCE."
  (let ((case-fold-search t))
    (string-match-p
     (concat "\\`github:" (regexp-quote repository)
             (if source (format "/pull/%d\\'" source) "/issues/[1-9][0-9]*\\'")) thread)))

(cl-defmethod niwa-forge-source-ref ((_kind (eql github)) number target-start)
  "Return the Git fetch ref for NUMBER, or the default branch for TARGET-START."
  (if (and number (not target-start)) (format "refs/pull/%d/head" number) "HEAD"))

(cl-defmethod niwa-forge-ci-file-p ((_kind (eql github)) path)
  "Return non-nil if PATH changes a forge CI workflow."
  (string-prefix-p ".github/workflows/" path t))

(cl-defmethod niwa-forge-change-request-url-p ((_kind (eql github)) url &optional tool-result)
  "Return non-nil if URL is a canonical change request link.
TOOL-RESULT preserves the HTTPS link recognition of saved tool results."
  (if tool-result (string-match-p "\\`https://[^[:space:]<>]+\\'" url)
    (let ((case-fold-search nil))
      (and (stringp url)
           (string-match-p
            "\\`https://github\\.com/[a-zA-Z0-9-]+/[a-zA-Z0-9._-]+/pull/[1-9][0-9]*\\'" url)
           (not (string-match-p "/\\.\\.?/" url))))))

(defun niwa-forge-gitlab-change-request-url-p (url)
  "Return non-nil if URL is an MR URL on a configured GitLab instance."
  (when (stringp url)
    (let ((case-fold-search nil))
      (seq-some
       (lambda (entry)
         (let* ((binding (niwa-forge-instance-binding (car entry)))
                (prefix (concat (nth 2 binding) "/")))
           (and (equal (cadr binding) "gitlab") (string-prefix-p prefix url)
                (string-match "\\`\\(.+\\)/-/merge_requests/[1-9][0-9]*\\'" (substring url (length prefix)))
                (niwa-forge-repository-p 'gitlab (match-string 1 (substring url (length prefix)))))))
       (default-value 'niwa-forge-instances)))))

(cl-defmethod niwa-forge-published-heading ((_kind (eql github)))
  "Return the heading for a published change request in the transcript."
  "Change request published")

(cl-defmethod niwa-forge-change-request-label ((_kind (eql github)) number)
  "Return the displayed change request label for NUMBER."
  (format "PR #%d" number))

(cl-defmethod niwa-forge-source-p ((_kind (eql github)) source)
  "Return non-nil if SOURCE is this kind's configured instance name."
  (equal source "github"))

(cl-defmethod niwa-forge-dependabot-id ((_kind (eql github)))
  "Return the stable account ID for Dependabot."
  "49699333")

(cl-defmethod niwa-forge-mentions-p ((_kind (eql github)) mentions handle)
  "Return non-nil if MENTIONS includes HANDLE, ignoring case."
  (when (and (vectorp mentions) (stringp handle))
    (let ((folded (downcase handle)))
      (seq-some (lambda (mention)
                  (and (stringp mention) (equal (downcase mention) folded)))
                mentions))))

(cl-defmethod niwa-forge-mentions-p ((_kind (eql gitlab)) mentions handle)
  "Return non-nil if MENTIONS includes the exact complete HANDLE."
  (and (vectorp mentions) (stringp handle) (seq-contains-p mentions handle)))

(provide 'niwa-forge)
;;; niwa-forge.el ends here
