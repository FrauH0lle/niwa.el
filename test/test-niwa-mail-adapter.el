;;; test-niwa-mail-adapter.el --- Mail adapter against a disposable maildir -*- lexical-binding: t -*-

;;; Commentary:
;; Synthetic mail from a synthetic sender through a temporary maildir, the
;; real Inbox and Outbox and the StageReply tool.  Nothing is sent: the mail
;; adapter has no sending code, and every real recipient is out of reach.

;;; Code:

(require 'niwa-mail-adapter)
(require 'niwa-tool-stage-reply)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(defmacro niwa-mail-test--with-connection (&rest body)
  "Run BODY with `workspace', `maildir', `adapter' and `connection' bound.
Only paul@example.test, as vouched for by the ingress header, may start work."
  (declare (indent 0) (debug t))
  `(niwa-coordination-test--with-workspace
     (let* ((maildir (make-temp-file "niwa-maildir-" t))
            (connection "mail-01")
            (adapter (niwa-mail-connection-start
                      workspace connection :maildir maildir :senders '("paul@example.test")
                      :settings (niwa-recording-adapter-settings
                                 connection 'draft-only
                                 (list (list :name "paul" :when '(:author "paul@example.test")
                                             :reply_permission 'draft-only))))))
       (make-directory (file-name-concat maildir "new"))
       (make-directory (file-name-concat maildir "cur"))
       (unwind-protect (progn ,@body) (delete-directory maildir t)))))

(defun niwa-mail-test--deliver (maildir name id verified &optional refs subject)
  "Drop message NAME with Message-ID ID into MAILDIR's new/.
VERIFIED is the ingress header's address (nil omits it); From always claims Paul."
  (with-temp-file (file-name-concat maildir "new" name)
    (insert (format "Message-ID: <%s>\nFrom: Paul <paul@example.test>\n%s%sSubject: %s\n\nPlease draft a reply, thanks.\n"
                    id
                    (if verified (format "X-Niwa-Verified-From: %s\n" verified) "")
                    (if refs (format "References: <%s>\n" refs) "")
                    (or subject "Quote request")))))

(defun niwa-mail-test--receipt (workspace connection id)
  "Return WORKSPACE's Inbox receipt for CONNECTION's message ID."
  (niwa-workspace-inbox-find-receipt workspace connection id))

(defun niwa-mail-test--await (workspace connection id)
  "Wait until WORKSPACE's CONNECTION message ID is committed."
  (niwa-test--await 5 (format "%s never committed" id)
    (eq 'committed (plist-get (niwa-mail-test--receipt workspace connection id) :status))))

(niwa-deftest niwa-mail-poll/paul-mail-notifies-owner-once-and-drafts-without-sending (:quiet t)
  (niwa-mail-test--with-connection
    (niwa-mail-test--deliver maildir "1" "m1@example.test" "paul@example.test")
    (niwa-mail-poll adapter)
    (niwa-mail-test--await workspace connection "m1@example.test")
    ;; Sender and thread reached the session intact; the source file is
    ;; acknowledged (moved to cur/) only after the commit.
    (should (equal "mail:m1@example.test"
                   (plist-get (niwa-mail-test--receipt workspace connection "m1@example.test")
                              :thread-id)))
    (should (file-exists-p (file-name-concat maildir "cur" "1")))
    (should-not (directory-files (file-name-concat maildir "new") nil "\\`[^.]"))
    (should (= 1 (length (niwa-workspace-outbox-notices workspace))))
    (should (string-match-p "paul@example.test"
                            (plist-get (car (niwa-workspace-outbox-notices workspace)) :text)))
    ;; The session drafts; nothing is delivered and nothing could be.
    (let* ((receipt (niwa-mail-test--receipt workspace connection "m1@example.test"))
           (buffer (cadr (niwa-workspace-inbox-session-status
                          workspace (plist-get receipt :recipient-id)))))
      (with-current-buffer buffer
        (niwa-tool-stage-reply--handle
         #'ignore (list :event_ref "m1@example.test" :text "Dear Paul, here is the quote.")))
      (let ((draft (car (niwa-workspace-outbox-sends workspace))))
        (should (eq 'draft-only (plist-get draft :status)))
        (should (string-match-p "here is the quote"
                                (niwa-workspace-outbox-describe workspace (plist-get draft :id))))
        (should-error (niwa-workspace-outbox-approve workspace (plist-get draft :id)))
        (should-not (niwa-workspace-outbox-adapter workspace connection))
        (should (eq 'draft-only (plist-get (niwa-workspace-outbox-find-send
                                            workspace (plist-get draft :id))
                                           :status)))))))

(niwa-deftest niwa-mail-poll/sender-is-checked-on-every-mail-even-in-a-bound-thread (:quiet t)
  (niwa-mail-test--with-connection
    (niwa-mail-test--deliver maildir "1" "m1@example.test" "paul@example.test")
    (niwa-mail-poll adapter)
    (niwa-mail-test--await workspace connection "m1@example.test")
    ;; In the bound thread: a forged From with another verified sender, and
    ;; Paul's From with no ingress verification, never reach the Inbox.
    (niwa-mail-test--deliver maildir "2" "m2@example.test" "mallory@example.test" "m1@example.test")
    (niwa-mail-test--deliver maildir "3" "m3@example.test" nil "m1@example.test")
    ;; And a legitimate follow-up from Paul reaches the same session.
    (niwa-mail-test--deliver maildir "4" "m4@example.test" "paul@example.test" "m1@example.test")
    (niwa-mail-poll adapter)
    (niwa-mail-test--await workspace connection "m4@example.test")
    (should-not (niwa-mail-test--receipt workspace connection "m2@example.test"))
    (should-not (niwa-mail-test--receipt workspace connection "m3@example.test"))
    (should (equal (plist-get (niwa-mail-test--receipt workspace connection "m1@example.test")
                              :recipient-id)
                   (plist-get (niwa-mail-test--receipt workspace connection "m4@example.test")
                              :recipient-id)))
    ;; Rejected mail is left untouched for the owner to inspect.
    (should (file-exists-p (file-name-concat maildir "new" "2")))))

(niwa-deftest niwa-mail-poll/restart-and-replay-never-repeat-the-notice-or-the-task (:quiet t)
  (niwa-mail-test--with-connection
    (niwa-mail-test--deliver maildir "1" "m1@example.test" "paul@example.test")
    (niwa-mail-poll adapter)
    (niwa-mail-test--await workspace connection "m1@example.test")
    ;; Crash before the source acknowledgement: the file is back in new/.
    (rename-file (file-name-concat maildir "cur" "1") (file-name-concat maildir "new" "1"))
    (let ((adapter (niwa-mail-connection-start workspace connection :maildir maildir
                                               :senders '("paul@example.test"))))
      (niwa-mail-poll adapter))
    (should (file-exists-p (file-name-concat maildir "cur" "1")))
    (should (= 1 (length (niwa-workspace-outbox-notices workspace))))
    (should (= 1 (length (cl-remove-if-not
                          (lambda (r) (equal "m1@example.test" (plist-get r :event-id)))
                          (plist-get (niwa-workspace-inbox--read workspace) :receipts)))))))

(niwa-deftest niwa-mail-poll/unlisted-sender-starts-nothing (:quiet t)
  (niwa-mail-test--with-connection
    (niwa-mail-test--deliver maildir "1" "m1@example.test" "stranger@example.test")
    (niwa-mail-poll adapter)
    (should-not (niwa-mail-test--receipt workspace connection "m1@example.test"))
    (should-not (niwa-workspace-outbox-notices workspace))))

(provide 'test-niwa-mail-adapter)
;;; test-niwa-mail-adapter.el ends here
