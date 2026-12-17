;;; niwa-note-resource.el -- Read-only workspace note documents -*- lexical-binding: t -*-

;;; Commentary:

;; Authorized resource operations project workspace notes, never conversations.
;; Source code is read only when the caller has ordinary read authority for it.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-agents)
(require 'niwa-notes)
(require 'niwa-permission-rules)
(require 'niwa-persistence)

;; `niwa-tools'
(autoload 'niwa-tools-resource-route "niwa-tools")

(defun niwa-note-resource-create-only-p (session)
  "Return non-nil if SESSION's caller may only create notes."
  (or (niwa-plan-read-only-p session)
      (when-let* ((invocation niwa--agent-invocation)
                  (agent (niwa-agent-invocation-agent invocation)))
        (not (niwa-agent--specs-contain-tool-p (niwa-agent--effective-specs agent) "apply-patch")))))

(defvar niwa-note-resource--source-buffers nil
  "Operation-owned temporary source buffers, keyed by file name.")

(defun niwa-note-resource--source-buffer (file)
  "Return FILE's live or operation-owned source buffer, reading it at most once."
  (or (gethash file niwa-note-resource--source-buffers)
      (find-buffer-visiting file)
      (let ((buffer (generate-new-buffer " *note source*")))
        (puthash file buffer niwa-note-resource--source-buffers)
        (with-current-buffer buffer (insert-file-contents file))
        buffer)))

(defun niwa-note-resource--header (entry workspace denied)
  "Return Markdown metadata for ENTRY in WORKSPACE, hiding DENIED paths."
  (let ((properties (plist-get entry :properties)))
    (format "# Note #%s\n\nAddress: workspace://notes/%s\nLocation: %s:%d\nAuthor: %s\nState: %s%s\nTags: %s\n\n%s\n"
            (plist-get properties 'niwa-id)
            (plist-get entry :uuid)
            (cond (denied "(unavailable)")
                  ((plist-get entry :file)
                   (file-relative-name (plist-get entry :file) (niwa-workspace-root workspace)))
                  (t "(unsaved buffer)"))
            (plist-get entry :line)
            (plist-get properties 'niwa-note-author)
            (plist-get properties 'niwa-note-state)
            (if-let* ((reason (plist-get entry :closed-reason)))
                (format " (%s)" reason) "")
            (mapconcat #'symbol-name (plist-get properties 'niwa-note-tags) ", ")
            (or (plist-get properties 'niwa-note-text) ""))))

(defun niwa-note-resource--code (entry)
  "Return current code and line for ENTRY without visiting a source file."
  (let* ((source (plist-get entry :source))
         (read-code
          (lambda ()
            (save-restriction
              (widen)
              (when-let* ((range (if (overlayp source)
                                    (cons (overlay-start source) (overlay-end source))
                                  (when-let* ((anchor (plist-get source :anchor)))
                                    (niwa-note-anchor-resolve
                                     anchor (plist-get source :overlay-start)
                                     (plist-get source :overlay-end)))))
                          ((< (car range) (cdr range))))
                (let* ((text (buffer-substring-no-properties (car range) (cdr range)))
                       (fence (niwa--delimiting-markdown-backticks text)))
                  (list :line (line-number-at-pos (car range))
                        :code (concat fence "\n" text "\n" fence))))))))
    (condition-case nil
        (with-current-buffer (if (overlayp source) (overlay-buffer source)
                               (niwa-note-resource--source-buffer (plist-get entry :file)))
          (funcall read-code))
      (file-error nil))))

(defun niwa-note-resource--source-permitted-p (file session)
  "Return non-nil if SESSION may inspect workspace source FILE."
  (condition-case nil
      (and (not (or (niwa-session-draft session) (niwa-session-note-conversation session)))
           (file-in-directory-p file (niwa-workspace-root (niwa-session-workspace session)))
           (not (niwa-permission-rules-path-protected-p
                 file (niwa-session-execution-target session) 'read)))
    (file-error nil)))

(defun niwa-note-resource--document (entry session &optional sources)
  "Return ENTRY's text and current code for SESSION.
Record disclosed paths and whether they supplied code in SOURCES, if given."
  (let* ((workspace (niwa-session-workspace session))
         (file (plist-get entry :file))
         (denied (and file (not (niwa-note-resource--source-permitted-p file session))))
         (observation
          (cond
           (denied (list :code "Code unavailable: source access restricted."))
           ((not file) (list :code "Code unavailable: no source file."))
           (t (or (and (file-readable-p file) (niwa-note-resource--code entry))
                  (list :code "Code unavailable: source or anchor missing."))))))
    (when (and sources file (not denied))
      (puthash file (if (or (plist-get observation :line) (eq (gethash file sources) 'code))
                        'code 'path) sources))
    (when (plist-get observation :line)
      (setq entry (plist-put (copy-sequence entry) :line (plist-get observation :line))))
    (let ((text (concat (niwa-note-resource--header entry workspace denied) "\n" (plist-get observation :code))))
      (if (or sources (not (plist-get observation :line)) (plist-get entry :closed-reason))
          text
        ;; Only ordinary read can inspect notes, so the same route can read tools://.
        (list :result text :read-hint
              (lambda ()
                (when (and (niwa-tools-resource-route "note-write")
                           (not (niwa-note-resource-create-only-p session)))
                  "Edit text or tags with tools://note-write using this address as note.")))))))

;;;###autoload
(defun niwa-note-resource-execute (operation components session)
  "Execute authorized note OPERATION for COMPONENTS in SESSION's workspace."
  (let ((workspace (niwa-session-workspace session))
        (niwa-note-resource--source-buffers (make-hash-table :test #'equal)))
    (unwind-protect
        (let ((snapshot
               (condition-case nil
                   (niwa-instruction-store-snapshot workspace)
                 ((file-error niwa-session-control-fs-busy niwa-session-control-fs-conflict
                              niwa-session-control-fs-absent)
                  (signal 'niwa-resource-unavailable
                          '("Cannot access the note store; check workspace permissions and retry")))
                 (niwa-instruction-store-unreadable
                  (signal 'niwa-resource-unavailable
                          '("Note store unreadable; ask the user to repair it or restore a backup with M-x niwa-load-instructions"))))))
          (let* ((entries
                  (append
                   (niwa-notes-open workspace snapshot)
                   (mapcar
                    (lambda (closed)
                      (let* ((source (plist-get closed :instruction))
                             (properties (plist-get source :properties)))
                        (list :file (plist-get closed :file) :source source
                              :line (or (car (plist-get source :closed-position)) 1)
                              :uuid (plist-get properties 'niwa-uuid)
                              :properties properties
                              :closed-reason (plist-get source :closed-reason))))
                    (plist-get snapshot :closed-notes))))
                 (selected (and components
                                (cl-find (car components) entries
                                         :key (lambda (entry) (plist-get entry :uuid))
                                         :test #'equal))))
            (when (and components (not selected))
              (signal 'niwa-resource-unavailable
                      '("Note not found; Read workspace://notes/ to discover notes")))
            (cond
             ((memq operation '(glob grep))
              (let ((sources (make-hash-table :test #'equal)))
                (list :resource-search-documents
                      (mapcar (lambda (entry)
                                (cons (plist-get entry :uuid)
                                      (if (eq operation 'glob) ""
                                        (niwa-note-resource--document entry session sources))))
                              (if selected (list selected) entries))
                      :resource-search-visible-p
                      (lambda ()
                        (and (eq workspace (niwa-session-workspace session))
                             (cl-loop for file being the hash-keys of sources using (hash-values kind)
                                      always (and (niwa-note-resource--source-permitted-p file session)
                                                  (or (eq kind 'path) (file-readable-p file)))))))))
             (components (niwa-note-resource--document selected session))
             (t
              (if entries
                  (mapconcat
                   (lambda (entry)
                     (let ((properties (plist-get entry :properties)))
                       (format "workspace://notes/%s\t#%s %s %s%s"
                               (plist-get entry :uuid) (plist-get properties 'niwa-id)
                               (plist-get properties 'niwa-note-author)
                               (plist-get properties 'niwa-note-state)
                               (if-let* ((reason (plist-get entry :closed-reason)))
                                   (format " (%s)" reason) ""))))
                   entries "\n")
                "No notes in this workspace.")))))
      (maphash (lambda (_file buffer) (kill-buffer buffer))
               niwa-note-resource--source-buffers))))

(provide 'niwa-note-resource)
;;; niwa-note-resource.el ends here
