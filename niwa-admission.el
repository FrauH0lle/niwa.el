;;; niwa-admission.el --- Process-wide lag admission gate -*- lexical-binding: t -*-

;;; Commentary:
;; Every session in this Emacs shares one event loop, so new background work
;; waits while the loop has recently stalled.  The telemetry heartbeat feeds
;; stall samples; non-root agent turns and background root turns ask the gate
;; before starting.  Waiters are delayed, never dropped: each starts once the
;; gate reopens or after `niwa-admission--max-wait' seconds.  User turns never
;; ask.  Per-tree agent capacity is checked separately by its callers.

;;; Code:

(require 'seq)

(defcustom niwa-admission-lag-gate t
  "When non-nil, delay new agent and background turns while Emacs lags.
New non-root agent turns and background root turns (schedules, Router,
Inbox and agent reports) wait while the event loop stalled for at least
10 s in the last minute, until it stays calm for a minute, at most five
minutes each.  Agent reports to a chat the user is watching bypass
this delay.  The signal comes from the telemetry heartbeat, so the gate
stays open while `niwa-telemetry-enabled' is nil."
  :type 'boolean :group 'niwa)

(defconst niwa-admission--stall-floor 1.0
  "Heartbeat delays above this many seconds count as stalled time.")
(defconst niwa-admission--window 60.0 "Seconds of stall history the gate sums.")
(defconst niwa-admission--close-seconds 10.0 "Stalled seconds per window that close the gate.")
(defconst niwa-admission--calm-seconds 3.0 "Stalled seconds per window still counting as calm.")
(defconst niwa-admission--calm-duration 60.0 "Calm seconds needed to reopen the gate.")
(defconst niwa-admission--max-wait 300.0 "Longest any one waiter is delayed.")
(defconst niwa-admission--poll 5.0 "Seconds between re-evaluations while closed.")

