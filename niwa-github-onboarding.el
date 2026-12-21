;;; niwa-github-onboarding.el --- Owner self-service GitHub App connect -*- lexical-binding: t -*-

;;; Commentary:

;; An owner connects GitHub repositories to a workspace from the browser lobby
;; or Emacs, each one independently.  All GitHub credentials stay in a host-side
;; helper (connectors/github/connector/onboarding.py) that Emacs drives over
;; stdin and stdout; Emacs and the browser never see the App key, a user token
;; or an installation token.  The helper verifies the GitHub user (device flow),
;; the installation and the repository.  This module stores one tokenless
;; binding record per immutable repository ID, asks the helper for an authorized
;; clone into the workspace's direct child `github-ID', and creates the ordinary
;; read-only connection `github-ID' for the verified user only.  Replies default
;; to reviewed: an approved one is posted by the plugin's publish helper, never
;; with the watcher's token.  The workspace root itself is never a checkout.
;;
;;   state/github-onboarding/ID/binding.json   record, with its `bind_id' generation
;;   github-ID/                                 checkout
;;   connections/github-ID.json                 connection, which records `bind_id'
;;
;; A connection is managed only while its config records the binding's current
;; generation, so a manually installed connection never matches by name.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'niwa-workspace)
(require 'niwa-workspace-writer)

;; `niwa-collaboration'
(declare-function niwa-collaboration--owner-token-proved-p "niwa-collaboration" (room peer frame))
(declare-function niwa-collaboration--peer-credentials "niwa-collaboration" (room peer))
(declare-function niwa-collaboration--send-guarded "niwa-collaboration" (room peer frame))

;; `niwa-collaboration-guest'
(declare-function niwa-collaboration--guest "niwa-collaboration-guest" (room peer))
(declare-function niwa-collaboration--request-id-p "niwa-collaboration-guest" (value))

;; `niwa-collaboration-invitation'
(declare-function niwa-collaboration-host-authority-p "niwa-collaboration-invitation" (room guest))

;; `niwa-connector'
(declare-function niwa-connector--inbox-reading-p "niwa-connector" (instance))
(declare-function niwa-connector--installed-root "niwa-connector" (name))
(declare-function niwa-connector--instance-phase "niwa-connector" (instance))
(declare-function niwa-connector--instance-poll-health "niwa-connector" (instance))
(declare-function niwa-connector--instance-process "niwa-connector" (instance))
(declare-function niwa-connector-package-root "niwa-connector" (package))
(defvar niwa-connector-status-changed-functions)

;; `niwa-connector-settings'
(declare-function niwa-connections--browser-action "niwa-connector-settings" (workspace frame reply))
(declare-function niwa-connections--browser-connectors "niwa-connector-settings" ())
(declare-function niwa-connections--instance "niwa-connector-settings" (workspace connection))
(declare-function niwa-connections--names "niwa-connector-settings" (workspace))
(declare-function niwa-connections--set-enabled "niwa-connector-settings" (workspace connection enabled &optional rev))
(declare-function niwa-connections--snapshot "niwa-connector-settings" (workspace connection))
(declare-function niwa-connections--status "niwa-connector-settings" (workspace connection))
(defvar niwa-connections--bind-id)

;; `niwa-workspace-inbox'
(declare-function niwa-workspace-inbox-accepted-settings "niwa-workspace-inbox" (workspace))

;; `niwa-worktree'
(declare-function niwa-worktree-repository-root "niwa-worktree" (directory))
(declare-function niwa-worktree-task-registered-p "niwa-worktree" (root directory task-id))

(defcustom niwa-github-onboarding-command nil
  "Command (a list of strings) that runs the onboarding helper, or nil.
Niwa runs it as its own user.  Put NIWA_GITHUB_APP_CLIENT_ID and
NIWA_GITHUB_APP_KEY in its environment, for example with `env'.  Its last
element names onboarding.py; the same command with publish.py posts approved
replies and draft pull requests for the connector."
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
  "Token renewal timers by (STATE-DIRECTORY . REPOSITORY-ID).")
(defvar niwa-github-onboarding--selections (make-hash-table :test #'equal)
  "Latest repository selection by (STATE-DIRECTORY . REPOSITORY-ID).  Memory only.
A bind that finishes for any earlier selection is dropped.")
(defvar niwa-github-onboarding--renewals (make-hash-table :test #'equal)
  "Last renewal outcome by (STATE-DIRECTORY . REPOSITORY-ID).
Each value is (:ok BOOL :at TIME :error TEXT).")

(defun niwa-github-onboarding--key (workspace id)
  "Return the hash key of repository ID in WORKSPACE."
  (cons (niwa-workspace-state-dir workspace) id))

(defun niwa-github-onboarding--name (id)
  "Return the connection and checkout name of repository ID."
  (format "github-%d" id))

(defun niwa-github-onboarding--id (connection)
  "Return the repository ID a CONNECTION name stands for, or nil."
  (when (string-match "\\`github-\\([1-9][0-9]*\\)\\'" connection)
    (string-to-number (match-string 1 connection))))

