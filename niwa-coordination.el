;;; niwa-coordination.el --- Workspace chat, delegated tasks and addressed reports -*- lexical-binding: t -*-

;;; Commentary:

;; One owner chat per workspace can hand work to independent root sessions
;; and receive one addressed report back.  A task is an ordinary saved root
;; with its own preset, model and composer; the owner opens and steers it
;; directly.  Nothing of the requester's transcript, identity or credentials
;; is copied: the task receives the assignment text only.
;;
;; `niwa-coordination-launch-resolved-task' lets the Router replay a saved
;; launch without resolving it again or reaching into private task setup.
;;
;; Bodies live in one place, the recipient's durable root mailbox: a REQUEST
;; for the task, a REPORT for the requester, each committed by
;; `niwa-agent-control-enqueue-session-mail' under a stable id (`request:ID',
;; `report:ID') that the receiving transcript's receipt later repeats.  The
;; workspace record `.niwa/state/coordination.eld' holds the owner chat's session
;; id and, per request, the route (requester, recipient, resolved launch) and
;; a status.  It carries a report body only between the task's `report' and the
;; requester's mailbox commit, so a closed or unreachable requester loses nothing.
;;
;;   launching -> awaiting -> reported -> delivering -> delivered
;;                awaiting -> aborted or lost (no report will arrive)
;;
;; `launching' and `delivering' mark a commit whose acknowledgement may have
;; been lost.  Replay settles them only from positive evidence, the mail still
;; unread or its transcript receipt, and otherwise shows `unknown': it never
;; resends, because the body may already have been read.  A crash after the
;; commit but before the status write also leaves the saved report body in the
;; record until that settlement.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'subr-x)
(require 'niwa-launch-policy)
(require 'niwa-selection-address)
(require 'niwa-structs)
(require 'niwa-workspace)

;; `niwa-chat'
(declare-function niwa--chat-buffer "niwa-chat"
                  (session-name &optional create workspace working-directory
                                draft note-conversation session-id))
(declare-function niwa--display-chat-buffer "niwa-chat" (chat-buffer))
(declare-function niwa-workspace-current "niwa-workspace" ())
(declare-function niwa--ensure-chat-preset "niwa-chat" (buffer &optional role))
(declare-function niwa--workspace-sessions "niwa-chat" (workspace))
(declare-function niwa-workspace-inbox-check-owner-destination "niwa-workspace-inbox"
                  (workspace connection thread-id))
(declare-function niwa-workspace-inbox-bind-owner-task "niwa-workspace-inbox"
                  (workspace connection thread-id task-id))
(declare-function niwa-worktree-task-directory "niwa-worktree" (workspace task-id &optional checkout))
(autoload 'niwa-worktree-task-directory "niwa-worktree")
;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-save "niwa-session-artifacts"
                  (session buffer &optional a b))
(declare-function niwa-session-artifacts-sessions-dir "niwa-session-artifacts" (workspace))
(defvar niwa-session-artifacts--reserved-id)
;; `niwa-session-persistence'
(declare-function niwa-session-persistence-allocate-session-id "niwa-session-persistence" (sessions-dir))
(declare-function niwa-session-persistence-resume-id "niwa-session-persistence"
                  (workspace session-id))
(declare-function niwa-session-persistence-list-sessions "niwa-session-catalog"
                  (workspace &optional cached observe-sidecar))
(autoload 'niwa-session-persistence-list-sessions "niwa-session-catalog")
;; `niwa-session-control-transfer'
(declare-function niwa-session-control-transfer-root-buffer-for-id
                  "niwa-session-control-transfer" (session-id))
;; `niwa-session-artifacts', `niwa-session-control-fs', `niwa-session-durability'
(declare-function niwa-session-artifacts-sessions-dir "niwa-session-artifacts"
                  (workspace))
(declare-function niwa-session-control-fs-call-with-locks "niwa-session-control-fs"
                  (directories function))
(autoload 'niwa-session-control-fs-call-with-locks "niwa-session-control-fs")
(declare-function niwa-session-control-fs-paths-absent "niwa-session-control-fs" (paths))
(autoload 'niwa-session-control-fs-paths-absent "niwa-session-control-fs")
(declare-function niwa-session-control-fs-read-file "niwa-session-control-fs" (path &optional coding-system max-bytes))
(autoload 'niwa-session-control-fs-read-file "niwa-session-control-fs")
(defvar niwa-session-control-fs--lock-budget)
(declare-function niwa-session-control-fs-lock-session-run "niwa-session-control-fs"
                  (session operations))
(declare-function niwa-session-control-fs-program-value "niwa-session-control-fs" (result))
(declare-function niwa-session-control-fs-path-exists-p "niwa-session-control-fs"
                  (path))
(declare-function niwa-session-control-fs-run-program "niwa-session-control-fs"
                  (operations &optional lock-directory))
(declare-function niwa-session-durability-dead-holder-p "niwa-session-durability"
                  (directory))
(declare-function niwa-session-durability-lease-owned-p "niwa-session-durability"
                  (session &optional now))
;; `niwa-models'
(declare-function niwa-model-resolve-provider "niwa-models" (spec &optional noerror))
(declare-function niwa-model-set-session-provider "niwa-models"
                  (session provider &optional buffer))
(declare-function niwa-model-set-session-effort "niwa-models"
                  (session effort &optional buffer))
;; `niwa-agent-control'
(declare-function niwa-agent-control-acknowledge-mail "niwa-agent-control" (context messages))
(declare-function niwa-agent-control-enqueue-session-mail "niwa-agent-control"
                  (session record acknowledge &optional prepare))
(declare-function niwa-agent-control-mail-committed-p "niwa-agent-control"
                  (session id))
(declare-function niwa-agent-control-mark-wake "niwa-agent-control" (session mail-id))
(declare-function niwa-agent-control-session-mail-record "niwa-agent-control"
                  (session id))
(declare-function niwa-agent-control-root-waiting-p "niwa-agent-control" (session))
(declare-function niwa-turn-busy-p "niwa-turn" (&optional buffer))
(defvar remote-file-name-inhibit-cache)
;; `niwa-pending-inputs'
(defvar niwa-view--turn-guest-attribution)
(defvar niwa-view--pending-guest-attribution)
(defun niwa-coordination--file (workspace)
  "Return WORKSPACE's coordination record file."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "coordination.eld"))

(defun niwa-coordination--initialization-marker (workspace)
  "Return the marker outside WORKSPACE's coordination store directory."
  (file-name-concat (niwa-workspace-state-dir workspace) "coordination-initialized"))

(defun niwa-coordination--mark-initialized-op (workspace)
  "Return the operation recording that WORKSPACE has a coordination store."
  (list :op 'write :path (niwa-coordination--initialization-marker workspace)
        :content "initialized\n"))

(defun niwa-coordination--lock-directory (workspace)
  "Return the directory all WORKSPACE coordination writers lock."
  (file-name-concat (niwa-workspace-state-dir workspace) "coordination-lock"))

(defun niwa-coordination--ensure-initialized (workspace lock)
  "Mark WORKSPACE's observed store under LOCK, acquiring it if nil."
  (unless (file-exists-p (niwa-coordination--initialization-marker workspace))
    (if lock
        (niwa-session-control-fs-program-value
         (car (niwa-session-control-fs-lock-session-run
               lock (list (niwa-coordination--mark-initialized-op workspace)))))
      (let ((niwa-session-control-fs--lock-budget 2))
        (niwa-session-control-fs-call-with-locks
         (list (niwa-coordination--lock-directory workspace))
         (lambda (owner) (niwa-coordination--ensure-initialized workspace owner)))))))

(defun niwa-coordination-snapshot-file (file &optional missing marker)
  "Read one current list from FILE, returning MISSING only on proved absence.
With an initialization MARKER, its presence makes a missing FILE an error."
  (let ((remote-file-name-inhibit-cache t))
    (with-temp-buffer
      (condition-case err
          (progn
            ;; Avoid TRAMP's sequence of stat and transfer commands on every
            ;; provider dispatch.  Keep the cheap local read process-free.
            (if (and marker (file-remote-p file))
                (progn (insert (niwa-session-control-fs-read-file file)) (goto-char (point-min)))
              (insert-file-contents file))
            ;; Bind `read-circle' only here: bound around the remote read it
            ;; spins TRAMP's first connection setup forever.
            (let ((store (let ((read-circle nil)) (read (current-buffer)))))
              (skip-chars-forward " \t\r\n")
              (unless (and (eobp) (proper-list-p store)) (error "Invalid workspace store"))
              store))
        ;; TRAMP also signals file-missing for inaccessible files.
        ((file-missing niwa-session-control-fs-absent)
         (let ((absent (niwa-session-control-fs-paths-absent (delq nil (list file marker)))))
           (unless (car absent) (signal (car err) (cdr err)))
           (when (and marker (not (cadr absent)))
             (error "Initialized coordination store is unavailable"))
           missing))))))

