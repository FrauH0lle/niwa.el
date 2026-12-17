;;; test-niwa-resource-quotas.el --- Explicit quota reads -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the public pipeline with synthetic HTTP and ACP responses.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-acp-text)
(require 'niwa-auth)
(require 'niwa-claude-code)
(require 'niwa-pipeline)
(require 'niwa-presets)
(require 'niwa-resource-capf)
(require 'niwa-tools)
(require 'niwa-view-markdown)

(defconst niwa-quota-test--body
  "{\"email\":\"PRIVATE\",\"plan_type\":\"PRIVATE\",\"rate_limit\":{\"primary_window\":{\"limit_window_seconds\":18000,\"used_percent\":0,\"reset_at\":1800000000},\"secondary_window\":{\"limit_window_seconds\":604800}}}")

(defmacro niwa-quota-test--with-chat (&rest body)
  "Run BODY with a caller and controlled subscription transports."
  (declare (indent 0))
  `(let* ((codex (gptel--make-openai-oauth :name "A/B #β%"))
          (claude (niwa-claude-code--make-backend :name "Claude"))
          (gptel--known-backends (list (cons "A/B #β%" codex) (cons "Claude" claude)))
          (link "niwa://quotas/A%2FB%20%23%CE%B2%25")
          calls)
     (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session)
       (niwa-tools-register)
       (niwa-define-preset quota-denied :tools ((:tool "read") (:tool "eval")))
       (niwa-define-preset quota-reader
         :tools ((:tool "read") (:tool "eval") (:discoverable (:inspect quotas))))
       (niwa-preset-apply 'quota-reader)
       (setq-local gptel-backend claude gptel-model 'test-model)
       (cl-letf (((symbol-function 'niwa-auth-assert-ready) #'ignore)
                 ((symbol-function 'gptel--openai-oauth-header)
                  (lambda (_) '(("ChatGPT-Account-Id" . "PRIVATE"))))
                 ((symbol-function 'niwa-auth--http)
                  (lambda (_url _data _form callback _headers parse)
                    (push 'http calls)
                    (with-temp-buffer
                      (insert niwa-quota-test--body)
                      (goto-char (point-min))
                      (funcall callback (funcall parse) 200))
                    #'ignore))
                 ((symbol-function 'niwa-claude-code-usage-launch) #'ignore)
                 ((symbol-function 'niwa-acp-text-request)
                  (lambda (_launch _prompt callback)
                    (push 'acp calls)
                    (funcall callback nil '(:error "ACP inspection response timed out"))
                    #'ignore)))
         ,@body))))

(defun niwa-quota-test--call (success name &rest args)
  "Call NAME with ARGS and expect SUCCESS; return the delivered text."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 5 "Quota operation did not settle" outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(niwa-deftest niwa-resource-quotas
    ()
  ,test
  (test)
  :doc "Exact read contacts only the named backend and preserves plain quota readings"
  (niwa-quota-test--with-chat
    (let ((text (niwa-quota-test--call t "read" :file_path link)))
      (should (equal calls '(http)))
      (should (string-search link text))
      (should-not (string-match-p "PRIVATE\\|Claude" text))
      (should (string-match "{.*}" text))
      (should (equal (json-parse-string (match-string 0 text) :object-type 'alist)
                     `((backend . "A/B #β%") (current . :false)
                       (readings . [((quota . "Codex") (window . "5 hours") (used_percent . 0)
                                     (resets . ,(format-time-string "%FT%T%z" (seconds-to-time 1800000000))))
                                    ((quota . "Codex") (window . "7 days") (used_percent . :null)
                                     (resets . :null))]))))))
  :doc "Catalog and completion lead to explicit parallel reads with a timeout beside a success"
  (niwa-quota-test--with-chat
    (let ((root (niwa-quota-test--call t "read" :file_path "niwa://"))
          answer outcomes)
      (should (string-match "niwa://quotas/" root))
      (let ((collection (match-string 0 root)))
        (dolist (pair `(("niwa://" . ,collection) (,collection . ,link)))
          (erase-buffer)
          (insert (car pair))
          (let ((capf (niwa-resource-capf)))
            (should (member (cdr pair) (all-completions (car pair) (nth 2 capf))))))
        (should-not calls)
        (cl-letf (((symbol-function 'niwa-acp-text-request)
                   (lambda (_launch _prompt callback)
                     (push 'acp calls) (setq answer callback) #'ignore)))
          (niwa-pipeline-run-tool-outcome
           (niwa-tool-get "read") (lambda (value) (push value outcomes))
           (list :file_path collection))
          (niwa-test--await 5 "Collection did not start both transports" (length= calls 2))
          (should (equal calls '(http acp)))
          (should-not outcomes)
          (with-temp-buffer (funcall answer nil '(:error "ACP inspection response timed out")))
          (funcall answer nil '(:error "Late"))
          (niwa-test--await 5 "Missing partial result" outcomes)
          (should (length= outcomes 1))
          (let ((text (plist-get (car outcomes) :result)))
            (should (eq 'success (plist-get (car outcomes) :status)))
            (should (string-search "account-wide" text))
            (should (string-search "niwa://quotas/Claude" text))
            (should (string-search "timed out" text))
            (should (string-search "7 days" text))
            (should (string-match (regexp-quote link) text))
            (setq calls nil)
            (should (string-search "5 hours" (niwa-quota-test--call
                                               t "read" :file_path (match-string 0 text))))
            (should (equal calls '(http)))))))))

(niwa-deftest niwa-resource-quota-admission
    (:doc "Unsupported operations, malformed targets and restricted callers never probe")
  (niwa-quota-test--with-chat
    (dolist (target (list "niwa://quotas/" link))
      (niwa-quota-test--call nil "glob" :pattern "*" :path target)
      (niwa-quota-test--call nil "grep" :pattern "quota" :path target)
      (niwa-quota-test--call nil "apply-patch" :patch
                             (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" target)))
    (dolist (target '("*" "%2E%2E" "Claude/" "Claude/model" "Claude?query" "#selector"
                      "%FF" "unknown" "A%252FB%20%23%CE%B2%25"))
      (niwa-quota-test--call nil "read" :file_path (concat "niwa://quotas/" target)))
    (should-not calls)
    (niwa-quota-test--call nil "read" :file_path link :pages "1")
    (niwa-quota-test--call nil "read" :file_path link :offset -1)
    (should-not calls)
    (setq-local niwa--current-request
                (niwa-request--create :origin "/root" :session niwa--session
                                      :bridge-tools '("read")
                                      :context (list :buffer (current-buffer) :tools gptel-tools)))
    (should-not (string-search "niwa://quotas/" (niwa-quota-test--call t "read" :file_path "niwa://")))
    (dolist (target (list "niwa://quotas/" link "niwa://quotas/unknown"))
      (should (string-search "denied" (niwa-quota-test--call nil "read" :file_path target))))
    (insert "niwa://quotas/")
    (should-not (niwa-resource-capf))
    (setq-local niwa--current-request nil)
    (niwa-preset-apply 'quota-denied)
    (should (string-search "denied" (niwa-quota-test--call nil "read" :file_path link)))
    (should-not calls)))

(niwa-deftest niwa-resource-quota-failure
    (:doc "Transport errors remain per backend without leaking launch or login details")
  (niwa-quota-test--with-chat
    (dolist (failure '(signal response))
      (cl-letf (((symbol-function 'niwa-acp-text-request)
                 (lambda (_launch _prompt callback)
                   (if (eq failure 'signal) (error "PRIVATE launch path")
                     (funcall callback nil '(:error "PRIVATE login details"))
                     #'ignore))))
        (let ((text (niwa-quota-test--call t "read" :file_path "niwa://quotas/")))
          (should (string-search "niwa://quotas/Claude" text))
          (should (string-search "\"error\":" text))
          (should (string-search "7 days" text))
          (should-not (string-search "PRIVATE" text)))))))

(niwa-deftest niwa-resource-quota-cancel
    (:doc "Cancel pending transports once; duplicate or late completions cannot deliver")
  (niwa-quota-test--with-chat
    (dolist (partial '(nil t))
      (let (acp http cancelled outcomes)
        (cl-letf (((symbol-function 'niwa-acp-text-request)
                   (lambda (_launch _prompt callback)
                     (setq acp callback) (lambda () (push 'acp cancelled))))
                  ((symbol-function 'niwa-auth--http)
                   (lambda (_url _data _form callback &rest _)
                     (setq http callback) (lambda () (push 'http cancelled)))))
          (let ((cancel (niwa-pipeline-run-tool-outcome
                         (niwa-tool-get "read") (lambda (value) (push value outcomes))
                         '(:file_path "niwa://quotas/"))))
            (niwa-test--await 5 "Missing quota requests" (and http acp))
            (when partial
              (funcall http nil 0)
              (funcall http nil 0)
              (should-not outcomes))
            (funcall cancel)
            (funcall cancel)
            (should (equal (sort cancelled #'string<) (if partial '(acp) '(acp http))))
            (funcall http nil 0)
            (funcall acp nil '(:error "Late"))
            (should (length= outcomes 1))
            (should (eq 'cancelled (plist-get (car outcomes) :reason)))))))))

(niwa-deftest niwa-resource-quota-revocation
    (:doc "A caller losing quota access while reading receives no late quota data")
  (niwa-quota-test--with-chat
    (let (answer outcome)
      (cl-letf (((symbol-function 'niwa-acp-text-request)
                 (lambda (_launch _prompt callback) (setq answer callback) #'ignore)))
        (niwa-pipeline-run-tool-outcome
         (niwa-tool-get "read") (lambda (value) (setq outcome value))
         '(:file_path "niwa://quotas/"))
        (niwa-test--await 5 "Missing quota request" answer)
        (should (equal '(http) calls))
        (niwa-preset-apply 'quota-denied)
        (with-temp-buffer (funcall answer nil '(:error "ACP startup timed out")))
        (niwa-test--await 5 "Missing quota denial" outcome)
        (should (eq 'error (plist-get outcome :status)))
        (should (string-search "denied" (plist-get outcome :result)))
        (should-not (string-search "used_percent" (plist-get outcome :result)))))))

(niwa-deftest niwa-resource-quota-eval
    (:doc "Live Eval reads the same bounded result and respects a reduced request roster")
  (niwa-quota-test--with-chat
    (setq-local niwa--current-request
                (niwa-request--create :origin "/root" :session niwa--session
                                      :context (list :buffer (current-buffer) :tools gptel-tools)))
    (let ((niwa-tools--current-engine
           (gptel-make-fsm :info (list :buffer (current-buffer) :tools gptel-tools
                                       :niwa-request niwa--current-request)))
          (expr (format "(niwa-call-tool \"read\" :file_path %S :offset 2 :limit 1)" link)))
      (let ((page (niwa-quota-test--call t "eval" :mode "live" :expression expr)))
        (should (string-search link page))
        (should-not (string-search "used_percent" page))
        (should (equal '(http) calls)))
      (setf (niwa-request-bridge-tools niwa--current-request) '("read"))
      (should (string-search "denied" (niwa-quota-test--call nil "eval" :mode "live" :expression expr)))
      (should (equal '(http) calls)))))

(niwa-deftest niwa-resource-quota-plan
    (:doc "Plan needs an admitted quota grant when Eval is hidden")
  (niwa-quota-test--with-chat
    (setf (niwa-session-plan-mode niwa--session) t)
    (let* ((fsm (gptel-make-fsm :info (list :buffer (current-buffer))))
           (niwa-tools--current-engine fsm))
      (dolist (grant '(nil t))
        (when grant (niwa-preset-add-session-tool '(:inspect tools)))
        (let ((roster (niwa-tools-native-roster fsm)))
          (should (equal (mapcar #'niwa-tool-name roster) '("read")))
          (setf (plist-get (gptel-fsm-info fsm) :tools) (niwa-tools-offered-providers roster)))
        (should (string-search (if grant "5 hours" "denied")
                               (niwa-quota-test--call grant "read" :file_path link)))
        (should (equal calls (and grant '(http))))))))

(niwa-deftest niwa-resource-quota-malformed
    (:doc "A malformed quota label cannot smuggle an account object into readings")
  (niwa-quota-test--with-chat
    (let ((niwa-quota-test--body
           "{\"additional_rate_limits\":[{\"limit_name\":{\"email\":\"PRIVATE\"},\"rate_limit\":{\"primary_window\":{\"used_percent\":42}}}]}"))
      (let ((text (niwa-quota-test--call t "read" :file_path link)))
        (should-not (string-search "PRIVATE" text))
        (should (string-search "\"error\":" text))))))

(niwa-deftest niwa-resource-quota-click
    (:doc "Transcript links direct the user to explicit read without probing")
  (niwa-quota-test--with-chat
    (dolist (target (list "niwa://quotas/" link))
      (erase-buffer)
      (insert target)
      (niwa-view--decorate-markdown-in-range (point-min) (point-max))
      (let ((text (error-message-string
                   (should-error (button-activate (button-at (point-min))) :type 'user-error))))
        (should (string-search (concat "read " target) text))))
    (should-not calls)))

(niwa-deftest niwa-resource-quota-ambiguous
    (:doc "Duplicate backend names cannot target one account or advertise a broken link")
  (niwa-quota-test--with-chat
    (push (cons "duplicate" (gptel--make-openai-oauth :name "A/B #β%")) gptel--known-backends)
    (niwa-quota-test--call nil "read" :file_path link)
    (insert "niwa://quotas/")
    (let ((capf (niwa-resource-capf)))
      (should (equal '("niwa://quotas/Claude") (all-completions "niwa://quotas/" (nth 2 capf)))))
    (should-not calls)
    (let ((text (niwa-quota-test--call t "read" :file_path "niwa://quotas/")))
      (should-not (string-search link text))
      (should (string-search "ambiguous" text))
      (should (string-search "7 days" text))
      (should (equal '(http http acp) calls)))))

(provide 'test-niwa-resource-quotas)
;;; test-niwa-resource-quotas.el ends here
