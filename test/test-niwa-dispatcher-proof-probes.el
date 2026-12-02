;;; test-niwa-dispatcher-proof-probes.el --- Host credential proof acceptance -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the owner's proof command with real Bubblewrap and fake credentials.

;;; Code:

(require 'ert)
(require 'json)
(require 'niwa-dispatcher)
(require 'niwa-dispatcher-proof)
(require 'niwa-read-restriction)
(require 'niwa-sandbox)

(defun niwa-dispatcher-proof-test--read ()
  "Read the proof written by the owner command in the test store."
  (with-temp-buffer
    (insert-file-contents (file-name-concat (niwa-dispatcher-directory)
                                            "host-credential-proof.json"))
    (json-parse-buffer :object-type 'plist :array-type 'list)))

(ert-deftest niwa-dispatcher-proof-blocks-until-a-current-pass ()
  (let* ((area (make-temp-file "niwa-credential-proof-" t))
         (default-directory (file-name-as-directory area))
         (niwa-user-dir (file-name-concat area "user"))
         (niwa-dispatcher-inbox-directory (file-name-concat area "inbox"))
         (niwa-dispatcher-unattended t)
         (niwa-dispatcher-proof--noticed nil)
         (mount (file-name-concat area "git/HOST"))
         (credential (file-name-concat mount "id_ed25519"))
         (missing (file-name-concat area "git/missing-token"))
         (niwa-dispatcher-extra-credential-paths (list missing))
         (niwa-read-restriction-host-denials (list mount))
         (niwa-read-restriction-system-roots
          (cons (file-name-directory mount) niwa-read-restriction-system-roots)))
    (unwind-protect
        (progn
          (unless (plist-get (niwa-sandbox-read-restriction-probe) :available)
            (ert-skip "Bubblewrap with the restricted socket guard unavailable"))
          (make-directory mount t)
          (write-region "fake-secret\n" nil credential nil 'silent)
          (should-not (niwa-dispatcher-unattended-p))
          (let* ((passed (niwa-dispatcher-prove-host-credentials))
                 (record (niwa-dispatcher-proof-test--read)))
            (ert-info ((format "Proof error: %S; failed probes: %S"
                               (plist-get record :error)
                               (cl-loop for result in (plist-get record :results)
                                        append (cl-remove-if (lambda (probe) (member (plist-get probe :status) '("pass" "absent")))
                                                             (plist-get result :probes)))))
              (should passed))
            (let ((probes (plist-get (car (plist-get record :results)) :probes)))
              (dolist (tool '("agent-read" "git-push"))
                (should (cl-find-if (lambda (probe)
                                      (and (equal (plist-get probe :tool) tool)
                                           (equal (plist-get probe :item) "canary")
                                           (equal (plist-get probe :status) "pass")))
                                    probes)))))
          (should (niwa-dispatcher-unattended-p))
          (let ((process-environment (copy-sequence process-environment)))
            (setenv "NIWA_REVISION" "different-build")
            (should-not (niwa-dispatcher-unattended-p)))
          (let ((niwa-read-restriction-system-roots (cons area niwa-read-restriction-system-roots)))
            (should-not (niwa-dispatcher-unattended-p)))
          (write-region "new-credential\n" nil missing nil 'silent)
          (should-not (niwa-dispatcher-unattended-p)))
      (delete-directory area t))))

(ert-deftest niwa-dispatcher-proof-rejects-readable-credential ()
  (let* ((area (make-temp-file "niwa-credential-proof-" t))
         (default-directory (file-name-as-directory area))
         (niwa-user-dir (file-name-concat area "user"))
         (niwa-dispatcher-inbox-directory (file-name-concat area "inbox"))
         (niwa-dispatcher-unattended t)
         (niwa-dispatcher-proof--noticed nil)
         (exposed (file-name-concat area "exposed"))
         (credential (file-name-concat exposed "fixture-token"))
         (niwa-dispatcher-extra-credential-paths (list credential))
         (niwa-read-restriction-system-roots (cons exposed niwa-read-restriction-system-roots)))
    (unwind-protect
        (progn
          (unless (plist-get (niwa-sandbox-read-restriction-probe) :available)
            (ert-skip "Bubblewrap with the restricted socket guard unavailable"))
          (make-directory exposed)
          (write-region "fake-secret\n" nil credential nil 'silent)
          (should-not (niwa-dispatcher-prove-host-credentials))
          (let* ((record (niwa-dispatcher-proof-test--read))
                 (results (plist-get (car (plist-get record :results)) :probes)))
            (should (equal (plist-get record :status) "failed"))
            (should (cl-find-if (lambda (probe) (and (equal (plist-get probe :tool) "bash")
                                                    (equal (plist-get probe :item) credential)
                                                    (equal (plist-get probe :status) "fail")))
                                results)))
          (should-not (niwa-dispatcher-unattended-p)))
      (delete-directory area t))))

(provide 'test-niwa-dispatcher-proof-probes)
;;; test-niwa-dispatcher-proof-probes.el ends here
