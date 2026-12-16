;;; test-niwa-session-output.el --- Local retained output proofs -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the local view worker via ordinary Read and Grep.

;;; Code:

(require 'niwa-execution-spool-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-spool-test-support"))
(require 'niwa-session-artifacts)
(require 'niwa-session-output)

(defun test-niwa-session-output--proof (compressed)
  "Check static migrated execution evidence with COMPRESSED storage or raw text."
  (let* ((root (make-temp-file "niwa-proof-" t))
         (session (niwa-session--create :session-id "owner" :save-path root))
         (base (niwa-resource-output-prefix session))
         (handle "executions/build.log")
         (path (file-name-concat root "tool-results" (if compressed (concat handle ".gz") handle)))
         (link (concat base handle)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory path) t)
          (if (not compressed) (with-temp-file path (insert "first\nneedle\nlast\n"))
            ;; More than one worker chunk remains after the requested prefix.
            (should (zerop (call-process "python3" nil nil nil "-c"
                                         (concat "import gzip,sys; gzip.open(sys.argv[1],'wb',compresslevel=0)"
                                                 ".write(b'first\\nneedle\\n'+b'last\\n'*30000)") path))))
          (let ((digest (secure-hash 'sha256 (niwa-session-artifacts-read-file-raw path))))
            (dolist (case '(valid checksum representation))
              (setf (niwa-session-output-bindings session)
                    (list (list :session-id "owner" :handle handle
                                :compressed (if (eq case 'representation) (not compressed) compressed)
                                :sha256 (if (eq case 'checksum) (secure-hash 'sha256 "other") digest))))
              (dolist (target (list nil base (concat base "executions") link))
                (let ((result (if target
                                  (test-niwa-spool--tool session 'grep target :pattern "needle" :output_mode "content")
                                (test-niwa-spool--tool session 'read link :offset 2 :limit 1))))
                  (if (eq case 'valid)
                      (should (string-search (if target "needle" "2\tneedle") (plist-get result :result)))
                    (should (eq 'error (plist-get result :status)))))))))
      (delete-directory root t))))

(niwa-deftest niwa-session-output-local-proof
  (:doc "Collection Grep checks the same retained bytes as exact Grep and Read")
  (test-niwa-session-output--proof nil))

(niwa-deftest niwa-session-output-local-gzip-proof
  (:doc "Ranged Read checks the whole saved gzip but returns only requested text")
  (test-niwa-session-output--proof t))

(provide 'test-niwa-session-output)
;;; test-niwa-session-output.el ends here
