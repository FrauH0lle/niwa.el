;;; test-niwa-forge-contract.el --- Forge broker wire contract -*- lexical-binding: t -*-

;;; Commentary:
;; Read the same forge grant, operation and receipt fixtures as the gateway.

;;; Code:

(require 'ert)
(require 'json)

(defconst niwa-forge-test--fixtures
  (expand-file-name "../gateway/testdata/contract/" (file-name-directory load-file-name)))

(defun niwa-forge-test--read (kind)
  "Parse the gateway's schema-1 forge fixture for KIND."
  (with-temp-buffer
    (insert-file-contents (expand-file-name (format "forge-%s-v1.json" kind)
                                            niwa-forge-test--fixtures))
    (json-parse-buffer :null-object :null)))

(ert-deftest niwa-forge-contract-host-wire-v1 ()
  (let* ((grant (niwa-forge-test--read "grant"))
         (operation (niwa-forge-test--read "operation"))
         (receipt (niwa-forge-test--read "receipt"))
         (scope (gethash "forge" grant)))
    (dolist (document (list grant operation receipt))
      (should (= (gethash "schema" document) 1)))
    (should (equal (gethash "routes" grant) ["forge"]))
    (should (eq (gethash "run_key" grant) :null))
    (should-not (gethash "model" grant))
    (should-not (gethash "limit" grant))
    (should (equal (gethash "operations" scope) (vector (gethash "kind" operation))))
    (dolist (key '("repository" "thread" "branch" "head"))
      (should (equal (gethash key scope) (gethash key operation))))
    (should (= (gethash "pull_request" operation) 42))
    (should (equal (gethash "body" (gethash "approved" operation)) "Approved body\n"))
    (dolist (key '("operation_id" "kind" "repository" "thread"))
      (should (equal (gethash key operation) (gethash key receipt))))
    (should (equal (gethash "outcome" receipt) "done"))
    (should (= (hash-table-count receipt) 6))))

(ert-deftest niwa-forge-contract-host-push-grant-v1 ()
  (let* ((grant (niwa-forge-test--read "push-grant"))
         (scope (gethash "forge" grant)))
    (should (eq 1 (gethash "schema" grant)))
    (should (equal ["forge"] (gethash "routes" grant)))
    (should (equal ["push"] (gethash "operations" scope)))
    (should (equal "niwa/a/assignment/issue-12" (gethash "branch" scope)))
    (should (equal "fedcba9876543210fedcba9876543210fedcba98" (gethash "lease" scope)))
    (should (equal "0123456789abcdef0123456789abcdef01234567" (gethash "head" scope)))))

(provide 'test-niwa-forge-contract)
;;; test-niwa-forge-contract.el ends here
