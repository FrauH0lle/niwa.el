;;; niwa-model-grant.el --- Process-scoped model broker grants -*- lexical-binding: t -*-

;;; Commentary:
;; Publish short-lived grants for isolated ACP processes and read the gateway's
;; authoritative accounting for their shared root allowance.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'niwa-structs)
(require 'niwa-utilities)

;; `niwa-claude-code-backend'
(declare-function niwa-claude-code-pin-model "niwa-claude-code-backend" (model))
(autoload 'niwa-claude-code-pin-model "niwa-claude-code-backend")

;; `niwa-dispatcher'
(defvar niwa-dispatcher-inbox-directory)

(defcustom niwa-model-grant-limit 2000000
  "Requested weighted-token limit per root ACP run, subject to the gateway cap."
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

(defun niwa-model-grant--socket (broker)
  "Return BROKER's local socket path, or signal on invalid input."
  (let ((path (gethash "socket" broker)))
    (unless (and (stringp path) (file-name-absolute-p path) (not (file-remote-p path)))
      (error "Invalid broker socket path"))
    path))

(defun niwa-model-grant-denials ()
  "Return broker store and advertised socket paths for the read restriction."
  (when-let* ((inbox (niwa-model-grant--inbox)))
    (let ((parent (file-name-directory inbox))
          (broker (niwa-model-grant--broker inbox)))
      (append (list (file-name-concat parent "grants")
                    (file-name-concat parent "grants-status"))
              (when broker (list (niwa-model-grant--socket broker)))))))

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
      (when-let* ((inbox (niwa-model-grant--inbox))
                  (data (niwa-model-grant--read
                         (file-name-concat (file-name-directory inbox) "grants-status"
                                           (concat allowance ".json"))
                         (ash 1 14))))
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
                  (cl-loop for (key . field) in fields append (list key (gethash field data))))))
    (error '(:state unavailable))))

(defun niwa-model-grant-budget-text (root)
  "Return ROOT's last observed budget display, without doing I/O."
  (gethash root niwa-model-grant--budget))

(defun niwa-model-grant--update-budget (root allowance requested)
  "Update ROOT's display for ALLOWANCE with REQUESTED tokens before first spend."
  (let* ((status (niwa-model-grant-status allowance))
         (state (plist-get status :state))
         (text (pcase state
                 ('nil (format "Model budget: 0 spent; %d requested" requested))
                 ('unavailable "Model budget: status unavailable")
                 (_ (format "Model budget: %s of %d weighted tokens%s"
                            (plist-get status :spent) (plist-get status :limit)
                            (pcase state
                              ('usage-unknown " (usage unknown)")
                              ('limit-reached " (spending limit reached)")
                              ('host-cap-reached " (host spending cap reached)")
                              (_ "")))))))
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

(defun niwa-model-grant--write (path record)
  "Atomically publish RECORD at PATH with an expiry 24 hours from now."
  (let ((expires (time-add (current-time) (* 24 niwa-model-grant--hour))))
    (niwa--write-file-atomically
     path (json-serialize (cons (cons 'expires_at (format-time-string "%FT%TZ" expires t)) record))
     nil #o640)))

(defun niwa-model-grant--open (directory key root record process)
  "Publish RECORD in DIRECTORY for ROOT and return the ACP process scope.
KEY identifies the replacement slot; PROCESS returns its live ACP process."
  (when-let* ((revoke (gethash key niwa-model-grant--live))) (funcall revoke))
  (let* ((nonce (niwa-model-grant--nonce))
         (path (file-name-concat directory (concat (secure-hash 'sha256 nonce) ".json")))
         (allowance (alist-get 'allowance record))
         (limit (alist-get 'limit record))
         refresh revoke opened)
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
          (niwa-model-grant--write path record)
          (setq refresh
                (run-at-time niwa-model-grant--hour niwa-model-grant--hour
                             (lambda ()
                               (when (eq revoke (gethash key niwa-model-grant--live))
                                 (let ((child (funcall process)))
                                   (if (and child (process-live-p child) (file-exists-p path))
                                       (condition-case nil
                                           (niwa-model-grant--write path record)
                                         (error (delete-process child)))
                                     (funcall revoke)))))))
          (niwa-model-grant--update-budget root allowance limit)
          (setq opened t)
          (cons (list (concat "ANTHROPIC_CUSTOM_HEADERS=X-Niwa-Run: " nonce)) revoke))
      (unless opened (funcall revoke)))))

(cl-defun niwa-model-grant-launch (root model &key session-id run-key slot)
  "Prepare grant launch fields for ROOT's allowance, pinning MODEL.
SESSION-ID defaults to ROOT's ID.  RUN-KEY is JSON data for display only.
Reuse SLOT for process replacement; by default each distinct SESSION-ID has
one slot.  Concurrent helpers on the same session need distinct slots.
Return :model, :broker-socket, and :process-scope for `niwa-acp-open'."
  (let* ((allowance (niwa-session-session-id root))
         (session-id (or session-id allowance))
         (key (cons allowance (or slot session-id)))
         (inbox (or (niwa-model-grant--inbox) (user-error "Configure the gateway inbox")))
         (directory (file-name-concat (file-name-directory inbox) "grants"))
         (broker (niwa-model-grant--broker inbox))
         (routes (and broker (gethash "routes" broker)))
         (route (and (hash-table-p routes) (gethash "model" routes)))
         (model (niwa-claude-code-pin-model model))
         (limit niwa-model-grant-limit))
    (unless (and (niwa-model-grant--allowance-p allowance)
                 (stringp session-id) (not (string-empty-p session-id))
                 (natnump limit) (<= 1 limit 1000000000000))
      (error "Invalid model grant identity or limit"))
    (unless (and (hash-table-p route) (eq t (gethash "up" route))
                 (eq t (gethash "key_configured" route)))
      (user-error "Configure and start the gateway model route"))
    (unless (and (not (file-symlink-p directory)) (file-directory-p directory)
                 (zerop (logand #o002 (file-modes directory))))
      (user-error "Provision a protected shared gateway grants directory"))
    (let ((record `((schema . 1) (session_id . ,session-id) (allowance . ,allowance)
                    (run_key . ,(or run-key :null)) (routes . ["model"])
                    (model . ,model) (limit . ,limit))))
      (list :model model :broker-socket (niwa-model-grant--socket broker)
            :process-scope (lambda (process)
                             (niwa-model-grant--open directory key root record process))))))

(provide 'niwa-model-grant)
;;; niwa-model-grant.el ends here
