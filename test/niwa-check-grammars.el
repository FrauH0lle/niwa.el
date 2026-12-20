;;; niwa-check-grammars.el --- Grammar discovery for display checks -*- lexical-binding: t -*-

;;; Commentary:

;; Find host grammars before graphical and terminal checks isolate HOME.

;;; Code:

(require 'cl-lib)

(defun niwa-check-grammar-paths ()
  "Find installed grammar directories before isolating the child."
  (let* ((home (or (getenv "NIWA_GRAPHICAL_HOST_HOME") (expand-file-name "~")))
         (config (or (getenv "NIWA_GRAPHICAL_HOST_CONFIG") (getenv "XDG_CONFIG_HOME")))
         (legacy (file-name-concat home ".emacs.d"))
         (xdg (file-name-concat (if (and config (file-name-absolute-p config))
                                    config (file-name-concat home ".config"))
                                "emacs")))
    ;; shortcut: fixed paths only; use --grammar-dir for paths set by personal init.
    (delete-dups
     (append (mapcar #'expand-file-name treesit-extra-load-path)
             (cl-remove-if-not
              #'file-directory-p
              (list (file-name-concat user-emacs-directory "tree-sitter")
                    (file-name-concat legacy "tree-sitter")
                    (file-name-concat xdg "tree-sitter")
                    (file-name-concat legacy ".local/etc/tree-sitter")
                    (file-name-concat xdg ".local/etc/tree-sitter")))))))

(provide 'niwa-check-grammars)
;;; niwa-check-grammars.el ends here
