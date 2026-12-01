;;; niwa-propose-checkout.el --- Private checkout for restricted runs -*- lexical-binding: t -*-

;;; Commentary:
;; Own the checkout and its host-only launch context.  Never execute host
;; Git commands in a checkout after a restricted session has used it.

;;; Code:

(require 'niwa-structs)
(require 'niwa-utilities)

;; `niwa-propose-publisher'
(autoload 'niwa-propose-publication-unresolved-p "niwa-propose-publisher")

(defun niwa-propose-checkout--git (directory &rest args)
  "Run host Git with ARGS in DIRECTORY and return its stdout."
  (let ((default-directory (file-name-as-directory directory)))
    (with-temp-buffer
      (unless (equal 0 (apply #'call-process "timeout" nil (list t nil) nil "30s" "git" args))
        (error "Could not prepare private checkout: Git %s failed" (car args)))
      (string-trim-right (buffer-string)))))

(defun niwa-propose-checkout--directory (workspace thread session-id assignment)
  "Return the host directory for WORKSPACE, THREAD and ASSIGNMENT or SESSION-ID."
  (let ((root (directory-file-name (file-truename workspace))))
    (file-name-concat root ".niwa/propose-checkouts"
                    (secure-hash 'sha256 (prin1-to-string
                                          (if assignment (list 'assignment root assignment thread)
                                            (list 'session root session-id)))))))

(defun niwa-propose-checkout--read (directory)
  "Read the host launch context at DIRECTORY, or return nil if absent."
  (let ((path (file-name-concat directory "source.eld")))
    (when (file-exists-p path)
      (with-temp-buffer
        (insert-file-contents path)
        (read (current-buffer))))))

(defun niwa-propose-checkout--canonical-directory-p (directory)
  "Return non-nil if DIRECTORY exists without a symlink component."
  (and (file-directory-p directory) (equal directory (file-truename directory))))

(defun niwa-propose-checkout-alternates (source)
  "Return the host file and checkout mount point for SOURCE's alternates."
  (let* ((checkout (plist-get source :checkout))
         (host (file-name-concat (file-name-directory checkout) "alternates"))
         (target (file-name-concat checkout ".git/objects/info/alternates")))
    (unless (and (file-regular-p host) (equal host (file-truename host))
                 (file-regular-p target) (equal target (file-truename target)))
      (error "Private checkout's Git alternates moved"))
    (list host target)))

(defun niwa-propose-checkout-prepare (workspace thread session-id &optional assignment target-start)
  "Fetch THREAD into WORKSPACE and prepare a private checkout for SESSION-ID.
With ASSIGNMENT, reuse the checkout for (ASSIGNMENT, THREAD), keeping its
original :start for computing the agent's change.  :source-head is the
freshly fetched head.  With TARGET-START, use the default branch after a
verified source PR merge.  Return trusted metadata including :checkout."
  (let ((case-fold-search nil))
    (unless (and (not (file-remote-p workspace))
                 (string-match
                  "\\`github:\\([A-Za-z0-9-]+/[A-Za-z0-9_.-]+\\)/\\(pull\\|issues\\)/\\([1-9][0-9]*\\)\\'"
                  thread))
      (error "Private checkout requires a local workspace and a GitHub thread")))
  (let* ((repository (match-string 1 thread))
         (source-pr (and (equal (match-string 2 thread) "pull")
                         (string-to-number (match-string 3 thread))))
         (workspace (directory-file-name (file-truename workspace)))
         (directory (niwa-propose-checkout--directory workspace thread session-id assignment))
         (checkout (file-name-concat directory "checkout"))
         (git-ref (concat "refs/niwa/checkouts/" (file-name-nondirectory directory)))
         (process-environment (cons "GIT_TERMINAL_PROMPT=0"
                                    (seq-remove (lambda (item) (string-prefix-p "GIT_" item))
                                                process-environment)))
         (objects (file-truename (niwa-propose-checkout--git
                                  workspace "rev-parse" "--path-format=absolute" "--git-path" "objects")))
         source head)
    (when (or (string-match-p "[\n\r]" objects) (string-match-p "/\\.niwa/" objects))
      (error "Private checkout cannot borrow this workspace's Git objects"))
    (unless (equal directory (file-truename directory))
      (error "Private checkout store must not be a symlink"))
    (make-directory directory t)
    (setq source (niwa-propose-checkout--read directory))
    (when (and source (not (and (niwa-propose-checkout--canonical-directory-p checkout)
                               (equal objects (plist-get source :objects)))))
      (error "Existing private checkout or its object store moved"))
    (when source (niwa-propose-checkout-alternates source))
    (niwa-propose-checkout--git
     workspace "fetch" "--no-tags" "--no-recurse-submodules" "--no-auto-maintenance"
     "--no-write-fetch-head" "--refmap=" (format "https://github.com/%s.git" repository)
     (format "+%s:%s/source" (if (and source-pr (not target-start)) (format "refs/pull/%d/head" source-pr) "HEAD") git-ref))
    (setq head (niwa-propose-checkout--git workspace "rev-parse" (concat git-ref "/source^{commit}")))
    (unless source
      (when (or (file-exists-p checkout) (file-symlink-p checkout))
        (error "Private checkout exists without its launch metadata"))
      (unwind-protect
          (let ((process-environment (append '("GIT_CONFIG_NOSYSTEM=1" "GIT_CONFIG_GLOBAL=/dev/null")
                                             process-environment)))
            (make-directory checkout)
            (niwa-propose-checkout--git checkout "init" "--template=")
            (niwa-propose-checkout--git checkout "config" "user.name" "Niwa Draft")
            (niwa-propose-checkout--git checkout "config" "user.email" "niwa-draft@example.invalid")
            (let ((info (file-name-concat checkout ".git/objects/info")))
              (make-directory info t)
              (niwa--write-file-atomically (file-name-concat directory "alternates") (concat objects "\n"))
              (niwa--write-file-atomically (file-name-concat info "alternates") (concat objects "\n")))
            (niwa-propose-checkout--git checkout "checkout" "--detach" head)
            (niwa-propose-checkout--git workspace "update-ref" (concat git-ref "/start") head)
            (setq source (list :checkout checkout :objects objects :repository repository
                               :start head :source-pr source-pr :thread thread :assignment assignment)))
        (unless source (when (file-directory-p checkout) (delete-directory checkout t)))))
    (setq source (plist-put (plist-put source :source-head head) :session-id session-id))
    (niwa--write-file-atomically (file-name-concat directory "source.eld") (prin1-to-string source))
    source))

