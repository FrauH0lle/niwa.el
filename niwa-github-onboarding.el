;;; niwa-github-onboarding.el --- Owner self-service GitHub App connect -*- lexical-binding: t -*-

;;; Commentary:

;; An owner connects one GitHub repository to a workspace from the browser lobby
;; or Emacs.  All GitHub credentials stay in a host-side helper
;; (connectors/github/connector/onboarding.py) that Emacs drives over stdin and
;; stdout; Emacs and the browser never see the App key, a user token or an
;; installation token.  The helper verifies the GitHub user (device flow), the
;; installation and the repository; this module stores a tokenless binding record,
;; asks the helper for an authorized clone, and creates the ordinary read-only
;; "github" connection for the verified user only.  Replies default to reviewed:
;; an approved one is posted by the signer, never with the watcher's token.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'niwa-workspace)

(declare-function niwa-collaboration--guest "niwa-collaboration-guest" (room peer))
(declare-function niwa-collaboration-host-authority-p "niwa-collaboration-invitation" (room guest))
(declare-function niwa-collaboration--owner-token-proved-p "niwa-collaboration" (room peer frame))
(declare-function niwa-collaboration--peer-credentials "niwa-collaboration" (room peer))
(declare-function niwa-collaboration--request-id-p "niwa-collaboration-guest" (value))
(declare-function niwa-collaboration--send-guarded "niwa-collaboration" (room peer frame))
(declare-function niwa-connections--browser-action "niwa-connector-settings" (workspace frame reply))
(declare-function niwa-connections--browser-connectors "niwa-connector-settings" ())
(declare-function niwa-connections--names "niwa-connector-settings" (workspace))
(declare-function niwa-connections--snapshot "niwa-connector-settings" (workspace connection))
(declare-function niwa-connections--set-enabled "niwa-connector-settings" (workspace connection enabled &optional rev))
(declare-function niwa-connections--instance "niwa-connector-settings" (workspace connection))
(declare-function niwa-connector--instance-phase "niwa-connector" (instance))

