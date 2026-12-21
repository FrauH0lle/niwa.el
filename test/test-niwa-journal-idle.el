;;; test-niwa-journal-idle.el -- Idle journal sealing and maintenance tests -*- lexical-binding: t -*-

;;; Commentary:

;; Real sessions, captures and timers; the downstream schedulers are recorded
;; where a case asserts which opportunities were queued.

;;; Code:

(require 'niwa-journal-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-journal-test-support"))
(require 'niwa-journal-capture)
(require 'niwa-journal-idle)
(require 'niwa-session-publication)
(require 'niwa-session-control-fs)
(require 'niwa-session-durability)
(require 'niwa-session-publication-test-helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-session-publication-test-helpers"))

(defvar niwa--agent-invocation)

(defun niwa-test-journal-idle--drain ()
  "Wait until due idle seals have left their transport queue."
  (with-timeout (5 (ert-fail "Idle seal did not run"))
    (while (> (hash-table-count niwa-journal-idle--seal-pending) 0)
      (accept-process-output nil 0.01))))

(defmacro niwa-test-journal-idle--recording (calls &rest body)
  "Run BODY recording downstream scheduler calls into CALLS."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'niwa-journal-process-schedule)
              (lambda (workspace &optional recover)
                (push (list 'process workspace recover) ,calls)))
             ((symbol-function 'niwa-memory-pass-schedule)
              (lambda (workspace) (push (list 'pass workspace) ,calls)))
             ((symbol-function 'niwa-journal-cleanup-schedule)
              (lambda (workspace &optional _force) (push (list 'cleanup workspace) ,calls))))
     ,@body))

(defun niwa-test-journal-idle--race (action)
  "Run ACTION at the first event-loop opportunity after idle seal dispatch.
Pause a detached seal before verification for renewal, or after all proofs
for release and checkpoint publication.  A reserved synchronous seal must
already be durable when control returns to the next event."
  (niwa-test-journal-capture--with-portable-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "Request" "Result")
     (let* ((workspace (niwa-session-workspace session))
            (capture (car (niwa-journal-capture-list workspace)))
            (seal (niwa-journal-capture-file workspace (plist-get capture :id) "seal.json"))
            (paused (file-name-concat (niwa-workspace-root workspace) "paused"))
            (resume (lambda ()
                      (write-region "" nil (concat paused ".continue") nil 'silent)
                      (should (niwa-session-control-fs-wait-async 5))))
            (before (eq action 'renew))
            (point (if before "if [[ -n $held ]]; then\n" "  pin_parent \"$parent\""))
            (guard (if before "[[ -n $lock_directory && $* == *seal.json* ]]"
                     "[[ -n $lock_directory && $op == create* && $leaf == seal.json ]]"))
            calls)
       (unwind-protect
           (niwa-test-journal-idle--recording calls
             (let ((niwa-session-control-fs--program-script
                    (string-replace
                     point (concat "if " guard "; then\n"
                                   "  marker=" (shell-quote-argument paused) "\n"
                                   "  : >\"$marker\"\n"
                                   "  for i in {1..1000}; do test -e \"$marker.continue\" && break; sleep .01; done\n"
                                   "  test -e \"$marker.continue\" || exit 79\nfi\n" point)
                     niwa-session-control-fs--program-script)))
               (niwa-journal-idle--seal-due session buffer (niwa-session-turn-count session))
               (niwa-test--await 5 "Neither a completed seal nor a paused writer"
                 (or (file-exists-p seal) (file-exists-p paused))))
             (pcase action
               ('publish
                (let ((niwa-journal-enabled nil))
                  (niwa-test-journal-capture--turn session buffer "Second" "Result"))
                (let ((prepared (niwa-journal-capture--prepare
                                 session (niwa-journal-capture--freeze-policy)
                                 (niwa-workspace-identity-client))))
                  (funcall resume)
                  (should (niwa-session-durability-call-with-reserved-lease
                           session (lambda () (niwa-journal-capture--publish session prepared))))
                  (let ((turns (cl-mapcan
                                (lambda (record) (copy-sequence (plist-get (plist-get record :metadata) :turns)))
                                (niwa-journal-capture-list workspace))))
                    (should (equal '(1 2) (sort turns #'<))))))
               ('release
                (niwa-session-durability-lease-release (niwa-session-save-path session) session)
                (should-not (niwa-session-lease session))
                (let ((released (file-exists-p seal)))
                  (funcall resume)
                  (should (eq released (file-exists-p seal)))))
               ('renew
                (let ((bytes (plist-get (niwa-session-lease session) :bytes))
                      (niwa-session-lease-seconds (+ niwa-session-lease-seconds 10)))
                  (niwa-session-durability-heartbeat session)
                  (niwa-test--await 5 "Heartbeat did not settle"
                    (not (niwa-session-lease-renewal-job session)))
                  (should-not (equal bytes (plist-get (niwa-session-lease session) :bytes))))
                (funcall resume)
                (niwa-test-journal-idle--drain)
                (should (eq 'idle (niwa-journal-capture-trigger workspace capture))))))
         (funcall resume))))))

(niwa-deftest niwa-journal-idle-arm-seal
  (:vars* ((niwa-journal-idle--inhibit-scheduling nil)
           (niwa-journal-seal-idle-minutes 20)
           (niwa-journal-idle-maintenance-minutes 10))
   :after-each ((niwa-journal-idle-stop-all)))
  ,test
  (test)
  :doc "each completed root turn restarts one seal period and starts maintenance"
  (niwa-test-journal-capture--with-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "First" "First result")
     (let ((first (gethash session niwa-journal-idle--seal-timers)))
       (should (timerp first))
       (should (memq first timer-list))
       (should (memq niwa-journal-idle--maintenance-timer timer-list))
       (niwa-test-journal-capture--turn session buffer "Second" "Second result")
       (let ((second (gethash session niwa-journal-idle--seal-timers)))
         (should (timerp second))
         (should-not (eq first second))
         (should-not (memq first timer-list))
         (should (equal (list session buffer 2) (timer--args second)))))))

  :doc "killing the root buffer cancels its armed seal"
  (niwa-test-journal-capture--with-session
   (lambda (session buffer)
     (niwa-journal-idle-arm-seal session buffer)
     (let ((timer (gethash session niwa-journal-idle--seal-timers)))
       (should (timerp timer))
       (with-current-buffer buffer (set-buffer-modified-p nil))
       (let ((niwa-journal-enabled nil)) (kill-buffer buffer))
       (should-not (gethash session niwa-journal-idle--seal-timers))
       (should-not (memq timer timer-list)))))

  :doc "disabled sealing or journaling arms no seal but still maintains the workspace"
  (niwa-test-journal-capture--with-session
   (lambda (session buffer)
     (let ((niwa-journal-seal-idle-minutes nil))
       (niwa-journal-idle-arm-seal session buffer))
     (let ((niwa-journal-enabled nil))
       (niwa-journal-idle-arm-seal session buffer))
     (should (= 0 (hash-table-count niwa-journal-idle--seal-timers)))
     (should (timerp niwa-journal-idle--maintenance-timer))))

  :doc "inhibited scheduling arms nothing"
  (niwa-test-journal-capture--with-session
   (lambda (session buffer)
     (let ((niwa-journal-idle--inhibit-scheduling t))
       (niwa-journal-idle-arm-seal session buffer))
     (should (= 0 (hash-table-count niwa-journal-idle--seal-timers)))
     (should-not niwa-journal-idle--maintenance-timer))))

(niwa-deftest niwa-journal-idle--seal-due
  (:vars* ((niwa-journal-idle--inhibit-scheduling nil)
           (niwa-journal-seal-idle-minutes 20)
           (niwa-journal-idle-maintenance-minutes nil))
   :after-each ((niwa-journal-idle-stop-all)))
  ,test
  (test)
  :doc "a quiet session seals its ready checkpoint with the idle trigger and queues processing"
  (niwa-test-journal-capture--with-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "Request" "Result")
     (let* ((workspace (niwa-session-workspace session))
            (capture (car (niwa-journal-capture-list workspace)))
            calls)
       (should-not (niwa-journal-capture-trigger workspace capture))
       (niwa-test-journal-idle--recording calls
         (niwa-journal-idle--seal-due session buffer (niwa-session-turn-count session))
         (niwa-test-journal-idle--drain))
       (should (eq 'idle (niwa-journal-capture-trigger workspace capture)))
       (should (equal (list (list 'process workspace nil)) calls))
       (should-not (gethash session niwa-journal-idle--seal-timers))
       ;; Later work forms a new checkpoint outside the sealed one.
       (niwa-test-journal-capture--turn session buffer "Later" "Later result")
       (should (= 2 (length (niwa-journal-capture-list workspace)))))))

  :doc "idle sealing follows only source pins and yields before mutating"
  (niwa-test-journal-capture--with-portable-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "Request" "Result")
     (let* ((workspace (niwa-session-workspace session))
            (capture (car (niwa-journal-capture-list workspace)))
            (turn (niwa-session-turn-count session))
            (read-capture (symbol-function 'niwa-journal-capture-read))
            calls scanned read)
       (should (equal (list (plist-get capture :id))
                      (niwa-journal-pins-capture-ids (niwa-session-save-path session))))
       (niwa-test-journal-idle--recording calls
         (cl-letf (((symbol-function 'niwa-journal-capture-list)
                    (lambda (&rest _) (setq scanned t) (list capture)))
                   ((symbol-function 'niwa-journal-capture-read)
                    (lambda (&rest args)
                      (prog1 (apply read-capture args)
                        ;; A newer turn wins between selection and the seal.
                        (unless read
                          (setq read t)
                          (cl-incf (niwa-session-turn-count session))
                          (niwa-journal-idle-arm-seal session buffer))))))
           (niwa-journal-idle--seal-due session buffer turn)
           (niwa-test-journal-idle--drain)
           (should read)
           (should-not calls)
           (should-not (niwa-journal-capture-trigger workspace capture))
           (should (gethash session niwa-journal-idle--seal-timers))
           (niwa-journal-idle--seal-due session buffer (1+ turn))
           (niwa-test-journal-idle--drain)))
       (should-not scanned)
       (should (eq 'idle (niwa-journal-capture-trigger workspace capture)))
       (should (equal (list (list 'process workspace nil)) calls)))))

  :doc "a request or publication starting after selection cannot lose the idle seal"
  (dolist (interruption '(request publication))
    (niwa-test-journal-capture--with-portable-session
     (lambda (session buffer)
       (niwa-session-set-root-buffer session buffer)
       (niwa-test-journal-capture--turn session buffer "Request" "Result")
       (let* ((workspace (niwa-session-workspace session))
              (capture (car (niwa-journal-capture-list workspace)))
              (turn (niwa-session-turn-count session))
              (pending niwa-journal-idle--seal-pending)
              calls)
         (niwa-test-journal-idle--recording calls
           (niwa-journal-idle--seal-due session buffer turn)
           ;; Run only enumeration and selection.  The seal must still be a
           ;; separately queued timer when the competing work starts.
           (dotimes (_ 2)
             (let ((timer (gethash session pending))
                   (niwa-transport--background-resume-at 0))
               (should (timerp timer))
               (cancel-timer timer)
               (apply (timer--function timer) (timer--args timer))))
           (should (timerp (gethash session pending)))
           (should-not calls)
           (if (eq interruption 'request)
               (with-current-buffer buffer
                 (let ((niwa--current-request 'running))
                   (niwa-test-journal-idle--drain))) ; fails, no new turn
             (cl-letf (((symbol-function 'niwa-session-publication-busy-p)
                        (lambda (_session) t)))
               (niwa-test-journal-idle--drain)))
           (should-not (niwa-journal-capture-trigger workspace capture))
           (let ((retry (gethash session niwa-journal-idle--seal-timers)))
             (should (timerp retry))
             (when (eq interruption 'publication)
               (let ((scan (nth 3 (timer--args retry))))
                 (should (equal capture (car (plist-get scan :candidate))))
                 (should (equal (list (plist-get capture :id)) (plist-get scan :ids)))))
             (apply (timer--function retry) (timer--args retry)))
           (niwa-test-journal-idle--drain))
         (should (eq 'idle (niwa-journal-capture-trigger workspace capture)))
         (should (equal (list (list 'process workspace nil)) calls))))))

  :doc "a successor prepared after dispatch cannot overlap a late seal"
  (niwa-test-journal-idle--race 'publish)

  :doc "a detached seal cannot commit after lease release"
  (niwa-test-journal-idle--race 'release)

  :doc "a heartbeat after dispatch cannot strand the quiet checkpoint"
  (niwa-test-journal-idle--race 'renew)

  :doc "the reserved create rechecks selected bytes and preserves an intervening seal"
  (niwa-test-journal-capture--with-portable-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "Request" "Result")
     (let* ((workspace (niwa-session-workspace session))
            (capture (car (niwa-journal-capture-list workspace)))
            (id (plist-get capture :id))
            (path (niwa-journal-capture-file workspace id "capture.json"))
            (candidate (niwa-journal-capture-idle-candidate workspace id)))
       ;; Even a still-valid descriptor is not the one verified before yielding.
       (write-region " " nil path t 'silent)
       (should-error (niwa-journal-capture-seal-idle session buffer candidate #'always)
                     :type 'file-error)
       (should-not (niwa-journal-capture-trigger workspace capture))
       (setq candidate (niwa-journal-capture-idle-candidate workspace id))
       (should (niwa-journal-capture-seal session buffer 'clear (list capture)))
       (should (eq 'clear (niwa-journal-capture-seal-idle session buffer candidate #'always)))
       (should (eq 'clear (niwa-journal-capture-trigger workspace capture))))))

  :doc "a newer turn during reservation abandons this seal without replacing the new timer"
  (niwa-test-journal-capture--with-portable-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "Request" "Result")
     (let* ((workspace (niwa-session-workspace session))
            (capture (car (niwa-journal-capture-list workspace)))
            (turn (niwa-session-turn-count session))
            (reserve (symbol-function 'niwa-session-durability-call-with-reserved-lease))
            timer calls)
       (niwa-test-journal-idle--recording calls
         (cl-letf (((symbol-function 'niwa-session-durability-call-with-reserved-lease)
                    (lambda (owner function)
                      (funcall reserve owner
                               (lambda ()
                                 (cl-incf (niwa-session-turn-count session))
                                 (niwa-journal-idle-arm-seal session buffer)
                                 (setq timer (gethash session niwa-journal-idle--seal-timers))
                                 (funcall function))))))
           (niwa-journal-idle--seal-due session buffer turn)
           (niwa-test-journal-idle--drain)))
       (should-not calls)
       (should-not (niwa-journal-capture-trigger workspace capture))
       (should (timerp timer))
       (should (eq timer (gethash session niwa-journal-idle--seal-timers))))))

  :doc "a busy session publication defers the seal instead of draining it inline"
  (niwa-test-journal-capture--with-portable-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "Request" "Result")
     (let* ((workspace (niwa-session-workspace session))
            (capture (car (niwa-journal-capture-list workspace)))
            (reserve (symbol-function 'niwa-session-durability-reserve-publication-lease-async))
            ;; Before the fix the seal drained inline until this deadline.
            (niwa-session-publication--barrier-seconds 1)
            continuation calls
            (release (lambda ()
                       (when continuation
                         (funcall (prog1 continuation (setq continuation nil)))))))
       (should (niwa-session-publication-async-eligible-p session))
       (cl-letf (((symbol-function 'niwa-session-durability-reserve-publication-lease-async)
                  (lambda (owner callback)
                    (funcall reserve owner
                             (lambda (ok err)
                               (setq continuation (lambda () (funcall callback ok err))))))))
         (test-niwa-publication-async--send session "busy" #'ignore)
         (test-niwa-publication-async--wait (lambda () continuation))
         ;; A failed assertion must not leave teardown draining the held job.
         (unwind-protect
             (progn
               (should (niwa-session-publication-busy-p session))
               (niwa-test-journal-idle--recording calls
                 (let ((start (float-time)))
                   (niwa-journal-idle--seal-due session buffer (niwa-session-turn-count session))
                   (niwa-test-journal-idle--drain)
                   (should (< (- (float-time) start) 0.5)))
                 (should-not (niwa-journal-capture-trigger workspace capture))
                 (let ((retry (gethash session niwa-journal-idle--seal-timers)))
                   (should (equal 5 (plist-get (nth 3 (timer--args retry)) :delay)))
                   ;; Still busy: the next retry backs off instead of polling.
                   (apply (timer--function retry) (timer--args retry))
                   (niwa-test-journal-idle--drain)
                   (setq retry (gethash session niwa-journal-idle--seal-timers))
                   (should (equal 10 (plist-get (nth 3 (timer--args retry)) :delay)))
                   (should-not (niwa-journal-capture-trigger workspace capture))
                   ;; A zero-minute period cannot collapse the backoff to zero.
                   (let ((niwa-journal-seal-idle-minutes 0))
                     (apply (timer--function retry) (timer--args retry))
                     (niwa-test-journal-idle--drain))
                   (setq retry (gethash session niwa-journal-idle--seal-timers))
                   (should (equal 5 (plist-get (nth 3 (timer--args retry)) :delay)))
                   (funcall release)
                   (test-niwa-publication-async--wait
                    (lambda () (not (niwa-session-publication-busy-p session))))
                   (apply (timer--function retry) (timer--args retry)))
                 (niwa-test-journal-idle--drain)))
           (funcall release)))
       (should (eq 'idle (niwa-journal-capture-trigger workspace capture)))
       (should (equal (list (list 'process workspace nil)) calls)))))

  :doc "unresolved publication restarts the period instead of polling, then seals after recovery"
  (niwa-test-journal-capture--with-portable-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "Request" "Result")
     (let* ((workspace (niwa-session-workspace session))
            (capture (car (niwa-journal-capture-list workspace)))
            (turn (niwa-session-turn-count session))
            calls)
       ;; The head write runs but its result and every observation are lost.
       (let ((commit (symbol-function 'niwa-session-durability-commit-publication-head-async))
             diagnostics)
         (niwa-test--with-captured-diagnostics diagnostics
           (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head-async)
                      (lambda (owner head callback)
                        (funcall commit owner head
                                 (lambda (_ok _err)
                                   (funcall callback nil '(file-error "Lost head result"))))))
                     ((symbol-function 'niwa-session-durability-observe-publication-head-async)
                      (lambda (_owner callback)
                        (funcall callback nil '(file-error "Head temporarily unreadable")))))
             (test-niwa-publication-async--send session "unresolved" #'ignore)
             (test-niwa-publication-async--wait
              (lambda () (niwa-session-pending-publication session)))))
         (should (string-match-p "Critical session publication failed" diagnostics)))
       (should (niwa-session-publication-busy-p session))
       ;; A failed assertion must not leave teardown on the unresolved job.
       (unwind-protect
           (niwa-test-journal-idle--recording calls
             (niwa-journal-idle--seal-due session buffer turn)
             (niwa-test-journal-idle--drain)
             (let ((period (gethash session niwa-journal-idle--seal-timers)))
               (should (equal (list session buffer turn (list :delay 1200)) (timer--args period)))
               (should (> (float-time (time-subtract (timer--time period) nil)) 60))
               ;; A zero-minute period still waits instead of retrying at once.
               (let ((niwa-journal-seal-idle-minutes 0))
                 (niwa-journal-idle--seal-due session buffer turn)
                 (niwa-test-journal-idle--drain))
               (setq period (gethash session niwa-journal-idle--seal-timers))
               (should (> (float-time (time-subtract (timer--time period) nil)) 4))
               (should-not (niwa-journal-capture-trigger workspace capture))
               (should (niwa-session-publication-retry session))
               (should-not (niwa-session-publication-busy-p session))
               (apply (timer--function period) (timer--args period)))
             (niwa-test-journal-idle--drain))
         (when (niwa-session-pending-publication session)
           (ignore-errors (niwa-session-publication-retry session))))
       (should (eq 'idle (niwa-journal-capture-trigger workspace capture)))
       (should (equal (list (list 'process workspace nil)) calls)))))

  :doc "a newer completed turn leaves the stale period without sealing or re-arming"
  (niwa-test-journal-capture--with-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "Request" "Result")
     (let ((workspace (niwa-session-workspace session)))
       (niwa-journal-idle--seal-due session buffer (1- (niwa-session-turn-count session)))
       (should (= 0 (hash-table-count niwa-journal-idle--seal-pending)))
       (should-not (niwa-journal-capture-trigger
                    workspace (car (niwa-journal-capture-list workspace)))))))

  :doc "a running request restarts the period instead of sealing"
  (niwa-test-journal-capture--with-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-test-journal-capture--turn session buffer "Request" "Result")
     (let ((workspace (niwa-session-workspace session))
           (turn (niwa-session-turn-count session)))
       (niwa-journal-idle-stop-all)
       (with-current-buffer buffer (setq-local niwa--current-request 'running))
       (unwind-protect
           (progn
             (niwa-journal-idle--seal-due session buffer turn)
             (should (= 0 (hash-table-count niwa-journal-idle--seal-pending)))
             (should (equal (list session buffer turn)
                            (timer--args (gethash session niwa-journal-idle--seal-timers))))
             (should-not (niwa-journal-capture-trigger
                          workspace (car (niwa-journal-capture-list workspace)))))
         (with-current-buffer buffer (setq-local niwa--current-request nil)))))))

(niwa-deftest niwa-journal-idle--quiet-p ()
  ,test
  (test)
  :doc "requires the live root buffer, no running request and an unchanged turn"
  (let* ((root (make-temp-file "niwa-journal-idle-" t))
         (session (niwa-session--create :workspace (niwa-workspace--create :root root)
                                           :turn-count 3))
         (buffer (generate-new-buffer " *journal-idle-quiet*")))
    (unwind-protect
        (progn
          (with-current-buffer buffer (setq-local niwa--session session))
          (should-not (niwa-journal-idle--quiet-p session buffer 3))
          (niwa-session-set-root-buffer session buffer)
          (should (niwa-journal-idle--quiet-p session buffer 3))
          (should-not (niwa-journal-idle--quiet-p session buffer 2))
          (with-current-buffer buffer (setq-local niwa--current-request 'running))
          (should-not (niwa-journal-idle--quiet-p session buffer 3))
          (kill-buffer buffer)
          (should-not (niwa-journal-idle--quiet-p session buffer 3)))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-directory root t))))

(niwa-deftest niwa-journal-idle--live-workspaces ()
  ,test
  (test)
  :doc "returns each workspace of a live root session once, ignoring other session buffers"
  (let* ((first-root (make-temp-file "niwa-journal-idle-a-" t))
         (second-root (make-temp-file "niwa-journal-idle-b-" t))
         (first (niwa-workspace--create :root first-root))
         (second (niwa-workspace--create :root second-root))
         buffers)
    (cl-labels ((session-buffer (workspace &optional root-p agent-p)
                  (let ((buffer (generate-new-buffer " *journal-idle-session*"))
                        (session (niwa-session--create :workspace workspace)))
                    (push buffer buffers)
                    (with-current-buffer buffer
                      (setq-local niwa--session session)
                      (when agent-p (setq-local niwa--agent-invocation t)))
                    (when root-p (niwa-session-set-root-buffer session buffer))
                    buffer))
                (ours ()
                  (seq-filter (lambda (workspace) (memq workspace (list first second)))
                              (niwa-journal-idle--live-workspaces))))
      (unwind-protect
          (progn
            (session-buffer first t)
            (session-buffer first t)
            (session-buffer second)
            (session-buffer second t t)
            (should (equal (list first) (ours)))
            (session-buffer second t)
            (should (= 2 (length (ours))))
            (should (memq second (ours))))
        (mapc #'kill-buffer buffers)
        (delete-directory first-root t)
        (delete-directory second-root t)))))

(niwa-deftest niwa-journal-idle--maintain
  (:vars* ((root (make-temp-file "niwa-journal-idle-" t))
           (local (niwa-workspace--create :root root))
           (remote (niwa-workspace--create :root "/ssh:idle-host:/srv/project/"))
           (niwa-journal-idle--inhibit-scheduling nil)
           calls)
   :after-each ((delete-directory root t)))
  (cl-letf (((symbol-function 'niwa-journal-idle--live-workspaces)
             (lambda () (list local remote))))
    ,test)
  (test)
  :doc "local workspaces get processing with recovery, a review offer and cleanup; remote ones none"
  (progn
    (niwa-test-journal-idle--recording calls
      (niwa-journal-idle--maintain))
    (should (equal (list (list 'process local t) (list 'pass local) (list 'cleanup local))
                   (reverse calls)))
    (should-not niwa-journal-idle--quiet-timer))

  :doc "inhibited maintenance queues nothing"
  (let ((niwa-journal-idle--inhibit-scheduling t))
    (niwa-test-journal-idle--recording calls
      (niwa-journal-idle--maintain))
    (should-not calls))

  :doc "a scheduling failure is reported as a warning"
  (let (warning)
    (cl-letf (((symbol-function 'niwa-journal-process-schedule)
               (lambda (&rest _) (error "Queue unavailable"))))
      (niwa-test--with-captured-diagnostics warning
        (niwa-journal-idle--maintain)))
    (should (string-match-p "Journal maintenance failed: Queue unavailable" warning))))

(niwa-deftest niwa-journal-idle--maintenance-due
  (:vars* ((niwa-journal-idle--inhibit-scheduling nil)
           (niwa-journal-idle-maintenance-minutes 10)
           workspaces)
   :after-each ((niwa-journal-idle-stop-all)))
  (cl-letf (((symbol-function 'niwa-journal-idle--live-workspaces)
             (lambda () workspaces)))
    ,test)
  (test)
  :doc "with a live root session it waits for quiet input and arms the next opportunity"
  (progn
    (setq workspaces (list 'workspace))
    (niwa-journal-idle--maintenance-due)
    (should (memq niwa-journal-idle--quiet-timer timer-idle-list))
    (should (eq #'niwa-journal-idle--maintain (timer--function niwa-journal-idle--quiet-timer)))
    (should (memq niwa-journal-idle--maintenance-timer timer-list))
    (let ((quiet niwa-journal-idle--quiet-timer))
      (niwa-journal-idle--maintenance-due)
      (should (eq quiet niwa-journal-idle--quiet-timer))))

  :doc "without root sessions the timer stops"
  (progn
    (niwa-journal-idle--maintenance-due)
    (should-not niwa-journal-idle--quiet-timer)
    (should-not niwa-journal-idle--maintenance-timer))

  :doc "disabling maintenance stops the timer"
  (let ((niwa-journal-idle-maintenance-minutes nil))
    (setq workspaces (list 'workspace))
    (niwa-journal-idle--maintenance-due)
    (should-not niwa-journal-idle--quiet-timer)
    (should-not niwa-journal-idle--maintenance-timer)))

(niwa-deftest niwa-journal-idle-ensure-maintenance
  (:vars* ((niwa-journal-idle--inhibit-scheduling nil)
           (niwa-journal-idle-maintenance-minutes 10))
   :after-each ((niwa-journal-idle-stop-all)))
  ,test
  (test)
  :doc "arms one maintenance timer at the configured interval"
  (progn
    (niwa-journal-idle-ensure-maintenance)
    (let ((timer niwa-journal-idle--maintenance-timer))
      (should (memq timer timer-list))
      (should (< 590 (float-time (time-subtract (timer--time timer) nil)) 601))
      (niwa-journal-idle-ensure-maintenance)
      (should (eq timer niwa-journal-idle--maintenance-timer))
      (should (memq #'niwa-journal-idle-stop-all kill-emacs-hook))))
  :doc "disabled or inhibited maintenance arms nothing"
  (progn
    (let ((niwa-journal-idle-maintenance-minutes nil))
      (niwa-journal-idle-ensure-maintenance))
    (let ((niwa-journal-idle--inhibit-scheduling t))
      (niwa-journal-idle-ensure-maintenance))
    (should-not niwa-journal-idle--maintenance-timer)))

(niwa-deftest niwa-journal-idle-session-opened
  (:vars* ((root (make-temp-file "niwa-journal-idle-" t))
           (workspace (niwa-workspace--create :root root))
           (niwa-journal-idle--inhibit-scheduling nil)
           (niwa-journal-idle-maintenance-minutes 10)
           calls)
   :after-each ((niwa-journal-idle-stop-all)
                (delete-directory root t)))
  (with-temp-buffer
    (setq-local niwa--session (niwa-session--create :workspace workspace))
    ,test)
  (test)
  :doc "opening a session queues recovery, processing and a review offer without running them"
  (progn
    (should (memq #'niwa-journal-idle-session-opened
                  (default-value 'niwa-session-start-hook)))
    (niwa-test-journal-idle--recording calls
      (niwa-journal-idle-session-opened))
    (should (equal (list (list 'process workspace t) (list 'pass workspace)) (reverse calls)))
    (should (memq niwa-journal-idle--maintenance-timer timer-list)))

  :doc "an agent buffer or inhibited scheduling queues nothing"
  (progn
    (let ((niwa-journal-idle--inhibit-scheduling t))
      (niwa-test-journal-idle--recording calls
        (niwa-journal-idle-session-opened)))
    (setq-local niwa--agent-invocation t)
    (niwa-test-journal-idle--recording calls
      (niwa-journal-idle-session-opened))
    (should-not calls)
    (should-not niwa-journal-idle--maintenance-timer)))

(niwa-deftest niwa-journal-idle-stop-all
  (:vars* ((niwa-journal-idle--inhibit-scheduling nil)
           (niwa-journal-seal-idle-minutes 20)
           (niwa-journal-idle-maintenance-minutes 10)))
  ,test
  (test)
  :doc "cancels armed and due seals and both maintenance timers"
  (niwa-test-journal-capture--with-session
   (lambda (session buffer)
     (niwa-session-set-root-buffer session buffer)
     (niwa-journal-idle-arm-seal session buffer)
     (let ((seal (gethash session niwa-journal-idle--seal-timers))
           (maintenance niwa-journal-idle--maintenance-timer))
       (cl-letf (((symbol-function 'niwa-journal-idle--live-workspaces)
                  (lambda () (list (niwa-session-workspace session)))))
         (niwa-journal-idle--maintenance-due))
       (let ((quiet niwa-journal-idle--quiet-timer)
             (next niwa-journal-idle--maintenance-timer))
         (niwa-journal-idle--seal-due session buffer (niwa-session-turn-count session))
         (should (= 1 (hash-table-count niwa-journal-idle--seal-pending)))
         (niwa-journal-idle-stop-all)
         (should (= 0 (hash-table-count niwa-journal-idle--seal-timers)))
         (should (= 0 (hash-table-count niwa-journal-idle--seal-pending)))
         (should-not (gethash (list 'journal-idle-seal session) niwa-transport--pending))
         (dolist (timer (list seal maintenance next))
           (should-not (memq timer timer-list)))
         (should-not (memq quiet timer-idle-list))
         (should-not niwa-journal-idle--maintenance-timer)
         (should-not niwa-journal-idle--quiet-timer))))))

(provide 'test-niwa-journal-idle)
;;; test-niwa-journal-idle.el ends here
