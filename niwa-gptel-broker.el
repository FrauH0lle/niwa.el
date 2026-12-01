;;; niwa-gptel-broker.el --- Scoped gptel model requests -*- lexical-binding: t -*-

;;; Commentary:
;; Attach the root run's model grant at gptel's transport boundary.  Child
;; requests may use a different buffer but cannot acquire another allowance.

;;; Code:

(require 'gptel-anthropic)
(require 'gptel-openai-responses)
(require 'gptel-request)
(require 'niwa-model-grant)
(require 'niwa-structs)

(declare-function gptel-openai-oauth-p "ext:gptel-openai-oauth" (backend) t)
(defvar niwa-turn-settled-functions)
(defvar niwa-workspace-schedule-run)

(defconst niwa-gptel-broker--origin "http://niwa-broker.invalid")
(defconst niwa-gptel-broker--placeholder "niwa-broker-placeholder")
(defvar-local niwa-gptel-broker--scope nil
  "Current root turn's ((ROUTE . MODEL) SOCKET NONCE . REVOKE).")

(defun niwa-gptel-broker-oauth-p (backend)
  "Return non-nil if BACKEND uses Codex OAuth, not an API key."
  (and (fboundp 'gptel-openai-oauth-p) (gptel-openai-oauth-p backend)))

(defun niwa-gptel-broker--route (backend)
  "Return the gateway route admitted for BACKEND, or refuse it."
  (cond ((gptel-anthropic-p backend) "model")
        ((and (gptel-openai-responses-p backend) (not (niwa-gptel-broker-oauth-p backend))) "openai")
        (t (user-error "The gateway supports only gptel Anthropic Messages and OpenAI Responses API backends"))))

(defun niwa-gptel-broker-require-backend (backend)
  "Refuse unsupported BACKEND; return the reachable broker socket path."
  (let* ((route (niwa-gptel-broker--route backend))
         (url (concat niwa-gptel-broker--origin (if (equal route "model") "/v1/messages" "/v1/responses"))))
    (unless (equal (gptel-backend-url backend) url)
      (user-error "Point the backend at %s" url))
    (unless (equal (gptel-backend-key backend) niwa-gptel-broker--placeholder)
      (user-error "Use the literal niwa-broker-placeholder key in gptel; move the API key to the gateway"))
    (unless (executable-find "curl")
      (user-error "Install curl on the Emacs host for the gateway model socket"))
    (let ((socket (car (niwa-model-grant-require-ready route))))
      (condition-case nil
          (delete-process (make-network-process :name "niwa-gptel-broker-check"
                                                :family 'local :service socket
                                                :noquery t :sentinel #'ignore))
        (error (user-error "Cannot connect to the gateway model socket; check the gateway service")))
      socket)))

(defun niwa-gptel-broker--release (&optional _outcome)
  "Revoke the current buffer's grant on root turn settlement or buffer kill."
  (when-let* ((scope niwa-gptel-broker--scope))
    (setq niwa-gptel-broker--scope nil)
    (funcall (cdddr scope))))

(defun niwa-gptel-broker--root (info)
  "Return the root session requiring a broker for gptel request INFO."
  (let* ((buffer (plist-get info :buffer))
         (backend (plist-get info :backend))
         (root (niwa-session-audit-target
                (or (and (buffer-live-p buffer) (buffer-local-value 'niwa--session buffer))
                    (plist-get (plist-get info :context) :niwa-telemetry-session))))
         (owner (and root (niwa-session-root-buffer root))))
    (and root (or (niwa-session-source-text-p root)
                  (niwa-session-source-text-unattended-p root))
         (not (and (niwa-gptel-broker-oauth-p backend) (buffer-live-p owner)
                   (plist-get (buffer-local-value 'niwa-workspace-schedule-run owner) :timed-oauth)))
         root)))

(defun niwa-gptel-broker--request-backend (root backend model)
  "Prepare ROOT's grant and return a request-local BACKEND pinned to MODEL."
  (let ((buffer (niwa-session-root-buffer root)))
    (unless (buffer-live-p buffer) (user-error "The model grant's root session is closed"))
    (with-current-buffer buffer
      (let* ((socket (niwa-gptel-broker-require-backend backend))
             (route (niwa-gptel-broker--route backend))
             (identity (cons route model))
             (scope (or niwa-gptel-broker--scope
                        (let* ((launch (niwa-model-grant-launch root model :gptel-route route))
                               (scope (funcall (plist-get launch :request-scope))))
                          (add-hook 'kill-buffer-hook #'niwa-gptel-broker--release nil t)
                          (setq niwa-gptel-broker--scope
                                (cons identity (cons (plist-get launch :broker-socket) scope))))))
             (request (copy-sequence backend)))
        (unless (and (equal identity (car scope)) (equal socket (cadr scope)))
          (user-error "The model or gateway socket changed during this restricted run"))
        (setf (gptel-backend-curl-args request)
              (list "--unix-socket" socket "--noproxy" "*" "--no-location" "--retry" "0")
              (gptel-backend-header request)
              (cons (cons "X-Niwa-Run" (nth 2 scope))
                    (when (equal route "model")
                      '(("anthropic-version" . "2023-06-01")
                        ("anthropic-beta" . "extended-cache-ttl-2025-04-11")))))
        request))))

(defun niwa-gptel-broker--curl (send fsm)
  "Send gptel FSM with SEND, attaching a grant only to a restricted request."
  (let* ((info (gptel-fsm-info fsm))
         (root (niwa-gptel-broker--root info)))
    (if (not root) (funcall send fsm)
      (let ((backend (plist-get info :backend)))
        (condition-case err
            (let ((gptel-curl-extra-args nil) (gptel-proxy "") (gptel-log-level nil))
              (unwind-protect
                  (progn
                    (plist-put info :backend
                               (niwa-gptel-broker--request-backend
                                root backend (gptel--model-name (plist-get info :model))))
                    ;; Curl uses a local socket, independent of the selected buffer's directory.
                    (let ((default-directory "/"))
                      (funcall send fsm)))
                (plist-put info :backend backend)))
          (user-error
           (plist-put info :status (error-message-string err))
           (gptel--fsm-transition fsm 'ERRS)))))))

(defun niwa-gptel-broker--url (send fsm)
  "Force restricted FSM through curl; otherwise use gptel's URL SEND."
  (if (niwa-gptel-broker--root (gptel-fsm-info fsm))
      (gptel-curl-get-response fsm)
    (funcall send fsm)))

(advice-add 'gptel-curl-get-response :around #'niwa-gptel-broker--curl)
(advice-add 'gptel--url-get-response :around #'niwa-gptel-broker--url)
(with-eval-after-load 'niwa-turn
  (add-hook 'niwa-turn-settled-functions #'niwa-gptel-broker--release -90))

(provide 'niwa-gptel-broker)
;;; niwa-gptel-broker.el ends here
