;;; test-niwa-workspace-inbox.el --- Workspace Inbox behavioral tests -*- lexical-binding: t -*-

;;; Commentary:
;; Admission, dedup, routing, replay-settlement, resume-status distinction,
;; release and settings widening, plus one real engine-seam kill (A7-style)
;; proving the Inbox never re-dispatches or re-acks once a recipient's
;; mailbox commit is durable, however the subsequent turn's engine fares.

;;; Code:

(require 'niwa-workspace-inbox)
(require 'niwa-connector)
(require 'niwa-coordination)
(require 'niwa-session-artifacts)
(require 'niwa-claude-code-context)
(require 'niwa-agent-control)
(require 'niwa-pending-inputs)
(require 'niwa-tools)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'cl-lib)

(defun niwa-inbox-test--mailbox-record (session mail-id)
  "Return the mailbox record keyed by MAIL-ID in SESSION's root queue."
  (cl-find mail-id (niwa-agent-control--mailbox-queue session "/root")
           :key (lambda (r) (plist-get r :id)) :test #'equal))

(defun niwa-inbox-test--await-receipt (workspace connection event-id status)
  "Wait until EVENT-ID's receipt for CONNECTION in WORKSPACE reaches STATUS."
  (niwa-test--await 5 (format "Receipt for %s never reached %s" event-id status)
    (eq status (plist-get (niwa-workspace-inbox-find-receipt workspace connection event-id)
                          :status))))

;; Captured before any test installs its fake transport, so the real-kill
;; test can temporarily restore genuine curl dispatch inside that stub's
;; dynamic extent (`niwa-coordination-test--with-workspace' cuts gptel off
;; at `gptel-curl-get-response' for every other test in this file).
(defvar niwa-inbox-test--real-gptel-curl-get-response
  (symbol-function 'gptel-curl-get-response))

;;; Receive and persist

(niwa-deftest niwa-workspace-inbox-submit/dispatches-via-real-launch-primitive ()
  (niwa-inbox-test--with-workspace
    (niwa-recording-test--offer
     (niwa-recording-test--start workspace connection)
     '(:event-id "ev-01" :thread-id "th-01" :facts (:author "alice" :body "Fix this")))
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-01"))
           (task-id (plist-get receipt :recipient-id)))
      (should (eq 'committed (plist-get receipt :status)))
      (should task-id)
      (should (eq :live (car (niwa-workspace-inbox-session-status workspace task-id))))
      (should (equal task-id (niwa-workspace-inbox-route workspace connection "th-01"))))))

(niwa-deftest niwa-workspace-inbox-submit/same-truncated-event-id-across-connections-stays-independent
  (:doc "Two different connections admitting event ids that share the same
first characters must never collide into one task: the launch primitive
gets-or-creates its chat buffer by exact display-name string, so a naive
name built only from a truncated event-id can silently reuse an unrelated
connection's session, co-mingling two sources' prompts into one buffer.
The task's own display name must disambiguate by connection and a fresh
random component, never by event-id alone.")
  (niwa-inbox-test--with-workspace
    (let ((other-connection "other-connection"))
      (niwa-workspace-inbox-write-settings
       workspace other-connection
       (niwa-recording-test--settings
        other-connection 'allow
        (list (list :name "alice-rule" :when '(:author "alice") :reply_permission 'inherit))))
      (niwa-recording-test--offer
       (niwa-recording-test--start workspace connection)
       '(:event-id "ev-same-prefix-a" :thread-id "th-collide-a" :facts (:author "alice")))
      (niwa-recording-test--offer
       (niwa-recording-test--start workspace other-connection)
       '(:event-id "ev-same-prefix-b" :thread-id "th-collide-b" :facts (:author "alice")))
      (niwa-test--await 5 "Both independent turns must run in this fixture" (= 2 (length payloads)))
      (let ((task-a (niwa-workspace-inbox-route workspace connection "th-collide-a"))
            (task-b (niwa-workspace-inbox-route workspace other-connection "th-collide-b")))
        (should task-a)
        (should task-b)
        (should-not (equal task-a task-b))
        ;; Genuinely two independent live buffers, not the same buffer
        ;; answering to two names.
        (should-not (eq (cadr (niwa-workspace-inbox-session-status workspace task-a))
                        (cadr (niwa-workspace-inbox-session-status workspace task-b))))))))

(niwa-deftest niwa-workspace-inbox-submit/dispatched-task-has-stage-reply-active ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-tool" :thread-id "th-tool" :facts (:author "alice" :body "Fix this"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-tool" 'committed)
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-tool"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      (with-current-buffer buffer
        ;; Eagerly active, not merely discoverable: an Inbox-dispatched task
        ;; must not need ToolSearch to find its own reply tool.
        (should (cl-some (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                         gptel-tools))))))

(niwa-deftest niwa-workspace-inbox-submit/deduplicates-same-event-id ()
  (niwa-inbox-test--with-workspace
    (let ((instance (niwa-recording-test--start workspace connection))
          (event '(:event-id "ev-dup" :thread-id "th-dup" :facts (:author "alice"))))
      (niwa-recording-test--offer instance event)
      (let ((before (plist-get (niwa-workspace-inbox--read workspace) :receipts)))
        (niwa-recording-test--offer instance event)
        (should (equal '("ev-dup" "ev-dup") (niwa-recording-test--received instance)))
        (should (= (length before) (length (plist-get (niwa-workspace-inbox--read workspace) :receipts))))))))

;;; Source-close rule: unconditional precedence, no turn/launch

(defun niwa-inbox-test--write-close-settings (workspace connection &optional with-rule)
  "Give CONNECTION a `:close_when' matching `:kind \"deleted\"' in WORKSPACE.
WITH-RULE, when non-nil, also keeps an `alice-rule' start rule active so a
close fact's precedence over a simultaneously-matching start rule can be
exercised."
  (niwa-workspace-inbox-write-settings
   workspace connection
   (list :connection connection
        :outbox (list :reply_permission 'allow)
        :inbox (list :start_rules
                     (if with-rule
                         (list (list :name "alice-rule" :when '(:author "alice")
                                    :reply_permission 'inherit))
                       nil)
                     :close_when (list :kind "deleted")))))

(niwa-deftest niwa-workspace-inbox-submit/close-rule-releases-bound-thread-without-launch
  (:doc "A recognized close fact on an already-bound thread acks a
terminal `closed' receipt, releases the binding, and launches nothing --
no `committing'/`committed' receipt, no recipient.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-open" :thread-id "th-close" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-open" 'committed)
    (should (niwa-workspace-inbox-route workspace connection "th-close"))
    (niwa-inbox-test--write-close-settings workspace connection t)
    (let (acked)
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-close" :thread-id "th-close" :facts (:kind "deleted"))
       (lambda (ok) (setq acked ok)))
      (should (eq t acked))
      (let ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-close")))
        (should (eq 'closed (plist-get receipt :status)))
        (should-not (plist-get receipt :recipient-id)))
      (should-not (niwa-workspace-inbox-route workspace connection "th-close")))))

(niwa-deftest niwa-workspace-inbox-submit/close-rule-precedes-unbound-matching-start-rule
  (:doc "A close fact that would ALSO match an active start rule, on a
thread never bound at all, still closes: the close rule's precedence is
unconditional, not merely a property of an already-bound thread.")
  (niwa-inbox-test--with-workspace
    (niwa-inbox-test--write-close-settings workspace connection t)
    (let (acked)
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-close-fresh" :thread-id "th-never-bound"
         :facts (:author "alice" :kind "deleted"))
       (lambda (ok) (setq acked ok)))
      (should (eq t acked))
      (should (eq 'closed (plist-get (niwa-workspace-inbox-find-receipt
                                      workspace connection "ev-close-fresh")
                                     :status)))
      (should-not (niwa-workspace-inbox-route workspace connection "th-never-bound")))))

(niwa-deftest niwa-workspace-inbox-submit/close-rule-resubmit-is-deduplicated
  (:doc "Resubmitting the exact same close event-id acks true again without
adding a second receipt or re-releasing anything.")
  (niwa-inbox-test--with-workspace
    (niwa-inbox-test--write-close-settings workspace connection nil)
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-close-dup" :thread-id "th-close-dup" :facts (:kind "deleted"))
     #'ignore)
    (let ((before (length (plist-get (niwa-workspace-inbox--read workspace) :receipts)))
          (acked nil))
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-close-dup" :thread-id "th-close-dup" :facts (:kind "deleted"))
       (lambda (ok) (setq acked ok)))
      (should (eq t acked))
      (should (= before (length (plist-get (niwa-workspace-inbox--read workspace) :receipts)))))))

(niwa-deftest niwa-workspace-inbox-submit/old-close-receipt-never-reaches-a-fresh-rematch
  (:doc "A thread closed once can still be rematched fresh later by a new
event-id against a start rule, as an ordinary new binding; the old
`closed' receipt is inert (never `committing'), so a later
`niwa-workspace-inbox-replay' pass cannot touch it, close the fresh
binding, or otherwise affect the new session.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-first" :thread-id "th-reopen" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-first" 'committed)
    (niwa-inbox-test--write-close-settings workspace connection t)
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-close-mid" :thread-id "th-reopen" :facts (:kind "deleted"))
     #'ignore)
    (should-not (niwa-workspace-inbox-route workspace connection "th-reopen"))
    ;; A fresh event on the SAME thread-id, matching the start rule again,
    ;; rebinds as an ordinary new binding -- not reopening anything closed.
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-reopen" :thread-id "th-reopen" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-reopen" 'committed)
    (should (niwa-workspace-inbox-route workspace connection "th-reopen"))
    (let ((bound-before (niwa-workspace-inbox-route workspace connection "th-reopen")))
      (niwa-workspace-inbox-replay workspace)
      ;; Replay only settles `committing' receipts; the old `closed' one and
      ;; the fresh rematch are both untouched.
      (should (equal bound-before (niwa-workspace-inbox-route workspace connection "th-reopen")))
      (should (eq 'closed (plist-get (niwa-workspace-inbox-find-receipt
                                      workspace connection "ev-close-mid")
                                     :status))))))

;;; Rule evaluation

(niwa-deftest niwa-workspace-inbox-eval-rule/match ()
  (should (niwa-workspace-inbox-eval-rule '(:when (:author "alice")) '(:author "alice"))))

(niwa-deftest niwa-workspace-inbox-eval-rule/no-match ()
  (should-not (niwa-workspace-inbox-eval-rule '(:when (:author "alice")) '(:author "bob"))))

(niwa-deftest niwa-workspace-inbox-eval-rule/empty-matcher ()
  (should (niwa-workspace-inbox-eval-rule '(:when nil) '(:author "x"))))

(niwa-deftest niwa-workspace-inbox-eval-rule/t-matches-truthy ()
  (should (niwa-workspace-inbox-eval-rule '(:when (:mentions_agent t)) '(:mentions_agent "yes"))))

(niwa-deftest niwa-workspace-inbox-submit/no-dispatch-without-matching-rule ()
  (niwa-inbox-test--with-workspace
    (let (acked)
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-nomatch" :thread-id "th-nomatch" :facts (:author "carol"))
       (lambda (ok) (setq acked ok)))
      (should (eq t acked))
      (should (eq 'no-match (plist-get (niwa-workspace-inbox-find-receipt
                                        workspace connection "ev-nomatch")
                                       :status)))
      (should-not (niwa-workspace-inbox-route workspace connection "th-nomatch")))))

;;; Follow-up routing (A3): a known thread never re-evaluates rules

(niwa-deftest niwa-workspace-inbox-submit/routes-follow-up-without-new-session ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-a1" :thread-id "th-a1" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-a1" 'committed)
    (let ((task-id (niwa-workspace-inbox-route workspace connection "th-a1")))
      (should task-id)
      (niwa-workspace-inbox-submit
       workspace connection
       ;; An author a rule would reject on its own: proves routing, not
       ;; re-matching, decided this.
       '(:event-id "ev-a2" :thread-id "th-a1" :facts (:author "carol" :body "Still failing?"))
       #'ignore)
      (niwa-inbox-test--await-receipt workspace connection "ev-a2" 'committed)
      (should (equal task-id (plist-get (niwa-workspace-inbox-find-receipt
                                         workspace connection "ev-a2")
                                        :recipient-id))))))

(niwa-deftest niwa-workspace-inbox-submit/regrants-stage-reply-after-independent-resume ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-regrant1" :thread-id "th-regrant" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-regrant1" 'committed)
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-regrant"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      ;; Simulate a buffer resumed through the ordinary session catalog,
      ;; independently of this plugin, before this event ever arrived: the
      ;; buffer is genuinely live, but its StageReply grant never ran in
      ;; this process.
      (with-current-buffer buffer
        (setq-local niwa-preset-extra-tool-specs nil)
        (setq-local gptel-tools (cl-remove-if (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                                               gptel-tools))
        (should-not (cl-some (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                             gptel-tools)))
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-regrant2" :thread-id "th-regrant" :facts (:author "alice"))
       #'ignore)
      (niwa-inbox-test--await-receipt workspace connection "ev-regrant2" 'committed)
      (with-current-buffer buffer
        (should (cl-some (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                         gptel-tools))))))

(niwa-deftest niwa-workspace-inbox-session-start/regrants-before-any-inbox-event
  (:doc "An owner's own ordinary catalog resume of a responsible root --
before any Inbox event ever reaches it -- must still carry the StageReply
grant, so a local prompt typed right after resuming can use it.  This is
the generic `niwa-session-start-hook' listener's own scenario, distinct
from a follow-up Inbox event's defensive re-grant in
`niwa-workspace-inbox--resolve-session': here nothing Inbox-specific runs
at all before the grant must already be in place.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-startgrant" :thread-id "th-startgrant" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-startgrant" 'committed)
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-startgrant"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      (with-current-buffer buffer
        ;; Strip the grant, exactly as a buffer that had never been
        ;; dispatched in this process would lack it, then run only the
        ;; generic session-start machinery an ordinary catalog resume
        ;; triggers -- no Inbox submit, no `--resolve-session' call.
        (setq-local niwa-preset-extra-tool-specs nil)
        (setq-local gptel-tools (cl-remove-if (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                                               gptel-tools))
        (should-not (cl-some (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                             gptel-tools))
        (run-hooks 'niwa-session-start-hook)
        (should (cl-some (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                         gptel-tools))))))

(niwa-deftest niwa-workspace-inbox-session-start/ignores-released-binding
  (:doc "Negative control: a released thread's former task must never be
granted StageReply merely because its own session once was responsible --
`niwa-workspace-inbox-release' revokes exactly this.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-released-grant" :thread-id "th-released-grant" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-released-grant" 'committed)
    (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-released-grant"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
      (niwa-workspace-inbox-release workspace connection "th-released-grant")
      (with-current-buffer buffer
        (setq-local niwa-preset-extra-tool-specs nil)
        (setq-local gptel-tools (cl-remove-if (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                                               gptel-tools))
        (run-hooks 'niwa-session-start-hook)
        (should-not (cl-some (lambda (tool) (equal "StageReply" (gptel-tool-name tool)))
                             gptel-tools))))))

;;; Release

(niwa-deftest niwa-workspace-inbox-release/stops-follow-up-routing ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-rel1" :thread-id "th-rel" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-rel1" 'committed)
    (should (niwa-workspace-inbox-route workspace connection "th-rel"))
    (niwa-workspace-inbox-release workspace connection "th-rel")
    (should-not (niwa-workspace-inbox-route workspace connection "th-rel"))
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-rel2" :thread-id "th-rel" :facts (:author "carol"))
     #'ignore)
    (should (eq 'no-match (plist-get (niwa-workspace-inbox-find-receipt
                                      workspace connection "ev-rel2")
                                     :status)))))

;;; Inactivity: no background monitor, only a lazy check at local ingress

(niwa-deftest niwa-workspace-inbox-submit/inactive-binding-releases-and-rematches
  (:doc "A thread whose binding has gone stale past the connection's own
configured `:inactivity_seconds' is released on the very next local
ingress -- no timer, no background monitor, only this lazy check inside
admission itself -- and that same event then falls through to ordinary
start-rule matching, same as any other never-bound thread.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "alice-rule" :when '(:author "alice") :reply_permission 'inherit)
            (list :name "bob-rule" :when '(:author "bob") :reply_permission 'inherit))))
    (niwa-workspace-inbox-accept-pending-settings workspace connection)
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-stale1" :thread-id "th-stale" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-stale1" 'committed)
    (let ((original (niwa-workspace-inbox-route workspace connection "th-stale")))
      (should original)
      ;; Backdate the binding's own activity past a one-second threshold
      ;; written separately (a fresh write-settings would itself touch
      ;; nothing route-related), without ever starting a timer.
      (let* ((store (niwa-workspace-inbox--read workspace))
             (routes (mapcar (lambda (r)
                               (if (equal (plist-get r :thread-id) "th-stale")
                                   (plist-put (copy-sequence r) :last-activity
                                              (- (float-time) 1000))
                                 r))
                             (plist-get store :routing))))
        (niwa-workspace-inbox--write
         workspace (plist-put (copy-sequence store) :routing routes)))
      ;; Now give the connection an inactivity ceiling shorter than that
      ;; backdated age.
      (let ((settings (niwa-workspace-inbox-connection-settings workspace connection)))
        (niwa-workspace-inbox-write-settings
         workspace connection
         (plist-put (copy-sequence settings) :inbox
                    (plist-put (copy-sequence (plist-get settings :inbox))
                               :inactivity_seconds 60))))
      (should-not (niwa-workspace-inbox-pending-settings workspace connection))
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-stale2" :thread-id "th-stale" :facts (:author "bob"))
       #'ignore)
      (niwa-inbox-test--await-receipt workspace connection "ev-stale2" 'committed)
      ;; Both the original and the rematched task's receipts commit
      ;; synchronously, so `niwa-inbox-test--await-receipt' never actually
      ;; pumps the event queue; explicitly pump here, still inside this
      ;; test's own active transport stub, so neither task's offered turn
      ;; is left dangling to run (unstubbed) during a later test.
      (dotimes (_ 10) (accept-process-output nil 0.02))
      ;; A genuinely fresh bind, not a routed follow-up to the stale
      ;; original: the thread's own start rule is now "bob-rule" --
      ;; "alice"'s facts could never have matched it -- proving this event
      ;; was rematched from scratch, not routed through the old binding
      ;; (which carried "alice-rule" and no rule re-evaluation at all).
      ;; The launch primitive's own session-id scheme may coincidentally
      ;; repeat a prior id (already an anticipated case this plugin's
      ;; binding-generation counter exists to handle), so the rule name is
      ;; the reliable evidence here, not recipient-id inequality.
      (should (equal "bob-rule" (niwa-workspace-inbox-thread-rule
                                workspace connection "th-stale")))
      (should (> (niwa-workspace-inbox-binding-generation workspace connection "th-stale")
                1)))))

(niwa-deftest niwa-workspace-inbox-submit/activity-touch-prevents-staleness
  (:doc "Genuine ongoing follow-up activity refreshes the binding's own
activity record on every routed event, so a thread used right up to the
inactivity ceiling never goes stale underneath active work.")
  (niwa-inbox-test--with-workspace
    (let ((settings (niwa-workspace-inbox-connection-settings workspace connection)))
      (niwa-workspace-inbox-write-settings
       workspace connection
       (plist-put (copy-sequence settings) :inbox
                  (plist-put (copy-sequence (plist-get settings :inbox))
                             :inactivity_seconds 60))))
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-touch1" :thread-id "th-touch" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-touch1" 'committed)
    (let ((original (niwa-workspace-inbox-route workspace connection "th-touch")))
      ;; Backdate the binding's own activity close to -- but still inside --
      ;; the ceiling.  Only a real touch on the next routed follow-up, not
      ;; merely a value still fresh from `--bind' moments ago, can explain
      ;; the refreshed value checked below.
      (let* ((store (niwa-workspace-inbox--read workspace))
             (routes (mapcar (lambda (r)
                               (if (equal (plist-get r :thread-id) "th-touch")
                                   (plist-put (copy-sequence r) :last-activity
                                              (- (float-time) 55))
                                 r))
                             (plist-get store :routing))))
        (niwa-workspace-inbox--write workspace (plist-put (copy-sequence store) :routing routes)))
      ;; A follow-up well inside the ceiling must touch, not release.
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-touch2" :thread-id "th-touch" :facts (:author "carol"))
       #'ignore)
      (niwa-inbox-test--await-receipt workspace connection "ev-touch2" 'committed)
      (should (equal original (niwa-workspace-inbox-route workspace connection "th-touch")))
      ;; The stored activity record itself was refreshed -- proves
      ;; `--touch-route' actually wrote a new value from THIS read, not an
      ;; `eq' check comparing conses from two separate, independent file
      ;; reads that can never match.
      (should (< (- (float-time)
                   (plist-get (niwa-workspace-inbox-thread-binding workspace connection "th-touch")
                              :last-activity))
                2)))))

(niwa-deftest niwa-workspace-inbox-submit/no-inactivity-ceiling-never-releases
  (:doc "Negative control: a connection with no `:inactivity_seconds'
configured at all -- the default, matching every connection's settings
before this field existed -- never auto-releases, however old the
binding's own activity record is.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-nolimit1" :thread-id "th-nolimit" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-nolimit1" 'committed)
    (let* ((original (niwa-workspace-inbox-route workspace connection "th-nolimit"))
           (store (niwa-workspace-inbox--read workspace))
           (routes (mapcar (lambda (r)
                             (if (equal (plist-get r :thread-id) "th-nolimit")
                                 (plist-put (copy-sequence r) :last-activity
                                            (- (float-time) 100000))
                               r))
                           (plist-get store :routing))))
      (niwa-workspace-inbox--write
       workspace (plist-put (copy-sequence store) :routing routes))
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-nolimit2" :thread-id "th-nolimit" :facts (:author "carol"))
       #'ignore)
      (niwa-inbox-test--await-receipt workspace connection "ev-nolimit2" 'committed)
      (should (equal original (niwa-workspace-inbox-route workspace connection "th-nolimit"))))))

;;; Released-thread rematch: reuse a retained root, never a duplicate

(niwa-deftest niwa-workspace-inbox-submit/rematch-reuses-retained-live-root
  (:doc "A start rule rematching a released thread must not spawn a
duplicate task when the thread's own original root is still genuinely
live: it is reused under a fresh binding generation instead.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-reuse1" :thread-id "th-reuse" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-reuse1" 'committed)
    (let* ((original (niwa-workspace-inbox-route workspace connection "th-reuse"))
           (generation-1 (niwa-workspace-inbox-binding-generation workspace connection "th-reuse"))
           (sessions-dir (niwa-session-artifacts-sessions-dir workspace))
           (before (length (directory-files sessions-dir nil directory-files-no-dot-files-regexp))))
      (should original)
      ;; Released without the original root ever going away: it stays a
      ;; genuinely live buffer in this very process.
      (niwa-workspace-inbox-release workspace connection "th-reuse")
      (should-not (niwa-workspace-inbox-route workspace connection "th-reuse"))
      (let (acked)
        (niwa-workspace-inbox-submit
         workspace connection
         '(:event-id "ev-reuse2" :thread-id "th-reuse" :facts (:author "alice"))
         (lambda (ok) (setq acked ok)))
        (niwa-inbox-test--await-receipt workspace connection "ev-reuse2" 'committed)
        (should (eq t acked))
        ;; Same root reused, under a fresh generation -- no duplicate task,
        ;; confirmed both by the routed id and by the sessions directory's
        ;; own entry count staying unchanged.
        (should (equal original (niwa-workspace-inbox-route workspace connection "th-reuse")))
        (should (> (niwa-workspace-inbox-binding-generation workspace connection "th-reuse")
                  generation-1))
        (should (= before (length (directory-files sessions-dir nil
                                                    directory-files-no-dot-files-regexp))))))))

(niwa-deftest niwa-workspace-inbox-submit/rematch-never-launches-when-retained-root-inaccessible
  (:doc "When the thread's retained original root cannot be confirmed live,
resumable or deleted -- only `:inaccessible' -- nothing is launched and
nothing is acknowledged: a possible duplicate root is never risked on a
guess, and nothing durably committed yet means the plugin's own retry
safely re-enters this same decision later.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-inacc1" :thread-id "th-inacc" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-inacc1" 'committed)
    (let* ((original (niwa-workspace-inbox-route workspace connection "th-inacc"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace original)))
           (sessions-dir (niwa-session-artifacts-sessions-dir workspace))
           (before (length (directory-files sessions-dir nil directory-files-no-dot-files-regexp))))
      (niwa-workspace-inbox-release workspace connection "th-inacc")
      ;; Not live in this process any more, and its catalog listing itself
      ;; now fails: genuinely unknown, not confirmed absent.
      (kill-buffer buffer)
      (set-file-modes sessions-dir #o000)
      (unwind-protect
          (let (acked)
            (niwa-workspace-inbox-submit
             workspace connection
             '(:event-id "ev-inacc2" :thread-id "th-inacc" :facts (:author "alice"))
             (lambda (ok) (setq acked ok)))
            (should-not acked)
            (should-not (niwa-workspace-inbox-find-receipt workspace connection "ev-inacc2")))
        (set-file-modes sessions-dir #o755))
      (should (= before (length (directory-files sessions-dir nil
                                                  directory-files-no-dot-files-regexp)))))))

(niwa-deftest niwa-workspace-inbox-submit/still-bound-confirmed-deleted-recipient-starts-fresh
  (:doc "A thread whose route is still, technically, bound -- never
explicitly released -- but whose recipient is confirmed `:deleted' (not
merely inaccessible) must not wedge every future event on it forever: a
new event rematches a start rule and starts a genuinely fresh root,
exactly as an unbound thread would.")
  (niwa-inbox-test--with-workspace
    ;; Hand-bind straight to a session-id that was never actually created:
    ;; `niwa-workspace-inbox-route' reports it bound, but it is confirmed
    ;; `:deleted', not stale and not inaccessible.
    (make-directory (niwa-session-artifacts-sessions-dir workspace) t)
    (niwa-workspace-inbox--bind workspace connection "th-gone" "sess-never-existed" "alice-rule")
    (should (equal "sess-never-existed" (niwa-workspace-inbox-route workspace connection "th-gone")))
    (should (eq :deleted (car (niwa-workspace-inbox-session-status workspace "sess-never-existed"))))
    (let (acked)
      (niwa-workspace-inbox-submit
       workspace connection
       '(:event-id "ev-gone" :thread-id "th-gone" :facts (:author "alice"))
       (lambda (ok) (setq acked ok)))
      (niwa-inbox-test--await-receipt workspace connection "ev-gone" 'committed)
      (should (eq t acked))
      (let ((fresh (niwa-workspace-inbox-route workspace connection "th-gone")))
        (should fresh)
        (should-not (equal "sess-never-existed" fresh))
        (should (eq :live (car (niwa-workspace-inbox-session-status workspace fresh))))))))

;;; Bound-but-inaccessible: never commits speculatively, retries into the same root

(niwa-deftest niwa-workspace-inbox-submit/bound-inaccessible-never-commits-then-recovers-same-root
  (:doc "A follow-up to a thread whose bound recipient is currently
`:inaccessible' commits nothing and acks nothing -- not even a
`committing' receipt naming a mail that was, in fact, never enqueued, and
the binding itself is left alone (inaccessible is never a license to
release or replace it).  Once the catalog is readable again, a genuine
retry of that same event admits normally into the SAME original root,
never a fresh one.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-recov1" :thread-id "th-recov" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-recov1" 'committed)
    (let* ((original (niwa-workspace-inbox-route workspace connection "th-recov"))
           (buffer (cadr (niwa-workspace-inbox-session-status workspace original)))
           (sessions-dir (niwa-session-artifacts-sessions-dir workspace))
           (before (length (directory-files sessions-dir nil directory-files-no-dot-files-regexp))))
      (kill-buffer buffer)
      (set-file-modes sessions-dir #o000)
      (unwind-protect
          (let (acked)
            (niwa-workspace-inbox-submit
             workspace connection
             '(:event-id "ev-recov2" :thread-id "th-recov" :facts (:author "alice"))
             (lambda (ok) (setq acked ok)))
            (should-not acked)
            (should-not (niwa-workspace-inbox-find-receipt workspace connection "ev-recov2"))
            (should (equal original (niwa-workspace-inbox-route workspace connection "th-recov"))))
        (set-file-modes sessions-dir #o755))
      (let (acked)
        (niwa-workspace-inbox-submit
         workspace connection
         '(:event-id "ev-recov2" :thread-id "th-recov" :facts (:author "alice"))
         (lambda (ok) (setq acked ok)))
        (niwa-inbox-test--await-receipt workspace connection "ev-recov2" 'committed)
        (should (eq t acked))
        (should (equal original (niwa-workspace-inbox-route workspace connection "th-recov")))
        (should (equal original (plist-get (niwa-workspace-inbox-find-receipt
                                            workspace connection "ev-recov2")
                                           :recipient-id)))
        (should (= before (length (directory-files sessions-dir nil
                                                    directory-files-no-dot-files-regexp))))))))

(niwa-deftest niwa-workspace-inbox-effective-permission/denies-after-release
  (:doc "A released thread's binding carries a real `allow'-ceiling rule right
up to release.  Release must revoke that authority outright, not leave a
staged-but-undelivered reply able to fall back to the connection's raw
ceiling as though the thread had never carried a rule at all.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-rel-perm" :thread-id "th-rel-perm" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-rel-perm" 'committed)
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-rel-perm")))
    (niwa-workspace-inbox-release workspace connection "th-rel-perm")
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                             workspace connection "th-rel-perm")))))

;;; Effective permission: settings/rule/ceiling interaction sample cases

(niwa-deftest niwa-workspace-inbox-effective-permission/ceiling-draft-only-overrides-rule-allow ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'draft-only
      (list (list :name "r" :when nil :reply_permission 'allow))))
    (niwa-workspace-inbox--bind workspace connection "th-ceiling" "sess-x" "r")
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-ceiling")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/rule-inherit-uses-ceiling ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'inherit))))
    (niwa-workspace-inbox--bind workspace connection "th-inherit" "sess-x" "r")
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-inherit")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/deleted-rule-denies
  (:doc "The rule that originally admitted this thread no longer exists in
current settings (deleted or renamed since): the original authority can no
longer be confirmed, so this fails closed rather than falling back to the
connection ceiling.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'inherit))))
    (niwa-workspace-inbox--bind workspace connection "th-del" "sess-x" "r")
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow nil))
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-del")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/direct-bind-without-rule-uses-ceiling ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow nil))
    (niwa-workspace-inbox--bind workspace connection "th-direct" "sess-x")
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-direct")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/never-bound-thread-uses-ceiling ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'draft-only nil))
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-never-bound")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/unreadable-settings-store-denies ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow nil))
    (niwa-workspace-inbox--bind workspace connection "th-corrupt" "sess-x")
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-corrupt")))
    (write-region "not a valid (plist" nil
                  (niwa-workspace-inbox--settings-file workspace) nil 'silent)
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-corrupt")))))

(niwa-deftest niwa-workspace-inbox-effective-permission/unreadable-routing-store-denies ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'inherit))))
    (niwa-workspace-inbox--bind workspace connection "th-route-corrupt" "sess-x" "r")
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                        workspace connection "th-route-corrupt")))
    ;; An incomplete form (missing closing parens) reliably signals at read
    ;; time; a bare symbol followed by stray text would not -- `read' only
    ;; needs its first complete form, and a downstream accessor can tolerate
    ;; a non-list value silently instead of erroring.
    (write-region "(:routing (:connection \"x\"" nil
                  (niwa-workspace-inbox--file workspace) nil 'silent)
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-route-corrupt")))))

(niwa-deftest niwa-workspace-inbox--bind/advances-generation-even-for-same-session ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox--bind workspace connection "th-g" "sess-x")
    (let ((g1 (niwa-workspace-inbox-binding-generation workspace connection "th-g")))
      (niwa-workspace-inbox-release workspace connection "th-g")
      (niwa-workspace-inbox--bind workspace connection "th-g" "sess-x")
      (should (> (niwa-workspace-inbox-binding-generation workspace connection "th-g") g1)))))

;;; Resume status: deleted vs. inaccessible (never conflated)

(niwa-deftest niwa-workspace-inbox-session-status/unknown-id-is-deleted ()
  (niwa-inbox-test--with-workspace
    ;; The sessions directory itself is real and listable; this id simply
    ;; never existed in it -- confirmed absence, not a guess.
    (make-directory (niwa-session-artifacts-sessions-dir workspace) t)
    (should (eq :deleted (car (niwa-workspace-inbox-session-status
                               workspace "never-existed-id"))))))

(niwa-deftest niwa-workspace-inbox-session-status/unreadable-catalog-is-inaccessible ()
  (niwa-inbox-test--with-workspace
    (let ((sessions-dir (niwa-session-artifacts-sessions-dir workspace)))
      (make-directory sessions-dir t)
      (set-file-modes sessions-dir #o000)
      (unwind-protect
          ;; The parent listing itself fails: absence cannot be confirmed.
          (should (eq :inaccessible (car (niwa-workspace-inbox-session-status
                                         workspace "whatever-id"))))
        (set-file-modes sessions-dir #o755)))))

;;; Replay settlement: mailbox/transcript evidence, never presence alone

(niwa-deftest niwa-workspace-inbox-startup/reports-uncertain-uncommitted-mail ()
  (niwa-inbox-test--with-workspace
    (cl-letf (((symbol-function 'niwa-agent-control-enqueue-session-mail)
               (lambda (&rest _) (error "Fixture stopped before mailbox commit"))))
      (should-error
       (niwa-workspace-inbox-submit
        workspace connection
        '(:event-id "ev-uncertain" :thread-id "th-uncertain" :facts (:author "alice"))
        (lambda (_) (ert-fail "Uncommitted mail acknowledged")))))
    (let ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-uncertain"))
          warnings)
      (should (eq 'committing (plist-get receipt :status)))
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_category text &rest _)
                   (when (string-search "ev-uncertain" text) (push text warnings)))))
        (dotimes (_ 2)
          (let ((instance (niwa-recording-test--start workspace connection)))
            (niwa-recording-test--stop instance)
            (should-not (niwa-recording-test--received instance)))))
      (should (= (length warnings) 1))
      (should (string-search "unknown" (car warnings)))
      (should (equal receipt (niwa-workspace-inbox-find-receipt workspace connection
                                                               "ev-uncertain")))
      (should-not payloads))))

(niwa-deftest niwa-workspace-inbox-replay/settles-lost-ack-from-mailbox-evidence ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-lost" :thread-id "th-lost" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-lost" 'committed)
    ;; Simulate a lost acknowledgement: roll the durable receipt back to
    ;; `committing', exactly as if Emacs died between the mailbox commit's
    ;; own write and this module's status update -- the mail itself is
    ;; already durably committed and untouched.
    (let ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-lost")))
      (niwa-workspace-inbox--write-receipt
       workspace (plist-put (copy-sequence receipt) :status 'committing)))
    (niwa-workspace-inbox-replay workspace)
    (should (eq 'committed (plist-get (niwa-workspace-inbox-find-receipt
                                       workspace connection "ev-lost")
                                      :status)))))

(niwa-deftest niwa-workspace-inbox-replay/does-not-settle-from-a-tentative-record (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-tentative" :thread-id "th-tentative" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-tentative" 'committed)
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-tentative"))
           (session (niwa-workspace-inbox--resolve-session
                     workspace (plist-get receipt :recipient-id)))
           (mail-id (niwa-workspace-inbox--mail-id connection "ev-tentative"))
           (record (niwa-inbox-test--mailbox-record session mail-id)))
      (should record)
      ;; Roll the receipt back to `committing', as a lost-acknowledgement
      ;; replay would find it, and put the very same mailbox record back
      ;; into its own in-flight `prepare' state -- exactly the interleaving
      ;; window a retry arriving during an actual pending commit batch
      ;; produces: present in the raw queue, absent from the committed view.
      (niwa-workspace-inbox--write-receipt
       workspace (plist-put (copy-sequence receipt) :status 'committing))
      (plist-put record :uncommitted t)
      (niwa-workspace-inbox-replay workspace)
      (should (eq 'committing (plist-get (niwa-workspace-inbox-find-receipt
                                          workspace connection "ev-tentative")
                                         :status)))
      ;; The real commit finishes: the exact same record is now durably
      ;; committed, and only now may replay settle on it.
      (plist-put record :uncommitted nil)
      (niwa-workspace-inbox-replay workspace)
      (should (eq 'committed (plist-get (niwa-workspace-inbox-find-receipt
                                         workspace connection "ev-tentative")
                                        :status))))))

(niwa-deftest niwa-workspace-inbox-replay/reoffers-wake-lost-before-deliver-mail-step ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-prewake" :thread-id "th-prewake" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-prewake" 'committed)
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-prewake"))
           (session (niwa-workspace-inbox--resolve-session
                     workspace (plist-get receipt :recipient-id)))
           (mail-id (niwa-workspace-inbox--mail-id connection "ev-prewake"))
           (record (niwa-inbox-test--mailbox-record session mail-id)))
      (should record)
      ;; Simulate the exact crash window: the mail is durably committed, but
      ;; `niwa-agent-control--deliver-mail''s own wake-marking step never ran,
      ;; so nothing would otherwise offer this fresh task a first turn.
      (plist-put record :wake nil)
      (should-not (niwa-agent-control-wake-pending-p session))
      ;; Roll the receipt back to `committing', as a lost-acknowledgement
      ;; replay would find it after the same crash.
      (niwa-workspace-inbox--write-receipt
       workspace (plist-put (copy-sequence receipt) :status 'committing))
      (niwa-workspace-inbox-replay workspace)
      (should (niwa-agent-control-wake-pending-p session)))))

(niwa-deftest niwa-workspace-inbox-submit/retry-of-committed-receipt-reoffers-lost-wake ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-retry-wake" :thread-id "th-retry-wake" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-retry-wake" 'committed)
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-retry-wake"))
           (session (niwa-workspace-inbox--resolve-session
                     workspace (plist-get receipt :recipient-id)))
           (mail-id (niwa-workspace-inbox--mail-id connection "ev-retry-wake"))
           (record (niwa-inbox-test--mailbox-record session mail-id)))
      (plist-put record :wake nil)
      (should-not (niwa-agent-control-wake-pending-p session))
      ;; The receipt itself is already `committed' -- a plugin retry of the
      ;; very same event must still notice and repair the lost wake, not
      ;; merely dedupe and ack.
      (let (acked)
        (niwa-workspace-inbox-submit
         workspace connection
         '(:event-id "ev-retry-wake" :thread-id "th-retry-wake" :facts (:author "alice"))
         (lambda (ok) (setq acked ok)))
        (should (eq t acked)))
      (should (niwa-agent-control-wake-pending-p session)))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/blocks-duplicate-after-unsaved-render (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-claim" :thread-id "th-claim" :facts (:author "alice" :body "hi"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-claim" 'committed)
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-claim"))
           (session (niwa-workspace-inbox--resolve-session
                     workspace (plist-get receipt :recipient-id)))
           (mail-id (niwa-workspace-inbox--mail-id connection "ev-claim")))
      ;; First turn-prep: nothing has rendered this id anywhere yet, so it
      ;; dispatches normally and the receipt is durably marked `:attempted'.
      (let ((buf1 (generate-new-buffer " *inbox-claim-1*")))
        (unwind-protect
            (let ((messages (niwa-tools--mailbox-new-messages session buf1)))
              (should (= 1 (length messages)))
              (should (equal mail-id (plist-get (car messages) :id))))
          (kill-buffer buf1)))
      (should (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-claim")
                         :attempted))
      ;; Simulate a crash before that render ever saved: the fresh resumed
      ;; buffer has no rendered span either, identical to the first call --
      ;; but the receipt's own durable `:attempted' evidence now blocks a
      ;; silent repeat instead of dispatching the same content twice.
      (let ((buf2 (generate-new-buffer " *inbox-claim-2*")))
        (unwind-protect
            (let ((messages (niwa-tools--mailbox-new-messages session buf2)))
              (should-not messages))
          (kill-buffer buf2)))
      (should (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-claim")
                         :interrupted))
      ;; The stuck original is retired, not left to loop, and nothing
      ;; automatically wakes a new turn over it.
      (should-not (niwa-inbox-test--mailbox-record session mail-id))
      (should-not (niwa-agent-control-wake-pending-p session)))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/revalidates-queued-follow-up (:quiet t)
  (dolist (change '(rebind rule-removed duplicate-rule follow-up-rule notice-only source-changed
                           legacy unreadable outbox-only))
    (ert-info ((format "Admission change: %s" change))
      (niwa-inbox-test--with-workspace
        (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
          (when (eq change 'source-changed)
            (niwa-workspace-inbox-commit-settings
             workspace connection (plist-put (niwa-workspace-inbox-connection-settings workspace connection)
                                             :source '("recording" ("repo" . "original")))))
          (niwa-workspace-inbox-submit
           workspace connection '(:event-id "start" :thread-id "thread" :facts (:author "alice")) #'ignore)
          (niwa-inbox-test--await-receipt workspace connection "start" 'committed)
          (let* ((id (niwa-workspace-inbox-route workspace connection "thread"))
                 (session (niwa-workspace-inbox--resolve-session workspace id))
                 (buffer (niwa-session-root-buffer session))
                 (start (niwa-inbox-test--mailbox-record session (niwa-workspace-inbox--mail-id connection "start")))
                 (event '(:event-id "follow" :thread-id "thread" :facts (:author "bob" :body "Queue me.")))
                 (mail-id (niwa-workspace-inbox--mail-id connection "follow")))
            (should-not (niwa-tools--mailbox-claim session start))
            (niwa-agent-control-acknowledge-mail session (list start))
            (niwa-workspace-inbox-submit workspace connection event #'ignore)
            (niwa-inbox-test--await-receipt workspace connection "follow" 'committed)
            (let* ((current (niwa-workspace-inbox-connection-settings workspace connection))
                   (receipt (niwa-workspace-inbox-find-receipt workspace connection "follow"))
                   (held (niwa-inbox-test--mailbox-record session mail-id)))
              (should-not (plist-get receipt :attempted))
              (pcase change
                ('rebind
                 (niwa-workspace-inbox-release workspace connection "thread")
                 (niwa-workspace-inbox--bind workspace connection "thread" id "alice-rule")
                 (should (equal id (niwa-workspace-inbox-route workspace connection "thread"))))
                ('rule-removed (setf (plist-get (plist-get current :inbox) :start_rules) nil))
                ('duplicate-rule
                 (push '(:name "alice-rule" :when (:author "bob"))
                       (plist-get (plist-get current :inbox) :start_rules)))
                ('follow-up-rule (setf (plist-get (plist-get current :inbox) :follow_up_when) '(:author "alice")))
                ('notice-only (setf (plist-get (plist-get current :inbox) :notify_owner_when) '(:author "bob")))
                ('source-changed (setf (plist-get current :source) '("recording" ("repo" . "other"))))
                ('legacy (niwa-workspace-inbox--write-receipt workspace (plist-put receipt :admission nil)))
                ('outbox-only (setf (plist-get (plist-get current :outbox) :reply_permission) 'draft-only)))
              (niwa-workspace-inbox-write-settings workspace connection current)
              (niwa-agent-control-enqueue-session-mail
               session '(:type REPORT :id "owner-report" :recipient "/root"
                               :sender "/other-root" :payload "Report for the owner.") #'ignore)
              (niwa-test--await 5 "Report was not queued"
                (niwa-agent-control-session-mail-record session "owner-report"))
              (when (eq change 'unreadable)
                (write-region "(" nil (niwa-workspace-inbox--settings-file workspace) nil 'silent))
              (let ((messages (niwa-tools--mailbox-new-messages session buffer)))
                (should (equal (if (eq change 'outbox-only) (list mail-id "owner-report") '("owner-report"))
                               (mapcar (lambda (message) (plist-get message :id)) messages))))
              (should (eq (eq change 'outbox-only)
                          (plist-get (niwa-workspace-inbox-find-receipt workspace connection "follow") :attempted)))
              (unless (eq change 'outbox-only)
                (should (eq held (niwa-inbox-test--mailbox-record session mail-id)))
                (should-not (plist-get held :wake)))
              (unless (eq change 'unreadable)
                (let (acked)
                  (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (setq acked ok)))
                  (should acked)
                  (should (= 1 (length (plist-get (niwa-workspace-inbox--read workspace) :routing)))))))))))))

(niwa-deftest niwa-workspace-inbox-submit/retry-after-attempted-unsettled-does-not-wake
  (:quiet t :doc "Mirrors a real two-ACK trace: the first commit's own reoffer already
marked wake and scheduled a turn; that turn's claim gate durably marked the
receipt `:attempted' before a crash interrupted it, never settling.  A
plugin retry of the very same event must still ack (the receipt is
genuinely `committed'), but the early `--reoffer' gate must recognize the
exact receipt and exact live record as still-unsettled and refuse to mark
or offer a second time, retiring it immediately instead of leaving it for
some later unrelated turn to rediscover and log again.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-rendered" :thread-id "th-rendered" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-rendered" 'committed)
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-rendered"))
           (session (niwa-workspace-inbox--resolve-session
                     workspace (plist-get receipt :recipient-id)))
           (mail-id (niwa-workspace-inbox--mail-id connection "ev-rendered"))
           (record (niwa-inbox-test--mailbox-record session mail-id)))
      ;; A turn already started reading this mail (its claim gate marked the
      ;; receipt `:attempted'), then a crash cleared its in-memory wake
      ;; without ever settling or removing the record.
      (niwa-workspace-inbox--write-receipt
       workspace (plist-put (copy-sequence receipt) :attempted t))
      (plist-put record :wake nil)
      (should-not (niwa-agent-control-wake-pending-p session))
      (let (acked)
        (niwa-workspace-inbox-submit
         workspace connection
         '(:event-id "ev-rendered" :thread-id "th-rendered" :facts (:author "alice"))
         (lambda (ok) (setq acked ok)))
        (should (eq t acked)))
      ;; No wake, and the stuck record is retired right here -- not left
      ;; dangling for a later unrelated turn to rediscover and log again.
      (should-not (niwa-agent-control-wake-pending-p session))
      (should-not (niwa-inbox-test--mailbox-record session mail-id))
      (should (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-rendered")
                         :interrupted)))))

(niwa-deftest niwa-workspace-inbox-submit/retry-during-still-running-original-is-left-alone
  (:doc "A plugin retry arriving while the ORIGINAL turn for this exact mail is
genuinely still active in this same live process -- not crashed, merely
slow -- must never be logged as interrupted or have its record touched:
`niwa-turn-busy-p' is reliable same-process evidence of that, checked only
once the mail is found attempted and still present -- the only case where
\"interrupted\" versus \"still genuinely running\" is actually ambiguous.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-busy" :thread-id "th-busy" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-busy" 'committed)
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-busy"))
           (session (niwa-workspace-inbox--resolve-session
                     workspace (plist-get receipt :recipient-id)))
           (mail-id (niwa-workspace-inbox--mail-id connection "ev-busy")))
      (niwa-workspace-inbox--write-receipt
       workspace (plist-put (copy-sequence receipt) :attempted t))
      (with-current-buffer (niwa-session-root-buffer session)
        (setq-local niwa--turn-settlements-pending (list 'niwa-inbox-test--fake-pending-settlement)))
      (let (acked)
        (niwa-workspace-inbox-submit
         workspace connection
         '(:event-id "ev-busy" :thread-id "th-busy" :facts (:author "alice"))
         (lambda (ok) (setq acked ok)))
        (should (eq t acked)))
      ;; Untouched: no retirement, no interrupted marker, record still there.
      (should-not (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-busy")
                             :interrupted))
      (should (niwa-inbox-test--mailbox-record session mail-id)))))

(niwa-deftest niwa-workspace-inbox-replay/marks-wake-even-while-root-is-busy
  (:doc "A pre-ACK crash settled by replay must still durably mark the
record to wake, queuing it for the next idle boundary, even when this
exact replay call happens to land while the root is busy with unrelated
work: marking is never gated on busy-ness, only the separate
interrupted-retirement decision for an ALREADY-attempted record is.
`niwa-pending-inputs-offer-root-event' itself stays a safe no-op while
occupied; this asserts the durable `:wake' mark survives regardless.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-busy-replay" :thread-id "th-busy-replay" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-busy-replay" 'committed)
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-busy-replay"))
           (session (niwa-workspace-inbox--resolve-session
                     workspace (plist-get receipt :recipient-id)))
           (mail-id (niwa-workspace-inbox--mail-id connection "ev-busy-replay"))
           (record (niwa-inbox-test--mailbox-record session mail-id)))
      ;; Simulate the exact A7 crash window: wake lost before ever being
      ;; marked, receipt rolled back to `committing' as a real crash would
      ;; leave it -- but this time the root happens to be busy with
      ;; unrelated work at the moment replay runs.
      (plist-put record :wake nil)
      (niwa-workspace-inbox--write-receipt
       workspace (plist-put (copy-sequence receipt) :status 'committing))
      (with-current-buffer (niwa-session-root-buffer session)
        (setq-local niwa--turn-settlements-pending (list 'niwa-inbox-test--fake-pending-settlement)))
      (niwa-workspace-inbox-replay workspace)
      (should (eq 'committed (plist-get (niwa-workspace-inbox-find-receipt
                                         workspace connection "ev-busy-replay")
                                        :status)))
      (should (niwa-agent-control-wake-pending-p session)))))

(niwa-deftest niwa-workspace-inbox-submit/payload-is-a-bounded-authored-string ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-text" :thread-id "th-text"
       :facts (:author "alice" :body "Please check this"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-text" 'committed)
    (let* ((receipt (niwa-workspace-inbox-find-receipt workspace connection "ev-text"))
           (session (niwa-workspace-inbox--resolve-session
                     workspace (plist-get receipt :recipient-id)))
           (mail-id (niwa-workspace-inbox--mail-id connection "ev-text"))
           (record (niwa-inbox-test--mailbox-record session mail-id)))
      (should (stringp (plist-get record :payload)))
      (should (string-match-p "alice" (plist-get record :payload)))
      (should (string-match-p "Please check this" (plist-get record :payload)))
      ;; The model's only way to learn which id to call StageReply with.
      (should (string-match-p "ev-text" (plist-get record :payload))))))

(niwa-deftest niwa-workspace-inbox-replay/admitting-without-recipient-waits-for-retry ()
  (niwa-inbox-test--with-workspace
    ;; A crash before the launch primitive ever created a session: nothing
    ;; is committed, so a bare replay (no facts available) must not guess.
    (niwa-workspace-inbox--write-receipt
     workspace (list :connection connection :event-id "ev-mid" :thread-id "th-mid"
                     :recipient-id nil :status 'admitting))
    (niwa-workspace-inbox-replay workspace)
    (should (eq 'admitting (plist-get (niwa-workspace-inbox-find-receipt
                                       workspace connection "ev-mid")
                                      :status)))
    ;; The plugin's own retry, carrying facts again, completes it exactly
    ;; once -- no second session for the same event-id.
    (niwa-workspace-inbox-submit
     workspace connection
     '(:event-id "ev-mid" :thread-id "th-mid" :facts (:author "alice"))
     #'ignore)
    (niwa-inbox-test--await-receipt workspace connection "ev-mid" 'committed)
    (should (niwa-workspace-inbox-route workspace connection "th-mid"))))

(niwa-deftest niwa-workspace-inbox-replay/resumes-intended-task-after-launch-before-binding ()
  (niwa-inbox-test--with-workspace
    (let ((event '(:event-id "crash" :thread-id "thread" :facts (:author "alice")))
          (launch (symbol-function 'niwa-coordination-launch-task))
          reserved ack)
      (cl-letf (((symbol-function 'niwa-coordination-launch-task)
                 (lambda (&rest args)
                   (let ((receipt (niwa-workspace-inbox-find-receipt workspace connection "crash")))
                     (should (eq 'admitting (plist-get receipt :status)))
                     (setq reserved (plist-get receipt :recipient-id))
                     (should (equal reserved (nth 3 args))))
                   (apply launch args)))
                ((symbol-function 'niwa-workspace-inbox--bind)
                 (lambda (&rest _) (error "Interrupted after saving the root"))))
        (should-error (niwa-workspace-inbox-submit workspace connection event
                                                   (lambda (ok) (setq ack ok)))))
      (should reserved)
      (should-not ack)
      (should (equal (list reserved) (plist-get (niwa-coordination--read workspace) :tasks)))
      (should-not (niwa-workspace-inbox-route workspace connection "thread"))
      (niwa-workspace-inbox-replay workspace)
      (niwa-workspace-inbox-submit workspace connection event (lambda (ok) (setq ack ok)))
      (niwa-test--await 5 "Retried launch did not settle" ack)
      (should (equal reserved (niwa-workspace-inbox-route workspace connection "thread")))
      (should (equal (list reserved) (plist-get (niwa-coordination--read workspace) :tasks))))))

;;; Settings widening waits for owner acceptance

(niwa-deftest niwa-workspace-inbox-write-settings/widening-waits-for-acceptance (:quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'draft-only))
    (should (eq 'draft-only
               (plist-get (plist-get (niwa-workspace-inbox-connection-settings
                                      workspace connection)
                                     :outbox)
                          :reply_permission)))
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow))
    ;; Still draft-only: the widening is pending, not applied.
    (should (eq 'draft-only
               (plist-get (plist-get (niwa-workspace-inbox-connection-settings
                                      workspace connection)
                                     :outbox)
                          :reply_permission)))
    (should (niwa-workspace-inbox-pending-settings workspace connection))
    (niwa-workspace-inbox-accept-pending-settings workspace connection)
    (should (eq 'allow
               (plist-get (plist-get (niwa-workspace-inbox-connection-settings
                                      workspace connection)
                                     :outbox)
                          :reply_permission)))))

(niwa-deftest niwa-workspace-inbox-write-settings/rule-level-widening-under-same-ceiling-waits
  (:quiet t :doc "A changed rule's own `:reply_permission' can widen what a thread
bound to it actually gets, even while the connection's bare ceiling never
moves: the ceiling-only comparison the old code used missed exactly this.
Detection must be a durable per-name resolution, not a position or identity
assumption, so this also covers a rule kept at the same name throughout.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'draft-only))))
    (niwa-workspace-inbox--bind workspace connection "th-rulewiden" "sess-x" "r")
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-rulewiden")))
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'allow))))
    ;; Still draft-only: the connection ceiling never changed, but the
    ;; rule's own permission widened, and that alone must still wait.
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-rulewiden")))
    (should (niwa-workspace-inbox-pending-settings workspace connection))
    (niwa-workspace-inbox-accept-pending-settings workspace connection)
    (should (eq 'allow (niwa-workspace-inbox-effective-permission
                       workspace connection "th-rulewiden")))))

(niwa-deftest niwa-workspace-inbox-write-settings/brand-new-rule-applies-immediately
  (:doc "Negative control: introducing a rule CURRENT never named at all,
even one resolving above `draft-only', is not a widening of anything the
owner already had a stance on, and applies at once -- ordinary Inbox
configuration routinely adds and renames rules; gating every addition
would make that unusable.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "new-rule" :when nil :reply_permission 'allow))))
    (should-not (niwa-workspace-inbox-pending-settings workspace connection))
    (should (niwa-workspace-inbox--rule-by-name
            (niwa-workspace-inbox-connection-settings workspace connection)
            "new-rule"))))

(niwa-deftest niwa-workspace-inbox-write-settings/narrowing-applies-immediately
  (:doc "Negative control: a change that only narrows -- here, a rule that
used to grant `allow' now grants `draft-only', ceiling unchanged -- is never
gated; it must apply at once, with nothing left pending.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'allow))))
    (niwa-workspace-inbox--bind workspace connection "th-narrow" "sess-x" "r")
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "r" :when nil :reply_permission 'draft-only))))
    (should-not (niwa-workspace-inbox-pending-settings workspace connection))
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                            workspace connection "th-narrow")))))

;;; Description refresh: explicit owner overrides as data, not inferred

(niwa-deftest niwa-workspace-inbox-refresh-settings/preserves-sibling-inbox-keys
  (:doc "A refresh must not rebuild `:inbox'/`:outbox' from just the two
keys it merges: `:close_when' and `:inactivity_seconds' sitting alongside
`:start_rules' in NEW-DEFAULTS have to survive untouched, or every
refresh would silently disable an active close rule and inactivity
release.")
  (niwa-inbox-test--with-workspace
    (let ((new-defaults
           (list :outbox (list :reply_permission 'draft-only)
                 :inbox (list :start_rules
                              (list (list :name "alice-rule" :when '(:author "alice")
                                          :reply_permission 'inherit))
                              :close_when (list :kind "deleted")
                              :inactivity_seconds 900))))
      (niwa-workspace-inbox-refresh-settings workspace connection new-defaults)
      (let ((merged (niwa-workspace-inbox-connection-settings workspace connection)))
        (should (equal (list :kind "deleted")
                      (plist-get (plist-get merged :inbox) :close_when)))
        (should (= 900 (plist-get (plist-get merged :inbox) :inactivity_seconds)))))))

(niwa-deftest niwa-workspace-inbox-refresh-settings/explicit-override-survives-same-value-as-default
  (:doc "Negative control: the owner picking exactly the same value a
default already has is still an override that must outlive a later
refresh whose default for that rule changes -- never inferred from a
value difference against whatever the default used to be.")
  (niwa-inbox-test--with-workspace
    (let* ((rule-allow (list :name "alice-rule" :when '(:author "alice")
                             :reply_permission 'allow))
           (defaults-1 (list :outbox (list :reply_permission 'allow)
                             :inbox (list :start_rules (list rule-allow))))
           (overrides (list :inbox (list :start_rules (list rule-allow)))))
      (niwa-workspace-inbox-refresh-settings workspace connection defaults-1 overrides)
      (should (eq 'allow (niwa-workspace-inbox-effective-permission
                         workspace connection nil)))
      ;; A later refresh narrows the *default* for this rule; the owner's
      ;; retained override (never resupplied) must still win.
      (let ((defaults-2 (list :outbox (list :reply_permission 'allow)
                              :inbox (list :start_rules
                                          (list (list :name "alice-rule"
                                                      :when '(:author "alice")
                                                      :reply_permission 'draft-only))))))
        (niwa-workspace-inbox-refresh-settings workspace connection defaults-2)
        (should (equal rule-allow
                      (niwa-workspace-inbox--rule-by-name
                       (niwa-workspace-inbox-connection-settings workspace connection)
                       "alice-rule")))))))

(niwa-deftest niwa-workspace-inbox-refresh-settings/conflicting-override-leaves-settings-intact
  (:doc "A removed override target flags a conflict without changing active settings.")
  (niwa-inbox-test--with-workspace
    (let* ((rule '(:name "retired-rule" :when (:author "fixture") :reply_permission draft-only))
           (overrides (list :inbox (list :start_rules (list rule))))
           (original (list :outbox '(:reply_permission allow)
                           :inbox (list :start_rules (list rule))))
           (new-defaults '(:outbox (:reply_permission draft-only) :inbox (:start_rules nil)))
           warnings)
      (niwa-workspace-inbox-write-settings workspace connection original :overrides overrides)
      (cl-letf (((symbol-function 'display-warning)
                (lambda (_type msg &rest _) (push msg warnings))))
        (niwa-workspace-inbox-refresh-settings workspace connection new-defaults))
      (should (cl-some (lambda (w) (string-match-p "retired-rule" w)) warnings))
      (should (equal original (niwa-workspace-inbox-connection-settings workspace connection)))
      (should-not (niwa-workspace-inbox-pending-settings workspace connection)))))

(niwa-deftest niwa-workspace-inbox-refresh-settings/new-default-rule-waits-for-acceptance
  (:quiet t :doc "A brand-new rule introduced only by the plugin's own refreshed
defaults -- nobody's explicit override -- was reviewed by no one, so it
must wait for owner acceptance like any other widening, even though the
connection ceiling never moves and the generic widening check
deliberately ignores brand-new rule names on an ordinary direct write.")
  (niwa-inbox-test--with-workspace
    (let ((new-defaults (list :outbox (list :reply_permission 'allow)
                              :inbox (list :start_rules
                                          (list (list :name "alice-rule"
                                                      :when '(:author "alice")
                                                      :reply_permission 'inherit)
                                                (list :name "unreviewed-new"
                                                      :when nil
                                                      :reply_permission 'allow))))))
      (niwa-workspace-inbox-refresh-settings workspace connection new-defaults)
      (should (niwa-workspace-inbox-pending-settings workspace connection))
      (should-not (niwa-workspace-inbox--rule-by-name
                  (niwa-workspace-inbox-connection-settings workspace connection)
                  "unreviewed-new"))
      (niwa-workspace-inbox-accept-pending-settings workspace connection)
      (should (niwa-workspace-inbox--rule-by-name
              (niwa-workspace-inbox-connection-settings workspace connection)
              "unreviewed-new")))))

(niwa-deftest niwa-workspace-inbox-refresh-settings/owner-authored-new-rule-applies-immediately
  (:doc "Negative control: the same brand-new rule, but this time named in
the owner's own explicit OWNER-OVERRIDES, is the owner's own reviewed
choice and applies at once, exactly like a direct settings write would.")
  (niwa-inbox-test--with-workspace
    (let* ((new-rule (list :name "owner-new" :when nil :reply_permission 'allow))
           (new-defaults (list :outbox (list :reply_permission 'allow)
                               :inbox (list :start_rules
                                           (list (list :name "alice-rule"
                                                       :when '(:author "alice")
                                                       :reply_permission 'inherit)
                                                 new-rule))))
           (overrides (list :inbox (list :start_rules (list new-rule)))))
      (niwa-workspace-inbox-refresh-settings workspace connection new-defaults overrides)
      (should-not (niwa-workspace-inbox-pending-settings workspace connection))
      (should (niwa-workspace-inbox--rule-by-name
              (niwa-workspace-inbox-connection-settings workspace connection)
              "owner-new")))))

(niwa-deftest niwa-workspace-inbox-accept-pending-settings/retains-overrides-through-acceptance
  (:quiet t :doc "Accepting a pending refreshed revision must not lose the
explicit override set that refresh stored alongside it: a later refresh
with no OWNER-OVERRIDES argument must still reuse it.")
  (niwa-inbox-test--with-workspace
    (let* ((rule-allow (list :name "alice-rule" :when '(:author "alice")
                             :reply_permission 'allow))
           (overrides (list :inbox (list :start_rules (list rule-allow))))
           ;; Ceiling widens draft-only -> allow, so this refresh waits.
           (defaults-1 (list :outbox (list :reply_permission 'allow)
                             :inbox (list :start_rules (list rule-allow)))))
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-test--settings connection 'draft-only))
      (niwa-workspace-inbox-refresh-settings workspace connection defaults-1 overrides)
      (should (niwa-workspace-inbox-pending-settings workspace connection))
      (niwa-workspace-inbox-accept-pending-settings workspace connection)
      ;; Now refresh again with a narrower default for the rule and no
      ;; overrides argument: the retained override must still win.
      (let ((defaults-2 (list :outbox (list :reply_permission 'allow)
                              :inbox (list :start_rules
                                          (list (list :name "alice-rule"
                                                      :when '(:author "alice")
                                                      :reply_permission 'draft-only))))))
        (niwa-workspace-inbox-refresh-settings workspace connection defaults-2)
        (should (equal rule-allow
                      (niwa-workspace-inbox--rule-by-name
                       (niwa-workspace-inbox-connection-settings workspace connection)
                       "alice-rule")))))))

;;; Sample match: a side-effect-free dry run

(niwa-deftest niwa-workspace-inbox-sample-match/returns-matched-rule-and-permission ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'allow
      (list (list :name "bug" :when '(:kind "bug") :reply_permission 'inherit)
            (list :name "other" :when nil :reply_permission 'draft-only))))
    (should (equal '(:rule "bug" :permission allow)
                   (niwa-workspace-inbox-sample-match
                    workspace connection '(:kind "bug" :author "alice"))))))

(niwa-deftest niwa-workspace-inbox-sample-match/no-side-effects
  (:doc "A sample match never admits an event, starts a task, writes a
receipt or touches routing: only the connection's own settings are read.")
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'allow nil))
    (niwa-workspace-inbox-sample-match workspace connection '(:author "alice"))
    (should-not (plist-get (niwa-workspace-inbox--read workspace) :receipts))
    (should-not (plist-get (niwa-workspace-inbox--read workspace) :routing))))

(niwa-deftest niwa-workspace-inbox-sample-match/unreadable-settings-fails-closed ()
  (niwa-inbox-test--with-workspace
    (let ((file (niwa-workspace-inbox--settings-file workspace)))
      (make-directory (file-name-directory file) t)
      (with-temp-file file (insert "(:connections (:connection \"x\"")))
    (should (equal '(:rule nil :permission draft-only)
                   (niwa-workspace-inbox-sample-match
                    workspace connection '(:author "alice"))))))

;;; Real engine-seam kill: mid-turn interruption never duplicates the admit

(niwa-deftest niwa-workspace-inbox-submit/real-gptel-kill-mid-turn-does-not-repeat
  (:doc "Kill the real curl subprocess the dispatched task's own turn opens -- the
controlled engine seam -- after a real local server has actually accepted its
connection but before any response.  The Inbox's receipt/ack layer never
depended on that turn settling, so a same-event-id retry afterwards finds
`committed' and neither redispatches nor re-enqueues; no synthetic status is
written anywhere in this test.")
  (niwa-inbox-test--with-workspace
    (let (accepted server-process port curl-process)
      (setq server-process
            (make-network-process
             :name "niwa-inbox-test-kill-server" :server t :host 'local :service t
             :filter (lambda (proc _s) (setq accepted proc))))
      (setq port (let ((contact (process-contact server-process :local)))
                  (aref contact (1- (length contact)))))
      (unwind-protect
          (let* ((backend (gptel-make-openai "recording-kill-test"
                                             :host (format "127.0.0.1:%d" port)
                                             :protocol "http" :stream nil
                                             :key "CREDENTIAL-SENTINEL-kill"
                                             :models '(co-main)))
                 acked)
            (niwa-workspace-inbox-submit
             workspace connection
             '(:event-id "ev-kill" :thread-id "th-kill" :facts (:author "alice"))
             (lambda (ok) (setq acked ok)))
            (niwa-inbox-test--await-receipt workspace connection "ev-kill" 'committed)
            (should (eq t acked))
            (let* ((task-id (niwa-workspace-inbox-route workspace connection "th-kill"))
                   (buffer (cadr (niwa-workspace-inbox-session-status workspace task-id))))
              ;; gptel kills its current prompt buffer before entering WAIT.
              ;; Start the real curl from the request buffer, not the fallback
              ;; buffer, which can still point at an earlier test's temp root.
              (cl-letf (((symbol-function 'gptel-curl-get-response)
                        (lambda (fsm)
                          (with-current-buffer (plist-get (gptel-fsm-info fsm) :buffer)
                            (funcall niwa-inbox-test--real-gptel-curl-get-response fsm)))))
                (with-current-buffer buffer
                  (let ((gptel-backend backend) (gptel-model 'co-main)
                        (gptel-use-curl t)
                        ;; A genuine local loopback server, never a real
                        ;; provider: the sanctioned escape hatch for exactly
                        ;; this case (see `niwa-test-allow-provider-requests').
                        (niwa-test-allow-provider-requests t))
                    (gptel-request "Simulated inbox turn" :buffer buffer :stream nil
                                   :callback #'ignore))))
              (niwa-test--await 5 "The server never accepted the real connection"
                (process-live-p accepted))
              (setq curl-process (get-process "gptel-curl"))
              (should curl-process)
              ;; Real SIGKILL on the real engine subprocess -- not a status
              ;; write, not a stubbed callback.
              (signal-process curl-process 'KILL)
              (niwa-test--await 5 "The accepted connection is still alive"
                (not (process-live-p curl-process)))
              ;; A later resubmission of the very same event-id, after the
              ;; engine's own connection was killed mid-flight, is settled
              ;; from evidence already on disk -- not re-dispatched.
              (let ((before (length (plist-get (niwa-workspace-inbox--read workspace) :receipts)))
                    (acked2 nil))
                (niwa-workspace-inbox-submit
                 workspace connection
                 '(:event-id "ev-kill" :thread-id "th-kill" :facts (:author "alice"))
                 (lambda (ok) (setq acked2 ok)))
                (should (eq t acked2))
                (should (= before (length (plist-get (niwa-workspace-inbox--read workspace)
                                                     :receipts)))))))
        (when (and accepted (process-live-p accepted)) (delete-process accepted))
        (when (process-live-p server-process) (delete-process server-process))
        ;; Let Emacs's process machinery actually reap the deleted server
        ;; and connection before the harness's leak check inspects them.
        (accept-process-output nil 0.1)))))

;;; Persistence: a tight ambient print-length/print-level never truncates

(niwa-deftest niwa-workspace-inbox--write/survives-ambient-print-truncation
  (:doc "Writing Inbox state and connection settings round-trips in full
under a tight ambient `print-length'/`print-level' -- the hand-rolled
`prin1'-based writers this now goes through `niwa--write-private-data-file'
instead of bound neither, so a caller's own dynamic binding (or a global
customization) could otherwise silently truncate a receipt or rule on
disk.")
  (let* ((root (make-temp-file "niwa-inbox-persist-" t))
         (workspace (niwa-workspace-get-or-create 'project root root "persist"))
         (receipts (mapcar (lambda (n)
                             (list :connection "c" :event-id (format "ev-%02d" n)
                                   :status 'committed :recipient-id (format "s-%d" n)))
                           (number-sequence 1 40)))
         (settings (list :outbox (list :reply_permission 'allow)
                        :inbox (list :start_rules
                                     (mapcar (lambda (n)
                                               (list :name (format "rule-%d" n)
                                                     :when (list :author (format "a-%d" n))
                                                     :reply_permission 'inherit))
                                             (number-sequence 1 10))))))
    (unwind-protect
        (let ((print-length 2) (print-level 2))
          (niwa-workspace-inbox--write workspace (list :receipts receipts :routing nil))
          (should (equal receipts (plist-get (niwa-workspace-inbox--read workspace) :receipts)))
          (niwa-workspace-inbox--settings-write-all
           workspace (list (list :connection "c" :settings settings)))
          (should (equal settings
                        (plist-get (car (niwa-workspace-inbox--settings-read-all workspace))
                                   :settings))))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/dropped-mail
  (:quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((buffer (niwa-coordination-chat workspace))
           (session (buffer-local-value 'niwa--session buffer))
           (id (niwa-workspace-inbox--mail-id connection "dropped"))
           (text "DROPPED-INBOX-MAIL")
           (data (list :messages []))
           (info (list :buffer (and ,live buffer) :data data)))
      (niwa-workspace-inbox-submit
       workspace connection '(:event-id "dropped" :thread-id "thread" :facts (:author "bob"))
       #'ignore)
      (niwa-inbox-test--await-receipt workspace connection "dropped" 'no-match)
      (niwa-agent-control-enqueue-session-mail
       session (list :id id :type 'REQUEST :sender (concat "/inbox/" connection)
                     :recipient "/root" :payload text
                     :meta (list :connection connection :event-id "dropped")) nil)
      (should (niwa-inbox-test--mailbox-record session id))
      (if (eq ,engine 'acp)
          (let ((request (niwa-request--create :session session)))
            (setf (niwa-engine-info request) info)
            (should-not (string-search text (or (niwa-claude-code-context-prepare request t) ""))))
        (let ((fsm (gptel-make-fsm :info info)))
          (if ,live
              (niwa-tools--handle-message-inject fsm)
            ;; gptel normally gets its session from the live buffer. Supply
            ;; it explicitly to probe uptake even if the buffer is absent.
            (cl-letf (((symbol-function 'niwa-tools--context-for) (lambda (_) session))
                      ((symbol-function 'niwa-tools--insert-session-injected-prompt) #'always))
              (niwa-tools--handle-message-inject fsm)))
          (should (equal [] (plist-get data :messages)))))))
  (engine live)
  :doc "gptel with a live buffer"
  'gptel t
  :doc "gptel without a live buffer"
  'gptel nil
  :doc "ACP with a live buffer"
  'acp t
  :doc "ACP without a live buffer"
  'acp nil)

(defun niwa-inbox-test--hook-request (workspace connection sizes &rest event-ids)
  "Return (SESSION REQUEST . RECORDS) for Inbox mail on one thread.
WORKSPACE and CONNECTION name the Inbox.  SIZES are the body lengths of
EVENT-IDS, which must be unread when the ACP hook first sees them."
  ;; The gptel transport stub records the payload only after mail is claimed.
  ;; Hold the automatic wake, not intake, while preparing the ACP request.
  (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event) #'ignore))
    (cl-mapc (lambda (id size)
               (niwa-workspace-inbox-submit
                workspace connection
                `(:event-id ,id :thread-id "th-hook"
                  :facts (:author "alice" :body ,(make-string size ?x)))
                #'ignore)
               (niwa-inbox-test--await-receipt workspace connection id 'committed))
             event-ids sizes))
  (should-not niwa-coordination-test--payloads)
  (let* ((session (niwa-workspace-inbox--resolve-session
                   workspace (niwa-workspace-inbox-route workspace connection "th-hook")))
         (buffer (niwa-session-root-buffer session))
         (request (with-current-buffer buffer (niwa-request-begin session)))
         (records (niwa-tools--mailbox-new-messages session buffer t)))
    (should (equal event-ids (mapcar (lambda (record) (plist-get (plist-get record :meta) :event-id))
                                    records)))
    (dolist (id event-ids)
      (should-not (plist-get (niwa-workspace-inbox-find-receipt workspace connection id) :attempted)))
    (setf (niwa-engine-info request) (list :buffer buffer))
    (cons session (cons request records))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/hook-leftover-is-claimed-only-when-selected
  (:doc "ACP's hook batch emits only what fits; mail it leaves behind must not
be claimed (and so later retired as interrupted) before it is ever emitted.")
  (niwa-inbox-test--with-workspace
    (pcase-let* ((`(,session ,request ,first ,second)
                  (niwa-inbox-test--hook-request
                   workspace connection '(300 3900) "ev-hook-1" "ev-hook-2"))
                 (attempted (lambda (id)
                              (plist-get (niwa-workspace-inbox-find-receipt
                                          workspace connection id)
                                         :attempted))))
      ;; The turn's context (about 9,000 units) leaves room for the 300-character
      ;; message only; the 3,900-character one (within the 4,000 cap) overflows.
      (should (niwa-claude-code-context-prepare request))
      (should (equal (list first)
                     (plist-get (plist-get (niwa-engine-info request)
                                           :niwa-claude-context-pending)
                                :messages)))
      (should (funcall attempted "ev-hook-1"))
      (should-not (funcall attempted "ev-hook-2"))
      ;; The first batch is received; the leftover is still eligible next round.
      (niwa-agent-control-acknowledge-mail session (list first))
      (setf (niwa-engine-info request)
            (plist-put (niwa-engine-info request) :niwa-claude-context-pending nil))
      (should (niwa-claude-code-context-prepare request))
      (should (equal (list second)
                     (plist-get (plist-get (niwa-engine-info request)
                                           :niwa-claude-context-pending)
                                :messages)))
      (should (funcall attempted "ev-hook-2"))
      (should-not (plist-get (niwa-workspace-inbox-find-receipt
                              workspace connection "ev-hook-2")
                             :interrupted)))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/hook-claim-failure-fails-closed ()
  (niwa-inbox-test--with-workspace
    (pcase-let* ((`(,session ,request ,record)
                  (niwa-inbox-test--hook-request
                   workspace connection '(100) "ev-hook-fail"))
                 (writes nil))
      (cl-letf (((symbol-function 'niwa-workspace-inbox--write-receipt)
                 (lambda (_workspace receipt)
                   (push (list (plist-get receipt :event-id) (plist-get receipt :attempted)) writes)
                   (error "Receipt write failed"))))
        (should-error (niwa-claude-code-context-prepare request) :type 'error))
      (should (equal '(("ev-hook-fail" t)) writes))
      (should-not payloads)
      (should-not (plist-get (niwa-engine-info request) :niwa-claude-context-pending))
      (should-not (plist-get (niwa-workspace-inbox-find-receipt
                              workspace connection "ev-hook-fail")
                             :attempted))
      (should (equal (list record) (niwa-agent-control-context-mailbox session))))))

(niwa-deftest niwa-workspace-inbox-claim-dispatch/mid-turn-hook-holds-released-mail (:quiet t)
  (niwa-inbox-test--with-workspace
    (pcase-let ((`(,session ,request ,first ,queued)
                 (niwa-inbox-test--hook-request workspace connection '(300 3900) "first" "later")))
      (should (eq request (buffer-local-value 'niwa--current-request
                                                  (niwa-session-root-buffer session))))
      (should (niwa-claude-code-context-prepare request))
      (should (equal (list first)
                     (plist-get (plist-get (niwa-engine-info request) :niwa-claude-context-pending) :messages)))
      (niwa-agent-control-acknowledge-mail session (list first))
      (setf (niwa-engine-info request)
            (plist-put (niwa-engine-info request) :niwa-claude-context-pending nil))
      (niwa-workspace-inbox-release workspace connection "th-hook")
      (let (ack)
        (niwa-agent-control-enqueue-session-mail
         session '(:type REPORT :id "owner-report" :sender "/other-root"
                         :recipient "/root" :payload "Report for the owner.")
         (lambda (ok error) (setq ack (list ok error))))
        (niwa-test--await 5 "Report publication was not acknowledged"
          ack)
        (should (equal ack '(t nil))))
      (niwa-test--await 5 "Committed owner report was not marked to wake"
        (plist-get (niwa-agent-control-session-mail-record session "owner-report") :wake))
      (should (niwa-claude-code-context-prepare request))
      (let ((batch (plist-get (niwa-engine-info request) :niwa-claude-context-pending)))
        (should (equal '("owner-report")
                       (mapcar (lambda (record) (plist-get record :id)) (plist-get batch :messages)))))
      (should (memq queued (niwa-agent-control-context-mailbox session)))
      (should-not (plist-get queued :wake))
      (should-not (plist-get (niwa-workspace-inbox-find-receipt workspace connection "later") :attempted)))))

(defun niwa-inbox-test--lose-wake (workspace connection event-id)
  "Submit EVENT-ID on CONNECTION in WORKSPACE; return its recipient session.
Call `niwa-inbox-test--undispatch' afterwards, once no fixture turn can run."
  (niwa-workspace-inbox-submit
   workspace connection
   `(:event-id ,event-id :thread-id ,(concat "th-" event-id) :facts (:author "alice"))
   #'ignore)
  (niwa-inbox-test--await-receipt workspace connection event-id 'committed)
  (niwa-workspace-inbox--resolve-session
   workspace (plist-get (niwa-workspace-inbox-find-receipt workspace connection event-id)
                        :recipient-id)))

(defun niwa-inbox-test--undispatch (workspace session connection event-id)
  "Model a kill after the source ACK and before the wake for EVENT-ID.
WORKSPACE, SESSION and CONNECTION locate its receipt and mail.  The fixture's cut-off launch turn claims the mail (`:attempted') and marks it
to wake; a real kill before the wake leaves neither."
  (let ((receipt (copy-sequence (niwa-workspace-inbox-find-receipt
                                 workspace connection event-id))))
    (plist-put receipt :attempted nil)
    (niwa-workspace-inbox--write-receipt workspace receipt))
  (plist-put (niwa-inbox-test--mailbox-record
              session (niwa-workspace-inbox--mail-id connection event-id))
             :wake nil)
  (should-not (niwa-agent-control-wake-pending-p session)))

(niwa-deftest niwa-workspace-inbox-startup/re-acks-then-wakes-committed-unread-mail
  (:doc "A kill after the source ACK strands durable unread mail once the source
stops retrying.  Production startup re-emits the ACK through its own adapter
before it offers the wake.")
  (niwa-inbox-test--with-workspace
    (let* ((session (niwa-inbox-test--lose-wake workspace connection "ev-post-ack"))
           (order nil))
      (niwa-inbox-test--undispatch workspace session connection "ev-post-ack")
      (cl-letf* ((receive (symbol-function 'niwa-connector--ack))
                 (offer (symbol-function 'niwa-workspace-inbox--reoffer))
                 ;; The real handshake pumps timers; hold consumption, not the mark.
                 ((symbol-function 'niwa-pending-inputs--run-event-wake) #'ignore)
                 ((symbol-function 'niwa-connector--ack)
                  (lambda (instance process event-id)
                    (push (list 'ack event-id) order)
                    (funcall receive instance process event-id)))
                 ((symbol-function 'niwa-workspace-inbox--reoffer)
                  (lambda (&rest args)
                    (push (list 'wake (nth 2 args)) order)
                    (apply offer args))))
        (let ((instance (niwa-recording-test--start workspace connection)))
          (niwa-test--await 5 "Connector did not receive the replayed acknowledgement"
            (equal '("ev-post-ack") (niwa-recording-test--received instance)))))
      (should (equal '((ack "ev-post-ack") (wake "ev-post-ack")) (reverse order)))
      (should (niwa-agent-control-wake-pending-p session)))))

(niwa-deftest niwa-workspace-inbox-startup/is-scoped-to-its-connection ()
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox--write-receipt
     workspace (list :connection "recording-02" :event-id "ev-other" :thread-id "th"
                     :recipient-id "ghost" :status 'committed))
    (let (resolved)
      (cl-letf* ((resolve (symbol-function 'niwa-workspace-inbox--resolve-session))
                 ((symbol-function 'niwa-workspace-inbox--resolve-session)
                  (lambda (ws id) (push id resolved) (funcall resolve ws id))))
        (should-not (niwa-recording-test--received
                     (niwa-recording-test--start workspace connection))))
      (should-not resolved))))

(niwa-deftest niwa-workspace-inbox-startup/retires-attempted-unread-but-skips-consumed-mail
  (:quiet t)
  (niwa-inbox-test--with-workspace
    ;; The attempted session is created last: no await follows, so no fixture
    ;; launch turn can render and consume its mail before it is published.
    (let* ((consumed (niwa-inbox-test--lose-wake workspace connection "ev-consumed"))
           (attempted (niwa-inbox-test--lose-wake workspace connection "ev-dispatched"))
           (attempted-id (niwa-session-session-id attempted))
           (consumed-id (niwa-session-session-id consumed))
           resumed adapter)
      (niwa-inbox-test--undispatch workspace attempted connection "ev-dispatched")
      (niwa-inbox-test--undispatch workspace consumed connection "ev-consumed")
      (let ((receipt (niwa-workspace-inbox-find-receipt
                      workspace connection "ev-dispatched")))
        (niwa-workspace-inbox--write-receipt
         workspace (plist-put (copy-sequence receipt) :attempted t)))
      (niwa-agent-control-acknowledge-mail
       consumed (list (niwa-inbox-test--mailbox-record
                       consumed (niwa-workspace-inbox--mail-id connection "ev-consumed"))))
      (dolist (session (list attempted consumed))
        (let ((buffer (niwa-session-root-buffer session)))
          (niwa-session-artifacts-save session buffer nil t)
          (test-niwa-session-persistence--release-and-kill buffer session)))
      ;; Cold evidence, before startup: the attempted mail is published unread
      ;; and the consumed one is not.
      (should (equal (list (niwa-workspace-inbox--mail-id connection "ev-dispatched"))
                     (niwa-session-persistence-published-unread-mail-ids
                      workspace attempted-id)))
      (should-not (niwa-session-persistence-published-unread-mail-ids
                   workspace consumed-id))
      (cl-letf* ((resolve (symbol-function 'niwa-workspace-inbox--resolve-session))
                 ((symbol-function 'niwa-workspace-inbox--resolve-session)
                  (lambda (ws id) (push id resumed) (funcall resolve ws id))))
        (setq adapter (niwa-recording-test--start workspace connection)))
      (should (equal (list attempted-id) resumed))
      (should-not (niwa-session-control-transfer-root-buffer-for-id consumed-id))
      (niwa-test--await 5 "The restarted connector never received the durable ack"
        (equal '("ev-dispatched") (niwa-recording-test--received adapter)))
      (should (plist-get (niwa-workspace-inbox-find-receipt workspace connection "ev-dispatched")
                         :interrupted))
      (should-not (niwa-agent-control-wake-pending-p
                   (niwa-workspace-inbox--resolve-session workspace attempted-id))))))

(provide 'test-niwa-workspace-inbox)
;;; test-niwa-workspace-inbox.el ends here
