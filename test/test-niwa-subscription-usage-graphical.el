;;; test-niwa-subscription-usage-graphical.el --- Usage report window layout -*- lexical-binding: t -*-

;;; Commentary:

;; Opening and quitting the usage report beside two docked chats must leave
;; every chat window exactly as it was.

;;; Code:

(require 'niwa-view-composer-test-helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-view-composer-test-helpers"))
(require 'ert)
(require 'niwa-menu)
(require 'niwa-subscription-usage)
(require 'niwa-subscription-usage-provider)

(declare-function transient--emergency-exit "transient" (&optional id))

(defun niwa-subscription-usage-graphical--layout ()
  "Return each main window's buffer name and horizontal pixel edges.
Side windows, such as the returning menu, are left out."
  (delq nil (mapcar (lambda (window)
                      (unless (window-parameter window 'window-side)
                        (format "%s %d-%d" (buffer-name (window-buffer window))
                                (window-pixel-left window)
                                (+ (window-pixel-left window) (window-pixel-width window)))))
                    (window-list nil 'no-minibuf (frame-first-window)))))

(defun niwa-subscription-usage-graphical--run (data-buf view-buf how)
  "Beside DATA-BUF's VIEW-BUF and a second chat, open a surface HOW, then quit.
HOW is `direct' or `menu' for usage, or `generic' for a plain special buffer."
  (let ((second-data (generate-new-buffer "*Composer test data 2*"))
        (second-view (generate-new-buffer "*Composer test view 2*"))
        (workspace (buffer-local-value 'niwa--workspace data-buf))
        (root (buffer-local-value 'default-directory data-buf))
        (menu-key "<f9>")
        (usage-key "<f8>")
        report)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-subscription-usage-provider-fetch)
                   (lambda (_backend callback)
                     (funcall callback "Quota: 11%" nil)
                     #'ignore)))
          (with-current-buffer second-data
            (niwa--transcript-org-mode)
            (setq-local niwa--session (niwa-session-create "composer-test-2" workspace root)
                        niwa--workspace workspace
                        niwa-view--abort-function #'niwa-view-test--abort-interactions
                        default-directory root)
            (setf (niwa-session-preset-name niwa--session) 'niwa-implement)
            (niwa-session-set-root-buffer niwa--session second-data))
          (niwa-view-test--insert-data second-data "Another response.\n" 'response)
          (niwa-view--setup second-view second-data)
          (with-current-buffer second-view (niwa-view--full-rerender))
          (let ((right (split-root-window-right)))
            ;; The chat display action would reuse the first view's window.
            (set-window-buffer right second-view)
            (niwa-view-composer-display right))
          (niwa-view-composer-graphical--settle)
          (select-window (niwa-view-composer-window (get-buffer-window view-buf)))
          (niwa-view-composer-graphical--settle)
          (should (= 4 (length (window-list nil 'no-minibuf))))
          (let ((before (niwa-subscription-usage-graphical--layout)))
            (keymap-global-set menu-key #'niwa-menu)
            (keymap-global-set usage-key #'niwa-subscription-usage-show)
            (pcase how
              ('menu
               (niwa-view-composer-graphical--events
                (listify-key-sequence (kbd (concat menu-key " U")))
                'niwa-subscription-usage-show))
              ('direct
               (niwa-view-composer-graphical--events
                (listify-key-sequence (kbd usage-key))
                'niwa-subscription-usage-show))
              ('generic
               (setq report (get-buffer-create "*Usage layout stand-in*"))
               (with-current-buffer report (special-mode))
               (pop-to-buffer report)))
            (niwa-view-composer-graphical--settle)
            (unless (eq how 'generic)
              (setq report (buffer-local-value 'niwa-subscription-usage--buffer data-buf)))
            (should (eq report (window-buffer (selected-window))))
            (niwa-view-composer-graphical--keys
             "q" (if (eq how 'generic) 'quit-window 'niwa-report-quit))
            (niwa-view-composer-graphical--settle)
            (when (eq how 'menu)
              (should (get-buffer-window transient--buffer-name)))
            (should-not (get-buffer-window report))
            (should (equal before (niwa-subscription-usage-graphical--layout)))))
      (when (transient-active-prefix) (transient--emergency-exit :test))
      (keymap-global-unset menu-key t)
      (keymap-global-unset usage-key t)
      (when (buffer-live-p report) (kill-buffer report))
      (niwa-chat-discard-buffers second-data t)
      (when (buffer-live-p second-view) (kill-buffer second-view)))))

(ert-deftest niwa-subscription-usage-graphical/quit-restores-layout ()
  "Quitting usage opened directly restores both docked chat columns."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (niwa-subscription-usage-graphical--run data-buf view-buf 'direct)))

(ert-deftest niwa-subscription-usage-graphical/menu-quit-restores-layout ()
  "Quitting usage opened from the menu restores both docked chat columns."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (niwa-subscription-usage-graphical--run data-buf view-buf 'menu)))

(ert-deftest niwa-subscription-usage-graphical/generic-quit-restores-layout ()
  "Quitting any popped-up special buffer restores both docked chat columns."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (niwa-subscription-usage-graphical--run data-buf view-buf 'generic)))

(provide 'test-niwa-subscription-usage-graphical)
;;; test-niwa-subscription-usage-graphical.el ends here
