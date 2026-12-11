;;; niwa-workspace-inbox.el --- Workspace Inbox: admit, route, replay plugin events -*- lexical-binding: t -*-

;;; Commentary:

;; A connection-scoped front door for inbound plugin events.  A plugin calls
;; `niwa-workspace-inbox-submit' with a connection ID, an event plist
;; (`:event-id', optional `:thread-id' and `:facts') and an acknowledge
;; callback.  Niwa owns admission, routing and durability; the plugin owns
;; source facts and its own optional rules (`niwa-workspace-inbox-eval-rule'
;; is the shared evaluator, not a plugin callback).
;;
;; This uses the coordination mailbox path: a known
;; thread's follow-up and a freshly admitted event both become durable mail
;; in the responsible session's own mailbox via
;; `niwa-agent-control-enqueue-session-mail', and an uncertain commit is
;; settled the same way `niwa-coordination-replay' settles a request --
;; from the mailbox or a transcript receipt, never from presence alone.  A
;; new task is started with `niwa-coordination-launch-task', the same preset
;; / ask-mode / model-team / ceiling primitive workspace chat's Delegate uses:
;; an Inbox rule never bypasses the launch menu.
;;
;; Durability order (mirrors `niwa-agent-control--enqueue-records'):
;;   session created & saved (sync) -> compact receipt committed -> mailbox
;;   commit -> receipt settled -> source ack -> wake.
;; The receipt holds the connection, event and thread keys, recipient,
;; binding generation and status.  The event body lives only in the mailbox
;; record; this is not a second event-body store.
;; A receipt key (connection + event-id) is kept for the life of this
;; workspace's local recording state once written, independent of its
;; recipient's own fate -- a deleted recipient does not reclaim or expire
;; its receipts.  There is no pruning, expiry or reset of this state here.
;;
;; Crash windows:
;;  - Before launch, an `admitting' receipt reserves the intended task ID.
;;    After a crash the plugin supplies the facts again, so admission can
;;    be rechecked and the same task opened or created without a second ID.
;;  - After a recipient is known (`committing'): the receipt already names
;;    the recipient, so replay never re-runs the launch primitive.  It only
;;    asks whether that session's mailbox or transcript already holds the
;;    mail; a lost acknowledgement without that evidence stays `committing'
;;    (exposed, not resent) until the plugin's own retry or a later replay
;;    finds the evidence.
;;  - For a bound follow-up, the receipt freezes the observer recipients.
;;    After the primary commits, each observer commits the same mail ID in
;;    its own mailbox before source ack.  Replay can recover a lost observer
;;    commit callback from unread mail; only source retry supplies a missing
;;    body.  An observer attempt is not uptake: unread context is reoffered,
;;    and the receiving transcript and mailbox checkpoint deduplicate it.
;;
;; Routing: `.niwa/state/inbox.eld' keeps a route per (connection . thread),
;; naming the responsible session and a generation counter bumped on every
;; (re)bind.  Release marks a route inactive without erasing its history; a
;; later rule match binds a fresh generation.  The Outbox checks the current
;; route and its generation immediately before a send, never the generation
;; captured at staging time.
;;
;; Resuming a bound session distinguishes three outcomes, never conflating
;; them: live in this Emacs, confirmed absent (its session directory does not
;; appear in an actually-listed sessions directory), or inaccessible (the
;; catalog listing itself failed, or the directory exists but cannot be
;; read).  Only confirmed absence may ever let a later rule start a fresh
;; session for the same thread; inaccessible is unknown, not a signal to
;; replace anything.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'subr-x)
(require 'niwa-workspace)
(require 'niwa-structs)
(require 'niwa-agent-control)
(require 'niwa-coordination)
(require 'niwa-utilities)
(require 'niwa-workspace-writer)

;; `niwa-pending-inputs'
(declare-function niwa-pending-inputs-offer-root-event "niwa-pending-inputs"
                  (session &optional data-buffer))
(declare-function niwa-workspace-outbox-notify-owner "niwa-workspace-outbox" (workspace key text))
(autoload 'niwa-workspace-outbox-notify-owner "niwa-workspace-outbox")
(declare-function niwa-workspace-inbox-semantic-request "niwa-workspace-inbox-semantic"
                  (criterion facts callback))
(autoload 'niwa-workspace-inbox-semantic-request "niwa-workspace-inbox-semantic")
(declare-function niwa-workspace-router-submit "niwa-workspace-router"
                  (workspace connection event-id thread-id facts admission))
(autoload 'niwa-workspace-router-submit "niwa-workspace-router")
(declare-function niwa-workspace-router-resume "niwa-workspace-router"
                  (workspace receipt facts))
(autoload 'niwa-workspace-router-resume "niwa-workspace-router")
(declare-function niwa-workspace-router-skip-mail-p "niwa-workspace-router" (session message))
(autoload 'niwa-workspace-router-skip-mail-p "niwa-workspace-router")
(declare-function niwa-workspace-router-recheck-wake "niwa-workspace-router" (session message))
(autoload 'niwa-workspace-router-recheck-wake "niwa-workspace-router")

;; `niwa-presets'
(declare-function niwa-preset-add-session-tool "niwa-presets" (name))

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-sessions-dir "niwa-session-artifacts"
                  (workspace))
(declare-function niwa-session-artifacts-save "niwa-session-artifacts"
                  (session buffer &optional settled force token acknowledge))
(declare-function niwa-session-durability-disclose "niwa-session-durability" (session &optional no-prompt))

;; `niwa-session-control-transfer'
(declare-function niwa-session-control-transfer-root-buffer-for-id
                  "niwa-session-control-transfer" (session-id))

;; `niwa-session-persistence'
(declare-function niwa-session-persistence-resume-id "niwa-session-persistence"
                  (workspace session-id &optional mail-target))
(declare-function niwa-session-persistence-mail-store "niwa-session-persistence" (workspace))
(declare-function niwa-session-persistence-mail-incarnation-p "niwa-session-persistence" (target saved))
(defvar niwa-session--read-only-mode)
(declare-function niwa-session-persistence-published-unread-mail-ids
                  "niwa-session-persistence" (workspace session-id))
(autoload 'niwa-session-persistence-published-unread-mail-ids "niwa-session-persistence")

;; `niwa-tools'
(defvar niwa-tools-mailbox-claim-function)

;; `niwa-turn'
(declare-function niwa-turn-busy-p "niwa-turn" (&optional buffer))

;;; State helpers

(defun niwa-workspace-inbox--file (workspace)
  "Return the Inbox state file path for WORKSPACE."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "inbox.eld"))

(defun niwa-workspace-inbox-configured-p (workspace)
  "Return non-nil if WORKSPACE has saved Inbox routes or receipts."
  (and (niwa-workspace-p workspace) (file-exists-p (niwa-workspace-inbox--file workspace))))

(defun niwa-workspace-inbox--read (workspace)
  "Return WORKSPACE's Inbox plist, or nil when none was ever written."
  (let ((file (niwa-workspace-inbox--file workspace)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer))))))

(defun niwa-workspace-inbox--write (workspace store)
  "Replace WORKSPACE's Inbox state with STORE, atomically.
Uses `niwa--write-private-data-file', which binds `print-length' and
`print-level' to nil around its own write: an ambient small value of
either (global customization, a dynamic binding some caller left active)
must never silently truncate a receipt or route record on disk."
  (niwa-workspace-writer-require workspace)
  (niwa--write-private-data-file (niwa-workspace-inbox--file workspace) store)
  (cl-incf niwa-agent-control-mail-admission-revision)
  store)

(defun niwa-workspace-inbox--read-for-write (workspace)
  "Read WORKSPACE's Inbox store after acquiring its exclusive writer claim.
A newly acquired claim does not authorize publishing a snapshot read under
the previous writer."
  (niwa-workspace-writer-require workspace)
  (niwa-workspace-inbox--read workspace))

;;; Receipts: compact, keyed (connection . event-id), no event body

(defun niwa-workspace-inbox--safe-url-p (url)
  "Return non-nil if URL is bounded plain HTTP or HTTPS text."
  (and (stringp url) (<= (length url) 2048)
       (string-match-p "\\`https?://[^[:space:][:cntrl:]]+\\'" url)))

(defun niwa-workspace-inbox--receipt (connection event-id thread-id status facts)
  "Build a STATUS receipt for CONNECTION, EVENT-ID and THREAD-ID from FACTS."
  (let ((receipt (list :connection connection :event-id event-id :thread-id thread-id :status status)))
    (dolist (key '(:title :author_login :kind :surface :url))
      (when-let* ((value (plist-get facts key)) ((stringp value)))
        (setq value (if (eq key :url)
                        (and (niwa-workspace-inbox--safe-url-p value) value)
                      (replace-regexp-in-string "[[:cntrl:]]" " " (substring value 0 (min 160 (length value))))))
        (when value (setq receipt (plist-put receipt key value)))))
    receipt))

(defun niwa-workspace-inbox--receipt-in (store connection event-id)
  "Return the receipt for CONNECTION + EVENT-ID in STORE, or nil."
  (cl-find-if (lambda (r) (and (equal (plist-get r :connection) connection)
                               (equal (plist-get r :event-id) event-id)))
              (plist-get store :receipts)))

(defun niwa-workspace-inbox-find-receipt (workspace connection event-id)
  "Return the receipt for CONNECTION + EVENT-ID in WORKSPACE, or nil."
  (niwa-workspace-inbox--receipt-in (niwa-workspace-inbox--read workspace) connection event-id))

(defun niwa-workspace-inbox-recent-threads (workspace &optional connection)
  "Return up to 25 latest thread receipts in WORKSPACE.
Restrict to CONNECTION if given.  Each display copy has `:bound-p'."
  (let ((store (niwa-workspace-inbox--read workspace))
        (bound (make-hash-table :test #'equal)) (seen (make-hash-table :test #'equal)))
    (dolist (route (plist-get store :routing))
      (unless (plist-get route :released)
        (puthash (cons (plist-get route :connection) (plist-get route :thread-id)) t bound)))
    (cl-loop for receipt in (plist-get store :receipts)
             for name = (plist-get receipt :connection)
             for thread = (plist-get receipt :thread-id)
             for key = (cons name thread)
             when (and thread (or (not connection) (equal connection name)) (not (gethash key seen)))
             do (puthash key t seen)
             and collect (plist-put (copy-sequence receipt) :bound-p (gethash key bound))
             until (= 25 (hash-table-count seen)))))

(defun niwa-workspace-inbox-known-thread-p (workspace connection thread-id)
  "Return non-nil if WORKSPACE has seen THREAD-ID on this CONNECTION."
  (and (stringp connection) (stringp thread-id)
       (let ((store (niwa-workspace-inbox--read workspace)))
         (or (niwa-workspace-inbox--latest-route (plist-get store :routing) connection thread-id)
             (cl-find-if (lambda (receipt)
                           (and (equal connection (plist-get receipt :connection))
                                (equal thread-id (plist-get receipt :thread-id))))
                         (plist-get store :receipts))))))

(defun niwa-workspace-inbox--lookup-event (receipt)
  "Project RECEIPT to its public event ID, status and bounded facts."
  (list :event_id (plist-get receipt :event-id)
        :status (symbol-name (plist-get receipt :status))
        :facts (cl-loop for key in '(:title :author_login :kind :surface :url)
                        for value = (plist-get receipt key)
                        when value append (list key value) into facts
                        finally return (or facts (make-hash-table)))))

(defun niwa-workspace-inbox--lookup-summary (receipt)
  "Return a body-free one-line summary of RECEIPT."
  (list :event_id (plist-get receipt :event-id)
        :summary (or (plist-get receipt :title)
                     (string-join (delq nil (list (or (plist-get receipt :kind) "Event")
                                                 (plist-get receipt :author_login))) " · "))))

(defun niwa-workspace-inbox-lookup (session connection event-id thread-id)
  "Return SESSION's read-only summary for CONNECTION and one lookup key.
EVENT-ID names a receipt; THREAD-ID lists the latest 50 receipts.  Return
nil for both unknown and out-of-scope targets.  Do not expose held facts."
  (let* ((workspace (niwa-session-workspace session))
         (store (niwa-workspace-inbox--read workspace))
         (receipts (plist-get store :receipts))
         (id (niwa-session-session-id session))
         (receipt (when event-id
                    (cl-find-if (lambda (item)
                                  (and (equal connection (plist-get item :connection))
                                       (equal event-id (plist-get item :event-id))))
                                receipts)))
         (thread (if event-id (plist-get receipt :thread-id) thread-id))
         (binding (when thread
                    (niwa-workspace-inbox--latest-route (plist-get store :routing) connection thread)))
         (active (and (not (plist-get binding :released)) binding))
         (responsible (plist-get active :session-id))
         (subscribers (cl-remove-if-not #'stringp (plist-get active :subscribers))))
    (when (and (stringp id)
               (or (equal id (plist-get (niwa-coordination--read workspace) :chat-id))
                   (equal id responsible)
                   (member id subscribers)))
      (let ((route (list :connection connection :thread_id thread
                         :binding (when responsible
                                    (list :session_id responsible :generation (plist-get active :generation)))
                         :subscribers (vconcat subscribers))))
        (if event-id
            (when receipt (append route (niwa-workspace-inbox--lookup-event receipt)))
          (let* ((items (cl-loop with count = 0
                                 for item in receipts
                                 when (and (equal connection (plist-get item :connection))
                                           (equal thread (plist-get item :thread-id)))
                                 collect item and do (cl-incf count)
                                 until (> count 50)))
                 (more (> (length items) 50)))
            (when (or binding items)
              (append route
                      (list :events (vconcat (mapcar #'niwa-workspace-inbox--lookup-summary
                                                     (if more (butlast items) items)))
                            :more (if more t :false))))))))))

(defun niwa-workspace-inbox-find-receipt-for-recipient (workspace event-id recipient-id)
  "Return EVENT-ID's receipt addressed to RECIPIENT-ID in WORKSPACE, or nil.
Two different connections may legitimately reuse the same event-id; a tool
call naming only `event_ref' disambiguates by requiring the match's own
`:recipient-id' to be the calling session, never the first same-named
event from an unrelated connection.  Fails closed to nil, as if nothing
matched, when more than one receipt satisfies both EVENT-ID and
RECIPIENT-ID: an ambiguous match is never resolved by picking one
arbitrarily, because that risks staging a reply against the wrong event."
  (let ((matches (cl-remove-if-not
                  (lambda (r) (and (equal (plist-get r :event-id) event-id)
                                   (equal (plist-get r :recipient-id) recipient-id)))
                  (plist-get (niwa-workspace-inbox--read workspace) :receipts))))
    (and (= 1 (length matches)) (car matches))))

(defun niwa-workspace-inbox--write-receipt (workspace receipt &optional completed-watch)
  "Replace or append RECEIPT (by connection + event-id) in WORKSPACE.
Clear COMPLETED-WATCH in the same commit, when supplied."
  (let* ((store (niwa-workspace-inbox--read-for-write workspace))
         superseded
         (old (cl-remove-if (lambda (r) (and (equal (plist-get r :connection)
                                                     (plist-get receipt :connection))
                                              (equal (plist-get r :event-id)
                                                     (plist-get receipt :event-id))
                                              (setq superseded r)))
                            (plist-get store :receipts))))
    (unless (memq (plist-get receipt :status) '(waiting filtering semantic-held admitting router-pending))
      (setq receipt (cl-loop for (key value) on receipt by #'cddr
                             unless (memq key '(:held-facts :held-at)) append (list key value))))
    (when (and (plist-member superseded :semantic-attempts)
               (not (plist-member receipt :semantic-attempts)))
      (setq receipt (plist-put receipt :semantic-attempts (plist-get superseded :semantic-attempts))))
    (when (and (not (eq 'filtering (plist-get receipt :status)))
               (not (plist-member receipt :semantic-decision))
               (plist-get superseded :semantic-decision))
      (setq receipt (append receipt (list :semantic-decision (plist-get superseded :semantic-decision)
                                          :semantic-reason (plist-get superseded :semantic-reason)
                                          :semantic-proof (plist-get superseded :semantic-proof)))))
    (when completed-watch
      (setq store (plist-put store :merge-watches
                             (delete completed-watch (plist-get store :merge-watches)))))
    (niwa-workspace-inbox--write workspace (plist-put store :receipts (cons receipt old)))
    receipt))

(defvar niwa-workspace-inbox--held-callbacks (make-hash-table :test #'equal)
  "Live offers: acknowledgement, liveness, facts and provider settings.")

(defun niwa-workspace-inbox--callback-key (workspace connection id)
  "Return the acknowledgement key for WORKSPACE, CONNECTION and ID."
  (list (niwa-workspace-state-dir workspace) connection id))

(defun niwa-workspace-inbox--provider-proof (settings)
  "Return the parts of SETTINGS that determine the connector's source facts."
  (list (plist-get settings :source) (plist-get settings :provider-values)
        (plist-get settings :removed)))

(defun niwa-workspace-inbox--live-offer (workspace connection id)
  "Return ID's current offer from CONNECTION in WORKSPACE, if any."
  (let* ((key (niwa-workspace-inbox--callback-key workspace connection id))
         (offer (gethash key niwa-workspace-inbox--held-callbacks))
         (active (nth 1 offer)))
    (when (and offer (or (not active) (funcall active))
               (eq offer (gethash key niwa-workspace-inbox--held-callbacks))
               (equal (nth 3 offer) (niwa-workspace-inbox--provider-proof
                                     (niwa-workspace-inbox-connection-settings workspace connection))))
      offer)))

(defun niwa-workspace-inbox--facts-current-p (workspace receipt)
  "Check that WORKSPACE has a live offer matching RECEIPT's held facts."
  (let ((offer (niwa-workspace-inbox--live-offer
                workspace (plist-get receipt :connection) (plist-get receipt :event-id))))
    (and offer (equal (nth 2 offer) (plist-get receipt :held-facts)))))

(defun niwa-workspace-inbox--hold (workspace receipt facts)
  "Stage FACTS on RECEIPT in WORKSPACE until a terminal decision.
Keep its original queue position across retries."
  (let* ((old (niwa-workspace-inbox-find-receipt workspace (plist-get receipt :connection)
                                                 (plist-get receipt :event-id)))
         (saved (plist-put (plist-put (copy-sequence receipt) :held-facts facts)
                           :held-at (or (plist-get old :held-at) (current-time)))))
    (if (equal saved old) saved (niwa-workspace-inbox--write-receipt workspace saved))))

(defun niwa-workspace-inbox--front (workspace connection thread)
  "Find the first held event that blocks THREAD in WORKSPACE on CONNECTION."
  (when thread
    (let (front)
      (dolist (receipt (plist-get (niwa-workspace-inbox--read workspace) :receipts) front)
        (when (and (plist-get receipt :held-at)
                   (or (memq (plist-get receipt :status) '(waiting filtering semantic-held admitting))
                       (plist-get receipt :router-assignment))
                   (equal connection (plist-get receipt :connection))
                   (equal thread (plist-get receipt :thread-id))
                   (or (not front) (time-less-p (plist-get receipt :held-at) (plist-get front :held-at))))
          (setq front receipt))))))

(defun niwa-workspace-inbox--resume-held (workspace receipt)
  "Retry WORKSPACE's RECEIPT only using the live connector's latest offer."
  (let* ((connection (plist-get receipt :connection)) (id (plist-get receipt :event-id))
         (offer (niwa-workspace-inbox--live-offer workspace connection id)))
    (when offer
      (niwa-workspace-inbox-submit
       workspace connection (list :event-id id :thread-id (plist-get receipt :thread-id)
                                  :facts (nth 2 offer)) (car offer) (nth 1 offer)))))

(defun niwa-workspace-inbox--drain-held (workspace connection thread)
  "Resume CONNECTION's oldest held THREAD event in WORKSPACE if any."
  (when-let* ((receipt (niwa-workspace-inbox--front workspace connection thread)))
    (niwa-workspace-inbox--resume-held workspace receipt)))

(defun niwa-workspace-inbox--ack-held (workspace connection id thread)
  "Acknowledge durable ID on CONNECTION and drain THREAD in WORKSPACE."
  (let* ((key (niwa-workspace-inbox--callback-key workspace connection id))
         (receipt (niwa-workspace-inbox-find-receipt workspace connection id))
         (source (niwa-workspace-inbox--live-offer workspace connection id)))
    (when (and source (equal receipt (niwa-workspace-inbox-find-receipt workspace connection id)))
      (remhash key niwa-workspace-inbox--held-callbacks)
      (funcall (car source) t))
    (when thread (run-at-time 0 nil #'niwa-workspace-inbox--drain-held workspace connection thread))))

(defun niwa-workspace-inbox-watch-merge (workspace connection thread-id)
  "Request one merge notice for THREAD-ID on CONNECTION in WORKSPACE."
  (let* ((store (niwa-workspace-inbox--read-for-write workspace))
         (watches (plist-get store :merge-watches))
         (key (cons connection thread-id)))
    (unless (member key watches)
      (niwa-workspace-inbox--write workspace (plist-put store :merge-watches (cons key watches))))))

;;; Routing: (connection . thread) -> responsible session, with a generation

(defun niwa-workspace-inbox-thread-binding (workspace connection thread-id)
  "Return the active route record for CONNECTION + THREAD-ID in WORKSPACE.
Nil when never bound or currently released."
  (when thread-id
    (cl-find-if (lambda (r) (and (equal (plist-get r :connection) connection)
                                 (equal (plist-get r :thread-id) thread-id)
                                 (not (plist-get r :released))))
                (plist-get (niwa-workspace-inbox--read workspace) :routing))))

(defun niwa-workspace-inbox-route (workspace connection thread-id)
  "Return the responsible session-id for CONNECTION + THREAD-ID in WORKSPACE.
Nil when never bound or currently released."
  (plist-get (niwa-workspace-inbox-thread-binding workspace connection thread-id)
             :session-id))

(defun niwa-workspace-inbox-binding-generation (workspace connection thread-id)
  "Return the current binding generation for CONNECTION + THREAD-ID in WORKSPACE.
Every (re)bind -- including one that releases and later rebinds the same
thread to the very same session-id -- advances this counter, so the Outbox
can tell a stale send from a live one even when the session-id repeats."
  (let ((all (cl-remove-if-not
              (lambda (r) (and (equal (plist-get r :connection) connection)
                               (equal (plist-get r :thread-id) thread-id)))
              (plist-get (niwa-workspace-inbox--read workspace) :routing))))
    (or (cl-reduce #'max (mapcar (lambda (r) (or (plist-get r :generation) 0)) all)
                   :initial-value 0)
        0)))

(defun niwa-workspace-inbox--owns-binding-p (receipt binding)
  "Test whether BINDING records RECEIPT's event and admitted generation."
  (and (plist-get receipt :event-id)
       (equal (plist-get receipt :event-id) (plist-get binding :event-id))
       (equal (or (plist-get receipt :admitted-generation) (plist-get receipt :generation))
              (plist-get binding :admitted-generation))))

(defun niwa-workspace-inbox--generation-current-p (workspace receipt &optional binding)
  "Test RECEIPT's generation in WORKSPACE, including its own BINDING."
  (let ((generation (niwa-workspace-inbox-binding-generation
                     workspace (plist-get receipt :connection) (plist-get receipt :thread-id))))
    (or (equal (plist-get receipt :generation) generation)
        (and (equal (plist-get binding :generation) generation)
             (niwa-workspace-inbox--owns-binding-p receipt binding)))))

(defun niwa-workspace-inbox--bind (workspace connection thread-id session-id &optional rule-name owner-bound receipt)
  "Bind SESSION-ID as responsible for CONNECTION + THREAD-ID in WORKSPACE.
Bump its generation.  RULE-NAME, when given, is the start rule that admitted
this thread -- the Outbox's authority anchor, re-checked by name against
current settings at stage and delivery time rather than cached here.
OWNER-BOUND admits follow-ups but grants no posting permission.
RECEIPT fences an automatic bind to the generation it was admitted under."
  (let* ((store (niwa-workspace-inbox--read-for-write workspace))
         (routing (plist-get store :routing))
         (previous (niwa-workspace-inbox--latest-route routing connection thread-id))
         (prior (or (plist-get previous :generation) 0))
         (generation (1+ prior))
         (kept (cl-remove-if
                (lambda (r) (and (equal (plist-get r :connection) connection)
                                 (equal (plist-get r :thread-id) thread-id)))
                routing))
         (route (list :connection connection :thread-id thread-id :session-id session-id
                      :generation generation :released nil :rule rule-name
                      :last-activity (float-time))))
    (when (or (not receipt) (equal (plist-get receipt :generation) prior))
      (when receipt
        (setq route (append route (list :event-id (plist-get receipt :event-id) :admitted-generation prior))))
      (when owner-bound (setq route (plist-put route :owner-bound t)))
      (niwa-workspace-inbox--write
       workspace (plist-put (copy-sequence store) :routing (cons route kept)))
      generation)))

(defun niwa-workspace-inbox-check-owner-destination (workspace connection thread-id)
  "Require an accepted, unbound CONNECTION and explicit THREAD-ID in WORKSPACE."
  (unless (and (stringp connection) (stringp thread-id)
               (not (string-empty-p thread-id))
               (equal thread-id (string-trim thread-id))
               (not (string-match-p "[[:cntrl:]]" thread-id)))
    (user-error "Enter the connector's normalized thread ID"))
  (let ((settings (niwa-workspace-inbox-connection-settings workspace connection)))
    (unless (and (plist-get settings :source) (not (plist-get settings :removed)))
      (user-error "Connection %s has no accepted source" connection)))
  (niwa-workspace-writer-require workspace)
  (when (plist-get (niwa-workspace-inbox--front workspace connection thread-id) :router-assignment)
    (user-error "Thread %s already has a reserved Router assignment" thread-id))
  (when (niwa-workspace-inbox-thread-binding workspace connection thread-id)
    (user-error "Thread %s already has a responsible task" thread-id)))

(defun niwa-workspace-inbox-bind-owner-task (workspace connection thread-id task-id)
  "Bind CONNECTION and THREAD-ID in WORKSPACE to saved owner task TASK-ID."
  (niwa-workspace-inbox-check-owner-destination workspace connection thread-id)
  (unless (niwa-coordination-task-p workspace task-id)
    (user-error "Inbox routing requires a saved task in this workspace"))
  (niwa-workspace-inbox--bind workspace connection thread-id task-id nil t))

(defun niwa-workspace-inbox--touch-route (workspace connection thread-id generation)
  "Record now as CONNECTION + THREAD-ID's last activity in WORKSPACE.
Called on every local ingress that actually uses an existing binding (a
routed follow-up).  Only refresh the unreleased GENERATION that accepted it."
  (let* ((store (niwa-workspace-inbox--read-for-write workspace))
         (routing (plist-get store :routing))
         ;; `current' must come from THIS SAME `store' read, not a second,
         ;; independent `niwa-workspace-inbox--thread-record' call: two
         ;; separate file reads parse two structurally-`equal' but never
         ;; `eq' conses, so the `eq' check below would otherwise never
         ;; match anything and this function would silently write back an
         ;; unchanged store every time.
         (current (niwa-workspace-inbox--latest-route routing connection thread-id))
         (routes (mapcar (lambda (r)
                              (if (and (eq r current) (not (plist-get r :released))
                                       (equal generation (plist-get r :generation)))
                               (plist-put (copy-sequence r) :last-activity (float-time))
                             r))
                         routing)))
    (niwa-workspace-inbox--write
     workspace (plist-put (copy-sequence store) :routing routes))))

(defun niwa-workspace-inbox--inactive-p (binding settings)
  "Return non-nil when BINDING's last activity is stale under SETTINGS.
Nil `:inactivity_seconds' disables inactivity release."
  (when-let* ((limit (plist-get (plist-get settings :inbox) :inactivity_seconds))
              (last (plist-get binding :last-activity)))
    (> (- (float-time) last) limit)))

(defun niwa-workspace-inbox-thread-rule (workspace connection thread-id)
  "Return the start rule name that admitted CONNECTION + THREAD-ID in WORKSPACE.
Nil for a never-bound thread or one bound directly by a known thread-id
without a rule match."
  (plist-get (niwa-workspace-inbox-thread-binding workspace connection thread-id) :rule))

(defun niwa-workspace-inbox--rule-by-name (settings name)
  "Return the start rule named NAME in SETTINGS, or nil."
  (and name
       (cl-find-if (lambda (r) (equal (plist-get r :name) name))
                   (plist-get (plist-get settings :inbox) :start_rules))))

(defun niwa-workspace-inbox--settings-effective-permission (settings rule-name)
  "Return SETTINGS' resolved reply permission for RULE-NAME alone.
Pure and side-effect-free: SETTINGS is a plain settings plist (typically
already read, or a proposed revision never written at all), never read
from disk here, and no thread, binding, recipient or workspace is
consulted.  RULE-NAME nil means the bare connection ceiling, exactly as a
direct bind (no matched rule) resolves.  A RULE-NAME absent from SETTINGS
resolves to `draft-only', mirroring `niwa-workspace-inbox-effective-permission's
own deleted-rule denial: a rule a given settings revision does not (or does
not yet) define grants nothing under that revision.  The sole source of
truth both `niwa-workspace-inbox-effective-permission' (thread-scoped, from
disk) and `niwa-workspace-inbox-write-settings' (pure, comparing two
revisions) resolve a permission through."
  (let ((ceiling (or (plist-get (plist-get settings :outbox) :reply_permission)
                     'draft-only)))
    (cond
     ;; An explicit rule override cannot widen the connection ceiling.
     ((eq ceiling 'draft-only) 'draft-only)
     ((null rule-name) ceiling)
     (t (let* ((rule (niwa-workspace-inbox--rule-by-name settings rule-name))
              (rule-perm (and rule (plist-get rule :reply_permission))))
         (cond
          ((null rule) 'draft-only)
          ((or (null rule-perm) (eq rule-perm 'inherit)) ceiling)
          ;; A rule narrows its connection ceiling and never widens it.
          ((< (or (niwa-workspace-inbox--permission-rank rule-perm) 0)
              (or (niwa-workspace-inbox--permission-rank ceiling) 0))
           rule-perm)
          (t ceiling)))))))

(defun niwa-workspace-inbox--latest-route (routing connection thread-id)
  "Return CONNECTION + THREAD-ID's highest-generation record in ROUTING.
Pure: never reads WORKSPACE itself.  A caller that already holds one read's
ROUTING list gets back a record `eq' to one of its own conses -- required
wherever that caller must recognize this exact record again by identity
within the very same read, never a freshly re-parsed, merely `equal' copy
a second independent file read would produce."
  (when thread-id
    (let ((all (cl-remove-if-not
                (lambda (r) (and (equal (plist-get r :connection) connection)
                                 (equal (plist-get r :thread-id) thread-id)))
                routing)))
      (car (cl-sort (copy-sequence all) #'>
                    :key (lambda (r) (or (plist-get r :generation) 0)))))))

(defun niwa-workspace-inbox--thread-record (workspace connection thread-id)
  "Return CONNECTION + THREAD-ID's latest route record in WORKSPACE.
The record may be bound or released; return nil only when never bound at all.
`niwa-workspace-inbox-thread-binding' filters out a released route
entirely, which is right for ordinary routing (a released thread has no
current responsible session) but wrong for an authority check: it cannot
then tell \"never bound, only the ceiling ever applied\" from \"was bound,
then released,\" and `niwa-workspace-inbox-effective-permission' needs
exactly that distinction to deny a released thread instead of silently
falling back to the connection's raw ceiling."
  (niwa-workspace-inbox--latest-route
   (plist-get (niwa-workspace-inbox--read workspace) :routing) connection thread-id))

(defun niwa-workspace-inbox--change-observer (workspace connection thread-id id subscribe &optional generation)
  "Add or remove ID on the active THREAD-ID of CONNECTION in WORKSPACE.
SUBSCRIBE means add.  With GENERATION, change only that binding."
  (let* ((store (niwa-workspace-inbox--read-for-write workspace))
         (route (niwa-workspace-inbox--latest-route (plist-get store :routing) connection thread-id)))
    (when (and route (not (plist-get route :released))
               (or (not generation) (equal generation (plist-get route :generation))))
      (let* ((old (plist-get route :observers))
             (new (if subscribe (cl-adjoin id old :test #'equal) (remove id old))))
        (unless (equal new old)
          (plist-put route :observers new)
          (niwa-workspace-inbox--write workspace store)))
      (plist-get route :session-id))))

(defun niwa-workspace-inbox-set-observer (workspace connection thread-id id subscribe)
  "Set ID's SUBSCRIBE status on CONNECTION and THREAD-ID in WORKSPACE.
Return the responsible session ID without changing the route generation."
  (niwa-workspace-writer-require workspace)
  (unless (and (stringp connection) (stringp thread-id) (stringp id)
               (string-match-p "\\`[[:alnum:]_-]+\\'" id))
    (user-error "Choose a connection, thread ID and root session"))
  (let* ((route (niwa-workspace-inbox-thread-binding workspace connection thread-id))
         (responsible (plist-get route :session-id)))
    (unless responsible (user-error "Choose a thread with an active responsible task"))
    (when subscribe
      (when (equal id responsible)
        (user-error "This session already receives the thread as its responsible task"))
      (if-let* ((target (niwa-workspace-inbox-observer-target workspace responsible))
                (buffer (cadr (niwa-workspace-inbox-session-status workspace id target)))
                (session (buffer-local-value 'niwa--session buffer)))
          (unless (niwa-session-save-path session)
            (niwa-session-durability-disclose session t)
            (unless (niwa-session-artifacts-save session buffer nil t)
              (user-error "Subscriber session could not be saved")))
        (user-error "Choose a writable root session in this workspace and execution target")))
    (or (niwa-workspace-inbox--change-observer workspace connection thread-id id subscribe
                                              (plist-get route :generation))
        (user-error "The thread binding changed; choose it again"))))

(defun niwa-workspace-inbox-effective-permission (workspace connection thread-id)
  "Return CONNECTION + THREAD-ID's current effective reply permission.
Combines the connection's current ceiling with the thread's original start
rule's current override, both read fresh from WORKSPACE's current settings
-- never a value cached at admission or stage time, per the Outbox's
immediate-recheck contract.  The connection ceiling always wins when it is
`draft-only'.  A rule that no longer exists in current settings (deleted or
renamed since admission) fails closed to `draft-only', because the original
authority can no longer be confirmed.  Owner-bound threads have no rule grant
and always stay `draft-only'.  Other rule-less routes use the ceiling.
Fails closed with no settings at all or when either the
settings or the routing store cannot be read at all -- mirroring
`niwa-coordination-reserved-ids' and `niwa-coordination-reserved-p', which
convert an unreadable coordination record into an explicit `:unknown' and
then deny rather than let a raw read error on a corrupted `.eld' file
propagate uncaught from inside a staged reply's own authority check.
Also fails closed once the thread's own binding has been released
\(`niwa-workspace-inbox-release'): release revokes reply authority for
that exact generation, so a send staged before release but re-checked (or
retried) afterward must not silently fall back to the connection's raw
ceiling as if the thread had never carried a rule at all.  A later rule
match's fresh generation is a distinct bind, evaluated entirely on its own
current terms."
  (let* ((settings (condition-case nil
                       (niwa-workspace-inbox-connection-settings workspace connection)
                     (error :unknown)))
         (ceiling (if (eq settings :unknown) 'draft-only
                    (or (and settings (plist-get (plist-get settings :outbox) :reply_permission))
                        'draft-only)))
         (record (if (eq ceiling 'draft-only) nil
                      (condition-case nil
                          (niwa-workspace-inbox--thread-record workspace connection thread-id)
                        (error :unknown))))
         (rule-name (cond ((eq record :unknown) :unknown)
                          ((null record) nil)
                          (t (plist-get record :rule)))))
    (cond
     ((eq ceiling 'draft-only) 'draft-only)
     ((eq rule-name :unknown) 'draft-only)
     ((or (plist-get record :released) (plist-get record :owner-bound)) 'draft-only)
     ((null rule-name) ceiling)
     (t (niwa-workspace-inbox--settings-effective-permission settings rule-name)))))

(defun niwa-workspace-inbox-sample-match (workspace connection facts)
  "Return what a real Inbox event with FACTS would resolve to in WORKSPACE.
CONNECTION names which settings to resolve FACTS against.
Pure and side-effect-free: no event is admitted, no session is started, no
mailbox is written, and no settings are changed.  Return a plist
\(:rule RULE-NAME-OR-NIL :permission PERMISSION), using exactly the same
matching (`niwa-workspace-inbox--first-matching-rule') and resolution
\(`niwa-workspace-inbox--settings-effective-permission') a genuine
`niwa-workspace-inbox-submit' would use at admission time, so a proposed
rule can be checked against a representative sample before it is ever
committed through `niwa-workspace-inbox-write-settings'.  Fails closed
\(:rule nil :permission draft-only) when CONNECTION's settings cannot be
read at all."
  (let* ((settings (condition-case nil
                       (niwa-workspace-inbox-connection-settings workspace connection)
                     (error :unknown)))
         (rule (and (not (eq settings :unknown))
                    (niwa-workspace-inbox--first-matching-rule settings facts))))
    (list :rule (and rule (plist-get rule :name))
          :permission (if (eq settings :unknown)
                          'draft-only
                        (niwa-workspace-inbox--settings-effective-permission
                         settings (and rule (plist-get rule :name)))))))

(defun niwa-workspace-inbox-release (workspace connection thread-id)
  "Release CONNECTION + THREAD-ID's binding in WORKSPACE.
Stops follow-ups and observer delivery; a later rule match binds a fresh
generation.  Never drops pending mail or reports."
  (niwa-workspace-inbox--write
   workspace (niwa-workspace-inbox--end-thread (niwa-workspace-inbox--read-for-write workspace) connection thread-id)))

(defun niwa-workspace-inbox--end-thread (store connection thread)
  "End CONNECTION and THREAD's authority and decision in Inbox STORE."
  (if (not thread) store
    (let* ((routes (plist-get store :routing))
           (route (niwa-workspace-inbox--latest-route routes connection thread))
           (ended (or (copy-sequence route) (list :connection connection :thread-id thread))))
      (setf (plist-get ended :released) t
            (plist-get ended :observers) nil
            (plist-get ended :generation) (1+ (or (plist-get route :generation) 0))
            (plist-get store :routing) (cons ended (remq route routes))
            (plist-get store :router-decisions) (assoc-delete-all (cons connection thread) (plist-get store :router-decisions)))
      store)))

;;; Settings: one JSON-shaped description per connection, Inbox and Outbox

(defun niwa-workspace-inbox--settings-file (workspace)
  "Return the connection settings file path for WORKSPACE."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "inbox-settings.eld"))

(defun niwa-workspace-inbox--settings-read-all (workspace)
  "Return all connection settings entries for WORKSPACE, or nil."
  (let ((file (niwa-workspace-inbox--settings-file workspace)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer))))))

(defun niwa-workspace-inbox--settings-write-all (workspace entries)
  "Replace WORKSPACE's connection settings with ENTRIES atomically.
See `niwa-workspace-inbox--write' for why this goes through
`niwa--write-private-data-file' rather than a hand-rolled write."
  (niwa--write-private-data-file (niwa-workspace-inbox--settings-file workspace) entries)
  (cl-incf niwa-agent-control-mail-admission-revision)
  entries)

(defun niwa-workspace-inbox--permission-rank (permission)
  "Return PERMISSION's widening rank: wider is larger.
`draft-only' never sends; `reviewed' lets the owner approve one exact draft;
`allow' sends a staged reply without a second approval."
  (cl-position permission '(draft-only reviewed allow)))

(defconst niwa-workspace-inbox-disclosure
  "Messages matching this connection's rules start work here without asking you.
That work runs like your own prompts: files, shell, network and live Lisp in
this Emacs.  Anything it can read may appear in a reply.  Replies post only
as the connection's Outbox settings allow."
  "Disclosure shown when the owner accepts Inbox settings.")

(defun niwa-workspace-inbox-connection-settings (workspace connection)
  "Return the active settings for CONNECTION in WORKSPACE, or nil.
Fails closed: absent settings mean no rules and `draft-only' at the Outbox."
  (plist-get
   (cl-find connection (niwa-workspace-inbox--settings-read-all workspace)
            :key (lambda (e) (plist-get e :connection)) :test #'equal)
   :settings))

(defun niwa-workspace-inbox-pending-settings (workspace connection)
  "Return CONNECTION's settings update in WORKSPACE awaiting owner acceptance."
  (plist-get
   (cl-find connection (niwa-workspace-inbox--settings-read-all workspace)
            :key (lambda (e) (plist-get e :connection)) :test #'equal)
   :pending))

(defun niwa-workspace-inbox--settings-widening-p (current settings)
  "Return non-nil when SETTINGS raises any effective permission CURRENT grants.
Compares the bare connection ceiling and every start-rule name CURRENT
already names -- a rule the owner already has an accepted stance on --
each resolved purely through
`niwa-workspace-inbox--settings-effective-permission' under both revisions
-- never by assuming a same-named rule means the same thing across a
rewrite, by a rule's position, or by trusting a caller's claim about what
changed.  A rule reworded or reordered is compared correctly because the
comparison is keyed by name, not identity or position.  A rule SETTINGS
introduces that CURRENT never named at all is deliberately NOT compared:
ordinary Inbox configuration routinely adds, removes and renames rules,
and the owner had no existing accepted stance on a name that did not
exist yet to widen away from -- gating every such addition would make
routine rule management nearly unusable.  This leaves a rule rename (an
old wide name quietly dropped while reappearing, equally wide, under a
new name) outside this check; nothing here is a security boundary against
the owner's own settings file, only a safeguard against silently
escalating a name they already reviewed.  Nil CURRENT (this connection's
first-ever settings write) never widens: there is
nothing active yet to widen away from."
  (and current
       (let ((names (delete-dups
                     (cons nil
                           (mapcar (lambda (r) (plist-get r :name))
                                   (plist-get (plist-get current :inbox) :start_rules))))))
         (cl-some
          (lambda (name)
            (> (or (niwa-workspace-inbox--permission-rank
                    (niwa-workspace-inbox--settings-effective-permission settings name))
                   0)
               (or (niwa-workspace-inbox--permission-rank
                    (niwa-workspace-inbox--settings-effective-permission current name))
                   0)))
          names))))

(defun niwa-workspace-inbox-grant-epoch (workspace connection)
  "Return how many times CONNECTION's settings in WORKSPACE narrowed a permission.
Monotonic, so a send staged or approved before a narrowing stays blocked
when the owner later grants the same permission again."
  (or (plist-get
       (cl-find connection (niwa-workspace-inbox--settings-read-all workspace)
                :key (lambda (e) (plist-get e :connection)) :test #'equal)
       :epoch)
      0))

(defun niwa-workspace-inbox--settings-narrowing-p (current settings)
  "Return non-nil when SETTINGS lowers an effective permission CURRENT grants.
Rules in either revision are compared by name, a rule SETTINGS drops included."
  (and current
       (cl-some
        (lambda (name)
          (< (or (niwa-workspace-inbox--permission-rank
                  (niwa-workspace-inbox--settings-effective-permission settings name))
                 0)
             (or (niwa-workspace-inbox--permission-rank
                  (niwa-workspace-inbox--settings-effective-permission current name))
                 0)))
        (delete-dups
         (cons nil (mapcar (lambda (r) (plist-get r :name))
                           (append (plist-get (plist-get current :inbox) :start_rules)
                                   (plist-get (plist-get settings :inbox) :start_rules))))))))

(defun niwa-workspace-inbox-permits-p (permission needed)
  "Return non-nil when PERMISSION is at least as wide as NEEDED."
  (>= (or (niwa-workspace-inbox--permission-rank permission) 0)
      (or (niwa-workspace-inbox--permission-rank needed) 0)))

(defun niwa-workspace-inbox--settings-entry (connection existing active pending overrides)
  "Return CONNECTION's settings entry; EXISTING is the entry it replaces.
ACTIVE governs now, PENDING awaits acceptance, and OVERRIDES are retained.
The epoch advances when ACTIVE narrows what EXISTING granted."
  (append (list :connection connection :settings active)
          (and pending (list :pending pending))
          (and overrides (list :overrides overrides))
          (list :epoch (+ (or (plist-get existing :epoch) 0)
                          (if (niwa-workspace-inbox--settings-narrowing-p
                               (plist-get existing :settings) active)
                              1 0)))))

(defun niwa-workspace-inbox-commit-settings (workspace connection settings)
  "Commit already accepted SETTINGS for CONNECTION in WORKSPACE."
  (niwa-workspace-writer-require workspace)
  (let* ((all (niwa-workspace-inbox--settings-read-all workspace))
         (old (cl-find connection all :key (lambda (entry) (plist-get entry :connection)) :test #'equal)))
    (niwa-workspace-inbox--settings-write-all
     workspace (cons (niwa-workspace-inbox--settings-entry connection old settings nil nil)
                     (remq old all)))))

(defun niwa-workspace-inbox-remove-connection (workspace connection)
  "Retire CONNECTION in WORKSPACE, retaining its receipts and former source."
  (let ((settings (niwa-workspace-inbox-connection-settings workspace connection)))
    (niwa-workspace-inbox-commit-settings workspace connection
                                         (list :source (plist-get settings :source) :removed t)))
  (let* ((store (niwa-workspace-inbox--read-for-write workspace))
         (routes (plist-get store :routing)))
    (dolist (route routes)
      (when (equal connection (plist-get route :connection))
        (setf (plist-get route :released) t (plist-get route :observers) nil)))
    (when store (niwa-workspace-inbox--write workspace store))))

(defun niwa-workspace-inbox-write-settings (workspace connection settings &rest keys)
  "Durably store SETTINGS for CONNECTION in WORKSPACE.
An update that would widen ANY effective reply permission SETTINGS grants
over what the current settings grant now -- the bare connection ceiling or
any individual start rule's own override, computed fresh by
`niwa-workspace-inbox--settings-widening-p', never inferred from merely a
changed rule name -- does not take effect immediately: the current
settings stay active, the proposed SETTINGS wait as `:pending', and the
owner is notified once.  `niwa-workspace-inbox-accept-pending-settings'
applies it later.  Any other change (same or narrower permissions
throughout) applies at once.
KEYS may include `:overrides OVERRIDES' to persist CONNECTION's retained
explicit override set in this very same durable commit, so a crash
between storing refreshed settings and storing their override set can
never leave one without the other.  When `:overrides' is not given at
all (as from an ordinary settings write with no override concept), any
already-retained override set for CONNECTION is preserved unchanged
rather than erased.
KEYS may also include `:force-widening T' together with `:reason
STRING': treats this write as the widening case regardless of what
`niwa-workspace-inbox--settings-widening-p' alone computes, using
STRING for the diagnostic instead of the generic widening message.
This exists for a caller covering a case the generic check
intentionally excludes (see
`niwa-workspace-inbox-refresh-settings')."
  (let* ((all (niwa-workspace-inbox--settings-read-all workspace))
         (existing (cl-find connection all :key (lambda (e) (plist-get e :connection))
                            :test #'equal))
         (current (plist-get existing :settings))
         (widening (or (niwa-workspace-inbox--settings-widening-p current settings)
                      (plist-get keys :force-widening)))
         (overrides (if (plist-member keys :overrides)
                        (plist-get keys :overrides)
                      (plist-get existing :overrides)))
         (entry (niwa-workspace-inbox--settings-entry
                 connection existing (if widening current settings)
                 (and widening settings) overrides)))
    (niwa-workspace-inbox--settings-write-all
     workspace
     (cons entry
           (cl-remove-if (lambda (e) (equal (plist-get e :connection) connection)) all)))
    (when widening
      (niwa-diagnostic-warning
       (niwa-diagnostic-scope workspace) 'niwa
       (or (plist-get keys :reason)
          (format "Connection %s: reply permission would widen. %s To accept, run M-x niwa-workspace-inbox-accept-pending-settings"
                  connection niwa-workspace-inbox-disclosure))
       :warning))
    entry))

;;;###autoload
(defun niwa-workspace-inbox-accept-pending-settings (workspace connection)
  "Apply CONNECTION's pending widened settings in WORKSPACE.
Interactively, select and confirm a pending connection in this workspace.
Acceptance preserves explicit overrides and never promotes old drafts."
  (interactive
   (let* ((workspace (niwa-workspace-current))
          (entries (cl-remove-if-not (lambda (entry) (plist-get entry :pending))
                                     (niwa-workspace-inbox--settings-read-all workspace)))
          (names (mapcar (lambda (entry) (plist-get entry :connection)) entries)))
     (unless names (user-error "No pending Inbox settings in this workspace"))
     (let* ((connection (completing-read "Accept Inbox settings for connection: " names nil t))
            (pending (niwa-workspace-inbox-pending-settings workspace connection)))
       (unless pending (user-error "Connection %s no longer has pending settings" connection))
       (unless (yes-or-no-p (format "%s\n\nAccept wider reply permissions for %s? "
                                    niwa-workspace-inbox-disclosure connection))
         (user-error "Inbox settings not accepted"))
       (unless (equal pending (niwa-workspace-inbox-pending-settings workspace connection))
         (user-error "Pending Inbox settings changed; run the command again"))
       (list workspace connection))))
  (let* ((all (niwa-workspace-inbox--settings-read-all workspace))
         (existing (cl-find connection all :key (lambda (e) (plist-get e :connection))
                            :test #'equal))
         (pending (plist-get existing :pending))
         (overrides (plist-get existing :overrides)))
    (when pending
      (niwa-workspace-inbox--settings-write-all
       workspace
       (cons (niwa-workspace-inbox--settings-entry
              connection existing pending nil overrides)
             (cl-remove-if (lambda (e) (equal (plist-get e :connection) connection)) all))))
    pending))

(defun niwa-workspace-inbox--merge-settings (new-defaults owner-overrides)
  "Return NEW-DEFAULTS with OWNER-OVERRIDES applied, and any unmatched override.
OWNER-OVERRIDES is a sparse settings-shaped plist: a `:outbox
:reply_permission' present there replaces NEW-DEFAULTS' ceiling outright,
and each named rule in its `:inbox :start_rules' replaces NEW-DEFAULTS'
same-named rule, by PRESENCE alone -- an owner explicitly choosing the
very same value a default already has is still an override, never
inferred from a value difference against some earlier default.  An
override naming a rule absent from NEW-DEFAULTS is returned as a
conflict; the caller must not install the proposal.
Every other key NEW-DEFAULTS carries in its `:inbox' and `:outbox'
plists -- `:close_when', `:inactivity_seconds', and any future sibling
key -- is copied through from NEW-DEFAULTS untouched: only
`:start_rules' and `:reply_permission' are ever replaced by an
override, never the whole nested plist rebuilt from just those two
keys.
Return (list :settings MERGED :unknown UNKNOWN-RULE-NAMES)."
  (let* ((override-ceiling (plist-get (plist-get owner-overrides :outbox) :reply_permission))
         (override-rules (plist-get (plist-get owner-overrides :inbox) :start_rules))
         (default-inbox (plist-get new-defaults :inbox))
         (default-outbox (plist-get new-defaults :outbox))
         (default-rules (plist-get default-inbox :start_rules))
         (default-names (mapcar (lambda (r) (plist-get r :name)) default-rules))
         (unknown (cl-remove-if (lambda (name) (member name default-names))
                                (mapcar (lambda (r) (plist-get r :name)) override-rules)))
         (merged-rules
          (mapcar (lambda (rule)
                    (or (cl-find (plist-get rule :name) override-rules
                                 :key (lambda (r) (plist-get r :name)) :test #'equal)
                        rule))
                  default-rules)))
    (list :settings
          (list :outbox (plist-put (copy-sequence default-outbox) :reply_permission
                                    (or override-ceiling
                                       (plist-get default-outbox :reply_permission)))
                :inbox (plist-put (copy-sequence default-inbox) :start_rules merged-rules))
          :unknown unknown)))

(defun niwa-workspace-inbox--refresh-introduces-new-active-rule-p (current merged owner-overrides)
  "Return non-nil when MERGED adds a rule CURRENT never named with real reach.
`niwa-workspace-inbox--settings-widening-p' deliberately never compares a
brand-new rule name against anything, because an owner editing settings
directly has already reviewed whatever they just typed.  An unattended
description refresh is different: a brand-new rule arriving only from
the plugin's own refreshed defaults -- one CURRENT never named and
OWNER-OVERRIDES never explicitly authored either -- was reviewed by no
one, so if MERGED now resolves it to any permission wider than
`draft-only' this returns non-nil, asking the caller to gate it exactly
like an ordinary widening rather than apply it silently.  A new rule
name OWNER-OVERRIDES explicitly names is the owner's own authored
choice and is excluded here, same as a direct settings write would
treat it."
  (let* ((current-names (mapcar (lambda (r) (plist-get r :name))
                                (plist-get (plist-get current :inbox) :start_rules)))
         (override-names (mapcar (lambda (r) (plist-get r :name))
                                 (plist-get (plist-get owner-overrides :inbox) :start_rules)))
         (merged-names (mapcar (lambda (r) (plist-get r :name))
                               (plist-get (plist-get merged :inbox) :start_rules))))
    (cl-some
     (lambda (name)
       (and (not (member name current-names))
           (not (member name override-names))
           (> (or (niwa-workspace-inbox--permission-rank
                   (niwa-workspace-inbox--settings-effective-permission merged name))
                  0)
              0)))
     merged-names)))

(defun niwa-workspace-inbox-refresh-settings (workspace connection new-defaults
                                              &optional owner-overrides)
  "Refresh CONNECTION's settings in WORKSPACE from NEW-DEFAULTS.
OWNER-OVERRIDES, when given, replaces the durably retained explicit
override set for CONNECTION; when nil, the previously retained set (if
any) is reused unchanged, so a caller need not resupply an unchanged
override set on every refresh.  The merged proposal (NEW-DEFAULTS with
OWNER-OVERRIDES applied, see `niwa-workspace-inbox--merge-settings') is
handed unchanged to the existing `niwa-workspace-inbox-write-settings',
which already waits for owner acceptance on any effective widening and
never resends or releases an already-staged draft: this adds no new
authority path of its own.
An override naming a rule the new description no longer defines leaves
the active settings untouched and warns the owner.  Otherwise the
merged settings and the resolved OVERRIDES set
are stored together in a single `niwa-workspace-inbox-write-settings'
call, not a separate follow-up write, so a crash in between can never
leave a refreshed settings version active without its own override set
recorded.  A brand-new rule name that arrives only from NEW-DEFAULTS
itself (never reviewed by the owner through OWNER-OVERRIDES) and would
resolve to a non-`draft-only' permission also waits for acceptance, via
the same mechanism, even on an otherwise-narrower or unchanged ceiling
-- see `niwa-workspace-inbox--refresh-introduces-new-active-rule-p'.
No updater service is implied; this is one explicit call, like a
sample description refresh in a test fixture."
  (let* ((all (niwa-workspace-inbox--settings-read-all workspace))
         (existing (cl-find connection all :key (lambda (e) (plist-get e :connection))
                            :test #'equal))
         (current (plist-get existing :settings))
         (overrides (or owner-overrides (plist-get existing :overrides)))
         (merged (niwa-workspace-inbox--merge-settings new-defaults overrides))
         (settings (plist-get merged :settings))
         (conflicts (plist-get merged :unknown)))
    (if conflicts
        (progn
          (niwa-diagnostic-warning
           (niwa-diagnostic-scope workspace) 'niwa
           (format "Connection %s: refresh not applied; resolve overrides for removed rules %S"
                   connection conflicts) :warning)
          nil)
      (let ((new-rule-risk (niwa-workspace-inbox--refresh-introduces-new-active-rule-p
                            current settings overrides)))
        (niwa-workspace-inbox-write-settings
         workspace connection settings :overrides overrides :force-widening new-rule-risk
         :reason (and new-rule-risk
                      (format "Connection %s: a refreshed rule would allow posting; to accept, run M-x niwa-workspace-inbox-accept-pending-settings"
                              connection)))
        settings))))

;;; Programmatic rule evaluation (data from the plugin, run by the Inbox)

(defun niwa-workspace-inbox-eval-rule (rule facts)
  "Return non-nil when RULE's `:when' matcher accepts FACTS.
Only literal equality is tested; an empty matcher matches everything, an
expected value of t matches any truthy actual value, and `(:any A B ...)'
matches any one of the listed values."
  (let ((conditions (plist-get rule :when)) (matched t))
    (while (and matched conditions)
      (let* ((key (pop conditions)) (expected (pop conditions))
             (actual (plist-get facts key)))
        (setq matched (cond ((eq expected t) (not (memq actual '(nil :null :false))))
                            ((eq (car-safe expected) :any) (member actual (cdr expected)))
                            (t (equal expected actual))))))
    matched))

(defun niwa-workspace-inbox--first-matching-rule (settings facts)
  "Return the first enabled start rule in SETTINGS matching FACTS, or nil."
  (cl-find-if (lambda (rule) (niwa-workspace-inbox-eval-rule rule facts))
              (plist-get (plist-get settings :inbox) :start_rules)))

(defun niwa-workspace-inbox--semantic-only-p (inbox)
  "Return non-nil if INBOX uses semantics without a start-rule filter."
  (and (plist-get inbox :semantic) (not (plist-member inbox :start_rules))))

(defun niwa-workspace-inbox--start-candidate (settings facts)
  "Return the start candidate for FACTS under SETTINGS.
It may be an unnamed candidate when only a semantic gate is configured."
  (or (niwa-workspace-inbox--first-matching-rule settings facts)
      (and (niwa-workspace-inbox--semantic-only-p (plist-get settings :inbox))
           '(:semantic-only t))))

(defun niwa-workspace-inbox--admission-proof (settings rule-name follow-up &optional owner-bound)
  "Fingerprint the SETTINGS matchers that admitted RULE-NAME and FOLLOW-UP.
OWNER-BOUND follow-ups use no start rule.
Matcher facts are not kept as admission evidence.  A changed matcher
requires fresh input, not a reconstruction from the rendered mail."
  (let* ((inbox (plist-get settings :inbox))
         (rules (plist-get inbox :start_rules))
         (rule (niwa-workspace-inbox--rule-by-name settings rule-name))
         (semantic-only (and (null rule-name) (niwa-workspace-inbox--semantic-only-p inbox))))
    (when (and inbox
               (if owner-bound (and follow-up (null rule-name))
                 (or semantic-only
                     (and rule (= 1 (cl-count rule-name rules :test #'equal
                                              :key (lambda (item) (plist-get item :name))))))))
      (let ((matchers (cond
                       (owner-bound (list :owner-bound (plist-get inbox :follow_up_when)))
                       (follow-up (list (plist-get rule :when) (plist-get inbox :follow_up_when)))
                       (t (cl-loop for candidate in rules
                                   collect (list (plist-get candidate :name) (plist-get candidate :when))
                                   until (eq candidate rule)))))
            (print-length nil) (print-level nil) (print-circle nil)
            (print-quoted nil) (print-escape-newlines t) (print-escape-control-characters t))
        (list rule-name follow-up
              (secure-hash 'sha256
                           (prin1-to-string
                            (append (list (plist-get inbox :close_when)
                                          (plist-get inbox :notify_owner_when)) matchers
                                    (when-let* ((source (plist-get settings :source)))
                                      (list source (plist-get settings :provider-values)))
                                    (when-let* ((criterion (plist-get inbox :semantic)))
                                      (list :semantic criterion))))))))))

;;; Resolving a recipient: live, resumed, confirmed-deleted, or inaccessible

(defun niwa-workspace-inbox-session-status (workspace session-id &optional mail-target)
  "Return the true state of SESSION-ID in WORKSPACE.
One of (`:live' BUFFER), (`:resumed' BUFFER), `:deleted', or `:inaccessible'.
`:deleted' requires an actual listing of the sessions directory that
succeeds and omits SESSION-ID -- a bare stat failure on the session's own
path is not enough, because an inaccessible parent (an unmounted remote, a
permission problem) looks the same as absence.  Any catalog-listing failure,
any restore signal on a directory that is confirmed present, or an unreadable
session struct, is `:inaccessible': unknown, never a license to replace it.
With MAIL-TARGET, also require a writable recipient on that execution target."
  (when mail-target (require 'niwa-session-persistence))
  (or (when-let* ((buffer (niwa-session-control-transfer-root-buffer-for-id session-id))
                  ((buffer-live-p buffer)))
        (let ((session (buffer-local-value 'niwa--session buffer)))
          (if (or (not mail-target)
                  (and (niwa-session-p session) (eq workspace (niwa-session-workspace session))
                       (not (niwa-session-audit-session session))
                       (not (buffer-local-value 'niwa-session--read-only-mode buffer))
                       (niwa-session-persistence-mail-incarnation-p
                        mail-target (niwa-execution-target-incarnation
                                     (niwa-session-execution-target session)))))
              (list :live buffer)
            '(:inaccessible))))
      (condition-case nil
          (if-let* ((sessions-dir (if mail-target (niwa-session-persistence-mail-store workspace)
                                    (niwa-session-artifacts-sessions-dir workspace))))
              (if (not (member session-id (directory-files sessions-dir nil nil t)))
                  '(:deleted)
                (if-let* ((buffer (if mail-target
                                      (niwa-session-persistence-resume-id workspace session-id mail-target)
                                    (niwa-session-persistence-resume-id workspace session-id))))
                    (list :resumed buffer)
                  '(:inaccessible)))
            '(:inaccessible))
        (error '(:inaccessible)))))

(defun niwa-workspace-inbox--resolve-session (workspace session-id)
  "Return the live `niwa-session' struct for SESSION-ID in WORKSPACE, or nil.
Nil covers both `:deleted' and `:inaccessible'; callers that must tell them
apart use `niwa-workspace-inbox-session-status' directly."
  (pcase (niwa-workspace-inbox-session-status workspace session-id)
    (`(,(or :live :resumed) ,buffer)
     (buffer-local-value 'niwa--session buffer))))

(defun niwa-workspace-inbox-observer-target (workspace responsible-id)
  "Return the execution target for WORKSPACE's RESPONSIBLE-ID, when reachable."
  (when-let* ((session (niwa-workspace-inbox--resolve-session workspace responsible-id))
              ((eq workspace (niwa-session-workspace session))))
    (niwa-session-execution-target session)))

(defun niwa-workspace-inbox-restore-session-tools (session)
  "Restore SESSION's StageReply grant when saved routing confirms its role."
  (let* ((workspace (niwa-session-workspace session))
         (id (niwa-session-session-id session))
         (responsible
          (condition-case err
              (cl-some (lambda (route) (and (equal (plist-get route :session-id) id)
                                           (not (plist-get route :released))))
                       (plist-get (niwa-workspace-inbox--read workspace) :routing))
            (error
             (niwa-diagnostic-warning
              (niwa-diagnostic-scope session) 'niwa
              (format "Inbox routing is unreadable; cannot restore StageReply: %s"
                      (error-message-string err)) :warning)
             nil))))
    (when responsible
      (niwa-workspace-inbox--grant-stage-reply id))))

;;; Admission and delivery

(defun niwa-workspace-inbox--grant-stage-reply (task-id)
  "Add StageReply to TASK-ID's local tool scope."
  (when-let* ((buffer (niwa-session-control-transfer-root-buffer-for-id task-id))
              ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (niwa-preset-add-session-tool "StageReply"))))

(defun niwa-workspace-inbox--mail-id (connection event-id)
  "Return the stable mailbox record id for CONNECTION + EVENT-ID.
Length-prefixes CONNECTION so an embedded colon in either part can never
make two distinct (CONNECTION . EVENT-ID) pairs collide on the same id."
  (format "inbox:%d:%s:%s" (length connection) connection event-id))

(defun niwa-workspace-inbox--retire-interrupted (workspace session connection event-id record)
  "Retire RECORD in SESSION as an unsettled, interrupted Inbox dispatch.
Record the interruption in WORKSPACE for CONNECTION and EVENT-ID without
generating new model input."
  (niwa-workspace-writer-require workspace)
  (niwa-agent-control-acknowledge-mail session (list record))
  (let ((receipt (niwa-workspace-inbox-find-receipt workspace connection event-id)))
    (unless (plist-get receipt :interrupted)
      (niwa-workspace-inbox--write-receipt
       workspace (plist-put (copy-sequence receipt) :interrupted t))
      (niwa-diagnostic-warning
       (niwa-diagnostic-scope workspace) 'niwa
       (format "Connection %s: event %s was interrupted before its reply completed; not redispatched automatically"
               connection event-id)
       :warning))))

(defun niwa-workspace-inbox--admission-current-p (workspace receipt &optional binding)
  "Return non-nil if WORKSPACE still proves RECEIPT's Inbox admission.
An already verified BINDING can come from the writer's store read."
  (condition-case nil
      (pcase-let* ((`(,rule-name ,follow-up ,digest) (plist-get receipt :admission))
                   (connection (plist-get receipt :connection))
                   (thread-id (plist-get receipt :thread-id))
                   (generation (plist-get receipt :generation))
                   (settings (niwa-workspace-inbox-connection-settings workspace connection))
                   (binding (or binding (niwa-workspace-inbox-thread-binding workspace connection thread-id))))
        (and (stringp digest)
             (equal (plist-get receipt :admission)
                    (niwa-workspace-inbox--admission-proof
                     settings rule-name follow-up (plist-get binding :owner-bound)))
             (or (null thread-id)
                 (and binding
                      (integerp generation) (> generation 0)
                      (equal (plist-get binding :rule) rule-name)
                      (equal (plist-get binding :session-id) (plist-get receipt :recipient-id))
                      (equal (plist-get binding :generation) generation)
                      (not (niwa-workspace-inbox--inactive-p binding settings))))))
    (error nil)))

(defun niwa-workspace-inbox--hold-dispatch (workspace message)
  "Retain unread Inbox MESSAGE without waking over it in WORKSPACE."
  (plist-put message :wake nil)
  (niwa--warn-once (niwa-diagnostic-scope workspace)
                   (list 'inbox-admission (plist-get message :id))
                   "An Inbox input was held: its current admission could not be verified. Send a new qualifying event if the work is still needed.")
  t)

(defun niwa-workspace-inbox--dispatch-receipt (session message)
  "Return MESSAGE's exact committed Inbox receipt addressed to SESSION, or nil."
  (condition-case nil
      (let* ((meta (plist-get message :meta))
             (connection (plist-get meta :connection))
             (event-id (plist-get meta :event-id))
             (recipient-id (niwa-session-session-id session)))
        (when (and (memq (plist-get message :type) '(REQUEST MAIL))
                   (equal "/root" (plist-get message :recipient))
                   (stringp recipient-id)
                   (stringp connection) (stringp event-id)
                   (equal (plist-get message :sender) (concat "/inbox/" connection))
                   (equal (plist-get message :id) (niwa-workspace-inbox--mail-id connection event-id)))
          (let ((receipt (niwa-workspace-inbox-find-receipt
                          (niwa-session-workspace session) connection event-id)))
            (and (eq 'committed (plist-get receipt :status))
                 (if (eq 'REQUEST (plist-get message :type))
                     (equal (plist-get receipt :recipient-id) recipient-id)
                   (assoc recipient-id (plist-get receipt :observers)))
                 (equal (plist-get meta :generation) (plist-get receipt :generation))
                 receipt))))
    (error nil)))

(defun niwa-workspace-inbox--root-mail-p (context message)
  "Return non-nil if MESSAGE claims an Inbox sender in root CONTEXT."
  (let ((sender (plist-get message :sender)))
    (and (niwa-session-p context) (stringp sender)
         (string-prefix-p "/inbox/" sender))))

(defun niwa-workspace-inbox--assignment-route (message)
  "Return the Router decision reference carried by MESSAGE."
  (plist-get (plist-get (plist-get message :meta) :origin) :inbox-route))

(defun niwa-workspace-inbox--assignment-current-p (session message)
  "Test Router MESSAGE for SESSION against the current Inbox binding."
  (condition-case nil
      (pcase-let* ((`(,connection ,thread ,id ,generation)
                    (niwa-workspace-inbox--assignment-route message))
                   (workspace (niwa-session-workspace session))
                   (binding (niwa-workspace-inbox-thread-binding workspace connection thread))
                   (receipt (niwa-workspace-inbox-find-receipt workspace connection id))
                   (settings (niwa-workspace-inbox-connection-settings workspace connection)))
        (and (equal generation (plist-get binding :generation))
             (equal id (plist-get binding :event-id))
             (equal (niwa-session-session-id session) (plist-get binding :session-id))
             (eq 'router-routed (plist-get receipt :status))
             (equal (plist-get receipt :admission)
                    (niwa-workspace-inbox--admission-proof settings (car (plist-get receipt :admission)) nil))))
    (error nil)))

(defun niwa-workspace-inbox--retract-stale-pending (workspace session message)
  "Discard SESSION's pending MESSAGE if its generation ended in WORKSPACE."
  (let* ((meta (plist-get message :meta))
         (route (niwa-workspace-inbox--assignment-route message))
         (connection (or (car route) (plist-get meta :connection)))
         (id (or (nth 2 route) (plist-get meta :event-id)))
         (generation (or (nth 3 route) (plist-get meta :generation)))
         (receipt (and connection id (niwa-workspace-inbox-find-receipt workspace connection id))))
    (when (and receipt generation
               (/= generation (niwa-workspace-inbox-binding-generation
                               workspace connection (plist-get receipt :thread-id))))
      (niwa-agent-control-enqueue-session-mail
       session message
       (lambda (_ok error)
         (when (and (not error) (niwa-workspace-inbox--root-mail-p session message))
           (niwa-workspace-inbox--retry-unpublished workspace receipt nil)))
       #'ignore t))))

(defun niwa-workspace-inbox-restore-mail (session)
  "Unseal SESSION's remote mail only on a current, settled Inbox decision."
  (let ((workspace (niwa-session-workspace session)))
    (dolist (message (niwa-session-messages session))
      (when (and (plist-get message :pending-recheck) (not (plist-get message :uncommitted)))
        (if (if (niwa-workspace-inbox--assignment-route message)
                (niwa-workspace-inbox--assignment-current-p session message)
              (when-let* ((receipt (niwa-workspace-inbox--dispatch-receipt session message)))
                (niwa-workspace-inbox--admission-current-p workspace receipt)))
            (cl-remf message :pending-recheck)
          (niwa-workspace-inbox--retract-stale-pending workspace session message))))))

(defun niwa-workspace-inbox--observer-current-p (workspace receipt id)
  "Return non-nil if ID still observes RECEIPT's binding in WORKSPACE."
  (let ((route (niwa-workspace-inbox-thread-binding
                workspace (plist-get receipt :connection) (plist-get receipt :thread-id))))
    (and route (equal (plist-get route :generation) (plist-get receipt :generation))
         (member id (plist-get route :observers)))))

(defun niwa-workspace-inbox--observer-state (receipt id)
  "Return ID's delivery state in RECEIPT."
  (cdr (assoc id (plist-get receipt :observers))))

(defun niwa-workspace-inbox--advance-observer (workspace receipt id from to)
  "Advance ID's observer state FROM to TO for RECEIPT in WORKSPACE.
Verify the receipt and route in one claim-checked read.  `skipped' removes
a confirmed deleted subscriber.  `attempted' also rechecks admission."
  (when-let* ((store (niwa-workspace-inbox--read-for-write workspace))
              (connection (plist-get receipt :connection))
              (current (niwa-workspace-inbox--receipt-in store connection (plist-get receipt :event-id)))
              ((eq 'committed (plist-get current :status)))
              (route (niwa-workspace-inbox--latest-route
                      (plist-get store :routing) connection (plist-get current :thread-id)))
              ((not (plist-get route :released)))
              ((equal (plist-get current :generation) (plist-get receipt :generation)))
              ((equal (plist-get current :generation) (plist-get route :generation)))
              ((equal (plist-get current :recipient-id) (plist-get route :session-id)))
              ((member id (plist-get route :observers)))
              (slot (assoc id (plist-get current :observers)))
              ((or (eq to 'skipped) (eq from (cdr slot))))
              ((or (not (eq to 'attempted))
                   (niwa-workspace-inbox--admission-current-p workspace current route))))
    (when (eq to 'skipped)
      (setf (plist-get route :observers) (remove id (plist-get route :observers))))
    (unless (eq to (cdr slot))
      (setcdr slot to)
      (niwa-workspace-inbox--write workspace store))
    t))

(defun niwa-workspace-inbox--observer-admitted-p (workspace receipt id)
  "Verify ID's observer eligibility and RECEIPT's admission in WORKSPACE."
  (and (niwa-workspace-inbox--admission-current-p workspace receipt)
       (condition-case nil (niwa-workspace-inbox--observer-current-p workspace receipt id)
         (error nil))))

(defun niwa-workspace-inbox--recheck-wake (session message)
  "Hold MESSAGE's wake if SESSION can no longer verify its Inbox admission."
  (cond
   ((niwa-workspace-inbox--assignment-route message)
    (unless (niwa-workspace-inbox--assignment-current-p session message)
      (niwa-workspace-inbox--hold-dispatch (niwa-session-workspace session) message)))
   ((plist-get (plist-get message :meta) :router)
    (niwa-workspace-router-recheck-wake session message))
   ((niwa-workspace-inbox--root-mail-p session message)
    (let ((workspace (niwa-session-workspace session))
          (id (niwa-session-session-id session))
          (receipt (niwa-workspace-inbox--dispatch-receipt session message)))
      (if (eq 'MAIL (plist-get message :type))
          (unless (and (memq (niwa-workspace-inbox--observer-state receipt id) '(committed attempted))
                       (niwa-workspace-inbox--observer-admitted-p workspace receipt id))
            (plist-put message :wake nil))
        (unless (and receipt (niwa-workspace-inbox--admission-current-p workspace receipt))
          (niwa-workspace-inbox--hold-dispatch workspace message)))))))

(defun niwa-workspace-inbox--claim-dispatch (context message)
  "Gate inbox-owned MESSAGE's dispatch in CONTEXT.
Return non-nil to exclude unverifiable mail or a repeated primary attempt.
An observer attempt can be repeated until the receiving mailbox consumes it."
  (cond
   ((plist-get message :pending-recheck) t)
   ((and (niwa-session-p context) (niwa-workspace-inbox--assignment-route message))
    (unless (niwa-workspace-inbox--assignment-current-p context message)
      (niwa-workspace-inbox--hold-dispatch (niwa-session-workspace context) message)))
   ((and (niwa-session-p context) (plist-get (plist-get message :meta) :router))
    (niwa-workspace-router-skip-mail-p context message))
   ((niwa-workspace-inbox--root-mail-p context message)
    (let ((workspace (niwa-session-workspace context))
          (id (niwa-session-session-id context)))
      (condition-case nil
          (progn
            (niwa-workspace-writer-require workspace)
            (let ((receipt (niwa-workspace-inbox--dispatch-receipt context message)))
              (cond
               ((eq 'MAIL (plist-get message :type))
                (let ((state (niwa-workspace-inbox--observer-state receipt id)))
                  (not (and (memq state '(committed attempted))
                            (niwa-workspace-inbox--advance-observer workspace receipt id state 'attempted)))))
               ((null receipt) (niwa-workspace-inbox--hold-dispatch workspace message))
               ((plist-get receipt :attempted)
                (niwa-workspace-inbox--retire-interrupted workspace context
                                                         (plist-get receipt :connection)
                                                         (plist-get receipt :event-id) message)
                t)
               ((not (niwa-workspace-inbox--admission-current-p workspace receipt))
                (niwa-workspace-inbox--hold-dispatch workspace message))
               (t
                (niwa-workspace-inbox--write-receipt
                 workspace (plist-put (copy-sequence receipt) :attempted t))
                nil))))
        (niwa-workspace-writer-held (plist-put message :wake nil) t))))))

(setq niwa-agent-control-recheck-wake-function #'niwa-workspace-inbox--recheck-wake
      niwa-tools-mailbox-claim-function #'niwa-workspace-inbox--claim-dispatch)

(defun niwa-workspace-inbox--reoffer (workspace connection event-id recipient-id mail-id)
  "Offer acknowledged MAIL-ID to RECIPIENT-ID in WORKSPACE if still unread.
For CONNECTION's EVENT-ID, retire an earlier attempt only when its root
is idle.  Mark unattempted mail even while busy, for the next idle turn."
  (when-let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection event-id))
              (session (niwa-workspace-inbox--resolve-session workspace recipient-id)))
    (when (niwa-agent-control-pending-mail session mail-id)
      (niwa-workspace-inbox-restore-mail session))
    (when-let* ((record (niwa-agent-control-session-mail-record session mail-id)))
      (cond
       ((plist-get receipt :attempted)
        (unless (niwa-turn-busy-p (niwa-session-root-buffer session))
          (niwa-workspace-inbox--retire-interrupted workspace session connection event-id record)))
       ((niwa-workspace-inbox--admission-current-p workspace receipt)
        (niwa-agent-control-mark-wake session mail-id)
        (niwa-pending-inputs-offer-root-event session))
       (t (niwa-workspace-inbox--hold-dispatch workspace record))))))

(defconst niwa-workspace-inbox--payload-max-length 4000
  "Maximum rendered length of an Inbox event's mailbox payload text.")

(defun niwa-workspace-inbox--render-reference (facts)
  "Render the one bounded contextual quote from FACTS, when present."
  (let ((url (plist-get facts :referenced_comment_url))
        (body (plist-get facts :referenced_comment_body)))
    (when (and (niwa-workspace-inbox--safe-url-p url) (<= (length url) 1024) (stringp body))
      (format "\n\nReferenced comment (context only): %s\n%s"
              url (substring body 0 (min 1200 (length body)))))))

(defun niwa-workspace-inbox--render-payload (event-id facts &optional observer)
  "Render EVENT-ID and FACTS as a bounded authored/body mailbox payload.
The mailbox record's `:payload' must be a string; FACTS is the plugin's own
arbitrary event plist.  This rendered text is the only copy of FACTS this
module keeps in the recipient's mailbox -- never a second event-body store.
Unrecognized keys in FACTS are not rendered; this produces a prompt, not a
transport for arbitrary structured data.  EVENT-ID is exposed verbatim as
the StageReply tool's `event_ref' -- the only way the model can learn which
id to reply to.  For OBSERVER context, label it as a source event instead."
  (let* ((author (or (plist-get facts :author_login) (plist-get facts :author)))
         (body (or (plist-get facts :body) ""))
         (text (format "[%s: %s] %s" (if observer "source event" "event_ref") event-id
                      (if (and (stringp author) (not (string-empty-p author)))
                          (format "%s: %s" author body)
                        (format "%s" body))))
         (context (niwa-workspace-inbox--render-reference facts))
         (limit (- niwa-workspace-inbox--payload-max-length (length context))))
    (concat (if (> (length text) limit) (concat (substring text 0 (- limit 3)) "...") text)
            context)))

(defun niwa-workspace-inbox--commit-mail (workspace receipt facts acknowledge)
  "Commit FACTS to the recipient anchored by RECEIPT in WORKSPACE.
Call ACKNOWLEDGE only after durable commit and before offering the wake."
  (when-let* ((connection (plist-get receipt :connection))
              (event-id (plist-get receipt :event-id))
              (recipient-id (plist-get receipt :recipient-id))
              (session (niwa-workspace-inbox--resolve-session workspace recipient-id))
              (mail-id (niwa-workspace-inbox--mail-id connection event-id))
              (payload (niwa-workspace-inbox--render-payload event-id facts)))
    (when (plist-get receipt :thread-id) (niwa-workspace-inbox--grant-stage-reply recipient-id))
    (let (refused)
      (niwa-agent-control-enqueue-session-mail
       session
       (list :type 'REQUEST :id mail-id
             :sender (format "/inbox/%s" connection) :recipient "/root"
             :held t
             :payload (niwa-workspace-inbox--render-payload event-id facts) :timestamp (current-time)
             :meta (list :connection connection :event-id event-id :generation (plist-get receipt :generation)))
       (lambda (success error)
         (cond
          (success
           (when-let* ((current (niwa-workspace-inbox--confirm-primary-commit workspace receipt)))
             (niwa-workspace-inbox--finish-delivery
              workspace current acknowledge
              (when (plist-get current :observers)
                (niwa-workspace-inbox--render-payload event-id facts t)))))
          ((and refused (not error)) (niwa-workspace-inbox--retry-unpublished workspace receipt facts))))
       (lambda (_mail)
         (let* ((current (niwa-workspace-inbox-find-receipt workspace connection event-id))
                (thread (plist-get receipt :thread-id))
                (follow-up (cadr (plist-get receipt :admission)))
                (settings (niwa-workspace-inbox-connection-settings workspace connection))
                (binding (niwa-workspace-inbox-thread-binding workspace connection thread)))
           (setq refused
                 (not (and (equal (plist-get current :generation) (plist-get receipt :generation))
                           (eq 'committing (plist-get current :status))
                           (niwa-workspace-inbox--admission-current-p workspace current)
                           (or follow-up (not (niwa-workspace-inbox--router-p settings thread)))
                           (niwa-workspace-inbox--offer-admitted-p
                            workspace current facts settings binding (not follow-up))
                           (niwa-workspace-inbox--admission-current-p workspace current))))
           (not refused))) t))))

(defun niwa-workspace-inbox--retry-unpublished (workspace receipt facts)
  "Recover RECEIPT with FACTS when WORKSPACE proved mail never published."
  (let* ((connection (plist-get receipt :connection))
         (event-id (plist-get receipt :event-id))
         (current (niwa-workspace-inbox-find-receipt workspace connection event-id)))
    (when (eq 'committing (plist-get current :status))
      (setq current (plist-put current :status 'admitting))
      (niwa-workspace-inbox--resume-held workspace (niwa-workspace-inbox--hold workspace current facts)))))

(defun niwa-workspace-inbox--confirm-primary-commit (workspace receipt)
  "Settle primary mail for RECEIPT with its current observer slots in WORKSPACE."
  (let* ((store (niwa-workspace-inbox--read-for-write workspace))
         (current (niwa-workspace-inbox--receipt-in
                   store (plist-get receipt :connection) (plist-get receipt :event-id))))
    (when (and (equal (plist-get receipt :generation) (plist-get current :generation))
               (equal (plist-get receipt :recipient-id) (plist-get current :recipient-id)))
      (pcase (plist-get current :status)
        ('committing
         (niwa-workspace-inbox--write-receipt workspace (plist-put current :status 'committed)))
        ('committed current)))))

(defun niwa-workspace-inbox--settle (workspace receipt)
  "Return the current truth of RECEIPT in WORKSPACE from durable evidence.
One of `committed', `unknown' (a `committing' receipt without mailbox or
transcript evidence of its mail id -- never resent, never re-dispatched,
because its recipient was already durably created), or RECEIPT's own status
for every other case (`no-match', `admitting')."
  (pcase (plist-get receipt :status)
    ('committing
     (let* ((mail-id (niwa-workspace-inbox--mail-id
                      (plist-get receipt :connection) (plist-get receipt :event-id)))
            (session (niwa-workspace-inbox--resolve-session
                      workspace (plist-get receipt :recipient-id))))
       (if (and session (niwa-workspace-inbox--admission-current-p workspace receipt)
                (niwa-coordination-mail-seen-p
                         (niwa-session-root-buffer session) mail-id))
           'committed
         'unknown)))
    (status status)))

(defun niwa-workspace-inbox--offer-observer (workspace receipt session mail-id)
  "Reoffer unread observer MAIL-ID from RECEIPT to WORKSPACE's SESSION."
  (let ((id (niwa-session-session-id session)))
    (when (and (memq (niwa-workspace-inbox--observer-state receipt id) '(committed attempted))
               (niwa-workspace-inbox--observer-admitted-p workspace receipt id)
               (niwa-agent-control-session-mail-record session mail-id))
      (niwa-agent-control-mark-wake session mail-id)
      (niwa-pending-inputs-offer-root-event session))))

(defun niwa-workspace-inbox--sync-observer (workspace receipt id target payload cold-mail done)
  "Settle ID's context for RECEIPT in WORKSPACE with execution TARGET.
Only a source retry with PAYLOAD can write missing mail.  Replay uses
COLD-MAIL to find unread evidence without resuming already settled roots.
Call DONE with non-nil once ID's delivery has settled or been skipped."
  (let* ((connection (plist-get receipt :connection))
         (event-id (plist-get receipt :event-id))
         (thread (plist-get receipt :thread-id))
         (mail-id (niwa-workspace-inbox--mail-id connection event-id))
         (state (niwa-workspace-inbox--observer-state receipt id)))
    (cond
     ((eq state 'skipped) (funcall done t))
     ((not (niwa-workspace-inbox--observer-current-p workspace receipt id))
      (funcall done t))
     ((and cold-mail (not (niwa-workspace-inbox--unread-p workspace receipt cold-mail id)))
      (funcall done state))
     (t
      (pcase (and target (niwa-workspace-inbox-session-status workspace id target))
        (`(,(or :live :resumed) ,buffer)
         (let ((session (buffer-local-value 'niwa--session buffer)))
           (cond
            ((or state (niwa-coordination-mail-seen-p buffer mail-id))
             (unless state
               (niwa-workspace-inbox--advance-observer workspace receipt id nil 'committed))
             (niwa-workspace-inbox--offer-observer workspace
              (niwa-workspace-inbox-find-receipt workspace connection event-id) session mail-id)
             (funcall done t))
            (payload
             (niwa-agent-control-enqueue-session-mail
              session
              (list :type 'MAIL :id mail-id :sender (concat "/inbox/" connection) :recipient "/root"
                    :held t :timestamp (current-time)
                    :meta (list :connection connection :event-id event-id
                                :generation (plist-get receipt :generation))
                    :payload (concat
                              (format "Read-only Inbox context for %s / %s (not an assignment).\n"
                                      connection thread)
                              (format "Responsible session: session:%s. Send private findings there with SendMessage; do not StageReply for this event.\n\n"
                                      (plist-get receipt :recipient-id))
                              payload))
              (lambda (success _error)
                (when success
                  (niwa-workspace-inbox--advance-observer workspace receipt id nil 'committed)
                  (niwa-workspace-inbox--offer-observer workspace
                   (niwa-workspace-inbox-find-receipt workspace connection event-id) session mail-id))
                (funcall done success))))
            (t (funcall done nil)))))
        ('(:deleted)
         (niwa-workspace-inbox--advance-observer workspace receipt id nil 'skipped)
         (funcall done t))
        (_ (funcall done state)))))))

(defun niwa-workspace-inbox--finish-delivery (workspace receipt acknowledge &optional payload cold-mail)
  "Settle RECEIPT's observer copies in WORKSPACE, then ACKNOWLEDGE and reoffer.
PAYLOAD is available on source delivery; COLD-MAIL is for startup replay.
Other recipients can still receive mail if one observer fails; the source
is not acknowledged until every copy settles."
  (let* ((connection (plist-get receipt :connection))
         (event-id (plist-get receipt :event-id))
         (recipient (plist-get receipt :recipient-id))
         (observers (plist-get receipt :observers))
         (target (and observers (niwa-workspace-inbox-observer-target workspace recipient)))
         (remaining (length observers)) failed)
    (cl-labels ((finish ()
                  (unless failed (funcall acknowledge t))
                  (niwa-workspace-inbox--reoffer workspace connection event-id recipient
                                                (niwa-workspace-inbox--mail-id connection event-id))))
      (if (zerop remaining)
          (finish)
        (dolist (entry observers)
          (let ((id (car entry)) called)
            (cl-labels ((done (success)
                          (unless called
                            (setq called t)
                            (unless success
                              (setq failed t)
                              (when payload
                                (niwa--warn-once (niwa-diagnostic-scope workspace)
                                 (list 'inbox-observer connection event-id id)
                                 "Connection %s: context for %s on event %s could not settle; awaiting source retry"
                                 connection id event-id)))
                            (when (zerop (cl-decf remaining)) (finish)))))
              (condition-case err
                  (niwa-workspace-inbox--sync-observer workspace receipt id target payload cold-mail #'done)
                (error (if called (signal (car err) (cdr err)) (done nil)))))))))))

(defun niwa-workspace-inbox--settle-and-ack (workspace receipt acknowledge &optional payload cold-mail)
  "Settle RECEIPT in WORKSPACE and return its status.
Call ACKNOWLEDGE only on positive evidence, before reoffering primary mail.
PAYLOAD supports a source retry; COLD-MAIL caches unread evidence on replay."
  (let ((status (niwa-workspace-inbox--settle workspace receipt)))
    (pcase status
      ('committed
       (when-let* ((current (niwa-workspace-inbox--confirm-primary-commit workspace receipt)))
         (niwa-workspace-inbox--finish-delivery workspace current acknowledge payload cold-mail)))
      ((or 'no-match 'duplicate 'closed 'router-routed 'router-declined 'router-revoked)
       (funcall acknowledge t)))
    status))

(defun niwa-workspace-inbox--dispatch (workspace connection event-id thread-id facts acknowledge
                                       task-id admission reservation)
  "Bind CONNECTION + THREAD-ID to TASK-ID under ADMISSION in WORKSPACE.
Then commit EVENT-ID's FACTS to TASK-ID's mailbox and call ACKNOWLEDGE
once that commit settles; THREAD-ID may be nil.
RESERVATION identifies the admitted generation of the new start."
  (let* ((route (niwa-workspace-inbox-thread-binding workspace connection thread-id))
         (generation (if (not thread-id) 0
                          (if (niwa-workspace-inbox--owns-binding-p reservation route)
                              (plist-get route :generation)
                            (niwa-workspace-inbox--bind workspace connection thread-id task-id
                                                        (car admission) nil reservation))))
         (receipt (append (niwa-workspace-inbox--receipt connection event-id thread-id 'committing facts)
                          (list :recipient-id task-id :generation generation :admission admission
                                :admitted-generation (or (plist-get reservation :admitted-generation)
                                                         (plist-get reservation :generation))))))
    (when generation
      (niwa-workspace-inbox--write-receipt workspace receipt)
      (niwa-workspace-inbox--commit-mail workspace receipt facts acknowledge))))

(defun niwa-workspace-inbox--complete-start (workspace receipt facts acknowledge &optional fresh)
  "Dispatch RECEIPT with FACTS in WORKSPACE, then ACKNOWLEDGE.
FRESH means the recipient ID was just allocated and cannot exist yet."
  (let* ((id (plist-get receipt :event-id)) (thread (plist-get receipt :thread-id))
         (task-id (plist-get receipt :recipient-id))
         (connection (plist-get receipt :connection))
         (status (unless fresh (car (niwa-workspace-inbox-session-status workspace task-id)))))
    (pcase status
      ((or 'nil :deleted)
       (niwa-coordination-launch-task
        workspace (format "Inbox %.20s/%s" connection (substring task-id -12)) nil task-id t)
       (niwa-workspace-inbox--resume-held workspace receipt))
      ((or :live :resumed)
       (niwa-coordination-register-task workspace task-id t)
       (let* ((current (niwa-workspace-inbox-find-receipt workspace connection id))
              (binding (niwa-workspace-inbox-thread-binding workspace connection thread))
              (settings (niwa-workspace-inbox-connection-settings workspace connection)))
         (if (and (equal receipt current)
                  (not (niwa-workspace-inbox--router-p settings thread))
                  (or (not binding) (niwa-workspace-inbox--owns-binding-p receipt binding))
                  (niwa-workspace-inbox--generation-current-p workspace receipt binding)
                  (niwa-workspace-inbox--offer-admitted-p workspace receipt facts settings binding t))
             (niwa-workspace-inbox--dispatch workspace connection id thread facts acknowledge
                                             task-id (plist-get receipt :admission) receipt)
           (niwa-workspace-inbox--resume-held workspace receipt)))))))

(defun niwa-workspace-inbox--start (workspace connection event-id thread-id facts acknowledge admission)
  "Reserve a task for EVENT-ID before launching it in WORKSPACE.
CONNECTION, THREAD-ID and ADMISSION describe the route.  Dispatch FACTS
to the reserved task, then ACKNOWLEDGE after committing the mail."
  (require 'niwa-session-persistence)
  (let ((receipt (append (niwa-workspace-inbox--receipt connection event-id thread-id 'admitting facts)
                         (list :recipient-id (niwa-session-persistence-allocate-session-id
                                              (niwa-session-artifacts-sessions-dir workspace))
                               :admission admission
                               :generation (niwa-workspace-inbox-binding-generation workspace connection thread-id)))))
    (setq receipt (niwa-workspace-inbox--hold workspace receipt facts))
    (niwa-workspace-inbox--complete-start workspace receipt facts acknowledge t)))

;;; Source close: stop following, durably, with no turn or launch

(defun niwa-workspace-inbox--close-match-p (settings facts)
  "Return non-nil when FACTS match SETTINGS' enabled source-close rule.
SETTINGS' `:inbox' `:close_when' is a matcher in the same shape as a start
rule's `:when', evaluated by the same `niwa-workspace-inbox-eval-rule'.
Absent `:close_when' disables this entirely -- the default, matching
every connection's settings before this field existed."
  (when-let* ((matcher (plist-get (plist-get settings :inbox) :close_when)))
    (niwa-workspace-inbox-eval-rule (list :when matcher) facts)))

(defun niwa-workspace-inbox--close (workspace connection event-id thread-id facts)
  "Record EVENT-ID as a terminal source-close for CONNECTION in WORKSPACE.
Releases THREAD-ID's current binding, when one exists, in the very same
store read/write that adds the new `closed' receipt: a crash can never
see one without the other.  THREAD-ID may be nil, already released, or
never bound at all -- then nothing releases, only the receipt is added.
Store only display metadata from FACTS.  Start nothing, send no mail, and
leave every other receipt and already admitted mail untouched."
  (let* ((store (niwa-workspace-inbox--end-thread (niwa-workspace-inbox--read-for-write workspace) connection thread-id))
         (receipts (cons (niwa-workspace-inbox--receipt connection event-id thread-id 'closed facts)
                         (cl-remove-if (lambda (item)
                                         (and (equal connection (plist-get item :connection))
                                              (equal event-id (plist-get item :event-id))))
                                       (plist-get store :receipts)))))
    (niwa-workspace-inbox--write workspace (plist-put store :receipts receipts))))

(defun niwa-workspace-inbox--follow-up-p (settings facts)
  "Return non-nil when FACTS may follow a bound thread under SETTINGS.
SETTINGS' optional `:inbox' `:follow_up_when' is a matcher like a start rule's
`:when'.  Absent, every event on a bound thread follows."
  (let ((matcher (plist-get (plist-get settings :inbox) :follow_up_when)))
    (or (null matcher) (niwa-workspace-inbox-eval-rule (list :when matcher) facts))))

(defun niwa-workspace-inbox--author-denied-p (settings facts)
  "Return non-nil if a connector vetoed FACTS under SETTINGS."
  (and (plist-get settings :source) (plist-member facts :author_allowed)
       (not (eq t (plist-get facts :author_allowed)))))

(defun niwa-workspace-inbox--gate (settings facts &optional binding starting)
  "Decide FACTS under SETTINGS: close, deny, then follow BINDING or start.
Return `closed', `no-match', `follow-up', or the selected start rule.
With `:undecided' as BINDING, stop after close and author checks.
STARTING rechecks the start rule for an existing provisional binding."
  (cond
   ((niwa-workspace-inbox--close-match-p settings facts) 'closed)
   ((niwa-workspace-inbox--author-denied-p settings facts) 'no-match)
   ((eq binding :undecided) nil)
   ((and binding (not starting)) (if (niwa-workspace-inbox--follow-up-p settings facts) 'follow-up 'no-match))
   (t (or (niwa-workspace-inbox--start-candidate settings facts) 'no-match))))

(defun niwa-workspace-inbox--gate-proof (settings gate binding)
  "Return the admission proof of GATE under SETTINGS and optional BINDING."
  (cond
   ((eq gate 'follow-up)
    (niwa-workspace-inbox--admission-proof settings (plist-get binding :rule) t (plist-get binding :owner-bound)))
   ((consp gate) (niwa-workspace-inbox--admission-proof settings (plist-get gate :name) nil))))

(defun niwa-workspace-inbox--offer-admitted-p (workspace receipt facts settings binding &optional starting)
  "Check the current WORKSPACE offer and proof for RECEIPT's FACTS.
SETTINGS and BINDING are current.  STARTING rechecks a provisional route."
  (let ((offer (niwa-workspace-inbox--live-offer workspace (plist-get receipt :connection)
                                                 (plist-get receipt :event-id)))
        (criterion (plist-get (plist-get settings :inbox) :semantic)))
    (and offer (equal facts (nth 2 offer))
         (when-let* ((proof (niwa-workspace-inbox--gate-proof
                             settings (niwa-workspace-inbox--gate settings facts binding starting) binding)))
           (equal proof (plist-get receipt :admission)))
         (or (not criterion)
             (and (eq 'match (plist-get receipt :semantic-decision))
                  (equal (plist-get receipt :semantic-proof)
                         (niwa-workspace-inbox--semantic-proof criterion (plist-get receipt :thread-id) facts)))))))

(defun niwa-workspace-inbox--router-p (settings thread)
  "Return non-nil if SETTINGS route an unbound THREAD to the Router."
  (and thread (eq 'ask-router (plist-get (plist-get settings :inbox) :on_new_thread))))

(defun niwa-workspace-inbox--maybe-notice-owner (workspace connection event-id thread-id facts settings)
  "Handle a notice in WORKSPACE from CONNECTION's EVENT-ID on THREAD-ID.
Notify on a one-shot watch or a match of FACTS under SETTINGS."
  (let* ((key (cons connection thread-id))
         (watch (and (equal (plist-get facts :kind) "pr_merged")
                     (member key (plist-get (niwa-workspace-inbox--read workspace) :merge-watches))))
         (matcher (plist-get (plist-get settings :inbox) :notify_owner_when)))
    (when (or watch (and matcher (niwa-workspace-inbox-eval-rule (list :when matcher) facts)))
      (when (or watch (when-let* ((binding (niwa-workspace-inbox-thread-binding workspace connection thread-id)))
                        (not (niwa-workspace-inbox--inactive-p binding settings))))
        (niwa-workspace-outbox-notify-owner
         workspace (if watch (cons 'merge-watch key) (niwa-workspace-inbox--mail-id connection event-id))
         (format "Connection %s, thread %s: %s" connection thread-id
                 (truncate-string-to-width (format "%s" (plist-get facts :body)) 200))))
      (niwa-workspace-inbox--write-receipt
       workspace (niwa-workspace-inbox--receipt connection event-id thread-id 'no-match facts) (and watch key))
      t)))

(defun niwa-workspace-inbox--admit (workspace connection event-id thread-id facts settings
                                    acknowledge semantic-check &optional reservation)
  "Admit EVENT-ID and FACTS for CONNECTION in WORKSPACE, then ACKNOWLEDGE.
Apply SEMANTIC-CHECK only to events otherwise eligible for task delivery.
A close rule in SETTINGS takes precedence and releases THREAD-ID without
launching work.  A bound thread bypasses start rules unless inactive or its
recipient is confirmed deleted.  A rematch reuses a retained root with a
fresh generation; an inaccessible root leaves the event retryable.
RESERVATION identifies prior side effects, never an exception to policy."
  (let* ((binding (niwa-workspace-inbox-thread-binding workspace connection thread-id))
         (expired (and reservation (not (niwa-workspace-inbox--generation-current-p workspace reservation binding))))
         (provisional (and reservation binding (not expired) (not (plist-get binding :owner-bound))
                           (not (cadr (plist-get reservation :admission)))
                           (equal (plist-get binding :session-id) (plist-get reservation :recipient-id))))
         (gate (niwa-workspace-inbox--gate settings facts :undecided)))
   (cond
   ((niwa-workspace-inbox--maybe-notice-owner workspace connection event-id thread-id facts settings)
    (when provisional (niwa-workspace-inbox-release workspace connection thread-id))
    (funcall acknowledge t))
   ((eq gate 'closed)
    (niwa-workspace-inbox--close workspace connection event-id thread-id facts)
    (funcall acknowledge t))
   ((or (eq gate 'no-match) (and expired (not binding)))
    (when provisional (niwa-workspace-inbox-release workspace connection thread-id))
    (niwa-workspace-inbox--write-receipt
     workspace (niwa-workspace-inbox--receipt connection event-id thread-id 'no-match facts))
    (funcall acknowledge t))
   (t
    (let ((current (plist-get binding :session-id)))
      (when (and current
                (or (niwa-workspace-inbox--inactive-p binding settings)
                    (eq :deleted (car (niwa-workspace-inbox-session-status workspace current)))))
        (niwa-workspace-inbox-release workspace connection thread-id)
        (setq binding nil expired reservation)))
    (if-let* ((bound (and (not provisional) (plist-get binding :session-id))))
        (when (memq (car (niwa-workspace-inbox-session-status workspace bound)) '(:live :resumed))
          (if (not (eq 'follow-up (niwa-workspace-inbox--gate settings facts binding)))
              ;; Rejected under a real current binding: a durable no-match, so
              ;; neither a replay nor a later release can start work from it.
              (progn
                (niwa-workspace-inbox--write-receipt
                 workspace (niwa-workspace-inbox--receipt connection event-id thread-id 'no-match facts))
                (funcall acknowledge t))
            (when (funcall semantic-check)
              (let* ((generation (plist-get binding :generation))
                     (admission (niwa-workspace-inbox--gate-proof settings 'follow-up binding))
                     (receipt (append (niwa-workspace-inbox--receipt connection event-id thread-id 'committing facts)
                                      (list :recipient-id bound :generation generation :admission admission
                                            :observers (mapcar #'list (plist-get binding :observers))))))
                (niwa-workspace-inbox--touch-route workspace connection thread-id generation)
                (niwa-workspace-inbox--write-receipt workspace receipt)
                (niwa-workspace-inbox--commit-mail workspace receipt facts acknowledge)))))
      (if-let* (((not expired))
                (admission (niwa-workspace-inbox--gate-proof
                            settings (niwa-workspace-inbox--gate settings facts binding provisional) binding)))
          (let* ((released (and thread-id (niwa-workspace-inbox--thread-record
                                           workspace connection thread-id)))
                 (retained-id (and released (plist-get released :released)
                                   (plist-get released :session-id)))
                 (ask-router (niwa-workspace-inbox--router-p settings thread-id))
                 (retained-status (and (not ask-router) retained-id
                                       (car (niwa-workspace-inbox-session-status
                                             workspace retained-id)))))
            (when (and (not (eq retained-status :inaccessible)) (funcall semantic-check))
              (cond
               (ask-router
                (when provisional (niwa-workspace-inbox-release workspace connection thread-id))
                (niwa-workspace-router-submit workspace connection event-id thread-id facts admission))
               (reservation
                (niwa-workspace-inbox--complete-start
                 workspace (niwa-workspace-inbox--hold
                            workspace (plist-put (plist-put reservation :status 'admitting) :admission admission) facts)
                 facts acknowledge))
               ((memq retained-status '(:live :resumed))
                (niwa-workspace-inbox--dispatch workspace connection event-id thread-id facts
                                                acknowledge retained-id admission
                                                (list :event-id event-id :generation (or (plist-get released :generation) 0))))
               (t (niwa-workspace-inbox--start workspace connection event-id thread-id
                                              facts acknowledge admission)))))
        (when (and binding provisional) (niwa-workspace-inbox-release workspace connection thread-id))
        (niwa-workspace-inbox--write-receipt
         workspace (niwa-workspace-inbox--receipt connection event-id thread-id 'no-match facts))
        (funcall acknowledge t)))))))

;;; Public submit/replay API

(defconst niwa-workspace-inbox--semantic-retry-seconds 5
  "Initial retry delay for a held semantic event, in seconds.")

(defconst niwa-workspace-inbox--semantic-max-attempts 8
  "Maximum classifier calls for one event before an owner must retry.")

(defvar niwa-workspace-inbox--semantic-jobs (make-hash-table :test #'equal)
  "In-flight or backing-off classifications, keyed by source thread or event.")

(defun niwa-workspace-inbox--semantic-key (workspace connection event)
  "Return the classification slot for EVENT on WORKSPACE's CONNECTION."
  (list (niwa-workspace-state-dir workspace) connection
        (if-let* ((thread (plist-get event :thread-id)))
            (cons 'thread thread)
          (cons 'event (plist-get event :event-id)))))

(defun niwa-workspace-inbox--semantic-job (key)
  "Return a live classification job (event ID, proof, active predicate) at KEY."
  (let* ((job (gethash key niwa-workspace-inbox--semantic-jobs)) (active (nth 2 job)))
    (and (or (not active) (funcall active)) job)))

(defun niwa-workspace-inbox--semantic-proof (criterion thread facts)
  "Fingerprint the CRITERION, THREAD and FACTS used for classification."
  (let ((print-length nil) (print-level nil) (print-quoted nil)
        (print-escape-newlines t) (print-escape-control-characters t))
    (secure-hash 'sha256 (prin1-to-string (list criterion thread facts)))))

(defun niwa-workspace-inbox--semantic-hold (workspace receipt)
  "Keep RECEIPT pending in WORKSPACE with a visible exhausted budget."
  (niwa-workspace-inbox--write-receipt workspace (plist-put receipt :status 'semantic-held))
  (let ((connection (plist-get receipt :connection)) (id (plist-get receipt :event-id)))
    (niwa-workspace-outbox-notify-owner
     workspace (list 'semantic-exhausted connection id)
     (format "Inbox %s event %s: semantic filter stopped. Use Retry filter in Inbox threads." connection id)))
  nil)

(defun niwa-workspace-inbox-retry-semantic (workspace connection id)
  "Reset the classifier budget for CONNECTION's held ID in WORKSPACE."
  (niwa-workspace-writer-require workspace)
  (let ((receipt (niwa-workspace-inbox-find-receipt workspace connection id)))
    (unless (eq 'semantic-held (plist-get receipt :status))
      (user-error "This Inbox event no longer needs a manual filter retry"))
    (setf (plist-get receipt :status) 'filtering
          (plist-get receipt :semantic-attempts) 0)
    (niwa-workspace-inbox--resume-held workspace (niwa-workspace-inbox--write-receipt workspace receipt))))

(defun niwa-workspace-inbox--semantic-check (workspace connection event existing criterion acknowledge active)
  "Check EVENT for CRITERION in WORKSPACE's CONNECTION.
EXISTING caches verdicts.  Resume with ACKNOWLEDGE only while ACTIVE holds."
  (if (not criterion)
      t
    (let* ((id (plist-get event :event-id)) (facts (plist-get event :facts))
           (thread (plist-get event :thread-id))
           (key (niwa-workspace-inbox--semantic-key workspace connection event))
           (proof (niwa-workspace-inbox--semantic-proof criterion thread facts))
           (cached (equal proof (plist-get existing :semantic-proof)))
           (running (niwa-workspace-inbox--semantic-job key))
           (attempts (or (plist-get existing :semantic-attempts) 0)))
      (cond
       ((and cached (eq 'match (plist-get existing :semantic-decision))) t)
       ((and cached (eq 'no-match (plist-get existing :semantic-decision)))
        (niwa-workspace-inbox--write-receipt workspace (plist-put existing :status 'no-match))
        (funcall acknowledge t)
        nil)
       ((and (equal id (car running)) (equal proof (nth 1 running))) nil)
       ((eq 'semantic-held (plist-get existing :status)) nil)
       ((>= attempts niwa-workspace-inbox--semantic-max-attempts)
        (niwa-workspace-inbox--semantic-hold workspace existing))
       (t
        (niwa-workspace-writer-require workspace)
        (let* ((job (list id proof active))
               (attempt (1+ attempts))
               (draft (or (copy-sequence existing)
                          (niwa-workspace-inbox--receipt connection id thread 'filtering facts)))
               (receipt
                (niwa-workspace-inbox--hold
                 workspace (plist-put (plist-put draft :status 'filtering) :semantic-attempts attempt) facts)))
          (puthash key job niwa-workspace-inbox--semantic-jobs)
          (cl-labels ((retry ()
                        (when (eq job (gethash key niwa-workspace-inbox--semantic-jobs))
                          (remhash key niwa-workspace-inbox--semantic-jobs)
                          (niwa-workspace-inbox--resume-held workspace receipt))))
            (niwa-workspace-inbox-semantic-request
             criterion facts
             (lambda (verdict)
               (when (eq job (gethash key niwa-workspace-inbox--semantic-jobs))
                 (if (not (and (niwa-workspace-inbox--facts-current-p workspace receipt)
                               (eq 'filtering (plist-get (niwa-workspace-inbox-find-receipt workspace connection id)
                                                         :status))))
                     (remhash key niwa-workspace-inbox--semantic-jobs)
                   (let* ((decision (car verdict))
                          (exhausted (and (eq decision 'unknown)
                                          (>= attempt niwa-workspace-inbox--semantic-max-attempts)))
                          (delay (min 300 (* niwa-workspace-inbox--semantic-retry-seconds
                                             (expt 2 (min 6 (1- attempt))))))
                          ;; Keep a retry even if persisting the verdict fails.
                          (timer (run-at-time delay nil #'retry)))
                     (niwa-workspace-writer-require workspace)
                     (let ((saved (copy-sequence receipt)))
                       (setf (plist-get saved :semantic-proof) proof
                             (plist-get saved :semantic-decision) decision
                             (plist-get saved :semantic-reason) (cdr verdict))
                       (if exhausted (niwa-workspace-inbox--semantic-hold workspace saved)
                         (niwa-workspace-inbox--write-receipt workspace saved)))
                     (cond
                      (exhausted (cancel-timer timer) (remhash key niwa-workspace-inbox--semantic-jobs))
                      ((eq decision 'unknown)
                         (niwa-workspace-outbox-notify-owner
                          workspace (list 'semantic-hold connection id)
                          (format "Inbox %s event %s: semantic filter held for retry. See Inbox receipts."
                                  connection id)))
                      (t
                       (cancel-timer timer)
                       (retry)))))))))
        nil))))))

(defun niwa-workspace-inbox--event-key-p (id)
  "Return non-nil if ID is a bounded, non-blank event or thread key."
  (and (stringp id) (<= 1 (length id) 512) (not (string-blank-p id))))

(defun niwa-workspace-inbox-submit (workspace connection event acknowledge &optional active)
  "Admit EVENT from CONNECTION's plugin in WORKSPACE; persist before ack.
EVENT requires a non-blank `:event-id', with optional `:thread-id'/`:facts'.
ACKNOWLEDGE is called with t only once the durable mailbox commit (or a
no-match decision) is confirmed -- never on a merely attempted one.  Always
uses CONNECTION's current durable settings -- real ingress is trusted to
have configured them, never a caller-supplied override -- so admission
authority always matches current policy, not a value a caller could pass.
A retry of the same connection + event-id is admitted at most once; an
unfinished launch revalidates the facts and reuses the reserved identity.
ACTIVE, if supplied, must remain true to resume after async filtering."
  (niwa-workspace-writer-require workspace)
  (let* ((event-id (plist-get event :event-id))
         (thread-id (plist-get event :thread-id))
         (facts (plist-get event :facts))
         (effective-settings (niwa-workspace-inbox-connection-settings workspace connection))
         (existing (niwa-workspace-inbox-find-receipt workspace connection event-id))
         (terminal (and existing (not (memq (plist-get existing :status)
                                           '(admitting filtering semantic-held waiting router-pending)))))
         (front (unless terminal (niwa-workspace-inbox--front workspace connection thread-id)))
         (done (lambda (ok) (when ok (niwa-workspace-inbox--ack-held workspace connection event-id thread-id))))
         (check (lambda () (niwa-workspace-inbox--semantic-check
                            workspace connection event existing
                            (plist-get (plist-get effective-settings :inbox) :semantic) done active))))
    (unless (and (niwa-workspace-inbox--event-key-p connection)
                 (niwa-workspace-inbox--event-key-p event-id)
                 (or (not thread-id) (niwa-workspace-inbox--event-key-p thread-id)))
      (user-error "Inbox event and thread IDs must be non-blank and at most 512 characters"))
    (when (and existing (not (equal thread-id (plist-get existing :thread-id))))
      (user-error "Inbox replay cannot move an event to a different thread"))
    (when (or (not active) (funcall active))
      (unless (equal facts (nth 2 (gethash (niwa-workspace-inbox--callback-key workspace connection event-id)
                                           niwa-workspace-inbox--held-callbacks)))
        (cl-incf niwa-agent-control-mail-admission-revision))
      (puthash (niwa-workspace-inbox--callback-key workspace connection event-id)
               (list acknowledge active facts (niwa-workspace-inbox--provider-proof effective-settings))
               niwa-workspace-inbox--held-callbacks)
      (cond
       ((and (eq 'committing (plist-get existing :status))
             (when-let* ((session (niwa-workspace-inbox--resolve-session workspace (plist-get existing :recipient-id))))
               (niwa-agent-control-pending-mail session (niwa-workspace-inbox--mail-id connection event-id))))
        (niwa-workspace-inbox--commit-mail workspace existing facts done))
       (terminal
        (niwa-workspace-inbox--settle-and-ack
         workspace existing done
         (when (plist-get existing :observers)
           (niwa-workspace-inbox--render-payload event-id facts t))))
       ((eq 'router-pending (plist-get existing :status))
        (niwa-workspace-router-resume workspace existing facts))
       ((and front (not (equal event-id (plist-get front :event-id))))
        (niwa-workspace-inbox--hold
         workspace (niwa-workspace-inbox--receipt connection event-id thread-id 'waiting facts) facts)
        (niwa-workspace-inbox--resume-held workspace front))
       (t (niwa-workspace-inbox--admit
           workspace connection event-id thread-id facts effective-settings done check
           (and (plist-get existing :recipient-id) existing)))))))

(defun niwa-workspace-inbox--unread-p (workspace receipt cold-mail &optional id)
  "Find positive unread evidence for RECEIPT in WORKSPACE.
Use ID for an observer; cache cold roots' published IDs in COLD-MAIL."
  (when-let* ((id (or id (plist-get receipt :recipient-id)))
              (mail-id (niwa-workspace-inbox--mail-id (plist-get receipt :connection)
                                                      (plist-get receipt :event-id))))
    (if-let* ((buffer (niwa-session-control-transfer-root-buffer-for-id id))
              (session (buffer-local-value 'niwa--session buffer)))
        (and (eq workspace (niwa-session-workspace session))
             (or (niwa-agent-control-session-mail-record session mail-id)
                 (niwa-agent-control-pending-mail session mail-id)))
      (let ((ids (gethash id cold-mail 'unread)))
        (when (eq ids 'unread)
          (setq ids (condition-case err
                        (niwa-session-persistence-published-unread-mail-ids workspace id)
                      (error
                       (niwa-diagnostic-warning
                        (niwa-diagnostic-scope workspace) 'niwa
                        (format "Inbox cannot inspect saved mail for %s: %s"
                                id (error-message-string err)) :warning)
                       nil)))
          (puthash id ids cold-mail))
        (member mail-id ids)))))

(defun niwa-workspace-inbox-replay (workspace &optional connection acknowledge)
  "Reconcile attempted mail in WORKSPACE, optionally for CONNECTION.
Call ACKNOWLEDGE, if given, with the event ID before offering a wake.
Unadmitted events wait for a current offer from their connector."
  (niwa-workspace-writer-require workspace)
  (let* ((cold-mail (make-hash-table :test #'equal))
         (receipts (plist-get (niwa-workspace-inbox--read workspace) :receipts)))
    (dolist (receipt receipts)
      (let ((source (plist-get receipt :connection))
            (event-id (plist-get receipt :event-id)))
        (when (and (or (null connection) (equal connection source))
                   (or (eq 'committing (plist-get receipt :status))
                       (and (eq 'committed (plist-get receipt :status))
                            (or (niwa-workspace-inbox--unread-p workspace receipt cold-mail)
                                (cl-some (lambda (entry)
                                           (niwa-workspace-inbox--unread-p workspace receipt cold-mail (car entry)))
                                         (plist-get receipt :observers))))))
          (when (eq 'unknown
                    (niwa-workspace-inbox--settle-and-ack
                     workspace receipt
                     (lambda (_ok) (when acknowledge (funcall acknowledge event-id))) nil cold-mail))
            (niwa--warn-once (niwa-diagnostic-scope workspace)
                             (list 'inbox-unknown source event-id)
                             "Connection %s: delivery of event %s is unknown; no acknowledgement or automatic retry"
                             source event-id)))))))

(provide 'niwa-workspace-inbox)
;;; niwa-workspace-inbox.el ends here
