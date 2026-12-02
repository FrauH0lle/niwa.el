;;; test-niwa-propose-checkout.el --- Private proposal checkout tests -*- lexical-binding: t -*-

;;; Commentary:
;; Use a real local forge fixture and a real restricted child.

;;; Code:

(require 'ert)
(require 'niwa-execution)
(require 'niwa-propose-checkout)
(require 'niwa-propose-publisher)
(require 'niwa-read-restriction)
(require 'niwa-sandbox)
(require 'niwa-structs)

(require 'helpers
         (file-name-concat (file-name-directory (or buffer-file-name load-file-name)) "helpers"))

(defun niwa-propose-checkout-test--git (directory &rest args)
  "Run Git in DIRECTORY with ARGS and return its output."
  (let ((default-directory (file-name-as-directory directory)))
    (with-temp-buffer
      (should (equal 0 (apply #'call-process "git" nil t nil args)))
      (string-trim (buffer-string)))))

(ert-deftest niwa-propose-checkout/confined-private-git ()
  (let ((probe (niwa-sandbox-read-restriction-probe)))
    (unless (plist-get probe :available) (ert-skip (plist-get probe :reason))))
  (let* ((parent (make-temp-file "niwa-propose-checkout-" t))
         (root (file-name-as-directory (file-name-concat parent "project")))
         (upstream (file-name-as-directory (file-name-concat parent "forge")))
         (thread "github:owner/project/pull/42")
         (workspace (niwa-workspace--create :root root)))
    (unwind-protect
        (progn
          (dolist (directory (list root upstream)) (make-directory directory))
          (niwa-propose-checkout-test--git upstream "init" "-b" "main")
          (with-temp-file (file-name-concat upstream "base.txt") (insert "default\n"))
          (niwa-propose-checkout-test--git upstream "add" "base.txt")
          (niwa-propose-checkout-test--git upstream "-c" "user.name=Fixture" "-c"
                                           "user.email=test@example.invalid" "commit" "-m" "Default")
          (niwa-propose-checkout-test--git root "clone" upstream ".")
          (with-temp-file (file-name-concat upstream "base.txt") (insert "PR head\n"))
          (niwa-propose-checkout-test--git upstream "-c" "user.name=Fixture" "-c"
                                           "user.email=test@example.invalid" "commit" "-am" "PR head")
          (niwa-propose-checkout-test--git upstream "update-ref" "refs/pull/42/head" "HEAD")
          (niwa-propose-checkout-test--git root "config" (concat "url." upstream ".insteadOf")
                                           "https://github.com/owner/project.git")
          (let* ((run (niwa-propose-checkout-prepare root thread "run-a" "assignment-a"))
                 (other (niwa-propose-checkout-prepare root thread "run-b" "assignment-b"))
                 (checkout (plist-get run :checkout))
                 (main-file (file-name-concat root "base.txt"))
                 (other-file (file-name-concat (plist-get other :checkout) "base.txt"))
                 (objects (file-name-concat root ".git/objects"))
                 (session (niwa-session--create :workspace workspace :session-id "run-a"
                                               :working-directory checkout :source-text-p t
                                               :source-text-unattended-p t)))
            (should (equal (niwa-propose-checkout-test--git upstream "rev-parse" "refs/pull/42/head")
                           (plist-get run :start)))
            (should (file-readable-p other-file))
            (let* ((script (concat "grep -Fx 'PR head' base.txt && grep -Fx default \"$1\" && "
                                   "! (echo denied >\"$1\") && ! touch \"$2/denied\" && "
                                   "! (echo denied >\"$3\") && ! cat \"$3\" && "
                                   "! (echo denied >.git/objects/info/alternates) && "
                                   "echo edit >base.txt && git commit -am Private && git log -1 --format=%s"))
                   (result (niwa-execution-run-one-shot
                            :session session :name "proposal-checkout-test" :timeout 10
                            :workdir checkout :writable-roots (list checkout)
                            :command (list "bash" "-c" script "test" main-file objects other-file))))
              (should-not (plist-get result :error))
              (should (eq 'bubblewrap (plist-get (plist-get result :sandbox-facts) :sandbox)))
              (should (equal 0 (plist-get result :exit-code)))
              (should (string-match-p "Private" (plist-get result :output))))
            (should (equal "Private" (niwa-propose-checkout-test--git checkout "log" "-1" "--format=%s")))
            (niwa-propose-checkout-test--git upstream "-c" "user.name=Fixture" "-c"
                                             "user.email=test@example.invalid" "commit" "--allow-empty" "-m" "Updated")
            (niwa-propose-checkout-test--git upstream "update-ref" "refs/pull/42/head" "HEAD")
            (let ((next (niwa-propose-checkout-prepare root thread "run-next" "assignment-a")))
              (should (equal checkout (plist-get next :checkout)))
              (should (equal (plist-get run :start) (plist-get next :start)))
              (should (equal (niwa-propose-checkout-test--git upstream "rev-parse" "HEAD")
                             (plist-get next :source-head)))
              (should-not (plist-get (niwa-read-restriction-paths session) :checkout))
              (setf (niwa-session-session-id session) "run-next")
              (should (equal checkout (plist-get (niwa-read-restriction-paths session) :checkout)))
              (should (equal "Private" (niwa-propose-checkout-test--git checkout "log" "-1" "--format=%s"))))))
      (delete-directory parent t))))

(niwa-deftest niwa-propose-checkout-prepare
  (:doc "Retry before and after the checkout rename, and after partial retirement"
   :quiet t
   :vars (root)
   :before-each (setq root (file-name-as-directory (make-temp-file "niwa-checkout-crash-" t)))
   :after-each (delete-directory root t))
  (let* ((thread "github:owner/project/pull/42") (id "owner")
         (directory (niwa-propose-checkout--directory root thread id nil))
         (checkout (file-name-concat directory "checkout"))
         (session (file-name-concat root "sessions" id))
         (rename (symbol-function 'rename-file))
         (git (symbol-function 'niwa-propose-checkout--git)))
    (niwa-propose-checkout-test--git root "init" "-b" "main")
    (niwa-propose-checkout-test--git root "-c" "user.name=Fixture" "-c"
                                     "user.email=test@example.invalid" "commit" "--allow-empty" "-m" "Base")
    ;; The PR head is ahead of the default branch, so the launch record must name the PR head.
    (niwa-propose-checkout-test--git root "-c" "user.name=Fixture" "-c"
                                     "user.email=test@example.invalid" "commit" "--allow-empty" "-m" "PR head")
    (niwa-propose-checkout-test--git root "update-ref" "refs/pull/42/head" "HEAD")
    (niwa-propose-checkout-test--git root "update-ref" "refs/heads/main" "HEAD~1")
    (niwa-propose-checkout-test--git root "config" (concat "url." root ".insteadOf")
                                     "https://github.com/owner/project.git")
    (dolist (after '(nil t))
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (path target &optional replace)
                   (if (equal target directory)
                       (progn (when after (funcall rename path target replace)) (error "Interrupted"))
                     (funcall rename path target replace)))))
        (should-error (niwa-propose-checkout-prepare root thread id)))
      (should (eq after (file-directory-p directory))))
    (let ((source (niwa-propose-checkout-recorded-source (list 'session root id) checkout)))
      (should (plist-get source :git-identity))
      (should (equal (niwa-propose-checkout-test--git root "rev-parse" "refs/pull/42/head") (plist-get source :start)))
      (should-not (equal (niwa-propose-checkout-test--git root "rev-parse" "main") (plist-get source :start)))
      (should (equal source (niwa-propose-checkout-prepare root thread id))))
    (make-directory session t)
    (niwa-propose-checkout-queue-owner-retirement root session)
    (niwa-propose-checkout-retry-owner-retirements root)
    (should (file-directory-p checkout))
    (delete-directory session)
    ;; A deleted session's checkout stays while its publication journal still has a pending write.
    (let* ((process-environment (cons (concat "XDG_STATE_HOME=" (file-name-concat root "state")) process-environment))
           (key (list 'session root id)))
      (make-directory (niwa-propose-publisher--directory key) t)
      (niwa-propose-publisher--save key nil (list :version 1 :pending (list :step 'push :phase 'sent)))
      (niwa-propose-checkout-retry-owner-retirements root)
      (should (file-directory-p checkout))
      (niwa-propose-publisher--save key (niwa-propose-publisher--journal key) (list :version 1 :pending nil)))
    (cl-letf (((symbol-function 'niwa-propose-publication-unresolved-p) #'ignore)
              ((symbol-function 'niwa-propose-checkout--git)
               (lambda (path &rest args)
                 (if (and (equal (car args) "update-ref") (string-suffix-p "/source" (car (last args))))
                     (error "Interrupted")
                   (apply git path args)))))
      (should-error (niwa-propose-checkout-retire-owner root id)))
    (should-not (file-exists-p directory))
    (should (string-suffix-p "/source" (niwa-propose-checkout-test--git root "for-each-ref" "--format=%(refname)" "refs/niwa")))
    (cl-letf (((symbol-function 'niwa-propose-publication-unresolved-p) #'ignore))
      (niwa-propose-checkout-retry-owner-retirements root))
    (should (equal "" (niwa-propose-checkout-test--git root "for-each-ref" "refs/niwa")))))

(provide 'test-niwa-propose-checkout)
;;; test-niwa-propose-checkout.el ends here
