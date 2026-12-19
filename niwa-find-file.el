;;; niwa-find-file.el --- Resource addresses in Find File -*- lexical-binding: t; -*-

;;; Commentary:

;; Find File alone borrows a filename handler.  It preserves the literal
;; address through completion; only the final visit resolves the resource.

;;; Code:

(require 'niwa-resource)
(require 'niwa-structs)

;; `niwa-resource-capf'
(autoload 'niwa-resource-completions "niwa-resource-capf")

;; `niwa-view-markdown'
(defvar niwa-view--catalog-origin)
(autoload 'niwa-view--visit-resource "niwa-view-markdown")

;; `niwa-workspace'
(autoload 'niwa-workspace-detect "niwa-workspace")

(defvar niwa-find-file--origin nil)
(defvar niwa-find-file--directory nil)
(defvar niwa-find-file--workspace nil)

(defun niwa-find-file--handler (operation name &optional directory _predicate)
  "Handle filename OPERATION for resource NAME in DIRECTORY during Find File."
  (pcase operation
    ;; Substitution drops the prefix through //; expansion collapses it to /.
    ((or 'substitute-in-file-name 'expand-file-name) name)
    ((or 'file-name-completion 'file-name-all-completions)
     (when (buffer-live-p niwa-find-file--origin)
       (with-current-buffer niwa-find-file--origin
         (let* ((prefix (string-remove-prefix niwa-find-file--directory directory))
                (token (concat prefix name)))
           (when (and (not niwa-find-file--workspace) (not niwa--session)
                      (string-match-p "\\`\\(?:workspace\\|memory\\)://" token)
                      (not (file-remote-p default-directory)))
             (setq niwa-find-file--workspace (or niwa--workspace (niwa-workspace-detect))))
           (let ((candidates
                  (mapcar (lambda (entry) (string-remove-prefix prefix (car entry)))
                          (niwa-resource-completions token niwa-find-file--workspace))))
             (if (eq operation 'file-name-completion)
                 (try-completion name candidates)
               candidates))))))))

(put 'niwa-find-file--handler 'operations
     '(substitute-in-file-name expand-file-name file-name-completion file-name-all-completions))

(defun niwa-find-file--read ()
  "Read Find File arguments, accepting addresses with or without the prefill."
  (let* ((niwa-find-file--origin (or (bound-and-true-p niwa-view--catalog-origin)
                                    (bound-and-true-p niwa--data-buffer) (current-buffer)))
         (niwa-find-file--directory
          (if insert-default-directory
              (minibuffer-maybe-quote-filename (abbreviate-file-name default-directory)) ""))
         (niwa-find-file--workspace nil)
         (regexp (concat "\\`\\(?:" (regexp-quote niwa-find-file--directory) "\\)?\\("
                         (regexp-opt (mapcar #'symbol-name niwa-resource-supported-schemes)) "://\\)"))
         (file-name-handler-alist (cons (cons regexp #'niwa-find-file--handler) file-name-handler-alist))
         (args (find-file-read-args "Find file: " (confirm-nonexistent-file-or-buffer))))
    (if (string-match regexp (car args))
        (list (substring-no-properties (car args) (match-beginning 1)))
      args)))

(defun niwa-find-file-around (original filename &optional wildcards)
  "Visit a resource FILENAME or pass it and WILDCARDS to ORIGINAL."
  (interactive (niwa-find-file--read))
  (if (niwa-resource-address-p filename)
      (niwa-view--visit-resource filename t)
    (funcall original filename wildcards)))

(provide 'niwa-find-file)
;;; niwa-find-file.el ends here
