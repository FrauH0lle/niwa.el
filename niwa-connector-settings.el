;;; niwa-connector-settings.el --- Workspace connection settings -*- lexical-binding: t -*-

;;; Commentary:

;; Connector descriptions supply defaults.  Workspace JSON stores explicit
;; overrides; Inbox owns the last accepted effective policy and grant epoch.

;;; Code:

(require 'niwa-connector)
(require 'niwa-coordination)
(require 'niwa-workspace-inbox)
(require 'wid-edit)

(defconst niwa-connections--absent (make-symbol "absent")
  "Marker distinguishing unset values from JSON booleans and null.")

(defun niwa-connections--directory (workspace)
  "Return the directory of connection settings in WORKSPACE."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "connections"))

(defun niwa-connections--file (workspace connection)
  "Return the settings file for CONNECTION in WORKSPACE."
  (unless (niwa-connector--name-p connection) (user-error "Invalid connection name"))
  (file-name-concat (niwa-connections--directory workspace) (concat connection ".json")))

(defun niwa-connections--read (file)
  "Read a JSON object from FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((object (json-parse-buffer)))
      (unless (hash-table-p object) (error "Expected a JSON object in %s" file))
      object)))

(defun niwa-connections--keys (object)
  "Return OBJECT's JSON keys in deterministic order."
  (sort (hash-table-keys object) #'string<))

(defun niwa-connections--object (&optional object)
  "Return JSON OBJECT, or an empty object when absent."
  (cond ((null object) (make-hash-table :test #'equal))
        ((hash-table-p object) object)
        (t (error "Expected a JSON object"))))

(defun niwa-connections--sorted-json (value)
  "Copy JSON VALUE with deterministically ordered object keys."
  (cond ((hash-table-p value)
         (let ((object (niwa-connections--object)))
           (dolist (key (niwa-connections--keys value) object)
             (puthash key (niwa-connections--sorted-json (gethash key value)) object))))
        ((vectorp value) (vconcat (mapcar #'niwa-connections--sorted-json value)))
        (t value)))

(defun niwa-connections--value-p (value type field)
  "Return non-nil if VALUE fits description FIELD of TYPE."
  (pcase type
    ("string" (and (stringp value) (or (not (eq t (gethash "required" field)))
                                      (not (string-empty-p value)))))
    ("integer" (and (integerp value) (>= value (gethash "minimum" field value))))
    ("boolean" (memq value '(t :false)))
    ("array" (and (vectorp value)
                   (cl-every (lambda (item) (niwa-connections--value-p
                                             item (gethash "items" field "string")
                                             (niwa-connections--object)))
                             value)))))

(defun niwa-connections--provider-values (fields overrides)
  "Return validated provider settings from FIELDS and OVERRIDES, excluding secrets."
  (let ((values (niwa-connections--object)))
    (dolist (key (niwa-connections--keys overrides))
      (unless (or (member key '("inbox" "outbox")) (gethash key fields))
        (error "Unknown connector setting %s" key)))
    (dolist (key (niwa-connections--keys fields))
      (let* ((field (niwa-connections--object (gethash key fields)))
             (explicit (gethash key overrides niwa-connections--absent))
             (default (gethash "default" field niwa-connections--absent))
             (value (if (eq explicit niwa-connections--absent) default explicit)))
        (cond
         ((eq t (gethash "secret" field))
          (unless (and (eq explicit niwa-connections--absent) (eq default niwa-connections--absent))
            (error "Secret setting %s belongs to the connector, not Niwa" key)))
         ((eq value niwa-connections--absent)
          (when (eq t (gethash "required" field)) (error "Setting %s is required" key)))
         ((niwa-connections--value-p value (gethash "type" field) field) (puthash key value values))
         (t (error "Invalid value for setting %s" key)))))
    values))

(defun niwa-connections--permission (value &optional allow-inherit)
  "Convert VALUE to core reply permission; ALLOW-INHERIT permits a rule override."
  (pcase value
    ((or 'nil "draft_only") 'draft-only)
    ("reviewed" 'reviewed) ("allow" 'allow)
    ("inherit" (if allow-inherit 'inherit (error "Connection ceiling cannot inherit")))
    (_ (error "Invalid reply permission"))))

(defun niwa-connections--matcher (object)
  "Convert OBJECT to a flat Inbox matcher, accepting arrays as alternatives."
  (cl-loop for key in (niwa-connections--keys (niwa-connections--object object))
           for val = (gethash key object)
           do (when (member key '("semantic" "criterion"))
                (error "Unsupported matcher criterion %s" key))
           append (list (intern (concat ":" key))
                        (if (vectorp val)
                            (cons :any (mapcar #'niwa-connections--scalar val))
                          (niwa-connections--scalar val)))))

(defun niwa-connections--scalar (value)
  "Convert a JSON scalar VALUE for Inbox matching."
  (cond ((or (memq value '(t :false :null)) (numberp value) (stringp value)) value)
        (t (error "Matcher values must be scalars or arrays of alternatives"))))

(defun niwa-connections--section (section description overrides keys)
  "Overlay SECTION from DESCRIPTION and OVERRIDES, permitting only KEYS."
  (let ((effective (copy-hash-table (niwa-connections--object (gethash section description)))))
    (maphash (lambda (key value) (puthash key value effective))
             (niwa-connections--object (gethash section overrides)))
    (dolist (key (niwa-connections--keys effective))
      (unless (member key keys) (error "Unknown %s setting %s" section key)))
    effective))

(defun niwa-connections--effective (package description overrides)
  "Resolve effective PACKAGE settings from DESCRIPTION and OVERRIDES."
  (let* ((provider (niwa-connections--provider-values
                    (niwa-connections--object (gethash "fields" description)) overrides))
         (outbox (niwa-connections--section "outbox" description overrides '("reply_permission")))
         (inbox (niwa-connections--section
                 "inbox" description overrides
                 '("start_rules" "follow_up_when" "close_when" "notify_owner_when"
                   "inactivity_seconds" "semantic" "on_new_thread")))
         (source-fields (gethash "source_fields" description []))
         (rules (gethash "start_rules" inbox niwa-connections--absent))
         (idle (gethash "inactivity_seconds" inbox))
         (criterion (gethash "semantic" inbox niwa-connections--absent))
         (routing (gethash "on_new_thread" inbox "start_task"))
         names)
    (unless (and (or (eq rules niwa-connections--absent) (vectorp rules))
                 (or (null idle) (and (integerp idle) (> idle 0))))
      (error "Invalid Inbox start rules or inactivity timeout"))
    (unless (or (eq criterion niwa-connections--absent)
                (and (stringp criterion) (<= (length criterion) 2000)
                     (not (string-blank-p criterion))))
      (error "Inbox semantic criterion must be a non-blank string of up to 2000 characters"))
    (unless (member routing '("start_task" "ask_router"))
      (error "Invalid Inbox on_new_thread: use start_task or ask_router"))
    (unless (and (vectorp source-fields)
                 (cl-every (lambda (key) (and (stringp key) (gethash key provider))) source-fields))
      (error "Invalid connector source fields"))
    (list :source (cons (niwa-connector-package-name package)
                        (mapcar (lambda (key) (cons key (gethash key provider)))
                                (sort (append source-fields nil) #'string<)))
          :provider-values (json-serialize provider)
          :outbox (list :reply_permission (niwa-connections--permission (gethash "reply_permission" outbox)))
          :inbox
          (append
           (unless (and (eq rules niwa-connections--absent) (stringp criterion))
             (list :start_rules
                   (mapcar (lambda (rule)
                             (let ((name (gethash "name" rule)))
                               (dolist (key (niwa-connections--keys rule))
                                 (unless (member key '("name" "when" "reply_permission"))
                                   (error "Unsupported start-rule criterion %s" key)))
                               (unless (and (niwa-connector--text-p name) (not (member name names))
                                            (hash-table-p (gethash "when" rule)))
                                 (error "Start rules need unique names and a matcher"))
                               (push name names)
                               (list :name name :when (niwa-connections--matcher (gethash "when" rule))
                                     :reply_permission
                                     (niwa-connections--permission (gethash "reply_permission" rule "inherit") t))))
                           (if (vectorp rules) rules []))))
           (list :follow_up_when (niwa-connections--matcher (gethash "follow_up_when" inbox))
                :close_when (niwa-connections--matcher (gethash "close_when" inbox))
                :notify_owner_when (niwa-connections--matcher (gethash "notify_owner_when" inbox))
                 :inactivity_seconds idle)
           (when (stringp criterion) (list :semantic criterion))
           (when (equal routing "ask_router") (list :on_new_thread 'ask-router)))
          :rule-values (json-serialize (list :inbox (niwa-connections--sorted-json inbox)
                                             :outbox (niwa-connections--sorted-json outbox))))))

(defun niwa-connections--names (workspace)
  "Return the connection names stored in WORKSPACE."
  (let ((directory (niwa-connections--directory workspace)))
    (when (and (not (file-remote-p directory)) (file-directory-p directory))
      (cl-loop for file in (directory-files directory nil "\\.json\\'")
               for name = (file-name-sans-extension file)
               when (niwa-connector--name-p name) collect name))))

(defun niwa-connections--config (workspace connection)
  "Read and validate WORKSPACE's CONNECTION data and installed package.
Return (CONFIG PACKAGE DESCRIPTION EFFECTIVE)."
  (let* ((config (niwa-connections--read (niwa-connections--file workspace connection)))
         (name (gethash "connector" config))
         (enabled (gethash "enabled" config t))
         (overrides (gethash "values" config)))
    (unless (and (niwa-connector--name-p name) (memq enabled '(t :false))
                 (hash-table-p overrides))
      (error "Invalid connection file for %s" connection))
    (let* ((package (niwa-connector-read-package (niwa-connector--installed-root name)))
           (description (niwa-connections--read (niwa-connector-package-settings package))))
      (unless (equal name (niwa-connector-package-name package)) (error "Connector name changed"))
      (list config package description (niwa-connections--effective package description overrides)))))

(defun niwa-connections--narrowing-p (old effective)
  "Return non-nil only when EFFECTIVE provably narrows OLD without changing inputs."
  (and (equal (plist-get old :source) (plist-get effective :source))
       (equal (plist-get old :provider-values) (plist-get effective :provider-values))
       (equal (plist-get old :inbox) (plist-get effective :inbox))
       (niwa-workspace-inbox--settings-narrowing-p old effective)))

(defun niwa-connections--instance (workspace connection)
  "Return the running instance for CONNECTION in WORKSPACE, if any."
  (gethash (niwa-connector--key workspace connection) niwa-connector--instances))

(defun niwa-connections--sync (workspace connection)
  "Activate CONNECTION in WORKSPACE only under its accepted effective settings."
  (let (pending)
    (condition-case err
        (pcase-let* ((`(,config ,package ,_description ,effective)
                      (niwa-connections--config workspace connection))
                     (old (niwa-workspace-inbox-connection-settings workspace connection))
                     (instance (niwa-connections--instance workspace connection)))
          (niwa-connections--check-source old effective)
          (when (niwa-connections--narrowing-p old effective)
            (niwa-workspace-inbox-commit-settings workspace connection effective)
            (setq old effective))
          (if (and (eq t (gethash "enabled" config t)) old)
              (unless instance
                (niwa-connector-start workspace connection package
                                      (json-parse-string (plist-get old :provider-values))))
            (niwa-connector-stop workspace connection))
          (unless (equal old effective) (setq pending (list old effective))))
      (error (niwa-connector-stop workspace connection) (signal (car err) (cdr err))))
    ;; A notice store failure must not stop an accepted connection.
    (when pending
      (niwa-workspace-writer-require workspace)
      (let ((print-level nil) (print-length nil))
        (niwa-workspace-outbox-notify-owner
         workspace (list 'connector-settings connection (secure-hash 'sha256 (prin1-to-string pending)))
         (format "Connection %s has unaccepted settings. Review them with M-x niwa-connections; existing permissions are unchanged."
                 connection))))))

;;;###autoload
(defun niwa-connections-activate-workspace (workspace)
  "Start accepted and enabled connectors when WORKSPACE first opens."
  (maphash (lambda (key instance)
             (when (and (eq workspace (niwa-connector--instance-workspace instance))
                        (not (file-exists-p (niwa-connections--file workspace (cdr key)))))
               (niwa-connector-stop workspace (cdr key))))
           niwa-connector--instances)
  (dolist (connection (niwa-connections--names workspace))
    (condition-case err (niwa-connections--sync workspace connection)
      (error (niwa--warn-once (niwa-diagnostic-scope workspace) (list 'connector connection)
                              "Connection %s: %s" connection (error-message-string err))))))

(defun niwa-connections--write (workspace connection config)
  "Write owner CONFIG for CONNECTION in WORKSPACE atomically."
  (let ((file (niwa-connections--file workspace connection)))
    (niwa-connections--record-reference file (gethash "connector" config))
    (niwa--write-file-atomically file (concat (json-serialize config) "\n") 'utf-8-unix #o600)))

(defun niwa-connections--reference (file name)
  "Return the registry reference path for connection FILE using connector NAME."
  (file-name-concat (niwa-connector--directory) ".connections" name
                    (secure-hash 'sha256 file)))

(defun niwa-connections--record-reference (file name)
  "Register connection FILE with installed connector NAME."
  (let ((reference (niwa-connections--reference file name)))
    (unless (file-exists-p reference)
      (niwa--write-file-atomically reference file 'utf-8-unix #o600))))

(defun niwa-connections--save (workspace connection config effective)
  "Save owner CONFIG and accept EFFECTIVE settings for CONNECTION in WORKSPACE."
  (let ((old (niwa-workspace-inbox-connection-settings workspace connection)))
    (niwa-connections--check-source old effective)
    (when (and (not (or (equal effective old) (niwa-connections--narrowing-p old effective)))
               (not (yes-or-no-p
                     (concat niwa-workspace-inbox-disclosure
                             (when (plist-get (plist-get effective :inbox) :semantic)
                               "\n\nThe fast model receives the semantic criterion and event facts, including private text.")
                             "\n\nSave this connection? "))))
      (user-error "Connection settings were not accepted"))
    (niwa-workspace-writer-require workspace)
    ;; Do not let the old process attach an event to the newly accepted source.
    (niwa-connector-stop workspace connection)
    (niwa-connections--write workspace connection config)
    (niwa-workspace-inbox-commit-settings workspace connection effective)
    (niwa-connector-stop workspace connection (lambda () (niwa-connections--sync workspace connection)))))

(defun niwa-connections--check-source (old effective)
  "Keep OLD connection identity when applying EFFECTIVE settings."
  (when (and old (or (plist-get old :removed)
                     (not (equal (plist-get old :source) (plist-get effective :source)))))
    (user-error "Connection name already used; choose a fresh name for a new source")))

(defun niwa-connections--status (workspace connection)
  "Describe CONNECTION's runtime status in WORKSPACE without IO."
  (if-let* ((instance (niwa-connections--instance workspace connection))
            (reply (niwa-connector--instance-configuration instance)))
      (niwa-connector-configuration-summary reply)
    (if (niwa-connections--instance workspace connection) "Connecting" "Stopped")))

(defun niwa-connections--form (workspace connection package config)
  "Edit CONNECTION in WORKSPACE for PACKAGE starting from CONFIG."
  (let* ((description (niwa-connections--read (niwa-connector-package-settings package)))
         (fields (niwa-connections--object (gethash "fields" description)))
         (values (copy-hash-table (gethash "values" config)))
         (buffer (get-buffer-create (format "*niwa connection: %s*" connection)))
         widgets)
    (with-current-buffer buffer
      (let ((inhibit-read-only t)) (erase-buffer))
      (fundamental-mode)
      (widget-insert (format "%s - %s\n\n" connection (niwa-connector-package-name package)))
      (dolist (key (append (niwa-connections--keys fields) '("inbox" "outbox")))
        (let* ((field (gethash key fields))
               (type (and field (gethash "type" field)))
               (default (if field (gethash "default" field) (gethash key description)))
               (value (gethash key values default)))
          (widget-insert (format "%s\n" (or (and field (gethash "label" field)) (capitalize key))))
          (when (equal key "inbox")
            (widget-insert "Optional: a \"semantic\" string or \"on_new_thread\": \"ask_router\".\n"))
          (when-let* ((help (and field (gethash "help" field)))) (widget-insert help "\n"))
          (if (and field (eq t (gethash "secret" field)))
              (widget-insert "Read only by the connector. Never stored in Niwa.\n\n")
            (let* ((text (if (equal type "string") (or value "")
                           (if value (json-serialize value) "")))
                   (widget (widget-create 'editable-field :value text)))
              (push (list key type text widget) widgets)
              (widget-insert "\n")))))
      (widget-create
       'push-button :notify
       (lambda (&rest _)
         (let* ((updated (copy-hash-table values)) (save (copy-hash-table config)))
           (dolist (entry widgets)
             (pcase-let* ((`(,key ,type ,before ,widget) entry) (text (widget-value widget)))
               (unless (equal before text)
                 (cond ((string-empty-p text) (remhash key updated))
                       ((equal type "string") (puthash key text updated))
                       (t (puthash key (json-parse-string text) updated))))))
           (puthash "values" updated save)
           (niwa-connections--save workspace connection save
                                    (niwa-connections--effective package description updated))
           (niwa-connections workspace)))
       "Save")
      (use-local-map widget-keymap)
      (widget-setup)
      (goto-char (point-min)))
    (pop-to-buffer buffer)))

(defun niwa-connections--add (workspace)
  "Open a form for a new connection in WORKSPACE."
  (let* ((name (niwa-connector--read-installed-name "Connector: "))
         (connection (read-string "New connection name: "))
         (config (niwa-connections--object)))
    (when (file-exists-p (niwa-connections--file workspace connection))
      (user-error "Connection %s already exists" connection))
    (puthash "connector" name config)
    (puthash "enabled" t config)
    (puthash "values" (niwa-connections--object) config)
    (niwa-connections--form workspace connection
                            (niwa-connector-read-package (niwa-connector--installed-root name)) config)))

(defun niwa-connections--keep (workspace connection config package active)
  "Pin ACTIVE settings for CONNECTION in WORKSPACE against PACKAGE's new defaults."
  (let* ((values (json-parse-string (plist-get active :provider-values)))
         (rules (json-parse-string (plist-get active :rule-values)))
         (description (niwa-connections--read (niwa-connector-package-settings package))))
    (maphash (lambda (key object) (puthash key object values)) rules)
    (puthash "values" values config)
    (unless (equal active (niwa-connections--effective package description values))
      (user-error "The new connector description cannot preserve these values; review settings"))
    (niwa-connections--save workspace connection config active)
    (niwa-connections workspace)))

(defun niwa-connections--delegate-thread (workspace connection thread-id)
  "Prompt the owner to delegate THREAD-ID on CONNECTION in WORKSPACE."
  (let ((assignment (read-string (format "Assignment for %s on %s: " thread-id connection))))
    (when (string-blank-p assignment) (user-error "Enter an assignment for the task"))
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-coordination-delegate (buffer-local-value 'niwa--session chat)
                                               assignment nil nil (cons connection thread-id))))
      (message "Delegated %s to task %s" thread-id (plist-get request :recipient-id)))))

(declare-function niwa-tool-ui-workspace-roster "niwa-tool-ui" (workspace target))

(defun niwa-connections--subscribe-thread (workspace connection thread-id)
  "Choose a session to observe CONNECTION's THREAD-ID in WORKSPACE."
  (require 'niwa-tool-ui)
  (let* ((route (niwa-workspace-inbox-thread-binding workspace connection thread-id))
         (responsible (plist-get route :session-id))
         (target (and responsible (niwa-workspace-inbox-observer-target workspace responsible)))
         (excluded (mapcar (lambda (id) (concat "session:" id))
                           (cons responsible (plist-get route :observers))))
         (choices (when target
                    (cl-loop for entry across (plist-get (niwa-tool-ui-workspace-roster workspace target) :sessions)
                             for address = (plist-get entry :address)
                             unless (member address excluded)
                             collect (cons (format "%s [%s]" (plist-get entry :title) address)
                                           (substring address (length "session:")))))))
    (unless choices (user-error "No other addressable session to subscribe"))
    (let ((id (cdr (assoc (completing-read "Subscribe session: " choices nil t) choices))))
      (niwa-workspace-inbox-set-observer workspace connection thread-id id t)
      (message "Subscribed session:%s to read-only context for %s" id thread-id))))

(defun niwa-connections--github-pr-p (workspace connection)
  "Return non-nil if CONNECTION has accepted GitHub PR intake in WORKSPACE."
  (let ((settings (niwa-workspace-inbox-connection-settings workspace connection)))
    (and (not (plist-get settings :removed))
         (equal "github" (car (plist-get settings :source)))
         (eq t (gethash "pull_requests" (json-parse-string (plist-get settings :provider-values)))))))

;;;###autoload
(defun niwa-connections-watch-pr-merge (workspace connection number)
  "Watch GitHub PR NUMBER on WORKSPACE's CONNECTION for one merge notice."
  (interactive
   (let* ((workspace (niwa-workspace-current))
          (names (cl-remove-if-not (lambda (name) (niwa-connections--github-pr-p workspace name))
                                   (niwa-connections--names workspace))))
     (unless names (user-error "No connections with accepted GitHub pull request intake"))
     (list workspace (completing-read "Watch merge on connection: " names nil t)
           (read-number "Pull request number: "))))
  (unless (and (natnump number) (> number 0) (niwa-connections--github-pr-p workspace connection))
    (user-error "Choose a GitHub connection watching pull requests and a positive PR number"))
  (niwa-workspace-inbox-watch-merge workspace connection (format "pr:%d" number))
  (message "Watching %s PR #%d for a merge notice; no task bound" connection number))

(defun niwa-connections--show-inbox (workspace connection)
  "Show recent thread receipts for CONNECTION in WORKSPACE."
  (let ((buffer (get-buffer-create (format "*Niwa Inbox: %s (%s)*" connection (niwa-workspace-root workspace))))
        (receipts (niwa-workspace-inbox-recent-threads workspace connection))
        (held (cl-remove-if-not (lambda (item)
                                 (and (eq 'semantic-held (plist-get item :status))
                                      (equal connection (plist-get item :connection))))
                               (plist-get (niwa-workspace-inbox--read workspace) :receipts))))
    (with-current-buffer buffer
      (special-mode)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Recent Inbox threads on %s\n\n" connection))
        (unless (or held receipts) (insert "No thread receipts yet.\n"))
        (dolist (receipt held)
          (let ((id (plist-get receipt :event-id)))
            (insert (format "Filter stopped for event %s — %s  " id (plist-get receipt :semantic-reason)))
            (insert-text-button "Retry filter" 'action
                                (lambda (_)
                                  (niwa-workspace-inbox-retry-semantic workspace connection id)
                                  (niwa-connections--show-inbox workspace connection)))
            (insert "\n")))
        (when held (insert "\n"))
        (dolist (receipt receipts)
          (let ((thread (plist-get receipt :thread-id)) (title (plist-get receipt :title))
                (author (plist-get receipt :author_login)) (url (plist-get receipt :url))
                (status (plist-get receipt :status)))
            (insert (format "%s%s — %s%s\n" (if title (concat title " — ") "") thread
                            (if (eq status 'router-declined) "Router declined" status)
                            (if author (concat " by @" author) "")))
            (when-let* ((reason (plist-get receipt :semantic-reason)))
              (insert (format "  Semantic %s: %s\n" (plist-get receipt :semantic-decision) reason)))
            (insert (format "  Event %s  " (plist-get receipt :event-id)))
            (when url (insert-text-button "Open on forge" 'action (lambda (_) (browse-url url))) (insert "  "))
            (if (plist-get receipt :bound-p)
                (insert-text-button "Subscribe a session" 'action
                                    (lambda (_) (niwa-connections--subscribe-thread workspace connection thread)))
              (unless (eq status 'semantic-held)
              (insert-text-button "Delegate this thread" 'action
                                  (lambda (_)
                                    (niwa-connections--delegate-thread workspace connection thread)
                                    (niwa-connections--show-inbox workspace connection)))))
            (insert "\n\n")))
        (goto-char (point-min))))
    (pop-to-buffer buffer)))

(defun niwa-connections--row (workspace connection)
  "Insert a view row for CONNECTION in WORKSPACE."
  (pcase-let* ((`(,config ,package ,_description ,effective) (niwa-connections--config workspace connection))
               (active (niwa-workspace-inbox-connection-settings workspace connection))
               (enabled (eq t (gethash "enabled" config t))))
    (insert (format "\n%s - %s - %s%s\n" connection (niwa-connector-package-name package)
                    (if enabled (niwa-connections--status workspace connection) "Paused")
                    (if (equal active effective) "" " - settings pending")))
    (insert-text-button (if (equal active effective) "Edit" "Review and accept")
                        'action (lambda (_) (niwa-connections--form workspace connection package config)))
    (when (member "inbox" (niwa-connector-package-provides package))
      (insert "  ")
      (insert-text-button "Inbox threads" 'action (lambda (_) (niwa-connections--show-inbox workspace connection)))
      (when (equal active effective)
        (insert "  ")
        (insert-text-button "Delegate for a thread" 'action
                            (lambda (_)
                              (niwa-connections--delegate-thread workspace connection
                                                                (read-string "Connector thread ID: "))))))
    (when (and (plist-get active :rule-values) (not (equal active effective)))
      (insert "  ")
      (insert-text-button "Keep current" 'action
                          (lambda (_) (niwa-connections--keep workspace connection config package active))))
    (insert "  ")
    (insert-text-button (if enabled "Pause" "Resume") 'action
                        (lambda (_)
                          (niwa-workspace-writer-require workspace)
                          (puthash "enabled" (if enabled :false t) config)
                          (niwa-connections--write workspace connection config)
                          (niwa-connector-stop workspace connection
                                               (lambda () (niwa-connections--sync workspace connection)))
                          (niwa-connections workspace)))
    (insert "  ")
    (insert-text-button
     "Test connection" 'action
     (lambda (_)
       (niwa-connector-start workspace connection package
                             (json-parse-string (plist-get effective :provider-values)) t)))
    (insert "  ")
    (insert-text-button "Test rule on sample" 'action
                        (lambda (_)
                          (let ((facts (json-parse-string (read-string "Sample facts (JSON): "))))
                            (message "%S" (niwa-workspace-inbox-sample-match
                                            workspace connection (niwa-connector--facts facts))))))
    (insert "  ")
    (insert-text-button "Remove" 'action
                        (lambda (_)
                          (when (yes-or-no-p (format "Remove connection %s? " connection))
                            (niwa-workspace-writer-require workspace)
                            (niwa-connector-stop workspace connection)
                            (let ((file (niwa-connections--file workspace connection)))
                              (niwa-workspace-inbox-remove-connection workspace connection)
                              (delete-file file)
                              (delete-file (niwa-connections--reference file (gethash "connector" config))))
                            (niwa-connections workspace))))
    (insert "\n")))

;;;###autoload
(defun niwa-connections (workspace)
  "List installed connectors and connections for WORKSPACE."
  (interactive (list (niwa-workspace-current)))
  (niwa-connections-activate-workspace workspace)
  (with-current-buffer (get-buffer-create "*niwa connections*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (special-mode)
      (insert (format "Connections: %s\n\nInstalled connectors: %s\n" (niwa-workspace-name workspace)
                      (or (and-let* ((names (niwa-connector-list))) (string-join names ", ")) "none")))
      (insert-text-button "Add connection" 'action (lambda (_) (niwa-connections--add workspace)))
      (insert "  ")
      (insert-text-button "Refresh" 'action (lambda (_) (niwa-connections workspace)))
      (insert "\n")
      (dolist (connection (niwa-connections--names workspace))
        (condition-case err (niwa-connections--row workspace connection)
          (error (insert (format "\n%s: %s\n" connection (error-message-string err))))))
      (goto-char (point-min)))
    (pop-to-buffer (current-buffer))))

(provide 'niwa-connector-settings)
;;; niwa-connector-settings.el ends here
