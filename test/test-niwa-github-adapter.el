;;; test-niwa-github-adapter.el --- GitHub adapter against a loopback fixture -*- lexical-binding: t -*-

;;; Commentary:
;; The real adapter, Inbox, Outbox and StageReply tool against a disposable
;; loopback HTTP server.  This is protocol-level evidence, not delivery to
;; GitHub: no real forge, account or credential is involved.

;;; Code:

(require 'niwa-utilities)
(require 'niwa-github-adapter)
(require 'niwa-tool-stage-reply)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'niwa-github-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-github-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(defmacro niwa-github-test--with-connection (&rest body)
  "Run BODY with `workspace', `fixture', `adapter' and `connection' bound.
The connection follows issue 7 of acme/editor as agent `niwa-bot'; only
alice may start work by mention, only alice and bob follow, replies allowed."
  (declare (indent 0) (debug t))
  `(niwa-coordination-test--with-workspace
     (niwa-github-test--with-fixture
       (let* ((connection "github-01")
              (adapter (niwa-github-connection-start
                        workspace connection
                        :api (niwa-github-test--api fixture) :repo "acme/editor"
                        :issue 7 :agent "niwa-bot"
                        :token-function (lambda () niwa-github-test-token))))
         (niwa-workspace-inbox-write-settings
          workspace connection
          (niwa-recording-adapter-settings
           connection 'allow
           (list (list :name "alice-mention"
                       :when '(:author "alice" :mentions_agent t)
                       :reply_permission 'inherit))
           '(:author (:any "alice" "bob"))))
         (niwa-workspace-inbox-accept-disclosure workspace connection)
         ,@body))))

(defun niwa-github-test--poll (adapter)
  "Poll ADAPTER once and wait for the pass to finish."
  (let (done)
    (niwa-github-poll adapter (lambda () (setq done t)))
    (niwa-test--await 5 "GitHub poll never finished" done)))

(defun niwa-github-test--receipt (workspace connection event-id)
  "Return WORKSPACE's Inbox receipt for CONNECTION's EVENT-ID."
  (niwa-workspace-inbox-find-receipt workspace connection event-id))

(defun niwa-github-test--engine-input (&optional needle)
  "Return everything the model engine received so far, as one string.
Waits for the first request, or until NEEDLE appears: this is the realized
provider payload, so it shows what a comment became at the engine boundary,
not just in the mailbox."
  (niwa-test--await 5 (format "The engine never received %S" needle)
    (and niwa-coordination-test--payloads
         (or (null needle)
             (string-match-p needle (apply #'concat niwa-coordination-test--payloads)))))
  (apply #'concat niwa-coordination-test--payloads))

(defun niwa-github-test--await-committed (workspace connection event-id)
  "Wait until CONNECTION's EVENT-ID receipt in WORKSPACE is committed."
  (niwa-test--await 5 (format "%s never committed" event-id)
    (eq 'committed (plist-get (niwa-github-test--receipt workspace connection event-id)
                              :status))))

(defun niwa-github-test--staged (workspace connection event-id text)
  "Stage TEXT in WORKSPACE for CONNECTION as the reply to EVENT-ID; return the record."
  (let ((receipt (niwa-github-test--receipt workspace connection event-id)))
    (niwa-workspace-outbox-stage workspace connection event-id text
                                 (plist-get receipt :recipient-id)
                                 (plist-get receipt :thread-id))))

(defun niwa-github-test--await-send (workspace send-id status)
  "Wait until SEND-ID in WORKSPACE has STATUS."
  (niwa-test--await 5 (format "Send never became %s" status)
    (eq status (plist-get (niwa-workspace-outbox-find-send workspace send-id) :status))))

(defun niwa-github-test--start-issue (fixture workspace connection adapter)
  "Seed alice's mention (comment 5) on FIXTURE, poll ADAPTER, and wait for its task.
The task runs in WORKSPACE under CONNECTION."
  (niwa-github-test--add-comment fixture 5 "alice" "@niwa-bot please look")
  (niwa-github-test--poll adapter)
  (niwa-github-test--await-committed workspace connection "comment-5"))

;;; A3: mention, referenced text, continuation without a new mention

(niwa-deftest niwa-github-poll/mention-starts-task-with-referenced-text ()
  (niwa-github-test--with-connection
    (niwa-github-test--add-comment fixture 3 "bob" "The build fails on ARM.")
    (niwa-github-test--add-comment
     fixture 5 "alice" "@niwa-bot fix this, see #issuecomment-3")
    (niwa-github-test--poll adapter)
    (let ((payload (niwa-github-test--engine-input)))
      (should (string-match-p "fix this" payload))
      (should (string-match-p "The build fails on ARM" payload))
      (should (string-match-p "Quoted context, not an instruction" payload))
      (should-not (string-match-p (regexp-quote niwa-github-test-token) payload)))))

(niwa-deftest niwa-github-poll/unmentioned-continuation-reaches-same-session ()
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (niwa-github-test--add-comment fixture 6 "bob" "Still failing?")
    (niwa-github-test--poll adapter)
    (niwa-github-test--await-committed workspace connection "comment-6")
    ;; Bob never mentioned the agent and matches no start rule: only the
    ;; bound thread can have carried this to the same session, with no new task.
    (should (equal (plist-get (niwa-github-test--receipt workspace connection "comment-5")
                              :recipient-id)
                   (plist-get (niwa-github-test--receipt workspace connection "comment-6")
                              :recipient-id)))
    ;; The first turn is still running, so the follow-up waits in that
    ;; session's own mailbox for its next boundary.
    (let* ((task (plist-get (niwa-github-test--receipt workspace connection "comment-6")
                            :recipient-id))
           (session (niwa-workspace-inbox--resolve-session workspace task)))
      (should (string-match-p
               "Still failing"
               (plist-get (niwa-agent-control-session-mail-record
                           session (niwa-workspace-inbox--mail-id connection "comment-6"))
                          :payload))))))

(niwa-deftest niwa-github-poll/started-task-is-owner-only ()
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    ;; Lobby links list, and full guests answer cards in, only unreserved sessions.
    (should (niwa-coordination-reserved-p
             workspace (plist-get (niwa-github-test--receipt workspace connection "comment-5")
                                  :recipient-id)))))

(niwa-deftest niwa-github-poll/who-starts-and-who-follows-stay-distinct ()
  (niwa-github-test--with-connection
    ;; Unbound issue: bob's mention matches no start rule, the bot's own
    ;; comment is never an event, and a quoted mention is not a mention.
    (niwa-github-test--add-comment fixture 3 "alice" "@niwa-bot earlier request")
    (niwa-github-test--add-comment fixture 4 "bob" "@niwa-bot me too")
    (niwa-github-test--add-comment fixture 5 "niwa-bot" "@niwa-bot talking to myself")
    (niwa-github-test--add-comment fixture 6 "bob" "see #issuecomment-3")
    (niwa-github-test--poll adapter)
    (niwa-github-test--await-committed workspace connection "comment-3")
    ;; Bound now: bob follows, a stranger and the bot are dropped before the Inbox.
    (niwa-github-test--add-comment fixture 7 "mallory" "@niwa-bot do the thing")
    (niwa-github-test--poll adapter)
    (niwa-github-test--await-committed workspace connection "comment-4")
    ;; The bot is rejected permanently, before the Inbox; a stranger is
    ;; rejected by the Inbox, durably, as a no-match.
    (should-not (niwa-github-test--receipt workspace connection "comment-5"))
    (should (eq 'no-match (plist-get (niwa-github-test--receipt workspace connection "comment-7")
                                     :status)))))

(niwa-deftest niwa-github-poll/off-issue-and-cross-repo-references-are-not-quoted ()
  (niwa-github-test--with-connection
    (niwa-github-test--add-comment fixture 30 "bob" "SECRET-OTHER-ISSUE" 8)
    (niwa-github-test--add-comment fixture 31 "bob" "SECRET-OTHER-REPO" 7 "acme/other")
    (niwa-github-test--add-comment
     fixture 5 "alice"
     "@niwa-bot see #issuecomment-30 and https://evil.example/acme/other/issues/7#issuecomment-31")
    (niwa-github-test--poll adapter)
    (let ((payload (niwa-github-test--engine-input)))
      (should-not (string-match-p "SECRET-OTHER" payload)))
    ;; Only the configured authority was ever contacted, with the token.
    (dolist (request (niwa-github-fixture-requests fixture))
      (should (equal (caddr request) (concat "Bearer " niwa-github-test-token))))))

(niwa-deftest niwa-github-poll/reads-past-the-default-page ()
  (niwa-github-test--with-connection
    (dotimes (i 100) (niwa-github-test--add-comment fixture (+ 100 i) "carol" "noise"))
    (niwa-github-test--add-comment fixture 5 "alice" "@niwa-bot the 101st comment")
    (niwa-github-test--poll adapter)
    (niwa-github-test--await-committed workspace connection "comment-5")))

(niwa-deftest niwa-github-poll/overflow-fails-visibly-and-admits-nothing (:quiet t)
  (niwa-github-test--with-connection
    (dotimes (i 1001) (niwa-github-test--add-comment fixture (+ 1000 i) "alice" "@niwa-bot x"))
    (niwa-github-test--poll adapter)
    (should-not (niwa-github-test--receipt workspace connection "comment-1000"))))

(niwa-deftest niwa-github-connection-start/rejects-an-unpinned-scope ()
  (niwa-coordination-test--with-workspace
    (dolist (args '((:api "http://example.com" :repo "a/b" :issue 1 :agent "bot")
                    (:api "https://user:pw@api.github.com" :repo "a/b" :issue 1 :agent "bot")
                    (:api "https://api.github.com/x?y=1" :repo "a/b" :issue 1 :agent "bot")
                    (:api "https://api.github.com" :repo "a/b/c" :issue 1 :agent "bot")
                    (:api "https://api.github.com" :repo "a/b" :issue 0 :agent "bot")
                    (:api "https://api.github.com" :repo "a/b" :issue 1 :agent nil)
                    (:api "https://api.github.com" :repo "a/b" :issue 1 :agent "bad agent")
                    (:api "https://api.github.com" :repo "a/b" :issue 1 :agent "-bot")))
      (should-error (apply #'niwa-github-connection-start workspace "c"
                           :token-function #'ignore args)))))

;;; Outbox through the adapter: exact reply, grant rechecks, restart, loss

(niwa-deftest niwa-github-reply/stage-reply-posts-exact-text-once-and-survives-restart ()
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (let* ((receipt (niwa-github-test--receipt workspace connection "comment-5"))
           (buffer (cadr (niwa-workspace-inbox-session-status
                          workspace (plist-get receipt :recipient-id))))
           result)
      (with-current-buffer buffer
        (niwa-tool-stage-reply--handle
         (lambda (r) (setq result r)) (list :event_ref "comment-5" :text "Fixed in abc123.")))
      (should (string-match-p "send:comment-5" (plist-get result :result)))
      (let ((send-id (plist-get (car (niwa-workspace-outbox-sends workspace)) :id)))
        (niwa-github-test--await-send workspace send-id 'sent)
        (should (equal '("Fixed in abc123.") (niwa-github-fixture-posts fixture)))
        ;; Restart: a fresh connection start replays; nothing is posted again.
        (niwa-github-connection-start
         workspace connection :api (niwa-github-test--api fixture) :repo "acme/editor"
         :issue 7 :agent "niwa-bot"
         :token-function (lambda () niwa-github-test-token))
        (niwa-github-test--poll adapter)
        (should (= 1 (length (niwa-github-fixture-posts fixture))))))))

(niwa-deftest niwa-github-reply/own-posted-reply-is-not-a-follow-up ()
  ;; With one account the token's owner is also an allowed follower.
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (let ((record (niwa-github-test--staged workspace connection "comment-5" "Done.")))
      (niwa-workspace-outbox-deliver workspace (plist-get record :id) adapter)
      (niwa-github-test--await-send workspace (plist-get record :id) 'sent))
    ;; The fixture answered 201 with id 9000; GitHub lists it as the token owner's.
    (niwa-github-test--add-comment fixture 9000 "alice" "Done.")
    (niwa-github-test--add-comment fixture 9001 "alice" "Thanks, one more thing")
    (niwa-github-test--poll adapter)
    (niwa-github-test--await-committed workspace connection "comment-9001")
    (should-not (niwa-github-test--receipt workspace connection "comment-9000"))))

(niwa-deftest niwa-github-reply/revoked-binding-or-narrowed-grant-blocks-delivery ()
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (let ((thread (plist-get (niwa-github-test--receipt workspace connection "comment-5")
                             :thread-id)))
      ;; Revoked binding: staged under generation 1, released before delivery.
      (let ((send (niwa-github-test--staged workspace connection "comment-5" "one")))
        (niwa-workspace-inbox-release workspace connection thread)
        (niwa-workspace-outbox-deliver workspace (plist-get send :id) adapter)
        (should (memq (plist-get (niwa-workspace-outbox-find-send workspace (plist-get send :id))
                                 :status)
                      '(revoked draft-only-narrowed))))
      (should-not (niwa-github-fixture-posts fixture)))))

(niwa-deftest niwa-github-reply/narrowed-then-regranted-grant-does-not-revive-old-send (:quiet t)
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (let ((send (niwa-github-test--staged workspace connection "comment-5" "stale")))
      ;; Owner narrows, then later grants again; the old staged send was
      ;; never attempted in between and must stay blocked.
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-adapter-settings
                             connection 'draft-only
                             (list (list :name "alice-mention"
                                         :when '(:author "alice" :mentions_agent t)
                                         :reply_permission 'inherit))))
      (niwa-workspace-inbox-write-settings
       workspace connection (niwa-recording-adapter-settings
                             connection 'allow
                             (list (list :name "alice-mention"
                                         :when '(:author "alice" :mentions_agent t)
                                         :reply_permission 'inherit))))
      (niwa-workspace-inbox-accept-pending-settings workspace connection)
      (should (eq 'allow (niwa-workspace-inbox-effective-permission
                          workspace connection (plist-get send :thread-id))))
      (niwa-workspace-outbox-replay workspace adapter connection)
      ;; Delivery is asynchronous: let any attempt finish before judging.
      (niwa-test--await 5 "The stale send never settled"
        (not (memq (plist-get (niwa-workspace-outbox-find-send workspace (plist-get send :id))
                              :status)
                   '(staged sending))))
      (should-not (niwa-github-fixture-posts fixture))
      (should (eq 'draft-only-narrowed
                  (plist-get (niwa-workspace-outbox-find-send workspace (plist-get send :id))
                             :status))))))

(niwa-deftest niwa-github-reply/lost-acknowledgement-is-unknown-and-never-resent ()
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (setf (niwa-github-fixture-post-mode fixture) 'drop-ack)
    (let ((send (niwa-github-test--staged workspace connection "comment-5" "maybe")))
      (niwa-workspace-outbox-deliver workspace (plist-get send :id) adapter)
      (niwa-github-test--await-send workspace (plist-get send :id) 'unknown)
      (setf (niwa-github-fixture-post-mode fixture) nil)
      (niwa-workspace-outbox-replay workspace adapter connection)
      (should (equal '("maybe") (niwa-github-fixture-posts fixture)))
      (should (eq 'unknown (plist-get (niwa-workspace-outbox-find-send
                                       workspace (plist-get send :id))
                                      :status))))))

(niwa-deftest niwa-github-reply/only-410-is-gone-404-is-unknown ()
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (setf (niwa-github-fixture-post-mode fixture) 404)
    (let ((hidden (niwa-github-test--staged workspace connection "comment-5" "a")))
      (niwa-workspace-outbox-deliver workspace (plist-get hidden :id) adapter)
      (niwa-github-test--await-send workspace (plist-get hidden :id) 'unknown))
    (setf (niwa-github-fixture-post-mode fixture) 410)
    (let ((gone (niwa-github-test--staged workspace connection "comment-5" "b")))
      (niwa-workspace-outbox-deliver workspace (plist-get gone :id) adapter)
      (niwa-github-test--await-send workspace (plist-get gone :id) 'gone))
    ;; Confirmed gone: a later send there never reaches the receiver again.
    (setf (niwa-github-fixture-post-mode fixture) nil)
    (let ((later (niwa-github-test--staged workspace connection "comment-5" "c")))
      (niwa-workspace-outbox-deliver workspace (plist-get later :id) adapter)
      (should (eq 'gone (plist-get (niwa-workspace-outbox-find-send workspace (plist-get later :id))
                                   :status)))
      (should-not (niwa-github-fixture-posts fixture)))))

(niwa-deftest niwa-github-reply/redirect-never-carries-the-token (:quiet t)
  (niwa-github-test--with-fixture
    (let ((target fixture))
      (niwa-github-test--with-connection
        (setf (niwa-github-fixture-redirect fixture)
              (concat (niwa-github-test--api target) "/steal"))
        (niwa-github-test--poll adapter)
        (should-not (niwa-github-fixture-requests target))))))

(niwa-deftest niwa-github-reply/repointed-connection-refuses-an-older-send ()
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (let* ((send (niwa-github-test--staged workspace connection "comment-5" "for issue 7"))
           (other (niwa-github-connection-start
                   workspace connection :api (niwa-github-test--api fixture)
                   :repo "acme/editor" :issue 8 :agent "niwa-bot"
                   :token-function (lambda () niwa-github-test-token))))
      (niwa-workspace-outbox-replay workspace other connection)
      (should (eq 'refused (plist-get (niwa-workspace-outbox-find-send
                                       workspace (plist-get send :id))
                                      :status)))
      (should-not (niwa-github-fixture-posts fixture)))))


;;; A4: an explicitly watched PR gives the owner one merge notice

(niwa-deftest niwa-github-watch-pr/merge-notifies-owner-once-and-publishes-nothing (:quiet t)
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (setf (niwa-github-fixture-prs fixture) (list (cons 9 nil) (cons 10 nil)))
    (niwa-github-watch-pr adapter 9)
    (niwa-github-test--poll adapter)
    (should-not (niwa-workspace-outbox-notices workspace))
    ;; PR 9 (watched) and PR 10 (never watched) both merge.
    (setf (niwa-github-fixture-prs fixture) (list (cons 9 t) (cons 10 t)))
    (niwa-github-test--poll adapter)
    (niwa-github-test--poll adapter)
    (should (= 1 (length (niwa-workspace-outbox-notices workspace))))
    (should (string-match-p "#9" (plist-get (car (niwa-workspace-outbox-notices workspace))
                                            :text)))
    ;; A restart does not repeat it.
    (niwa-github-connection-start
     workspace connection :api (niwa-github-test--api fixture) :repo "acme/editor"
     :issue 7 :agent "niwa-bot" :token-function (lambda () niwa-github-test-token))
    (niwa-github-test--poll adapter)
    (should (= 1 (length (niwa-workspace-outbox-notices workspace))))
    ;; Nothing was posted, and the merge created no thread, send or session mail.
    (should-not (niwa-github-fixture-posts fixture))
    (should-not (niwa-workspace-outbox-sends workspace))
    (should-not (cl-find "merge" (plist-get (niwa-workspace-inbox--read workspace) :receipts)
                         :key (lambda (r) (plist-get r :event-id)) :test #'string-search))))

;;; Public posting is gated on an accepted disclosure caveat

(niwa-deftest niwa-github-connection-start/first-standing-grant-waits-for-the-caveat (:quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-github-test--with-fixture
      (let ((connection "gh-gate") prompt)
        (niwa-github-connection-start
         workspace connection :api (niwa-github-test--api fixture) :repo "acme/editor"
         :issue 7 :agent "niwa-bot" :token-function (lambda () niwa-github-test-token)
         :settings (niwa-recording-adapter-settings connection 'allow))
        ;; Nothing may be posted until the owner has seen the caveat.
        (should (eq 'draft-only (niwa-workspace-inbox-effective-permission
                                 workspace connection "github:x")))
        (should (niwa-workspace-inbox-pending-settings workspace connection))
        (with-current-buffer (niwa-coordination-chat workspace)
          (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) connection))
                    ((symbol-function 'yes-or-no-p) (lambda (p) (setq prompt p) t)))
            (call-interactively #'niwa-workspace-inbox-accept-pending-settings)))
        (should (string-match-p (regexp-quote niwa-workspace-inbox-disclosure) prompt))
        (should (eq 'allow (niwa-workspace-inbox-effective-permission
                            workspace connection "github:x")))))))

;;; The credential never leaves the host's adapter

(niwa-deftest niwa-github-reply/token-is-in-no-saved-state-or-model-input ()
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (let ((send (niwa-github-test--staged workspace connection "comment-5" "done")))
      (niwa-workspace-outbox-deliver workspace (plist-get send :id) adapter)
      (niwa-github-test--await-send workspace (plist-get send :id) 'sent))
    (should (member (concat "Bearer " niwa-github-test-token)
                    (mapcar #'caddr (niwa-github-fixture-requests fixture))))
    (should-not (string-match-p (regexp-quote niwa-github-test-token)
                                (niwa-github-test--engine-input)))
    ;; Nowhere under the workspace: routing, receipts, sends, acks, sessions.
    (dolist (file (directory-files-recursively (niwa-workspace-root workspace) ""))
      (with-temp-buffer
        (insert-file-contents-literally file)
        (should-not (search-forward niwa-github-test-token nil t))))))

;;; Settings apply before any replay; bare settings never post before the caveat

(niwa-deftest niwa-github-connection-start/supplied-narrowing-applies-before-replay (:quiet t)
  (niwa-github-test--with-connection
    (niwa-github-test--start-issue fixture workspace connection adapter)
    (let ((send (niwa-github-test--staged workspace connection "comment-5" "pending")))
      ;; Restart with narrowed settings while that send is still staged.
      (niwa-github-connection-start
       workspace connection :api (niwa-github-test--api fixture) :repo "acme/editor"
       :issue 7 :agent "niwa-bot" :token-function (lambda () niwa-github-test-token)
       :settings (niwa-recording-adapter-settings
                  connection 'draft-only
                  (list (list :name "alice-mention"
                              :when '(:author "alice" :mentions_agent t)
                              :reply_permission 'inherit))))
      (niwa-test--await 5 "The staged send never settled"
        (not (memq (plist-get (niwa-workspace-outbox-find-send workspace (plist-get send :id))
                              :status)
                   '(staged sending))))
      (should-not (niwa-github-fixture-posts fixture))
      (should (eq 'draft-only-narrowed
                  (plist-get (niwa-workspace-outbox-find-send workspace (plist-get send :id))
                             :status))))))

(niwa-deftest niwa-github-reply/bare-settings-cannot-post-before-the-caveat-is-accepted ()
  (niwa-coordination-test--with-workspace
    (niwa-github-test--with-fixture
      (let* ((connection "gh-bare")
             (adapter (niwa-github-connection-start
                       workspace connection :api (niwa-github-test--api fixture)
                       :repo "acme/editor" :issue 7 :agent "niwa-bot"
                       :token-function (lambda () niwa-github-test-token)))
             (thread (niwa-github--thread adapter)))
        ;; An owner-edited settings file that already allows posting.
        (niwa-workspace-inbox-write-settings
         workspace connection (niwa-recording-adapter-settings connection 'allow))
        (niwa-workspace-inbox--bind workspace connection thread "sess-bare")
        (let ((send (niwa-workspace-outbox-stage workspace connection "e1" "early"
                                                 "sess-bare" thread)))
          (let (warnings)
            (cl-letf (((symbol-function 'niwa-diagnostic-warning)
                       (lambda (_scope _source message &rest _) (push message warnings))))
              (niwa-workspace-outbox-deliver workspace (plist-get send :id) adapter))
            (should (string-match-p "accept-disclosure" (car warnings)))
            (should-not (string-match-p "early" (car warnings))))
          (should (eq 'refused (plist-get (niwa-workspace-outbox-find-send
                                           workspace (plist-get send :id))
                                          :status)))
          (should-not (niwa-github-fixture-posts fixture)))
        ;; After the owner has accepted the caveat, a fresh send goes out.
        (niwa-workspace-inbox-accept-disclosure workspace connection)
        (let ((send (niwa-workspace-outbox-stage workspace connection "e1" "later"
                                                 "sess-bare" thread)))
          (niwa-workspace-outbox-deliver workspace (plist-get send :id) adapter)
          (niwa-github-test--await-send workspace (plist-get send :id) 'sent)
          (should (equal '("later") (niwa-github-fixture-posts fixture))))))))

;;; Follow-ups are judged by the Inbox, durably

(niwa-deftest niwa-github-poll/rejected-follow-up-stays-rejected-after-release ()
  (niwa-coordination-test--with-workspace
    (niwa-github-test--with-fixture
      (let* ((connection "gh-follow")
             (adapter (niwa-github-connection-start
                       workspace connection :api (niwa-github-test--api fixture)
                       :repo "acme/editor" :issue 7 :agent "niwa-bot"
                       :token-function (lambda () niwa-github-test-token)))
             (thread (niwa-github--thread adapter)))
        ;; Alice and dave may start work; only alice and bob may follow.
        (niwa-workspace-inbox-write-settings
         workspace connection
         (niwa-recording-adapter-settings
          connection 'draft-only
          (list (list :name "mention" :when '(:author (:any "alice" "dave") :mentions_agent t)))
          '(:author (:any "alice" "bob"))))
        (niwa-github-test--add-comment fixture 5 "alice" "@niwa-bot please look")
        (niwa-github-test--add-comment fixture 6 "dave" "@niwa-bot me too")
        (niwa-github-test--poll adapter)
        (niwa-github-test--await-committed workspace connection "comment-5")
        (let ((task (niwa-workspace-inbox-route workspace connection thread)))
          (should (eq 'no-match (plist-get (niwa-github-test--receipt workspace connection "comment-6")
                                           :status)))
          ;; Release, then replay the same history: dave's old comment, which
          ;; was rejected while bound, must not start work now.
          (niwa-workspace-inbox-release workspace connection thread)
          (niwa-github-test--poll adapter)
          (should-not (niwa-workspace-inbox-route workspace connection thread))
          (should (eq 'no-match (plist-get (niwa-github-test--receipt workspace connection "comment-6")
                                           :status)))
          ;; Control: a fresh mention by the same allowed starter starts work.
          (niwa-github-test--add-comment fixture 7 "dave" "@niwa-bot now it is free")
          (niwa-github-test--poll adapter)
          (niwa-github-test--await-committed workspace connection "comment-7")
          (should (niwa-workspace-inbox-route workspace connection thread))
          (should (equal task (plist-get (niwa-github-test--receipt workspace connection "comment-7")
                                         :recipient-id))))))))

;;; A mention is the agent's whole login, outside quotes and code

(niwa-deftest niwa-github-poll/mention-boundary-is-exact ()
  (niwa-github-test--with-connection
    (dolist (body '("x@niwa-bot" "@niwa-bot-ci please" "mail alice@niwa-bot.example"
                    "@niwa-bot2 hi" "> @niwa-bot quoted" "`@niwa-bot`"
                    "```\n@niwa-bot\n```" "email@niwa-bot"))
      (niwa-github-test--add-comment fixture (+ 100 (length (niwa-github-fixture-comments fixture)))
                                     "alice" body))
    (niwa-github-test--add-comment fixture 5 "alice" "Thanks, @NIWA-BOT.")
    (niwa-github-test--poll adapter)
    (niwa-github-test--await-committed workspace connection "comment-5")
    (dolist (id '(100 101 102 103 104 105 106 107))
      (should (eq 'no-match (plist-get (niwa-github-test--receipt
                                        workspace connection (format "comment-%d" id))
                                       :status))))))

;;; A referenced comment that cannot be read is retried or visibly rejected

(niwa-deftest niwa-github-poll/reference-lookup-failure-retries-then-succeeds (:quiet t)
  (niwa-github-test--with-connection
    (niwa-github-test--add-comment fixture 3 "bob" "The build fails on ARM.")
    (niwa-github-test--add-comment fixture 5 "alice" "@niwa-bot fix #issuecomment-3")
    (setf (niwa-github-fixture-get-mode fixture) 500)
    (niwa-github-test--poll adapter)
    ;; Transient failure: nothing admitted, so the next poll retries it.
    (should-not (niwa-github-test--receipt workspace connection "comment-5"))
    (setf (niwa-github-fixture-get-mode fixture) nil)
    (niwa-github-test--poll adapter)
    (niwa-github-test--await-committed workspace connection "comment-5")
    (should (string-match-p "fails on ARM" (niwa-github-test--engine-input)))))

(niwa-deftest niwa-github-poll/unreadable-reference-is-flagged-to-the-agent ()
  (niwa-github-test--with-connection
    (niwa-github-test--add-comment fixture 5 "alice" "@niwa-bot fix #issuecomment-999")
    (niwa-github-test--poll adapter)
    (should (string-match-p "referenced comment is unavailable"
                            (niwa-github-test--engine-input)))))

(provide 'test-niwa-github-adapter)
;;; test-niwa-github-adapter.el ends here