(defun niwa-propose-checkout-session-source (session)
  "Return the host launch context for SESSION's own private checkout, if any."
  (when-let* ((workspace (niwa-session-workspace session))
              (root (niwa-workspace-root workspace))
              (workdir (niwa-session-working-directory session))
              ((not (or (file-remote-p root) (file-remote-p workdir))))
              (checkout (directory-file-name workdir))
              (directory (directory-file-name (file-name-directory checkout)))
              (store (file-name-concat (file-truename root) ".niwa/propose-checkouts"))
              ((equal (file-name-directory directory) (file-name-as-directory store)))
              ((niwa-propose-checkout--canonical-directory-p checkout))
              (source (niwa-propose-checkout--read directory))
              ((equal checkout (plist-get source :checkout)))
              ((equal (niwa-session-session-id session) (plist-get source :session-id))))
    source))

(defun niwa-propose-checkout-retire (workspace thread session-id &optional assignment)
  "Retire the private checkout for WORKSPACE, THREAD and ASSIGNMENT or SESSION-ID.
Call only after the owning session or record no longer needs it."
  (unless (file-remote-p workspace)
    (let* ((root (directory-file-name (file-truename workspace)))
           (directory (niwa-propose-checkout--directory root thread session-id assignment))
           (ref (concat "refs/niwa/checkouts/" (file-name-nondirectory directory)))
           (process-environment (seq-remove (lambda (item) (string-prefix-p "GIT_" item))
                                           process-environment)))
      (when (niwa-propose-checkout--canonical-directory-p directory)
        (delete-directory directory t)
        (dolist (name '("/start" "/source"))
          (niwa-propose-checkout--git root "update-ref" "-d" (concat ref name)))))))

(defun niwa-propose-checkout-retire-owner (root session-id)
  "Retire ROOT's deleted owner SESSION-ID unless publication is unresolved."
  (when (and (not (file-remote-p root))
             (file-directory-p (niwa-propose-checkout--directory root nil session-id nil))
             (not (niwa-propose-publication-unresolved-p (list 'session root session-id))))
    (niwa-propose-checkout-retire root nil session-id)))

(provide 'niwa-propose-checkout)
;;; niwa-propose-checkout.el ends here