(defun niwa-github-onboarding--checkout-path (workspace id)
  "Return the direct child of WORKSPACE's root that holds repository ID."
  (file-name-concat (directory-file-name (expand-file-name (niwa-workspace-root workspace)))
                    (niwa-github-onboarding--name id)))

(defun niwa-github-onboarding--directory (workspace id)
  "Return the state directory of repository ID's binding in WORKSPACE."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "github-onboarding"
                    (number-to-string id)))

(defun niwa-github-onboarding--file (workspace id)
  "Return the binding file of repository ID in WORKSPACE."
  (file-name-concat (niwa-github-onboarding--directory workspace id) "binding.json"))

(defun niwa-github-onboarding--ids (workspace)
  "Return the repository IDs with a binding directory in WORKSPACE."
  (let ((directory (file-name-directory (directory-file-name (niwa-github-onboarding--directory workspace 1)))))
    (when (file-directory-p directory)
      (sort (mapcar #'string-to-number (directory-files directory nil "\\`[1-9][0-9]*\\'")) #'<))))

(defun niwa-github-onboarding--read (workspace id)
  "Return repository ID's binding plist in WORKSPACE, or nil if absent or invalid."
  (let ((file (niwa-github-onboarding--file workspace id)))
    (when (file-readable-p file)
      (condition-case nil
          (with-temp-buffer
            (insert-file-contents file)
            (let ((record (json-parse-buffer :object-type 'plist :false-object :json-false :null-object nil)))
              (and (eq (plist-get record :version) 1)
                   (eql id (plist-get (plist-get record :repository) :id))
                   (stringp (plist-get (plist-get record :repository) :full_name))
                   (natnump (plist-get record :installation_id))
                   record)))
        (error nil)))))

(defun niwa-github-onboarding--write (workspace record)
  "Atomically store RECORD for WORKSPACE with owner-only permissions."
  (let* ((file (niwa-github-onboarding--file workspace (plist-get (plist-get record :repository) :id)))
         (temporary (concat file ".tmp")))
    (make-directory (file-name-directory file) t)
    (with-file-modes #o600
      (with-temp-file temporary (insert (json-serialize record))))
    (rename-file temporary file t)))

(defun niwa-github-onboarding-binding (workspace id)
  "Return repository ID's verified GitHub binding in WORKSPACE as a plist, or nil.
Keys: :user-id :user-login :installation-id :repository-id :repository
:bot-login :bot-id :checkout.  The record holds no credential."
  (when-let* ((record (niwa-github-onboarding--read workspace id)))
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
           (timer nil) (done nil)
           (finish (lambda (reply)
                     (unless done
                       (setq done t)
                       (when timer (cancel-timer timer))
                       (when (buffer-live-p output) (kill-buffer output))
                       (when (buffer-live-p errors) (kill-buffer errors))
                       (funcall callback reply))))
           (process (condition-case nil
                        (make-process
                         :name "niwa-github-onboarding" :buffer output :noquery t :connection-type 'pipe
                         :command niwa-github-onboarding-command :stderr errors
                         :sentinel
                         (lambda (process _event)
                           (unless (process-live-p process)
                             ;; A killed output buffer still ends the request.
                             (funcall finish
                                      (or (and (buffer-live-p output)
                                               (with-current-buffer output
                                                 (condition-case nil
                                                     (json-parse-string (buffer-string) :object-type 'plist
                                                                        :false-object :json-false :null-object nil)
                                                   (error nil))))
                                          (list :ok :json-false :error "GitHub helper failed"))))))
                      (error (funcall finish (list :ok :json-false :error "GitHub helper could not start"))
                             nil))))
      (when process
        (setq timer (run-at-time 660 nil (lambda () (when (process-live-p process) (delete-process process)))))
        (process-send-string process (json-serialize request))
        (process-send-eof process)))))

(defun niwa-github-onboarding--connection-p (workspace id)
  "Return non-nil when WORKSPACE has repository ID's connection, paused or not."
  (require 'niwa-connector-settings)
  (member (niwa-github-onboarding--name id) (niwa-connections--names workspace)))

(defun niwa-github-onboarding--managed (workspace connection)
  "Return the binding record CONNECTION in WORKSPACE was accepted for, or nil.
Only a connection whose config records the binding's current `bind_id' is
managed, so a manual connection of the same name never matches."
  (when-let* ((id (niwa-github-onboarding--id connection))
              ((niwa-github-onboarding--connection-p workspace id))
              (record (niwa-github-onboarding--read workspace id))
              (accepted (ignore-errors
                          (gethash "bind_id" (cdr (niwa-connections--snapshot workspace connection))))))
    (and (equal accepted (plist-get record :bind_id)) record)))

(defun niwa-github-onboarding-accepted-p (workspace connection bind-id)
  "Return non-nil when BIND-ID is still CONNECTION's bound generation in WORKSPACE."
  (when-let* ((id (niwa-github-onboarding--id connection))
              (record (niwa-github-onboarding--read workspace id)))
    (equal bind-id (plist-get record :bind_id))))

(defun niwa-github-onboarding--enabled-p (workspace id)
  "Return non-nil when repository ID's connection in WORKSPACE is not paused."
  (and (niwa-github-onboarding--connection-p workspace id)
       (eq t (gethash "enabled" (cdr (niwa-connections--snapshot workspace (niwa-github-onboarding--name id))) t))))

(defun niwa-github-onboarding--admission (settings)
  "Describe accepted GitHub admission from SETTINGS, not pending edits."
  (when-let* ((values (plist-get settings :provider-values))
              (policy (json-parse-string values)))
    (let ((allowed (gethash "allow_users" policy))
          (blocked (gethash "block_users" policy)))
      (concat "Allowed account IDs: " (if (length> allowed 0) (mapconcat #'number-to-string allowed ", ") "none")
              (when (eq t (gethash "allow_collaborators" policy)) "; also verified collaborators")
              (when (length> blocked 0)
                (concat "; blocked IDs (always excluded): " (mapconcat #'number-to-string blocked ", ")))))))

(defun niwa-github-onboarding--row (workspace id names accepted)
  "Project WORKSPACE repository ID using connection NAMES and ACCEPTED settings."
  (when-let* ((record (niwa-github-onboarding--read workspace id)))
    (let* ((name (niwa-github-onboarding--name id))
           (exists (member name names))
           (snapshot (and exists (ignore-errors (niwa-connections--snapshot workspace name))))
           ;; A connection kept from an earlier binding is not this binding's: no revision to resume.
           (managed (and snapshot (equal (gethash "bind_id" (cdr snapshot)) (plist-get record :bind_id))))
           (enabled (and managed (eq t (gethash "enabled" (cdr snapshot) t))))
           (instance (and enabled (niwa-connections--instance workspace name)))
           (reading (and instance (niwa-connector--inbox-reading-p instance)
                         (process-live-p (niwa-connector--instance-process instance))))
           (health (and reading (niwa-connector--instance-poll-health instance)))
           (renewal (gethash (niwa-github-onboarding--key workspace id) niwa-github-onboarding--renewals)))
      (append
       (list :id id :connection name :repository (plist-get (plist-get record :repository) :full_name)
             :user (plist-get (plist-get record :github_user) :login) :bot (plist-get (plist-get record :bot) :login)
             :generation (plist-get record :bind_id)
             :enabled (if enabled t :json-false) :watching (if (eq health t) t :json-false)
             :status (cond ((eq health :null) "No feeds enabled")
                           ((eq health :false) "Last poll failed for one or more feeds. Retrying.")
                           ((and reading (not health)) "Waiting for the first poll")
                           (enabled (niwa-connections--status workspace name))
                           (managed "Paused") (t "Not watching")))
       (when (plist-get record :checkout) (list :checkout name))
       (when managed
         (list :rev (car snapshot) :admission (ignore-errors (niwa-github-onboarding--admission (gethash name accepted)))))
       (when renewal (list :renewal renewal))))))

(defun niwa-github-onboarding--status (workspace &optional page)
  "Return WORKSPACE's owner status, including zero-based PAGE of verified choices."
  (let* ((flow (gethash (niwa-workspace-state-dir workspace) niwa-github-onboarding--flows))
         (ids (niwa-github-onboarding--ids workspace))
         (names (and ids (require 'niwa-connector-settings) (niwa-connections--names workspace)))
         (accepted (and names (ignore-errors (niwa-workspace-inbox-accepted-settings workspace)))))
    (append
     (list :ok t :configured (if niwa-github-onboarding-command t :json-false)
           :rows (vconcat (delq nil (mapcar (lambda (id) (niwa-github-onboarding--row workspace id names accepted)) ids))))
     (when-let* ((user (plist-get flow :user)))
       ;; Keep the full selection authority on the host, not in a single sealed frame.
       (let* ((all (plist-get flow :choices))
              (choices (if ids (cl-remove-if (lambda (row) (memq (plist-get row :repository_id) ids)) all) all))
              (size 100)
              (pages (max 1 (ceiling (length choices) size)))
              (page (if (natnump page) (min page (1- pages)) 0))
              (start (* page size)))
         (list :verified
               (list :user user :installUrl (plist-get flow :install-url) :page page :pages pages
                     :choices (cl-subseq choices start (min (+ start size) (length choices))))))))))

(defun niwa-github-onboarding--fail (reply message)
  "Call REPLY with a failure carrying MESSAGE."
  (funcall reply (list :ok :json-false :error message)))

(defun niwa-github-onboarding--target (workspace frame)
  "Return the binding record FRAME names in WORKSPACE.
Signal when it is gone or replaced."
  (let* ((id (plist-get frame :repository))
         (record (and (natnump id) (niwa-github-onboarding--read workspace id))))
    (unless record (user-error "That repository is no longer connected"))
    (unless (equal (plist-get frame :generation) (plist-get record :bind_id))
      (user-error "This connection changed; reload and try again"))
    record))

(defun niwa-github-onboarding--run-flow (key flow request reply callback)
  "Run REQUEST for FLOW at KEY.  Call CALLBACK only while FLOW is current.
A newer verification leaves the previous tab a failure through REPLY."
  (niwa-github-onboarding--run
   request (lambda (result)
             (if (eq flow (gethash key niwa-github-onboarding--flows))
                 (funcall callback result)
               (niwa-github-onboarding--fail reply "Another verification replaced this one")))))

(defun niwa-github-onboarding--begin (workspace reply)
  "Start device verification for WORKSPACE and REPLY with the code to enter."
  (let ((key (niwa-workspace-state-dir workspace)) (flow (list :starting t)))
    (puthash key flow niwa-github-onboarding--flows)
    (niwa-github-onboarding--run-flow
     key flow '(:op "begin") reply
     (lambda (result)
       (if (not (eq (plist-get result :ok) t))
           (progn (remhash key niwa-github-onboarding--flows) (funcall reply result))
         (puthash key (list :device-code (plist-get result :device_code)
                            :expires (+ (float-time) (plist-get result :expires_in))
                            :next (+ (float-time) (plist-get result :interval))
                            :install-url (plist-get result :install_url))
                  niwa-github-onboarding--flows)
         (funcall reply (list :ok t :userCode (plist-get result :user_code)
                              :verificationUri (plist-get result :verification_uri)
                              :installUrl (plist-get result :install_url)
                              :interval (plist-get result :interval))))))))

(defun niwa-github-onboarding--poll (workspace reply)
  "Check in WORKSPACE whether the owner finished GitHub's device authorization.
Call REPLY with the result."
  (let* ((key (niwa-workspace-state-dir workspace))
         (flow (gethash key niwa-github-onboarding--flows)))
    (cond
     ((or (null (plist-get flow :device-code)) (> (float-time) (plist-get flow :expires)))
      (when (plist-get flow :device-code) (remhash key niwa-github-onboarding--flows))
      (niwa-github-onboarding--fail reply "Verification expired. Start again"))
     ((< (float-time) (plist-get flow :next)) (funcall reply (list :ok t :status "pending")))
     (t (niwa-github-onboarding--run-flow
         key flow (list :op "poll" :device_code (plist-get flow :device-code)) reply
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

(defun niwa-github-onboarding--foreign-p (workspace id)
  "Return non-nil when WORKSPACE uses repository ID's connection name otherwise."
  (and (niwa-github-onboarding--connection-p workspace id)
       (not (gethash "bind_id" (cdr (niwa-connections--snapshot workspace (niwa-github-onboarding--name id)))))))

(defun niwa-github-onboarding--select (workspace frame reply)
  "Bind the repository chosen in FRAME in WORKSPACE, then check it out."
  (let* ((key (niwa-workspace-state-dir workspace))
         (flow (gethash key niwa-github-onboarding--flows))
         (selection (list nil))
         (installation (plist-get frame :installation))
         (id (plist-get frame :repository))
         (selection-key (niwa-github-onboarding--key workspace id))
         (choice (cl-find-if (lambda (row) (and (equal (plist-get row :installation_id) installation)
                                                (equal (plist-get row :repository_id) id)))
                             (plist-get flow :choices))))
    (cond
     ((or (null choice) (> (float-time) (or (plist-get flow :expires) 0)))
      (niwa-github-onboarding--fail reply "Choose a repository GitHub verified for you"))
     ((file-exists-p (niwa-github-onboarding--directory workspace id))
      (niwa-github-onboarding--fail
       reply (format "%s is already connected, or its record is unreadable" (plist-get choice :full_name))))
     ((niwa-github-onboarding--foreign-p workspace id)
      (niwa-github-onboarding--fail
       reply (format "A connection named %s already exists and was not made by GitHub connect"
                     (niwa-github-onboarding--name id))))
     (t (puthash selection-key selection niwa-github-onboarding--selections)
        (niwa-github-onboarding--run
         (list :op "bind" :installation_id installation :repository_id id)
         (lambda (result)
           (cond
            ;; A later selection, or a binding made meanwhile, wins; this result is stale.
            ((or (not (eq selection (gethash selection-key niwa-github-onboarding--selections)))
                 (not (eq flow (gethash key niwa-github-onboarding--flows)))
                 (file-exists-p (niwa-github-onboarding--directory workspace id)))
             (niwa-github-onboarding--fail reply "Another selection replaced this one"))
            ((not (eq (plist-get result :ok) t)) (funcall reply result))
            ((> (length (plist-get result :gaps)) 0)
             (funcall reply (list :ok t :status "gaps" :gaps (vconcat (plist-get result :gaps)))))
            (t (condition-case err
                   (progn
                     (niwa-workspace-writer-require workspace)
                     (niwa-github-onboarding--write
                      workspace
                      (list :version 1 :github_user (plist-get flow :user) :installation_id installation
                            :repository (list :id id :full_name (plist-get (plist-get result :repository) :full_name))
                            :bot (plist-get result :bot) :bound_at (format-time-string "%FT%TZ" nil t)
                            :bind_id (secure-hash 'sha256 (format "%s%s" (float-time) (random)))))
                     (remhash key niwa-github-onboarding--flows)
                     (niwa-github-onboarding--checkout workspace id reply))
                 (error (niwa-github-onboarding--fail reply (error-message-string err))))))))))))

(defun niwa-github-onboarding--binding-request (workspace id)
  "Return the helper's view of repository ID's binding in WORKSPACE, or nil."
  (when-let* ((record (niwa-github-onboarding--read workspace id)))
    (list :installation_id (plist-get record :installation_id)
          :repository_id id
          :full_name (plist-get (plist-get record :repository) :full_name))))

(defun niwa-github-onboarding--current-p (workspace id bind-id)
  "Return non-nil while repository ID is still bound in WORKSPACE as BIND-ID.
A helper reply that finishes after a disconnect or a new binding is stale."
  (when-let* ((record (niwa-github-onboarding--read workspace id)))
    (equal bind-id (plist-get record :bind_id))))

(defun niwa-github-onboarding--existing-checkout (workspace id)
  "Classify what is at repository ID's checkout path in WORKSPACE.
Return nil when nothing is there, the checkout plist when it is exactly a Git
top-level with a local `.git', an HTTPS origin of the bound repository and a
valid HEAD, and `conflict' for anything else.  Only reads."
  (let* ((path (niwa-github-onboarding--checkout-path workspace id))
         (full-name (plist-get (plist-get (niwa-github-onboarding--read workspace id) :repository) :full_name))
         (default-directory (file-name-as-directory path)))
    (if (not (or (file-exists-p path) (file-symlink-p path)))
        nil
      (let* ((contained (and (not (file-symlink-p path))
                             (equal (file-truename (expand-file-name ".git" path))
                                    (expand-file-name ".git" (file-truename path)))
                             (progn (require 'niwa-worktree)
                                    (equal (and-let* ((top (niwa-worktree-repository-root path)))
                                             (file-name-as-directory (file-truename top)))
                                           (file-name-as-directory (file-truename path))))))
             (url (with-temp-buffer
                    (and contained (file-directory-p ".git")
                         (zerop (process-file "git" nil t nil "remote" "get-url" "origin"))
                         (string-trim (buffer-string)))))
             (head (with-temp-buffer
                     (and url (zerop (process-file "git" nil t nil "rev-parse" "HEAD"))
                          (string-trim (buffer-string))))))
        (if (and head (string-match-p "\\`[0-9a-f]\\{40,64\\}\\'" head)
                 (string-match (concat "\\`https://github\\.com/" (regexp-quote full-name) "\\(?:\\.git\\)?\\'") url))
            (list :status "ready" :head head)
          'conflict)))))

(defun niwa-github-onboarding--checkout (workspace id reply)
  "Check out repository ID as a new direct child of WORKSPACE's root.
Call REPLY with the new status.  An exact existing checkout is reused; anything
else at the path is reported and left alone.  A result that arrives after a
disconnect or a new binding is dropped."
  (let* ((record (niwa-github-onboarding--read workspace id))
         (bind-id (plist-get record :bind_id))
         (request (niwa-github-onboarding--binding-request workspace id))
         (existing (and request (niwa-github-onboarding--existing-checkout workspace id)))
         (store (lambda (checkout)
                  (niwa-github-onboarding--write workspace (plist-put (niwa-github-onboarding--read workspace id)
                                                                      :checkout checkout))
                  (funcall reply (niwa-github-onboarding--status workspace)))))
    (cond
     ((null request) (niwa-github-onboarding--fail reply "Connect a repository first"))
     ((plist-get record :checkout) (niwa-github-onboarding--fail reply "The repository is already checked out"))
     ((file-symlink-p (directory-file-name (niwa-workspace-root workspace)))
      (niwa-github-onboarding--fail reply "The workspace root is a symbolic link"))
     ((eq existing 'conflict)
      (niwa-github-onboarding--fail
       reply (format "%s already exists and is not a checkout of %s. Nothing was changed; move it away, then retry"
                     (niwa-github-onboarding--name id) (plist-get request :full_name))))
     (existing (funcall store existing))
     (t (niwa-github-onboarding--run
         (list :op "clone" :binding request :destination (niwa-github-onboarding--checkout-path workspace id))
         (lambda (result)
           (cond
            ((not (eq (plist-get result :ok) t)) (funcall reply result))
            ((not (niwa-github-onboarding--current-p workspace id bind-id))
             (niwa-github-onboarding--fail reply "Disconnected while cloning"))
            (t (funcall store (list :status "ready" :head (plist-get result :head)))))))))))

(defun niwa-github-onboarding-renew (workspace id &optional callback)
  "Refresh repository ID's read-only issue token in WORKSPACE through the helper.
Record the outcome for the status and call CALLBACK with the helper's reply."
  (let ((request (niwa-github-onboarding--binding-request workspace id))
        (bind-id (plist-get (niwa-github-onboarding--read workspace id) :bind_id))
        (key (niwa-github-onboarding--key workspace id)))
    (if (not (and request niwa-github-onboarding-app-directory))
        (when callback (niwa-github-onboarding--fail callback "No GitHub binding or token directory"))
      (niwa-github-onboarding--run
       (list :op "renew" :binding request :directory niwa-github-onboarding-app-directory)
       (lambda (result)
         (if (not (niwa-github-onboarding--current-p workspace id bind-id))
             ;; A disconnect or new binding arrived meanwhile: leave no state, restart nothing.
             (when callback
               (niwa-github-onboarding--fail callback "Disconnected while renewing. Nothing was started"))
           (puthash key (append (list :ok (if (eq (plist-get result :ok) t) t :json-false)
                                      :at (format-time-string "%FT%TZ" nil t))
                                (when-let* ((err (plist-get result :error))) (list :error err)))
                    niwa-github-onboarding--renewals)
           (run-hook-with-args 'niwa-connector-status-changed-functions workspace)
           (when callback (funcall callback result))))))))

(defun niwa-github-onboarding--connector-environment (workspace connection package)
  "Return the publish helper's environment for WORKSPACE's onboarded CONNECTION.
PACKAGE must be the installed GitHub connector.
The connector reads NIWA_GITHUB_PUBLISH_COMMAND and the helper reads
NIWA_GITHUB_BINDING; both are derived here so no host sets them by hand.  Only
this connection's own binding file is supplied."
  (when-let* (((equal (niwa-connector-package-root package)
                      (file-name-as-directory (niwa-connector--installed-root "github"))))
              ((niwa-github-onboarding--managed workspace connection))
              (helper (car (last niwa-github-onboarding-command)))
              ((string-suffix-p "/onboarding.py" helper)))
    (list (concat "NIWA_GITHUB_BINDING="
                  (niwa-github-onboarding--file workspace (niwa-github-onboarding--id connection)))
          (concat "NIWA_GITHUB_PUBLISH_COMMAND="
                  (json-serialize
                   (vconcat (butlast niwa-github-onboarding-command)
                            (list (concat (file-name-directory helper) "publish.py"))))))))

(with-eval-after-load 'niwa-connector
  (add-hook 'niwa-connector-environment-functions #'niwa-github-onboarding--connector-environment))

(defun niwa-github-onboarding--arm (workspace id)
  "Renew repository ID's token in WORKSPACE every 20 minutes until stopped."
  (let ((key (niwa-github-onboarding--key workspace id)))
    (unless (gethash key niwa-github-onboarding--timers)
      (puthash key (run-at-time 1200 1200 #'niwa-github-onboarding-renew workspace id)
               niwa-github-onboarding--timers))))

(defun niwa-github-onboarding--disarm (workspace id)
  "Stop repository ID's renewal in WORKSPACE and forget its last outcome."
  (let ((key (niwa-github-onboarding--key workspace id)))
    (when-let* ((timer (gethash key niwa-github-onboarding--timers))) (cancel-timer timer))
    (remhash key niwa-github-onboarding--timers)
    (remhash key niwa-github-onboarding--renewals)))

;;;###autoload
(defun niwa-github-onboarding-resume (workspace)
  "Resume renewal for each bound, watched repository of WORKSPACE after restart."
  (when niwa-github-onboarding-app-directory
    (dolist (id (niwa-github-onboarding--ids workspace))
      (when (and (niwa-github-onboarding--managed workspace (niwa-github-onboarding--name id))
                 (niwa-github-onboarding--enabled-p workspace id))
        (niwa-github-onboarding-renew workspace id)
        (niwa-github-onboarding--arm workspace id)))))

(defun niwa-github-onboarding--watch (workspace frame reply)
  "Create the read-only connection for the verified user from FRAME in WORKSPACE.
FRAME may carry the owner's `:accept' digest; call REPLY with the result."
  (require 'niwa-connector-settings)
  (let* ((record (niwa-github-onboarding--target workspace frame))
         (id (plist-get frame :repository))
         (name (niwa-github-onboarding--name id))
         (binding (niwa-github-onboarding-binding workspace id))
         (connector (seq-find (lambda (row) (equal (plist-get row :name) "github"))
                              (niwa-connections--browser-connectors)))
         (bind-id (plist-get record :bind_id))
         (values (make-hash-table :test #'equal))
         (done (lambda (result)
                 ;; Renewal runs only for a connection that was accepted and started.
                 (when (eq (plist-get result :ok) t) (niwa-github-onboarding--arm workspace id))
                 (funcall reply result))))
    (cond
     ((not (plist-get binding :checkout)) (niwa-github-onboarding--fail reply "Check out the repository first"))
     ((not (and connector niwa-github-onboarding-app-directory))
      (niwa-github-onboarding--fail reply "This host has no GitHub connector or token directory"))
     ((niwa-github-onboarding--foreign-p workspace id)
      (niwa-github-onboarding--fail reply (format "A connection named %s already exists and was not made by GitHub connect" name)))
     (t
      (puthash "repository" (plist-get binding :repository) values)
      (puthash "allow_users" (vector (plist-get binding :user-id)) values)
      ;; The watcher's token stays read-only.  A reply needs the owner's approval of its exact
      ;; text, and then posts through the publish helper with a token minted for that one call.
      (let ((outbox (make-hash-table :test #'equal)))
        (puthash "reply_permission" "reviewed" outbox)
        (puthash "outbox" outbox values))
      ;; The connector's first probe needs a valid token, so create only after a renewal succeeds.
      (niwa-github-onboarding-renew
       workspace id
       (lambda (result)
         (if (not (eq (plist-get result :ok) t))
             (funcall reply result)
           ;; The connection records this generation, so only a binding it was accepted for can start it.
           (let ((niwa-connections--bind-id bind-id))
             (if (niwa-github-onboarding--connection-p workspace id)
                 ;; Reauthorised after a disconnect: the paused connection keeps its Inbox history,
                 ;; takes the verified settings, and only then runs again.
                 (niwa-connections--browser-action
                  workspace (list :name name :action "save" :values values :accept (plist-get frame :accept)
                                  :rev (car (niwa-connections--snapshot workspace name)))
                  (lambda (saved)
                    (cond
                     ((not (eq (plist-get saved :ok) t)) (funcall reply saved))
                     ((not (niwa-github-onboarding--current-p workspace id bind-id))
                      (niwa-github-onboarding--fail reply "Disconnected meanwhile. Watching stays paused"))
                     (t (condition-case err
                            (progn (niwa-connections--set-enabled workspace name t) (funcall done saved))
                          (error (niwa-github-onboarding--fail reply (error-message-string err))))))))
               (niwa-connections--browser-action
                workspace (list :connector "github" :name name :action "create" :values values
                                :schema (plist-get connector :schema) :accept (plist-get frame :accept))
                done))))))))))

(defun niwa-github-onboarding-pause-connection (workspace connection &optional rev)
  "Stop CONNECTION's watcher in WORKSPACE and keep it stopped across restarts.
Renewal of its token stops too.  REV, if non-nil, must still match the
connection's settings.  Signal unless the watcher is saved as paused and no
longer reading."
  (let ((id (niwa-github-onboarding--id connection)))
    (when (niwa-github-onboarding--connection-p workspace id)
      (niwa-connections--set-enabled workspace connection nil rev)
      (when-let* ((instance (niwa-connections--instance workspace connection)))
        (unless (eq 'stopping (niwa-connector--instance-phase instance))
          (error "The watcher is still running"))))
    (niwa-github-onboarding--disarm workspace id)))

(defvar niwa-github-onboarding--resuming (make-hash-table :test #'equal)
  "Keys (STATE-DIRECTORY . REPOSITORY-ID) whose resume is still renewing.")

(defun niwa-github-onboarding-resume-connection (workspace connection rev reply)
  "Renew CONNECTION's token in WORKSPACE, then resume it at REV.
Signal unless REV is given, the connection is paused, and no resume of it is
already renewing: each resume mints and revokes an installation token.
A failed renewal or a refused resume leaves it paused with no renewal armed;
renewal is armed only once it is enabled.  Call REPLY with the new status."
  (let* ((id (niwa-github-onboarding--id connection))
         (key (niwa-github-onboarding--key workspace id)))
    (unless (and rev (equal rev (car (niwa-connections--snapshot workspace connection))))
      (user-error "Reload the connection before resuming it"))
    (when (niwa-github-onboarding--enabled-p workspace id)
      (user-error "%s is already watching" connection))
    (when (gethash key niwa-github-onboarding--resuming)
      (user-error "%s is already resuming" connection))
    (puthash key t niwa-github-onboarding--resuming)
    (condition-case err
        (niwa-github-onboarding-renew
         workspace id
         (lambda (result)
           (remhash key niwa-github-onboarding--resuming)
           (if (not (eq (plist-get result :ok) t))
               (funcall reply result)
             (let ((failure (condition-case err
                                (progn (niwa-connections--set-enabled workspace connection t rev)
                                       (niwa-github-onboarding--arm workspace id)
                                       nil)
                              (error (error-message-string err)))))
               (if (not failure)
                   (funcall reply (niwa-github-onboarding--status workspace))
                 (unless (gethash key niwa-github-onboarding--timers)
                   (niwa-github-onboarding--disarm workspace id))
                 (niwa-github-onboarding--fail reply failure))))))
      ;; A renewal that cannot even start must not leave the resume marked busy.
      (error (remhash key niwa-github-onboarding--resuming)
             (signal (car err) (cdr err))))))

(defun niwa-github-onboarding--disconnect (workspace frame reply)
  "Pause the watcher in WORKSPACE that FRAME names, then forget only its binding.
The checkout, tasks and Inbox history stay.  If the watcher cannot be paused,
nothing is forgotten and REPLY gets the failure."
  (niwa-github-onboarding--target workspace frame)
  (let* ((id (plist-get frame :repository))
         (failure (condition-case err (progn (niwa-github-onboarding-pause-connection
                                         workspace (niwa-github-onboarding--name id))
                                        nil)
                    (error (error-message-string err)))))
    (if failure
        (niwa-github-onboarding--fail
         reply (format "Could not pause watching: %s. Nothing was disconnected." failure))
      (remhash (niwa-github-onboarding--key workspace id) niwa-github-onboarding--selections)
      (delete-file (niwa-github-onboarding--file workspace id))
      (ignore-errors (delete-directory (niwa-github-onboarding--directory workspace id)))
      (funcall reply (append (list :remains "Watching is paused. The checkout, tasks and history stay.")
                             (niwa-github-onboarding--status workspace))))))

(defun niwa-github-onboarding-act (workspace frame reply)
  "Apply the owner-authorized FRAME in WORKSPACE and call REPLY with a plist."
  (condition-case err
      (pcase (plist-get frame :action)
        ("status" (funcall reply (niwa-github-onboarding--status workspace (plist-get frame :page))))
        ("begin" (niwa-github-onboarding--begin workspace reply))
        ("poll" (niwa-github-onboarding--poll workspace reply))
        ("select" (niwa-github-onboarding--select workspace frame reply))
        ("clone" (niwa-github-onboarding--target workspace frame)
         (niwa-github-onboarding--checkout workspace (plist-get frame :repository) reply))
        ("watch" (niwa-github-onboarding--watch workspace frame reply))
        ("pause" (niwa-github-onboarding--target workspace frame)
         (niwa-github-onboarding-pause-connection
          workspace (niwa-github-onboarding--name (plist-get frame :repository)) (plist-get frame :rev))
         (funcall reply (niwa-github-onboarding--status workspace)))
        ("resume" (niwa-github-onboarding--target workspace frame)
         (niwa-github-onboarding-resume-connection
          workspace (niwa-github-onboarding--name (plist-get frame :repository)) (plist-get frame :rev) reply))
        ("disconnect" (niwa-github-onboarding--disconnect workspace frame reply))
        (_ (niwa-github-onboarding--fail reply "Unknown GitHub action")))
    (error (niwa-github-onboarding--fail reply (error-message-string err)))))

(defun niwa-github-onboarding-target (workspace connection &optional session-id directory)
  "Return the verified checkout of WORKSPACE's managed CONNECTION, or nil.
The plist holds :root (absolute), :checkout (relative to the workspace),
:bind-id and :repository.  A connection that was not onboarded gets nil, so the
caller keeps its ordinary behavior.  Signal when its binding was disconnected
or replaced, or when the checkout is not ready, is no longer a Git checkout of
the bound repository, or, with SESSION-ID and DIRECTORY, DIRECTORY is not that
task's registered worktree of the checkout."
  (when-let* ((id (niwa-github-onboarding--id connection))
              ((niwa-github-onboarding--connection-p workspace id))
              (accepted (gethash "bind_id" (cdr (niwa-connections--snapshot workspace connection)))))
    (let ((record (niwa-github-onboarding--read workspace id))
          (root (file-name-as-directory (niwa-github-onboarding--checkout-path workspace id))))
      (unless (and record (equal accepted (plist-get record :bind_id)))
        (user-error "The GitHub binding of %s was disconnected; connect the repository again" connection))
      (unless (plist-get record :checkout) (user-error "Check out %s first" connection))
      (unless (consp (niwa-github-onboarding--existing-checkout workspace id))
        (user-error "%s is no longer a checkout of %s" connection
                    (plist-get (plist-get record :repository) :full_name)))
      (when directory
        (require 'niwa-worktree)
        (unless (niwa-worktree-task-registered-p root directory session-id)
          (user-error "Task %s is not working in its worktree of %s" session-id connection)))
      (list :root root :checkout connection :bind-id (plist-get record :bind_id)
            :repository (plist-get (plist-get record :repository) :full_name)))))

(defun niwa-github-onboarding-lobby-frame (lobby peer frame)
  "Handle a `github-onboarding' FRAME from PEER in LOBBY.
Binding a GitHub App changes host-wide credentials, so connecting, checking
out and disconnecting need host authority.  An owner of this workspace without
it may only see its repositories and pause or resume them."
  (when-let* ((guest (niwa-collaboration--guest lobby peer))
              ((plist-get guest :owner))
              ((niwa-collaboration--owner-token-proved-p lobby peer frame))
              (token (nth 1 (niwa-collaboration--peer-credentials lobby peer)))
              (req (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p req)))
    (let* ((restricted (not (niwa-collaboration-host-authority-p lobby guest)))
           (reply (lambda (result)
                    ;; A helper call may finish after the guest leaves or the link rotates.
                    (when (and (eq guest (niwa-collaboration--guest lobby peer))
                               (equal token (nth 1 (niwa-collaboration--peer-credentials lobby peer))))
                      (niwa-collaboration--send-guarded
                       lobby peer (append (list :t "github-onboarding" :reqId req
                                                :action (plist-get frame :action))
                                          (if restricted
                                              ;; The accounts and repositories GitHub offered belong to the host.
                                              (append (cl-loop for (key value) on result by #'cddr
                                                               unless (eq key :verified) append (list key value))
                                                      (list :restricted t))
                                            result)))))))
      (if (and restricted (not (member (plist-get frame :action) '("status" "pause" "resume"))))
          (niwa-github-onboarding--fail
           reply "Only the host owner can connect, check out or disconnect repositories.")
        (niwa-github-onboarding-act (plist-get lobby :workspace) frame reply)))))

(provide 'niwa-github-onboarding)
;;; niwa-github-onboarding.el ends here
