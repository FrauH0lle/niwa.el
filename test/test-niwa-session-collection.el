;;; test-niwa-session-collection.el --- Idle collection tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise collection against real leased publications, advancing timers directly.

;;; Code:

(require 'niwa-session-test-support
         (file-name-concat
          (file-name-directory (or load-file-name buffer-file-name))
          "niwa-session-test-support"))
(require 'niwa-session-collection)
(require 'niwa-journal-worker)
(require 'niwa-session-publication)
(require 'niwa-session-control-fs)
(require 'niwa-session-durability)
(require 'niwa-transport)

(defmacro test-niwa-collection--with-session (&rest body)
  "Run BODY with a published SESSION and BUFFER in disposable storage."
  (declare (indent 0))
  `(let* ((root (make-temp-file "niwa-collection-" t))
          (workspace (test-niwa-session-persistence--make-workspace root))
          (session (niwa-session-create "collection" workspace))
          (buffer (generate-new-buffer " *collection*"))
          (niwa-session-collection--jobs (make-hash-table :test #'eq))
          (niwa-session-publication--generation-cache (make-hash-table :test #'equal))
          (niwa-session-publication--facts-cache (make-hash-table :test #'equal))
          (niwa-session-publication-keep-recent-generations 1))
     (unwind-protect
         (with-current-buffer buffer
           (niwa-chat-prepare-transcript-buffer)
           (setq-local niwa--session session)
           (setq-local niwa--workspace workspace)
           (niwa-session-set-root-buffer session buffer)
           (dotimes (i 4)
             (insert (format "Checkpoint %d\n" i))
             (niwa-session-artifacts-save session buffer))
           ,@body)
       (niwa-session-collection-cancel session)
       (test-niwa-session-persistence--release-and-kill buffer session)
       (niwa-workspace-clear-registry)
       (delete-directory root t))))

(niwa-deftest niwa-session-collection-schedule (:quiet t)
  ,test
  (test)
  :doc "publication schedules collection before the first root turn settles"
  (test-niwa-collection--with-session
    (should (= 0 (niwa-session-turn-count session)))
    (should (gethash session niwa-session-collection--jobs))
    (let ((job (gethash session niwa-session-collection--jobs))
          (steps 0))
      (while (gethash session niwa-session-collection--jobs)
        (niwa-session-collection--step session job)
        (accept-process-output nil 0.01)
        (should (< (cl-incf steps) 100))))
    (should (= 1 (length (niwa-session-publication--generation-names
                         (niwa-session-save-path session))))))
  :doc "coalesces work without scanning or touching the target"
  (test-niwa-collection--with-session
    (cl-letf (((symbol-function 'process-file)
               (lambda (&rest _) (error "Scheduling performed target I/O"))))
      (niwa-session-collection-schedule session)
      (let ((job (gethash session niwa-session-collection--jobs)))
        (should (timerp (plist-get job :timer)))
        (should (= 0 (hash-table-count (plist-get job :summaries))))
        (niwa-session-collection-schedule session)
        (should (eq job (gethash session niwa-session-collection--jobs)))))))

(niwa-deftest niwa-session-publication-collect-step/async-reads (:quiet t)
  ,test
  (test)
  :doc "mark and retained listings yield and reject overlapping steps"
  (test-niwa-collection--with-session
    (let* ((directory (niwa-session-save-path session))
           (niwa-session-publication-keep-recent-generations 4)
           (summaries (niwa-session-publication-generation-summaries directory))
           (plan (niwa-session-publication-collection-plan session summaries))
           (niwa-session-control-fs--async-wait nil)
           delivered)
      (cl-flet ((done (err) (push err delivered)))
        ;; Marking holds the plan until the actual carrier delivers.
        (should (eq 'pending (niwa-session-publication-collect-step session plan #'done)))
        (should-error (niwa-session-publication-collect-step session plan))
        (should (niwa-session-control-fs-wait-async))
        (should (equal delivered '(nil)))
        (should (niwa-session-publication-collect-step session plan))
        ;; The same holds for listing retained directories.
        (should (eq 'pending (niwa-session-publication-collect-step session plan #'done)))
        (should (niwa-session-control-fs-wait-async))
        (should (equal delivered '(nil nil)))
        (should-not (niwa-session-publication-collect-step session plan)))))
  :doc "a broken retained manifest reports one asynchronous failure and cannot authorize deletion"
  (test-niwa-collection--with-session
    (let* ((directory (niwa-session-save-path session))
           (summaries (niwa-session-publication-generation-summaries directory))
           (plan (niwa-session-publication-collection-plan session summaries))
           (niwa-session-control-fs--async-wait nil)
           (path (file-name-concat directory (plist-get plan :head)))
           (bytes (niwa-session-control-fs-read-file path)) delivered)
      (unwind-protect
          (progn
            (niwa-session-control-fs-write-file path "(:broken")
            (should (eq 'pending (niwa-session-publication-collect-step
                                  session plan (lambda (err) (push err delivered)))))
            (should-not delivered)
            (should (niwa-session-control-fs-wait-async))
            (should (equal '(error) (mapcar #'car delivered)))
            (should (string-match-p "Retained publication is unreadable"
                                    (error-message-string (car delivered))))
            (should-not (plist-get plan :marked))
            (should-not (plist-get plan :operations)))
        (niwa-session-control-fs-write-file path bytes))))
  :doc "a forced takeover fences deletion even when predecessor pruning fails"
  (test-niwa-collection--with-session
    (let* ((directory (niwa-session-save-path session))
           (summaries (niwa-session-publication-generation-summaries directory))
           (plan (niwa-session-publication-collection-plan session summaries))
           (lease (niwa-session-lease session))
           (leases (niwa-session-durability--lease-path directory))
           (path (niwa-session-durability-record-generation-path
                  leases (plist-get lease :generation)))
           (run (symbol-function 'niwa-session-control-fs-run-program))
           (niwa-session-control-fs--async-wait nil) delivered)
      (should (niwa-session-publication-collect-step session plan))
      (should (niwa-session-publication-collect-step session plan))
      (should (= 3 (length (plist-get plan :operations))))
      (let ((niwa-session-durability--client-id (make-string 64 ?b)))
        (cl-letf (((symbol-function 'yes-or-no-p) #'always)
                  ((symbol-function 'niwa-session-control-fs-run-program)
                   (lambda (operations &rest args)
                     ;; Omit only the optional prune from the real election.
                     (apply run (remove (list :op 'delete-file :path path :optional t)
                                        operations) args))))
          (should (niwa-session-durability-lease-acquire directory "*successor*" nil nil t)))
        (let ((head (niwa-session-durability--strict-lease-head leases)))
          (should (eq 'active (plist-get head :status)))
          (should (> (plist-get head :generation) (plist-get lease :generation)))))
      (should (equal (plist-get lease :bytes) (niwa-session-control-fs-read-file path)))
      (should (eq 'pending (niwa-session-publication-collect-step
                            session plan (lambda (err) (push err delivered)))))
      (should (niwa-session-control-fs-wait-async))
      (should (equal delivered '(nil)))
      (should (equal summaries (niwa-session-publication-generation-summaries directory)))
      (should (plist-get plan :proof-failed))))
  :doc "only an unchanged target lease lets an asynchronous deletion proceed"
  (dolist (release '(t nil))
    (test-niwa-collection--with-session
      (let* ((directory (niwa-session-save-path session))
             (summaries (niwa-session-publication-generation-summaries directory))
             (plan (niwa-session-publication-collection-plan session summaries))
             (niwa-session-control-fs--async-wait nil) delivered)
        (cl-flet ((done (err) (push err delivered)))
          (should (eq 'pending (niwa-session-publication-collect-step session plan #'done)))
          (should (niwa-session-control-fs-wait-async))
          (should (niwa-session-publication-collect-step session plan))
          (should (plist-get plan :operations))
          ;; Leave the editor's owned lease stale.  Only the target proof
          ;; in the deleting program can see this release.
          (when release (niwa-session-durability-lease-release directory))
          (should (eq 'owned (plist-get (niwa-session-lease session) :state)))
          (should (eq 'pending (niwa-session-publication-collect-step session plan #'done)))
          (should (niwa-session-control-fs-wait-async))
          (should (equal delivered '(nil nil)))
          (should (eq release (plist-get plan :proof-failed)))
          (if release
              (should (equal summaries (niwa-session-publication-generation-summaries directory)))
            (should (> (plist-get plan :deleted-files) 0))
            (should (= 1 (length (niwa-session-publication--generation-names directory))))))))))

(niwa-deftest niwa-session-collection-cancel (:quiet t)
  ,test
  (test)
  :doc "a mark completing after lease release cannot rearm or delete"
  (test-niwa-collection--with-session
    (let* ((directory (niwa-session-save-path session))
           (job (gethash session niwa-session-collection--jobs))
           (niwa-session-control-fs--async-wait nil)
           (summaries (niwa-session-publication-generation-summaries directory)))
      (setf (plist-get job :plan) (niwa-session-publication-collection-plan session summaries))
      (niwa-session-collection--step session job)
      (should (plist-get job :pending))
      (niwa-session-durability-lease-release directory session)
      (should (niwa-session-control-fs-wait-async))
      (should-not (gethash session niwa-session-collection--jobs))
      (should-not (plist-get job :timer))
      (should (equal summaries (niwa-session-publication-generation-summaries directory)))))
  :doc "closing the root drains a pending read without reviving collection"
  (test-niwa-collection--with-session
    (let* ((directory (niwa-session-save-path session))
           (job (gethash session niwa-session-collection--jobs))
           (niwa-session-control-fs--async-wait nil)
           (summaries (niwa-session-publication-generation-summaries directory)))
      (setf (plist-get job :plan) (niwa-session-publication-collection-plan session summaries))
      (niwa-session-collection--step session job)
      (should (eq 'read (plist-get job :pending)))
      (should (niwa-session-control-fs-async-busy-p directory))
      (kill-buffer buffer)
      (should-not (gethash session niwa-session-collection--jobs))
      (should (niwa-session-control-fs-wait-async))
      (should-not (niwa-session-control-fs-async-busy-p directory))
      (should-not (plist-get job :timer))
      (should (equal summaries (niwa-session-publication-generation-summaries directory)))))
  :doc "lease release cancels the timer and releases scan state"
  (test-niwa-collection--with-session
    (niwa-session-collection-schedule session)
    (let ((timer (plist-get (gethash session niwa-session-collection--jobs) :timer)))
      (niwa-session-durability-lease-release
       (niwa-session-save-path session) session)
      (should-not (gethash session niwa-session-collection--jobs))
      (should-not (memq timer timer-idle-list))
      (should-not (memq #'niwa-session-collection--on-kill kill-buffer-hook)))))

(niwa-deftest niwa-session-collection--on-kill (:quiet t)
  ,test
  (test)
  :doc "closing the root cancels pending collection"
  (test-niwa-collection--with-session
    (niwa-session-collection-schedule session)
    (set-buffer-modified-p nil)
    (kill-buffer buffer)
    (should-not (gethash session niwa-session-collection--jobs))))

(niwa-deftest niwa-session-collection--arm (:quiet t)
  ,test
  (test)
  :doc "rearming replaces the old idle timer"
  (test-niwa-collection--with-session
    (niwa-session-collection-schedule session)
    (let* ((job (gethash session niwa-session-collection--jobs))
           (old (plist-get job :timer)))
      (niwa-session-collection--arm session job)
      (should-not (memq old timer-idle-list))
      (should (memq (plist-get job :timer) timer-idle-list)))))

(niwa-deftest niwa-session-collection--waited (:quiet t)
  ,test
  (test)
  :doc "after a long absence the returning user waits only the ordinary time"
  (test-niwa-collection--with-session
    (niwa-session-collection-schedule session)
    (let ((job (gethash session niwa-session-collection--jobs))
          (idle 3600.0)
          steps)
      (cl-letf (((symbol-function 'current-idle-time)
                 (lambda () (seconds-to-time idle)))
                ((symbol-function 'niwa-session-collection--step)
                 (lambda (&rest args) (push args steps))))
        (niwa-session-collection--arm session job 8.0)
        (let ((timer (plist-get job :timer)))
          ;; The user returns before the wait elapses.
          (setq idle 2.0)
          (cancel-timer timer)
          (apply (timer--function timer) (timer--args timer)))
        (should-not steps)
        (let ((timer (plist-get job :timer)))
          (should (memq timer timer-idle-list))
          (should (= 8.0 (float-time (timer--time timer)))))
        ;; Still idle when the wait elapses: the slice runs.
        (setq idle 3608.0)
        (niwa-session-collection--arm session job 8.0)
        (let ((timer (plist-get job :timer)))
          (should (memq timer timer-list))
          (should (> (float-time (timer--time timer)) 8.0))
          (cancel-timer timer)
          (apply (timer--function timer) (timer--args timer)))
        (should (equal (list (list session job)) steps)))))

  :doc "a wait restored after cancellation cannot rearm the cancelled job"
  (test-niwa-collection--with-session
    (niwa-session-collection-schedule session)
    (let ((job (gethash session niwa-session-collection--jobs))
          (idle 3600.0))
      (cl-letf (((symbol-function 'current-idle-time)
                 (lambda () (and idle (seconds-to-time idle)))))
        (niwa-session-collection--arm session job 8.0)
        (let ((timer (plist-get job :timer)))
          (unwind-protect
              (progn
                ;; Target I/O suspends timers; cancellation cannot reach one
                ;; on the temporarily hidden list.
                (niwa-transport-with-exclusive-connection
                  (niwa-session-collection-cancel session))
                (should (memq timer timer-list))
                (setq idle nil)
                (timer-event-handler timer)
                (should-not (gethash session niwa-session-collection--jobs))
                (should-not (memq (plist-get job :timer) timer-idle-list)))
            (cancel-timer timer)
            (cancel-timer (plist-get job :timer))))))))

(niwa-deftest niwa-session-collection--retry (:quiet t)
  ,test
  (test)
  :doc "a blocked collection waits longer each time, up to a bound"
  (test-niwa-collection--with-session
    (niwa-session-collection-schedule session)
    (let ((job (gethash session niwa-session-collection--jobs))
          waits)
      (setf (niwa-session-publication-active-p session) t)
      (dotimes (_ 8)
        (niwa-session-collection--step session job)
        (push (plist-get job :wait) waits))
      (setf (niwa-session-publication-active-p session) nil)
      (should (equal '(1.0 2.0 4.0 8.0 8.0 8.0 8.0 8.0) (nreverse waits)))
      ;; A slice that runs starts the next wait over.
      (niwa-session-collection--step session job)
      (should-not (plist-get job :wait)))))

(niwa-deftest niwa-session-collection--resumed (:quiet t)
  ,test
  (test)
  :doc "async collection failures identify their session, not the current workspace"
  (test-niwa-collection--with-session
    (let ((job (gethash session niwa-session-collection--jobs))
          warning)
      (with-temp-buffer
        (setq-local niwa--workspace
                    (test-niwa-session-persistence--make-workspace
                     (file-name-concat root "unrelated")))
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (type text &optional level buffer-name)
                     (setq warning (list type text level buffer-name)))))
          (niwa-session-collection--resumed
           session job '(error "Injected collection failure"))))
      (should (equal warning
                     (list 'niwa
                           (format "niwa [%s]: Could not collect published generations: Injected collection failure"
                                   (directory-file-name root))
                           :warning nil)))
      (should-not (gethash session niwa-session-collection--jobs)))))

(niwa-deftest niwa-session-collection--observed (:quiet t)
  ,test
  (test)
  :doc "cold scans use a child, and a publication during one survives collection"
  (test-niwa-collection--with-session
    (let ((kill-emacs-hook kill-emacs-hook))
      ;; Seventeen cold generations cross the production worker threshold.
      (dotimes (index 13)
        (insert (format "More history %d\n" index))
        (niwa-session-artifacts-save session buffer))
      (should (= 17 (length (niwa-session-publication--generation-names
                            (niwa-session-save-path session)))))
      (clrhash niwa-session-publication--generation-cache)
      (clrhash niwa-session-publication--facts-cache)
      (niwa-session-collection-schedule session)
      (let ((job (gethash session niwa-session-collection--jobs)))
        (niwa-session-collection--step session job)
        (should (processp (plist-get job :worker)))
        (should (= 0 (hash-table-count (plist-get job :summaries))))
        (insert "A new publication during the cold scan\n")
        (niwa-session-artifacts-save session buffer)
        (let ((deadline (+ (float-time) 15)))
          (while (and (plist-get job :worker) (< (float-time) deadline))
            (accept-process-output nil .01)))
        (should (eq job (gethash session niwa-session-collection--jobs)))
        (should (> (hash-table-count niwa-session-publication--generation-cache) 16))
        (should-not (plist-get job :plan))
        (niwa-session-collection--step session job)
        ;; The scan keeps its listing; the plan retains the new head instead.
        (should-not (equal (plist-get job :head) (plist-get (niwa-session-publication session) :head)))
        (should-not (plist-get job :worker))
        (let ((steps 0))
          (while (gethash session niwa-session-collection--jobs)
            (niwa-session-collection--step session job)
            (accept-process-output nil 0.01)
            (should (< (cl-incf steps) 200))))
        (should (string-search "A new publication" (niwa-session-artifacts-read-artifact
                                                    session "segment-0001.chat.org" t))))))
  :doc "an oversized successful observation reply splits the batch and collection finishes"
  (test-niwa-collection--with-session
    (let ((kill-emacs-hook kill-emacs-hook)
          (niwa-session-collection--worker-batch-size 11))
      (dotimes (index 13)
        (insert (format "Cold history %d\n" index))
        (niwa-session-artifacts-save session buffer))
      (let* ((directory (niwa-session-save-path session))
             (job (gethash session niwa-session-collection--jobs))
             (reply-limit (symbol-function 'niwa-journal-worker--reply-limit))
             warning first batches)
        (should (= 17 (length (niwa-session-publication--generation-names directory))))
        (clrhash niwa-session-publication--generation-cache)
        (clrhash niwa-session-publication--facts-cache)
        (niwa-test--with-captured-diagnostics warning
          (cl-letf (((symbol-function 'niwa-journal-worker--reply-limit)
                     (lambda (entry payload)
                       (when (eq (car entry) 'generation-observations)
                         (push (length (plist-get payload :generations)) batches))
                       (if (= (length batches) 1) 128
                         (funcall reply-limit entry payload)))))
            (niwa-session-collection--step session job)
            (setq first (plist-get job :worker))
            (should (processp first))
            (let ((deadline (+ (float-time) 30)))
              (while (and (gethash session niwa-session-collection--jobs)
                          (< (float-time) deadline))
                (niwa-session-collection--step session job)
                (accept-process-output nil .01)))))
        (should (eq (process-status first) 'exit))
        (should (= 0 (process-exit-status first)))
        (should (string-empty-p warning))
        (should (equal (reverse batches) '(11 6 5 6)))
        (should-not (gethash session niwa-session-collection--jobs))
        (should (= 17 (hash-table-count (plist-get job :summaries))))
        (should (= 1 (length (niwa-session-publication--generation-names directory)))))))
  :doc "cancellation removes the worker before a late reply can rearm collection"
  (test-niwa-collection--with-session
    (let ((kill-emacs-hook kill-emacs-hook))
      (dotimes (index 13)
        (insert (format "More history %d\n" index))
        (niwa-session-artifacts-save session buffer))
      (should (= 17 (length (niwa-session-publication--generation-names
                            (niwa-session-save-path session)))))
      (clrhash niwa-session-publication--generation-cache)
      (clrhash niwa-session-publication--facts-cache)
      (niwa-session-collection-schedule session)
      (let ((job (gethash session niwa-session-collection--jobs)))
        (niwa-session-collection--step session job)
        (let ((worker (plist-get job :worker)))
          (should (processp worker))
          (niwa-session-collection-cancel session)
          (accept-process-output nil .01)
          (should-not (process-live-p worker))
          (should-not (gethash session niwa-session-collection--jobs))
          (should-not (plist-get job :timer)))))))

(niwa-deftest niwa-session-collection--step (:quiet t)
  ,test
  (test)
  :doc "warm history is checked for worker eligibility only once per job"
  (test-niwa-collection--with-session
    ;; Still large enough to start a worker if the warm-cache proof is lost.
    (dotimes (index 13)
      (insert (format "Warm history %d\n" index))
      (niwa-session-artifacts-save session buffer))
    (let* ((directory (niwa-session-save-path session))
           (names (niwa-session-publication--generation-names directory))
           (job (gethash session niwa-session-collection--jobs))
           ;; Force multiple slices without depending on machine speed.
           (niwa-session-collection--slice-seconds 0)
           (filter (symbol-function 'seq-filter))
           (visits 0))
      (should (= 17 (length names)))
      (dolist (generation names)
        (niwa-session-publication-generation-summary directory generation t))
      (cl-letf (((symbol-function 'seq-filter)
                 (lambda (predicate sequence)
                   (when (eq sequence (plist-get job :remaining))
                     (cl-incf visits (length sequence)))
                   (funcall filter predicate sequence))))
        (dotimes (_ 3)
          (niwa-session-collection--step session job))
        (should (= 3 (hash-table-count (plist-get job :summaries))))
        (should-not (plist-get job :worker))
        (should (= 17 visits))
        ;; A moved head adds nothing to the scan, so nothing is reconsidered.
        (insert "New warm head\n")
        (niwa-session-artifacts-save session buffer)
        (niwa-session-collection--step session job)
        (should (= 17 visits)))))
  :doc "a cold history below the worker threshold is checked only once"
  (test-niwa-collection--with-session
    (clrhash niwa-session-publication--generation-cache)
    (clrhash niwa-session-publication--facts-cache)
    (let ((job (gethash session niwa-session-collection--jobs))
          (niwa-session-collection--slice-seconds 0)
          (filter (symbol-function 'seq-filter))
          (visits 0))
      (cl-letf (((symbol-function 'seq-filter)
                 (lambda (predicate sequence)
                   (when (eq sequence (plist-get job :remaining))
                     (cl-incf visits (length sequence)))
                   (funcall filter predicate sequence))))
        (dotimes (_ 3)
          (niwa-session-collection--step session job)))
      (should (= 3 (hash-table-count (plist-get job :summaries))))
      (should-not (plist-get job :worker))
      (should (= 4 visits))))
  :doc "cheap marking and sweep steps share one bounded idle slice"
  (test-niwa-collection--with-session
    (let ((job (gethash session niwa-session-collection--jobs))
          (niwa-session-collection--slice-seconds 10)
          (calls 0))
      (plist-put job :plan '(prepared t))
      (cl-letf (((symbol-function 'niwa-session-publication-collect-step)
                 (lambda (&rest _) (cl-incf calls) t)))
        (niwa-session-collection--step session job)
        (should (= 8 calls))
        ;; Input arriving between steps stops the slice, not just the next one.
        (cl-letf (((symbol-function 'input-pending-p) (lambda () (>= calls 10))))
          (niwa-session-collection--step session job))
        (should (= 10 calls))
        (should (timerp (plist-get job :timer))))))
  :doc "yields between reads and deletes only after the complete retention scan"
  (test-niwa-collection--with-session
    (let* ((niwa-session-collection--slice-seconds 0)
           (directory (niwa-session-save-path session))
           (before (niwa-session-publication--generation-names directory)))
      (niwa-session-collection-schedule session)
      (let ((job (gethash session niwa-session-collection--jobs)))
        (niwa-session-collection--step session job)
        (should (= 1 (hash-table-count (plist-get job :summaries))))
        (should (= (length before)
                   (length (niwa-session-publication--generation-names directory))))
        (let ((steps 0))
          (while (gethash session niwa-session-collection--jobs)
            (niwa-session-collection--step session job)
            (accept-process-output nil 0.01)
            (should (< (cl-incf steps) 100))))
        (should-not (gethash session niwa-session-collection--jobs))
        (should (< (length (niwa-session-publication--generation-names directory))
                   (length before)))
      (should (string-search "Checkpoint 3"
                             (niwa-session-artifacts-read-artifact
                              session "segment-0001.chat.org" t))))))
  :doc "keeps collecting while the session publishes, keeping every head whole"
  (test-niwa-collection--with-session
    (require 'niwa-telemetry)
    (let* ((niwa-session-collection--slice-seconds 0)
           (directory (niwa-session-save-path session))
           (steps 0)
           (publications 0)
           (deletion-publications 0))
      ;; The four fixture generations already leave reclaimable history.
      (let ((before (length (niwa-session-publication--generation-names directory))))
        (should (= 4 before))
        (niwa-session-collection-schedule session)
        (let ((job (gethash session niwa-session-collection--jobs)))
          (while (eq job (gethash session niwa-session-collection--jobs))
            (if (plist-get job :pending)
                (accept-process-output nil 0.01)
              ;; Publish between steps in every phase, deletion included.
              ;; Counting polls instead would publish faster than a slow
              ;; program reads the manifests each publication adds.
              (when (or (zerop (% steps 3))
                        ;; Program timing must not decide whether a
                        ;; publication meets planned deletions.
                        (and (zerop deletion-publications)
                             (plist-get (plist-get job :plan) :operations)))
                (when (plist-get (plist-get job :plan) :operations)
                  (cl-incf deletion-publications))
                (insert (format "Published during collection %d\n" (cl-incf publications)))
                (niwa-session-artifacts-save session buffer))
              (niwa-session-collection--step session job)
              (should (< (cl-incf steps) 200)))))
        (should (> deletion-publications 0))
        (should (< (length (niwa-session-publication--generation-names directory))
                   (+ before publications))))
      ;; Every remaining head still resolves to files that exist.
      (dolist (generation (niwa-session-publication--generation-names directory))
        (let ((publication (niwa-session-publication-read
                            directory (plist-get generation :head))))
          (dolist (artifact (plist-get publication :artifacts))
            (should (file-exists-p (plist-get (cdr artifact) :published))))))
      (should (string-search (format "Published during collection %d" publications)
                             (niwa-session-artifacts-read-artifact
                              session "segment-0001.chat.org" t)))
      (niwa-telemetry-flush session)
      (let ((event (with-temp-buffer
                     (insert-file-contents (niwa-telemetry-path session))
                     (goto-char (point-max))
                     (when (search-backward ":event publication-collection" nil t)
                       (beginning-of-line)
                       (read (current-buffer))))))
        (should (eq 'completed (plist-get event :outcome)))
        (should (> (plist-get event :deleted-file-count) 0))
        (should (natnump (plist-get event :duration-ms)))
        (should-not (plist-get event :dropped-keys)))))

  :doc "a publication during the scan is retained by the plan, not scanned"
  (test-niwa-collection--with-session
    (let ((niwa-session-collection--slice-seconds 0))
      (niwa-session-collection-schedule session)
      (let ((job (gethash session niwa-session-collection--jobs)))
        (niwa-session-collection--step session job)
        (let ((listed (plist-get job :head))
              (names (plist-get job :names)))
          (insert "New publication\n")
          (niwa-session-artifacts-save session buffer)
          (let ((new (plist-get (niwa-session-publication session) :head))
                (steps 0))
            (while (not (plist-get job :plan))
              (niwa-session-collection--step session job)
              (should (< (cl-incf steps) 20)))
            (should (equal listed (plist-get job :head)))
            (should (eq names (plist-get job :names)))
            (should-not (gethash new (plist-get job :summaries)))
            (should-not (member new (plist-get (plist-get job :plan) :candidates)))
            (while (gethash session niwa-session-collection--jobs)
              (niwa-session-collection--step session job)
              (accept-process-output nil 0.01)
              (should (< (cl-incf steps) 200)))
            (should (string-search "New publication"
                                   (niwa-session-artifacts-read-artifact
                                    session "segment-0001.chat.org" t))))))))
  :doc "publishing before every scan step cannot keep the job from planning"
  (test-niwa-collection--with-session
    ;; Below the worker threshold, so every summary is read in the editor.
    (dotimes (index 8)
      (insert (format "History %d\n" index))
      (niwa-session-artifacts-save session buffer))
    (let* ((niwa-session-collection--slice-seconds 0)
           (directory (niwa-session-save-path session))
           (before (length (niwa-session-publication--generation-names directory)))
           (steps 0)
           (publications 0)
           published)
      (niwa-session-collection-schedule session)
      (let ((job (gethash session niwa-session-collection--jobs)))
        ;; One summary per step and one publication per step: a scan that
        ;; admitted every new generation never caught up.
        (while (not (plist-get job :plan))
          (insert (format "Published during the scan %d\n" (cl-incf publications)))
          (niwa-session-artifacts-save session buffer)
          (push (plist-get (niwa-session-publication session) :head) published)
          (niwa-session-collection--step session job)
          (should (< (cl-incf steps) (* 3 before))))
        ;; The session then goes quiet: no later head can reveal what the
        ;; scan's listing missed, so the plan itself must retain it.
        (while (gethash session niwa-session-collection--jobs)
          (unless (plist-get job :pending)
            (niwa-session-collection--step session job))
          (accept-process-output nil 0.01)
          (should (< (cl-incf steps) 600)))
        (should (> (plist-get (plist-get job :plan) :deleted-directories) (/ before 2))))
      ;; Nothing published after the job's listing was a candidate.
      (dolist (head published)
        (should (niwa-session-publication-read directory head)))
      (dolist (generation (niwa-session-publication--generation-names directory))
        (let ((publication (niwa-session-publication-read
                            directory (plist-get generation :head))))
          (dolist (artifact (plist-get publication :artifacts))
            (should (file-exists-p (plist-get (cdr artifact) :published))))))
      (should (string-search (format "Published during the scan %d" publications)
                             (niwa-session-artifacts-read-artifact
                              session "segment-0001.chat.org" t)))))
  :doc "pending input prevents all target I/O even after scanning finishes"
  (test-niwa-collection--with-session
    (niwa-session-collection-schedule session)
    (let ((job (gethash session niwa-session-collection--jobs)))
      (setf (plist-get job :head) (plist-get (niwa-session-publication session) :head))
      (cl-letf (((symbol-function 'input-pending-p) (lambda () t))
                ((symbol-function 'process-file)
                 (lambda (&rest _) (ert-fail "Collection performed target I/O with pending input"))))
        (niwa-session-collection--step session job))
      (should (eq job (gethash session niwa-session-collection--jobs)))
      (should (timerp (plist-get job :timer)))
      (should-not (plist-get job :plan))))
  :doc "deletes through background programs on a pipe-capable target"
  (test-niwa-collection--with-session
    (let* ((niwa-session-collection--slice-seconds 0)
           (directory (niwa-session-save-path session))
           (before (length (niwa-session-publication--generation-names directory)))
           (steps 0)
           (waits 0))
      (niwa-session-collection-schedule session)
      (let ((job (gethash session niwa-session-collection--jobs)))
        (with-timeout (30 (ert-fail "Background collection never finished"))
          (while (gethash session niwa-session-collection--jobs)
            (if (not (plist-get job :pending))
                (niwa-session-collection--step session job)
              (cl-incf waits)
              (accept-process-output nil 0.02))
            (should (< (cl-incf steps) 1000)))))
      (should (> waits 0))
      (should (< (length (niwa-session-publication--generation-names directory))
                 before))))
  :doc "a background deletion holds the job until its program reports"
  (test-niwa-collection--with-session
    (let ((niwa-session-collection--slice-seconds 0)
          (steps 0)
          continue)
      (niwa-session-collection-schedule session)
      (let ((job (gethash session niwa-session-collection--jobs)))
        (cl-letf (((symbol-function 'niwa-session-publication-collect-step)
                   (lambda (_session _plan callback) (setq continue callback) 'pending))
                  ((symbol-function 'niwa-transport-run-at-time)
                   (lambda (_seconds function &rest args) (apply function args))))
          (while (not continue)
            (niwa-session-collection--step session job)
            (should (< (cl-incf steps) 100)))
          (should (plist-get job :pending))
          (should-not (plist-get job :timer))
          (cl-letf (((symbol-function 'process-file)
                     (lambda (&rest _) (ert-fail "Collection ran beside its pending program"))))
            (niwa-session-collection--step session job))
          (funcall continue nil)
          (should-not (plist-get job :pending))
          (should (timerp (plist-get job :timer)))
          (plist-put job :pending t)
          (funcall continue '(error "Injected deletion failure"))
          (should-not (gethash session niwa-session-collection--jobs))))))
  :doc "an active request does not defer collection; lost ownership cancels it"
  (test-niwa-collection--with-session
    (niwa-session-collection-schedule session)
    (let ((job (gethash session niwa-session-collection--jobs)))
      ;; A Goal keeps a request active for hours; collection must progress.
      (setq-local niwa--current-request (niwa-request--create :id "busy"))
      (niwa-session-collection--step session job)
      (should (plist-get job :head))
      (should (timerp (plist-get job :timer)))
      (setq-local niwa--current-request nil)
      (let ((lease (niwa-session-lease session)))
        (unwind-protect
            (progn
              (setf (niwa-session-lease session) '(:state lost))
              (niwa-session-collection--step session job)
              (should-not (gethash session niwa-session-collection--jobs)))
          (setf (niwa-session-lease session) lease))))))

(niwa-deftest niwa-session-collection--finish (:quiet t)
  ,test
  (test)
  :doc "a failed deletion proof is reported and planned again once"
  (test-niwa-collection--with-session
    (require 'niwa-journal-pins)
    (require 'niwa-telemetry)
    (dotimes (index 6)
      (insert (format "History %d\n" index))
      (niwa-session-artifacts-save session buffer))
    (let* ((niwa-session-collection--slice-seconds 0)
           (directory (niwa-session-save-path session))
           (before (length (niwa-session-publication--generation-names directory)))
           (jobs nil)
           (steps 0))
      (cl-flet ((run (pin)
                  ;; Run the current job to its end, taking a journal capture
                  ;; pin once it is about to delete when PIN says so.
                  (let ((job (gethash session niwa-session-collection--jobs)))
                    (push job jobs)
                    (while (eq job (gethash session niwa-session-collection--jobs))
                      (when (and pin (plist-get (plist-get job :plan) :operations))
                        (niwa-journal-pins-retain directory (make-string 64 pin) nil)
                        (setq pin nil))
                      (unless (plist-get job :pending)
                        (niwa-session-collection--step session job))
                      (accept-process-output nil 0.01)
                      (should (< (cl-incf steps) 600)))))
                (outcomes ()
                  (niwa-telemetry-flush session)
                  (with-temp-buffer
                    (insert-file-contents (niwa-telemetry-path session))
                    (let (events)
                      (while (search-forward ":event publication-collection" nil t)
                        (beginning-of-line)
                        (let ((event (read (current-buffer))))
                          (push (list (plist-get event :outcome)
                                      (plist-get event :deleted-directory-count))
                                events)))
                      (nreverse events)))))
        (niwa-session-collection-schedule session)
        (run ?a)
        ;; Nothing was deleted, and a fresh job is already scheduled.
        (should (equal '((proof-failed 0)) (outcomes)))
        (should (= before (length (niwa-session-publication--generation-names directory))))
        (should (plist-get (gethash session niwa-session-collection--jobs) :after-proof-failure))
        ;; The retry plans against the new pin set; failing again, it stops.
        (run ?b)
        (should (equal '((proof-failed 0) (proof-failed 0)) (outcomes)))
        (should-not (gethash session niwa-session-collection--jobs))
        ;; The next publication plans afresh and collects.
        (insert "Later\n")
        (niwa-session-artifacts-save session buffer)
        (run nil)
        (pcase-let ((`(,outcome ,deleted) (car (last (outcomes)))))
          (should (eq 'completed outcome))
          (should (> deleted 0)))))))

(provide 'test-niwa-session-collection)
;;; test-niwa-session-collection.el ends here
