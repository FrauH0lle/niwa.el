;;; provider.el --- Host-only Codex transport -*- lexical-binding: t -*-

;;; Commentary:
;; No Niwa, tools or user init.  A single validated JSON body arrives on
;; stdin.  Only pinned gptel supplies the URL, headers and subscription auth.

;;; Code:

(require 'gptel-openai-oauth)

(defun niwa-codex--header (info)
  "Use native OAuth for INFO, adding only the host's per-trial UUID."
  (let ((id (getenv "CODEX_SESSION")))
    (unless (and id (string-match-p "\\`[0-9a-f-]\\{36\\}\\'" id))
      (error "Missing provider session"))
    (append (gptel--openai-oauth-header info) (list (cons "session-id" id)))))

(defun niwa-codex-provider ()
  "Send one subscription request from the benchmark host driver."
  (unless noninteractive (error "Batch use only"))
  (condition-case nil
      (let* ((body (json-parse-string (read-string "") :null-object :null
                                      :false-object :json-false))
             (backend (gptel-make-openai-oauth "Codex" :models '(gpt-6.3-astra)
                                               :header #'niwa-codex--header))
             (info (list :backend backend :model 'gpt-6.3-astra :stream t :data body))
             (args (gptel-curl--get-config-args info))
             (default-directory "/")
             (gptel-log-level nil))
        (unless (and (gptel-openai-oauth-p backend)
                     (equal (gptel-backend-url backend) "https://chatgpt.com/backend-api/codex/responses")
                     (eq (gptel-backend-header backend) #'niwa-codex--header)
                     (equal args gptel-curl--common-args) (string-empty-p gptel-proxy)
                     (equal (gethash "model" body) "gpt-6.3-astra")
                     (equal (gethash "effort" (gethash "reasoning" body)) "high"))
          (error "Unexpected transport"))
        ;; No browser, login or refresh side effect.  Unavailable is terminal.
        (cl-letf (((symbol-function 'gptel-openai-oauth-login) (lambda (&rest _) (error "Login required")))
                  ((symbol-function 'gptel--openai-oauth-refresh) (lambda (&rest _) (error "Refresh required"))))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (let* ((config (gptel-curl--get-config info "end"))
                   (curl (make-process
                          :name "subscription" :buffer (current-buffer) :coding 'binary
                          :connection-type 'pipe :sentinel #'ignore :stderr nil
                          :command (append '("/usr/bin/curl") args
                                           '("--no-location" "--fail" "--max-filesize" "8388608"
                                             "--config" "-" "--write-out" "")))))
              (process-send-string curl config)
              (process-send-eof curl)
              (while (process-live-p curl) (accept-process-output curl 0.1))
              (goto-char (point-min))
              (unless (and (zerop (process-exit-status curl))
                           (looking-at "HTTP/[^ ]+ 200[ \r\n]") (search-forward "\r\n\r\n" nil t))
                (error "Transport failed"))
              (let ((coding-system-for-write 'utf-8-unix))
                (princ (decode-coding-string (buffer-substring (point) (point-max))
                                             'utf-8-unix)))))))
    (error (kill-emacs 1))))

(provide 'provider)
;;; provider.el ends here
