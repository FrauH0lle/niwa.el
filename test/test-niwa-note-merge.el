;;; test-niwa-note-merge.el --- Note merge review tests -*- lexical-binding: t -*-

;;; Commentary:
;; Verify that each resolution belongs to its own file and turn.

;;; Code:

(require 'helpers (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-change)
(require 'niwa-note-merge)

(niwa-deftest niwa-note-merge-open (:quiet t)
  ,test
  (test)
  :doc "COMMIT pairs each change with its own section's data across several turns"
  (let* ((dir (make-temp-file "niwa-merge-pairs-" t))
         (turns '(3 1 2))
         (paths (mapcar (lambda (turn) (file-name-concat dir (format "f%d.txt" turn))) turns))
         merge got)
    (unwind-protect
        (save-window-excursion
          (cl-mapc (lambda (path turn)
                     (write-region (format "mine%d\n" turn) nil path nil 'silent))
                   paths turns)
          (setq merge
                (niwa-note-merge-open
                 "*pairs*"
                 (cl-mapcar (lambda (path turn)
                              (list :path path :disk (niwa-change-snapshot path)
                                    :coding 'utf-8-unix :yours (format "mine%d\n" turn)
                                    :seen "base\n" :proposed (format "ai%d\n" turn)
                                    :data (list :turn turn)))
                            paths turns)
                 (lambda (pairs) (setq got pairs))))
          (goto-char (point-min))
          (while (search-forward "<<<<<<<" nil t) (smerge-keep-lower))
          (niwa-note-merge-confirm))
      (when (buffer-live-p merge)
        (with-current-buffer merge (set-buffer-modified-p nil))
        (kill-buffer merge))
      (delete-directory dir t))
    (should (equal turns (mapcar (lambda (pair) (plist-get (cdr pair) :turn)) got)))
    (should (equal paths (mapcar (lambda (pair) (plist-get (car pair) :path)) got)))
    (should (equal '("ai3\n" "ai1\n" "ai2\n")
                   (mapcar (lambda (pair) (plist-get (car pair) :content)) got)))
    ;; Negative control: a mispairing (sorted turns) must not equal the real result.
    (should-not (equal (sort (copy-sequence turns) #'<)
                       (mapcar (lambda (pair) (plist-get (cdr pair) :turn)) got)))))

;;; test-niwa-note-merge.el ends here
