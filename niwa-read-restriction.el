;;; niwa-read-restriction.el --- Restricted session read policy -*- lexical-binding: t -*-

;;; Commentary:
;; Defines the host policy and its per-workspace readable roots.

;;; Code:

(require 'auth-source)
(require 'cl-lib)
(require 'niwa-structs)
(require 'niwa-utilities)

(defvar niwa-dispatcher-inbox-directory)
(defvar niwa-memory-dirs)

(defcustom niwa-read-restriction-system-roots
  '("/usr" "/bin" "/sbin" "/lib" "/lib64" "/etc/ld.so.cache"
    "/etc/ssl/certs" "/etc/localtime")
  "Host system and toolchain paths visible to restricted sessions."
  :type '(repeat file)
  :group 'niwa)

(defcustom niwa-read-restriction-workspace-roots nil
  "Owner-approved extra read paths keyed by absolute workspace root.
Each entry is (WORKSPACE ROOT ...).  Host denials take precedence."
  :type '(alist :key-type directory :value-type (repeat file))
  :group 'niwa)

(defcustom niwa-read-restriction-host-denials nil
  "Additional host paths to hide even inside readable roots."
  :type '(repeat file)
  :group 'niwa)

(defun niwa-read-restriction--path (path)
  "Return canonical local absolute PATH, or refuse a malformed path."
  (unless (and (stringp path) (file-name-absolute-p path)
               (not (file-remote-p path)))
    (error "Restricted read policy requires local absolute paths"))
  (directory-file-name (niwa-file-truename (expand-file-name path))))

(defun niwa-read-restriction--under-p (path root)
  "Return non-nil if canonical PATH is ROOT or a descendant."
  (or (equal path root) (string-prefix-p (file-name-as-directory root) path)))

(defun niwa-read-restriction--private-mount-p (path)
  "Return non-nil if PATH would expose a private namespace mount."
  (or (member path '("/" "/tmp"))
      (cl-some (lambda (root) (niwa-read-restriction--under-p path root))
               '("/dev" "/proc" "/sys" "/run"))))

(defun niwa-read-restriction--host-denials ()
  "Return canonical paths denied to every restricted session."
  (let* ((home (expand-file-name "~"))
         (config (or (getenv "XDG_CONFIG_HOME") (file-name-concat home ".config")))
         (state (or (getenv "XDG_STATE_HOME") (file-name-concat home ".local/state")))
         (inbox (bound-and-true-p niwa-dispatcher-inbox-directory)))
    (delete-dups
     (mapcar
      #'niwa-read-restriction--path
      (delq nil
            (append
             (default-value 'niwa-read-restriction-host-denials)
             (list (bound-and-true-p niwa-user-dir) user-emacs-directory
                   (getenv "CODEX_HOME") (getenv "CLAUDE_CONFIG_DIR")
                   (getenv "GIT_CONFIG_GLOBAL") (getenv "GNUPGHOME")
                   inbox (and inbox (file-name-concat
                                     (file-name-directory (directory-file-name inbox))
                                     "dispatcher"))
                   (file-name-concat state "niwa")
                   (file-name-concat config "niwa-gateway")
                   (file-name-concat config "git")
                   (file-name-concat config "gh"))
             (mapcar (lambda (path) (file-name-concat home path))
                     '(".codex" ".claude" ".claude.json" ".ssh" ".gnupg" ".netrc"
                       ".gitconfig" ".git-credentials" ".config/git" ".niwa"
                       ".agents/memory" ".aws" ".azure" ".config/gcloud" ".kube"
                       ".config/niwa-gateway"))
             (cl-remove-if-not #'file-name-absolute-p
                               (and (boundp 'niwa-memory-dirs) (default-value 'niwa-memory-dirs)))
             (file-expand-wildcards (file-name-concat home ".authinfo*") t)
             (cl-loop for entry in auth-sources
                      for source = (if (listp entry) (plist-get entry :source) entry)
                      when (and (stringp source) (file-name-absolute-p source)
                                (not (file-remote-p source)))
                      collect source)))))))

(defun niwa-read-restriction-paths (session)
  "Return canonical readable roots and host denials for restricted SESSION.
The :workspace-state directory is opaque except for explicit :roots below it."
  (let* ((workspace (niwa-session-workspace session))
         (root (and workspace (niwa-workspace-root workspace)))
         (root (niwa-read-restriction--path root))
         (state (file-name-concat root ".niwa"))
         (skills (file-name-concat state "skills"))
         (memory (file-name-concat state "memory"))
         (own (niwa-session-save-path session))
         (extras (cl-loop for (workspace . paths) in
                          (default-value 'niwa-read-restriction-workspace-roots)
                          when (equal root (niwa-read-restriction--path workspace))
                          append (mapcar #'niwa-read-restriction--path paths)))
         (local-memory
          (mapcar (lambda (path) (niwa-read-restriction--path (expand-file-name path root)))
                  (append '(".niwa/memory" ".agents/memory")
                          (cl-remove-if #'file-name-absolute-p
                                        (and (boundp 'niwa-memory-dirs)
                                             (default-value 'niwa-memory-dirs))))))
         (denials (append (niwa-read-restriction--host-denials)
                          (cl-remove-if (lambda (path) (member path extras)) local-memory)))
         roots)
    (when (or (niwa-read-restriction--private-mount-p root)
              (file-symlink-p state)
              (cl-some (lambda (deny) (niwa-read-restriction--under-p root deny)) denials))
      (error "Restricted Bash workspace overlaps denied state"))
    (dolist (path (append (default-value 'niwa-read-restriction-system-roots) extras))
      (let ((canonical (niwa-read-restriction--path path)))
        (when (niwa-read-restriction--private-mount-p canonical)
          (error "Restricted read root overlaps a private mount: %s" path))
        (when (and (file-exists-p canonical)
                   (or (not (niwa-read-restriction--under-p canonical state))
                       (niwa-read-restriction--under-p canonical memory)))
          (push canonical roots))))
    (dolist (path (list skills own))
      (when (and path (not (file-remote-p path)) (file-directory-p path)
                 (equal (directory-file-name path) (niwa-read-restriction--path path)))
        (unless (niwa-read-restriction--private-mount-p (directory-file-name path))
          (push (directory-file-name path) roots))))
    (list :workspace root :workspace-state state :denials denials
          :roots (cl-remove-if
                  (lambda (path)
                    (cl-some (lambda (deny) (niwa-read-restriction--under-p path deny)) denials))
                  (delete-dups (cons root roots))))))

(defun niwa-read-restriction--clear (session approval-source)
  "Clear SESSION's restriction after the owner lift card settles.
APPROVAL-SOURCE comes from the trusted card handler, never tool input."
  (unless (and (eq approval-source 'owner-card)
               (niwa-session-source-text-p session)
               (not (niwa-session-source-text-unattended-p session))
               (not (niwa-session-audit-session session)))
    (error "Only the owner lift card can clear an interactive read restriction"))
  (setf (niwa-session-source-text-p session) nil))

(provide 'niwa-read-restriction)
;;; niwa-read-restriction.el ends here