(defvar niwa-admission--stalls nil "Recent (TIME . DELAY) stalls, newest first.")
(defvar niwa-admission--closed-since nil "Time the gate closed, or nil when open.")
(defvar niwa-admission--calm-since nil "Start of the current calm stretch while closed.")
(defvar niwa-admission--waiters nil "Delayed work: (KEY SINCE THUNK), compared with `eq'.")
(defvar niwa-admission--grants nil
  "Keys whose wait expired; their next request passes.
Released work may defer that request arbitrarily long, so a grant has no
deadline; reopening the gate or `niwa-admission-cancel' clears it.")
(defvar niwa-admission--timer nil "Re-evaluation timer while the gate is closed.")
(defvar niwa-admission--noticed nil "Closing time of the episode already announced.")

(defun niwa-admission-stall-seconds (&optional now)
  "Return the stalled seconds in the window ending at NOW."
  (let ((start (- (or now (float-time)) niwa-admission--window)))
    (setq niwa-admission--stalls
          (seq-take-while (lambda (stall) (> (car stall) start))
                          niwa-admission--stalls))
    (apply #'+ (mapcar #'cdr niwa-admission--stalls))))

(defun niwa-admission-closed-p ()
  "Return non-nil while the lag gate delays new background work."
  (and niwa-admission-lag-gate niwa-admission--closed-since t))

(defun niwa-admission-observe (delay &optional now)
  "Record one heartbeat DELAY in seconds at NOW and update the gate.
The heartbeat may run off the main thread, so this only sets state; the
gate's effects run from timers."
  (let ((now (or now (float-time))))
    (when (> delay niwa-admission--stall-floor)
      (push (cons now delay) niwa-admission--stalls))
    (niwa-admission--update now)))

(defun niwa-admission--update (now)
  "Close or reopen the gate from the stall history at NOW."
  (let ((stalled (niwa-admission-stall-seconds now)))
    (cond
     ((not niwa-admission--closed-since)
      (when (and niwa-admission-lag-gate
                 (>= stalled niwa-admission--close-seconds))
        (setq niwa-admission--closed-since now
              niwa-admission--calm-since nil)
        (unless niwa-admission--timer
          (setq niwa-admission--timer
                (run-at-time niwa-admission--poll niwa-admission--poll
                             #'niwa-admission--tick)))))
     ((not niwa-admission-lag-gate) (niwa-admission--open))
     ((> stalled niwa-admission--calm-seconds)
      (setq niwa-admission--calm-since nil))
     ((null niwa-admission--calm-since)
      (setq niwa-admission--calm-since now))
     ((>= (- now niwa-admission--calm-since) niwa-admission--calm-duration)
      (niwa-admission--open)))))

(defun niwa-admission--open ()
  "Reopen the gate and offer every waiter its turn from a timer."
  (setq niwa-admission--closed-since nil
        niwa-admission--calm-since nil
        niwa-admission--grants nil)
  (when (timerp niwa-admission--timer)
    (cancel-timer niwa-admission--timer))
  (setq niwa-admission--timer nil)
  (when niwa-admission--waiters
    (run-at-time 0 nil #'niwa-admission--release
                 (prog1 (nreverse niwa-admission--waiters)
                   (setq niwa-admission--waiters nil)))))

(defun niwa-admission--release (waiters)
  "Run each of WAITERS' thunks once, oldest first.
Waiters keyed by a killed buffer are dropped silently."
  (dolist (waiter (seq-remove #'niwa-admission--dead-p waiters))
    (condition-case err
        (funcall (nth 2 waiter))
      (error (message "niwa: delayed work failed to start: %s"
                      (error-message-string err))))))

(defun niwa-admission--dead-p (waiter)
  "Return non-nil when WAITER's key is a buffer that was killed."
  (and (bufferp (car waiter)) (not (buffer-live-p (car waiter)))))

(defun niwa-admission--tick ()
  "Re-evaluate the closed gate and release waiters past the wait cap."
  (let ((now (float-time)))
    (niwa-admission--update now)
    (setq niwa-admission--waiters
          (seq-remove #'niwa-admission--dead-p niwa-admission--waiters))
    (let (expired)
      (dolist (waiter niwa-admission--waiters)
        (when (>= (- now (nth 1 waiter)) niwa-admission--max-wait)
          (push waiter expired)))
      (when expired
        (setq niwa-admission--waiters
              (seq-remove (lambda (waiter) (memq waiter expired))
                          niwa-admission--waiters))
        (dolist (waiter expired)
          (push (car waiter) niwa-admission--grants))
        (niwa-admission--release expired)))))

(defun niwa-admission-request (key thunk)
  "Return non-nil when new work KEY may start now.
Otherwise remember THUNK under KEY (compared with `eq') and return nil;
THUNK runs once when the gate reopens or KEY's wait reaches the cap.
A repeated request for a waiting KEY keeps its original start time."
  (cond
   ((not (niwa-admission-closed-p))
    (setq niwa-admission--waiters (assq-delete-all key niwa-admission--waiters))
    t)
   ((memq key niwa-admission--grants)
    (setq niwa-admission--grants (delq key niwa-admission--grants))
    t)
   (t
    (if-let* ((waiter (assq key niwa-admission--waiters)))
        (setf (nth 2 waiter) thunk)
      (unless (eql niwa-admission--noticed niwa-admission--closed-since)
        (setq niwa-admission--noticed niwa-admission--closed-since)
        (message "niwa: Emacs is lagging; new agent and background turns wait"))
      (push (list key (float-time) thunk) niwa-admission--waiters))
    nil)))

(defun niwa-admission-cancel (key)
  "Forget KEY's waiting work without running it."
  (setq niwa-admission--waiters (assq-delete-all key niwa-admission--waiters)
        niwa-admission--grants (delq key niwa-admission--grants)))

(provide 'niwa-admission)

;;; niwa-admission.el ends here
