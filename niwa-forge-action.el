;;; niwa-forge-action.el --- Durable signed forge actions -*- lexical-binding: t -*-

;;; Commentary:
;; Carry a standing or one-call authorization over the host socket.  The durable
;; notice is the recovery entry point; no signer, proof or grant is persisted in it.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'niwa-model-grant)
(require 'niwa-notice-actions)
(require 'niwa-transport)
(require 'seq)

(declare-function niwa-collaboration-host-offer-approval "niwa-collaboration-host"
                  (peer payload &optional reply signed))
(autoload 'niwa-collaboration-host-offer-approval "niwa-collaboration-host")

(declare-function niwa-dispatcher-read-record "niwa-dispatcher" (thread))
(autoload 'niwa-dispatcher-read-record "niwa-dispatcher")

(declare-function niwa-forge-instance-binding "niwa-forge" (name))
(autoload 'niwa-forge-instance-binding "niwa-forge")
(declare-function niwa-forge-thread-instance "niwa-forge" (thread))
(autoload 'niwa-forge-thread-instance "niwa-forge")

(defun niwa-forge-action-thread-binding (thread)
  "Return the configured GitLab binding THREAD names, or nil for GitHub."
  (when-let* ((instance (niwa-forge-thread-instance thread)))
    (let ((binding (niwa-forge-instance-binding instance)))
      (unless (equal (cadr binding) "gitlab")
        (user-error "Forge instance %s is not a configured GitLab instance" instance))
      binding)))

(defun niwa-forge-action-call (kind request reply)
  "Send KIND and REQUEST to the host broker, then call REPLY with status and body.
Put grant-only fields from REQUEST in the grant, not the JSON request.
A lost response has nil status.  The grant expires even if this process crashes."
  (unless (memq kind '(merge dispatch)) (error "Invalid forge action"))
  (let* ((default-directory temporary-file-directory)
         (heartbeat (niwa-model-grant-require-fresh-heartbeat))
         (broker (gethash "broker" heartbeat))
         (socket (niwa-model-grant--socket broker "forge_socket"))
         (directory (file-name-concat (file-name-directory (niwa-model-grant--inbox)) "grants"))
         (nonce (niwa-model-grant--nonce))
         (grant (file-name-concat directory (concat (secure-hash 'sha256 nonce) ".json")))
         (id (plist-get request :operation_id))
         (standing (equal (plist-get request :action) "standing"))
         (grant-fields '(:head :inbox_entry_id :mandate_id :mandate_version))
         (binding (niwa-forge-action-thread-binding (plist-get request :thread)))
         ;; The broker refuses a grant whose destination differs from the gateway's configured instance.
         (scope (append (when binding (list :instance (car binding) :destination (nth 2 binding)))
                        (list :repository (plist-get request :repository) :thread (plist-get request :thread)
                              :operations (vector (symbol-name kind)))
                        (cl-loop for key in grant-fields for value = (plist-get request key)
                                 when (and value (or standing (eq key :head))) append (list key value))))
         (json (json-serialize (cl-loop for (key value) on request by #'cddr
                                       unless (memq key grant-fields) append (list key value))))
         (buffer (generate-new-buffer " *niwa forge action*")) process)
    (condition-case err
        (progn
          (unless (and (not (file-symlink-p directory)) (file-directory-p directory)
                       (zerop (logand #o002 (file-modes directory))))
            (user-error "Provision a protected shared gateway grants directory"))
          (niwa-model-grant--write
           grant `((schema . 1) (session_id . ,id) (allowance . ,id) (run_key . :null)
                   (routes . ["forge"]) (forge . ,scope)) t)
          (setq process
                (make-process
                 :name "niwa-forge-action" :buffer buffer :noquery t
                 :connection-type 'pipe :coding 'utf-8-unix
                 :command (list "curl" "-q" "--silent" "--max-time" "25" "--max-filesize" "65536"
                                "--noproxy" "*" "--unix-socket" socket "--write-out" "\n%{http_code}"
                                "-H" "Content-Type: application/json" "-H" (concat "X-Niwa-Run: " nonce)
                                "--data-binary" "@-" (format "http://localhost/v1/forge/%s" kind))
                 :sentinel
                 (lambda (proc _event)
                   (when (and (memq (process-status proc) '(exit signal)) (buffer-live-p buffer))
                     (let (status body)
                       (with-current-buffer buffer
                         (when (zerop (process-exit-status proc))
                           (goto-char (point-max))
                           (forward-line 0)
                           (when (looking-at "[1-5][0-9][0-9]\\'")
                             (setq status (string-to-number (match-string 0)))
                             (delete-region (point) (point-max))
                             (goto-char (point-min))
                           (setq body (ignore-errors (json-parse-buffer :object-type 'plist))))))
                       (kill-buffer buffer)
                       (ignore-errors (delete-file grant))
                       (niwa-transport-run-when-idle
                        (cons 'forge-reply nonce) (niwa-notice-store-directory)
                        (lambda () (funcall reply status body))))))))
          (process-send-string process json)
          (process-send-eof process))
      (error
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (when process (delete-process process))
       (ignore-errors (delete-file grant))
       (signal (car err) (cdr err))))))

(defun niwa-forge-action--id ()
  "Return a fresh broker operation ID."
  (secure-hash 'sha256 (niwa-model-grant--nonce)))

(defun niwa-forge-action--notice (workspace data kind text &optional previous push)
  "Record durable forge notice in WORKSPACE with DATA, KIND and TEXT.
Replace PREVIOUS if provided, optionally requesting PUSH delivery."
  (niwa-notice-store-add
   workspace kind text (plist-get data :key)
   :thread (plist-get (plist-get data :payload) :thread) :action data
   :replace previous :require-replace (and previous t) :push push))

(defun niwa-forge-action--offer (workspace data &optional previous)
  "Offer one-tap approval for DATA in WORKSPACE, replacing PREVIOUS if set."
  (niwa-forge-action--notice workspace data 'proposal
                             (format "%s approval requested for %s" (capitalize (symbol-name (plist-get data :kind)))
                                     (plist-get (plist-get data :payload) :thread)) previous t))

(defun niwa-forge-action--entry (run session-id payload standing)
  "Select one triggering entry in RUN for SESSION-ID, PAYLOAD and STANDING."
  (when-let* ((assignment (plist-get run :assignment))
              (thread (plist-get payload :thread))
              ((and (equal thread (plist-get run :thread))
                    (equal session-id (plist-get run :session-id))))
              (record (niwa-dispatcher-read-record thread))
              (claim (plist-get record :run))
              ((and (equal session-id (plist-get claim :session-id))
                    (equal assignment (plist-get claim :assignment)))))
    (cl-loop with head = (plist-get payload :head)
             for entry in (plist-get (cdr (assoc assignment (plist-get record :assignments))) :waiting)
             for id = (gethash "id" entry)
             for author = (gethash "author" entry)
             for snapshot = (gethash "snapshot" entry)
             when (and (stringp id) (member id (plist-get claim :entries))
                       (hash-table-p author) (seq-contains-p (plist-get standing :authors) (gethash "id" author))
                       (seq-intersection (plist-get standing :kinds) (gethash "kinds" entry))
                       (or (not head) (and (hash-table-p snapshot) (equal head (gethash "head_sha" snapshot)))))
             return id)))

(defun niwa-forge-action-request (kind workspace session-id payload &optional standing run)
  "Request KIND in WORKSPACE for SESSION-ID using typed approval PAYLOAD.
Return non-nil if using STANDING authority for RUN, nil if offering one tap."
  (let* ((id (niwa-forge-action--id))
         (digest (secure-hash 'sha256 (prin1-to-string (list session-id payload))))
         (data (list :forge-approve t :kind kind :id id :key (concat "forge-request:" digest)
                     :payload payload :session-id session-id))
         (entry (and standing (niwa-forge-action--entry run session-id payload standing))))
    (if entry
        (let ((intent (list :key (concat "forge-standing:" digest) :kind kind :id id
                            :payload payload :session-id session-id :standing t
                            :forge-reconcile t :forge-close t :submitting (float-time))))
          (when (niwa-forge-action--notice workspace intent 'hold "Forge outcome unknown until the broker replies")
            (niwa-forge-action-call
             kind (append (niwa-forge-action--request data)
                          (list :action "standing" :payload (json-serialize (niwa-forge-action--expiring-payload payload))
                                :head (plist-get payload :head) :inbox_entry_id entry
                                :mandate_id (plist-get payload :mandateId) :mandate_version (plist-get payload :version)))
             (lambda (status body)
               (if (and (eql status 403) (not (plist-get body :outcome))
                        (equal "approval_required" (plist-get (plist-get body :error) :type)))
                   (niwa-forge-action--offer workspace data (plist-get intent :key))
                 (niwa-forge-action--settle workspace intent status body)))))
          t)
      (niwa-forge-action--offer workspace data)
      nil)))

(defun niwa-forge-action--request (data)
  "Return the broker request identity from notice DATA."
  (let ((payload (plist-get data :payload)))
    (list :schema 1 :operation_id (plist-get data :id) :repository (plist-get payload :repository)
          :thread (plist-get payload :thread))))

(defun niwa-forge-action--settle (workspace data status body)
  "Replace DATA in WORKSPACE with the forge receipt from STATUS and BODY."
  (let* ((operation (plist-get data :kind))
         (merge (eq operation 'merge))
         (outcome (plist-get body :outcome))
         (error-type (plist-get (plist-get body :error) :type))
         (refused (and (plist-get data :submitting)
                       (not (equal error-type "head_changed"))
                       (memq status '(400 401 403 409 422))))
         (retry (or (member outcome '("not_done" "waiting_review"))
                    (and refused (not (plist-get data :standing)))))
         (incident (equal outcome "incident"))
         (unknown (or (equal outcome "outcome_unknown")
                      (and (plist-get data :submitting) (or (null status) (>= status 500)))))
         (text (cond
                ((equal outcome "done")
                 (if merge "Merged" (format "Workflow run created (%s)" (plist-get body :run_id))))
                ((equal outcome "observed") "Merge observed; not attributed to this approval")
                ((member outcome '("closed" "closed_without_retry")) "Closed without retry")
                ((equal outcome "waiting_review") "Waiting for review; a fresh approval is needed")
                ((equal error-type "head_changed") "Merge refused: the head moved; request the new head")
                (retry "Forge write not performed; a fresh approval is needed")
                (incident (format "Incident hold: PR base is %s, not the signed base"
                                  (or (plist-get body :actual_base) "unexpected")))
                (unknown
                 (format "Forge outcome unknown%s" (if-let* ((runs (plist-get body :candidate_runs))
                                                             ((and (vectorp runs) (> (length runs) 0))))
                                                         (format "; candidate runs: %s" (mapconcat #'number-to-string runs ", ")) "")))
                (refused "Forge write not performed"))))
    (when text
      (let* ((id (if retry (niwa-forge-action--id) (plist-get data :id)))
             (next (list :kind operation :id id :key (format "forge:%s:%s" id text)
                         :payload (plist-get data :payload) :session-id (plist-get data :session-id)
                         :standing (plist-get data :standing)
                         :forge-approve retry :forge-incident incident
                         :forge-reconcile unknown :forge-close unknown)))
        (niwa-forge-action--notice
         workspace next (cond (retry 'proposal) ((or incident unknown) 'hold) (t 'notify))
         text (plist-get data :key) (and (plist-get data :submitting) (or incident unknown)))))))

(defun niwa-forge-action--submit (workspace data raw signer proof reply)
  "Durably claim DATA in WORKSPACE and submit RAW, SIGNER and PROOF, then REPLY."
  (let* ((id (plist-get data :id))
         (kind (plist-get data :kind))
         (head (plist-get (plist-get data :payload) :head))
         (intent (list :key (concat "forge-intent:" id) :kind kind :id id
                       :payload (plist-get data :payload) :session-id (plist-get data :session-id)
                       :forge-reconcile t :forge-close t :submitting (float-time))))
    (unless (niwa-forge-action--notice workspace intent 'hold "Forge outcome unknown until the broker replies"
                                      (plist-get data :key))
      (user-error "This approval is no longer current; refresh the notice list"))
    (niwa-forge-action-call
     kind (append (niwa-forge-action--request data)
                  (when (eq kind 'dispatch) (list :action "dispatch"))
                  (list :payload raw :signer signer :proof proof :head head))
     (lambda (status body)
       (funcall reply
                (condition-case err
                    (progn
                      (niwa-forge-action--settle workspace intent status body)
                      (if (and status (<= 200 status 299) (plist-get body :outcome)) (list :ok t)
                        (list :ok :json-false :message "Forge approval did not settle; refresh the notice for its status.")))
                  (error
                   (niwa-diagnostic-warning workspace 'niwa (error-message-string err))
                   (list :ok :json-false :message "Could not save the forge result; reconcile from the hold notice."))))))))

(defun niwa-forge-action-approve (notice cause)
  "Open CAUSE's signing screen without writing to the forge for NOTICE."
  (let* ((workspace (plist-get notice :workspace))
         (data (plist-get cause :action))
         (payload (niwa-forge-action--expiring-payload (plist-get data :payload))))
    (unless (niwa-collaboration-host-offer-approval
             nil payload (lambda (result)
                           (unless (eq t (plist-get result :ok))
                             (message "%s" (plist-get result :message))))
             (apply-partially #'niwa-forge-action--submit workspace data))
      (user-error "Open the host overview on an enrolled owner device to sign"))))

(defun niwa-forge-action--expiring-payload (payload)
  "Return a copy of PAYLOAD expiring in at most five minutes."
  (plist-put (copy-sequence payload) :expiresAt (min (or (plist-get payload :expiresAt) most-positive-fixnum)
                                                    (+ 300 (floor (float-time))))))

(defun niwa-forge-action-recover (action notice cause)
  "Ask the broker to perform recovery ACTION for CAUSE of NOTICE, never a write."
  (let ((data (plist-get cause :action))
        (workspace (plist-get notice :workspace)))
    (when-let* ((submitted (plist-get data :submitting))
                ((< (- (float-time) submitted) 60)))
      (user-error "Wait one minute for the earlier forge call to settle before recovering"))
    (niwa-forge-action-call
     (plist-get data :kind) (append (niwa-forge-action--request data) (list :action action))
     (lambda (status body)
       (cond
        ((eql status 404)
         (if (equal action "close")
             (niwa-forge-action--settle workspace data 200 '(:outcome "closed"))
           (message "The broker has no operation to reconcile. Close without retry to finish.")))
        ((and status (<= 200 status 299))
         ;; A recovery's rejection is not evidence that the original write failed.
         (niwa-forge-action--settle workspace (plist-put (copy-sequence data) :submitting nil) status body))
        (t (message "Forge recovery unavailable; the hold was kept.")))))))

(provide 'niwa-forge-action)
;;; niwa-forge-action.el ends here
