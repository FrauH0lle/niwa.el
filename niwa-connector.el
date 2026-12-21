;;; niwa-connector.el --- External workspace connectors -*- lexical-binding: t -*-

;;; Commentary:

;; Connector packages are separate from harness plugins.  Only starting a
;; connection starts its command.  This bridge carries evidence, never authority.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'map)
(require 'subr-x)
(require 'niwa-session-control-fs)
(require 'niwa-workspace-outbox)
(require 'niwa-publication)

(cl-defstruct niwa-connector-package
  "Validated connector package manifest."
  name version root command settings provides notice-watch inbox-actions outbox-actions manifest-hash)

(cl-defstruct niwa-connector--instance
  "Running or restarting connector for one workspace connection."
  workspace connection package values state-dir log process timer failures
  configuration phase poll-health pending probe stopped)

(defvar niwa-connector-status-changed-functions nil
  "Functions called with the workspace when a watcher's status changes.")

(defvar niwa-connector--instances (make-hash-table :test #'equal)
  "Connector instances keyed by workspace root and connection name.")

(defun niwa-connector--name-p (value)
  "Return non-nil if VALUE can name a single connector path component."
  (and (stringp value) (string-match-p "\\`[[:alnum:]][[:alnum:]_.-]*\\'" value)))

(defun niwa-connector--text-p (value)
  "Return non-nil for a nonempty string VALUE."
  (and (stringp value) (not (string-empty-p value))))

(defun niwa-connector--directory ()
  "Return the managed connector package directory."
  (file-name-concat niwa-user-dir "connectors"))

(defconst niwa-connector--thread-actions
  '(("bind" . t) ("hand_back" . 240) ("subscribe" . "router") ("unsubscribe" . t))
  "Local thread operations before a connector narrows them.")

(defun niwa-connector--thread-contract (manifest provides)
  "Validate MANIFEST's thread action limits against PROVIDES."
  (let ((actions (gethash "inbox_actions" manifest :absent)))
    (cond
     ((eq actions :absent) (and (member "inbox" provides) niwa-connector--thread-actions))
     ((and (member "inbox" provides) (hash-table-p actions)
           (cl-loop for key being the hash-keys of actions using (hash-values value)
                    always (pcase key
                             ((or "bind" "unsubscribe") (eq value t))
                             ("hand_back" (and (integerp value) (<= 1 value 240)))
                             ("subscribe" (member value '("self" "router"))))))
      (map-pairs actions))
     (t (error "Invalid connector inbox_actions")))))

(defun niwa-connector--outbox-inputs-p (effect inputs)
  "Check the complete INPUTS descriptor against a supported EFFECT."
  (and (hash-table-p inputs)
       (pcase effect
         ("reply"
          (let ((text (gethash "text" inputs)) (draft (gethash "keep_as_draft" inputs :absent)))
            (and (equal (gethash "event_ref" inputs) "string")
                 (or (equal text "string") (and (integerp text) (> text 0)))
                 (if (eq draft :absent) (= 2 (hash-table-count inputs))
                   (and (= 3 (hash-table-count inputs)) (equal draft "optional_boolean"))))))
         ("pull_request"
          (and (cl-every (lambda (key) (equal (gethash key inputs) "string")) '("thread_id" "title" "body" "tests"))
               (pcase (hash-table-count inputs)
                 (5 (equal (gethash "branch" inputs) "string"))
                 (6 (and (equal (gethash "branch" inputs) "one_of")
                         (equal (gethash "update_of" inputs) "one_of")))))))))

(defun niwa-connector--outbox-contract (manifest provides)
  "Validate MANIFEST's named operations against PROVIDES and known effects."
  (let ((actions (gethash "outbox_actions" manifest :absent)) effects)
    (unless (eq actions :absent)
      (unless (and (member "outbox" provides) (hash-table-p actions))
        (error "Invalid connector outbox_actions"))
      ;; Durable sends identify the effect, so it must have one unambiguous contract.
      (cl-loop for name being the hash-keys of actions using (hash-values action)
               for effect = (and (hash-table-p action) (gethash "effect" action))
               unless (and (niwa-connector--name-p name) effect (= 2 (hash-table-count action))
                           (not (member effect effects))
                           (niwa-connector--outbox-inputs-p effect (gethash "inputs" action)))
               do (error "Invalid connector outbox_actions")
               do (push effect effects)
               collect (cons name action)))))

(defun niwa-connector-read-package (root)
  "Read and validate the connector manifest at ROOT, without executing it."
  (let* ((root (file-name-as-directory (expand-file-name root)))
         (bytes (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally (file-name-concat root "niwa-connector.json"))
                  (buffer-string)))
         (manifest (json-parse-string (decode-coding-string bytes 'utf-8) :array-type 'list))
         (name (gethash "name" manifest)) (version (gethash "version" manifest))
         (command (gethash "command" manifest)) (provides (gethash "provides" manifest))
         (watch (gethash "notice_watch" manifest))
         (settings (gethash "settings" manifest)))
    (unless (and (eql (gethash "protocol" manifest) 1)
                 (niwa-connector--name-p name) (niwa-connector--text-p version)
                 (consp command) (niwa-connector--text-p (car command))
                 (cl-every #'stringp command)
                 (consp provides) (cl-every (lambda (p) (member p '("inbox" "outbox"))) provides)
                 (or (not watch)
                     (and (member "inbox" provides) (hash-table-p watch)
                          (cl-every (lambda (key) (niwa-connector--text-p (gethash key watch)))
                                    '("label" "enabled_setting" "thread_prefix" "event_kind"))))
                 (niwa-connector--text-p settings) (not (file-name-absolute-p settings)))
      (error "Invalid connector manifest in %s" root))
    (setq settings (file-truename (expand-file-name settings root)))
    ;; Containment depends on resolved names, not racing directory timestamps.
    (unless (and (string-prefix-p (file-name-as-directory (file-truename root)) settings)
                 (file-regular-p settings)
                 (file-readable-p settings))
      (error "Settings description must be a readable file inside %s" root))
    (make-niwa-connector-package :name name :version version :root root :command command
                                 :settings settings :provides provides :notice-watch watch
                                 :inbox-actions (niwa-connector--thread-contract manifest provides)
                                 :outbox-actions (niwa-connector--outbox-contract manifest provides)
                                 :manifest-hash (secure-hash 'sha256 bytes))))

(defun niwa-connector--installed-root (name)
  "Return the managed path for connector NAME."
  (unless (niwa-connector--name-p name) (user-error "Invalid connector name"))
  (file-name-concat (niwa-connector--directory) name))

(defun niwa-connector--lock-directory (name &optional registration)
  "Return the stable lock directory for connector NAME.
REGISTRATION selects the lock for first reference creation and removal."
  (unless (niwa-connector--name-p name) (user-error "Invalid connector name"))
  (let ((directory (file-name-concat (niwa-connector--directory)
                                     (if registration ".registration-locks" ".locks") name)))
    (make-directory directory t)
    directory))

(defun niwa-connector--with-package-lock (name function &optional registration)
  "Run FUNCTION while no process can start or replace package NAME.
With REGISTRATION, instead serialize first reference creation and removal."
  (let* ((directory (niwa-connector--lock-directory name registration))
         (lock (condition-case err
                   (niwa-session-control-fs-lock-session-open directory 1)
                 (file-error
                  (user-error "Cannot lock %s; %s: %s" name
                              (if registration "retry after the package operation finishes"
                                "pause its connections in all Emacsen")
                              (error-message-string err))))))
    (unwind-protect (funcall function)
      (niwa-session-control-fs-lock-session-close lock))))

(defun niwa-connector--package-names ()
  "List the names of installed connector directories."
  (when (file-directory-p (niwa-connector--directory))
    (cl-loop for name in (directory-files (niwa-connector--directory) nil "\\`[^.]")
             for root = (file-name-concat (niwa-connector--directory) name)
             when (and (niwa-connector--name-p name) (not (file-symlink-p root))
                       (file-regular-p (file-name-concat root "niwa-connector.json")))
             collect name)))

(defun niwa-connector--git (directory &rest args)
  "Run Git with ARGS in DIRECTORY and return its output on success."
  (let ((default-directory directory))
    (with-temp-buffer
      (unless (eq 0 (apply #'process-file "git" nil (list (current-buffer) t) nil args))
        (error "Git %s failed; check the connector source" (car args)))
      (string-trim (buffer-string)))))

(defun niwa-connector--publish (source &optional replace)
  "Stage and publish a package from SOURCE, optionally replacing REPLACE by name."
  (when (file-remote-p source) (user-error "Connector source paths must be local"))
  (let ((base (niwa-connector--directory))
        (local (file-directory-p source)))
    (unless (or local (string-match-p "\\`\\(?:https://[^/@]+\\|ssh://[^/]+\\)/.+\\'" source))
      (user-error "Use a local connector directory or an HTTPS/SSH Git URL"))
    (when local
      (setq source (file-truename source))
      (niwa-connector-read-package source)
      (when (file-in-directory-p base source)
        (user-error "The connector source contains the install directory")))
    (make-directory base t)
    (let* ((stage (make-temp-file (file-name-concat base ".stage-") t))
           (package-root (file-name-concat stage "package"))
           (metadata (file-name-concat package-root ".niwa-source"))
           (previous (file-name-concat stage "previous")))
      (unwind-protect
          (progn
            (if local (copy-directory source package-root)
              (niwa-connector--git stage "clone" "--depth" "1" "--" source package-root))
            (let* ((package (niwa-connector-read-package package-root))
                   (name (niwa-connector-package-name package))
                   (dest (niwa-connector--installed-root name))
                   (revision (unless local (niwa-connector--git package-root "rev-parse" "HEAD"))))
              (when (or (file-exists-p metadata) (file-symlink-p metadata))
                (error "Connector package includes the reserved .niwa-source file"))
              (write-region source nil metadata nil 'silent)
              (if replace
                  (progn
                    (unless (equal replace name) (error "Connector update changed its name"))
                    (rename-file dest previous)
                    (unwind-protect (rename-file package-root dest)
                      (unless (file-exists-p dest) (rename-file previous dest)))
                    (delete-directory previous t))
                (niwa-connector--with-package-lock name (lambda () (rename-file package-root dest))))
              (niwa-diagnostic-message 'global "Installed connector %s %s (%s)" name
                                       (niwa-connector-package-version package)
                                       (or revision "local snapshot"))
              name))
        ;; Keep the last working package if rollback itself failed.
        (unless (file-exists-p previous) (delete-directory stage t))))))

;;;###autoload
(defun niwa-connector-install (source)
  "Install the connector at SOURCE without starting a connection."
  (interactive "sConnector Git URL or local path: ")
  (niwa-with-diagnostic-errors 'global (niwa-connector--publish source)))

(defun niwa-connector--read-installed-name (prompt)
  "Read an installed connector name using PROMPT."
  (completing-read prompt (niwa-connector--package-names) nil t))

(defun niwa-connector--assert-stopped (name)
  "Refuse to replace or remove package NAME while it is running."
  (maphash (lambda (_key instance)
             (when (equal name (niwa-connector-package-name
                                (niwa-connector--instance-package instance)))
               (user-error "Pause connections using %s first" name)))
           niwa-connector--instances))

;;;###autoload
(defun niwa-connector-update (name)
  "Replace installed connector NAME with a validated snapshot of its source."
  (interactive (list (niwa-connector--read-installed-name "Update connector: ")))
  (niwa-with-diagnostic-errors 'global
    (niwa-connector--assert-stopped name)
    (let ((root (niwa-connector--installed-root name)))
      (unless (member name (niwa-connector--package-names)) (user-error "Unknown connector"))
      (niwa-connector--with-package-lock
       name (lambda ()
              (niwa-connector--publish
               (with-temp-buffer
                 (insert-file-contents (file-name-concat root ".niwa-source"))
                 (buffer-string))
               name))))))

(defun niwa-connector--assert-unreferenced (name)
  "Refuse to remove package NAME if it still has connections."
  (let ((references (file-name-concat (niwa-connector--directory) ".connections" name)))
    (when (and (file-directory-p references) (directory-files references nil "\\`[^.]"))
      (user-error "Remove the connections using %s first" name))))

;;;###autoload
(defun niwa-connector-remove (name)
  "Remove installed connector NAME without deleting workspace data."
  (interactive (list (niwa-connector--read-installed-name "Remove connector: ")))
  (niwa-with-diagnostic-errors 'global
    (niwa-connector--assert-stopped name)
    (unless (member name (niwa-connector--package-names)) (user-error "Unknown connector"))
    (niwa-connector--assert-unreferenced name)
    (when (yes-or-no-p (format "Remove connector %s? " name))
      (niwa-connector--with-package-lock
       name (lambda ()
              (niwa-connector--with-package-lock
               name (lambda ()
                      (niwa-connector--assert-unreferenced name)
                      (delete-directory (niwa-connector--installed-root name) t))
               'registration))))))

;;;###autoload
(defun niwa-connector-list ()
  "Return installed connector names, or display them interactively."
  (interactive)
  (let ((names (niwa-connector--package-names)))
    (when (called-interactively-p 'interactive)
      (niwa-diagnostic-message 'global "%s" (if names (string-join names ", ")
                                              "No connectors installed")))
    names))


;;; Connection transport

(defconst niwa-connector--max-line (expt 2 20)
  "Upper bound on a decoded connector message, in characters.")

(defun niwa-connector--key (workspace connection)
  "Return the instance key for CONNECTION in WORKSPACE."
  (cons (niwa-workspace-root workspace) connection))

(defun niwa-connector-local-package (name instance)
  "Return NAME's package for INSTANCE, or the installed one when stopped."
  (when-let* ((package (if instance (niwa-connector--instance-package instance)
                         (ignore-errors (niwa-connector-read-package (niwa-connector--installed-root name)))))
              ((equal name (niwa-connector-package-name package))))
    package))

(defun niwa-connector--connection-package (workspace connection)
  "Resolve WORKSPACE's configured CONNECTION package without starting it."
  (when-let* ((settings (niwa-workspace-inbox-connection-settings workspace connection))
              ((not (plist-get settings :removed)))
              (name (car (plist-get settings :source))))
    (niwa-connector-local-package name (gethash (niwa-connector--key workspace connection) niwa-connector--instances))))

(defun niwa-connector-inbox-actions (workspace connection)
  "Return local thread limits for WORKSPACE's CONNECTION without starting it."
  (when-let* ((package (niwa-connector--connection-package workspace connection)))
    (niwa-connector-package-inbox-actions package)))

(defun niwa-connector-outbox-action (workspace connection operation)
  "Resolve OPERATION on WORKSPACE's CONNECTION without starting a connector."
  (or (when-let* ((package (niwa-connector--connection-package workspace connection)))
        (cdr (assoc operation (niwa-connector-package-outbox-actions package))))
      (user-error "Outbox: operation or input unsupported.  Ask the owner to check the installed connector and update it if needed (M-x niwa-connector-update)")))

(defun niwa-connector--supports-value-p (action value)
  "Check the staged text or publication update VALUE against ACTION."
  (let ((inputs (gethash "inputs" action)))
    (pcase (gethash "effect" action)
      ("reply" (let ((limit (gethash "text" inputs)))
                 (and (stringp value) (or (not (integerp limit)) (<= (length value) limit)))))
      ("pull_request" (or (not value) (gethash "update_of" inputs))))))

(defun niwa-connector-check-outbox (action args)
  "Check authorized ARGS exactly against the declared ACTION."
  (let ((inputs (gethash "inputs" action)) seen)
    ;; gptel supplies nil for omitted optional arguments.
    (cl-loop for (key value) on args by #'cddr
             do (when (or (memq key seen) (not (keywordp key))
                          (and value (not (memq key '(:operation :connection)))
                               (not (gethash (substring (symbol-name key) 1) inputs))))
                  (user-error "Outbox: unexpected or duplicate input %s" key))
             do (push key seen))
    (cl-loop for field being the hash-keys of inputs using (hash-values type)
             for value = (plist-get args (intern (concat ":" field)))
             unless (if (equal type "optional_boolean") (memq value '(nil t :false :json-false))
                      (or (and (equal type "one_of") (null value))
                          (and (stringp value) (not (string-blank-p value)))))
             do (user-error "Outbox: missing or invalid %s" field))
    (if (equal (gethash "effect" action) "reply")
        (unless (niwa-connector--supports-value-p action (plist-get args :text))
          (user-error "Outbox: Shorten the reply to at most %d characters" (gethash "text" inputs)))
      (unless (xor (plist-get args :branch) (plist-get args :update_of))
        (user-error "Outbox: supply branch or update_of, not both")))))

(cl-defmethod niwa-workspace-adapter-supports-p ((adapter niwa-connector--instance) operation value)
  "Recheck OPERATION and VALUE against ADAPTER's running package."
  (cl-loop for (_ . action) in (niwa-connector-package-outbox-actions (niwa-connector--instance-package adapter))
           thereis (and (equal operation (gethash "effect" action)) (niwa-connector--supports-value-p action value))))

(defun niwa-connector--log (instance format-string &rest args)
  "Append FORMAT-STRING with ARGS to INSTANCE's stderr log."
  (when-let* ((buffer (niwa-connector--instance-log instance)) ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (save-excursion
        (goto-char (point-max))
        (insert (apply #'format format-string args) "\n")))))

(defun niwa-connector--emit (process message)
  "Write the JSON object MESSAGE to PROCESS as one line."
  (let ((line (json-serialize message)))
    (when (> (length line) niwa-connector--max-line) (error "Connector message is too long"))
    (process-send-string process (concat line "\n"))))

(defun niwa-connector--facts (object)
  "Convert a flat facts JSON OBJECT to a rule matcher plist."
  (unless (hash-table-p object) (error "Expected a connector facts object"))
  (let (facts)
    (maphash (lambda (key value)
               (when (or (stringp value) (numberp value) (memq value '(t nil :false :null)))
                 (push (intern (concat ":" key)) facts)
                 (push value facts)))
             object)
    (nreverse facts)))

(defun niwa-connector--ack (instance process event-id)
  "Acknowledge persisted EVENT-ID only on INSTANCE's original PROCESS."
  (when (and (eq process (niwa-connector--instance-process instance))
             (process-live-p process))
    (condition-case nil
        (niwa-connector--emit process (list :type "ack" :event_id event-id))
      (error (niwa-connector--log instance "Could not write an event acknowledgement")))))

(defun niwa-connector--event (instance process message)
  "Submit MESSAGE from INSTANCE to Inbox and ack on PROCESS after persistence."
  (let ((id (gethash "event_id" message)) (thread (gethash "thread_id" message)))
    (when (eq thread :null) (setq thread nil))
    (unless (and (niwa-connector--text-p id) (or (null thread) (niwa-connector--text-p thread)))
      (error "Invalid connector event or thread ID"))
    (niwa-workspace-inbox-submit
     (niwa-connector--instance-workspace instance) (niwa-connector--instance-connection instance)
     (list :event-id id :thread-id thread :facts (niwa-connector--facts (gethash "facts" message)))
     (lambda (ok) (when ok (niwa-connector--ack instance process id)))
     (lambda () (and (eq 'configured (niwa-connector--instance-phase instance))
                     (eq process (niwa-connector--instance-process instance))
                     (process-live-p process))))))

(defun niwa-connector--result (instance message)
  "Settle an outstanding send or status query on INSTANCE from MESSAGE."
  (let* ((id (gethash "send_id" message))
         (pending (niwa-connector--instance-pending instance))
         (request (gethash id pending)))
    (when request
      (let* ((send (car request)) (callback (cdr request))
             (workspace (niwa-connector--instance-workspace instance))
             (connection (niwa-connector--instance-connection instance))
             (remote (gethash "remote_id" message)) (url (gethash "url" message))
             (outcome (pcase (gethash "state" message)
                        ("sent" (unless (niwa-connector--text-p remote)
                                  (error "Missing remote ID in accepted send")) 'sent)
                        ("gone" 'gone) ("not_sent" 'refused) ("unknown" 'unknown)
                        (_ (error "Unknown connector send outcome"))))
             (reason (when (eq 'refused outcome)
                       (niwa-connector--log instance "Send refused: %s" (gethash "error" message))
                       (format "%s: Send refused (connector-send-refused). See the connector log in Emacs."
                               (niwa-connector-package-name (niwa-connector--instance-package instance)))))
             (evidence (list :remote-id remote :url (and (stringp url) url) :reason reason)))
        (if callback
            (progn
              (pcase outcome
                ('sent (niwa-workspace-outbox-write-ack workspace id (append evidence send)))
                ('gone (niwa-workspace-outbox-write-gone
                        workspace connection (plist-get send :thread-id) send)))
              (funcall callback (pcase outcome ('sent t) ('unknown nil) (_ outcome)) reason))
          (niwa-workspace-outbox-reconcile-send workspace connection id outcome evidence))
        (remhash id pending)
        (when (memq outcome '(unknown refused))
          (niwa-connector--log instance "Send %s: %s%s" id outcome
                               (if reason (concat " — " reason) "")))))))

(defun niwa-connector--request (instance process send &optional callback)
  "Ask INSTANCE on PROCESS for SEND's status, or send it if CALLBACK is given."
  (let ((id (plist-get send :id)) (pending (niwa-connector--instance-pending instance)))
    (puthash id (cons send callback) pending)
    (condition-case err
        (niwa-connector--emit
         process (if callback (list :type "send" :send_id id :thread_id (plist-get send :thread-id)
                                    :text (plist-get send :text) :in_reply_to (plist-get send :event-ref))
                   (list :type "status" :send_id id)))
      (error (remhash id pending) (signal (car err) (cdr err))))))

(cl-defmethod niwa-workspace-adapter-available-p ((adapter niwa-connector--instance))
  "Return non-nil if ADAPTER is configured and can post."
  (and (eq 'configured (niwa-connector--instance-phase adapter))
       (process-live-p (niwa-connector--instance-process adapter))
       (eq t (gethash "can_post" (niwa-connector--instance-configuration adapter)))))

(cl-defmethod niwa-workspace-adapter-send ((adapter niwa-connector--instance) send-record callback)
  "Send SEND-RECORD through ADAPTER and settle it via CALLBACK."
  (unless (and (niwa-workspace-adapter-available-p adapter)
               (equal (niwa-connector--instance-connection adapter) (plist-get send-record :connection)))
    (signal 'niwa-workspace-outbox-refused '("Connector is not available for this connection")))
  (niwa-connector--request adapter (niwa-connector--instance-process adapter) send-record callback))

(cl-defmethod niwa-publication-adapter-destination ((adapter niwa-connector--instance))
  "Return the repository and base branch ADAPTER can publish to, or nil."
  (let ((configuration (niwa-connector--instance-configuration adapter)))
    (when (and (niwa-workspace-adapter-available-p adapter)
               (eq t (gethash "can_publish" configuration))
               (niwa-connector--text-p (gethash "publish_repository" configuration))
               (niwa-connector--text-p (gethash "publish_base" configuration)))
      (list :repository (gethash "publish_repository" configuration)
            :base-branch (gethash "publish_base" configuration)))))

(cl-defmethod niwa-publication-adapter-publish ((adapter niwa-connector--instance) request callback)
  "Ask ADAPTER to publish the approved REQUEST; settle through CALLBACK."
  (unless (and (niwa-publication-adapter-destination adapter)
               (equal (niwa-connector--instance-connection adapter) (plist-get request :connection)))
    (signal 'niwa-workspace-outbox-refused '("Connector cannot publish for this connection")))
  (let ((id (plist-get request :id)) (pending (niwa-connector--instance-pending adapter)))
    (puthash id (cons request callback) pending)
    (condition-case err
        (niwa-connector--emit
         (niwa-connector--instance-process adapter)
         (list :type "publish" :send_id id :draft t
               :repository (plist-get request :repository) :base_branch (plist-get request :base-branch)
               :base_sha (plist-get request :base-sha) :branch (plist-get request :branch)
               :head_sha (plist-get request :head-sha) :tree_sha (plist-get request :tree-sha)
               :expected_remote_head (or (plist-get request :expected-remote-head) :null)
               :expected_remote_id (or (plist-get request :expected-remote-id) :null)
               :title (plist-get request :title) :body (plist-get request :body)
               :bundle_path (plist-get request :bundle) :bundle_sha256 (plist-get request :bundle-sha)))
      (error (remhash id pending) (signal (car err) (cdr err))))))

(defun niwa-connector--publish-result (instance message)
  "Settle INSTANCE's outstanding publication from MESSAGE, writing evidence first."
  (let* ((id (gethash "send_id" message))
         (pending (niwa-connector--instance-pending instance))
         (request (gethash id pending)))
    (when request
      (let* ((text (lambda (key) (let ((v (gethash key message)))
                                   (cond ((niwa-connector--text-p v) v) ((integerp v) (number-to-string v))))))
             (outcome (pcase (gethash "state" message)
                        ("sent" 'sent) ("gone" 'gone) ("not_sent" 'refused) ("unknown" 'unknown)
                        (_ (error "Unknown connector publish outcome"))))
             (result (list :remote-id (funcall text "remote_id") :url (funcall text "url")
                           :head-sha (funcall text "head_sha") :thread-id (funcall text "thread_id")
                           :reason (when (eq 'refused outcome)
                                     (niwa-connector--log instance "Publish refused: %s" (gethash "error" message))
                                     "Publication refused. See the connector log in Emacs."))))
        (when (eq 'sent outcome)
          (unless (plist-get result :remote-id) (error "Missing remote ID in accepted publication"))
          (niwa-workspace-outbox-write-ack
           (niwa-connector--instance-workspace instance) id
           (append (list :id id :connection (niwa-connector--instance-connection instance)) result)))
        (funcall (cdr request) outcome result)
        (remhash id pending)))))

(defun niwa-connector--configure-timeout (instance process &optional retry-in)
  "Watch PROCESS for configuration of INSTANCE after RETRY-IN seconds."
  (when-let* ((timer (niwa-connector--instance-timer instance))) (cancel-timer timer))
  (setf (niwa-connector--instance-timer instance)
        (run-at-time (+ 30 (if (numberp retry-in) (min 86400 (max 0 retry-in)) 0))
                     nil (lambda ()
                           (niwa-connector--log instance "Configuration timed out")
                           (delete-process process)))))

(defun niwa-connector--configured (instance process message)
  "Record INSTANCE's configuration MESSAGE and recover via PROCESS if usable."
  (when-let* ((timer (niwa-connector--instance-timer instance))) (cancel-timer timer))
  (setf (niwa-connector--instance-timer instance) nil
        (niwa-connector--instance-configuration instance) message)
  (cond
   ((niwa-connector--instance-probe instance)
    (unless (eq t (gethash "ok" message))
      (niwa-connector--log instance "Configuration failed: %s" (gethash "error" message)))
    (delete-process process))
   ((not (eq t (gethash "ok" message)))
    (niwa-connector--log instance "Configuration failed: %s" (gethash "error" message))
    (if (eq t (gethash "retryable" message))
        (niwa-connector--configure-timeout instance process (gethash "retry_in" message))
      (setf (niwa-connector--instance-phase instance) 'failed)
      (delete-process process)))
   (t
    (setf (niwa-connector--instance-phase instance) 'configured)
    (process-put process 'niwa-configured-at (float-time))
    (let* ((workspace (niwa-connector--instance-workspace instance))
           (connection (niwa-connector--instance-connection instance))
           (provides (niwa-connector-package-provides (niwa-connector--instance-package instance))))
      (when (member "outbox" provides)
        (when (niwa-workspace-adapter-available-p instance)
          (niwa-workspace-outbox-register-adapter workspace connection instance))
        (niwa-workspace-outbox-replay workspace instance connection)
        (niwa-publication-replay workspace connection)
        (dolist (send (niwa-workspace-outbox-sends workspace))
          (when (and (eq 'unknown (plist-get send :status))
                     (equal connection (plist-get send :connection)))
            (niwa-connector--request instance process send))))
      (when (and (member "inbox" provides) (eq t (gethash "can_read" message)))
        (niwa-workspace-inbox-replay workspace connection))))))

(defun niwa-connector-redact (text)
  "Return a display-safe copy of string TEXT with token-like strings masked."
  (when (stringp text)
    (let ((case-fold-search t))
      (truncate-string-to-width
       (replace-regexp-in-string
        (concat "\\(?:bearer[ \t]+\\|\\(?:token\\|password\\|api[-_ ]key\\)[=:][ \t]*\\)"
                "[\"']?[^[:space:]\"',;]+\\|\\(?:gh[pousr]_\\|github_pat_\\|glpat-\\|sk-\\)[[:alnum:]_-]+"
                "\\|[[:alnum:]_-]\\{32,\\}")
        "[redacted]" (replace-regexp-in-string "[[:cntrl:]]" " " text)) 500))))

(defun niwa-connector-configuration-result (connector message)
  "Project CONNECTOR's configured MESSAGE, keeping raw errors in its log."
  (if (and message (eq t (gethash "ok" message)))
      (list :ok t :account (niwa-connector-redact (gethash "account" message))
            :canRead (pcase (gethash "can_read" message) ('t t) (:false :json-false) (_ nil))
            :canPost (if (eq t (gethash "can_post" message)) t :json-false)
            :credentialIsolation "credential isolation: not verified; same-account tools may have access")
    (let ((code (if message "connector-config-rejected" "connector-no-reply")))
      (list :ok :json-false :code code
            :error (format "%s: %s (%s). See the connector log in Emacs."
                           connector (if message "Configuration rejected" "No configuration reply") code)))))

(defun niwa-connector-configuration-summary (connector message)
  "Describe CONNECTOR's configured MESSAGE, or a failure if nil."
  (let ((result (niwa-connector-configuration-result connector message)))
    (if (eq t (plist-get result :ok))
        (format "● %s (read %s, post %s) · %s" (or (plist-get result :account) "Configured")
                (pcase (plist-get result :canRead) ('t "✓") ('nil "unknown") (_ "✗"))
                (if (eq t (plist-get result :canPost)) "✓" "✗")
                (plist-get result :credentialIsolation))
      (plist-get result :error))))

(defun niwa-connector--finish-fetch (process id status &optional body)
  "Settle PROCESS's fetch ID with STATUS and BODY, or cancel if STATUS is nil."
  (when-let* ((pending (process-get process 'niwa-fetches))
              (entry (gethash id pending)))
    (remhash id pending)
    (cancel-timer (nth 2 entry))
    (when status (funcall (nth 1 entry) status body))))

(defun niwa-connector--inbox-reading-p (instance)
  "Return non-nil if INSTANCE declared and configured Inbox reads."
  (and (eq 'configured (niwa-connector--instance-phase instance))
       (member "inbox" (niwa-connector-package-provides (niwa-connector--instance-package instance)))
       (eq t (gethash "can_read" (niwa-connector--instance-configuration instance)))))

(defun niwa-connector-inbox-view (workspace thread event)
  "Return the live view name applicable to WORKSPACE's THREAD or EVENT.
Each wire target selects one fetch operation.  Ambiguous or malformed
declarations cannot enable an address, even when lookup is supported."
  (when-let* ((key (niwa-connector--key workspace (plist-get thread :connection)))
              (instance (gethash key niwa-connector--instances))
              ((niwa-connector--inbox-reading-p instance))
              ((process-live-p (niwa-connector--instance-process instance)))
              (config (niwa-connector--instance-configuration instance))
              ((eq t (gethash (if event "can_fetch" "can_review") config)))
              (views (gethash "inbox_views" config))
              ((vectorp views))
              (target (if event "event_id" "thread_id"))
              (matches (seq-filter (lambda (item) (and (hash-table-p item) (equal target (gethash "target" item))))
                                   views))
              ((length= matches 1))
              (view (elt matches 0))
              (name (gethash "name" view))
              ((niwa-connector--name-p name))
              ((seq-every-p (lambda (field) (member field (if event '("name" "target" "kinds" "surfaces")
                                                            '("name" "target" "thread_prefix"))))
                            (hash-table-keys view))))
    (when (if event
              (cl-loop for (field . fact) in '(("kinds" . :kind) ("surfaces" . :surface))
                       for options = (gethash field view)
                       always (or (not options) (and (vectorp options) (seq-every-p #'niwa-connector--text-p options)
                                                     (seq-contains-p options (plist-get event fact)))))
            (let ((prefix (gethash "thread_prefix" view)))
              (or (not prefix) (and (niwa-connector--text-p prefix)
                                    (string-prefix-p prefix (plist-get thread :thread-id))))))
      name)))

(defun niwa-connector-fetch (workspace connection target callback)
  "Fetch TARGET on WORKSPACE's CONNECTION, passing status and text to CALLBACK.
TARGET is an authorized single-key plist with :event_id or :thread_id.
Return a cancellation function."
  (let* ((instance (gethash (niwa-connector--key workspace connection) niwa-connector--instances))
         (process (and instance (niwa-connector--instance-process instance)))
         (configuration (and instance (niwa-connector--instance-configuration instance))))
    (cond
     ((not (and process (process-live-p process) (niwa-connector--inbox-reading-p instance)))
      (funcall callback 'unavailable nil) #'ignore)
     ((not (eq t (gethash (if (plist-get target :thread_id) "can_review" "can_fetch") configuration)))
      (funcall callback 'unsupported nil) #'ignore)
     (t
      (let* ((pending (or (process-get process 'niwa-fetches) (make-hash-table :test #'equal)))
             (serial (1+ (or (process-get process 'niwa-fetch-serial) 0)))
             (id (number-to-string serial)))
        (process-put process 'niwa-fetches pending)
        (process-put process 'niwa-fetch-serial serial)
        (puthash id (list target callback
                          (run-at-time 15 nil #'niwa-connector--finish-fetch process id 'unavailable))
                 pending)
        (condition-case nil
            (niwa-connector--emit process (append (list :type "fetch" :request_id id) target))
          (error (niwa-connector--finish-fetch process id 'unavailable)))
        (lambda () (niwa-connector--finish-fetch process id nil)))))))

(defun niwa-connector--fetch-result (process message)
  "Accept MESSAGE only for its pending target and request on PROCESS."
  (when-let* ((id (gethash "request_id" message))
              (pending (process-get process 'niwa-fetches))
              (target (car (gethash id pending)))
              ((equal (plist-get target :thread_id) (gethash "thread_id" message)))
              ((equal (plist-get target :event_id) (gethash "event_id" message))))
    (let ((body (gethash "body" message)))
      (if (stringp body)
          (niwa-connector--finish-fetch process id 'fetched body)
        (niwa-connector--finish-fetch process id 'unavailable)))))

(defun niwa-connector--dispatch (instance process line)
  "Dispatch one JSON LINE from INSTANCE's current PROCESS."
  (let* ((message (json-parse-string line :null-object :null :false-object :false))
         (phase (niwa-connector--instance-phase instance)))
    (pcase (gethash "type" message)
      ("ready"
       (when (eq phase 'starting)
         (setf (niwa-connector--instance-phase instance) 'configuring)
         (niwa-connector--emit
          process (append (list :type "configure"
                                :connection (niwa-connector--instance-connection instance)
                                :values (niwa-connector--instance-values instance)
                                :state_dir (niwa-connector--instance-state-dir instance))
                          (when (niwa-connector--instance-probe instance) '(:probe t))))))
      ("configured"
       (when (eq phase 'configuring)
         (niwa-connector--configured instance process message)
         (unless (niwa-connector--instance-probe instance)
           (run-hook-with-args 'niwa-connector-status-changed-functions (niwa-connector--instance-workspace instance)))))
      ("poll_health"
       (let ((ok (gethash "ok" message)))
         (when (and (eq phase 'configured) (memq ok '(t :false :null))
                    (not (eq ok (niwa-connector--instance-poll-health instance))))
           (setf (niwa-connector--instance-poll-health instance) ok)
           (run-hook-with-args 'niwa-connector-status-changed-functions (niwa-connector--instance-workspace instance)))))
      ("event"
       (when (niwa-connector--inbox-reading-p instance)
         (niwa-connector--event instance process message)))
      ("send_result" (niwa-connector--result instance message))
      ("publish_result" (niwa-connector--publish-result instance message))
      ("fetch_result" (when (eq phase 'configured) (niwa-connector--fetch-result process message))))))

(defun niwa-connector--filter (instance process chunk)
  "Buffer and dispatch complete lines from PROCESS's CHUNK for INSTANCE."
  (when (eq process (niwa-connector--instance-process instance))
    (process-put process 'niwa-lines (concat (process-get process 'niwa-lines) chunk))
    ;; Writing a response can re-enter this filter; finish the current frame first.
    (unless (process-get process 'niwa-dispatching)
      (process-put process 'niwa-dispatching t)
      (unwind-protect
          (let (input end)
            (while (and (eq process (niwa-connector--instance-process instance))
                        (setq input (process-get process 'niwa-lines))
                        (setq end (string-search "\n" input)))
              (process-put process 'niwa-lines (substring input (1+ end)))
              (if (> end niwa-connector--max-line)
                  (delete-process process)
                (condition-case err (niwa-connector--dispatch instance process (substring input 0 end))
                  (error (niwa-connector--log instance "Message rejected: %s" (car err))))))
            (when (> (length (process-get process 'niwa-lines)) niwa-connector--max-line)
              (delete-process process)))
        (process-put process 'niwa-dispatching nil)))))

(defun niwa-connector--restart (instance)
  "Schedule a new INSTANCE process with capped exponential backoff."
  (let ((failures (niwa-connector--instance-failures instance)))
    (setf (niwa-connector--instance-phase instance) 'backoff
          (niwa-connector--instance-failures instance) (min 7 (1+ failures))
          (niwa-connector--instance-timer instance)
          (run-at-time (min 60 (expt 2 failures)) nil #'niwa-connector--spawn instance))))

(defun niwa-connector--forget (instance)
  "Forget stopped INSTANCE without deleting its diagnostic log."
  (if (niwa-connector--instance-probe instance)
      (unwind-protect
        (delete-directory (niwa-connector--instance-state-dir instance) t)
        (funcall (niwa-connector--instance-probe instance)
                 (niwa-connector--instance-configuration instance)))
    (remhash (niwa-connector--key (niwa-connector--instance-workspace instance)
                                 (niwa-connector--instance-connection instance))
             niwa-connector--instances))
  (when-let* ((callback (niwa-connector--instance-stopped instance))) (funcall callback)))

(defun niwa-connector--sentinel (instance process event)
  "Clean up INSTANCE after PROCESS exits with EVENT."
  (when (and (eq process (niwa-connector--instance-process instance)) (not (process-live-p process)))
    (when-let* ((timer (niwa-connector--instance-timer instance))) (cancel-timer timer))
    (setf (niwa-connector--instance-process instance) nil
          (niwa-connector--instance-timer instance) nil)
    (unless (niwa-connector--instance-probe instance)
      (niwa-workspace-outbox-unregister-adapter (niwa-connector--instance-workspace instance)
                                               (niwa-connector--instance-connection instance) instance))
    (maphash (lambda (_id request)
               (when-let* ((callback (cdr request)))
                 (condition-case err (funcall callback nil)
                   (error (niwa-connector--log instance "Could not settle send: %s" (car err))))))
             (niwa-connector--instance-pending instance))
    (clrhash (niwa-connector--instance-pending instance))
    (when-let* ((pending (process-get process 'niwa-fetches)))
      (maphash (lambda (id _)
                 (condition-case err (niwa-connector--finish-fetch process id 'unavailable)
                   (error (niwa-connector--log instance "Could not settle fetch: %s" (car err)))))
               pending))
    (niwa-connector--log instance "%s" (string-trim event))
    (cond
     ((or (eq 'stopping (niwa-connector--instance-phase instance))
          (niwa-connector--instance-probe instance)) (niwa-connector--forget instance))
     ((eq 'failed (niwa-connector--instance-phase instance)))
     (t (when-let* ((ready-at (process-get process 'niwa-configured-at))
                    ((> (- (float-time) ready-at) 60)))
          (setf (niwa-connector--instance-failures instance) 0))
        (niwa-connector--restart instance)))
    (unless (niwa-connector--instance-probe instance)
      (run-hook-with-args 'niwa-connector-status-changed-functions (niwa-connector--instance-workspace instance)))))

(defvar niwa-connector-environment-functions nil
  "Functions that add environment variables to one connector process.
Each is called with the workspace, the connection name and the package when the
process starts, and returns a list of \"NAME=value\" strings or nil.  An error
is logged to the connection's log and counts as nil.")

(defun niwa-connector--spawn (instance)
  "Start INSTANCE's command and require a configuration reply within 30 seconds."
  (let* ((package (niwa-connector--instance-package instance))
         (name (niwa-connector-package-name package))
         (root (niwa-connector-package-root package))
         (managed (equal root (file-name-as-directory (niwa-connector--installed-root name))))
         (default-directory (if managed (niwa-connector--directory) root))
         (process-environment
          (append (mapcan (lambda (function)
                            (condition-case err
                                (funcall function (niwa-connector--instance-workspace instance)
                                         (niwa-connector--instance-connection instance) package)
                              (error (niwa-connector--log instance "Environment function %S failed: %s"
                                                          function (error-message-string err))
                                     nil)))
                          niwa-connector-environment-functions)
                  (list (concat "NIWA_CONNECTOR_STATE_DIR="
                                (niwa-connector--instance-state-dir instance)))
                  process-environment)))
    (condition-case err
        (let* ((command (niwa-connector-package-command package))
               ;; The supervisor holds the lock; descendants do not inherit it.
               ;; Check the manifest under the lock before using the validated argv.
               (command (if managed
                            (append (list "flock" "-sno" (niwa-connector--lock-directory name) "sh" "-c"
                                          (concat "cd \"$1\" && test \"$(sha256sum < niwa-connector.json)\" = \"$2  -\" "
                                                  "|| { echo 'Connector package changed before launch' >&2; exit 1; }; "
                                                  "shift 2; exec \"$@\"")
                                          "niwa-connector" root (niwa-connector-package-manifest-hash package))
                                    command)
                          command))
               (process (make-process
                        :name (buffer-name (niwa-connector--instance-log instance))
                        :command command
                        :connection-type 'pipe :coding 'utf-8-unix :noquery t
                        :stderr (niwa-connector--instance-log instance)
                        :filter (lambda (p chunk) (niwa-connector--filter instance p chunk))
                        :sentinel (lambda (p event) (niwa-connector--sentinel instance p event)))))
          (setf (niwa-connector--instance-process instance) process
                (niwa-connector--instance-configuration instance) nil
                (niwa-connector--instance-poll-health instance) nil
                (niwa-connector--instance-phase instance) 'starting)
          (niwa-connector--configure-timeout instance process))
      (error
       (niwa-connector--log instance "Could not start connector: %s" (error-message-string err))
       (if (niwa-connector--instance-probe instance)
           (niwa-connector--forget instance)
         (niwa-connector--restart instance))))))

(defun niwa-connector-start (workspace connection package values &optional probe)
  "Start PACKAGE for CONNECTION in WORKSPACE with JSON object VALUES.
Use only accepted provider settings and never credential values.  PROBE
is a completion function for a one-shot configuration test, called with
the configured message or nil if no reply arrived.  No events are read
or posted by the probe."
  (unless (and (niwa-connector--name-p connection) (hash-table-p values))
    (error "Invalid connector name or values"))
  (let* ((key (niwa-connector--key workspace connection))
         (state-dir (file-name-concat (niwa-workspace-state-dir workspace)
                                      "state" "connector-data" connection)))
    (when (or (file-remote-p state-dir) (file-remote-p (niwa-connector-package-root package)))
      (user-error "Connectors require a local workspace store and package"))
    (if probe
        (setq state-dir (make-temp-file "niwa-connector-probe-" t))
      (when (gethash key niwa-connector--instances) (user-error "Connection %s already started" connection))
      (niwa-workspace-writer-require workspace)
      (make-directory state-dir t))
    (let ((instance (make-niwa-connector--instance
                     :workspace workspace :connection connection :package package :values values
                     :state-dir state-dir :probe probe :failures 0 :pending (make-hash-table :test #'equal)
                     :log (get-buffer-create (format "*niwa connector%s %s: %s*"
                                                    (if probe " probe" "") (car key) connection)))))
      (unless probe (puthash key instance niwa-connector--instances))
      (niwa-connector--spawn instance)
      instance)))

(defun niwa-connector-stop (workspace connection &optional stopped)
  "Stop CONNECTION in WORKSPACE, closing stdin first, then call STOPPED."
  (if-let* ((instance (gethash (niwa-connector--key workspace connection) niwa-connector--instances)))
      (progn
        (when stopped (setf (niwa-connector--instance-stopped instance) stopped))
        (unless (eq 'stopping (niwa-connector--instance-phase instance))
          (setf (niwa-connector--instance-phase instance) 'stopping)
          (when-let* ((timer (niwa-connector--instance-timer instance))) (cancel-timer timer))
          (niwa-workspace-outbox-unregister-adapter workspace connection instance)
          (if-let* ((process (niwa-connector--instance-process instance)) ((process-live-p process)))
              (progn
                (setf (niwa-connector--instance-timer instance) (run-at-time 2 nil #'delete-process process))
                (ignore-errors (process-send-eof process)))
            (setf (niwa-connector--instance-timer instance) nil)
            (if process (niwa-connector--sentinel instance process "Stopped")
              (niwa-connector--forget instance)))))
    (when stopped (funcall stopped))))

(provide 'niwa-connector)
;;; niwa-connector.el ends here
