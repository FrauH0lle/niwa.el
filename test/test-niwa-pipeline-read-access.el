;;; test-niwa-pipeline-read-access.el --- Read-access arguments through the tool pipeline -*- lexical-binding: t; -*-

;;; Commentary:

;; A `path-or-resource' argument declared `:access read' reaches the handler
;; as an authorized read: a resource address carries a prepared `read'
;; attempt even for a mutating tool.  An undeclared argument of the same
;; tool is not prepared.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-pipeline)
(require 'niwa-resource)
(require 'niwa-structs)
(require 'niwa-tool-registry)
(require 'niwa-tool-fs)
(require 'niwa-tool-patch-registration)
(require 'niwa-workspace)
(require 'niwa-hooks)


(defun niwa-test--run-read-access-tool (args spec session)
  "Run a mutating tool declaring ARG SPEC with ARGS in SESSION.
Return a plist with the `:attempt' its handler saw for the source address."
  (let (seen result)
    (cl-letf (((symbol-function 'niwa-hooks-run-event)
               (lambda (_event _payload callback &rest _) (funcall callback nil)))
              ((symbol-function 'niwa-check-permission-async-with-metadata)
               (lambda (_name callback &rest _)
                 (funcall callback '(:outcome allow :raw-outcome allow)))))
      (with-temp-buffer
        (setq-local niwa--session session)
        (niwa-pipeline-run-tool
         (niwa-tool--create
          :name "ReadsOne" :read-only-p nil :groups '(edit) :async-p nil
          :args (list spec)
          :handler (lambda (handler-args)
                     (let ((source (plist-get handler-args :source)))
                       (setq seen (list :attempt (niwa-resource-current-attempt source))))
                     '(:result "done")))
         (lambda (value) (setq result value))
         args)))
    (should (string-prefix-p "done" result))
    seen))

(niwa-deftest niwa-pipeline--step-prepare-resources
  (:doc "A read-access argument's resource address is prepared for reading")
  ,test
  (test)
  :doc "prepares a resource address for reading, but only when the argument declares it"
  (let* ((save-path (make-temp-file "niwa-read-access-resource-" t))
         (session (niwa-session--create :session-id "owner" :name "read-access" :save-path save-path)))
    (unwind-protect
        (progn
          (make-directory (file-name-concat save-path "local") t)
          (should (plist-get
                   (niwa-test--run-read-access-tool
                    '(:source "sessions://current/work/plot.png")
                    '(source path-or-resource :required "S" :access read) session)
                   :attempt))
          (should-not (plist-get
                       (niwa-test--run-read-access-tool
                        '(:source "sessions://current/work/plot.png")
                        '(source path-or-resource :required "S") session)
                       :attempt)))
      (delete-directory save-path t)))
  :doc "rejects an address read cannot serve before permission or the handler"
  (let* ((session (niwa-session--create :name "read-access" ))
         result handled)
    (cl-letf (((symbol-function 'niwa-hooks-run-event)
               (lambda (_event _payload callback &rest _) (funcall callback nil))))
      (with-temp-buffer
        (setq-local niwa--session session)
        (niwa-pipeline-run-tool
         (niwa-tool--create
          :name "ReadsOne" :read-only-p nil :groups '(edit) :async-p nil
          :args '((source path-or-resource :required "S" :access read))
          :handler (lambda (_) (setq handled t) '(:result "done")))
         (lambda (value) (setq result value))
         '(:source "sessions://current/work/notes/../secret"))))
    (should (string-match-p "Error:" result))
    (should-not handled)))

(defun niwa-test--read-through-pipeline (session directory path)
  "Run Read on PATH in SESSION from DIRECTORY."
  (niwa-test--path-card-through-pipeline session directory "Read" (list :file_path path)))

(provide 'test-niwa-pipeline-read-access)
;;; test-niwa-pipeline-read-access.el ends here
