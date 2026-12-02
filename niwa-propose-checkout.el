;;; niwa-propose-checkout.el --- Private checkout for restricted runs -*- lexical-binding: t -*-

;;; Commentary:
;; Own the checkout and its host-only launch context.  Never execute host
;; Git commands in a checkout after a restricted session has used it.

;;; Code:

(require 'niwa-forge)
(require 'niwa-structs)
(require 'niwa-utilities)

;; `niwa-propose-publisher'
(autoload 'niwa-propose-publication-unresolved-p "niwa-propose-publisher")
(autoload 'niwa-propose-fetch-source-ref "niwa-propose-publisher")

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
    (when (or (file-exists-p path) (file-symlink-p path))
      (unless (and (file-regular-p path) (equal path (file-truename path)))
        (error "Private checkout launch metadata is not a direct file"))
      (with-temp-buffer
        (insert-file-contents path)
        (read (current-buffer))))))

(defun niwa-propose-checkout--canonical-directory-p (directory)
  "Return non-nil if DIRECTORY exists without a symlink component."
  (and (file-directory-p directory) (equal directory (file-truename directory))))

(defun niwa-propose-checkout-recorded-source (key checkout)
  "Return the host launch context binding work KEY to CHECKOUT, or nil.
KEY is (assignment ROOT ID THREAD) or (session ROOT ID)."
  (pcase-let* ((`(,kind ,root ,id . ,rest) key)
               (assignment (and (eq kind 'assignment) id))
               (thread (car rest)))
    (when (and (stringp root) (stringp id) (stringp checkout) (not (file-remote-p root))
               (pcase kind
                 ('assignment (and (stringp thread) (null (cdr rest))))
                 ('session (null rest))))
      (let* ((directory (niwa-propose-checkout--directory root thread id assignment))
             (expected (file-name-concat directory "checkout")))
        (when (and (equal expected (directory-file-name checkout))
                   (niwa-propose-checkout--canonical-directory-p expected))
          (let ((source (niwa-propose-checkout--read directory)))
            (when (and (equal expected (plist-get source :checkout))
                       (equal assignment (plist-get source :assignment))
                       (if assignment (equal thread (plist-get source :thread))
                         (equal id (plist-get source :session-id)))
                       (stringp (plist-get source :objects))
                       (stringp (plist-get source :start))
                       (plist-get source :git-identity)
                       (equal (plist-get source :start-ref)
                              (concat "refs/niwa/checkouts/" (file-name-nondirectory directory) "/start")))
              source)))))))

(defun niwa-propose-checkout-alternates (source)
  "Return the host file and checkout mount point for SOURCE's alternates."
  (let* ((checkout (plist-get source :checkout))
         (host (file-name-concat (file-name-directory checkout) "alternates"))
         (target (file-name-concat checkout ".git/objects/info/alternates")))
    (unless (and (file-regular-p host) (equal host (file-truename host))
                 (file-regular-p target) (equal target (file-truename target)))
      (error "Private checkout's Git alternates moved"))
    (list host target)))

(defun niwa-propose-checkout-prepare (workspace thread session-id &optional assignment target-start binding)
  "Fetch THREAD into WORKSPACE and prepare a private checkout for SESSION-ID.
With ASSIGNMENT, reuse the checkout for (ASSIGNMENT, THREAD), keeping its
original :start for computing the agent's change.  :source-head is the
freshly fetched head.  With TARGET-START, use the default branch after a
verified source change request merge.  BINDING identifies the approved forge.
Return trusted metadata including :checkout."
  (let* ((niwa-forge-binding (or binding niwa-forge-github-binding))
         (_ (unless (equal niwa-forge-binding (niwa-forge-instance-binding (car niwa-forge-binding)))
              (error "The approved forge instance changed")))
         (kind (niwa-forge-bound-kind))
         (_ (when (eq kind 'gitlab) (require 'niwa-forge-gitlab)))
         (parts (and (not (file-remote-p workspace)) (niwa-forge-thread-parts kind thread)))
         (repository (car parts))
         (source-pr (and (eq (nth 1 parts) 'change-request) (string-to-number (nth 2 parts))))
         (_ (unless parts (error "Private checkout requires a local workspace and a configured forge thread")))
         (workspace (directory-file-name (file-truename workspace)))
         (directory (niwa-propose-checkout--directory workspace thread session-id assignment))
         (stage (concat directory ".stage"))
         (checkout (file-name-concat directory "checkout"))
         (git-ref (concat "refs/niwa/checkouts/" (file-name-nondirectory directory)))
         (start-ref (concat git-ref "/start"))
         (process-environment (cons "GIT_TERMINAL_PROMPT=0"
                                    (seq-remove (lambda (item) (string-prefix-p "GIT_" item))
                                                process-environment)))
         (objects (file-truename (niwa-propose-checkout--git
                                  workspace "rev-parse" "--path-format=absolute" "--git-path" "objects")))
         source head)
    (when (or (string-match-p "[\n\r]" objects) (string-match-p "/\\.niwa/" objects))
      (error "Private checkout cannot borrow this workspace's Git objects"))
    (unless (and (equal directory (file-truename directory))
                 (equal stage (file-truename stage)))
      (error "Private checkout store must not be a symlink"))
    (setq source (niwa-propose-checkout--read directory))
    (when (and (not source) (file-exists-p directory))
      (error "Private checkout exists without its launch metadata"))
    (when (and source (not (and (niwa-propose-checkout--canonical-directory-p checkout)
                               (equal objects (plist-get source :objects)))))
      (error "Existing private checkout or its object store moved"))
    (when source
      (unless (equal (or (plist-get source :binding) niwa-forge-github-binding) niwa-forge-binding)
        (error "The existing private checkout belongs to another forge endpoint"))
      (niwa-propose-checkout-alternates source))
    (let ((ref (niwa-forge-source-ref kind source-pr target-start)))
      (if (eq kind 'gitlab)
          (let ((bare (make-temp-file "niwa-gitlab-checkout-" t)))
            (unwind-protect
                (progn
                  (niwa-propose-checkout--git bare "init" "--bare" "--template=")
                  (let ((result (catch 'niwa-propose-stopped
                                  (niwa-propose-fetch-source-ref bare niwa-forge-binding repository ref))))
                    (when (plistp result) (error "%s" (plist-get result :message))))
                  (niwa-propose-checkout--git
                   workspace "-c" "protocol.file.allow=always" "fetch" "--no-tags" "--no-recurse-submodules"
                   "--no-auto-maintenance" "--no-write-fetch-head" "--refmap=" bare
                   (concat "+refs/niwa/imported-gitlab:" git-ref "/source")))
              (delete-directory bare t)))
        (niwa-propose-checkout--git
         workspace "fetch" "--no-tags" "--no-recurse-submodules" "--no-auto-maintenance"
         "--no-write-fetch-head" "--refmap=" (niwa-forge-git-url kind repository)
         (format "+%s:%s/source" ref git-ref))))
    (setq head (niwa-propose-checkout--git workspace "rev-parse" (concat git-ref "/source^{commit}")))
    (if source
        (progn
          (setq source (plist-put (plist-put source :source-head head) :session-id session-id))
          (niwa--write-file-atomically (file-name-concat directory "source.eld")
                                       (prin1-to-string source) nil #o600))
      ;; A crash leaves at most a disposable staging directory and the keyed refs.
      (when (file-directory-p stage) (delete-directory stage t))
      (let ((staged (file-name-concat stage "checkout"))
            (process-environment (append '("GIT_CONFIG_NOSYSTEM=1" "GIT_CONFIG_GLOBAL=/dev/null")
                                         process-environment)))
        (with-file-modes #o700 (make-directory staged t))
        (niwa-propose-checkout--git staged "init" "--template=")
        (niwa-propose-checkout--git staged "config" "user.name" "Niwa Draft")
        (niwa-propose-checkout--git staged "config" "user.email" "niwa-draft@example.invalid")
        (dolist (path (list (file-name-concat stage "alternates")
                            (file-name-concat staged ".git/objects/info/alternates")))
          (niwa--write-file-atomically path (concat objects "\n") nil #o600))
        (niwa-propose-checkout--git staged "checkout" "--detach" head)
        (niwa-propose-checkout--git workspace "update-ref" start-ref head)
        (setq source (list :checkout checkout :objects objects :repository repository
                           :start head :start-ref start-ref :source-head head :source-pr source-pr
                           :thread thread :assignment assignment :session-id session-id
                           :binding binding
                           :git-identity
                           (mapcar (lambda (path)
                                     (file-attribute-file-identifier
                                      (file-attributes (file-name-concat staged path) 'integer)))
                                   '(".git" ".git/objects"))))
        (niwa--write-file-atomically (file-name-concat stage "source.eld")
                                     (prin1-to-string source) nil #o600)
        (rename-file stage directory)))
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
Call only after the owning session or record no longer needs it.
Retry with the same key if deletion of either files or refs fails."
  (unless (file-remote-p workspace)
    (let* ((root (directory-file-name (file-truename workspace)))
           (directory (niwa-propose-checkout--directory root thread session-id assignment))
           (stage (concat directory ".stage"))
           (store (directory-file-name (file-name-directory directory)))
           (ref (concat "refs/niwa/checkouts/" (file-name-nondirectory directory)))
           (process-environment (seq-remove (lambda (item) (string-prefix-p "GIT_" item))
                                           process-environment)))
      (unless (equal store (file-truename store))
        (error "Private checkout store must not be a symlink"))
      (let ((entries (condition-case nil (directory-files store t nil t) (file-missing nil))))
        (dolist (path (list directory stage))
          (when (member path entries)
            (unless (niwa-propose-checkout--canonical-directory-p path)
              (error "Private checkout directory moved"))
            (delete-directory path t))))
      (dolist (name '("/start" "/source"))
        (niwa-propose-checkout--git root "update-ref" "-d" (concat ref name))))))

(defun niwa-propose-checkout-queue-owner-retirement (root save-path)
  "Keep ROOT's checkout cleanup key before removing session SAVE-PATH."
  (unless (file-remote-p root)
    (let* ((path (directory-file-name save-path))
           (id (file-name-nondirectory path))
           (directory (niwa-propose-checkout--directory root nil id nil)))
      (when (niwa-propose-checkout--canonical-directory-p directory)
        (niwa--write-file-atomically (concat directory ".retire.eld")
                                     (prin1-to-string path) nil #o600)))))

(defun niwa-propose-checkout-retire-owner (root session-id)
  "Retire ROOT's deleted owner SESSION-ID unless publication is unresolved."
  (unless (file-remote-p root)
    (let* ((directory (niwa-propose-checkout--directory root nil session-id nil))
           (marker (concat directory ".retire.eld")))
      (when (and (or (file-exists-p marker) (file-directory-p directory))
                 (not (niwa-propose-publication-unresolved-p (list 'session root session-id))))
        (niwa-propose-checkout-retire root nil session-id)
        (when (file-exists-p marker) (delete-file marker))))))

(defun niwa-propose-checkout-retry-owner-retirements (root)
  "Retry ROOT's queued owner checkout retirements after proving session absence."
  (unless (file-remote-p root)
    (let ((store (file-name-concat (file-truename root) ".niwa/propose-checkouts")))
      (when (niwa-propose-checkout--canonical-directory-p store)
        (dolist (marker (directory-files store t "\\`[0-9a-f]\\{64\\}\\.retire\\.eld\\'" t))
          (condition-case err
              (when (and (file-regular-p marker) (equal marker (file-truename marker)))
                (let* ((path (with-temp-buffer (insert-file-contents marker) (read (current-buffer))))
                       (id (file-name-nondirectory path)))
                  (when (and (file-name-absolute-p path)
                             (equal marker (concat (niwa-propose-checkout--directory root nil id nil) ".retire.eld"))
                             (not (member id (directory-files (file-name-directory path) nil nil t))))
                    (niwa-propose-checkout-retire-owner root id))))
            (error (niwa-diagnostic-message root "Owner checkout cleanup failed: %s"
                                            (error-message-string err)))))))))

(provide 'niwa-propose-checkout)
;;; niwa-propose-checkout.el ends here
