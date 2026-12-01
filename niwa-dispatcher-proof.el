;;; niwa-dispatcher-proof.el --- Host credential proof gate -*- lexical-binding: t -*-

;;; Commentary:
;; Publish one host-local denial proof and use it to admit unattended runs.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'loadhist)
(require 'niwa-read-restriction)
(require 'niwa-session-control-fs)
(require 'niwa-system)
(require 'niwa-utilities)

;; `niwa-dispatcher'
(declare-function niwa-dispatcher-directory "niwa-dispatcher" ())
(defvar niwa-dispatcher-unattended)
(defvar niwa-dispatcher-backend)
(defvar niwa-dispatcher-extra-credential-paths)

;; `niwa-dispatcher-proof-probes'
(declare-function niwa-dispatcher-proof-probe "niwa-dispatcher-proof-probes" (root paths))

;; `niwa-sandbox'
(defvar niwa-sandbox--landlock-script)

;; `niwa-workspace-schedule'
(declare-function niwa-workspace-schedule-event-assignments "niwa-workspace-schedule" ())

(defconst niwa-dispatcher-proof--features
  '(niwa-dispatcher niwa-dispatcher-proof niwa-dispatcher-proof-probes niwa-dispatcher-runs
    niwa-dispatcher-support niwa-read-restriction niwa-model-grant niwa-sandbox
    niwa-sandbox-grants niwa-tool-exec niwa-tool-exec-permission niwa-execution
    niwa-tool-fs niwa-tool-fs-read niwa-tool-fs-search niwa-resource
    niwa-pipeline niwa-agent-control niwa-agent-directory)
  "Lisp libraries that implement the probed boundary and its admission gate.")

(defvar niwa-dispatcher-proof--running nil)
(defvar niwa-dispatcher-proof--noticed nil)

(defun niwa-dispatcher-proof--paths ()
  "Return the sorted set of credential paths and explicit aliases to probe."
  (let ((paths (append (default-value 'niwa-dispatcher-extra-credential-paths)
                       (default-value 'niwa-read-restriction-host-denials)
                       (default-value 'niwa-read-restriction-gateway-config-files)
                       (when-let* ((socket (getenv "SSH_AUTH_SOCK"))) (list socket)))))
    (sort (delete-dups (append (niwa-read-restriction--host-denials)
                              (mapcar #'niwa-read-restriction--path paths)
                              (mapcar #'expand-file-name paths)))
          #'string<)))

(defun niwa-dispatcher-proof--file-hash (path)
  "Return the SHA-256 of local regular file PATH; refuse missing inputs."
  (unless (and path (not (file-remote-p path)) (file-regular-p path))
    (error "Missing host credential proof input"))
  (with-temp-buffer
    (insert-file-contents-literally path)
    (secure-hash 'sha256 (current-buffer))))

(defun niwa-dispatcher-proof--fingerprint (paths)
  "Identify the installed read boundary, its effective settings and PATHS."
  (require 'niwa-sandbox)
  (let ((print-length nil) (print-level nil) (print-circle t))
    (secure-hash
     'sha256
     (prin1-to-string
      (list emacs-version (getenv "NIWA_REVISION")
            (mapcar (lambda (feature)
                      (niwa-dispatcher-proof--file-hash
                       (if (featurep feature) (feature-file feature)
                         (locate-library (symbol-name feature)))))
                    niwa-dispatcher-proof--features)
            (niwa-dispatcher-proof--file-hash niwa-sandbox--landlock-script)
            (mapcar #'default-value
                    '(niwa-read-restriction-system-roots niwa-read-restriction-workspace-roots
                      niwa-memory-dirs niwa-user-dir niwa-dispatcher-backend))
            (mapcar (lambda (path)
                      (let ((attrs (file-attributes path)))
                        (list path (and attrs (file-attribute-file-identifier attrs))
                              (file-attribute-type attrs) (file-attribute-modes attrs))))
                    paths))))))

(defun niwa-dispatcher-proof--host ()
  "Return the local host instance and effective user for the record."
  (format "%s/%s" (system-name) (user-uid)))

(defun niwa-dispatcher-proof--path ()
  "Return the host credential proof path, or nil when intake is disabled."
  (when-let* ((directory (niwa-dispatcher-directory)))
    (file-name-concat directory "host-credential-proof.json")))

(defun niwa-dispatcher-proof--current-p (roots)
  "Return non-nil if a current passing proof covers every workspace in ROOTS."
  (condition-case nil
      (when-let* (((not niwa-dispatcher-proof--running))
                  (path (niwa-dispatcher-proof--path))
                  ((file-regular-p path))
                  ((not (file-symlink-p path))))
        (let ((record (json-parse-string
                       (niwa-session-control-fs-read-file path nil (* 4 1024 1024))
                       :object-type 'plist :array-type 'list)))
          (and (equal (plist-get record :status) "passed")
               (equal (plist-get record :host) (niwa-dispatcher-proof--host))
               (cl-every (lambda (root)
                           (member (file-truename (directory-file-name root))
                                   (plist-get record :roots)))
                         roots)
               (equal (plist-get record :fingerprint)
                      (niwa-dispatcher-proof--fingerprint (niwa-dispatcher-proof--paths))))))
    (error nil)))

;;;###autoload
(defun niwa-dispatcher-unattended-p (&optional roots)
  "Return whether unattended is requested and proven for workspace ROOTS."
  (let ((enabled (default-value 'niwa-dispatcher-unattended)))
    (cond
     ((or (not enabled) (niwa-dispatcher-proof--current-p roots))
      (setq niwa-dispatcher-proof--noticed nil)
      enabled)
     ((not niwa-dispatcher-proof--noticed)
      (setq niwa-dispatcher-proof--noticed t)
      (niwa-diagnostic-message
       'global "Dispatcher unattended starts blocked: run M-x niwa-dispatcher-prove-host-credentials on this host")
      nil))))

(defun niwa-dispatcher-proof--summarize (root paths)
  "Probe PATHS from ROOT and return JSON-ready status data without payloads."
  (let* ((absent (cl-remove-if #'file-exists-p paths))
         (results (niwa-dispatcher-proof-probe root (cl-set-difference paths absent :test #'equal)))
         (passed (and results (cl-every (lambda (tool)
                                         (and (cdr tool) (cl-every (lambda (row) (eq (cdr row) 'pass))
                                                                   (cdr tool))))
                                       results))))
    (list :root root :status (if passed "passed" "failed")
          :probes (vconcat (mapcar (lambda (path) (list :tool "inventory" :item path :status "absent"))
                                   absent)
                           (cl-loop for (tool . rows) in results
                                    append (cl-loop for (item . status) in rows
                                                    collect (list :tool (symbol-name tool)
                                                                  :item (if (symbolp item) (symbol-name item) item)
                                                                  :status (symbol-name status))))))))

;;;###autoload
(defun niwa-dispatcher-prove-host-credentials ()
  "Run the host's restricted read probes and atomically replace its proof.
Run from the owner Emacs, including via emacsclient.  Return t only on a pass.
A cancelled, failed or obsolete proof never authorizes an unattended start."
  (interactive)
  (require 'niwa-dispatcher)
  (require 'niwa-dispatcher-proof-probes)
  (require 'niwa-workspace-schedule)
  (when niwa-dispatcher-proof--running (user-error "Host credential proof already running"))
  (let* ((path (or (niwa-dispatcher-proof--path) (user-error "Configure the dispatcher inbox first")))
         (niwa-dispatcher-proof--running t)
         (record (list :date (format-time-string "%FT%TZ" nil t)
                       :host (niwa-dispatcher-proof--host)
                       :revision (or (getenv "NIWA_REVISION") "unstamped")
                       :status "running"))
         scratch passed)
    (niwa-session-control-fs-make-directory (file-name-directory path) t)
    (niwa-session-control-fs-write-file path (json-serialize record))
    (unwind-protect
        (condition-case err
            (let* ((paths (niwa-dispatcher-proof--paths))
                   (fingerprint (niwa-dispatcher-proof--fingerprint paths))
                   (roots (delete-dups
                           (mapcar (lambda (assignment)
                                     (file-truename (directory-file-name (caar assignment))))
                                   (niwa-workspace-schedule-event-assignments))))
                   (results (mapcar (lambda (root) (niwa-dispatcher-proof--summarize root paths))
                                    (or roots (list (setq scratch (make-temp-file "niwa-host-proof-" t)))))))
              (setq passed (and (cl-every (lambda (result) (equal (plist-get result :status) "passed"))
                                          results)
                                (equal fingerprint (niwa-dispatcher-proof--fingerprint
                                                    (niwa-dispatcher-proof--paths))))
                    record (append record (list :fingerprint fingerprint :paths (vconcat paths)
                                                :roots (vconcat roots) :results (vconcat results)))))
          (error (setq record (plist-put record :error (symbol-name (car err))))))
      (when scratch (delete-directory scratch t)))
    (setq record (plist-put record :status (if passed "passed" "failed")))
    (niwa-session-control-fs-write-file path (json-serialize record))
    (message "Host credential proof %s; record: %s" (plist-get record :status) path)
    passed))

(provide 'niwa-dispatcher-proof)
;;; niwa-dispatcher-proof.el ends here