(defvar niwa-coordination--completion-index (make-hash-table :weakness 'key)
  "Local route identities observed outside the composer, keyed by workspace.")

(defun niwa-coordination-local-identity (file)
  "Identify a local FILE revision without its volatile access time."
  (unless (file-remote-p file)
    (when-let* ((attrs (file-attributes file)))
      (cons file (nthcdr 5 attrs)))))

(defun niwa-coordination--index-routes (workspace store identity)
  "Remember WORKSPACE route IDs from STORE observed at file IDENTITY."
  (when (and identity (not (equal identity (car (gethash workspace niwa-coordination--completion-index)))))
    (let ((external (make-hash-table :test #'equal))
          (requests (make-hash-table :test #'equal)))
      (dolist (id (plist-get store :external-tasks)) (puthash id t external))
      (when (niwa-coordination--request-store-p store)
        (dolist (row (plist-get store :requests))
          (dolist (id (delete-dups (list (plist-get row :requester-id) (plist-get row :recipient-id))))
            (push (plist-get row :id) (gethash id requests)))))
      (puthash workspace (list identity :external external :requests requests :chat-id (plist-get store :chat-id))
               niwa-coordination--completion-index))))

(defun niwa-coordination-completion-metadata (session)
  "Return current local route IDs for SESSION, never loading coordination."
  (let* ((workspace (niwa-session-workspace session))
         (target (niwa-session-audit-target session))
         (file (niwa-coordination--file workspace))
         (entry (gethash workspace niwa-coordination--completion-index)))
    (when (and (equal workspace (niwa-session-workspace target)) (not (file-remote-p file)))
      (cond
       ((and entry (equal (car entry) (niwa-coordination-local-identity file)))
        (let ((external (plist-get (cdr entry) :external)))
          (list :allowed (and (gethash (niwa-session-session-id target) external) external)
                :chat-id (plist-get (cdr entry) :chat-id)
                :requests (seq-take (gethash (niwa-session-session-id session) (plist-get (cdr entry) :requests)) 100))))
       ((equal '(t t) (niwa-session-control-fs-paths-absent
                       (list file (niwa-coordination--initialization-marker workspace))))
        '(:allowed nil))))))

(defun niwa-coordination-snapshot (workspace)
  "Read WORKSPACE's coordination plist without creating an initialization marker."
  (let* ((file (niwa-coordination--file workspace))
         (identity (niwa-coordination-local-identity file))
         (store (niwa-coordination-snapshot-file file :missing (niwa-coordination--initialization-marker workspace))))
    (unless (eq store :missing)
      (unless (and store (plistp store)
                   (cl-loop for (key value . rest) on store by #'cddr
                            always (and (not (plist-member rest key))
                                        (pcase key
                                          (:chat-id (stringp value))
                                          (:requests (proper-list-p value))
                                          ((or :tasks :external-tasks)
                                           (and (proper-list-p value) (seq-every-p #'stringp value)))))))
        (error "Invalid coordination store"))
      (niwa-coordination--index-routes workspace store identity)
      store)))

(defun niwa-coordination--read (workspace &optional lock)
  "Read WORKSPACE's coordination plist, using LOCK if already held.
Return nil only before initialization."
  (let ((remote-file-name-inhibit-cache t)
        (file (niwa-coordination--file workspace))
        store)
    (with-temp-buffer
      (condition-case nil
          (progn (insert-file-contents file) (setq store (read (current-buffer))))
        (file-missing
         (condition-case nil
             (progn
               ;; TRAMP can return an empty partial read for a missing file.
               (insert-file-contents (niwa-coordination--initialization-marker workspace))
               (signal 'file-error (list "Initialized coordination store is unavailable" file)))
           (file-missing nil)))))
    (when store (niwa-coordination--ensure-initialized workspace lock))
    store))

(defvar niwa-coordination--writer nil
  "Lock-owning helper for the current coordination write transaction.")

(defun niwa-coordination--with-store (workspace function)
  "Call FUNCTION on WORKSPACE's freshly read store under its writer lock.
Keep mailbox and session operations outside FUNCTION."
  (niwa-session-control-fs-call-with-locks
   (list (niwa-coordination--lock-directory workspace))
   (lambda (lock)
     (let ((niwa-coordination--writer lock))
       (funcall function (niwa-coordination--read workspace lock))))))

(defun niwa-coordination--write (workspace store)
  "Replace WORKSPACE's coordination record with STORE under its writer lock."
  (let* ((file (niwa-coordination--file workspace))
         (directory (directory-file-name (file-name-directory file)))
         (print-level nil) (print-length nil))
    ;; The rename must run on this exact helper, never an unlocked fallback.
    (mapc #'niwa-session-control-fs-program-value
          (cdr (niwa-session-control-fs-lock-session-run
                niwa-coordination--writer
                (list (list :op 'make-directory :path directory :optional t)
                      (list :op 'directory-p :path directory)
                      (list :op 'write-mode :path file
                            :content (concat "600\n" (prin1-to-string store)))
                      (niwa-coordination--mark-initialized-op workspace))))))
  (ignore-errors
    (niwa-coordination--index-routes workspace store (niwa-coordination-local-identity (niwa-coordination--file workspace))))
  store)

(defun niwa-coordination-workspace-chat-id (workspace)
  "Return WORKSPACE's chat ID or nil, propagating store read failures."
  (plist-get (niwa-coordination--read workspace) :chat-id))

(defun niwa-coordination-requests (workspace)
  "Return WORKSPACE's request records, oldest first."
  (plist-get (niwa-coordination--read workspace) :requests))

(defvar-local niwa-coordination-room-kind nil
  "Navigation kind of this data buffer: `workspace', `task', or nil.")

(defun niwa-coordination--update (workspace id function)
  "Update request ID with FUNCTION under WORKSPACE's writer lock."
  (niwa-coordination--with-store
   workspace (lambda (store) (niwa-coordination--update-in-store workspace store id function))))

(defun niwa-coordination--update-in-store (workspace store id function)
  "Replace request ID of WORKSPACE's locked STORE with FUNCTION's result.
Return the new record, or nil if FUNCTION returned the same record.
For a new ID, FUNCTION receives nil and its result is appended."
  (let* ((requests (plist-get store :requests))
         (previous (cl-find id requests :key (lambda (r) (plist-get r :id))
                            :test #'equal))
         (record (funcall function previous)))
    (unless (eq previous record)
      (unless (eq 'launching (niwa-coordination--phase record))
        (cl-remf record :assignment))
      (niwa-coordination--write
       workspace
       (plist-put store :requests
                  (if previous
                      (mapcar (lambda (r) (if (eq r previous) record r)) requests)
                    (append requests (list record)))))
      record)))

(defun niwa-coordination--get (workspace id)
  "Return WORKSPACE's request ID, or nil."
  (cl-find id (niwa-coordination-requests workspace)
           :key (lambda (r) (plist-get r :id)) :test #'equal))

(defun niwa-coordination--set-status (workspace id status &rest keys)
  "Set request ID's STATUS in WORKSPACE; return nil if not changed.
KEYS may give permitted `:from' phases, an expected `:delivery-generation',
fields to `:drop', an `:assignment-refusal' report, or a failed `:destination'."
  (niwa-coordination--update
   workspace id
   (lambda (r)
     (let ((phase (niwa-coordination--phase r))
           (generation (plist-get r :delivery-generation)))
       (if (or (not r)
               (and (plist-get keys :from) (not (memq phase (plist-get keys :from))))
               (and (plist-member keys :delivery-generation)
                    (not (equal generation (plist-get keys :delivery-generation)))))
           r
         (let ((r (copy-sequence r)))
           (dolist (key (plist-get keys :drop)) (cl-remf r key))
           (when (eq status 'awaiting)
             (setq r (plist-put r :assignment-acknowledged t)))
           ;; A retry can share this delivery, but a new delivery after rollback cannot.
           (when (and (eq phase 'reported) (eq status 'delivering))
             (setq r (plist-put r :delivery-generation (1+ (or generation 0)))))
           (if-let* ((destination (plist-get keys :destination)))
               (setq r (plist-put r :report-destination destination))
             (cl-remf r :report-destination))
           (when-let* ((report (plist-get keys :assignment-refusal)))
             (setq r (plist-put (plist-put r :report report) :assignment-refused t)))
           (if (eq status 'unknown)
               (setq r (plist-put r :unknown-from phase))
             (cl-remf r :unknown-from))
           (plist-put r :status status)))))))

(defun niwa-coordination--phase (request)
  "Return REQUEST's phase, keeping `unknown' without a known origin."
  (let ((status (plist-get request :status)))
    (if (eq status 'unknown)
        (let ((phase (plist-get request :unknown-from)))
          (if (memq phase '(launching delivering)) phase 'unknown))
      status)))

(defun niwa-coordination--live-buffer (session-id)
  "Return the live root data buffer for SESSION-ID, or nil."
  (niwa-session-control-transfer-root-buffer-for-id session-id))

(defun niwa-coordination--session-buffer (workspace id)
  "Return the root data buffer of session ID in WORKSPACE, or nil.
A saved session is resumed without a window.  An id that resolves to another
workspace, or a session that cannot be read now, yields nil: unknown, not
absent, so the caller keeps its record."
  (when-let* ((buffer (or (niwa-coordination--live-buffer id)
                          (ignore-errors
                            (niwa-session-persistence-resume-id workspace id))))
              (session (buffer-local-value 'niwa--session buffer))
              ((equal (niwa-workspace-root workspace)
                      (niwa-workspace-root (niwa-session-workspace session)))))
    buffer))

(defun niwa-coordination--ensure-name-free (workspace name)
  "Refuse to adopt a live session of WORKSPACE already called NAME."
  (when (assoc name (niwa--workspace-sessions workspace))
    (user-error "A session named %s already exists; rename it first" name)))

(defun niwa-coordination--session-absent-p (workspace id)
  "Return non-nil if a successful listing of WORKSPACE omits session ID.
A missing or inaccessible sessions directory proves nothing."
  (condition-case nil
      (let ((listing (car (niwa-session-control-fs-run-program
                           (list (list :op 'list-directory
                                       :path (niwa-session-artifacts-sessions-dir workspace)))))))
        (and (eq 'ok (plist-get listing :status))
             (not (member id (plist-get listing :value)))))
    (error nil)))

(defun niwa-coordination-release-held (buffer)
  "Let the owner chat or task BUFFER read mail held for it, and offer its turn.
Called wherever the owner really opens a delegation root; a report sent while
nobody had it open is only read from here on."
  (let ((session (buffer-local-value 'niwa--session buffer)))
    (when (niwa-agent-control-release-held-mail session)
      (niwa-pending-inputs-offer-root-event session buffer))
    buffer))

(declare-function niwa-workspace-outbox-reconcile-chat "niwa-workspace-outbox" (workspace))
(autoload 'niwa-workspace-outbox-reconcile-chat "niwa-workspace-outbox")

(defun niwa-coordination-chat (workspace)
  "Return the data buffer of WORKSPACE's owner chat, creating it once.
The chat is an ordinary saved root; a stored id that cannot be resumed is an
error, never a reason to create another chat under the same address."
  (let ((chat (plist-get (niwa-coordination--read workspace) :chat-id)))
    (unless chat
      ;; Session-start hooks can touch the store; serialize creation separately.
      (setq chat
            (niwa-session-control-fs-call-with-locks
             (list (file-name-concat (niwa-workspace-state-dir workspace) "coordination-chat-lock"))
             (lambda (_lock)
               (or (plist-get (niwa-coordination--read workspace) :chat-id)
                   (niwa-coordination--create-chat workspace))))))
    (let ((buffer (if (bufferp chat) chat
                    (niwa-coordination-release-held
                     (or (niwa-coordination--session-buffer workspace chat)
                         (user-error "Workspace chat session %s is unavailable" chat))))))
      ;; A receipt left pending by an interrupted creation retries on any resolve.
      (niwa-workspace-outbox-reconcile-chat workspace)
      buffer)))

(defun niwa-coordination--create-chat (workspace)
  "Create and register WORKSPACE's chat under the creation lock."
  (niwa-coordination--ensure-name-free workspace "Workspace chat")
  (let ((buffer (niwa--chat-buffer "Workspace chat" t workspace
                                   (niwa-workspace-root workspace))))
    (niwa--ensure-chat-preset buffer 'router)
    (with-current-buffer buffer
      (niwa-session-artifacts-save niwa--session buffer nil t)
      (let ((id (niwa-session-session-id niwa--session)))
        (niwa-coordination--with-store
         workspace (lambda (store) (niwa-coordination--write workspace (plist-put store :chat-id id))))))
    buffer))

(declare-function niwa-collaboration--room-for-buffer "niwa-collaboration"
                  (data-buffer))

(defun niwa-coordination--attribution-kind (buffer attribution)
  "Return who ATTRIBUTION says wrote a turn of BUFFER's session.
The result is `owner', `collaborator' (a full link's prompt, while the room that
admitted it is still live), `invalid' (a guest prompt whose link or room no
longer holds, or that carries no verified tier) or `continuation' (a wake that
carries a collaborator's request or report).  Absence of a guest is not proof of
an owner, but generated turns carry no guest; they are the owner's unless the
mail that woke them says otherwise.  A roster is never consulted."
  (pcase (plist-get attribution :type)
    ('guest-prompt
     (pcase (plist-get attribution :role)
       ('owner 'owner)
       ('full
        (let ((room (and (buffer-live-p buffer)
                         (fboundp 'niwa-collaboration--room-for-buffer)
                         (niwa-collaboration--room-for-buffer buffer))))
          (if (and room (stringp (plist-get attribution :room))
                   (equal (plist-get attribution :room) (plist-get room :room-id)))
              'collaborator
            'invalid)))
       (_ 'invalid)))
    ('nil 'owner)
    ('background-event (if (plist-get attribution :capped) 'continuation 'owner))
    (_ 'invalid)))

(defun niwa-coordination-turn-kind (session)
  "Return `niwa-coordination--attribution-kind' for SESSION's running turn."
  (let ((buffer (niwa-session-root-buffer session)))
    (niwa-coordination--attribution-kind
     buffer (and (buffer-live-p buffer)
                 (or (buffer-local-value 'niwa-view--pending-guest-attribution
                                         buffer)
                     (buffer-local-value 'niwa-view--turn-guest-attribution
                                         buffer))))))

(defun niwa-coordination--origin (session)
  "Return the origin record for a request SESSION makes now."
  (let ((kind (niwa-coordination-turn-kind session))
        (attribution (when-let* ((buffer (niwa-session-root-buffer session))
                                 ((buffer-live-p buffer)))
                       (buffer-local-value 'niwa-view--turn-guest-attribution
                                           buffer))))
    (cond
     ((eq kind 'collaborator)
      (list :kind 'collaborator :name (plist-get attribution :name)
            :room (plist-get attribution :room)))
     ;; A task launched for a collaborator passes that origin on.
     ((cl-some (lambda (r)
                 (and (equal (niwa-session-session-id session) (plist-get r :recipient-id))
                      (eq 'collaborator (plist-get (plist-get r :origin) :kind))
                      (plist-get r :origin)))
               (niwa-coordination-requests (niwa-session-workspace session))))
     (t (list :kind 'owner)))))

(defun niwa-coordination-delegate-denial (session)
  "Return why SESSION is not a workspace chat or task, or nil."
  (let ((ids (niwa-coordination-reserved-ids (niwa-session-workspace session))))
    (cond
     ((eq ids :unknown) "The workspace coordination record is unreadable")
     ((not (member (niwa-session-session-id session) ids))
      "This session is neither the workspace chat nor one of its tasks"))))

(defun niwa-coordination-owner-chat-turn-p (session &optional snapshot)
  "Return non-nil for SESSION's local owner turn in the workspace chat.
Use a coordination SNAPSHOT for read-only inspection."
  (let ((buffer (niwa-session-root-buffer session)))
    (and (buffer-live-p buffer)
         (not (buffer-local-value 'niwa-view--pending-guest-attribution buffer))
         (not (buffer-local-value 'niwa-view--turn-guest-attribution buffer))
         (eq 'owner (niwa-coordination-turn-kind session))
         (equal (niwa-session-session-id session)
                (plist-get (or snapshot (niwa-coordination--read (niwa-session-workspace session))) :chat-id)))))

(defun niwa-coordination-share-warning (target)
  "Return the forwarding warning for sharing TARGET, or nil.
TARGET is a data buffer or a session.
Only the workspace chat has one: its links also carry the delegation
menu.  Ordinary sessions share exactly as before."
  (when-let* ((session (if (bufferp target)
                           (and (buffer-live-p target)
                                (buffer-local-value 'niwa--session target))
                         target))
              (workspace (niwa-session-workspace session))
              (store (ignore-errors (niwa-coordination--read workspace)))
              ((equal (plist-get store :chat-id)
                      (niwa-session-session-id session))))
    (concat "This is the workspace chat.  Anyone holding its link sees its "
            "earlier discussion and future task reports.  A full link can "
            "also queue prompts and start tasks from the approved menu as a "
            "collaborator. Forwarding a link gives its holder the same "
            "access until you stop or restart sharing.")))

(defun niwa-coordination-event-attribution (session)
  "Return attribution keys for a wake of SESSION.
Capped when collaborator mail waits."
  (when (cl-some (lambda (record)
                   (eq 'collaborator
                       (plist-get (plist-get (plist-get record :meta) :origin) :kind)))
                 (niwa-agent-control-context-mailbox session))
    (list :capped t)))

(defun niwa-coordination-card-audience (buffer)
  "Return `owner' for a card raised in BUFFER by a non-owner turn, else nil."
  (when-let* ((session (and (buffer-live-p buffer)
                            (or (buffer-local-value 'niwa--session buffer)
                                (when-let* ((data (buffer-local-value 'niwa--data-buffer buffer)))
                                  (and (buffer-live-p data)
                                       (buffer-local-value 'niwa--session data)))))))
    (and (niwa-coordination-reserved-p (niwa-session-workspace session)
                                       (niwa-session-session-id session))
         (not (eq 'owner (niwa-coordination-turn-kind session)))
         'owner)))

(defun niwa-coordination-room-owner-only-p (room)
  "Return non-nil when every card in ROOM is the owner link's alone.
The workspace chat and its tasks are reserved: a full guest there answers no
permission, plan or patch card, whoever's turn raised it."
  (when-let* ((session (plist-get room :session)))
    (niwa-coordination-reserved-p (niwa-session-workspace session)
                                  (niwa-session-session-id session))))

(defun niwa-coordination-chat-room-p (room)
  "Return non-nil when ROOM shares its workspace's owner chat, not a task.
A readable answer is kept in ROOM: a chat id is written once, before the chat
can be shared, so a room started cold asks the record once and never again."
  (if-let* ((memo (plist-member room :chat-room-p)))
      (cadr memo)
    (when-let* ((session (plist-get room :session))
                (workspace (niwa-session-workspace session))
                (store (ignore-errors (niwa-coordination--read workspace))))
      (let ((chat (and (equal (plist-get store :chat-id)
                              (niwa-session-session-id session))
                       t)))
        (plist-put room :chat-room-p chat)
        chat))))

(defun niwa-coordination--request-id ()
  "Return a new request id."
  (concat "r-" (substring (md5 (format "%s:%s:%s" (emacs-pid) (current-time)
                                       (random)))
                          0 10)))

(defvar niwa-coordination--sending nil
  "Request ids whose mail this Emacs is committing now.
Resuming the target runs `niwa-coordination-replay', which must not mistake
that live commit for an interrupted one.")

(defun niwa-coordination--runs-as-launched-p (type buffer)
  "Return non-nil when mail of TYPE may wake the task in BUFFER.
A resumed task whose saved model is gone is restored on the host's fallback
model.  The owner's launch menu never listed that model, so an assignment
\(a REQUEST) must not reach it; the request fails instead."
  (not (and (eq type 'REQUEST)
            (cl-find "model" (niwa-session-recovery-issues
                              (buffer-local-value 'niwa--session buffer))
                     :key (lambda (issue) (plist-get issue :id))
                     :test #'equal))))

(defun niwa-coordination--mail-still-pending-p (workspace id type generation)
  "Check under WORKSPACE's lock whether ID still needs TYPE in GENERATION."
  (niwa-coordination--with-store
   workspace
   (lambda (store)
     (let ((request (cl-find id (plist-get store :requests)
                             :key (lambda (row) (plist-get row :id)) :test #'equal)))
       (if (eq type 'REPORT)
           (and (eq (niwa-coordination--phase request) 'delivering)
                (equal generation (plist-get request :delivery-generation)))
         (eq (niwa-coordination--phase request) 'launching))))))

(defun niwa-coordination--send (workspace request type sender target-id text done)
  "Commit REQUEST's TYPE mail TEXT from SENDER to TARGET-ID in WORKSPACE.
DONE receives t on evidence of admission, nil on failure, or `skipped'
when admission declined the attempt.  If TARGET-ID is unavailable,
return nil without calling DONE."
  (let* ((id (plist-get request :id))
         (generation (plist-get request :delivery-generation))
         (was-live (and (niwa-coordination--live-buffer target-id) t))
         (buffer (let ((niwa-coordination--sending
                        (cons id niwa-coordination--sending)))
                   (niwa-coordination--session-buffer workspace target-id))))
    (when (and buffer (niwa-coordination--runs-as-launched-p type buffer))
      (niwa-agent-control-enqueue-session-mail
       (buffer-local-value 'niwa--session buffer)
       (list :type type :id (format "%s:%s" (downcase (symbol-name type)) id)
             :sender sender :recipient "/root" :payload text
             :timestamp (current-time)
             ;; A report to a requester nobody has open waits, unread, until
             ;; the owner opens the chat; it never starts an unattended turn.
             :held (and (eq type 'REPORT) (not was-live))
             :meta (list :request-id id
                         :origin (plist-get request :origin)
                         :task-session (if (eq type 'REPORT) sender target-id)))
       (lambda (success error)
         (condition-case err
             (funcall done (if (eq error 'skipped) 'skipped success))
           (niwa-session-control-fs-reply-timeout
            (niwa-diagnostic-warning
             (niwa-diagnostic-scope workspace) 'niwa
             (format "Request %s: %s; reopen the requester to reconcile the receipt"
                     id (error-message-string err)) :warning))))
       ;; A queued retry can outlive the acknowledgement and its receipt.
       (lambda (_)
         (niwa-coordination--mail-still-pending-p workspace id type generation)))
      t)))

(defun niwa-coordination--dispatch-assignment (workspace request &optional settled)
  "Enqueue REQUEST's saved assignment in WORKSPACE under its stable mail ID.
Notify SETTLED of success, when supplied."
  (let* ((id (plist-get request :id))
         (niwa-coordination--sending (cons id niwa-coordination--sending)))
    (niwa-coordination--send
     workspace request 'REQUEST (plist-get request :requester-id)
     (plist-get request :recipient-id) (plist-get request :assignment)
     (lambda (outcome)
       (unless (eq outcome 'skipped)
         (niwa-coordination--set-status workspace id (if outcome 'awaiting 'failed)
                                        :from '(launching)))
       (when settled (funcall settled (eq outcome t)))))))

(defun niwa-coordination--request (workspace session id task-id assignment launch
                                            &optional origin settled)
  "Record request ID of WORKSPACE from SESSION to TASK-ID; commit its REQUEST mail.
ASSIGNMENT is the mail body and LAUNCH the resolved launch kept for display.
When LAUNCH is nil, keep TASK-ID's approved model and prior launch context.
The saved assignment allows replay until the mailbox acknowledges the commit.
Notify SETTLED of the outcome if supplied."
  (let* ((request
          (niwa-coordination--with-store
           workspace
           (lambda (store)
             (let* ((prior (unless launch (niwa-coordination--follow-up-target
                                           session task-id (plist-get store :requests))))
                    (launch (or launch
                                (let ((initial (plist-get prior :launch)))
                                  (plist-put (copy-sequence initial) :provider
                                             (or (plist-get prior :approved-provider)
                                                 (plist-get initial :provider)))))))
               (niwa-coordination--update-in-store
                workspace store id
                (lambda (_)
                  (list :id id :requester-id (niwa-session-session-id session)
                        :recipient-id task-id :launch launch :status 'launching
                        :assignment (concat assignment
                                            "\n\nWhen finished, send one report to the requester with "
                                            "the delegate tool's report action.")
                        :origin (or origin (list :kind 'owner))))))))))
    (unless (niwa-coordination--dispatch-assignment workspace request settled)
      (niwa-coordination--set-status workspace id 'failed :from '(launching))
      (user-error "Request %s could not be delivered to task session %s" id task-id)))
  (niwa-coordination--get workspace id))

(defun niwa-coordination-inbox-assignment (workspace id &optional require-ack)
  "Return WORKSPACE's request ID or signal if the reservation is pending.
With REQUIRE-ACK, require delivery to the task before hand-back."
  (let ((request (niwa-coordination--get workspace id)))
    (when (and require-ack (not (plist-get request :assignment-acknowledged)))
      (user-error "The Router assignment has not reached this task yet"))
    (or request (user-error "Router start is reserved; the assignment is not yet available"))))

(defun niwa-coordination-resume-assignment (workspace id recipient assignment launch origin)
  "Resume WORKSPACE request ID to RECIPIENT with ASSIGNMENT, LAUNCH and ORIGIN."
  (let ((request (niwa-coordination--get workspace id)))
    (pcase (niwa-coordination--phase request)
      ('launching
       ;; A crash after the request write can leave no mailbox copy.
       (unless (member id niwa-coordination--sending)
         (niwa-coordination--dispatch-assignment workspace request)))
      ((or 'nil 'failed)
       (let ((chat (buffer-local-value 'niwa--session (niwa-coordination-chat workspace))))
         (when (memq (plist-get (niwa-coordination--get workspace id) :status) '(nil failed))
           (niwa-coordination--request workspace chat id recipient assignment launch origin)))))))

(defun niwa-coordination-revoke-inbox-assignment (workspace id recipient route reason)
  "Abort WORKSPACE request ID for REASON only while RECIPIENT and ROUTE match.
Return the aborted record or nil if the request is no longer revocable."
  (niwa-coordination--update
   workspace id
   (lambda (request)
     (if (and (memq (niwa-coordination--phase request) '(launching awaiting))
              (equal recipient (plist-get request :recipient-id))
              (equal route (plist-get (plist-get request :origin) :inbox-route)))
         (let ((next (copy-sequence request)))
           (cl-remf next :unknown-from)
           (plist-put (plist-put (plist-put next :status 'aborted) :inbox-reason reason)
                      :assignment-acknowledged t))
       request))))

(defun niwa-coordination--live-requester (workspace request)
  "Return REQUEST's live requester only if still in WORKSPACE."
  (when-let* ((buffer (niwa-coordination--live-buffer (plist-get request :requester-id)))
              (requester (buffer-local-value 'niwa--session buffer))
              ((equal (niwa-workspace-root workspace)
                      (niwa-workspace-root (niwa-session-workspace requester)))))
    requester))

(defun niwa-coordination--hold-for-model (session request message invalid-model)
  "Keep REQUEST's unread MESSAGE in SESSION after an INVALID-MODEL value.
Notify the owner once, and leave an unwaking note for a live requester."
  (plist-put message :wake nil)
  (let ((meta (plist-get message :meta)))
    (unless (plist-get meta :model-hold-noticed)
      (plist-put message :meta (plist-put meta :model-hold-noticed t))
      (let* ((id (plist-get request :id))
             (workspace (niwa-session-workspace session))
             (text (format (concat "Assignment %s is held: the request model is invalid (%s). "
                                   "The assignment waits for a valid turn in task %s.")
                           id invalid-model (niwa-session-session-id session))))
        (niwa-diagnostic-message (niwa-diagnostic-scope session) "%s" text)
        (when-let* ((requester (niwa-coordination--live-requester workspace request)))
          (niwa-agent-control-enqueue-session-mail
           requester (list :type 'MAIL :id (concat "assignment-hold:" id)
                           :sender (concat "session:" (niwa-session-session-id session))
                           :recipient "/root" :payload text :held t :timestamp (current-time))
           (lambda (_ok _error) nil))))))
  t)

(defun niwa-coordination-skip-assignment-p (session message provider &optional invalid-model)
  "Exclude SESSION's assignment MESSAGE unless PROVIDER matches its request.
PROVIDER is the turn's actual backend:model selection, not the session default.
Record a refusal for the requester before retiring the unread assignment.
With INVALID-MODEL, hold the assignment and describe the invalid value."
  (when-let* (((eq (plist-get message :type) 'REQUEST))
              (id (plist-get (plist-get message :meta) :request-id))
              ((equal (plist-get message :id) (concat "request:" id))))
    (let* ((workspace (niwa-session-workspace session))
           (request (niwa-coordination--get workspace id))
           (intended (plist-get (plist-get request :launch) :provider)))
      (cond
       ;; A refusal must survive a crash between report commit and mail retirement.
       ((or (plist-get request :assignment-refused)
            (not (and (equal (niwa-session-session-id session) (plist-get request :recipient-id))
                      (equal (plist-get message :sender) (plist-get request :requester-id)))))
        (niwa-agent-control-acknowledge-mail session (list message))
        t)
       (invalid-model (niwa-coordination--hold-for-model session request message invalid-model))
       ((and intended (equal intended provider)) nil)
       (t
        (when (niwa-coordination--set-status
               workspace id 'reported :from '(launching awaiting)
               :assignment-refusal
               (format (concat "Assignment not sent: expected %s, but the turn selected %s. "
                               "Explicitly select the model to approve in the task and delegate again, "
                               "or start a task with another approved model.")
                       (or intended "no recorded model") (or provider "no confirmed model")))
          (niwa-coordination--deliver workspace id))
        (niwa-agent-control-acknowledge-mail session (list message))
        t)))))

(defun niwa-coordination--follow-up-target (session task-id requests)
  "Return SESSION's initial request to TASK-ID from locked REQUESTS.
A task is addressable only by the session that launched it, and only while
it owes no report."
  (let* ((sid (niwa-session-session-id session))
         (own (cl-find-if (lambda (r) (and (equal sid (plist-get r :requester-id))
                                           (equal task-id (plist-get r :recipient-id))))
                          requests)))
    (unless own
      (user-error "Session %s is not a task this session launched" task-id))
    (when (cl-find-if (lambda (r) (and (equal task-id (plist-get r :recipient-id))
                                       (memq (plist-get r :status)
                                             '(launching awaiting reported
                                               delivering unknown))))
                      requests)
      (user-error "Task %s still has an outstanding request" task-id))
    own))

(defun niwa-coordination-approve-assignment-model (session provider)
  "Record the owner's explicit PROVIDER selection for SESSION's future mail.
PROVIDER is an exact backend:model label.  Keep it on the initial request,
separate from the per-request dispatch snapshot and ordinary chat recovery."
  (when-let* ((workspace (niwa-session-workspace session))
              (task-id (niwa-session-session-id session))
              ((file-exists-p (niwa-coordination--initialization-marker workspace))))
    (niwa-session-artifacts-assert-new-mutation-authority session)
    (niwa-coordination--with-store
     workspace
     (lambda (store)
       (when-let* ((initial (cl-find task-id (plist-get store :requests) :test #'equal
                                     :key (lambda (row) (plist-get row :recipient-id))))
                   (id (plist-get initial :id))
                   ((not (equal provider (plist-get initial :approved-provider)))))
         (niwa-coordination--update-in-store
          workspace store id
          (lambda (row) (plist-put (copy-sequence row) :approved-provider provider))))))))

(defun niwa-coordination-register-task (workspace task-id &optional externally-triggered)
  "Record TASK-ID in WORKSPACE, retaining any EXTERNALLY-TRIGGERED origin."
  (niwa-coordination--update-registration
   workspace task-id t (and externally-triggered 'record)))

(defun niwa-coordination-set-external-origin (session external)
  "Set SESSION's EXTERNAL origin without changing task membership."
  (niwa-coordination--update-registration
   (niwa-session-workspace session) (niwa-session-session-id session)
   nil (if external 'record 'forget)))

(defun niwa-coordination--update-registration (workspace id task origin)
  "Update WORKSPACE's registration of ID as a TASK and record or forget ORIGIN."
  (niwa-coordination--with-store
   workspace
   (lambda (store)
     (let* ((tasks (plist-get store :tasks))
            (external (plist-get store :external-tasks))
            (new-tasks (if task (cl-adjoin id tasks :test #'equal) tasks))
            (new-external (pcase origin
                            ('record (cl-adjoin id external :test #'equal))
                            ('forget (remove id external))
                            (_ external))))
       (unless (equal new-tasks tasks)
         (setq store (plist-put store :tasks new-tasks)))
       (unless (equal new-external external)
         (setq store (plist-put store :external-tasks new-external)))
       (unless (and (equal new-tasks tasks) (equal new-external external))
         (niwa-coordination--write workspace store))))))

(defun niwa-coordination-external-task-ids (session)
  "Return all IDs sharing SESSION's Inbox restriction, or nil if unrestricted."
  (when (niwa-session-p session)
    (let ((target (niwa-session-audit-target session)))
      (when-let* ((id (niwa-session-session-id target))
                  (workspace (niwa-session-workspace target))
                  (ids (plist-get (niwa-coordination-snapshot workspace) :external-tasks)))
        (when (member id ids) ids)))))

(defun niwa-coordination-externally-triggered-p (session)
  "Return non-nil if SESSION was started by Inbox or derived from such a task."
  (and (niwa-coordination-external-task-ids session) t))

(defun niwa-coordination-task-p (workspace task-id)
  "Return non-nil if TASK-ID is a saved task registered in WORKSPACE."
  (member task-id (plist-get (niwa-coordination--read workspace) :tasks)))

(defun niwa-coordination-launch-task
    (workspace name launch-request &optional session-id externally-triggered connection)
  "Start a root session in WORKSPACE named NAME per LAUNCH-REQUEST.
Save its resolved preset, provider and effort before dispatch.  Return the
resolved launch paired with the task id.  SESSION-ID is an optional
identity already reserved by the caller.  Record EXTERNALLY-TRIGGERED origin
before setting up the session's prompt.  CONNECTION, the thread's, selects its
verified checkout as the task's repository."
  (niwa-coordination-launch-resolved-task
   workspace name (niwa-launch-resolve launch-request) session-id externally-triggered connection))

(declare-function niwa-github-onboarding-target "niwa-github-onboarding"
                  (workspace connection &optional session-id directory))
(autoload 'niwa-github-onboarding-target "niwa-github-onboarding")

(defun niwa-coordination--connection-directory (workspace connection task-id)
  "Return TASK-ID's worktree of CONNECTION's checkout in WORKSPACE, or nil.
Nil means CONNECTION has no onboarded checkout, so the caller's ordinary
directory applies.  A checkout that cannot host the worktree signals rather
than falling back to the workspace root."
  (when-let* ((target (and connection (niwa-github-onboarding-target workspace connection))))
    (niwa-worktree-task-directory workspace task-id (plist-get target :root))))

(defun niwa-coordination-launch-resolved-task
    (workspace name launch session-id &optional externally-triggered connection)
  "Save SESSION-ID in WORKSPACE with NAME and resolved LAUNCH.
Register EXTERNALLY-TRIGGERED origin before creating its buffer.  Such a task
works in its own Git worktree when the workspace root is a checkout.  A task
for CONNECTION works in its own worktree of that connection's checkout
instead, whether or not it was externally triggered."
  (let* ((niwa-session-artifacts--reserved-id (and externally-triggered session-id))
         (session-id
          (if (and (or externally-triggered connection) (not session-id))
              (progn
                (require 'niwa-session-persistence)
                (niwa-session-persistence-allocate-session-id
                 (niwa-session-artifacts-sessions-dir workspace)))
            session-id))
         (_ (when externally-triggered
              (niwa-coordination-register-task workspace session-id t)))
         ;; Unrelated external tasks must not edit one checkout at once.
         (directory (or (niwa-coordination--connection-directory workspace connection session-id)
                        (and externally-triggered (niwa-worktree-task-directory workspace session-id))
                        (niwa-workspace-root workspace)))
         (buffer (niwa--chat-buffer name 'auto workspace directory nil nil session-id))
         (task-id (with-current-buffer buffer
                    (niwa-preset-apply (plist-get launch :preset) buffer)
                    (niwa-model-set-session-provider
                     niwa--session
                     (niwa-model-resolve-provider (plist-get launch :provider))
                     buffer)
                    (niwa-model-set-session-effort
                     niwa--session (plist-get launch :effort) buffer)
                    (niwa-session-artifacts-save niwa--session buffer nil t)
                    (niwa-session-session-id niwa--session))))
    ;; Every launched task is the owner's, before anything is sent to it.
    (unless externally-triggered
      (niwa-coordination-register-task workspace task-id))
    (with-current-buffer buffer (setq niwa-coordination-room-kind 'task))
    (cons launch task-id)))

(declare-function niwa-workspace-router-authorized-p "niwa-workspace-router" (session destination))
(autoload 'niwa-workspace-router-authorized-p "niwa-workspace-router")
(declare-function niwa-workspace-router-start "niwa-workspace-router"
                  (session destination id assignment launch-request origin))
(autoload 'niwa-workspace-router-start "niwa-workspace-router")

(autoload 'niwa-resource-inbox-address "niwa-resource")

(defun niwa-coordination-delegate (session assignment &optional launch-request task-id destination)
  "Send ASSIGNMENT on behalf of SESSION to an independent root.
Without TASK-ID, start a new root with the launch LAUNCH-REQUEST allows
\(`niwa-launch-resolve'); a rejection signals before anything is created or
sent.  With TASK-ID, a task SESSION launched earlier, send a follow-up to that
same session, which keeps its own preset and model.  The
assignment reaches the root as mail in its own mailbox.  An owner launch
may bind DESTINATION, a (CONNECTION . THREAD-ID) pair, before dispatch.
Return the stored request record."
  (let* ((workspace (niwa-session-workspace session))
         (id (niwa-coordination--request-id))
         (origin (niwa-coordination--origin session)))
    (when destination
      (unless (and (consp destination) (not task-id)
                   (or (niwa-coordination-owner-chat-turn-p session)
                       (niwa-workspace-router-authorized-p session destination)))
        (user-error "Only the owner chat or thread's Router can bind an Inbox thread"))
      (require 'niwa-workspace-inbox)
      (if (stringp (cdr destination))
          (progn
            (niwa-workspace-inbox-check-owner-destination workspace (car destination) (cdr destination))
            (setq assignment (concat assignment "\n\nThread: "
                                     (niwa-resource-inbox-address (car destination) "threads" (cdr destination)) "\n")))
        (unless (niwa-workspace-router-authorized-p session destination)
          (user-error "This one-off Router offer is not current in this turn"))))
    (if task-id
        (progn
          (when (cl-some #'identity (cl-loop for (_key value) on launch-request
                                             by #'cddr collect value))
            (user-error "A follow-up keeps the task's own setup"))
          (niwa-coordination--request workspace session id task-id assignment nil origin))
      (or (and destination (niwa-workspace-router-start session destination id assignment launch-request origin))
          (let* ((_ (when (consp (cdr destination))
                      (user-error "This one-off Router offer is no longer current")))
                 (result (niwa-coordination-launch-task
                          workspace (format "Task %s" (substring id 2 8)) launch-request nil
                          (niwa-coordination-externally-triggered-p session) (car destination))))
            (when destination
              (niwa-workspace-inbox-bind-owner-task
               workspace (car destination) (cdr destination) (cdr result)))
            (niwa-coordination--request workspace session id (cdr result) assignment
                                        (car result) origin))))))

(defun niwa-coordination--deliver (workspace id &optional retry)
  "Commit request ID's saved report in WORKSPACE to its requester's mailbox.
Mark the record `delivering' first.  RETRY resumes that phase when replay has
checked for an existing receipt.  An unavailable requester leaves the report
saved."
  (when-let* ((request (niwa-coordination--set-status workspace id 'delivering
                                                     :from (if retry '(delivering) '(reported)))))
    (cl-labels ((settle (status &rest keys)
                  (apply #'niwa-coordination--set-status workspace id status
                         :from '(delivering)
                         :delivery-generation (plist-get request :delivery-generation) keys)))
      ;; A definite failure keeps the body; uncertainty stays `delivering'.
      (unless (condition-case err
                  (niwa-coordination--send
                   workspace request 'REPORT (plist-get request :recipient-id)
                   (plist-get request :requester-id) (plist-get request :report)
                   (lambda (outcome)
                     (pcase outcome
                       ('skipped nil)
                       ('t (settle 'delivered :drop '(:report)))
                       ('nil (when (settle 'reported)
                               (niwa-coordination--surface-unsent workspace id "the commit failed"))))))
                (error (when (settle 'reported)
                         (niwa-coordination--surface-unsent workspace id (error-message-string err)))
                       t))
        (let* ((target (plist-get request :requester-id))
               (live (niwa-coordination--live-buffer target))
               (session (and live (buffer-local-value 'niwa--session live)))
               (destination (cond ((and session
                                       (not (equal (niwa-workspace-root workspace)
                                                   (niwa-workspace-root
                                                    (niwa-session-workspace session)))))
                                  'revoked)
                                  (live 'inaccessible)
                                  ((niwa-coordination--session-absent-p workspace target) 'gone)
                                  (t 'inaccessible)))
               (terminal (memq destination '(gone revoked))))
          (when (settle (if terminal 'undeliverable 'reported) :destination destination)
            (niwa-coordination--surface-unsent
             workspace id (pcase destination
                            ('gone "the requester was deleted")
                            ('revoked "the requester is outside this workspace")
                            (_ "the requester's store is inaccessible"))
             terminal)))))))

(defun niwa-coordination--surface-unsent (workspace id reason &optional terminal)
  "Tell the owner of WORKSPACE that request ID's report is unsent: REASON.
The report is saved, not delivered.  Unless TERMINAL, reopening the
requester or replaying can retry delivery."
  (niwa-diagnostic-warning
   (niwa-diagnostic-scope workspace) 'niwa
   (format "Report for request %s is saved, not delivered (%s); %s"
           id reason (if terminal "this address will not be retried"
                       "it is sent when the requester reopens"))
   :warning))

(defconst niwa-coordination-report-states '(progress ready blocked failed dropped)
  "States of a Delegate report; `progress' and `blocked' are not final.")

(defun niwa-coordination--report-body (state summary)
  "Return the mail body of a final report in STATE with SUMMARY."
  (if (eq state 'ready) summary
    (format "%s: %s" (capitalize (symbol-name state)) summary)))

(defvar niwa-coordination-report-changed-functions nil
  "Functions called with the workspace after a task report commits.")

(defun niwa-coordination--notify-blocker (workspace request)
  "Notify REQUEST's live requester in WORKSPACE without settling the request."
  (let* ((id (plist-get request :id))
         ;; A retry of the same blocker reuses its mail identity, never the final REPORT's.
         (mail-id (format "blocked:%s:%s" id (plist-get request :updated)))
         (failed (lambda ()
                   (niwa-diagnostic-message
                    (niwa-diagnostic-scope workspace)
                    "Blocker saved for %s but requester notification failed" id))))
    (condition-case nil
        (when-let* (((not (plist-get request :blocker-notified)))
                    (requester (niwa-coordination--live-requester workspace request))
                    ((not (niwa-coordination-mail-seen-p (niwa-session-root-buffer requester) mail-id))))
          (niwa-agent-control-enqueue-session-mail
           requester (list :type 'MAIL :id mail-id :held t
                           :sender (concat "session:" (plist-get request :recipient-id))
                           :recipient "/root" :timestamp (current-time)
                           :meta (list :origin (plist-get request :origin))
                           :payload (format "Request %s blocked: %s\nQuestion: %s"
                                            id (plist-get request :summary) (plist-get request :question)))
           (lambda (ok _error)
             (if (not ok) (funcall failed)
               ;; Offer the committed mail before any fallible coordination write.
               (when (niwa-agent-control-mark-wake requester mail-id)
                 (niwa-pending-inputs-offer-root-event requester))
               (condition-case err
                   (niwa-coordination--update
                    workspace id
                    (lambda (current)
                      ;; A late acknowledgement must not suppress a replacement.
                      (if (and (eq (plist-get current :state) 'blocked)
                               (equal (plist-get current :updated) (plist-get request :updated)))
                          (plist-put (copy-sequence current) :blocker-notified t)
                        current)))
                 (error (niwa-diagnostic-message
                         (niwa-diagnostic-scope workspace)
                         "Blocker delivered for %s but acknowledgement failed: %s"
                         id (error-message-string err))))))))
      (error (funcall failed)))))

(cl-defun niwa-coordination-report (session summary &optional (state 'ready)
                                            (question nil question-p))
  "Record SESSION's report for the request addressed to it.
SUMMARY is the outcome and evidence.  STATE is one of
`niwa-coordination-report-states'.  `ready', `failed' and `dropped' are final:
the report is delivered once.  `progress' is silent; a new blocker
notifies the live requester without closing the request.  QUESTION replaces
the one open question; nil or \"\" clears it and omitting it keeps it.  A
final report clears it.  Only the designated recipient of an outstanding
request can report."
  (unless (and (stringp summary) (string-match-p "\\S-" summary))
    (user-error "A report needs text"))
  (unless (memq state niwa-coordination-report-states)
    (user-error "Unknown report state: %s" state))
  (when (and question-p (not (stringp question))) (setq question nil))
  (when (equal question "") (setq question nil))
  (let* ((workspace (niwa-session-workspace session))
         (sid (niwa-session-session-id session))
         (buffer (niwa-coordination--live-buffer sid))
         (final (not (memq state '(progress blocked))))
         blocked
         (id (niwa-coordination--with-store
              workspace
              (lambda (store)
                (let* ((request (cl-find-if
                                 (lambda (r)
                                   (and (equal sid (plist-get r :recipient-id))
                                        (or (eq 'awaiting (plist-get r :status))
                                            (and buffer
                                                 (memq (niwa-coordination--phase r)
                                                       '(launching awaiting))
                                                 (niwa-coordination--assignment-consumed-p
                                                  buffer (plist-get r :id))))))
                                 (plist-get store :requests)))
                       (id (plist-get request :id)))
                  (unless id (user-error "No outstanding request is addressed to this session"))
                  (let ((open (if question-p question (plist-get request :question))))
                    (when (and (eq state 'blocked) (not open))
                      (user-error "A blocked report needs your one question"))
                    (niwa-coordination--update-in-store
                     workspace store id
                     (lambda (r)
                       (let ((r (copy-sequence r)))
                         (cond
                          (final
                           (cl-remf r :unknown-from)
                           (cl-remf r :question)
                           (cl-remf r :summary)
                           (setq r (plist-put (plist-put (plist-put r :status 'reported)
                                                         :state state)
                                              :report (niwa-coordination--report-body
                                                       state summary))))
                          ((and (eq state 'blocked) (eq state (plist-get request :state))
                                (equal summary (plist-get request :summary))
                                (equal open (plist-get request :question)))
                           (setq r request))
                          (t
                           (cl-remf r :question)
                           (setq r (plist-put (plist-put (plist-put r :state state)
                                                         :summary summary)
                                              :updated (float-time)))
                           (when open (setq r (plist-put r :question open)))))
                         (unless (eq r request) (cl-remf r :blocker-notified))
                         (when (eq state 'blocked) (setq blocked r))
                         r))))
                  id)))))
    (when final (niwa-coordination--deliver workspace id))
    (when blocked (niwa-coordination--notify-blocker workspace blocked))
    (condition-case err
        (run-hook-with-args 'niwa-coordination-report-changed-functions workspace)
      (error (niwa-diagnostic-message (niwa-diagnostic-scope workspace)
                                      "Task report refresh failed: %s" (error-message-string err))))
    (niwa-coordination--get workspace id)))

(defun niwa-coordination-task-report (workspace task-id &optional requests)
  "Return the open report of WORKSPACE's TASK-ID, or nil.
It is a plist of :state (a string), :summary, :question and :needsYou, for
the newest unsettled request addressed to the task, among REQUESTS when
given.  The owner's attention is wanted while a question is open."
  (when-let* ((request (cl-find-if
                        (lambda (r) (and (equal task-id (plist-get r :recipient-id))
                                         (memq (plist-get r :status) '(launching awaiting))))
                        (reverse (or requests
                                     (ignore-errors (niwa-coordination-requests workspace))))))
              (state (plist-get request :state)))
    (cl-flet ((cap (text) (if (> (length text) 500) (concat (substring text 0 497) "...") text)))
      (append (list :state (symbol-name state) :summary (cap (plist-get request :summary)))
              (when-let* ((question (plist-get request :question)))
                (list :question (cap question) :needsYou t))))))

(defun niwa-coordination-mail-seen-p (buffer mail-id)
  "Return non-nil when session BUFFER still holds mail MAIL-ID or has read it.
The mailbox and checkpoint cover coordination mail across segments.  Other
mail can have a transcript receipt, possibly sealed.  Tentative mailbox rows
never count."
  (or (niwa-agent-control-mail-committed-p
       (buffer-local-value 'niwa--session buffer) mail-id)
      (with-current-buffer buffer
        (or (member mail-id (plist-get niwa-selection-sealed :mail))
            (cl-some (lambda (span)
                       (equal (plist-get (plist-get span :record) :id) mail-id))
                     (niwa-transcript-audit-buffer-spans 'mailbox-receipt))))))

(defun niwa-coordination--assignment-consumed-p (buffer id)
  "Return non-nil if BUFFER has read request ID, not merely received it."
  (let ((mail-id (format "request:%s" id)))
    (and (not (niwa-agent-control-session-mail-record
               (buffer-local-value 'niwa--session buffer) mail-id))
         (niwa-coordination-mail-seen-p buffer mail-id))))

(defun niwa-coordination-visible-requests (session &optional id)
  "Return requests made or received by SESSION, optionally just ID.
Read only the route record, without reconciling mail."
  (car (niwa-coordination-request-view session id)))

(defun niwa-coordination--request-store-p (store)
  "Check STORE's route identities and displayed fields before presenting any row."
  (let ((seen (make-hash-table :test #'equal)))
    (cl-labels ((identifier (value) (and (stringp value) (not (string-empty-p value))))
                (text (value) (or (null value) (stringp value)))
                (record (value)
                  (and (plistp value)
                       (cl-loop with keys for (key _) on value by #'cddr
                                always (and (keywordp key) (not (memq key keys)) (push key keys))))))
      (and (cl-every #'identifier (plist-get store :external-tasks))
           (cl-loop for row in (plist-get store :requests)
                    always (and (record row)
                                (identifier (plist-get row :requester-id))
                                (identifier (plist-get row :recipient-id))
                                (memq (plist-get row :status)
                                      '(launching awaiting failed aborted lost reported delivering
                                                  delivered unknown undeliverable))
                                (or (null (plist-get row :state))
                                    (memq (plist-get row :state) niwa-coordination-report-states))
                                (memq (plist-get row :report-destination) '(nil gone revoked inaccessible))
                                (record (plist-get row :launch))
                                (text (plist-get (plist-get row :launch) :provider))
                                (text (plist-get row :summary))
                                (text (plist-get row :question))
                                (text (plist-get row :report))
                                (let ((id (plist-get row :id)))
                                  (and (identifier id) (not (gethash id seen)) (puthash id t seen)))))))))

(defun niwa-coordination-request-view (session &optional id)
  "Return SESSION's (ROWS . ALLOWED) for ID from one coordination snapshot.
ALLOWED is a table of Inbox-visible evidence holders, nil if unrestricted."
  (let* ((sid (niwa-session-session-id session))
         (store (condition-case nil
                    (niwa-coordination-snapshot (niwa-session-workspace session))
                  (error (user-error "Private request store unavailable"))))
         (target (niwa-session-audit-target session))
         (ids (plist-get store :external-tasks)))
    (unless (and (equal (niwa-session-workspace target) (niwa-session-workspace session))
                 (niwa-coordination--request-store-p store))
      (user-error "Private request store unavailable"))
    (cons (when (and (stringp sid) (not (string-empty-p sid)))
            (cl-loop for row in (plist-get store :requests)
                     when (and (or (not id) (equal id (plist-get row :id)))
                               (or (equal sid (plist-get row :requester-id))
                                   (equal sid (plist-get row :recipient-id))))
                     collect row))
          (when (member (niwa-session-session-id target) ids)
            (let ((table (make-hash-table :test #'equal)))
              (dolist (key ids table) (puthash key t table)))))))

(defun niwa-coordination--task-gone-p (workspace task-id)
  "Return non-nil on proof that TASK-ID in WORKSPACE is gone.
Unreadable or inaccessible storage is not proof of absence."
  (and (not (niwa-coordination--live-buffer task-id))
       (condition-case nil
           (let ((directory (file-name-concat
                             (niwa-session-artifacts-sessions-dir workspace)
                             task-id)))
             (or (niwa-coordination--session-absent-p workspace task-id)
                 (niwa-session-durability-dead-holder-p directory)))
         (error nil))))

(defun niwa-coordination--recheck-idle-task (workspace task-id)
  "Recheck whether WORKSPACE's idle TASK-ID still has work to report."
  (when-let* ((buffer (niwa-coordination--live-buffer task-id))
              (session (buffer-local-value 'niwa--session buffer))
              ((equal (niwa-workspace-root workspace)
                      (niwa-workspace-root (niwa-session-workspace session))))
              ((niwa-session-durability-lease-owned-p session))
              ((not (niwa-turn-busy-p buffer))))
    (with-current-buffer buffer (niwa-coordination-finish-task session))))

(defun niwa-coordination--settle-lost (workspace request &optional finished)
  "Settle WORKSPACE's REQUEST if no report can arrive from its task.
FINISHED is the data buffer of a task whose turn just settled.  Never
change the status of a report already saved, even if its sender is gone."
  (let ((id (plist-get request :id))
        (task-id (plist-get request :recipient-id)))
    (when (and (memq (niwa-coordination--phase request) '(launching awaiting))
               (not (plist-get request :report))
               (not (member id niwa-coordination--sending))
               (if finished
                   ;; A task waiting on its open question has not ended.
                   (and (not (plist-get request :question))
                        (niwa-coordination--assignment-consumed-p finished id))
                 (niwa-coordination--task-gone-p workspace task-id)))
      (when (eq 'lost (plist-get
                      (niwa-coordination--set-status workspace id 'lost
                                                     :from '(launching awaiting))
                      :status))
        (message "Task %s ended without reporting on request %s; see M-x niwa-coordination-status"
                 task-id id)
        (niwa-coordination--recheck-idle-task workspace (plist-get request :requester-id))
        t))))

(defun niwa-coordination-settle-lost-tasks (workspace)
  "Release WORKSPACE's pending requests whose tasks are definitively gone."
  (with-demoted-errors "niwa: could not settle lost tasks: %S"
    (dolist (request (niwa-coordination-requests workspace))
      (niwa-coordination--settle-lost workspace request))))

(defun niwa-coordination-finish-task (session &optional blocker)
  "Settle SESSION's consumed assignment at turn end, reporting BLOCKER if set."
  (when-let* (((eq niwa-coordination-room-kind 'task))
              (workspace (niwa-session-workspace session))
              (task-id (niwa-session-session-id session))
              ((or blocker
                   (not (or (niwa-agent-control-root-waiting-p session)
                            (niwa-coordination-outstanding-requests workspace task-id)
                            (cl-find 'REPORT (niwa-agent-control-context-mailbox session)
                                     :key (lambda (record) (plist-get record :type))))))))
    (dolist (request (niwa-coordination-requests workspace))
      (when (equal task-id (plist-get request :recipient-id))
        (if blocker
            (when (and (memq (niwa-coordination--phase request) '(launching awaiting))
                       (niwa-coordination--assignment-consumed-p
                        (current-buffer) (plist-get request :id)))
              (niwa-coordination-report session blocker 'failed))
          (niwa-coordination--settle-lost workspace request (current-buffer)))))))

(defun niwa-coordination-replay (session)
  "Settle the requests SESSION made that a close or crash left uncertain.
Settle on evidence of a receipt, or retry saved mail with its original ID.
Keep inaccessible deliveries `unknown'.  Recheck an idle task whose last
child may have ended while it was closed."
  (let ((workspace (niwa-session-workspace session))
        (sid (niwa-session-session-id session)))
    (dolist (request (niwa-coordination-requests workspace))
      (when (equal sid (plist-get request :requester-id))
        (let* ((id (plist-get request :id))
               (status (if (member id niwa-coordination--sending) 'live
                         (niwa-coordination--phase request)))
               (holder (pcase status
                         ('delivering sid)
                         ('launching (plist-get request :recipient-id)))))
          (cond
           ((niwa-coordination--settle-lost workspace request))
           ((eq status 'reported) (niwa-coordination--deliver workspace id))
           (holder
            (let* ((buffer (niwa-coordination--session-buffer workspace holder))
                   (launching (eq status 'launching))
                   (mail-id (format "%s:%s" (if launching "request" "report") id))
                   (seen (and buffer (niwa-coordination-mail-seen-p buffer mail-id))))
              (cond
               (seen
                (niwa-coordination--set-status workspace id (if launching 'awaiting 'delivered)
                                               :from (list status)
                                               :delivery-generation (plist-get request :delivery-generation)
                                               :drop (and (not launching) '(:report))))
               ((and buffer launching (plist-get request :assignment))
                (when-let* ((current (niwa-coordination--get workspace id))
                            ((eq 'launching (niwa-coordination--phase current))))
                  (unless (niwa-coordination--dispatch-assignment workspace current)
                    (niwa-coordination--set-status workspace id 'unknown :from '(launching)))))
               ((and buffer (not launching) (plist-get request :report))
                (niwa-coordination--deliver workspace id t))
               (t (niwa-coordination--set-status workspace id 'unknown :from (list status)
                                                 :delivery-generation
                                                 (plist-get request :delivery-generation))))))))))
    (niwa-coordination--recheck-idle-task workspace sid)))

(defun niwa-coordination-abort-task (session)
  "Settle SESSION's accepted assignment when its running turn is aborted.
An unread assignment has not started; an already saved report still delivers."
  (when (eq niwa-coordination-room-kind 'task)
    (let ((workspace (niwa-session-workspace session))
          (task-id (niwa-session-session-id session)))
      (when-let* ((request (cl-find-if
                            (lambda (r)
                              (and (equal task-id (plist-get r :recipient-id))
                                   (memq (niwa-coordination--phase r) '(launching awaiting))))
                            (niwa-coordination-requests workspace)))
                  (id (plist-get request :id))
                  (mail-id (format "request:%s" id))
                  ((not (niwa-agent-control-session-mail-record session mail-id)))
                  ((or (eq 'awaiting (plist-get request :status))
                       (niwa-coordination-mail-seen-p (current-buffer) mail-id))))
        (when (niwa-coordination--set-status workspace id 'aborted
                                             :from '(launching awaiting))
          (niwa-coordination--recheck-idle-task workspace (plist-get request :requester-id)))))))

(defun niwa-coordination-outstanding-requests (workspace session-id)
  "Return requests still pinning their return address SESSION-ID in WORKSPACE."
  (cl-remove-if-not
   (lambda (request)
     (and (equal session-id (plist-get request :requester-id))
          (memq (plist-get request :status)
                '(launching awaiting reported delivering unknown))))
   (niwa-coordination-requests workspace)))

(defun niwa-coordination-acknowledged-mail-ids (session ids)
  "Return the subset of IDS settled in SESSION's workspace request store.
A fork can retain an original recipient's receipt; the mail ID identifies
the delivery regardless of which transcript now holds it."
  (when-let* ((ids) (workspace (niwa-session-workspace session)))
    (let ((wanted (make-hash-table :test #'equal)) acknowledged)
      (dolist (id ids) (puthash id t wanted))
      (dolist (request (ignore-errors (niwa-coordination-requests workspace)))
        (let ((id (plist-get request :id)) (status (plist-get request :status)))
          (when (eq status 'delivered)
            (let ((report (concat "report:" id)))
              (when (gethash report wanted) (push report acknowledged))))
          (when (or (memq status '(delivered undeliverable))
                    (and (memq status '(lost aborted failed))
                         (plist-get request :assignment-acknowledged)))
            (let ((assignment (concat "request:" id)))
              (when (gethash assignment wanted) (push assignment acknowledged))))))
      acknowledged)))

(defun niwa-coordination-clear-blocker (session)
  "Return why /clear must refuse in SESSION, or nil.
A request without a confirmed outcome, or a report without a confirmed
receipt, keeps the requester's history: clearing would orphan the return
address.  A delivered, failed or aborted request lets go; `unknown' stays open."
  (when-let* ((sid (niwa-session-session-id session))
              (open (niwa-coordination-outstanding-requests
                     (niwa-session-workspace session) sid)))
    (format "Not cleared: %s. Nothing was interrupted; see M-x niwa-coordination-status"
            (mapconcat (lambda (r)
                         (format "request %s is %s in task session %s"
                                 (plist-get r :id) (plist-get r :status)
                                 (plist-get r :recipient-id)))
                       open "; "))))

(defvar niwa-coordination--ids-memo nil
  "The last record's identity and navigation: (KEY . NAVIGATION), or nil.")

(defun niwa-coordination-navigation (workspace)
  "Return (CHAT-ID . TASK-IDS) from WORKSPACE's coordination record.
TASK-IDS covers launched tasks and request recipients, not requesters.
Return `:unknown' when the record cannot be read."
  (if (not (niwa-workspace-p workspace))
      nil
    (condition-case nil
        (let* ((file (niwa-coordination--file workspace))
               (identity (file-attributes file 'integer))
               ;; The record's own identity (file, inode, size and
               ;; modification time), checked on every call: a rewrite is never
               ;; missed.  Access and status-change times are left out: merely
               ;; reading the file can move them.
               (key (and identity
                         (list file (nth 10 identity) (nth 7 identity)
                               (nth 5 identity))))
               (hit (and key (equal key (car niwa-coordination--ids-memo)))))
          (if hit
              (cdr niwa-coordination--ids-memo)
            (let* ((store (niwa-coordination-snapshot workspace))
                   (navigation
                    (cons (plist-get store :chat-id)
                          (delq nil (append (plist-get store :tasks)
                                            (mapcar (lambda (r) (plist-get r :recipient-id))
                                                    (plist-get store :requests)))))))
              (setq niwa-coordination--ids-memo (and key (cons key navigation)))
              navigation)))
      (error :unknown))))

(defun niwa-coordination-reserved-ids (workspace)
  "Return the session ids only an owner may list or open in WORKSPACE's lobby.
Return `:unknown' when the coordination record cannot be read."
  (let ((navigation (niwa-coordination-navigation workspace)))
    (if (and (consp navigation) (null (car navigation)))
        (cdr navigation)
      navigation)))

(defun niwa-coordination-navigation-kind (navigation id)
  "Return the kind of ID in NAVIGATION, or nil if unknown or ordinary."
  (cond ((null id) nil)
        ((equal id (car-safe navigation)) 'workspace)
        ((member id (cdr-safe navigation)) 'task)))

(defun niwa-coordination-reserved-p (workspace session-id)
  "Return non-nil when SESSION-ID is reserved to WORKSPACE's owner.
An unreadable record reserves everything."
  (let ((ids (niwa-coordination-reserved-ids workspace)))
    (or (eq ids :unknown) (and (member session-id ids) t))))

(defun niwa-coordination-open (workspace session-id)
  "Select the existing session SESSION-ID of WORKSPACE for its owner.
Return its data buffer."
  (unless (niwa-coordination-reserved-p workspace session-id)
    (user-error "Session %s is not part of a delegation" session-id))
  (if-let* ((buffer (niwa-coordination--session-buffer workspace session-id)))
      (progn (with-current-buffer buffer
               (setq niwa-coordination-room-kind
                     (niwa-coordination-navigation-kind
                      (niwa-coordination-navigation workspace) session-id)))
             (niwa-coordination-release-held buffer)
             (niwa--display-chat-buffer buffer)
             buffer)
    (user-error "Session %s is unavailable" session-id)))

;;;###autoload
(autoload 'niwa-connections-activate-workspace "niwa-connector-settings")

;;;###autoload
(defun niwa-coordination-workspace-chat (&optional workspace)
  "Open WORKSPACE's owner chat, creating it the first time.
Interactively use the current workspace."
  (interactive)
  (let* ((workspace (or workspace (niwa-workspace-current)))
         (buffer (niwa-coordination-chat workspace)))
    (with-current-buffer buffer (setq niwa-coordination-room-kind 'workspace))
    (niwa--display-chat-buffer buffer)
    (niwa-connections-activate-workspace workspace)
    buffer))

(defun niwa-coordination-show-status (workspace)
  "Show WORKSPACE's chat and delegated requests beside the selected window.
The buttons open the live roots.  No window is replaced and no buffer is
selected, so a refusal can point at the task without disturbing the caller."
  (with-current-buffer (get-buffer-create "*niwa tasks*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert-text-button
       (format "Workspace · %s" (niwa-workspace-name workspace))
       'action (lambda (_) (niwa-coordination-workspace-chat workspace))
       'follow-link t)
      (insert "\n")
      (insert "\n" (propertize "Tasks" 'face 'bold) "\n")
      (let* ((navigation (niwa-coordination-navigation workspace))
             (ids (cdr-safe navigation)))
        (cond
         ((eq navigation :unknown) (insert "  Could not read tasks.\n"))
         ((null ids) (insert "  No tasks yet.\n"))
         (t
          (let ((saved (niwa-session-persistence-list-sessions workspace))
                (requests (reverse (niwa-coordination-requests workspace))))
            (dolist (id (delete-dups (copy-sequence ids)))
              (let* ((live (niwa-coordination--live-buffer id))
                     (summary (seq-some
                               (lambda (entry)
                                 (let ((summary (plist-get entry :summary)))
                                   (and (equal id (plist-get summary :session-id)) summary)))
                               saved))
                     (name (or (and live (niwa-session-name
                                          (buffer-local-value 'niwa--session live)))
                               (plist-get summary :session-name) id))
                     (request (seq-find (lambda (r) (equal id (plist-get r :recipient-id))) requests)))
                (insert "  ")
                (insert-text-button name 'follow-link t
                                    'action (lambda (_) (niwa-coordination-open workspace id)))
                (when request (insert (format "  %s" (plist-get request :status))))
                (when-let* ((report (niwa-coordination-task-report workspace id)))
                  (insert (format "  %s" (plist-get report :state)))
                  (when-let* ((question (plist-get report :question)))
                    (insert (propertize (format "  needs you: %s" question) 'face 'warning))))
                (insert "\n"))))))))
    (special-mode)
    (display-buffer (current-buffer)
                    '(display-buffer-pop-up-window (inhibit-same-window . t)))))

;;;###autoload
(defun niwa-coordination-status ()
  "Show this workspace's delegated requests with a link to open each task."
  (interactive)
  (niwa-coordination-show-status
   (if (bound-and-true-p niwa--session)
       (niwa-session-workspace niwa--session)
     (niwa-workspace-current))))

(declare-function niwa-workspace-inbox-reconcile-session "niwa-workspace-inbox" (session))
(autoload 'niwa-workspace-inbox-reconcile-session "niwa-workspace-inbox")

(defun niwa-coordination--on-session-start ()
  "Reconcile Inbox and settle uncertain requests when saved state exists."
  (when-let* ((session (bound-and-true-p niwa--session))
              (workspace (niwa-session-workspace session)))
    (when (file-exists-p (file-name-concat (niwa-workspace-state-dir workspace)
                                         "state" "inbox.eld"))
      (niwa-workspace-inbox-reconcile-session session))
    (when (file-exists-p (niwa-coordination--file workspace))
      (setq niwa-coordination-room-kind
            (niwa-coordination-navigation-kind
             (niwa-coordination-navigation workspace)
             (niwa-session-session-id session)))
      (niwa-coordination-replay session))))

(add-hook 'niwa-session-start-hook #'niwa-coordination--on-session-start)

(provide 'niwa-coordination)
;;; niwa-coordination.el ends here
