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
(autoload 'niwa-view-resource-origin "niwa-view-markdown")
(autoload 'niwa-view-resource-workspace "niwa-view-markdown")
(autoload 'niwa-view--visit-resource "niwa-view-markdown")

(defvar niwa-find-file--origin nil)
(defvar niwa-find-file--directory nil)
(defvar niwa-find-file--workspace nil)
(defvar niwa-find-file--candidates nil)

(defconst niwa-find-file--scheme-regexp
  ;; Filename handlers match case-sensitively, unlike resource schemes.
  (concat "\\(?:" (mapconcat (lambda (scheme)
                             (mapconcat (lambda (c) (format "[%c%c]" c (upcase c)))
                                        (symbol-name scheme) ""))
                           niwa-resource-supported-schemes "\\|") "\\)://"))

(defconst niwa-find-file--root-regexp "\\`\\(?:sessions\\|artifact\\|info\\|mcp\\)://[^/]+\\'"
  "Completed roots that have descendants, offered with a slash like directories.")

(defun niwa-find-file--address (name)
  "Strip the prefill from NAME and normalize just its scheme."
  (replace-regexp-in-string "\\`[^:]+://" #'downcase
                            (string-remove-prefix niwa-find-file--directory name) t t))

(defun niwa-find-file--handler (operation name &optional directory _predicate)
  "Handle filename OPERATION for resource NAME in DIRECTORY during Find File."
  (pcase operation
    ;; Return the bare address before Emacs records it in file-name-history.
    ('substitute-in-file-name (niwa-find-file--address name))
    ('expand-file-name name)
    ;; Confirm only an offered completion; the visit still checks availability.
    ('file-exists-p (assoc (niwa-find-file--address name) niwa-find-file--candidates))
    ((or 'file-name-completion 'file-name-all-completions)
     (when-let* (((buffer-live-p niwa-find-file--origin))
                 (origin (with-current-buffer niwa-find-file--origin (niwa-view-resource-origin)))
                 ((buffer-live-p origin)))
       (with-current-buffer origin
         (let* ((prefix (niwa-find-file--address directory))
                (token (concat prefix name)))
           (unless niwa-find-file--workspace
             (setq niwa-find-file--workspace (niwa-view-resource-workspace token t)))
           (setq niwa-find-file--candidates
                 (mapcar (lambda (entry)
                           (if (string-match-p niwa-find-file--root-regexp (car entry))
                               (cons (concat (car entry) "/") (cdr entry))
                             entry))
                         (niwa-resource-completions token niwa-find-file--workspace)))
           (let ((candidates
                  (mapcar (lambda (entry) (string-remove-prefix prefix (car entry)))
                          niwa-find-file--candidates)))
             ;; Both honor `completion-regexp-list', which orderless filters through.
             (if (eq operation 'file-name-completion)
                 (try-completion name candidates)
               (all-completions name candidates)))))))))

(put 'niwa-find-file--handler 'operations
     '(substitute-in-file-name expand-file-name file-exists-p file-name-completion file-name-all-completions))

(defun niwa-find-file--read ()
  "Read Find File arguments, accepting addresses with or without the prefill."
  (let* ((niwa-find-file--origin (current-buffer))
         (niwa-find-file--directory
          (if insert-default-directory
              (minibuffer-maybe-quote-filename (abbreviate-file-name default-directory)) ""))
         (niwa-find-file--workspace nil)
         (niwa-find-file--candidates nil)
         (regexp (concat "\\`\\(?:" (regexp-quote niwa-find-file--directory) "\\)?"
                         niwa-find-file--scheme-regexp))
         (file-name-handler-alist (cons (cons regexp #'niwa-find-file--handler) file-name-handler-alist)))
    (find-file-read-args "Find file: " (confirm-nonexistent-file-or-buffer))))

(defun niwa-find-file-around (original filename &optional wildcards)
  "Visit a resource FILENAME or pass it and WILDCARDS to ORIGINAL."
  (interactive (niwa-find-file--read))
  (if (niwa-resource-address-p filename)
      ;; A session root is not a collection; drop the slash its completion added.
      (niwa-view--visit-resource (if (string-match-p "\\`sessions://[^/]+/\\'" filename)
                                     (substring filename 0 -1)
                                   filename)
                                 t)
    (funcall original filename wildcards)))

(provide 'niwa-find-file)
;;; niwa-find-file.el ends here
