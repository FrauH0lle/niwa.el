;;; niwa-resource-capf.el --- Resource-address completion -*- lexical-binding: t; -*-

;;; Commentary:

;; Bounded metadata completion for canonical resource addresses.  Candidates
;; are always plain address strings; completion never binds or reads a target.

;;; Code:

(eval-when-compile
  (require 'cl-lib))

(require 'niwa-resource)

(autoload 'niwa-model-resource-entries "niwa-model-resource")
(autoload 'niwa-preset-resource-entries "niwa-preset-resource")

;; `cl-lib'
(declare-function cl-find-if "cl-lib" (predicate sequence &rest args))

;; `niwa-agent-control'
(declare-function niwa-agent-control-result-ready-p
                  "niwa-agent-control" (record))

;; `niwa-execution-spool'
(declare-function niwa-execution-spool-logical-name "niwa-execution-spool" (path))
(declare-function niwa-execution-spool-private-p "niwa-execution-spool" (path))

;; `niwa-resource'
(defvar niwa-resource-supported-schemes)

;; `niwa-resource-info'
(autoload 'niwa-resource-info-completions "niwa-resource-info")

;; `niwa-skills-core'
(declare-function niwa-skill-description "niwa-skills-core" (skill) t)
(declare-function niwa-skill-name "niwa-skills-core" (skill) t)
(declare-function niwa-skill-source-dir "niwa-skills-core" (skill) t)

;; `niwa-tool-usage'
(autoload 'niwa-tool-usage-available-p "niwa-tool-usage")
(autoload 'niwa-tool-usage-links "niwa-tool-usage")

;; `niwa-turn'
(autoload 'niwa-current-origin "niwa-turn")

;; `niwa-workspace-inbox-resource'
(declare-function niwa-workspace-inbox-resource-completions "niwa-workspace-inbox-resource" (session token))
(autoload 'niwa-workspace-inbox-resource-completions "niwa-workspace-inbox-resource")

;; `niwa-workspace-resource'
(autoload 'niwa-workspace-resource-request-completions "niwa-workspace-resource")
(autoload 'niwa-workspace-resource-schedules-p "niwa-workspace-resource")

(defvar niwa--data-buffer)
(defvar niwa--session)


;;
;;; Candidate helpers

(defun niwa-resource-capf--session ()
  "Return the session owning the current composer, if any."
  (or (and (boundp 'niwa--session) niwa--session)
      (and (boundp 'niwa--data-buffer)
           (buffer-live-p niwa--data-buffer)
           (buffer-local-value 'niwa--session niwa--data-buffer))))

(defun niwa-resource-capf--decode (component metadata &optional allow-separator)
  "Decode canonical COMPONENT, or return nil when it is incomplete.

When ALLOW-SEPARATOR is non-nil, decode a component such as an MCP server
name without treating an encoded slash as a path separator."
  (condition-case nil
      (funcall (plist-get metadata :decode-component)
               component allow-separator)
    (error nil)))

(defun niwa-resource-capf--result (start end entries)
  "Build a non-exclusive CAPF result for START, END, and ENTRIES."
  (when entries
    (let ((entries (delete-dups entries)))
      (list start end (mapcar #'car entries)
            :exclusive 'no
            :annotation-function
            (let ((annotations entries))
              (lambda (candidate)
                (or (cdr (assoc candidate annotations)) "")))))))

(defun niwa-resource-capf--directory-files (directory prefix)
  "Return visible immediate entries in DIRECTORY matching PREFIX."
  (condition-case nil
      (when (file-directory-p directory)
        (unless (string-prefix-p "." prefix)
          (directory-files directory t (concat "\\`" (if (string-empty-p prefix) "[^.]" (regexp-quote prefix))) nil 100)))
    (error nil)))

(defun niwa-resource-capf--address (prefix components)
  "Return PREFIX joined with encoded COMPONENTS."
  (concat prefix
          (unless (or (string-suffix-p "/" prefix)
                      (null components))
            "/")
          (mapconcat #'niwa-resource-encode-component components "/")))

(defun niwa-resource-capf--path-entries
    (scheme root tail metadata &optional address-prefix annotation)
  "Complete one directory level below ROOT for SCHEME and TAIL.

TAIL is the path below ADDRESS-PREFIX.  Only directory metadata is
consulted; no candidate file is opened."
  (when (and root
             (not (file-remote-p root))
             (file-directory-p root))
    (let* ((trailing (string-suffix-p "/" tail))
           (parts (if (string-empty-p tail)
                      nil
                    (split-string (if trailing
                                      (substring tail 0 -1)
                                    tail)
                                  "/" nil)))
           (invalid-p (or (string-prefix-p "/" tail)
                          (string-match-p "//" tail)))
           (directory-raw (if trailing parts (butlast parts)))
           (directory-components
            (and (not invalid-p)
                 (mapcar (lambda (component)
                           (niwa-resource-capf--decode
                            component metadata))
                         directory-raw))))
      (unless (memq nil directory-components)
        (let* ((directory
                (condition-case nil
                    (funcall (plist-get metadata :safe-path)
                             root directory-components)
                  (error nil)))
               (files (and directory
                           (niwa-resource-capf--directory-files
                            directory (if trailing "" (or (niwa-resource-capf--decode (car (last parts)) metadata) "")))))
               (prefix (or address-prefix (format "%s://" scheme)))
               entries)
          (dolist (file files (delete-dups (nreverse entries)))
            (let* ((name (file-name-nondirectory file))
                   (components (append directory-components (list name)))
                   (logical (if (and (eq scheme 'output) (equal (car directory-components) "logs"))
                                (append directory-components (list (niwa-execution-spool-logical-name name)))
                              components))
                   (relative
                    (mapconcat #'niwa-resource-encode-component
                               logical "/"))
                   (address (niwa-resource-capf--address prefix logical))
                   (safe
                    (condition-case nil
                        (funcall (plist-get metadata :safe-path)
                                 root components)
                      (error nil))))
              (when (and safe
                         (not (and (eq scheme 'private) (equal (car components) "plans")))
                         (not (and (eq scheme 'output)
                                   (niwa-execution-spool-private-p relative)))
                         (string-prefix-p tail relative))
                (let ((dir (file-directory-p file)))
                  (push
                   (cons (if dir (concat address "/") address)
                         (format " %s [%s]"
                                 (or annotation (format "[%s]" scheme))
                                 (if dir "dir" "file")))
                   entries))))))))))

(defun niwa-resource-capf--niwa (token metadata)
  "Complete catalog TOKEN from local METADATA without opening a manual."
  (cond
   ((string-prefix-p "niwa://presets/" token)
    (cl-loop for (link name) in (niwa-preset-resource-entries)
             when (string-prefix-p token link) collect (cons link (concat " " name))))
   ((string-prefix-p "niwa://models/" token)
    (condition-case nil
        (let* ((parent (substring token 0 (1+ (cl-position ?/ token :from-end t))))
               (parts (plist-get (niwa-resource-parse-address parent) :components)))
          (cl-loop for (link name) in (niwa-model-resource-entries (cadr parts))
                   when (string-prefix-p token link) collect (cons link (concat " " name))))
      (niwa-resource-error nil)))
   ((not (string-prefix-p "niwa://docs/" token))
    (append
     (when (string-prefix-p token "niwa://docs/")
       '(("niwa://docs/" . " [installed documentation]")))
     (when (string-prefix-p token "niwa://models/")
       '(("niwa://models/" . " [configured models]")))
     (when (string-prefix-p token "niwa://presets/")
       '(("niwa://presets/" . " [registered presets]")))
     (when (niwa-resource-capf--session)
       (with-current-buffer (if (buffer-live-p (bound-and-true-p niwa--data-buffer))
                                niwa--data-buffer (current-buffer))
         (cond
          ((string-prefix-p "niwa://quotas/" token)
           (cl-loop for link in (niwa-tool-usage-links)
                    when (string-prefix-p token link)
                    collect (cons link " [subscription quota]")))
          ((and (string-prefix-p token "niwa://quotas/") (niwa-tool-usage-available-p))
           '(("niwa://quotas/" . " [fetch account-wide quotas]"))))))))
   ((string-prefix-p "niwa://docs/" token)
    (condition-case nil
        (let* ((parent (substring token 0 (1+ (cl-position ?/ token :from-end t))))
               (parsed (niwa-resource-parse-address parent))
               (parts (plist-get parsed :components))
               (root (cdr (assq 'niwa (plist-get metadata :roots)))))
          (when (and root (not (file-remote-p root)))
            (cl-loop with dir = (funcall (plist-get metadata :safe-path) root (cdr parts))
                     for link in (niwa-resource--docs-entries dir (plist-get parsed :canonical))
                     when (string-prefix-p token link)
                     collect (cons link (if (string-suffix-p "/" link)
                                            " [directory]" " [manual]")))))
      (error nil)))))

(defun niwa-resource-capf--skill-annotation (skill kind)
  "Return completion annotation for SKILL labeled with KIND."
  (format " [%s] %s%s"
          kind
          (niwa-skill-name skill)
          (if-let* ((description (niwa-skill-description skill)))
              (format " - %s" description)
            "")))

(defun niwa-resource-capf--skills (tail metadata)
  "Complete exact skill addresses and package files matching TAIL in METADATA."
  (cl-loop for entry in (plist-get metadata :skills)
           for skill = (plist-get entry :skill)
           for address = (plist-get entry :address)
           for locator = (substring address (length "skill://"))
           for annotation = (niwa-resource-capf--skill-annotation
                             skill (or (plist-get entry :origin) "exact"))
           append (cond
                   ((string-prefix-p tail locator) (list (cons address annotation)))
                   ((string-prefix-p (concat locator "/") tail)
                    (niwa-resource-capf--path-entries
                     'skill (niwa-skill-source-dir skill)
                     (substring tail (1+ (length locator))) metadata address
                     (string-trim-left annotation))))))

(defun niwa-resource-capf--schedules (token session)
  "Complete TOKEN for SESSION without consulting the schedule store."
  (when-let* ((id (and session (niwa-session-session-id session))))
    (let* ((jobs (string-prefix-p "workspace://" token))
           (link (if jobs "workspace://schedules/"
                   (concat "sessions://" (niwa-resource-encode-component id) "/schedules/"))))
      (with-current-buffer (if (buffer-live-p (bound-and-true-p niwa--data-buffer)) niwa--data-buffer (current-buffer))
        (when (and (string-prefix-p token link) (niwa-workspace-resource-schedules-p session))
          (list (cons link (if jobs " [workspace jobs]" " [wake-ups]"))))))))

(defun niwa-resource-capf--agents (token metadata &optional history)
  "Complete agent resource paths for TOKEN and METADATA.

HISTORY is a session transcript prefix when completing conversations."
  (let ((prefix (or history (plist-get metadata :agent-base))) entries)
    (when (and history (plist-get metadata :turns-p) (string-prefix-p token (concat history "turns/")))
      (push (cons (concat history "turns/") " [history] saved root exchanges") entries))
    (when (and prefix (not history) (string-prefix-p token prefix))
      (push (cons prefix " [agent activity]") entries))
    (dolist (entry (plist-get metadata :agents))
      (let* ((item (plist-get entry :item))
             (path (plist-get item :path))
             (record (plist-get entry :record))
             (ready (or history (and record (niwa-agent-control-result-ready-p record))))
             (address (and prefix path (concat prefix (substring path 1)))))
          (when (and address
                     (if history (plist-get entry :history-p)
                       (not (equal path "/root")))
                     (string-prefix-p token address))
            (push
             (cons address
                   (format " [%s] %s (%s)"
                           (if history "history" "agent")
                           (or (plist-get item :role) "default")
                           (if ready
                               "ready"
                             (or (plist-get item :activity) "not-ready"))))
             entries))))
    (nreverse entries)))

(defun niwa-resource-capf--memory (tail metadata)
  "Complete memory root topics one directory level below TAIL."
  (let ((entries
         (cond
          ((and (plist-get metadata :journal-p)
                (not (equal tail "journal/")) (string-prefix-p tail "journal/"))
           (list '("memory://journal/" . " [journal] temporary workspace evidence")))
          ((string-prefix-p "journal/" tail)
           (niwa-resource-capf--journal (substring tail 8) metadata)))))
    (when (string-empty-p tail)
      (push (cons "memory://" " [memory] ordered index") entries))
    (dolist (entry (plist-get metadata :memory-roots))
      (let* ((root (plist-get entry :root))
             (key (plist-get entry :key))
             (base (concat "memory://" key))
             (prefix (concat key "/"))
             (relative
              (cond
               ((string-prefix-p prefix tail)
                (substring tail (length prefix)))
               ((string-prefix-p tail prefix) "")
               (t nil))))
          (when relative
            (when (string-prefix-p tail prefix)
              (push (cons (concat base "/") (format " [memory] %s" (plist-get root :label))) entries))
            (let ((root-entries
                   (niwa-resource-capf--path-entries
                    'memory (plist-get root :dir) relative metadata base
                    (format "[memory] %s"
                            (or (plist-get root :label) key)))))
              (dolist (entry root-entries)
                (when (string-prefix-p
                       tail (substring (car entry) (length "memory://")))
                  (push entry entries)))))))
    (nreverse entries)))

(defun niwa-resource-capf--journal (tail metadata)
  "Complete published journal filenames matching TAIL from METADATA."
  (let (entries)
    (dolist (entry (plist-get metadata :journal) (nreverse entries))
      (let ((file (niwa-resource-encode-component (plist-get entry :file))))
        (when (string-prefix-p tail file)
          (push (cons (concat "memory://journal/" file) " [journal] dated evidence") entries))))))

(defun niwa-resource-capf--mcp (tail metadata)
  "Complete MCP servers and advertised resource metadata for TAIL."
  (let ((servers (plist-get metadata :mcp-servers))
        entries)
    (if (not (string-match "/" tail))
        (dolist (server servers (nreverse entries))
          (let* ((name (plist-get server :name))
                 (encoded (and (niwa-resource-opaque-component-p name)
                               (niwa-resource-encode-component name)))
                 (address (and encoded (concat "mcp://" encoded))))
            (when (and address (string-prefix-p tail encoded))
              (push
               (cons address
                     (format " [mcp] %s (%s)"
                             name (or (plist-get server :status) "unknown")))
               entries))))
      (let* ((slash (string-match "/" tail))
             (raw-server (substring tail 0 slash))
             (server (niwa-resource-capf--decode raw-server metadata t))
             (info (cl-find-if
                    (lambda (candidate)
                      (equal server (plist-get candidate :name)))
                    servers))
             (resources (and (eq (plist-get info :status) 'connected)
                             (plist-get info :resources)))
             (resource-list (if (vectorp resources)
                                (append resources nil)
                              resources))
             (base (and server (concat "mcp://" (niwa-resource-encode-component server) "/")))
             (resource-tail (substring tail (1+ slash))))
        (dolist (resource resource-list (nreverse entries))
          (let* ((uri (plist-get resource :uri))
                 (encoded-uri (and (niwa-resource-opaque-component-p uri)
                                   (niwa-resource-encode-component uri)))
                 (address (and encoded-uri (concat base encoded-uri))))
            (when (and address
                       (string-prefix-p resource-tail encoded-uri))
              (push
               (cons address
                     (format " [mcp] %s (%s)"
                             (or (plist-get resource :name)
                                 (plist-get resource :description)
                                 "resource")
                             (or (plist-get info :status) "unknown")))
               entries))))))))

(defun niwa-resource-capf--shared (tail metadata)
  "Return `artifact://' item candidates matching TAIL from METADATA."
  (let ((items (plist-get metadata :shared-items)))
    (if-let* ((slash (string-search "/" tail)))
        (when-let* ((id (substring tail 0 slash))
                    (item (cl-find id items :key (lambda (row) (plist-get row :id)) :test #'equal)))
          (cl-loop for part in (append (unless (plist-get item :remote) '("versions/" "discussions/"))
                                       (if (memq (plist-get item :kind) '(whiteboard document))
                                           '("history" "elements/" "images/")
                                         '("files"))
                                       (when (eq (plist-get item :kind) 'whiteboard)
                                         '("view.png" "library/")))
                   for path = (concat id "/" part)
                   when (string-prefix-p tail path) collect (cons (concat "artifact://" path) "")))
      (cl-loop for item in items
               for id = (plist-get item :id)
               when (string-prefix-p tail id)
               collect (cons (concat "artifact://" id)
                             (format " [%s]" (plist-get item :title)))))))

(defun niwa-resource-capf ()
  "Complete canonical resource addresses at point from bounded metadata."
  (let* ((end (point))
         (start (save-excursion
                  (skip-chars-backward "^ \t\n\r")
                  (point)))
         (token (buffer-substring-no-properties start end)))
    (niwa-resource-capf--result start end (niwa-resource-completions token))))

(defun niwa-resource-completions (token &optional workspace)
  "Return address and annotation pairs for TOKEN in this buffer or WORKSPACE."
  (let ((session (niwa-resource-capf--session)) entries)
    (cond
     ((or (string-empty-p token)
          (string-match-p "\\`[[:alpha:]][[:alnum:]-]*\\'" token))
      (dolist (scheme niwa-resource-supported-schemes)
        (let ((address (concat (symbol-name scheme) "://")))
          (when (string-prefix-p token address)
            (push (cons address (format " [%s] resource" scheme)) entries))))
      (nreverse entries))
     ((string-prefix-p "info://" token)
      (niwa-resource-info-completions token))
     ((string-match
       "\\`\\(skill\\|memory\\|mcp\\|artifact\\|niwa\\|workspace\\|sessions\\|tools\\)://\\(.*\\)\\'"
       token)
      (let* ((scheme (intern (match-string 1 token)))
             (tail (match-string 2 token))
             (buffer (or (bound-and-true-p niwa--data-buffer) (current-buffer)))
             (metadata (niwa-resource-completion-metadata
                        (list :session session :workspace workspace :tail tail :buffer buffer) scheme)))
        (pcase scheme
          ('niwa (niwa-resource-capf--niwa token metadata))
          ('workspace
           (cond
            ((string-prefix-p niwa-resource-shared-work-address token)
             (niwa-resource-capf--path-entries
              scheme (plist-get metadata :shared-root)
              (string-remove-prefix niwa-resource-shared-work-address token)
              metadata niwa-resource-shared-work-address))
            ((and workspace (not session) (string-prefix-p token niwa-resource-shared-work-address))
             (list (cons niwa-resource-shared-work-address " [workspace working files]")))
            ((and session (niwa-session-workspace session))
             (let ((root-caller
                    (with-current-buffer buffer
                      (niwa-resource-root-caller-p
                       (list :invocation niwa--agent-invocation :origin (niwa-current-origin))))))
               (cond
                ((string-prefix-p "workspace://requests/" token)
                 (when root-caller
                   (niwa-workspace-resource-request-completions session token)))
                (t
                 (seq-take
                  (seq-filter
                   (lambda (entry) (string-prefix-p token (car entry)))
                   (append '(("workspace://worktrees/" . " [Git worktrees]")
                             ("workspace://work/" . " [workspace working files]")
                             ("workspace://history/" . " [saved workspace conversations]")
                             ("workspace://notes/" . " [marked-code notes]")
                             ("workspace://outbox/" . " [outgoing items and receipts]"))
                           (when root-caller '(("workspace://requests/" . " [private requests]")))
                           (niwa-resource-capf--schedules token session)
                           (mapcar (lambda (link) (cons link " [workspace]"))
                                   (with-current-buffer buffer
                                     (niwa-workspace-inbox-resource-completions session token)))))
                  100)))))))
          ((and 'sessions (guard (and session (string-match "\\`\\([^/]+\\)/history/" tail))))
           (let ((owner (match-string 1 tail)) (end (match-end 0)))
             (when (or (equal owner "current")
                       (equal owner (niwa-resource-encode-component (niwa-session-session-id session))))
               (niwa-resource-capf--agents token metadata
                                           (concat "sessions://" (substring tail 0 end))))))
          ((and 'sessions (guard (and (plist-get metadata :output-prefix)
                                      (string-prefix-p (plist-get metadata :output-prefix) token))))
           (let ((prefix (plist-get metadata :output-prefix)))
             (niwa-resource-capf--path-entries
              'output (cdr (assq 'output (plist-get metadata :roots)))
              (substring token (length prefix)) metadata prefix)))
          ('sessions
           (let ((owner (plist-get metadata :owner))
                 (root (cdr (assq scheme (plist-get metadata :roots)))))
             (if (and (string-match "\\`\\([^/]+\\)/\\(work\\|plans\\)/" tail)
                      (member (match-string 1 tail) (list "current" owner)))
                 (let ((plans (equal (match-string 2 tail) "plans"))
                       (prefix (match-string 0 tail)))
                   (niwa-resource-capf--path-entries
                    (if plans 'plans 'private)
                    (if (and root plans) (file-name-concat root "plans") root)
                    (string-remove-prefix prefix tail) metadata (concat "sessions://" prefix)))
               (seq-take (append (when (and owner (string-prefix-p token "sessions://current"))
                                   '(("sessions://current" . " [this session]")))
                                 (when (and owner (string-match "\\`\\([^/]+\\)/" tail)
                                            (member (match-string 1 tail) (list "current" owner)))
                                   (cl-loop with prefix = (concat "sessions://" (match-string 0 tail))
                                            for part in '("work/" "plans/" "executions/output/")
                                            for link = (concat prefix part)
                                            when (string-prefix-p token link) collect (cons link "")))
                                 (niwa-resource-capf--schedules token session)
                                 (cl-loop for link in (plist-get metadata :session-addresses)
                                          when (string-prefix-p token link)
                                          collect (cons link " [session]"))
                                 (niwa-resource-capf--agents token metadata)) 100))))
          ('tools (seq-filter (lambda (entry) (string-prefix-p token (car entry)))
                              (plist-get metadata :tools)))
          ('skill (niwa-resource-capf--skills tail metadata))
          ('memory (niwa-resource-capf--memory tail metadata))
          ('mcp (niwa-resource-capf--mcp tail metadata))
          ('artifact (niwa-resource-capf--shared tail metadata))))))))

(provide 'niwa-resource-capf)
;;; niwa-resource-capf.el ends here
