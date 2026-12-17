;;; test-niwa-resource-info.el --- Installed Info resource tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the same pipeline as native file tools, with private Info directories.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'info)
(require 'niwa-execution)
(require 'niwa-pipeline)
(require 'niwa-resource-capf)
(require 'niwa-tools)
(require 'niwa-turn)
(require 'niwa-view)
(require 'niwa-view-composer)
(require 'niwa-view-markdown)

(defun test-niwa-info--call (success name &rest args)
  "Run NAME with ARGS and check the expected SUCCESS status."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 10 "Info operation did not settle" outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (unless (eq success (eq 'success (plist-get outcome :status)))
        (ert-fail (list name args outcome)))
      (plist-get outcome :result))))

(niwa-deftest niwa-resource-info
  (:before-each (niwa-tools-register))
  (let* ((Info-directory-list (list default-directory))
         (Info-additional-directory-list nil)
         (Info-file-completions nil)
         (Info-history-list nil)
         (manual "caf\u00e9 #?%23")
         (base "info://caf%C3%A9%20%23%3F%2523")
         (name "A/B #?%23 [*]")
         (address (concat base "/A%2FB%20%23%3F%2523%20%5B%2A%5D"))
         (text (concat "File: sample,  Node: " name "\n\nFirst needle\nSecond needle\n")))
    (with-temp-file (concat manual ".info")
      (insert "Fixture\n\x1f\nFile: sample,  Node: Top\n\nOther evidence\n\x1f\n" text))
    ,test)
  (test)
  :doc "discovery matches installed manuals without reading their contents"
  (let ((after-insert-file-functions
         (list (lambda (_)
                 (when (string-search "Other evidence" (buffer-string))
                   (ert-fail "Manual content loaded during discovery"))
                 nil))))
    (should (equal (concat "1\t" base)
                   (string-trim (test-niwa-info--call t "read" :file_path "info://")))))
  :doc "follow a manual to a reserved node name and compare its actual text"
  (let* ((listing (test-niwa-info--call t "read" :file_path base))
         (links (split-string (replace-regexp-in-string "^ *[0-9]+\t" "" listing) "\n" t)))
    (should (equal (list (concat base "/Top") address) links))
    (should (equal text (replace-regexp-in-string
                         "^ *[0-9]+\t" "" (test-niwa-info--call t "read" :file_path (cadr links))))))
  :doc "grep matches only the selected node and leads back to the exact read line"
  (let* ((result (test-niwa-info--call t "grep" :path address :pattern "needle|Other"
                                       :output_mode "content" :offset 1 :head_limit 1))
         (line (test-niwa-info--call t "read" :file_path address :offset 4 :limit 1)))
    (should (string-search (concat address ":4:Second needle") result))
    (should (equal address (string-trim (test-niwa-info--call t "grep" :path address
                                                              :pattern "Second"))))
    (should-not (string-search "First" result))
    (should (equal "4\tSecond needle\n" line))
    (should (equal "4\tneedle\n" (test-niwa-info--call t "read" :file_path address
                                                      :offset 4 :char_offset 7)))
    (should (string-search "No matches" (test-niwa-info--call t "grep" :path address
                                                             :pattern "Other")))
    (should (string-search (concat address ":2")
                           (test-niwa-info--call t "grep" :path address :pattern "needle"
                                                 :output_mode "count"))))
  :doc "glob matches decoded names, not node bodies or paths, and caps results"
  (progn
    (should (equal base (string-trim (test-niwa-info--call t "glob" :path "info://"
                                                            :pattern "caf*#*"))))
    (should (equal address (string-trim (test-niwa-info--call t "glob" :path base
                                                               :pattern "a/B*%23*"))))
    (should (string-search "No files" (test-niwa-info--call t "glob" :path base
                                                           :pattern "*needle*")))
    (with-temp-file "many.info"
      (insert "Fixture\n")
      (dotimes (n 101) (insert (format "\x1f\nFile: many,  Node: N%03d\n\n" n))))
    (let ((matches (test-niwa-info--call t "glob" :path "info://many" :pattern "**/*")))
      (should (string-search "info://many/N099" matches))
      (should (string-search "truncated" matches))
      (should-not (string-search "info://many/N100" matches))))
  :doc "Plan permits inspection but not arbitrary files, wildcard reads, broad grep or edits"
  (with-temp-buffer
    (setq-local niwa--session (niwa-session--create :name "info" :plan-mode t))
    (should (string-search "First needle" (test-niwa-info--call t "read" :file_path address)))
    (dolist (bad '("info:///etc/passwd" "info://missing/Top" "info://%2e%2e/Top"
                   "info://%2Fetc%2Fpasswd/Top" "info://x/*" "info://x/%2A"
                   "info://x//y" "info://x/%ff" "info://x/To?" "info://x/Top#q"))
      (test-niwa-info--call nil "read" :file_path bad))
    (dolist (suffix '("/top" "/Top.extra" "/Missing"))
      (let ((message (test-niwa-info--call nil "read" :file_path (concat base suffix))))
        (should (string-search (concat "read " base) message))
        (should-not (string-search default-directory message))))
    (dolist (path (list "info://" base))
      (test-niwa-info--call nil "grep" :path path :pattern "Other"))
    (test-niwa-info--call nil "grep" :path address :pattern "needle" :glob "*.md")
    (test-niwa-info--call nil "grep" :path address :pattern "needle" :type "md")
    (test-niwa-info--call nil "glob" :path address :pattern "*")
    (test-niwa-info--call nil "glob" :path base :pattern "../*")
    (test-niwa-info--call nil "apply-patch" :patch
                          (concat "*** Begin Patch\n*** Delete File: " address "\n*** End Patch"))
    (should (file-exists-p (concat manual ".info"))))
  :doc "direct guesses cannot reach an uninstalled manual through a link or a directory suffix"
  (let ((Info-directory-list (list (expand-file-name "installed"))))
    (make-directory "installed")
    (make-symbolic-link (expand-file-name (concat manual ".info")) "installed/link.info")
    (copy-file (concat manual ".info") "installed/copy.info")
    (with-temp-file "installed/figure.png.gz" (insert "not a manual"))
    (should (equal "info://copy" (string-trim (test-niwa-info--call t "glob" :pattern "*"
                                                                   :path "info://"))))
    (should (string-search "Other evidence" (test-niwa-info--call t "read" :file_path "info://copy/Top")))
    (dolist (bad '("info://link/Top" "info://copy/Top/"))
      (test-niwa-info--call nil "read" :file_path bad)))
  :doc "split manuals list node tags without opening linked bodies or accepting redirected parts"
  (let ((Info-directory-list (list (expand-file-name "installed")))
        (before (buffer-list)))
    (make-directory "installed")
    (with-temp-file "installed/split.info"
      (insert "Fixture\n\x1f\nIndirect:\nsplit.info-1: 8\n\x1f\nTag Table:\n"
              "(Indirect)\nNode: Top\1778\nRef: Aside\17740\n\x1f\nEnd Tag Table\n"))
    (let ((listing (test-niwa-info--call t "read" :file_path "info://split")))
      (should (string-search "info://split/Top" listing))
      (should-not (string-search "Aside" listing)))
    (copy-file (concat manual ".info") "installed/split.info-1")
    (should (string-search "Other evidence" (test-niwa-info--call t "read" :file_path "info://split/Top")))
    (delete-file "installed/split.info-1")
    (make-symbolic-link (expand-file-name (concat manual ".info")) "installed/split.info-1")
    (test-niwa-info--call nil "read" :file_path "info://split/Top")
    (dolist (buffer (seq-difference (buffer-list) before))
      (should-not (string-prefix-p " *info tag table*" (buffer-name buffer)))))
  :doc "cancelling selected-node grep settles once and removes the private snapshot"
  (let ((temporary-file-directory default-directory) outcomes)
    (with-temp-buffer
      (setq-local niwa--session (niwa-session--create :name "info"))
      (niwa-request-begin niwa--session)
      (unwind-protect
          (progn
            (niwa-pipeline-run-tool-outcome
             (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
             (list :path address :pattern "needle" :output_mode "content"))
            (should-not outcomes)
            (should (directory-files temporary-file-directory nil "^niwa-resource-search-"))
            (niwa-request-end)
            (niwa-execution-teardown-all)
            (should (= 1 (length outcomes)))
            (should (eq 'error (plist-get (car outcomes) :status)))
            (should (eq 'cancelled (plist-get (car outcomes) :reason)))
            (should-not (directory-files temporary-file-directory nil "^niwa-resource-search-")))
        (niwa-execution-teardown-all))))
  :doc "installed tagged manuals match Emacs Info without disturbing the current composer"
  (let ((Info-directory-list nil)
        (draft "> unsubmitted\nsecond line"))
    (info-initialize)
    (niwa-view-test--with-buffers
      (save-window-excursion
        (switch-to-buffer view-buf)
        (niwa-view-test--insert-composer-draft draft 3)
        (let ((before (current-window-configuration))
              (start (window-start)) (position (point))
              (expected (with-temp-buffer
                          (Info-mode)
                          (unwind-protect
                              (progn
                                (Info-goto-node "(elisp)Lists")
                                (should (equal "Lists" Info-current-node))
                                (buffer-substring-no-properties (point-min) (point-max)))
                            (Info-kill-buffer))))
              (history Info-history-list))
          (with-current-buffer data-buf
            (should (string-search "info://elisp/Lists"
                                   (test-niwa-info--call t "glob" :pattern "Lists" :path "info://elisp")))
            (should (equal expected (replace-regexp-in-string
                                     "^ *[0-9]+\t" ""
                                     (test-niwa-info--call t "read" :file_path "info://elisp/Lists"))))
            (test-niwa-info--call nil "read" :file_path "info://elisp/Lists.missing"))
          (should (eq history Info-history-list))
          (should (compare-window-configurations before (current-window-configuration)))
          (should (= position (point)))
          (should (= start (window-start)))
          (should (equal draft (niwa-view-composer-draft-text)))
          (should (= 3 (niwa-view-test--composer-point-offset)))))))
  :doc "Eval only follows an exact node guess with read in the caller's tool roster"
  (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session "info" default-directory)
    (let ((expression (format "(niwa-call-tool \"read\" :file_path %S :limit 1)" address)))
      (setf (niwa-session-tool-catalog niwa--session) '((("niwa" "read") . "read")))
      (should (string-search name (test-niwa-info--call t "eval" :expression expression)))
      (setf (niwa-session-tool-catalog niwa--session) '((("niwa" "glob") . "glob")))
      (let ((failure (test-niwa-info--call nil "eval" :expression expression)))
        (should (string-search "not available" failure))
        (should-not (string-search name failure)))))
  :doc "completion uses installed names and known Info completions without opening files"
  (with-temp-buffer
    (should (assoc name (Info-build-node-completions manual)))
    ;; Loading the completion implementation is not a manual read.
    (require 'niwa-resource-info)
    (let ((after-insert-file-functions
           (list (lambda (_) (ert-fail "CAPF opened content")))))
      (insert "info://caf")
      (should (member base (nth 2 (niwa-resource-capf))))
      (erase-buffer)
      (insert base "/")
      (let ((links (nth 2 (niwa-resource-capf))))
        (should (member address links))
        (should-not (member (concat base "/%2A") links)))))
  :doc "a rendered grep citation opens the selected line, not a file or web URL"
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert (test-niwa-info--call t "grep" :path address :pattern "Second"
                                    :output_mode "content"))
      (niwa-view--decorate-markdown-in-range (point-min) (point-max))
      (goto-char (point-min))
      (let ((window (selected-window)) (button (button-at (point))))
        (should button)
        (button-activate button)
        (should (eq window (selected-window)))
        (let ((shown (window-buffer (next-window))))
          (should-not (eq (current-buffer) shown))
          (unwind-protect
              (with-current-buffer shown
                (should (equal text (buffer-string)))
                (should (= (line-number-at-pos) 4)))
            (kill-buffer shown)))))))

(provide 'test-niwa-resource-info)
;;; test-niwa-resource-info.el ends here
