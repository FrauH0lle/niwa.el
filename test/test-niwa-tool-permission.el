;;; test-niwa-tool-permission.el --- Native path integrity tests -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the retained native write integrity check.

;;; Code:

(require 'niwa-tool-permission)
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(niwa-deftest niwa-tool-permission-step/protected-path
  (:doc "Checks all paths in an aggregate native write")
  (let* ((root (make-temp-file "niwa-native-integrity-" t))
         (ordinary (file-name-concat root "ordinary"))
         (protected (file-name-concat root "protected"))
         (niwa-protected-paths (list (cons protected 'read-only)))
         (niwa-hooks-enabled nil)
         (paths (list ordinary protected))
         (tool (niwa-tool--create :name "apply-patch"
                                  :get-paths (lambda (_) paths)))
         (context (list :tool tool))
         passed failure)
    (unwind-protect
        (progn
          (niwa-tool-permission-step context (lambda (_) (setq passed t))
                                     (lambda (reason &rest _) (setq failure reason)))
          (should-not passed)
          (should (string-match-p "Protected state" failure))
          (setq paths (list ordinary) failure nil)
          (niwa-tool-permission-step context (lambda (_) (setq passed t))
                                     (lambda (reason &rest _) (setq failure reason)))
          (should passed)
          (should-not failure))
      (delete-directory root t))))

(provide 'test-niwa-tool-permission)
;;; test-niwa-tool-permission.el ends here
