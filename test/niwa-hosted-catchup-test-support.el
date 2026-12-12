;;; niwa-hosted-catchup-test-support.el --- Read-only follower fixture -*- lexical-binding: t -*-

;;; Commentary:
;; One follower scenario over a local-shell or loopback-SSH TRAMP target,
;; shared by two test files.  Run the opt-in SSH file in a fresh Emacs:
;; following both targets in one process interferes with lease discovery.

;;; Code:

(require 'tramp-sh)
(require 'niwa-chat)
(require 'niwa-session-control-transfer)
(require 'niwa-session-durability)
(require 'niwa-session-publication)
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))

(defun niwa-catchup-test--ssh-prefix ()
  "Return the SSH prefix of the opt-in loopback fixture, else skip.
Uses the repository's NIWA_TEST_SSH_ROOT/NIWA_TEST_SSH_CONFIG contract."
  (let ((root (or (getenv "NIWA_TEST_SSH_ROOT") (ert-skip "NIWA_TEST_SSH_ROOT is not set"))))
    (unless (getenv "NIWA_TEST_SSH_CONFIG") (ert-skip "NIWA_TEST_SSH_CONFIG is not set"))
    (substring root 0 (1+ (string-match-p ":[^:]*\\'" root)))))

(defun niwa-catchup-test--follow (ssh-prefix)
  "Follow an owner's committed head read-only over SSH-PREFIX or the mock method."
  (let* ((host "catchup-follow-host")
         (local-root (file-name-as-directory (make-temp-file "niwa-catchup-follow-" t)))
         (owner-id (make-string 64 ?a))
         (follower-id (make-string 64 ?b))
         (tramp-histfile-override t)
         (tramp-persistency-file-name nil)
         (tramp-use-connection-share t)
         (tramp-ssh-controlmaster-options
          (format "-F %s -o ControlMaster=auto -o ControlPath=%s -o ControlPersist=no"
                  (or (getenv "NIWA_TEST_SSH_CONFIG") "/dev/null")
                  (file-name-concat local-root "ssh.%%C")))
         (niwa-test--write-roots (append (list local-root (concat ssh-prefix local-root))
                                         niwa-test--write-roots))
         (timers (lambda () (mapcar #'timer--function timer-list)))
         restored)
    (unwind-protect
        (funcall
         (if ssh-prefix (lambda (f) (funcall f))
           (lambda (f) (niwa-test--with-local-shell-tramp (list host) (funcall f))))
         (lambda ()
          (cl-destructuring-bind (workspace owner session-dir segment)
              (test-niwa-session-persistence--make-remote-restore-fixture
               host local-root "* Chat\nbefore\n" ssh-prefix)
            (let ((niwa-session-durability--disclosed-targets (make-hash-table :test #'equal))
                  holder t0 t1 t1b t2)
              (puthash (niwa-execution-target-identity (niwa-session-execution-target owner))
                       t niwa-session-durability--disclosed-targets)
              (let ((niwa-session-durability--client-id owner-id))
                (should (niwa-session-durability-lease-acquire session-dir "*owner*" owner))
                (when-let* ((timer (niwa-session-lease-renewal-timer owner)))
                  (cancel-timer timer)
                  (setf (niwa-session-lease-renewal-timer owner) nil)))
              (setq holder (niwa-session-durability-lease-head
                            (niwa-session-durability--lease-path session-dir)))
              (let ((niwa-session-durability--client-id follower-id))
                (setq t0 (funcall timers))
                (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore))
                  (niwa-test--with-captured-messages nil
                    (setq restored (niwa-session-persistence-restore
                                    session-dir nil nil workspace))))
                ;; Restore's own timers, apart from following's.
                (setq t1 (funcall timers))
                (with-current-buffer restored
                  (should niwa-session--read-only-mode)
                  (should-not (niwa-session-durability-lease-owned-p niwa--session))
                  (should-not (niwa-session-lease-renewal-timer niwa--session))
                  (let ((niwa-session-durability--client-id owner-id))
                    (niwa-session-publication-publish
                     owner
                     (list (list :path segment :content "* Chat\nbefore\nafter\n")
                           (list :path (niwa-session-artifacts-sidecar-path session-dir)
                                 :content (niwa-session-artifacts-printed-value
                                           (niwa-session-artifacts--live-sidecar owner (current-buffer)))
                                 :commit-marker t :replace t))))
                  (setq t1b (funcall timers))
                  ;; The view's follow tick retries; so does this.
                  (niwa-test--await 10 "follow never advanced"
                    (niwa-session-control-transfer--follow-published
                     niwa--session restored t))
                  (setq t2 (funcall timers))
                  (should (string-search "after" (buffer-string)))
                  (should buffer-read-only)
                  ;; Precise refusal: the follower's lease is not renewable.
                  (let ((reason "Portable session lease could not be renewed for publication"))
                    (should (equal (list 'niwa-session-publication-pending reason)
                                   (should-error (niwa-session-publication-publish
                                                  niwa--session
                                                  (list (list :path segment :content "forged\n")))
                                                 :type 'user-error)))
                    (should (equal (list 'user-error reason)
                                   (plist-get (niwa-session-pending-publication niwa--session)
                                              :error))))
                  (let ((head (niwa-session-durability-lease-head
                               (niwa-session-durability--lease-path session-dir))))
                    (should (equal owner-id (plist-get head :client-id)))
                    (should (= (plist-get holder :generation) (plist-get head :generation)))))
                ;; Restore may add view timers; neither it nor following renews a lease.
                (should-not (cl-some (lambda (f) (string-match-p "lease" (format "%S" f)))
                                     (append (cl-set-difference t1 t0) (cl-set-difference t2 t1b))))
                (should-not (string-search "forged" (with-temp-buffer
                                                      (insert-file-contents segment)
                                                      (buffer-string))))
                (let ((follower (buffer-local-value 'niwa--session restored)))
                  ;; A refused publish still stages recovery and blocks closing the follower.
                  (should (niwa-session-pending-publication follower))
                  (niwa-session-publication-clear-transient follower)
                  (test-niwa-session-persistence--release-and-kill restored follower)
                  (should-not (buffer-live-p restored)))
                (setq restored nil))
              (let ((niwa-session-durability--client-id owner-id))
                (niwa-session-durability-lease-release session-dir owner))
              (niwa-session-durability--cancel-renewal owner)))))
      (when ssh-prefix (tramp-cleanup-connection (tramp-dissect-file-name ssh-prefix)))
      (when (file-directory-p local-root) (delete-directory local-root t))
      (niwa-workspace-clear-registry))))

(provide 'niwa-hosted-catchup-test-support)
;;; niwa-hosted-catchup-test-support.el ends here
