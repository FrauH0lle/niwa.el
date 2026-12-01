;;; test-niwa-dispatcher-runs-ci.el --- Gateway CI conclusion contract -*- lexical-binding: t -*-

;;; Commentary:
;; Keep the dispatcher's base CI wording aligned with the gateway classifier.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-dispatcher-runs)

(defconst niwa-dispatcher-test--ci-fixture
  (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                    "../gateway/testdata/contract/ci-conclusions-v1.json")
  "Shared gateway fixture mapping final CI conclusions to report colors.")

(niwa-deftest niwa-dispatcher--event-header-line
  (:doc "Render every gateway CI conclusion for a PR behind its base.")
  (let* ((entry (json-parse-string "{\"id\":\"ci-contract\",\"snapshot\":{\"behind\":true}}"))
         (snapshot (gethash "snapshot" entry)))
    (with-temp-buffer
      (insert-file-contents niwa-dispatcher-test--ci-fixture)
      (maphash (lambda (conclusion color)
                 (puthash "merge_base_ci" conclusion snapshot)
                 (ert-info ((format "CI conclusion: %s" conclusion))
                   (should (string-suffix-p
                            (concat "base CI at build time: " color
                                    (when (equal color "red") "; stale: recheck after rebase"))
                            (niwa-dispatcher--event-header-line entry nil)))))
               (json-parse-buffer)))))

(provide 'test-niwa-dispatcher-runs-ci)
;;; test-niwa-dispatcher-runs-ci.el ends here
