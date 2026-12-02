;;; niwa-collaboration-host.el --- Owner-only host overview -*- lexical-binding: t; -*-

;;; Commentary:

;; A separately revocable collaboration room for the owner.  A workspace
;; lobby cannot dispatch host frames or start another workspace's lobby.

;;; Code:

(require 'json)
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-owner)
(require 'niwa-collaboration-transport)
(require 'niwa-propose-checks)
(require 'niwa-utilities)
(require 'niwa-workspace)
(require 'rx)

(defcustom niwa-collaboration-host-projects-root nil
  "Existing local directory for projects cloned through the host overview.
Nil disables cloning.  Use a directory controlled by the Emacs host owner."
  :type '(choice (const :tag "Cloning disabled" nil) directory)
  :group 'niwa)

(defvar niwa-collaboration-host--room nil
  "The running host overview room, or nil.")

(defun niwa-collaboration-host--credentials-path ()
  "Return the path to the host room credentials."
  (file-name-concat niwa-user-dir "host-link"))

(defun niwa-collaboration-host--open-lobby (root)
  "Return ROOT's lobby, starting it only if still recorded."
  (unless (member root (niwa-collaboration-lobby--intended))
    (user-error "This lobby is not recorded; start it in Emacs first"))
  (or (gethash root niwa-collaboration-lobby--lobbies)
      (progn
        (unless (and (file-directory-p root)
                     (equal root (niwa-workspace-root (niwa-workspace-for-directory root))))
          (user-error "This workspace is no longer available"))
        (niwa-collaboration-lobby-start root))))

(defun niwa-collaboration-host--send-overview (room peer)
  "Send ROOM's project and notice snapshots to owner PEER."
  (let ((roots (niwa-collaboration-lobby--intended)))
    (niwa-collaboration--transport-send
     (plist-get room :transport) peer
     (list :t "host-overview" :host (niwa-collaboration-host-display-label) :timeZone (niwa-host-time-zone)
           :cloneEnabled (if niwa-collaboration-host-projects-root t :json-false)
           :ownerDevices (if (niwa-collaboration-host--device-socket) t :json-false) :projects
           (vconcat
            (mapcar (lambda (root)
                      (let ((lobby (gethash root niwa-collaboration-lobby--lobbies)))
                        (list :id root :project (or (plist-get lobby :project)
                                                    (file-name-nondirectory (directory-file-name root)))
                              :running (if lobby t :json-false))))
                    roots))))
    (niwa-collaboration-lobby--send-notices room peer (vconcat roots))))

(defun niwa-collaboration-host--open (room peer frame)
  "Open FRAME's recorded lobby for owner PEER in ROOM alone."
  (when-let* ((req (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p req)))
    (let ((result (condition-case err
                      (list :ok t :link
                            (plist-get (niwa-collaboration-host--open-lobby (plist-get frame :id)) :link-owner))
                    (user-error (list :ok :json-false :message (cadr err)))
                    (inhibited-interaction (list :ok :json-false :message niwa-collaboration-needs-host-message))
                    (error
                     (niwa-diagnostic-warning 'global 'niwa (error-message-string err))
                     (list :ok :json-false :message "Could not open this lobby; check Emacs")))))
      (niwa-collaboration--transport-send
       (plist-get room :transport) peer (append (list :t "host-open" :reqId req) result)))))

(defun niwa-collaboration-host--clone-target (url)
  "Validate URL and return its fresh destination under the host projects root."
  (unless niwa-collaboration-host-projects-root
    (user-error "Cloning is disabled on this host"))
  (unless (file-name-absolute-p niwa-collaboration-host-projects-root)
    (user-error "The host projects directory must be an absolute path"))
  (let ((case-fold-search nil))
    (unless (and (stringp url) (<= (length url) 2048)
                 (string-match-p
                  (rx string-start "https://" (any "a-zA-Z0-9") (* (any "a-zA-Z0-9.-"))
                      (? ":" (repeat 1 5 digit))
                      (+ "/" (any "a-zA-Z0-9") (* (any "a-zA-Z0-9._-"))) string-end)
                  url))
      (user-error "Enter a direct HTTPS Git URL without credentials or URL parameters")))
  (let* ((root (expand-file-name niwa-collaboration-host-projects-root))
         (name (string-remove-suffix ".git" (file-name-nondirectory url))))
    (unless (and (not (file-remote-p root)) (file-directory-p root))
      (user-error "The host projects directory is not available"))
    (when (> (length name) 255)
      (user-error "The project name in the URL is too long"))
    (let ((target (file-name-concat (file-truename root) name)))
      (when (or (file-exists-p target) (file-symlink-p target))
        (user-error "A project named %s already exists" name))
      target)))

(defun niwa-collaboration-host--clone-upstream (url)
  "Match URL against host-configured forges, never against a checkout."
  (when-let* ((canonical (niwa-forge-canonical-base-url url)))
    (let ((length 0) targets)
      (dolist (name (delete-dups (cons "github" (mapcar #'car niwa-forge-instances))))
        (when-let* ((binding (niwa-forge-instance-binding name))
                    (prefix (concat (nth 2 binding) "/"))
                    ((string-prefix-p prefix canonical))
                    (path (string-remove-suffix ".git" (substring canonical (length prefix))))
                    ((niwa-forge-repository-p (niwa-forge-instance-kind name) path)))
          (when (> (length prefix) length)
            (setq length (length prefix) targets nil))
          (when (= (length prefix) length)
            (push (cons name path) targets))))
      (and (not (cdr targets)) (car targets)))))

(defun niwa-collaboration-host--clone-auth (instance url)
  "Return child-only Git config for URL's owner credential on INSTANCE."
  (when-let* ((instance)
              (kind (niwa-forge-instance-kind instance))
              ((or (not (eq kind 'gitlab)) (require 'niwa-forge-gitlab)))
              (login (plist-get (plist-get (niwa-forge-instance instance) :owner-credential) :user))
              ((niwa-forge-login-p kind login))
              (token (niwa-propose--credential login t instance)))
    (list "GIT_CONFIG_COUNT=1" (concat "GIT_CONFIG_KEY_0=http." url ".extraHeader")
          (concat "GIT_CONFIG_VALUE_0=Authorization: Basic "
                  (base64-encode-string (concat login ":" token) t)))))

(defun niwa-collaboration-host--clone-auth-failure-p (diagnostic)
  "Return non-nil if Git DIAGNOSTIC could indicate a private repository."
  (string-match-p "prompts disabled\\|Authentication failed\\|not found\\|\\(?:HTTP \\|error: \\)40[134]"
                  diagnostic))

(defun niwa-collaboration-host--clone-error (diagnostic)
  "Describe Git clone DIAGNOSTIC without echoing remote-controlled text."
  (cond
   ((string-match-p "HTTP 30[12378]\\|error: 30[12378]" diagnostic)
    "The forge returned a redirect; enter the final HTTPS Git URL")
   ((niwa-collaboration-host--clone-auth-failure-p diagnostic)
    "Repository not found or access denied; check the URL and host forge credentials")
   ((string-match-p "certificate\\|SSL\\|TLS" diagnostic)
    "Git could not establish a trusted HTTPS connection to the forge")
   (t "Git could not clone the repository; check the URL and host connectivity")))

(defun niwa-collaboration-host--publish-checkout (checkout target)
  "Move CHECKOUT to reserved TARGET without replacing any existing path."
  ;; mkdir reserves the name atomically, even against a concurrent local clone.
  (make-directory target)
  (unwind-protect
      (progn (rename-file checkout target t)
             (setq target nil))
    (when target (delete-directory target))))

(defun niwa-collaboration-host--prepare-checkout (checkout git)
  "Install the host's local files and exclusions in CHECKOUT using GIT."
  (let* ((default-directory (file-name-as-directory checkout))
         (excludes (append '("/AGENTS.local.md" "/.xdg/" "/.niwa/lobby"
                             "/.niwa/lobby-push-*" "/.niwa/shared/")
                           niwa-workspace--generated-state-excludes))
         (paths (mapcar (lambda (path) (substring path 1)) excludes))
         (source (file-name-concat niwa-user-dir "host-project-instructions.md")))
    (with-temp-buffer
      (unless (and (zerop (apply #'call-process git nil t nil "ls-files" "--" paths))
                   (bobp))
        (user-error "The repository tracks paths reserved for local host state")))
    (make-directory ".git/info" t)
    (write-region (concat "\n" (string-join excludes "\n") "\n") nil
                  ".git/info/exclude" 'append 'silent)
    (with-temp-buffer
      (let ((probes (mapcar (lambda (path) (string-replace "*" "fixture.json" path)) paths)))
        (insert (string-join probes "\n") "\n")
        (unless (and (zerop (call-process-region (point-min) (point-max) git t t nil
                                                 "check-ignore" "--stdin"))
                     (equal probes (split-string (buffer-string) "\n" t)))
          (user-error "The repository's Git ignore rules expose local host state"))))
    (when (file-exists-p source)
      (copy-file source "AGENTS.local.md"))))

(defun niwa-collaboration-host--clone-finish (staging target upstream git environment)
  "Install STAGING's checkout at TARGET and start its lobby.
UPSTREAM is the host-approved proposal binding, or nil.  Use GIT with the
isolated ENVIRONMENT when checking the checkout."
  (let* ((cloned nil)
         (checkout (file-name-concat staging "checkout")))
    (condition-case err
        (progn
          (let ((process-environment environment))
            (niwa-collaboration-host--prepare-checkout checkout git))
          (niwa-collaboration-host--publish-checkout checkout target)
          (setq cloned t)
          (let* ((root (file-name-as-directory target))
                 (binding-file (niwa-propose-workspace-provisioned-file root)))
            (unless (equal root (niwa-workspace-root (niwa-workspace-for-directory root)))
              (error "Checkout is not a workspace"))
            (when (or upstream (file-exists-p binding-file))
              (niwa--write-private-data-file binding-file upstream))
            (niwa-collaboration-lobby--set-intended root t t)
            (list :status "done" :link
                  (plist-get (niwa-collaboration-lobby-start root) :link-owner))))
      (user-error (list :status "failed" :message (cadr err)))
      (file-already-exists (list :status "failed" :message "The project path already exists"))
      (error
       (niwa-diagnostic-warning 'global 'niwa (error-message-string err))
       (list :status "failed" :message
             (if cloned "Project cloned, but its lobby could not be opened; check Emacs"
               "Git cloned the repository, but could not install the checkout; check Emacs"))))))

(defun niwa-collaboration-host--clone-transfer (git url staging target upstream reply)
  "Preflight URL, then use GIT to clone into STAGING and install at TARGET.
UPSTREAM identifies the allowed credential scope; report completion via REPLY."
  (let* ((instance (car upstream))
         (ca (plist-get (niwa-forge-instance instance) :ca-bundle))
         (command (append (list git "-c" "protocol.allow=never" "-c" "protocol.https.allow=always"
                                "-c" "http.followRedirects=false" "-c" "http.lowSpeedLimit=1"
                                "-c" "http.lowSpeedTime=60" "-c" "core.hooksPath=/dev/null")
                          (when ca (list "-c" (concat "http.sslCAInfo=" ca)))))
         ;; Do not inherit credentials, URL rewrites, filters, or proxies.
         (environment (list (concat "PATH=" (getenv "PATH")) (concat "HOME=" staging)
                            (concat "XDG_CONFIG_HOME=" staging) "LC_ALL=C"
                            "GIT_CONFIG_NOSYSTEM=1" "GIT_CONFIG_GLOBAL=/dev/null"
                            "GIT_TERMINAL_PROMPT=0")))
    (cl-labels
        ((finish (result)
           (delete-directory staging t)
           (funcall reply result))
         (start (clone auth)
           (let ((default-directory (file-name-as-directory staging))
                 (process-environment (append auth environment))
                 (diagnostic ""))
             (make-process
              :name "niwa-host-clone" :noquery t :connection-type 'pipe
              :command (append command
                               (if clone
                                   (append (list "clone" "--quiet" "--template=")
                                           ;; Git's unshallow depth forbids dumb HTTP object alternates.
                                           (when auth '("--depth=2147483647" "--no-single-branch"))
                                           (list "--" url "checkout"))
                                 (list "ls-remote" "--" url)))
              :filter (lambda (_proc chunk)
                        (setq diagnostic (concat diagnostic chunk))
                        (when (> (length diagnostic) 8192)
                          (setq diagnostic (substring diagnostic -8192))))
              :sentinel
              (lambda (proc _event)
                (when (memq (process-status proc) '(exit signal))
                  (condition-case nil
                      (cond
                       ((zerop (process-exit-status proc))
                        (if clone
                            (finish (niwa-collaboration-host--clone-finish staging target upstream git environment))
                          (start t auth)))
                       ((and (not clone) (not auth)
                             (niwa-collaboration-host--clone-auth-failure-p diagnostic)
                             (setq auth (niwa-collaboration-host--clone-auth instance url)))
                        (start nil auth))
                       (t (finish (list :status "failed"
                                        :message (niwa-collaboration-host--clone-error diagnostic)))))
                    (error (finish '(:status "failed" :message "Could not finish Git clone; check Emacs"))))))))))
      (start nil nil))))

(defun niwa-collaboration-host--clone (room peer frame)
  "Clone FRAME's URL and reply only to the requesting owner PEER of ROOM."
  (when-let* ((req (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p req)))
    (let* ((owner (niwa-collaboration--owner room peer))
           (reply (lambda (fields)
                    (when (and (eq room niwa-collaboration-host--room)
                               (eq owner (niwa-collaboration--owner room peer)))
                      (niwa-collaboration--transport-send
                       (plist-get room :transport) peer
                       (append (list :t "host-clone" :reqId req) fields)))))
           (url (plist-get frame :url))
           staging started)
      (unwind-protect
          (condition-case err
              (let* ((target (niwa-collaboration-host--clone-target url))
                     (git (or (executable-find "git") (user-error "Git is not installed on this host")))
                     (upstream (niwa-collaboration-host--clone-upstream url))
                     (default-directory (file-name-directory target)))
                (setq staging (make-temp-file (expand-file-name ".niwa-clone-") t))
                (niwa-collaboration-host--clone-transfer git url staging target upstream reply)
                (setq started t)
                (funcall reply '(:status "pending")))
            (user-error (funcall reply (list :status "failed" :message (cadr err))))
            (error
             (niwa-diagnostic-warning 'global 'niwa (error-message-string err))
             (funcall reply '(:status "failed" :message "Could not start Git clone; check Emacs"))))
        (when (and staging (not started)) (delete-directory staging t))))))

(defun niwa-collaboration-host--device-socket ()
  "Return the configured local gateway carrier socket when present."
  (when-let* ((socket (getenv "NIWA_OWNER_DEVICE_SOCKET"))
              ((file-name-absolute-p socket))
              ((not (file-remote-p socket)))
              ((file-exists-p socket)))
    socket))

(defun niwa-collaboration-host--device-request-p (request)
  "Accept only REQUEST fields used by the gateway's device carrier."
  (when (proper-list-p request)
    (let ((fields (pcase (plist-get request :action)
                    ("state" '(:action))
                    ("request" '(:action :key))
                    ("bootstrap" '(:action :key :challenge :proof))
                    ("prepare-remove" '(:action :key :signer))
                    ("submit-sign" '(:action :payload :signer :proof))
                    ((or "add" "remove") '(:action :key :signer :challenge :proof))))
          (action (plist-get request :action)))
      (and fields
           (equal (length request) (* 2 (length fields)))
           (seq-every-p
            (lambda (field)
              (let ((value (plist-get request field)))
                (pcase field
                  (:action t)
                  (:payload (and (stringp value) (<= 1 (string-bytes value) 4096)))
                  (_ (and (stringp value)
                          (= (length value)
                             (pcase field
                               ((or :key :signer) 87)
                               (:challenge 43)
                               (:proof (if (equal action "bootstrap") 43 86))))
                          (string-match-p "\\`[A-Za-z0-9_-]+\\'" value))))))
            fields)))))

(defun niwa-collaboration-host--device-result (output status)
  "Read the bounded gateway reply from OUTPUT with curl STATUS."
  (let* ((body (with-current-buffer output
                 (goto-char (point-min))
                 (ignore-errors (json-parse-buffer :array-type 'array))))
         (error-body (and (hash-table-p body) (gethash "error" body))))
    (if (and (eql status 0) (hash-table-p body) (not error-body))
        (list :ok t :result body)
      (list :ok :json-false :message
            (pcase (and (eql status 22) (hash-table-p error-body) (gethash "type" error-body))
              ("bootstrap_refused" "Enrollment code was refused. Get a fresh code on the server shell.")
              ("no_enrolled_device" "No device is enrolled. Start enrollment on the server shell.")
              ("device_proof_refused" "Device approval expired or was refused. Refresh and compare again.")
              ("approval_refused" "Signing request refused or expired. Ask for a fresh approval.")
              ("mandate_unsupported" (gethash "message" error-body "Signed mandates are not supported."))
              ("workflow_not_ready" (gethash "message" error-body "The workflow is not ready for dispatch."))
              ("device_conflict" "Device state changed. Refresh and try again.")
              ("device_limit" "Device limit reached. Remove an old device or wait for pending requests to expire.")
              (_ "Owner device gateway unavailable or request refused. Refresh to try again."))))))

(defun niwa-collaboration-host--device-command (socket action)
  "Return the bounded curl command for ACTION on the owner device SOCKET."
  (list "curl" "-q" "--silent" "--fail-with-body" "--max-time"
        (if (member action '("prepare-sign" "mandate-status" "mandate-resume")) "30" "5")
        "--max-filesize" "65536" "--noproxy" "*" "--unix-socket" socket
        "-H" "Content-Type: application/json" "--data-binary" "@-"
        "http://localhost/v1/owner/device"))

(defun niwa-collaboration-host-mandate-call (action &optional selector)
  "Send local mandate ACTION for SELECTOR and return the gateway result.
Signal a user error on refusal or unavailability."
  (let ((socket (or (niwa-collaboration-host--device-socket)
                    (user-error "Configure NIWA_OWNER_DEVICE_SOCKET on the execution host")))
        (default-directory temporary-file-directory)
        (coding-system-for-read 'utf-8-unix)
        (coding-system-for-write 'utf-8-unix))
    (with-temp-buffer
      (insert (json-serialize (append (list :action action) (when selector (list :payload selector)))))
      (let* ((command (niwa-collaboration-host--device-command socket action))
             (status (condition-case nil
                         (apply #'call-process-region (point-min) (point-max)
                                (car command) t (list t nil) nil (cdr command))
                       (file-error nil)))
             (result (niwa-collaboration-host--device-result (current-buffer) status)))
        (unless (eq t (plist-get result :ok))
          (user-error "%s" (plist-get result :message)))
        (plist-get result :result)))))

(defun niwa-collaboration-host--device-fetch (socket request reply)
  "Send REQUEST to SOCKET using a bounded local process; call REPLY once."
  (let ((output (generate-new-buffer " *niwa-owner-device*")) process
        (default-directory temporary-file-directory))
    (condition-case nil
        (progn
          (setq process
                (make-process
                 :name "niwa-owner-device" :buffer output :noquery t
                 :connection-type 'pipe :coding 'utf-8-unix
                 :command (niwa-collaboration-host--device-command socket (plist-get request :action))
                 :sentinel (lambda (proc _event)
                             (when (and (memq (process-status proc) '(exit signal))
                                        (buffer-live-p output))
                               (let ((result (niwa-collaboration-host--device-result
                                              output (process-exit-status proc))))
                                 (kill-buffer output)
                                 (funcall reply result))))))
          (process-send-string process (json-serialize request))
          (process-send-eof process))
      (error
       (when (buffer-live-p output)
         (kill-buffer output)
         (when process (delete-process process))
         (funcall reply (list :ok :json-false :message "Could not reach the owner device gateway.")))))))

(defun niwa-collaboration-host--owner-device (room peer frame)
  "Carry FRAME for owner PEER of ROOM, with no enrollment authority of its own."
  (when-let* ((req (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p req)))
    (let* ((guest (niwa-collaboration--guest room peer))
           (request (plist-get frame :request))
           (socket (niwa-collaboration-host--device-socket))
           (raw (and (proper-list-p request) (equal "submit-sign" (plist-get request :action))
                     (plist-get request :payload)))
           (card (plist-get room :signed-card))
           (approvals (plist-get room :forge-approvals))
           (approval (and raw approvals (gethash raw approvals)))
           (reply (lambda (result)
                    (when (and (eq t (plist-get result :ok)) card (equal (car card) raw))
                      (when (eq card (plist-get room :signed-card))
                        (setf (plist-get room :signed-card) nil))
                      (condition-case err
                          (funcall (cdr card) (car card))
                        (user-error
                         (setq result (list :ok :json-false :message (error-message-string err))))
                        (error
                         (niwa-diagnostic-warning 'global 'niwa (error-message-string err))
                         (setq result (list :ok :json-false :message "Could not attach the signed mandate; check Emacs.")))))
                    (when (and (eq room niwa-collaboration-host--room)
                               (eq guest (niwa-collaboration--guest room peer)))
                      (niwa-collaboration--transport-send
                       (plist-get room :transport) peer
                       (append (list :t "owner-device" :reqId req) result))))))
      (cond
       ((not (and socket (niwa-collaboration-host--device-request-p request)))
        (funcall reply (list :ok :json-false :message "Owner device request invalid or gateway not configured.")))
       (approval
        (remhash raw approvals)
        (condition-case err
            (funcall approval raw (plist-get request :signer) (plist-get request :proof) reply)
          (user-error (funcall reply (list :ok :json-false :message (error-message-string err))))
          (error
           (niwa-diagnostic-warning 'global 'niwa (error-message-string err))
           (funcall reply (list :ok :json-false :message "Could not start the approved forge operation.")))))
       ((and raw (equal "approval" (plist-get (ignore-errors (json-parse-string raw :object-type 'plist)) :kind)))
        (funcall reply (list :ok :json-false :message "This approval is no longer current. Open the notice again.")))
       ((and raw (not (equal (car card) raw))
             (equal "mandate" (ignore-errors (plist-get (json-parse-string raw :object-type 'plist) :kind))))
        (funcall reply (list :ok :json-false :message "This mandate card is no longer current. Offer it again from Standing Jobs.")))
       (t (niwa-collaboration-host--device-fetch socket request reply))))))

(defun niwa-collaboration-host-offer-approval (peer payload &optional reply signed)
  "Prepare typed approval PAYLOAD for owner PEER, or all host owners if nil.
Return non-nil if started.  Call optional REPLY with the preparation result.
Call SIGNED with canonical payload, signer, proof and reply callback; the
forge consumes the proof at the write, not the device endpoint."
  (when-let* ((room niwa-collaboration-host--room)
              (peers (seq-filter (lambda (id) (niwa-collaboration--owner room id))
                                 (if peer (list peer) (hash-table-keys (plist-get room :guests)))))
              (guests (mapcar (lambda (id) (cons id (niwa-collaboration--guest room id))) peers))
              (socket (niwa-collaboration-host--device-socket)))
    (niwa-collaboration-host--device-fetch
     socket (list :action "prepare-sign" :payload payload)
     (lambda (result)
       (when-let* (((eq t (plist-get result :ok)))
                   ((eq room niwa-collaboration-host--room))
                   (raw (gethash "payload" (plist-get result :result)))
                   ((stringp raw))
                   (card (if signed (ignore-errors (json-parse-string raw :object-type 'plist)) t))
                   ((or (not signed)
                        (and (integerp (plist-get card :expiresAt))
                             (equal (plist-get card :viewerOrigin) (cdr (niwa-collaboration--relay-origins)))))))
         (when signed
           (let ((table (plist-get room :forge-approvals)))
             (puthash raw signed table)
             (run-at-time (max 1 (- (plist-get card :expiresAt) (float-time))) nil #'remhash raw table)))
         (dolist (guest guests)
           (when (eq (cdr guest) (niwa-collaboration--guest room (car guest)))
             (niwa-collaboration--transport-send
              (plist-get room :transport) (car guest) (list :t "owner-approval" :payload raw)))))
       (when reply (funcall reply result))))
    t))

(defun niwa-collaboration-host-offer-mandate (payload signed)
  "Offer typed mandate PAYLOAD to host overview owners.
Call SIGNED with the exact canonical payload only after gateway acceptance."
  (let* ((room niwa-collaboration-host--room)
         (guests (plist-get room :guests))
         (socket (niwa-collaboration-host--device-socket)))
    (unless (and room (hash-table-p guests)
                 (seq-some (lambda (peer) (niwa-collaboration--owner room peer))
                           (hash-table-keys guests)))
      (user-error "Open the host overview on an enrolled owner device to sign"))
    (unless socket (user-error "The owner device gateway is not configured"))
    (niwa-collaboration-host--device-fetch
     socket (list :action "prepare-sign" :payload payload)
     (lambda (result)
       (when (eq room niwa-collaboration-host--room)
         (if-let* (((eq t (plist-get result :ok)))
                   (raw (gethash "payload" (plist-get result :result)))
                   (approval (ignore-errors (json-parse-string raw :object-type 'plist)))
                   ((equal (plist-get approval :viewerOrigin) (cdr (niwa-collaboration--relay-origins)))))
             (progn
               (setf (plist-get room :signed-card) (cons raw signed))
               (maphash (lambda (peer _)
                          (when (niwa-collaboration--owner room peer)
                            (niwa-collaboration--transport-send
                             (plist-get room :transport) peer (list :t "owner-approval" :payload raw))))
                        guests)
               (message "Review and sign the mandate in the owner viewer"))
           (message "%s" (or (plist-get result :message)
                               "The host overview does not match the admitted viewer origin"))))))))

(defun niwa-collaboration-host--dispatch (room peer frame)
  "Handle FRAME from PEER, exclusively on the running host ROOM."
  (when (eq room niwa-collaboration-host--room)
    (if (equal (plist-get frame :t) "hello")
        (unless (plist-member frame :scheduleWorkspace)
          (when-let* ((guest (niwa-collaboration--admit-hello room peer frame)))
            (if (plist-get guest :owner)
                (niwa-collaboration-host--send-overview room peer)
              (remhash peer (plist-get room :guests))
              (niwa-collaboration--transport-send
               (plist-get room :transport) peer
               (list :t "error" :code "host-owner-required"
                     :message "This host overview requires an owner link")))))
      (when (niwa-collaboration--owner room peer)
        (pcase (plist-get frame :t)
          ("host-refresh" (niwa-collaboration-host--send-overview room peer))
          ("host-open" (niwa-collaboration-host--open room peer frame))
          ("host-clone" (niwa-collaboration-host--clone room peer frame))
          ("owner-device" (niwa-collaboration-host--owner-device room peer frame))
          ("notice-action"
           (niwa-collaboration-lobby--notice-action
            room peer frame #'niwa-collaboration-host--open-lobby)))))))

;;;###autoload
(defun niwa-collaboration-host-start ()
  "Start and return the owner-only host room, keeping its existing link."
  (interactive)
  (unless (require 'websocket nil t)
    (user-error "Collaboration requires the 'websocket' package; install it first"))
  (or niwa-collaboration-host--room
      (let* ((origins (niwa-collaboration--relay-origins))
             (path (niwa-collaboration-host--credentials-path))
             (credentials
              (condition-case nil
                  (niwa-collaboration--credentials path t nil t)
                (file-error
                 (niwa-diagnostic-user-error
                  'global (concat "Cannot load host link credentials at %s; check access or restore the file. "
                                  "To replace the link, run M-x niwa-collaboration-host-rotate") path))))
             (id (plist-get credentials :room-id))
             (key (plist-get credentials :key))
             (guests (make-hash-table :test #'eql))
             (link (plist-get (niwa-collaboration--links
                              (cdr origins) id key (plist-get credentials :write-token)
                              (plist-get credentials :owner-token)) :link-owner))
             (room (append (list :transport nil :guests guests :link-owner link
                                 :forge-approvals (make-hash-table :test #'equal)) credentials))
             (intent (niwa-collaboration-host--intent-path)))
        (unless (file-exists-p intent) (niwa--write-private-data-file intent t))
        (setf (plist-get room :transport)
              (niwa-collaboration--transport-open
               (format "%s/host/%s" (car origins) id) key
               :headers (niwa-collaboration--host-headers)
               :on-frame (lambda (peer frame)
                           (niwa-collaboration--guard-guest-frame room peer frame
                                                                 #'niwa-collaboration-host--dispatch))
               :on-control (lambda (event peer) (when (eq event 'peer-left) (remhash peer guests)))
               :on-state (lambda (state) (when (eq state 'down) (clrhash guests)))))
        (setq niwa-collaboration-host--room room))))

;;;###autoload
(defun niwa-collaboration-host-link ()
  "Return the host owner link, starting the host room if needed.
Interactively print it in Emacs.  Treat it as a password."
  (interactive)
  (let ((link (plist-get (niwa-collaboration-host-start) :link-owner)))
    (when (called-interactively-p 'interactive)
      (let ((message-log-max nil)) (message "%s" link)))
    link))

(defun niwa-collaboration-host--close (reason)
  "Close the host room, telling guests REASON."
  (when-let* ((room niwa-collaboration-host--room)
              (transport (plist-get room :transport)))
    (setq niwa-collaboration-host--room nil)
    (unwind-protect
        (maphash (lambda (peer _guest)
                   (ignore-errors (niwa-collaboration--transport-send
                                   transport peer (list :t "bye" :reason reason))))
                 (plist-get room :guests))
      (niwa-collaboration--transport-stop transport))))

;;;###autoload
(defun niwa-collaboration-host-stop ()
  "Stop serving the host link, without changing credentials or lobbies."
  (interactive)
  (let ((intent (niwa-collaboration-host--intent-path)))
    (when (file-exists-p intent) (delete-file intent)))
  (niwa-collaboration-host--close "user-stop"))

;;;###autoload
(defun niwa-collaboration-host-rotate ()
  "Replace just the host link credentials, reconnecting if it was running."
  (interactive)
  (niwa-collaboration--credentials (niwa-collaboration-host--credentials-path) t t)
  (when niwa-collaboration-host--room
    (niwa-collaboration-host--close "rotated")
    (niwa-collaboration-host-start)))

(provide 'niwa-collaboration-host)
;;; niwa-collaboration-host.el ends here
