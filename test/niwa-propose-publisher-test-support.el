;;; niwa-propose-publisher-test-support.el --- Loopback forge fixture -*- lexical-binding: t -*-

;;; Commentary:
;; Local Git repositories and a loopback GitHub for proposal tests.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'niwa-propose-checks)
(require 'niwa-propose-checkout)
(require 'niwa-propose-publisher)

(defconst niwa-propose-publisher-test--forge
  (expand-file-name "fixtures/propose-forge.py" (file-name-directory load-file-name)))

(defun niwa-propose-publisher-test--git (directory &rest args)
  "Run Git in DIRECTORY with ARGS and return stdout."
  (let ((default-directory (file-name-as-directory directory)))
    (with-temp-buffer
      (should (zerop (apply #'call-process "git" nil t nil args)))
      (string-trim (buffer-string)))))

(defun niwa-propose-publisher-test--write (path contents)
  "Write fixture CONTENTS to PATH."
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region contents nil path nil 'silent)))

(defun niwa-propose-publisher-test--read (path)
  "Return the fixture text at PATH."
  (with-temp-buffer
    (insert-file-contents path)
    (buffer-string)))

(defun niwa-propose-publisher-test--commit (repo message file contents)
  "Commit FILE containing CONTENTS to REPO with MESSAGE."
  (niwa-propose-publisher-test--write (file-name-concat repo file) contents)
  (niwa-propose-publisher-test--git repo "add" "--" file)
  (niwa-propose-publisher-test--git repo "-c" "user.email=fixture@example.org" "-c" "user.name=Fixture"
                                    "commit" "-m" message)
  (niwa-propose-publisher-test--git repo "rev-parse" "HEAD"))

(defun niwa-propose-publisher-test--private (input thread upstream &optional assignment)
  "Set up INPUT's private checkout from THREAD and local UPSTREAM.
With ASSIGNMENT, use it for the assignment key instead of a session key."
  (let* ((key (plist-get input :key))
         (workspace (nth 1 key))
         (id (nth 2 key)))
    (niwa-propose-publisher-test--git
     workspace "config" (format "url.%s.insteadOf" upstream) "https://github.com/owner/project.git")
    (let ((source (niwa-propose-checkout-prepare workspace thread id assignment)))
      (append (list :key (if assignment (list 'assignment workspace assignment thread) key)
                    :checkout (plist-get source :checkout) :start (plist-get source :start)
                    :source-change-request (plist-get source :source-pr) :thread thread)
              input))))

(defmacro niwa-propose-publisher-test--with-forge (&rest body)
  "Run BODY with a fixture forge, bound to ROOT, CHECKOUT, FORK and INPUT."
  (declare (indent 0) (debug t))
  `(let* ((root (make-temp-file "niwa-propose-" t))
          (checkout (file-name-concat root "checkout"))
          (fork (file-name-concat root "fork"))
          (upstream (file-name-concat root "upstream"))
          (state (file-name-concat root "forge.json"))
          (auth-file (file-name-concat root "authinfo"))
          (capture (generate-new-buffer " *niwa-proposal-test-forge*"))
          (process-environment (copy-sequence process-environment))
          (auth-sources (list auth-file))
          (niwa-forge-instances '(("github" :agent-login "agent" :owner-credential (:user "owner"))))
          (niwa-propose-author-name "An Owner")
          (niwa-propose-author-email "owner@example.org")
          (niwa-propose-workspace-repositories (list (cons checkout '("github" . "owner/project"))))
          (url-proxy-services '(("no_proxy" . ".*")))
          (input (list :key (list 'session checkout "abc") :repository "owner/project"
                       :checkout checkout :title "Reviewed title" :body "Reviewed body"))
          (retrieve (symbol-function 'url-retrieve-synchronously))
          server endpoint)
     (unwind-protect
         (progn
           (setenv "XDG_STATE_HOME" (file-name-concat root "state"))
           (setenv "GIT_CONFIG_GLOBAL" null-device)
           (setenv "GIT_CONFIG_NOSYSTEM" "1")
           (make-directory checkout)
           (niwa-propose-publisher-test--git checkout "init" "-b" "main")
           (niwa-propose-publisher-test--commit checkout "Upstream" "base" "public\n")
           (niwa-propose-publisher-test--git root "clone" "--bare" checkout upstream)
           (niwa-propose-publisher-test--git root "clone" "--bare" checkout fork)
           (niwa-propose-publisher-test--write state "{}")
           (with-file-modes #o600
             (niwa-propose-publisher-test--write
              auth-file (concat "machine api.github.com port https login agent password ghp_fixture\n"
                                "machine api.github.com port https login owner password github_pat_owner\n")))
           (setq server (make-process :name "niwa-fake-github" :command (list "python3" "-u" niwa-propose-publisher-test--forge root)
                                      :buffer capture :connection-type 'pipe :noquery t :sentinel #'ignore))
           (let ((deadline (+ (float-time) 5)))
             (while (and (process-live-p server) (< (float-time) deadline) (not endpoint))
               (accept-process-output server 0.1)
               (with-current-buffer capture
                 (goto-char (point-min))
                 (when (looking-at "\\([0-9]+\\)\n")
                   (setq endpoint (concat "http://127.0.0.1:" (match-string 1)))))))
           (should endpoint)
           (cl-letf (((symbol-function 'url-retrieve-synchronously)
                      (lambda (url &rest args)
                        (should (string-prefix-p "https://api.github.com/" url))
                        (apply retrieve (concat endpoint (substring url (length "https://api.github.com"))) args)))
                     ((symbol-function 'niwa-propose-publisher--git-url)
                      (lambda (repository)
                        (pcase repository ("agent/project" fork) ("owner/project" upstream)
                               (_ (error "Unexpected Git destination: %s" repository))))))
             ,@body))
       (when (and server (process-live-p server)) (delete-process server))
       (kill-buffer capture)
       (delete-directory root t))))

(provide 'niwa-propose-publisher-test-support)
;;; niwa-propose-publisher-test-support.el ends here
