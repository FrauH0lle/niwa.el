;;; niwa-model-grant.el --- Scoped model broker grants -*- lexical-binding: t -*-

;;; Commentary:
;; Publish short-lived grants for isolated ACP processes and gptel requests.
;; Read the gateway's authoritative accounting for their shared root allowance.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'niwa-structs)
(require 'niwa-utilities)

;; `niwa-claude-code-backend'
(declare-function niwa-claude-code-pin-model "niwa-claude-code-backend" (model))
(autoload 'niwa-claude-code-pin-model "niwa-claude-code-backend")

;; `niwa-dispatcher'
(declare-function niwa-dispatcher--poll-seconds "niwa-dispatcher" (duration))
(autoload 'niwa-dispatcher--poll-seconds "niwa-dispatcher")
(defvar niwa-dispatcher-inbox-directory)

(defcustom niwa-model-grant-limit 2000000
  "Requested weighted-token limit per root run, subject to the gateway cap."
  :type 'integer :group 'niwa)

(defconst niwa-model-grant--hour 3600)
(defvar niwa-model-grant--live (make-hash-table :test #'equal))
(defvar niwa-model-grant--budget (make-hash-table :test #'eq :weakness 'key))
(defvar niwa-model-grant-budget-changed-hook nil
  "Hook called with the root session after its broker budget display changes.")

(defun niwa-model-grant--inbox ()
  "Return the configured local broker inbox, or nil if not configured."
  (when-let* ((inbox (bound-and-true-p niwa-dispatcher-inbox-directory)))
    (unless (and (file-name-absolute-p inbox) (not (file-remote-p inbox)))
      (error "The gateway inbox must be an absolute local path"))
    (directory-file-name inbox)))

(defun niwa-model-grant--read (path limit)
  "Read a single JSON object from PATH, bounded by LIMIT bytes.
Return nil only if PATH is absent."
  (when-let* ((attrs (file-attributes path)))
    (unless (and (null (file-attribute-type attrs)) (file-regular-p path)
                 (<= (file-attribute-size attrs) limit))
      (error "Invalid gateway JSON file"))
    (with-temp-buffer
      (insert-file-contents path nil 0 (1+ limit))
      (when (> (buffer-size) limit) (error "Gateway JSON exceeds its size limit"))
      (let ((object (json-parse-buffer)))
        (skip-chars-forward " \t\r\n")
        (unless (and (hash-table-p object) (eobp))
          (error "Invalid gateway JSON object"))
        object))))

(defun niwa-model-grant--broker (inbox)
  "Read the broker object in INBOX's heartbeat, if present."
  (when-let* ((data (niwa-model-grant--read (file-name-concat inbox "gateway.json") (ash 1 20)))
              (broker (gethash "broker" data)))
    (unless (hash-table-p broker) (error "Invalid broker heartbeat"))
    broker))

(defun niwa-model-grant--socket (broker &optional field)
  "Return BROKER's local socket at FIELD, defaulting to the model socket.
Signal on invalid input."
  (let ((path (gethash (or field "socket") broker)))
    (unless (and (stringp path) (file-name-absolute-p path) (not (file-remote-p path)))
      (error "Invalid broker socket path"))
    path))

(defun niwa-model-grant-require-fresh-heartbeat (&optional inbox)
  "Return the fresh local gateway heartbeat from INBOX, or signal a refusal."
  (let* ((inbox (or inbox (condition-case nil (niwa-model-grant--inbox) (error nil))
                    (user-error "Gateway inbox unavailable; configure a local niwa-dispatcher-inbox-directory")))
         (path (file-name-concat inbox "gateway.json"))
         (attrs (condition-case nil (file-attributes path) (file-error nil)))
         (data (condition-case nil (niwa-model-grant--read path (ash 1 20)) (error nil)))
         (after (condition-case nil (file-attributes path) (file-error nil)))
         (interval (and data (niwa-dispatcher--poll-seconds (gethash "poll_interval" data)))))
    (unless (and attrs after interval
                 (equal (file-attribute-file-identifier attrs) (file-attribute-file-identifier after))
                 (equal (file-attribute-modification-time attrs) (file-attribute-modification-time after))
                 (<= 0 (float-time (time-subtract (current-time) (file-attribute-modification-time attrs)))
                     (* 3 interval)))
      (user-error "Gateway heartbeat missing, invalid or stale; start or restart the gateway"))
    data))

(defun niwa-model-grant-require-ready (&optional name inbox)
  "Return healthy route NAME's (SOCKET ISOLATION) from INBOX, or refuse.
NAME defaults to the Anthropic model route."
  (let* ((broker (gethash "broker" (niwa-model-grant-require-fresh-heartbeat inbox)))
         (routes (and (hash-table-p broker) (gethash "routes" broker)))
         (route (and (hash-table-p routes) (gethash (or name "model") routes)))
         (isolation (and (hash-table-p broker) (gethash "isolation" broker))))
    (unless (and (hash-table-p route) (eq t (gethash "key_configured" route)))
      (user-error "Gateway %s key not configured; configure the gateway key file" (or name "model")))
    (unless (eq t (gethash "up" route))
      (user-error "Gateway model route is down; check the gateway service"))
    (unless (member isolation '("container" "separate_user" "same_user"))
      (user-error "Gateway isolation is invalid; configure the gateway deployment mode"))
    (list (condition-case nil (niwa-model-grant--socket broker)
            (error (user-error "Gateway model socket is invalid; configure its absolute local path")))
          isolation)))

(defun niwa-model-grant-denials ()
  "Return broker stores, the model socket and the private forge socket directory."
  (when-let* ((inbox (niwa-model-grant--inbox)))
    (let ((parent (file-name-directory inbox))
          (broker (niwa-model-grant--broker inbox)))
      (append (list (file-name-concat parent "grants")
                    (file-name-concat parent "grants-status"))
              (when broker
                (cons (niwa-model-grant--socket broker)
                      (when (gethash "forge_socket" broker)
                        (list (file-name-directory
                               (niwa-file-truename
                                (niwa-model-grant--socket broker "forge_socket")))))))))))

(defun niwa-model-grant--allowance-p (id)
  "Return non-nil if ID is valid as a broker allowance file name stem."
  (and (stringp id)
       (let ((case-fold-search nil))
         (string-match-p "\\`[A-Za-z0-9][A-Za-z0-9_-]\\{0,127\\}\\'" id))))

(defun niwa-model-grant-status (allowance)
  "Read schema-1 status for ALLOWANCE.
Return nil for absent accounting, or a plist with :state, :limit, :spent,
:in-flight, :requests, :last-request-at and the four usage counts.
A malformed or unreadable record returns (:state unavailable)."
  (unless (niwa-model-grant--allowance-p allowance) (error "Invalid broker allowance"))
  (condition-case nil
      (let* ((inbox (or (niwa-model-grant--inbox) (error "No gateway inbox")))
             (directory (file-name-concat (file-name-directory inbox) "grants-status"))
             (name (concat allowance ".json"))
             (data (niwa-model-grant--read (file-name-concat directory name) (ash 1 14))))
        (if (not data)
            (unless (and (file-accessible-directory-p directory)
                         (not (directory-files directory nil (concat "\\`" (regexp-quote name) "\\'") t 1)))
              (error "Cannot confirm absence of gateway accounting"))
          (let ((state (cdr (assoc (gethash "state" data)
                                   '(("active" . active) ("limit_reached" . limit-reached)
                                     ("usage_unknown" . usage-unknown)
                                     ("host_cap_reached" . host-cap-reached)))))
                (limit (gethash "limit" data))
                (spent (gethash "weighted_total" data))
                (in-flight (gethash "in_flight" data))
                (last (gethash "last_request_at" data))
                (fields '((:input . "input_tokens") (:output . "output_tokens")
                          (:cache-creation . "cache_creation_input_tokens")
                          (:cache-read . "cache_read_input_tokens") (:requests . "request_count"))))
            (unless (and (eq (gethash "schema" data) 1) state
                         (natnump limit) (> limit 0) (<= limit 1000000000000)
                         (numberp spent) (<= 0 spent 67000000000000)
                         (memq in-flight '(t :false)) (stringp last)
                         (cl-every (lambda (field) (natnump (gethash (cdr field) data))) fields))
              (error "Invalid broker status"))
            (append (list :state state :limit limit :spent spent :in-flight (eq in-flight t)
                          :last-request-at last)
                    (cl-loop for (key . field) in fields append (list key (gethash field data)))))))
    (error '(:state unavailable))))

(defun niwa-model-grant-stop-reason (state)
  "Return the operator-facing reason for terminal broker STATE, or nil."
  (pcase state
    ('limit-reached "spending limit reached")
    ('usage-unknown "usage unknown")
    ('host-cap-reached "host spending cap reached")))

(defun niwa-model-grant-stop-state (session)
  "Return the terminal broker state of SESSION or its allowance ID, or nil."
  (let* ((id (if (stringp session) session (niwa-session-session-id session)))
         (state (and (niwa-model-grant--allowance-p id)
                     (plist-get (niwa-model-grant-status id) :state))))
    (and (niwa-model-grant-stop-reason state) state)))

(defun niwa-model-grant-budget-text (root)
  "Return ROOT's last observed budget display, without doing I/O."
  (gethash root niwa-model-grant--budget))

(defun niwa-model-grant-billed-root (session)
  "Return SESSION's durable root if it uses broker billing."
  (let ((root (niwa-session-audit-target session)))
    (and root (niwa-session-acp-broker-model root) root)))

(defun niwa-model-grant-refresh-budget (root)
  "Read authoritative broker accounting for ROOT and return its display text."
  (niwa-model-grant--update-budget root (niwa-session-session-id root) niwa-model-grant-limit)
  (niwa-model-grant-budget-text root))

(defun niwa-model-grant--update-budget (root allowance requested)
  "Update ROOT's display for ALLOWANCE with REQUESTED tokens before first spend."
  (let* ((status (niwa-model-grant-status allowance))
         (state (plist-get status :state))
         (text (pcase state
                 ('nil (if (niwa-model-grant-billed-root root)
                           "Model budget: status unavailable"
                         (format "Model budget: 0 spent; %d requested" requested)))
                 ('unavailable "Model budget: status unavailable")
                 (_ (format "Model budget: %s of %d weighted tokens%s"
                            (plist-get status :spent) (plist-get status :limit)
                            (if-let* ((reason (niwa-model-grant-stop-reason state)))
                                (format " (%s)" reason)
                              ""))))))
    (unless (equal text (niwa-model-grant-budget-text root))
      (puthash root text niwa-model-grant--budget)
      (run-hook-with-args 'niwa-model-grant-budget-changed-hook root))))

(defun niwa-model-grant--nonce ()
  "Return a header-safe nonce with 256 bits from the OS random source."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally "/dev/urandom" nil nil 32)
    (unless (= (buffer-size) 32) (error "Short read from OS random source"))
    (base64-encode-string (buffer-string) t)))

(defun niwa-model-grant--write (path record &optional self-test)
  "Publish RECORD at PATH for 24 hours, or for one minute for SELF-TEST."
  (let ((expires (time-add (current-time) (if self-test 60 (* 24 niwa-model-grant--hour)))))
    (niwa--write-file-atomically
     path (json-serialize (cons (cons 'expires_at (format-time-string "%FT%TZ" expires t)) record))
     nil #o640)))

(defun niwa-model-grant--replace-slot (directory key hash)
  "Revoke KEY's previous grant in DIRECTORY and record replacement HASH."
  (let* ((slots (file-name-concat directory ".slots"))
         (slot (file-name-concat slots (secure-hash 'sha256 (prin1-to-string key)))))
    (make-directory slots t)
    (unless (and (not (file-symlink-p slots)) (file-accessible-directory-p slots))
      (error "Invalid model grant slot directory"))
    (when-let* ((previous (niwa-model-grant--read slot 128)))
      (let ((old (gethash "hash" previous)))
        (unless (and (stringp old) (string-match-p "\\`[[:xdigit:]]\\{64\\}\\'" old))
          (error "Invalid model grant slot"))
        (condition-case nil
            (delete-file (file-name-concat directory (concat old ".json")))
          (file-missing nil))))
    ;; A crash after this write can leave a pointer to an unpublished grant, not an orphan grant.
    (niwa--write-file-atomically slot (json-serialize `((hash . ,hash))) nil #o600)))

(defun niwa-model-grant--open (directory key root record process self-test)
  "Publish RECORD in DIRECTORY for ROOT; return (NONCE . REVOKE).
KEY identifies the replacement slot.  PROCESS, if supplied, returns the
live process.
SELF-TEST grants are never refreshed."
  (when-let* ((revoke (gethash key niwa-model-grant--live))) (funcall revoke))
  (let* ((nonce (niwa-model-grant--nonce))
         (hash (secure-hash 'sha256 nonce))
         (path (file-name-concat directory (concat hash ".json")))
         (allowance (alist-get 'allowance record))
         (limit (alist-get 'limit record))
         refresh revoke opened)
    (unless self-test (niwa-model-grant--replace-slot directory key hash))
    (unwind-protect
        (progn
          (setq revoke
                (lambda ()
                  (when (eq revoke (gethash key niwa-model-grant--live))
                    (when refresh (cancel-timer refresh))
                    (condition-case nil (delete-file path) (file-missing nil))
                    (remhash key niwa-model-grant--live)
                    (niwa-model-grant--update-budget root allowance limit))))
          (puthash key revoke niwa-model-grant--live)
          (niwa-model-grant--write path record self-test)
          (when (and process (not self-test))
            (setq refresh
                  (run-at-time niwa-model-grant--hour niwa-model-grant--hour
                               (lambda ()
                                 (when (eq revoke (gethash key niwa-model-grant--live))
                                   (let ((child (funcall process)))
                                     (if (and child (process-live-p child) (file-exists-p path))
                                         (condition-case nil
                                             (niwa-model-grant--write path record)
                                           (error (delete-process child)))
                                       (funcall revoke))))))))
          (niwa-model-grant--update-budget root allowance limit)
          (setq opened t)
          (cons nonce revoke))
      (unless opened (funcall revoke)))))

(cl-defun niwa-model-grant-launch
    (root model &key session-id run-key slot self-test checked-route gptel-route)
  "Prepare grant launch fields for ROOT's allowance, pinning MODEL.
SESSION-ID defaults to ROOT's ID.  RUN-KEY is JSON data for display only.
Reuse SLOT for process replacement; by default each distinct SESSION-ID has
one slot.  Concurrent helpers on the same session need distinct slots.
SELF-TEST grants expire quickly and budget only one nonempty request.
CHECKED-ROUTE is the route already verified by ACP preflight, if any.
Return :model, :broker-socket, and :process-scope for `niwa-acp-open'.
For GPTEL-ROUTE, return :request-scope instead; call it for (NONCE . REVOKE)."
  (when-let* ((state (niwa-model-grant-stop-state root)))
    (user-error "%s stopped: %s" (if gptel-route "gptel" "Claude Code")
                (niwa-model-grant-stop-reason state)))
  (let* ((allowance (niwa-session-session-id root))
         (session-id (or session-id allowance))
         (key (list allowance session-id slot))
         (inbox (or (niwa-model-grant--inbox) (user-error "Configure the gateway inbox")))
         (directory (file-name-concat (file-name-directory inbox) "grants"))
         (name (or gptel-route "model"))
         (route (or checked-route (niwa-model-grant-require-ready name inbox)))
         (model (if gptel-route model (niwa-claude-code-pin-model model)))
         ;; The broker lets one admitted stream finish even when it overshoots.
         (limit (if self-test 1 niwa-model-grant-limit)))
    (unless (and (niwa-model-grant--allowance-p allowance)
                 (stringp session-id) (not (string-empty-p session-id))
                 (stringp model) (not (string-empty-p model))
                 (natnump limit) (<= 1 limit 1000000000000))
      (error "Invalid model grant identity or limit"))
    (unless (and (not (file-symlink-p directory)) (file-directory-p directory)
                 (zerop (logand #o002 (file-modes directory))))
      (user-error "Provision a protected shared gateway grants directory"))
    (let ((record `((schema . 1) (session_id . ,session-id) (allowance . ,allowance)
                    (run_key . ,(or run-key :null)) (routes . [,name])
                    (model . ,model) (limit . ,limit))))
      (append (list :model model :broker-socket (car route))
              (if gptel-route
                  (list :request-scope (lambda ()
                                         (niwa-model-grant--open directory key root record nil self-test)))
                (list :process-scope
                      (lambda (process)
                        (unless (equal route (niwa-model-grant-require-ready name inbox))
                          (user-error "Gateway model route changed; rerun M-x niwa-claude-code-restricted-self-test"))
                        (pcase-let ((`(,nonce . ,revoke)
                                     (niwa-model-grant--open directory key root record process self-test)))
                          (cons (list (concat "ANTHROPIC_CUSTOM_HEADERS=X-Niwa-Run: " nonce))
                                revoke)))))))))

(provide 'niwa-model-grant)
;;; niwa-model-grant.el ends here
