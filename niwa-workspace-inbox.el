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
;;  - Before any receipt exists (`admitting' never written, or written with
;;    no recipient yet): nothing was durably committed, so a resubmission of
;;    the same event-id (the plugin's own retry, carrying facts again) simply
;;    retries admission.  A bare host restart cannot fabricate the lost facts
;;    and must not guess; it leaves such an event for the plugin's retry.
;;    shortcut: a crash can leave an unwoken task directory; revisit if
;;    session creation and the intake receipt can commit together.
;;  - After a recipient is known (`committing'): the receipt already names
;;    the recipient, so replay never re-runs the launch primitive.  It only
;;    asks whether that session's mailbox or transcript already holds the
;;    mail; a lost acknowledgement without that evidence stays `committing'
;;    (exposed, not resent) until the plugin's own retry or a later replay
;;    finds the evidence.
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

;; `niwa-pending-inputs'
(declare-function niwa-pending-inputs-offer-root-event "niwa-pending-inputs"
                  (session &optional data-buffer))

;; `niwa-presets'
(declare-function niwa-preset-add-session-tool "niwa-presets" (name))

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts-sessions-dir "niwa-session-artifacts"
                  (workspace))

;; `niwa-session-control-transfer'
(declare-function niwa-session-control-transfer-root-buffer-for-id
                  "niwa-session-control-transfer" (session-id))

;; `niwa-session-persistence'
(declare-function niwa-session-persistence-resume-id "niwa-session-persistence"
                  (workspace session-id))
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
  (niwa--write-private-data-file (niwa-workspace-inbox--file workspace) store)
  store)

;;; Receipts: compact, keyed (connection . event-id), no event body

(defun niwa-workspace-inbox-find-receipt (workspace connection event-id)
  "Return the receipt for CONNECTION + EVENT-ID in WORKSPACE, or nil."
  (cl-find-if (lambda (r) (and (equal (plist-get r :connection) connection)
                               (equal (plist-get r :event-id) event-id)))
              (plist-get (niwa-workspace-inbox--read workspace) :receipts)))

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

(defun niwa-workspace-inbox--write-receipt (workspace receipt)
  "Replace or append RECEIPT (by connection + event-id) in WORKSPACE."
  (let* ((store (or (niwa-workspace-inbox--read workspace) '(:receipts nil :routing nil)))
         (old (cl-remove-if (lambda (r) (and (equal (plist-get r :connection)
                                                     (plist-get receipt :connection))
                                              (equal (plist-get r :event-id)
                                                     (plist-get receipt :event-id))))
                            (plist-get store :receipts))))
    (niwa-workspace-inbox--write
     workspace (plist-put (copy-sequence store) :receipts (cons receipt old)))))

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

(defun niwa-workspace-inbox--bind (workspace connection thread-id session-id &optional rule-name)
  "Bind SESSION-ID as responsible for CONNECTION + THREAD-ID in WORKSPACE.
Bump its generation.  RULE-NAME, when given, is the start rule that admitted
this thread -- the Outbox's authority anchor, re-checked by name against
current settings at stage and delivery time rather than cached here."
  (let* ((store (or (niwa-workspace-inbox--read workspace) '(:receipts nil :routing nil)))
         (generation (1+ (niwa-workspace-inbox-binding-generation workspace connection thread-id)))
         (kept (cl-remove-if
                (lambda (r) (and (equal (plist-get r :connection) connection)
                                 (equal (plist-get r :thread-id) thread-id)))
                (plist-get store :routing)))
         (route (list :connection connection :thread-id thread-id :session-id session-id
                      :generation generation :released nil :rule rule-name
                      :last-activity (float-time))))
    (niwa-workspace-inbox--write
     workspace (plist-put (copy-sequence store) :routing (cons route kept)))
    generation))

(defun niwa-workspace-inbox--touch-route (workspace connection thread-id generation)
  "Record now as CONNECTION + THREAD-ID's last activity in WORKSPACE.
Called on every local ingress that actually uses an existing binding (a
routed follow-up).  Only refresh the unreleased GENERATION that accepted it."
  (let* ((store (or (niwa-workspace-inbox--read workspace) '(:receipts nil :routing nil)))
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

(defun niwa-workspace-inbox-effective-permission (workspace connection thread-id)
  "Return CONNECTION + THREAD-ID's current effective reply permission.
Combines the connection's current ceiling with the thread's original start
rule's current override, both read fresh from WORKSPACE's current settings
-- never a value cached at admission or stage time, per the Outbox's
immediate-recheck contract.  The connection ceiling always wins when it is
`draft-only'.  A rule that no longer exists in current settings (deleted or
renamed since admission) fails closed to `draft-only', because the original
authority can no longer be confirmed.  Fails closed to `draft-only' with no
settings at all, or for a thread bound without any rule (direct follow-up
routing), where only the ceiling applies.  Also fails closed when either the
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
     ((and record (plist-get record :released)) 'draft-only)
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
Stops new follow-ups from reaching the formerly responsible session; a later
rule match binds a fresh generation.  Never drops pending mail or reports."
  (let* ((store (or (niwa-workspace-inbox--read workspace) '(:receipts nil :routing nil)))
         (routes (mapcar (lambda (r)
                           (if (and (equal (plist-get r :connection) connection)
                                    (equal (plist-get r :thread-id) thread-id)
                                    (not (plist-get r :released)))
                               (plist-put (copy-sequence r) :released t)
                             r))
                         (plist-get store :routing))))
    (niwa-workspace-inbox--write
     workspace (plist-put (copy-sequence store) :routing routes))))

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

(defun niwa-workspace-inbox-disclosure-accepted-p (workspace connection)
  "Return non-nil when CONNECTION's disclosure was accepted in WORKSPACE.
Only `niwa-workspace-inbox-accept-pending-settings' or
`niwa-workspace-inbox-accept-disclosure' sets this; writing settings never does."
  (plist-get (cl-find connection (niwa-workspace-inbox--settings-read-all workspace)
                      :key (lambda (e) (plist-get e :connection)) :test #'equal)
             :accepted))

;;;###autoload
(defun niwa-workspace-inbox-accept-disclosure (workspace connection)
  "Record that the owner accepted the disclosure for CONNECTION in WORKSPACE.
For settings the owner wrote directly rather than through a pending update.
Interactively, show the caveat and ask for confirmation."
  (interactive
   (let* ((workspace (niwa-workspace-current))
          (connection (completing-read
                       "Accept the disclosure for connection: "
                       (mapcar (lambda (e) (plist-get e :connection))
                               (niwa-workspace-inbox--settings-read-all workspace))
                       nil t)))
     (unless (y-or-n-p (format "%s Accept for %s? " niwa-workspace-inbox-disclosure connection))
       (user-error "Disclosure not accepted"))
     (list workspace connection)))
  (let* ((all (niwa-workspace-inbox--settings-read-all workspace))
         (entry (or (cl-find connection all :key (lambda (e) (plist-get e :connection))
                             :test #'equal)
                    (error "Connection %s has no settings to accept" connection))))
    (niwa-workspace-inbox--settings-write-all
     workspace (cons (plist-put (copy-sequence entry) :accepted t)
                     (remq entry all)))))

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

(defun niwa-workspace-inbox--settings-entry (connection existing active pending
                                                        overrides accepted)
  "Return CONNECTION's settings entry; EXISTING is the entry it replaces.
ACTIVE is what governs now, PENDING an update awaiting acceptance, OVERRIDES
the retained owner overrides and ACCEPTED whether the owner accepted the
disclosure.  The epoch advances when ACTIVE narrows what EXISTING granted."
  (append (list :connection connection :settings active)
          (and pending (list :pending pending))
          (and overrides (list :overrides overrides))
          (list :epoch (+ (or (plist-get existing :epoch) 0)
                          (if (niwa-workspace-inbox--settings-narrowing-p
                               (plist-get existing :settings) active)
                              1 0))
                :accepted accepted)))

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
                 (and widening settings) overrides (plist-get existing :accepted))))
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
              connection existing pending nil overrides t)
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
        (setq matched (cond ((eq expected t) actual)
                            ((eq (car-safe expected) :any) (member actual (cdr expected)))
                            (t (equal expected actual))))))
    matched))