(defcustom niwa-github-onboarding-command nil
  "Command (a list of strings) that runs the trusted onboarding helper, or nil.
Run it under an account the agent cannot read, with NIWA_GITHUB_APP_CLIENT_ID
and NIWA_GITHUB_APP_KEY in its environment, for example
\(\"python3\" \"-B\" \"/opt/niwa/github/connector/onboarding.py\")."
  :type '(choice (const :tag "Not configured" nil) (repeat string))
  :group 'niwa)

(defcustom niwa-github-onboarding-app-directory nil
  "Absolute directory for renewed read-only issue tokens, or nil.
Set the same path as NIWA_GITHUB_APP_DIR in the connector's environment."
  :type '(choice (const nil) directory)
  :group 'niwa)

(defvar niwa-github-onboarding--flows (make-hash-table :test #'equal)
  "Pending verification per workspace state directory.  Memory only.")
(defvar niwa-github-onboarding--timers (make-hash-table :test #'equal)
  "Token renewal timers by workspace state directory.")
(defvar niwa-github-onboarding--selections (make-hash-table :test #'equal)
  "Latest repository selection per workspace state directory.  Memory only.
A bind that finishes for any earlier selection is dropped.")
(defvar niwa-github-onboarding--renewals (make-hash-table :test #'equal)
  "Last renewal outcome by workspace state directory.
Each value is (:ok BOOL :at TIME :error TEXT).")

(defun niwa-github-onboarding--file (workspace)
  "Return the binding file of WORKSPACE."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "github-onboarding" "binding.json"))

(defun niwa-github-onboarding--read (workspace)
  "Return WORKSPACE's binding record as a plist, or nil when absent or invalid."
  (let ((file (niwa-github-onboarding--file workspace)))
    (when (file-readable-p file)
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents file)
            (let ((record (json-parse-buffer :object-type 'plist :false-object :json-false :null-object nil)))
              (and (eq (plist-get record :version) 1)
                   (natnump (plist-get (plist-get record :repository) :id))
                   (stringp (plist-get (plist-get record :repository) :full_name))
                   (natnump (plist-get record :installation_id))
                   record)))
        (error nil)))))

(defun niwa-github-onboarding--write (workspace record)
  "Atomically store RECORD for WORKSPACE with owner-only permissions."
  (let* ((file (niwa-github-onboarding--file workspace))
         (temporary (concat file ".tmp")))
    (make-directory (file-name-directory file) t)
    (with-file-modes #o600
      (with-temp-file temporary (insert (json-serialize record))))
    (rename-file temporary file t)))

(defun niwa-github-onboarding-binding (workspace)
  "Return WORKSPACE's verified GitHub binding as a plist, or nil.
Keys: :user-id :user-login :installation-id :repository-id :repository
:bot-login :bot-id :checkout.  The record holds no credential."
  (when-let* ((record (niwa-github-onboarding--read workspace)))
    (list :user-id (plist-get (plist-get record :github_user) :id)
          :user-login (plist-get (plist-get record :github_user) :login)
          :installation-id (plist-get record :installation_id)
          :repository-id (plist-get (plist-get record :repository) :id)
          :repository (plist-get (plist-get record :repository) :full_name)
          :bot-login (plist-get (plist-get record :bot) :login)
          :bot-id (plist-get (plist-get record :bot) :id)
          :checkout (plist-get record :checkout))))

(defun niwa-github-onboarding--run (request callback)
  "Send REQUEST to the helper and call CALLBACK with its reply plist."
  (if (not niwa-github-onboarding-command)
      (funcall callback (list :ok :json-false :error "GitHub connect is not set up on this host"))
    (let* ((output (generate-new-buffer " *niwa-github*" t))
           (errors (generate-new-buffer " *niwa-github-err*" t))
           (timer nil)
           (process (make-process
                     :name "niwa-github-onboarding" :buffer output :noquery t :connection-type 'pipe
                     :command niwa-github-onboarding-command :stderr errors
                     :sentinel
                     (lambda (process _event)
                       (when (and (not (process-live-p process)) (buffer-live-p output))
                         (cancel-timer timer)
                         (let ((reply (with-current-buffer output
                                        (condition-case nil
                                            (json-parse-string (buffer-string) :object-type 'plist
                                                               :false-object :json-false :null-object nil)
                                          (error (list :ok :json-false :error "GitHub helper failed"))))))
                           (kill-buffer output)
                           (kill-buffer errors)
                           (funcall callback reply)))))))
      (setq timer (run-at-time 660 nil (lambda () (when (process-live-p process) (delete-process process)))))
      (process-send-string process (json-serialize request))
      (process-send-eof process))))

(defun niwa-github-onboarding--connection-p (workspace)
  "Return non-nil when WORKSPACE has a \"github\" connection, paused or not."
  (require 'niwa-connector-settings)
  (member "github" (niwa-connections--names workspace)))

(defun niwa-github-onboarding--watching-p (workspace)
  "Return non-nil when WORKSPACE's \"github\" connection is not paused."
  (and (niwa-github-onboarding--connection-p workspace)
       (eq t (gethash "enabled" (cdr (niwa-connections--snapshot workspace "github")) t))))

(defun niwa-github-onboarding--status (workspace)
  "Return the owner-visible state of WORKSPACE as a plist."
  (let ((binding (niwa-github-onboarding-binding workspace))
        (flow (gethash (niwa-workspace-state-dir workspace) niwa-github-onboarding--flows)))
    (list :ok t :configured (if niwa-github-onboarding-command t :json-false)
          :binding (when binding
                     (list :repository (plist-get binding :repository) :user (plist-get binding :user-login)
                           :bot (plist-get binding :bot-login) :checkout (plist-get binding :checkout)))
          :verified (when-let* ((user (plist-get flow :user)))
                      (list :user user :choices (plist-get flow :choices)
                            :installUrl (plist-get flow :install-url)))
          :renewal (gethash (niwa-workspace-state-dir workspace) niwa-github-onboarding--renewals)
          :watching (if (and binding (niwa-github-onboarding--watching-p workspace)) t :json-false))))

(defun niwa-github-onboarding--fail (reply message)
  "Call REPLY with a failure carrying MESSAGE."
  (funcall reply (list :ok :json-false :error message)))

(defun niwa-github-onboarding--begin (workspace reply)
  "Start device verification for WORKSPACE and REPLY with the code to enter."
  (niwa-github-onboarding--run
   '(:op "begin")
   (lambda (result)
     (if (not (eq (plist-get result :ok) t))
         (funcall reply result)
       (puthash (niwa-workspace-state-dir workspace)
                (list :device-code (plist-get result :device_code)
                      :expires (+ (float-time) (plist-get result :expires_in))
                      :next (+ (float-time) (plist-get result :interval))
                      :install-url (plist-get result :install_url))
                niwa-github-onboarding--flows)
       (funcall reply (list :ok t :userCode (plist-get result :user_code)
                            :verificationUri (plist-get result :verification_uri)
                            :installUrl (plist-get result :install_url)
                            :interval (plist-get result :interval)))))))

(defun niwa-github-onboarding--poll (workspace reply)
  "Check in WORKSPACE whether the owner finished GitHub's device authorization.
Call REPLY with the result."
  (let* ((key (niwa-workspace-state-dir workspace))
         (flow (gethash key niwa-github-onboarding--flows)))
    (cond
     ((or (null (plist-get flow :device-code)) (> (float-time) (plist-get flow :expires)))
      (remhash key niwa-github-onboarding--flows)
      (niwa-github-onboarding--fail reply "Verification expired. Start again"))
     ((< (float-time) (plist-get flow :next)) (funcall reply (list :ok t :status "pending")))
     (t (niwa-github-onboarding--run
         (list :op "poll" :device_code (plist-get flow :device-code))
         (lambda (result)
           (let ((status (plist-get result :status)))
             (cond
              ((not (eq (plist-get result :ok) t)) (funcall reply result))
              ((equal status "pending")
               (plist-put flow :next (+ (float-time) (or (plist-get result :interval) 5)))
               (funcall reply (list :ok t :status "pending")))
              ((equal status "ok")
               ;; The device code is spent; only the verified facts remain.
               (puthash key (list :user (plist-get result :user) :choices (plist-get result :choices)
                                  :install-url (plist-get flow :install-url)
                                  :expires (+ (float-time) 900))
                        niwa-github-onboarding--flows)
               (funcall reply (append (list :status "ok") (niwa-github-onboarding--status workspace))))
              (t (remhash key niwa-github-onboarding--flows)
                 (funcall reply (list :ok t :status status)))))))))))

(defun niwa-github-onboarding--select (workspace frame reply)
  "Bind the verified user's chosen repository from FRAME in WORKSPACE."
  (let* ((key (niwa-workspace-state-dir workspace))
         (flow (gethash key niwa-github-onboarding--flows))
         (selection (list nil))
         (installation (plist-get frame :installation))
         (repository (plist-get frame :repository))
         (choice (cl-find-if (lambda (row) (and (equal (plist-get row :installation_id) installation)
                                                (equal (plist-get row :repository_id) repository)))
                             (plist-get flow :choices))))
    (cond
     ((niwa-github-onboarding--read workspace)
      (niwa-github-onboarding--fail reply "A repository is already connected. Disconnect it first"))
     ((or (null choice) (> (float-time) (or (plist-get flow :expires) 0)))
      (niwa-github-onboarding--fail reply "Choose a repository GitHub verified for you"))
     (t (puthash key selection niwa-github-onboarding--selections)
        (niwa-github-onboarding--run
         (list :op "bind" :installation_id installation :repository_id repository)
         (lambda (result)
           (cond
            ;; A later selection, or a binding made meanwhile, wins; this result is stale.
            ((or (not (eq selection (gethash key niwa-github-onboarding--selections)))
                 (niwa-github-onboarding--read workspace))
             (niwa-github-onboarding--fail reply "Another selection replaced this one"))
            ((not (eq (plist-get result :ok) t)) (funcall reply result))
            ((> (length (plist-get result :gaps)) 0)
             (funcall reply (list :ok t :status "gaps" :gaps (vconcat (plist-get result :gaps)))))
            (t (niwa-github-onboarding--write
                workspace
                (let ((name (plist-get (plist-get result :repository) :full_name)))
                  (append
                   (list :version 1 :github_user (plist-get flow :user) :installation_id installation
                         :repository (list :id repository :full_name name)
                         :bot (plist-get result :bot) :bound_at (format-time-string "%FT%TZ" nil t)
                         :bind_id (secure-hash 'sha256 (format "%s%s" (float-time) (random))))
                   (when-let* ((checkout (niwa-github-onboarding--adopt-checkout workspace name)))
                     (list :checkout checkout)))))
               (remhash key niwa-github-onboarding--flows)
               (funcall reply (niwa-github-onboarding--status workspace))))))))))

(defun niwa-github-onboarding--binding-request (workspace)
  "Return the helper's view of WORKSPACE's binding, or nil."
  (when-let* ((record (niwa-github-onboarding--read workspace)))
    (list :installation_id (plist-get record :installation_id)
          :repository_id (plist-get (plist-get record :repository) :id)
          :full_name (plist-get (plist-get record :repository) :full_name))))

(defun niwa-github-onboarding--current-p (workspace bind-id)
  "Return non-nil while WORKSPACE is still bound as BIND-ID.
A helper reply that finishes after a disconnect or a new binding is stale."
  (when-let* ((record (niwa-github-onboarding--read workspace)))
    (equal bind-id (plist-get record :bind_id))))

(defun niwa-github-onboarding--adopt-checkout (workspace full-name)
  "Return checkout metadata for an existing checkout of FULL-NAME in WORKSPACE.
Return nil unless the workspace root is a Git work tree whose origin is that
repository, so a reconnected owner does not clone over files already there."
  (let* ((root (directory-file-name (expand-file-name (niwa-workspace-root workspace))))
         (default-directory (file-name-as-directory root))
         ;; Only the root itself: not a symlinked root, and a `.git' that does not lead elsewhere.
         (contained (and (not (file-symlink-p root))
                         (equal (file-truename (expand-file-name ".git" root))
                                (expand-file-name ".git" (file-truename root)))))
         (url (with-temp-buffer
                (and contained (file-directory-p ".git")
                     (zerop (process-file "git" nil t nil "remote" "get-url" "origin"))
                     (string-trim (buffer-string)))))
         (head (with-temp-buffer
                 (and url (zerop (process-file "git" nil t nil "rev-parse" "HEAD"))
                      (string-trim (buffer-string))))))
    (when (and head (string-match-p "\\`[0-9a-f]\\{40,64\\}\\'" head)
               (string-match (concat "\\`https://github\\.com/" (regexp-quote full-name) "\\(?:\\.git\\)?\\'") url))
      (list :path root :status "ready" :head head))))

(defconst niwa-github-onboarding--checkout-script
  "set -e
cd \"$1\"
git init -q -b \"$4\"
trap 'rm -rf .git' EXIT
git fetch -q \"$2\" '+refs/heads/*:refs/remotes/origin/*'
test \"$(git rev-parse \"origin/$4\")\" = \"$5\"
if git ls-tree --name-only \"origin/$4\" | grep -qx .niwa; then exit 4; fi
git remote add origin \"$3\"
git checkout -q -B \"$4\" \"origin/$4\" --
git branch -q --set-upstream-to=\"origin/$4\"
printf '\\n/.niwa/\\n' >> .git/info/exclude
trap - EXIT"
  "Shell script that checks a verified bundle out into an empty workspace root.
Arguments: root, bundle, plain origin URL, branch, expected HEAD.  A failure
removes the `.git' it created and replaces no existing file.")

(defun niwa-github-onboarding--checkout (destination full-name result callback)
  "Check out RESULT's bundle into DESTINATION as the current user.
Call CALLBACK with nil, or with a message when nothing was checked out.  The
helper holds the token and cannot write the workspace, so the clone arrives as a
code-only bundle; the origin stays the plain https URL of FULL-NAME.  The bundle
is removed either way."
  (let* ((bundle (plist-get result :bundle)) (head (plist-get result :head)) (branch (plist-get result :branch))
         (problem
          (cond
           ((not (and (stringp bundle) (string-match-p "/clone-[^/]*\\.bundle\\'" bundle)
                      (file-regular-p bundle) (not (file-symlink-p bundle))))
            "The GitHub helper returned no usable checkout")
           ((not (and (stringp head) (string-match-p "\\`[0-9a-f]\\{40,64\\}\\'" head)
                      (stringp branch) (string-match-p "\\`[A-Za-z0-9_][A-Za-z0-9._/-]*\\'" branch)))
            "The GitHub helper returned an unusable revision")
           ((seq-difference (directory-files destination nil directory-files-no-dot-files-regexp) '(".niwa"))
            "The workspace already has files, so nothing was checked out"))))
    (if problem
        (progn (when (stringp bundle) (ignore-errors (delete-file bundle))) (funcall callback problem))
      (make-process
       :name "niwa-github-checkout" :noquery t :connection-type 'pipe
       :command (list "sh" "-c" niwa-github-onboarding--checkout-script "niwa-checkout" destination bundle
                      (format "https://github.com/%s.git" full-name) branch head)
       :sentinel (lambda (process _event)
                   (unless (process-live-p process)
                     (ignore-errors (delete-file bundle))
                     (funcall callback (unless (zerop (process-exit-status process))
                                         "The repository could not be checked out here. Nothing was replaced."))))))))

(defun niwa-github-onboarding--clone (workspace reply)
  "Clone the bound repository into WORKSPACE through the helper.
Call REPLY with the new status.  A result that arrives after a disconnect or a
new binding is dropped."
  ;; The checkout is the workspace root itself, so tasks, worktrees and publication share it.
  (let* ((request (niwa-github-onboarding--binding-request workspace))
         (bind-id (plist-get (niwa-github-onboarding--read workspace) :bind_id))
         (destination (directory-file-name (expand-file-name (niwa-workspace-root workspace))))
         (stale (lambda () (not (niwa-github-onboarding--current-p workspace bind-id)))))
    (cond
     ((null request) (niwa-github-onboarding--fail reply "Connect a repository first"))
     ((plist-get (niwa-github-onboarding--read workspace) :checkout)
      (niwa-github-onboarding--fail reply "The repository is already checked out"))
     (t (niwa-github-onboarding--run
         (list :op "clone" :binding request)
         (lambda (result)
           (cond
            ((not (eq (plist-get result :ok) t)) (funcall reply result))
            ((funcall stale)
             (when (stringp (plist-get result :bundle)) (ignore-errors (delete-file (plist-get result :bundle))))
             (niwa-github-onboarding--fail reply "Disconnected while cloning. Nothing was checked out"))
            (t (niwa-github-onboarding--checkout
                destination (plist-get request :full_name) result
                (lambda (failure)
                  (cond
                   (failure (niwa-github-onboarding--fail reply failure))
                   ((funcall stale)
                    (niwa-github-onboarding--fail reply "Disconnected while cloning"))
                   (t (niwa-github-onboarding--write
                       workspace (plist-put (niwa-github-onboarding--read workspace) :checkout
                                            (list :path destination :status "ready"
                                                  :head (plist-get result :head))))
                      (funcall reply (niwa-github-onboarding--status workspace))))))))))))))

(defun niwa-github-onboarding-renew (workspace &optional callback)
  "Refresh WORKSPACE's read-only issue token through the helper.
Record the outcome for the status and call CALLBACK with the helper's reply."
  (let ((request (niwa-github-onboarding--binding-request workspace))
        (bind-id (plist-get (niwa-github-onboarding--read workspace) :bind_id))
        (key (niwa-workspace-state-dir workspace)))
    (if (not (and request niwa-github-onboarding-app-directory))
        (when callback (niwa-github-onboarding--fail callback "No GitHub binding or token directory"))
      (niwa-github-onboarding--run
       (list :op "renew" :binding request :directory niwa-github-onboarding-app-directory)
       (lambda (result)
         (if (not (niwa-github-onboarding--current-p workspace bind-id))
             ;; A disconnect or new binding arrived meanwhile: leave no state, restart nothing.
             (when callback
               (niwa-github-onboarding--fail callback "Disconnected while renewing. Nothing was started"))
           (puthash key (append (list :ok (if (eq (plist-get result :ok) t) t :json-false)
                                      :at (format-time-string "%FT%TZ" nil t))
                                (when-let* ((err (plist-get result :error))) (list :error err)))
                    niwa-github-onboarding--renewals)
           (when callback (funcall callback result))))))))

(defun niwa-github-onboarding--arm (workspace)
  "Renew WORKSPACE's issue token every 20 minutes until disconnected."
  (let ((key (niwa-workspace-state-dir workspace)))
    (unless (gethash key niwa-github-onboarding--timers)
      (puthash key (run-at-time 1200 1200 #'niwa-github-onboarding-renew workspace)
               niwa-github-onboarding--timers))))

;;;###autoload
(defun niwa-github-onboarding-resume (workspace)
  "Resume renewal for WORKSPACE's bound, watched repository after restart."
  (when (and (niwa-github-onboarding--read workspace) niwa-github-onboarding-app-directory
             (niwa-github-onboarding--watching-p workspace))
    (niwa-github-onboarding-renew workspace)
    (niwa-github-onboarding--arm workspace)))

(defun niwa-github-onboarding--watch (workspace frame reply)
  "Create the read-only connection for the verified user in WORKSPACE.
FRAME may carry the owner's `:accept' digest; call REPLY with the result."
  (require 'niwa-connector-settings)
  (let* ((binding (niwa-github-onboarding-binding workspace))
         (connector (seq-find (lambda (row) (equal (plist-get row :name) "github"))
                              (niwa-connections--browser-connectors)))
         (bind-id (plist-get (niwa-github-onboarding--read workspace) :bind_id))
         (values (make-hash-table :test #'equal)))
    (cond
     ((null binding) (niwa-github-onboarding--fail reply "Connect a repository first"))
     ((not (and connector niwa-github-onboarding-app-directory))
      (niwa-github-onboarding--fail reply "This host has no GitHub connector or token directory"))
     (t
      (puthash "repository" (plist-get binding :repository) values)
      (puthash "allow_users" (vector (plist-get binding :user-id)) values)
      ;; The watcher's token stays read-only.  A reply needs the owner's approval of its exact
      ;; text, and then posts through the signer with a token minted for that one call.
      (let ((outbox (make-hash-table :test #'equal)))
        (puthash "reply_permission" "reviewed" outbox)
        (puthash "outbox" outbox values))
      ;; The connector's first probe needs a valid token, so create only after a renewal succeeds.
      (niwa-github-onboarding-renew
       workspace
       (lambda (result)
         (if (not (eq (plist-get result :ok) t))
             (funcall reply result)
           (niwa-github-onboarding--arm workspace)
           (if (niwa-github-onboarding--connection-p workspace)
               ;; Reauthorised after a disconnect: the paused connection keeps its Inbox history,
               ;; takes the verified settings, and only then runs again.
               (niwa-connections--browser-action
                workspace (list :name "github" :action "save" :values values :accept (plist-get frame :accept)
                                :rev (car (niwa-connections--snapshot workspace "github")))
                (lambda (saved)
                  (cond
                   ((not (eq (plist-get saved :ok) t)) (funcall reply saved))
                   ((not (niwa-github-onboarding--current-p workspace bind-id))
                    (niwa-github-onboarding--fail reply "Disconnected meanwhile. Watching stays paused"))
                   (t (condition-case err
                        (progn (niwa-connections--set-enabled workspace "github" t) (funcall reply saved))
                      (error (niwa-github-onboarding--fail reply (error-message-string err))))))))
             (niwa-connections--browser-action
              workspace (list :connector "github" :name "github" :action "create" :values values
                              :schema (plist-get connector :schema) :accept (plist-get frame :accept))
              reply)))))))))

(defun niwa-github-onboarding--pause (workspace)
  "Stop WORKSPACE's \"github\" watcher and keep it stopped across restarts.
Signal unless the watcher is saved as paused and no longer reading."
  (when (niwa-github-onboarding--connection-p workspace)
    (niwa-connections--set-enabled workspace "github" nil)
    (when-let* ((instance (niwa-connections--instance workspace "github")))
      (unless (eq 'stopping (niwa-connector--instance-phase instance))
        (error "The watcher is still running")))))

(defun niwa-github-onboarding--disconnect (workspace reply)
  "Pause WORKSPACE's watcher, then forget its binding and call REPLY.
The checkout, tasks and Inbox history stay.  If the watcher cannot be paused,
nothing is forgotten and REPLY gets the failure."
  (let ((key (niwa-workspace-state-dir workspace))
        (failure (condition-case err (progn (niwa-github-onboarding--pause workspace) nil)
                   (error (error-message-string err)))))
    (if failure
        (niwa-github-onboarding--fail
         reply (format "Could not pause watching: %s. Nothing was disconnected." failure))
      (when-let* ((timer (gethash key niwa-github-onboarding--timers))) (cancel-timer timer))
      (remhash key niwa-github-onboarding--timers)
      (remhash key niwa-github-onboarding--renewals)
      (remhash key niwa-github-onboarding--flows)
      (delete-file (niwa-github-onboarding--file workspace))
      (funcall reply (append (list :remains "Watching is paused. The checkout, tasks and history stay.")
                             (niwa-github-onboarding--status workspace))))))

(defun niwa-github-onboarding-act (workspace frame reply)
  "Apply the owner-authorized FRAME in WORKSPACE and call REPLY with a plist."
  (condition-case err
      (pcase (plist-get frame :action)
        ("status" (funcall reply (niwa-github-onboarding--status workspace)))
        ("begin" (niwa-github-onboarding--begin workspace reply))
        ("poll" (niwa-github-onboarding--poll workspace reply))
        ("select" (niwa-github-onboarding--select workspace frame reply))
        ("clone" (niwa-github-onboarding--clone workspace reply))
        ("watch" (niwa-github-onboarding--watch workspace frame reply))
        ("disconnect" (niwa-github-onboarding--disconnect workspace reply))
        (_ (niwa-github-onboarding--fail reply "Unknown GitHub action")))
    (error (niwa-github-onboarding--fail reply (error-message-string err)))))

(defun niwa-github-onboarding-lobby-frame (lobby peer frame)
  "Handle a `github-onboarding' FRAME from PEER in LOBBY.
Binding a GitHub App changes host-wide credentials, so it needs host authority."
  (when-let* ((guest (niwa-collaboration--guest lobby peer))
              ((niwa-collaboration-host-authority-p lobby guest))
              ((niwa-collaboration--owner-token-proved-p lobby peer frame))
              (token (nth 1 (niwa-collaboration--peer-credentials lobby peer)))
              (req (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p req)))
    (niwa-github-onboarding-act
     (plist-get lobby :workspace) frame
     (lambda (result)
       ;; A helper call may finish after the guest leaves or the link rotates.
       (when (and (eq guest (niwa-collaboration--guest lobby peer))
                  (equal token (nth 1 (niwa-collaboration--peer-credentials lobby peer))))
         (niwa-collaboration--send-guarded
          lobby peer (append (list :t "github-onboarding" :reqId req :action (plist-get frame :action))
                             result)))))))

(provide 'niwa-github-onboarding)
;;; niwa-github-onboarding.el ends here
