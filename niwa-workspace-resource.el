;;; niwa-workspace-resource.el --- Read-only workspace discovery -*- lexical-binding: t -*-

;;; Commentary:
;; Project workspace and root coordination metadata, never a session's contents.

;;; Code:

(require 'map)
(require 'niwa-agent-control)
(require 'niwa-execution-target)
(require 'niwa-note-draft)
(require 'niwa-resource)
(require 'niwa-structs)

;; `niwa-coordination'
(declare-function niwa-coordination-external-task-ids "niwa-coordination" (session))
(autoload 'niwa-coordination-external-task-ids "niwa-coordination")

;; `niwa-tool-ui'
(declare-function niwa-tool-ui--workspace-roots "niwa-tool-ui" (workspace))
(declare-function niwa-tool-ui-workspace-roster "niwa-tool-ui" (workspace target &optional project))
(autoload 'niwa-tool-ui--workspace-roots "niwa-tool-ui")
(autoload 'niwa-tool-ui-workspace-roster "niwa-tool-ui")

;; `niwa-workspace-inbox-resource'
(declare-function niwa-workspace-inbox-resource-available-p "niwa-workspace-inbox-resource" (session))
(autoload 'niwa-workspace-inbox-resource-available-p "niwa-workspace-inbox-resource")
(declare-function niwa-workspace-inbox-resource-execute "niwa-workspace-inbox-resource" (operation components session))
(autoload 'niwa-workspace-inbox-resource-execute "niwa-workspace-inbox-resource")

;; `niwa-worktree'
(declare-function niwa-worktree-entries "niwa-worktree" (directory))
(autoload 'niwa-worktree-entries "niwa-worktree")
(declare-function niwa-worktree-repository-root "niwa-worktree" (directory))
(autoload 'niwa-worktree-repository-root "niwa-worktree")

(defun niwa-workspace-resource--checkout (cwd entries)
  "Find CWD's checkout among Git worktree ENTRIES."
  (let ((lookup (lambda (path)
                  (cl-find (directory-file-name (file-local-name path))
                           entries :key (lambda (entry) (plist-get entry :path)) :test #'equal))))
    ;; Prefixes also match unrelated nested repositories and submodules.
    (or (funcall lookup cwd)
        (when-let* ((root (niwa-worktree-repository-root cwd))) (funcall lookup root)))))

(defun niwa-workspace-resource--checkout-unavailable (caller target)
  "Explain why TARGET cannot be placed in CALLER's Git inventory, or nil."
  (let* ((here (niwa-session-execution-target caller))
         (local (niwa-execution-target-incarnation here))
         (peer (niwa-execution-target-incarnation target)))
    (cond
     ((or (niwa-execution-target-incarnation-changed-p here)
          (niwa-execution-target-incarnation-changed-p target)) "target replacement pending")
     ((eq here target) nil)
     ;; An unprobed remote peer is not evidence of a shared checkout.
     ((or (not local) (not peer)) "target identity unknown")
     ((not (equal local peer)) "different target"))))

(defun niwa-workspace-resource--isolation (row workspace)
  "Show live checkout isolation for ROW in WORKSPACE or a saved binding."
  (or (plist-get row :isolation)
      (when-let* ((cwd (plist-get row :live-directory))
                  (entries (niwa-worktree-entries (niwa-workspace-root workspace)))
                  (entry (niwa-workspace-resource--checkout cwd entries)))
        ;; Git lists the main checkout first, followed by linked checkouts.
        (if (eq entry (car entries)) "normal checkout" "linked worktree"))
      "unknown"))

(defun niwa-workspace-resource--metadata (source)
  "Project only coordination fields from roster SOURCE."
  (let* ((live (niwa-session-p source))
         (summary (unless live (plist-get source :summary)))
         (publication (if live (niwa-session-publication source) (plist-get source :publication)))
         (head (plist-get publication :head))
         (cwd (if live (niwa-execution-target-native-path
                        (niwa-session-execution-target source) (niwa-session-working-directory source))
                (plist-get summary :working-directory))))
    (list :live-target (and live (niwa-session-execution-target source))
          :live-directory (and live (niwa-session-working-directory source))
          :cwd (and (stringp cwd) (not (file-remote-p cwd)) cwd)
          :isolation (cond ((if live (niwa-session-draft source)
                              (niwa-note-draft-directory-name-p cwd)) "draft")
                           ((plist-get summary :worktree-directory) "saved worktree binding"))
          :preset (if live (niwa-session-preset-name source) (plist-get summary :preset-name))
          :model (if live (niwa-session-model-provider source) (plist-get summary :model-provider))
          :effort (if live (niwa-session-reasoning-effort source) (plist-get summary :reasoning-effort))
          :parent (if live (niwa-session-forked-from-session-id source)
                    (plist-get summary :forked-from-session-id))
          :saved (if live (niwa-session-updated-at source) (plist-get summary :updated-at))
          :revision (when head (file-name-nondirectory (directory-file-name (file-name-directory head)))))))

(defun niwa-workspace-resource--link (id)
  "Return the session discovery link for ID."
  (concat "sessions://" (niwa-resource-encode-component id)))

(defun niwa-workspace-resource--row (row)
  "Render the visible summary ROW on one line."
  (let ((mail (plist-get row :address)))
    (format "%s  %s  %s here (%s)  %s  %s"
            (niwa-workspace-resource--link (string-remove-prefix "session:" mail))
            mail (plist-get row :state)
            (if (equal (plist-get row :state) "closed") "saved; activity elsewhere unknown" "live")
            (replace-regexp-in-string "[[:cntrl:]]" " " (plist-get row :title))
            (string-join
             (cl-loop for key in '(:saved :revision :age_seconds :last_outcome :last_origin :last_user_at)
                      for value = (plist-get row key)
                      when value collect (format "%s=%s" (substring (symbol-name key) 1) value)) " "))))

(defun niwa-workspace-resource--roster (session &optional project)
  "Return SESSION's admitted roster with optional PROJECT fields."
  (let* ((roster (niwa-tool-ui-workspace-roster
                  (niwa-session-workspace session) (niwa-session-execution-target session)
                  project))
         (allowed (niwa-coordination-external-task-ids session)))
    (setf (plist-get roster :sessions)
          (cl-loop for row across (plist-get roster :sessions)
                   for sid = (string-remove-prefix "session:" (plist-get row :address))
                   when (or (not allowed) (member sid allowed)) collect row))
    roster))

(defun niwa-workspace-resource-plan-owner (session id)
  "Resolve ID for plan inspection within SESSION's coordination boundary."
  (let* ((roster (niwa-workspace-resource--roster session (lambda (source) (list :owner source))))
         (row (cl-find (concat "session:" id) (plist-get roster :sessions)
                       :key (lambda (entry) (plist-get entry :address)) :test #'equal))
         (owner (plist-get row :owner)))
    ;; Saved rows already require an exact incarnation match in the roster.
    (when (or (not owner)
              (and (niwa-session-p owner)
                   (niwa-workspace-resource--checkout-unavailable session (niwa-session-execution-target owner))))
      (signal 'niwa-resource-unavailable '("Session plans unavailable")))
    owner))

(defun niwa-workspace-resource-completions (session)
  "Return local session addresses visible to SESSION, without remote probes."
  (when-let* ((workspace (and session (niwa-session-workspace session)))
              ((not (file-remote-p (niwa-workspace-root workspace)))))
    (condition-case nil
        (cl-loop for row in (plist-get (niwa-workspace-resource--roster session) :sessions)
                 collect (niwa-workspace-resource--link (string-remove-prefix "session:" (plist-get row :address))))
      (file-error nil))))

(defun niwa-workspace-resource--sessions (session id operation)
  "Run OPERATION on SESSION's visible roots or their metadata for ID."
  (let* ((roster (niwa-workspace-resource--roster session #'niwa-workspace-resource--metadata))
         (rows (plist-get roster :sessions))
         (stamp (format-time-string "%FT%T%z")))
    (cond
     ((eq operation 'glob)
      (list :warning (plist-get roster :warning)
            :rows (cl-loop for row in rows
                           for sid = (string-remove-prefix "session:" (plist-get row :address))
                           collect (list (niwa-workspace-resource--link sid) sid))))
     ((eq operation 'grep)
      (list :resource-search-warning (plist-get roster :warning)
            :resource-search-documents
            (cl-loop for row in rows
                     for sid = (string-remove-prefix "session:" (plist-get row :address))
                     collect (cons sid (niwa-workspace-resource--row row)))))
     ((not id)
      (format "Workspace roots observed %s%s\n%s" stamp
              (if-let* ((warning (plist-get roster :warning))) (concat " - " warning) "")
              (mapconcat #'niwa-workspace-resource--row rows "\n")))
     (t
      (let* ((row (cl-find (concat "session:" id) rows :key (lambda (r) (plist-get r :address))
                           :test #'equal))
             (parent (plist-get row :parent))
             (target (plist-get row :live-target))
             (reason (and target (niwa-workspace-resource--checkout-unavailable session target))))
        (unless row
          (signal 'niwa-resource-unavailable '("Session unavailable; Read sessions:// for visible roots")))
        (format "%s\nobserved %s\n%scwd: %s\nisolation: %s\npreset: %s\nmodel: %s\neffort: %s%s%s%s%s"
                (niwa-workspace-resource--row row) stamp (if reason "recorded " "")
                (or (plist-get row :cwd) "unknown")
                (if reason (format "unknown (%s)" reason)
                  (niwa-workspace-resource--isolation row (niwa-session-workspace session)))
                (or (plist-get row :preset) "unknown")
                (or (plist-get row :model) "unknown") (or (plist-get row :effort) "default")
                (if (equal (plist-get row :state) "closed") ""
                  (concat "\nAgent activity: " (niwa-workspace-resource--link id) "/agents/"))
                (if reason "" (concat "\n" (niwa-workspace-resource--link id) "/plans/ - Plans and acceptance status"))
                (if (equal id (niwa-session-session-id session))
                    (concat "\n" (niwa-workspace-resource--link id) "/work/ - Private working files") "")
                (if (and parent (seq-some (lambda (r) (equal (plist-get r :address)
                                                             (concat "session:" parent))) rows))
                    (concat "\nForked from: " (niwa-workspace-resource--link parent)) "")))))))

(defun niwa-workspace-resource--agent-owner (caller id)
  "Return the live owner of ID if CALLER may inspect activity."
  (or (and (equal id (niwa-session-session-id caller)) caller)
      (let ((allowed (niwa-coordination-external-task-ids caller)))
        (when (or (not allowed) (member id allowed))
          (cl-find id (niwa-tool-ui--workspace-roots (niwa-session-workspace caller))
                   :key #'niwa-session-session-id :test #'equal)))
      (signal 'niwa-resource-unavailable '("Live agent activity unavailable; Read sessions://"))))

(defun niwa-workspace-resource--agent-row (owner row record result-base)
  "Render OWNER's activity ROW for RECORD, linking results only with RESULT-BASE."
  (let* ((path (plist-get row :path))
         (turn (and record (niwa-agent-record-invocation record)))
         ;; A queued move changes the record, not the current turn.
         (cwd (or (and turn (niwa-agent-invocation-working-directory turn))
                  (and record (niwa-agent-record-working-directory record))
                  (niwa-session-working-directory owner))))
    (format "%s  %s  %s%s%s  cwd=%s%s"
            path (plist-get row :role) (plist-get row :activity)
            (if-let* ((delay (plist-get row :delayed_by))) (concat "  delayed_by=" delay) "")
            (if-let* ((quiet (plist-get row :quiet_seconds))) (format "  quiet_seconds=%d" quiet) "")
            (replace-regexp-in-string "[[:cntrl:]]" " " (niwa-execution-target-native-path
                                                          (niwa-session-execution-target owner) cwd))
            (if (and record result-base)
                (concat (if (niwa-agent-control-result-ready-p record) "  ready " "  not-ready ")
                        result-base (substring path 1))
              ""))))

(defun niwa-workspace-resource--agents (caller id operation)
  "Run OPERATION on live activity in session ID visible to CALLER."
  (let* ((owner (niwa-workspace-resource--agent-owner caller id))
         (base (concat (niwa-workspace-resource--link id) "/agents/"))
         (result-base (and (eq caller owner) base))
         (rows (niwa-agent-control-list-agents owner))
         (hits (unless (eq operation 'read)
                 (cl-loop for row in rows for line from 2
                          for path = (plist-get row :path) for name = (substring path 1)
                          collect (list (if (and result-base (not (equal path "/root")))
                                            (concat result-base name)
                                          (format "%s:%d  %s" base line path)) name)))))
    (if (eq operation 'glob)
        (list :rows hits)
      (let* ((records (map-into (niwa-session-agent-registry owner) '(hash-table :test equal)))
             (text (concat "Live agents observed " (format-time-string "%FT%T%z") "\n"
                           (mapconcat (lambda (row)
                                        (niwa-workspace-resource--agent-row
                                         owner row (gethash (plist-get row :path) records) result-base))
                                      rows "\n"))))
        (if (eq operation 'grep)
            (let ((doc (niwa-resource-text-document base text)))
              (list :resource-search-documents (list (cons "session/agents" text))
                    :resource-search-visible-p
                    (lambda () (eq owner (niwa-workspace-resource--agent-owner caller id)))
                    :resource-search-maps
                    (list (cons "session/agents" (plist-put doc :links (vconcat (cons base (mapcar #'car hits))))))))
          text)))))

(defun niwa-workspace-resource--worktrees (caller operation)
  "List CALLER's Git worktrees and resident roots for OPERATION."
  (let* ((workspace (niwa-session-workspace caller))
         (entries (niwa-worktree-entries (niwa-workspace-root workspace)))
         (allowed (niwa-coordination-external-task-ids caller))
         (roots (make-hash-table :test #'equal)))
    (unless entries
      (signal 'niwa-resource-unavailable '("Git worktree listing unavailable for this workspace")))
    (dolist (session (niwa-tool-ui--workspace-roots workspace))
      (when (and (or (not allowed) (member (niwa-session-session-id session) allowed))
                 (not (niwa-workspace-resource--checkout-unavailable
                       caller (niwa-session-execution-target session))))
        (when-let* ((entry (niwa-workspace-resource--checkout (niwa-session-working-directory session) entries))
                    (path (plist-get entry :path)))
          (push (niwa-workspace-resource--link (niwa-session-session-id session)) (gethash path roots)))))
    (let ((text (string-join
                 (cons (format "Git worktrees observed %s; live sessions here" (format-time-string "%FT%T%z"))
                       (cl-loop for entry in entries
                                for path = (plist-get entry :path)
                                collect (format "%s  %s  HEAD %s  %s"
                                                (string-replace "\n" "\\n" path)
                                                (cond ((plist-get entry :detached) "detached")
                                                      ((plist-get entry :bare) "bare")
                                                      ((plist-get entry :branch))
                                                      (t "unknown"))
                                                (or (plist-get entry :head) "unknown")
                                                (string-join (sort (gethash path roots)) " ")))) "\n")))
      (if (eq operation 'grep)
          (list :resource-search-documents (list (cons "workspace/worktrees" text))
                :resource-search-maps
                (list (cons "workspace/worktrees" (niwa-resource-text-document "workspace://worktrees/" text))))
        text))))

(defun niwa-workspace-resource-execute (operation scheme components session)
  "Run OPERATION on SCHEME and COMPONENTS for the calling SESSION."
  (let* ((workspace (niwa-session-workspace session))
         (target (niwa-session-execution-target session))
         (root (niwa-execution-target-native-path target (niwa-workspace-root workspace))))
    (cond
     ((and (eq scheme 'sessions) (equal (cadr components) "agents"))
      (niwa-workspace-resource--agents session (car components) operation))
     ((eq scheme 'sessions) (niwa-workspace-resource--sessions session (car components) operation))
     ((member (car components) '("connections" "inbox"))
      (niwa-workspace-inbox-resource-execute operation components session))
     (components (niwa-workspace-resource--worktrees session operation))
     (t
      (format (concat "Workspace: %s\nProject root: %s\nExecution target: %s\n"
                      "Live observation: %s\nworkspace://worktrees/ - Git worktrees\n"
                      "workspace://notes/ - Marked-code notes\n"
                      "workspace://work/ - Temporary shared working files and handoffs\n"
                      "sessions:// - Workspace roots and mail targets%s")
              (or (niwa-workspace-name workspace) root) root
              (niwa-execution-target-label target) (format-time-string "%FT%T%z")
              (if (niwa-workspace-inbox-resource-available-p session)
                  (concat "\nworkspace://connections/ - Accepted connections and capabilities"
                          "\nworkspace://inbox/ - Stored receipts and threads") ""))))))

(provide 'niwa-workspace-resource)
;;; niwa-workspace-resource.el ends here
