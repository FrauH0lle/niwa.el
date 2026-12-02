;;; test-niwa-forge.el --- Forge methods contract tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the GitHub thread and link contracts without network access.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-forge)
(require 'niwa-notice-actions)

(niwa-deftest niwa-forge-thread-parts ()
  ,test
  (test)
  :doc "Parses stored threads without accepting a different repository or source."
  (progn
    (should (equal '("owner/repo" change-request "42")
                   (niwa-forge-thread-parts 'github "github:owner/repo/pull/42")))
    (should (equal '("Owner/Repo" issue "7")
                   (niwa-forge-thread-parts 'github "github:Owner/Repo/issues/7" "owner/repo")))
    (should-not (niwa-forge-thread-parts 'github "github:owner/elsewhere/pull/42" "owner/repo"))
    (should-not (niwa-forge-thread-parts 'github "other:owner/repo/pull/42" "owner/repo"))))

(niwa-deftest niwa-notice-cause-change-request-url ()
  ,test
  (test)
  :doc "Recognises a saved publication without allowing path escapes or another host."
  (let ((url "https://github.com/owner/repo/pull/42"))
    (should (equal url (niwa-notice-cause-change-request-url (list :action (list :change-request-url url)))))
    (dolist (url '("https://elsewhere.invalid/owner/repo/pull/42"
                   "https://github.com/owner/../pull/42"))
      (should-not (niwa-notice-cause-change-request-url (list :action (list :change-request-url url)))))))

(provide 'test-niwa-forge)
;;; test-niwa-forge.el ends here
