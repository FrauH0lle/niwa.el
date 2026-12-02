;;; test-niwa-tool-propose.el --- Owner proposal review -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the registered tool and owner permission card with a local forge.

;;; Code:

(require 'niwa-tool-registry)
(require 'niwa-collaboration)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-projection)
(require 'niwa-collaboration-transport)
(require 'niwa-interaction-prompt)
(require 'niwa-acp-turn)
(require 'niwa-tool-propose)
(require 'helpers
         (expand-file-name "helpers" (file-name-directory load-file-name)))
(require 'niwa-permission-queue-test-support
         (expand-file-name "niwa-permission-queue-test-support" (file-name-directory load-file-name)))
(require 'niwa-propose-publisher-test-support
         (expand-file-name "niwa-propose-publisher-test-support" (file-name-directory load-file-name)))

(defconst niwa-tool-propose-test--acp-peer
  (expand-file-name "fixtures/acp-agent.py" (file-name-directory load-file-name)))

(niwa-deftest niwa-tool-propose--handle nil
  ,test
  (test)
  :doc "reconciles an earlier rejected source-session proposal before retry or discard"
  (dolist (accept '(t nil))
    (niwa-propose-publisher-test--with-forge
      (let* ((input (niwa-propose-publisher-test--private input "github:owner/project/issues/31" upstream))
             (private (plist-get input :checkout))
             (workspace (niwa-workspace--create :root checkout))
             (session (niwa-session-create "proposal" workspace private "abc"))
             (hook (file-name-concat fork "hooks/pre-receive")))
        (setf (niwa-session-source-text-p session) t)
        (niwa-propose-publisher-test--commit private "Change" "result" "reviewed\n")
        (niwa-propose-publisher-test--write hook "#!/bin/sh\nexit 1\n")
        (set-file-modes hook #o700)
        (niwa-pq-test--with-session-view session view
          (let ((invoke (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose"))))
                first second)
            (funcall invoke (lambda (value) (setq first value)) "Original title" "Original body")
            (niwa-pq-test--press (niwa-pq-test--card view) "RET")
            (niwa-test--await 5 "Initial rejection did not settle" first)
            (should (string-prefix-p "Error:" first))
            (should (niwa-propose-publication-unresolved-p (plist-get input :key)))
            (delete-file hook)
            (funcall invoke (lambda (value) (setq second value)) "New title" "New body")
            (let* ((card (niwa-pq-test--card view)) (contents (plist-get card :text)))
              (should (string-search "Earlier proposal" contents))
              (should (string-search "Original title" contents))
              (should-not (string-search "New title" contents))
              (should-not second)
              (should-not (file-exists-p (file-name-concat root "writes")))
              (niwa-pq-test--press card (if accept "RET" "d")))
            (niwa-test--await 5 "Reconciliation did not settle" second)
            (should-not (niwa-propose-publication-unresolved-p (plist-get input :key)))
            (if accept
                (should (string-prefix-p "https://github.com/owner/project/pull/" second))
              (should (string-search "discarded" second))
              (should-not (file-exists-p (file-name-concat root "writes"))))))))))

(ert-deftest niwa-tool-propose-names-a-created-fork-when-a-later-step-fails ()
  (niwa-propose-publisher-test--with-forge
    (niwa-propose-publisher-test--write state "{\"fork_missing\":true}")
    (niwa-propose-publisher-test--commit checkout "Local work" "result" "reviewed\n")
    (let ((hook (file-name-concat fork "hooks/pre-receive")))
      (niwa-propose-publisher-test--write hook "#!/bin/sh\nexit 1\n")
      (set-file-modes hook #o700))
    (let* ((proposal (niwa-propose-build input))
           (result (niwa-propose-publish proposal (plist-get proposal :digest) #'always)))
      (should (eq 'forge-rejected (plist-get result :reason)))
      (should (equal "agent/project" (plist-get result :fork)))
      (should-not (plist-get result :fork-uncertain))
      (should (string-search "Created fork: agent/project."
                             (plist-get (niwa-tool-propose--result result) :result))))))

(ert-deftest niwa-tool-propose-owner-publishes-in-full-auto ()
  (niwa-propose-publisher-test--with-forge
    (niwa-propose-publisher-test--commit checkout "Local work" "result" "reviewed\n")
    (let* ((workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace checkout "abc"))
           (niwa-permission-reviewer 'auto)
           answer)
      (setf (niwa-session-permission-mode session) 'full-auto)
      (niwa-pq-test--with-session-view session view
        (niwa-tool-ensure "Propose")
        (let ((tool (niwa-tool-for-call "Propose")))
          (should tool)
          (funcall (gptel-tool-function (niwa-tool-gptel-tool tool))
                   (lambda (value) (setq answer value)) "Fix result" "Review this.")
          (should-not (niwa-pq-test--cards view))
          (niwa-test--await 5 "Propose did not answer" answer)
          (should (string-search "https://github.com/owner/project/pull/" answer))
          (should (equal "reviewed" (niwa-propose-publisher-test--git
                                    fork "show" "niwa/s/abc:result"))))))))

(ert-deftest niwa-tool-propose-without-bot-publishes-only-owner-work ()
  (niwa-propose-publisher-test--with-forge
    (let* ((niwa-forge-instances '(("github" :owner-credential (:user "owner"))))
           (workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace checkout "abc")))
      (niwa-propose-publisher-test--commit checkout "Local work" "result" "reviewed\n")
      (niwa-pq-test--with-session-view session view
        (let ((invoke (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose"))))
              denied answer)
          (niwa-propose-publisher-test--write state "{\"owner_can_push\":false}")
          (funcall invoke (lambda (value) (setq denied value)) "Fix result" "Review this.")
          (should (string-search "Contents and Pull requests write" denied))
          (should-not (file-exists-p (file-name-concat root "writes")))
          (niwa-propose-publisher-test--write state "{}")
          (funcall invoke (lambda (value) (setq answer value)) "Fix result" "Review this.")
          (niwa-test--await 5 "Propose did not answer" answer)
          (should-not (niwa-pq-test--cards view))
          (should (string-prefix-p "https://github.com/owner/project/pull/" answer))
          (should (equal "An Owner <owner@example.org> | An Owner <owner@example.org>"
                         (niwa-propose-publisher-test--git upstream "log" "-1"
                                                          "--format=%an <%ae> | %cn <%ce>" "niwa/s/abc")))
          (should (equal "" (niwa-propose-publisher-test--git fork "branch" "--list" "niwa/*")))))
      (let* ((input (niwa-propose-publisher-test--private
                     (plist-put input :key (list 'session checkout "source"))
                     "github:owner/project/issues/31" upstream))
             (private (plist-get input :checkout))
             (session (niwa-session-create "source proposal" workspace private "source"))
             answer)
        (setf (niwa-session-source-text-p session) t)
        (niwa-propose-publisher-test--commit private "Source work" "result" "unreviewed\n")
        (niwa-pq-test--with-session-view session view
          (funcall (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose")))
                   (lambda (value) (setq answer value)) "Fix result" "Review this.")
          (should (string-search "Set :agent-login for github" answer))
          (should-not (niwa-pq-test--cards view))))
      (should (equal "POST /repos/owner/project/pulls\n"
                     (niwa-propose-publisher-test--read (file-name-concat root "writes")))))))

(ert-deftest niwa-tool-propose-teardown-releases-the-review-pin ()
  (niwa-propose-publisher-test--with-forge
    (let* ((input (niwa-propose-publisher-test--private input "github:owner/project/issues/31" upstream))
           (private (plist-get input :checkout))
           (workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace private "abc"))
           (store (niwa-propose-publisher--directory (plist-get input :key))))
      (setf (niwa-session-source-text-p session) t)
      (niwa-propose-publisher-test--commit private "Local work" "result" "reviewed\n")
      (niwa-pq-test--with-session-view session view
        (let (answer)
          (funcall (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose")))
                   (lambda (value) (setq answer value)) "Fix result" "Review this.")
          (should (niwa-pq-test--card view))
          (should-not (equal "" (niwa-propose-publisher-test--git store "for-each-ref" "refs/niwa/pinned")))
          ;; Session teardown aborts the open card, as `niwa-view' does when its data buffer goes away.
          (niwa-permission-queue-abort-all session)
          (niwa-test--await 5 "Teardown did not settle the card" answer)
          (should (string-search "cancelled" answer))
          (should (equal "" (niwa-propose-publisher-test--git store "for-each-ref" "refs/niwa/pinned")))
          (should-not (file-exists-p (file-name-concat root "writes"))))))))

(ert-deftest niwa-tool-propose-declines-stale-or-denied-owner-review ()
  (niwa-propose-publisher-test--with-forge
    (let* ((input (niwa-propose-publisher-test--private input "github:owner/project/issues/31" upstream))
           (private (plist-get input :checkout))
           (workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace private "abc")))
      (setf (niwa-session-source-text-p session) t)
      (niwa-propose-publisher-test--commit private "Local work" "result" "reviewed\n")
      (niwa-pq-test--with-session-view session view
        (let ((invoke (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose"))))
              (title (copy-sequence "Review this")))
          (dolist (change '(deny head title destination))
            (let (answer)
              (funcall invoke (lambda (value) (setq answer value)) title "Proposed body")
              (let ((card (niwa-pq-test--card view)))
                (pcase change
                  ('head (niwa-propose-publisher-test--commit private "New work" "result" "unseen\n"))
                  ('title (aset title 0 ?X))
                  ('destination (setq niwa-propose-workspace-repositories (list (cons checkout '("github" . "elsewhere/project"))))))
                (niwa-pq-test--press card (if (eq change 'deny) "d" "RET"))
                (niwa-test--await 5 (format "Refusal did not answer for %s" change) answer)
                (should (string-prefix-p "Error:" answer))))))
        (should (equal "" (niwa-propose-publisher-test--git fork "branch" "--list" "niwa/*")))
        (should-not (file-exists-p (file-name-concat root "writes")))))))

(ert-deftest niwa-tool-propose-owner-credential-is-checked-at-response ()
  (niwa-propose-publisher-test--with-forge
    (let* ((input (niwa-propose-publisher-test--private input "github:owner/project/issues/31" upstream))
           (private (plist-get input :checkout))
           (workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace private "abc"))
           (token "current-owner-token")
           (room (list :owner-token token :guests (make-hash-table)
                       :ui-requests (make-hash-table) :data-buffer nil))
           (niwa-permission-reviewer 'auto)
           (niwa-collaboration-remote-interactions t)
           (niwa-interaction-prompt-created-hook '(niwa-collaboration--on-prompt-created))
           (niwa-interaction-prompt-settled-hook '(niwa-collaboration--on-prompt-settled))
           sent answer)
      (setf (niwa-session-source-text-p session) t
            (niwa-session-permission-mode session) 'full-auto)
      (make-directory (file-name-concat private ".github/workflows") t)
      (niwa-propose-publisher-test--commit private "Local work" ".github/workflows/check.yml" "reviewed\n")
      (niwa-propose-publisher-test--write (file-name-concat private "draft.txt") "excluded\n")
      (niwa-pq-test--with-session-view session view
        (plist-put room :data-buffer (current-buffer))
        (puthash 'guest '(:writable t :ready t :name "Guest") (plist-get room :guests))
        (puthash 'owner (list :writable t :ready t :owner t :name "Owner" :owner-proof (secure-hash 'sha256 token))
                 (plist-get room :guests))
        (let ((niwa-collaboration--rooms (niwa-test-room-registry room)))
          (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                     (lambda (_transport peer frame) (push (cons peer frame) sent) t)))
            (funcall (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose")))
                     (lambda (value) (setq answer value)) "Fix result" "Review this.")
            (let* ((requests (seq-filter (lambda (pair) (equal (plist-get (cdr pair) :t) "ui-request")) sent))
                   (frame (cdar requests))
                   (response (list :t "ui-response" :reqId (plist-get frame :reqId) :option 0)))
              (should (equal '(owner) (mapcar #'car requests)))
              (should (eq t (plist-get frame :proposal)))
              (should (eq t (plist-get frame :optionsOwnerOnly)))
              (should (equal "diff" (plist-get frame :bodyKind)))
              (should (equal '(("id" . 0) ("label" . "Publish change request") ("role" . "allow"))
                             (aref (plist-get frame :options) 0)))
              (dolist (field '("Destination: agent:niwa/s/abc -> owner/project:main" "Base tip:"
                               "Title: Fix result" "Change request body:\nNiwa proposal" "Review this."
                               "Author: An Owner <owner@example.org>"
                               "Committer:" "Inherited commits: 0" "Warning: Forge workflow files change."
                               "Excluded from publication:" "draft.txt\n"
                               "+1 -0  .github/workflows/check.yml" "+reviewed"))
                (should (string-search field (plist-get frame :body))))
              (niwa-collaboration--dispatch-frame room 'guest response)
              (setf (plist-get room :owner-token) "rotated")
              (niwa-collaboration--dispatch-frame room 'owner response)
              (should-not answer)
              (should-not (file-exists-p (file-name-concat root "writes")))
              (setf (plist-get room :owner-token) token)
              (niwa-collaboration--dispatch-frame room 'owner response)
              (niwa-test--await 5 "Remote approval did not answer" answer)
              (should (string-prefix-p "https://github.com/owner/project/pull/" answer))
              (should (equal (niwa-propose-publisher-test--read (file-name-concat root "writes"))
                             "POST /repos/owner/project/pulls\n")))))))))

(ert-deftest niwa-tool-propose-replaces-an-unapproved-card ()
  (niwa-propose-publisher-test--with-forge
    (let* ((input (niwa-propose-publisher-test--private input "github:owner/project/issues/31" upstream))
           (private (plist-get input :checkout))
           (workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace private "abc")))
      (setf (niwa-session-source-text-p session) t)
      (niwa-propose-publisher-test--commit private "Local work" "result" "reviewed\n")
      (niwa-pq-test--with-session-view session view
        (let ((invoke (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose"))))
              first second)
          (funcall invoke (lambda (value) (setq first value)) "Fix result" "Old body")
          (let ((old-card (niwa-pq-test--card view)))
            (funcall invoke (lambda (value) (setq second value)) "Fix result" "Replacement body")
            (should (string-search "replaced" first))
            (should-not second)
            (niwa-pq-test--answer-captured old-card 'allow-once)
            (should-not (file-exists-p (file-name-concat root "writes")))
            (let ((card (niwa-pq-test--card view)))
              (should (string-search "Replacement body" (plist-get card :text)))
              (niwa-pq-test--press card "RET"))
            (niwa-test--await 5 "Replacement did not publish" second)
            (should (string-prefix-p "https://github.com/owner/project/pull/" second))
            (should (string-search "Replacement body" (niwa-propose-publisher-test--read state)))))))))

(ert-deftest niwa-tool-propose-acp-returns-pr-in-transcript ()
  (niwa-propose-publisher-test--with-forge
    (niwa-propose-publisher-test--write state "{\"fork_missing\":true}")
    (niwa-propose-publisher-test--commit checkout "Local work" "result" "reviewed\n")
    (let* ((workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace checkout "abc")))
      (niwa-pq-test--with-session-view session view
        (let ((buffer (current-buffer))
              (tool (niwa-tool-ensure "Propose")))
          (org-mode)
          (setq-local default-directory (file-name-as-directory checkout)
                      niwa--session session niwa--workspace workspace)
          (niwa-session-set-root-buffer session buffer)
          (let ((request (niwa-request-begin session)))
            (unwind-protect
                (progn
                  (niwa-acp-turn-start
                   request
                   (lambda (mcp _hook)
                     (list :command (executable-find "python3")
                           :args (list niwa-tool-propose-test--acp-peer)
                           :cwd checkout :mcp mcp :tool-id-field :claudecode/toolUseId
                           :meta '((toolBatches . [[((name . "Propose")
                                                      (args . ((title . "Fix result") (body . "Review this.")))
                                                      (id . "proposal-1"))]]))))
                   [((type . "text") (text . "Propose the changes"))] (list tool))
                  (niwa-test--await 5 "ACP did not settle" (not (niwa-turn-busy-p buffer)))
                  (should-not (niwa-pq-test--cards view))
                  (let* ((records (niwa-collaboration--project-records (list :data-buffer buffer)))
                         (tool-record (seq-find (lambda (record) (equal (plist-get record :name) "Propose")) records))
                         (presentation (plist-get tool-record :presentation)))
                    (should (equal "markdown" (plist-get presentation :format)))
                    (should (string-search "fork: agent/project" (plist-get presentation :header)))
                    (should (string-match-p "\\`<https://github\\.com/owner/project/pull/[0-9]+>\\'"
                                            (plist-get presentation :body)))))
              (niwa-execution-teardown-session session))))))))

(ert-deftest niwa-tool-propose-incomplete-card-has-no-approve ()
  (niwa-propose-publisher-test--with-forge
    (let* ((input (niwa-propose-publisher-test--private input "github:owner/project/issues/31" upstream))
           (private (plist-get input :checkout))
           (workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace private "abc"))
           answer)
      (setf (niwa-session-source-text-p session) t)
      (niwa-propose-publisher-test--commit private "Large diff" "result"
                                           (concat (make-string (* 40 1024) ?x) "\n"))
      (niwa-pq-test--with-session-view session view
        (funcall (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose")))
                 (lambda (value) (setq answer value)) "Fix result" "Review this.")
        (let* ((card (niwa-pq-test--card view))
               (frame (niwa-collaboration--ui-request-frame 1 (plist-get card :overlay))))
          (should (equal [(("id" . 0) ("label" . "Deny") ("role" . "deny"))]
                         (plist-get frame :options)))
          (should (eq t (plist-get frame :allowFeedback)))
          (should (string-search "diff exceeds the review limit" (plist-get frame :notice)))
          (should (string-search "split the proposal" (plist-get frame :notice)))
          (should-not (string-search "allow once" (plist-get card :text)))
          (niwa-pq-test--press card "d")
          (should (string-prefix-p "Error:" answer))
          (should-not (file-exists-p (file-name-concat root "writes"))))))))

(ert-deftest niwa-tool-propose-refuses-a-source-thread-outside-the-mandate ()
  (niwa-propose-publisher-test--with-forge
    (let* ((workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace checkout "abc"))
           answer)
      (niwa-pq-test--with-session-view session view
        (setq-local niwa-propose-session-source '(:repository "other/project" :source-pr 31 :start "unused"))
        (setf (niwa-session-source-text-p session) t)
        (funcall (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose")))
                 (lambda (value) (setq answer value)) "Fix result" "Review this.")
        (should (string-search "source thread repository differs" answer))
        (should-not (niwa-pq-test--cards view))
        (should-not (file-exists-p (file-name-concat root "writes")))))))

(ert-deftest niwa-tool-propose-refuses-non-owner-root-request ()
  (niwa-propose-publisher-test--with-forge
    (niwa-propose-publisher-test--commit checkout "Local work" "result" "must not publish\n")
    (let* ((workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace checkout "abc")))
      (niwa-pq-test--with-session-view session view
        (let ((request (let ((niwa-turn--input-attribution '(:type guest-prompt :role full)))
                         (niwa-request-begin session)))
              answer)
          (unwind-protect
              (progn
                (funcall (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose")))
                         (lambda (value) (setq answer value)) "Fix result" "Review this.")
                (should (string-search "Ask the owner" answer))
                (should-not (niwa-pq-test--cards view))
                (should-not (file-exists-p (file-name-concat root "writes"))))
            (when (eq niwa--current-request request) (niwa-request-end))))))))

(provide 'test-niwa-tool-propose)
;;; test-niwa-tool-propose.el ends here
