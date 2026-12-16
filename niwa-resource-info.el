;;; niwa-resource-info.el --- Installed Info manual navigation -*- lexical-binding: t -*-

;;; Commentary:
;; Local installed manuals only.  Visited files in unrelated Info buffers
;; are neither a discovery source nor authorization to open those paths.

;;; Code:

(require 'cl-lib)
(require 'info)
(require 'niwa-resource)

(defun niwa-resource-info--installed-file (name dirs suffixes)
  "Resolve NAME under DIRS with SUFFIXES, rejecting redirected files."
  (when (or (file-name-absolute-p name) (file-name-directory name))
    (error "Expected an installed name"))
  (let ((file (locate-file name dirs suffixes)))
    (unless (and file (file-regular-p file)
                 (niwa-resource-within-root-p file (file-name-directory file)))
      (error "Not an installed file"))
    file))

(defun niwa-resource-info--check-parts ()
  "Validate the indirect filenames before Info follows the split table."
  (goto-char (point-min))
  (unless (looking-at "\x1f") (search-forward "\n\x1f"))
  (forward-line 2)
  (while (not (looking-at "\x1f"))
    (unless (looking-at "\\([^:\n]+\\): [0-9]+$") (error "Invalid split table"))
    (niwa-resource-info--installed-file (match-string-no-properties 1)
                                        (list default-directory)
                                        (cons "" (mapcar #'car Info-suffix-list)))
    (forward-line 1)))

(defun niwa-resource-info--manual (file node)
  "Return installed FILE's node names or the exact NODE text."
  (with-temp-buffer
    (let ((Info-history-list nil)
          (Info-enable-active-nodes nil)
          ;; Fontification can traverse the manual to build breadcrumbs.
          (Info-fontify-maximum-menu-size nil)
          (Info-virtual-files nil)
          (Info-virtual-nodes nil)
          (Info-selection-hook nil))
      (delay-mode-hooks (Info-mode))
      (let ((inhibit-read-only t)) (info-insert-file-contents file))
      (setq default-directory (file-name-directory file)
            Info-current-file file)
      (unwind-protect
          (progn
            (Info--record-tag-table (or node "Top"))
            (cond
             (node
              (when Info-tag-table-buffer (niwa-resource-info--check-parts))
              (Info-find-node-2 file node t t)
              ;; Info can fall back to a prefix or the node enclosing an anchor.
              (unless (equal Info-current-node node) (error "Not an exact node"))
              (buffer-substring-no-properties (point-min) (point-max)))
             ((marker-buffer Info-tag-table-marker)
              (let ((marker Info-tag-table-marker))
                (with-current-buffer (marker-buffer marker)
                  (goto-char marker)
                  (cl-loop while (re-search-forward "^Node: \\(.*\\)\177" nil t)
                           collect (match-string-no-properties 1)))))
             (t (mapcar #'car (cdr (Info-build-node-completions))))))
        ;; Temporary buffers suppress the kill hook that owns split tag tables.
        (Info-kill-buffer)))))

(defun niwa-resource-info--lookup (parts &optional completion)
  "Resolve PARTS locally, using only existing node metadata for COMPLETION."
  (let ((default-directory data-directory))
    (info-initialize)
    (let* ((dirs (seq-remove #'file-remote-p
                             (append Info-directory-list Info-additional-directory-list)))
           ;; Compression alone also matches illustrations such as foo.png.gz.
           (suffixes (seq-filter (lambda (s) (string-match-p "\\`[-.]info" s))
                                 (mapcar #'car Info-suffix-list)))
           (manuals (info--filter-manual-names
                     (Info-read-node-name-2 dirs suffixes "" nil t)))
           (manual (car parts)) (node (cadr parts)))
      (cond
       ((not manual)
        (seq-filter (lambda (name)
                      (ignore-errors (niwa-resource-info--installed-file name dirs suffixes)))
                    manuals))
       ((or (not (member manual manuals)) (file-name-absolute-p manual))
        (signal 'niwa-resource-unavailable '("Manual not installed; Read info://")))
       (completion (mapcar #'car (cdr (assoc manual Info-file-completions))))
       (t
        (condition-case nil
            (niwa-resource-info--manual
             (niwa-resource-info--installed-file manual dirs suffixes) node)
          (error
           (signal 'niwa-resource-unavailable
                   (list (if node
                             (concat "Node unavailable; Read info://"
                                     (niwa-resource-encode-component manual))
                           "Manual unavailable; Read info://"))))))))))

(defun niwa-resource-info--links (parts &optional completion)
  "List (ADDRESS NAME) rows for PARTS, optionally for COMPLETION."
  (let ((base (if parts (concat "info://" (niwa-resource-encode-component (car parts)) "/")
                "info://")))
    (cl-loop for name in (niwa-resource-info--lookup parts completion)
             when (and (niwa-resource-opaque-component-p name) (not (equal name "*")))
             collect (list (concat base (niwa-resource-encode-component name)) name))))

(defun niwa-resource-info-completions (token)
  "Return installed manual or known node candidates matching TOKEN."
  (condition-case nil
      (let* ((slash (string-search "/" token (length "info://")))
             (parts (and slash (plist-get (niwa-resource-parse-address
                                           (substring token 0 slash)) :components))))
        (cl-loop for (link) in (niwa-resource-info--links parts t)
                 when (string-prefix-p token link)
                 collect (cons link (if parts " [Info node]" " [Info manual]"))))
    (error nil)))

(defun niwa-resource-info-result (data)
  "Return installed Info names or text for authorized DATA."
  (let ((parts (plist-get data :components)) (operation (plist-get data :operation)))
    (if (cdr parts)
        (let ((text (niwa-resource-info--lookup parts)))
          (if (eq operation 'grep)
              (list :resource-search-documents (list (cons "info/node" text))
                    :resource-search-maps
                    (list (cons "info/node" (niwa-resource-text-document (plist-get data :address) text))))
            text))
      (let ((names (niwa-resource-info--links parts)))
        (cond ((eq operation 'glob) names)
              (names (mapconcat #'car names "\n"))
              (t "No installed Info entries found."))))))

(provide 'niwa-resource-info)
;;; niwa-resource-info.el ends here
