;;; test-niwa-continuation-calibration.el --- Continuation replay tests -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the batch comparison on compact Lisp records with shared IDs.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-continuation-calibration
         (file-name-concat
          (file-name-directory (or load-file-name byte-compile-current-file buffer-file-name))
          ".." "benchmark" "niwa-continuation-calibration.el"))

(niwa-deftest niwa-continuation-calibration
  ()
  ,test
  (test)
  :doc "resolves shared request IDs but excludes errors, nested results and backups"
  (let* ((dir (make-temp-file "niwa-calibration-" t))
         (file (file-name-concat dir "2026-12-18T00-00-example" "telemetry-log.eld"))
         (usage ":input-tokens 30 :cached-tokens 70 :output-tokens 5 :usage-status complete")
         (call ":event provider-call :workload root :request-id \"r\" :backend \"B\" :model m"))
    (unwind-protect
        (progn
          (make-directory (file-name-directory file))
          (with-temp-file file
            (insert "(" call " :stage finish :call-id 0 :outcome success " usage ")\n")
            (dolist (n '(1 2 3))
              (insert "(:event tool-received :request-id \"r\" :tool-use-id \"a\")\n"
                      "(:event tool-finished :request-id \"r\" :parent-tool-use-id \"a\" :result-chars 99)\n"
                      "(:event tool-finished :request-id \"r\" :tool-use-id \"a\" :result-chars 11)\n"
                      "(:event compaction-threshold-evaluated :request-id #1=\"r\" :baseline-request-id #1# "
                      ":target-model m :provider-context-usage (" usage ") :estimate "
                      (number-to-string (- 105 (* n 3))) ")\n"
                      "(" call (format " :stage start :call-id %d)\n" n)
                      "(" call (format " :stage finish :call-id %d :outcome " n)
                      (if (= n 3) "error " "success ") usage ")\n")))
          (make-directory (file-name-concat dir ".migration-backup"))
          (copy-file file (file-name-concat dir ".migration-backup" "telemetry-log.eld"))
          (let ((text (with-output-to-string (niwa-continuation-calibration dir))))
            (should (string-match-p "1 logs; 2 matched in 1 sessions; 1 paired in 1 sessions" text))
            (should (string-match-p "Full | -1 / -1 | 1 / 1 | 1 / 1" text))
            (should (string-match-p "Growth | -3 / -3 | 3 / 3 | 1 / 3" text))
            (should (string-match-p "Results | 7 / 7 | 7 / 7 | 0 / 0" text))))
      (delete-directory dir t))))

(provide 'test-niwa-continuation-calibration)
;;; test-niwa-continuation-calibration.el ends here
