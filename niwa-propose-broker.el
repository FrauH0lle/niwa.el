;;; niwa-propose-broker.el --- Host transport for brokered proposals -*- lexical-binding: t -*-

;;; Commentary:
;; Use the isolated gateway's host-only socket; never obtain a forge token.

;;; Code:

(require 'json)
(require 'niwa-forge)
(require 'niwa-model-grant)
(require 'seq)
(require 'subr-x)

(defcustom niwa-propose-broker-forges nil
  "Forge instances whose proposal publisher has been cut over to the broker.
Name the built-in GitHub as \"github.com\" and a GitLab instance by its
`niwa-forge-instances' name.  Enable an entry only after verifying that the
Emacs user cannot read the gateway's credential volume.  An unavailable
broker never falls back to the Emacs publisher for a listed instance."
  :type '(repeat string)
  :group 'niwa)

(defun niwa-propose-broker-p (&optional instance)
  "Return non-nil when proposals on INSTANCE use the broker.
INSTANCE defaults to the built-in GitHub instance."
  (member (if (member instance '(nil "github")) (niwa-forge-web-host niwa-forge-default-kind) instance)
          (default-value 'niwa-propose-broker-forges)))

(defun niwa-propose-broker-instance-field (instance)
  "Return the contract's instance field for INSTANCE; absence means GitHub."
  (unless (member instance '(nil "github")) (list :instance instance)))

(defun niwa-propose-broker--socket (&optional instance field)
  "Return the healthy forge route for INSTANCE on the isolated gateway.
For a GitLab instance the gateway must hold its credential and advertise the
same kind and base URL as this host's binding.  FIELD names the heartbeat
list of instances holding that credential: \"instances\" (propose, the
default) or \"apply_instances\" (merge and operate).  Signal an error otherwise."
  (let* ((data (niwa-model-grant-require-fresh-heartbeat))
         (broker (gethash "broker" data))
         (socket (and broker (gethash "forge_socket" broker)))
         (routes (and broker (gethash "routes" broker)))
         (forge (and routes (gethash "forge" routes)))
         (binding (and instance (niwa-forge-instance-binding instance)))
         (source (and binding (hash-table-p (gethash "sources" data)) (gethash instance (gethash "sources" data)))))
    (unless (and forge (eq t (gethash "up" forge))
                 (if (member instance '(nil "github"))
                     (eq t (gethash "key_configured" forge))
                   (and (equal (cadr binding) "gitlab") (hash-table-p source)
                        (equal (gethash "kind" source) "gitlab")
                        (equal (niwa-forge-canonical-base-url (gethash "base_url" source)) (nth 2 binding))
                        (seq-contains-p (gethash (or field "instances") forge) instance)))
                 (member (gethash "isolation" broker) '("container" "separate_user"))
                 (stringp socket) (file-name-absolute-p socket) (not (file-remote-p socket)))
      (error "The isolated gateway's proposal route is unavailable"))
    socket))

(defun niwa-propose-broker--request (socket method path &optional payload nonce id)
  "Call METHOD PATH on SOCKET with JSON PAYLOAD and optional NONCE and ID.
Return (HTTP-STATUS . JSON) or nil.  Never log transport output."
  (let ((default-directory temporary-file-directory)
        (coding-system-for-read 'utf-8-unix) (coding-system-for-write 'utf-8-unix))
    (condition-case nil
        (with-temp-buffer
          (when payload (insert (json-serialize payload)))
          (when (eq 0 (apply #'call-process-region (point-min) (point-max)
                             "curl" t (list t nil) nil
                             (append (list "-q" "--silent" "--max-time" "100"
                                           "--max-filesize" "1048576" "--noproxy" "*"
                                           "--unix-socket" socket "--request" method
                                           "--write-out" "\n%{http_code}")
                                     (when payload '("-H" "Content-Type: application/json" "--data-binary" "@-"))
                                     (when nonce (list "-H" (concat "X-Niwa-Run: " nonce)))
                                     (when id (list "-H" (concat "X-Niwa-Operation: " id)))
                                     (list (concat "http://niwa.invalid" path)))))
            (goto-char (point-max))
            (when (re-search-backward "\n\\([0-9][0-9][0-9]\\)\\'" nil t)
              (let ((status (string-to-number (match-string 1))))
                (delete-region (point) (point-max))
                (goto-char (point-min))
                (cons status (json-parse-buffer :false-object :false))))))
      (error nil))))

(defun niwa-propose-broker-read (repository kind &rest fields)
  "Read the typed KIND for REPOSITORY, with additional plist FIELDS.
The instance is the current `niwa-forge-binding'."
  (let ((instance (car niwa-forge-binding)))
    (condition-case nil
        (pcase (niwa-propose-broker--request
                (niwa-propose-broker--socket instance) "POST" "/v1/forge/read"
                (append (list :schema 1 :kind kind) (niwa-propose-broker-instance-field instance)
                        (list :repository repository) fields))
          (`(200 . ,(and data (pred hash-table-p))) data))
      (error nil))))

(defun niwa-propose-broker-apply-check (instance repository)
  "Read the gateway's GitLab merge and operate token facts for REPOSITORY.
INSTANCE must be advertised with that token.  Return the facts, or nil when
the gateway cannot answer."
  (condition-case nil
      (pcase (niwa-propose-broker--request
              (niwa-propose-broker--socket instance "apply_instances") "POST" "/v1/forge/read"
              (list :schema 1 :kind "apply_check" :instance instance :repository repository))
        (`(200 . ,(and data (pred hash-table-p))) data))
    (error nil)))

(defun niwa-propose-broker-with-grant (operation function)
  "Call FUNCTION with the socket and a fresh forge-only grant for OPERATION."
  (let* ((instance (plist-get operation :instance))
         (socket (niwa-propose-broker--socket instance))
         (inbox (niwa-model-grant--inbox))
         (directory (file-name-concat (file-name-directory inbox) "grants"))
         (nonce (niwa-model-grant--nonce))
         (kind (plist-get operation :kind))
         (id (plist-get operation :operation_id))
         (path (file-name-concat directory (concat (secure-hash 'sha256 nonce) ".json")))
         (scope (append (niwa-propose-broker-instance-field instance)
                        (when instance (list :destination (nth 2 (niwa-forge-instance-binding instance))))
                        (list :repository (plist-get operation :repository) :thread (plist-get operation :thread)
                              :branch (plist-get operation :branch) :head (plist-get operation :head)
                              :operations (vector kind)))))
    (when (equal kind "push") (setq scope (plist-put scope :lease (plist-get operation :lease))))
    (unless (and (file-directory-p directory) (not (file-symlink-p directory))
                 (zerop (logand (file-modes directory) #o002)))
      (error "Gateway grants directory is unavailable or unprotected"))
    (unwind-protect
        (progn
          (niwa--write-file-atomically
           path (json-serialize `(:schema 1 :session_id ,id :allowance ,id :run_key ,id :routes ["forge"]
                                  :expires_at ,(format-time-string "%FT%TZ" (time-add nil 240) t)
                                  :forge ,scope)) nil #o640)
          (funcall function socket nonce))
      (when (file-exists-p path) (delete-file path)))))

(defun niwa-propose-broker-operation (operation write &optional push)
  "Submit OPERATION if WRITE is non-nil, else only retrieve its receipt.
For a Git push, call PUSH with socket, grant nonce and operation ID first."
  (niwa-propose-broker-with-grant
   operation
   (lambda (socket nonce)
     (let* ((id (plist-get operation :operation_id))
            (kind (plist-get operation :kind))
            (git (equal kind "push"))
            (response
             (if git
                 (progn
                   (when write (funcall push socket nonce id))
                   (niwa-propose-broker--request socket "GET" "/v1/forge/git/receipt" nil nonce id))
               (niwa-propose-broker--request socket "POST"
                                            (if write "/v1/forge/operations" "/v1/forge/receipt") operation nonce)))
            (receipt (cdr response)))
       (when (and (eq (car response) 200) (hash-table-p receipt)
                  (equal (gethash "schema" receipt) 1) (equal (gethash "operation_id" receipt) id)
                  (equal (gethash "kind" receipt) kind)
                  (equal (gethash "instance" receipt) (plist-get operation :instance))
                  (equal (gethash "thread" receipt) (plist-get operation :thread))
                  (equal (gethash "repository" receipt) (downcase (plist-get operation :repository)))
                  (member (gethash "outcome" receipt) '("done" "not_done" "outcome_unknown" "collision")))
         receipt)))))

(defun niwa-propose-broker--close (process _event)
  "Close PROCESS's peer once PROCESS exits."
  (when (not (process-live-p process))
    (when-let* ((peer (process-get process 'peer)))
      (when (process-live-p peer) (delete-process peer)))))

(defun niwa-propose-broker--forward (process chunk)
  "Forward binary CHUNK to PROCESS's fixed peer."
  (when-let* ((peer (process-get process 'peer)))
    (when (process-live-p peer) (process-send-string peer chunk))))

(defun niwa-propose-broker--socks (client chunk)
  "Accept a CHUNK of Git's SOCKS5 handshake to niwa.invalid:80 from CLIENT.
The requested name is not resolved and there is no general proxy route."
  (let* ((bytes (concat (process-get client 'pending) chunk))
         (greeted (process-get client 'greeted))
         (request "\5\1\0\3\14niwa.invalid\0\120")
         (size (if greeted (length request) (if (< (length bytes) 2) 2 (+ 2 (aref bytes 1))))))
    (cond
     ((< (length bytes) size) (process-put client 'pending bytes))
     ((if greeted (not (string-prefix-p request bytes))
        (or (/= (aref bytes 0) 5) (not (string-search "\0" (substring bytes 2 size)))))
      (delete-process client))
     (t
      (process-put client 'pending nil)
      (let ((rest (substring bytes size)))
        (if greeted
            (condition-case nil
                (let ((peer (make-network-process :name "niwa-forge-git" :family 'local
                                                  :service (process-get client 'forge-socket)
                                                  :coding 'binary :noquery t
                                                  :filter #'niwa-propose-broker--forward
                                                  :sentinel #'niwa-propose-broker--close)))
                  (process-put peer 'peer client)
                  (process-put client 'peer peer)
                  (set-process-filter client #'niwa-propose-broker--forward)
                  (process-send-string client "\5\0\0\1\0\0\0\0\0\0")
                  (niwa-propose-broker--forward client rest))
              (error (delete-process client)))
          (process-put client 'greeted t)
          (process-send-string client "\5\0")
          (unless (string-empty-p rest) (niwa-propose-broker--socks client rest))))))))

(defun niwa-propose-broker-with-git (socket nonce id function)
  "Call FUNCTION with Git environment for SOCKET, NONCE and operation ID.
Git supports a Unix SOCKS proxy but not direct Unix HTTP; use a private
adapter that can connect only to this broker socket."
  (let* ((directory (make-temp-file "niwa-git-" t))
         (path (file-name-concat directory "git.sock"))
         server clients)
    (unwind-protect
        (progn
          (setq server
                (make-network-process
                 :name "niwa-forge-git-adapter" :family 'local :server t :service path
                 :coding 'binary :noquery t :filter #'niwa-propose-broker--socks
                 :sentinel #'niwa-propose-broker--close
                 :log (lambda (_server client _message)
                        (push client clients)
                        (process-put client 'forge-socket socket))))
          (funcall function
                   (list "GIT_CONFIG_COUNT=5" "GIT_CONFIG_KEY_0=http.proxy"
                         (concat "GIT_CONFIG_VALUE_0=socks5h://localhost" path)
                         "GIT_CONFIG_KEY_1=http.extraHeader" (concat "GIT_CONFIG_VALUE_1=X-Niwa-Run: " nonce)
                         "GIT_CONFIG_KEY_2=http.extraHeader" (concat "GIT_CONFIG_VALUE_2=X-Niwa-Operation: " id)
                         "GIT_CONFIG_KEY_3=http.followRedirects" "GIT_CONFIG_VALUE_3=false"
                         "GIT_CONFIG_KEY_4=credential.helper" "GIT_CONFIG_VALUE_4="
                         "NO_PROXY=" "no_proxy=")))
      (dolist (process (cons server clients))
        (when (and process (process-live-p process)) (delete-process process)))
      (delete-directory directory t))))

(provide 'niwa-propose-broker)
;;; niwa-propose-broker.el ends here
