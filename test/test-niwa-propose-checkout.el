;;; test-niwa-propose-checkout.el --- Private proposal checkout tests -*- lexical-binding: t -*-

;;; Commentary:
;; Use a real local forge fixture and a real restricted child.

;;; Code:

(require 'ert)
(require 'niwa-execution)
(require 'niwa-propose-checkout)
(require 'niwa-read-restriction)
(require 'niwa-sandbox)
(require 'niwa-structs)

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

(provide 'test-niwa-propose-checkout)
;;; test-niwa-propose-checkout.el ends here
