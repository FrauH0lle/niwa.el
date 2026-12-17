;;; test-niwa-tool-usage.el --- Subscription quota reads -*- lexical-binding: t -*-

;;; Commentary:
;; Read niwa://quotas/ through the registered tool pipeline.  Transports are
;; replaced at the HTTP and ACP boundaries; the provider's parsers stay real.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-tool-registry)
(require 'niwa-auth)
(require 'niwa-acp-text)
(require 'niwa-claude-code)
(require 'niwa-pipeline)
(require 'niwa-subscription-usage-provider)

(defconst niwa-tool-usage-test--codex
  "{\"plan_type\":\"plus\",\"email\":\"SECRET-EMAIL\",\"user_id\":\"SECRET-USER\",\"rate_limit\":{\"primary_window\":{\"used_percent\":12,\"limit_window_seconds\":18000,\"reset_at\":1800000000},\"secondary_window\":{\"used_percent\":30,\"limit_window_seconds\":604800}},\"credits\":{\"has_credits\":true,\"balance\":\"SECRET-BALANCE\",\"unlimited\":false}}"
  "Codex payload with account-bearing fields the tool must drop.")

(defconst niwa-tool-usage-test--claude
  "## Usage\n\n> Claude max subscription usage\n\n### Limits\n\n**5-hour limit** \u2014 **12%** \u00b7 Resets Oct 7, 8:00 PM UTC\n\n`\u2588\u2588\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591`\n\n**Weekly \u00b7 all models** \u2014 **40.5%**\n\n`\u2588\u2588\u2588\u2588\u2588\u2588\u2588\u2588\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591\u2591`\n\n---\n\n### This session\n\nCost: $0\n")

(defvar niwa-tool-usage-test--codex-body nil
  "Codex HTTP body to answer with; nil means `niwa-tool-usage-test--codex'.")

(defvar niwa-tool-usage-test--claude-response nil
  "Claude ACP (RESPONSE . INFO); nil means the native fixture.")

(defvar niwa-tool-usage-test--auth-error nil
  "Non-nil makes Codex readiness signal this message.")

(defvar niwa-tool-usage-test--cancelled nil
  "Transports cancelled during the current test, most recent first.")

(defun niwa-tool-usage-test--with-transports (deferred fn)
  "Call FN with HTTP and ACP transports replaced.
With DEFERRED, transports answer from a timer that their canceller cancels."
  (let ((deliver
         (lambda (name answer)
           (let ((timer (and deferred (run-at-time 0 nil answer))))
             (unless deferred (funcall answer))
             (lambda ()
               (push name niwa-tool-usage-test--cancelled)
               (when timer (cancel-timer timer)))))))
    (cl-letf (((symbol-function 'niwa-auth-assert-ready)
               (lambda (_)
                 (when niwa-tool-usage-test--auth-error
                   (user-error "%s" niwa-tool-usage-test--auth-error))))
              ((symbol-function 'gptel--openai-oauth-header)
               (lambda (_) '(("Authorization" . "Bearer SECRET-TOKEN")
                             ("ChatGPT-Account-Id" . "SECRET-ACCOUNT"))))
              ((symbol-function 'niwa-auth--http)
               (lambda (_url _data _form callback headers parse)
                 (should (equal "Bearer SECRET-TOKEN" (cdr (assoc "Authorization" headers))))
                 (funcall deliver 'codex
                          (lambda ()
                            (with-temp-buffer
                              (insert (or niwa-tool-usage-test--codex-body
                                          niwa-tool-usage-test--codex))
                              (goto-char (point-min))
                              (funcall callback (funcall parse) 200))))))
              ((symbol-function 'niwa-claude-code-usage-launch) (lambda (_) nil))
              ((symbol-function 'niwa-acp-text-request)
               (lambda (_launch prompt callback)
                 (should (equal "/usage" prompt))
                 (funcall deliver 'claude
                          (lambda ()
                            (let ((answer (or niwa-tool-usage-test--claude-response
                                              (cons niwa-tool-usage-test--claude nil))))
                              (funcall callback (car answer) (cdr answer))))))))
      (funcall fn))))

(defun niwa-tool-usage-test--call (backends current &optional delivery)
  "Read quotas with BACKENDS known and CURRENT selected.
DELIVERY may be `deferred' for timer replies or `cancel' to cancel them."
  (let ((gptel--known-backends (mapcar (lambda (b) (cons (gptel-backend-name b) b)) backends))
        outcomes)
    (niwa-tool-usage-test--with-transports
     delivery
     (lambda ()
       (niwa-skills-test--with-chat-buffer (niwa-skills-test--make-session)
         (setf (niwa-session-tool-inspections niwa--session) '((:inspect quotas)))
         (setq-local gptel-backend current gptel-model 'test-model)
         (let ((cancel (niwa-pipeline-run-tool-outcome
                        (niwa-tool-ensure "read") (lambda (value) (push value outcomes))
                        '(:file_path "niwa://quotas/"))))
           (when delivery (should-not outcomes))
           (when (eq delivery 'cancel)
             (funcall cancel)
             (accept-process-output nil 0.05))
           (niwa-test--await 5 "Quota read did not answer" outcomes)))))
    (should (length= outcomes 1))
    (if (eq delivery 'cancel)
        (should (eq 'cancelled (plist-get (car outcomes) :reason)))
      (should (eq 'success (plist-get (car outcomes) :status)))
      (plist-get (car outcomes) :result))))

(defun niwa-tool-usage-test--entries (text)
  "Parse backend records from quota TEXT, with null and false as nil."
  (cl-loop for line in (split-string text "\n")
           when (string-match "{.*}" line)
           collect (json-parse-string (match-string 0 line) :object-type 'alist :array-type 'list
                                      :null-object nil :false-object nil)))

(niwa-deftest niwa-tool-usage-read
    (:vars ((codex (gptel--make-openai-oauth :name "Codex OAuth"))
            (claude (niwa-claude-code--make-backend :name "Claude Code"))
            (niwa-tool-usage-test--codex-body nil)
            (niwa-tool-usage-test--claude-response nil)
            (niwa-tool-usage-test--cancelled nil)))
  ,test
  (test)
  :doc "current and other subscription backends yield plain quota windows"
  (let* ((other (gptel--make-openai :name "API key"))
         (text (niwa-tool-usage-test--call (list other codex claude) claude 'deferred))
         (entries (niwa-tool-usage-test--entries text)))
    (should (equal '("Claude Code" "Codex OAuth")
                   (mapcar (lambda (entry) (alist-get 'backend entry)) entries)))
    (should (equal '(t nil) (mapcar (lambda (entry) (alist-get 'current entry)) entries)))
    (should (equal '(((quota . "5-hour limit") (window . "5 hours")
                      (used_percent . 12) (resets . "Oct 7, 8:00 PM UTC"))
                     ((quota . "Weekly \u00b7 all models") (window . "7 days")
                      (used_percent . 40.5) (resets)))
                   (alist-get 'readings (car entries))))
    (should (equal `(((quota . "Codex") (window . "5 hours") (used_percent . 12)
                      (resets . ,(format-time-string "%FT%T%z" (seconds-to-time 1800000000))))
                     ((quota . "Codex") (window . "7 days") (used_percent . 30) (resets)))
                   (alist-get 'readings (cadr entries))))
    (should-not niwa-tool-usage-test--cancelled))
  :doc "the pipeline result is multibyte text, so non-ASCII quota names are valid JSON text"
  (let ((text (niwa-tool-usage-test--call (list claude) claude 'deferred)))
    (should (multibyte-string-p text))
    (should (string-match-p "Weekly · all models" text)))
  :doc "readings carry only allowlisted fields and no account, plan, session or credential"
  (let ((text (niwa-tool-usage-test--call (list codex claude) codex)))
    (should-not (string-match-p "SECRET\\|plus\\|max\\|Cost\\|session\\|credit\\|account\\|Bearer"
                                (string-replace "account-wide" "" text)))
    (let ((entries (niwa-tool-usage-test--entries text)))
      (should (= 2 (length entries)))
      (dolist (entry entries)
        (should (equal '(backend current readings) (mapcar #'car entry)))
        (should (alist-get 'readings entry))
        (dolist (reading (alist-get 'readings entry))
          (should (equal '(quota window used_percent resets) (mapcar #'car reading)))))))
  :doc "a recognized response without windows is an empty success"
  (let* ((niwa-tool-usage-test--codex-body "{\"plan_type\":\"plus\",\"rate_limit\":{}}")
         (niwa-tool-usage-test--claude-response
          (cons "## Usage\n\n> Claude pro subscription usage\n\n---\n\n### This session\nzero" nil))
         (entries (niwa-tool-usage-test--entries
                   (niwa-tool-usage-test--call (list codex claude) codex))))
    (should (equal '(((backend . "Codex OAuth") (current . t) (readings))
                     ((backend . "Claude Code") (current) (readings)))
                   entries)))
  :doc "provider failures are reported per backend"
  (let* ((niwa-tool-usage-test--claude-response
          (cons nil '(:error "Claude usage response timed out")))
         (niwa-tool-usage-test--auth-error "Bearer SECRET-TOKEN expired")
         (text (niwa-tool-usage-test--call (list codex claude) codex)))
    (let ((entries (niwa-tool-usage-test--entries text)))
      (should (string-match-p "gptel-openai-oauth-login" (alist-get 'error (car entries))))
      (should (equal "Claude usage response timed out" (alist-get 'error (cadr entries))))
      (dolist (entry entries)
        (should (equal '(backend current error) (mapcar #'car entry)))))
    (should-not (string-match-p "SECRET" text)))
  :doc "unrecognized Claude output is an error, not readings"
  (let* ((niwa-tool-usage-test--claude-response (cons "You have plenty of quota" nil))
         (entry (car (niwa-tool-usage-test--entries
                      (niwa-tool-usage-test--call (list claude) claude)))))
    (should (string-match-p "Unrecognized Claude usage output" (alist-get 'error entry)))
    (should-not (assq 'readings entry)))
  :doc "without subscription backends the tool says so"
  (let ((other (gptel--make-openai :name "API key")))
    (should (string-match-p "No Codex OAuth or Claude Code backend"
                            (niwa-tool-usage-test--call (list other) other))))
  :doc "pipeline cancellation cancels every pending retrieval and suppresses delivery"
  (progn
    (niwa-tool-usage-test--call (list codex claude) claude 'cancel)
    (should (equal '(claude codex) (sort niwa-tool-usage-test--cancelled #'string<)))))

(provide 'test-niwa-tool-usage)
;;; test-niwa-tool-usage.el ends here
