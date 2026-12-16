;;; niwa-workspace-inbox-resource.el --- Stored Inbox and on-demand views -*- lexical-binding: t -*-

;;; Commentary:
;; Discovery reads visible receipt snapshots.  Only exact view Reads fetch.

;;; Code:

(require 'niwa-connector)
(require 'niwa-coordination)
(require 'niwa-resource)
(require 'niwa-tools)
(require 'niwa-turn)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-router)

(defun niwa-workspace-inbox-resource-available-p (session)
  "Whether SESSION can inspect the stored Inbox from this root."
  (and session (stringp (niwa-session-session-id session))
       (equal (niwa-current-origin) "/root")
       (eq session (niwa-tools--current-context))
       (niwa-tools-inspection-allowed-p session niwa-tools--current-engine 'inbox)))

(defun niwa-workspace-inbox-resource--link (connection kind id)
  "Return the exact receipt link for CONNECTION, KIND and ID."
  (concat "workspace://inbox/" (niwa-resource-encode-component connection) "/" kind "/"
          (niwa-resource-encode-component id)))

(defun niwa-workspace-inbox-resource-review-link (workspace thread)
  "Return the review link advertised for WORKSPACE's THREAD, without fetching."
  (when-let* ((id (plist-get thread :thread-id))
              (view (niwa-connector-inbox-view workspace thread nil)))
    (concat (niwa-workspace-inbox-resource--link (plist-get thread :connection) "threads" id)
            "/" (niwa-resource-encode-component view))))

(defun niwa-workspace-inbox-resource--routing (thread)
  "Return the Router state for THREAD without including assignment text."
  (when-let* ((state (plist-get (plist-get thread :router) :state)))
    (symbol-name state)))

(defun niwa-workspace-inbox-resource--record (thread event)
  "Render stored THREAD or its EVENT, with links to related records."
  (let* ((connection (plist-get thread :connection))
         (record (niwa-workspace-inbox-summary thread event))
         (id (plist-get record :thread_id))
         (latest (car (last (plist-get thread :events))))
         (events (plist-get record :events)))
    (when events (setq record (map-delete record :events)))
    (string-join
     (delq nil
           (list (format "Stored Inbox (revision %s)" (plist-get thread :rev))
                 (json-serialize
                  (append record (list :bound (if (plist-get thread :owner) t :false)
                                       :routing (niwa-workspace-inbox-resource--routing thread))
                          (unless event (list :title (plist-get latest :title) :url (plist-get latest :url)))
                          (unless id (list :event_ref (plist-get event :event-id))))
                  :null-object nil)
                 (when (and event id) (niwa-workspace-inbox-resource--link connection "threads" id))
                 (when events
                   (mapconcat (lambda (item)
                                (concat (niwa-workspace-inbox-resource--link
                                         connection "events" (plist-get item :event_id))
                                        "  " (plist-get item :summary))) events "\n"))))
     "\n")))

(defun niwa-workspace-inbox-resource--rows (threads connection kind)
  "List visible THREADS under CONNECTION and KIND, or their directories."
  (cond
   ((not connection)
    (cl-loop for name in (delete-dups (mapcar (lambda (item) (plist-get item :connection)) threads))
             collect (list (concat "workspace://inbox/" (niwa-resource-encode-component name) "/")
                           name "Stored Inbox")))
   ((not kind)
    (cl-loop for name in '("events" "threads")
             collect (list (niwa-workspace-inbox-resource--link connection name "") name "Stored")))
   (t
    (cl-loop for thread in threads
             for key = (plist-get thread :thread-id)
             for events = (plist-get thread :events)
             for threaded = (equal kind "threads")
             when (or (not threaded) (stringp key))
             append (cl-loop for event in (if threaded (list (car (last events))) (reverse events))
                             for id = (if threaded key (plist-get event :event-id))
                             collect (list (niwa-workspace-inbox-resource--link connection kind id) id
                                           (or (plist-get event :title) "")
                                           (or (plist-get event :author_login) "")
                                           (symbol-name (niwa-workspace-inbox-event-status event))
                                           (or (plist-get event :url) "")
                                           (or (plist-get (plist-get thread :owner) :session) "unbound")
                                           (or (niwa-workspace-inbox-resource--routing thread) "")))))))

(defun niwa-workspace-inbox-resource--exact (operation components thread session snapshot limited)
  "Run OPERATION at COMPONENTS on THREAD for SESSION and SNAPSHOT.
LIMITED renders the lookup summary instead of the ordinary record."
  (let* ((kind (nth 2 components)) (id (nth 3 components)) (requested (nth 4 components))
         (event (and (equal kind "events") (niwa-workspace-inbox--event-in thread id)))
         (link (niwa-workspace-inbox-resource--link (cadr components) kind id))
         (view (niwa-connector-inbox-view (niwa-session-workspace session) thread event))
         (child (and view (concat link "/" (niwa-resource-encode-component view)))))
    (cond
     (requested
      (if (equal requested view)
          (list :inbox-view components :resource-status 'on-demand
                :result "Use Read on this address to request current connector content.")
        :unsupported))
     ((eq operation 'complete) (when child (list child)))
     ((eq operation 'glob) (list (list link id)))
     (t
      (let ((text (concat (if limited (json-serialize (niwa-workspace-inbox-summary thread event) :null-object nil)
                            (niwa-workspace-inbox-resource--record thread event))
                          (when child
                            (concat "\n" child (if event "  event_id: current body" "  thread_id: current review")
                                    " (Read on demand)")))))
        ;; Keep stored lines and the view link at their search offsets.
        (if (eq operation 'read)
            (concat text (unless (or event limited) (niwa-workspace-inbox-resource--actions session snapshot thread)))
          (list :resource-search-documents (list (cons "inbox/record" text))
                :resource-search-maps (list (cons "inbox/record" (niwa-resource-text-document link text))))))))))

(defun niwa-workspace-inbox-resource--actions (session snapshot thread)
  "Describe SESSION's choices on THREAD using coordination SNAPSHOT, not grants."
  (when-let* ((native (niwa-tools--active-tool-names session niwa-tools--current-engine))
              (visible (niwa-tools-visibility niwa-tools--current-engine))
              ((funcall visible "Inbox"))
              ((or (member "Inbox" native)
                   (and (member "Eval" native) (funcall visible "Eval")
                        (member "Inbox" (niwa-tools--eval-roster session :engine niwa-tools--current-engine
                                                                :include-hidden t)))))
              (connection (plist-get thread :connection))
              (actions (niwa-connector-inbox-actions (niwa-session-workspace session) connection)))
    (let* ((id (niwa-session-session-id session))
           (chat (equal id (plist-get snapshot :chat-id)))
           (owner (plist-get (plist-get thread :owner) :session))
           (observing (member id (niwa-workspace-inbox--observers thread)))
           (destination (cons connection (plist-get thread :thread-id)))
           (offer (niwa-workspace-router--offer-p session destination thread))
           (router (and offer chat (eq 'owner (niwa-coordination-turn-kind session))
                        (niwa-workspace-router--active-lead session thread)))
           (subscribe (cdr (assoc "subscribe" actions)))
           (limit (cdr (assoc "hand_back" actions)))
           choices)
      (when (and (assoc "bind" actions) chat (not owner)
                 (if offer router (niwa-coordination-owner-chat-turn-p session snapshot)))
        (push "bind(task_session)" choices))
      (when (and limit (equal owner id) (eq 'owner (niwa-coordination-turn-kind session))
                 (or chat (member id (plist-get snapshot :tasks))
                     (cl-find id (plist-get snapshot :requests)
                              :key (lambda (item) (plist-get item :recipient-id)) :test #'equal)))
        (push (format "hand_back(generation, text up to %d chars)" limit) choices))
      (when (and subscribe (not observing) (not (equal id owner))
                 (if offer router (or owner (niwa-workspace-inbox--observed-p thread))))
        (push (if (and router (equal subscribe "router")) "subscribe([task_session])" "subscribe") choices))
      (when (and observing (assoc "unsubscribe" actions)) (push "unsubscribe" choices))
      (when choices (concat "\nInbox actions: " (string-join (nreverse choices) "; "))))))

(defun niwa-workspace-inbox-resource--inbox (operation components threads session snapshot limited)
  "Run OPERATION on COMPONENTS within visible THREADS for SESSION and SNAPSHOT.
Pass the call's LIMITED grant to exact records."
  (let* ((connection (nth 1 components)) (kind (nth 2 components)) (id (nth 3 components))
         (selected (if connection
                       (seq-filter (lambda (thread) (equal (plist-get thread :connection) connection)) threads)
                     threads)))
    (if (and connection (not selected)) :missing
      (if id
          (let* ((store (list :threads selected))
                 (event-p (equal kind "events"))
                 (thread (if event-p (niwa-workspace-inbox--event-thread store connection id)
                           (niwa-workspace-inbox--thread-in store connection id))))
            (if thread (niwa-workspace-inbox-resource--exact operation components thread session snapshot limited)
              :missing))
        (niwa-resource--catalog-result
         operation (concat "workspace://" (niwa-resource--canonical-components components) "/")
         (niwa-workspace-inbox-resource--rows selected connection kind) "No visible stored Inbox records")))))

(defun niwa-workspace-inbox-resource--source (source)
  "Project only recognized public identifiers from accepted SOURCE."
  (cl-loop for (key . value) in (cdr source)
           for pattern = (pcase (cons (car source) key)
                           (`("github" . "repository") "[[:alnum:]_.-]+/[[:alnum:]_.-]+")
                           (`("gitlab" . "project") "[[:alnum:]_./-]+")
                           (`("gitlab" . "host") "https://[[:alnum:].-]+\\(?::[0-9]+\\)?"))
           when (and pattern (stringp value) (string-match-p (concat "\\`" pattern "\\'") value))
           collect (concat key "=" (niwa-connector-redact value))))

(defun niwa-workspace-inbox-resource--capabilities (workspace name connector)
  "Describe CONNECTOR for NAME in WORKSPACE without starting or probing it."
  (let* ((instance (gethash (niwa-connector--key workspace name) niwa-connector--instances))
         (package (niwa-connector-local-package connector instance))
         (provides (and package (niwa-connector-package-provides package)))
         (phase (if instance (niwa-connector--instance-phase instance) 'stopped))
         (live (and (eq phase 'configured) (process-live-p (niwa-connector--instance-process instance))))
         (reply (and live (niwa-connector--instance-configuration instance)))
         (readable (and live (member "inbox" provides) (niwa-connector--inbox-reading-p instance)))
         (post (and live (member "outbox" provides) (niwa-workspace-adapter-available-p instance))))
    (list (symbol-name (if (and (eq phase 'configured) (not live)) 'reconnecting phase))
          (concat "Declared: " (if provides (string-join provides ", ") "unknown"))
          (concat "Outbox operations (not grants): "
                  (if-let* ((actions (and package (niwa-connector-package-outbox-actions package))))
                      (mapconcat (lambda (pair) (concat (car pair) " " (json-serialize (cdr pair)))) actions "; ")
                    "none"))
          (concat "Live capabilities (not grants): "
                  (if live
                      (string-join (delq nil (list (when readable "read")
                                                  (when (and readable (eq t (gethash "can_fetch" reply))) "fetch")
                                                  (when (and readable (eq t (gethash "can_review" reply))) "review")
                                                  (when post "post")
                                                  (when (and post (niwa-publication-adapter-destination instance))
                                                    "publish"))) ", ")
                    "unknown")))))

(defun niwa-workspace-inbox-resource--remember (seen key)
  "Record KEY in SEEN, rejecting ambiguous stored identities."
  (when (gethash key seen) (error "Duplicate Inbox identity"))
  (puthash key t seen))

(defun niwa-workspace-inbox-resource--connections (operation workspace name threads chat-p)
  "Run OPERATION on WORKSPACE connection NAME or its catalog.
Only workspace chat (CHAT-P) can see connections outside visible THREADS."
  (let* ((root "workspace://connections/")
         (names (mapcar (lambda (thread) (plist-get thread :connection)) threads))
         (file (niwa-workspace-inbox--settings-file workspace))
         (identity (niwa-coordination-local-identity file))
         (entries (niwa-coordination-snapshot-file file))
         (rows (cl-loop with seen = (make-hash-table :test #'equal)
                        initially (dolist (entry entries)
                                    (let ((key (plist-get entry :connection)))
                                      (unless (and (plistp entry) (stringp key) (plistp (plist-get entry :settings)))
                                        (error "Invalid connection entry"))
                                      (niwa-workspace-inbox-resource--remember seen key)))
                        for entry in entries
                        for connection = (plist-get entry :connection)
                        for settings = (plist-get entry :settings)
                        for source = (plist-get settings :source)
                        for inbox = (member connection names)
                        when (and (or chat-p inbox) (or (not name) (equal name connection))
                                  (niwa-connector--name-p connection) (niwa-connector--name-p (car source))
                                  (not (plist-get settings :removed)))
                        collect (append (list (concat root (niwa-resource-encode-component connection))
                                              connection (car source))
                                        (unless (eq operation 'glob)
                                          (append (niwa-workspace-inbox-resource--source source)
                                                  (niwa-workspace-inbox-resource--capabilities
                                                   workspace connection (car source))))
                                        (when inbox (list (concat "workspace://inbox/"
                                                                  (niwa-resource-encode-component connection) "/")))))))
    (niwa-workspace-inbox--index workspace :connections identity entries)
    (if (and name (not rows)) :missing
      (niwa-resource--catalog-result operation (if name (caar rows) root) rows "No visible accepted connections"))))

(defun niwa-workspace-inbox-resource--snapshot (operation components session &optional limited)
  "Run OPERATION at COMPONENTS as SESSION with any LIMITED Read grant."
  (unless (niwa-workspace-inbox-resource-available-p session)
    (signal 'niwa-resource-unavailable '("Inbox inspection not permitted for this caller")))
  (pcase
      (condition-case nil
          (let* ((workspace (niwa-session-workspace session))
                 (snapshot (niwa-coordination-snapshot workspace))
                 (chat (plist-get snapshot :chat-id))
                 (id (niwa-session-session-id session))
                 (file (niwa-workspace-inbox--file workspace))
                 (identity (niwa-coordination-local-identity file))
                 (store (niwa-coordination-snapshot-file file '(:threads nil)))
                 (threads (pcase store
                            (`(:threads ,(and (pred proper-list-p) items)) items)
                            (_ (error "Invalid Inbox store"))))
                 (keys (make-hash-table :test #'equal))
                 (events (make-hash-table :test #'equal))
                 (visible (cl-loop for thread in threads
                                   for connection = (plist-get thread :connection)
                                   unless (and (plistp thread) (stringp connection))
                                   do (error "Invalid Inbox thread")
                                   do (niwa-workspace-inbox-resource--remember
                                       keys (cons connection (plist-get thread :thread-id)))
                                      (dolist (event (plist-get thread :events))
                                        (niwa-workspace-inbox-resource--remember
                                         events (cons connection (plist-get event :event-id))))
                                   when (niwa-workspace-inbox-visible-p thread id chat) collect thread)))
            (niwa-workspace-inbox--index workspace :threads identity threads)
            (if (equal (car components) "connections")
                (niwa-workspace-inbox-resource--connections operation workspace (cadr components) visible (equal id chat))
              (niwa-workspace-inbox-resource--inbox operation components visible session snapshot limited)))
        (error (signal 'niwa-resource-unavailable '("Stored Inbox unavailable; check workspace storage"))))
    (:missing (signal 'niwa-resource-unavailable '("Record unavailable; Read workspace://")))
    (:unsupported (signal 'niwa-resource-unavailable
                          (list (concat "View unavailable; check the running connector and Read workspace://"
                                        (niwa-resource--canonical-components (take 4 components))))))
    (result result)))

(defun niwa-workspace-inbox-resource-fetch (session components callback)
  "Fetch an authorized view for SESSION at COMPONENTS, answering CALLBACK.
Return a cancellation function.  Recheck the caller and the live view
before delivering even a provider failure."
  (let ((workspace (niwa-session-workspace session)) (id (niwa-session-session-id session))
        (buffer (current-buffer)) (engine niwa-tools--current-engine)
        (target (list (if (equal (nth 2 components) "events") :event_id :thread_id) (nth 3 components))))
    (niwa-connector-fetch
     workspace (nth 1 components) target
     (lambda (status body)
       (let ((niwa-tools--current-engine engine))
         (cond
          ((not (and (buffer-live-p buffer) (eq workspace (niwa-session-workspace session))
                     (equal id (niwa-session-session-id session))
                     (ignore-errors
                       (with-current-buffer buffer
                         (niwa-workspace-inbox-resource--snapshot 'read components session)))))
           (funcall callback nil "Record unavailable; Read workspace://"))
          ((eq status 'fetched)
           (funcall callback (concat "On demand " (format-time-string "%FT%T%z") "\n" body) nil))
          (t (funcall callback nil (format "Connector %s: %s unavailable; retry or Read workspace://%s"
                                          (cadr components) (nth 4 components)
                                          (niwa-resource--canonical-components (take 4 components)))))))))))

(defun niwa-workspace-inbox-resource-execute (operation components session limited)
  "Run OPERATION at COMPONENTS with the call's LIMITED Read grant.
Recheck SESSION before delayed delivery."
  (let ((result (niwa-workspace-inbox-resource--snapshot operation components session limited)))
    (if (not (eq operation 'grep)) result
      (let ((buffer (current-buffer)) (engine niwa-tools--current-engine)
            (workspace (niwa-session-workspace session)) (id (niwa-session-session-id session))
            (documents (plist-get result :resource-search-documents)))
        (plist-put result :resource-search-visible-p
                   (lambda ()
                     (and (buffer-live-p buffer)
                          (eq workspace (niwa-session-workspace session))
                          (equal id (niwa-session-session-id session))
                          (with-current-buffer buffer
                            (let ((niwa-tools--current-engine engine))
                              (equal documents
                                     (plist-get (niwa-workspace-inbox-resource--snapshot
                                                 operation components session)
                                                :resource-search-documents)))))))))))

(defun niwa-workspace-inbox-resource-completions (session token)
  "Return visible collection members for SESSION's workspace TOKEN."
  (when (and (niwa-workspace-inbox-resource-available-p session)
             (niwa-session-workspace session))
    (let ((parent (substring token 0 (1+ (cl-position ?/ token :from-end t)))))
      (if (equal parent "workspace://") '("workspace://connections/" "workspace://inbox/")
        (when (and (not (file-remote-p (niwa-workspace-root (niwa-session-workspace session))))
                   (string-match-p "\\`workspace://\\(?:inbox\\|connections\\)/" parent))
          (ignore-errors
            (let* ((parsed (niwa-resource-parse-address (string-remove-suffix "/" parent)))
                   (parts (plist-get parsed :components))
                   (workspace (niwa-session-workspace session))
                   (routes (niwa-coordination-completion-metadata session))
                   (chat (plist-get routes :chat-id)) (id (niwa-session-session-id session))
                   (threads (niwa-workspace-inbox-completion-rows workspace :threads (niwa-workspace-inbox--file workspace)))
                   (visible (seq-filter (lambda (thread) (niwa-workspace-inbox-visible-p thread id chat)) threads)))
              (when routes
                (cond
                 ((equal parts '("connections"))
                  (cl-loop for (name . source) in (niwa-workspace-inbox-completion-rows
                                                   workspace :connections (niwa-workspace-inbox--settings-file workspace))
                           when (and (niwa-connector--name-p name) (niwa-connector--name-p source)
                                     (or (equal chat id) (cl-find name visible :key (lambda (row) (plist-get row :connection))
                                                                  :test #'equal)))
                           collect (concat parent (niwa-resource-encode-component name))))
                 ((plist-get parsed :dynamic-p)
                  (mapcar #'car (niwa-workspace-inbox-resource--inbox 'glob parts visible session routes nil)))
                 ((and (equal (car parts) "inbox") (length= parts 4))
                  (let ((links (niwa-workspace-inbox-resource--inbox 'complete parts visible session routes nil)))
                    (when (listp links) links))))))))))))

(provide 'niwa-workspace-inbox-resource)
;;; niwa-workspace-inbox-resource.el ends here
