;;; test-niwa-hosted-catchup.el --- Catch-up after downtime and a read-only follower -*- lexical-binding: t -*-

;;; Commentary:
;; Evidence on disposable local state: a Maildir that kept receiving mail
;; while no host ran is caught up by a restarted host without a second task,
;; turn or notice; and a real read-only follower over a local-shell TRAMP
;; target follows the owner's committed head without gaining authority.
;; Authority split: the session lease governs the follower; Maildir replay
;; relies on Inbox receipts.  Neither is a delivery fence (see Outbox).

;;; Code:

(require 'niwa-mail-adapter)
(require 'niwa-session-control-transfer)
(require 'niwa-session-durability)
(require 'niwa-session-publication)
(require 'niwa-claude-code-context)
(require 'niwa-pending-inputs)
(require 'tramp-sh)
(require 'niwa-chat)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'niwa-hosted-catchup-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-hosted-catchup-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(defun niwa-catchup-test--drop (maildir name id subject &optional refs)
  "Write synthetic verified-Paul mail NAME with ID and SUBJECT into MAILDIR/new."
  (with-temp-file (file-name-concat maildir "new" name)
    (insert (format "Message-ID: <%s>\nFrom: Paul <paul@example.test>\nX-Niwa-Verified-From: paul@example.test\n%sSubject: %s\n\nbody\n"
                    id (if refs (format "References: <%s>\n" refs) "") subject))))

(defun niwa-catchup-test--turns (subject)
  "Return how many recorded provider requests carry SUBJECT."
  (cl-count-if (lambda (p) (string-search subject (format "%S" p)))
               niwa-coordination-test--payloads))

(niwa-deftest niwa-mail-catchup/downtime-mail-is-admitted-once-across-restarts (:quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((maildir (make-temp-file "niwa-catchup-" t))
           (connection "mail-01")
           (settings (niwa-recording-adapter-settings
                      connection 'draft-only
                      (list (list :name "paul" :when '(:author "paul@example.test")
                                  :reply_permission 'draft-only))))
           (start (lambda ()
                    (niwa-mail-connection-start workspace connection :maildir maildir
                                                :senders '("paul@example.test")
                                                :settings settings)))
           (receipts (lambda ()
                       (cl-remove-if-not (lambda (r) (equal connection (plist-get r :connection)))
                                         (plist-get (niwa-workspace-inbox--read workspace)
                                                    :receipts)))))
      (make-directory (file-name-concat maildir "new"))
      (make-directory (file-name-concat maildir "cur"))
      (unwind-protect
          (progn
            ;; Host down: two messages of one thread arrive with no adapter.
            (niwa-catchup-test--drop maildir "1" "c1@example.test" "CATCHUP-ONE")
            (niwa-catchup-test--drop maildir "2" "c2@example.test" "CATCHUP-TWO" "c1@example.test")
            (should-not (funcall receipts))
            (should-not niwa-coordination-test--payloads)
            ;; Host starts and catches up.
            (niwa-mail-poll (funcall start))
            (niwa-test--await 5 "catch-up never committed both"
              (= 2 (length (funcall receipts))))
            (niwa-test--await 5 "catch-up turn never ran"
              (= 1 (niwa-catchup-test--turns "CATCHUP-ONE")))
            ;; The fixture's turn never settles, so the same-thread follow-up
            ;; waits at the next boundary: admitted, unattempted, no 2nd turn.
            (should-not (plist-get (niwa-workspace-inbox-find-receipt
                                    workspace connection "c2@example.test")
                                   :attempted))
            (let ((recipient (plist-get (car (funcall receipts)) :recipient-id))
                  (notices nil))
              (should (equal (list recipient) (delete-dups (mapcar (lambda (r) (plist-get r :recipient-id))
                                                                  (funcall receipts)))))
              ;; Host killed after commit but before the source ACK moved both
              ;; files; the restarted host re-reads them from the same store.
              (niwa-test--await 5 "source ACK never moved both files"
                (and (file-exists-p (file-name-concat maildir "cur" "1"))
                     (file-exists-p (file-name-concat maildir "cur" "2"))))
              (setq notices (length (niwa-workspace-outbox-notices workspace)))
              (should (= 2 notices)) ; one owner notice per message
              (dolist (n '("1" "2"))
                (rename-file (file-name-concat maildir "cur" n) (file-name-concat maildir "new" n)))
              (niwa-mail-poll (funcall start))
              (should-not (directory-files (file-name-concat maildir "new") nil "\\`[^.]"))
              (accept-process-output nil 0.3)
              (should (= 2 (length (funcall receipts))))
              (should (equal (list recipient) (delete-dups (mapcar (lambda (r) (plist-get r :recipient-id))
                                                                  (funcall receipts)))))
              (should (= notices (length (niwa-workspace-outbox-notices workspace))))
              (should (= 1 (niwa-catchup-test--turns "CATCHUP-ONE")))
              (should (= 1 (length niwa-coordination-test--payloads)))
              (should-not (plist-get (niwa-workspace-inbox-find-receipt
                                      workspace connection "c2@example.test")
                                     :attempted)))
            ;; Control: genuinely new mail after the restart is admitted, to
            ;; the same task.
            (niwa-catchup-test--drop maildir "3" "c3@example.test" "CATCHUP-THREE" "c1@example.test")
            (niwa-mail-poll (funcall start))
            (niwa-test--await 5 "new mail after restart never committed"
              (= 3 (length (funcall receipts))))
            (should (equal 1 (length (delete-dups
                                      (mapcar (lambda (r) (plist-get r :recipient-id))
                                              (funcall receipts)))))))
        (delete-directory maildir t)))))

(niwa-deftest niwa-session-follow/tramp-follower-follows-without-authority (:quiet t)
  (niwa-catchup-test--follow nil))

;;; Killed and restarted Emacs on one store

(defconst niwa-catchup-test--file (or load-file-name buffer-file-name))

(defmacro niwa-catchup-test--in-store (&rest body)
  "Run BODY in the coordination fixture rooted at $NIWA_HOSTED_CATCHUP_STORE.
Only the fixture's first temporary root is redirected, so a second process
meets the first one's state."
  (declare (indent 0))
  `(let ((first t) (orig (symbol-function 'make-temp-file)))
     (cl-letf (((symbol-function 'make-temp-file)
                (lambda (&rest args)
                  (if first (progn (setq first nil) (getenv "NIWA_HOSTED_CATCHUP_STORE"))
                    (apply orig args)))))
       (niwa-coordination-test--with-workspace ,@body))))

(defun niwa-catchup-test--event-ids (request)
  "Return the event ids ACP's hook selected into REQUEST."
  (mapcar (lambda (r) (plist-get (plist-get r :meta) :event-id))
          (plist-get (plist-get (niwa-engine-info request) :niwa-claude-context-pending)
                     :messages)))

(defun niwa-catchup-test--claim (workspace connection)
  "Run ACP's real hook on c1's task in WORKSPACE over CONNECTION.\nReturn the event ids it claims."
  (let* ((session (niwa-workspace-inbox--resolve-session
                   workspace (niwa-workspace-inbox-route workspace connection "mail:c1@example.test")))
         (request (niwa-request-begin session)))
    (setf (niwa-engine-info request) (list :buffer (niwa-session-root-buffer session)))
    (niwa-claude-code-context-prepare request)
    (niwa-catchup-test--event-ids request)))

(defun niwa-catchup-test--child (engine phase)
  "Body of one child Emacs.  ENGINE is `gptel' or `acp'; PHASE 1 or 2.
Skip unless the parent test provided a store."
  (unless (getenv "NIWA_HOSTED_CATCHUP_STORE") (ert-skip "child of the restart fixture"))
  (let* ((box (getenv "NIWA_HOSTED_CATCHUP_BOX"))
         (out (getenv "NIWA_HOSTED_CATCHUP_OUT"))
         (connection "mail-01")
         (settings (niwa-recording-adapter-settings
                    connection 'draft-only
                    (list (list :name "paul" :when '(:author "paul@example.test")
                                :reply_permission 'draft-only)))))
    (setq niwa-test--write-roots (append (list box out (getenv "NIWA_HOSTED_CATCHUP_STORE"))
                                         niwa-test--write-roots))
    (niwa-catchup-test--in-store
      ;; ACP prepares its own request, so only the automatic gptel wake is held.
      (cl-letf (((symbol-function 'niwa-pending-inputs-offer-root-event)
                 (if (eq engine 'acp) #'ignore
                   (symbol-function 'niwa-pending-inputs-offer-root-event))))
        (let ((adapter (niwa-mail-connection-start
                        workspace connection :maildir box :senders '("paul@example.test")
                        :settings settings))
              (receipt (lambda (id) (niwa-workspace-inbox-find-receipt workspace connection id))))
          (niwa-mail-poll adapter)
          (if (= phase 1)
              (progn
                (niwa-test--await 10 "c1 never committed"
                  (eq 'committed (plist-get (funcall receipt "c1@example.test") :status)))
                (if (eq engine 'acp)
                    (should (equal '("c1@example.test")
                                   (niwa-catchup-test--claim workspace connection)))
                  (niwa-test--await 10 "turn never started"
                    (= 1 (niwa-catchup-test--turns "CATCHUP-ONE"))))
                (write-region "ready" nil (file-name-concat out "ready") nil 'silent)
                (while t (sleep-for 1)))
            (niwa-test--await 10 "c2 never committed"
              (eq 'committed (plist-get (funcall receipt "c2@example.test") :status)))
            (accept-process-output nil 1.0)
            (with-temp-file (file-name-concat out "result.eld")
              (prin1 (list
                      :receipts (mapcar (lambda (r) (list (plist-get r :event-id) (plist-get r :recipient-id)
                                                          (plist-get r :attempted) (plist-get r :interrupted)))
                                        (plist-get (niwa-workspace-inbox--read workspace) :receipts))
                      :turns-one (niwa-catchup-test--turns "CATCHUP-ONE")
                      :turns-two (niwa-catchup-test--turns "CATCHUP-TWO")
                      :claimed (and (eq engine 'acp) (niwa-catchup-test--claim workspace connection))
                      :notices (length (niwa-workspace-outbox-notices workspace)))
                     (current-buffer)))))))))

(niwa-deftest niwa-hosted-restart-child/gptel-phase-1 (:quiet t)
  (niwa-catchup-test--child 'gptel 1))

(niwa-deftest niwa-hosted-restart-child/gptel-phase-2 (:quiet t)
  (niwa-catchup-test--child 'gptel 2))

(niwa-deftest niwa-hosted-restart-child/acp-phase-1 (:quiet t)
  (niwa-catchup-test--child 'acp 1))

(niwa-deftest niwa-hosted-restart-child/acp-phase-2 (:quiet t)
  (niwa-catchup-test--child 'acp 2))

(defun niwa-catchup-test--run-child (engine phase env &optional until-file)
  "Run child Emacs ENGINE/PHASE with ENV; with UNTIL-FILE, SIGKILL it once seen.
Return the exit status or signal name."
  (with-temp-buffer
    (let* ((process-environment (append env process-environment))
           (process (make-process
                     :name "restart-child" :buffer (current-buffer) :noquery t
                     :connection-type 'pipe :sentinel #'ignore
                     :command
                     (list (expand-file-name invocation-name invocation-directory)
                           "--batch" "-Q" "--eval"
                           (format "(setq load-path '%S native-comp-jit-compilation nil)" load-path)
                           "-l" niwa-catchup-test--file "--eval"
                           (format "(ert-run-tests-batch-and-exit %S)"
                                   (format "^niwa-hosted-restart-child/%s-phase-%d/" engine phase))))))
      (unwind-protect
          (with-timeout (120 (ert-fail (format "child %s/%d timed out: %s" engine phase (buffer-string))))
            (when until-file
              (while (and (process-live-p process) (not (file-exists-p until-file)))
                (accept-process-output process 0.05))
              (should (file-exists-p until-file))
              (signal-process process 'KILL))
            (while (process-live-p process) (accept-process-output process 0.05)))
        (when (process-live-p process) (delete-process process)))
      (accept-process-output process 0)
      (prog1 (process-status process)
        (unless until-file (ert-info ((buffer-string)) (should (= 0 (process-exit-status process)))))
        (when until-file (should (= 9 (process-exit-status process))))))))

(defun niwa-catchup-test--restart (engine)
  "Kill an ENGINE host after it took c1; restart it on its store with c2 delivered."
  (let* ((box (make-temp-file "niwa-hosted-restart-box-" t))
         (store (make-temp-file "niwa-hosted-restart-store-" t))
         (out (make-temp-file "niwa-hosted-restart-out-" t))
         (env (list (concat "NIWA_HOSTED_CATCHUP_STORE=" store) (concat "NIWA_HOSTED_CATCHUP_BOX=" box)
                    (concat "NIWA_HOSTED_CATCHUP_OUT=" out)))
         (niwa-test--write-roots (append (list box store out) niwa-test--write-roots)))
    (make-directory (file-name-concat box "new"))
    (make-directory (file-name-concat box "cur"))
    (unwind-protect
        (progn
          (niwa-catchup-test--drop box "1" "c1@example.test" "CATCHUP-ONE")
          (should (eq 'signal (niwa-catchup-test--run-child engine 1 env (file-name-concat out "ready"))))
          ;; The kill may have beaten the source ACK; either way c1 is re-readable.
          (when (file-exists-p (file-name-concat box "cur" "1"))
            (rename-file (file-name-concat box "cur" "1") (file-name-concat box "new" "1")))
          (niwa-catchup-test--drop box "2" "c2@example.test" "CATCHUP-TWO" "c1@example.test")
          (should (eq 'exit (niwa-catchup-test--run-child engine 2 env)))
          (let* ((result (with-temp-buffer
                           (insert-file-contents (file-name-concat out "result.eld"))
                           (read (current-buffer))))
                 (receipts (plist-get result :receipts)))
            (should (equal '("c1@example.test" "c2@example.test") (sort (mapcar #'car receipts) #'string<)))
            ;; One task for both, and c1 stays consumed.
            (should (= 1 (length (delete-dups (mapcar #'cadr receipts)))))
            (should (nth 2 (assoc "c1@example.test" receipts)))
            (should (= 2 (plist-get result :notices)))
            (should-not (directory-files (file-name-concat box "new") nil "\\`[^.]"))
            (pcase engine
              ('gptel (should (= 0 (plist-get result :turns-one)))
                      (should (= 1 (plist-get result :turns-two))))
              ('acp (should (equal '("c2@example.test") (plist-get result :claimed)))))))
      (dolist (d (list box store out)) (delete-directory d t)))))

(niwa-deftest niwa-hosted-restart/killed-emacs-gptel-catches-up-once (:quiet t)
  (niwa-catchup-test--restart 'gptel))

(niwa-deftest niwa-hosted-restart/killed-emacs-acp-catches-up-once (:quiet t)
  (niwa-catchup-test--restart 'acp))

(provide 'test-niwa-hosted-catchup)
;;; test-niwa-hosted-catchup.el ends here
