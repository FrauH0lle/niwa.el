;;; test-niwa-hosted-catchup-ssh.el --- Follower over loopback SSH -*- lexical-binding: t -*-

;;; Commentary:
;; Opt-in (NIWA_TEST_SSH_ROOT and NIWA_TEST_SSH_CONFIG, as for the remote
;; acceptance lane): a real SSH read-only follower against an ephemeral
;; loopback sshd.  Skipped otherwise.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'niwa-hosted-catchup-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-hosted-catchup-test-support"))
(niwa-deftest niwa-session-follow/ssh-follower-follows-without-authority (:quiet t)
  (niwa-catchup-test--follow (niwa-catchup-test--ssh-prefix)))

(provide 'test-niwa-hosted-catchup-ssh)
;;; test-niwa-hosted-catchup-ssh.el ends here
