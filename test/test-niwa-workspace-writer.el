;;; test-niwa-workspace-writer.el --- Outbox single-writer claim tests -*- lexical-binding: t -*-

;;; Commentary:
;; The writer claim decides which Emacs may touch a workspace's Outbox.  Unit
;; cases forge claim files; the two-process cases run real child Emacsen
;; against one store and a receiver log that counts adapter attempts, killing
;; (SIGKILL) or pausing (SIGSTOP) the old writer at the send effect.

;;; Code:

(require 'niwa-workspace-writer)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-outbox)
(require 'niwa-workspace-writer-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-writer-test-support"))
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

;;; Fixtures

(defun niwa-writer-test--dir (workspace)
  "Return WORKSPACE's claim directory."
  (niwa-workspace-writer--dir workspace))

(defun niwa-writer-test--reset (workspace)
  "Delete WORKSPACE's claim directory."
  (when (file-directory-p (niwa-writer-test--dir workspace))
    (delete-directory (niwa-writer-test--dir workspace) t)))

(defun niwa-writer-test--generations (workspace)
  "Return the claim file names in WORKSPACE, oldest first."
  (directory-files (niwa-writer-test--dir workspace) nil "\\`gen-[0-9]+\\.eld\\'"))

(defun niwa-writer-test--forge (workspace generation &rest overrides)
  "Publish GENERATION in WORKSPACE naming this Emacs, OVERRIDES replacing fields."
  (make-directory (niwa-writer-test--dir workspace) t)
  (niwa-workspace-writer--publish
   workspace generation
   (append overrides (niwa-workspace-writer--self))))

(defun niwa-writer-test--spawn-sleeper ()
  "Return a live `sleep' child process."
  (make-process :name "writer-test-sleeper" :command '("sleep" "300")
                :noquery t :buffer nil))

(defun niwa-writer-test--identity-of (process &rest overrides)
  "Return PROCESS's identity with OVERRIDES replacing fields."
  (append overrides (niwa-workspace-writer--identity (process-id process))))

(defmacro niwa-writer-test--with-sleeper (var &rest body)
  "Run BODY with VAR bound to a live sleeper process, deleted afterwards."
  (declare (indent 1))
  `(let ((,var (niwa-writer-test--spawn-sleeper)))
     (unwind-protect (progn ,@body)
       (when (process-live-p ,var) (delete-process ,var)))))

;;; Claim protocol

(niwa-deftest niwa-workspace-writer-require ()
  ,test
  (test)
  :doc "require: claims first generation once"
  (niwa-inbox-test--with-workspace
    (should (= 1 (niwa-workspace-writer-require workspace)))
    (should (= 1 (niwa-workspace-writer-require workspace)))
    (should (equal '("gen-0000000001.eld") (niwa-writer-test--generations workspace))))
  :doc "require: holds for a live other process"
  (niwa-inbox-test--with-workspace
    (niwa-writer-test--with-sleeper sleeper
      (apply #'niwa-writer-test--forge workspace 1
             (niwa-writer-test--identity-of sleeper))
      (should-error (niwa-workspace-writer-require workspace)
                    :type 'niwa-workspace-writer-held)
      (should (equal '("gen-0000000001.eld") (niwa-writer-test--generations workspace)))))
  :doc "require: takes over a dead process immutably"
  (niwa-inbox-test--with-workspace
    (let ((sleeper (niwa-writer-test--spawn-sleeper)) identity)
      (setq identity (niwa-writer-test--identity-of sleeper))
      (delete-process sleeper)
      (niwa-test--await 5 "sleeper still alive" (not (process-live-p sleeper)))
      (niwa-test--await 5 "sleeper not reaped"
        (null (niwa-workspace-writer--identity (plist-get identity :pid))))
      (apply #'niwa-writer-test--forge workspace 1 identity)
      (let ((old (niwa--read-data-file
                  (file-name-concat (niwa-writer-test--dir workspace) "gen-0000000001.eld"))))
        (should (= 2 (niwa-workspace-writer-require workspace)))
        (should (equal old (niwa--read-data-file
                            (file-name-concat (niwa-writer-test--dir workspace)
                                              "gen-0000000001.eld")))))))
  :doc "require: pid reuse is dead"
  (niwa-inbox-test--with-workspace
    (niwa-writer-test--with-sleeper sleeper
      (apply #'niwa-writer-test--forge workspace 1
             (niwa-writer-test--identity-of sleeper :starttime 1))
      (should (= 2 (niwa-workspace-writer-require workspace)))))
  :doc "require: ambiguous identity holds"
  (niwa-inbox-test--with-workspace
    (dolist (override '((:boot-id "some-other-boot")
                        (:pid-ns "pid:[1]")
                        (:uid -1)
                        (:pid nil)))
      (niwa-writer-test--reset workspace)
      (apply #'niwa-writer-test--forge workspace 1 (append override '(:pid 999999)))
      (should-error (niwa-workspace-writer-require workspace)
                    :type 'niwa-workspace-writer-held)
      (should (equal '("gen-0000000001.eld") (niwa-writer-test--generations workspace))))
    ;; A garbled claim is ambiguous, never absent.
    (niwa-writer-test--reset workspace)
    (make-directory (niwa-writer-test--dir workspace) t)
    (write-region "(((" nil (file-name-concat (niwa-writer-test--dir workspace)
                                              "gen-0000000001.eld"))
    (should-error (niwa-workspace-writer-require workspace)
                  :type 'niwa-workspace-writer-held))
  :doc "require: expiry never fences"
  (niwa-inbox-test--with-workspace
    (niwa-writer-test--with-sleeper sleeper
      (apply #'niwa-writer-test--forge workspace 1
             (niwa-writer-test--identity-of sleeper))
      (set-file-times (file-name-concat (niwa-writer-test--dir workspace)
                                        "gen-0000000001.eld")
                      (encode-time 0 0 0 1 1 2000))
      (should-error (niwa-workspace-writer-require workspace)
                    :type 'niwa-workspace-writer-held)))
  :doc "require: contender with stale snapshot loses"
  (niwa-inbox-test--with-workspace
    (let ((sleeper (niwa-writer-test--spawn-sleeper)) identity)
      (setq identity (niwa-writer-test--identity-of sleeper))
      (delete-process sleeper)
      (niwa-test--await 5 "sleeper not reaped"
        (null (niwa-workspace-writer--identity (plist-get identity :pid))))
      (apply #'niwa-writer-test--forge workspace 1 identity)
      (niwa-writer-test--with-sleeper rival
        ;; The rival wins generation 2 after we judged generation 1 dead.
        (let ((niwa-workspace-writer--before-claim-hook
               (list (lambda ()
                       (setq niwa-workspace-writer--before-claim-hook nil)
                       (apply #'niwa-writer-test--forge workspace 2
                              (niwa-writer-test--identity-of rival))))))
          (should-error (niwa-workspace-writer-require workspace)
                        :type 'niwa-workspace-writer-held))
        (should (equal '("gen-0000000001.eld" "gen-0000000002.eld")
                       (niwa-writer-test--generations workspace))))))
  :doc "require: never trusts a remembered claim"
  (niwa-inbox-test--with-workspace
    (should (= 1 (niwa-workspace-writer-require workspace)))
    (niwa-writer-test--with-sleeper rival
      (apply #'niwa-writer-test--forge workspace 2
             (niwa-writer-test--identity-of rival))
      (should-error (niwa-workspace-writer-require workspace)
                    :type 'niwa-workspace-writer-held)))
  :doc "require: incomplete self identity holds before claiming"
  (niwa-inbox-test--with-workspace
    (dolist (missing '(:pid-ns :boot-id :uid :starttime))
      (cl-letf (((symbol-function 'niwa-workspace-writer--identity)
                 (lambda (_pid)
                   (let ((id (copy-sequence
                              '(:boot-id "b" :pid-ns "pid:[1]" :uid 1 :pid 2 :starttime 3))))
                     (plist-put id missing nil)))))
        (should-error (niwa-workspace-writer-require workspace)
                      :type 'niwa-workspace-writer-held)
        (should-not (file-directory-p (niwa-writer-test--dir workspace))))))
  :doc "require: earlier boot claim holds"
  (niwa-inbox-test--with-workspace
    (niwa-writer-test--forge workspace 1 :boot-id "an-earlier-boot" :pid 5)
    (should-error (niwa-workspace-writer-require workspace)
                  :type 'niwa-workspace-writer-held)
    (should (equal '("gen-0000000001.eld") (niwa-writer-test--generations workspace)))))

;;; Outbox gating

(niwa-deftest niwa-workspace-outbox-deliver/held-claim (:quiet t)
  ,test
  (test)
  :doc "deliver: held leaves send staged and never calls adapter"
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox--bind workspace connection "th-h" "sess-h")
    (let* ((send-id (plist-get (niwa-workspace-outbox-stage
                                workspace connection "ev-h" "Hi" "sess-h" "th-h")
                               :id))
           (calls 0)
           (counting (make-niwa-writer-test--gate :run (lambda (&rest _) (cl-incf calls)))))
      (niwa-writer-test--with-sleeper rival
        (apply #'niwa-writer-test--forge workspace 2
               (niwa-writer-test--identity-of rival))
        (should-error (niwa-recording-test--start workspace connection)
                      :type 'niwa-workspace-writer-held)
        (should-not (gethash (niwa-connector--key workspace connection) niwa-connector--instances))
        (should (eq 'held (niwa-workspace-outbox-deliver workspace send-id counting)))
        (niwa-workspace-outbox-replay workspace counting)
        (should (= 0 calls))
        (should (eq 'staged (plist-get (niwa-workspace-outbox-find-send workspace send-id)
                                       :status)))
        (should-error (niwa-workspace-outbox-stage
                       workspace connection "ev-h2" "Again" "sess-h" "th-h")
                      :type 'niwa-workspace-writer-held))))
  :doc "deliver: os or file failure holds with a reason"
  (niwa-inbox-test--with-workspace
    (niwa-workspace-inbox--bind workspace connection "th-o" "sess-o")
    (let ((send-id (plist-get (niwa-workspace-outbox-stage
                               workspace connection "ev-o" "Hi" "sess-o" "th-o")
                              :id)))
      (niwa-writer-test--reset workspace)
      ;; No claim directory can be made: a file sits in its place.
      (write-region "" nil (niwa-writer-test--dir workspace))
      (let ((err (should-error (niwa-workspace-writer-require workspace)
                               :type 'niwa-workspace-writer-held)))
        (should (string-match-p "claim files" (cadr err))))
      (should (eq 'held (niwa-workspace-outbox-deliver workspace send-id nil)))
      (delete-file (niwa-writer-test--dir workspace))
      ;; No /proc identity (not Linux): held, naming the requirement.
      (cl-letf (((symbol-function 'niwa-workspace-writer--identity) (lambda (_) nil)))
        (let ((err (should-error (niwa-workspace-writer-require workspace)
                                 :type 'niwa-workspace-writer-held)))
          (should (string-match-p "Linux /proc" (cadr err)))))
      (should (eq 'staged (plist-get (niwa-workspace-outbox-find-send workspace send-id)
                                     :status))))))

;;; Two real Emacs processes
;; The test Emacs is itself a host: it must not stage before the child does,
;; or it would hold the claim.

(defun niwa-writer-test--receiver-log (root)
  "Return the receiver's attempt log under ROOT."
  (file-name-concat root "receiver.log"))

(defun niwa-writer-test--attempts (root)
  "Count the adapter attempts the receiver recorded under ROOT."
  (let ((file (niwa-writer-test--receiver-log root)))
    (if (file-exists-p file)
        (with-temp-buffer (insert-file-contents file) (count-lines (point-min) (point-max)))
      0)))

(defun niwa-writer-test--child-output (process)
  "Return PROCESS's output as ASCII, safe to put in a failure message."
  (replace-regexp-in-string "[^[:ascii:]]" "?"
                            (with-current-buffer (process-buffer process) (buffer-string))))

(defun niwa-writer-test--spawn-emacs (root connection body)
  "Start a child Emacs on workspace ROOT and CONNECTION running the form BODY."
  (make-process
   :name "writer-test-host" :noquery t
   :buffer (generate-new-buffer " *writer-test-host*")
   :command (list (expand-file-name invocation-name invocation-directory)
                  "-Q" "--batch"
                  "--eval" (format "(setq load-path '%S)" load-path)
                  "--eval" "(require 'niwa-workspace-outbox)"
                  "--load" (symbol-file 'make-niwa-writer-test--gate 'defun)
                  "--eval" (format "(let ((workspace (niwa-workspace-get-or-create
                                                     'project \"test-id\" %S \"child\"))
                                          (root %S) (connection %S))
                                      %S)"
                                   root root connection body))))

(niwa-deftest niwa-workspace-writer/non-writer-cannot-resurrect-released-observers (:quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((root (niwa-workspace-root workspace))
           (settings (niwa-workspace-inbox-connection-settings workspace connection))
           (message (list :type 'MAIL :recipient "/root" :sender (concat "/inbox/" connection)
                          :id (niwa-workspace-inbox--mail-id connection "event" 1)
                          :meta (list :connection connection :thread-id "thread" :event-id "event" :epoch 1)))
           child)
      (niwa-workspace-writer-require workspace)
      (niwa-workspace-inbox--tx
       workspace connection "thread" nil
       (lambda (record)
         (setf (plist-get record :owner) '(:session "primary" :rule "alice-rule" :kind start :lead "event"))
         (plist-put record :events
                    (list (list :event-id "event" :phase 'claimed :epoch 1 :role 'start
                                :recipient "primary" :observers '("observer" "pending")
                                :admission (niwa-workspace-inbox--admission-proof settings "alice-rule" t))))))
      (niwa-workspace-inbox--change-observer workspace connection "thread" "observer" t)
      (niwa-workspace-inbox--change-observer workspace connection "thread" "pending" t)
      (unwind-protect
          (progn
            (setq child
                  (niwa-writer-test--spawn-emacs
                   root connection
                   `(let ((session (niwa-session-create "Observer" workspace root "observer"))
                          (message ',message)
                          (write-store (symbol-function 'niwa-workspace-inbox--write)))
                      (cl-letf (((symbol-function 'niwa-workspace-inbox--write)
                                 (lambda (workspace store)
                                   ;; Hold the non-writer exactly between its read and write.
                                   (write-region "" nil (file-name-concat root "stale-read") nil 'silent)
                                   (while (not (file-exists-p (file-name-concat root "released")))
                                     (sleep-for 0.02))
                                   (funcall write-store workspace store))))
                        (unless (niwa-workspace-inbox--claim-dispatch session message)
                          (write-region "" nil (file-name-concat root "dispatched") nil 'silent)))
                      (write-region "" nil (file-name-concat root "finished") nil 'silent))))
            (niwa-test--await 10 "Contender did not reach a decision"
              (or (file-exists-p (file-name-concat root "stale-read"))
                  (file-exists-p (file-name-concat root "finished"))))
            (niwa-workspace-inbox-release workspace connection "thread")
            (should-not (niwa-workspace-inbox-thread-binding workspace connection "thread"))
            (write-region "" nil (file-name-concat root "released") nil 'silent)
            (niwa-test--await 10 "Contender did not finish" (not (process-live-p child)))
            (should (file-exists-p (file-name-concat root "finished")))
            (should-not (niwa-workspace-inbox-thread-binding workspace connection "thread"))
            (should-not (file-exists-p (file-name-concat root "dispatched")))
            ;; Re-subscribing the same recipient cannot revive its old copy.
            (niwa-workspace-inbox--bind workspace connection "thread" "primary" "alice-rule")
            (should (= 2 (plist-get (niwa-workspace-inbox--thread-record workspace connection "thread") :epoch)))
            (niwa-workspace-inbox--change-observer workspace connection "thread" "observer" t)
            (should (niwa-workspace-inbox--claim-dispatch
                     (niwa-session-create "Observer" workspace root "observer") message)))
        (when child
          (when (process-live-p child) (kill-process child))
          (kill-buffer (process-buffer child)))))))

(defun niwa-writer-test--attempt-adapter (workspace root)
  "Return a WORKSPACE adapter that logs each attempt under ROOT, then accepts."
  (make-niwa-writer-test--gate
   :run (lambda (record callback)
     (write-region (concat (plist-get record :id) "\n") nil
                   (niwa-writer-test--receiver-log root) 'append 'silent)
     (niwa-workspace-outbox-write-ack workspace (plist-get record :id) record)
     (funcall callback t))))

(defconst niwa-writer-test--stage-form
  '(let ((send-id (plist-get (niwa-workspace-outbox-stage
                              workspace connection "ev-x" "text" "sess-x" "th-x")
                             :id)))
     (write-region send-id nil (file-name-concat root "send-id") nil 'silent))
  "Child body fragment: claim the Outbox by staging, and publish the send id.")

(defconst niwa-writer-test--park-at-effect-form
  '(niwa-workspace-outbox-deliver
    workspace (with-temp-buffer (insert-file-contents (file-name-concat root "send-id"))
                                (buffer-string))
    (make-niwa-writer-test--gate
     :run (lambda (record callback)
       ;; Past every ownership check: signal, then wait for permission.
       (write-region "" nil (file-name-concat root "at-effect") nil 'silent)
       (while (not (file-exists-p (file-name-concat root "go"))) (sleep-for 0.02))
       (write-region (concat (plist-get record :id) "\n") nil
                     (file-name-concat root "receiver.log") 'append 'silent)
       (niwa-workspace-outbox-write-ack workspace (plist-get record :id) record)
       (funcall callback t))))
  "Child body fragment: deliver, parking at the effect until a `go' file exists.")

(defun niwa-writer-test--read-send-id (root)
  "Return the send id the child published under ROOT."
  (with-temp-buffer (insert-file-contents (file-name-concat root "send-id"))
                    (buffer-string)))

(defmacro niwa-writer-test--with-child (body ready-file &rest forms)
  "Run FORMS while a child Emacs runs BODY on the workspace and creates READY-FILE.
Binds `root', `old' and `send-id'; SIGKILLs the child on exit."
  (declare (indent 2))
  `(niwa-inbox-test--with-workspace
     (let* ((root (niwa-workspace-root workspace))
            (old (niwa-writer-test--spawn-emacs
                  root connection
                  (list 'progn '(niwa-workspace-inbox--bind workspace connection "th-x" "sess-x") ,body)))
            send-id)
       (unwind-protect
           (progn
             (niwa-test--await 30 (format "child never created %s: %s" ,ready-file
                                          (niwa-writer-test--child-output old))
               (file-exists-p (file-name-concat root ,ready-file)))
             (setq send-id (niwa-writer-test--read-send-id root))
             ,@forms)
         (when (process-live-p old) (signal-process old 'CONT) (kill-process old))
         (kill-buffer (process-buffer old))))))

(defconst niwa-writer-test--stage-and-park
  `(progn ,niwa-writer-test--stage-form ,niwa-writer-test--park-at-effect-form))

(niwa-deftest niwa-workspace-writer/live-old-writer-paused-after-final-check-is-not-fenced-by-a-new-host
  (:quiet t)
  (niwa-writer-test--with-child niwa-writer-test--stage-and-park "at-effect"
    ;; The old host passed its final check; freeze it exactly there.
    (signal-process old 'STOP)
    (let ((contender (niwa-writer-test--attempt-adapter workspace root)))
      (should (eq 'held (niwa-workspace-outbox-deliver workspace send-id contender)))
      (niwa-workspace-outbox-replay workspace contender)
      (should (= 0 (niwa-writer-test--attempts root)))
      ;; The paused host's in-flight send is not turned into `unknown'.
      (should (eq 'sending (plist-get (niwa-workspace-outbox-find-send workspace send-id)
                                      :status)))
      (write-region "" nil (file-name-concat root "go") nil 'silent)
      (signal-process old 'CONT)
      (niwa-test--await 30 "old host never finished" (not (process-live-p old)))
      (should (= 1 (niwa-writer-test--attempts root)))
      (should (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace send-id)
                                   :status))))))

(niwa-deftest niwa-workspace-writer/killed-old-writer-is-taken-over-and-its-send-stays-unknown
  (:quiet t)
  (niwa-writer-test--with-child niwa-writer-test--stage-and-park "at-effect"
    (kill-process old)
    (niwa-test--await 30 "old host still alive" (not (process-live-p old)))
    (let ((contender (niwa-writer-test--attempt-adapter workspace root)))
      (niwa-workspace-outbox-replay workspace contender)
      (niwa-workspace-outbox-replay workspace contender)
      (should (= 0 (niwa-writer-test--attempts root)))
      (should (eq 'unknown (plist-get (niwa-workspace-outbox-find-send workspace send-id)
                                      :status)))
      (should (= 2 (niwa-workspace-writer-require workspace))))))

;; The effect happened (receiver appended) but the host died before any ack.
(defconst niwa-writer-test--attempt-then-park
  '(niwa-workspace-outbox-deliver
    workspace (with-temp-buffer (insert-file-contents (file-name-concat root "send-id"))
                                (buffer-string))
    (make-niwa-writer-test--gate
     :run (lambda (record _callback)
       (write-region (concat (plist-get record :id) "\n") nil
                     (file-name-concat root "receiver.log") 'append 'silent)
       (write-region "" nil (file-name-concat root "attempted") nil 'silent)
       (sleep-for 300))))
  "Child body fragment: append to the receiver, then park before any ack.")

(niwa-deftest niwa-workspace-writer/old-writer-killed-after-the-attempt-stays-unknown-with-one-attempt
  (:quiet t)
  (niwa-writer-test--with-child
      `(progn ,niwa-writer-test--stage-form ,niwa-writer-test--attempt-then-park)
      "attempted"
    (should (= 1 (niwa-writer-test--attempts root)))
    (kill-process old)
    (niwa-test--await 30 "old host still alive" (not (process-live-p old)))
    (let ((contender (niwa-writer-test--attempt-adapter workspace root)))
      (niwa-workspace-outbox-replay workspace contender)
      (niwa-workspace-outbox-replay workspace contender)
      (should (eq 'unknown (plist-get (niwa-workspace-outbox-find-send workspace send-id)
                                      :status)))
      (should (= 1 (niwa-writer-test--attempts root))))))

(niwa-deftest niwa-workspace-writer/staged-send-is-delivered-once-after-the-old-writer-dies
  (:quiet t)
  (niwa-writer-test--with-child
      `(progn ,niwa-writer-test--stage-form
              (write-region "" nil (file-name-concat root "claimed") nil 'silent)
              (sleep-for 300))
      "claimed"
    (let ((contender (niwa-writer-test--attempt-adapter workspace root)))
      (should (eq 'held (niwa-workspace-outbox-deliver workspace send-id contender)))
      (should (= 0 (niwa-writer-test--attempts root)))
      (kill-process old)
      (niwa-test--await 30 "old host still alive" (not (process-live-p old)))
      (niwa-workspace-outbox-deliver workspace send-id contender)
      (should (= 1 (niwa-writer-test--attempts root)))
      (should (eq 'sent (plist-get (niwa-workspace-outbox-find-send workspace send-id)
                                   :status))))))

(provide 'test-niwa-workspace-writer)
;;; test-niwa-workspace-writer.el ends here
