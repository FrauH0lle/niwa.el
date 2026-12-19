;;; niwa-session-collection.el --- Incremental publication cleanup -*- lexical-binding: t -*-

;;; Commentary:

;; Session startup and publication only schedule reclamation.  Immutable history
;; is scanned in idle slices; new heads join the scan and retained-file marking.
;; Publication owns retention and the final mutation authority.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'niwa-session-publication)
(require 'niwa-journal-worker)
(require 'niwa-structs)
(require 'niwa-telemetry)
(require 'niwa-transport)

;; `niwa-telemetry'
;; `niwa-utilities'
(autoload 'niwa-diagnostic-scope "niwa-utilities")
(autoload 'niwa-diagnostic-warning "niwa-utilities")

(defvar niwa-session-collection--jobs (make-hash-table :test #'eq)
  "Session to its coalesced collection job and idle timer.")

(defvar niwa-session-collection--slice-seconds 0.05
  "Maximum time before yielding between generation reads.")

(defun niwa-session-collection-cancel (session)
  "Cancel SESSION's pending collection and release its scan state."
  (when-let* ((job (gethash session niwa-session-collection--jobs)))
    (when-let* ((timer (plist-get job :timer))) (cancel-timer timer))
    (remhash session niwa-session-collection--jobs)
    (when-let* ((worker (plist-get job :worker)))
      (niwa-journal-worker-cancel worker))
    (when (buffer-live-p (plist-get job :buffer))
      (with-current-buffer (plist-get job :buffer)
        (remove-hook 'kill-buffer-hook #'niwa-session-collection--on-kill t)))))

(defun niwa-session-collection--finish (session job outcome)
  "End SESSION's collection JOB, recording OUTCOME with what it reclaimed.
OUTCOME is `completed', `proof-failed' or `failed'.  Collection used to end
silently, so a session that never reclaimed anything looked no different
from one that did.

A failed proof deleted nothing, often because a journal capture pinned
the session as its turns settled.  One fresh job plans again at once
rather than leaving the history until the next publication, which a
quiet session may not make; a job that itself followed a failed proof
does not retry again."
  (let* ((plan (plist-get job :plan))
         (proof-failed (and (eq outcome 'completed) (plist-get plan :proof-failed))))
    (niwa-telemetry-record
     session 'publication-collection
     :outcome (if proof-failed 'proof-failed outcome)
     :candidate-count (length (plist-get plan :candidates))
     :retained-count (plist-get plan :retained-count)
     :deleted-file-count (or (plist-get plan :deleted-files) 0)
     :deleted-directory-count (or (plist-get plan :deleted-directories) 0)
     :duration-ms (round (* 1000 (- (float-time)
                                    (or (plist-get job :started-at) (float-time))))))
    (niwa-session-collection-cancel session)
    (when (and proof-failed (not (plist-get job :after-proof-failure)))
      (niwa-session-collection-schedule session)
      (when-let* ((next (gethash session niwa-session-collection--jobs)))
        (setf (plist-get next :after-proof-failure) t)))))

(defun niwa-session-collection--on-kill ()
  "Cancel the current root buffer's publication collection."
  (when niwa--session (niwa-session-collection-cancel niwa--session)))

(defconst niwa-session-collection--slice-interval 1.0
  "Idle seconds between collection slices.
Collection coalesces published heads.  At 0.2 s, a job deleting a few
old files took about fifty slices over fifteen seconds, three or four
wakeups a second; every wakeup repaints a pgtk frame, and old generations
are not urgent.")

(defconst niwa-session-collection--max-wait 8.0
  "Most seconds a collection blocked by other work waits before retrying.")

(defconst niwa-session-collection--worker-batch-size 256
  "Most cold generations sent to one worker before checking its reply size.")

(defun niwa-session-collection--arm (session job &optional wait)
  "Schedule the next idle slice for SESSION and JOB after WAIT idle seconds.
WAIT defaults to `niwa-session-collection--slice-interval'.  An idle
timer armed while the editor is already idle fires at once unless its
time includes the idleness so far, and after input that sum must elapse
again: one armed during a long absence then waited as long again once
the user returned.  Already idle, WAIT therefore runs on an ordinary
timer, and the slice falls back to an idle timer if input interrupted it."
  (let ((wait (or wait niwa-session-collection--slice-interval)))
    (when-let* ((timer (plist-get job :timer))) (cancel-timer timer))
    (setf (plist-get job :timer)
          (if (current-idle-time)
              (run-with-timer wait nil #'niwa-session-collection--waited
                              session job wait)
            (run-with-idle-timer wait nil #'niwa-session-collection--step
                                 session job)))))

(defun niwa-session-collection--waited (session job wait)
  "Step SESSION's JOB if the editor stayed idle for WAIT seconds.
Otherwise wait for WAIT seconds of the current or next idle period."
  ;; A transport section can restore a timer cancelled while suspended.
  (when (eq job (gethash session niwa-session-collection--jobs))
    (if (>= (if-let* ((idle (current-idle-time))) (float-time idle) 0) wait)
        (niwa-session-collection--step session job)
      (setf (plist-get job :timer)
            (run-with-idle-timer wait nil #'niwa-session-collection--step
                                 session job)))))

(defun niwa-session-collection--retry (session job)
  "Retry JOB for SESSION later, waiting twice as long as last time.
Publication can stay busy for a whole request, or indefinitely while it
awaits recovery; retrying every 0.2 s woke the editor five times a second
throughout, and every wakeup repaints a pgtk frame."
  (let ((wait (min niwa-session-collection--max-wait
                   (if-let* ((last (plist-get job :wait)))
                       (* 2 last)
                     niwa-session-collection--slice-interval))))
    (setf (plist-get job :wait) wait)
    (niwa-session-collection--arm session job wait)))

(defun niwa-session-collection-schedule (session)
  "Schedule bounded publication cleanup for SESSION without doing target I/O."
  (when (and (niwa-session-codec-portable-authority-p session)
             (niwa-session-save-path session)
             (buffer-live-p (niwa-session-root-buffer session))
             (not (gethash session niwa-session-collection--jobs)))
    (let ((job (list :buffer (niwa-session-root-buffer session)
                     :head nil :names nil :remaining nil :worker-batches nil
                     :summaries (make-hash-table :test #'equal)
                     :plan nil :timer nil :wait nil :after-proof-failure nil
                     :started-at (float-time))))
      (puthash session job niwa-session-collection--jobs)
      (with-current-buffer (plist-get job :buffer)
        (add-hook 'kill-buffer-hook #'niwa-session-collection--on-kill nil t))
      (niwa-session-collection--arm session job))))

(defun niwa-session-collection--observed (session job directory generations result)
  "Accept JOB's immutable observations for GENERATIONS from RESULT.
Cache observations only; the editor still checks authority and pins at deletion."
  (when niwa-journal-worker--stopping
    (niwa-session-collection-cancel session))
  (when (eq job (gethash session niwa-session-collection--jobs))
    (plist-put job :worker nil)
    (condition-case err
        (progn
          (unless (equal directory (niwa-session-save-path session))
            (error "Collection source directory changed"))
          (if (and (plist-get result :reply-too-large) (cdr generations))
              (setf (plist-get job :worker-batches)
                    (nconc (seq-partition generations (/ (1+ (length generations)) 2))
                           (plist-get job :worker-batches)))
            (when (plist-get result :error) (error "%s" (plist-get result :error)))
            (let ((observations (plist-get result :observations)))
              (unless (equal (mapcar #'car observations)
                             (mapcar (lambda (generation) (plist-get generation :head)) generations))
                (error "Collection observations name another generation set"))
              (dolist (observation observations)
                (let ((key (niwa-session-publication--publication-path directory (car observation))))
                  (when (nth 1 observation)
                    (puthash key (nth 1 observation) niwa-session-publication--generation-cache))
                  (when (nth 2 observation)
                    (puthash key (nth 2 observation) niwa-session-publication--facts-cache))))))
          (niwa-session-collection--arm session job))
      (error
       (niwa-session-collection-cancel session)
       (niwa-diagnostic-warning (niwa-diagnostic-scope session) 'niwa
                        (format "Could not prepare publication collection: %s" (error-message-string err))
                        :warning)))))

(defun niwa-session-collection--resumed (session job error)
  "Continue JOB for SESSION after a background program, reporting ERROR."
  (when (eq job (gethash session niwa-session-collection--jobs))
    (let ((read-p (eq 'read (plist-get job :pending))))
      (plist-put job :pending nil)
      (cond
       (error
        (niwa-session-collection--finish session job 'failed)
        (niwa-diagnostic-warning (niwa-diagnostic-scope session) 'niwa
                                 (format "Could not collect published generations: %s"
                                         (error-message-string error)) :warning))
       ;; Waiting a full second after every mark lets new publications
       ;; continually preempt the sweep.  Recheck input and ownership now.
       ((and read-p (current-idle-time)) (niwa-session-collection--step session job))
       (t (niwa-session-collection--arm session job))))))

(defun niwa-session-collection--step (session job)
  "Advance JOB by a bounded slice, preserving SESSION's live ownership."
  (when (eq job (gethash session niwa-session-collection--jobs))
    (when-let* ((timer (plist-get job :timer))) (cancel-timer timer))
    (setf (plist-get job :timer) nil)
    (condition-case err
        (let ((buffer (plist-get job :buffer))
              (directory (niwa-session-save-path session)))
          (cond
           ((or (not (buffer-live-p buffer))
                (not (eq buffer (niwa-session-root-buffer session)))
                (not (plist-get (niwa-session-publication session) :head))
                (not (eq 'owned (plist-get (niwa-session-lease session) :state))))
            (niwa-session-collection-cancel session))
           ((or (input-pending-p)
                (active-minibuffer-window)
                (niwa-transport-busy-p directory)
                (niwa-session-pending-publication session)
                (niwa-session-publication-uncommitted-batches session)
                (niwa-session-publication-queue session)
                (niwa-session-publication-active-p session))
            (niwa-session-collection--retry session job))
           ((or (plist-get job :worker) (plist-get job :pending)) nil)
           (t
            (setf (plist-get job :wait) nil)
            (niwa-transport-with-exclusive-connection
             (niwa-session-durability-with-transaction
              ;; Ownership is proved on the target where collection deletes;
              ;; reading immutable generations needs only the local lease.
              (let ((head (plist-get (niwa-session-publication session) :head))
                    (deadline (+ (float-time) niwa-session-collection--slice-seconds))
                    (count 0))
                ;; A job scans the generations listed when it starts.  Adding
                ;; each later publication to the scan relisted the whole history
                ;; per moved head, and under sustained publishing the scan never
                ;; finished: a 50-minute run left 3,800 generations (3.5 GB)
                ;; until it stopped.  The plan retains later generations.
                (unless (or (plist-get job :head) (plist-get job :plan))
                  (let ((names (niwa-session-publication--generation-names directory))
                        (summaries (plist-get job :summaries)))
                    (setf (plist-get job :names) names
                          (plist-get job :head) head
                          (plist-get job :remaining)
                          (seq-remove (lambda (generation)
                                        (gethash (plist-get generation :head) summaries))
                                      names))))
                (when (and (not (plist-get job :worker-batches))
                           (not (plist-get job :worker-scanned))
                           (niwa-session-workspace session)
                           (niwa-journal-worker-local-p (niwa-session-workspace session) (list directory)))
                  (let ((cold
                         (seq-filter
                          (lambda (generation)
                            (let ((key (niwa-session-publication--publication-path directory (plist-get generation :head))))
                              (not (and (gethash key niwa-session-publication--generation-cache)
                                        (gethash key niwa-session-publication--facts-cache)))))
                          (plist-get job :remaining))))
                    ;; Check eligibility once per job, even when too few cold
                    ;; generations need a worker.  Do not rescan the whole
                    ;; remaining history on every bounded slice.
                    (plist-put job :worker-scanned t)
                    (when (> (length cold) 16)
                      (setf (plist-get job :worker-batches)
                            (seq-partition cold niwa-session-collection--worker-batch-size)))))
                (when-let* ((batch (pop (plist-get job :worker-batches))))
                  (plist-put job :worker
                             (niwa-journal-worker-start
                              (niwa-session-workspace session) 'generation-observations
                              (list :directory directory :generations batch)
                              (lambda (result) (niwa-session-collection--observed session job directory batch result)))))
                (while (and (not (plist-get job :worker))
                            (plist-get job :remaining)
                            ;; Summaries cached at publication cost nothing;
                            ;; the deadline bounds the slice.  Eight a slice
                            ;; took six minutes over 2,000 warm generations.
                            (< count niwa-session-publication--collection-batch)
                            (or (zerop count) (< (float-time) deadline))
                            (not (input-pending-p)))
                  (let ((summary (niwa-session-publication-generation-summary
                                  directory (car (plist-get job :remaining)) t)))
                    (puthash (plist-get summary :head) summary (plist-get job :summaries)))
                  (setf (plist-get job :remaining) (cdr (plist-get job :remaining)))
                  (setq count (1+ count)))
                (if (or (plist-get job :remaining) (> count 0) (input-pending-p))
                    (unless (plist-get job :worker)
                      (niwa-session-collection--arm session job))
                  (unless (plist-get job :plan)
                    (setf (plist-get job :plan)
                          (niwa-session-publication-collection-plan
                           session
                           (let ((summaries (plist-get job :summaries)))
                             (delq nil (mapcar (lambda (generation)
                                                 (gethash (plist-get generation :head)
                                                          summaries))
                                               (plist-get job :names))))
                           (plist-get job :head))))
                  (let ((count 0) failure)
                    ;; Marking and directory enumeration are often cheaper
                    ;; than reading sidecars.  Give them the same bounded
                    ;; slice, rather than waiting a second per tiny step.
                    (while (and (eq job (gethash session niwa-session-collection--jobs))
                                (not (plist-get job :pending))
                                (< count 8)
                                (or (zerop count) (< (float-time) deadline))
                                (not (input-pending-p)))
                      (cl-incf count)
                      (pcase (niwa-session-publication-collect-step
                              session (plist-get job :plan)
                              (lambda (error)
                                ;; A cancelled job lets the read drain without
                                ;; scheduling another slice on a closed root.
                                (when (eq job (gethash session niwa-session-collection--jobs))
                                  (if (plist-get job :pending)
                                      (niwa-transport-run-at-time
                                       0 #'niwa-session-collection--resumed session job error)
                                    (setq failure error)))))
                        ('pending (plist-put job :pending
                                             (or (plist-get (plist-get job :plan) :in-flight) t)))
                        ('nil (niwa-session-collection--finish session job 'completed))
                        (_ (when failure (signal (car failure) (cdr failure))))))
                    (when (and (eq job (gethash session niwa-session-collection--jobs))
                               (not (plist-get job :pending)))
                      (niwa-session-collection--arm session job))))))))))

      (error
       (niwa-session-collection--finish session job 'failed)
       (niwa-diagnostic-warning (niwa-diagnostic-scope session) 'niwa
                        (format "Could not collect published generations: %s"
                                (error-message-string err)) :warning)))))

(provide 'niwa-session-collection)
;;; niwa-session-collection.el ends here
