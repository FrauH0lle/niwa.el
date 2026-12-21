;;; niwa-connector-settings.el --- Workspace connection settings -*- lexical-binding: t -*-

;;; Commentary:

;; Connector descriptions supply defaults.  Workspace JSON stores explicit
;; overrides; Inbox owns the last accepted effective policy and grant epoch.

;;; Code:

(require 'niwa-connector)
(require 'gnutls)
(require 'niwa-coordination)
(require 'niwa-workspace-inbox)
(require 'wid-edit)

(defconst niwa-connections--absent (make-symbol "absent")
  "Marker distinguishing unset values from JSON booleans and null.")

(define-error 'niwa-connections-stale "Connection changed in Emacs")
(define-error 'niwa-connections-busy "Connection is busy in Emacs. Try again after the edit finishes")
(define-error 'niwa-connections-name-used
  "Connection name already used; choose a fresh name for a new source" 'user-error)
(define-error 'niwa-connections-destination "Destination is not host-approved")
(autoload 'niwa-collaboration--random-bytes "niwa-collaboration")
(declare-function niwa-github-onboarding-accepted-p "niwa-github-onboarding" (workspace connection bind-id))
(declare-function niwa-github-onboarding-resume "niwa-github-onboarding" (workspace))
(declare-function niwa-github-onboarding-resume-connection "niwa-github-onboarding"
                  (workspace connection rev reply))
(declare-function niwa-github-onboarding-pause-connection "niwa-github-onboarding"
                  (workspace connection &optional rev))

(defvar niwa-connections--bind-id nil
  "GitHub binding generation that a connection saved now must record, or nil.
Bound only by GitHub connect around its own create or save.")
(declare-function niwa-github-onboarding-resume "niwa-github-onboarding" (workspace))
(defvar niwa-connections--accept-key nil
  "Host-local key for browser acceptance digests.")

(defcustom niwa-connections-browser-destinations nil
  "Credential destinations a browser owner may choose, by connector name.
Each entry is (CONNECTOR VALUE...).  A connector setting whose description
marks it \"destination\" (such as the GitLab origin) receives the
connector's credential.  Browser tests and saves may set it only to a listed
VALUE, to the connection's already accepted value, or, when CONNECTOR has no
entry, to the description's default.  An entry without VALUEs approves no
destination.  Settings made in Emacs are not limited."
  :type '(alist :key-type (string :tag "Connector")
                :value-type (repeat (string :tag "Value")))
  :group 'niwa)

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
         (outbox (niwa-connections--section "outbox" description overrides
                                            '("reply_permission" "reply_guidance" "routing_reply"
                                              "publish_permission")))
         (publish (gethash "publish_permission" outbox))
         (guidance (gethash "reply_guidance" outbox))
         (routing-reply (gethash "routing_reply" outbox))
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
    (unless (or (null guidance) (and (stringp guidance) (<= (length guidance) 4000)))
      (error "Outbox reply guidance must be a string of up to 4000 characters"))
    (unless (or (null routing-reply) (and (stringp routing-reply) (<= (length routing-reply) 2000)))
      (error "Outbox routing reply must be a string of up to 2000 characters"))
    (unless (member publish '(nil "reviewed" "allow"))
      (error "Invalid draft pull request permission"))
    (unless (and (vectorp source-fields)
                 (cl-every (lambda (key) (and (stringp key) (gethash key provider))) source-fields))
      (error "Invalid connector source fields"))
    (list :source (cons (niwa-connector-package-name package)
                        (mapcar (lambda (key) (cons key (gethash key provider)))
                                (sort (append source-fields nil) #'string<)))
          :provider-values (json-serialize provider)
          :outbox (append (list :reply_permission (niwa-connections--permission (gethash "reply_permission" outbox)))
                          ;; Absent means `reviewed', so only the wider value is stored.
                          (when (equal publish "allow") (list :publish_permission 'allow))
                          (unless (or (null guidance) (string-blank-p guidance))
                            (list :reply_guidance guidance))
                          (unless (or (null routing-reply) (string-blank-p routing-reply))
                            (list :routing_reply routing-reply)))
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

(defun niwa-connections--config (workspace connection &optional snapshot)
  "Read and validate WORKSPACE's CONNECTION data and installed package.
Use the already-read SNAPSHOT when provided.
Return (CONFIG PACKAGE DESCRIPTION EFFECTIVE)."
  (let* ((config (or snapshot (niwa-connections--read (niwa-connections--file workspace connection))))
         (name (gethash "connector" config))
         (enabled (gethash "enabled" config t))
         (overrides (gethash "values" config)))
    (unless (and (niwa-connector--name-p name) (memq enabled '(t :false))
                 (hash-table-p overrides))
      (error "Invalid connection file for %s" connection))
    (pcase-let ((`(,package ,description) (niwa-connections--installed name)))
      (unless (equal name (niwa-connector-package-name package)) (error "Connector name changed"))
      (list config package description (niwa-connections--effective package description overrides)))))

(defun niwa-connections--installed (name)
  "Return (PACKAGE DESCRIPTION) for installed connector NAME.
Refuse a description whose destination marker is not a JSON boolean, so a
malformed marker cannot silently disable the destination check."
  (let* ((package (niwa-connector-read-package (niwa-connector--installed-root name)))
         (description (niwa-connections--read (niwa-connector-package-settings package)))
         (fields (niwa-connections--object (gethash "fields" description))))
    (dolist (key (niwa-connections--keys fields))
      (unless (memq (gethash "destination" (niwa-connections--object (gethash key fields)) :false) '(t :false))
        (error "Connector %s: setting %s has a non-boolean destination marker" name key)))
    (list package description)))

(defun niwa-connections--narrowing-p (old effective)
  "Return non-nil only when EFFECTIVE provably narrows OLD without changing inputs."
  (and (equal (plist-get old :source) (plist-get effective :source))
       (equal (plist-get old :provider-values) (plist-get effective :provider-values))
       (equal (plist-get old :inbox) (plist-get effective :inbox))
       ;; Guidance changes need the owner, so they never ride on a narrowing.
       (equal (plist-get (plist-get old :outbox) :reply_guidance)
              (plist-get (plist-get effective :outbox) :reply_guidance))
       (equal (plist-get (plist-get old :outbox) :routing_reply)
              (plist-get (plist-get effective :outbox) :routing_reply))
       ;; A narrowing elsewhere must not carry a widening, such as a publish Allow.
       (not (niwa-workspace-inbox--settings-widening-p old effective))
       (niwa-workspace-inbox--settings-narrowing-p old effective)))

(defun niwa-connections--without-guidance (settings)
  "Return a copy of SETTINGS without its public reply guidance."
  (let ((rules (json-parse-string (plist-get settings :rule-values)))
        (copy (copy-sequence settings)))
    (remhash "reply_guidance" (gethash "outbox" rules))
    (plist-put copy :outbox (cl-loop for (key value) on (plist-get settings :outbox) by #'cddr
                                     unless (eq key :reply_guidance) append (list key value)))
    (plist-put copy :rule-values (json-serialize rules))))

(defun niwa-connections--guidance-only-p (old effective)
  "Return non-nil if EFFECTIVE changes nothing in OLD but reply guidance.
An owner's own edit of such a change needs no separate acceptance."
  (and (plist-get old :rule-values)
       (equal (niwa-connections--without-guidance old) (niwa-connections--without-guidance effective))))

(defun niwa-connections--instance (workspace connection)
  "Return the running instance for CONNECTION in WORKSPACE, if any."
  (gethash (niwa-connector--key workspace connection) niwa-connector--instances))

(defun niwa-connections--binding-lost-p (workspace connection config)
  "Return non-nil when CONFIG ties CONNECTION to a lost or replaced binding.
WORKSPACE holds the binding.
Such a connection restarts only after the repository is connected anew."
  (when-let* ((bind-id (gethash "bind_id" config)))
    (not (and (require 'niwa-github-onboarding nil t)
              (niwa-github-onboarding-accepted-p workspace connection bind-id)))))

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
              (progn
                (when (niwa-connections--binding-lost-p workspace connection config)
                  (error "Its GitHub binding was disconnected; connect the repository again"))
                (unless instance
                  (niwa-connector-start workspace connection package
                                        (json-parse-string (plist-get old :provider-values)))))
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
  ;; Loaded first so an onboarded GitHub connection starts with its publish helper.
  (when (cl-some (lambda (name) (string-match-p "\\`github-[0-9]+\\'" name)) (niwa-connections--names workspace))
    (require 'niwa-github-onboarding nil t))
  (dolist (connection (niwa-connections--names workspace))
    (condition-case err (niwa-connections--sync workspace connection)
      (error (niwa--warn-once (niwa-diagnostic-scope workspace) (list 'connector connection)
                              "Connection %s: %s" connection (niwa-connector-redact (error-message-string err))))))
  ;; A bound GitHub repository's read-only token must keep renewing after a restart.
  (when (featurep 'niwa-github-onboarding)
    (niwa-github-onboarding-resume workspace)))

(defun niwa-connections--write (workspace connection config &optional rev)
  "Write CONFIG for CONNECTION in WORKSPACE, checking REV if non-nil.
REV may be `absent' when creating a new connection."
  (let ((file (niwa-connections--file workspace connection)))
    (niwa-connections--record-reference file (gethash "connector" config))
    (let ((data (concat (json-serialize config) "\n")) (create-lockfiles t))
      (if (not rev)
          (niwa--write-file-atomically file data 'utf-8-unix #o600)
        (make-directory (file-name-directory file) t)
        ;; Honor Emacs file locks, including a visiting buffer in this Emacs.
        (when (or (file-locked-p file) (and-let* ((buffer (find-buffer-visiting file)))
                                       (buffer-modified-p buffer)))
          (signal 'niwa-connections-busy nil))
        (cl-letf (((symbol-function 'ask-user-about-lock)
                   (lambda (&rest _) (signal 'niwa-connections-busy nil))))
          (lock-file file))
        (unless (eq t (file-locked-p file)) (signal 'niwa-connections-busy nil))
        (unwind-protect
            (niwa--write-file-atomically
             file data 'utf-8-unix #o600
             (lambda (path)
               (unless (equal rev (condition-case nil (niwa-connections--file-rev path) (file-missing 'absent)))
                 ;; Creation never replaces a file that appeared meanwhile.
                 (signal (if (eq rev 'absent) 'niwa-connections-name-used 'niwa-connections-stale) nil))))
          (unlock-file file))))))

(defun niwa-connections--reference (file name)
  "Return the registry reference path for connection FILE using connector NAME."
  (file-name-concat (niwa-connector--directory) ".connections" name
                    (secure-hash 'sha256 file)))

(defun niwa-connections--record-reference (file name)
  "Register connection FILE with installed connector NAME."
  (let ((reference (niwa-connections--reference file name)))
    (unless (file-exists-p reference)
      (niwa-connector--with-package-lock
       name (lambda ()
              (unless (member name (niwa-connector--package-names))
                (user-error "Connector %s is no longer installed" name))
              (unless (file-exists-p reference)
                (niwa--write-file-atomically reference file 'utf-8-unix #o600)))
       'registration))))

(defun niwa-connections--review-p (old effective)
  "Return non-nil if EFFECTIVE needs acceptance against OLD."
  (not (or (equal effective old) (niwa-connections--narrowing-p old effective))))

(defun niwa-connections--disclosure (effective &optional old)
  "Explain the consequences of accepting EFFECTIVE settings over the accepted OLD."
  (niwa-workspace-inbox-settings-disclosure effective old))

(defun niwa-connections--save (workspace connection config effective &optional review rev)
  "Save owner CONFIG and accept EFFECTIVE settings for CONNECTION in WORKSPACE.
If supplied, REVIEW checks the accepted and proposed settings instead of
prompting in Emacs.  It must exit nonlocally to refuse the save.
REV, if provided, must still match at the file replacement."
  (let ((old (niwa-workspace-inbox-connection-settings workspace connection)))
    (niwa-connections--check-source old effective)
    (if review (funcall review old effective)
      (when (and (niwa-connections--review-p old effective)
                 (not (niwa-connections--guidance-only-p old effective))
                 (not (yes-or-no-p (concat (niwa-connections--disclosure effective old) "\n\nSave this connection? "))))
        (user-error "Connection settings were not accepted")))
    (niwa-workspace-writer-require workspace)
    (niwa-connections--write workspace connection config rev)
    ;; Do not let the old process attach an event to the newly accepted source.
    (niwa-connector-stop workspace connection)
    (niwa-workspace-inbox-commit-settings workspace connection effective)
    (run-hook-with-args 'niwa-connector-status-changed-functions workspace)
    (niwa-connector-stop workspace connection (lambda () (niwa-connections--sync workspace connection)))))

(defun niwa-connections--check-source (old effective)
  "Keep OLD connection identity when applying EFFECTIVE settings."
  (when (and old (or (plist-get old :removed)
                     (not (equal (plist-get old :source) (plist-get effective :source)))))
    (signal 'niwa-connections-name-used nil)))

(defun niwa-connections--require-absent (workspace connection)
  "Refuse to create CONNECTION if its file exists in WORKSPACE."
  (when (file-exists-p (niwa-connections--file workspace connection))
    (signal 'niwa-connections-name-used nil)))

(defun niwa-connections--destinations (package key field old)
  "Return the host-approved values of PACKAGE's destination FIELD named KEY.
The value in OLD, the connection's accepted settings, stays approved."
  (delete-dups
   (delq nil (append (if-let* ((entry (assoc (niwa-connector-package-name package)
                                             niwa-connections-browser-destinations)))
                         ;; An empty entry approves nothing, not the package default.
                         (cdr entry)
                       (list (gethash "default" field)))
                     (when-let* ((values (plist-get old :provider-values)))
                       (list (gethash key (json-parse-string values))))))))

(defun niwa-connections--check-destinations (package description effective old)
  "Refuse EFFECTIVE unless each destination setting of PACKAGE is host-approved.
DESCRIPTION marks destinations; OLD is the accepted settings.  An origin the
browser supplies does not show that the connector's credential belongs there."
  (let ((fields (niwa-connections--object (gethash "fields" description)))
        (values (json-parse-string (plist-get effective :provider-values))))
    (dolist (key (niwa-connections--keys fields))
      (let ((field (gethash key fields)))
        (when (and (eq t (gethash "destination" field))
                   (not (member (gethash key values) (niwa-connections--destinations package key field old))))
          (signal 'niwa-connections-destination (list (or (gethash "label" field) key))))))))

(defun niwa-connections--current-configuration (instance)
  "Return INSTANCE's live configuration reply or terminal rejection."
  (let ((phase (niwa-connector--instance-phase instance)))
    (when (or (eq phase 'failed)
              (and (memq phase '(configuring configured))
                   (process-live-p (niwa-connector--instance-process instance))))
      (niwa-connector--instance-configuration instance))))

(defun niwa-connections--status (workspace connection)
  "Describe CONNECTION's runtime status in WORKSPACE without IO."
  (if-let* ((instance (niwa-connections--instance workspace connection)))
      (if-let* ((reply (niwa-connections--current-configuration instance)))
          (niwa-connector-configuration-summary
           (niwa-connector-package-name (niwa-connector--instance-package instance)) reply)
        (pcase (niwa-connector--instance-phase instance)
          ((or 'configured 'backoff) "Reconnecting")
          ('stopping "Stopping")
          (_ "Connecting")))
    "Stopped"))

(defun niwa-connections--probe (workspace connection package effective &optional done)
  "Test EFFECTIVE provider settings for CONNECTION in WORKSPACE using PACKAGE.
Call DONE with the configured message, or display its summary in Emacs."
  (niwa-connector-start
   workspace connection package (json-parse-string (plist-get effective :provider-values))
   (or done (lambda (reply)
              (niwa-diagnostic-message (niwa-diagnostic-scope workspace)
                                       "%s" (niwa-connector-configuration-summary
                                             (niwa-connector-package-name package) reply))))))

(defun niwa-connections--form-values (values widgets)
  "Collect edited WIDGETS over explicit VALUES, dropping blank overrides."
  (let ((updated (copy-hash-table values)))
    (dolist (entry widgets updated)
      (pcase-let* ((`(,key ,type ,before ,widget) entry) (text (widget-value widget)))
        (unless (equal before text)
          (cond ((string-empty-p text) (remhash key updated))
                ((equal type "string") (puthash key text updated))
                (t (puthash key (json-parse-string text) updated))))))))

(defun niwa-connections--form-effective (package values)
  "Validate form VALUES using PACKAGE's current description."
  (niwa-connections--effective package (niwa-connections--read (niwa-connector-package-settings package)) values))

(defun niwa-connections--form (workspace connection package config rev)
  "Edit CONNECTION in WORKSPACE for PACKAGE starting from CONFIG at REV."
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
          (when (equal key "outbox")
            (widget-insert "Optional: \"reply_guidance\", public reply guidance for sessions that stage replies.\n"))
          (when (equal key "outbox")
            (widget-insert "Optional: \"publish_permission\": \"reviewed\" (default) or \"allow\", which opens and updates draft pull requests without asking each time. Drafts only; Niwa never merges.\n"))
          (when-let* ((help (and field (gethash "help" field)))) (widget-insert help "\n"))
          (if (and field (eq t (gethash "secret" field)))
              (widget-insert "Read only by the connector. Never stored in Niwa.\n\n")
            (let* ((text (if (equal type "string") (or value "")
                           (if value (json-serialize value) "")))
                   (widget (widget-create 'editable-field :value text)))
              (push (list key type text widget) widgets)
              (widget-insert "\n")))))
      (widget-create 'push-button :notify
                     (lambda (&rest _)
                       (niwa-connections--probe
                        workspace connection package
                        (niwa-connections--form-effective package (niwa-connections--form-values values widgets))))
                     "Test connection")
      (widget-insert "  ")
      (widget-create
       'push-button :notify
       (lambda (&rest _)
         (let ((updated (niwa-connections--form-values values widgets)) (save (copy-hash-table config)))
           (puthash "values" updated save)
           (niwa-connections--save workspace connection save
                                    (niwa-connections--form-effective package updated) nil rev)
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
    (niwa-connections--require-absent workspace connection)
    (puthash "connector" name config)
    (puthash "enabled" t config)
    (puthash "values" (niwa-connections--object) config)
    (niwa-connections--form workspace connection
                            (niwa-connector-read-package (niwa-connector--installed-root name)) config 'absent)))

(defun niwa-connections--pin (package description active)
  "Pin ACTIVE settings as explicit values under PACKAGE and DESCRIPTION."
  (when (plist-get active :rule-values)
    (condition-case nil
        (let ((values (niwa-connections--policy-values active)))
          (when (equal active (niwa-connections--effective package description values)) values))
      (error nil))))

(defun niwa-connections--snapshot (workspace connection)
  "Read the revision and config together for CONNECTION in WORKSPACE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally (niwa-connections--file workspace connection))
    (cons (secure-hash 'sha256 (current-buffer))
          (niwa-connections--object
           (json-parse-string (decode-coding-string (buffer-string) 'utf-8))))))

(defun niwa-connections--file-rev (path)
  "Hash the literal bytes at PATH, even if they are not valid JSON."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally path)
    (secure-hash 'sha256 (current-buffer))))

(defun niwa-connections--policy-values (effective)
  "Return the JSON values represented by EFFECTIVE, including rule sections."
  (when effective
    (let ((values (json-parse-string (plist-get effective :provider-values))))
      (maphash (lambda (key object) (puthash key object values))
               (json-parse-string (plist-get effective :rule-values)))
      values)))

(defun niwa-connections--changes (description old effective)
  "List changes from OLD to EFFECTIVE with labels from DESCRIPTION."
  (let ((before (or (niwa-connections--policy-values old) (niwa-connections--object)))
        (after (niwa-connections--policy-values effective))
        (fields (niwa-connections--object (gethash "fields" description))) changes)
    (cl-labels ((label (key) (capitalize (string-replace "_" " " key)))
                (display (value)
                  (pcase value ('nil "Not set") ('t "On") (':false "Off")
                         ((pred stringp) value) (_ (json-serialize value))))
                (diff (from to prefix)
                  (dolist (key (sort (delete-dups (append (hash-table-keys from) (hash-table-keys to))) #'string<))
                    (let ((a (gethash key from)) (b (gethash key to))
                          (field (and (not prefix) (gethash key fields))))
                      (cond
                       ((and (not prefix) (member key '("inbox" "outbox")))
                        (diff (niwa-connections--object a) (niwa-connections--object b) (label key)))
                       ((and (not (and field (eq t (gethash "secret" field))))
                             (not (equal (json-serialize a :null-object nil) (json-serialize b :null-object nil))))
                        (push (list :label (or (and field (gethash "label" field))
                                               (concat (when prefix (concat prefix " · ")) (label key)))
                                    :from (display a) :to (display b)) changes)))))))
      (diff before after nil))
    (vconcat (nreverse changes))))

(defun niwa-connections--browser-fields (package description old &optional restricted)
  "Project DESCRIPTION's fields of PACKAGE for an owner viewer.
Secret fields keep only their label and help.  Destination fields list
their host-approved choices given OLD, the accepted settings, unless
RESTRICTED: a workspace owner without host authority never sees those."
  (let ((fields (niwa-connections--object (gethash "fields" description))))
    (vconcat
     (cl-loop for key in (niwa-connections--keys fields)
              for field = (gethash key fields)
              for secret = (eq t (gethash "secret" field))
              collect (append
                       (list :key key)
                       (cl-loop for attr in (if secret '("label" "help" "secret")
                                              '("label" "help" "type" "items" "required" "minimum" "default"
                                                  "admission"))
                                for value = (gethash attr field)
                                when value append (list (intern (concat ":" attr)) value))
                       (when (and (not secret) (not restricted) (eq t (gethash "destination" field)))
                         (list :choices (vconcat (niwa-connections--destinations package key field old)))))))))

(defun niwa-connections--schema (package description)
  "Identify PACKAGE's manifest and settings DESCRIPTION for stale-draft checks."
  (secure-hash 'sha256 (concat (niwa-connector-package-manifest-hash package)
                               (json-serialize (niwa-connections--sorted-json description)))))

(defun niwa-connections--browser-connectors ()
  "Project installed connectors an owner viewer may add a connection for."
  (vconcat
   (cl-loop for name in (niwa-connector--package-names)
            for entry = (ignore-errors
                          (pcase-let ((`(,package ,description) (niwa-connections--installed name)))
                            (list :name name :version (niwa-connector-package-version package)
                                  :schema (niwa-connections--schema package description)
                                  :fields (niwa-connections--browser-fields package description nil)
                                  :inbox (niwa-connections--object (gethash "inbox" description))
                                  :outbox (niwa-connections--object (gethash "outbox" description)))))
            when entry collect entry)))

(defun niwa-connections--browser-rows (workspace &optional restricted)
  "Project WORKSPACE's validated connection settings for an owner viewer.
With RESTRICTED, project them for a workspace owner without host authority."
  (vconcat
   (cl-loop with accepted = (ignore-errors (niwa-workspace-inbox-accepted-settings workspace))
            for name in (niwa-connections--names workspace) collect
            (condition-case nil
                (pcase-let* ((`(,rev . ,snapshot) (niwa-connections--snapshot workspace name))
                             (`(,config ,package ,description ,effective)
                              (niwa-connections--config workspace name snapshot))
                             (old (gethash name accepted))
                             (enabled (eq t (gethash "enabled" config t)))
                             (result (when-let* ((instance (niwa-connections--instance workspace name)))
                                       (niwa-connections--current-configuration instance))))
                  (niwa-connections--check-source old effective)
                  (append
                   (list :name name :rev rev :connector (niwa-connector-package-name package)
                         :version (niwa-connector-package-version package) :enabled (if enabled t :false)
                         :canPublish (if (and result (eq t (gethash "can_publish" result))) t :false)
                         :status (if enabled (niwa-connections--status workspace name) "Paused")
                         :values (gethash "values" config)
                         :inbox (niwa-connections--object (gethash "inbox" description))
                         :outbox (niwa-connections--object (gethash "outbox" description))
                         :fields (niwa-connections--browser-fields package description old restricted))
                   (when restricted (list :restricted t))
                   (when (and enabled result (not (eq t (gethash "ok" result))))
                     (let ((failure (niwa-connector-configuration-result (niwa-connector-package-name package) result)))
                       (list :error (plist-get failure :error) :code (plist-get failure :code))))
                   (when (niwa-connections--review-p old effective)
                     (list :pending (niwa-connections--changes description old effective)
                           :canKeep (if (niwa-connections--pin package description old) t :false)))))
              (error (list :name name :code "connection-invalid-settings"
                           :error (format "%s: Could not load settings (connection-invalid-settings). Review in Emacs." name)))))))

(defun niwa-connections--browser-action (workspace frame reply &optional restricted)
  "Apply an authorized FRAME in WORKSPACE and call REPLY with the result.
RESTRICTED limits a workspace owner to the connections that exist."
  (when-let* ((result
               (condition-case err
                   (niwa-connections--apply-frame workspace frame reply restricted)
                 (niwa-connections-busy
                  (list :ok :json-false :code "connection-busy" :message (error-message-string err)))
                 (niwa-connections-stale
                  (list :ok :json-false :stale t :message "Connection changed in Emacs."))
                 (niwa-connections-name-used
                  (list :ok :json-false :code "connection-name-used" :message (error-message-string err)))
                 (niwa-connections-destination
                  (list :ok :json-false :code "connection-destination"
                        :message (format "%s is not a host-approved destination for the connector's credential (connection-destination). Ask the host admin to approve it."
                                         (cadr err))))
                 (niwa-workspace-writer-held
                  (list :ok :json-false :code "connection-writer-held"
                        :message "Another host holds the workspace writer claim (connection-writer-held)."))
                 (error (list :ok :json-false :code "connection-action-failed"
                              :message "Could not apply connection settings (connection-action-failed). Review in Emacs.")))))
    (funcall reply result)))

(defun niwa-connections--admission-only-p (description saved proposed)
  "Return non-nil when PROPOSED differs from SAVED only in admission fields.
Both are override values.  DESCRIPTION marks admission fields with
\"admission\"."
  (let ((fields (niwa-connections--object (gethash "fields" description))) (same t))
    (dolist (table (list saved proposed))
      (maphash (lambda (key _)
                 (let ((field (gethash key fields)))
                   (unless (and (hash-table-p field) (eq t (gethash "admission" field)))
                     (unless (equal (prin1-to-string (niwa-connections--sorted-json (gethash key saved)))
                                    (prin1-to-string (niwa-connections--sorted-json (gethash key proposed))))
                       (setq same nil)))))
               table))
    same))

(defun niwa-connections--apply-frame (workspace frame reply &optional restricted)
  "Apply FRAME in WORKSPACE and return the result or defer REPLY for a probe.
A FRAME naming a `:connector' is a new connection draft: it can only test or
create, and never replaces an existing or retired connection.  RESTRICTED,
for a workspace owner without host authority, allows only pause, resume and
saving admission fields of an existing connection."
  (let ((name (plist-get frame :name)) (action (plist-get frame :action))
        (connector (plist-get frame :connector)))
    (catch 'connection-result
      (when (and restricted (or connector (not (member action '("pause" "resume" "save")))))
        (throw 'connection-result
               (list :ok :json-false :code "connection-host-only"
                     :message "Only the host owner can add, test or disconnect connections.")))
      (when connector
        (unless (member action '("test" "create")) (user-error "Unknown connection action"))
        (unless (niwa-connector--name-p name)
          (throw 'connection-result
                 (list :ok :json-false :code "connection-invalid-name"
                       :message "Start the name with a letter or digit; then use letters, digits, '.', '_' or '-'.")))
        (niwa-connections--require-absent workspace name)
        (when (niwa-workspace-inbox-connection-settings workspace name)
          (signal 'niwa-connections-name-used nil))
        (unless (and (member connector (niwa-connector--package-names))
                     (equal (plist-get frame :schema)
                            (apply #'niwa-connections--schema (niwa-connections--installed connector))))
          (throw 'connection-result
                 (list :ok :json-false :stale t
                       :message "The connector changed on the host. Review the form and try again."))))
      (pcase-let* ((`(,rev . ,snapshot) (if connector '(absent) (niwa-connections--snapshot workspace name)))
                   (_ (unless (or connector (equal action "test") (equal rev (plist-get frame :rev)))
                        (signal 'niwa-connections-stale nil)))
                   (`(,config ,package ,description ,saved)
                    (if connector
                        (let ((config (niwa-connections--object)))
                          (puthash "connector" connector config)
                          (puthash "enabled" t config)
                          (cons config (append (niwa-connections--installed connector) '(nil))))
                      (niwa-connections--config workspace name snapshot)))
                   (old (niwa-workspace-inbox-connection-settings workspace name))
                   (values (plist-get frame :values))
                   (effective (if (or connector (plist-member frame :values))
                                  (progn (unless (hash-table-p values) (user-error "Expected a values object"))
                                         (niwa-connections--effective package description values))
                                saved)))
        (when (and restricted (equal action "save")
                   (or (niwa-workspace-inbox-publish-allowed-p old)
                       (not (and (hash-table-p values)
                                 (not (niwa-connections--review-p old saved))
                                 (niwa-connections--admission-only-p
                                  description (niwa-connections--object (gethash "values" config)) values)))))
          (throw 'connection-result
                 (list :ok :json-false :code "connection-host-only"
                       :message (if (niwa-workspace-inbox-publish-allowed-p old)
                                    "Only the host owner can change who is admitted while draft pull requests publish without approval."
                                  "A workspace owner can change only who may start tasks, and not while the host's settings await review."))))
        ;; Check before the probe or activation can hand the credential over.
        (unless (member action '("keep" "pause" "resume"))
          (niwa-connections--check-destinations package description effective old))
        (pcase action
          ("test"
           (niwa-connections--probe workspace name package effective
                                    (lambda (message)
                                      (funcall reply (list :ok t :test (niwa-connector-configuration-result
                                                                     (niwa-connector-package-name package) message)))))
           (throw 'connection-result nil))
          ("keep" (niwa-connections--keep workspace name config package description old rev))
          ((or "pause" "resume")
           (niwa-connections--lifecycle workspace name (equal action "resume") rev reply)
           (throw 'connection-result nil))
          ((or "save" "create")
           (unless (eq (null connector) (equal action "save")) (user-error "Unknown connection action"))
           (when values (puthash "values" values config))
           (when niwa-connections--bind-id (puthash "bind_id" niwa-connections--bind-id config))
           (niwa-connections--save
            workspace name config effective
            (lambda (old proposed)
              (let ((digest (niwa-connections--accept-digest workspace name rev config old proposed))
                    (accept (plist-get frame :accept)))
                (unless (or (equal digest accept)
                            (and (null accept) (or (not (niwa-connections--review-p old proposed))
                                                   (niwa-connections--guidance-only-p old proposed))))
                  (throw 'connection-result
                         (list :ok :json-false :accept
                               (list :digest digest :disclosure (niwa-connections--disclosure proposed old)
                                     :changes (niwa-connections--changes description old proposed)))))))
            rev))
          (_ (user-error "Unknown connection action")))
        (list :ok t)))))

(defun niwa-connections--accept-digest (workspace name rev config old proposed)
  "Bind acceptance of PROPOSED against OLD to WORKSPACE, NAME, REV and CONFIG."
  (let* ((print-level nil) (print-length nil)
         (values (niwa-connections--sorted-json (gethash "values" config)))
         (data (prin1-to-string (list (niwa-connections--file workspace name) rev
                                     (json-serialize values) old proposed)))
         ;; A plain digest would let clients guess at formerly public values.
         (key (or niwa-connections--accept-key
                  (setq niwa-connections--accept-key (niwa-collaboration--random-bytes 32)))))
    (base64-encode-string (gnutls-hash-mac 'SHA256 (copy-sequence key) (encode-coding-string data 'utf-8-unix)) t)))

(defun niwa-connections--keep (workspace connection config package description active rev)
  "Pin ACTIVE policy for CONNECTION in WORKSPACE at REV.
PACKAGE and DESCRIPTION constrain what can be pinned."
  (let ((values (niwa-connections--pin package description active)))
    (unless values
      (user-error "The new connector description cannot preserve these values; review settings"))
    (puthash "values" values config)
    (niwa-connections--save workspace connection config active nil rev)))

(defun niwa-connections--set-enabled (workspace connection enabled &optional rev)
  "Pause (ENABLED nil) or resume CONNECTION in WORKSPACE.
Write the saved flag first, so a restart keeps it, then stop and re-sync the
process.  Signal instead of returning when the flag cannot be saved.  REV,
if non-nil, must still match the file."
  (niwa-workspace-writer-require workspace)
  (pcase-let ((`(,current . ,config) (niwa-connections--snapshot workspace connection)))
    (when (and enabled (niwa-connections--binding-lost-p workspace connection config))
      (user-error "Its GitHub binding was disconnected; connect the repository again"))
    (puthash "enabled" (if enabled t :false) config)
    (niwa-connections--write workspace connection config (or rev current))
    (run-hook-with-args 'niwa-connector-status-changed-functions workspace)
    (niwa-connector-stop workspace connection
                         (lambda () (niwa-connections--sync workspace connection)))))

(defun niwa-connections--lifecycle (workspace connection enabled rev reply)
  "Pause (ENABLED nil) or resume CONNECTION in WORKSPACE, then call REPLY.
REPLY gets (:ok t) or (:ok :json-false :message TEXT).  A connection GitHub
connect made also stops, or first renews, its token and starts renewing only
once it runs, whichever panel or command asked; others just change the flag."
  (if (not (gethash "bind_id" (cdr (niwa-connections--snapshot workspace connection))))
      (progn (niwa-connections--set-enabled workspace connection enabled rev)
             (funcall reply (list :ok t)))
    (require 'niwa-github-onboarding)
    (if enabled
        (niwa-github-onboarding-resume-connection
         workspace connection rev
         (lambda (result)
           (funcall reply (if (eq (plist-get result :ok) t) (list :ok t)
                            (list :ok :json-false
                                  :message (or (plist-get result :error) "Could not resume the connection"))))))
      (niwa-github-onboarding-pause-connection workspace connection rev)
      (funcall reply (list :ok t)))))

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
         (responsible (plist-get route :session))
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

(defun niwa-connections--notice-watch (workspace connection)
  "Return CONNECTION's manifest watch if enabled by accepted settings in WORKSPACE."
  (when-let* ((settings (niwa-workspace-inbox-connection-settings workspace connection))
              ((not (plist-get settings :removed)))
              (name (car (plist-get settings :source)))
              (package (niwa-connector-read-package (niwa-connector--installed-root name)))
              (watch (niwa-connector-package-notice-watch package))
              (values (json-parse-string (plist-get settings :provider-values)))
              ((eq t (gethash (gethash "enabled_setting" watch) values))))
    watch))

;;;###autoload
(defun niwa-connections-watch-notice (workspace connection number)
  "Watch thread NUMBER on WORKSPACE's CONNECTION for one package-declared notice."
  (interactive
   (let* ((workspace (niwa-workspace-current))
          (watches (cl-loop for name in (niwa-connections--names workspace)
                            for watch = (ignore-errors (niwa-connections--notice-watch workspace name))
                            when watch collect (cons name watch))))
     (unless watches (user-error "No connection has an enabled notice watch"))
     (let* ((connection (completing-read "Watch notice on connection: " watches nil t))
            (label (gethash "label" (cdr (assoc connection watches)))))
       (list workspace connection (read-number (concat label " number: "))))))
  (unless (and (natnump number) (> number 0)) (user-error "Enter a positive thread number"))
  (let ((watch (or (niwa-connections--notice-watch workspace connection)
                   (user-error "Connection %s has no enabled notice watch" connection))))
    (niwa-workspace-inbox-watch-notice workspace connection (format "%s%d" (gethash "thread_prefix" watch) number)
                                      (gethash "event_kind" watch))
    (message "Watching %s %s #%d for a notice; no task bound" connection (gethash "label" watch) number)))

(defun niwa-connections--show-inbox (workspace connection)
  "Show recent thread receipts for CONNECTION in WORKSPACE."
  (let ((buffer (get-buffer-create (format "*Niwa Inbox: %s (%s)*" connection (niwa-workspace-root workspace))))
        (receipts (niwa-workspace-inbox-recent-threads workspace connection))
        (held (niwa-workspace-inbox-stopped-events workspace connection)))
    (with-current-buffer buffer
      (special-mode)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Recent Inbox threads on %s\n\n" connection))
        (unless (or held receipts) (insert "No thread receipts yet.\n"))
        (dolist (receipt held)
          (let ((id (plist-get receipt :event-id)))
            (insert (format "Filter stopped for event %s  " id))
            (insert-text-button "Retry filter" 'action
                                (lambda (_)
                                  (niwa-workspace-inbox-retry-semantic workspace connection id)
                                  (niwa-connections--show-inbox workspace connection)))
            (insert "\n")))
        (when held (insert "\n"))
        (dolist (receipt receipts)
          (let ((thread (plist-get receipt :thread-id)) (title (plist-get receipt :title))
                (author (plist-get receipt :author_login)) (url (plist-get receipt :url))
                (status (niwa-workspace-inbox-event-status receipt)))
            (insert (format "%s%s — %s%s\n" (if title (concat title " — ") "") thread
                            (if (eq status 'router-declined) "Router declined" status)
                            (if author (concat " by @" author) "")))
            (when-let* ((verdict (cadr (plist-get receipt :semantic))))
              (insert (format "  Semantic %s\n" verdict)))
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
  (pcase-let* ((`(,rev . ,snapshot) (niwa-connections--snapshot workspace connection))
               (`(,config ,package ,description ,effective) (niwa-connections--config workspace connection snapshot))
               (active (niwa-workspace-inbox-connection-settings workspace connection))
               (enabled (eq t (gethash "enabled" config t))))
    (insert (format "\n%s - %s - %s%s\n" connection (niwa-connector-package-name package)
                    (if enabled (niwa-connections--status workspace connection) "Paused")
                    (if (equal active effective) "" " - settings pending")))
    (insert-text-button (if (equal active effective) "Edit" "Review and accept")
                        'action (lambda (_) (niwa-connections--form workspace connection package config rev)))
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
                          (lambda (_)
                            (niwa-connections--keep workspace connection config package description active rev)
                            (niwa-connections workspace))))
    (insert "  ")
    (insert-text-button (if enabled "Pause" "Resume") 'action
                        (lambda (_)
                          (niwa-connections--lifecycle
                           workspace connection (not enabled) rev
                           (lambda (result)
                             ;; The renewal may finish after the user moved on: refresh in place only.
                             (if (eq t (plist-get result :ok))
                                 (niwa-connections--render workspace)
                               (message "%s" (plist-get result :message)))))))
    (insert "  ")
    (insert-text-button
     "Test connection" 'action
     (lambda (_) (niwa-connections--probe workspace connection package effective)))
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

(defun niwa-connections--render (workspace)
  "Redraw the Connections list of WORKSPACE in its buffer, if it is still live.
Neither starts connections nor shows the buffer."
  (when-let* ((buffer (get-buffer "*niwa connections*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t) (point (point)))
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
            (error (insert (format "\n%s: %s\n" connection (niwa-connector-redact (error-message-string err)))))))
        (goto-char (min point (point-max)))))))

;;;###autoload
(defun niwa-connections (workspace)
  "List installed connectors and connections for WORKSPACE."
  (interactive (list (niwa-workspace-current)))
  (niwa-connections-activate-workspace workspace)
  (get-buffer-create "*niwa connections*")
  (niwa-connections--render workspace)
  (with-current-buffer "*niwa connections*" (goto-char (point-min)))
  (pop-to-buffer "*niwa connections*"))

(provide 'niwa-connector-settings)
;;; niwa-connector-settings.el ends here
