;;; test-niwa-preset-resource.el --- Passive launch discovery -*- lexical-binding: t -*-

;;; Commentary:
;; Compare the public catalogs with offline choices, not provider readiness.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-execution-spool-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-spool-test-support"))
(require 'gptel)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-presets)
(require 'niwa-menu)
(require 'niwa-view)
(require 'niwa-view-markdown)

(defun niwa-preset-resource-test--read (address &optional session &rest options)
  "Read ADDRESS for SESSION with OPTIONS."
  (plist-get (apply #'test-niwa-spool--tool session 'read address options) :result))

(niwa-deftest niwa-preset-resource-execute ()
  ,test
  (test)
  :doc "follow a registered preset, not an arbitrary gptel prompt"
  (let ((niwa-preset--registry nil) (gptel--known-presets nil) effects)
    (gptel-make-preset 'foreign :description "private foreign")
    (niwa-define-preset Lab/a
      :description "Offline review" :system "private system"
      :post (lambda () (push 'ran effects)))
    (let ((root (niwa-preset-resource-test--read "niwa://")))
      (should (string-match "niwa://presets/" root))
      (let ((catalog (niwa-preset-resource-test--read (match-string 0 root))))
        (should (string-match "niwa://presets/Lab%2Fa" catalog))
        (let ((page (niwa-preset-resource-test--read (match-string 0 catalog))))
          (should (string-search "Offline review" page))
          (should-not (string-search "private" (concat catalog page)))
          (should-not effects))))
    (niwa-define-preset mixed :parents (foreign))
    (should (string-search "unknown" (niwa-preset-resource-test--read "niwa://presets/mixed")))
    (should-error (niwa-preset-resource-test--read "niwa://presets/foreign")
                  :type 'niwa-resource-unavailable))
  :doc "match decoded names and cite the paged listing without opening prompts"
  (let ((niwa-preset--registry nil) (gptel--known-presets nil)
        (root "niwa://presets/") (link "niwa://presets/Lab%2F%CF%80"))
    (eval `(niwa-define-preset ,(intern "Lab/\u03c0") :description "Offline review" :system "private") t)
    (cl-flet ((search (op &rest args)
                (plist-get (apply #'test-niwa-spool--tool nil op root args) :result)))
      (should (equal (concat link "\n") (search 'glob :pattern "lab/*")))
      (should (string-search "π - Offline" (niwa-preset-resource-test--read link nil :char_offset 4 :limit 1)))
      (should (string-search link (search 'grep :pattern "review")))
      (should (string-search "No matches" (search 'grep :pattern "private")))
      (let ((hit (search 'grep :pattern "review" :output_mode "content")))
        (should (string-match "niwa://presets/:\\([0-9]+\\):\\(.+\\)" hit))
        (should (string-search (match-string 2 hit)
                               (niwa-preset-resource-test--read
                                root nil :offset (string-to-number (match-string 1 hit)) :limit 1))))
      (should-error (search 'grep :pattern "review" :type "elisp") :type 'niwa-resource-error))
    (dolist (op '(glob grep apply-patch))
      (should-error (niwa-resource-prepare op link nil) :type 'niwa-resource-error))
    (dolist (bad '("a/" "a/b" "%2E%2E" "%ZZ"))
      (should-error (niwa-preset-resource-test--read (concat root bad)) :type 'niwa-resource-error))))

(niwa-deftest niwa-preset-resource-cancel ()
  (with-temp-buffer
    (niwa-tools-register)
    (let* ((root (make-temp-file "niwa-presets-" t))
           (temporary-file-directory (file-name-as-directory root)) results)
      (unwind-protect
          (let ((cancel (niwa-pipeline-run-tool-outcome
                         (niwa-tool-ensure "grep") (lambda (value) (push value results))
                         '(:path "niwa://presets/" :pattern "review"))))
            (should (directory-files-recursively root "entries\\'"))
            (funcall cancel)
            (niwa-test--await 10 "Preset search did not settle and clean up"
              (and results (not (directory-files root nil "^niwa-"))))
            (should (equal (mapcar (lambda (row) (plist-get row :reason)) results) '(cancelled))))
        (delete-directory root t)))))

(niwa-deftest niwa-preset-resource-chats
  (:doc "prospective chat defaults follow the configured action, not the live buffer")
  (niwa-coordination-test--with-workspace
    (let ((niwa-model-defaults '((router :provider "co-test:co-main")))
          (niwa-default-chat-preset 'review)
          (niwa-action-preset-alist '((review . future))))
      (niwa-define-preset future :parents (niwa-implement) :model 'co-other)
      (with-current-buffer (niwa-coordination-chat workspace)
        (should (equal "co-test:co-main" (niwa-model-current-provider-label)))
        (should (eq 'future (niwa-session-preset-name niwa--session)))
        (let ((page (niwa-preset-resource-test--read "niwa://presets/" niwa--session)))
          (should (string-search "New chat: future (review) - co-test:co-other (default effort; preset)" page))
          (should (string-search "New workspace chat: future (review) - co-test:co-main (default effort; router)" page)))
        (setq niwa-model-defaults '((default :provider "co-test:co-other")))
        (should (string-search "New workspace chat: future (review) - co-test:co-other (default effort; default)"
                               (niwa-preset-resource-test--read "niwa://presets/future" niwa--session)))
        (should (equal "co-test:co-main" (niwa-model-current-provider-label)))
        (save-window-excursion
          (let ((niwa-menu-preset-report-buffer-name (generate-new-buffer-name " *test report*")))
            (unwind-protect
                (progn
                  (with-current-buffer (niwa-view--ensure (current-buffer))
                    (call-interactively #'niwa-menu--open-preset-report))
                  (with-current-buffer niwa-menu-preset-report-buffer-name
                    (should (string-search "Current session: future · co-test:co-main" (buffer-string)))
                    (should (string-search "New workspace chat: future (review) - co-test:co-other" (buffer-string)))))
              (when (get-buffer niwa-menu-preset-report-buffer-name)
                (kill-buffer niwa-menu-preset-report-buffer-name)))))
        (should-not payloads)))))

(niwa-deftest niwa-preset-resource-link
  (:doc "A rendered preset citation opens the catalog and its encoded link opens the actual preset")
  (let ((niwa-preset--registry nil) (gptel--known-presets nil) buffers)
    (niwa-define-preset Lab/a :description "Fixture")
    (niwa-define-preset Another)
    (unwind-protect
        (save-window-excursion
          (with-temp-buffer
            (switch-to-buffer (current-buffer))
            (insert "niwa://presets/:2:Fixture")
            (niwa-view--decorate-markdown-in-range (point-min) (point-max))
            (button-activate (button-at (point-min)))
            (push (window-buffer (next-window)) buffers)
            (with-current-buffer (car buffers)
              (should (looking-at "niwa://presets/Lab%2Fa"))
              (button-activate (button-at (point))))
            (push (window-buffer (next-window)) buffers)
            (with-current-buffer (car buffers)
              (should (string-prefix-p "Lab/a - Fixture" (buffer-string))))))
      (mapc #'kill-buffer (delete-dups buffers)))))

(provide 'test-niwa-preset-resource)
;;; test-niwa-preset-resource.el ends here
