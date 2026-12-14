;;; test-niwa-collaboration-host-account.el --- Host account controls -*- lexical-binding: t -*-
;;; Commentary:
;; Owner-only sign-in, sign-out and API-key storage in the host room, with
;; credentials checked out of every frame the host sends.
;;; Code:
(require 'helpers (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-collaboration-host-account)
(require 'niwa-collaboration-invitation)
(require 'niwa-collaboration-transport)
(require 'niwa-claude-code)
(require 'niwa-subscription-usage-provider)

(defconst niwa-host-account-test--secret "sk-test-secret-0123456789")

(defmacro niwa-host-account-test--with-room (&rest body)
  "Run BODY with isolated stores, a fake host ROOM and the frames it SENT.
Peer 1 holds the owner link, peer 2 a guest link.  The host is enrolled for
host administration, and invitations \"host-1\" (host scope) and \"ws-1\",
which is limited to a workspace, exist, both at the owner tier."
  (declare (indent 0))
  `(let* ((directory (make-temp-file "niwa-host-account-" t))
          (niwa-user-dir (file-name-as-directory directory))
          (gptel--openai-oauth-token-file (file-name-concat directory "token.json"))
          (process-environment (cons (concat "CLAUDE_CONFIG_DIR=" (file-name-concat directory "claude"))
                                     process-environment))
          (gptel--known-backends nil)
          (niwa-auth--operations (make-hash-table :test #'equal))
          (niwa-auth-changed-hook nil)
          (niwa-collaboration-host-account--rooms nil)
          (niwa-collaboration-host-account--originals (make-hash-table :test #'eq))
          (niwa-collaboration-host-account-changed-hook
           '(niwa-collaboration-host-account--broadcast))
          (guests (make-hash-table :test #'eql))
          (room (list :host t :owner-token "owner-token" :guests guests :transport 'fake))
          (credential (niwa-collaboration--base64url "owner-token"))
          sent)
     (write-region "t" nil (file-name-concat directory "host-lobby.eld"))
     (niwa-collaboration-invitation--save
      (list (list :id "host-1" :scope 'host :tier 'owner)
            (list :id "ws-1" :scope 'workspace :tier 'owner :root "/work/")))
     (add-hook 'niwa-auth-changed-hook #'niwa-collaboration-host-account--broadcast)
     (puthash 1 (list :owner t) guests)
     (puthash 2 (list :writable t) guests)
     (unwind-protect
         (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                    (lambda (_transport peer frame) (push (cons peer frame) sent) t))
                   ((symbol-function 'niwa-collaboration--transport-open-p) #'always))
           (cl-labels ((handle (&rest frame)
                       (niwa-collaboration-host-account-handle
                        room 1 (append (list :ownerToken credential :reqId 7) frame)))
                     (last-frame (type)
                       (cdr (cl-find type sent :key (lambda (s) (plist-get (cdr s) :t)) :test #'equal)))
                     (row (name)
                       (cl-find name (append (plist-get (last-frame "account") :providers) nil)
                                :key (lambda (r) (plist-get r :name)) :test #'equal)))
             ,@body))
       (delete-directory directory t))))

(niwa-deftest niwa-collaboration-host-account--providers
  (:doc "offers browser login and API-key backends, not keyless local ones")
  (niwa-host-account-test--with-room
    (setq gptel--known-backends
          (list (cons "Codex" (gptel-make-openai-oauth "Codex"))
                (cons "OpenAI" (gptel-make-openai "OpenAI" :key "x"))
                (cons "Local" (gptel-make-openai "Local" :key nil))))
    (should (equal '(("Claude Code" . login) ("Codex" . login) ("OpenAI" . api-key))
                   (sort (mapcar (lambda (p) (cons (car p) (nth 2 p)))
                                 (niwa-collaboration-host-account--providers))
                         (lambda (a b) (string< (car a) (car b))))))))

(niwa-deftest niwa-collaboration-host-account-handle/api-key
  (:doc "stores a key privately, uses it for requests and never echoes it" :quiet t)
  (niwa-host-account-test--with-room
    (let ((backend (gptel-make-openai "OpenAI" :key "configured-key")))
      (setq gptel--known-backends (list (cons "OpenAI" backend)))
      (handle :t "account-action" :action "api-key-set" :provider "OpenAI"
              :value (concat " " niwa-host-account-test--secret "\n"))
      (should (eq t (plist-get (last-frame "account-action") :ok)))
      (should (eq t (plist-get (last-frame "account") :configured)))
      (should (equal niwa-host-account-test--secret (gptel--get-api-key (gptel-backend-key backend))))
      (should (= #o600 (file-modes (file-name-concat directory "api-keys.eld"))))
      (should-not (string-search niwa-host-account-test--secret (prin1-to-string sent)))
      ;; Clearing falls back to the configured key.
      (handle :t "account-action" :action "sign-out" :provider "OpenAI")
      (should-not (niwa-collaboration-host-account-key-stored-p backend))
      (should (equal "configured-key" (funcall (gptel-backend-key backend)))))))

(niwa-deftest niwa-collaboration-host-account-handle/refusals
  (:doc "refuses non-owners, a wrong token, non-authority owners and malformed keys" :quiet t)
  (niwa-host-account-test--with-room
    (let ((backend (gptel-make-openai "OpenAI" :key "configured-key"))
          (key-frame (list :t "account-action" :reqId 7 :action "api-key-set" :provider "OpenAI"
                           :value niwa-host-account-test--secret)))
      (setq gptel--known-backends (list (cons "OpenAI" backend)))
      (niwa-collaboration-host-account-handle room 2 (append (list :ownerToken credential) key-frame))
      (niwa-collaboration-host-account-handle room 1 key-frame)
      (niwa-collaboration-host-account-handle
       room 1 (append (list :ownerToken (niwa-collaboration--base64url "other")) key-frame))
      (cl-letf (((symbol-function 'niwa-collaboration-host-authority-p) #'ignore))
        (niwa-collaboration-host-account-handle room 1 (append (list :ownerToken credential) key-frame)))
      (should-not sent)
      (should-not (niwa-collaboration-host-account-key-stored-p backend))
      (handle :t "account-action" :action "api-key-set" :provider "OpenAI" :value "two words here")
      (should (eq :json-false (plist-get (last-frame "account-action") :ok)))
      (handle :t "account-action" :action "login" :provider "OpenAI")
      (should (equal "This provider has no browser sign-in"
                     (plist-get (last-frame "account-action") :message)))
      (handle :t "account-action" :action "api-key-set" :provider "Nope" :value niwa-host-account-test--secret)
      (should-not (niwa-collaboration-host-account-key-stored-p backend)))))

(niwa-deftest niwa-collaboration-host-account-send
  (:doc "tells only owners, and pushes changes without a request" :quiet t)
  (niwa-host-account-test--with-room
    (let ((backend (gptel-make-openai-oauth "Codex")))
      (setq gptel--known-backends (list (cons "Codex" backend)))
      (niwa-collaboration-host-account-send room 2)
      (should-not sent)
      (niwa-collaboration-host-account-send room 1)
      (should (eq :json-false (plist-get (last-frame "account") :configured)))
      (niwa-auth--publish backend "login" "Authorize Codex in your browser" "https://x.test/device" "ABCD-1234")
      (let ((row (row "Codex")))
        (should (equal '("login" "ABCD-1234" "https://x.test/device")
                       (list (plist-get row :status) (plist-get row :code) (plist-get row :url)))))
      (should (cl-every (lambda (frame) (eq 1 (car frame))) sent)))))

(niwa-deftest niwa-auth-sign-out
  (:doc "deletes Codex credentials and reports signed out without exposing tokens" :quiet t)
  (niwa-host-account-test--with-room
    (let ((backend (gptel-make-openai-oauth "Codex")))
      (setq gptel--known-backends (list (cons "Codex" backend)))
      (write-region (prin1-to-string '(:access_token "access-secret" :refresh_token "refresh-secret"
                                       :expires_at 1))
                    nil gptel--openai-oauth-token-file)
      (should (niwa-auth-signed-in-p backend))
      (handle :t "account-action" :action "sign-out" :provider "Codex")
      (should-not (file-exists-p gptel--openai-oauth-token-file))
      (should-not (niwa-auth-signed-in-p backend))
      (should (equal "signed-out" (plist-get (row "Codex") :status)))
      (should-not (string-search "secret" (prin1-to-string sent)))
      ;; Nothing left to delete is still a success.
      (niwa-auth-sign-out backend))))

(defmacro niwa-host-account-test--with-co-owners (&rest body)
  "Run BODY in a host room whose multiplexed peers are invitation owners.
Peer HOST-CO came through a host-scoped invitation, WORKSPACE-CO through one
limited to a workspace, and REVOKED-CO through an invitation since closed;
each proves its invitation's own owner token, never the host link's."
  (declare (indent 0))
  `(niwa-host-account-test--with-room
     (let* ((backend (gptel-make-openai "OpenAI" :key "configured-key"))
            (host-co (+ (ash 1 32) 5))
            (workspace-co (+ (ash 2 32) 5))
            (revoked-co (+ (ash 3 32) 5)))
       (setq gptel--known-backends (list (cons "OpenAI" backend)))
       (plist-put room :transport
                  (list :mux t :subs
                        (list (list 1 :write-token "w1" :owner-token "host-co-token"
                                    :invitation "host-1" :tier 'owner)
                              (list 2 :write-token "w2" :owner-token "ws-co-token"
                                    :invitation "ws-1" :tier 'owner))))
       (puthash host-co (list :owner t :invitation "host-1") guests)
       (puthash workspace-co (list :owner t :invitation "ws-1") guests)
       (puthash revoked-co (list :owner t :invitation "host-2") guests)
       (cl-flet ((act (peer token action &rest more)
                   (niwa-collaboration-host-account-handle
                    room peer (append (list :t "account-action" :reqId 7 :ownerToken
                                            (niwa-collaboration--base64url token)
                                            :action action :provider "OpenAI")
                                      more))))
         ,@body))))

(niwa-deftest niwa-collaboration-host-account-handle/host-co-owner
  (:doc "gives a host-scoped co-owner the host owner's full authority with its own token" :quiet t)
  (niwa-host-account-test--with-co-owners
    (niwa-collaboration-host-account-send room host-co)
    (should (eq host-co (car (cl-find "account" sent :key (lambda (s) (plist-get (cdr s) :t))
                                      :test #'equal))))
    (act host-co "host-co-token" "api-key-set" :value niwa-host-account-test--secret)
    (should (eq t (plist-get (last-frame "account-action") :ok)))
    (should (niwa-collaboration-host-account-key-stored-p backend))
    (act host-co "host-co-token" "sign-out")
    (should-not (niwa-collaboration-host-account-key-stored-p backend))
    ;; Account changes are pushed to every authority holder: the host owner too.
    (should (memq 1 (mapcar #'car sent)))
    (should-not (string-search niwa-host-account-test--secret (prin1-to-string sent)))))

(niwa-deftest niwa-collaboration-host-account-handle/limited-co-owners
  (:doc "refuses workspace-limited, revoked and wrong-token co-owners and an unbound predicate" :quiet t)
  (niwa-host-account-test--with-co-owners
    (dolist (attempt `((,workspace-co "ws-co-token")        ; limited to a workspace
                       (,revoked-co "host-co-token")        ; invitation closed
                       (,host-co "wrong-token")             ; not its own proof
                       (,host-co "owner-token")))           ; the host link's token is not its own
      (act (car attempt) (cadr attempt) "api-key-set" :value niwa-host-account-test--secret))
    ;; Nor is account state sent to peers without authority.
    (niwa-collaboration-host-account-send room workspace-co)
    (niwa-collaboration-host-account-send room revoked-co)
    (should-not sent)
    (should-not (niwa-collaboration-host-account-key-stored-p backend))
    ;; Without the authority predicate nobody holds authority, the host owner included.
    (cl-letf (((symbol-function 'niwa-collaboration-host-authority-p) nil))
      (niwa-collaboration-host-account-send room 1)
      (niwa-collaboration-host-account-handle
       room 1 (list :t "account-action" :reqId 7 :ownerToken credential :action "api-key-set"
                    :provider "OpenAI" :value niwa-host-account-test--secret)))
    (should-not sent)
    (should-not (niwa-collaboration-host-account-key-stored-p backend))))

(niwa-deftest niwa-collaboration-host-account-handle/live-authority
  (:doc "reads authority live: a revoked host invitation and a workspace room's owner lose it" :quiet t)
  (niwa-host-account-test--with-co-owners
    (act host-co "host-co-token" "api-key-set" :value niwa-host-account-test--secret)
    (should (niwa-collaboration-host-account-key-stored-p backend))
    (setq sent nil)
    ;; Revoking host-1 ends its authority at once, with no reconnect.
    (niwa-collaboration-invitation--save
     (list (list :id "ws-1" :scope 'workspace :tier 'owner :root "/work/")))
    (act host-co "host-co-token" "sign-out")
    (should-not sent)
    (should (niwa-collaboration-host-account-key-stored-p backend))
    ;; On an enrolled host a workspace lobby's owner link never administers accounts.
    (plist-put room :host nil)
    (niwa-collaboration-host-account-handle
     room 1 (list :t "account-action" :reqId 7 :ownerToken credential :action "sign-out"
                  :provider "OpenAI"))
    (should-not sent)
    (should (niwa-collaboration-host-account-key-stored-p backend))))

(niwa-deftest niwa-collaboration-host-account-handle/usage
  (:doc "sends plain quota readings to the proven owner only, once every backend answered" :quiet t)
  (niwa-host-account-test--with-room
    (let* ((codex (gptel-make-openai-oauth "Codex"))
           (claude (niwa-claude-code-register))
           callbacks)
      (setq gptel--known-backends (list (cons "Codex" codex) (cons "Claude Code" claude)))
      (cl-letf (((symbol-function 'niwa-subscription-usage-provider-readings)
                 (lambda (backend callback) (push (cons backend callback) callbacks) #'ignore)))
        ;; A guest, a missing token and a wrong token get nothing, not even a fetch.
        (niwa-collaboration-host-account-handle room 2 (list :t "account-usage" :ownerToken credential))
        (niwa-collaboration-host-account-handle room 1 (list :t "account-usage"))
        (niwa-collaboration-host-account-handle
         room 1 (list :t "account-usage" :ownerToken (niwa-collaboration--base64url "other")))
        (should-not (or sent callbacks))
        (handle :t "account-usage")
        (should (= 2 (length callbacks)))
        (funcall (cdr (assq codex callbacks))
                 (list (list :quota "Codex" :window "5 hours" :used-percent 42
                             :resets "2026-12-14T15:00:00+0100"))
                 nil)
        (should-not sent)
        (funcall (cdr (assq claude callbacks)) nil "Codex login is required. Run M-x gptel-openai-oauth-login and refresh."))
      (should (equal '(1) (mapcar #'car sent)))
      (should (equal '((:name "Codex" :readings [(:quota "Codex" :window "5 hours" :usedPercent 42
                                                  :resets "2026-12-14T15:00:00+0100")])
                       (:name "Claude Code" :error "Sign in again under Account, then refresh."))
                     (append (plist-get (last-frame "account-usage") :providers) nil)))
      (should (eql 7 (plist-get (last-frame "account-usage") :reqId))))))

(niwa-deftest niwa-auth-sign-out/claude
  (:doc "runs Claude's logout asynchronously and reports its outcome" :quiet t)
  (niwa-host-account-test--with-room
    (let* ((backend (niwa-claude-code-register))
           (home (file-name-concat directory "claude"))
           (niwa-claude-code-executable (file-name-concat directory "claude-cli"))
           (credentials (file-name-concat home ".credentials.json")))
      (setq gptel--known-backends (list (cons "Claude Code" backend)))
      (make-directory home t)
      (write-region (json-serialize `(:claudeAiOauth (:refreshTokenExpiresAt ,(* 1000 (+ 3600 (floor (float-time)))))))
                    nil credentials)
      (clrhash niwa-claude-code--login-expiry-cache)
      (should (niwa-auth-signed-in-p backend))
      (write-region (format "#!/bin/sh\nrm -f %s\nexit 0\n" (shell-quote-argument credentials))
                    nil niwa-claude-code-executable)
      (set-file-modes niwa-claude-code-executable #o700)
      (niwa-auth-sign-out backend)
      (should (equal "refreshing" (plist-get (niwa-auth-state backend) :status)))
      (niwa-test--await 5 "Claude sign-out did not finish"
        (equal "required" (plist-get (niwa-auth-state backend) :status)))
      (should-not (niwa-auth-signed-in-p backend))
      ;; A failing CLI leaves a visible failure to retry.
      (write-region "#!/bin/sh\nexit 1\n" nil niwa-claude-code-executable)
      (niwa-auth-sign-out backend)
      (niwa-test--await 5 "Claude sign-out failure was not reported"
        (equal "failed" (plist-get (niwa-auth-state backend) :status))))))

(niwa-deftest niwa-auth-signed-in-p/claude-expiry
  (:doc "treats a hard-expired or absent Claude login as signed out")
  (niwa-host-account-test--with-room
    (let ((backend (niwa-claude-code-register))
          (credentials (file-name-concat directory "claude" ".credentials.json")))
      (should-not (niwa-auth-signed-in-p backend))
      (make-directory (file-name-directory credentials) t)
      (write-region (json-serialize '(:claudeAiOauth (:refreshTokenExpiresAt 1000))) nil credentials)
      (clrhash niwa-claude-code--login-expiry-cache)
      (should-not (niwa-auth-signed-in-p backend)))))

(provide 'test-niwa-collaboration-host-account)
;;; test-niwa-collaboration-host-account.el ends here
