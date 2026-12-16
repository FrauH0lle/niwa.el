;;; test-niwa-model-defaults.el --- Provider defaults per role -*- lexical-binding: t -*-

;;; Commentary:
;; Real gptel backends, no requests: the choice made through the settings is
;; the choice chats and delegated launches resolve to, and an unusable one is
;; rejected rather than replaced.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-model-defaults)
(require 'niwa-launch-policy)
(require 'niwa-presets)
(require 'niwa-tools)
(require 'niwa-claude-code-backend)
(require 'niwa-model-defaults-host)
(require 'niwa-collaboration-invitation)
(require 'niwa-collaboration-transport)
(require 'gptel-openai-oauth)
(require 'niwa-claude-code)

(defvar niwa-default-chat-preset)

(defmacro niwa-model-defaults-test--with-backends (&rest body)
  "Run BODY with backends a (a1 a2) and b (b1), host default a1."
  (declare (indent 0) (debug t))
  `(let* ((directory (make-temp-file "niwa-model-defaults-" t))
          (niwa-user-dir (file-name-as-directory directory))
          (niwa-model-defaults-hosted nil)
          (niwa-model-defaults--host-original nil)
          (niwa-model-defaults-changed-hook nil)
          (niwa-preset--registry niwa-preset--registry)
          (gptel--known-presets gptel--known-presets)
          (gptel--known-backends nil)
          (a (gptel-make-openai "md-a" :key "x" :models '(a1 a2)))
          (_b (gptel-make-openai "md-b" :key "x" :models '(b1)))
          (gptel-backend a)
          (gptel-model 'a1)
          (gptel-reasoning-effort nil)
          (niwa-launch-default-preset nil)
          (niwa-launch-menu nil)
          (niwa-model-defaults nil)
          (niwa-model-provider-memory nil))
     (put 'a2 :reasoning-effort '(member low high))
     (niwa-tools-register)
     (niwa--define-presets)
     (unwind-protect (progn ,@body)
       (delete-directory directory t))))

(niwa-deftest niwa-model-defaults/select-rejects-unusable-and-changes-nothing ()
  (niwa-model-defaults-test--with-backends
    (should-error (niwa-model-defaults-select 'task "md-ghost" "x") :type 'user-error)
    (should-error (niwa-model-defaults-select 'task "md-a" "nope") :type 'user-error)
    (should-error (niwa-model-defaults-select 'task "md-a" "a1" 'high) :type 'user-error)
    (should-error (niwa-model-defaults-select 'task "md-b") :type 'user-error)
    (should-error (niwa-model-defaults-select 'bogus "md-a" "a1") :type 'user-error)
    (should-not niwa-model-defaults)))

(niwa-deftest niwa-model-defaults/switching-back-restores-choice ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-select 'task "md-a" "a2" 'high)
    (niwa-model-defaults-select 'task "md-b" "b1")
    (should (equal "md-b:b1" (plist-get (niwa-model-defaults-role 'task) :provider)))
    (should (equal '(:provider "md-a:a2" :effort high)
                   (niwa-model-defaults-select 'task "md-a")))))

(niwa-deftest niwa-model-defaults/status-reports-source-and-availability ()
  (niwa-model-defaults-test--with-backends
    (should (equal '(host) (delete-dups (mapcar (lambda (r) (plist-get r :source))
                                                (niwa-model-defaults-status)))))
    (niwa-model-defaults-select 'default "md-b" "b1")
    (niwa-model-defaults-select 'worker "md-a" "a2")
    (let ((status (niwa-model-defaults-status)))
      (cl-flet ((row (role) (seq-find (lambda (r) (eq role (plist-get r :role))) status)))
        (should (eq 'default (plist-get (row 'task) :source)))
        (should (equal "md-b:b1" (plist-get (row 'chat) :provider)))
        (should (eq 'default (plist-get (row 'chat) :source)))
        (should (eq 'worker (plist-get (row 'worker) :source)))
        (should (plist-get (row 'worker) :available))))
    ;; The saved provider disappearing is reported, not replaced.
    (setq gptel--known-backends (assoc-delete-all "md-b" gptel--known-backends))
    (let ((row (seq-find (lambda (r) (eq 'chat (plist-get r :role)))
                         (niwa-model-defaults-status))))
      (should-not (plist-get row :available))
      (should (equal "md-b:b1" (plist-get row :provider)))
      (should (string-match-p "not registered" (plist-get row :reason))))))

(niwa-deftest niwa-model-defaults/launch-follows-task-and-worker-roles ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-select 'default "md-b" "b1")
    ;; No menu: the owner's defaults alone make the default preset launchable.
    (should (equal '(:preset niwa-implement :reason default
                     :provider "md-b:b1" :effort nil)
                   (niwa-launch-resolve nil)))
    (niwa-model-defaults-select 'task "md-a" "a2" 'low)
    (should (equal '(:preset niwa-implement :reason role
                     :provider "md-a:a2" :effort low)
                   (niwa-launch-resolve nil)))
    ;; The worker role applies to workload launches, not to tasks.
    (should (equal "md-b:b1" (plist-get (niwa-launch-resolve '(:workload verifier))
                                        :provider)))))

(niwa-deftest niwa-model-defaults/launch-rejects-unavailable-without-substitute ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-select 'task "md-b" "b1")
    (setq gptel--known-backends (assoc-delete-all "md-b" gptel--known-backends))
    (should (eq 'unavailable-provider
                (condition-case err (niwa-launch-resolve nil)
                  (niwa-launch-rejected (cadr err)))))
    ;; A provider outside the implied menu stays rejected.
    (niwa-model-defaults-select 'task "md-a" "a1")
    (should (eq 'unlisted-provider
                (condition-case err (niwa-launch-resolve '(:model "md-a:a2"))
                  (niwa-launch-rejected (cadr err)))))))

(niwa-deftest niwa-model-defaults/signed-out-login-provider-is-rejected ()
  (niwa-model-defaults-test--with-backends
    (let ((gptel--openai-oauth-token-file (file-name-concat directory "none.json"))
          (niwa-model-defaults-hosted t))
      (gptel-make-openai-oauth "md-login" :models '(l1))
      (should (string-match-p "Not signed in" (niwa-model-defaults-problem "md-login:l1" nil)))
      (should-error (niwa-model-defaults-select 'chat "md-login" "l1") :type 'user-error)
      ;; Registered but signed out: reported, and a launch stays rejected.
      (setq niwa-model-defaults '((task :provider "md-login:l1" :effort nil)))
      (should (string-suffix-p
               "Not signed in"
               (plist-get (seq-find (lambda (r) (eq 'task (plist-get r :role)))
                                    (niwa-model-defaults-status))
                          :reason)))
      (should (eq 'unavailable-provider
                  (condition-case err (niwa-launch-resolve nil)
                    (niwa-launch-rejected (cadr err))))))))

(niwa-deftest niwa-model-defaults/hosted-key-backend-without-a-key-is-flagged-before-launch ()
  (niwa-model-defaults-test--with-backends
    (let* ((niwa-model-defaults-hosted t)
           (niwa-collaboration-host-account--originals (make-hash-table :test #'eq))
           (niwa-collaboration-host-account-changed-hook nil)
           (keyed (gptel-make-openai "md-keyed" :key (lambda () nil) :models '(k1)))
           (local (gptel-make-openai "md-local" :key nil :models '(m1))))
      (should (equal "md-keyed:k1: No API key" (niwa-model-defaults-problem "md-keyed:k1" nil)))
      (should-error (niwa-model-defaults-select 'task "md-keyed" "k1") :type 'user-error)
      ;; A keyless local server is not key-backed, so it is not flagged.
      (should-not (niwa-model-defaults-problem "md-local:m1" nil))
      (setq niwa-model-defaults '((task :provider "md-keyed:k1" :effort nil)))
      (should (eq 'unavailable-provider
                  (condition-case err (niwa-launch-resolve nil)
                    (niwa-launch-rejected (cadr err)))))
      ;; A stored key is present, not verified: the launch is no longer blocked.
      (niwa-collaboration-host-account--set-key keyed "sk-test-0123456789")
      (should-not (niwa-model-defaults-problem "md-keyed:k1" nil))
      (should (equal "md-keyed:k1" (plist-get (niwa-launch-resolve nil) :provider)))
      (ignore local))))

(niwa-deftest niwa-model-defaults/sign-in-makes-the-only-usable-provider-the-default ()
  (niwa-model-defaults-test--with-backends
    (let* ((niwa-model-defaults-hosted t)
           (config (file-name-concat directory "claude"))
           (process-environment (cons (concat "CLAUDE_CONFIG_DIR=" config)
                                      process-environment))
           (gptel--openai-oauth-token-file (file-name-concat directory "none.json"))
           (codex (gptel-make-openai-oauth "md-codex" :models '(c1)))
           (claude (progn (setq gptel--known-backends (list (cons "md-codex" codex)))
                          (niwa-claude-code-register)))
           (niwa-auth-changed-hook '(niwa-model-defaults-host--signed-in))
           (niwa-collaboration-host-account-changed-hook nil))
      ;; The kit's default is Codex, which nobody signed in to.
      (set-default 'gptel-backend codex)
      (set-default 'gptel-model 'c1)
      (should-not (cl-some (lambda (row) (plist-get row :available))
                           (niwa-model-defaults-status)))
      (run-hook-with-args 'niwa-auth-changed-hook claude '(:status "ready"))
      (should-not niwa-model-defaults)
      ;; Signing in to Claude leaves it the only usable provider.
      (make-directory config t)
      (write-region (json-serialize
                     `(:claudeAiOauth (:refreshTokenExpiresAt
                                       ,(* 1000 (+ 3600 (floor (float-time)))))))
                    nil (file-name-concat config ".credentials.json"))
      (clrhash niwa-claude-code--login-expiry-cache)
      ;; Sign-out and a login in progress publish other states: nothing changes.
      (dolist (status '("refreshing" "login" "required" "failed"))
        (run-hook-with-args 'niwa-auth-changed-hook claude `(:status ,status)))
      (should-not niwa-model-defaults)
      (run-hook-with-args 'niwa-auth-changed-hook claude '(:status "ready"))
      (should (cl-every (lambda (row) (plist-get row :available))
                        (niwa-model-defaults-status)))
      (should (string-prefix-p "Claude Code:" (plist-get (niwa-model-defaults-role 'task)
                                                       :provider)))
      ;; A choice that already serves is left alone when another provider appears.
      (let ((chosen niwa-model-defaults))
        (gptel-make-openai "md-extra" :key "x" :models '(x1))
        (niwa-model-defaults-host--signed-in claude '(:status "ready"))
        (should (equal chosen niwa-model-defaults))))))

(niwa-deftest niwa-model-defaults/several-usable-providers-are-left-to-the-owner ()
  (niwa-model-defaults-test--with-backends
    (let ((niwa-model-defaults-hosted t)
          (niwa-collaboration-host-account--originals (make-hash-table :test #'eq))
          (gptel--openai-oauth-token-file (file-name-concat directory "none.json")))
      (set-default 'gptel-backend (gptel-make-openai-oauth "md-codex" :models '(c1)))
      (set-default 'gptel-model 'c1)
      ;; md-a and md-b both hold a key: no automatic pick.
      (niwa-model-defaults-host--adopt (cdr (assoc "md-a" gptel--known-backends)))
      (should-not niwa-model-defaults))))

(defmacro niwa-model-defaults-test--with-keyed (&rest body)
  "Run BODY, hosted, with keyless key backends md-k1 and md-k2 as the only ones.
The host default is md-k1.  Storing a key goes through the real hooks."
  (declare (indent 0) (debug t))
  `(niwa-model-defaults-test--with-backends
     (let* ((niwa-model-defaults-hosted t)
            (niwa-collaboration-host-account--originals (make-hash-table :test #'eq))
            (niwa-collaboration-host-account-changed-hook
             '(niwa-model-defaults-host--key-changed))
            (k1 (gptel-make-openai "md-k1" :key (lambda () nil) :models '(k1)))
            (k2 (gptel-make-openai "md-k2" :key (lambda () nil) :models '(k2))))
       (setq gptel--known-backends (list (cons "md-k1" k1) (cons "md-k2" k2)))
       (set-default 'gptel-backend k1)
       (set-default 'gptel-model 'k1)
       ,@body)))

(niwa-deftest niwa-model-defaults/stored-key-makes-the-only-usable-provider-the-default ()
  (niwa-model-defaults-test--with-keyed
    (should-not (plist-get (car (niwa-model-defaults-status)) :available))
    (niwa-collaboration-host-account--set-key k2 "sk-test-0123456789")
    (should (equal "md-k2:k2" (plist-get (niwa-model-defaults-role 'default) :provider)))
    (should (cl-every (lambda (row) (plist-get row :available))
                      (niwa-model-defaults-status)))))

(niwa-deftest niwa-model-defaults/key-removal-never-replaces-an-explicit-choice ()
  (niwa-model-defaults-test--with-keyed
    (niwa-collaboration-host-account--set-key k1 "sk-test-0123456789")
    (niwa-model-defaults-select 'default "md-k1" "k1")
    (niwa-collaboration-host-account--set-key k2 "sk-test-9876543210")
    ;; Clearing the chosen provider's key leaves the choice, now flagged.
    (niwa-collaboration-host-account--set-key k1 nil)
    (should (equal "md-k1:k1" (plist-get (niwa-model-defaults-role 'default) :provider)))
    (should-not (plist-get (car (niwa-model-defaults-status)) :available))
    ;; Storing another key does not replace an explicit choice either.
    (niwa-collaboration-host-account--set-key k2 "sk-test-5555555555")
    (should (equal "md-k1:k1" (plist-get (niwa-model-defaults-role 'default) :provider)))))

(niwa-deftest niwa-model-defaults-host/every-key-change-reaches-the-owner ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-test--with-room
      (let* ((niwa-model-defaults-hosted t)
             (niwa-collaboration-host-account--originals (make-hash-table :test #'eq))
             (niwa-collaboration-host-account-changed-hook
              '(niwa-model-defaults-host--key-changed niwa-model-defaults-host--broadcast))
             (keyed (gptel-make-openai "md-keyed" :key (lambda () nil) :models '(k1))))
        (niwa-model-defaults-send room 1)
        (should (= 1 (length (frames "model-defaults"))))
        (cl-flet ((available ()
                    (plist-get (seq-find (lambda (p) (equal "md-keyed" (plist-get p :backend)))
                                         (plist-get (car (frames "model-defaults")) :providers))
                               :available)))
          (should (eq :json-false (available)))
          ;; The default md-a serves, so nothing is adopted; the frame still follows.
          (niwa-collaboration-host-account--set-key keyed "sk-test-0123456789")
          (should-not niwa-model-defaults)
          (should (= 2 (length (frames "model-defaults"))))
          (should (eq t (available)))
          (niwa-collaboration-host-account--set-key keyed nil)
          (should (= 3 (length (frames "model-defaults"))))
          (should (eq :json-false (available))))))))

(niwa-deftest niwa-model-defaults/apply-chat-keeps-an-existing-choice ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-select 'chat "md-b" "b1")
    (with-temp-buffer
      (let ((session (niwa-session--create)))
        (setq-local niwa--session session)
        (niwa-model-defaults-apply-chat session 'chat)
        (should (eq 'b1 gptel-model))
        (should (equal "md-b:b1" (niwa-session-model-provider session)))))
    (with-temp-buffer
      (let ((session (niwa-session--create)))
        (setq-local niwa--session session)
        (niwa-session-set-model-provider session "md-a:a1")
        (niwa-model-defaults-apply-chat session 'chat)
        (should (eq 'a1 gptel-model))))))

(niwa-deftest niwa-model-defaults/persists-privately-and-restores ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-select 'default "md-a" "a2" 'high)
    (niwa-model-defaults-select 'task "md-b" "b1")
    (niwa-model-defaults-select 'task "md-a" "a1")
    (let ((file (file-name-concat directory "model-defaults.eld")))
      (should (= #o600 (file-modes file)))
      (let ((saved (list niwa-model-defaults niwa-model-provider-memory)))
        (setq niwa-model-defaults nil niwa-model-provider-memory nil)
        (niwa-model-defaults-restore)
        (should (equal saved (list niwa-model-defaults niwa-model-provider-memory))))
      ;; Malformed entries are dropped, not trusted.
      (with-temp-file file
        (prin1 '(:defaults ((default :provider "md-b:b1" :effort nil)
                            (bogus :provider "md-a:a1")
                            (chat :provider 7))
                 :memory ((x . y)))
               (current-buffer)))
      (niwa-model-defaults-restore)
      (should (equal '((default :provider "md-b:b1" :effort nil)) niwa-model-defaults))
      (should-not niwa-model-provider-memory)
      ;; An unreadable file, or none yet, keeps what the host configured.
      (with-temp-file file (insert "(((("))
      (should (equal '((default :provider "md-b:b1" :effort nil))
                     (niwa-model-defaults-restore)))
      (delete-file file)
      (setq niwa-model-defaults '((task :provider "md-a:a1" :effort nil)))
      (should (equal '((task :provider "md-a:a1" :effort nil))
                     (niwa-model-defaults-restore))))))

(niwa-deftest niwa-model-defaults/failed-save-changes-nothing ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-select 'task "md-a" "a1")
    (let ((niwa-user-dir (file-name-concat directory "model-defaults.eld/")))
      (should-error (niwa-model-defaults-select 'task "md-b" "b1") :type 'user-error))
    (should (equal "md-a:a1" (plist-get (niwa-model-defaults-role 'task) :provider)))))

(niwa-deftest niwa-model-defaults/hosted-claude-default-never-launches-the-pinned-provider ()
  (niwa-model-defaults-test--with-backends
    ;; A preset that pins md-a, as the desktop profile does with Codex.
    (niwa-preset--define 'md-pinned
                         '(:parents (niwa-implement)
                           :model-workloads ((verifier :provider "md-a:a1"))))
    (setq niwa-launch-default-preset 'md-pinned
          niwa-model-defaults-hosted t)
    ;; Nothing chosen: the host default is the only launchable provider.
    (should (equal '("md-a:a1") (niwa-launch-allowed-providers)))
    (should (equal "md-a:a1" (plist-get (niwa-launch-resolve '(:workload verifier))
                                        :provider)))
    (niwa-model-defaults-select 'default "md-b" "b1")
    (should (eq 'b1 (default-value 'gptel-model)))
    (should (equal '("md-b:b1") (niwa-launch-allowed-providers)))
    (should (eq 'unlisted-provider
                (condition-case err (niwa-launch-resolve '(:workload verifier))
                  (niwa-launch-rejected (cadr err)))))
    (should (eq 'unlisted-provider
                (condition-case err (niwa-launch-resolve '(:model "md-a:a1"))
                  (niwa-launch-rejected (cadr err)))))
    ;; An unpinned preset follows the owner's choice.
    (setq niwa-launch-default-preset 'niwa-implement)
    (should (equal "md-b:b1" (plist-get (niwa-launch-resolve '(:workload verifier))
                                        :provider)))
    ;; Clearing hands the host its own default back.
    (niwa-model-defaults-clear 'default)
    (should (eq 'a1 (default-value 'gptel-model)))))

(defmacro niwa-model-defaults-test--with-room (&rest body)
  "Run BODY with a fake host room: peer 1 owns it, peer 2 is a guest."
  (declare (indent 0))
  `(let* ((guests (make-hash-table :test #'eql))
          (room (list :host t :owner-token "owner-token" :guests guests :transport 'fake))
          (credential (niwa-collaboration--base64url "owner-token"))
          (niwa-model-defaults-host--rooms nil)
          (niwa-model-defaults-changed-hook '(niwa-model-defaults-host--broadcast))
          sent)
     (puthash 1 (list :owner t) guests)
     (puthash 2 (list :writable t) guests)
     (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                (lambda (_transport peer frame) (push (cons peer frame) sent) t))
               ((symbol-function 'niwa-collaboration--transport-open-p) #'always))
       (cl-labels ((handle (peer token &rest frame)
                     (niwa-model-defaults-handle
                      room peer (append (list :ownerToken token :reqId 7) frame)))
                   (frames (type)
                     (cl-loop for (_peer . f) in sent
                              when (equal type (plist-get f :t)) collect f)))
         ,@body))))

(niwa-deftest niwa-model-defaults-handle/owner-selects-and-state-follows ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-test--with-room
      (niwa-model-defaults-send room 1)
      (should (= 1 (length (frames "model-defaults"))))
      (let ((frame (car (frames "model-defaults"))))
        (should (equal '("default" "chat" "router" "task" "worker")
                       (mapcar (lambda (r) (plist-get r :role)) (plist-get frame :roles))))
        ;; Claude Code is offered once registered, so an owner can pick it.
        (should (equal '("Claude Code" "md-a" "md-b")
                       (sort (mapcar (lambda (p) (plist-get p :backend))
                                     (plist-get frame :providers))
                             #'string<))))
      (handle 1 credential :t "model-defaults-action" :action "select" :role "task"
              :provider "md-b" :model "b1" :effort "default")
      (should (eq t (plist-get (car (frames "model-defaults-action")) :ok)))
      (let ((row (seq-find (lambda (r) (equal "task" (plist-get r :role)))
                           (plist-get (car (frames "model-defaults")) :roles))))
        (should (equal "md-b:b1" (plist-get row :provider)))
        (should (equal "Set for this role" (plist-get row :explain)))
        (should (equal "md-b:b1" (plist-get (plist-get row :launch) :provider))))
      ;; An unusable choice is refused with a reason and changes nothing.
      (handle 1 credential :t "model-defaults-action" :action "select" :role "task"
              :provider "md-ghost" :model "x")
      (let ((reply (car (frames "model-defaults-action"))))
        (should (eq :json-false (plist-get reply :ok)))
        (should (string-match-p "not registered" (plist-get reply :message))))
      (should (equal "md-b:b1" (plist-get (niwa-model-defaults-role 'task) :provider)))
      (handle 1 credential :t "model-defaults-action" :action "clear" :role "task")
      (should-not (alist-get 'task niwa-model-defaults)))))

(niwa-deftest niwa-model-defaults-handle/prospective ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-test--with-room
      (let ((niwa-default-chat-preset 'implement)
            (niwa-launch-default-preset 'team) effects)
        (niwa-define-preset team :parents (niwa-implement)
          :model-workloads ((audit :provider "md-a:a2" :effort high) (plain)))
        (cl-flet ((preview (role)
                    (let ((row (seq-find (lambda (r) (equal (symbol-name role) (plist-get r :role)))
                                         (plist-get (car (frames "model-defaults")) :roles))))
                      (let ((summary (plist-get (plist-get row :launch) :summary)))
                        (should (equal summary (plist-get (niwa-launch-preview role) :summary)))
                        summary))))
          (niwa-model-defaults-send room 1)
          (niwa-model-defaults-select 'default "md-a" "a2" 'low)
          (should (string-search "niwa-implement (implement) - md-a:a2 (low effort; default)" (preview 'chat)))
          (handle 1 credential :t "model-defaults-action" :action "select" :role "worker"
                  :provider "md-b" :model "b1" :effort "default")
          (should (string-search "plain: md-b:b1 (default effort; worker)" (preview 'worker)))
          (should (string-search "audit: md-a:a2 (high effort; workload)" (preview 'worker)))
          (should (eq 'high (plist-get (niwa-launch-resolve '(:workload audit)) :effort)))
          (cl-letf (((get 'a2 :reasoning-effort) (list 'satisfies (lambda (x) (push x effects)))))
            (niwa-model-defaults-send room 1)
            (should-not effects)
            (let ((row (aref (plist-get (car (frames "model-defaults")) :roles) 0)))
              (should-not (plist-member row :available))
              (should (string-search "support unknown" (plist-get row :effective))))
            (should (string-search "md-a:a2 (unknown effort" (preview 'chat)))
            (should (string-search "audit: md-a:a2 (unknown effort" (preview 'worker)))
            (should-not effects)
            (should (plist-get (car (niwa-model-defaults-status)) :available))
            (should (memq 'low effects))
            (setq effects nil))
          (niwa-define-preset dynamic :pre (lambda () (push 'ran effects)))
          (niwa-define-preset team :parents (dynamic))
          (niwa-model-defaults-send room 1)
          (should-not effects)
          (should (string-search "unknown" (preview 'task))))))))

(niwa-deftest niwa-model-defaults-handle/refuses-guests-and-bad-tokens ()
  (niwa-model-defaults-test--with-backends
    (niwa-model-defaults-test--with-room
      (niwa-model-defaults-send room 2)
      (handle 2 credential :t "model-defaults-action" :action "select" :role "task"
              :provider "md-b" :model "b1")
      (handle 1 "wrong" :t "model-defaults-action" :action "select" :role "task"
              :provider "md-b" :model "b1")
      (should-not sent)
      (should-not niwa-model-defaults)
      (handle 1 credential :t "model-defaults-action" :action "select" :role "bogus"
              :provider "md-b" :model "b1")
      (handle 1 credential :t "model-defaults-action" :action "wipe" :role "task")
      (should (equal '(:json-false :json-false)
                     (mapcar (lambda (f) (plist-get f :ok))
                             (frames "model-defaults-action"))))
      (should-not niwa-model-defaults))))

(provide 'test-niwa-model-defaults)
;;; test-niwa-model-defaults.el ends here
