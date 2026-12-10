;;; ert-runner.el --- Eask partition measurements -*- lexical-binding: t -*-

;;; Commentary:

;; Loaded by run_tests.py before the selected test-file roster.  Eask still
;; owns HOME/XDG isolation and ERT's exit status.  Each worker verifies the
;; inventory before running its assigned cases, in the supplied order.
;; Discovery also reports each case's defining file, so the runner can keep a
;; file's or a deftest's cases on one worker.
;; The fresh-file lane discovers and runs its one file in the same process.

;;; Code:

(require 'ert)
(require 'json)
(require 'seq)

(defconst niwa-test-runner--helpers-file
  (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                    "helpers")
  "Shared case guards, loaded after the selected test files for cold runs.")

(defun niwa-test-runner--condition (test result)
  "Return RESULT's ERT condition for TEST as bounded text, or nil.
Only unexpected results carry one, so the runner's summary can show why a
case failed without opening the worker log."
  (when (and (ert-test-result-with-condition-p result)
             (not (ert-test-result-expected-p test result)))
    (let* ((print-length 12)
           (print-level 6)
           (text (pp-to-string (ert-test-result-with-condition-condition result))))
      (if (> (length text) 2000) (substring text 0 2000) text))))

(defun niwa-test-runner--write-json (file data)
  "Write DATA to FILE as JSON without recoding its UTF-8 bytes."
  (let ((coding-system-for-write 'no-conversion))
    (with-temp-file file
      (insert (json-serialize data)))))

(defun niwa-test-runner-dispatch (original &rest _args)
  "Discover tests or run a measured partition through ORIGINAL.
Read paths from NIWA_TEST_PARTITION and NIWA_TEST_RESULTS.  Without a
partition, write the complete inventory and run no tests, unless
NIWA_TEST_FRESH_FILE requests running that file's inventory immediately."
  (let* ((input (getenv "NIWA_TEST_PARTITION"))
         (output (or (getenv "NIWA_TEST_RESULTS")
                     (error "Missing test results path")))
         (tests (ert-select-tests t t))
         (inventory
          (mapcar (lambda (test) (symbol-name (ert-test-name test))) tests)))
    (if (and (not input) (not (getenv "NIWA_TEST_FRESH_FILE")))
        (progn
          (niwa-test-runner--write-json
           output (list :inventory (vconcat inventory)
                        :files (vconcat
                                (mapcar (lambda (test)
                                          (or (ert-test-file-name test) ""))
                                        tests))))
          ;; Returning through ERT, rather than exiting here, lets its batch
          ;; driver remove the native-compilation cache it created.
          (funcall original '(member)))
      ;; Pure ERT files need the same leak assertions as macro-based files.
      ;; Load after the roster so its loading phase remains genuinely cold.
      (require 'helpers niwa-test-runner--helpers-file)
      (let* ((request (if input
                          (with-temp-buffer
                            (insert-file-contents input)
                            (json-parse-buffer :object-type 'plist :array-type 'list))
                        (list :inventory inventory :tests inventory)))
             (names (plist-get request :tests))
             (start (current-time)))
        (unless (equal inventory (plist-get request :inventory))
          (error "Test inventory changed after discovery"))
        (unless (and names
                     (= (length names) (length (delete-dups (copy-sequence names))))
                     (seq-every-p (lambda (name) (member name inventory)) names))
          (error "Invalid or empty test partition"))
        (let ((stats (funcall original (cons 'member (mapcar #'intern names))))
              rows)
          (cl-loop for test across (ert--stats-tests stats)
                   for result across (ert--stats-test-results stats)
                   for condition = (niwa-test-runner--condition test result)
                   do (push (append
                             (list :test (symbol-name (ert-test-name test))
                                   :seconds (ert-test-result-duration result)
                                   :status (symbol-name (type-of result))
                                   :expected
                                   (if (ert-test-result-expected-p test result) t :false))
                             (and condition (list :condition condition)))
                            rows))
          (niwa-test-runner--write-json
           output (list :inventory (vconcat inventory)
                        :ert_seconds (float-time (time-since start))
                        :tests (vconcat (nreverse rows))))
          stats)))))

(when (getenv "NIWA_TEST_RESULTS")
  (advice-add 'ert-run-tests-batch :around #'niwa-test-runner-dispatch))

(provide 'ert-runner)
;;; ert-runner.el ends here
