;;; niwa-permission-rules.el -- Permission rule matching -*- lexical-binding: t -*-

;;; Commentary:

;; Owns permission rule configuration, parsing, matching, precedence buckets,
;; protected-path policy, and resource-grant construction.

;;; Code:

(require 'cl-lib)
(require 'niwa-utilities)

;; `niwa-execution-target'
(declare-function niwa-execution-target-expand-path
                  "niwa-execution-target" (target path &optional directory))
(autoload 'niwa-execution-target-expand-path "niwa-execution-target")

;; `niwa-tool-registry'
(declare-function niwa-tool-ensure "niwa-tool-registry" (name))
(declare-function niwa-tool-get
                  "niwa-tool-registry" (name &optional category))
(declare-function niwa-tool-get-domain "niwa-tool-registry" (cl-x) t)
(declare-function niwa-tool-get-name "niwa-tool-registry" (cl-x) t)
(declare-function niwa-tool-get-path "niwa-tool-registry" (cl-x) t)
(declare-function niwa-tool-get-paths "niwa-tool-registry" (cl-x) t)
(declare-function niwa-tool-get-pattern "niwa-tool-registry" (cl-x) t)
(autoload 'niwa-tool-ensure "niwa-tool-registry")
(autoload 'niwa-tool-get "niwa-tool-registry")
(autoload 'niwa-tool-get-domain "niwa-tool-registry")
(autoload 'niwa-tool-get-name "niwa-tool-registry")
(autoload 'niwa-tool-get-path "niwa-tool-registry")
(autoload 'niwa-tool-get-paths "niwa-tool-registry")
(autoload 'niwa-tool-get-pattern "niwa-tool-registry")


;;
;;; Customization

(defcustom niwa-protected-paths
  `(("**/.git/**" . read-only)
    ;; The artifact store's bookkeeping changes through niwa only, so an
    ;; edit cannot bypass item leases, versions and validation.
    ("**/.niwa/artifacts/.state/**" . read-only)
    ;; Schedule records carry future executable prompts.
    ("**/.niwa/schedules/**" . read-only)
    ;; Session sidecars carry resume state.  Derives from
    ;; `niwa-sessions-directory' when niwa loads; its default is relative
    ;; to each workspace root.
    ,@(let ((dir (or (bound-and-true-p niwa-sessions-directory) ".niwa/sessions")))
        (mapcar (lambda (dir)
                  (cons (file-name-concat dir "**" "session.meta.eld") 'read-only))
                (if (file-name-absolute-p dir)
                    (delete-dups (list (expand-file-name dir) (file-truename dir)))
                  (list (concat "**/" (directory-file-name dir))))))
    ;; Niwa's private state includes plugin hook consent.  The top level of
    ;; `.niwa/' holds trust-gated project configuration and stays writable.
    ("**/.niwa/state/**" . read-only)
    ("**/.niwa/leases/**" . read-only)
    ;; User stores that grant authority: an agent edit must not raise its
    ;; own.  They derive from `niwa-user-dir' when niwa loads.
    ;; Remote global permissions live in the target user's ~/.niwa/.
    ,@(mapcan (lambda (dir)
                (mapcar (lambda (name)
                          (cons (file-name-concat dir name) 'read-only))
                        '("trusted-hooks.eld" "plugin-consent.eld"
                          "hooks.el" "hooks.json" "prompts/**")))
              ;; A symlinked user dir also reaches the stores by its
              ;; physical name, which the checker does not map back.
              (delete-dups (list niwa-user-dir (file-truename niwa-user-dir))))
    ,@(mapcan (lambda (dir)
                (list (cons (file-name-concat dir "hooks.el") 'read-only)
                      (cons (file-name-concat dir "hooks.json") 'read-only)))
              ;; Likewise a symlinked ~/.agents.
              (delete-dups (list "~/.agents/" (file-truename "~/.agents/"))))
    ("~/.ssh/**" . inaccessible)
    ("~/.gnupg/**" . inaccessible)
    ("~/.aws/**" . inaccessible)
    ("~/.azure/**" . inaccessible)
    ("~/.config/gcloud/**" . inaccessible)
    ("~/.kube/**" . inaccessible))
  "Protected path globs checked by native write tools."
  :type '(alist :key-type string
                :value-type
                (choice (const inaccessible) (const read-only)))
  :group 'niwa)


;;
;;; allowed-tools parsing

(defun niwa-permission-rules-match-path-p (path pattern &optional target)
  "Check if PATH matches glob PATTERN.

PATTERN supports:
  *   - matches any sequence of characters except /
  **  - matches any sequence of characters including /
  ?   - matches any single character
  ~   - expanded to home directory at pattern start

When TARGET is non-nil, expand a leading `~' from that target's probed
environment.  Absolute patterns remain in the client path domain.
Returns non-nil if PATH matches PATTERN."
  (when (and path pattern)
    (let* ((expanded
            (cond
             ((and target (string-prefix-p "~" pattern))
              (niwa-execution-target-expand-path target pattern))
             ((or (string-prefix-p "~" pattern)
                  (file-name-absolute-p pattern))
              (niwa-expand-file-name pattern))
             (t pattern)))
           (expanded-path (niwa-expand-file-name path))
           (directory-glob-root
            (when (string-suffix-p "/**" expanded)
              (substring expanded 0 -3)))
           (match-pattern (or directory-glob-root expanded))
           (i 0)
           (len (length match-pattern))
           (parts (list "\\`")))
      (while (< i len)
        (let ((ch (aref match-pattern i)))
          (cond
           ;; ** globstar - matches across directories
           ((and (eq ch ?*)
                 (< (1+ i) len)
                 (eq (aref match-pattern (1+ i)) ?*))
            (push ".*" parts)
            (setq i (+ i 2)))
           ;; * - matches within a single directory
           ((eq ch ?*)
            (push "[^/]*" parts)
            (setq i (1+ i)))
           ;; ? - matches single character
           ((eq ch ??)
            (push "." parts)
            (setq i (1+ i)))
           ;; Literal character
           (t
            (push (regexp-quote (char-to-string ch)) parts)
            (setq i (1+ i))))))
      (push (if directory-glob-root "\\(?:/.*\\)?\\'" "\\'") parts)
      (string-match-p (apply #'concat (nreverse parts)) expanded-path))))

(defun niwa-permission-protected-path-policy ()
  "Return validated entries from `niwa-protected-paths'."
  (dolist (entry niwa-protected-paths)
    (unless (and (consp entry)
                 (stringp (car entry))
                 (memq (cdr entry) '(read-only inaccessible)))
      (error "Invalid protected path entry: %S" entry)))
  niwa-protected-paths)

(defun niwa-permission-rules-path-protected-p (path &optional target access)
  "Check if PATH matches any pattern in `niwa-protected-paths'.

TARGET supplies the path domain for target-home patterns.  When ACCESS is
`read', read-only entries permit access; inaccessible entries still protect it.
A quoted `/:' name and, for a local PATH, the canonical file it reaches
through symlinks are checked too: a workspace link into a protected tree
names that tree.
Returns non-nil if the path is protected."
  (when path
    (let* ((expanded (niwa-expand-file-name path))
           (unquoted (if (and (not (file-remote-p expanded))
                              (string-prefix-p "/:" expanded))
                         (niwa-collapse-leading-slashes (substring expanded 2))
                       expanded))
           (spellings
            (delete-dups
             (list expanded unquoted
                   (unless (file-remote-p unquoted)
                     ;; Resolves existing ancestors and keeps a missing tail.
                     (let ((file-name-handler-alist nil))
                       (niwa-file-truename unquoted)))))))
      ;; Protection folds case to fail closed, whatever the caller binds.
      (cl-loop with case-fold-search = t
               for (pattern . mode) in
               (niwa-permission-protected-path-policy)
               thereis
               (and (not (and (eq access 'read) (eq mode 'read-only)))
                    (cl-some (lambda (spelling)
                               (niwa-permission-rules-match-path-p
                                spelling pattern target))
                             spellings))))))

(defun niwa-permission-rules--path-contained-p (path root)
  "Return non-nil when PATH is ROOT or is contained by it."
  (when (and path root)
    (let ((abs-path (niwa-expand-file-name path))
          (abs-root (niwa-expand-file-name root)))
      (or (string= (directory-file-name abs-path)
                   (directory-file-name abs-root))
          (string-prefix-p (file-name-as-directory abs-root)
                           abs-path)))))

(defun niwa-permission-rules-path-in-allowed-roots-p (path roots)
  "Return non-nil when PATH is contained by any root in ROOTS."
  (when path
    (cl-loop for root in roots
             thereis (niwa-permission-rules--path-contained-p path root))))

(defun niwa-permission-rules-path-in-exact-allowed-paths-p (path allowed-paths)
  "Return non-nil when PATH exactly matches one of ALLOWED-PATHS."
  (when path
    (let ((expanded (niwa-expand-file-name path)))
      (cl-loop for allowed in allowed-paths
               thereis (string= expanded (niwa-expand-file-name allowed))))))

(defun niwa-permission-rules-resource-granted-p
    (path access grants &optional recursive)
  "Return non-nil when GRANTS authorize ACCESS to PATH.
RECURSIVE non-nil requests authority over PATH and all descendants,
which only a recursive grant containing PATH provides.  Otherwise an
exact grant on PATH or a recursive grant containing PATH suffices."
  (when (and path (memq access '(read write)))
    (let ((expanded (niwa-expand-file-name path)))
      (cl-loop for grant in grants
               when (proper-list-p grant)
               thereis
               (and (stringp (plist-get grant :path))
                    (if (plist-get grant :recursive)
                        (niwa-permission-rules--path-contained-p
                         expanded (plist-get grant :path))
                      (and (not recursive)
                           (if (plist-get grant :workspace-origin)
                               (string= (directory-file-name expanded)
                                        (directory-file-name
                                         (niwa-expand-file-name (plist-get grant :path))))
                             (string= expanded
                                      (niwa-expand-file-name
                                       (plist-get grant :path))))))
                    (or (eq (plist-get grant :access) 'write)
                        (eq (plist-get grant :access) access)))))))


;;
;;; Decision chain -- bucket-aware

(provide 'niwa-permission-rules)
;;; niwa-permission-rules.el ends here