(defun niwa-workspace-inbox--first-matching-rule (settings facts)
  "Return the first enabled start rule in SETTINGS matching FACTS, or nil."
  (cl-find-if (lambda (rule) (niwa-workspace-inbox-eval-rule rule facts))
              (plist-get (plist-get settings :inbox) :start_rules)))

(defun niwa-workspace-inbox--admission-proof (settings rule-name follow-up)
  "Fingerprint the SETTINGS matchers that admitted RULE-NAME and FOLLOW-UP.
The original facts are not kept.  A changed matcher requires fresh input,
not an attempt to reconstruct facts from the rendered body or author."
  (when-let* ((inbox (plist-get settings :inbox))
              (rules (plist-get inbox :start_rules))
              (rule (niwa-workspace-inbox--rule-by-name settings rule-name))
              ((= 1 (cl-count rule-name rules :test #'equal :key (lambda (item) (plist-get item :name))))))
    (let* ((matchers (if follow-up
                         (list (plist-get rule :when) (plist-get inbox :follow_up_when))
                       (cl-loop for candidate in rules
                                collect (list (plist-get candidate :name) (plist-get candidate :when))
                                until (eq candidate rule))))
           (print-length nil) (print-level nil) (print-circle nil)
           (print-quoted nil) (print-escape-newlines t) (print-escape-control-characters t))
      (list rule-name follow-up
            (secure-hash 'sha256 (prin1-to-string (cons (plist-get inbox :close_when) matchers)))))))

;;; Resolving a recipient: live, resumed, confirmed-deleted, or inaccessible

(defun niwa-workspace-inbox-session-status (workspace session-id)
  "Return the true state of SESSION-ID in WORKSPACE.
One of (`:live' BUFFER), (`:resumed' BUFFER), `:deleted', or `:inaccessible'.
`:deleted' requires an actual listing of the sessions directory that
succeeds and omits SESSION-ID -- a bare stat failure on the session's own
path is not enough, because an inaccessible parent (an unmounted remote, a
permission problem) looks the same as absence.  Any catalog-listing failure,
any restore signal on a directory that is confirmed present, or an unreadable
session struct, is `:inaccessible': unknown, never a license to replace it."
  (or (when-let* ((buffer (niwa-session-control-transfer-root-buffer-for-id session-id))
                  ((buffer-live-p buffer)))
        (list :live buffer))
      (condition-case nil
          (let* ((sessions-dir (niwa-session-artifacts-sessions-dir workspace))
                 ;; A workspace that never saved a session has no sessions
                 ;; directory yet; creating the empty directory here (we own
                 ;; this workspace) lets a real listing confirm absence
                 ;; instead of mistaking "never created" for "inaccessible".
                 (_ (unless (file-directory-p sessions-dir)
                      (make-directory sessions-dir t)))
                 (present (member session-id (directory-files sessions-dir nil nil t))))
            (if (not present)
                '(:deleted)
              (condition-case nil
                  (if-let* ((buffer (niwa-session-persistence-resume-id workspace session-id)))
                      (list :resumed buffer)
                    '(:inaccessible))
                (error '(:inaccessible)))))
        (error '(:inaccessible)))))

(defun niwa-workspace-inbox--resolve-session (workspace session-id)
  "Return the live `niwa-session' struct for SESSION-ID in WORKSPACE, or nil.
Nil covers both `:deleted' and `:inaccessible'; callers that must tell them
apart use `niwa-workspace-inbox-session-status' directly."
  (pcase (niwa-workspace-inbox-session-status workspace session-id)
    (`(,(or :live :resumed) ,buffer)
     (buffer-local-value 'niwa--session buffer))))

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

(defun niwa-workspace-inbox--start (workspace connection)
  "Launch a task in WORKSPACE for CONNECTION using approved defaults."
  (require 'niwa-session-persistence)
  (cdr (niwa-coordination-launch-task
        workspace (niwa-workspace-inbox--task-name connection) nil)))

(defun niwa-workspace-inbox--task-name (connection)
  "Return a display name for a new CONNECTION task."
  ;; Launch reuses buffers of the same name; do not use source event IDs.
  (format "Inbox %.20s/%s" connection
          (substring (md5 (format "%s:%s:%s" (emacs-pid) (current-time) (random)))
                     0 8)))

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

(defun niwa-workspace-inbox--admission-current-p (workspace receipt)
  "Return non-nil if WORKSPACE still proves RECEIPT's Inbox admission."
  (condition-case nil
      (pcase-let* ((`(,rule-name ,follow-up ,digest) (plist-get receipt :admission))
                   (connection (plist-get receipt :connection))
                   (thread-id (plist-get receipt :thread-id))
                   (generation (plist-get receipt :generation))
                   (settings (niwa-workspace-inbox-connection-settings workspace connection))
                   (binding (niwa-workspace-inbox-thread-binding workspace connection thread-id)))
        (and (stringp digest)
             (equal (plist-get receipt :admission)
                    (niwa-workspace-inbox--admission-proof settings rule-name follow-up))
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
        (when (and (eq 'REQUEST (plist-get message :type))
                   (equal "/root" (plist-get message :recipient))
                   (stringp recipient-id)
                   (stringp connection) (stringp event-id)
                   (equal (plist-get message :sender) (concat "/inbox/" connection))
                   (equal (plist-get message :id) (niwa-workspace-inbox--mail-id connection event-id)))
          (let ((receipt (niwa-workspace-inbox-find-receipt
                          (niwa-session-workspace session) connection event-id)))
            (and (eq 'committed (plist-get receipt :status))
                 (equal (plist-get receipt :recipient-id) recipient-id)
                 receipt))))
    (error nil)))

(defun niwa-workspace-inbox--root-mail-p (context message)
  "Return non-nil if MESSAGE claims an Inbox sender in root CONTEXT."
  (let ((sender (plist-get message :sender)))
    (and (niwa-session-p context) (stringp sender)
         (string-prefix-p "/inbox/" sender))))

(defun niwa-workspace-inbox--recheck-wake (session message)
  "Hold MESSAGE's wake if SESSION can no longer verify its Inbox admission."
  (when (niwa-workspace-inbox--root-mail-p session message)
    (let ((workspace (niwa-session-workspace session))
          (receipt (niwa-workspace-inbox--dispatch-receipt session message)))
      (unless (and receipt (niwa-workspace-inbox--admission-current-p workspace receipt))
        (niwa-workspace-inbox--hold-dispatch workspace message)))))

(defun niwa-workspace-inbox--claim-dispatch (context message)
  "Gate inbox-owned MESSAGE's first dispatch attempt in CONTEXT.
Return non-nil to exclude an unverifiable or previously attempted message.
Mark before engine uptake because a rendered receipt may not survive a crash."
  (when (niwa-workspace-inbox--root-mail-p context message)
    (let ((workspace (niwa-session-workspace context))
          (receipt (niwa-workspace-inbox--dispatch-receipt context message)))
      (cond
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
        nil)))))

(setq niwa-agent-control-recheck-wake-function #'niwa-workspace-inbox--recheck-wake
      niwa-tools-mailbox-claim-function #'niwa-workspace-inbox--claim-dispatch)

(defun niwa-workspace-inbox--reoffer (workspace connection event-id recipient-id mail-id)
  "Offer acknowledged MAIL-ID to RECIPIENT-ID in WORKSPACE if still unread.
For CONNECTION's EVENT-ID, retire an earlier attempt only when its root
is idle.  Mark unattempted mail even while busy, for the next idle turn."
  (when-let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection event-id))
              (session (niwa-workspace-inbox--resolve-session workspace recipient-id))
              (record (niwa-agent-control-session-mail-record session mail-id)))
    (cond
     ((plist-get receipt :attempted)
      (unless (niwa-turn-busy-p (niwa-session-root-buffer session))
        (niwa-workspace-inbox--retire-interrupted workspace session connection event-id record)))
     ((niwa-workspace-inbox--admission-current-p workspace receipt)
      (niwa-agent-control-mark-wake session mail-id)
      (niwa-pending-inputs-offer-root-event session))
     (t (niwa-workspace-inbox--hold-dispatch workspace record)))))

(defconst niwa-workspace-inbox--payload-max-length 4000
  "Maximum rendered length of an Inbox event's mailbox payload text.")

(defun niwa-workspace-inbox--render-payload (event-id facts)
  "Render EVENT-ID and FACTS as a bounded authored/body mailbox payload.
The mailbox record's `:payload' must be a string; FACTS is the plugin's own
arbitrary event plist.  This rendered text is the only copy of FACTS this
module keeps in the recipient's mailbox -- never a second event-body store.
Unrecognized keys in FACTS are not rendered; this produces a prompt, not a
transport for arbitrary structured data.  EVENT-ID is exposed verbatim as
the StageReply tool's `event_ref' -- the only way the model can learn which
id to reply to -- and no other source field accompanies it."
  (let* ((author (plist-get facts :author))
         (body (or (plist-get facts :body) ""))
         (text (format "[event_ref: %s] %s" event-id
                      (if (and (stringp author) (not (string-empty-p author)))
                          (format "%s: %s" author body)
                        (format "%s" body)))))
    (if (> (length text) niwa-workspace-inbox--payload-max-length)
        (concat (substring text 0 niwa-workspace-inbox--payload-max-length) "...")
      text)))

(defun niwa-workspace-inbox--commit-mail (workspace receipt facts acknowledge)
  "Commit FACTS to the recipient anchored by RECEIPT in WORKSPACE.
Call ACKNOWLEDGE only after durable commit and before offering the wake."
  (when-let* ((connection (plist-get receipt :connection))
              (event-id (plist-get receipt :event-id))
              (recipient-id (plist-get receipt :recipient-id))
              (session (niwa-workspace-inbox--resolve-session workspace recipient-id))
              (mail-id (niwa-workspace-inbox--mail-id connection event-id)))
    (when (plist-get receipt :thread-id) (niwa-workspace-inbox--grant-stage-reply recipient-id))
    (niwa-agent-control-enqueue-session-mail
     session
     (list :type 'REQUEST :id mail-id
           :sender (format "/inbox/%s" connection) :recipient "/root"
           :held t
           :payload (niwa-workspace-inbox--render-payload event-id facts) :timestamp (current-time)
           :meta (list :connection connection :event-id event-id))
     (lambda (success _error)
       (when success
         (niwa-workspace-inbox--write-receipt
          workspace (plist-put (copy-sequence receipt) :status 'committed))
         (funcall acknowledge t)
         (niwa-workspace-inbox--reoffer workspace connection event-id recipient-id mail-id))))))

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
       (if (and session (niwa-coordination-mail-seen-p
                         (niwa-session-root-buffer session) mail-id))
           'committed
         'unknown)))
    (status status)))

(defun niwa-workspace-inbox--settle-and-ack (workspace receipt acknowledge)
  "Settle RECEIPT in WORKSPACE and return its status.
Call ACKNOWLEDGE only on positive evidence, before reoffering unread mail."
  (let ((status (niwa-workspace-inbox--settle workspace receipt)))
    (pcase status
      ('committed
       (unless (eq 'committed (plist-get receipt :status))
         (niwa-workspace-inbox--write-receipt
          workspace (plist-put (copy-sequence receipt) :status 'committed)))
       (funcall acknowledge t)
       (niwa-workspace-inbox--reoffer
        workspace (plist-get receipt :connection) (plist-get receipt :event-id)
        (plist-get receipt :recipient-id)
        (niwa-workspace-inbox--mail-id (plist-get receipt :connection)
                                      (plist-get receipt :event-id))))
      ((or 'no-match 'duplicate 'closed) (funcall acknowledge t)))
    status))

(defun niwa-workspace-inbox--dispatch (workspace connection event-id thread-id facts acknowledge
                                       task-id admission)
  "Bind CONNECTION + THREAD-ID to TASK-ID under ADMISSION in WORKSPACE.
Then commit EVENT-ID's FACTS to TASK-ID's mailbox and call ACKNOWLEDGE
once that commit settles; THREAD-ID may be nil.
Shared by a fresh launch and a reuse of a retained live/resumable root: the
caller already decided TASK-ID; this only anchors the receipt and routing.
Marks the receipt `admitting' first, with no recipient yet, so a crash
before the bind/commit below leaves nothing durably committed and a
resubmission re-enters `niwa-workspace-inbox--admit' safely instead of
retargeting anything already anchored."
  (niwa-workspace-inbox--write-receipt
   workspace (list :connection connection :event-id event-id :thread-id thread-id
                   :recipient-id nil :status 'admitting))
  (let* ((generation (and thread-id (niwa-workspace-inbox--bind workspace connection thread-id
                                                              task-id (car admission))))
         (receipt (list :connection connection :event-id event-id :thread-id thread-id
                        :recipient-id task-id :status 'committing :generation generation
                        :admission admission)))
    (niwa-workspace-inbox--write-receipt workspace receipt)
    (niwa-workspace-inbox--commit-mail workspace receipt facts acknowledge)))

;;; Source close: stop following, durably, with no turn or launch

(defun niwa-workspace-inbox--close-match-p (settings facts)
  "Return non-nil when FACTS match SETTINGS' enabled source-close rule.
SETTINGS' `:inbox' `:close_when' is a matcher in the same shape as a start
rule's `:when', evaluated by the same `niwa-workspace-inbox-eval-rule'.
Absent `:close_when' disables this entirely -- the default, matching
every connection's settings before this field existed."
  (when-let* ((matcher (plist-get (plist-get settings :inbox) :close_when)))
    (niwa-workspace-inbox-eval-rule (list :when matcher) facts)))

(defun niwa-workspace-inbox--close (workspace connection event-id thread-id)
  "Record EVENT-ID as a terminal source-close for CONNECTION in WORKSPACE.
Releases THREAD-ID's current binding, when one exists, in the very same
store read/write that adds the new `closed' receipt: a crash can never
see one without the other.  THREAD-ID may be nil, already released, or
never bound at all -- then nothing releases, only the receipt is added.
Starts nothing, sends no mail, and leaves every other receipt and
already admitted mail on this thread untouched."
  (let* ((store (or (niwa-workspace-inbox--read workspace) '(:receipts nil :routing nil)))
         (routes (if thread-id
                    (mapcar (lambda (r)
                              (if (and (equal (plist-get r :connection) connection)
                                       (equal (plist-get r :thread-id) thread-id)
                                       (not (plist-get r :released)))
                                  (plist-put (copy-sequence r) :released t)
                                r))
                            (plist-get store :routing))
                  (plist-get store :routing)))
         (receipts (cons (list :connection connection :event-id event-id :thread-id thread-id
                               :recipient-id nil :status 'closed)
                        (plist-get store :receipts))))
    (niwa-workspace-inbox--write
     workspace (plist-put (plist-put (copy-sequence store) :routing routes) :receipts receipts))))

(defun niwa-workspace-inbox--follow-up-p (settings facts)
  "Return non-nil when FACTS may follow a bound thread under SETTINGS.
SETTINGS' optional `:inbox' `:follow_up_when' is a matcher like a start rule's
`:when'.  Absent, every event on a bound thread follows."
  (let ((matcher (plist-get (plist-get settings :inbox) :follow_up_when)))
    (or (null matcher) (niwa-workspace-inbox-eval-rule (list :when matcher) facts))))

(defun niwa-workspace-inbox--admit (workspace connection event-id thread-id facts settings
                                    acknowledge)
  "Admit EVENT-ID and FACTS for CONNECTION in WORKSPACE, then ACKNOWLEDGE.
A close rule in SETTINGS takes precedence and releases THREAD-ID without
launching work.  A bound thread bypasses start rules unless inactive or its
recipient is confirmed deleted.  A rematch reuses a retained root with a
fresh generation; an inaccessible root leaves the event retryable."
  (if (niwa-workspace-inbox--close-match-p settings facts)
      (progn
        (niwa-workspace-inbox--close workspace connection event-id thread-id)
        (funcall acknowledge t))
    (let* ((binding (niwa-workspace-inbox-thread-binding workspace connection thread-id))
           (current (plist-get binding :session-id)))
      (when (and current
                (or (niwa-workspace-inbox--inactive-p binding settings)
                    (eq :deleted (car (niwa-workspace-inbox-session-status workspace current)))))
        (niwa-workspace-inbox-release workspace connection thread-id)))
    (if-let* ((binding (niwa-workspace-inbox-thread-binding workspace connection thread-id))
              (bound (plist-get binding :session-id)))
        (when (memq (car (niwa-workspace-inbox-session-status workspace bound)) '(:live :resumed))
          (if (not (niwa-workspace-inbox--follow-up-p settings facts))
              ;; Rejected under a real current binding: a durable no-match, so
              ;; neither a replay nor a later release can start work from it.
              (progn
                (niwa-workspace-inbox--write-receipt
                 workspace (list :connection connection :event-id event-id :thread-id thread-id
                                 :recipient-id nil :status 'no-match))
                (funcall acknowledge t))
            (let* ((generation (plist-get binding :generation))
                   (receipt (list :connection connection :event-id event-id :thread-id thread-id
                                  :recipient-id bound :status 'committing
                                  :generation generation
                                  :admission (niwa-workspace-inbox--admission-proof
                                              settings (plist-get binding :rule) t))))
              (niwa-workspace-inbox--touch-route workspace connection thread-id generation)
              (niwa-workspace-inbox--write-receipt workspace receipt)
              (niwa-workspace-inbox--commit-mail workspace receipt facts acknowledge))))
      (if-let* ((rule (and settings (niwa-workspace-inbox--first-matching-rule settings facts))))
          (let* ((admission (niwa-workspace-inbox--admission-proof settings (plist-get rule :name) nil))
                 (released (and thread-id (niwa-workspace-inbox--thread-record
                                           workspace connection thread-id)))
                 (retained-id (and released (plist-get released :released)
                                   (plist-get released :session-id)))
                 (retained-status (and retained-id
                                       (car (niwa-workspace-inbox-session-status
                                             workspace retained-id)))))
            (cond
             ((memq retained-status '(:live :resumed))
              (niwa-workspace-inbox--dispatch workspace connection event-id thread-id facts
                                              acknowledge retained-id admission))
             ((eq retained-status :inaccessible) nil)
             (t (niwa-workspace-inbox--dispatch
                 workspace connection event-id thread-id facts acknowledge
                 (niwa-workspace-inbox--start workspace connection)
                 admission))))
        (niwa-workspace-inbox--write-receipt
         workspace (list :connection connection :event-id event-id :thread-id thread-id
                         :recipient-id nil :status 'no-match))
        (funcall acknowledge t)))))

;;; Public submit/replay API

(defun niwa-workspace-inbox-submit (workspace connection event acknowledge)
  "Admit EVENT from CONNECTION's plugin in WORKSPACE; persist before ack.
EVENT is a plist with `:event-id' and optional `:thread-id'/`:facts'.
ACKNOWLEDGE is called with t only once the durable mailbox commit (or a
no-match decision) is confirmed -- never on a merely attempted one.  Always
uses CONNECTION's current durable settings -- real ingress is trusted to
have configured them, never a caller-supplied override -- so admission
authority always matches current policy, not a value a caller could pass.
A retry of the same connection + event-id is admitted at most once; a
retry that still finds no recipient durably committed safely re-admits
using the resubmitted facts."
  (let* ((event-id (plist-get event :event-id))
         (thread-id (plist-get event :thread-id))
         (facts (plist-get event :facts))
         (effective-settings (niwa-workspace-inbox-connection-settings workspace connection))
         (existing (niwa-workspace-inbox-find-receipt workspace connection event-id)))
    (if (and existing (not (eq 'admitting (plist-get existing :status))))
        (niwa-workspace-inbox--settle-and-ack workspace existing acknowledge)
      (niwa-workspace-inbox--admit workspace connection event-id thread-id facts
                                   effective-settings acknowledge))))

(defun niwa-workspace-inbox--unread-p (workspace receipt cold-mail)
  "Find positive unread evidence for RECEIPT in WORKSPACE.
Cache each cold recipient's published mail IDs in COLD-MAIL."
  (when-let* ((id (plist-get receipt :recipient-id))
              (mail-id (niwa-workspace-inbox--mail-id (plist-get receipt :connection)
                                                      (plist-get receipt :event-id))))
    (if-let* ((buffer (niwa-session-control-transfer-root-buffer-for-id id))
              (session (buffer-local-value 'niwa--session buffer)))
        (and (eq workspace (niwa-session-workspace session))
             (niwa-agent-control-session-mail-record session mail-id))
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
  "Recover unsettled or unread mail in WORKSPACE, optionally for CONNECTION.
Call ACKNOWLEDGE, if given, with the event ID before offering a wake."
  (let ((cold-mail (make-hash-table :test #'equal)))
    (dolist (receipt (plist-get (niwa-workspace-inbox--read workspace) :receipts))
      (let ((source (plist-get receipt :connection))
            (event-id (plist-get receipt :event-id)))
        (when (and (or (null connection) (equal connection source))
                   (or (eq 'committing (plist-get receipt :status))
                       (and (eq 'committed (plist-get receipt :status))
                            (niwa-workspace-inbox--unread-p workspace receipt cold-mail))))
          (when (eq 'unknown
                    (niwa-workspace-inbox--settle-and-ack
                     workspace receipt
                     (lambda (_ok) (when acknowledge (funcall acknowledge event-id)))))
            (niwa--warn-once (niwa-diagnostic-scope workspace)
                             (list 'inbox-unknown source event-id)
                             "Connection %s: delivery of event %s is unknown; no acknowledgement or automatic retry"
                             source event-id)))))))

(provide 'niwa-workspace-inbox)
;;; niwa-workspace-inbox.el ends here
