;;; test-niwa-tool-owner-load.el -- Cold tool owner tests -*- lexical-binding: t -*-

;;; Commentary:

;; Verifies the extracted tool owners without loading the niwa umbrella.

;;; Code:

(require 'bytecomp)

(require 'niwa-tool-exec-registration)

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(niwa-deftest niwa-tool-owners/cold-load ()
  ,test
  (test)
  :doc "loads compiled render and permission owners through real public seams"
  (let* ((root
          (file-name-as-directory
           (file-name-directory (locate-library "niwa"))))
         (compiled-root (make-temp-file "niwa-tool-owner-" t))
         (emacs (expand-file-name invocation-name invocation-directory))
         (owners '("niwa-hooks.el"
                   "niwa-pipeline.el"
                   "niwa-tool-exec.el"
                   "niwa-tool-exec-registration.el"
                   "niwa-tool-fs-read.el"
                   "niwa-tool-fs-search.el"
                   "niwa-tool-fs.el"
                   "niwa-tool-patch.el"
                   "niwa-tool-permission.el"
                   "niwa-tool-render-data.el"))
         (cases
          '((exec-facade
             (progn
               (require 'niwa-execution-target)
               (require 'niwa-structs)
               (require 'niwa-tool-registry)
               (require 'niwa-tool-exec)
               (unless (niwa-tool-ensure "bash")
                 (error "Execution tool facade did not register bash"))
               (let* ((root (make-temp-file "niwa-cold-exec-" t))
                      (workspace (niwa-workspace--create
                                  :type 'test :id root :root root
                                  :name "cold-exec"))
                      (session (niwa-session--create
                                :execution-target
                                (niwa-execution-target-create root)
                                :save-path root
                                :workspace workspace)))
                 (unwind-protect
                     (unless
                         (equal
                          (file-name-concat root "tool-results" "executions")
                          (niwa-tool-exec--execution-artifact-directory
                           session nil))
                       (error "Execution facade could not resolve artifacts"))
                   (delete-directory root t)))
               (unless
                   (string-suffix-p
                    "niwa-tool-exec-registration.elc"
                    (or (symbol-file 'niwa-tool-exec--register 'defun)
                        ""))
                 (error "Execution tool behavior has the wrong owner"))))
            (fs-facade
             (progn
               (require 'niwa-tool-registry)
               (require 'niwa-tool-fs)
               (niwa-tool-fs--register)
               (unless (niwa-tool-ensure "read")
                 (error "File-system facade did not register read"))
               (unless
                   (string-suffix-p
                    "niwa-tool-fs.elc"
                    (or (symbol-file 'niwa-tool-fs--register 'defun) ""))
                 (error "File-system registration has the wrong owner"))))
            (fs-read
             (progn
               (require 'niwa-tool-fs-read)
               (let ((path (make-temp-file "niwa-cold-read-")))
                 (unwind-protect
                     (progn
                       (write-region "cold\n" nil path nil 'silent)
                       (unless
                           (string-search
                            "1\tcold"
                            (plist-get
                             (let (result)
                               (niwa-tool-fs-read
                                (lambda (value) (setq result value))
                                (list :file_path path))
                               result)
                             :result))
                         (error "Read owner did not read a real file")))
                   (delete-file path)))
               (unless
                   (string-suffix-p
                    "niwa-tool-fs-read.elc"
                    (or (symbol-file 'niwa-tool-fs-read 'defun) ""))
                 (error "Read behavior has the wrong owner"))))
            (fs-search
             (progn
               (require 'niwa-tool-fs-search)
               (let ((root (make-temp-file "niwa-cold-search-" t))
                     (deadline (+ (float-time) 5))
                     result)
                 (unwind-protect
                     (progn
                       (write-region "cold\n" nil
                                     (file-name-concat root "cold.txt")
                                     nil 'silent)
                       (niwa-tool-fs-search-glob
                        (lambda (value) (setq result value))
                        (list :pattern "*.txt" :path root))
                       (while (and (null result)
                                   (< (float-time) deadline))
                         (accept-process-output nil 0.01))
                       (unless result
                         (error "Search owner did not settle"))
                       (unless (string-match-p
                                "cold.txt" (plist-get result :result))
                         (error "Search owner did not glob a real directory"))
                       (setq result nil)
                       (niwa-tool-fs-search-grep
                        (lambda (value) (setq result value))
                        (list :pattern "cold" :path root
                              :output_mode "content"))
                       (while (and (null result)
                                   (< (float-time) deadline))
                         (accept-process-output nil 0.01))
                       (unless (and result
                                    (string-match-p
                                     "cold" (plist-get result :result)))
                         (error "Search owner did not grep a real directory")))
                   (delete-directory root t)))
               (unless
                   (string-suffix-p
                    "niwa-tool-fs-search.elc"
                    (or (symbol-file 'niwa-tool-fs-search-glob 'defun) ""))
                 (error "Search behavior has the wrong owner"))))
            (render
             (progn
               (require 'niwa-tool-render-data)
               (unless (equal "plain"
                              (niwa-tool-render-data-strip "plain"))
                 (error "Render owner could not use runtime CL support"))
               (let* ((block
                       (niwa-tool-render-data-format
                        '(:status success) "call-cold"))
                      (data (cdr (niwa-tool-render-data-extract
                                  block nil "call-cold"))))
                 (unless (eq 'success (plist-get data :status))
                   (error "Render owner did not round-trip data")))
               (unless
                   (string-suffix-p
                    "niwa-tool-render-data.elc"
                    (or (symbol-file 'niwa-tool-render-data-format 'defun)
                        ""))
                 (error "Render behavior has the wrong owner"))
               (when (featurep 'niwa-pipeline)
                 (error "Render owner loaded Pipeline"))))
            (patch-paths
             (progn
               (require 'niwa-tool-patch)
               (require 'niwa-tool-permission)
               (when (featurep 'niwa-pipeline)
                 (error "Patch path test started with Pipeline loaded"))
               (let* ((directory (make-temp-file "niwa-cold-patch-paths-" t))
                      (default-directory (file-name-as-directory directory))
                      (tool (niwa-tool--create
                             :name "apply-patch"
                             :get-paths #'niwa-tool-patch--get-paths)))
                 (unwind-protect
                     (unless
                         (equal
                          (list (expand-file-name "lib/foo.el" directory)
                                (expand-file-name "README.md" directory))
                          (niwa-tool-permission-paths
                           tool
                           '(:patch "*** Begin Patch\n*** Add File: lib/foo.el\n+x\n*** Add File: README.md\n+docs\n*** End Patch")))
                       (error "Cold patch extraction lost affected paths"))
                   (delete-directory directory t)))
               (unless (string-suffix-p
                        "niwa-tool-patch.elc"
                        (or (symbol-file 'niwa-tool-patch--get-paths 'defun) ""))
                 (error "Patch path extraction has the wrong owner"))))
            (permission
             (progn
               (require 'niwa-structs)
               (require 'niwa-tool-registry)
               (require 'niwa-tool-permission)
               (let ((called nil)
                     (tool (niwa-tool--create
                            :name "ColdRead" :read-only-p t))
                     (session (niwa-session--create
                               :name "cold")))
                 (niwa-tool-permission-step
                  (list :tool tool :args nil :session session)
                 (lambda (_context) (setq called t)) #'ignore)
                 (unless called
                   (error "Permission owner did not advance"))
                 (let ((owner (current-buffer))
                       (context (list :tool tool :session session
                                      :buffer (current-buffer)))
                       denied)
                   (setq-local niwa-permission-denied-functions
                               (list
                                (lambda (payload)
                                  (unless (and (eq owner (current-buffer))
                                               (eq 'test (plist-get payload
                                                                    :permission-provenance)))
                                    (error "Denial hook lost its caller context"))
                                  '(:additional-context "cold denial"))))
                   (with-temp-buffer
                     (niwa-tool-permission-deny
                      context
                      (lambda (reason updated outcome)
                        (setq denied
                              (and (eq owner (current-buffer))
                                   (equal "policy denied" reason)
                                   (eq 'permission-denied outcome)
                                   (equal "cold denial"
                                          (plist-get
                                           (car (plist-get updated
                                                           :hook-additional-context))
                                           :body))
                                   (eq 'tool-context
                                       (plist-get
                                        (car (plist-get updated :hook-audit-records))
                                        :type)))))
                      "policy denied" nil 'test))
                   (unless denied
                     (error "Cold permission denial lost hook context or audit"))))
               (unless
                   (string-suffix-p
                    "niwa-tool-permission.elc"
                    (or (symbol-file 'niwa-tool-permission-step 'defun)
                        ""))
                 (error "Permission behavior has the wrong owner"))
               (when (featurep 'niwa-pipeline)
                 (error "Permission step loaded Pipeline")))))))
    (unwind-protect
        (progn
          (dolist (owner owners)
            (copy-file (file-name-concat root owner)
                       (file-name-concat compiled-root owner))
            (let ((byte-compile-verbose nil)
                  (byte-compile-error-on-warn t))
              (should (byte-compile-file (file-name-concat compiled-root owner)))))
          (dolist (case cases)
            (with-temp-buffer
              (ert-info ((format "cold owner: %s" (car case)))
                        (let ((status
                               (call-process
                                emacs nil t nil
                                "--batch" "-Q" "-L" compiled-root "-L" root
                                "--eval"
                                (prin1-to-string
                                 `(progn
                                    ,(cadr case)
                                    (when (featurep 'niwa)
                                      (error
                                       "Tool owner loaded the niwa umbrella")))))))
                          (ert-info ((buffer-string))
                                    (should (= 0 status))))
                        (should
                         (string-empty-p (string-trim (buffer-string))))))))
      (delete-directory compiled-root t))))

(provide 'test-niwa-tool-owner-load)
;;; test-niwa-tool-owner-load.el ends here
