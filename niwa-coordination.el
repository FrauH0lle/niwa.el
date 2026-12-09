;;; niwa-coordination.el --- Workspace chat, delegated tasks and addressed reports -*- lexical-binding: t -*-

;;; Commentary:

;; One owner chat per workspace can hand work to independent root sessions
;; and receive one addressed report back.  A task is an ordinary saved root
;; with its own preset, model and composer; the owner opens and steers it
;; directly.  Nothing of the requester's transcript, identity or credentials
;; is copied: the task receives the assignment text only.
;;
;; Bodies live in one place, the recipient's durable root mailbox: a REQUEST
;; for the task, a REPORT for the requester, each committed by
;; `niwa-agent-control-enqueue-session-mail' under a stable id (`request:ID',
;; `report:ID') that the receiving transcript's receipt later repeats.  The
;; workspace record `.niwa/state/coordination.eld' holds only the owner chat's session
;; id and, per request, the route (requester, recipient, resolved launch) and
;; a status.  It carries a report body only between the task's `report' and the
;; requester's mailbox commit, so a closed or unreachable requester loses nothing.
;;
;;   launching -> awaiting -> reported -> delivering -> delivered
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
(require 'niwa-structs)
(require 'niwa-workspace)

;; `niwa-chat'
(declare-function niwa--chat-buffer "niwa-chat"
                  (session-name &optional create workspace working-directory))
(declare-function niwa--display-chat-buffer "niwa-chat" (chat-buffer))
(declare-function niwa-workspace-current "niwa-workspace" ())
(declare-function niwa--ensure-chat-preset "niwa-chat" (buffer))
(declare-function niwa--workspace-sessions "niwa-chat" (workspace))
;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-save "niwa-session-artifacts"
                  (session buffer &optional a b))
;; `niwa-session-persistence'
(declare-function niwa-session-persistence-resume-id "niwa-session-persistence"
                  (workspace session-id))
(declare-function niwa-session-persistence-list-sessions "niwa-session-catalog"
                  (workspace &optional cached observe-sidecar))
(autoload 'niwa-session-persistence-list-sessions "niwa-session-catalog")
;; `niwa-session-control-transfer'
(declare-function niwa-session-control-transfer-root-buffer-for-id
                  "niwa-session-control-transfer" (session-id))
;; `niwa-models'
(declare-function niwa-model-resolve-provider "niwa-models" (spec &optional noerror))
(declare-function niwa-model-set-session-provider "niwa-models"
                  (session provider &optional buffer))
(declare-function niwa-model-set-session-effort "niwa-models"
                  (session effort &optional buffer))
;; `niwa-agent-control'
(declare-function niwa-agent-control-enqueue-session-mail "niwa-agent-control"
                  (session record acknowledge))
(declare-function niwa-agent-control-mail-committed-p "niwa-agent-control"
                  (session id))
;; `niwa-pending-inputs'
(defvar niwa-view--turn-guest-attribution)
(defvar niwa-view--pending-guest-attribution)
;; `niwa-permission-mode'
(declare-function niwa-permission-mode-effective "niwa-permission-mode"
                  (&optional session data-buffer surface-buffer request invocation))
(defconst niwa-coordination--mode-rank '(ask edits full-auto)
  "Permission modes, narrowest first.")

;; `niwa-cockpit'
(declare-function niwa-cockpit-workspace-context "niwa-cockpit"
                  (workspace &optional origin-buffer))
(autoload 'niwa-cockpit-workspace-context "niwa-cockpit")
;; `niwa-collaboration'
(declare-function niwa-collaboration--room-for-buffer "niwa-collaboration"
                  (data-buffer))
;; `niwa-transcript'
(declare-function niwa-transcript-audit-buffer-spans "niwa-transcript" (kind))
;; `niwa-workspace-permissions'
(declare-function niwa-workspace-permissions-open "niwa-workspace-permissions"
                  (&optional context))
(autoload 'niwa-workspace-permissions-open "niwa-workspace-permissions")
(declare-function niwa-workspace-permissions-pending-count
                  "niwa-workspace-permissions" (workspace))
(autoload 'niwa-workspace-permissions-pending-count "niwa-workspace-permissions")

(defun niwa-coordination--file (workspace)
  "Return WORKSPACE's coordination record file."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "coordination.eld"))

(defun niwa-coordination--read (workspace)
  "Return WORKSPACE's coordination plist, or nil when none was ever written.
An unreadable record signals: unknown is not absent."
  (let ((file (niwa-coordination--file workspace)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer))))))

(defun niwa-coordination--write (workspace store)
  "Replace WORKSPACE's coordination record with STORE, atomically."
  (let* ((file (niwa-coordination--file workspace))
         (temporary (make-temp-file (concat file "."))))
    (make-directory (file-name-directory file) t)
    (with-temp-file temporary (prin1 store (current-buffer)))
    (rename-file temporary file t)
    store))

(defun niwa-coordination-requests (workspace)
  "Return WORKSPACE's request records, oldest first."
  (plist-get (niwa-coordination--read workspace) :requests))

(defvar-local niwa-coordination-room-kind nil
  "Navigation kind of this data buffer: `workspace', `task', or nil.")

(defun niwa-coordination--update (workspace id function)
  "Replace request ID of WORKSPACE with FUNCTION's result for it.
Without a record for ID, FUNCTION receives nil and its result is appended."
  (let* ((store (niwa-coordination--read workspace))
         (requests (plist-get store :requests))
         (record (funcall function (cl-find id requests
                                           :key (lambda (r) (plist-get r :id))
                                           :test #'equal))))
    (niwa-coordination--write
     workspace
     (plist-put store :requests
                (if (cl-find id requests :key (lambda (r) (plist-get r :id))
                             :test #'equal)
                    (mapcar (lambda (r) (if (equal id (plist-get r :id)) record r))
                            requests)
                  (append requests (list record)))))
    record))

(defun niwa-coordination--get (workspace id)
  "Return WORKSPACE's request ID, or nil."
  (cl-find id (niwa-coordination-requests workspace)
           :key (lambda (r) (plist-get r :id)) :test #'equal))

(defun niwa-coordination--set-status (workspace id status &rest keys)
  "Set request ID's STATUS in WORKSPACE, with KEYS; a `:drop' key list is removed."
  (niwa-coordination--update
   workspace id
   (lambda (r)
     (let ((r (copy-sequence r)))
       (dolist (key (plist-get keys :drop)) (cl-remf r key))
       (plist-put r :status status)))))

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

(defun niwa-coordination-release-held (buffer)
  "Let the owner chat or task BUFFER read mail held for it, and offer its turn.
Called wherever the owner really opens a delegation root; a report sent while
nobody had it open is only read from here on."
  (let ((session (buffer-local-value 'niwa--session buffer)))
    (when (niwa-agent-control-release-held-mail session)
      (niwa-pending-inputs-offer-root-event session buffer))
    buffer))

(defun niwa-coordination-chat (workspace)
  "Return the data buffer of WORKSPACE's owner chat, creating it once.
The chat is an ordinary saved root; a stored id that cannot be resumed is an
error, never a reason to create another chat under the same address."
  (let ((id (plist-get (niwa-coordination--read workspace) :chat-id)))
    (if id
        (niwa-coordination-release-held
         (or (niwa-coordination--session-buffer workspace id)
             (user-error "Workspace chat session %s is unavailable" id)))
      (niwa-coordination--ensure-name-free workspace "Workspace chat")
      (let ((buffer (niwa--chat-buffer "Workspace chat" t workspace
                                       (niwa-workspace-root workspace))))
        (niwa--ensure-chat-preset buffer)
        (with-current-buffer buffer
          (niwa-session-artifacts-save niwa--session buffer nil t)
          (niwa-coordination--write
           workspace
           (plist-put (niwa-coordination--read workspace) :chat-id
                      (niwa-session-session-id niwa--session))))
        buffer))))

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

(defun niwa-coordination-turn-capped-p (session)
  "Return non-nil when SESSION's running turn is a delegation root's capped one.
Only the workspace chat and its tasks are reserved; an ordinary session's turns
are never capped here."
  (and (niwa-coordination-reserved-p (niwa-session-workspace session)
                                     (niwa-session-session-id session))
       (not (eq 'owner (niwa-coordination-turn-kind session)))))

(defvar niwa-turn-settled-functions)
(declare-function niwa-current-turn "niwa-turn" (session))

(defvar-local niwa-coordination--capped-settled-turn nil
  "Reserved turn number of the last capped turn that settled in this buffer.")

(defun niwa-coordination--note-settled-turn (_outcome)
  "Remember the settling turn when it was capped.
Runs from `niwa-turn-settled-functions' ahead of the hooks that consume the
turn's attribution."
  (when-let* ((session (bound-and-true-p niwa--session))
              ((niwa-coordination-turn-capped-p session)))
    (setq niwa-coordination--capped-settled-turn
          (niwa-current-turn session))))

(defun niwa-coordination-goal-continuation-blocked-p (session)
  "Return non-nil when SESSION's Goal may not continue on its own now.
The last turn to settle was a collaborator's: its text is in context, so
only a later turn of the owner's resumes the Goal.  No state outlives that
next turn."
  (when-let* ((buffer (niwa-session-root-buffer session))
              ((buffer-live-p buffer))
              (turn (buffer-local-value 'niwa-coordination--capped-settled-turn
                                        buffer)))
    (<= (or (niwa-session-turn-count session) 0) turn)))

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
  "Return why SESSION may not delegate, or nil when it may.
Only the workspace chat and the tasks it delegated to are authorised; an
ordinary root never is.  The running turn's own provenance decides, never who
happens to be connected: a full guest's prompt may launch as a collaborator
\(`niwa-coordination--origin'), a revoked one or a continuation of one may not.
An unreadable record denies."
  (let ((ids (niwa-coordination-reserved-ids (niwa-session-workspace session))))
    (cond
     ((eq ids :unknown) "The workspace coordination record is unreadable")
     ((not (member (niwa-session-session-id session) ids))
      "Delegate is only for the workspace chat and its tasks")
     ((eq 'invalid (niwa-coordination-turn-kind session))
      "This turn was written through a link that no longer holds")
     ((eq 'continuation (niwa-coordination-turn-kind session))
      "This turn continues a collaborator's work"))))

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
            "collaborator, within a narrowed permission mode and without "
            "changing policy.  Forwarding a link gives its holder the same "
            "access until you stop or restart sharing.")))

(defun niwa-coordination-cap-turn (data-buffer attribution)
  "Narrow DATA-BUFFER's next request unless ATTRIBUTION is an owner's.
A collaborator's prompt, or a wake carrying a collaborator's mail, runs in the
narrowest mode (`ask') whatever the session's baseline: the existing request
override, so it never widens anything."
  (when-let* (((buffer-live-p data-buffer))
              (session (buffer-local-value 'niwa--session data-buffer))
              ((niwa-coordination-reserved-p (niwa-session-workspace session)
                                             (niwa-session-session-id session)))
              ((not (eq 'owner (niwa-coordination--attribution-kind
                                data-buffer attribution))))
              ((> (or (cl-position (niwa-permission-mode-effective session data-buffer)
                                   niwa-coordination--mode-rank)
                      0)
                  0)))
    (with-current-buffer data-buffer
      (setq niwa--pending-permission-mode 'ask))))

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
    (and (niwa-coordination-turn-capped-p session) 'owner)))

(defconst niwa-coordination-capped-tools
  '("Schedule" "CreateGoal" "Monitor" "Agent" "Bash" "Eval" "WriteStdin")
  "Tools a capped turn may not use.
Each can start unattended re-entry: a schedule, a goal, a monitor, a background
agent, or a yielded execution whose completion wakes the chat as the owner.")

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

(defun niwa-coordination-goal-denial (session)
  "Return why SESSION's running turn may not change a Goal, or nil."
  (when (and (niwa-coordination-reserved-p (niwa-session-workspace session)
                                           (niwa-session-session-id session))
             (not (eq 'owner (niwa-coordination-turn-kind session))))
    "A collaborator's turn cannot change a Goal"))

(defun niwa-coordination--requester-scope (session)
  "Return SESSION's effective mode now, from its own data buffer.
This includes the narrower scope of the turn running in that buffer, whichever
buffer is current when the caller asks."
  (niwa-permission-mode-effective session (niwa-session-root-buffer session)))

(defun niwa-coordination--within-ceiling-p (requester-mode target-session)
  "Return non-nil when TARGET-SESSION is no more permissive than REQUESTER-MODE.
REQUESTER-MODE is the snapshot from `niwa-coordination--requester-scope', taken
before any task buffer is entered; the target's is its own session mode, never
a silent full-auto."
  (<= (or (cl-position (niwa-permission-mode-effective target-session)
                       niwa-coordination--mode-rank)
          0)
      (or (cl-position requester-mode niwa-coordination--mode-rank) 0)))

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

(defun niwa-coordination--send (workspace id type sender target-id text done)
  "Commit TYPE mail TEXT from SENDER to session TARGET-ID's mailbox for request ID.
DONE receives non-nil on a committed receipt, nil on a failed commit.  Return
nil, committing nothing, when TARGET-ID is unavailable in WORKSPACE."
  (let* ((was-live (and (niwa-coordination--live-buffer target-id) t))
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
                         :origin (plist-get (niwa-coordination--get workspace id) :origin)
                         :task-session (if (eq type 'REPORT) sender target-id)))
       (lambda (success _error) (funcall done success)))
      t)))

(defun niwa-coordination--request (workspace session id task-id assignment launch
                                             &optional origin)
  "Record request ID of WORKSPACE from SESSION to TASK-ID; commit its REQUEST mail.
ASSIGNMENT is the mail body and LAUNCH the resolved launch kept for display.
The commit acknowledges later; until then the request is `launching'."
  (niwa-coordination--update
   workspace id
   (lambda (_) (list :id id :requester-id (niwa-session-session-id session)
                     :recipient-id task-id :launch launch :status 'launching
                     :origin (or origin (list :kind 'owner)))))
  (unless (niwa-coordination--send
           workspace id 'REQUEST (niwa-session-session-id session) task-id
           (concat assignment
                   "\n\nWhen finished, send one report to the requester with "
                   "the Delegate tool's report action.")
           (lambda (success)
             (niwa-coordination--set-status workspace id
                                            (if success 'awaiting 'failed))))
    (niwa-coordination--set-status workspace id 'failed)
    (user-error "Request %s could not be delivered to task session %s"
                id task-id))
  (niwa-coordination--get workspace id))

(defun niwa-coordination--follow-up-target (session task-id)
  "Return SESSION's earlier request to TASK-ID, refusing an unfit target.
A task is addressable only by the session that launched it, and only while
it owes no report."
  (let* ((sid (niwa-session-session-id session))
         (requests (niwa-coordination-requests (niwa-session-workspace session)))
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

(defun niwa-coordination-launch-task (workspace name launch-request &optional ceiling)
  "Start a new root session in WORKSPACE named NAME per LAUNCH-REQUEST.
Applies the resolved preset, sets `ask' before any dispatch, then the
resolved provider/effort, and saves the session before anything is sent to
it.  CEILING, when non-nil, is the narrowest permission mode
\(`niwa-coordination--mode-rank') the new task may run at; a session-delegated
launch passes its own effective scope so it cannot escalate.  A
workspace-authorized launch with no delegating session (for example a
Workspace Inbox start rule) passes nil and skips that check.  Return
\(LAUNCH . TASK-ID).  A ceiling breach kills the created buffer and signals
`user-error' before anything else observes it."
  (let* ((launch (niwa-launch-resolve launch-request))
         (buffer (niwa--chat-buffer name t workspace (niwa-workspace-root workspace)))
         (task-id (with-current-buffer buffer
                    (niwa-preset-apply (plist-get launch :preset) buffer)
                    ;; Narrowest mode, set and saved before any dispatch: the
                    ;; global default or the requester never lifts it.
                    (niwa-permission-mode-set-raw 'ask)
                    (when (and ceiling
                               (not (niwa-coordination--within-ceiling-p ceiling niwa--session)))
                      (let (kill-buffer-query-functions)
                        (when-let* ((view niwa--view-buffer)) (kill-buffer view))
                        (kill-buffer buffer))
                      (user-error "A delegated task would be more permissive than this session; not started"))
                    (niwa-model-set-session-provider
                     niwa--session
                     (niwa-model-resolve-provider (plist-get launch :provider))
                     buffer)
                    (niwa-model-set-session-effort
                     niwa--session (plist-get launch :effort) buffer)
                    (niwa-session-artifacts-save niwa--session buffer nil t)
                    (niwa-session-session-id niwa--session))))
    ;; Every launched task is the owner's, before anything is sent to it.
    (let ((store (niwa-coordination--read workspace)))
      (niwa-coordination--write
       workspace (plist-put store :tasks (cons task-id (plist-get store :tasks)))))
    (with-current-buffer buffer (setq niwa-coordination-room-kind 'task))
    (cons launch task-id)))

(defun niwa-coordination-delegate (session assignment &optional launch-request task-id)
  "Send ASSIGNMENT on behalf of SESSION to an independent root.
Without TASK-ID, start a new root with the launch LAUNCH-REQUEST allows
\(`niwa-launch-resolve'); a rejection signals before anything is created or
sent.  With TASK-ID, a task SESSION launched earlier, send a follow-up to that
same session, which keeps its own preset, model and permissions.  The
assignment reaches the root as mail in its own mailbox.  Return the stored
request record."
  (let* ((workspace (niwa-session-workspace session))
         (id (niwa-coordination--request-id))
         (scope (niwa-coordination--requester-scope session))
         (origin (niwa-coordination--origin session)))
    (if task-id
        (let ((own (progn
                     (when (eq 'collaborator (plist-get origin :kind))
                       (user-error "A collaborator can start new tasks, not steer existing ones"))
                     (niwa-coordination--follow-up-target session task-id))))
          (unless (niwa-coordination--within-ceiling-p
                   scope (buffer-local-value 'niwa--session
                                               (or (niwa-coordination--session-buffer
                                                    workspace task-id)
                                                   (user-error "Task %s is unavailable"
                                                               task-id))))
            (user-error "Task %s is more permissive than this session; not sent"
                        task-id))
          (when (cl-some #'identity (cl-loop for (_key value) on launch-request
                                             by #'cddr collect value))
            (user-error "A follow-up keeps the task's own setup"))
          (niwa-coordination--request workspace session id task-id assignment
                                      (plist-get own :launch) origin))
      (let* ((result (niwa-coordination-launch-task
                      workspace (format "Task %s" (substring id 2 8))
                      launch-request scope)))
        (niwa-coordination--request workspace session id (cdr result) assignment
                                    (car result) origin)))))

(defun niwa-coordination--deliver (workspace id)
  "Commit request ID's saved report in WORKSPACE to its requester's mailbox.
The record is marked `delivering' first, so a lost acknowledgement leaves a
state replay can examine but never blindly repeat.  An unavailable requester
leaves the report saved."
  (when-let* ((request (niwa-coordination--get workspace id))
              ((eq 'reported (plist-get request :status))))
    (niwa-coordination--set-status workspace id 'delivering)
    ;; A refusal or error signalled before the commit leaves the report exactly
    ;; as the task wrote it, still `reported'; only a lost acknowledgement after
    ;; a possible commit stays `delivering' for replay to classify.
    (unless (condition-case err
                (niwa-coordination--send
                 workspace id 'REPORT (plist-get request :recipient-id)
                 (plist-get request :requester-id) (plist-get request :report)
                 (lambda (success)
                   ;; Received: the body is now the requester's mail alone.
                   (if success
                       (niwa-coordination--set-status workspace id 'delivered
                                                      :drop '(:report))
                     (niwa-coordination--set-status workspace id 'reported)
                     (niwa-coordination--surface-unsent workspace id
                                                        "the commit failed"))))
              (error (niwa-coordination--set-status workspace id 'reported)
                     (niwa-coordination--surface-unsent
                      workspace id (error-message-string err))
                     t))
      (niwa-coordination--set-status workspace id 'reported)
      (niwa-coordination--surface-unsent workspace id "the requester is unavailable"))))

(defun niwa-coordination--surface-unsent (workspace id reason)
  "Tell the owner of WORKSPACE that request ID's report is unsent: REASON.
The report is saved, not delivered.
Nothing retries on its own; reopening the requester or its replay does."
  (niwa-diagnostic-warning
   (niwa-diagnostic-scope workspace) 'niwa
   (format "Report for request %s is saved, not delivered (%s); it is sent when the requester reopens"
           id reason)
   :warning))

(defun niwa-coordination-report (session text)
  "Record SESSION's report TEXT for the request addressed to it, then deliver it.
Only the designated recipient of an outstanding request can report, once."
  (let* ((workspace (niwa-session-workspace session))
         (request (cl-find-if
                   (lambda (r) (and (equal (niwa-session-session-id session)
                                           (plist-get r :recipient-id))
                                    (eq 'awaiting (plist-get r :status))))
                   (niwa-coordination-requests workspace))))
    (unless request
      (user-error "No outstanding request is addressed to this session"))
    (unless (and (stringp text) (string-match-p "\\S-" text))
      (user-error "A report needs text"))
    (niwa-coordination--update
     workspace (plist-get request :id)
     (lambda (r) (plist-put (plist-put (copy-sequence r) :status 'reported)
                            :report text)))
    (niwa-coordination--deliver workspace (plist-get request :id))
    (niwa-coordination--get workspace (plist-get request :id))))

(defun niwa-coordination-mail-seen-p (buffer mail-id)
  "Return non-nil when session BUFFER still holds mail MAIL-ID or has read it.
Only a durably committed mailbox record counts, never a merely tentative
one from a concurrent prepare/pending commit batch -- a retry mid-flight
with that same batch must not be mistaken for already-settled evidence."
  (or (niwa-agent-control-mail-committed-p
       (buffer-local-value 'niwa--session buffer) mail-id)
      (with-current-buffer buffer
        (cl-some (lambda (span)
                   (equal (plist-get (plist-get span :record) :id) mail-id))
                 (niwa-transcript-audit-buffer-spans 'mailbox-receipt)))))

(defun niwa-coordination-replay (session)
  "Settle the requests SESSION made that a close or crash left uncertain.
A saved report is delivered; a commit with a lost acknowledgement becomes
settled only on evidence of the mail, otherwise `unknown'."
  (let ((workspace (niwa-session-workspace session))
        (sid (niwa-session-session-id session)))
    (dolist (request (niwa-coordination-requests workspace))
      (when (equal sid (plist-get request :requester-id))
        (let* ((id (plist-get request :id))
               (status (if (member id niwa-coordination--sending) 'live
                         (plist-get request :status)))
               (holder (pcase status
                         ('delivering sid)
                         ('launching (plist-get request :recipient-id)))))
          (if (eq status 'reported)
              (niwa-coordination--deliver workspace id)
            (when holder
              (let ((buffer (niwa-coordination--session-buffer workspace holder)))
                (niwa-coordination--set-status
                 workspace id
                 (if (and buffer
                         (niwa-coordination-mail-seen-p
                           buffer (format "%s:%s" (if (eq status 'launching)
                                                      "request" "report")
                                          id)))
                     (if (eq status 'launching) 'awaiting 'delivered)
                   'unknown)
                 ;; The body goes only with a confirmed receipt.
                 :drop (and (eq status 'delivering) buffer
                            (niwa-coordination-mail-seen-p
                             buffer (format "report:%s" id))
                            '(:report)))))))))))

(defun niwa-coordination-clear-blocker (session)
  "Return why /clear must refuse in SESSION, or nil.
A request without a confirmed outcome, or a report without a confirmed
receipt, keeps the requester's history: clearing would orphan the return
address.  Only a delivered or failed request lets go: `unknown' stays open."
  (when-let* ((sid (niwa-session-session-id session))
              (open (cl-remove-if-not
                     (lambda (r) (and (equal sid (plist-get r :requester-id))
                                      (memq (plist-get r :status)
                                            '(launching awaiting reported
                                              delivering unknown))))
                     (niwa-coordination-requests (niwa-session-workspace session)))))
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
            (let* ((store (niwa-coordination--read workspace))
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
(defun niwa-coordination-workspace-chat (&optional workspace)
  "Open WORKSPACE's owner chat, creating it the first time.
Interactively use the current workspace."
  (interactive)
  (let ((buffer (niwa-coordination-chat (or workspace (niwa-workspace-current)))))
    (with-current-buffer buffer (setq niwa-coordination-room-kind 'workspace))
    (niwa--display-chat-buffer buffer)
    buffer))

(defun niwa-coordination-show-status (workspace)
  "Show WORKSPACE's chat and delegated requests beside the selected window.
The buttons open the live roots.  No window is replaced and no buffer is
selected, so a refusal can point at the task without disturbing the caller.
A `waiting for you' button, shown only while at least one permission
request is pending, opens the same local cockpit Delegate's owner surface
uses; computing its count opens or selects nothing on its own."
  (with-current-buffer (get-buffer-create "*niwa tasks*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert-text-button
       (format "Workspace · %s" (niwa-workspace-name workspace))
       'action (lambda (_) (niwa-coordination-workspace-chat workspace))
       'follow-link t)
      (insert "\n")
      (let ((count (niwa-workspace-permissions-pending-count workspace)))
        (when (> count 0)
          (insert-text-button
           (format "%d waiting for you" count)
           'action (lambda (_)
                     (niwa-workspace-permissions-open
                      (niwa-cockpit-workspace-context workspace)))
           'follow-link t)
          (insert "\n")))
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

(defun niwa-coordination--on-session-start ()
  "Settle this session's uncertain requests when it starts, only if it has any.
Workspaces that never delegated have no record, so an ordinary chat pays one
file-existence check."
  (when (and (bound-and-true-p niwa--session)
             (file-exists-p (niwa-coordination--file
                             (niwa-session-workspace niwa--session))))
    (setq niwa-coordination-room-kind
          (niwa-coordination-navigation-kind
           (niwa-coordination-navigation (niwa-session-workspace niwa--session))
           (niwa-session-session-id niwa--session)))
    (niwa-coordination-replay niwa--session)))

(add-hook 'niwa-session-start-hook #'niwa-coordination--on-session-start)
(add-hook 'niwa-turn-settled-functions #'niwa-coordination--note-settled-turn -90)

(provide 'niwa-coordination)
;;; niwa-coordination.el ends here
