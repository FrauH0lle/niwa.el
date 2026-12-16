;;; test-niwa-workspace-outbox.el --- Workspace Outbox behavioral tests -*- lexical-binding: t -*-

;;; Commentary:
;; Stage, authorize, and deliver through a real connector process.  Also
;; exercise A8 and revocation without changing core grant and binding rules.

;;; Code:

(require 'niwa-workspace-inbox)
(require 'niwa-workspace)
(require 'niwa-workspace-outbox)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(defmacro niwa-outbox-test--with-workspace (&rest body)
  "Run BODY with a ready connector, not registered for implicit delivery."
  (declare (indent 0) (debug t))
  `(niwa-inbox-test--with-workspace
     (let ((adapter (niwa-recording-test--start workspace connection)))
       (niwa-workspace-outbox-unregister-adapter workspace connection adapter)
       ,@body)))

(defun niwa-outbox-test--setup-bound-thread (workspace connection thread-id session-id)
  "Write a routing entry in WORKSPACE binding CONNECTION + THREAD-ID to SESSION-ID."
  (niwa-workspace-inbox--bind workspace connection thread-id session-id))

(defun niwa-outbox-test--stage (workspace connection event-ref text session-id thread-id)
  "Stage EVENT-REF's send record in WORKSPACE for CONNECTION and return it."
  (niwa-workspace-outbox-stage workspace connection event-ref text session-id thread-id))

;;; Stage and send (allow permission)

(niwa-deftest niwa-workspace-outbox-stage/persists-before-delivery ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-s1" "sess-s1")
    (let ((record (niwa-outbox-test--stage workspace connection "ev-s1" "Hello"
                                           "sess-s1" "th-s1")))
      (should (plist-get record :id))
      (should (eq 'staged (plist-get record :status))))))

(niwa-deftest niwa-workspace-outbox-deliver/sends-and-marks-sent ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-d1" "sess-d1")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-d1" "Reply text"
                                            "sess-d1" "th-d1"))
           (send-id (plist-get record :id)))
      (niwa-workspace-outbox-deliver workspace send-id adapter)
      (niwa-test--await 5 "Connector send did not settle"
        (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status))))))

(niwa-deftest niwa-workspace-outbox-deliver/no-send-when-draft-only ()
  (niwa-outbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'draft-only))
    (niwa-outbox-test--setup-bound-thread workspace connection "th-dro" "sess-dro")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-dro" "Draft text"
                                            "sess-dro" "th-dro"))
           (send-id (plist-get record :id)))
      (should (eq 'draft-only (plist-get record :status)))
      (should-error (niwa-workspace-outbox-deliver workspace send-id adapter)))))

(niwa-deftest niwa-workspace-outbox-stage/approved-widening-does-not-upgrade-old-draft
  (:quiet t :doc "An owner's later acceptance of a pending draft-only -> allow
widening must never retroactively upgrade a draft already staged under
the old, narrower ceiling: the record stays `draft-only' and undeliverable
forever, exactly as the Outbox file commentary promises.  Only a fresh
`niwa-workspace-outbox-stage' call, made after acceptance, re-derives
`staged' from the now-current permission.")
  (niwa-outbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'draft-only))
    (niwa-outbox-test--setup-bound-thread workspace connection "th-upgrade" "sess-upgrade")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-upgrade" "Draft text"
                                            "sess-upgrade" "th-upgrade"))
           (send-id (plist-get record :id)))
      (should (eq 'draft-only (plist-get record :status)))
      ;; The owner widens the connection to `allow'; this is gated pending.
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-test--settings connection 'allow))
      (should (niwa-workspace-inbox-pending-settings workspace connection))
      (with-current-buffer (niwa-coordination-chat workspace)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt choices &rest _)
                     (should (equal (list connection) choices))
                     connection))
                  ((symbol-function 'yes-or-no-p) (lambda (_prompt) nil)))
          (should-error (call-interactively #'niwa-workspace-inbox-accept-pending-settings)
                        :type 'user-error)
          (should (niwa-workspace-inbox-pending-settings workspace connection)))
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) connection))
                  ((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
          (call-interactively #'niwa-workspace-inbox-accept-pending-settings)))
      (should (eq 'allow (niwa-workspace-inbox-effective-permission
                         workspace connection "th-upgrade")))
      ;; The already-staged draft is untouched: still `draft-only', still
      ;; refuses delivery through its own original send id.
      (should (eq 'draft-only (plist-get (niwa-workspace-outbox-find-send workspace send-id)
                                         :status)))
      (should-error (niwa-workspace-outbox-deliver workspace send-id adapter))
      ;; A fresh stage of the same event, after acceptance, is a distinct
      ;; record that correctly comes back `staged'.
      (let* ((fresh (niwa-outbox-test--stage workspace connection "ev-upgrade" "Draft text"
                                             "sess-upgrade" "th-upgrade")))
        (should (eq 'staged (plist-get fresh :status)))
        (should-not (equal send-id (plist-get fresh :id)))))))

;;; A8 -- crash after receiver accepts, before this module's own :sent write

(niwa-deftest niwa-workspace-outbox-replay/unknown-when-no-ack-evidence ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-a8a" "sess-a8a")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-a8a" "Post this"
                                            "sess-a8a" "th-a8a"))
           (send-id (plist-get record :id)))
      (niwa-workspace-outbox--update workspace send-id (lambda (s) (plist-put s :status 'sending)))
      (niwa-workspace-outbox-replay workspace adapter)
      (should (eq 'unknown (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status))))))

(niwa-deftest niwa-workspace-outbox-replay/sent-when-ack-evidence-exists ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-a8b" "sess-a8b")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-a8b" "Post this"
                                            "sess-a8b" "th-a8b"))
           (send-id (plist-get record :id)))
      (niwa-workspace-outbox--update workspace send-id (lambda (s) (plist-put s :status 'sending)))
      (niwa-workspace-outbox-write-ack workspace send-id record)
      (niwa-workspace-outbox-replay workspace adapter)
      (should (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status))))))

(niwa-deftest niwa-workspace-outbox-replay/does-not-resend-unknown ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-nou" "sess-nou")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-nou" "Once only"
                                            "sess-nou" "th-nou"))
           (send-id (plist-get record :id)))
      (niwa-workspace-outbox--update workspace send-id (lambda (s) (plist-put s :status 'unknown)))
      (niwa-workspace-outbox-replay workspace adapter)
      (niwa-workspace-outbox-replay workspace adapter)
      (should (eq 'unknown (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status)))
      (should (null (niwa-recording-test--posts adapter))))))

(niwa-deftest niwa-workspace-outbox-deliver/send-after-adapter-accepts-before-receipt ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-a8r" "sess-a8r")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-a8r" "Real post"
                                            "sess-a8r" "th-a8r"))
           (send-id (plist-get record :id)))
      ;; Lose only the callback, after the real bridge records receiver evidence.
      (cl-letf* ((send (symbol-function 'niwa-workspace-adapter-send))
                 ((symbol-function 'niwa-workspace-adapter-send)
                  (lambda (target draft _callback) (funcall send target draft #'ignore))))
        (niwa-workspace-outbox-deliver workspace send-id adapter))
      (niwa-test--await 5 "Connector did not persist its acceptance"
        (niwa-workspace-outbox--ack-exists-p workspace send-id))
      (should (eq 'sending (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status)))
      (niwa-workspace-outbox-replay workspace adapter)
      (should (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status)))
      (should (= 1 (length (niwa-recording-test--posts adapter)))))))

;;; Gone destination: a receiver's own terminal "no longer exists", distinct
;;; from a merely missing/unknown delivery outcome

(niwa-deftest niwa-workspace-outbox-deliver/receiver-declares-destination-gone
  (:doc "A receiver's own definitive, terminal \"this destination no
longer exists\" is reported as `gone', with the record's exact text
preserved -- not conflated with an ordinary missing-evidence
`unknown'.")
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "gone" "sess-gone")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-gone" "Exact original text"
                                            "sess-gone" "gone"))
           (send-id (plist-get record :id)))
      (niwa-workspace-outbox-deliver workspace send-id adapter)
      (niwa-test--await 5 "Gone result did not settle"
        (eq 'gone (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status)))
      (let ((final (niwa-workspace-outbox-find-send workspace send-id)))
        (should (eq 'gone (plist-get final :status)))
        (should (equal "Exact original text" (plist-get final :text))))
      (should (niwa-workspace-outbox-gone-p workspace connection "gone")))))

(niwa-deftest niwa-workspace-outbox-deliver/gone-destination-checked-before-adapter-is-ever-called
  (:doc "An already-confirmed-gone destination short-circuits at delivery:
the adapter must never be invoked again for it.")
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-gone-pre" "sess-gone-pre")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-gone-pre" "Text"
                                            "sess-gone-pre" "th-gone-pre"))
           (send-id (plist-get record :id)))
      ;; Durable gone evidence already exists for this destination, as if an
      ;; earlier send had already confirmed it.
      (niwa-workspace-outbox-write-gone workspace connection "th-gone-pre" record)
      (cl-letf (((symbol-function 'niwa-workspace-adapter-send)
                 (lambda (&rest _) (error "Adapter must not be called"))))
        (niwa-workspace-outbox-deliver workspace send-id adapter))
      (should (eq 'gone (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status))))))

(niwa-deftest niwa-workspace-outbox-replay/gone-evidence-reconciles-a-crash-around-sending
  (:doc "A crash between the adapter confirming a destination gone and
this module's own `:sending' -> `:gone' update is reconciled by replay
from the same durable gone-evidence file the ack-evidence crash window
already uses -- never resent, never misread as merely `unknown'.")
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-gone-crash" "sess-gone-crash")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-gone-crash" "Crash text"
                                            "sess-gone-crash" "th-gone-crash"))
           (send-id (plist-get record :id)))
      (niwa-workspace-outbox--update workspace send-id (lambda (s) (plist-put s :status 'sending)))
      (niwa-workspace-outbox-write-gone workspace connection "th-gone-crash" record)
      (niwa-workspace-outbox-replay workspace adapter)
      (should (eq 'gone (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status)))
      (should (null (niwa-recording-test--posts adapter))))))

(niwa-deftest niwa-workspace-outbox-replay/sending-without-any-evidence-stays-unknown-not-gone
  (:doc "Negative control: `:sending' with neither ack nor gone evidence on
disk is the ordinary missing-evidence `unknown', never misclassified as
a receiver-declared `gone'.")
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-gone-neg" "sess-gone-neg")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-gone-neg" "Text"
                                            "sess-gone-neg" "th-gone-neg"))
           (send-id (plist-get record :id)))
      (niwa-workspace-outbox--update workspace send-id (lambda (s) (plist-put s :status 'sending)))
      (niwa-workspace-outbox-replay workspace adapter)
      (should (eq 'unknown (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status))))))

(niwa-deftest niwa-workspace-outbox--gone-file/distinct-connection-thread-pairs-never-alias
  (:doc "Two genuinely different (connection . thread-id) pairs whose
naive string joins would collide under any lossy separator or character
substitution -- \"a\"+\"b\" vs \"a_b\"; \"a__b\"+\"c\" vs \"a\"+\"b__c\" --
must never resolve to the same evidence file: each pair's own gone state
stays fully independent.")
  (let* ((root (make-temp-file "niwa-outbox-gonefile-" t))
         (workspace (niwa-workspace-get-or-create 'project root root "gonefile")))
    ;; Each written pair carries its OWN distinct send-id: if the two
    ;; colliding-looking pairs actually aliased onto one evidence file, the
    ;; second write would stomp the first's stored send-id.
    (let ((print-length 0) (print-level 0))
      (niwa-workspace-outbox-write-gone workspace "a__b" "c" (list :id "send-for-a__b-c"))
      (niwa-workspace-outbox-write-gone workspace "a" "b__c" (list :id "send-for-a-b__c")))
    (should (equal "send-for-a__b-c" (niwa-workspace-outbox--gone-send-id workspace "a__b" "c")))
    (should (equal "send-for-a-b__c" (niwa-workspace-outbox--gone-send-id workspace "a" "b__c")))
    ;; A separator-substitution collision candidate is equally independent.
    (niwa-workspace-outbox-write-gone workspace "a" "b" (list :id "send-for-a-b"))
    (niwa-workspace-outbox-write-gone workspace "a/b" nil (list :id "send-for-a-slash-b"))
    (should (equal "send-for-a-b" (niwa-workspace-outbox--gone-send-id workspace "a" "b")))
    (should (equal "send-for-a-slash-b" (niwa-workspace-outbox--gone-send-id workspace "a/b" nil)))
    ;; A pair that was never written stays untouched by any of the above.
    (should-not (niwa-workspace-outbox-gone-p workspace "a" "c"))))

(niwa-deftest niwa-workspace-outbox-replay/earlier-accepted-send-unaffected-by-a-later-gone-marker
  (:doc "An earlier send to a destination that already has its OWN
acceptance evidence stays `sent' on replay even once that destination
later becomes gone from a different, later send: the gone marker names
only the later send's own id, so it can never override an earlier
send's own already-settled evidence.  A third, still-uncertain send
with no evidence of its own and a different id than the gone marker
stays `unknown', never guessed as `gone' just because they share a
destination.")
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-coexist" "sess-coexist")
    (let* ((earlier (niwa-outbox-test--stage workspace connection "ev-early" "Earlier"
                                             "sess-coexist" "th-coexist"))
           (earlier-id (plist-get earlier :id))
           (later (niwa-outbox-test--stage workspace connection "ev-later" "Later"
                                           "sess-coexist" "th-coexist"))
           (later-id (plist-get later :id))
           (uncertain (niwa-outbox-test--stage workspace connection "ev-uncertain" "Uncertain"
                                               "sess-coexist" "th-coexist"))
           (uncertain-id (plist-get uncertain :id)))
      ;; Earlier send genuinely completed before the crash window opens.
      (niwa-workspace-outbox-write-ack workspace earlier-id earlier)
      (niwa-workspace-outbox--update workspace earlier-id (lambda (s) (plist-put s :status 'sending)))
      ;; The LATER send is the one the destination's gone marker names.
      (niwa-workspace-outbox-write-gone workspace connection "th-coexist" later)
      (niwa-workspace-outbox--update workspace later-id (lambda (s) (plist-put s :status 'sending)))
      ;; A third, independently uncertain send has neither its own
      ;; acceptance evidence nor is the one the gone marker names.
      (niwa-workspace-outbox--update workspace uncertain-id (lambda (s) (plist-put s :status 'sending)))
      (niwa-workspace-outbox-replay workspace adapter)
      (should (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace earlier-id) :status)))
      (should (eq 'gone (plist-get (niwa-workspace-outbox-find-send workspace later-id) :status)))
      (should (eq 'unknown (plist-get (niwa-workspace-outbox-find-send workspace uncertain-id) :status))))))

;;; Connection startup: a connection-scoped adapter and one recovery pass,
;;; never reaching a different connection's pending work

(niwa-deftest niwa-recording-test--start/never-touches-another-connections-pending-work
  (:quiet t :doc "Starting one connection's recording adapter registers an adapter
scoped to that connection alone and settles only that connection's own
crash-window state: a different connection's own pending `deliver'
Inbox event and `sending' Outbox send are left completely untouched,
and that other connection gets no adapter of its own from this call.")
  (niwa-inbox-test--with-workspace
    (let ((other-connection "other-connection"))
      (niwa-workspace-inbox-write-settings
       workspace other-connection (niwa-recording-test--settings other-connection 'allow))
      ;; This connection has a staged but undelivered Outbox send.
      (niwa-workspace-inbox--bind workspace connection "th-start-mine" "sess-start-mine")
      (let* ((mine (niwa-outbox-test--stage workspace connection "ev-start-mine-out" "Mine"
                                            "sess-start-mine" "th-start-mine"))
             (mine-id (plist-get mine :id)))
        (niwa-workspace-inbox--tx
         workspace other-connection "th-start-other" nil
         (lambda (record)
           (setf (plist-get record :owner) '(:session "sess-start-other" :kind start :lead "ev-start-other"))
           (plist-put record :events '((:event-id "ev-start-other" :epoch 1 :phase deliver
                                        :role start :recipient "sess-start-other")))))
        (let* ((other (niwa-workspace-outbox-stage workspace other-connection "ev-start-other-out"
                                                   "Other" "sess-start-other" "th-start-other"))
               (other-id (plist-get other :id)))
          (niwa-workspace-outbox--update
           workspace other-id (lambda (s) (plist-put s :status 'sending)))
          (niwa-recording-test--start workspace connection)
          ;; This connection's own adapter is registered and reachable.
          (should (niwa-workspace-outbox-adapter workspace connection))
          ;; The other connection gets no adapter at all from this call.
          (should-not (niwa-workspace-outbox-adapter workspace other-connection))
          ;; This connection's own staged send was attempted by the fresh
          ;; recovery pass and delivered.
          (niwa-test--await 5 "Startup did not deliver this connection's staged reply"
            (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace mine-id) :status)))
          (should (eq 'deliver (plist-get (niwa-workspace-inbox-find-receipt
                                          workspace other-connection "ev-start-other")
                                         :phase)))
          (should (eq 'sending (plist-get (niwa-workspace-outbox-find-send workspace other-id)
                                          :status))))))))

;;; Revoke

(niwa-deftest niwa-workspace-outbox-revoke/marks-revoked ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-rv" "sess-rv")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-rv" "To revoke"
                                            "sess-rv" "th-rv"))
           (send-id (plist-get record :id)))
      (niwa-workspace-outbox-revoke workspace send-id)
      (should (eq 'revoked (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status))))))

(niwa-deftest niwa-workspace-outbox-revoke/cannot-revoke-sent ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-nvs" "sess-nvs")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-nvs" "Sent"
                                            "sess-nvs" "th-nvs"))
           (send-id (plist-get record :id)))
      (niwa-workspace-outbox-deliver workspace send-id adapter)
      (should-error (niwa-workspace-outbox-revoke workspace send-id)))))

;;; Binding generation: released and rebound beats a stale send, even to the
;;; very same session-id

(niwa-deftest niwa-workspace-outbox-deliver/revoked-when-binding-changed ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-bc" "sess-A")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-bc" "My reply"
                                            "sess-A" "th-bc"))
           (send-id (plist-get record :id)))
      (niwa-workspace-inbox-release workspace connection "th-bc")
      (niwa-workspace-inbox--bind workspace connection "th-bc" "sess-B")
      (niwa-workspace-outbox-deliver workspace send-id adapter)
      (should (eq 'revoked (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status)))
      (should (null (niwa-recording-test--posts adapter))))))

(niwa-deftest niwa-workspace-outbox-deliver/revoked-when-rebound-to-same-session-id ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-same" "sess-same")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-same" "Stale"
                                            "sess-same" "th-same"))
           (send-id (plist-get record :id)))
      ;; Released, then rebound to the very same session-id: the
      ;; session-id-only check would miss this, the generation check does not.
      (niwa-workspace-inbox-release workspace connection "th-same")
      (niwa-workspace-inbox--bind workspace connection "th-same" "sess-same")
      (niwa-workspace-outbox-deliver workspace send-id adapter)
      (should (eq 'revoked (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status)))
      (should (null (niwa-recording-test--posts adapter))))))

;;; Settings narrowing -> draft-only-narrowed at delivery

(niwa-deftest niwa-workspace-outbox-deliver/narrowed-when-ceiling-changes ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-cn" "sess-cn")
    (let* ((record (niwa-outbox-test--stage workspace connection "ev-cn" "Will be blocked"
                                            "sess-cn" "th-cn"))
           (send-id (plist-get record :id)))
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-test--settings connection 'draft-only))
      (niwa-workspace-outbox-deliver workspace send-id adapter)
      (should (eq 'draft-only-narrowed
                 (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status)))
      (should (null (niwa-recording-test--posts adapter))))))

;;; Wrong destination (no settings for this connection)

(niwa-deftest niwa-workspace-outbox-stage/defaults-to-draft-only-without-settings ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace "unknown-conn" "th-unk" "sess-unk")
    (let ((record (niwa-workspace-outbox-stage workspace "unknown-conn" "ev-unk"
                                               "Some text" "sess-unk" "th-unk")))
      (should (eq 'draft-only (plist-get record :status))))))

;;; Persistence: a tight ambient print-length/print-level never truncates

(niwa-deftest niwa-workspace-outbox--write/survives-ambient-print-truncation
  (:doc "Writing Outbox state and adapter-ack evidence round-trips in full
under a tight ambient `print-length'/`print-level', now that both go
through `niwa--write-private-data-file' instead of a hand-rolled `prin1'
writer that bound neither.")
  (let* ((root (make-temp-file "niwa-outbox-persist-" t))
         (workspace (niwa-workspace-get-or-create 'project root root "persist"))
         (sends (mapcar (lambda (n)
                          (list :id (format "send-%d" n) :text (format "reply body %d" n)
                                :status 'staged :generation n))
                        (number-sequence 1 40)))
         (ack (list :accepted-at "2026-12-05T20:00:00Z"
                    :detail (list :channel "irc" :tags (number-sequence 1 10)))))
    (unwind-protect
        (let ((print-length 2) (print-level 2))
          (niwa-workspace-outbox--write workspace (list :sends sends))
          (should (equal sends (plist-get (niwa-workspace-outbox--read workspace) :sends)))
          (niwa-workspace-outbox-write-ack workspace "send-1" ack)
          (should (equal ack (niwa--read-data-file
                              (niwa-workspace-outbox--ack-file workspace "send-1")))))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

;;; Reviewed replies: one exact approval under an explicit policy

(defun niwa-outbox-test--reviewed (workspace connection adapter &optional register)
  "Make CONNECTION reviewed-only in WORKSPACE, optionally REGISTER ADAPTER."
  (when register (niwa-workspace-outbox-register-adapter workspace connection adapter))
  (niwa-workspace-inbox-write-settings
   workspace connection (niwa-recording-test--settings connection 'reviewed)))

(defun niwa-outbox-test--status (workspace send)
  "Return SEND's current status in WORKSPACE."
  (plist-get (niwa-workspace-outbox-find-send workspace (plist-get send :id)) :status))

(niwa-deftest niwa-workspace-outbox-approve/delivers-only-the-approved-draft ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--reviewed workspace connection adapter t)
    (niwa-outbox-test--setup-bound-thread workspace connection "th-rv" "sess-rv")
    (let ((a (niwa-outbox-test--stage workspace connection "ev-a" "text a" "sess-rv" "th-rv"))
          (b (niwa-outbox-test--stage workspace connection "ev-b" "text b" "sess-rv" "th-rv")))
      (should (eq 'draft-only (plist-get a :status)))
      (niwa-workspace-outbox-approve workspace (plist-get a :id) (niwa-workspace-outbox-review-hash a))
      (niwa-workspace-outbox-deliver workspace (plist-get a :id) adapter)
      (niwa-test--await 5 "Reviewed send did not settle"
        (eq 'sent (niwa-outbox-test--status workspace a)))
      (should (equal '("text a") (mapcar (lambda (r) (plist-get r :text))
                                         (niwa-recording-test--posts adapter))))
      ;; The other draft was never approved and still cannot be delivered.
      (should-error (niwa-workspace-outbox-deliver workspace (plist-get b :id) adapter))
      (should (eq 'draft-only (niwa-outbox-test--status workspace b))))))

(niwa-deftest niwa-workspace-outbox-approve-reviewed/posts-only-what-was-shown-once ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--reviewed workspace connection adapter t)
    (niwa-outbox-test--setup-bound-thread workspace connection "th-ar" "sess-ar")
    (let* ((draft (niwa-outbox-test--stage workspace connection "ev-ar" "text" "sess-ar" "th-ar"))
           (id (plist-get draft :id)) (shown (niwa-workspace-outbox-review-hash draft)))
      ;; The destination is part of what was reviewed, not just the text.
      (should-not (equal shown (niwa-workspace-outbox-review-hash (plist-put (copy-sequence draft) :thread-id "th-other"))))
      (should-error (niwa-workspace-outbox-approve-reviewed workspace id "stale") :type 'user-error)
      (should-not (niwa-recording-test--posts adapter))
      (niwa-workspace-outbox-approve-reviewed workspace id shown)
      (niwa-test--await 5 "Reviewed send did not settle" (eq 'sent (niwa-outbox-test--status workspace draft)))
      (should-error (niwa-workspace-outbox-approve-reviewed workspace id shown) :type 'user-error)
      (should (equal '("text") (mapcar (lambda (r) (plist-get r :text)) (niwa-recording-test--posts adapter)))))))

(niwa-deftest niwa-workspace-outbox-replay/requires-exact-review-proof ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--reviewed workspace connection adapter t)
    (dolist (thread '("first" "second"))
      (niwa-outbox-test--setup-bound-thread workspace connection thread "task"))
    (dolist (change '((:text "not reviewed") (:thread-id "second") (:event-ref "other")
                      (:review-hash nil) nil))
      (let* ((draft (niwa-outbox-test--stage workspace connection "event" "reviewed" "task" "first"))
             (id (plist-get draft :id)))
        (niwa-workspace-outbox-approve workspace id (niwa-workspace-outbox-review-hash draft))
        (when change
          ;; Simulate a changed record or a missing proof between approval and restart.
          (let ((file (file-name-concat (niwa-workspace-state-dir workspace) "state" "outbox.eld")))
            (with-temp-file file
              (insert-file-contents file)
              (let* ((store (read (current-buffer))) (send (car (plist-get store :sends))))
                (should (equal id (plist-get send :id)))
                (if (cadr change) (setf (plist-get send (car change)) (cadr change))
                  (cl-remf (car (plist-get store :sends)) :review-hash))
                (erase-buffer)
                (prin1 store (current-buffer))))))
        (niwa-workspace-outbox-replay workspace adapter connection)
        (if change
            (let ((saved (niwa-workspace-outbox-find-send workspace id)))
              (should (eq 'draft-only (plist-get saved :status)))
              (should-not (plist-get saved :review-hash))
              (should-not (plist-get saved :epoch))
              (should (equal (or (plist-get change :text) "reviewed") (plist-get saved :text)))
              (should (string-search "review again" (niwa-workspace-outbox-describe workspace id))))
          (niwa-test--await 5 "Unchanged approval never arrived"
            (eq 'sent (niwa-outbox-test--status workspace draft))))))
    (should (equal '("reviewed") (mapcar (lambda (r) (plist-get r :text))
                                        (niwa-recording-test--posts adapter))))))

(defun niwa-outbox-test--regrant-reviewed (workspace connection thread-id)
  "Accept reviewed replies for CONNECTION in WORKSPACE and verify THREAD-ID."
  (let (diagnostic)
    (niwa-test--with-captured-diagnostics diagnostic
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-test--settings connection 'reviewed)))
    (should (equal diagnostic
                   (niwa-diagnostic-format
                    (niwa-diagnostic-scope workspace)
                    "Connection %s: permissions would widen. %s To accept, run M-x niwa-workspace-inbox-accept-pending-settings\n"
                    connection niwa-workspace-inbox-disclosure))))
  (should (eq 'draft-only (niwa-workspace-inbox-effective-permission workspace connection thread-id)))
  (niwa-workspace-inbox-accept-pending-settings workspace connection)
  (should (eq 'reviewed (niwa-workspace-inbox-effective-permission workspace connection thread-id))))

(niwa-deftest niwa-workspace-outbox-approve/needs-explicit-policy-and-a-sender ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-np" "sess-np")
    ;; draft-only never approves, even with a sender registered.
    (niwa-workspace-outbox-register-adapter workspace connection adapter)
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'draft-only))
    (let* ((draft (niwa-outbox-test--stage workspace connection "ev-np" "t" "sess-np" "th-np"))
           (id (plist-get draft :id)) (hash (niwa-workspace-outbox-review-hash draft)))
      (should (eq 'draft-only (niwa-workspace-inbox-effective-permission workspace connection "th-np")))
      (should (equal "Current policy does not allow reviewed replies"
                     (error-message-string
                      (should-error (niwa-workspace-outbox-approve workspace id hash) :type 'user-error))))
      (should (eq 'draft-only (niwa-outbox-test--status workspace draft)))
      ;; Reviewed policy but no sender for this connection (a mail-like one).
      (niwa-workspace-outbox-unregister-adapter workspace connection adapter)
      (niwa-outbox-test--regrant-reviewed workspace connection "th-np")
      (should (equal (format "No sender is registered for %s; this draft can only be read" connection)
                     (error-message-string
                      (should-error (niwa-workspace-outbox-approve workspace id hash) :type 'user-error))))
      (should (eq 'draft-only (niwa-outbox-test--status workspace draft)))
      (should-not (niwa-recording-test--posts adapter)))))

(niwa-deftest niwa-workspace-outbox-approve/narrowing-blocks-and-regrant-does-not-revive ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--reviewed workspace connection adapter t)
    (niwa-outbox-test--setup-bound-thread workspace connection "th-nr" "sess-nr")
    (let ((draft (niwa-outbox-test--stage workspace connection "ev-nr" "t" "sess-nr" "th-nr")))
      (niwa-workspace-outbox-approve workspace (plist-get draft :id) (niwa-workspace-outbox-review-hash draft))
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-test--settings connection 'draft-only))
      (niwa-outbox-test--regrant-reviewed workspace connection "th-nr")
      (niwa-workspace-outbox-replay workspace adapter connection)
      (should (eq 'draft-only-narrowed (niwa-outbox-test--status workspace draft)))
      (should-not (niwa-recording-test--posts adapter)))))

(niwa-deftest niwa-workspace-outbox-approve/released-binding-blocks ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--reviewed workspace connection adapter t)
    (niwa-outbox-test--setup-bound-thread workspace connection "th-rb" "sess-rb")
    (let ((draft (niwa-outbox-test--stage workspace connection "ev-rb" "t" "sess-rb" "th-rb")))
      (niwa-workspace-outbox-approve workspace (plist-get draft :id) (niwa-workspace-outbox-review-hash draft))
      (niwa-workspace-inbox-release workspace connection "th-rb")
      (niwa-workspace-outbox-deliver workspace (plist-get draft :id) adapter)
      (should-not (eq 'sent (niwa-outbox-test--status workspace draft)))
      (should-not (niwa-recording-test--posts adapter)))))

(niwa-deftest niwa-workspace-inbox-effective-permission/rule-cannot-widen-reviewed ()
  (niwa-outbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection
     (niwa-recording-test--settings
      connection 'reviewed
      (list (list :name "wide" :when '(:author "alice") :reply_permission 'allow))))
    (niwa-workspace-inbox--bind workspace connection "th-rw" "sess-rw" "wide")
    (should (eq 'reviewed (niwa-workspace-inbox-effective-permission
                           workspace connection "th-rw")))))

(niwa-deftest niwa-workspace-inbox-write-settings/draft-only-to-reviewed-waits (:quiet t)
  (niwa-outbox-test--with-workspace
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'draft-only))
    (niwa-workspace-inbox-write-settings
     workspace connection (niwa-recording-test--settings connection 'reviewed))
    (should (niwa-workspace-inbox-pending-settings workspace connection))
    (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                             workspace connection "th-none")))))

(niwa-deftest niwa-workspace-outbox-describe/shows-destination-text-and-caveat ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-ds" "sess-ds")
    (let* ((draft (niwa-outbox-test--stage workspace connection "ev-ds" "Exact words." "sess-ds" "th-ds"))
           (text (niwa-workspace-outbox-describe workspace (plist-get draft :id))))
      (should (string-match-p "th-ds" text))
      (should (string-match-p "Exact words\\." text))
      ;; The caveat comes first, so a long reply cannot push it out of view.
      (should (< (string-search niwa-workspace-inbox-disclosure text)
                 (string-search "Exact words." text))))))

(niwa-deftest niwa-workspace-outbox-replay/one-failing-send-does-not-stop-the-rest (:quiet t)
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--setup-bound-thread workspace connection "th-rf" "sess-rf")
    (niwa-outbox-test--setup-bound-thread workspace connection "refuse" "sess-rf")
    (let* ((good (niwa-outbox-test--stage workspace connection "ev-good" "good" "sess-rf" "th-rf"))
           (bad (niwa-outbox-test--stage workspace connection "ev-bad" "bad" "sess-rf" "refuse")))
      (niwa-workspace-outbox-replay workspace adapter connection)
      (niwa-test--await 5 "Refusal did not settle"
        (eq 'refused (niwa-outbox-test--status workspace bad)))
      (niwa-test--await 5 "Other send did not settle"
        (eq 'sent (niwa-outbox-test--status workspace good))))))

(niwa-deftest niwa-workspace-outbox-review/button-follows-the-whole-text-and-posts-only-on-click ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--reviewed workspace connection adapter t)
    (niwa-outbox-test--setup-bound-thread workspace connection "th-bt" "sess-bt")
    (let* ((long (make-string 5000 ?x))
           (draft (niwa-outbox-test--stage workspace connection "ev-bt" long "sess-bt" "th-bt")))
      (niwa-workspace-outbox-review workspace (plist-get draft :id))
      (with-current-buffer "*niwa reply review*"
        (should buffer-read-only)
        (goto-char (point-min))
        (let ((button (save-excursion (forward-button 1) (button-at (point)))))
          (should button)
          ;; The caveat and destination precede the text; the button follows all of it.
          (should (< (string-search niwa-workspace-inbox-disclosure (buffer-string))
                     (string-search "th-bt" (buffer-string))
                     (string-search long (buffer-string))
                     (button-start button)))
          (should-not (niwa-recording-test--posts adapter))
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
            (push-button (button-start button)))))
      (niwa-test--await 5 "Review button did not deliver the exact draft"
        (eq 'sent (niwa-outbox-test--status workspace draft))))))

(niwa-deftest niwa-workspace-outbox-review/senderless-draft-has-no-button ()
  (niwa-outbox-test--with-workspace
    (niwa-outbox-test--reviewed workspace connection adapter)
    (niwa-outbox-test--setup-bound-thread workspace connection "th-nb" "sess-nb")
    (let ((draft (niwa-outbox-test--stage workspace connection "ev-nb" "read me" "sess-nb" "th-nb")))
      (niwa-workspace-outbox-review workspace (plist-get draft :id))
      (with-current-buffer "*niwa reply review*"
        (goto-char (point-min))
        (should-not (ignore-errors (forward-button 1) t))
        (should (string-match-p "can only be read" (buffer-string)))))))

(niwa-deftest niwa-workspace-outbox-review/final-sends-are-discoverable (:quiet t)
  (niwa-outbox-test--with-workspace
    (dolist (entry '((revoked "cancelled" "revoked")
                     (unknown "unconfirmed" "unknown")
                     (refused "refuse" "not sent")))
      (pcase-let* ((`(,status ,thread ,label) entry)
                   (text (format "Original reply for %s." thread)))
        (niwa-outbox-test--setup-bound-thread workspace connection thread "task")
        (let ((id (plist-get (niwa-outbox-test--stage workspace connection thread text "task" thread) :id)))
          (pcase status
            ('revoked (niwa-workspace-outbox-revoke workspace id))
            ('unknown
             (niwa-workspace-outbox--settle workspace id 'sending nil)
             (niwa-workspace-outbox-replay workspace adapter connection))
            ('refused (niwa-workspace-outbox-deliver workspace id adapter)))
          (niwa-test--await 5 "Outbox did not settle"
            (eq status (plist-get (niwa-workspace-outbox-find-send workspace id) :status)))
          (cl-letf (((symbol-function 'niwa-workspace-current) (lambda () workspace))
                    ((symbol-function 'completing-read)
                     (lambda (_ choices &rest _)
                       (car (or (cl-find-if (lambda (item) (string-search id (car item))) choices)
                                (ert-fail "Send was not discoverable"))))))
            (call-interactively #'niwa-workspace-outbox-review))
          (with-current-buffer "*niwa reply review*"
            (should (string-search (format "%s (connection %s), %s" thread connection label)
                                   (buffer-string)))
            (should (string-search text (buffer-string)))
            (should-not (ignore-errors (forward-button 1) t))))))))

(provide 'test-niwa-workspace-outbox)
;;; test-niwa-workspace-outbox.el ends here
