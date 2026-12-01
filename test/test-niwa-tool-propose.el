;;; test-niwa-tool-propose.el --- Owner proposal review -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the registered tool and owner permission card with a local forge.

;;; Code:

(require 'niwa-tool-registry)
(require 'niwa-collaboration)
(require 'niwa-collaboration-guest)
(require 'niwa-acp-turn)
(require 'niwa-tool-propose)
(require 'helpers
         (expand-file-name "helpers" (file-name-directory load-file-name)))
(require 'niwa-permission-queue-test-support
         (expand-file-name "niwa-permission-queue-test-support" (file-name-directory load-file-name)))
(require 'test-niwa-propose-publisher
         (expand-file-name "test-niwa-propose-publisher" (file-name-directory load-file-name)))

(defconst niwa-tool-propose-test--acp-peer
  (expand-file-name "fixtures/acp-agent.py" (file-name-directory load-file-name)))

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
          (let ((card (niwa-pq-test--card view)))
            (should-not answer)
            (should (equal "" (niwa-propose-publisher-test--git fork "branch" "--list" "niwa/*")))
            (should (string-search "owner@example.org" (plist-get card :text)))
            (niwa-pq-test--press card "RET")
            (niwa-test--await 5 "Propose did not answer" answer)
            (should (string-search "https://github.com/owner/project/pull/" answer))
            (should (equal "reviewed" (niwa-propose-publisher-test--git
                                      fork "show" "niwa/s/abc:result")))))))))

(ert-deftest niwa-tool-propose-declines-stale-or-denied-owner-review ()
  (niwa-propose-publisher-test--with-forge
    (niwa-propose-publisher-test--commit checkout "Local work" "result" "reviewed\n")
    (let* ((workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace checkout "abc")))
      (niwa-pq-test--with-session-view session view
        (let ((invoke (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose"))))
              (title (copy-sequence "Review this")))
          (dolist (change '(deny head title destination))
            (let (answer)
              (funcall invoke (lambda (value) (setq answer value)) title "Proposed body")
              (let ((card (niwa-pq-test--card view)))
                (pcase change
                  ('head (niwa-propose-publisher-test--commit checkout "New work" "result" "unseen\n"))
                  ('title (aset title 0 ?X))
                  ('destination (setq niwa-propose-workspace-repositories (list (cons checkout "elsewhere/project")))))
                (niwa-pq-test--press card (if (eq change 'deny) "d" "RET"))
                (niwa-test--await 5 (format "Refusal did not answer for %s" change) answer)
                (should (string-prefix-p "Error:" answer))))))
        (should (equal "" (niwa-propose-publisher-test--git fork "branch" "--list" "niwa/*")))
        (should-not (file-exists-p (file-name-concat root "writes")))))))

(ert-deftest niwa-tool-propose-owner-credential-is-checked-at-response ()
  (niwa-propose-publisher-test--with-forge
    (niwa-propose-publisher-test--commit checkout "Local work" "result" "reviewed\n")
    (let* ((workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace checkout "abc"))
           (token "current-owner-token")
           (room (list :owner-token token :guests (make-hash-table)
                       :ui-requests (make-hash-table)))
           (niwa-collaboration-remote-interactions t)
           (response '(:reqId 41 :option 0))
           answer)
      (niwa-pq-test--with-session-view session view
        (funcall (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose")))
                 (lambda (value) (setq answer value)) "Fix result" "Review this.")
        (let* ((card (niwa-pq-test--card view))
               (overlay (plist-get card :overlay))
               (frame (niwa-collaboration--ui-request-frame 41 overlay)))
          (should (equal "diff" (plist-get frame :bodyKind)))
          (should (string-search "Inherited commits: 0" (plist-get frame :body)))
          (puthash 41 overlay (plist-get room :ui-requests))
          (puthash 'guest '(:writable t :name "Guest") (plist-get room :guests))
          (puthash 'old-owner '(:writable t :owner t :name "Old owner" :owner-proof "stale")
                   (plist-get room :guests))
          (puthash 'owner (list :writable t :owner t :name "Owner" :owner-proof (secure-hash 'sha256 token))
                   (plist-get room :guests))
          (dolist (peer '(guest old-owner))
            (niwa-collaboration--handle-ui-response room peer response)
            (should-not answer)
            (should (overlay-buffer overlay)))
          (niwa-collaboration--handle-ui-response room 'owner response)
          (niwa-test--await 5 "Remote approval did not answer" answer)
          (should (string-prefix-p "https://github.com/owner/project/pull/" answer))
          (should (equal (niwa-propose-publisher-test--read (file-name-concat root "writes"))
                         "POST /repos/owner/project/pulls\n")))))))

(ert-deftest niwa-tool-propose-replaces-an-unapproved-card ()
  (niwa-propose-publisher-test--with-forge
    (niwa-propose-publisher-test--commit checkout "Local work" "result" "reviewed\n")
    (let* ((workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace checkout "abc")))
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
                  (niwa-test--await 5 "ACP did not show a proposal card" (niwa-pq-test--cards view))
                  (niwa-pq-test--press (niwa-pq-test--card view) "RET")
                  (niwa-test--await 5 "ACP did not settle" (not (niwa-turn-busy-p buffer)))
                  (should (string-search "https://github.com/owner/project/pull/" (buffer-string))))
              (niwa-execution-teardown-session session))))))))

(ert-deftest niwa-tool-propose-incomplete-card-has-no-approve ()
  (niwa-propose-publisher-test--with-forge
    (niwa-propose-publisher-test--commit checkout "Local binary" "result" "binary\0data")
    (let* ((workspace (niwa-workspace--create :root checkout))
           (session (niwa-session-create "proposal" workspace checkout "abc"))
           answer)
      (niwa-pq-test--with-session-view session view
        (funcall (gptel-tool-function (niwa-tool-gptel-tool (niwa-tool-ensure "Propose")))
                 (lambda (value) (setq answer value)) "Fix result" "Review this.")
        (let* ((card (niwa-pq-test--card view))
               (frame (niwa-collaboration--ui-request-frame 1 (plist-get card :overlay))))
          (should (equal [(("id" . 0) ("label" . "Deny") ("role" . "deny"))]
                         (plist-get frame :options)))
          (should (eq t (plist-get frame :allowFeedback)))
          (should (string-search "review in Emacs" (plist-get frame :body)))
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

(provide 'test-niwa-tool-propose)
;;; test-niwa-tool-propose.el ends here
