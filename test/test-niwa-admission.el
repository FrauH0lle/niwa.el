;;; test-niwa-admission.el --- Lag admission gate tests -*- lexical-binding: t -*-

;;; Commentary:
;; Feeds synthetic heartbeat delays: batch Emacs has no event loop to lag.

;;; Code:

(require 'niwa-admission)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(defmacro niwa-admission-test--with-gate (&rest body)
  "Run BODY with a fresh open gate whose timers run immediately or never."
  (declare (indent 0))
  `(let ((niwa-admission-lag-gate t)
         (niwa-admission--stalls nil)
         (niwa-admission--closed-since nil)
         (niwa-admission--calm-since nil)
         (niwa-admission--waiters nil)
         (niwa-admission--grants nil)
         (niwa-admission--timer nil)
         (niwa-admission--noticed nil))
     (cl-letf (((symbol-function 'run-at-time)
                (lambda (time repeat function &rest args)
                  ;; Releases run now; the periodic re-evaluation is driven by hand.
                  (unless repeat (when (eql time 0) (apply function args)))
                  nil)))
       ,@body)))

(defun niwa-admission-test--lag (from seconds)
  "Feed a 2 s stall every 2 s for SECONDS starting at FROM; return the end."
  (let ((now from))
    (while (< now (+ from seconds))
      (setq now (+ now 2))
      (niwa-admission-observe 2.0 now))
    now))

(niwa-deftest niwa-admission-observe (:quiet t)
  ,test
  (test)
  :doc "closes under lag, holds through brief calm and reopens once calm"
  (niwa-admission-test--with-gate
    (let ((started 0) (now 1000.0))
      ;; Short stalls below the floor never count.
      (dotimes (i 50) (niwa-admission-observe 0.9 (+ now i)))
      (should-not (niwa-admission-closed-p))
      (setq now (niwa-admission-test--lag (+ now 50) 10))
      (should (niwa-admission-closed-p))
      (should-not (niwa-admission-request 'turn (lambda () (cl-incf started))))
      (should-not (niwa-admission-request 'turn (lambda () (cl-incf started))))
      ;; Calm that has not lasted a minute keeps the gate closed.
      (niwa-admission-observe 0.1 (+ now 61))
      (niwa-admission-observe 0.1 (+ now 100))
      (should (niwa-admission-closed-p))
      ;; Fresh lag restarts the calm stretch.
      (setq now (niwa-admission-test--lag (+ now 100) 10))
      (niwa-admission-observe 0.1 (+ now 61))
      (niwa-admission-observe 0.1 (+ now 120))
      (should (niwa-admission-closed-p))
      (should (= 0 started))
      (niwa-admission-observe 0.1 (+ now 122))
      (should-not (niwa-admission-closed-p))
      ;; The waiter started exactly once, though it asked twice.
      (should (= 1 started))
      (should-not niwa-admission--waiters)
      (niwa-admission-observe 0.1 (+ now 200))
      (should (= 1 started))
      (should (niwa-admission-request 'turn #'ignore))))

  :doc "a waiter past the wait cap starts once while the gate stays closed"
  (niwa-admission-test--with-gate
    (let ((started 0))
      (niwa-admission-test--lag 0 10)
      (should-not (niwa-admission-request 'turn (lambda () (cl-incf started))))
      (setf (nth 1 (assq 'turn niwa-admission--waiters))
            (- (float-time) niwa-admission--max-wait))
      (cl-letf (((symbol-function 'niwa-admission--update) #'ignore))
        (niwa-admission--tick)
        (niwa-admission--tick))
      (should (= 1 started))
      (should (niwa-admission-closed-p))
      ;; The released work's own request passes once.
      (should (niwa-admission-request 'turn #'ignore))
      (should-not (niwa-admission-request 'turn #'ignore))))

  :doc "a released waiter that defers its request passes once, however late"
  (dolist (late '(nil t))
    (niwa-admission-test--with-gate
      (let (queue passed)
        (niwa-admission-test--lag 0 10)
        (should-not (niwa-admission-request
                     'turn
                     (lambda ()
                       ;; Like the wake paths: ask again from a time-0 timer.
                       (run-at-time 0 nil
                                    (lambda ()
                                      (push (niwa-admission-request 'turn #'ignore)
                                            passed)
                                      (push (niwa-admission-request 'turn #'ignore)
                                            passed))))))
        (should-not (niwa-admission-request 'other #'ignore))
        (setf (nth 1 (assq 'turn niwa-admission--waiters))
              (- (float-time) niwa-admission--max-wait))
        (cl-letf (((symbol-function 'niwa-admission--update) #'ignore)
                  ((symbol-function 'run-at-time)
                   (lambda (_time _repeat fn &rest args)
                     (push (lambda () (apply fn args)) queue)
                     nil)))
          (niwa-admission--tick))
        (should-not passed)
        ;; Transport-idle deferral has no upper bound.
        (cl-letf (((symbol-function 'float-time)
                   (let ((real (symbol-function 'float-time)))
                     (lambda (&rest args)
                       (+ (apply real args) (if late 3600 0))))))
          (mapc #'funcall (nreverse queue)))
        (should (equal '(nil t) passed))
        (should-not (niwa-admission-request 'other #'ignore)))))

  :doc "waiters whose buffer was killed are dropped without a failure message"
  (niwa-admission-test--with-gate
    (let ((buffer (generate-new-buffer " *admission*")) (started 0) messages)
      (niwa-admission-test--lag 0 10)
      (should-not (niwa-admission-request buffer (lambda () (cl-incf started))))
      (kill-buffer buffer)
      (cl-letf (((symbol-function 'niwa-admission--update) #'ignore)
                ((symbol-function 'message)
                 (lambda (&rest args) (push args messages))))
        (niwa-admission--tick)
        (should-not niwa-admission--waiters)
        (niwa-admission-request buffer (lambda () (cl-incf started)))
        (setf (nth 1 (assq buffer niwa-admission--waiters))
              (- (float-time) niwa-admission--max-wait))
        (niwa-admission--release niwa-admission--waiters))
      (should (= 0 started))
      (should-not (cl-find "failed" messages :key #'car :test #'string-search))))

  :doc "a cancelled waiter never starts"
  (niwa-admission-test--with-gate
    (let ((started 0))
      (niwa-admission-test--lag 0 10)
      (should-not (niwa-admission-request 'turn (lambda () (cl-incf started))))
      (niwa-admission-cancel 'turn)
      (niwa-admission--open)
      (should (= 0 started))))

  :doc "the disabled option keeps the gate open and releases waiters"
  (niwa-admission-test--with-gate
    (let ((niwa-admission-lag-gate nil))
      (niwa-admission-test--lag 0 30)
      (should-not (niwa-admission-closed-p))
      (should (niwa-admission-request 'turn #'ignore)))
    (let ((started 0))
      (niwa-admission-test--lag 100 10)
      (should-not (niwa-admission-request 'turn (lambda () (cl-incf started))))
      (setq niwa-admission-lag-gate nil)
      (should-not (niwa-admission-closed-p))
      (niwa-admission--tick)
      (should (= 1 started)))))

(provide 'test-niwa-admission)
;;; test-niwa-admission.el ends here
